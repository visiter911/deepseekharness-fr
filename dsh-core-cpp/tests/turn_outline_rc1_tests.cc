// SPDX-License-Identifier: Apache-2.0
// tests/turn_outline_rc1_tests.cc —— 0.4.0-rc.1 turnOutline 投影的纯函数验收。
//
// 被测：SessionProjections 的 turnOutline 折叠（src/session/projections.cc）。
// 上游：packages/session/session-turn-outline/src/{types,projection}.ts
//   * TurnOutlineEntry = {turn, seq, prompt, response}，按 turn 严格递增；
//   * prompt 预览 ≤50、response 预览 ≤120，超限以 '…' 收尾；
//   * user/message 只认 source.kind=='user' 且只填最新一轮的首条；
//   * assistant/message 进 draft（**不投影**），turn/end 才提交为 response；
//   * turn/start 的顺序守卫：turn 号不前进就不追加。
#include <cstdint>
#include <sstream>
#include <string>

#include "dsh/core/json.h"
#include "dsh/session/projections.h"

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
      ::dsh_test::Register(#fn, &fn);                                         \
  static void fn()

namespace {
using dsh::Json;

Json TurnStart(std::int64_t turn) {
  Json data(Json(dsh::JsonObject{}));
  data["turn"] = Json(turn);
  return data;
}

Json UserMessage(const char* kind, const char* text) {
  dsh::JsonArray content;
  dsh::JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(std::string(text)));
  content.push_back(Json(dsh::JsonObject(std::move(block))));
  Json data(Json(dsh::JsonObject{}));
  data["content"] = Json(std::move(content));
  dsh::JsonObject source;
  source.emplace_back("kind", Json(std::string(kind)));
  data["source"] = Json(dsh::JsonObject(std::move(source)));
  return data;
}

Json AssistantMessage(const std::string& text) {
  dsh::JsonArray content;
  dsh::JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(text));
  content.push_back(Json(dsh::JsonObject(std::move(block))));
  dsh::JsonObject message;
  message.emplace_back("role", Json(std::string("assistant")));
  message.emplace_back("content", Json(dsh::JsonArray(std::move(content))));
  return Json(dsh::JsonObject(std::move(message)));
}

Json TurnEnd() { return Json(dsh::JsonObject{}); }

}  // namespace

RUN_TEST(TurnOutlineRc1_TurnStartAppendsEntryWithSeq) {
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1000, TurnStart(1), 7);
  const Json view = projections.TurnOutline();
  EXPECT_TRUE(view.is_array());
  EXPECT_EQ(view.array().size(), static_cast<std::size_t>(1));
  const Json& entry = view.array()[0];
  EXPECT_EQ(entry.get_int64("turn", 0), static_cast<std::int64_t>(1));
  EXPECT_EQ(entry.get_int64("seq", 0), static_cast<std::int64_t>(7));
  EXPECT_EQ(entry.get_string("prompt"), std::string());
  EXPECT_EQ(entry.get_string("response"), std::string());
}

RUN_TEST(TurnOutlineRc1_TurnStartOrderGuard) {
  // turn 号不前进就不追加（重试轮 / 乱序事件不破坏严格递增）。
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1000, TurnStart(1), 3);
  projections.Apply("turn/start", 1001, TurnStart(1), 9);
  EXPECT_EQ(projections.TurnOutline().array().size(), static_cast<std::size_t>(1));
  EXPECT_EQ(projections.TurnOutline().array()[0].get_int64("seq", 0),
            static_cast<std::int64_t>(3));
  projections.Apply("turn/start", 1002, TurnStart(2), 20);
  EXPECT_EQ(projections.TurnOutline().array().size(), static_cast<std::size_t>(2));
}

RUN_TEST(TurnOutlineRc1_HumanPromptOnlyFillsNewestTurnOnce) {
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1000, TurnStart(1), 1);
  projections.Apply("user/message", 1001, UserMessage("user", "first question"), 2);
  const Json view = projections.TurnOutline();
  EXPECT_EQ(view.array()[0].get_string("prompt"), std::string("first question"));
  // 同一轮的后续人类消息（steering）不覆盖首条预览。
  projections.Apply("user/message", 1002, UserMessage("user", "second message"), 3);
  EXPECT_EQ(projections.TurnOutline().array()[0].get_string("prompt"),
            std::string("first question"));
  // 非人类输入（goal / reminder 等）不填。
  dsh::SessionProjections fresh;
  fresh.Apply("turn/start", 1, TurnStart(1), 1);
  fresh.Apply("user/message", 2, UserMessage("goal", "auto continuation"), 2);
  EXPECT_EQ(fresh.TurnOutline().array()[0].get_string("prompt"), std::string());
}

RUN_TEST(TurnOutlineRc1_ResponseCommitsAtTurnEnd) {
  // assistant/message 进 draft（wire 不变），turn/end 才提交为 response。
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1, TurnStart(1), 1);
  projections.Apply("user/message", 2, UserMessage("user", "q"), 2);
  const Json before = projections.TurnOutline();
  const std::int64_t version_before = projections.TurnOutlineVersion();
  projections.Apply("assistant/message", 3, AssistantMessage("draft answer"), 3);
  // draft-only：wire 视图与版本号都不动（上游靠 state 引用相同让 change feed 静默）。
  EXPECT_EQ(projections.TurnOutlineVersion(), version_before);
  EXPECT_EQ(projections.TurnOutline().array()[0].get_string("response"), std::string());
  projections.Apply("turn/end", 4, TurnEnd(), 4);
  EXPECT_EQ(projections.TurnOutline().array()[0].get_string("response"),
            std::string("draft answer"));
  EXPECT_TRUE(projections.TurnOutlineVersion() > version_before);
  (void)before;
}

RUN_TEST(TurnOutlineRc1_NewestAssistantWins) {
  // 同一轮多条带文本 assistant 消息：最新的那条成为 response。
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1, TurnStart(1), 1);
  projections.Apply("assistant/message", 2, AssistantMessage("first"), 2);
  projections.Apply("assistant/message", 3, AssistantMessage("second"), 3);
  projections.Apply("turn/end", 4, TurnEnd(), 4);
  EXPECT_EQ(projections.TurnOutline().array()[0].get_string("response"),
            std::string("second"));
}

RUN_TEST(TurnOutlineRc1_PromptPreviewIsBounded) {
  // 50 字符预算：超限截到 49 + '…'，且空白折叠。
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1, TurnStart(1), 1);
  const std::string long_text = std::string(80, 'a');
  projections.Apply("user/message", 2, UserMessage("user", long_text.c_str()), 2);
  const std::string prompt = projections.TurnOutline().array()[0].get_string("prompt");
  // 预算按**码点**计（49 个字符 + '…'），'…' 本身是 3 字节，所以字节数不是 50。
  std::size_t code_points = 0;
  for (unsigned char c : prompt) {
    if ((c & 0xC0) != 0x80) ++code_points;
  }
  EXPECT_EQ(code_points, static_cast<std::size_t>(50));
  EXPECT_TRUE(prompt != long_text);
  EXPECT_TRUE(prompt.back() != 'a');
  // 换行/多空格折叠成单空格。
  dsh::SessionProjections folded;
  folded.Apply("turn/start", 1, TurnStart(1), 1);
  folded.Apply("user/message", 2, UserMessage("user", "a   b\n\nc"), 2);
  EXPECT_EQ(folded.TurnOutline().array()[0].get_string("prompt"), std::string("a b c"));
}

RUN_TEST(TurnOutlineRc1_ResetClearsOutline) {
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1, TurnStart(1), 1);
  EXPECT_EQ(projections.TurnOutline().array().size(), static_cast<std::size_t>(1));
  projections.Reset();
  EXPECT_EQ(projections.TurnOutline().array().size(), static_cast<std::size_t>(0));
  EXPECT_EQ(projections.TurnOutlineVersion(), static_cast<std::int64_t>(0));
}

RUN_TEST(TurnOutlineRc1_NotInSummaryValues) {
  // turnOutline 是 summary:false 的单元：不进 Values()（= session/list 的摘要键集）。
  dsh::SessionProjections projections;
  projections.Apply("turn/start", 1, TurnStart(1), 1);
  const Json values = projections.Values();
  EXPECT_TRUE(values.find("turnOutline") == nullptr);
  EXPECT_TRUE(projections.TurnOutline().is_array());
}