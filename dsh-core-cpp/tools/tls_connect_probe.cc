// TLS 探针：用真实 net_posix 实现连 https 端点，验证握手 + 证书校验 + 读。
#include <cstdio>
#include <memory>
#include <string>

#include "dsh/core/net.h"

int main() {
  std::printf("caps: %s\n", dsh::NetCapabilities().c_str());
  const char* hosts[] = {"amr-link.open-design.ai", "api.deepseek.com", "www.google.com"};
  for (const char* h : hosts) {
    dsh::ConnectOptions opt;
    opt.host = h;
    opt.port = 443;
    opt.tls = true;
    opt.timeout_ms = 15000;
    std::unique_ptr<dsh::Connection> conn;
    const dsh::Status st = dsh::Connect(opt, &conn);
    if (!st.ok()) {
      std::printf("%-30s FAILED code=%s msg=%s\n", h,
                  "(code)", st.message().c_str());
      continue;
    }
    std::printf("%-30s TLS OK peer=%s\n", h, conn->PeerAddress().c_str());
    // 发一个最小 HTTP GET，确认加密通道能双向传输。
    const std::string req = std::string("GET / HTTP/1.1\r\nHost: ") + h +
                            "\r\nConnection: close\r\n\r\n";
    const dsh::Status wr = conn->WriteAll(req.data(), req.size());
    if (!wr.ok()) {
      std::printf("  write failed: %s\n", wr.message().c_str());
      continue;
    }
    char buf[512] = {0};
    std::size_t got = 0;
    const dsh::Status rd = conn->ReadSome(buf, sizeof(buf) - 1, &got);
    if (rd.ok() && got > 0) {
      // 只打第一行，够证明握手与解密都成功。
      std::string head(buf, got);
      const std::size_t nl = head.find("\r\n");
      std::printf("  recv %zu bytes: %s\n", got,
                  head.substr(0, nl == std::string::npos ? got : nl).c_str());
    } else {
      std::printf("  read failed: %s\n", rd.message().c_str());
    }
    conn->Close();
  }
  return 0;
}
