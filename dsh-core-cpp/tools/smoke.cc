// SPDX-License-Identifier: Apache-2.0
// tools/smoke.cc —— 端到端冒烟：真起服务器、真走 HTTP。
//
// 不用测试框架，直接打印 PASS/FAIL，退出码即失败数。
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string>

#include "dsh/core/engine.h"
#include "dsh/core/net.h"
#include "dsh/core/server.h"

namespace {

int g_failures = 0;

void Check(bool cond, const char* what) {
  std::printf("%s %s\n", cond ? "PASS" : "FAIL", what);
  if (!cond) ++g_failures;
}

/// 发一个 HTTP 请求，读到 Content-Length 满足或对端关闭为止。
std::string HttpCall(std::uint16_t port, const std::string& request) {
  dsh::ConnectOptions opts;
  opts.host = "127.0.0.1";
  opts.port = port;
  opts.timeout_ms = 5000;
  std::unique_ptr<dsh::Connection> conn;
  if (!dsh::Connect(opts, &conn).ok()) return std::string();
  conn->WriteAll(request.data(), request.size());

  std::string response;
  char buf[8192];
  for (;;) {
    std::size_t n = 0;
    if (!conn->ReadSome(buf, sizeof(buf), &n).ok()) break;
    if (n == 0) break;
    response.append(buf, n);
    const std::size_t head_end = response.find("\r\n\r\n");
    if (head_end == std::string::npos) continue;
    const std::size_t cl_pos = response.find("Content-Length: ");
    if (cl_pos == std::string::npos || cl_pos > head_end) break;
    const long long want = std::atoll(response.c_str() + cl_pos + 16);
    if (static_cast<long long>(response.size() - (head_end + 4)) >= want) break;
  }
  conn->Close();
  return response;
}

/// 组装一个带 cookie 的 JSON POST 请求。
std::string JsonPost(const std::string& path, const std::string& cookie,
                     const std::string& body) {
  std::string req = "POST " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += "Content-Type: application/json\r\n";
  req += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  req += "Connection: close\r\n\r\n";
  req += body;
  return req;
}

/// 组装一个一元 RPC 信封。
std::string Envelope(const std::string& rpc_id, const std::string& method,
                     const std::string& args) {
  std::string body = "{\"type\":\"client-request\",\"rpcId\":\"";
  body += rpc_id;
  body += "\",\"method\":\"" + method + "\",\"payload\":{\"args\":";
  body += args;
  body += "}}";
  return body;
}

}  // namespace

int main() {
  using namespace dsh;

  EngineConfig cfg;
  cfg.home_dir = ".\\smoke-home";
  cfg.cwd = ".";
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "smoke-token-0123456789abcdef";
  cfg.llm_base_url = "http://127.0.0.1:18080";
  cfg.llm_model = "deepseek-v4.1-flash";

  Engine engine(cfg);
  const Status started = engine.Start();
  Check(started.ok(), "engine.Start()");
  if (!started.ok()) {
    std::printf("  reason: %s\n", started.message().c_str());
    return 1;
  }

  Server server(&engine, cfg.bind_host, 0);
  const Status listening = server.Start();
  Check(listening.ok(), "server.Start()");
  if (!listening.ok()) {
    std::printf("  reason: %s\n", listening.message().c_str());
    return 1;
  }
  const std::uint16_t port = server.port();
  std::printf("  listening on 127.0.0.1:%u\n", static_cast<unsigned>(port));

  // ---- 1. 凭据交换 ----
  const std::string token_resp = HttpCall(port,
      "GET /?token=smoke-token-0123456789abcdef HTTP/1.1\r\n"
      "Host: 127.0.0.1\r\nConnection: close\r\n\r\n");
  Check(token_resp.rfind("HTTP/1.1 303", 0) == 0, "GET /?token= -> 303");
  Check(token_resp.find("dsh-auth-") != std::string::npos, "Set-Cookie has dsh-auth");

  std::string cookie;
  {
    const std::size_t at = token_resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = token_resp.find("\r\n", at);
      cookie = token_resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "cookie extracted");

  // ---- 2. 无 cookie 被拒 ----
  const std::string anon = HttpCall(port, JsonPost("/api/session/list", "",
      Envelope("r0", "session/list", "{\"_request\":{}}")));
  Check(anon.rfind("HTTP/1.1 401", 0) == 0, "no cookie -> 401");

  // ---- 3. session/list ----
  const std::string list_resp = HttpCall(port, JsonPost("/api/session/list", cookie,
      Envelope("r1", "session/list", "{\"_request\":{}}")));
  Check(list_resp.rfind("HTTP/1.1 200", 0) == 0, "session/list -> 200");
  Check(list_resp.find("\"ok\":true") != std::string::npos, "session/list ok=true");
  Check(list_resp.find("\"items\":[") != std::string::npos, "session/list has items");

  // ---- 4. session/create ----
  const std::string create_resp = HttpCall(port, JsonPost("/api/session/create", cookie,
      Envelope("r2", "session/create", "{\"request\":{}}")));
  Check(create_resp.rfind("HTTP/1.1 200", 0) == 0, "session/create -> 200");
  Check(create_resp.find("session-") != std::string::npos, "session/create gives id");

  // ---- 5. 未知端点 ----
  const std::string bad_resp = HttpCall(port, JsonPost("/api/nope/nope", cookie,
      Envelope("r3", "nope/nope", "{}")));
  Check(bad_resp.find("gateway/not-found") != std::string::npos, "unknown -> not-found");

  // ---- 6. 错误的 args 形状 ----
  const std::string shape_resp = HttpCall(port, JsonPost("/api/session/list", cookie,
      Envelope("r4", "session/list", "{\"request\":{}}")));
  Check(shape_resp.find("gateway/arguments-invalid") != std::string::npos,
        "wrong shape -> arguments-invalid");

  server.Stop();
  engine.Stop();

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
