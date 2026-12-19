// SPDX-License-Identifier: Apache-2.0
// tests/tool_result_prune_seq_zero_test.cc —— **真实 seq 起点**下的剪枝回归。
//
// 1.9.38 现场的瘸腿：engine 用 `seq - 1` 当 events 下标，而 ReadAll 会摘掉
// 第一行 `session` header，首条真实事件 **seq 从 0 起** —— 于是取到的是上一条
// 事件（通常不是 tool/result），剪枝在真实会话里恒为 no-op。
//
// 本测试走完整路径：构造 seq 0 起的会话日志 -> FoldSurface -> PlanToolResultPrunes
// -> 断言那条 1MiB NUL 的 tool/result 确实被选中并给出替换 content。
#include <cstddef>
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/session/surface_fold.h"
#include "dsh/session/tool_result_prune.h"
#include "dsh/session/tool_result_prune_plan.h"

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
/// 造一条 seq 明确指定的事件信封。
dsh::Json Envelope(const char* type, std::int64_t seq, dsh::Json data) {
  dsh::Json env(dsh::JsonObject{});
  env["type"] = dsh::Json(std::string(type));
  env["seq"] = dsh::Json(seq);
  env["time"] = dsh::Json(seq * 1000);
  env["data"] = std::move(data);
  return env;
}

/// 一条 tool/result 的 data（message.content = 单个 text 块）。
dsh::Json ToolResultData(const std::string& text) {
  dsh::Json block(dsh::JsonObject{});
  block["type"] = dsh::Json(std::string("text"));
  block["text"] = dsh::Json(text);
  dsh::JsonArray blocks;
  blocks.push_back(std::move(block));
  dsh::Json message(dsh::JsonObject{});
  message["role"] = dsh::Json(std::string("tool"));
  message["toolCallId"] = dsh::Json(std::string("call-legacy"));
  message["content"] = dsh::Json(std::move(blocks));
  dsh::Json data(dsh::JsonObject{});
  data["message"] = std::move(message);
  return data;
}
}  // namespace

RUN_TEST(SeqStartsAtZeroAndPruneStillFindsTheToolResult) {
  // 真实会话形状：首条事件 seq = 0（ReadAll 已摘掉 session header）。
  std::vector<dsh::Json> events;
  events.push_back(Envelope("system/message", 0, dsh::Json(dsh::JsonObject{})));
  events.push_back(Envelope("user/message", 1, dsh::Json(dsh::JsonObject{})));
  // 1.9.24 旧输出：有效内容 + NUL 填充 + 旧 marker，总计 1MiB 级。
  std::string legacy(20000, 'o');
  legacy.append(1000000, '\0');
  legacy.append("\n[output truncated at 1 MiB]");
  events.push_back(Envelope("tool/result", 2, ToolResultData(legacy)));

  dsh::SurfaceFoldResult surface;
  dsh::SurfaceFoldOptions options;
  options.allow_missing_surface_op = true;
  options.degrade_invalid_replace = true;
  EXPECT_TRUE(dsh::FoldSurface(events, options, &surface).ok());
  EXPECT_EQ(surface.nodes.size(), static_cast<std::size_t>(3));
  EXPECT_EQ(surface.nodes[2], static_cast<std::int64_t>(2));
  EXPECT_EQ(surface.node_indices[2], static_cast<std::size_t>(2));

  std::vector<dsh::ToolResultPrunePlan> plans;
  const dsh::ToolResultPruneConfig config;
  EXPECT_TRUE(dsh::PlanToolResultPrunes(events, surface, config, &plans).ok());
  // 旧实现 seq-1 -> 取到 events[1]（user/message），这里恒为 0 计划。
  EXPECT_EQ(plans.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(plans[0].seq, static_cast<std::int64_t>(2));
  EXPECT_EQ(plans[0].event_index, static_cast<std::size_t>(2));
  EXPECT_EQ(plans[0].stats.chars_before, static_cast<std::size_t>(1020028));
  EXPECT_TRUE(plans[0].stats.chars_after < plans[0].stats.chars_before);
  EXPECT_TRUE(plans[0].shadowed_token_count > 200000.0);  // 旧的大价确实被记下
}

RUN_TEST(SmallToolResultProducesNoPlan) {
  std::vector<dsh::Json> events;
  events.push_back(Envelope("system/message", 0, dsh::Json(dsh::JsonObject{})));
  events.push_back(Envelope("tool/result", 1, ToolResultData(std::string(4000, 'x'))));
  dsh::SurfaceFoldResult surface;
  EXPECT_TRUE(dsh::FoldSurface(events, &surface).ok());
  std::vector<dsh::ToolResultPrunePlan> plans;
  const dsh::ToolResultPruneConfig config;
  EXPECT_TRUE(dsh::PlanToolResultPrunes(events, surface, config, &plans).ok());
  EXPECT_EQ(plans.size(), static_cast<std::size_t>(0));
}
