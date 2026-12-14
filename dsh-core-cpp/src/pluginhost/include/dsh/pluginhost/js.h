// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/include/dsh/pluginhost/js.h —— QuickJS 头文件的 C++ 包装。
//
// quickjs.h 是 C 头：它的 JS_MKVAL/JS_MKPTR 用 C99 复合字面量，内联桩里有
// 未使用参数。本项目用 -Wall -Wextra -Wpedantic 编译，直接 include 会让第三方
// 头把告警喷满构建输出。这里统一压掉，并提供几个 constexpr 友好的构造函数，
// 免得宿主代码里到处写 JS_UNDEFINED 宏（同样会触发 -Wc99-extensions）。
#pragma once

#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wc99-extensions"
#pragma GCC diagnostic ignored "-Wpedantic"
#pragma GCC diagnostic ignored "-Wunused-parameter"
#pragma GCC diagnostic ignored "-Wunused-function"
#endif

#include "quickjs.h"

#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic pop
#endif

namespace dsh::pluginhost::jsapi {

#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wc99-extensions"
#endif

/// @returns JS undefined。
inline JSValue Undefined() { return JS_UNDEFINED; }
/// @returns JS null。
inline JSValue Null() { return JS_NULL; }
/// @returns JS true。
inline JSValue True() { return JS_TRUE; }
/// @returns JS false。
inline JSValue False() { return JS_FALSE; }
/// @returns JS exception 标记值（只该出现在返回值里）。
inline JSValue Exception() { return JS_EXCEPTION; }
/// @returns 带 tag 的指针值（JS_TAG_MODULE 等内部值）。
inline JSValue Ptr(int tag, void* p) { return JS_MKPTR(tag, p); }

#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic pop
#endif

/// @returns 是否是「模块」值（JS_ReadObject 读字节码模块后、求值前的形态）。
inline bool IsModule(JSValueConst v) { return JS_VALUE_GET_TAG(v) == JS_TAG_MODULE; }

/// @returns 是否是函数字节码值（将来若支持脚本包可用）。
inline bool IsFunctionBytecode(JSValueConst v) {
  return JS_VALUE_GET_TAG(v) == JS_TAG_FUNCTION_BYTECODE;
}

/// @returns 是否是 Promise（QuickJS 没有导出 JS_IsPromise，用 JS_PromiseState 判）。
inline bool IsPromise(JSContext* ctx, JSValueConst v) {
  if (!JS_IsObject(v)) return false;
  return static_cast<int>(JS_PromiseState(ctx, v)) >= 0;
}

/// @returns Promise 状态；非 Promise 返回 -1。
inline int PromiseState(JSContext* ctx, JSValueConst v) {
  if (!JS_IsObject(v)) return -1;
  return static_cast<int>(JS_PromiseState(ctx, v));
}

}  // namespace dsh::pluginhost::jsapi
