// SPDX-License-Identifier: Apache-2.0
// src/team/include/dsh/team/team_engine.h —— 装配层接线用的宏（与 tool_allowed 开关）。
//
// 为什么是宏而不是普通函数：任务板的事件读/写要碰 Engine::store_、
// SessionRuntime::pending_wire_events 与私有的 Engine::AppendEvent（team_board.h
// 的 TeamEventIo 注释写明了原因）。写成自由函数就得给 Engine 加 friend 或把它整段
// 搬出 engine.h（engine.h 不在本任务的写范围内）。宏展开在成员函数体内，天然有
// 访问权，也不会污染头文件 —— 与 agent_ops.cc 的 DSH_GOAL_EVENT_IO 同一条先例
// （那里也是为本轮不许改 engine.h 才用宏）。
//
// 用法（在 Engine 的成员函数里，例如 RunPrompt / call_tool 的分发分支）：
//   DSH_TEAM_EVENT_IO(this, session_id, io);
//   team::TeamTools tool(std::move(io));
//   const tools::ToolResult r = tool.RunCreate(session_id, args);
//
// 读顺序必须与 AppendEvent 的补写顺序一致（与 DSH_GOAL_EVENT_IO 逐条同构）：
// pending 里的就是「还没落盘的那几条」，一旦会话产生内容事件，AppendEvent 会先把
// pending 按原顺序补写再写新的，所以「磁盘全部 + pending 全部」正好等于真实事件
// 顺序。
#pragma once

#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "dsh/team/team_board.h"
// 一并带上工具层：engine.cc 只加**一行** include（本文件是全项目热点）。
// team_tools.h 再带 dsh/tools/fs_tools.h（ToolResult 的唯一来源）。
#include "dsh/team/team_tools.h"

// 展开出一条 dsh::team::TeamEventIo（变量名由调用方给）。
#define DSH_TEAM_EVENT_IO(engine_ptr, sid, variable)                              \
  ::dsh::team::TeamEventIo variable;                                             \
  variable.read_all = [engine_ptr, sid](std::vector<::dsh::Json>* out) ->          \
      ::dsh::Status {                                                            \
    out->clear();                                                                 \
    ::dsh::SessionRuntime* runtime = (engine_ptr)->FindSession(sid);               \
    if (runtime != nullptr) {                                                     \
      {                                                                           \
        const std::lock_guard<std::mutex> lock((engine_ptr)->mu_);                 \
        out->insert(out->end(), runtime->pending_wire_events.begin(),              \
                     runtime->pending_wire_events.end());                          \
      }                                                                           \
    }                                                                             \
    std::vector<::dsh::Json> persisted;                                           \
    const ::dsh::Status read = (engine_ptr)->store_->ReadAll(sid, &persisted);     \
    if (read.ok()) {                                                              \
      out->insert(out->begin(), persisted.begin(), persisted.end());              \
    } else if (read.code() != ::dsh::ErrorCode::kSessionNotFound) {                \
      return read;                                                                \
    }                                                                             \
    return ::dsh::Status();                                                       \
  };                                                                              \
  variable.append = [engine_ptr, sid](const ::dsh::Json& event) -> ::dsh::Status { \
    ::dsh::SessionRuntime* runtime = (engine_ptr)->FindSession(sid);               \
    if (runtime == nullptr) {                                                     \
      return ::dsh::Status::Error(::dsh::ErrorCode::kSessionNotFound,              \
                                  "no such session: " + sid);                     \
    }                                                                             \
    ::dsh::SessionEvent ev;                                                       \
    ev.type = event.get_string("type");                                           \
    ev.time = event.get_int64("time", ::dsh::team::NowMs());                      \
    const ::dsh::Json* data = event.find("data");                                  \
    ev.data = (data != nullptr) ? *data : ::dsh::Json(::dsh::JsonObject{});        \
    {                                                                             \
      const std::lock_guard<std::mutex> lock((engine_ptr)->mu_);                   \
      ev.seq = runtime->folder.cursor() + 1;                                      \
      (engine_ptr)->AppendEvent(runtime, std::move(ev));                          \
    }                                                                             \
    (engine_ptr)->FlushDeferredSends();                                            \
    return ::dsh::Status();                                                       \
  }
// 一条宏完成「装配 -> 执行 -> 信封」：engine.cc 的 call_tool 里只写这一行。
//
// 为什么必须是宏：TeamTools 的构造要 TeamEventIo，而 TeamEventIo 的两个端口要碰
// Engine 的私有成员（store_ / mu_ / AppendEvent）。宏在成员函数体内展开，因此
// 天然有访问权 —— 这是缠过 engine.h 的唯一办法（engine.h 不在本任务写范围内，
// 而给 Engine 加成员函数就得先改头文件）。
//
// 信封与 job_* 三件套逐字段同形（engine.cc 的 job 分支）：
//   * result = {text, ok, meta}：AgentLoop 取 text 给模型、客户端取 meta；
//   * 失败返回非 ok 的 Status 且 message 就是 text —— AgentLoop 拿到非 ok 时用
//     status.message() 当工具结果正文（loop/agent_loop.cc:688-708），所以模型看到
//     的仍然是那句 `Error: ...`。
//
// 用法（在 Engine 的成员函数里）：
//   if (dsh::team::IsTeamTool(name)) {
//     DSH_TEAM_TOOL_DISPATCH(this, name, session_id, args, result);
//   }
#define DSH_TEAM_TOOL_DISPATCH(engine_ptr, tool_name, sid, tool_args, tool_result)  \
  do {                                                                             \
    DSH_TEAM_EVENT_IO(engine_ptr, sid, team_io);                                   \
    ::dsh::team::TeamTools team_tools(std::move(team_io));                          \
    const ::dsh::tools::ToolResult team_result =                                    \
        team_tools.Run(tool_name, sid, tool_args);                                 \
    ::dsh::Json team_body(::dsh::JsonObject{});                                     \
    team_body["text"] = ::dsh::Json(team_result.text);                             \
    team_body["ok"] = ::dsh::Json(team_result.ok);                                 \
    team_body["meta"] = team_result.meta.is_object()                                \
                             ? team_result.meta                                    \
                             : ::dsh::Json(::dsh::JsonObject{});                    \
    *(tool_result) = std::move(team_body);                                         \
    if (!team_result.ok) {                                                         \
      return ::dsh::Status::Error(::dsh::team::TeamToolErrorCode(team_result),      \
                                  team_result.text);                               \
    }                                                                              \
    return ::dsh::Status();                                                        \
  } while (false)
