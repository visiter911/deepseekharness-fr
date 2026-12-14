// SPDX-License-Identifier: Apache-2.0
// tools/qjs_shim_probe.cc —— QuickJS 侧验证：把 shims/*.js 载入真 QuickJS，跑与 Node 同一批用例。
//
// 为什么要有它：
//   Node 侧单测跑在 V8 上，而真宿主是 QuickJS。两者在少数地方不同（没有
//   setTimeout、没有 print、Symbol/Map 实现不同、正则引擎不同），必须用真
//   QuickJS 再跑一遍同一份用例，否则"Node 过了"不等于"宿主能跑"。
//
// 一致性做法：
//   test/cases.js 是唯一一份用例源码，Node 与 QuickJS 都加载它，输出格式逐行一致：
//     CASE <name> ok
//     CASE <name> fail: <detail>
//     SUMMARY total=<n> pass=<n> fail=<n>
//
// 编译（NDK 27，x86_64 模拟器；arm64 同理换 target）：
//   cmake -DSHIM_DIR=<repo>/src/pluginhost/shims \
//         -DSHIM_OUT=<build>/shims/shims_embedded.h \
//         -P <repo>/src/pluginhost/shims/embed_shims.cmake
//   $NDK/toolchains/llvm/prebuilt/windows-x86_64/bin/clang++ \
//     --target=x86_64-linux-android24 --sysroot=$NDK/.../sysroot \
//     -std=c++20 -O2 -fPIE -pie -static-libstdc++ -w \
//     -I third_party/quickjs -I <build>/shims \
//     -o qjs_shim_probe tools/qjs_shim_probe.cc \
//     <build>/third_party/quickjs/libquickjs.a -lm
//
// 它做三件事：
//   1. 按依赖顺序把 shim 逐个 eval 进同一个 global（等价于宿主引导）；
//   2. 跑 test/cases.js 的 runShimCases()，逐条打印，与 Node 输出可比；
//   3. 再跑一段**真实插件形态**的骨架：window.__ModuleLoader__.load({id, factory})
//      + require('react/jsx-runtime') + hooks + 渲染 + 卸载。
#include <cstdio>
#include <cstring>
#include <string>

#include "shims_embedded.h"

#include "quickjs.h"

namespace {

using dsh::pluginhost::shims::embedded::kShimSourceCount;
using dsh::pluginhost::shims::embedded::kShimSources;
using dsh::pluginhost::shims::embedded::ShimSource;

/// 取当前异常的可读文本（消费异常）。
std::string TakeException(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "(unknown)";
  if (JS_IsObject(exception)) {
    JSValue message = JS_GetPropertyStr(ctx, exception, "message");
    JSValue stack = JS_GetPropertyStr(ctx, exception, "stack");
    if (JS_IsString(message)) {
      const char* raw = JS_ToCString(ctx, message);
      if (raw != nullptr) { text = raw; JS_FreeCString(ctx, raw); }
    }
    if (JS_IsString(stack)) {
      const char* raw = JS_ToCString(ctx, stack);
      if (raw != nullptr) { text += "\n"; text += raw; JS_FreeCString(ctx, raw); }
    }
    JS_FreeValue(ctx, message);
    JS_FreeValue(ctx, stack);
  } else if (JS_IsString(exception)) {
    const char* raw = JS_ToCString(ctx, exception);
    if (raw != nullptr) { text = raw; JS_FreeCString(ctx, raw); }
  }
  JS_FreeValue(ctx, exception);
  return text;
}

/// 求值一段全局脚本；失败时打印文件名与异常。
bool EvalGlobal(JSContext* ctx, const char* code, size_t size, const char* name) {
  JSValue result = JS_Eval(ctx, code, size, name, JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(result)) {
    std::fprintf(stderr, "eval %s failed:\n%s\n", name, TakeException(ctx).c_str());
    return false;
  }
  JS_FreeValue(ctx, result);
  return true;
}

/// 求值一段全局脚本并把返回值转成 UTF-8 字符串（失败返回空串）。
std::string EvalToString(JSContext* ctx, const char* code, const char* name) {
  JSValue result = JS_Eval(ctx, code, std::strlen(code), name, JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(result)) {
    std::fprintf(stderr, "eval %s failed:\n%s\n", name, TakeException(ctx).c_str());
    return std::string();
  }
  const char* raw = JS_ToCString(ctx, result);
  std::string text = raw == nullptr ? std::string() : std::string(raw);
  if (raw != nullptr) JS_FreeCString(ctx, raw);
  JS_FreeValue(ctx, result);
  return text;
}

/// 取对象里的字符串字段（失败返回空串）。
std::string PropString(JSContext* ctx, JSValueConst obj, const char* key) {
  JSValue value = JS_GetPropertyStr(ctx, obj, key);
  std::string text;
  if (JS_IsString(value)) {
    const char* raw = JS_ToCString(ctx, value);
    if (raw != nullptr) { text = raw; JS_FreeCString(ctx, raw); }
  }
  JS_FreeValue(ctx, value);
  return text;
}

/// 取对象里的 bool 字段。
bool PropBool(JSContext* ctx, JSValueConst obj, const char* key) {
  JSValue value = JS_GetPropertyStr(ctx, obj, key);
  const bool out = JS_IsBool(value) ? JS_ToBool(ctx, value) == 1 : false;
  JS_FreeValue(ctx, value);
  return out;
}

/// 驱动脚本：跑共享用例集，返回 JSON 字符串（由 C++ 负责打印成固定格式）。
const char* kCasesDriver = R"JS(
JSON.stringify(globalThis.runShimCases({
  React: globalThis.__dshReact,
  JSX: globalThis.__dshJsxRuntime,
  Reconciler: globalThis.__dshReconciler,
  ReactDOM: globalThis.__dshReactDOM,
}))
)JS";

/// 真实插件形态：__ModuleLoader__.load + require + hooks + 渲染 + 卸载。
const char* kPluginProbe = R"JS(
(function () {
  var report = { ok: true, steps: [] };

  // 一份"第三方包"：验证 require('<id>/client') 回退到裸 id。
  globalThis.__dshRegister('@probe/ui-primitives', function (module) {
    module.exports = { Button: function Button() { return null; }, marker: 'prim' };
  });

  // 原版客户端插件 bundle 的最小骨架。
  window.__ModuleLoader__.load({
    id: '@probe/ui-goal',
    factory: function (require) {
      var React = require('react');
      var jsxRuntime = require('react/jsx-runtime');
      var ReactDOM = require('react-dom');
      var clsx = require('clsx');
      var primitives = require('@probe/ui-primitives/client');
      var h = React.createElement;

      function GoalBar(props) {
        var pair = React.useState('idle');
        React.useEffect(function () { pair[1]('active'); }, []);
        return jsxRuntime.jsxs('div', {
          className: clsx('goal-bar', props.dense && 'goal-bar--dense'),
          'data-primitive': primitives.marker,
          children: [
            jsxRuntime.jsx('span', { children: 'goal:' + pair[0] }),
            props.children,
          ],
        });
      }

      return {
        GoalBar: GoalBar,
        App: function App() {
          return h(GoalBar, { dense: true }, h('b', null, 'child'));
        },
        portal: function () {
          return ReactDOM.createPortal(h('div', null, 'menu'), 'overlay');
        },
      };
    },
  });

  report.steps.push('entries=' + globalThis.__dshShimReport().entries.join('|'));

  var App = globalThis.__dshComponent('@probe/ui-goal', 'App');
  report.steps.push('resolve-App=' + (typeof App === 'function'));

  var root = globalThis.__dshReconciler.createRoot({ kind: 'probe' });
  root.render(globalThis.__dshJsxRuntime.jsx(App, {}));
  var tree = root.hostTree;
  report.tree = tree;
  report.steps.push('host-tree=' + JSON.stringify(tree));

  if (!tree || tree.type !== 'div') report.ok = false;
  if (!tree || tree.props.className !== 'goal-bar goal-bar--dense') report.ok = false;
  if (!tree || tree.children.length !== 2) report.ok = false;
  if (!tree || tree.children[0].type !== 'span') report.ok = false;

  // portal：带标记的宿主节点，容器标识原样透传。
  var portalRoot = globalThis.__dshReconciler.createRoot({});
  var portal = globalThis.__dshComponent('@probe/ui-goal', 'portal')();
  portalRoot.render(portal);
  report.portalType = portalRoot.hostTree.type;
  report.portalContainer = portalRoot.hostTree.props.container;
  if (portalRoot.hostTree.type !== '#portal') report.ok = false;
  if (portalRoot.hostTree.props.container !== 'overlay') report.ok = false;

  // 卸载必须能跑完 cleanup 且不抛。
  root.unmount();
  portalRoot.unmount();
  report.steps.push('unmounted=true');

  // 未知模块必须明确报错（而不是静默给 undefined）。
  try {
    globalThis.__dshRequire('zod');
    report.steps.push('unknown-module=no-error');
    report.ok = false;
  } catch (err) {
    report.steps.push('unknown-module=throws');
  }

  return JSON.stringify(report);
})()
)JS";

/// 原版真实插件 bundle（未改一字）在 QuickJS 里的行为：
///   __ModuleLoader__.load -> __dshLoadPlugin -> apply(ctx) -> 渲染。
/// 这段脚本证明 QuickJS 侧同样能吃真实编译产物，而不只是手搓元素。
const char* kFixtureProbe = R"JS(
(function () {
  var report = { ok: true, steps: [] };

  // 最小 ui-primitives：Button 只转发 props。
  globalThis.__dshRegister('@deepseek-ai/dsh-client-ui-primitives', function (module) {
    var h = globalThis.__dshReact.createElement;
    module.exports = {
      Button: function Button(props) { return h('button', { onClick: props.onClick }, props.children); },
    };
  });

  globalThis.__evalFixture();

  var plugin = globalThis.__dshLoadPlugin('@fixture/layout-bottom');
  report.steps.push('plugin-keys=' + Object.keys(plugin).join('|'));
  if (typeof plugin.apply !== 'function') report.ok = false;
  report.steps.push('inject=' + plugin.inject.join('|'));

  var registered = {};
  var ctx = {
    effect: function (fn) { fn(); },
    locale: { register: function () { return {}; } },
    slots: {
      inject: function (name, fn) { fn(); },
      register: function (spec, component) { registered[spec.name] = component; return component; },
    },
  };
  plugin.apply(ctx);
  var Bottom = registered['shell.bottom'];
  report.steps.push('registered=' + Object.keys(registered).join('|'));
  if (typeof Bottom !== 'function') report.ok = false;

  var root = globalThis.__dshReconciler.createRoot({});
  root.render(globalThis.__dshReact.createElement(Bottom, {
    t: function (key) { return key; },
  }));
  var tree = root.hostTree;
  report.tree = tree;
  report.steps.push('host-tree=' + JSON.stringify(tree));
  if (!tree || tree.type !== 'section') report.ok = false;
  if (!tree || tree.props.style.height !== 240) report.ok = false;
  if (!tree || tree.children.length !== 3) report.ok = false;
  if (!tree || tree.children[0].type !== 'input') report.ok = false;

  // 点 grow -> height 360
  tree.children[1].props.onClick();
  globalThis.__dshReconciler.flushSync();
  if (root.hostTree.props.style.height !== 360) report.ok = false;
  report.steps.push('after-grow=' + root.hostTree.props.style.height);

  // 点 collapse -> 组件返回 null，宿主树退化成空 fragment
  root.hostTree.children[2].props.onClick();
  globalThis.__dshReconciler.flushSync();
  if (root.hostTree.type !== '#fragment' || root.hostTree.children.length !== 0) report.ok = false;
  report.steps.push('after-collapse=' + root.hostTree.type);

  return JSON.stringify(report);
})()
)JS";

}  // namespace

int main() {
  std::printf("== qjs_shim_probe ==\n");
#ifdef CONFIG_VERSION
  std::printf("quickjs: %s\n", CONFIG_VERSION);
#else
  std::printf("quickjs: (version macro not exposed to this TU)\n");
#endif

  JSRuntime* runtime = JS_NewRuntime();
  if (runtime == nullptr) {
    std::fprintf(stderr, "JS_NewRuntime failed\n");
    return 1;
  }
  // 与 PluginHost 同一组边界：证明 shim 不依赖更宽松的默认限制。
  JS_SetMemoryLimit(runtime, 48u * 1024u * 1024u);
  JS_SetMaxStackSize(runtime, 512u * 1024u);
  JSContext* ctx = JS_NewContext(runtime);
  if (ctx == nullptr) {
    std::fprintf(stderr, "JS_NewContext failed\n");
    JS_FreeRuntime(runtime);
    return 1;
  }

  // ---- 1. 载入 shim（test/cases.js 最后） ----
  std::printf("\n-- load shims (%u) --\n", kShimSourceCount);
  for (unsigned int pass = 0; pass < 2; ++pass) {
    for (unsigned int i = 0; i < kShimSourceCount; ++i) {
      const ShimSource& shim = kShimSources[i];
      const bool is_cases = std::strcmp(shim.name, "test/cases.js") == 0;
      if (pass == 0 && is_cases) continue;
      if (pass == 1 && !is_cases) continue;
      if (!EvalGlobal(ctx, shim.code, shim.size, shim.name)) {
        JS_FreeContext(ctx);
        JS_FreeRuntime(runtime);
        return 1;
      }
      std::printf("  loaded %-20s %6u bytes\n", shim.name, shim.size);
    }
  }

  // ---- 2. 共享用例 ----
  int failures = 0;
  std::printf("\n-- shared cases (test/cases.js) --\n");
  {
    const std::string json = EvalToString(ctx, kCasesDriver, "cases-driver");
    JSContext* parse_ctx = ctx;
    JSValue results = JS_ParseJSON(parse_ctx, json.c_str(), json.size(), "<cases>");
    if (!JS_IsArray(parse_ctx, results)) {
      std::printf("CASE <cases> fail: driver returned non-array: %s\n", json.c_str());
      ++failures;
    } else {
      JSValue length_value = JS_GetPropertyStr(parse_ctx, results, "length");
      int32_t total = 0;
      JS_ToInt32(parse_ctx, &total, length_value);
      JS_FreeValue(parse_ctx, length_value);
      int pass_count = 0;
      for (int32_t i = 0; i < total; ++i) {
        JSValue item = JS_GetPropertyUint32(parse_ctx, results, static_cast<uint32_t>(i));
        const std::string name = PropString(parse_ctx, item, "name");
        const std::string detail = PropString(parse_ctx, item, "detail");
        if (PropBool(parse_ctx, item, "ok")) {
          ++pass_count;
          std::printf("CASE %s ok\n", name.c_str());
        } else {
          ++failures;
          std::printf("CASE %s fail: %s\n", name.c_str(), detail.c_str());
        }
        JS_FreeValue(parse_ctx, item);
      }
      std::printf("SUMMARY total=%d pass=%d fail=%d\n", total, pass_count,
                  total - pass_count);
    }
    JS_FreeValue(parse_ctx, results);
  }

  // ---- 3. 插件形态 ----
  std::printf("\n-- plugin bundle shape (__ModuleLoader__ + require) --\n");
  {
    const std::string json = EvalToString(ctx, kPluginProbe, "plugin-probe");
    JSValue report = JS_ParseJSON(ctx, json.c_str(), json.size(), "<report>");
    if (!JS_IsObject(report)) {
      std::printf("plugin-probe fail: non-object report: %s\n", json.c_str());
      ++failures;
    } else {
      const bool ok = PropBool(ctx, report, "ok");
      JSValue steps = JS_GetPropertyStr(ctx, report, "steps");
      if (JS_IsArray(ctx, steps) == 1) {
        JSValue length_value = JS_GetPropertyStr(ctx, steps, "length");
        int32_t total = 0;
        JS_ToInt32(ctx, &total, length_value);
        JS_FreeValue(ctx, length_value);
        for (int32_t i = 0; i < total; ++i) {
          JSValue item = JS_GetPropertyUint32(ctx, steps, static_cast<uint32_t>(i));
          const char* raw = JS_ToCString(ctx, item);
          std::printf("  step %s\n", raw == nullptr ? "(null)" : raw);
          if (raw != nullptr) JS_FreeCString(ctx, raw);
          JS_FreeValue(ctx, item);
        }
      }
      JS_FreeValue(ctx, steps);
      std::printf("plugin-probe: %s\n", ok ? "ok" : "FAIL");
      if (!ok) ++failures;
    }
    JS_FreeValue(ctx, report);
  }

  // ---- 4. 原版真实 bundle（fixtures/layout-bottom.client.js）----
  std::printf("\n-- real plugin bundle (fixture, unchanged) --\n");
  {
    // 把 fixture 源码装成一个全局函数，避免它和探针的 eval 作用域混在一起。
    for (unsigned int i = 0; i < kShimSourceCount; ++i) {
      const ShimSource& shim = kShimSources[i];
      if (std::strcmp(shim.name, "test/fixtures/layout-bottom.client.js") != 0) continue;
      std::string bootstrap = "globalThis.__evalFixture = function () {\n";
      bootstrap.append(shim.code, shim.size);
      bootstrap += "\n};\n";
      if (!EvalGlobal(ctx, bootstrap.data(), bootstrap.size(), "<fixture>")) {
        ++failures;
        break;
      }
      std::printf("  embedded %-42s %6u bytes\n", shim.name, shim.size);
    }
    const std::string json = EvalToString(ctx, kFixtureProbe, "fixture-probe");
    JSValue report = JS_ParseJSON(ctx, json.c_str(), json.size(), "<fixture-report>");
    if (!JS_IsObject(report)) {
      std::printf("fixture-probe fail: non-object report: %s\n", json.c_str());
      ++failures;
    } else {
      const bool ok = PropBool(ctx, report, "ok");
      JSValue steps = JS_GetPropertyStr(ctx, report, "steps");
      if (JS_IsArray(ctx, steps) == 1) {
        JSValue length_value = JS_GetPropertyStr(ctx, steps, "length");
        int32_t total = 0;
        JS_ToInt32(ctx, &total, length_value);
        JS_FreeValue(ctx, length_value);
        for (int32_t i = 0; i < total; ++i) {
          JSValue item = JS_GetPropertyUint32(ctx, steps, static_cast<uint32_t>(i));
          const char* raw = JS_ToCString(ctx, item);
          std::printf("  step %s\n", raw == nullptr ? "(null)" : raw);
          if (raw != nullptr) JS_FreeCString(ctx, raw);
          JS_FreeValue(ctx, item);
        }
      }
      JS_FreeValue(ctx, steps);
      std::printf("fixture-probe: %s\n", ok ? "ok" : "FAIL");
      if (!ok) ++failures;
    }
    JS_FreeValue(ctx, report);
  }

  // ---- 5. 内存账：证明引导没有泄漏巨量对象 ----
  {
    JS_RunGC(runtime);
    JSMemoryUsage usage;
    JS_ComputeMemoryUsage(runtime, &usage);
    std::printf("\nruntime memory after probe: %.1f KB (malloc_count %d)\n",
                static_cast<double>(usage.malloc_size) / 1024.0,
                static_cast<int>(usage.malloc_count));
  }

  std::printf("\n== %s ==\n", failures == 0 ? "PASS" : "FAIL");
  JS_FreeContext(ctx);
  JS_FreeRuntime(runtime);
  return failures == 0 ? 0 : 1;
}