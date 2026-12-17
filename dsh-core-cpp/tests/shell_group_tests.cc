// SPDX-License-Identifier: Apache-2.0
// rc7：1.9.21 审查中 #10 的回归用例 —— 超时把**整棵进程组**杀掉。
//
// 旧实现只 kill(pid)：sh -c 里 "cmd & wait" 派生的孙进程仍在、仍持有输出管道
// 写端，父进程等不到 EOF。这里用「孙进程把自己 pid 写进文件」的方式定位它，
// 超时返回后判定它不再存活。
//
// 只在 POSIX 构建里编（见 tests/CMakeLists.txt 的 dsh_shell_group_tests）。

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>

#include <fcntl.h>
#include <signal.h>
#include <sstream>
#include <unistd.h>

#include "dsh/tools/shell.h"

namespace {

dsh::Json RunArgs(const std::string& command, std::int64_t timeout_ms) {
  dsh::Json args(dsh::JsonObject{});
  args["command"] = dsh::Json(command);
  args["timeout_ms"] = dsh::Json(timeout_ms);
  return args;
}

bool ProcessAlive(long long pid) {
  if (pid <= 0) return false;
  if (kill(static_cast<pid_t>(pid), 0) == 0) return true;
  return access(("/proc/" + std::to_string(pid)).c_str(), F_OK) == 0;
}

std::string ReadPidFile(const std::string& path) {
  std::string out;
  const int fd = ::open(path.c_str(), O_RDONLY);
  if (fd < 0) return out;
  char buf[64];
  const ssize_t n = read(fd, buf, sizeof(buf) - 1);
  ::close(fd);
  if (n <= 0) return out;
  for (ssize_t i = 0; i < n; ++i) {
    if (buf[i] >= '0' && buf[i] <= '9') out.push_back(buf[i]);
  }
  return out;
}

}  // namespace

namespace {  // 本 TU 私有的打印 helper（1.9.24 ODR 修法，见 main.cc 的注释）

template <typename T>
std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}

// bool 走非模板重载：否则 `os << v` 会把 true 打成 1。
std::string Str(bool v) { return v ? "true" : "false"; }

}  // namespace

namespace dsh_test {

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

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       Str(dsh_expected_),                        \
                       Str(dsh_actual_));                        \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()


RUN_TEST(TimeoutKillsTheWholeProcessGroup) {
  dsh::ShellTool shell;
  const std::string pidfile = "/tmp/dsh_shell_group_test.pid";
  std::remove(pidfile.c_str());

  const std::string cmd = "sleep 999 & echo $! > " + pidfile + "; wait";
  const dsh::ShellResult result = shell.Run(RunArgs(cmd, 200));
  EXPECT_EQ(result.timed_out, true);

  std::this_thread::sleep_for(std::chrono::milliseconds(200));
  const std::string pid = ReadPidFile(pidfile);
  EXPECT_TRUE(!pid.empty());
  EXPECT_TRUE(!ProcessAlive(pid.empty() ? -1 : std::atoll(pid.c_str())));
  std::remove(pidfile.c_str());
}

RUN_TEST(TruncationKeepsOutputWithinCap) {
  dsh::ShellTool shell;
  const std::string cmd = "od -An -v -tx1 /dev/zero | head -c 1300000";
  const dsh::ShellResult result = shell.Run(RunArgs(cmd, 180000));
  const std::size_t cap = 1024u * 1024u;
  EXPECT_TRUE(result.stdout_text.size() <= cap);
  const std::string tail = "[output truncated at 1 MiB]";
  EXPECT_TRUE(result.stdout_text.size() >= tail.size());
  EXPECT_TRUE(result.stdout_text.compare(result.stdout_text.size() - tail.size(),
                                        tail.size(), tail) == 0);
}

/// 一个字符串里有没有 NUL（1.9.24 回归的特征：短输出被 resize 后补零）。
bool HasNul(const std::string& s) { return s.find('\0') != std::string::npos; }

// 1.9.24 回归：短输出被 ApplyTruncationNote 撑成 1 MiB 再补零（一 echo 三行 → 2 MiB，
// 下一轮 CONTEXT_WINDOW_EXCEEDED）。判据：短输出的长度、内容与命令一致，且无 NUL、无提示。
RUN_TEST(ShortOutputPassesThroughUnchanged) {
  dsh::ShellTool shell;
  const std::string cmd =
      "echo \"STDOUT_LINE\"; echo \"STDERR_LINE\" >&2; echo \"cwd=$(pwd)\"; exit 3";
  const dsh::ShellResult result = shell.Run(RunArgs(cmd, 30000));
  // stdout 恰是两行（pwd 因 cwd 不同可能不同，这里只锁第一行与长度量级）。
  EXPECT_TRUE(!HasNul(result.stdout_text));
  EXPECT_TRUE(!HasNul(result.stderr_text));
  EXPECT_TRUE(result.stdout_text.rfind("STDOUT_LINE", 0) == 0);
  EXPECT_EQ(result.stderr_text, std::string("STDERR_LINE\n"));
  EXPECT_TRUE(result.stdout_text.size() < 64u);
  EXPECT_TRUE(result.stderr_text.size() == std::string("STDERR_LINE\n").size());
  EXPECT_EQ(result.exit_code, 3);
  // 提示只应出现在触顶的输出上。
  EXPECT_TRUE(result.stdout_text.find("[output truncated") == std::string::npos);
  EXPECT_TRUE(result.stderr_text.find("[output truncated") == std::string::npos);
}
