// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/data_bridge.cc —— global.__dshHostBridge 的实现。
//
// 只做三件事：
//   1) 保存装配层给的 DataProvider（进程内唯一，宿主线程写、宿主线程读）；
//   2) 造一个 C 函数对象挂到 JS 全局，参数/返回值都是 JSON 文本；
//   3) 宿主没装配时明确回错，而不是让插件拿到空对象去渲染假数据。
//
// 刻意不做：
//   * 不做异步：invoke 同步返回字符串。QuickJS 的 Promise 要宿主 drain 微任务，
//     而这里由 JS 侧（ctx-compat.js）用 Promise.resolve 包一层就够了 ——
//     同步值天生就是已 settle 的 Promise。
//   * 不认识任何具体端点：method 原样透传，新增端点不需要改本文件。
#include <string>
#include <utility>

#include "dsh/pluginhost/data_bridge.h"

namespace dsh::pluginhost {
namespace {

/// 当前 Provider（宿主线程独占；不加锁与 host.h 的单线程约定一致）。
DataProvider& ProviderSlot() {
  static DataProvider provider;
  return provider;
}

/// 取异常文本（消费异常）。
std::string TakeException(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "(unknown error)";
  if (JS_IsObject(exception)) {
    JSValue message = JS_GetPropertyStr(ctx, exception, "message");
    if (!JS_IsException(message) && JS_IsString(message)) {
      const char* raw = JS_ToCString(ctx, message);
      if (raw != nullptr) {
        text = raw;
        JS_FreeCString(ctx, raw);
      }
    }
    if (JS_IsException(message)) JS_GetException(ctx);
    JS_FreeValue(ctx, message);
  } else if (JS_IsString(exception)) {
    const char* raw = JS_ToCString(ctx, exception);
    if (raw != nullptr) {
      text = raw;
      JS_FreeCString(ctx, raw);
    }
  }
  JS_FreeValue(ctx, exception);
  return text;
}

/// 一个失败结果的 JSON 文本（与 Router 的 result 信封同形）。
std::string ErrorJson(const char* code, const std::string& message) {
  std::string out = "{\"ok\":false,\"error\":{\"code\":\"";
  out += code;
  out += "\",\"message\":\"";
  for (char c : message) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (static_cast<unsigned char>(c) < 0x20) {
          out += ' ';
        } else {
          out += c;
        }
    }
  }
  out += "\"}}";
  return out;
}

/// 把 JS 值转成 JSON 文本：
///   * 字符串：原样当作 JSON 文本（调用方已经 stringify 过，省一次解析）；
///   * undefined/null：空串（等价于「无参数」）；
///   * 其它：JS_JSONStringify，失败时返回空串并吃掉异常。
bool JsonTextOf(JSContext* ctx, JSValueConst value, std::string* out) {
  out->clear();
  if (JS_IsUndefined(value) || JS_IsNull(value)) return true;
  if (JS_IsString(value)) {
    const char* raw = JS_ToCString(ctx, value);
    if (raw == nullptr) {
      TakeException(ctx);
      return false;
    }
    out->assign(raw);
    JS_FreeCString(ctx, raw);
    return true;
  }
  JSValue json = JS_JSONStringify(ctx, value, JS_UNDEFINED, JS_UNDEFINED);
  if (JS_IsException(json) || JS_IsUndefined(json)) {
    if (JS_IsException(json)) TakeException(ctx);
    JS_FreeValue(ctx, json);
    return false;
  }
  const char* raw = JS_ToCString(ctx, json);
  JS_FreeValue(ctx, json);
  if (raw == nullptr) {
    TakeException(ctx);
    return false;
  }
  out->assign(raw);
  JS_FreeCString(ctx, raw);
  return true;
}

JSValue MakeString(JSContext* ctx, std::string text) {
  return JS_NewStringLen(ctx, text.data(), text.size());
}

/// bridge.available(): boolean
JSValue BridgeAvailable(JSContext* ctx, JSValueConst /*this_val*/, int /*argc*/,
                        JSValueConst* /*argv*/) {
  return JS_NewBool(ctx, HasDataProvider() ? 1 : 0);
}

/// bridge.invoke(method, args): string
///
/// method 必须是字符串；args 可以是 JSON 文本、对象或省略。
/// 返回结果 JSON 文本（永远是合法 JSON，不会抛异常）。
JSValue BridgeInvoke(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                     JSValueConst* argv) {
  if (argc < 1 || !JS_IsString(argv[0])) {
    return MakeString(ctx, ErrorJson("arguments-invalid",
                                     "invoke(method, args): method must be a string"));
  }
  const char* raw_method = JS_ToCString(ctx, argv[0]);
  if (raw_method == nullptr) {
    TakeException(ctx);
    return MakeString(ctx, ErrorJson("arguments-invalid", "method is not convertible"));
  }
  std::string method(raw_method);
  JS_FreeCString(ctx, raw_method);
  if (method.empty()) {
    return MakeString(ctx, ErrorJson("arguments-invalid", "method must not be empty"));
  }

  std::string args_json;
  if (argc >= 2 && !JsonTextOf(ctx, argv[1], &args_json)) {
    return MakeString(ctx, ErrorJson("arguments-invalid",
                                     "invoke(" + method + "): args are not JSON-serializable"));
  }

  const DataProvider provider = GetDataProvider();
  if (!provider.invoke) {
    return MakeString(ctx, ErrorJson("host-bridge-unattached",
                                     "host bridge is not attached; the kernel assembly "
                                     "must call SetDataProvider before plugins load"));
  }
  // 同步调用：Provider 必须在本线程返回（见 data_bridge.h 的线程约定）。
  std::string result = provider.invoke(method, args_json);
  if (result.empty()) result = "null";
  return MakeString(ctx, std::move(result));
}

}  // namespace

void SetDataProvider(DataProvider provider) {
  ProviderSlot() = std::move(provider);
}

DataProvider GetDataProvider() { return ProviderSlot(); }

bool HasDataProvider() { return static_cast<bool>(ProviderSlot().invoke); }

bool InstallHostBridge(JSContext* ctx, std::string* error) {
  if (ctx == nullptr) {
    if (error != nullptr) *error = "InstallHostBridge: null JSContext";
    return false;
  }
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    if (error != nullptr) *error = "InstallHostBridge: " + TakeException(ctx);
    JS_FreeValue(ctx, global);
    return false;
  }
  JSValue bridge = JS_NewObject(ctx);
  if (JS_IsException(bridge)) {
    if (error != nullptr) *error = "InstallHostBridge: " + TakeException(ctx);
    JS_FreeValue(ctx, global);
    return false;
  }
  JS_SetPropertyStr(ctx, bridge, "available",
                    JS_NewCFunction(ctx, &BridgeAvailable, "available", 0));
  JS_SetPropertyStr(ctx, bridge, "invoke",
                    JS_NewCFunction(ctx, &BridgeInvoke, "invoke", 2));
  JS_SetPropertyStr(ctx, bridge, "version", JS_NewInt32(ctx, 1));
  const int rc = JS_SetPropertyStr(ctx, global, "__dshHostBridge", bridge);
  JS_FreeValue(ctx, global);
  if (rc < 0) {
    if (error != nullptr) *error = "InstallHostBridge: " + TakeException(ctx);
    return false;
  }
  return true;
}

}  // namespace dsh::pluginhost