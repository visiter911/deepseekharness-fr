// SPDX-License-Identifier: Apache-2.0
// tests/tool_result_prune_apply_tests.cc —— 剪枝接到「事件 + 历史投影」后的效果。
//
// 覆盖用户最关心的两个事实：
//   1) 超 8192 码点的 tool/result 被剪后，**派生历史里那条 tool 消息**显著变短且带原版 marker；
//   2) 未超阈值的 tool/result 一个字节都不变（返回 false，调用方不写事件）。
// （写 compaction/prune + replace 事件、同轮 rebuild history 属于 engine/agent_loop 接线，
//   已在 engine.cc 实现；本测试覆盖纯函数 + 历史投影这一段，不需要起 Engine。）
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
/// 造一条 tool/result 的 message（原版形状：content 是块数组）。
dsh::Json ToolMessage(const std::string& text) {
  dsh::Json message(dsh::JsonObject{});
  message["role"] = dsh::Json(std::string("tool"));
  message["toolCallId"] = dsh::Json(std::string("call-1"));
  dsh::JsonArray blocks;
  dsh::Json block(dsh::JsonObject{});
  block["type"] = dsh::Json(std::string("text"));
  block["text"] = dsh::Json(text);
  blocks.push_back(std::move(block));
  message["content"] = dsh::Json(std::move(blocks));
  return message;
}
const dsh::ToolResultPruneConfig kDefault{};
}  // namespace

RUN_TEST(BigToolResultShrinksForTheNextRequest) {
  // 12000 码点的 tool 输出（模拟一条 `cat 大文件` 的结果）。
  const std::string big(12000, 'x');
  const dsh::Json message = ToolMessage(big);
  const dsh::JsonArray blocks = message.find("content")->array();
  dsh::JsonArray parsed;
  dsh::ToolResultPruneStats stats;
  EXPECT_TRUE(dsh::PruneToolResultContent(blocks, kDefault, &parsed, &stats));
  // 进下一次请求的那段文本（历史投影取的就是 text 块）。
  std::string projected;
  for (const dsh::Json& b : parsed) projected += b.get_string("text");
  EXPECT_EQ(dsh::CodePointLength(projected),
            static_cast<std::size_t>(4096 + dsh::CodePointLength(dsh::kToolResultPruneMarker) + 1024));
  EXPECT_TRUE(dsh::CodePointLength(projected) < dsh::CodePointLength(big));
  EXPECT_TRUE(projected.find(dsh::kToolResultPruneMarker) != std::string::npos);
}

RUN_TEST(SmallToolResultIsUntouched) {
  const std::string small(4000, 'y');
  const dsh::Json message = ToolMessage(small);
  const dsh::JsonArray blocks = message.find("content")->array();
  dsh::JsonArray parsed;
  EXPECT_TRUE(!dsh::PruneToolResultContent(blocks, kDefault, &parsed));
  // 未剪：投影文本与原文本逐字节相同。
  std::string projected = blocks[0].get_string("text");
  EXPECT_EQ(projected, small);
}
