// SPDX-License-Identifier: Apache-2.0
// tools/cancel_thinking_probe.cc —— 真机探针：session/cancel 真取消 + thinking_format
// + reasoning cap 三处内核改动的行为钉死。
//
// 背景（为什么要有这个探针）：最近三项改动都在「用户按了停止」与「用户点了思考档位」
// 这条最容易被静默吞掉的路线上，没有真机断言就只能靠肉眼点 UI：
//   [a] llm/openai.cc 新增 thinking_format（provider 与 llm 两个 namespace 都有，
//       取值 ""/"deepseek"）：deepseek 时 none -> thinking:{type:"disabled"}，
//       low/medium/high -> thinking:{type:"enabled"}（且 effort 另发）。
//   [b] core/engine.cc 的 CurrentLlm 裁剪修复：cap==none 表示「能力上限没配置」，
//       不再把用户选的档位裁成 none（早先导致「点思考强度完全没反应」）；
//       反过来，显式填了 low 仍然要裁 —— 修复不能把裁剪整个废掉。
//   [c] session/cancel 从空实现改成真取消：SessionRuntime::cancel_requested 原子位，
//       AgentLoop 在「步骤之间 / 每个 chunk / 每个工具调用前」三处判；取消时发
//       turn/end{kind:"cancelled"} 并返回成功（不记 error）；RunPrompt 开跑时清零。
//   [d] foundation/net_posix.cc：ECONNABORTED(103) 在读/写路径按「对端结束」处理
//       （此前落到 "TLS 读取失败 (…)" 报错）。
//
// 驱动方式与 tools/image_plugin_probe.cc 同一套：进程内起假模型网关，真起 Engine，
// 走完整 HTTP 路由 session/create -> session/prompt -> 等 turn/end 落盘。
// 假网关直接复刻 image_plugin_probe 的 FakeModelGateway（Reset/requests/body_at
// 三个接口保留），只多了「慢速吐字」与「收到 RST」两种响应形状：
//   kNormal —— 立刻回完整 SSE（给 [a]/[b] 抓请求体）；
//   kSlow   —— 先回 HTTP 头，再每 interval_ms 吐一个 SSE data 帧，共 frames 帧，
//              用来证明「取消是真打断」而不是「等 30 秒读完」。
//
// [c] 的时序断言：先等假网关写出第 1 帧（说明流已经在读），再调 session/cancel，
// 断言 turn/end{kind:"cancelled"} 在 3000 ms 内到达（完整慢流要 30 s），并且
// 假网关的已写帧数远小于总帧数（客户端真的把连接关了，服务端 write 立刻 EPIPE）。
//
// 用法（见 tools/build_bridge_probe.ps1 第九段）：
//   adb push cancel_thinking_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/cancel_thinking_probe
//   adb shell /data/local/tmp/cancel_thinking_probe
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"

namespace {

namespace fs = std::filesystem;

using dsh::Connection;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 读一次完整 HTTP 请求（头 + Content-Length 指定的正文）。与 image_plugin_probe 同款。
std::string ReadHttpRequest(Connection* conn) {
  std::string buf;
  char chunk[4096];
  std::size_t content_length = 0;
  bool have_head = false;
  for (;;) {
    std::size_t got = 0;
    if (!conn->ReadSome(chunk, sizeof(chunk), &got).ok() || got == 0) break;
    buf.append(chunk, got);
    if (!have_head) {
      const std::size_t at = buf.find("\r\n\r\n");
      if (at == std::string::npos) continue;
      have_head = true;
      const std::size_t cl = buf.find("Content-Length: ");
      if (cl != std::string::npos && cl < at) {
        content_length = std::strtoul(buf.c_str() + cl + 16, nullptr, 10);
      }
    }
    if (have_head && buf.size() >= buf.find("\r\n\r\n") + 4 + content_length) break;
  }
  return buf;
}

/// 假的 OpenAI 兼容网关（形状来自 image_plugin_probe 的 FakeModelGateway）。
///
/// 两种响应形状：
///  * kNormal：一次性回完整 SSE（body 立刻被记下，[a]/[b] 用它断言请求体）；
///  * kSlow  ：先回 HTTP 头，再每 interval_ms 吐一个 SSE data 帧，共 frames 帧。
///             这是 [c] 的关键：模型读循环会一直读下去，只有真取消才能提前收尾。
class FakeModelGateway final {
 public:
  enum class Mode { kNormal, kSlow };

  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) {
      std::printf("  Listen 失败: %s\n", st.message().c_str());
      return false;
    }
    port_ = listener_->Port();
    thread_ = std::thread([this] { Serve(); });
    return true;
  }

  void Stop() {
    stopping_ = true;
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }

  std::uint16_t port() const { return port_; }

  /// 清空请求体记录与计数（模式保持不变）。每段场景开跑前调一次。
  void Reset() {
    std::lock_guard<std::mutex> lock(mu_);
    bodies_.clear();
    requests_ = 0;
  }

  /// 切到慢速模式并重置该模式的计数；frames<=0 表示回到 kNormal。
  void SetSlow(int frames, int interval_ms) {
    std::lock_guard<std::mutex> lock(mu_);
    mode_ = frames > 0 ? Mode::kSlow : Mode::kNormal;
    slow_frames_total_ = frames;
    slow_interval_ms_ = interval_ms > 0 ? interval_ms : 100;
    slow_frames_ = 0;
    slow_completed_ = false;
  }

  int requests() const { return requests_.load(); }

  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }

  /// 慢速模式下已经写出的 SSE 数据帧数（累计）。
  int slow_frames() const { return slow_frames_.load(); }
  /// 慢速流是否正常写到收尾（[DONE]）。取消真生效时它必须是 false。
  bool slow_completed() {
    std::lock_guard<std::mutex> lock(mu_);
    return slow_completed_;
  }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      // 每条连接一个线程：慢速流会占住 handler 十几秒，不能挡住下一条请求
      // （[c2] 取消后立刻就要发新消息）。
      std::thread([this, c = std::move(conn)]() mutable { Handle(std::move(c)); }).detach();
    }
  }

  void Handle(std::unique_ptr<Connection> conn) {
    const std::string request = ReadHttpRequest(conn.get());
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      std::string resp("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n"
                       "Content-Length: 2\r\nConnection: close\r\n\r\n{}");
      conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    Mode mode = Mode::kNormal;
    int frames = 0;
    int interval_ms = 100;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
      mode = mode_;
      frames = slow_frames_total_;
      interval_ms = slow_interval_ms_;
    }
    if (mode == Mode::kSlow && frames > 0) {
      HandleSlow(conn.get(), frames, interval_ms);
    } else {
      HandleNormal(conn.get());
    }
    conn->Close();
  }

  void HandleNormal(Connection* conn) {
    std::string sse;
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},"
           "\"finish_reason\":null}]}\n\n";
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    sse += "data: [DONE]\n\n";
    std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
    resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += sse;
    conn->WriteAll(resp.data(), resp.size());
  }

  /// 慢速流：头先下去（客户端立刻进入「读响应体」状态），然后逐帧吐字。
  /// 客户端真取消时会关连接，下一次 WriteAll 就失败（EPIPE），循环立刻退出 ——
  /// 这条分支本身就是「取消真打断了连接」的证据。
  void HandleSlow(Connection* conn, int frames, int interval_ms) {
    std::string head("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                     "Connection: close\r\n\r\n");
    // 没有 Content-Length / chunked：客户端按「读到 EOF 为止」消费，正好是慢流语义。
    if (!conn->WriteAll(head.data(), head.size()).ok()) return;
    for (int i = 0; i < frames; ++i) {
      if (stopping_.load()) return;
      std::string frame =
          "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\".\"},"
          "\"finish_reason\":null}]}\n\n";
      if (!conn->WriteAll(frame.data(), frame.size()).ok()) {
        // 对端关连接：取消真的把流打断了。
        return;
      }
      slow_frames_.store(i + 1);
      std::this_thread::sleep_for(std::chrono::milliseconds(interval_ms));
    }
    if (stopping_.load()) return;
    std::string tail =
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
        "data: [DONE]\n\n";
    if (!conn->WriteAll(tail.data(), tail.size()).ok()) return;
    std::lock_guard<std::mutex> lock(mu_);
    slow_completed_ = true;
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::atomic<int> slow_frames_{0};
  std::mutex mu_;
  Mode mode_ = Mode::kNormal;
  int slow_frames_total_ = 0;
  int slow_interval_ms_ = 100;
  bool slow_completed_ = false;
  std::vector<std::string> bodies_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

std::int64_t ElapsedMs(std::chrono::steady_clock::time_point from) {
  return static_cast<std::int64_t>(
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now() - from).count());
}

/// 请求体里与思考相关的三个字段。
struct ThoughtFields {
  bool has_thinking = false;
  std::string thinking_type;
  bool has_effort = false;
  std::string effort;
};

ThoughtFields ThoughtOf(const std::string& body_text) {
  ThoughtFields out;
  Json body;
  if (!Json::Parse(body_text, &body).ok()) return out;
  const Json* thinking = body.find("thinking");
  if (thinking != nullptr && thinking->is_object()) {
    out.has_thinking = true;
    out.thinking_type = thinking->get_string("type");
  }
  const Json* effort = body.find("reasoning_effort");
  if (effort != nullptr && effort->is_string()) {
    out.has_effort = true;
    out.effort = effort->as_string();
  }
  return out;
}


// ---------------------------------------------------------------------------
// [d] 段的 TLS 假端点：真实 TLS 握手 + 回半截流 + 强制 RST（SO_LINGER {1,0}）。
//
// 为什么必须是 TLS：被测改动在 net_posix.cc 的 **TlsConnection** 里（纯 TCP 的
// PosixConnection 根本不走那段代码），只有真握手才能让 errno 落进
// SSL_read 的 SSL_ERROR_SYSCALL 分支。
//
// 为什么必须 RST：正常 close 是 close_notify / errno==0，那条路径本来就是 EOF；
// 本次修的是「对端被掐断（RST 或中间设备）时被报成 TLS 读取失败」。SO_LINGER
// {l_onoff=1,l_linger=0} + close 在有未读数据时会发 RST。
//
// 证书是探针自带的自签叶子（SAN: IP 127.0.0.1 / DNS localhost），握手信任由内核
// 已有的诊断开关 DSH_TLS_INSECURE=1 关掉（net_posix.cc 里就是为探针/排障留的）。
// 探针自签证书**在运行时生成**，硬编码的 PEM 已于 2026-12-05 移除：
// 私钥写进源码等于把它公开（开源脱敏要求），而这份叶子证书只服务于
// 本探针回环端点的 TLS 握手，每次运行重造一份即可，没有持久化价值。
//
// 生成方式保持与原硬编码证书同参数（SAN: IP 127.0.0.1 / DNS localhost，
// RSA 2048，CN=dsh-probe），握手信任仍由内核已有的诊断开关
// DSH_TLS_INSECURE=1 关掉（net_posix.cc 里为探针/排障留的那条）。
//
// 返回 false 表示本机没有可用的 openssl 可执行文件 —— 此时 [d] 段按
// 「TLS 端不可用」跳过（探针的其它段不受影响）。
/// 用系统 openssl 现生成一对自签 cert/key；失败返回 false。
bool GenerateProbeTlsPair(const std::string& cert_path, const std::string& key_path) {
  // -subj 里的 CN 与原硬编码证书一致；SAN 保证 127.0.0.1 与 localhost 都通过名检查。
  const std::string cmd =
      "openssl req -x509 -newkey rsa:2048 -nodes -days 30 "
      "-keyout \"" + key_path + "\" -out \"" + cert_path + "\" "
      "-subj /CN=dsh-probe "
      "-addext subjectAltName=IP:127.0.0.1,DNS:localhost " +
      std::string("> /dev/null 2>&1");
  // Windows 与 POSIX 都走同一份 openssl（Git for Windows 自带 / 系统包），
  // 探针本身只在开发机跑，不追求跨平台抽象。
  if (std::system(cmd.c_str()) != 0) return false;
  std::ifstream cert_in(cert_path);
  std::ifstream key_in(key_path);
  return cert_in.good() && key_in.good();
}

/// 进程内 dlopen libssl 得到的最小服务端符号集。
struct TlsServerApi {
  bool ok = false;
  void* (*SSL_CTX_new)(const void*) = nullptr;
  void (*SSL_CTX_free)(void*) = nullptr;
  int (*SSL_CTX_use_certificate_chain_file)(void*, const char*) = nullptr;
  int (*SSL_CTX_use_PrivateKey_file)(void*, const char*, int) = nullptr;
  void* (*SSL_new)(void*) = nullptr;
  void (*SSL_free)(void*) = nullptr;
  int (*SSL_set_fd)(void*, int) = nullptr;
  int (*SSL_accept)(void*) = nullptr;
  int (*SSL_get_error)(const void*, int) = nullptr;
  int (*SSL_CTX_set_verify)(void*, int, void*) = nullptr;
  int (*SSL_connect)(void*) = nullptr;
  int (*SSL_read)(void*, void*, int) = nullptr;
  int (*SSL_write)(void*, const void*, int) = nullptr;
  const void* (*TLS_server_method)() = nullptr;
  const void* (*TLS_client_method)() = nullptr;
  std::string detail;
};

const TlsServerApi& TlsLib() {
  static TlsServerApi api = [] {
    TlsServerApi out;
    const char* crypto_paths[] = {"libcrypto.so", "/system/lib64/libcrypto.so",
                                  "/apex/com.android.conscrypt/lib64/libcrypto.so"};
    void* crypto = nullptr;
    for (const char* c : crypto_paths) {
      crypto = ::dlopen(c, RTLD_NOW | RTLD_GLOBAL);
      if (crypto != nullptr) break;
    }
    const char* ssl_paths[] = {"libssl.so", "/system/lib64/libssl.so",
                               "/apex/com.android.conscrypt/lib64/libssl.so"};
    void* ssl = nullptr;
    for (const char* c : ssl_paths) {
      ssl = ::dlopen(c, RTLD_NOW);
      if (ssl != nullptr) break;
    }
    if (ssl == nullptr) {
      out.detail = "dlopen libssl.so 失败";
      return out;
    }
    auto sym = [ssl](const char* n) { return ::dlsym(ssl, n); };
    out.TLS_server_method = reinterpret_cast<const void* (*)()>(sym("TLS_server_method"));
    out.TLS_client_method = reinterpret_cast<const void* (*)()>(sym("TLS_client_method"));
    out.SSL_CTX_new = reinterpret_cast<void* (*)(const void*)>(sym("SSL_CTX_new"));
    out.SSL_CTX_free = reinterpret_cast<void (*)(void*)>(sym("SSL_CTX_free"));
    out.SSL_CTX_use_certificate_chain_file =
        reinterpret_cast<int (*)(void*, const char*)>(sym("SSL_CTX_use_certificate_chain_file"));
    out.SSL_CTX_use_PrivateKey_file =
        reinterpret_cast<int (*)(void*, const char*, int)>(sym("SSL_CTX_use_PrivateKey_file"));
    out.SSL_CTX_set_verify = reinterpret_cast<int (*)(void*, int, void*)>(sym("SSL_CTX_set_verify"));
    out.SSL_new = reinterpret_cast<void* (*)(void*)>(sym("SSL_new"));
    out.SSL_free = reinterpret_cast<void (*)(void*)>(sym("SSL_free"));
    out.SSL_set_fd = reinterpret_cast<int (*)(void*, int)>(sym("SSL_set_fd"));
    out.SSL_accept = reinterpret_cast<int (*)(void*)>(sym("SSL_accept"));
    out.SSL_connect = reinterpret_cast<int (*)(void*)>(sym("SSL_connect"));
    out.SSL_read = reinterpret_cast<int (*)(void*, void*, int)>(sym("SSL_read"));
    out.SSL_write = reinterpret_cast<int (*)(void*, const void*, int)>(sym("SSL_write"));
    out.SSL_get_error = reinterpret_cast<int (*)(const void*, int)>(sym("SSL_get_error"));
    out.ok = out.TLS_server_method != nullptr && out.TLS_client_method != nullptr &&
             out.SSL_CTX_new != nullptr && out.SSL_CTX_free != nullptr &&
             out.SSL_CTX_use_certificate_chain_file != nullptr &&
             out.SSL_CTX_use_PrivateKey_file != nullptr && out.SSL_new != nullptr &&
             out.SSL_free != nullptr && out.SSL_set_fd != nullptr &&
             out.SSL_accept != nullptr && out.SSL_read != nullptr &&
             out.SSL_write != nullptr && out.SSL_get_error != nullptr;
    if (!out.ok) out.detail = "libssl.so 缺服务端符号";
    return out;
  }();
  return api;
}

/// 一次「真 TLS 读 + 对端 RST」的原始观测：errno 到底是多少（报告里要写具体数字）。
struct RawAbortObservation {
  bool handshake_ok = false;
  bool saw_frame = false;
  int ssl_err = 0;
  int sys_errno = 0;
  std::string note;
};

RawAbortObservation ObserveRawAbort(std::uint16_t port) {
  RawAbortObservation out;
  const TlsServerApi& api = TlsLib();
  if (!api.ok) {
    out.note = api.detail;
    return out;
  }
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    out.note = "socket 失败";
    return out;
  }
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = ::htonl(INADDR_LOOPBACK);
  addr.sin_port = ::htons(port);
  if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
    out.note = "connect 失败";
    ::close(fd);
    return out;
  }
  void* ctx = api.SSL_CTX_new(api.TLS_client_method());
  if (ctx == nullptr) {
    out.note = "SSL_CTX_new 失败";
    ::close(fd);
    return out;
  }
  api.SSL_CTX_set_verify(ctx, 0, nullptr);  // 与 DSH_TLS_INSECURE=1 同口径
  void* ssl = api.SSL_new(ctx);
  if (ssl == nullptr) {
    out.note = "SSL_new 失败";
    api.SSL_CTX_free(ctx);
    ::close(fd);
    return out;
  }
  api.SSL_set_fd(ssl, fd);
  if (api.SSL_connect(ssl) != 1) {
    out.note = "握手失败";
    api.SSL_free(ssl);
    api.SSL_CTX_free(ctx);
    ::close(fd);
    return out;
  }
  out.handshake_ok = true;
  std::string req("GET /v1/chat/completions HTTP/1.1\r\nHost: probe\r\n"
                  "Connection: close\r\n\r\n");
  api.SSL_write(ssl, req.data(), static_cast<int>(req.size()));
  for (;;) {
    char buf[2048];
    errno = 0;
    const int got = api.SSL_read(ssl, buf, sizeof(buf));
    if (got > 0) {
      out.saw_frame = true;
      continue;
    }
    out.ssl_err = api.SSL_get_error(ssl, got);
    out.sys_errno = errno;  // 关键数字
    break;
  }
  api.SSL_free(ssl);
  api.SSL_CTX_free(ctx);
  ::close(fd);
  return out;
}

/// [d] 的假 TLS 端点：真握手 -> 200 头 + 一帧 delta + 一帧 finish_reason:stop -> RST。
///
/// 特意**不发 [DONE]**：这样「读循环把 RST 当 EOF 收尾」是唯一能让本轮以 completed
/// 收尾的解释（openai.cc 的 Stream 在 stopped==false 但 saw_finish==true 时判成功）。
/// 修复前：RST 落到 SYSCALL catch-all，整轮 turn/end{kind:error}，
///         文本是 "llm: 读失败(响应体): TLS 读取失败 (ssl_err=5, errno=…)"。
class FakeTlsAbortEndpoint final {
 public:
  bool Start(const std::string& cert_path, const std::string& key_path) {
    const TlsServerApi& api = TlsLib();
    if (!api.ok) {
      std::printf("  TLS 服务端不可用: %s\n", api.detail.c_str());
      return false;
    }
    // 运行时现生成（见 GenerateProbeTlsPair 的注释）。
    if (!GenerateProbeTlsPair(cert_path, key_path)) {
      std::printf("  本机没有可用的 openssl，无法生成探针证书\n");
      return false;
    }
    cert_path_ = cert_path;
    key_path_ = key_path;
    ctx_ = api.SSL_CTX_new(api.TLS_server_method());
    if (ctx_ == nullptr) return false;
    if (api.SSL_CTX_use_certificate_chain_file(ctx_, cert_path_.c_str()) != 1) {
      std::printf("  TLS 载入证书失败\n");
      return false;
    }
    if (api.SSL_CTX_use_PrivateKey_file(ctx_, key_path_.c_str(), 1) != 1) {
      std::printf("  TLS 载入私钥失败\n");
      return false;
    }
    sock_ = ::socket(AF_INET, SOCK_STREAM, 0);
    if (sock_ < 0) return false;
    int one = 1;
    ::setsockopt(sock_, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = ::htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (::bind(sock_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) return false;
    if (::listen(sock_, 8) != 0) return false;
    sockaddr_in bound{};
    socklen_t len = sizeof(bound);
    if (::getsockname(sock_, reinterpret_cast<sockaddr*>(&bound), &len) != 0) return false;
    port_ = ::ntohs(bound.sin_port);
    thread_ = std::thread([this] { Serve(); });
    return true;
  }

  void Stop() {
    stopping_ = true;
    const int fd = sock_;
    sock_ = -1;
    if (fd >= 0) ::shutdown(fd, SHUT_RDWR);
    if (fd >= 0) ::close(fd);
    if (thread_.joinable()) thread_.join();
    const TlsServerApi& api = TlsLib();
    if (ctx_ != nullptr && api.ok) api.SSL_CTX_free(ctx_);
    ctx_ = nullptr;
  }

  std::uint16_t port() const { return port_; }
  int handshakes() const { return handshakes_.load(); }
  int aborts() const { return aborts_.load(); }

 private:
  void Serve() {
    const TlsServerApi& api = TlsLib();
    while (!stopping_.load()) {
      const int fd = ::accept(sock_, nullptr, nullptr);
      if (fd < 0) {
        if (stopping_.load()) return;
        continue;
      }
      Handle(fd, api);
    }
  }

  void Handle(int fd, const TlsServerApi& api) {
    void* ssl = api.SSL_new(ctx_);
    if (ssl == nullptr) {
      ::close(fd);
      return;
    }
    api.SSL_set_fd(ssl, fd);
    if (api.SSL_accept(ssl) != 1) {
      api.SSL_free(ssl);
      ::close(fd);
      return;
    }
    ++handshakes_;
    std::string req;
    for (;;) {
      char buf[1024];
      const int got = api.SSL_read(ssl, buf, sizeof(buf));
      if (got <= 0) break;
      req.append(buf, static_cast<std::size_t>(got));
      if (req.find("\r\n\r\n") != std::string::npos) break;
    }
    std::string body;
    body += "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            "Connection: close\r\n\r\n";
    body += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"},"
            "\"finish_reason\":null}]}\r\n\r\n";
    body += "data: {\"choices\":[{\"index\":0,\"delta\":{},"
            "\"finish_reason\":\"stop\"}]}\r\n\r\n";
    // 故意**不发 [DONE]**：收尾只能靠「RST 被当成 EOF」。
    if (api.SSL_write(ssl, body.data(), static_cast<int>(body.size())) <= 0) {
      api.SSL_free(ssl);
      ::close(fd);
      return;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(120));
    // 强制 RST：先解 SSL，再给 fd 设 SO_LINGER{1,0} 并 close。
    api.SSL_free(ssl);
    linger lin{};
    lin.l_onoff = 1;
    lin.l_linger = 0;
    ::setsockopt(fd, SOL_SOCKET, SO_LINGER, &lin, sizeof(lin));
    ::close(fd);
    ++aborts_;
  }

  void* ctx_ = nullptr;
  int sock_ = -1;
  std::uint16_t port_ = 0;
  std::thread thread_;
  std::atomic<bool> stopping_{false};
  std::atomic<int> handshakes_{0};
  std::atomic<int> aborts_{0};
  std::string cert_path_;
  std::string key_path_;
};

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  // [d] 段的假 TLS 端点会往「客户端已关掉的连接」写：BSDSocket 会出 SIGPIPE，
  // 默认处置是杀掉整个进程。内核自己也忽略它（net_posix.cc 的 IgnoreSigPipeOnce），
  // 探针里必须做同样的事，否则 [d] 段一跑就把自己崩掉。
  ::signal(SIGPIPE, SIG_IGN);
  // [d] 段的假 TLS 端点用自签证书；关掉内核的链校验（net_posix.cc 里的诊断开关，
  // 生产路径不会设置它）。必须在 engine.Start() 之前设置。
  ::setenv("DSH_TLS_INSECURE", "1", 1);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假模型网关 127.0.0.1:%u（进程内，/v1/chat/completions）\n",
              static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/cancel_thinking_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-cancel-thinking";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-cancel-thinking", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };
  auto create_session = [&]() -> std::string {
    return value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };
  auto messages = [&](const std::string& sid) -> JsonArray {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"maxMessages", Json(static_cast<std::int64_t>(400))}});
    const Json v = value_of(rpc("session/messages", args.dump()));
    const Json* records = v.find("records");
    return (records == nullptr || !records->is_array()) ? JsonArray() : records->array();
  };
  auto event_count = [&](const std::string& sid, const std::string& type) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event != nullptr && event->get_string("type") == type) ++count;
    }
    return count;
  };
  /// 该会话里所有 turn/end 的 reason.kind（按落盘顺序）。
  auto turn_end_kinds = [&](const std::string& sid) -> std::vector<std::string> {
    std::vector<std::string> kinds;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "turn/end") continue;
      const Json* data = event->find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      kinds.push_back(reason == nullptr ? std::string() : reason->get_string("kind"));
    }
    return kinds;
  };
  auto turn_end_reason_message = [&](const std::string& sid) -> std::string {
    std::string text;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "turn/end") continue;
      const Json* data = event->find("data");
      const Json* reason = data == nullptr ? nullptr : data->find("reason");
      if (reason == nullptr) continue;
      if (reason->get_string("kind") != "error") continue;
      text = reason->get_string("message");
    }
    return text;
  };
  /// 跑一轮并等它收尾；返回 false 表示等超时（说明这一轮没结束）。
  auto run_turn = [&](const std::string& sid, const char* text, int timeout_ms) -> bool {
    const int before = event_count(sid, "turn/end");
    prompt(sid, text);
    const bool got = WaitFor([&] { return event_count(sid, "turn/end") > before; }, timeout_ms);
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    return got;
  };
  /// settings/update（扁平三字段：{ns, patch, expectedRevision}，-1 表示 any）。
  auto settings_update = [&](const std::string& ns, const Json& patch) -> Json {
    JsonObject args;
    args.emplace_back("ns", Json(ns));
    args.emplace_back("patch", patch);
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    return value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
  };
  /// 写 models 命名空间：一个 provider（指向假网关）+ 一个模型。
  /// @param thinking_format provider 上的 thinking_format（"" 表示清空）。
  /// @param reasoning      该模型的 reasoning 能力上限（none/low/medium/high）。
  auto set_models = [&](const std::string& thinking_format, const std::string& reasoning) {
    JsonObject model_item;
    model_item.emplace_back("id", Json(std::string("probe-model")));
    model_item.emplace_back("context_window", Json(128000.0));
    model_item.emplace_back("max_output", Json(8192.0));
    model_item.emplace_back("reasoning", Json(reasoning));
    model_item.emplace_back("display_name", Json(std::string("probe")));
    JsonArray models;
    models.push_back(Json(JsonObject(std::move(model_item))));
    JsonObject provider;
    provider.emplace_back("id", Json(std::string("probe")));
    provider.emplace_back("name", Json(std::string("probe")));
    provider.emplace_back("base_url", Json("http://127.0.0.1:" +
                                           std::to_string(gateway.port()) + "/v1"));
    provider.emplace_back("api_key", Json(std::string("probe-key")));
    provider.emplace_back("protocol", Json(std::string("openai")));
    provider.emplace_back("thinking_format", Json(thinking_format));
    provider.emplace_back("headers", Json(std::string("")));
    provider.emplace_back("models", Json(std::move(models)));
    JsonArray providers;
    providers.push_back(Json(JsonObject(std::move(provider))));
    JsonObject patch;
    patch.emplace_back("default_provider", Json(std::string("probe")));
    patch.emplace_back("providers", Json(std::move(providers)));
    return settings_update("models", Json(JsonObject(std::move(patch))));
  };
  auto set_reasoning_effort = [&](const std::string& effort) -> Json {
    JsonObject patch;
    patch.emplace_back("reasoning_effort", Json(effort));
    return settings_update("ui-chat", Json(JsonObject(std::move(patch))));
  };

  // ---------------------------------------------------------------- [a]
  // thinking_format 的请求体形状。三档各打一次真实模型请求，直接读假网关记下的 body。
  std::printf("\n[a] thinking_format: deepseek 时 none->disabled / low->enabled / 清空->不发\n");
  {
    // a1: thinking_format=deepseek + effort=none -> thinking.type=="disabled"，且无 reasoning_effort
    (void)set_models("deepseek", "none");
    (void)set_reasoning_effort("none");
    gateway.Reset();
    const std::string sid = create_session();
    const bool ran = run_turn(sid, "a1", 15000);
    Check(ran, "a1 一轮正常收尾（turn/end 出现）");
    const std::string body = gateway.body_at(gateway.requests() > 0 ? gateway.requests() - 1 : 0);
    Check(gateway.requests() == 1, "a1 假网关收到 1 次请求（实测 " +
                                       std::to_string(gateway.requests()) + "）");
    const ThoughtFields f = ThoughtOf(body);
    std::printf("    a1 请求体关键字段: thinking=%s(type=%s) reasoning_effort=%s\n",
                f.has_thinking ? "有" : "无", f.thinking_type.c_str(),
                f.has_effort ? f.effort.c_str() : "(无)");
    Check(f.has_thinking && f.thinking_type == "disabled",
          "a1 有 thinking 且 type==disabled（实测「" + f.thinking_type + "」）");
    Check(!f.has_effort, "a1 没有 reasoning_effort 字段（none 不发 effort）");
  }
  {
    // a2: thinking_format=deepseek + effort=low -> thinking.enabled + reasoning_effort=="low"
    (void)set_reasoning_effort("low");
    gateway.Reset();
    const std::string sid = create_session();
    const bool ran = run_turn(sid, "a2", 15000);
    Check(ran, "a2 一轮正常收尾（turn/end 出现）");
    const std::string body = gateway.body_at(gateway.requests() > 0 ? gateway.requests() - 1 : 0);
    Check(gateway.requests() == 1, "a2 假网关收到 1 次请求（实测 " +
                                       std::to_string(gateway.requests()) + "）");
    const ThoughtFields f = ThoughtOf(body);
    std::printf("    a2 请求体关键字段: thinking=%s(type=%s) reasoning_effort=%s\n",
                f.has_thinking ? "有" : "无", f.thinking_type.c_str(),
                f.has_effort ? f.effort.c_str() : "(无)");
    Check(f.has_thinking && f.thinking_type == "enabled",
          "a2 thinking.type==enabled（实测「" + f.thinking_type + "」）");
    Check(f.has_effort && f.effort == "low",
          "a2 reasoning_effort==low（实测「" + f.effort + "」）");
  }
  {
    // a3: thinking_format="" + effort=low -> 没有 thinking，reasoning_effort 仍是 low
    (void)set_models("", "none");
    gateway.Reset();
    const std::string sid = create_session();
    const bool ran = run_turn(sid, "a3", 15000);
    Check(ran, "a3 一轮正常收尾（turn/end 出现）");
    const std::string body = gateway.body_at(gateway.requests() > 0 ? gateway.requests() - 1 : 0);
    Check(gateway.requests() == 1, "a3 假网关收到 1 次请求（实测 " +
                                       std::to_string(gateway.requests()) + "）");
    const ThoughtFields f = ThoughtOf(body);
    std::printf("    a3 请求体关键字段: thinking=%s reasoning_effort=%s\n",
                f.has_thinking ? "有" : "无", f.has_effort ? f.effort.c_str() : "(无)");
    Check(!f.has_thinking, "a3 没有 thinking 字段（thinking_format 为空时保持原行为）");
    Check(f.has_effort && f.effort == "low",
          "a3 reasoning_effort==low（实测「" + f.effort + "」）");
  }

  // ---------------------------------------------------------------- [b]
  // reasoning cap 修复：cap==none 不再把用户档位裁掉；显式 low 仍然裁。
  std::printf("\n[b] reasoning cap: cap==none 不裁剪，显式 low 仍裁剪\n");
  {
    // b1: provider 模型 reasoning="none"（未配置能力上限）+ setReasoning high
    const Json models_view = set_models("", "none");
    const Json* cap_value = models_view.find("value");
    const Json* providers = cap_value == nullptr ? nullptr : cap_value->find("providers");
    if (providers != nullptr && providers->is_array() && !providers->array().empty()) {
      const Json* list = providers->array().front().find("models");
      if (list != nullptr && list->is_array() && !list->array().empty()) {
        Check(list->array().front().get_string("reasoning") == "none",
              "b0 模型 reasoning 已写成 none（实测「" +
                  list->array().front().get_string("reasoning") + "」）");
      }
    }
    const Json v_high = value_of(rpc("session/setReasoning", "{\"effort\":\"high\"}"));
    std::printf("    b1 setReasoning(high) -> effort=%s requested=%s cap=%s\n",
                v_high.get_string("effort").c_str(),
                v_high.get_string("requested").c_str(), v_high.get_string("cap").c_str());
    Check(v_high.get_string("effort") == "high",
          "b1 cap==none 时返回的生效档位是 high（修复前这里是 none；实测「" +
              v_high.get_string("effort") + "」）");
    Check(v_high.get_string("cap") == "none",
          "b1 能力上限仍是 none（未配置，不是「模型不支持」）");
  }
  {
    // b2: 随后的模型请求体必须真的发 reasoning_effort=high
    gateway.Reset();
    const std::string sid = create_session();
    const bool ran = run_turn(sid, "b2", 15000);
    Check(ran, "b2 一轮正常收尾（turn/end 出现）");
    const std::string body = gateway.body_at(0);
    const ThoughtFields f = ThoughtOf(body);
    std::printf("    b2 请求体关键字段: thinking=%s reasoning_effort=%s\n",
                f.has_thinking ? "有" : "无", f.has_effort ? f.effort.c_str() : "(无)");
    Check(f.has_effort && f.effort == "high",
          "b2 请求体 reasoning_effort==high（实测「" + f.effort + "」）");
  }
  {
    // b3: 反向验证 —— 显式把模型 reasoning 设成 low，再选 high，必须被裁回 low
    const Json models_view = set_models("", "low");
    const Json* cap_value = models_view.find("value");
    const Json* providers = cap_value == nullptr ? nullptr : cap_value->find("providers");
    if (providers != nullptr && providers->is_array() && !providers->array().empty()) {
      const Json* list = providers->array().front().find("models");
      if (list != nullptr && list->is_array() && !list->array().empty()) {
        Check(list->array().front().get_string("reasoning") == "low",
              "b3 先把模型 reasoning 写成 low（实测「" +
                  list->array().front().get_string("reasoning") + "」）");
      }
    }
    const Json v = value_of(rpc("session/setReasoning", "{\"effort\":\"high\"}"));
    std::printf("    b3 setReasoning(high) -> effort=%s requested=%s cap=%s\n",
                v.get_string("effort").c_str(), v.get_string("requested").c_str(),
                v.get_string("cap").c_str());
    Check(v.get_string("effort") == "low",
          "b3 显式 cap=low 时 high 被裁回 low（修复没有把裁剪整个废掉；实测「" +
              v.get_string("effort") + "」）");
    gateway.Reset();
    const std::string sid = create_session();
    const bool ran = run_turn(sid, "b3", 15000);
    Check(ran, "b3 一轮正常收尾（turn/end 出现）");
    const std::string body = gateway.body_at(0);
    const ThoughtFields f = ThoughtOf(body);
    std::printf("    b3 请求体关键字段: reasoning_effort=%s\n",
                f.has_effort ? f.effort.c_str() : "(无)");
    Check(f.has_effort && f.effort == "low",
          "b3 请求体 reasoning_effort==low（实测「" + f.effort + "」）");
  }

  // ---------------------------------------------------------------- [c]
  // 真取消：慢速网关 300 帧 x 100 ms = 30 s；取消必须 3 s 内收尾。
  std::printf("\n[c] session/cancel 真打断：慢速流 300 帧 x 100 ms（完整约 30 s）\n");
  // 这一段的会话 id 提到外层：c2 要在**同一个**被取消过的话题上再发一条。
  std::string sid;
  {
    (void)set_models("", "none");
    (void)set_reasoning_effort("none");
    gateway.Reset();
    gateway.SetSlow(300, 100);
    sid = create_session();
    const int ends_before = event_count(sid, "turn/end");
    prompt(sid, "写一段很长的东西");
    // 「第一个 chunk 到达」的判据：假网关已经写出第 1 个 SSE 帧（再等 200 ms 让读循环拿到它）。
    const bool streaming = WaitFor([&] { return gateway.slow_frames() >= 1; }, 5000);
    Check(streaming, "c1 慢速流已开始吐字（假网关已写出首个 SSE 帧）");
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    const int frames_at_cancel = gateway.slow_frames();
    std::printf("    取消前假网关已写 %d/300 帧\n", frames_at_cancel);

    const auto t0 = std::chrono::steady_clock::now();
    const Json cancel_value = value_of(
        rpc("session/cancel", "{\"request\":{\"sessionId\":\"" + sid + "\"}}"));
    const bool ended = WaitFor([&] { return event_count(sid, "turn/end") > ends_before; }, 10000);
    const std::int64_t cancel_to_end_ms = ElapsedMs(t0);
    Check(cancel_value.get_bool("cancelled", false) == true,
          "c1 session/cancel 返回 cancelled=true");
    Check(ended, "c1 取消后本轮在 10 s 内收尾（turn/end 出现）");

    const std::vector<std::string> kinds = turn_end_kinds(sid);
    std::printf("    c1 本会话 turn/end kind 序列: ");
    for (const std::string& k : kinds) std::printf("%s ", k.c_str());
    std::printf("\n");
    const std::string last_kind = kinds.empty() ? std::string() : kinds.back();
    Check(last_kind == "cancelled",
          "c1 turn/end 的 reason.kind==cancelled（实测「" + last_kind + "」）");
    Check(kinds.size() == 1,
          "c1 本会话只有 1 条 turn/end（没有 error 收尾；实测 " +
              std::to_string(kinds.size()) + " 条）");
    int error_count = 0;
    for (const std::string& k : kinds) {
      if (k == "error") ++error_count;
    }
    Check(error_count == 0, "c1 没有出现 turn/end{kind:error}（引擎没把取消当故障）");
    std::printf("    取消 -> 本轮结束墙钟: %lld ms\n",
                static_cast<long long>(cancel_to_end_ms));
    Check(cancel_to_end_ms < 3000,
          "c1 取消到本轮结束 < 3000 ms（实测 " + std::to_string(cancel_to_end_ms) +
              " ms；完整慢流要 30000 ms）");

    // 再等半秒让假网关的 write 真的 EPIPE 退出，然后看它到底写了多少帧。
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    const int frames_after = gateway.slow_frames();
    std::printf("    取消后假网关停止在 %d/300 帧，slow_completed=%s\n", frames_after,
                gateway.slow_completed() ? "true" : "false");
    Check(frames_after < 100,
          "c1 假网关远未写完整段慢流（实测 " + std::to_string(frames_after) +
              "/300 帧，未满 100 帧）");
    Check(gateway.slow_completed() == false,
          "c1 慢速流没有正常收尾（[DONE] 从未发出，是客户端把连接关了）");
    Check(turn_end_reason_message(sid).empty(),
          "c1 没有 error 原因文本（取消不记 error）");
  }
  {
    // c2: 同一会话再来一条 —— 取消位必须在 RunPrompt 开跑时清零，会话不能永久死。
    gateway.Reset();
    gateway.SetSlow(0, 0);  // 回到普通快速模式
    const int ends_before = event_count(sid, "turn/end");
    Check(ends_before >= 1, "c2 取消那一轮的 turn/end 已在会话里（实测 " +
                                std::to_string(ends_before) + " 条）");
    prompt(sid, "取消之后再试一条");
    const bool ended = WaitFor([&] { return event_count(sid, "turn/end") > ends_before; }, 20000);
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    Check(ended, "c2 取消后的新消息真的跑完（turn/end 出现）");
    Check(gateway.requests() == 1, "c2 假网关确实收到新请求（实测 " +
                                      std::to_string(gateway.requests()) + " 次）");
    const std::vector<std::string> kinds = turn_end_kinds(sid);
    std::string last_kind = kinds.empty() ? std::string() : kinds.back();
    std::printf("    c2 turn/end kind 序列: ");
    for (const std::string& k : kinds) std::printf("%s ", k.c_str());
    std::printf("\n");
    Check(last_kind == "completed",
          "c2 取消后的新消息以 turn/end{kind:completed} 收尾（实测「" + last_kind +
              "」；说明 cancel 位在 RunPrompt 开跑时被清掉了）");
  }
  {
    // c3: 对照组 —— 同一条慢速请求不取消，跑完必须是 completed。
    gateway.Reset();
    gateway.SetSlow(15, 100);  // 1.5 s 的迷你慢流
    const std::string sid3 = create_session();
    const auto t0 = std::chrono::steady_clock::now();
    const bool ran = run_turn(sid3, "c3", 20000);
    const std::int64_t ms = ElapsedMs(t0);
    Check(ran, "c3 慢速请求不取消时正常跑完（turn/end 出现）");
    const std::vector<std::string> kinds = turn_end_kinds(sid3);
    const std::string last_kind = kinds.empty() ? std::string() : kinds.back();
    std::printf("    c3 跑完耗时 %lld ms，turn/end kind=%s，假网关 slow_completed=%s\n",
                static_cast<long long>(ms), last_kind.c_str(),
                gateway.slow_completed() ? "true" : "false");
    Check(last_kind == "completed",
          "c3 不取消的对照组以 turn/end{kind:completed} 收尾（实测「" + last_kind + "」）");
    Check(gateway.slow_completed(),
          "c3 假网关把迷你慢流正常写到了收尾（[DONE] 发出）");
  }

  // ---------------------------------------------------------------- [d]
  // ECONNABORTED / RST 变 EOF：真 TLS 端点发完半截流后强制 RST。
  //
  // 断言口径：RST 读侧必须按「对端结束」收尾，而不是 "TLS 读取失败"。
  // 三层证据会分别打印出来：
  //   [d0] 原始观测：探针自己用 libssl 读同一个端点，打印 ssl_err 与 errno 的真实数字
  //        （平台给 103 就是本次修复针对的那条；给 104 走的是既有 ECONNRESET 分支）。
  //   [d1] 引擎侧：同一端点做模型网关，本轮必须 turn/end{kind:completed}
  //        （openai.cc 的 saw_finish 已置真，唯一能完成的方式就是读到 EOF）。
  //   [d2] 反证：turn/end 不是 error，且全文不出现 "TLS 读取失败"。
  std::printf("\n[d] 对端 RST：真 TLS 端点发半截流后 SO_LINGER{1,0} 强制 RST\n");
  {
    const std::string cert_path = home + "/probe_cert.pem";
    const std::string key_path = home + "/probe_key.pem";
    FakeTlsAbortEndpoint tls_ep;
    if (!tls_ep.Start(cert_path, key_path)) {
      Check(false, "d0 假 TLS 端点启动失败（本段无法构造，未验证）");
    } else {
      std::printf("    [d0] 假 TLS 端点 127.0.0.1:%u（证书 %s）\n",
                  static_cast<unsigned>(tls_ep.port()), cert_path.c_str());
      // ---- d0：原始 errno 观测 ----
      const RawAbortObservation raw = ObserveRawAbort(tls_ep.port());
      std::printf("    [d0] handshake=%s 读回帧=%s ssl_err=%d errno=%d(%s) %s\n",
                  raw.handshake_ok ? "ok" : "失败", raw.saw_frame ? "是" : "否",
                  raw.ssl_err, raw.sys_errno,
                  raw.sys_errno == 0    ? "EOF" :
                  raw.sys_errno == 104  ? "ECONNRESET" :
                  raw.sys_errno == 103  ? "ECONNABORTED" :
                  raw.sys_errno == 32   ? "EPIPE" : "其它",
                  raw.note.c_str());
      Check(raw.handshake_ok, "d0 与假 TLS 端点握手成功（真 TLS 链路已建立）");
      Check(raw.saw_frame, "d0 读到了 RST 之前的那半截 SSE（说明是「读到一半被掐断」）");
      Check(raw.ssl_err == 5 /* SSL_ERROR_SYSCALL */,
            "d0 读侧落在 SSL_ERROR_SYSCALL（实测 ssl_err=" +
                std::to_string(raw.ssl_err) + "）");
      Check(raw.sys_errno == 103 || raw.sys_errno == 104 || raw.sys_errno == 0,
            "d0 errno 是「对端结束」类（103 ECONNABORTED / 104 ECONNRESET / 0 EOF；实测 " +
                std::to_string(raw.sys_errno) + "）");
      // ---- 如实标注：本轮构造的 RST 在模拟器 x86_64 上给的是 104，不是 103 ----
      //
      // 这条必须打印出来，否则「d 段通过」会被误读成「103 那条新分支被实机覆盖了」。
      // 事实是：本地 loopback 的 RST 走 ECONNRESET(104)，而 103(ECONNABORTED)
      // 是内核在移动网络切换/网关掐长连接时观测到的另一条 errno —— 同一段代码、
      // 同一个「按 EOF 收尾」的判定，但这里只实机验证了 104/0 两个取值的行为。
      const bool hit_aborted_branch = raw.sys_errno == 103;
      std::printf("    [d] 本次实机 errno=%d；103(ECONNABORTED) 分支%s\n",
                  raw.sys_errno,
                  hit_aborted_branch ? "已被实机覆盖" :
                                       "未被直接覆盖（104 走的是既有的 ECONNRESET 分支，"
                                       "与 103 共用同一段判定）");

      // ---- d1：引擎侧走完整路由 ----
      // 注意：DSH_TLS_INSECURE=1 已在 main 开头 setenv（net_posix.cc 的诊断开关）。
      (void)set_models("", "none");
      (void)set_reasoning_effort("none");
      const std::string base = "https://127.0.0.1:" + std::to_string(tls_ep.port());
      JsonObject patch;
      patch.emplace_back("default_provider", Json(std::string("probe-tls")));
      JsonObject provider;
      provider.emplace_back("id", Json(std::string("probe-tls")));
      provider.emplace_back("name", Json(std::string("probe-tls")));
      provider.emplace_back("base_url", Json(base));
      provider.emplace_back("api_key", Json(std::string("probe-key")));
      provider.emplace_back("protocol", Json(std::string("openai")));
      provider.emplace_back("thinking_format", Json(std::string("")));
      provider.emplace_back("headers", Json(std::string("")));
      JsonObject model_item;
      model_item.emplace_back("id", Json(std::string("probe-model")));
      model_item.emplace_back("reasoning", Json(std::string("none")));
      JsonArray models;
      models.push_back(Json(JsonObject(std::move(model_item))));
      provider.emplace_back("models", Json(std::move(models)));
      JsonArray providers;
      providers.push_back(Json(JsonObject(std::move(provider))));
      patch.emplace_back("providers", Json(std::move(providers)));
      const Json setv = settings_update("models", Json(JsonObject(std::move(patch))));
      const Json* set_value = setv.find("value");
      Check(set_value != nullptr && set_value->get_string("default_provider") == "probe-tls",
            "d1 models 已指向 TLS 假端点（default_provider=probe-tls）");

      const std::string sid_d = create_session();
      const bool ran = run_turn(sid_d, "d1 让网关发半截就断", 20000);
      Check(ran, "d1 引擎这一轮正常收尾（turn/end 出现）");
      const std::vector<std::string> kinds = turn_end_kinds(sid_d);
      std::printf("    d1 turn/end kind 序列: ");
      for (const std::string& k : kinds) std::printf("%s ", k.c_str());
      std::printf("\n");
      const std::string last_kind = kinds.empty() ? std::string() : kinds.back();
      Check(last_kind == "completed",
            "d1 RST 被当成 EOF 收尾 -> turn/end{kind:completed}（实测「" + last_kind + "」；"
            "修复前这里是 error）");
      const std::string error_text = turn_end_reason_message(sid_d);
      if (!error_text.empty()) std::printf("    d1 error 文本: %s\n", error_text.c_str());
      Check(error_text.find("TLS 读取失败") == std::string::npos,
            "d1 没有「TLS 读取失败」（实测 error 文本「" + error_text + "」）");
      Check(tls_ep.aborts() >= 1,
            "d1 假端点确实执行了 RST（实测 " + std::to_string(tls_ep.aborts()) + " 次）");
      Check(tls_ep.handshakes() >= 1,
            "d1 假端点确实完成了 TLS 握手（实测 " + std::to_string(tls_ep.handshakes()) +
                " 次）");
      // ---- d2：把 models 配置还原，后面的收尾不受影响 ----
      (void)set_models("", "none");
    }
    tls_ep.Stop();
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
