// SPDX-License-Identifier: Apache-2.0
// include/dsh/net/ws_client.h —— 出站 WebSocket 客户端（阻塞式，单连接）。
//
// 定位：内核主动连 LAN bridge 的最小 WS 客户端。这一轮只求「一条能发能收的
// 连接」，刻意不做自动重连、连接池、多路复用——那些需要后台线程与状态机，
// 属于下一轮，这里塞进来只会让一次握手变成不可测的并发问题。
//
// 分工与 wire/ 严格分开：
//   * 握手文本与帧编解码在 wire/（WsClientHandshake / WsVerifyHandshake /
//     WsEncodeFrame / WsFrameParser），服务端与客户端因此共用同一份实现；
//   * 本类只做「字节进 socket」与「socket 出字节」，外加读响应头。
//
// 线程约定（重要）：本类**全部阻塞**，且不带内部线程、不带事件循环。
//   * Connect() 阻塞到握手完成、失败或超时；
//   * RecvText() 阻塞到收到一帧文本、对端关闭或超时；
//   * 因此只能在专用线程上调用，绝不能在服务线程上直接调（会把整条
//     HTTP 连接一起卡住）。App 侧要由调用方自己安排线程。
//   * 同一个实例不可多线程并发调用；需要并发就每个线程各建一个实例。
#pragma once

#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <string_view>

#include "dsh/core/net.h"
#include "dsh/core/status.h"
#include "dsh/core/wire.h"

namespace dsh {

namespace net {

/// 建连参数。
struct WsClientOptions {
  /// 主机名或 IP 字面量。
  std::string host;
  std::uint16_t port = 0;
  /// 是否走 TLS（wss）。桥接端口一定是 wss。
  bool tls = false;
  /// TLS SNI / 证书主机名校验用的名字；空表示用 host。
  std::string tls_server_name;
  /// 钉住的自签证书（PEM 文件路径）；空表示系统 CA（链校验）。
  /// 桥接用自签叶子证书（CA:FALSE），这条必须给；语义是「对端证书必须逐字节
  /// 等于它」，不是把它当 CA 做链校验（见 net.h 的 ConnectOptions::ca_file）。
  std::string ca_file;
  /// 建连 + 握手的超时。
  int timeout_ms = 10000;
  /// RecvText 单次等待的上限。<=0 表示不设上限（永久阻塞）。
  int read_timeout_ms = 15000;
  /// 握手请求的路径，默认 "/bridge/mux"。
  std::string resource = "/bridge/mux";
  /// 追加到握手请求里的头（如 x-bridge-ticket / x-bridge-device）。
  /// 头名/头值会被过滤掉 CR、LF，避免拼进头的字符串变成头注入。
  std::map<std::string, std::string> extra_headers;
};

/// 一条已握手的 WebSocket 客户端连接。
class WsClient final {
 public:
  explicit WsClient(WsClientOptions options);
  ~WsClient();

  WsClient(const WsClient&) = delete;
  WsClient& operator=(const WsClient&) = delete;

  /// 建连并完成 RFC 6455 握手。
  ///
  /// **阻塞**：内部调用 dsh::Connect（TCP+TLS）与 WsClientHandshake，读完 101
  /// 响应后交给 WsVerifyHandshake 校验 Sec-WebSocket-Accept。
  /// 失败时 message 里带 TLS 三路诊断（ssl_err/errno/openssl，与
  /// src/foundation/net_posix.cc 的归因口径一致），并附对端返回的状态行。
  /// @returns 成功后 connected() 为 true；重复调用是幂等的（已连上直接返回成功）。
  Status Connect();

  /// @returns 是否处于已握手、未关闭状态。
  bool connected() const noexcept;

  /// 发一帧文本。客户端方向必须掩码（RFC 6455 §5.3），这里固定 mask=true。
  Status SendText(std::string_view text);

  /// 阻塞读一帧文本。
  ///
  /// 控制帧在内部处理掉：ping -> 自动回 pong，pong -> 丢弃，close -> 断开并
  /// 返回 kDisconnected；只有文本/二进制帧会交出去（二进制按文本交付，调用方
  /// 自己解析，本客户端不判断内容类型）。
  /// @param out 成功时写入帧负载。
  /// @returns 超时返回 kTransport 且 message=="timeout"；对端关闭返回
  ///          kDisconnected 且 message 带原因；协议错误返回 kParse。
  Status RecvText(std::string* out);

  /// 尽力发一个 close 帧（1000 正常关闭）再关 TCP。幂等。
  void Close();

  /// @returns 对端地址（日志用）。
  std::string peer() const;

 private:
  Status SendControlFrame(WsOpcode opcode, std::string_view payload);

  WsClientOptions options_;
  std::unique_ptr<Connection> conn_;
  /// 帧解析器；握手响应之后的字节先喂给它（服务端可能把首帧和 101 一起发来）。
  std::unique_ptr<WsFrameParser> parser_;
  bool connected_ = false;
};

}  // namespace net
}  // namespace dsh
