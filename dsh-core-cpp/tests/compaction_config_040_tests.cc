// SPDX-License-Identifier: Apache-2.0
// tests/compaction_config_040_tests.cc -- 0.4.0-alpha.1 compaction 配置层验收。
//
// 被测：dsh::ResolveCompactPolicy / dsh::ResolveCompactSpec（src/session/compaction.cc）。
// 对照原版 @deepseek-ai/dsh-compaction-basic：
//   config.ts:20-23   缺省族（0.8 / 0.16 / 0.16 / 32768 / 16384 / 2048-1536-448）
//   config.ts:329-334 validateKeys：未知键报错（compactionRetries 已在 0.4 删除）
//   config.ts:153-217 resolveCompactSpec 三段式 + retain 只在 retainTail 时校验
//   config.ts:449-462 assertToolResultLimitsFit：head + 39 + tail <= threshold

#include <cstdint>
#include <sstream>
#include <type_traits>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/session/compaction.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}

namespace {  // 本 TU 私有 Str：放进 dsh_test 会被链接器跨 TU 合并成随机其一
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}
}  // namespace

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { ::dsh_test::Register(#name, &name); }           \
  } reg_##name;                                                   \
  void name()
#define EXPECT_TRUE(cond)                                         \
  ::dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  ::dsh_test::Expect((actual) == (expected), __FILE__, __LINE__, \
                   #actual " == " #expected, Str(expected),       \
                   Str(actual))

namespace {

dsh::Json Empty() { return dsh::Json(dsh::JsonObject{}); }
dsh::Json Num(std::int64_t v) { return dsh::Json(v); }
dsh::Json NumD(double v) { return dsh::Json(v); }
dsh::Json Bool(bool v) { return dsh::Json(v); }

dsh::Json OneKey(const std::string& key, dsh::Json value) {
  dsh::JsonObject o;
  o.emplace_back(key, std::move(value));
  return dsh::Json(std::move(o));
}

dsh::Json TwoKeys(const std::string& k1, dsh::Json v1,
                  const std::string& k2, dsh::Json v2) {
  dsh::JsonObject o;
  o.emplace_back(k1, std::move(v1));
  o.emplace_back(k2, std::move(v2));
  return dsh::Json(std::move(o));
}

dsh::Json Limits(std::int64_t threshold, std::int64_t head, std::int64_t tail) {
  dsh::JsonObject o;
  o.emplace_back("thresholdChars", Num(threshold));
  o.emplace_back("headChars", Num(head));
  o.emplace_back("tailChars", Num(tail));
  return dsh::Json(std::move(o));
}

}  // namespace

// ------------------------------------------------------------ 默认值（0.4 新增字段）

RUN_TEST(CompactionConfig040_DefaultsMatchUpstream) {
  dsh::CompactPolicy p;
  EXPECT_TRUE(dsh::ResolveCompactPolicy(Empty(), &p).ok());
  EXPECT_EQ(p.threshold_ratio, 0.8);
  EXPECT_EQ(p.headroom_tokens, static_cast<std::int64_t>(65536));
  // 0.4 语义翻转：缺省是**引用态**（不在检查点后保留原始尾部）。
  EXPECT_EQ(p.retain_tail, false);
  EXPECT_EQ(p.quote_ratio, 0.16);
  EXPECT_EQ(p.quote_tokens, static_cast<std::int64_t>(32768));
  EXPECT_EQ(p.quote_before_summary, false);
  EXPECT_EQ(p.include_failed_tool_calls, false);
  EXPECT_EQ(p.min_summary_tokens, static_cast<std::int64_t>(16384));
  EXPECT_EQ(p.max_summary_omissions, static_cast<std::int64_t>(3));
  EXPECT_EQ(p.summary_tool_threshold_chars, static_cast<std::int64_t>(2048));
  EXPECT_EQ(p.summary_tool_head_chars, static_cast<std::int64_t>(1536));
  EXPECT_EQ(p.summary_tool_tail_chars, static_cast<std::int64_t>(448));
  EXPECT_EQ(p.max_pressure_failures, static_cast<std::int64_t>(3));
  EXPECT_EQ(p.max_overflow_retries, static_cast<std::int64_t>(1));
  EXPECT_EQ(p.auto_compaction, true);
}

// ---------------------------------------------- compactionRetries 已删除（必须报错）

RUN_TEST(CompactionConfig040_CompactionRetriesIsUnknownKey) {
  dsh::CompactPolicy p;
  const dsh::Status st =
      dsh::ResolveCompactPolicy(OneKey("compactionRetries", Num(2)), &p);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.message().find("compactionRetries") != std::string::npos);
}

RUN_TEST(CompactionConfig040_UnknownTopLevelKey) {
  dsh::CompactPolicy p;
  EXPECT_TRUE(!dsh::ResolveCompactPolicy(OneKey("noSuchField", Num(1)), &p).ok());
}

// ---------------------------------------------------------------- retainTail 语义

RUN_TEST(CompactionConfig040_RetainRatioNotValidatedWhenRetainTailFalse) {
  // 引用态下 retainRatio 不参与选择，因此**不做** retain < threshold 校验。
  dsh::CompactPolicy p;
  EXPECT_TRUE(dsh::ResolveCompactPolicy(OneKey("retainRatio", NumD(0.99)), &p).ok());
  EXPECT_EQ(p.retain_tail, false);
  EXPECT_EQ(*p.retain_ratio, 0.99);
}

RUN_TEST(CompactionConfig040_RetainTailTrueIsAccepted) {
  dsh::CompactPolicy p;
  EXPECT_TRUE(dsh::ResolveCompactPolicy(OneKey("retainTail", Bool(true)), &p).ok());
  EXPECT_EQ(p.retain_tail, true);
}

RUN_TEST(CompactionConfig040_RetainTailTrueRejectsRatioAboveThreshold) {
  // retainTail=true 时 retainRatio 必须 < thresholdRatio（0.8）。
  dsh::CompactPolicy p;
  const dsh::Status st = dsh::ResolveCompactPolicy(
      TwoKeys("retainTail", Bool(true), "retainRatio", NumD(0.9)), &p);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.message().find("retainRatio") != std::string::npos);
}

RUN_TEST(CompactionConfig040_RetainRatioAndTokensMutuallyExclusive) {
  dsh::CompactPolicy p;
  const dsh::Status st = dsh::ResolveCompactPolicy(
      TwoKeys("retainRatio", NumD(0.2), "retainTokens", Num(1000)), &p);
  EXPECT_TRUE(!st.ok());
}

// ------------------------------------------------- 0.4 新增引用态字段（透传与校验）

RUN_TEST(CompactionConfig040_QuoteFieldsAreParsed) {
  dsh::CompactPolicy p;
  const dsh::Status st = dsh::ResolveCompactPolicy(
      TwoKeys("quoteRatio", NumD(0.25), "quoteTokens", Num(1234)), &p);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(p.quote_ratio, 0.25);
  EXPECT_EQ(p.quote_tokens, static_cast<std::int64_t>(1234));
}

RUN_TEST(CompactionConfig040_QuoteTokensZeroIsLegal) {
  // quoteTokens=0 表示「不引用对话」，是合法值不是禁用。
  dsh::CompactPolicy p;
  EXPECT_TRUE(dsh::ResolveCompactPolicy(OneKey("quoteTokens", Num(0)), &p).ok());
  EXPECT_EQ(p.quote_tokens, static_cast<std::int64_t>(0));
}

RUN_TEST(CompactionConfig040_BoolFieldsParsed) {
  dsh::CompactPolicy p;
  dsh::JsonObject o;
  o.emplace_back("quoteBeforeSummary", Bool(true));
  o.emplace_back("includeFailedToolCalls", Bool(true));
  dsh::Json cfg(std::move(o));
  EXPECT_TRUE(dsh::ResolveCompactPolicy(cfg, &p).ok());
  EXPECT_EQ(p.quote_before_summary, true);
  EXPECT_EQ(p.include_failed_tool_calls, true);
}

RUN_TEST(CompactionConfig040_MaxSummaryOmissionsZeroIsLegal) {
  // 0 = 从不省略（是合法值，不是禁用压缩）。
  dsh::CompactPolicy p;
  EXPECT_TRUE(dsh::ResolveCompactPolicy(OneKey("maxSummaryOmissions", Num(0)), &p).ok());
  EXPECT_EQ(p.max_summary_omissions, static_cast<std::int64_t>(0));
}

RUN_TEST(CompactionConfig040_MaxPressureFailuresMustBePositive) {
  dsh::CompactPolicy p;
  EXPECT_TRUE(!dsh::ResolveCompactPolicy(OneKey("maxPressureFailures", Num(0)), &p).ok());
}

// -------------------------------------- summaryToolResultLimits 加载期 head+39+tail

RUN_TEST(CompactionConfig040_ToolLimitsFitAccepted) {
  dsh::CompactPolicy p;
  // 1536 + 39 + 448 = 2023 <= 2048，正好是上游缺省。
  EXPECT_TRUE(dsh::ResolveCompactPolicy(
      OneKey("summaryToolResultLimits", Limits(2048, 1536, 448)), &p).ok());
  EXPECT_EQ(p.summary_tool_head_chars, static_cast<std::int64_t>(1536));
}

RUN_TEST(CompactionConfig040_ToolLimitsOverflowIsLoadTimeError) {
  dsh::CompactPolicy p;
  // 2000 + 39 + 100 = 2139 > 2048 -> 加载期报错（不是运行期才发现裁不下）。
  const dsh::Status st = dsh::ResolveCompactPolicy(
      OneKey("summaryToolResultLimits", Limits(2048, 2000, 100)), &p);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.message().find("39") != std::string::npos);
}

RUN_TEST(CompactionConfig040_ToolLimitsExactFitAccepted) {
  dsh::CompactPolicy p;
  // 恰好 2009 + 39 + 0 = 2048，边界必须接受。
  EXPECT_TRUE(dsh::ResolveCompactPolicy(
      OneKey("summaryToolResultLimits", Limits(2048, 2009, 0)), &p).ok());
}

RUN_TEST(CompactionConfig040_ToolLimitsUnknownSubKey) {
  dsh::CompactPolicy p;
  dsh::JsonObject bad;
  bad.emplace_back("thresholdChars", Num(2048));
  bad.emplace_back("noSuch", Num(1));
  EXPECT_TRUE(!dsh::ResolveCompactPolicy(
      OneKey("summaryToolResultLimits", dsh::Json(std::move(bad))), &p).ok());
}
