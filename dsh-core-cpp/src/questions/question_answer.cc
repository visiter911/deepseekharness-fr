// SPDX-License-Identifier: Apache-2.0
// src/questions/question_answer.cc —— userQuestions/answer 的状态表与答复构造。
//
// 协议、返回值语义与全部原版出处见 question_answer.h 顶部注释；这里只补实现细节。
#include "dsh/questions/question_answer.h"

#include <chrono>
#include <initializer_list>
#include <string_view>
#include <utility>

// RandomUuidV4：答复消息 id 每次必须唯一（原版 createUserMessage 自动生成）。
#include "dsh/core/bytes.h"

namespace dsh {
namespace questions {
namespace {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

/// 字段集合封闭判定（与 waterfall.cc 的同名工具同一口径）：
/// 原版描述符里 answer / answers[i] 都是 additionalProperties:false
/// （dsh-user-questions/lib/typert.host.js:103-108 的 strictCodec），
/// 多一个键在被 gateway 层拒绝前先在这里拒绝，错误信息更容易定位。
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

Status Invalid(std::string message) {
  return Status::Error(ErrorCode::kArgumentsInvalid, std::move(message));
}

}  // namespace

QuestionStateHub& QuestionStateHub::Instance() {
  // 函数内静态：C++11 起线程安全（magic static），不需要额外锁。
  static QuestionStateHub hub;
  return hub;
}

std::string QuestionStateHub::KeyOf(const std::string& agent_id, const std::string& call_id) {
  // agentId 是 session-<uuid>、callId 是 call_<uuid>，都不含 '\n'；
  // 仍用 '\n' 分隔而不是拼接，避免两个不同 (a,b) 拼出同一个键。
  return agent_id + "\n" + call_id;
}

ContinuedQuestion* QuestionStateHub::FindLocked(const std::string& agent_id,
                                                const std::string& call_id) {
  const auto it = entries_.find(KeyOf(agent_id, call_id));
  return it == entries_.end() ? nullptr : &it->second;
}

void QuestionStateHub::MarkContinued(const std::string& agent_id, const std::string& call_id,
                                     const std::vector<QuestionItem>& questions) {
  if (agent_id.empty() || call_id.empty() || questions.empty()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  ContinuedQuestion entry;
  entry.agent_id = agent_id;
  entry.call_id = call_id;
  entry.questions = questions;
  entry.continued_at_ms = NowMs();
  entry.replied = false;
  // 覆盖而不是插入：同一 (agent,call) 重复登记只可能来自游标重放/重复结算，
  // 保留两份会让「哪一份的 questions 是准的」变得不确定。
  entries_[KeyOf(agent_id, call_id)] = std::move(entry);
}

bool QuestionStateHub::Lookup(const std::string& agent_id, const std::string& call_id,
                              ContinuedQuestion* out) const {
  if (out == nullptr) return false;
  std::lock_guard<std::mutex> lock(mutex_);
  const auto it = entries_.find(KeyOf(agent_id, call_id));
  if (it == entries_.end()) return false;
  *out = it->second;
  return true;
}

bool QuestionStateHub::ClaimReply(const std::string& agent_id, const std::string& call_id,
                                  ContinuedQuestion* out) {
  std::lock_guard<std::mutex> lock(mutex_);
  ContinuedQuestion* entry = FindLocked(agent_id, call_id);
  if (entry == nullptr) return false;
  if (entry->replied) return false;
  entry->replied = true;
  if (out != nullptr) *out = *entry;
  return true;
}

void QuestionStateHub::CancelReply(const std::string& agent_id, const std::string& call_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  ContinuedQuestion* entry = FindLocked(agent_id, call_id);
  if (entry != nullptr) entry->replied = false;
}

void QuestionStateHub::DropAnswered(const std::string& agent_id, const std::string& call_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  entries_.erase(KeyOf(agent_id, call_id));
}

void QuestionStateHub::DropAgent(const std::string& agent_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  const std::string prefix = agent_id + "\n";
  for (auto it = entries_.begin(); it != entries_.end();) {
    if (it->first.compare(0, prefix.size(), prefix) == 0) {
      it = entries_.erase(it);
    } else {
      ++it;
    }
  }
}

void QuestionStateHub::QueueReply(const std::string& agent_id, const std::string& call_id,
                                   Json message, std::string text) {
  if (agent_id.empty() || call_id.empty()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  QueuedReply reply;
  reply.call_id = call_id;
  reply.message = std::move(message);
  reply.text = std::move(text);
  reply.queued_at_ms = NowMs();
  queued_[agent_id].push_back(std::move(reply));
}

bool QuestionStateHub::TakeQueuedReply(const std::string& agent_id, std::string* call_id_out,
                                       Json* message_out, std::string* text_out) {
  std::lock_guard<std::mutex> lock(mutex_);
  const auto it = queued_.find(agent_id);
  if (it == queued_.end() || it->second.empty()) return false;
  QueuedReply& front = it->second.front();
  if (call_id_out != nullptr) *call_id_out = front.call_id;
  if (message_out != nullptr) *message_out = front.message;
  if (text_out != nullptr) *text_out = front.text;
  it->second.erase(it->second.begin());
  if (it->second.empty()) queued_.erase(it);
  return true;
}

std::size_t QuestionStateHub::QueuedCount(const std::string& agent_id) const {
  std::lock_guard<std::mutex> lock(mutex_);
  // 空串 = 全局总数（诊断端点/探针用）。
  if (!agent_id.empty()) {
    const auto it = queued_.find(agent_id);
    return it == queued_.end() ? 0 : it->second.size();
  }
  std::size_t total = 0;
  for (const auto& kv : queued_) total += kv.second.size();
  return total;
}

void QuestionStateHub::DropAll() {
  std::lock_guard<std::mutex> lock(mutex_);
  entries_.clear();
  queued_.clear();
}

std::size_t QuestionStateHub::EntryCount() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return entries_.size();
}

std::size_t QuestionStateHub::RepliedCount() const {
  std::lock_guard<std::mutex> lock(mutex_);
  std::size_t count = 0;
  for (const auto& kv : entries_) {
    if (kv.second.replied) ++count;
  }
  return count;
}

Json QuestionToServiceJson(const QuestionItem& question) {
  JsonObject out;
  out.emplace_back("id", Json(question.id));
  out.emplace_back("question", Json(question.question));
  // 「有值才展开」：projection.ts:63-77 的 transform 对 undefined 字段直接省略，
  // 不是写 null/空串 —— 客户端按「键存在」判定有无标题与选项。
  if (!question.header.empty()) out.emplace_back("header", Json(question.header));
  if (!question.options.empty()) {
    JsonArray options;
    for (const QuestionOption& option : question.options) {
      JsonObject body;
      body.emplace_back("label", Json(option.label));
      if (!option.description.empty()) {
        body.emplace_back("description", Json(option.description));
      }
      options.emplace_back(Json(JsonObject(std::move(body))));
    }
    out.emplace_back("options", Json(std::move(options)));
  }
  if (question.multi_select) out.emplace_back("multiSelect", Json(true));
  return Json(JsonObject(std::move(out)));
}

SessionRunGate& SessionRunGate::Instance() {
  static SessionRunGate gate;
  return gate;
}

void SessionRunGate::Acquire(const std::string& session_id) {
  if (session_id.empty()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  ++running_[session_id];
}

bool SessionRunGate::TryAcquireExclusive(const std::string& session_id) {
  if (session_id.empty()) return false;
  std::lock_guard<std::mutex> lock(mutex_);
  int& count = running_[session_id];
  if (count > 0) return false;
  count = 1;
  return true;
}

void SessionRunGate::Release(const std::string& session_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  const auto it = running_.find(session_id);
  if (it == running_.end()) return;
  if (it->second > 0) --it->second;
  if (it->second == 0) running_.erase(it);
}

bool SessionRunGate::Busy(const std::string& session_id) const {
  std::lock_guard<std::mutex> lock(mutex_);
  const auto it = running_.find(session_id);
  return it != running_.end() && it->second > 0;
}

void SessionRunGate::DropAll() {
  std::lock_guard<std::mutex> lock(mutex_);
  running_.clear();
}

// ============================ 分发器（进程级单例）============================
namespace {

std::mutex& DispatcherMutex() {
  static std::mutex mutex;
  return mutex;
}

ReplyDispatcher& DispatcherSlot() {
  static ReplyDispatcher dispatcher;
  return dispatcher;
}

}  // namespace

void SetReplyDispatcher(ReplyDispatcher dispatcher) {
  std::lock_guard<std::mutex> lock(DispatcherMutex());
  DispatcherSlot() = std::move(dispatcher);
}

bool HasReplyDispatcher() {
  std::lock_guard<std::mutex> lock(DispatcherMutex());
  return static_cast<bool>(DispatcherSlot());
}

Status DispatchReply(const std::string& agent_id, const std::string& call_id,
                     const Json& message, const std::string& text) {
  // 拷贝一份再放锁调用：分发器会起线程/拿会话锁，持着本锁调用会把
  // Engine::Stop 的清除动作卡在一条可能很慢的路径后面。
  ReplyDispatcher dispatcher;
  {
    std::lock_guard<std::mutex> lock(DispatcherMutex());
    dispatcher = DispatcherSlot();
  }
  if (!dispatcher) {
    return Status::Error(ErrorCode::kUnsupported,
                         "no reply dispatcher is attached: cannot steer the answer into the agent");
  }
  return dispatcher(agent_id, call_id, message, text);
}

Status NormalizeAnswerBatch(const Json& answer, const std::vector<QuestionItem>& questions,
                            Json* normalized_out) {
  if (normalized_out == nullptr) return Invalid("normalized_out is null");
  if (questions.empty()) {
    // 调用方只能从 continued 表里拿到 questions；空列表说明表项已坏，
    // 不该把一次结构正确的答复判成 BAD_ANSWER，按参数错误上抛。
    return Invalid("continued question has no recorded questions");
  }
  if (!answer.is_object()) return Invalid("answer must be an object");
  // 严格 {answers:[...]}：描述符的 additionalProperties:false。
  if (!HasExactKeys(answer, {"answers"})) {
    return Invalid("answer expects exactly {answers}");
  }
  const Json* answers = answer.find("answers");
  if (answers == nullptr || !answers->is_array()) {
    return Invalid("answer.answers must be an array");
  }

  JsonArray normalized;
  for (std::size_t i = 0; i < answers->array().size(); ++i) {
    const Json& item = answers->array()[i];
    const std::string at = "answer.answers[" + std::to_string(i) + "]";
    if (!HasExactKeys(item, {"id", "selected"}) &&
        !HasExactKeys(item, {"id", "selected", "custom"})) {
      return Invalid(at + " expects exactly {id, selected[, custom]}");
    }
    const Json* id = item.find("id");
    const Json* selected = item.find("selected");
    const Json* custom = item.find("custom");
    if (id == nullptr || !id->is_string() || id->as_string().empty()) {
      return Invalid(at + ".id must be a non-empty string");
    }
    if (selected == nullptr || !selected->is_array()) {
      return Invalid(at + ".selected must be an array");
    }
    for (std::size_t j = 0; j < selected->array().size(); ++j) {
      if (!selected->array()[j].is_string()) {
        return Invalid(at + ".selected[" + std::to_string(j) + "] must be a string");
      }
    }
    if (custom != nullptr && !custom->is_string()) {
      return Invalid(at + ".custom must be a string");
    }
    JsonObject entry;
    entry.emplace_back("id", Json(id->as_string()));
    entry.emplace_back("selected", Json(*selected));
    if (custom != nullptr) entry.emplace_back("custom", Json(custom->as_string()));
    normalized.emplace_back(Json(JsonObject(std::move(entry))));
  }

  // 原版 index.ts:183-190：id 去重后数量必须等于题数，且原提问的每个 id 都出现。
  // 注意原版**不**校验 selected 里的 label（那是瀑布回执侧的职责）。
  std::vector<std::string> seen;
  for (const Json& item : normalized) {
    const std::string id = item.get_string("id");
    for (const std::string& prev : seen) {
      if (prev == id) return Invalid("duplicate answer for question " + id);
    }
    seen.push_back(id);
  }
  if (seen.size() != questions.size()) {
    return Invalid("the answer batch must name each of the " +
                   std::to_string(questions.size()) + " questions exactly once");
  }
  for (const QuestionItem& question : questions) {
    bool found = false;
    for (const std::string& id : seen) {
      if (id == question.id) {
        found = true;
        break;
      }
    }
    if (!found) return Invalid("missing answer for question " + question.id);
  }

  JsonObject out;
  out.emplace_back("answers", Json(std::move(normalized)));
  *normalized_out = Json(JsonObject(std::move(out)));
  return Status();
}

std::string ReplyText(const std::string& call_id,
                      const std::vector<QuestionItem>& questions,
                      const Json& normalized) {
  // 键序逐字照 index.ts:195-198 的对象字面量：kind / tool / callId / questions / answers。
  JsonObject body;
  body.emplace_back("kind", Json(std::string("answer_to_pending_question")));
  body.emplace_back("tool", Json(std::string("ask_user_question")));
  body.emplace_back("callId", Json(call_id));
  JsonArray question_list;
  for (const QuestionItem& question : questions) {
    question_list.push_back(QuestionToServiceJson(question));
  }
  body.emplace_back("questions", Json(std::move(question_list)));
  // answers 取规范化结果里那一段（已经是 {answers:[...]} 的成员）。
  const Json* answers = normalized.find("answers");
  body.emplace_back("answers", answers == nullptr ? Json(JsonArray{}) : *answers);
  return Json(JsonObject(std::move(body))).dump();
}

Json BuildReplyMessage(const std::string& call_id,
                       const std::vector<QuestionItem>& questions,
                       const Json& normalized) {
  // source 三字段逐字照 index.ts:192：{kind:'user-question-reply', callId, outcome:'answered'}。
  JsonObject source;
  source.emplace_back("kind", Json(std::string("user-question-reply")));
  source.emplace_back("callId", Json(call_id));
  source.emplace_back("outcome", Json(std::string("answered")));

  JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(ReplyText(call_id, questions, normalized)));
  JsonArray content;
  content.emplace_back(Json(JsonObject(std::move(block))));

  JsonObject message;
  // id 必须每条唯一：原版 createUserMessage 自动生成，And de-dup 侧按消息 id 认人。
  message.emplace_back("id", Json("user-question-reply-" + RandomUuidV4()));
  message.emplace_back("role", Json(std::string("user")));
  message.emplace_back("content", Json(std::move(content)));
  message.emplace_back("source", Json(JsonObject(std::move(source))));
  return Json(JsonObject(std::move(message)));
}

}  // namespace questions
}  // namespace dsh
