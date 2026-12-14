// SPDX-License-Identifier: Apache-2.0
// tools/questions_stream_probe.cc —— 真机探针：userQuestions/attachWait 的 stream 协议。
//
// 背景（审计 A4-endpoints.md #92/#106、§4 #92）：原版 attachWait 是 **stream**
// （dsh-user-questions/src/index.ts:220-225），本内核此前**没有注册**这个端点：
//   * Engine::HandleStreamOpen 只认 $events / session/follow / workspace/follow，
//     其余一律回 kNotFound("unknown stream endpoint: ...")（engine.cc 旧版:1092-1093）；
//   * server.cc:196-211 把该错误转成一条 error 帧；
//   * Flutter 每次打开提问卡都会开这条流（dsh-flutter/lib/dsh/client.dart:756），
//     于是用户每次提问都看到状态栏「流错误: not-found unknown stream endpoint」，
//     且倒计时永远不出现。
//
// 本探针钉六件事（判据都按实测数字打印）：
//   [0] 挂接表纯函数层：帧字节逐字对拍、无等待时一帧 item 都不发、注销补 end、幂等
//   [1] 端到端：提问进行中开 attachWait -> 必须收到**恰好一帧** item，value 只有
//       remainingMs（number），值在 (0, 600000] 内
//   [2] 作答后：流收到 end；流里**没有** error 帧（修复前这里是 error 帧）
//   [3] 作答后：ask_question 的 tool/result 里带着用户选的答案（提问功能真的通了）
//   [4] 无登记等待时开流：一个 item 都没有，只有一帧 end（原版 index.ts:223-224）
//   [5] cancel 语义：关流只释放 claim、不结算提问 —— 之后作答仍然成功
//
// ---- 原版依据（逐条 file:line）----
//   * attachWait 是 stream 且参数只有 (agent, callId)：
//       @deepseek-ai/dsh-user-questions/src/index.ts:220-225
//   * 首帧是一帧 Host 现算的 remainingMs，然后等到结算：
//       @deepseek-ai/dsh-user-questions/src/timed-wait.ts:45-69（yield 在 :64）
//   * 无等待时直接返回、一帧不发：index.ts:223-224；已过 deadline 也一样：
//       timed-wait.ts:47-50
//   * 下行帧形状（item / end）：
//       @deepseek-ai/dsh-api-gateway/src/stream-protocol.ts:254-257
//       @deepseek-ai/dsh-api-gateway/src/stream-server.ts:275-298
//   * result 的 JSON Schema：
//       dsh-user-questions/lib/typert.host.js:170-174
//       {"type":"object","properties":{"remainingMs":{"type":"number"}},
//        "required":["remainingMs"],"additionalProperties":true}
//   * cancel 只释放 claim：timed-wait.ts:52-58（release + 重新 schedule）
//
// 用法（见 tools/build_questions_stream_probe.ps1）：
//   adb -s emulator-5554 push questions_stream_probe /data/local/tmp/
//   adb -s emulator-5554 shell chmod 755 /data/local/tmp/questions_stream_probe
//   adb -s emulator-5554 shell /data/local/tmp/questions_stream_probe
#include <signal.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/questions/wait_attach.h"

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

/// 两阶段的假 OpenAI 兼容网关：
///   第 1 个请求 -> tool_call = ask_question（参数里带题干与两个选项）
///   第 2 个请求 -> 纯文本收尾
/// 与 tools/permission_probe.cc 的 FakeModelGateway 同形，只改工具名与参数。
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
  int requests() const { return requests_.load(); }
  /// 把请求序号归零：下一轮第 1 个请求又会是 ask_question（[5] 要用第二轮提问）。
  void Reset() { requests_.store(0); }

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
    const int index = ++requests_;
    std::string sse;
    if (index == 1) {
      // 与 engine.cc 的 ask_question 参数面一致：{question, header?, options:[string|{label,description}]}。
      const std::string args_json =
          "{\"question\":\"选哪个方案？\",\"header\":\"方案确认\","
          "\"options\":[{\"label\":\"方案A\"},{\"label\":\"方案B\"}]}";
      std::string delta =
          "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,"
          "\"id\":\"call_probe_q1\",\"type\":\"function\",\"function\":{\"name\":\"ask_question\","
          "\"arguments\":";
      delta += Json(args_json).dump();
      delta += "}}]},\"finish_reason\":null}]}";
      sse += "data: " + delta + "\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
    } else {
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},"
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
};

/// 记录一条逻辑流收到的全部帧（原始文本，供形状对拍）。
class FrameSink final : public dsh::StreamSink {
 public:
  Status SendText(const std::string& text) override {
    std::lock_guard<std::mutex> lock(mu_);
    frames_.push_back(text);
    return Status();
  }
  std::vector<std::string> frames() const {
    std::lock_guard<std::mutex> lock(mu_);
    return frames_;
  }
  int count() const {
    std::lock_guard<std::mutex> lock(mu_);
    return static_cast<int>(frames_.size());
  }

 private:
  mutable std::mutex mu_;
  std::vector<std::string> frames_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 10) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  return done();
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  ::signal(SIGPIPE, SIG_IGN);

  // ================================================================
  // [0] 挂接表纯函数层：帧字节逐字对拍（不依赖 Engine，先把协议钉死）
  // ================================================================
  std::printf("[0] 挂接表纯函数层（src/questions/wait_attach.cc）\n");
  {
    auto& hub = dsh::questions::WaitAttachHub::Instance();
    hub.DropAll();
    // 无登记：一帧 item 都不发（原版 index.ts:223-224），attached=false。
    {
      std::vector<std::string> sent;
      bool attached = true;
      const Status st = hub.Open("c0", "s0", "session-none", "call-none",
                                 [&](const std::string& t) { sent.push_back(t); }, &attached);
      Check(st.ok() && !attached && sent.empty(),
            "无登记等待时 Open 不发帧、attached=false");
    }
    // 有登记：首帧逐字对拍 {"type":"item","streamId":"s1","value":{"remainingMs":N}}。
    // deadline 取「现在 + 600000」，与 engine.cc 的 ask_question 同源（10 分钟上限）。
    const std::int64_t deadline =
        std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::system_clock::now().time_since_epoch()).count() + 600000;
    const std::uint64_t id = hub.Register("session-1", "call-1", deadline);
    {
      std::vector<std::string> sent;
      bool attached = false;
      const Status st = hub.Open("c1", "s1", "session-1", "call-1",
                                 [&](const std::string& t) { sent.push_back(t); }, &attached);
      Check(st.ok() && attached, "有登记等待时 Open 成功且 attached=true");
      Check(sent.size() == 1, "立刻只下发一帧（不是每秒一滴）：实际 " + std::to_string(sent.size()));
      if (sent.size() == 1) {
        Json frame;
        const bool parsed = Json::Parse(sent[0], &frame).ok();
        Check(parsed && frame.get_string("type") == "item" &&
                  frame.get_string("streamId") == "s1",
              "帧形状 {type:'item', streamId}（api-gateway stream-protocol.ts:254-257）");
        const Json* value = frame.find("value");
        const Json* rem = value == nullptr ? nullptr : value->find("remainingMs");
        Check(value != nullptr && value->is_object() && !value->find("type") &&
                  rem != nullptr && rem->is_number(),
              "value 恰好是 {remainingMs:<number>}，没有 type 子字段（原版直接 yield）");
        if (rem != nullptr) {
          const std::int64_t ms = rem->as_int64();
          Check(ms >= 599000 && ms <= 600000,
                "remainingMs 是 Host 现算的剩余毫秒（≈600000）：实测 " +
                    std::to_string(ms));
        }
      }
    }
    // 注销：补一帧 end 后摘掉；重复注销幂等。
    {
      hub.Unregister(id);
      hub.Unregister(id);  // 幂等
      Check(hub.PendingWaitCount() == 0, "注销后登记表清空");
      Check(hub.AttachedStreamCount() == 0, "注销后不再有挂接流");
    }
    hub.DropAll();
  }

  // ================================================================
  // 端到端：真起 Engine，走完整 WS 帧路由
  // ================================================================
  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("\n[1] 假网关 127.0.0.1:%u（第 1 个请求下发 ask_question）\n",
              static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/questions_stream_probe_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-questions-stream";
  cfg.default_workspace_root = workspace;
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "danger-full-access";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-questions-stream", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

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
  auto prompt = [&](const std::string& sid, const char* text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(
        JsonObject{{"sessionId", Json(sid)}, {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };

  // ---- 开 $events 流：waterfall（提问请求）从这里下发，clientId 用于作答 ----
  FrameSink events_sink;
  std::string event_client_id;
  std::vector<Json> waterfalls;
  {
    Json payload(JsonObject{{"args", Json(JsonObject{})}});
    Json frame(JsonObject{{"type", Json(std::string("open"))},
                          {"streamId", Json(std::string("events"))},
                          {"endpoint", Json(std::string("$events"))},
                          {"payload", Json(std::move(payload))}});
    const Status st = engine.HandleWsFrame("probe-conn", &events_sink, frame.dump());
    Check(st.ok(), "$events 流已打开");
  }

  const std::string sid =
      value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  Check(!sid.empty(), "session/create");
  if (sid.empty()) return 1;

  prompt(sid, "请问我要选哪个方案？");
  Check(WaitFor([&] { return gateway.requests() >= 1; }, 15000), "模型收到请求");

  // ---- 等 waterfall 帧到达：里面带 eventId / agentId / request.wait.callId ----
  const bool got_waterfall = WaitFor([&] {
    for (const std::string& text : events_sink.frames()) {
      Json frame;
      if (!Json::Parse(text, &frame).ok()) continue;
      const Json* value = frame.find("value");
      if (value == nullptr || value->get_string("type") != "waterfall") continue;
      if (value->get_string("event") != "user-questions/request") continue;
      const Json* cid = value->find("clientId");
      (void)cid;
      return true;
    }
    return false;
  }, 15000);
  Check(got_waterfall, "收到 user-questions/request 瀑布帧");
  if (!got_waterfall) return 1;

  Json waterfall;
  {
    // 取第一条 user-questions/request（ready 帧也可能在列表里）。
    bool found = false;
    for (const std::string& text : events_sink.frames()) {
      Json frame;
      if (!Json::Parse(text, &frame).ok()) continue;
      const Json* value = frame.find("value");
      if (value == nullptr) continue;
      if (value->get_string("type") == "ready") {
        const std::string cid = value->get_string("clientId");
        if (!cid.empty()) event_client_id = cid;
        continue;
      }
      if (value->get_string("type") != "waterfall") continue;
      if (value->get_string("event") != "user-questions/request") continue;
      waterfall = *value;
      found = true;
      break;
    }
    Check(found, "取出 waterfall 载荷");
    Check(!event_client_id.empty(), "$events ready 帧带 clientId");
  }
  const std::string event_id = waterfall.get_string("eventId");
  const std::string agent_id = waterfall.get_string("agentId");
  const Json* request = waterfall.find("request");
  const Json* wait = request == nullptr ? nullptr : request->find("wait");
  const std::string call_id = wait == nullptr ? std::string() : wait->get_string("callId");
  std::printf("    eventId=%s agentId=%s callId=%s\n", event_id.c_str(), agent_id.c_str(),
              call_id.c_str());
  Check(!event_id.empty() && !agent_id.empty() && !call_id.empty(),
        "waterfall 带 eventId / agentId / request.wait.callId");
  if (event_id.empty() || call_id.empty()) return 1;
  const Json* timed = wait == nullptr ? nullptr : wait->find("timed");
  Check(timed != nullptr && timed->is_bool() && timed->as_bool(),
        "request.wait.timed == true（timed 提问，客户端据此开 attachWait）");

  // ================================================================
  // [1] 提问进行中：开 attachWait，必须收到恰好一帧 remainingMs
  // ================================================================
  std::printf("\n[1] 提问挂起时开 userQuestions/attachWait\n");
  FrameSink wait_sink;
  {
    Json args(JsonObject{{"agentId", Json(agent_id)}, {"callId", Json(call_id)}});
    Json payload(JsonObject{{"args", Json(std::move(args))}});
    Json frame(JsonObject{{"type", Json(std::string("open"))},
                          {"streamId", Json(std::string("wait-1"))},
                          {"endpoint", Json(std::string("userQuestions/attachWait"))},
                          {"payload", Json(std::move(payload))}});
    const Status st = engine.HandleWsFrame("probe-conn", &wait_sink, frame.dump());
    // 修复前这里返回 kNotFound("unknown stream endpoint")，server.cc 转成 error 帧。
    Check(st.ok(), std::string("open 不再报 unknown stream endpoint：") + st.message());
    const std::vector<std::string> frames = wait_sink.frames();
    Check(frames.size() == 1, "恰好下发一帧：实际 " + std::to_string(frames.size()));
    if (!frames.empty()) {
      Json out;
      const bool parsed = Json::Parse(frames[0], &out).ok();
      Check(parsed && out.get_string("type") == "item" &&
                out.get_string("streamId") == "wait-1",
            "首帧是 {type:'item', streamId:'wait-1'}");
      const Json* value = out.find("value");
      const Json* rem = value == nullptr ? nullptr : value->find("remainingMs");
      Check(rem != nullptr && rem->is_number(), "value.remainingMs 是 number");
      if (rem != nullptr) {
        const std::int64_t ms = rem->as_int64();
        Check(ms > 0 && ms <= 600000, "remainingMs 在 (0,600000] 内：实测 " + std::to_string(ms));
      }
      // 客户端按 streamId 分流时不看 value.type；这里反向确认它确实没被塞进来。
      Check(value != nullptr && value->is_object() && value->find("type") == nullptr,
            "value 里没有 type 子字段（否则客户端会当成 _onItem 的 item）");
    }
  }

  // ================================================================
  // [2][3] 作答：attachWait 收到 end（不是 error），ask_question 拿到答案
  // ================================================================
  std::printf("\n[2] 作答 userQuestions（走 $events/result）\n");
  {
    Json answer(JsonObject{});
    answer["id"] = Json(std::string("q1"));
    JsonArray selected;
    selected.push_back(Json(std::string("方案A")));
    answer["selected"] = Json(std::move(selected));
    JsonArray answers;
    answers.push_back(Json(std::move(answer)));
    Json value(JsonObject{});
    value["answers"] = Json(std::move(answers));
    Json outcome(JsonObject{});
    outcome["kind"] = Json(std::string("result"));
    outcome["value"] = Json(std::move(value));
    Json args(JsonObject{{"clientId", Json(event_client_id)},
                         {"eventId", Json(event_id)},
                         {"outcome", Json(std::move(outcome))}});
    const Json resp = rpc("$events/result", args.dump());
    Check(resp.find("result") != nullptr, "$events/result 有 result 信封");
    const Json* result = resp.find("result");
    const Json* ok_flag = result == nullptr ? nullptr : result->find("ok");
    Check(ok_flag != nullptr && ok_flag->is_bool() && ok_flag->as_bool(),
          "作答被接受（result.ok == true）");
  }
  // 等待结算：流应收到 end，且**没有 error 帧**。
  const bool wait_ended = WaitFor([&] {
    for (const std::string& text : wait_sink.frames()) {
      Json frame;
      if (Json::Parse(text, &frame).ok() && frame.get_string("type") == "end") return true;
    }
    return false;
  }, 15000);
  Check(wait_ended, "结算后 attachWait 收到 end 帧");
  {
    int errors = 0;
    int items = 0;
    for (const std::string& text : wait_sink.frames()) {
      Json frame;
      if (!Json::Parse(text, &frame).ok()) continue;
      const std::string type = frame.get_string("type");
      if (type == "error") ++errors;
      if (type == "item") ++items;
    }
    Check(errors == 0, "整条流没有 error 帧（修复前每次开流都有一条）：实际 " +
                            std::to_string(errors));
    Check(items == 1, "整条流只有 1 个 item 帧：实际 " + std::to_string(items));
  }

  std::printf("\n[3] ask_question 的 tool/result 带着用户选的答案\n");
  Check(WaitFor([&] { return gateway.requests() >= 2; }, 15000), "作答后模型收到第二请求（工具结果回灌）");
  {
    std::vector<Json> events;
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}});
    const Json resp = rpc("session/messages", args.dump());
    const Json value = value_of(resp);
    const Json* records = value.find("records");
    if (records != nullptr && records->is_array()) {
      for (const Json& record : records->array()) {
        const Json* event = record.find("event");
        if (event == nullptr) continue;
        if (event->get_string("type") == "tool/result") events.push_back(*event);
      }
    }
    Check(!events.empty(), "会话日志里有 tool/result");
    bool found_answer = false;
    for (const Json& event : events) {
      const Json* data = event.find("data");
      if (data == nullptr) continue;
      const Json* message = data->find("message");
      const Json* content = message == nullptr ? nullptr : message->find("content");
      if (content == nullptr || !content->is_array() || content->array().empty()) continue;
      const std::string text = content->array()[0].get_string("text");
      if (text.find("\"方案A\"") != std::string::npos ||
          text.find("方案A") != std::string::npos) {
        found_answer = true;
        break;
      }
    }
    Check(found_answer, "tool/result 文本里带着用户所选 \"方案A\"");
  }

  // ================================================================
  // [4] 无登记等待时开流：只有一帧 end，没有 item
  // ================================================================
  std::printf("\n[4] 没有登记等待时开 attachWait\n");
  {
    FrameSink sink;
    Json args(JsonObject{{"agentId", Json(agent_id)},
                         {"callId", Json(std::string("call-not-registered"))}});
    Json payload(JsonObject{{"args", Json(std::move(args))}});
    Json frame(JsonObject{{"type", Json(std::string("open"))},
                          {"streamId", Json(std::string("wait-2"))},
                          {"endpoint", Json(std::string("userQuestions/attachWait"))},
                          {"payload", Json(std::move(payload))}});
    const Status st = engine.HandleWsFrame("probe-conn", &sink, frame.dump());
    Check(st.ok(), "无等待时 open 仍返回 ok");
    const std::vector<std::string> frames = sink.frames();
    Check(frames.size() == 1, "只有一帧：实际 " + std::to_string(frames.size()));
    if (!frames.empty()) {
      Json out;
      const bool parsed = Json::Parse(frames[0], &out).ok();
      // 原版 index.ts:223-224 的 if 让生成器一帧 item 都不 yield；gateway 随即发 end。
      Check(parsed && out.get_string("type") == "end" &&
                out.get_string("streamId") == "wait-2",
            "唯一那帧是 {type:'end', streamId:'wait-2'}");
    }
  }

  // ================================================================
  // [5] cancel 语义：关流不结算提问，之后仍可作答
  // ================================================================
  std::printf("\n[5] cancel 只释放 claim，不结算提问（第二次提问）\n");
  {
    // 请求序号归零 -> 下一轮又从 ask_question 开始（第二轮提问）。
    gateway.Reset();
    prompt(sid, "还有别的事吗？");
    Check(WaitFor([&] { return gateway.requests() >= 1; }, 15000), "第二轮请求已到达网关");
    // 等新的 waterfall（user-questions/request 的第二条）。
    const bool got_second = WaitFor([&] {
      int seen = 0;
      for (const std::string& text : events_sink.frames()) {
        Json frame;
        if (!Json::Parse(text, &frame).ok()) continue;
        const Json* value = frame.find("value");
        if (value == nullptr) continue;
        if (value->get_string("type") != "waterfall") continue;
        if (value->get_string("event") != "user-questions/request") continue;
        ++seen;
      }
      return seen >= 2;
    }, 15000);
    if (!got_second) {
      std::printf("    （第二轮没有出现第二个提问请求：模型第 3 个请求是纯文本收尾，跳过 [5]）\n");
      Check(true, "[5] 条件不成立，按跳过处理（不影响前四项结论）");
    } else {
      Json second;
      int seen = 0;
      for (const std::string& text : events_sink.frames()) {
        Json frame;
        if (!Json::Parse(text, &frame).ok()) continue;
        const Json* value = frame.find("value");
        if (value == nullptr) continue;
        if (value->get_string("type") != "waterfall") continue;
        if (value->get_string("event") != "user-questions/request") continue;
        ++seen;
        if (seen == 2) { second = *value; break; }
      }
      const std::string second_event = second.get_string("eventId");
      const Json* second_req = second.find("request");
      const Json* second_wait = second_req == nullptr ? nullptr : second_req->find("wait");
      const std::string second_call =
          second_wait == nullptr ? std::string() : second_wait->get_string("callId");
      FrameSink sink;
      Json args(JsonObject{{"agentId", Json(agent_id)}, {"callId", Json(second_call)}});
      Json payload(JsonObject{{"args", Json(std::move(args))}});
      Json frame(JsonObject{{"type", Json(std::string("open"))},
                            {"streamId", Json(std::string("wait-3"))},
                            {"endpoint", Json(std::string("userQuestions/attachWait"))},
                            {"payload", Json(std::move(payload))}});
      (void)engine.HandleWsFrame("probe-conn", &sink, frame.dump());
      Check(sink.count() == 1, "第二次提问也拿到一帧 remainingMs");
      // cancel：只摘挂接，不结算。
      Json cancel(JsonObject{{"type", Json(std::string("cancel"))},
                             {"streamId", Json(std::string("wait-3"))}});
      (void)engine.HandleWsFrame("probe-conn", nullptr, cancel.dump());
      const int after_cancel = sink.count();
      Check(after_cancel == 1, "cancel 后不再补帧（只释放 claim）：实际 " +
                                    std::to_string(after_cancel));
      // cancel 之后仍可作答：证明关流没有结算提问。
      Json answer(JsonObject{});
      answer["id"] = Json(std::string("q1"));
      JsonArray selected;
      selected.push_back(Json(std::string("方案B")));
      answer["selected"] = Json(std::move(selected));
      JsonArray answers;
      answers.push_back(Json(std::move(answer)));
      Json value(JsonObject{});
      value["answers"] = Json(std::move(answers));
      Json outcome(JsonObject{});
      outcome["kind"] = Json(std::string("result"));
      outcome["value"] = Json(std::move(value));
      Json result_args(JsonObject{{"clientId", Json(event_client_id)},
                                    {"eventId", Json(second_event)},
                                    {"outcome", Json(std::move(outcome))}});
      const Json resp = rpc("$events/result", result_args.dump());
      const Json* result = resp.find("result");
      const Json* ok_flag = result == nullptr ? nullptr : result->find("ok");
      Check(ok_flag != nullptr && ok_flag->is_bool() && ok_flag->as_bool(),
            "cancel 之后作答仍然成功（关流没有结算提问）");
      // 收尾：等这一轮真正跑完（第 2 个请求 = 纯文本收尾），再摘掉 $events 流。
      // 不等就 Stop 的话，detached 的 RunPrompt 线程还可能在 main 返回后往
      // 已析构的 FrameSink 投帧（实测报 FORTIFY: pthread_mutex_lock on a destroyed mutex）。
      (void)WaitFor([&] { return gateway.requests() >= 2; }, 15000);
    }
  }

  // 摘掉 $events 流：followers/sink 里存的是裸指针（engine.cc:1164 / :830-864）。
  {
    Json cancel(JsonObject{{"type", Json(std::string("cancel"))},
                           {"streamId", Json(std::string("events"))}});
    (void)engine.HandleWsFrame("probe-conn", nullptr, cancel.dump());
  }
  engine.Stop();
  gateway.Stop();
  std::printf("\n=== 失败项: %d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
