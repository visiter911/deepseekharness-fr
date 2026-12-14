#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include "dsh/pluginhost/host.h"
#include "dsh/pluginhost/data_bridge.h"

static std::string Read(const std::string& p) {
  std::ifstream in(p, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

int main(int argc, char** argv) {
  const std::string bundle = argc > 1 ? argv[1] : "/data/local/tmp/ui-goal.client.js";
  const std::string dir = argc > 2 ? argv[2] : "/data/local/tmp/dbg3";
  dsh::pluginhost::SetDataProvider(dsh::pluginhost::DataProvider{
      [](const std::string& method, const std::string&) -> std::string {
        return std::string("{\"ok\":false,\"error\":{\"code\":\"stub\",\"message\":\"") + method + "\"}}";
      }});
  dsh::pluginhost::PluginHost::Options options;
  options.plugins_dir = dir;
  options.log = [](const std::string& line) { std::printf("  [log] %s\n", line.c_str()); };
  dsh::pluginhost::PluginHost host(options);
  dsh::pluginhost::Manifest manifest;
  manifest.id = "@deepseek-ai_dsh-client-ui-goal";
  manifest.name = "@deepseek-ai/dsh-client-ui-goal";
  manifest.version = "0.1.0";
  manifest.entry = "index.js";
  manifest.source = "local";
  const dsh::Status c = host.Compile(manifest, Read(bundle), true);
  std::printf("compile ok=%d\n", c.ok() ? 1 : 0);
  const auto r = host.Load(manifest.id);
  std::printf("load ok=%d err=%s\n", r.ok ? 1 : 0, r.error.c_str());
  JSContext* ctx = host.PluginContext(manifest.id);
  if (ctx == nullptr) { std::printf("no plugin ctx\n"); return 1; }
  const char* js = R"JS(JSON.stringify({
    entries: (typeof __ModuleLoader__ === "object" ? __ModuleLoader__.ids() : null),
    specPlugins: (typeof __dshSlotSpecs === "undefined" ? null : Object.keys(__dshSlotSpecs)),
    specList: (typeof __dshSlotSpecs === "undefined" ? null : __dshSlotSpecs),
    pluginIds: (typeof __dshPlugins === "undefined" ? null : Object.keys(__dshPlugins)),
    exportKeys: (typeof __dshPlugins === "undefined" ? null : Object.keys(__dshPlugins).map(function (k) { return k + "=>" + Object.keys(__dshPlugins[k] || {}).join(","); })),
    compKind: (typeof __dshComponent === "function" ? typeof __dshComponent("@deepseek-ai_dsh-client-ui-goal", "__dshSlots.goal") : "no-fn"),
    compKindRaw: (typeof __dshComponent === "function" ? typeof __dshComponent("@deepseek-ai/dsh-client-ui-goal", "__dshSlots.goal") : "no-fn"),
    bridgeAvailable: (typeof __dshHostBridge === "undefined" ? "missing" : String(__dshHostBridge.available()))
  }))JS";
  JSValue v = JS_Eval(ctx, js, std::strlen(js), "<dbg>", JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(v)) {
    JSValue e = JS_GetException(ctx);
    const char* t = JS_ToCString(ctx, e);
    std::printf("eval fail: %s\n", t ? t : "?");
  } else {
    const char* t = JS_ToCString(ctx, v);
    std::printf("probe: %s\n", t ? t : "?");
    if (t) JS_FreeCString(ctx, t);
  }
  return 0;
}