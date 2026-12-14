// SPDX-License-Identifier: Apache-2.0
// src/actioncards/probe/actioncards_probe.cc —— task-160 的验收探针。
//
// 验证三件事（对应作业的「验证」一节）：
//   [A] propose 一张卡 -> 投影产出 proposals（projection.ts:89-111 的全部语义）
//   [B] act('dismiss') -> decisions 更新（index.ts:381-395）
//   [C] 折叠语义：turn/start 清 calls、一轮一张、新卡把未开始的旧卡标 replaced
//       （projection.ts:78-80 / :103 / :104-108）
//
// 为什么探针能单文件编译：本模块只依赖 foundation（见 CMakeLists.txt），
// 事件读写走 actioncards::Runtime 端口 —— 探针自己装一份内存版端口即可。
// 接口与 engine.cc 真机装的那份完全相同（engine_glue.h 的宏），但不需要起 Engine。
#include <cstdio>
#include <string>
#include <utility>
#include <vector>

#include "dsh/actioncards/endpoints.h"
#include "dsh/actioncards/kind.h"
#include "dsh/actioncards/projection.h"
#include "dsh/actioncards/runtime.h"
#include "dsh/actioncards/tool.h"
#include "dsh/actioncards/types.h"

namespace {

int g_failures = 0;
int g_checks = 0;

void Check(bool condition, const char* what) {
  ++g_checks;
  if (condition) {
    std::printf("  ok   %s\n", what);
  } else {
    std::printf("  FAIL %s\n", what);
    ++g_failures;
  }
}

/// 探针的内存事件流（等价于 engine_glue.h 里「磁盘 + pending」的读口）。
struct MemStore {
  std::vector<dsh::Json> events;
  std::string origin;
  bool read_only = false;
  std::int64_t next_seq = 0;

  dsh::actioncards::Runtime Ports() {
    dsh::actioncards::Runtime runtime;
    runtime.read_events = [this](const std::string&, std::vector<dsh::Json>* out) -> dsh::Status {
      *out = events;
      return dsh::Status();
    };
    runtime.append_event = [this](const std::string&, const dsh::Json& event) -> dsh::Status {
      dsh::Json copy = event;
      // 装配层负责分配 seq 与 time（engine_glue.h 的宏）；探针照同一条纪律补上。
      if (copy.find("seq") == nullptr) copy["seq"] = dsh::Json(next_seq);
      if (copy.find("time") == nullptr) copy["time"] = dsh::Json(dsh::actioncards::NowMs());
      ++next_seq;
      events.push_back(std::move(copy));
      return dsh::Status();
    };
    runtime.origin = [this](const std::string&) -> std::string { return origin; };
    runtime.read_only = [this](const std::string&) -> bool { return read_only; };
    return runtime;
  }
};

/// 一条带 data 的事件（turn/start、tool/call、tool/result 共用这一条构造）。
dsh::Json MakeEvent(MemStore* store, const char* type, dsh::JsonObject data) {
  dsh::Json event(dsh::JsonObject{});
  event["type"] = dsh::Json(std::string(type));
  event["seq"] = dsh::Json(store->next_seq);
  event["time"] = dsh::Json(static_cast<std::int64_t>(0));
  event["data"] = dsh::Json(dsh::JsonObject(std::move(data)));
  ++store->next_seq;
  store->events.push_back(event);
  return event;
}

/// turn/start（形状照 agent_loop.cc 的 EmitEvent("turn/start")）。
void PushTurnStart(MemStore* store, std::int64_t turn) {
  dsh::JsonObject data;
  data.emplace_back("turn", dsh::Json(turn));
  MakeEvent(store, "turn/start", std::move(data));
}

/// tool/call（形状照 agent_loop.cc 的 EmitEvent("tool/call")）。
void PushToolCall(MemStore* store, std::int64_t turn, const std::string& call_id,
                  const std::string& name, const std::string& arguments) {
  dsh::JsonObject data;
  data.emplace_back("turn", dsh::Json(turn));
  data.emplace_back("step", dsh::Json(static_cast<std::int64_t>(0)));
  data.emplace_back("callId", dsh::Json(call_id));
  data.emplace_back("name", dsh::Json(name));
  data.emplace_back("arguments", dsh::Json(arguments));
  MakeEvent(store, "tool/call", std::move(data));
}

/// tool/result（形状照 agent_loop.cc 的 commit_tool_result）。
void PushToolResult(MemStore* store, std::int64_t turn, const std::string& call_id,
                    bool is_error) {
  dsh::JsonObject message;
  message.emplace_back("id", dsh::Json("result-" + call_id));
  message.emplace_back("role", dsh::Json(std::string("tool")));
  message.emplace_back("toolCallId", dsh::Json(call_id));
  message.emplace_back("isError", dsh::Json(is_error));
  dsh::JsonObject data;
  data.emplace_back("turn", dsh::Json(turn));
  data.emplace_back("step", dsh::Json(static_cast<std::int64_t>(0)));
  data.emplace_back("message", dsh::Json(dsh::JsonObject(std::move(message))));
  MakeEvent(store, "tool/result", std::move(data));
}

}  // namespace
int main() {
  std::printf("[task-160] actionCards projection + propose_action probe\n");

  // ---- 注册一个最小 kind（只为验证 act 的动词分派；真部署目前零 kind）----
  dsh::actioncards::KindRegistry& registry = dsh::actioncards::KindRegistry::Instance();
  registry.Clear();
  dsh::actioncards::Kind kind;
  kind.action = "probe_action";
  kind.skill = "probe-skill";
  kind.invitation = "Click the card below.";
  kind.verbs["enable"] = dsh::actioncards::Verb{false, true};
  kind.open_phases = {"failed"};
  kind.details = [](const dsh::Json& details, std::string* error) -> bool {
    const dsh::Json* name = details.find("name");
    if (name == nullptr || !name->is_string() || name->as_string().empty()) {
      *error = "Invalid details: details.name: Required";
      return false;
    }
    return true;
  };
  kind.act = [](const dsh::actioncards::Proposal&, const std::string&,
                const std::optional<dsh::actioncards::Fields>&) {
    return dsh::actioncards::Result::Refused("probe: no external state");
  };
  const dsh::Status reg = registry.Register(kind);
  Check(reg.ok(), "[0] kind 注册成功");
  Check(registry.Declares(), "[0] declares=true（注册表非空）");
  const dsh::Status dup = registry.Register(kind);
  Check(!dup.ok(), "[0] 重复注册同一 action 被拒（原版 index.ts:298）");

  // ---- [A] propose 一张卡 -> tool/result 成功 -> 投影产出 proposals ----
  MemStore store;
  dsh::actioncards::SetRuntime(store.Ports());
  PushTurnStart(&store, 1);
  dsh::Json details_value(dsh::JsonObject{{
      "name", dsh::Json(std::string("probe-plugin"))}});
  PushToolCall(&store, 1, "call-1", "propose_action", "") ;
  // 参数用 Json 构造（手拼的 JSON 文本转义风险高，改由 Json 序列化）。
  dsh::JsonObject args_obj;
  args_obj.emplace_back("action", dsh::Json(std::string("probe_action")));
  args_obj.emplace_back("title", dsh::Json(std::string("  Probe card  ")));
  args_obj.emplace_back("brief", dsh::Json(std::string("  Brief text  ")));
  args_obj.emplace_back("details", details_value);
  const dsh::Json args_json(dsh::JsonObject(std::move(args_obj)));
  PushToolCall(&store, 1, "call-2", "propose_action", args_json.dump());

  // 工具执行面：RunProposeAction 读事件流派生 turn/queued/admittedTurn 后跑 propose。
  // 此刻 tool/call 已进流、tool/result 还没进 —— 正是原版 execute 的时序。
  dsh::Json propose_value(dsh::JsonObject{});
  const dsh::Status propose_status =
      dsh::actioncards::RunProposeAction("s-probe", args_json, &propose_value);
  Check(propose_status.ok(), "[A] propose 成功（第 1 轮第 1 张卡）");
  Check(propose_value.get_string("title") == "Probe card",
        "[A] 回执 title 已 trim（原版 index.ts:447 的 title.trim()）");
  Check(propose_value.get_string("action") == "probe_action", "[A] 回执 action 逐字");
  Check(propose_value.get_string("invitation") == "Click the card below.",
        "[A] 回执带 kind 的 invitation");
  PushToolResult(&store, 1, "call-2", false);

  // 投影折叠（原版 projection.ts:75-122）。
  dsh::actioncards::ProjectionState state = dsh::actioncards::InitProjection(0);
  for (const dsh::Json& event : store.events) dsh::actioncards::ApplyEvent(&state, event);
  Check(state.view.proposals.size() == 1, "[A] 投影产出 1 条 proposal");
  const auto it = state.view.proposals.find("call-2");
  Check(it != state.view.proposals.end(), "[A] proposal 以 callId 为键");
  if (it != state.view.proposals.end()) {
    Check(it->second.action == "probe_action", "[A] action 逐字保留");
    Check(it->second.title == "Probe card", "[A] 投影里的 title 已 trim");
    Check(it->second.brief == "Brief text", "[A] 投影里的 brief 已 trim");
    Check(it->second.turn == 1, "[A] turn 取自 tool/call 事件");
    Check(it->second.details.is_object(), "[A] details 原样保留为对象");
  }
  Check(state.admitted_turn.has_value() && state.admitted_turn.value() == 1,
        "[A] admittedTurn 记为 1（一轮一张的判据）");
  Check(state.view.decisions.empty(), "[A] 初次受理不产生任何 decision");

  // ---- 投影 wire 值（进 session/list 的 projections.values.actionCards）----
  const dsh::Json wire = dsh::actioncards::ProjectionWireValue(state);
  Check(wire.is_object(), "[A] wire 值是对象");
  Check(wire.find("proposals") != nullptr && wire.find("decisions") != nullptr,
        "[A] wire 值恰好含 proposals/decisions 两键（types.ts:40-43）");
  std::printf("  [A] wire = %s\n", wire.dump().c_str());

  // ---- [B] act('dismiss') -> decisions 更新（index.ts:381-395）----
  dsh::JsonObject act_args;
  act_args.emplace_back("agentId", dsh::Json(std::string("s-probe")));
  act_args.emplace_back("callId", dsh::Json(std::string("call-2")));
  act_args.emplace_back("verb", dsh::Json(std::string("dismiss")));
  dsh::Json act_result(dsh::JsonObject{});
  const dsh::Status act_status =
      dsh::actioncards::ActionCardsAct(dsh::Json(dsh::JsonObject(std::move(act_args))),
                                       &act_result, nullptr);
  Check(act_status.ok(), "[B] dismiss 端点成功（拒绝仍是合法 ActionCardResult）");
  Check(act_result.get_string("status") == "settled",
        "[B] dismiss 回 status=settled（index.ts:394）");
  const dsh::Json* decision = act_result.find("decision");
  Check(decision != nullptr && decision->is_object(), "[B] settled 带 decision 对象");
  if (decision != nullptr) {
    Check(decision->get_string("callId") == "call-2", "[B] decision.callId 是那张卡的 callId");
    Check(decision->get_string("action") == "probe_action", "[B] decision.action 逐字");
    Check(decision->get_string("phase") == "dismissed",
          "[B] phase=dismissed（index.ts:392 的共享 phase）");
  }

  // 决策必须真的进了事件流（appendPluginRecord 的等价物），投影才看得到。
  const std::size_t before = store.events.size();
  Check(before >= 1, "[B] 决策已落进事件流");
  const dsh::Json& record = store.events.back();
  Check(record.get_string("type") == "plugin:action-cards/decision",
        "[B] 决策记录的事件类型逐字（types.ts:70 的 PluginRecordMap 键）");
  Check(record.get_bool("ignorable", false),
        "[B] 决策记录标 ignorable=true（appendPluginRecord 的要求）");

  // 重新折叠：decisions 里应出现 dismissed（投影 default 分支，projection.ts:112-120）。
  dsh::actioncards::ProjectionState after = dsh::actioncards::InitProjection(0);
  for (const dsh::Json& event : store.events) dsh::actioncards::ApplyEvent(&after, event);
  Check(after.view.decisions.size() == 1, "[B] 折叠后 decisions 有 1 条");
  const auto dit = after.view.decisions.find("call-2");
  Check(dit != after.view.decisions.end(), "[B] decision 以 callId 为键");
  if (dit != after.view.decisions.end()) {
    Check(dit->second.phase == "dismissed", "[B] 投影里的 phase=dismissed");
    Check(dit->second.action == "probe_action", "[B] 投影里的 action 仍在");
  }
  Check(after.pending_status.size() == 1,
        "[B] pendingStatus 记下这条决策的 seq（index.ts:（projection.ts:119）");

  // ---- [C] 折叠语义逐条（projection.ts 的三处关键短路）----

  // C1：turn/start 清 calls —— 没有结果的调用永远不会成为卡片（projection.ts:78-80）。
  {
    dsh::actioncards::ProjectionState c1 = dsh::actioncards::InitProjection(0);
    dsh::actioncards::ApplyEvent(&c1, MakeEvent(&store, "turn/start", dsh::JsonObject{{
        "turn", dsh::Json(static_cast<std::int64_t>(2))}}));
    Check(c1.calls.empty(), "[C1] turn/start 之前没有未决调用，calls 保持空");
  }

  // C2：一轮一张 —— 同一轮第二张卡不落（projection.ts:99-103 的 admittedTurn 短路）。
  {
    MemStore two;
    PushTurnStart(&two, 1);
    PushToolCall(&two, 1, "a1", "propose_action", args_json.dump());
    PushToolResult(&two, 1, "a1", false);
    PushToolCall(&two, 1, "a2", "propose_action", args_json.dump());
    PushToolResult(&two, 1, "a2", false);
    dsh::actioncards::ProjectionState st = dsh::actioncards::InitProjection(0);
    for (const dsh::Json& event : two.events) dsh::actioncards::ApplyEvent(&st, event);
    Check(st.view.proposals.size() == 1, "[C2] 同一轮只受理一张卡");
    Check(st.view.proposals.count("a1") == 1 && st.view.proposals.count("a2") == 0,
          "[C2] 先到者赢（a1 在、a2 不在）");
  }

  // C3：失败的结果不落卡（projection.ts:103 的 isError 短路）。
  {
    MemStore bad;
    PushTurnStart(&bad, 1);
    PushToolCall(&bad, 1, "b1", "propose_action", args_json.dump());
    PushToolResult(&bad, 1, "b1", true);
    dsh::actioncards::ProjectionState st = dsh::actioncards::InitProjection(0);
    for (const dsh::Json& event : bad.events) dsh::actioncards::ApplyEvent(&st, event);
    Check(st.view.proposals.empty(), "[C3] isError 的结果不产生卡片");
    Check(!st.admitted_turn.has_value(), "[C3] 失败不占用本轮受理名额");
  }

  // C4：新卡把未开始的旧卡标 replaced（projection.ts:104-108），且不覆盖已有 decision。
  {
    MemStore rep;
    PushTurnStart(&rep, 1);
    PushToolCall(&rep, 1, "r1", "propose_action", args_json.dump());
    PushToolResult(&rep, 1, "r1", false);
    PushTurnStart(&rep, 2);
    PushToolCall(&rep, 2, "r2", "propose_action", args_json.dump());
    PushToolResult(&rep, 2, "r2", false);
    dsh::actioncards::ProjectionState st = dsh::actioncards::InitProjection(0);
    for (const dsh::Json& event : rep.events) dsh::actioncards::ApplyEvent(&st, event);
    Check(st.view.proposals.size() == 2, "[C4] 两轮两张卡都在 proposals 里");
    const auto r1 = st.view.decisions.find("r1");
    Check(r1 != st.view.decisions.end() && r1->second.phase == "replaced",
          "[C4] 未开始的旧卡被标 replaced（phase 由投影推导，从不记录）");
    Check(st.view.decisions.find("r2") == st.view.decisions.end(),
          "[C4] 新卡自身没有 decision");
  }

  // C5：坏的参数 JSON 不落卡（projection.ts:92-95 的 try/catch 语义）。
  {
    MemStore malformed;
    PushTurnStart(&malformed, 1);
    PushToolCall(&malformed, 1, "m1", "propose_action", "{not json");
    PushToolResult(&malformed, 1, "m1", false);
    dsh::actioncards::ProjectionState st = dsh::actioncards::InitProjection(0);
    for (const dsh::Json& event : malformed.events) dsh::actioncards::ApplyEvent(&st, event);
    Check(st.view.proposals.empty(), "[C5] 模型给的坏 JSON 不产生卡片");
  }

  // C6：空标题不落卡（projection.ts:14-19 的 title.trim().min(1)）。
  {
    MemStore blank;
    PushTurnStart(&blank, 1);
    dsh::JsonObject blank_args;
    blank_args.emplace_back("action", dsh::Json(std::string("probe_action")));
    blank_args.emplace_back("title", dsh::Json(std::string("   ")));
    blank_args.emplace_back("brief", dsh::Json(std::string("brief")));
    blank_args.emplace_back("details", details_value);
    PushToolCall(&blank, 1, "n1", "propose_action",
                 dsh::Json(dsh::JsonObject(std::move(blank_args))).dump());
    PushToolResult(&blank, 1, "n1", false);
    dsh::actioncards::ProjectionState st = dsh::actioncards::InitProjection(0);
    for (const dsh::Json& event : blank.events) dsh::actioncards::ApplyEvent(&st, event);
    Check(st.view.proposals.empty(), "[C6] 空标题不产生卡片");
  }

  // ---- [D] act 的拒绝分支（四支 ActionCardResult 的 refused 那支）----
  {
    dsh::JsonObject unknown_args;
    unknown_args.emplace_back("agentId", dsh::Json(std::string("s-probe")));
    unknown_args.emplace_back("callId", dsh::Json(std::string("no-such-card")));
    unknown_args.emplace_back("verb", dsh::Json(std::string("dismiss")));
    dsh::Json refused_result(dsh::JsonObject{});
    dsh::actioncards::ActionCardsAct(dsh::Json(dsh::JsonObject(std::move(unknown_args))),
                                     &refused_result, nullptr);
    Check(refused_result.get_string("status") == "refused",
          "[D] 未知卡片回 status=refused");
    Check(refused_result.get_string("reason") == "unknown",
          "[D] reason=unknown（index.ts:346）");
  }

  {
    dsh::JsonObject verb_args;
    verb_args.emplace_back("agentId", dsh::Json(std::string("s-probe")));
    verb_args.emplace_back("callId", dsh::Json(std::string("call-2")));
    verb_args.emplace_back("verb", dsh::Json(std::string("bogus-verb")));
    dsh::Json verb_result(dsh::JsonObject{});
    dsh::actioncards::ActionCardsAct(dsh::Json(dsh::JsonObject(std::move(verb_args))),
                                     &verb_result, nullptr);
    Check(verb_result.get_string("status") == "refused",
          "[D] 未登记的动词回 status=refused");
    Check(verb_result.get_string("reason") == "unavailable",
          "[D] reason=unavailable（index.ts:350）");
  }

  // subagent 会话不是活根（index.ts:344 的 isLiveRoot，端点侧 D1 的等价判据）。
  {
    MemStore sub;
    sub.origin = "subagent";
    dsh::actioncards::SetRuntime(sub.Ports());
    dsh::JsonObject sub_args;
    sub_args.emplace_back("agentId", dsh::Json(std::string("s-probe")));
    sub_args.emplace_back("callId", dsh::Json(std::string("call-2")));
    sub_args.emplace_back("verb", dsh::Json(std::string("dismiss")));
    dsh::Json sub_result(dsh::JsonObject{});
    dsh::actioncards::ActionCardsAct(dsh::Json(dsh::JsonObject(std::move(sub_args))),
                                     &sub_result, nullptr);
    Check(sub_result.get_string("reason") == "not-live-root",
          "[D] subagent 会话回 refused(not-live-root)");
  }

  // ---- [E] propose 的拒绝链（原版 index.ts:429-445 的六条）----
  {
    // E1：未知 action（ACTION_CARD_UNKNOWN，:434）
    dsh::actioncards::SetRuntime(store.Ports());
    dsh::JsonObject e1_args;
    e1_args.emplace_back("action", dsh::Json(std::string("no-such-action")));
    e1_args.emplace_back("title", dsh::Json(std::string("t")));
    e1_args.emplace_back("brief", dsh::Json(std::string("b")));
    e1_args.emplace_back("details", details_value);
    dsh::Json e1_value(dsh::JsonObject{});
    const dsh::Status e1 = dsh::actioncards::RunPropose(
        "s-probe", dsh::Json(dsh::JsonObject(std::move(e1_args))), 3, -1, 0, -1, "", &e1_value);
    Check(!e1.ok(), "[E1] 未知 action 被拒");
    if (!e1.ok()) {
      dsh::Json info;
      dsh::Json::Parse(e1.details(), &info);
      Check(info.get_string("code") == "ACTION_CARD_UNKNOWN",
            "[E1] 错误身份 code=ACTION_CARD_UNKNOWN（tool/result 的 data.error）");
      Check(info.get_string("name") == "ActionCardError", "[E1] 错误身份 name=ActionCardError");
    }

    // E2：空标题（ACTION_CARD_BLANK，:440）
    dsh::JsonObject e2_args;
    e2_args.emplace_back("action", dsh::Json(std::string("probe_action")));
    e2_args.emplace_back("title", dsh::Json(std::string("   ")));
    e2_args.emplace_back("brief", dsh::Json(std::string("b")));
    e2_args.emplace_back("details", details_value);
    dsh::Json e2_value(dsh::JsonObject{});
    const dsh::Status e2 = dsh::actioncards::RunPropose(
        "s-probe", dsh::Json(dsh::JsonObject(std::move(e2_args))), 3, -1, 0, -1, "", &e2_value);
    Check(!e2.ok(), "[E2] 空标题被拒");

    // E3：details 不过 kind 的 schema（ACTION_CARD_DETAILS，:442）
    dsh::JsonObject e3_args;
    e3_args.emplace_back("action", dsh::Json(std::string("probe_action")));
    e3_args.emplace_back("title", dsh::Json(std::string("t")));
    e3_args.emplace_back("brief", dsh::Json(std::string("b")));
    e3_args.emplace_back("details", dsh::Json(dsh::JsonObject{}));
    dsh::Json e3_value(dsh::JsonObject{});
    const dsh::Status e3 = dsh::actioncards::RunPropose(
        "s-probe", dsh::Json(dsh::JsonObject(std::move(e3_args))), 3, -1, 0, -1, "", &e3_value);
    Check(!e3.ok(), "[E3] details 不合 kind 的 schema 被拒");

    // E4：同一轮第二张（ACTION_CARD_LIMIT，:443-445）
    dsh::JsonObject e4_args;
    e4_args.emplace_back("action", dsh::Json(std::string("probe_action")));
    e4_args.emplace_back("title", dsh::Json(std::string("t")));
    e4_args.emplace_back("brief", dsh::Json(std::string("b")));
    e4_args.emplace_back("details", details_value);
    dsh::Json e4_value(dsh::JsonObject{});
    const dsh::Status e4 = dsh::actioncards::RunPropose(
        "s-probe", dsh::Json(dsh::JsonObject(std::move(e4_args))), 1, 1, 0, -1, "", &e4_value);
    Check(!e4.ok(), "[E4] 同一轮第二张卡被拒");

    // E5：subagent 会话（ACTION_CARD_ROOT，:428）
    dsh::Json e5_value(dsh::JsonObject{});
    const dsh::Status e5 = dsh::actioncards::RunPropose(
        "s-probe", args_json, 1, -1, 0, -1, "subagent", &e5_value);
    Check(!e5.ok(), "[E5] subagent 会话不能出卡");

    // E6：队列超限（ACTION_CARD_QUEUED，:429-431）
    dsh::Json e6_value(dsh::JsonObject{});
    const dsh::Status e6 = dsh::actioncards::RunPropose(
        "s-probe", args_json, 1, -1, 2, -1, "", &e6_value);
    Check(!e6.ok(), "[E6] 队列 >= queuedMessageLimit(2) 时拒发");
  }

  // ---- [F] 工具声明形状（原版 index.ts:196-215）----
  {
    const dsh::Json decl = dsh::actioncards::ProposeActionDeclaration();
    Check(decl.get_string("type") == "function", "[F] 声明是 OpenAI function 形状");
    const dsh::Json* fn = decl.find("function");
    Check(fn != nullptr, "[F] 声明带 function 键");
    if (fn != nullptr) {
      Check(fn->get_string("name") == "propose_action", "[F] 工具名逐字 propose_action");
      Check(fn->get_string("description").find("Show the user one optional action card") == 0,
            "[F] description 逐字（index.ts:198）");
      const dsh::Json* params = fn->find("parameters");
      Check(params != nullptr, "[F] 声明带 parameters");
      if (params != nullptr) {
        const dsh::Json* props = params->find("properties");
        Check(props != nullptr, "[F] parameters 带 properties");
        if (props != nullptr) {
          Check(props->find("action") != nullptr && props->find("title") != nullptr &&
                props->find("brief") != nullptr && props->find("details") != nullptr,
                "[F] 四个参数齐全（action/title/brief/details）");
        }
        const dsh::Json* required = params->find("required");
        Check(required != nullptr && required->is_array() && required->array().size() == 4,
              "[F] 四个参数全部必填（index.ts:199-204）");
      }
    }
  }

  registry.Clear();
  dsh::actioncards::SetRuntime(dsh::actioncards::Runtime{});

  std::printf("[task-160] checks=%d failures=%d\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
