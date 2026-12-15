// SPDX-License-Identifier: Apache-2.0
// src/schedule/include/dsh/schedule/endpoints.h —— schedule/* 端点的声明与注册上下文。
#pragma once

#include <functional>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace schedule {

class ScheduleStore;

/// 端点上下文：注册时作为 user 指针透传，只借用 store。
/// 生命周期必须不短于 Router（装配层应作为 Engine 的成员持有）。
struct EndpointContext {
  ScheduleStore* store = nullptr;
  /// 某会话是否属于委派子会话（`delegationDepth > 0`，原版 `delegationDepthOf`）。
  ///
  /// 原版 `schedule/src/index.ts:704,717` 拒绝对**委派子会话**投递（错误码
  /// `subagent_session`，文案见同文件 :121 的 SUBAGENT_SESSION_REFUSAL）。调度层
  /// 不依赖 core（模块间只依赖 foundation），所以由装配层注入这条纯读回调 ——
  /// 与 skills::Attach / actioncards SetRuntime 同一种「装配层给端口」的做法。
  /// 为空表示未装配（此时不做该保护，行为与改动前一致）。
  std::function<bool(const std::string& session_id)> is_delegated_child;
};

Status ScheduleDeliveryLimits(const Json& args, Json* value, void* user);
Status ScheduleCreate(const Json& args, Json* value, void* user);
Status ScheduleList(const Json& args, Json* value, void* user);
Status ScheduleCatalog(const Json& args, Json* value, void* user);
Status ScheduleView(const Json& args, Json* value, void* user);
Status ScheduleEdit(const Json& args, Json* value, void* user);

}  // namespace schedule
}  // namespace dsh
