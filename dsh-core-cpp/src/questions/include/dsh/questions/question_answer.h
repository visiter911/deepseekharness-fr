// SPDX-License-Identifier: Apache-2.0
// src/questions/include/dsh/questions/question_answer.h —— userQuestions/answer（一元 RPC）
// 的宿主侧最小状态表与答复构造。
//
// ============================ 原版依据（逐条 file:line）============================
//
// 1) 端点是一元 RPC，三个参数，args **扁平**（没有 request/_request 包装）：
//      @deepseek-ai/dsh-user-questions/src/index.ts:169-211
//        @Remote
//        answer(agent: Agent, callId: ToolCallId, answer: AskUserQuestionAnswer): boolean
//      描述符可对拍（node_modules/@deepseek-ai/dsh-user-questions/lib/typert.host.js:48-119）：
//        parameter agent  -> wire "agentId"（source lookup, scope agent, jsonSchema string）
//        parameter callId -> wire "callId"（json string）
//        parameter answer -> wire "answer"（json object {answers:[{id,selected,custom?}]}）
//        result           -> {"type":"boolean"}
//      api-gateway 的 assertExactArguments（dsh-api-gateway/src/index.ts:1630-1656）要求
//      args 的键集合**恰等于**这三个 wire 名：多一个少一个都是 gateway/arguments-invalid。
//
// 2) 返回值语义（index.ts:163-173 注释 + :173 的 return false）：
//      "Whether the question is still continued; an accepted reply stays queued
//       until the agent admits its user message."
//      * 该 call 不是 continued -> 返回 **false**（:173）——不是错误；
//      * 批次不合格（题数/id 对不上）-> 抛 UserQuestionError 'BAD_ANSWER'（:183-190）；
//      * 已有答复排队 -> 抛 'REPLY_QUEUED'（:174-179）。
//      * agent 不是「精确的那个活着的 root agent」-> 'CALLER_NOT_LIVE'（:137-150）；
//        subagent 起源的调用方 -> 'DELEGATED_CALLER'（:144-149）。
//
// 3) 「continued 到哪找」——原版是投影，本内核只需要它的**最小子集**：
//      index.ts:152-154
//        continued(agent) = 投影 stateOf(session).questions.active
//                             .filter(q => q.state === 'continued')
//      投影里 continued 只有两个产生点（dsh-user-questions/src/projection.ts:260-281 的
//      'tool/result' 分支）：
//        a) 工具结果文本是 pending 占位（isPendingResult，projection.ts:164-175：
//           JSON 里 pending === true）；
//        b) tool result 的 error.code === TOOL_OUTCOME_UNKNOWN（resume 修复合成结果，
//           定义在 dsh-session/src/repair.ts:18）。
//      也就是说：**continued 不是客户端状态，而是「pending 工具结果」的派生**。
//      本内核产生 pending 结果的地方只有一个：WaterfallBroker::AskQuestions 的超时分支
//      （waterfall.cc:237-246，返回 {pending:true,callId,message}），所以登记点就在那里 ——
//      与产生点同源，不会漏、也不需要重放日志。
//      真正需要的只有三元组 (agentId, callId, questions)：**不需要** open/settled 两半，
//      **不需要** timed/request-header 折叠（那是判断「这条 call 是不是 timed 版工具」的
//      前提；本内核只有一种 ask_question，恒为 timed），也**不需要** inbox 投影。
//
// 4) 答复消息的形状（index.ts:191-200，逐字）：
//      createUserMessage({
//        source: { kind: 'user-question-reply', callId, outcome: 'answered' },
//        content: [{ type: 'text', text: JSON.stringify({
//          kind: 'answer_to_pending_question', tool: 'ask_user_question', callId,
//          questions: question.questions, answers: answer.answers,
//        }) }],
//      })
//      source 的 kind 由 dsh-llm 的消息来源表声明（types.ts:124-136 的
//      MessageSourceMap['user-question-reply']，且 :132 标了 @persistenceAttribution
//      —— 这条消息必须能落盘、能被回放）。
//
// 5) 送进 agent 的方式（index.ts:202-209）：
//      this.queuedReplies.set(callId, {messageId}); agent.steer(message)
//      steer = 「最近一个 step 的插话」，idle driver 会开一轮、运行中的 driver 在下一个
//      step 边界领取（dsh-agent/src/runtime-types.ts:254-261 的原文）。
//      本内核**没有 inbox / next-step 队列**（notes/steering-spec.md §1 的实测结论：
//      src 内 grep inbox|next-step|next-turn|updateQueue|steer 全零命中），所以
//      「插话到下一步边界」这条语义**无法**照抄。本模块退化成 followup 语义：
//      会话空闲 -> 起一轮（带本条消息）；会话正在跑 -> 只把消息落进日志。
//      这是本任务唯一的能力性偏差，后果与实测口径见 notes/FIX-userq-answer.md。
//
// 6) 本模块**不**持久化状态：进程重启后 continued 集合为空。
//      原版靠重放日志重建投影（projection.ts:311-313 foldUserQuestions）。本内核
//      没有 userQuestions 投影层，重启后客户端也没有任何「重开提问卡」的入口
//      （Flutter 侧的 pendingQuestion 只来自 $events 瀑布帧），所以这条缺口当前
//      不可达；重建配方写在报告里，留作后续。
#pragma once

#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/questions/waterfall.h"

namespace dsh {
namespace questions {

/// 一条「已超时、仍可事后作答」的提问（原版投影 active[] 里 state=continued 的那一项）。
struct ContinuedQuestion {
  std::string agent_id;   ///< session id（wire 上的 agentId）
  std::string call_id;    ///< ask_question 的 tool callId（= 请求里 request.wait.callId）
  std::vector<QuestionItem> questions;  ///< 原提问副本（answer 对账与回填答复都用它）
  std::int64_t continued_at_ms = 0;     ///< 转 continued 的宿主时刻（诊断用）
  bool replied = false;   ///< 已受理过答复（原版对应 queuedReplies 有条目）
};

/// 进程级「可事后作答」的最小状态表（原版 userQuestions 投影的最小可用子集）。
///
/// 线程模型：MarkContinued 由阻塞在 AskQuestions 里的模型线程调用；
/// Lookup / ClaimReply 由 WS 线程（answer 端点）调用；DropAll 由 Engine::Stop 调用。
/// 所有入口持同一把内部锁，临界区只有内存操作。
class QuestionStateHub final {
 public:
  static QuestionStateHub& Instance();

  QuestionStateHub(const QuestionStateHub&) = delete;
  QuestionStateHub& operator=(const QuestionStateHub&) = delete;

  /// 登记一条 continued 提问（原版投影 tool/result pending 分支的等价物）。
  /// @param agent_id 会话 id；空串被忽略（无法事后作答，也没有合法 wire 寻址）。
  /// @param call_id 工具调用 id；空串被忽略。
  /// @param questions 原提问；空列表被忽略（没有任何可对账的内容）。
  /// 同一 (agent, call) 重复登记按「后者覆盖」：callId 在工具层是唯一的，
  /// 重复只可能来自游标重放，覆盖比追加更安全。
  void MarkContinued(const std::string& agent_id, const std::string& call_id,
                     const std::vector<QuestionItem>& questions);

  /// 取一条**仍可作答**（continued 且未受理过答复）的提问副本。
  /// @returns 找到为 true，并写 out。
  bool Lookup(const std::string& agent_id, const std::string& call_id,
              ContinuedQuestion* out) const;

  /// 抢占一条 continued 提问的作答权（CAS）。
  /// 成功时把它标成 replied 并写 out（供构造答复消息）；已被抢过的返回 false。
  ///
  /// 为什么不在这里直接删表项：原版的答复在「agent 收下这条 user message」之前
  /// 一直是 queued（index.ts:163-164 的注释），表项留着才能让重复作答落到
  /// 同一个 false/REPLY_QUEUED 判定上；真正的收口点是 DropAnswered。
  bool ClaimReply(const std::string& agent_id, const std::string& call_id,
                  ContinuedQuestion* out);

  /// 撤销一次 {@link ClaimReply}（答复批次不合格或投递失败时回滚）。
  /// 原版这条路径上压根没有副作用（校验在 agent.steer 之前），
  /// 本内核的 CAS 是提前占位，所以必须有对称的回滚，否则一次坏批次会把
  /// 这条提问永久锁死成「已有答复」（二次作答只会得到 REPLY_QUEUED）。
  void CancelReply(const std::string& agent_id, const std::string& call_id);

  /// 答复已进日志（或被 RunPrompt 收下）后摘掉表项 —— 对应原版投影
  /// 'user/message' 分支把这条 call 从 active 挪进 settled（projection.ts:295-300）。
  void DropAnswered(const std::string& agent_id, const std::string& call_id);

  /// 会话正在跑时排队的答复（原版 inbox.next-turn 的最小等价物）。
  ///
  /// 为什么必须排队而不是直接落盘/起线程：
  ///   * 直接起第二个 RunPrompt 会让同一会话有两条 loop 同时写日志
  ///     （本内核 RunPrompt 没有并发保护），事件交错、两侧 history 各算各的；
  ///   * 直接 AppendEvent 会把一条 user/message 插进 turn 中间，可能落在
  ///     assistant(tool_calls) 与配对的 tool/result 之间 —— 下一轮请求就是
  ///     「assistant 有 tool_calls、紧跟着 user」，OpenAI/Anthropic 都会 400
  ///     （引擎侧 skill_ops/agent_loop 的注释里记过同一个约束）。
  /// 所以运行中就排队，由 RunPrompt 在 turn/end 之后（下一次 turn 边界）取走并起一轮。
  /// 原版对应语义：agent.send(msg,'next-turn',true) / followup
  /// （dsh-agent/src/runtime-types.ts:234-252）。
  void QueueReply(const std::string& agent_id, const std::string& call_id, Json message,
                  std::string text);

  /// 取走该会话最早一条排队答复（FIFO）。没有时返回 false。
  bool TakeQueuedReply(const std::string& agent_id, std::string* call_id_out, Json* message_out,
                       std::string* text_out);

  /// 诊断：该会话排队中的答复数 / 全局排队总数。
  std::size_t QueuedCount(const std::string& agent_id) const;

  /// 会话级清理（会话被删除/归档时用；当前内核没有删除会话，保留入口）。
  void DropAgent(const std::string& agent_id);

  /// 引擎 Stop：清空整表（之后不再有可作答的提问，也不再回任何答复）。
  void DropAll();

  /// 诊断：当前表项数 / 已受理答复的条数。
  std::size_t EntryCount() const;
  std::size_t RepliedCount() const;

 private:
  QuestionStateHub() = default;

  static std::string KeyOf(const std::string& agent_id, const std::string& call_id);
  /// 调用方必须持 mutex_。
  ContinuedQuestion* FindLocked(const std::string& agent_id, const std::string& call_id);

  /// 一条排队中的答复（会话正在跑时暂存）。
  struct QueuedReply {
    std::string call_id;
    Json message;      ///< 答复 user message 本体（BuildReplyMessage 的输出）
    std::string text;  ///< 同一份正文，作 RunPrompt 的纯文本入参
    std::int64_t queued_at_ms = 0;
  };

  mutable std::mutex mutex_;
  std::unordered_map<std::string, ContinuedQuestion> entries_;
  /// agent_id -> 按入队顺序排列的答复（FIFO）。
  std::unordered_map<std::string, std::vector<QueuedReply>> queued_;
};

// ============================ 会话运行闸（原版 Agent driver 的串行化保证）============================
//
// 为什么需要：本内核的 RunPrompt 没有并发保护（一次提示 = 一条 detached 线程，
// endpoints.cc 的 SessionPrompt 直接起线程，engine.cc 的日程投递同理）。原版
// Agent 由 driver 独占：同一 Agent 同时只有一个 turn 在跑，其 inbox 负责排队
// （dsh-agent-loop/src/agent.ts 的 driver 与 agent.send(msg,'next-turn',true)
// 语义，见 dsh-agent/src/runtime-types.ts:234-252）。
//
// userQuestions/answer 必须知道「这个会话现在有没有 turn 在跑」：
//   * 空闲 -> 起一轮（原版 idle driver 收到 steer 会开一轮）；
//   * 运行中 -> 排队到下一个 turn 边界（等价 next-turn），绝不并发跑第二个 RunPrompt
//     （两个 loop 同时写同一份日志会让事件序错乱，两侧 history 各算各的）。
//
// 判据为什么不用 EventFolder::running()：它是**事件折叠**的结果，turn/start 还没
// 落盘的那一瞬间 running() 仍是 false，于是 answer 会与刚落地的 prompt 撞车。
// 闸必须在**起线程之前**就占住，所以是进程级互斥表，由三个启动点显式 Acquire：
// endpoints.cc 的 session/prompt、engine.cc 的日程投递、以及本模块的答复投递。
class SessionRunGate final {
 public:
  static SessionRunGate& Instance();

  SessionRunGate(const SessionRunGate&) = delete;
  SessionRunGate& operator=(const SessionRunGate&) = delete;

  /// 记上一次正在跑的 RunPrompt（计数 +1）。
  ///
  /// 为什么是计数而不是布尔：本内核**既有**行为允许同一会话并发起多个 RunPrompt
  /// （session/prompt 每次一条 detached 线程，没有拒绝分支），改成互斥会改掉
  /// 「连发两条消息」的可见行为，超出本任务范围。计数让「已有几个 driver 在跑」
  /// 可观测，答复侧只在 count==0 时独占开跑。
  void Acquire(const std::string& session_id);

  /// 独占：仅在当前没有任何 driver 时把计数置为 1。
  /// @returns false 表示已有 turn 在跑（答复必须排队，不能并发再开一个 loop）。
  bool TryAcquireExclusive(const std::string& session_id);

  /// 释放一次占用（幂等；未占用时是空操作）。
  void Release(const std::string& session_id);

  /// @returns 该会话当前是否有 driver 在跑。
  bool Busy(const std::string& session_id) const;

  /// 引擎 Stop：清空整表。
  void DropAll();

 private:
  SessionRunGate() = default;
  mutable std::mutex mutex_;
  /// 会话 id -> 正在跑的 RunPrompt 个数（0 或缺项都表示空闲）。
  std::unordered_map<std::string, int> running_;
};

// ============================ 送进 agent 的钩子（避免改 engine.h）============================
//
// 为什么是进程级钩子而不是 Engine 的成员方法：本轮有多个并行任务同时持有
// src/core/include/dsh/core/engine.h（会话头/事件顺序/签名链…），往那个头里加一个
// 成员方法就是一次必然冲突的改动。task-71 的 attachWait 已经用过同一套做法
// （questions/wait_attach.h 顶部的 §2.2），这里沿用：装配层在 engine.cc 里用
// **成员函数体内的 lambda** 注册分发器 —— lambda 定义在 Engine 成员作用域里，
// 因此可以合法访问 FindSession / RunPrompt / mu_ 等私有成员；库侧只看这个函数面。

/// 把一条答复投进 agent 的分发器。
///
/// @param agent_id 会话 id（wire 上的 agentId）。
/// @param call_id continued 提问的 callId（收口时摘表用）。
/// @param message 答复 user message 本体（{@link BuildReplyMessage} 的输出）。
/// @param text 同一份正文（作 RunPrompt 的纯文本入参）。
/// @returns 失败只有一种：会话不存在（原版这条路径抛 CALLER_NOT_LIVE，
///          本内核没有独立的 agent 注册表，用「会话不存在」作等价判据）。
using ReplyDispatcher =
    std::function<Status(const std::string& agent_id, const std::string& call_id,
                         const Json& message, const std::string& text)>;

/// 装配层注册/清除分发器。传空 std::function 表示清除（Engine::Stop 调用）。
/// 线程约定：注册发生在 Engine::Start（单线程），之后只读；调用可能来自 WS 线程。
void SetReplyDispatcher(ReplyDispatcher dispatcher);

/// @returns 是否已注册分发器（未注册时 answer 必须失败，不能静默丢弃答复）。
bool HasReplyDispatcher();

/// 调用分发器。未注册时返回 kUnsupported —— 宁可显式失败，也不假装答复已被接受。
Status DispatchReply(const std::string& agent_id, const std::string& call_id,
                     const Json& message, const std::string& text);

/// userQuestions/answer 的一元端点处理器（实现在 src/core/endpoints.cc）。
///
/// 声明放在本模块头而不是 engine.h：Router 的 Handler 是自由函数指针，
/// 而 endpoints.cc 已经 include 了本头（它要给 RegisterEndpoints 用），
/// 于是「端点实现」与「端点注册」都在任务写入范围内，一行都不用碰 engine.h。
Status UserQuestionsAnswerRpc(const Json& args, Json* value, void* user);

/// 把模型侧提问项序列化成服务词表（types.ts:55-70 的 AskUserQuestionItem）：
/// {id, question, header?, options:[{label,description?}]?, multiSelect?}。
/// 「有值才展开」与 projection.ts:63-77 的 questionSchema transform 同口径。
Json QuestionToServiceJson(const QuestionItem& question);

/// 校验并规范化答复批次（原版 index.ts:180-190 的 BAD_ANSWER 判定）。
///
/// 原版**只查 id**：题数相等、每个 id 恰好出现一次；**不查 label**
/// （label 的对账发生在瀑布回执那一侧，见本内核 waterfall.cc:555-591）。
/// 本函数保持同口径，不额外收紧 —— 事后作答本来就没有前台回执那条链。
///
/// @param answer args.answer，形状必须是恰好 {answers:[...]}（严格描述符
///        typert.host.js:103-108 的 additionalProperties:false）；
///        每个元素恰好 {id, selected[, custom]}。
/// @param questions 原提问（来自 AskQuestions 的副本）。
/// @param normalized_out 成功时写入规范化后的 {answers:[...]}（键序 id/selected/custom）。
/// @returns 失败时 kArgumentsInvalid，message 说明哪一条不合格。
Status NormalizeAnswerBatch(const Json& answer, const std::vector<QuestionItem>& questions,
                            Json* normalized_out);

/// 构造原版答复 user message（index.ts:191-200）。
/// @param call_id continued 提问的 callId。
/// @param questions 原提问（服务词表序列化）。
/// @param normalized {@link NormalizeAnswerBatch} 的输出。
/// @returns {id, role:'user', content:[{type:'text',text}], source:{kind,callId,outcome}}；
///          content[0].text 就是 {@link ReplyText} 的同一份文本。
Json BuildReplyMessage(const std::string& call_id,
                       const std::vector<QuestionItem>& questions,
                       const Json& normalized);

/// 答复正文（= content[0].text = JSON.stringify 后的 answer_to_pending_question 对象）。
/// @returns 紧凑 JSON；同时用作 RunPrompt 的纯文本入参（模型看到的就是它）。
std::string ReplyText(const std::string& call_id,
                      const std::vector<QuestionItem>& questions,
                      const Json& normalized);

}  // namespace questions
}  // namespace dsh
