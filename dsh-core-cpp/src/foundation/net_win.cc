// SPDX-License-Identifier: Apache-2.0
// src/foundation/net_win.cc —— net.h 的 WinSock2 实现（IPv4/IPv6 字面量）。
//
// 链接要求：Ws2_32.lib（MSVC）。CMake 里由 lead 统一加：
//   target_link_libraries(<target> PRIVATE Ws2_32)
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX

#include <winsock2.h>
#include <ws2tcpip.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <climits>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include "dsh/core/net.h"

namespace dsh {
namespace {

using SockHandle = SOCKET;
constexpr SockHandle kBadSock = INVALID_SOCKET;

std::string ErrText(const char* what, int err) {
  return std::string(what) + " failed (winsock error " + std::to_string(err) + ")";
}

// Winsock 初始化全局只用一次。故意不做 WSACleanup：它属于进程级资源，
// 进程退出时由 OS 回收；在静态析构里关掉反而会与其它线程残留的 socket 操作竞争。
Status EnsureWinsock() {
  static std::once_flag once;
  static std::atomic<int> startup_error{0};
  std::call_once(once, [] {
    WSADATA data{};
    const int rc = WSAStartup(MAKEWORD(2, 2), &data);
    if (rc != 0) startup_error.store(rc);
  });
  const int err = startup_error.load();
  if (err != 0) return Status::Error(ErrorCode::kTransport, ErrText("WSAStartup", err));
  return Status();
}

// socket 句柄的 RAII：析构必关，避免任何错误分支泄露 fd。
class UniqueSocket final {
 public:
  UniqueSocket() = default;
  explicit UniqueSocket(SockHandle handle) : handle_(handle) {}
  ~UniqueSocket() { Reset(); }

  UniqueSocket(const UniqueSocket&) = delete;
  UniqueSocket& operator=(const UniqueSocket&) = delete;

  UniqueSocket(UniqueSocket&& other) noexcept : handle_(other.Release()) {}
  UniqueSocket& operator=(UniqueSocket&& other) noexcept {
    if (this != &other) {
      Reset();
      handle_ = other.Release();
    }
    return *this;
  }

  SockHandle get() const noexcept { return handle_; }
  bool valid() const noexcept { return handle_ != kBadSock; }

  SockHandle Release() noexcept {
    const SockHandle handle = handle_;
    handle_ = kBadSock;
    return handle;
  }

  void Reset(SockHandle handle = kBadSock) noexcept {
    if (handle_ != kBadSock) closesocket(handle_);
    handle_ = handle;
  }

 private:
  SockHandle handle_ = kBadSock;
};

// 等待单个 socket 就绪。@returns 1 就绪 / 0 超时 / -1 出错（错误码写入 err）。
int WaitOne(SockHandle fd, bool for_write, int timeout_ms, int* err) {
  fd_set set;
  FD_ZERO(&set);
  FD_SET(fd, &set);
  timeval tv{};
  timeval* ptv = nullptr;
  if (timeout_ms >= 0) {
    tv.tv_sec = static_cast<long>(timeout_ms / 1000);
    tv.tv_usec = static_cast<long>((timeout_ms % 1000) * 1000);
    ptv = &tv;
  }
  // Windows 忽略 select 的 nfds 参数，固定传 0。
  const int rc = select(0, for_write ? nullptr : &set, for_write ? &set : nullptr, nullptr, ptv);
  if (rc == SOCKET_ERROR) {
    if (err != nullptr) *err = WSAGetLastError();
    return -1;
  }
  return rc;
}

bool IsIpv6Literal(const std::string& host) {
  return host.find(':') != std::string::npos;
}

std::string StripBrackets(const std::string& host) {
  if (host.size() >= 2 && host.front() == '[' && host.back() == ']') {
    return host.substr(1, host.size() - 2);
  }
  return host;
}

// 只接受 IP 字面量（InetPtonA），与原版"不做 DNS 解析"的行为保持一致：
// 名字解析会引入不可控的阻塞与解析顺序差异。
Status ParseAddress(const std::string& host, std::uint16_t port, sockaddr_storage* out,
                    socklen_t* out_len) {
  std::memset(out, 0, sizeof(*out));
  const std::string bare = StripBrackets(host);
  if (IsIpv6Literal(bare)) {
    auto* addr = reinterpret_cast<sockaddr_in6*>(out);
    addr->sin6_family = AF_INET6;
    addr->sin6_port = htons(port);
    if (InetPtonA(AF_INET6, bare.c_str(), &addr->sin6_addr) != 1) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "host is not an IPv6 literal: \"" + host + "\"");
    }
    *out_len = static_cast<socklen_t>(sizeof(sockaddr_in6));
    return Status();
  }
  auto* addr = reinterpret_cast<sockaddr_in*>(out);
  addr->sin_family = AF_INET;
  addr->sin_port = htons(port);
  if (InetPtonA(AF_INET, bare.c_str(), &addr->sin_addr) != 1) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "host is not an IP literal (DNS is not supported): \"" + host + "\"");
  }
  *out_len = static_cast<socklen_t>(sizeof(sockaddr_in));
  return Status();
}

socklen_t SockAddrLen(const sockaddr* addr) {
  return addr->sa_family == AF_INET6 ? static_cast<socklen_t>(sizeof(sockaddr_in6))
                                     : static_cast<socklen_t>(sizeof(sockaddr_in));
}

bool IsWildcard(const sockaddr* addr) {
  if (addr->sa_family == AF_INET) {
    return reinterpret_cast<const sockaddr_in*>(addr)->sin_addr.s_addr == htonl(INADDR_ANY);
  }
  if (addr->sa_family == AF_INET6) {
    return IN6_IS_ADDR_UNSPECIFIED(&reinterpret_cast<const sockaddr_in6*>(addr)->sin6_addr) != 0;
  }
  return false;
}

std::string EndpointToText(const sockaddr* addr) {
  char host[NI_MAXHOST] = {0};
  char service[NI_MAXSERV] = {0};
  const int rc = getnameinfo(addr, SockAddrLen(addr), host, sizeof(host), service,
                             sizeof(service), NI_NUMERICHOST | NI_NUMERICSERV);
  if (rc != 0) return "?";
  if (addr->sa_family == AF_INET6) return std::string("[") + host + "]:" + service;
  return std::string(host) + ":" + service;
}

// 交互式 RPC 的报文都很小，Nagle 会把小包攒到对端 ACK（局域网也常见 40ms 级别），
// 直接表现为请求/响应延迟抖动，所以这里强制关掉。
void SetTcpNoDelay(SockHandle fd) {
  const BOOL on = TRUE;
  (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&on),
                   static_cast<int>(sizeof(on)));
}

std::uint16_t LocalPort(SockHandle fd) {
  sockaddr_storage local{};
  int len = static_cast<int>(sizeof(local));
  if (getsockname(fd, reinterpret_cast<sockaddr*>(&local), &len) == SOCKET_ERROR) return 0;
  if (local.ss_family == AF_INET6) {
    return ntohs(reinterpret_cast<const sockaddr_in6*>(&local)->sin6_port);
  }
  return ntohs(reinterpret_cast<const sockaddr_in*>(&local)->sin_port);
}

class WinConnection final : public Connection {
 public:
  WinConnection(UniqueSocket sock, std::string peer)
      : sock_(std::move(sock)), peer_(std::move(peer)) {
    SetTcpNoDelay(sock_.get());
  }

  ~WinConnection() override { Close(); }

  Status ReadSome(void* buf, std::size_t n, std::size_t* out_n) override {
    if (out_n == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "ReadSome: out_n is null");
    *out_n = 0;
    if (n == 0) return Status();
    if (buf == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "ReadSome: buf is null");
    if (closed_.load()) return Status::Error(ErrorCode::kDisconnected, "closed");

    const SockHandle fd = sock_.get();
    for (;;) {
      const int want = static_cast<int>(std::min<std::size_t>(n, static_cast<std::size_t>(INT_MAX)));
      const int got = recv(fd, static_cast<char*>(buf), want, 0);
      if (got > 0) {
        *out_n = static_cast<std::size_t>(got);
        return Status();
      }
      if (got == 0) return Status();  // 对端有序关闭：按约定用 out_n=0 表达 EOF
      const int err = WSAGetLastError();
      if (err == WSAEINTR) continue;
      if (err == WSAEWOULDBLOCK) {  // 阻塞 socket 理论上不会出现，防御性重试
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
        continue;
      }
      if (err == WSAECONNRESET || err == WSAECONNABORTED || err == WSAENETRESET) {
        return Status::Error(ErrorCode::kDisconnected, "reset");
      }
      if (err == WSAENOTSOCK || err == WSAEBADF) {
        return Status::Error(ErrorCode::kDisconnected, "closed");
      }
      return Status::Error(ErrorCode::kIo, ErrText("recv", err));
    }
  }

  Status WriteAll(const void* buf, std::size_t n) override {
    if (n == 0) return Status();
    if (buf == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "WriteAll: buf is null");
    if (closed_.load()) return Status::Error(ErrorCode::kDisconnected, "closed");

    const SockHandle fd = sock_.get();
    const char* cursor = static_cast<const char*>(buf);
    std::size_t left = n;
    while (left > 0) {
      const int chunk =
          static_cast<int>(std::min<std::size_t>(left, static_cast<std::size_t>(INT_MAX)));
      const int sent = send(fd, cursor, chunk, 0);
      if (sent > 0) {
        cursor += sent;
        left -= static_cast<std::size_t>(sent);
        continue;
      }
      if (sent == 0) return Status::Error(ErrorCode::kIo, "send returned 0");
      const int err = WSAGetLastError();
      if (err == WSAEINTR) continue;
      if (err == WSAEWOULDBLOCK) {
        int wait_err = 0;
        const int ready = WaitOne(fd, true, 10000, &wait_err);
        if (ready > 0) continue;
        if (ready == 0) return Status::Error(ErrorCode::kTransport, "write timeout");
        if (closed_.load()) return Status::Error(ErrorCode::kDisconnected, "closed");
        return Status::Error(ErrorCode::kIo, ErrText("select", wait_err));
      }
      if (err == WSAECONNRESET || err == WSAECONNABORTED || err == WSAENETRESET) {
        return Status::Error(ErrorCode::kDisconnected, "reset");
      }
      if (err == WSAENOTSOCK || err == WSAEBADF) {
        return Status::Error(ErrorCode::kDisconnected, "closed");
      }
      return Status::Error(ErrorCode::kIo, ErrText("send", err));
    }
    return Status();
  }

  std::string PeerAddress() const override { return peer_; }

  void Close() override {
    if (closed_.exchange(true)) return;
    sock_.Reset();
  }

 private:
  UniqueSocket sock_;
  std::string peer_;
  std::atomic<bool> closed_{false};
};

class WinListener final : public Listener {
 public:
  WinListener(UniqueSocket sock, std::uint16_t port) : sock_(std::move(sock)), port_(port) {}

  ~WinListener() override { Close(); }

  Status Accept(int timeout_ms, std::unique_ptr<Connection>* out) override {
    if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "Accept: out is null");
    out->reset();

    for (;;) {
      if (closed_.load()) return Status::Error(ErrorCode::kTransport, "closed");
      const SockHandle fd = sock_.get();
      if (fd == kBadSock) return Status::Error(ErrorCode::kTransport, "closed");

      int wait_err = 0;
      const int ready = WaitOne(fd, false, timeout_ms, &wait_err);
      if (ready == 0) return Status::Error(ErrorCode::kTransport, "timeout");
      if (ready < 0) {
        // Close() 关掉句柄会让 select 立刻以 WSAENOTSOCK/WSAEINVAL 失败；这就是唤醒阻塞 Accept 的手段。
        if (closed_.load()) return Status::Error(ErrorCode::kTransport, "closed");
        if (wait_err == WSAENOTSOCK || wait_err == WSAEINVAL) {
          return Status::Error(ErrorCode::kTransport, "closed");
        }
        if (wait_err == WSAEINTR) continue;
        return Status::Error(ErrorCode::kTransport, ErrText("select", wait_err));
      }

      sockaddr_storage peer{};
      int peer_len = static_cast<int>(sizeof(peer));
      const SockHandle client = accept(fd, reinterpret_cast<sockaddr*>(&peer), &peer_len);
      if (client == kBadSock) {
        const int err = WSAGetLastError();
        if (closed_.load()) return Status::Error(ErrorCode::kTransport, "closed");
        if (err == WSAENOTSOCK) return Status::Error(ErrorCode::kTransport, "closed");
        if (err == WSAEINTR || err == WSAEWOULDBLOCK || err == WSAECONNABORTED) continue;
        return Status::Error(ErrorCode::kTransport, ErrText("accept", err));
      }
      auto conn = std::make_unique<WinConnection>(
          UniqueSocket(client), EndpointToText(reinterpret_cast<const sockaddr*>(&peer)));
      *out = std::move(conn);
      return Status();
    }
  }

  std::uint16_t Port() const override { return port_; }

  void Close() override {
    if (closed_.exchange(true)) return;
    sock_.Reset();
  }

 private:
  UniqueSocket sock_;
  std::uint16_t port_ = 0;
  std::atomic<bool> closed_{false};
};

}  // namespace

Status Listen(const std::string& host, std::uint16_t port, int backlog,
              std::unique_ptr<Listener>* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "Listen: out is null");
  out->reset();

  Status status = EnsureWinsock();
  if (!status.ok()) return status;

  sockaddr_storage addr{};
  socklen_t addr_len = 0;
  status = ParseAddress(host, port, &addr, &addr_len);
  if (!status.ok()) return status;

  if (host.empty() || IsWildcard(reinterpret_cast<const sockaddr*>(&addr))) {
    // 只服务明确指定的 IP：绑定通配地址会把网关暴露到所有网卡，与原版一致地拒绝。
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "Listen refuses wildcard host \"" + host +
                             "\"; bind a concrete IP literal such as 127.0.0.1");
  }

  UniqueSocket sock{socket(addr.ss_family, SOCK_STREAM, IPPROTO_TCP)};
  if (!sock.valid()) return Status::Error(ErrorCode::kTransport, ErrText("socket", WSAGetLastError()));

  // 刻意不设 SO_REUSEADDR：Windows 上它允许别的进程抢占同一端口（语义与 POSIX 不同），
  // 默认的独占行为才是这里想要的。
  if (bind(sock.get(), reinterpret_cast<const sockaddr*>(&addr), addr_len) == SOCKET_ERROR) {
    return Status::Error(ErrorCode::kTransport, ErrText("bind", WSAGetLastError()));
  }
  const int queue = backlog > 0 ? backlog : SOMAXCONN;
  if (listen(sock.get(), queue) == SOCKET_ERROR) {
    return Status::Error(ErrorCode::kTransport, ErrText("listen", WSAGetLastError()));
  }

  // 绑定后端口才确定（port=0 时由 OS 分配），必须在交出句柄前读出来。
  const std::uint16_t bound_port = LocalPort(sock.get());
  *out = std::make_unique<WinListener>(std::move(sock), bound_port);
  return Status();
}

Status Connect(const ConnectOptions& options, std::unique_ptr<Connection>* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "Connect: out is null");
  out->reset();

  if (options.tls) {
    // TLS 需要另一层实现（SChannel/OpenSSL）；这里明确拒绝，而不是静默降级成明文。
    return Status::Error(ErrorCode::kUnsupported,
                         "TLS is not available in net_win.cc (see NetCapabilities())");
  }
  if (options.port == 0) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "Connect: port is 0");
  }

  Status status = EnsureWinsock();
  if (!status.ok()) return status;

  sockaddr_storage addr{};
  socklen_t addr_len = 0;
  status = ParseAddress(options.host, options.port, &addr, &addr_len);
  if (!status.ok()) return status;

  UniqueSocket sock{socket(addr.ss_family, SOCK_STREAM, IPPROTO_TCP)};
  if (!sock.valid()) return Status::Error(ErrorCode::kTransport, ErrText("socket", WSAGetLastError()));

  // 用非阻塞 socket + select 实现连接超时：阻塞 connect 在 Windows 上无法用 SO_SNDTIMEO 限时。
  u_long non_blocking = 1;
  if (ioctlsocket(sock.get(), FIONBIO, &non_blocking) == SOCKET_ERROR) {
    return Status::Error(ErrorCode::kTransport, ErrText("ioctlsocket", WSAGetLastError()));
  }

  int rc = connect(sock.get(), reinterpret_cast<const sockaddr*>(&addr), addr_len);
  if (rc == SOCKET_ERROR) {
    const int err = WSAGetLastError();
    if (err != WSAEWOULDBLOCK && err != WSAEINPROGRESS && err != WSAEALREADY) {
      return Status::Error(ErrorCode::kTransport, ErrText("connect", err));
    }
    int wait_err = 0;
    const int ready = WaitOne(sock.get(), true, options.timeout_ms, &wait_err);
    if (ready == 0) return Status::Error(ErrorCode::kTransport, "timeout");
    if (ready < 0) return Status::Error(ErrorCode::kTransport, ErrText("select", wait_err));
  }

  int so_error = 0;
  int so_error_len = static_cast<int>(sizeof(so_error));
  if (getsockopt(sock.get(), SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&so_error),
                 &so_error_len) == SOCKET_ERROR) {
    return Status::Error(ErrorCode::kTransport, ErrText("getsockopt", WSAGetLastError()));
  }
  if (so_error != 0) return Status::Error(ErrorCode::kTransport, ErrText("connect", so_error));

  non_blocking = 0;
  if (ioctlsocket(sock.get(), FIONBIO, &non_blocking) == SOCKET_ERROR) {
    return Status::Error(ErrorCode::kTransport, ErrText("ioctlsocket", WSAGetLastError()));
  }

  sockaddr_storage peer{};
  int peer_len = static_cast<int>(sizeof(peer));
  std::string peer_text;
  if (getpeername(sock.get(), reinterpret_cast<sockaddr*>(&peer), &peer_len) == 0) {
    peer_text = EndpointToText(reinterpret_cast<const sockaddr*>(&peer));
  } else {
    peer_text = options.host + ":" + std::to_string(options.port);
  }

  *out = std::make_unique<WinConnection>(std::move(sock), std::move(peer_text));
  return Status();
}

std::string NetCapabilities() {
  (void)EnsureWinsock();
  return "winsock2: IPv4+IPv6 (IP literals only, no DNS); TCP_NODELAY=on; tls=unsupported";
}

}  // namespace dsh
