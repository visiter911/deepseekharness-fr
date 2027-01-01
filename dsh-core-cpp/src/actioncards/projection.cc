// SPDX-License-Identifier: Apache-2.0
// src/actioncards/projection.cc —— actionCards 折叠：逐行照抄原版 projection.ts:75-122。
//
// 为什么每一分支都标注原版行号：这个折叠的语义全部在「顺序 + 一处短路」上
// （turn/start 清 calls、tool/result 后 admittedTurn 限一轮一张、新卡把未开始的
// 旧卡标 replaced），任何一处改写都会让 UI 与桌面端表现不同。
#include "dsh/actioncards/projection.h"

#include <algorithm>
#include <utility>

#include "dsh/actioncards/runtime.h"
namespace dsh {
namespace actioncards {

namespace {

/// 原版 fieldsSchema（projection.ts:11 的 `z.record(z.string(), z.json())`）：
/// 值必须存在且是 JSON 对象。缺键在 argumentsSchema 里就是**失败**
/// （z.record 不接受 undefined），与「空对象 {}」是两个不同的结论。
bool IsFieldsObject(const Json* value) { return value != nullptr && value->is_object(); }

/// 原版 z.string().min(1)：非空字符串。
bool NonEmptyString(const Json* value) {
  return value != nullptr && value->is_string() && !value->as_string().empty();
}

/// 原版 `z.string().trim().min(1)`：先去首尾空白再判非空。
/// 注意 argumentsSchema 用的是「先 trim 再判长」，而 proposalSchema 用的是
/// 未经 trim 的 `title` —— 原版的两处并不完全一致：进入 state.calls 与
/// view.proposals 里的 title/brief 都是 trim 之后的值（zod 的 transform 就地
/// 改写输出），所以本内核在这一步统一做 trim，与原版**输出**一致。
std::string Trimmed(std::string value) {
  const std::size_t begin = value.find_first_not_of(" \t\n\r\f\v");
  if (begin == std::string::npos) return std::string();
  const std::size_t end = value.find_last_not_of(" \t\n\r\f\v");
  return value.substr(begin, end - begin + 1);
}

/// 解析参数对象（projection.ts:14-19 的 argumentsSchema）。
///
/// 原版是 `z.object({action: z.string().min(1), title: z.string().trim().min(1),
/// brief: z.string().trim().min(1), details: fieldsSchema})` —— **不是** strict，
/// 所以多余键被 zod 默认 strip 掉、不影响成功与否。这一点必须照抄：模型多给一个
/// 键时原版照样出卡，本内核不能因此拒绝。
/// @returns 成功时写入 *out（call_id/turn 由调用方填）。
bool ParseArguments(const Json& raw, Proposal* out) {
  if (!raw.is_object()) return false;
  const Json* action = raw.find("action");
  if (!NonEmptyString(action)) return false;
  const Json* title = raw.find("title");
  if (title == nullptr || !title->is_string()) return false;
  const std::string trimmed_title = Trimmed(title->as_string());
  if (trimmed_title.empty()) return false;
  const Json* brief = raw.find("brief");
  if (brief == nullptr || !brief->is_string()) return false;
  const std::string trimmed_brief = Trimmed(brief->as_string());
  if (trimmed_brief.empty()) return false;
  const Json* details = raw.find("details");
  if (!IsFieldsObject(details)) return false;
  out->action = action->as_string();
  out->title = trimmed_title;
  out->brief = trimmed_brief;
  out->details = *details;
  return true;
}

/// 解析一条决策记录（projection.ts:31-36 的 decisionSchema，.strict()）。
///
/// .strict() 的语义是「多一个键就整条失败」。这里照抄：未知键即判失败并跳过
/// （projection.ts:115-117 的注释说得很清楚：坏记录跳过，绝不 throw，
/// 否则这个会话之后每一次读取都会失败）。
bool ParseDecision(const Json& raw, Decision* out) {
  if (!raw.is_object()) return false;
  for (const auto& kv : raw.object()) {
    if (kv.first != "callId" && kv.first != "action" && kv.first != "phase" && kv.first != "data") {
      return false;  // .strict()：未知键 -> 失败
    }
  }
  const Json* call_id = raw.find("callId");
  if (!NonEmptyString(call_id)) return false;
  const Json* action = raw.find("action");
  if (!NonEmptyString(action)) return false;
  const Json* phase = raw.find("phase");
  if (!NonEmptyString(phase)) return false;
  out->call_id = call_id->as_string();
  out->action = action->as_string();
  out->phase = phase->as_string();
  const Json* data = raw.find("data");
  // 原版 `data: fieldsSchema.optional()`：键存在时必须是对象（不能是 null）。
  if (data != nullptr) {
    if (!data->is_object()) return false;
    out->data = *data;
  } else {
    out->data.reset();
  }
  return true;
}

/// 原版 pluginRecordOf(event)（dsh-session/src/index.ts:514-518）：
/// `ignorable === true` 且 type 符合 plugin record 文法（:443 的正则
/// `^plugin:[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)*$`）。
/// 判定成 record 之后**才**看 type 是不是本插件那条，与 apply 的 default 分支同序。
bool IsPluginRecord(const Json& event, std::string* type_out) {
  if (!event.get_bool("ignorable", false)) return false;
  const std::string type = event.get_string("type");
  const std::size_t prefix = std::string("plugin:").size();
  if (type.size() <= prefix || type.compare(0, prefix, "plugin:") != 0) return false;
  std::size_t segment_start = prefix;
  for (std::size_t i = prefix; i <= type.size(); ++i) {
    const bool at_end = i == type.size();
    const char c = at_end ? '/' : type[i];  // 末尾补一个分隔符，收尾同一段
    if (c == '/') {
      if (i == segment_start) return false;  // 空段
      const char first = type[segment_start];
      const bool first_ok = (first >= 'a' && first <= 'z') || (first >= '0' && first <= '9');
      if (!first_ok) return false;
      for (std::size_t j = segment_start; j < i; ++j) {
        const char ch = type[j];
        const bool ok = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') ||
                        ch == '.' || ch == '_' || ch == '-';
        if (!ok) return false;
      }
      segment_start = i + 1;
    }
    if (at_end) break;
  }
  *type_out = type;
  return true;
}

}  // namespace

ProjectionState InitProjection(std::int64_t inherited_event_count) {
  ProjectionState state;
  state.inherited_event_count = inherited_event_count;
  state.view = View{};
  state.calls.clear();
  state.admitted_turn.reset();
  state.pending_status.clear();
  state.queued = 0;
  return state;
}

void ApplyEvent(ProjectionState* state, const Json& event) {
  if (state == nullptr) return;
  // projection.ts:76 —— fork 继承来的前缀事件不产生提案/决定。
  const std::int64_t seq = event.get_int64("seq", 0);
  if (seq < state->inherited_event_count) return;
  const std::string type = event.get_string("type");
  const Json* data = event.find("data");
  const Json empty(JsonObject{});
  const Json& payload = (data != nullptr && data->is_object()) ? *data : empty;

  // projection.ts:78-80 —— turn/start。
  if (type == "turn/start") {
    // 一轮里的调用都在本轮结算；没有结果就留下的调用永远不会成为卡片。
    if (state->calls.empty()) return;
    state->calls.clear();
    return;
  }
  // projection.ts:81-83 —— agent/inbox/spliced。
  if (type == "agent/inbox/spliced") {
    if (payload.get_string("target") != "next-turn") return;
    // `removedCount ?? 0`：键缺失按 0。
    const Json* removed = payload.find("removedCount");
    const std::int64_t removed_count = removed != nullptr ? removed->as_int64(0) : 0;
    std::int64_t inserted = 0;
    if (const Json* list = payload.find("inserted"); list != nullptr && list->is_array()) {
      inserted = static_cast<std::int64_t>(list->array().size());
    }
    // Math.max(0, state.queued - removedCount + inserted.length)
    state->queued = std::max<std::int64_t>(0, state->queued - removed_count + inserted);
    return;
  }
  // 本内核的 steer 落盘的是 `agent/inbox/moved`（0.4 的单事件迁移），不是 spliced。
  // 它只影响 next-turn 的**条目数**：一条消息从 next-turn 搬到别处时该队列少一条。
  // 不认它的话 `queued` 会算多，而 queued 直接参与 queuedMessageLimit 限流判定
  // （kind.cc:173），结果就是「用户已经 steer 走了，却还被当成队列满、拒发卡片」。
  //
  // 方向判定要**两端都看**（inbox.h:79-82 的事件契约是 from/to 且两者必须不同）：
  //   * from=next-turn、to=next-step  -> next-turn 少一条，queued-1；
  //   * from=next-turn、to=next-turn  -> 不是迁移（伪造/损坏的日志），不扣；
  //   * to 缺失（非法事件）           -> 不扣；
  //   * from=next-step（搬到 next-turn 或原地） -> next-turn 不变，不扣。
  // 只认 from 会在前两种情况**误扣**，把队列算少反过来又会让限流失效。
  if (type == "agent/inbox/moved") {
    if (payload.get_string("from") != "next-turn") return;
    // `to` 必须**存在且不是 next-turn** 才算一次真迁移：键缺失时 get_string 给空串，
    // 空串同样要挡掉（缺字段的 moved 是非法事件，按 auto 不扣，不能当成合法迁移）。
    const std::string to = payload.get_string("to");
    if (to.empty() || to == "next-turn") return;
    state->queued = std::max<std::int64_t>(0, state->queued - 1);
    return;
  }
  // projection.ts:84-88 —— user/message（只认 action-cards 来源的 status 回执）。
  if (type == "user/message") {
    const Json* source = payload.find("source");
    if (source == nullptr || !source->is_object()) return;
    if (source->get_string("kind") != "action-cards") return;
    const std::int64_t through = source->get_int64("through", 0);
    // 过滤掉 seq <= through 的挂起状态（它们已经在这次回执里报给模型了）。
    for (auto it = state->pending_status.begin(); it != state->pending_status.end();) {
      if (it->second > through) {
        ++it;
      } else {
        it = state->pending_status.erase(it);
      }
    }
    return;
  }
  // projection.ts:89-97 —— tool/call。
  if (type == "tool/call") {
    if (payload.get_string("name") != kProposeAction) return;
    const std::string arguments = payload.get_string("arguments");
    Json raw;
    // `try { raw = JSON.parse(...) } catch { return state }`：
    // 模型给的坏 JSON 在工具层也失败过，这里不产卡片。
    if (!Json::Parse(arguments, &raw).ok()) return;
    Proposal call;
    if (!ParseArguments(raw, &call)) return;
    const std::string call_id = payload.get_string("callId");
    if (call_id.empty()) return;  // 原版 callId 是 map 的键，空键无意义（不会出现）
    call.call_id = call_id;
    call.turn = payload.get_int64("turn", 0);
    state->calls[call_id] = std::move(call);
    return;
  }
  // projection.ts:98-111 —— tool/result。
  if (type == "tool/result") {
    const Json* message = payload.find("message");
    if (message == nullptr || !message->is_object()) return;
    const std::string call_id = message->get_string("toolCallId");
    auto found = state->calls.find(call_id);
    if (found == state->calls.end()) return;
    const Proposal call = found->second;
    state->calls.erase(found);
    // `event.data.message.isError === true || state.admittedTurn === call.turn`
    // —— 失败的结果落卡，同一轮里第二张卡也落不了（先到者赢）。
    if (message->get_bool("isError", false)) return;
    if (state->admitted_turn.has_value() && state->admitted_turn.value() == call.turn) return;
    // projection.ts:104-108 —— 新卡取代所有「还没开始」的旧卡；
    // 这是模型自己的选择，所以不报状态（phase 固定为 'replaced'）。
    for (const auto& kv : state->view.proposals) {
      const Proposal& earlier = kv.second;
      if (state->view.decisions.find(earlier.call_id) != state->view.decisions.end()) continue;
      Decision replaced;
      replaced.call_id = earlier.call_id;
      replaced.action = earlier.action;
      replaced.phase = "replaced";
      state->view.decisions[earlier.call_id] = std::move(replaced);
    }
    state->admitted_turn = call.turn;
    Proposal admitted = call;
    admitted.call_id = call_id;
    state->view.proposals[call_id] = std::move(admitted);
    return;
  }
  // projection.ts:112-120 —— default：插件记录（决策）。
  std::string record_type;
  if (!IsPluginRecord(event, &record_type)) return;
  if (record_type != kDecisionRecordType) return;
  Decision decision;
  // projection.ts:115-117 —— 坏记录或更新的记录一律跳过，绝不抛。
  if (!ParseDecision(payload, &decision)) return;
  const std::string call_id = decision.call_id;
  state->view.decisions[call_id] = decision;
  state->pending_status[call_id] = seq;
}

Json ProjectionWireValue(const ProjectionState& state) { return ViewToJson(state.view); }

Status ProjectionValuesOf(const std::string& session_id, Json* value,
                          std::int64_t inherited_event_count) {
  const Runtime runtime = GetRuntime();
  if (!runtime.ready()) {
    return Status::Error(ErrorCode::kGatewayInternal, "action card runtime is not available");
  }
  std::vector<Json> events;
  const Status read = runtime.read_events(session_id, &events);
  if (!read.ok()) return read;
  ProjectionState state = InitProjection(inherited_event_count);
  for (const Json& event : events) ApplyEvent(&state, event);
  if (value != nullptr) *value = ProjectionWireValue(state);
  return Status();
}

}  // namespace actioncards
}  // namespace dsh
