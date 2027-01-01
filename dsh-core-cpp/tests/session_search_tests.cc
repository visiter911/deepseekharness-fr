// SPDX-License-Identifier: Apache-2.0
// tests/session_search_tests.cc -- 0.4.0-rc.1 P1：会话全文搜索纯函数层验收。
//
// 被测：dsh::CompileSessionSearchQuery / ExtractSessionSearchTexts / BuildSessionSearchTexts /
//       MatchSessionSearchField / BuildSessionSearchExcerpt / MatchSessionSearchSession /
//       SessionSearchRankLess（src/session/session_search_index.{h,cc}）。
// 对照上游 dsh-v0.4.0-rc.1：
//   packages/session-search/session-search/src/types.ts:10-16（字段枚举）
//   packages/session-search/session-search-sqlite/src/extract.ts:72-105（事件 → 字段文本）
//   packages/session-search/session-search-sqlite/src/match.ts:280-326（片段 + UTF-16 高亮）
//   packages/session-search/session-search-sqlite/src/text.ts:156-158（cleanText）

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <initializer_list>
#include <map>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/session/search_cache_writeback.h"
#include "dsh/session/session_search_index.h"
#include "dsh/session/store.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {  // 本 TU 私有（放进 dsh_test 会被链接器跨 TU 合并）
template <typename T>
std::string Str(const T& v) { return std::to_string(v); }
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

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

Json Obj(std::initializer_list<std::pair<const char*, Json>> items) {
  JsonObject out;
  for (const auto& item : items) out.emplace_back(item.first, item.second);
  return Json(std::move(out));
}

Json TextBlock(const std::string& text) {
  JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(text));
  return Json(std::move(block));
}

Json ReasoningBlock(const std::string& text) {
  JsonObject block;
  block.emplace_back("type", Json(std::string("reasoning")));
  block.emplace_back("text", Json(text));
  return Json(std::move(block));
}

Json ToolCallBlock(const std::string& id, const std::string& name, const std::string& args) {
  JsonObject block;
  block.emplace_back("type", Json(std::string("tool-call")));
  block.emplace_back("id", Json(id));
  block.emplace_back("name", Json(name));
  block.emplace_back("arguments", Json(args));
  return Json(std::move(block));
}

Json Event(const char* type, Json data, std::int64_t seq, std::int64_t time) {
  JsonObject event;
  event.emplace_back("type", Json(std::string(type)));
  event.emplace_back("data", std::move(data));
  event.emplace_back("seq", Json(seq));
  event.emplace_back("time", Json(time));
  return Json(std::move(event));
}

Json UserMessageData(const std::string& source_kind, const std::string& text) {
  JsonArray content;
  content.push_back(TextBlock(text));
  return Obj({{ "role", Json(std::string("user")) },
              { "content", Json(std::move(content)) },
              { "source", Obj({{ "kind", Json(source_kind) }}) }});
}

Json AssistantMessageData(const JsonArray& content) {
  Json message = Obj({{ "role", Json(std::string("assistant")) },
                       { "content", Json(content) }});
  return Obj({{ "turn", Json(static_cast<std::int64_t>(1)) },
              { "step", Json(static_cast<std::int64_t>(1)) },
              { "message", std::move(message) }});
}

Json ToolCallData(const std::string& call_id, const std::string& name, const std::string& args) {
  return Obj({{ "callId", Json(call_id) },
              { "name", Json(name) },
              { "arguments", Json(args) }});
}

Json ToolResultData(const std::string& text, const std::string& error_code) {
  JsonArray content;
  content.push_back(TextBlock(text));
  Json message = Obj({{ "role", Json(std::string("tool")) },
                       { "content", Json(std::move(content)) }});
  JsonObject data;
  data.emplace_back("message", std::move(message));
  if (!error_code.empty()) {
    data.emplace_back("error", Obj({{ "name", Json(std::string("ToolError")) },
                                     { "code", Json(error_code) }}));
  }
  return Json(std::move(data));
}

/// 测试用：把 UTF-16 半开区间 [start, end) 从 UTF-8 文本里切出来（合法 UTF-8 输入）。
std::string Utf16Slice(const std::string& text, std::size_t start, std::size_t end) {
  std::size_t units = 0;
  std::string out;
  std::size_t i = 0;
  while (i < text.size()) {
    const unsigned char c = static_cast<unsigned char>(text[i]);
    std::size_t len = 1;
    if ((c & 0x80) == 0) len = 1;
    else if ((c & 0xE0) == 0xC0) len = 2;
    else if ((c & 0xF0) == 0xE0) len = 3;
    else if ((c & 0xF8) == 0xF0) len = 4;
    if (i + len > text.size()) len = 1;
    const std::size_t here = len == 4 ? 2 : 1;
    if (units >= start && units + here <= end) out.append(text, i, len);
    units += here;
    i += len;
  }
  return out;
}

std::size_t CountCodePoints(const std::string& text) {
  std::size_t count = 0;
  for (std::size_t i = 0; i < text.size();) {
    const unsigned char c = static_cast<unsigned char>(text[i]);
    std::size_t len = 1;
    if ((c & 0x80) == 0) len = 1;
    else if ((c & 0xE0) == 0xC0) len = 2;
    else if ((c & 0xF0) == 0xE0) len = 3;
    else if ((c & 0xF8) == 0xF0) len = 4;
    i += len;
    ++count;
  }
  return count;
}

}  // namespace

// ---------------------------------------------------------------- 查询编译

RUN_TEST(SessionSearch_CompileQuerySplitsTermsQuotesAndDedupes) {
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("  Foo  foo \"bar baz\"  qux ");
  EXPECT_EQ(query.terms.size(), static_cast<std::size_t>(3));
  EXPECT_EQ(query.terms[0], std::string("foo"));
  EXPECT_EQ(query.terms[1], std::string("bar baz"));
  EXPECT_EQ(query.terms[2], std::string("qux"));
  EXPECT_TRUE(!query.Empty());
}

RUN_TEST(SessionSearch_CompileQueryEmptyIsEmpty) {
  EXPECT_TRUE(dsh::CompileSessionSearchQuery("").Empty());
  EXPECT_TRUE(dsh::CompileSessionSearchQuery("   \t\n ").Empty());
  EXPECT_TRUE(dsh::CompileSessionSearchQuery("\"\"").Empty());
}

// ---------------------------------------------------------------- 事件 → 字段文本

RUN_TEST(SessionSearch_ExtractTitleAndUserPrompt) {
  const std::vector<dsh::SessionSearchText> title = dsh::ExtractSessionSearchTexts(
      "session/title", Obj({{ "title", Json(std::string("  My   Title\n ")) }}), 4, 40);
  EXPECT_EQ(title.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(title[0].field, std::string("title"));
  EXPECT_EQ(title[0].text, std::string("My Title"));
  EXPECT_EQ(title[0].seq, static_cast<std::int64_t>(4));
  EXPECT_EQ(title[0].time, static_cast<std::int64_t>(40));

  const std::vector<dsh::SessionSearchText> prompt = dsh::ExtractSessionSearchTexts(
      "user/message", UserMessageData("user", "  Hello\t  World \n"), 5, 50);
  EXPECT_EQ(prompt.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(prompt[0].field, std::string("prompt"));
  EXPECT_EQ(prompt[0].text, std::string("Hello World"));
}

RUN_TEST(SessionSearch_ExtractUserPromptSkipsInjectedSources) {
  // harness 注入的 reminder / 上下文不是用户说的话，不进 prompt（extract.ts:78）。
  EXPECT_TRUE(dsh::ExtractSessionSearchTexts(
                  "user/message", UserMessageData("reminder", "needle"), 6, 60)
                  .empty());
  EXPECT_TRUE(dsh::ExtractSessionSearchTexts(
                  "user/message", UserMessageData("schedule", "needle"), 6, 60)
                  .empty());
}

RUN_TEST(SessionSearch_ExtractAssistantResponseAndThinking) {
  JsonArray content;
  content.push_back(ReasoningBlock("  think   about it "));
  content.push_back(TextBlock("  final\n answer "));
  content.push_back(ToolCallBlock("c1", "pwsh", "{\"cmd\":\"ls\"}"));
  const std::vector<dsh::SessionSearchText> texts = dsh::ExtractSessionSearchTexts(
      "assistant/message", AssistantMessageData(content), 7, 70);
  EXPECT_EQ(texts.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(texts[0].field, std::string("response"));
  EXPECT_EQ(texts[0].text, std::string("final answer"));
  EXPECT_EQ(texts[1].field, std::string("thinking"));
  EXPECT_EQ(texts[1].text, std::string("think about it"));
}

RUN_TEST(SessionSearch_ExtractToolCallAndToolResult) {
  const std::vector<dsh::SessionSearchText> call = dsh::ExtractSessionSearchTexts(
      "tool/call", ToolCallData("c1", "  pwsh ", "  ls -la  "), 8, 80);
  EXPECT_EQ(call.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(call[0].field, std::string("tool-call"));
  EXPECT_EQ(call[0].text, std::string("pwsh ls -la"));

  const std::vector<dsh::SessionSearchText> result = dsh::ExtractSessionSearchTexts(
      "tool/result", ToolResultData("  file.txt  ", "E_TOOL"), 9, 90);
  EXPECT_EQ(result.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(result[0].field, std::string("tool-result"));
  EXPECT_TRUE(result[0].text.find("file.txt") != std::string::npos);
  EXPECT_TRUE(result[0].text.find("E_TOOL") != std::string::npos);
}

RUN_TEST(SessionSearch_ExtractIgnoresOtherEventTypes) {
  EXPECT_TRUE(dsh::ExtractSessionSearchTexts("turn/start", Obj({{ "turn", Json(static_cast<std::int64_t>(1)) }}), 1, 10).empty());
  EXPECT_TRUE(dsh::ExtractSessionSearchTexts("tool/result", ToolResultData("", ""), 2, 20).empty());
}

RUN_TEST(SessionSearch_BuildTextsDedupesToolCallAgainstEvent) {
  JsonArray content;
  content.push_back(TextBlock("running tool"));
  content.push_back(ToolCallBlock("c1", "pwsh", "echo hi"));
  content.push_back(ToolCallBlock("c2", "pwsh", "echo bye"));
  std::vector<Json> events;
  events.push_back(Event("assistant/message", AssistantMessageData(content), 1, 10));
  // c1 有对应的 tool/call 事件（只收事件那条，避免命中数翻倍）；c2 没有（中断前），从块里补。
  events.push_back(Event("tool/call", ToolCallData("c1", "pwsh", "echo hi"), 2, 20));
  const std::vector<dsh::SessionSearchText> texts = dsh::BuildSessionSearchTexts(events);
  int tool_calls = 0;
  std::string joined;
  for (const dsh::SessionSearchText& text : texts) {
    if (text.field == "tool-call") {
      ++tool_calls;
      joined += text.text;
      joined += "|";
    }
  }
  EXPECT_EQ(tool_calls, 2);
  EXPECT_TRUE(joined.find("echo hi") != std::string::npos);
  EXPECT_TRUE(joined.find("echo bye") != std::string::npos);
  EXPECT_EQ(joined.find("echo hi"), joined.rfind("echo hi"));
}

// ---------------------------------------------------------------- 匹配

RUN_TEST(SessionSearch_MatchIsAsciiCaseInsensitiveAndAndsTerms) {
  const dsh::SessionSearchQuery single = dsh::CompileSessionSearchQuery("HELLO");
  std::size_t hits = 0;
  std::size_t first = 99;
  EXPECT_TRUE(dsh::MatchSessionSearchField("say Hello World", single, &hits, &first));
  EXPECT_EQ(hits, static_cast<std::size_t>(1));
  EXPECT_EQ(first, static_cast<std::size_t>(4));

  const dsh::SessionSearchQuery both = dsh::CompileSessionSearchQuery("hello world");
  EXPECT_TRUE(dsh::MatchSessionSearchField("say Hello World", both, &hits, &first));
  EXPECT_EQ(hits, static_cast<std::size_t>(2));
  EXPECT_EQ(first, static_cast<std::size_t>(4));

  const dsh::SessionSearchQuery missing = dsh::CompileSessionSearchQuery("hello missing");
  EXPECT_TRUE(!dsh::MatchSessionSearchField("say Hello World", missing, &hits, &first));
  EXPECT_TRUE(!dsh::MatchSessionSearchField("say Hello World", dsh::SessionSearchQuery(), &hits, &first));
}

RUN_TEST(SessionSearch_MatchCountsNonOverlappingOccurrences) {
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("aa");
  std::size_t hits = 0;
  std::size_t first = 0;
  EXPECT_TRUE(dsh::MatchSessionSearchField("aaaaa", query, &hits, &first));
  EXPECT_EQ(hits, static_cast<std::size_t>(2));
  EXPECT_EQ(first, static_cast<std::size_t>(0));
}

// ---------------------------------------------------------------- 片段 + 高亮

RUN_TEST(SessionSearch_ExcerptKeepsWholeShortText) {
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("hello");
  const dsh::SessionSearchExcerpt excerpt =
      dsh::BuildSessionSearchExcerpt("short hello", query, 6);
  EXPECT_EQ(excerpt.snippet, std::string("short hello"));
  EXPECT_EQ(excerpt.highlights.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(excerpt.highlights[0].first, static_cast<std::size_t>(6));
  EXPECT_EQ(excerpt.highlights[0].second, static_cast<std::size_t>(11));
}

RUN_TEST(SessionSearch_ExcerptLongTextCentersOnMatchWithEllipses) {
  // 100 个字符里第 80 个位置放 needle：片段约 60 个代码点，前后各一个省略号。
  std::string text(79, 'x');
  text += "needle";
  text += std::string(100 - text.size(), 'y');
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("needle");
  std::size_t hits = 0;
  std::size_t first = 0;
  EXPECT_TRUE(dsh::MatchSessionSearchField(text, query, &hits, &first));
  const dsh::SessionSearchExcerpt excerpt = dsh::BuildSessionSearchExcerpt(text, query, first);
  EXPECT_TRUE(CountCodePoints(excerpt.snippet) <= static_cast<std::size_t>(60));
  EXPECT_TRUE(excerpt.snippet.rfind("\xE2\x80\xA6", 0) == 0);
  EXPECT_EQ(excerpt.highlights.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(Utf16Slice(excerpt.snippet, excerpt.highlights[0].first, excerpt.highlights[0].second),
            std::string("needle"));
  // 命中靠近结尾：首窗 [64,100) 已触底（endPoint === total），原版 buildExcerpt 会改为
  // startPoint = total - maxChars = 40，再收缩到 41（省略号计入 60 的预算）→ 片段 = '…' + 59 个码点，
  // 高亮 = 1（省略号）+ (79 - 41) = 39，且结尾没有省略号。
  EXPECT_EQ(excerpt.highlights[0].first, static_cast<std::size_t>(39));
  EXPECT_EQ(excerpt.highlights[0].second, static_cast<std::size_t>(45));
  EXPECT_TRUE(excerpt.snippet.size() > 3 &&
              excerpt.snippet.compare(excerpt.snippet.size() - 3, 3, "\xE2\x80\xA6") != 0);
}

RUN_TEST(SessionSearch_ExcerptHighlightsAreUtf16ForCjkAndEmoji) {
  // 两个 emoji（各 2 个 UTF-16 码元、4 字节）+ 空格 + hello + 空格 + 世界。
  const std::string text = "\xF0\x9F\x98\x80\xF0\x9F\x98\x80 hello \xE4\xB8\x96\xE7\x95\x8C";
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("hello");
  std::size_t hits = 0;
  std::size_t first = 0;
  EXPECT_TRUE(dsh::MatchSessionSearchField(text, query, &hits, &first));
  const dsh::SessionSearchExcerpt excerpt = dsh::BuildSessionSearchExcerpt(text, query, first);
  EXPECT_EQ(excerpt.snippet, text);
  EXPECT_EQ(excerpt.highlights.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(excerpt.highlights[0].first, static_cast<std::size_t>(5));
  EXPECT_EQ(excerpt.highlights[0].second, static_cast<std::size_t>(10));
  EXPECT_EQ(Utf16Slice(excerpt.snippet, 5, 10), std::string("hello"));

  const dsh::SessionSearchQuery cjk = dsh::CompileSessionSearchQuery("世界");
  EXPECT_TRUE(dsh::MatchSessionSearchField(text, cjk, &hits, &first));
  const dsh::SessionSearchExcerpt cjk_excerpt = dsh::BuildSessionSearchExcerpt(text, cjk, first);
  EXPECT_EQ(cjk_excerpt.highlights.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(cjk_excerpt.highlights[0].first, static_cast<std::size_t>(11));
  EXPECT_EQ(cjk_excerpt.highlights[0].second, static_cast<std::size_t>(13));
}

RUN_TEST(SessionSearch_ExcerptMergesOverlappingAndTouchingHighlights) {
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("ab bc");
  const dsh::SessionSearchExcerpt excerpt =
      dsh::BuildSessionSearchExcerpt("abc", query, 0);
  EXPECT_EQ(excerpt.highlights.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(excerpt.highlights[0].first, static_cast<std::size_t>(0));
  EXPECT_EQ(excerpt.highlights[0].second, static_cast<std::size_t>(3));

  const dsh::SessionSearchQuery aa = dsh::CompileSessionSearchQuery("aa");
  const dsh::SessionSearchExcerpt touching =
      dsh::BuildSessionSearchExcerpt("aaaa", aa, 0);
  EXPECT_EQ(touching.highlights.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(touching.highlights[0].second, static_cast<std::size_t>(4));
}

RUN_TEST(SessionSearch_ExcerptHighlightsAllTermsAscending) {
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("foo bar");
  const dsh::SessionSearchExcerpt excerpt =
      dsh::BuildSessionSearchExcerpt("foo xx bar foo", query, 0);
  EXPECT_EQ(excerpt.highlights.size(), static_cast<std::size_t>(3));
  for (std::size_t i = 1; i < excerpt.highlights.size(); ++i) {
    EXPECT_TRUE(excerpt.highlights[i - 1].second <= excerpt.highlights[i].first);
  }
  EXPECT_EQ(Utf16Slice(excerpt.snippet, excerpt.highlights[0].first, excerpt.highlights[0].second),
            std::string("foo"));
  EXPECT_EQ(Utf16Slice(excerpt.snippet, excerpt.highlights[1].first, excerpt.highlights[1].second),
            std::string("bar"));
}

RUN_TEST(SessionSearch_ExcerptLongCjkSnippetStaysWithinBoundAndKeepsMatch) {
  // 200 个汉字里第 100 个字开始是「检索词」：片段不超过 60 个代码点，高亮落在片段内。
  std::string text;
  for (int i = 0; i < 100; ++i) text += "\xE5\xAD\x97";  // 字
  text += "\xE6\xA3\x80\xE7\xB4\xA2\xE8\xAF\x8D";        // 检索词
  for (int i = 0; i < 97; ++i) text += "\xE5\xAD\x97";
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("检索词");
  std::size_t hits = 0;
  std::size_t first = 0;
  EXPECT_TRUE(dsh::MatchSessionSearchField(text, query, &hits, &first));
  const dsh::SessionSearchExcerpt excerpt = dsh::BuildSessionSearchExcerpt(text, query, first);
  EXPECT_TRUE(CountCodePoints(excerpt.snippet) <= static_cast<std::size_t>(60));
  EXPECT_TRUE(excerpt.highlights.size() >= static_cast<std::size_t>(1));
  EXPECT_EQ(Utf16Slice(excerpt.snippet, excerpt.highlights[0].first, excerpt.highlights[0].second),
            std::string("检索词"));
  EXPECT_TRUE(excerpt.highlights.back().second <= static_cast<std::size_t>(60));
}

// ---------------------------------------------------------------- 会话匹配 + 排序

RUN_TEST(SessionSearch_SessionMatchPrefersFieldPriority) {
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery("needle");
  auto make = [](const char* field, const std::string& text) {
    dsh::SessionSearchText out;
    out.field = field;
    out.text = text;
    return out;
  };
  dsh::SessionSearchSessionMatch match;
  // title > prompt > response > thinking > tool-call > tool-result
  {
    const std::vector<dsh::SessionSearchText> texts = {
        make("tool-result", "needle"), make("title", "needle"), make("prompt", "needle")};
    EXPECT_TRUE(dsh::MatchSessionSearchSession(texts, query, &match));
    EXPECT_EQ(match.field, std::string("title"));
  }
  {
    const std::vector<dsh::SessionSearchText> texts = {
        make("response", "needle"), make("prompt", "needle")};
    EXPECT_TRUE(dsh::MatchSessionSearchSession(texts, query, &match));
    EXPECT_EQ(match.field, std::string("prompt"));
  }
  {
    const std::vector<dsh::SessionSearchText> texts = {
        make("thinking", "needle"), make("response", "needle")};
    EXPECT_TRUE(dsh::MatchSessionSearchSession(texts, query, &match));
    EXPECT_EQ(match.field, std::string("response"));
  }
  {
    const std::vector<dsh::SessionSearchText> texts = {
        make("tool-call", "needle"), make("thinking", "needle")};
    EXPECT_TRUE(dsh::MatchSessionSearchSession(texts, query, &match));
    EXPECT_EQ(match.field, std::string("thinking"));
  }
  {
    const std::vector<dsh::SessionSearchText> texts = {
        make("tool-result", "needle"), make("tool-call", "needle")};
    EXPECT_TRUE(dsh::MatchSessionSearchSession(texts, query, &match));
    EXPECT_EQ(match.field, std::string("tool-call"));
  }
  {
    const std::vector<dsh::SessionSearchText> texts = {make("tool-result", "needle")};
    EXPECT_TRUE(dsh::MatchSessionSearchSession(texts, query, &match));
    EXPECT_EQ(match.field, std::string("tool-result"));
  }
  EXPECT_EQ(dsh::SessionSearchFieldPriority("title") < dsh::SessionSearchFieldPriority("prompt"), true);
  EXPECT_EQ(dsh::SessionSearchFieldPriority("tool-result") < dsh::SessionSearchFieldPriority("unknown"), true);
}

RUN_TEST(SessionSearch_SessionMatchSumsHitsAcrossFieldsAndUsesBestSnippet) {
  dsh::SessionSearchText prompt;
  prompt.field = "prompt";
  prompt.text = "needle and needle";
  dsh::SessionSearchText response;
  response.field = "response";
  response.text = "a needle here";
  const std::vector<dsh::SessionSearchText> texts = {response, prompt};
  dsh::SessionSearchSessionMatch match;
  EXPECT_TRUE(dsh::MatchSessionSearchSession(
      texts, dsh::CompileSessionSearchQuery("needle"), &match));
  EXPECT_EQ(match.field, std::string("prompt"));
  EXPECT_EQ(match.hits, static_cast<std::size_t>(3));
  EXPECT_EQ(match.highlights.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(match.snippet, std::string("needle and needle"));

  EXPECT_TRUE(!dsh::MatchSessionSearchSession(
      texts, dsh::CompileSessionSearchQuery("needle missing"), &match));
  EXPECT_TRUE(!dsh::MatchSessionSearchSession(texts, dsh::SessionSearchQuery(), &match));
}

RUN_TEST(SessionSearch_RankOrdersByFieldThenHitsThenUpdatedAt) {
  auto key = [](const char* id, const char* field, std::size_t hits, std::int64_t updated) {
    dsh::SessionSearchRankKey out;
    out.session_id = id;
    out.field = field;
    out.hits = hits;
    out.updated_at = updated;
    return out;
  };
  std::vector<dsh::SessionSearchRankKey> keys = {
      key("s-title-lowhits", "title", 1, 10),
      key("s-prompt-highhits", "prompt", 9, 99),
      key("s-prompt-1hit-new", "prompt", 1, 500),
      key("s-prompt-1hit-old", "prompt", 1, 100),
      key("s-prompt-3hits", "prompt", 3, 1),
      key("s-toolcall", "tool-call", 5, 1000),
      key("s-thinking", "thinking", 2, 1000),
      key("s-toolresult", "tool-result", 50, 1000),
  };
  dsh::SortSessionSearchRankKeys(&keys);
  EXPECT_EQ(keys[0].session_id, std::string("s-title-lowhits"));
  EXPECT_EQ(keys[1].session_id, std::string("s-prompt-highhits"));
  EXPECT_EQ(keys[2].session_id, std::string("s-prompt-3hits"));
  EXPECT_EQ(keys[3].session_id, std::string("s-prompt-1hit-new"));
  EXPECT_EQ(keys[4].session_id, std::string("s-prompt-1hit-old"));
  EXPECT_EQ(keys[5].session_id, std::string("s-thinking"));
  EXPECT_EQ(keys[6].session_id, std::string("s-toolcall"));
  EXPECT_EQ(keys[7].session_id, std::string("s-toolresult"));

  // 完全相同的键按 sessionId 升序，保证翻页/测试确定。
  std::vector<dsh::SessionSearchRankKey> tied = {
      key("b", "prompt", 1, 5), key("a", "prompt", 1, 5)};
  dsh::SortSessionSearchRankKeys(&tied);
  EXPECT_EQ(tied[0].session_id, std::string("a"));
}

// ---------------------------------------------------------------- 会话级过滤 + limit

RUN_TEST(SessionSearch_FilterArchivedTriState) {
  dsh::SessionSearchFilter filter;  // 缺省 exclude、require_cwd=true
  EXPECT_TRUE(dsh::SessionSearchArchivedChoiceValid("exclude"));
  EXPECT_TRUE(dsh::SessionSearchArchivedChoiceValid("include"));
  EXPECT_TRUE(dsh::SessionSearchArchivedChoiceValid("only"));
  EXPECT_TRUE(!dsh::SessionSearchArchivedChoiceValid("all"));
  EXPECT_TRUE(!dsh::SessionSearchArchivedChoiceValid(""));

  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", false, "", "/work", filter));
  EXPECT_TRUE(!dsh::SessionSearchSessionAllowed("s1", true, "", "/work", filter));
  filter.archived = "include";
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", true, "", "/work", filter));
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", false, "", "/work", filter));
  filter.archived = "only";
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", true, "", "/work", filter));
  EXPECT_TRUE(!dsh::SessionSearchSessionAllowed("s1", false, "", "/work", filter));
}

RUN_TEST(SessionSearch_FilterOriginCwdAndSeen) {
  dsh::SessionSearchFilter filter;
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", false, "", "/work", filter));
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", false, "rewind", "/work", filter));
  EXPECT_TRUE(!dsh::SessionSearchSessionAllowed("s1", false, "subagent", "/work", filter));
  EXPECT_TRUE(!dsh::SessionSearchSessionAllowed("s1", false, "side", "/work", filter));
  // requireCwd：没有记录 cwd 的会话不参与。
  EXPECT_TRUE(!dsh::SessionSearchSessionAllowed("s1", false, "", "", filter));
  filter.require_cwd = false;
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s1", false, "", "", filter));
  // seen：翻页排除上一页已返回的会话。
  filter.require_cwd = true;
  filter.seen = {"s1", "s2"};
  EXPECT_TRUE(!dsh::SessionSearchSessionAllowed("s1", false, "", "/work", filter));
  EXPECT_TRUE(dsh::SessionSearchSessionAllowed("s3", false, "", "/work", filter));
}

RUN_TEST(SessionSearch_LimitDefaultsExpandedAndClamp) {
  EXPECT_EQ(dsh::SessionSearchResolveLimit(false, nullptr), static_cast<std::size_t>(20));
  EXPECT_EQ(dsh::SessionSearchResolveLimit(true, nullptr), static_cast<std::size_t>(100));
  const Json five(static_cast<std::int64_t>(5));
  EXPECT_EQ(dsh::SessionSearchResolveLimit(false, &five), static_cast<std::size_t>(5));
  const Json big(static_cast<std::int64_t>(1000));
  EXPECT_EQ(dsh::SessionSearchResolveLimit(true, &big), static_cast<std::size_t>(100));
  const Json zero(static_cast<std::int64_t>(0));
  EXPECT_EQ(dsh::SessionSearchResolveLimit(false, &zero), static_cast<std::size_t>(20));
  const Json negative(static_cast<std::int64_t>(-3));
  EXPECT_EQ(dsh::SessionSearchResolveLimit(false, &negative), static_cast<std::size_t>(20));
}
// ---- L7：SessionStore 的增量读（ReadFrom）与指纹失效 ----

namespace fs = std::filesystem;

/// 造一个独立临时会话目录（用例之间互不干扰，跑完删除）。
struct TempDir {
  fs::path dir;
  TempDir() {
    dir = fs::temp_directory_path() /
          ("dsh-readfrom-" + std::to_string(static_cast<long long>(::rand())));
    fs::create_directories(dir);
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(dir, ec);
  }
  std::string utf8() const {
    const std::u8string s = dir.u8string();
    return std::string(reinterpret_cast<const char*>(s.data()), s.size());
  }
};

Json Ev(int seq) {
  dsh::JsonObject o;
  o.emplace_back("type", dsh::Json(std::string("turn/start")));
  o.emplace_back("seq", dsh::Json(static_cast<std::int64_t>(seq)));
  o.emplace_back("time", dsh::Json(static_cast<std::int64_t>(seq * 10)));
  dsh::JsonObject data;
  data.emplace_back("turn", dsh::Json(static_cast<std::int64_t>(seq)));
  o.emplace_back("data", dsh::Json(std::move(data)));
  return dsh::Json(std::move(o));
}

/// 用 store.List 拿到唯一的 jsonl 文件名（避免手工推导路径规则）。
std::string OnlySessionId(dsh::SessionStore* store) {
  std::vector<std::string> ids;
  if (!store->List(&ids).ok() || ids.empty()) return std::string();
  return ids.front();
}

RUN_TEST(StoreReadFrom_IncrementalReadsOnlyNewEvents) {
  TempDir tmp;
  dsh::SessionStore store(tmp.utf8());
  const std::string sid = "s1";
  for (int i = 0; i < 3; ++i) EXPECT_TRUE(store.Append(sid, Ev(i)).ok());

  // 首次：没有有效锚点 -> 整份读（restarted=true）。
  std::vector<dsh::Json> out;
  dsh::SessionStore::ReadCursor next;
  bool restarted = false;
  EXPECT_TRUE(store.ReadFrom(sid, dsh::SessionStore::ReadCursor{}, &out, nullptr, &next,
                             &restarted).ok());
  EXPECT_TRUE(restarted);
  EXPECT_EQ(out.size(), static_cast<std::size_t>(3));

  // 再追加 2 条，用上一轮锚点增量读：只应得到新增的 2 条。
  for (int i = 3; i < 5; ++i) EXPECT_TRUE(store.Append(sid, Ev(i)).ok());
  std::vector<dsh::Json> delta;
  dsh::SessionStore::ReadCursor next2;
  bool restarted2 = true;
  EXPECT_TRUE(store.ReadFrom(sid, next, &delta, nullptr, &next2, &restarted2).ok());
  EXPECT_TRUE(!restarted2);
  EXPECT_EQ(delta.size(), static_cast<std::size_t>(2));
  if (!delta.empty()) EXPECT_EQ(delta[0].get_int64("seq", -1), static_cast<std::int64_t>(3));

  // 没有新写入时再读：增量返回空、仍是增量路径。
  std::vector<dsh::Json> none;
  dsh::SessionStore::ReadCursor next3;
  bool restarted3 = true;
  EXPECT_TRUE(store.ReadFrom(sid, next2, &none, nullptr, &next3, &restarted3).ok());
  EXPECT_TRUE(!restarted3);
  EXPECT_EQ(none.size(), static_cast<std::size_t>(0));
}

RUN_TEST(StoreReadFrom_FileRewriteFallsBackToFullRead) {
  // 文件被外部重写（指纹变化）时增量失效、整份重读，绝不返回旧偏移的数据。
  TempDir tmp;
  dsh::SessionStore store(tmp.utf8());
  const std::string sid = "s2";
  for (int i = 0; i < 4; ++i) EXPECT_TRUE(store.Append(sid, Ev(i)).ok());
  std::vector<dsh::Json> out;
  dsh::SessionStore::ReadCursor cur;
  bool restarted = false;
  EXPECT_TRUE(store.ReadFrom(sid, dsh::SessionStore::ReadCursor{}, &out, nullptr, &cur,
                             &restarted).ok());
  EXPECT_EQ(out.size(), static_cast<std::size_t>(4));

  // 外部替换整份日志：内容完全不同的 2 条（seq 100/101）。
  {
    const std::string sid_name = OnlySessionId(&store);
    EXPECT_TRUE(!sid_name.empty());
    const std::string path = store.dir() + "/" + sid_name + ".jsonl";
    std::ofstream file(path, std::ios::binary | std::ios::trunc);
    file << Ev(100).dump() << "\n" << Ev(101).dump() << "\n";
  }
  std::vector<dsh::Json> after;
  dsh::SessionStore::ReadCursor cur2;
  bool restarted2 = false;
  EXPECT_TRUE(store.ReadFrom(sid, cur, &after, nullptr, &cur2, &restarted2).ok());
  EXPECT_TRUE(restarted2);  // 指纹变了 -> 整份重读
  EXPECT_EQ(after.size(), static_cast<std::size_t>(2));
  if (!after.empty()) EXPECT_EQ(after[0].get_int64("seq", -1), static_cast<std::int64_t>(100));
}

// ---- L7：尾部「半行」不得被消费，补齐后才算一条完整事件 ----
//
// 崩溃/断电或写入中途被打断时，日志末尾可能是一条**没有换行的半行**。
// 必须保证：
//   1) 半行不被当作已消费（否则下次续读会从半行中间开始，把它错切两条垃圾）；
//   2) 半行那一轮可以「先看到」它，但不推进 offset；
//   3) 把换行补齐后，续读**只**返回这条新事件，且**不重复**之前的事件。
RUN_TEST(StoreReadFrom_PartialTrailingLineIsNotConsumed) {
  TempDir tmp;
  dsh::SessionStore store(tmp.utf8());
  const std::string sid = "s3";
  for (int i = 0; i < 2; ++i) EXPECT_TRUE(store.Append(sid, Ev(i)).ok());

  // 锚点：读完这 2 条完整行。
  std::vector<dsh::Json> first;
  dsh::SessionStore::ReadCursor cur;
  bool restarted = false;
  EXPECT_TRUE(store.ReadFrom(sid, dsh::SessionStore::ReadCursor{}, &first, nullptr, &cur,
                             &restarted).ok());
  EXPECT_EQ(first.size(), static_cast<std::size_t>(2));
  EXPECT_TRUE(cur.offset > 0);

  // 直接往文件末尾追加**半行**（没有换行）：一个合法 JSON 事件，但缺终止符。
  const std::string name = OnlySessionId(&store);
  EXPECT_TRUE(!name.empty());
  const std::string path = store.dir() + "/" + name + ".jsonl";
  {
    std::ofstream file(path, std::ios::binary | std::ios::app);
    file << Ev(2).dump();  // 注意：没有 "\n"
  }

  // 半行这一轮：offset 必须**停在 2 条完整行之后**（不被半行推进）。
  std::vector<dsh::Json> mid;
  dsh::SessionStore::ReadCursor mid_cur;
  bool mid_restarted = false;
  EXPECT_TRUE(store.ReadFrom(sid, cur, &mid, nullptr, &mid_cur, &mid_restarted).ok());
  EXPECT_TRUE(!mid_restarted);  // 仍是增量（锚点哨兵未变）
  // 关键断言：offset 不因半行而前进 —— 补齐后必须仍从这里续读。
  EXPECT_EQ(mid_cur.offset, cur.offset);
  EXPECT_EQ(mid_cur.signature, cur.signature);

  // 补齐换行：现在它才是一条完整事件。
  {
    std::ofstream file(path, std::ios::binary | std::ios::app);
    file << "\n";
  }
  std::vector<dsh::Json> tail;
  dsh::SessionStore::ReadCursor tail_cur;
  bool tail_restarted = false;
  EXPECT_TRUE(store.ReadFrom(sid, cur, &tail, nullptr, &tail_cur, &tail_restarted).ok());
  EXPECT_TRUE(!tail_restarted);  // 增量，不是整份重读
  // **只**读出这条完整事件，不重复旧的 2 条。
  EXPECT_EQ(tail.size(), static_cast<std::size_t>(1));
  if (!tail.empty()) EXPECT_EQ(tail[0].get_int64("seq", -1), static_cast<std::int64_t>(2));
  // offset 越过这条完整行（前进了一段，且不超过文件大小）。
  EXPECT_TRUE(tail_cur.offset > cur.offset);
}

// ---- 搜索缓存写回判定（SessionSearch 的缓存 100% miss 回归）----
//
// 被钉住的 bug：回写条件曾写成
//     if (capacity > 0 && search_cache_.find(id) != end()) { ... }
// 冷启动时 search_cache_ 是空 map，find 永远返回 end() -> 一次都写不进去，
// 而且顶层没有其它插入点 -> 缓存 100% miss 且永远空着（hit 分支根本走不到）。
//
// 现在判定抽成纯函数 dsh::SearchCacheShouldWriteBack，生产代码（session_ops.cc）
// 调用的是**同一个**函数。下面按真值表逐格覆盖，包括边界。
//
// 为什么要抽成纯函数：dsh_tests 不链接 core engine（Engine::SessionSearch 在 MSVC
// 上编不出来 —— core engine 依赖 quickjs，见 tests/CMakeLists.txt 的链接列表），
// 所以「两次 SessionSearch 后 SearchCacheSize() > 0」这条端到端断言无法在此环境
// 运行。抽纯函数是为了让这段判定**有真实覆盖**，而不是留一个测不到的洞。

RUN_TEST(SearchCacheWriteBack_ColdStartInsertsOnEmptyMap) {
  // ★ 原 bug 的直接回归：容量正常、**没命中过**、表里也没有该条目。
  // 旧实现返回 false（永远写不进去）；正确行为是 true（新建）。
  EXPECT_TRUE(dsh::SearchCacheShouldWriteBack(true, /*had_cache=*/false,
                                             /*still_present=*/false));
  // 表恰好有同名条目（例如别的线程刚插了一条）也同样允许覆盖成自己读到的结果。
  EXPECT_TRUE(dsh::SearchCacheShouldWriteBack(true, false, true));
}

RUN_TEST(SearchCacheWriteBack_CachedEntryStillPresentUpdates) {
  // 命中且条目仍在 -> 正常更新（增量续读后把新文本写回）。
  EXPECT_TRUE(dsh::SearchCacheShouldWriteBack(true, /*had_cache=*/true,
                                             /*still_present=*/true));
}

RUN_TEST(SearchCacheWriteBack_EvictedAfterHitIsNotResurrected) {
  // 命中过、但读盘期间（锁外）被另一线程按容量淘汰 -> **不写回**。
  // 这是上一轮为「复活」加的竞态修复，必须保留：无条件写回会把一条已不在
  // LRU 链里的 entry 塞回去，它既不淘汰也不再失效。
  EXPECT_TRUE(!dsh::SearchCacheShouldWriteBack(true, /*had_cache=*/true,
                                              /*still_present=*/false));
}

RUN_TEST(SearchCacheWriteBack_CapacityZeroDisablesCache) {
  // 容量 0 = 关闭缓存：无论命中与否、条目在不在，一律不写。
  EXPECT_TRUE(!dsh::SearchCacheShouldWriteBack(false, false, false));
  EXPECT_TRUE(!dsh::SearchCacheShouldWriteBack(false, false, true));
  EXPECT_TRUE(!dsh::SearchCacheShouldWriteBack(false, true, false));
  EXPECT_TRUE(!dsh::SearchCacheShouldWriteBack(false, true, true));
}

RUN_TEST(SearchCacheWriteBack_FullTruthTableHasNoHole) {
  // 穷举三元组全部 8 种组合，把真值表钉死。
  // 只有一种情况「命中过但条目没了」是不写，其余（容量>0 时）都写。
  for (int cap = 0; cap <= 1; ++cap) {
    for (int had = 0; had <= 1; ++had) {
      for (int present = 0; present <= 1; ++present) {
        const bool expected = (cap == 1) && ((had == 0) || (present == 1));
        EXPECT_EQ(dsh::SearchCacheShouldWriteBack(cap == 1, had == 1, present == 1), expected);
      }
    }
  }
}

RUN_TEST(SearchCacheWriteBack_SimulatedCacheGrowsFromEmpty) {
  // 用一张**模拟的** map 跑两轮 SessionSearch 的写回决策，确认缓存真能从空长起来。
  //
  // 这不能覆盖 Engine::SessionSearch 的接线（不链 core engine，见文件头说明），
  // 但它覆盖了「第一轮冷插入 -> search_cache_ 非空 -> 第二轮命中」这条**因果链**本身：
  // 旧判定会让第一轮返回 false，于是第二轮 had_cache 仍为 false、表永远空。
  std::map<std::string, int> cache;  // 用 int 代替 SearchCacheEntry，只验证存在性
  const std::size_t capacity = 4;

  // 第一轮：表是空的。
  {
    const std::size_t before = cache.size();
    const bool had_cache = cache.find("s1") != cache.end();
    const bool still_present = cache.find("s1") != cache.end();
    const bool write = dsh::SearchCacheShouldWriteBack(capacity > 0, had_cache, still_present);
    if (write) cache["s1"] = 1;
    EXPECT_TRUE(write);                        // 冷插入必须发生
    EXPECT_EQ(before, static_cast<std::size_t>(0));
    EXPECT_EQ(cache.size(), static_cast<std::size_t>(1));
  }
  // 第二轮：应该**命中**（缓存非空）并正常更新 —— 这正是旧实现拿不到的状态。
  {
    const bool had_cache = cache.find("s1") != cache.end();
    const bool still_present = cache.find("s1") != cache.end();
    EXPECT_TRUE(had_cache);                    // ★ 旧实现这里恒为 false
    const bool write = dsh::SearchCacheShouldWriteBack(capacity > 0, had_cache, still_present);
    EXPECT_TRUE(write);
    if (write) cache["s1"] = 2;
    EXPECT_EQ(cache.size(), static_cast<std::size_t>(1));
  }
  // 容量中途调小到 0：下一轮不再写。
  {
    const bool write = dsh::SearchCacheShouldWriteBack(/*capacity_positive=*/false, true, true);
    EXPECT_TRUE(!write);
  }
}
