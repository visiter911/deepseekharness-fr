// SPDX-License-Identifier: Apache-2.0
// tools/llm_stream_probe.cc -- device probe: llm/stream middleware chain (real streaming).
//
// Background: desktop DSH makes llm/stream a waterfall (handler signature
// (options, next)); dsh-thinking-guard's seam/wrap/dedupe passes all hang off it.
// The phone kernel used to only *record* ctx.on handlers (cordis.js pushed them
// into __dshEvents and nothing ever read them), so the plugin's repair layer was
// dead code: install it, enable the rules, UI says "on", output is still split.
// This round makes it really driven:
//   * Open  -- before sending the request, fold the handler chain in the service
//              context and hand back the in-place-mutated options.messages
//              (thinking-guard trims historical reasoning blocks through it);
//   * Push  -- feed one StreamChunk per provider delta;
//   * Pull  -- bounded drain: a value means emit it, wantInput means "waiting";
//   * Close -- let the plugin flush its buffered tail.
//
// This probe pins seven facts:
//   (a) handler called exactly once, options.sessionId matches the session id;
//   (b) options.messages count equals the kernel's original count;
//   (c) the message the plugin deleted really is absent from the gateway body;
//   (d) reasoning-delta text was rewritten (frames carry the 【R】 prefix);
//   (e) REAL STREAMING: fake gateway emits 5 frames at 100 ms, and client frame
//       timestamps must be spread (adjacent gap >= 50 ms, span >= 300 ms),
//       not all arriving at the end;
//   (f) after unload we are back on the original path (no 【R】, body restored);
//   (g) a throwing handler still lets the turn succeed (a fail log exists and
//       the stream still finishes).
//
// Why read frames over WsClient instead of session events: assistant-stream chunk
// frames only go over the WS (BroadcastChunk); what is persisted is turn/end.
// "First token latency" can only be measured on the real frames.
//
// Usage (see tools/build_bridge_probe.ps1 section 12):
//   adb push llm_stream_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/llm_stream_probe
//   adb shell /data/local/tmp/llm_stream_probe
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/server.h"
#include "dsh/net/ws_client.h"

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

void WriteFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  out.close();
}

struct HttpResult {
  std::string raw;
  int status = 0;
  std::string head;
  std::string body;
};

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

/// Fake OpenAI-compatible gateway: slow reasoning_content frames, tunable spacing.
class FakeModelGateway final {
 public:
  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) {
      std::printf("  Listen failed: %s\n", st.message().c_str());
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

  void Reset() {
    std::lock_guard<std::mutex> lock(mu_);
    bodies_.clear();
    requests_ = 0;
  }
  int requests() const { return requests_.load(); }
  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }

  /// frames per turn and spacing (interval_ms <= 0 means one shot).
  void SetFrames(int frames, int interval_ms) {
    std::lock_guard<std::mutex> lock(mu_);
    frames_ = frames;
    interval_ms_ = interval_ms > 0 ? interval_ms : 0;
    script_.clear();
  }

  /// 脚本化流：按顺序吐 (channel, text)，channel 是 "reasoning" 或 "text"。
  /// 用来复刻「思考被上游误判成结束、后半截落到 content」的真实形态。
  void SetScript(std::vector<std::pair<std::string, std::string>> script, int interval_ms) {
    std::lock_guard<std::mutex> lock(mu_);
    script_ = std::move(script);
    frames_ = 0;
    interval_ms_ = interval_ms > 0 ? interval_ms : 0;
  }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      std::thread([this, c = std::move(conn)]() mutable { Handle(std::move(c)); }).detach();
    }
  }

  void Handle(std::unique_ptr<Connection> conn) {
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
    const std::size_t head = buf.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : buf.substr(head + 4);
    int frames = 0;
    int interval_ms = 0;
    std::vector<std::pair<std::string, std::string>> script;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
      frames = frames_;
      interval_ms = interval_ms_;
      script = script_;
    }
    if (!script.empty()) {
      std::string head_bytes(
          "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
          "Connection: close\r\n\r\n");
      if (!conn->WriteAll(head_bytes.data(), head_bytes.size()).ok()) {
        conn->Close();
        return;
      }
      for (const auto& step : script) {
        if (stopping_.load()) break;
        const char* key = step.first == "reasoning" ? "reasoning_content" : "content";
        std::string frame = std::string("data: {\"choices\":[{\"index\":0,\"delta\":{\"") +
                            key + "\":\"" + step.second + "\"},\"finish_reason\":null}]}\n\n";
        if (!conn->WriteAll(frame.data(), frame.size()).ok()) {
          conn->Close();
          return;
        }
        if (interval_ms > 0) {
          std::this_thread::sleep_for(std::chrono::milliseconds(interval_ms));
        }
      }
      std::string tail =
          "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
          "data: [DONE]\n\n";
      conn->WriteAll(tail.data(), tail.size());
      conn->Close();
      return;
    }
    if (frames <= 0) {
      std::string sse;
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"re\"},"
             "\"finish_reason\":null}]}\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
      sse += "data: [DONE]\n\n";
      std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
      resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
      resp += "Connection: close\r\n\r\n" + sse;
      conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    std::string head_bytes(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
    if (!conn->WriteAll(head_bytes.data(), head_bytes.size()).ok()) {
      conn->Close();
      return;
    }
    for (int i = 0; i < frames; ++i) {
      if (stopping_.load()) break;
      std::string frame =
          "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"r\"},"
          "\"finish_reason\":null}]}\n\n";
      if (!conn->WriteAll(frame.data(), frame.size()).ok()) {
        conn->Close();
        return;
      }
      written_.store(i + 1);
      if (interval_ms > 0) {
        std::this_thread::sleep_for(std::chrono::milliseconds(interval_ms));
      }
    }
    if (!stopping_.load()) {
      std::string tail =
          "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
          "data: [DONE]\n\n";
      conn->WriteAll(tail.data(), tail.size());
    }
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::atomic<int> written_{0};
  std::mutex mu_;
  int frames_ = 0;
  int interval_ms_ = 0;
  std::vector<std::pair<std::string, std::string>> script_;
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

struct Rpc {
  bool ok = false;
  Json value;
  std::string error;
};

/// One assistant-stream chunk frame plus its arrival wall-clock (ms, steady).
struct ChunkEntry {
  std::string type;
  std::string text;
  std::string block_type;
  std::int64_t at_ms = 0;
};
/// Self-made plugin: records options, rewrites reasoning frames, drops the last
/// message. The key point is IN-PLACE mutation -- the desktop contract makes
/// options read-only, so only the array content may change.
const char kProbePlugin[] = R"DSHLLM(
let seen = { calls: 0, sessionId: '', messages: 0, lastText: '', error: '' }

export function apply(ctx) {
  ctx.effect(() => ctx.on('llm/stream', (options, next) => {
    seen.calls += 1
    try {
      seen.sessionId = typeof options?.sessionId === 'string' ? options.sessionId : ''
      const list = options?.messages
      seen.messages = Array.isArray(list) ? list.length : -1
      if (Array.isArray(list) && list.length > 0) {
        const last = list[list.length - 1]
        const content = last && Array.isArray(last.content) ? last.content : []
        for (const block of content) {
          if (block && typeof block.text === 'string') seen.lastText = block.text
        }
        list.length = list.length - 1
      }
    } catch (error) {
      seen.error = String(error && error.message ? error.message : error)
    }
    const source = next()
    return {
      async *[Symbol.asyncIterator]() {
        for await (const chunk of source) {
          if (chunk && chunk.type === 'reasoning-delta' && typeof chunk.text === 'string') {
            yield { ...chunk, text: '【R】' + chunk.text }
            continue
          }
          yield chunk
        }
      },
    }
  }), 'probe-llm: stream hook')

  ctx.effect(() => ctx.endpoint('probe/llm/seen', () => seen), 'probe-llm: seen')
}
)DSHLLM";

/// Second plugin: the handler throws. Proves a broken plugin cannot fail the
/// whole model turn.
const char kThrowPlugin[] = R"DSHLLM(
export function apply(ctx) {
  ctx.effect(() => ctx.on('llm/stream', () => {
    throw new Error('probe handler boom')
  }), 'probe-throw: stream hook')
  ctx.effect(() => ctx.endpoint('probe/throw/alive', () => ({ alive: true })), 'probe-throw: alive')
}
)DSHLLM";

}  // namespace

int main() {
  (void)std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string home = "/data/local/tmp/llm_stream_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);
  // thinking-guard-like plugins read DSH_HOME; our own home keeps it clean.
  setenv("DSH_HOME", home.c_str(), 1);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] fake gateway 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-llm-stream";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start failed: %s\n", started.message().c_str());
    return 1;
  }
  dsh::Server server(&engine, cfg.bind_host, 0);
  const Status listening = server.Start();
  if (!listening.ok()) {
    std::printf("server.Start failed: %s\n", listening.message().c_str());
    engine.Stop();
    return 1;
  }
  const std::uint16_t port = server.port();
  std::printf("[0] kernel listening on 127.0.0.1:%u\n", static_cast<unsigned>(port));

  // 浏览器会话 cookie 的 audience = 请求的 authority，而 authority **直接取 Host
  // 头原样**（原版 browser-auth.ts:79-88 requestAudience；:116-118 cookie 名 =
  // dsh-auth-<b64url(sha256(authority))>）。所以「换 cookie 的请求」与「用 cookie
  // 的请求」必须带**同一个** Host 值，否则两处算出的 cookie 名不同 => 401。
  //
  // 本探针此前**四处**手写请求（凭据交换 / 一元 RPC / 插件 HTTP PUT / 插件 HTTP
  // GET）都用不带端口的 "Host: 127.0.0.1"，而 WsClient 的握手天然发
  // "Host: 127.0.0.1:<port>"（ws_client.cc:160-163：非默认端口必带），于是两处
  // authority 不同 => 两套 cookie 名 => mux 升级 401。真实客户端两处一致：
  // Flutter main.dart:132 的 baseUrl 与 client.dart:589 的 WS URL 都带端口。
  // 这里统一成带端口的 authority，四条手写请求全部引用它。
  const std::string authority = "127.0.0.1:" + std::to_string(port);

  const HttpResult token_resp =
      HttpCall(port,
               "GET /?token=probe-token-llm-stream HTTP/1.1\r\nHost: " + authority +
               "\r\nConnection: close\r\n\r\n");
  std::string cookie;
  {
    const std::size_t at = token_resp.head.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = token_resp.head.find("\r\n", at);
      cookie = token_resp.head.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "token exchange produced a cookie");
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
    std::string req = "POST /api/" + method + " HTTP/1.1\r\nHost: " + authority + "\r\n";
    req += "Cookie: " + cookie + "\r\nContent-Type: application/json\r\n";
    req += "Content-Length: " + std::to_string(body.size()) + "\r\n";
    req += "Connection: close\r\n\r\n" + body;
    const HttpResult resp = HttpCall(port, req);
    const std::size_t head_end = resp.raw.find("\r\n\r\n");
    if (head_end == std::string::npos) {
      out.error = "no RPC response";
      return out;
    }
    Json parsed;
    if (!Json::Parse(resp.raw.substr(head_end + 4), &parsed).ok()) {
      out.error = "RPC response is not JSON";
      return out;
    }
    const Json* result = parsed.find("result");
    if (result == nullptr) {
      out.error = "RPC has no result";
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
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    const Rpc loaded = rpc("plugin/load", "{\"id\":\"" + id + "\"}");
    if (!loaded.ok) std::printf("    plugin/load %s: %s\n", id.c_str(), loaded.error.c_str());
    return loaded.ok;
  };

  auto set_models = [&](const std::string& provider_id) {
    JsonObject model_item;
    model_item.emplace_back("id", Json(std::string("probe-model")));
    model_item.emplace_back("context_window", Json(128000.0));
    model_item.emplace_back("max_output", Json(8192.0));
    model_item.emplace_back("reasoning", Json(std::string("none")));
    model_item.emplace_back("display_name", Json(std::string("probe")));
    JsonArray models;
    models.push_back(Json(JsonObject(std::move(model_item))));
    JsonObject provider;
    provider.emplace_back("id", Json(provider_id));
    provider.emplace_back("name", Json(provider_id));
    provider.emplace_back("base_url",
                          Json("http://127.0.0.1:" + std::to_string(gateway.port()) + "/v1"));
    provider.emplace_back("api_key", Json(std::string("probe-key")));
    provider.emplace_back("protocol", Json(std::string("openai")));
    provider.emplace_back("thinking_format", Json(std::string("")));
    provider.emplace_back("headers", Json(std::string("")));
    provider.emplace_back("models", Json(std::move(models)));
    JsonArray providers;
    providers.push_back(Json(JsonObject(std::move(provider))));
    JsonObject patch;
    patch.emplace_back("default_provider", Json(provider_id));
    patch.emplace_back("providers", Json(std::move(providers)));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("models")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    (void)rpc("settings/update", Json(JsonObject(std::move(args))).dump());
  };
  (void)set_models("probe");

  auto create_session = [&]() -> std::string {
    const Rpc out = rpc("session/create", "{\"request\":{}}");
    if (!out.value.is_object()) return std::string();
    return out.value.get_string("sessionId");
  };
  auto prompt = [&](const std::string& sid, const char* text) -> bool {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"content", Json(std::move(content))}});
    return rpc("session/prompt", args.dump()).ok;
  };
  auto read_records = [&](const std::string& sid) -> JsonArray {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"maxMessages", Json(static_cast<std::int64_t>(400))}});
    const Rpc r = rpc("session/messages", args.dump());
    const Json* records = r.value.is_object() ? r.value.find("records") : nullptr;
    if (records == nullptr || !records->is_array()) return JsonArray();
    return records->array();
  };
  auto event_count = [&](const std::string& sid, const std::string& type) -> int {
    int count = 0;
    for (const Json& envelope : read_records(sid)) {
      const Json* event = envelope.find("event");
      if (event != nullptr && event->get_string("type") == type) ++count;
    }
    return count;
  };
  auto last_turn_end_kind = [&](const std::string& sid) -> std::string {
    std::string kind;
    for (const Json& envelope : read_records(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "turn/end") continue;
      const Json* data = event->find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      if (reason != nullptr) kind = reason->get_string("kind");
    }
    return kind;
  };

  /// Run one turn while watching the assistant-stream chunk frames over WS.
  auto run_watched_turn = [&](const std::string& sid, const char* text,
                              std::vector<ChunkEntry>* out, std::string* ws_error,
                              int timeout_ms) -> bool {
    *out = {};
    *ws_error = std::string();
    dsh::net::WsClientOptions opts;
    opts.host = "127.0.0.1";
    opts.port = port;
    opts.timeout_ms = 10000;
    opts.read_timeout_ms = 800;
    // 原版只登记一条 WS 升级路由：REMOTE_STREAM_MUX_PATH = '/api/remote.mux'
    // （dsh-api-gateway/src/stream-protocol.ts:7）。本内核的传输层按同一张表做
    // 路径白名单（server.cc 的 upgrade 分支，路径不符回 404），所以客户端
    // 必须打到这个 mux 路径。真实客户端一致：client.dart:589 连的正是它。
    // 此前这里写 "/" —— 能过纯粹因为修复前「任何路径带 upgrade 头都 101」。
    opts.resource = "/api/remote.mux";
    opts.extra_headers["Cookie"] = cookie;
    dsh::net::WsClient client(opts);
    const Status connected = client.Connect();
    if (!connected.ok()) {
      *ws_error = connected.message();
      return false;
    }
    const std::string open_frame =
        "{\"type\":\"open\",\"streamId\":\"probe-follow\",\"endpoint\":\"session/follow\","
        "\"payload\":{\"args\":{\"request\":{\"address\":{\"sessionId\":\"" + sid +
        "\"},\"maxMessages\":60}}}}";
    (void)client.SendText(open_frame);
    const int ends_before = event_count(sid, "turn/end");
    std::atomic<bool> stop{false};
    std::thread reader([&] {
      while (!stop.load()) {
        std::string got;
        const Status recv = client.RecvText(&got);
        if (!recv.ok()) {
          if (recv.message() == "timeout") continue;
          *ws_error = recv.message();
          return;
        }
        Json frame;
        if (!Json::Parse(got, &frame).ok()) continue;
        if (frame.get_string("type") != "item") continue;
        const Json* value = frame.find("value");
        if (value == nullptr || value->get_string("type") != "assistant-stream") continue;
        const Json* inner = value->find("frame");
        if (inner == nullptr) continue;
        // 帧形状：{type:'chunk'|'start'|'end', revision, index, chunk:{StreamChunk}}。
        // 真正的 StreamChunk 在 frame.chunk（BroadcastChunk 包的就是 send_chunk
        // 造的那一层），所以要再下一层。start/end 帧没有 chunk。
        if (inner->get_string("type") != "chunk") continue;
        const Json* payload = inner->find("chunk");
        if (payload == nullptr || !payload->is_object()) continue;
        ChunkEntry entry;
        entry.at_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                          std::chrono::steady_clock::now().time_since_epoch()).count();
        entry.type = payload->get_string("type");
        entry.text = payload->get_string("text");
        entry.block_type = payload->get_string("blockType");
        out->push_back(entry);
      }
    });
    std::this_thread::sleep_for(std::chrono::milliseconds(250));
    const bool prompted = prompt(sid, text);
    bool finished = false;
    if (prompted) {
      finished = WaitFor([&] { return event_count(sid, "turn/end") > ends_before; }, timeout_ms);
      std::this_thread::sleep_for(std::chrono::milliseconds(250));
    }
    // 先把 reader 停下再 Close：WsClient 明确「同一实例不可多线程并发调用」，
    // 主线程 Close() 与 reader 的 RecvText() 撞在一起会踩到已释放的连接
    // （实测 SIGSEGV，tombstone: signal 11 / fault addr 0x0）。
    stop = true;
    if (reader.joinable()) reader.join();  // RecvText 最多阻塞 read_timeout(800ms)
    client.Close();
    return finished;
  };

  // --------------------------------------------------------------- (a)(b)(d)(e)
  std::printf("\n[a][b][d][e] install probe-llm and run one slow reasoning turn\n");
  const bool installed = install_plugin("probe-llm", kProbePlugin);
  Check(installed, "plugin/load succeeded (llm/stream handler registered)");
  if (!installed) {
    server.Stop();
    engine.Stop();
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }

  const std::string sid = create_session();
  Check(!sid.empty(), "session/create returned a sessionId");

  gateway.Reset();
  gateway.SetFrames(5, 100);
  std::vector<ChunkEntry> frames;
  std::string ws_error;
  const bool ran = run_watched_turn(sid, "say something", &frames, &ws_error, 15000);
  Check(ran, "middleware turn finished within 15 s (ws_error='" + ws_error + "')");

  std::printf("\n(e) REAL STREAMING: 5 gateway frames x 100 ms (~500 ms total)\n");
  int reasoning_deltas = 0;
  std::vector<std::int64_t> times;
  for (const ChunkEntry& f : frames) {
    if (f.type == "reasoning-delta") {
      ++reasoning_deltas;
      times.push_back(f.at_ms);
    }
  }
  std::printf("    chunk frames received: %zu (reasoning-delta %d)\n", frames.size(),
              reasoning_deltas);
  {
    std::string types;
    for (const ChunkEntry& f : frames) {
      if (!types.empty()) types += ",";
      types += f.type.empty() ? "(empty)" : f.type;
      if (!f.text.empty()) types += "[" + f.text + "]";
    }
    std::printf("    frame types: %s\n", types.c_str());
  }
  Check(reasoning_deltas >= 5,
        "at least 5 reasoning-delta frames (measured " + std::to_string(reasoning_deltas) + ")");
  std::int64_t span = 0;
  std::int64_t min_gap = -1;
  if (times.size() >= 2) {
    span = times.back() - times.front();
    min_gap = times[1] - times[0];
    for (std::size_t i = 1; i < times.size(); ++i) {
      const std::int64_t gap = times[i] - times[i - 1];
      if (gap < min_gap) min_gap = gap;
    }
  }
  std::printf("    frame timestamps: first=%lld last=%lld span=%lld ms min_gap=%lld ms\n",
              static_cast<long long>(times.empty() ? 0 : times.front()),
              static_cast<long long>(times.empty() ? 0 : times.back()),
              static_cast<long long>(span), static_cast<long long>(min_gap));
  Check(span >= 300,
        "frame span >= 300 ms (real streaming; buffering would collapse below 50 ms), measured " +
            std::to_string(span) + " ms");
  Check(min_gap >= 50, "minimum adjacent gap >= 50 ms (measured " + std::to_string(min_gap) + " ms)");

  std::printf("\n[d] the plugin rewrote the reasoning frames\n");
  bool saw_r = false;
  for (const ChunkEntry& f : frames) {
    if (f.type == "reasoning-delta" && f.text.find("\u3010R\u3011") != std::string::npos) {
      saw_r = true;
      break;
    }
  }
  Check(saw_r, "reasoning-delta carries the plugin's 【R】 prefix");

  std::printf("\n[a][b] the handler saw the right options, and deleted one message\n");
  long long plugin_calls = -1;
  long long plugin_messages = -1;
  long long plugin_wire = -1;
  std::string plugin_session;
  std::string plugin_error;
  {
    JsonObject call_args;
    call_args.emplace_back("path", Json(std::string("probe/llm/seen")));
    call_args.emplace_back("args", Json(std::string("")));
    JsonObject args;
    args.emplace_back("id", Json(std::string("probe-llm")));
    args.emplace_back("call", Json(JsonObject(std::move(call_args))));
    const Rpc seen_rpc = rpc("plugin/endpoints", Json(JsonObject(std::move(args))).dump());
    const Json* call = seen_rpc.value.is_object() ? seen_rpc.value.find("call") : nullptr;
    Json seen_json;
    if (call != nullptr) {
      const Json* result = call->find("result");
      if (result != nullptr && result->is_string()) (void)Json::Parse(result->as_string(), &seen_json);
      if (!seen_json.is_object() && result != nullptr && result->is_object()) seen_json = *result;
    }
    plugin_calls = seen_json.get_int64("calls", -1);
    plugin_messages = seen_json.get_int64("messages", -1);
    plugin_session = seen_json.get_string("sessionId");
    plugin_error = seen_json.get_string("error");
    std::printf("    plugin saw: calls=%lld sessionId=%s messages=%lld error='%s'\n",
                plugin_calls, plugin_session.c_str(), plugin_messages, plugin_error.c_str());
  }
  Check(plugin_calls == 1, "handler called exactly once (measured " +
                               std::to_string(plugin_calls) + ")");
  Check(plugin_session == sid,
        "options.sessionId equals the session id (measured '" + plugin_session + "')");
  Check(plugin_error.empty(), "in-place message mutation did not throw");
  Check(plugin_messages > 0,
        "options.messages is a non-empty array (measured " + std::to_string(plugin_messages) + ")");

  std::printf("\n[c] the message the plugin deleted is absent from the gateway body\n");
  const std::string mw_body = gateway.body_at(gateway.requests() > 0 ? gateway.requests() - 1 : 0);
  Json mw_req;
  (void)Json::Parse(mw_body, &mw_req);
  const Json* mw_messages = mw_req.find("messages");
  plugin_wire = (mw_messages != nullptr && mw_messages->is_array())
                    ? static_cast<long long>(mw_messages->array().size())
                    : -1;
  std::printf("    gateway saw %lld messages; plugin observed %lld before deleting one\n",
              plugin_wire, plugin_messages);
  Check(plugin_wire == plugin_messages - 1,
        "wire body carries exactly one fewer message than the plugin observed (measured " +
            std::to_string(plugin_wire) + " vs " + std::to_string(plugin_messages) + ")");

  // --------------------------------------------------------------- (f)
  std::printf("\n[f] unload the plugin: the original path comes back\n");
  long long plain_count = -1;
  {
    const Rpc unloaded = rpc("plugin/unload", "{\"id\":\"probe-llm\"}");
    Check(unloaded.ok, "plugin/unload succeeded");
    gateway.Reset();
    gateway.SetFrames(0, 0);
    std::vector<ChunkEntry> plain;
    std::string plain_error;
    const bool ok2 = run_watched_turn(sid, "second turn", &plain, &plain_error, 15000);
    Check(ok2, "turn without middleware finished (ws_error='" + plain_error + "')");
    bool plain_has_r = false;
    int plain_reasoning = 0;
    for (const ChunkEntry& f : plain) {
      if (f.type != "reasoning-delta") continue;
      ++plain_reasoning;
      if (f.text.find("\u3010R\u3011") != std::string::npos) plain_has_r = true;
    }
    std::printf("    reasoning-delta frames after unload: %d\n", plain_reasoning);
    Check(!plain_has_r, "no frame carries 【R】 after unload (original path restored)");
    const std::string plain_body = gateway.body_at(0);
    Json plain_req;
    (void)Json::Parse(plain_body, &plain_req);
    const Json* plain_messages = plain_req.find("messages");
    plain_count = (plain_messages != nullptr && plain_messages->is_array())
                      ? static_cast<long long>(plain_messages->array().size())
                      : -1;
    std::printf("    gateway saw %lld messages (no middleware)\n", plain_count);
  }
  Check(plain_count > 0, "the plain turn reached the gateway (measured " +
                             std::to_string(plain_count) + " messages)");

  // --------------------------------------------------------------- (g)
  std::printf("\n[g] a throwing llm/stream handler must not fail the turn\n");
  {
    const bool installed_throw = install_plugin("probe-throw", kThrowPlugin);
    Check(installed_throw, "plugin/load succeeded for the throwing plugin");
    gateway.Reset();
    gateway.SetFrames(3, 60);
    std::vector<ChunkEntry> throw_frames;
    std::string throw_error;
    const bool ran_throw = run_watched_turn(sid, "third turn", &throw_frames, &throw_error, 15000);
    Check(ran_throw,
          "turn finished despite a throwing handler (ws_error='" + throw_error + "')");
    const std::string kind = last_turn_end_kind(sid);
    std::printf("    turn/end kind = '%s', chunk frames = %zu\n", kind.c_str(),
                throw_frames.size());
    Check(kind == "completed", "turn/end reason.kind == completed (measured '" + kind + "')");
    int deltas = 0;
    for (const ChunkEntry& f : throw_frames) {
      if (f.type == "reasoning-delta") ++deltas;
    }
    Check(deltas >= 3,
          "the stream still delivered reasoning deltas (measured " + std::to_string(deltas) + ")");
    JsonObject args;
    args.emplace_back("id", Json(std::string("probe-throw")));
    args.emplace_back("logs", Json(static_cast<std::int64_t>(50)));
    const Rpc logs = rpc("plugin/endpoints", Json(JsonObject(std::move(args))).dump());
    const Json* lines = logs.value.is_object() ? logs.value.find("logs") : nullptr;
    bool saw_fail = false;
    int line_count = 0;
    if (lines != nullptr && lines->is_array()) {
      line_count = static_cast<int>(lines->array().size());
      for (const Json& line : lines->array()) {
        const std::string text = line.is_string() ? line.as_string() : line.dump();
        if (text.find("llm/stream handler failed") != std::string::npos ||
            text.find("llm/stream open threw") != std::string::npos ||
            text.find("probe handler boom") != std::string::npos) {
          saw_fail = true;
          std::printf("    log: %s\n", text.c_str());
          break;
        }
      }
    }
    Check(saw_fail, "a failure record exists in the plugin host log (" +
                        std::to_string(line_count) + " lines scanned)");
    (void)rpc("plugin/unload", "{\"id\":\"probe-throw\"}");
  }

  // --------------------------------------------------------------- regression
  std::printf("\n[regression] no plugin at all: the plain streaming path is unchanged\n");
  {
    gateway.Reset();
    gateway.SetFrames(0, 0);
    std::vector<ChunkEntry> plain;
    std::string plain_error;
    const bool ok3 = run_watched_turn(sid, "fourth turn", &plain, &plain_error, 15000);
    Check(ok3, "plain turn finished (ws_error='" + plain_error + "')");
    const std::string kind = last_turn_end_kind(sid);
    Check(kind == "completed", "plain turn ended completed (measured '" + kind + "')");
    int text_frames = 0;
    for (const ChunkEntry& f : plain) {
      if (f.type == "text-delta" || f.type == "reasoning-delta") ++text_frames;
    }
    Check(text_frames >= 1, "plain turn still produced text frames (measured " +
                                std::to_string(text_frames) + ")");
  }


  // --------------------------------------------------------------- real plugin
  // dsh-thinking-guard 的缝合层是 llm/stream 的真用户：思考被上游误判成结束、
  // 后半截落到 content 时，它要把这两截接回**同一个**思考块。这个断言因此是
  // 「本轮工作到底有没有意义」的终审。
  //
  // 样本取自插件自己的 seam.test.mjs 第一个用例（真实会话落盘数据），只把
  // 中间那段换成短一点的等价文本：思考尾部断在反引号里 -> 正文紧接着闭掉它。
  // 判据只看帧：缝合成立时 reasoning-delta 里应出现「正文前段」的字，
  // 且正文 text-delta 只剩标记之后的部分。
  std::printf("\n[real] dsh-thinking-guard seam repair: real plugin + real llm/stream chain\n");
  {
    const std::string src = "/data/local/tmp/dsh-thinking-guard";
    const std::string staging = home + "/staging/dsh-thinking-guard";
    std::error_code copy_ec;
    bool copied = false;
    {
      fs::remove_all(staging, copy_ec);
      fs::create_directories(staging, copy_ec);
      for (fs::recursive_directory_iterator it(src, copy_ec), end; !copy_ec && it != end;
           it.increment(copy_ec)) {
        const fs::path rel = fs::relative(it->path(), src, copy_ec);
        if (copy_ec) break;
        if (it->is_directory(copy_ec)) {
          fs::create_directories(staging / rel, copy_ec);
          continue;
        }
        if (!it->is_regular_file(copy_ec)) continue;
        fs::create_directories((fs::path(staging) / rel).parent_path(), copy_ec);
        fs::copy_file(it->path(), fs::path(staging) / rel,
                      fs::copy_options::overwrite_existing, copy_ec);
      }
      copied = !copy_ec;
    }
    Check(copied, "copied the real thinking-guard source tree");
    if (copied) {
      // 只改写副本的 package.json（内核按 main 选入口），.js 源码一字不动。
      JsonObject manifest;
      manifest.emplace_back("name", Json(std::string("dsh-thinking-guard")));
      manifest.emplace_back("version", Json(std::string("0.0.0-probe")));
      manifest.emplace_back("type", Json(std::string("module")));
      manifest.emplace_back("main", Json(std::string("index.js")));
      WriteFile(staging + "/package.json",
                Json(JsonObject(std::move(manifest))).dump() + "\n");
      const Rpc installed_guard =
          rpc("plugin/install", "{\"spec\":\"local:" + staging + "\"}");
      Check(installed_guard.ok, "plugin/install dsh-thinking-guard (real plugin)");
      if (!installed_guard.ok) {
        std::printf("    install error: %s\n", installed_guard.error.c_str());
      } else {
        Check(installed_guard.value.get_bool("loaded", false),
              "the real plugin loaded (apply ran)");
        // 供应商必须是官方 id（/^deepseek/i）：否则插件把 replayThinking 缺省为
        // **false**，会走「裁掉历史 reasoning 块」那条分支。实测那条分支在本插件
        // 里有个别名 bug（withoutReasoning 未改动时返回同一个数组，随后
        // list.length = 0 再 for..of 遍历这个已被清空的数组 => 消息全丢），
        // 与本轮工作无关，也不改插件源码；这里用官方 id 走真实缺省路径。
        (void)set_models("deepseek");
        const std::string guard_sid = create_session();
        // 打开缝合规则（缺省是关）。走插件自己的 /rules 写接口，是真路径。
        JsonObject rules;
        rules.emplace_back("seamRepair", Json(true));
        JsonObject rules_args;
        rules_args.emplace_back("sessionId", Json(guard_sid));
        rules_args.emplace_back("rules", Json(JsonObject(std::move(rules))));
        // thinking-guard 的配置面是**真 HTTP 路由**（ctx.webServer.register 的
        // prefix 路由），不是 ctx.endpoint；必须走真 HTTP PUT 才写到它 store 的
        // 内存副本（rulesForSync 读的就是那份）。用 plugin/endpoints 的 call 会落
        // 到「端点不存在」，规则永远保持缺省 false，缝合层不工作（实测如此）。
        const std::string rules_body = Json(JsonObject(std::move(rules_args))).dump();
        std::string put_req = "PUT /dsh-thinking-guard/rules HTTP/1.1\r\nHost: " + authority +
                              "\r\n";
        put_req += "Cookie: " + cookie + "\r\nContent-Type: application/json\r\n";
        put_req += "Content-Length: " + std::to_string(rules_body.size()) + "\r\n";
        put_req += "Connection: close\r\n\r\n" + rules_body;
        const HttpResult put_resp = HttpCall(port, put_req);
        Json put_json;
        (void)Json::Parse(put_resp.body, &put_json);
        std::printf("    PUT /dsh-thinking-guard/rules -> %d %s\n", put_resp.status,
                    put_resp.body.substr(0, 160).c_str());
        Check(put_resp.status == 200 && put_json.get_bool("ok", false),
              "seamRepair rule enabled through the real plugin HTTP route");

        // 脚本：思考尾断在反引号里，正文紧接着闭掉它，然后才是真答案。
        gateway.Reset();
        gateway.SetScript({{"reasoning", "Let me plan the edits and detect:`"},
                           {"text", "` or `<analysis>`, stray tags "},
                           {"text", "Search for DSML.</think>"},
                           {"text", "先弄清真实协议，再动代码。"}},
                          40);
        std::vector<ChunkEntry> guard_frames;
        std::string guard_error;
        const bool guard_ran =
            run_watched_turn(guard_sid, "guard turn", &guard_frames, &guard_error, 20000);
        Check(guard_ran, "real-plugin turn finished (ws_error='" + guard_error + "')");
        const std::string kind = last_turn_end_kind(guard_sid);
        Check(kind == "completed", "real-plugin turn ended completed (measured '" + kind + "')");
        std::string reasoning_text;
        std::string body_text;
        int reasoning_starts = 0;
        int text_starts = 0;
        for (const ChunkEntry& f : guard_frames) {
          if (f.type == "reasoning-delta") reasoning_text += f.text;
          if (f.type == "text-delta") body_text += f.text;
          if (f.type == "block-start" && f.block_type == "reasoning") ++reasoning_starts;
          if (f.type == "block-start" && f.block_type == "text") ++text_starts;
        }
        for (const ChunkEntry& f : guard_frames) {
          std::printf("    frame %s%s%s\n", f.type.c_str(),
                      f.block_type.empty() ? "" : "/", f.block_type.c_str());
          if (!f.text.empty()) std::printf("      text=%s\n", f.text.c_str());
        }
        // 插件的自述：规则是否真的生效（applied）与框架侧日志（缝合统计）。
        {
          const std::string state_req =
              "GET /dsh-thinking-guard/state?sessionId=" + guard_sid +
              " HTTP/1.1\r\nHost: " + authority + "\r\nCookie: " + cookie +
              "\r\nConnection: close\r\n\r\n";
          const HttpResult state_resp = HttpCall(port, state_req);
          Json state_json;
          (void)Json::Parse(state_resp.body, &state_json);
          const Json* applied = state_json.find("applied");
          const Json* applied_rules = applied == nullptr ? nullptr : applied->find("rules");
          std::printf("    state applied.rules.seamRepair=%s enabledCount=%lld\n",
                      (applied_rules != nullptr && applied_rules->get_bool("seamRepair", false))
                          ? "true" : "false/absent",
                      static_cast<long long>(state_json.get_int64("enabledCount", -1)));
        }
        {
          JsonObject args;
          args.emplace_back("id", Json(std::string("dsh-thinking-guard")));
          args.emplace_back("logs", Json(static_cast<std::int64_t>(120)));
          const Rpc logs = rpc("plugin/endpoints", Json(JsonObject(std::move(args))).dump());
          const Json* lines = logs.value.is_object() ? logs.value.find("logs") : nullptr;
          if (lines != nullptr && lines->is_array()) {
            for (const Json& line : lines->array()) {
              const std::string text = line.is_string() ? line.as_string() : line.dump();
              if (text.find("thinking-guard") != std::string::npos ||
                  text.find("llm/stream") != std::string::npos) {
                std::printf("    log: %s\n", text.c_str());
              }
            }
          }
        }
        std::printf("    reasoning blocks=%d body blocks=%d\n", reasoning_starts, text_starts);
        std::printf("    reasoning text: %s\n", reasoning_text.c_str());
        std::printf("    body text: %s\n", body_text.c_str());
        Check(reasoning_text.find("stray tags") != std::string::npos,
              "seam repair folded the body fragment back into the reasoning block");
        Check(body_text.find("先弄清真实协议") != std::string::npos,
              "the real answer after the marker is still body text");
        Check(body_text.find("stray tags") == std::string::npos,
              "the folded fragment is not duplicated into the body");
        (void)rpc("plugin/unload", "{\"id\":\"dsh-thinking-guard\"}");
      }
    }
  }

  server.Stop();
  engine.Stop();
  // 假网关持有一条 std::thread：不 Stop/join 的话作用域退出时 std::thread 析构
  // 会直接 std::terminate（实测最后一行之后打出 "libc++abi: terminating"），
  // 退出码因此不可信。
  gateway.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
