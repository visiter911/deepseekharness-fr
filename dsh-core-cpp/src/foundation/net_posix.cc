// SPDX-License-Identifier: Apache-2.0
// src/foundation/net_posix.cc —— net.h 的 POSIX 实现（Android / Linux / macOS）。
//
// 与 net_win.cc 一一对应，语义必须完全一致：
//   * 接受 IP 字面量（快路径）或 DNS 域名（getaddrinfo），域名优先解析到 IPv4；
//   * Listen 拒绝通配地址；
//   * Accept 超时返回 kTransport + "timeout"，Close 唤醒返回 kTransport + "closed"；
//   * ReadSome 的 EOF 是 ok() 且 out_n==0；
//   * TCP_NODELAY 必开（交互式 RPC，Nagle 会带来 40ms 级抖动）。
//
// 平台差异都在文件顶部这一小段里，下面的逻辑与 Windows 版逐行同构。
#include <arpa/inet.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#include "dsh/core/net.h"
#include "dsh/core/tls_runtime_compat.h"

namespace dsh {
namespace {

using SockHandle = int;
constexpr SockHandle kBadSock = -1;

std::string ErrText(const char* what, int err) {
  return std::string(what) + " failed (errno " + std::to_string(err) + ": " +
         std::strerror(err) + ")";
}

/// 进程级忽略 SIGPIPE（只做一次）。
///
/// 什么时候会触发：向一个已经被对端关闭（或被 RST）的连接写数据。内核这时
/// 先发 SIGPIPE，默认处置是终止进程——对应用来说等于「模型服务端关了个空闲
/// 连接，客户端整个进程没了」。TCP 路径可以在 send() 上带 MSG_NOSIGNAL 规避，
/// 但 TLS 路径的写发生在 OpenSSL 内部（SSL_write → send），传不进去参数，
/// 只能改进程的信号处置，把 SIGPIPE 变成 EPIPE 返回给调用方，由上层按
/// 「对端已关闭」上报错误（而不是崩溃）。幂等，多线程并发首调也无害——
/// signal() 对同一处置值重复设置是良性的。
void IgnoreSigPipeOnce() {
  static const bool done = [] {
    struct sigaction action {};
    action.sa_handler = SIG_IGN;
    ::sigemptyset(&action.sa_mask);
    action.sa_flags = 0;
    ::sigaction(SIGPIPE, &action, nullptr);
    return true;
  }();
  (void)done;
}

/// 可中断的等待：poll 的 timeout 会被 Close() 通过 shutdown 唤醒。
/// @returns 1 就绪、0 超时、-1 出错（err 带 errno）。
int WaitOne(SockHandle fd, bool for_write, int timeout_ms, int* err) {
  pollfd pfd{};
  pfd.fd = fd;
  pfd.events = for_write ? POLLOUT : POLLIN;
  pfd.revents = 0;
  for (;;) {
    const int rc = ::poll(&pfd, 1, timeout_ms);
    if (rc > 0) return 1;
    if (rc == 0) return 0;
    if (errno == EINTR) continue;
    if (err != nullptr) *err = errno;
    return -1;
  }
}

/// 单调时钟毫秒数（只用于算时长，不用于打时间戳）。
std::int64_t MonotonicMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

/// 读超时的统一出口：code=kTransport + message 逐字 "timeout"。
///
/// 为什么 message 必须逐字是 "timeout"：Listener::Accept 与 Connect 的超时都是
/// 这个写法（net.h:47 的约定、net_posix.cc 的两处 return），客户端和探针按
/// message 判别超时。多写一个字节都会让调用方改判据。
Status ReadTimeoutStatus(int timeout_ms) {
  return Status::Error(ErrorCode::kTransport, "timeout",
                       std::string("{\"timeoutMs\":") + std::to_string(timeout_ms) + "}");
}

/// 把 fd 切成非阻塞，并在作用域结束时恢复原 flags。
///
/// 为什么带截止时间的读必须走非阻塞 fd + poll（而不是 SO_RCVTIMEO）：
///   * SO_RCVTIMEO 只对**阻塞** socket 的 recv 生效，而且超时后 TCP 读状态仍然
///     干净 —— 但 TLS 路径上的读发生在 OpenSSL 内部（SSL_read → recv），
///     内核对它的返回值只能从 errno 猜，SSL_ERROR_SYSCALL 与「对端关闭」在
///     这里无法区分（net_posix.cc 的 ReadSome 里那段注释就是踩过的坑）；
///   * 非阻塞 + poll 让「到点」发生在 poll 里，SSL_read 根本没被调用，
///     也就不会在 SSL 状态机上留下半次读。超时之后同一条连接可以继续读。
///   * 这条路径与 Handshake 已经在用的「非阻塞 fd + poll + 墙钟预算」同构，
///     不引入第二套 IO 语义。
/// 恢复原 flags 非常关键：TLS 握手完成后 Connect() 已经把 fd 恢复成阻塞模式，
/// 若这里不恢复，后续不带截止时间的读会变成「非阻塞 + 1 秒 poll 轮询」，
/// 虽然行为等价但多一层无谓的轮询。
///
/// 已知边界（必须记下来，不能装作没有）：O_NONBLOCK 属于 **open file
/// description**，不是 fd 槽位 —— 同一条连接上若还有另一条线程在写，它在
/// 这段区间里也会看到非阻塞语义。内核当前的用法不会踩到：两个 LLM 客户端
/// 都是「先把请求写完（WriteAll），再把连接交给读看门狗」，读写不同时发生。
/// 将来若要支持同一条 TLS 连接上的并发读写，需要把「非阻塞」提升成连接的
/// 常态并让 WriteAll 也走 poll，而不是在这里临时切。
class ScopedNonBlocking final {
 public:
  explicit ScopedNonBlocking(SockHandle fd) : fd_(fd) {
    original_ = ::fcntl(fd_, F_GETFL, 0);
    if (original_ < 0) return;
    if ((original_ & O_NONBLOCK) != 0) return;  // 已经是非阻塞：不碰它
    (void)::fcntl(fd_, F_SETFL, original_ | O_NONBLOCK);
    need_restore_ = true;
  }

  ~ScopedNonBlocking() {
    if (need_restore_ && original_ >= 0) (void)::fcntl(fd_, F_SETFL, original_);
  }

  ScopedNonBlocking(const ScopedNonBlocking&) = delete;
  ScopedNonBlocking& operator=(const ScopedNonBlocking&) = delete;

  /// @returns 是否成功进入非阻塞模式（失败时调用方应回退到阻塞读）。
  bool active() const noexcept { return original_ >= 0; }

 private:
  SockHandle fd_ = kBadSock;
  int original_ = -1;
  bool need_restore_ = false;
};

/// socket 句柄的 RAII：析构必关，避免任何错误分支泄露 fd。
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
    if (handle_ != kBadSock) ::close(handle_);
    handle_ = handle;
  }

 private:
  SockHandle handle_ = kBadSock;
};

/// 去掉 IPv6 字面量的方括号（`[::1]` → `::1`）。
std::string StripBrackets(const std::string& host) {
  if (host.size() >= 2 && host.front() == '[' && host.back() == ']') {
    return host.substr(1, host.size() - 2);
  }
  return host;
}

/// getaddrinfo 结果链的 RAII：任何返回路径（含提前 return、异常）都会 freeaddrinfo。
class UniqueAddrInfo final {
 public:
  UniqueAddrInfo() = default;
  explicit UniqueAddrInfo(::addrinfo* info) : info_(info) {}
  ~UniqueAddrInfo() {
    if (info_ != nullptr) ::freeaddrinfo(info_);
  }

  UniqueAddrInfo(const UniqueAddrInfo&) = delete;
  UniqueAddrInfo& operator=(const UniqueAddrInfo&) = delete;

  ::addrinfo* get() const noexcept { return info_; }

 private:
  ::addrinfo* info_ = nullptr;
};

/// 解析主机名为 sockaddr：先试 IP 字面量，失败再走 DNS（getaddrinfo）。
///
/// 为什么先试 inet_pton：绝大多数调用方传的就是 IP 字面量（服务端绑定、
/// 回环地址、测试），而 getaddrinfo 会走一次 resolver 查询（可能要读
/// /etc/hosts、发 DNS 包），每次连接都吃这个成本没有必要。字面量命中即返回，
/// 行为与旧版完全一致，只在真正给域名时才付出解析代价。
///
/// 为什么优先 IPv4：Android 模拟器的网络栈常常“有 IPv6 地址但没有 IPv6 出口”，
/// getaddrinfo 又会把 AAAA 记录排在前面，于是连上 IPv6 后 SYN 石沉大海，
/// 表现为莫名其妙的 connect 超时。这里遍历结果时先找 AF_INET，找不到才退而
/// 用第一个 AF_INET6，能少掉一整类“模拟器上连不上”的问题。
///
/// 已知限制：getaddrinfo 是阻塞调用，本身不支持超时（Android 的
/// android_getaddrinfofornet 也只在 bionic 内部可用），所以本函数没有做解析
/// 超时保护。如果系统 resolver 卡住（DNS 服务器无响应且 resolver 重试），
/// Connect() 会在进入自己的 poll 超时逻辑之前就阻塞一段时间。目前接受这个
/// 限制：调用方应把 Connect() 放在 IO 线程上，而不是 UI 线程。
Status ParseAddress(const std::string& host, std::uint16_t port, sockaddr_storage* out,
                    socklen_t* out_len) {
  if (host.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "host is empty");
  const std::string bare = StripBrackets(host);

  // —— 快路径：IP 字面量，不碰 resolver。 ——
  sockaddr_in v4{};
  if (::inet_pton(AF_INET, bare.c_str(), &v4.sin_addr) == 1) {
    v4.sin_family = AF_INET;
    v4.sin_port = htons(port);
    std::memcpy(out, &v4, sizeof(v4));
    *out_len = static_cast<socklen_t>(sizeof(v4));
    return Status();
  }

  sockaddr_in6 v6{};
  if (::inet_pton(AF_INET6, bare.c_str(), &v6.sin6_addr) == 1) {
    v6.sin6_family = AF_INET6;
    v6.sin6_port = htons(port);
    std::memcpy(out, &v6, sizeof(v6));
    *out_len = static_cast<socklen_t>(sizeof(v6));
    return Status();
  }

  // —— 慢路径：DNS。 ——
  ::addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  hints.ai_flags = AI_ADDRCONFIG;
  ::addrinfo* raw = nullptr;
  const int rc = ::getaddrinfo(bare.c_str(), nullptr, &hints, &raw);
  UniqueAddrInfo infos(raw);
  if (rc != 0 || raw == nullptr) {
    return Status::Error(ErrorCode::kTransport, "不能解析主机名: " + host);
  }

  // 先扫一遍找 IPv4；找不到再退回第一个接口可用的 AF_INET6。
  const ::addrinfo* fallback = nullptr;
  for (const ::addrinfo* it = raw; it != nullptr; it = it->ai_next) {
    if (it->ai_family == AF_INET && it->ai_addr != nullptr) {
      fallback = it;
      break;
    }
    if (fallback == nullptr && it->ai_family == AF_INET6 && it->ai_addr != nullptr) {
      fallback = it;
    }
  }
  if (fallback == nullptr) {
    return Status::Error(ErrorCode::kTransport, "不能解析主机名: " + host);
  }

  // 直接拷 addrinfo 的 sockaddr，再覆盖端口：getaddrinfo 传的 service 是 nullptr，
  // 这里的 port 才是调用方真正要的，htons 一次即可。
  if (fallback->ai_family == AF_INET) {
    sockaddr_in resolved{};
    std::memcpy(&resolved, fallback->ai_addr, sizeof(resolved));
    resolved.sin_family = AF_INET;
    resolved.sin_port = htons(port);
    std::memcpy(out, &resolved, sizeof(resolved));
    *out_len = static_cast<socklen_t>(sizeof(resolved));
    return Status();
  }

  sockaddr_in6 resolved6{};
  std::memcpy(&resolved6, fallback->ai_addr, sizeof(resolved6));
  resolved6.sin6_family = AF_INET6;
  resolved6.sin6_port = htons(port);
  std::memcpy(out, &resolved6, sizeof(resolved6));
  *out_len = static_cast<socklen_t>(sizeof(resolved6));
  return Status();
}

/// sockaddr → 可读文本（日志用）。
std::string EndpointToText(const sockaddr* addr) {
  char host[INET6_ADDRSTRLEN] = {0};
  std::uint16_t port = 0;
  if (addr->sa_family == AF_INET) {
    const auto* v4 = reinterpret_cast<const sockaddr_in*>(addr);
    ::inet_ntop(AF_INET, &v4->sin_addr, host, sizeof(host));
    port = ntohs(v4->sin_port);
  } else if (addr->sa_family == AF_INET6) {
    const auto* v6 = reinterpret_cast<const sockaddr_in6*>(addr);
    ::inet_ntop(AF_INET6, &v6->sin6_addr, host, sizeof(host));
    port = ntohs(v6->sin6_port);
    return std::string("[") + host + "]:" + std::to_string(port);
  } else {
    return std::string("<unknown family>") + ":" + std::to_string(port);
  }
  return std::string(host) + ":" + std::to_string(port);
}

/// 取本地绑定端口（port 传 0 时由 OS 分配）。
std::uint16_t LocalPort(SockHandle fd) {
  sockaddr_storage addr{};
  socklen_t len = sizeof(addr);
  if (::getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &len) != 0) return 0;
  if (addr.ss_family == AF_INET) {
    return ntohs(reinterpret_cast<const sockaddr_in*>(&addr)->sin_port);
  }
  if (addr.ss_family == AF_INET6) {
    return ntohs(reinterpret_cast<const sockaddr_in6*>(&addr)->sin6_port);
  }
  return 0;
}

// ---------------------------------------------------------------- TLS
//
// 为什么用 dlopen 而不是链接 OpenSSL：
//   * Android NDK 的 sysroot 里**没有** libssl 的头文件与 stub 库；
//   * 但每台 Android 设备的 /system/lib64/libssl.so 都在（系统自己要用）；
//   * 把 OpenSSL 编进 APK 会让包大 3~5MB，还得自己维护 BoringSSL 版本。
// 所以运行时 dlopen 系统库，用函数指针调用。代价是无法在编译期检查签名，
// 所以下面每个符号都做空指针校验，缺一个就整体退化成「TLS 不可用」而不是崩溃。
//
// 安全：默认走 SSL_VERIFY_PEER + 系统 CA + SSL_set1_host 主机名校验。
// 不提供「跳过校验」的开关——那等于给中间人开门。

/// 从 /proc/self/cmdline 读进程名（Android 上就是包名）。
/// 读不到返回 nullptr。
const char* CurrentPackageName() {
  static std::string cached;
  static bool tried = false;
  if (!tried) {
    tried = true;
    const int fd = ::open("/proc/self/cmdline", O_RDONLY);
    if (fd >= 0) {
      char buf[256] = {0};
      const ssize_t n = ::read(fd, buf, sizeof(buf) - 1);
      ::close(fd);
      if (n > 0) {
        // cmdline 以 NUL 结尾；只取第一段。
        std::size_t len = 0;
        while (len < static_cast<std::size_t>(n) && buf[len] != '\0') ++len;
        // 去掉 ":remote" 之类的后缀。
        std::string name(buf, len);
        const std::size_t colon = name.find(':');
        if (colon != std::string::npos) name.resize(colon);
        if (!name.empty()) cached = name;
      }
    }
  }
  return cached.empty() ? nullptr : cached.c_str();
}

/// 应用私有目录里的库副本路径。
///
/// 由宿主（Android 侧 MainActivity）在启动时把 /system/lib64 的
/// libssl/libcrypto 由宿主（Android MainActivity.prepareSslAssets）复制到
/// `<homeDir>/ssl/`；homeDir 是内核启动时收到的数据目录。
/// `ps` 里看不到内核自己的 homeDir，所以这里读 HOME 环境变量——
/// 宿主在 setHomeDir 之前也会 setenv，桌面端则由调用方自己设。
/// 都没有时返回空串，让 dlopen 走裸名。
std::string PrivLibPath(const char* name) {
  // 1) 显式指定（桌面/调试）。
  if (const char* dir = ::getenv("DSH_SSL_DIR"); dir != nullptr && dir[0] != '\0') {
    return std::string(dir) + "/" + name;
  }
  // 2) Android：宿主复制到 <homeDir>/ssl/。
  if (const char* home = ::getenv("DSH_HOME"); home != nullptr && home[0] != '\0') {
    return std::string(home) + "/ssl/" + name;
  }
  // 3) 兜底：按包名拼私有目录。
  //    Android 的 files 目录是 /data/data/<pkg>/，包名里的 '-' 原样保留
  //    （不是 '_'，那是 aapt 的 java 包名规则，与数据目录无关）。
  //    从 /proc/self/cmdline 读真实包名，避免猜错。
  if (const char* pkg = CurrentPackageName(); pkg != nullptr) {
    return std::string("/data/data/") + pkg + "/dsh/ssl/" + name;
  }
  return std::string();
}

/// 预先拼接的 CA bundle 路径；不存在返回空串。
///
/// 为什么需要它：Android 的 /system/etc/security/cacerts 是「哈希命名单文件」
/// 布局，OpenSSL 的目录加载依赖 subject-hash 算法与 Android 一致；在部分
/// ROM / AOSP 版本上两者算出的 hash 不同，目录加载会「成功但一个证书都没读」，
/// 表现为每个 https 都报 verify=20（unable to get local issuer）。
/// 拼接成单个 PEM 文件再按文件加载，绕开 hash 依赖。
///
/// 生成时机：Android 宿主在 MainActivity.prepareSslAssets() 里把所有系统
/// CA（外加用户安装的 CA）拼成单个 PEM，写到 `<homeDir>/ssl/ca-bundle.pem`。
/// 这里按顺序找：
///   1) DSH_SSL_DIR（桌面/调试显式指定）
///   2) <homeDir>/ssl/ca-bundle.pem（Android 正常路径）
///   3) /data/local/tmp/ca-bundle.pem（手工诊断）
///
/// 注意**不要** static 缓存：首次调用可能早于宿主设好 DSH_HOME，
/// 缓存空串之后就永远不用 bundle 了（这个坑在 libssl 路径上踩过一次）。
std::string CaBundlePath() {
  const char* dir = ::getenv("DSH_SSL_DIR");
  if (dir != nullptr && dir[0] != '\0') {
    const std::string p = std::string(dir) + "/ca-bundle.pem";
    if (::access(p.c_str(), R_OK) == 0) return p;
  }
  const char* home = ::getenv("DSH_HOME");
  if (home != nullptr && home[0] != '\0') {
    const std::string p = std::string(home) + "/ssl/ca-bundle.pem";
    if (::access(p.c_str(), R_OK) == 0) return p;
  }
  if (const char* pkg = CurrentPackageName(); pkg != nullptr) {
    const std::string p = std::string("/data/data/") + pkg + "/dsh/ssl/ca-bundle.pem";
    if (::access(p.c_str(), R_OK) == 0) return p;
  }
  static constexpr const char* kFallback = "/data/local/tmp/ca-bundle.pem";
  if (::access(kFallback, R_OK) == 0) return std::string(kFallback);
  return std::string();
}

namespace tls {

using SSL_CTX = void;
using SSL = void;
using SSL_METHOD = void;

struct Api;
int SslCtxSetMinProtoVersion(SSL_CTX*, int);
int SslCtxSetMaxProtoVersion(SSL_CTX*, int);
int SslSetTlsextHostName(SSL*, const char*);
int VerifyHostNameApi(const Api&);
void ReleasePeerCert(const Api&, void*);

struct Api {
  const SSL_METHOD* (*TLS_client_method)();
  SSL_CTX* (*SSL_CTX_new)(const SSL_METHOD*);
  void (*SSL_CTX_free)(SSL_CTX*);
  int (*SSL_CTX_set_verify)(SSL_CTX*, int, void*);
  int (*SSL_CTX_set_default_verify_paths)(SSL_CTX*);
  int (*SSL_CTX_load_verify_locations)(SSL_CTX*, const char*, const char*);
  /// **宏等价物**：OpenSSL 1.1+/3 里 `SSL_CTX_set_min_proto_version` 是宏
  /// （展开成 `SSL_CTX_ctrl(..., SSL_CTRL_SET_MIN_PROTO_VERSION, ...)`），
  /// dlsym 拿不到符号；BoringSSL 才是真函数。两种情形都由下面两个字段统一承载。
  int (*SSL_CTX_set_min_proto_version)(SSL_CTX*, int);
  /// 最高协议版本。诊断用：某些 VPN/中间盒处理不了 TLS 1.3 的 key_share 扩展，
  /// 会在握手期直接断 TCP（表现为 ssl_err=5, errno=0）。
  int (*SSL_CTX_set_max_proto_version)(SSL_CTX*, int);
  /// 通用 ctrl：宏版本靠它实现（`SSL_CTX_ctrl` 在 OpenSSL/BoringSSL 都导出）。
  long (*SSL_CTX_ctrl)(SSL_CTX*, int, long, void*);
  /// 同上，SSL 级别（SNI 的宏版本走 `SSL_ctrl`）。
  long (*SSL_ctrl)(SSL*, int, long, void*);
  SSL* (*SSL_new)(SSL_CTX*);
  void (*SSL_free)(SSL*);
  int (*SSL_set_fd)(SSL*, int);
  int (*SSL_connect)(SSL*);
  int (*SSL_shutdown)(SSL*);
  int (*SSL_read)(SSL*, void*, int);
  int (*SSL_write)(SSL*, const void*, int);
  int (*SSL_get_error)(const SSL*, int);
  /// 主机名校验的直接入口。**BoringSSL 有、OpenSSL 没有**（可为空，靠回落链）。
  int (*SSL_set1_host)(SSL*, const char*);
  /// 回落：取对端校验参数（`SSL_get0_param` 在 OpenSSL/BoringSSL 都导出）。
  void* (*SSL_get0_param)(SSL*);
  /// 回落：`X509_VERIFY_PARAM_set1_host(param, host, len)`（libcrypto）。
  int (*X509_VERIFY_PARAM_set1_host)(void*, const char*, unsigned long);
  /// SNI 设置。BoringSSL 导出为真函数；OpenSSL 里是宏（走 SSL_ctrl）。
  int (*SSL_set_tlsext_host_name)(SSL*, const char*);
  /// ALPN 协议列表：「长度前缀 + 名字」串。
  ///
  /// 为什么必须发：系统栈（OkHttp/浏览器）默认都带 ALPN。某些网关/CDN 在
  /// ClientHello 里**没有 ALPN 扩展**时直接断连接（表现为 ssl_err=5, errno=0
  /// —— 对端在握手期间关 TCP，而不是证书问题）。同一个域名用别的 App 正常、
  /// 只有本内核失败时，这就是第一个要排的差异。
  int (*SSL_set_alpn_protos)(SSL*, const unsigned char*, unsigned int);
  /// 对端证书。OpenSSL 3 把 `SSL_get_peer_certificate` 改成了宏（等价于
  /// `SSL_get1_peer_certificate`，**返回新引用**）；BoringSSL 里旧名是真函数
  /// （**同样返回引用**，需 X509_free）。两代都按「引用」语义统一处理。
  void* (*SSL_get_peer_certificate)(SSL*);
  const char* (*X509_NAME_oneline)(const void*, char*, int);
  void (*X509_free)(void*);
  void* (*X509_get_subject_name)(const void*);
  long (*SSL_get_verify_result)(const SSL*);
  const char* (*X509_verify_cert_error_string)(long);
  /// 证书 -> DER。钉住的证书（自签叶子）需要它做逐字节比对。
  int (*i2d_X509)(const void*, unsigned char**);
  /// 读 PEM 证书文件：BIO_new_file + PEM_read_bio_X509 + BIO_free。
  /// 只在「钉住证书」模式里用，所以允许为 nullptr（缺了就报不可用）。
  void* (*BIO_new_file)(const char*, const char*);
  int (*BIO_free)(void*);
  void* (*PEM_read_bio_X509)(void*, void**, void*, void*);
  unsigned long (*ERR_get_error)();
  void (*ERR_error_string_n)(unsigned long, char*, std::size_t);
  bool ok = false;
  /// 失败原因（dlopen 的 dlerror 文本）。诊断用。
  std::string detail;
};

constexpr int kSslVerifyPeer = 1;
constexpr int kSslErrorNone = 0;
constexpr int kSslErrorSsl = 1;
constexpr int kSslErrorWantRead = 2;
constexpr int kSslErrorWantWrite = 3;
// SSL_ERROR_SYSCALL：底层 socket 读写本身出错，或对端没发 close_notify
// 就关了 TCP。触发场景：
//   1) 服务器回完响应（Connection: close）后直接关连接，客户端再读就是它；
//   2) keep-alive 连接空闲被对端 RST，或中间设备掐断连接；
//   3) 往已关闭的连接写（EPIPE/ECONNRESET）。
// 这条路径下 OpenSSL **不会**往 ERR 队列压错误，ERR_get_error() 返回 0，
// 所以旧实现打出的错误文本是空括号 "TLS 读取失败 ()"，把根因完全掩盖了。
constexpr int kSslErrorSyscall = 5;
constexpr int kSslErrorZeroReturn = 6;

/// SSL_get_error 的返回值 → 可读名。
/// 只写数字（"ssl_err=5"）等于让用户去查 OpenSSL 错误码表，而这里恰恰是
/// 最需要一眼分清「对端关连接」还是「协议层错误」的地方。
const char* SslErrorName(int err) {
  switch (err) {
    case kSslErrorNone: return "none";
    case kSslErrorSsl: return "ssl";
    case kSslErrorWantRead: return "want_read";
    case kSslErrorWantWrite: return "want_write";
    case kSslErrorSyscall: return "syscall";
    case kSslErrorZeroReturn: return "zero_return";
    default: return "unknown";
  }
}

/// 进程内单例：dlopen 一次，之后共用。首次调用非线程安全也无所谓——
/// 最坏情况是并发首调各 dlopen 一次（dlopen 对同一路径是引用计数）。
const Api& Get() {
  static Api api = [] {
    Api out{};
    // Android 7+ 的 linker namespace 禁止 app dlopen 平台私有库
    // （/system/etc/public.libraries.txt 里没有 libssl.so）。
    // 先试裸名（走 app 自己的 lib 目录，若 APK 里自带就命中），
    // 再试绝对路径（部分 ROM 放宽了系统库访问），最后才放弃。
    // 1) APK 自带（若有）
    // 2) 宿主复制到私有目录的副本（见 MainActivity.copySystemSslLibs）
    // 3) 系统绝对路径（仅放宽了 namespace 的 ROM 可用）
    //
    // 为什么必须有第 2 条：Android 7+ 的 linker namespace 只允许 app
    // 访问 permitted_paths（/data/data/<pkg> 等），/system/lib64 被拒，
    // dlopen 会报 "is not accessible for the namespace"。
    // 不要用 static 缓存：首次调用可能早于宿主设好 DSH_HOME，
    // 缓存了空串之后就永远是空（踩过，表现为「文件明明在却 dlopen 不到」）。
    const std::string kPrivSsl = PrivLibPath("libssl.so");
    const std::string kPrivCrypto = PrivLibPath("libcrypto.so");
    const char* kSslCandidates[] = {
        "libssl.so",
        kPrivSsl.c_str(),
        "/system/lib64/libssl.so",
        "/apex/com.android.conscrypt/lib64/libssl.so",
    };
    const char* kCryptoCandidates[] = {
        "libcrypto.so",
        kPrivCrypto.c_str(),
        "/system/lib64/libcrypto.so",
        "/apex/com.android.conscrypt/lib64/libcrypto.so",
    };
    void* ssl = nullptr;
    void* crypto = nullptr;
    std::string last_error;
    // 顺序很关键：libssl.so 依赖 libcrypto.so，动态器按 SONAME 找它时
    // 只在默认搜索路径里找，不会看 libssl.so 所在目录。
    // 所以先把 libcrypto 以 RTLD_GLOBAL 载入，再载 libssl 才能解析依赖。
    for (const char* c : kCryptoCandidates) {
      if (c == nullptr || c[0] == '\0') continue;
      crypto = ::dlopen(c, RTLD_NOW | RTLD_GLOBAL);
      if (crypto != nullptr) {
        last_error = std::string("libcrypto=") + c;
        break;
      }
      last_error = std::string("libcrypto ") + c + ": " + ::dlerror();
    }
    for (const char* c : kSslCandidates) {
      if (c == nullptr || c[0] == '\0') continue;
      ssl = ::dlopen(c, RTLD_NOW);
      if (ssl != nullptr) {
        last_error = std::string("libssl=") + c;
        break;
      }
      last_error = std::string("libssl ") + c + ": " + ::dlerror();
    }
    if (ssl == nullptr) {
      // 把失败细节带出去：只报「无法 dlopen」没法排查。
      out.detail = last_error;
      return out;
    }
    auto load = [ssl](const char* name) { return ::dlsym(ssl, name); };
    // libcrypto 里的符号（X509_*/VERIFY_PARAM）从 crypto 句柄取，取不到再退回 ssl 句柄
    // （某些平台把它们静态链进 libssl）。
    auto load_any = [ssl, crypto](const char* name) {
      void* p = crypto != nullptr ? ::dlsym(crypto, name) : nullptr;
      return p != nullptr ? p : ::dlsym(ssl, name);
    };
    // 宏形态（OpenSSL 3）的常量在文件作用域，见 SslCtxSetMinProtoVersion 等自由函数。
    out.SSL_CTX_ctrl =
        reinterpret_cast<long (*)(SSL_CTX*, int, long, void*)>(load("SSL_CTX_ctrl"));
    out.SSL_ctrl = reinterpret_cast<long (*)(SSL*, int, long, void*)>(load("SSL_ctrl"));
    out.TLS_client_method =
        reinterpret_cast<const SSL_METHOD* (*)()>(load("TLS_client_method"));
    out.SSL_CTX_new = reinterpret_cast<SSL_CTX* (*)(const SSL_METHOD*)>(load("SSL_CTX_new"));
    out.SSL_CTX_free = reinterpret_cast<void (*)(SSL_CTX*)>(load("SSL_CTX_free"));
    out.SSL_CTX_set_verify =
        reinterpret_cast<int (*)(SSL_CTX*, int, void*)>(load("SSL_CTX_set_verify"));
    out.SSL_CTX_set_default_verify_paths =
        reinterpret_cast<int (*)(SSL_CTX*)>(load("SSL_CTX_set_default_verify_paths"));
    out.SSL_CTX_load_verify_locations =
        reinterpret_cast<int (*)(SSL_CTX*, const char*, const char*)>(
            load("SSL_CTX_load_verify_locations"));
    out.SSL_CTX_set_min_proto_version =
        reinterpret_cast<int (*)(SSL_CTX*, int)>(load("SSL_CTX_set_min_proto_version"));
    out.SSL_CTX_set_max_proto_version =
        reinterpret_cast<int (*)(SSL_CTX*, int)>(load("SSL_CTX_set_max_proto_version"));
    // 宏形态：OpenSSL 3 里 set_min/max_proto_version 只是宏，dlsym 拿不到；
    // 用与头文件宏逐字等价的 ctrl 自由函数补上（BoringSSL 用真函数）。
    if (out.SSL_CTX_set_min_proto_version == nullptr &&
        core::tls_compat::CanEmulateProtoVersionMacros(out.SSL_CTX_ctrl != nullptr)) {
      out.SSL_CTX_set_min_proto_version = &SslCtxSetMinProtoVersion;
    }
    if (out.SSL_CTX_set_max_proto_version == nullptr &&
        core::tls_compat::CanEmulateProtoVersionMacros(out.SSL_CTX_ctrl != nullptr)) {
      out.SSL_CTX_set_max_proto_version = &SslCtxSetMaxProtoVersion;
    }
    out.SSL_new = reinterpret_cast<SSL* (*)(SSL_CTX*)>(load("SSL_new"));
    out.SSL_free = reinterpret_cast<void (*)(SSL*)>(load("SSL_free"));
    out.SSL_set_fd = reinterpret_cast<int (*)(SSL*, int)>(load("SSL_set_fd"));
    out.SSL_connect = reinterpret_cast<int (*)(SSL*)>(load("SSL_connect"));
    out.SSL_shutdown = reinterpret_cast<int (*)(SSL*)>(load("SSL_shutdown"));
    out.SSL_read = reinterpret_cast<int (*)(SSL*, void*, int)>(load("SSL_read"));
    out.SSL_write =
        reinterpret_cast<int (*)(SSL*, const void*, int)>(load("SSL_write"));
    out.SSL_get_error = reinterpret_cast<int (*)(const SSL*, int)>(load("SSL_get_error"));
    // 主机名：set1_host 只有 BoringSSL 有；OpenSSL 3 走 get0_param + verify_param。
    out.SSL_set1_host = reinterpret_cast<int (*)(SSL*, const char*)>(load("SSL_set1_host"));
    out.SSL_get0_param = reinterpret_cast<void* (*)(SSL*)>(load("SSL_get0_param"));
    out.X509_VERIFY_PARAM_set1_host =
        reinterpret_cast<int (*)(void*, const char*, unsigned long)>(
            load_any("X509_VERIFY_PARAM_set1_host"));
    // SNI：OpenSSL 宏 `SSL_set_tlsext_host_name(s,n) = SSL_ctrl(s, SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, (void*)n)`
    out.SSL_set_tlsext_host_name =
        reinterpret_cast<int (*)(SSL*, const char*)>(load("SSL_set_tlsext_host_name"));
    if (out.SSL_set_tlsext_host_name == nullptr &&
        core::tls_compat::CanEmulateSniMacro(out.SSL_ctrl != nullptr)) {
      out.SSL_set_tlsext_host_name = &SslSetTlsextHostName;
    }
    // ALPN 可选：老版本 BoringSSL 没有它。拿不到就跳过，不影响其它功能。
    out.SSL_set_alpn_protos =
        reinterpret_cast<int (*)(SSL*, const unsigned char*, unsigned int)>(
            load("SSL_set_alpn_protos"));
    out.SSL_get_verify_result =
        reinterpret_cast<long (*)(const SSL*)>(load("SSL_get_verify_result"));
    out.X509_verify_cert_error_string =
        reinterpret_cast<const char* (*)(long)>(
            crypto != nullptr ? ::dlsym(crypto, "X509_verify_cert_error_string") : nullptr);
    // 对端证书：OpenSSL 3 里 `SSL_get_peer_certificate` 是宏（= SSL_get1_peer_certificate），
    // dlsym 拿不到旧名；BoringSSL 只有旧名。两个都试，语义统一为「返回新引用」。
    out.SSL_get_peer_certificate = reinterpret_cast<void* (*)(SSL*)>(
        load("SSL_get1_peer_certificate") != nullptr ? load("SSL_get1_peer_certificate")
                                                 : load("SSL_get_peer_certificate"));
    out.X509_get_subject_name =
        reinterpret_cast<void* (*)(const void*)>(load("X509_get_subject_name"));
    out.X509_NAME_oneline =
        reinterpret_cast<const char* (*)(const void*, char*, int)>(
            crypto != nullptr ? ::dlsym(crypto, "X509_NAME_oneline") : nullptr);
    out.X509_free = reinterpret_cast<void (*)(void*)>(
        crypto != nullptr ? ::dlsym(crypto, "X509_free") : nullptr);
    out.i2d_X509 = reinterpret_cast<int (*)(const void*, unsigned char**)>(load("i2d_X509"));
    out.BIO_new_file =
        reinterpret_cast<void* (*)(const char*, const char*)>(
            crypto != nullptr ? ::dlsym(crypto, "BIO_new_file") : nullptr);
    out.BIO_free = reinterpret_cast<int (*)(void*)>(
        crypto != nullptr ? ::dlsym(crypto, "BIO_free") : nullptr);
    out.PEM_read_bio_X509 =
        reinterpret_cast<void* (*)(void*, void**, void*, void*)>(
            crypto != nullptr ? ::dlsym(crypto, "PEM_read_bio_X509") : nullptr);
    out.ERR_get_error = reinterpret_cast<unsigned long (*)()>(load("ERR_get_error"));
    out.ERR_error_string_n =
        reinterpret_cast<void (*)(unsigned long, char*, std::size_t)>(load("ERR_error_string_n"));
    // libcrypto 的符号：X509_* 在 crypto 里，不在 ssl 里。
    // 「必需符号」清单：逐项检查并把缺失的名字拼进 detail ——
    // 只报「symbols incomplete」曾经让人无从下手（HarmonyOS 实测）。
    const std::vector<std::pair<const char*, const void*>> needs = {
      {"TLS_client_method", (const void*)(void (*)())out.TLS_client_method},
      {"SSL_CTX_new", (const void*)(void (*)())out.SSL_CTX_new},
      {"SSL_CTX_free", (const void*)(void (*)())out.SSL_CTX_free},
      {"SSL_CTX_set_verify", (const void*)(void (*)())out.SSL_CTX_set_verify},
      {"SSL_CTX_set_default_verify_paths", (const void*)(void (*)())out.SSL_CTX_set_default_verify_paths},
      {"SSL_new", (const void*)(void (*)())out.SSL_new},
      {"SSL_free", (const void*)(void (*)())out.SSL_free},
      {"SSL_set_fd", (const void*)(void (*)())out.SSL_set_fd},
      {"SSL_connect", (const void*)(void (*)())out.SSL_connect},
      {"SSL_shutdown", (const void*)(void (*)())out.SSL_shutdown},
      {"SSL_read", (const void*)(void (*)())out.SSL_read},
      {"SSL_write", (const void*)(void (*)())out.SSL_write},
      {"SSL_get_error", (const void*)(void (*)())out.SSL_get_error},
      {"SSL_get_verify_result", (const void*)(void (*)())out.SSL_get_verify_result},
    };
    std::string missing;
    for (const auto& n : needs) {
      if (n.second == nullptr) missing += (missing.empty() ? "" : ",") + std::string(n.first);
    }
    // 主机名校验是**硬性**要求：两条路都没有就必须拒绝加载（绝不退化到「只校验链」）。
    if (VerifyHostNameApi(out) == 0) missing += (missing.empty() ? "" : ",") + std::string("hostname-verify");
    out.ok = missing.empty();
    if (!out.ok) {
      out.detail = std::string("symbols incomplete: missing=[") + missing + "]; " + last_error;
    }
    return out;
  }();
  return api;
}

const Api& Get();  // 定义在上面的 Loader 单例里；这里前向声明给下面的宏等价函数用。

/// 与 OpenSSL 头文件里的宏展开逐字等价的三个常量。
constexpr int kSslCtrlSetMinProtoVersion = 123;  // SSL_CTRL_SET_MIN_PROTO_VERSION
constexpr int kSslCtrlSetMaxProtoVersion = 124;  // SSL_CTRL_SET_MAX_PROTO_VERSION
constexpr int kSslCtrlSetTlsextHostName = 55;    // SSL_CTRL_SET_TLSEXT_HOSTNAME
constexpr long kTlsextServerName = 0;            // TLSEXT_NAMETYPE_host_name


/// 宏版本 `SSL_CTX_set_min_proto_version(ctx, v)` 的实现。
int SslCtxSetMinProtoVersion(SSL_CTX* ctx, int v) {
  const Api& api = Get();
  return (api.SSL_CTX_ctrl != nullptr &&
          api.SSL_CTX_ctrl(ctx, kSslCtrlSetMinProtoVersion, v, nullptr) > 0)
             ? 1
             : 0;
}

int SslCtxSetMaxProtoVersion(SSL_CTX* ctx, int v) {
  const Api& api = Get();
  return (api.SSL_CTX_ctrl != nullptr &&
          api.SSL_CTX_ctrl(ctx, kSslCtrlSetMaxProtoVersion, v, nullptr) > 0)
             ? 1
             : 0;
}

/// 宏版本 `SSL_set_tlsext_host_name(s, n)` 的实现。
int SslSetTlsextHostName(SSL* s, const char* name) {
  const Api& api = Get();
  return (api.SSL_ctrl != nullptr &&
          api.SSL_ctrl(s, kSslCtrlSetTlsextHostName, kTlsextServerName,
                       const_cast<char*>(name)) > 0)
             ? 1
             : 0;
}


/// 主机名校验的实现路径（两代库各有一条，两条都不可用即视为加载失败）。
enum HostNamePath {
  kHostNameNone = 0,   ///< 没有任何可用路径 —— 不能退化成「只校验链」。
  kHostNameSet1 = 1,    ///< SSL_set1_host（BoringSSL 专有）。
  kHostNameVerifyParam = 2,  ///< SSL_get0_param + X509_VERIFY_PARAM_set1_host（两代通用）。
};
int VerifyHostNameApi(const Api& api) {
  // 判定逻辑收在 include/dsh/core/tls_runtime_compat.h（可脱离 dlopen 单测）。
  switch (core::tls_compat::ResolveHostNamePath(api.SSL_set1_host != nullptr,
                                                api.SSL_get0_param != nullptr,
                                                api.X509_VERIFY_PARAM_set1_host != nullptr)) {
    case core::tls_compat::HostNamePath::kSet1Host: return kHostNameSet1;
    case core::tls_compat::HostNamePath::kVerifyParam: return kHostNameVerifyParam;
    case core::tls_compat::HostNamePath::kNone:
    default: return kHostNameNone;
  }
}

/// 给一条连接设主机名（校验用，不是 SNI）。返回 false = 设置失败（必须断开）。
/// 两条路径的语义一致：握手时对端证书的 SAN/CN 必须匹配该名字。
bool SetHostNameForVerify(const Api& api, SSL* ssl, const std::string& host, std::string* why) {
  switch (VerifyHostNameApi(api)) {
    case kHostNameSet1:
      if (api.SSL_set1_host(ssl, host.c_str()) != 1) {
        if (why != nullptr) *why = "SSL_set1_host 失败";
        return false;
      }
      return true;
    case kHostNameVerifyParam: {
      void* param = api.SSL_get0_param(ssl);
      if (param == nullptr) {
        if (why != nullptr) *why = "SSL_get0_param 返回空";
        return false;
      }
      if (api.X509_VERIFY_PARAM_set1_host(param, host.c_str(), host.size()) != 1) {
        if (why != nullptr) *why = "X509_VERIFY_PARAM_set1_host 失败";
        return false;
      }
      return true;
    }
    default:
      if (why != nullptr) *why = "运行库不支持主机名校验（绝不关闭校验）";
      return false;
  }
}

/// 取最近一条 OpenSSL 错误文本（诊断用；没装 libcrypto 时退化成空串）。
std::string LastError(const Api& api) {
  if (api.ERR_get_error == nullptr) return std::string();
  const unsigned long code = api.ERR_get_error();
  if (code == 0) return std::string();
  if (api.ERR_error_string_n == nullptr) return std::string();
  char buf[256] = {0};
  api.ERR_error_string_n(code, buf, sizeof(buf));
  return std::string(buf);
}

/// errno 的可读描述。err == 0 不是「成功」，而是本次 SSL 调用没有设置 errno：
/// 对端只是关了 TCP、没有系统调用失败时就是这样（纯 EOF）。
std::string ErrnoText(int err) {
  if (err == 0) return "0(未设置: 对端未发 close_notify 就关闭了 TCP)";
  return std::to_string(err) + "(" + std::strerror(err) + ")";
}

/// 组装 SSL 读写失败的完整诊断：SSL 错误码 + errno + ERR 队列，三路都带上。
/// 为什么必须三路：SSL_ERROR_SYSCALL 的场景下 ERR_get_error() 经常返回 0，
/// 只报它就会得到空的 "TLS 读取失败 ()"（线上报错正是这样），完全无法判断
/// 到底是证书问题、协议错误，还是对端把连接关了。
std::string DescribeIoError(const Api& api, int ssl_err, int sys_errno, int ret) {
  std::string out =
      "ssl_err=" + std::to_string(ssl_err) + "(" + SslErrorName(ssl_err) + ")";
  if (ret < 0) out += ", ret=" + std::to_string(ret);
  out += ", errno=" + ErrnoText(sys_errno);
  const std::string ossl = LastError(api);
  out += ", openssl=";
  out += ossl.empty() ? std::string("<ERR 队列为空: 无协议层错误>") : ossl;
  return out;
}

/// 数一个 PEM 文件里有几段证书。
///
/// 为什么需要这个数：BoringSSL 的 SSL_CTX_load_verify_locations 对「能解析但
/// 证书很少」的文件同样返回 1，所以加载成功不等于信任库可用。把张数报出来，
/// 用户一眼能看出是不是只有几张（比如只导出了系统 CA、漏了用户安装的根证书）。
std::size_t CountPemCertificates(const std::string& path) {
  std::ifstream in(path);
  if (!in) return 0;
  std::size_t count = 0;
  std::string line;
  static const std::string kBegin = "-----BEGIN CERTIFICATE-----";
  while (std::getline(in, line)) {
    if (line.compare(0, kBegin.size(), kBegin) == 0) ++count;
  }
  return count;
}

/// 读一个 PEM 文件里的全部证书，转成 DER 字节串。
///
/// 为什么不是「把文件塞进信任库就完事」：桥接给的是**自签叶子**证书
/// （lan-bridge/tools/make-cert.mjs 生成，basicConstraints=CA:FALSE）。
/// BoringSSL 的链校验拒绝「非 CA 证书作为签发者」，实测把这张证书用
/// SSL_CTX_load_verify_locations 载入后握手仍失败（verify=18/20）。
/// 而「钉住自签证书」的正确语义本来就**不是**做链校验，而是
/// 「对端出示的证书必须逐字节等于我钉住的这张」——这也正是
/// 局域网桥接的设计：首次配对时信任这张证书，之后只认它。
std::vector<std::string> ReadPemCertificatesDer(const std::string& path, const Api& api) {
  std::vector<std::string> out;
  if (api.BIO_new_file == nullptr || api.PEM_read_bio_X509 == nullptr ||
      api.i2d_X509 == nullptr || api.BIO_free == nullptr) {
    return out;
  }
  void* bio = api.BIO_new_file(path.c_str(), "r");
  if (bio == nullptr) return out;
  for (;;) {
    void* cert = api.PEM_read_bio_X509(bio, nullptr, nullptr, nullptr);
    if (cert == nullptr) break;
    // i2d_X509 的长度探测方式是「先传 nullptr 取长度」，BoringSSL 也支持。
    const int len = api.i2d_X509(cert, nullptr);
    if (len > 0) {
      std::string der(static_cast<std::size_t>(len), '\0');
      unsigned char* p = reinterpret_cast<unsigned char*>(der.data());
      const int written = api.i2d_X509(cert, &p);
      if (written == len) out.push_back(std::move(der));
    }
    if (api.X509_free != nullptr) api.X509_free(cert);
  }
  api.BIO_free(bio);
  return out;
}

/// 把校验码翻成人话，并带出对端证书的主体。
///
/// 为什么要把证书主体打出来：用户看到 `verify=65` 无从下手，但看到
/// "对端证书是 CN=Proxy CA, O=xxx" 就能判断「这是公司代理的根证书，
/// 装进信任库即可」。只报数字等于让用户去查 OpenSSL 错误码表。
std::string DescribeVerifyFailure(const Api& api, long verify, void* ssl,
                                  const std::string& host) {
  std::string out = "TLS 证书校验失败 (verify=" + std::to_string(verify);
  if (api.X509_verify_cert_error_string != nullptr) {
    out += " " + std::string(api.X509_verify_cert_error_string(verify));
  }
  out += ", host=" + host + ")";
  // 把「校验码 -> 该动哪里」写出来：用户拿到 verify=20 与 verify=2 的处置
  // 完全不同（前者是信任库缺根证书，后者是对端没把中间证书发全），
  // 只报数字等于让人去查 OpenSSL 错误码表。
  switch (verify) {
    case 2:   // X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT
      out += "；对端只发了叶子证书，缺中间证书（换网络或让服务端补齐）";
      break;
    case 18:  // X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT
      out += "；对端用的是自签名证书（企业内网常见，需要把它的根证书装进信任库）";
      break;
    case 19:  // X509_V_ERR_SELF_SIGNED_CERT_IN_CHAIN
      out += "；链里有自签名证书（多为代理/中间盒插入，需要装它的根证书）";
      break;
    case 20:  // X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY
      out += "；本机信任库里找不到签发这张证书的根（装根证书，或检查 CA 导出是否为空）";
      break;
    case 21:  // X509_V_ERR_UNABLE_TO_VERIFY_LEAF_SIGNATURE
      out += "；叶子证书的签名链一张都验不过（通常是信任库为空）";
      break;
    case 27:  // X509_V_ERR_CERT_UNTRUSTED
      out += "；该证书被显式标记为不受信任";
      break;
    case 62:  // BoringSSL: Hostname mismatch
      out += "；证书本身可验，但**不是发给这个域名的**（主机别名/改写域名导致）";
      break;
    default:
      break;
  }
  // 对端证书主体（诊断关键信息）。
  if (ssl != nullptr && api.SSL_get_peer_certificate != nullptr &&
      api.X509_get_subject_name != nullptr && api.X509_NAME_oneline != nullptr) {
    void* cert = api.SSL_get_peer_certificate(ssl);
    if (cert != nullptr) {
      void* name = api.X509_get_subject_name(cert);
      char line[512] = {0};
      if (name != nullptr) api.X509_NAME_oneline(name, line, sizeof(line));
      if (line[0] != '\0') out += "；对端证书: " + std::string(line);
      ReleasePeerCert(api, cert);
    }
  }
  return out;
}

/// 释放对端证书引用。OpenSSL 3 的 `SSL_get1_peer_certificate` 与 BoringSSL 的旧名
/// **都返回新引用**（内部做了 up_ref），所以取到就必须 X509_free，否则每次握手泄漏一个 X509。
void ReleasePeerCert(const Api& api, void* cert) {
  if (cert != nullptr && api.X509_free != nullptr) api.X509_free(cert);
}

}  // namespace tls

/// TLS 之上的 Connection：包住一条已建立 TCP 的 fd，读写都过 SSL。
class TlsConnection final : public Connection {
 public:
  TlsConnection(UniqueSocket sock, std::string peer)
      : sock_(std::move(sock)), peer_(std::move(peer)) {}

  ~TlsConnection() override { Close(); }

  /// 信任库的装载结果，供报错时带上。
  ///
  /// 为什么必须带出去：握手失败的两种原因（信任库为空 / 证书链不对）在
  /// 用户侧表现完全一样，但处置方法不同。只说「证书校验失败」等于让人
  /// 去猜自己该装根证书还是换网络。
  const std::string& ca_note() const { return ca_note_; }

  /// 在已连通的 fd 上完成 TLS 握手。
  /// @param host 用于 SNI 与证书主机名校验的域名。
  /// @param ca_file 钉住的自签证书（PEM）；非空时改走「逐字节比对」而非链校验，
  ///        语义与理由见下方 pin_mode 处的注释，以及 net.h 的 ConnectOptions::ca_file。
  Status Handshake(const std::string& host, const std::string& ca_file) {
    const tls::Api& api = tls::Get();
    if (!api.ok) {
      return Status::Error(ErrorCode::kUnsupported,
                           "TLS 不可用：无法加载 libssl.so（" + api.detail + "）");
    }
    ctx_ = api.SSL_CTX_new(api.TLS_client_method());
    if (ctx_ == nullptr) {
      return Status::Error(ErrorCode::kTransport, "TLS: SSL_CTX_new 失败 " + tls::LastError(api));
    }
    // 校验对端证书 + 使用系统 CA 目录。Android 的 cacerts 是 openssl 哈希命名，
    // 正好能被 set_default_verify_paths 读到。
    // 诊断开关：只在探针/排障时用（DSH_TLS_INSECURE=1），
    // 用来区分「TLS 通道本身不通」和「证书链/主机名校验不过」。
    // 生产路径不会设置这个变量；默认始终是 VERIFY_PEER。
    const char* insecure = ::getenv("DSH_TLS_INSECURE");
    const bool skip_verify = insecure != nullptr && insecure[0] == '1';
    // pin 模式下内建链校验必然失败（对端是自签叶子），所以必须关掉它，
    // 否则握手根本走不下去；安全性由握手后的逐字节比对接手（等价替代，不是放弃）。
    const bool pin_mode = !ca_file.empty();
    api.SSL_CTX_set_verify(
        ctx_, (skip_verify || pin_mode) ? 0 /* SSL_VERIFY_NONE */ : tls::kSslVerifyPeer,
        nullptr);
    // Android 的根证书不在 OpenSSL 的默认路径下：默认路径是 /etc/ssl/certs
    // （Linux）与 /usr/local/ssl（自编译），而 Android 把系统 CA 放在
    // /system/etc/security/cacerts，且是「哈希命名的单文件」布局。
    // 只调 set_default_verify_paths 会拿到空信任库，于是每个 https 都报
    // verify=19/20（unable to get local issuer）。这里按候选目录逐个尝试。
    bool ca_loaded = false;
    // 信任库来源与张数：报错时要能说清「库是空的」还是「库有 N 张但链不对」。
    std::size_t ca_cert_count = 0;
    std::string ca_source;
    // ---- 钉住证书（局域网桥接）----
    //
    // 语义不是「把这张证书当 CA 去做链校验」，而是「对端出示的证书必须
    // 逐字节等于我钉住的这张」。理由（实测）：桥接证书是自签叶子
    // （lan-bridge/tools/make-cert.mjs，basicConstraints=CA:FALSE），
    // BoringSSL 不肯用非 CA 证书作签发者，把它塞进 SSL_CTX 的信任库后
    // 握手仍报 verify=18/20 —— 也就是说「载入成功」既不代表可信也不代表
    // 可用。所以这里走 PKIX 校验之外的独立路径：
    //   1) 关掉内建链校验（SSL_VERIFY_NONE），但**不放弃**校验：校验改由
    //      下面的分步逻辑自己做，等价于「用一把定死的钥匙」，比系统 CA 更严；
    //   2) 握手完成后取对端证书，与钉住的 DER 列表逐条比对；
    //   3) 不相等就报错并断开。主机名（SNI/SSL_set1_host）照常生效。
    //
    // 为什么不能用 X509_verify_cert 自己做一遍：那会把「自签叶子」判成
    // 未受信任（这正是 BoringSSL 的行为）；逐字节比对才是这个场景的真语义。
    if (pin_mode) {
      pinned_der_ = tls::ReadPemCertificatesDer(ca_file, api);
      if (pinned_der_.empty()) {
        return Status::Error(
            ErrorCode::kTransport,
            "TLS: 钉住的证书文件无效（读不到 PEM 证书）: " + ca_file +
                (api.BIO_new_file == nullptr || api.PEM_read_bio_X509 == nullptr
                     ? "；本机 libcrypto 缺 BIO/PEM 符号，无法读取钉住证书"
                     : ""));
      }
      ca_loaded = true;
      ca_cert_count = pinned_der_.size();
      ca_source = "pinned=" + ca_file + " (" + std::to_string(ca_cert_count) + " 张，逐字节比对)";
    }
    if (!ca_loaded && api.SSL_CTX_load_verify_locations != nullptr) {
      // Android 14+ 把 CA 迁到了 conscrypt apex，两个目录都要试。
      // 目录形式要求 OpenSSL 的 subject-hash 命名；Android 的 cacerts 恰好
      // 是这个布局（01419da9.0 之类），所以目录加载应该能成。
      static constexpr const char* kCaDirs[] = {
          "/apex/com.android.conscrypt/cacerts",
          "/system/etc/security/cacerts",
          "/data/misc/keychain/cacerts-added",
      };
      const bool trace = ::getenv("DSH_TLS_TRACE") != nullptr;

      // 顺序很重要：**先文件后目录**。
      //
      // Android 的 libssl.so 是 BoringSSL，它的 X509_NAME_hash（目录里那些
      // 01419da9.0 文件名）用 SHA-1 over 特定编码；而 OpenSSL 3 用不同的
      // 规范化。两者算出的 hash 不同，于是「按目录加载」在 BoringSSL 上
      // 返回成功却一个证书都没进信任库——表现为每个 https 都 verify=20
      // （实测确认：dir 加载返回 1，但后续校验全部失败）。
      //
      // 拼接成单个 PEM 再按文件加载不依赖 hash，BoringSSL 能正确解析全部证书。
      const std::string bundle = CaBundlePath();
      if (!bundle.empty()) {
        const int rc = api.SSL_CTX_load_verify_locations(ctx_, bundle.c_str(), nullptr);
        const std::size_t n = tls::CountPemCertificates(bundle);
        if (trace) {
          std::fprintf(stderr, "[tls] load bundle '%s' -> %d, certs=%zu\n", bundle.c_str(), rc, n);
        }
        if (n > 0) ca_source = "bundle=" + bundle + " (" + std::to_string(n) + " 张)";
        if (rc == 1 && n > 0) ca_cert_count = n;
        if (rc == 1) ca_loaded = true;
        if (rc == 1 && n == 0) {
          // BoringSSL 对空/无证书文件也可能回 1：此时不能当成「有信任库」。
          ca_loaded = false;
        }
      }

      // 退路：目录形式（对真正的 OpenSSL 有效，比如桌面 Linux）。
      if (!ca_loaded) {
        for (const char* dir : kCaDirs) {
          const int rc = api.SSL_CTX_load_verify_locations(ctx_, nullptr, dir);
          if (trace) {
            std::fprintf(stderr, "[tls] load dir %s -> %d\n", dir, rc);
          }
          if (rc == 1) {
            ca_loaded = true;
            ca_source = std::string("dir=") + dir;
            break;
          }
        }
      }
    }
    if (!ca_loaded) {
      // 非 Android（Linux/macOS）时才走默认路径。
      api.SSL_CTX_set_default_verify_paths(ctx_);
      ca_source = "默认路径（set_default_verify_paths）";
    }
    // 记录信任库状态：握手失败时这段文本会一起出现在报错里。
    ca_note_ = ca_loaded
        ? ("信任库=" + ca_source +
           (ca_cert_count > 0 ? "，已载入 " + std::to_string(ca_cert_count) + " 张证书" : ""))
        : std::string("信任库为空：系统 CA 与用户 CA 都没载入成功（"
                      "https 请求必然校验失败，需要在设置里重装或修复 CA 导出）");
    if (api.SSL_CTX_set_min_proto_version != nullptr) {
      api.SSL_CTX_set_min_proto_version(ctx_, 0x0303);  // TLS1_2_VERSION
    }
    // 诊断开关：DSH_TLS_MAX_12=1 时把上限定到 TLS 1.2。
    //
    // 为什么需要它：部分 VPN / TLS 中间盒处理不了 TLS 1.3 的 key_share 扩展，
    // 会在握手期直接断 TCP（对端「没发 close_notify 就关了」，errno=0）。
    // 此时降到 1.2 能通，就是中间盒的问题而不是证书/服务端的问题 ——
    // 这是唯一能把这两者区分开的实测手段。
    if (::getenv("DSH_TLS_MAX_12") != nullptr &&
        api.SSL_CTX_set_max_proto_version != nullptr) {
      api.SSL_CTX_set_max_proto_version(ctx_, 0x0303);
    }
    ssl_ = api.SSL_new(ctx_);
    if (ssl_ == nullptr) {
      return Status::Error(ErrorCode::kTransport, "TLS: SSL_new 失败 " + tls::LastError(api));
    }
    if (api.SSL_set_fd(ssl_, sock_.get()) != 1) {
      return Status::Error(ErrorCode::kTransport, "TLS: SSL_set_fd 失败");
    }
    // SNI 必须先发：服务器（尤其 Cloudflare 这种多租户）拿不到 SNI 就不知道该
    // 出示哪张证书，结果是不给证书或给伪证书，客户端侧表现为 verify=65。
    // 之前只调 SSL_set1_host（那是**校验**主机名，不是发送 SNI），踩过这个坑：
    // 实测对端返回 "No SNI provided - please fix your client."。
    if (!host.empty() && api.SSL_set_tlsext_host_name != nullptr) {
      if (api.SSL_set_tlsext_host_name(ssl_, host.c_str()) != 1) {
        return Status::Error(ErrorCode::kTransport, "TLS: 设置 SNI 失败");
      }
    }
    // ALPN：必须发，且必须在 SSL_connect 之前。
    //
    // 为什么这条关键：系统栈（OkHttp / 浏览器 / 任何 curl）默认都会在
    // ClientHello 里带 ALPN 扩展。本内核早先不发这一段，实测同一个域名
    // 「别的 App 正常、只有本 App 握不上手」，报错是
    //   TLS 握手失败 (ssl_err=5(syscall), errno=0)
    // 即**对端在握手期间直接关 TCP**（不是证书问题）。把 ALPN 补上后与
    // 系统栈的 ClientHello 形状一致。
    //
    // 只声明 http/1.1：本内核的请求是按 HTTP/1.1 手写报文发的（见
    // openai.cc 的 BuildRequestHead，固定 "HTTP/1.1" + Connection: close），
    // 声明 h2 会让部分服务端切到 HTTP/2 帧格式，而这里解析不了 —— 那会
    // 变成更难查的问题。
    if (api.SSL_set_alpn_protos != nullptr && ::getenv("DSH_TLS_NO_ALPN") == nullptr) {
      // wire 格式：「长度前缀 + 名字」串。
      static const unsigned char kAlpn[] = {8, 'h','t','t','p','/','1','.','1'};
      (void)api.SSL_set_alpn_protos(ssl_, kAlpn, sizeof(kAlpn));
    }
    // 主机名校验：不设的话只校验链，不校验「证书是不是发给这个域名的」。
    // BoringSSL 走 SSL_set1_host；OpenSSL 3 没有该符号，走 SSL_get0_param +
    // X509_VERIFY_PARAM_set1_host。两条都不可用时 Loader 已经拒绝加载，
    // 这里再兜一层：**绝不**退化到「只校验链」。
    if (!host.empty()) {
      std::string why;
      if (!tls::SetHostNameForVerify(api, ssl_, host, &why)) {
        return Status::Error(ErrorCode::kTransport, "TLS: 主机名校验设置失败（" + why + "）");
      }
    }
    // 握手总时限（墙钟）。为什么必须有：下面的 WaitOne 超时返回 0（就绪）还是 0
    // （超时）在旧代码里被当成同一个「继续循环」——对端 accept 后既不回 TLS 帧
    // 也不关连接时（静默丢弃 ClientHello 的中间盒就是这种形态），循环会**永远**
    // 转下去，10 秒/次的 poll 超时形同虚设（实测：tls_handshake_fail_probe silent
    // 跑满 40 秒外部 timeout 仍未返回）。这里给握手加一个总墙钟预算，
    // 超了按 kTransport 报错并带上三路诊断，让调用方看到「握手超时」而不是卡死。
    const auto handshake_start = std::chrono::steady_clock::now();
    const int handshake_budget_ms = 30000;
    for (;;) {
      // 同 ReadSome：SYSCALL 判定依赖 errno，必须每次先清零，否则读到残留值
      // 会把「对端握手期间关连接」误判成 EIO 之类的真故障。
      errno = 0;
      const int rc = api.SSL_connect(ssl_);
      if (rc == 1) break;
      const int err = api.SSL_get_error(ssl_, rc);
      const int sys_errno = errno;
      if (err == tls::kSslErrorWantRead || err == tls::kSslErrorWantWrite) {
        const bool for_write = err == tls::kSslErrorWantWrite;
        int wait_err = 0;
        // 单次 poll 用剩余预算，避免「每次 10 秒」把总时限拉长。
        const long long elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                                      std::chrono::steady_clock::now() - handshake_start)
                                      .count();
        const long long left = static_cast<long long>(handshake_budget_ms) - elapsed;
        if (left <= 0) {
          std::string msg = "TLS 握手超时 (" + std::to_string(handshake_budget_ms) +
                            "ms 内未完成)，最后状态: " +
                            tls::DescribeIoError(api, err, sys_errno, rc);
          if (!ca_note_.empty()) msg += "；" + ca_note_;
          return Status::Error(ErrorCode::kTransport, msg);
        }
        const int wait_ms = static_cast<int>(left < 10000 ? left : 10000);
        const int ready = WaitOne(sock_.get(), for_write, wait_ms, &wait_err);
        if (ready < 0) {
          return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
        }
        // ready == 0 是「本次 poll 超时」，不是就绪：交给循环头的时间预算判定，
        // 不要像旧代码那样直接 continue（那会在对端静默时无限重试）。
        continue;
      }
      // ---- 握手失败时的归因 ----
      //
      // 这里有一条实测出来的硬规则：**握手一旦失败，SSL_get_verify_result()
      // 的返回值完全不可信**。
      //
      // BoringSSL（Android 系统的 libssl.so 就是它）把「校验从未执行」编码成
      // 非 0 值。实测（emulator-5554，同一 dlopen 路径）：
      //   * 刚 SSL_new 出来、一次握手都没做 → SSL_get_verify_result = 65
      //     ("Invalid certificate verification context")；
      //   * 把 TLS 握手故意打到一个只讲 HTTP 的端口（1.1.1.1:80）→ 握手失败
      //     ssl_err=1，verify 仍返回 65。
      // 也就是说 65 表示「没有校验上下文」，不是「证书校验失败」。
      //
      // 旧实现先读 verify、非 0 就报「TLS 证书校验失败」，于是**所有**握手失败
      // （对端掐断、SNI 被中间设备干扰、协议版本被拒、端口根本不说 TLS…）
      // 全被误诊成证书问题，真正可诊断的 ssl_err/errno/ERR 三路信息永远打不出来。
      //
      // 因此：握手失败时只报三路诊断，绝不拿 verify 下结论；verify 只在
      // **握手成功之后**（见函数末尾）才参与判断。
      std::string why =
          "TLS 握手失败 (" + tls::DescribeIoError(api, err, sys_errno, rc) + ")";
      if (!ca_note_.empty()) why += "；" + ca_note_;
      const long verify_probe = api.SSL_get_verify_result(ssl_);
      if (verify_probe != 0) {
        // 明确标注「不可信」，避免又被当成证书结论。
        why += "；握手未完成，verify=" + std::to_string(verify_probe) +
               " 是未校验的占位值，不代表证书有问题";
      }
      return Status::Error(ErrorCode::kTransport, why);
    }
    if (::getenv("DSH_TLS_TRACE") != nullptr && api.SSL_get_peer_certificate != nullptr &&
        api.X509_get_subject_name != nullptr && api.X509_NAME_oneline != nullptr) {
      void* cert = api.SSL_get_peer_certificate(ssl_);
      if (cert != nullptr) {
        void* name = api.X509_get_subject_name(cert);
        char line[512] = {0};
        if (name != nullptr) api.X509_NAME_oneline(name, line, sizeof(line));
        std::fprintf(stderr, "[tls] peer subject: %s\n", line);
        ReleasePeerCert(api, cert);
      }
    }
    // ---- 钉住模式：逐字节比对对端证书 ----
    //
    // 内建链校验在 pin 模式下是关掉的，所以这里必须补上「对端是谁」的判断；
    // 漏了这一步等于 ca_file 配了也没用（任何自签证书都能连上）。
    if (pin_mode) {
      void* peer = api.SSL_get_peer_certificate != nullptr
                       ? api.SSL_get_peer_certificate(ssl_)
                       : nullptr;
      if (peer == nullptr) {
        return Status::Error(
            ErrorCode::kTransport,
            "TLS: 钉住模式取不到对端证书（对端没出示证书？）；" + ca_note_);
      }
      bool matched = false;
      if (api.i2d_X509 != nullptr) {
        // 已经持有 X509*，直接序列化；不再走 ReadPemCertificatesDer 的文件路径。
        const int len = api.i2d_X509(peer, nullptr);
        if (len > 0) {
          std::string der(static_cast<std::size_t>(len), '\0');
          unsigned char* p = reinterpret_cast<unsigned char*>(der.data());
          if (api.i2d_X509(peer, &p) == len) {
            for (const std::string& pinned : pinned_der_) {
              if (pinned == der) {
                matched = true;
                break;
              }
            }
          }
        }
      }
      // 主体打出来供排障（pin 失败时这是最有用的那行）。
      std::string subject;
      if (api.X509_get_subject_name != nullptr && api.X509_NAME_oneline != nullptr) {
        void* name = api.X509_get_subject_name(peer);
        char line[512] = {0};
        if (name != nullptr) api.X509_NAME_oneline(name, line, sizeof(line));
        subject = line;
      }
      ReleasePeerCert(api, peer);
      if (!matched) {
        return Status::Error(
            ErrorCode::kTransport,
            "TLS: 对端证书不是钉住的那张（逐字节比对失败）" +
                (subject.empty() ? std::string() : ("；对端证书: " + subject)) + "；" + ca_note_);
      }
    }
    // 握手已成功（rc==1）：此时 verify 才有意义 —— 校验真的跑过了。
    // pin 模式下 verify 恒为 0（内建校验被关掉），不参与判断。
    if (!skip_verify && !pin_mode) {
      const long verify = api.SSL_get_verify_result(ssl_);
      if (verify != 0) {
        std::string msg = tls::DescribeVerifyFailure(api, verify, ssl_, host);
        if (!ca_note_.empty()) msg += "；" + ca_note_;
        return Status::Error(ErrorCode::kTransport, msg);
      }
    }
    return Status();
  }

  Status ReadSome(void* buf, std::size_t n, std::size_t* out_n) override {
    return ReadImpl(buf, n, out_n, /*timeout_ms=*/0);
  }

  /// 带截止时间的读（契约见 include/dsh/core/net.h 的四参 ReadSome）。
  ///
  /// 实现要点（task-83 的根治点就在这三行思路里）：
  ///   1. **先 SSL_read、再 poll**，而不是先 poll 再读。SSL 内部可能已经缓存了
  ///      明文字节（上一次读只取走了一条记录的一部分），此时裸 socket 上没有新
  ///      数据 —— 先 poll 会一直等到截止时间，把「其实有数据」误判成超时。
  ///      先读则立即命中缓存，SSL_pending 都不用查。
  ///   2. 有截止时间时把 fd 切成**非阻塞**，让「没有数据」表现为
  ///      SSL_ERROR_WANT_READ 的立即返回，而不是把线程挂进 recv。这样超时发生时
  ///      SSL 状态机停在「一次读尚未完成」的可继续状态；返回 timeout 之后同一条
  ///      连接可以继续读（net.h 里承诺了这一点）。
  ///   3. 到点返回 ReadTimeoutStatus：code=kTransport、message 逐字 "timeout"。
  ///      上层（看门狗）据此报 TIMEOUT，读线程自己退出，**不再需要跨线程
  ///      Close** —— 而跨线程 SSL_free 是 UB，这正是残留线程/socket 的成因。
  Status ReadSome(void* buf, std::size_t n, std::size_t* out_n, int timeout_ms) override {
    return ReadImpl(buf, n, out_n, timeout_ms);
  }

  /// @param timeout_ms <=0 表示没有截止时间：走与改动前逐字节相同的阻塞语义。
  Status ReadImpl(void* buf, std::size_t n, std::size_t* out_n, int timeout_ms) {
    if (out_n != nullptr) *out_n = 0;
    if (closed_.load()) return Status::Error(ErrorCode::kDisconnected, "closed");
    const bool bounded = timeout_ms > 0;
    const std::int64_t deadline_ms = bounded ? MonotonicMs() + timeout_ms : 0;
    // 无截止时间的读不碰 fd 模式（保持旧行为）；有截止时间才进非阻塞。
    ScopedNonBlocking nonblocking(bounded ? sock_.get() : kBadSock);
    if (bounded && !nonblocking.active()) {
      // 实践中不可达：fd 刚被 SSL_set_fd 用过，F_GETFL 不会失败。真发生了就
      // 明确报错，而不是悄悄退化成「永不超时」—— 那正是本任务要根除的行为。
      return Status::Error(ErrorCode::kTransport,
                           "TLS: 无法把 fd 切成非阻塞，读超时无法生效（fcntl 失败）");
    }
    const tls::Api& api = tls::Get();
    for (;;) {
      // 必须先清 errno：SSL_ERROR_SYSCALL 的语义是「本次调用有系统调用失败，
      // 或者对端没发 close_notify 就关了 TCP」。前者 errno 非 0，后者 errno==0。
      // 不先清零就会读到上一次（甚至是 WaitOne 里 poll 的）残留 errno，
      // 把「对端正常关闭」误判成故障。
      errno = 0;
      const int got = api.SSL_read(ssl_, buf, static_cast<int>(n));
      if (got > 0) {
        if (out_n != nullptr) *out_n = static_cast<std::size_t>(got);
        return Status();
      }
      const int err = api.SSL_get_error(ssl_, got);
      const int sys_errno = errno;
      // 对端发 close_notify 的正常收尾。
      if (err == tls::kSslErrorZeroReturn) return Status();
      if (err == tls::kSslErrorWantRead || err == tls::kSslErrorWantWrite) {
        const bool for_write = err == tls::kSslErrorWantWrite;
        int wait_err = 0;
        if (!bounded) {
          // 无截止时间：与改动前完全一致，1 秒一轮无限重试。
          if (WaitOne(sock_.get(), for_write, 1000, &wait_err) < 0) {
            return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
          }
          continue;
        }
        const std::int64_t left = deadline_ms - MonotonicMs();
        if (left <= 0) return ReadTimeoutStatus(timeout_ms);
        const int wait_ms = static_cast<int>(left < 1000000 ? left : 1000000);
        const int ready = WaitOne(sock_.get(), for_write, wait_ms, &wait_err);
        if (ready < 0) {
          return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
        }
        // ready == 0 是本次 poll 到点：SSL 状态机停在「一次读尚未完成」，
        // 没有半条记录被消费，超时后同一连接仍可继续读。
        if (ready == 0) return ReadTimeoutStatus(timeout_ms);
        continue;
      }
      if (err == tls::kSslErrorSsl && got == 0) return Status();

      // SSL_ERROR_SYSCALL：最常见的一种「对端关闭」，也是最容易被误报成
      // 致命错误的一种。触发条件：
      //   * 服务器响应里带 Connection: close（LLM 网关普遍如此），发完响应
      //     直接关 TCP，客户端紧接着读就命中这里，errno 往往是 0；
      //   * 长连接空闲被对端 RST，errno = ECONNRESET；
      //   * 中间设备（NAT/防火墙/移动网络）静默掐断，errno 可能是 0 或 EPIPE。
      // 这几种都是「对端结束」，不是本端失败，按 EOF 上报（ok + out_n==0），
      // 让上层按「正常读到结尾」处理，而不是抛 kDisconnected。
      //
      // 为什么这条分支必须存在：旧实现落到最后的 catch-all，把
      // ERR_get_error() 为空的空串拼成 "TLS 读取失败 ()"——线上第二轮对话
      // 报的正是这句，把「服务端关了连接」伪装成了神秘的 TLS 故障。
      if (err == tls::kSslErrorSyscall && got == 0) {
        return Status();  // EOF：ok + out_n == 0（与 PosixConnection 语义一致）
      }
      // got < 0 的 SYSCALL：errno 明确是「对端关了」时同样是 EOF。
      // 注意 SSL_read 在 TLS 层出错时返回 <=0，只有 SYSCALL 才带真实 errno。
      // ABORTED 与 RESET 同类：对端/中间设备把连接掐了。Android 的 BoringSSL
      // 在移动网络切换、网关主动断开长连接时给的正是 errno=103(ECONNABORTED)，
      // 实测报成了「TLS 读取失败 (ssl_err=5, errno=103…)」——那是把「对端结束」
      // 伪装成 TLS 故障。三者都按 EOF 收尾。
      if (err == tls::kSslErrorSyscall &&
          (sys_errno == ECONNRESET || sys_errno == EPIPE ||
           sys_errno == ECONNABORTED)) {
        return Status();  // EOF
      }
      // 其余（真正的协议错误、证书被吊销、EIO 等）才是错误；文本三路齐全，
      // 不再出现空括号。
      return Status::Error(
          ErrorCode::kDisconnected,
          "TLS 读取失败 (" +
              tls::DescribeIoError(api, err, sys_errno, got) + ")");
    }
  }

  Status WriteAll(const void* buf, std::size_t n) override {
    // 往一条已关闭的连接写：SSL_write 返回 <=0，SSL_get_error 给
    // SSL_ERROR_SYSCALL(5)，errno 是 EPIPE/ECONNRESET，而 ERR 队列是空的。
    // 旧实现把空串拼进 "TLS 写入失败 ()"，看不出是「对端关了连接」还是
    // 「证书/协议出错」。这里按同样精神处理：
    //   1) 错误文本一定带 ssl_err/errno/ERR 三路信息，不再是空括号；
    //   2) 对端关闭（EPIPE/ECONNRESET/errno==0）单独识别，文本里写明
    //      「对端已关闭连接，已写 X/Y 字节」，上层据此判断重连；
    //   3) 不崩溃：先忽略 SIGPIPE（见 IgnoreSigPipeOnce），把信号变成 errno。
    const tls::Api& api = tls::Get();
    const auto* p = static_cast<const char*>(buf);
    std::size_t sent = 0;
    while (sent < n) {
      // SSL_write 内部最后落到 send(2)，而 OpenSSL 不会替我们传
      // MSG_NOSIGNAL：往已关闭的连接写时内核抛 SIGPIPE，默认动作是**杀掉
      // 整个进程**（Android 上就是一读就闪退）。纯 TCP 路径能用 MSG_NOSIGNAL，
      // TLS 路径传不进去，只能进程级忽略一次，把它变成 errno=EPIPE。
      IgnoreSigPipeOnce();
      // 必须先清 errno：SSL_ERROR_SYSCALL 且 errno==0 表示「无系统调用错误」，
      // 残留的旧 errno 会把这层语义读错。
      errno = 0;
      const int put = api.SSL_write(ssl_, p + sent, static_cast<int>(n - sent));
      if (put > 0) {
        sent += static_cast<std::size_t>(put);
        continue;
      }
      const int err = api.SSL_get_error(ssl_, put);
      const int sys_errno = errno;
      if (err == tls::kSslErrorWantWrite || err == tls::kSslErrorWantRead) {
        int wait_err = 0;
        if (WaitOne(sock_.get(), err == tls::kSslErrorWantWrite, 10000, &wait_err) < 0) {
          return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
        }
        continue;
      }
      const bool peer_closed =
          err == tls::kSslErrorSyscall &&
          (sys_errno == EPIPE || sys_errno == ECONNRESET ||
           sys_errno == ECONNABORTED || sys_errno == 0);
      const std::string detail = tls::DescribeIoError(api, err, sys_errno, put);
      if (peer_closed) {
        return Status::Error(ErrorCode::kDisconnected,
                             "TLS 写入失败：对端已关闭连接，已写 " +
                                 std::to_string(sent) + "/" + std::to_string(n) +
                                 " 字节 (" + detail + ")");
      }
      return Status::Error(ErrorCode::kDisconnected,
                           "TLS 写入失败 (" + detail + ")");
    }
    return Status();
  }

  std::string PeerAddress() const override { return peer_; }

  /// 握手完成后把 fd 的 O_NONBLOCK 恢复成调用方原值。
  /// 为什么要在外面调：Connect() 为了能 poll/超时把 fd 设成非阻塞（见那里的
  /// 注释），握手结束后这条连接就回到普通「阻塞读写」语义，与不带 TLS 的
  /// PosixConnection 行为一致。传 -1 表示读取失败、保持现状。
  void RestoreFileFlags(int flags) {
    if (flags < 0) return;
    (void)::fcntl(sock_.get(), F_SETFL, flags);
  }

  void Close() override {
    if (closed_.exchange(true)) return;
    const tls::Api& api = tls::Get();
    if (ssl_ != nullptr && api.ok) {
      // 关连接本身也会写：SSL_shutdown 要发 close_notify。
      // 如果对端已经先关了（正是上面 ReadSome 判 EOF 的那种场景），这次写就
      // 会触发 SIGPIPE 把进程杀掉——所以忽略信号必须发生在它之前。
      IgnoreSigPipeOnce();
      (void)api.SSL_shutdown(ssl_);
      api.SSL_free(ssl_);
      ssl_ = nullptr;
    }
    if (ctx_ != nullptr && api.ok) {
      api.SSL_CTX_free(ctx_);
      ctx_ = nullptr;
    }
    ::shutdown(sock_.get(), SHUT_RDWR);
    sock_.Reset();
  }

 private:
  UniqueSocket sock_;
  std::string peer_;
  std::atomic<bool> closed_{false};
  tls::SSL_CTX* ctx_ = nullptr;
  tls::SSL* ssl_ = nullptr;
  /// 信任库装载结果（"信任库=bundle=…，已载入 N 张证书" 或 "信任库为空…"）。
  /// 握手失败与校验失败时都会带进报错文本：用户据此判断该装根证书还是换网络。
  std::string ca_note_;
  /// 钉住模式下允许的对端证书（DER 字节串）。非空即表示「逐字节比对」。
  std::vector<std::string> pinned_der_;
};
class PosixConnection final : public Connection {
 public:
  PosixConnection(UniqueSocket sock, std::string peer)
      : sock_(std::move(sock)), peer_(std::move(peer)) {
    int one = 1;
    // 交互式 RPC：Nagle 会攒小包，40ms 级的延迟抖动在手机上很明显。
    ::setsockopt(sock_.get(), IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  }

  Status ReadSome(void* buf, std::size_t n, std::size_t* out_n) override {
    return ReadImpl(buf, n, out_n, /*timeout_ms=*/0);
  }

  /// 带截止时间的读（契约见 include/dsh/core/net.h 的四参 ReadSome）。
  ///
  /// 先 recv 再 poll：与 TlsConnection 同一条思路 —— 内核 socket 上可能已经有
  /// 对端发来的字节，先 poll 会白等到截止时间才把它们读出来。
  Status ReadSome(void* buf, std::size_t n, std::size_t* out_n, int timeout_ms) override {
    return ReadImpl(buf, n, out_n, timeout_ms);
  }

  /// @param timeout_ms <=0 表示没有截止时间：走与改动前逐字节相同的阻塞语义。
  Status ReadImpl(void* buf, std::size_t n, std::size_t* out_n, int timeout_ms) {
    if (out_n != nullptr) *out_n = 0;
    if (closed_.load()) return Status::Error(ErrorCode::kDisconnected, "closed");
    const bool bounded = timeout_ms > 0;
    const std::int64_t deadline_ms = bounded ? MonotonicMs() + timeout_ms : 0;
    ScopedNonBlocking nonblocking(bounded ? sock_.get() : kBadSock);
    if (bounded && !nonblocking.active()) {
      return Status::Error(ErrorCode::kTransport,
                           "无法把 fd 切成非阻塞，读超时无法生效（fcntl 失败）");
    }
    for (;;) {
      const ssize_t got = ::recv(sock_.get(), buf, n, 0);
      if (got > 0) {
        if (out_n != nullptr) *out_n = static_cast<std::size_t>(got);
        return Status();
      }
      if (got == 0) return Status();  // EOF：ok + out_n==0（与 Windows 版一致）
      const int err = errno;
      if (err == EINTR) continue;
      if (err == EAGAIN || err == EWOULDBLOCK) {
        int wait_err = 0;
        if (!bounded) {
          // 无截止时间：与改动前完全一致，1 秒一轮无限重试。
          const int ready = WaitOne(sock_.get(), false, 1000, &wait_err);
          if (ready < 0) {
            return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
          }
          continue;
        }
        const std::int64_t left = deadline_ms - MonotonicMs();
        if (left <= 0) return ReadTimeoutStatus(timeout_ms);
        const int wait_ms = static_cast<int>(left < 1000000 ? left : 1000000);
        const int ready = WaitOne(sock_.get(), false, wait_ms, &wait_err);
        if (ready < 0) {
          return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
        }
        if (ready == 0) return ReadTimeoutStatus(timeout_ms);
        continue;
      }
      return Status::Error(ErrorCode::kDisconnected, ErrText("recv", err));
    }
  }

  Status WriteAll(const void* buf, std::size_t n) override {
    const auto* p = static_cast<const char*>(buf);
    std::size_t sent = 0;
    while (sent < n) {
      const ssize_t put = ::send(sock_.get(), p + sent, n - sent, MSG_NOSIGNAL);
      if (put > 0) {
        sent += static_cast<std::size_t>(put);
        continue;
      }
      const int err = errno;
      if (err == EINTR) continue;
      if (err == EAGAIN || err == EWOULDBLOCK) {
        int wait_err = 0;
        const int ready = WaitOne(sock_.get(), true, 10000, &wait_err);
        if (ready == 0) return Status::Error(ErrorCode::kTransport, "write timeout");
        if (ready < 0) return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
        continue;
      }
      return Status::Error(ErrorCode::kDisconnected, ErrText("send", err));
    }
    return Status();
  }

  /// 带发送截止时间的写（契约见 include/dsh/core/net.h 的 WriteAllWithTimeout）。
  ///
  /// 不切 fd 的 O_NONBLOCK：O_NONBLOCK 属于 open file description，同一条连接上
  /// 的读线程（ServeConnection 的 ReadSome）也会看到非阻塞语义（见文件顶部
  /// ScopedNonBlocking 的注释）。改用每次 send 带 MSG_DONTWAIT，缓冲满时 poll
  /// 到截止时间为止 —— 对读线程零影响。
  Status WriteAllWithTimeout(const void* buf, std::size_t n, int timeout_ms) override {
    if (timeout_ms <= 0) return WriteAll(buf, n);
    if (closed_.load()) return Status::Error(ErrorCode::kDisconnected, "closed");
    const auto* p = static_cast<const char*>(buf);
    std::size_t sent = 0;
    const std::int64_t deadline_ms = MonotonicMs() + timeout_ms;
    while (sent < n) {
      const ssize_t put =
          ::send(sock_.get(), p + sent, n - sent, MSG_NOSIGNAL | MSG_DONTWAIT);
      if (put > 0) {
        sent += static_cast<std::size_t>(put);
        continue;
      }
      const int err = errno;
      if (err == EINTR) continue;
      if (err == EAGAIN || err == EWOULDBLOCK) {
        const std::int64_t left = deadline_ms - MonotonicMs();
        if (left <= 0) {
          return Status::Error(ErrorCode::kDisconnected, "write timeout");
        }
        int wait_err = 0;
        const int wait_ms = static_cast<int>(left < 1000000 ? left : 1000000);
        const int ready = WaitOne(sock_.get(), true, wait_ms, &wait_err);
        if (ready == 0) {
          return Status::Error(ErrorCode::kDisconnected, "write timeout");
        }
        if (ready < 0) {
          return Status::Error(ErrorCode::kDisconnected, ErrText("poll", wait_err));
        }
        continue;
      }
      return Status::Error(ErrorCode::kDisconnected, ErrText("send", err));
    }
    return Status();
  }

  std::string PeerAddress() const override { return peer_; }

  void Close() override {
    if (closed_.exchange(true)) return;
    // shutdown 先于 close：正在 poll 的另一个线程会被唤醒，而不是永远挂着。
    ::shutdown(sock_.get(), SHUT_RDWR);
    sock_.Reset();
  }

 private:
  UniqueSocket sock_;
  std::string peer_;
  std::atomic<bool> closed_{false};
};

class PosixListener final : public Listener {
 public:
  PosixListener(UniqueSocket sock, std::uint16_t port)
      : sock_(std::move(sock)), port_(port) {
    // 非阻塞 accept + poll：这样 Close() 能唤醒阻塞中的 Accept。
    const int flags = ::fcntl(sock_.get(), F_GETFL, 0);
    if (flags >= 0) ::fcntl(sock_.get(), F_SETFL, flags | O_NONBLOCK);
  }

  Status Accept(int timeout_ms, std::unique_ptr<Connection>* out) override {
    if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "Accept: out is null");
    out->reset();
    for (;;) {
      if (closed_.load()) return Status::Error(ErrorCode::kTransport, "closed");
      sockaddr_storage peer{};
      socklen_t peer_len = sizeof(peer);
      const SockHandle fd = ::accept(sock_.get(), reinterpret_cast<sockaddr*>(&peer), &peer_len);
      if (fd >= 0) {
        UniqueSocket conn_sock(fd);
        const int flags = ::fcntl(fd, F_GETFL, 0);
        if (flags >= 0) ::fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
        *out = std::make_unique<PosixConnection>(std::move(conn_sock), EndpointToText(reinterpret_cast<sockaddr*>(&peer)));
        return Status();
      }
      const int err = errno;
      if (err == EINTR) continue;
      if (err != EAGAIN && err != EWOULDBLOCK) {
        if (closed_.load()) return Status::Error(ErrorCode::kTransport, "closed");
        return Status::Error(ErrorCode::kTransport, ErrText("accept", err));
      }
      int wait_err = 0;
      const int ready = WaitOne(sock_.get(), false, timeout_ms < 0 ? -1 : timeout_ms, &wait_err);
      if (ready == 0) return Status::Error(ErrorCode::kTransport, "timeout");
      if (ready < 0) {
        if (closed_.load()) return Status::Error(ErrorCode::kTransport, "closed");
        return Status::Error(ErrorCode::kTransport, ErrText("poll", wait_err));
      }
    }
  }

  std::uint16_t Port() const override { return port_; }

  void Close() override {
    if (closed_.exchange(true)) return;
    ::shutdown(sock_.get(), SHUT_RDWR);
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

  sockaddr_storage addr{};
  socklen_t addr_len = 0;
  Status status = ParseAddress(host, port, &addr, &addr_len);
  if (!status.ok()) return status;

  // 拒绝通配地址：绑到所有接口会把 RCE 暴露到网络（与原版同一理由）。
  if (addr.ss_family == AF_INET) {
    const auto* v4 = reinterpret_cast<const sockaddr_in*>(&addr);
    if (v4->sin_addr.s_addr == htonl(INADDR_ANY)) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "Listen: wildcard 0.0.0.0 is not supported; bind a concrete address");
    }
  } else if (addr.ss_family == AF_INET6) {
    const auto* v6 = reinterpret_cast<const sockaddr_in6*>(&addr);
    if (IN6_IS_ADDR_UNSPECIFIED(&v6->sin6_addr)) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "Listen: wildcard :: is not supported; bind a concrete address");
    }
  }

  UniqueSocket sock{::socket(addr.ss_family, SOCK_STREAM, IPPROTO_TCP)};
  if (!sock.valid()) return Status::Error(ErrorCode::kTransport, ErrText("socket", errno));

  // SO_REUSEADDR 在 POSIX 语义下只允许复用 TIME_WAIT（与 Windows 的端口抢占不同），
  // 所以这里开它是安全的，且能让测试里的快速重启不至于撞 EADDRINUSE。
  int one = 1;
  ::setsockopt(sock.get(), SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

  if (::bind(sock.get(), reinterpret_cast<const sockaddr*>(&addr), addr_len) != 0) {
    return Status::Error(ErrorCode::kTransport, ErrText("bind", errno));
  }
  if (::listen(sock.get(), backlog <= 0 ? 128 : backlog) != 0) {
    return Status::Error(ErrorCode::kTransport, ErrText("listen", errno));
  }

  const std::uint16_t bound = LocalPort(sock.get());
  *out = std::make_unique<PosixListener>(std::move(sock), bound);
  return Status();
}

Status Connect(const ConnectOptions& options, std::unique_ptr<Connection>* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "Connect: out is null");
  out->reset();

  if (options.port == 0) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "Connect: port is 0");
  }

  sockaddr_storage addr{};
  socklen_t addr_len = 0;
  Status status = ParseAddress(options.host, options.port, &addr, &addr_len);
  if (!status.ok()) return status;

  UniqueSocket sock{::socket(addr.ss_family, SOCK_STREAM, IPPROTO_TCP)};
  if (!sock.valid()) return Status::Error(ErrorCode::kTransport, ErrText("socket", errno));

  // 非阻塞 connect + poll 实现超时（POSIX 上 SO_SNDTIMEO 对 connect 无效）。
  const int flags = ::fcntl(sock.get(), F_GETFL, 0);
  if (flags < 0 || ::fcntl(sock.get(), F_SETFL, flags | O_NONBLOCK) != 0) {
    return Status::Error(ErrorCode::kTransport, ErrText("fcntl", errno));
  }

  int rc = ::connect(sock.get(), reinterpret_cast<const sockaddr*>(&addr), addr_len);
  if (rc != 0) {
    const int err = errno;
    if (err != EINPROGRESS && err != EWOULDBLOCK && err != EALREADY) {
      return Status::Error(ErrorCode::kTransport, ErrText("connect", err));
    }
    int wait_err = 0;
    const int ready = WaitOne(sock.get(), true, options.timeout_ms, &wait_err);
    if (ready == 0) return Status::Error(ErrorCode::kTransport, "timeout");
    if (ready < 0) return Status::Error(ErrorCode::kTransport, ErrText("poll", wait_err));
    int so_error = 0;
    socklen_t so_len = sizeof(so_error);
    if (::getsockopt(sock.get(), SOL_SOCKET, SO_ERROR, &so_error, &so_len) != 0) {
      return Status::Error(ErrorCode::kTransport, ErrText("getsockopt", errno));
    }
    if (so_error != 0) return Status::Error(ErrorCode::kTransport, ErrText("connect", so_error));
  }

  // 注意：这里**不**立刻恢复原阻塞模式。TLS 握手必须在非阻塞 fd 上做，
  // 否则 SSL_connect 会直接阻塞在 recv 里，下面 Handshake 里那套
  // SSL_ERROR_WANT_READ/WANT_WRITE + poll + 握手总时限全部变成死代码——
  // 实测（emulator-5554，tls_handshake_fail_probe silent：对端 accept 后
  // 既不回 TLS 帧也不关连接）旧实现跑满 45 秒外部 timeout 仍不返回。
  // 非 TLS 连接不需要这套语义，仍然立即恢复，行为保持不变。
  if (!options.tls && ::fcntl(sock.get(), F_SETFL, flags) != 0) {
    return Status::Error(ErrorCode::kTransport, ErrText("fcntl", errno));
  }

  sockaddr_storage peer{};
  socklen_t peer_len = sizeof(peer);
  std::string peer_text;
  if (::getpeername(sock.get(), reinterpret_cast<sockaddr*>(&peer), &peer_len) == 0) {
    peer_text = EndpointToText(reinterpret_cast<sockaddr*>(&peer));
  } else {
    peer_text = options.host + ":" + std::to_string(options.port);
  }

  if (!options.tls) {
    *out = std::make_unique<PosixConnection>(std::move(sock), std::move(peer_text));
    return Status();
  }

  // TLS：TCP 已连通，再在这条 fd 上做握手。
  // SNI 名优先用调用方显式给的（CDN/SNI 与 URL 主机不同时用得上），否则用 host。
  const std::string sni =
      options.tls_server_name.empty() ? options.host : options.tls_server_name;
  auto secure = std::make_unique<TlsConnection>(std::move(sock), std::move(peer_text));
  const Status handshake = secure->Handshake(StripBrackets(sni), options.ca_file);
  if (!handshake.ok()) {
    secure->Close();
    return handshake;
  }
  // 握手完成后把 fd 恢复成调用方原本的阻塞语义：ReadSome/WriteAll 的循环
  // 仍是按「非阻塞 + poll」写的，两者都成立，但恢复阻塞能让没有就绪事件的
  // 普通读取直接返回，少一次 poll 往返（与原实现一致）。
  secure->RestoreFileFlags(flags);
  *out = std::move(secure);
  return Status();
}

std::string NetCapabilities() {
  const bool tls_ready = tls::Get().ok;
  // read-timeout=deadline：四参 ReadSome 在本平台是真的（fd 非阻塞 + poll），
  // 上层（dsh/llm/stream_idle_timeout.h 的看门狗）据此可以不跨线程 Close。
  return std::string("posix sockets: IPv4+IPv6 (IP literals + DNS); dns=enabled; "
                     "TCP_NODELAY=on; read-timeout=deadline; tls=") +
         (tls_ready ? "system-openssl" : "unsupported");
}

}  // namespace dsh
