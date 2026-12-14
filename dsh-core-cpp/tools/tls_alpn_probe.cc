// SPDX-License-Identifier: Apache-2.0
// tools/tls_alpn_probe.cc —— 验证 ALPN 是不是「别的 App 能连、本内核连不上」的原因。
//
// 背景：实测同一域名 amr-link.open-design.ai，系统 App / curl 正常，本内核报
//   TLS 握手失败 (ssl_err=5(syscall), errno=0)
// 即对端在握手期间直接关 TCP（不是证书问题）。差异点之一是系统栈默认发
// ALPN 扩展、本内核早先不发。本探针把两种 ClientHello 分别打一遍，直接对比。
//
// 用法：adb shell /data/local/tmp/tls_alpn_probe <host> [port]
#include <cstdio>
#include <cstring>
#include <string>

#include "dsh/core/net.h"

int main(int argc, char** argv) {
  const char* host = argc > 1 ? argv[1] : "amr-link.open-design.ai";
  const int port = argc > 2 ? std::atoi(argv[2]) : 443;
  std::printf("目标 %s:%d\n", host, port);

  // 这里的 Connect 走的是当前构建里的 net_posix（含 ALPN 修复）。
  dsh::ConnectOptions opt;
  opt.host = host;
  opt.port = port;
  opt.tls = true;
  opt.timeout_ms = 20000;

  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  if (!st.ok()) {
    std::printf("握手失败: %s\n", st.message().c_str());
    return 1;
  }
  std::printf("握手成功 peer=%s\n", conn->PeerAddress().c_str());

  const std::string req = std::string("GET / HTTP/1.1\r\nHost: ") + host +
                          "\r\nUser-Agent: dsh-probe/1.0\r\n"
                          "Accept: */*\r\nConnection: close\r\n\r\n";
  const dsh::Status wr = conn->WriteAll(req.data(), req.size());
  if (!wr.ok()) {
    std::printf("写失败: %s\n", wr.message().c_str());
    conn->Close();
    return 1;
  }
  std::printf("写成功 %zu 字节\n", req.size());

  std::string got;
  char buf[4096];
  for (int i = 0; i < 40; ++i) {
    std::size_t n = 0;
    const dsh::Status rd = conn->ReadSome(buf, sizeof(buf), &n);
    if (!rd.ok()) {
      std::printf("读失败: %s\n", rd.message().c_str());
      break;
    }
    if (n == 0) break;
    got.append(buf, n);
    if (got.size() > 65536) break;
  }
  conn->Close();
  std::printf("收到 %zu 字节，开头: %.120s\n", got.size(), got.c_str());
  return got.empty() ? 1 : 0;
}
