// scratch-k-signature/signature_probe.cc —— task-92 reasoning signature 全链路端到端探针。
//
// 目的：证明「有签名的 thinking 块从 anthropic 流一路活到下一个请求里」，
// 六个断点全部接通：
//   1) LlmDelta.signature 采集（anthropic.cc 的 signature_delta / 非流式 signature）
//   2) engine 的累积槽（on_delta / mw_delta）
//   3) assistant_stream 的 block-end 带签名
//   4) agent_loop 的 StepChunks 收签名 -> assistant/message 的 reasoning 块带签名
//   5) 事件落盘：assistant/message.content[].signature 真的在日志里
//   6) RebuildHistoryFromEvents 投影保留 reasoning（-> NormalizeInjectedHistory 搬成块）
//      -> 下一轮请求里出现 {type:"thinking", thinking, signature}
//
// 三个场景：
//   [A] 同一轮 step2（内存历史）：工具调用后的第二次请求里，上一 step 的
//       thinking 块带原签名；
//   [B] 第二轮（跨轮、从日志重建）：新 RunPrompt 的请求里，上一轮的 thinking 块
//       仍带原签名（这是改动前**必然失败**的那条）；
//   [C] 对照组：没有 signature_delta 的思考块 -> 回传降级成 text 块
//       （原版 anthropic-messages.js:1150-1160，行为不因本改动变化）。
//
// 用法：
//   adb push signature_probe /data/local/tmp/ && chmod 755 && 运行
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

namespace dsh {
// 派生函数（engine.cc 里外部链接、未在头文件声明）：把「投影规则」与「引擎装配」
// 分开验证，做法与 tools/surface_compat_probe.cc 一致。
JsonArray RebuildHistoryFromEvents(const std::vector<Json>& events);
}  // namespace dsh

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
  while (true) {
    std::size_t got = 0;
    if (!conn->ReadSome(chunk, sizeof(chunk), &got).ok() || got == 0) break;
    buf.append(chunk, got);
    const std::size_t at = buf.find("\r\n\r\n");
    if (!have_head && at != std::string::npos) {
      have_head = true;
      std::string head = buf.substr(0, at);
      for (char& c : head) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
      }
      const std::size_t cl = head.find("content-length:");
      if (cl != std::string::npos) {
        content_length = std::strtoul(head.c_str() + cl + 15, nullptr, 10);
      }
    }
    if (have_head && at != std::string::npos && buf.size() >= at + 4 + content_length) break;
  }
  return buf;
}

/// 假 anthropic 网关。每个场景给它一组「第 N 个请求回什么」的脚本。
class FakeAnthropic final {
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

  /// 重置：清请求记录，设定本场景的**固定脚本序列**（按请求序号取，越界复用最后一条）。
  void Reset(std::vector<std::vector<std::string>> scripts) {
    std::lock_guard<std::mutex> lock(mu_);
    scripts_ = std::move(scripts);
    bodies_.clear();
    requests_ = 0;
  }

  int requests() const { return requests_.load(); }

  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }

  /// 断言用：把 "event name\ndata json" 摊成 SSE 帧。
  static std::vector<std::string> Frames(std::initializer_list<const char*> events) {
    std::vector<std::string> out;
    for (const char* data : events) {
      const std::string text(data);
      const std::size_t space = text.find(' ');
      std::string frame = "event: ";
      frame += text.substr(0, space);
      frame += "\ndata: ";
      frame += text.substr(space + 1);
      frame += "\n\n";
      out.push_back(std::move(frame));
    }
    return out;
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
    const std::string request = ReadHttpRequest(conn.get());
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/messages") == std::string::npos) {
      const char* resp =
          "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
      (void)conn->WriteAll(resp, std::strlen(resp));
      conn->Close();
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body =
        head == std::string::npos ? std::string() : request.substr(head + 4);
    int index = 0;
    std::vector<std::string> script;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      index = requests_++;
      if (scripts_.empty()) {
        script.clear();
      } else {
        const std::size_t at =
            static_cast<std::size_t>(index) < scripts_.size() ? static_cast<std::size_t>(index)
                                                              : scripts_.size() - 1;
        script = scripts_[at];
      }
    }
    const std::string head_out(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
    (void)conn->WriteAll(head_out.data(), head_out.size());
    for (const std::string& frame : script) {
      if (!conn->WriteAll(frame.data(), frame.size()).ok()) break;
    }
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::mutex mu_;
  std::vector<std::vector<std::string>> scripts_;
  std::vector<std::string> bodies_;
};

/// 一条消息里的 thinking 块摘要。
struct ThinkingInfo {
  bool present = false;
  std::string thinking;
  std::string signature;
  bool is_text_block = false;  // 思考被降级成 text 块时的正文
};

/// 在请求体里找**所有** thinking 块（跨 assistant 消息）。
std::vector<ThinkingInfo> ThinkingBlocksOf(const std::string& body) {
  std::vector<ThinkingInfo> out;
  Json parsed;
  if (!Json::Parse(body, &parsed).ok()) return out;
  const Json* messages = parsed.find("messages");
  if (messages == nullptr || !messages->is_array()) return out;
  for (const Json& m : messages->array()) {
    if (m.get_string("role") != "assistant") continue;
    const Json* content = m.find("content");
    if (content == nullptr || !content->is_array()) continue;
    for (const Json& b : content->array()) {
      if (b.get_string("type") != "thinking") continue;
      ThinkingInfo info;
      info.present = true;
      info.thinking = b.get_string("thinking");
      info.signature = b.get_string("signature");
      out.push_back(std::move(info));
    }
  }
  return out;
}

/// 请求体里所有 assistant 的 text 块正文拼起来的**降级证据**：
/// 找不到 thinking 块但正文里出现了思考文本 -> 说明走了 :1150-1160 的降级分支。
std::string AssistantTextJoined(const std::string& body) {
  std::string all;
  Json parsed;
  if (!Json::Parse(body, &parsed).ok()) return all;
  const Json* messages = parsed.find("messages");
  if (messages == nullptr || !messages->is_array()) return all;
  for (const Json& m : messages->array()) {
    if (m.get_string("role") != "assistant") continue;
    const Json* content = m.find("content");
    if (content == nullptr || !content->is_array()) continue;
    for (const Json& b : content->array()) {
      if (b.get_string("type") == "text") all += b.get_string("text");
    }
  }
  return all;
}

void WriteFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::FILE* f = std::fopen(path.c_str(), "wb");
  if (f == nullptr) return;
  std::fwrite(text.data(), 1, text.size(), f);
  std::fclose(f);
}

// 思考 + 正文的脚本：thinking 块两片正文 + 两片签名。
std::vector<std::string> ThinkingThenTextScript() {
  return FakeAnthropic::Frames({
      "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t1\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":9,\"output_tokens\":1}}}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Let me \"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"think.\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"EqQB_sig\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"_tail==\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"reply-one\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":1}",
      "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":12}}",
      "message_stop {\"type\":\"message_stop\"}",
  });
}

// 思考 + 签名 + 一个 tool_use：让同一轮产生 step2（内存历史路径）。
std::vector<std::string> ThinkingThenToolScript() {
  return FakeAnthropic::Frames({
      "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t2\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":9,\"output_tokens\":1}}}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Need a file.\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"EqQB_toolsig==\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_sig\",\"name\":\"read\",\"input\":{}}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":1}",
      "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":12}}",
      "message_stop {\"type\":\"message_stop\"}",
  });
}

// 纯正文脚本（收尾用）。
std::vector<std::string> TextScript() {
  return FakeAnthropic::Frames({
      "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t3\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":9,\"output_tokens\":1}}}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
      "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}",
      "message_stop {\"type\":\"message_stop\"}",
  });
}

// 无签名思考 + 正文（场景 C 的对照组）。
std::vector<std::string> UnsignedThinkingScript() {
  return FakeAnthropic::Frames({
      "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t4\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":9,\"output_tokens\":1}}}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Unsigned thought.\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"reply-two\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":1}",
      "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}",
      "message_stop {\"type\":\"message_stop\"}",
  });
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeAnthropic gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假 anthropic 网关 127.0.0.1:%u\n",
              static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/signature_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-signature";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-signature", "", "", &resp);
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
    args["request"] =
        Json(JsonObject{{"sessionId", Json(sid)}, {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };
  auto wait_requests = [&](int n) {
    for (int i = 0; i < 3000; ++i) {
      if (gateway.requests() >= n) return true;
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return false;
  };
  /// 读某个会话的全部事件。
  auto events_of = [&](const std::string& target) -> JsonArray {
    const Json resp = rpc("session/messages",
                          std::string(R"JSON({"request":{"sessionId":")JSON") + target +
                              R"JSON(","maxMessages":0}})JSON");
    const Json value = value_of(resp);
    const Json* records = value.find("records");
    JsonArray events;
    if (records == nullptr || !records->is_array()) return events;
    for (const Json& rec : records->array()) {
      const Json* ev = rec.find("event");
      if (ev != nullptr) events.push_back(*ev);
    }
    return events;
  };

  // ---- 让引擎走 anthropic 协议 ----
  {
    Json provider(JsonObject{});
    provider["id"] = Json(std::string("probe-anthropic"));
    provider["base_url"] = Json("http://127.0.0.1:" + std::to_string(gateway.port()));
    provider["protocol"] = Json(std::string("anthropic"));
    provider["api_key"] = Json(std::string("probe-key"));
    Json model(JsonObject{});
    model["id"] = Json(std::string("probe-model"));
    model["context_window"] = Json(std::int64_t{128000});
    model["max_output"] = Json(std::int64_t{8192});
    provider["models"] = Json(JsonArray{Json(std::move(model))});
    Json patch(JsonObject{});
    patch["default_provider"] = Json(std::string("probe-anthropic"));
    patch["providers"] = Json(JsonArray{Json(std::move(provider))});
    Json args(JsonObject{});
    args["ns"] = Json(std::string("models"));
    args["patch"] = std::move(patch);
    const Json resp = rpc("settings/update", args.dump());
    Check(value_of(resp).get_string("ns") == "models", "settings/update 写入 models provider");
  }

  // ================================================================ 场景 A
  // 同一轮 step2：模型先发「思考+签名+tool_use」，工具执行后引擎发第二次请求；
  // 这次请求的 messages 来自**内存历史**（AgentLoop::history_），上一 step 的
  // assistant 必须带 thinking 块 + 原签名。
  std::printf("\n[A] 同一轮 step2：内存历史里的签名\n");
  {
    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "A session/create");
    WriteFile(home + "/workspace/a.txt", "hello-signature");
    gateway.Reset({ThinkingThenToolScript(), TextScript()});
    const int before = gateway.requests();
    prompt(sid, "读一下 a.txt");
    const bool two = wait_requests(before + 2);
    Check(two, "A 同一轮收到 2 个请求（tool_use + 续问）");
    std::this_thread::sleep_for(std::chrono::milliseconds(400));
    const std::string step2 = gateway.body_at(static_cast<std::size_t>(before + 1));
    const std::vector<ThinkingInfo> blocks = ThinkingBlocksOf(step2);
    std::printf("    step2 请求里 thinking 块个数=%zu\n", blocks.size());
    for (const ThinkingInfo& b : blocks) {
      std::printf("      thinking=[%s] signature=[%s]\n", b.thinking.c_str(),
                  b.signature.c_str());
    }
    Check(blocks.size() == 1, "A step2 请求里有且仅有 1 个 thinking 块（实际 " +
                                  std::to_string(blocks.size()) + "）");
    if (blocks.size() == 1) {
      Check(blocks[0].thinking == "Need a file.", "A thinking 正文原样回传");
      Check(blocks[0].signature == "EqQB_toolsig==",
            "A signature 原样回传（实测「" + blocks[0].signature + "」）");
    }
  }

  // ================================================================ 场景 B
  // 跨轮：新 RunPrompt -> RebuildHistoryFromEvents 从日志重建历史。
  // 改动前这里 reasoning 块整段被丢弃，请求里既没有 thinking 也没有签名。
  std::printf("\n[B] 跨轮（日志重建）：签名仍在\n");
  {
    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "B session/create");
    gateway.Reset({ThinkingThenTextScript(), TextScript()});
    const int before1 = gateway.requests();
    prompt(sid, "第一轮：想一想再回答");
    Check(wait_requests(before1 + 1), "B 第 1 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));

    // 落盘侧证据：assistant/message 的 reasoning 块必须带 signature。
    const JsonArray events = events_of(sid);
    int assistant_events = 0;
    std::string logged_thinking;
    std::string logged_signature;
    bool logged_has_signature_key = false;
    for (const Json& ev : events) {
      if (ev.get_string("type") != "assistant/message") continue;
      ++assistant_events;
      const Json* data = ev.find("data");
      const Json* message = data == nullptr ? nullptr : data->find("message");
      const Json* content = message == nullptr ? nullptr : message->find("content");
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& b : content->array()) {
        if (b.get_string("type") != "reasoning") continue;
        logged_thinking = b.get_string("text");
        const Json* sig = b.find("signature");
        logged_has_signature_key = sig != nullptr && sig->is_string();
        if (logged_has_signature_key) logged_signature = sig->as_string();
      }
    }
    std::printf("    assistant/message 事件数=%d\n", assistant_events);
    std::printf("    落盘 reasoning=[%s] signature=[%s]\n", logged_thinking.c_str(),
                logged_signature.c_str());
    Check(assistant_events >= 1, "B 日志里有一条 assistant/message");
    Check(logged_thinking == "Let me think.", "B 落盘的 reasoning 块正文正确");
    Check(logged_has_signature_key, "B 落盘的 reasoning 块带 signature 键（断点 5）");
    Check(logged_signature == "EqQB_sig_tail==", "B 落盘的 signature 值正确（实测「" +
                                                    logged_signature + "」）");

    // 派生侧证据：RebuildHistoryFromEvents 的 assistant 投影保留 reasoning。
    const JsonArray derived = dsh::RebuildHistoryFromEvents(std::vector<Json>(events.begin(), events.end()));
    int derived_assistant = 0;
    std::string derived_reasoning;
    std::string derived_signature;
    for (const Json& m : derived) {
      if (m.get_string("role") != "assistant") continue;
      ++derived_assistant;
      derived_reasoning = m.get_string("reasoning");
      derived_signature = m.get_string("reasoning_signature");
    }
    std::printf("    派生 assistant 条数=%d reasoning=[%s] sig=[%s]\n", derived_assistant,
                derived_reasoning.c_str(), derived_signature.c_str());
    Check(derived_assistant >= 1, "B 派生历史里有 assistant 消息");
    Check(derived_reasoning == "Let me think.", "B 派生历史保留 reasoning（断点 6）");
    Check(derived_signature == "EqQB_sig_tail==", "B 派生历史保留 reasoning_signature");

    // 请求侧证据：第二轮请求里出现 thinking 块 + 原签名。
    const int before2 = gateway.requests();
    prompt(sid, "第二轮：接着上一轮说");
    Check(wait_requests(before2 + 1), "B 第 2 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    const std::string body = gateway.body_at(static_cast<std::size_t>(before2));
    const std::vector<ThinkingInfo> blocks = ThinkingBlocksOf(body);
    std::printf("    第2轮请求 thinking 块个数=%zu\n", blocks.size());
    for (const ThinkingInfo& b : blocks) {
      std::printf("      thinking=[%s] signature=[%s]\n", b.thinking.c_str(),
                  b.signature.c_str());
    }
    Check(blocks.size() == 1, "B 第2轮请求里有 1 个 thinking 块（实际 " +
                                  std::to_string(blocks.size()) + "）");
    if (blocks.size() == 1) {
      Check(blocks[0].thinking == "Let me think.", "B thinking 正文跨轮原样回传");
      Check(blocks[0].signature == "EqQB_sig_tail==",
            "B signature 跨轮原样回传（不再降级成 text，实测「" + blocks[0].signature + "」）");
    }
    // 反向证据：思考文本不得出现在正文块里（那就是降级分支）。
    const std::string assistant_text = AssistantTextJoined(body);
    Check(assistant_text.find("Let me think.") == std::string::npos,
          "B 思考文本没有混进 assistant 正文块（不是 :1150-1160 的降级）");
  }

  // ================================================================ 场景 C
  // 对照组：没有 signature_delta 的思考 -> 回传仍降级成 text 块
  // （原版 :1150-1160；本改动不改变这条既有行为）。
  std::printf("\n[C] 对照组：无签名思考仍降级成 text\n");
  {
    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "C session/create");
    gateway.Reset({UnsignedThinkingScript(), TextScript()});
    const int before1 = gateway.requests();
    prompt(sid, "无签名思考");
    Check(wait_requests(before1 + 1), "C 第 1 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    // 落盘：reasoning 块存在但**没有** signature 键。
    const JsonArray events = events_of(sid);
    bool has_reasoning_block = false;
    bool reasoning_has_signature = false;
    for (const Json& ev : events) {
      if (ev.get_string("type") != "assistant/message") continue;
      const Json* data = ev.find("data");
      const Json* message = data == nullptr ? nullptr : data->find("message");
      const Json* content = message == nullptr ? nullptr : message->find("content");
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& b : content->array()) {
        if (b.get_string("type") != "reasoning") continue;
        has_reasoning_block = true;
        if (b.find("signature") != nullptr) reasoning_has_signature = true;
      }
    }
    Check(has_reasoning_block, "C 落盘仍有 reasoning 块");
    Check(!reasoning_has_signature, "C 无签名时 reasoning 块不写 signature 键（帧形状不变）");

    const int before2 = gateway.requests();
    prompt(sid, "第二轮");
    Check(wait_requests(before2 + 1), "C 第 2 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    const std::string body = gateway.body_at(static_cast<std::size_t>(before2));
    const std::vector<ThinkingInfo> blocks = ThinkingBlocksOf(body);
    std::printf("    第2轮请求 thinking 块个数=%zu\n", blocks.size());
    Check(blocks.empty(), "C 无签名思考不发 thinking 块（原版 :1150-1160 降级）");
    const std::string text = AssistantTextJoined(body);
    Check(text.find("Unsigned thought.") != std::string::npos,
          "C 无签名思考降级成 text 块且内容保留");
  }

  // ================================================================ 场景 E
  // 跨轮 + 工具调用：投影出来的 assistant 既有 reasoning 块又有 tool_calls。
  // 这是「reasoning 插入 + tool_calls 搬迁」两条改写路径叠加的形状（最容易配错
  // 块序：thinking 必须在 text/tool_use 之前，否则服务端拒绝）。
  std::printf("\n[E] 跨轮 + 工具调用：块序与签名\n");
  {
    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "E session/create");
    WriteFile(home + "/workspace/b.txt", "hello-tool-signature");
    gateway.Reset({ThinkingThenToolScript(), TextScript(), TextScript()});
    const int before1 = gateway.requests();
    prompt(sid, "读一下 b.txt");
    const bool two = wait_requests(before1 + 2);
    Check(two, "E 第 1 轮收到 2 个请求（tool_use + 续问）");
    std::this_thread::sleep_for(std::chrono::milliseconds(700));

    const int before2 = gateway.requests();
    prompt(sid, "第二轮：还记得刚才读到什么吗");
    Check(wait_requests(before2 + 1), "E 第 2 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(700));
    const std::string body = gateway.body_at(static_cast<std::size_t>(before2));
    Json parsed;
    Check(Json::Parse(body, &parsed).ok(), "E 第2轮请求体是合法 JSON");
    const Json* messages = parsed.find("messages");
    int assistant_with_calls = 0;
    bool thinking_first = false;
    bool call_after_thinking = false;
    std::string thinking_text;
    std::string thinking_sig;
    if (messages != nullptr && messages->is_array()) {
      for (const Json& m : messages->array()) {
        if (m.get_string("role") != "assistant") continue;
        const Json* content = m.find("content");
        if (content == nullptr || !content->is_array()) continue;
        bool has_calls = false;
        for (const Json& b : content->array()) {
          if (b.get_string("type") == "tool_use") has_calls = true;
        }
        if (!has_calls) continue;
        ++assistant_with_calls;
        // 块序：第一个块必须是 thinking，且 tool_use 在它之后。
        const JsonArray& arr = content->array();
        if (!arr.empty() && arr[0].get_string("type") == "thinking") {
          thinking_first = true;
          thinking_text = arr[0].get_string("thinking");
          thinking_sig = arr[0].get_string("signature");
          for (std::size_t i = 1; i < arr.size(); ++i) {
            if (arr[i].get_string("type") == "tool_use") call_after_thinking = true;
          }
        }
      }
    }
    std::printf("    带 tool_use 的 assistant 条数=%d thinking_first=%d call_after=%d\n",
                assistant_with_calls, thinking_first ? 1 : 0, call_after_thinking ? 1 : 0);
    std::printf("    thinking=[%s] signature=[%s]\n", thinking_text.c_str(),
                thinking_sig.c_str());
    Check(assistant_with_calls == 1, "E 第2轮请求里有 1 条带 tool_use 的 assistant");
    Check(thinking_first, "E 该 assistant 的第一个块是 thinking（块序正确）");
    Check(call_after_thinking, "E tool_use 块排在 thinking 之后");
    Check(thinking_text == "Need a file.", "E 跨轮 thinking 正文正确");
    Check(thinking_sig == "EqQB_toolsig==",
          "E 跨轮 signature 原样回传（实测「" + thinking_sig + "」）");
  }

  // ================================================================ 场景 F
  // 签名**先于**正文到达（部分兼容网关的顺序）：签名槽不能因为「开块」被清掉。
  // 原版 :599-606 对顺序无假设，只是把 signature 累加到块状态上。
  std::printf("\n[F] 签名先于思考正文到达\n");
  {
    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "F session/create");
    const std::vector<std::string> sig_first = FakeAnthropic::Frames({
        "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_f\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":9,\"output_tokens\":1}}}",
        "content_block_start {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
        "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"EarlySig==\"}}",
        "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Early signed thought.\"}}",
        "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
        "content_block_start {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "content_block_delta {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"reply-f\"}}",
        "content_block_stop {\"type\":\"content_block_stop\",\"index\":1}",
        "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}",
        "message_stop {\"type\":\"message_stop\"}",
    });
    gateway.Reset({sig_first, TextScript()});
    const int before1 = gateway.requests();
    prompt(sid, "签名先到");
    Check(wait_requests(before1 + 1), "F 第 1 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));

    // 落盘：signature 必须还在。
    const JsonArray events = events_of(sid);
    std::string sig_logged;
    for (const Json& ev : events) {
      if (ev.get_string("type") != "assistant/message") continue;
      const Json* data = ev.find("data");
      const Json* message = data == nullptr ? nullptr : data->find("message");
      const Json* content = message == nullptr ? nullptr : message->find("content");
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& b : content->array()) {
        if (b.get_string("type") == "reasoning") sig_logged = b.get_string("signature");
      }
    }
    std::printf("    落盘 signature=[%s]\n", sig_logged.c_str());
    Check(sig_logged == "EarlySig==", "F 签名先到也不丢（落盘实测「" + sig_logged + "」）");

    const int before2 = gateway.requests();
    prompt(sid, "第二轮");
    Check(wait_requests(before2 + 1), "F 第 2 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    const std::string body = gateway.body_at(static_cast<std::size_t>(before2));
    const std::vector<ThinkingInfo> blocks = ThinkingBlocksOf(body);
    std::printf("    第2轮请求 thinking 块个数=%zu\n", blocks.size());
    if (blocks.size() == 1) {
      std::printf("      thinking=[%s] signature=[%s]\n", blocks[0].thinking.c_str(),
                  blocks[0].signature.c_str());
    }
    Check(blocks.size() == 1, "F 第2轮请求里有 1 个 thinking 块");
    if (blocks.size() == 1) {
      Check(blocks[0].thinking == "Early signed thought.", "F 思考正文正确");
      Check(blocks[0].signature == "EarlySig==",
            "F signature 原样回传（实测「" + blocks[0].signature + "」）");
    }
  }

  // ================================================================ 场景 D
  // 中间件路径：装了 llm/stream 插件时 delta 走 mw_delta / mw_close_block，
  // 签名由内核自己攒后补进 block-end。插件本身**不动**内容（纯 pass-through），
  // 所以这是「有插件在场时签名不丢」的最小证明。
  std::printf("\n[D] llm/stream 中间件在场时的签名\n");
  {
    const std::string dir = home + "/plugins/probe-sig-mw";
    WriteFile(dir + "/index.js",
              R"DSHPLUGIN(
export function apply(ctx) {
  ctx.effect(() => ctx.on('llm/stream', (options, next) => {
    const source = next()
    return { async *[Symbol.asyncIterator]() { for await (const chunk of source) yield chunk } }
  }), 'probe-sig: pass-through')
}
)DSHPLUGIN");
    Json manifest(JsonObject{});
    manifest["id"] = Json(std::string("probe-sig-mw"));
    manifest["name"] = Json(std::string("probe-sig-mw"));
    manifest["version"] = Json(std::string("0.0.1"));
    manifest["entry"] = Json(std::string("index.js"));
    manifest["source"] = Json(std::string("local"));
    manifest["platform"] = Json(std::string("web"));
    manifest["installedAt"] = Json(std::int64_t{0});
    manifest["bytecodeHash"] = Json(std::string());
    WriteFile(dir + "/manifest.json", manifest.dump() + "\n");
    const Json loaded = value_of(rpc("plugin/load", "{\"id\":\"probe-sig-mw\"}"));
    const bool installed = loaded.get_bool("ok", false) || loaded.get_bool("loaded", true) ||
                           loaded.find("error") == nullptr;
    Check(installed, "D plugin/load 成功（llm/stream handler 已注册）");
    if (!installed) std::printf("    error=%s\n", loaded.dump().c_str());

    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "D session/create");
    gateway.Reset({ThinkingThenTextScript(), TextScript()});
    const int before1 = gateway.requests();
    prompt(sid, "中间件在场：想一想再回答");
    Check(wait_requests(before1 + 1), "D 第 1 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    const int before2 = gateway.requests();
    prompt(sid, "第二轮");
    Check(wait_requests(before2 + 1), "D 第 2 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    const std::string body = gateway.body_at(static_cast<std::size_t>(before2));
    const std::vector<ThinkingInfo> blocks = ThinkingBlocksOf(body);
    std::printf("    第2轮请求 thinking 块个数=%zu\n", blocks.size());
    for (const ThinkingInfo& b : blocks) {
      std::printf("      thinking=[%s] signature=[%s]\n", b.thinking.c_str(),
                  b.signature.c_str());
    }
    Check(blocks.size() == 1, "D 中间件路径第2轮请求里有 1 个 thinking 块（实际 " +
                                  std::to_string(blocks.size()) + "）");
    if (blocks.size() == 1) {
      Check(blocks[0].thinking == "Let me think.", "D 中间件路径 thinking 正文正确");
      Check(blocks[0].signature == "EqQB_sig_tail==",
            "D 中间件路径 signature 原样回传（实测「" + blocks[0].signature + "」）");
    }
  }

  // ================================================================ 场景 G
  // 中间件 + 签名先于正文：mw_delta 的开块分支不能把签名槽清掉（同一处坑的
  // 中间件版本；D 只覆盖了「签名在正文之后」的常见顺序）。
  std::printf("\n[G] 中间件 + 签名先于正文\n");
  {
    const std::string sid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "G session/create");
    const std::vector<std::string> sig_first = FakeAnthropic::Frames({
        "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_g\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":9,\"output_tokens\":1}}}",
        "content_block_start {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
        "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"MwEarlySig==\"}}",
        "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Mw early thought.\"}}",
        "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
        "content_block_start {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "content_block_delta {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"reply-g\"}}",
        "content_block_stop {\"type\":\"content_block_stop\",\"index\":1}",
        "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}",
        "message_stop {\"type\":\"message_stop\"}",
    });
    gateway.Reset({sig_first, TextScript()});
    const int before1 = gateway.requests();
    prompt(sid, "中间件 + 签名先到");
    Check(wait_requests(before1 + 1), "G 第 1 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(700));
    const int before2 = gateway.requests();
    prompt(sid, "第二轮");
    Check(wait_requests(before2 + 1), "G 第 2 轮模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(700));
    const std::string body = gateway.body_at(static_cast<std::size_t>(before2));
    const std::vector<ThinkingInfo> blocks = ThinkingBlocksOf(body);
    std::printf("    第2轮请求 thinking 块个数=%zu\n", blocks.size());
    if (blocks.size() == 1) {
      std::printf("      thinking=[%s] signature=[%s]\n", blocks[0].thinking.c_str(),
                  blocks[0].signature.c_str());
    }
    Check(blocks.size() == 1, "G 中间件 + 签名先到时仍有 1 个 thinking 块");
    if (blocks.size() == 1) {
      Check(blocks[0].thinking == "Mw early thought.", "G 思考正文正确");
      Check(blocks[0].signature == "MwEarlySig==",
            "G signature 原样回传（实测「" + blocks[0].signature + "」）");
    }
  }

  gateway.Stop();
  std::printf("\n== failures: %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}