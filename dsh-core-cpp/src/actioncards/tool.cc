// SPDX-License-Identifier: Apache-2.0
// src/actioncards/tool.cc —— propose_action 的执行面（装配层只转发一行）。
//
// 原版执行链（node_modules/@deepseek-ai/dsh-action-cards/src/index.ts）：
//   declare  :196-215（声明面在 kind.cc 的 ProposeActionDeclaration）
//   execute  :214（(args, exec) => Promise.resolve(this.propose(args, exec))）
//   propose  :419-448（拒绝链在 kind.cc 的 RunPropose）
//   output   :205-212（schema {action,title,invitation}；render 文本 :212）
//   工具结果文本（output.render，index.ts:212）：
//     `Card shown below your answer. Do not restate it. ${value.invitation}`
//   失败文本（pipeline.ts:719-726）：`Error: <message>`，isError=true。
//
// 为什么需要本文件单独一层：Engine::RunPrompt 的 call_tool 是同步的，而 propose 需要
// 「本会话的事件流」（取本轮 turn、已受理轮、queued 计数）—— 那份状态由投影折叠得出。
// 本文件只做「读事件 -> 折出需要的三个数 -> 调 RunPropose -> 包信封」，
// 不做任何自创的额外判断。
#include "dsh/actioncards/tool.h"

#include "dsh/actioncards/kind.h"
#include "dsh/actioncards/projection.h"
#include "dsh/actioncards/runtime.h"

namespace dsh {
namespace actioncards {

namespace {

/// 从事件流派生「当前轮」（原版 ctx.agents.turnBoundaryOf(session).lastTurn，
/// index.ts:435）。本内核没有那个服务，所以按日志取：最后一条带 turn 的
/// 事件（turn/start / turn/end / step/start / assistant/message / tool/call）。
/// 取不到时是 0（与投影的 turn 缺省同口径）。
std::int64_t DeriveCurrentTurn(const std::vector<Json>& events) {
  std::int64_t turn = 0;
  for (const Json& event : events) {
    const std::string type = event.get_string("type");
    if (type != "turn/start" && type != "turn/end" && type != "step/start" && type != "step/end" &&
        type != "assistant/message" && type != "tool/call" && type != "tool/result") {
      continue;
    }
    const Json* data = event.find("data");
    if (data == nullptr || !data->is_object()) continue;
    const Json* t = data->find("turn");
    if (t == nullptr || !t->is_number()) continue;
    const std::int64_t value = t->as_int64(turn);
    if (value > turn) turn = value;
  }
  return turn;
}

}  // namespace

Status RunProposeAction(const std::string& session_id, const Json& args, Json* value) {
  const Runtime runtime = GetRuntime();
  std::vector<Json> events;
  std::int64_t queued = 0;
  std::int64_t accepted_turn = -1;
  std::string origin;
  if (runtime.ready()) {
    Status read = runtime.read_events(session_id, &events);
    if (!read.ok()) return read;
    origin = runtime.origin(session_id);
  } else {
    // 端口没装（Engine 未 Start / 已 Stop）：**显式失败**，绝不假装提案成功 ——
    // 那会在 UI 上留下一张日志里不存在的卡片（投影按日志重建，永远看不到它）。
    return Status::Error(ErrorCode::kGatewayInternal,
                         "action card runtime is not available",
                         Json(JsonObject{{"name", Json(std::string(kActionCardErrorName))},
                                          {"code", Json(std::string("ACTION_CARD_UNAVAILABLE"))}})
                             .dump());
  }
  // 折叠投影：只需要 admittedTurn / queued 两个内部量（其余是 wire 值，本工具不读）。
  ProjectionState state = InitProjection(0);
  for (const Json& event : events) ApplyEvent(&state, event);
  queued = state.queued;
  const std::int64_t current_turn = DeriveCurrentTurn(events);
  // 原版 index.ts:443 的 accepted.get(agent)?.turn：本内核没有进程内 accepted 表
  // （它本来只为「同一轮第二次调用」服务，而投影的 admittedTurn 已经能判同一件事，
  //  见 projection.ts:99-103 的 admittedTurn 短路）。为不引入两份状态，这里把
  //  accepted_turn 恒填 -1，让判定只剩日志派生的那一份（唯一真源）。
  (void)accepted_turn;
  const std::int64_t admitted_turn =
      state.admitted_turn.has_value() ? state.admitted_turn.value() : -1;
  return RunPropose(session_id, args, current_turn, admitted_turn, queued, -1, origin, value);
}

std::string RenderProposeResult(const Json& value) {
  // 原版 index.ts:212 的 output.render（逐字，含那块不重复卡片的要求）。
  const std::string invitation = value.get_string("invitation");
  return "Card shown below your answer. Do not restate it. " + invitation;
}

}  // namespace actioncards
}  // namespace dsh
