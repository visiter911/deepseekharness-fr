// SPDX-License-Identifier: Apache-2.0
// src/team/probe/team_probe.cc —— 任务板端到端探针（不装配 Engine）。
//
// 为什么可以脱离 Engine：本模块的全部逻辑（折叠 / 视图 / 四条命令 / 渲染）都是
// 纯函数，唯一的宿主依赖是 TeamEventIo 端口（team_board.h 已声明）。探针给一个
// 内存版端口（事件存 std::vector<Json>），于是「写事件 -> 折日志 -> 出视图」
// 这条链路与真实内核**同构**（真实内核只是把同样的 Json 交给 AppendEvent 落盘）。
//
// 覆盖（对应作业说明的验收判据）：
//   [1] create 一条任务：id=task-1 / revision=1 / status=pending / ready=true
//   [2] list 能读回同一份；get 能读回；投影 agentTeam 里也在
//   [3] update claim -> in_progress + owner=会话 id，ready=false
//   [4] 依赖：task-2 blocked_by [task-1]，阻塞时 ready=false；完成后 ready=true
//   [5] CAS：用过期 revision 改 -> TEAM_TASK_STALE_REVISION
//   [6] 写域重叠告警：两条 in_progress 且写域重叠 -> writeScopeWarnings
//   [7] 删除 + 墓碑：delete 后 list 不可见、get 可见 deleted
//   [8] 投影 TeamProjection 形状：{enabled,tasks[...]}, deleted 不出现
//   [9] team/mode 折叠：写 enabled:false 后投影 enabled=false，任务命令被拒
//  [10] 工具层参数校验与 "Error: ..." 文案
//  [11] 四个工具声明（名字/description/parameters）
#include <cstdio>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/team/team_board.h"
#include "dsh/team/team_tools.h"

namespace {

int g_failures = 0;

void Check(bool condition, const char* what) {
  if (condition) {
    std::printf("  PASS  %s\n", what);
  } else {
    std::printf("  FAIL  %s\n", what);
    ++g_failures;
  }
}

/// 内存版事件端口。
struct MemoryEventIo {
  std::vector<dsh::Json> events;

  dsh::team::TeamEventIo Port() {
    dsh::team::TeamEventIo io;
    io.read_all = [this](std::vector<dsh::Json>* out) -> dsh::Status {
      *out = events;
      return dsh::Status();
    };
    io.append = [this](const dsh::Json& event) -> dsh::Status {
      dsh::Json stored = event;
      stored["seq"] = dsh::Json(static_cast<std::int64_t>(events.size()));
      events.push_back(std::move(stored));
      return dsh::Status();
    };
    return io;
  }
};

std::string Text(const dsh::Json& value, const char* key) {
  const dsh::Json* found = value.find(key);
  return (found != nullptr && found->is_string()) ? found->as_string() : std::string("<none>");
}

std::int64_t Int(const dsh::Json& value, const char* key) { return value.get_int64(key, -1); }

bool Bool(const dsh::Json& value, const char* key, bool fallback) {
  return value.get_bool(key, fallback);
}

/// 在一份投影里按 id 找任务视图；找不到返回 nullptr。
const dsh::Json* TaskInProjection(const dsh::Json& projection, const std::string& id) {
  const dsh::Json* tasks = projection.find("tasks");
  if (tasks == nullptr || !tasks->is_array()) return nullptr;
  for (const dsh::Json& task : tasks->array()) {
    if (task.get_string("id") == id) return &task;
  }
  return nullptr;
}

dsh::Json ArgObj(std::initializer_list<dsh::JsonObject::value_type> items) {
  return dsh::Json(dsh::JsonObject(items));
}

}  // namespace

int main() {
  MemoryEventIo io;
  const std::string team_id = "session-probe";

  // ---- [0] 空日志 ----
  dsh::team::TeamState state;
  dsh::team::FoldTeamEvents(io.events, team_id, &state);
  std::printf("[0] 空日志投影: %s\n", dsh::team::TeamProjectionOf(state).dump().c_str());
  Check(io.events.empty(), "[0] 空日志没有事件");

  dsh::team::TeamTools tool(io.Port());

  // ---- [1] team_task_create ----
  dsh::Json create_args = ArgObj({
      {"subject", dsh::Json(std::string("实现内核缺口 B4"))},
      {"description", dsh::Json(std::string("按原版照抄四个工具与投影。"))},
      {"write_scopes",
       dsh::Json(dsh::JsonArray{dsh::Json(std::string("dsh-core-cpp/src/team"))})},
  });
  const dsh::tools::ToolResult created = tool.RunCreate(team_id, create_args);
  std::printf("[1] team_task_create -> ok=%d text=%s\n", created.ok ? 1 : 0,
              created.text.c_str());
  Check(created.ok, "[1] create 成功");
  dsh::Json created_view = dsh::Json(dsh::JsonObject{});
  dsh::Json::Parse(created.text, &created_view);
  Check(Text(created_view, "id") == std::string("task-1"), "[1] id = task-1");
  Check(Int(created_view, "revision") == 1, "[1] revision = 1");
  Check(Text(created_view, "status") == std::string("pending"), "[1] status = pending");
  Check(Bool(created_view, "ready", false), "[1] ready = true（无依赖）");
  Check(created_view.find("owner") == nullptr, "[1] 未指派任务没有 owner 键");

  // ---- [2] list / get / 投影 ----
  const dsh::tools::ToolResult listed = tool.RunList(team_id, dsh::Json(dsh::JsonObject{}));
  std::printf("[2] team_task_list -> %s\n", listed.text.c_str());
  dsh::Json list_value = dsh::Json(dsh::JsonObject{});
  dsh::Json::Parse(listed.text, &list_value);
  const dsh::Json* listed_tasks = list_value.find("tasks");
  Check(listed_tasks != nullptr && listed_tasks->is_array() &&
            listed_tasks->array().size() == 1,
        "[2] list 有 1 条任务");
  Check(list_value.find("nextCursor") == nullptr, "[2] 未分页时没有 nextCursor 键");

  const dsh::tools::ToolResult got =
      tool.RunGet(team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))}}));
  std::printf("[2] team_task_get  -> %s\n", got.text.c_str());
  Check(got.ok, "[2] get 成功");

  dsh::team::FoldTeamEvents(io.events, team_id, &state);
  const dsh::Json projection = dsh::team::TeamProjectionOf(state);
  std::printf("[2] agentTeam 投影 -> %s\n", projection.dump().c_str());
  Check(Bool(projection, "enabled", false), "[2] 投影 enabled = true");
  Check(TaskInProjection(projection, "task-1") != nullptr, "[2] 投影里有 task-1");
  Check(projection.find("failure") == nullptr, "[2] 无失败时没有 failure 键");

  // ---- [3] claim ----
  const dsh::tools::ToolResult claimed = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))},
                        {"expected_revision", dsh::Json(std::int64_t{1})},
                        {"action", dsh::Json(std::string("claim"))}}));
  std::printf("[3] team_task_update(claim) -> %s\n", claimed.text.c_str());
  Check(claimed.ok, "[3] claim 成功");
  dsh::Json claimed_view = dsh::Json(dsh::JsonObject{});
  dsh::Json::Parse(claimed.text, &claimed_view);
  Check(Int(claimed_view, "revision") == 2, "[3] revision = 2（CAS +1）");
  Check(Text(claimed_view, "status") == std::string("in_progress"),
        "[3] status = in_progress");
  Check(Text(claimed_view, "owner") == team_id, "[3] owner = 调用方会话 id");
  Check(!Bool(claimed_view, "ready", true), "[3] in_progress 任务 ready = false");

  // ---- [4] 依赖与 ready ----
  dsh::Json create2_args = ArgObj({
      {"subject", dsh::Json(std::string("依赖 task-1 的工作"))},
      {"description", dsh::Json(std::string("必须在 task-1 完成后才能开始。"))},
      {"blocked_by", dsh::Json(dsh::JsonArray{dsh::Json(std::string("task-1"))})},
  });
  const dsh::tools::ToolResult created2 = tool.RunCreate(team_id, create2_args);
  std::printf("[4] create(task-2 blocked_by task-1) -> %s\n", created2.text.c_str());
  Check(created2.ok, "[4] create task-2 成功");
  dsh::Json created2_view = dsh::Json(dsh::JsonObject{});
  dsh::Json::Parse(created2.text, &created2_view);
  Check(Text(created2_view, "id") == std::string("task-2"), "[4] id = task-2");
  Check(!Bool(created2_view, "ready", true), "[4] task-1 未完成时 task-2 ready = false");

  const dsh::tools::ToolResult completed = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))},
                        {"expected_revision", dsh::Json(std::int64_t{2})},
                        {"action", dsh::Json(std::string("complete"))}}));
  std::printf("[4] complete(task-1) -> %s\n", completed.text.c_str());
  Check(completed.ok, "[4] complete 成功");
  dsh::team::FoldTeamEvents(io.events, team_id, &state);
  // 注意：投影必须先落成局部变量再取指针 —— TeamProjectionOf 返回临时 Json，
  // 直接对临时对象取成员指针会立刻悬空（探针早期版本就在这里拿到空视图）。
  const dsh::Json projection4 = dsh::team::TeamProjectionOf(state);
  const dsh::Json* task2_view = TaskInProjection(projection4, "task-2");
  Check(task2_view != nullptr && Bool(*task2_view, "ready", false),
        "[4] task-1 完成后 task-2 ready = true");
  if (task2_view != nullptr) {
    std::printf("[4] task-2 视图 -> %s\n", task2_view->dump().c_str());
  }

  // ---- [5] CAS 过期 revision ----
  const dsh::tools::ToolResult stale = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))},
                        {"expected_revision", dsh::Json(std::int64_t{1})},
                        {"action", dsh::Json(std::string("reopen"))}}));
  std::printf("[5] stale update -> ok=%d text=%s\n", stale.ok ? 1 : 0, stale.text.c_str());
  Check(!stale.ok, "[5] 过期 revision 被拒");
  Check(stale.text.find("stale team task") != std::string::npos,
        "[5] 文案含 stale team task");
  Check(stale.meta.get_string("code") == std::string("TEAM_TASK_STALE_REVISION"),
        "[5] meta.code = TEAM_TASK_STALE_REVISION");

  // ---- [6] 写域重叠告警 ----
  // 顺序很关键：task-2 依赖 task-1，只有 task-1 处于 completed 时才能 claim。
  // 所以先 claim task-2，再把 task-1 reopen+claim 回 in_progress —— 两条 in_progress
  // 同时存在才是「写域重叠」的触发条件（task-view.ts:37-42 只看 in_progress 兄弟）。
  const dsh::tools::ToolResult claimed2 = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-2"))},
                        {"expected_revision", dsh::Json(std::int64_t{1})},
                        {"action", dsh::Json(std::string("claim"))}}));
  std::printf("[6] claim task-2 -> %s\n", claimed2.text.c_str());
  Check(claimed2.ok, "[6] task-2 claim 成功");
  const dsh::tools::ToolResult edited2 = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-2"))},
                        {"expected_revision", dsh::Json(std::int64_t{2})},
                        {"action", dsh::Json(std::string("edit"))},
                        {"write_scopes", dsh::Json(dsh::JsonArray{dsh::Json(std::string(
                            "dsh-core-cpp/src/team"))})}}));
  const dsh::tools::ToolResult reopened = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))},
                        {"expected_revision", dsh::Json(std::int64_t{3})},
                        {"action", dsh::Json(std::string("reopen"))}}));
  Check(reopened.ok, "[6] reopen task-1 成功（回到 pending）");
  const dsh::tools::ToolResult reclaimed = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))},
                        {"expected_revision", dsh::Json(std::int64_t{4})},
                        {"action", dsh::Json(std::string("claim"))}}));
  Check(reclaimed.ok, "[6] 再次 claim task-1 成功");
  Check(edited2.ok, "[6] task-2 edit 写域成功");
  dsh::team::FoldTeamEvents(io.events, team_id, &state);
  const dsh::Json projection6 = dsh::team::TeamProjectionOf(state);
  const dsh::Json* task1_view = TaskInProjection(projection6, "task-1");
  Check(task1_view != nullptr, "[6] 投影里有 task-1");
  if (task1_view != nullptr) {
    const dsh::Json* warnings = task1_view->find("writeScopeWarnings");
    Check(warnings != nullptr && warnings->is_array() && !warnings->array().empty() &&
              warnings->array()[0].as_string() ==
                  std::string("write scopes overlap with task-2"),
          "[6] writeScopeWarnings = overlap with task-2");
    std::printf("[6] task-1 视图 -> %s\n", task1_view->dump().c_str());
  }

  // ---- [7] delete + 墓碑 ----
  const dsh::tools::ToolResult deleted = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-2"))},
                        {"expected_revision", dsh::Json(std::int64_t{3})},
                        {"action", dsh::Json(std::string("delete"))}}));
  std::printf("[7] delete task-2 -> ok=%d text=%s\n", deleted.ok ? 1 : 0,
              deleted.text.c_str());
  Check(deleted.ok, "[7] delete 成功");
  const dsh::tools::ToolResult deleted_get = tool.RunGet(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-2"))}}));
  Check(deleted_get.ok, "[7] get 仍能取到墓碑（原版 get 含 deleted）");
  dsh::Json deleted_view = dsh::Json(dsh::JsonObject{});
  dsh::Json::Parse(deleted_get.text, &deleted_view);
  Check(Text(deleted_view, "status") == std::string("deleted"), "[7] status = deleted");
  const dsh::tools::ToolResult list_after_delete =
      tool.RunList(team_id, dsh::Json(dsh::JsonObject{}));
  std::printf("[7] delete 后 list -> %s\n", list_after_delete.text.c_str());
  Check(list_after_delete.text.find("task-2") == std::string::npos,
        "[7] list 不出现已删任务");

  // ---- [8] 投影形状：deleted 不出现 ----
  dsh::team::FoldTeamEvents(io.events, team_id, &state);
  const dsh::Json projection8 = dsh::team::TeamProjectionOf(state);
  std::printf("[8] 最终 agentTeam 投影 -> %s\n", projection8.dump().c_str());
  Check(TaskInProjection(projection8, "task-2") == nullptr, "[8] 投影里没有已删任务");
  Check(TaskInProjection(projection8, "task-1") != nullptr, "[8] 投影里仍有 task-1");
  Check(state.failure.empty(), "[8] 折叠无 failure");

  // ---- [9] team/mode ----
  {
    dsh::Json mode_event = ArgObj({
        {"type", dsh::Json(std::string("team/mode"))},
        {"seq", dsh::Json(static_cast<std::int64_t>(io.events.size()))},
        {"data", dsh::team::TeamModeEventDataJson(false)},
    });
    io.events.push_back(std::move(mode_event));
  }
  dsh::team::FoldTeamEvents(io.events, team_id, &state);
  Check(!Bool(dsh::team::TeamProjectionOf(state), "enabled", true),
        "[9] team/mode{enabled:false} 后投影 enabled = false");
  const dsh::tools::ToolResult disabled =
      tool.RunList(team_id, dsh::Json(dsh::JsonObject{}));
  std::printf("[9] 停用后 list -> ok=%d text=%s\n", disabled.ok ? 1 : 0,
              disabled.text.c_str());
  Check(!disabled.ok, "[9] 停用后任务命令被拒");
  Check(disabled.meta.get_string("code") == std::string("TEAM_DISABLED"),
        "[9] meta.code = TEAM_DISABLED");

  // ---- [10] 参数校验 ----
  const dsh::tools::ToolResult no_subject = tool.RunCreate(
      team_id, ArgObj({{"description", dsh::Json(std::string("缺 subject"))}}));
  std::printf("[10] create 缺 subject -> %s\n", no_subject.text.c_str());
  Check(!no_subject.ok && no_subject.text.find("invalid subject") != std::string::npos,
        "[10] 缺必填参数报 invalid subject");
  const dsh::tools::ToolResult bad_action = tool.RunUpdate(
      team_id, ArgObj({{"task_id", dsh::Json(std::string("task-1"))},
                        {"expected_revision", dsh::Json(std::int64_t{5})},
                        {"action", dsh::Json(std::string("explode"))}}));
  Check(!bad_action.ok && bad_action.text.find("invalid action") != std::string::npos,
        "[10] 未知 action 报 invalid action");

  // ---- [11] 声明形状 ----
  std::vector<dsh::Json> declarations;
  dsh::team::AppendTeamToolDeclarations(&declarations);
  Check(declarations.size() == 4, "[11] 四个工具声明");
  for (const dsh::Json& declaration : declarations) {
    const dsh::Json* fn = declaration.find("function");
    if (fn == nullptr) continue;
    std::printf("[11] %s: %s\n", fn->get_string("name").c_str(),
                fn->get_string("description").c_str());
    Check(dsh::team::IsTeamTool(fn->get_string("name")), "[11] IsTeamTool 认得该名字");
  }

  std::printf("\n== %s（失败 %d 项）==\n", g_failures == 0 ? "全部通过" : "有失败",
              g_failures);
  return g_failures == 0 ? 0 : 1;
}
