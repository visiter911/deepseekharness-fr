// SPDX-License-Identifier: Apache-2.0
// src/schedule/include/dsh/schedule/endpoints.h —— schedule/* 端点的声明与注册上下文。
#pragma once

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
};

Status ScheduleDeliveryLimits(const Json& args, Json* value, void* user);
Status ScheduleCreate(const Json& args, Json* value, void* user);
Status ScheduleList(const Json& args, Json* value, void* user);
Status ScheduleCatalog(const Json& args, Json* value, void* user);
Status ScheduleView(const Json& args, Json* value, void* user);
Status ScheduleEdit(const Json& args, Json* value, void* user);

}  // namespace schedule
}  // namespace dsh
