// SPDX-License-Identifier: Apache-2.0
// tests/actioncards_projection_tests.cc -- actionCards 投影的 queued 折叠回归。
//
// 被测：dsh::actioncards::InitProjection / ApplyEvent（src/actioncards/projection.cc）。
//
// 为什么需要这组用例：本内核的 state.queued 并非上游原版字段（上游
// packages/experimental/action-cards/src/projection.ts 的 state 只有
// inheritedEventCount/offers/view/admittedTurn/pendingStatus，stateVersion 3），
// 是本内核为 queuedMessageLimit 限流补的（消费方 src/actioncards/kind.cc:173）。
// 既然是自补字段，折叠口径必须钉在测试里，否则「用户已经 steer 走了、却还被当成
// 队列满、拒发卡片」这类限流误判会悄悄回来。
//
// 事件契约（src/session/include/dsh/session/inbox.h:67-92）：
//   agent/inbox/spliced: {target, removedCount?, inserted?} -- 只影响 target 队列条目数；
//   agent/inbox/moved:   {from, to, messageId}，to 必须与 from 不同。

#include <cstdint>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

#include "dsh/actioncards/projection.h"
#include "dsh/core/json.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {  // 本 TU 私有 Str：放进 dsh_test 会被链接器跨 TU 合并成随机其一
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

namespace {
using dsh::Json;

Json Text(const char* s) { return Json(std::string(s)); }

/// 造一条信封 {type, seq, data}。
Json Event(const char* type, std::int64_t seq, Json data) {
  dsh::JsonObject o;
  o.emplace_back("type", Text(type));
  o.emplace_back("seq", Json(seq));
  o.emplace_back("data", std::move(data));
  return Json(std::move(o));
}

/// agent/inbox/spliced：{target, removedCount, inserted}；inserted 只关心长度。
Json SplicedEvent(std::int64_t seq, const char* target, std::int64_t removed_count,
                  std::int64_t inserted_count) {
  dsh::JsonArray inserted;
  for (std::int64_t i = 0; i < inserted_count; ++i) inserted.push_back(Text("m"));
  dsh::JsonObject d;
  d.emplace_back("target", Text(target));
  d.emplace_back("removedCount", Json(removed_count));
  d.emplace_back("inserted", Json(std::move(inserted)));
  return Event("agent/inbox/spliced", seq, Json(std::move(d)));
}

/// 同上但**不带** removedCount（键缺失按 0）。
Json SplicedNoRemovedEvent(std::int64_t seq, const char* target,
                           std::int64_t inserted_count) {
  dsh::JsonArray inserted;
  for (std::int64_t i = 0; i < inserted_count; ++i) inserted.push_back(Text("m"));
  dsh::JsonObject d;
  d.emplace_back("target", Text(target));
  d.emplace_back("inserted", Json(std::move(inserted)));
  return Event("agent/inbox/spliced", seq, Json(std::move(d)));
}

/// agent/inbox/moved：{from, to, messageId}；include_to=false 时不写 to 键。
Json MovedEvent(std::int64_t seq, const char* from, const char* to,
                bool include_to = true) {
  dsh::JsonObject d;
  d.emplace_back("from", Text(from));
  if (include_to) d.emplace_back("to", Text(to));
  d.emplace_back("messageId", Text("m-1"));
  return Event("agent/inbox/moved", seq, Json(std::move(d)));
}

std::int64_t FoldQueued(const std::vector<Json>& events) {
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  for (const Json& e : events) dsh::actioncards::ApplyEvent(&state, e);
  return state.queued;
}
}  // namespace

// ---------------- 初始态 ----------------

RUN_TEST(ActionCards_InitStartsWithZeroQueued) {
  // 初值（原版 init 的对应物）：空会话里没有任何待注入消息。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  EXPECT_EQ(state.queued, std::int64_t(0));
}

RUN_TEST(ActionCards_InheritedPrefixDoesNotAccumulate) {
  // fork 继承的前缀事件（seq < inheritedEventCount）不产生折叠效果（projection.ts:96）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(3);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 5));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(2, "next-turn", 0, 5));
  EXPECT_EQ(state.queued, std::int64_t(0));
}

// ---------------- 既有 spliced 行为（不许回归） ----------------

RUN_TEST(ActionCards_SplicedInsertsIntoNextTurn) {
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 2));
  EXPECT_EQ(state.queued, std::int64_t(2));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(2, "next-turn", 0, 3));
  EXPECT_EQ(state.queued, std::int64_t(5));
}

RUN_TEST(ActionCards_SplicedRemovesAndInserts) {
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 4));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(2, "next-turn", 1, 2));
  // 4 - 1 + 2 = 5
  EXPECT_EQ(state.queued, std::int64_t(5));
}

RUN_TEST(ActionCards_SplicedNeverGoesNegative) {
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 1));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(2, "next-turn", 3, 0));
  // Math.max(0, 1 - 3) = 0
  EXPECT_EQ(state.queued, std::int64_t(0));
}

RUN_TEST(ActionCards_SplicedMissingRemovedCountIsZero) {
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 2));
  dsh::actioncards::ApplyEvent(&state, SplicedNoRemovedEvent(2, "next-turn", 1));
  // removedCount 缺失按 0：2 + 1 = 3
  EXPECT_EQ(state.queued, std::int64_t(3));
}

RUN_TEST(ActionCards_SplicedOnNextStepDoesNotChangeQueued) {
  // 只有 target=next-turn 的 splice 才动 queued（projection.cc 的分支判据）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 2));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(2, "next-step", 0, 3));
  EXPECT_EQ(state.queued, std::int64_t(2));
}

// ---------------- moved：steer 的扣减 ----------------

RUN_TEST(ActionCards_MovedNextTurnToNextStepDecrements) {
  // 核心场景：用户 steer 一条 -> next-turn 少一条 -> queued-1。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 1));
  EXPECT_EQ(state.queued, std::int64_t(1));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-step"));
  EXPECT_EQ(state.queued, std::int64_t(0));
}

RUN_TEST(ActionCards_MovedDecrementNeverGoesNegative) {
  // queued 已经是 0 时再来一条 from=next-turn 的 moved：夹到 0，不能变负。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, MovedEvent(1, "next-turn", "next-step"));
  EXPECT_EQ(state.queued, std::int64_t(0));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-step"));
  EXPECT_EQ(state.queued, std::int64_t(0));
}

RUN_TEST(ActionCards_MovedToNextTurnIsNotADecrement) {
  // from=next-turn、to=next-turn：不是迁移（事件契约要求 to != from）。
  // 只看 from 的实现会在这里误扣 1，把队列算少 —— 本用例就是给它设的。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 2));
  EXPECT_EQ(state.queued, std::int64_t(2));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-turn"));
  EXPECT_EQ(state.queued, std::int64_t(2));
}

RUN_TEST(ActionCards_MovedWithMissingToIsNotADecrement) {
  // to 键缺失 = 非法事件，不扣。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 2));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-step", false));
  EXPECT_EQ(state.queued, std::int64_t(2));
}

RUN_TEST(ActionCards_MovedFromNextStepDoesNotTouchQueued) {
  // from=next-step：next-turn 条目数不变（不论 to 指向哪边）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 2));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-step", "next-turn"));
  EXPECT_EQ(state.queued, std::int64_t(2));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(3, "next-step", "next-step", false));
  EXPECT_EQ(state.queued, std::int64_t(2));
}

RUN_TEST(ActionCards_MovedMissingFromIsIgnored) {
  // from 也没有：整条 moved 不产生任何扣减（不缺字段也不误扣）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 3));
  dsh::JsonObject d;
  d.emplace_back("to", Text("next-step"));
  dsh::actioncards::ApplyEvent(&state,
      Event("agent/inbox/moved", 2, Json(std::move(d))));
  EXPECT_EQ(state.queued, std::int64_t(3));
}

// ---------------- moved 与 splice 组合 ----------------

RUN_TEST(ActionCards_MovedThenSpliceKeepsAccounting) {
  // 真实 steer 之后又插了新消息：3 条 -> steer 走 1 条（2）-> 再插 2 条（4）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 3));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-step"));
  EXPECT_EQ(state.queued, std::int64_t(2));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(3, "next-turn", 0, 2));
  EXPECT_EQ(state.queued, std::int64_t(4));
}

RUN_TEST(ActionCards_SpliceAfterMovedRemoveCountsCorrectly) {
  // steer 之后再删：3 - 1(steer) - 1(removed) + 0 = 1。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 3));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-step"));
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(3, "next-turn", 1, 0));
  EXPECT_EQ(state.queued, std::int64_t(1));
}

RUN_TEST(ActionCards_MixedMovedDirectionsKeepQueueAccurate) {
  // 一轮里既有真 steer（扣）、又有伪造的 to=next-turn（不扣）：最后应为 4-1=3。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 4));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-turn"));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(3, "next-turn", "next-step"));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(4, "next-step", "next-turn"));
  EXPECT_EQ(state.queued, std::int64_t(3));
}

RUN_TEST(ActionCards_QueuedDrivesTheLimitBoundary) {
  // 端到端语义：queued 的用途就是与 queuedMessageLimit 比（kind.cc:173）。
  // 这里只钉折叠侧：steer 之后计数真的降下来（不至于把用户永远挡在限流外）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  dsh::actioncards::ApplyEvent(&state, SplicedEvent(1, "next-turn", 0, 1));
  EXPECT_EQ(state.queued, std::int64_t(1));
  dsh::actioncards::ApplyEvent(&state, MovedEvent(2, "next-turn", "next-step"));
  EXPECT_EQ(state.queued, std::int64_t(0));
}
