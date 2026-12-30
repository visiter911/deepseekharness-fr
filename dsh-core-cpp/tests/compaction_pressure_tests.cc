// SPDX-License-Identifier: Apache-2.0
// tests/compaction_pressure_tests.cc -- 自动压缩的 pre-step 压力判定。
//
// 被测单元：dsh::DecidePressure / dsh::ShouldCompact（src/session/compaction.cc）。
// 对照原版 @deepseek-ai/dsh-compaction-basic：
//   * index.ts:369-374   resolveCompactSpec + `totalTokens < thresholdTokens` 才跳过
//   * config.ts:153-217  messageBudget/pressureBudget/threshold/retain 三段式与约束
//
// 0.4.0-alpha.1 适配（本文件改动处）：
//   * `compactionRetries` 已从配置中删除；
//   * **retain < threshold 的校验只在 retainTail=true 时做**（config.ts:777 口径）。
//     引用态（缺省）下 retainTokens 不参与选段，超大值是合法的 —— 原先那条
//     `RetainNotBelowThresholdIsAnError` 在 0.4 下必须反过来断言。
//
// 纯数据函数（不碰 Engine、不碰 surface 写），所以直接进 dsh_tests。

#include <cstdint>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/session/compaction.h"

namespace dsh_test {
// 只有声明：定义在 tests/main.cc。
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {  // 本 TU 私有的 Str（放进 dsh_test 会被链接器合并成随机其一）

template <typename T>
std::string Str(const T& v) {
  return std::to_string(v);
}
std::string Str(const std::string& v) { return v; }

}  // namespace

using dsh_test::Register;

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { Register(#name, &name); }                      \
  } reg_##name;                                                   \
  void name()
#define EXPECT_TRUE(cond)                                         \
  dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  dsh_test::Expect((actual) == (expected), __FILE__, __LINE__,    \
                   #actual " == " #expected, Str(expected),       \
                   Str(actual))

namespace {

dsh::TokenMeasurement MeasuredWith(double total) {
  dsh::TokenMeasurement m;
  dsh::TokenMeasurement::Node node;
  node.seq = 1;
  node.tokens = total;
  node.heuristic_tokens = total;
  m.nodes.push_back(node);
  m.surface_tokens = total;
  m.total_tokens = total;
  return m;
}

dsh::CompactPolicy DefaultPolicy() {
  dsh::CompactPolicy p;
  p.threshold_ratio = 0.8;
  p.headroom_tokens = 65536;
  p.retain_ratio = 0.16;
  p.retain_tokens.reset();
  // 0.4：缺省引用态（不校验 retain）。
  p.retain_tail = false;
  return p;
}

}  // namespace

RUN_TEST(CompactionPressure_BelowThresholdSkips) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  const dsh::Status st = dsh::DecidePressure(policy, 1048576, 65536, "p/m",
                                             MeasuredWith(800000), &d);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(d.should_compact, false);
  // floor(min(1048576*0.8=838860.8, (1048576-65536)-65536=917504)) = 838860
  EXPECT_EQ(d.spec.threshold_tokens, static_cast<std::int64_t>(838860));
}

RUN_TEST(CompactionPressure_AtThresholdCompacts) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  (void)dsh::DecidePressure(policy, 1048576, 65536, "p/m",
                            MeasuredWith(838860), &d);
  EXPECT_EQ(d.should_compact, true);
}

RUN_TEST(CompactionPressure_AboveThresholdCompacts) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  (void)dsh::DecidePressure(policy, 1048576, 65536, "p/m",
                            MeasuredWith(900000), &d);
  EXPECT_EQ(d.should_compact, true);
  EXPECT_EQ(d.measured_tokens, 900000.0);
}

RUN_TEST(CompactionPressure_ThresholdIsMinOfRatioAndPressureBudget) {
  dsh::CompactPolicy policy = DefaultPolicy();
  // 256 KiB 窗口：min(262144*0.8=209715.2, (262144-8192)-65536=188416) = 188416
  dsh::PressureDecision d;
  const dsh::Status st = dsh::DecidePressure(policy, 262144, 8192, "p/m",
                                             MeasuredWith(100000), &d);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(d.spec.threshold_tokens, static_cast<std::int64_t>(188416));
  EXPECT_EQ(d.should_compact, false);
  dsh::PressureDecision d2;
  (void)dsh::DecidePressure(policy, 262144, 8192, "p/m", MeasuredWith(188416), &d2);
  EXPECT_EQ(d2.should_compact, true);
}

RUN_TEST(CompactionPressure_RetainFromRatioWhenNoExplicitTokens) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  (void)dsh::DecidePressure(policy, 1048576, 65536, "p/m", MeasuredWith(900000), &d);
  // retain = floor(messageBudget(1048576-65536) * 0.16) = 157286
  // 0.4：引用态下这个值**不参与选段**（spec.retain_tail=false），但仍如实展开。
  EXPECT_EQ(d.spec.retain_tokens, static_cast<std::int64_t>(157286));
  EXPECT_EQ(d.spec.retain_tail, false);
}

RUN_TEST(CompactionPressure_RetainHonoursExplicitTokens) {
  dsh::CompactPolicy policy = DefaultPolicy();
  policy.retain_ratio.reset();
  policy.retain_tokens = 40000;
  dsh::PressureDecision d;
  (void)dsh::DecidePressure(policy, 1048576, 65536, "p/m", MeasuredWith(900000), &d);
  EXPECT_EQ(d.spec.retain_tokens, static_cast<std::int64_t>(40000));
}

RUN_TEST(CompactionPressure_InvalidWindowIsAnError) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  const dsh::Status st = dsh::DecidePressure(policy, 0, 65536, "p/m", MeasuredWith(1), &d);
  EXPECT_TRUE(!st.ok());
}

RUN_TEST(CompactionPressure_ReservedConsumesWholeWindowIsAnError) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  const dsh::Status st =
      dsh::DecidePressure(policy, 65536, 65536, "p/m", MeasuredWith(1), &d);
  EXPECT_TRUE(!st.ok());
}

// 0.4 适配：本条原先断言「retain > threshold 必须报错」。0.4 只在 retainTail=true
// 时校验（config.ts:777），所以拆成两条：引用态放行、保留态拒绝。

RUN_TEST(CompactionPressure_RetainAboveThresholdAllowedInQuoteMode) {
  dsh::CompactPolicy policy = DefaultPolicy();  // retain_tail = false
  policy.retain_ratio.reset();
  policy.retain_tokens = 900000;  // > threshold 838860
  dsh::PressureDecision d;
  const dsh::Status st =
      dsh::DecidePressure(policy, 1048576, 65536, "p/m", MeasuredWith(900000), &d);
  EXPECT_TRUE(st.ok());  // 引用态：retainTokens 不参与选段，超大合法
}

RUN_TEST(CompactionPressure_RetainAboveThresholdRejectedWhenRetainTailTrue) {
  dsh::CompactPolicy policy = DefaultPolicy();
  policy.retain_tail = true;  // 保留态才校验
  policy.retain_ratio.reset();
  policy.retain_tokens = 900000;  // > threshold 838860
  dsh::PressureDecision d;
  const dsh::Status st =
      dsh::DecidePressure(policy, 1048576, 65536, "p/m", MeasuredWith(900000), &d);
  EXPECT_TRUE(!st.ok());
}

RUN_TEST(CompactionPressure_ShouldCompactWrapperMatchesDecide) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  bool should = false;
  EXPECT_TRUE(dsh::ShouldCompact(policy, 1048576, 65536, "p/m",
                                 MeasuredWith(700000), &should).ok());
  EXPECT_EQ(should, false);
  EXPECT_TRUE(dsh::ShouldCompact(policy, 1048576, 65536, "p/m",
                                 MeasuredWith(850000), &should).ok());
  EXPECT_EQ(should, true);
}

RUN_TEST(CompactionPressure_NullOutIsAnError) {
  const dsh::CompactPolicy policy = DefaultPolicy();
  EXPECT_TRUE(!dsh::DecidePressure(policy, 1048576, 65536, "p/m",
                                   MeasuredWith(1), nullptr).ok());
  EXPECT_TRUE(!dsh::ShouldCompact(policy, 1048576, 65536, "p/m",
                                  MeasuredWith(1), nullptr).ok());
}

// ---------------------------------------- 0.4：引用态下 quoteTokens 的展开口径

RUN_TEST(CompactionPressure_QuoteTokensExpandAgainstWholeWindow) {
  // spec.quote_tokens = retain_tail ? 0 : min(floor(W * quoteRatio), quoteTokens)
  dsh::CompactPolicy policy = DefaultPolicy();
  dsh::PressureDecision d;
  const dsh::Status st =
      dsh::DecidePressure(policy, 1048576, 65536, "p/m", MeasuredWith(900000), &d);
  EXPECT_TRUE(st.ok());
  // min(floor(1048576*0.16)=167772, 32768) = 32768（quoteTokens 封顶）
  EXPECT_EQ(d.spec.quote_tokens, static_cast<std::int64_t>(32768));
}

RUN_TEST(CompactionPressure_QuoteTokensZeroWhenRetainTailTrue) {
  // 保留态不引用（预算归零）。
  dsh::CompactPolicy policy = DefaultPolicy();
  policy.retain_tail = true;
  dsh::PressureDecision d;
  const dsh::Status st =
      dsh::DecidePressure(policy, 1048576, 65536, "p/m", MeasuredWith(900000), &d);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(d.spec.quote_tokens, static_cast<std::int64_t>(0));
}
