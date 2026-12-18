// SPDX-License-Identifier: Apache-2.0
// tests/pwsh_ready_cancel_tests.cc —— 「等宿主就绪期间按停止」的回归（1.9.34 缺口）。
//
// 现场：冷启动实测可到 87 s，而 kChildReadyTimeoutMs 是 60 s；用户在这段时间
// 点停止**没有任何效果**，只能等满预算再报「pwsh 常驻宿主在 60000 ms 内没有就绪」。
// 根因：EnsureChildLocked 的 ready 等待循环不查 cancel 探针（探针只用在之后的响应等待）。
//
// 本测试是**真机跑**的（Android 才能 fork + dlopen）：
//   1) 把 ready 预算调到很短（DSH_PWSH_READY_TIMEOUT_MS，测试专用注入点）；
//   2) 用一个「永不就绪」的假 pwsh 目录（缺 libcoreclr.so 等 → 子进程立刻 _exit(120)，
//      父进程在 ready 循环里一直等），模拟「启动很慢」；
//   3) 在等待中途置位取消，断言 Run 立刻返回且 cancelled=true。
#if !defined(_WIN32)
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <thread>

#include "dsh/core/json.h"
#include "dsh/tools/pwsh_hosted.h"

namespace dsh_test {
std::string Str(bool v);
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {
std::atomic<bool> g_cancel{false};
bool ProbeCancel() { return g_cancel.load(std::memory_order_relaxed); }

/// 造一个「有必备文件、但原生库是假文件」的安装目录：dlopen 必失败，
/// 子进程 `_exit(120)`；父进程在 ready 循环里等满预算 —— 等价于「启动很慢」。
std::string DevicePwshDir() {
  // 真机/模拟器上 App 内置运行时目录（Available() 会通过）：冷启动实测 >1 s，
  // 所以「300 ms 后取消」一定落在 ready 等待窗口里 —— 不需要伪造安装目录。
  const char* env = ::getenv("DSH_PWSH_DIR");
  return env != nullptr ? std::string(env)
                      : std::string("/data/data/com.deepseek.dsh_flutter/dsh/pwsh");
}
}  // namespace

RUN_TEST(CancelWhileWaitingForReadyReturnsCancelled) {
  // 预算调短：本测试只验证「取消能立刻生效」，不是验证 60 s 这个数字。
  ::setenv("DSH_PWSH_READY_TIMEOUT_MS", "30000", 1);
  const std::string dir = DevicePwshDir();
  dsh::tools::PwshHosted host(dir);
  const auto avail = host.Available();
  if (!avail.available) { ::printf("[skip] 运行时不可用：%s\n", avail.reason.c_str()); return; }
  g_cancel.store(false);
  const auto started = std::chrono::steady_clock::now();
  std::thread killer([]() {
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    g_cancel.store(true);
  });
  const dsh::tools::PwshResult r = host.Run("1", 5000, std::string(), &ProbeCancel);
  killer.join();
  const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                           std::chrono::steady_clock::now() - started)
                           .count();
  // 旧实现会一直等到 ready 预算耗尽（8000 ms）并返回「没有就绪」错误。
  EXPECT_TRUE(elapsed < 2000);
  EXPECT_TRUE(r.cancelled);
  EXPECT_TRUE(!r.timed_out);
  EXPECT_TRUE(r.exit_code == -1);
  EXPECT_TRUE(r.stderr_text.find("已按用户停止中止") != std::string::npos);
  EXPECT_TRUE(r.stderr_text.find("没有就绪") == std::string::npos);
  // 宿主已被杀：pid 归零且邮箱清空（ready/req/resp 不留残留）。
  EXPECT_TRUE(host.child_pid() == -1);
  // 只看**本实例**的邮箱：.run/ 下还有别的进程（真实 App / 旧测试）留下的历史目录，
  // 那些不是本次取消要清理的对象。
  bool any_mail = false;
  const std::string run_root = dir + "/.run";
  const std::string own_prefix = std::to_string(::getpid()) + "-";
  if (std::filesystem::is_directory(run_root)) {
    for (const auto& entry : std::filesystem::directory_iterator(run_root)) {
      if (entry.path().filename().string().rfind(own_prefix, 0) != 0) continue;
      for (const auto& inner : std::filesystem::directory_iterator(entry.path())) {
        const std::string name = inner.path().filename().string();
        if (name == "ready" || name == "req.json" || name == "resp.json") {
          any_mail = true;
          ::printf("[leftover] %s\n", inner.path().string().c_str());
        }
      }
    }
  }
  EXPECT_TRUE(!any_mail);
}

RUN_TEST(CancelBeforeReadyWaitAlsoReturnsCancelled) {
  ::setenv("DSH_PWSH_READY_TIMEOUT_MS", "8000", 1);
  const std::string dir = DevicePwshDir();
  dsh::tools::PwshHosted host(dir);
  const auto avail = host.Available();
  if (!avail.available) { ::printf("[skip] 运行时不可用：%s\n", avail.reason.c_str()); return; }
  g_cancel.store(true);  // 进 Run 之前就已经被取消
  const auto started = std::chrono::steady_clock::now();
  const dsh::tools::PwshResult r = host.Run("1", 5000, std::string(), &ProbeCancel);
  const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                           std::chrono::steady_clock::now() - started)
                           .count();
  g_cancel.store(false);
  EXPECT_TRUE(elapsed < 1000);
  EXPECT_TRUE(r.cancelled);
  EXPECT_TRUE(!r.timed_out);
  EXPECT_TRUE(r.stderr_text.find("已按用户停止中止") != std::string::npos);
}

#endif  // !_WIN32
