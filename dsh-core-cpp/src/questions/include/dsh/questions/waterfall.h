// SPDX-License-Identifier: Apache-2.0
// src/questions/include/dsh/questions/waterfall.h —— 问答与审批的瀑布事件。
//
// 形状基线见 docs/WIRE-CONTRACT.md §3.1：waterfall 帧里 value.event 是
// "user-questions/request" 或 "approval/request"，客户端用 $events/result 作答，
// 其 args 是扁平的 {clientId, eventId, outcome}（不是 {request:{...}}）。
// 本模块只负责事件生命周期、答案校验与阻塞唤醒；传输交给 present 回调。
#pragma once

#include <condition_variable>
#include <cstddef>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace questions {

/// 一个可选项：label 是客户端回传时唯一可用的凭据（不是 id、不是下标）。
struct QuestionOption {
  std::string label;
  std::string description;
};

/// 一道提问。
struct QuestionItem {
  std::string id;
  std::string question;
  std::string header;  ///< 可空：为空时不下发 header 字段
  std::vector<QuestionOption> options;
  bool multi_select = false;
};

/// 一次挂起的事件；present 回调拿到它并推给客户端。
struct PendingEvent {
  std::string event_id;  ///< uuid，后续回执靠它找回等待者
  std::string agent_id;  ///< session-<uuid>
  std::string kind;      ///< "user-questions/request" 或 "approval/request"
  Json request;          ///< 原样透传给客户端的 request 体
  std::string call_id;
};

/// 审批结论的封闭词表，逐字照原版
/// `@deepseek-ai/dsh-user-approval/src/types.ts:32`：
///
///   ApprovalOutcome = 'allowed-once' | 'rejected' | 'cancelled' | 'unavailable'
///
/// 四个值各自的语义（types.ts:28-32 的注释原文）：
///   * allowed-once —— "a one-shot grant"，**唯一**允许执行的值；
///   * rejected     —— "explicit rejection"，用户明确点了拒绝；
///   * cancelled    —— "withdrawn request"，请求被信号撤回（超时/取消也归这里）；
///   * unavailable  —— "unavailable answerer"，没有可用的作答通道，
///                     原版明确写 "Callers fail closed on 'unavailable'"。
///
/// 归一化规则（index.ts:306-318）：词表之外的值、以及作答方抛异常的，
/// 一律当作 'unavailable'（fail-closed），不留给调用方一个开放 union。
/// 所以本类型只有这四个值，函数入口对非法字符串做同款归一化。
enum class ApprovalOutcome {
  kAllowedOnce,  ///< allowed-once：一次性放行，**只对这一次调用生效**
  kRejected,     ///< rejected：用户明确拒绝
  kCancelled,    ///< cancelled：请求被撤回（超时也是一种 withdrawn）
  kUnavailable,  ///< unavailable：没有可用作答通道，fail-closed
};

/// @returns wire 字符串（逐字等于原版 ApprovalOutcome 的字面量）。
const char* ApprovalOutcomeName(ApprovalOutcome outcome);
/// @returns 是否词表内的值；不在词表内的调用方必须按 kUnavailable 处理。
bool IsApprovalOutcomeName(std::string_view text);
/// 把不可信字符串归一化成封闭词表（原版 index.ts:314 的行为）。
/// @returns 词表外的输入一律返回 kUnavailable（fail-closed）。
ApprovalOutcome NormalizeApprovalOutcome(std::string_view text);

/// 并发安全的问答/审批 broker。
///
/// 线程模型：AskQuestions / AskApproval 在调用线程阻塞，Deliver 可在任意线程调用；
/// 多个事件用 event_id 索引，互不影响。
///
/// 结果约定（ErrorCode 没有专门的「被拒绝」码，故复用最接近的语义码）：
///   * outcome.kind == "result"    -> 校验通过，返回 kOk；
///   * outcome.kind == "next"      -> 本处理器未接管，返回 kUnsupported
///                                    （原版瀑布的兜底是 'unavailable'，见下）；
///   * outcome.kind == "rejected"  -> 作答方报错，原版归一化成 'unavailable'
///                                    （api-remotes/src/index.ts:150-158 的
///                                    settled.reject -> user-approval/index.ts:311-318），
///                                    本 broker 同样落成 'unavailable' 而不是"用户拒绝"。
/// 提问超时不算错误：返回 kOk 且 answers_out 为 {pending:true,callId,message}；
/// 审批超时按 fail-closed 处理（kCancelled + 非 ok），**结论永远不是 allowed-once**。
class WaterfallBroker final {
 public:
  WaterfallBroker() = default;
  WaterfallBroker(const WaterfallBroker&) = delete;
  WaterfallBroker& operator=(const WaterfallBroker&) = delete;

  /// 发起提问并阻塞等答案或超时。
  /// @param agent_id 会话 id。
  /// @param qs 非空；id 与 label 在请求内必须唯一（回执只能靠 label 匹配）。
  /// @param call_id 写进 request.wait.callId。
  /// @param timeout_ms <=0 表示一直等；>0 时超时返回 kOk 且 answers_out 为
  ///        {pending:true, callId, message}。
  /// @param present 把事件推给客户端；返回的 ack 里若有 clientId 会被记下用于回执自检。
  /// @param answers_out 成功时写入 {answers:[{id,selected[,custom]}]}。
  Status AskQuestions(const std::string& agent_id, const std::vector<QuestionItem>& qs,
                      const std::string& call_id, int timeout_ms,
                      std::function<Json(const PendingEvent&)> present,
                      Json* answers_out);

  /// 发起审批并阻塞等结果（原版形状：返回封闭词表的 ApprovalOutcome）。
  ///
  /// @returns Status 只表示「这次询问是否走完了协议」；**结论在 outcome_out 里**，
  ///   且只有 kAllowedOnce 才允许执行（原版 pipeline.ts:465-479：allowed-once
  ///   放行，其余三个值全部 deny，并各自带不同的 APPROVAL_* 原因码）。
  ///   超时 = kCancelled（withdrawn），无作答通道 = kUnavailable，用户说不 =
  ///   kRejected —— 三者都不是 allowed-once，天然 fail-closed。
  /// @note 「一次」的保证来自本 broker 的结算是**一次性**的：每个 event_id
  ///   只能结算一次（Deliver 的 settled/delivering 双闸），结算后立即从
  ///   pending_ 摘除，不写任何持久授权表；下一次同类调用会重新发一轮
  ///   approval/request（原版同款：`dsh-sdk-protocol/src/types.ts:233`
  ///   "One-shot client decision; grants never persist beyond this operation."）。
  Status AskApprovalOutcome(const std::string& agent_id, const std::string& tool_name,
                            const std::string& call_id, const std::string& reason,
                            std::function<Json(const PendingEvent&)> present,
                            ApprovalOutcome* outcome_out);

  /// 兼容壳：把 {@link AskApprovalOutcome} 的结论压成 bool（kAllowedOnce == true）。
  ///
  /// 保留是因为 `src/core/engine.cc` 与 `src/core/shell_ops.cc` 暂时仍按 bool
  /// 消费（两文件不在本任务的写入范围内），且行为与原实现完全一致：
  /// 只有 allowed-once 才是 true，rejected/cancelled/unavailable 都是 false。
  /// @param approved_out 结论；失败路径也会被写成 false（fail-closed）。
  Status AskApproval(const std::string& agent_id, const std::string& tool_name,
                     const std::string& call_id, const std::string& reason,
                     std::function<Json(const PendingEvent&)> present,
                     bool* approved_out);

  /// 客户端回执：扁平 {clientId, eventId, outcome}，字段集合严格校验。
  Status Deliver(const Json& result_args);

  /// 取消某个 agent（会话）名下所有仍挂起的事件（session/cancel 调用）。
  ///
  /// 等待者阻塞在本 broker 的 condition_variable 上、不轮询取消位；不主动唤醒
  /// 就要等到 10 分钟默认超时。本方法把匹配 agent_id 的挂起事件按一次性结算语义
  /// 落定并唤醒：
  ///   * 审批：outcome = kCancelled、ok = false、code = kForbidden、
  ///     message = "approval request cancelled" —— fail-closed，绝不放行；
  ///     AskApprovalOutcome 返回 ok 的 Status 且 outcome_out = kCancelled
  ///     （上层按词表把它叙述成 APPROVAL_CANCELLED）；
  ///   * 提问：ok = false、code = kForbidden、message = "question cancelled"，
  ///     AskQuestions 返回 kForbidden 错误（调用方把「提问失败：…」回给模型）。
  ///   * 已结算（settled）或已有回执在途（delivering）的条目不重复结算，
  ///     留给 Deliver 收尾；被取消的条目立即从 pending_ 摘除（不泄漏；
  ///     迟到的回执得到 no pending event）。
  /// @returns 本次实际取消的挂起事件数（诊断/测试用）。
  std::size_t CancelPendingForAgent(const std::string& agent_id);

  /// 调整 AskApproval / AskApprovalOutcome 的等待上限（毫秒；<=0 表示永久等待）。默认 10 分钟。
  void SetDefaultApprovalTimeoutMs(int timeout_ms);

  /// 当前挂起的事件数（诊断用）。
  std::size_t PendingCount() const;

 private:
  struct Waiter {
    std::string event_id;
    std::string agent_id;      ///< 归属会话；CancelPendingForAgent 按它匹配
    std::string kind;
    bool delivering = false;   ///< 有一个 Deliver 正在校验，防止重复回执并发提交
    bool settled = false;      ///< 结果已提交，等待者可以醒了
    bool ok = false;           ///< 回执形状与语义都通过校验
    /// 审批结论。默认 kUnavailable ——「没人回答」永远是 fail-closed，
    /// 不能因为字段默认值顺手变成放行（原版 types.ts:30 "fail closed on
    /// 'unavailable'"）。
    ApprovalOutcome outcome = ApprovalOutcome::kUnavailable;
    Json value;                ///< outcome.value 或规范化后的答案
    ErrorCode code = ErrorCode::kOk;  ///< 未通过时的失败码
    std::string message;              ///< 未通过时的可人读说明
    std::string error_json;           ///< outcome.error 的序列化文本
    std::string client_id;     ///< present 返回的 ack 里带的 clientId
    std::vector<QuestionItem> questions;  ///< 提问副本，Deliver 对账用
    std::condition_variable_any cv;
  };

  /// @returns true 表示已提交结果；false 表示超时。
  bool WaitForResolution(Waiter& waiter, int timeout_ms);
  /// 在锁内把某个事件标记为已提交并唤醒等待者。
  void SettleLocked(Waiter& waiter, bool ok, ErrorCode code, std::string message,
                    std::string error_json);

  mutable std::mutex mutex_;
  std::unordered_map<std::string, std::shared_ptr<Waiter>> pending_;
  int default_approval_timeout_ms_ = 10 * 60 * 1000;
};

}  // namespace questions
}  // namespace dsh
