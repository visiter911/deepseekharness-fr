// SPDX-License-Identifier: Apache-2.0
// src/workflow/include/dsh/workflow/recorder.h —— 四条 tool-workflow/* 事件的记录器。
//
// 原版位置：node_modules/@deepseek-ai/dsh-tool-workflow/src/index.ts:93-151
//   createWorkflowRecorder(ctx)          :93-151
//     active: Map<WorkflowRunId, Session> :94
//     append(session, type, data)        :95-113  包一层 try/catch，失败返回 false 并
//                                                 ctx.logger.warn（文案 :110）
//     ctx.on('workflow/agent-start')     :115-126  只认 active 里的 run；
//                                                 组 {runId,seq,label,phase?,childId}；
//                                                 写失败就 active.delete（:125）
//     ctx.on('workflow/agent-end')       :127-136  组 {runId,seq,outcome}；
//                                                 写失败同样 active.delete（:135）
//     start(session, run)                :139-143  先写 run-start，**写成功才**登记 active
//     finish(runId, stopReason)          :144-148  写 run-end，之后无条件 active.delete
//     abandon(runId)                     :149      只 active.delete（不写任何事件）
//
// 调用时序（谁在什么时候调，逐条照原版）：
//   * 前台：index.ts:436-445 先 engine.start() 得到 run，然后**在引擎发布成员事件之前**
//     recorder.start(parent.session, run)（:444 的注释原话）；结算后
//     finally 里 dispose → recorder.finish(run.id, result.stopReason)（:477），
//     再内层 finally recorder.abandon(run.id)（:480）。
//   * 后台：index.ts:291-306 start → 成功结算后 dispose → recorder.finish + abandon
//     （:303-306）。任务被 kill 时走的是 cancel 分支，那个路径只会 abandon（:70）。
//
// 本内核的差异（如实记录，不补）：
//   1) 原版的 append 目标是一个 Session 句柄，内核对应物是「会话事件落盘汇聚点」
//      Engine::AppendEvent；记录器看不到 Engine（那是 core 的私有实现），所以
//      落盘动作以端口（AppendSink）注入，语义与原版 session.append 一致：
//      一次追加 = 一条 durable 事件。
//   2) 原版用 cordis 事件总线订阅 workflow/*（引擎发、记录器收）。内核没有那条
//      进程内总线，因此记录器把两个 listener 体（OnAgentStart / OnAgentEnd）
//      做成公开方法，由**引擎适配层**在对应时机调用 —— 这正是原版 listener 的
//      函数体，一行语义都没换。
#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/workflow/events.h"
#include "dsh/workflow/types.h"

namespace dsh::workflow {

/// 一条 durable 事件的追加动作（原版 session.append 的等价物）。
///
/// @param type 事件类型（必须是 kEvent* 之一）
/// @param data 事件 data（原版 SessionEventMap 的载荷）
/// @returns 追加成功为 true；false 表示「这个运行不再写事件」（原版 append 的
///          contain 语义，index.ts:106-112）
using WorkflowAppendSink = std::function<bool(const std::string& type, const Json& data)>;

/// 记录器对装配层的日志旁路（原版 ctx.logger.warn，文案见 index.ts:110）。
using WorkflowWarnSink = std::function<void(const std::string& message)>;

/// 原版 createWorkflowRecorder 的等价物（index.ts:93-151）。
///
/// 线程安全：原版的 active 表被引擎事件回调（宿主线程）与工具执行（模型线程）
/// 同时访问；本内核 call_tool 在单一模型线程上同步跑，但引擎适配层可能从别的
/// 线程回调 OnAgentStart/OnAgentEnd，所以内部加锁（语义不变：每次调用只看一眼表）。
class WorkflowRecorder final {
 public:
  explicit WorkflowRecorder(WorkflowAppendSink append,
                            WorkflowWarnSink warn = nullptr);
  ~WorkflowRecorder();

  WorkflowRecorder(const WorkflowRecorder&) = delete;
  WorkflowRecorder& operator=(const WorkflowRecorder&) = delete;

  /// 原版 start(session, run)（index.ts:139-143）。
  ///
  /// 先写 run-start（载荷 {runId, name}）；**只有写成功才**登记为活跃，
  /// 否则这个 run 后续一条事件都不写（原版 :140 的 if 条件）。
  /// @param run_id 运行 id（原版 WorkflowRunId）
  /// @param name 原版 run.meta.name（index.ts:140）
  void Start(const WorkflowRunId& run_id, const std::string& name);

  /// 原版 ctx.on('workflow/agent-start') 的函数体（index.ts:115-126）。
  ///
  /// 只认已经被 Start 登记过的 run（:117 的 active.get）；载荷
  /// {runId, seq, label, phase?, childId}，phase 缺失时**整个键不写**（:122）。
  /// 写失败就丢弃这个 run（:125）。
  void OnAgentStart(const WorkflowAgentInfo& agent, const WorkflowRunId& run_id);

  /// 原版 ctx.on('workflow/agent-end') 的函数体（index.ts:127-136）。
  ///
  /// 载荷 {runId, seq, outcome}；写失败同样丢弃（:135）。
  void OnAgentEnd(const WorkflowRunId& run_id, std::int64_t seq,
                  WorkflowAgentOutcome outcome);

  /// 原版 finish(runId, stopReason)（index.ts:144-148）。
  ///
  /// 写 run-end（{runId, stopReason}）后**无条件**丢弃该 run —— 结算之后即便写
  /// 失败也不能留着，否则同一个 runId 再来一条事件会写进已结算的记录。
  void Finish(const WorkflowRunId& run_id, WorkflowStopReason stop_reason);

  /// 原版 abandon(runId)（index.ts:149）：只丢弃，不写任何事件。
  void Abandon(const WorkflowRunId& run_id);

  /// @returns 该 run 是否还处于「在写 durable 记录」的活跃态（仅供探针/断言）。
  bool Active(const WorkflowRunId& run_id) const;

  /// @returns 当前活跃 run 数（仅供探针/断言）。
  std::size_t active_count() const;

 private:
  /// 原版 append(session, type, data)（index.ts:95-113）：包一层 containment。
  bool Append(const WorkflowRunId& run_id, const std::string& type, const Json& data);

  mutable std::mutex mu_;
  /// 原版 active: Map<WorkflowRunId, Session>（index.ts:94）。内核没有 Session
  /// 句柄，值退化成「什么东西都不用记」——只需要知道这个 run 还活不活。
  std::map<WorkflowRunId, bool> active_;
  WorkflowAppendSink append_;
  WorkflowWarnSink warn_;
};

}  // namespace dsh::workflow
