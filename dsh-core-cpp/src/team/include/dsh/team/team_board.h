// SPDX-License-Identifier: Apache-2.0
// src/team/include/dsh/team/team_board.h —— Agent Teams 共享任务板（纯逻辑层）。
//
// 原版位置：node_modules/@deepseek-ai/dsh-agent-team/src/
//   * 身份与持久类型 ....... types.ts:19-102（TeamTaskId / TeamTaskStatus /
//                            TeamTaskSnapshot / TeamTaskView / TeamProjection）
//   * 任务视图推导 ......... task-view.ts:12-24（scopesOverlap / taskReady）、
//                            :35-56（projectTaskView）
//   * 依赖图校验 ........... task-graph.ts:26-69（assertTaskGraphCandidate）
//   * 输入归一 ............. validation.ts:12-34（requiredText / writeScope）
//   * 任务命令 ............. task-board.ts:41-282（TeamTaskBoard 的
//                            create/get/list/update 与三条私有校验）
//   * 投影折叠 ............. projection.ts:107-153（applyProjectionEvent /
//                            applyTask）、:178-186（buildTeamProjection）
//   * 部署配置默认值 ....... types.ts:136-141（Config.maxTasks / defaultEnabled）。
//                            本部署的等价取值见 cordis.patch.yml（maxTasks: 256）。
//
// 为什么独立成一层：工具层（team_tools.cc）与投影（events.cc 的 summary）都要用
// 同一套推导。若两处各写一份，ready / writeScopeWarnings / 数值 id 递增必然漂移
// —— 原版把这三件事集中在 task-view.ts + projection.ts 两个纯函数文件里，就是
// 为了「一个规则只有一份实现」。
//
// 与原版的**有意偏差**（读/写两侧都写在报告里，且只此一处）：
//   D1 部署默认开启（kTeamDefaultEnabled）：原版 Config.defaultEnabled 默认 false
//      （index.ts:51 的 `defaultEnabled: z.boolean().default(false)`），且
//      Service.init 里 `if (this.defaultEnabled)`（:79）才是任务板唯一初始化点；
//      模型工具/任务命令还要求先把 team/mode 事件写成 enabled:true
//      （index.ts:94-97 的 isEnabled、task-board.ts:41-45 的 state()）。
//
//      **本内核缺 agentTeams/setEnabled remote，照抄 false 会导致功能永不可用**：
//      原版开启 Team 的唯一入口是 dsh-client-ui-agent-team 的 TeamModeToggle 走
//      remote 调 ctx.agentTeams.setEnabled（见其 mount.ts:42-45），本内核没有这个
//      端点，也没有 /team 开关的接入路径 —— 不存在任何能把缺省翻过来的开关。
//      照抄 false 不是「严格对齐」，而是「等于没实现」：任务板永远停在 disabled，
//      UI 侧 agent_team_view.dart 仍然没有数据源。
//
//      所以这里把「没有保存选择时的缺省」取 true（原版同一个配置项的另一取值），
//      并把 team/mode 事件的折叠做成**严格照原版**：一旦日志里出现过
//      team/mode{enabled:false}，就以日志为准关闭。
//      **将来补上 agentTeams/setEnabled remote 后，把本常量改回 false 即严格对齐原版**，
//      其余代码无需改动（EffectiveTeamEnabled 是唯一读取点）。
//   D2 无 subagent 名称服务：原版 claim 时用 ctx.subagents.namesOf(caller).self
//      取 agent 路径名，name === caller.id 时省略 ownerName
//      （task-board.ts:149-151）。本内核没有 subagent 树/名称服务，所以恒等价于
//      「未命名 agent」这一支：只写 ownerId，不写 ownerName。工具输出里的 owner
//      因此显示 Session id（原版显示 agent 名称）。
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
// ToolResult：工具层统一返回信封（fs_tools.h:24-28）。team_board.h 只在
// TeamToolErrorCode 的签名里用到它，为免循环依赖（team_tools.h 又 include 本文件），
// 这里声明成前向 using 而非 include 整份 fs_tools.h —— 但那需要完整类型，
// 所以照 team_tools.h 的同一条 include 路径引入（tools 目标已在本模块依赖里）。
#include "dsh/tools/fs_tools.h"

namespace dsh::team {

// ---------------------------------------------------------------- 部署配置
//
// maxTasks：原版 Config.maxTasks 默认 256（types.ts:140），本部署的
// cordis.patch.yml 也写 maxTasks: 256。任务数耗尽时报 TEAM_TASK_LIMIT，不复用 id。
inline constexpr std::size_t kTeamMaxTasks = 256;

// 见头注释 D1：原版 Config.defaultEnabled 默认 false；本部署取 true —— 因为本内核
// 缺 agentTeams/setEnabled remote，照抄 false 会让任务板永不可用（无任何开关能翻过来）。
// 补上该 remote 后把本常量改回 false 即严格对齐原版。
inline constexpr bool kTeamDefaultEnabled = true;
// ---------------------------------------------------------------- 持久类型
//
// projection.ts:29-41 的 teamTaskSnapshotSchema 逐字段等价物。
// 原版 zod schema 里的 optional 字段用 has_* 布尔表达「键在不在」，
// 不能退化成空串 —— 空串是合法值，与「未设置」在 wire 上是两种语义。

/// 任务状态（types.ts:61）。值与 wire 字面量同名。
enum class TeamTaskStatus {
  kPending,
  kInProgress,
  kCompleted,
  kDeleted,
};

/// 状态名 <-> 枚举（双向；未知字面量返回 false）。
bool ParseTeamTaskStatus(std::string_view text, TeamTaskStatus* out) noexcept;
/// @see ParseTeamTaskStatus
/// 返回静态字面量（调用方只在 dump 时用，不需要所有权）。
const char* TeamTaskStatusName(TeamTaskStatus status) noexcept;

/// 一条任务的持久快照（= projection.ts:29-41 的 teamTaskSnapshotSchema）。
struct TeamTaskSnapshot {
  std::string id;
  /// 从 1 起的单调修订号（原版 CAS 判据，task-board.ts:41-45）。
  std::int64_t revision = 0;
  std::string subject;
  std::string description;
  TeamTaskStatus status = TeamTaskStatus::kPending;
  /// ownerId / ownerName 是两个独立可选键（zod 的 .optional() 语义）。
  bool has_owner_id = false;
  std::string owner_id;
  bool has_owner_name = false;
  std::string owner_name;
  /// blockedBy / writeScopes 在 schema 里是 required 数组（缺省即空数组）。
  std::vector<std::string> blocked_by;
  std::vector<std::string> write_scopes;
};

/// 一个 Team 的折叠状态（投影 apply 的累积结果）。
struct TeamState {
  /// 是否出现过 team/mode 事件；false 时按 kTeamDefaultEnabled 取缺省。
  bool has_enabled = false;
  bool enabled = false;
  /// 已折叠的任务（按 id 索引，顺序即创建顺序）。
  std::vector<TeamTaskSnapshot> tasks;
  /// 下一个可用的任务号（原版数值 id 单调递增，删除后不复用）。
  std::int64_t next_task_number = 1;
  /// 首个严格校验失败原因；空串表示折叠一直合法。
  /// 原版 projection.ts 把 apply 里的 throw 记进 state.failure，
  /// 并保留最后一次合法值（不是清空整个投影）——这里同口径。
  std::string failure;
};

// ---------------------------------------------------------------- 视图
//
// task-view.ts:35-56 的 projectTaskView 输出（TeamTaskView）。
struct TeamTaskView {
  std::string id;
  std::int64_t revision = 0;
  std::string subject;
  std::string description;
  std::string status;
  bool has_owner_id = false;
  std::string owner_id;
  bool has_owner_name = false;
  std::string owner_name;
  std::vector<std::string> blocked_by;
  std::vector<std::string> write_scopes;
  /// task-view.ts:53 的 ready：pending 且所有 blocker 都已完成。
  bool ready = false;
  /// 与 Tools agent 的任务板 writeScopes 重叠告警（原版由工具层算）。
  std::vector<std::string> write_scope_warnings;
};

// ---------------------------------------------------------------- 工具层接口
//
// 事件读写端口：由装配层（team_engine.h 的 DSH_TEAM_EVENT_IO 宏）填。
// 为什么是 std::function 而不是直接传 Engine：team_board 要能被探针单独编译，
// 不依赖 Engine（见 team_board.cc 文件头）。
struct TeamEventIo {
  /// 读该会话全部持久事件（磁盘 + pending，顺序即真实顺序）。
  std::function<Status(std::vector<Json>*)> read_all;
  /// 追加一条完整事件（{type,time,data}）到该会话日志。
  std::function<Status(const Json& event)> append;
};

/// 一次工具失败的结构化描述（tool 层折成 ToolResult{ok=false} 的信封）。
struct TeamFailure {
  std::string code;
  std::string message;
};

/// 一条命令的执行结果：要么成功带快照，要么失败带 [TeamFailure]。
/// （list 命令的成功结果放在 tasks；create/get/update 放在 task。）
struct TeamOutcome {
  bool ok = true;
  /// 成功时的任务快照（create/get/update 用）。
  bool has_task = false;
  TeamTaskSnapshot task;
  /// list 命令的多条结果。
  std::vector<TeamTaskSnapshot> tasks;
  /// list 的分页游标（原版 nextCursor）。
  bool has_next_cursor = false;
  std::int64_t next_cursor = 0;
  TeamFailure failure;
};

/// create 命令的输入（已由工具层解码与校验）。
struct TeamCreateRequest {
  std::string subject;
  std::string description;
  std::vector<std::string> blocked_by;
  std::vector<std::string> write_scopes;
};

/// update 命令的输入（字段集与 .cc 的用法逐一对齐；has_* 表达「这次要不要改」）。
struct TeamUpdateRequest {
  std::string task_id;
  std::string action;
  std::int64_t expected_revision = 0;
  bool has_owner = false;
  std::string owner;
  bool has_subject = false;
  std::string subject;
  bool has_description = false;
  std::string description;
  bool has_blocked_by = false;
  std::vector<std::string> blocked_by;
  bool has_write_scopes = false;
  std::vector<std::string> write_scopes;
};

/// 依赖图校验失败（task-graph.ts 的 TeamTaskGraphError 等价物）。
struct TeamTaskGraphError {
  std::string message;
};

// ---------------------------------------------------------------- 常量
/// JS 的 Number.MAX_SAFE_INTEGER（2^53 - 1）。zod 的 .int() 按此夹取。
inline constexpr std::int64_t kTeamMaxSafeInteger = 9007199254740991LL;

// ---------------------------------------------------------------- 折叠与命令
/// 当前 epoch 毫秒。装配层的宏（team_engine.h）要用它给事件打时间戳。
std::int64_t NowMs();

/// 从事件流重建折叠状态（原版 projection 的 replay）。
/// @param events  该会话的全部持久事件
/// @param team_id 本 Team 的 id（原版 TeamProjection.teamId）
/// @param state   输出
/// @returns 非 ok 表示 state 为空指针等参数错误；折叠本身的严格校验失败
///          记录在 state->failure（合法值仍保留，与原版 projection 同口径）
Status FoldTeamEvents(const std::vector<Json>& events, std::string_view team_id,
                      TeamState* state);

/// 从折叠状态产出投影 JSON（= projection.ts:178-186 的 buildTeamProjection）。
Json TeamProjectionOf(const TeamState& state);

/// 四条命令。state 是**当前**折叠状态（只读）。
/// @param max_tasks 任务上限（原版 Config.maxTasks，本部署 kTeamMaxTasks）
///        默认取部署值，调用方通常不用传。
TeamOutcome CreateTask(const TeamState& state, const TeamCreateRequest& request,
                       std::size_t max_tasks = kTeamMaxTasks);
/// @param task_id 目标任务 id
TeamOutcome GetTask(const TeamState& state, const std::string& task_id);
/// @param failure 输出：list 失败时的原因（failure->code 非空即失败）
std::vector<TeamTaskSnapshot> ListTasks(const TeamState& state, TeamFailure* failure);
/// @param require_owner_caller 是否要求 owner 必须是调用方自己（原版 reassign 判据）
/// @param caller_id 调用方会话 id
TeamOutcome UpdateTask(const TeamState& state, const TeamUpdateRequest& request,
                       bool require_owner_caller, const std::string& caller_id);

/// 单条任务的带 owner 视图（原版 task-view.ts:35-56 + withOwnerName）。
/// @param state 折叠状态（算 ready 要看它）
Json NamedTaskViewJson(const TeamState& state, const TeamTaskSnapshot& task);

/// 一条任务的 ready 判据（原版 task-view.ts:22-24 的 taskReady）。
bool TaskReady(const TeamState& state, const TeamTaskSnapshot& task);

/// 一条 team/task 事件的 data 形状（原版 teamTaskEventSchema）。
Json TeamTaskEventDataJson(std::string_view team_id, const TeamTaskSnapshot& task);

/// 一条 team/mode 事件的 data 形状。
Json TeamModeEventDataJson(bool enabled);

/// 把 TeamFailure.code 映射成内核的 ErrorCode（原版错误码 → 本内核词表）。
ErrorCode TeamFailureToErrorCode(const std::string& code);

/// 把一次工具失败折成内核 ErrorCode（工具层信封用）。
ErrorCode TeamToolErrorCode(const tools::ToolResult& result);

/// 工具层：判断某个工具名是否属四件套之一。
bool IsTeamTool(const std::string& name);

/// 把四个工具的声明追加到 [tools]（engine.cc 的 list_tools 调一行）。
void AppendTeamToolDeclarations(std::vector<Json>* tools);

}  // namespace dsh::team