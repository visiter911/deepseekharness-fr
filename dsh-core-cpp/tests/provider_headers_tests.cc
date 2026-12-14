// SPDX-License-Identifier: Apache-2.0
// tests/provider_headers_tests.cc —— 自定义请求头（models.providers[*].headers）纯函数单测。
//
// 被测代码是 src/llm/include/dsh/llm/openai.h 里的 llm_headers 命名空间：
// 解析（多行 "Name: Value" -> (name,value) 列表）与拼装（追加到请求头块）
// 都是 inline 纯函数，不碰网络与文件，所以可以独立成可执行文件直接断言。
//
// 为什么单独成一个可执行文件而不并进 foundation_tests：tests/CMakeLists.txt
// 不在本任务的允许修改清单里，改不了构建目标；这里自带一份最小断言框架，
// 用 cl.exe 直接编译执行（见下），得到可复现的 PASS/FAIL 数字。
//
// 编译（MSVC，x64）：
//   cl /nologo /std:c++20 /EHsc /W4 /utf-8 /I<root>\include
//      /I<root>\src\llm\include tests\provider_headers_tests.cc
//      /Fe:<build>\provider_headers_tests.exe

#include <cstdio>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/llm/openai.h"

namespace {

int g_assertions = 0;
int g_failures = 0;
int g_cases_run = 0;
int g_cases_failed = 0;

void Expect(bool ok, const char* what, const std::string& expected,
            const std::string& actual) {
  ++g_assertions;
  if (ok) return;
  ++g_failures;
  std::printf("  FAILED cond: %s\n    expected: %s\n    actual:   %s\n",
              what, expected.c_str(), actual.c_str());
}

}  // namespace

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::Expect(dsh_ok_, #expr, "true", dsh_ok_ ? "true" : "false");            \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::Expect(dsh_actual_ == dsh_expected_, #actual " == " #expected,         \
             ToText(dsh_expected_), ToText(dsh_actual_));                     \
  } while (0)

namespace {

std::string ToText(const std::string& v) { return v; }
std::string ToText(std::string_view v) { return std::string(v); }
std::string ToText(std::size_t v) { return std::to_string(v); }
std::string ToText(bool v) { return v ? "true" : "false"; }

using Pair = std::pair<std::string, std::string>;
using dsh::llm_headers::AppendExtraHeaders;
using dsh::llm_headers::CommonReservedHeaderNames;
using dsh::llm_headers::IsValidHeaderName;
using dsh::llm_headers::ParseHeaderLines;
using dsh::llm_headers::SameHeaderName;
using dsh::llm_headers::SanitizeHeaderToken;

/// 统计请求头块里某个头名出现了几行（大小写不敏感）。
std::size_t CountHeaderLines(std::string_view head, std::string_view name) {
  std::size_t count = 0;
  std::size_t pos = 0;
  while (pos < head.size()) {
    std::size_t eol = head.find("\r\n", pos);
    if (eol == std::string_view::npos) break;
    const std::string_view line = head.substr(pos, eol - pos);
    const std::size_t colon = line.find(':');
    if (colon != std::string_view::npos &&
        SameHeaderName(line.substr(0, colon), name)) {
      ++count;
    }
    pos = eol + 2;
  }
  return count;
}

// ---------------- 解析：ParseHeaderLines ----------------

void ParseOneCustomHeader() {
  const auto list = ParseHeaderLines("x-opencode-session: abc");
  EXPECT_EQ(list.size(), std::size_t{1});
  EXPECT_EQ(list[0].first, std::string("x-opencode-session"));
  EXPECT_EQ(list[0].second, std::string("abc"));
}

void ParseMultiLineWithMixedEndings() {
  // LF / CRLF / CR 混合，且带前后空行与缩进。
  const auto list = ParseHeaderLines(
      "\n  a: 1  \r\n# 注释行\r\nb: 2\r\r\n   # 也是注释\n");
  EXPECT_EQ(list.size(), std::size_t{2});
  EXPECT_EQ(list[0].first, std::string("a"));
  EXPECT_EQ(list[0].second, std::string("1"));
  EXPECT_EQ(list[1].first, std::string("b"));
  EXPECT_EQ(list[1].second, std::string("2"));
}

void ParseSkipsEmptyCommentAndColonlessLines() {
  const auto list = ParseHeaderLines(
      "\n\n# comment\n   # indented comment\nno-colon-line\nreal: value\n");
  EXPECT_EQ(list.size(), std::size_t{1});
  EXPECT_EQ(list[0].first, std::string("real"));
  EXPECT_EQ(list[0].second, std::string("value"));
}

void ParseEmptyInputYieldsEmptyList() {
  EXPECT_EQ(ParseHeaderLines("").size(), std::size_t{0});
  EXPECT_EQ(ParseHeaderLines("\r\n\n#only-comments\n").size(), std::size_t{0});
}

void ParseSplitsAtFirstColonOnly() {
  // 值里允许再出现冒号（典型场景是 URL、时间戳、base64）。
  const auto list = ParseHeaderLines("x-url: https://host:8443/path");
  EXPECT_EQ(list.size(), std::size_t{1});
  EXPECT_EQ(list[0].first, std::string("x-url"));
  EXPECT_EQ(list[0].second, std::string("https://host:8443/path"));
}

void ParseDropsEmptyName() {
  const auto list = ParseHeaderLines(": no-name\n   : spaces\nok: v");
  EXPECT_EQ(list.size(), std::size_t{1});
  EXPECT_EQ(list[0].first, std::string("ok"));
}

void ParseDropsNameWithSpace() {
  const auto list = ParseHeaderLines("bad name: v\nx y: v\nok: v");
  EXPECT_EQ(list.size(), std::size_t{1});
  EXPECT_EQ(list[0].first, std::string("ok"));
}

void ParseSplitsInjectedValueIntoSecondLine() {
  // 值里带换行时，"多行文本"语义决定它会被切成两条独立记录 —— 解析阶段
  // 不可能既按行切分、又把换行当普通字符。真正的注入防线在**拼装**阶段：
  // 对单条 (name,value) 再做一次过滤（见 AppendFiltersInjectedValue）。
  const auto list = ParseHeaderLines("x-a: ok\nInjected: 1");
  EXPECT_EQ(list.size(), std::size_t{2});
}

void ParseValuePaddingTrimmed() {
  const auto list = ParseHeaderLines("  x-a:   v with spaces   ");
  EXPECT_EQ(list.size(), std::size_t{1});
  EXPECT_EQ(list[0].first, std::string("x-a"));
  EXPECT_EQ(list[0].second, std::string("v with spaces"));
}

// ---------------- 过滤：SanitizeHeaderToken / IsValidHeaderName ----------------

void SanitizeCutsAtNewline() {
  EXPECT_EQ(SanitizeHeaderToken("abc\r\nInjected: 1"), std::string("abc"));
  EXPECT_EQ(SanitizeHeaderToken("abc\ndef"), std::string("abc"));
  EXPECT_EQ(SanitizeHeaderToken("abc\0def"), std::string("abc"));
  EXPECT_EQ(SanitizeHeaderToken("plain"), std::string("plain"));
}

void HeaderNameValidation() {
  EXPECT_TRUE(IsValidHeaderName("x-opencode-session"));
  EXPECT_TRUE(IsValidHeaderName("X_Trace.Id"));
  EXPECT_TRUE(!IsValidHeaderName(""));
  EXPECT_TRUE(!IsValidHeaderName("has space"));
  EXPECT_TRUE(!IsValidHeaderName("has:colon"));
  EXPECT_TRUE(!IsValidHeaderName("bad\tname"));
  EXPECT_TRUE(!IsValidHeaderName("bad\rname"));
}

void SameNameIgnoresCase() {
  EXPECT_TRUE(SameHeaderName("Host", "host"));
  EXPECT_TRUE(SameHeaderName("CONTENT-TYPE", "content-type"));
  EXPECT_TRUE(!SameHeaderName("Host", "Hosts"));
  EXPECT_TRUE(!SameHeaderName("Accept", "Accept-Encoding"));
}

// ---------------- 拼装：AppendExtraHeaders ----------------

/// 内核请求头块（与 openai.cc 的 BuildRequestHead 同形状，行尾 CRLF，未收尾）。
std::string KernelHeadLike() {
  std::string head;
  head += "POST /v1/chat/completions HTTP/1.1\r\n";
  head += "Host: api.example.com\r\n";
  head += "Content-Type: application/json\r\n";
  head += "Accept: text/event-stream\r\n";
  head += "Authorization: Bearer sk-test\r\n";
  head += "Content-Length: 42\r\n";
  head += "User-Agent: dsh-core-cpp/0.1\r\n";
  return head;
}

void AppendCustomHeaderReachesHead() {
  std::string head = KernelHeadLike();
  const auto list = ParseHeaderLines("x-opencode-session: test-123");
  const std::size_t added = AppendExtraHeaders(&head, list, CommonReservedHeaderNames());
  EXPECT_EQ(added, std::size_t{1});
  EXPECT_TRUE(head.find("x-opencode-session: test-123\r\n") != std::string::npos);
  // 追加必须还在头块内（收尾的空行由调用方加，这里 head 尚未收尾）。
  EXPECT_TRUE(head.find("\r\n\r\n") == std::string::npos);
  EXPECT_EQ(CountHeaderLines(head, "x-opencode-session"), std::size_t{1});
}

void AppendSkipsReservedSameNameIgnoringCase() {
  std::string head = KernelHeadLike();
  const auto list = ParseHeaderLines(
      "Host: evil.example\nhOsT: evil2\nauthorization: Bearer evil\n"
      "Content-Length: 1\nconnection: keep-alive\nuser-agent: evil\n"
      "accept: */*\ncontent-type: text/plain\nx-keep: yes");
  const std::size_t added = AppendExtraHeaders(&head, list, CommonReservedHeaderNames());
  EXPECT_EQ(added, std::size_t{1});  // 只有 x-keep 进了头块
  EXPECT_EQ(CountHeaderLines(head, "Host"), std::size_t{1});
  EXPECT_EQ(CountHeaderLines(head, "Authorization"), std::size_t{1});
  EXPECT_EQ(CountHeaderLines(head, "Content-Length"), std::size_t{1});
  EXPECT_TRUE(head.find("evil") == std::string::npos);
  EXPECT_TRUE(head.find("x-keep: yes\r\n") != std::string::npos);
}

void AppendFiltersInjectedValue() {
  // 手工构造的脏条目：值里带 CRLF + 一行伪造头。必须在拼装阶段被截断。
  std::string head = KernelHeadLike();
  std::vector<Pair> dirty = {{"x-a", "ok\r\nInjected: 1"}};
  const std::size_t added = AppendExtraHeaders(&head, dirty, CommonReservedHeaderNames());
  EXPECT_EQ(added, std::size_t{1});
  EXPECT_TRUE(head.find("Injected: 1") == std::string::npos);
  EXPECT_TRUE(head.find("x-a: ok\r\n") != std::string::npos);
  EXPECT_EQ(CountHeaderLines(head, "x-a"), std::size_t{1});
}

void AppendFiltersNewlineInName() {
  std::string head = KernelHeadLike();
  std::vector<Pair> dirty = {{"x-a\r\nInjected", "1"}};
  const std::size_t added = AppendExtraHeaders(&head, dirty, CommonReservedHeaderNames());
  // 名字被截断成 "x-a"（合法），后续 "Injected" 不会单独成行。
  EXPECT_EQ(added, std::size_t{1});
  EXPECT_TRUE(head.find("Injected") == std::string::npos);
}

void AppendDropsInvalidNames() {
  std::string head = KernelHeadLike();
  std::vector<Pair> dirty = {{"", "v"}, {"bad name", "v"}, {"has:colon", "v"}};
  const std::size_t added = AppendExtraHeaders(&head, dirty, CommonReservedHeaderNames());
  EXPECT_EQ(added, std::size_t{0});
  EXPECT_TRUE(head.find("bad name") == std::string::npos);
}

void AppendNoExtrasKeepsHeadIntact() {
  std::string head = KernelHeadLike();
  const std::vector<Pair> empty;
  const std::size_t added = AppendExtraHeaders(&head, empty, CommonReservedHeaderNames());
  EXPECT_EQ(added, std::size_t{0});
  EXPECT_EQ(head, KernelHeadLike());
}

void ReservedListCoversKernelHeaders() {
  const auto& reserved = CommonReservedHeaderNames();
  EXPECT_EQ(reserved.size(), std::size_t{7});
  for (const char* name : {"Host", "Content-Type", "Content-Length", "Connection",
                           "User-Agent", "Authorization", "Accept"}) {
    bool found = false;
    for (const std::string_view candidate : reserved) {
      if (SameHeaderName(candidate, name)) found = true;
    }
    EXPECT_TRUE(found);
  }
}

}  // namespace

#define RUN_TEST(fn)                                                         \
  do {                                                                       \
    ++::g_cases_run;                                                         \
    std::printf("[ RUN      ] %s\n", #fn);                                    \
    const int before = ::g_failures;                                         \
    fn();                                                                    \
    if (::g_failures == before) {                                            \
      std::printf("[       OK ] %s\n", #fn);                                 \
    } else {                                                                 \
      ++::g_cases_failed;                                                    \
      std::printf("[  FAILED  ] %s\n", #fn);                                 \
    }                                                                        \
  } while (0)

int main() {
  RUN_TEST(ParseOneCustomHeader);
  RUN_TEST(ParseMultiLineWithMixedEndings);
  RUN_TEST(ParseSkipsEmptyCommentAndColonlessLines);
  RUN_TEST(ParseEmptyInputYieldsEmptyList);
  RUN_TEST(ParseSplitsAtFirstColonOnly);
  RUN_TEST(ParseDropsEmptyName);
  RUN_TEST(ParseDropsNameWithSpace);
  RUN_TEST(ParseSplitsInjectedValueIntoSecondLine);
  RUN_TEST(ParseValuePaddingTrimmed);
  RUN_TEST(SanitizeCutsAtNewline);
  RUN_TEST(HeaderNameValidation);
  RUN_TEST(SameNameIgnoresCase);
  RUN_TEST(AppendCustomHeaderReachesHead);
  RUN_TEST(AppendSkipsReservedSameNameIgnoringCase);
  RUN_TEST(AppendFiltersInjectedValue);
  RUN_TEST(AppendFiltersNewlineInName);
  RUN_TEST(AppendDropsInvalidNames);
  RUN_TEST(AppendNoExtrasKeepsHeadIntact);
  RUN_TEST(ReservedListCoversKernelHeaders);
  std::printf("[==========] assertions: %d, failed: %d\n", g_assertions, g_failures);
  std::printf("PASS %d / FAIL %d\n", g_cases_run - g_cases_failed, g_cases_failed);
  return g_failures == 0 ? 0 : 1;
}
