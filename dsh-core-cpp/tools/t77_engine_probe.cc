// SPDX-License-Identifier: Apache-2.0
// t77_engine_probe.cc —— task-77 端到端复验：runtime-context 真引擎接线。
//
// 与 build-msvc 里的 loop 级探针不同，本探针**起真 Engine**，走完整 HTTP 路由
// （session/create -> session/prompt -> settings/mutate -> session/messages），
// 覆盖 loop 级探针测不到的那一半：引擎装配层的 cb.build_runtime_context
// （cwd / permission.mode / workspace root）与跨轮 SetRuntimeContextFromEvents。
//
// 断言（逐条对应任务书验收点）：
//   [1] 第 1 轮（2 step）：只提交 1 条 runtime-context；首帧措辞；surfaceOp=append；
//       且该快照**在请求前缀里**（网关第 1 个请求的最后一条 user 消息）。
//   [2] 第 2 轮设置不变：一条都不新增（跨轮恢复生效 —— 前缀缓存前提）。
//   [3] 第 3 轮改 permission.mode：新增且仅新增 1 条替换帧，措辞含 "It replaces"、
//       模式改成 danger-full-access。
//   [4] 已知缺口不假装补齐：没有 approval:policy 段，没有 Additional writable directories。
//   [5] 全量 runtime-context 事件都是 surfaceOp=append、source.kind=runtime-context、
//       form=snapshot、sections 非空。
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

/// 假的 OpenAI 兼容网关：第一个请求回一个 tool_call（逼出第 2 个 step），
/// 其余回一段正文。每个请求体都记下来，供「快照真的进了请求前缀」的断言。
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

  /// 下一轮第一个请求是否回 tool_call（逼出多 step 轮次）。
  void SetForceToolCall(bool on) { force_tool_call_ = on; }
  void Reset() {
    std::lock_guard<std::mutex> lock(mu_);
    bodies_.clear();
    requests_ = 0;
    round_taken_ = false;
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
      SendRaw(conn.get(),
              "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body =
        head == std::string::npos ? std::string() : request.substr(head + 4);
    bool emit_tool_call = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
      if (force_tool_call_ && !round_taken_) {
        round_taken_ = true;
        emit_tool_call = true;
      }
    }
    std::string sse;
    if (emit_tool_call) {
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,"
             "\"id\":\"call_t77\",\"type\":\"function\",\"function\":{\"name\":\"noop\","
             "\"arguments\":\"{}\"}}]},\"finish_reason\":null}]}\n\n";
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
    SendRaw(conn.get(), resp);
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::atomic<bool> force_tool_call_{false};
  bool round_taken_ = false;
  std::mutex mu_;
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

std::string BlockText(const Json& message) {
  std::string text;
  const Json* content = message.find("content");
  if (content == nullptr) return text;
  if (content->is_string()) return content->as_string();
  if (!content->is_array()) return text;
  for (const Json& block : content->array()) {
    if (block.get_string("type") == "text") text += block.get_string("text");
  }
  return text;
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/t77_engine_probe_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-t77";
  cfg.default_workspace_root = workspace;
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-t77", "", "", &resp);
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
  auto set_mode = [&](const std::string& mode) {
    JsonArray ops;
    JsonObject op;
    op.emplace_back("op", Json(std::string("set")));
    JsonArray path;
    path.emplace_back(Json(std::string("mode")));
    op.emplace_back("path", Json(std::move(path)));
    op.emplace_back("value", Json(mode));
    ops.emplace_back(Json(JsonObject(std::move(op))));
    Json args(JsonObject{});
    args["ns"] = Json(std::string("permission"));
    args["ops"] = Json(std::move(ops));
    return rpc("settings/mutate", args.dump());
  };
  /// 取会话全部事件（records -> event）。
  auto events_of = [&](const std::string& sid) -> JsonArray {
    JsonArray events;
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}, {"maxMessages", Json(static_cast<std::int64_t>(0))}});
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
  /// 等到「本会话的 turn/end 条数 > before」为止（最多 20s）。
  ///
  /// 为什么必须按条数比：同一个会话跨轮复用，日志里**早就有**上一轮的 turn/end。
  /// 早期版本只判「存在任意一条 turn/end」直接返回 true —— 于是 prompt 刚发出就
  /// 立刻认为本轮结束，第 3 轮会读到「替换帧还没落盘」的中间态并误报 4 条 FAIL
  /// （探针自身竞态，不是内核问题；已实测复现过一次）。
  auto count_turn_end = [&](const std::string& sid) -> std::size_t {
    std::size_t n = 0;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") == "turn/end") ++n;
    }
    return n;
  };
  auto wait_turn_end = [&](const std::string& sid, std::size_t before) -> bool {
    return WaitFor([&] { return count_turn_end(sid) > before; }, 20000);
  };
  /// 数某会话里 runtime-context 事件条数，并返回它们的文本（按 seq 升序）。
  auto runtime_context_texts = [&](const std::string& sid, int* bad_surface_op,
                                   int* bad_source_form) -> std::vector<std::string> {
    std::vector<std::string> texts;
    *bad_surface_op = 0;
    *bad_source_form = 0;
    for (const Json& ev : events_of(sid)) {
      if (ev.get_string("type") != "user/message") continue;
      const Json* data = ev.find("data");
      if (data == nullptr || !data->is_object()) continue;
      const Json* source = data->find("source");
      if (source == nullptr || source->get_string("kind") != "runtime-context") continue;
      if (ev.get_string("surfaceOp") != "append") ++(*bad_surface_op);
      if (source->get_string("form") != "snapshot") ++(*bad_source_form);
      const Json* sections = source->find("sections");
      if (sections == nullptr || !sections->is_array() || sections->array().empty()) {
        ++(*bad_source_form);
      }
      texts.push_back(BlockText(*data));
    }
    return texts;
  };

  const std::string sid =
      value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  Check(!sid.empty(), "session/create");
  if (sid.empty()) return 1;

  // ---------------------------------------------------------------- [1] 第 1 轮
  std::printf("\n[1] 第 1 轮（2 step）：首帧 + 真的进了请求前缀\n");
  gateway.Reset();
  gateway.SetForceToolCall(true);
  prompt(sid, "hi");
  Check(WaitFor([&] { return gateway.requests() >= 1; }, 20000),
        "第 1 轮模型收到请求");
  Check(wait_turn_end(sid, 0), "第 1 轮以 turn/end 收尾");
  {
    int bad_op = 0;
    int bad_src = 0;
    const std::vector<std::string> texts = runtime_context_texts(sid, &bad_op, &bad_src);
    Check(texts.size() == 1, "第 1 轮只有 1 条 runtime-context（2 step 内容不变不重复提交）");
    if (texts.size() != 1) std::printf("    实际 %zu 条\n", texts.size());
    Check(bad_op == 0, "全部 runtime-context 事件 surfaceOp=append");
    Check(bad_src == 0, "source.form=snapshot 且 sections 非空");
    if (!texts.empty()) {
      const std::string& t = texts.front();
      std::printf("    首帧正文（前 200 字节）:\n%s\n", t.substr(0, 200).c_str());
      Check(t.rfind("<system-reminder>\n", 0) == 0, "首帧以 <system-reminder> 开头");
      Check(t.find("The following information describes your current session:") !=
                std::string::npos,
            "首帧用第一句措辞（不带 replaces）");
      Check(t.find("It replaces earlier versions") == std::string::npos,
            "首帧不含替换措辞");
      Check(t.find("Current working directory: ") != std::string::npos, "含工作目录段");
      Check(t.find("Current DSH file policy: workspace-write.") != std::string::npos,
            "含 workspace-write 沙箱段");
      Check(t.find("Approval prompts") == std::string::npos,
            "已知缺口：不产出 approval:policy 段");
      Check(t.find("Additional writable directories") == std::string::npos,
            "已知缺口：不产出 additionalWritableRoots 段");
      // 请求前缀：网关第 1 个请求的 messages 里必须有这条快照文本，且是最后一条。
      Json parsed;
      const std::string body = gateway.body_at(0);
      Check(Json::Parse(body, &parsed).ok(), "解析得到第 1 个请求体");
      const Json* messages = parsed.find("messages");
      Check(messages != nullptr && messages->is_array() && !messages->array().empty(),
            "第 1 个请求有 messages");
      if (messages != nullptr && messages->is_array() && !messages->array().empty()) {
        const JsonArray& arr = messages->array();
        const std::string last_text = BlockText(arr.back());
        Check(arr.back().get_string("role") == "user", "最后一条消息是 user");
        Check(last_text == t, "请求前缀最后一条 == 刚提交的 runtime-context（逐字节相同）");
        bool saw_system = false;
        for (const Json& m : arr) {
          if (m.get_string("role") == "system") saw_system = true;
        }
        Check(saw_system, "请求前缀里有 system 消息（顺序 system -> user -> runtime）");
      }
    }
  }

  // ---------------------------------------------------------------- [2] 第 2 轮
  std::printf("\n[2] 第 2 轮设置不变：一条都不新增（跨轮恢复）\n");
  {
    int bad_op = 0;
    int bad_src = 0;
    const std::size_t before = runtime_context_texts(sid, &bad_op, &bad_src).size();
    const std::size_t turns_before = count_turn_end(sid);
    gateway.Reset();
    gateway.SetForceToolCall(true);
    prompt(sid, "再来一次");
    Check(WaitFor([&] { return gateway.requests() >= 1; }, 20000), "第 2 轮模型收到请求");
    Check(wait_turn_end(sid, turns_before), "第 2 轮以 turn/end 收尾");
    const std::size_t after = runtime_context_texts(sid, &bad_op, &bad_src).size();
    Check(after == before, "第 2 轮新增 0 条 runtime-context（跨轮恢复生效）");
    if (after != before) std::printf("    before=%zu after=%zu\n", before, after);
  }

  // ---------------------------------------------------------------- [3] 第 3 轮
  std::printf("\n[3] 第 3 轮改 permission.mode：恰好 1 条替换帧\n");
  {
    const Json mutated = set_mode("danger-full-access");
    Check(mutated.find("result") != nullptr, "settings/mutate permission.mode = danger-full-access");
    int bad_op = 0;
    int bad_src = 0;
    const std::size_t before = runtime_context_texts(sid, &bad_op, &bad_src).size();
    const std::size_t turns_before = count_turn_end(sid);
    gateway.Reset();
    gateway.SetForceToolCall(false);
    prompt(sid, "现在能做什么");
    Check(WaitFor([&] { return gateway.requests() >= 1; }, 20000), "第 3 轮模型收到请求");
    Check(wait_turn_end(sid, turns_before), "第 3 轮以 turn/end 收尾");
    const std::vector<std::string> texts = runtime_context_texts(sid, &bad_op, &bad_src);
    Check(texts.size() == before + 1, "第 3 轮新增恰好 1 条 runtime-context（替换帧）");
    if (!texts.empty()) {
      const std::string& t = texts.back();
      std::printf("    替换帧正文（前 260 字节）:\n%s\n", t.substr(0, 260).c_str());
      Check(t.find("It replaces earlier versions of this context") != std::string::npos,
            "替换帧用第二句措辞（声明旧快照作废）");
      Check(t.find("Current DSH file policy: danger-full-access.") != std::string::npos,
            "替换帧里的沙箱模式已是 danger-full-access");
      Check(t.find("workspace-write") == std::string::npos, "替换帧不再出现 workspace-write");
    }
  }

  // ---------------------------------------------------------------- [4] 汇总
  std::printf("\n[4] 汇总\n");
  {
    int bad_op = 0;
    int bad_src = 0;
    const std::vector<std::string> texts = runtime_context_texts(sid, &bad_op, &bad_src);
    Check(bad_op == 0, "全程 surfaceOp 都是 append");
    Check(bad_src == 0, "全程 source.form=snapshot 且 sections 非空");
    Check(texts.size() == 2, "全程恰好 2 条 runtime-context（首帧 + 替换帧）");
    std::printf("    事件总数=%zu\n", texts.size());
  }

  // 先停引擎与网关线程，再退出：FakeGateway 的 thread_ 还 joinable 时析构会
  // std::terminate（探针自身缺陷，不是内核问题 —— 早前几支探针都显式 Stop）。
  engine.Stop();
  gateway.Stop();
  std::printf("\nFAILURES=%d\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
