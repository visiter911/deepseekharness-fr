// SPDX-License-Identifier: Apache-2.0
// tools/cancel_stream_probe.cc —— 真机探针：按「停止」是否真的中止 LLM 流。
//
// 与 tools/cancel_thinking_probe.cc 的 [c] 段同源，但这一支只钉一件事，并把
// 三个方向都量出来（读侧、写侧、事件侧）：
//   [1] 取消后本轮必须**在很短时间内**以 turn/end{kind:"cancelled"} 收尾，
//       而不是把 30 块慢流读完（30 x 200ms = 6s）。
//   [2] 内核**读**侧的块数（session/follow 上的 text-delta 帧数）必须停在取消点附近，
//       且取消之后再等一会儿不再增长 —— 证明读循环真的退出了。
//   [3] 网关**写**侧：写成功的帧数远小于总帧数、没有写出 [DONE] 收尾，
//       并且至少有一次 WriteAll 失败（对端把连接关了）。
//   [4] 事件侧：没有 error 事件被写入（取消不是故障）。
//   [5] 取消位在下一轮开跑时被清掉（同一会话还能继续用）。
//   [6] 对照组：同样的慢流不取消时必须正常跑完（否则 [1][2] 证明不了任何事）。
//
// ---- 原版依据（一切机制必须能从原版找到出处）----
//   * 取消的逐块判定点/中断语义：
//     @earendil-works/pi-ai/dist/api/openai-completions.js:479-483
//       if (options?.signal?.aborted) throw new Error("Request was aborted");
//       if (output.stopReason === "aborted") throw new Error("Request was aborted");
//     —— 原版在流循环里逐块看 abort，不是等整段读完再判。
//   * 取消不是 error：同一个文件 :508
//       output.stopReason = options?.signal?.aborted ? "aborted" : "error";
//     以及 dsh-agent-loop/src/agent.ts:505-525（signal.aborted 时把已交付的
//     正文前缀以 assistant/message 落盘，而不是报错）。
//   * 回合收尾原因：notes/DSH-B.md:72「取消 -> turnEnds={kind:'aborted', reason: cause}」；
//     原版枚举在 dsh-session/src/types.ts:209（aborted: { kind: 'aborted'; reason }）。
//   * 本内核的对应实现（本轮不改 src，仅注释引用；行号按 task-27 重构后的 src 复核）：
//       src/core/endpoints.cc:487-493    session/cancel 置 cancel_requested
//       src/core/engine.cc:5218-5220     cb.is_cancelled -> 原子读
//       src/loop/agent_loop.cc:595-604   on_chunk 里判取消（唯一能中途打断同步读的位置）
//       src/loop/agent_loop.cc:605-624   取消导致的读失败：先发 assistant/message{interrupted:true}
//                                        再按 cancelled 收尾，不记 error
//       src/loop/agent_loop.cc:264-274   EndTurnCancelled 发 turn/end{kind:"cancelled"}
//       src/core/engine.cc:3885-3887     RunPrompt 开跑清零取消位
//
// ---- task-27 之后的事件形状（本轮断言必须按这个来）----
//   * 每个 step 一条 assistant/message（agent_loop.cc:485-525、:649），不再是整轮一条；
//     空 content 不发（content_of 为空就 return false，agent_loop.cc:497-498）。
//   * 取消中断的那条带 data.interrupted=true（agent_loop.cc:514），content 只保留
//     非全空白的 text/reasoning、**丢掉全部 tool-call**（content_of 的 interrupted 分支，
//     agent_loop.cc:461-483）—— 对应原版 agent.ts:899-918 的 interruptedBlocks()。
//   * 因此本探针 [1] 段额外断言：取消那一轮若已交付过正文，日志里必须有且仅有一条
//     interrupted:true 的 assistant/message，且它的 content 只含 text、不含 tool-call。
//   * 注：本内核把原版的 turnEnd reason kind:"aborted"（dsh-session/src/types.ts:209）
//     记成 "cancelled"（既有实现，本轮不改 src）；探针按本内核口径断言 "cancelled"，
//     差异在报告里单列。
//
// 用法（见 tools/build_cancel_stream_probe.ps1）：
//   adb -s emulator-5554 push cancel_stream_probe /data/local/tmp/
//   adb -s emulator-5554 shell chmod 755 /data/local/tmp/cancel_stream_probe
//   adb -s emulator-5554 shell /data/local/tmp/cancel_stream_probe
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>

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

/// 读一次完整 HTTP 请求（头 + Content-Length 指定的正文）。与 image_plugin_probe 同款。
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
/// 假的 OpenAI 兼容网关：只做「慢速 SSE」一种形状。
///
/// 形状与 tools/cancel_thinking_probe.cc 的 kSlow 分支一致：先回 200 头（不带
/// Content-Length / chunked，客户端按 EOF 消费），再每 interval_ms 吐一帧 delta。
/// 三个计数器是本探针的观测面：
///   frames_written()  写成功的 delta 帧数（网关写侧）
///   write_failures()  写失败的次数（对端关连接 -> 取消真打断了连接）
///   completed()       是否写到了收尾（[DONE]）；取消生效时必须是 false
class SlowGateway final {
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

  /// 每个场景开跑前调一次：设定本次慢流的帧数与间隔。
  void Reset(int frames, int interval_ms) {
    std::lock_guard<std::mutex> lock(mu_);
    frames_total_ = frames > 0 ? frames : 1;
    interval_ms_ = interval_ms > 0 ? interval_ms : 100;
    frames_written_ = 0;
    write_failures_ = 0;
    completed_ = false;
    requests_ = 0;
    bodies_.clear();
  }

  int requests() const { return requests_.load(); }
  int frames_written() const { return frames_written_.load(); }
  int frames_total() {
    std::lock_guard<std::mutex> lock(mu_);
    return frames_total_;
  }
  int write_failures() const { return write_failures_.load(); }
  bool completed() {
    std::lock_guard<std::mutex> lock(mu_);
    return completed_;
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
      // 一条连接一个线程：慢流会占住 handler 几秒，不能挡住下一轮请求。
      std::thread([this, c = std::move(conn)]() mutable { Handle(std::move(c)); }).detach();
    }
  }

  void Handle(std::unique_ptr<Connection> conn) {
    const std::string request = ReadHttpRequest(conn.get());
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      std::string resp("HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
      (void)conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    int frames = 1;
    int interval_ms = 100;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
      frames = frames_total_;
      interval_ms = interval_ms_;
    }
    HandleSlow(conn.get(), frames, interval_ms);
    conn->Close();
  }

  /// 先发头，再逐帧吐 delta。客户端真取消时会关连接 -> 下一次 WriteAll 失败，
  /// 立刻退出循环 —— 这条分支本身就是「取消真打断了流」的证据。
  void HandleSlow(Connection* conn, int frames, int interval_ms) {
    std::string head("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                     "Connection: close\r\n\r\n");
    if (!conn->WriteAll(head.data(), head.size()).ok()) {
      ++write_failures_;
      return;
    }
    for (int i = 0; i < frames; ++i) {
      if (stopping_.load()) return;
      std::string frame =
          "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\".\"},"
          "\"finish_reason\":null}]}\n\n";
      if (!conn->WriteAll(frame.data(), frame.size()).ok()) {
        ++write_failures_;
        return;
      }
      ++frames_written_;
      std::this_thread::sleep_for(std::chrono::milliseconds(interval_ms));
    }
    if (stopping_.load()) return;
    std::string tail =
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
        "data: [DONE]\n\n";
    if (!conn->WriteAll(tail.data(), tail.size()).ok()) {
      ++write_failures_;
      return;
    }
    std::lock_guard<std::mutex> lock(mu_);
    completed_ = true;
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::atomic<int> frames_written_{0};
  std::atomic<int> write_failures_{0};
  std::mutex mu_;
  int frames_total_ = 1;
  int interval_ms_ = 100;
  bool completed_ = false;
  std::vector<std::string> bodies_;
};
/// 读内核推给 session/follow 的每一帧：这是「内核读到了几个块」的直接观测面。
///
/// 帧形状（src/core/engine.cc:900-913）：
///   {type:"item", streamId, value:{type:"assistant-stream", frame:{type:"text-delta",...}}}
/// 事件形状（src/core/engine.cc:740-747）：
///   {type:"item", streamId, value:{type:"event", event:{type:"turn/end", data:{reason:{kind}}}}}
class CountingSink final : public dsh::StreamSink {
 public:
  Status SendText(const std::string& text) override {
    Json root;
    if (!Json::Parse(text, &root).ok()) {
      std::lock_guard<std::mutex> lock(mu_);
      ++bad_frames_;
      if (first_raw_.size() < 3) first_raw_.push_back(text);
      return Status();
    }
    std::lock_guard<std::mutex> lock(mu_);
    ++frames_;
    if (first_raw_.size() < 3) first_raw_.push_back(text);
    if (root.get_string("type") != "item") return Status();
    const Json* value = root.find("value");
    if (value == nullptr) return Status();
    const std::string vt = value->get_string("type");
    if (vt == "assistant-stream") {
      // 帧的实际形状（src/core/engine.cc:4133-4148 + :900-913）：
      //   {type:"item", value:{type:"assistant-stream",
      //                        frame:{type:"chunk", revision, index, chunk:{type:"text-delta",...}}}}
      // 也就是说 assistant-stream 的 frame 是**已封装的 chunk 帧**，真正的
      // 增量类型在它的 chunk 子对象里。两种形状都认，避免口径写死。
      const Json* frame = value->find("frame");
      if (frame == nullptr) return Status();
      const Json* inner = frame->find("chunk");
      const Json* body = (inner != nullptr && inner->is_object()) ? inner : frame;
      const std::string t = body->get_string("type");
      ++chunk_types_[t];
      if (t == "text-delta") ++text_deltas_;
      return Status();
    }
    if (vt == "event") {
      const Json* ev = value->find("event");
      if (ev == nullptr) return Status();
      const std::string t = ev->get_string("type");
      ++event_types_[t];
      if (t == "turn/end") {
        const Json* data = ev->find("data");
        const Json* reason = (data != nullptr) ? data->find("reason") : nullptr;
        end_kinds_.push_back(reason == nullptr ? std::string() : reason->get_string("kind"));
        ++end_count_;
      }
    }
    return Status();
  }

  int text_deltas() const {
    std::lock_guard<std::mutex> lock(mu_);
    return text_deltas_;
  }
  int end_count() const {
    std::lock_guard<std::mutex> lock(mu_);
    return end_count_;
  }
  std::vector<std::string> end_kinds() const {
    std::lock_guard<std::mutex> lock(mu_);
    return end_kinds_;
  }
  int event_count(const std::string& type) const {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = event_types_.find(type);
    return it == event_types_.end() ? 0 : it->second;
  }
  int chunk_type_count(const std::string& type) const {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = chunk_types_.find(type);
    return it == chunk_types_.end() ? 0 : it->second;
  }
  int bad_frames() const {
    std::lock_guard<std::mutex> lock(mu_);
    return bad_frames_;
  }
  /// 头几帧的原始文本（形状对不上时用来定位，正常时不打印）。
  std::vector<std::string> first_raw() const {
    std::lock_guard<std::mutex> lock(mu_);
    return first_raw_;
  }
  int frame_count() const {
    std::lock_guard<std::mutex> lock(mu_);
    return frames_;
  }
  /// 有没有任何事件类型名里带 "error"（[4] 的粗筛；细筛看 turn/end 的 reason）。
  int errorish_events() const {
    std::lock_guard<std::mutex> lock(mu_);
    int n = 0;
    for (const auto& kv : event_types_) {
      if (kv.first.find("error") != std::string::npos) n += kv.second;
    }
    return n;
  }

 private:
  mutable std::mutex mu_;
  int frames_ = 0;
  int bad_frames_ = 0;
  std::vector<std::string> first_raw_;
  int text_deltas_ = 0;
  int end_count_ = 0;
  std::map<std::string, int> chunk_types_;
  std::map<std::string, int> event_types_;
  std::vector<std::string> end_kinds_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 10) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  return done();
}

std::int64_t ElapsedMs(std::chrono::steady_clock::time_point from) {
  return static_cast<std::int64_t>(
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now() - from).count());
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  // 慢流被打断时网关仍可能往已关闭的连接写：不忽略 SIGPIPE 会直接杀掉探针进程。
  // 内核自己也是这么做的（src/foundation/net_posix.cc 的 IgnoreSigPipeOnce）。
  ::signal(SIGPIPE, SIG_IGN);

  SlowGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 慢速假网关 127.0.0.1:%u（/v1/chat/completions）\n",
              static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/cancel_stream_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-cancel-stream";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-cancel-stream", "", "", &resp);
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
  auto create_session = [&]() -> std::string {
    return value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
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
  auto messages = [&](const std::string& sid) -> JsonArray {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"maxMessages", Json(static_cast<std::int64_t>(400))}});
    const Json v = value_of(rpc("session/messages", args.dump()));
    const Json* records = v.find("records");
    return (records == nullptr || !records->is_array()) ? JsonArray() : records->array();
  };
  /// 落盘事件里某类型的条数。
  auto event_count = [&](const std::string& sid, const std::string& type) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event != nullptr && event->get_string("type") == type) ++count;
    }
    return count;
  };
  /// 该会话里所有 turn/end 的 reason.kind（按落盘顺序）。
  auto turn_end_kinds = [&](const std::string& sid) -> std::vector<std::string> {
    std::vector<std::string> kinds;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "turn/end") continue;
      const Json* data = event->find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      kinds.push_back(reason == nullptr ? std::string() : reason->get_string("kind"));
    }
    return kinds;
  };
  auto turn_end_reason_message = [&](const std::string& sid) -> std::string {
    std::string text;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "turn/end") continue;
      const Json* data = event->find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      if (reason == nullptr) continue;
      if (reason->get_string("kind") != "error") continue;
      text = reason->get_string("message");
    }
    return text;
  };
  /// 落盘事件里类型名带 "error" 的条数（[4] 的直接口径）。
  auto errorish_events = [&](const std::string& sid) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr) continue;
      if (event->get_string("type").find("error") != std::string::npos) ++count;
    }
    return count;
  };
  /// 取消中断锚点：日志里带 interrupted:true 的 assistant/message 条数。
  ///
  /// 形状（task-27 之后）：agent_loop.cc:514 在 data 上写 interrupted:true；
  /// 原版对照 dsh-session/src/types.ts:349-357 的 assistant/message{interrupted?:true}
  /// 与 agent.ts:899-918（signal.aborted 时把已交付前缀以 interrupted:true 落盘）。
  auto interrupted_anchors = [&](const std::string& sid) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "assistant/message") continue;
      const Json* data = event->find("data");
      if (data != nullptr && data->get_bool("interrupted", false)) ++count;
    }
    return count;
  };
  /// 该会话里每一条 assistant/message 的块类型串（"text,reasoning,tool-call"）。
  auto assistant_block_types = [&](const std::string& sid) -> std::vector<std::string> {
    std::vector<std::string> rows;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "assistant/message") continue;
      const Json* data = event->find("data");
      const Json* message = data == nullptr ? nullptr : data->find("message");
      const Json* content = message == nullptr ? nullptr : message->find("content");
      std::string types;
      if (content != nullptr && content->is_array()) {
        for (const Json& block : content->array()) {
          if (!types.empty()) types += ",";
          types += block.get_string("type");
        }
      }
      rows.push_back(types);
    }
    return rows;
  };
  /// 打开 session/follow：探针在这个流上同时观测「内核读到的块」与「落盘事件」。
  ///
  /// 每个场景用**独立的 streamId**（src/core/engine.cc:1049-1052 里重复 open 同一
  /// streamId 是明确的协议违规，会返回 "stream already open"）。上一场景的流用
  /// 显式 cancel 帧摘掉（engine.cc:1163-1168），避免旧 sink 继续收到新帧。
  int follow_seq = 0;
  /// @returns 真正建立的 streamId；失败返回空串。
  auto follow = [&](const std::string& sid, CountingSink* sink) -> std::string {
    const std::string stream_id = "probe-follow-" + std::to_string(++follow_seq);
    Json request(JsonObject{});
    request["address"] = Json(JsonObject{{"sessionId", Json(sid)}});
    request["maxMessages"] = Json(static_cast<std::int64_t>(60));
    Json args(JsonObject{{"request", std::move(request)}});
    Json payload(JsonObject{{"args", std::move(args)}});
    Json frame(JsonObject{{"type", Json(std::string("open"))},
                          {"streamId", Json(stream_id)},
                          {"endpoint", Json(std::string("session/follow"))},
                          {"payload", std::move(payload)}});
    const Status st = engine.HandleWsFrame("probe-conn", sink, frame.dump());
    if (!st.ok()) {
      std::printf("  follow 打开失败: %s\n", st.message().c_str());
      return std::string();
    }
    return stream_id;
  };
  /// 摘掉一条 follow 流。必须在 sink 析构前调：engine 的 followers 里存的是裸
  /// 指针（src/core/engine.cc:187 / :1145），留着就会往已析构的 sink 投帧。
  auto close_follow = [&](const std::string& stream_id) {
    if (stream_id.empty()) return;
    Json frame(JsonObject{{"type", Json(std::string("cancel"))},
                          {"streamId", Json(stream_id)}});
    (void)engine.HandleWsFrame("probe-conn", nullptr, frame.dump());
  };
  // ------------------------------------------------------------- [1][2][3][4]
  // 慢流 30 帧 x 200ms = 6 s；内核读到第 3 个块之后按停止。
  // 判据全部按实测数字打印，报告里直接抄。
  std::printf("\n[1] 慢速流读到第 3 块时 session/cancel（完整流 30 帧 x 200ms = 6000ms）\n");
  const int kFrames = 30;
  const int kIntervalMs = 200;
  const int kCancelAfterDeltas = 3;
  std::string sid;
  {
    gateway.Reset(kFrames, kIntervalMs);
    sid = create_session();
    Check(!sid.empty(), "session/create");
    CountingSink sink;
    const std::string stream_id = follow(sid, &sink);
    Check(!stream_id.empty(), "session/follow 已打开（观测内核读到的块与落盘事件）");

    prompt(sid, "写一段很长的东西");
    // 「内核读到的块数」是读侧的直接观测：等到第 3 个 text-delta。
    const bool streaming = WaitFor([&] { return sink.text_deltas() >= kCancelAfterDeltas; }, 15000);
    Check(streaming, "慢速流已开始：内核已读到 " + std::to_string(sink.text_deltas()) +
                         " 个 text-delta 块（取消阈值 " +
                         std::to_string(kCancelAfterDeltas) + "）");
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    const int deltas_at_cancel = sink.text_deltas();
    const int written_at_cancel = gateway.frames_written();
    std::printf("    取消瞬间: 内核已读 %d 块 / 网关已写成功 %d 块（共 %d）\n",
                deltas_at_cancel, written_at_cancel, kFrames);

    const auto t0 = std::chrono::steady_clock::now();
    const Json cancel_value = value_of(
        rpc("session/cancel", "{\"request\":{\"sessionId\":\"" + sid + "\"}}"));
    // 从「按下停止」到「内核把 turn/end 推给 follow 流」的墙钟（10ms 采样）。
    const bool ended = WaitFor([&] { return sink.end_count() > 0; }, 10000);
    const std::int64_t cancel_to_end_ms = ElapsedMs(t0);
    Check(cancel_value.get_bool("cancelled", false) == true,
          "session/cancel 返回 cancelled=true");
    Check(ended, "取消后本轮在 10 s 内收尾（turn/end 到达 follow 流）");
    std::printf("    取消 -> turn/end 墙钟: %lld ms（完整慢流要 6000 ms）\n",
                static_cast<long long>(cancel_to_end_ms));
    Check(cancel_to_end_ms < 3000,
          "取消到本轮结束 < 3000 ms（实测 " + std::to_string(cancel_to_end_ms) + " ms）");

    // 落盘口径复核（不只信流上的帧）。
    const std::vector<std::string> kinds = turn_end_kinds(sid);
    std::printf("    落盘 turn/end kind 序列: ");
    for (const std::string& k : kinds) std::printf("%s ", k.c_str());
    std::printf("\n");
    const std::string last_kind = kinds.empty() ? std::string() : kinds.back();
    Check(last_kind == "cancelled",
          "turn/end 的 reason.kind==cancelled（实测「" + last_kind + "」）");
    Check(kinds.size() == 1, "本会话只有 1 条 turn/end（实测 " +
                                 std::to_string(kinds.size()) + " 条）");
    int error_kinds = 0;
    for (const std::string& k : kinds) {
      if (k == "error") ++error_kinds;
    }
    Check(error_kinds == 0, "没有 turn/end{kind:error}（取消不当故障）");
    Check(turn_end_reason_message(sid).empty(),
          "没有 error 原因文本（实测「" + turn_end_reason_message(sid) + "」）");
    // [4] 事件侧：落盘事件里没有任何类型名带 error；流上也没有。
    const int store_errorish = errorish_events(sid);
    std::printf("    落盘事件中类型名含 error 的条数: %d；流上 errorish=%d\n", store_errorish,
                sink.errorish_events());
    Check(store_errorish == 0 && sink.errorish_events() == 0,
          "没有任何 error 事件被写入（落盘 " + std::to_string(store_errorish) + " 条）");

    // [2] 取消之后内核不再继续读：等 800ms 看 text-delta 计数是否冻结。
    const int deltas_after_cancel = sink.text_deltas();
    std::this_thread::sleep_for(std::chrono::milliseconds(800));
    const int deltas_later = sink.text_deltas();
    std::printf("    取消时内核已读 %d 块；800ms 后 %d 块（应相等）\n",
                deltas_after_cancel, deltas_later);
    Check(deltas_later == deltas_after_cancel,
          "取消后内核不再读到新块（实测 " + std::to_string(deltas_after_cancel) + " -> " +
              std::to_string(deltas_later) + "）");
    Check(deltas_later < kFrames,
          "内核没有读完慢流（实测读到 " + std::to_string(deltas_later) + "/" +
              std::to_string(kFrames) + " 块）");

    // [3] 网关写侧：没写完、没有 [DONE]、至少一次写失败（对端关连接）。
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    const int frames_written = gateway.frames_written();
    const int write_failures = gateway.write_failures();
    const bool completed = gateway.completed();
    std::printf("    网关写侧: 写成功 %d/%d 帧, 写失败 %d 次, 写出收尾([DONE])=%s\n",
                frames_written, kFrames, write_failures, completed ? "true" : "false");
    Check(frames_written < kFrames,
          "网关远未写完整段慢流（实测 " + std::to_string(frames_written) + "/" +
              std::to_string(kFrames) + " 帧）");
    Check(!completed, "慢流没有正常收尾（[DONE] 从未发出）");
    Check(write_failures >= 1,
          "网关至少一次 WriteAll 失败（对端连接被内核关闭；实测 " +
              std::to_string(write_failures) + " 次）");
    // 读侧 vs 写侧：内核读到的块数不应超过网关写成功的帧数（顺序约束）。
    Check(deltas_later <= frames_written,
          "内核读到的块数 <= 网关写成功的帧数（" + std::to_string(deltas_later) + " <= " +
              std::to_string(frames_written) + "）");
    // 观测口径自证：流上的 turn/end 与落盘一致。
    const std::vector<std::string> stream_kinds = sink.end_kinds();
    Check(!stream_kinds.empty() && stream_kinds.back() == "cancelled",
          "follow 流上最后一条 turn/end 也是 cancelled");
    std::printf("    follow 流共收到 %d 帧（解析失败 %d 帧）\n", sink.frame_count(),
                sink.bad_frames());
    Check(sink.bad_frames() == 0, "follow 帧全部可解析（实测 " +
                                      std::to_string(sink.bad_frames()) + " 帧失败）");

    // ---- task-27 的新形状：取消中断锚点 assistant/message{interrupted:true} ----
    // 本段取消时内核已经读进 4 个 "." 正文块，所以「已交付正文前缀」非空，
    // 按 agent_loop.cc:608-616 必须落一条 interrupted:true 的 assistant/message。
    const int anchors = interrupted_anchors(sid);
    const std::vector<std::string> block_types = assistant_block_types(sid);
    std::printf("    assistant/message 条数 %zu，其中 interrupted:true %d 条；块类型: ",
                block_types.size(), anchors);
    for (const std::string& b : block_types) std::printf("[%s] ", b.c_str());
    std::printf("\n");
    Check(anchors == 1, "取消那一轮有且仅有 1 条 interrupted:true 的 assistant/message（实测 " +
                            std::to_string(anchors) + " 条）");
    bool anchor_has_tool_call = false;
    for (const std::string& b : block_types) {
      if (b.find("tool-call") != std::string::npos) anchor_has_tool_call = true;
    }
    Check(!anchor_has_tool_call,
          "中断锚点的 content 里没有 tool-call（interruptedBlocks 只留已交付的 text/reasoning）");
    close_follow(stream_id);
  }

  // ------------------------------------------------------------------------- [5]
  // 取消位必须在下一轮开跑时清零，否则「停止一次 = 会话永久死」。
  std::printf("\n[5] 取消之后同一会话还能继续跑（cancel 位在 RunPrompt 开跑时清零）\n");
  {
    gateway.Reset(3, 50);  // 极短流：50ms x 3 = 150ms
    CountingSink sink;
    const std::string stream_id = follow(sid, &sink);
    Check(!stream_id.empty(), "session/follow 已打开（同一会话）");
    const int before_store = event_count(sid, "turn/end");
    prompt(sid, "取消之后再试一条");
    const bool ended = WaitFor([&] { return event_count(sid, "turn/end") > before_store; }, 20000);
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    Check(ended, "取消后的新消息真的跑完（turn/end 出现）");
    const std::vector<std::string> kinds = turn_end_kinds(sid);
    const std::string last_kind = kinds.empty() ? std::string() : kinds.back();
    std::printf("    turn/end kind 序列: ");
    for (const std::string& k : kinds) std::printf("%s ", k.c_str());
    std::printf("\n");
    Check(last_kind == "completed",
          "取消后的新消息以 completed 收尾（实测「" + last_kind + "」）");
    Check(gateway.completed(), "短线慢流被正常写到收尾");
    close_follow(stream_id);
  }

  // ------------------------------------------------------------------------- [6]
  // 对照组：同样的慢流不取消必须跑完，否则 [1][2] 的「提前结束」不能归因于取消。
  std::printf("\n[6] 对照组：同样的慢流不取消，必须跑完（15 帧 x 100ms = 1500ms）\n");
  {
    gateway.Reset(15, 100);
    const std::string sid6 = create_session();
    CountingSink sink;
    const std::string stream_id6 = follow(sid6, &sink);
    Check(!stream_id6.empty(), "session/follow 已打开（对照会话）");
    const auto t0 = std::chrono::steady_clock::now();
    prompt(sid6, "不取消，跑完");
    const bool ended = WaitFor([&] { return sink.end_count() > 0; }, 20000);
    const std::int64_t ms = ElapsedMs(t0);
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    const std::vector<std::string> kinds = turn_end_kinds(sid6);
    const std::string last_kind = kinds.empty() ? std::string() : kinds.back();
    const int deltas = sink.text_deltas();
    std::printf("    跑完耗时 %lld ms, 内核读到 %d 块, 网关写成功 %d 帧, 收尾=%s\n",
                static_cast<long long>(ms), deltas, gateway.frames_written(),
                gateway.completed() ? "true" : "false");
    Check(ended, "不取消时本轮正常收尾（turn/end 出现）");
    Check(last_kind == "completed",
          "不取消时以 completed 收尾（实测「" + last_kind + "」）");
    Check(deltas == 15, "内核读满 15 块（实测 " + std::to_string(deltas) + "）");
    Check(gateway.completed(), "网关把慢流正常写到了收尾（[DONE] 发出）");
    Check(ms > 1000, "不取消时确实被慢流拖住（实测 " + std::to_string(ms) + " ms > 1000）");
    close_follow(stream_id6);
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
