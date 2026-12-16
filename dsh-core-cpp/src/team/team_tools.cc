// SPDX-License-Identifier: Apache-2.0
// src/team/team_tools.cc —— 原版 dsh-tool-agent-team 的四个模型工具。
//
// 逐条照抄的位置见 team_tools.h 的头注释。本文件只做两件事：
//   1) 参数解码 / 校验（原版由 defineTool 的 parameters schema 做，报错文案
//      「invalid <field>: expected ...」见 dsh-tools 的 pipeline；本内核没有 schema
//      校验层，所以这里逐字段手校，**文案照原版的措辞习惯**并在报告里标注哪些是
//      逐字、哪些是等价改写）；
//   2) 输出渲染：原版 jsonOutput 的 render 是 JSON.stringify(value)，所以工具正文
//      就是**紧凑 JSON**（不是人话）。模型看到的是同一份 JSON。
#include "dsh/team/team_tools.h"

#include <algorithm>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace dsh::team {
namespace {

/// 原版 tool-agent-team/src/index.ts:155-156 / :164-165 的两条硬校验文案（逐字）。
constexpr const char* kCursorMessage =
    "cursor must be a non-negative safe integer";
constexpr const char* kLimitMessage = "limit must be an integer from 1 through 100";
constexpr const char* kFilterMessage = "owner and unowned filters cannot be combined";

ToolResult ArgsError(const std::string& message) {
  ToolResult out;
  out.ok = false;
  out.text = "Error: " + message;
  JsonObject meta;
  meta.emplace_back("code", Json(std::string("invalid-arguments")));
  out.meta = Json(JsonObject(std::move(meta)));
  return out;
}

/// 取必填字符串（缺失或非字符串 -> 报错）。
bool RequiredStringArg(const Json& args, const char* key, std::string* out,
                       std::string* error) {
  const Json* value = args.find(key);
  if (value == nullptr || !value->is_string()) {
    *error = std::string("invalid ") + key + ": expected a string";
    return false;
  }
  *out = value->as_string();
  return true;
}

/// 取可选字符串数组（给了但类型不对 -> 报错；没给 -> has=false）。
bool OptionalStringArrayArg(const Json& args, const char* key,
                            std::vector<std::string>* out, bool* has,
                            std::string* error) {
  const Json* value = args.find(key);
  *has = false;
  out->clear();
  if (value == nullptr) return true;
  if (!value->is_array()) {
    *error = std::string("invalid ") + key + ": expected an array of strings";
    return false;
  }
  for (const Json& item : value->array()) {
    if (!item.is_string()) {
      *error = std::string("invalid ") + key + ": expected an array of strings";
      return false;
    }
    out->push_back(item.as_string());
  }
  *has = true;
  return true;
}

/// 取可选布尔（给了但类型不对 -> 报错）。
bool OptionalBoolArg(const Json& args, const char* key, bool* out, bool* has,
                     std::string* error) {
  const Json* value = args.find(key);
  *has = false;
  if (value == nullptr) return true;
  if (!value->is_bool()) {
    *error = std::string("invalid ") + key + ": expected a boolean";
    return false;
  }
  *out = value->as_bool();
  *has = true;
  return true;
}

/// 取可选整数（给了但类型不对 -> 报错）。小数也拒绝：原版 schema 是 integer。
bool OptionalIntArg(const Json& args, const char* key, std::int64_t* out, bool* has,
                    std::string* error) {
  const Json* value = args.find(key);
  *has = false;
  if (value == nullptr) return true;
  if (!value->is_number()) {
    *error = std::string("invalid ") + key + ": expected an integer";
    return false;
  }
  const double as_double = value->as_double();
  const std::int64_t as_int = value->as_int64();
  if (as_double != static_cast<double>(as_int)) {
    *error = std::string("invalid ") + key + ": expected an integer";
    return false;
  }
  *out = as_int;
  *has = true;
  return true;
}

/// 组装一条 OpenAI function 声明（与 jobs_tool.cc 的 Declaration 同形）。
///
/// @param required 必填字段名的**完整集合**；写成 object schema 顶层的
///        `"required": ["a", "b"]` —— JSON Schema / OpenAI function parameters
///        只认这个位置。空集合时不写该键（没有必填参数的工具，例如 team_task_list）。
Json Declaration(const char* name, const char* description, JsonObject properties,
                 std::initializer_list<const char*> required = {}) {
  JsonObject parameters;
  parameters.emplace_back("type", Json(std::string("object")));
  parameters.emplace_back("properties", Json(JsonObject(std::move(properties))));
  if (required.size() > 0) {
    JsonArray names;
    for (const char* item : required) names.emplace_back(Json(std::string(item)));
    parameters.emplace_back("required", Json(std::move(names)));
  }
  JsonObject fn;
  fn.emplace_back("name", Json(std::string(name)));
  fn.emplace_back("description", Json(std::string(description)));
  fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  return Json(JsonObject(std::move(entry)));
}

// 字段构造器只产出**属性 schema**（type / enum / items / description）。
//
// 1.9.21 真机 400 `INVALID_REQUEST`：`Invalid schema for function 'team_task_create':
// at '/properties/subject/required': true is not of type "array"`。
// 早先这里把必填性写成**属性级** `"required": true` —— 那不是 JSON Schema：
// `required` 只能出现在 **object schema 的顶层**，值是属性名数组。属性里多一个
// 布尔 `required` 会被严格的 OpenAI 兼容上游整份 schema 拒掉，`tools` 一旦非法
// 整个请求就 400，用户表现为「发一句你好立即失败」。
// 现在必填性由 Declaration 把「名字」收集成顶层 `required: ["..."]`。

/// 参数字段：{type, enum?, items?, description}，键序照原版 schemastery 的顺序。
/// @param required 仅用于**标记**必填（由调用方 Declaration 收集成顶层数组），
///        绝不写进属性本身。
Json Field(const char* type, const char* description, bool required = false) {
  (void)required;  // 仅调用方可见的语义标记；属性 schema 里不放 required
  JsonObject out;
  out.emplace_back("type", Json(std::string(type)));
  out.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(out)));
}

Json EnumField(const char* type, std::initializer_list<const char*> values,
               const char* description, bool required = false) {
  (void)required;
  JsonObject out;
  out.emplace_back("type", Json(std::string(type)));
  JsonArray enum_values;
  for (const char* value : values) enum_values.emplace_back(Json(std::string(value)));
  out.emplace_back("enum", Json(std::move(enum_values)));
  out.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(out)));
}

Json ArrayOfStringsField(const char* description, bool required = false) {
  (void)required;
  JsonObject items;
  items.emplace_back("type", Json(std::string("string")));
  JsonObject out;
  out.emplace_back("type", Json(std::string("array")));
  out.emplace_back("items", Json(JsonObject(std::move(items))));
  out.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(out)));
}

}  // namespace

// ---------------------------------------------------------------- 构造/析构

TeamTools::TeamTools(TeamEventIo io) : io_(std::move(io)) {}

TeamTools::~TeamTools() = default;

// ---------------------------------------------------------------- 读状态

Status TeamTools::LoadState(const std::string& session_id, TeamState* state,
                            Json* snapshot) {
  std::vector<Json> events;
  const Status read = io_.read_all(&events);
  if (!read.ok()) return read;
  FoldTeamEvents(events, session_id, state);
  if (snapshot != nullptr) *snapshot = TeamProjectionOf(*state);
  return Status();
}

// ---------------------------------------------------------------- 写入一条任务

namespace {

/// 追加一条 team/task 事件（journal.ts:62-74 的 appendAndFlush 的同步等价物）。
///
/// 原版 append + flush 之后才返回；flush 失败报 TEAM_TASK_PERSISTENCE_UNCONFIRMED
/// （任务已可见、持久性未知）。本内核的 AppendEvent 是同步写盘 + 折叠 + 广播，
/// 所以这里直接调 append 并在失败时按原版同码同文案报错。
Status AppendTaskEvent(const TeamEventIo& io, const std::string& team_id,
                       const TeamTaskSnapshot& task, TeamFailure* failure) {
  Json event(JsonObject{});
  event["type"] = Json(std::string("team/task"));
  event["time"] = Json(NowMs());
  event["data"] = TeamTaskEventDataJson(team_id, task);
  const Status appended = io.append(event);
  if (!appended.ok()) {
    failure->code = "TEAM_TASK_PERSISTENCE_UNCONFIRMED";
    failure->message = "task \"" + task.id + "\" revision " +
                       std::to_string(task.revision) +
                       " is visible, but persistence was not confirmed; read the task before retrying";
  }
  return appended;
}

ToolResult SuccessResult(const Json& value) {
  // 原版 jsonOutput 的 render：正文就是 JSON.stringify(value)，**没有**额外信封。
  ToolResult out;
  out.ok = true;
  out.text = value.dump();
  JsonObject meta;
  // 机器可读副本：客户端从 meta.value 取结构化视图（原版客户端也是拿 output value）。
  meta.emplace_back("value", value);
  out.meta = Json(JsonObject(std::move(meta)));
  return out;
}

}  // namespace

ToolResult TeamErrorResult(const TeamFailure& failure) {
  ToolResult out;
  out.ok = false;
  out.text = "Error: " + failure.message;
  JsonObject meta;
  meta.emplace_back("code", Json(failure.code));
  out.meta = Json(JsonObject(std::move(meta)));
  return out;
}

// ---------------------------------------------------------------- team_task_create

ToolResult TeamTools::RunCreate(const std::string& session_id, const Json& args) {
  // index.ts:120-129 的四个参数：subject / description required，其余可选。
  std::string subject;
  std::string description;
  std::string error;
  if (!RequiredStringArg(args, "subject", &subject, &error)) return ArgsError(error);
  if (!RequiredStringArg(args, "description", &description, &error)) return ArgsError(error);
  TeamCreateRequest request;
  request.subject = subject;
  request.description = description;
  bool has_blocked = false;
  if (!OptionalStringArrayArg(args, "blocked_by", &request.blocked_by, &has_blocked,
                              &error)) {
    return ArgsError(error);
  }
  bool has_scopes = false;
  if (!OptionalStringArrayArg(args, "write_scopes", &request.write_scopes, &has_scopes,
                              &error)) {
    return ArgsError(error);
  }
  TeamState state;
  if (const Status loaded = LoadState(session_id, &state, nullptr); !loaded.ok()) {
    return ArgsError(loaded.message());
  }
  const TeamOutcome outcome = CreateTask(state, request);
  if (!outcome.ok) return TeamErrorResult(outcome.failure);
  TeamFailure append_failure;
  if (!AppendTaskEvent(io_, session_id, outcome.task, &append_failure).ok()) {
    return TeamErrorResult(append_failure);
  }
  // task-board.ts:80 的 projectTaskView(state, task)：用**提交前**的 state 投影，
  // 但显式传入刚提交的快照（ready / warnings 需要兄弟任务，新任务自己已在 task 里）。
  return SuccessResult(NamedTaskViewJson(state, outcome.task));
}

// ---------------------------------------------------------------- team_task_list

ToolResult TeamTools::RunList(const std::string& session_id, const Json& args) {
  std::int64_t cursor = 0;
  std::int64_t limit = 50;
  bool has_cursor = false;
  bool has_limit = false;
  std::string error;
  if (!OptionalIntArg(args, "cursor", &cursor, &has_cursor, &error)) return ArgsError(error);
  if (!OptionalIntArg(args, "limit", &limit, &has_limit, &error)) return ArgsError(error);
  if (cursor < 0 || cursor > kTeamMaxSafeInteger) return ArgsError(kCursorMessage);
  if (limit < 1 || limit > 100) return ArgsError(kLimitMessage);
  std::string status_filter;
  const Json* status_value = args.find("status");
  if (status_value != nullptr) {
    if (!status_value->is_string()) return ArgsError("invalid status: expected a string");
    status_filter = status_value->as_string();
    if (status_filter != "pending" && status_filter != "in_progress" &&
        status_filter != "completed") {
      return ArgsError("invalid status: expected pending, in_progress or completed");
    }
  }
  std::string owner_filter;
  bool has_owner_filter = false;
  const Json* owner_value = args.find("owner");
  if (owner_value != nullptr) {
    if (!owner_value->is_string()) return ArgsError("invalid owner: expected a string");
    owner_filter = owner_value->as_string();
    has_owner_filter = true;
  }
  bool unowned = false;
  bool has_unowned = false;
  if (!OptionalBoolArg(args, "unowned", &unowned, &has_unowned, &error)) return ArgsError(error);
  bool ready_filter = false;
  bool has_ready = false;
  if (!OptionalBoolArg(args, "ready", &ready_filter, &has_ready, &error)) return ArgsError(error);
  // index.ts:167 的硬校验（逐字）。
  if (has_owner_filter && has_unowned) return ArgsError(kFilterMessage);

  TeamState state;
  if (const Status loaded = LoadState(session_id, &state, nullptr); !loaded.ok()) {
    return ArgsError(loaded.message());
  }
  TeamFailure list_failure;
  const std::vector<TeamTaskSnapshot> tasks = ListTasks(state, &list_failure);
  if (!list_failure.code.empty()) return TeamErrorResult(list_failure);

  // index.ts:171-176：先按 owner/status/unowned/ready 过滤，再按 cursor/limit 切片。
  // owner 过滤在原版是 ctx.subagents.resolveName(caller, args.owner)：把 agent 名称
  // 解析成 Session id。本内核没有名称服务（见 team_board.h D2），所以只接受
  // **Session id 原文**；传 agent 名称会走 TEAM_MEMBER_NOT_FOUND 的等价空结果
  // （这里不报错 —— 原版 resolveName 失败会抛，但那要求 subagent 树存在）。
  // index.ts:171-176 的过滤谓词，四个条件彼此独立地 AND 在一起：
  //   status  精确匹配（未给则不过滤）
  //   owner   task.ownerId === 解析后的 id
  //   unowned (task.ownerId === undefined) === args.unowned
  //   ready   task.ready === args.ready
  // 注意 ready 比的是**视图里的 ready**（projectTaskView 的产出：status === 'pending'
  // && taskReady），不是裸 taskReady —— in_progress / completed 的任务 ready 恒 false，
  // 用裸 taskReady 会让 ready:false 过滤漏掉它们（task-view.ts:53）。
  std::vector<TeamTaskSnapshot> filtered;
  for (const TeamTaskSnapshot& task : tasks) {
    if (!status_filter.empty() &&
        std::string(TeamTaskStatusName(task.status)) != status_filter) {
      continue;
    }
    if (has_owner_filter && (!task.has_owner_id || task.owner_id != owner_filter)) continue;
    if (has_unowned && (task.has_owner_id == unowned)) continue;
    if (has_ready) {
      const bool view_ready =
          task.status == TeamTaskStatus::kPending && TaskReady(state, task);
      if (view_ready != ready_filter) continue;
    }
    filtered.push_back(task);
  }

  const std::size_t start = static_cast<std::size_t>(cursor);
  const std::size_t take = static_cast<std::size_t>(limit);
  JsonObject out;
  JsonArray page;
  for (std::size_t i = start; i < filtered.size() && i < start + take; ++i) {
    page.push_back(NamedTaskViewJson(state, filtered[i]));
  }
  out.emplace_back("tasks", Json(std::move(page)));
  // index.ts:179：`cursor + limit < filtered.length` 时才带 nextCursor。
  if (start + take < filtered.size()) {
    out.emplace_back("nextCursor", Json(static_cast<std::int64_t>(start + take)));
  }
  return SuccessResult(Json(JsonObject(std::move(out))));
}

// ---------------------------------------------------------------- team_task_get

ToolResult TeamTools::RunGet(const std::string& session_id, const Json& args) {
  std::string task_id;
  std::string error;
  if (!RequiredStringArg(args, "task_id", &task_id, &error)) return ArgsError(error);
  TeamState state;
  if (const Status loaded = LoadState(session_id, &state, nullptr); !loaded.ok()) {
    return ArgsError(loaded.message());
  }
  const TeamOutcome outcome = GetTask(state, task_id);
  if (!outcome.ok) return TeamErrorResult(outcome.failure);
  return SuccessResult(NamedTaskViewJson(state, outcome.task));
}

// ---------------------------------------------------------------- team_task_update

ToolResult TeamTools::RunUpdate(const std::string& session_id, const Json& args) {
  TeamUpdateRequest request;
  std::string error;
  if (!RequiredStringArg(args, "task_id", &request.task_id, &error)) return ArgsError(error);
  std::int64_t expected_revision = 0;
  bool has_revision = false;
  if (!OptionalIntArg(args, "expected_revision", &expected_revision, &has_revision, &error)) {
    return ArgsError(error);
  }
  if (!has_revision) return ArgsError("invalid expected_revision: expected an integer");
  request.expected_revision = expected_revision;
  if (!RequiredStringArg(args, "action", &request.action, &error)) return ArgsError(error);
  // index.ts:206-211 的 action 闭集；未知值报参数非法（原版由 schema enum 拦下）。
  static const char* kActions[] = {"claim", "release", "edit", "set_dependencies",
                                   "complete", "reopen", "reassign", "delete"};
  bool known_action = false;
  for (const char* action : kActions) {
    if (request.action == action) { known_action = true; break; }
  }
  if (!known_action) {
    return ArgsError("invalid action: expected claim, release, edit, set_dependencies, "
                     "complete, reopen, reassign or delete");
  }
  const Json* subject = args.find("subject");
  if (subject != nullptr) {
    if (!subject->is_string()) return ArgsError("invalid subject: expected a string");
    request.has_subject = true;
    request.subject = subject->as_string();
  }
  const Json* description = args.find("description");
  if (description != nullptr) {
    if (!description->is_string()) return ArgsError("invalid description: expected a string");
    request.has_description = true;
    request.description = description->as_string();
  }
  if (!OptionalStringArrayArg(args, "blocked_by", &request.blocked_by,
                              &request.has_blocked_by, &error)) {
    return ArgsError(error);
  }
  if (!OptionalStringArrayArg(args, "write_scopes", &request.write_scopes,
                              &request.has_write_scopes, &error)) {
    return ArgsError(error);
  }
  const Json* owner = args.find("owner");
  if (owner != nullptr) {
    if (!owner->is_string()) return ArgsError("invalid owner: expected a string");
    request.has_owner = true;
    // 原版 index.ts:230 是 ctx.subagents.resolveName(caller, args.owner)：名称 -> id。
    // 本内核没有名称服务（team_board.h D2），只接受 Session id 原文。
    request.owner = owner->as_string();
  }

  TeamState state;
  if (const Status loaded = LoadState(session_id, &state, nullptr); !loaded.ok()) {
    return ArgsError(loaded.message());
  }
  // 本内核没有 subagent 树：caller === root 恒成立（见 team_tools.h 的类注释）。
  const TeamOutcome outcome = UpdateTask(state, request, true, session_id);
  if (!outcome.ok) return TeamErrorResult(outcome.failure);
  TeamFailure append_failure;
  if (!AppendTaskEvent(io_, session_id, outcome.task, &append_failure).ok()) {
    return TeamErrorResult(append_failure);
  }
  return SuccessResult(NamedTaskViewJson(state, outcome.task));
}

// ---------------------------------------------------------------- 分派

ToolResult TeamTools::Run(const std::string& name, const std::string& session_id,
                          const Json& args) {
  if (name == "team_task_create") return RunCreate(session_id, args);
  if (name == "team_task_list") return RunList(session_id, args);
  if (name == "team_task_get") return RunGet(session_id, args);
  if (name == "team_task_update") return RunUpdate(session_id, args);
  return ArgsError("unknown team tool: " + name);
}

// ---------------------------------------------------------------- 声明面
//
// 四份工具声明与两份 output.schema 的构造在 team_tool_schema.cc（单独的 TU，
// 不依赖 team_board，因而在 MSVC 上也能编译并被测试断言）。

bool IsTeamTool(const std::string& name) {
  return name == "team_task_create" || name == "team_task_list" ||
         name == "team_task_get" || name == "team_task_update";
}

void AppendTeamToolDeclarations(std::vector<Json>* tools) {
  if (tools == nullptr) return;
  // 顺序照原版注册顺序（tool-agent-team/src/index.ts:118、:144、:185、:201）。
  tools->push_back(TeamTools::CreateDeclaration());
  tools->push_back(TeamTools::ListDeclaration());
  tools->push_back(TeamTools::GetDeclaration());
  tools->push_back(TeamTools::UpdateDeclaration());
}

ErrorCode TeamToolErrorCode(const ToolResult& result) {
  const std::string code = result.meta.is_object() ? result.meta.get_string("code") : std::string();
  if (code == "invalid-arguments") return ErrorCode::kArgumentsInvalid;
  return TeamFailureToErrorCode(code);
}

}  // namespace dsh::team