// SPDX-License-Identifier: Apache-2.0
// src/workflow/recorder.cc —— 四条 tool-workflow/* 事件的记录器实现。
//
// 逐行对照 node_modules/@deepseek-ai/dsh-tool-workflow/src/index.ts:93-151。
//
// 关键语义（每一条都能在原版指行）：
//   * run-start 写成功才登记活跃（:140 的 if 条件）—— 写失败时后续成员的
//     agent-start / agent-end 会因为 active.get() 落空而全部跳过（:117、:129）。
//   * agent-start / agent-end 写失败就把该运行从活跃表里删掉（:125、:135），
//     后续事件一律不写：一次断掉的 durable 记录不能半截续写。
//   * run-end 写完**无条件**删除（:147 的 active.delete 在 if 之外）。
//   * abandon 只删除、不写事件（:149）。
//   * 任何一次追加失败都要打一条 warn（:110 的文案），且**不影响工具执行**：
//     原版注释 :89-92「Project active top-level workflow runs into their parent
//     Sessions without letting recording failure affect tool execution」。
#include "dsh/workflow/recorder.h"

#include <utility>

namespace dsh::workflow {
namespace {

// 原版 index.ts:110 的日志文案模板：
//   `tool-workflow: disabled durable record after ${type} append failed: ${renderRecordingError(error)}`
// 内核的 sink 只回 bool（没有异常对象），所以错误位用 localStorage 那句
// '[unrenderable thrown value]'（原版 index.ts:81-87 的兜底）：不编造 error 内容。
constexpr const char* kUnrenderable = "[unrenderable thrown value]";

std::string RecordFailureMessage(const std::string& type) {
  return "tool-workflow: disabled durable record after " + type +
         " append failed: " + kUnrenderable;
}

}  // namespace

WorkflowRecorder::WorkflowRecorder(WorkflowAppendSink append, WorkflowWarnSink warn)
    : append_(std::move(append)), warn_(std::move(warn)) {}

WorkflowRecorder::~WorkflowRecorder() = default;

bool WorkflowRecorder::Append(const WorkflowRunId& run_id, const std::string& type,
                              const Json& data) {
  (void)run_id;  // 原版的 session 句柄在内核里不存在（见 recorder.h 差距 1）
  if (!append_) return false;
  const bool ok = append_(type, data);
  if (!ok && warn_) warn_(RecordFailureMessage(type));
  return ok;
}

void WorkflowRecorder::Start(const WorkflowRunId& run_id, const std::string& name) {
  // 原版 index.ts:140：先 append run-start，成功才 active.set(run.id, session)。
  ToolWorkflowRunStartData data;
  data.run_id = run_id;
  data.name = name;
  if (!Append(run_id, kEventRunStart, ToolWorkflowRunStartDataToJson(data))) return;
  const std::lock_guard<std::mutex> lock(mu_);
  active_[run_id] = true;
}

void WorkflowRecorder::OnAgentStart(const WorkflowAgentInfo& agent,
                                    const WorkflowRunId& run_id) {
  // 原版 index.ts:116-118：active.get(info.id)，没有就 return。
  {
    const std::lock_guard<std::mutex> lock(mu_);
    if (active_.find(run_id) == active_.end()) return;
  }
  // 原版 index.ts:118-124 的载荷组装：runId / seq / label / phase?(省略) / childId。
  ToolWorkflowAgentStartData data;
  data.run_id = run_id;
  data.seq = agent.seq;
  data.label = agent.label;
  data.has_phase = agent.has_phase;
  data.phase = agent.phase;
  data.child_id = agent.child_id;
  if (!Append(run_id, kEventAgentStart, ToolWorkflowAgentStartDataToJson(data))) {
    // 原版 index.ts:125：写失败就 active.delete(info.id)。
    Abandon(run_id);
  }
}

void WorkflowRecorder::OnAgentEnd(const WorkflowRunId& run_id, std::int64_t seq,
                                  WorkflowAgentOutcome outcome) {
  // 原版 index.ts:128-129：同样的 active.get 守卫。
  {
    const std::lock_guard<std::mutex> lock(mu_);
    if (active_.find(run_id) == active_.end()) return;
  }
  // 原版 index.ts:130-134：{ runId, seq, outcome }。
  ToolWorkflowAgentEndData data;
  data.run_id = run_id;
  data.seq = seq;
  data.outcome = outcome;
  if (!Append(run_id, kEventAgentEnd, ToolWorkflowAgentEndDataToJson(data))) {
    Abandon(run_id);  // 原版 :135
  }
}

void WorkflowRecorder::Finish(const WorkflowRunId& run_id,
                              WorkflowStopReason stop_reason) {
  // 原版 index.ts:145-148：只有在活跃表里才写 run-end；写与不写之后**都**删除。
  bool active = false;
  {
    const std::lock_guard<std::mutex> lock(mu_);
    active = active_.find(run_id) != active_.end();
  }
  if (active) {
    ToolWorkflowRunEndData data;
    data.run_id = run_id;
    data.stop_reason = stop_reason;
    // 原版 :146 的 append 返回值在这里**没有被检查**（记录失败也不改删表动作）。
    Append(run_id, kEventRunEnd, ToolWorkflowRunEndDataToJson(data));
  }
  Abandon(run_id);  // 原版 :147 无条件
}

void WorkflowRecorder::Abandon(const WorkflowRunId& run_id) {
  // 原版 index.ts:149：只删表，不写任何事件。
  const std::lock_guard<std::mutex> lock(mu_);
  active_.erase(run_id);
}

bool WorkflowRecorder::Active(const WorkflowRunId& run_id) const {
  const std::lock_guard<std::mutex> lock(mu_);
  return active_.find(run_id) != active_.end();
}

std::size_t WorkflowRecorder::active_count() const {
  const std::lock_guard<std::mutex> lock(mu_);
  return active_.size();
}

}  // namespace dsh::workflow
