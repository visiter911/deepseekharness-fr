// SPDX-License-Identifier: Apache-2.0
// tools/webserver_probe.cc - real-device probe: ctx.webServer end to end.
//
// Why: three original plugins (dsh-live-tps / dsh-thinking-guard /
// dsh-custom-sysprompt) put their whole function on ctx.webServer.register.
// Before this round it was a stub: register returned a disposer and the kernel
// knew no routes, so the UI rendered but nothing worked. This probe proves the
// request really enters the kernel HTTP stack (Engine::HandleHttp), matches a
// plugin route, runs the handler inside the plugin context, and the response
// really comes back on the socket.
//
// Why a self-made plugin: the assertions need exact control (exact vs prefix
// boundary, Promise delay, custom header, routes gone after unload). The real
// plugin dsh-thinking-guard is used at the end to prove a real plugin mounts too.
//
// Why a real socket (dsh::Server) instead of calling Engine::HandleHttp:
//   * (g) cookie auth needs the full exchange token -> Set-Cookie -> request;
//   * (h) req.headers only carries everything on a real HTTP request.
//
// Usage (see tools/build_bridge_probe.ps1 section 11):
//   adb push webserver_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/webserver_probe
//   adb shell /data/local/tmp/webserver_probe
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <string>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/server.h"

namespace {

namespace fs = std::filesystem;

using dsh::Connection;
using dsh::Json;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

void WriteFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  out.close();
}

/// Recursively copy a directory (skip node_modules / .git).
bool CopyTree(const std::string& src, const std::string& dst,
              std::vector<std::string>* files, std::string* error) {
  std::error_code ec;
  fs::remove_all(dst, ec);
  ec.clear();
  fs::create_directories(dst, ec);
  if (ec) {
    if (error != nullptr) *error = "create " + dst + ": " + ec.message();
    return false;
  }
  for (fs::recursive_directory_iterator it(src, ec), end; !ec && it != end;
       it.increment(ec)) {
    const fs::path rel = fs::relative(it->path(), src, ec);
    if (ec) break;
    const std::string name = it->path().filename().string();
    if (it->is_directory(ec)) {
      if (name == "node_modules" || name == ".git") {
        it.disable_recursion_pending();
        continue;
      }
      fs::create_directories(dst / rel, ec);
      continue;
    }
    if (!it->is_regular_file(ec)) continue;
    std::error_code copy_ec;
    fs::create_directories((fs::path(dst) / rel).parent_path(), copy_ec);
    fs::copy_file(it->path(), fs::path(dst) / rel,
                  fs::copy_options::overwrite_existing, copy_ec);
    if (copy_ec) {
      if (error != nullptr) *error = "copy " + rel.string() + ": " + copy_ec.message();
      return false;
    }
    if (files != nullptr) files->push_back(rel.string());
  }
  return true;
}

struct HttpResult {
  std::string raw;
  int status = 0;
  std::string head;
  std::string body;
};

/// One raw HTTP round trip; returns the whole response bytes.
HttpResult HttpCall(std::uint16_t port, const std::string& request) {
  HttpResult out;
  dsh::ConnectOptions opts;
  opts.host = "127.0.0.1";
  opts.port = port;
  opts.timeout_ms = 5000;
  std::unique_ptr<Connection> conn;
  if (!dsh::Connect(opts, &conn).ok()) return out;
  conn->WriteAll(request.data(), request.size());
  char buf[8192];
  for (;;) {
    std::size_t n = 0;
    if (!conn->ReadSome(buf, sizeof(buf), &n).ok()) break;
    if (n == 0) break;
    out.raw.append(buf, n);
    const std::size_t head_end = out.raw.find("\r\n\r\n");
    if (head_end == std::string::npos) continue;
    const std::size_t cl_pos = out.raw.find("Content-Length: ");
    if (cl_pos == std::string::npos || cl_pos > head_end) break;
    const long long want = std::atoll(out.raw.c_str() + cl_pos + 16);
    if (static_cast<long long>(out.raw.size() - (head_end + 4)) >= want) break;
  }
  conn->Close();
  const std::size_t head_end = out.raw.find("\r\n\r\n");
  if (head_end != std::string::npos) {
    out.head = out.raw.substr(0, head_end);
    out.body = out.raw.substr(head_end + 4);
  }
  if (out.head.size() > 13) {
    const std::size_t space = out.head.find(' ');
    if (space != std::string::npos) out.status = std::atoi(out.head.c_str() + space + 1);
  }
  return out;
}

std::string GetRequest(const std::string& path, const std::string& cookie,
                       const std::string& extra_headers) {
  std::string req = "GET " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += extra_headers;
  req += "Connection: close\r\n\r\n";
  return req;
}

/// 探针自造插件：三条路由各钉住一个行为。
///
/// prefix 那条走 ctx.inject(['webServer'], ...)：这是 custom-sysprompt 的真实写法，
/// 所以它同时证明「inject 真能拿到 webServer 服务」，而不只是属性面存在。
const char kProbePlugin[] = R"DSHWS(
import { setTimeout as delay } from 'node:timers/promises'

export const name = 'probe-web'
export const inject = ['webServer']

export function apply(ctx) {
  const webServer = ctx.webServer
  // (a) 现场证据：把反射结果随响应带回去，不靠外部猜测。
  const wsType = typeof webServer
  const registerType = typeof webServer.register

  // (b) exact：GET /probe/echo
  ctx.effect(() => webServer.register({
    kind: 'exact',
    path: '/probe/echo',
    handler: (req, res) => {
      const body = JSON.stringify({
        ok: true,
        method: req.method,
        url: req.url,
        path: req.path,
        xprobe: req.headers['x-probe'] === undefined ? null : req.headers['x-probe'],
        host: req.headers['host'] === undefined ? null : req.headers['host'],
        wsType: wsType,
        registerType: registerType,
      })
      res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' })
      res.end(body)
    },
  }), 'probe-web: exact echo')

  // (d) prefix：走 ctx.inject 拿服务（custom-sysprompt 的真实写法）
  ctx.inject(['webServer'], (sub) => {
    sub.effect(() => sub.webServer.register({
      kind: 'prefix',
      path: '/probe/pfx',
      handler: (req, res) => {
        res.statusCode = 200
        res.setHeader('content-type', 'text/plain; charset=utf-8')
        res.end('prefix:' + req.path)
      },
    }), 'probe-web: prefix')
  })

  // (f) Promise：真的 await 100ms（node:timers/promises 后端是内核同步 sleep，
  //     所以「响应到达 >= 100ms」是可测硬事实）
  ctx.effect(() => webServer.register({
    kind: 'exact',
    path: '/probe/slow',
    handler: async (req, res) => {
      await delay(100)
      res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' })
      res.end(JSON.stringify({ ok: true, slow: true }))
    },
  }), 'probe-web: slow promise')
}
)DSHWS";

struct Rpc {
  bool ok = false;
  Json value;
  std::string error;
};

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string home = "/data/local/tmp/webserver_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);
  // thinking-guard 的 statePath() 读 DSH_HOME（缺省 ~/.dsh）：指到探针自己的 home，
  // 免得读真机上用户配置、也免得探针的写入落到用户目录。
  setenv("DSH_HOME", home.c_str(), 1);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-webserver";
  cfg.default_workspace_root = home + "/workspace";
  // 本探针完全不碰 LLM。

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }
  dsh::Server server(&engine, cfg.bind_host, 0);
  const Status listening = server.Start();
  if (!listening.ok()) {
    std::printf("server.Start 失败: %s\n", listening.message().c_str());
    engine.Stop();
    return 1;
  }
  const std::uint16_t port = server.port();
  std::printf("[0] 内核监听 127.0.0.1:%u（真 socket）\n", static_cast<unsigned>(port));

  // ---- 凭据交换 ----
  const HttpResult token_resp =
      HttpCall(port, GetRequest("/?token=probe-token-webserver", "", ""));
  Check(token_resp.status == 303, "GET /?token= -> 303（凭据交换）");
  std::string cookie;
  {
    const std::size_t at = token_resp.head.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = token_resp.head.find("\r\n", at);
      cookie = token_resp.head.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "Set-Cookie 拿到 " + cookie);
  if (cookie.empty()) {
    server.Stop();
    engine.Stop();
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }

  auto rpc = [&](const std::string& method, const std::string& args) -> Rpc {
    Rpc out;
    const std::string body =
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
        "\",\"payload\":{\"args\":" + args + "}}";
    std::string req = "POST /api/" + method + " HTTP/1.1\r\nHost: 127.0.0.1\r\n";
    req += "Cookie: " + cookie + "\r\nContent-Type: application/json\r\n";
    req += "Content-Length: " + std::to_string(body.size()) + "\r\n";
    req += "Connection: close\r\n\r\n" + body;
    const HttpResult resp = HttpCall(port, req);
    const std::size_t head_end = resp.raw.find("\r\n\r\n");
    if (head_end == std::string::npos) {
      out.error = "RPC 无响应（status " + std::to_string(resp.status) + "）";
      return out;
    }
    Json parsed;
    if (!Json::Parse(resp.raw.substr(head_end + 4), &parsed).ok()) {
      out.error = "RPC 响应不是 JSON";
      return out;
    }
    const Json* result = parsed.find("result");
    if (result == nullptr) {
      out.error = "RPC 无 result 字段";
      return out;
    }
    out.ok = result->get_bool("ok", false);
    if (out.ok) {
      const Json* value = result->find("value");
      if (value != nullptr) out.value = *value;
      return out;
    }
    const Json* error = result->find("error");
    if (error != nullptr) out.error = error->get_string("message");
    return out;
  };

  // 装插件：写 <plugins>/<id>/{index.js,manifest.json}，再 plugin/load
  // （与 plugin_tools_probe 同一套「手工放置 + Load 自愈编译」路径）。
  auto install_plugin = [&](const std::string& id, const char* source) -> bool {
    const std::string dir = home + "/plugins/" + id;
    WriteFile(dir + "/index.js", std::string(source));
    JsonObject manifest;
    manifest.emplace_back("id", Json(id));
    manifest.emplace_back("name", Json(id));
    manifest.emplace_back("version", Json(std::string("0.0.1")));
    manifest.emplace_back("entry", Json(std::string("index.js")));
    manifest.emplace_back("source", Json(std::string("local")));
    manifest.emplace_back("platform", Json(std::string("web")));
    manifest.emplace_back("inject", Json(std::string("[\"webServer\"]")));
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    const Rpc loaded = rpc("plugin/load", "{\"id\":\"" + id + "\"}");
    if (!loaded.ok) std::printf("    plugin/load %s: %s\n", id.c_str(), loaded.error.c_str());
    return loaded.ok;
  };

  // ===================================================== 装自造插件
  std::printf("\n[1] 自造插件 probe-web（exact + prefix + Promise 三条路由）\n");
  const bool installed = install_plugin("probe-web", kProbePlugin);
  Check(installed, "plugin/load 成功（apply 里 ctx.webServer.register 没抛）");
  if (!installed) {
    server.Stop();
    engine.Stop();
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }

  int web_route_count = 0;
  {
    const Rpc ep = rpc("plugin/endpoints", "{\"id\":\"probe-web\"}");
    const Json* routes = ep.value.find("webRoutes");
    if (routes != nullptr && routes->is_array()) {
      web_route_count = static_cast<int>(routes->array().size());
      std::printf("    plugin/endpoints 投影出的 webRoutes：");
      for (const Json& one : routes->array()) std::printf("[%s] ", one.as_string().c_str());
      std::printf("\n");
    }
  }
  Check(web_route_count == 3,
        "内核路由表里有 3 条插件路由（实测 " + std::to_string(web_route_count) + "）");

  // ===================================================== (b) exact 路由
  std::printf("\n[2] (b) exact 路由：GET /probe/echo\n");
  const HttpResult echo =
      HttpCall(port, GetRequest("/probe/echo", cookie, "x-probe: 1\r\n"));
  Check(echo.status == 200, "状态码 200（实测 " + std::to_string(echo.status) + "）");
  Json echo_body;
  (void)Json::Parse(echo.body, &echo_body);
  Check(echo_body.get_bool("ok", false), "响应体是 handler 写的 JSON（ok:true）");
  Check(echo_body.get_string("method") == "GET",
        "req.method == GET（实测 " + echo_body.get_string("method") + "）");
  Check(echo_body.get_string("url") == "/probe/echo", "req.url 是完整请求目标");

  // ===================================================== (a) 插件侧的 webServer 面
  std::printf("\n[3] (a) 插件里 ctx.webServer 不是空桩\n");
  Check(echo_body.get_string("wsType") == "object",
        "ctx.webServer 是对象（实测 typeof=" + echo_body.get_string("wsType") + "）");
  Check(echo_body.get_string("registerType") == "function",
        "ctx.webServer.register 是函数（实测 typeof=" + echo_body.get_string("registerType") +
            "）");

  // ===================================================== (h) 自定义请求头
  std::printf("\n[4] (h) req.headers 能读到自定义头\n");
  Check(echo_body.get_string("xprobe") == "1",
        "x-probe: 1 传到了 handler（实测 '" + echo_body.get_string("xprobe") + "'）");
  Check(!echo_body.get_string("host").empty(),
        "req.headers.host 非空（实测 '" + echo_body.get_string("host") + "'）");

  // ===================================================== (c) exact 不匹配前缀
  std::printf("\n[5] (c) exact 不匹配前缀：GET /probe/echo/extra\n");
  const HttpResult extra = HttpCall(port, GetRequest("/probe/echo/extra", cookie, ""));
  Check(extra.status == 404, "落 404（实测 " + std::to_string(extra.status) + "）");
  Check(extra.body.find("not-found") != std::string::npos,
        "404 体是内核既有的 not-found（实测 " + extra.body + "）");

  // ===================================================== (d) prefix 路由
  std::printf("\n[6] (d) prefix 路由：GET /probe/pfx/deep/path（服务经 ctx.inject 拿到）\n");
  const HttpResult prefix = HttpCall(port, GetRequest("/probe/pfx/deep/path", cookie, ""));
  Check(prefix.status == 200, "状态码 200（实测 " + std::to_string(prefix.status) + "）");
  Check(prefix.body == "prefix:/probe/pfx/deep/path",
        "handler 收到完整 path 并回了正文（实测 '" + prefix.body + "'）");

  // ===================================================== (f) Promise handler
  std::printf("\n[7] (f) handler 返回 Promise：GET /probe/slow（handler 内 await 100ms）\n");
  const auto slow_start = std::chrono::steady_clock::now();
  const HttpResult slow = HttpCall(port, GetRequest("/probe/slow", cookie, ""));
  const auto slow_elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::steady_clock::now() - slow_start);
  Json slow_body;
  (void)Json::Parse(slow.body, &slow_body);
  Check(slow.status == 200, "状态码 200（实测 " + std::to_string(slow.status) + "）");
  Check(slow_elapsed.count() >= 100,
        "响应在 >=100ms 后才到（实测 " + std::to_string(slow_elapsed.count()) +
            " ms；说明内核真的等 Promise settle 了）");
  Check(slow_body.get_bool("slow", false), "Promise resolve 之后写的正文完整");

  // ===================================================== (g) 未带 cookie 被拦
  std::printf("\n[8] (g) 未带 cookie 的插件路由请求\n");
  const HttpResult anonymous = HttpCall(port, GetRequest("/probe/echo", "", ""));
  Check(anonymous.status == 401, "被 401 拦掉（实测 " + std::to_string(anonymous.status) + "）");
  Check(anonymous.body.find("unauthenticated") != std::string::npos,
        "401 体是内核既有的 unauthenticated");

  // ===================================================== (e) 卸载后路由消失
  std::printf("\n[9] (e) 卸载插件后路由消失\n");
  {
    const Rpc unloaded = rpc("plugin/unload", "{\"id\":\"probe-web\"}");
    Check(unloaded.ok, "plugin/unload 成功");
  }
  const HttpResult after_unload = HttpCall(port, GetRequest("/probe/echo", cookie, ""));
  Check(after_unload.status == 404,
        "GET /probe/echo 落 404（实测 " + std::to_string(after_unload.status) + "）");
  {
    const Rpc ep = rpc("plugin/endpoints", "{}");
    const Json* routes = ep.value.find("webRoutes");
    int left = (routes != nullptr && routes->is_array())
                   ? static_cast<int>(routes->array().size())
                   : 0;
    Check(left == 0, "路由表已清空（残留 " + std::to_string(left) + "）");
  }

  // ===================================================== 原版插件收尾
  std::printf("\n[10] 原版 dsh-thinking-guard：真插件真挂路由\n");
  {
    const std::string src = "/data/local/tmp/dsh-thinking-guard";
    const std::string staging = home + "/staging/dsh-thinking-guard";
    std::vector<std::string> copied;
    std::string copy_error;
    if (!fs::is_regular_file(src + "/package.json", ec)) {
      Check(false, "设备上有 " + src + "/package.json（先 adb push 该插件目录）");
    } else if (!CopyTree(src, staging, &copied, &copy_error)) {
      Check(false, "复制 thinking-guard 副本失败: " + copy_error);
    } else {
      // 只改写副本的 package.json（内核按 main 选入口），.js 源码一字不动。
      JsonObject manifest;
      manifest.emplace_back("name", Json(std::string("dsh-thinking-guard")));
      manifest.emplace_back("version", Json(std::string("0.0.0-probe")));
      manifest.emplace_back("type", Json(std::string("module")));
      manifest.emplace_back("main", Json(std::string("index.js")));
      WriteFile(staging + "/package.json",
                Json(JsonObject(std::move(manifest))).dump() + "\n");
      const Rpc installed_real =
          rpc("plugin/install", "{\"spec\":\"local:" + staging + "\"}");
      Check(installed_real.ok, "plugin/install 成功（B 遍宿主入口）");
      if (!installed_real.ok) {
        std::printf("    install 错误：%s\n", installed_real.error.c_str());
      } else {
        const bool loaded_real = installed_real.value.get_bool("loaded", false);
        Check(loaded_real, "插件已载入（apply 跑完）");
        if (!loaded_real) {
          std::printf("    loadError：%s\n",
                      installed_real.value.get_string("loadError").c_str());
        } else {
          const Rpc ep = rpc("plugin/endpoints", "{\"id\":\"dsh-thinking-guard\"}");
          const Json* routes = ep.value.find("webRoutes");
          int hit_route = 0;
          std::string route_text;
          if (routes != nullptr && routes->is_array()) {
            for (const Json& one : routes->array()) {
              if (one.as_string().find("/dsh-thinking-guard") != std::string::npos) {
                ++hit_route;
                route_text = one.as_string();
              }
            }
          }
          Check(hit_route >= 1,
                "thinking-guard 的 prefix 路由进了内核路由表（实测 " +
                    std::to_string(hit_route) + " 条：" + route_text + "）");
          // 只打插件**自己声明支持**的 GET 路由：/state 与根路径 /（两者同分支），
          // 以及 /provider?providerId=...（它走 store.providerConfig，正常回 200）。
          // 不要去打 /rules 的 GET —— 那是 PUT/POST/DELETE 的路由，GET 时插件
          // 自己回 404「未知路径」，把它当 200 期望等于探针写错。
          struct ExpectedGet {
            const char* path;
            int status;
          };
          const ExpectedGet kRealGets[] = {
              {"/dsh-thinking-guard/state", 200},
              {"/dsh-thinking-guard/", 200},
              {"/dsh-thinking-guard/provider?providerId=deepseek", 200},
          };
          for (const ExpectedGet& one : kRealGets) {
            const HttpResult real = HttpCall(port, GetRequest(one.path, cookie, ""));
            Json body;
            (void)Json::Parse(real.body, &body);
            std::printf("    GET %s -> %d %s\n", one.path, real.status,
                        real.body.size() > 160 ? (real.body.substr(0, 160) + "...").c_str()
                                               : real.body.c_str());
            Check(real.status == one.status,
                  std::string("真插件 ") + one.path + " 回 " + std::to_string(one.status) +
                      "（实测 " + std::to_string(real.status) + "）");
            Check(!real.body.empty() && real.body.find("{") != std::string::npos,
                  std::string("响应是插件自己写的 JSON（") + one.path + "）");
          }
          const Rpc unloaded_real = rpc("plugin/unload", "{\"id\":\"dsh-thinking-guard\"}");
          Check(unloaded_real.ok, "原版插件卸载成功");
          const HttpResult gone =
              HttpCall(port, GetRequest("/dsh-thinking-guard/state", cookie, ""));
          Check(gone.status == 404,
                "卸载后真插件路由也消失（实测 " + std::to_string(gone.status) + "）");
        }
      }
    }
  }

  // ============================================= 第二个原版插件：dsh-live-tps
  //
  // 它比 thinking-guard 更挑：handler 里 new URL(req.url) + searchParams，
  // 并且 res.writeHead(200, {...}) 带数字 content-length（Buffer.byteLength）。
  // 挂上就说明「prefix 匹配 + req.url 带 query + 数字头值」这条链是通的。
  std::printf("\n[11] 原版 dsh-live-tps：GET /live-tps/v1/stats\n");
  {
    const std::string src = "/data/local/tmp/dsh-live-tps";
    const std::string staging = home + "/staging/dsh-live-tps";
    std::vector<std::string> copied;
    std::string copy_error;
    if (!fs::is_regular_file(src + "/package.json", ec)) {
      Check(false, "设备上有 " + src + "/package.json（先 adb push 该插件目录）");
    } else if (!CopyTree(src, staging, &copied, &copy_error)) {
      Check(false, "复制 live-tps 副本失败: " + copy_error);
    } else {
      JsonObject manifest;
      manifest.emplace_back("name", Json(std::string("dsh-live-tps")));
      manifest.emplace_back("version", Json(std::string("0.0.0-probe")));
      manifest.emplace_back("type", Json(std::string("module")));
      manifest.emplace_back("main", Json(std::string("index.js")));
      WriteFile(staging + "/package.json",
                Json(JsonObject(std::move(manifest))).dump() + "\n");
      const Rpc installed_tps =
          rpc("plugin/install", "{\"spec\":\"local:" + staging + "\"}");
      Check(installed_tps.ok, "plugin/install 成功（B 遍宿主入口）");
      if (!installed_tps.ok) {
        std::printf("    install 错误：%s\n", installed_tps.error.c_str());
      } else {
        const bool loaded_tps = installed_tps.value.get_bool("loaded", false);
        Check(loaded_tps, "插件已载入（apply 跑完）");
        if (!loaded_tps) {
          std::printf("    loadError：%s\n",
                      installed_tps.value.get_string("loadError").c_str());
        } else {
          const Rpc ep = rpc("plugin/endpoints", "{\"id\":\"dsh-live-tps\"}");
          const Json* routes = ep.value.find("webRoutes");
          std::string route_text;
          if (routes != nullptr && routes->is_array()) {
            for (const Json& one : routes->array()) route_text += "[" + one.as_string() + "]";
          }
          Check(routes != nullptr && routes->is_array() && !routes->array().empty(),
                "live-tps 的路由进了内核路由表（实测：" + route_text + "）");
          for (const char* path : {"/live-tps/v1/stats", "/live-tps/v1/search"}) {
            const HttpResult real = HttpCall(port, GetRequest(path, cookie, ""));
            std::printf("    GET %s -> %d %s\n", path, real.status,
                        real.body.size() > 140 ? (real.body.substr(0, 140) + "...").c_str()
                                               : real.body.c_str());
            Check(real.status == 200, std::string("真插件 ") + path + " 回 200（实测 " +
                                          std::to_string(real.status) + "）");
            Check(!real.body.empty() && real.body.find("{") != std::string::npos,
                  std::string("响应是插件自己写的 JSON（") + path + "）");
          }
          const Rpc unloaded_tps = rpc("plugin/unload", "{\"id\":\"dsh-live-tps\"}");
          Check(unloaded_tps.ok, "live-tps 卸载成功");
          Check(HttpCall(port, GetRequest("/live-tps/v1/stats", cookie, "")).status == 404,
                "卸载后 live-tps 路由也消失");
        }
      }
    }
  }

  server.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
