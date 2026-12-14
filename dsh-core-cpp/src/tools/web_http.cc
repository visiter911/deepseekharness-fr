// SPDX-License-Identifier: Apache-2.0
// src/tools/web_http.cc —— web 工具的出站 HTTP/1.1 一元客户端。
//
// 实现来源与语义（逐条对齐原版）：
//   * 报文风格沿用 src/tools/image_gen.cc 的 IssueRequest：手写请求行 + 头 +
//     Connection: close，按 Content-Length / chunked 收尾，墙钟超时在每次
//     Connection::ReadSome 返回后检查。那条链路已在真机验证过。
//   * URL 校验对齐 dsh-web-fetch-http/src/policy.ts:26-55：只允许 http/https，
//     不允许 URL 里带凭据（username/password），长度上限 2048（policy.ts:13）。
//   * 重定向策略按调用方给：本地抓取只跟随同源（provider.ts:71-105 的
//     isSameOrigin 判定 = scheme+hostname+port 全等，policy.ts:65-67），
//     DeepSeek API 一律不跟（transport.ts:194-206 的 redirect:'error'）。
//   * Content-Length 超过字节上限直接拒（provider.ts:174-181 的
//     WEB_FETCH_TOO_LARGE）；流式超限则截断并置 truncated（provider.ts:186-207）。
//   * charset 解码对齐 policy.ts:97-115（未声明按 UTF-8）。

#include "dsh/tools/web_http.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/net.h"

namespace dsh::tools {
namespace {

/// policy.ts:13 WEB_FETCH_MAX_URL_LENGTH。
constexpr std::size_t kMaxUrlLength = 2048;
/// 单次读缓冲。
constexpr std::size_t kReadBufBytes = 8192;
/// 响应头上限（对端不是 HTTP 服务时的护栏）。
constexpr std::size_t kMaxHeadBytes = 64u * 1024u;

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

/// 拆 URL（对齐 policy.ts:26-55 的规则：只 http/https、不带凭据、限长）。
bool SplitUrlText(const std::string& url, SplitUrl* out, WebHttpFailure* failure) {
  auto fail = [failure](WebHttpFailure kind) {
    if (failure != nullptr) *failure = kind;
    return false;
  };
  if (url.empty() || url.size() > kMaxUrlLength) return fail(WebHttpFailure::kInvalidUrl);
  const std::size_t sep = url.find("://");
  if (sep == std::string::npos) return fail(WebHttpFailure::kInvalidUrl);
  const std::string scheme = LowerText(std::string_view(url).substr(0, sep));
  if (scheme != "http" && scheme != "https") return fail(WebHttpFailure::kInvalidUrl);
  std::string rest = url.substr(sep + 3);
  const std::size_t hash = rest.find('#');
  if (hash != std::string::npos) rest = rest.substr(0, hash);
  if (rest.empty()) return fail(WebHttpFailure::kInvalidUrl);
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
    target = "/" + target;
  }
  if (hostport.empty()) return fail(WebHttpFailure::kInvalidUrl);
  // policy.ts:36-38：URL 里带凭据一律拒（WEB_BLOCKED_URL）。
  if (hostport.find('@') != std::string::npos) return fail(WebHttpFailure::kInvalidUrl);

  std::string host;
  std::string port_text;
  if (hostport.front() == '[') {
    const std::size_t close = hostport.find(']');
    if (close == std::string::npos) return fail(WebHttpFailure::kInvalidUrl);
    host = hostport.substr(1, close - 1);
    if (close + 1 < hostport.size()) {
      if (hostport[close + 1] != ':') return fail(WebHttpFailure::kInvalidUrl);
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
  if (host.empty()) return fail(WebHttpFailure::kInvalidUrl);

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
      if (c < '0' || c > '9') return fail(WebHttpFailure::kInvalidUrl);
      value = value * 10 + static_cast<std::uint32_t>(c - '0');
      if (value > 65535) return fail(WebHttpFailure::kInvalidUrl);
    }
    if (value == 0) return fail(WebHttpFailure::kInvalidUrl);
    parts.port = static_cast<std::uint16_t>(value);
  }
  *out = std::move(parts);
  return true;
}

/// policy.ts:65-67 isSameOrigin：scheme + hostname + port 全等。
bool IsSameOrigin(const SplitUrl& a, const SplitUrl& b) {
  return a.scheme == b.scheme && a.host == b.host && a.port == b.port;
}

std::string OriginOf(const SplitUrl& url) {
  const std::uint16_t default_port = url.tls ? 443 : 80;
  return url.scheme + "://" + url.host +
         (url.port == default_port ? std::string() : ":" + std::to_string(url.port));
}

/// 把 base 与 Location 拼成绝对 URL。
bool ResolveLocation(const SplitUrl& base, const std::string& location, std::string* out) {
  const std::string trimmed = TrimText(location);
  if (trimmed.empty()) return false;
  if (trimmed.find("://") != std::string::npos) {
    *out = trimmed;
    return true;
  }
  const std::string origin = OriginOf(base);
  if (trimmed.front() == '/') {
    *out = origin + trimmed;
    return true;
  }
  std::string dir = base.target;
  const std::size_t slash = dir.rfind('/');
  dir = (slash == std::string::npos) ? std::string("/") : dir.substr(0, slash + 1);
  *out = origin + dir + trimmed;
  return true;
}

/// chunked 增量解码器（与 image_gen.cc 同一算法）。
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
        while (end < text.size() && text[end] != ';') ++end;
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
        }
        if (size == 0) {
          done_ = true;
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

 private:
  bool need_size_ = true;
  bool skip_crlf_ = false;
  bool done_ = false;
  bool failed_ = false;
  std::size_t remaining_ = 0;
  std::string line_;
};

/// 解析响应头（状态行 + 每条 header，名转小写、值去首尾空白）。
void ParseHead(const std::string& head_text, WebHttpResponse* out) {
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

bool IsRedirectStatus(int status) {
  return status == 301 || status == 302 || status == 303 || status == 307 || status == 308;
}

/// 发一次请求（不跟随重定向）。
Status Once(const std::string& url, const std::string& method,
            const std::vector<std::pair<std::string, std::string>>& headers,
            const std::string& body, int timeout_ms, std::size_t max_bytes,
            WebHttpResponse* out, WebHttpFailure* failure) {
  *out = WebHttpResponse();
  out->final_url = url;
  SplitUrl parts;
  if (!SplitUrlText(url, &parts, failure)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "invalid URL: " + url);
  }
  if (failure != nullptr) *failure = WebHttpFailure::kNone;

  std::string upper_method = TrimText(method);
  if (upper_method.empty()) upper_method = "GET";
  for (char& c : upper_method) {
    if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
  }
  const bool has_body = upper_method != "GET" && upper_method != "HEAD";

  ConnectOptions options;
  options.host = parts.host;
  options.port = parts.port;
  options.timeout_ms = timeout_ms;
  options.tls = parts.tls;
  if (parts.tls) options.tls_server_name = parts.host;
  std::unique_ptr<Connection> conn;
  Status st = Connect(options, &conn);
  if (!st.ok() || conn == nullptr) {
    if (failure != nullptr) *failure = WebHttpFailure::kNetwork;
    const std::string scheme = parts.tls ? "https" : "http";
    return Status::Error(ErrorCode::kTransport,
                         scheme + " connect " + parts.host + ":" +
                             std::to_string(parts.port) + " failed: " +
                             (st.ok() ? std::string("no connection") : st.message()));
  }
  struct Closer {
    Connection* c;
    ~Closer() { c->Close(); }
  } closer{conn.get()};

  std::string host_header = parts.host;
  const std::uint16_t default_port = parts.tls ? 443 : 80;
  if (parts.port != default_port) host_header += ":" + std::to_string(parts.port);
  std::string wire;
  wire.reserve(body.size() + 512);
  wire += upper_method + " " + parts.target + " HTTP/1.1\r\n";
  wire += "Host: " + host_header + "\r\n";
  for (const auto& kv : headers) {
    std::string value = kv.second;
    for (char& c : value) {
      if (c == '\r' || c == '\n') c = ' ';
    }
    wire += kv.first + ": " + value + "\r\n";
  }
  if (has_body) wire += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  wire += "Connection: close\r\n\r\n";
  if (has_body && !body.empty()) wire += body;

  st = conn->WriteAll(wire.data(), wire.size());
  if (!st.ok()) {
    if (failure != nullptr) *failure = WebHttpFailure::kNetwork;
    return Status::Error(ErrorCode::kTransport, "write failed: " + st.message());
  }

  const std::int64_t deadline = MonotonicMs() + static_cast<std::int64_t>(timeout_ms);
  std::string raw;
  char buf[kReadBufBytes];
  std::size_t head_end = std::string::npos;
  long long content_length = -1;
  bool chunked = false;
  bool truncated = false;
  std::size_t chunked_consumed = 0;
  ChunkedReader chunked_reader;
  std::string chunked_body;
  for (;;) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      if (MonotonicMs() >= deadline) {
        if (failure != nullptr) *failure = WebHttpFailure::kTimeout;
        return Status::Error(ErrorCode::kTransport, "request timed out");
      }
      if (failure != nullptr) *failure = WebHttpFailure::kNetwork;
      return Status::Error(ErrorCode::kTransport, "read failed: " + st.message());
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
        // provider.ts:174-181：Content-Length 超限直接拒。
        if (content_length > 0 &&
            static_cast<std::size_t>(content_length) > max_bytes) {
          if (failure != nullptr) *failure = WebHttpFailure::kTooLarge;
          return Status::Error(ErrorCode::kTransport, "response too large");
        }
        const std::string transfer_encoding = LowerText(out->Header("transfer-encoding"));
        chunked = transfer_encoding.find("chunked") != std::string::npos;
      } else if (raw.size() > kMaxHeadBytes) {
        if (failure != nullptr) *failure = WebHttpFailure::kParse;
        return Status::Error(ErrorCode::kParse, "response head too large");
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
          if (failure != nullptr) *failure = WebHttpFailure::kParse;
          return Status::Error(ErrorCode::kParse, "malformed chunked response");
        }
        if (chunked_body.size() > max_bytes) {
          chunked_body.resize(max_bytes);
          truncated = true;
        }
        if (chunked_reader.done() || truncated) break;
      } else if (content_length >= 0) {
        if (static_cast<long long>(body_got) >= content_length) break;
      } else if (body_got > max_bytes) {
        truncated = true;
        break;
      }
    }
    if (MonotonicMs() >= deadline) {
      if (failure != nullptr) *failure = WebHttpFailure::kTimeout;
      return Status::Error(ErrorCode::kTransport, "request timed out");
    }
  }

  if (head_end == std::string::npos) {
    if (failure != nullptr) *failure = WebHttpFailure::kParse;
    return Status::Error(ErrorCode::kParse, "incomplete response head");
  }
  const std::size_t body_start = head_end + 4;
  if (chunked) {
    out->body = std::move(chunked_body);
  } else if (content_length >= 0) {
    const std::size_t available = raw.size() - body_start;
    const std::size_t take =
        (static_cast<long long>(available) < content_length)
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

std::string WebHttpResponse::Header(const std::string& name) const {
  const std::string want = LowerText(name);
  for (const auto& kv : headers) {
    if (kv.first == want) return kv.second;
  }
  return std::string();
}

Status WebHttpDo(const WebHttpRequest& request, WebHttpResponse* out,
                 WebHttpFailure* failure) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "WebHttpDo: out is null");
  }
  *out = WebHttpResponse();
  if (failure != nullptr) *failure = WebHttpFailure::kNone;
  const int timeout = request.timeout_ms > 0 ? request.timeout_ms : 30000;
  const std::size_t max_bytes = request.max_response_bytes > 0
                                    ? request.max_response_bytes
                                    : 5u * 1024u * 1024u;
  std::string current_url = TrimText(request.url);
  std::string current_method = request.method;
  std::string current_body = request.body;
  std::vector<std::pair<std::string, std::string>> current_headers = request.headers;
  const int max_redirects = request.max_redirects > 0 ? request.max_redirects : 0;

  for (int hop = 0;; ++hop) {
    WebHttpResponse one;
    const Status st = Once(current_url, current_method, current_headers, current_body, timeout,
                           max_bytes, &one, failure);
    if (!st.ok()) return st;
    if (!IsRedirectStatus(one.status) || max_redirects == 0) {
      one.final_url = current_url;
      *out = std::move(one);
      return Status();
    }
    // provider.ts:73-76：重定向预算在验证下一跳之前就用掉。
    if (hop >= max_redirects) {
      if (failure != nullptr) *failure = WebHttpFailure::kBlockedRedirect;
      return Status::Error(ErrorCode::kTransport, "too many redirects");
    }
    const std::string location = one.Header("location");
    if (location.empty()) {
      if (failure != nullptr) *failure = WebHttpFailure::kBlockedRedirect;
      return Status::Error(ErrorCode::kTransport, "redirect without Location");
    }
    SplitUrl base;
    if (!SplitUrlText(current_url, &base, nullptr)) {
      if (failure != nullptr) *failure = WebHttpFailure::kInvalidUrl;
      return Status::Error(ErrorCode::kArgumentsInvalid, "invalid redirect base URL");
    }
    std::string next_url;
    if (!ResolveLocation(base, location, &next_url)) {
      if (failure != nullptr) *failure = WebHttpFailure::kBlockedRedirect;
      return Status::Error(ErrorCode::kTransport, "invalid redirect Location");
    }
    SplitUrl target;
    if (!SplitUrlText(next_url, &target, nullptr)) {
      if (failure != nullptr) *failure = WebHttpFailure::kInvalidUrl;
      return Status::Error(ErrorCode::kArgumentsInvalid, "invalid redirect target URL");
    }
    // provider.ts:91-96：跨源重定向不自动跟随。
    if (request.same_origin_redirects_only && !IsSameOrigin(target, base)) {
      if (failure != nullptr) *failure = WebHttpFailure::kBlockedRedirect;
      return Status::Error(ErrorCode::kTransport, "cross-origin redirect blocked");
    }
    current_url = std::move(next_url);
  }
}

bool DecodeBodyToUtf8(const std::string& bytes, const std::string& charset, std::string* out) {
  if (out == nullptr) return false;
  const std::string name = LowerText(TrimText(charset));
  if (name.empty() || name == "utf-8" || name == "utf8" || name == "us-ascii" ||
      name == "ascii") {
    *out = bytes;
    return true;
  }
  if (name == "iso-8859-1" || name == "latin1" || name == "iso8859-1" ||
      name == "windows-1252" || name == "cp1252") {
    // 高半区按 latin1 映射（1252 的 0x80-0x9F 是控制区，正文里几乎不出现；
    // 统一按 latin1 解，保证不丢字节也不抛错）。
    std::string text;
    text.reserve(bytes.size() * 2);
    for (const char c : bytes) {
      const auto code = static_cast<unsigned char>(c);
      if (code < 0x80) {
        text.push_back(static_cast<char>(code));
      } else {
        text.push_back(static_cast<char>(0xC0 | (code >> 6)));
        text.push_back(static_cast<char>(0x80 | (code & 0x3F)));
      }
    }
    *out = std::move(text);
    return true;
  }
  if (name == "utf-16le" || name == "utf-16be") {
    const bool little = (name == "utf-16le");
    std::string text;
    for (std::size_t i = 0; i + 1 < bytes.size(); i += 2) {
      const unsigned char lo = static_cast<unsigned char>(bytes[little ? i : i + 1]);
      const unsigned char hi = static_cast<unsigned char>(bytes[little ? i + 1 : i]);
      std::uint32_t code = (static_cast<std::uint32_t>(hi) << 8) | lo;
      if (code >= 0xD800 && code <= 0xDBFF && i + 3 < bytes.size()) {
        const unsigned char lo2 = static_cast<unsigned char>(bytes[little ? i + 2 : i + 3]);
        const unsigned char hi2 = static_cast<unsigned char>(bytes[little ? i + 3 : i + 2]);
        const std::uint32_t low = (static_cast<std::uint32_t>(hi2) << 8) | lo2;
        if (low >= 0xDC00 && low <= 0xDFFF) {
          code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
          i += 2;
        }
      }
      if (code < 0x80) {
        text.push_back(static_cast<char>(code));
      } else if (code < 0x800) {
        text.push_back(static_cast<char>(0xC0 | (code >> 6)));
        text.push_back(static_cast<char>(0x80 | (code & 0x3F)));
      } else if (code < 0x10000) {
        text.push_back(static_cast<char>(0xE0 | (code >> 12)));
        text.push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
        text.push_back(static_cast<char>(0x80 | (code & 0x3F)));
      } else {
        text.push_back(static_cast<char>(0xF0 | (code >> 18)));
        text.push_back(static_cast<char>(0x80 | ((code >> 12) & 0x3F)));
        text.push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
        text.push_back(static_cast<char>(0x80 | (code & 0x3F)));
      }
    }
    *out = std::move(text);
    return true;
  }
  return false;
}

}  // namespace dsh::tools
