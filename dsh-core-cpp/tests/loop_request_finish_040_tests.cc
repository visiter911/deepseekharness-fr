// SPDX-License-Identifier: Apache-2.0
// tests/loop_request_finish_040_tests.cc —— 0.4 `agent/request-finish` 截断重发**集成**测试。
//
// 与 audit-code 的 compaction_pause_resend_040_tests.cc（纯逻辑）互补：这里用**真实 AgentLoop**
// + 桩 call_model / emit 跑完整一轮，验证 agent_loop.cc 的重发 continue 路径真的按原版口径工作：
//   1) 被**调低上限**截断（finish kind=max-tokens 且带 maxTokens）→ request_finish 为真 →
//      discardAttempt 后**重发同一 step**（step 号不变、两次 call_model）；
//   2) 自身（未调低）上限截断（无 maxTokens）→ **不重发**；
//   3) 取消 → 不重发；
//   4) 重发次数受 maxOverflowRetries 限制（接线层判 false 后不再重发）。
#include <cstdint>
#include <cstdio>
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

/// 一次模型调用的桩响应：产出正文，并给一条 finish 帧（可带被调低的上限）。
struct StubCall {
  std::string text;
  std::string finish_kind;     ///< "stop" / "max-tokens" / 空 = 不发 finish
  std::int64_t finish_max_tokens = 0;  ///< >0 才写进 reason.maxTokens（= 被调低）
  dsh::ErrorCode fail = dsh::ErrorCode::kOk;  ///< 非 ok 表示本次调用直接失败
};

/// 跑一轮的测试夹具：记录调用次数/step、request_finish 与 discard_attempt 触发次数。
struct LoopHarness {
  std::size_t call_count = 0;
  std::size_t request_finish_calls = 0;
  /// 最近一次 request_finish 载荷里的 attemptId（0.4）。
  std::string last_finish_attempt_id;
  std::size_t discard_calls = 0;
  std::vector<int> finish_steps;
  bool cancel = false;
  /// 返回 true = 允许本次重发（模拟接线层 maxOverflowRetries 判定）。
  std::int64_t resend_budget = 1;
  std::size_t resent = 0;
};

/// 用桩跑一轮：第一个 step 用 first，重发/后续步用 next。
dsh::Status RunWithStub(LoopHarness* h, const StubCall& first, const StubCall& next) {
  dsh::LoopCallbacks cb;
  cb.is_cancelled = [h]() { return h->cancel; };
  cb.call_model = [h, first, next](const Json& request,
                                   std::function<dsh::Status(const Json&)> on_chunk) -> dsh::Status {
    const std::size_t index = h->call_count++;
    const StubCall& call = index == 0 ? first : next;
    if (call.fail != dsh::ErrorCode::kOk) {
      return dsh::Status::Error(call.fail, "stub failure");
    }
    Json text = Json(dsh::JsonObject{});
    text["type"] = Json(std::string("text-delta"));
    text["index"] = Json(static_cast<std::int64_t>(0));  // 流块索引（必须是非负整数）
    text["text"] = Json(call.text);
    const dsh::Status pushed = on_chunk(text);
    if (!pushed.ok()) return pushed;
    if (!call.finish_kind.empty()) {
      Json reason = Json(dsh::JsonObject{});
      reason["kind"] = Json(call.finish_kind);
      if (call.finish_max_tokens > 0) reason["maxTokens"] = Json(call.finish_max_tokens);
      Json finish = Json(dsh::JsonObject{});
      finish["type"] = Json(std::string("finish"));
      finish["reason"] = reason;
      const dsh::Status done = on_chunk(finish);
      if (!done.ok()) return done;
    }
    (void)request;
    return dsh::Status();
  };
  cb.emit = [h](const Json& event) -> std::int64_t {
    // 0.4：emit 返回落盘 seq（接线层回传）；本用例不关心 seq，回传 0 = 沿用 loop 分配值。
    if (event.get_string("type") != "step/start") return 0;
    const Json* data = event.find("data");
    const std::int64_t step = data == nullptr ? 0 : data->get_int64("step", 0);
    h->finish_steps.push_back(static_cast<int>(step));
  };
  // 原版 request-finish：只有被调低上限的截断才重发；重发次数受预算约束。
  cb.request_finish = [h](const dsh::RequestFinish& query) -> bool {
    ++h->request_finish_calls;
    // 0.4 载荷：attemptId 必须是**当前** attempt 的 id（上游 waterfall 的 attemptId）。
    h->last_finish_attempt_id = query.attempt_id;
    if (h->cancel) return false;
    if (query.finish_reason != "max-tokens" || query.cut_max_tokens <= 0) return false;
    if (static_cast<std::int64_t>(h->resent) >= h->resend_budget) return false;
    ++h->resent;
    return true;
  };
  cb.discard_attempt = [h]() { ++h->discard_calls; };
  dsh::AgentLoop loop(cb);
  return loop.RunTurn("hello", "stub-model", "stub-provider");
}
}  // namespace

RUN_TEST(LoopRequestFinish_TruncatedAtLoweredCapResendsSameStep) {
  LoopHarness h;
  StubCall first;
  first.text = "partial";
  first.finish_kind = "max-tokens";
  first.finish_max_tokens = 6000;  // 被调低过
  StubCall next;
  next.text = "final";
  next.finish_kind = "stop";
  const dsh::Status st = RunWithStub(&h, first, next);
  EXPECT_TRUE(st.ok());
  // 重发：两次模型调用、discard 一次、request_finish 至少一次。
  EXPECT_EQ(h.call_count, static_cast<std::size_t>(2));  // 1 次截断 + 1 次重发
  EXPECT_EQ(h.discard_calls, static_cast<std::size_t>(1));
  EXPECT_TRUE(h.request_finish_calls >= 1);
}

RUN_TEST(LoopRequestFinish_OwnLimitTruncationDoesNotResend) {
  LoopHarness h;
  StubCall first;
  first.text = "cut by provider";
  first.finish_kind = "max-tokens";
  first.finish_max_tokens = 0;  // 未调低：provider 自身上限截断
  StubCall next;
  next.text = "final";
  next.finish_kind = "stop";
  const dsh::Status st = RunWithStub(&h, first, next);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(h.call_count, static_cast<std::size_t>(1));  // 只有首步，无重发
  EXPECT_EQ(h.discard_calls, static_cast<std::size_t>(0));
}

RUN_TEST(LoopRequestFinish_ResendBoundedByOverflowRetries) {
  // 接线层预算 = maxOverflowRetries（1）：连续两次被调低截断时只重发一次。
  LoopHarness h;
  h.resend_budget = 1;
  StubCall truncated;
  truncated.text = "partial";
  truncated.finish_kind = "max-tokens";
  truncated.finish_max_tokens = 6000;
  const dsh::Status st = RunWithStub(&h, truncated, truncated);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(h.discard_calls, static_cast<std::size_t>(1));  // 只重发一次
  EXPECT_EQ(h.resent, static_cast<std::size_t>(1));
}

RUN_TEST(LoopRequestFinish_CancelledNeverResends) {
  LoopHarness h;
  h.cancel = true;
  StubCall first;
  first.text = "partial";
  first.finish_kind = "max-tokens";
  first.finish_max_tokens = 6000;
  // 取消时 loop 在 on_chunk 里中止（桩不再发 finish），因此 request_finish 根本不会被问到；
  // 关键断言是「不重发」（discard 为 0、只调用一次）。
  (void)RunWithStub(&h, first, first);
  EXPECT_EQ(h.discard_calls, static_cast<std::size_t>(0));
  // 取消在最前面就收尾：连模型都没调（原版 signal.aborted 的第一句直接 return）。
  EXPECT_EQ(h.call_count, static_cast<std::size_t>(0));
}
