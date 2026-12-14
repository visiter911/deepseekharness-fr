// SPDX-License-Identifier: Apache-2.0
// tools/pwsh-android/probe-fork.cc —— 「fork + dlopen + hostfxr」路线验证。
//
// 背景：hostfxr_main_startupinfo 在同一个进程里**只能调用一次**
// （实测第二次返回 "Hosting components are already initialized.
//   Re-initialization to execute an app is not allowed."），
// 而 PowerShell 必须能一条接一条地跑命令。两条备选：
//   A) 进程内 hosting 一次 + 常驻（不卸载），靠常驻托管侧的请求循环复用；
//   B) 父进程 fork，子进程里 dlopen + hostfxr，每条命令一个子进程，超时直接 kill。
// 这个探针验证 B 在 Android 的 untrusted_app 域里可行（fork 后不 exec）。
//
// 用法：
//   ./probe-fork <pwsh_dir> <script_dir> <result_dir> <timeout_ms>
// 期望：
//   [load] ... 6 行 ok
//   [run1] pid=... exit=0 stdout=5
//   [run2] exit=0 stdout=12
//   [timeout] killed=1 exit=-1
//   FORK-PROBE-OK
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace {

using hostfxr_main_startupinfo_fn = int32_t (*)(int argc, const char** argv,
                                                const char* host_path,
                                                const char* dotnet_root,
                                                const char* app_path);

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  std::ostringstream os;
  os << in.rdbuf();
  return os.str();
}

std::string Field(const std::string& json, const std::string& key) {
  const std::string needle = "\"" + key + "\":";
  const std::size_t at = json.find(needle);
  if (at == std::string::npos) return "<missing>";
  std::size_t from = at + needle.size();
  std::size_t to = from;
  while (to < json.size() && json[to] != ',' && json[to] != '}') ++to;
  return json.substr(from, to - from);
}

int64_t NowMs() {
  struct timespec ts {};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 4) {
    std::printf("usage: probe-fork <pwsh_dir> <script_dir> <result_dir> [timeout_ms]\n");
    return 2;
  }
  const std::string dir = argv[1];
  const std::string scriptDir = argv[2];
  const std::string resultDir = argv[3];
  const int64_t timeoutMs = argc >= 5 ? std::atoll(argv[4]) : 30000;

  // ---- 父进程：只把 4 个原生库载入（不碰 dotnet，dotnet 初始化必须留在子进程）----
  const char* libs[] = {"libc++_shared.so", "libpsl-native.so", "libcrypto.so.3",
                       "libcrypto.so", "libssl.so.3", "libssl.so"};
  for (const char* name : libs) {
    void* h = ::dlopen((dir + "/" + name).c_str(), RTLD_NOW | RTLD_GLOBAL);
    std::printf("[load] %s %s\n", h ? "ok" : "FAIL", name);
    if (h == nullptr) return 1;
  }

  int failures = 0;
  std::setvbuf(stdout, nullptr, _IOLBF, 0);
  const char* scripts[] = {"probe1.ps1", "probe2.ps1"};
  for (int i = 0; i < 2; ++i) {
    const std::string scriptPath = scriptDir + "/" + scripts[i];
    const std::string resultPath = resultDir + "/fork" + std::to_string(i + 1) + ".json";
    ::unlink(resultPath.c_str());

    // fork 前必须把 stdout 刷干净：stdio 缓冲区会被子进程整体继承，
    // 不刷就会把父进程已打印的行在子进程里再打一遍（实测输出重复 3 次）。
    std::fflush(stdout);
    const int64_t started = NowMs();
    const pid_t pid = ::fork();
    if (pid == 0) {
      // 子进程：只做 dlopen + hostfxr，不 exec（untrusted_app 下 execve 私有目录会被拒）。
      void* fxr = ::dlopen((dir + "/libhostfxr.so").c_str(), RTLD_NOW | RTLD_LOCAL);
      if (fxr == nullptr) {
        std::fprintf(stderr, "child dlopen hostfxr failed: %s\n", ::dlerror());
        ::_exit(127);
      }
      auto main_fn = reinterpret_cast<hostfxr_main_startupinfo_fn>(
          ::dlsym(fxr, "hostfxr_main_startupinfo"));
      if (main_fn == nullptr) ::_exit(126);
      const std::string appPath = dir + "/_pwsh_host.dll";
      const std::string hostPath = dir + "/_pwsh_host";
      const char* args[] = {appPath.c_str(), "--script-file", scriptPath.c_str(),
                            "--out-file", resultPath.c_str(), "--cwd", scriptDir.c_str()};
      const int rc = main_fn(7, args, hostPath.c_str(), dir.c_str(), appPath.c_str());
      ::_exit(rc & 0xFF);
    }
    if (pid < 0) { std::printf("[run%d] fork failed\n", i + 1); ++failures; continue; }

    const int64_t deadline = NowMs() + timeoutMs;
    int status = 0;
    bool killed = false;
    while (true) {
      const pid_t w = ::waitpid(pid, &status, WNOHANG);
      if (w == pid) break;
      if (NowMs() >= deadline) {
        ::kill(pid, SIGKILL);
        ::waitpid(pid, &status, 0);
        killed = true;
        break;
      }
      ::usleep(5 * 1000);
    }
    const std::string json = ReadFile(resultPath);
    std::printf("[run%d] pid=%d killed=%d elapsed=%lldms exit=%d stdout=%s stderr=%s\n", i + 1,
                static_cast<int>(pid), killed ? 1 : 0,
                static_cast<long long>(NowMs() - started),
                WIFEXITED(status) ? WEXITSTATUS(status) : -1,
                Field(json, "stdout").c_str(), Field(json, "stderr").c_str());
    if (killed || Field(json, "stdout") == "<missing>") ++failures;
  }

  // ---- 超时验证：一个永远不返回的脚本 ----
  {
    const std::string scriptPath = scriptDir + "/infinite.ps1";
    const std::string resultPath = resultDir + "/infinite.json";
    ::unlink(resultPath.c_str());
    std::fflush(stdout);
    const pid_t pid = ::fork();
    if (pid == 0) {
      void* fxr = ::dlopen((dir + "/libhostfxr.so").c_str(), RTLD_NOW | RTLD_LOCAL);
      if (fxr == nullptr) ::_exit(127);
      auto main_fn = reinterpret_cast<hostfxr_main_startupinfo_fn>(
          ::dlsym(fxr, "hostfxr_main_startupinfo"));
      const std::string appPath = dir + "/_pwsh_host.dll";
      // 注意 argc 必须是 7（含 --cwd 的值）；写 6 会让 --cwd 少一个值，
      // 托管侧 ParseArgs 直接判 bad arguments 并退 2（踩过一次）。
      const char* args[] = {appPath.c_str(), "--script-file", scriptPath.c_str(),
                            "--out-file", resultPath.c_str(), "--cwd", scriptDir.c_str()};
      main_fn(7, args, appPath.c_str(), dir.c_str(), appPath.c_str());
      ::_exit(0);
    }
    const int64_t start = NowMs();
    const int64_t deadline = start + 2000;
    int status = 0;
    bool killed = false;
    while (true) {
      const pid_t w = ::waitpid(pid, &status, WNOHANG);
      if (w == pid) break;
      if (NowMs() >= deadline) {
        ::kill(pid, SIGKILL);
        ::waitpid(pid, &status, 0);
        killed = true;
        break;
      }
      ::usleep(5 * 1000);
    }
    const int64_t elapsed = NowMs() - start;
    std::printf("[timeout] killed=%d elapsed=%lld ms exit=%d\n", killed ? 1 : 0,
                static_cast<long long>(elapsed),
                WIFEXITED(status) ? WEXITSTATUS(status) : -1);
    if (!killed || elapsed > 4000) ++failures;
    ::unlink(resultPath.c_str());
  }

  std::printf(failures == 0 ? "FORK-PROBE-OK\n" : "FORK-PROBE-FAIL(%d)\n", failures);
  return failures == 0 ? 0 : 1;
}
