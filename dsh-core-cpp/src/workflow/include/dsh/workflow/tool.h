// SPDX-License-Identifier: Apache-2.0
// src/workflow/include/dsh/workflow/tool.h —— 模型侧 workflow 工具的 schema 与执行面。
//
// 原版位置：node_modules/@deepseek-ai/dsh-tool-workflow/src/index.ts
//   Config                  :43-63   toolName / maxResultChars / enableRunInBackground
//   DESCRIPTION             :158-166 脚本编写契约（工具 description 原文）
//   parameters              :334-377 script / meta / args / run_in_background
//       script              :335-340
//       meta                :341-365（name/description/whenToUse/phases）
//         name              :347
//         description       :348
//         whenToUse         :349
//         phases            :350-363（items 里 title/detail/provider/model）
//       args                :366-370
//       run_in_background   :371-376
//   output.schema           :378-401 oneOf 两支：background {kind,jobId,runId} /
//                                             foreground {kind,runId,agentsStarted,result}
//   output.render           :402-407 前台渲染 renderResult(:239-246)，后台一句话(:405)
//   execute                 :409-483 前台 await run.result + dispose + 记录器时序
//   presentCall             :484（presentWorkflowCall :181-187）
//   presentResult           :485（presentWorkflowResult :190-194）
//   renderResult            :239-246
//   stopReasonError         :197-210 非 completed -> 工具错误文案
//   startBackgroundRun      :263-316（本内核无 jobs 服务，见下）
//
// 本内核与原版的**能力差距**（不在这里假装补上，报告里逐条写明）：
//   1) 脚本执行引擎（原版 ctx.workflowEngine = dsh-workflow-ptc，把脚本放进
//      受沙箱的 Node PTC 进程里跑）不存在。本内核没有第二个 JS 运行时
//      （插件宿主的 QuickJS 只用于插件、单线程、没有异步绑定），也**不能**
//      用「受限解释器」冒充 —— 原版脚本的必要能力就是 agent()/parallel()/pipeline()，
//      砍掉它们等于自创一个原版没有的语义。
//   2) 子代理 seam（ctx.subagents）不存在：整棵 src 树 grep subagent 只命中
//      会话血缘字段，没有 startActivation。于是 agent() 没有可发布子会话。
//   3) jobs 注册表的 workflow kind 不存在（原版 JobKindMap :34-38）：后台分支
//      做不到「注册成一个自有作业并返回 jobId」。
//
// 因此本工具如实实现「schema + 记录器时序 + 前台信封」，并在执行时**明确失败**
// （原版语义里同步抛错就是 isError 工具结果，index.ts:433-435 的注释：模型看到
// 违规清单并可以改正），**绝不返回伪造的 result**。
#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/tools/fs_tools.h"
#include "dsh/workflow/recorder.h"
#include "dsh/workflow/types.h"

namespace dsh::workflow {

// ---------------------------------------------------------------- Config
//
// 原版 index.ts:59-63 的 Config 默认值，逐字照抄：
//   toolName            默认 'workflow'   :60
//   maxResultChars      默认 50_000       :61
//   enableRunInBackground 默认 true        :62
inline constexpr const char* kDefaultWorkflowToolName = "workflow";
inline constexpr std::int64_t kDefaultMaxResultChars = 50000;
inline constexpr bool kDefaultEnableRunInBackground = true;

// ---------------------------------------------------------------- 后台分支的端口
//
// 原版后台运行挂在 ctx.jobs 上（index.ts:263-316）：jobs.start({kind:'workflow',
// label, owner, toolCall, run}) 返回 jobId，并立刻回 {kind:'background', jobId, runId}。
// 内核没有那条作业注册面，所以工具层只定义端口；装配层能给出等价实现时才启用。
//
// 端口形状逐条对齐原版 jobs.start 的入参里**工具能供给**的那几项：
//   kind   恒 'workflow'（原版 :277；JobKindMap 声明在 :34-38）
//   label  = args.meta.name（原版 :278）
//   owner  = 调用方会话（原版 :279 parent.id → 本内核的 session_id）
// 返回值只需 jobId；runId 由工具自己从引擎侧拿到（原版 :315）。
class WorkflowJobHost {
 public:
  virtual ~WorkflowJobHost() = default;
  /// 注册一个 workflow 类型的后台作业。
  /// @returns 失败时 message 即原版 throw 的那句话（:273 的 "background jobs
  ///          unavailable: load @deepseek-ai/dsh-jobs and @deepseek-ai/dsh-tool-jobs"）。
  virtual Status Start(const std::string& session_id, const std::string& label,
                       std::string* job_id) = 0;
};

// ---------------------------------------------------------------- 引擎端口
//
// 原版 ctx.workflowEngine.start(request)（dsh-workflow/src/index.ts:168）返回一个
// WorkflowRun（runtime-types.ts:40-49：id / meta / result / cancel / dispose）。
//
// 本内核的装配层是 Engine::RunPrompt 里的同步 call_tool，没有 Promise/await 面，
// 所以只能表达**同步**的两段：start 的校验（同步抛错的那些）与「引擎不存在」。
// 端口刻意分成两个方法，就是为了让「缺失」在类型上可见，而不是让工具假装跑完：
//   * Validate  —— 原版 start() 里同步的部分（workflow-ptc/src/index.ts:134-140：
//                  validateMeta + assertBodyParses，失败就 throw，一次 run 都不产生）；
//   * Start     —— 原版真正发布一次运行。@returns 恒为空（本内核没有任何实现）。
// 装配层若将来接上真正的引擎，应当新增一个真正的异步面（另开任务），
// 而不是改这里的语义。
class WorkflowEnginePort {
 public:
  virtual ~WorkflowEnginePort() = default;

  /// 原版 start() 的**同步校验阶段**（workflow-ptc/src/index.ts:134-140）。
  /// @param meta 调用方给的 meta（原版 request.meta）
  /// @param script 脚本正文（原版 request.script）
  /// @param error 失败时写入原版形状的 WorkflowError message（:79、:57、:63 都是
  ///              `invalid meta: <violations>` / `workflow script does not parse: ...` 这种）
  /// @returns 校验通过为 true。
  virtual bool Validate(const Json& meta, const std::string& script,
                        std::string* error) = 0;

  /// 原版 start() 的**发布阶段**（workflow-ptc/src/index.ts:139-188）：造 runId、
  /// 构造 run、emit workflow/start、把 workflow/end 挂到 run.result 上。
  ///
  /// 本内核没有这条执行面，所以接口只留下「发布」这一件事的最小签名：
  /// @param meta 已校验过的 meta（原版 :140 的 info: WorkflowRunInfo = { id, meta }）
  /// @param run_id 输出：新运行 id（原版 :139 WorkflowRunId(randomUUID())）
  /// @param error 失败时写入原因
  /// @returns 只有真的能返回一个活 run 时才为 true。内核的默认实现恒 false。
  virtual bool Start(const Json& meta, std::string* run_id, std::string* error) = 0;
};

// ---------------------------------------------------------------- 工具

/// workflow 工具的宿主侧实现。
///
/// 一次调用 = 原版 execute（index.ts:409-483）在本内核能做的那部分：
///   1. 需要调用方会话（原版 :410-416：exec.agent 缺失就 throw，不猜）；
///   2. 校验 meta + 脚本（原版 :433-442 从引擎拿到的同步校验）；
///   3. 记录器时序：run-start 先写（:445），随后成员事件（由引擎适配层喂），
///      结算后 run-end（:477），最后 abandon（:480）；
///   4. 返回**前台信封**（:462-467 的 {kind:'foreground', runId, agentsStarted, result}）
///      或原版语义的 isError 文本。
class WorkflowTool final {
 public:
  /// 依赖注入面。
  /// @param engine 引擎端口；nullptr 表示没有引擎（所有调用都以原版语义失败）
  /// @param recorder 记录器（与引擎适配层共用同一份）
  /// @param jobs 后台作业端口；nullptr 表示没有 jobs 服务
  struct Deps {
    WorkflowEnginePort* engine = nullptr;
    WorkflowRecorder* recorder = nullptr;
    WorkflowJobHost* jobs = nullptr;
    /// 原版 Config.toolName（本内核固定 workflow，保留字段以免装配层写死）
    std::string tool_name = kDefaultWorkflowToolName;
  };

  explicit WorkflowTool(Deps deps);
  ~WorkflowTool();

  WorkflowTool(const WorkflowTool&) = delete;
  WorkflowTool& operator=(const WorkflowTool&) = delete;

  /// 一次模型工具调用。args 是原版 parameters 的四个键。
  /// @param session_id 发起调用的会话（原版 exec.agent 的归属）
  /// @returns 信封（ok/meta 形状与其它内核工具一致：text + meta）；
  ///          失败时 text 是原版 `Error: <message>` 那句话（pipeline.ts:719-726）。
  tools::ToolResult Run(const std::string& session_id, const Json& args);

  // ---- 声明（OpenAI function 形状）----
  /// 原版 list_tools 里那条 workflow 声明（index.ts:331-377 的 name/description/
  /// parameters；:378-401 的 output.schema 不进声明面，OpenAI 形状没有 output 键）。
  /// 引擎 list_tools 直接 push_back 这一条。
  static Json Declaration();

  // ---- 渲染（纯函数，逐字对齐原版 output.render）----
  /// 原版 index.ts:239-246 的 renderResult：workflow "<name>" completed
  /// (<n> agent<s>). + Return value: + 缩进 JSON（超 maxResultChars 截断）。
  static std::string RenderResult(const std::string& name,
                                 std::int64_t agents_started, const Json& value,
                                 std::int64_t max_result_chars);
  /// 原版 index.ts:197-210 的 stopReasonError；@returns 只有 completed 时为空。
  static std::string StopReasonError(const WorkflowResult& result);
  /// 原版 index.ts:181-187 的 presentWorkflowCall：卡片标题 workflow: <meta.name>。
  static std::string RenderCallTitle(const std::string& meta_name);
  /// 原版 index.ts:405 的后台一句话：
  /// workflow "<name>" started in the background as job <jobId>. Its return value
  /// arrives with the completion notice; check on it with job_output, stop it with job_kill.
  static std::string RenderBackgroundStart(const std::string& meta_name,
                                           const std::string& job_id);

 private:
  Deps deps_;
};

/// 内核装配层的默认入口（引擎 list_tools 里声明的那条工具的执行面）。
///
/// 为什么有这个自由函数而不是让 engine.cc 直接 new 一个 WorkflowTool：
/// engine.cc 是并行改动热点（见 notes/PARALLEL-RULES.md），所以那边**只加一行**
/// 分发（`if (name == "workflow") return workflow::RunWorkflowToolDefault(...)`），
/// 实例化与依赖全留在本模块里。
///
/// 默认实例的依赖全是 nullptr —— 因为没有执行引擎（见 tool.h 文件头的差距清单），
/// 所以一次真实调用会得到原版语义的 isError 结果，never 伪造 run/result。
/// @param session_id 发起调用的会话
/// @param args 模型给的参数
/// @param result 输出：工具信封（text/ok/meta）
Status RunWorkflowToolDefault(const std::string& session_id, const Json& args,
                              Json* result);

/// 工具结果 -> ErrorCode（与 jobs_tool.cc:543-549 的 JobToolErrorCode 同口径）。
///
/// 引擎的 call_tool 必须把失败折成非 ok 的 Status（AgentLoop 才会标 isError 并把
/// text 原样交给模型，见 loop/agent_loop.cc 的折行），所以接线时用这个函数翻译。
ErrorCode WorkflowToolErrorCode(const tools::ToolResult& result);

/// 装上一个带依赖的工具实例（探针/未来接线用）。传 nullptr 恢复默认。
/// @returns 上一个实例的所有权（调用方负责释放；通常是 nullptr）。
WorkflowTool* InstallWorkflowTool(WorkflowTool* tool);

}  // namespace dsh::workflow