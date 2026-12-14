// SPDX-License-Identifier: Apache-2.0
// tools/qjs_shims_host_probe.cc —— PluginHost 集成验证：模块形态插件 + React shim。
//
// 与 qjs_shim_probe.cc 的分工：
//   * qjs_shim_probe：直接用核心 API 载入 shim 并跑语义用例（不碰 PluginHost）；
//   * 本探针：走 PluginHost 的真实链路（Compile -> 字节码 -> Load -> apply），
//     在插件模块里用 window.__ModuleLoader__.load 注册组件、再用 plugin/render
//     的解析约定（__dshComponent）取出来渲染，验证 shim 与宿主装配后的行为。
//
// 编译：见文件末尾注释（NDK clang++，链接 libdsh_pluginhost.a）。
#include <cstdio>
#include <cstring>
#include <string>

#include "dsh/pluginhost/host.h"
#include "dsh/pluginhost/serialize.h"
#include "quickjs.h"

namespace {

using dsh::pluginhost::PluginHost;

/// 插件源码：模块形态（export apply），内部用 __ModuleLoader__ 注册一个组件。
const char* kSource = R"JS(
window.__ModuleLoader__.load({
  id: '@probe/react-greeting',
  factory: function (require) {
    var React = require('react');
    var jsxRuntime = require('react/jsx-runtime');
    var h = React.createElement;

    function Greeting(props) {
      var pair = React.useState(props.name || 'world');
      React.useEffect(function () {
        pair[1]('ready');
      }, []);
      return jsxRuntime.jsxs('div', {
        className: 'greeting',
        children: [
          jsxRuntime.jsx('span', { children: 'hello ' + pair[0] }),
          props.children,
        ],
      });
    }

    // 供"微任务是否被宿主 drain"的验证：一次 setState 走 Promise 批量。
    // mountRoot 由端点创建并保留，第二次端点调用才能读到 drain 之后的树。
    var probe = { root: null, set: null };
    function Late() {
      var pair = React.useState('idle');
      probe.set = pair[1];
      return h('div', null, pair[0]);
    }

    return { Greeting: Greeting, Late: Late, createElement: h, probe: probe };
  },
});

export function apply(ctx) {
  ctx.log('react-greeting applied');
  ctx.endpoint('probe/greet', function (args) {
    var exports = window.__dshLoadPlugin('@probe/react-greeting');
    return { hasGreeting: typeof exports.Greeting === 'function' };
  });

  // 端点里 setState，读操作留到**下一次**端点调用（那时宿主已经 drain 过微任务）。
  // 如果宿主不 drain，第二次读到的仍是 'idle' —— 这正是"点了按钮没反应"的根因。
  ctx.endpoint('probe/microtask-set', function (args) {
    var exports = window.__dshLoadPlugin('@probe/react-greeting');
    exports.probe.root = window.__dshReconciler.createRoot({});
    exports.probe.root.render(window.__dshJsxRuntime.jsx(exports.Late, {}));
    exports.probe.set('ticked');
    return { scheduled: true };
  });

  ctx.endpoint('probe/microtask-read', function (args) {
    var exports = window.__dshLoadPlugin('@probe/react-greeting');
    return {
      hostTree: exports.probe.root.hostTree.children[0].props.value,
    };
  });
}

export const marker = 'probe-module';
)JS";

/// 用 shim 的协调器渲染一个组件，返回宿主树 JSON。
const char* kRenderScript = R"JS(
(function () {
  var component = window.__dshComponent('@probe/react-greeting', 'Greeting');
  if (typeof component !== 'function') return JSON.stringify({ ok: false, why: 'no component' });
  var root = window.__dshReconciler.createRoot({ kind: 'host-probe' });
  root.render(window.__dshJsxRuntime.jsxs(component, {
    name: 'plugin',
    children: window.__dshJsxRuntime.jsx('b', { children: 'child' }),
  }));
  return JSON.stringify({ ok: true, tree: root.hostTree });
})()
)JS";

std::string TakeException(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "(unknown)";
  if (JS_IsObject(exception)) {
    JSValue message = JS_GetPropertyStr(ctx, exception, "message");
    if (JS_IsString(message)) {
      const char* raw = JS_ToCString(ctx, message);
      if (raw != nullptr) { text = raw; JS_FreeCString(ctx, raw); }
    }
    JS_FreeValue(ctx, message);
  }
  JS_FreeValue(ctx, exception);
  return text;
}

}  // namespace

int main(int argc, char** argv) {
  const std::string dir = argc > 1 ? argv[1] : "/data/local/tmp/qjs_shims_host_probe/plugins";
  std::printf("== qjs_shims_host_probe ==\n");
  std::printf("plugins dir: %s\n", dir.c_str());

  int logs = 0;
  PluginHost::Options options;
  options.plugins_dir = dir;
  options.log = [&logs](const std::string& line) {
    ++logs;
    std::printf("  [log] %s\n", line.c_str());
  };
  PluginHost host(options);

  dsh::pluginhost::Manifest manifest;
  manifest.id = "react-greeting";
  manifest.name = "React Greeting";
  manifest.version = "0.1.0";
  manifest.entry = "index.js";
  manifest.source = "local";

  const dsh::Status compile = host.Compile(manifest, std::string(kSource), /*force=*/true);
  if (!compile.ok()) {
    std::printf("FAIL compile: %s\n", compile.message().c_str());
    return 1;
  }
  std::printf("compile: ok (logs=%d)\n", logs);

  const dsh::pluginhost::LoadResult load = host.Load("react-greeting");
  if (!load.ok) {
    std::printf("FAIL load: %s\n", load.error.c_str());
    return 1;
  }
  std::printf("load: ok\n");

  // 端点里能拿到组件，说明 require('react') 与 __ModuleLoader__ 都通了。
  std::string result;
  const dsh::Status invoke = host.InvokeEndpoint("probe/greet", "{}", &result);
  std::printf("invoke probe/greet -> %s\n",
              invoke.ok() ? result.c_str() : invoke.message().c_str());

  int failures = 0;

  // 微任务 drain：第一次端点调 setState，宿主 drain；第二次端点读到新树。
  {
    std::string first;
    std::string second;
    const dsh::Status set_st = host.InvokeEndpoint("probe/microtask-set", "{}", &first);
    const dsh::Status read_st = host.InvokeEndpoint("probe/microtask-read", "{}", &second);
    std::printf("invoke probe/microtask-set  -> %s\n",
                set_st.ok() ? first.c_str() : set_st.message().c_str());
    std::printf("invoke probe/microtask-read -> %s\n",
                read_st.ok() ? second.c_str() : read_st.message().c_str());
    if (!read_st.ok() || second.find("ticked") == std::string::npos) {
      std::printf("FAIL: microtask flush was not drained by the host\n");
      ++failures;
    }
  }

  // 渲染：直接在该插件的 context 里跑协调器。
  JSContext* ctx = host.PluginContext("react-greeting");
  if (ctx == nullptr) {
    std::printf("FAIL: no plugin context\n");
    return 1;
  }
  JSValue out = JS_Eval(ctx, kRenderScript, std::strlen(kRenderScript), "<render>",
                        JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(out)) {
    std::printf("FAIL render: %s\n", TakeException(ctx).c_str());
    ++failures;
  } else {
    const char* raw = JS_ToCString(ctx, out);
    std::printf("render -> %s\n", raw == nullptr ? "(null)" : raw);
    if (raw != nullptr) JS_FreeCString(ctx, raw);
  }
  JS_FreeValue(ctx, out);

  // 序列化协议：SerializeElement 吃到的是 shim 产出的元素（$$typeof 形状）。
  {
    JSValue element = JS_Eval(ctx,
                              "window.__dshJsxRuntime.jsxs('div',{className:'x',children:["
                              "window.__dshJsxRuntime.jsx('span',{children:'hi'}),"
                              "window.__dshReactDOM.createPortal("
                              "window.__dshJsxRuntime.jsx('i',{children:'p'}),'overlay')]})",
                              std::strlen("window.__dshJsxRuntime.jsxs('div',{className:'x',children:["
                                          "window.__dshJsxRuntime.jsx('span',{children:'hi'}),"
                                          "window.__dshReactDOM.createPortal("
                                          "window.__dshJsxRuntime.jsx('i',{children:'p'}),'overlay')]})"),
                              "<serialize>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(element)) {
      std::printf("FAIL serialize probe: %s\n", TakeException(ctx).c_str());
      ++failures;
    } else {
      const dsh::Json json = dsh::pluginhost::SerializeElement(ctx, element);
      std::printf("serialize -> %s\n", json.dump().c_str());
    }
    JS_FreeValue(ctx, element);
  }

  std::printf("\n== %s ==\n", failures == 0 ? "PASS" : "FAIL");
  return failures == 0 ? 0 : 1;
}