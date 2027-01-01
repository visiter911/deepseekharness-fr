// SPDX-License-Identifier: Apache-2.0
// src/session/inbox.cc —— 0.4 rc.1 agent inbox 纯函数层（见头文件注释）。
#include "dsh/session/inbox.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace dsh {

std::string InboxMessageId(const Json& message) {
  if (!message.is_object()) return std::string();
  const Json* id = message.find("id");
  if (id == nullptr || !id->is_string()) return std::string();
  return id->as_string();
}

InboxSpliceRange NormalizeInboxSplice(std::size_t length, std::int64_t start,
                                      std::int64_t delete_count) {
  InboxSpliceRange out;
  const std::int64_t len = static_cast<std::int64_t>(length);
  const std::int64_t actual_start = start < 0 ? std::max<std::int64_t>(len + start, 0)
                                              : std::min<std::int64_t>(start, len);
  const std::int64_t actual_delete =
      std::min<std::int64_t>(std::max<std::int64_t>(delete_count, 0), len - actual_start);
  out.start = static_cast<std::size_t>(actual_start);
  out.removed = static_cast<std::size_t>(actual_delete);
  return out;
}

bool InboxApplySplice(InboxState* state, const std::string& target, std::int64_t start,
                      std::int64_t delete_count, const std::vector<Json>& inserted,
                      bool discard_removed, std::vector<Json>* removed) {
  if (state == nullptr) return false;
  if (target != "next-turn" && target != "next-step") return false;
  const std::vector<Json>& queue = target == "next-turn" ? state->next_turn : state->next_step;
  const InboxSpliceRange range = NormalizeInboxSplice(queue.size(), start, delete_count);
  if (range.removed == 0 && inserted.empty()) {
    if (removed != nullptr) removed->clear();
    return true;
  }
  InboxState next = *state;
  std::vector<Json>* q = target == "next-turn" ? &next.next_turn : &next.next_step;
  std::vector<Json> taken;
  taken.reserve(range.removed);
  for (std::size_t i = 0; i < range.removed; ++i) taken.push_back((*q)[range.start + i]);
  q->erase(q->begin() + static_cast<std::ptrdiff_t>(range.start),
           q->begin() + static_cast<std::ptrdiff_t>(range.start + range.removed));
  q->insert(q->begin() + static_cast<std::ptrdiff_t>(range.start), inserted.begin(), inserted.end());
  // 跨队列 id 唯一（原版 spliceQueue 的检查）。
  std::set<std::string> ids;
  for (const std::vector<Json>* list : {&next.next_turn, &next.next_step}) {
    for (const Json& m : *list) {
      const std::string id = InboxMessageId(m);
      if (id.empty()) return false;
      if (!ids.insert(id).second) return false;
    }
  }
  if (!taken.empty()) {
    if (discard_removed) {
      // outcome:'canceled'（原版 foldInboxSplice:79-82）：被删掉的 id 从 claim 里剔除；
      // inserted 里重新出现的 id 不算丢弃。
      std::set<std::string> discarded;
      for (const Json& m : taken) discarded.insert(InboxMessageId(m));
      for (const Json& m : inserted) discarded.erase(InboxMessageId(m));
      auto keep = [&discarded](const Json& m) { return discarded.count(InboxMessageId(m)) == 0; };
      std::vector<Json> keep_pending;
      std::vector<Json> keep_interrupted;
      for (const Json& m : next.claim_pending) if (keep(m)) keep_pending.push_back(m);
      for (const Json& m : next.claim_interrupted) if (keep(m)) keep_interrupted.push_back(m);
      next.claim_pending = std::move(keep_pending);
      next.claim_interrupted = std::move(keep_interrupted);
    } else {
      // 无 outcome 的移除（claim）：removed 记进 claim.pending（原版 :74-77）。
      for (const Json& m : taken) next.claim_pending.push_back(m);
    }
  }
  *state = std::move(next);
  if (removed != nullptr) *removed = std::move(taken);
  return true;
}

bool InboxValidateMove(const Json& data, std::string* from, std::string* to,
                       std::string* message_id) {
  if (!data.is_object()) return false;
  const std::string f = data.get_string("from");
  const std::string t = data.get_string("to");
  const std::string id = data.get_string("messageId");
  if (f != "next-turn" && f != "next-step") return false;
  if (t != "next-turn" && t != "next-step") return false;
  if (f == t) return false;  // 同队列「迁移」是坏数据，不要当成功。
  if (id.empty()) return false;
  if (from != nullptr) *from = f;
  if (to != nullptr) *to = t;
  if (message_id != nullptr) *message_id = id;
  return true;
}

bool InboxApplyMove(InboxState* state, const Json& data) {
  if (state == nullptr) return false;
  std::string from;
  std::string to;
  std::string message_id;
  if (!InboxValidateMove(data, &from, &to, &message_id)) return false;

  const std::vector<Json>& src = from == "next-turn" ? state->next_turn : state->next_step;
  // 按 id 精确查找（不用日志里的 index：回放期间 claimed/被删的条目会让下标漂移）。
  std::size_t index = 0;
  bool found = false;
  for (std::size_t i = 0; i < src.size(); ++i) {
    if (InboxMessageId(src[i]) == message_id) {
      index = i;
      found = true;
      break;
    }
  }
  if (!found) {
    // 幂等：这条已经不在源队列（被 claim 领走、或重复回放同一条 moved）。
    // 不改状态、不算坏日志 —— 原版 agent.steer 对「已不在队列」同样是 no-op。
    return true;
  }

  InboxState next = *state;
  std::vector<Json>& src_q = from == "next-turn" ? next.next_turn : next.next_step;
  std::vector<Json>& dst_q = to == "next-turn" ? next.next_turn : next.next_step;
  Json moved = src_q[index];
  src_q.erase(src_q.begin() + static_cast<std::ptrdiff_t>(index));
  // 迁移是「移除 + 追加到队尾」（原版 agent.steer 的 append 语义）。
  dst_q.push_back(std::move(moved));

  // 迁移只搬运同一条消息，总量不变；仍复核一次跨队列 id 唯一（防御坏数据）。
  std::set<std::string> ids;
  for (const std::vector<Json>* list : {&next.next_turn, &next.next_step}) {
    for (const Json& m : *list) {
      const std::string id = InboxMessageId(m);
      if (id.empty()) return false;
      if (!ids.insert(id).second) return false;
    }
  }
  *state = std::move(next);
  return true;
}

bool InboxApplyEvent(InboxState* state, const std::string& type, const Json& data) {
  if (state == nullptr) return false;
  if (type == "agent/inbox/moved") {
    return InboxApplyMove(state, data);
  }
  if (type == "agent/inbox/spliced") {
    if (!data.is_object()) return false;
    const std::string target = data.get_string("target");
    if (target != "next-turn" && target != "next-step") return false;
    const std::vector<Json>& queue = target == "next-turn" ? state->next_turn : state->next_step;
    const std::size_t length = queue.size();
    const Json* start_value = data.find("start");
    if (start_value == nullptr || !start_value->is_number()) return false;
    const double start_double = start_value->as_double(0);
    // L9：**先判值域再转换**。旧写法把 double→int64 的转换放在比较之前：日志里
    // `start` 若被写成 NaN / ±Inf / 1e30 这类超出 int64 可表示范围的值，这个转换
    // 是**未定义行为**（UB）。现在先用 std::isfinite + int64 范围 + 整值判断，
    // 任一不满足即判该事件非法（不改状态）。
    if (!std::isfinite(start_double) || start_double < 0.0 ||
        start_double > static_cast<double>(std::numeric_limits<std::int64_t>::max())) {
      return false;
    }
    if (start_double != std::floor(start_double)) {
      return false;
    }
    const std::int64_t start = static_cast<std::int64_t>(start_double);
    if (start < 0 || static_cast<std::size_t>(start) > length) return false;
    std::int64_t removed_count = 0;
    if (const Json* rc = data.find("removedCount"); rc != nullptr && !rc->is_null()) {
      if (!rc->is_number()) return false;
      const double removed_double = rc->as_double(0);
      // L9：同上 —— 先把转换的条件（finite / 范围 / 整值）判清再赋值。
      if (!std::isfinite(removed_double) || removed_double < 0.0 ||
          removed_double > static_cast<double>(std::numeric_limits<std::int64_t>::max())) {
        return false;
      }
      if (removed_double != std::floor(removed_double)) {
        return false;
      }
      removed_count = static_cast<std::int64_t>(removed_double);
    }
    if (static_cast<std::size_t>(removed_count) > length - static_cast<std::size_t>(start)) return false;
    std::vector<Json> inserted;
    if (const Json* raw_inserted = data.find("inserted"); raw_inserted != nullptr) {
      if (!raw_inserted->is_array()) return false;
      for (const Json& message : raw_inserted->array()) {
        if (!message.is_object() || InboxMessageId(message).empty()) return false;
        inserted.push_back(message);
      }
    }
    const bool canceled = data.get_string("outcome") == "canceled";
    return InboxApplySplice(state, target, start, removed_count, inserted, canceled, nullptr);
  }
  if (type == "step/start") {
    state->claim_pending.clear();
    return true;
  }
  if (type == "turn/end") {
    const Json* reason = data.find("reason");
    const std::string kind =
        (reason != nullptr && reason->is_object()) ? reason->get_string("kind") : std::string();
    state->claim_interrupted = kind == "interrupted" ? state->claim_pending : std::vector<Json>();
    state->claim_pending.clear();
    return true;
  }
  if (type == "session/end-seed") {
    if (data.get_bool("inherited", false)) {
      state->claim_pending.clear();
      state->claim_interrupted.clear();
    }
    return true;
  }
  return true;
}

Json InboxWireView(const InboxState& state) {
  JsonObject out;
  JsonArray next_turn;
  next_turn.reserve(state.next_turn.size());
  for (const Json& m : state.next_turn) next_turn.push_back(m);
  JsonArray next_step;
  next_step.reserve(state.next_step.size());
  for (const Json& m : state.next_step) next_step.push_back(m);
  out.emplace_back("next-turn", Json(std::move(next_turn)));
  out.emplace_back("next-step", Json(std::move(next_step)));
  return Json(std::move(out));
}

bool InboxLocate(const InboxState& state, const std::string& message_id, std::string* target,
                 std::size_t* index) {
  if (message_id.empty()) return false;
  for (std::size_t i = 0; i < state.next_turn.size(); ++i) {
    if (InboxMessageId(state.next_turn[i]) == message_id) {
      if (target != nullptr) *target = "next-turn";
      if (index != nullptr) *index = i;
      return true;
    }
  }
  for (std::size_t i = 0; i < state.next_step.size(); ++i) {
    if (InboxMessageId(state.next_step[i]) == message_id) {
      if (target != nullptr) *target = "next-step";
      if (index != nullptr) *index = i;
      return true;
    }
  }
  return false;
}

}  // namespace dsh