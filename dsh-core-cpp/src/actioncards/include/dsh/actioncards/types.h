// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/types.h —— 操作卡片（action cards）的四个数据型。
//
// 原版位置：node_modules/@deepseek-ai/dsh-action-cards/src/types.ts（全 79 行）
//   ActionCardFields   :9        Readonly<Record<string, JsonValue>>
//   ActionCardProposal :12-24    {callId, turn, action, title, brief, details}
//   ActionCardDecision :31-37    {callId, action, phase, data?}
//   ActionCardView     :40-43    {proposals, decisions}（按 call id 索引）
//   ActionCardResult   :51-55    四 status：accepted / settled / refused / unconfirmed
//
// 三个 JSON 型在 C++ 里一律用 Json 原样承载（对象），不另造结构体：
// 原版 details/data 的键值由**每个 kind 自己**校验（types.ts:8 的注释
// "each kind validates its own fields"），内核照抄一份字段表只会与 kind 漂移。
#pragma once

#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <utility>

#include "dsh/core/json.h"

namespace dsh {
namespace actioncards {

/// kind 自定义的 JSON 字段（原版 types.ts:9 的 ActionCardFields）。
/// 恒为 JSON 对象；空对象表示「没有字段」。
using Fields = Json;

/// 一张被受理的卡片（原版 types.ts:11-24 的 ActionCardProposal）。
struct Proposal {
  /// 记录在案的 propose_action 调用 id（原版 callId: ToolCallId）。
  std::string call_id;
  /// 卡片跟随的那一轮（原版 turn）。非负整数。
  std::int64_t turn = 0;
  /// 已注册的 kind 名（原版 action）。
  std::string action;
  /// 卡片标题（原版 title；已 trim，见 projection.cc 的 argumentsSchema 注释）。
  std::string title;
  /// 这张卡做什么，用用户的语言写（原版 brief；已 trim）。
  std::string brief;
  /// kind 自己的字段（原版 details）。
  Fields details;
};

/// 一张卡片的最新状态（原版 types.ts:31-37 的 ActionCardDecision）。
///
/// phase 由 kind 自己定义；`dismissed` 是共享的；`replaced` 由投影从日志推导、
/// 从不记录（types.ts:28-30 与 projection.ts:106-108）。
struct Decision {
  std::string call_id;
  std::string action;
  std::string phase;
  /// kind 自定义字段（如选定的位置、创建出的包）；缺省表示原版 data === undefined。
  std::optional<Fields> data;
};

/// 打开会话内的提案与决定，按 call id 索引（原版 types.ts:40-43 的 ActionCardView）。
struct View {
  std::map<std::string, Proposal> proposals;
  std::map<std::string, Decision> decisions;
};

/// 用户动作的结果状态（原版 types.ts:45-55 的四个 status）。
enum class ResultStatus {
  kAccepted,     ///< accepted：已受理，后台工作自己记录进度
  kSettled,      ///< settled：现在生效的决定
  kRefused,      ///< refused：什么都没改
  kUnconfirmed,  ///< unconfirmed：结果丢在卸载中的宿主手里
};

/// 用户动作的结果（原版 types.ts:51-55 的 ActionCardResult）。
struct Result {
  ResultStatus status = ResultStatus::kRefused;
  /// 仅 kSettled 有（原版 {status:'settled', decision}）。
  std::optional<Decision> decision;
  /// 仅 kRefused / kUnconfirmed 有（原版 {status, reason}）。
  std::string reason;

  static Result Accepted() { Result r; r.status = ResultStatus::kAccepted; return r; }
  static Result Settled(Decision d) { Result r; r.status = ResultStatus::kSettled; r.decision = std::move(d); return r; }
  static Result Refused(std::string reason) { Result r; r.status = ResultStatus::kRefused; r.reason = std::move(reason); return r; }
  static Result Unconfirmed(std::string reason) { Result r; r.status = ResultStatus::kUnconfirmed; r.reason = std::move(reason); return r; }
};

/// 原版 ResultStatus 的 wire 字符串（types.ts:52-55 的字面量）。
const char* ResultStatusName(ResultStatus status);

/// 结果 → wire 形状（typert.remote-client.js:15-31 的 oneOf 四支，逐字段）。
Json ResultToJson(const Result& result);

/// 决定 → wire 形状（ActionCardDecision：callId/action/phase[,data]；
/// data 只在存在时展开，对应 schema 的 'data' ... optional）。
Json DecisionToJson(const Decision& decision);

/// 提案 → wire 形状（ActionCardProposal：callId/turn/action/title/brief/details）。
Json ProposalToJson(const Proposal& proposal);

/// 视图 → wire 形状（投影的 wire 值就是 state.view，见 projection.ts:123）。
Json ViewToJson(const View& view);

}  // namespace actioncards
}  // namespace dsh
