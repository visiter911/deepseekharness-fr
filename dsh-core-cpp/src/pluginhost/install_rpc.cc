// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/install_rpc.cc —— plugin/install、plugin/uninstall、plugin/list。
//
// 为什么单独一个文件：endpoints.cc 只加 Register 行（约束要求不重构它），
// 真正的业务逻辑放这里，和 fetch.cc 同一个模块，便于一起读。
//
// 链路上的分工：
//   fetch.cc       下载 tar.gz + gunzip + untar + 校验路径 + 写 manifest.json
//   install_rpc.cc 解析 RPC 参数、决定 pluginsDir / registry、把 Status 翻成
//                  「客户端能直接展示」的错误文本（包不存在 / 网络失败 /
//                  解包失败 / 路径逃逸）
//   PluginHost::Compile（另一个 agent）才是把 source 编成字节码的那一步
//
// 错误分类（客户端靠它决定提示文案，别随便改）：
//   kArgumentsInvalid  spec 语法错误（空 / 不是包名 / 不是 owner/repo）
//   kNotFound          「包不存在」：npm 404、版本不存在、github 404、入口文件缺失
//   kTransport         「网络失败」：连接/TLS/超时/非 404 的 HTTP 错误
//   kParse             「解包失败」：不是 gzip、tar 坏、CRC 不对、没有 package.json
//   kForbidden         「路径逃逸」：条目名是绝对路径或含 ..、id 不能做目录名
//   kIo                「落盘失败」：建目录/写文件/rename 失败
//
// 线程约定：本文件不开线程、不碰 JS 运行时，只做文件与网络；可以安全地在
// RPC 服务线程上调用。
// 编译归属：本文件实现 Engine 的静态成员，只能由 dsh_core_engine 编译
// （只有它看得见 dsh/core/engine.h）。用 DSH_INSTALL_RPC_CORE 显式区分，
// 与 src/pluginhost/render_rpc.cc 同一套做法：pluginhost 目标即便误把它
// 收进源列表，也只会编出空翻译单元，不会产生重复符号。
#ifdef DSH_INSTALL_RPC_CORE

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <mutex>
#include <set>
#include <string>
#include <system_error>
#include <utility>

#include "dsh/core/engine.h"
#include "dsh/pluginhost/fetch.h"
#include "dsh/pluginhost/data_bridge.h"
#include "dsh/pluginhost/host.h"

namespace dsh {
namespace {

namespace fs = std::filesystem;

/// 把 fs::path 转 std::string（C++20 的 u8string 是 char8_t）。
std::string Utf8Path(const fs::path& p) {
  const auto s = p.u8string();
  return std::string(s.begin(), s.end());
}

/// 插件根目录：<home>/plugins。读取时用 user 指向的 Engine，保证跟内核同源。
std::string PluginsDir(Engine* engine) {
  if (engine == nullptr || engine->config().home_dir.empty()) return std::string();
  return Utf8Path(fs::path(engine->config().home_dir) / "plugins");
}

/// 给错误文本加分类前缀。客户端会把 message 原样显示，所以前缀用中文短标签；
/// code 仍是机器可判别的（前缀只是给人看的）。
Status Classify(const Status& st) {
  if (st.ok()) return st;
  const char* label = "";
  switch (st.code()) {
    case ErrorCode::kNotFound: label = "包不存在："; break;
    case ErrorCode::kTransport: label = "网络失败："; break;
    case ErrorCode::kForbidden: label = "路径逃逸被拦截："; break;
    case ErrorCode::kIo: label = "落盘失败："; break;
    case ErrorCode::kParse: label = "解包失败："; break;
    case ErrorCode::kArgumentsInvalid: label = "参数错误："; break;
    default: break;
  }
  // 已经带同一前缀就不重复加（fetch.cc 内部有时会先加过一次）。
  if (st.message().compare(0, std::strlen(label), label) == 0) return st;
  return Status::Error(st.code(), std::string(label) + st.message(), st.details());
}

/// 从 args 取字符串，两种命名都认（camelCase 是 wire 约定）。
std::string ArgString(const Json& args, const char* camel, const char* snake) {
  std::string value = args.get_string(camel);
  if (value.empty() && snake != nullptr) value = args.get_string(snake);
  return value;
}

/// 读整个文件（二进制安全）。失败返回错误文本。
bool ReadWholeFile(const std::string& path, std::string* out, std::string* error) {
  std::ifstream in(path, std::ios::binary);
  if (!in) {
    if (error != nullptr) *error = "读不到入口文件: " + path;
    return false;
  }
  out->assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
  if (in.bad()) {
    if (error != nullptr) *error = "读入口文件出错: " + path;
    return false;
  }
  return true;
}

namespace {

/// 把安装好的插件编成字节码，然后热载入。
///
/// 为什么安装后一定要编译：Install() 只负责「下载 + 解包 + 写 manifest」，
/// 产物目录里只有源码（入口 JS），而 PluginHost 的载入路径只吃 plugin.bc。
/// 不编就等于装了个不能跑的包——用户看得见文件、点开却渲染不出任何东西。
///
/// 编译/载入失败**不回滚安装**：文件已经在盘上，用户仍能看到/删除它；
/// 失败原因通过返回值交给 UI（install 的 loaded/loadError 字段）。
///
/// @param compiled 写是否真的编过（宿主没装配时为 false，UI 才能区分
///                 「没有编译能力」和「编译成功」）；@param loaded 写是否已热载入；
/// @param installed_from 真实来源（npm/github/local/zip）；空串退回 "npm"。
///                 manifest.source 的权威值（plugin/list 直接显示它）。
///                 @param compile_error/@param load_error 写失败原因。

/// 入口路径是否是可安全拼接的相对路径（与归档解包 SafeRelativePath 同规则）。
/// 拒绝：空、绝对路径、盘符（`C:`）、NUL、任何 `..` 段、段内反斜杠。
bool IsSafeEntryRelativePath(std::string_view raw) {
  if (raw.empty() || raw.size() > 1024) return false;
  if (raw.find('\0') != std::string_view::npos) return false;
  if (raw.front() == '/') return false;
  if (raw.size() >= 2 && raw[1] == ':' &&
      ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z'))) {
    return false;
  }
  std::size_t start = 0;
  while (start <= raw.size()) {
    std::size_t slash = raw.find('/', start);
    if (slash == std::string_view::npos) slash = raw.size();
    const std::string_view seg = raw.substr(start, slash - start);
    if (seg == "..") return false;
    if (seg.find('\\') != std::string_view::npos) return false;
    if (slash == raw.size()) break;
    start = slash + 1;
  }
  return true;
}

/// 拼接后的目录边界校验：`dir/entry` 必须在 `dir` 之内（双保险，防符号链接外的手指）。
bool EntryStaysInside(const std::string& dir, const std::string& entry, std::error_code& ec) {
  const std::filesystem::path base = std::filesystem::weakly_canonical(dir, ec);
  if (ec) return false;
  const std::filesystem::path full = std::filesystem::weakly_canonical(base / entry, ec);
  if (ec) return false;
  // 逐段比较：必须恰好是 base 的子路径（`base` 自身也算不通过，入口必须是文件）。
  auto b = base.begin();
  auto f = full.begin();
  for (; b != base.end(); ++b, ++f) {
    if (f == full.end() || *f != *b) return false;
  }
  return f != full.end();
}

}  // namespace
void CompileAndLoad(Engine* engine, const std::string& id, const std::string& name,
                    const std::string& dir, const std::string& entry,
                    const std::string& version, const std::string& platform,
                    const std::string& inject, const std::string& installed_from,
                    bool* compiled, bool* loaded, std::string* compile_error,
                    std::string* load_error) {
  *compiled = false;
  *loaded = false;
  if (engine == nullptr) return;

  // 入口文件读出来（源码）再编译；读文件不碰 JS，先做，缩短持锁时间。
  const std::string entry_name = entry.empty() ? std::string("index.js") : entry;
  // 纵深防御（审计 round2 #73）：这里**独立**再校验一次入口，不依赖调用方已经清过。
  // 早先直接 `dir + "/" + entry_name` 拼路径，只要上游漏一次清理，
  // `"main": "../../../x.js"` 就能读到插件目录外的文件并编译加载。
  // 规则与归档解包一致：拒绝绝对路径/盘符/NUL/任何 `..` 段/含反斜杠的段。
  std::error_code ec_check;
  if (!IsSafeEntryRelativePath(entry_name) ||
      !EntryStaysInside(dir, entry_name, ec_check)) {
    *compile_error = "入口路径越界或非法（不允许绝对路径/.. /反斜杠）: " + entry_name;
    return;
  }
  std::string source;
  if (!ReadWholeFile(dir + "/" + entry_name, &source, compile_error)) return;

  pluginhost::Manifest manifest;
  manifest.id = id;
  // 保留 package.json 的原始 name（如 @deepseek-ai/dsh-client-ui-goal）：
  // Compile 会整体重写 manifest.json，这里若传 id，用户会在 plugin/list 里看到
  // 目录名投影（@deepseek-ai_dsh-client-ui-goal），以为包装错了。
  manifest.name = name.empty() ? id : name;
  manifest.version = version;
  manifest.entry = entry_name;
  // 真实来源：npm / github / local / zip。FetchResult 没给（老结构或别的调用方）
  // 才退回 "npm"——历史上这里硬编码 npm，local: 装的插件会被标成从 npm 装的。
  manifest.source = installed_from.empty() ? std::string("npm") : installed_from;
  // dsh.client 元信息必须带进来：Compile 会**整体重写** manifest.json，
  // 这一步不传就等于把 Install 刚写下的 platform/inject 抹掉（plugin/list
  // 会显示成空串，看起来像「不是原版插件」）。两者可为空，空就是空。
  manifest.platform = platform;
  manifest.inject = inject;
  manifest.installed_at = 0;  // 0 = 让 Compile 取当前时间

  // 所有 PluginHost 调用都要持 plugin_mu_：QuickJS 单线程约束。
  // 锁在前、取宿主在后：Stop() 也是持同一把锁 reset 宿主，所以拿到锁之后
  // plugin_host() 一定不会在本次调用中途失效。
  {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      // 宿主还没装配（例如探针只构造了 Engine、没跑 Start）：不是错误，
      // 只是没有编译能力；安装结果本身仍然有效。
      return;
    }
    const Status compile_status = host->Compile(manifest, source, /*force=*/false);
    *compiled = compile_status.ok();
    if (!compile_status.ok()) {
      if (compile_error != nullptr) *compile_error = compile_status.message();
      return;
    }
    // 编译成功后立即热载入，客户端不必再等一次重启或手工 load。
    const pluginhost::LoadResult result = host->Load(id);
    *loaded = result.ok;
    if (!result.ok && load_error != nullptr) *load_error = result.error;
  }
}

}  // namespace

// ------------------------------------------------- 诊断：plugin/endpoints

namespace {

/// 在一个 JSContext 里调 global.__dshShimReport()，把返回值序列化成 Json。
///
/// 为什么需要单独一个函数：report() 是 loader.js 注册的**全局函数**，不是
/// ctx.endpoint() 注册的 RPC，走不到 InvokeEndpoint 那条路；只能像 host.cc 的
/// ApplyModule 一样自己调 JS。
///
/// 线程约定：调用方必须已经持 plugin_mu_，并且调之前先 JS_UpdateStackTop。
/// @returns 成功 true；失败时 *error 写可展示的原因（不抛、不泄漏异常）。
bool ReadShimReport(JSContext* ctx, Json* out, std::string* error) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "取不到 JS 全局对象";
    return false;
  }
  JSValue report_fn = JS_GetPropertyStr(ctx, global, "__dshShimReport");
  JS_FreeValue(ctx, global);
  if (JS_IsException(report_fn)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "读取 __dshShimReport 失败";
    return false;
  }
  if (!JS_IsFunction(ctx, report_fn)) {
    JS_FreeValue(ctx, report_fn);
    // 没装过 loader.js 的 context（例如只造了服务 context、还没渲染过）。
    *error = "该 context 里没有 __dshShimReport（loader.js 未装载）";
    return false;
  }
  JSValue report = JS_Call(ctx, report_fn, pluginhost::jsapi::Undefined(), 0, nullptr);
  JS_FreeValue(ctx, report_fn);
  if (JS_IsException(report)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "调用 __dshShimReport 抛异常";
    return false;
  }
  JSValue text = JS_JSONStringify(ctx, report, pluginhost::jsapi::Undefined(),
                                  pluginhost::jsapi::Undefined());
  JS_FreeValue(ctx, report);
  if (JS_IsException(text)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "loader 报告无法 JSON 序列化";
    return false;
  }
  if (!JS_IsString(text)) {
    JS_FreeValue(ctx, text);
    *error = "loader 报告序列化后不是字符串";
    return false;
  }
  const char* raw = JS_ToCString(ctx, text);
  if (raw == nullptr) {
    JS_FreeValue(ctx, text);
    *error = "loader 报告转字符串失败";
    return false;
  }
  std::string text_json(raw);
  JS_FreeCString(ctx, raw);
  JS_FreeValue(ctx, text);
  if (!Json::Parse(text_json, out).ok()) {
    *error = "loader 报告不是合法 JSON";
    return false;
  }
  return true;
}

/// 把 source 里名为 key 的字符串数组并进 out（去重后排序）。
/// 只收字符串元素：loader 的 report() 里这几个字段约定是名字清单。
void MergeStringArray(const Json& source, const char* key,
                      std::set<std::string>* out) {
  const Json* list = source.find(key);
  if (list == nullptr || !list->is_array()) return;
  for (const Json& item : list->array()) {
    if (item.is_string() && !item.as_string().empty()) {
      out->insert(item.as_string());
    }
  }
}

/// 把 source 里名为 key 的数组整体并进 out（元素按 JSON 文本去重）。
/// renderFailures 若由 loader 提供（对象数组），原样搬过来最省心。
void MergeJsonArray(const Json& source, const char* key, JsonArray* out,
                    std::set<std::string>* seen) {
  const Json* list = source.find(key);
  if (list == nullptr || !list->is_array()) return;
  for (const Json& item : list->array()) {
    const std::string text = item.dump();
    if (!seen->insert(text).second) continue;
    out->push_back(item);
  }
}

/// 汇总所有 context 的 loader 报告（模块注册表是**每个 context 一份**）。
///
/// 为什么聚合而不是只读一个：插件各自有独立 JSContext，loader.js 的模块
/// 注册表与 stubbed 清单也随之分裂；只读服务 context 会得到「什么都没装」的
/// 假象。这里把每个 context 的报告并起来，给出「整个宿主还缺哪些 shim」。
/// 字段严格按 report() 的形状：modules / entries / plugins / stubbed /
/// renderFailures（loader 没提供时是空数组，Flutter 侧按可空读）。
Json CollectLoaderReport(pluginhost::PluginHost* host) {
  std::set<std::string> modules;
  std::set<std::string> entries;
  std::set<std::string> plugins;
  std::set<std::string> stubbed;
  JsonArray render_failures;
  std::set<std::string> failures_seen;
  JsonArray contexts;
  JsonArray errors;

  auto visit = [&](const std::string& id, JSContext* ctx) {
    JS_UpdateStackTop(JS_GetRuntime(ctx));
    Json report;
    std::string error;
    if (!ReadShimReport(ctx, &report, &error)) {
      // 服务 context 往往只是建出来、没装 shim（渲染还没发生过）：这是常态，
      // 不是故障，别把它塞进 errors 里误导排查。插件 context 的失败才记。
      if (id.empty()) return;
      JsonObject row;
      row.emplace_back("id", Json(id));
      row.emplace_back("error", Json(error));
      errors.emplace_back(Json(std::move(row)));
      return;
    }
    MergeStringArray(report, "modules", &modules);
    MergeStringArray(report, "entries", &entries);
    MergeStringArray(report, "plugins", &plugins);
    MergeStringArray(report, "stubbed", &stubbed);
    MergeJsonArray(report, "renderFailures", &render_failures, &failures_seen);
    contexts.emplace_back(Json(id));
  };

  // 服务 context：渲染路径会往它里面装 shim，装了就有报告。
  if (host->context() != nullptr) visit(std::string(), host->context());
  for (const pluginhost::Manifest& manifest : host->List()) {
    JSContext* ctx = host->PluginContext(manifest.id);
    if (ctx == nullptr) continue;  // 已安装但没载入：没有 loader 状态
    visit(manifest.id, ctx);
  }

  auto to_array = [](const std::set<std::string>& src) {
    JsonArray out;
    out.reserve(src.size());
    for (const std::string& item : src) out.emplace_back(Json(item));
    return out;
  };

  JsonObject report;
  report.emplace_back("modules", Json(to_array(modules)));
  report.emplace_back("entries", Json(to_array(entries)));
  report.emplace_back("plugins", Json(to_array(plugins)));
  report.emplace_back("stubbed", Json(to_array(stubbed)));
  report.emplace_back("renderFailures", Json(std::move(render_failures)));
  // 诊断附加信息：聚合了哪些 context、哪些 context 读不到 loader 报告。
  report.emplace_back("contexts", Json(std::move(contexts)));
  report.emplace_back("errors", Json(std::move(errors)));
  return Json(std::move(report));
}

}  // namespace

/// 只读诊断端点（args 扁平，可带 {id?}）：回当前宿主里**已注册**的端点与设置
/// 命名空间。为什么需要它：本轮修的是「手工放入的插件没有 source.js，Load 直接
/// 失败」，验证「apply(ctx) 真的跑了」不能只看 ok=true，还要能看到 ctx.endpoint()
/// 注册出来的路径确实进了路由表。属于只加不改的旁路，不影响任何既有端点。
/// 声明放在 endpoints.cc 的注册处（它只 +2 行），所以这里必须是对外链接的
/// 普通函数，不能进匿名 namespace。
Status PluginEndpointsRpc(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/endpoints: 空返回值指针");
  }
  const std::string id = ArgString(args, "id", "pluginId");
  JsonArray endpoints;
  JsonArray namespaces;
  JsonArray logs;
  Json loader;
  {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      return Status::Error(
          ErrorCode::kUnsupported,
          "plugin/endpoints: 插件宿主还没装配（Engine::Start 没跑完或已 Stop）");
    }
    for (const std::string& path : host->Endpoints()) {
      // 给了 id 就只看 "<id>/" 前缀的项（约定插件端点以插件 id 开头）。
      if (!id.empty() && path.compare(0, id.size() + 1, id + "/") != 0) continue;
      endpoints.push_back(Json(path));
    }
    for (const std::string& ns : host->SettingsNamespaces()) {
      namespaces.push_back(Json(ns));
    }
    // 宿主最近的日志（含 ctx.log 的输出与编译/回退记录）。Android 上进程的
    // stderr 指向 /dev/null，logcat 拿不到这些行，只能从这里取。
    const std::int64_t want = args.get_int64("logs", 100);
    const std::size_t max_logs =
        want <= 0 ? std::size_t{0} : static_cast<std::size_t>(want);
    for (const std::string& line : host->RecentLogs(max_logs)) {
      logs.push_back(Json(line));
    }
    // loader.js 的 report()：模块注册表 / 条目 / 插件 / 被兜底成空对象的
    // stubbed 清单 / 渲染失败。日志只能说明「跑过什么」，看不到「缺什么」；
    // 缺 shim 时插件照样 apply 成功，只是拿到空对象——这条清单是唯一线索。
    // 与日志同一次持锁读取：QuickJS 的单线程约定下不能拆成两次。
    loader = CollectLoaderReport(host);
  }
  (*value)["endpoints"] = Json(std::move(endpoints));
  (*value)["settings"] = Json(std::move(namespaces));
  (*value)["logs"] = Json(std::move(logs));
  (*value)["loader"] = std::move(loader);
  // 插件 HTTP 路由（ctx.webServer）：与 ctx.endpoint 是两套不同的登记，
  // 客户端/探针要能分别看到「这个插件挂了几条真 HTTP 路由」。
  // 形状 "kind path"（如 "prefix /dsh-thinking-guard"），按登记顺序。
  // 放在 plugin_mu_ 之外读：DropPluginWebRoutes 用的是 Engine 自己的 web_mu_，
  // 两把锁不嵌套（登记路径是 plugin_mu_ -> web_mu_，这里只拿 web_mu_）。
  {
    JsonArray routes;
    for (const std::string& one : engine->PluginWebRoutesText(id)) {
      routes.push_back(Json(one));
    }
    (*value)["webRoutes"] = Json(std::move(routes));
  }

  // 可选：真的调一次插件端点（args 形如 {"path":"probe/sum","args":"{\"a\":1}"}）。
  // 为什么加：只看到注册表里有路径，不足以证明 handler 能跑；这条诊断路径让
  // 验证脚本能直接拿到 handler 的返回值，而不必给插件再造一个 HTTP 入口。
  const Json* call = args.find("call");
  if (call != nullptr && call->is_object()) {
    const std::string path = call->get_string("path");
    if (path.empty()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "plugin/endpoints: call.path 不能为空");
    }
    std::string args_json = call->get_string("args");
    std::string result_json;
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      return Status::Error(ErrorCode::kUnsupported,
                           "plugin/endpoints: 插件宿主还没装配");
    }
    const Status st = host->InvokeEndpoint(path, args_json, &result_json);
    Json call_value(JsonObject{});
    call_value["path"] = Json(path);
    call_value["ok"] = Json(st.ok());
    // result 是 handler 返回值的 JSON 文本（非对象时也原样给，便于排错）。
    call_value["result"] = Json(result_json);
    if (!st.ok()) call_value["error"] = Json(st.message());
    (*value)["call"] = std::move(call_value);
  }
  return Status();
}

// ---------------------------------------------------------------- plugin/slots

namespace {

/// 把源对象的一个成员原样拷进输出（成员不存在或是 null 时不写）。
/// 为什么要「不写」而不是写 null：报告的约定形状里，插件没传的字段
/// （key/priority/locale 都可能缺）就应当**不出现**，Flutter 侧按可空读。
void CopyMember(const Json& source, const char* key, JsonObject* out) {
  const Json* value = source.find(key);
  if (value == nullptr || value->is_null()) return;
  out->emplace_back(key, *value);
}

/// 在一个插件的 JSContext 里调 global.__dshCtxReport(id)，把返回值 dump 成 Json。
///
/// 为什么不用 host->InvokeEndpoint 那条路：登记表是 ctx-compat.js 的**全局函数**，
/// 不是插件用 ctx.endpoint() 注册的 RPC，走不到端点表。这里直接按 host.cc 里
/// ApplyModule 的同一套办法调 JS（取全局 -> 取函数 -> JS_Call -> JSON.stringify）。
///
/// 线程约定：调用方必须已经持 plugin_mu_，并且用该插件自己的 context；
/// 函数本身不刷新栈顶，那是调用方（PluginSlots）负责的事。
/// @returns 成功 true；失败时 *error 写可展示的原因，不抛、不泄漏异常。
bool ReadCtxReport(JSContext* ctx, const std::string& id, Json* out,
                   std::string* error) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "取不到 JS 全局对象";
    return false;
  }
  JSValue report_fn = JS_GetPropertyStr(ctx, global, "__dshCtxReport");
  JS_FreeValue(ctx, global);
  if (JS_IsException(report_fn)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "读取 __dshCtxReport 失败";
    return false;
  }
  if (!JS_IsFunction(ctx, report_fn)) {
    JS_FreeValue(ctx, report_fn);
    // 插件 context 里没装 ctx-compat（例如非原版插件的极简 context）。
    *error = "插件 context 里没有 __dshCtxReport（ctx-compat shim 未装载）";
    return false;
  }
  JSValue arg = JS_NewString(ctx, id.c_str());
  JSValue report = JS_Call(ctx, report_fn, pluginhost::jsapi::Undefined(), 1, &arg);
  JS_FreeValue(ctx, arg);
  JS_FreeValue(ctx, report_fn);
  if (JS_IsException(report)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "调用 __dshCtxReport 抛异常";
    return false;
  }
  if (JS_IsUndefined(report) || JS_IsNull(report)) {
    JS_FreeValue(ctx, report);
    // report() 对没登记过的 id 返回 null：插件载入了但没往 ctx-compat 里写东西。
    *error = "该插件没有在 ctx-compat 登记表里留下记录";
    return false;
  }
  JSValue text = JS_JSONStringify(ctx, report, pluginhost::jsapi::Undefined(),
                                  pluginhost::jsapi::Undefined());
  JS_FreeValue(ctx, report);
  if (JS_IsException(text)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "登记结果无法 JSON 序列化（可能含循环引用）";
    return false;
  }
  if (!JS_IsString(text)) {
    JS_FreeValue(ctx, text);
    *error = "登记结果序列化后不是字符串";
    return false;
  }
  const char* raw = JS_ToCString(ctx, text);
  if (raw == nullptr) {
    JS_FreeValue(ctx, text);
    *error = "登记结果转字符串失败";
    return false;
  }
  std::string text_json(raw);
  JS_FreeCString(ctx, raw);
  JS_FreeValue(ctx, text);
  if (!Json::Parse(text_json, out).ok()) {
    *error = "登记结果不是合法 JSON";
    return false;
  }
  return true;
}

/// 读一个插件安装目录里 lib/styles/ 下的 CSS 原文（path 相对插件目录）。
///
/// 为什么需要它：ui-theme 的令牌表（`--dsw-*` 的 `:root` / `body` /
/// `body[data-ds-dark-theme]` 段）在 0.0.1-rc.x 的客户端包里是**独立文件**——
/// tsdown 把 src/styles/*.css 原样 copy 到 lib/styles/，再由宿主侧的
/// `installThemeStyles` 注入，而不走 `meta().stylesheets`。所以
/// ReadStylesheets 拿不到它们；宿主（Flutter）要拿全量令牌只能按路径读盘。
///
/// 只对声明了 lib/styles 的插件调用（见 PluginSlots 里的判断），不对所有插件
/// 做额外 IO。
///
/// @param plugin_dir 插件安装目录（<plugins>/<id>）。
/// @param out 写 [{path, text}]，按文件名升序保证级联顺序稳定。
/// @returns 成功 true（没有 lib/styles 也算成功，*out 是空数组）。
bool ReadStyleFiles(const std::string& plugin_dir, Json* out) {
  *out = Json(JsonArray{});
  const fs::path styles = fs::path(plugin_dir) / "lib" / "styles";
  std::error_code ec;
  if (!fs::is_directory(styles, ec)) return true;
  std::vector<fs::path> files;
  for (fs::directory_iterator it(styles, ec), end; !ec && it != end; it.increment(ec)) {
    if (!it->is_regular_file(ec)) continue;
    if (it->path().extension() != ".css") continue;
    files.push_back(it->path());
  }
  std::sort(files.begin(), files.end());
  JsonArray sheets;
  for (const fs::path& file : files) {
    std::string text;
    std::ifstream in(file, std::ios::binary);
    if (!in) continue;
    text.assign(std::istreambuf_iterator<char>(in),
                std::istreambuf_iterator<char>());
    if (text.empty()) continue;
    JsonObject item;
    item.emplace_back("path", Json("lib/styles/" + Utf8Path(file.filename())));
    item.emplace_back("text", Json(std::move(text)));
    sheets.emplace_back(Json(std::move(item)));
  }
  *out = Json(std::move(sheets));
  return true;
}

/// 在一个插件的 JSContext 里调 global.__dshStylesheetsJson(id)，把插件自己
/// 发布的样式表取出来。
///
/// 为什么样式表必须从 bundle 自己取：CSS Module 的类名哈希（wAZXaW_bar /
/// nLMEza_bar）是**构建期**由打包器固定的，同一个包的不同版本哈希不同。
/// 宿主侧任何硬编码或预先落盘的副本在换版本后必然对不上——真机实测过：
/// 设备装的是 0.0.1-rc.1（nLMEza_*），仓库里冻结的是 0.2.2-rc.5 的
/// wAZXaW_*，于是界面上只有散落的纯文本。
///
/// loader.js 的 collectStylesheets 认两条来源（meta().stylesheets 与
/// document.head 里的 <style>），这里不区分，按数组原样透传。
///
/// 线程约定同 ReadCtxReport：调用方持 plugin_mu_ 且已 JS_UpdateStackTop。
/// @returns 成功 true（插件没有样式也算成功，*out 是空数组）；
///          失败时 *error 写可展示的原因。
bool ReadStylesheets(JSContext* ctx, const std::string& id, Json* out,
                     std::string* error) {
  *out = Json(JsonArray{});
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "取不到 JS 全局对象";
    return false;
  }
  JSValue fn = JS_GetPropertyStr(ctx, global, "__dshStylesheetsJson");
  JS_FreeValue(ctx, global);
  if (JS_IsException(fn)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "读取 __dshStylesheetsJson 失败";
    return false;
  }
  if (!JS_IsFunction(ctx, fn)) {
    JS_FreeValue(ctx, fn);
    *error = "插件 context 里没有 __dshStylesheetsJson（loader shim 未装载）";
    return false;
  }
  JSValue arg = JS_NewString(ctx, id.c_str());
  JSValue text = JS_Call(ctx, fn, pluginhost::jsapi::Undefined(), 1, &arg);
  JS_FreeValue(ctx, arg);
  JS_FreeValue(ctx, fn);
  if (JS_IsException(text)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    *error = "调用 __dshStylesheetsJson 抛异常";
    return false;
  }
  if (!JS_IsString(text)) {
    JS_FreeValue(ctx, text);
    *error = "样式表序列化后不是字符串";
    return false;
  }
  const char* raw = JS_ToCString(ctx, text);
  if (raw == nullptr) {
    JS_FreeValue(ctx, text);
    *error = "样式表转字符串失败";
    return false;
  }
  std::string payload(raw);
  JS_FreeCString(ctx, raw);
  JS_FreeValue(ctx, text);
  Json parsed;
  if (!Json::Parse(payload, &parsed).ok() || !parsed.is_array()) {
    *error = "样式表不是合法 JSON 数组";
    return false;
  }
  *out = std::move(parsed);
  return true;
}

}  // namespace

/// 只读诊断端点（args 扁平空 {}）：把每个已载入插件在 ctx-compat 里登记的
/// slot 元数据回给 Flutter。
///
/// 为什么需要它：插件 apply(ctx) 时调 ctx.slots.register({name,...}, Component)，
/// 登记结果只活在 JS 的 global.__dshCtxRegistry 里；Flutter 侧于是只知道
/// 「这个插件装上了」，不知道它往哪个槽位塞了组件，渲染器无从编排。
/// 本端点把「谁在哪个 slot 注册了什么」摊平成 JSON。
///
/// 只回 hasComponent=true 的条目：没有组件的 slot 只是一条声明，Flutter 拿它
/// 渲染不出任何东西；把它们混进清单会让渲染器对空槽位反复请求 plugin/render。
///
/// 线程安全（踩过坑，必须按这个顺序）：
///   1) 先 lock(engine->plugin_mutex())：QuickJS 的 JSRuntime 只能单线程访问，
///      而 RPC 分发在服务线程上；
///   2) 再拿**插件自己的** JSContext（不是服务 context：登记表在每个插件
///      context 的全局对象里）；
///   3) 调 JS 之前 JS_UpdateStackTop(JS_GetRuntime(ctx))：runtime 可能是在别的
///      线程上创建的，栈上界按创建时的栈顶算，不刷新会被误判成 stack overflow。
Status Engine::PluginSlots(const Json& args, Json* value, void* user) {
  (void)args;  // 扁平空参数：本端点不接受任何输入
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/slots: 空返回值指针");
  }
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/slots: user 为空");
  }
  JsonArray plugins;
  {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      return Status::Error(
          ErrorCode::kUnsupported,
          "plugin/slots: 插件宿主还没装配（Engine::Start 没跑完或已 Stop）");
    }
    for (const pluginhost::Manifest& manifest : host->List()) {
      JSContext* ctx = host->PluginContext(manifest.id);
      // 已安装但没载入（没有 context）就没有登记表可读，直接跳过。
      if (ctx == nullptr) continue;
      // 跨线程栈检查：必须在任何 JS_* 调用之前。
      JS_UpdateStackTop(JS_GetRuntime(ctx));

      JsonObject row;
      row.emplace_back("id", Json(manifest.id));

      // stylesheets：插件自己发布的 CSS 原文（见 ReadStylesheets 的说明）。
      // 必须在 ctx-compat 报告之前读：样式表来自 bundle 本身，与
      // 「有没有往 ctx-compat 登记东西」无关，失败分支也要带上。
      // 取不到不是致命错误：stylesheets 回空数组 + stylesheetsError 说明原因，
      // 让 Flutter 侧决定要不要退回到内置的基础令牌表。
      Json stylesheets;
      std::string styles_error;
      const bool has_styles =
          ReadStylesheets(ctx, manifest.id, &stylesheets, &styles_error);
      if (!has_styles) row.emplace_back("stylesheetsError", Json(styles_error));
      // 磁盘上的 lib/styles/*.css：ui-theme 的令牌表（:root / body 与暗色
      // body[data-ds-dark-theme] 覆盖）在 0.0.1-rc.x 的包里是独立文件，不进
      // meta().stylesheets。宿主把它合进级联才能拿到全量 --dsw-* 与暗色值。
      // 放在插件自己的 stylesheets 之前：令牌必须比组件样式先声明（同 CSS
      // 源码顺序），组件样式里的 var() 才能解析到。
      Json style_files(JsonArray{});
      const std::string plugins_dir = PluginsDir(engine);
      if (!plugins_dir.empty()) {
        ReadStyleFiles(Utf8Path(fs::path(plugins_dir) / manifest.id),
                       &style_files);
      }
      JsonArray merged;
      if (style_files.is_array()) {
        for (const Json& sheet : style_files.array()) merged.push_back(sheet);
      }
      if (has_styles && stylesheets.is_array()) {
        for (const Json& sheet : stylesheets.array()) merged.push_back(sheet);
      }
      row.emplace_back("stylesheets", Json(std::move(merged)));

      std::string error;
      Json report;
      if (!ReadCtxReport(ctx, manifest.id, &report, &error)) {
        // 读不到不是致命错误：清单里仍列出这个插件，附上原因，
        // 免得 Flutter 侧以为「插件根本不存在」。
        row.emplace_back("slots", Json(JsonArray{}));
        row.emplace_back("locales", Json(JsonArray{}));
        row.emplace_back("effects", Json(JsonArray{}));
        row.emplace_back("error", Json(error));
        plugins.emplace_back(Json(std::move(row)));
        continue;
      }

      // slots：只挑真有组件的。字段按报告原样透传，缺的不补。
      JsonArray slots;
      if (const Json* all = report.find("slots");
          all != nullptr && all->is_array()) {
        for (const Json& slot : all->array()) {
          if (!slot.get_bool("hasComponent", false)) continue;
          JsonObject item;
          CopyMember(slot, "name", &item);
          CopyMember(slot, "key", &item);
          CopyMember(slot, "id", &item);
          CopyMember(slot, "order", &item);
          CopyMember(slot, "priority", &item);
          CopyMember(slot, "locale", &item);
          // componentPath：真实的组件路径（"__dshSlots.<slug>"）。以前这里只回
          // slot 元数据，Flutter 侧只能按 id/key/name 自己推导；chat.node 这类
          // keyed slot 的 slug 用的是 key，同一 key（user/steering/assistant-step…）
          // 在 ui-chat 与 ui-conversation 下重名，靠 pluginId 才分得清 —— 猜错
          // 就渲染成空白。component 是同一路径的别名（探针/历史字段名）。
          CopyMember(slot, "componentPath", &item);
          CopyMember(slot, "factory", &item);
          CopyMember(slot, "published", &item);
          const Json* item_path = slot.find("componentPath");
          if (item_path != nullptr && item_path->is_string()) {
            item.emplace_back("component", *item_path);
          }
          item.emplace_back("hasComponent", Json(true));
          slots.emplace_back(Json(std::move(item)));
        }
      }
      row.emplace_back("slots", Json(std::move(slots)));

      // locales：登记过的字典命名空间（插件用 ctx.locale.register(ns, dict)）。
      const Json* locales = report.find("locales");
      if (locales != nullptr && locales->is_array()) {
        row.emplace_back("locales", *locales);
      } else {
        row.emplace_back("locales", Json(JsonArray{}));
      }

      // effects：ctx.effect(fn, label) 的 label 列表（诊断用，只留 label）。
      JsonArray effects;
      if (const Json* all = report.find("effects");
          all != nullptr && all->is_array()) {
        for (const Json& effect : all->array()) {
          JsonObject item;
          CopyMember(effect, "label", &item);
          effects.emplace_back(Json(std::move(item)));
        }
      }
      row.emplace_back("effects", Json(std::move(effects)));
      plugins.emplace_back(Json(std::move(row)));
    }
  }
  (*value)["plugins"] = Json(std::move(plugins));
  return Status();
}

// ---------------------------------------------------------------- plugin/install

Status Engine::PluginInstall(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/install: 空返回值指针");
  }
  const std::string spec = ArgString(args, "spec", "package");
  if (spec.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "参数错误：spec 不能为空（npm 包名或 github:owner/repo）");
  }
  const std::string plugins_dir = PluginsDir(engine);
  if (plugins_dir.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/install: 内核没有配置 home_dir，无法定位 plugins 目录");
  }
  // registry 允许调用方覆盖（企业内网镜像）；缺省用 npm 官方。
  const std::string registry = ArgString(args, "registry", "npmRegistry");

  pluginhost::FetchResult result;
  Status st = pluginhost::Install(spec, plugins_dir, registry, &result);
  if (!st) return Classify(st);

  const std::string entry =
      result.entry.empty() ? std::string("index.js") : result.entry;

  // 安装只是把文件放到盘上；不编译等于装了个不能跑的包。
  // 这里顺手把 entry 编成 plugin.bc，再热载入；两步失败都不影响安装结果
  // （文件已经在盘上，用户仍能看到/卸载），但错误要回给 UI。
  bool compiled = false;
  bool loaded = false;
  std::string compile_error;
  std::string load_error;
  CompileAndLoad(engine, result.id, result.name, result.dir, entry, result.version,
                 result.platform, result.inject, result.source, &compiled, &loaded,
                 &compile_error, &load_error);

  // 安装成功：回给客户端足够画一行的字段。dir 是绝对路径，便于「在文件里打开」。
  (*value)["id"] = Json(result.id);
  (*value)["dir"] = Json(result.dir);
  (*value)["version"] = Json(result.version);
  (*value)["entry"] = Json(entry);
  (*value)["spec"] = Json(spec);
  // 诊断：原版客户端插件在这里回 "web" 与它的 inject 清单；普通 Node 插件两空。
  (*value)["platform"] = Json(result.platform);
  (*value)["inject"] = Json(result.inject);
  // 编译/载入结果：compiled=false 表示没编成（或宿主未装配），loaded=false
  // 表示编了但没跑起来；客户端按这两个字段决定要不要显示 compileError/loadError。
  (*value)["compiled"] = Json(compiled);
  (*value)["loaded"] = Json(loaded);
  if (!compile_error.empty()) (*value)["compileError"] = Json(compile_error);
  if (!load_error.empty()) (*value)["loadError"] = Json(load_error);
  return Status();
}

// ---------------------------------------------------------------- plugin/uninstall

Status Engine::PluginUninstall(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/uninstall: 空返回值指针");
  }
  const std::string id = ArgString(args, "id", "pluginId");
  if (id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "参数错误：id 不能为空");
  }
  const std::string plugins_dir = PluginsDir(engine);
  if (plugins_dir.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/uninstall: 内核没有配置 home_dir");
  }
  // 先从宿主卸载：目录马上要被删掉，留着已载入的 context 只会让人以为
  // 插件还在跑（它的端点/事件订阅仍在路由表里）。Unload 幂等，未载入也不报错。
  bool unloaded = false;
  if (engine != nullptr) {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    if (pluginhost::PluginHost* host = engine->plugin_host(); host != nullptr) {
      const Status un = host->Unload(id);
      unloaded = un.ok();
      if (!un.ok()) {
        // 卸载失败不阻塞删除：用户明确要求删，路由表里的残项在重装后会被覆盖。
        std::fprintf(stderr, "[plugin] unload %s on uninstall failed: %s\n",
                     id.c_str(), un.message().c_str());
      }
    }
  }
  const Status st = pluginhost::Uninstall(id, plugins_dir);
  if (!st) return Classify(st);
  (*value)["id"] = Json(id);
  (*value)["removed"] = Json(true);
  (*value)["unloaded"] = Json(unloaded);
  return Status();
}

// ---------------------------------------------------------------- plugin/list

Status Engine::PluginList(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/list: 空返回值指针");
  }
  const std::string plugins_dir = PluginsDir(engine);
  if (plugins_dir.empty()) {
    // 没有 home_dir 不是错误：回空清单，UI 仍然可用。
    (*value)["plugins"] = Json(JsonArray{});
    (*value)["dir"] = Json(std::string());
    return Status();
  }
  std::vector<pluginhost::InstalledPlugin> plugins;
  const Status st = pluginhost::ListInstalled(plugins_dir, &plugins);
  if (!st) return Classify(st);
  JsonArray items;
  items.reserve(plugins.size());
  for (const auto& plugin : plugins) {
    JsonObject row;
    row.emplace_back("id", Json(plugin.id));
    row.emplace_back("name", Json(plugin.name));
    row.emplace_back("version", Json(plugin.version));
    row.emplace_back("entry", Json(plugin.entry));
    row.emplace_back("source", Json(plugin.source));
    // 原版 DSH 客户端插件（package.json 有 dsh.client）的诊断投影：
    //   platform 如 "web"；inject 是 dsh.client.inject 的 JSON 文本（数组）。
    // 两者都可能为空 —— 空就是「不是原版客户端插件」或「该包没写」，不是错误。
    // 客户端据此显示「原版插件」标记，并能在排错时看到它声明的注入依赖。
    row.emplace_back("platform", Json(plugin.platform));
    row.emplace_back("inject", Json(plugin.inject));
    row.emplace_back("installedAt", Json(plugin.installed_at));
    row.emplace_back("dir", Json(plugin.dir));
    items.emplace_back(Json(std::move(row)));
  }
  (*value)["plugins"] = Json(std::move(items));
  (*value)["dir"] = Json(plugins_dir);
  return Status();
}

// ---------------------------------------------------------------- plugin/load

Status Engine::PluginLoad(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/load: 空返回值指针");
  }
  const std::string id = ArgString(args, "id", "pluginId");
  if (id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "参数错误：id 不能为空");
  }
  if (engine == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/load: user 为空");
  }
  // 整个 Compile/Load 过程必须在宿主线程上：持 plugin_mu_ 串行化。
  // 先在锁内取宿主指针：Stop() 持同一把锁 reset，所以锁内指针不会失效。
  pluginhost::LoadResult result;
  {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      return Status::Error(
          ErrorCode::kUnsupported,
          "plugin/load: 插件宿主还没装配（Engine::Start 没跑完或已 Stop）");
    }
    // 插件在 apply 期间就可能读数据（ctx.sessions / ctx.remote），先把数据桥
    // 的 Provider 装好；幂等，指针是 &engine->router_，只在这把锁内使用。
    if (!pluginhost::HasDataProvider()) {
      pluginhost::SetDataProvider(pluginhost::MakeRouterDataProvider(&engine->router_));
    }
    result = host->Load(id);
  }
  (*value)["id"] = Json(id);
  (*value)["ok"] = Json(result.ok);
  if (!result.ok) (*value)["error"] = Json(result.error);
  // 诊断：把该插件名下的端点打到 logcat。为什么需要：本轮修的是「手工放入的
  // 插件没有 source.js，Load 直接失败」，验证时不能只看 ok=true，还要确认
  // apply(ctx) 里 ctx.endpoint(...) 真的执行了（Endpoints() 里能查到这个路径）。
  // 约定端点名为 "<id>/..."，因此按前缀筛出属于本插件的项；不额外开 RPC。
  if (result.ok) {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    if (pluginhost::PluginHost* host = engine->plugin_host(); host != nullptr) {
      std::string joined;
      for (const std::string& path : host->Endpoints()) {
        if (path.compare(0, id.size() + 1, id + "/") != 0) continue;
        if (!joined.empty()) joined += ",";
        joined += path;
      }
      std::fprintf(stderr, "[plugin] load %s: ok (endpoints: %s)\n", id.c_str(),
                   joined.empty() ? "(none)" : joined.c_str());
    }
  }
  return Status();
}

// -------------------------------------------------------------- plugin/unload

Status Engine::PluginUnload(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/unload: 空返回值指针");
  }
  const std::string id = ArgString(args, "id", "pluginId");
  if (id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "参数错误：id 不能为空");
  }
  if (engine == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/unload: user 为空");
  }
  Status st;
  {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      return Status::Error(
          ErrorCode::kUnsupported,
          "plugin/unload: 插件宿主还没装配（Engine::Start 没跑完或已 Stop）");
    }
    st = host->Unload(id);
  }
  if (!st) return Classify(st);
  // 插件 HTTP 路由（ctx.webServer）：插件卸载后它的 handler 随 context 一起消失，
  // 内核路由表里必须同步摘掉，否则请求会打到一条指向死 context 的路由
  // （那会回 500 而不是 404 —— 语义错，还会刷错误日志）。这里不持 plugin_mu_
  // （DropPluginWebRoutes 用 Engine 自己的 web_mu_）。
  engine->DropPluginWebRoutes(id);
  // 幂等：未载入也算成功（客户端可以无脑重试）。
  (*value)["id"] = Json(id);
  (*value)["unloaded"] = Json(true);
  return Status();
}

// -------------------------------------------------------------- plugin/reload

Status Engine::PluginHotReload(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/reload: 空返回值指针");
  }
  const std::string id = ArgString(args, "id", "pluginId");
  if (id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "参数错误：id 不能为空");
  }
  if (engine == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/reload: user 为空");
  }
  // 先卸再载：Load 本身对已载入插件也是「先卸再载」，但显式 Unload 能把
  // 「旧 context 释放失败」这一步单独暴露出来，而不是被后面的编译错误盖掉。
  pluginhost::LoadResult result;
  {
    std::lock_guard<std::mutex> lock(engine->plugin_mutex());
    pluginhost::PluginHost* host = engine->plugin_host();
    if (host == nullptr) {
      return Status::Error(
          ErrorCode::kUnsupported,
          "plugin/reload: 插件宿主还没装配（Engine::Start 没跑完或已 Stop）");
    }
    const Status un = host->Unload(id);
    if (!un.ok()) {
      (*value)["id"] = Json(id);
      (*value)["ok"] = Json(false);
      (*value)["error"] = Json("卸载旧实例失败：" + un.message());
      return Status();
    }
    result = host->Load(id);
  }
  // 旧 context 已销毁 -> 旧路由全部失效；Load 时插件会重新登记（apply 里的
  // ctx.effect 会重新跑一遍）。先摘旧表，避免「热重载后路由表里留着两条」。
  engine->DropPluginWebRoutes(id);
  (*value)["id"] = Json(id);
  (*value)["ok"] = Json(result.ok);
  (*value)["reloaded"] = Json(result.ok);
  if (!result.ok) (*value)["error"] = Json(result.error);
  return Status();
}

}  // namespace dsh

#endif  // DSH_INSTALL_RPC_CORE