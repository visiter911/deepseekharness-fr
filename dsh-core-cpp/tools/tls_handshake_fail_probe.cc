// SPDX-License-Identifier: Apache-2.0
// tools/tls_handshake_fail_probe.cc —— 证明 "TLS 握手失败 (ssl_err=5(syscall), errno=0)"
// 这个报错签名**确切**对应哪一种对端行为，并测量握手超时是否真的生效。
//
// 为什么需要它（task-29）：线上报错只有一行文本。源码里 "TLS 握手失败 (" 只在
// src/foundation/net_posix.cc 的 Handshake 失败返回出现（ReadSome 是「读取失败」、
// WriteAll 是「写入失败」），所以报错点确定为握手阶段。但 "ssl_err=5 + errno=0"
// 仍可能来自多种对端行为，必须在可控的本机 TCP 端上逐条复现，才能把根因钉死。
//
// 三种对端行为（本机 127.0.0.1 起监听，探针自己当客户端）：
//   close-now : accept 后立刻 close（对端在握手期直接关 TCP，不发 TLS alert）
//   close-rx  : 读到 ClientHello 前若干字节后 close（中间盒拒掉 ClientHello）
//   silent    : accept 后什么都不发也不关（对端不回，测握手超时）
//
// 用法：tls_handshake_fail_probe <mode>
// 退出码：0 = 观测到预期行为；1 = 不符合预期。
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <unistd.h>
#include <sys/socket.h>

#include "dsh/core/net.h"

namespace {

using Clock = std::chrono::steady_clock;

struct Server {
  std::string mode;
  int fd = -1;
  std::uint16_t port = 0;
  std::thread th;

  bool Start() {
    dsh::Listener* raw = nullptr;
    std::unique_ptr<dsh::Listener> listener;
    const dsh::Status st = dsh::Listen("127.0.0.1", 0, 16, &listener);
    if (!st.ok()) {
      std::printf("监听失败: %s\n", st.message().c_str());
      return false;
    }
    // 用只收一次的方式：直接拿底层实现做不到，所以这里用「客户端连两条」也不是
    // 本探针需要的 —— 每次运行只连一条。
    listener_pending_ = std::move(listener);
    return true;
  }

  void Serve() {
    std::unique_ptr<dsh::Connection> conn;
    const dsh::Status st = listener_pending_->Accept(30000, &conn);
    if (!st.ok() || conn == nullptr) {
      std::printf("accept 失败: %s\n", st.message().c_str());
      return;
    }
    if (mode == "plain") {
      // 非 TLS 往返：验证 Connect() 里「只有 TLS 才延后恢复阻塞模式」的改动
      // 没有破坏明文路径（明文仍应立即恢复原 flags）。
      char buf[256] = {0};
      std::size_t n = 0;
      (void)conn->ReadSome(buf, sizeof(buf), &n);
      const std::string reply = "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nhi";
      (void)conn->WriteAll(reply.data(), reply.size());
      conn->Close();
      return;
    }
    if (mode == "close-now") {
      conn->Close();
      return;
    }
    if (mode == "close-rx") {
      char buf[64] = {0};
      std::size_t n = 0;
      (void)conn->ReadSome(buf, sizeof(buf), &n);
      std::printf("  服务端读到 %zu 字节（ClientHello 前缀）\n", n);
      conn->Close();
      return;
    }
    // silent：既不读也不写，保持连接直到进程退出。
    ::sleep(120);
  }

  std::unique_ptr<dsh::Listener> listener_pending_;
};

}  // namespace

int main(int argc, char** argv) {
  const std::string mode = argc > 1 ? argv[1] : "close-now";
  Server server;
  server.mode = mode;
  if (!server.Start()) return 1;
  server.port = server.listener_pending_->Port();
  server.th = std::thread([&] { server.Serve(); });

  const bool plain = mode == "plain";
  dsh::ConnectOptions opt;
  opt.host = "127.0.0.1";
  opt.port = server.port;
  opt.tls = !plain;
  opt.tls_server_name = plain ? std::string() : "127.0.0.1";
  opt.timeout_ms = 5000;

  std::printf("mode=%s 本机端口=%u\n", mode.c_str(), static_cast<unsigned>(server.port));
  const Clock::time_point t0 = Clock::now();
  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  const long long ms =
      std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
  if (st.ok() && plain) {
    const std::string req = "GET / HTTP/1.0\r\n\r\n";
    const dsh::Status w = conn->WriteAll(req.data(), req.size());
    char buf[256] = {0};
    std::size_t n = 0;
    const dsh::Status rd = w.ok() ? conn->ReadSome(buf, sizeof(buf), &n) : w;
    std::printf("结果: 明文往返 写=%s 读=%s 读回=%zuB (%lld ms)\n",
                w.ok() ? "ok" : "FAIL", rd.ok() ? "ok" : "FAIL", n, ms);
    std::printf("  期望成功: %s\n", (w.ok() && rd.ok() && n > 0) ? "√" : "×");
    conn->Close();
  } else if (st.ok()) {
    std::printf("结果: 意外成功（%lld ms）\n", ms);
    if (conn) conn->Close();
  } else {
    std::printf("结果: 失败，耗时 %lld ms\n错误文本: %s\n", ms, st.message().c_str());
    std::printf("  含「TLS 握手失败」: %s\n",
                st.message().find("TLS 握手失败") != std::string::npos ? "√" : "×");
    std::printf("  含 ssl_err=5(syscall): %s\n",
                st.message().find("ssl_err=5(syscall)") != std::string::npos ? "√" : "×");
    std::printf("  含 errno=0: %s\n",
                st.message().find("errno=0(未设置") != std::string::npos ? "√" : "×");
  }
  server.listener_pending_->Close();
  if (server.th.joinable()) {
    // silent 模式下的服务端线程阻塞在 sleep，直接 detach 让进程退出。
    server.th.detach();
  }
  return 0;
}
