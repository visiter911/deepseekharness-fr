// SPDX-License-Identifier: Apache-2.0
// tests/bridge_ticket_policy_tests.cc —— bridge/ticket 的 force 语义回归。
//
// 场景：电脑端重启（lan-bridge 的 ticket 是进程内 HMAC），手机上「未过期」的旧票全 401；
// refreshTicket 回调必须能强制换票，而不是复用旧票卡到自然过期。
#include <string>

#include "dsh/core/bridge_ticket_policy.h"

namespace dsh_test {
std::string Str(bool v);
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

using dsh::tools::ShouldRefreshBridgeTicket;
using dsh::tools::kBridgeTicketRefreshMarginMs;

RUN_TEST(ForceAlwaysRefreshesEvenWhenTicketLooksValid) {
  // 这正是 1.9.33 扩展手机 401 的场景：本地票还剩 14 分钟，但电脑端已重启。
  const long long now = 1'000'000;
  EXPECT_TRUE(ShouldRefreshBridgeTicket(/*force=*/true, /*has_ticket=*/true,
                                        now + 14 * 60 * 1000, now));
  // force 也不改变「没有票就换」的既有行为。
  EXPECT_TRUE(ShouldRefreshBridgeTicket(true, false, 0, now));
}

RUN_TEST(WithoutForceValidTicketIsReused) {
  const long long now = 1'000'000;
  EXPECT_TRUE(!ShouldRefreshBridgeTicket(/*force=*/false, true,
                                         now + 14 * 60 * 1000, now));
  // 只剩余量边界（恰好 == 60 s）要换（旧实现是 >，这里用 <= 判断，边界行为与旧一致）。
  EXPECT_TRUE(ShouldRefreshBridgeTicket(false, true, now + kBridgeTicketRefreshMarginMs, now));
  EXPECT_TRUE(!ShouldRefreshBridgeTicket(false, true,
                                         now + kBridgeTicketRefreshMarginMs + 1, now));
}

RUN_TEST(MissingOrExpiredTicketAlwaysRefreshes) {
  const long long now = 1'000'000;
  EXPECT_TRUE(ShouldRefreshBridgeTicket(false, /*has_ticket=*/false, 0, now));
  EXPECT_TRUE(ShouldRefreshBridgeTicket(false, true, now - 1, now));
}
