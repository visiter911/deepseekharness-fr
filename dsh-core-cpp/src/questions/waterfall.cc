// SPDX-License-Identifier: Apache-2.0
#include "dsh/questions/waterfall.h"

#include <chrono>
#include <initializer_list>
#include <string_view>
#include <utility>

#include "dsh/core/bytes.h"
// 超时转 continued 的登记（userQuestions/answer 的唯一入口，见 question_answer.h）。
#include "dsh/questions/question_answer.h"

namespace dsh {
namespace questions {
namespace {

// 回执的字段集合是封闭的：多一个少一个都是客户端写错了，不能宽容通过。
bool HasExactKeys(const Json& value, std::initializer_list<std::string_view> keys) {
  if (!value.is_object()) return false;
  if (value.object().size() != keys.size()) return false;
  for (const auto& entry : value.object()) {
    bool found = false;
    for (std::string_view key : keys) {
      if (entry.first == key) {
        found = true;
        break;
      }
    }
    if (!found) return false;
  }
  return true;
}

// 只有类型对得上才算有效字段；缺失或类型不符都返回 nullptr。
const Json* MemberOfType(const Json& object, std::string_view key, Json::Type type) {
  if (!object.is_object()) return nullptr;
  const Json* member = object.find(key);
  if (member == nullptr || member->type() != type) return nullptr;
  return member;
}

Status ArgumentsInvalid(std::string message) {
  return Status::Error(ErrorCode::kArgumentsInvalid, std::move(message));
}

// 把客户端给的 error 塞进 details，便于上层原样透传。
std::string InvalidResultDetails(ErrorCode code, const std::string& message,
                                 const std::string& error_json) {
  JsonObject details;
  details.emplace_back("code", Json(std::string(ErrorCodeName(code))));
  details.emplace_back("message", Json(message));
  Json error;
  if (!error_json.empty()) {
    Json parsed;
    if (Json::Parse(error_json, &parsed).ok()) {
      error = std::move(parsed);
    } else {
      error = Json(error_json);
    }
  }
  details.emplace_back("error", std::move(error));
  return Json(std::move(details)).dump();
}

// 从 present 的 ack 里取 clientId；兼容裸 {clientId} 与 {value:{clientId}}。
std::string AckClientId(const Json& ack) {
  const Json* direct = MemberOfType(ack, "clientId", Json::Type::kString);
  if (direct != nullptr) return direct->as_string();
  const Json* value = MemberOfType(ack, "value", Json::Type::kObject);
  if (value != nullptr) {
    const Json* nested = MemberOfType(*value, "clientId", Json::Type::kString);
    if (nested != nullptr) return nested->as_string();
  }
  return std::string();
}

}  // namespace

const char* ApprovalOutcomeName(ApprovalOutcome outcome) {
  // 字面量逐字照原版 @deepseek-ai/dsh-user-approval/src/types.ts:32。
  switch (outcome) {
    case ApprovalOutcome::kAllowedOnce:
      return "allowed-once";
    case ApprovalOutcome::kRejected:
      return "rejected";
    case ApprovalOutcome::kCancelled:
      return "cancelled";
    case ApprovalOutcome::kUnavailable:
    default:
      return "unavailable";
  }
}

bool IsApprovalOutcomeName(std::string_view text) {
  return text == "allowed-once" || text == "rejected" || text == "cancelled" ||
         text == "unavailable";
}

ApprovalOutcome NormalizeApprovalOutcome(std::string_view text) {
  // 原版 index.ts:306-318：词表外的返回值（含 undefined / 非法字符串）
  // 一律归一化成 fail-closed 的 'unavailable'，不把开放 union 漏给调用方。
  if (text == "allowed-once") return ApprovalOutcome::kAllowedOnce;
  if (text == "rejected") return ApprovalOutcome::kRejected;
  if (text == "cancelled") return ApprovalOutcome::kCancelled;
  return ApprovalOutcome::kUnavailable;
}

bool WaterfallBroker::WaitForResolution(Waiter& waiter, int timeout_ms) {
  std::unique_lock<std::mutex> lock(mutex_);
  if (waiter.settled) return true;
  if (timeout_ms <= 0) {
    waiter.cv.wait(lock, [&waiter] { return waiter.settled; });
    return true;
  }
  return waiter.cv.wait_for(lock, std::chrono::milliseconds(timeout_ms),
                            [&waiter] { return waiter.settled; });
}

void WaterfallBroker::SettleLocked(Waiter& waiter, bool ok, ErrorCode code, std::string message,
                                   std::string error_json) {
  waiter.ok = ok;
  waiter.code = code;
  waiter.message = std::move(message);
  waiter.error_json = std::move(error_json);
  waiter.delivering = false;
  waiter.settled = true;
  waiter.cv.notify_all();
}

void WaterfallBroker::SetDefaultApprovalTimeoutMs(int timeout_ms) {
  std::lock_guard<std::mutex> lock(mutex_);
  default_approval_timeout_ms_ = timeout_ms;
}

std::size_t WaterfallBroker::PendingCount() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return pending_.size();
}

std::size_t WaterfallBroker::CancelPendingForAgent(const std::string& agent_id) {
  if (agent_id.empty()) return 0;
  std::lock_guard<std::mutex> lock(mutex_);
  std::size_t cancelled = 0;
  for (auto it = pending_.begin(); it != pending_.end();) {
    const std::shared_ptr<Waiter>& waiter = it->second;
    if (waiter == nullptr || waiter->agent_id != agent_id) {
      ++it;
      continue;
    }
    // 已结算 / 有回执在途：让 Deliver（或等待线程的收尾）按它自己的一次性语义
    // 落定，不能在这里二次结算覆盖结论。
    if (waiter->settled || waiter->delivering) {
      ++it;
      continue;
    }
    const bool approval = waiter->kind == "approval/request";
    if (approval) waiter->outcome = ApprovalOutcome::kCancelled;
    SettleLocked(*waiter, false, ErrorCode::kForbidden,
                 approval ? "approval request cancelled" : "question cancelled",
                 std::string());
    // 结算即摘除：与 Deliver 成功后、超时后等待线程的摘除同一口径。等待线程醒来
    // 还会再 erase 一次（对已摘除的键是 no-op）；迟到的回执得到 no pending event。
    it = pending_.erase(it);
    ++cancelled;
  }
  return cancelled;
}

Status WaterfallBroker::AskQuestions(const std::string& agent_id,
                                     const std::vector<QuestionItem>& qs,
                                     const std::string& call_id, int timeout_ms,
                                     std::function<Json(const PendingEvent&)> present,
                                     Json* answers_out) {
  if (answers_out == nullptr) return ArgumentsInvalid("answers_out is null");
  if (!present) return ArgumentsInvalid("present callback is required");
  if (agent_id.empty()) return ArgumentsInvalid("agentId is required");
  if (qs.empty()) return ArgumentsInvalid("questions must not be empty");

  // 回执只能靠 id 与 label 对账，所以请求内两者都必须唯一，
  // 否则同一份答案会被判给多道题。
  for (std::size_t i = 0; i < qs.size(); ++i) {
    if (qs[i].id.empty()) {
      return ArgumentsInvalid("questions[" + std::to_string(i) + "].id is empty");
    }
    if (qs[i].question.empty()) {
      return ArgumentsInvalid("questions[" + std::to_string(i) + "].question is empty");
    }
    for (std::size_t j = 0; j < i; ++j) {
      if (qs[j].id == qs[i].id) {
        return ArgumentsInvalid("duplicate question id: " + qs[i].id);
      }
    }
    for (std::size_t a = 0; a < qs[i].options.size(); ++a) {
      if (qs[i].options[a].label.empty()) {
        return ArgumentsInvalid("questions[" + std::to_string(i) + "].options[" +
                                std::to_string(a) + "].label is empty");
      }
      for (std::size_t b = 0; b < a; ++b) {
        if (qs[i].options[b].label == qs[i].options[a].label) {
          return ArgumentsInvalid("duplicate option label: " + qs[i].options[a].label);
        }
      }
    }
  }

  PendingEvent event;
  event.event_id = RandomUuidV4();
  event.agent_id = agent_id;
  event.kind = "user-questions/request";
  event.call_id = call_id;

  JsonObject request;
  JsonArray questions;
  for (const QuestionItem& item : qs) {
    JsonObject question;
    question.emplace_back("id", Json(item.id));
    question.emplace_back("question", Json(item.question));
    if (!item.header.empty()) question.emplace_back("header", Json(item.header));
    JsonArray options;
    for (const QuestionOption& option : item.options) {
      JsonObject body;
      body.emplace_back("label", Json(option.label));
      if (!option.description.empty()) {
        body.emplace_back("description", Json(option.description));
      }
      options.emplace_back(Json(std::move(body)));
    }
    question.emplace_back("options", Json(std::move(options)));
    if (item.multi_select) question.emplace_back("multiSelect", Json(true));
    questions.emplace_back(Json(std::move(question)));
  }
  request.emplace_back("questions", Json(std::move(questions)));
  JsonObject wait;
  wait.emplace_back("callId", Json(call_id));
  wait.emplace_back("timed", Json(true));
  request.emplace_back("wait", Json(std::move(wait)));
  event.request = Json(std::move(request));

  auto waiter = std::make_shared<Waiter>();
  waiter->event_id = event.event_id;
  waiter->agent_id = agent_id;
  waiter->kind = event.kind;
  waiter->questions = qs;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    pending_.emplace(event.event_id, waiter);
  }

  // present 在锁外调用：回调整条链路可能很慢，持锁会把 Deliver 一起堵住。
  waiter->client_id = AckClientId(present(event));

  const bool settled = WaitForResolution(*waiter, timeout_ms);

  bool ok = false;
  ErrorCode code = ErrorCode::kOk;
  std::string message;
  std::string error_json;
  Json value;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    ok = settled && waiter->ok;
    code = waiter->code;
    message = waiter->message;
    error_json = waiter->error_json;
    value = waiter->value;
    pending_.erase(event.event_id);
  }

  if (!settled) {
    // 原版行为：超时不报错，转成一个可事后作答的占位答案。
    JsonObject pending_body;
    pending_body.emplace_back("pending", Json(true));
    pending_body.emplace_back("callId", Json(call_id));
    pending_body.emplace_back(
        "message", Json(std::string("question timed out; answer it later via the event id")));
    *answers_out = Json(std::move(pending_body));
    // 超时 = 这条提问转 continued（原版 userQuestions 投影的 tool/result 分支：
    // 结果文本是 pending 占位时把这个 call 的 state 置为 'continued'，
    // projection.ts:260-281 + isPendingResult(:164-175)）。原版靠重放日志折叠出这份
    // 状态；本内核没有投影层，就在**产生 pending 结果的同一处**登记 —— 同一个函数、
    // 同一个位置，不会漏也不会与日志漂移。
    //
    // 注意顺序：先写 answers_out 再登记。登记的是「之后仍可作答」，若调用方拿到
    // pending 后立刻崩溃，这条表项也不会被任何客户端寻址（客户端要 callId 才知道
    // 找哪一条），多留一条无害；反过来先登记后失败会漏掉可作答状态。
    QuestionStateHub::Instance().MarkContinued(agent_id, call_id, qs);
    return Status();
  }

  if (!ok) {
    // rejected 带上了客户端给的 error，保持 details 透传；其它失败也用统一的码。
    const ErrorCode error_code = code == ErrorCode::kOk ? ErrorCode::kArgumentsInvalid : code;
    const std::string error_message =
        message.empty() ? std::string("invalid Remote event result") : message;
    return Status::Error(error_code, error_message,
                         InvalidResultDetails(error_code, error_message, error_json));
  }

  *answers_out = std::move(value);
  return Status();
}

Status WaterfallBroker::AskApprovalOutcome(
    const std::string& agent_id, const std::string& tool_name, const std::string& call_id,
    const std::string& reason, std::function<Json(const PendingEvent&)> present,
    ApprovalOutcome* outcome_out) {
  if (outcome_out == nullptr) return ArgumentsInvalid("outcome_out is null");
  // 先写 fail-closed 的默认值：任何提前 return 的路径都不能留下"允许"。
  *outcome_out = ApprovalOutcome::kUnavailable;
  if (!present) return ArgumentsInvalid("present callback is required");
  if (agent_id.empty()) return ArgumentsInvalid("agentId is required");
  if (tool_name.empty()) return ArgumentsInvalid("toolName is required");

  PendingEvent event;
  event.event_id = RandomUuidV4();
  event.agent_id = agent_id;
  event.kind = "approval/request";
  event.call_id = call_id;

  JsonObject request;
  request.emplace_back("toolName", Json(tool_name));
  request.emplace_back("callId", Json(call_id));
  if (!reason.empty()) request.emplace_back("reason", Json(reason));
  event.request = Json(std::move(request));

  auto waiter = std::make_shared<Waiter>();
  waiter->event_id = event.event_id;
  waiter->agent_id = agent_id;
  waiter->kind = event.kind;
  int timeout_ms = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    pending_.emplace(event.event_id, waiter);
    timeout_ms = default_approval_timeout_ms_;
  }

  waiter->client_id = AckClientId(present(event));

  const bool settled = WaitForResolution(*waiter, timeout_ms);

  bool ok = false;
  ApprovalOutcome outcome = ApprovalOutcome::kUnavailable;
  ErrorCode code = ErrorCode::kOk;
  std::string message;
  std::string error_json;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    ok = settled && waiter->ok;
    outcome = waiter->outcome;
    code = waiter->code;
    message = waiter->message;
    error_json = waiter->error_json;
    // 结算即摘除：同一次审批不可能被第二个回执再结算一次，
    // 也不留任何跨调用的状态 —— 这就是「允许一次」的机制（见头文件）。
    pending_.erase(event.event_id);
  }

  if (!settled) {
    // fail-closed：没等到答案就是 withdrawn。原版把撤回归 'cancelled'
    // （types.ts:32 "withdrawn request"），三个非 allowed-once 值都不会放行。
    *outcome_out = ApprovalOutcome::kCancelled;
    return Status::Error(ErrorCode::kForbidden, "approval request timed out");
  }

  if (!ok) {
    // 用户明确说不 / 作答方报错 / 客户端不认领，结论都不是 allowed-once。
    // 这三种都是**合法的询问结果**，不是协议错误：原版 waterfall 里
    // next 会继续往下传，最终兜底 'unavailable'（index.ts:306-310），
    // 拒绝是 'rejected'，作答方抛错被吞成 'unavailable'（:311-318）。
    *outcome_out = outcome;
    if (code == ErrorCode::kOk || code == ErrorCode::kForbidden ||
        code == ErrorCode::kUnsupported) {
      return Status();
    }
    const std::string detail = message.empty() ? std::string("invalid Remote event result") : message;
    return Status::Error(code, detail, InvalidResultDetails(code, detail, error_json));
  }

  *outcome_out = outcome;
  return Status();
}

Status WaterfallBroker::AskApproval(const std::string& agent_id, const std::string& tool_name,
                                    const std::string& call_id, const std::string& reason,
                                    std::function<Json(const PendingEvent&)> present,
                                    bool* approved_out) {
  if (approved_out == nullptr) return ArgumentsInvalid("approved_out is null");
  // 兼容壳：只有 allowed-once 是 true；其余三个值（含失败路径）一律 false。
  // 这样 src/core/engine.cc 与 src/core/shell_ops.cc 不换 API 也保持原行为。
  *approved_out = false;
  ApprovalOutcome outcome = ApprovalOutcome::kUnavailable;
  const Status asked = AskApprovalOutcome(agent_id, tool_name, call_id, reason, std::move(present),
                                         &outcome);
  *approved_out = outcome == ApprovalOutcome::kAllowedOnce;
  return asked;
}

Status WaterfallBroker::Deliver(const Json& result_args) {
  if (!result_args.is_object()) return ArgumentsInvalid("result args must be an object");
  // 扁平且封闭：{clientId, eventId, outcome}，一个不多一个不少。
  if (!HasExactKeys(result_args, {"clientId", "eventId", "outcome"})) {
    return ArgumentsInvalid("expected exactly {clientId, eventId, outcome}");
  }

  const Json* client_id = MemberOfType(result_args, "clientId", Json::Type::kString);
  const Json* event_id = MemberOfType(result_args, "eventId", Json::Type::kString);
  if (client_id == nullptr || client_id->as_string().empty()) {
    return ArgumentsInvalid("clientId must be a non-empty string");
  }
  if (event_id == nullptr || event_id->as_string().empty()) {
    return ArgumentsInvalid("eventId must be a non-empty string");
  }

  const Json* outcome = result_args.find("outcome");
  if (outcome == nullptr || !outcome->is_object()) {
    return ArgumentsInvalid("outcome must be an object");
  }
  const Json* kind_value = MemberOfType(*outcome, "kind", Json::Type::kString);
  if (kind_value == nullptr) return ArgumentsInvalid("outcome.kind must be a string");
  const std::string outcome_kind = kind_value->as_string();

  // 三种 outcome 的字段集合各自封闭，防止客户端把 next/rejected 混着发。
  if (outcome_kind == "result") {
    if (!HasExactKeys(*outcome, {"kind", "value"})) {
      return ArgumentsInvalid("outcome kind=result expects exactly {kind, value}");
    }
    if (outcome->find("value") == nullptr) {
      return ArgumentsInvalid("outcome.value is required for kind=result");
    }
  } else if (outcome_kind == "next") {
    if (!HasExactKeys(*outcome, {"kind"})) {
      return ArgumentsInvalid("outcome kind=next expects exactly {kind}");
    }
  } else if (outcome_kind == "rejected") {
    if (!HasExactKeys(*outcome, {"kind", "error"})) {
      return ArgumentsInvalid("outcome kind=rejected expects exactly {kind, error}");
    }
    const Json* error = outcome->find("error");
    if (error == nullptr || (!error->is_object() && !error->is_string())) {
      return ArgumentsInvalid("outcome.error must be an object or string");
    }
  } else {
    return ArgumentsInvalid("outcome.kind must be one of result|next|rejected");
  }

  std::shared_ptr<Waiter> waiter;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = pending_.find(event_id->as_string());
    if (it == pending_.end()) {
      return Status::Error(ErrorCode::kNotFound,
                           "no pending event for eventId " + event_id->as_string());
    }
    waiter = it->second;
    // clientId 是作答凭据；凭据不对的回执不算数。
    if (!waiter->client_id.empty() && waiter->client_id != client_id->as_string()) {
      return Status::Error(ErrorCode::kForbidden,
                           "clientId mismatch for eventId " + event_id->as_string());
    }
    if (waiter->settled || waiter->delivering) {
      return Status::Error(ErrorCode::kGatewayInternal,
                           "event already settled: " + event_id->as_string());
    }
    // 占位：后续校验可能很慢，先挡住第二个回执并发的提交。
    waiter->delivering = true;

    if (outcome_kind == "next") {
      // 客户端说「我不处理这条」：原版把 next 继续往瀑布下游传，最终落到
      // 默认答案 () => 'unavailable'（user-approval/src/index.ts:306-310），
      // 也就是**问题照样算问过了，只是没有通道**，调用方按 fail-closed 拒。
      // 所以审批这里落 'unavailable' 并返回成功（回执本身是合法的），
      // 而不是抛一个协议错误 —— 后者会让上层把它当"回执坏了"而不是"没人管"。
      if (waiter->kind == "approval/request") {
        waiter->outcome = ApprovalOutcome::kUnavailable;
        SettleLocked(*waiter, false, ErrorCode::kUnsupported,
                     "event not handled by this client", std::string());
        return Status();
      }
      // 提问目前仍按 kUnsupported 回报（提问侧的 next 语义由 task-71 收口）。
      SettleLocked(*waiter, false, ErrorCode::kUnsupported,
                   "event not handled by this client", std::string());
      return Status::Error(ErrorCode::kUnsupported, "event not handled by this client");
    }
    if (outcome_kind == "rejected") {
      const std::string error_dump = outcome->find("error")->dump();
      if (waiter->kind == "approval/request") {
        // 作答方报错（客户端抛异常）：原版把它归一化成 'unavailable'
        // （api-remotes/src/index.ts:150-158 走 settled.reject，
        // user-approval/src/index.ts:311-318 吞成 'unavailable'），
        // **不是** 'rejected' —— 'rejected' 只来自用户显式点拒绝。
        // 结论本身不是错误，让上层按词表叙述。
        waiter->outcome = ApprovalOutcome::kUnavailable;
        SettleLocked(*waiter, false, ErrorCode::kForbidden, "approval answerer failed", error_dump);
        return Status();
      }
      SettleLocked(*waiter, false, ErrorCode::kForbidden, "questions rejected", error_dump);
      return Status::Error(ErrorCode::kForbidden, "questions rejected",
                           InvalidResultDetails(ErrorCode::kForbidden, "questions rejected",
                                                error_dump));
    }
    if (waiter->kind == "approval/request") {
      // 审批回执：outcome.kind == "result"，value 是**裸字符串**（不是对象）。
      //
      // 原版链路逐段核对过：
      //   * 浏览器端 `PendingApproval.answer('allowed-once' | 'rejected')`
      //     （client-ui-approval/src/client/contract/slots.ts:76,148-152；
      //      ApprovalPanel.tsx:17-18 把「允许一次」映射成 'allowed-once'）；
      //   * 客户端把它塞进 outcome.value 原样上行
      //     （api-gateway/src/client/remote-events.ts:220 附近的 answer()）；
      //   * Host 端 parseRemoteEventResult 只校验 value 是 lossless JSON，
      //     不认字段名（api-gateway/src/stream-protocol.ts:118-128）；
      //   * api-remotes/src/index.ts:150-153 把 outcome.value **原样**交给
      //     瀑布作答方，于是 user-approval 收到的就是那个字符串；
      //   * user-approval/src/index.ts:314 用 OUTCOMES.includes(outcome) 归一化，
      //     词表外的值一律 'unavailable'。
      // 所以这里必须接受字符串；对象 {approved:bool} 是本内核自创的旧形状，
      // 原版客户端永远不会发（审计 A4 #87）。
      const Json* value = outcome->find("value");
      std::string raw;
      if (value != nullptr && value->is_string()) {
        raw = value->as_string();
      } else if (value != nullptr && value->is_object()) {
        // 兼容窗口：旧 Flutter 客户端仍发 {"approved": true}。
        // 只做单向翻译（true -> allowed-once），保证升级期间不炸；
        // 一旦两端都升级完可以删掉这一段。
        const Json* legacy =
            MemberOfType(*value, "approved", Json::Type::kBool);
        if (legacy != nullptr) raw = legacy->as_bool() ? "allowed-once" : "rejected";
      }
      if (raw.empty()) {
        SettleLocked(*waiter, false, ErrorCode::kArgumentsInvalid,
                     "approval result needs string value (allowed-once|rejected|cancelled|unavailable)",
                     std::string());
        return ArgumentsInvalid(
            "approval result value must be one of allowed-once|rejected|cancelled|unavailable");
      }
      // 词表外 -> 'unavailable'（原版 index.ts:314 的归一化，fail-closed）。
      waiter->outcome = NormalizeApprovalOutcome(raw);
      waiter->value = Json(raw);
      SettleLocked(*waiter, true, ErrorCode::kOk, std::string(), std::string());
      return Status();
    }
  }

  // 剩下的是提问 + result：校验失败也要落定，否则调用线程会一直卡到超时。
  // 长校验放在锁外，避免阻塞其它挂起事件。
  auto fail = [&](ErrorCode code, std::string message) {
    std::lock_guard<std::mutex> lock(mutex_);
    SettleLocked(*waiter, false, code, message, std::string());
    return Status::Error(code, std::move(message));
  };

  const Json* value = outcome->find("value");
  if (value == nullptr || !value->is_object()) {
    return fail(ErrorCode::kArgumentsInvalid, "outcome.value must be an object");
  }
  const Json* answers = MemberOfType(*value, "answers", Json::Type::kArray);
  if (answers == nullptr) {
    return fail(ErrorCode::kArgumentsInvalid, "value.answers must be an array");
  }

  const auto& answer_list = answers->array();
  JsonArray normalized;
  for (std::size_t i = 0; i < answer_list.size(); ++i) {
    const Json& answer = answer_list[i];
    if (!HasExactKeys(answer, {"id", "selected"}) &&
        !HasExactKeys(answer, {"id", "selected", "custom"})) {
      return fail(ErrorCode::kArgumentsInvalid,
                  "answers[" + std::to_string(i) + "] expects {id, selected[, custom]}");
    }
    const Json* id = MemberOfType(answer, "id", Json::Type::kString);
    const Json* selected = MemberOfType(answer, "selected", Json::Type::kArray);
    const Json* custom = MemberOfType(answer, "custom", Json::Type::kString);
    if (id == nullptr || selected == nullptr) {
      return fail(ErrorCode::kArgumentsInvalid,
                  "answers[" + std::to_string(i) + "] needs string id and array selected");
    }
    for (std::size_t j = 0; j < i; ++j) {
      const Json* prev = MemberOfType(answer_list[j], "id", Json::Type::kString);
      if (prev != nullptr && prev->as_string() == id->as_string()) {
        return fail(ErrorCode::kArgumentsInvalid,
                    "duplicate answer for question " + id->as_string());
      }
    }
    for (const Json& label : selected->array()) {
      if (!label.is_string()) {
        return fail(ErrorCode::kArgumentsInvalid,
                    "answers[" + std::to_string(i) + "].selected must be strings");
      }
    }
    JsonObject item;
    item.emplace_back("id", Json(id->as_string()));
    item.emplace_back("selected", Json(*selected));
    if (custom != nullptr) item.emplace_back("custom", Json(custom->as_string()));
    normalized.emplace_back(Json(std::move(item)));
  }

  // 与原始请求对账：题数一致、id 不偏、label 是原文、单选不超选。
  if (waiter->questions.size() != normalized.size()) {
    return fail(ErrorCode::kArgumentsInvalid,
                "answers must cover every question exactly once");
  }
  for (const QuestionItem& item : waiter->questions) {
    const Json* match = nullptr;
    for (const Json& answer : normalized) {
      const Json* answer_id = MemberOfType(answer, "id", Json::Type::kString);
      if (answer_id != nullptr && answer_id->as_string() == item.id) {
        match = &answer;
        break;
      }
    }
    if (match == nullptr) {
      return fail(ErrorCode::kArgumentsInvalid, "missing answer for question " + item.id);
    }
    const Json* selected = MemberOfType(*match, "selected", Json::Type::kArray);
    const Json* custom = MemberOfType(*match, "custom", Json::Type::kString);
    if (!item.multi_select && selected->array().size() > 1) {
      return fail(ErrorCode::kArgumentsInvalid, "question " + item.id + " is single-select");
    }
    for (const Json& label : selected->array()) {
      bool known = false;
      for (const QuestionOption& option : item.options) {
        if (option.label == label.as_string()) {
          known = true;
          break;
        }
      }
      // selected 装的是 label 原文；对不上又没给 custom，就是客户端自造选项。
      if (!known && custom == nullptr) {
        return fail(ErrorCode::kArgumentsInvalid,
                    "unknown option label for question " + item.id + ": " + label.as_string());
      }
    }
  }

  JsonObject body;
  body.emplace_back("answers", Json(std::move(normalized)));
  {
    std::lock_guard<std::mutex> lock(mutex_);
    waiter->value = Json(std::move(body));
    SettleLocked(*waiter, true, ErrorCode::kOk, std::string(), std::string());
  }
  return Status();
}

}  // namespace questions
}  // namespace dsh