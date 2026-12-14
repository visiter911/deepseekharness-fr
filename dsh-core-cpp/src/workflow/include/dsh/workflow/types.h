// SPDX-License-Identifier: Apache-2.0
// src/workflow/include/dsh/workflow/types.h —— 工作流 seam 的词表（原版类型逐字照抄）。
//
// 原版位置与逐行依据：
//   * node_modules/@deepseek-ai/dsh-workflow/src/types.ts:1-131
//       WorkflowRunId   :13（Branded<'WorkflowRunId'>，工厂 :20-22）
//       WorkflowPhase   :28-37   （title 必填，detail/provider/model 可选）
//       WorkflowMeta    :46-55   （name/description 必填，whenToUse/phases 可选）
//       WorkflowStopReason :63   （闭集 'completed' | 'cancelled' | 'error'）
//       WorkflowResult  :72-87   （value/stopReason/error?/agentsStarted）
//       WorkflowRunInfo :90-95   （{id, meta}，每条 workflow/* 事件都带它）
//       WorkflowAgentInfo :98-107（seq(1 基)/label/phase?/childId）
//       WorkflowAgentOutcome :110（'completed' | 'failed' | 'cancelled'）
//       WorkflowAgentEndInfo :113-116（WorkflowAgentInfo + outcome）
//       WorkflowResultInfo :124-131（WorkflowResult 去掉 value）
//   * node_modules/@deepseek-ai/dsh-workflow/src/runtime-types.ts:1-49
//       WorkflowStartRequest :19-34
//       WorkflowRun       :40-49
//
// 本文件只承载「浏览器安全 / 可落盘」的那部分词表（types.ts 的内容）。宿主侧的
// 运行句柄（runtime-types.ts 的 WorkflowStartRequest / WorkflowRun）依赖原版的
// Agent 与 AbortSignal，本内核没有那两个东西，所以**不搬**到这里 —— 见报告
// 「没做到」一节；内核侧与之对应的只是注释里点到的端口（不新造字段）。
//
// 约束：
//   * 原版没有的东西一个都不加；可选字段用 has_xxx + 值双字段表示「键不存在」与
//     「键存在但值不同」的区别（对应原版 undefined vs ''）；
//   * 不抛异常，字段校验交给调用方。
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh::workflow {

// ---------------------------------------------------------------- 运行标识

// 原版 types.ts:13 是 Branded<'WorkflowRunId'>，即「字符串 + 编译期品牌」。
// C++ 没有品牌类型，本内核用普通 std::string 承载（与 SessionId 的处理一致：
// 本内核的 session id 也是裸 std::string）。工厂函数照原版 :20-22 保留，
// 让调用侧的写法与原版一致（WorkflowRunId(raw)）。
using WorkflowRunId = std::string;

// ---------------------------------------------------------------- 脚本的 meta 块
//
// 原版 types.ts:28-37 WorkflowPhase。
// 字段名与顺序逐条照抄；可选字段用 has_* 表示原版的 optional/undefined。
struct WorkflowPhase {
  // 原版 :30  必填。
  std::string title;
  // 原版 :32  detail?
  bool has_detail = false;
  std::string detail;
  // 原版 :34  provider?（只是「这个阶段预期用哪个 provider」的信息性注解）
  bool has_provider = false;
  std::string provider;
  // 原版 :36  model?
  bool has_model = false;
  std::string model;
};

// 原版 types.ts:46-55 WorkflowMeta。
struct WorkflowMeta {
  // 原版 :48  name（kebab-case，展示 + 持久化键）
  std::string name;
  // 原版 :50  description
  std::string description;
  // 原版 :52  whenToUse?
  bool has_when_to_use = false;
  std::string when_to_use;
  // 原版 :54  phases?
  // 「phases 键不存在」与「phases 是空数组」是两种身份（原版 :62 的
  // ...record.phases !== undefined ? { phases } : {}），所以另设 has_phases。
  bool has_phases = false;
  std::vector<WorkflowPhase> phases;
};

// ---------------------------------------------------------------- 运行结果

// 原版 types.ts:63 WorkflowStopReason —— 闭集，消费者可以穷举。
// 原版是 TS 字符串联合；C++ 侧用枚举 + Wire* 双向函数，线值逐字一致。
enum class WorkflowStopReason {
  kCompleted,  // 脚本跑到自己的 return
  kCancelled,  // 调用方 cancel()/signal
  kError,      // 脚本抛错 / fatal WorkflowError 传播 / 结果物化失败
};

// 原版 :110 WorkflowAgentOutcome（一次 agent() 调用的结算方式）。
enum class WorkflowAgentOutcome {
  kCompleted,  // 干净的返回值
  kFailed,     // 子代理失败（脚本侧看到 null）
  kCancelled,  // 整轮运行被取消
};

// 原版 types.ts:72-87 WorkflowResult。
struct WorkflowResult {
  // 原版 :74  value（脚本物化后的返回值；脚本没有 return 时是 null）。
  // 原版是 unknown，本内核只有 JSON 数据面，所以是 Json（null 表示无返回值）。
  Json value;
  // 原版 :76  stopReason
  WorkflowStopReason stop_reason = WorkflowStopReason::kCompleted;
  // 原版 :78  error?（当且仅当 stopReason !== 'completed' 时存在）
  bool has_error = false;
  std::string error;
  // 原版 :86  agentsStarted（整段生命周期里接受的 agent() 调用数）
  std::int64_t agents_started = 0;
};

// 原版 types.ts:90-95 WorkflowRunInfo —— 每条 workflow/* 事件都带它。
// 「borrowed immutable data，绝不是活着的 run」，所以这里只放 id + meta。
struct WorkflowRunInfo {
  WorkflowRunId id;
  WorkflowMeta meta;
};

// 原版 types.ts:98-107 WorkflowAgentInfo（workflow/agent-start 的载荷）。
struct WorkflowAgentInfo {
  // 原版 :100  seq —— 这个 agent() 调用在本次运行里的 1 基序号。
  std::int64_t seq = 0;
  // 原版 :102  label —— 展示标签（label 选项，或 prompt 片段）。
  std::string label;
  // 原版 :104  phase? —— 该成员所属阶段（phase 选项，否则当前 phase() 标题）。
  bool has_phase = false;
  std::string phase;
  // 原版 :106  childId —— 子代理在 subagent seam 上的 id（SessionId）。
  std::string child_id;
};

// 原版 types.ts:113-116 WorkflowAgentEndInfo = WorkflowAgentInfo + outcome。
struct WorkflowAgentEndInfo {
  WorkflowAgentInfo agent;
  WorkflowAgentOutcome outcome = WorkflowAgentOutcome::kCompleted;
};

// 原版 types.ts:124-131 WorkflowResultInfo —— WorkflowResult 减去 value。
// 为什么减：观察结果的监听者不该拿到调用方结果的可变别名（:120-122）。
struct WorkflowResultInfo {
  WorkflowStopReason stop_reason = WorkflowStopReason::kCompleted;
  bool has_error = false;
  std::string error;
  std::int64_t agents_started = 0;
};

// ---------------------------------------------------------------- 枚举 <-> 线值
//
// 原版是 TS 字面量联合，线值就是那三个/三个字符串（types.ts:63、:110）。
// 两个方向都必须是同一份取值表，否则写的事件会与原版客户端对不上
// （dsh-client-ui-workflow-run/src/client/workflow-definition.ts:157-165 的 match
// 只认这些字符串）。

/// @returns 原版字面量；未知枚举值返回空串（调用方据此判非法）。
std::string WorkflowStopReasonWire(WorkflowStopReason reason);
/// @returns 解析成功为 true。
bool WorkflowStopReasonFromWire(const std::string& wire, WorkflowStopReason* out);

/// @returns 原版字面量；未知枚举值返回空串。
std::string WorkflowAgentOutcomeWire(WorkflowAgentOutcome outcome);
/// @returns 解析成功为 true。
bool WorkflowAgentOutcomeFromWire(const std::string& wire, WorkflowAgentOutcome* out);

// ---------------------------------------------------------------- JSON 编解码
//
// 编码只产出原版出现的键：optional 缺失就**整个键不写**（原版
// ...x === undefined ? {} : { x }，见 tool-workflow/src/index.ts:122、:140 与
// workflow-ptc/src/meta.ts:61-62），绝不写 null。

/// 原版 WorkflowPhase 的 JSON（tool-workflow 参数里的 phases 项，index.ts:353-362）。
Json WorkflowPhaseToJson(const WorkflowPhase& phase);
/// 原版 WorkflowMeta 的 JSON（tool-workflow 的 meta 参数，index.ts:346-364）。
Json WorkflowMetaToJson(const WorkflowMeta& meta);
/// 原版 WorkflowResultInfo 的 JSON（workflow/end 事件的第二个参数，
/// workflow-ptc/src/index.ts:181-185）。
Json WorkflowResultInfoToJson(const WorkflowResultInfo& info);
/// 原版 WorkflowAgentInfo 的 JSON（workflow/agent-start 的第二个参数，
/// types.ts:98-107；注意 childId 键名是 childId）。
Json WorkflowAgentInfoToJson(const WorkflowAgentInfo& info);
/// 原版 WorkflowAgentEndInfo 的 JSON（workflow/agent-end 的第二个参数）。
Json WorkflowAgentEndInfoToJson(const WorkflowAgentEndInfo& info);

}  // namespace dsh::workflow
