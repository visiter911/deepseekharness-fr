// SPDX-License-Identifier: Apache-2.0
// src/tools/pwsh_hosted.cc —— 进程内托管 PowerShell 7 的 Android 实现。
//
// 路线（模拟器实测，见 tools/pwsh-android/README.md 第 6/10 节）：
//   父进程（内核）fork -> 子进程 dlopen(<pwsh>/libhostfxr.so)
//   -> dlsym(hostfxr_main_startupinfo) -> 传入显式 assembly 路径
//   -> 托管宿主 _pwsh_host.dll **常驻**，开一次 runspace 后循环收请求。
//
// v1（每条命令一个 fork）的问题：CoreCLR + runspace 冷启动全在每条命令里重来，
// 模拟器上一条 `2+3` 要 14-21 s。v2 把它们挪到「第一次 Run 时付一次」：
//   第一次 Run -> fork + --serve <run-dir> -> 等 <run-dir>/ready
//   之后每条命令 -> 写 req.json -> 轮询 resp.json（5 ms 粒度）
// 实测热路径 0.1-0.3 s（README 第 10 节）。
//
// 为什么不是进程内 hosting：
//   hostfxr 的 hosting 组件在一个进程里只能初始化一次（实测第二次调用返回
//   "Hosting components are already initialized. Re-initialization to execute
//   an app is not allowed."）。但**子进程内部**可以反复执行脚本，所以只要
//   hosting 发生在 fork 出来的子进程里、且子进程常驻，这条限制就不成立。
//
// 为什么子进程不 execve：
//   Android untrusted_app 域禁止 execve App 私有目录里的 ELF
//   （实测 avc: denied { execute_no_trans }）。fork 之后直接在同一进程里
//   dlopen + 调 hostfxr 就是唯一可行路径。
//
// 为什么请求/响应走文件而不是 argv/管道：
//   argv 要过两层转义（壳 + hostfxr），管道要在 Android 上额外验证 SELinux
//   与 fd 继承。文件邮箱只有一次 UTF-8 编码，且天然免并发（单槽 + rename
//   原子替换）。见 tools/pwsh-android/README.md 第 5 节。
#if defined(__has_include)
#if __has_include("dsh/tools/pwsh_hosted.h")
#include "dsh/tools/pwsh_hosted.h"

#include "dsh/tools/pwsh_output_spill.h"
#include "dsh/tools/pwsh_retry_policy.h"
#else
#include "include/dsh/tools/pwsh_hosted.h"
#endif
#else
#include "dsh/tools/pwsh_hosted.h"
#endif

// 桌面（Windows / MSVC / MinGW）没有这套 POSIX 原语，也不该为了「手机上跑
// pwsh」把桌面构建搞崩。桌面侧只保留一个「永远不可用」的空壳实现
// （文件末尾的 #else 分支），返回可读原因，engine.cc 不需要按平台分叉。
// 允许外部用 -DDSH_PWSH_HOSTED_ENABLED=0 强制走空壳分支（只用于本机
// 「空壳分支能不能编过」的自检）。正常构建不会定义它。
#ifndef DSH_PWSH_HOSTED_ENABLED
#if !defined(_WIN32)
// 非 Windows 的 POSIX（Android / Linux / macOS 桌面）都编译真实实现：
// 它对开发机自测有用（同一份产物目录可以直接 dlopen），Android 只是
// 「不能 execve App 私有目录」的那一端。
#define DSH_PWSH_HOSTED_ENABLED 1
#else
#define DSH_PWSH_HOSTED_ENABLED 0
#endif
#endif

#if DSH_PWSH_HOSTED_ENABLED
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <random>
#include <sstream>
#include <string>
#include <vector>

namespace dsh {
namespace tools {
namespace {

// 与 shell 工具相同的口径：缺省 120 s，上限 600 s。
constexpr std::int64_t kDefaultTimeoutMs = 120000;
constexpr std::int64_t kMaxTimeoutMs = 600000;
// 输出上限与 shell 工具对齐：每根流 64,000 B，保留尾部（见 pwsh_output_spill.h）。
constexpr std::size_t kOutputCap = kPwshOutputCap;
// 响应轮询粒度：5 ms。够快（用户感知不到）又不把 CPU 打满；Android 上
// FileSystemWatcher/inotify 有限制且不稳，所以一律轮询（见 README 第 10 节）。
constexpr std::int64_t kPollIntervalUs = 5 * 1000;
// 等子进程就绪（ready 文件）的预算：**不含**在单条命令的 timeout_ms 里。
// 理由：这条预算付的是 CoreCLR + runspace 冷启动（实测 14-21 s），与「命令
// 跑多久」是两件事；把它算进 timeout_ms 会让一条 1.5 s 超时的命令在冷启动
// 阶段就被杀，永远杀不到真正该杀的那次执行。
constexpr std::int64_t kChildReadyTimeoutMsDefault = 60000;

/// 等 ready 的预算（毫秒）。
///
/// 默认 60000；`DSH_PWSH_READY_TIMEOUT_MS` 可以覆盖 —— **仅给测试用**：
/// 「等 ready 期间按停止」这条路径要等满预算才出事，真跑 60 s 的单测不可接受，
/// 所以测试把预算调小、并让宿主故意不写 ready 来稳定复现。产品行为不变。
std::int64_t ChildReadyTimeoutMs() {
  static const std::int64_t kOverride = []() {
    const char* raw = ::getenv("DSH_PWSH_READY_TIMEOUT_MS");
    if (raw == nullptr) return kChildReadyTimeoutMsDefault;
    const std::int64_t parsed = std::atoll(raw);
    return parsed > 0 ? parsed : kChildReadyTimeoutMsDefault;
  }();
  return kOverride;
}
// 空闲回收：超过 10 分钟没命令就主动关掉子进程，别让一个 100 MB 级的
// CoreCLR 常驻进程一直占着内存。常数写死（与 App 生命周期无关）：
// 冷启动最坏 20 s，回收后再来一条命令的代价是「一次冷启动」，可以接受。
constexpr std::int64_t kIdleReclaimMs = 10 * 60 * 1000;
// 优雅 shutdown 的等待上限；超时直接 SIGKILL。
constexpr std::int64_t kShutdownGraceMs = 3000;

/// hostfxr 的签名（只声明本文件用到的两个 ABI）。
using hostfxr_main_startupinfo_fn = int32_t (*)(int argc, const char** argv,
                                                const char* host_path,
                                                const char* dotnet_root,
                                                const char* app_path);
using hostfxr_main_fn = int32_t (*)(int argc, const char** argv);

std::int64_t NowMs() {
  struct timespec ts {};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<std::int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

bool IsRegularFile(const std::filesystem::path& path) {
  std::error_code ec;
  return std::filesystem::is_regular_file(path, ec);
}

std::string Join(const std::filesystem::path& dir, const char* name) {
  return (dir / name).string();
}

/// fork 子进程要用的「启动装备」：父进程探测时就解析好的函数指针。
///
/// 为什么要提前解析：dlopen/dlsym 在父进程里做一次就够，fork 之后子进程
/// 继承同一份映射。子进程里再 dlopen 会多走一遍动态器（实测多 0-180 ms，
/// 不重要，但没必要）。
struct HostFxr {
  void* handle = nullptr;
  hostfxr_main_startupinfo_fn startupinfo = nullptr;
};

HostFxr LoadHostFxr(const std::filesystem::path& dir) {
  HostFxr out;
  const std::string path = Join(dir, "libhostfxr.so");
  // RTLD_LOCAL：hostfxr 不需要把符号灌进全局命名空间，也没有别的库要按
  // SONAME 找它。（libssl/libcrypto 才是需要 RTLD_GLOBAL 的那两个。）
  out.handle = ::dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
  if (out.handle == nullptr) return out;
  out.startupinfo = reinterpret_cast<hostfxr_main_startupinfo_fn>(
      ::dlsym(out.handle, "hostfxr_main_startupinfo"));
  return out;
}

/// 读一个结果 JSON 的字符串字段（只支持本宿主写出的那几种形状）。
///
/// 不引 Json 解析器：结果文件的键固定、值都是本宿主自己转义过的，
/// 用 dsh::Json::Parse 也行，但那要把整段文本再解析一次（1 MiB 输出的
/// 情况下不值得）。这里按 "key": 定位再按 JSON 转义规则还原。
std::string JsonStringField(const std::string& json, const std::string& key) {
  const std::string needle = std::string("\"") + key + "\":\"";
  const std::size_t at = json.find(needle);
  if (at == std::string::npos) return std::string();
  std::string out;
  std::size_t i = at + needle.size();
  while (i < json.size()) {
    const char c = json[i];
    if (c == '"') break;
    if (c == '\\' && i + 1 < json.size()) {
      const char next = json[i + 1];
      switch (next) {
        case 'n': out.push_back('\n'); break;
        case 'r': out.push_back('\r'); break;
        case 't': out.push_back('\t'); break;
        case 'b': out.push_back('\b'); break;
        case 'f': out.push_back('\f'); break;
        case '"': out.push_back('"'); break;
        case '\\': out.push_back('\\'); break;
        case 'u': {
          // \uXXXX：只处理 BMP，够用了（不成对的代理对会被当普通字符）。
          if (i + 5 < json.size()) {
            const std::string hex = json.substr(i + 2, 4);
            unsigned value = 0;
            if (std::sscanf(hex.c_str(), "%x", &value) == 1) {
              // 直接写 UTF-8（超过 0x7F 的两/三字节形式）。
              if (value < 0x80) {
                out.push_back(static_cast<char>(value));
              } else if (value < 0x800) {
                out.push_back(static_cast<char>(0xC0 | (value >> 6)));
                out.push_back(static_cast<char>(0x80 | (value & 0x3F)));
              } else {
                out.push_back(static_cast<char>(0xE0 | (value >> 12)));
                out.push_back(static_cast<char>(0x80 | ((value >> 6) & 0x3F)));
                out.push_back(static_cast<char>(0x80 | (value & 0x3F)));
              }
              i += 6;
              continue;
            }
          }
          out.push_back(c);
          break;
        }
        default: out.push_back(next); break;
      }
      i += 2;
      continue;
    }
    out.push_back(c);
    ++i;
  }
  return out;
}

/// 读一个结果 JSON 的整数字段。
int JsonIntField(const std::string& json, const std::string& key, int fallback) {
  const std::string needle = std::string("\"") + key + "\":";
  const std::size_t at = json.find(needle);
  if (at == std::string::npos) return fallback;
  std::size_t i = at + needle.size();
  std::string digits;
  while (i < json.size() && (json[i] == '-' || (json[i] >= '0' && json[i] <= '9'))) {
    digits.push_back(json[i]);
    ++i;
  }
  if (digits.empty()) return fallback;
  return std::atoi(digits.c_str());
}

/// 把 pwsh 目录里的原生库预先载入**本进程**（RTLD_GLOBAL）。
///
/// 为什么必须先做这件事：.NET 托管层是用 DllImport 裸名去 dlopen 这些库的
/// （"libpsl-native" / "libssl.so" / "libcrypto.so"），而 dlopen 的裸名查找
/// 走的是 ld.so 的搜索路径 —— App 私有目录不在那里面，Android 又禁止把
/// LD_LIBRARY_PATH 指过去（untrusted_app 的 namespace 限制）。
/// 所以先在父进程里用**绝对路径** + RTLD_GLOBAL 载入，之后托管层的裸名
/// dlopen 会按 SONAME 命中已经载入的映射。
///
/// 顺序有依赖：libpsl-native 的 DT_NEEDED 是 libc++_shared.so；libssl 的
/// DT_NEEDED 是 libcrypto.so.3。先载被依赖者再载依赖者，否则动态器按 SONAME
/// 找不到（同目录不在搜索路径里）。
///
/// 实测缺任何一个的后果：
///   libpsl-native  -> PSSysLogProvider 静态构造抛 TypeInitializationException，
///                     所有命令都失败（这条踩过，探针里就是它）；
///   libssl/libcrypto（且必须 OpenSSL 3，bionic 自带的是 BoringSSL）
///                  -> SIGABRT "Cannot get required symbol a2d_ASN1_OBJECT"。
///
/// @returns 失败原因；全成功返回空串。
std::string PreloadNativeLibs(const std::filesystem::path& dir) {
  struct Item {
    const char* name;
    bool required;
  };
  // required=false 的条目允许缺失（比如裁剪得只剩最低限度的安装）。
  static const Item kItems[] = {
      {"libc++_shared.so", false},
      {"libpsl-native.so", true},
      {"libcrypto.so.3", false},
      {"libcrypto.so", true},
      {"libssl.so.3", false},
      {"libssl.so", true},
  };
  std::string failure;
  for (const Item& item : kItems) {
    const std::string path = (dir / item.name).string();
    if (::dlopen(path.c_str(), RTLD_NOW | RTLD_GLOBAL) == nullptr) {
      const std::string why = std::string(item.name) + ": " + ::dlerror();
      if (item.required && failure.empty()) failure = why;
      // 非必需项失败不致命：有的安装只裁到最低限度也能跑。
      ::dlerror();  // 清掉错误状态，避免串到下一个 dlopen 的报错里
    }
  }
  return failure;
}

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  std::ostringstream os;
  os << in.rdbuf();
  return os.str();
}

/// 收口一根流：超过 64,000 B 保留尾部、补提示，并把**完整输出**落盘（spill）。
/// 短输出原样返回且不建文件（与 shell 工具同一口径，见 pwsh_output_spill.h）。
/// @param text  托管宿主一次性给的完整输出。
/// @param stem  文件名前缀（区分 stdout/stderr）。
/// @param out   写回落盘路径（空 = 没落盘）。
std::string CapTail(std::string text, const std::string& stem, std::string* out_spill_path) {
  const PwshSpillOutcome outcome = CollapsePwshOutput(text, PwshHosted::SpillDir(), stem);
  if (out_spill_path != nullptr) *out_spill_path = outcome.spill_path;
  return outcome.text;
}

/// 原子写文件：先写 <path>.tmp 再 rename。

/// 为什么必须原子：请求方（内核）与响应方（常驻子进程）是两个人，读的一侧
/// 可能正好落在写的中间，读到半截 JSON 就会把一条好命令当成坏请求。rename
/// 在同一文件系统上是原子的，读方要么看到旧文件、要么看到完整的新文件。
/// 注意用 std::rename（POSIX 语义：目标已存在时直接覆盖，不报错）。
bool WriteFileAtomic(const std::string& path, const std::string& content) {
  const std::string tmp = path + ".tmp";
  {
    std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
    if (!f) return false;
    f << content;
    if (!f.flush()) return false;
  }
  if (std::rename(tmp.c_str(), path.c_str()) != 0) {
    ::unlink(tmp.c_str());
    return false;
  }
  return true;
}

/// 删文件，失败不管（对端可能正在读/删同一个文件）。
void UnlinkQuiet(const std::string& path) {
  if (!path.empty()) ::unlink(path.c_str());
}

/// 非阻塞收尸：子进程已经退出就把它收掉并给出退出码。
///
/// 为什么不能用 kill(pid, 0) 判活：pid 被回收后内核会把同一个号发给别的
/// 进程，kill(pid,0) 于是「活着」但其实是别人，而这里要的是「我 fork 的
/// 那个子进程还在不在」。waitpid(WNOHANG) 是唯一可信的判据。
/// @param exit_code 已退出时写入退出码；被信号终止时写 **-（信号号）**。
/// @param detail    可选：写一句人能读的原因（区分「正常退出」与「被信号杀掉」）。
/// @returns true = 已退出；false = 还在跑 / pid 无效。
///
/// 为什么要带信号号：旧实现把「被信号终止」折成 -1，于是报错只说
/// "exit -1"。这个数字**不可能**是真实退出码（wai 状态里 exit code 只有 0-255），
/// 它同时掩盖了两种完全不同的故障：
///   * SIGKILL(9)  —— 常见于 LMK 内存回收 / 用户手动杀
///   * SIGSEGV(11) / SIGABRT(6) —— CoreCLR 自身崩溃
/// 真机上的偶发 "exit -1" 因此完全无法定位。现在把它显式区分出来。
bool ReapChild(std::int64_t pid, int* exit_code, std::string* detail = nullptr) {
  if (exit_code != nullptr) *exit_code = -1;
  if (detail != nullptr) detail->clear();
  if (pid <= 0) return false;
  int status = 0;
  const pid_t waited = ::waitpid(static_cast<pid_t>(pid), &status, WNOHANG);
  if (waited != static_cast<pid_t>(pid)) return false;
  if (WIFEXITED(status)) {
    if (exit_code != nullptr) *exit_code = WEXITSTATUS(status);
    if (detail != nullptr) {
      *detail = "进程正常退出，退出码 " + std::to_string(WEXITSTATUS(status));
    }
    return true;
  }
  if (WIFSIGNALED(status)) {
    const int sig = WTERMSIG(status);
    if (exit_code != nullptr) *exit_code = -sig;  // 负数表示「被信号 N 杀掉」
    if (detail != nullptr) {
      // SIGKILL 在 Android 上几乎总是 LMK（Low Memory Killer）或用户手动杀；
      // 其余信号说明宿主自身崩了。这两种的处理方式完全不同，必须区分。
      if (sig == SIGKILL) {
        *detail =
            "常驻宿主被 SIGKILL 杀掉（信号 9）：通常是系统内存回收（LMK）"
            "或用户/系统手动杀死进程；不是脚本错误";
      } else if (sig == SIGSEGV) {
        *detail = "常驻宿主段错误（SIGSEGV / 信号 11）：CoreCLR 自身崩溃";
      } else if (sig == SIGABRT) {
        *detail = "常驻宿主被中止（SIGABRT / 信号 6）：CoreCLR 断言失败或未捕获异常";
      } else {
        *detail = "常驻宿主被信号 " + std::to_string(sig) + " 终止";
      }
    }
    return true;
  }
  // 既非正常退出也非信号终止（极少见，例如 stopped 后又被 wait）。
  if (detail != nullptr) *detail = "常驻宿主状态异常（wait 状态既非退出也非信号）";
  return true;
}

}  // namespace

PwshHosted::PwshHosted(std::filesystem::path install_dir)
    : install_dir_(std::move(install_dir)) {
  // 邮箱子目录名在**构造时**定下来（不是每次 Run 现算）：同一个实例的所有
  // 请求/响应必须落在同一个目录里，而同一个进程里可以有多个实例（Engine
  // 与工具各一个），它们共用同一个 pwsh 安装目录 —— 见头文件 run_dir_ 的注释。
  static std::atomic<unsigned long long> counter{0};
  const unsigned long long n = counter.fetch_add(1);
  std::random_device rd;
  const unsigned long long salt = static_cast<unsigned long long>(rd());
  run_token_ = std::to_string(static_cast<long long>(::getpid())) + "-" +
               std::to_string(n) + "-" + std::to_string(salt);
  // 邮箱路径也在构造时算好：Run 里只做 create_directories。这样 run_dir_ 是
  // 只读的常量，不会被并发 Run 同时改（std::string 的并发赋值是数据竞争）。
  run_dir_ = Join(install_dir_, ".run") + "/" + run_token_;
}

PwshHosted::~PwshHosted() {
  // 析构时关掉常驻子进程：Engine 停掉之后还留着一个 100 MB 级的 CoreCLR
  // 进程是纯粹的浪费（而且 Android 上它可能被当成「App 泄漏的子进程」）。
  Shutdown();
}

void PwshHosted::Invalidate() {
  std::lock_guard<std::mutex> lock(avail_mu_);
  avail_checked_ = false;
  avail_ = PwshAvailability();
}

PwshAvailability PwshHosted::Available() {
  std::lock_guard<std::mutex> lock(avail_mu_);
  // 只有**成功**结果才值得永久缓存。
  //
  // 旧实现无论成败都置 avail_checked_=true，于是两种偶发故障都会被钉死：
  //   * 首次探测恰好赶上内存紧张/权限抖动 -> dlopen 失败 -> 之后永远报
  //     「无法加载 libhostfxr.so」，直到 App 重启；
  //   * 反过来：首次成功但随后子进程被 LMK 杀掉 -> available 仍是 true，
  //     fork 出来的新子进程又立刻被杀 -> 报 "exit -1"，完全看不出是内存问题。
  // 失败不缓存，下次调用重新探测；成功才缓存（省掉重复的 dlopen 开销）。
  if (avail_checked_ && avail_.available) return avail_;
  avail_ = PwshAvailability();
  avail_.install_dir = install_dir_.string();

  if (install_dir_.empty()) {
    avail_.reason = "未配置 pwsh 安装目录";
    return avail_;
  }
  std::error_code ec;
  if (!std::filesystem::is_directory(install_dir_, ec)) {
    avail_.reason = "安装目录不存在：" + install_dir_.string();
    return avail_;
  }

  // 必备文件。缺哪个就报哪个 —— 这是用户唯一能据此自己修的信息
  // （比如只解压了一半，或者 zip 里的架构不对）。
  struct Needed {
    const char* name;
    const char* why;
  };
  static const Needed kNeeded[] = {
      {"libhostfxr.so", ".NET 的 hostfxr 加载器"},
      {"libcoreclr.so", "CoreCLR 运行时本体"},
      {"_pwsh_host.dll", "托管宿主程序集"},
      {"_pwsh_host.runtimeconfig.json", "托管宿主的运行时配置"},
      {"libssl.so", "OpenSSL 3（Android 自带的 BoringSSL 缺 a2d_ASN1_OBJECT）"},
      {"libpsl-native.so", "PowerShell 的 PSSysLogProvider 依赖"},
      {"Modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psd1",
       "内置命令清单（缺了连 Get-ChildItem 都没有）"},
  };
  for (const Needed& item : kNeeded) {
    if (!IsRegularFile(install_dir_ / item.name)) {
      avail_.reason = std::string("缺少 ") + item.name + "（" + item.why + "）";
      return avail_;
    }
  }

  // 原生库预载：必须在**本进程**里做，而不是只靠子进程。
  //
  // 为什么要放在 Available() 里：托管层是裸名 dlopen 这些库的，裸名查找
  // 看的是 ld.so 的搜索路径，App 私有目录不在其中。先在父进程用绝对路径
  // + RTLD_GLOBAL 载入，fork 出来的子进程继承同一份映射，托管层的裸名
  // dlopen 就会按 SONAME 命中它。（实测只靠 LD_LIBRARY_PATH 是不行的：
  // Android 上 untrusted_app 改不了这个变量，adb shell 下才有效。）
  const std::string preload_reason = PreloadNativeLibs(install_dir_);
  if (!preload_reason.empty()) {
    avail_.reason = "无法预载原生库（" + preload_reason + "）";
    return avail_;
  }

  // dlopen + dlsym：确认 libhostfxr.so 与 App 的 ABI 兼容（架构装错时
  // dlopen 会拿 "wrong ELF class" 之类的原因失败）。
  const HostFxr fxr = LoadHostFxr(install_dir_);
  if (fxr.handle == nullptr) {
    avail_.reason = std::string("无法加载 libhostfxr.so：") + ::dlerror();
    return avail_;
  }
  if (fxr.startupinfo == nullptr) {
    avail_.reason = std::string("libhostfxr.so 里没有 hostfxr_main_startupinfo：") +
                    ::dlerror();
    return avail_;
  }
  avail_.available = true;
  avail_checked_ = true;  // 只在成功时钉住缓存（失败下次重探）
  return avail_;
}

std::int64_t PwshHosted::child_pid() const noexcept { return child_pid_.load(); }

void PwshHosted::Shutdown() {
  std::lock_guard<std::mutex> lock(run_mu_);
  ShutdownLocked();
}

void PwshHosted::ShutdownLocked() {
  const std::int64_t pid = child_pid_.exchange(-1);
  const std::string req_path = run_dir_.empty() ? std::string() : run_dir_ + "/req.json";
  if (pid <= 0) {
    // 没有子进程也要清邮箱：可能留着上一次（被 SIGKILL 的）子进程的 req.json。
    UnlinkQuiet(req_path);
    if (!run_dir_.empty()) {
      UnlinkQuiet(run_dir_ + "/ready");
      UnlinkQuiet(run_dir_ + "/resp.json");
      UnlinkQuiet(run_dir_ + "/resp.json.tmp");
    }
    return;
  }

  // 优雅关：先发一条 shutdown 请求，给它几秒自己退（runspace.Close() 干净些）。
  int code = -1;
  if (!ReapChild(pid, &code)) {
    // id 用 req_seq_+1 而不是 req_seq_：shutdown 不该消耗调用方的序号，
    // 但子进程按「id 必须比上一个大」判新，所以随便给一个更大的就行。
    const std::string shutdown_req =
        std::string("{\"id\":") + std::to_string(req_seq_ + 1) +
        ", \"script\": null, \"shutdown\": true}";
    (void)WriteFileAtomic(req_path, shutdown_req);
    const std::int64_t deadline = NowMs() + kShutdownGraceMs;
    for (;;) {
      if (ReapChild(pid, &code)) break;
      if (NowMs() >= deadline) {
        ::kill(static_cast<pid_t>(pid), SIGKILL);
        ::waitpid(static_cast<pid_t>(pid), nullptr, 0);
        break;
      }
      ::usleep(kPollIntervalUs);
    }
  }
  UnlinkQuiet(req_path);
  UnlinkQuiet(req_path + ".tmp");
  if (!run_dir_.empty()) {
    UnlinkQuiet(run_dir_ + "/resp.json");
    UnlinkQuiet(run_dir_ + "/resp.json.tmp");
    UnlinkQuiet(run_dir_ + "/ready");
  }
}

Status PwshHosted::EnsureChildLocked(CancelProbe cancel) {
  // 1) 空闲回收：常驻进程自己也吃内存，超过 kIdleReclaimMs 没命令就关掉。
  //    放在这里而不是单开一条后台线程：Run 是唯一的使用者，检查点就在它
  //    入口，没必要为了一个 10 分钟的判据起线程。
  if (child_pid_.load() > 0 && last_used_ms_ > 0 &&
      NowMs() - last_used_ms_ >= kIdleReclaimMs) {
    ShutdownLocked();
  }

  // 2) 已有子进程：确认它还活着（子进程崩溃 / 被 kill -9 都要在这里认出来，
  //    否则下一次 Run 会写请求给一个死进程，然后白等到 timeout）。
  const std::int64_t old_pid = child_pid_.load();
  if (old_pid > 0) {
    int code = -1;
    if (!ReapChild(old_pid, &code)) return Status();  // 还活着，直接用
    child_pid_.store(-1);
    UnlinkQuiet(run_dir_ + "/req.json");
    UnlinkQuiet(run_dir_ + "/ready");
    UnlinkQuiet(run_dir_ + "/resp.json");
  }

  // 3) 起一个新的常驻子进程。
  std::error_code ec;
  std::filesystem::create_directories(run_dir_, ec);
  if (ec) return Status::Error(ErrorCode::kIo, "无法创建运行目录：" + run_dir_);

  // 每次起新进程都把邮箱清空：里面不会有能在新进程上生效的东西。
  UnlinkQuiet(run_dir_ + "/ready");
  UnlinkQuiet(run_dir_ + "/req.json");
  UnlinkQuiet(run_dir_ + "/req.json.tmp");
  UnlinkQuiet(run_dir_ + "/resp.json");
  UnlinkQuiet(run_dir_ + "/resp.json.tmp");

  // 调 hostfxr 的 argv：argv[0] 必须是 app dll 的绝对路径。
  // hostfxr 按它推出同目录的 deps.json / runtimeconfig.json。
  const std::string appPath = Join(install_dir_, "_pwsh_host.dll");
  const std::string hostPath = Join(install_dir_, "_pwsh_host");
  const std::string dirStr = install_dir_.string();
  // cwd 固定为安装目录：**不要**在这里 chdir，也不要让 --serve 的响应写相对路径。
  // Android 上进程 cwd 可能已经被前面某次 Set-Location 的旧逻辑改过，用绝对
  // 路径一切就都确定（踩过：--serve 写 resp.json.tmp 报 not found，因为托管侧
  // 的 File.Move 目标被解析成相对路径）。
  const std::vector<std::string> argStore = {appPath, "--serve", "--run-dir", run_dir_};
  std::vector<const char*> argv;
  argv.reserve(argStore.size());
  for (const std::string& s : argStore) argv.push_back(s.c_str());

  // fork 前把 stdio 刷干净：缓冲区会被子进程整体继承（踩过，输出重复三遍）。
  std::fflush(stdout);
  std::fflush(stderr);

  const pid_t pid = ::fork();
  if (pid < 0) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         std::string("fork 失败：") + std::strerror(errno));
  }
  if (pid == 0) {
    // ---- 子进程：把自己变成常驻服务，正常情况下永不返回 ----
    // 关掉父进程的标准输出/错误？不：托管宿主的 Console 会写这里，而启动
    // 阶段的 .NET 诊断信息掉进 logcat 反而有用。保留原样。
    // 子进程再兜一次预载：fork 是当前线程的副本，若 Available() 由别的线程
    // 先跑过，父进程的映射表同样是进程级的（dlopen 的效果对所有线程可见），
    // 所以这里通常全部命中缓存（毫秒级）。真重复载入也无害。
    (void)PreloadNativeLibs(install_dir_);
    // PowerShell 的 runspace 初始化会往 $HOME 写缓存/配置：Android 上父进程
    // 的 HOME 是空串，于是它退到 "/"（只读），抛 IOException: Read-only file
    // system，再被包成 PSSysLogProvider 的 TypeInitializationException。
    // 实测直接跑托管宿主（带 HOME/XDG_CACHE_HOME）能算出 5，不带就炸——所以
    // 这里把子进程的两个环境变量钉到插件安装目录下的可写位置。
    const std::string pwsh_home = (install_dir_ / "home").string();
    const std::string pwsh_cache = (install_dir_ / "home" / ".cache").string();
    (void)::mkdir(pwsh_home.c_str(), 0700);
    (void)::mkdir(pwsh_cache.c_str(), 0700);
    ::setenv("HOME", pwsh_home.c_str(), 1);
    ::setenv("XDG_CACHE_HOME", pwsh_cache.c_str(), 1);
    // 稳定 bin 目录：<home>/bin（= install_dir 的上一级 = <home>，与 dsh/python 同根）。
    // Flutter 的 PythonInstaller 在这里写 python3/python wrapper；这里把它前置进 PATH，
    // 于是 pwsh 里 `python3` 直接可用（wrapper 用 exec 绝对路径 + LD_LIBRARY_PATH，
    // 不依赖 PATH 解析，也不受 <pwsh>/home/bin 重装影响）。
    {
      const std::filesystem::path stable_bin = install_dir_.parent_path() / "bin";
      std::error_code ec_bin;
      if (std::filesystem::is_directory(stable_bin, ec_bin)) {
        const std::string bin_dir = stable_bin.string();
        const char* old_path = ::getenv("PATH");
        const std::string new_path =
            bin_dir + ":" + (old_path != nullptr ? old_path : "");
        ::setenv("PATH", new_path.c_str(), 1);
      }
    }
    const HostFxr fxr = LoadHostFxr(install_dir_);
    if (fxr.handle == nullptr || fxr.startupinfo == nullptr) {
      // 子进程不写 ready 文件，父进程会按「等不到就绪」报错。
      ::_exit(120);
    }
    // 这里**通常永不返回**：托管侧 --serve 会一直循环到 shutdown 请求或被杀。
    const int rc = fxr.startupinfo(static_cast<int>(argv.size()), argv.data(),
                                   hostPath.c_str(), dirStr.c_str(), appPath.c_str());
    std::fflush(stdout);
    std::fflush(stderr);
    ::_exit((rc >= 0 && rc <= 255) ? rc : 121);
  }

  // ---- 父进程：等 ready 文件（runspace 开成功）----
  //
  // 这一步付的是 CoreCLR + runspace 冷启动（模拟器实测 14-21 s，真机更快）。
  // 用一个独立的预算（ChildReadyTimeoutMs，默认 60000），**不**消耗这一次命令的 timeout_ms
  // （理由见该常数的注释）。
  const std::int64_t started = NowMs();
  const std::string ready_path = run_dir_ + "/ready";
  for (;;) {
    if (IsRegularFile(ready_path)) break;
    // 冷启动本身可能很久（实测模拟器 87 s），而用户随时可能点停止；
    // 旧实现只在这一步之后的「响应等待」里查取消，于是 --serve 还没 ready 时
    // 点停止没有任何效果，只能等满 ready 预算再报「没有就绪」。
    if (cancel != nullptr && cancel()) {
      ::kill(pid, SIGKILL);
      ::waitpid(pid, nullptr, 0);
      child_pid_.store(-1);
      UnlinkQuiet(run_dir_ + "/ready");
      UnlinkQuiet(run_dir_ + "/req.json");
      UnlinkQuiet(run_dir_ + "/req.json.tmp");
      UnlinkQuiet(run_dir_ + "/resp.json");
      UnlinkQuiet(run_dir_ + "/resp.json.tmp");
      return Status::Error(ErrorCode::kDisconnected, "pwsh: 已按用户停止中止（宿主尚未就绪）");
    }
    int code = -1;
    std::string why;
    if (ReapChild(pid, &code, &why)) {
      child_pid_.store(-1);
      // 旧文本只有 "exit -1"，真机上偶发时完全查不出原因。现在带上
      // 「正常退出（码 N）」或「被信号 N 杀掉 + 那个信号的现实含义」。
      return Status::Error(ErrorCode::kUnsupported,
                           "pwsh 常驻宿主启动失败（" + why + "）");
    }
    const std::int64_t budget = ChildReadyTimeoutMs();
    if (NowMs() - started >= budget) {
      ::kill(pid, SIGKILL);
      ::waitpid(pid, nullptr, 0);
      child_pid_.store(-1);
      return Status::Error(ErrorCode::kGatewayInternal,
                           "pwsh 常驻宿主在 " + std::to_string(budget) +
                               " ms 内没有就绪");
    }
    ::usleep(kPollIntervalUs);
  }
  child_pid_.store(static_cast<std::int64_t>(pid));
  return Status();
}

PwshResult PwshHosted::Run(const std::string& script, std::int64_t timeout_ms,
                           const std::string& cwd, CancelProbe cancel) {
  PwshResult out;
  const PwshAvailability avail = Available();
  if (!avail.available) {
    out.status = Status::Error(ErrorCode::kUnsupported, avail.reason);
    return out;
  }
  if (timeout_ms <= 0) timeout_ms = kDefaultTimeoutMs;
  if (timeout_ms > kMaxTimeoutMs) timeout_ms = kMaxTimeoutMs;

  // 文件邮箱放在安装目录旁边（<dir>/.run/<实例名>）：那里一定是可写的
  // （App 私有目录），且不污染用户的 home。路径本身在构造函数里算好了。
  std::error_code ec;
  std::filesystem::create_directories(run_dir_, ec);
  if (ec) {
    out.status = Status::Error(ErrorCode::kIo, "无法创建运行目录：" + run_dir_);
    return out;
  }

  // 串行化：文件邮箱是单槽的，第二个调用必须排队（注释见头文件 run_mu_）。
  std::lock_guard<std::mutex> lock(run_mu_);

  // cwd 一定是绝对路径（相对路径会让子进程的 Set-Location 出现两种解释）。
  std::string cwdArg = cwd;
  if (!cwdArg.empty()) {
    std::error_code cec;
    if (!std::filesystem::is_directory(cwdArg, cec)) cwdArg.clear();
  }

  // 请求序号单调递增（跨子进程重启也不回退）：响应里带同一个 id，用来把
  // 「上一次超时后迟到的响应」认出来丢掉，而不是错当成新命令的结果。
  const std::int64_t id = ++req_seq_;

  // ---- 最多两次尝试 ----
  //
  // 为什么要重试：外部 kill -9 与「父进程判活」之间有一个极窄的窗口 ——
  // EnsureChildLocked 刚确认子进程还活着，子进程就被杀掉了，请求写进邮箱
  // 后没人处理。这不是使用者的错（命令本身没问题），所以重试一次比直接报
  // 「常驻宿主意外退出」更合理。代价是极端情况下命令可能被执行两遍（第一次
  // 跑到一半宿主就崩了）；对一个「跑 shell 命令」的工具，这个代价远小于
  // 「命令莫名失败」。
  bool timed_out = false;
  bool cancelled = false;
  std::string response;
  // 子进程死亡的人话原因（区分正常退出 / 被哪个信号杀掉）。
  // 声明在重试循环外：两次尝试都没成功时，这条原因要拼进最终错误里。
  std::string child_death_why;
  // 是否允许「宿主死了就重跑同一脚本」：
  //
  // 旧实现无条件重试一次（attempt < 2）。问题是宿主可能**已经执行过**这条脚本才死
  // （例如 `[Environment]::Exit(0)`、CoreCLR abort、LMK 杀掉宿主）：重跑等于把一条有
  // 副作用的命令执行两遍，而且第二次常常能成功（新的宿主、干净的 runspace），于是
  // 调用方只看到一句「已自动重启并重试」，把真正的原因（信号 N）淹掉 —— 1.9.29
  // session-9dd03fea 里 19 条 SIGABRT 全是这种形态。
  //
  // 现在的判定：只有**请求还没递交给宿主**（本轮没有写完 req.json，宿主在
  // EnsureChildLocked 阶段就失败）时不重试；一旦 req.json 写出去了，宿主就有
  // 可能已经执行脚本，重试一律不做，改为一句话把原因报给调用方。
  for (int attempt = 0; attempt < 2; ++attempt) {
    // ① 等 ready 之前先看一次：用户可能在上一条命令结束后就按了停止。
    if (cancel != nullptr && cancel()) {
      out.cancelled = true;
      out.exit_code = -1;
      out.stderr_text = "\n[pwsh: 已按用户停止中止]";
      UnlinkQuiet(run_dir_ + "/req.json");
      UnlinkQuiet(run_dir_ + "/ready");
      UnlinkQuiet(run_dir_ + "/resp.json");
      return out;
    }
    // ② 等 ready 期间也看（冷启动实测可到 87 s，用户会在这段时间点停止）。
    const Status ready = EnsureChildLocked(cancel);
    if (!ready.ok()) {
      // 取消造成的「没就绪」与真正的启动失败/超时要分开：前者是用户意图，
      // 返回 cancelled 结果（不伪装 timeout、不进重试、不报「没有就绪」）。
      if (ready.code() == ErrorCode::kDisconnected && cancel != nullptr && cancel()) {
        out.cancelled = true;
        out.exit_code = -1;
        out.stderr_text = "\n[pwsh: 已按用户停止中止（宿主尚未就绪）]";
        return out;
      }
      // 宿主根本没拉起来：本次**没有**写出 req.json，命令肯定没执行过，按策略允许重试一次。
      if (DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, attempt)) {
        child_death_why = ready.message();
        ShutdownLocked();
        continue;
      }
      out.status = ready;
      UnlinkQuiet(run_dir_ + "/req.json");
      UnlinkQuiet(run_dir_ + "/ready");
      UnlinkQuiet(run_dir_ + "/resp.json");
      return out;
    }

    {
      Json request(JsonObject{});
      request["id"] = Json(id);
      request["script"] = Json(script);
      if (!cwdArg.empty()) request["cwd"] = Json(cwdArg);
      if (!WriteFileAtomic(run_dir_ + "/req.json", request.dump())) {
        // 写不进去时子进程还活着但没看到请求：不清 pid，下次 Run 会重发。
        out.status = Status::Error(ErrorCode::kIo, "无法写请求文件：" + run_dir_ + "/req.json");
        return out;
      }
    }

    // ---- 父进程：轮询响应文件，超时 SIGKILL 整个子进程 ----
    //
    // 为什么超时要杀**整个**子进程而不是只取消这一条：PowerShell 的同步
    // Invoke 没法从外面打断，一个 while-true 会把 runspace 永久占住。杀进程
    // 是唯一可靠的做法；下一次 Run 会自动重新 fork 一个新的 —— 这就是
    // 「超时后还能恢复」的实现基础。
    const std::int64_t started = NowMs();
    bool child_died = false;
    int child_code = -1;
    for (;;) {
      response = ReadFile(run_dir_ + "/resp.json");
      if (!response.empty() && JsonIntField(response, "id", -1) == id) break;
      response.clear();  // 旧响应（id 不匹配）不参与后续判断
      const std::int64_t pid = child_pid_.load();
      std::string death_why;
      if (pid > 0 && ReapChild(pid, &child_code, &death_why)) {
        // 子进程死了：先看看是不是刚好把响应写完才死的（那样仍然算成功）。
        response = ReadFile(run_dir_ + "/resp.json");
        if (!response.empty() && JsonIntField(response, "id", -1) == id) break;
        response.clear();
        child_died = true;
        child_death_why = death_why;
        child_pid_.store(-1);
        break;
      }
      // 用户按了「停止」：和超时一样要杀掉常驻宿主（同步 Invoke 没法从外面打断），
      // 但语义不同 —— 返回 cancelled，**绝不**走下面的自动重试（retry policy 只认
      // 「请求没递交出去」那一种）。先杀后收尾，避免命令继续跑。
      if (cancel != nullptr && cancel()) {
        cancelled = true;
        break;
      }
      if (NowMs() - started >= timeout_ms) {
        timed_out = true;
        break;
      }
      ::usleep(kPollIntervalUs);
    }

    if (timed_out || cancelled) {
      // 超时/取消都走**立即** SIGKILL，不走优雅 shutdown：此刻子进程正卡在
      // while($true) 里，它根本读不到 shutdown 请求，等 3 s 宽限期纯属浪费
      // （会让「timeout_ms=1500」实际耗时 4.5 s）。
      const std::int64_t pid = child_pid_.exchange(-1);
      if (pid > 0) {
        ::kill(static_cast<pid_t>(pid), SIGKILL);
        ::waitpid(static_cast<pid_t>(pid), nullptr, 0);
      }
      UnlinkQuiet(run_dir_ + "/req.json");
      UnlinkQuiet(run_dir_ + "/resp.json");
      UnlinkQuiet(run_dir_ + "/ready");
      out.exit_code = -1;
      if (cancelled) {
        // 用户停止：不是超时、也不是脚本失败；模型看到的是一句明确的「已中止」。
        out.cancelled = true;
        out.stderr_text = "\n[pwsh: 已按用户停止中止（常驻宿主已终止）]";
      } else {
        out.timed_out = true;
        // 超时那一刻子进程已经杀了，拿不到它的输出；给一句人话说明发生了什么。
        out.stderr_text = "\n[pwsh: timed out after " + std::to_string(timeout_ms) +
                          " ms; resident host killed]";
      }
      return out;
    }
    if (!child_died) {
      // 正常路径：把 req.json / resp.json 删掉（子进程也会删 req，两个人都删
      // 是良性的），并记下「刚用过」供空闲回收判断。
      UnlinkQuiet(run_dir_ + "/req.json");
      UnlinkQuiet(run_dir_ + "/resp.json");
      last_used_ms_ = NowMs();
      break;
    }

    // 子进程在这一次里死了。
    //
    // 走到这里说明 req.json **已经写过**：宿主可能已经执行这条脚本，重跑会让
    // 有副作用的命令执行两遍。所以这里不再自动重试，直接把「宿主带着什么原因死掉」
    // 如实报给调用方，并把状态标成失败（由 error 字段说明），不假装命令成功。
    std::string why = child_death_why;
    if (why.empty()) why = "exit " + std::to_string(child_code);
    ShutdownLocked();
    // 重试策略是纯函数（pwsh_retry_policy.h），单测只测它，不用起宿主。
    const bool retry = DecideRetry(PwshAttemptOutcome::kHostDiedAfterWrite, attempt);
    if (retry) {
      // 理论不可达（kHostDiedAfterWrite 永远不允许重试）；保留分支是为了让策略表
      // 的每一格都有对应的行为，而不是只有注释。
      continue;
    }
    out.exit_code = -1;
    out.stderr_text = "[pwsh: 常驻宿主在执行期间退出（" + why +
                       "），命令可能已执行过；为避免重复执行副作用，未自动重试]\n";
    out.status = Status::Error(
        ErrorCode::kUnsupported,
        "pwsh 常驻宿主在执行期间退出（" + why + "），未自动重试");
    return out;
  }

  if (response.empty()) {
    // 两次都连宿主都没拉起来（请求没递交过）：如实报错。
    out.exit_code = -1;
    out.stderr_text = "[pwsh: 常驻宿主没能给出响应]";
    out.status = Status::Error(
        ErrorCode::kUnsupported,
        std::string("pwsh 常驻宿主连续两次没能给出响应") +
            (child_death_why.empty() ? "" : "；上次死亡原因：" + child_death_why));
    return out;
  }

  out.exit_code = JsonIntField(response, "exitCode", -1);
  // 走到这里说明第一条尝试就拿到了响应（不再有「崩溃后自动重启」的路径）。
  // 两根流各自收口：截断时把**完整输出**落盘，路径回写进 PwshResult（与 ShellResult 同名）。
  const std::string stem_suffix = std::to_string(static_cast<long>(::getpid()));
  out.stdout_text = CapTail(JsonStringField(response, "stdout"),
                            "pwsh-" + stem_suffix + "-stdout", &out.stdout_spill_path);
  out.stderr_text += CapTail(JsonStringField(response, "stderr"),
                             "pwsh-" + stem_suffix + "-stderr", &out.stderr_spill_path);
  const std::string hostError = JsonStringField(response, "error");
  if (!hostError.empty()) {
    if (!out.stderr_text.empty() && out.stderr_text.back() != '\n') out.stderr_text.push_back('\n');
    out.stderr_text += hostError;
  }
  return out;
}

std::string PwshHosted::SpillDir() {
  // 与 shell 同口径：显式 > <DSH_HOME>/pwsh-spill > $TMPDIR/pwsh-spill。
  return ResolvePwshSpillDir(std::string());
}

PwshResult PwshHosted::RunArgs(const Json& args) {
  PwshResult out;
  if (!args.is_object()) {
    out.status = Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: args 必须是对象");
    return out;
  }
  const std::string command = args.get_string("command");
  if (command.empty()) {
    out.status = Status::Error(ErrorCode::kArgumentsInvalid, "pwsh: command 不能为空");
    return out;
  }
  const std::int64_t timeout = args.get_int64("timeout_ms", kDefaultTimeoutMs);
  return Run(command, timeout, args.get_string("cwd"));
}

}  // namespace tools
}  // namespace dsh

#else  // DSH_PWSH_HOSTED_ENABLED：Windows 桌面构建的「不可用」空壳

#include <string>

namespace dsh {
namespace tools {

// 桌面侧不实现托管 hosting：这条能力的存在理由就是「Android 上不能 execve
// App 私有目录的 ELF」。Windows 构建里保留同名成员，让 engine.cc 不必按平台
// 分叉 —— Available() 永远回 false 并给出原因，Run() 原样返回该原因。
PwshHosted::PwshHosted(std::filesystem::path install_dir)
    : install_dir_(std::move(install_dir)) {}

PwshHosted::~PwshHosted() = default;

void PwshHosted::Invalidate() {
  std::lock_guard<std::mutex> lock(avail_mu_);
  avail_checked_ = false;
  avail_ = PwshAvailability();
}

PwshAvailability PwshHosted::Available() {
  std::lock_guard<std::mutex> lock(avail_mu_);
  if (!avail_checked_) {
    avail_checked_ = true;
    avail_ = PwshAvailability();
    avail_.install_dir = install_dir_.string();
    avail_.available = false;
    avail_.reason = "本平台不支持进程内托管 PowerShell（仅 Android 构建提供）";
  }
  return avail_;
}

// 桌面侧没有常驻子进程：这几个成员只是为了让头文件里那份声明在桌面构建
// 也有定义（否则 MSVC 会在析构函数上找 Shutdown 的符号）。
void PwshHosted::Shutdown() {}

std::int64_t PwshHosted::child_pid() const noexcept { return -1; }

void PwshHosted::ShutdownLocked() {}

Status PwshHosted::EnsureChildLocked(CancelProbe) {
  return Status::Error(ErrorCode::kUnsupported,
                       "本平台不支持进程内托管 PowerShell（仅 Android 构建提供）");
}

PwshResult PwshHosted::Run(const std::string&, std::int64_t, const std::string&,
                           CancelProbe) {
  PwshResult out;
  out.status = Status::Error(ErrorCode::kUnsupported,
                             "本平台不支持进程内托管 PowerShell（仅 Android 构建提供）");
  return out;
}

PwshResult PwshHosted::RunArgs(const Json&) {
  PwshResult out;
  out.status = Status::Error(ErrorCode::kUnsupported,
                             "本平台不支持进程内托管 PowerShell（仅 Android 构建提供）");
  return out;
}

// 落盘目录：桌面构建里**仍然**解析出路径（与 Android 走同一套优先级
// <DSH_HOME>/pwsh-spill > $TMPDIR/pwsh-spill），但桌面从不真的写 spill 文件：
// pwsh 分支在桌面根本跑不起来（Available() 恒 false，Run() 直接回 kUnsupported），
// 也就永远不会有需要落盘的输出。保留这个定义是为了公共 API 的链接完备性 ——
// 头文件声明了它，任何链接 dsh_tools 的目标都应当能找到符号（复核 1.9.40 r1）。
std::string PwshHosted::SpillDir() {
  return ResolvePwshSpillDir(std::string());
}

}  // namespace tools
}  // namespace dsh

#endif  // DSH_PWSH_HOSTED_ENABLED
