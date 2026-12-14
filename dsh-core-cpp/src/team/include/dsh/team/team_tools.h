// SPDX-License-Identifier: Apache-2.0
// src/team/include/dsh/team/team_tools.h —— 原版 dsh-tool-agent-team 的四个模型工具。
//
// 原版位置：node_modules/@deepseek-ai/dsh-tool-agent-team/src/index.ts
//   * TASK_VIEW_SCHEMA ................ :36-51（一份 TeamTaskView 的 JSON Schema）
//   * TASK_LIST_VALUE_SCHEMA .......... :53-60（{tasks, nextCursor?}）
//   * jsonOutput 渲染 ................. :69-77（render 就是 JSON.stringify(value)）
//   * NamedTaskView / withOwnerName ... :79-101
//   * team_task_create ................ :117-141
//   * team_task_list .................. :143-182
//   * team_task_get ................... :184-198
//   * team_task_update ................ :200-235
//   * 可用性门控 ...................... :102-116（when: agent => enabled(agent)）
//   * 共享协作策略文案 ................ :27-33（TEAM_POLICY；本任务不接系统提示）
//
// 为什么工具层落在内核里（与 web / jobs / 生图同一条理由）：桌面插件宿主没有
// ctx.tools 服务，插件包也装不起来；四个工具的数据真源是会话日志，只有内核碰得到。
//
// 与原版的两处**已知差距**（都写进报告，不在代码里偷偷补齐）：
//   1) 可用性门控：原版用 `when: ({agent}) => ctx.agentTeams.isEnabled(agent)`
//      把四个工具按根会话的 mode 挂/摘（index.ts:141、:182、:198、:234）。
//      本内核的工具表是按 preset 编译期固定的（engine.cc 的 list_tools），
//      没有「按 step 现算工具表」的通道，所以四个工具**总是声明**；未开启时
//      执行返回 TEAM_DISABLED 的 `Error: ...`（与原版 enabled 后工具内部
//      state() 抛的那条同码同文案，task-board.ts:41-45）。差别只在
//      「模型是否看得到声明」，与原版 web 工具「声明常驻、fault 时报错」同口径
//      （engine.cc 的 web 分支注释已写明这一点）。
//   2) TEAM_POLICY 系统提示段（index.ts:27-33）没有接：本内核的系统提示由
//      loop/agent_loop.cc 组装，插件段落走 Engine::PluginSystemPromptSections，
//      而任务书只要求「工具 + 投影」，接提示段属于另一条改动（且会与别人的
//      agent_loop.cc 改动冲突）。原文已抄在报告里，供后续接线。
#pragma once

#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/team/team_board.h"
// ToolResult 是工具层的统一返回信封（fs_tools.h:24-28 定义；jobs/web/生图三处
// 工具层都从同一个头取它，这里照同一条引用路径，不另造一套返回类型）。
#include "dsh/tools/fs_tools.h"

namespace dsh::team {

/// 工具层统一返回信封就是 dsh::tools 的那一份（见上面的 include）。
using ToolResult = tools::ToolResult;

/// 四个工具的执行器。持有事件读写端口与「调用方是谁」的解析逻辑。
///
/// 对标原版 TeamTaskBoard + TeamService（task-board.ts:29-39、index.ts:128-161）：
/// 原版每个方法都吃「确切的 live 调用方 Agent」再 rootOf() 求根；本内核没有
/// Agent 对象，只有会话 id 与「this == 会话自己」这一个事实，所以：
///   * root / caller 都是发起工具调用的那个会话（本内核没有 subagent 树，
///     每个会话自成一个 Team —— 这与原版「普通 fork 成为新树的根」同构，
///     见 README「普通 Session fork 会成为一棵新树的根」）；
///   * caller_is_root 恒为 true（原版 caller === root 的判定因此恒真，
///     reassign / claim 都走 Lead 路径）。
class TeamTools final {
 public:
   /// @param io 事件读写端口（由装配层在 Engine 成员函数里构造，见 team_engine.h）。
   explicit TeamTools(TeamEventIo io);
   ~TeamTools();

   TeamTools(const TeamTools&) = delete;
   TeamTools& operator=(const TeamTools&) = delete;

   /// team_task_create。args {subject, description, blocked_by?, write_scopes?}。
   ToolResult RunCreate(const std::string& session_id, const Json& args);
   /// team_task_list。args {status?, owner?, unowned?, ready?, cursor?, limit?}。
   ToolResult RunList(const std::string& session_id, const Json& args);
   /// team_task_get。args {task_id}。
   ToolResult RunGet(const std::string& session_id, const Json& args);
   /// team_task_update。args {task_id, expected_revision, action, subject?, ...}。
   ToolResult RunUpdate(const std::string& session_id, const Json& args);

   /// 按工具名分派（引擎侧只调这一个，免得在 engine.cc 里排四条 if）。
   /// 未知名字返回 ok=false 的 ToolResult（调用方按 IsTeamTool 判定后才该进来）。
   ToolResult Run(const std::string& name, const std::string& session_id,
                  const Json& args);

   // ---- 声明（OpenAI function 形状，逐字照原版 defineTool 的 parameters）----
   static Json CreateDeclaration();
   static Json ListDeclaration();
   static Json GetDeclaration();
   static Json UpdateDeclaration();

   // ---- schema（output.schema 的机器可读副本；工具层把它放进 meta.$schema）----
   static Json TaskViewSchema();
   static Json TaskListValueSchema();

 private:
   /// 读出调用方会话的 Team 状态（原版 TeamJournal::state：先折日志再判 enabled）。
   Status LoadState(const std::string& session_id, TeamState* state, Json* snapshot);

   TeamEventIo io_;
};

/// 是否属于这四个工具名（引擎分发链用；照 jobs 的 name == 判断集中一处）。
bool IsTeamTool(const std::string& name);

/// 把四个工具声明追加进模型工具表（照 jobs_tool.cc 的
/// tools.push_back(JobsTool::OutputDeclaration()) 用法，但收成一个调用点，
/// 免得 engine.cc 里排四行 —— engine.cc 是全项目热点文件，只许加最少行）。
void AppendTeamToolDeclarations(std::vector<Json>* tools);
/// ToolResult.meta.code -> ErrorCode（引擎侧失败信封用，照 JobToolErrorCode 的先例）。
ErrorCode TeamToolErrorCode(const ToolResult& result);

/// 一次 TeamFailure -> ToolResult{ok=false, text:"Error: <message>"}。
/// 文案口径照原版 pipeline 的 toolErrorResult（`Error: ${message}`），
/// 与 jobs_tool.cc 的 ErrorResult 同一条先例。
ToolResult TeamErrorResult(const TeamFailure& failure);

}  // namespace dsh::team
