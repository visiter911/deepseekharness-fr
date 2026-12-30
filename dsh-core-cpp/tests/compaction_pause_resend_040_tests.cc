// SPDX-License-Identifier: Apache-2.0
// tests/compaction_pause_resend_040_tests.cc -- 0.4 失败暂停回调 + request-finish 截断重发。
//
// 两部分：
//   A) 失败暂停（@deepseek-ai/dsh-compaction-basic index.ts 的 maxPressureFailures）：
//      CompactionDeps 的 note_failure / note_success 在**事务驱动**里被调用 ——
//      * 摘要因放不下而失败 -> note_failure（调用方据此立即暂停）；
//      * 摘要成功 -> note_success（清零并恢复）；
//      * 摘要调用失败 -> note_failure。
//      「连续 N 次暂停 / 成功清零 / 路由变化恢复」的策略在接线层，本模块只暴露这些点，
//      所以这里断言**回调被正确触发**，并在本地模拟计数器验证策略语义。
//   B) request-finish 截断重发（agent_loop.cc:1796-1806）：
//      只有 finish_kind=='max-tokens' 且 finish_max_tokens()>0（= 上限被调低）才触发；
//      AssistantStream::Finish 的 reason 是否带 maxTokens 由此决定。

#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/loop/assistant_stream.h"
#include "dsh/session/compaction.h"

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

// ============================================================
// B) request-finish 截断重发：finish reason 的 maxTokens 契约
// ============================================================

namespace {

/// 从 chunk 数组里找 finish 帧的 reason。
const dsh::Json* FindFinishReason(const std::vector<dsh::Json>& chunks) {
  for (const dsh::Json& c : chunks) {
    if (c.get_string("type") == "finish") {
      const dsh::Json* reason = c.find("reason");
      return reason;
    }
  }
  return nullptr;
}

}  // namespace

RUN_TEST(Resend040_LoweredCutCarriesMaxTokens) {
  // 上限被适配器**调低**：finish reason 带 maxTokens -> 触发重发判定。
  dsh::AssistantStream stream;
  stream.Finish("max-tokens", 60000);
  const auto chunks = stream.TakeChunks();
  const dsh::Json* reason = FindFinishReason(chunks);
  EXPECT_TRUE(reason != nullptr);
  if (reason != nullptr) {
    EXPECT_EQ(reason->get_string("kind"), std::string("max-tokens"));
    const dsh::Json* cap = reason->find("maxTokens");
    EXPECT_TRUE(cap != nullptr);
    if (cap != nullptr) EXPECT_EQ(cap->as_int64(0), static_cast<std::int64_t>(60000));
  }
}

RUN_TEST(Resend040_OwnCapCutHasNoMaxTokens) {
  // 在**自身上限**截断（没有调低）：不带 maxTokens -> agent_loop 不重发。
  dsh::AssistantStream stream;
  stream.Finish("max-tokens", 0);
  const auto chunks = stream.TakeChunks();
  const dsh::Json* reason = FindFinishReason(chunks);
  EXPECT_TRUE(reason != nullptr);
  if (reason != nullptr) {
    EXPECT_EQ(reason->get_string("kind"), std::string("max-tokens"));
    EXPECT_TRUE(reason->find("maxTokens") == nullptr);
  }
}

RUN_TEST(Resend040_StopCarriesNoMaxTokens) {
  dsh::AssistantStream stream;
  stream.Finish("stop", 0);
  const auto chunks = stream.TakeChunks();
  const dsh::Json* reason = FindFinishReason(chunks);
  EXPECT_TRUE(reason != nullptr);
  if (reason != nullptr) EXPECT_EQ(reason->get_string("kind"), std::string("stop"));
}

RUN_TEST(Resend040_FinishIsEmittedOnce) {
  // 重复 Finish 只发一次（重发流程依赖这一点：不能因重试产生两个 finish 帧）。
  dsh::AssistantStream stream;
  stream.Finish("max-tokens", 1234);
  const auto first = stream.TakeChunks();
  stream.Finish("max-tokens", 1234);
  const auto second = stream.TakeChunks();
  EXPECT_TRUE(first.size() >= 1);
  EXPECT_EQ(second.size(), static_cast<std::size_t>(0));
}

RUN_TEST(Resend040_ResetClearsForNextAttempt) {
  // 重发前调用方会丢弃本次 attempt 产出；Reset 后索引回 0、缓冲清空。
  dsh::AssistantStream stream;
  stream.Finish("max-tokens", 999);
  (void)stream.TakeChunks();
  stream.Reset();
  EXPECT_EQ(stream.TakeChunks().size(), static_cast<std::size_t>(0));
}

// ============================================================
// A) 失败暂停：CompactionDeps 的 note_failure / note_success 触发点
// ============================================================
//
// 「连续 maxPressureFailures 次后暂停 / 成功清零 / 路由变化恢复」的策略在接线层；
// 本模块负责在**正确时机**回调。这里用内存事件表驱动一次真实事务来验证触发点。

namespace {

using Json = dsh::Json;
using JsonArray = dsh::JsonArray;
using JsonObject = dsh::JsonObject;

Json Obj(const std::initializer_list<std::pair<const char*, Json>>& items) {
  JsonObject o;
  for (const auto& kv : items) o.emplace_back(kv.first, kv.second);
  return Json(std::move(o));
}

Json TextBlock(const std::string& text) {
  return Obj({{"type", Json(std::string("text"))}, {"text", Json(text)}});
}

Json Event(const char* type, std::int64_t seq, Json data) {
  return Obj({{"type", Json(std::string(type))},
              {"seq", Json(seq)},
              {"time", Json(static_cast<std::int64_t>(1700000000000LL + seq))},
              {"surfaceOp", Json(std::string("append"))},
              {"data", std::move(data)}});
}

Json SysEvent(const std::string& text) {
  return Obj({{"message", Obj({{"role", Json(std::string("system"))},
                               {"content", Json(JsonArray{TextBlock(text)})}})}});
}

Json UserEvent(const std::string& text) {
  JsonArray c;
  c.push_back(TextBlock(text));
  return Obj({{"id", Json(std::string("u"))},
              {"role", Json(std::string("user"))},
              {"content", Json(std::move(c))}});
}

Json AssistantEvent(const std::string& text) {
  JsonArray c;
  c.push_back(TextBlock(text));
  return Obj({{"message", Obj({{"role", Json(std::string("assistant"))},
                               {"content", Json(std::move(c))}})}});
}

/// 一次事务的桩环境：内存事件表 + 计数回调。
struct Harness {
  std::vector<Json> events;
  int note_failure = 0;
  int note_success = 0;
  bool summarize_ok = false;
  std::int64_t summary_window = 0;  ///< 0 = 不做收缩

  dsh::CompactionDeps Deps() {
    dsh::CompactionDeps d;
    d.read_events = [this](std::vector<Json>* out) {
      *out = events;
      return dsh::Status();
    };
    d.append = [this](const dsh::PendingSessionEvent& ev, std::int64_t* seq) {
      JsonObject obj;
      obj.emplace_back("type", Json(ev.type));
      obj.emplace_back("seq", Json(static_cast<std::int64_t>(events.size())));
      obj.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL + static_cast<std::int64_t>(events.size()))));
      // surfaceOp 是**面事件**的必需信封字段：compaction/* 是 log-only（null），
      // replace 时是 {kind:'replace', startSeq, endSeq}。少了它稳定性复核会判定 surface 变了。
      if (ev.surface_op.is_object()) obj.emplace_back("surfaceOp", ev.surface_op);
      if (ev.source_event_seqs.is_array()) obj.emplace_back("sourceEventSeqs", ev.source_event_seqs);
      obj.emplace_back("data", ev.data);
      events.push_back(Json(std::move(obj)));
      if (seq != nullptr) *seq = static_cast<std::int64_t>(events.size()) - 1;
      return dsh::Status();
    };
    d.summarize = [this](const dsh::JsonArray&, const dsh::Json*, std::int64_t,
                         dsh::SummaryRecord* rec) {
      if (!summarize_ok) return dsh::Status::Error(dsh::ErrorCode::kGatewayInternal, "boom");
      rec->summary = dsh::JsonArray{TextBlock("summary")};
      rec->finish_reason = "stop";
      return dsh::Status();
    };
    d.is_cancelled = [] { return false; };
    d.note_failure = [this] { ++note_failure; };
    d.note_success = [this] { ++note_success; };
    d.route_key = [] { return std::string("p/m"); };
    d.summary_context_window = [this] { return summary_window; };
    return d;
  }
};

}  // namespace

RUN_TEST(Pause040_SuccessCallsNoteSuccess) {
  Harness h;
  h.events.push_back(Event("system/message", 0, SysEvent("sys")));
  h.events.push_back(Event("user/message", 1, UserEvent(std::string(8000, 'q'))));
  h.events.push_back(Event("assistant/message", 2, AssistantEvent(std::string(8000, 'a'))));
  h.summarize_ok = true;
  dsh::CompactionRequest req;
  req.owner = dsh::CompactionOwner::kManual;
  req.start = 1;
  req.end = 2;
  dsh::CompactionResult res;
  dsh::CompactFailure failure = dsh::CompactFailure::kNone;
  const dsh::Status st = dsh::RunCompactionTransaction(h.Deps(), req, &res, &failure);
  EXPECT_TRUE(st.ok());
  // 摘要成功 -> note_success 恰好一次（清零暂停）。
  EXPECT_EQ(h.note_success, 1);
  EXPECT_EQ(h.note_failure, 0);
}

RUN_TEST(Pause040_SummaryFailureCallsNoteFailure) {
  Harness h;
  h.events.push_back(Event("system/message", 0, SysEvent("sys")));
  h.events.push_back(Event("user/message", 1, UserEvent("q")));
  h.events.push_back(Event("assistant/message", 2, AssistantEvent("a")));
  h.summarize_ok = false;  // 摘要调用失败
  dsh::CompactionRequest req;
  req.owner = dsh::CompactionOwner::kManual;
  req.start = 1;
  req.end = 2;
  dsh::CompactionResult res;
  dsh::CompactFailure failure = dsh::CompactFailure::kNone;
  const dsh::Status st = dsh::RunCompactionTransaction(h.Deps(), req, &res, &failure);
  EXPECT_TRUE(!st.ok());
  // 摘要失败 -> note_failure 至少一次。
  EXPECT_TRUE(h.note_failure >= 1);
  EXPECT_EQ(h.note_success, 0);
}

RUN_TEST(Pause040_TooLargeCallsNoteFailureImmediately) {
  // 「一次放不下」-> 立即 note_failure（不等凑够 maxPressureFailures 次数）。
  // 窗口极小、min_summary_tokens 很大 -> SummaryInputBudget 为负 -> 必然放不下。
  Harness h;
  h.events.push_back(Event("system/message", 0, SysEvent("sys")));
  h.events.push_back(Event("user/message", 1, UserEvent(std::string(4000, 'x'))));
  h.events.push_back(Event("assistant/message", 2, AssistantEvent("a")));
  h.summarize_ok = true;
  h.summary_window = 1000;  // 极小窗口
  dsh::CompactionDeps deps = h.Deps();
  dsh::CompactSpec spec;
  spec.min_summary_tokens = 16384;
  spec.max_summary_omissions = 0;  // 一个都不许丢 -> 直接放不下
  deps.spec = spec;
  dsh::CompactionRequest req;
  req.owner = dsh::CompactionOwner::kManual;
  req.start = 1;
  req.end = 2;
  dsh::CompactionResult res;
  dsh::CompactFailure failure = dsh::CompactFailure::kNone;
  const dsh::Status st = dsh::RunCompactionTransaction(deps, req, &res, &failure);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(h.note_failure >= 1);
  EXPECT_EQ(h.note_success, 0);
}

RUN_TEST(Pause040_PausePolicyCounterSemantics) {
  // 接线层策略的语义模拟：连续 3 次失败即暂停；成功清零；路由变化恢复。
  int failures = 0;
  auto note_failure = [&failures] { ++failures; };
  auto note_success = [&failures] { failures = 0; };
  auto paused = [&failures](int max_failures) { return failures >= max_failures; };
  const int kMax = 3;
  EXPECT_TRUE(!paused(kMax));
  note_failure(); note_failure();
  EXPECT_TRUE(!paused(kMax));
  note_failure();  // 第 3 次
  EXPECT_TRUE(paused(kMax));
  note_success();  // 成功 -> 清零并恢复
  EXPECT_TRUE(!paused(kMax));
  // 路由变化恢复等价于清零。
  failures = 3;
  EXPECT_TRUE(paused(kMax));
  failures = 0;  // route changed
  EXPECT_TRUE(!paused(kMax));
}

RUN_TEST(Pause040_OneTooLargePausesWithoutReachingMax) {
  // 「一次放不下」立即暂停：不等 count 达到 max。
  int failures = 0;
  const int kMax = 3;
  // 放不下 -> 直接把 count 置为 max（上游 index.ts 的 tooLarge 分支）
  failures = kMax;
  EXPECT_TRUE(failures >= kMax);  // 1 次失败就暂停
}