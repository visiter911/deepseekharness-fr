// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/endpoints.h —— actionCards/act 一元端点的处理函数。
//
// 原版位置：node_modules/@deepseek-ai/dsh-action-cards/src/index.ts:341-353（@Remote act）。
// 描述符（可对拍）：lib/typert.remote-client.js:41-135 / lib/typert.host.js:44-133
//   service 'actionCards'，方法 'actionCards/act'
//   parameters（wire 名逐字）：
//     agent   -> wire 'agentId'，source='lookup'（scope.context='agent'，scope.wire='agentId'）
//     callId  -> wire 'callId'（json string）
//     verb    -> wire 'verb'（json string）
//     payload -> wire 'payload'（json object，acceptsUndefined:true）
//   result ActionCardResult（四支 oneOf）。
//
// args 形状：四个参数里 agent 走 lookup（由 gateway 按 agentId 解析），其余三个是
// json —— 落在 wire 上就是**扁平**的 {agentId, callId, verb, payload}，
// 没有 request/_request 包装（与 session/create 的差别正来自描述符本身）。
// 所以注册是 ArgsShape::kFlat。
//
// 与原版的两处能力性偏差（**如实记录，禁止扩散**）：
//   D1 contexts.access：原版 `@Remote` 的 scope.context='agent' 由 gateway 解析出
//      **活着的 root agent**（index.ts:344 的 isLiveRoot 再验一次 origin !== 'subagent'）。
//      本内核没有 Agent 注册表，用「会话存在 + header.origin !== 'subagent'」等价表达
//      （与 questions 的 question_answer.h 第 3 点的 CALLER_NOT_LIVE 等价判据同一条先例）。
//   D2 remoteAccess.allows({kind:'global'})：原版只有 kind 声明了 verbs[x].global 才检查
//      连接是否持有全局访问（index.ts:351）。本内核没有 RemoteAccess 服务，
//      也没有任何 kind 注册，所以这条检查**无处可查** —— 不假装放行，也不假装拒绝：
//      由于零 kind，verbs 恒空，D2 分支不可达。将来有 kind 时必须在装配层补齐。
#pragma once

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace actioncards {

/// actionCards/act 的端点处理函数（Router::Handler 形状：自由函数 + void*）。
///
/// args 是已剥壳的扁平对象 {agentId, callId, verb, payload?}。
/// value 成功时写入 ActionCardResult 的 wire 形状（四支之一）：
///   {status:'accepted'}
///   {status:'settled', decision:{callId,action,phase[,data]}}
///   {status:'refused', reason}
///   {status:'unconfirmed', reason}
/// @param user 未使用（端点不需要 Engine 实例：会话事件经 actioncards::Runtime 端口读）。
///
/// 注意：**任何**拒绝都仍然是 200 + 一个合法的 ActionCardResult（原版 act 的返回值域
/// 里有 refused 这一支），不是协议错误 —— 只有参数形状坏到构造不出调用时才是
/// gateway/arguments-invalid。
Status ActionCardsAct(const Json& args, Json* value, void* user);

}  // namespace actioncards
}  // namespace dsh
