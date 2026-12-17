// SPDX-License-Identifier: Apache-2.0
// tests/pwsh_retry_policy_tests.cc —— 「宿主死了要不要重跑同一条脚本」的纯逻辑回归。
//
// 背景：1.9.29/30 里 pwsh_hosted.cc 无条件重试一次，导致宿主在**执行完命令后**死掉时
// 同一条脚本被执行两遍，第二次成功把「SIGABRT」的真因淹掉。策略已抽成纯函数
// （include/dsh/tools/pwsh_retry_policy.h 的 DecideRetry），这里逐格钉死。
#include <string>

#include "dsh/tools/pwsh_retry_policy.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

using dsh::tools::DecideRetry;
using dsh::tools::PwshAttemptOutcome;

RUN_TEST(RetryOnlyWhenRequestNeverReachedTheHost) {
  // 请求没写出去（宿主在拉起阶段就死了）：命令肯定没执行过 -> 可以重试。
  EXPECT_TRUE(DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 0));
  // 请求已写出：宿主可能已经执行过 -> 绝不重试（这是 1.9.29 那 19 条 SIGABRT 的根因）。
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kHostDiedAfterWrite, 0));
  // 拿到响应 / 超时：都不该再跑一次。
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kResponseReceived, 0));
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kTimedOut, 0));
}

RUN_TEST(NoRetryOnLastAttempt) {
  // 最后一轮即使允许的条件成立也没有「下一轮」。
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 1));
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 5, 6));
  // 自定 maxAttempts=3：第 0、1 轮可重试，第 2 轮不行。
  EXPECT_TRUE(DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 0, 3));
  EXPECT_TRUE(DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 1, 3));
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 2, 3));
}

RUN_TEST(SingleAttemptNeverRetries) {
  EXPECT_TRUE(!DecideRetry(PwshAttemptOutcome::kHostDiedBeforeWrite, 0, 1));
}
