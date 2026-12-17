// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/pwsh_retry_policy.h —— 「宿主死了要不要重跑同一条脚本」。
//
// 背景（1.9.29/1.9.30 实测）：pwsh_hosted.cc 的 Run() 在常驻宿主死亡后无条件重试一次。
// 宿主可能是在**已经执行完这条脚本之后**才死的（`[Environment]::Exit(0)`、CoreCLR abort、
// LMK 杀进程），于是：
//   * 有副作用的命令被执行两遍；
//   * 第二次常常成功（新宿主、干净 runspace），调用方只看到一句「已自动重启并重试」，
//     真正的信号原因被淹没（1.9.29 session-9dd03fea 的 19 条 SIGABRT 全是这种形态）。
//
// 策略：只有**请求还没递交给宿主**（req.json 没写出去）时的宿主死亡才重试。
// 一旦请求写出，宿主就可能已经执行过，一律不重试，把死亡原因原样报给调用方。
#pragma once

namespace dsh {
namespace tools {

/// 一次尝试结束后，宿主与自己请求之间的相对状态。
enum class PwshAttemptOutcome {
  kResponseReceived,     ///< 拿到了本次请求的响应：成功，直接返回。
  kHostDiedBeforeWrite,  ///< 宿主死了，且本轮**没有**写出 req.json：命令肯定没执行过，可重试。
  kHostDiedAfterWrite,   ///< 宿主死了，但 req.json 已写出：命令可能执行过，**不得**重试。
  kTimedOut,             ///< 超时：宿主已被杀，直接返回超时结果。
};

/// 是否允许再来一次（调用方最多尝试 2 次：attempt 从 0 开始）。
///
/// @param outcome    本轮尝试的结局。
/// @param attempt    本轮序号（0 = 第一次）。
/// @param maxAttempts 最多尝试次数（>= 1；内核里固定 2）。
/// @returns true 表示可以继续下一轮。
inline bool DecideRetry(PwshAttemptOutcome outcome, int attempt, int maxAttempts = 2) {
  // 只剩最后一轮就不再有「下一轮」。
  if (attempt + 1 >= maxAttempts) return false;
  // 只有「请求没递交出去」这一种才值得重试：命令肯定还没执行，重跑没有副作用。
  return outcome == PwshAttemptOutcome::kHostDiedBeforeWrite;
}

}  // namespace tools
}  // namespace dsh
