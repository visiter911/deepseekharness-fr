// SPDX-License-Identifier: Apache-2.0
// src/wire/ws.cc —— WebSocket：握手 + 帧编解码（不碰 socket）。
//
// 分工：net/ 只搬字节，wire/ 负责协议。所以这里既能被服务端（收掩码帧）
// 也能被客户端（发掩码帧）复用。
//
// 刻意不做的事：
//   * 不校验文本帧的 UTF-8 合法性——原版也不校验，逐帧跑解码器会拖慢热路径，
//     非法 UTF-8 由上层 JSON 解析器兜底报错即可；
//   * 不做 permessage-deflate 等扩展，收到 rsv 位非零一律按协议错处理。
#include "dsh/core/wire.h"

#include <cstddef>
#include <cstdint>
#include <limits>
#include <string>
#include <string_view>

#include "dsh/core/bytes.h"

namespace dsh {
namespace {

// 握手用的固定 GUID（RFC 6455 §1.3）。
constexpr char kAcceptGuid[] = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

// ---- SHA-1（RFC 3174）----
// 只有 Sec-WebSocket-Accept 需要它；foundation 只提供 SHA-256，
// 而公共头不允许改，所以就地实现（20 字节摘要，比 SHA-256 短一半）。
inline std::uint32_t Rotl(std::uint32_t x, int n) {
  return (x << n) | (x >> (32 - n));
}

std::uint32_t Be32(const std::uint8_t* p) {
  return (static_cast<std::uint32_t>(p[0]) << 24) |
         (static_cast<std::uint32_t>(p[1]) << 16) |
         (static_cast<std::uint32_t>(p[2]) << 8) |
         static_cast<std::uint32_t>(p[3]);
}

void Sha1Block(const std::uint8_t* block, std::uint32_t h[5]) {
  std::uint32_t w[80];
  for (int i = 0; i < 16; ++i) w[i] = Be32(block + i * 4);
  for (int i = 16; i < 80; ++i) {
    w[i] = Rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
  }
  std::uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
  for (int i = 0; i < 80; ++i) {
    std::uint32_t f = 0;
    std::uint32_t k = 0;
    if (i < 20) {
      f = (b & c) | (~b & d);
      k = 0x5a827999u;
    } else if (i < 40) {
      f = b ^ c ^ d;
      k = 0x6ed9eba1u;
    } else if (i < 60) {
      f = (b & c) | (b & d) | (c & d);
      k = 0x8f1bbcdcu;
    } else {
      f = b ^ c ^ d;
      k = 0xca62c1d6u;
    }
    const std::uint32_t t = Rotl(a, 5) + f + e + k + w[i];
    e = d;
    d = c;
    c = Rotl(b, 30);
    b = a;
    a = t;
  }
  h[0] += a;
  h[1] += b;
  h[2] += c;
  h[3] += d;
  h[4] += e;
}

void Sha1Raw(Bytes input, std::uint8_t out[20]) {
  std::uint32_t h[5] = {0x67452301u, 0xefcdab89u, 0x98badcfeu, 0x10325476u,
                        0xc3d2e1f0u};
  const std::size_t n = input.size();
  const std::uint8_t* p = input.data();
  const std::size_t full = n / 64;
  for (std::size_t i = 0; i < full; ++i) Sha1Block(p + i * 64, h);

  std::uint8_t tail[128] = {0};
  const std::size_t rem = n - full * 64;
  for (std::size_t i = 0; i < rem; ++i) tail[i] = p[full * 64 + i];
  tail[rem] = 0x80;
  const std::size_t tail_len = (rem < 56) ? 64 : 128;
  const std::uint64_t bits = static_cast<std::uint64_t>(n) * 8;
  for (int i = 0; i < 8; ++i) {
    tail[tail_len - 1 - static_cast<std::size_t>(i)] =
        static_cast<std::uint8_t>((bits >> (8 * i)) & 0xffu);
  }
  Sha1Block(tail, h);
  if (tail_len == 128) Sha1Block(tail + 64, h);

  for (int i = 0; i < 5; ++i) {
    out[i * 4] = static_cast<std::uint8_t>((h[i] >> 24) & 0xffu);
    out[i * 4 + 1] = static_cast<std::uint8_t>((h[i] >> 16) & 0xffu);
    out[i * 4 + 2] = static_cast<std::uint8_t>((h[i] >> 8) & 0xffu);
    out[i * 4 + 3] = static_cast<std::uint8_t>(h[i] & 0xffu);
  }
}

/// @returns base64(sha1(key + GUID))，即 Sec-WebSocket-Accept 的值。
std::string WsAcceptValue(std::string_view key) {
  std::string material(key);
  material.append(kAcceptGuid);
  std::uint8_t digest[20];
  Sha1Raw(Bytes(std::string_view(material)), digest);
  return Base64Encode(Bytes(digest, sizeof(digest)));
}

// ---- 头/口令文本的小工具 ----
char AsciiLower(char c) {
  return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
}

bool IEquals(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  for (std::size_t i = 0; i < a.size(); ++i) {
    if (AsciiLower(a[i]) != AsciiLower(b[i])) return false;
  }
  return true;
}

std::string_view TrimOws(std::string_view s) {
  while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.remove_prefix(1);
  while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.remove_suffix(1);
  return s;
}

/// 逗号分隔的 token 列表里是否含某 token（忽略大小写与 OWS）。
bool HasToken(std::string_view list, std::string_view token) {
  std::size_t pos = 0;
  while (pos <= list.size()) {
    const std::size_t comma = list.find(',', pos);
    const std::string_view item = TrimOws(list.substr(
        pos, comma == std::string_view::npos ? std::string_view::npos : comma - pos));
    if (IEquals(item, token)) return true;
    if (comma == std::string_view::npos) break;
    pos = comma + 1;
  }
  return false;
}

/// 大小写不敏感地取请求头；缺失返回空串。不依赖 HttpRequest::Header，
/// 让本文件只依赖结构体字段（构造请求的调用方可能不经过 HTTP 解析器）。
std::string GetRequestHeader(const HttpRequest& request, std::string_view lower_name) {
  for (const auto& kv : request.headers) {
    if (IEquals(kv.first, lower_name)) return kv.second;
  }
  return std::string();
}

std::string_view FindResponseHeader(const HttpResponse& response,
                                    std::string_view lower_name) {
  for (const auto& kv : response.headers) {
    if (IEquals(kv.first, lower_name)) return std::string_view(kv.second);
  }
  return std::string_view();
}

/// Sec-WebSocket-Key 必须是 16 字节随机数的 base64（24 字符）。
bool IsValidKey(const std::string& key) {
  std::string raw;
  if (key.empty()) return false;
  if (!Base64Decode(key, &raw)) return false;
  return raw.size() == 16;
}

// ---- 分片重组 ----
// WsFrameParser 只有 buf_ 一个成员，且公共头不可改，所以把「正在分片的
// 消息」也编码进 buf_ 的前缀：前 5 字节 = 1 字节待续 opcode（0 表示空闲）
// + 4 字节大端已累积长度，其后是已累积负载，再后是尚未解析的线上字节。
constexpr std::size_t kPreambleSize = 5;

void EnsurePreamble(std::string& buf) {
  if (buf.size() < kPreambleSize) buf.assign(kPreambleSize, '\0');
}

std::size_t PreamblePending(const std::string& buf) {
  std::size_t n = 0;
  for (std::size_t i = 1; i < kPreambleSize; ++i) {
    n = (n << 8) | static_cast<std::uint8_t>(buf[i]);
  }
  return n;
}

void WritePreamble(std::string& buf, std::uint8_t opcode, std::size_t pending) {
  buf[0] = static_cast<char>(opcode);
  for (std::size_t i = 1; i < kPreambleSize; ++i) {
    buf[i] = static_cast<char>((pending >> (8 * (kPreambleSize - 1 - i))) & 0xffu);
  }
}

/// @param message 帧错说明；接受 std::string，便于上限分支拼进具体字节数。
Status ParseError(const std::string& message) {
  return Status::Error(ErrorCode::kParse, std::string("ws: ") + message);
}

}  // namespace

Status WsAcceptHandshake(const HttpRequest& request, HttpResponse* response) {
  if (response == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "ws: response is null");
  }
  if (!IEquals(request.method, "GET")) {
    return ParseError("handshake must be GET");
  }
  if (!HasToken(GetRequestHeader(request, "connection"), "upgrade")) {
    return ParseError("connection header lacks upgrade");
  }
  if (!IEquals(TrimOws(GetRequestHeader(request, "upgrade")), "websocket")) {
    return ParseError("upgrade header is not websocket");
  }
  const std::string version = GetRequestHeader(request, "sec-websocket-version");
  if (TrimOws(version) != "13") {
    return ParseError("unsupported sec-websocket-version");
  }
  const std::string key = GetRequestHeader(request, "sec-websocket-key");
  if (!IsValidKey(key)) {
    return ParseError("invalid sec-websocket-key");
  }

  response->status = 101;
  response->reason = "Switching Protocols";
  response->body.clear();
  response->headers.clear();
  response->headers.emplace_back("Upgrade", "websocket");
  response->headers.emplace_back("Connection", "Upgrade");
  response->headers.emplace_back("Sec-WebSocket-Accept", WsAcceptValue(key));
  return Status();
}

std::string WsClientHandshake(const std::string& host_and_port,
                              const std::string& resource, std::string* key_out) {
  const std::string raw = RandomBytes(16);
  const std::string key = Base64Encode(Bytes(raw));
  if (key_out != nullptr) *key_out = key;

  std::string path = resource;
  if (path.empty()) path = "/";
  if (path.front() != '/') path.insert(path.begin(), '/');

  std::string request;
  request.reserve(160 + path.size() + host_and_port.size());
  request += "GET ";
  request += path;
  request += " HTTP/1.1\r\n";
  request += "Host: ";
  request += host_and_port;
  request += "\r\n";
  request += "Upgrade: websocket\r\n";
  request += "Connection: Upgrade\r\n";
  request += "Sec-WebSocket-Key: ";
  request += key;
  request += "\r\n";
  request += "Sec-WebSocket-Version: 13\r\n";
  request += "\r\n";
  return request;
}

Status WsVerifyHandshake(const HttpResponse& response, const std::string& key) {
  if (response.status != 101) {
    return ParseError("expected 101 response");
  }
  if (!IEquals(TrimOws(FindResponseHeader(response, "upgrade")), "websocket")) {
    return ParseError("upgrade header is not websocket");
  }
  if (!HasToken(FindResponseHeader(response, "connection"), "upgrade")) {
    return ParseError("connection header lacks upgrade");
  }
  if (!IsValidKey(key)) {
    return ParseError("invalid local sec-websocket-key");
  }
  const std::string expected = WsAcceptValue(key);
  if (TrimOws(FindResponseHeader(response, "sec-websocket-accept")) != expected) {
    return ParseError("sec-websocket-accept mismatch");
  }
  return Status();
}

std::string WsEncodeFrame(const WsFrame& frame, bool mask) {
  const std::size_t n = frame.payload.size();
  const std::uint8_t first =
      static_cast<std::uint8_t>((frame.fin ? 0x80u : 0x00u) |
                                (static_cast<std::uint8_t>(frame.opcode) & 0x0fu));
  const std::uint8_t mask_bit = mask ? 0x80u : 0x00u;

  std::string out;
  out.reserve(n + (mask ? 14 : 10));
  out.push_back(static_cast<char>(first));
  if (n <= 125) {
    out.push_back(static_cast<char>(mask_bit | static_cast<std::uint8_t>(n)));
  } else if (n <= 0xffffu) {
    out.push_back(static_cast<char>(mask_bit | 126u));
    out.push_back(static_cast<char>((n >> 8) & 0xffu));
    out.push_back(static_cast<char>(n & 0xffu));
  } else {
    out.push_back(static_cast<char>(mask_bit | 127u));
    const std::uint64_t wide = static_cast<std::uint64_t>(n);
    for (int i = 7; i >= 0; --i) {
      out.push_back(static_cast<char>((wide >> (8 * i)) & 0xffu));
    }
  }

  if (!mask) {
    out.append(frame.payload);
    return out;
  }
  // 掩码是 4 字节循环 XOR；空负载也必须带 key（RFC 6455 §5.3）。
  const std::string key = RandomBytes(4);
  out.append(key);
  for (std::size_t i = 0; i < n; ++i) {
    out.push_back(static_cast<char>(static_cast<std::uint8_t>(frame.payload[i]) ^
                                    static_cast<std::uint8_t>(key[i & 3])));
  }
  return out;
}

void WsFrameParser::Feed(const char* data, std::size_t n) {
  EnsurePreamble(buf_);
  if (data == nullptr || n == 0) return;
  buf_.append(data, n);
}

Status WsFrameParser::TryTake(WsFrame* out, bool* ready) {
  if (out == nullptr || ready == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "ws: null out parameter");
  }
  *ready = false;
  EnsurePreamble(buf_);

  for (;;) {
    const std::size_t pending = PreamblePending(buf_);
    const std::size_t base = kPreambleSize + pending;
    if (buf_.size() < base + 2) return Status();

    const std::uint8_t b0 = static_cast<std::uint8_t>(buf_[base]);
    const std::uint8_t b1 = static_cast<std::uint8_t>(buf_[base + 1]);
    const bool fin = (b0 & 0x80u) != 0;
    if ((b0 & 0x70u) != 0) return ParseError("rsv bits set without extension");
    const std::uint8_t op = static_cast<std::uint8_t>(b0 & 0x0fu);
    const bool control = (op & 0x08u) != 0;
    const bool masked = (b1 & 0x80u) != 0;
    const std::uint8_t len7 = static_cast<std::uint8_t>(b1 & 0x7fu);

    std::size_t len = 0;
    std::size_t header = 2;
    if (control) {
      // 控制帧必须单帧且 ≤125 字节，否则无法与分片的普通帧区分。
      if (op != 0x8u && op != 0x9u && op != 0xau) return ParseError("unknown opcode");
      if (!fin) return ParseError("fragmented control frame");
      if (len7 > 125) return ParseError("control frame payload too long");
      len = len7;
    } else {
      if (op > 0x2u) return ParseError("unknown opcode");
      if (len7 <= 125) {
        len = len7;
      } else if (len7 == 126) {
        header += 2;
        if (buf_.size() - base < header) return Status();
        len = (static_cast<std::size_t>(static_cast<std::uint8_t>(buf_[base + 2])) << 8) |
              static_cast<std::size_t>(static_cast<std::uint8_t>(buf_[base + 3]));
      } else {
        header += 8;
        if (buf_.size() - base < header) return Status();
        std::uint64_t wide = 0;
        for (std::size_t i = 0; i < 8; ++i) {
          wide = (wide << 8) | static_cast<std::uint8_t>(buf_[base + 2 + i]);
        }
        if ((wide >> 63) != 0) return ParseError("payload length has high bit set");
        if constexpr (sizeof(std::size_t) < sizeof(std::uint64_t)) {
          // 32 位目标上 size_t 装不下 4 GiB 以上的帧，宁可报错也不静默截断。
          if (wide > static_cast<std::uint64_t>(std::numeric_limits<std::size_t>::max())) {
            return ParseError("payload length too large");
          }
        }
        len = static_cast<std::size_t>(wide);
      }
    }
    // 单帧上限：**先于**「等更多字节」判，否则对端声明一个天文数字长度就能让
    // buf_ 无限增长（1.9.21 审查 #8）。控制帧已被 125 上限卡住，这里管数据帧。
    if (!control && len > WsFrameParser::kMaxFrameBytes) {
      return ParseError("frame payload exceeds " +
                        std::to_string(kMaxFrameBytes) + " bytes");
    }
    if (masked) header += 4;
    if (buf_.size() - base < header) return Status();
    if (len > buf_.size() - base - header) return Status();  // 还没收全，等更多字节

    std::string payload = buf_.substr(base + header, len);
    if (masked) {
      const std::size_t key_off = base + header - 4;
      for (std::size_t i = 0; i < payload.size(); ++i) {
        payload[i] = static_cast<char>(
            static_cast<std::uint8_t>(payload[i]) ^
            static_cast<std::uint8_t>(buf_[key_off + (i & 3)]));
      }
    }

    // 控制帧可以插在分片中间，直接交给上层，不动重组状态。
    if (control) {
      if (op == 0x8u && payload.size() == 1) {
        return ParseError("close frame with 1-byte payload");
      }
      buf_.erase(base, header + len);
      out->fin = true;
      out->opcode = static_cast<WsOpcode>(op);
      out->payload = std::move(payload);
      *ready = true;
      return Status();
    }

    if (op == 0x0u) {  // continuation
      if (pending == 0) return ParseError("unexpected continuation frame");
      const std::uint8_t pending_op = static_cast<std::uint8_t>(buf_[0]);
      buf_.erase(base, header + len);
      buf_.insert(kPreambleSize + pending, payload);
      const std::size_t total = pending + payload.size();
      // 分片累积上限：单帧都没超，但拼起来可以无限大（1.9.21 审查 #8）。
      if (total > WsFrameParser::kMaxMessageBytes) {
        return ParseError("fragmented message exceeds " +
                          std::to_string(kMaxMessageBytes) + " bytes");
      }
      if (!fin) {
        WritePreamble(buf_, pending_op, total);
        continue;
      }
      std::string message = buf_.substr(kPreambleSize, total);
      buf_.erase(kPreambleSize, total);
      WritePreamble(buf_, 0, 0);
      out->fin = true;
      out->opcode = static_cast<WsOpcode>(pending_op);
      out->payload = std::move(message);
      *ready = true;
      return Status();
    }

    // 新的数据帧：分片还没收完就开新消息是非法的。
    if (pending != 0) return ParseError("new message while fragmented message open");
    buf_.erase(base, header + len);
    if (fin) {
      out->fin = true;
      out->opcode = static_cast<WsOpcode>(op);
      out->payload = std::move(payload);
      *ready = true;
      return Status();
    }
    // 首片本身也受消息上限约束（比帧上限更严，给后续分片留配额）。
    if (payload.size() > WsFrameParser::kMaxMessageBytes) {
      return ParseError("message exceeds " + std::to_string(kMaxMessageBytes) +
                        " bytes");
    }
    buf_.insert(kPreambleSize, payload);
    WritePreamble(buf_, op, payload.size());
  }
}

}  // namespace dsh
