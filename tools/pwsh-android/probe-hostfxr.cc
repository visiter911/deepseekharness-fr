// SPDX-License-Identifier: Apache-2.0
// tools/pwsh-android/probe-hostfxr.cc —— 原生 hosting 路线的最小验证探针。
//
// 这个探针只做一件事：在**一个进程里**用 dlopen(libhostfxr.so) + hostfxr_main_startupinfo
// 跑两次托管宿主，用来回答两个问题：
//   1) 不设 LD_LIBRARY_PATH 时，.NET 的 CryptoNative 能不能找到我们放在同目录的
//      OpenSSL 3（先 dlopen 绝对路径 + RTLD_GLOBAL，再靠 SONAME 命中）；
//   2) hostfxr_main_startupinfo 能不能在同一个进程里被调用第二次
//      （PowerShell 会话常驻的前提）。
// 内核 src/tools/pwsh_hosted.cc 用的就是这里验证过的顺序。
//
// 用法（在 /data/local/tmp/pwsh_test 里）：
//   ./probe-hostfxr /data/local/tmp/pwsh_test /data/local/tmp/scripts /data/local/tmp/results
// 期望输出：
//   [crypto] ok / [ssl] ok / [fxr] ok
//   [run1] rc=0 exitCode=0 stdout=5
//   [run2] rc=0 exitCode=0 stdout=12
//   PROBE-OK
#include <dlfcn.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>

namespace {

using hostfxr_main_startupinfo_fn = int32_t (*)(int argc, const char** argv,
                                                const char* host_path,
                                                const char* dotnet_root,
                                                const char* app_path);

void* TryLoad(const std::string& path, int flags, const char* label) {
  void* handle = ::dlopen(path.c_str(), flags);
  if (handle == nullptr) {
    std::printf("[%s] FAIL %s: %s\n", label, path.c_str(), ::dlerror());
    return nullptr;
  }
  std::printf("[%s] ok %s\n", label, path.c_str());
  return handle;
}

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  std::ostringstream os;
  os << in.rdbuf();
  return os.str();
}

/// 从结果 JSON 里粗暴取出某个字段（探针不想引 JSON 库）。
std::string Field(const std::string& json, const std::string& key) {
  const std::string needle = "\"" + key + "\":";
  const std::size_t at = json.find(needle);
  if (at == std::string::npos) return "";
  std::size_t from = at + needle.size();
  if (from < json.size() && json[from] == '\"') {
    ++from;
    std::size_t to = from;
    while (to < json.size() && json[to] != '\"') {
      if (json[to] == '\\') ++to;
      ++to;
    }
    return json.substr(from, to - from);
  }
  std::size_t to = from;
  while (to < json.size() && json[to] != ',' && json[to] != '}') ++to;
  return json.substr(from, to - from);
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 4) {
    std::printf("usage: probe-hostfxr <pwsh_dir> <script_dir> <result_dir>\n");
    return 2;
  }
  const std::string dir = argv[1];
  const std::string scriptDir = argv[2];
  const std::string resultDir = argv[3];

  // ---- 1) 先把 4 个原生库以 RTLD_GLOBAL 载入 ----
  // 顺序：libc++_shared（libpsl-native 的依赖）-> libpsl-native -> libcrypto -> libssl。
  // 为什么必须先 libcrypto 再 libssl：libssl 的 DT_NEEDED 是 libcrypto.so.3，
  // 同目录不在默认搜索路径里，先把 crypto 全局载入才能解析。
  TryLoad(dir + "/libc++_shared.so", RTLD_NOW | RTLD_GLOBAL, "cxx");
  TryLoad(dir + "/libpsl-native.so", RTLD_NOW | RTLD_GLOBAL, "psl");
  TryLoad(dir + "/libcrypto.so.3", RTLD_NOW | RTLD_GLOBAL, "crypto");
  TryLoad(dir + "/libcrypto.so", RTLD_NOW | RTLD_GLOBAL, "crypto-plain");
  TryLoad(dir + "/libssl.so.3", RTLD_NOW | RTLD_GLOBAL, "ssl");
  TryLoad(dir + "/libssl.so", RTLD_NOW | RTLD_GLOBAL, "ssl-plain");

  void* fxr = TryLoad(dir + "/libhostfxr.so", RTLD_NOW | RTLD_LOCAL, "fxr");
  if (fxr == nullptr) return 1;
  auto main_fn = reinterpret_cast<hostfxr_main_startupinfo_fn>(
      ::dlsym(fxr, "hostfxr_main_startupinfo"));
  if (main_fn == nullptr) {
    std::printf("[fxr] FAIL no hostfxr_main_startupinfo: %s\n", ::dlerror());
    return 1;
  }
  std::printf("[fxr] symbol hostfxr_main_startupinfo resolved\n");

  const std::string appPath = dir + "/_pwsh_host.dll";
  const std::string hostPath = dir + "/_pwsh_host";

  int failures = 0;
  for (int round = 1; round <= 2; ++round) {
    const std::string scriptPath =
        scriptDir + "/probe" + std::to_string(round) + ".ps1";
    const std::string resultPath =
        resultDir + "/probe" + std::to_string(round) + ".json";
    ::unlink(resultPath.c_str());

    // argv[0] 必须是 app dll 路径（hostfxr 按它去找 deps.json / runtimeconfig.json）。
    const char* args[] = {appPath.c_str(), "--script-file", scriptPath.c_str(),
                          "--out-file", resultPath.c_str(), "--cwd", scriptDir.c_str()};
    const int rc = main_fn(6, const_cast<const char**>(args), hostPath.c_str(),
                           dir.c_str(), appPath.c_str());
    const std::string json = ReadFile(resultPath);
    std::printf("[run%d] rc=%d exitCode=%s stdout=%s stderr=%s\n", round, rc,
                Field(json, "exitCode").c_str(), Field(json, "stdout").c_str(),
                Field(json, "stderr").c_str());
    if (rc != 0) ++failures;
    if (Field(json, "stdout").empty()) ++failures;
  }

  std::printf(failures == 0 ? "PROBE-OK\n" : "PROBE-FAIL(%d)\n", failures);
  return failures == 0 ? 0 : 1;
}
