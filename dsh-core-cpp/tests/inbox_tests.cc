// SPDX-License-Identifier: Apache-2.0
// tests/inbox_tests.cc -- 0.4.0-rc.1 inbox（agent/inbox/spliced）纯函数层验收。
//
// 被测：dsh::InboxApplyEvent / InboxWireView / InboxLocate / NormalizeInboxSplice /
//       InboxApplySplice（src/session/inbox.{h,cc}）。
// 对照上游 dsh-v0.4.0-rc.1 packages/core/agent-loop/src/inbox.ts：
//   * inboxProjectionDefinition.apply（:101-123）：spliced / step/start / turn/end / session/end-seed；
//   * wire.view = queues（:124-127）：{next-turn, next-step}；
//   * ReactLoopInbox.mutate（:280-317）：splice 归一化 + outcome:'canceled'。

#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/session/inbox.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {
template <typename T>
std::string Str(const T& v) { return std::to_string(v); }
std::string Str(const std::string& v) { return v; }
}  // namespace

using dsh_test::Register;

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { Register(#name, &name); }                      \
  } reg_##name;                                                   \
  void name()
#define EXPECT_TRUE(cond)                                         \
  dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  dsh_test::Expect((actual) == (expected), __FILE__, __LINE__,    \
                   #actual " == " #expected, Str(expected),       \
                   Str(actual))

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

Json Obj(std::initializer_list<std::pair<const char*, Json>> items) {
  JsonObject out;
  for (const auto& item : items) out.emplace_back(item.first, item.second);
  return Json(std::move(out));
}

Json Msg(const std::string& id, const std::string& text) {
  JsonArray content;
  content.push_back(Obj({{ "type", Json(std::string("text")) }, { "text", Json(text) }}));
  return Obj({{ "id", Json(id) },
              { "role", Json(std::string("user")) },
              { "content", Json(std::move(content)) },
              { "source", Obj({{ "kind", Json(std::string("user")) }}) }});
}

Json Splice(const char* target, std::int64_t start, std::int64_t removed_count,
            const JsonArray& inserted, const char* outcome = nullptr) {
  JsonObject data;
  data.emplace_back("target", Json(std::string(target)));
  data.emplace_back("start", Json(start));
  if (removed_count > 0) data.emplace_back("removedCount", Json(removed_count));
  data.emplace_back("inserted", Json(inserted));
  if (outcome != nullptr) data.emplace_back("outcome", Json(std::string(outcome)));
  return Json(std::move(data));
}

JsonArray One(const Json& message) {
  JsonArray out;
  out.push_back(message);
  return out;
}

Json TurnEnd(const char* kind) {
  return Obj({{ "turn", Json(static_cast<std::int64_t>(1)) },
              { "reason", Obj({{ "kind", Json(std::string(kind)) }}) }});
}

/// wire 视图里 next-turn / next-step 的消息 id 列表。
std::vector<std::string> QueueIds(const dsh::InboxState& state, bool next_turn) {
  std::vector<std::string> ids;
  const std::vector<Json>& queue = next_turn ? state.next_turn : state.next_step;
  for (const Json& m : queue) ids.push_back(dsh::InboxMessageId(m));
  return ids;
}

}  // namespace

// ---------------------------------------------------------------- 折叠

RUN_TEST(Inbox_AppendToNextTurnShowsInWireView) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "first");
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 0, One(m1))));
  EXPECT_EQ(state.next_turn.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::InboxMessageId(state.next_turn[0]), std::string("m1"));
  EXPECT_TRUE(state.next_step.empty());
  // wire.view = queues：{next-turn:[...], next-step:[...]}（claim 不进 wire）。
  const Json wire = dsh::InboxWireView(state);
  const Json* nt = wire.find("next-turn");
  const Json* ns = wire.find("next-step");
  EXPECT_TRUE(nt != nullptr && nt->is_array() && nt->array().size() == 1);
  EXPECT_TRUE(ns != nullptr && ns->is_array() && ns->array().empty());
  EXPECT_EQ(nt->array()[0].get_string("id"), std::string("m1"));
  EXPECT_TRUE(wire.find("claim") == nullptr);
}

RUN_TEST(Inbox_SpliceInsertsAtPositionAndNextStepOrder) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  const Json m2 = Msg("m2", "two");
  const Json m3 = Msg("m3", "three");
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 0, One(m1))));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 1, 0, One(m3))));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 1, 0, One(m2))));
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(3));
  EXPECT_EQ(QueueIds(state, true)[0], std::string("m1"));
  EXPECT_EQ(QueueIds(state, true)[1], std::string("m2"));
  EXPECT_EQ(QueueIds(state, true)[2], std::string("m3"));
  // 跨队列 id 必须唯一：m2 已在 next-turn，再插 next-step 会被拒；换一条新 id 才成功。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    Splice("next-step", 0, 0, One(m2))));
  const Json m4 = Msg("m4", "four");
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-step", 0, 0, One(m4))));
  EXPECT_EQ(QueueIds(state, false).size(), static_cast<std::size_t>(1));
  EXPECT_EQ(QueueIds(state, false)[0], std::string("m4"));
}

RUN_TEST(Inbox_ClaimMovesMessagesToClaimPendingAndStepStartClears) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  const Json m2 = Msg("m2", "two");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-step", 0, 0, One(m2)));
  // claim：next-step 全部 + next-turn 一条（原版 ReactLoopInbox.claim，无 outcome）。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-step", 0, 1, JsonArray())));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 1, JsonArray())));
  EXPECT_TRUE(state.next_turn.empty());
  EXPECT_TRUE(state.next_step.empty());
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(dsh::InboxMessageId(state.claim_pending[0]), std::string("m2"));
  EXPECT_EQ(dsh::InboxMessageId(state.claim_pending[1]), std::string("m1"));
  // step/start 清空 claim.pending（原版 :105-107）。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "step/start",
                                   Obj({{ "turn", Json(static_cast<std::int64_t>(1)) },
                                         { "step", Json(static_cast<std::int64_t>(1)) }})));
  EXPECT_TRUE(state.claim_pending.empty());
  EXPECT_TRUE(state.claim_interrupted.empty());
}

RUN_TEST(Inbox_CanceledRemovalDiscardsClaimedMessage) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  // claim 进 claim.pending。
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 1, JsonArray()));
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(1));
  // 同一条被重新入队后又被取消删除（outcome:'canceled'）：claim 里也要剔除。
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 1, JsonArray(), "canceled")));
  EXPECT_TRUE(state.next_turn.empty());
  EXPECT_TRUE(state.claim_pending.empty());
}

RUN_TEST(Inbox_ReplacementKeepsClaimOfSameId) {
  // replace（同 id 的 removedCount=1 + inserted 同 id）：原版 discarded 集合会删掉 inserted 的 id，
  // 所以 claim 里的同一条仍保留（不因 replace 被丢弃）。
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 1, JsonArray()));
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(1));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  const Json edited = Msg("m1", "edited");
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 1, One(edited), "canceled")));
  EXPECT_EQ(state.next_turn.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(state.next_turn[0].find("content")->array()[0].get_string("text"),
            std::string("edited"));
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::InboxMessageId(state.claim_pending[0]), std::string("m1"));
}

RUN_TEST(Inbox_TurnEndSettlesInterruptedClaim) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 1, JsonArray()));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "turn/end", TurnEnd("interrupted")));
  EXPECT_TRUE(state.claim_pending.empty());
  EXPECT_EQ(state.claim_interrupted.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::InboxMessageId(state.claim_interrupted[0]), std::string("m1"));
  // 下一次 completed 的 turn/end 清掉 interrupted（原版 :111）。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "turn/end", TurnEnd("completed")));
  EXPECT_TRUE(state.claim_interrupted.empty());
}

RUN_TEST(Inbox_TurnEndCompletedDoesNotKeepPendingClaim) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 1, JsonArray()));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "turn/end", TurnEnd("completed")));
  EXPECT_TRUE(state.claim_pending.empty());
  EXPECT_TRUE(state.claim_interrupted.empty());
}

RUN_TEST(Inbox_EndSeedClearsInheritedClaims) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 1, JsonArray()));
  // inherited !== true：不清。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "session/end-seed", Obj({{ "inherited", Json(false) }})));
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(1));
  // inherited === true：清空 claim（原版 :113-118：fork 不继承未开跑的 claim）。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "session/end-seed", Obj({{ "inherited", Json(true) }})));
  EXPECT_TRUE(state.claim_pending.empty());
  EXPECT_TRUE(state.claim_interrupted.empty());
}

RUN_TEST(Inbox_InvalidSpliceIsRejectedWithoutChangingState) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  // start 越界（length=1，start=2）
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    Splice("next-turn", 2, 0, One(Msg("m2", "two")))));
  // removedCount 越界（start=0, removedCount=2 > 1）
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    Splice("next-turn", 0, 2, JsonArray())));
  // 未知 target
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    Splice("next-bogus", 0, 0, One(Msg("m2", "two")))));
  // 跨队列 id 重复（m1 已在 next-turn，再插到 next-step）
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    Splice("next-step", 0, 0, One(m1))));
  // 状态保持原样
  EXPECT_EQ(state.next_turn.size(), static_cast<std::size_t>(1));
  EXPECT_TRUE(state.next_step.empty());
  EXPECT_EQ(dsh::InboxMessageId(state.next_turn[0]), std::string("m1"));
  // 缺 id 的 inserted 被拒
  JsonArray no_id;
  no_id.push_back(Obj({{ "role", Json(std::string("user")) }}));
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    Splice("next-turn", 1, 0, no_id)));
}

// ---------------------------------------------------------------- splice 归一化 + 查找

RUN_TEST(Inbox_NormalizeSpliceHandlesNegativeAndOutOfRange) {
  // 负 start 从尾算（-1 = 最后一个位置；-100 夹到 0）。
  dsh::InboxSpliceRange r = dsh::NormalizeInboxSplice(5, -1, 1);
  EXPECT_EQ(r.start, static_cast<std::size_t>(4));
  EXPECT_EQ(r.removed, static_cast<std::size_t>(1));
  r = dsh::NormalizeInboxSplice(5, -100, 1);
  EXPECT_EQ(r.start, static_cast<std::size_t>(0));
  EXPECT_EQ(r.removed, static_cast<std::size_t>(1));
  // 正 start 越界夹到 length；deleteCount 夹到 length - start。
  r = dsh::NormalizeInboxSplice(5, 99, 1);
  EXPECT_EQ(r.start, static_cast<std::size_t>(5));
  EXPECT_EQ(r.removed, static_cast<std::size_t>(0));
  r = dsh::NormalizeInboxSplice(5, 3, 99);
  EXPECT_EQ(r.start, static_cast<std::size_t>(3));
  EXPECT_EQ(r.removed, static_cast<std::size_t>(2));
  // 负 deleteCount 夹到 0。
  r = dsh::NormalizeInboxSplice(5, 2, -3);
  EXPECT_EQ(r.removed, static_cast<std::size_t>(0));
}

// ---- L9：agent/inbox/spliced 的 start / removedCount 数值范围校验 ----
//
// 旧实现在比较式里先做 `static_cast<std::int64_t>(double)` 再判等：日志里的
// start 若被写成 NaN / ±Inf / 超出 int64 可表示范围，这个转换是**未定义行为**。
// 现在必须先 finite / 范围 / 整值判定，任一不满足即判事件非法且**不改状态**。

/// 用「start 是 double」构造一条 splice 事件（可传 NaN/Inf，Json 都存得下）。
Json SpliceDoubleStart(const char* target, double start, const JsonArray& inserted) {
  JsonObject data;
  data.emplace_back("target", Json(std::string(target)));
  data.emplace_back("start", Json(start));
  data.emplace_back("inserted", Json(inserted));
  return Json(std::move(data));
}

/// 用「removedCount 是 double」构造一条 splice 事件。
Json SpliceDoubleRemoved(const char* target, std::int64_t start, double removed_count) {
  JsonObject data;
  data.emplace_back("target", Json(std::string(target)));
  data.emplace_back("start", Json(start));
  data.emplace_back("removedCount", Json(removed_count));
  data.emplace_back("inserted", JsonArray{});
  return Json(std::move(data));
}

RUN_TEST(Inbox_L9_NonFiniteStartIsRejectedWithoutChangingState) {
  // arr[0]=a, arr[1]=b：先放入一条，再喂一条 start=NaN 的 splice。
  dsh::InboxState state;
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 0, One(Msg("a", "A")))));
  const std::size_t before = state.next_turn.size();
  // NaN：旧实现里 NaN != 任何值，比较式可能放行也可能崩；现在必须判非法。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleStart("next-turn",
                                                      std::numeric_limits<double>::quiet_NaN(),
                                                      One(Msg("b", "B")))));
  EXPECT_EQ(state.next_turn.size(), before);
  // +Inf / -Inf：超出 int64 范围，同样必须判非法（转换前拦下）。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleStart("next-turn",
                                                      std::numeric_limits<double>::infinity(),
                                                      One(Msg("c", "C")))));
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleStart("next-turn",
                                                      -std::numeric_limits<double>::infinity(),
                                                      One(Msg("d", "D")))));
  EXPECT_EQ(state.next_turn.size(), before);
}

RUN_TEST(Inbox_L9_OutOfInt64RangeStartIsRejected) {
  dsh::InboxState state;
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 0, One(Msg("a", "A")))));
  const std::size_t before = state.next_turn.size();
  // 1e30 远大于 int64 max：旧实现的转换是 UB，现在必须判非法。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleStart("next-turn", 1e30,
                                                      One(Msg("b", "B")))));
  EXPECT_EQ(state.next_turn.size(), before);
}

RUN_TEST(Inbox_L9_FractionalStartAndRemovedCountAreRejected) {
  // 1.5 不是整数：判非法（旧的 `!= 转换后回代` 对 1.5 恰好也能拦住，
  // 但新实现是显式的 std::floor 判断，不依赖 UB 的行为）。
  dsh::InboxState state;
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 0, One(Msg("a", "A")))));
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleStart("next-turn", 1.5,
                                                      One(Msg("b", "B")))));
  // removedCount = NaN / Inf 同样拦下，且队列保持不变。
  const std::size_t before = state.next_turn.size();
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleRemoved("next-turn", 0,
                                                        std::numeric_limits<double>::quiet_NaN())));
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleRemoved("next-turn", 0,
                                                        std::numeric_limits<double>::infinity())));
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                    SpliceDoubleRemoved("next-turn", 0, 1e30)));
  EXPECT_EQ(state.next_turn.size(), before);
}

RUN_TEST(Inbox_L9_ValidIntegerDoubleStillApplies) {
  // 回归：合法的整值 double（JSON 里 2.0）必须照常生效，不能被新校验误杀。
  dsh::InboxState state;
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   Splice("next-turn", 0, 0, One(Msg("a", "A")))));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                   SpliceDoubleStart("next-turn", 1.0, One(Msg("b", "B")))));
  EXPECT_EQ(state.next_turn.size(), static_cast<std::size_t>(2));
}
// ---- agent/inbox/moved：单条事件的原子队列迁移（L2 跨进程原子性）----
//
// 一次事件同时改两个队列：崩溃在事件落盘前 = 无变化，落盘后 = 完整迁移。
// 这两条用例覆盖「迁移成功 / 幂等 / 坏数据 / 旧日志兼容」四种情形。

Json Move(const char* from, const char* to, const char* message_id) {
  JsonObject data;
  data.emplace_back("from", Json(std::string(from)));
  data.emplace_back("to", Json(std::string(to)));
  data.emplace_back("messageId", Json(std::string(message_id)));
  return Json(std::move(data));
}

RUN_TEST(Inbox_MoveTransfersItemAtomicallyAcrossQueues) {
  // next-turn 里放 m1、m2；把 m1 迁移到 next-step。
  dsh::InboxState state;
  {
    JsonArray ins;
    ins.push_back(Msg("m1", "A"));
    ins.push_back(Msg("m2", "B"));
    EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                     Splice("next-turn", 0, 0, ins)));
  }
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(2));
  EXPECT_EQ(QueueIds(state, false).size(), static_cast<std::size_t>(0));

  // 一条 moved 事件：m1 从 next-turn 到 next-step。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                   Move("next-turn", "next-step", "m1")));
  // 源队列只剩 m2（顺序保持）；目标队列恰好一条 m1。
  {
    const std::vector<std::string> turn = QueueIds(state, true);
    const std::vector<std::string> step = QueueIds(state, false);
    EXPECT_EQ(turn.size(), static_cast<std::size_t>(1));
    EXPECT_EQ(turn.empty() ? std::string() : turn[0], std::string("m2"));
    EXPECT_EQ(step.size(), static_cast<std::size_t>(1));
    EXPECT_EQ(step.empty() ? std::string() : step[0], std::string("m1"));
  }
  // 跨队列 id 唯一仍成立（各一份，总量不变）。
  EXPECT_EQ(QueueIds(state, true).size() + QueueIds(state, false).size(),
            static_cast<std::size_t>(2));
}

RUN_TEST(Inbox_MoveReplayIsIdempotent) {
  // 同一条 moved 事件回放两次：第二次源队列里已没有该 id -> 幂等 no-op，不破坏状态。
  dsh::InboxState state;
  {
    JsonArray ins;
    ins.push_back(Msg("m1", "A"));
    EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                     Splice("next-turn", 0, 0, ins)));
  }
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                   Move("next-turn", "next-step", "m1")));
  const std::size_t turn_after_first = state.next_turn.size();
  const std::size_t step_after_first = state.next_step.size();
  // 第二次回放：返回 true（幂等，不判坏日志），状态不变。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                   Move("next-turn", "next-step", "m1")));
  EXPECT_EQ(state.next_turn.size(), turn_after_first);
  EXPECT_EQ(state.next_step.size(), step_after_first);
}

RUN_TEST(Inbox_MoveRejectsMalformedDataWithoutChangingState) {
  dsh::InboxState state;
  {
    JsonArray ins;
    ins.push_back(Msg("m1", "A"));
    EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                     Splice("next-turn", 0, 0, ins)));
  }
  const std::size_t turn_before = state.next_turn.size();
  const std::size_t step_before = state.next_step.size();
  // 同队列迁移（from == to）：坏数据。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                    Move("next-turn", "next-turn", "m1")));
  // 未知队列名。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                    Move("next-turn", "next-bogus", "m1")));
  // 空 messageId。
  EXPECT_TRUE(!dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                    Move("next-turn", "next-step", "")));
  EXPECT_EQ(state.next_turn.size(), turn_before);
  EXPECT_EQ(state.next_step.size(), step_before);
}

RUN_TEST(Inbox_MoveOnEmptyOrMissingIdIsNoOp) {
  // 源队列里没有这个 id（例如已被 claim 领走）：幂等 no-op，不算坏日志。
  dsh::InboxState state;
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                   Move("next-turn", "next-step", "ghost")));
  EXPECT_EQ(state.next_turn.size(), static_cast<std::size_t>(0));
  EXPECT_EQ(state.next_step.size(), static_cast<std::size_t>(0));
}

RUN_TEST(Inbox_MoveMissingIdInNonEmptyQueueIsNoOpAndKeepsState) {
  // 「找不到源 id」是**无条件** no-op：源队列非空、但里面没有这个 id 时也一样。
  //
  // 这条覆盖的是**损坏日志**那一类：前面的 splice 事件丢了/被篡改，导致 id 根本
  // 不在队列里。此时必须**跳过该事件**（返回 true 不改状态），而不是判坏日志 ——
  // 判非法会让整个会话的重放失败，而漏搬一条最多是「它没被搬过去」，状态仍自洽。
  dsh::InboxState state;
  {
    JsonArray ins;
    ins.push_back(Msg("m1", "A"));
    ins.push_back(Msg("m2", "B"));
    EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                     Splice("next-turn", 0, 0, ins)));
  }
  {
    JsonArray ins;
    ins.push_back(Msg("n1", "C"));
    EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                     Splice("next-step", 0, 0, ins)));
  }
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(2));
  EXPECT_EQ(QueueIds(state, false).size(), static_cast<std::size_t>(1));

  // m9 根本不存在：no-op，两个队列一条都不动。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                   Move("next-turn", "next-step", "m9")));
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(2));
  EXPECT_EQ(QueueIds(state, false).size(), static_cast<std::size_t>(1));
  EXPECT_EQ(QueueIds(state, false)[0], std::string("n1"));

  // 反向也一样（next-step 里没有就从 next-step 找，找不到同样 no-op）。
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/moved",
                                   Move("next-step", "next-turn", "m1")));
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(2));
  EXPECT_EQ(QueueIds(state, false).size(), static_cast<std::size_t>(1));
}

RUN_TEST(Inbox_OldLogWithoutMoveStillReplays) {
  // 兼容性：旧日志只有 spliced / step-start / turn-end 等，没有 moved。
  // 回放结果必须与「从未见过 moved」完全一致。
  dsh::InboxState state;
  {
    JsonArray ins;
    ins.push_back(Msg("m1", "A"));
    EXPECT_TRUE(dsh::InboxApplyEvent(&state, "agent/inbox/spliced",
                                     Splice("next-turn", 0, 0, ins)));
  }
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "step/start", Obj({})));
  EXPECT_TRUE(dsh::InboxApplyEvent(&state, "turn/end", TurnEnd("completed")));
  // 旧语义下 m1 仍在 next-turn（没有任何迁移发生）。
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(1));
  EXPECT_EQ(QueueIds(state, false).size(), static_cast<std::size_t>(0));
}
RUN_TEST(Inbox_LocateFindsAcrossBothQueues) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  const Json m2 = Msg("m2", "two");
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-turn", 0, 0, One(m1)));
  dsh::InboxApplyEvent(&state, "agent/inbox/spliced", Splice("next-step", 0, 0, One(m2)));
  std::string target;
  std::size_t index = 99;
  EXPECT_TRUE(dsh::InboxLocate(state, "m1", &target, &index));
  EXPECT_EQ(target, std::string("next-turn"));
  EXPECT_EQ(index, static_cast<std::size_t>(0));
  EXPECT_TRUE(dsh::InboxLocate(state, "m2", &target, &index));
  EXPECT_EQ(target, std::string("next-step"));
  EXPECT_EQ(index, static_cast<std::size_t>(0));
  EXPECT_TRUE(!dsh::InboxLocate(state, "missing", &target, &index));
}

RUN_TEST(Inbox_ApplySpliceMutationsMatchPublicFacade) {
  dsh::InboxState state;
  const Json m1 = Msg("m1", "one");
  const Json m2 = Msg("m2", "two");
  std::vector<Json> removed;
  // append（discard_removed=true，无删除）
  EXPECT_TRUE(dsh::InboxApplySplice(&state, "next-turn", 0, 0, {m1}, true, &removed));
  EXPECT_TRUE(removed.empty());
  // append 到末尾（start = length）
  EXPECT_TRUE(dsh::InboxApplySplice(&state, "next-turn", 1, 0, {m2}, true, &removed));
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(2));
  // remove m1（discard_removed=true → outcome canceled；removed 不进 claim）
  EXPECT_TRUE(dsh::InboxApplySplice(&state, "next-turn", 0, 1, {}, true, &removed));
  EXPECT_EQ(removed.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::InboxMessageId(removed[0]), std::string("m1"));
  EXPECT_TRUE(state.claim_pending.empty());
  EXPECT_EQ(QueueIds(state, true).size(), static_cast<std::size_t>(1));
  EXPECT_EQ(QueueIds(state, true)[0], std::string("m2"));
  // claim（discard_removed=false → removed 进 claim.pending）
  EXPECT_TRUE(dsh::InboxApplySplice(&state, "next-turn", 0, 1, {}, false, &removed));
  EXPECT_TRUE(state.next_turn.empty());
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::InboxMessageId(state.claim_pending[0]), std::string("m2"));
  // 空操作（删 0 插 0）不改状态
  EXPECT_TRUE(dsh::InboxApplySplice(&state, "next-turn", 0, 0, {}, true, &removed));
  EXPECT_EQ(state.claim_pending.size(), static_cast<std::size_t>(1));
}