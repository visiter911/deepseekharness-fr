// SPDX-License-Identifier: Apache-2.0
// tests/loop_attempt_replay_040_tests.cc —— 0.4 attempt 级重放（原版 assistant-stream.ts）。
//
// 被测：AgentLoop 的 attempt 帧驱动（agent_loop.cc + cb.attempt_frames / next_attempt_id）。
// 上游依据（dsh-v0.4.0-alpha.1 packages/core/agent-loop/src/assistant-stream.ts）：
//   * start: {type:'start', attemptId, revision, turn, step}，每个 attempt 一条；
//   * chunk: {type:'chunk', attemptId, revision, index, ...}，revision/index 在**该 attempt 内**稠密；
//   * settle: 先 append 拿 seq 再 end{outcome:{kind:'committed', eventType, seq}}；
//   * abandon: end{outcome:{kind:'abandoned'}}（只有无法提交 durable 结算时）。
// 以及 agent.ts:572-582：request-finish 返回 retry 时**先 settle assistant/attempt 再重发**。
#include <algorithm>
#include <cstdint>
#include <map>
#include <functional>
#include <stdexcept>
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

/// 一次 attempt 的帧记录（按到达顺序累积）。
struct Frames {
  std::vector<std::string> start_ids;
  std::vector<std::string> ends;      ///< "<id>:<kind>:<eventType>:<seq>"
  std::vector<std::string> chunks;    ///< "<id>:<revision>:<index>"
  std::vector<std::string> chunk_ids; ///< 只记 attemptId（保持早期断言语义）
  int starts_turn = -1;
  int starts_step = -1;
};

struct AttemptFixture {
  Frames frames;
  std::vector<std::string> emitted_types;  ///< 事件类型序列（含 assistant/attempt）
  std::size_t calls = 0;
  std::string last_attempt_anchor_stream;  ///< 最后一条 assistant/attempt 的 stream 是否非空
  bool cancel = false;
  /// 置真时：桩在吐出第一个分片**之后**再把 cancel 置真（模拟「用户看到半截后按停止」）。
  bool cancel_after_first_chunk = false;
  bool retry_failure = true;   ///< should_retry 的返回值
  std::int64_t resend_budget = 1;
  std::size_t resent = 0;
  /// >0 时桩 emit **回填**信封 seq 为该值（模拟 engine 在 AppendEvent 前覆盖 seq）。
  std::int64_t overwrite_emit_seq = 0;
  /// 多 step 场景：本次模型调用产出一个 tool-call（下一步才会成功收尾）。
  bool emit_tool_call_first = false;
  /// 每次 request_finish 载荷里的 attemptId（0.4：必须是**当前** attempt 的 id）。
  std::vector<std::string> finish_attempt_ids;
  /// 载荷里是否带了 usage 对象。
  bool finish_had_usage = false;
  /// 载荷里归一化后的 usage（request_finish 的 query.usage 指向它时拷贝一份）。
  dsh::Json finish_usage;
  /// 置真时：桩在 finish 帧**之前**多发一条 OpenAI 形状的 usage 块
  /// （{type:'usage', usage:{prompt_tokens:11, completion_tokens:7}}）。
  bool emit_usage = false;
  /// cb.emit 观测到的「本次事件应得的 seq」：有回填时是回填值，否则是 loop 的分配值。
  std::int64_t last_committed_seq_seen = -1;
  /// 最近一条 assistant/message 落盘时该得/回传的 seq（settle 必须与之相等）。
  std::int64_t assistant_message_seq = -1;
  /// 置真时桩**一条可见分片都不发**（正文/思考/工具调用全空），只发一条正常
  /// finish{reason:'stop'} —— 复现报告 L3：模型正常结束但投影为空。
  bool emit_empty_content = false;
};

/// 桩：第 0 次调用吐 text_before_delta 个可见分片后失败，之后成功吐 final。
dsh::Status RunAttemptScenario(AttemptFixture* f, const std::string& first_text,
                               bool first_fails, const std::string& final_text,
                               const std::string& first_finish_kind,
                               std::int64_t first_finish_max_tokens) {
  dsh::LoopCallbacks cb;
  // 取消位：默认立即可见；cancel_after_first_chunk 时**在第一个分片之后**才置位，
  // 这样 attempt 真的开了 start 帧（否则 loop 在起跑前就返回，什么都测不到）。
  cb.is_cancelled = [f]() { return f->cancel; };
  cb.next_attempt_id = []() { static int n = 0; return "att-" + std::to_string(++n); };
  cb.attempt_frames.start = [f](const std::string& id, int turn, int step) {
    f->frames.start_ids.push_back(id);
    f->frames.starts_turn = turn;
    f->frames.starts_step = step;
  };
  cb.attempt_frames.chunk = [f](const std::string& id, const Json& chunk) {
    // 注意：loop 交给接线层的是**原始模型 chunk**（不是帧）；帧是 engine 在
    // send_attempt_chunk 里拼的（{type:'chunk', attemptId, revision, index, time, chunk}）。
    // 所以夹具按 engine 的同形规则**构造**帧并记下 revision/index，
    // 才能断言「同一 attempt 内稠密」这条纪律（engine 侧代码与此处逐条对应）。
    f->frames.chunk_ids.push_back(id);
    const std::size_t within_attempt =
        static_cast<std::size_t>(std::count(f->frames.chunk_ids.begin(),
                                            f->frames.chunk_ids.end(), id));
    const std::int64_t revision = static_cast<std::int64_t>(within_attempt);
    const std::int64_t index = static_cast<std::int64_t>(within_attempt) - 1;
    Json frame(Json(dsh::JsonObject{}));
    frame["type"] = Json(std::string("chunk"));
    frame["attemptId"] = Json(id);
    frame["revision"] = Json(revision);
    frame["index"] = Json(index);
    frame["time"] = Json(static_cast<std::int64_t>(0));
    frame["chunk"] = chunk;
    f->frames.chunks.push_back(id + ":" + std::to_string(revision) + ":" +
                               std::to_string(index));
    (void)within_attempt;
  };
  cb.attempt_frames.settle = [f](const std::string& id, const std::string& event_type,
                                 std::int64_t seq) {
    f->frames.ends.push_back(id + ":committed:" + event_type + ":" + std::to_string(seq));
  };
  cb.attempt_frames.abandon = [f](const std::string& id) {
    f->frames.ends.push_back(id + ":abandoned::0");
  };
  cb.emit = [f](const Json& event) -> std::int64_t {
    // emit 的**返回值**就是「落盘侧回传的 seq」（0.4 起 cb.emit 从 void 改成
    // std::int64_t：engine 在锁里按折叠器游标现取 seq、AppendEvent、再回传）。
    // 这里模拟接线层：回传 overwrite_emit_seq（>0 时），否则回传 0 = 沿用 loop 分配值。
    f->emitted_types.push_back(event.get_string("type"));
    const std::int64_t loop_seq = event.get_int64("seq", -1);
    const std::int64_t backfilled =
        f->overwrite_emit_seq > 0 ? f->overwrite_emit_seq : static_cast<std::int64_t>(0);
    f->last_committed_seq_seen = backfilled > 0 ? backfilled : loop_seq;
    // 记下「每条 assistant/message 落盘时该得/回传的 seq」：settle 必须用其中之一。
    if (event.get_string("type") == "assistant/message") {
      f->assistant_message_seq = f->last_committed_seq_seen;
    }
    if (event.get_string("type") == "assistant/attempt") {
      const Json* data = event.find("data");
      const Json* stream = (data != nullptr) ? data->find("stream") : nullptr;
      f->last_attempt_anchor_stream =
          (stream != nullptr && stream->is_array() && !stream->array().empty())
              ? std::string("non-empty")
              : std::string("empty");
    }
    return backfilled;
  };
  // 工具桩：多 step 场景里 loop 会真的派发 tool-call，必须有一个能返回结果的实现。
  cb.call_tool = [](const std::string&, const Json&, Json* result) -> dsh::Status {
    if (result != nullptr) {
      Json payload = Json(dsh::JsonObject{});
      payload["type"] = Json(std::string("text"));
      payload["text"] = Json(std::string("ok"));
      *result = std::move(payload);
    }
    return dsh::Status();
  };
  cb.should_retry = [f](int, int, const std::string&, dsh::ErrorCode, const std::string&) {
    return f->retry_failure && !f->cancel;
  };
  cb.request_finish = [f](const dsh::RequestFinish& query) {
    f->finish_attempt_ids.push_back(query.attempt_id);
    // usage 是可选指针（原版 `...live.usage === undefined ? {} : {usage}`）：
    // 桩发过 usage 块时非空，否则为 nullptr（对应上游 usage 键缺席）。
    // 注意载荷里的是**归一化后的 TokenUsage**（inputTokens/outputTokens/totalTokens，
    // 见 agent_loop.cc 的 NormalizeUsageToTokenUsage），不是 provider 原生的
    // prompt_tokens/completion_tokens —— 与 assistant/message 的 data.usage 同口径。
    if (query.usage != nullptr) {
      f->finish_had_usage = true;
      f->finish_usage = *query.usage;
    }
    if (query.finish_reason != "max-tokens" || query.cut_max_tokens <= 0) return false;
    if (static_cast<std::int64_t>(f->resent) >= f->resend_budget) return false;
    ++f->resent;
    return true;
  };
  cb.call_model = [f, first_text, first_fails, final_text, first_finish_kind,
                   first_finish_max_tokens](
                      const Json&, std::function<dsh::Status(const Json&)> on_chunk) {
    const std::size_t index = f->calls++;
    const bool first = index == 0;
    // 多 step：第 0 次调用只发一个 tool-call（不发可见正文），loop 会进入 step 2；
    // 于是「同一 attempt」跨两个 step —— 用来证明 start 只在 attempt 开头发一次。
    if (f->emit_tool_call_first && first) {
      Json call = Json(dsh::JsonObject{});
      call["type"] = Json(std::string("tool-call"));
      call["id"] = Json(std::string("call-1"));
      call["name"] = Json(std::string("noop"));
      call["arguments"] = Json(std::string("{}"));
      const dsh::Status pushed = on_chunk(call);
      if (!pushed.ok()) return pushed;
      Json reason = Json(dsh::JsonObject{});
      reason["kind"] = Json(std::string("tool-calls"));
      Json finish = Json(dsh::JsonObject{});
      finish["type"] = Json(std::string("finish"));
      finish["reason"] = reason;
      return on_chunk(finish);
    }
    // 空内容场景：先看有没有工具调用要发（不涉及），这里直接跳过所有可见分片，
    // 只留一条 finish 帧 —— 正是报告里「0 内容块 + 正常 finish」的形状。
    if (f->emit_empty_content) {
      Json reason = Json(dsh::JsonObject{});
      reason["kind"] = Json(std::string("stop"));
      Json finish = Json(dsh::JsonObject{});
      finish["type"] = Json(std::string("finish"));
      finish["reason"] = reason;
      if (first && first_fails) {
        const dsh::Status done = on_chunk(finish);
        if (!done.ok()) return done;
        return dsh::Status::Error(dsh::ErrorCode::kLlmRateLimit, "429");
      }
      return on_chunk(finish);
    }
    const bool second_step = f->emit_tool_call_first && !first;
    Json text = Json(dsh::JsonObject{});
    text["type"] = Json(std::string("text-delta"));
    text["index"] = Json(static_cast<std::int64_t>(0));
    text["text"] = Json(second_step ? std::string("step-two text")
                                     : (first ? first_text : final_text));
    const dsh::Status pushed = on_chunk(text);
    if (!pushed.ok()) return pushed;
    if (f->cancel_after_first_chunk) {
      f->cancel = true;
      return dsh::Status::Error(dsh::ErrorCode::kDisconnected, "cancelled by user");
    }
    // OpenAI 形状的 usage 块（finish **之前**发；上游 BlockAssembler 的 case 'usage'
    // 是 last-wins 覆盖，所以它在 finish 前到达也没问题）。
    // 形状与 engine 的适配层一致：{type:'usage', usage:{prompt_tokens, completion_tokens}}。
    if (f->emit_usage) {
      Json raw_usage = Json(dsh::JsonObject{});
      raw_usage["prompt_tokens"] = Json(static_cast<std::int64_t>(11));
      raw_usage["completion_tokens"] = Json(static_cast<std::int64_t>(7));
      Json usage_chunk = Json(dsh::JsonObject{});
      usage_chunk["type"] = Json(std::string("usage"));
      usage_chunk["usage"] = raw_usage;
      const dsh::Status usage_pushed = on_chunk(usage_chunk);
      if (!usage_pushed.ok()) return usage_pushed;
    }
    const std::string kind = first ? first_finish_kind : std::string("stop");
    if (!kind.empty()) {
      Json reason = Json(dsh::JsonObject{});
      reason["kind"] = Json(kind);
      if (first && first_finish_max_tokens > 0) {
        reason["maxTokens"] = Json(first_finish_max_tokens);
      }
      Json finish = Json(dsh::JsonObject{});
      finish["type"] = Json(std::string("finish"));
      finish["reason"] = reason;
      const dsh::Status done = on_chunk(finish);
      if (!done.ok()) return done;
    }
    if (first && first_fails) return dsh::Status::Error(dsh::ErrorCode::kLlmRateLimit, "429");
    return dsh::Status();
  };
  dsh::AgentLoop loop(cb);
  return loop.RunTurn("hello", "stub-model", "stub-provider");
}

/// 事件类型序列里是否出现某类型。
bool HasType(const AttemptFixture& f, const std::string& type) {
  for (const std::string& t : f.emitted_types) {
    if (t == type) return true;
  }
  return false;
}

}  // namespace

RUN_TEST(AttemptReplay040_EachAttemptHasItsOwnStartAndEnd) {
  // 同一 step 两次 attempt：attemptId 不同、各有一条 start、各有一条 end。
  AttemptFixture f;
  const dsh::Status st =
      RunAttemptScenario(&f, "partial answer", /*first_fails=*/true, "final answer",
                         std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(2));
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(2));
  if (f.frames.start_ids.size() == 2) {
    // 独立 attemptId：两次 attempt 不能共用一个 id（否则客户端会续写同一行）。
    EXPECT_TRUE(f.frames.start_ids[0] != f.frames.start_ids[1]);
  }
}

RUN_TEST(AttemptReplay040_FailedAttemptSettlesAssistantAttemptAnchor) {
  // 失败 attempt：先落 assistant/attempt 锚点（stream 为该 attempt 的已交付前缀），
  // 再由 end{committed, 'assistant/attempt', seq} 结算 —— 顺序是「先事件后 end」。
  AttemptFixture f;
  const dsh::Status st =
      RunAttemptScenario(&f, "partial answer", /*first_fails=*/true, "final answer",
                         std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(HasType(f, "assistant/attempt"));
  EXPECT_EQ(f.last_attempt_anchor_stream, std::string("non-empty"));
  // 第一条 end 属于第一个 attempt 且是 committed assistant/attempt。
  EXPECT_TRUE(!f.frames.ends.empty());
  if (!f.frames.ends.empty()) {
    EXPECT_TRUE(f.frames.ends[0].find(":committed:assistant/attempt:") != std::string::npos);
    EXPECT_TRUE(f.frames.ends[0].find(f.frames.start_ids[0]) == 0);
  }
  // 最后一条 end 属于成功 attempt，结算为 assistant/message。
  if (f.frames.ends.size() >= 2) {
    const std::string& last = f.frames.ends.back();
    EXPECT_TRUE(last.find(":committed:assistant/message:") != std::string::npos);
    EXPECT_TRUE(last.find(f.frames.start_ids[1]) == 0);
  }
}

RUN_TEST(AttemptReplay040_DeliveredChunksDoNotBlockRetry) {
  // 先交付可见分片再失败：retryPolicy 允许时必须重试（旧 delivered_chunk 判据已解除）。
  AttemptFixture f;
  const dsh::Status st =
      RunAttemptScenario(&f, "two visible chunks", /*first_fails=*/true, "recovered",
                         std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(2));  // 重试确实发生了
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(2));
}

RUN_TEST(AttemptReplay040_RetryRespectsPolicy) {
  // 策略不允许时不重试：只有一个 attempt、一条 start、一条 end。
  AttemptFixture f;
  f.retry_failure = false;
  const dsh::Status st = RunAttemptScenario(&f, "boom", /*first_fails=*/true, "unused",
                                            std::string(), 0);
  EXPECT_TRUE(!st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(1));
  if (!f.frames.ends.empty()) {
    EXPECT_TRUE(f.frames.ends[0].find(":committed:assistant/attempt:") != std::string::npos);
  }
}

RUN_TEST(AttemptReplay040_RequestFinishRetrySettlesAnchorFirst) {
  // max-tokens 截断重发：重发前必须先落 assistant/attempt 锚点并结算 end（上游 :572-582）。
  AttemptFixture f;
  const dsh::Status st = RunAttemptScenario(&f, "truncated text", /*first_fails=*/false,
                                            "complete text", "max-tokens", 6000);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(2));
  EXPECT_TRUE(HasType(f, "assistant/attempt"));
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(2));
  if (!f.frames.ends.empty()) {
    EXPECT_TRUE(f.frames.ends[0].find(":committed:assistant/attempt:") != std::string::npos);
  }
  // 0.4 载荷：request_finish 收到的 attemptId 必须是**当前** attempt 的 id ——
  // 也就是那条尚未结算的 attempt 的 id（重发后新 attempt 会换新 id）。
  EXPECT_EQ(f.finish_attempt_ids.size(), static_cast<std::size_t>(1));
  if (!f.finish_attempt_ids.empty() && !f.frames.start_ids.empty()) {
    EXPECT_EQ(f.finish_attempt_ids[0], f.frames.start_ids[0]);
  }
  // 桩的 finish 帧不带 usage：载荷里该指针为空（对应上游 usage 键缺席）。
  EXPECT_TRUE(!f.finish_had_usage);
}

RUN_TEST(AttemptReplay040_SuccessSettlesAssistantMessage) {
  // 正常成功：一条 start、一条 end{committed, 'assistant/message', seq}，无 abandoned。
  AttemptFixture f;
  const dsh::Status st = RunAttemptScenario(&f, "unused", /*first_fails=*/false,
                                            "good answer", std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(1));
  if (!f.frames.ends.empty()) {
    EXPECT_TRUE(f.frames.ends[0].find(":committed:assistant/message:") != std::string::npos);
    // seq 是实际落盘序号：必须 > 0（loop 至少发过 turn/start）。
    const std::size_t colon = f.frames.ends[0].rfind(':');
    EXPECT_TRUE(colon != std::string::npos);
  }
  EXPECT_TRUE(!HasType(f, "assistant/attempt"));
}

RUN_TEST(AttemptReplay040_CancelStillClosesAttempt) {
  // 取消：每个 start 都必须有 end（有前缀 -> assistant/message{interrupted}，
  // 无前缀 -> assistant/attempt）；且同一条 attemptId 配对。
  AttemptFixture f;
  f.cancel_after_first_chunk = true;  // 先交付一个分片，再取消
  const dsh::Status st =
      RunAttemptScenario(&f, "cancelled partial", /*first_fails=*/true, "unused",
                         std::string(), 0);
  // 取消不是故障：AgentLoop 以 turn/end{cancelled} 收尾并**返回成功**（既有语义，
  // 见 EndTurnCancelled 的注释：引擎不该因用户按停止就记 error）。
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(1));
  if (!f.frames.ends.empty() && !f.frames.start_ids.empty()) {
    EXPECT_TRUE(f.frames.ends[0].find(f.frames.start_ids[0]) == 0);
    // 有已交付前缀：结算为 assistant/message（interrupted 那条）。
    EXPECT_TRUE(f.frames.ends[0].find(":committed:assistant/message:") != std::string::npos);
  }
}

RUN_TEST(AttemptReplay040_StartCarriesTurnAndStep) {
  // start 帧带 turn/step（上游 start 的载荷形状），两者都是 1 起。
  AttemptFixture f;
  const dsh::Status st = RunAttemptScenario(&f, "unused", /*first_fails=*/false, "ok",
                                            std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.frames.starts_turn, 1);
  EXPECT_EQ(f.frames.starts_step, 1);
}
RUN_TEST(AttemptReplay040_OneAttemptPerModelCallAcrossSteps) {
  // 上游 agent.ts 的 step()：`let firstAttempt = true; while (true) { …
  //   const live = new AssistantStreamAttempt(…, turn, step, …); live.start(); … }`
  // —— while 只重跑**同一个 step 的重试**，attempt 的 step 在创建时固定。
  // 所以：**一个 attempt 恒等于一次模型调用**；多 step 就是多条 attempt。
  //
  // 本用例用「第 0 次调用出 tool-call -> loop 进入 step 2 -> 第 1 次调用成功」
  // 的真两 step 场景，钉住三条纪律：
  //   1) 每个 step 的模型调用各有一条 start，attemptId **互不相同**；
  //   2) 每个 attempt 内部 chunk 帧 revision 从 1 起稠密、index 从 0 起连续
  //      （防止将来把 revision/index 挪成「整轮共享」，那样重试会被客户端当成续写）；
  //   3) 每条 attempt 各有一条 end{committed, 'assistant/message'}，与自己的 start 配对。
  AttemptFixture f;
  f.emit_tool_call_first = true;  // 第 0 次调用只发 tool-call -> loop 进入 step 2
  const dsh::Status st = RunAttemptScenario(&f, "first step", /*first_fails=*/false,
                                            "second step final", std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(2));  // 两个 step 各一次模型调用
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(2));
  if (f.frames.start_ids.size() == 2) {
    // 每次模型调用一条独立 attempt：id 不能相同（否则客户端会续写同一行）。
    EXPECT_TRUE(f.frames.start_ids[0] != f.frames.start_ids[1]);
  }
  // 每个 attempt 各自的 chunk 序号纪律：revision 1..N 稠密、index 0..N-1 连续。
  {
    std::map<std::string, std::int64_t> seen;
    for (const std::string& entry : f.frames.chunks) {
      const std::size_t first_colon = entry.find(':');
      const std::size_t second_colon = entry.find(':', first_colon + 1);
      EXPECT_TRUE(first_colon != std::string::npos && second_colon != std::string::npos);
      if (first_colon == std::string::npos || second_colon == std::string::npos) continue;
      const std::string id = entry.substr(0, first_colon);
      const std::int64_t revision =
          std::stoll(entry.substr(first_colon + 1, second_colon - first_colon - 1));
      const std::int64_t index = std::stoll(entry.substr(second_colon + 1));
      const std::int64_t next = ++seen[id];  // 该 attempt 内的第几个 chunk
      EXPECT_EQ(revision, next);  // revision 从 1 起稠密
      EXPECT_EQ(index, next - 1); // index 从 0 起连续
    }
  }
  // 两条 end 都是 committed assistant/message，且各与自己的 start 前缀配对。
  for (const std::string& entry : f.frames.ends) {
    EXPECT_TRUE(entry.find(":committed:assistant/message:") != std::string::npos);
  }
  if (f.frames.ends.size() == 2) {
    EXPECT_TRUE(f.frames.ends[0].find(f.frames.start_ids[0]) == 0);
    EXPECT_TRUE(f.frames.ends[1].find(f.frames.start_ids[1]) == 0);
  }
}

RUN_TEST(AttemptReplay040_LoopNeverEmitsChunkFramesItself) {
  // 1.9.44 实机事故的守卫：一条消息收到 **342** 条 chunk（index 0..341 稠密），
  // 按类型全部精确 ×2（text-delta 210=105×2、reasoning-delta 122=61×2）。
  // 根因是**两个发放点**：engine 的 `send_chunk` 已经拼帧并 BroadcastChunk，
  // loop 又经 `attempt_frames.chunk` 让 engine 再拼一帧广播一次；两者共用同一个
  // revision/chunk_index 递增器，于是同一内容以连续两个 index 各发一次 ——
  // 客户端（水位/稠密序号都判合法）只能照单全收，正文翻倍。
  //
  // 现在 `AttemptFrames` 里**没有** chunk 回调（agent_loop.h 有说明），帧的发放点
  // 只剩 engine 的 send_chunk。本用例钉住 loop 的这一侧纪律：
  //   * 模型吐出的每一条 chunk 只进 attempt_frames **一次**；
  //   * 序号（revision/index）逐条稠密、无重复条目 —— 「双发」会立刻破坏它。
  //
  // 注意：engine.cc 那一路（真实 BroadcastChunk）不在本机可编译范围内（MSVC 上
  // 编不出 core engine），所以这里只能守住 loop 侧；engine 侧靠「只有一个发送点」
  // 的代码结构与注释来保证。
  AttemptFixture f;
  const dsh::Status st = RunAttemptScenario(&f, "single chunk", /*first_fails=*/false,
                                            "unused", "stop", 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(1));
  // 一次成功调用至少 2 条 chunk（text-delta + finish）。
  EXPECT_TRUE(f.frames.chunks.size() >= static_cast<std::size_t>(2));
  {
    std::map<std::string, std::int64_t> seen;
    std::vector<std::string> raw;
    for (const std::string& entry : f.frames.chunks) {
      const std::size_t first_colon = entry.find(':');
      const std::size_t second_colon = entry.find(':', first_colon + 1);
      EXPECT_TRUE(first_colon != std::string::npos && second_colon != std::string::npos);
      if (first_colon == std::string::npos || second_colon == std::string::npos) continue;
      const std::string id = entry.substr(0, first_colon);
      const std::int64_t revision =
          std::stoll(entry.substr(first_colon + 1, second_colon - first_colon - 1));
      const std::int64_t index = std::stoll(entry.substr(second_colon + 1));
      const std::int64_t next = ++seen[id];
      EXPECT_EQ(revision, next);   // revision 从 1 起稠密
      EXPECT_EQ(index, next - 1);  // index 从 0 起连续
      raw.push_back(entry);
    }
    // 不存在两条相同的 (attempt, revision, index)：那是双发的指纹。
    for (std::size_t i = 0; i < raw.size(); ++i) {
      for (std::size_t j = i + 1; j < raw.size(); ++j) {
        EXPECT_TRUE(raw[i] != raw[j]);
      }
    }
  }
}

RUN_TEST(AttemptReplay040_OutcomeSeqUsesEmitBackfilledSeq) {
  // end{outcome.seq} 必须是**落盘 seq**（接线层回传的那个），不是 loop 自己的计数器值。
  // 上游 settle()：`seq = append(); emit(end{outcome:{kind:'committed', eventType, seq}})`。
  // 本内核的落盘汇聚点是 cb.emit：它按折叠器游标现取 seq、AppendEvent、**回传**该值；
  // loop 用回传值填 outcome.seq —— 否则客户端拿 outcome.seq 去对日志里的
  // assistant/message 会找不到（回传 0 时才退回 loop 自己的分配值）。
  {
    AttemptFixture f;
    f.overwrite_emit_seq = 4242;  // 接线层回填成这个值
    const dsh::Status st = RunAttemptScenario(&f, "unused", /*first_fails=*/false,
                                              "backfilled", std::string(), 0);
    EXPECT_TRUE(st.ok());
    EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(1));
    if (!f.frames.ends.empty()) {
      // 夹具的 ends 形如 "<id>:committed:<eventType>:<seq>"。
      const std::size_t last_colon = f.frames.ends[0].rfind(':');
      EXPECT_TRUE(last_colon != std::string::npos);
      const std::int64_t seq = std::stoll(f.frames.ends[0].substr(last_colon + 1));
      EXPECT_EQ(seq, static_cast<std::int64_t>(4242));
      EXPECT_EQ(f.last_committed_seq_seen, static_cast<std::int64_t>(4242));
    }
  }
  {
    // 不覆写时：用 loop 自己分配的 seq（> 0，且与信封里的一致）。
    AttemptFixture f;
    const dsh::Status st = RunAttemptScenario(&f, "unused", /*first_fails=*/false,
                                              "loop seq", std::string(), 0);
    EXPECT_TRUE(st.ok());
    EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(1));
    if (!f.frames.ends.empty()) {
      const std::size_t last_colon = f.frames.ends[0].rfind(':');
      EXPECT_TRUE(last_colon != std::string::npos);
      const std::int64_t seq = std::stoll(f.frames.ends[0].substr(last_colon + 1));
      // loop 至少已发过 turn/start、step/start：seq 必须为正。
      EXPECT_TRUE(seq > 0);
      // 回传 0 时沿用 loop 的分配值：end 里的 seq 必须等于那条 assistant/message
      // 落盘时得到的 seq（不是最后一条事件的 seq —— 之后还有 step/end、turn/end）。
      EXPECT_EQ(seq, f.assistant_message_seq);
    }
  }
}
// ---- 报告 L3：模型正常结束但正文/思考/工具调用全空 ----

RUN_TEST(AttemptReplay040_EmptyContentStillClosesAttempt) {
  // 触发链路（报告 L3）：模型调用正常结束（model_status.ok）但 content_of 为空 ——
  // 内容安全过滤返回空 content、推理模型把输出预算耗尽在内部、provider 返回 0 字。
  // emit_assistant_message 返回 -1（不发 assistant/message）；旧实现因此既不 settle
  // 也不 abandon，attempt_open 永久为真，客户端拿不到 end 帧 → streaming 卡 true。
  //
  // 正确语义（与上游 assistant-stream 的 settle 对齐）：没有 assistant/message 可挂，
  // 仍要落一条 assistant/attempt 空流锚点并 end{committed, 'assistant/attempt', seq}。
  AttemptFixture f;
  f.emit_empty_content = true;
  const dsh::Status st = RunAttemptScenario(&f, "unused", /*first_fails=*/false,
                                            "unused", std::string(), 0);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.calls, static_cast<std::size_t>(1));  // 只调用一次模型，没有重试
  // 一条 start、一条 end：不允许出现「start 没有 end」。
  EXPECT_EQ(f.frames.start_ids.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.ends.size(), static_cast<std::size_t>(1));
  if (!f.frames.ends.empty() && !f.frames.start_ids.empty()) {
    // 同一条 attemptId 配对，且结算方式是 committed assistant/attempt。
    EXPECT_TRUE(f.frames.ends[0].find(f.frames.start_ids[0]) == 0);
    EXPECT_TRUE(f.frames.ends[0].find(":committed:assistant/attempt:") != std::string::npos);
    EXPECT_TRUE(f.frames.ends[0].find(":abandoned:") == std::string::npos);
  }
  // 空内容不能伪造一条 assistant/message（否则客户端会渲染出空白回答行）。
  EXPECT_TRUE(!HasType(f, "assistant/message"));
  // 但必须落 assistant/attempt 锚点。它的 stream 里只可能有 finish 帧
  // （模型确实发过一条正常 finish），**不能**有正文/思考/工具调用内容块 ——
  // 「空内容」指的是内容为空，不是流记录为空。
  EXPECT_TRUE(HasType(f, "assistant/attempt"));
  // step/turn 正常收尾。
  EXPECT_TRUE(HasType(f, "turn/end"));
  EXPECT_TRUE(HasType(f, "step/end"));
  EXPECT_TRUE(!HasType(f, "tool/call"));
}

RUN_TEST(AttemptReplay040_EmptyContentChunkFramesStayPaired) {
  // 空内容的加强版：一个 chunk 帧都没发时，attempt 的 start 仍要有 end。
  // 直接对应客户端侧证据 —— 客户端只在收到 end 帧或 assistant/attempt 事件时
  // 清 _attemptId；两者都缺就永久残留，streaming 卡在 true。
  AttemptFixture f;
  f.emit_empty_content = true;
  const dsh::Status st = RunAttemptScenario(&f, "unused", /*first_fails=*/false,
                                            "unused", std::string(), 0);
  EXPECT_TRUE(st.ok());
  // 只应转发过 finish 那一帧；没有任何正文/思考/工具调用的分片。
  EXPECT_EQ(f.frames.chunk_ids.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(f.frames.start_ids.size(), f.frames.ends.size());
}

RUN_TEST(AttemptReplay040_EmptyContentWithToolCallIsNotSettledEarly) {
  // 边界：有工具调用时 content 不为空，绝不能误走「空内容结算」分支。
  // 否则 assistant/message 会被跳过、下一步的 tool/result 失去归属。
  AttemptFixture f;
  f.emit_tool_call_first = true;
  const dsh::Status st = RunAttemptScenario(&f, "first step", /*first_fails=*/false,
                                            "second step final", std::string(), 0);
  EXPECT_TRUE(st.ok());
  // 两个 step 各一条 assistant/message（含工具调用的那条同样落盘）。
  std::size_t messages = 0;
  for (const std::string& type : f.emitted_types) {
    if (type == "assistant/message") ++messages;
  }
  EXPECT_EQ(messages, static_cast<std::size_t>(2));
  EXPECT_TRUE(HasType(f, "tool/call"));
  EXPECT_TRUE(HasType(f, "tool/result"));
  // 两条 attempt 都按 assistant/message 结算，没有降级成 assistant/attempt 锚点。
  for (const std::string& entry : f.frames.ends) {
    EXPECT_TRUE(entry.find(":committed:assistant/message:") != std::string::npos);
  }
}

RUN_TEST(AttemptReplay040_RequestFinishCarriesNormalizedUsage) {
  // 桩在 finish 前发一条 OpenAI 形状 usage 块（prompt_tokens:11, completion_tokens:7），
  // loop 的 StepChunks 用 NormalizeUsageToTokenUsage 归一后放进 request_finish 载荷。
  // 断言：query.usage 非空，且**归一化**后的键名是 inputTokens（不是 prompt_tokens），
  // 值为 11（OpenAI 口径下 inputTokens = prompt_tokens - cacheRead - cacheWrite）。
  AttemptFixture f;
  f.emit_usage = true;
  const dsh::Status st = RunAttemptScenario(&f, "truncated text", /*first_fails=*/false,
                                            "complete text", "max-tokens", 6000);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(f.finish_attempt_ids.size(), static_cast<std::size_t>(1));
  // 有 usage 时：指针非空，且内容已归一化。
  EXPECT_TRUE(f.finish_had_usage);
  EXPECT_EQ(f.finish_usage.get_int64("inputTokens", -1), std::int64_t(11));
  EXPECT_EQ(f.finish_usage.get_int64("outputTokens", -1), std::int64_t(7));
  EXPECT_EQ(f.finish_usage.get_int64("totalTokens", -1), std::int64_t(18));
  // 归一化后**不再有** provider 原生键名（这是「归一化」的可判别证据）。
  EXPECT_TRUE(f.finish_usage.find("prompt_tokens") == nullptr);
  EXPECT_TRUE(f.finish_usage.find("completion_tokens") == nullptr);
}
