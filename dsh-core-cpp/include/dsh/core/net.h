// SPDX-License-Identifier: Apache-2.0
// include/dsh/core/net.h —— 出站/入站网络的最小抽象。
//
// 只做一件事：把字节在 socket 与调用方之间搬动。不做 HTTP 语义、
// 不做 WebSocket 语义——那些在 wire/ 里。这样两套传输（服务端 listener
// 与出站 LLM 客户端）可以共用同一份 IO 基元。
#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

#include "dsh/core/status.h"

namespace dsh {

/// 一条已建立的 TCP 连接（或 TLS 之上的等价物）。
class Connection {
 public:
  virtual ~Connection() = default;

  /// 读至多 n 字节；返回实际读到的字节数，0 表示对端关闭。
  /// @param buf 目标缓冲。
  /// @param n 容量。
  /// @param out_n 实际读出。
  virtual Status ReadSome(void* buf, std::size_t n, std::size_t* out_n) = 0;

  /// 带截止时间的读：最多等 timeout_ms 毫秒，到点返回 code=kTransport、
  /// message **逐字** `"timeout"`（与 Accept/Connect 的超时口径一致，
  /// 见下方 Listener::Accept 与本文件末），毫秒数写进 details 的 JSON。
  ///
  /// 为什么要有它（task-83 的根因）：空闲超时看门狗
  /// （dsh/llm/stream_idle_timeout.h）到点必须**立刻**把超时交回调用方 ——
  /// 原版 dsh-timeout/src/index.ts:145-149 写得很明确：
  ///   "A transport can leave a read it aborted pending forever … waiting for
  ///    the iterator to observe the signal would leave the caller waiting past
  ///    its own deadline"
  /// 而三参 ReadSome 的契约就是「阻塞到有字节或 EOF」，这个「被放弃的读」于是
  /// 永远挂在后台线程里：
  ///   * 纯 TCP：看门狗跨线程 Close() 能把它唤醒，但那条线程仍要跑完才退出；
  ///   * TLS：跨线程 Close 与 SSL_read 并发是 UB（net_posix.cc 的
  ///     TlsConnection::Close 里写着为什么），只能 detach ——
  ///     一条阻塞线程 + 一个 socket 永久残留。
  /// 有了截止时间，读线程到点自己就返回，上层能把「放弃」变成「唤醒 + 同线程
  /// 收尾」，不必再跨线程碰 TLS。
  ///
  /// 语义约定（实现必须逐条满足）：
  ///   * timeout_ms <= 0 表示**没有**截止时间，行为与三参 ReadSome 逐字节相同
  ///     （不轮询、不改 fd 模式、不开线程）；
  ///   * 返回 ok 且 *out_n==0 仍然是「对端关闭」，**不是**超时；超时一定是错误码；
  ///   * 超时**不表示连接坏了**：调用方可以继续对同一连接再读。POSIX 实现用
  ///     「非阻塞 fd + poll」保证 SSL/TCP 状态没被超时破坏（理由见
  ///     net_posix.cc 的 TlsConnection::ReadImpl）；
  ///   * 超时是「本次调用没等到数据」，不是「总时长」；跨多次调用的空闲预算由
  ///     调用方（看门狗）自己按原版 arm/pulse 语义维护。
  ///
  /// 默认实现退化成三参 ReadSome，即「忽略截止时间」：net_win.cc 的 Windows
  /// 实现不在本轮改动范围内，且它本来就不提供 TLS（NetCapabilities 里
  /// tls=unsupported）。POSIX 的两个实现（PosixConnection / TlsConnection）
  /// 各自 override，给出真正的截止时间 —— 也就是 Android 上实际跑的那条路径。
  virtual Status ReadSome(void* buf, std::size_t n, std::size_t* out_n, int timeout_ms) {
    (void)timeout_ms;
    return ReadSome(buf, n, out_n);
  }

  /// 写完整个缓冲。
  virtual Status WriteAll(const void* buf, std::size_t n) = 0;

  /// 带发送截止时间的 WriteAll：最多等 timeout_ms 毫秒把整个缓冲写完，到点返回
  /// code=kDisconnected 的错误（message 为 "write timeout"）。
  ///
  /// 为什么要有它：广播路径（Engine 的 followers / assistant-stream）会在本地
  /// WS 连接上写帧；对端（同进程 UI）忙或退到后台暂时不读时，阻塞写会把调用方
  /// 线程无限期卡住。给一个上界，超时就按「这条连接已不可用」处理（摘掉 follower）。
  ///
  /// 默认实现退化成三参 WriteAll（忽略截止时间）：与四参 ReadSome 的默认实现同
  /// 口径，Windows / TLS 实现不在本轮范围（Android 服务端 WS 是 POSIX 明文
  /// TCP，PosixConnection 有真正的 override）。
  virtual Status WriteAllWithTimeout(const void* buf, std::size_t n, int timeout_ms) {
    (void)timeout_ms;
    return WriteAll(buf, n);
  }

  /// @returns 对端地址的可读描述（日志用），如 "127.0.0.1:54321"。
  virtual std::string PeerAddress() const = 0;

  /// 关闭连接。重复调用必须幂等。
  virtual void Close() = 0;
};

/// 正在监听的端口。
class Listener {
 public:
  virtual ~Listener() = default;

  /// 接受一条新连接；阻塞直到有连接或超时。
  /// @param timeout_ms 超时毫秒；<0 表示永久阻塞。
  /// @param out 成功时写入。
  /// @returns 超时返回 code=kTransport 且 message="timeout"。
  virtual Status Accept(int timeout_ms, std::unique_ptr<Connection>* out) = 0;

  /// @returns 实际绑定端口（port 传 0 时由 OS 分配）。
  virtual std::uint16_t Port() const = 0;

  /// 停止监听并唤醒阻塞中的 Accept。
  virtual void Close() = 0;
};

/// 出站连接参数。
struct ConnectOptions {
  /// 主机名或 IP 字面量。
  std::string host;
  std::uint16_t port = 0;
  /// 连接超时。
  int timeout_ms = 10000;
  /// 是否使用 TLS。默认信任库是系统 CA（见 net_posix.cc）。
  bool tls = false;
  /// TLS SNI 名；空表示用 host。
  std::string tls_server_name;
  /// 钉住的自签证书文件（PEM），用于局域网桥接这类「首次信任、之后只认这一张」的场景。
  ///
  /// 给非空值时**不再是链校验，而是逐字节比对**：握手完成后把对端证书序列化成
  /// DER，与这个文件里的每一张逐字节比较，全不相等就断开。理由：桥接证书是自签
  /// 叶子（lan-bridge/tools/make-cert.mjs，basicConstraints=CA:FALSE），BoringSSL
  /// 不肯用非 CA 证书作签发者，塞进信任库也验不过（实测 verify=18/20）。逐字节比对
  /// 才是「钉住」的真语义，而且比系统 CA 更严（换了证书立刻连不上）。
  ///
  /// 给非空值时也不再用系统 CA / <home>/ssl/ca-bundle.pem（两种模式互斥）。
  /// 空表示沿用现有行为（系统 CA + CA bundle，标准链校验）。
  std::string ca_file;
};

/// 绑定监听端口。
/// @param host 具体 IP 字面量（不接受通配地址，与原版一致）。
/// @param port 0 表示由 OS 分配。
/// @param backlog 队列长度。
/// @param out 成功时写入。
Status Listen(const std::string& host, std::uint16_t port, int backlog,
              std::unique_ptr<Listener>* out);

/// 建立出站连接。
Status Connect(const ConnectOptions& options, std::unique_ptr<Connection>* out);

/// @returns 平台实现的可用性说明（TLS 是否编入）。
std::string NetCapabilities();

}  // namespace dsh
