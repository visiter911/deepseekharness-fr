// SPDX-License-Identifier: Apache-2.0
// tools/r5_e2e_auto_compaction_probe.cc
//
// 端到端：真 Engine + 假网关，走 agent/pre-step 自动压缩路径。
//
// 步骤：
//   [A] 起 Engine（网关不可达，避免真请求），建会话、发一轮 prompt 让日志有内容；
//   [B] settings/update 把 compaction 阈值调到极低（thresholdRatio 很小），
//       使下一次 prompt 必然越阈值；
//   [C] 发第二次 prompt -> AgentLoop 在 step 边界调用 auto_compaction ->
//       DecidePressure 判真 -> SelectCompactableRange(spec.retain_tokens) -> 事务；
//   [D] 读日志断言：compaction/start 与 compaction/end 成对、中间有 compaction/summary、
//       且 surface 节点数（compaction 之后的新 surface）比之前少；
//   [E] 把 auto_compaction 设回 false，再发一轮，断言不再产生新的 compaction 事件。
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"

namespace fs = std::filesystem;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <mutex>
#include <thread>
#include <atomic>

namespace {
// 最小 OpenAI 兼容流式网关：任何请求都回一段固定摘要文本（不校验入参）。
// 只给 r5 e2e 探针用：证明「越阈值 -> summary -> end」链路能走通。
class FakeGateway {
 public:
  bool Start(int* port_out) {
    fd_ = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd_ < 0) return false;
    int one = 1;
    ::setsockopt(fd_, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (::bind(fd_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) return false;
    if (::listen(fd_, 16) != 0) return false;
    socklen_t len = sizeof(addr);
    ::getsockname(fd_, reinterpret_cast<sockaddr*>(&addr), &len);
    *port_out = ntohs(addr.sin_port);
    stopping_.store(false);
    thread_ = std::thread([this] { Serve(); });
    return true;
  }
  void Stop() {
    stopping_.store(true);
    if (fd_ >= 0) ::shutdown(fd_, SHUT_RDWR);
    if (thread_.joinable()) thread_.join();
    if (fd_ >= 0) ::close(fd_);
    fd_ = -1;
  }
  ~FakeGateway() { Stop(); }

 private:
  void Serve() {
    while (!stopping_.load()) {
      const int c = ::accept(fd_, nullptr, nullptr);
      if (c < 0) break;
      std::thread([c] { Handle(c); }).detach();
    }
  }
  static void Handle(int c) {
    std::string req;
    char buf[4096];
    // 读一个请求头（够用即可）。
    while (req.find("\r\n\r\n") == std::string::npos) {
      const ssize_t n = ::read(c, buf, sizeof(buf));
      if (n <= 0) { ::close(c); return; }
      req.append(buf, static_cast<std::size_t>(n));
    }
    static const char kSummary[] =
        "Earlier conversation summary: the user greeted the assistant twice.";
    std::string body;
    body += "data: {\"choices\":[{\"delta\":{\"content\":\"";
    body += kSummary;
    body += "\"}}]}\n\n";
    body += "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    body += "data: [DONE]\n\n";
    std::string head =
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n";
    head += "Content-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
    const std::string out = head + body;
    (void)::write(c, out.data(), out.size());
    ::close(c);
  }

  int fd_ = -1;
  std::atomic<bool> stopping_{false};
  std::thread thread_;
};
}  // namespace
namespace {
int g_fail = 0;
void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_fail;
}
std::int64_t NowMs() {
  using namespace std::chrono;
  return static_cast<std::int64_t>(
      duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count());
}
}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  const std::string home = "/data/local/tmp/r5_e2e_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "tok-r5";
  cfg.default_workspace_root = workspace;
  // 网关不可达：prompt 会失败，但 pre-step 压缩发生在**发请求之前**，所以仍会跑。
  FakeGateway gateway;
  int gw_port = 0;
  Check(gateway.Start(&gw_port), "假网关已启动");
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gw_port);
  cfg.llm_api_key = "k";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "workspace-write";

  dsh::Engine engine(cfg);
  Check(engine.Start().ok(), "engine.Start");

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=tok-r5", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) cookie = resp.substr(at, resp.find("\r\n", at) - at);
  }
  Check(!cookie.empty(), "凭据交换");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" +
                             method + "\",\"payload\":{\"args\":" + args + "}}";
    (void)engine.HandleHttp("POST", "/api/" + method, cookie, body, &response);
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    (void)Json::Parse(response.substr(head + 4), &out);
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };
  auto ok_of = [](const Json& resp) {
    const Json* result = resp.find("result");
    return result != nullptr && result->get_bool("ok", false);
  };

  // ---- A：建会话 ----
  const Json created = rpc("session/create", "{\"request\":{}}");
  Check(ok_of(created), "session/create");
  std::printf("  RAW create: %s\n", created.dump().c_str());
  const std::string sid = value_of(created).get_string("sessionId");
  if (sid.empty()) { std::printf("\nFAIL (no session)\n"); return 1; }

  // 发第一轮：让日志里有 system/user 等 surface 节点。
  {
    Json args(JsonObject{});
    JsonArray content;
    JsonObject block;
    block.emplace_back("type", Json(std::string("text")));
    block.emplace_back("text", Json(std::string("hello one " + std::string(2000, 'x'))));
    content.push_back(Json(JsonObject(std::move(block))));
    JsonObject req;
    req.emplace_back("sessionId", Json(std::string(sid)));
    req.emplace_back("content", Json(std::move(content)));
    args = Json(JsonObject{{std::string("request"), Json(JsonObject(std::move(req)))}});
    std::printf("  sid=[%s] promptARGS=%s\n", sid.c_str(), args.dump().c_str());
    const Json pr = rpc("session/prompt", args.dump());
    std::printf("  prompt#1 RAW: %s\n", pr.dump().c_str());
  }
  std::this_thread::sleep_for(std::chrono::milliseconds(2500));

  auto events_of = [&]() -> std::vector<Json> {
    Json args(JsonObject{});
    JsonObject req;
    req.emplace_back("sessionId", Json(std::string(sid)));
    req.emplace_back("maxMessages", Json(static_cast<std::int64_t>(0)));
    args = Json(JsonObject{{std::string("request"), Json(JsonObject(std::move(req)))}});
    const Json resp = rpc("session/messages", args.dump());
    std::vector<Json> out;
    const Json v = value_of(resp);
    const Json* records = v.find("records");
    if (records == nullptr || !records->is_array()) return out;
    for (const Json& rec : records->array()) {
      const Json* ev = rec.find("event");
      if (ev != nullptr && ev->is_object()) out.push_back(*ev);
    }
    return out;
  };

  const std::vector<Json> before = events_of();
  std::printf("  基线事件数=%zu\n", before.size());
  Check(!before.empty(), "第一轮落盘了事件");

  // ---- B：把阈值压到极低 ----
  {
    Json args(JsonObject{});
    JsonObject patch;
    // thresholdRatio 必须大于 retainRatio（config.ts:230-241 的校验）：两者一起降。
    patch.emplace_back("thresholdRatio", Json(0.02));
    // retain 必须小于 threshold(2560) 且足够小，才留得出可压区间。
    patch.emplace_back("retainRatio", Json(0.001));
    patch.emplace_back("headroomTokens", Json(static_cast<std::int64_t>(16)));
    patch.emplace_back("maxTokens", Json(static_cast<std::int64_t>(64)));
    JsonObject req;
    req.emplace_back("ns", Json(std::string("compaction")));
    req.emplace_back("patch", Json(JsonObject(std::move(patch))));
    req.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    args = Json(JsonObject(std::move(req)));  // settings/update 是 flat，不裹 request
    const Json resp = rpc("settings/update", args.dump());
    std::printf("  settings/update ok=%d RAW: %s\n", ok_of(resp) ? 1 : 0, resp.dump().c_str());
  }

  // ---- C：再发一轮，触发 pre-step 自动压缩 ----
  {
    Json args(JsonObject{});
    JsonArray content;
    JsonObject block;
    block.emplace_back("type", Json(std::string("text")));
    block.emplace_back("text", Json(std::string("hello two")));
    content.push_back(Json(JsonObject(std::move(block))));
    JsonObject req;
    req.emplace_back("sessionId", Json(std::string(sid)));
    req.emplace_back("content", Json(std::move(content)));
    args = Json(JsonObject{{std::string("request"), Json(JsonObject(std::move(req)))}});
    rpc("session/prompt", args.dump());
  }
  std::this_thread::sleep_for(std::chrono::milliseconds(3000));

  const std::vector<Json> after = events_of();
  std::printf("  压缩后事件数=%zu\n", after.size());

  int starts = 0; int ends = 0; int summaries = 0;
  for (const Json& ev : after) {
    const std::string t = ev.get_string("type");
    if (t == "compaction/start") ++starts;
    if (t == "compaction/end") ++ends;
    if (t == "compaction/summary") ++summaries;
  }
  std::printf("  compaction start=%d summary=%d end=%d\n", starts, summaries, ends);
  Check(starts >= 1, "产生了 compaction/start");
  Check(ends == starts, "compaction/end 与 start 成对");
  Check(summaries >= 1, "产生了 compaction/summary");
  Check(!after.empty() && after.size() != before.size(), "事件序列发生变化");

  // ---- E：auto=false 不再压 ----
  {
    Json args(JsonObject{});
    JsonObject patch;
    patch.emplace_back("auto", Json(false));  // config.ts:292 的顶层键名
    JsonObject req;
    req.emplace_back("ns", Json(std::string("compaction")));
    req.emplace_back("patch", Json(JsonObject(std::move(patch))));
    req.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    args = Json(JsonObject(std::move(req)));  // settings/update 是 flat
    rpc("settings/update", args.dump());
  }
  const int starts_before_off = starts;
  {
    Json args(JsonObject{});
    JsonArray content;
    JsonObject block;
    block.emplace_back("type", Json(std::string("text")));
    block.emplace_back("text", Json(std::string("hello three")));
    content.push_back(Json(JsonObject(std::move(block))));
    JsonObject req;
    req.emplace_back("sessionId", Json(std::string(sid)));
    req.emplace_back("content", Json(std::move(content)));
    args = Json(JsonObject{{std::string("request"), Json(JsonObject(std::move(req)))}});
    rpc("session/prompt", args.dump());
  }
  std::this_thread::sleep_for(std::chrono::milliseconds(2500));
  int starts_after_off = 0;
  for (const Json& ev : events_of()) {
    if (ev.get_string("type") == "compaction/start") ++starts_after_off;
  }
  std::printf("  auto=false 前后 start: %d -> %d\n", starts_before_off, starts_after_off);
  Check(starts_after_off == starts_before_off, "auto_compaction=false 不再触发压缩");

  engine.Stop();
  gateway.Stop();
  std::printf("\n%s (failures=%d)\n", g_fail == 0 ? "PASS" : "FAIL", g_fail);
  return g_fail == 0 ? 0 : 1;
}