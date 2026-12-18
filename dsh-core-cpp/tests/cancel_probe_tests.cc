// SPDX-License-Identifier: Apache-2.0
// tests/cancel_probe_tests.cc —— 前台命令的取消路径（真 POSIX 分支，Android/Linux 跑）。
//
// 覆盖：
//   1) 外部置位取消时 shell Run 毫秒级返回（不等 `sleep 600` 自己结束），cancelled=true；
//   2) 结果不伪装成 timed_out，退出码也不是命令自己的；
//   3) 未取消时普通命令照常跑完（未受影响）。
#if !defined(_WIN32)
#include <atomic>
#include <chrono>
#include <string>
#include <thread>

#include "dsh/core/json.h"
#include "dsh/tools/shell.h"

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
// 与 engine.cc 同形的探针包装：thread_local 原子位 + 裸函数指针。
thread_local const std::atomic<bool>* g_cancel_bit = nullptr;
bool ProbeCancel() {
  return g_cancel_bit != nullptr && g_cancel_bit->load(std::memory_order_relaxed);
}

dsh::Json Args(const std::string& command, std::int64_t timeout_ms) {
  dsh::Json args(dsh::JsonObject{});
  args["command"] = dsh::Json(command);
  args["timeout_ms"] = dsh::Json(timeout_ms);
  return args;
}
}  // namespace

RUN_TEST(CancelStopsLongForegroundCommand) {
  dsh::ShellTool shell;
  std::atomic<bool> cancel{false};
  g_cancel_bit = &cancel;
  const auto started = std::chrono::steady_clock::now();
  std::thread killer([&cancel]() {
    // 300 ms 后置位：命令是 sleep 600（600 秒），若不理会取消就得等 10 分钟。
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    cancel.store(true);
  });
  const dsh::ShellResult r = shell.Run(Args("sleep 600", 600000), &ProbeCancel);
  killer.join();
  g_cancel_bit = nullptr;
  const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                           std::chrono::steady_clock::now() - started)
                           .count();
  // 取消后应在 1 秒内返回（轮询粒度 5 ms + 进程组收尾）。
  EXPECT_TRUE(elapsed < 1000);
  EXPECT_TRUE(r.cancelled);
  EXPECT_TRUE(!r.timed_out);
  EXPECT_TRUE(r.exit_code == -1);
  EXPECT_TRUE(r.stderr_text.find("已按用户停止中止") != std::string::npos);
}

RUN_TEST(NormalCommandUnaffectedWhenNotCancelled) {
  dsh::ShellTool shell;
  std::atomic<bool> never{false};
  g_cancel_bit = &never;
  const dsh::ShellResult r = shell.Run(Args("echo hello", 30000), &ProbeCancel);
  g_cancel_bit = nullptr;
  EXPECT_TRUE(r.status.ok());
  EXPECT_TRUE(!r.cancelled);
  EXPECT_TRUE(!r.timed_out);
  EXPECT_TRUE(r.exit_code == 0);
  EXPECT_TRUE(r.stdout_text.find("hello") != std::string::npos);
}

RUN_TEST(NullProbeStillWorks) {
  // 没传探针（后台作业/其它调用方）：行为与改动前完全一致。
  dsh::ShellTool shell;
  const dsh::ShellResult r = shell.Run(Args("echo plain", 30000));
  EXPECT_TRUE(r.status.ok());
  EXPECT_TRUE(!r.cancelled);
  EXPECT_TRUE(r.exit_code == 0);
}

#endif  // !_WIN32
