// SPDX-License-Identifier: Apache-2.0
// src/workflow/include/dsh/workflow/events.h —— 四条 tool-workflow/* durable 事件。
//
// 原版位置：node_modules/@deepseek-ai/dsh-tool-workflow/src/types.ts:1-64
//   ToolWorkflowRunStartData  :14-17  {runId, name}
//   ToolWorkflowAgentStartData:20-26  {runId, seq, label, phase?, childId}
//   ToolWorkflowAgentEndData  :29-33  {runId, seq, outcome}
//   ToolWorkflowRunEndData    :36-39  {runId, stopReason}
//   SessionEventMap 声明      :41-63  四条事件名与载荷的一一对应
//
// 四条事件是 **log-only**（tool-workflow/src/index.ts:100-101 的注释原话：
// "These four package-owned events are all log-only"），所以信封里
// **不带 surfaceOp**（原版 Session.append(type, data) 不带 intent 时信封上就没有
// 这个键；见 dsh-session/src/types.ts:525-528 的必填性只覆盖五种表面事件）。
//
// 字段名逐字照抄，特别注意：
//   * 事件名是 **tool-workflow/** 前缀（不是 workflow/**）：后者是引擎的
//     observe-only 进程内事件，前者才是落盘的 durable 记录；
//   * run-start 带 name（= meta.name），**不带 meta** —— meta 是这个会话事件
//     里没有的字段，原版也没写（types.ts:14-17 只有两个键）；
//   * agent-start 的 childId 键名就是 childId（types.ts:25）；
//   * phase 是 optional：缺失时**整个键不写**（types.ts:24 的 phase? 与
//     index.ts:122 的 ...agent.phase === undefined ? {} : { phase: agent.phase }）。
#pragma once

#include <cstdint>
#include <string>

#include "dsh/core/json.h"
#include "dsh/workflow/types.h"

namespace dsh::workflow {

// 原版四条事件名（types.ts:47、:52、:57、:62）。
// 用常量而不是散在代码里的字面量：客户端 match 的判据就是这几个字符串
// （dsh-client-ui-workflow-run/src/client/workflow-definition.ts:157-165）。
inline constexpr const char* kEventRunStart = "tool-workflow/run-start";
inline constexpr const char* kEventAgentStart = "tool-workflow/agent-start";
inline constexpr const char* kEventAgentEnd = "tool-workflow/agent-end";
inline constexpr const char* kEventRunEnd = "tool-workflow/run-end";

// 原版 tool-workflow/src/types.ts:14-17 ToolWorkflowRunStartData。
struct ToolWorkflowRunStartData {
  WorkflowRunId run_id;
  // 原版 :16 name（= run.meta.name，见 index.ts:140）。
  std::string name;
};

// 原版 tool-workflow/src/types.ts:20-26 ToolWorkflowAgentStartData —— 「子会话
// 发布之后」才记这一条（:19 的注释原话 "after its child Session is published"）。
struct ToolWorkflowAgentStartData {
  WorkflowRunId run_id;
  // 原版 :22 seq（1 基，与 agent-end 配对用）
  std::int64_t seq = 0;
  // 原版 :23 label
  std::string label;
  // 原版 :24 phase?
  bool has_phase = false;
  std::string phase;
  // 原版 :25 childId
  std::string child_id;
};

// 原版 tool-workflow/src/types.ts:29-33 ToolWorkflowAgentEndData ——
// 「结算一条先前开始的成员」，所以只带配对键 seq 与 outcome。
struct ToolWorkflowAgentEndData {
  WorkflowRunId run_id;
  std::int64_t seq = 0;
  WorkflowAgentOutcome outcome = WorkflowAgentOutcome::kCompleted;
};

// 原版 tool-workflow/src/types.ts:36-39 ToolWorkflowRunEndData ——
// 「活资源到达静默之后」才结算（:35 的注释原话 "after its live resources reach
// quiescence"）。
struct ToolWorkflowRunEndData {
  WorkflowRunId run_id;
  WorkflowStopReason stop_reason = WorkflowStopReason::kCompleted;
};

// ---- data JSON 编解码（键名/键序逐字照原版）----
//
// 这四份 JSON 会原样进入事件信封的 data 字段，客户端按 data.runId 分桶，
// 再读 name/seq/label/phase/childId/outcome/stopReason。

Json ToolWorkflowRunStartDataToJson(const ToolWorkflowRunStartData& data);
Json ToolWorkflowAgentStartDataToJson(const ToolWorkflowAgentStartData& data);
Json ToolWorkflowAgentEndDataToJson(const ToolWorkflowAgentEndData& data);
Json ToolWorkflowRunEndDataToJson(const ToolWorkflowRunEndData& data);

}  // namespace dsh::workflow
