// SPDX-License-Identifier: Apache-2.0
// tests/loop_user_message_hook_040_tests.cc —— 0.4 会话标题 LLM 的触发点（cb.after_user_message）。
//
// 背景（Android probe 发现的真 bug）：会话标题 LLM 原先在 SessionPrompt 入口触发，
// 而 user/message 要到 AgentLoop 首个 step 才落盘 —— 那一刻日志里一条合格人类消息
// 都没有，`eligible == 1` 永不成立，标题 LLM 从不触发。
//
// 上游等价物：dsh-session-title/src/index.ts:557 的 onUserMessage（订阅 session/event 的
// user/message，条件是 source.kind === 'user' 且文本规范化后非空）。
// 本内核新增 LoopCallbacks::after_user_message，在 CommitUserMessage 里
// `EmitEvent("user/message")` **之后**调用。本用例钉住三条纪律：
//   1) 回调发生在人类 user/message **落盘之后**（调用当刻该事件已在 emit 序列里）；
//   2) latest-reminder 那条追加消息**不**触发（它不是人类输入）；
//   3) 一轮只触发一次（首个 step 提交那一条），且 loop 不因它改变控制流。
#include <cstdint>
#include <functional>
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/loop/agent_loop.h"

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
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {
using dsh::Json;

struct HookFixture {
  /// 回调触发时，emit 序列里已经出现的 user/message 条数（应 >= 1）。
  std::size_t user_message_seen_at_call = 0;
  std::size_t hook_calls = 0;
  std::vector<std::string> emitted_types;
  /// 注入本轮的 user/message 的 source.kind："user" = 人类输入；"goal" = 自动续跑。
  std::string injected_source_kind = "user";
  /// 置真时给 loop 一个 locale，让 latest-reminder 真的追加一行（验证它不触发回调）。
  bool provide_reminder = false;
};

dsh::Status RunHookScenario(HookFixture* f) {
  dsh::LoopCallbacks cb;
  cb.emit = [f](const Json& event) -> std::int64_t {
    f->emitted_types.push_back(event.get_string("type"));
    return event.get_int64("seq", 0);
  };
  cb.list_tools = []() -> std::vector<Json> { return {}; };
  cb.call_model = [](const Json&, std::function<dsh::Status(const Json&)> on_chunk) -> dsh::Status {
    Json text = Json(dsh::JsonObject{});
    text["type"] = Json(std::string("text-delta"));
    text["index"] = Json(static_cast<std::int64_t>(0));
    text["text"] = Json(std::string("ok"));
    const dsh::Status pushed = on_chunk(text);
    if (!pushed.ok()) return pushed;
    Json reason = Json(dsh::JsonObject{});
    reason["kind"] = Json(std::string("stop"));
    Json finish = Json(dsh::JsonObject{});
    finish["type"] = Json(std::string("finish"));
    finish["reason"] = reason;
    return on_chunk(finish);
  };
  if (f->provide_reminder) {
    cb.client_locale = []() -> std::string { return std::string("zh-CN"); };
  }
  cb.after_user_message = [f](int, int) {
    ++f->hook_calls;
    std::size_t seen = 0;
    for (const std::string& t : f->emitted_types) {
      if (t == "user/message") ++seen;
    }
    f->user_message_seen_at_call = seen;
  };
  dsh::AgentLoop loop(cb);
  // 注入本轮的 user/message 本体（会话层平时就是这么给的）。
  Json message = Json(dsh::JsonObject{});
  message["id"] = Json(std::string("user-1"));
  message["role"] = Json(std::string("user"));
  {
    dsh::JsonArray content;
    Json block = Json(dsh::JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("帮我查一下今天的天气"));
    content.push_back(block);
    message["content"] = Json(std::move(content));
  }
  {
    dsh::JsonObject source;
    source.emplace_back("kind", Json(f->injected_source_kind));
    message["source"] = Json(std::move(source));
  }
  loop.SetPendingUserMessage(std::move(message));
  return loop.RunTurn("帮我查一下今天的天气", "stub-model", "stub-provider");
}

}  // namespace

RUN_TEST(UserMessageHook040_FiresAfterHumanMessagePersisted) {
  // 人类 user/message 落盘**之后**才回调：调用当刻 emit 序列里已有 user/message。
  HookFixture f;
  const dsh::Status st = RunHookScenario(&f);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.hook_calls, static_cast<std::size_t>(1));
  EXPECT_TRUE(f.user_message_seen_at_call >= static_cast<std::size_t>(1));
  // 事件顺序：user/message 必须在回调之前、turn/start 之后。
  std::size_t turn_start = std::string::npos;
  std::size_t user_message = std::string::npos;
  for (std::size_t i = 0; i < f.emitted_types.size(); ++i) {
    if (f.emitted_types[i] == "turn/start" && turn_start == std::string::npos) turn_start = i;
    if (f.emitted_types[i] == "user/message" && user_message == std::string::npos) user_message = i;
  }
  EXPECT_TRUE(turn_start != std::string::npos);
  EXPECT_TRUE(user_message != std::string::npos);
  EXPECT_TRUE(turn_start < user_message);
}

RUN_TEST(UserMessageHook040_ReminderDoesNotTriggerHook) {
  // latest-reminder 是紧跟人类消息之后追加的第二条 user/message（source.kind 不是 user）；
  // 它**不**再触发回调 —— 否则标题会被算成两条消息。
  HookFixture f;
  f.provide_reminder = true;
  const dsh::Status st = RunHookScenario(&f);
  EXPECT_TRUE(st.ok());
  // 回调仍然只有一次（人类那条）。
  EXPECT_EQ(f.hook_calls, static_cast<std::size_t>(1));
  // 但日志里确实出现了两条 user/message（人类 + reminder），说明 reminder 真的产生了。
  std::size_t user_messages = 0;
  for (const std::string& t : f.emitted_types) {
    if (t == "user/message") ++user_messages;
  }
  EXPECT_TRUE(user_messages >= static_cast<std::size_t>(2));
}

RUN_TEST(UserMessageHook040_NonHumanSourceDoesNotFire) {
  // source.kind != 'user'（例如自动续跑注入的 goal 消息）不是人类输入：不回调。
  // 上游同样只看 source.kind === 'user'（session-title/index.ts:557）。
  HookFixture f;
  f.injected_source_kind = "goal";
  const dsh::Status st = RunHookScenario(&f);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.hook_calls, static_cast<std::size_t>(0));
  std::size_t user_messages = 0;
  for (const std::string& t : f.emitted_types) {
    if (t == "user/message") ++user_messages;
  }
  EXPECT_TRUE(user_messages >= static_cast<std::size_t>(1));  // 消息本身照样落盘
}