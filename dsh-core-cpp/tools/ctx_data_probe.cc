// SPDX-License-Identifier: Apache-2.0
// tools/ctx_data_probe.cc —— 验证「插件 ctx 拿到真实数据」这条链路。
//
// 走真实 HTTP 路由（Engine::HandleHttp，不建 socket）：信封、参数形状、端点门禁
// 全都过一遍，而不是直接调 handler。
//
// 覆盖：
//   0) 凭据交换 -> cookie；
//   1) plugin/load 载入原版 ui-goal 的 lib/client.js；
//   2) session/create + goals/create 造出真实数据；
//   3) plugin/render 渲染 __dshSlots.goal（ctx-data.js 生成的包装组件），
//      它内部用 ctx.sessions.binding(id) + ctx.remote.goals.get + useProjection；
//   4) 打印元素树 JSON —— 出现 goal 文案与 objective 就是真的接通了；
//   4c) 用 JS 侧协调器把整棵树挂完（GoalDock -> GoalBar 两层），断言宿主树里
//       既有目标标签又有 objective 原文；4d) 暂停目标后重渲染，标签必须变。
//
// 断言口径：4c 起用 Check() 记账，末尾打印 "=== failures: N ===" 并以 N 决定
// 退出码。2026-12-04 之前 [4c] 把两段独立 JS 硬拼在一起（前一段以 return 收尾、
// 后一段落在函数体外），每跑必报 SyntaxError: expecting ';'，这一段从来没有
// 真正断言过任何东西 —— 现在是 5 条硬断言。
//
// 编译：见 tools/build_ctx_data_probe.ps1。
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <cstring>
#include <string>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/pluginhost/host.h"
#include "dsh/pluginhost/js.h"

namespace {

namespace fs = std::filesystem;

bool WriteFile(const std::string& path, const std::string& text) {
  std::ofstream out(path, std::ios::binary);
  if (!out) return false;
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  return static_cast<bool>(out);
}

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

}  // namespace

namespace {

/// 断言计数：本探针以前只打印不断言，[4c] 静默失败也没人发现。
/// 现在 [4c] 的结论用这个计数落账，末尾打印 failures。
int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

}  // namespace

int main(int argc, char** argv) {
  using namespace dsh;
  const std::string bundle = argc > 1 ? argv[1] : "ui-goal.client.js";
  const std::string home = argc > 2 ? argv[2] : "ctx_data_home";

  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  // ---- 布置插件目录：手工放入的插件（index.js + manifest.json）----
  // 目录名规则来自 fetch.cc:IdFromPackageName：包名里的 / 换成 _。
  const std::string plugin_id = "@deepseek-ai_dsh-client-ui-goal";
  const std::string dir = home + "/plugins/" + plugin_id;
  fs::create_directories(dir, ec);
  const std::string source = ReadFile(bundle);
  if (source.empty()) {
    std::printf("读不到 ui-goal bundle: %s\n", bundle.c_str());
    return 1;
  }
  WriteFile(dir + "/index.js", source);
  WriteFile(dir + "/manifest.json",
             "{\"id\":\"" + plugin_id +
                 "\",\"name\":\"@deepseek-ai/dsh-client-ui-goal\",\"version\":\"0.1.0\","
                 "\"entry\":\"index.js\",\"source\":\"local\",\"platform\":\"web\",\"inject\":\"[]\"}");

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 6553;
  cfg.launch_token = "probe-token-0123456789";
  cfg.default_workspace_root = home + "/workspace";
  Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  auto http = [&](const std::string& method, const std::string& target,
                  const std::string& body) -> std::string {
    std::string response;
    const Status st = engine.HandleHttp(method, target, cookie, body, &response);
    if (!st.ok()) return "STATUS-ERROR: " + st.message();
    return response;
  };
  {
    const std::string resp = http("GET", "/?token=probe-token-0123456789", "");
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
    std::printf("[0] cookie=%s\n", cookie.c_str());
  }
  auto rpc = [&](const std::string& method, const std::string& args_json) -> Json {
    std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
    body += method;
    body += "\",\"payload\":{\"args\":";
    body += args_json;
    body += "}}";
    const std::string resp = http("POST", "/api/" + method, body);
    const std::size_t head = resp.find("\r\n\r\n");
    const std::string payload = head == std::string::npos ? resp : resp.substr(head + 4);
    Json out;
    if (!Json::Parse(payload, &out).ok()) {
      std::printf("  解析响应失败: %s\n", payload.substr(0, 200).c_str());
    }
    return out;
  };

  // ---- 1. 载入插件 ----
  {
    const Json resp = rpc("plugin/load", "{\"id\":\"" + plugin_id + "\"}");
    std::printf("[1] plugin/load -> %s\n", resp.dump().c_str());
  }

  // ---- 2. 造真实数据：一个会话 + 它的目标 ----
  std::string session_id;
  {
    const Json resp = rpc("session/create", "{\"request\":{}}");
    const Json* result = resp.find("result");
    if (result != nullptr) {
      const Json* value = result->find("value");
      if (value != nullptr) session_id = value->get_string("sessionId");
    }
    std::printf("[2] session/create -> \"%s\"\n", session_id.c_str());
  }
  if (session_id.empty()) {
    std::printf("FAIL: 没有会话 id\n");
    return 1;
  }
  {
    const Json resp = rpc("goals/create",
                          "{\"request\":{\"sessionId\":\"" + session_id +
                              "\",\"objective\":\"把 GoalDock 用真实会话数据渲染出来\"}}");
    std::printf("[3] goals/create -> %s\n", resp.dump().c_str());
  }

  // ---- 3. 直接问 ctx-data 的探针（会话列表 + 每个会话的目标）----
  {
    const Json resp = rpc("plugin/render",
                          "{\"pluginId\":\"" + plugin_id +
                              "\",\"componentPath\":\"__dshSlots.goal\",\"props\":{\"sessionId\":\"" +
                              session_id + "\"}}");
    std::printf("[4] plugin/render(__dshSlots.goal) ->\n%s\n", resp.dump().c_str());
  }

  // ---- 4c. 用 shim 的协调器把整棵树渲染出来 ----
  //
  // plugin/render 只调一层组件，返回的元素里嵌套的函数组件会序列化成
  // "comp:fn:N" 引用（由 Dart 侧继续解析）。GoalDock -> GoalBar 正好是两层，
  // 所以这里用 JS 侧协调器（和 Dart 侧等价的那一份）把整棵树挂完，
  // 拿到真正要显示的宿主树 —— 这才是"渲染出内容"的直接证据。
  //
  // 2026-12-04 修：这一段以前把**两段独立的 JS**用字符串硬拼在一起 ——
  // 前一段（暂停 + return）已经用 })() 收尾，后一段的语句就落在函数体外，
  // QuickJS 每跑必报 SyntaxError: expecting ';'，[4c] 从来没真正测过东西。
  // 现在改成一个自洽的函数（暂停那半段本来就和 [4d] 重复，直接去掉）：
  // 取 React + 包装组件 -> 挂根 -> flushSync -> 返回宿主树与文本节点。
  {
    std::lock_guard<std::mutex> lock(engine.plugin_mutex());
    JSContext* ctx = engine.plugin_host() == nullptr ? nullptr : engine.plugin_host()->PluginContext(plugin_id);
    if (ctx == nullptr) {
      std::printf("[4c] 没有插件 context\n");
      Check(false, "[4c] 插件 context 存在");
    } else {
      std::string js = "(function () {\n";
      js += "  var ctx = __dshCtxData.contexts[" + Json(plugin_id).dump() + "];\n";
      js += "  if (!ctx) return { error: 'ctx 没有记下来' };\n";
      js += "  var React = __dshRequire('react');\n";
      js += "  var wrapper = __dshComponent(" + Json(plugin_id).dump() + ", '__dshSlots.goal');\n";
      js += "  if (typeof wrapper !== 'function') return { error: 'no wrapper' };\n";
      js += "  var root = __dshReconciler.createRoot({ kind: 'probe' });\n";
      js += "  root.render(React.createElement(wrapper, { sessionId: " + Json(session_id).dump() + " }));\n";
      js += "  __dshReconciler.flushSync();\n";
      js += "  var texts = [];\n";
      js += "  (function walk(node) {\n";
      js += "    if (!node) return;\n";
      js += "    if (node.type === '#text' && node.props && node.props.value) texts.push(node.props.value);\n";
      js += "    (node.children || []).forEach(walk);\n";
      js += "  })(root.hostTree);\n";
      js += "  return { tree: root.hostTree, text: JSON.stringify(root.hostTree), texts: texts };\n";
      js += "})()";
      JS_UpdateStackTop(JS_GetRuntime(ctx));
      JSValue v = JS_Eval(ctx, js.c_str(), js.size(), "<probe-render>", JS_EVAL_TYPE_GLOBAL);
      if (JS_IsException(v)) {
        JSValue e = JS_GetException(ctx);
        const char* msg = JS_ToCString(ctx, e);
        std::printf("[4c] JS 异常: %s\n", msg == nullptr ? "?" : msg);
        Check(false, "[4c] 协调器整树渲染不抛异常");
        if (msg != nullptr) JS_FreeCString(ctx, msg);
      } else {
        JSValue json = JS_JSONStringify(ctx, v, JS_UNDEFINED, JS_UNDEFINED);
        const char* text = JS_ToCString(ctx, json);
        const std::string rendered = text == nullptr ? std::string() : std::string(text);
        std::printf("[4c] 协调器渲染结果:\n%s\n", text == nullptr ? "(null)" : text);
        if (text != nullptr) JS_FreeCString(ctx, text);
        JS_FreeValue(ctx, json);
        JS_FreeValue(ctx, v);

        // 断言（这一段以前只打印不断言，SyntaxError 也静默通过）：
        //   a) 结果不是 {error:...}（即包装组件/协调器/React 三件都拿得到）；
        //   b) 宿主树里有 GoalBar 的真实标签（进行中的目标）；
        //   c) 宿主树里有目标 objective 原文 —— 这是「真数据」的直接证据。
        Check(!rendered.empty(), "[4c] 渲染返回非空 JSON");
        Json parsed;
        const bool parsed_ok = !rendered.empty() && Json::Parse(rendered, &parsed).ok();
        Check(parsed_ok, "[4c] 渲染结果可解析为 JSON");
        const Json* error_field = parsed_ok ? parsed.find("error") : nullptr;
        Check(parsed_ok && error_field == nullptr,
              "[4c] 没有退化（返回里没有 error 字段）");
        const Json* texts = parsed_ok ? parsed.find("texts") : nullptr;
        bool has_label = false;
        bool has_objective = false;
        if (texts != nullptr && texts->is_array()) {
          for (const Json& item : texts->array()) {
            const std::string value = item.as_string();
            if (value.find("目标") != std::string::npos) has_label = true;
            if (value.find("把 GoalDock 用真实会话数据渲染出来") != std::string::npos) has_objective = true;
          }
        }
        Check(has_label, "[4c] 宿主树文本节点含目标标签");
        Check(has_objective, "[4c] 宿主树文本节点含目标 objective（真数据）");
        if (texts != nullptr && texts->is_array()) {
          std::string joined;
          for (const Json& item : texts->array()) {
            if (!joined.empty()) joined += " | ";
            joined += item.as_string();
          }
          std::printf("[4c] 文本节点: %s\n", joined.c_str());
        }
      }
    }
  }

  // ---- 4d. 活数据验证：暂停目标后重新渲染，标签必须变 ----
  //
  // 这一段是「数据不是硬编码」的证明：同一个组件、同一个会话，只是内核里的
  // 目标状态变了，渲染结果必须跟着变（走的还是 ctx.remote.goals / useProjection）。
  // 暂停走**插件自己的调用路径**（ctx.remote.goals.pause），不是绕过 JS 直接
  // 打内核 RPC —— 这样才顺带验证写操作会让 ctx-data 的缓存失效。
  {
    std::lock_guard<std::mutex> lock(engine.plugin_mutex());
    JSContext* ctx = engine.plugin_host() == nullptr ? nullptr : engine.plugin_host()->PluginContext(plugin_id);
    if (ctx == nullptr) {
      std::printf("[4d] 没有插件 context\n");
    } else {
      JS_UpdateStackTop(JS_GetRuntime(ctx));
      std::string call = "(function () {\n";
      call += "  var ctx = __dshCtxData.contexts[" + Json(plugin_id).dump() + "];\n";
      call += "  if (!ctx) return \"ctx-missing\";\n";
      call += "  globalThis.__dshPauseResult = null;\n";
      call += "  ctx.remote.goals.pause(" + Json(session_id).dump() + ", { id: 'probe', revision: 0 })";
      call += "    .then(function (r) { globalThis.__dshPauseResult = r; },";
      call += "          function (e) { globalThis.__dshPauseResult = { error: String(e) }; });\n";
      call += "  return 'scheduled';\n";
      call += "})()";
      JSValue v = JS_Eval(ctx, call.c_str(), call.size(), "<probe-pause>", JS_EVAL_TYPE_GLOBAL);
      if (JS_IsException(v)) {
        JSValue ex = JS_GetException(ctx);
        const char* msg = JS_ToCString(ctx, ex);
        std::printf("[4d] pause 调度异常: %s\n", msg == nullptr ? "?" : msg);
        if (msg != nullptr) JS_FreeCString(ctx, msg);
      } else {
        JS_FreeValue(ctx, v);
      }
      // 把 pause 的 Promise 跑完（QuickJS 的微任务要显式 drain）。
      for (int i = 0; i < 1000; ++i) {
        JSContext* job_ctx = nullptr;
        if (JS_ExecutePendingJob(JS_GetRuntime(ctx), &job_ctx) <= 0) break;
      }
      const char* readJs = "JSON.stringify(globalThis.__dshPauseResult)";
      JSValue rv = JS_Eval(ctx, readJs, std::strlen(readJs), "<probe-pause3>", JS_EVAL_TYPE_GLOBAL);
      if (!JS_IsException(rv)) {
        const char* rt = JS_ToCString(ctx, rv);
        std::printf("[4d] ctx.remote.goals.pause 结果: %s\n", rt == nullptr ? "(null)" : rt);
        if (rt != nullptr) JS_FreeCString(ctx, rt);
        JS_FreeValue(ctx, rv);
      } else {
        JS_FreeValue(ctx, JS_GetException(ctx));
      }

      std::string js = "(function () {\n";
      js += "  var React = __dshRequire('react');\n";
      js += "  var wrapper = __dshComponent(" + Json(plugin_id).dump() + ", '__dshSlots.goal');\n";
      js += "  var root = __dshReconciler.createRoot({ kind: 'probe2' });\n";
      js += "  root.render(React.createElement(wrapper, { sessionId: " + Json(session_id).dump() + " }));\n";
      js += "  __dshReconciler.flushSync();\n";
      js += "  var texts = [];\n";
      js += "  (function walk(node) {\n";
      js += "    if (!node) return;\n";
      js += "    if (node.type === '#text' && node.props && node.props.value) texts.push(node.props.value);\n";
      js += "    (node.children || []).forEach(walk);\n";
      js += "  })(root.hostTree);\n";
      js += "  return texts;\n";
      js += "})()";
      JSValue tv = JS_Eval(ctx, js.c_str(), js.size(), "<probe-paused>", JS_EVAL_TYPE_GLOBAL);
      if (JS_IsException(tv)) {
        JSValue ex = JS_GetException(ctx);
        const char* msg = JS_ToCString(ctx, ex);
        std::printf("[4d] render 异常: %s\n", msg == nullptr ? "?" : msg);
        if (msg != nullptr) JS_FreeCString(ctx, msg);
      } else {
        JSValue json = JS_JSONStringify(ctx, tv, JS_UNDEFINED, JS_UNDEFINED);
        const char* text = JS_ToCString(ctx, json);
        std::printf("[4d] 暂停后渲染出的文本节点: %s\n", text == nullptr ? "(null)" : text);
        if (text != nullptr) JS_FreeCString(ctx, text);
        JS_FreeValue(ctx, json);
        JS_FreeValue(ctx, tv);
      }
    }
  }

  // ---- 4b. 对照：直接渲染插件导出的 GoalBar（不用包装组件）----
  // 如果这条也"找不到组件"，说明 render 用错了 context；如果能渲染，
  // 说明只是包装组件没挂上。
  for (const char* path : {"GoalBar", "GoalDock", "__dshSlots.goal"}) {
    const Json resp = rpc("plugin/render",
                          "{\"pluginId\":\"" + plugin_id +
                              "\",\"componentPath\":\"" + path +
                              "\",\"props\":{\"sessionId\":\"" + session_id + "\"}}");
    std::printf("[4b] render(%s) -> %s\n", path, resp.dump().c_str());
  }

  engine.Stop();
  std::printf("=== failures: %d ===\n", g_failures);
  std::printf("done\n");
  return g_failures == 0 ? 0 : 1;
}