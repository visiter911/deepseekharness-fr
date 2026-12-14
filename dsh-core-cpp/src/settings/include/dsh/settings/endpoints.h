// SPDX-License-Identifier: Apache-2.0
// src/settings/include/dsh/settings/endpoints.h —— settings/* 端点的声明与注册上下文。
//
// 单独成头是为了让装配层（core/engine）能构造 EndpointContext 并取到 handler 指针，
// 而不必包含 endpoints.cc。
#pragma once

#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace settings {

class SettingsStore;

/// 端点上下文：注册时作为 user 指针透传，只借用 store。
/// 生命周期必须不短于 Router（装配层应作为 Engine 的成员持有）。
struct EndpointContext {
  SettingsStore* store = nullptr;
};

Status SettingsDescribe(const Json& args, Json* value, void* user);
Status SettingsUpdate(const Json& args, Json* value, void* user);
Status SettingsReplace(const Json& args, Json* value, void* user);
Status SettingsMutate(const Json& args, Json* value, void* user);

/// 注册本实现的四个 namespace（llm / general / workspace / permission）。
void RegisterDefaultNamespaces(SettingsStore* store);

}  // namespace settings
}  // namespace dsh
