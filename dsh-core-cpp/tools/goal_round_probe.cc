// SPDX-License-Identifier: Apache-2.0
// tools/goal_round_probe.cc —— 真机探针：目标（goal）自动续跑。
//
// 不碰 App、不连外网：本进程里起一个假的 OpenAI 兼容网关（真 socket，SSE），
// 再起真实 Engine，用真实 HTTP 路由走完
//   session/create -> goals/create -> session/prompt
// 然后观察「一轮结束后内核会不会自己再跑一轮」。
//
// 覆盖五条断言（对应 engine.cc RunPrompt 末尾的续跑判定与安全阀）：
//   A) maxGoalRounds=2，默认 goal.maxAutoRounds=3：
//      应当跑 3 轮（1 轮用户 + 2 轮自动），roundsStarted==2，activation 变 disarmed。
//   B) 设置 goal.maxAutoRounds=1（安全阀），maxGoalRounds=10：
//      只跑 2 轮，roundsStarted==1，activation 仍是 armed（轮次没用完）。
//   C) 先 pause 再 prompt：一轮都不续跑，roundsStarted==0，activation disarmed。
//   D1) 网关第一次 500（默认重试码 SERVER），之后正常：内核应**重试并成功**，
//       这一轮不能被当成失败（否则不续跑），也不能重复记账（否则 roundsStarted
//       与日志里的 goal 轮次对不上）—— 验证重试与 goal 续跑的正确交互。
//   D2) 网关连续 500：重试预算（maxRetries=5）耗尽 -> 本轮真失败 -> goal 不续跑、
//       不记账（原 [D] 的「出错不续跑」意图保留在这里，而不是靠改输入绕开）。
//
// 用法（NDK 交叉编译，推到模拟器跑；见 tools/build_goal_round_probe.ps1）：
//   adb push goal_round_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/goal_round_probe
//   adb shell /data/local/tmp/goal_round_probe
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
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

// ---------------------------------------------------------------- 假网关
//
// 只实现 /v1/chat/completions 的流式响应。行为由 mode 决定，按请求顺序计数，
// 这个计数就是「内核到底跑了几轮」的直接证据。
class FakeGateway final {
 public:
  bool Start() {
    dsh::Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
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

  /// 每个场景开跑前把计数清零并设定回包行为。
  void Reset(int mode) {
    mode_ = mode;
    requests_ = 0;
  }

  int requests() const { return requests_.load(); }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }

  static std::string ReadRequest(Connection* conn) {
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

  void Handle(std::unique_ptr<Connection> conn) {
    const std::string request = ReadRequest(conn.get());
    // 只关心 POST /v1/chat/completions；其它（探针不发）一律 404。
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      const std::string body = "{}";
      std::string resp = "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n";
      resp += "Content-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
      resp += body;
      conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    const int index = ++requests_;
    // kModeError   只让第 1 个请求 500（第 2 个起成功）—— 用来构造「一次可重试失败」。
    // kModeErrorAll 每个请求都 500 —— 用来构造「重试预算耗尽」。
    const bool fail = (mode_ == kModeError && index == 1) || mode_ == kModeErrorAll;
    std::string body;
    if (fail) {
      body = "{\"error\":{\"message\":\"probe forced failure\"}}";
      std::string resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\n";
      resp += "Content-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
      resp += body;
      conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    // 正常 SSE：一段正文 + finish_reason + [DONE]。三轮之间只有 request 计数不同，
    // 正文里带上轮次号只是为了让日志好读。
    body += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"round " +
            std::to_string(index) + " done\"},\"finish_reason\":null}]}\n\n";
    body += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    body += "data: [DONE]\n\n";
    std::string resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n";
    resp += "Content-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
    resp += body;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

 public:
  static constexpr int kModeOk = 0;
  static constexpr int kModeError = 1;
  static constexpr int kModeErrorAll = 2;

 private:
  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> mode_{kModeOk};
  std::atomic<int> requests_{0};
};

// ---------------------------------------------------------------- HTTP / RPC

std::string HttpCall(std::uint16_t port, const std::string& request) {
  dsh::ConnectOptions opts;
  opts.host = "127.0.0.1";
  opts.port = port;
  opts.timeout_ms = 5000;
  std::unique_ptr<Connection> conn;
  if (!dsh::Connect(opts, &conn).ok()) return std::string();
  conn->WriteAll(request.data(), request.size());
  std::string response;
  char buf[8192];
  for (;;) {
    std::size_t n = 0;
    if (!conn->ReadSome(buf, sizeof(buf), &n).ok()) break;
    if (n == 0) break;
    response.append(buf, n);
    const std::size_t head_end = response.find("\r\n\r\n");
    if (head_end == std::string::npos) continue;
    const std::size_t cl_pos = response.find("Content-Length: ");
    if (cl_pos == std::string::npos || cl_pos > head_end) break;
    const long long want = std::atoll(response.c_str() + cl_pos + 16);
    if (static_cast<long long>(response.size() - (head_end + 4)) >= want) break;
  }
  conn->Close();
  return response;
}

std::string JsonPost(const std::string& path, const std::string& cookie,
                     const std::string& body) {
  std::string req = "POST " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += "Content-Type: application/json\r\n";
  req += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  req += "Connection: close\r\n\r\n";
  req += body;
  return req;
}

std::string Envelope(const std::string& method, const std::string& args) {
  std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
  body += method;
  body += "\",\"payload\":{\"args\":";
  body += args;
  body += "}}";
  return body;
}

/// 轮询等待（续跑跑在 detached 线程上，只能等）。
template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

}  // namespace

int main() {
  using namespace dsh;

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/goal_round_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-goal-round";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    // Engine 自己不开端口（App 里由 Server 负责），所以凭据交换也走 HandleHttp。
    std::string resp;
    const Status st = engine.HandleHttp("GET", "/?token=probe-token-goal-round", "", "",
                                        &resp);
    (void)st;
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  // Engine 不监听端口（与 App 一致：Server 才监听），所以 RPC 直接走 HandleHttp。
  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie,
                                        Envelope(method, args), &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return Json();
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };

  auto create_session = [&]() -> std::string {
    const Json v = value_of(rpc("session/create", "{\"request\":{}}"));
    return v.get_string("sessionId");
  };
  auto create_goal = [&](const std::string& sid, const char* objective, int cap) -> bool {
    Json req(JsonObject{});
    req["sessionId"] = Json(sid);
    req["objective"] = Json(std::string(objective));
    req["maxGoalRounds"] = Json(static_cast<std::int64_t>(cap));
    Json args(JsonObject{});
    args["request"] = std::move(req);
    const Json resp = rpc("goals/create", args.dump());
    const Json v = value_of(resp);
    const Json* goal = v.find("goal");
    return goal != nullptr && goal->is_object();
  };
  auto goal_of = [&](const std::string& sid) -> Json {
    Json args(JsonObject{});
    args["sessionId"] = Json(sid);
    const Json v = value_of(rpc("goals/get", args.dump()));
    const Json* goal = v.find("goal");
    return (goal == nullptr) ? Json() : *goal;
  };
  /// 会话全部事件（形状同 tools/t82_retry_probe.cc 的 events_of）。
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
  /// 每轮 turn/end 的 reason.kind，按发生顺序。
  auto turn_end_kinds = [&](const std::string& sid) -> std::vector<std::string> {
    std::vector<std::string> kinds;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "turn/end") continue;
      const Json* data = ev.find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      kinds.push_back(reason == nullptr ? std::string() : reason->get_string("kind"));
    }
    return kinds;
  };
  /// 日志里的自动续跑轮次号（user/message.source.kind=="goal"）。
  /// user/message 的 data 根上就是消息本体（engine.cc 的注释：与原版
  /// UserMessage 事件同形），所以 source 在 data.source。
  auto goal_rounds_of = [&](const std::string& sid) -> std::vector<std::int64_t> {
    std::vector<std::int64_t> rounds;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "user/message") continue;
      const Json* data = ev.find("data");
      if (data == nullptr) continue;
      const Json* source = data->find("source");
      if (source == nullptr || source->get_string("kind") != "goal") continue;
      rounds.push_back(source->get_int64("round", 0));
    }
    return rounds;
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    Json content_block(JsonObject{});
    content_block["type"] = Json(std::string("text"));
    content_block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(content_block));
    Json req(JsonObject{});
    req["sessionId"] = Json(sid);
    req["content"] = Json(std::move(content));
    Json args(JsonObject{});
    args["request"] = std::move(req);
    rpc("session/prompt", args.dump());
  };
  auto set_auto_rounds = [&](int value) {
    Json patch(JsonObject{});
    patch["maxAutoRounds"] = Json(static_cast<std::int64_t>(value));
    Json args(JsonObject{});
    args["ns"] = Json(std::string("goal"));
    args["patch"] = std::move(patch);
    (void)rpc("settings/update", args.dump());
  };

  // ---------------------------------------------------------------- 场景 A
  std::printf("\n[A] maxGoalRounds=2，默认 maxAutoRounds=3\n");
  {
    gateway.Reset(FakeGateway::kModeOk);
    const std::string sid = create_session();
    Check(create_goal(sid, "probe goal A", 2), "goals/create A");
    Json before = goal_of(sid);
    Check(before.get_string("activation") == "armed", "新建目标 activation=armed");
    prompt(sid, "开始推进目标 A");
    WaitFor([&] { return gateway.requests() >= 3; }, 20000);
    // 最后一轮结束还要一点时间才会把 turn/end 落盘，等状态稳定。
    Json after;
    WaitFor(
        [&] {
          after = goal_of(sid);
          return after.get_int64("roundsStarted", 0) >= 2;
        },
        20000);
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    after = goal_of(sid);
    std::printf("    requests=%d roundsStarted=%lld phase=%s activation=%s\n",
                gateway.requests(),
                static_cast<long long>(after.get_int64("roundsStarted", 0)),
                after.get_string("phase").c_str(), after.get_string("activation").c_str());
    Check(gateway.requests() == 3, "恰好跑 3 轮（1 用户 + 2 自动）");
    Check(after.get_int64("roundsStarted", 0) == 2, "roundsStarted 递增到 2");
    Check(after.get_string("activation") == "disarmed", "达到轮次上限后 activation=disarmed");
  }

  // ---------------------------------------------------------------- 场景 B
  std::printf("\n[B] 安全阀 goal.maxAutoRounds=1\n");
  {
    set_auto_rounds(1);
    gateway.Reset(FakeGateway::kModeOk);
    const std::string sid = create_session();
    Check(create_goal(sid, "probe goal B", 10), "goals/create B");
    prompt(sid, "开始推进目标 B");
    WaitFor([&] { return gateway.requests() >= 2; }, 20000);
    std::this_thread::sleep_for(std::chrono::milliseconds(800));
    const Json after = goal_of(sid);
    std::printf("    requests=%d roundsStarted=%lld activation=%s\n",
                gateway.requests(),
                static_cast<long long>(after.get_int64("roundsStarted", 0)),
                after.get_string("activation").c_str());
    Check(gateway.requests() == 2, "单条消息最多自动续跑 1 轮");
    Check(after.get_int64("roundsStarted", 0) == 1, "roundsStarted==1");
    Check(after.get_string("activation") == "armed", "轮次没用完，activation 仍 armed");
    set_auto_rounds(3);
  }

  // ---------------------------------------------------------------- 场景 C
  std::printf("\n[C] 先 pause 再 prompt\n");
  {
    gateway.Reset(FakeGateway::kModeOk);
    const std::string sid = create_session();
    Check(create_goal(sid, "probe goal C", 5), "goals/create C");
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}});
    const Json paused = value_of(rpc("goals/pause", args.dump()));
    const Json* goal = paused.find("goal");
    Check(goal != nullptr && goal->get_string("phase") == "paused", "goals/pause 生效");
    Check(goal != nullptr && goal->get_string("activation") == "disarmed",
          "暂停后 activation=disarmed");
    prompt(sid, "暂停后的消息不应该触发续跑");
    std::this_thread::sleep_for(std::chrono::milliseconds(1500));
    const Json after = goal_of(sid);
    std::printf("    requests=%d roundsStarted=%lld phase=%s activation=%s\n",
                gateway.requests(),
                static_cast<long long>(after.get_int64("roundsStarted", 0)),
                after.get_string("phase").c_str(), after.get_string("activation").c_str());
    Check(gateway.requests() == 1, "暂停后只有用户那一轮，没有续跑");
    Check(after.get_int64("roundsStarted", 0) == 0, "roundsStarted 保持 0");
  }

  // ---------------------------------------------------------------- 场景 D1
  //
  // 语义（2026-12-04 修正，原 D 的期望是 task-82 之前的）：
  //   HTTP 500 分类为 SERVER（openai.cc:815-819），属原版默认可重试码
  //   （dsh-llm/src/retry-policy.ts:19-25 的 DEFAULT_RETRYABLE_CODES）。
  //   一次可重试失败**不等于本轮失败**：原版 step() 的 attempt 循环在
  //   agent/request-error 返回 {kind:'retry'} 后 continue 重跑同一 step
  //   （dsh-agent-loop/src/agent.ts:566-569），step 成功才继续往下走。
  //   所以 goal 驱动看到的必须是「成功的一轮」，照常续跑；而「重试」这个
  //   过程本身不能被记账成额外轮次。
  //
  //   这正是「重试 × goal 续跑」的交互风险点：重试接错层（例如在 turn 边界
  //   之外重发整轮）会让 roundsStarted 多记账、goal 提前耗尽，或让 UI 看到
  //   一次假失败。断言必须双向覆盖「续跑正常推进」与「不重复记账」。
  std::printf("\n[D1] 网关第一次 500（可重试），之后正常\n");
  {
    gateway.Reset(FakeGateway::kModeError);
    const std::string sid = create_session();
    Check(create_goal(sid, "probe goal D1", 9), "goals/create D1");
    const std::int64_t t0 = NowMsLocal();
    prompt(sid, "第一发 500，重试后应成功并正常续跑");
    // 1 用户轮 + 3 自动轮（默认 maxAutoRounds=3）各自一条 turn/end。
    const bool ended = WaitFor([&] { return count_type(sid, "turn/end") >= 4; }, 40000);
    const std::int64_t elapsed = NowMsLocal() - t0;
    Check(ended, "四轮全部收尾（1 用户 + 3 自动）");
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    const Json after = goal_of(sid);
    const int retry_events = count_type(sid, "llm/retry");
    const int started_events = count_type(sid, "llm/retry-started");
    const std::vector<std::string> kinds = turn_end_kinds(sid);
    const std::vector<std::int64_t> rounds = goal_rounds_of(sid);
    std::printf("    requests=%d roundsStarted=%lld phase=%s activation=%s\n",
                gateway.requests(),
                static_cast<long long>(after.get_int64("roundsStarted", 0)),
                after.get_string("phase").c_str(), after.get_string("activation").c_str());
    std::printf("    llm/retry=%d llm/retry-started=%d turn/end=%zu 耗时=%lldms\n",
                retry_events, started_events, kinds.size(),
                static_cast<long long>(elapsed));
    std::printf("    goal 轮次日志:");
    for (std::int64_t r : rounds) std::printf(" %lld", static_cast<long long>(r));
    std::printf("\n");

    // ---- 重试真的发生了（否则下面的「续跑正常」只是在测旧语义就通过的路径）----
    Check(retry_events == 1, "500 触发一次重试（llm/retry 恰 1 条）");
    Check(started_events == 1, "退避后重试真的开始了（llm/retry-started 恰 1 条）");
    Check(gateway.requests() == 5, "网关共 5 个请求（首轮 2 + 自动续跑 3）");
    // 500 的失败码：分类必须是 SERVER，重试才成立。
    std::string retry_code;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "llm/retry") continue;
      const Json* data = ev.find("data");
      const Json* failure = data == nullptr ? nullptr : data->find("failure");
      if (failure != nullptr) retry_code = failure->get_string("code");
    }
    std::printf("    llm/retry.failure.code = %s\n", retry_code.c_str());
    Check(retry_code == "SERVER", "500 分类为 SERVER（可重试码）");

    // ---- 关键：重试成功不能被当成失败（双向断言：不能有 error/cancelled）----
    bool any_failure = false;
    for (const std::string& kind : kinds) {
      if (kind != "completed") any_failure = true;
    }
    Check(!any_failure, "每轮都以 completed 收尾（重试成功不算失败）");
    Check(kinds.size() == 4, "turn/end 恰 4 条（重试不额外产生一轮）");
    // ---- 关键：续跑照常推进，且不重复记账 ----
    Check(rounds.size() == 3, "日志里恰 3 条 goal 续跑消息（默认 maxAutoRounds=3）");
    Check(rounds.size() == 3 && rounds[0] == 1 && rounds[1] == 2 && rounds[2] == 3,
          "续跑轮次号严格 1,2,3（跳号/重号都不允许）");
    Check(after.get_int64("roundsStarted", 0) == 3,
          "roundsStarted==3（重试不重复记账）");
    Check(after.get_int64("roundsStarted", 0) == static_cast<std::int64_t>(rounds.size()),
          "roundsStarted 与日志里的 goal 轮次条数一致（账实相符）");
    Check(after.get_string("activation") == "armed", "cap=9 未耗尽，activation 仍 armed");
    // 重试重跑同一个 step（原版 agent.ts:469 的 firstAttempt），不应重复提交用户消息。
    int human_user_messages = 0;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "user/message") continue;
      const Json* data = ev.find("data");
      const Json* source = data == nullptr ? nullptr : data->find("source");
      const std::string kind = source == nullptr ? std::string() : source->get_string("kind");
      if (kind != "goal" && kind != "runtime-context") ++human_user_messages;
    }
    Check(human_user_messages == 1, "用户消息只提交 1 条（重试不重复提交 user/message）");
  }

  // ---------------------------------------------------------------- 场景 D2
  //
  // 原 [D] 想验证的「出错不重试、不续跑」意图**保留**，但要用「重试预算真的耗尽」
  // 来构造，而不是把 500 换成不可重试码绕开这一步：
  //   * 不可重试码（400）由 t82_retry_probe [2] 覆盖，改到这里只是重复；
  //   * 真正会出问题的是「重试 5 次全失败」这条边界 —— 预算耗尽必须交回 loop
  //     按失败收尾（原版 index.ts:220 previousRetry >= maxRetries -> next()），
  //     且 goal 驱动绝不能把它当成功去续跑。
  std::printf("\n[D2] 网关连续 500（重试预算耗尽）\n");
  {
    gateway.Reset(FakeGateway::kModeErrorAll);
    const std::string sid = create_session();
    Check(create_goal(sid, "probe goal D2", 9), "goals/create D2");
    const std::int64_t t0 = NowMsLocal();
    prompt(sid, "一直 500，重试预算会耗尽");
    const bool ended = WaitFor([&] { return count_type(sid, "turn/end") >= 1; }, 120000);
    const std::int64_t elapsed = NowMsLocal() - t0;
    Check(ended, "本轮以 turn/end 收尾");
    // 失败收尾后给续跑判定留出窗口：如果它错误地续跑，requests 会继续增长。
    std::this_thread::sleep_for(std::chrono::milliseconds(1500));
    const Json after = goal_of(sid);
    const int retry_events = count_type(sid, "llm/retry");
    const int started_events = count_type(sid, "llm/retry-started");
    const std::vector<std::string> kinds = turn_end_kinds(sid);
    const std::vector<std::int64_t> rounds = goal_rounds_of(sid);
    std::printf("    requests=%d roundsStarted=%lld phase=%s activation=%s\n",
                gateway.requests(),
                static_cast<long long>(after.get_int64("roundsStarted", 0)),
                after.get_string("phase").c_str(), after.get_string("activation").c_str());
    std::printf("    llm/retry=%d llm/retry-started=%d turn/end=%zu 耗时=%lldms\n",
                retry_events, started_events, kinds.size(),
                static_cast<long long>(elapsed));
    // ---- 重试预算真的耗尽了（否则「不续跑」可能只是因为压根没进入这条路径）----
    Check(gateway.requests() == 6, "网关共 6 个请求（首次 + maxRetries=5 次重试）");
    Check(retry_events == 5, "llm/retry 恰 5 条（预算上限生效）");
    Check(started_events == 5, "llm/retry-started 恰 5 条");
    // 5 次退避的理论下限 450+900+1800+3600+7200=13950ms；用实测耗时证明退避真跑了，
    // 避免「一次都没重试」也满足上面的计数断言（那种情况下耗时只有几百毫秒）。
    std::printf("    耗时 = %lld ms（5 次退避理论下限 13950ms）\n",
                static_cast<long long>(elapsed));
    Check(elapsed >= 13000, "耗时 >= 5 次退避理论下限（重试与退避真的发生了）");
    // ---- 原 [D] 的意图：真失败 -> 不续跑、不记账 ----
    Check(kinds.size() == 1 && !kinds.empty() && kinds[0] == "error",
          "本轮以 error 收尾（重试耗尽不是成功）");
    // 与上面那条 requests==6 不同：这条看的是**轮次数**，续跑会再起 turn/start。
    Check(count_type(sid, "turn/start") == 1, "失败后没有开始第二轮（续跑会多一条 turn/start）");
    Check(rounds.empty(), "日志里没有 goal 续跑消息（出错不续跑）");
    Check(after.get_int64("roundsStarted", 0) == 0, "出错轮次不记账（roundsStarted==0）");
    Check(after.get_string("phase") == "active", "目标仍是 active（失败不自动 block/pause）");
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
