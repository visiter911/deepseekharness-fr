// SPDX-License-Identifier: Apache-2.0
// src/llm/retry_policy.cc —— 重试参数与退避公式（纯计算，无 IO）。
//
// 逐行对照：
//   * @deepseek-ai/dsh-llm/src/retry-policy.ts:15-25、:127-147、:155-201
//   * @deepseek-ai/dsh-llm-retry/src/index.ts:59-77
#include "dsh/llm/retry_policy.h"

#include <algorithm>
#include <cmath>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {
namespace llm {

NormalRetryPolicy DefaultRetryPolicy() {
  // retry-policy.ts:159-165：config === undefined 时返回
  // { mode:'normal', maxRetries: DEFAULT_MAX_RETRIES,
  //   retryableCodes: DEFAULT_RETRYABLE_CODES, ...resolveBackoff(undefined) }
  // 其中 DEFAULT_MAX_RETRIES = 5（:15）、resolveBackoff 的缺省就是 :16-18 的 500/10000/0.1。
  NormalRetryPolicy policy;
  policy.max_retries = 5;
  policy.backoff.initial_delay_ms = 500;
  policy.backoff.max_delay_ms = 10000;
  policy.backoff.jitter_ratio = 0.1;
  return policy;
}

int RetryDelayMs(const RetryBackoff& backoff, int retry, double random_unit) {
  // index.ts:59-64 逐行：
  //   const exponent = Math.min(retry - 1, 1024)
  //   const exponential = Math.min(config.initialDelayMs * 2 ** exponent, config.maxDelayMs)
  //   const jitter = 1 - config.jitterRatio + 2 * config.jitterRatio * random()
  //   return Math.min(exponential * jitter, config.maxDelayMs)
  //
  // 边界：retry <= 0 在原版不可达（retry = previousRetry + 1，previousRetry >= 0，
  // index.ts:219-221）。这里按 1 处理，避免 2**(-1) 这种原版不会出现的情形。
  const int safe_retry = retry < 1 ? 1 : retry;
  const int exponent = std::min(safe_retry - 1, 1024);
  // 2**1024 对 double 是 inf，先乘再 min 会得到 inf -> min 后仍是 maxDelayMs，
  // 语义与原版一致（JS 的 2**1024 也是 Infinity）。这里用 ldexp 直接算，
  // 避免 std::pow(double, int) 的精度差异（2 的整数次幂在 double 里是精确的，
  // 两种算法结果相同，选 ldexp 只是省一次库调用）。
  const double exponential_raw =
      static_cast<double>(backoff.initial_delay_ms) * std::ldexp(1.0, exponent);
  const double exponential = std::min(
      exponential_raw, static_cast<double>(backoff.max_delay_ms));
  // 随机数越界保护：调用方保证 [0,1]；越界时夹住，不让抖动把延迟推出上限之外
  // （原版 Math.random() 恒在 [0,1)）。
  const double unit = random_unit < 0.0 ? 0.0 : (random_unit > 1.0 ? 1.0 : random_unit);
  const double jitter =
      1.0 - backoff.jitter_ratio + 2.0 * backoff.jitter_ratio * unit;
  const double delay = std::min(
      exponential * jitter, static_cast<double>(backoff.max_delay_ms));
  // 原版返回浮点；setTimeout 接受浮点毫秒并按毫秒计时。这里截断成 int，
  // 与「毫秒粒度定时器」一致（本内核的退避用 std::this_thread::sleep_for）。
  return static_cast<int>(delay);
}

std::vector<std::string> DefaultRetryableCodeNames() {
  // rc2 retry-policy.ts:19-26 DEFAULT_RETRYABLE_CODES 的 wire 名，**按字典序**
  // （对应 index.ts 的 [...policy.retryableCodes].sort()）：
  //   EMPTY_RESPONSE / INVALID_TOOL_ARGUMENTS / RATE_LIMIT / SERVER / TIMEOUT / TRANSPORT
  // rc2 相对 0.2.2 多出 INVALID_TOOL_ARGUMENTS（error.ts:50 标 retryChoice，
  // 并进默认重试集合）。字典序即这个顺序本身，仍显式排一次以防将来加码。
  std::vector<std::string> codes = {"EMPTY_RESPONSE", "INVALID_TOOL_ARGUMENTS",
                                    "RATE_LIMIT", "SERVER", "TIMEOUT",
                                    "TRANSPORT"};
  std::sort(codes.begin(), codes.end());
  return codes;
}

std::string RetryPolicyKey(const NormalRetryPolicy& policy) {
  // index.ts:66-77 的 retryPolicyKey()，normal 分支：
  //   JSON.stringify([policy.mode, policy.maxRetries,
  //                   [...policy.retryableCodes].sort(),
  //                   policy.initialDelayMs, policy.maxDelayMs, policy.jitterRatio])
  //
  // 用本内核的 Json 拼同一个数组：Json 的数字序列化与 JSON.stringify 对
  // 「整数值的 number」输出一致（json.cc:132-137 的 AppendNumber 对整数值走
  // to_string(int64)，即 "5" 而不是 "5.0"；jitterRatio 0.1 走 %.17g =
  // "0.10000000000000001"，而 JS 的 JSON.stringify(0.1) 是 "0.1" —— 见下方说明）。
  //
  // 差异登记（**只在日志可读性上，不影响行为**）：jitterRatio 的浮点文本可能
  // 与桌面端逐字不同（0.1 vs 0.10000000000000001）。policyKey 在本内核只用于
  // 「同一进程内按 provider+策略对账重试计数」与写进 llm/retry 事件的审计字段，
  // 不与桌面端做字符串相等比较，所以口径差异可接受。要做到逐字相同需要给 Json
  // 加一个「最短往返浮点」序列化模式（现在 %.17g 是保守选择），超出本任务范围。
  JsonArray arr;
  arr.push_back(Json(std::string("normal")));
  arr.push_back(Json(static_cast<std::int64_t>(policy.max_retries)));
  JsonArray codes;
  for (const std::string& code : DefaultRetryableCodeNames()) {
    codes.push_back(Json(code));
  }
  arr.push_back(Json(std::move(codes)));
  arr.push_back(Json(static_cast<std::int64_t>(policy.backoff.initial_delay_ms)));
  arr.push_back(Json(static_cast<std::int64_t>(policy.backoff.max_delay_ms)));
  arr.push_back(Json(policy.backoff.jitter_ratio));
  return Json(std::move(arr)).dump();
}

}  // namespace llm
}  // namespace dsh
