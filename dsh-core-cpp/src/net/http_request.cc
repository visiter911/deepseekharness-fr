// SPDX-License-Identifier: Apache-2.0
// src/net/http_request.cc —— 出站 HTTP/1.1 一元请求（插件 fetch 的收发内核）。
//
// 这段收发代码与 src/tools/image_gen.cc 里的 IssueRequest / ChunkedReader / URL
// 拆分成对偶：先把公共部分抄到这里复用，**image_gen 自己保持不变**（它已经在真机上
// 验证过，动它有回归风险）。两份重复的代价是几十行代码，收益是一边的改动不会把
// 「生图」这条已经跑通的行为一起改掉。后续消重的做法：image_gen 的 ParseEndpoint
// 换成这里的 SplitUrlText，IssueRequest 换成这里的 HttpRequestOnce，行为对拍一遍
// （含 4xx/5xx、chunked、超时三种）之后再删老代码。
//
// 与 image_gen 那一段的差别见头文件；实现上补了三件那边不需要的事：
//   1) 重定向：最多 5 跳，301/302/303 退化为 GET（丢请求体），307/308 保留；
//   2) 截断而非报错：响应体超过上限时留前 max_response_bytes 字节并置 truncated；
//   3) 看门狗：net 的 ReadSome 内部 poll 超时后会自己重试，所以必须有一个外部
//      线程在墙钟到点时 Close() 掉连接，否则一条对端不说话的连接会永远挂着。

#include "dsh/net/http_request.h"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/core/net.h"

namespace dsh::net {
namespace {

/// 默认与硬上限（端点在 engine.cc 里再收一次口，这里是最后一道）。
constexpr int kDefaultTimeoutMs = 60000;
constexpr int kMaxTimeoutMs = 120000;
constexpr std::size_t kDefaultMaxResponseBytes = 8u * 1024u * 1024u;
constexpr std::size_t kMaxResponseBytes = 8u * 1024u * 1024u;
/// 重定向上限（fetch 的默认是 20，这里取 5：内核里跟太多跳没有收益）。
constexpr int kMaxRedirects = 5;
/// 一次读的大小。
constexpr std::size_t kReadBufBytes = 8192;

std::int64_t MonotonicMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string LowerText(std::string_view text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

std::string UpperText(std::string_view text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
  }
  return out;
}

std::string TrimText(std::string_view text) {
  std::size_t begin = 0;
  while (begin < text.size() && (text[begin] == ' ' || text[begin] == '\t' ||
                                 text[begin] == '\r' || text[begin] == '\n')) {
    ++begin;
  }
  std::size_t end = text.size();
  while (end > begin && (text[end - 1] == ' ' || text[end - 1] == '\t' ||
                         text[end - 1] == '\r' || text[end - 1] == '\n')) {
    --end;
  }
  return std::string(text.substr(begin, end - begin));
}

/// 拆分后的 URL。
struct SplitUrl {
  std::string scheme;  ///< 小写，"http" / "https"
  std::string host;    ///< IPv6 字面量不带方括号
  std::uint16_t port = 0;
  std::string target;  ///< 请求行里的路径 + 查询串，至少是 "/"
  bool tls = false;
};

/// 拆 URL。失败时 error 是人读的一句话（调用方原样带进 error_out）。
bool SplitUrlText(const std::string& url, SplitUrl* out, std::string* error) {
  const std::size_t sep = url.find("://");
  if (sep == std::string::npos) {
    if (error != nullptr) *error = "URL 需要以 http:// 或 https:// 开头，当前是 \"" + url + "\"";
    return false;
  }
  const std::string scheme = LowerText(std::string_view(url).substr(0, sep));
  if (scheme != "http" && scheme != "https") {
    if (error != nullptr) {
      *error = "不支持的协议 " + scheme + "（fetch 只允许 http 或 https）";
    }
    return false;
  }
  std::string rest = url.substr(sep + 3);
  // 去掉 fragment（HTTP 里不发给对端）。
  const std::size_t hash = rest.find('#');
  if (hash != std::string::npos) rest = rest.substr(0, hash);
  if (rest.empty()) {
    if (error != nullptr) *error = "URL 缺少主机名";
    return false;
  }
  const std::size_t slash = rest.find('/');
  const std::size_t qmark = rest.find('?');
  std::size_t host_end = rest.size();
  if (slash != std::string::npos) host_end = std::min(host_end, slash);
  if (qmark != std::string::npos) host_end = std::min(host_end, qmark);
  const std::string hostport = rest.substr(0, host_end);
  std::string target = rest.substr(host_end);
  if (target.empty()) {
    target = "/";
  } else if (target.front() != '/') {
    target = "/" + target;  // "http://host?q=1" 这种写法
  }
  if (hostport.empty()) {
    if (error != nullptr) *error = "URL 缺少主机名";
    return false;
  }

  std::string host;
  std::string port_text;
  if (hostport.front() == '[') {
    const std::size_t close = hostport.find(']');
    if (close == std::string::npos) {
      if (error != nullptr) *error = "URL 的 IPv6 缺少 ]";
      return false;
    }
    host = hostport.substr(1, close - 1);
    if (close + 1 < hostport.size()) {
      if (hostport[close + 1] != ':') {
        if (error != nullptr) *error = "URL 端口格式错误";
        return false;
      }
      port_text = hostport.substr(close + 2);
    }
  } else {
    const std::size_t colon = hostport.rfind(':');
    if (colon == std::string::npos) {
      host = hostport;
    } else {
      host = hostport.substr(0, colon);
      port_text = hostport.substr(colon + 1);
    }
  }
  if (host.empty()) {
    if (error != nullptr) *error = "URL 缺少主机名";
    return false;
  }

  SplitUrl parts;
  parts.scheme = scheme;
  parts.host = std::move(host);
  parts.tls = (scheme == "https");
  parts.target = std::move(target);
  if (port_text.empty()) {
    parts.port = parts.tls ? 443 : 80;
  } else {
    std::uint32_t value = 0;
    for (const char c : port_text) {
      if (c < '0' || c > '9') {
        if (error != nullptr) *error = "URL 端口不是数字: " + port_text;
        return false;
      }
      value = value * 10 + static_cast<std::uint32_t>(c - '0');
      if (value > 65535) {
        if (error != nullptr) *error = "URL 端口越界: " + port_text;
        return false;
      }
    }
    if (value == 0) {
      if (error != nullptr) *error = "URL 端口非法: " + port_text;
      return false;
    }
    parts.port = static_cast<std::uint16_t>(value);
  }
  *out = std::move(parts);
  return true;
}

/// 把 base 与一个 Location 头拼成绝对 URL（绝对地址原样，/ 开头与相对路径按 base 拼）。
bool ResolveLocation(const SplitUrl& base, const std::string& location, std::string* out,
                     std::string* error) {
  const std::string trimmed = TrimText(location);
  if (trimmed.empty()) {
    if (error != nullptr) *error = "重定向响应没有 Location 头";
    return false;
  }
  if (trimmed.find("://") != std::string::npos) {
    *out = trimmed;
    return true;
  }
  const std::string origin = base.scheme + "://" + base.host +
                             ((base.port == (base.tls ? 443 : 80))
                                  ? std::string()
                                  : (":" + std::to_string(base.port)));
  if (!trimmed.empty() && trimmed.front() == '/') {
    *out = origin + trimmed;
    return true;
  }
  // 相对地址（"../x" / "x/y"）：按 RFC 3986 的简化规则，把 base 的目录部分换掉。
  std::string dir = base.target;
  const std::size_t slash = dir.rfind('/');
  dir = (slash == std::string::npos) ? std::string("/") : dir.substr(0, slash + 1);
  *out = origin + dir + trimmed;
  return true;
}

/// chunked 传输的增量解码器（与 image_gen 的那份同一算法，语义一致）。
class ChunkedReader {
 public:
  void Feed(const char* p, std::size_t n, std::string* out) {
    std::size_t i = 0;
    while (i < n && !done_ && !failed_) {
      if (need_size_) {
        line_.push_back(p[i]);
        ++i;
        const std::size_t len = line_.size();
        if (len < 2 || line_[len - 2] != '\r' || line_[len - 1] != '\n') continue;
        const std::string text = line_.substr(0, len - 2);
        line_.clear();
        std::size_t end = 0;
        while (end < text.size() && text[end] != ';') ++end;  // 忽略 chunk 扩展
        const std::string hex = TrimText(text.substr(0, end));
        if (hex.empty()) {
          failed_ = true;
          return;
        }
        std::size_t size = 0;
        for (const char h : hex) {
          int digit = -1;
          if (h >= '0' && h <= '9') digit = h - '0';
          else if (h >= 'a' && h <= 'f') digit = h - 'a' + 10;
          else if (h >= 'A' && h <= 'F') digit = h - 'A' + 10;
          else {
            failed_ = true;
            return;
          }
          size = size * 16 + static_cast<std::size_t>(digit);
          if (size > kMaxResponseBytes) {
            // 单个 chunk 就超过总上限：这不是「格式错误」，而是「响应太大」。
            // 交给调用方按截断处理（truncated=true），不要报成解析失败。
            overflow_ = true;
            return;
          }
        }
        if (size == 0) {
          done_ = true;  // 终止块；trailer 不关心
          return;
        }
        remaining_ = size;
        need_size_ = false;
        continue;
      }
      if (remaining_ > 0) {
        const std::size_t avail = n - i;
        const std::size_t take = (avail < remaining_) ? avail : remaining_;
        out->append(p + i, take);
        i += take;
        remaining_ -= take;
        if (remaining_ == 0) skip_crlf_ = true;
        continue;
      }
      if (skip_crlf_) {
        if (p[i] == '\r') {
          ++i;
          continue;
        }
        if (p[i] == '\n') {
          ++i;
          skip_crlf_ = false;
          need_size_ = true;
          continue;
        }
        failed_ = true;
        return;
      }
      failed_ = true;
    }
  }

  bool done() const noexcept { return done_; }
  bool failed() const noexcept { return failed_; }
  bool overflow() const noexcept { return overflow_; }

 private:
  bool overflow_ = false;
  bool need_size_ = true;
  bool skip_crlf_ = false;
  bool done_ = false;
  bool failed_ = false;
  std::size_t remaining_ = 0;
  std::string line_;
};

/// 解析响应头（状态码 + 每条 header，名转小写、取值去首尾空白）。
void ParseHead(const std::string& head_text, HttpResponseData* out) {
  std::size_t pos = 0;
  bool first = true;
  for (;;) {
    const std::size_t nl = head_text.find("\r\n", pos);
    const std::size_t end = (nl == std::string::npos) ? head_text.size() : nl;
    const std::string line = TrimText(head_text.substr(pos, end - pos));
    if (first) {
      first = false;
      if (line.rfind("HTTP/", 0) == 0) {
        const std::size_t sp = line.find(' ');
        if (sp != std::string::npos) out->status = std::atoi(line.c_str() + sp + 1);
      }
    } else if (!line.empty()) {
      const std::size_t colon = line.find(':');
      if (colon != std::string::npos) {
        out->headers.emplace_back(LowerText(line.substr(0, colon)),
                                  TrimText(line.substr(colon + 1)));
      }
    }
    if (nl == std::string::npos) break;
    pos = nl + 2;
  }
}

/// 请求方法是否带请求体（GET/HEAD 之外的都带）。
bool MethodHasBody(const std::string& method) { return method != "GET" && method != "HEAD"; }

/// 看门狗：墙钟到点就 Close 掉连接，并记下「这次读是被它掐断的」。
///
/// 为什么要多线程：net 的 Connection::ReadSome 内部 poll 超时会自己重试（见
/// net_posix.cc 的 PosixConnection::ReadSome），所以「对端不说话」这条路径无法
/// 靠 ReadSome 自己结束；只有 Close() 才能把它唤醒（Close 先 shutdown 再 close）。
/// 生命周期：watchdog 只持有 Connection 指针，主线程在 Stop()（内含 join）之前
/// 保证连接还活着。
class ReadWatchdog {
 public:
  ReadWatchdog(Connection* conn, std::int64_t deadline_ms)
      : conn_(conn), deadline_(deadline_ms) {
    worker_ = std::thread([this] {
      std::unique_lock<std::mutex> lock(mu_);
      while (!stop_) {
        const std::int64_t now = MonotonicMs();
        if (now >= deadline_) {
          armed_ = true;
          if (conn_ != nullptr) conn_->Close();
          return;
        }
        const std::int64_t wait = std::min<std::int64_t>(deadline_ - now, 200);
        cv_.wait_for(lock, std::chrono::milliseconds(wait), [this] { return stop_; });
      }
    });
  }

  ~ReadWatchdog() { Stop(); }

  /// 主线程收工：停掉看门狗并 join。@returns true 表示它确实掐断过连接（超时）。
  bool Stop() {
    {
      std::lock_guard<std::mutex> lock(mu_);
      stop_ = true;
    }
    cv_.notify_all();
    if (worker_.joinable()) worker_.join();
    return armed_;
  }

 private:
  Connection* conn_ = nullptr;
  std::int64_t deadline_ = 0;
  std::mutex mu_;
  std::condition_variable cv_;
  bool stop_ = false;
  bool armed_ = false;
  std::thread worker_;
};

/// 发一次请求并收完整响应（不跟随重定向）。
///
/// @param timeout_ms 整轮墙钟上限（含连接）。
/// @param max_bytes 响应体上限（超过截断并置 truncated）。
Status HttpRequestOnce(const std::string& url, const std::string& method,
                       const std::vector<std::pair<std::string, std::string>>& headers,
                       const std::string& body, int timeout_ms, std::size_t max_bytes,
                       HttpResponseData* out) {
  SplitUrl parts;
  std::string why;
  if (!SplitUrlText(url, &parts, &why)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, why);
  }
  *out = HttpResponseData();
  out->final_url = url;

  const std::string upper_method =
      UpperText(TrimText(method).empty() ? std::string("GET") : TrimText(method));

  ConnectOptions opts;
  opts.host = parts.host;
  opts.port = parts.port;
  opts.timeout_ms = timeout_ms;
  opts.tls = parts.tls;
  if (parts.tls) opts.tls_server_name = parts.host;

  std::unique_ptr<Connection> conn;
  Status st = Connect(opts, &conn);
  if (!st.ok() || conn == nullptr) {
    // 带协议前缀，调用方（插件作者）一眼能看出这是 https 还是明文出的问题：
    // https 的失败里已经带 TLS 握手/证书原因（net_cl 那一层给的人话），这里不重写。
    const std::string scheme = parts.tls ? "https" : "http";
    const std::string detail = st.ok() ? std::string("连接未返回句柄") : st.message();
    return Status::Error(ErrorCode::kTransport,
                         scheme + " 连接 " + parts.host + ":" + std::to_string(parts.port) +
                             " 失败: " + detail);
  }
  struct Closer {
    Connection* c;
    ~Closer() { c->Close(); }
  } closer{conn.get()};

  // ---- 请求报文 ----
  std::string host_header = parts.host;
  if (parts.port != (parts.tls ? 443 : 80)) {
    host_header += ":" + std::to_string(parts.port);
  }
  bool caller_set_host = false;
  for (const auto& kv : headers) {
    if (LowerText(kv.first) == "host") caller_set_host = true;
  }
  std::string wire;
  wire.reserve(body.size() + 512);
  wire += upper_method + " " + parts.target + " HTTP/1.1\r\n";
  if (!caller_set_host) wire += "Host: " + host_header + "\r\n";
  for (const auto& kv : headers) {
    // 头里混进 CR/LF 会变成头注入：值一律折成单行（调用方给了换行就是它的 bug，
    // 这里替它折起来，同时保证报文不会被拆开）。
    std::string value = kv.second;
    for (char& c : value) {
      if (c == '\r' || c == '\n') c = ' ';
    }
    wire += kv.first + ": " + value + "\r\n";
  }
  if (MethodHasBody(upper_method)) {
    wire += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  }
  wire += "Connection: close\r\n\r\n";
  if (MethodHasBody(upper_method) && !body.empty()) wire += body;

  st = conn->WriteAll(wire.data(), wire.size());
  if (!st.ok()) {
    return Status::Error(ErrorCode::kTransport, "写请求失败: " + st.message());
  }

  // ---- 收响应（看门狗兜住墙钟）----
  // 看门狗的墙钟从「请求已写完」开始算。连接阶段另有 ConnectOptions::timeout_ms
  // 兜底，所以最坏情况是 2×timeout_ms —— 端点在 engine.cc 里已把上限收到 120 s。
  ReadWatchdog watchdog(conn.get(), MonotonicMs() + static_cast<std::int64_t>(timeout_ms));
  std::string raw;
  std::size_t head_end = std::string::npos;
  long long content_length = -1;
  bool chunked = false;
  std::size_t chunked_consumed = 0;
  ChunkedReader chunked_reader;
  std::string chunked_body;
  bool truncated = false;
  bool timed_out = false;
  char buf[kReadBufBytes];
  for (;;) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      timed_out = watchdog.Stop();
      if (timed_out && head_end == std::string::npos) {
        return Status::Error(ErrorCode::kTransport,
                             "超过 " + std::to_string(timeout_ms / 1000) + " 秒没有返回");
      }
      if (timed_out) break;  // 已经收到头：按已收到的部分收尾
      return Status::Error(ErrorCode::kTransport, "读响应失败: " + st.message());
    }
    if (got == 0) break;  // 对端关闭：Connection: close 下的正常收尾
    raw.append(buf, got);
    if (head_end == std::string::npos) {
      head_end = raw.find("\r\n\r\n");
      if (head_end != std::string::npos) {
        ParseHead(raw.substr(0, head_end), out);
        const std::string len_text = out->Header("content-length");
        if (!len_text.empty() && len_text[0] >= '0' && len_text[0] <= '9') {
          content_length = std::atoll(len_text.c_str());
        }
        const std::string te = LowerText(out->Header("transfer-encoding"));
        chunked = te.find("chunked") != std::string::npos;
      } else if (raw.size() > 64u * 1024u) {
        // 头本身不该有这么长：超过就说明对端不是 HTTP 服务（或拿正文当响应头）。
        watchdog.Stop();
        return Status::Error(ErrorCode::kParse, "响应头超过 64 KiB（对端不是 HTTP 服务？）");
      }
    }
    if (head_end != std::string::npos) {
      const std::size_t body_start = head_end + 4;
      const std::size_t body_got = raw.size() - body_start;
      if (chunked) {
        if (body_got > chunked_consumed) {
          chunked_reader.Feed(raw.data() + body_start + chunked_consumed,
                              body_got - chunked_consumed, &chunked_body);
          chunked_consumed = body_got;
        }
        if (chunked_reader.failed()) {
          watchdog.Stop();
          return Status::Error(ErrorCode::kParse, "chunked 响应格式错误");
        }
        if (chunked_reader.overflow()) {
          truncated = true;  // 单个 chunk 就超过上限：按截断处理（不是解析失败）
          break;
        }
        if (chunked_body.size() > max_bytes) {
          chunked_body.resize(max_bytes);
          truncated = true;
        }
        if (chunked_reader.done() || truncated) break;
      } else if (content_length >= 0) {
        // 预算已经用完就不必再读对端剩下的字节（大文件场景下这是几十 MiB 的读）。
        if (body_got > max_bytes) {
          truncated = true;
          break;
        }
        if (static_cast<long long>(body_got) >= content_length) break;
      } else if (body_got > max_bytes) {
        // 既没有 Content-Length 也没有 chunked：只能读到对端关闭，这里自己封顶。
        truncated = true;
        break;
      }
    }
  }
  if (!timed_out) timed_out = watchdog.Stop();
  if (head_end == std::string::npos) {
    if (timed_out) {
      return Status::Error(ErrorCode::kTransport,
                           "超过 " + std::to_string(timeout_ms / 1000) + " 秒没有返回");
    }
    return Status::Error(ErrorCode::kParse, "响应没有完整的头（对端不是 HTTP 服务？）");
  }

  const std::size_t body_start = head_end + 4;
  if (chunked) {
    out->body = std::move(chunked_body);
  } else if (content_length >= 0) {
    const std::size_t available = raw.size() - body_start;
    const std::size_t take = (static_cast<long long>(available) < content_length)
                                 ? available
                                 : static_cast<std::size_t>(content_length);
    out->body = raw.substr(body_start, take);
  } else {
    out->body = raw.substr(body_start);
  }
  if (out->body.size() > max_bytes) {
    out->body.resize(max_bytes);
    truncated = true;
  }
  out->truncated = truncated;
  return Status();
}

}  // namespace

std::string HttpResponseData::Header(const std::string& name) const {
  const std::string want = LowerText(name);
  for (const auto& kv : headers) {
    if (kv.first == want) return kv.second;
  }
  return std::string();
}

Status HttpRequest(const HttpRequestOptions& options, HttpResponseData* out,
                   std::string* error_out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "HttpRequest: out is null");
  }
  *out = HttpResponseData();
  auto fail = [error_out](Status st) -> Status {
    if (error_out != nullptr) *error_out = st.message();
    return st;
  };

  if (TrimText(options.url).empty()) {
    return fail(Status::Error(ErrorCode::kArgumentsInvalid, "URL 不能为空"));
  }
  int timeout = options.timeout_ms > 0 ? options.timeout_ms : kDefaultTimeoutMs;
  if (timeout > kMaxTimeoutMs) timeout = kMaxTimeoutMs;
  std::size_t max_bytes =
      options.max_response_bytes > 0 ? static_cast<std::size_t>(options.max_response_bytes)
                                     : kDefaultMaxResponseBytes;
  if (max_bytes > kMaxResponseBytes) max_bytes = kMaxResponseBytes;

  const std::string trimmed_method = TrimText(options.method);
  std::string current_method = UpperText(trimmed_method.empty() ? "GET" : trimmed_method);
  std::string current_url = TrimText(options.url);
  std::string current_body = options.body;
  std::vector<std::pair<std::string, std::string>> current_headers = options.headers;

  for (int hop = 0; hop <= kMaxRedirects; ++hop) {
    HttpResponseData one;
    Status st = HttpRequestOnce(current_url, current_method, current_headers, current_body,
                                timeout, max_bytes, &one);
    if (!st.ok()) return fail(st);
    const int status = one.status;
    const bool is_redirect =
        (status == 301 || status == 302 || status == 303 || status == 307 || status == 308);
    if (!is_redirect) {
      one.final_url = current_url;
      *out = std::move(one);
      return Status();
    }
    if (hop == kMaxRedirects) {
      return fail(Status::Error(ErrorCode::kTransport,
                                "重定向超过 " + std::to_string(kMaxRedirects) + " 次（最后到 " +
                                    current_url + "）"));
    }
    SplitUrl base;
    std::string split_error;
    if (!SplitUrlText(current_url, &base, &split_error)) {
      return fail(Status::Error(ErrorCode::kArgumentsInvalid, split_error));
    }
    std::string next_url;
    std::string resolve_error;
    if (!ResolveLocation(base, one.Header("location"), &next_url, &resolve_error)) {
      return fail(Status::Error(ErrorCode::kTransport, resolve_error));
    }
    // 303 一律退化为 GET；301/302 在非 GET/HEAD 时也退化（浏览器语义）；
    // 307/308 保留方法与请求体。
    if (status == 303 || ((status == 301 || status == 302) && current_method != "GET" &&
                          current_method != "HEAD")) {
      current_method = "GET";
      current_body.clear();
      // 换方法后原来的 Content-Type/Content-Length 不再成立，去掉它们。
      std::vector<std::pair<std::string, std::string>> kept;
      for (const auto& kv : current_headers) {
        const std::string lower = LowerText(kv.first);
        if (lower == "content-type" || lower == "content-length") continue;
        kept.push_back(kv);
      }
      current_headers = std::move(kept);
    }
    current_url = std::move(next_url);
  }
  return fail(Status::Error(ErrorCode::kTransport, "重定向次数过多"));
}

}  // namespace dsh::net
