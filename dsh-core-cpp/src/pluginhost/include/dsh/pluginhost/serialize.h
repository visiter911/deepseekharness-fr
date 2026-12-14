// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/include/dsh/pluginhost/serialize.h —— React 元素树序列化协议。
//
// ============================================================================
// 协议（与 Flutter 侧 lib/react/bridge.dart 一一对应）
// ============================================================================
//
// 关键设计：**hooks 状态留在 Dart 侧**。
//   内核里的 JS 是无状态的、随时可以重启；React 的 hook 槽（useState 的当前值、
//   useEffect 上次的 deps、useRef 的对象、useMemo 的缓存）全部由 Flutter 持有。
//   所以渲染是一次「带状态的渲染请求」：
//
//   Flutter -> 内核  plugin/render
//     {
//       "pluginId": "ui-goal",
//       "componentPath": "GoalBar",     // 要渲染哪个导出组件
//       "props": {...},                 // 父层传下来的 props
//       "hookValues": [ ... ],          // 每个 hook 槽的当前值（Dart 侧持有）
//       "hookReady":  [true, false, ..], // 可选：每个槽是否已经有值（首渲染全 false）
//       "hookDeps":   [ [..], [..] ],   // 可选：每个槽上一次的 deps，用于算 run
//       "hookCount": 3
//     }
//
//   内核 -> Flutter
//     {
//       "element": { "type": "div", "key": null,
//                    "props": { "className": "goal-bar" },
//                    "children": [ { "type": "#text", "props": {"value": "..."} } ] },
//       "hookCalls": [ { "index": 0, "kind": "useState", "initial": 0,
//                        "value": 7, "hasValue": true, "deps": null },
//                      { "index": 1, "kind": "useEffect", "initial": null,
//                        "value": null, "hasValue": true, "deps": [7] } ],
//       "effects":  [ { "index": 1, "run": true, "cleanup": false } ]
//     }
//
//   内核不做状态机：InstallRenderShim 注入的 useState/useEffect/... 只做两件事：
//     1) 记录本次渲染遇到了哪些 hook（顺序即槽位 index）；
//     2) 返回值取自请求里的 hookValues[index]（没有就用 JS 里声明的初值）。
//   Dart 侧拿 hookCalls 对齐槽位长度、拿 effects 决定跑/清理，然后决定下一次
//   请求带什么 hookValues。
//
// 元素的形状（与 lib/react/element.dart 的 ReactElement.fromJson 对齐）：
//   * type 一律是**字符串**：内置标签 "div"/"span"，文本 "#text"，
//     片段 "#fragment"，组件引用 "comp:<id>"；函数型组件取其函数名，
//     取不到就是 "anonymous"。
//   * props 只保留可 JSON 化的值（string/number/bool/null/数组/普通对象）。
//   * 函数型 props 序列化成 {"__fn":"fn:12"}，函数本体留在 FnRegistry 里，
//     由 plugin/invoke 端点按 id 触发（serialize.h 的 FnRegistry）。
//   * children 递归；null / false / undefined 直接跳过。
//   * 循环引用检测：遇到本路径上已出现过的对象，输出 {"__cycle":true} 并中断，
//     绝不递归到栈溢出。
//
// 线程约定：本文件所有函数都操作 QuickJS 的 JSContext，必须与 PluginHost
// 在同一个线程上调用，且不得并发；FnRegistry 也是每 ctx 一张、非线程安全。
#pragma once

#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
// 走 js.h 而不是直接 include quickjs.h：那个头把 quickjs 的 C99 复合字面量
// 与内联桩告警压掉了，本库开着 -Wpedantic，直接 include 会喷满构建输出。
#include "dsh/pluginhost/js.h"

namespace dsh::pluginhost {

class PluginHost;

/// 一次渲染里遇到的单次 hook 调用。
struct HookCall {
  int index = 0;              ///< 槽位序号（0 起，按调用顺序）
  std::string kind;           ///< useState / useEffect / useEffectLayout / useMemo / useRef / useContext / useCallback / useReducer
  dsh::Json initial;          ///< JS 里声明的初值（effect 类为 null）
  dsh::Json value;            ///< 本次实际返回给 JS 的值（来自 hookValues，可能为 null）
  bool has_value = false;
  dsh::Json deps;             ///< deps 数组（没有 deps 的 hook 为 null）
};

/// 一次渲染的 hook 记录（栈上对象，生命周期 = 一次 PluginRender 调用）。
struct HookRecord {
  /// 请求带下来的 hook 槽当前值，按 index 对齐；缺省（越界）表示「没有历史」。
  dsh::JsonArray hook_values;
  /// 可选：每个槽是否已经有值（[true,false,...]）。
  ///
  /// 没有这一段的旧客户端，用「值不是 null」来判断；但 useState 完全可能
  /// 合法地存 null，所以新客户端一律显式给 hookReady，避免把「没初始化」和
  /// 「值是 null」混为一谈（useMemo/useRef 在首渲染要现算，不能吃 null）。
  dsh::JsonArray hook_ready;
  /// 可选：每个槽上一次的 deps（来自上一次渲染的 hookCalls[].deps），
  /// 用来算 effects[].run。缺省时一律按「需要跑」处理。
  dsh::JsonArray hook_deps;
  /// 请求声明的槽数（只用于诊断，不做强制）。
  int hook_count = 0;

  // ---- 输出 ----
  std::vector<HookCall> calls;
  dsh::JsonArray effects;     ///< [{index, run, cleanup}]
  bool overflow = false;      ///< 本次渲染遇到的 hook 比 hook_values 多
  int next_index = 0;         ///< 下一次 hook 调用的槽位号（渲染期间递增）
};

/// 函数型 props 的登记表：id -> 函数对象。
///
/// 生命周期绑在 JSContext 上：runtime 销毁前必须调用 DropFnRegistry(ctx)，
/// 否则表里的 JSValue 会被下一个 runtime 当成有效引用。
class FnRegistry final {
 public:
  FnRegistry() = default;
  ~FnRegistry() = default;

  FnRegistry(const FnRegistry&) = delete;
  FnRegistry& operator=(const FnRegistry&) = delete;

  /// 存一个函数，返回稳定 id（形如 "fn:0"）。已存在同一个函数对象时复用 id。
  std::string Store(JSContext* ctx, JSValueConst fn);

  /// 按 id 取函数（借用值，不要释放）；没有返回 JS_UNDEFINED。
  JSValue Lookup(JSContext* ctx, std::string_view id) const;

  /// 释放并移除一个 id；返回是否命中。
  bool Erase(JSContext* ctx, std::string_view id);

  /// 释放全部函数（ctx 仍然有效时调用）。
  void Clear(JSContext* ctx);

  /// @returns 当前条目数。
  std::size_t size() const noexcept { return fns_.size(); }

  /// @returns 全部 id（便于诊断/自检）。
  std::vector<std::string> ids() const;

 private:
  std::map<std::string, JSValue> fns_;
  std::map<const void*, std::string> by_ptr_;  ///< JS_VALUE_GET_PTR -> id，复用同一函数
  std::int64_t next_id_ = 0;
};

/// 取某个 JSContext 的函数表（进程内每 ctx 一张，单线程使用）。
FnRegistry& FnRegistryFor(JSContext* ctx);

/// 释放并移除某个 JSContext 的函数表（runtime 销毁前调用；未登记则无操作）。
void DropFnRegistry(JSContext* ctx);

/// 递归序列化一个 React 元素。
///
/// @param ctx 宿主 JSContext。
/// @param element JS 侧的元素（对象 / 字符串 / 数字 / 数组 / null）。
/// @returns 元素 JSON；null/false/undefined 返回 null Json（调用方应跳过）。
///          函数型 props 走 FnRegistry，循环引用输出 {"__cycle":true}。
dsh::Json SerializeElement(JSContext* ctx, JSValueConst element);

/// 通用的值序列化（plugin/invoke 的返回值、props 单个值都用它）。
/// 与元素序列化共用「函数 -> {"__fn":id}」与循环引用规则。
dsh::Json SerializeValue(JSContext* ctx, JSValueConst value);

/// 把一次渲染的记录转成响应里的两段：
///   value->["hookCalls"] = [...]
///   value->["effects"]   = [...]
void SerializeHookCalls(const HookRecord& record, dsh::Json* value);

/// 往 JS 里注入记录型的 hook 实现（useState/useEffect/useLayoutEffect/useMemo/
/// useRef/useContext/useCallback/useReducer）。
///
/// 只记录调用并从 record->hook_values 取值，**不做**真实状态机；
/// record 必须活到本次渲染结束（InstallRenderShim 之后、JS_Call 之前安装）。
/// 同一次渲染重复调用是幂等的（覆盖全局函数与活跃记录指针）。
void InstallRenderShim(JSContext* ctx, HookRecord* record);

/// 解除 InstallRenderShim 的活跃记录（渲染结束后调用，避免悬垂指针）。
void ClearRenderShim(JSContext* ctx);

/// 可选的元素工厂：往全局装一个最小 React.createElement（cx/h），
/// 让没有自带 React shim 的插件也能构造元素树。
/// 只补齐缺失的全局名，不覆盖宿主已经装好的实现。
void InstallElementShim(JSContext* ctx);

/// Json -> JSValue（新建值，调用方负责释放）。
JSValue JsonToJs(JSContext* ctx, const dsh::Json& value);

/// 组件解析入口：渲染时按 (pluginId, componentPath) 拿到组件函数。
///
/// 默认实现调用 JS 全局函数 __dshComponent(pluginId, componentPath)，
/// 由宿主的模块引导脚本注册；装配层可以换成直接查 PluginHost 的导出表。
using ComponentResolver =
    JSValue (*)(JSContext* ctx, std::string_view plugin_id,
                std::string_view component_path, void* user);

/// 渲染运行时：PluginRender / PluginInvoke 通过它拿到 JSContext 与组件。
struct RenderRuntime {
  JSContext* (*context)(void* user) = nullptr;
  /// 组件解析器；为空时用 DefaultResolve（问 JS 全局 __dshComponent）。
  ComponentResolver resolve = nullptr;
  /// 可选：往 context 里补装 shim（例如 PluginHost 的 InstallReactShims）。
  ///
  /// 为什么需要：插件跑在**每个插件独立**的 JSContext 里（host.h 的约定），
  /// 而渲染 RPC 拿到的 ctx 是宿主给的那个。渲染前必须确保该 ctx 已经装过
  /// JS 侧 React 运行时，否则组件模块根本不存在。
  /// @returns 成功 true；失败时 error 写错误文本。
  bool (*prepare)(JSContext* ctx, std::string* error) = nullptr;
  void* user = nullptr;
};

/// 装配渲染运行时（进程内唯一；传 nullptr 清空）。
/// 典型用法：AttachRenderRuntime({[](void* u){ return static_cast<PluginHost*>(u)->context(); },
///                                nullptr, host});
void AttachRenderRuntime(const RenderRuntime& runtime);

/// 取当前运行时；未装配时 context/resolve 为空。
RenderRuntime CurrentRenderRuntime();

}  // namespace dsh::pluginhost