// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/include/dsh/pluginhost/data_bridge.h —— 插件 JS 侧的数据桥。
//
// 背景：原版客户端插件的数据层（例如 ui-goal 的 GoalDock）通过
//   ctx.sessions.binding(id)           拿 live 快照
//   ctx.remote.goals.get(sessionId)    发 RPC
// 而 C++ 注入的 ctx 只有 log/endpoint/settings/on 四个方法（context.cc）。
// 本文件提供两者之间的唯一通道：
//
//   global.__dshHostBridge.invoke(method, argsJson) -> resultJson
//
// 为什么只给一个 invoke，而不是 sessions()/goals() 每样一个 C 函数：
//   * 内核已经有完整的 Router（session/list、goals/get、goals/edit …），
//     再为每个端点写一遍 C 绑定就是把同一张表抄两遍，接一个新端点等于改三处；
//   * invoke 把「参数形状（request/_request/flat）」这件最容易抄错的事留给
//     Router 自己做，JS 侧只需拼 method + args；
//   * JS 侧用 JSON 文本交换，不跨边界共享 JSValue，也不会在 C 里堆一座
//     对象图的转译代码。
//
// 线程约定（与 host.h 一致，**必须**遵守）：
//   * Provider 只在宿主线程上调用（plugin/render、plugin/load 已经持 plugin_mu_）；
//   * Provider 必须同步返回，禁止把回调丢到别的线程再回来；
//   * SetDataProvider 也必须在宿主线程上、且不与该线程上正在跑的 JS 并发。
#pragma once

#include <functional>
#include <string>

#include "dsh/pluginhost/js.h"

namespace dsh {
class Router;  // wire/router.h；只有装配层（core 目标）能见到它的定义
}  // namespace dsh

namespace dsh::pluginhost {

class PluginHost;

/// 宿主数据提供方：把一次 (method, argsJson) 转发到内核 Router。
///
/// @param method 端点名，与 wire 上的 method 逐字相同（"session/list"、"goals/get"）。
/// @param args_json 参数 JSON 文本（形状由端点自己决定：request/_request/flat）。
/// @returns 结果 JSON 文本，形如
///            {"ok":true,"value":...}
///            {"ok":false,"error":{"code":"...","message":"..."}}
///          永远返回合法 JSON；失败也要回一个 error 对象，不要抛异常。
struct DataProvider {
  std::function<std::string(const std::string& method,
                            const std::string& args_json)> invoke;
};

/// 装配/替换当前 Provider（传空 provider 清除）。线程约定见文件头。
void SetDataProvider(DataProvider provider);

/// @returns 当前 Provider 的副本（没有装配时 invoke 为空）。
DataProvider GetDataProvider();

/// @returns 是否已装配可用的 Provider。
bool HasDataProvider();

/// 造一个「转发到内核 Router」的 Provider。
///
/// 实现在 src/pluginhost/render_rpc.cc（只有 core 目标能见到 wire/router.h）。
/// 返回值里的 lambda 不得长期持有 router 指针而不跟随 Engine 生命周期 ——
/// 调用方在 Engine 停止时必须用 SetDataProvider({}) 摘掉。
///
/// @param router 引擎的端点路由表（Engine::router_ 的地址）。
DataProvider MakeRouterDataProvider(dsh::Router* router);

/// 往一个 context 里注入 global.__dshHostBridge（不 eval 源码，纯 C 函数）。
///
/// 重复调用是幂等的（覆盖同名全局）。宿主没装配 Provider 时对象仍然存在，
/// 但 invoke() 会回 {"ok":false,"error":{"code":"host-bridge-unattached"}}——
/// 明确失败而不是让插件读到假数据。
///
/// @returns 成功 true；失败时 error 写错误文本。
bool InstallHostBridge(JSContext* ctx, std::string* error);

}  // namespace dsh::pluginhost