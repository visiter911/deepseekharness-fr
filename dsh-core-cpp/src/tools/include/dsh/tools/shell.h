// SPDX-License-Identifier: Apache-2.0
// src/tools/include/dsh/tools/shell.h —— pwsh 命令执行工具。
//
// 只负责「跑一条命令、拿回分离的 stdout/stderr」；审批、后台作业、沙箱由上层负责，
// 所以这里对外只有同步的 Run()，没有句柄/取消语义。
#pragma once

#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/tools/cancel_probe.h"

namespace dsh {

/// 一次命令执行的结果。
struct ShellResult {
  /// 进程退出码；未能启动或拿不到退出码时为 -1。
  int exit_code = -1;
  /// 子进程 stdout（UTF-8；超过上限已截断并在尾部注明）。
  std::string stdout_text;
  /// 子进程 stderr（UTF-8；超过上限已截断并在尾部注明）。
  std::string stderr_text;
  /// 是否因超时被整棵进程树终止。
  bool timed_out = false;
  /// 用户按了「停止」：进程组已被整组杀掉（不是超时、也不是命令自己失败）。
  bool cancelled = false;
  /// 启动层面的失败原因；kOk 表示命令确实跑起来了（退出码非零不算失败）。
  Status status;
  /// 输出被截断时写出的完整输出文件（POSIX；没有截断或落盘失败时为空）。
  /// 文本里已经带了 `[output truncated; full output: <path>]` 形状的提示。
  std::string stdout_spill_path;
  /// stderr 侧的同类落盘文件。
  std::string stderr_spill_path;
};


#if !defined(_WIN32)
/// POSIX spill 自测的面（测试专用；产品路径不调用）。
namespace spill_test {
/// 一次自测的观测值。
struct Result {
  bool opened = false;
  std::size_t stored = 0;
  std::size_t dropped = 0;
  /// 文件末尾 16 字节（用来证明保留的是尾部）。
  std::string tail;
};
/// 用 @p max_bytes 的窗口上限依次写入 @p chunks，返回观测值。
/// @param dir 写文件的目录（需已存在）。
Result Run(const std::string& dir, std::size_t max_bytes,
           const std::vector<std::string>& chunks);
}  // namespace spill_test
#endif

/// 命令执行工具。args = {command, cwd?, timeout_ms?}；cancel 见 cancel_probe.h。
/// Run() 不抛异常、可并发调用（每次调用各自持有管道与 Job Object）。
class ShellTool final {
 public:
  /// 执行一条命令。
  /// @param args 必须含非空 command；cwd 缺省沿用父进程目录；timeout_ms 缺省 120000，上限 600000。
  ///        可选 spill_dir：截断时的完整输出落盘目录（缺省 "<home>/shell-spill"，
  ///        再缺省 $TMPDIR 下 shell-spill）。
  /// @returns 进程输出与退出码；参数非法/平台不支持/CreateProcess 失败时 status 非 kOk。
  /// @param cancel 用户取消探针（见 cancel_probe.h；空 = 不观察取消）。
  ShellResult Run(const Json& args, ::dsh::tools::CancelProbe cancel = nullptr);

  /// 后台启动一条命令，立刻返回句柄（不阻塞对话）。
  /// @returns 失败时 code 非 kOk；成功时 out 写入内部句柄 id。
  Status StartBackground(const Json& args, std::string* out_id);

  /// 读一次后台作业的状态与已产出输出（非阻塞）。
  /// @returns 句柄不存在时 kNotFound。
  Status PollBackground(const std::string& id, ShellResult* out,
                        bool* running_out);

  /// 终止后台作业（POSIX 发 SIGKILL；Windows 走 Job Object 终止）。
  Status KillBackground(const std::string& id);

  /// 当前还在跑的后台句柄数（诊断用）。
  std::size_t BackgroundCount() const;

  // ---- 交互式 PTY（终端面板用）----
  //
  // 与后台作业的区别：PTY 是一条**持久**的会话，命令之间共享 cwd、
  // 环境变量与 shell 状态，且子进程看到的是 tty（所以 vim/top 能跑）。
  // 只支持 POSIX；Windows 侧返回 kUnsupported。

  /// 打开一个 PTY 会话并起一个交互式 shell。
  /// @returns out_id 形如 "pty-<n>"。
  Status OpenPty(const Json& args, std::string* out_id);

  /// 向 PTY 写字节（用户按键）。
  Status WritePty(const std::string& id, const std::string& data);

  /// 从 PTY 读（非阻塞）；没有新数据时 out 为空串。
  Status ReadPty(const std::string& id, std::string* out, bool* exited,
                 int* exit_code);

  /// 调整窗口尺寸（发 TIOCSWINSZ + SIGWINCH）。
  Status ResizePty(const std::string& id, int cols, int rows);

  /// 关闭会话（发 SIGHUP 并回收）。
  Status ClosePty(const std::string& id);

 private:
  /// 一个后台作业的私有状态。定义在 .cc 里（平台相关）。
  struct BackgroundJob;
  mutable std::mutex bg_mu_;
  std::map<std::string, std::shared_ptr<BackgroundJob>> bg_jobs_;

  struct PtySession;
  mutable std::mutex pty_mu_;
  std::map<std::string, std::shared_ptr<PtySession>> pty_sessions_;
  int pty_seq_ = 0;
};

}  // namespace dsh
