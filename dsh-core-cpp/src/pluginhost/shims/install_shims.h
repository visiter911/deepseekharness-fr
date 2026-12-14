// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/install_shims.h —— 把内嵌的 React shim 装进一个 JSContext。
//
// 只有头文件，不引入新的编译单元：宿主（PluginHost / 探针 / 将来的 shims.cc）
// 只要 include 它并链接 quickjs 就能用。原因：
//   * shim 是纯文本 + 一段固定顺序的 eval，没有任何状态要跨 TU 共享；
//   * 头文件化后，谁需要谁 include，不会因为在 pluginhost 的 CMakeLists 里
//     多加一个 .cc 而和其它 agent 的改动冲突。
//
// 依赖生成的 shims_embedded.h（见 embed_shims.cmake）。
#pragma once

#include <cstdio>
#include <string>
#include <vector>

#include "shims_embedded.h"

#include "quickjs.h"

namespace dsh::pluginhost::shims {

/// 引导结果：失败时 error 里是带 shim 文件名的异常文本。
struct InstallResult {
  bool ok = false;
  unsigned int count = 0;
  std::string error;
};

namespace detail {

inline std::string ShimExceptionText(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "(unknown error)";
  if (JS_IsObject(exception)) {
    JSValue message = JS_GetPropertyStr(ctx, exception, "message");
    if (JS_IsString(message)) {
      const char* raw = JS_ToCString(ctx, message);
      if (raw != nullptr) {
        text = raw;
        JS_FreeCString(ctx, raw);
      }
    }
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

/// 求值一段全局脚本。
inline bool EvalShim(JSContext* ctx, const char* code, unsigned int size,
                     const char* name, std::string* error) {
  JSValue result = JS_Eval(ctx, code, size, name, JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(result)) {
    if (error != nullptr) {
      *error = std::string(name) + ": " + ShimExceptionText(ctx);
    }
    return false;
  }
  JS_FreeValue(ctx, result);
  return true;
}

}  // namespace detail

/// 依次求值全部内嵌 shim（顺序由 kShimSources 决定，loader/_internal 在前）。
///
/// 幂等性：重复调用会把同一批脚本再跑一遍，后一次覆盖前一次的全局绑定
/// （loader 的注册表会被重建）。所以只在 context 引导阶段调用一次。
inline InstallResult InstallShims(JSContext* ctx) {
  InstallResult out;
  if (ctx == nullptr) {
    out.error = "InstallShims: null JSContext";
    return out;
  }
  for (unsigned int i = 0; i < embedded::kShimSourceCount; ++i) {
    const embedded::ShimSource& shim = embedded::kShimSources[i];
    if (!detail::EvalShim(ctx, shim.code, shim.size, shim.name, &out.error)) {
      return out;
    }
    ++out.count;
  }
  out.ok = true;
  return out;
}

}  // namespace dsh::pluginhost::shims

namespace dsh::pluginhost {

/// 把内嵌的 React 运行时 shim 全部装进 ctx（等价于 shims::InstallShims）。
/// 成功后全局会有：window.__ModuleLoader__ / __dshRegister / __dshRequire /
/// __dshReact / __dshJsxRuntime / __dshReconciler / __dshReactDOM。
/// 失败时 error 里带 "文件名: 异常文本"。
///
/// 定义在 src/pluginhost/shims.cc（非内联，避免每个 TU 各存一份）。
bool InstallReactShims(JSContext* ctx, std::string* error);

/// @returns 内嵌 shim 的相对路径清单（诊断用）。
std::vector<std::string> EmbeddedShimNames();

/// @returns 内嵌 shim 的源码总字节数。
unsigned int EmbeddedShimBytes();

}  // namespace dsh::pluginhost