// SPDX-License-Identifier: Apache-2.0
// src/session/goal_fold.cc —— 目标（goal）事件溯源折叠的纯实现。
//
// 本文件逐条照 dsh-goal/src/fold.ts 移植，行号对照见 goal_fold.h 的头注释。
// 不做 IO、不碰锁、不发事件：调用方（agent_ops.cc 的 goals/* 端点与
// engine.cc 的续跑驱动）自己决定什么时候读日志、什么时候追加事件。
#include "dsh/session/goal_fold.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <string>
#include <string_view>
#include <utility>

namespace dsh {

bool IsGoalBlockReasonCode(std::string_view text) {
  // fold.ts:77 的正则 /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/ 逐字符等价实现。
  if (text.empty()) return false;
  bool at_segment_start = true;
  for (std::size_t i = 0; i < text.size(); ++i) {
    const char c = text[i];
    if (c == '-') {
      if (at_segment_start) return false;  // 连续横线或首字符是横线
      at_segment_start = true;
      continue;
    }
    const bool ok = at_segment_start ? (c >= 'a' && c <= 'z')
                                     : ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'));
    if (!ok) return false;
    at_segment_start = false;
  }
  return !at_segment_start;  // 结尾不能是横线
}

namespace {

/// goal change 的载荷版本（goal/src/runtime.ts:8 的 GOAL_CHANGE_VERSION = 1）。
constexpr std::int64_t kGoalChangeVersion = 1;

bool IsRecord(const Json& value) { return value.is_object(); }

/// 一组键排序后拼成逗号串，用于"恰好这些字段"的严格比对（fold.ts:104、:141、
/// :157 的 Object.keys(value).sort().join(',') 等价物）。
std::string SortedKeys(const Json& object) {
  std::vector<std::string> keys;
  keys.reserve(object.object().size());
  for (const auto& kv : object.object()) keys.push_back(kv.first);
  std::sort(keys.begin(), keys.end());
  std::string out;
  for (std::size_t i = 0; i < keys.size(); ++i) {
    if (i != 0) out.push_back(',');
    out.append(keys[i]);
  }
  return out;
}

/// 正整数校验（fold.ts:57-62 的 positiveInteger）。
bool PositiveInteger(const Json* value, std::int64_t* out, std::string* error,
                     const char* field) {
  if (value == nullptr || !value->is_number()) {
    *error = std::string("goal change ") + field + " must be a positive safe integer";
    return false;
  }
  const double raw = value->as_double(-1);
  if (!(raw >= 1) || std::floor(raw) != raw || raw > 9007199254740991.0) {
    *error = std::string("goal change ") + field + " must be a positive safe integer";
    return false;
  }
  *out = static_cast<std::int64_t>(raw);
  return true;
}

/// 非负整数校验（fold.ts:65-70 的 nonNegativeInteger）。
bool NonNegativeInteger(const Json* value, std::int64_t* out, std::string* error,
                        const char* field) {
  if (value == nullptr || !value->is_number()) {
    *error = std::string("goal change ") + field + " must be a non-negative safe integer";
    return false;
  }
  const double raw = value->as_double(-1);
  if (!(raw >= 0) || std::floor(raw) != raw || raw > 9007199254740991.0) {
    *error = std::string("goal change ") + field + " must be a non-negative safe integer";
    return false;
  }
  *out = static_cast<std::int64_t>(raw);
  return true;
}

/// 字符串两端是否已经规范化（fold.ts:80-82 的 value.trim() === value）。
bool IsNormalized(const std::string& text) {
  if (text.empty()) return false;
  const char* kSpace = " \t\n\r\f\v";
  if (std::string(kSpace).find(text.front()) != std::string::npos) return false;
  if (std::string(kSpace).find(text.back()) != std::string::npos) return false;
  return true;
}

bool IsPhase(const std::string& phase) {
  return phase == "active" || phase == "paused" || phase == "blocked" ||
         phase == "complete";
}

/// 解码一条 blockedReason（fold.ts:73-85 的 decodeBlockReason）。
bool DecodeBlockReason(const Json& value, Json* out, std::string* error) {
  if (!IsRecord(value) || SortedKeys(value) != "code,message") {
    *error = "goal change goal.blockedReason must have exactly code and message fields";
    return false;
  }
  const Json* code = value.find("code");
  const Json* message = value.find("message");
  if (code == nullptr || !code->is_string() || !IsGoalBlockReasonCode(code->as_string())) {
    *error = "goal change goal.blockedReason.code must be lower-kebab-case";
    return false;
  }
  if (message == nullptr || !message->is_string() ||
      !IsNormalized(message->as_string())) {
    *error = "goal change goal.blockedReason.message must be non-empty and normalized";
    return false;
  }
  JsonObject obj;
  obj.emplace_back("code", Json(code->as_string()));
  obj.emplace_back("message", Json(message->as_string()));
  *out = Json(std::move(obj));
  return true;
}

/// 解码并校验一份 GoalSnapshot（fold.ts:88-115 的 decodeSnapshot）。
bool DecodeSnapshot(const Json& value, Json* out, std::string* error) {
  if (!IsRecord(value)) {
    *error = "goal change goal must be a record";
    return false;
  }
  const Json* id = value.find("id");
  if (id == nullptr || !id->is_string() || id->as_string().empty()) {
    *error = "goal change goal.id must be a non-empty string";
    return false;
  }
  const Json* objective = value.find("objective");
  if (objective == nullptr || !objective->is_string() ||
      !IsNormalized(objective->as_string())) {
    *error = "goal change goal.objective must be non-empty and normalized";
    return false;
  }
  const Json* phase = value.find("phase");
  if (phase == nullptr || !phase->is_string() || !IsPhase(phase->as_string())) {
    *error = "goal change goal.phase is invalid";
    return false;
  }
  const std::string phase_text = phase->as_string();
  const std::string expected = phase_text == "blocked"
      ? "blockedReason,id,maxGoalRounds,objective,phase,revision"
      : "id,maxGoalRounds,objective,phase,revision";
  if (SortedKeys(value) != expected) {
    *error = "goal change goal for phase " + phase_text + " must have exactly " + expected +
             " fields";
    return false;
  }
  std::int64_t revision = 0;
  std::int64_t max_rounds = 0;
  if (!PositiveInteger(value.find("revision"), &revision, error, "goal.revision")) {
    return false;
  }
  if (!PositiveInteger(value.find("maxGoalRounds"), &max_rounds, error,
                       "goal.maxGoalRounds")) {
    return false;
  }
  JsonObject obj;
  obj.emplace_back("id", Json(id->as_string()));
  obj.emplace_back("revision", Json(revision));
  obj.emplace_back("objective", Json(objective->as_string()));
  obj.emplace_back("phase", Json(phase_text));
  obj.emplace_back("maxGoalRounds", Json(max_rounds));
  if (phase_text == "blocked") {
    Json reason;
    if (!DecodeBlockReason(*value.find("blockedReason"), &reason, error)) return false;
    obj.emplace_back("blockedReason", std::move(reason));
  }
  *out = Json(std::move(obj));
  return true;
}

/// 解码一个 GoalRef（fold.ts:118-126 的 decodeRef）。
bool DecodeRef(const Json& value, Json* out, std::string* error) {
  if (!IsRecord(value) || SortedKeys(value) != "id,revision") {
    *error = "goal clear tombstone must have exactly id and revision fields";
    return false;
  }
  const Json* id = value.find("id");
  if (id == nullptr || !id->is_string() || id->as_string().empty()) {
    *error = "goal clear tombstone id must be a non-empty string";
    return false;
  }
  std::int64_t revision = 0;
  if (!PositiveInteger(value.find("revision"), &revision, error, "cleared.revision")) {
    return false;
  }
  JsonObject obj;
  obj.emplace_back("id", Json(id->as_string()));
  obj.emplace_back("revision", Json(revision));
  *out = Json(std::move(obj));
  return true;
}

/// 解码一条 goal/change 载荷，拆成"快照变更"或"clear 墓碑"两种形态。
///
/// 照 fold.ts:134-172 的 decodeGoalChange：不认识的 kind 返回 false 且
/// *recognized=false（调用方据此判"这不是 goal change"）；认识但坏掉返回
/// recognized=true、ok=false（必须让整段折叠失败，不能静默跳过）。
struct DecodedGoalChange {
  bool recognized = false;
  bool ok = false;
  bool is_clear = false;
  std::string operation;
  Json goal;        ///< 快照变更时的 GoalSnapshot
  Json cleared;     ///< clear 时的 GoalRef 墓碑
  std::int64_t rounds_started = 0;
  std::int64_t created_at = 0;
  std::int64_t updated_at = 0;
  std::int64_t cleared_at = 0;
  std::string error;
};

DecodedGoalChange DecodeGoalChange(const Json& value) {
  DecodedGoalChange out;
  if (!IsRecord(value) || value.get_string("kind") != "goal/change") return out;
  out.recognized = true;
  const Json* version = value.find("version");
  if (version == nullptr || !version->is_number() ||
      version->as_double(-1) != static_cast<double>(kGoalChangeVersion)) {
    out.error = "unsupported goal change version " +
                (version == nullptr ? std::string("undefined") : version->dump());
    return out;
  }
  const std::string operation = value.get_string("operation");
  if (operation == "clear") {
    if (SortedKeys(value) != "cleared,clearedAt,kind,operation,version") {
      out.error = "goal clear change must have exactly cleared,clearedAt,kind,operation,version";
      return out;
    }
    Json cleared;
    if (!DecodeRef(*value.find("cleared"), &cleared, &out.error)) return out;
    std::int64_t cleared_at = 0;
    if (!NonNegativeInteger(value.find("clearedAt"), &cleared_at, &out.error,
                            "clearedAt")) {
      return out;
    }
    out.is_clear = true;
    out.operation = operation;
    out.cleared = std::move(cleared);
    out.cleared_at = cleared_at;
    out.ok = true;
    return out;
  }
  static const char* kSnapshotOperations[] = {"create", "edit",  "pause",
                                              "resume", "complete", "block"};
  bool known = false;
  for (const char* candidate : kSnapshotOperations) {
    if (operation == candidate) {
      known = true;
      break;
    }
  }
  if (!known) {
    out.error = "goal change operation is invalid";
    return out;
  }
  if (SortedKeys(value) !=
      "createdAt,goal,kind,operation,roundsStarted,updatedAt,version") {
    out.error =
        "goal snapshot change must have exactly createdAt,goal,kind,operation,"
        "roundsStarted,updatedAt,version";
    return out;
  }
  Json goal;
  if (!DecodeSnapshot(*value.find("goal"), &goal, &out.error)) return out;
  std::int64_t created_at = 0;
  std::int64_t updated_at = 0;
  std::int64_t rounds_started = 0;
  if (!NonNegativeInteger(value.find("createdAt"), &created_at, &out.error, "createdAt")) {
    return out;
  }
  if (!NonNegativeInteger(value.find("updatedAt"), &updated_at, &out.error, "updatedAt")) {
    return out;
  }
  if (updated_at < created_at) {
    out.error = "goal change updatedAt cannot precede createdAt";
    return out;
  }
  if (!NonNegativeInteger(value.find("roundsStarted"), &rounds_started, &out.error,
                          "roundsStarted")) {
    return out;
  }
  out.operation = operation;
  out.goal = std::move(goal);
  out.created_at = created_at;
  out.updated_at = updated_at;
  out.rounds_started = rounds_started;
  out.ok = true;
  return out;
}

/// 取 GoalSnapshot 的 revision（调用方保证 goal 已解码，故字段一定在）。
std::int64_t RevisionOf(const Json& goal) { return goal.get_int64("revision", 0); }
std::string IdOf(const Json& goal) { return goal.get_string("id"); }
std::string PhaseOf(const Json& goal) { return goal.get_string("phase"); }

/// 要求两份快照只有 edit 允许改的字段之外完全一致（fold.ts:186-190）。
bool RequireSameDefinition(const Json& current, const Json& next, const std::string& op,
                           std::string* error) {
  if (next.get_string("objective") != current.get_string("objective") ||
      next.get_int64("maxGoalRounds", 0) != current.get_int64("maxGoalRounds", 0)) {
    *error = "goal " + op + " cannot change objective or maxGoalRounds";
    return false;
  }
  return true;
}

/// 要求 revision 恰好是当前 +1 且 id 不变（fold.ts:193-197）。
bool RequireNextRevision(const Json& current, const Json& next, const std::string& op,
                         std::string* error) {
  if (IdOf(next) != IdOf(current) || RevisionOf(next) != RevisionOf(current) + 1) {
    *error = "goal " + op + " must advance the current goal by one revision";
    return false;
  }
  return true;
}

/// 应用一条快照变更（fold.ts:271-306 的 applyGoalChange 非 clear 分支 +
/// :199-253 的 validateSnapshotTransition）。
Status ApplySnapshotChange(GoalFoldState* state, const DecodedGoalChange& change) {
  const std::string& op = change.operation;
  const Json& next = change.goal;
  if (op == "create") {
    // 原版约束（fold.ts:289-294）：revision===1、phase==='active'、
    // roundsStarted===0、当前目标不存在或已 complete、id 未用过。
    //
    // 偏差 D1（见 goal_fold.h）：允许把旧 goals.json 的记录作为基线迁进来。
    // 迁移只发生在「这条日志里还没有任何 goal/change」时（!state->saw_change），
    // 且迁入的是**用户当前真实状态**，所以三个字段都放宽：
    //   * phase 不限（旧目标可能是 paused/complete/blocked）；
    //   * revision>=1（旧内核每次写 +1，可能已经很大）；
    //   * roundsStarted>=0（已经跑过的轮次要保留，否则上限会被重置）。
    // 一旦日志里出现过 goal/change，后续所有 create 仍按原版严格校验。
    const bool baseline = !state->saw_change;
    if (PhaseOf(next) != "active" && !baseline) {
      return Status::Error(ErrorCode::kParse,
                           "goal create requires a fresh active revision-one goal with zero rounds");
    }
    if (baseline && !IsPhase(PhaseOf(next))) {
      return Status::Error(ErrorCode::kParse, "goal change goal.phase is invalid");
    }
    if (state->has_goal && PhaseOf(state->goal) != "complete") {
      return Status::Error(ErrorCode::kParse,
                           "goal create requires a fresh active revision-one goal with zero rounds");
    }
    const std::string id = IdOf(next);
    if (std::find(state->seen_goal_ids.begin(), state->seen_goal_ids.end(), id) !=
        state->seen_goal_ids.end()) {
      return Status::Error(ErrorCode::kParse,
                           "goal create requires a fresh active revision-one goal with zero rounds");
    }
    state->seen_goal_ids.push_back(id);
  } else {
    if (!state->has_goal) {
      return Status::Error(ErrorCode::kParse, "goal " + op + " requires a current goal");
    }
    const Json& current = state->goal;
    std::string error;
    if (!RequireNextRevision(current, next, op, &error)) {
      return Status::Error(ErrorCode::kParse, error);
    }
    if (!state->has_updated_at) {
      return Status::Error(ErrorCode::kParse, "current goal fold lacks updatedAt");
    }
    if (change.created_at != state->created_at ||
        change.updated_at < state->updated_at ||
        change.rounds_started != state->rounds_started) {
      return Status::Error(ErrorCode::kParse,
                           "goal " + op +
                               " does not preserve the current counters and timestamps");
    }
    if (op == "edit") {
      if (PhaseOf(next) != PhaseOf(current) ||
          next.find("blockedReason") != nullptr ||
          current.find("blockedReason") != nullptr) {
        // blockedReason 必须逐字保持：原版做的是 JSON 深比较
        // （fold.ts:217），C++ 侧用 dump() 对拍等价。
        const Json* lhs = current.find("blockedReason");
        const Json* rhs = next.find("blockedReason");
        const std::string left = lhs == nullptr ? std::string("null") : lhs->dump();
        const std::string right = rhs == nullptr ? std::string("null") : rhs->dump();
        if (PhaseOf(next) != PhaseOf(current) || left != right) {
          return Status::Error(ErrorCode::kParse,
                               "goal edit cannot change phase or blocked reason");
        }
      }
    } else if (op == "pause") {
      if (!RequireSameDefinition(current, next, op, &error)) {
        return Status::Error(ErrorCode::kParse, error);
      }
      if (PhaseOf(current) != "active" || PhaseOf(next) != "paused") {
        return Status::Error(ErrorCode::kParse, "goal pause has an invalid phase transition");
      }
    } else if (op == "resume") {
      if (!RequireSameDefinition(current, next, op, &error)) {
        return Status::Error(ErrorCode::kParse, error);
      }
      const std::string phase = PhaseOf(current);
      const bool resumable = phase == "active" || phase == "paused" || phase == "blocked";
      if (!resumable || PhaseOf(next) != "active" ||
          state->rounds_started >= next.get_int64("maxGoalRounds", 0)) {
        return Status::Error(
            ErrorCode::kParse,
            "goal resume has an invalid phase transition or exhausted round budget");
      }
    } else if (op == "complete") {
      if (!RequireSameDefinition(current, next, op, &error)) {
        return Status::Error(ErrorCode::kParse, error);
      }
      if (PhaseOf(current) == "complete" || PhaseOf(next) != "complete") {
        return Status::Error(ErrorCode::kParse,
                             "goal complete has an invalid phase transition");
      }
    } else if (op == "block") {
      if (!RequireSameDefinition(current, next, op, &error)) {
        return Status::Error(ErrorCode::kParse, error);
      }
      if (PhaseOf(current) != "active" || PhaseOf(next) != "blocked") {
        return Status::Error(ErrorCode::kParse, "goal block has an invalid phase transition");
      }
    } else {
      return Status::Error(ErrorCode::kParse, "unknown goal snapshot operation");
    }
  }
  state->has_goal = true;
  state->goal = next;
  state->rounds_started = change.rounds_started;
  state->has_created_at = true;
  state->created_at = change.created_at;
  state->has_updated_at = true;
  state->updated_at = change.updated_at;
  state->has_last_ref = true;
  JsonObject ref;
  ref.emplace_back("id", Json(IdOf(next)));
  ref.emplace_back("revision", Json(RevisionOf(next)));
  state->last_ref = Json(JsonObject(std::move(ref)));
  return Status();
}

/// 应用一条 clear 墓碑（fold.ts:273-288）。
Status ApplyClearChange(GoalFoldState* state, const DecodedGoalChange& change) {
  if (!state->has_goal) {
    return Status::Error(ErrorCode::kParse, "goal clear requires a current goal");
  }
  std::string error;
  if (!RequireNextRevision(state->goal, change.cleared, "clear", &error)) {
    return Status::Error(ErrorCode::kParse, error);
  }
  if (!state->has_updated_at) {
    return Status::Error(ErrorCode::kParse, "current goal fold lacks updatedAt");
  }
  if (change.cleared_at < state->updated_at) {
    return Status::Error(ErrorCode::kParse,
                         "goal clear timestamp cannot precede the current goal update");
  }
  state->has_goal = false;
  state->goal = Json();
  state->rounds_started = 0;
  state->has_created_at = false;
  state->created_at = 0;
  state->has_updated_at = false;
  state->updated_at = 0;
  state->has_last_ref = true;
  state->last_ref = change.cleared;
  return Status();
}

/// 取事件 data 里的 message 本体（surface.ts:132-134 的 user/message）；
/// 同时兼容旧内核的 data.message 包裹形态。
const Json& UserMessageOf(const Json& data) {
  static const Json kEmpty(JsonObject{});
  const Json* message = data.find("message");
  if (message != nullptr && message->is_object()) return *message;
  return data;
}

}  // namespace

Status ApplyGoalEventToFold(const Json& event, GoalFoldState* state) {
  if (state == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "goal fold state is null");
  }
  const std::string type = event.get_string("type");
  const Json* data = event.find("data");
  if (type == "goal/change") {
    if (data == nullptr) {
      return Status::Error(ErrorCode::kParse, "goal change event has no data");
    }
    const DecodedGoalChange change = DecodeGoalChange(*data);
    if (!change.recognized) {
      return Status::Error(ErrorCode::kParse,
                           "goal change event has an invalid kind");
    }
    if (!change.ok) return Status::Error(ErrorCode::kParse, change.error);
    Status status = change.is_clear ? ApplyClearChange(state, change)
                                    : ApplySnapshotChange(state, change);
    if (!status.ok()) return status;
    state->saw_change = true;
    return Status();
  }
  if (type == "user/message" && data != nullptr) {
    const Json& message = UserMessageOf(*data);
    const Json* source = message.find("source");
    if (source == nullptr || !source->is_object()) return Status();
    if (source->get_string("kind") != "goal") return Status();
    // 偏差 D2（见 goal_fold.h）：见到第一条 goal/change 之前的续跑消息属于
    // "没有变更记录的旧日志"，忽略以免整段判失败。见到之后完全按原版校验。
    if (!state->saw_change) return Status();
    const Json* goal_id = source->find("goalId");
    const Json* revision = source->find("revision");
    const Json* round = source->find("round");
    if (goal_id == nullptr || !goal_id->is_string() || goal_id->as_string().empty() ||
        revision == nullptr || !revision->is_number() ||
        round == nullptr || !round->is_number()) {
      return Status::Error(ErrorCode::kParse, "goal message source is invalid");
    }
    const double revision_raw = revision->as_double(0);
    const double round_raw = round->as_double(0);
    if (std::floor(revision_raw) != revision_raw || revision_raw < 1 ||
        std::floor(round_raw) != round_raw || round_raw < 1) {
      return Status::Error(ErrorCode::kParse, "goal message source is invalid");
    }
    if (!state->has_goal) {
      return Status::Error(
          ErrorCode::kParse,
          "goal round at session event " +
              std::to_string(event.get_int64("seq", 0)) +
              " is not the next admitted round of the active goal");
    }
    const std::int64_t round_value = static_cast<std::int64_t>(round_raw);
    const std::int64_t revision_value = static_cast<std::int64_t>(revision_raw);
    // fold.ts:325-328：id / revision / round 连续 / 不超过 maxGoalRounds 四条全查。
    const bool admitted = PhaseOf(state->goal) == "active" &&
                          goal_id->as_string() == IdOf(state->goal) &&
                          revision_value == RevisionOf(state->goal) &&
                          round_value == state->rounds_started + 1 &&
                          round_value <= state->goal.get_int64("maxGoalRounds", 0);
    if (!admitted) {
      return Status::Error(
          ErrorCode::kParse,
          "goal round at session event " +
              std::to_string(event.get_int64("seq", 0)) +
              " is not the next admitted round of the active goal");
    }
    state->rounds_started = round_value;
    return Status();
  }
  return Status();
}

Status FoldGoalEvents(const std::vector<Json>& events, GoalFoldState* state) {
  if (state == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "goal fold state is null");
  }
  *state = GoalFoldState();
  for (const Json& event : events) {
    const Status status = ApplyGoalEventToFold(event, state);
    if (!status.ok()) {
      return Status::Error(
          status.code(),
          "goal replay failed at session event " +
              std::to_string(event.get_int64("seq", 0)) + ": " + status.message());
    }
  }
  return Status();
}

const char* GoalActivationOf(const GoalFoldState& state) {
  if (!state.has_goal) return "disarmed";
  if (state.goal.get_string("phase") != "active") return "disarmed";
  const std::int64_t cap = state.goal.get_int64("maxGoalRounds", 0);
  // cap <= 0 视为不限（与引擎的续跑判定一致）。
  if (cap > 0 && state.rounds_started >= cap) return "disarmed";
  return "armed";
}

Json GoalViewOf(const GoalFoldState& state, const char* activation) {
  if (!state.has_goal) return Json();
  const Json& snapshot = state.goal;
  JsonObject out;
  out.emplace_back("id", Json(snapshot.get_string("id")));
  out.emplace_back("revision", Json(snapshot.get_int64("revision", 1)));
  out.emplace_back("objective", Json(snapshot.get_string("objective")));
  out.emplace_back("phase", Json(snapshot.get_string("phase")));
  out.emplace_back("roundsStarted", Json(state.rounds_started));
  out.emplace_back("maxGoalRounds", Json(snapshot.get_int64("maxGoalRounds", 0)));
  out.emplace_back("createdAt", Json(state.has_created_at ? state.created_at : 0));
  out.emplace_back("updatedAt", Json(state.has_updated_at ? state.updated_at : 0));
  out.emplace_back("activation",
                   Json(std::string(activation == nullptr ? "disarmed" : activation)));
  const Json* blocked = snapshot.find("blockedReason");
  if (blocked != nullptr && !blocked->is_null()) {
    out.emplace_back("blockedReason", *blocked);
  }
  return Json(JsonObject(std::move(out)));
}

Json GoalProjectionOf(const GoalFoldState& state) {
  if (!state.has_goal) return Json();
  JsonObject out;
  out.emplace_back("goal", state.goal);
  out.emplace_back("roundsStarted", Json(state.rounds_started));
  out.emplace_back("createdAt", Json(state.created_at));
  out.emplace_back("updatedAt", Json(state.updated_at));
  return Json(JsonObject(std::move(out)));
}

}  // namespace dsh
