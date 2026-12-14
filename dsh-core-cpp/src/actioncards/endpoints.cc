// SPDX-License-Identifier: Apache-2.0
// src/actioncards/endpoints.cc —— actionCards/act 的端点实现。
//
// 逐行对照 node_modules/@deepseek-ai/dsh-action-cards/src/index.ts：
//   act        :341-353（isStopping / isLiveRoot / 提案查表 / dismiss 分流 / verbs 查表 /
//                       global 检查 / coalesce）
//   coalesce   :355-363（同一张卡的并发动作共享同一个 Promise）
//   reconciled :365-379（kind.reconcile 失败 -> refused('unavailable')；根没了 -> not-live-root）
//   dismiss    :381-395（终态直接 settled；否则记录 dismissed）
//   perform    :397-407（终态直接 settled；只读沙箱拒绝 writes 动词；否则交给 kind）
//   append     :409-411（appendPluginRecord('plugin:action-cards/decision', decision)）
//   ownEntry   :148-150（只认自有条目）
//   refused    :152-154
//
// 端点形状与 args 剥壳依据见 endpoints.h 文件头。
#include "dsh/actioncards/endpoints.h"

#include <algorithm>
#include <cstdint>
#include <mutex>
#include <utility>

#include "dsh/actioncards/kind.h"
#include "dsh/actioncards/projection.h"
#include "dsh/actioncards/runtime.h"

namespace dsh {
namespace actioncards {

namespace {

/// 原版 index.ts:30-37 的三个 phase 集合。
const char* const kDerivedPhases[] = {kPhaseReplaced};
bool IsDerivedPhase(const std::string& phase) {
  for (const char* value : kDerivedPhases) {
    if (phase == value) return true;
  }
  return false;
}
bool IsFinalPhase(const std::string& phase) {
  return phase == kPhaseDismissed || IsDerivedPhase(phase);
}

/// 原版 index.ts:148-150 的 ownEntry（只认自有条目）。
const Decision* OwnDecision(const std::map<std::string, Decision>& record,
                            const std::string& key) {
  auto it = record.find(key);
  return it == record.end() ? nullptr : &it->second;
}
const Proposal* OwnProposal(const std::map<std::string, Proposal>& record,
                            const std::string& key) {
  auto it = record.find(key);
  return it == record.end() ? nullptr : &it->second;
}

/// 原版 index.ts:355-363 的 coalesce：同一张卡的并发动作共享一次执行。
///
/// 原版把 Promise 放进 this.actions 表、settle 后删除。本内核的端点是一条同步
/// RPC，没有 Promise 面，所以「共享一次执行」在当前线程模型下退化成「串行化」：
/// 同一 (session, callId) 的动作在**进程内互斥**地跑完，后到者看到的是前者已经
/// 记录好的决策（这正是原版共享 Promise 的可观察结果）。
std::mutex& CardMutex(const std::string& session_id, const std::string& call_id) {
  // 固定条数的锁槽：按键哈希取模。冲突只会让两张无关卡片短暂串行，
  // 不会死锁（每次只拿一把，且拿的顺序与调用方无关）。
  static std::mutex slots[64];
  static std::uint64_t hash_seed = 1469598103934665603ull;
  std::uint64_t hash = hash_seed;
  for (const char c : session_id + "\x1f" + call_id) {
    hash ^= static_cast<std::uint64_t>(static_cast<unsigned char>(c));
    hash *= 1099511628211ull;
  }
  return slots[hash % 64];
}

/// 原版 appendPluginRecord 的等价物：一条 ignorable 的插件记录事件。
///
/// 形状依据（dsh-session/src/index.ts:498-504 的 appendPluginRecord + types.ts:70 的
/// PluginRecordMap 键）：type='plugin:action-cards/decision'、ignorable=true、
/// data=ActionCardDecision。投影的 default 分支只认这条（projection.cc 的 ApplyEvent）。
Status AppendDecision(const Runtime& runtime, const std::string& session_id,
                      const Decision& decision) {
  JsonObject event;
  event.emplace_back("type", Json(std::string(kDecisionRecordType)));
  event.emplace_back("ignorable", Json(true));
  event.emplace_back("data", DecisionToJson(decision));
  return runtime.append_event(session_id, Json(JsonObject(std::move(event))));
}

/// 一次 act 的完整执行（原版 act 的活根检查之后那一段）。
Result PerformAct(const Runtime& runtime, const std::string& session_id,
                  const std::string& call_id, const std::string& verb,
                  const std::optional<Fields>& payload, ProjectionState* state) {
  // 原版 index.ts:345-346 —— 提案必须已在日志里；查不到就是 unknown。
  const Proposal* proposal = OwnProposal(state->view.proposals, call_id);
  if (proposal == nullptr) return Result::Refused("unknown");
  Kind kind;
  const bool has_kind = KindRegistry::Instance().Lookup(proposal->action, &kind);

  // 原版 index.ts:348 —— dismiss 由服务自己记录，且**不受 kind 是否还在**的限制。
  if (verb == kDismiss) {
    // 原版 index.ts:384-386 的 reconciled：有 kind 时先对账。
    if (has_kind && kind.reconcile != nullptr) {
      const Status st = kind.reconcile(*proposal);
      if (!st.ok()) return Result::Refused("unavailable");
    }
    const Decision* existing = OwnDecision(state->view.decisions, proposal->call_id);
    // 原版 index.ts:386-390 —— 终态、或已记录 phase 不在 kind 的 openPhases 里：
    // 卡片其实已经关掉了，dismiss 只回当前决定（不再重复记录）。
    if (existing != nullptr &&
        (IsFinalPhase(existing->phase) ||
         (has_kind &&
          std::find(kind.open_phases.begin(), kind.open_phases.end(), existing->phase) ==
              kind.open_phases.end()))) {
      return Result::Settled(*existing);
    }
    // 原版 index.ts:391-394 —— kind 可以带自己的 dismissal 数据。
    std::optional<Fields> data;
    if (has_kind && kind.dismissal != nullptr) data = kind.dismissal(*proposal, payload);
    Decision dismissed;
    dismissed.call_id = proposal->call_id;
    dismissed.action = proposal->action;
    dismissed.phase = kPhaseDismissed;
    dismissed.data = data;
    const Status st = AppendDecision(runtime, session_id, dismissed);
    if (!st.ok()) return Result::Refused("unavailable");
    return Result::Settled(dismissed);
  }

  // 原版 index.ts:349-350 —— 其它动词必须是 kind 登记的 verbs 之一。
  const Verb* policy = nullptr;
  if (has_kind) {
    auto it = kind.verbs.find(verb);
    if (it != kind.verbs.end()) policy = &it->second;
  }
  if (!has_kind || policy == nullptr) return Result::Refused("unavailable");

  // 原版 index.ts:351 —— verbs[verb].global 时要求全局 Remote 访问。
  // 本内核没有 RemoteAccess 服务（见 endpoints.h 的 D2）：此处**不假装放行**——
  // 只要 kind 声明了 global，就如实拒绝，并给出一个可区分的 reason。
  // （当前零 kind，这条分支不可达；将来有 kind 时装配层必须补 RemoteAccess。）
  if (policy->global) return Result::Refused("access-denied");

  // 原版 index.ts:401-404 —— reconciled + 终态短路（perform 的共享检查）。
  if (kind.reconcile != nullptr) {
    const Status st = kind.reconcile(*proposal);
    if (!st.ok()) return Result::Refused("unavailable");
  }
  const Decision* existing = OwnDecision(state->view.decisions, proposal->call_id);
  if (existing != nullptr && IsFinalPhase(existing->phase)) return Result::Settled(*existing);
  // 原版 index.ts:405 —— writes 动词在只读沙箱里拒绝。
  if (policy->writes && runtime.IsReadOnly(session_id)) return Result::Refused("read-only");
  // 原版 index.ts:406 —— 交给 kind 执行；没登记 act 的 kind 视为 unavailable。
  if (kind.act == nullptr) return Result::Refused("unavailable");
  return kind.act(*proposal, verb, payload);
}

}  // namespace

Status ActionCardsAct(const Json& args, Json* value, void* user) {
  (void)user;
  // ---- 参数形状（原版 describe 的 wire 名，见 endpoints.h）----
  const Json* agent_ptr = args.find("agentId");
  const Json* call_id_ptr = args.find("callId");
  const Json* verb_ptr = args.find("verb");
  const Json* payload_ptr = args.find("payload");
  if (agent_ptr == nullptr || !agent_ptr->is_string() || agent_ptr->as_string().empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "actionCards/act: agentId must be a string");
  }
  if (call_id_ptr == nullptr || !call_id_ptr->is_string() || call_id_ptr->as_string().empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "actionCards/act: callId must be a string");
  }
  if (verb_ptr == nullptr || !verb_ptr->is_string() || verb_ptr->as_string().empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "actionCards/act: verb must be a string");
  }
  std::optional<Fields> payload;
  if (payload_ptr != nullptr && !payload_ptr->is_null()) {
    // 原版 acceptsUndefined 的语义：undefined 合法；给了但**不是对象**时是 args 错误。
    if (!payload_ptr->is_object()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "actionCards/act: payload must be an object when present");
    }
    payload = *payload_ptr;
  }
  const std::string session_id = agent_ptr->as_string();
  const std::string call_id = call_id_ptr->as_string();
  const std::string verb = verb_ptr->as_string();

  const Runtime runtime = GetRuntime();
  if (!runtime.ready()) {
    // 端口没装：原版 at 这个位置已经过了 agents.get，所以「服务不可用」不是 refused；
    // 但客户端看到 refused 更有用（四支之一），且与原版「关闭中 -> refused('closing')」
    // 同一条「动作没发生」的口径。这里选 refused，理由写在这里。
    if (value != nullptr) *value = ResultToJson(Result::Refused("closing"));
    return Status();
  }

  // 原版 index.ts:343 —— isStopping()：宿主在关闭中。本内核用端口是否装好代替
  // （Engine::Stop 会摘掉端口，摘掉之后不再有任何动作能落地）。
  // 原版 index.ts:344 —— isLiveRoot：会话必须是活根。
  if (runtime.origin(session_id) == "subagent") {
    if (value != nullptr) *value = ResultToJson(Result::Refused("not-live-root"));
    return Status();
  }

  // 事件流 -> 投影（原版 act 读的是 projection.stateOf(session)）。
  std::vector<Json> events;
  Status read = runtime.read_events(session_id, &events);
  if (!read.ok()) {
    // 会话不存在（原版这条路径已经被 gateway 的 agent lookup 挡掉）：
    // 回 not-live-root 而不是协议错误，与 refused 的四支值域一致。
    if (value != nullptr) *value = ResultToJson(Result::Refused("not-live-root"));
    return Status();
  }
  ProjectionState state = InitProjection(0);
  for (const Json& event : events) ApplyEvent(&state, event);

  std::lock_guard<std::mutex> lock(CardMutex(session_id, call_id));
  const Result result = PerformAct(runtime, session_id, call_id, verb, payload, &state);
  if (value != nullptr) *value = ResultToJson(result);
  return Status();
}

}  // namespace actioncards
}  // namespace dsh
