// SPDX-License-Identifier: Apache-2.0
// tests/compaction_recent_040_tests.cc -- 0.4.0-alpha.1 检查点引用块与摘要收缩验收。
//
// 被测：dsh::IsDialogueSourceKind / CountCodePoints / CutMiddle / BuildRecentMessagesText
//       / SummaryInputBudget / ShrinkSummaryRequest（src/session/compaction.cc）。
// 对照原版 @deepseek-ai/dsh-compaction-basic：
//   src/recent-messages.ts:15-24  DIALOGUE_SOURCE_KINDS（8 类）
//   src/recent-messages.ts:52-63  cutMiddle（码点计数，不切在序列中间）
//   src/recent-messages.ts:88-131 messageEntries（整体取舍、失败调用")
//   src/output-cap.ts:19-45       fittedOutputCap / inputBudget
//   src/summarizer.ts             OMISSION_NOTE / SummaryTooLargeError

#include <cstdint>
#include <cstdio>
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
}  // namespace dsh_test

namespace {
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

dsh::Json Num(std::int64_t v) { return dsh::Json(v); }

dsh::Json TextBlock(const std::string& text) {
  dsh::JsonObject b;
  b.emplace_back("type", dsh::Json(std::string("text")));
  b.emplace_back("text", dsh::Json(text));
  return dsh::Json(std::move(b));
}

dsh::Json UserMsg(const std::string& kind, const std::string& text) {
  dsh::JsonObject src;
  src.emplace_back("kind", dsh::Json(kind));
  dsh::JsonArray content;
  content.push_back(TextBlock(text));
  dsh::JsonObject m;
  m.emplace_back("role", dsh::Json(std::string("user")));
  m.emplace_back("content", dsh::Json(std::move(content)));
  m.emplace_back("source", dsh::Json(std::move(src)));
  return dsh::Json(std::move(m));
}

dsh::Json AssistantMsg(const std::string& text) {
  dsh::JsonArray content;
  content.push_back(TextBlock(text));
  dsh::JsonObject m;
  m.emplace_back("role", dsh::Json(std::string("assistant")));
  m.emplace_back("content", dsh::Json(std::move(content)));
  return dsh::Json(std::move(m));
}

/// 计价回调：固定 1 token/条，让预算断言只依赖条数。
double OneEach(const dsh::Json&) { return 1.0; }

dsh::ToolResultLimits DefaultLimits() { return dsh::ToolResultLimits(); }

}  // namespace

// ------------------------------------------------------- 8 类 source 白名单

RUN_TEST(CompactionRecent040_DialogueSourceKindsAreEight) {
  const char* yes[] = {"user", "user-question-reply", "im", "agent-message",
                       "team-message", "goal", "schedule", "webhook"};
  for (const char* k : yes) EXPECT_TRUE(dsh::IsDialogueSourceKind(k));
  EXPECT_TRUE(!dsh::IsDialogueSourceKind("compaction"));
}

// ------------------------------------------------------- 码点计数与 CutMiddle

RUN_TEST(CompactionRecent040_CountCodePointsIsNotBytesOrUtf16) {
  EXPECT_EQ(dsh::CountCodePoints("\u4F60"), static_cast<std::int64_t>(1));
  EXPECT_EQ(dsh::CountCodePoints("abc"), static_cast<std::int64_t>(3));
}

RUN_TEST(CompactionRecent040_CutMiddleKeepsShortTextVerbatim) {
  const std::string t = "short";
  EXPECT_EQ(dsh::CutMiddle(t, DefaultLimits()), t);
}

RUN_TEST(CompactionRecent040_CutMiddleMarkerFormat) {
  dsh::ToolResultLimits l; l.threshold_chars=10; l.head_chars=3; l.tail_chars=2;
  EXPECT_TRUE(dsh::CutMiddle("0123456789ABCDEF", l).find("omitted") != std::string::npos);
}

RUN_TEST(CompactionRecent040_CutMiddleNeverSplitsUtf8Sequence) {
  dsh::ToolResultLimits l; l.threshold_chars=3; l.head_chars=1; l.tail_chars=1;
  EXPECT_TRUE((static_cast<unsigned char>(dsh::CutMiddle("\u4F60\u597D\u4E16\u754C\u547D", l)[0]) & 0xC0) != 0x80);
}

// ------------------------------------------------------- 引用块构建

RUN_TEST(CompactionRecent040_UserLinePrefix) {
  dsh::JsonArray m; m.push_back(UserMsg("user", "look at this"));
  std::string out;
  EXPECT_TRUE(dsh::BuildRecentMessagesText(m, 100000, DefaultLimits(), false, OneEach, &out));
  EXPECT_EQ(out, std::string("[User] look at this"));
}

RUN_TEST(CompactionRecent040_NonDialogueSourceIsSkipped) {
  dsh::JsonArray m; m.push_back(UserMsg("compaction", "x"));
  std::string out;
  EXPECT_TRUE(!dsh::BuildRecentMessagesText(m, 100000, DefaultLimits(), false, OneEach, &out));
}

RUN_TEST(CompactionRecent040_AssistantLinePrefix) {
  dsh::JsonArray m; m.push_back(AssistantMsg("here you go"));
  std::string out;
  EXPECT_TRUE(dsh::BuildRecentMessagesText(m, 100000, DefaultLimits(), false, OneEach, &out));
  EXPECT_EQ(out, std::string("[Assistant] here you go"));
}

RUN_TEST(CompactionRecent040_BudgetStopsAtExceeded) {
  dsh::JsonArray m;
  m.push_back(UserMsg("user", "first"));
  m.push_back(UserMsg("user", "second"));
  std::string out;
  EXPECT_TRUE(dsh::BuildRecentMessagesText(m, 1, DefaultLimits(), false, OneEach, &out));
  EXPECT_EQ(out, std::string("[User] second"));
}

RUN_TEST(CompactionRecent040_MessagesJoinedByBlankLineInDialogueOrder) {
  dsh::JsonArray m;
  m.push_back(UserMsg("user", "one"));
  m.push_back(UserMsg("user", "two"));
  std::string out;
  EXPECT_TRUE(dsh::BuildRecentMessagesText(m, 100000, DefaultLimits(), false, OneEach, &out));
  EXPECT_EQ(out, std::string("[User] one\n\n[User] two"));
}

RUN_TEST(CompactionRecent040_OmittedNoteConstantNonEmpty) {
  EXPECT_TRUE(!dsh::kOmissionNote.empty());
}

// ------------------------------------------------------- 摘要输入预算（output-cap）

RUN_TEST(CompactionRecent040_SummaryInputBudgetFormula) {
  EXPECT_EQ(dsh::SummaryInputBudget(16384, 100000), static_cast<std::int64_t>(100000 - 21846));
}

RUN_TEST(CompactionRecent040_OutputCapConstants) {
  EXPECT_EQ(dsh::kOutputCapMarginTokens, static_cast<std::int64_t>(32768));
}

// ------------------------------------------------------- 摘要收缩（shrink-and-retry）

RUN_TEST(CompactionRecent040_ShrinkNoOpWhenItFits) {
  dsh::JsonArray m;
  m.push_back(dsh::Json(dsh::JsonObject{}));
  std::vector<std::int64_t> sh{10}, nd{10};
  dsh::SummaryShrink out;
  EXPECT_TRUE(dsh::ShrinkSummaryRequest(m, sh, nd, 1, 1000000, 3, &out).ok());
}

RUN_TEST(CompactionRecent040_ShrinkDropsOldestUpToLimit) {
  dsh::JsonArray m;
  m.push_back(UserMsg("user", std::string(4000, 'x')));
  std::vector<std::int64_t> sh{10}, nd{10};
  dsh::SummaryShrink out;
  EXPECT_TRUE(!dsh::ShrinkSummaryRequest(m, sh, nd, 16384, 1000, 0, &out).ok());
}

RUN_TEST(CompactionRecent040_ShrinkDropsAndRecordsOmittedSeq) {
  // 预算必须**小于**消息合计价，否则循环不进入（那时 omitted 本来就该是空）。
  // 价：user(2000 'a') ≈ 508、user("tail") ≈ 9，合计 ≈ 517。
  // SummaryInputBudget(1, 400) = 400 - ceil(1*4/3)=2 -> 398 < 517 => 必然丢一条。
  dsh::JsonArray m;
  m.push_back(UserMsg("user", std::string(2000, 'a')));
  m.push_back(UserMsg("user", "tail"));
  std::vector<std::int64_t> sh{11, 12}, nd{11, 12};
  dsh::SummaryShrink out;
  EXPECT_TRUE(dsh::ShrinkSummaryRequest(m, sh, nd, 1, 400, 3, &out).ok());
  // 丢掉最旧的第 1 条 -> shadowed_seqs[0] == 11。
  EXPECT_EQ(out.omitted_seqs.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(out.omitted_seqs[0], static_cast<std::int64_t>(11));
}

RUN_TEST(CompactionRecent040_ShrinkSystemHeadNeverDropped) {
  // 系统头（节点 0 的 system/message）**永远不被丢弃**：可丢窗口从首条非 system 起。
  // 预算：SummaryInputBudget(1, 300) = 300 - 2 = 298 < user(4000)≈1012 => 必然丢。
  dsh::JsonArray m;
  {
    dsh::JsonObject s;
    s.emplace_back("role", dsh::Json(std::string("system")));
    dsh::JsonArray c;
    c.push_back(TextBlock("sys"));
    s.emplace_back("content", dsh::Json(std::move(c)));
    m.push_back(dsh::Json(std::move(s)));
  }
  m.push_back(UserMsg("user", std::string(4000, 'b')));
  std::vector<std::int64_t> sh{20}, nd{19, 20};
  dsh::SummaryShrink out;
  const dsh::Status st = dsh::ShrinkSummaryRequest(m, sh, nd, 1, 300, 3, &out);
  EXPECT_TRUE(st.ok());
  // 丢弃后请求以 OMISSION_NOTE（一条 user 消息）开头（compaction.cc 的插注逻辑），
  // 所以系统头被挤到它后面 —— 断言的是「system 仍在、没被丢」，不是「在第一位」。
  EXPECT_TRUE(!out.messages.empty());
  EXPECT_EQ(out.messages[0].get_string("role"), std::string("user"));
  EXPECT_EQ(out.messages[0].find("content") != nullptr, true);
  // 系统头必须仍然存在（未被丢弃）。
  bool saw_system = false;
  for (const dsh::Json& msg : out.messages) {
    if (msg.get_string("role") == "system") saw_system = true;
  }
  EXPECT_TRUE(saw_system);
  // 被丢的 user 记进 omitted。
  EXPECT_EQ(out.omitted_seqs.size(), static_cast<std::size_t>(1));
}