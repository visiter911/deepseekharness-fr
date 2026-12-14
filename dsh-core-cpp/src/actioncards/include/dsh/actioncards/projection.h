// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/projection.h —— actionCards 投影（纯折叠）。
//
// 原版位置：node_modules/@deepseek-ai/dsh-action-cards/src/projection.ts（全 124 行）
//   PROPOSE_ACTION            :8        模型侧工具名常量
//   fieldsSchema              :11       z.record(z.string(), z.json())
//   argumentsSchema           :14-19    action/title/brief/details 四键
//   proposalSchema            :21-28    .strict()
//   decisionSchema            :31-36    .strict()
//   viewSchema                :38-41
//   stateSchema               :43-55    inheritedEventCount/view/calls/admittedTurn/
//                                       pendingStatus/queued
//   actionCardProjection      :70-124   key:'actionCards' stateVersion:2
//                                       init(:72-74) apply(:75-122) wire(:123)
//
// 本文件只做 apply 那一半，逐行照抄 :75-122 的十个分支（见 projection.cc）。
// 与本内核的一处**口径声明**（不是偏差，是同一语义的不同表达）：
//   原版 apply 的第一句 `if (event.seq < state.inheritedEventCount) return state`
//   依赖「fork 继承的事件前缀」。本内核的 fork（session/fork）目前是复制事件流
//   而没有 isSeeded 计数概念，所以本折叠状态一律以 inheritedEventCount = 0 起步；
//   ApplyEvent 仍然照抄那条判定（seq < inheritedEventCount 才跳过），因此将来接上
//   seed 前缀时不需要改折叠逻辑，只要构造时传真实值。
#pragma once

#include <cstdint>
#include <map>
#include <optional>
#include <string>

#include "dsh/actioncards/types.h"
#include "dsh/core/json.h"

namespace dsh {
namespace actioncards {

/// 模型侧工具名（原版 projection.ts:8）。
inline constexpr const char* kProposeAction = "propose_action";

/// 决策记录的事件类型（原版 types.ts:70 的 PluginRecordMap 键；
/// appendPluginRecord 的 type 参数，见 dsh-session/src/index.ts:498-504）。
inline constexpr const char* kDecisionRecordType = "plugin:action-cards/decision";

/// 折叠状态（原版 projection.ts:43-55 的 stateSchema）。
///
/// wire 值就是 view（projection.ts:123 的 `wire: {..., view: (state) => state.view}`），
/// 其余五项是折叠内部状态、不进 wire。
struct ProjectionState {
  /// fork 继承的前缀长度：继承来的事件不产生提案/决定（projection.ts:44-45）。
  std::int64_t inherited_event_count = 0;
  /// 已经产出的提案与决定（wire 值就是它）。
  View view;
  /// 开着的这一轮里**还没有结果**的 propose_action 调用（projection.ts:47-48）。
  /// 值不含 callId（那是 map 的键），与原版 proposalSchema.omit({callId:true}) 同形。
  std::map<std::string, Proposal> calls;
  /// 最近一次被受理提案所在的轮；该轮之后的调用不再出卡（projection.ts:49-50）。
  std::optional<std::int64_t> admitted_turn;
  /// 还没报给模型的决策，按 call id 索引，值是记录所在事件的 seq
  /// （projection.ts:51-52）。
  std::map<std::string, std::int64_t> pending_status;
  /// 仍然排在后续轮次里的用户消息数，由 inbox splice 折出
  /// （projection.ts:53-54；卡片工具拿它跟上限比较）。
  std::int64_t queued = 0;
};

/// 初值（projection.ts:72-74）。
/// @param inherited_event_count 原版 init 的第二个参数；本内核传 0。
ProjectionState InitProjection(std::int64_t inherited_event_count);

/// 折叠一条事件（projection.ts:75-122 的 apply，逐分支照抄）。
///
/// 输入是一条完整的会话事件（含 type/seq/data），与原版 `SessionEvent` 同形；
/// 本函数**不改** 传入的 event，只改 state。未知事件类型一律返回（对应原版
/// apply 的 default 分支：只认 plugin record，其余跳过）。
/// @param state 折叠累加器（就地更新）
/// @param event 会话事件（{type, seq, data}；surfaceOp 等信封字段不读）
void ApplyEvent(ProjectionState* state, const Json& event);

/// 投影的 wire 值（projection.ts:123 的 view）。
///
/// **渠道口径（照原版，务必别再改回去）**：原版这个单元声明了 `wire.summary = false`
/// （projection.ts:123 的 `wire: { summary: false, ... }`），其类型标记是
/// `SessionProjectionSummaryExcluded`（types.ts:24-33、:74-77）。含义是
/// 「**不进** Session 摘要载荷（session/list 的行以及任何其它 summary 读）」
/// —— 宿主 deriveSummaryKeys 里 `if (!registration.def.wire.summary) continue`
/// （dsh-session-projection/src/index.ts:580）会把它从摘要键集里剔掉。
/// 它只走**非摘要**那条通道：session/follow 的 projections baseline / 推送帧
/// （client 侧 ProjectionValueStore 的 sequenced 行，projection-store.ts:52-57、
///  :68-70），客户端再经 useProjection('actionCards') 读（Card.tsx:88）。
///
/// 所以本内核**不会**把 actionCards 塞进 session/list 的 projections.values ——
/// 那会与上面的原版声明相反。接真通道的调用点见报告（归 task-155 的文件范围）。
Json ProjectionWireValue(const ProjectionState& state);

/// 从一条会话的事件流派生 actionCards 投影的 wire 值。
///
/// 这是给**投影推送通道**（session/follow 的 projections baseline）用的一站式入口：
/// 内部读 actioncards::Runtime 的 read_events 端口、InitProjection + 逐条 ApplyEvent、
/// 返回 ProjectionWireValue。
///
/// @param session_id 会话 id
/// @param value 成功时写入 wire 值 {proposals, decisions}
/// @param inherited_event_count fork 继承的前缀长度（本内核传 0，见文件头的口径声明）
/// @returns 会话不存在或端口未装时返回非 ok 的 Status（调用方据此决定是否省略该键；
///          原版「能力缺席」的表示正是**键不存在**，见 projection-store.ts:55-56）。
Status ProjectionValuesOf(const std::string& session_id, Json* value,
                          std::int64_t inherited_event_count = 0);

}  // namespace actioncards
}  // namespace dsh
