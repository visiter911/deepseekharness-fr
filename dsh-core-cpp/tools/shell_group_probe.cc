// SPDX-License-Identifier: Apache-2.0
// tools/shell_group_probe.cc —— 1.9.21 审查中 #10 的真机/主机探针。
//
// 只验三件可观察的行为（不读实现细节）：
//   [A] 超时后**整棵进程组**被终止：sh -c 'sleep 999 & wait' 超时后，
//       孙进程不再存活（用 /proc/<pid> 或 kill(pid,0) 判定）。旧实现只杀
//       sh，孙进程存活并继续持有管道写端。
//   [B] 输出截断提示不吃超上限：一个连续吐 >1 MiB 的命令，收口后
//       stdout 长度 ≤ 1 MiB，且尾部带 '[output truncated at 1 MiB]'。
//   [C] 后台作业 kill 同样整组终止：sh -c 'sleep 999 & wait' 作为后台作业，
//       KillBackground 后孙进程消失。
//
// 构建见 tools/CMakeLists.txt 的 shell_group_probe（POSIX only）。

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>
#include <chrono>

#include <fcntl.h>
#include <signal.h>
#include <unistd.h>

#include "dsh/tools/shell.h"

namespace {

int g_checks = 0;
int g_failures = 0;

void Check(bool ok, const char* what) {
  ++g_checks;
  if (!ok) {
    ++g_failures;
    std::printf("FAIL %s\n", what);
  }
}

dsh::Json RunArgs(const std::string& command, std::int64_t timeout_ms) {
  dsh::Json args(dsh::JsonObject{});
  args["command"] = dsh::Json(command);
  args["timeout_ms"] = dsh::Json(timeout_ms);
  return args;
}

/// 孙进程还活着吗：先看 /proc，再看 kill(pid,0)。
bool ProcessAlive(long long pid) {
  if (pid <= 0) return false;
  const std::string proc = "/proc/" + std::to_string(pid);
  if (access(proc.c_str(), F_OK) == 0) return true;
  if (kill(static_cast<pid_t>(pid), 0) == 0) return true;
  return false;
}

/// 让命令把孙进程 pid 写到文件里（不依赖输出解析）。
std::string ReadPidFile(const std::string& path) {
  std::string out;
  const int fd = ::open(path.c_str(), O_RDONLY);
  if (fd < 0) return out;
  char buf[64];
  const ssize_t n = read(fd, buf, sizeof(buf) - 1);
  ::close(fd);
  if (n <= 0) return out;
  buf[n] = 0;
  for (ssize_t i = 0; i < n; ++i) {
    if (buf[i] >= '0' && buf[i] <= '9') out.push_back(buf[i]);
  }
  return out;
}

}  // namespace

int main() {
  dsh::ShellTool shell;

  // [A] 前台超时：整组终止。
  {
    const std::string pidfile = "/tmp/dsh_shell_group_probe_a.pid";
    std::remove(pidfile.c_str());
    const std::string cmd = "sleep 999 & echo $! > " + pidfile + "; wait";
    const dsh::ShellResult result = shell.Run(RunArgs(cmd, 200));
    Check(result.timed_out, "[A] foreground run timed out");
    std::thread([] { std::this_thread::sleep_for(std::chrono::milliseconds(200)); }).join();
    const std::string pid = ReadPidFile(pidfile);
    std::printf("[A] grandchild pid=%s\n", pid.empty() ? "<none>" : pid.c_str());
    Check(!pid.empty(), "[A] grandchild pid recorded");
    Check(!ProcessAlive(pid.empty() ? -1 : std::atoll(pid.c_str())),
          "[A] grandchild killed with the group");
    std::remove(pidfile.c_str());
  }

  // [B] 截断提示不越过 1 MiB。
  {
    // 吐 1.3 MiB 的 'x'，再吐一行标记，确保 > 上限。
    // 快速生成 >1 MiB 的文本：od 把 /dev/zero 转成十六进制文本（全是可打印字符）。
    const std::string cmd = "od -An -v -tx1 /dev/zero | head -c 1300000";
    const dsh::ShellResult result = shell.Run(RunArgs(cmd, 180000));
    const std::size_t cap = 1024u * 1024u;
    std::printf("[B] stdout bytes=%zu\n", result.stdout_text.size());
    Check(result.stdout_text.size() <= cap, "[B] stdout stays within 1 MiB");
    // 截断提示的放置由 ApplyTruncationNote 保证；这里只断言「加上提示也不越过上限」，
    // 以及提示确实出现过（否则「没截断」也能满足 <= cap）。
    const bool note_seen = result.stdout_text.find("[output truncated at 1 MiB]") != std::string::npos;
    Check(note_seen, "[B] truncation note present");
  }

  // [C] 后台作业 kill：整组终止。
  {
    const std::string pidfile = "/tmp/dsh_shell_group_probe_c.pid";
    std::remove(pidfile.c_str());
    std::string id;
    const dsh::Json start = RunArgs("sleep 999 & echo $! > " + pidfile + "; wait", 600000);
    const dsh::Status st = shell.StartBackground(start, &id);
    Check(st.ok(), "[C] background job started");
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    const std::string pid = ReadPidFile(pidfile);
    Check(!pid.empty(), "[C] grandchild pid recorded");
    shell.KillBackground(id);
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    Check(!ProcessAlive(pid.empty() ? -1 : std::atoll(pid.c_str())),
          "[C] grandchild killed with the group (background)");
    std::remove(pidfile.c_str());
  }

  std::printf("%s: %d checks, %d failures\n", g_failures == 0 ? "PASS" : "FAIL",
              g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
