// SPDX-License-Identifier: Apache-2.0
// src/llm/include/dsh/llm/retry_policy.h —— 模型请求重试的**参数与退避公式**。
//
// 本文件只放「纯计算」的两件事，不含任何 IO/事件/睡眠：
//   1) 策略参数（逐字照 @deepseek-ai/dsh-llm/src/retry-policy.ts:15-25）；
//   2) 退避公式（逐字照 @deepseek-ai/dsh-llm-retry/src/index.ts:59-64 的 localDelay）。
//
// 为什么单独拆出来：原版把这部分放在 dsh-llm（策略 schema + resolve）与
// dsh-llm-retry（执行器）两个包里；本内核没有包系统，但要保住同一条边界
// ——策略/公式可被单测直接驱动（原版正是为此留了 RetryInternals.random 注入点，
// retry-policy.ts:39-43），执行器（落事件、退避、取消）留在 engine.cc 的接线里。
//
// 明确**没有**实现的部分（不要在这里补）：
//   * per-provider 策略配置：原版每个 provider 注册自己的 retryPolicy
//     （retry-policy.ts:155-201 的 resolveRetryPolicy）。本内核没有 per-provider
//     配置面（llm 设置是单网关 + providers 数组，没有 retryPolicy 键），
//     所以只实现 resolveRetryPolicy(undefined) 的那份缺省值。
//   * mode: 'always'（无上限重试）：原版是策略的一个分支（retry-policy.ts:50-55、
//     index.ts:197-214）。本内核没有配置面能选中它，故不实现。
//     默认策略恒为 'normal'（retry-policy.ts:159-165）。
#pragma once

#include <string>
#include <vector>

namespace dsh {
namespace llm {

/// 有界指数退避 + 对称抖动的参数（retry-policy.ts:28-35 的 BackoffConfig 解析结果）。
struct RetryBackoff {
  /// 首次退避基数（retry-policy.ts:16 DEFAULT_INITIAL_DELAY_MS = 500）。
  int initial_delay_ms = 500;
  /// 单次退避上限（retry-policy.ts:17 DEFAULT_MAX_DELAY_MS = 10000）。
  int max_delay_ms = 10000;
  /// 抖动幅度（retry-policy.ts:18 DEFAULT_JITTER_RATIO = 0.1）；对称，范围 [0,1]。
  double jitter_ratio = 0.1;
};

/// 默认（normal 模式）重试策略。
///
/// 默认值全部来自 retry-policy.ts:15-25，**逐字**：
///   maxRetries            5      （:15 DEFAULT_MAX_RETRIES）
///   initialDelayMs        500    （:16）
///   maxDelayMs            10000  （:17）
///   jitterRatio           0.1    （:18）
///   retryableCodes         5 个  （:19-25 EMPTY_RESPONSE / RATE_LIMIT / SERVER /
///                                 TIMEOUT / TRANSPORT）
///
/// 可重试码不放进结构体：C++ 侧的唯一真源是 status.h 的
/// IsLlmDefaultRetryableCode()（task-49 已按同一份原版行号实现并单测钉住），
/// 再存一份字符串表就是两份真源、迟早漂移。
struct NormalRetryPolicy {
  int max_retries = 5;
  RetryBackoff backoff;
};

/// @returns 缺省策略（等价于原版 resolveRetryPolicy(undefined, path)，
///          retry-policy.ts:159-165）。
NormalRetryPolicy DefaultRetryPolicy();

/// 计算第 retry 次重试的退避毫秒数（原版 localDelay，index.ts:59-64 逐行）。
///
///   const exponent = Math.min(retry - 1, 1024)
///   const exponential = Math.min(initialDelayMs * 2 ** exponent, maxDelayMs)
///   const jitter = 1 - jitterRatio + 2 * jitterRatio * random()
///   return Math.min(exponential * jitter, maxDelayMs)
///
/// @param backoff 退避参数。
/// @param retry 这是第几次重试，**从 1 起**（原版 index.ts:221 的 retry = previousRetry + 1）。
/// @param random_unit 均匀分布于 [0,1] 的随机数（原版 Math.random()；测试可注入定值）。
/// @returns 退避毫秒数（原版返回值是浮点，setTimeout 按毫秒取用；这里截断成 int）。
int RetryDelayMs(const RetryBackoff& backoff, int retry, double random_unit);

/// 策略指纹（原版 retryPolicyKey，index.ts:66-77）：用于按 provider+策略对账
/// 重试计数、以及写进 llm/retry 事件的 policyKey 字段。
///
/// 原版 normal 分支：JSON.stringify([mode, maxRetries, [...retryableCodes].sort(),
/// initialDelayMs, maxDelayMs, jitterRatio])。本内核的 retryableCodes 恒为默认
/// 5 个（见上面的说明），所以用它们排序后的定值参与指纹，保证与桌面端同策略
/// 算出的字符串一致（provider 侧默认策略就是这 5 个）。
/// @param policy 策略。
/// @returns 稳定字符串。
std::string RetryPolicyKey(const NormalRetryPolicy& policy);

/// @returns 原版默认重试码的 wire 字符串，**按字典序**（与 RetryPolicyKey 的
///          数组排序同口径）。仅供指纹与探针自证使用。
std::vector<std::string> DefaultRetryableCodeNames();

}  // namespace llm
}  // namespace dsh
