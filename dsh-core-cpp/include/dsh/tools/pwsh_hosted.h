// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/pwsh_hosted.h —— 进程内托管 PowerShell 7（Android）。
//
// 为什么不是「起一个 pwsh 进程」：
//   Android targetSdk 36 的 untrusted_app 域禁止对 App 私有目录里的 ELF
//   做 execve（实测 avc: denied { execute_no_trans }），而 APK 的
//   nativeLibraryDir 是安装时固化的，运行时写不进新文件。所以没有办法
//   像桌面那样 fork+exec 一个 apphost。
//
// 采用的路线（已在模拟器上验证）：
//   fork 子进程 -> 子进程 dlopen <pwsh>/libhostfxr.so -> 解析
//   hostfxr_main_startupinfo -> 传**显式** assembly 路径启动 App 自带的托管
//   宿主 _pwsh_host.dll。子进程不 execve，argv[0] 由调用方给定，因此不依赖
//   /proc/self/exe（这正是 /system/bin/linker64 方案失败的原因）。
//
// 为什么不进程内常驻 hosting：
//   hostfxr_main_startupinfo 在同一个进程里**只能成功一次**，第二次直接返回
//   "Hosting components are already initialized. Re-initialization to execute
//   an app is not allowed."（实测）。所以 hosting 只能在 fork 出去的子进程里
//   做，而且每个子进程只付一次 CoreCLR 冷启动 —— 但**子进程内部**可以反复
//   开 cmdlet / 反复执行脚本，不受这条限制。
//
// 因此现在的做法是「常驻子进程 + 请求/响应循环」（v2）：
//   第一次 Run 时 fork 一个子进程，它 dlopen hostfxr 一次、开**一个** runspace，
//   然后轮询文件邮箱收请求，直到空闲回收 / 内核退出 / 超时被杀。
//   之后每条命令只走「写 req.json -> 子进程执行 -> 写 resp.json」，
//   不再重付 CoreCLR 冷启动（实测热路径 14-21 s -> 0.2 s 级，见 README 第 10 节）。
//
// 数据通路（文件邮箱，不引管道：Android 上 SELinux 与 fd 继承要额外验证，收益
// 不明显；不重定向 fd 的理由见 tools/pwsh-android/README.md 第 5 节）：
//   <pwsh>/.run/req.json   {"id":"1","script":"2+3","cwd":"/data/..."}
//   <pwsh>/.run/resp.json  {"id":"1","exitCode":0,"stdout":"5\n","stderr":"","timedOut":false,"error":""}
//   <pwsh>/.run/ready      子进程 runspace 就绪标志
//   每次写文件都是「先写 .tmp 再 rename」，双方都看不到写了一半的文件。
//
// 语义变化（相对 v1 每条命令一个进程）：
//   runspace 常驻 => 变量、函数定义、$PSVersionTable、当前位置跨命令保留。
//   用户要清掉可以 Remove-Variable / Remove-Item function:xxx；
//   README 第 5 节把这条列为「已知且刻意的语义变化」。
#pragma once

#include <atomic>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>

#include "dsh/core/json.h"
#include "dsh/tools/cancel_probe.h"
#include "dsh/core/status.h"

namespace dsh {
namespace tools {

/// 一次 pwsh 执行的结果。形状与 dsh::ShellResult 对齐（tools/shell.cc），
/// 便于 engine.cc 用同一段代码包装成工具返回。
struct PwshResult {
  /// 托管宿主的退出码（0 成功 / 1 脚本有错误 / 2 宿主自身失败）；-1 表示没跑起来。
  int exit_code = -1;
  std::string stdout_text;
  std::string stderr_text;
  /// 是否因超时被杀。
  bool timed_out = false;
  /// 用户按了「停止」：常驻宿主已被杀，结果既不是超时也不是脚本自己的失败。
  bool cancelled = false;
  /// 启动层面（找库、dlopen、hostfxr 初始化）的失败原因；kOk 表示命令确实执行了。
  Status status;
  /// 输出被截断时写出的完整输出文件（与 ShellResult 同名字段、同语义）。
  /// 文本里已经带了 `[output truncated; full output: <path>]` 形状的提示；
  /// 没有截断或落盘不可用时为空。
  std::string stdout_spill_path;
  /// stderr 侧的同类落盘文件。
  std::string stderr_spill_path;
};

/// 可用性探测结果。
struct PwshAvailability {
  bool available = false;
  /// 不可用的原因（给用户看的一句话）；可用时为空。
  std::string reason;
  /// 实际使用的安装目录。
  std::string install_dir;
};

/// 进程内托管的 PowerShell 7 运行时。
///
/// 线程安全：Available() 的缓存用互斥量保护；Run() 由 run_mu_ **串行化**
/// （一个常驻子进程同一时刻只能处理一条请求，第二次调用排队），所以可以从
/// 多个线程并发调用，只是不会真并行。
class PwshHosted final {
 public:
  /// @param install_dir pwsh 运行时目录（App 解压后的 <home>/pwsh）。
  explicit PwshHosted(std::filesystem::path install_dir);

  /// 析构时优雅关掉常驻子进程（发 shutdown 请求，超时则 SIGKILL），
  /// 避免一个 100 MB 级的 CoreCLR 常驻进程在 Engine 销毁后变成孤儿。
  ~PwshHosted();
  PwshHosted(const PwshHosted&) = delete;
  PwshHosted& operator=(const PwshHosted&) = delete;

  /// 探测是否可用（结果缓存；库被重新解压后可调 Invalidate 重探）。
  ///
  /// 判定：目录里 libhostfxr.so / _pwsh_host.dll /
  /// _pwsh_host.runtimeconfig.json / libcoreclr.so / libssl.so 都在，且
  /// dlopen + dlsym(hostfxr_main_startupinfo) 成功。
  PwshAvailability Available();

  /// 清掉可用性缓存（重装/重新解压后调用）。
  void Invalidate();

  /// 执行一段脚本（v2：常驻子进程 + 文件邮箱，thread-safe 但串行）。
  ///
  /// 第一次调用会付 CoreCLR + runspace 冷启动（模拟器 14-23 s），之后同一条
  /// 命令只要 0.1-0.7 s。runspace 是常驻的，所以变量/函数定义/当前位置会
  /// **跨命令保留**（见 README 第 5.3 节）。
  ///
  /// 超时会 SIGKILL 整个常驻子进程（PowerShell 的同步 Invoke 没法从外面
  /// 打断），下一次调用自动重新 fork。
  ///
  /// @param script     PowerShell 脚本正文（UTF-8）。
  /// @param timeout_ms 超时毫秒；<=0 用默认 120000，上限 600000（与 shell 工具一致）。
  ///                   只覆盖「命令执行」这一段，不含冷启动/等就绪的预算。
  /// @param cwd       子进程的工作目录（也作为 PowerShell 的 Set-Location）；空则不切。
  /// @returns 输出与退出码；未能启动时 status 非 kOk（调用方应把它转成「不可用」文本）。
  /// @param cancel 用户取消探针（见 cancel_probe.h）；非空时轮询里每 5 ms 查一次，
  ///        为真就杀掉常驻宿主并返回 cancelled=true（**不**触发自动重试）。
  PwshResult Run(const std::string& script, std::int64_t timeout_ms,
                 const std::string& cwd, CancelProbe cancel = nullptr);

  /// 便捷：从工具参数 {command, cwd?, timeout_ms?} 取字段并调用 Run。
  PwshResult RunArgs(const Json& args);

  /// 完整输出的落盘目录（与 shell 同口径：显式 > <DSH_HOME>/pwsh-spill > $TMPDIR/pwsh-spill）。
  /// 桌面/Windows 上不落盘（路径仍解析，但提示写 (unavailable)）。
  static std::string SpillDir();

  /// 安装目录（诊断用）。
  const std::filesystem::path& install_dir() const noexcept { return install_dir_; }

  /// 主动关掉常驻子进程（空闲回收/Engine 停止时用）。可重复调用。
  /// 之后下一次 Run 会自动重新 fork 一个新子进程。
  void Shutdown();

  /// 当前常驻子进程的 pid（-1 表示没有；探针/日志用，不加锁读原子变量）。
  std::int64_t child_pid() const noexcept;

 private:
  /// 关掉常驻子进程（含优雅 shutdown 与 SIGKILL 兜底）。调用方必须已持有
  /// run_mu_；外部请用 Shutdown()。
  void ShutdownLocked();

  /// 确保有一个活着的常驻子进程（必要时 fork + 等 ready 文件）。
  /// 调用方必须已持有 run_mu_。
  /// @returns 非 ok 表示起不来（原因可直接给用户看）。
  /// @param cancel 用户取消探针；非空时「等 ready」的每一轮也会检查，
  ///        取消就立刻 SIGKILL 宿主并返回 kCancelled（不伪装成「没有就绪」）。
  Status EnsureChildLocked(CancelProbe cancel = nullptr);

  std::filesystem::path install_dir_;
  std::mutex avail_mu_;
  bool avail_checked_ = false;
  PwshAvailability avail_;

  // ---- 常驻子进程状态（Android 实现用；桌面空壳分支只保证能编过）----
  /// 串行化 Run()：文件邮箱是**单槽**的，一个子进程同时只能处理一条请求。
  std::mutex run_mu_;
  /// 常驻子进程 pid；-1 表示没有（还没起 / 已死 / 已被回收）。
  ///
  /// 用 int64 而不是 pid_t，是为了让桌面空壳分支也能原样保留这组成员
  /// （pid_t 在 Windows 上没有）。真实实现里取值后按 pid_t 转换。
  /// 用原子量是因为 child_pid() 允许在别的线程上无锁读（探针要拿它 kill -9）。
  std::atomic<std::int64_t> child_pid_{-1};
  /// 请求序号：每次 Run 递增（**跨子进程重启也单调**），响应里带同一个 id。
  /// 作用是把「上一次超时后迟到的响应」认出来丢掉，而不是错当成新命令的结果。
  std::int64_t req_seq_ = 0;
  /// 文件邮箱目录 <install_dir>/.run/<实例唯一名>（Available 通过后才有意义）。
  ///
  /// 为什么每个实例一个子目录：同一个进程里可能有**不止一个** PwshHosted
  /// （Engine 一个、工具/探针各自一个），它们共用同一个 pwsh 安装目录。
  /// 若共用 <install_dir>/.run，两个常驻子进程会抢同一个 req.json：
  /// 同一条命令被执行两遍、迟到的 resp 被当成新结果、另一侧写响应时报
  /// "cannot write response"（实测踩到：连跑 5 次里有一次 30 s 才回来、
  /// 还有一次拿不到输出）。实例级子目录把这个问题从根上消掉。
  std::string run_dir_;
  /// 上一次 Run 结束的单调时钟毫秒（空闲回收的判据）。
  std::int64_t last_used_ms_ = 0;
  /// 本实例邮箱子目录名（构造时生成一次）：pid + 进程内序号 + 随机数。
  std::string run_token_;
};

}  // namespace tools
}  // namespace dsh
