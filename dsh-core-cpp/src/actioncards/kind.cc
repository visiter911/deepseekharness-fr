// SPDX-License-Identifier: Apache-2.0
// src/actioncards/kind.cc —— propose_action 工具声明、kind 注册表、propose 的拒绝链。
//
// 逐行对照 node_modules/@deepseek-ai/dsh-action-cards/src/index.ts：
//   defineTool(PROPOSE_ACTION)  :196-215（name/description/parameters 四键）
//   register                    :270-306
//   record 的派生 phase 检查     :314-320
//   declares                    :413-417
//   propose                     :419-448（六条拒绝分支 + 成功返回 :447）
#include "dsh/actioncards/kind.h"

#include <utility>

#include "dsh/actioncards/projection.h"

namespace dsh {
namespace actioncards {

namespace {

/// 原版 index.ts:156-158 的 issuesOf：
///   'Invalid details: ' + issues.map(i => '<path>: <message>').join('; ')
/// details 只有一层（fieldsSchema 是 record，不嵌套），所以路径恒为 'details'。
std::string IssuesOf(const std::string& message) {
  return "Invalid details: details: " + message;
}

/// 原版 index.ts:148-150 的 ownEntry：只认自有条目。
/// std::map 天然只含登记过的键，所以这里只需成员存在性判定。
const Kind* OwnEntry(const std::map<std::string, Kind>& record, const std::string& key) {
  auto it = record.find(key);
  return it == record.end() ? nullptr : &it->second;
}

/// 原版 index.ts:440 的 title.trim() === '' || brief.trim() === ''。
std::string Trimmed(std::string value) {
  const std::size_t begin = value.find_first_not_of(" \\t\\n\\r\\f\\v");
  if (begin == std::string::npos) return std::string();
  const std::size_t end = value.find_last_not_of(" \\t\\n\\r\\f\\v");
  return value.substr(begin, end - begin + 1);
}

/// 工具失败 Status：message 逐字是原版那句，details 带 {name, code} 身份。
///
/// 原版把 ActionCardError throw 出去，pipeline.ts:719-726 折成
/// content:[{type:'text',text:'Error: <message>'}] + isError + error.info={name,code}。
/// 本内核的 call_tool 用 Status 表达同一件事（agent_loop.cc 的 IdentityFromDetails
/// 把 details 里的 {name,code} 原样写进 data.error）。
Status CardError(const char* code, std::string message) {
  JsonObject details;
  details.emplace_back("name", Json(std::string(kActionCardErrorName)));
  details.emplace_back("code", Json(std::string(code)));
  return Status::Error(ErrorCode::kArgumentsInvalid, std::move(message),
                       Json(JsonObject(std::move(details))).dump());
}

}  // namespace

KindRegistry& KindRegistry::Instance() {
  static KindRegistry registry;
  return registry;
}

Status KindRegistry::Register(Kind kind) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (kinds_.find(kind.action) != kinds_.end()) {
    // 原版 index.ts:298 的 throw new Error(...)。本内核用 Status 表达同一失败。
    return Status::Error(ErrorCode::kGatewayInternal,
                         "action-cards: action \"" + kind.action + "\" is already registered");
  }
  const std::string action = kind.action;
  kinds_[action] = std::move(kind);
  retired_.erase(action);
  return Status();
}

bool KindRegistry::Unregister(const std::string& action) {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = kinds_.find(action);
  if (it == kinds_.end()) return false;
  kinds_.erase(it);
  // 原版 index.ts:302 的 retired.add(kind.action)：
  // 已卸下的 kind 仍可 record（卸载中的 drain 会记录在途工作的结论）。
  retired_[action] = true;
  return true;
}

bool KindRegistry::Lookup(const std::string& action, Kind* out) const {
  std::lock_guard<std::mutex> lock(mutex_);
  const Kind* found = OwnEntry(kinds_, action);
  if (found == nullptr) return false;
  if (out != nullptr) *out = *found;
  return true;
}

bool KindRegistry::Declares() const {
  std::lock_guard<std::mutex> lock(mutex_);
  // 原版 index.ts:413-417 是 skills !== undefined && 某个已注册 kind 的 skill 在 skills 里。
  // 本内核没有 skill 加载通道（见 kind.h 的 D1），退化成「注册表非空」。
  return !kinds_.empty();
}

std::vector<std::string> KindRegistry::Actions() const {
  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<std::string> out;
  out.reserve(kinds_.size());
  for (const auto& kv : kinds_) out.push_back(kv.first);
  return out;
}

bool KindRegistry::WasRegistered(const std::string& action) const {
  std::lock_guard<std::mutex> lock(mutex_);
  return retired_.find(action) != retired_.end();
}

void KindRegistry::Clear() {
  std::lock_guard<std::mutex> lock(mutex_);
  kinds_.clear();
  retired_.clear();
}

Json ProposeActionDeclaration() {
  // 原版 index.ts:199-204 的四参，类型/必填/说明逐字。
  JsonObject action_prop;
  action_prop.emplace_back("type", Json(std::string("string")));
  action_prop.emplace_back("description", Json(std::string("Action name from the skill.")));
  JsonObject title_prop;
  title_prop.emplace_back("type", Json(std::string("string")));
  title_prop.emplace_back("description", Json(std::string("Card title.")));
  JsonObject brief_prop;
  brief_prop.emplace_back("type", Json(std::string("string")));
  brief_prop.emplace_back("description", Json(std::string("What the action does, in the user’s language.")));
  JsonObject details_prop;
  details_prop.emplace_back("type", Json(std::string("object")));
  details_prop.emplace_back("additionalProperties", Json(true));
  details_prop.emplace_back("description",
                            Json(std::string("Fields the skill lists for this action.")));
  JsonObject properties;
  properties.emplace_back("action", Json(JsonObject(std::move(action_prop))));
  properties.emplace_back("title", Json(JsonObject(std::move(title_prop))));
  properties.emplace_back("brief", Json(JsonObject(std::move(brief_prop))));
  properties.emplace_back("details", Json(JsonObject(std::move(details_prop))));
  JsonArray required;
  required.emplace_back(Json(std::string("action")));
  required.emplace_back(Json(std::string("title")));
  required.emplace_back(Json(std::string("brief")));
  required.emplace_back(Json(std::string("details")));
  JsonObject parameters;
  parameters.emplace_back("type", Json(std::string("object")));
  parameters.emplace_back("properties", Json(JsonObject(std::move(properties))));
  parameters.emplace_back("required", Json(std::move(required)));
  JsonObject fn;
  fn.emplace_back("name", Json(std::string(kProposeAction)));
  fn.emplace_back("description", Json(std::string(
      "Show the user one optional action card under this answer. "
      "Call only as the skill that names the action instructs.")));
  fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  return Json(JsonObject(std::move(entry)));
}

Status RunPropose(const std::string& session_id, const Json& args, std::int64_t current_turn,
                  std::int64_t admitted_turn, std::int64_t queued, std::int64_t accepted_turn,
                  const std::string& origin, Json* value) {
  (void)session_id;
  // 原版 index.ts:423-428 —— 只认活根：subagent 的卡片永远用不上。
  if (origin == "subagent") {
    return CardError("ACTION_CARD_ROOT", "Cards are offered in the main conversation only.");
  }
  // 原版 index.ts:429-431 —— 队列里还有 >= queuedMessageLimit 条待读消息时拒发。
  if (queued >= kDefaultQueuedMessageLimit) {
    return CardError("ACTION_CARD_QUEUED",
                     "The user has queued more messages; show no card and answer briefly.");
  }
  // 原版 index.ts:432-434 —— 工具在 step 起点被声明，最后一个 kind 可能在此之前卸载。
  const Json* action_ptr = args.find("action");
  const std::string action =
      (action_ptr != nullptr && action_ptr->is_string()) ? action_ptr->as_string() : std::string();
  Kind kind;
  if (!KindRegistry::Instance().Lookup(action, &kind)) {
    // 文案逐字 index.ts:434：Unknown action "<x>". Registered actions: <csv>|none.
    const std::vector<std::string> registered = KindRegistry::Instance().Actions();
    std::string list;
    for (const std::string& name : registered) {
      if (!list.empty()) list += ", ";
      list += name;
    }
    if (list.empty()) list = "none";
    return CardError("ACTION_CARD_UNKNOWN",
                     "Unknown action \"" + action + "\". Registered actions: " + list + ".");
  }
  // 原版 index.ts:437-439 —— 本轮必须先加载 kind 的 skill。
  // 本内核没有 skill 加载通道（kind.h 的 D1），这一条**做不到**，故不假装：
  // 缺它只影响「模型没加载 skill 就出卡」这一种情形，而本内核目前零 kind，
  // 工具本身也不会被声明，所以没有可达的差异。如实记录在报告里。
  // 原版 index.ts:440 —— 空标题/空简介直接拒绝。
  const Json* title_ptr = args.find("title");
  const Json* brief_ptr = args.find("brief");
  const std::string title = (title_ptr != nullptr && title_ptr->is_string())
                               ? Trimmed(title_ptr->as_string())
                               : std::string();
  const std::string brief = (brief_ptr != nullptr && brief_ptr->is_string())
                               ? Trimmed(brief_ptr->as_string())
                               : std::string();
  if (title.empty() || brief.empty()) {
    return CardError("ACTION_CARD_BLANK", "Write a title and a brief.");
  }
  // 原版 index.ts:441-442 —— details 走 kind 自己的 schema，失败给原版口径文案。
  const Json* details_ptr = args.find("details");
  const Json details = (details_ptr != nullptr && details_ptr->is_object())
                           ? *details_ptr
                           : Json(JsonObject{});
  if (kind.details != nullptr) {
    std::string issues;
    if (!kind.details(details, &issues)) {
      return CardError("ACTION_CARD_DETAILS",
                       issues.empty() ? IssuesOf("details must be an object") : issues);
    }
  }
  // 原版 index.ts:443-445 —— 一轮一张：本轮已受理（accepted 表）或投影里已有本轮提案。
  if (accepted_turn == current_turn || admitted_turn == current_turn) {
    return CardError("ACTION_CARD_LIMIT", "One card per turn; the earlier card stands.");
  }
  // 原版 index.ts:447 —— 回 {action, title（已 trim）, invitation}。
  if (value != nullptr) {
    JsonObject out;
    out.emplace_back("action", Json(action));
    out.emplace_back("title", Json(title));
    out.emplace_back("invitation", Json(kind.invitation));
    *value = Json(JsonObject(std::move(out)));
  }
  return Status();
}

}  // namespace actioncards
}  // namespace dsh
