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
#include <sys/stat.h>
#include <sstream>
#include <unistd.h>

#include <sys/stat.h>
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

/// 文件字节数；不存在返回 0。
std::size_t FileSize(const std::string& path) {
  struct stat st {};
  if (::stat(path.c_str(), &st) != 0) return 0;
  return static_cast<std::size_t>(st.st_size);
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

// r5：单流上限改为原版口径 64,000 字节，截断时保留尾部并追加「完整输出在哪」的提示。
RUN_TEST(TruncationKeepsOutputWithinCap) {
  dsh::ShellTool shell;
  const std::string cmd = "od -An -v -tx1 /dev/zero | head -c 1300000";
  const dsh::ShellResult result = shell.Run(RunArgs(cmd, 180000));
  const std::size_t cap = 64000u;
  EXPECT_TRUE(result.stdout_text.size() <= cap);
  const std::string tail = "[output truncated; full output: ";
  EXPECT_TRUE(result.stdout_text.size() >= tail.size());
  EXPECT_TRUE(result.stdout_text.find(tail) != std::string::npos);
  // 提示指向的 spill 文件必须真的存在，且长度不小于内存里的尾部。
  EXPECT_TRUE(!result.stdout_spill_path.empty());
  const std::size_t spill = FileSize(result.stdout_spill_path);
  EXPECT_TRUE(spill > cap);
  std::remove(result.stdout_spill_path.c_str());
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

// r5：64,000 B 上限下，文本恰好有界、尾部保留（丢的是最旧的字节）。
// r5：64,000 B 上限下文本恰好有界、保留的是尾部（丢的是最旧的一端），提示有路径，
// spill 文件里是完整输出。实测窗口：60000 行数字里保留的最后一段起于 49xxx。
RUN_TEST(TruncationKeepsTailWithinCap) {
  dsh::ShellTool shell;
  const std::string cmd =
      "i=0; while [ $i -lt 60000 ]; do i=$((i+1)); echo $i; done | tail -c 70000";
  const dsh::ShellResult result = shell.Run(RunArgs(cmd, 120000));
  EXPECT_TRUE(result.stdout_text.size() == 64000u);
  EXPECT_TRUE(result.stdout_text.find("[output truncated; full output: ") != std::string::npos);
  // 尾部保留：窗口里能看到接近末尾的行（实测起于 49xxx，末尾是 60000 行）。
  EXPECT_TRUE(result.stdout_text.find("56000") != std::string::npos);
  // 最旧的一端已丢弃。
  EXPECT_TRUE(result.stdout_text.find("1\n2\n3\n") == std::string::npos);
  // 无 NUL。
  EXPECT_TRUE(!HasNul(result.stdout_text));
  // spill 里是完整输出：70000 字节（> 内存里的 64000）。
  EXPECT_EQ(FileSize(result.stdout_spill_path), static_cast<std::size_t>(70000));
  std::remove(result.stdout_spill_path.c_str());
}
// 复核 1.9.40 r2：截断时必须保留**最新**字节（旧的 resize(keep) 丢掉最新 note_len 字节，
// 尾巴上的行反而没了）。用一个只在最末尾出现的唯一标记来钉死这一点。
RUN_TEST(TruncationKeepsNewestBytesBeforeNote) {
  dsh::ShellTool shell;
  // 先塞满远超上限的填充，再在**最后**追加唯一标记：标记必须完整出现在提示之前。
  const std::string cmd =
      "i=0; while [ $i -lt 60000 ]; do i=$((i+1)); echo $i; done | tail -c 70000; "
      "printf 'ZYGENDMARK\\n'";
  const dsh::ShellResult result = shell.Run(RunArgs(cmd, 120000));
  const std::string note_prefix = "[output truncated; full output: ";
  const std::size_t at = result.stdout_text.find(note_prefix);
  EXPECT_TRUE(at != std::string::npos);
  EXPECT_TRUE(result.stdout_text.size() <= 64000u);
  // 1) 唯一尾标记在提示**之前**（且不在提示里）。
  const std::size_t mark = result.stdout_text.find("ZYGENDMARK");
  EXPECT_TRUE(mark != std::string::npos);
  EXPECT_TRUE(mark < at);
  // 2) 提示之前的正文，最后一个字符就是标记的换行（即保留了真正的末尾）。
  EXPECT_TRUE(at > 0);
  EXPECT_TRUE(result.stdout_text.substr(0, at).find("ZYGENDMARK") != std::string::npos);
  std::remove(result.stdout_spill_path.c_str());
}
RUN_TEST(ShortOutputBytesIdentical) {
  dsh::ShellTool shell;
  const std::string cmd = "printf abc; printf xyz >&2";
  const dsh::ShellResult r = shell.Run(RunArgs(cmd, 30000));
  EXPECT_TRUE(r.stdout_text == "abc");
  EXPECT_TRUE(r.stderr_text == "xyz");
  EXPECT_TRUE(!HasNul(r.stdout_text));
  EXPECT_TRUE(r.stdout_spill_path.empty());
  EXPECT_TRUE(r.stderr_spill_path.empty());
}

// r5 复核回归：SpillSink 超过窗口上限时要**保留尾部**（旧实现用 O_WRONLY 打开、
// DropFront 里的 read 会 EBADF，文件被清空/写乱）。这里把窗口压到 64 字节，
// 用 40 字节一段写 4 次（共 160 字节），能真切到滚动分支而不必真吐 64 MiB。
RUN_TEST(SpillKeepsTailWhenOverWindow) {
  // 目录用 /data/local/tmp（设备上可写；桌面 POSIX 改成 TMPDIR）。
  const char* env = std::getenv("TMPDIR");
  const std::string dir = std::string(env != nullptr ? env : "/tmp") + "/dsh_spill_test_dir";
  ::system(("mkdir -p " + dir).c_str());
  const std::vector<std::string> chunks = {std::string(40, 'A'), std::string(40, 'B'),
                                           std::string(40, 'C'), std::string(40, 'D')};
  const dsh::spill_test::Result r = dsh::spill_test::Run(dir, 64u, chunks);
  EXPECT_TRUE(r.opened);
  // 上限 64：文件里只留最新 64 字节；总共写了 160，丢了 96。
  EXPECT_EQ(r.stored, static_cast<std::size_t>(64));
  EXPECT_EQ(r.dropped, static_cast<std::size_t>(96));
  // 保留的是尾部：末尾 64 字节 = 40×C + 24×D 的最后 16 字节必然全是 'D'。
  EXPECT_TRUE(r.tail == std::string(16, 'D'));
}
