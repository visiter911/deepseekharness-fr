// SPDX-License-Identifier: Apache-2.0
// tools/trust_fence_probe.cc —— 信任栅栏（Host / Origin / sec-fetch-site）与
// /api/remote.mux 升级认证的端到端探针（真 socket，真 HTTP/1.1 字节）。
//
// 验证对象：dsh-core-cpp/src/core/server.cc 的 IsTrustedApiRequest / RejectUpgrade /
// HasValidBrowserCookie（原版出处逐条写在该文件的注释里：
// @deepseek-ai/dsh-client-connection/src/api-request-trust.ts:121-151、rpc-host.ts:129-167）。
//
// 判定表（机器可验的断言，失败即退出码非 0）：
//   [1] GET /?token=...            Host: 127.0.0.1:<port>                  -> 303（凭据交换不过栅栏）
//   [2] POST /api/session/list     Host: 127.0.0.1:<port> + cookie         -> 200（正常来源通过）
//   [3] 同上 + Origin: http://127.0.0.1:<port>                           -> 200（同源 Origin 通过）
//   [4] POST /api/session/list     Host: attacker.com                     -> 403（DNS rebinding）
//   [5] POST /api/session/list     Host: 127.0.0.1:<port> + Origin: http://evil.example -> 403（CSRF）
//   [6] POST /api/session/list     Host: 127.0.0.1:<port> + sec-fetch-site: cross-site  -> 403
//   [7] POST /api/session/list     无 Host 头                              -> 403
//   [8] POST /api/session/list     Host: 127.0.0.1:<port> 但无 cookie     -> 401（栅栏通过、认证失败）
//   [9] GET /api/remote.mux 升级    无 cookie                              -> 401（不能裸升级）
//   [10] 同上 + 伪造 Host: attacker.com + cookie                          -> 403（栅栏先于认证）
//   [11] 同上 + Host: 127.0.0.1:<port> + cookie                            -> 101（正常 mux 升级）
//   [12] Host: localhost:<port> 交换到的 cookie，配 Host: attacker.com     -> 403（authority 绑定不被绕）
//
// 编译与运行（与 tools/build_permission_probe.ps1 同一套 NDK 参数）：
//   pwsh -File tools\\build_trust_fence_probe.ps1
//   adb -s emulator-5554 push build-android-x64/trust_fence_probe /data/local/tmp/
//   adb -s emulator-5554 shell chmod 755 /data/local/tmp/trust_fence_probe
//   adb -s emulator-5554 shell /data/local/tmp/trust_fence_probe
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

/// 发一个 HTTP 请求并读回响应字节（读到 Content-Length 满足或对端关闭）。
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
    // 101 没有 Content-Length，按「见到响应头」即可返回。
    if (response.rfind("HTTP/1.1 101", 0) == 0) break;
    const std::size_t cl_pos = response.find("Content-Length: ");
    if (cl_pos == std::string::npos || cl_pos > head_end) break;
    const long long want = std::atoll(response.c_str() + cl_pos + 16);
    if (static_cast<long long>(response.size() - (head_end + 4)) >= want) break;
  }
  conn->Close();
  return response;
}

/// 组装一个 POST /api 请求；host 为空表示**不带 Host 头**。
std::string ApiPost(const std::string& host, const std::string& cookie,
                    const std::string& extra_headers, const std::string& body) {
  std::string req = "POST /api/session/list HTTP/1.1\r\n";
  if (!host.empty()) req += "Host: " + host + "\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += extra_headers;
  req += "Content-Type: application/json\r\n";
  req += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  req += "Connection: close\r\n\r\n";
  req += body;
  return req;
}

/// 组装 /api/remote.mux 的 WebSocket 升级请求；host 为空表示不带 Host 头。
std::string MuxUpgrade(const std::string& host, const std::string& cookie,
                       const std::string& extra_headers) {
  std::string req = "GET /api/remote.mux HTTP/1.1\r\n";
  if (!host.empty()) req += "Host: " + host + "\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += extra_headers;
  req += "Upgrade: websocket\r\n";
  req += "Connection: Upgrade\r\n";
  req += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
  req += "Sec-WebSocket-Version: 13\r\n\r\n";
  return req;
}

/// 从 Set-Cookie 头里取 "name=value" 段（探针只要这一对，不需要属性）。
std::string ExtractCookie(const std::string& response) {
  const std::size_t at = response.find("dsh-auth-");
  if (at == std::string::npos) return std::string();
  const std::size_t end = response.find("\r\n", at);
  const std::string pair = response.substr(at, end - at);
  const std::size_t semi = pair.find("; ");
  return semi == std::string::npos ? pair : pair.substr(0, semi);
}

bool HasStatus(const std::string& response, const char* status_line) {
  return response.rfind(status_line, 0) == 0;
}

}  // namespace

int main() {
  using namespace dsh;

  EngineConfig cfg;
  // 探针自己的 home，避免动用户真实会话数据（与其它探针同口径）。
  cfg.home_dir = "./trust-fence-home";
  cfg.cwd = ".";
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "trust-fence-probe-token-0123456789abcdef";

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
  const std::string authority =
      std::string("127.0.0.1:") + std::to_string(static_cast<unsigned>(port));
  std::printf("  listening on %s（bind_host=%s）\n", authority.c_str(),
              cfg.bind_host.c_str());

  const std::string rpc_body =
      "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"session/list\","
      "\"payload\":{\"args\":{\"_request\":{}}}}";

  // ---- [1] 凭据交换：GET /?token= 不过栅栏（原版 frontend-static 的 authorizeIndex 同）----
  const std::string token_resp = HttpCall(port,
      "GET /?token=trust-fence-probe-token-0123456789abcdef HTTP/1.1\r\n"
      "Host: " + authority + "\r\nConnection: close\r\n\r\n");
  Check(HasStatus(token_resp, "HTTP/1.1 303"), "[1] GET /?token= (Host 正常) -> 303");
  const std::string cookie = ExtractCookie(token_resp);
  Check(!cookie.empty(), "[1b] 拿到 dsh-auth-* cookie");
  if (cookie.empty()) return 1;

  // ---- [2] 正常 Host + cookie -> 200 ----
  const std::string ok_resp =
      HttpCall(port, ApiPost(authority, cookie, "", rpc_body));
  Check(HasStatus(ok_resp, "HTTP/1.1 200"), "[2] Host 正常 + cookie -> 200");
  Check(ok_resp.find("\"ok\":true") != std::string::npos, "[2b] 响应是正常 RPC 结果");

  // ---- [3] 同源 Origin 通过 ----
  const std::string same_origin =
      HttpCall(port, ApiPost(authority, cookie,
                             "Origin: http://" + authority + "\r\n", rpc_body));
  Check(HasStatus(same_origin, "HTTP/1.1 200"), "[3] 同源 Origin -> 200");

  // ---- [4] 伪造 Host（DNS rebinding）-> 403 ----
  const std::string bad_host =
      HttpCall(port, ApiPost("attacker.com", cookie, "", rpc_body));
  Check(HasStatus(bad_host, "HTTP/1.1 403"), "[4] 伪造 Host: attacker.com -> 403");

  // ---- [5] 跨源 Origin（CSRF）-> 403 ----
  const std::string bad_origin =
      HttpCall(port, ApiPost(authority, cookie, "Origin: http://evil.example\r\n", rpc_body));
  Check(HasStatus(bad_origin, "HTTP/1.1 403"), "[5] 跨源 Origin -> 403");

  // ---- [6] sec-fetch-site: cross-site -> 403 ----
  const std::string bad_fetch =
      HttpCall(port, ApiPost(authority, cookie, "Sec-Fetch-Site: cross-site\r\n", rpc_body));
  Check(HasStatus(bad_fetch, "HTTP/1.1 403"), "[6] sec-fetch-site: cross-site -> 403");

  // ---- [7] 无 Host 头 -> 403 ----
  const std::string no_host = HttpCall(port, ApiPost("", cookie, "", rpc_body));
  Check(HasStatus(no_host, "HTTP/1.1 403"), "[7] 无 Host 头 -> 403");

  // ---- [8] 栅栏通过但无 cookie -> 401（顺序：先栅栏后认证）----
  const std::string no_cookie = HttpCall(port, ApiPost(authority, "", "", rpc_body));
  Check(HasStatus(no_cookie, "HTTP/1.1 401"), "[8] Host 正常但无 cookie -> 401");

  // ---- [9] mux 升级：无 cookie -> 401（修复前这里是 101）----
  const std::string mux_anon = HttpCall(port, MuxUpgrade(authority, "", ""));
  Check(HasStatus(mux_anon, "HTTP/1.1 401"), "[9] mux 升级无 cookie -> 401（不是 101）");
  Check(mux_anon.find("HTTP/1.1 101") == std::string::npos, "[9b] mux 不再裸升级");

  // ---- [10] mux 升级：伪造 Host + 有 cookie -> 403（栅栏先于认证）----
  const std::string mux_bad_host = HttpCall(port, MuxUpgrade("attacker.com", cookie, ""));
  Check(HasStatus(mux_bad_host, "HTTP/1.1 403"), "[10] mux 升级伪造 Host -> 403");

  // ---- [11] mux 升级：正常 Host + cookie -> 101 ----
  const std::string mux_ok = HttpCall(port, MuxUpgrade(authority, cookie, ""));
  Check(HasStatus(mux_ok, "HTTP/1.1 101"), "[11] mux 升级正常 Host + cookie -> 101");
  Check(mux_ok.find("Sec-WebSocket-Accept:") != std::string::npos,
        "[11b] 101 带 Sec-WebSocket-Accept");

  // ---- [11c] 非 mux 路径的升级一律拒（原版升级路由表只有 '/api/remote.mux'）----
  const std::string mux_wrong_path = HttpCall(port, [&]() {
    std::string req = "GET /ws/other HTTP/1.1\r\nHost: " + authority +
                      "\r\nCookie: " + cookie + "\r\n";
    req += "Upgrade: websocket\r\nConnection: Upgrade\r\n";
    req += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
    req += "Sec-WebSocket-Version: 13\r\n\r\n";
    return req;
  }());
  Check(HasStatus(mux_wrong_path, "HTTP/1.1 404"),
        "[11c] 非 /api/remote.mux 路径的升级 -> 404（不再全站可升级）");

  // ---- [12] cookie 绑定 authority：Host 换成 attacker.com 不能绕过 ----
  const std::string bound = HttpCall(port,
      ApiPost("attacker.com", cookie, "Origin: http://" + authority + "\r\n", rpc_body));
  Check(HasStatus(bound, "HTTP/1.1 403"), "[12] 换 Host 不因 cookie 有效而放行");

  // ---- [13] 本机其它来源：Host 用 localhost 也应在回环白名单内 ----
  const std::string localhost_resp = HttpCall(port,
      ApiPost("localhost:" + std::to_string(static_cast<unsigned>(port)), cookie, "", rpc_body));
  // 注意：cookie 的 authority 是 127.0.0.1:port，localhost:port 算出来的是另一个 cookie 名，
  // 所以这里预期的结果是 401（栅栏通过、认证失败）—— 这正是原版「authority 绑定」的可观测后果。
  Check(HasStatus(localhost_resp, "HTTP/1.1 401"),
        "[13] Host: localhost 过栅栏但 cookie authority 不符 -> 401");

  server.Stop();
  engine.Stop();

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
