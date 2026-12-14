// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/render_rpc.cc —— plugin/render 与 plugin/invoke 两个端点。
//
// 为什么单独一个文件：endpoints.cc 只加两行 Register（约束要求不重构它），
// 真正的业务逻辑放这里，和 serialize.cc 同一个模块，方便一起读。
//
// 端点语义（协议细节见 serialize.h 顶部）：
//   plugin/render  扁平参数
//     { pluginId, componentPath, props?, hookValues?, hookDeps?, hookCount? }
//     -> { element, hookCalls, effects, hookCount, hookOverflow }
//   plugin/invoke  扁平参数
//     { pluginId?, fnId, args: [] }
//     -> { value }      // 函数 prop 的返回值（可 JSON 化）
//
// 关键设计：**hooks 状态在 Dart 侧**。
//   内核只做「记录这次遇到了哪些 hook + 把 Dart 传来的槽值还回去」，不做任何
//   状态机；因此内核可以随时重启而不丢 UI 状态。
//
// 线程约定：PluginHost 的 JSRuntime 只能被宿主线程访问。本文件不自己开线程，
//   但 RPC 分发发生在服务线程上，所以装配层必须保证 PluginRender/PluginInvoke
//   与 PluginHost 在同一线程（或自行串行化）——否则 QuickJS 会直接崩。

// 编译归属：本文件实现的是 Engine 的静态成员，必须由 dsh_core_engine 编译
// （它才看得见 dsh/core/engine.h，也才链接得到 Router 所在的 wire 模块）。
// 但文件住在 src/pluginhost/，而 pluginhost 的 CMakeLists 会把同目录的 .cc
// 一并编进 dsh_pluginhost——那样会因为找不到 engine.h 而失败。
// 所以用 DSH_RENDER_RPC_CORE 显式区分：只有 core 目标定义它，pluginhost 目标
// 编到的是一个空翻译单元（合法，不产生重复符号）。
#ifdef DSH_RENDER_RPC_CORE

#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/pluginhost/data_bridge.h"
#include "dsh/pluginhost/host.h"
#include "dsh/pluginhost/serialize.h"
#include "dsh/pluginhost/js.h"
#include "dsh/wire/router.h"

namespace dsh {
namespace {

using pluginhost::HookRecord;
using pluginhost::RenderRuntime;

/// 读异常的文本（消费异常）。
std::string TakeException(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "JS 抛出异常";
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

/// 渲染期间的状态清理（异常路径也要执行，否则全局 hook 残留悬垂记录指针）。
struct RenderScope {
  JSContext* ctx = nullptr;
  ~RenderScope() {
    if (ctx != nullptr) pluginhost::ClearRenderShim(ctx);
  }
};

/// 取全局同名函数（不存在/不是函数返回 JS_UNDEFINED）。
JSValue GlobalFunction(JSContext* ctx, const char* name) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return JS_UNDEFINED;
  }
  JSValue fn = JS_GetPropertyStr(ctx, global, name);
  JS_FreeValue(ctx, global);
  if (JS_IsException(fn)) {
    JS_GetException(ctx);
    return JS_UNDEFINED;
  }
  if (!JS_IsFunction(ctx, fn)) {
    JS_FreeValue(ctx, fn);
    return JS_UNDEFINED;
  }
  return fn;
}

/// 展开会话：通知协调器「这次 plugin/render 的组件树要在 fiber 里就地展开」。
///
/// 为什么需要显式会话：serialize.cc 只有在会话活跃时才把函数组件展开成宿主节点
/// （需要 fiber）；没有会话（探针直接调 SerializeElement）时仍退回 comp:fn:N。
/// 会话还负责渲染收尾：__dshExpandEnd 会卸载本次没出现的 fiber（跑 useEffect
/// 的 cleanup）并执行本次的 effects。
struct ExpandSession {
  JSContext* ctx = nullptr;
  JSValue begin = JS_UNDEFINED;
  JSValue end = JS_UNDEFINED;
  bool opened = false;

  ExpandSession(JSContext* context, const std::string& root_key,
                const std::string& plugin_id)
      : ctx(context) {
    begin = GlobalFunction(ctx, "__dshExpandBegin");
    end = GlobalFunction(ctx, "__dshExpandEnd");
    if (JS_IsUndefined(begin) || JS_IsUndefined(end)) return;
    JSValue argv[2] = {
        JS_NewStringLen(ctx, root_key.data(), root_key.size()),
        JS_NewStringLen(ctx, plugin_id.data(), plugin_id.size()),
    };
    JSValue out = JS_Call(ctx, begin, JS_UNDEFINED, 2, argv);
    JS_FreeValue(ctx, argv[0]);
    JS_FreeValue(ctx, argv[1]);
    if (JS_IsException(out)) {
      JS_GetException(ctx);
      return;
    }
    JS_FreeValue(ctx, out);
    opened = true;
  }

  ~ExpandSession() {
    if (!JS_IsUndefined(begin)) JS_FreeValue(ctx, begin);
    if (!JS_IsUndefined(end)) JS_FreeValue(ctx, end);
  }

  ExpandSession(const ExpandSession&) = delete;
  ExpandSession& operator=(const ExpandSession&) = delete;

  /// 协调器是否可用（可用才会就地展开）。
  bool available() const { return opened; }

  /// 渲染收尾：卸载消失的 fiber + 跑 effects。失败只记录，不影响渲染结果。
  void End() {
    if (!opened) return;
    opened = false;
    JSValue out = JS_Call(ctx, end, JS_UNDEFINED, 0, nullptr);
    if (JS_IsException(out)) {
      JS_GetException(ctx);
      return;
    }
    JS_FreeValue(ctx, out);
  }
};

/// 在序列化结果里找第一个 #error 节点（组件抛异常时 ElementWriter 放进去的）。
bool FindRenderError(const Json& node, std::string* path, std::string* message) {
  if (!node.is_object()) {
    if (node.is_array()) {
      for (const Json& child : node.array()) {
        if (FindRenderError(child, path, message)) return true;
      }
    }
    return false;
  }
  if (node.get_string("type") == "#error") {
    if (const Json* props = node.find("props"); props != nullptr && props->is_object()) {
      *path = props->get_string("path");
      *message = props->get_string("message");
    }
    return true;
  }
  if (const Json* children = node.find("children");
      children != nullptr && children->is_array()) {
    for (const Json& child : children->array()) {
      if (FindRenderError(child, path, message)) return true;
    }
  }
  return false;
}

/// 取当前装配的 JSContext；未装配返回 nullptr。
JSContext* RenderContext() {
  const RenderRuntime runtime = pluginhost::CurrentRenderRuntime();
  if (runtime.context == nullptr) return nullptr;
  return runtime.context(runtime.user);
}

/// 默认组件解析：先问 JS 全局 __dshComponent(pluginId, path)，
/// 再退回 __dshPlugins[pluginId][path]（path 支持 "A.B" 逐层）。
/// 装配层可以用 RenderRuntime.resolve 换成直接查 PluginHost 的导出表。
JSValue DefaultResolve(JSContext* ctx, std::string_view plugin_id,
                       std::string_view component_path, void* /*user*/) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return JS_UNDEFINED;
  }

  JSValue hook_fn = JS_GetPropertyStr(ctx, global, "__dshComponent");
  if (JS_IsException(hook_fn)) {
    JS_GetException(ctx);
    hook_fn = JS_UNDEFINED;
  }
  if (JS_IsFunction(ctx, hook_fn)) {
    JSValue argv[2] = {
        JS_NewStringLen(ctx, plugin_id.data(), plugin_id.size()),
        JS_NewStringLen(ctx, component_path.data(), component_path.size()),
    };
    JSValue out = JS_Call(ctx, hook_fn, global, 2, argv);
    JS_FreeValue(ctx, argv[0]);
    JS_FreeValue(ctx, argv[1]);
    JS_FreeValue(ctx, hook_fn);
    JS_FreeValue(ctx, global);
    if (JS_IsException(out)) {
      JS_GetException(ctx);
      return JS_UNDEFINED;
    }
    return out;
  }
  JS_FreeValue(ctx, hook_fn);

  // 退回导出表：__dshPlugins[pluginId] 上的点路径。
  JSValue plugins = JS_GetPropertyStr(ctx, global, "__dshPlugins");
  if (JS_IsException(plugins) || !JS_IsObject(plugins)) {
    if (JS_IsException(plugins)) JS_GetException(ctx);
    JS_FreeValue(ctx, plugins);
    JS_FreeValue(ctx, global);
    return JS_UNDEFINED;
  }
  JSValue current = JS_GetPropertyStr(ctx, plugins, std::string(plugin_id).c_str());
  JS_FreeValue(ctx, plugins);
  JS_FreeValue(ctx, global);
  if (JS_IsException(current) || !JS_IsObject(current)) {
    if (JS_IsException(current)) JS_GetException(ctx);
    JS_FreeValue(ctx, current);
    return JS_UNDEFINED;
  }
  std::size_t start = 0;
  while (start <= component_path.size()) {
    std::size_t dot = component_path.find('.', start);
    if (dot == std::string_view::npos) dot = component_path.size();
    const std::string segment(component_path.substr(start, dot - start));
    JSValue next = JS_GetPropertyStr(ctx, current, segment.c_str());
    JS_FreeValue(ctx, current);
    current = next;
    if (JS_IsException(current) || !JS_IsObject(current)) break;
    if (dot == component_path.size()) break;
    start = dot + 1;
  }
  if (JS_IsException(current)) {
    JS_GetException(ctx);
    return JS_UNDEFINED;
  }
  return current;
}

}  // namespace

// ---------------------------------------------------------------- plugin/render

Status Engine::PluginRender(const Json& args, Json* value, void* user) {
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/render: 空返回值指针");
  }
  // 线程安全：本函数全程在 QuickJS 上跑（取 context、装 shim、调组件、序列化），
  // 而 PluginHost 不是线程安全的（见 host.h）。所以第一件事就是拿 plugin_mu_，
  // 让所有渲染/回调/载入请求在宿主上串行。锁的生命周期 = 整个函数体。
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/render: user 为空");
  }
  std::lock_guard<std::mutex> lock(engine->plugin_mutex());
  // 数据桥的 Provider 只在第一次用到时装配（幂等）。为什么不放在 Engine::Start：
  // engine.cc 不允许改；而插件的数据调用只可能发生在 load/apply/render 这几步，
  // 这里正好是它们的共同入口。指针是 &engine->router_，Engine 析构即失效，
  // 所以 provider 只应在这把锁内使用（render/invoke/load 都持有它）。
  if (!pluginhost::HasDataProvider()) {
    pluginhost::SetDataProvider(pluginhost::MakeRouterDataProvider(&engine->router_));
  }
  const std::string plugin_id = args.get_string("pluginId");
  const std::string component_path = args.get_string("componentPath");
  if (component_path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/render: componentPath 不能为空");
  }

  // 用**插件自己的 context**，而不是宿主的服务 context。
  //
  // 为什么：每个插件一个 JSContext（host.h 的约定，卸载靠销毁 context 释放模块）。
  // 插件的组件、shim 注册表、ctx 对象全在那个 context 里；服务 context 是不
  // 承载插件模块的干净环境。以前这里一律用服务 context，于是
  // __dshComponent(pluginId, path) 只能看到服务 context 里的东西 —— 所有原版
  // 插件都渲染不出来（"找不到组件"），而 apply 明明是成功的。
  JSContext* ctx = nullptr;
  if (engine->plugin_host() != nullptr) {
    ctx = engine->plugin_host()->PluginContext(plugin_id);
  }
  if (ctx == nullptr) ctx = RenderContext();
  if (ctx == nullptr) {
    return Status::Error(
        ErrorCode::kUnsupported,
        "plugin/render: 插件宿主还没装配（没有 JSContext）；"
        "需要 Assembly 层调用 pluginhost::AttachRenderRuntime");
  }

  // 栈顶刷新：JSRuntime 可能在别的线程创建（见 host.cc PrepareContext 的说明），
  // 而 QuickJS 的栈上界是「创建时的栈顶 - stack_size」。不刷新的话，来自
  // 服务线程的渲染会因为地址差异被误判成 "stack overflow"。
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  // 0) 确保这个 ctx 装过 JS 侧 React 运行时（插件运行在独立 context 里）。
  //    prepare 是幂等的：装过就什么都不做。装不上就直接报错——否则后面的
  //    “找不到组件”会把真正的原因（shim 没装）盖掉。
  //
  // 但**只能装一次**：InstallShims 不是幂等的，它会把同一批脚本再跑一遍，
  // 后一次覆盖前一次的全局绑定（loader 的模块注册表被重建）。插件 context
  // 在 PrepareContext 里已经装过，这里再装就会把插件自己登记的模块全部擦掉，
  // 于是 __dshComponent 找不到任何导出（实测：GoalBar 也报"找不到组件"）。
  // 判据用 __ModuleLoader__ 是否存在 —— 它是 loader.js 的产物，装过就在。
  {
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue loader_obj = JS_GetPropertyStr(ctx, global, "__ModuleLoader__");
    const bool already = !JS_IsException(loader_obj) && JS_IsObject(loader_obj);
    if (JS_IsException(loader_obj)) JS_GetException(ctx);
    JS_FreeValue(ctx, loader_obj);
    JS_FreeValue(ctx, global);
    const RenderRuntime runtime = pluginhost::CurrentRenderRuntime();
    if (!already && runtime.prepare != nullptr) {
      std::string prepare_error;
      if (!runtime.prepare(ctx, &prepare_error)) {
        return Status::Error(ErrorCode::kGatewayInternal,
                             "plugin/render: 安装 React shim 失败: " + prepare_error);
      }
    }
  }

  // 1) 收集 Dart 侧传来的 hook 槽状态。
  HookRecord record;
  if (const Json* hooks = args.find("hookValues"); hooks != nullptr && hooks->is_array()) {
    record.hook_values = hooks->array();
  }
  if (const Json* deps = args.find("hookDeps"); deps != nullptr && deps->is_array()) {
    record.hook_deps = deps->array();
  }
  if (const Json* ready = args.find("hookReady"); ready != nullptr && ready->is_array()) {
    record.hook_ready = ready->array();
  }
  record.hook_count = static_cast<int>(args.get_int64("hookCount", 0));

  RenderScope scope{ctx};

  // 2) 注入记录型 hooks，并补齐 createElement（缺了才补）。
  pluginhost::InstallElementShim(ctx);
  pluginhost::InstallRenderShim(ctx, &record);

  // 3) 解析组件。
  const RenderRuntime runtime = pluginhost::CurrentRenderRuntime();
  pluginhost::ComponentResolver resolve =
      runtime.resolve != nullptr ? runtime.resolve : &DefaultResolve;
  JSValue component = resolve(ctx, plugin_id, component_path, runtime.user);
  if (JS_IsException(component)) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/render: 解析组件失败: " + TakeException(ctx));
  }
  if (!JS_IsFunction(ctx, component)) {
    JS_FreeValue(ctx, component);
    return Status::Error(
        ErrorCode::kNotFound,
        "plugin/render: 找不到组件 \"" + component_path + "\"（pluginId=" +
            plugin_id + "）");
  }

  // 4) 取 props。
  Json props_json;
  if (const Json* props = args.find("props"); props != nullptr && !props->is_null()) {
    props_json = *props;
  } else {
    props_json = Json(JsonObject{});
  }
  JSValue props = pluginhost::JsonToJs(ctx, props_json);
  if (JS_IsException(props)) {
    JS_FreeValue(ctx, component);
    (*value)["hookCalls"] = Json(JsonArray{});
    (*value)["effects"] = Json(JsonArray{});
    pluginhost::SerializeHookCalls(record, value);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/render: props 无法转成 JS: " + TakeException(ctx));
  }

  // 5) 序列化元素树：**顶层组件也走协调器的 fiber**。
  //
  // 为什么不再直接 JS_Call(component)：组件里只要有一个 useState，就需要
  // 一个 fiber 承接它的 hook 槽（react.js 的 requireFiber 读 I.currentFiber）。
  // 以前这里裸调组件，于是直接 render GoalBar 就报
  // "React hook useState() can only be called inside a function component body"。
  // 现在统一造一个 {type, props} 元素交给序列化器，由它调
  // __dshExpandComponent 在 fiber 里执行组件 —— 顶层与嵌套走同一条路径。
  ExpandSession session(ctx, plugin_id + "|" + component_path, plugin_id);
  const bool used_fiber = session.available();
  Json element_json;
  if (session.available()) {
    // 造一个 {type, props} 元素交给序列化器；所有权转给它（下面的 Free 由它做）。
    JSValue element = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, element, "type", component);
    JS_SetPropertyStr(ctx, element, "props", props);
    element_json = pluginhost::SerializeElement(ctx, element);
    JS_FreeValue(ctx, element);
    session.End();
  } else {
    // 协调器缺失（极少见：插件 context 没装 shim）：退回旧的裸调用路径。
    JS_FreeValue(ctx, props);
    JSValue bare_props = pluginhost::JsonToJs(ctx, props_json);
    JSValue call_args[1] = {bare_props};
    JSValue element = JS_Call(ctx, component, JS_UNDEFINED, 1, call_args);
    JS_FreeValue(ctx, bare_props);
    JS_FreeValue(ctx, component);
    if (JS_IsException(element)) {
      (*value)["hookCalls"] = Json(JsonArray{});
      (*value)["effects"] = Json(JsonArray{});
      pluginhost::SerializeHookCalls(record, value);
      return Status::Error(ErrorCode::kGatewayInternal,
                           "plugin/render: 组件抛异常: " + TakeException(ctx));
    }
    element_json = pluginhost::SerializeElement(ctx, element);
    JS_FreeValue(ctx, element);
  }

  // 6) 展开失败（某个组件抛异常）：回明确的错误文本，绝不当成空树糊过去。
  std::string failure_path;
  std::string failure_message;
  if (FindRenderError(element_json, &failure_path, &failure_message)) {
    (*value)["element"] = std::move(element_json);
    (*value)["hookCalls"] = Json(JsonArray{});
    (*value)["effects"] = Json(JsonArray{});
    pluginhost::SerializeHookCalls(record, value);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/render: 组件渲染失败（" +
                             (failure_path.empty() ? std::string("根") : failure_path) +
                             "）: " + failure_message);
  }

  // 组件返回 null 时 element 序列化为 null：给一个空 fragment，客户端不用再判空。
  if (element_json.is_null()) {
    JsonObject empty;
    empty.emplace_back("type", Json(std::string("#fragment")));
    empty.emplace_back("props", Json(JsonObject{}));
    empty.emplace_back("children", Json(JsonArray{}));
    element_json = Json(std::move(empty));
  }
  (*value)["element"] = std::move(element_json);
  pluginhost::SerializeHookCalls(record, value);
  (*value)["pluginId"] = Json(plugin_id);
  (*value)["componentPath"] = Json(component_path);
  // 这次渲染的组件跑在协调器的 fiber 里（fiber 自己持有 hooks 槽），
  // 请求里的 hookValues/hookReady 不再被读取，hookCalls 也因此为空。
  // 客户端看到 hookOwner="fiber" 就知道「槽位在 JS 侧、不用自己推进」。
  if (used_fiber) (*value)["hookOwner"] = Json(std::string("fiber"));
  return Status();
}

// ---------------------------------------------------------------- plugin/invoke

Status Engine::PluginInvoke(const Json& args, Json* value, void* user) {
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/invoke: 空返回值指针");
  }
  // 同 PluginRender：调用 JS 回调必须在宿主线程上，先拿 plugin_mu_ 串行化。
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/invoke: user 为空");
  }
  std::lock_guard<std::mutex> lock(engine->plugin_mutex());
  if (!pluginhost::HasDataProvider()) {
    pluginhost::SetDataProvider(pluginhost::MakeRouterDataProvider(&engine->router_));
  }
  const std::string fn_id = args.get_string("fnId");
  if (fn_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/invoke: fnId 不能为空");
  }
  // 函数表是**每个 JSContext 一张**（FnRegistryFor），而组件在它自己的插件
  // context 里渲染、函数也登记在那个 context 上。所以这里必须按 pluginId 取
  // 同一个 context：用服务 context 查表永远是空的（"回调不在函数表里"），
  // 真机上所有按钮点击因此全都静默失败。
  JSContext* ctx = nullptr;
  const std::string plugin_id = args.get_string("pluginId");
  if (!plugin_id.empty() && engine->plugin_host() != nullptr) {
    ctx = engine->plugin_host()->PluginContext(plugin_id);
  }
  if (ctx == nullptr) ctx = RenderContext();
  if (ctx == nullptr) {
    return Status::Error(
        ErrorCode::kUnsupported,
        "plugin/invoke: 插件宿主还没装配（没有 JSContext）");
  }

  // 同 PluginRender：回调可能在任意服务线程上触发，先刷新栈顶。
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  JSValue fn = pluginhost::FnRegistryFor(ctx).Lookup(ctx, fn_id);
  if (!JS_IsFunction(ctx, fn)) {
    return Status::Error(ErrorCode::kNotFound,
                         "plugin/invoke: 回调 \"" + fn_id +
                             "\" 不在函数表里（可能已随上一次渲染释放）");
  }

  // 参数数组 -> JS 数组，逐项转成真正的参数（React 回调常只吃一个）。
  std::vector<JSValue> argv;
  int argc = 0;
  if (const Json* list = args.find("args"); list != nullptr && list->is_array()) {
    for (const Json& item : list->array()) {
      argv.push_back(pluginhost::JsonToJs(ctx, item));
    }
    argc = static_cast<int>(argv.size());
  }

  JSValue result = JS_Call(ctx, fn, JS_UNDEFINED, argc,
                           argv.empty() ? nullptr : argv.data());
  for (JSValue& v : argv) JS_FreeValue(ctx, v);
  if (JS_IsException(result)) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/invoke: 回调抛异常: " + TakeException(ctx));
  }
  (*value)["value"] = pluginhost::SerializeValue(ctx, result);
  (*value)["fnId"] = Json(fn_id);
  JS_FreeValue(ctx, result);
  return Status();
}

// ------------------------------------------------ 插件数据桥的 Router 提供方

namespace pluginhost {

DataProvider MakeRouterDataProvider(dsh::Router* router) {
  if (router == nullptr) return DataProvider{};
  return DataProvider{
      [router](const std::string& method, const std::string& args_json) -> std::string {
        // 与 HTTP 层同一个入口：信封 -> Router::Dispatch -> result。
        // 参数形状（request/_request/扁平）由 Router 自己校验，插件侧不必知道。
        Json request(JsonObject{});
        request["type"] = Json(std::string("client-request"));
        request["rpcId"] = Json(std::string("plugin-bridge"));
        request["method"] = Json(method);
        if (!args_json.empty()) {
          Json parsed;
          if (!Json::Parse(args_json, &parsed).ok()) {
            return std::string(
                "{\"ok\":false,\"error\":{\"code\":\"arguments-invalid\","
                "\"message\":\"bridge args are not valid JSON\"}}");
          }
          Json payload(JsonObject{});
          payload["args"] = std::move(parsed);
          request["payload"] = std::move(payload);
        }
        Json response;
        const Status status = router->Dispatch(request, &response);
        (void)status;  // 失败时 response 的 result 里已有完整 error
        const Json* result = response.find("result");
        return result != nullptr ? result->dump() : std::string("null");
      }};
}

}  // namespace pluginhost

}  // namespace dsh

#endif  // DSH_RENDER_RPC_CORE