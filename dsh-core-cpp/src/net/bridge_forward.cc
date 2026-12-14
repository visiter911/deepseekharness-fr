// SPDX-License-Identifier: Apache-2.0
// src/net/bridge_forward.cc —— 一元转发：手机内核 -> 电脑 LAN bridge。
//
// 报文与错误口径都以 notes/LAN-BRIDGE-WIRE.md §3 为准。这里手写 HTTP/1.1
// 而不是复用 llm/ 的客户端：llm 那套带 SSE 流式解析与 provider 语义，而桥接
// 只有「一次 POST 一个 JSON」，硬套过去等于把两套协议耦在一起。
// 与 src/llm/anthropic.cc 的 BuildRequestHead 写法保持一致（头逐行拼、
// Connection: close、body 紧随空行）。
#include "dsh/net/bridge_forward.h"

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdlib>
#include <map>
#include <memory>
#include <string>
#include <thread>
#include <utility>

#include "dsh/core/json.h"
#include "dsh/core/net.h"

namespace dsh {
namespace net {
namespace {

constexpr char kRpcPath[] = "/bridge/rpc";
/// 响应体上限：一元调用的返回值不该有兆级体积，超过就当协议错处理，
/// 免得一条坏连接把手机内存吃光。
constexpr std::size_t kMaxResponseBytes = 8u * 1024u * 1024u;

std::int64_t MonotonicMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

/// 阻塞读的墙钟超时（与 ws_client.cc 同一理由与同一实现思路）：
/// Connection::ReadSome 没有超时参数、且内部 poll 超时后会自己重试，
/// 所以「到点返回」只能由另一条线程 shutdown 连接来唤醒。
class DeadlineGuard final {
 public:
  DeadlineGuard(Connection* conn, int timeout_ms) : conn_(conn), timeout_ms_(timeout_ms) {
    if (conn_ == nullptr || timeout_ms_ <= 0) return;
    started_ = MonotonicMs();
    thread_ = std::thread([this]() {
      const std::int64_t deadline = MonotonicMs() + timeout_ms_;
      while (!done_.load(std::memory_order_acquire)) {
        if (MonotonicMs() >= deadline) {
          fired_.store(true, std::memory_order_release);
          conn_->Close();
          return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
    });
  }

  ~DeadlineGuard() {
    done_.store(true, std::memory_order_release);
    if (thread_.joinable()) thread_.join();
  }

  DeadlineGuard(const DeadlineGuard&) = delete;
  DeadlineGuard& operator=(const DeadlineGuard&) = delete;

  bool fired() const noexcept { return fired_.load(std::memory_order_acquire); }
  std::int64_t elapsed_ms() const noexcept {
    return timeout_ms_ <= 0 ? 0 : MonotonicMs() - started_;
  }

 private:
  Connection* conn_ = nullptr;
  int timeout_ms_ = 0;
  std::int64_t started_ = 0;
  std::atomic<bool> done_{false};
  std::atomic<bool> fired_{false};
  std::thread thread_;
};

std::string TrimOws(std::string_view s) {
  std::size_t begin = 0;
  while (begin < s.size() && (s[begin] == ' ' || s[begin] == '\t')) ++begin;
  std::size_t end = s.size();
  while (end > begin && (s[end - 1] == ' ' || s[end - 1] == '\t')) --end;
  return std::string(s.substr(begin, end - begin));
}

/// 错误对象 -> JSON 文本（error_out 的形状固定为 {"code","message"}）。
std::string ErrorJson(const std::string& code, const std::string& message) {
  JsonObject object;
  object.emplace_back("code", Json(code));
  object.emplace_back("message", Json(message));
  return Json(JsonObject(std::move(object))).dump();
}

/// 拆 "HTTP/1.1 200 OK" 里的状态码。
int ParseStatusLine(const std::string& line) {
  if (line.rfind("HTTP/", 0) != 0) return 0;
  const std::size_t sp = line.find(' ');
  if (sp == std::string::npos) return 0;
  return std::atoi(line.c_str() + sp + 1);
}

/// 从 401/403 响应体里取桥接给的 error 文本（形如 {"ok":false,"error":"unauthenticated"}），
/// 取不到就原样截断返回，别把原始字节丢掉——报错里带实测响应最有价值。
std::string ExtractErrorText(const std::string& body) {
  Json parsed;
  if (Json::Parse(body, &parsed).ok()) {
    const Json* error = parsed.find("error");
    if (error != nullptr) {
      if (error->is_string()) return error->as_string();
      if (error->is_object()) {
        const std::string code = error->get_string("code");
        const std::string message = error->get_string("message");
        if (!code.empty() || !message.empty()) {
          std::string out = code;
          if (!code.empty() && !message.empty()) out += ": ";
          out += message;
          return out;
        }
        return error->dump();
      }
    }
  }
  return body.size() > 512 ? body.substr(0, 512) : body;
}

}  // namespace

std::string BuildBridgeRpcBody(const std::string& rpc_id, const std::string& remote_endpoint,
                               const std::string& args_json, Status* out_status) {
  if (out_status != nullptr) *out_status = Status();
  Json args;
  Status parsed = Json::Parse(args_json.empty() ? std::string("{}") : args_json, &args);
  if (!parsed.ok()) {
    if (out_status != nullptr) {
      *out_status = Status::Error(ErrorCode::kArgumentsInvalid,
                                  "bridge: args 不是合法 JSON: " + parsed.message());
    }
    return std::string();
  }
  if (!args.is_object()) {
    if (out_status != nullptr) {
      *out_status = Status::Error(ErrorCode::kArgumentsInvalid, "bridge: args 必须是 JSON 对象");
    }
    return std::string();
  }
  Json body(JsonObject{});
  body["rpcId"] = Json(rpc_id);
  body["endpoint"] = Json(remote_endpoint);
  body["args"] = std::move(args);
  return body.dump();
}

Status BridgeInvoke(const BridgeEndpoint& endpoint, const std::string& rpc_id,
                    const std::string& remote_endpoint, const std::string& args_json,
                    std::string* value_json_out, std::string* error_out) {
  if (value_json_out != nullptr) value_json_out->clear();
  if (error_out != nullptr) error_out->clear();

  if (endpoint.host.empty() || endpoint.port == 0) {
    const std::string why = "bridge: 未配置 host/port（设置 -> bridge）";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kArgumentsInvalid, why);
  }
  if (remote_endpoint.empty()) {
    const std::string why = "bridge: remote endpoint 为空";
    if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
    return Status::Error(ErrorCode::kArgumentsInvalid, why);
  }

  // 头是手工拼的：凭据里混进 CR/LF 会变成头注入，直接拒掉。
  for (const std::string* field : {&endpoint.ticket, &endpoint.device_id}) {
    if (field->find_first_of("\r\n") != std::string::npos) {
      const std::string why = "bridge: ticket/device_id 含换行";
      if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
      return Status::Error(ErrorCode::kArgumentsInvalid, why);
    }
  }

  Status build_status;
  const std::string body = BuildBridgeRpcBody(rpc_id, remote_endpoint, args_json, &build_status);
  if (!build_status.ok()) {
    if (error_out != nullptr) *error_out = ErrorJson("bad-request", build_status.message());
    return build_status;
  }

  ConnectOptions opts;
  opts.host = endpoint.host;
  opts.port = endpoint.port;
  opts.timeout_ms = endpoint.timeout_ms;
  opts.tls = endpoint.tls;
  if (endpoint.tls) {
    opts.tls_server_name =
        endpoint.tls_server_name.empty() ? endpoint.host : endpoint.tls_server_name;
    opts.ca_file = endpoint.ca_file;
  }

  std::unique_ptr<Connection> conn;
  // 写成 ::dsh::Connect 避免与本地同名符号混淆（本文件里没有同名函数，
  // 但 net/ 下两个 TU 保持同一写法，读的人不必逐个确认）。
  Status st = ::dsh::Connect(opts, &conn);
  if (!st.ok()) {
    // TLS 版已带 ssl_err/errno/openssl 三路诊断，原样透给上层。
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", st.message());
    return st;
  }
  if (conn == nullptr) {
    const std::string why = "bridge: Connect 返回空连接";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kTransport, why);
  }

  // ---- 拼请求 ----
  std::string host_header = endpoint.host;
  if (endpoint.port != (endpoint.tls ? 443 : 80)) {
    host_header += ":" + std::to_string(endpoint.port);
  }
  std::string wire;
  wire.reserve(body.size() + 512);
  wire += "POST ";
  wire += kRpcPath;
  wire += " HTTP/1.1\r\n";
  wire += "Host: " + host_header + "\r\n";
  wire += "Content-Type: application/json\r\n";
  wire += "Accept: application/json\r\n";
  // 桥接用 x-bridge-device 找 peer，用 x-bridge-ticket 验签；两者缺一都是 401。
  if (!endpoint.device_id.empty()) wire += "x-bridge-device: " + endpoint.device_id + "\r\n";
  if (!endpoint.ticket.empty()) wire += "x-bridge-ticket: " + endpoint.ticket + "\r\n";
  wire += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  wire += "Connection: close\r\n\r\n";
  wire += body;

  st = conn->WriteAll(wire.data(), wire.size());
  if (!st.ok()) {
    conn->Close();
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", st.message());
    return st;
  }

  // ---- 读整轮响应 ----
  DeadlineGuard guard(conn.get(), endpoint.timeout_ms);
  std::string raw;
  char buf[8192];
  std::size_t head_end = std::string::npos;
  long long content_length = -1;
  bool chunked = false;
  for (;;) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      conn->Close();
      if (error_out != nullptr) *error_out = ErrorJson("bridge-down", st.message());
      return st;
    }
    if (got == 0) break;  // EOF：响应结束（Connection: close 下这是正常收尾）
    raw.append(buf, got);
    if (raw.size() > kMaxResponseBytes) {
      conn->Close();
      const std::string why = "bridge: 响应体过大（>8MiB）";
      if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
      return Status::Error(ErrorCode::kParse, why);
    }
    if (head_end == std::string::npos) {
      head_end = raw.find("\r\n\r\n");
      if (head_end == std::string::npos) continue;
      // 头齐了：按 content-length / chunked 决定「读够了没有」。
      const std::string head_text = raw.substr(0, head_end);
      std::size_t pos = 0;
      std::string status_line;
      while (pos <= head_text.size()) {
        const std::size_t nl = head_text.find("\r\n", pos);
        const std::size_t end = nl == std::string::npos ? head_text.size() : nl;
        const std::string line = head_text.substr(pos, end - pos);
        if (status_line.empty()) {
          status_line = line;
        } else if (!line.empty()) {
          const std::size_t colon = line.find(':');
          if (colon != std::string::npos) {
            std::string name = TrimOws(line.substr(0, colon));
            std::string value = TrimOws(line.substr(colon + 1));
            for (char& c : name) {
              if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
            }
            if (name == "content-length") content_length = std::atoll(value.c_str());
            if (name == "transfer-encoding" && value.find("chunked") != std::string::npos) {
              chunked = true;
            }
          }
        }
        if (nl == std::string::npos) break;
        pos = nl + 2;
      }
    }
    if (head_end != std::string::npos && !chunked && content_length >= 0) {
      const std::size_t have = raw.size() - (head_end + 4);
      if (static_cast<long long>(have) >= content_length) break;
    }
  }
  conn->Close();

  if (guard.fired()) {
    const std::string why =
        "bridge: 读响应超时 (" + std::to_string(guard.elapsed_ms()) + "ms)";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kTransport, why);
  }
  if (head_end == std::string::npos) {
    const std::string why =
        "bridge: 响应没有完整头（对端可能在建连后直接关闭；已收 " +
        std::to_string(raw.size()) + " 字节）";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kParse, why);
  }

  std::string status_text = raw.substr(0, raw.find("\r\n"));
  const int status = ParseStatusLine(status_text);
  const std::string body_text = raw.substr(head_end + 4);
  if (status == 0) {
    const std::string why = "bridge: 响应状态行非法: " + status_text;
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kParse, why);
  }

  // 401/403：桥接的 ticket 或白名单拒绝。业务错误，但仍返回非 ok。
  if (status == 401 || status == 403) {
    const std::string reason = ExtractErrorText(body_text);
    const ErrorCode code =
        status == 401 ? ErrorCode::kUnauthenticated : ErrorCode::kForbidden;
    if (error_out != nullptr) {
      *error_out = ErrorJson(status == 401 ? "unauthenticated" : "forbidden", reason);
    }
    return Status::Error(code, "bridge: HTTP " + std::to_string(status) + " " + reason,
                         body_text.substr(0, 2048));
  }
  if (status != 200) {
    const std::string reason = ExtractErrorText(body_text);
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", reason);
    return Status::Error(ErrorCode::kTransport,
                         "bridge: HTTP " + std::to_string(status) + " " + reason,
                         body_text.substr(0, 2048));
  }

  Json parsed;
  Status parse_status = Json::Parse(body_text, &parsed);
  if (!parse_status.ok()) {
    const std::string why = "bridge: 响应不是 JSON: " + parse_status.message();
    if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
    return Status::Error(ErrorCode::kParse, why, body_text.substr(0, 2048));
  }
  const bool ok = parsed.get_bool("ok", false);
  const Json* error = parsed.find("error");
  if (!ok) {
    // 200 + ok:false：电脑侧原生 RPC 失败（upstream-error），原样取它的 error。
    std::string code = "upstream-error";
    std::string message = "电脑侧 RPC 返回失败";
    if (error != nullptr) {
      if (error->is_object()) {
        const std::string c = error->get_string("code");
        const std::string m = error->get_string("message");
        if (!c.empty()) code = c;
        if (!m.empty()) message = m;
      } else if (error->is_string()) {
        message = error->as_string();
      }
    }
    if (error_out != nullptr) *error_out = ErrorJson(code, message);
    return Status::Error(ErrorCode::kGatewayInternal, "bridge: " + message,
                         body_text.substr(0, 2048));
  }

  const Json* value = parsed.find("value");
  if (value_json_out != nullptr) {
    *value_json_out = value == nullptr ? std::string("null") : value->dump();
  }
  return Status();
}


namespace {

/// /bridge/import 的路径（与 /bridge/rpc 同一条连接骨架，只换这条路径）。
constexpr char kImportPath[] = "/bridge/import";

}  // namespace

Status BridgeImport(const BridgeEndpoint& endpoint, const std::string& log_text,
                    const std::string& cwd, const std::string& session_id,
                    std::int64_t created_at_ms, std::string* session_id_out,
                    int* event_count_out, std::string* error_out) {
  if (session_id_out != nullptr) session_id_out->clear();
  if (event_count_out != nullptr) *event_count_out = 0;
  if (error_out != nullptr) error_out->clear();

  if (endpoint.host.empty() || endpoint.port == 0) {
    const std::string why = "bridge: 未配置 host/port（设置 -> bridge）";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kArgumentsInvalid, why);
  }

  // 头是手工拼的：凭据里混进 CR/LF 会变成头注入，直接拒掉（与 BridgeInvoke 同一道闸）。
  for (const std::string* field : {&endpoint.ticket, &endpoint.device_id}) {
    if (field->find_first_of("\r\n") != std::string::npos) {
      const std::string why = "bridge: ticket/device_id 含换行";
      if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
      return Status::Error(ErrorCode::kArgumentsInvalid, why);
    }
  }

  // ---- 请求体 ----
  //
  // logText 里是一整段 jsonl（每行一个 JSON），必然带引号、反斜杠、换行。
  // 这里**不手拼字符串**：交给 Json 序列化器转义，否则任何一条含引号的
  // 事件都会把请求体切坏，而错误现场只会表现为电脑侧 400 bad-request。
  Json body(JsonObject{});
  body["logText"] = Json(log_text);
  body["cwd"] = Json(cwd);
  if (!session_id.empty()) body["sessionId"] = Json(session_id);
  // createdAt 是毫秒时间戳。<= 0 时干脆不发，让电脑侧用 Date.now() 兜底：
  // 塞一个 0 进去会让导入会话的 header.createdAt 变成 1970 年（真会被排序到最底）。
  // 用 int64 而不是 double 承载：毫秒时间戳约 1.77e12，double 的 dump 会
  // 走科学计数法/丢尾数，电脑侧读到的 createdAt 就不是原来的毫秒值。
  if (created_at_ms > 0) body["createdAt"] = Json(created_at_ms);
  const std::string body_text = body.dump();

  ConnectOptions opts;
  opts.host = endpoint.host;
  opts.port = endpoint.port;
  opts.timeout_ms = endpoint.timeout_ms;
  opts.tls = endpoint.tls;
  if (endpoint.tls) {
    opts.tls_server_name =
        endpoint.tls_server_name.empty() ? endpoint.host : endpoint.tls_server_name;
    opts.ca_file = endpoint.ca_file;
  }

  std::unique_ptr<Connection> conn;
  Status st = ::dsh::Connect(opts, &conn);
  if (!st.ok()) {
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", st.message());
    return st;
  }
  if (conn == nullptr) {
    const std::string why = "bridge: Connect 返回空连接";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kTransport, why);
  }

  // ---- 拼请求 ----
  std::string host_header = endpoint.host;
  if (endpoint.port != (endpoint.tls ? 443 : 80)) {
    host_header += ":" + std::to_string(endpoint.port);
  }
  std::string wire;
  wire.reserve(body_text.size() + 512);
  wire += "POST ";
  wire += kImportPath;
  wire += " HTTP/1.1\r\n";
  wire += "Host: " + host_header + "\r\n";
  wire += "Content-Type: application/json\r\n";
  wire += "Accept: application/json\r\n";
  // 与 /bridge/rpc 同一套凭据头：桥接用 x-bridge-device 找 peer，x-bridge-ticket 验签。
  if (!endpoint.device_id.empty()) wire += "x-bridge-device: " + endpoint.device_id + "\r\n";
  if (!endpoint.ticket.empty()) wire += "x-bridge-ticket: " + endpoint.ticket + "\r\n";
  wire += "Content-Length: " + std::to_string(body_text.size()) + "\r\n";
  wire += "Connection: close\r\n\r\n";
  wire += body_text;

  st = conn->WriteAll(wire.data(), wire.size());
  if (!st.ok()) {
    conn->Close();
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", st.message());
    return st;
  }

  // ---- 读整轮响应（与 BridgeInvoke 同一份实现口径：Connection: close + 块/长度兜底）----
  DeadlineGuard guard(conn.get(), endpoint.timeout_ms);
  std::string raw;
  char buf[8192];
  std::size_t head_end = std::string::npos;
  long long content_length = -1;
  bool chunked = false;
  for (;;) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      conn->Close();
      if (error_out != nullptr) *error_out = ErrorJson("bridge-down", st.message());
      return st;
    }
    if (got == 0) break;
    raw.append(buf, got);
    if (raw.size() > kMaxResponseBytes) {
      conn->Close();
      const std::string why = "bridge: 响应体过大（>8MiB）";
      if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
      return Status::Error(ErrorCode::kParse, why);
    }
    if (head_end == std::string::npos) {
      head_end = raw.find("\r\n\r\n");
      if (head_end == std::string::npos) continue;
      const std::string head_text = raw.substr(0, head_end);
      std::size_t pos = 0;
      while (pos <= head_text.size()) {
        const std::size_t nl = head_text.find("\r\n", pos);
        const std::size_t end = nl == std::string::npos ? head_text.size() : nl;
        const std::string line = head_text.substr(pos, end - pos);
        if (!line.empty()) {
          const std::size_t colon = line.find(':');
          if (colon != std::string::npos) {
            std::string name = TrimOws(line.substr(0, colon));
            std::string value = TrimOws(line.substr(colon + 1));
            for (char& c : name) {
              if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
            }
            if (name == "content-length") content_length = std::atoll(value.c_str());
            if (name == "transfer-encoding" && value.find("chunked") != std::string::npos) {
              chunked = true;
            }
          }
        }
        if (nl == std::string::npos) break;
        pos = nl + 2;
      }
    }
    if (head_end != std::string::npos && !chunked && content_length >= 0) {
      const std::size_t have = raw.size() - (head_end + 4);
      if (static_cast<long long>(have) >= content_length) break;
    }
  }
  conn->Close();

  if (guard.fired()) {
    const std::string why = "bridge: 读响应超时 (" + std::to_string(guard.elapsed_ms()) + "ms)";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kTransport, why);
  }
  if (head_end == std::string::npos) {
    const std::string why =
        "bridge: 响应没有完整头（对端可能在建连后直接关闭；已收 " +
        std::to_string(raw.size()) + " 字节）";
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kParse, why);
  }

  const std::string status_line = raw.substr(0, raw.find("\r\n"));
  const int status = ParseStatusLine(status_line);
  const std::string response_body = raw.substr(head_end + 4);
  if (status == 0) {
    const std::string why = "bridge: 响应状态行非法: " + status_line;
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", why);
    return Status::Error(ErrorCode::kParse, why);
  }

  // 401/403：ticket 无效或设备不在白名单。业务错误但仍返回非 ok（与 BridgeInvoke 同口径）。
  if (status == 401 || status == 403) {
    const std::string reason = ExtractErrorText(response_body);
    const ErrorCode code = status == 401 ? ErrorCode::kUnauthenticated : ErrorCode::kForbidden;
    if (error_out != nullptr) {
      *error_out = ErrorJson(status == 401 ? "unauthenticated" : "forbidden", reason);
    }
    return Status::Error(code, "bridge: HTTP " + std::to_string(status) + " " + reason,
                         response_body.substr(0, 2048));
  }
  if (status != 200) {
    const std::string reason = ExtractErrorText(response_body);
    if (error_out != nullptr) *error_out = ErrorJson("bridge-down", reason);
    return Status::Error(ErrorCode::kTransport,
                         "bridge: HTTP " + std::to_string(status) + " " + reason,
                         response_body.substr(0, 2048));
  }

  Json parsed;
  Status parse_status = Json::Parse(response_body, &parsed);
  if (!parse_status.ok()) {
    const std::string why = "bridge: 响应不是 JSON: " + parse_status.message();
    if (error_out != nullptr) *error_out = ErrorJson("bad-request", why);
    return Status::Error(ErrorCode::kParse, why, response_body.substr(0, 2048));
  }
  const bool ok = parsed.get_bool("ok", false);
  if (!ok) {
    // 200 + ok:false：电脑侧转换/落盘失败，原样取它的 error（online 端给的是
    // {"code":"import-failed","message":"..."}）。
    std::string code = "upstream-error";
    std::string message = "电脑侧 import 返回失败";
    const Json* error = parsed.find("error");
    if (error != nullptr) {
      if (error->is_object()) {
        const std::string c = error->get_string("code");
        const std::string m = error->get_string("message");
        if (!c.empty()) code = c;
        if (!m.empty()) message = m;
      } else if (error->is_string()) {
        message = error->as_string();
      }
    }
    if (error_out != nullptr) *error_out = ErrorJson(code, message);
    return Status::Error(ErrorCode::kGatewayInternal, "bridge: " + message,
                         response_body.substr(0, 2048));
  }

  if (session_id_out != nullptr) *session_id_out = parsed.get_string("sessionId");
  if (event_count_out != nullptr) {
    *event_count_out = static_cast<int>(parsed.get_int64("eventCount", 0));
  }
  return Status();
}

}  // namespace net
}  // namespace dsh
