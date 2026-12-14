// SPDX-License-Identifier: Apache-2.0
// task113_compact_wire_probe.cc —— task-113 端到端复验：compaction 真的接进了引擎。
//
// 为什么必须有这支探针：compaction 的纯函数层（src/session/compaction.cc）已由
// task-101 的 compaction_probe 覆盖 131 条断言，但那支探针自己造依赖、
// 不经过 Engine。接线层最容易出的错全在「造依赖」这一段：
//   * store_ 读写是否真的落到会话日志（而不是内存影子）；
//   * 每步 append 是否单独取锁、seq 是否接在 folder.cursor() 之后；
//   * 摘要调用的 finish_reason 是否真的从 llm 层传到 SummaryRecord（task-114 的 P0）；
//   * /compact 命令是否真的走端点（而不是回一句占位文案）。
//
// 断言（逐条对应任务书验收点）：
//   [1] 一轮对话能跑完，会话有表面事件
//   [2] /compact 回**真**文案「Compacted {N} history items (~{M} tokens).」，不是占位
//   [3] 压缩后从磁盘重放（session/messages -> FoldSurface -> MeasureSurface）总价真的变小
//   [4] 事务恰好 4 条事件（start/summary/replace/end），replace 带 surfaceOp=replace
//   [5] 摘要调用的 finish_reason 真的被消费：网关回 length -> 压缩必须失败
//       且不写 compaction/summary（这条同时证明 task-114 的信号接通了）
//   [6] 没有可压内容时回「No compactable history yet.」（原版逐字）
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
#include "dsh/session/compaction.h"
#include "dsh/session/surface_fold.h"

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

/// 假的 OpenAI 兼容网关。
///
/// 三种应答形态：
///   * 普通对话：content "done" + finish_reason "stop"；
///   * 摘要调用（请求体里带 compaction 指令）：回一段**短**摘要；
///   * 截断形态（truncate_ 为真）的摘要调用：finish_reason 回 "length"。
///
/// 为什么要区分摘要调用：Engine::SessionCompact 的 deps.summarize 会把
/// kCompactionInstruction 作为最后一条 user 消息发出去，网关按这段文本识别即可。
class FakeGateway final {
 public:
  bool Start() {
    const Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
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
  void Reset() {
    std::lock_guard<std::mutex> lock(mu_);
    bodies_.clear();
    requests_ = 0;
  }
  int requests() const { return requests_.load(); }
  void SetTruncateSummary(bool on) { truncate_summary_ = on; }
  int summary_requests() const { return summary_requests_.load(); }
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
    // 摘要调用：指令里那句 "acting as a compaction engine" 是 kCompactionInstruction 的
    // 独有措辞（compaction.cc:861-905 逐字），普通用户文本不会带它。
    const bool is_summary = body.find("acting as a compaction engine") != std::string::npos;
    bool truncate = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
      if (is_summary) ++summary_requests_;
      truncate = truncate_summary_;
    }
    std::string sse;
    if (is_summary) {
      // 短摘要：必须显著小于被遮蔽内容，否则 region.ts:419-421 会判
      // "summary is not smaller than the shadowed content"。
      const std::string summary = "## Primary Request and Intent\n- probe summary";
      if (truncate) {
        sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" + Escape(summary) +
               "\"},\"finish_reason\":null}]}\n\n";
        sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n";
      } else {
        sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" + Escape(summary) +
               "\"},\"finish_reason\":null}]}\n\n";
        sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
      }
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
  /// SSE 的 JSON 字符串转义（摘要正文里有换行）。
  static std::string Escape(const std::string& text) {
    std::string out;
    out.reserve(text.size() + 16);
    for (const char c : text) {
      switch (c) {
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        default: out += c; break;
      }
    }
    return out;
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::atomic<int> summary_requests_{0};
  std::atomic<bool> truncate_summary_{false};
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

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/task113_compact_wire_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-t113";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-t113", "", "", &resp);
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
  auto events_of = [&](const std::string& sid) -> std::vector<Json> {
    std::vector<Json> events;
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{
        {"sessionId", Json(sid)},
        {"maxMessages", Json(static_cast<std::int64_t>(0))}});
    const Json value = value_of(rpc("session/messages", args.dump()));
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
  auto count_turn_end = [&](const std::string& sid) -> int {
    return count_type(sid, "turn/end");
  };
  auto prompt = [&](const std::string& sid, const std::string& text) -> bool {
    const int before = count_turn_end(sid);
    JsonArray content;
    {
      JsonObject block;
      block.emplace_back("type", Json(std::string("text")));
      block.emplace_back("text", Json(text));
      content.push_back(Json(std::move(block)));
    }
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
    return WaitFor([&] { return count_turn_end(sid) > before; }, 20000);
  };
  /// 按压缩的估价口径（FoldSurface + MeasureSurface）算当前压力。
  /// 这是「上下文真的变小」的唯一诚实口径：与内核写路径同一个计价函数。
  auto pressure = [&](const std::string& sid, std::string* detail) -> double {
    const std::vector<Json> events = events_of(sid);
    if (detail != nullptr) *detail = "events=" + std::to_string(events.size());
    dsh::SurfaceFoldResult surface;
    const Status folded = dsh::FoldSurface(events, dsh::SurfaceFoldOptions{false, false}, &surface);
    if (!folded.ok()) {
      if (detail != nullptr) *detail += " fold失败=" + folded.message();
      return -1;
    }
    // tools 取最新 request/header（与端点口径一致）。
    Json tools;
    bool has_tools = false;
    for (std::size_t i = events.size(); i-- > 0;) {
      if (events[i].get_string("type") != "request/header") continue;
      const Json* data = events[i].find("data");
      const Json* header =
          (data != nullptr && data->is_object()) ? data->find("header") : nullptr;
      const Json* found = (header != nullptr && header->is_object()) ? header->find("tools")
                                                                    : nullptr;
      if (found != nullptr && found->is_array() && !found->array().empty()) {
        tools = *found;
        has_tools = true;
      }
      break;
    }
    dsh::TokenMeasurement measurement;
    const Status measured = dsh::MeasureSurface(events, surface, has_tools ? &tools : nullptr,
                                                &measurement);
    if (!measured.ok()) {
      if (detail != nullptr) *detail += " measure失败=" + measured.message();
      return -1;
    }
    if (detail != nullptr) {
      *detail += " nodes=" + std::to_string(measurement.nodes.size()) +
                 " surface=" + std::to_string(static_cast<long long>(measurement.surface_tokens));
    }
    return measurement.total_tokens;
  };

  // ---------------------------------------------------------------- [1] 建会话 + 对话
  std::printf("\n[1] 建会话并跑 2 轮（造出可压表面）\n");
  double pressure_before = -1;
  const std::string sid =
      value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  Check(!sid.empty(), "session/create");
  if (sid.empty()) return 1;
  gateway.Reset();
  // 正文写长一点：手动压缩要判「摘要价 < 被遮蔽价」，遮蔽区间太小会撞
  // "summary is not smaller than the shadowed content"（region.ts:419-421）。
  Check(prompt(sid, std::string(3000, 'a') + " 第一轮"), "第 1 轮以 turn/end 收尾");
  Check(prompt(sid, std::string(3000, 'b') + " 第二轮"), "第 2 轮以 turn/end 收尾");
  {
    std::string detail;
    pressure_before = pressure(sid, &detail);
    std::printf("    压缩前压力=%.0f（%s）\n", pressure_before, detail.c_str());
    Check(pressure_before > 0, "能按压缩口径算出现有压力");
    Check(count_type(sid, "user/message") >= 2, "会话里有 user/message");
  }

  // ---------------------------------------------------------------- [2] /compact
  std::printf("\n[2] /compact 命令真的触发压缩（不是占位文案）\n");
  const int summary_before = gateway.summary_requests();
  Json cmd_args(JsonObject{});
  cmd_args["sessionId"] = Json(sid);
  cmd_args["line"] = Json(std::string("/compact"));
  const Json cmd_value = value_of(rpc("commands/execute", cmd_args.dump()));
  const std::string message = cmd_value.get_string("message");
  std::printf("    /compact 文案: %s\n", message.c_str());
  Check(cmd_value.get_bool("handled", false), "命令被处理（handled=true）");
  Check(message.find("Compacted ") == 0,
        "文案是原版成功文案「Compacted {N} history items (~{M} tokens).」"
        "（实测开头「" + message.substr(0, std::min<std::size_t>(24, message.size())) + "」）");
  Check(message.find("尚未在本内核实现") == std::string::npos, "不再是占位文案");
  Check(gateway.summary_requests() == summary_before + 1,
        "引擎真的发起了 1 次摘要调用（实测新增 " +
            std::to_string(gateway.summary_requests() - summary_before) + " 次）");

  // ---------------------------------------------------------------- [3] 磁盘重放变小
  std::printf("\n[3] 压缩后从磁盘重放：上下文真的变小\n");
  {
    std::string detail;
    const double after = pressure(sid, &detail);
    std::printf("    压缩后压力=%.0f（%s）；压缩前=%.0f\n", after, detail.c_str(),
                pressure_before);
    Check(after > 0, "压缩后仍能折叠+计价（日志没被改坏）");
    Check(after < pressure_before,
          "R1 勾 压缩后总价真的变小（" + std::to_string(static_cast<long long>(pressure_before)) +
              " -> " + std::to_string(static_cast<long long>(after)) + "）");
    const double saved = pressure_before - after;
    Check(saved > pressure_before * 0.2,
          "压掉的量 > 原价的 20%（实测 " + std::to_string(static_cast<long long>(saved)) + "）");
  }

  // ---------------------------------------------------------------- [4] 事务形状
  std::printf("\n[4] 事务恰好 4 条事件，replace 带 surfaceOp\n");
  {
    int starts = 0;
    int summaries = 0;
    int replaces = 0;
    int ends = 0;
    for (const Json& ev : events_of(sid)) {
      const std::string type = ev.get_string("type");
      if (type == "compaction/start") ++starts;
      if (type == "compaction/summary") ++summaries;
      if (type == "compaction/end") ++ends;
      if (type == "user/message") {
        const Json* op = ev.find("surfaceOp");
        if (op != nullptr && op->is_object() && op->get_string("op") == "replace") ++replaces;
      }
    }
    Check(starts == 1, "compaction/start 恰好 1 条（实测 " + std::to_string(starts) + "）");
    Check(summaries == 1,
          "compaction/summary 恰好 1 条（实测 " + std::to_string(summaries) + "）");
    Check(replaces == 1, "user/message(replace) 恰好 1 条（实测 " + std::to_string(replaces) + "）");
    Check(ends == 1, "compaction/end 恰好 1 条（实测 " + std::to_string(ends) + "）");
  }

  // ---------------------------------------------------------------- [5] finish_reason
  std::printf("\n[5] 摘要 finish_reason 真的被消费：网关回 length 必须判截断\n");
  {
    const std::string sid2 =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid2.empty(), "第二个会话 session/create");
    gateway.SetTruncateSummary(true);
    Check(prompt(sid2, std::string(3000, 'c') + " 截断测试"), "会话 2 跑完 1 轮");
    const int summaries_before = count_type(sid2, "compaction/summary");
    Json args(JsonObject{});
    args["sessionId"] = Json(sid2);
    args["sourceCommandId"] = Json(std::string("probe"));
    const Json value = value_of(rpc("session/compact", args.dump()));
    const std::string compact_error = value.get_string("compactError");
    const std::string text = value.get_string("message");
    std::printf("    compactError=%s message=%s\n", compact_error.c_str(), text.c_str());
    Check(compact_error == "summary",
          "压缩失败且失败码是 summary（实测「" + compact_error + "」）");
    Check(text.find("Compaction could not produce a useful summary") == 0,
          "文案是原版 summary 失败文案");
    // 失败路径的 wire 形状是 {compactError, message, detail}，**不带** compacted 键
    // （见 engine.cc 的 SessionCompact 失败分支）。所以判据是「没有把 compacted 写成 true」。
    const Json* compacted_field = value.find("compacted");
    Check(compacted_field == nullptr || !compacted_field->is_bool() ||
              compacted_field->as_bool() == false,
          "没有谎报成功（compacted 键缺失或 false）");
    Check(count_type(sid2, "compaction/summary") == summaries_before,
          "半截摘要没落盘（实测新增 " +
              std::to_string(count_type(sid2, "compaction/summary") - summaries_before) + " 条）");
    gateway.SetTruncateSummary(false);
  }

  // ---------------------------------------------------------------- [6] 无可压内容
  std::printf("\n[6] 没有可压内容：原版文案「No compactable history yet.」\n");
  {
    const std::string sid3 =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Json cmd(JsonObject{});
    cmd["sessionId"] = Json(sid3);
    cmd["line"] = Json(std::string("/compact"));
    const Json value = value_of(rpc("commands/execute", cmd.dump()));
    const std::string text = value.get_string("message");
    std::printf("    文案: %s\n", text.c_str());
    Check(text == "No compactable history yet.",
          "空白会话回原版文案「No compactable history yet.」");
  }

  // ---------------------------------------------------------------- [7] 带参数
  std::printf("\n[7] 带参数：原版回 USAGE，不压缩\n");
  {
    const std::string sid4 =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    (void)prompt(sid4, std::string(3000, 'd') + " 用法测试");
    const int summaries_before = count_type(sid4, "compaction/summary");
    const int summaries_gateway_before = gateway.summary_requests();
    Json cmd(JsonObject{});
    cmd["sessionId"] = Json(sid4);
    cmd["line"] = Json(std::string("/compact 5"));
    const Json value = value_of(rpc("commands/execute", cmd.dump()));
    const std::string text = value.get_string("message");
    std::printf("    文案: %s\n", text.c_str());
    // 原版 USAGE 逐字（dsh-command-compact/src/index.ts:14）。
    Check(text == "Usage: /compact (no arguments)",
          "带参数回原版 USAGE「Usage: /compact (no arguments)」");
    Check(count_type(sid4, "compaction/summary") == summaries_before,
          "带参数时一条压缩事件都没写");
    Check(gateway.summary_requests() == summaries_gateway_before,
          "带参数时一次摘要调用都没发");
  }

  engine.Stop();
  gateway.Stop();
  std::printf("\n=== checks failures=%d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
