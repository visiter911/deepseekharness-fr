// SPDX-License-Identifier: Apache-2.0
// tools/e2e_goal_probe.cc —— 端到端探针：原版 ui-goal 客户端插件在 QuickJS 里
// 走完「注册 -> apply(ctx) -> 组件渲染 -> 宿主元素树 JSON」整条链路。
//
// 为什么不用 PluginHost 的 Compile/Load：
//   原版 lib/client.js 不是 ES module，而是
//     window.__ModuleLoader__.load({ id, factory: require => { ... } })
//   形式的经典脚本（行为等价于「加载即注册」）。PluginHost::Compile 走的是
//   JS_EVAL_TYPE_MODULE + 要求导出 apply，对这份产物不适用。所以探针自己
//   建一个 JSRuntime/JSContext，装 shims，然后按全局脚本求值，再显式调
//   __dshLoadPlugin + __dshExtendContext + apply(ctx)——每一步都能单独断言。
//
// 用法（NDK 交叉编译，推到模拟器跑；命令行见 tools/build_e2e_goal_probe.ps1）：
//   adb push e2e_goal_probe /data/local/tmp/
//   adb push ui-goal.client.js /data/local/tmp/
//   adb shell /data/local/tmp/e2e_goal_probe /data/local/tmp/ui-goal.client.js
//
// 输出（stdout，逐段）：
//   [1] shims            装了哪些 shim、总字节数
//   [2] bundle           求值结果与注册到的模块 id
//   [3] apply(ctx)       apply 是否抛错；ctx 登记了哪些 slot/effect/locale
//   [4] render           GoalBar 渲染出的宿主元素树 JSON（完整）
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/pluginhost/js.h"
#include "dsh/pluginhost/serialize.h"
#include "shims/install_shims.h"

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

/// 读整个文件；失败返回空串。
std::string ReadFile(const std::string& path) {
  std::FILE* file = std::fopen(path.c_str(), "rb");
  if (file == nullptr) return std::string();
  std::string out;
  char buffer[8192];
  std::size_t got = 0;
  while ((got = std::fread(buffer, 1, sizeof(buffer), file)) > 0) {
    out.append(buffer, got);
  }
  std::fclose(file);
  return out;
}

/// 取异常文本（消费异常）。
std::string TakeException(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "(unknown error)";
  if (JS_IsObject(exception)) {
    JSValue stack = JS_GetPropertyStr(ctx, exception, "stack");
    JSValue message = JS_GetPropertyStr(ctx, exception, "message");
    JSValue name = JS_GetPropertyStr(ctx, exception, "name");
    std::string head;
    const char* raw = JS_IsString(name) ? JS_ToCString(ctx, name) : nullptr;
    if (raw != nullptr) { head = raw; JS_FreeCString(ctx, raw); }
    raw = JS_IsString(message) ? JS_ToCString(ctx, message) : nullptr;
    if (raw != nullptr) {
      if (!head.empty()) head += ": ";
      head += raw;
      JS_FreeCString(ctx, raw);
    }
    if (head.empty()) {
      raw = JS_ToCString(ctx, exception);
      if (raw != nullptr) { head = raw; JS_FreeCString(ctx, raw); }
    }
    text = head;
    if (JS_IsString(stack)) {
      raw = JS_ToCString(ctx, stack);
      if (raw != nullptr) { text += "\n"; text += raw; JS_FreeCString(ctx, raw); }
    }
    JS_FreeValue(ctx, stack);
    JS_FreeValue(ctx, message);
    JS_FreeValue(ctx, name);
  } else if (JS_IsString(exception)) {
    const char* raw = JS_ToCString(ctx, exception);
    if (raw != nullptr) { text = raw; JS_FreeCString(ctx, raw); }
  }
  JS_FreeValue(ctx, exception);
  return text;
}

/// 求值一段全局脚本（返回结果，调用方释放；失败时打印异常并返回 JS_EXCEPTION）。
JSValue Eval(JSContext* ctx, const char* source, std::size_t length, const char* name) {
  JSValue out = JS_Eval(ctx, source, length, name, JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(out)) {
    std::printf("  [JS 异常] %s\n", TakeException(ctx).c_str());
  }
  return out;
}

/// 依次跑完 QuickJS 的微任务（reconciler 的 setState 走 Promise 批量 flush）。
void DrainJobs(JSContext* ctx) {
  for (int i = 0; i < 1000; ++i) {
    JSContext* job_ctx = nullptr;
    if (JS_ExecutePendingJob(JS_GetRuntime(ctx), &job_ctx) <= 0) return;
  }
}

/// 把 JSON 文本写进一个文件（Flutter 侧作为 fixture 读）。
bool WriteFile(const std::string& path, const std::string& text) {
  std::FILE* file = std::fopen(path.c_str(), "wb");
  if (file == nullptr) return false;
  std::fwrite(text.data(), 1, text.size(), file);
  std::fclose(file);
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  const std::string bundle_path =
      argc > 1 ? argv[1] : "/data/local/tmp/ui-goal.client.js";
  const std::string out_path = argc > 2 ? argv[2] : "/data/local/tmp/plugin_tree.json";

  // ---------------------------------------------------------------- [1] shims
  JSRuntime* runtime = JS_NewRuntime();
  JSContext* ctx = JS_NewContext(runtime);
  if (ctx == nullptr) {
    std::printf("JS_NewContext failed\n");
    return 1;
  }
  JS_SetContextOpaque(ctx, nullptr);
  const bool shims_ok = dsh::pluginhost::InstallReactShims(ctx, nullptr);
  std::printf("[1] shims: ok=%d count=%u bytes=%u\n", shims_ok ? 1 : 0,
              dsh::pluginhost::EmbeddedShimNames().size(),
              dsh::pluginhost::EmbeddedShimBytes());
  if (!shims_ok) {
    std::printf("shims 安装失败，终止\n");
    return 1;
  }
  {
    JSValue probe = Eval(ctx, R"JS(
      (function () {
        return { hasRegister: typeof __dshRegister, hasRequire: typeof __dshRequire,
                 hasLoader: typeof __ModuleLoader__, hasReconciler: typeof __dshReconciler,
                 hasCtxCompat: typeof __dshExtendContext, hasUiPrimitives: typeof __dshRequire };
      })()
    )JS", 0, "<probe>");
    if (JS_IsException(probe)) return 1;
    JSValue json = JS_JSONStringify(ctx, probe, JS_UNDEFINED, JS_UNDEFINED);
    const char* text = JS_ToCString(ctx, json);
    std::printf("    全局：%s\n", text == nullptr ? "(null)" : text);
    if (text != nullptr) JS_FreeCString(ctx, text);
    JS_FreeValue(ctx, json);
    JS_FreeValue(ctx, probe);
    (void)dsh::pluginhost::EmbeddedShimNames;
  }

  // ---------------------------------------------------------------- [2] bundle
  const std::string source = ReadFile(bundle_path);
  if (source.empty()) {
    std::printf("[2] 读不到插件产物：%s\n", bundle_path.c_str());
    return 1;
  }
  const std::string kPluginId = "@deepseek-ai/dsh-client-ui-goal";
  JSValue loaded = Eval(ctx, source.data(), source.size(), "ui-goal/client.js");
  if (JS_IsException(loaded)) return 1;
  JS_FreeValue(ctx, loaded);
  {
    const std::string script =
        "JSON.stringify({ ids: __ModuleLoader__.ids(), exports: Object.keys(__dshLoadPlugin('" +
        kPluginId + "')) })";
    JSValue probe = Eval(ctx, script.c_str(), script.size(), "<probe>");
    if (JS_IsException(probe)) return 1;
    const char* text = JS_ToCString(ctx, probe);
    std::printf("[2] bundle 求值 OK，注册信息：%s\n", text == nullptr ? "(null)" : text);
    if (text != nullptr) JS_FreeCString(ctx, text);
    JS_FreeValue(ctx, probe);
  }

  // ------------------------------------------------------------- [3] apply(ctx)
  // 造一个与 context.cc 注入的 ctx 同形的对象（log/endpoint/settings/on），
  // 用 ctx-compat.js 扩成原版 cordis ctx，然后调 apply。
  const std::string apply_script = R"JS(
    (function (pluginId) {
      globalThis.__probeLogs = [];
      globalThis.__probeEndpoints = [];
      globalThis.__probeSettings = [];
      globalThis.__probeEvents = [];
      var ctx = {
        log: function () {
          var parts = [];
          for (var i = 0; i < arguments.length; i++) parts.push(String(arguments[i]));
          __probeLogs.push(parts.join(' '));
        },
        endpoint: function (path, handler) { __probeEndpoints.push(path); },
        settings: function (obj) { __probeSettings.push(obj && obj.ns); },
        on: function (name, handler) { __probeEvents.push(name); },
      };
      var out = { applyError: null, applyReturned: null };
      try {
        __dshExtendContext(ctx, 'ui-goal');
        var mod = __dshLoadPlugin(pluginId);
        if (typeof mod.apply !== 'function') throw new Error('模块没有导出 apply');
        var ret = mod.apply(ctx);
        out.applyReturned = ret === undefined ? 'undefined' : Object.prototype.toString.call(ret);
      } catch (error) {
        out.applyError = (error && error.stack) ? error.stack : String(error);
      }
      out.report = __dshCtxReport('ui-goal');
      out.logs = __probeLogs;
      out.endpoints = __probeEndpoints;
      out.settings = __probeSettings;
      out.events = __probeEvents;
      return out;
    })(PLUGIN_ID)
  )JS";
  std::string script = apply_script;
  const std::string placeholder = "PLUGIN_ID";
  const std::size_t at = script.find(placeholder);
  if (at != std::string::npos) script.replace(at, placeholder.size(), "'" + kPluginId + "'");
  JSValue applied = Eval(ctx, script.c_str(), script.size(), "<apply>");
  if (JS_IsException(applied)) return 1;
  {
    JSValue json = JS_JSONStringify(ctx, applied, JS_UNDEFINED, JS_UNDEFINED);
    const char* text = JS_ToCString(ctx, json);
    std::printf("[3] apply(ctx) 结果：\n%s\n", text == nullptr ? "(null)" : text);
    if (text != nullptr) JS_FreeCString(ctx, text);
    JS_FreeValue(ctx, json);
  }
  DrainJobs(ctx);

  // ---------------------------------------------------------------- [4] render
  // 渲染 GoalBar：goal 对象用内核 goals/get 的真实形状
  // （{id, revision, objective, phase, activation...}），t 取插件自己注册的
  // zh 字典（locale.register 已经把 zh/en/... 塞进 ctx 登记表）。
  const std::string render_script = R"JS(
    (function (pluginId) {
      var out = { error: null, tree: null };
      try {
        var mod = __dshLoadPlugin(pluginId);
        var GoalBar = mod.GoalBar;
        if (typeof GoalBar !== 'function') throw new Error('GoalBar 没有导出');
        var dict = (__dshCtxRegistry['ui-goal'].locales['goal'] || {}).zh || {};
        var t = function (key) { return dict[key] === undefined ? key : dict[key]; };
        var props = {
          goal: { id: 'goal-1', revision: 3, objective: '把 ui-goal 插件跑起来并渲染到 Flutter', phase: 'active' },
          activation: 'armed',
          t: t,
          onEdit: function () { return Promise.resolve({ ok: true }); },
          onPause: function () { return Promise.resolve({ ok: true }); },
          onResume: function () { return Promise.resolve({ ok: true }); },
          onClear: function () { return Promise.resolve({ ok: true }); },
        };
        var React = __dshRequire('react');
        var element = React.createElement(mod.GoalBar, props);
        var root = __dshReconciler.createRoot({ kind: 'probe-container' });
        root.render(element);
        __dshReconciler.flushSync();
        out.tree = root.toJSON();
      } catch (error) {
        out.error = (error && error.stack) ? error.stack : String(error);
      }
      return out;
    })(PLUGIN_ID)
  )JS";
  script = render_script;
  std::size_t pos = script.find(placeholder);
  if (pos != std::string::npos) script.replace(pos, placeholder.size(), "'" + kPluginId + "'");
  JSValue rendered = Eval(ctx, script.c_str(), script.size(), "<render>");
  if (JS_IsException(rendered)) return 1;
  DrainJobs(ctx);

  // rendered 是 {error, tree}；先看 error，再把 tree 序列化成宿主树 JSON。
  JSValue err = JS_GetPropertyStr(ctx, rendered, "error");
  if (JS_IsString(err)) {
    const char* text = JS_ToCString(ctx, err);
    std::printf("[4] 渲染抛错：%s\n", text == nullptr ? "(null)" : text);
    if (text != nullptr) JS_FreeCString(ctx, text);
  }
  JS_FreeValue(ctx, err);

  JSValue tree = JS_GetPropertyStr(ctx, rendered, "tree");
  if (JS_IsException(tree) || JS_IsUndefined(tree)) {
    std::printf("[4] 没有宿主树（tree=undefined）\n");
    return 1;
  }
  // SerializeElement 吃的是 React 元素；宿主树是 {type, props, children} 的纯数据，
  // 形状一致，所以直接通用序列化即可（#text 也会被原样保留）。
  const Json host_tree = dsh::pluginhost::SerializeValue(ctx, tree);
  const std::string pretty = host_tree.dump();
  std::printf("[4] 宿主元素树 JSON（%zu 字节）：\n%s\n", pretty.size(), pretty.c_str());
  if (WriteFile(out_path, pretty)) {
    std::printf("[4] 已写入 %s\n", out_path.c_str());
  }

  // ------------------------------------------------------------- [5] 样式表
  // 原版 bundle 的 meta() 带着每个 CSS Module 的文本（context => "..."）。
  // 宿主（Flutter）要把这些 CSS 落到 assets 里，所以这里一并发出来。
  {
    const std::string script =
        "JSON.stringify((function (id) {"
        "  var meta = typeof __dshEntryMeta === 'function' ? __dshEntryMeta(id) : null;"
        "  if (meta === null || meta === undefined || meta.stylesheets === undefined) return {};"
        "  var out = {};"
        "  for (var key in meta.stylesheets) {"
        "    if (!Object.prototype.hasOwnProperty.call(meta.stylesheets, key)) continue;"
        "    var text = meta.stylesheets[key].text;"
        "    out[key] = typeof text === 'function' ? text({}) : text;"
        "  }"
        "  return out;"
        "})('" + kPluginId + "'))";
    JSValue probe = Eval(ctx, script.c_str(), script.size(), "<meta>");
    if (!JS_IsException(probe)) {
      const char* text = JS_ToCString(ctx, probe);
      std::printf("[5] bundle meta().stylesheets：\n%s\n", text == nullptr ? "(null)" : text);
      if (text != nullptr) {
        // 顺带写一份到 /data/local/tmp/goal_styles.json，方便 adb pull 后落成 assets。
        const std::string styles_path = out_path + ".styles.json";
        if (WriteFile(styles_path, text)) {
          std::printf("[5] 已写入 %s\n", styles_path.c_str());
        }
        JS_FreeCString(ctx, text);
      }
      JS_FreeValue(ctx, probe);
    }
  }

  JS_FreeValue(ctx, tree);
  JS_FreeValue(ctx, rendered);
  JS_FreeValue(ctx, applied);
  dsh::pluginhost::DropFnRegistry(ctx);
  JS_FreeContext(ctx);
  JS_FreeRuntime(runtime);
  std::printf("\ne2e_goal_probe done\n");
  return 0;
}