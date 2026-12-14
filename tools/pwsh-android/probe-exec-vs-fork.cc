// SPDX-License-Identifier: Apache-2.0
// tools/pwsh-android/probe-exec-vs-fork.cc —— 只量一件事：exec 与 fork 后 exec 的差别。
// 为的是把「fork 本身是否让 .NET 变慢」与「hostfxr 的启动开销」分开。
#include <dlfcn.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <string>

namespace {
int64_t NowMs() {
  struct timespec ts {};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

int Run(const std::string& dir, const std::string& script, const std::string& out,
        bool doFork, int round) {
  const std::string exe = dir + "/_pwsh_host";
  const char* av[8];
  av[0] = exe.c_str();
  av[1] = "--script-file";
  av[2] = script.c_str();
  av[3] = "--out-file";
  av[4] = out.c_str();
  av[5] = "--cwd";
  av[6] = dir.c_str();
  av[7] = nullptr;
  const int64_t t0 = NowMs();
  std::fflush(stdout);
  if (!doFork) {
    const pid_t pid = ::fork();  // 这里 fork 只为统一「谁在跑」的语义：exec 模式也 fork，但不预载任何库
    if (pid == 0) { ::execv(exe.c_str(), const_cast<char**>(av)); ::_exit(127); }
    int st = 0; ::waitpid(pid, &st, 0);
    std::printf("[%s r%d] elapsed=%lldms exit=%d\n", doFork ? "forkexec" : "exec", round,
                static_cast<long long>(NowMs() - t0), WIFEXITED(st) ? WEXITSTATUS(st) : -1);
    return 0;
  }
  // forkexec：与内核实现一致 —— 父进程先 dlopen 三个库（模拟内核里 TLS 已加载），
  // 子进程不 exec，直接 dlopen hostfxr。
  const pid_t pid = ::fork();
  if (pid == 0) {
    void* f = ::dlopen((dir + "/libhostfxr.so").c_str(), RTLD_NOW | RTLD_LOCAL);
    using fn_t = int32_t (*)(int, const char**, const char*, const char*, const char*);
    auto fn = reinterpret_cast<fn_t>(::dlsym(f, "hostfxr_main_startupinfo"));
    const std::string app = dir + "/_pwsh_host.dll";
    const int rc = fn(7, av + 1, app.c_str(), dir.c_str(), app.c_str());
    ::_exit(rc & 0xFF);
  }
  int st = 0; ::waitpid(pid, &st, 0);
  std::printf("[forkexec r%d] elapsed=%lldms exit=%d\n", round,
              static_cast<long long>(NowMs() - t0), WIFEXITED(st) ? WEXITSTATUS(st) : -1);
  return 0;
}
}  // namespace

int main(int argc, char** argv) {
  if (argc < 3) { std::printf("usage: probe-exec-vs-fork <dir> <script>\n"); return 2; }
  const std::string dir = argv[1];
  const std::string script = argv[2];
  setvbuf(stdout, nullptr, _IOLBF, 0);
  for (int i = 0; i < 2; ++i) Run(dir, script, dir + "/b1.json", false, i + 1);
  for (int i = 0; i < 2; ++i) Run(dir, script, dir + "/b2.json", true, i + 1);
  return 0;
}
