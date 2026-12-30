// SPDX-License-Identifier: Apache-2.0
// src/core/subagent_ops.h —— 子代理（原版 dsh-subagent + dsh-tool-subagent）的 S1-a 装配层。
//
// 本切片只做「spawn 语义的最小闭环」：模型调一次 subagent -> 建一个**独立会话**
// （origin=subagent、零父上下文）-> 该会话在自己的线程上跑一轮（含工具循环）->
// 结束后向**父会话**写一条 `user/message`，其 `source.kind = 'subagent-settled'`。
//
// 刻意**不做**（留给后续切片，见 notes/subagent-mvp-plan.md）：
//   * list_agents / send_message / wait_agent / interrupt_agent；
//   * maxActiveSubagents 名额池、maxDepth；
//   * subagent/descriptor 与 subagent/catalog 两个 log-only 事件（切片 B）；
//   * fork 型子级（seed 父日志前缀）——本切片恒为零父上下文。
//
// 线程纪律（本文件最重要的一节）：
//   * 派发是**异步**的：工具调用立刻返回子会话名，父线程**绝不** sleep/wait 子线程。
//     原版语义就是「immediately returns its name」（tool-subagent/src/index.ts:227-231），
//     父的一轮照常继续；子结果以后续事件的形式回到父会话。
//   * 子会话必须**先占 SessionRunGate** 再起线程（与 endpoints.cc:986-1000 的用户投递
//     同一条纪律：闸在起线程之前占住，否则两个 driver 会同时写一份日志）。
//   * 线程句柄登记在 Engine 上，Stop() 时 join（不留 detached 悬空线程）。
#pragma once

#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace subagent {

/// 工具名。原版 `tool-subagent` 的 `toolName` 默认值就是这个（index.ts:88）。
extern const char* const kToolName;

/// 是否为本模块的委派工具名（装配层据此转发一行）。
bool IsSubagentTool(const std::string& name);

/// 是否为 `list_agents`（同上，另一条装配转发）。
bool IsListAgentsTool(const std::string& name);

/// 树容量上限（原版 `maxActiveSubagents` 默认 8，manager.ts:791-798 的 rootPool 按树根分池）。
constexpr int kMaxActiveSubagents = 8;

// ---------------------------------------------------------------- fork 继承点（P3）
//
// 上游依据：dsh-v0.4.0-rc.1 的 0e637d5766「fork 时继承本轮已完成步骤的上下文 (#11034)」
// 最终形态（该提交中途引入过 FORK_REQUIRES_ACTIVE_STEP，**随后在同一个提交里被移除**，
// 改为「插件在 step 外 fork 也允许」），所以本内核**不实现**那个错误码。
//   manager.ts 的 forkPoint：
//     const { openTurnStartSeq, lastStepBoundary: step } = turnBoundaryOf(session)
//     const inStep = openTurnStartSeq !== null && step?.kind === 'start' && step.seq > openTurnStartSeq
//     const end = inStep ? step.seq : session.seq
//     return end === 0 ? null : SessionSeq(end - 1)
// 语义：
//   * **父在某个 step 内**（已有 step/start 且它开在当前的 turn/start 之后）：
//     子级继承到该 step/start **之前**的一切 —— 即「本轮已完成的步骤」，把当前这步
//     的整个工具批（与它之后的事件）留给父级独占；
//   * **父不在 step 内**（空闲/轮间/首轮尚未开始）：继承到**最新事件**为止 ——
//     包括本轮已结束的步骤、以及轮间发生的压缩等。
//   * 一个事件都没有（end == 0）：不继承（新子级）。
/// 实现住在 src/subagent 的独立小库（dsh_subagentfork，头文件
/// dsh/subagentfork/fork_cut.h）：core 目标在 MSVC 下编不了，抽成独立库才能被
/// dsh_tests 链接到。engine 侧调用时直接 include 那个头文件（见 engine.cc），
/// 本头文件**不再依赖它**（core 的部分消费方没有那条 include 路径）。

/// 名字序号的分配结果：序号（从 1 起单调递增）与「分配后活跃数」。
///
/// 拆成纯函数是为了能直接测到 1.9.21 审计 #13 的行为（序号不复用），
/// 而不用起一个真引擎。语义：
///   * `seq` 来自**永不清零**的计数器 —— 子代理结束不减它，所以 agent-1 用完不会
///     被下一个复用；
///   * `active` 只增 1，供满额判定（结束由调用方另行递减）。
struct SubagentOrdinal {
  /// 本次分配到的名字序号（1、2、3…）。
  int seq = 0;
  /// 分配之后的活跃数（含本次）。
  int active_after = 0;
};

/// 为一次派生分配名字序号并计入活跃数（纯函数：把两个计数器交进来、按同一规则推进）。
///
/// @param seq_counter 该树根的**单调递增**序号计数（调用方持有，永不清零）。
/// @param active_counter 该树根的**活跃数**（调用方持有，结束时要递减）。
/// @returns 本次的序号与分配后的活跃数。
SubagentOrdinal AllocateSubagentOrdinal(int* seq_counter, int* active_counter);

/// 一次派生的同步段结果（在 ops 里声明，便于测试构造与断言）。
///
/// 允许的委托深度上限（原版 `resolveMaxDepth` 的配置默认 1）。
///
/// 语义：根会话 depth=0 可以派（0 < 1）；子会话 depth=1 **不可再派**（1 >= 1），
/// 文案逐字照 rc2 tool-subagent/src/index.ts:391-392。
constexpr int kMaxDelegationDepth = 1;

/// `list_agents` 的工具名（原版 tool-subagent-control/src/list-agents.ts:46）。
extern const char* const kListAgentsName;

/// 根代理在 `list_agents` 里的名字（原版 `ROOT_AGENT_NAME`，names.ts:13 = "lead"）。
extern const char* const kRootAgentName;

/// 追加 `list_agents` 的工具声明（原版 list-agents.ts:45-90）。
///
/// 参数为空对象；输出三个字段 running/limit/agents，渲染成
/// 「Subagent capacity: running=N, limit=M」加逐行「name [status] — description」。
/// @param tools 追加到模型工具表。
void AppendListAgentsToolDeclaration(std::vector<Json>* tools);

/// 追加 `subagent` 的工具声明（原版 tool-subagent/src/index.ts:218-260）。
///
/// 只声明 MVP 需要的三个参数（description / name / prompt）：原版的
/// agent_preset、provider/model/reasoning_effort 由 presets.choices 与
/// modelSelectionEnabled 门禁决定，本内核没有这两个可选面，照原版
/// 「条件不满足就不声明该字段」的做法省略。
/// @param tools 追加到模型工具表（与 engine.cc 的 `spec()` 产出的条目同形状）。
void AppendSubagentToolDeclaration(std::vector<Json>* tools);

/// 一次派发的结果：子会话 id、展示名、以及同步段是否成功。
///
/// 同步段只做「建会话 + 起线程 + 占闸」，**不含**子会话跑完的任何等待 ——
/// 所以这里能在工具调用里立即返回。
struct SpawnOutcome {
  /// 子会话 id（`session-<uuid>`）。
  std::string session_id;
  /// 原版返回给模型的「名字」：用户给的名字或 agent-N（names.ts 的规则）。
  std::string name;
};

/// 子会话结算时的终态（父会话通知里的 stopReason）。
///
/// 取值照原版 `SubagentResult['stopReason']`（rc2 types.ts）与内核
/// AgentLoop 实际会写的三种 `turn/end.reason.kind`（agent_loop.cc:906/920/1970）：
///   * completed -> "completed"
///   * error     -> "error"
///   * cancelled -> "cancelled"
extern const char* const kStopCompleted;
extern const char* const kStopError;
extern const char* const kStopCancelled;

}  // namespace subagent
}  // namespace dsh
