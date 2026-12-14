// SPDX-License-Identifier: Apache-2.0
// src/wire/http.cc —— HTTP/1.1 请求解析与响应序列化（纯函数，不碰 socket）。
//
// 解析器只认字节与缓冲，不依赖额外状态：两次 Feed 之间可能夹着任意切片，
// 所以每次 TryTake 都从缓冲区头部重新求一次「这一请求的边界」。
// 上限一律在「收全之前」生效，否则一条永不结束的请求行/头就能把内存吃光。

#include "dsh/core/wire.h"

#include <algorithm>
#include <cstddef>
#include <string>
#include <string_view>
#include <utility>

namespace dsh {
namespace {

// 与原版 gateway 对齐的上限。
constexpr std::size_t kMaxRequestLine = 8 * 1024;
constexpr std::size_t kMaxHeaderBytes = 64 * 1024;
constexpr std::size_t kMaxBodyBytes = 16 * 1024 * 1024;

bool IsDigit(char c) noexcept { return c >= '0' && c <= '9'; }

// RFC 7230 tchar：method 与头名只允许这个集合。
bool IsTokenChar(char c) noexcept {
  if (c >= 'a' && c <= 'z') return true;
  if (c >= 'A' && c <= 'Z') return true;
  if (IsDigit(c)) return true;
  switch (c) {
    case '!':
    case '#':
    case '$':
    case '%':
    case '&':
    case '\'':
    case '*':
    case '+':
    case '-':
    case '.':
    case '^':
    case '_':
    case '`':
    case '|':
    case '~':
      return true;
    default:
      return false;
  }
}

char ToLowerAscii(char c) noexcept {
  return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
}

std::string ToLower(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) out.push_back(ToLowerAscii(c));
  return out;
}

bool EqualsIgnoreCase(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  for (std::size_t i = 0; i < a.size(); ++i) {
    if (ToLowerAscii(a[i]) != ToLowerAscii(b[i])) return false;
  }
  return true;
}

// 只去 SP/HTAB：头值两侧的空白不承载语义。
std::string_view Trim(std::string_view s) {
  while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.remove_prefix(1);
  while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.remove_suffix(1);
  return s;
}

int HexValue(char c) noexcept {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

// 百分号解码。非法 %XX 原样保留：解码失败不构成协议错，交给上层匹配失败即可。
// plus_as_space 只对 query 与 cookie 打开——路径里的 '+' 是字面量。
std::string UrlDecode(std::string_view s, bool plus_as_space) {
  std::string out;
  out.reserve(s.size());
  for (std::size_t i = 0; i < s.size(); ++i) {
    const char c = s[i];
    if (c == '+' && plus_as_space) {
      out.push_back(' ');
      continue;
    }
    if (c == '%' && i + 2 < s.size()) {
      const int hi = HexValue(s[i + 1]);
      const int lo = HexValue(s[i + 2]);
      if (hi >= 0 && lo >= 0) {
        out.push_back(static_cast<char>((hi << 4) | lo));
        i += 2;
        continue;
      }
    }
    out.push_back(c);
  }
  return out;
}

Status ParseError(std::string message) {
  return Status::Error(ErrorCode::kParse, std::move(message));
}

// 逗号分隔列表里是否有某个 token（大小写不敏感）。
bool HasToken(std::string_view list, std::string_view token) {
  while (!list.empty()) {
    const std::size_t comma = list.find(',');
    std::string_view part = (comma == std::string_view::npos) ? list : list.substr(0, comma);
    part = Trim(part);
    if (EqualsIgnoreCase(part, token)) return true;
    if (comma == std::string_view::npos) break;
    list.remove_prefix(comma + 1);
  }
  return false;
}

// 解析 origin-form / absolute-form / "*"；query 拆成键值并做百分号解码。
void ParseTarget(std::string_view target, HttpRequest* req) {
  req->target.assign(target.data(), target.size());
  if (target == "*") {
    req->path = "*";
    return;
  }
  std::string_view rest = target;
  const std::size_t scheme = rest.find("://");
  if (scheme != std::string_view::npos) {
    const std::size_t slash = rest.find('/', scheme + 3);
    rest = (slash == std::string_view::npos) ? std::string_view("/") : rest.substr(slash);
  }
  const std::size_t hash = rest.find('#');
  if (hash != std::string_view::npos) rest = rest.substr(0, hash);

  std::string_view raw_path = rest;
  std::string_view raw_query;
  const std::size_t qmark = rest.find('?');
  if (qmark != std::string_view::npos) {
    raw_path = rest.substr(0, qmark);
    raw_query = rest.substr(qmark + 1);
  }
  std::string path = UrlDecode(raw_path, /*plus_as_space=*/false);
  if (path.empty()) path = "/";
  req->path = std::move(path);

  // 同名参数取第一个：路由层只需要一个值，多值语义不属于这个内核。
  std::size_t pos = 0;
  while (pos < raw_query.size()) {
    const std::size_t amp = raw_query.find('&', pos);
    const std::string_view pair = (amp == std::string_view::npos)
                                      ? raw_query.substr(pos)
                                      : raw_query.substr(pos, amp - pos);
    pos = (amp == std::string_view::npos) ? raw_query.size() : amp + 1;
    if (pair.empty()) continue;
    const std::size_t eq = pair.find('=');
    const std::string key =
        UrlDecode(Trim((eq == std::string_view::npos) ? pair : pair.substr(0, eq)), true);
    if (key.empty()) continue;
    const std::string value =
        (eq == std::string_view::npos) ? std::string() : UrlDecode(pair.substr(eq + 1), true);
    req->query.emplace(key, value);  // emplace 不覆盖，天然「取第一个」
  }
}

// 多个 Content-Length 会被合并成 "5, 5"；取值必须一致，否则是请求走私的入口。
Status ParseContentLength(std::string_view value, std::size_t* len) {
  std::size_t parsed = 0;
  bool first = true;
  std::string_view rest = value;
  while (true) {
    const std::size_t comma = rest.find(',');
    const std::string_view part = Trim((comma == std::string_view::npos) ? rest : rest.substr(0, comma));
    if (part.empty()) return ParseError("Content-Length 为空");
    std::size_t v = 0;
    for (char c : part) {
      if (!IsDigit(c)) return ParseError("Content-Length 含非数字字符");
      v = v * 10 + static_cast<std::size_t>(c - '0');
      if (v > kMaxBodyBytes) return ParseError("请求体超过 16 MiB 上限");
    }
    if (!first && v != parsed) return ParseError("多个 Content-Length 取值不一致");
    parsed = v;
    first = false;
    if (comma == std::string_view::npos) break;
    rest.remove_prefix(comma + 1);
  }
  *len = parsed;
  return Status();
}

struct ParsedRequest {
  HttpRequest request;
  bool keep_alive = true;
  bool complete = false;
  std::size_t consumed = 0;
};

/**
 * 解码一个 chunked 请求体。
 *
 * 语法（RFC 9112 §7.1）：
 *   chunk = chunk-size [chunk-ext] CRLF chunk-data CRLF
 *   最后一块是 size 为 0 的 chunk，后面跟可选的 trailer 段 + CRLF
 *
 * @param buf 从第一个 chunk-size 开始的字节。
 * @param body 成功时写入拼接后的实体。
 * @param consumed 成功时写入整段（含结尾 CRLF）的总字节数。
 * @returns kOk + *complete=false 表示数据还不够；
 *          kParse 表示语法错误（含超限）。
 */
Status DecodeChunkedBody(std::string_view buf, std::string* body, std::size_t* consumed) {
  std::size_t pos = 0;
  body->clear();
  for (;;) {
    const std::size_t line_end = buf.find('\n', pos);
    if (line_end == std::string_view::npos) return Status();
    std::string_view size_line = buf.substr(pos, line_end - pos);
    if (!size_line.empty() && size_line.back() == '\r') size_line.remove_suffix(1);
    // 去掉 chunk-ext（分号之后的内容），它对本实现没有语义。
    const std::size_t semi = size_line.find(';');
    if (semi != std::string_view::npos) size_line = Trim(size_line.substr(0, semi));
    if (size_line.empty()) return ParseError("chunk 大小为空");

    std::size_t chunk_size = 0;
    for (char c : size_line) {
      int digit = -1;
      if (c >= '0' && c <= '9') digit = c - '0';
      else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
      else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
      else return ParseError("chunk 大小含非十六进制字符");
      chunk_size = chunk_size * 16 + static_cast<std::size_t>(digit);
      // 边算边卡上限，避免超大 size 把 size_t 撑爆。
      if (chunk_size > kMaxBodyBytes) return ParseError("请求体超过 16 MiB 上限");
    }

    pos = line_end + 1;

    if (chunk_size == 0) {
      // 结尾：可选 trailer（逐行到空行为止），本实现丢弃。
      for (;;) {
        const std::size_t trailer_end = buf.find('\n', pos);
        if (trailer_end == std::string_view::npos) return Status();
        std::string_view trailer = buf.substr(pos, trailer_end - pos);
        if (!trailer.empty() && trailer.back() == '\r') trailer.remove_suffix(1);
        pos = trailer_end + 1;
        if (trailer.empty()) break;
      }
      *consumed = pos;
      return Status();
    }

    if (body->size() + chunk_size > kMaxBodyBytes) return ParseError("请求体超过 16 MiB 上限");
    // 至少要拿到 chunk-data 本身 + 1 字节分隔符；CRLF 的第二个字节单独判。
    if (buf.size() < pos + chunk_size + 1) return Status();
    body->append(buf.data() + pos, chunk_size);
    pos += chunk_size;

    // 每块 chunk-data 后面必须跟 CRLF（RFC 要求严格；LF-only 也容忍）。
    if (buf[pos] == '\r') {
      if (buf.size() < pos + 2) return Status();  // \n 还没到
      if (buf[pos + 1] != '\n') return ParseError("chunk 数据后的 CR 未跟 LF");
      pos += 2;
    } else if (buf[pos] == '\n') {
      pos += 1;
    } else {
      return ParseError("chunk 数据后缺少 CRLF");
    }
  }
}

// 从缓冲区头部尝试解析一个完整请求。
// 字节不够时返回 kOk + complete=false，让调用方继续 Feed。
Status ParseHead(std::string_view buf, ParsedRequest* out) {
  // ---- 请求行 ----
  const std::size_t line_end = buf.find('\n');
  if (line_end == std::string_view::npos) {
    if (buf.size() > kMaxRequestLine + 2) return ParseError("请求行超过 8 KiB 上限");
    return Status();
  }
  std::string_view request_line = buf.substr(0, line_end);
  if (!request_line.empty() && request_line.back() == '\r') request_line.remove_suffix(1);
  if (request_line.size() > kMaxRequestLine) return ParseError("请求行超过 8 KiB 上限");

  const std::size_t sp1 = request_line.find(' ');
  if (sp1 == std::string_view::npos || sp1 == 0) return ParseError("请求行缺少方法或目标");
  const std::size_t sp2 = request_line.find(' ', sp1 + 1);
  if (sp2 == std::string_view::npos) return ParseError("请求行缺少 HTTP 版本");
  if (request_line.find(' ', sp2 + 1) != std::string_view::npos) {
    return ParseError("请求行含多余空格");
  }

  const std::string_view method = request_line.substr(0, sp1);
  const std::string_view target = request_line.substr(sp1 + 1, sp2 - sp1 - 1);
  const std::string_view version = request_line.substr(sp2 + 1);
  for (char c : method) {
    if (!IsTokenChar(c)) return ParseError("method 含非法字符");
  }
  if (target.empty()) return ParseError("请求行 target 为空");

  // 只接受 HTTP/1.x：把 HTTP/2 帧当文本解析只会产生更隐蔽的错误。
  if (version.size() != 8 || version.compare(0, 5, "HTTP/") != 0 || version[6] != '.' ||
      !IsDigit(version[5]) || !IsDigit(version[7])) {
    return ParseError("HTTP 版本格式非法");
  }
  if (version[5] != '1') return ParseError("仅支持 HTTP/1.x");
  const bool http10 = version[7] == '0';

  // ---- 头部 ----
  std::size_t pos = line_end + 1;
  std::size_t header_bytes = 0;
  std::size_t body_off = 0;
  bool have_blank_line = false;
  while (!have_blank_line) {
    const std::size_t nl = buf.find('\n', pos);
    if (nl == std::string_view::npos) {
      if (header_bytes + (buf.size() - pos) > kMaxHeaderBytes) {
        return ParseError("头部总字节超过 64 KiB 上限");
      }
      return Status();
    }
    std::string_view hline = buf.substr(pos, nl - pos);
    if (!hline.empty() && hline.back() == '\r') hline.remove_suffix(1);
    header_bytes += (nl - pos) + 1;
    if (header_bytes > kMaxHeaderBytes) return ParseError("头部总字节超过 64 KiB 上限");
    if (hline.empty()) {
      body_off = nl + 1;
      have_blank_line = true;
      break;
    }
    // obs-fold 已被 RFC 7230 废弃，且是缓存投毒的经典载体，直接拒。
    if (hline.front() == ' ' || hline.front() == '\t') {
      return ParseError("不支持折行（obs-fold）的头字段");
    }
    const std::size_t colon = hline.find(':');
    if (colon == std::string_view::npos || colon == 0) return ParseError("头部缺少冒号分隔");
    const std::string_view raw_name = hline.substr(0, colon);
    for (char c : raw_name) {
      if (!IsTokenChar(c)) return ParseError("头名含非法字符");
    }
    const std::string name = ToLower(raw_name);
    const std::string value(Trim(hline.substr(colon + 1)));
    auto it = out->request.headers.find(name);
    if (it == out->request.headers.end()) {
      out->request.headers.emplace(name, value);
    } else {
      // 同名头合并成逗号列表；Content-Length 的一致性由下面统一校验。
      it->second += ", ";
      it->second += value;
    }
    pos = nl + 1;
  }

  out->request.method.assign(method.data(), method.size());
  ParseTarget(target, &out->request);

  // ---- 体长 ----
  // chunked 必须支持：Dart 的 HttpClient 在未显式设置 content-length 时
  // 默认走 Transfer-Encoding: chunked。拒掉它等于让所有 Flutter 客户端
  // 都连不上（实测报 "Connection closed before full header was received"）。
  bool chunked = false;
  auto te = out->request.headers.find("transfer-encoding");
  if (te != out->request.headers.end()) {
    const std::string te_lower = ToLower(te->second);
    if (te_lower.find("chunked") != std::string::npos) {
      chunked = true;
      // chunked 与 Content-Length 并存是请求走私的经典手法，直接拒。
      if (out->request.headers.count("content-length") != 0) {
        return ParseError("同时出现 Transfer-Encoding: chunked 与 Content-Length");
      }
    } else if (!EqualsIgnoreCase(Trim(te->second), "identity")) {
      return ParseError("不支持 Transfer-Encoding: " + te->second);
    }
  }

  if (chunked) {
    std::string body;
    std::size_t body_consumed = 0;
    const Status st = DecodeChunkedBody(buf.substr(body_off), &body, &body_consumed);
    if (!st.ok()) return st;
    // consumed==0 表示还没收全（连末尾 0-chunk 都没到）。
    if (body_consumed == 0) return Status();
    out->request.body = std::move(body);
    out->consumed = body_off + body_consumed;
  } else {
    std::size_t body_len = 0;
    auto cl = out->request.headers.find("content-length");
    if (cl != out->request.headers.end()) {
      const Status st = ParseContentLength(cl->second, &body_len);
      if (!st.ok()) return st;
    }
    if (body_len > kMaxBodyBytes) return ParseError("请求体超过 16 MiB 上限");

    if (buf.size() < body_off + body_len) return Status();

    out->request.body.assign(buf.data() + body_off, body_len);
    out->consumed = body_off + body_len;
  }

  // keep-alive：1.1 默认开、1.0 默认关，再由 Connection 覆盖。
  bool keep = !http10;
  auto conn = out->request.headers.find("connection");
  if (conn != out->request.headers.end()) {
    if (HasToken(conn->second, "close")) {
      keep = false;
    } else if (http10 && HasToken(conn->second, "keep-alive")) {
      keep = true;
    }
  }
  out->keep_alive = keep;
  out->complete = true;
  return Status();
}

const char* ReasonPhrase(int status) {
  switch (status) {
    case 100: return "Continue";
    case 101: return "Switching Protocols";
    case 200: return "OK";
    case 201: return "Created";
    case 202: return "Accepted";
    case 204: return "No Content";
    case 206: return "Partial Content";
    case 301: return "Moved Permanently";
    case 302: return "Found";
    case 303: return "See Other";
    case 304: return "Not Modified";
    case 307: return "Temporary Redirect";
    case 308: return "Permanent Redirect";
    case 400: return "Bad Request";
    case 401: return "Unauthorized";
    case 403: return "Forbidden";
    case 404: return "Not Found";
    case 405: return "Method Not Allowed";
    case 408: return "Request Timeout";
    case 411: return "Length Required";
    case 413: return "Payload Too Large";
    case 414: return "URI Too Long";
    case 426: return "Upgrade Required";
    case 431: return "Request Header Fields Too Large";
    case 500: return "Internal Server Error";
    case 501: return "Not Implemented";
    case 503: return "Service Unavailable";
    default: return "Unknown";
  }
}

bool AllDigits(std::string_view s) {
  if (s.empty()) return false;
  for (char c : s) {
    if (!IsDigit(c)) return false;
  }
  return true;
}

}  // namespace

std::string HttpRequest::Header(std::string_view name) const {
  if (name.empty()) return std::string();
  const std::string lower = ToLower(name);
  auto it = headers.find(lower);
  if (it != headers.end()) return it->second;
  // 手工构造的请求未必归一化过键，退回大小写不敏感扫描。
  for (const auto& kv : headers) {
    if (EqualsIgnoreCase(kv.first, lower)) return kv.second;
  }
  return std::string();
}

std::string HttpRequest::Cookie(std::string_view name) const {
  if (name.empty()) return std::string();
  const std::string header = Header("cookie");
  if (header.empty()) return std::string();
  std::string_view rest = header;
  while (!rest.empty()) {
    const std::size_t semi = rest.find(';');
    std::string_view pair = (semi == std::string_view::npos) ? rest : rest.substr(0, semi);
    rest = (semi == std::string_view::npos) ? std::string_view() : rest.substr(semi + 1);
    pair = Trim(pair);
    if (pair.empty()) continue;
    const std::size_t eq = pair.find('=');
    if (eq == std::string_view::npos) continue;
    // cookie 名按 RFC 6265 大小写敏感，不能像头名那样放宽。
    if (Trim(pair.substr(0, eq)) != name) continue;
    std::string_view value = Trim(pair.substr(eq + 1));
    if (value.size() >= 2 && value.front() == '"' && value.back() == '"') {
      value.remove_prefix(1);
      value.remove_suffix(1);
    }
    return UrlDecode(value, /*plus_as_space=*/true);
  }
  return std::string();
}

void HttpResponse::SetHeader(std::string name, std::string value) {
  // 来源可能是外部输入，先剥掉 CR/LF —— 这是唯一的头注入防线。
  auto strip_crlf = [](std::string& s) {
    s.erase(std::remove_if(s.begin(), s.end(),
                           [](char c) { return c == '\r' || c == '\n'; }),
            s.end());
  };
  strip_crlf(name);
  strip_crlf(value);
  if (name.empty()) return;
  for (auto& kv : headers) {
    if (EqualsIgnoreCase(kv.first, name)) {
      // 保留首次插入时的头名写法：同名头的大小写该由注册方决定，不该被后来的重设漂移。
      kv.second = std::move(value);
      return;
    }
  }
  headers.emplace_back(std::move(name), std::move(value));
}

std::string HttpResponse::Serialize(bool keep_alive) const {
  std::string out;
  out.reserve(256 + body.size());
  out += "HTTP/1.1 ";
  out += std::to_string(status);
  out.push_back(' ');
  out += reason.empty() ? std::string(ReasonPhrase(status)) : reason;
  out += "\r\n";

  std::string declared_length;
  std::string declared_connection;
  for (const auto& kv : headers) {
    // 头名/值里带换行的一律丢弃：宁可少一个头，也不能被注入多一条报文。
    if (kv.first.find('\r') != std::string::npos || kv.first.find('\n') != std::string::npos ||
        kv.second.find('\r') != std::string::npos || kv.second.find('\n') != std::string::npos) {
      continue;
    }
    const std::string lower = ToLower(kv.first);
    if (lower == "content-length") {
      // 保留调用方显式声明的长度：HEAD 需要「有长度但无体」。
      declared_length = std::string(Trim(kv.second));
      continue;
    }
    if (lower == "connection") {
      // 101 需要自定义 Connection: Upgrade，不能被 keep_alive 覆盖。
      declared_connection = kv.second;
      continue;
    }
    out += kv.first;
    out += ": ";
    out += kv.second;
    out += "\r\n";
  }

  // 1xx 与 204 按 RFC 7230 不得带 Content-Length；其余响应必须带。
  const bool bodyless_status = (status >= 100 && status < 200) || status == 204;
  if (!bodyless_status) {
    if (!AllDigits(declared_length)) declared_length = std::to_string(body.size());
    out += "Content-Length: ";
    out += declared_length;
    out += "\r\n";
  }
  out += "Connection: ";
  out += declared_connection.empty() ? (keep_alive ? "keep-alive" : "close") : declared_connection;
  out += "\r\n\r\n";
  out += body;
  return out;
}

void HttpRequestParser::Feed(const char* data, std::size_t n) {
  if (data == nullptr || n == 0) return;
  buf_.append(data, n);
}

Status HttpRequestParser::TryTake(HttpRequest* out, bool* ready) {
  if (out == nullptr || ready == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "TryTake 需要 out 与 ready 输出参数");
  }
  *ready = false;
  if (buf_.empty()) return Status();

  ParsedRequest parsed;
  const Status st = ParseHead(buf_, &parsed);
  if (!st.ok()) return st;
  if (!parsed.complete) return Status();

  *out = std::move(parsed.request);
  buf_.erase(0, parsed.consumed);
  keep_alive_ = parsed.keep_alive;
  *ready = true;
  return Status();
}

}  // namespace dsh
