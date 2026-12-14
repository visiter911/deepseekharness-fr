// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/tool.h —— propose_action 的执行面与结果渲染。
//
// 原版位置：node_modules/@deepseek-ai/dsh-action-cards/src/index.ts
//   declare :196-215 / execute :214 / propose :419-448 / output.render :212
//   （拒绝链与声明面分别在 kind.cc 的 RunPropose / ProposeActionDeclaration）
//
// 装配层用法（engine.cc 的 call_tool 分发器里两行 + list_tools 里一行）：
//   if (name == kProposeAction) return dsh::actioncards::RunProposeActionTool(session_id, args, result);
//   tools.push_back(dsh::actioncards::ProposeActionDeclaration());
// 具体接线行号见报告。
#pragma once

#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace actioncards {

/// 执行一次 propose_action（原版 execute -> propose）。
///
/// @param session_id 发起调用的会话（原版 exec.agent 的归属）
/// @param args 工具参数（action/title/brief/details）
/// @param value 成功时写入 {action, title, invitation}（原版 index.ts:205-211 的 output.schema）
/// @returns 失败时 Status 的 message 就是模型可见那句（AgentLoop 会加 `Error: ` 前缀，
///          与原版 pipeline.ts:719-726 一致），details 带 {ActionCardError, ACTION_CARD_*}。
Status RunProposeAction(const std::string& session_id, const Json& args, Json* value);

/// 工具结果文本（原版 output.render，index.ts:212）。
std::string RenderProposeResult(const Json& value);

}  // namespace actioncards
}  // namespace dsh
