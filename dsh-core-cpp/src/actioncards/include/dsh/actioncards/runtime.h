// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/runtime.h —— 装配层接线面（会话事件读/写端口）。
//
// 为什么是「进程级端口 + 宏安装」而不是 Engine 成员：本模块要读会话日志（派生投影、
// 取本轮 turn）与写一条决策记录（plugin:action-cards/decision）。这两件事都必须碰
// Engine 的私有成员（store_ / mu_ / AppendEvent / SessionRuntime::pending_wire_events），
// 而 engine.h 不在本任务写范围内（它是本轮多个并行任务共同持有的热点头）。
// 同一先例：src/questions 的 SetReplyDispatcher（engine.cc:818-852）与
// src/team/team_engine.h 的 DSH_TEAM_EVENT_IO 宏 —— 都在装配层成员函数体内展开，
// 库侧只见这一份函数面。
#pragma once

#include <functional>
#include <string>
#include <vector>

#include <cstdint>

#include "dsh/actioncards/types.h"
#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace actioncards {

/// @returns 当前 Unix epoch 毫秒（决策记录事件的 time 字段用；
/// 与 engine.cc 的 NowMs 同口径，库侧不能反向依赖 core）。
std::int64_t NowMs();

/// 装配层提供的三个能力（原版对应 ctx.session / appendPluginRecord / agents.get）。
struct Runtime {
  /// 读该会话的**全部**事件（磁盘 + 尚未落盘的 pending，顺序即真实顺序）。
  /// 原版等价物：投影宿主按日志顺序 apply（dsh-session-projection/src/index.ts:514-528）。
  std::function<Status(const std::string& session_id, std::vector<Json>* events)> read_events;

  /// 追加一条决策记录（原版 appendPluginRecord(session, 'plugin:action-cards/decision', d)，
  /// dsh-session/src/index.ts:498-504）。event 已由本模块按 wire 形状构造好
  /// （{`type`, `ignorable`:true, `data`}）；装配层只负责分配 seq 并落盘/广播。
  std::function<Status(const std::string& session_id, const Json& event)> append_event;

  /// 会话头 origin（"subagent" 表示不是活根）；空串表示会话不存在或没有 origin。
  /// 原版等价物：agent.session.header.origin（index.ts:191）。
  std::function<std::string(const std::string& session_id)> origin;

  /// 该会话当前沙箱是否只读。
  /// 原版等价物：ctx.get('sandboxPolicy')?.resolve({session}).mode === 'read-only'
  /// （index.ts:405 的 perform）。本内核的沙箱判定在 core/permission.cc，库侧只能经
  /// 端口问 —— 这就是这个函数存在的唯一理由。未装时按「非只读」处理（与原版
  /// 「没有 sandboxPolicy 服务 -> 那条 if 短路」一致）。
  std::function<bool(const std::string& session_id)> read_only;

  /// @returns 三个端口是否都装好（没装好时一切调用**显式失败**，不假装成功）。
  bool ready() const {
    return read_events != nullptr && append_event != nullptr && origin != nullptr;
  }

  /// 沙箱是否只读；端口未装时 false（见 read_only 的注释）。
  bool IsReadOnly(const std::string& session_id) const {
    return read_only != nullptr && read_only(session_id);
  }
};

/// 装配层安装端口（Engine::Start 期间，单线程）；传空 Runtime 表示摘除（Engine::Stop）。
void SetRuntime(Runtime runtime);

/// @returns 当前端口快照（值拷贝；未安装时三个函数都为空）。
Runtime GetRuntime();

}  // namespace actioncards
}  // namespace dsh
