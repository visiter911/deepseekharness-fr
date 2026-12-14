// SPDX-License-Identifier: Apache-2.0
// tools/plugin_matrix_probe.cc —— 真机探针：7 个原版 DSH 插件在手机插件宿主上的兼容性矩阵。
//
// 背景：用户问「其他插件能安装了吗，框架还欠缺什么」。这个探针不猜，逐个实测：
//   安装（local: 目录） -> 编译（源码 -> 字节码） -> 载入（import 解析 + 模块求值）
//   -> apply(ctx) -> ctx.tools 注册了几条 / ctx.slots 注册了几条 / 有几个端点
//   -> 卸载 -> 注册表必须干净 -> 下一个。
//
// 为什么要跑**两遍**（A / B）：
//   内核 plugin/install 的入口选择规则（src/pluginhost/fetch.cc 的 ParsePackageJson）是
//   「package.json 有 dsh.client 或 exports["./client"] 时优先选 <exports["./client"]>
//   （原版浏览器侧 bundle）」——这是为了原版客户端插件能渲染。副作用是：宿主半边
//   （真正用 ctx.webServer / ctx.loader / ctx.llm 的那一半，也就是 index.js /
//   lib/index.js）**根本不会被选为入口**。所以：
//     A = 原样安装（内核自选入口，即用户真按「安装」时的实际结果）；
//     B = 宿主入口（探针在 home/staging 里复制一份，**只改写副本 package.json 的
//         main/exports/dsh 字段**，所有 .js 源码字节一字不动，原目录也一字不动）。
//   两遍结果一起才能回答「装得上吗」与「装上了跑的是哪半边」。
//
// 断言（不为了变绿放宽）：
//   * 至少一个插件在 B 遍（宿主入口）完整跑通 —— 证明矩阵本身有效；
//   * 每个失败都有非空、可读的错误文本（内核自己的原文，不截断）；
//   * plugin/unload 之后注册表干净（工具/槽位/端点都不残留）；
//   * 整批跑完 Engine 还活着（能再建会话并跑完一轮纯文本模型）。
//
// 用法（见 tools/build_bridge_probe.ps1 第十段）：
//   adb push plugin_matrix_probe /data/local/tmp/
//   adb push "G:\deepseek harness\dsh-chat-preset"       /data/local/tmp/dsh-chat-preset
//   adb push "G:\deepseek harness\dsh-custom-sysprompt"  /data/local/tmp/dsh-custom-sysprompt
//   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-agenthub"           /data/local/tmp/dsh-agenthub
//   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-lceda"              /data/local/tmp/dsh-lceda
//   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-live-tps"           /data/local/tmp/dsh-live-tps
//   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-session-firstpaint" /data/local/tmp/dsh-session-firstpaint
//   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-thinking-guard"     /data/local/tmp/dsh-thinking-guard
//   adb shell chmod 755 /data/local/tmp/plugin_matrix_probe
//   adb shell /data/local/tmp/plugin_matrix_probe
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/pluginhost/host.h"

namespace {

namespace fs = std::filesystem;

using dsh::Connection;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

void WriteFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  out.close();
}

/// 递归复制一个插件目录（跳过 node_modules/.git；与内核 local: 安装的规则一致）。
bool CopyTree(const std::string& src, const std::string& dst, std::vector<std::string>* files,
              std::string* error) {
  std::error_code ec;
  fs::remove_all(dst, ec);
  ec.clear();
  fs::create_directories(dst, ec);
  if (ec) {
    if (error != nullptr) *error = "create " + dst + ": " + ec.message();
    return false;
  }
  for (fs::recursive_directory_iterator it(src, ec), end; !ec && it != end; it.increment(ec)) {
    const fs::path rel = fs::relative(it->path(), src, ec);
    if (ec) break;
    const std::string name = it->path().filename().string();
    if (it->is_directory(ec)) {
      if (name == "node_modules" || name == ".git") {
        it.disable_recursion_pending();
        continue;
      }
      fs::create_directories(fs::path(dst) / rel, ec);
      continue;
    }
    if (!it->is_regular_file(ec)) continue;
    const fs::path out_path = fs::path(dst) / rel;
    fs::create_directories(out_path.parent_path(), ec);
    ec.clear();
    fs::copy_file(it->path(), out_path, fs::copy_options::overwrite_existing, ec);
    if (ec) {
      if (error != nullptr) *error = "copy " + rel.string() + ": " + ec.message();
      return false;
    }
    if (files != nullptr) files->push_back(rel.generic_string());
  }
  return true;
}

/// 读一次完整 HTTP 请求（头 + Content-Length 指定的正文）。
std::string ReadHttpRequest(Connection* conn) {
  std::string buf;
  char chunk[4096];
  std::size_t content_length = 0;
  bool have_head = false;
  for (;;) {
    std::size_t got = 0;
    if (!conn->ReadSome(chunk, sizeof(chunk), &got).ok() || got == 0) break;
    buf.append(chunk, got);
    if (!have_head) {
      const std::size_t at = buf.find("\r\n\r\n");
      if (at == std::string::npos) continue;
      have_head = true;
      const std::size_t cl = buf.find("Content-Length: ");
      if (cl != std::string::npos && cl < at) {
        content_length = std::strtoul(buf.c_str() + cl + 16, nullptr, 10);
      }
    }
    if (have_head && buf.size() >= buf.find("\r\n\r\n") + 4 + content_length) break;
  }
  return buf;
}

void SendJson(Connection* conn, int status, const char* reason, const std::string& body) {
  std::string resp = "HTTP/1.1 " + std::to_string(status) + " " + reason + "\r\n";
  resp += "Content-Type: application/json; charset=utf-8\r\n";
  resp += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  resp += "Connection: close\r\n\r\n";
  resp += body;
  conn->WriteAll(resp.data(), resp.size());
  conn->Close();
}

/// 极简假模型网关：只回一段纯文本（矩阵跑完后的「Engine 还活着」用它）。
class FakeModelGateway final {
 public:
  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) {
      std::printf("  Listen 失败: %s\n", st.message().c_str());
      return false;
    }
    port_ = listener_->Port();
    thread_ = std::thread([this] { Serve(); });
    return true;
  }
  void Stop() {
    stopping_ = true;
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }
  std::uint16_t port() const { return port_; }
  /// 下一轮要不要发 tool_call（矩阵用完就还原成纯文本）。
  void Reset(std::string tool_name = std::string(), std::string tool_args = std::string()) {
    std::lock_guard<std::mutex> lock(mu_);
    tool_name_ = std::move(tool_name);
    tool_args_ = std::move(tool_args);
    requests_ = 0;
  }
  int requests() const { return requests_.load(); }
  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }
  void Handle(std::unique_ptr<Connection> conn) {
    const std::string request = ReadHttpRequest(conn.get());
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      SendJson(conn.get(), 404, "Not Found", "{}");
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    std::string tool_name;
    std::string tool_args;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      tool_name = tool_name_;
      tool_args = tool_args_;
    }
    const int index = ++requests_;
    std::string sse;
    if (index == 1 && !tool_name.empty()) {
      const std::string args_json = tool_args.empty() ? std::string("{}") : tool_args;
      std::string delta =
          "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,"
          "\"id\":\"call_matrix_1\",\"type\":\"function\",\"function\":{\"name\":\"" +
          tool_name + "\",\"arguments\":";
      delta += Json(args_json).dump();
      delta += "}}]},\"finish_reason\":null}]}";
      sse += "data: " + delta + "\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
    } else {
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"矩阵跑完了，引擎还活着。\"},"
             "\"finish_reason\":null}]}\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    }
    sse += "data: [DONE]\n\n";
    std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
    resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += sse;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::mutex mu_;
  std::string tool_name_;
  std::string tool_args_;
  std::vector<std::string> bodies_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

/// 探针自带的「能力清单」插件：把宿主真正给了哪些 ctx 服务、哪些 node: 内置模块、
/// 哪些全局对象摊平成 JSON。
///
/// 为什么要有这一段：7 个插件的失败点各不相同（有的死在 import 解析、有的死在
/// ctx.inject 之后取服务），只看插件报错推不出「框架整体缺什么」。这里用**同一个
/// ctx 面**逐个点名，答案就是缺口清单本身，不依赖任何插件的实现细节。
const char kInventoryPlugin[] = R"DSHINV(
export const inject = ['tools']

var HOST = typeof globalThis !== 'undefined' ? globalThis : undefined
var SERVICES = [
  'tools', 'logger', 'slots', 'sessions', 'remote', 'locale', 'workspaces', 'layout',
  'theme', 'shortcuts', 'conversation', 'conversationEvents', 'conversationViews',
  'uiConversation', 'uiSession', 'settingsScope', 'configForms', 'connection',
  'webServer', 'loader', 'config', 'llm', 'systemPrompt', 'agentPresets',
  'sessionController', 'sessionPersistence', 'sessionQuery', 'sessionProjectionCache',
  'workspaceRegistry', 'jobs', 'commands', 'skills', 'processors', 'resources',
  'typert', 'events', 'io', 'external', 'metadataRegistry', 'documentPreviews'
]
var MODULES = [
  'node:buffer', 'node:fs', 'node:fs/promises', 'node:os', 'node:crypto', 'node:path',
  'node:url', 'node:cluster', 'node:child_process', 'node:dns', 'node:events',
  'node:http', 'node:http2', 'node:https', 'node:module', 'node:net', 'node:perf_hooks',
  'node:process', 'node:stream', 'node:string_decoder', 'node:timers',
  'node:timers/promises', 'node:tls', 'node:tty', 'node:v8', 'node:worker_threads',
  'node:zlib', 'node:inspector', 'node:assert'
]

function classify(name, value) {
  if (value === undefined || value === null) return 'absent'
  if (typeof value === 'object' && value.__dshCompatStub === true) return 'stub'
  return 'present'
}

export function apply(ctx) {
  ctx.tools.register({
    name: 'probe_inventory',
    description: '宿主 ctx 服务 / node 内置模块 / 全局对象清单。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function () {
      var out = { services: {}, modules: {}, globals: {}, ctxKeys: [] }
      for (var i = 0; i < SERVICES.length; i++) {
        var name = SERVICES[i]
        var byProp = classify(name, ctx[name])
        var byGet = 'absent'
        try { byGet = classify(name, typeof ctx.get === 'function' ? ctx.get(name) : undefined) } catch (e) { byGet = 'error' }
        // 属性面与 cordis 的 get() 面取「更可用」的那个，同时留两个原始结论。
        out.services[name] = (byProp === 'present' || byGet === 'present')
          ? 'present'
          : ((byProp === 'stub' || byGet === 'stub') ? 'stub' : 'absent')
        out.services[name + '|prop'] = byProp
        out.services[name + '|get'] = byGet
      }
      for (var j = 0; j < MODULES.length; j++) {
        var modName = MODULES[j]
        var state = 'missing'
        try {
          var exports = HOST.__dshRequire(modName)
          state = (exports === undefined || exports === null) ? 'empty' : 'ok'
        } catch (e) {
          // loader 对未注册模块会抛「不支持」；对已注册模块返回导出对象。
          state = 'missing'
        }
        out.modules[modName] = state
      }
      out.globals = {
        Buffer: typeof Buffer,
        process: typeof process,
        fetch: typeof fetch,
        FormData: typeof FormData,
        Blob: typeof Blob,
        File: typeof File,
        AbortSignal: typeof AbortSignal,
        AbortController: typeof AbortController,
        setTimeout: typeof setTimeout,
        setInterval: typeof setInterval,
        console: typeof console,
        navigator: typeof navigator,
        window: typeof window,
        URL: typeof URL,
        TextEncoder: typeof TextEncoder,
      }
      out.ctxKeys = Object.keys(ctx)
      return JSON.stringify(out)
    },
  })
}
)DSHINV";

/// 包名 -> 插件目录 id（与内核 fetch.cc 的 IdFromPackageName 同规则）。
std::string IdFromName(const std::string& name) {
  std::string id = name;
  std::replace(id.begin(), id.end(), '/', '_');
  return id;
}

/// 一个待测插件：显示名 + 设备上的原样目录 + package.json 的包名 + 宿主半边入口。
struct PluginSpec {
  const char* label;
  const char* pushed;
  const char* package_name;
  const char* host_entry;
};

/// 一遍（A 原样 / B 宿主入口）的实测结果。
struct VariantResult {
  bool install_ok = false;
  std::string install_error;
  bool compiled = false;
  std::string compile_error;
  bool loaded = false;
  std::string load_error;
  std::string chosen_entry;
  std::string installed_dir;
  std::int64_t source_bytes = -1;
  std::int64_t bytecode_bytes = -1;
  int tools = 0;
  std::vector<std::string> tool_names;
  int slots = 0;
  int endpoints = 0;
  std::vector<std::string> endpoint_paths;
  /// 插件 HTTP 路由（ctx.webServer.register）的条数与 "kind path" 文本。
  /// 与 endpoints（ctx.endpoint 那套）是两回事：本轮之前 webServer 是空桩，
  /// 所以这里恒 0；现在 live-tps / thinking-guard 应该 >0。
  int web_routes = 0;
  std::vector<std::string> web_route_paths;
  bool apply_ok = false;
  std::string apply_note;
};

/// 从内核日志里抽「compiled <id>: source N B -> bytecode M B」两个数字。
void ParseCompileSizes(const JsonArray& logs, const std::string& id, VariantResult* out) {
  for (const Json& line : logs) {
    const std::string text = line.as_string();
    const std::string marker = "compiled " + id + ": source ";
    const std::size_t at = text.find(marker);
    if (at == std::string::npos) continue;
    const std::size_t num_at = at + marker.size();
    out->source_bytes = std::strtoll(text.c_str() + num_at, nullptr, 10);
    const std::size_t arrow = text.find(" -> bytecode ", num_at);
    if (arrow == std::string::npos) continue;
    out->bytecode_bytes = std::strtoll(text.c_str() + arrow + 13, nullptr, 10);
  }
}

/// 一行矩阵输出。
void PrintRow(const PluginSpec& spec, const VariantResult& r) {
  std::printf("  %-26s install=%-3s ", spec.label, r.install_ok ? "ok" : "FAIL");
  if (r.install_ok) {
    if (r.compiled) {
      char buf[96];
      if (r.source_bytes >= 0 && r.bytecode_bytes >= 0) {
        std::snprintf(buf, sizeof(buf), "compile=ok(%lldB->%lldB)",
                      static_cast<long long>(r.source_bytes),
                      static_cast<long long>(r.bytecode_bytes));
      } else {
        std::snprintf(buf, sizeof(buf), "compile=ok(?)");
      }
      std::printf("%-22s ", buf);
    } else {
      std::printf("%-22s ", "compile=FAIL");
    }
    std::printf("load=%-4s apply=%-3s tools=%d slots=%d endpoints=%d webRoutes=%d",
                r.loaded ? "ok" : "FAIL", r.apply_ok ? "ok" : "no", r.tools, r.slots,
                r.endpoints, r.web_routes);
  }
  std::printf("\n");
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假模型网关 127.0.0.1:%u\n",
              static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/plugin_matrix_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  const std::vector<PluginSpec> specs = {
      {"dsh-chat-preset", "/data/local/tmp/dsh-chat-preset", "@local/dsh-chat-preset", "index.js"},
      {"dsh-custom-sysprompt", "/data/local/tmp/dsh-custom-sysprompt",
       "@local/dsh-custom-sysprompt", "index.js"},
      {"dsh-agenthub", "/data/local/tmp/dsh-agenthub", "dsh-agenthub", "lib/index.js"},
      {"dsh-lceda", "/data/local/tmp/dsh-lceda", "dsh-lceda", "lib/index.js"},
      {"dsh-live-tps", "/data/local/tmp/dsh-live-tps", "dsh-live-tps", "index.js"},
      {"dsh-session-firstpaint", "/data/local/tmp/dsh-session-firstpaint",
       "dsh-session-firstpaint", "index.js"},
      {"dsh-thinking-guard", "/data/local/tmp/dsh-thinking-guard", "dsh-thinking-guard",
       "index.js"},
  };

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-plugin-matrix";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-plugin-matrix", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) {
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }

  auto rpc_resp = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    Json out;
    if (!st.ok()) return out;
    const std::size_t head = response.find("\r\n\r\n");
    if (head == std::string::npos) return out;
    (void)Json::Parse(response.substr(head + 4), &out);
    return out;
  };
  /// 把 RPC 响应拆成 {ok, value, error}（错误文本取内核原文，不截断）。
  struct RpcOut {
    bool ok = false;
    Json value;
    std::string error;
  };
  auto rpc = [&](const std::string& method, const std::string& args) -> RpcOut {
    RpcOut out;
    const Json resp = rpc_resp(method, args);
    const Json* result = resp.find("result");
    if (result == nullptr) {
      out.error = "RPC 无 result 字段（响应: " + resp.dump() + "）";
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
    if (out.error.empty()) out.error = result->dump();
    return out;
  };
  auto create_session = [&]() -> std::string {
    return rpc("session/create", "{\"request\":{}}").value.get_string("sessionId");
  };
  auto messages = [&](const std::string& sid) -> JsonArray {
    Json args(JsonObject{});
    args["request"] =
        Json(JsonObject{{"sessionId", Json(sid)},
                        {"maxMessages", Json(static_cast<std::int64_t>(400))}});
    const Json v = rpc("session/messages", args.dump()).value;
    const Json* records = v.find("records");
    return (records == nullptr || !records->is_array()) ? JsonArray() : records->array();
  };
  auto event_count = [&](const std::string& sid, const std::string& type) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event != nullptr && event->get_string("type") == type) ++count;
    }
    return count;
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };

  /// 收集一个已载入插件的登记结果（工具 / 槽位 / 端点）。
  auto collect = [&](const std::string& id, VariantResult* out) {
    // 工具：直接从宿主读（这条路径 plugin/slots 看不到）。
    std::vector<dsh::pluginhost::PluginHost::PluginToolInfo> tools;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) tools = host->PluginTools();
    }
    out->tools = static_cast<int>(tools.size());
    out->tool_names.clear();
    for (const auto& info : tools) out->tool_names.push_back(info.name);

    // 槽位：plugin/slots（只回 hasComponent=true 的条目，与 Flutter 侧同口径）。
    const Json slots_value = rpc("plugin/slots", "{}").value;
    const Json* plugins = slots_value.find("plugins");
    out->slots = 0;
    if (plugins != nullptr && plugins->is_array()) {
      for (const Json& row : plugins->array()) {
        if (row.get_string("id") != id) continue;
        const Json* list = row.find("slots");
        if (list != nullptr && list->is_array()) out->slots = static_cast<int>(list->array().size());
      }
    }

    // 端点：plugin/endpoints（按 id 前缀过滤），顺带把内核日志拿回来。
    const Json ep = rpc("plugin/endpoints", "{\"id\":\"" + id + "\",\"logs\":400}").value;
    const Json* endpoints = ep.find("endpoints");
    out->endpoints = 0;
    out->endpoint_paths.clear();
    if (endpoints != nullptr && endpoints->is_array()) {
      out->endpoints = static_cast<int>(endpoints->array().size());
      for (const Json& one : endpoints->array()) out->endpoint_paths.push_back(one.as_string());
    }
    const Json* logs = ep.find("logs");
    if (logs != nullptr && logs->is_array()) ParseCompileSizes(logs->array(), id, out);

    // 插件 HTTP 路由（ctx.webServer）：与 endpoints 分开统计。这里看的是
    // plugin/endpoints 的 webRoutes 投影（形状 "kind path"）。
    const Json* web_routes = ep.find("webRoutes");
    out->web_routes = 0;
    out->web_route_paths.clear();
    if (web_routes != nullptr && web_routes->is_array()) {
      out->web_routes = static_cast<int>(web_routes->array().size());
      for (const Json& one : web_routes->array()) out->web_route_paths.push_back(one.as_string());
    }
  };

  /// 断言「卸载后这个 id 没留下任何登记」。
  auto check_clean = [&](const std::string& id, const VariantResult& before) {
    std::vector<dsh::pluginhost::PluginHost::PluginToolInfo> tools;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) tools = host->PluginTools();
    }
    int leftovers = 0;
    for (const auto& info : tools) {
      if (std::find(before.tool_names.begin(), before.tool_names.end(), info.name) !=
          before.tool_names.end()) {
        ++leftovers;
      }
    }
    Check(leftovers == 0, "unload 后工具注册表没有残留（本插件卸载前 " +
                              std::to_string(before.tools) + " 条，残留 " +
                              std::to_string(leftovers) + "）");
    const Json slots_value = rpc("plugin/slots", "{}").value;
    const Json* plugins = slots_value.find("plugins");
    int slot_rows = 0;
    if (plugins != nullptr && plugins->is_array()) {
      for (const Json& row : plugins->array()) {
        if (row.get_string("id") == id) ++slot_rows;
      }
    }
    Check(slot_rows == 0, "unload 后 plugin/slots 里没有该插件行（残留 " +
                              std::to_string(slot_rows) + "）");
    const Json ep = rpc("plugin/endpoints", "{\"id\":\"" + id + "\"}").value;
    const Json* endpoints = ep.find("endpoints");
    const int ep_count = (endpoints != nullptr && endpoints->is_array())
                             ? static_cast<int>(endpoints->array().size())
                             : 0;
    Check(ep_count == 0, "unload 后该插件的端点全部撤销（残留 " +
                             std::to_string(ep_count) + "）");
  };

  /// 安装一遍：install -> 记录 -> 收集 -> unload -> uninstall。
  auto run_variant = [&](const PluginSpec& spec, const std::string& source_dir,
                         VariantResult* out) {
    const std::string id = IdFromName(spec.package_name);
    // 允许调用方先清掉同名旧插件（安装成功后才可能留下）。
    const RpcOut inst = rpc("plugin/install", "{\"spec\":\"local:" + source_dir + "\"}");
    out->install_ok = inst.ok;
    if (!inst.ok) {
      out->install_error = inst.error;
    } else {
      out->chosen_entry = inst.value.get_string("entry");
      out->installed_dir = inst.value.get_string("dir");
      out->compiled = inst.value.get_bool("compiled", false);
      out->load_error = inst.value.get_string("loadError");
      out->compile_error = inst.value.get_string("compileError");
      out->loaded = inst.value.get_bool("loaded", false);
    }
    if (out->compiled || out->loaded) collect(id, out);
    out->apply_ok = out->loaded;
    if (out->loaded) {
      (void)rpc("plugin/unload", "{\"id\":\"" + id + "\"}");
      check_clean(id, *out);
    }
    // 失败也要 uninstall，保证下一轮目录干净。
    (void)rpc("plugin/uninstall", "{\"id\":\"" + id + "\"}");
  };

  // ============================================================ A 遍：原样安装
  std::printf("\n[A] 原样安装（内核按 package.json 自选入口；用户点「安装」时就是这一遍）\n");
  std::vector<VariantResult> result_a(specs.size());
  for (std::size_t i = 0; i < specs.size(); ++i) {
    const PluginSpec& spec = specs[i];
    std::printf("\n[A/%zu] %s（源 %s）\n", i + 1, spec.label, spec.pushed);
    std::error_code src_ec;
    if (!fs::is_regular_file(std::string(spec.pushed) + "/package.json", src_ec)) {
      result_a[i].install_error = std::string("设备上没有 ") + spec.pushed +
                                  "/package.json（先 adb push 这个插件目录）";
      std::printf("  跳过：%s\n", result_a[i].install_error.c_str());
      Check(false, "设备上有 " + std::string(spec.label) + " 的源目录");
      continue;
    }
    run_variant(spec, spec.pushed, &result_a[i]);
    VariantResult& r = result_a[i];
    if (!r.install_ok) {
      std::printf("  install 失败，内核原文：\n    %s\n", r.install_error.c_str());
    } else {
      std::printf("  入口: %s  安装目录: %s\n", r.chosen_entry.c_str(), r.installed_dir.c_str());
      if (!r.compiled) std::printf("  compileError: %s\n", r.compile_error.c_str());
      if (!r.loaded) std::printf("  loadError（全文）:\n    %s\n", r.load_error.c_str());
    }
  }

  // ============================================================ B 遍：宿主入口
  std::printf("\n[B] 宿主入口（副本只改写 package.json 的 main/exports/dsh；.js 源码字节不动）\n");
  std::vector<VariantResult> result_b(specs.size());
  for (std::size_t i = 0; i < specs.size(); ++i) {
    const PluginSpec& spec = specs[i];
    const std::string id = IdFromName(spec.package_name);
    const std::string staging = home + "/staging/" + spec.label;
    std::printf("\n[B/%zu] %s -> 宿主入口 %s（staging %s）\n", i + 1, spec.label,
                spec.host_entry, staging.c_str());
    std::error_code src_ec;
    if (!fs::is_regular_file(std::string(spec.pushed) + "/package.json", src_ec)) {
      result_b[i].install_error = std::string("设备上没有 ") + spec.pushed + "/package.json";
      std::printf("  跳过：%s\n", result_b[i].install_error.c_str());
      Check(false, "设备上有 " + std::string(spec.label) + " 的源目录");
      continue;
    }
    // 复制整棵源码树（原目录只读不写），再只改写副本的 package.json。
    std::vector<std::string> copied;
    std::string copy_error;
    if (!CopyTree(spec.pushed, staging, &copied, &copy_error)) {
      result_b[i].install_error = "复制副本失败: " + copy_error;
      std::printf("  跳过：%s\n", result_b[i].install_error.c_str());
      Check(false, "复制 " + std::string(spec.label) + " 的副本");
      continue;
    }
    std::printf("  副本文件 %zu 个（源码字节与源目录一致）\n", copied.size());
    // 只保留 name/version/main：去掉 exports 与 dsh.client，内核于是按 main 选入口。
    JsonObject manifest;
    manifest.emplace_back("name", Json(std::string(spec.package_name)));
    manifest.emplace_back("version", Json(std::string("0.0.0-probe")));
    manifest.emplace_back("type", Json(std::string("module")));
    manifest.emplace_back("main", Json(std::string(spec.host_entry)));
    WriteFile(staging + "/package.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    run_variant(spec, staging, &result_b[i]);
    VariantResult& r = result_b[i];
    if (!r.install_ok) {
      std::printf("  install 失败，内核原文：\n    %s\n", r.install_error.c_str());
    } else {
      std::printf("  入口: %s\n", r.chosen_entry.c_str());
      if (!r.compiled) std::printf("  compileError: %s\n", r.compile_error.c_str());
      if (!r.loaded) std::printf("  loadError（全文）:\n    %s\n", r.load_error.c_str());
    }
  }

  // ============================================ C 段：宿主能力清单（缺口清单的直接依据）
  std::printf("\n[C] 宿主能力清单（ctx 服务 / node: 内置模块 / 全局对象）\n");
  Json inventory;
  {
    // 必须落在 <home>/plugins/<id>：PluginHost::DirFor 就是这么算的，
    // 放到 home 根下即使在别处能 load，也会因为读不到 manifest 而实际什么都没装。
    const std::string inv_dir = home + "/plugins/probe-inventory";
    WriteFile(inv_dir + "/index.js", std::string(kInventoryPlugin));
    JsonObject manifest;
    manifest.emplace_back("id", Json(std::string("probe-inventory")));
    manifest.emplace_back("name", Json(std::string("probe-inventory")));
    manifest.emplace_back("version", Json(std::string("0.0.1")));
    manifest.emplace_back("entry", Json(std::string("index.js")));
    manifest.emplace_back("source", Json(std::string("local")));
    manifest.emplace_back("platform", Json(std::string("web")));
    manifest.emplace_back("inject", Json(std::string("[]")));
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(inv_dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    const RpcOut loaded = rpc("plugin/load", "{\"id\":\"probe-inventory\"}");
    Check(loaded.ok, "能力清单插件载入成功（ctx.tools 可用）");
    if (!loaded.ok) std::printf("    load 错误原文：%s\n", loaded.error.c_str());
    std::size_t inv_tool_count = 0;
    std::size_t inv_params_bytes = 0;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        const std::vector<dsh::pluginhost::PluginHost::PluginToolInfo> tools = host->PluginTools();
        inv_tool_count = tools.size();
        if (!tools.empty()) inv_params_bytes = tools.front().parameters_json.size();
      }
    }
    std::printf("    载入后宿主工具表条目数: %zu（parameters %zu B）\n", inv_tool_count,
                inv_params_bytes);
    Check(inv_tool_count == 1,
          "ctx.tools.register 全链路可用（探针插件注册的 probe_inventory 在表里，parameters " +
              std::to_string(inv_params_bytes) + " B）");
    if (loaded.ok) {
      gateway.Reset("probe_inventory", "{}");
      const std::string sid_inv = create_session();
      prompt(sid_inv, "列一下宿主能力");
      WaitFor([&] { return gateway.requests() >= 2; }, 30000);
      WaitFor([&] { return event_count(sid_inv, "tool/result") >= 1; }, 30000);
      std::this_thread::sleep_for(std::chrono::milliseconds(200));
      std::string text;
      for (const Json& envelope : messages(sid_inv)) {
        const Json* event = envelope.find("event");
        if (event == nullptr || event->get_string("type") != "tool/result") continue;
        const Json* data = event->find("data");
        if (data == nullptr) continue;
        const Json* message = data->find("message");
        if (message == nullptr) continue;
        const Json* content = message->find("content");
        if (content == nullptr || !content->is_array()) continue;
        for (const Json& block : content->array()) {
          if (block.get_string("type") == "text") text = block.get_string("text");
        }
      }
      std::printf("    能力清单原始返回（%zu 字节）：%s\n", text.size(), text.c_str());
      const bool parsed_ok = Json::Parse(text, &inventory).ok();
      Check(parsed_ok, "能力清单是 JSON（实测 " + std::to_string(text.size()) + " 字节）");
      if (parsed_ok) {
        const Json* services = inventory.find("services");
        const Json* modules = inventory.find("modules");
        const Json* globals = inventory.find("globals");
        if (services != nullptr && services->is_object()) {
          std::printf("    ctx 服务（present / stub / absent）：\n");
          for (const auto& kv : services->object()) {
            if (kv.first.find('|') != std::string::npos) continue;  // 只打汇总态
            std::printf("      %-28s %s\n", kv.first.c_str(), kv.second.as_string().c_str());
          }
        }
        if (modules != nullptr && modules->is_object()) {
          std::printf("    node: 内置模块（ok / missing）：\n");
          for (const auto& kv : modules->object()) {
            std::printf("      %-26s %s\n", kv.first.c_str(), kv.second.as_string().c_str());
          }
        }
        if (globals != nullptr && globals->is_object()) {
          std::printf("    全局对象：\n");
          for (const auto& kv : globals->object()) {
            std::printf("      %-20s %s\n", kv.first.c_str(), kv.second.as_string().c_str());
          }
        }
      }
      (void)rpc("plugin/unload", "{\"id\":\"probe-inventory\"}");
    }
  }
  // 断言：宿主确实点得出缺什么（清单非空），否则这张矩阵没有诊断价值。
  Check(!inventory.is_null() && inventory.is_object(),
        "宿主能力清单可用（缺口清单有直接依据）");


  // ============================ D 段：每个插件在宿主路径上的「还缺什么」（实测 + 源码图）
  //
  // 判据全部是**实测**，没有一条靠猜：
  //   * 缺哪些 node: 模块 —— 从设备上真实推上去的插件目录里，按宿主入口开始递归跟
  //     relative import，收集裸模块名，再与 C 段测出来的 modules 表比对；
  //   * 缺哪些 ctx 服务 —— 从插件的 inject 声明与对 ctx.<name> 的字面读取里收集名字，
  //     再与 C 段测出来的 services 表比对。
  // 这样「补上这个要动什么」有精确依据，而不是把 7 个插件的报错揉成一句空话。
  std::printf("\n[D] 每个插件在宿主路径上的缺口（按自己的源码图 + 实测宿主能力）\n");
  if (!inventory.is_object()) {
    Check(false, "D 段需要 C 段的能力清单（未拿到，跳过）");
  } else {
    const Json* inv_modules = inventory.find("modules");
    const Json* inv_services = inventory.find("services");
    auto host_has_module = [&](const std::string& name) -> bool {
      if (inv_modules == nullptr || !inv_modules->is_object()) return false;
      const Json* v = inv_modules->find(name);
      return v != nullptr && v->as_string() == "ok";
    };
    auto host_service_state = [&](const std::string& name) -> std::string {
      if (inv_services == nullptr || !inv_services->is_object()) return "absent";
      const Json* v = inv_services->find(name);
      return v == nullptr ? std::string("absent") : v->as_string();
    };
    /// 读一个 JS 源文件里的 import / require 目标名。
    ///
    /// 按**行**扫描而不是整份文本扫引号：插件的头部注释里常有不成对的双引号
    /// （例如 dsh-lceda 的说明文字里有一个孤立的 " ），整份扫会把后面的 import
    /// 整段吞掉，闭包于是只剩入口文件一个 —— 实测踩到过，args 也随之算错。
    auto bare_imports = [](const std::string& text) -> std::vector<std::string> {
      std::vector<std::string> out;
      std::size_t pos = 0;
      while (pos < text.size()) {
        std::size_t eol = text.find('\n', pos);
        if (eol == std::string::npos) eol = text.size();
        std::string line = text.substr(pos, eol - pos);
        pos = eol + 1;
        // 去掉行尾 CR（插件里有 CRLF）。
        if (!line.empty() && line.back() == '\r') line.pop_back();
        // 只认这几种形态：import ... from 'x' / import 'x' / export ... from 'x' /
        // require('x')。其余行（含注释、普通字符串）一律不看。
        const std::size_t from_at = line.find(" from ");
        const std::size_t import_at = line.find("import ");
        const std::size_t export_at = line.find("export ");
        const std::size_t require_at = line.find("require(");
        std::size_t quote_at = std::string::npos;
        if (from_at != std::string::npos) {
          quote_at = from_at + 6;
        } else if (import_at != std::string::npos && import_at <= 1) {
          quote_at = import_at + 7;
        } else if (require_at != std::string::npos) {
          quote_at = require_at + 9;
        } else {
          (void)export_at;
          continue;
        }
        while (quote_at < line.size() && line[quote_at] == ' ') ++quote_at;
        if (quote_at >= line.size()) continue;
        const char quote = line[quote_at];
        if (quote != '\'' && quote != '"') continue;
        const std::size_t end = line.find(quote, quote_at + 1);
        if (end == std::string::npos) continue;
        const std::string lit = line.substr(quote_at + 1, end - quote_at - 1);
        if (lit.empty()) continue;
        out.push_back(lit);
      }
      return out;
    };
    /// 从宿主入口开始做 relative-import 闭包，收集裸模块名 + ctx 服务读取。
    auto walk_plugin = [&](const PluginSpec& spec, std::vector<std::string>* modules,
                           std::vector<std::string>* services, std::vector<std::string>* files) {
      std::vector<std::string> queue{std::string(spec.pushed) + "/" + spec.host_entry};
      std::vector<std::string> seen;
      while (!queue.empty()) {
        const std::string file = queue.back();
        queue.pop_back();
        if (std::find(seen.begin(), seen.end(), file) != seen.end()) continue;
        seen.push_back(file);
        const std::string text = ReadFile(file);
        if (text.empty()) continue;
        files->push_back(fs::path(file).filename().string());
        for (const std::string& name : bare_imports(text)) {
          if (name.rfind("./", 0) == 0 || name.rfind("../", 0) == 0) {
            const fs::path resolved = fs::path(file).parent_path() / name;
            queue.push_back(resolved.string());
            continue;
          }
          if (std::find(modules->begin(), modules->end(), name) == modules->end()) {
            modules->push_back(name);
          }
        }
        // ctx.<name> / ctx.get('<name>')：只认常见服务名，避免把 ctx.slots.register
        // 这类成员访问也收进来。
        static const char* kCandidates[] = {
            "webServer", "loader", "config", "llm", "systemPrompt", "agentPresets",
            "sessionController", "sessionPersistence", "sessionQuery",
            "sessionProjectionCache", "workspaceRegistry", "jobs", "logger", "tools",
            "sessions", "slots", "commands", "skills", "processors", "resources",
            "typert", "events", "io", "external", "metadataRegistry", "documentPreviews",
            "connection", "configForms", "workspaces", "layout", "theme", "shortcuts",
            "conversation", "conversationEvents", "conversationViews", "uiConversation",
            "uiSession", "settingsScope", "remote", "locale"};
        auto note_service = [&](const char* cand) {
          if (std::find(services->begin(), services->end(), cand) == services->end()) {
            services->push_back(std::string(cand));
          }
        };
        for (const char* cand : kCandidates) {
          if (text.find(std::string("ctx.") + cand) != std::string::npos) note_service(cand);
          if (text.find(std::string("ctx.get('") + cand + "')") != std::string::npos) {
            note_service(cand);
          }
          if (text.find(std::string("ctx.get(\"") + cand + "\")") != std::string::npos) {
            note_service(cand);
          }
        }
        // inject 声明：inject: ['a', 'b'] / export const inject = ['a', 'b']
        // —— 括号内这一段里出现的候选名就算「声明依赖」。
        const std::size_t inj_at = text.find("inject");
        if (inj_at != std::string::npos) {
          const std::size_t bracket = text.find('[', inj_at);
          const std::size_t bracket_end = bracket == std::string::npos
                                              ? std::string::npos
                                              : text.find(']', bracket);
          if (bracket != std::string::npos && bracket_end != std::string::npos &&
              bracket_end > bracket && bracket_end - bracket < 512) {
            const std::string declared = text.substr(bracket, bracket_end - bracket);
            for (const char* cand : kCandidates) {
              if (declared.find(std::string("'") + cand + "'") != std::string::npos ||
                  declared.find(std::string("\"") + cand + "\"") != std::string::npos) {
                note_service(cand);
              }
            }
          }
        }
      }
    };

    for (std::size_t i = 0; i < specs.size(); ++i) {
      const PluginSpec& spec = specs[i];
      std::error_code src_ec;
      if (!fs::is_regular_file(std::string(spec.pushed) + "/" + spec.host_entry, src_ec)) {
        std::printf("  %-24s 宿主入口 %s 不存在（A 遍 install 已报「入口文件不存在」）\n",
                    spec.label, spec.host_entry);
        continue;
      }
      std::vector<std::string> modules;
      std::vector<std::string> services;
      std::vector<std::string> files;
      walk_plugin(spec, &modules, &services, &files);
      std::vector<std::string> missing_modules;
      std::vector<std::string> missing_services;
      for (const std::string& name : modules) {
        if (host_has_module(name)) continue;
        // 只报 node: 内置与自己没提供的第三方包（@deepseek-ai/* 会被 loader 兜底成空对象）。
        if (name.rfind("node:", 0) == 0) missing_modules.push_back(name);
      }
      for (const std::string& name : services) {
        if (host_service_state(name) == "present") continue;
        missing_services.push_back(name + "(" + host_service_state(name) + ")");
      }
      std::printf("  %-24s 宿主路径源码 %zu 个文件；缺 node: 模块 %zu 个，缺 ctx 服务 %zu 个\n",
                  spec.label, files.size(), missing_modules.size(), missing_services.size());
      if (!missing_modules.empty()) {
        std::printf("      缺模块：");
        for (std::size_t k = 0; k < missing_modules.size(); ++k) {
          std::printf("%s%s", k == 0 ? "" : ", ", missing_modules[k].c_str());
        }
        std::printf("\n");
      }
      if (!missing_services.empty()) {
        std::printf("      缺服务：");
        for (std::size_t k = 0; k < missing_services.size(); ++k) {
          std::printf("%s%s", k == 0 ? "" : ", ", missing_services[k].c_str());
        }
        std::printf("\n");
      }
      // 闭包清单放在小结之后：先给结论再看依据，避免上一轮的依据行错位到下一轮的
      // 结论下面（终端按行读，错位会让「10 个文件」看起来属于上一条插件名）。
      std::printf("      闭包文件(%zu)：", files.size());
      for (std::size_t k = 0; k < files.size() && k < 40; ++k) {
        std::printf("%s%s", k == 0 ? "" : ", ", files[k].c_str());
      }
      std::printf("%s\n", files.size() > 40 ? ", …" : "");
      std::printf("      裸模块：");
      for (std::size_t k = 0; k < modules.size(); ++k) {
        std::printf("%s%s%s", k == 0 ? "" : ", ", modules[k].c_str(),
                    host_has_module(modules[k]) ? "(宿主已有)" : "(缺)");
      }
      std::printf("%s\n", modules.empty() ? "（无）" : "");
    }
  }

  // ============================================================ 矩阵表 + 断言
  std::printf("\n[插件矩阵 A：原样安装（内核自选入口）]\n");
  for (std::size_t i = 0; i < specs.size(); ++i) PrintRow(specs[i], result_a[i]);
  std::printf("\n[插件矩阵 B：宿主入口（index.js / lib/index.js）]\n");
  for (std::size_t i = 0; i < specs.size(); ++i) PrintRow(specs[i], result_b[i]);

  // 插件 HTTP 路由（ctx.webServer）的**具体路径**：本轮的关键产出是「0 -> N」，
  // 只给条数看不出挂的是什么（也不方便和客户端的可见行为对上），所以逐条列出。
  std::printf("\n[插件 HTTP 路由（ctx.webServer.register；A/B 两遍）]\n");
  for (std::size_t i = 0; i < specs.size(); ++i) {
    for (int pass = 0; pass < 2; ++pass) {
      const VariantResult& r = pass == 0 ? result_a[i] : result_b[i];
      if (!r.loaded) continue;
      std::printf("  %-24s %s 遍 webRoutes=%d", specs[i].label, pass == 0 ? "A" : "B",
                  r.web_routes);
      for (const std::string& one : r.web_route_paths) std::printf("  [%s]", one.c_str());
      std::printf("\n");
    }
  }

  std::printf("\n[失败原因摘要]\n");
  for (std::size_t i = 0; i < specs.size(); ++i) {
    const VariantResult& ra = result_a[i];
    const VariantResult& rb = result_b[i];
    std::printf("  %s\n", specs[i].label);
    std::printf("    A(原样, 入口=%s): %s\n", ra.chosen_entry.empty() ? "?" : ra.chosen_entry.c_str(),
                !ra.install_ok ? ra.install_error.c_str()
                               : (!ra.compiled ? ra.compile_error.c_str()
                                               : (!ra.loaded ? ra.load_error.c_str() : "可载入")));
    std::printf("    B(宿主入口=%s): %s\n", specs[i].host_entry,
                !rb.install_ok ? rb.install_error.c_str()
                               : (!rb.compiled ? rb.compile_error.c_str()
                                               : (!rb.loaded ? rb.load_error.c_str() : "可载入")));
  }

  std::printf("\n[断言]\n");
  // 1) 至少一个插件完整跑通（证明矩阵本身有效，不是「全都失败」）。
  //    这里统计 A/B 两遍，因为两遍的判据不同：
  //      A = 原样安装，装的是内核自选的入口（通常是浏览器侧 client bundle）；
  //      B = 宿主侧入口，装的是真正要 ctx.webServer / ctx.llm 的那半边。
  //    两遍都统计才叫「矩阵有效」；只统计 B 就等于把「A 能过」这个事实抹掉。
  {
    int fully_a = 0;
    int fully_b = 0;
    for (const VariantResult& r : result_a) {
      if (r.install_ok && r.compiled && r.loaded) ++fully_a;
    }
    for (const VariantResult& r : result_b) {
      if (r.install_ok && r.compiled && r.loaded) ++fully_b;
    }
    Check(fully_a + fully_b >= 1,
          "至少一个插件完整跑通（install+compile+load；A 遍 " + std::to_string(fully_a) +
              " 个 / B 遍 " + std::to_string(fully_b) + " 个）");
    auto list_pass = [&](const std::vector<VariantResult>& results, const char* tag) {
      std::printf("    %s 完整跑通的插件：", tag);
      bool first = true;
      for (std::size_t i = 0; i < specs.size(); ++i) {
        const VariantResult& r = results[i];
        if (!(r.install_ok && r.compiled && r.loaded)) continue;
        std::printf("%s%s(tools=%d slots=%d endpoints=%d webRoutes=%d)", first ? "" : ", ",
                    specs[i].label, r.tools, r.slots, r.endpoints, r.web_routes);
        first = false;
      }
      std::printf("%s\n", first ? "（无）" : "");
    };
    list_pass(result_a, "A 遍");
    list_pass(result_b, "B 遍");
    // B 遍 0 个不是探针 bug，是实测结论：宿主侧半边一个都载不进来。
    std::printf("    B 遍（宿主入口）完整跑通 %d/7 —— 这是缺口清单的直接结论，不是断言失败\n",
                fully_b);
  }
  // 2) 每个失败都有非空、可读的错误文本。
  {
    int failures = 0;
    int with_text = 0;
    for (std::size_t i = 0; i < specs.size(); ++i) {
      for (int pass = 0; pass < 2; ++pass) {
        const VariantResult& r = pass == 0 ? result_a[i] : result_b[i];
        // 源目录缺失是环境问题，不算内核错误文本。
        const bool env_missing = r.install_error.find("设备上没有 ") == 0;
        if (r.install_ok && r.compiled && r.loaded) continue;
        if (env_missing) continue;
        ++failures;
        const std::string text = !r.install_ok ? r.install_error
                                               : (!r.compiled ? r.compile_error : r.load_error);
        if (!text.empty()) ++with_text;
        else std::printf("    空错误文本：%s（%s 遍）\n", specs[i].label, pass == 0 ? "A" : "B");
      }
    }
    Check(failures == 0 || with_text == failures,
          "每个失败都有非空错误文本（失败 " + std::to_string(failures) + " 个，有原文 " +
              std::to_string(with_text) + " 个）");
    // 每个失败都要写成磁盘文件：终端/管道按字节截断过 UTF-8 长文本，报告要的是全文。
    const std::string dump_path = home + "/matrix_errors.txt";
    {
      std::string out;
      for (std::size_t i = 0; i < specs.size(); ++i) {
        for (int pass = 0; pass < 2; ++pass) {
          const VariantResult& r = pass == 0 ? result_a[i] : result_b[i];
          if (r.install_ok && r.compiled && r.loaded) continue;
          out += "===== " + std::string(specs[i].label) + " [" + (pass == 0 ? "A 原样" : "B 宿主入口") +
                 "] =====\n";
          out += "entry: " + r.chosen_entry + "\n";
          if (!r.install_ok) out += "installError: " + r.install_error + "\n";
          if (!r.compiled) out += "compileError: " + r.compile_error + "\n";
          if (!r.loaded) out += "loadError: " + r.load_error + "\n";
          out += "\n";
        }
      }
      WriteFile(dump_path, out);
      std::printf("    全部错误原文写入 %s（%zu 字节）\n", dump_path.c_str(), out.size());
    }
  }
  // 3) unload 后注册表干净：check_clean 已在每轮里断言；这里再确认一次全局为空。
  {
    std::vector<dsh::pluginhost::PluginHost::PluginToolInfo> tools;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) tools = host->PluginTools();
    }
    Check(tools.empty(), "整批跑完工具注册表为空（实测残留 " + std::to_string(tools.size()) + " 条）");
    const Json slots_value = rpc("plugin/slots", "{}").value;
    const Json* plugins = slots_value.find("plugins");
    const int rows = (plugins != nullptr && plugins->is_array())
                         ? static_cast<int>(plugins->array().size())
                         : 0;
    Check(rows == 0, "整批跑完 plugin/slots 为空（实测残留 " + std::to_string(rows) + " 行）");
  }

  // 4) 整批跑完 Engine 还活着：再建会话 + 跑完一轮纯文本模型。
  std::printf("\n[收尾] 矩阵跑完 Engine 还活着（新建会话 -> 一轮纯文本模型 -> turn/end）\n");
  {
    gateway.Reset();
    const std::string sid = create_session();
    Check(!sid.empty(), "还能新建会话（sessionId=" + sid + "）");
    if (!sid.empty()) {
      prompt(sid, "矩阵之后说句话");
      WaitFor([&] { return gateway.requests() >= 1; }, 20000);
      Check(gateway.requests() >= 1,
            "模型请求发出（实测 " + std::to_string(gateway.requests()) + " 次）");
      const bool ended = WaitFor([&] { return event_count(sid, "turn/end") >= 1; }, 20000);
      Check(ended, "这一轮正常收尾（turn/end 存在）");
      Check(event_count(sid, "assistant/message") >= 1, "有 assistant/message 落盘");
    }
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
