// SPDX-License-Identifier: Apache-2.0
// src/team/team_tool_schema.cc —— team 工具的**声明面**（OpenAI function 形状 +
// output.schema），从 team_tools.cc 拆出来单独一个 TU 的理由：
//
// team_tools.cc 的执行路径依赖 team_board（NowMs / FoldTeamEvents ...），而
// team_board.cc 用了 clock_gettime/CLOCK_REALTIME，在 MSVC 上编不过（既有平台限制）。
// 拆出来之后，「schema 结构对不对」这件事就有了可编译、可链接、可断言的入口 ——
// 1.9.21 的 400 INVALID_REQUEST 正是这类结构错误（属性级 required），没有任何
// 测试覆盖到才漏出去。
#include <initializer_list>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/team/team_tools.h"

namespace dsh {
namespace team {
namespace {

// 本 TU 自带的一套字段构造器（team_tools.cc 里那份服务于执行路径，这里服务于声明面）。
// **关键**：必填性由 Declaration 收集成 object 顶层 `required: [...]`，
// 属性 schema 里绝不出现 `required` —— 1.9.21 的真机 400 就是属性级布尔 required。

Json Field(const char* type, const char* description) {
  JsonObject out;
  out.emplace_back("type", Json(std::string(type)));
  out.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(out)));
}

Json EnumField(const char* type, std::initializer_list<const char*> values,
               const char* description) {
  JsonObject out;
  out.emplace_back("type", Json(std::string(type)));
  JsonArray enum_values;
  for (const char* value : values) enum_values.emplace_back(Json(std::string(value)));
  out.emplace_back("enum", Json(std::move(enum_values)));
  out.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(out)));
}

Json ArrayOfStringsField(const char* description) {
  JsonObject items;
  items.emplace_back("type", Json(std::string("string")));
  JsonObject out;
  out.emplace_back("type", Json(std::string("array")));
  out.emplace_back("items", Json(JsonObject(std::move(items))));
  out.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(out)));
}

/// 组装一条 OpenAI function 声明。
/// @param required 必填字段名**完整集合**，写成 object 顶层 `required: [...]`；
///        空集合不写该键（没有必填参数的工具，例如 team_task_list）。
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

}  // namespace（辅助构造器到此为止：类成员定义不能在匿名命名空间里）

// ---------------------------------------------------------------- schema / 声明

Json TeamTools::TaskViewSchema() {
  // index.ts:36-51：字段与顺序照原版；`required` 按 JSON Schema 规范放在
  // **object 顶层**（1.9.21 的 400 就是属性级布尔 required 引起的）。
  // 原版只有 owner 可选，其余九个必填。
  JsonObject properties;
  properties.emplace_back("id", Field("string", ""));
  properties.emplace_back("revision", Field("integer", ""));
  properties.emplace_back("subject", Field("string", ""));
  properties.emplace_back("description", Field("string", ""));
  properties.emplace_back("status",
                          EnumField("string",
                                    {"pending", "in_progress", "completed", "deleted"},
                                    ""));
  // 模型面把负责人压成单字段 owner（字符串）；可选项（不在顶层 required 里）。
  properties.emplace_back("owner", Field("string", ""));
  properties.emplace_back("blockedBy", ArrayOfStringsField(""));
  properties.emplace_back("writeScopes", ArrayOfStringsField(""));
  properties.emplace_back("ready", Field("boolean", ""));
  properties.emplace_back("writeScopeWarnings", ArrayOfStringsField(""));
  JsonObject out;
  out.emplace_back("type", Json(std::string("object")));
  out.emplace_back("additionalProperties", Json(false));
  out.emplace_back("properties", Json(JsonObject(std::move(properties))));
  // owner 可选（模型面压成单字符串），其余全部必填。
  JsonArray required;
  for (const char* name : {"id", "revision", "subject", "description", "status",
                           "blockedBy", "writeScopes", "ready", "writeScopeWarnings"}) {
    required.emplace_back(Json(std::string(name)));
  }
  out.emplace_back("required", Json(std::move(required)));
  return Json(JsonObject(std::move(out)));
}

Json TeamTools::TaskListValueSchema() {
  // index.ts:53-60 逐字：{tasks: TeamTaskView[], nextCursor?: integer}。
  JsonObject tasks_field;
  tasks_field.emplace_back("type", Json(std::string("array")));
  // 数组项是 TaskViewSchema（它自己带合法顶层 required）。
  tasks_field.emplace_back("items", TaskViewSchema());
  JsonObject properties;
  properties.emplace_back("tasks", Json(JsonObject(std::move(tasks_field))));
  properties.emplace_back("nextCursor", Field("integer", ""));
  JsonObject out;
  out.emplace_back("type", Json(std::string("object")));
  out.emplace_back("additionalProperties", Json(false));
  out.emplace_back("properties", Json(JsonObject(std::move(properties))));
  // tasks 必填、nextCursor 可选。
  JsonArray required;
  required.emplace_back(Json(std::string("tasks")));
  out.emplace_back("required", Json(std::move(required)));
  return Json(JsonObject(std::move(out)));
}

Json TeamTools::CreateDeclaration() {
  // index.ts:118-129：name/description/parameters 逐字。
  JsonObject properties;
  properties.emplace_back("subject", Field("string", "Concise task title."));
  properties.emplace_back("description",
                          Field("string",
                                        "Complete task details and acceptance criteria."));
  properties.emplace_back("blocked_by",
                          ArrayOfStringsField("Task ids that must complete first."));
  properties.emplace_back("write_scopes",
                          ArrayOfStringsField("Advisory workspace-relative file or directory "
                                              "prefixes this task expects to modify."));
  return Declaration("team_task_create",
                     "Create one unowned pending task on the shared Team task board.",
                     std::move(properties), {"subject", "description"});
}

Json TeamTools::ListDeclaration() {
  // index.ts:144-157：六个可选过滤/分页参数，说明逐字。
  JsonObject properties;
  properties.emplace_back("status",
                          EnumField("string", {"pending", "in_progress", "completed"},
                                    "Optional exact status filter."));
  properties.emplace_back("owner",
                          Field("string",
                                "Optional owner agent name filter; cannot be combined with "
                                "unowned."));
  properties.emplace_back("unowned",
                          Field("boolean",
                                "Filter tasks by whether they have no owner; cannot be "
                                "combined with owner."));
  properties.emplace_back("ready", Field("boolean", "Optional readiness filter."));
  properties.emplace_back("cursor", Field("integer", "Zero-based result offset. Defaults to 0."));
  properties.emplace_back("limit",
                          Field("integer", "Number of rows, 1 through 100. Defaults to 50."));
  // 六个参数全部可选：没有顶层 required 键。
  return Declaration(
      "team_task_list",
      "List shared tasks, including readiness, owner, revision, blockers, and "
      "write-scope warnings.",
      std::move(properties));
}


Json TeamTools::GetDeclaration() {
  // index.ts:185-189.
  JsonObject properties;
  properties.emplace_back("task_id", Field("string", "Shared task id."));
  return Declaration(
      "team_task_get",
      "Read the complete latest value of one shared task before changing or executing it.",
      std::move(properties), {"task_id"});
}

Json TeamTools::UpdateDeclaration() {
  // index.ts:201-217：九个参数，说明逐字。
  JsonObject properties;
  properties.emplace_back("task_id", Field("string", "Shared task id."));
  properties.emplace_back("expected_revision",
                          Field("integer",
                                        "Current task revision used as the CAS precondition."));
  properties.emplace_back(
      "action",
      EnumField("string",
                {"claim", "release", "edit", "set_dependencies", "complete", "reopen",
                 "reassign", "delete"},
                "Task transition to apply."));
  properties.emplace_back("subject", Field("string", "Replacement title for edit."));
  properties.emplace_back("description", Field("string", "Replacement details for edit."));
  properties.emplace_back("blocked_by",
                          ArrayOfStringsField("Complete blocker list for set_dependencies."));
  properties.emplace_back("write_scopes",
                          ArrayOfStringsField("Replacement advisory write scopes for edit."));
  properties.emplace_back("owner",
                          Field("string",
                                "Agent name of the root or any continuable descendant for "
                                "root-only reassign; omit to unassign."));
  return Declaration(
      "team_task_update",
      "Compare-and-set a shared task action using the latest revision from "
      "team_task_get or team_task_list.",
      std::move(properties), {"task_id", "expected_revision", "action"});
}

}  // namespace team
}  // namespace dsh
