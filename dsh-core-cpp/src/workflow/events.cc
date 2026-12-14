// SPDX-License-Identifier: Apache-2.0
// src/workflow/events.cc —— 四条 tool-workflow/* 事件的 data 编解码。
//
// 逐行对照 node_modules/@deepseek-ai/dsh-tool-workflow/src/types.ts:14-39。
// 键名、键序、optional 的省略规则全部照抄（理由见 workflow/types.cc 的文件头）。
#include "dsh/workflow/events.h"

#include <string>

namespace dsh::workflow {

Json ToolWorkflowRunStartDataToJson(const ToolWorkflowRunStartData& data) {
  // 原版 types.ts:14-17：只有 runId 与 name 两个键。
  // 注意 run-start **不带 meta**（meta 是引擎的 workflow/start 事件才有的东西，
  // 见 dsh-workflow/src/index.ts:43 的 WorkflowRunInfo；那是进程内事件、不落盘）。
  JsonObject o;
  o.emplace_back("runId", Json(data.run_id));
  o.emplace_back("name", Json(data.name));
  return Json(JsonObject(std::move(o)));
}

Json ToolWorkflowAgentStartDataToJson(const ToolWorkflowAgentStartData& data) {
  // 原版 types.ts:20-26；组装顺序照 index.ts:118-124：
  //   { runId, seq, label, ...phase === undefined ? {} : { phase }, childId }
  JsonObject o;
  o.emplace_back("runId", Json(data.run_id));
  o.emplace_back("seq", Json(data.seq));
  o.emplace_back("label", Json(data.label));
  if (data.has_phase) o.emplace_back("phase", Json(data.phase));
  o.emplace_back("childId", Json(data.child_id));
  return Json(JsonObject(std::move(o)));
}

Json ToolWorkflowAgentEndDataToJson(const ToolWorkflowAgentEndData& data) {
  // 原版 types.ts:29-33；组装顺序照 index.ts:130-134：{ runId, seq, outcome }。
  JsonObject o;
  o.emplace_back("runId", Json(data.run_id));
  o.emplace_back("seq", Json(data.seq));
  o.emplace_back("outcome", Json(WorkflowAgentOutcomeWire(data.outcome)));
  return Json(JsonObject(std::move(o)));
}

Json ToolWorkflowRunEndDataToJson(const ToolWorkflowRunEndData& data) {
  // 原版 types.ts:36-39；组装照 index.ts:146：{ runId, stopReason }。
  JsonObject o;
  o.emplace_back("runId", Json(data.run_id));
  o.emplace_back("stopReason", Json(WorkflowStopReasonWire(data.stop_reason)));
  return Json(JsonObject(std::move(o)));
}

}  // namespace dsh::workflow
