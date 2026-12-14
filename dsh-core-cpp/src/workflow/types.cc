// SPDX-License-Identifier: Apache-2.0
// src/workflow/types.cc —— seam 词表的 JSON 编解码与枚举线值。
//
// 逐行对照 node_modules/@deepseek-ai/dsh-workflow/src/types.ts:1-131。
// 编解码规则只有一条：**原版出现的键才写，optional 缺失就整个键不写**。
// 依据在原版的三处省略写法：
//   tool-workflow/src/index.ts:122  ...agent.phase === undefined ? {} : { phase: agent.phase }
//   tool-workflow/src/index.ts:140  { runId: run.id, name: run.meta.name }
//   workflow-ptc/src/meta.ts:47-49  ...entry.detail !== undefined ? { detail } : {}
// 所以这里不写 null：null 与「键不存在」在原版是两种身份。
#include "dsh/workflow/types.h"

#include <string>

namespace dsh::workflow {

std::string WorkflowStopReasonWire(WorkflowStopReason reason) {
  switch (reason) {
    // 原版 types.ts:63 的三个字面量，逐字。
    case WorkflowStopReason::kCompleted: return "completed";
    case WorkflowStopReason::kCancelled: return "cancelled";
    case WorkflowStopReason::kError: return "error";
  }
  return std::string();
}

bool WorkflowStopReasonFromWire(const std::string& wire, WorkflowStopReason* out) {
  if (out == nullptr) return false;
  // 原版 workflow-ptc/src/host.ts:97 的取值校验就是这三个字符串（非法值
  // throw "invalid workflow stop reason"）；这里用 false 表达同一件事。
  if (wire == "completed") { *out = WorkflowStopReason::kCompleted; return true; }
  if (wire == "cancelled") { *out = WorkflowStopReason::kCancelled; return true; }
  if (wire == "error") { *out = WorkflowStopReason::kError; return true; }
  return false;
}

std::string WorkflowAgentOutcomeWire(WorkflowAgentOutcome outcome) {
  switch (outcome) {
    // 原版 types.ts:110 的三个字面量，逐字。
    case WorkflowAgentOutcome::kCompleted: return "completed";
    case WorkflowAgentOutcome::kFailed: return "failed";
    case WorkflowAgentOutcome::kCancelled: return "cancelled";
  }
  return std::string();
}

bool WorkflowAgentOutcomeFromWire(const std::string& wire, WorkflowAgentOutcome* out) {
  if (out == nullptr) return false;
  // 原版 workflow-ptc/src/host.ts:83 的校验同样只认这三个。
  if (wire == "completed") { *out = WorkflowAgentOutcome::kCompleted; return true; }
  if (wire == "failed") { *out = WorkflowAgentOutcome::kFailed; return true; }
  if (wire == "cancelled") { *out = WorkflowAgentOutcome::kCancelled; return true; }
  return false;
}

Json WorkflowPhaseToJson(const WorkflowPhase& phase) {
  // 原版 types.ts:28-37 的字段集；键序按原版接口声明顺序（title/detail/provider/model）。
  JsonObject o;
  o.emplace_back("title", Json(phase.title));          // :30 必填
  if (phase.has_detail) o.emplace_back("detail", Json(phase.detail));      // :32
  if (phase.has_provider) o.emplace_back("provider", Json(phase.provider)); // :34
  if (phase.has_model) o.emplace_back("model", Json(phase.model));         // :36
  return Json(JsonObject(std::move(o)));
}

Json WorkflowMetaToJson(const WorkflowMeta& meta) {
  JsonObject o;
  o.emplace_back("name", Json(meta.name));                // :48 必填
  o.emplace_back("description", Json(meta.description));  // :50 必填
  if (meta.has_when_to_use) o.emplace_back("whenToUse", Json(meta.when_to_use)); // :52
  if (meta.has_phases) {
    JsonArray phases;                                     // :54
    phases.reserve(meta.phases.size());
    for (const WorkflowPhase& phase : meta.phases) {
      phases.push_back(WorkflowPhaseToJson(phase));
    }
    o.emplace_back("phases", Json(std::move(phases)));
  }
  return Json(JsonObject(std::move(o)));
}

Json WorkflowResultInfoToJson(const WorkflowResultInfo& info) {
  // 原版 workflow-ptc/src/index.ts:181-185 的组装顺序：
  //   { stopReason, ...error !== undefined ? { error } : {}, agentsStarted }
  JsonObject o;
  o.emplace_back("stopReason", Json(WorkflowStopReasonWire(info.stop_reason)));
  if (info.has_error) o.emplace_back("error", Json(info.error));
  o.emplace_back("agentsStarted", Json(info.agents_started));
  return Json(JsonObject(std::move(o)));
}

Json WorkflowAgentInfoToJson(const WorkflowAgentInfo& info) {
  // 原版 types.ts:98-107 的字段集。注意键名是 childId（不是 child_id）。
  JsonObject o;
  o.emplace_back("seq", Json(info.seq));         // :100
  o.emplace_back("label", Json(info.label));     // :102
  if (info.has_phase) o.emplace_back("phase", Json(info.phase));  // :104
  o.emplace_back("childId", Json(info.child_id)); // :106
  return Json(JsonObject(std::move(o)));
}

Json WorkflowAgentEndInfoToJson(const WorkflowAgentEndInfo& info) {
  // 原版 types.ts:113-116：WorkflowAgentInfo & { outcome }，所以先展开成员字段
  // 再追加 outcome（与 TS 的对象展开顺序一致）。
  JsonObject o = WorkflowAgentInfoToJson(info.agent).object();
  o.emplace_back("outcome", Json(WorkflowAgentOutcomeWire(info.outcome)));
  return Json(JsonObject(std::move(o)));
}

}  // namespace dsh::workflow
