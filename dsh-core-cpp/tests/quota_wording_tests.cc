// SPDX-License-Identifier: Apache-2.0
// tests/quota_wording_tests.cc -- quota/balance wording (upstream error.ts:158-166).
//
// Tested unit: dsh::IsQuotaExceededWording in src/llm/include/dsh/llm/openai.h.
// Inline pure function, no network, so it is a standalone executable (same
// minimal harness as provider_headers_tests; tests/CMakeLists.txt untouched).

#include <cstdio>
#include <string>
#include <string_view>

#include "dsh/llm/openai.h"

namespace {

int g_assertions = 0;
int g_failures = 0;
int g_cases_run = 0;
int g_cases_failed = 0;

void Expect(bool ok, const char* what, const char* text) {
  ++g_assertions;
  if (ok) return;
  ++g_failures;
  std::printf("  FAILED: %s  text=[%s]\n", what, text);
}

}  // namespace

#define QUOTA_YES(text)                                                     \
  do {                                                                     \
    const char* dsh_text_ = (text);                                        \
    ::Expect(dsh::IsQuotaExceededWording(dsh_text_),                       \
             "should be QUOTA: " #text, dsh_text_);                      \
  } while (0)

#define QUOTA_NO(text)                                                      \
  do {                                                                     \
    const char* dsh_text_ = (text);                                        \
    const bool dsh_hit_ = dsh::IsQuotaExceededWording(dsh_text_);          \
    ::Expect(!dsh_hit_, "should NOT be QUOTA: " #text, dsh_text_);        \
  } while (0)

/// 字符串相等（e2e 段落用来比对 ErrorCodeName）。
#define EXPECT_EQ(actual, expected)                                         \
  do {                                                                     \
    const std::string dsh_actual_ = (actual);                              \
    const std::string dsh_expected_ = (expected);                          \
    ::Expect(dsh_actual_ == dsh_expected_, #actual " == " #expected,       \
             (dsh_actual_ + " != " + dsh_expected_).c_str());               \
  } while (0)
namespace {

void RequiredWordings() {
  // rule 1: insufficient (quota|balance|credits?)
  QUOTA_YES("insufficient quota");
  QUOTA_YES("You have insufficient credits on your account");
  QUOTA_YES("insufficient balance");
  QUOTA_YES("Insufficient_quota remaining");
  QUOTA_YES("insufficient-quota");
  // rule 2: (quota|usage limit) (exceeded|exhausted|reached)
  QUOTA_YES("quota exceeded");
  QUOTA_YES("quota reached");
  QUOTA_YES("quota_exhausted");
  QUOTA_YES("usage limit reached");
  QUOTA_YES("usage_limit_exhausted");
  QUOTA_YES("USAGE-LIMIT-REACHED");
  // rule 3: exceed(ed|s)? ((your|the) )?current? ?quota
  QUOTA_YES("You exceeded your current quota, please check your plan and billing details");
  QUOTA_YES("exceeded your current quota");
  QUOTA_YES("exceeds the current quota");
  QUOTA_YES("exceed quota");
  QUOTA_YES("exceeded_current_quota");
  // rule 4: (balance|credits?) (exhausted|depleted)
  QUOTA_YES("balance depleted");
  QUOTA_YES("credits depleted");
  QUOTA_YES("credit_exhausted");
  // rule 5: out of (credits?|budget)
  QUOTA_YES("out of budget");
  QUOTA_YES("out_of_credits");
  QUOTA_YES("you are out of credit");
  // case-insensitive
  QUOTA_YES("INSufficient QUOTA");
  QUOTA_YES("Out Of Budget");
  // inside a long JSON body
  QUOTA_YES("error: insufficient_quota");
}

void NotQuotaWordings() {
  // bare usage limit: upstream requires exceeded/exhausted/reached after it.
  QUOTA_NO("usage limit");
  QUOTA_NO("Usage Limit for this key is 100 requests/min");
  QUOTA_NO("usage limits apply to this account");
  QUOTA_NO("usage-limited key");
  QUOTA_NO("quota threshold");
  QUOTA_NO("quota info");
  QUOTA_NO("your quota is set to 1000");
  QUOTA_NO("invalid api key");
  QUOTA_NO("context length exceeded");
  QUOTA_NO("rate limit exceeded");
  QUOTA_NO("too many requests");
  QUOTA_NO("model not found");
  QUOTA_NO("budget");
  QUOTA_NO("about credits");
  QUOTA_NO("quotation exceeded");
  QUOTA_NO("");
  QUOTA_NO("---");
}

void EdgeBoundaries() {
  // underscore is a word char: x_usage is one token, so no boundary before usage
  QUOTA_NO("x_usage limit reached");
  QUOTA_YES("x usage limit reached");
}

}  // namespace

#define RUN_TEST(fn)                                                     \
  do {                                                                   \
    ++::g_cases_run;                                                     \
    std::printf("[ RUN      ] %s\n", #fn);                               \
    const int before = ::g_failures;                                     \
    fn();                                                                \
    if (::g_failures == before) {                                        \
      std::printf("[       OK ] %s\n", #fn);                             \
    } else {                                                             \
      ++::g_cases_failed;                                                \
      std::printf("[  FAILED  ] %s\n", #fn);                            \
    }                                                                    \
  } while (0)


namespace {

/// 真实 HTTP 分类器（openai.cc 的 HttpErrorStatus）经测试薄壳调用。
std::string HttpCode(int status, const char* body) {
  const dsh::Status st = dsh::ClassifyHttpErrorForTest(status, body);
  return dsh::ErrorCodeName(st.code());
}

/// 真实流内分类器（openai.cc 的 ErrorFromJson）经测试薄壳调用。
std::string StreamCode(const std::string& type, const std::string& code,
                       const std::string& message) {
  dsh::Json err(dsh::JsonObject{});
  err["type"] = dsh::Json(type);
  err["code"] = dsh::Json(code);
  err["message"] = dsh::Json(message);
  return dsh::ErrorCodeName(dsh::ClassifyStreamErrorForTest(err).code());
}

void HttpClassifierEndToEnd() {
  // 402 永远是 QUOTA（状态码优先，不依赖措辞）。
  EXPECT_EQ(HttpCode(402, ""), std::string("QUOTA"));
  // 401/403 优先于措辞：正文含 insufficient quota 也判 AUTH。
  EXPECT_EQ(HttpCode(401, "insufficient quota"), std::string("AUTH"));
  EXPECT_EQ(HttpCode(403, "quota exceeded"), std::string("AUTH"));
  // 原版措辞命中（非 402 状态）。
  EXPECT_EQ(HttpCode(400, "You exceeded your current quota"), std::string("QUOTA"));
  EXPECT_EQ(HttpCode(400, "insufficient_quota"), std::string("QUOTA"));
  EXPECT_EQ(HttpCode(400, "usage_limit_reached"), std::string("QUOTA"));
  // 修前的 bug：裸 usage limit 曾被判 QUOTA；现在 400 下必须是 INVALID_REQUEST。
  EXPECT_EQ(HttpCode(400, "usage limit for this key is 100/min"),
            std::string("INVALID_REQUEST"));
  EXPECT_EQ(HttpCode(400, "quota threshold"), std::string("INVALID_REQUEST"));
  // 429 仍优先于措辞。
  EXPECT_EQ(HttpCode(429, "usage limit"), std::string("RATE_LIMIT"));
  // 上下文超限不被误判成配额：原版 :33 把它排在 400 之前。
  EXPECT_EQ(HttpCode(400, "context length exceeded"),
            std::string("CONTEXT_WINDOW_EXCEEDED"));
}

void StreamClassifierEndToEnd() {
  // 流内 in-band error（200 + error 事件的误报路径）。
  EXPECT_EQ(StreamCode("insufficient_quota", "insufficient_quota",
                       "Your account does not have enough balance"),
            std::string("QUOTA"));
  // 裸 usage limit 不得被判 QUOTA。
  EXPECT_EQ(StreamCode("invalid_request_error", "usage_limit_info",
                       "usage limit is 100 requests per minute"),
            std::string("INVALID_REQUEST"));
  // 裸 quota 也不行（无 status 的流内错误按 SERVER）。
  EXPECT_EQ(StreamCode("server_error", "quota_info", "your quota is 1000"),
            std::string("SERVER"));
  // 上下文超限优先。
  EXPECT_EQ(StreamCode("invalid_request_error", "",
                       "maximum context length is 8192 tokens"),
            std::string("CONTEXT_WINDOW_EXCEEDED"));
}
}  // namespace

int main() {
  RUN_TEST(RequiredWordings);
  RUN_TEST(NotQuotaWordings);
  RUN_TEST(EdgeBoundaries);
  RUN_TEST(HttpClassifierEndToEnd);
  RUN_TEST(StreamClassifierEndToEnd);
  std::printf("[==========] assertions: %d, failed: %d\n", g_assertions, g_failures);
  std::printf("PASS %d / FAIL %d\n", g_cases_run - g_cases_failed, g_cases_failed);
  return g_failures == 0 ? 0 : 1;
}