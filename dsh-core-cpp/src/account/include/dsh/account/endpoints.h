// SPDX-License-Identifier: Apache-2.0
// src/account/include/dsh/account/endpoints.h —— account/* 端点的声明（占位实现）。
//
#pragma once

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace account {

/// account/getState -> AccountView（恒为未登录态）。
Status AccountGetState(const Json& args, Json* value, void* user);

/// account/getProfile -> AccountDetails['profile'] | null（未登录恒为 null）。
Status AccountGetProfile(const Json& args, Json* value, void* user);

/// account/getBalance -> AccountDetails['balance'] | null（未登录恒为 null）。
Status AccountGetBalance(const Json& args, Json* value, void* user);

/// account/startSignIn -> AccountView；本内核不支持登录，恒返回 kUnsupported。
Status AccountStartSignIn(const Json& args, Json* value, void* user);

/// account/signOut -> AccountView（未登录时与原版一样是幂等 no-op）。
Status AccountSignOut(const Json& args, Json* value, void* user);

}  // namespace account
}  // namespace dsh
