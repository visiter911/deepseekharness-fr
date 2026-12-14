// SPDX-License-Identifier: Apache-2.0
// tools/dns_probe.cc —— 临时探针：验证 net_posix.cc 的 DNS 解析路径。
//
// 用法（NDK clang++，x86_64 模拟器）：
//   clang++ --target=x86_64-none-linux-android24 --sysroot=$SYS \
//     -I include -static-libstdc++ -ldl -o dns_probe \
//     tools/dns_probe.cc src/foundation/net_posix.cc
//
// 它做三件事：
//   1. 直接 getaddrinfo 域名，打印地址族顺序（证明系统 DNS 可用）；
//   2. 用 dsh::Connect() 直连域名 :443（明文 TCP），证明 ParseAddress 的
//      DNS 分支 + Connect 全链路可用；
//   3. 用 dsh::Connect() 直连 IP 字面量，证明 inet_pton 快路径没被改坏，
//      并验证非法域名的错误码是 kTransport。
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/types.h>

#include <cstdio>
#include <cstring>
#include <string>

#include "dsh/core/net.h"

namespace {

void PrintAddr(const ::addrinfo* it) {
  char buf[INET6_ADDRSTRLEN] = {0};
  if (it->ai_family == AF_INET) {
    const auto* v4 = reinterpret_cast<const sockaddr_in*>(it->ai_addr);
    ::inet_ntop(AF_INET, &v4->sin_addr, buf, sizeof(buf));
    std::printf("    AF_INET  %s\n", buf);
  } else if (it->ai_family == AF_INET6) {
    const auto* v6 = reinterpret_cast<const sockaddr_in6*>(it->ai_addr);
    ::inet_ntop(AF_INET6, &v6->sin6_addr, buf, sizeof(buf));
    std::printf("    AF_INET6 %s\n", buf);
  } else {
    std::printf("    family=%d\n", it->ai_family);
  }
}

// 与 net_posix.cc 里的选择策略一致：先 AF_INET，找不到再 AF_INET6。
void ProbeGetAddrInfo(const char* host) {
  std::printf("[1] getaddrinfo(\"%s\")\n", host);
  ::addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  hints.ai_flags = AI_ADDRCONFIG;
  ::addrinfo* raw = nullptr;
  const int rc = ::getaddrinfo(host, nullptr, &hints, &raw);
  if (rc != 0 || raw == nullptr) {
    std::printf("    FAILED rc=%d (%s)\n", rc, ::gai_strerror(rc));
    return;
  }
  int v4 = 0;
  int v6 = 0;
  for (const ::addrinfo* it = raw; it != nullptr; it = it->ai_next) {
    PrintAddr(it);
    if (it->ai_family == AF_INET) ++v4;
    if (it->ai_family == AF_INET6) ++v6;
  }
  std::printf("    -> v4=%d v6=%d, net_posix 会选 %s\n", v4, v6, v4 > 0 ? "IPv4" : "IPv6");
  ::freeaddrinfo(raw);
}

void ProbeConnect(const std::string& host, std::uint16_t port) {
  std::printf("[dsh::Connect] %s:%u\n", host.c_str(), port);
  dsh::ConnectOptions opt;
  opt.host = host;
  opt.port = port;
  opt.timeout_ms = 10000;
  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  if (!st.ok()) {
    const char* code = dsh::ErrorCodeName(st.code());
    if (code == nullptr) code = "?";
    std::printf("    FAILED code=%s msg=%s\n", code, st.message().c_str());
    return;
  }
  std::printf("    OK peer=%s\n", conn->PeerAddress().c_str());
  conn->Close();
}

}  // namespace

int main() {
  std::printf("== NetCapabilities ==\n%s\n\n", dsh::NetCapabilities().c_str());

  ProbeGetAddrInfo("amr-link.open-design.ai");
  std::printf("\n");

  ProbeConnect("amr-link.open-design.ai", 443);
  std::printf("\n");

  ProbeConnect("1.1.1.1", 443);
  std::printf("\n");

  // 注意：Android 模拟器的 DNS 代理会对未知名字返回 198.18.x.x 的“假地址”，
  // 所以 .invalid 名字也能连上——这不是 ParseAddress 的问题。真正的解析失败
  // 用一个超长（>253 字节）的主机名触发，getaddrinfo 会直接返回 EAI_NONAME。
  ProbeConnect("this-host-does-not-exist.invalid", 443);
  std::printf("\n");

  ProbeConnect(std::string(300, 'a') + ".invalid", 443);
  std::printf("\n");

  ProbeConnect("", 443);
  std::printf("\n");

  return 0;
}
