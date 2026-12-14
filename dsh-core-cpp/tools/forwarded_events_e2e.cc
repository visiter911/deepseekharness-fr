// SPDX-License-Identifier: Apache-2.0
// tools/forwarded_events_e2e.cc —— task-72：$events 转发事件的端到端探针。
//
// 真起 Engine + Server（真监听端口）+ 一个 WsClient 连 /api/remote.mux、订阅
// $events，然后触发各条真实业务路径，断言对应 emit 事件真的到了线。
//
// 这是「补的不是空名字」的验收证据：每一条都在这里走过一次真实链路。
// 原版依据见 pluginhost/include/dsh/pluginhost/event_bus.h 的转发事件一节。
//
// 构建与运行见 tools/build_forwarded_events_probe.ps1（第二个可执行文件）。
// task-72 端到端探针：真起 Engine + HTTP + WebSocket，订阅 $events，验证转发事件
// 真的到线（不是「白名单里加了个名字」）。
//
// 与 forwarded_events_probe.cc（只测 pluginhost 那一层）的分工：
//   那个验帧形状与白名单闸门；这个验 Engine -> ConnectionSink -> socket 整条链路。
//
// 断言：
//   [1] $events 首帧 ready（带 clientId/host）
//   [2] session/create   -> emit api-session/added，args[0].sessionId 对得上
//   [3] session/prompt   -> emit api-session/activity（人类消息才发）与
//                           api-session/status(sessionId, true)
//   [4] settings/update  -> emit settings/document-updated(ns, revision)
//   [5] 未接白名单的 web/providers-changed 从不出现
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/browser_auth.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/server.h"
#include "dsh/core/wire.h"
#include "dsh/net/ws_client.h"

namespace {

namespace fs = std::filesystem;

using dsh::Engine;
using dsh::EngineConfig;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;
void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

struct Emit {
  std::string event;
  Json args;
};

std::mutex g_emit_mu;
std::vector<Emit> g_emits;

void Record(const Json& value) {
  if (value.get_string("type") != "emit") return;
  const Json* args = value.find("args");
  if (args == nullptr || !args->is_array()) return;
  std::lock_guard<std::mutex> lock(g_emit_mu);
  g_emits.push_back(Emit{value.get_string("event"), *args});
}

bool Has(const std::string& event) {
  std::lock_guard<std::mutex> lock(g_emit_mu);
  for (const Emit& e : g_emits) if (e.event == event) return true;
  return false;
}

bool Take(const std::string& event, Emit* out) {
  std::lock_guard<std::mutex> lock(g_emit_mu);
  for (const Emit& e : g_emits) {
    if (e.event != event) continue;
    *out = e;
    return true;
  }
  return false;
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::printf("== task-72 $events 转发事件端到端探针 ==\n");

  const std::string home = "/data/local/tmp/t72_e2e_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  EngineConfig config;
  config.home_dir = home;
  config.cwd = home;
  config.bind_host = "127.0.0.1";
  config.bind_port = 0;
  config.launch_token = "t72-token";
  config.default_workspace_root = home + "/ws";
  config.permission_mode = "danger-full-access";

  Engine engine(config);
  Check(engine.Start().ok(), "Engine::Start");
  // 端口由 Server 绑定（Engine 只管业务）；这与 ffi/api.cc 的装配顺序一致。
  dsh::Server server(&engine, config.bind_host, 0);
  Check(server.Start().ok(), "Server::Start");
  const std::uint16_t port = server.port();
  Check(port != 0, "引擎已绑定端口（实际 " + std::to_string(port) + "）");
  if (port == 0) { std::printf("== failures: %d ==\n", g_failures); return 1; }
  std::printf("  port=%u\n", static_cast<unsigned>(port));

  // ---- cookie：用与引擎同一套派生算出来（生产里由 GET /?token= 下发）----
  const std::string authority = config.bind_host + ":" + std::to_string(port);
  const dsh::browserauth::BrowserAuth auth =
      dsh::browserauth::BrowserAuth::FromLaunchToken(config.launch_token);
  const std::string cookie_name = dsh::browserauth::BrowserAuth::CookieName(authority);
  const std::string cookie = cookie_name + "=" + auth.IssueCookie(authority, NowMs());

  // ---- WS 连 /api/remote.mux ----
  dsh::net::WsClientOptions ws_opts;
  ws_opts.host = config.bind_host;
  ws_opts.port = port;
  ws_opts.tls = false;
  ws_opts.timeout_ms = 8000;
  ws_opts.read_timeout_ms = 30000;  // 长超时：读线程常驻，靠它自己退出而不是靠超时
  ws_opts.resource = "/api/remote.mux";
  ws_opts.extra_headers["Cookie"] = cookie;
  dsh::net::WsClient client(ws_opts);
  Status connected = client.Connect();
  Check(connected.ok(), "WS 升级成功（/api/remote.mux）");
  if (!connected.ok()) {
    std::printf("  connect: %s\n", connected.message().c_str());
    std::printf("== failures: %d ==\n", g_failures);
    return 1;
  }

  auto send = [&](const Json& frame) { return client.SendText(frame.dump()); };

  Json open(JsonObject{});
  open["type"] = Json(std::string("open"));
  open["streamId"] = Json(std::string("events"));
  open["endpoint"] = Json(std::string("$events"));
  Check(send(open).ok(), "open $events");

  Json first;
  {
    std::string text;
    Status st = client.RecvText(&text);
    Check(st.ok() && Json::Parse(text, &first).ok(), "收到 $events 首帧");
    if (st.ok()) {
      const Json* value = first.find("value");
      Check(value != nullptr && value->get_string("type") == "ready",
            "首帧 value.type = ready");
      if (value != nullptr) {
        Check(!value->get_string("clientId").empty(), "ready 带 clientId");
        const Json* host = value->find("host");
        Check(host != nullptr && !host->get_string("home").empty(), "ready 带 host.home");
      }
    }
  }

  // 常驻读线程：RecvText 的超时语义是「到点直接关连接」，所以不能靠超时做
  // 非阻塞读；正确做法是一条线程常驻读、主线程轮询已记录的事件。
  std::atomic<bool> reader_stop{false};
  std::thread reader([&] {
    while (!reader_stop.load()) {
      std::string text;
      Status st = client.RecvText(&text);
      if (!st.ok()) return;
      Json frame;
      if (!Json::Parse(text, &frame).ok()) continue;
      const Json* value = frame.find("value");
      if (value != nullptr && value->is_object()) Record(*value);
    }
  });
  // 等读线程把首帧 ready 之外的既有帧读走；drain 现在等价于「什么也不做」。
  auto drain = [] {};
  auto wait_for = [&](const std::string& event, std::int64_t timeout_ms) {
    const std::int64_t deadline = NowMs() + timeout_ms;
    while (NowMs() < deadline) {
      if (Has(event)) return true;
      drain();
      std::this_thread::sleep_for(std::chrono::milliseconds(30));
    }
    return Has(event);
  };

  // ---- RPC：走真 HTTP（curl 等价物）----
  auto rpc = [&](const std::string& method, Json args, std::string* out) {
    Json envelope(JsonObject{});
    envelope["type"] = Json(std::string("client-request"));
    envelope["rpcId"] = Json(std::string("r-") + method);
    envelope["method"] = Json(method);
    envelope["payload"] = Json(JsonObject{{"args", std::move(args)}});
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie, envelope.dump(),
                                       &response);
    if (out != nullptr) *out = response;
    return st;
  };
  auto value_of = [](const std::string& response) {
    // HandleHttp 回的是整个 HTTP 响应（头 + 正文），正文在第一个空行之后。
    const std::size_t split = response.find("\r\n\r\n");
    const std::string body =
        split == std::string::npos ? response : response.substr(split + 4);
    Json parsed;
    if (!Json::Parse(body, &parsed).ok()) return Json(JsonObject{});
    const Json* result = parsed.find("result");
    if (result == nullptr || !result->get_bool("ok", false)) return Json(JsonObject{});
    const Json* value = result->find("value");
    return (value != nullptr && value->is_object()) ? *value : Json(JsonObject{});
  };

  // ---- [2] session/create -> api-session/added ----
  std::string session_id;
  {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"workspaceId", Json(std::string())}});
    std::string response;
    Check(rpc("session/create", std::move(args), &response).ok(), "session/create 返回");
    session_id = value_of(response).get_string("sessionId");
    Check(!session_id.empty(), "session/create 给出 sessionId");
    Check(wait_for("api-session/added", 5000),
          "session/create -> api-session/added 到线");
    Emit e;
    if (Take("api-session/added", &e)) {
      Check(e.args.array().size() == 1, "added 的 args 长度 = 1（SessionSummary）");
      Check(e.args.array()[0].get_string("sessionId") == session_id,
            "summary.sessionId = 新建会话 id");
    }
  }

  // ---- [3] session/prompt -> api-session/activity + status ----
  {
    Json args(JsonObject{});
    Json request(JsonObject{});
    request["sessionId"] = Json(session_id);
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("task-72 探针消息"));
    content.push_back(std::move(block));
    request["content"] = Json(std::move(content));
    args["request"] = std::move(request);
    std::string response;
    Check(rpc("session/prompt", std::move(args), &response).ok(), "session/prompt 返回");
    Check(wait_for("api-session/activity", 6000),
          "session/prompt -> api-session/activity 到线");
    Emit e;
    if (Take("api-session/activity", &e)) {
      Check(e.args.array().size() == 2 && e.args.array()[0].as_string() == session_id,
            "activity 载荷 = (sessionId, updatedAt)");
      Check(e.args.array()[1].is_number() && e.args.array()[1].as_int64() > 0,
            "activity.updatedAt 是毫秒时间戳");
    }
    Check(wait_for("api-session/status", 6000),
          "session/prompt -> api-session/status 到线（turn/start）");
    Emit s;
    if (Take("api-session/status", &s)) {
      Check(s.args.array().size() == 2 && s.args.array()[1].is_bool(),
            "status 载荷 = (sessionId, running)");
      Check(s.args.array()[1].as_bool(), "本轮开始那一刻 running = true");
    }
    // 等这一轮结束（模型没配网关，会以 turn/end{error} 收尾），
    // 期望再看到一条 api-session/error 与 running=false 的 status。
    wait_for("api-session/error", 8000);
    std::printf("  [info] api-session/error 出现=%d\n", Has("api-session/error") ? 1 : 0);
  }

  // ---- [4] settings/update -> settings/document-updated 与 llm 目录事件 ----
  {
    Json args(JsonObject{});
    args["ns"] = Json(std::string("general"));
    args["patch"] = Json(JsonObject{{"theme", Json(std::string("dark"))}});
    std::string response;
    Check(rpc("settings/update", std::move(args), &response).ok(), "settings/update 返回");
    const Json updated = value_of(response);
    Check(updated.is_object() && updated.get_string("ns") == "general",
          "settings/update 成功（回的是 general 的视图）");
    Check(wait_for("settings/document-updated", 5000),
          "settings/update -> settings/document-updated 到线");
    Emit e;
    if (Take("settings/document-updated", &e)) {
      Check(e.args.array().size() == 2 && e.args.array()[0].as_string() == "general",
            "document-updated 载荷 = (ns='general', revision)");
      Check(e.args.array()[1].is_number() && e.args.array()[1].as_int64() >= 1,
            "document-updated.revision 是正整数");
    }

    // models ns：provider 目录从无到有 -> llm/adapters-updated + llm/models-updated
    Json margs(JsonObject{});
    margs["ns"] = Json(std::string("models"));
    Json provider(JsonObject{});
    provider["id"] = Json(std::string("probe-provider"));
    provider["protocol"] = Json(std::string("openai-chat"));
    margs["patch"] = Json(JsonObject{
        {"providers", Json(JsonArray{Json(std::move(provider))})}});
    std::string mresponse;
    Check(rpc("settings/update", std::move(margs), &mresponse).ok(), "models 写入返回");
    Check(wait_for("llm/models-updated", 5000),
          "models.providers 新增 -> llm/models-updated 到线");
    Emit m;
    if (Take("llm/models-updated", &m)) {
      Check(m.args.array().size() == 1 &&
                m.args.array()[0].as_string() == "probe-provider",
            "models-updated 载荷 = (provider='probe-provider')");
    }
    Check(Has("llm/adapters-updated"), "provider 目录变化 -> llm/adapters-updated 到线");
  }

  // ---- [4b] plugin-manager/setEnabled -> plugin-manager/changed ----
  {
    Json args(JsonObject{});
    args["entryId"] = Json(std::string("probe-plugin"));
    args["enabled"] = Json(true);
    std::string response;
    Check(rpc("plugin-manager/setEnabled", std::move(args), &response).ok(),
          "plugin-manager/setEnabled 返回");
    Check(wait_for("plugin-manager/changed", 5000),
          "plugin-manager/setEnabled -> plugin-manager/changed 到线");
    Emit e;
    if (Take("plugin-manager/changed", &e)) {
      Check(e.args.array().size() == 1 &&
                e.args.array()[0].get_string("reason") == "plugin",
            "changed 载荷 = ({reason:'plugin'})");
    }
  }

  // ---- [4c] schedule/create -> schedule/changed ----
  {
    Json args(JsonObject{});
    args["title"] = Json(std::string("probe task"));
    args["prompt"] = Json(std::string("probe prompt"));
    args["timing"] = Json(JsonObject{
        {"kind", Json(std::string("after"))},
        {"after_seconds", Json(std::int64_t(3600))}});
    std::string response;
    rpc("schedule/create", std::move(args), &response);
    const Json created = value_of(response);
    std::printf("  [info] schedule/create id=%s\n", created.get_string("id").c_str());
    Check(wait_for("schedule/changed", 5000),
          "schedule/create -> schedule/changed 到线");
    Emit e;
    if (Take("schedule/changed", &e)) {
      Check(e.args.array().empty(), "schedule/changed 无载荷（args = []）");
    }
  }

  // ---- [5] 未接白名单的事件绝不能出现 ----
  drain();
  Check(!Has("web/providers-changed"),
        "未接白名单的 web/providers-changed 从未出现");

  // ---- 关流 ----
  Json cancel(JsonObject{});
  cancel["type"] = Json(std::string("cancel"));
  cancel["streamId"] = Json(std::string("events"));
  (void)send(cancel);
  client.Close();
  reader_stop.store(true);
  client.Close();  // 关连接唤醒读线程的 RecvText
  if (reader.joinable()) reader.join();
  server.Stop();
  engine.Stop();

  {
    std::lock_guard<std::mutex> lock(g_emit_mu);
    std::printf("  emits recorded: %zu\n", g_emits.size());
    for (const Emit& e : g_emits) std::printf("    - %s\n", e.event.c_str());
  }
  std::printf("== failures: %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
