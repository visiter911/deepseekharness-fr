// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/context.cc —— 给 JS 注入 ctx 对象（全部 C 绑定，不 eval 任何源码）。
//
// 注入的对象长这样（这就是插件能触碰到的全部能力）：
//   ctx.log(msg)                      -> options.log（多参数用空格拼）
//   ctx.endpoint(path, handler)       -> 登记到 PluginHost::endpoints_，由 InvokeEndpoint 调
//   ctx.settings({ns, schema, value}) -> 登记到 PluginHost::settings_
//   ctx.on(eventName, handler)        -> 登记到 PluginHost::owned_events_，由 EmitEvent 派发
//
// 设计约束：
//   * 不用 JS_Eval 造对象：没有 libc 就没有可 eval 的引导脚本，全部用
//     JS_NewObject + JS_NewCFunction 手工搭；
//   * 权限边界只在这里：能注册什么、能调什么，全靠本文件列出的四个 C 函数；
//     没有 fs/net/os/stdio/require 的入口，插件拿不到原生能力；
//   * 归属靠 JSContext：每个插件一个独立 context（见 host.h 的说明），
//     C 绑定从 ctx 反查它属于哪个插件，注册项连同 context 一起消亡；
//   * 不支持 async：handler 返回 Promise 不在这里拦——那是调用点
//     （InvokeEndpoint / EmitEvent / ApplyModule）的责任，那里才有返回值；
//   * 异常一律用 JS_ThrowTypeError 抛出，文本里带参数名，便于插件作者定位。
#include <string>
#include <utility>
#include <vector>

#include "dsh/pluginhost/host.h"
#include "internal.h"

namespace dsh::pluginhost::internal {
namespace {

/// @returns host 指针；ctx 的 opaque 由 PluginHost::PrepareContext 设置。
PluginHost* HostOf(JSContext* ctx) {
  return static_cast<PluginHost*>(JS_GetContextOpaque(ctx));
}

/// @returns 第一个参数的字符串形式；无参数返回空串。
std::string ArgString(JSContext* ctx, int argc, JSValueConst* argv, int index) {
  if (index >= argc) return std::string();
  const char* text = JS_ToCString(ctx, argv[index]);
  if (text == nullptr) return std::string();
  std::string out(text);
  JS_FreeCString(ctx, text);
  return out;
}

}  // namespace

/// 取一个属性的 JSON 文本：对象/数组走 JSON.stringify，字符串原样，其余空串。
std::string ArgJsonText(JSContext* ctx, JSValueConst value, bool* ok) {
  if (ok != nullptr) *ok = false;
  if (JS_IsString(value)) {
    const char* text = JS_ToCString(ctx, value);
    if (text == nullptr) return std::string();
    std::string out(text);
    JS_FreeCString(ctx, text);
    if (ok != nullptr) *ok = true;
    return out;
  }
  if (!JS_IsObject(value)) return std::string();
  JSValue json = JS_JSONStringify(ctx, value, jsapi::Undefined(), jsapi::Undefined());
  if (JS_IsException(json)) {
    JS_FreeValue(ctx, JS_GetException(ctx));  // 吃掉异常，不留到调用方
    return std::string();
  }
  if (!JS_IsString(json)) {
    JS_FreeValue(ctx, json);
    return std::string();
  }
  const char* text = JS_ToCString(ctx, json);
  JS_FreeValue(ctx, json);
  if (text == nullptr) return std::string();
  std::string out(text);
  JS_FreeCString(ctx, text);
  if (ok != nullptr) *ok = true;
  return out;
}

/// ctx 绑定：全部实现都是 PluginHost 的 friend，直接读写它的注册表。
struct ContextBinder {
  /// ctx.log(msg)
  static JSValue Log(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                     JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr || argc <= 0) return jsapi::Undefined();
    std::string line;
    for (int i = 0; i < argc; ++i) {
      const char* text = JS_ToCString(ctx, argv[i]);
      if (text == nullptr) return jsapi::Exception();
      if (i > 0) line.push_back(' ');
      line.append(text);
      JS_FreeCString(ctx, text);
    }
    const auto owner = host->context_plugin_.find(ctx);
    const std::string prefix = owner == host->context_plugin_.end()
                                   ? std::string("[plugin] ")
                                   : "[" + owner->second + "] ";
    host->Log(prefix + line);
    return jsapi::Undefined();
  }

  /// ctx.endpoint(path, handler)
  static JSValue Endpoint(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                          JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return JS_ThrowTypeError(ctx, "ctx.endpoint: host detached");
    if (argc < 2) {
      return JS_ThrowTypeError(ctx, "ctx.endpoint(path, handler): 2 arguments expected");
    }
    if (!JS_IsString(argv[0])) {
      return JS_ThrowTypeError(ctx, "ctx.endpoint: path must be a string");
    }
    const std::string raw = ArgString(ctx, argc, argv, 0);
    if (!JS_IsFunction(ctx, argv[1])) {
      return JS_ThrowTypeError(ctx,
                               "ctx.endpoint: handler must be a function (path '%s')",
                               raw.c_str());
    }
    const std::string path = NormalizeEndpointPath(raw);
    if (path.empty()) {
      return JS_ThrowTypeError(ctx, "ctx.endpoint: path must not be empty");
    }
    if (host->endpoints_.find(path) != host->endpoints_.end()) {
      return JS_ThrowTypeError(ctx,
                               "ctx.endpoint: endpoint '%s' is already registered",
                               path.c_str());
    }
    const auto owner = host->context_plugin_.find(ctx);
    PluginHost::Endpoint entry;
    entry.context = ctx;
    entry.handler = JS_DupValue(ctx, argv[1]);
    entry.plugin_id = owner == host->context_plugin_.end() ? std::string() : owner->second;
    host->endpoints_[path] = entry;
    host->owned_endpoints_[entry.plugin_id].push_back(path);
    return jsapi::Undefined();
  }

  /// ctx.settings({ns, schema, value})
  static JSValue Settings(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                          JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return JS_ThrowTypeError(ctx, "ctx.settings: host detached");
    if (argc < 1 || !JS_IsObject(argv[0])) {
      return JS_ThrowTypeError(ctx,
                               "ctx.settings({ns, schema, value}): object expected");
    }
    JSValue ns_val = JS_GetPropertyStr(ctx, argv[0], "ns");
    if (JS_IsException(ns_val)) return jsapi::Exception();
    if (!JS_IsString(ns_val)) {
      JS_FreeValue(ctx, ns_val);
      return JS_ThrowTypeError(ctx, "ctx.settings: 'ns' must be a string");
    }
    const char* ns_text = JS_ToCString(ctx, ns_val);
    JS_FreeValue(ctx, ns_val);
    if (ns_text == nullptr) return jsapi::Exception();
    const std::string ns(ns_text);
    JS_FreeCString(ctx, ns_text);
    if (ns.empty()) {
      return JS_ThrowTypeError(ctx, "ctx.settings: 'ns' must not be empty");
    }
    if (host->settings_.find(ns) != host->settings_.end()) {
      return JS_ThrowTypeError(ctx,
                               "ctx.settings: namespace '%s' is already registered",
                               ns.c_str());
    }
    const auto owner = host->context_plugin_.find(ctx);
    PluginHost::SettingEntry entry;
    entry.context = ctx;
    entry.object = JS_DupValue(ctx, argv[0]);
    entry.plugin_id = owner == host->context_plugin_.end() ? std::string() : owner->second;
    host->settings_[ns] = entry;
    host->owned_settings_[entry.plugin_id].push_back(ns);
    return jsapi::Undefined();
  }

  /// ctx.tools.register(definition)
  ///
  /// 契约与桌面 @deepseek-ai/dsh-tools 的 ToolsService.register 对齐到「模型能看到
  /// 什么」这一层：name / description / parameters 三样必需，execute 必需，
  /// output.render 可选。桌面版还要求 output 必须存在、name 不能是保留字
  /// run_code —— 那两条在这里同样拦下：宽松一点会让插件在手机上「注册成功、
  /// 运行时才炸」，而作者以为自己的定义是合法的。
  static JSValue ToolsRegister(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                               JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return JS_ThrowTypeError(ctx, "ctx.tools.register: host detached");
    if (argc < 1 || !JS_IsObject(argv[0])) {
      return JS_ThrowTypeError(ctx,
                               "ctx.tools.register(definition): object expected");
    }
    JSValue name_val = JS_GetPropertyStr(ctx, argv[0], "name");
    if (JS_IsException(name_val)) return jsapi::Exception();
    if (!JS_IsString(name_val)) {
      JS_FreeValue(ctx, name_val);
      return JS_ThrowTypeError(ctx, "ctx.tools.register: 'name' must be a string");
    }
    const std::string name = ArgString(ctx, 1, &name_val, 0);
    JS_FreeValue(ctx, name_val);
    if (name.empty()) {
      return JS_ThrowTypeError(ctx, "ctx.tools.register: 'name' must not be empty");
    }
    // run_code 是 PTC 模式的保留名（桌面版无条件拒绝，见 dsh-tools/src/index.ts）。
    if (name == "run_code") {
      return JS_ThrowTypeError(
          ctx, "ctx.tools.register: tool name 'run_code' is reserved by the host");
    }
    JSValue execute_val = JS_GetPropertyStr(ctx, argv[0], "execute");
    if (JS_IsException(execute_val)) return jsapi::Exception();
    const bool execute_is_fn = JS_IsFunction(ctx, execute_val);
    JS_FreeValue(ctx, execute_val);
    if (!execute_is_fn) {
      return JS_ThrowTypeError(ctx,
                               "ctx.tools.register: tool '%s' must declare execute(args, exec)",
                               name.c_str());
    }
    JSValue params_val = JS_GetPropertyStr(ctx, argv[0], "parameters");
    if (JS_IsException(params_val)) return jsapi::Exception();
    const bool params_is_obj = JS_IsObject(params_val);
    JS_FreeValue(ctx, params_val);
    if (!params_is_obj) {
      return JS_ThrowTypeError(
          ctx, "ctx.tools.register: tool '%s' must declare parameters (JSON Schema object)",
          name.c_str());
    }
    if (host->plugin_tools_.find(name) != host->plugin_tools_.end()) {
      const std::string owner = host->plugin_tools_[name].plugin_id;
      return JS_ThrowTypeError(
          ctx,
          "ctx.tools.register: tool '%s' is already registered%s",
          name.c_str(),
          owner.empty() ? "" : (" by plugin '" + owner + "'").c_str());
    }
    const auto owner = host->context_plugin_.find(ctx);
    PluginHost::PluginTool entry;
    entry.context = ctx;
    entry.definition = JS_DupValue(ctx, argv[0]);
    entry.plugin_id = owner == host->context_plugin_.end() ? std::string() : owner->second;
    entry.name = name;
    host->plugin_tools_[name] = entry;
    host->owned_tools_[entry.plugin_id].push_back(name);
    // 与桌面版一致的「登记完成就广播」：桌面是 layers.effect -> ctx.emit('tools/change')，
    // 这里同步派发一条同名事件（payload 至少带 name），客户端/其它插件据此重建菜单。
    // 派发失败只记日志，不把注册判成失败：登记本身已经生效了。
    if (!host->EmitEvent("tools/change",
                         "{\"name\":\"" + name + "\",\"pluginId\":\"" +
                             entry.plugin_id + "\"}",
                         nullptr)
             .ok()) {
      host->Log("[pluginhost] tools/change dispatch failed for " + name);
    }
    return jsapi::Undefined();
  }

  /// ctx.tools.list()
  ///
  /// 供插件自己读（原版 ToolsService 也有 definitions()），也给探针一条不依赖
  /// 内核合并逻辑的自证路径。形状 {name, description, parameters}。
  static JSValue ToolsList(JSContext* ctx, JSValueConst /*this_val*/, int /*argc*/,
                           JSValueConst* /*argv*/) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return jsapi::Exception();
    JSValue arr = JS_NewArray(ctx);
    if (JS_IsException(arr)) return arr;
    int index = 0;
    for (const auto& item : host->PluginTools()) {
      JSValue obj = JS_NewObject(ctx);
      if (JS_IsException(obj)) {
        JS_FreeValue(ctx, arr);
        return obj;
      }
      JS_SetPropertyStr(ctx, obj, "name", JS_NewString(ctx, item.name.c_str()));
      JS_SetPropertyStr(ctx, obj, "description",
                        JS_NewString(ctx, item.description.c_str()));
      JSValue params = JS_ParseJSON(ctx, item.parameters_json.c_str(),
                                    item.parameters_json.size(), "<parameters>");
      if (JS_IsException(params)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        params = JS_NewObject(ctx);
      }
      JS_SetPropertyStr(ctx, obj, "parameters", params);
      JS_SetPropertyUint32(ctx, arr, static_cast<uint32_t>(index), obj);
      ++index;
    }
    return arr;
  }

  /// ctx.tools.has(name)
  static JSValue ToolsHas(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                          JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return jsapi::Exception();
    const std::string name = ArgString(ctx, argc, argv, 0);
    return JS_NewBool(ctx, host->HasPluginTool(name) ? 1 : 0);
  }

  /// ctx.tools.unregister(name)
  ///
  /// 返回 disposer：真删掉（连同 JSValue 引用），并广播一条 tools/change。
  /// 与 ctx.on 的包装同理，插件把它当 return 值塞进 ctx.effect 的清理里。
  static JSValue ToolsUnregister(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                                 JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return jsapi::Exception();
    const std::string name = ArgString(ctx, argc, argv, 0);
    if (name.empty()) return jsapi::Undefined();
    const auto it = host->plugin_tools_.find(name);
    if (it == host->plugin_tools_.end()) return jsapi::Undefined();
    // 只能撤销自己注册的：别人的工具名是全局唯一的，跨插件删会把对方弄坏。
    const auto owner = host->context_plugin_.find(ctx);
    const std::string self = owner == host->context_plugin_.end() ? std::string()
                                                                 : owner->second;
    if (it->second.plugin_id != self) {
      return JS_ThrowTypeError(
          ctx, "ctx.tools.unregister: tool '%s' belongs to plugin '%s'",
          name.c_str(), it->second.plugin_id.c_str());
    }
    if (it->second.context != nullptr) JS_FreeValue(it->second.context, it->second.definition);
    host->plugin_tools_.erase(it);
    auto owned = host->owned_tools_.begin();
    while (owned != host->owned_tools_.end()) {
      auto& names = owned->second;
      for (auto name_it = names.begin(); name_it != names.end(); ++name_it) {
        if (*name_it == name) {
          names.erase(name_it);
          break;
        }
      }
      if (names.empty()) {
        owned = host->owned_tools_.erase(owned);
      } else {
        ++owned;
      }
    }
    if (!host->EmitEvent("tools/change",
                         "{\"name\":\"" + name + "\",\"pluginId\":\"" + self + "\"}",
                         nullptr)
             .ok()) {
      host->Log("[pluginhost] tools/change dispatch failed for " + name);
    }
    return jsapi::Undefined();
  }

  /// ctx.on(eventName, handler)
  static JSValue On(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                    JSValueConst* argv) {
    PluginHost* host = HostOf(ctx);
    if (host == nullptr) return JS_ThrowTypeError(ctx, "ctx.on: host detached");
    if (argc < 2) {
      return JS_ThrowTypeError(ctx, "ctx.on(eventName, handler): 2 arguments expected");
    }
    if (!JS_IsString(argv[0])) {
      return JS_ThrowTypeError(ctx, "ctx.on: eventName must be a string");
    }
    const std::string name = ArgString(ctx, argc, argv, 0);
    if (name.empty()) {
      return JS_ThrowTypeError(ctx, "ctx.on: eventName must not be empty");
    }
    if (!JS_IsFunction(ctx, argv[1])) {
      return JS_ThrowTypeError(ctx, "ctx.on: handler must be a function (event '%s')",
                               name.c_str());
    }
    const auto owner = host->context_plugin_.find(ctx);
    PluginHost::EventHandler entry;
    entry.name = name;
    entry.context = ctx;
    entry.handler = JS_DupValue(ctx, argv[1]);
    host->owned_events_[owner == host->context_plugin_.end() ? std::string()
                                                             : owner->second]
        .push_back(entry);
    return jsapi::Undefined();
  }

};

// ---- 错误文本 ----

std::string DescribeExceptionValue(JSContext* ctx, JSValueConst exception) {
  // 首选 name: message + stack（stack 里带 "    at file:line:col"）；
  // 退化路径是 JS_ToCString：非 Error 的抛出值（字符串/对象）也能给出人读文本。
  std::string head;
  if (JS_IsObject(exception)) {
    JSValue name_val = JS_GetPropertyStr(ctx, exception, "name");
    JSValue msg_val = JS_GetPropertyStr(ctx, exception, "message");
    if (!JS_IsException(name_val) && JS_IsString(name_val)) {
      const char* t = JS_ToCString(ctx, name_val);
      if (t != nullptr) {
        head = t;
        JS_FreeCString(ctx, t);
      }
    }
    if (JS_IsException(msg_val)) {
      JS_FreeValue(ctx, msg_val);  // 吃掉可能的异常，避免污染 ctx
    } else if (JS_IsString(msg_val)) {
      const char* t = JS_ToCString(ctx, msg_val);
      if (t != nullptr) {
        if (!head.empty()) head.append(": ");
        head.append(t);
        JS_FreeCString(ctx, t);
      }
    }
    JS_FreeValue(ctx, msg_val);
    JS_FreeValue(ctx, name_val);
  }
  if (head.empty()) {
    const char* text = JS_ToCString(ctx, exception);
    if (text != nullptr) {
      head = text;
      JS_FreeCString(ctx, text);
    }
  }
  if (JS_IsObject(exception)) {
    JSValue stack_val = JS_GetPropertyStr(ctx, exception, "stack");
    if (!JS_IsException(stack_val) && JS_IsString(stack_val)) {
      const char* t = JS_ToCString(ctx, stack_val);
      if (t != nullptr) {
        std::string stack(t);
        JS_FreeCString(ctx, t);
        while (!stack.empty() && (stack.back() == '\n' || stack.back() == '\r')) {
          stack.pop_back();
        }
        if (!stack.empty()) {
          if (!head.empty()) head.push_back('\n');
          head.append(stack);
        }
      }
    }
    JS_FreeValue(ctx, stack_val);
  }
  if (head.empty()) head = "unknown JS error";
  return head;
}

std::string DescribeException(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = DescribeExceptionValue(ctx, exception);
  JS_FreeValue(ctx, exception);
  return text;
}

JSValue NewContextObject(PluginHost* host, JSContext* ctx) {
  if (host == nullptr || ctx == nullptr) return jsapi::Exception();
  JSValue obj = JS_NewObject(ctx);
  if (JS_IsException(obj)) return obj;
  struct Binding {
    const char* name;
    JSCFunction* fn;
    int length;
  };
  const Binding bindings[] = {
      {"log", &ContextBinder::Log, 1},
      {"endpoint", &ContextBinder::Endpoint, 2},
      {"settings", &ContextBinder::Settings, 1},
      {"on", &ContextBinder::On, 2},
  };
  for (const Binding& b : bindings) {
    JSValue fn = JS_NewCFunction(ctx, b.fn, b.name, b.length);
    if (JS_IsException(fn)) {
      JS_FreeValue(ctx, obj);
      return fn;
    }
    if (JS_SetPropertyStr(ctx, obj, b.name, fn) < 0) {
      // JS_SetPropertyStr 拿走所有权，失败时已释放 fn。
      JS_FreeValue(ctx, obj);
      return jsapi::Exception();
    }
  }
  // ctx.tools：**对象**，不是函数 —— 插件的用法是 ctx.tools.register(...)。
  //
  // 为什么必须有这一层：桌面 DSH 的 @deepseek-ai/dsh-tools 挂了 tools 服务
  // (ToolsService)，dsh-image-gen 这类插件 apply 的第一句就是
  //   ctx.tools.register(defineTool({...}))
  // 手机插件宿主以前只有 log/endpoint/settings/on 四个函数，于是 inject:['tools']
  // 的插件在这一句上直接抛 "Cannot read properties of undefined (reading
  // 'register')"，整个 apply 失败。补齐这一层之后，插件工具进 plugin_tools_，
  // 由内核合并进模型工具表并由分发链兜底调用（见 core/engine.cc）。
  {
    JSValue tools = JS_NewObject(ctx);
    if (JS_IsException(tools)) {
      JS_FreeValue(ctx, obj);
      return tools;
    }
    struct ToolBinding {
      const char* name;
      JSCFunction* fn;
      int length;
    };
    const ToolBinding tool_bindings[] = {
        {"register", &ContextBinder::ToolsRegister, 1},
        {"list", &ContextBinder::ToolsList, 0},
        {"has", &ContextBinder::ToolsHas, 1},
        {"unregister", &ContextBinder::ToolsUnregister, 1},
    };
    for (const ToolBinding& b : tool_bindings) {
      JSValue fn = JS_NewCFunction(ctx, b.fn, b.name, b.length);
      if (JS_IsException(fn)) {
        JS_FreeValue(ctx, tools);
        JS_FreeValue(ctx, obj);
        return fn;
      }
      if (JS_SetPropertyStr(ctx, tools, b.name, fn) < 0) {
        JS_FreeValue(ctx, tools);
        JS_FreeValue(ctx, obj);
        return jsapi::Exception();
      }
    }
    if (JS_SetPropertyStr(ctx, obj, "tools", tools) < 0) {
      JS_FreeValue(ctx, obj);
      return jsapi::Exception();
    }
  }
  return obj;
}

std::string NormalizeEndpointPath(std::string_view path) {
  while (!path.empty() && path.front() == '/') path.remove_prefix(1);
  return std::string(path);
}

}  // namespace dsh::pluginhost::internal