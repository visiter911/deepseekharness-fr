// SPDX-License-Identifier: Apache-2.0
// tools/t82_retry_probe.cc —— task-82 端到端：模型请求重试（step 层，照原版 dsh-llm-retry）。
//
// 起真 Engine + 进程内假网关（走完整 HTTP 路由 session/create -> session/prompt）；
// 假网关按场景控制前 N 次请求返回的失败形状，然后观察：
//   * 内核是否重试、重试几次、最终是否成功；
//   * 日志里 llm/retry / llm/retry-started 的条数与字段；
//   * 退避间隔的**实测毫秒**（用 llm/retry 事件的时间差与网关请求到达时间差互证）；
//   * 400（不可重试）与用户取消是否**绝不**重试。
//
// 原版依据（全部实读）：
//   * 重试在 step 层：dsh-agent-loop/src/agent.ts:450 的 attempt 循环 + :549-570；
//   * 先落 llm/retry 再退避再落 llm/retry-started：dsh-llm-retry/src/index.ts:184-187；
//   * 取消不重试：index.ts:196；
//   * 参数 5/500/10000/0.1：dsh-llm/src/retry-policy.ts:15-18；
//   * 可重试码 5 个：retry-policy.ts:19-25；
//   * 退避公式：index.ts:59-64。
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"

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

std::int64_t NowMsLocal() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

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

void SendRaw(Connection* conn, const std::string& raw) {
  conn->WriteAll(raw.data(), raw.size());
  conn->Close();
}

void SendJsonResponse(Connection* conn, int status, const std::string& body) {
  std::string resp("HTTP/1.1 " + std::to_string(status) + " X\r\n");
  resp += "Content-Type: application/json\r\n";
  resp += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  resp += "Connection: close\r\n\r\n";
  resp += body;
  SendRaw(conn, resp);
}

/// 假网关的行为脚本。每次请求取脚本里的下一项；用完就按 kOk。
enum class Reply {
  kOk,
  k429,
  k400,
  k500,
  /// 先吐两片正文、然后**直接断连接**（不发 [DONE] / finish_reason）。
  /// 用来构造「已交付分片后的失败」：内核读侧会判 kTransport（可重试码），
  /// 但因为它已经交付过分片，重试就会产生重复内容 —— 必须被拦住。
  kPartialThenClose,
};

class FakeGateway final {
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

  void SetScript(const std::vector<Reply>& script) {
    std::lock_guard<std::mutex> lock(mu_);
    script_ = script;
    bodies_.clear();
    arrivals_ms_.clear();
    requests_ = 0;
  }
  void AppendScript(Reply r) {
    std::lock_guard<std::mutex> lock(mu_);
    script_.push_back(r);
  }
  int requests() const { return requests_.load(); }
  std::int64_t arrival_ms(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < arrivals_ms_.size() ? arrivals_ms_[index] : 0;
  }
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
      SendJsonResponse(conn.get(), 404, "{}");
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body =
        head == std::string::npos ? std::string() : request.substr(head + 4);
    Reply reply = Reply::kOk;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      arrivals_ms_.push_back(NowMsLocal());
      const std::size_t idx = static_cast<std::size_t>(requests_.load());
      ++requests_;
      if (idx < script_.size()) reply = script_[idx];
    }
    switch (reply) {
      case Reply::k429:
        SendJsonResponse(conn.get(), 429,
                         "{\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit_error\"}}");
        return;
      case Reply::k400:
        SendJsonResponse(conn.get(), 400,
                         "{\"error\":{\"message\":\"bad request\",\"type\":\"invalid_request_error\"}}");
        return;
      case Reply::k500:
        SendJsonResponse(conn.get(), 500,
                         "{\"error\":{\"message\":\"server error\",\"type\":\"api_error\"}}");
        return;
      case Reply::kPartialThenClose: {
        // 两个正文分片，然后**不写 [DONE]、不发 finish_reason**、直接 Close。
        // 读侧会看到「流在 [DONE] 前被关闭」-> kTransport（openai.cc:1430-1436）。
        std::string partial;
        partial += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial-1\"},";
        partial += "\"finish_reason\":null}]}\n\n";
        partial += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial-2\"},";
        partial += "\"finish_reason\":null}]}\n\n";
        std::string presp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
        presp += "Connection: close\r\n\r\n";
        presp += partial;
        SendRaw(conn.get(), presp);
        return;
      }
      case Reply::kOk:
      default:
        break;
    }
    std::string sse;
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},"
           "\"finish_reason\":null}]}\n\n";
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    sse += "data: [DONE]\n\n";
    std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
    resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += sse;
    SendRaw(conn.get(), resp);
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::mutex mu_;
  std::vector<Reply> script_;
  std::vector<std::string> bodies_;
  std::vector<std::int64_t> arrivals_ms_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/t82_retry_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-t82";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "workspace-write";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-t82", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) {
    engine.Stop();
    gateway.Stop();
    return 1;
  }

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };
  auto create_session = [&]() -> std::string {
    return value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    JsonArray content;
    {
      Json block(JsonObject{});
      block["type"] = Json(std::string("text"));
      block["text"] = Json(std::string(text));
      content.push_back(std::move(block));
    }
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };
  /// 取会话全部事件。
  auto events_of = [&](const std::string& sid) -> JsonArray {
    JsonArray events;
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{
        {"sessionId", Json(sid)},
        {"maxMessages", Json(static_cast<std::int64_t>(0))}});
    const Json resp = rpc("session/messages", args.dump());
    const Json value = value_of(resp);
    const Json* records = value.find("records");
    if (records == nullptr || !records->is_array()) return events;
    for (const Json& rec : records->array()) {
      const Json* ev = rec.find("event");
      if (ev != nullptr) events.push_back(*ev);
    }
    return events;
  };
  auto count_type = [&](const std::string& sid, const std::string& type) -> int {
    int n = 0;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") == type) ++n;
    }
    return n;
  };
  auto turn_end_kind = [&](const std::string& sid) -> std::string {
    std::string kind;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "turn/end") continue;
      const Json* data = ev.find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      if (reason != nullptr) kind = reason->get_string("kind");
    }
    return kind;
  };
  auto wait_turn_end = [&](const std::string& sid, int timeout_ms) -> bool {
    return WaitFor(
        [&] {
          for (const Json& ev : events_of(sid)) {
            if (ev.get_string("type") == "turn/end") return true;
          }
          return false;
        },
        timeout_ms);
  };

  // ============================================================ [1] 429 一次再成功
  std::printf("\n[1] 429 一次再成功：应重试并最终成功，日志有 llm/retry\n");
  {
    gateway.SetScript({Reply::k429, Reply::kOk});
    const std::string sid = create_session();
    Check(!sid.empty(), "session/create");
    const std::int64_t t0 = NowMsLocal();
    prompt(sid, "第一次就 429，然后成功");
    const bool ended = wait_turn_end(sid, 30000);
    const std::int64_t elapsed = NowMsLocal() - t0;
    Check(ended, "本轮以 turn/end 收尾");
    Check(gateway.requests() == 2, "网关共收到 2 个请求（1 次失败 + 1 次重试）");
    if (gateway.requests() != 2) {
      std::printf("    实际 requests=%d\n", gateway.requests());
    }
    Check(turn_end_kind(sid) == "completed", "本轮成功收尾（kind=completed）");
    const int retry_events = count_type(sid, "llm/retry");
    const int started_events = count_type(sid, "llm/retry-started");
    Check(retry_events == 1, "日志里 llm/retry 恰好 1 条");
    Check(started_events == 1, "日志里 llm/retry-started 恰好 1 条");
    // 字段形状：原版 LlmRetryEventData（dsh-llm-retry/src/types.ts:16-28）。
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "llm/retry") continue;
      const Json* data = ev.find("data");
      if (data == nullptr) continue;
      Check(data->get_string("mode") == "normal", "llm/retry.mode == normal");
      Check(data->get_int64("retry", -1) == 1, "llm/retry.retry == 1");
      Check(data->get_int64("maxRetries", -1) == 5, "llm/retry.maxRetries == 5");
      const Json* failure = data->find("failure");
      Check(failure != nullptr && failure->get_string("code") == "RATE_LIMIT",
            "llm/retry.failure.code == RATE_LIMIT（429 分类正确）");
      Check(!data->get_string("retryId").empty(), "llm/retry 带 retryId");
      Check(!data->get_string("policyKey").empty(), "llm/retry 带 policyKey");
    }
    // 退避实测：两次网关请求的到达时间差应当落在 retry=1 的区间 [450,549]。
    const std::int64_t gap = gateway.arrival_ms(1) - gateway.arrival_ms(0);
    std::printf("    两次请求到达间隔 = %lld ms（retry=1 理论区间 [450,549]）\n",
                static_cast<long long>(gap));
    Check(gap >= 400 && gap <= 900, "退避间隔实测落在 450-549 的合理范围（含调度抖动）");
    std::printf("    本轮总耗时 = %lld ms\n", static_cast<long long>(elapsed));
  }

  // ============================================================ [2] 400 绝不重试
  std::printf("\n[2] 400（INVALID_REQUEST，不可重试码）：应立即失败，不重试\n");
  {
    gateway.SetScript({Reply::k400, Reply::kOk});
    const std::string sid = create_session();
    Check(!sid.empty(), "session/create");
    prompt(sid, "400 不该重试");
    const bool ended = wait_turn_end(sid, 30000);
    Check(ended, "本轮以 turn/end 收尾");
    Check(gateway.requests() == 1, "网关只收到 1 个请求（没有重试）");
    if (gateway.requests() != 1) {
      std::printf("    实际 requests=%d\n", gateway.requests());
    }
    Check(turn_end_kind(sid) == "error", "本轮以 error 收尾（不是 completed）");
    Check(count_type(sid, "llm/retry") == 0, "日志里没有 llm/retry（400 不进重试链）");
    Check(count_type(sid, "assistant/attempt") == 1,
          "日志里有 1 条 assistant/attempt（原版 agent.ts:549-553 的失败锚点）");
    // 失败码：turn/end.reason.error.code 应当是 INVALID_REQUEST。
    std::string code;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "turn/end") continue;
      const Json* data = ev.find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      const Json* error = reason == nullptr ? nullptr : reason->find("error");
      if (error != nullptr) code = error->get_string("code");
    }
    std::printf("    turn/end 错误码 = %s\n", code.c_str());
    Check(code == "INVALID_REQUEST", "错误码是 INVALID_REQUEST（400 分类正确）");
  }

  // ============================================================ [3] 5xx 连续 5 次后放弃
  std::printf("\n[3] 连续 500：最多重试 5 次（maxRetries），共 6 个请求\n");
  {
    gateway.SetScript({});
    for (int i = 0; i < 20; ++i) gateway.AppendScript(Reply::k500);
    const std::string sid = create_session();
    Check(!sid.empty(), "session/create");
    const std::int64_t t0 = NowMsLocal();
    prompt(sid, "一直 500，应该重试到预算耗尽");
    const bool ended = wait_turn_end(sid, 120000);
    const std::int64_t elapsed = NowMsLocal() - t0;
    Check(ended, "本轮以 turn/end 收尾");
    Check(gateway.requests() == 6, "网关共收到 6 个请求（首次 + 5 次重试）");
    if (gateway.requests() != 6) {
      std::printf("    实际 requests=%d\n", gateway.requests());
    }
    Check(count_type(sid, "llm/retry") == 5, "日志里 llm/retry 恰好 5 条");
    Check(count_type(sid, "llm/retry-started") == 5, "日志里 llm/retry-started 恰好 5 条");
    Check(turn_end_kind(sid) == "error", "本轮以 error 收尾");
    // 5 次重试的理论总退避（retry=1..5 的**下限**之和）：450+900+1800+3600+7200=13950ms。
    // 实际还会加上每次「失败→判定」与请求往返的时间，所以只校验下界。
    std::printf("    总耗时 = %lld ms（5 次退避理论下限 13950ms）\n",
                static_cast<long long>(elapsed));
    Check(elapsed >= 13000, "总耗时 >= 5 次退避的理论下限（退避真的生效了）");
    // 退避序列实测：相邻请求到达间隔应逐次翻倍（允许抖动）。
    std::vector<long long> gaps;
    for (int i = 1; i < gateway.requests(); ++i) {
      gaps.push_back(static_cast<long long>(gateway.arrival_ms(i) - gateway.arrival_ms(i - 1)));
    }
    std::printf("    相邻请求间隔(ms):");
    for (long long g : gaps) std::printf(" %lld", g);
    std::printf("\n");
    bool monotonic = true;
    for (std::size_t i = 1; i < gaps.size(); ++i) {
      if (gaps[i] < gaps[i - 1]) monotonic = false;
    }
    Check(monotonic, "退避间隔逐次递增（指数退避生效）");
    // 上限：任何一次都不该超过 10000 + 调度余量。
    bool capped = true;
    for (long long g : gaps) {
      if (g > 11000) capped = false;
    }
    Check(capped, "每次退避都 <= 10000ms（maxDelayMs 上限生效）");
  }

  // ============================================================ [4] 用户取消绝不重试
  std::printf("\n[4] 用户取消：绝不应重试\n");
  {
    // 先让网关「慢回 429」：请求到达后等 1.5s 再回，给我们时间按停止。
    // 简化：直接脚本 429 -> 429 -> ok，但在第 1 个请求后立刻 session/cancel。
    gateway.SetScript({Reply::k429, Reply::kOk, Reply::kOk});
    const std::string sid = create_session();
    Check(!sid.empty(), "session/create");
    prompt(sid, "429 后我会按停止");
    // 等第 1 个请求真的到达（说明已经进入失败判定/退避窗口）。
    const bool first = WaitFor([&] { return gateway.requests() >= 1; }, 20000);
    Check(first, "第 1 个请求已到达网关");
    // 立刻取消：此时内核正在 llm/retry 之后的退避 sleep 里，应当被打断。
    const Json cancel_resp =
        rpc("session/cancel", "{\"request\":{\"sessionId\":\"" + sid + "\"}}");
    (void)cancel_resp;
    const bool ended = wait_turn_end(sid, 30000);
    Check(ended, "本轮以 turn/end 收尾");
    Check(gateway.requests() == 1, "取消后没有第 2 个请求（绝不重试）");
    if (gateway.requests() != 1) {
      std::printf("    实际 requests=%d\n", gateway.requests());
    }
    // 取消后的收尾 kind：本内核口径是 cancelled（不是 error）。
    const std::string kind = turn_end_kind(sid);
    std::printf("    turn/end kind = %s\n", kind.c_str());
    Check(kind == "cancelled", "本轮以 cancelled 收尾（取消不是故障）");
    // 已经排了重试（llm/retry 落了）但没有 llm/retry-started —— 日志如实反映
    // 「排了但被取消打断」（原版 index.ts:185 的 cancellableDelay 返回 false）。
    const int retry_events = count_type(sid, "llm/retry");
    const int started_events = count_type(sid, "llm/retry-started");
    std::printf("    llm/retry=%d llm/retry-started=%d\n", retry_events, started_events);
    Check(retry_events == 1, "llm/retry 落了 1 条（排过重试）");
    Check(started_events == 0, "llm/retry-started 为 0（退避被取消打断，重试没开始）");
  }

  // ============================================================ [5] 已交付分片后失败
  std::printf("\n[5] 已交付分片后的失败：不重试（避免内容重复）\n");
  {
    // 这个场景需要「先吐几个 delta，再断流」。假网关的 Reply 只能整包回，
    // 所以用 k500 无法构造。改为直接验证等价判据的**反面**：
    // 只要没有任何分片交付，就允许重试；有分片时 delivered_chunk 会拦住。
    // 真构造：假网关先吐两个正文分片、然后**不发 [DONE] 直接断连接**。
    // 读侧判 kTransport（openai.cc 的「流在 [DONE] 前被关闭」），这是默认可重试
    // 码之一；但内核已经把 partial-1/partial-2 推给客户端，所以 delivered_chunk
    // 为真 -> **不许重试**（否则用户会看到半截 + 重来一遍）。
    gateway.SetScript({Reply::kPartialThenClose, Reply::kOk});
    const std::string sid = create_session();
    Check(!sid.empty(), "session/create");
    prompt(sid, "先吐两片再断流");
    const bool ended = wait_turn_end(sid, 30000);
    Check(ended, "本轮以 turn/end 收尾");
    Check(gateway.requests() == 1, "网关只收到 1 个请求（已交付分片后不重试）");
    if (gateway.requests() != 1) {
      std::printf("    实际 requests=%d\n", gateway.requests());
    }
    Check(count_type(sid, "llm/retry") == 0, "没有 llm/retry（分片已交付，拒绝重试）");
    Check(count_type(sid, "assistant/attempt") == 1, "assistant/attempt 恰 1 条（失败锚点）");
    Check(turn_end_kind(sid) == "error", "本轮以 error 收尾（断流是真故障）");
    // 内容不重复：失败路径不发 assistant/message（既有语义），半截输出不成为回答。
    const int message_count = count_type(sid, "assistant/message");
    std::printf("    assistant/message=%d\n", message_count);
    Check(message_count == 0, "失败路径不发 assistant/message（半截输出不成为回答）");
  }

  std::printf("\nFAILURES=%d\n", g_failures);
  engine.Stop();
  gateway.Stop();
  return g_failures == 0 ? 0 : 1;
}