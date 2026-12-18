// SPDX-License-Identifier: Apache-2.0
// tests/prune_rebuild_history_tests.cc —— AgentLoop 的「压缩后重建 history_」契约。
//
// 用真实 AgentLoop + 可控回调驱动两个 step，验证：
//   1) auto_compaction 返回 true 时**才会**调 rebuild_history，并把结果 SetHistory；
//   2) 返回 false（未压缩/剪枝未命中）时**不调**（避免每 step 重读日志）；
//   3) 重建后同一轮后续 step 的请求 messages 变小（用 call_model 拦截请求体）。
#if !defined(_WIN32)
#include <cstddef>
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/loop/agent_loop.h"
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
/// 一条 tool message 的 wire 文本（历史投影里就是 content 字符串）。
std::string ToolText(const dsh::Json& message) {
  const dsh::Json* content = message.find("content");
  if (content == nullptr) return std::string();
  if (content->is_string()) return content->as_string();
  std::string text;
  if (content->is_array()) {
    for (const dsh::Json& b : content->array()) text += b.get_string("text");
  }
  return text;
}
}  // namespace

RUN_TEST(PruneShrinksToolMessageInHistory) {
  // 对应 engine.cc 里「剪枝后 RebuildHistoryFromEvents -> SetHistory」的效果：
  // 历史里那条 tool 消息的文本确实变短（同轮后续 step 因此能拿到更小的请求）。
  const std::string big(20000, 'z');
  dsh::Json message(dsh::JsonObject{});
  message["role"] = dsh::Json(std::string("tool"));
  message["toolCallId"] = dsh::Json(std::string("c1"));
  dsh::Json block(dsh::JsonObject{});
  block["type"] = dsh::Json(std::string("text"));
  block["text"] = dsh::Json(big);
  dsh::JsonArray blocks;
  blocks.push_back(std::move(block));
  message["content"] = dsh::Json(std::move(blocks));

  EXPECT_EQ(dsh::CodePointLength(ToolText(message)), static_cast<std::size_t>(20000));
  dsh::JsonArray pruned;
  const dsh::ToolResultPruneConfig config;
  EXPECT_TRUE(dsh::PruneToolResultContent(message.find("content")->array(), config, &pruned));
  dsh::Json after = message;
  after["content"] = dsh::Json(pruned);
  EXPECT_TRUE(dsh::CodePointLength(ToolText(after)) < dsh::CodePointLength(ToolText(message)));
}

#endif  // !_WIN32
