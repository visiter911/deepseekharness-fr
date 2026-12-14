// SPDX-License-Identifier: Apache-2.0
// tools/anthropic_probe.cc —— 真机探针：anthropic-messages 协议的三条工具链。
//
// 背景：选 anthropic 协议的模型此前**完全不能用工具**，是三处断点叠加的结果
// （notes/audit/A2-llm-protocols.md D1/D2/D3，Top1 P0）：
//   D1 请求体不带 tools         -> 模型根本不知道有工具
//   D2 响应里 tool_use 被丢弃   -> 模型调了也收不回来
//   D3 历史不回传 tool_use/     -> 第二轮上下文断裂
//      tool_result
//
// 本探针直接驱动 dsh::AnthropicClient（不走 Engine），用一个假网关把这三条链路
// 逐字节量出来：
//   [1] 第一轮请求体：tools 数组存在、元素形状 {name,description,input_schema}、
//       input_schema 是 {type:"object",properties,required} 三件套。
//   [2] 流式 tool_use 组装：content_block_start(tool_use) ->
//       input_json_delta x N -> content_block_stop，回调里必须收到一个完整的
//       LlmToolCall（id/name 对、arguments 是拼好的合法 JSON 对象）。
//   [3] 第二轮历史：assistant 的 tool-call -> content 里的 tool_use 块；
//       tool 消息 -> **user** 角色的 tool_result 块（Anthropic 没有 tool 角色）。
//       tool_result.tool_use_id 必须与 assistant 的 tool_use.id 对得上。
//   [4] 对照：没有工具时请求体不得出现 tools 字段（不能凭空发空数组）。
//   [7] 流式 signature_delta 采集（task-92）：两片签名按到达顺序累加，不混进正文。
//   [8] 一次性响应的 thinking.signature 采集（task-92）。
//
// ---- 原版依据（行号均为 pi-ai/dist/api/anthropic-messages.js）----
//   * tools 数组：:963-976（params.tools = convertToolDefinitions(...)）
//     逐字段形状 :1300-1330（name / description / input_schema），
//     input_schema 的 legacy 口径 :1310-1320。
//   * tool_use 流式：start :544-557（{type:"toolCall", id, name,
//     arguments: input ?? {}, partialJson:""}）、delta :586-598
//     （partialJson += delta.partial_json）、stop :629-640
//     （Object.assign(block, parseToolCallArguments(partialJson))）。
//     参数解析器：pi-ai/dist/utils/json-parse.js:91-107。
//   * 历史回传：assistant 的 toolCall -> tool_use 块 :1170-1177；
//     toolResult -> tool_result 块 :1036-1043，且连续结果合并进一条 user
//     消息 :1193-1215；tool id 归一化 :1033-1035。
//
// 用法（见 tools/build_anthropic_probe.ps1）：
//   adb -s emulator-5554 push anthropic_probe /data/local/tmp/
//   adb -s emulator-5554 shell chmod 755 /data/local/tmp/anthropic_probe
//   adb -s emulator-5554 shell /data/local/tmp/anthropic_probe
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/llm/anthropic.h"

namespace {

using dsh::Connection;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::LlmDelta;
using dsh::LlmMessage;
using dsh::LlmRequest;
using dsh::LlmToolCall;
using dsh::LlmToolSpec;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 读一次完整 HTTP 请求（头 + Content-Length 指定的正文）。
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
    const std::size_t head_end = buf.find("\r\n\r\n");
    if (have_head && head_end != std::string::npos &&
        buf.size() >= head_end + 4 + content_length) {
      break;
    }
  }
  return buf;
}

/// 假 Anthropic 网关：/v1/messages 回一段可配置的 SSE。
///
/// 只做本探针需要的一件事：记下收到的请求体，然后按 scenario 回放固定分片。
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

  void Reset() {
    std::lock_guard<std::mutex> lock(mu_);
    bodies_.clear();
  }

  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }
  std::size_t request_count() {
    std::lock_guard<std::mutex> lock(mu_);
    return bodies_.size();
  }

  /// 覆盖默认脚本：所有请求都回这一段 SSE（task-92 的思考签名场景用）。
  ///
  /// 默认（不调用本函数）仍是既有行为：第 1 个请求回 tool_use、之后回纯文本。
  void SetScript(std::vector<std::string> frames) {
    std::lock_guard<std::mutex> lock(mu_);
    script_ = std::move(frames);
    have_script_ = true;
  }
  void ClearScript() {
    std::lock_guard<std::mutex> lock(mu_);
    script_.clear();
    have_script_ = false;
  }

  /// 覆盖成「非流式 JSON 响应」（task-92 的一次性响应场景）。
  ///
  /// 非流式（req.stream=false）时客户端发 accept: application/json 并读整包正文
  /// （anthropic.cc 的 ConsumeFinalMessage 那条路径），所以必须回普通 JSON 而不是
  /// SSE —— 走 SSE 会被 ReadHead/Content-Length 判成畸形响应。
  void SetNonStreamBody(std::string body) {
    std::lock_guard<std::mutex> lock(mu_);
    nonstream_body_ = std::move(body);
    have_nonstream_ = true;
  }
  void ClearNonStreamBody() {
    std::lock_guard<std::mutex> lock(mu_);
    nonstream_body_.clear();
    have_nonstream_ = false;
  }

  /// 把 "event name\ndata json" 的一段描述展开成 SSE 帧（脚本构造用）。
  static std::vector<std::string> MakeScript(std::initializer_list<const char*> events) {
    std::vector<std::string> out;
    for (const char* data : events) {
      std::string frame = "event: ";
      const std::string text(data);
      const std::size_t space = text.find(' ');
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
      std::string resp(
          "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
      (void)conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body =
        head == std::string::npos ? std::string() : request.substr(head + 4);
    std::size_t index = 0;
    std::vector<std::string> script;
    bool have_script = false;
    std::string nonstream_body;
    bool have_nonstream = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      index = bodies_.size() - 1;
      script = script_;
      have_script = have_script_;
      nonstream_body = nonstream_body_;
      have_nonstream = have_nonstream_;
    }
    if (have_nonstream) {
      std::string resp("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n");
      resp += "Content-Length: " + std::to_string(nonstream_body.size()) +
              "\r\nConnection: close\r\n\r\n";
      resp += nonstream_body;
      (void)conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    // 有覆盖脚本就用它（task-92：回一段带 signature_delta 的思考流）；
    // 否则维持默认：「文字 + 两个 tool_use」-> 「纯文字收尾」。
    if (have_script) {
      WriteEvents(conn.get(), script);
    } else if (index == 0) {
      WriteEvents(conn.get(), kToolUseScript());
    } else {
      WriteEvents(conn.get(), kTextScript());
    }
    conn->Close();
  }

  /// 事件分片脚本：每项就是一行 "event: ...\ndata: ...\n\n"（已含换行）。
  static std::vector<std::string> kToolUseScript() {
    std::vector<std::string> out;
    auto add = [&out](const char* data) {
      std::string frame = "event: ";
      const std::string text(data);
      const std::size_t space = text.find(' ');
      frame += text.substr(0, space);
      frame += "\ndata: ";
      frame += text.substr(space + 1);
      frame += "\n\n";
      out.push_back(std::move(frame));
    };
    add("message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\","
        "\"role\":\"assistant\",\"usage\":{\"input_tokens\":11,\"output_tokens\":1}}}");
    add("content_block_start {\"type\":\"content_block_start\",\"index\":0,"
        "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}");
    add("content_block_delta {\"type\":\"content_block_delta\",\"index\":0,"
        "\"delta\":{\"type\":\"text_delta\",\"text\":\"I will read it.\"}}");
    add("content_block_stop {\"type\":\"content_block_stop\",\"index\":0}");
    // 第一个工具调用：参数分两片给，考的是 partial_json 拼接。
    add("content_block_start {\"type\":\"content_block_start\",\"index\":1,"
        "\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\","
        "\"name\":\"read_file\",\"input\":{}}}");
    add("content_block_delta {\"type\":\"content_block_delta\",\"index\":1,"
        "\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\"}}");
    add("content_block_delta {\"type\":\"content_block_delta\",\"index\":1,"
        "\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"a.txt\\\"}\"}}");
    add("content_block_stop {\"type\":\"content_block_stop\",\"index\":1}");
    // 第二个工具调用：参数只给一片，且带一个需要转义的值。
    add("content_block_start {\"type\":\"content_block_start\",\"index\":2,"
        "\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_02\","
        "\"name\":\"grep\",\"input\":{}}}");
    add("content_block_delta {\"type\":\"content_block_delta\",\"index\":2,"
        "\"delta\":{\"type\":\"input_json_delta\","
        "\"partial_json\":\"{\\\"pattern\\\":\\\"x\\\\\\\"y\\\"}\"}}");
    add("content_block_stop {\"type\":\"content_block_stop\",\"index\":2}");
    add("message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},"
        "\"usage\":{\"output_tokens\":17}}");
    add("message_stop {\"type\":\"message_stop\"}");
    return out;
  }

  static std::vector<std::string> kTextScript() {
    std::vector<std::string> out;
    out.push_back(
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":"
        "\"msg_2\",\"role\":\"assistant\",\"usage\":{\"input_tokens\":42,"
        "\"output_tokens\":1}}}\n\n");
    out.push_back(
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,"
        "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n");
    out.push_back(
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,"
        "\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n");
    out.push_back("event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n");
    out.push_back(
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":"
        "\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n");
    out.push_back("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
    return out;
  }

  /// 回 200 + 逐帧写 SSE。不用 chunked：客户端按 content-length 缺失 -> 读到 EOF。
  void WriteEvents(Connection* conn, const std::vector<std::string>& frames) {
    std::string head("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                     "Connection: close\r\n\r\n");
    if (!conn->WriteAll(head.data(), head.size()).ok()) return;
    for (const std::string& frame : frames) {
      if (stopping_.load()) return;
      if (!conn->WriteAll(frame.data(), frame.size()).ok()) return;
    }
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::mutex mu_;
  std::vector<std::string> bodies_;
  std::vector<std::string> script_;
  bool have_script_ = false;
  std::string nonstream_body_;
  bool have_nonstream_ = false;
};

/// 收集回调吐出来的 delta，按到达顺序存下来供断言。
struct Collector {
  std::vector<LlmToolCall> calls;
  std::string text;
  /// 思考正文（is_reasoning 的 text 片段）。
  std::string reasoning;
  /// 思考签名（is_reasoning 的 signature 片段，按到达顺序累加）。
  std::string signature;
  int deltas = 0;
  int signature_deltas = 0;

  Status OnDelta(const LlmDelta& d) {
    ++deltas;
    // text 只收**正文**：is_reasoning 的片段是思考，混进来就等于「思考被当成
    // 可见回复」（本探针第 7/8 场景的断言就靠这条纪律）。
    if (d.is_reasoning) {
      reasoning += d.text;
      if (!d.signature.empty()) {
        signature += d.signature;
        ++signature_deltas;
      }
    } else {
      text += d.text;
    }
    for (const LlmToolCall& c : d.tool_calls) calls.push_back(c);
    return Status();
  }
};

LlmRequest MakeRequest(std::uint16_t port, bool with_tools) {
  LlmRequest req;
  req.base_url = "http://127.0.0.1:" + std::to_string(port);
  req.model = "claude-test";
  req.stream = true;
  if (with_tools) {
    LlmToolSpec spec;
    spec.name = "read_file";
    spec.description = "Read a file from disk.";
    JsonObject params;
    params.emplace_back("type", Json(std::string("object")));
    JsonObject props;
    props.emplace_back("path", Json(JsonObject{
                                  {"type", Json(std::string("string"))},
                                  {"description", Json(std::string("File path"))}}));
    params.emplace_back("properties", Json(std::move(props)));
    JsonArray required;
    required.emplace_back(Json(std::string("path")));
    params.emplace_back("required", Json(std::move(required)));
    spec.parameters = Json(std::move(params));
    req.tools.push_back(std::move(spec));
  }
  LlmMessage user;
  user.role = "user";
  user.content = "please read a.txt";
  req.messages.push_back(std::move(user));
  return req;
}

/// 找 messages 数组里 role==target 的条目（可能多条）。
std::vector<const Json*> MessagesWithRole(const Json& root, const std::string& role) {
  std::vector<const Json*> out;
  const Json* messages = root.find("messages");
  if (messages == nullptr || !messages->is_array()) return out;
  for (const Json& m : messages->array()) {
    if (m.get_string("role") == role) out.push_back(&m);
  }
  return out;
}

/// 取 content 数组里第一个 type==t 的块。
const Json* FirstBlock(const Json& message, const std::string& t) {
  const Json* content = message.find("content");
  if (content == nullptr || !content->is_array()) return nullptr;
  for (const Json& b : content->array()) {
    if (b.get_string("type") == t) return &b;
  }
  return nullptr;
}

// ---- 场景 1：请求体带 tools（D1）----
void CaseRequestTools(FakeAnthropic* gw) {
  std::printf("[1] 请求体携带 tools 数组（D1）\n");
  gw->Reset();
  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/true);
  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "首次请求返回 ok（错误: " + st.message() + "）");
  Check(gw->request_count() == 1, "网关收到 1 个请求");

  Json root;
  const std::string body = gw->body_at(0);
  Check(Json::Parse(body, &root).ok(), "请求体是合法 JSON");
  const Json* tools = root.find("tools");
  Check(tools != nullptr && tools->is_array(), "请求体含 tools 数组");
  if (tools != nullptr && tools->is_array()) {
    Check(tools->array().size() == 1, "tools 长度 == 1（实际 " +
                                          std::to_string(tools->array().size()) + "）");
    if (!tools->array().empty()) {
      const Json& entry = tools->array()[0];
      Check(entry.get_string("name") == "read_file", "tools[0].name == read_file");
      Check(entry.get_string("description") == "Read a file from disk.",
            "tools[0].description 原样透传");
      const Json* schema = entry.find("input_schema");
      Check(schema != nullptr && schema->is_object(), "tools[0].input_schema 是对象");
      if (schema != nullptr) {
        Check(schema->get_string("type") == "object", "input_schema.type == object（原版 :1310-1320）");
        const Json* props = schema->find("properties");
        Check(props != nullptr && props->is_object() && props->find("path") != nullptr,
              "input_schema.properties.path 存在");
        const Json* required = schema->find("required");
        Check(required != nullptr && required->is_array() && required->array().size() == 1,
              "input_schema.required 是 1 元素数组");
      }
      Check(entry.find("type") == nullptr, "tools 元素不带 OpenAI 的 type:function 字段（Anthropic 是扁平形状）");
    }
  }
}

// ---- 场景 2：tool_use 流式组装（D2）----
void CaseToolUseStreaming(FakeAnthropic* gw) {
  std::printf("[2] tool_use 流式组装（D2）\n");
  gw->Reset();
  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/true);
  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "流正常结束到 message_stop（错误: " + st.message() + "）");
  Check(col.text == "I will read it.", "正文增量原样到达（实际: " + col.text + "）");
  Check(col.calls.size() == 2, "收到 2 个完整 tool_call（实际 " +
                                   std::to_string(col.calls.size()) + "）");
  if (col.calls.size() == 2) {
    Check(col.calls[0].id == "toolu_01", "第 1 个 id == toolu_01");
    Check(col.calls[0].name == "read_file", "第 1 个 name == read_file");
    Json args0;
    Check(Json::Parse(col.calls[0].arguments, &args0).ok(), "第 1 个 arguments 是合法 JSON");
    Check(args0.get_string("path") == "a.txt",
          "第 1 个 arguments.path == a.txt（两片 partial_json 已拼好）");
    Check(col.calls[1].id == "toolu_02", "第 2 个 id == toolu_02");
    Check(col.calls[1].name == "grep", "第 2 个 name == grep");
    Json args1;
    Check(Json::Parse(col.calls[1].arguments, &args1).ok(), "第 2 个 arguments 是合法 JSON");
    Check(args1.get_string("pattern") == "x\"y",
          "第 2 个 arguments.pattern == x\\\"y（转义保持不变）");
  }
}

// ---- 场景 3：第二轮历史回传 tool_use + tool_result（D3）----
void CaseHistoryReplay(FakeAnthropic* gw) {
  std::printf("[3] 历史回传 tool_use / tool_result（D3）\n");
  gw->Reset();

  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/true);
  LlmMessage assistant;
  assistant.role = "assistant";
  assistant.content = "I will read it.";
  LlmToolCall c1;
  c1.id = "toolu_01";
  c1.name = "read_file";
  c1.arguments = "{\"path\":\"a.txt\"}";
  assistant.tool_calls.push_back(c1);
  LlmToolCall c2;
  c2.id = "toolu_02";
  c2.name = "grep";
  c2.arguments = "{\"pattern\":\"x\\\"y\"}";
  assistant.tool_calls.push_back(c2);
  req.messages.push_back(std::move(assistant));

  LlmMessage t1;
  t1.role = "tool";
  t1.content = "line one\nline two";
  t1.tool_call_id = "toolu_01";
  req.messages.push_back(std::move(t1));
  LlmMessage t2;
  t2.role = "tool";
  t2.content = "no matches";
  t2.tool_call_id = "toolu_02";
  req.messages.push_back(std::move(t2));

  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "第二轮请求 ok（错误: " + st.message() + "）");
  Check(gw->request_count() == 1, "网关收到 1 个请求");

  Json root;
  Check(Json::Parse(gw->body_at(0), &root).ok(), "请求体是合法 JSON");

  // assistant：content 必须是块数组，含 text + 两个 tool_use。
  const std::vector<const Json*> assistants = MessagesWithRole(root, "assistant");
  Check(assistants.size() == 1, "assistant 消息恒为 1 条");
  if (!assistants.empty()) {
    const Json& a = *assistants[0];
    const Json* content = a.find("content");
    Check(content != nullptr && content->is_array(),
          "assistant.content 是块数组而不是字符串");
    const Json* text_block = FirstBlock(a, "text");
    Check(text_block != nullptr && text_block->get_string("text") == "I will read it.",
          "assistant 正文进 text 块");
    const Json* use1 = FirstBlock(a, "tool_use");
    Check(use1 != nullptr, "assistant 含 tool_use 块");
    if (use1 != nullptr) {
      Check(use1->get_string("id") == "toolu_01", "tool_use.id == toolu_01");
      Check(use1->get_string("name") == "read_file", "tool_use.name == read_file");
      const Json* input = use1->find("input");
      Check(input != nullptr && input->is_object(),
            "tool_use.input 是对象（不是字符串）");
      Check(input != nullptr && input->get_string("path") == "a.txt",
            "tool_use.input.path == a.txt");
    }
    // 两个 tool_use 都在
    int use_count = 0;
    if (content != nullptr && content->is_array()) {
      for (const Json& b : content->array()) {
        if (b.get_string("type") == "tool_use") ++use_count;
      }
    }
    Check(use_count == 2, "assistant 含 2 个 tool_use 块（实际 " + std::to_string(use_count) + "）");
  }

  // tool 结果：Anthropic 没有 tool 角色，必须落在 user 消息里。
  const std::vector<const Json*> tool_roles = MessagesWithRole(root, "tool");
  Check(tool_roles.empty(), "请求里不存在 role==tool 的消息（Anthropic 没有 tool 角色）");
  const std::vector<const Json*> users = MessagesWithRole(root, "user");
  const Json* result_message = nullptr;
  for (const Json* u : users) {
    if (FirstBlock(*u, "tool_result") != nullptr) result_message = u;
  }
  Check(result_message != nullptr, "存在承载 tool_result 的 user 消息");
  if (result_message != nullptr) {
    int results = 0;
    std::string ids;
    for (const Json& b : result_message->find("content")->array()) {
      if (b.get_string("type") != "tool_result") continue;
      ++results;
      ids += b.get_string("tool_use_id") + ",";
      if (b.get_string("tool_use_id") == "toolu_01") {
        Check(b.get_string("content") == "line one\nline two",
              "tool_result.content 是结果原文");
      }
    }
    Check(results == 2, "两条 tool 结果合并进同一条 user 消息（实际 " +
                            std::to_string(results) + "）");
    Check(ids == "toolu_01,toolu_02,", "tool_use_id 顺序与原顺序一致（实际 " + ids + "）");
  }
}

// ---- 场景 5：工具失败 -> tool_result.is_error（task-65）----
//
// 原版 pi-ai/dist/api/anthropic-messages.js:1036-1043 的 convertToolResult 恒发
// is_error（值取 msg.isError）；本内核由 LlmMessage.is_error 承载
// （openai.h 的字段注释）。没有这个通道时，工具失败对模型表现为
// 「成功但输出是错误文本」。
void CaseToolError(FakeAnthropic* gw) {
  std::printf("[5] 工具失败 -> tool_result.is_error（task-65）\n");
  gw->Reset();

  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/true);
  LlmMessage assistant;
  assistant.role = "assistant";
  LlmToolCall c1;
  c1.id = "toolu_err";
  c1.name = "read_file";
  c1.arguments = "{\"path\":\"missing.txt\"}";
  assistant.tool_calls.push_back(c1);
  req.messages.push_back(std::move(assistant));

  // 失败结果：is_error=true。
  LlmMessage t1;
  t1.role = "tool";
  t1.content = "Error: file not found: missing.txt";
  t1.tool_call_id = "toolu_err";
  t1.is_error = true;
  req.messages.push_back(std::move(t1));

  // 成功结果：is_error=false（对照组，必须显式发 false 而不是省略）。
  LlmMessage assistant2;
  assistant2.role = "assistant";
  LlmToolCall c2;
  c2.id = "toolu_ok";
  c2.name = "grep";
  c2.arguments = "{\"pattern\":\"x\"}";
  assistant2.tool_calls.push_back(c2);
  req.messages.push_back(std::move(assistant2));
  LlmMessage t2;
  t2.role = "tool";
  t2.content = "no matches";
  t2.tool_call_id = "toolu_ok";
  req.messages.push_back(std::move(t2));

  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "请求 ok（错误: " + st.message() + "）");

  Json root;
  Check(Json::Parse(gw->body_at(0), &root).ok(), "请求体是合法 JSON");
  const std::vector<const Json*> users = MessagesWithRole(root, "user");
  int results = 0;
  bool saw_error_true = false;
  bool saw_error_false = false;
  for (const Json* u : users) {
    const Json* content = u->find("content");
    if (content == nullptr || !content->is_array()) continue;
    for (const Json& b : content->array()) {
      if (b.get_string("type") != "tool_result") continue;
      ++results;
      // 字段必须**存在**（原版恒发），且是布尔。
      const Json* flag = b.find("is_error");
      Check(flag != nullptr, "tool_result 带 is_error 字段（原版 :1036-1043 恒发）");
      if (flag == nullptr) continue;
      Check(flag->is_bool(), "is_error 是布尔而不是字符串");
      if (b.get_string("tool_use_id") == "toolu_err" && flag->as_bool()) saw_error_true = true;
      if (b.get_string("tool_use_id") == "toolu_ok" && !flag->as_bool()) saw_error_false = true;
    }
  }
  Check(results == 2, "两条 tool_result（实际 " + std::to_string(results) + "）");
  Check(saw_error_true, "失败结果的 is_error == true");
  Check(saw_error_false, "成功结果的 is_error == false（不是省略）");
}

// ---- 场景 6：带签名的思考块原样回传（task-65）----
//
// 原版 anthropic-messages.js:1162-1167：有签名时发
// {type:"thinking", thinking, signature}。签名绑定在生成它时的请求前缀上
// （dsh-llm-pi-ai/src/prefix-binding.ts:3-11），缺了它服务端 400。
void CaseThinkingReplay(FakeAnthropic* gw) {
  std::printf("[6] 带签名的思考块原样回传（task-65）\n");
  gw->Reset();

  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/false);
  LlmMessage assistant;
  assistant.role = "assistant";
  assistant.reasoning = "Let me think about this.";
  assistant.reasoning_signature = "EqQBCkYIBxgCKkBc+abc/def==";
  assistant.content = "The answer is 42.";
  req.messages.push_back(std::move(assistant));

  // 对照组：没签名的思考块 -> 降级成普通 text 块（:1157-1160）。
  LlmMessage assistant2;
  assistant2.role = "assistant";
  assistant2.reasoning = "Unsigned thought.";
  assistant2.content = "second reply";
  req.messages.push_back(std::move(assistant2));

  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "请求 ok（错误: " + st.message() + "）");

  Json root;
  Check(Json::Parse(gw->body_at(0), &root).ok(), "请求体是合法 JSON");
  const std::vector<const Json*> assistants = MessagesWithRole(root, "assistant");
  Check(assistants.size() == 2, "assistant 消息 2 条（实际 " +
                                    std::to_string(assistants.size()) + "）");
  if (assistants.size() == 2) {
    const Json* content0 = assistants[0]->find("content");
    Check(content0 != nullptr && content0->is_array(), "assistant[0].content 是块数组");
    const Json* thinking = FirstBlock(*assistants[0], "thinking");
    Check(thinking != nullptr, "assistant[0] 含 thinking 块");
    if (thinking != nullptr) {
      Check(thinking->get_string("thinking") == "Let me think about this.",
            "thinking 正文原样回传");
      Check(thinking->get_string("signature") == "EqQBCkYIBxgCKkBc+abc/def==",
            "signature 原样回传（原版 :1162-1167）");
    }
    // 思考块必须排在正文之前（content_of 的规范顺序：reasoning -> text -> tool-call）。
    if (content0 != nullptr && content0->is_array() && !content0->array().empty()) {
      Check(content0->array()[0].get_string("type") == "thinking",
            "thinking 块排在 text 块之前");
    }
    // 正文不得混入思考文本。
    const Json* text0 = FirstBlock(*assistants[0], "text");
    Check(text0 != nullptr && text0->get_string("text") == "The answer is 42.",
          "assistant[0] 正文只有可见文本（思考没混进正文）");

    // 无签名的那条：原版降级成 text 块，不发 thinking。
    const Json* content1 = assistants[1]->find("content");
    Check(content1 != nullptr && content1->is_array(), "assistant[1].content 是块数组");
    const Json* thinking1 = FirstBlock(*assistants[1], "thinking");
    Check(thinking1 == nullptr, "无签名的思考不发 thinking 块（原版 :1150-1160 降级）");
    if (content1 != nullptr && content1->is_array() && !content1->array().empty()) {
      const Json& first = content1->array()[0];
      Check(first.get_string("type") == "text" &&
                first.get_string("text") == "Unsigned thought.",
            "无签名的思考降级成 text 块且内容保留");
    }
  }
}

// ---- 场景 7：流式 signature_delta 采集（task-92 断点 1/2）----
//
// 原版 anthropic-messages.js：
//   * 建块 :523-543 —— thinking 块带 thinkingSignature（初值取
//     content_block.signature ?? ""）；
//   * 增量 :599-606 —— content_block_delta 的 signature_delta 把
//     event.delta.signature **累加**进块状态，不推 stream 事件（没有 text）。
//
// 本内核的缺陷形态：流解析把 signature_delta 直接 continue 丢掉
// （改前 anthropic.cc「signature_delta 等与文本无关」那句），于是 LlmDelta 里
// 永远没有签名 —— 上层根本没有采集点，回传必然降级成 text 块。
//
// 本场景用**两片**签名 delta 证明「片段按到达顺序累加」而不是「只取第一片」。
void CaseSignatureStreaming(FakeAnthropic* gw) {
  std::printf("[7] 流式 signature_delta 采集（task-92）\n");
  gw->Reset();

  // 思考块：start(thinking, signature:"") -> thinking_delta x2 -> signature_delta x2
  // -> stop；然后正文块。
  gw->SetScript(FakeAnthropic::MakeScript({
      "message_start {\"type\":\"message_start\",\"message\":{\"id\":\"msg_sig\","
      "\"role\":\"assistant\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":0,"
      "\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,"
      "\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Let me \"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,"
      "\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"think.\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,"
      "\"delta\":{\"type\":\"signature_delta\",\"signature\":\"EqQB_\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":0,"
      "\"delta\":{\"type\":\"signature_delta\",\"signature\":\"tail_xyz==\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":0}",
      "content_block_start {\"type\":\"content_block_start\",\"index\":1,"
      "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
      "content_block_delta {\"type\":\"content_block_delta\",\"index\":1,"
      "\"delta\":{\"type\":\"text_delta\",\"text\":\"The answer is 42.\"}}",
      "content_block_stop {\"type\":\"content_block_stop\",\"index\":1}",
      "message_delta {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},"
      "\"usage\":{\"output_tokens\":9}}",
      "message_stop {\"type\":\"message_stop\"}",
  }));

  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/false);
  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "请求 ok（错误: " + st.message() + "）");

  std::printf("    deltas=%d signature_deltas=%d\n", col.deltas, col.signature_deltas);
  std::printf("    reasoning=[%s]\n", col.reasoning.c_str());
  std::printf("    signature=[%s]\n", col.signature.c_str());
  Check(col.reasoning == "Let me think.", "思考正文两片累加成 \"Let me think.\"");
  Check(col.signature_deltas == 2, "收到 2 片签名 delta（实际 " +
                                       std::to_string(col.signature_deltas) + "）");
  Check(col.signature == "EqQB_tail_xyz==",
        "签名两片按到达顺序累加（原版 :603-604 的 += 语义，实测「" + col.signature + "」）");
  // 签名绝不能混进正文（正文是可见回复）。
  Check(col.text == "The answer is 42.", "正文里没有签名/思考文本（实测「" + col.text + "」）");
  gw->ClearScript();
}

// ---- 场景 8：一次性响应的 thinking.signature（task-92 断点 3）----
//
// 原版建块处 :523-543 的 thinkingSignature 取 content_block.signature；非流式响应
// （本内核自有的降级路径）里签名与正文在**同一个块**上，不取它就只剩无签名块。
void CaseSignatureNonStreaming(FakeAnthropic* gw) {
  std::printf("[8] 一次性响应 thinking.signature 采集（task-92）\n");
  gw->Reset();

  // 非流式：FakeAnthropic 只会写 SSE，所以这里用一个「单帧 SSE」也不行 ——
  // 直接走 AnthropicClient 的非流式分支需要 application/json 响应。
  // 本场景改由 NonStreamAnthropic 子类化的网关提供（见下面 Rationale）。
  gw->SetNonStreamBody(
      "{\"id\":\"msg_ns\",\"type\":\"message\",\"role\":\"assistant\","
      "\"content\":[{\"type\":\"thinking\",\"thinking\":\"Hmm.\","
      "\"signature\":\"SigFromNonStream==\"},"
      "{\"type\":\"text\",\"text\":\"Done.\"}],"
      "\"usage\":{\"input_tokens\":3,\"output_tokens\":4}}");

  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/false);
  req.stream = false;
  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "非流式请求 ok（错误: " + st.message() + "）");
  std::printf("    reasoning=[%s] signature=[%s] text=[%s]\n", col.reasoning.c_str(),
              col.signature.c_str(), col.text.c_str());
  Check(col.reasoning == "Hmm.", "非流式思考正文被采集");
  Check(col.signature == "SigFromNonStream==",
        "非流式 thinking.signature 被采集（原版 :523-543，实测「" + col.signature + "」）");
  Check(col.text == "Done.", "非流式正文不受影响");
  gw->ClearNonStreamBody();
}

// ---- 场景 4：无工具时不发 tools 字段 ----
void CaseNoTools(FakeAnthropic* gw) {
  std::printf("[4] 无工具时请求体不含 tools（对照组）\n");
  gw->Reset();
  LlmRequest req = MakeRequest(gw->port(), /*with_tools=*/false);
  dsh::AnthropicClient client;
  Collector col;
  const Status st =
      client.Stream(req, [&col](const LlmDelta& d) { return col.OnDelta(d); }, nullptr);
  Check(st.ok(), "请求 ok（错误: " + st.message() + "）");
  Json root;
  Check(Json::Parse(gw->body_at(0), &root).ok(), "请求体是合法 JSON");
  Check(root.find("tools") == nullptr, "没有工具时请求体不含 tools 键");
}

}  // namespace

int main() {
  std::printf("== anthropic 协议工具链探针（D1/D2/D3 + task-65）==\n");
  FakeAnthropic gw;
  if (!gw.Start()) {
    std::printf("假网关启动失败\n");
    return 1;
  }
  CaseRequestTools(&gw);
  CaseToolUseStreaming(&gw);
  CaseHistoryReplay(&gw);
  CaseNoTools(&gw);
  CaseToolError(&gw);
  CaseThinkingReplay(&gw);
  CaseSignatureStreaming(&gw);
  CaseSignatureNonStreaming(&gw);
  gw.Stop();
  std::printf("== failures: %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
