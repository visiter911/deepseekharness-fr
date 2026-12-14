// SPDX-License-Identifier: Apache-2.0
// src/wire/include/dsh/wire/router.h —— Typert 一元 RPC 端点路由。
//
// 只负责「请求信封 -> 端点 -> 响应信封」这一段，不碰 socket：
// 好处是协议正确性可以脱离 IO 单测，HTTP 层只做鉴权与字节搬运。
// args 形状见 docs/WIRE-CONTRACT.md §2，那里记录的是原版 Typert 装饰器的实测行为
// （同一批方法里，有的 args 带 request 包装、有的带 _request 包装、有的扁平），
// 客户端已按此实现，所以差异必须在路由层逐条对齐，不能收敛成一种形状。
#pragma once

#include <cstddef>
#include <functional>
#include <map>
#include <string>
#include <string_view>
#include <utility>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {

/// 端点处理函数。
/// @param args 已按 ArgsShape 剥壳后的参数对象（形状见注册时的 ArgsShape）。
/// @param value 成功时写入返回值；失败时可忽略。
/// @param user 注册时透传的指针。
/// @returns 失败时返回带 code/message/details 的 Status。
/// 约定：不得抛异常（异常不跨模块边界），不得长期持有 args 引用。
using Handler = Status (*)(const Json& args, Json* value, void* user);

/// args 的形状，对齐 docs/WIRE-CONTRACT.md §2 的实测表。
enum class ArgsShape {
  /// {request:{...}} —— session/create、workspace/create；剥掉 "request" 后把内层对象交给处理函数。
  kRequest,
  /// {_request:{}} —— session/list；剥掉 "_request" 后把内层对象交给处理函数。
  kUnderscoreRequest,
  /// 扁平参数 —— $events/result {clientId,eventId,outcome}、directoryPicker/list {path?}。
  kFlat,
  /// 不校验、不剥壳，原样交给处理函数（仅内部/流式端点使用，一元 RPC 不要用它）。
  kAny,
};

/// 端点注册表。
///
/// 线程约定（重要）：Register 只在启动期调用，之后注册表视为只读；
/// Dispatch 是 const 且不写任何共享状态，因此注册完成之后可被任意多线程并发调用。
/// 若在运行期动态注册，必须由调用方自行加锁串行化 Register 与 Dispatch。
class Router final {
 public:
  Router() = default;
  Router(const Router&) = delete;
  Router& operator=(const Router&) = delete;

  /// 注册端点。
  /// @param endpoint "session/list" 形式的方法名，与信封里的 method 逐字相同。
  /// @param fn 处理函数。
  /// @param user 透传指针；生命周期由调用方保证不短于 Router。
  /// @param shape args 形状；默认 kRequest，因为多数端点带 request 包装。
  void Register(std::string endpoint, Handler fn, void* user,
                ArgsShape shape = ArgsShape::kRequest);

  /// 分发一个已解析的请求信封。
  ///
  /// 无论返回什么，只要 *response_envelope 非空就一定被写满：rpcId 原样回传，
  /// result 是 {ok,value} 或 {ok:false,error}。这样传输层即使拿到 kNotFound 之类的
  /// Status，也仍能把一个合法信封回给客户端，而不是丢一个空体让客户端超时。
  /// @param request_envelope 已解析的请求 JSON。
  /// @param response_envelope 输出；不允许为空。
  /// @returns kOk 表示处理函数成功；否则为协议层或处理函数给出的错误码。
  Status Dispatch(const Json& request_envelope, Json* response_envelope) const;

  /// 端点门禁：返回 false 表示该端点当前被禁用。
  ///
  /// 装配层用它实现「插件开关」——C++ 内核没有动态加载模块的机制，
  /// 所以「禁用插件」的等价语义是「该插件名下的端点不再分发」。
  /// 未设置门禁时全部端点放行。
  using Gate = std::function<bool(std::string_view endpoint)>;

  /// 安装门禁；传空清除。只在启动期或与 Dispatch 串行化的时机调用。
  void SetGate(Gate gate) { gate_ = std::move(gate); }

  /// @returns 是否注册过该端点。门禁不影响本方法的返回值（注册表是事实）。
  bool Contains(std::string_view endpoint) const;

  /// @returns 已注册端点数。
  std::size_t size() const noexcept { return endpoints_.size(); }

 private:
  struct Entry {
    Handler fn = nullptr;
    void* user = nullptr;
    ArgsShape shape = ArgsShape::kRequest;
  };

  // std::less<> 让 find 可以直接吃 string_view，分发路径上省一次临时串。
  std::map<std::string, Entry, std::less<>> endpoints_;
  Gate gate_;  ///< 空表示无门禁
};

}  // namespace dsh