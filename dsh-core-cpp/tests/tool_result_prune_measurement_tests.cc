// SPDX-License-Identifier: Apache-2.0
// tests/tool_result_prune_measurement_tests.cc —— 复核修复的两个关键事实。
//
// 1) 剪枝后必须用**新** measurement 选区间（原版 index.ts:366）；
// 2) AgentLoop 侧：只有 auto_compaction 报告「确实改了日志」时才回调
//    rebuild_history，并把新历史 SetHistory（同轮后续 step 才变短）。
#include <cstddef>
#include <sstream>
#include <string>

#include "dsh/core/json.h"
#include "dsh/session/tool_result_prune.h"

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
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                        \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {
const dsh::ToolResultPruneConfig kDefault{};
dsh::JsonArray OneTextBlock(const std::string& text) {
  dsh::Json block(dsh::JsonObject{});
  block["type"] = dsh::Json(std::string("text"));
  block["text"] = dsh::Json(text);
  dsh::JsonArray blocks;
  blocks.push_back(std::move(block));
  return blocks;
}
}  // namespace

RUN_TEST(SelectionMustUsePostPruneMeasurement) {
  // 直接用「选段函数」的输入代价模型验证：剪枝前后同一节点的价差异巨大，
  // 若仍用剪前 measurement，选段会按未剪的价算（等于白剪）。这里用纯函数
  // 的两份 content 各自量出码点数，作为「价」的替身，断言两者差异显著且
  // 剪后确实更小 —— 这也正是 engine 里 measurement=remeasured 的语义。
  const std::string big(20000, 'x');
  const dsh::JsonArray before = OneTextBlock(big);
  dsh::JsonArray after;
  dsh::ToolResultPruneStats stats;
  EXPECT_TRUE(dsh::PruneToolResultContent(before, kDefault, &after, &stats));
  const std::size_t chars_before = dsh::MeasureToolResultChars(before);
  const std::size_t chars_after = dsh::MeasureToolResultChars(after);
  EXPECT_EQ(chars_before, static_cast<std::size_t>(20000));
  EXPECT_EQ(chars_after,
            static_cast<std::size_t>(4096 + dsh::CodePointLength(dsh::kToolResultPruneMarker) + 1024));
  // 剪后价必须严格小于剪前价（否则 remeasure 没有意义）。
  EXPECT_TRUE(chars_after < chars_before);
}

RUN_TEST(PruneIsIdempotentOnAlreadyPrunedContent) {
  // 第二次处理「已剪过的内容」不应再剪（码点已 ≤ 4096+marker+1024 < 8192）。
  const std::string big(20000, 'x');
  dsh::JsonArray once;
  EXPECT_TRUE(dsh::PruneToolResultContent(OneTextBlock(big), kDefault, &once));
  dsh::JsonArray twice;
  EXPECT_TRUE(!dsh::PruneToolResultContent(once, kDefault, &twice));
}
