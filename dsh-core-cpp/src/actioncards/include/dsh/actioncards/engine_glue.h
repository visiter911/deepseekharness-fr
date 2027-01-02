// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/engine_glue.h —— 装配层安装 actioncards::Runtime 的宏。
//
// 为什么是宏：三个端口都要碰 Engine 的私有成员（store_ / mu_ / AppendEvent /
// SessionRuntime::pending_wire_events）与 permission::EffectiveSandboxMode（要读 settings_）。
// engine.h 不在本任务写范围内（本轮多个并行任务共同持有它），所以唯一办法是在
// **Engine 成员函数体内**展开 —— 与 questions 的 SetReplyDispatcher（engine.cc:818-852）
// 和 team/team_engine.h 的 DSH_TEAM_EVENT_IO 同一条先例。
//
// 读顺序（必须与 AppendEvent 的补写顺序一致）：磁盘全部 + pending 全部 == 真实事件顺序
// （pending 是还没物化的装饰事件，AppendEvent 会在首次物化时按原顺序补写）。
#pragma once

#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "dsh/actioncards/kind.h"
#include "dsh/actioncards/projection.h"
#include "dsh/actioncards/runtime.h"
#include "dsh/actioncards/tool.h"

// read_only 的口径：与 cb.call_tool 的权限判定同一来源（engine.cc 的 permission::Evaluate
// 用的就是 permission::EffectiveSandboxMode）；这里只回答「是不是 read-only」，
// 判定本身仍然只有 permission.cc 一份。
//
// ignorable 字段的由来：原版 appendPluginRecord 一定标 true（dsh-session/src/index.ts:473-474
// "an event marked `ignorable`"），读侧 pluginRecordOf 正是靠它认记录（:514-518）。
//
// 展开出一条 dsh::actioncards::Runtime 并把它装进进程级端口（变量名由调用方给）。
#define DSH_ACTIONCARDS_INSTALL_RUNTIME(engine_ptr, variable) \
  ::dsh::actioncards::Runtime variable; \
  variable.read_events = [engine_ptr](const ::std::string& sid, \
                                     ::std::vector<::dsh::Json>* out) -> ::dsh::Status { \
    ::dsh::SessionRuntime* runtime = (engine_ptr)->FindSession(sid); \
    if (runtime == nullptr) { \
      return ::dsh::Status::Error(::dsh::ErrorCode::kSessionNotFound, \
                                  "no such session: " + sid); \
    } \
    { \
      const ::std::lock_guard<::std::mutex> lock((engine_ptr)->mu_); \
      out->clear(); \
      out->insert(out->end(), runtime->pending_wire_events.begin(), \
                   runtime->pending_wire_events.end()); \
    } \
    ::std::vector<::dsh::Json> persisted; \
    const ::dsh::Status read = (engine_ptr)->store_->ReadAll(sid, &persisted); \
    if (read.ok()) { \
      out->insert(out->begin(), persisted.begin(), persisted.end()); \
    } else if (read.code() != ::dsh::ErrorCode::kSessionNotFound) { \
      return read; \
    } \
    return ::dsh::Status(); \
  }; \
  variable.append_event = [engine_ptr](const ::std::string& sid, \
                                       const ::dsh::Json& event) -> ::dsh::Status { \
    ::dsh::SessionRuntime* runtime = (engine_ptr)->FindSession(sid); \
    if (runtime == nullptr) { \
      return ::dsh::Status::Error(::dsh::ErrorCode::kSessionNotFound, \
                                  "no such session: " + sid); \
    } \
    ::dsh::SessionEvent ev; \
    ev.type = event.get_string("type"); \
    ev.time = event.get_int64("time", ::dsh::actioncards::NowMs()); \
    const ::dsh::Json* data = event.find("data"); \
    ev.data = (data != nullptr) ? *data : ::dsh::Json(::dsh::JsonObject{}); \
    ev.ignorable = event.get_bool("ignorable", false); \
    { \
      const ::std::lock_guard<::std::mutex> lock((engine_ptr)->mu_); \
      ev.seq = runtime->folder.cursor() + 1; \
      (engine_ptr)->AppendEvent(runtime, ::std::move(ev)); \
    } \
    (engine_ptr)->FlushDeferredSends(); \
    return ::dsh::Status(); \
  }; \
  variable.origin = [engine_ptr](const ::std::string& sid) -> ::std::string { \
    ::dsh::SessionRuntime* runtime = nullptr; \
    { \
      const ::std::lock_guard<::std::mutex> lock((engine_ptr)->mu_); \
      runtime = (engine_ptr)->FindSession(sid); \
    } \
    if (runtime == nullptr) return ::std::string(); \
    return runtime->folder.header().origin; \
  }; \
  variable.read_only = [engine_ptr](const ::std::string& sid) -> bool { \
    ::dsh::SessionRuntime* runtime = nullptr; \
    { \
      const ::std::lock_guard<::std::mutex> lock((engine_ptr)->mu_); \
      runtime = (engine_ptr)->FindSession(sid); \
    } \
    if (runtime == nullptr) return false; \
    return ::dsh::permission::EffectiveSandboxMode( \
               (engine_ptr)->settings_.get(), (engine_ptr)->config_.permission_mode) == \
           ::dsh::permission::SandboxMode::kReadOnly; \
  }; \
  ::dsh::actioncards::SetRuntime(::std::move(variable))

// 一条宏完成「执行 -> 信封」：call_tool 里只写这一行。
//
// 信封与 job_* / fs 工具逐字段同形（engine.cc 的 tool_result lambda）：
//   result = {text, ok, meta}：AgentLoop 取 text 给模型、客户端取 meta；
//   失败返回非 ok 的 Status 且 message 就是那句（AgentLoop 会加 `Error: ` 前缀，
//   与原版 pipeline.ts:719-726 一致）。
//
// 成功时的 text 是原版 output.render 的文本（index.ts:212），不是裸 JSON。
#define DSH_ACTIONCARDS_PROPOSE_DISPATCH(engine_ptr, sid, tool_args, tool_result) \
  do { \
    ::dsh::Json propose_value; \
    const ::dsh::Status propose_status = \
        ::dsh::actioncards::RunProposeAction(sid, tool_args, &propose_value); \
    if (!propose_status.ok()) { \
      *(tool_result) = ::dsh::Json(::dsh::JsonObject{}); \
      (*tool_result)["text"] = ::dsh::Json(propose_status.message()); \
      (*tool_result)["ok"] = ::dsh::Json(false); \
      (*tool_result)["meta"] = ::dsh::Json(::dsh::JsonObject{}); \
      return propose_status; \
    } \
    *(tool_result) = ::dsh::Json(::dsh::JsonObject{}); \
    (*tool_result)["text"] = \
        ::dsh::Json(::dsh::actioncards::RenderProposeResult(propose_value)); \
    (*tool_result)["ok"] = ::dsh::Json(true); \
    (*tool_result)["meta"] = propose_value; \
    return ::dsh::Status(); \
  } while (false)
