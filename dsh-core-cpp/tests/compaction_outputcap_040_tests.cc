// SPDX-License-Identifier: Apache-2.0
// tests/compaction_outputcap_040_tests.cc -- 0.4.0-alpha.1 输出上限拟合验收。
//
// 被测：dsh::llm_headers::FitOutputCap / dsh::llm_headers::FittedRequestCap / dsh::llm_headers::EstimateRequestInputTokens
//       （src/llm/include/dsh/llm/openai.h，公开 inline 函数）。
// 对照原版 @deepseek-ai/dsh-llm 的 output-cap.ts：
//   room   = contextWindow - inputTokens
//   margin = min(MARGIN_TOKENS(32768), room / MARGIN_ROOM_SHARE(4))
//   fitted = min(maxTokens, floor(room - margin))
//   result = max(min(MIN_REQUEST_TOKENS(1024), maxTokens), fitted)

#include <cstdint>
#include <sstream>
#include <string>
#include <type_traits>

#include "dsh/core/json.h"
#include "dsh/llm/openai.h"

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

/// 一条最简单的 user 消息（指定正文长度）。
dsh::LlmRequest RequestWithContent(std::size_t chars) {
  dsh::LlmRequest req;
  dsh::LlmMessage m;
  m.role = "user";
  m.content = std::string(chars, 'x');
  req.messages.push_back(std::move(m));
  return req;
}

}  // namespace

// ---------------------------------------------------------------- 常量与下限

RUN_TEST(OutputCap040_ConstantsMatchUpstream) {
  EXPECT_EQ(dsh::llm_headers::kOutputCapMarginTokens, static_cast<std::int64_t>(32768));
  EXPECT_EQ(dsh::llm_headers::kOutputCapMarginRoomShare, static_cast<std::int64_t>(4));
  EXPECT_EQ(dsh::llm_headers::kOutputCapMinRequestTokens, static_cast<std::int64_t>(1024));
}

RUN_TEST(OutputCap040_PassthroughWhenConfigOrWindowMissing) {
  // 配置值 <= 0 或窗口 <= 0 -> 原样返回（「不发送」语义）。
  EXPECT_EQ(dsh::llm_headers::FitOutputCap(0, 1000000, 100), static_cast<std::int64_t>(0));
  EXPECT_EQ(dsh::llm_headers::FitOutputCap(-1, 1000000, 100), static_cast<std::int64_t>(-1));
  EXPECT_EQ(dsh::llm_headers::FitOutputCap(4096, 0, 100), static_cast<std::int64_t>(4096));
}

// ---------------------------------------------------------------- 公式分支

RUN_TEST(OutputCap040_FittedUsesMinOfConfigAndRoom) {
  // room = 100000 - 20000 = 80000；margin = min(32768, 80000/4=20000) = 20000；
  // fitted = min(65536, 80000-20000=60000) = 60000；result = max(min(1024,65536)=1024, 60000) = 60000
  EXPECT_EQ(dsh::llm_headers::FittedRequestCap(65536, 100000, 20000), static_cast<std::int64_t>(60000));
  EXPECT_EQ(dsh::llm_headers::FitOutputCap(65536, 100000, 20000), static_cast<std::int64_t>(60000));
}

RUN_TEST(OutputCap040_ConfigCapWinsWhenSmallerThanRoom) {
  // 配置上限 4096 比 room 小 -> fitted = 4096。
  EXPECT_EQ(dsh::llm_headers::FittedRequestCap(4096, 1000000, 10000), static_cast<std::int64_t>(4096));
}

RUN_TEST(OutputCap040_MarginIsQuarterOfRoomWhenSmall) {
  // room = 40000（< 32768*4），margin = 40000/4 = 10000。
  // fitted = min(65536, 40000-10000=30000) = 30000。
  EXPECT_EQ(dsh::llm_headers::FittedRequestCap(65536, 50000, 10000), static_cast<std::int64_t>(30000));
}

RUN_TEST(OutputCap040_MarginCappedAt32768) {
  // room 很大（200000），room/4 = 50000 > 32768 -> margin 取 32768。
  // fitted = min(65536, 200000-32768=167232) = 65536（配置值反而更小）。
  EXPECT_EQ(dsh::llm_headers::FittedRequestCap(65536, 200000, 0), static_cast<std::int64_t>(65536));
}

// ---------------------------------------------------------------- 1024 下限

RUN_TEST(OutputCap040_FloorIs1024WhenRoomShrinks) {
  // room = 800（很小）；margin = 800/4 = 200；fitted = min(65536, 800-200=600) = 600；
  // result = max(min(1024,65536)=1024, 600) = **1024**（下限生效）。
  EXPECT_EQ(dsh::llm_headers::FittedRequestCap(65536, 10800, 10000), static_cast<std::int64_t>(1024));
}

RUN_TEST(OutputCap040_FloorYieldsToSmallerConfigCap) {
  // 配置上限本身就是 512（< 1024）-> 下限取 min(1024, 512) = 512。
  EXPECT_EQ(dsh::llm_headers::FittedRequestCap(512, 10800, 10000), static_cast<std::int64_t>(512));
}

RUN_TEST(OutputCap040_FloorWhenRoomGoesNegative) {
  // 输入把窗口吃满（room 为负）时仍返回下限，不会返回负数。
  const std::int64_t cap = dsh::llm_headers::FittedRequestCap(65536, 1000, 5000);
  EXPECT_EQ(cap, static_cast<std::int64_t>(1024));
}

// ---------------------------------------------------------------- 输入估算

RUN_TEST(OutputCap040_EstimateInputTokensForText) {
  // 一条 user 消息 content=1000 字符 -> ceil(1000/4)=250 + BLOCK_OVERHEAD(4) + ROLE(4) = 258。
  const dsh::LlmRequest req = RequestWithContent(1000);
  EXPECT_EQ(dsh::llm_headers::EstimateRequestInputTokens(req, nullptr), static_cast<std::int64_t>(258));
}

RUN_TEST(OutputCap040_EstimateInputTokensSystemTrimmed) {
  // system 正文 trim 后计入；纯空白 -> 0 token（不留 ROLE_OVERHEAD）。
  dsh::LlmRequest blank;
  dsh::LlmMessage sys;
  sys.role = "system";
  sys.content = "   \n  ";
  blank.messages.push_back(std::move(sys));
  EXPECT_EQ(dsh::llm_headers::EstimateRequestInputTokens(blank, nullptr), static_cast<std::int64_t>(0));

  dsh::LlmRequest real;
  dsh::LlmMessage sys2;
  sys2.role = "system";
  sys2.content = "  hello  ";  // trim 后 5 字符 -> ceil(5/4)=2 + ROLE(4) = 6
  real.messages.push_back(std::move(sys2));
  EXPECT_EQ(dsh::llm_headers::EstimateRequestInputTokens(real, nullptr), static_cast<std::int64_t>(6));
}

RUN_TEST(OutputCap040_EstimateInputTokensWithTools) {
  dsh::LlmRequest req = RequestWithContent(0);
  dsh::JsonArray tools;
  dsh::JsonObject tool;
  tool.emplace_back("name", dsh::Json(std::string("t")));
  tools.push_back(dsh::Json(std::move(tool)));
  const dsh::Json tools_json(std::move(tools));
  const std::int64_t base = dsh::llm_headers::EstimateRequestInputTokens(req, nullptr);
  const std::int64_t with_tools = dsh::llm_headers::EstimateRequestInputTokens(req, &tools_json);
  EXPECT_TRUE(with_tools > base);  // tools 一定加价
}

// ---------------------------------------------------------------- 端到端拟合

RUN_TEST(OutputCap040_FitDrivenByEstimatedInput) {
  // 用估算出的输入去拟合，验证两者口径一致（不会出现「估算 258 -> 拟合用别的数」）。
  const dsh::LlmRequest req = RequestWithContent(400000);  // 约 100000 token 级
  const std::int64_t input = dsh::llm_headers::EstimateRequestInputTokens(req, nullptr);
  EXPECT_TRUE(input > 0);
  const std::int64_t cap = dsh::llm_headers::FitOutputCap(65536, 200000, input);
  // 输入 ~100008，room ~99992，margin ~24998，fitted ~74994 -> 取 min(65536, 74994)=65536
  EXPECT_EQ(cap, static_cast<std::int64_t>(65536));
}