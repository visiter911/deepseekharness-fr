// SPDX-License-Identifier: Apache-2.0
// tools/v2_connect_probe.cc —— v2 cookie 与 operator 通道的端到端探针。
//
// 验证对象（task-85）：
//   * browser_auth.cc / browser_auth.h 的 v2 签发与校验（IssueApiCookie /
//     AuthenticateApi / ApiSessionCookie）与 operator 注册表；
//   * engine.cc 的 /connect 端点（1.5 段）；
//   * server.cc 的 mux 准入（v1 浏览器会话 或 v2 operator，且 operator 绑定 socket）。
//
// 原版依据（全部实读，行号已逐条复核）：
//   * v2 载荷多一个 id: PeerId        —— browser-auth.ts:36-39
//   * /connect 的 400/401/302 三分支   —— browser-auth.ts:314-348
//     - interactions 先校验后认证      :321-327
//     - tokens.length !== 1 才拒      :328-334
//     - publish 后签名、302 到 ./api/remote.mux —— :335-347
//   * 浏览器只认 v1，v2 是 API 通道    —— :356-358 / :366-369
//   * 两步准入：先 cookie 再查 peers 表 —— rpc-host.ts:129-137、145-162
//   * 升级拒绝 401/403/409 纯文本      —— stream-server.ts:486-497
//
// 判定表（失败即退出码非 0）：
//   [1]  GET /connect?token=<正确>&interactions=answer -> 302 + location ./api/remote.mux
//   [2]  Set-Cookie 的值以 "v2." 开头，且**不是** v1（浏览器通道不被污染）
//   [3]  cookie 里不含 launch token 原文 / base64url / base64 / hex
//   [4]  cookie 属性与 v1 完全一致（Max-Age=2592000/Path/Expires/HttpOnly/SameSite=Strict，
//        http 下无 Secure），且带 Referrer-Policy: no-referrer
//   [5]  interactions 省略 -> 默认 none，仍 302（原版 :322）
//   [6]  interactions=bogus / 出现两次 -> 400，且**不下发** Set-Cookie（先于认证）
//   [7]  错误 token -> 401 纯文本，不下发 Set-Cookie
//   [8]  没有 token -> 401
//   [9]  POST /connect -> 401（原版要求 GET）
//   [10] v2 载荷里确有 id，且该 id 已在注册表里（AuthenticateApi + Find）
//   [11] **v2 不能当浏览器会话**：POST /api/session/list 带 v2 cookie -> 401
//   [12] 同源 Host + v2 cookie 升级 mux -> 101
//   [13] v2 cookie 换 Host（authority 变了）升级 mux -> 401（authority 绑定）
//   [14] 同一张 v2 cookie 第二次升级 -> 409（operator 已被占用）
//   [15] mux 断开后 operator 被释放，同一张 v2 cookie 再升级 -> 401
//   [16] 重新 /connect 拿新 v2 cookie -> 可再次升级（101）
//   [17] v1 cookie 仍能升级 mux（浏览器通道未被回退）
//   [18] v1 cookie 仍能走 /api（浏览器通道未被回退）
//   [19] 伪造签名的 v2 -> 401；篡改 id 的 v2 -> 401
//   [20] 单元级：v2 与 v1 互不通过对方的校验函数
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/browser_auth.h"
#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/server.h"

namespace {

int g_failures = 0;

void Check(bool cond, const char* what) {
  std::printf("%s %s\n", cond ? "PASS" : "FAIL", what);
  if (!cond) ++g_failures;
}

/// 真 socket 往返：读到响应头 + Content-Length 满足（101 只看响应头）。
std::string HttpCall(std::uint16_t port, const std::string& request, bool* timed_out = nullptr) {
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
    if (response.rfind("HTTP/1.1 101", 0) == 0) break;
    const std::size_t cl_pos = response.find("Content-Length: ");
    if (cl_pos == std::string::npos || cl_pos > head_end) break;
    const long long want = std::atoll(response.c_str() + cl_pos + 16);
    if (static_cast<long long>(response.size() - (head_end + 4)) >= want) break;
  }
  conn->Close();
  if (timed_out != nullptr) *timed_out = false;
  return response;
}

std::string GetRequest(const std::string& host, const std::string& target,
                       const std::string& cookie) {
  std::string req = "GET " + target + " HTTP/1.1\r\n";
  if (!host.empty()) req += "Host: " + host + "\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += "Connection: close\r\n\r\n";
  return req;
}

std::string ApiPost(const std::string& host, const std::string& cookie,
                    const std::string& body) {
  std::string req = "POST /api/session/list HTTP/1.1\r\n";
  if (!host.empty()) req += "Host: " + host + "\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += "Content-Type: application/json\r\n";
  req += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  req += "Connection: close\r\n\r\n";
  req += body;
  return req;
}

std::string MuxUpgrade(const std::string& host, const std::string& cookie) {
  std::string req = "GET /api/remote.mux HTTP/1.1\r\n";
  if (!host.empty()) req += "Host: " + host + "\r\n";
  if (!cookie.empty()) req += "Cookie: " + cookie + "\r\n";
  req += "Upgrade: websocket\r\n";
  req += "Connection: Upgrade\r\n";
  req += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
  req += "Sec-WebSocket-Version: 13\r\n\r\n";
  return req;
}

bool HasStatus(const std::string& response, const char* status_line) {
  return response.rfind(status_line, 0) == 0;
}

/// 取响应的完整 Set-Cookie 行（不含 "Set-Cookie: " 前缀与 CRLF）。
std::string SetCookieLine(const std::string& response) {
  const std::size_t at = response.find("Set-Cookie: ");
  if (at == std::string::npos) return std::string();
  const std::size_t begin = at + std::string("Set-Cookie: ").size();
  std::size_t end = response.find("\r\n", begin);
  if (end == std::string::npos) end = response.size();
  return response.substr(begin, end - begin);
}

/// "name=value; attrs" -> name/value/attrs。
bool SplitCookie(const std::string& header, std::string* name, std::string* value,
                 std::string* attributes) {
  const std::size_t semi = header.find(';');
  const std::string first = header.substr(0, semi == std::string::npos ? header.size() : semi);
  const std::size_t eq = first.find('=');
  if (eq == std::string::npos) return false;
  *name = first.substr(0, eq);
  *value = first.substr(eq + 1);
  *attributes = semi == std::string::npos ? std::string() : header.substr(semi);
  return !name->empty() && !value->empty();
}

/// 一次 /connect 的产物。
struct ConnectResult {
  std::string response;
  int status = -1;
  std::string cookie_pair;  ///< "name=value"，可直接塞 Cookie 头
  std::string name;
  std::string value;
  std::string attributes;
};

ConnectResult DoConnect(std::uint16_t port, const std::string& host, const std::string& query) {
  ConnectResult out;
  out.response = HttpCall(port, GetRequest(host, "/connect?" + query, ""));
  if (out.response.size() >= 12) out.status = std::atoi(out.response.substr(9, 3).c_str());
  const std::string line = SetCookieLine(out.response);
  if (!line.empty() && SplitCookie(line, &out.name, &out.value, &out.attributes)) {
    out.cookie_pair = out.name + "=" + out.value;
  }
  return out;
}

std::string ListRpcBody() {
  return "{\"type\":\"client-request\",\"rpcId\":\"p\","
         "\"method\":\"session/list\",\"payload\":{\"args\":{}}}";
}

/// base64url 编码（搜 token 的各种变形用）。
std::string Base64Url(const std::string& raw) {
  return dsh::browserauth::Base64UrlEncode(raw);
}

}  // namespace

int main() {
  using namespace dsh;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string token = "probe-token-v2-connect-0123456789";
  const std::string home = "./v2-connect-home";
  std::system(("rm -rf '" + home + "'").c_str());
  std::system(("mkdir -p '" + home + "'").c_str());

  std::printf("== v2 cookie / operator 通道探针（原版 browser-auth.ts:314-369）==\n");

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = token;
  cfg.default_workspace_root = home + "/workspace";
  Engine engine(cfg);
  const Status started = engine.Start();
  Check(started.ok(), "[0] engine.Start()");
  if (!started.ok()) {
    std::printf("  reason: %s\n", started.message().c_str());
    return 1;
  }
  Server server(&engine, cfg.bind_host, 0);
  Check(server.Start().ok(), "[0] server.Start()");
  const std::uint16_t port = server.port();
  const std::string authority = "127.0.0.1:" + std::to_string(port);
  std::printf("[0] authority = %s\n", authority.c_str());

  // 注册表从干净状态开始（同进程内若有别的 Engine 已发布过，不影响本 tenant）。
  browserauth::ApiOperatorRegistry::Instance().Clear();

  // ---- [1] 正常 /connect ----
  ConnectResult connect = DoConnect(port, authority, "token=" + token + "&interactions=answer");
  Check(connect.status == 302, "[1] GET /connect?token=<正确>&interactions=answer -> 302");
  Check(connect.response.find("Location: ./api/remote.mux") != std::string::npos,
        "[1] Location: ./api/remote.mux（原版 :341）");
  Check(!connect.cookie_pair.empty(), "[1] 302 响应带 Set-Cookie");

  // ---- [2] cookie 是 v2，不是 v1 ----
  Check(connect.value.rfind("v2.", 0) == 0, "[2] cookie 值以 \"v2.\" 开头（原版 :338）");
  Check(connect.value.rfind("v1.", 0) != 0, "[2] 不是 v1（v2 永不当浏览器会话）");

  // ---- [3] 不含 token 原文/编码 ----
  {
    const bool raw_hit = connect.value.find(token) != std::string::npos;
    Check(!raw_hit && connect.response.find(token) == std::string::npos,
          "[3] 整个 302 响应字节里不含 launch token 原文");
    // base64 变形（把 base64url 换回标准字母表）
    std::string plain = Base64Url(token);
    for (char& c : plain) {
      if (c == '-') c = '+';
      if (c == '_') c = '/';
    }
    Check(connect.value.find(Base64Url(token)) == std::string::npos &&
              connect.value.find(plain) == std::string::npos &&
              connect.value.find(HexEncode(Bytes(token))) == std::string::npos,
          "[3] cookie 值里不含 token 的 base64url/base64/hex 编码");
  }

  // ---- [4] 属性与 v1 完全一致 ----
  {
    Check(connect.attributes.find("Max-Age=2592000") != std::string::npos,
          "[4] Max-Age = 30 天 = 2592000 秒");
    Check(connect.attributes.find("Path=/") != std::string::npos, "[4] 有 Path=/");
    Check(connect.attributes.find("Expires=") != std::string::npos &&
              connect.attributes.find("GMT") != std::string::npos,
          "[4] Expires 是 HTTP-date");
    Check(connect.attributes.find("HttpOnly") != std::string::npos, "[4] 有 HttpOnly");
    Check(connect.attributes.find("SameSite=Strict") != std::string::npos,
          "[4] SameSite=Strict");
    Check(connect.attributes.find("Secure") == std::string::npos,
          "[4] http 监听不加 Secure");
    Check(connect.response.find("Referrer-Policy: no-referrer") != std::string::npos,
          "[4] 302 带 Referrer-Policy: no-referrer（原版 :342）");
    Check(connect.response.find("Cache-Control: no-store") != std::string::npos,
          "[4] 302 带 Cache-Control: no-store（原版 :340）");
  }

  // ---- [5] interactions 省略 -> none ----
  {
    const ConnectResult r = DoConnect(port, authority, "token=" + token);
    Check(r.status == 302, "[5] 省略 interactions -> 302（默认 none，原版 :322）");
    Check(r.value.rfind("v2.", 0) == 0, "[5] 仍然签发 v2");
  }

  // ---- [6] 非法 interactions -> 400 且不下发 cookie ----
  {
    const ConnectResult bad = DoConnect(port, authority, "token=" + token + "&interactions=bogus");
    Check(bad.status == 400, "[6] interactions=bogus -> 400（原版 :323-327）");
    Check(SetCookieLine(bad.response).empty(), "[6] 400 不下发 Set-Cookie");
    const ConnectResult twice =
        DoConnect(port, authority, "token=" + token + "&interactions=answer&interactions=none");
    Check(twice.status == 400, "[6] interactions 出现两次 -> 400（declarations.length > 1）");
    Check(SetCookieLine(twice.response).empty(), "[6] 重复声明不下发 Set-Cookie");
    // 关键：非法 interactions 即使 token 错也还是 400（校验先于认证）。
    const ConnectResult bad_token =
        DoConnect(port, authority, "token=wrong&interactions=nope");
    Check(bad_token.status == 400,
          "[6] interactions 非法时先回 400（校验先于认证，原版顺序 :321-327 在 :328-334 之前）");
  }

  // ---- [7] 错误 token -> 401 ----
  {
    const ConnectResult r = DoConnect(port, authority, "token=wrong-token&interactions=answer");
    Check(r.status == 401, "[7] 错误 token -> 401");
    Check(SetCookieLine(r.response).empty(), "[7] 错误 token 不下发 Set-Cookie");
    Check(r.response.find("text/plain") != std::string::npos,
          "[7] 401 是纯文本（原版 writeUnauthorized :385-393）");
  }

  // ---- [8] 没有 token -> 401 ----
  {
    const ConnectResult r = DoConnect(port, authority, "interactions=answer");
    Check(r.status == 401, "[8] 无 token -> 401");
  }

  // ---- [9] POST /connect -> 401 ----
  {
    const std::string resp = HttpCall(
        port, [&] {
          std::string req = "POST /connect?token=" + token + "&interactions=answer HTTP/1.1\r\n";
          req += "Host: " + authority + "\r\n";
          req += "Content-Length: 0\r\n";
          req += "Connection: close\r\n\r\n";
          return req;
        }());
    Check(HasStatus(resp, "HTTP/1.1 401"), "[9] POST /connect -> 401（原版要求 GET，:330）");
  }

  // ---- [10] v2 载荷里的 id 已进注册表 ----
  std::string operator_id;
  {
    const browserauth::BrowserAuth auth =
        browserauth::BrowserAuth::FromLaunchToken(token);
    std::string id;
    const std::int64_t now = [&] {
      // 用真实 now：cookie 是刚签的，必须落在有效期内。
      using namespace std::chrono;
      return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
    }();
    Check(auth.AuthenticateApi(connect.value, authority, now, &id),
          "[10] AuthenticateApi 接受 v2");
    Check(!id.empty(), "[10] v2 载荷解出非空 id（原版 :178-179 要求非空）");
    operator_id = id;
    const std::string tenant = browserauth::ApiOperatorRegistry::TenantKey(auth.secret());
    browserauth::ApiOperator op;
    Check(browserauth::ApiOperatorRegistry::Instance().Find(tenant, id, now, &op),
          "[10] 该 id 在 operator 注册表里（publish 已生效）");
    Check(op.answers, "[10] interactions=answer 被记录到 operator");
    // v1 的 IsAuthenticated 必须拒绝 v2（原版 :356-358）。
    Check(!auth.IsAuthenticated(connect.value, authority, now),
          "[10] IsAuthenticated（浏览器会话）拒绝 v2");
  }

  // ---- [11] v2 不能当浏览器会话 ----
  {
    const std::string resp = HttpCall(port, ApiPost(authority, connect.cookie_pair, ListRpcBody()));
    Check(HasStatus(resp, "HTTP/1.1 401"),
          "[11] **v2 cookie 走普通 RPC -> 401**（v2 绝非浏览器会话）");
    Check(resp.find("\"result\"") == std::string::npos, "[11] 401 没有返回 RPC 结果");
  }

  // ---- [12] v2 能升级 mux ----
  {
    const std::string up = HttpCall(port, MuxUpgrade(authority, connect.cookie_pair));
    Check(HasStatus(up, "HTTP/1.1 101"), "[12] v2 cookie 升级 mux -> 101");
    Check(up.find("Sec-WebSocket-Accept:") != std::string::npos, "[12] 101 带握手验收头");
    // 连接已在 HttpCall 里 Close（对端关闭）-> server 侧 release 生效。
  }

  // ---- [13] 换 authority 的 v2 -> 401 ----
  {
    const std::string other_host = "127.0.0.1:" + std::to_string(port + 1);
    const std::string up = HttpCall(port, MuxUpgrade(other_host, connect.cookie_pair));
    Check(HasStatus(up, "HTTP/1.1 401"),
          "[13] 换 Host 后同一 v2 cookie 升级 -> 401（authority 绑定）");
  }

  // ---- [14]/[15] 已被占用 / 已释放 ----
  {
    // 先拿一张新 cookie 用于占用测试。
    const ConnectResult c2 = DoConnect(port, authority, "token=" + token + "&interactions=answer");
    Check(c2.status == 302, "[14] 重新 /connect -> 302（可再签一张）");
    // 用裸 socket 保持第一条 mux 连接不断开。
    ConnectOptions opts;
    opts.host = "127.0.0.1";
    opts.port = port;
    opts.timeout_ms = 5000;
    std::unique_ptr<Connection> first;
    Check(Connect(opts, &first).ok(), "[14] 建第一条 mux socket");
    const std::string up_req = MuxUpgrade(authority, c2.cookie_pair);
    first->WriteAll(up_req.data(), up_req.size());
    std::string head;
    char buf[4096];
    for (;;) {
      std::size_t n = 0;
      if (!first->ReadSome(buf, sizeof(buf), &n).ok() || n == 0) break;
      head.append(buf, n);
      if (head.find("\r\n\r\n") != std::string::npos) break;
    }
    Check(HasStatus(head, "HTTP/1.1 101"), "[14] 第一条 mux 升级成功");
    // 同一张 cookie 再升级 -> 409（原版 rpc-host.ts:150）。
    const std::string conflict = HttpCall(port, MuxUpgrade(authority, c2.cookie_pair));
    Check(HasStatus(conflict, "HTTP/1.1 409"),
          "[14] 同一 operator 第二次升级 -> 409（原版 :150 一 Peer 一 socket）");
    // 断开第一条 -> operator 被 release -> 同一张 cookie 再升级必须 401。
    first->Close();
    first.reset();
    // 等服务线程走到 done: 的 release。轮询到 401 或超时。
    bool released = false;
    for (int i = 0; i < 100; ++i) {
      const std::string again = HttpCall(port, MuxUpgrade(authority, c2.cookie_pair));
      if (HasStatus(again, "HTTP/1.1 401")) {
        released = true;
        break;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(30));
    }
    Check(released, "[15] mux 断开后 operator 被释放，同一 v2 cookie 再升级 -> 401");

    // ---- [16] 重新 /connect 才能再升级 ----
    const ConnectResult c3 = DoConnect(port, authority, "token=" + token);
    Check(c3.status == 302 && !c3.cookie_pair.empty(), "[16] 再次 /connect 拿到新 v2");
    const std::string up3 = HttpCall(port, MuxUpgrade(authority, c3.cookie_pair));
    Check(HasStatus(up3, "HTTP/1.1 101"), "[16] 新 v2 cookie 可再次升级 mux -> 101");
  }

  // ---- [17]/[18] v1 浏览器通道未被回退 ----
  {
    const std::string exchange =
        HttpCall(port, GetRequest(authority, "/?token=" + token, ""));
    Check(HasStatus(exchange, "HTTP/1.1 303"), "[17] GET /?token= 仍回 303");
    const std::string line = SetCookieLine(exchange);
    std::string name, value, attrs;
    const bool split = SplitCookie(line, &name, &value, &attrs);
    Check(split && value.rfind("v1.", 0) == 0, "[17] 浏览器交换仍是 v1（未被 v2 污染）");
    const std::string pair = name + "=" + value;
    const std::string rpc = HttpCall(port, ApiPost(authority, pair, ListRpcBody()));
    Check(HasStatus(rpc, "HTTP/1.1 200"), "[18] v1 cookie 走 /api 仍 200（未回退）");
    const std::string up = HttpCall(port, MuxUpgrade(authority, pair));
    Check(HasStatus(up, "HTTP/1.1 101"), "[17] v1 cookie 仍能升级 mux（浏览器通道）");
  }

  // ---- [19] 篡改 ----
  {
    std::string head_v, body, sig;
    const std::size_t d1 = connect.value.find('.');
    const std::size_t d2 = connect.value.find('.', d1 + 1);
    head_v = connect.value.substr(0, d1);
    body = connect.value.substr(d1 + 1, d2 - d1 - 1);
    sig = connect.value.substr(d2 + 1);
    std::string tampered_body = body;
    if (!tampered_body.empty()) tampered_body[0] = tampered_body[0] == 'A' ? 'B' : 'A';
    const std::string bad_payload =
        connect.name + "=" + head_v + "." + tampered_body + "." + sig;
    Check(HasStatus(HttpCall(port, MuxUpgrade(authority, bad_payload)), "HTTP/1.1 401"),
          "[19] 篡改 v2 payload 后升级 mux -> 401");
    std::string tampered_sig = sig;
    if (!tampered_sig.empty()) tampered_sig[0] = tampered_sig[0] == 'A' ? 'B' : 'A';
    const std::string bad_sig =
        connect.name + "=" + head_v + "." + body + "." + tampered_sig;
    Check(HasStatus(HttpCall(port, MuxUpgrade(authority, bad_sig)), "HTTP/1.1 401"),
          "[19] 篡改 v2 signature 后升级 mux -> 401");
    // 用别的密钥重签（结构合法、签名合法但密钥错）
    const std::string wrong_key_value =
        "v2." + body + "." +
        browserauth::Base64UrlEncode(browserauth::HmacSha256("not-the-secret", body));
    Check(HasStatus(HttpCall(port, MuxUpgrade(authority, connect.name + "=" + wrong_key_value)),
                    "HTTP/1.1 401"),
          "[19] 别的密钥重签的 v2 -> 401");
  }

  // ---- [21] /connect 过信任栅栏（原版 rpc-host.ts:180-188）----
  {
    const ConnectResult forged = DoConnect(port, "attacker.com", "token=" + token);
    Check(forged.status == 403,
          "[21] /connect 伪造 Host -> 403（栅栏先于签发，原版 :181）");
    Check(SetCookieLine(forged.response).empty(),
          "[21] 被栅栏拒绝时绝不下发 v2 cookie");
    // 无 Host 头同样拒绝（fail-closed）。
    const std::string no_host =
        HttpCall(port, GetRequest("", "/connect?token=" + token, ""));
    Check(HasStatus(no_host, "HTTP/1.1 403"), "[21] /connect 无 Host -> 403");
    Check(SetCookieLine(no_host).empty(), "[21] 无 Host 不下发 v2 cookie");
    // 对照：GET /?token= 不过栅栏（原版 authorizeIndex，rpc-host.ts:193-195）。
    const std::string root_forged =
        HttpCall(port, GetRequest("attacker.com", "/?token=" + token, ""));
    Check(HasStatus(root_forged, "HTTP/1.1 303"),
          "[21] 对照：GET /?token= 不过栅栏，伪造 Host 仍 303（与原版一致）");
  }

  // ---- [20] 单元级：v1/v2 互不通过对方的校验 ----
  {
    const browserauth::BrowserAuth auth = browserauth::BrowserAuth::FromLaunchToken(token);
    using namespace std::chrono;
    const std::int64_t now =
        duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
    const std::string v1 = auth.IssueCookie(authority, now);
    const std::string v2 = auth.IssueApiCookie(authority, "peer-unit-test", now);
    Check(v1.rfind("v1.", 0) == 0 && v2.rfind("v2.", 0) == 0, "[20] v1/v2 前缀正确");
    std::string id;
    Check(!auth.AuthenticateApi(v1, authority, now, &id),
          "[20] AuthenticateApi 拒绝 v1（浏览器凭据不能当 operator）");
    Check(auth.AuthenticateApi(v2, authority, now, &id) && id == "peer-unit-test",
          "[20] AuthenticateApi 接受 v2 并解出 id");
    Check(!auth.IsAuthenticated(v2, authority, now), "[20] IsAuthenticated 拒绝 v2");
    Check(auth.IsAuthenticated(v1, authority, now), "[20] IsAuthenticated 接受 v1");
    // 过期的 v2 -> 两者都拒。
    const std::string old_v2 = auth.IssueApiCookie(authority, "peer-old",
                                                   now - 31LL * 86400 * 1000);
    Check(!auth.AuthenticateApi(old_v2, authority, now, &id), "[20] 过期 v2 被拒");
    // 空 id 的 v2 载荷必须被 Decode 拒绝（原版 :178-179）。
    Json payload(JsonObject{});
    payload["version"] = Json(static_cast<std::int64_t>(2));
    payload["authority"] = Json(authority);
    payload["issuedAt"] = Json(now);
    payload["expiresAt"] = Json(now + 1000);
    payload["id"] = Json(std::string(""));
    const std::string body_json = browserauth::Base64UrlEncode(payload.dump());
    const std::string empty_id_v2 =
        "v2." + body_json + "." +
        browserauth::Base64UrlEncode(browserauth::HmacSha256(auth.secret(), body_json));
    Check(!auth.AuthenticateApi(empty_id_v2, authority, now, &id),
          "[20] id 为空的 v2 被拒（原版 :178）");
  }

  server.Stop();
  std::printf("\n== 汇总：%d 处失败 ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
