// SPDX-License-Identifier: Apache-2.0
// src/loop/include/dsh/loop/agent_loop.h —— Agent 主循环（turn/step 编排）。
//
// 设计约束：
//   * 只编排，不实现模型与工具：外部能力全部由 LoopCallbacks 注入，
//     本模块因此不依赖 llm/tools，编译期解耦也便于单测替换；
//   * 事件形状对齐 docs/WIRE-CONTRACT.md §4：{type, seq, time, data}，
//     seq 单调递增、time 为毫秒 epoch；
//   * 不用异常，错误一律走 Status；回调返回错误立即停止本轮。
#pragma once

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/loop/runtime_context.h"

namespace dsh {

/// 一次 `agent/request-finish` 查询的载荷（原版 waterfall 的 0.4 等价物）。
///
/// 上游（dsh-v0.4.0-alpha.1 packages/core/agent-loop/src/agent.ts:505-520）把
///   `{ turn, step, attemptId, config, reason, usage?, startTime, endTime, retryPolicy, signal }`
/// 交给 `agent/request-finish` waterfall。本内核没有 config/retryPolicy/signal 这层对象
/// （见每条字段的说明），能小改动带进来的都带上了：
///   * turn / step / attempt_id —— attempt 的**身份**（0.4 新增，用来让监听方按
///     attempt 结算，而不是只按 step 猜）；
///   * finish_reason / cut_max_tokens —— 终止原因与「被适配器调低的上限」；
///   * usage —— 本 attempt 最后一条 usage（原版 `...live.usage === undefined ? {} : { usage }`，
///     没报过就是 nullptr = 该键缺席）；
/// **没有**带进来的三个（如实记录）：
///   * config —— 本内核模型配置由 Engine 自己按设置现算（CurrentLlm），loop 不持有；
///   * retryPolicy —— 我们的重试策略只体现在 should_retry / maxOverflowRetries，
///     没有可透传的策略对象；
///   * signal —— 本内核的取消是 is_cancelled() 轮询（无线程间 AbortSignal 对象），
///     监听方要判取消请调它。
struct RequestFinish {
  int turn = 0;
  int step = 0;
  /// 本次 attempt 的 id（接线层分配；空串 = 未接线）。
  std::string attempt_id;
  /// 终止原因名（"stop" | "max-tokens" | "tool-calls" | ...）。
  std::string finish_reason;
  /// 本次请求被适配器**调低**后的输出上限（0 = 未被调低，此时不视作可重发）。
  std::int64_t cut_max_tokens = 0;
  /// 本 attempt 最后一条 usage（原版 TokenUsage）；没报过为 nullptr（该键缺席）。
  const Json* usage = nullptr;
};

/// 循环依赖的三个外部能力，由调用方（会话层）注入。
struct LoopCallbacks {
  /// 调模型：逐片消费流式输出，chunk 回调返回错误即中止本次调用。
  ///
  /// 请求形状（本模块产出，适配层消费）：
  ///   { provider, model, stream: true, messages: [ {role, content:[block]} ] }
  ///
  /// chunk 接受的块类型（与 WIRE-CONTRACT §3.3 的 assistant-stream 一致）：
  ///   block-start{index, blockType}  仅提示，可忽略
  ///   reasoning-delta{index, text}   思考增量
  ///   text-delta{index, text}        正文增量
  ///   block-end{index, block:{type,text}}   整块收口（沿用已有的分片时不重复累加）
  ///   tool_calls:[...]               工具调用（OpenAI 形状或扁平形状，见 .cc）
  ///   usage / finish                 忽略
  std::function<Status(const Json& request,
                       std::function<Status(const Json& chunk)>)> call_model;
  /// 执行工具；args 已由 tool_calls 里的 JSON 字符串解析成 Json。
  std::function<Status(const std::string& name, const Json& args, Json* result)> call_tool;
  /// 发事件给会话流；事件已带 seq/time/data。
  /// 落盘一条事件。**返回该事件最终落盘后的 seq**（落盘侧才知道真值）。
  ///
  /// 为什么不是 void：本内核的 seq 由接线层在 AppendEvent 前按折叠器游标现取
  /// （engine.cc 的 cb.emit 里 `ev.seq = session->folder.cursor() + 1`），loop 自己
  /// 的 seq_ 计数器只是占位。0.4 的 attempt end 帧要带
  /// `outcome:{kind:'committed', eventType, seq}`（上游 assistant-stream.ts:84-105），
  /// 那个 seq 必须是**落盘值**，客户端才拿它对得上日志里的 assistant/message。
  /// `const Json&` 形参改不了内容，所以只能由落盘侧**回传**；返回 0 表示没接线。
  std::function<std::int64_t(const Json& event)> emit;
  /// 可调用工具声明；为空则不向模型声明任何工具。
  std::function<std::vector<Json>()> list_tools;

  /// 当前 Agent 预设 id（原版 `ui-agent-preset` 的概念）。
  ///
  /// 不同预设决定「给模型看什么工具、系统提示怎么写」：
  ///   * standard  —— 全部工具（默认）
  ///   * ptc       —— 全部工具，提示里强调先批量调用再整理
  ///   * minimal   —— 只给 shell，用于对比基础性能
  ///   * cordis    —— 全部工具，提示里强调可以写插件扩展
  std::string preset = "standard";

  /// 该预设允许的工具名白名单；空表示不限制。
  std::function<bool(const std::string&)> tool_allowed;

  /// 系统提示的插件段落（ctx.systemPrompt 的组装半边）。
  ///
  /// 返回 [{name, order, text, complete?}]，text 已经求值成字符串（桌面契约里
  /// text 也可以是函数，求值发生在提供者那一侧，loop 只认最终文本）。
  /// 为空（或未提供）表示「没有插件注册段落」，此时系统提示只有内核兜底段落
  /// （其内容按当次工具声明表逐句把关，见 agent_loop.cc 的 has_tool）。
  ///
  /// 排序与拼装规则（与桌面 @deepseek-ai/dsh-system-prompt 对齐）：
  ///   * 段落按 order 升序、同 order 按 name 的 code-unit 序；
  ///   * 内核原有的那段兜底说明作为一条隐式段落参与排序，order 取
  ///     `kFallbackSectionOrder`（见 agent_loop.cc 的说明，实测取 1000）；
  ///   * complete=true 的段落若存在，则**只有它**成为系统提示（其余全丢）。
  std::function<std::vector<Json>()> build_system_sections;

  /// 本轮是否已被用户取消（会话的 `session/cancel`）。
  ///
  /// 每跑一步、每次工具调用前都会问一次；为真就以 turn/end{kind:"cancelled"}
  /// 收尾并立刻返回。为空视为永不取消（既有调用方不受影响）。
  ///
  /// 为什么取消要落在 loop 这一层：模型调用本身是同步阻塞读，
  /// 只有两种地方能安全地中断它 —— 回调返回错误（`call_model` 的 on_chunk
  /// 与 `on_delta`）、或者两步之间。把判据交给 loop 就能覆盖这两种，
  /// 不需要给 ll/ 层引入线程或信号。
  /// 压缩/剪枝改了日志里的表面后，让本 loop 重建 history_（可选）。
  ///
  /// 为什么必须有：history_ 由 Engine 在**轮开始时**填一次；step 边界的自动压缩
  /// 只改 store，若不同步重建，同一 turn 的后续 step 仍用旧 history_ —— 压缩对
  /// 本轮不生效（1.9.37 实测：压缩发生在 step 1，step 2 仍带着旧大 tool/result）。
  /// 实现方（Engine）用与轮开始**同一份** RebuildHistoryFromEvents 重建；未设置时
  /// 零行为（本地/测试路径一行不变）。
  std::function<JsonArray()> rebuild_history;

  std::function<bool()> is_cancelled;

  /// 运行时上下文贡献（原版 ctx.systemPrompt.context() 的运行时那一半）。
  ///
  /// 返回 [{name, order, text}]，由 loop 用 RuntimeContextProjection 渲染成
  /// <system-reminder> 快照并**增量**提交为 user/message
  /// （dsh-agent-loop/src/runtime-context.ts:124-181、agent.ts:452-483）。
  /// 为空（或未提供）表示「没有运行时上下文」，此时注入路径一次都不走 ——
  /// 既有调用方（探针、其它预设）的请求与改动前逐字节一致。
  std::function<std::vector<Json>()> build_runtime_context;

  /// 会话的当前工作目录（原版 `ctx.workingDirectory.get(session)`）。
  ///
  /// rc2 起工作目录**不再进运行时快照**，而是作为 system prompt 的 required
  /// context 条目 `Current working directory: "<path>".` 直接并进系统提示文本
  /// （packages/context/working-directory-context/src/index.ts:18,35-40,41-59；
  /// 位置是 CONTEXT_ORDERS.WORKING_DIRECTORY = 100，见
  /// packages/core/system-prompt/src/index.ts:235）。
  /// 为空 / 未提供 = 不产出这一段（原版 agent 缺席时 text 返回 ''）。
  std::function<std::string()> working_directory;

  /// 客户端语言（BCP 47，如 "zh-CN"）。用于最新提醒的语言段。
  ///
  /// 原版 rc2 `packages/context/latest-reminder/src/index.ts:74` 用 Host 进程语言
  /// （`reminderLanguage(host.locale)`）；手机端没有「Host 进程语言」，取用户界面
  /// 语言才是等价信息。空 / 未提供 = 回落 'en'（原版 :47-50）。
  std::function<std::string()> client_locale;

  /// 客户端上报的 IANA 时区（原版 user 消息 source 上的 clientTimeZone）。
  ///
  /// 原版 rc2 `packages/context/latest-reminder/src/index.ts:50-53,91`：优先用户消息
  /// source 上的 `clientTimeZone`，没有才用配置/Host 时区。本内核没有线上
  /// clientTimeZone 字段，取「本地设备时区」作为等价物。空 = 本地时区。
  std::function<std::string()> client_time_zone;

  /// 一轮的 **user/message 落盘之后**通知（0.4 会话标题 LLM 的触发点）。
  ///
  /// 为什么需要：本内核在 prompt 入口（endpoints.cc）里调标题生成时，user/message
  /// 还**没有**落盘（它要到 loop 首个 step 才 append，见 CommitUserMessage 的注释），
  /// 于是「恰有一条合格 user/message」永远不成立、标题 LLM 从不触发。
  /// 上游没有这个问题：它在 `session/event` 的 user/message 订阅里做
  /// （dsh-session-title/src/index.ts:557 的 onUserMessage：
  ///  `if (event.data.source.kind !== 'user' || sessionTitleUserMessageOf(event) === undefined) return`）。
  /// 本回调就是那条订阅的等价物。
  ///
  /// 时机：CommitUserMessage 里 `EmitEvent("user/message")` **之后**（该消息已进日志与
  /// 历史），且**只在本轮首个 step 提交那一条人类消息时**调用一次；latest-reminder
  /// 那条追加消息**不**触发（它 source.kind=='latest-reminder'，不是人类输入）。
  /// 重试同一 step 不会重复调用（user_committed 只翻一次）。
  /// 实现方必须**非阻塞**（标题生成是后台工作，不能卡住主流程），且幂等。
  std::function<void(int turn, int step)> after_user_message;

  /// 模型调用失败后的恢复决策（原版 agent/request-error waterfall 的等价物）。
  ///
  /// 原版位置（实读 dsh-agent-loop/src/agent.ts:547-570）：`finish.kind` 为
  /// error 时先 `live.settle('assistant/attempt', …)` 落锚点（:549-553），
  /// 再把 {turn, step, provider, failure, retryPolicy, signal} 交给
  /// `dispatch.waterfall('agent/request-error', …)`（:554-564）；返回
  /// `{kind:'retry'}` 就 `continue`（**重跑同一个 step**，:569），否则
  /// `throw LlmError.fromFailure(finish.failure)`（:566-568）。
  ///
  /// 层次结论（本任务的关键判断）：重试在 **step 层**，不在 llm 层 ——
  /// 一次流 = 一次 provider 尝试（notes/DSH-B.md:150），`ctx.llm` 自身不重试。
  /// 所以本钩子在 loop 的失败分支里问，为真则跳过 step/start 重跑本 step，
  /// 而不是在 engine 的 call_model 外面套循环（那会把已交付分片重放成重复内容）。
  ///
  /// 语义约束（照 dsh-llm-retry/src/index.ts）：
  ///   * 取消**必须**返回 false —— 原版 :196 在 signal.aborted 时直接返回；
  ///   * 实现方负责在返回 true 之前**先持久化 llm/retry、退避、再持久化
  ///     llm/retry-started**（index.ts:184-187），本回调只管「要不要重试」；
  ///   * 为空 / 返回 false = 不重试，行为与改动前逐字节一致。
  /// @param turn 当前轮次（1 起）。
  /// @param step 当前 step（1 起；重试时是**同一个** step 号）。
  /// @param provider 供应方 id（原版按 provider 对账重试计数）。
  /// @param failure 失败码（原版 LlmFailure.code 的对应物）。
  /// @param message 失败说明（原版 LlmFailure.message）。
  std::function<bool(int turn, int step, const std::string& provider,
                     ErrorCode failure, const std::string& message)>
      should_retry;

  /// step 边界的自动上下文压缩（原版 `agent/pre-step` 的 compactIfNeeded）。
  ///
  /// 时机：每个 step 在 `CommitUserMessage()` 之后、attempt 循环**之前**调用一次；
  /// attempt 重试**不会**再调（原版 pre-step 每 step 一次，重试属于同一 step）。
  ///
  /// 实现方（Engine）负责：读 policy、`MeasureSurface`、`DecidePressure`，为真则
  /// `SelectCompactableRange(..., spec.retain_tokens, ...)` + `RunCompactionTransaction`
  /// （owner=current-turn、stability=whole-surface、source_command_id 空）。
  ///
  /// 语义约束（照 rc3 `dsh-compaction-basic/src/index.ts:218-229`）：
  ///   * **任何失败都不得中断本轮** —— 原版只 `logger.warn` 后继续；
  ///   * 不该压（未越阈值 / auto_compaction=false / 区间为 null）时静默返回；
  ///   * 取消时立即返回（原版 `:197` `if (signal.aborted) return next()`）。
  /// 为空 = 不做自动压缩，行为与改动前逐字节一致。
  /// @param turn 当前轮次（1 起）。
  /// @param step 当前 step（1 起）。
  /// @returns true = 本次真的改了日志（压缩/剪枝），调用方据此重建 history_。
  std::function<bool(int turn, int step)> auto_compaction;

  /// 0.4 `agent/request-finish`（原版 compaction-basic/index.ts request-finish 监听器）。
  ///
  /// 时机：一次模型调用**成功返回之后**、assistant/message 落盘与工具派发**之前**
  ///。原版顺序是 finish 判定 -> 可能返回 {kind:'retry'} -> 否则继续落消息。
  ///
  /// 语义（照原版）：
  ///   * 被**调低的输出上限**截断（reason.kind=='max-tokens' 且带 maxTokens）时，
  ///     发送方先尝试压缩，然后**原样重发一次**（无论压缩是否成功）；
  ///   * 每次只重发一次（maxOverflowRetries 上限）；
  ///   * 取消时绝不重试；
  ///   * 返回 true = 重发本 step（调用方丢弃本次 attempt 产出，再走 attempt 循环）。
  /// @param request 本次查询的载荷（见 [RequestFinish]）：turn/step/**attemptId**/
  ///                finishReason/cutMaxTokens/**usage**（可选）；config/retryPolicy/signal
  ///                本内核没有等价对象，理由写在该结构体上。
  std::function<bool(const RequestFinish& request)> request_finish;

  /// 放弃本次 attempt 的产出（原版 agent-loop discardAttempt）：重发前清掉
  /// 本轮已推送的半截内容与已累积的调用，避免客户端看到「半截回答 + 重来」。
  ///
  /// 0.4 attempt 级重放：接线层（engine）据此**结算当前 attempt**（发 end 帧并让
  /// 下一个 attempt 用新的 attemptId 重新锚定），不是空实现。被丢弃的 attempt 的
  /// 已交付分片**不会**被新 attempt 续写（新 attempt 是一条独立的客户端行）。
  std::function<void()> discard_attempt;

  /// 0.4 attempt 级帧（原版 packages/core/agent-loop/src/assistant-stream.ts）：
  /// Agent factory / subagent structured output 之外的唯一装配点。
  ///
  /// 语义（逐条对齐上游 AssistantStreamAttempt）：
  ///   * 每个 attempt 由接线层分配**独立 attemptId**；本 loop 只调用，不生成 id；
  ///   * `start(attempt_id, turn, step)`              -> 帧 {type:'start', attemptId, revision, turn, step}；
  ///   * chunk 帧**不**由 loop 发：帧 {type:'chunk', attemptId, revision, index, time, chunk}
  ///     的唯一发放点是 engine 的 `send_chunk`（它拼帧并 BroadcastChunk）。loop 若也
  ///     发一遍，同一内容会以连续两个 index 各广播一次（1.9.44 实机：342 = 171×2）。
  ///     所以这里没有 `chunk` 回调 —— 这是刻意的，不是遗漏。
  ///   * `settle(attempt_id, event_type, seq)`        -> 帧 {type:'end', attemptId, revision, index,
  ///        outcome:{kind:'committed', eventType, seq}}，其中 eventType 是
  ///        'assistant/message' 或 'assistant/attempt'、seq 是**那条事件落盘后的 seq**；
  ///   * `abandon(attempt_id)`                        -> 帧 {type:'end', ..., outcome:{kind:'abandoned'}}
  ///        （**只有无法提交 durable 结算时**才用）。
  ///   * revision/index 都在**单个 attempt 内**稠密增长（revision 从 0 起、每条帧 +1；
  ///     index 是 chunk 序号，0 起、只增 chunk、end 带上下一值）。
  ///   * **先 append 再发 end**（上游 settle 里 append() 先取 seq，再 emit end）；
  ///     本内核的等价物是 EmitEvent 先落盘拿到 seq，再带 outcome 结算。
  /// 为空 = 不发 attempt 帧（行为与改动前逐字节一致，便于既有测试不变）。
  struct AttemptFrames {
    std::function<void(const std::string& attempt_id, int turn, int step)> start;
    std::function<void(const std::string& attempt_id, const std::string& event_type,
                       std::int64_t seq)>
        settle;
    std::function<void(const std::string& attempt_id)> abandon;
  } attempt_frames;

  /// 0.4 attempt 身份：loop 每次新 attempt（含重试）调用，由接线层返回**唯一** id。
  /// 为空时本内核退化到「整轮一个 id」（仅用于不关心帧的老测试）。
  std::function<std::string()> next_attempt_id;

  /// 单轮最大 step 数。<=0 或缺省都回落到 [AgentLoop::kMaxSteps]（32）。
  ///
  /// 语义与原来的编译期常量逐字节一致：第 max_steps 步跑完后（step >= 上限、
  /// 仍在循环顶判定），以 kGatewayInternal/"step limit" 收尾。
  /// 由 Engine 每轮现读设置 general.max_steps 传入，所以改完设置下一轮就生效。
  int max_steps = 32;

  /// 0.4 rc.1 inbox：每个 step 开头领取待注入的用户消息（原版 agent.ts:291-317 的
  /// preStep → inbox.claim(target, turn)）。
  /// @param turn 当前轮次（1 起）。
  /// @param step 即将进入的 step 号（1 起）。
  /// @param turn_start true = 本 turn 的第一个 step（可领 next-turn 一条 + next-step 全部）；
  ///        false = 同一 turn 的后续 step（只领 next-step 全部）。
  /// 返回要作为本 step 用户输入提交的 UserMessage（按 next-step → next-turn 顺序）。
  /// 为空 = 没有 inbox（既有调用方行为逐字节不变）。
  std::function<std::vector<Json>(int turn, int step, bool turn_start)> claim_inbox;
  /// 0.4 rc.1 inbox：next-step 队列是否还有待注入消息。turn 本要结束（最后一步没有工具
  /// 调用）时若为真则继续下一步（原版 agent.ts:383-388）。为空 = 恒 false。
  std::function<bool()> inbox_has_next_step;
};

/// 一轮对话的状态机：用户消息 -> (step: 模型 -> 工具)* -> 最终回答。
class AgentLoop final {
 public:
  /// 单轮最大 step 数：模型可能反复请求工具，超过即视为失控。
  ///
  /// 这是**默认值**：真正的上限由 [LoopCallbacks::max_steps] 给出（设置项
  /// general.max_steps，读取与 clamp 见 Engine 的 ReadMaxSteps）。保留常量
  /// 是为了「缺省/非法值回落」有一个与原版一致的唯一来源。
  static constexpr int kMaxSteps = 32;

  explicit AgentLoop(LoopCallbacks cb);

  /// 跑一轮：从用户消息到最终回答（可能多 step）。
  ///
  /// 事件顺序固定为（逐行对齐原版 dsh-agent-loop/lib/index.js:770/867/873/881）：
  ///   turn/start
  ///   -> ( step/start
  ///        -> system/message?           仅首个 step，且渲染文本有变化时（:867）
  ///        -> user/message              仅首个 step，**system 之后**（:873-879）
  ///        -> 模型流 -> assistant/message  每个 step 一条（含 tool-call 块）
  ///        -> tool/call? -> tool/result?
  ///        -> step/end )*
  ///   -> turn/end
  ///
  /// user/message 为什么在 loop 里写而不是 prompt 入口：原版由 step() 在 system
  /// 提交之后 append（lib/index.js:867 先、873-879 后，881 才 buildRequest），
  /// 所以日志顺序是 [system, user]；本内核早先把 user/message 写在 prompt 入口，
  /// 日志里 user 在 system 之前，只能靠内存 history 的 insert(begin) 纠正，
  /// 「日志是唯一真源」被破坏（task-44）。
  /// 取消时该 step 的 assistant/message 带 interrupted:true（content 为已交付
  /// 前缀）；失败步只有 step/end，没有 assistant/message。
  ///
  /// 每条 assistant/message / system/message 的信封顶层带 "surfaceOp":"append"
  /// （原版 dsh-agent-loop/src/agent.ts:954-968、899-918、465-467）。
  ///
  /// assistant/message 的 data 形状 = {turn, step, message, usage?, stream}
  /// （原版 agent.ts:582-589；取消那条再加 interrupted:true，原版 :511-525）：
  ///   * stream  **必填**：本 attempt 的紧凑流记录数组（AssistantStreamRecord，
  ///     dsh-llm/src/assistant-stream.ts:19-44 的四种记录形状）。它是客户端
  ///     token 计量与首 token 时间（dsh-session-stats/src/projection.ts:132-158）
  ///     的唯一载体；
  ///   * usage   **可选**：本 attempt 最后一条 usage 归一成的 TokenUsage
  ///     （dsh-llm/src/types.ts:182-196）。没有 usage 时该键**整个缺席**
  ///     （原版 :586 的条件展开），不写 0 也不写 null。
  /// 失败 attempt 的 assistant/attempt 锚点同样是 {turn, step, stream}
  /// （原版 agent.ts:529-535）：那条 stream 是已交付前缀，重试时客户端靠它
  /// 保住已记录的首 token。
  /// @param user_text 本轮用户输入。
  /// @param model 模型 id，写入模型请求与 assistant message 的 source。
  /// @param provider 供应方 id，同上。
  /// @returns 成功表示本轮已有最终回答；失败时本轮以 turn/end{error} 收尾。
  Status RunTurn(const std::string& user_text, const std::string& model,
                 const std::string& provider);

  /// 本轮要提交的 user/message 本体（role/content/source/id 由会话层给全）。
  ///
  /// 为什么由会话层注入而不由 loop 自己拼：user/message 的 data **本体**就是
  /// UserMessage（dsh-session/src/surface.ts:132-134，engine 侧 goal 续跑还要带
  /// source{kind:'goal',goalId,revision,round}），形状由产生者决定；loop 只负责
  /// **放在哪一步落盘**。为空时 loop 退化成自己拼一条 {role:'user',content} 的
  /// 最小消息（只有 user_text 可用时的兜底）。
  ///
  /// 时序：loop 在首个 step 的 system/message 提交完成之后才把它写进日志
  /// （原版 lib/index.js:867 -> 873-879，task-44 的验收点）。
  void SetPendingUserMessage(Json message) { pending_user_message_ = std::move(message); }

  /// 跨轮对话历史（模型请求的 messages 来源），供会话层持久化或观察。
  const JsonArray& history() const noexcept { return history_; }

  /// 清空历史（新会话/换上下文时调用）。
  void ClearHistory() { history_.clear(); }

  /// 注入跨轮历史（从会话持久化重建后调用）。
  ///
  /// 为什么需要它：AgentLoop 是**每次 RunPrompt 新建的**（engine.cc 里
  /// `AgentLoop loop(std::move(cb))` 在 RunPrompt 内部），history_ 是它的
  /// 成员，所以不注入时每一轮模型都只看到当前这一条用户消息 ——
  /// 表现为「用户问『版本是什么』，模型答『我只看到三个字』」。
  ///
  /// @param history OpenAI chat 形状的 messages 数组（role/content/...）。
  void SetHistory(JsonArray history) { history_ = std::move(history); }

  /// 从会话事件恢复运行时上下文投影状态（原版 RuntimeContextProjection 构造函数
  /// dsh-agent-loop/src/runtime-context.ts:134-143 的等价物）。
  ///
  /// 为什么必须由调用方喂事件：原版投影跟着 Agent 活，本内核 AgentLoop 每轮
  /// 新建，不恢复就会「上一轮已经提交过工作目录快照、这一轮又提交一遍」，
  /// 前缀缓存直接失效。事件按 seq 升序传入即可（Engine::RunPrompt 里
  /// store_->ReadAll 的输出就是这个顺序）。
  void SetRuntimeContextFromEvents(std::vector<Json> events);

  /// 已跑过的轮数，从 1 开始计。
  int turn_count() const noexcept { return turn_count_; }

 private:
  /// 追加一个带 seq/time 的信封并交给 emit。
  ///
  /// @param surface_op 非空时把 surfaceOp 写进**信封顶层**（不是 data 里）。
  ///   原版 session.append(type, data, intent) 的 intent 落在事件外层：
  ///   `{surfaceOp:'append'}`（dsh-agent-loop/src/agent.ts:962-968），
  ///   持久化 schema 里 assistant/message 的 surfaceOp 是 required
  ///   （dsh/docs/persistence-catalog.md:8304-8311）。只会传 "append"。
  /// @returns 该事件**落盘后的 seq**：接线层（engine）在 AppendEvent 前会覆盖信封里的
  /// seq（它按折叠器游标分配），所以这里以回填值为准；没回填时才用本 loop 的分配值。
  std::int64_t EmitEvent(const std::string& type, Json data,
                         const char* surface_op = nullptr);
  /// 组装模型请求：provider/model/messages/stream/tools。
  ///
  /// `tools` 是关键：不给模型声明工具，它永远不会发 tool_calls，
  /// 于是内核的 FsTools/ShellTool 永远跑不到（早期版本就漏了这一项，
  /// 表现为模型说「我没有文件访问能力」）。
  Json BuildRequest(const std::string& model, const std::string& provider) const;
  /// 发 turn/end{kind:error} 并返回同一错误。
  Status EndTurnWithError(int turn, ErrorCode code, const std::string& message);

  /// 发 turn/end{kind:"cancelled"}（用户中断，不是故障）并返回成功。
  ///
  /// 与 error 区分是必要的：客户端只在 kind=="error" 时插一条失败行，
  /// 取消要静默收尾（用户自己按的停止，不该看到红字），
  /// 引擎侧也不该把它当故障记 stderr 或触发目标续跑。
  Status EndTurnCancelled(int turn);

  LoopCallbacks cb_;
  /// 运行时上下文快照的增量投影（原版 agent.ts:129、153 的 this.runtimeContext）。
  RuntimeContextProjection runtime_context_;
  JsonArray history_;
  /// 会话层注入的本轮 user/message 本体（见 SetPendingUserMessage）；null 表示没注入。
  Json pending_user_message_;
  std::int64_t seq_ = 0;
  int turn_count_ = 0;
};

}  // namespace dsh
