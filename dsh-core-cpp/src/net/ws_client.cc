// SPDX-License-Identifier: Apache-2.0
// src/net/ws_client.cc —— WsClient 的实现（阻塞、单连接、无事件循环）。
//
// 关键约束（下文对应位置都有注释）：
//   * 握手是「自己拼请求 + 自己读响应头 + 交给 wire/ 校验」：wire/ 只提供客户端
//     握手文本的生成与 101 回执的校验，不提供读 socket；
//   * 读响应头/读帧都必须有墙钟超时。这就是 DeadlineGuard 存在的原因：
//     Connection::ReadSome 的语义是「阻塞到有字节或对端关闭」，内部 poll 超时
//     会自己重试，因此它**永远不会因为「暂时没有数据」而返回**。想让一个阻塞读
//     在到点时返回，只能从另一条线程调 Close()（其实现先 shutdown 唤醒 poll，
//     再 close fd），这正是本文件唯一的线程用法，也是内核 server.cc 停服时
//     已经在用的同一种做法；
//   * 帧读取用 WsFrameParser 增量喂字节，超时映射成 kTransport/"timeout"
//     而不是抛异常、空转或崩。
#include "dsh/net/ws_client.h"

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <string>
#include <thread>
#include <utility>

namespace dsh {
namespace net {
namespace {

/// @returns 单调时钟毫秒数（只用于算时长，不用于打时间戳）。
std::int64_t MonotonicMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

/// 给阻塞读加墙钟超时：到点由看门狗线程 Close 连接，把 poll 唤醒。
///
/// 为什么不是「把 timeout 传给 ReadSome」：Connection 接口没有超时参数，
/// ReadSome 的契约是「阻塞到有字节或 EOF」，内部 poll(1000) 超时后会自己重试。
/// 改接口影响面太大（Windows 版也要同步改），所以选择「到点主动关连接」：
/// shutdown 后 ReadSome 立刻按 EOF 返回（kOk + out_n==0），调用方据此报超时。
///
/// 生命周期：构造即起一条线程，Cancel() 后析构时 join。同一时刻最多一条，
/// 且只被调用线程使用，故无共享状态竞争。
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
          // 唤醒阻塞在 poll/recv 里的读线程：shutdown 先于 close。
          conn_->Close();
          return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
    });
  }

  ~DeadlineGuard() {
    // 先置 done 再 join：线程醒来看到 done 就会自己退出，不会在 join 里等满超时。
    done_.store(true, std::memory_order_release);
    if (thread_.joinable()) thread_.join();
  }

  DeadlineGuard(const DeadlineGuard&) = delete;
  DeadlineGuard& operator=(const DeadlineGuard&) = delete;

  /// @returns 看门狗是否已经关掉了连接（等价于「本次读超时」）。
  bool fired() const noexcept { return fired_.load(std::memory_order_acquire); }

  /// @returns 已耗时毫秒（超时文本里给实测数字用）。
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

/// 101 响应头的行式解析结果（只为喂给 WsVerifyHandshake，不复用 HttpRequestParser：
/// 那是请求方向的解析器，不要为了省几行把方向搞混）。
struct ResponseHead {
  int status = 0;
  std::string reason;
  std::vector<std::pair<std::string, std::string>> headers;

  HttpResponse ToHttpResponse() const {
    HttpResponse out;
    out.status = status;
    out.reason = reason;
    for (const auto& kv : headers) out.SetHeader(kv.first, kv.second);
    return out;
  }
};

std::string TrimOws(std::string_view s) {
  std::size_t begin = 0;
  while (begin < s.size() && (s[begin] == ' ' || s[begin] == '\t')) ++begin;
  std::size_t end = s.size();
  while (end > begin && (s[end - 1] == ' ' || s[end - 1] == '\t')) --end;
  return std::string(s.substr(begin, end - begin));
}

/// 头名/头值不许带 CR/LF：否则一个配置字段就能拼出额外的头（头注入）。
bool HasCrLf(std::string_view s) {
  return s.find_first_of("\r\n") != std::string_view::npos;
}

}  // namespace

WsClient::WsClient(WsClientOptions options) : options_(std::move(options)) {}

WsClient::~WsClient() { Close(); }

bool WsClient::connected() const noexcept { return connected_; }

std::string WsClient::peer() const {
  return conn_ == nullptr ? std::string() : conn_->PeerAddress();
}

Status WsClient::Connect() {
  if (connected_) return Status();

  if (options_.host.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ws: host 为空");
  }
  if (options_.port == 0) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ws: port 为 0");
  }

  // ---- 1. TCP（+TLS）----
  //
  // 这里**不开事件循环**：dsh::Connect 本身是同步的（非阻塞 connect + poll
  // 超时；TLS 握手同理），一次调用就完成建连，代价是调用线程被占住。
  ConnectOptions opts;
  opts.host = options_.host;
  opts.port = options_.port;
  opts.timeout_ms = options_.timeout_ms;
  opts.tls = options_.tls;
  opts.tls_server_name = options_.tls_server_name;
  opts.ca_file = options_.ca_file;
  if (options_.tls && opts.tls_server_name.empty()) opts.tls_server_name = options_.host;

  std::unique_ptr<Connection> conn;
  // 必须写全 ::dsh::Connect：在 WsClient::Connect 成员函数里裸写 Connect 会
  // 先命中同名成员函数（自己），编译期直接报「参数太多」。
  Status st = ::dsh::Connect(opts, &conn);
  if (!st.ok()) return st;  // TLS 版已带 ssl_err/errno/openssl 三路诊断
  if (conn == nullptr) return Status::Error(ErrorCode::kTransport, "ws: Connect 返回空连接");

  // ---- 2. 客户端握手请求 ----
  std::string host_header = options_.host;
  if (options_.port != (options_.tls ? 443 : 80)) {
    host_header += ":" + std::to_string(options_.port);
  }
  std::string key;
  std::string request = WsClientHandshake(host_header, options_.resource, &key);
  // extra_headers 必须排在收尾空行之前：砍掉最后的 CRLF 再追加，再补回。
  const std::size_t tail = request.size() >= 2 ? request.size() - 2 : 0;
  std::string extra;
  for (const auto& kv : options_.extra_headers) {
    if (kv.first.empty() || HasCrLf(kv.first) || HasCrLf(kv.second)) continue;
    extra += kv.first + ": " + kv.second + "\r\n";
  }
  request.insert(tail, extra);

  st = conn->WriteAll(request.data(), request.size());
  if (!st.ok()) {
    conn->Close();
    return st;
  }

  // ---- 3. 读响应头（带墙钟超时）----
  DeadlineGuard guard(conn.get(), options_.timeout_ms);
  std::string raw;
  char buf[2048];
  std::size_t head_end = std::string::npos;
  while (head_end == std::string::npos) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      conn->Close();
      return st;
    }
    if (got == 0) {
      // 对端关了。若已经把完整响应头读进来，就按正常解析走（很多实现
      // 回完 401 立刻 close）；否则才是真的没拿到 101。
      const std::size_t at = raw.find("\r\n\r\n");
      if (at == std::string::npos && !guard.fired()) {
        conn->Close();
        return Status::Error(ErrorCode::kDisconnected,
                             "ws: 握手阶段对端关闭连接（未收到完整响应头）");
      }
      head_end = at == std::string::npos ? raw.size() : at;
      break;
    }
    raw.append(buf, got);
    if (raw.size() > 64 * 1024) {
      conn->Close();
      return Status::Error(ErrorCode::kParse, "ws: 握手响应头过长（>64KiB）");
    }
    head_end = raw.find("\r\n\r\n");
  }
  if (guard.fired()) {
    conn->Close();
    return Status::Error(
        ErrorCode::kTransport,
        "ws: 读握手响应超时 (" + std::to_string(guard.elapsed_ms()) + "ms)");
  }

  ResponseHead head;
  {
    const std::string head_text = raw.substr(0, head_end);
    std::size_t line_start = 0;
    bool first = true;
    while (line_start <= head_text.size()) {
      const std::size_t nl = head_text.find("\r\n", line_start);
      const std::size_t line_end = nl == std::string::npos ? head_text.size() : nl;
      const std::string line = head_text.substr(line_start, line_end - line_start);
      if (first) {
        first = false;
        if (line.rfind("HTTP/", 0) != 0) {
          conn->Close();
          return Status::Error(ErrorCode::kParse, "ws: 响应不是 HTTP: " + line);
        }
        const std::size_t sp1 = line.find(' ');
        if (sp1 == std::string::npos) {
          conn->Close();
          return Status::Error(ErrorCode::kParse, "ws: 状态行缺状态码: " + line);
        }
        head.status = std::atoi(line.c_str() + sp1 + 1);
        const std::size_t sp2 = line.find(' ', sp1 + 1);
        if (sp2 != std::string::npos) head.reason = line.substr(sp2 + 1);
      } else if (!line.empty()) {
        const std::size_t colon = line.find(':');
        if (colon != std::string::npos) {
          head.headers.emplace_back(line.substr(0, colon), TrimOws(line.substr(colon + 1)));
        }
      }
      if (nl == std::string::npos) break;
      line_start = nl + 2;
    }
  }

  // ---- 4. 非 101：把状态码与响应体一起报出去 ----
  //
  // 桥接的 401（ticket 无效）与 403（endpoint 不在白名单）就落在这里。
  // 只报状态码的话上层拿不到 "unauthenticated" 这种可判别的原因。
  if (head.status != 101) {
    std::string body = raw.substr(std::min(raw.size(), head_end + 4));
    std::size_t got = 0;
    if (conn->ReadSome(buf, sizeof(buf), &got).ok() && got > 0) body.append(buf, got);
    conn->Close();
    std::string message = "ws: 握手被拒 HTTP " + std::to_string(head.status);
    if (!head.reason.empty()) message += " " + head.reason;
    if (!body.empty()) message += " 响应体: " + body.substr(0, 512);
    const ErrorCode code = head.status == 401   ? ErrorCode::kUnauthenticated
                          : head.status == 403  ? ErrorCode::kForbidden
                                                : ErrorCode::kTransport;
    return Status::Error(code, message, body.substr(0, 2048));
  }

  // ---- 5. 校验 Sec-WebSocket-Accept ----
  HttpResponse response = head.ToHttpResponse();
  st = WsVerifyHandshake(response, key);
  if (!st.ok()) {
    conn->Close();
    return st;
  }

  // 服务端可能把首帧跟 101 写在同一次发送里：那部分字节已在手里，
  // 必须一起喂给解析器，否则第一帧会「丢」。
  parser_ = std::make_unique<WsFrameParser>();
  const std::size_t rest = head_end + 4;
  if (raw.size() > rest) parser_->Feed(raw.data() + rest, raw.size() - rest);

  conn_ = std::move(conn);
  connected_ = true;
  return Status();
}

Status WsClient::SendText(std::string_view text) {
  if (!connected_ || conn_ == nullptr) {
    return Status::Error(ErrorCode::kDisconnected, "ws: 未连接");
  }
  WsFrame frame;
  frame.fin = true;
  frame.opcode = WsOpcode::kText;
  frame.payload.assign(text);
  // 客户端发往服务端必须掩码（RFC 6455 §5.3）。
  const std::string bytes = WsEncodeFrame(frame, /*mask=*/true);
  const Status st = conn_->WriteAll(bytes.data(), bytes.size());
  if (!st.ok()) {
    Close();
    return st;
  }
  return Status();
}

Status WsClient::SendControlFrame(WsOpcode opcode, std::string_view payload) {
  if (!connected_ || conn_ == nullptr) {
    return Status::Error(ErrorCode::kDisconnected, "ws: 未连接");
  }
  WsFrame frame;
  frame.fin = true;
  frame.opcode = opcode;
  frame.payload.assign(payload);
  const std::string bytes = WsEncodeFrame(frame, /*mask=*/true);
  return conn_->WriteAll(bytes.data(), bytes.size());
}

Status WsClient::RecvText(std::string* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "ws: out 为空");
  out->clear();
  if (!connected_ || conn_ == nullptr || parser_ == nullptr) {
    return Status::Error(ErrorCode::kDisconnected, "ws: 未连接");
  }

  char buf[8192];
  DeadlineGuard guard(conn_.get(), options_.read_timeout_ms);
  for (;;) {
    WsFrame frame;
    bool ready = false;
    Status st = parser_->TryTake(&frame, &ready);
    if (!st.ok()) {
      Close();
      return st;
    }
    if (ready) {
      switch (frame.opcode) {
        case WsOpcode::kPing:
          // 对端存活探测：必须回 pong（payload 原样回传）。
          (void)SendControlFrame(WsOpcode::kPong, frame.payload);
          continue;
        case WsOpcode::kPong:
          continue;
        case WsOpcode::kClose:
          Close();
          return Status::Error(ErrorCode::kDisconnected,
                               frame.payload.empty() ? "ws: 对端关闭连接"
                                                     : "ws: 对端发送 close 帧");
        default:
          // 文本与二进制都按文本交出去：内核这里只跟 JSON 帧打交道。
          *out = std::move(frame.payload);
          return Status();
      }
    }

    std::size_t got = 0;
    st = conn_->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      Close();
      return st;
    }
    if (got == 0) {
      if (guard.fired()) {
        return Status::Error(
            ErrorCode::kTransport,
            "ws: 读帧超时 (" + std::to_string(guard.elapsed_ms()) + "ms)");
      }
      Close();
      return Status::Error(ErrorCode::kDisconnected, "ws: 对端关闭连接（EOF）");
    }
    parser_->Feed(buf, got);
  }
}

void WsClient::Close() {
  if (conn_ != nullptr) {
    if (connected_ && parser_ != nullptr) {
      // 尽力而为：对端已关时这次写会失败，忽略即可（Close 必须幂等）。
      (void)SendControlFrame(WsOpcode::kClose, "\x03\xe8");  // 1000 正常关闭
    }
    conn_->Close();
    conn_.reset();
  }
  parser_.reset();
  connected_ = false;
}

}  // namespace net
}  // namespace dsh
