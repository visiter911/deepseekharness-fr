// SPDX-License-Identifier: Apache-2.0
// tests/reasoning_levels_tests.cc -- 推理等级多选（reasoning_levels）的纯逻辑验收。
//
// 被测：
//   * core/engine.h 的 ReasoningRank / ReasoningName / IsReasoningLevel
//     —— 7 档升序：none < minimal < low < medium < high < xhigh < max；
//   * core/engine.h 的 ResolveReasoningEffort（**生效档位的唯一实现**）：
//     模型配了 reasoning_levels（可选集合）时按集合裁剪，没配则沿用旧的
//     「选择与能力上限取小」语义；
//   * llm/openai.h 的 IsValidReasoningEffort —— 决定 reasoning_effort 发不发。
//
// 为什么要测这几条：等级表是「字符串 <-> 序号」的映射，改一处漏一处就会出现
// 「选了 max 却按 high 发」「客户端拿到空集合」这类静默错配，而且它们都是纯函数，
// 没有 IO，最适合在这里钉死。
//
// 未覆盖（如实）：BuildRequestBody 在 openai.cc 的匿名命名空间里，外部不可调用，
// 所以「请求体里到底有没有 reasoning_effort 字段」只能靠 userId 级的
// IsValidReasoningEffort 判定 + 代码审查来保证；真正的线上报文未在此实测。

#include <cstdint>
#include <string>
#include <vector>

// 等级表 / 生效档位解析的**唯一实现**在 llm 层（core/engine.h 只是 using 转出）：
// 那样 core 与 llm 共用一份，测试也不必 include core 的一堆模块头。
#include "dsh/llm/openai.h"
#include "llm_settings_priority.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {  // 本 TU 私有（放进 dsh_test 会被链接器跨 TU 合并）
std::string Str(const std::string& v) { return v; }
template <typename T>
std::string Str(const T& v) { return std::to_string(v); }
}  // namespace

using dsh_test::Register;

#define EXPECT_TRUE(cond)                                         \
  dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  dsh_test::Expect((actual) == (expected), __FILE__, __LINE__,    \
                   #actual " == " #expected, Str(expected), Str(actual))
#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { Register(#name, &name); }                      \
  } reg_##name;                                                   \
  void name()

namespace {

const std::vector<std::string> kAllLevels = {"none",    "minimal", "low",  "medium",
                                             "high",    "xhigh",   "max"};

}  // namespace

// ---- 等级表：7 档升序，字符串 <-> 序号一一对应 ----

RUN_TEST(Reasoning_RankIsStrictlyAscending) {
  for (std::size_t i = 0; i < kAllLevels.size(); ++i) {
    EXPECT_EQ(dsh::ReasoningRank(kAllLevels[i]), static_cast<int>(i));
    EXPECT_EQ(dsh::ReasoningName(static_cast<int>(i)), kAllLevels[i]);
  }
}

RUN_TEST(Reasoning_UnknownNamesFallBackToNone) {
  for (const char* bad : {"", "off", "HIGH", "ultra", "nonee", "12"}) {
    EXPECT_EQ(dsh::ReasoningRank(bad), 0);
    EXPECT_TRUE(!dsh::IsReasoningLevel(bad));
  }
  EXPECT_EQ(dsh::ReasoningName(-1), std::string("none"));
  EXPECT_EQ(dsh::ReasoningName(99), std::string("none"));
}

RUN_TEST(Reasoning_IsValidLevelCoversNoneAndSixEfforts) {
  for (const std::string& level : kAllLevels) EXPECT_TRUE(dsh::IsReasoningLevel(level));
  // llm 侧判定：none 不算「要发 effort」的档，其余六个都算。
  EXPECT_TRUE(!dsh::IsValidReasoningEffort("none"));
  for (std::size_t i = 1; i < kAllLevels.size(); ++i) {
    EXPECT_TRUE(dsh::IsValidReasoningEffort(kAllLevels[i]));
  }
  EXPECT_TRUE(!dsh::IsValidReasoningEffort("off"));
  EXPECT_TRUE(!dsh::IsValidReasoningEffort(""));
}

// ---- 旧语义：没有 reasoning_levels 时与改动前逐字节一致 ----

RUN_TEST(Reasoning_LegacySemanticsWithoutLevels) {
  const std::vector<std::string> no_levels;
  // cap == none 视为「上限没配」，不裁剪（UI 对未配上限的模型按全档可选展示）。
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", no_levels, "none"), std::string("max"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("high", no_levels, ""), std::string("high"));
  // 配了上限就取小。
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", no_levels, "medium"), std::string("medium"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("low", no_levels, "high"), std::string("low"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("high", no_levels, "high"), std::string("high"));
  // 非法选择按 none。
  EXPECT_EQ(dsh::ResolveReasoningEffort("bogus", no_levels, "high"), std::string("none"));
}

// ---- 多选语义：按可选集合裁剪 ----

RUN_TEST(Reasoning_LevelsChoiceInsideSetIsUsed) {
  // 用户选的档就在集合里 -> 用它（这是「高 + max」这类多选的主路径）。
  const std::vector<std::string> levels = {"high", "max"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("high", levels, "none"), std::string("high"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", levels, "none"), std::string("max"));
}

RUN_TEST(Reasoning_LevelsSnapshotToNearestLower) {
  // 选 high+max 但用户点 medium -> 集合里 <= medium 的最高档是 high。
  const std::vector<std::string> levels = {"high", "max"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("medium", levels, "none"), std::string("high"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("low", levels, "none"), std::string("high"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("none", levels, "none"), std::string("high"));
}

RUN_TEST(Reasoning_LevelsFallsBackToLowestWhenNothingBelow) {
  // 集合里没有 <= 所选 的档 -> 取集合最低档。
  const std::vector<std::string> levels = {"high", "max"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("minimal", levels, "none"), std::string("high"));
  // 另一组：集合最低是 low。
  const std::vector<std::string> levels2 = {"low", "xhigh"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("none", levels2, "none"), std::string("low"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("medium", levels2, "none"), std::string("low"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("high", levels2, "none"), std::string("low"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", levels2, "none"), std::string("xhigh"));
}

RUN_TEST(Reasoning_LevelsIgnoreLegacyCap) {
  // 有 reasoning_levels 时，旧上限字段不再参与（集合才是权威）。
  const std::vector<std::string> levels = {"high", "max"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", levels, "low"), std::string("max"));
}

RUN_TEST(Reasoning_LevelsDropIllegalEntries) {
  // 设置被手改坏时，非法项要被忽略而不是让结果变成空/垃圾。
  const std::vector<std::string> levels = {"bogus", "high", "", "max"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", levels, "none"), std::string("max"));
  // 全是非法项：集合非空但没有任何合法档，一律回 none（不假装用户配了东西）。
  const std::vector<std::string> all_bad = {"bogus", "nope"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("high", all_bad, "none"), std::string("none"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("max", all_bad, "high"), std::string("none"));
}

RUN_TEST(Reasoning_SingleLevelSetAlwaysWins) {
  // 只有一个档时，无论选哪档都取它（多选 UI 只勾一个的情形）。
  const std::vector<std::string> only_medium = {"medium"};
  for (const std::string& want : kAllLevels) {
    EXPECT_EQ(dsh::ResolveReasoningEffort(want, only_medium, "none"),
              std::string("medium"));
  }
}
// ---- A：本次生效的 provider 解析（用量归属的根因） ----

RUN_TEST(Provider_ExplicitSelectionWinsOverEverything) {
  // 用户在输入卡里选了别家的模型：这一档优先级最高。
  EXPECT_EQ(dsh::tools::ResolveActiveProvider("deepseek", "other", "deepseek-official", true),
            std::string("deepseek"));
}

RUN_TEST(Provider_DefaultProviderUsedWhenNoExplicitSelection) {
  EXPECT_EQ(dsh::tools::ResolveActiveProvider("", "other", "deepseek-official", true),
            std::string("other"));
}

RUN_TEST(Provider_DeletedDefaultFallsBackToCompiled) {
  // default_provider 字段还在但那个 provider 已被删掉：不算生效。
  EXPECT_EQ(dsh::tools::ResolveActiveProvider("", "gone", "deepseek-official", false),
            std::string("deepseek-official"));
}

RUN_TEST(Provider_NothingConfiguredUsesCompiledDefault) {
  EXPECT_EQ(dsh::tools::ResolveActiveProvider("", "", "deepseek-official", false),
            std::string("deepseek-official"));
}

RUN_TEST(Provider_NeverStrandsOnEmpty) {
  // 回归：无论怎么配，结果都不该是空串（用量归属必须有值）。
  for (const char* sel : {"", "a"}) {
    for (const char* def : {"", "b"}) {
      for (int exists = 0; exists <= 1; ++exists) {
        const std::string got =
            dsh::tools::ResolveActiveProvider(sel, def, "compiled", exists == 1);
        EXPECT_TRUE(!got.empty());
      }
    }
  }
}
// ---- 集合里含 "none"：它是一档，不是「没配」 ----

RUN_TEST(Reasoning_NoneInSetIsSelectable) {
  // UI chips 七档全有，用户点亮「无」+「高」-> ["none","high"]。
  // 选 none 且 none 在集合里 -> none（不是被当成「没配」而升到 high）。
  const std::vector<std::string> levels = {"none", "high"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("none", levels, "none"), std::string("none"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("high", levels, "none"), std::string("high"));
}

RUN_TEST(Reasoning_NoneLowestTakesNoneForWeakerChoices) {
  // 只有「无」和「高」两档时，用户要 low/medium：<= 它们的最高档是 none，
  // 给他「无」就对（不能硬塞 high —— 那是用户没点亮也不支持的强度）。
  const std::vector<std::string> levels = {"none", "high"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("minimal", levels, "none"), std::string("none"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("low", levels, "none"), std::string("none"));
  EXPECT_EQ(dsh::ResolveReasoningEffort("medium", levels, "none"), std::string("none"));
}

RUN_TEST(Reasoning_SetWithoutNoneNeverReturnsNoneUnlessEmpty) {
  // 集合没点亮「无」时，用户选 none 也不能凭空得到 none ——
  // 取集合里 <= none 的最高档没有，于是回集合最低档（这里是 medium）。
  const std::vector<std::string> levels = {"medium", "max"};
  EXPECT_EQ(dsh::ResolveReasoningEffort("none", levels, "none"), std::string("medium"));
}

RUN_TEST(Reasoning_NoneOnlySetAlwaysNone) {
  // 只点亮「无」：这个模型只有关闭思考一档。
  const std::vector<std::string> levels = {"none"};
  for (const std::string& want : kAllLevels) {
    EXPECT_EQ(dsh::ResolveReasoningEffort(want, levels, "high"), std::string("none"));
  }
}
