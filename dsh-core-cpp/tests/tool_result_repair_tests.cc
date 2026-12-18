// SPDX-License-Identifier: Apache-2.0
// tests/tool_result_repair_tests.cc —— 强杀/崩溃后补齐缺失 tool 结果（「会话打不开」的回归）。
//
// 场景：日志停在 assistant(tool_calls) 之后、tool/result 之前（用户点停止后立刻强杀
// App）。派生历史里若缺配对 tool 消息，上游 400「tool_calls must be followed by
// tool messages」，该会话再也发不出消息。规则在 dsh/core/tool_result_repair.h。
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/tool_result_repair.h"

namespace dsh_test {
template <typename T>
std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
std::string Str(bool v);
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

using dsh::PendingToolCall;
using dsh::RepairMissingToolResults;

namespace {
dsh::Json AssistantWithCalls() {
  dsh::Json m(dsh::JsonObject{});
  m["role"] = dsh::Json(std::string("assistant"));
  m["content"] = dsh::Json(std::string(""));
  dsh::JsonArray calls;
  dsh::JsonObject call;
  call.emplace_back("id", dsh::Json(std::string("call_1")));
  calls.push_back(dsh::Json(dsh::JsonObject(std::move(call))));
  m["tool_calls"] = dsh::Json(std::move(calls));
  return m;
}
}  // namespace

RUN_TEST(MissingToolResultIsSynthesized) {
  dsh::JsonArray out;
  out.push_back(dsh::Json(std::string("u")));
  out.push_back(AssistantWithCalls());
  const std::vector<PendingToolCall> pending = {{ "call_1", 1 }};
  RepairMissingToolResults(&out, pending, {});
  // 插在 assistant 之后：长度 3，最后一条是 tool。
  EXPECT_EQ(out.size(), static_cast<std::size_t>(3));
  const dsh::Json& last = out[2];
  EXPECT_EQ(last.get_string("role"), std::string("tool"));
  EXPECT_EQ(last.get_string("tool_call_id"), std::string("call_1"));
  EXPECT_EQ(last.get_string("content"), std::string("No result provided"));
  EXPECT_TRUE(last.get_bool("is_error", false));
}

RUN_TEST(ExistingResultIsNotDuplicated) {
  dsh::JsonArray out;
  out.push_back(AssistantWithCalls());
  dsh::Json r(dsh::JsonObject{});
  r["role"] = dsh::Json(std::string("tool"));
  r["tool_call_id"] = dsh::Json(std::string("call_1"));
  out.push_back(r);
  const std::vector<PendingToolCall> pending = {{ "call_1", 0 }};
  RepairMissingToolResults(&out, pending, { "call_1" });
  // 一个字节都不改：仍是 2 条。
  EXPECT_EQ(out.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(out[1].get_string("content"), std::string(""));
}

RUN_TEST(MultipleMissingCallsKeepOrder) {
  dsh::JsonArray out;
  out.push_back(AssistantWithCalls());
  out.push_back(dsh::Json(std::string("tail")));
  const std::vector<PendingToolCall> pending = {
      { "call_a", 0 },
      { "call_b", 0 },
  };
  RepairMissingToolResults(&out, pending, {});
  EXPECT_EQ(out.size(), static_cast<std::size_t>(4));
  // 两条补的都在 assistant 之后，且顺序与日志一致（a 先 b 后）。
  EXPECT_EQ(out[1].get_string("tool_call_id"), std::string("call_a"));
  EXPECT_EQ(out[2].get_string("tool_call_id"), std::string("call_b"));
  EXPECT_EQ(out[3].as_string(), std::string("tail"));
}

RUN_TEST(NoPendingCallsIsNoop) {
  dsh::JsonArray out;
  out.push_back(dsh::Json(std::string("only")));
  RepairMissingToolResults(&out, {}, {});
  EXPECT_EQ(out.size(), static_cast<std::size_t>(1));
}
