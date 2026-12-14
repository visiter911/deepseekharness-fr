// SPDX-License-Identifier: Apache-2.0
// tools/tls_attribution_probe.cc —— 验证「握手失败」与「证书校验失败」不再混淆。
//
// 背景（真机实测）：Android 的 libssl.so 是 BoringSSL，SSL_get_verify_result()
// 在「校验从未执行」时返回 65 (Invalid certificate verification context)。
// 旧实现在握手失败后先读这个值、非 0 就报「TLS 证书校验失败」，于是所有握手
// 失败都被误诊成证书问题，真正可诊断的 ssl_err/errno/ERR 三路信息永远打不出来。
//
// 本探针只连一次目标，断言返回的报错文本里：
//   * 含 "TLS 握手失败"；
//   * 含 ssl_err / errno 三路诊断；
//   * **不含** "TLS 证书校验失败"。
//
// 用法：见 tools/build_tls_probe.ps1
#include <cstdio>
#include <memory>
#include <string>

#include "dsh/core/net.h"

int main(int argc, char** argv) {
  const std::string host = argc > 1 ? argv[1] : "1.1.1.1";
  const int port = argc > 2 ? std::atoi(argv[2]) : 80;  // 故意用 80：只讲 HTTP

  dsh::ConnectOptions opt;
  opt.host = host;
  opt.port = static_cast<std::uint16_t>(port);
  opt.tls = true;              // 对着明文端口做 TLS 握手，必然失败
  opt.tls_server_name = host;
  opt.timeout_ms = 8000;

  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  std::printf("connect ok=%d\n", st.ok() ? 1 : 0);
  std::printf("message: %s\n", st.message().c_str());

  const bool has_handshake = st.message().find("TLS 握手失败") != std::string::npos;
  const bool has_triple = st.message().find("ssl_err=") != std::string::npos &&
                          st.message().find("errno=") != std::string::npos;
  const bool wrongly_blames_cert =
      st.message().find("TLS 证书校验失败") != std::string::npos;

  std::printf("\n=== 判定 ===\n");
  std::printf("  含「TLS 握手失败」        : %s\n", has_handshake ? "√" : "×");
  std::printf("  含 ssl_err/errno 三路诊断 : %s\n", has_triple ? "√" : "×");
  std::printf("  误报「证书校验失败」      : %s\n", wrongly_blames_cert ? "× 出现（不合格）" : "√ 未出现");
  return (has_handshake && has_triple && !wrongly_blames_cert) ? 0 : 1;
}
