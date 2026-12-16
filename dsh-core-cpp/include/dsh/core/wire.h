// SPDX-License-Identifier: Apache-2.0
// include/dsh/core/wire.h —— HTTP/1.1 与 WebSocket 的解析/序列化（纯函数）。
//
// 这些类型不碰 socket：输入是字节+状态，输出是事件或错误。
// 好处是协议正确性可以脱离 IO 单测，且服务端与客户端共用同一份实现。
#pragma once

#include <cstddef>
#include <cstdint>
#include <map>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/status.h"

namespace dsh {

/// 一个已解析的 HTTP 请求。
struct HttpRequest {
  std::string method;
  /// 含 query 的原始 target，如 "/?token=abc"。
  std::string target;
  /// target 去掉 query 的部分，已做百分号解码。
  std::string path;
  /// 已百分号解码的 query 参数（同名取第一个）。
  std::map<std::string, std::string> query;
  /// 头名统一小写。
  std::map<std::string, std::string> headers;
  std::string body;

  /// 大小写不敏感地取头。
  std::string Header(std::string_view name) const;
  /// 取 cookie 值；缺失返回空串。
  std::string Cookie(std::string_view name) const;
};

/// 一个待发送的 HTTP 响应。
struct HttpResponse {
  int status = 200;
  std::string reason = "OK";
  std::vector<std::pair<std::string, std::string>> headers;
  std::string body;

  void SetHeader(std::string name, std::string value);
  /// @returns 序列化后的完整响应字节。
  std::string Serialize(bool keep_alive) const;
};

/// 增量 HTTP 请求解析器：喂字节，吐出完整请求。
///
/// 限制（与原版 gateway 对齐）：请求行 8 KiB、头总计 64 KiB、体 16 MiB。
class HttpRequestParser final {
 public:
  HttpRequestParser() = default;

  void Feed(const char* data, std::size_t n);

  /// 尝试取一个完整请求。
  /// @param out 成功时写入。
  /// @returns 未完成返回 kOk 且 *ready=false；格式错返回 kParse。
  Status TryTake(HttpRequest* out, bool* ready);

  /// @returns 是否处于 keep-alive 状态（由上一个请求决定）。
  bool keep_alive() const noexcept { return keep_alive_; }

 private:
  std::string buf_;
  bool keep_alive_ = true;
};

/// WebSocket 帧操作码。
enum class WsOpcode : std::uint8_t {
  kContinuation = 0x0,
  kText = 0x1,
  kBinary = 0x2,
  kClose = 0x8,
  kPing = 0x9,
  kPong = 0xa,
};

/// 一个 WebSocket 帧。
struct WsFrame {
  bool fin = true;
  WsOpcode opcode = WsOpcode::kText;
  std::string payload;
};

/// 服务端握手：校验请求并生成 101 响应。
/// @param request 客户端握手请求。
/// @param response 成功时写入 101 响应（含 Sec-WebSocket-Accept）。
Status WsAcceptHandshake(const HttpRequest& request, HttpResponse* response);

/// 客户端握手：生成请求头（含随机 Sec-WebSocket-Key）。
/// @param host_and_port Host 头值。
/// @param resource 路径。
/// @param key_out 成功时写入生成的 key（服务端回验用）。
/// @returns 请求头字节。
std::string WsClientHandshake(const std::string& host_and_port,
                              const std::string& resource, std::string* key_out);

/// 客户端校验服务端 101 响应。
Status WsVerifyHandshake(const HttpResponse& response, const std::string& key);

/// 序列化一个帧。客户端发往服务端必须掩码。
std::string WsEncodeFrame(const WsFrame& frame, bool mask);

/// 增量帧解析器（服务端方向需处理掩码）。
class WsFrameParser final {
 public:
  void Feed(const char* data, std::size_t n);

  /// @param out 成功时写入。
  /// @param ready 是否取到一帧。
  Status TryTake(WsFrame* out, bool* ready);

   /// 单帧负载上限（字节）。与 HTTP 请求体上限一致，都是 16 MiB。
  ///
  /// 1.9.21 审查 #8：127 分支的 64 位长度原先只检查最高位与 32 位截断，
  /// 没有与任何上限比较；`len > buf_.size() - base - header` 时直接等更多字节，
  /// `buf_` 随网络输入无限增长 —— 对端声明一个巨大长度再慢慢灌字节即可耗尽内存。
  static constexpr std::size_t kMaxFrameBytes = 16u * 1024u * 1024u;

  /// 分片消息累积上限（字节）。控制帧可插在分片之间，所以重组的整条消息
  /// 另给它一个上限，同样 16 MiB。
  static constexpr std::size_t kMaxMessageBytes = 16u * 1024u * 1024u;

 private:
  std::string buf_;
};

}  // namespace dsh
