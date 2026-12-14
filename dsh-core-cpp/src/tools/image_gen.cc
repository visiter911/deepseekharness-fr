// SPDX-License-Identifier: Apache-2.0
// src/tools/image_gen.cc —— 原生生图工具：POST {base}/images/generations，收 b64_json 落盘。
//
// 等价物是桌面插件 G:/deepseek harness/dsh-image-gen/index.js 的「纯文字出图」分支；
// 为什么必须由内核原生实现（手机插件宿主没有 tools 服务、只有 node:path / node:url
// 两个 shim、且不支持 async handler），见 include/dsh/tools/image_gen.h 的文件头。
//
// 为什么 HTTP 在这里自己写而不复用 bridge_forward：
//   * 本模块（dsh_tools）在依赖图上只挂 dsh_foundation，foundation 已经提供 net.h 的
//     Connect/Connection 与 bytes.h 的 Base64Decode/HexEncode，够用了；
//   * bridge_forward 的语义是「桥接一元 RPC」（x-bridge-ticket 头、{rpcId, endpoint,
//     args} 信封、8MiB 上限），生图是一次普通 POST + 可选 GET 下载，硬套过去会把两套
//     协议耦在一起，而且本任务要求不改它的行为；
//   * 独立实现还能让「没有配端点 / 连不上 / 上游 500 / 不是 JSON」这些失败只折成文本，
//     不产生非 ok 的 Status——这是工具层契约（失败也要回给模型一句人话）。
// 收发风格与 bridge_forward 一致：手写 HTTP/1.1、Connection: close、按 Content-Length
// （或 chunked）收尾；Connection::ReadSome 没有超时参数、内部 poll 超时后会自己重试，
// 所以墙钟超时只能在每次 ReadSome 返回后检查。

#include "dsh/tools/image_gen.h"

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <fstream>
#include <memory>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/net.h"

namespace dsh::tools {
namespace {

namespace fs = std::filesystem;

/// 默认模型与尺寸（与桌面插件 DEFAULTS 同值），设置层没给时兜底。
constexpr char kDefaultModel[] = "gpt-image-2.6-sunburst";
constexpr char kDefaultSize[] = "1024x1024";
constexpr int kDefaultTimeoutMs = 180000;

/// 响应体上限：一张 1024x1024 PNG 的 base64 约 1–3 MiB，n=4 也就十几 MiB；
/// 64 MiB 足够宽松，又不至于让一条坏连接把手机内存吃光。
constexpr std::size_t kMaxResponseBytes = 64u * 1024u * 1024u;

/// 错误文本里带出的上游正文长度（与桌面插件的 slice(0, 300) 对齐）。
constexpr std::size_t kErrorBodyPreview = 300;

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

/// 去首尾空白（空格/制表/换行）。工具入参来自模型，边界经常带空白。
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

std::string PreviewBody(const std::string& body, std::size_t limit) {
  const std::string trimmed = TrimText(body);
  return trimmed.size() > limit ? trimmed.substr(0, limit) : trimmed;
}

// ---------------------------------------------------------------- URL 拆分
//
// 只认 http(s)://host[:port][/prefix]。语义与设置项描述一致：结尾斜杠一律去掉，
// 内核自己拼 "/images/generations"。

struct EndpointUrl {
  std::string host;
  std::uint16_t port = 0;
  std::string path;  ///< 去尾斜杠的前缀；根路径为空串
  bool tls = false;
};

/// 拆端点基址。失败时 message 是给人看的一句话（调用方直接拼进「生图失败：…」）。
Status ParseEndpoint(const std::string& base_url, EndpointUrl* out) {
  const std::size_t sep = base_url.find("://");
  if (sep == std::string::npos) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "端点地址需要以 http:// 或 https:// 开头，当前填的是 \"" +
                             base_url + "\"");
  }
  const std::string scheme = LowerText(std::string_view(base_url).substr(0, sep));
  if (scheme != "http" && scheme != "https") {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "不支持的协议 " + scheme + "（只能是 http 或 https）");
  }
  std::string rest = base_url.substr(sep + 3);
  while (!rest.empty() && rest.back() == '/') rest.pop_back();
  if (rest.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址缺少主机名");
  }
  const std::size_t slash = rest.find('/');
  const std::string hostport = rest.substr(0, slash);
  std::string path = (slash == std::string::npos) ? std::string() : rest.substr(slash);
  if (hostport.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址缺少主机名");
  }

  std::string host;
  std::string port_text;
  if (hostport.front() == '[') {  // IPv6 字面量
    const std::size_t close = hostport.find(']');
    if (close == std::string::npos) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址的 IPv6 缺少 ]");
    }
    host = hostport.substr(1, close - 1);
    if (close + 1 < hostport.size()) {
      if (hostport[close + 1] != ':') {
        return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址端口格式错误");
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
    return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址缺少主机名");
  }

  EndpointUrl parts;
  parts.host = std::move(host);
  parts.tls = (scheme == "https");
  if (port_text.empty()) {
    parts.port = parts.tls ? 443 : 80;
  } else {
    std::uint32_t value = 0;
    for (const char c : port_text) {
      if (c < '0' || c > '9') {
        return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址端口不是数字: " + port_text);
      }
      value = value * 10 + static_cast<std::uint32_t>(c - '0');
      if (value > 65535) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址端口越界: " + port_text);
      }
    }
    if (value == 0) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "端点地址端口非法: " + port_text);
    }
    parts.port = static_cast<std::uint16_t>(value);
  }
  if (path == "/") path.clear();
  parts.path = std::move(path);
  *out = std::move(parts);
  return Status();
}

// ---------------------------------------------------------------- HTTP 一次往返

struct HttpResponse {
  int status = 0;
  std::string body;  ///< 已按 Content-Length / chunked 归一化
  std::vector<std::pair<std::string, std::string>> headers;  ///< 头名统一小写

  std::string Header(std::string_view name) const {
    const std::string want = LowerText(name);
    for (const auto& kv : headers) {
      if (kv.first == want) return kv.second;
    }
    return std::string();
  }
};

/// chunked 传输的增量解码器。
///
/// 为什么不「先收完再整体解」：响应可能有十几 MiB（n=4 的 base64），
/// 每读 8 KiB 就把整个缓冲重解一遍是 O(n²)，手机上会直接卡住。
class ChunkedReader {
 public:
  /// 喂入新读到的字节，解出的数据块追加到 out。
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
            failed_ = true;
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
        if (remaining_ == 0) skip_crlf_ = true;  // 数据块后固定跟 CRLF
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

/// 发一次 HTTP/1.1 请求并收完整响应。
///
/// @param url 已拆好的端点（host/port/tls）。
/// @param method "POST" / "GET"。
/// @param target 请求行里的路径（必须以 '/' 开头）。
/// @param extra_headers 额外头（Authorization 之类）；只接受单行值。
/// @param body_text POST 的 JSON 正文；GET 传空。
/// @param timeout_ms 墙钟上限（<=0 用 180000）。
/// @param out 连接级成功时写入状态行、头与正文。
/// @returns 只有「连不上 / 写失败 / 读失败 / 超时 / 响应头坏了」才非 ok；HTTP 4xx/5xx
///          仍算 ok —— 调用方要按 status 生成人读文本，把上游正文原样带出来。
Status IssueRequest(const EndpointUrl& url, const std::string& method, const std::string& target,
                    const std::vector<std::pair<std::string, std::string>>& extra_headers,
                    const std::string& body_text, int timeout_ms, HttpResponse* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "image_gen: out is null");
  }
  *out = HttpResponse();
  const int timeout = timeout_ms > 0 ? timeout_ms : kDefaultTimeoutMs;

  ConnectOptions opts;
  opts.host = url.host;
  opts.port = url.port;
  opts.timeout_ms = timeout;
  opts.tls = url.tls;
  if (url.tls) {
    // 生图端点不在局域网桥那种「首次信任」范畴：不 pin 证书，走系统 CA 标准链校验。
    opts.tls_server_name = url.host;
  }

  std::unique_ptr<Connection> conn;
  Status st = Connect(opts, &conn);
  if (!st.ok() || conn == nullptr) {
    return Status::Error(ErrorCode::kTransport,
                         st.ok() ? std::string("连接未返回句柄") : st.message());
  }
  struct Closer {
    Connection* c;
    ~Closer() { c->Close(); }
  } closer{conn.get()};

  std::string host_header = url.host;
  if (url.port != (url.tls ? 443 : 80)) {
    host_header += ":" + std::to_string(url.port);
  }
  std::string wire;
  wire.reserve(body_text.size() + 320);
  wire += method + " " + target + " HTTP/1.1\r\n";
  wire += "Host: " + host_header + "\r\n";
  wire += "Accept: application/json\r\n";
  wire += "User-Agent: dsh-image-gen/1.0\r\n";
  if (!body_text.empty()) wire += "Content-Type: application/json\r\n";
  if (method != "GET") {
    wire += "Content-Length: " + std::to_string(body_text.size()) + "\r\n";
  }
  for (const auto& kv : extra_headers) wire += kv.first + ": " + kv.second + "\r\n";
  wire += "Connection: close\r\n\r\n";
  wire += body_text;

  st = conn->WriteAll(wire.data(), wire.size());
  if (!st.ok()) {
    return Status::Error(ErrorCode::kTransport, "写请求失败: " + st.message());
  }

  const std::int64_t deadline = MonotonicMs() + static_cast<std::int64_t>(timeout);
  std::string raw;
  char buf[8192];
  std::size_t head_end = std::string::npos;
  long long content_length = -1;
  bool chunked = false;
  std::size_t chunked_consumed = 0;
  ChunkedReader chunked_reader;
  std::string chunked_body;
  for (;;) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      return Status::Error(ErrorCode::kTransport, "读响应失败: " + st.message());
    }
    if (got == 0) break;  // 对端关闭：Connection: close 下的正常收尾
    raw.append(buf, got);
    if (raw.size() > kMaxResponseBytes) {
      return Status::Error(ErrorCode::kParse, "响应体过大（超过 64 MiB）");
    }
    if (head_end == std::string::npos) {
      head_end = raw.find("\r\n\r\n");
      if (head_end == std::string::npos) continue;
      // 解析响应头：状态行 + 每条 header（名统一小写，取值去首尾空白）。
      const std::string head_text = raw.substr(0, head_end);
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
      const std::string len_text = out->Header("content-length");
      if (!len_text.empty() && len_text[0] >= '0' && len_text[0] <= '9') {
        content_length = std::atoll(len_text.c_str());
      }
      const std::string te = LowerText(out->Header("transfer-encoding"));
      chunked = te.find("chunked") != std::string::npos;
    }
    if (head_end != std::string::npos) {
      const std::size_t body_start = head_end + 4;
      const std::size_t body_got = raw.size() - body_start;
      if (chunked) {
        // 增量解码：只把这次新读到的字节喂给解码器，收满就停。
        if (body_got > chunked_consumed) {
          chunked_reader.Feed(raw.data() + body_start + chunked_consumed,
                              body_got - chunked_consumed, &chunked_body);
          chunked_consumed = body_got;
        }
        if (chunked_reader.failed()) {
          return Status::Error(ErrorCode::kParse, "chunked 响应格式错误");
        }
        if (chunked_reader.done()) break;
      } else if (content_length >= 0 && static_cast<long long>(body_got) >= content_length) {
        break;
      }
    }
    if (MonotonicMs() >= deadline) {
      return Status::Error(ErrorCode::kTransport,
                           "超过 " + std::to_string(timeout / 1000) + " 秒没有返回");
    }
  }
  conn->Close();

  if (head_end == std::string::npos) {
    return Status::Error(ErrorCode::kParse, "响应没有完整的头（对端不是 HTTP 服务？）");
  }
  const std::size_t body_start = head_end + 4;
  if (chunked) {
    out->body = std::move(chunked_body);
  } else if (content_length >= 0) {
    const std::size_t available = raw.size() - body_start;
    const std::size_t take = (available < static_cast<std::size_t>(content_length))
                                 ? available
                                 : static_cast<std::size_t>(content_length);
    out->body = raw.substr(body_start, take);
  } else {
    out->body = raw.substr(body_start);
  }
  return Status();
}

// ---------------------------------------------------------------- 落盘

/// yyyyMMdd-HHmmss（本地时间），与桌面插件 stamp() 同一格式。
std::string StampNow() {
  const std::time_t now = std::time(nullptr);
  std::tm tm_local{};
#if defined(_WIN32)
  localtime_s(&tm_local, &now);
#else
  localtime_r(&now, &tm_local);
#endif
  char text[32] = {0};
  std::strftime(text, sizeof(text), "%Y%m%d-%H%M%S", &tm_local);
  return std::string(text);
}

/// 人类可读的字节数（与桌面插件 fmtBytes 同口径：1 位 KB、2 位 MB）。
std::string FormatBytes(std::int64_t bytes) {
  char text[64] = {0};
  if (bytes < 1024) {
    std::snprintf(text, sizeof(text), "%lld B", static_cast<long long>(bytes));
  } else if (bytes < 1024 * 1024) {
    std::snprintf(text, sizeof(text), "%.1f KB", static_cast<double>(bytes) / 1024.0);
  } else {
    std::snprintf(text, sizeof(text), "%.2f MB",
                  static_cast<double>(bytes) / (1024.0 * 1024.0));
  }
  return std::string(text);
}

/// output_format -> 扩展名（jpeg/jpg 都落 .jpg），与桌面插件 EXT 表一致。
std::string ExtForFormat(const std::string& format) {
  const std::string lower = LowerText(format);
  if (lower == "jpeg" || lower == "jpg") return "jpg";
  if (lower == "webp") return "webp";
  if (lower == "gif") return "gif";
  return "png";
}

/// 6 位十六进制的随机后缀（等价桌面插件的 crypto.randomBytes(3).toString('hex')）。
std::string RandomHex6() {
  const std::string raw = RandomBytes(3);
  return HexEncode(Bytes(reinterpret_cast<const std::uint8_t*>(raw.data()), raw.size()));
}

/// 写一个文件（父目录缺失自动补建）。
bool WriteImageFile(const fs::path& path, const std::string& bytes, std::string* error) {
  std::error_code ec;
  fs::create_directories(path.parent_path(), ec);
  if (ec) {
    if (error != nullptr) {
      *error = "建目录失败: " + path.parent_path().string() + " (" + ec.message() + ")";
    }
    return false;
  }
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out) {
    if (error != nullptr) *error = "打不开文件: " + path.string();
    return false;
  }
  out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
  if (!out) {
    if (error != nullptr) *error = "写入失败: " + path.string();
    return false;
  }
  out.close();
  return true;
}

/// 上游错误正文 -> 可读的一句话。
///
/// OpenAI 兼容网关的失败形状一般是 {"error":{"message":…}}，也有网关直接回
/// {"detail":…} / {"message":…}；能取出人话就取，取不出来就原样带上截断正文。
std::string UpstreamErrorText(int status, const std::string& body) {
  const std::string detail = PreviewBody(body, kErrorBodyPreview);
  std::string reason;
  Json parsed;
  if (Json::Parse(body, &parsed).ok() && parsed.is_object()) {
    const Json* error = parsed.find("error");
    if (error != nullptr) {
      if (error->is_string()) {
        reason = error->as_string();
      } else if (error->is_object()) {
        reason = error->get_string("message");
        if (reason.empty()) reason = error->get_string("code");
        if (reason.empty()) reason = error->dump();
      }
    }
    if (reason.empty()) reason = parsed.get_string("detail");
    if (reason.empty()) reason = parsed.get_string("message");
  }
  if (reason.empty()) reason = detail;
  return "生图失败：上游 HTTP " + std::to_string(status) +
         (reason.empty() ? std::string() : " — " + reason);
}

/// b64_json -> 落盘。失败时 error 拿到一句人话。
bool SaveBase64Image(const std::string& b64, const std::string& ext, const std::string& stamp,
                     std::size_t index, std::size_t total, const std::string& out_dir,
                     ImageGenFile* saved, std::string* error) {
  std::string bytes;
  if (!Base64Decode(b64, &bytes) || bytes.empty()) {
    if (error != nullptr) *error = "上游返回了空的图片数据（b64_json 解不出字节）";
    return false;
  }
  const std::string suffix = (total > 1) ? "-" + std::to_string(index + 1) : std::string();
  const fs::path file =
      fs::path(out_dir) / (stamp + "-" + RandomHex6() + suffix + "." + ext);
  if (!WriteImageFile(file, bytes, error)) return false;
  if (saved != nullptr) {
    saved->path = file.string();
    saved->bytes = static_cast<std::int64_t>(bytes.size());
  }
  return true;
}

/// data[i].url -> 下载后落盘（OpenAI 官方默认回 url，部分网关也会这么回）。
Status DownloadImage(const std::string& url_text, const std::string& ext,
                     const std::string& stamp, std::size_t index, std::size_t total,
                     const std::string& out_dir, ImageGenFile* saved) {
  EndpointUrl url;
  Status st = ParseEndpoint(url_text, &url);
  if (!st.ok()) return st;
  HttpResponse resp;
  st = IssueRequest(url, "GET", url.path.empty() ? std::string("/") : url.path, {},
                    std::string(), kDefaultTimeoutMs, &resp);
  if (!st.ok()) return st;
  if (resp.status < 200 || resp.status >= 300) {
    return Status::Error(ErrorCode::kTransport,
                         "下载图片 HTTP " + std::to_string(resp.status));
  }
  if (resp.body.empty()) {
    return Status::Error(ErrorCode::kParse, "下载到的图片是空的");
  }
  const std::string suffix = (total > 1) ? "-" + std::to_string(index + 1) : std::string();
  const fs::path file =
      fs::path(out_dir) / (stamp + "-" + RandomHex6() + suffix + "." + ext);
  std::string write_error;
  if (!WriteImageFile(file, resp.body, &write_error)) {
    return Status::Error(ErrorCode::kIo, "写入图片时出错 — " + write_error);
  }
  if (saved != nullptr) {
    saved->path = file.string();
    saved->bytes = static_cast<std::int64_t>(resp.body.size());
  }
  return Status();
}

/// 成功文本：每张一行绝对路径 + 字节数（首行给总数，逐字对齐本任务要的口径）。
/// 尺寸/模型这些细节不进正文（它们没有诊断价值），放 meta 里给客户端。
std::string SuccessText(const std::vector<ImageGenFile>& files) {
  std::string text = "已生成 " + std::to_string(files.size()) + " 张：" + files.front().path +
                     "（" + FormatBytes(files.front().bytes) + "）";
  for (std::size_t i = 1; i < files.size(); ++i) {
    text += "\n- " + files[i].path + "（" + FormatBytes(files[i].bytes) + "）";
  }
  return text;
}

}  // namespace

ImageGenTool::ImageGenTool(std::string base_url, std::string model, std::string api_key,
                           std::string size, std::string out_dir, int timeout_ms)
    : base_url_(std::move(base_url)),
      model_(std::move(model)),
      api_key_(std::move(api_key)),
      size_(std::move(size)),
      out_dir_(std::move(out_dir)),
      timeout_ms_(timeout_ms > 0 ? timeout_ms : kDefaultTimeoutMs) {
  // 设置项描述里要求用户不要带尾斜杠；这里仍然兜一遍——填错了不该变成 //images/…
  while (!base_url_.empty() && base_url_.back() == '/') base_url_.pop_back();
}

ToolResult ImageGenTool::Run(const Json& args) {
  ToolResult result;
  result.text.clear();
  result.meta = Json(JsonObject{});

  auto fail = [&result](const std::string& why) -> ToolResult {
    result.ok = false;
    result.text = why;
    Json error(JsonObject{});
    error["code"] = Json(std::string("image-gen-failed"));
    error["message"] = Json(why);
    result.meta["error"] = std::move(error);
    return result;
  };

  // ---- 0. 端点没配：给一句能照着做的提示，绝不抛 ----
  if (base_url_.empty()) {
    return fail("生图失败：还没有配置端点（去 设置 → 图像生成 填 base_url）");
  }

  // ---- 1. 入参 ----
  const std::string prompt = TrimText(args.get_string("prompt"));
  if (prompt.empty()) return fail("生图失败：prompt 不能为空");
  const std::string format = TrimText(args.get_string("output_format"));
  if (!format.empty() && format != "png" && format != "webp" && format != "jpeg") {
    return fail("生图失败：output_format 只能是 png / webp / jpeg");
  }
  std::int64_t n = args.get_int64("n", 1);
  if (n < 1) n = 1;
  if (n > 4) n = 4;
  // 尺寸优先级：args.size > 设置项 image.size > 内置默认（与桌面插件的
  // 「args.size || cfg.size || DEFAULTS.size」同一顺序）。
  const std::string size_arg = TrimText(args.get_string("size"));
  const std::string final_size =
      !size_arg.empty() ? size_arg : (size_.empty() ? std::string(kDefaultSize) : size_);
  const std::string final_model = model_.empty() ? std::string(kDefaultModel) : model_;
  const std::string out_dir = out_dir_;
  if (out_dir.empty()) return fail("生图失败：没有指定落盘目录（out_dir 为空）");

  // ---- 2. 端点 + 请求体 ----
  EndpointUrl url;
  {
    const Status parsed = ParseEndpoint(base_url_, &url);
    if (!parsed.ok()) return fail("生图失败：" + parsed.message());
  }
  JsonObject payload;
  payload.emplace_back("model", Json(final_model));
  payload.emplace_back("prompt", Json(prompt));
  payload.emplace_back("n", Json(n));
  payload.emplace_back("size", Json(final_size));
  payload.emplace_back("response_format", Json(std::string("b64_json")));
  const std::string body_text = Json(JsonObject(std::move(payload))).dump();

  std::vector<std::pair<std::string, std::string>> headers;
  if (!api_key_.empty()) {
    // 密钥混进 CR/LF 会变成头注入；配置层不该出现这种值，但既然是自己拼头就必须拦。
    if (api_key_.find_first_of("\r\n") != std::string::npos) {
      return fail("生图失败：api_key 里有换行，请重新填写");
    }
    headers.emplace_back("Authorization", "Bearer " + api_key_);
  }

  const std::string target = url.path + "/images/generations";
  HttpResponse resp;
  {
    const Status st = IssueRequest(url, "POST", target, headers, body_text, timeout_ms_, &resp);
    if (!st.ok()) {
      // 连不上是最常见的一种：把端点地址原文带上，用户才能判断是不是 IP 填错/没连 WiFi。
      return fail("生图失败：连不上 " + base_url_ + "（" + st.message() + "）");
    }
  }
  if (resp.status != 200) {
    return fail(UpstreamErrorText(resp.status, resp.body));
  }

  // ---- 3. 解析 data[] ----
  Json body;
  if (!Json::Parse(resp.body, &body).ok()) {
    return fail("生图失败：上游返回的不是 JSON — " + PreviewBody(resp.body, 200));
  }
  const Json* items = body.find("data");
  if (items == nullptr || !items->is_array() || items->array().empty()) {
    return fail("生图失败：上游没有返回 data — " +
                PreviewBody(body.dump(), kErrorBodyPreview));
  }

  const std::string ext = ExtForFormat(format);
  const std::string stamp = StampNow();
  const std::size_t total = items->array().size();
  std::vector<ImageGenFile> saved;
  for (std::size_t i = 0; i < total; ++i) {
    const Json& item = items->array()[i];
    if (!item.is_object()) continue;
    const std::string b64 = item.get_string("b64_json");
    const std::string url_text = item.get_string("url");
    ImageGenFile one;
    std::string save_error;
    if (!b64.empty()) {
      if (!SaveBase64Image(b64, ext, stamp, i, total, out_dir, &one, &save_error)) {
        return fail("生图失败：写入图片时出错 — " + save_error);
      }
    } else if (!url_text.empty()) {
      const Status got = DownloadImage(url_text, ext, stamp, i, total, out_dir, &one);
      if (!got.ok()) return fail("生图失败：" + got.message());
    } else {
      return fail("生图失败：data[" + std::to_string(i) + "] 既没有 b64_json 也没有 url");
    }
    saved.push_back(std::move(one));
  }
  if (saved.empty()) return fail("生图失败：上游返回的 data 里没有可用图片");

  // ---- 4. 成功：纯文本 + 结构化 meta（客户端画卡片/取路径用） ----
  result.ok = true;
  result.text = SuccessText(saved);
  JsonArray files;
  for (const ImageGenFile& one : saved) {
    Json entry(JsonObject{});
    entry["path"] = Json(one.path);
    entry["bytes"] = Json(one.bytes);
    files.push_back(std::move(entry));
  }
  result.meta["count"] = Json(static_cast<std::int64_t>(saved.size()));
  result.meta["files"] = Json(std::move(files));
  result.meta["model"] = Json(final_model);
  result.meta["size"] = Json(final_size);
  return result;
}

}  // namespace dsh::tools
