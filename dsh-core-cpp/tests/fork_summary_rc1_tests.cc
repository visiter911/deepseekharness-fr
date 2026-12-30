// SPDX-License-Identifier: Apache-2.0
// tests/fork_summary_rc1_tests.cc —— 0.4.0-rc.1 两项保真收尾的纯函数验收。
//
// P3  fork 继承本轮已完成步骤的上下文（上游 0e637d5766，manager.ts 的 forkPoint）。
// P5  摘要请求在与最新路由请求同 route 时沿用其 reasoningEffort
//     （上游 ebd9fad9f4，compaction-basic/src/summarizer.ts:214-234）。
#include <cstdint>
#include <sstream>
#include <string>

#include "dsh/core/status.h"
#include "dsh/subagentfork/fork_cut.h"
#include "dsh/session/compaction.h"

namespace dsh_test {
template <typename T>
inline std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
inline std::string Str(bool v) { return v ? "true" : "false"; }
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

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,          \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                         \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

// ---------------------------------------------------------------- P3 fork 继承点

RUN_TEST(ForkRc1_InStepInheritsUpToThatStep) {
  // 父在 step 内（turn/start@1、step/start@5、当前游标 20）：
  // 继承到该 step/start **之前**，即 last_seq = 4。
  const dsh::subagentfork::ForkCut cut = dsh::subagentfork::ComputeForkCut(20, 1, 5, true);
  EXPECT_TRUE(cut.inherit);
  EXPECT_EQ(cut.last_seq, static_cast<std::int64_t>(4));
}

RUN_TEST(ForkRc1_BetweenStepsInheritsLatestEvent) {
  // 父不在 step 内（step 已 end、或轮间空闲）：继承到最新事件（游标本身）。
  const dsh::subagentfork::ForkCut finished_step =
      dsh::subagentfork::ComputeForkCut(30, 1, 5, false);  // 边界是 step/end
  EXPECT_TRUE(finished_step.inherit);
  EXPECT_EQ(finished_step.last_seq, static_cast<std::int64_t>(29));
  const dsh::subagentfork::ForkCut idle = dsh::subagentfork::ComputeForkCut(42, 0, 0, false);
  EXPECT_TRUE(idle.inherit);
  EXPECT_EQ(idle.last_seq, static_cast<std::int64_t>(41));
}

RUN_TEST(ForkRc1_NoEventsMeansFreshChild) {
  // 一个事件都没有：不继承（新子级）。这也覆盖「step/start 紧跟首条 turn/start」，
  // 上游同样返回 null。
  const dsh::subagentfork::ForkCut empty = dsh::subagentfork::ComputeForkCut(0, 0, 0, false);
  EXPECT_TRUE(!empty.inherit);
  // 上游 `end === 0 ? null : SessionSeq(end - 1)`：end=2（step/start 在第 2 条）时
  // 继承到 seq 1（turn/start 那条）—— 不是「不继承」。只有 end==0（一条事件都没有）
  // 才是 null。这里钉住这条边界，防止把 `end <= 1` 误判成「不继承」。
  const dsh::subagentfork::ForkCut at_first = dsh::subagentfork::ComputeForkCut(2, 1, 2, true);
  EXPECT_TRUE(at_first.inherit);
  EXPECT_EQ(at_first.last_seq, static_cast<std::int64_t>(1));
}

RUN_TEST(ForkRc1_StepStartBeforeTurnStartIsNotActive) {
  // step/start 不属于当前打开的轮次（seq <= turn/start）时不算「在 step 内」：
  // 上游 inStep 要求 step.seq > openTurnStartSeq。
  const dsh::subagentfork::ForkCut stale = dsh::subagentfork::ComputeForkCut(30, 10, 5, true);
  EXPECT_TRUE(stale.inherit);
  EXPECT_EQ(stale.last_seq, static_cast<std::int64_t>(29));
}

// ---------------------------------------------------------------- P5 摘要推理等级

RUN_TEST(SummaryRc1_SameRouteInheritsEffort) {
  // 最新路由请求与摘要目标同 provider+model，且模型支持该档 -> 沿用。
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "high", "p", "m", "high"),
            std::string("high"));
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "medium", "p", "m", "high"),
            std::string("medium"));
}

RUN_TEST(SummaryRc1_DifferentRouteDoesNotInherit) {
  // 不同 provider 或不同 model：一律不带（上游 route 全等判定）。
  EXPECT_EQ(dsh::SummaryReasoningEffort("p1", "m", "high", "p2", "m", "high"),
            std::string());
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m1", "high", "p", "m2", "high"),
            std::string());
  // 未指定 latest 路由（空串）：无从沿用。
  EXPECT_EQ(dsh::SummaryReasoningEffort("", "", "high", "p", "m", "high"),
            std::string());
}

RUN_TEST(SummaryRc1_UnsupportedEffortIsDropped) {
  // 模型能力上限低于该档（cap=low 而请求是 high）-> 不带（上游 efforts.some 判定）。
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "high", "p", "m", "low"),
            std::string());
  // cap=none（不支持思考）时只有 none 受支持。
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "low", "p", "m", "none"),
            std::string());
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "none", "p", "m", "none"),
            std::string("none"));
  // 最新路由请求本身没带 reasoningEffort：没有可沿用的值。
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "", "p", "m", "high"),
            std::string());
  // 未知档位名：不猜。
  EXPECT_EQ(dsh::SummaryReasoningEffort("p", "m", "turbo", "p", "m", "high"),
            std::string());
}