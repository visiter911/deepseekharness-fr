// SPDX-License-Identifier: Apache-2.0
// tools/cookie_auth_probe.cc —— 真机探针：cookie 必须是**签名载荷**，不能是 token 明文。
//
// 背景（审计 notes/audit/A4-endpoints.md §5 #99，P0）：
//   修复前 dsh-core-cpp/src/core/engine.cc:975 是
//     resp.SetHeader("Set-Cookie", name + "=" + token + "; ...")
//   —— cookie 值就是 launch token 明文；认证是 :989 的 `presented != launch_token_`。
//   这等于把万能钥匙复制到每个请求头里，且无签名、无有效期、不绑 authority。
//
// 原版依据：@deepseek-ai/dsh-client-connection/src/browser-auth.ts:142-180
//   encodeCookie:  v1.<b64url(JSON payload)>.<b64url(HMAC-SHA256(secret, body))>
//   payload:       {version:1, authority, issuedAt, expiresAt}
//   sessionCookie: <name>; Max-Age=<s>; Path=/; Expires=<utc>; HttpOnly; SameSite=Strict
//   authenticate:  验签名 -> 绑 authority -> 验有效期 -> 浏览器只认 v1
//
// 本探针覆盖 task-68 的全部验收点：
//   [1] 正确 token 交换 -> 303 + Set-Cookie 值以 "v1." 开头
//   [2] **cookie 里不含 launch token 原文**（字符串搜索断言，含 base64url/base64/hex 变形）
//   [3] 该 cookie 能通过认证（POST /api/session/list -> 200）
//   [4] 篡改 payload -> 401
//   [5] 篡改 signature -> 401
//   [6] 过期 cookie -> 401
//   [7] 明文 token 直接当 cookie -> 401
//   [8] 旧实现的 dsh-auth-<16hex> cookie 名 -> 401（严格拒绝旧格式）
//   [9] 无 cookie -> 401
//  [10] cookie 名 = dsh-auth- + b64url(sha256(authority))（原版 :116-118）
//  [11] cookie 属性 Max-Age/Expires/HttpOnly/SameSite=Strict/Path 齐全（原版 :138-139）
//  [12] 绑定 authority：换 Host 头后同一 cookie 401（原版 :378）
//  [13] 错误 token 换不到 cookie（回 404，不下发 Set-Cookie）
//
// 用法（Android x86_64 模拟器）：
//   adb push cookie_auth_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/cookie_auth_probe
//   adb shell /data/local/tmp/cookie_auth_probe
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

#include "dsh/core/browser_auth.h"
#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"

namespace {

namespace fs = std::filesystem;

using dsh::Json;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 从响应头里取一个 Set-Cookie 的完整值。
std::string SetCookieValue(const std::string& response) {
  const std::size_t at = response.find("Set-Cookie:");
  if (at == std::string::npos) return std::string();
  const std::size_t begin = at + std::string("Set-Cookie:").size();
  std::size_t end = response.find("\r\n", begin);
  if (end == std::string::npos) end = response.size();
  std::string value = response.substr(begin, end - begin);
  while (!value.empty() && value.front() == ' ') value.erase(value.begin());
  return value;
}

/// 从 "name=value; attr..." 取 name 与 value。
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

int StatusOf(const std::string& response) {
  if (response.size() < 12) return -1;
  return std::atoi(response.substr(9, 3).c_str());
}

/// 跑一次真实的 HTTP 往返（Engine::HandleHttp 六参数形态，头表与传输层一致）。
std::string Http(dsh::Engine* engine, const std::string& method, const std::string& target,
                 const std::string& cookie, const std::string& body,
                 const std::map<std::string, std::string>& headers) {
  std::string response;
  (void)engine->HandleHttp(method, target, cookie, body, &response, &headers);
  return response;
}

/// 一条最小的合法 RPC（session/list 是无参数只读端点）。
std::string ListRpcBody() {
  return "{\"type\":\"client-request\",\"rpcId\":\"p\","
         "\"method\":\"session/list\",\"payload\":{\"args\":{}}}";
}

/// base64 / base64url 编码（用于「token 是否以别的编码混进 cookie」的搜索）。
std::string Base64Url(const std::string& raw) {
  return dsh::browserauth::Base64UrlEncode(raw);
}
std::string Base64Plain(const std::string& raw) {
  std::string out = dsh::browserauth::Base64UrlEncode(raw);
  for (char& c : out) {
    if (c == '-') {
      c = '+';
    } else if (c == '_') {
      c = '/';
    }
  }
  while (!out.empty() && out.back() == '=') out.pop_back();
  return out;
}

/// 把 v1.<body>.<sig> 拆开，返回是否形状正确。
bool SplitSignedCookie(const std::string& value, std::string* head, std::string* body,
                       std::string* sig) {
  const std::size_t first = value.find('.');
  if (first == std::string::npos) return false;
  const std::size_t second = value.find('.', first + 1);
  if (second == std::string::npos) return false;
  *head = value.substr(0, first);
  *body = value.substr(first + 1, second - first - 1);
  *sig = value.substr(second + 1);
  return value.find('.', second + 1) == std::string::npos;
}

/// 用另一把密钥重签同一条 body（模拟「签名正确但不是这把密钥」的攻击）。
std::string ResignWith(const std::string& body, const std::string& other_secret) {
  const std::string sig =
      dsh::browserauth::HmacSha256(other_secret, body);
  return "v1." + body + "." + dsh::browserauth::Base64UrlEncode(sig);
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string token = "probe-token-cookie-auth";
  const std::string home = "/data/local/tmp/cookie_auth_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  std::printf("== cookie 签名载荷探针（原版 browser-auth.ts:142-180）==\n");
  std::printf("[0] launch token = %s\n", token.c_str());

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = token;
  cfg.default_workspace_root = home + "/workspace";
  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }
  // 模拟「Server 已起来并回填了端口」：authority 兜底要用 host:port。
  engine.set_bound_port(45678);
  const std::string authority = "127.0.0.1:" + std::to_string(engine.bound_port());
  const std::map<std::string, std::string> headers = {{"host", authority}};
  std::printf("[0] authority = %s\n", authority.c_str());

  // ---- [1] 凭据交换 ----
  const std::string exchange =
      Http(&engine, "GET", "/?token=" + token, "", "", headers);
  Check(StatusOf(exchange) == 303, "[1] GET /?token=<正确 token> -> 303");
  const std::string set_cookie = SetCookieValue(exchange);
  Check(!set_cookie.empty(), "[1] 303 响应带 Set-Cookie");
  std::string cookie_name, cookie_value, cookie_attributes;
  const bool split = SplitCookie(set_cookie, &cookie_name, &cookie_value, &cookie_attributes);
  Check(split, "[1] Set-Cookie 可解析出 name=value");
  std::printf("[1] Set-Cookie = %s\n", set_cookie.c_str());
  Check(cookie_value.rfind("v1.", 0) == 0, "[1] cookie 值以 \"v1.\" 开头（原版 :148）");

  // ---- [2] 最关键的字符串搜索断言：cookie 里不得出现 token 原文 ----
  {
    const bool raw_hit = cookie_value.find(token) != std::string::npos;
    const bool raw_hit_whole = set_cookie.find(token + ";") != std::string::npos ||
                               set_cookie.find("=" + token) != std::string::npos;
    Check(!raw_hit && !raw_hit_whole,
          "[2] cookie 值里不含 launch token 原文（字符串搜索）");
    Check(cookie_value != token, "[2] cookie 值 != launch token");
    // 也不得以任何编码混进去：三种常见编码都搜一遍。
    const bool b64url_hit = cookie_value.find(Base64Url(token)) != std::string::npos;
    const bool b64_hit = cookie_value.find(Base64Plain(token)) != std::string::npos;
    const bool hex_hit = cookie_value.find(dsh::HexEncode(dsh::Bytes(token))) != std::string::npos;
    Check(!b64url_hit && !b64_hit && !hex_hit,
          "[2] cookie 值里不含 token 的 base64url/base64/hex 编码");
    // 整份响应（含头）里同样不允许出现 token 原文——旧实现正是在这里泄露的。
    Check(exchange.find(token) == std::string::npos,
          "[2] 整个 303 响应字节里不含 token 原文（旧实现在 Set-Cookie 里泄露）");
  }

  // ---- [3] 正确 cookie 能过认证 ----
  const std::string auth_cookie = cookie_name + "=" + cookie_value;
  const std::string ok_rpc =
      Http(&engine, "POST", "/api/session/list", auth_cookie, ListRpcBody(), headers);
  Check(StatusOf(ok_rpc) == 200, "[3] 交换得到的 cookie 通过认证（session/list -> 200）");

  // ---- [4] 篡改 payload ----
  {
    std::string head, body, sig;
    Check(SplitSignedCookie(cookie_value, &head, &body, &sig), "[4] cookie 恰好三段");
    std::string payload_raw;
    const bool decoded = dsh::browserauth::Base64UrlDecode(body, &payload_raw);
    Check(decoded, "[4] cookie 的 payload 段是规范 base64url");
    std::printf("[4] payload = %s\n", payload_raw.c_str());
    // 改一个字符再原样拼回去：签名必然对不上。
    std::string tampered_body = body;
    if (!tampered_body.empty()) {
      tampered_body[0] = tampered_body[0] == 'A' ? 'B' : 'A';
    }
    const std::string tampered = head + "." + tampered_body + "." + sig;
    const std::string rsp = Http(&engine, "POST", "/api/session/list",
                                 cookie_name + "=" + tampered, ListRpcBody(), headers);
    Check(StatusOf(rsp) == 401, "[4] 篡改 payload 后必须 401");
  }

  // ---- [5] 篡改 signature ----
  {
    std::string head, body, sig;
    SplitSignedCookie(cookie_value, &head, &body, &sig);
    std::string tampered_sig = sig;
    if (!tampered_sig.empty()) {
      tampered_sig[0] = tampered_sig[0] == 'A' ? 'B' : 'A';
    }
    const std::string rsp = Http(&engine, "POST", "/api/session/list",
                                 cookie_name + "=" + head + "." + body + "." + tampered_sig,
                                 ListRpcBody(), headers);
    Check(StatusOf(rsp) == 401, "[5] 篡改 signature 后必须 401");
  }

  // ---- [6] 过期 cookie ----
  {
    // 用同一把密钥签一份「签发于 31 天前」的载荷：签名合法、结构合法、只是过期。
    const dsh::browserauth::BrowserAuth auth =
        dsh::browserauth::BrowserAuth::FromLaunchToken(token);
    Json payload(dsh::JsonObject{});
    payload["version"] = Json(static_cast<std::int64_t>(1));
    payload["authority"] = Json(authority);
    const std::int64_t now = 1'800'000'000'000LL;  // 固定时刻，避免机器时钟影响
    payload["issuedAt"] = Json(static_cast<std::int64_t>(now - 31LL * 86400 * 1000));
    payload["expiresAt"] = Json(static_cast<std::int64_t>(now - 1LL * 86400 * 1000));
    const std::string body =
        dsh::browserauth::Base64UrlEncode(payload.dump());
    const std::string sig = dsh::browserauth::Base64UrlEncode(
        dsh::browserauth::HmacSha256(auth.secret(), body));
    const std::string expired = "v1." + body + "." + sig;
    const std::string rsp = Http(&engine, "POST", "/api/session/list",
                                 cookie_name + "=" + expired, ListRpcBody(), headers);
    Check(StatusOf(rsp) == 401, "[6] 过期 cookie（签名合法）必须 401");

    // 另一把密钥签的（签名值合法但密钥错）同样必须 401。
    const std::string wrong_key = ResignWith(body, "not-the-derived-secret");
    const std::string rsp2 = Http(&engine, "POST", "/api/session/list",
                                  cookie_name + "=" + wrong_key, ListRpcBody(), headers);
    Check(StatusOf(rsp2) == 401, "[6] 用别的密钥重签必须 401");
  }

  // ---- [7] 明文 token 直接当 cookie ----
  {
    const std::string rsp = Http(&engine, "POST", "/api/session/list",
                                 cookie_name + "=" + token, ListRpcBody(), headers);
    Check(StatusOf(rsp) == 401, "[7] 明文 token 当 cookie 必须 401（旧实现会放行）");
    // 就算名字对、值对，也不是签名载荷 -> 拒绝。
    const std::string rsp2 = Http(&engine, "POST", "/api/session/list",
                                  "some-other=" + cookie_value, ListRpcBody(), headers);
    Check(StatusOf(rsp2) == 401, "[7] cookie 名不符（值正确）必须 401");
  }

  // ---- [8] 旧实现格式（dsh-auth-<16hex>，值=token）----
  {
    const std::string legacy_name = "dsh-auth-" + dsh::Sha256Hex(dsh::Bytes(authority)).substr(0, 16);
    const std::string rsp = Http(&engine, "POST", "/api/session/list",
                                 legacy_name + "=" + token, ListRpcBody(), headers);
    Check(StatusOf(rsp) == 401, "[8] 旧格式（16 hex 名 + 明文值）必须 401");
  }

  // ---- [9] 无 cookie ----
  {
    const std::string rsp =
        Http(&engine, "POST", "/api/session/list", "", ListRpcBody(), headers);
    Check(StatusOf(rsp) == 401, "[9] 无 cookie 必须 401");
    const std::string rsp2 =
        Http(&engine, "POST", "/api/session/list", "unrelated=1", ListRpcBody(), headers);
    Check(StatusOf(rsp2) == 401, "[9] 无关 cookie 必须 401");
  }

  // ---- [10] cookie 名 = dsh-auth- + b64url(sha256(authority)) ----
  {
    const std::string expected_name =
        dsh::browserauth::BrowserAuth::CookieName(authority);
    Check(cookie_name == expected_name, "[10] cookie 名 == dsh-auth- + b64url(sha256(authority))");
    std::printf("[10] 期望名 = %s\n", expected_name.c_str());
    Check(expected_name.rfind("dsh-auth-", 0) == 0, "[10] cookie 名以 dsh-auth- 开头");
    // 原版是 32 字节摘要的 b64url（43 字符），不是 16 个 hex 字符。
    Check(expected_name.size() == std::string("dsh-auth-").size() + 43,
          "[10] 摘要段是 43 字符 base64url（32 字节 sha256），不是 16 hex");
  }

  // ---- [11] cookie 属性 ----
  {
    Check(cookie_attributes.find("Max-Age=") != std::string::npos, "[11] 有 Max-Age");
    Check(cookie_attributes.find("Max-Age=2592000") != std::string::npos,
          "[11] Max-Age = 30 天 = 2592000 秒（原版默认 30 天）");
    Check(cookie_attributes.find("Path=/") != std::string::npos, "[11] 有 Path=/");
    Check(cookie_attributes.find("Expires=") != std::string::npos, "[11] 有 Expires");
    Check(cookie_attributes.find("GMT") != std::string::npos, "[11] Expires 是 HTTP-date");
    Check(cookie_attributes.find("HttpOnly") != std::string::npos, "[11] 有 HttpOnly");
    Check(cookie_attributes.find("SameSite=Strict") != std::string::npos,
          "[11] SameSite=Strict（旧实现是 Lax）");
    Check(cookie_attributes.find("Secure") == std::string::npos,
          "[11] http 监听不加 Secure（原版只在 TLS 上加）");
    Check(exchange.find("Referrer-Policy: no-referrer") != std::string::npos,
          "[11] 303 带 Referrer-Policy: no-referrer（原版 :282）");
  }

  // ---- [12] authority 绑定 ----
  {
    const std::map<std::string, std::string> other = {{"host", "127.0.0.1:59999"}};
    const std::string rsp = Http(&engine, "POST", "/api/session/list", auth_cookie,
                                 ListRpcBody(), other);
    Check(StatusOf(rsp) == 401, "[12] 换 Host（authority 变了）后同一 cookie 必须 401");
  }

  // ---- [13] 错误 token 换不到 cookie ----
  {
    const std::string rsp =
        Http(&engine, "GET", "/?token=wrong-token", "", "", headers);
    Check(StatusOf(rsp) != 303, "[13] 错误 token 不返回 303");
    Check(SetCookieValue(rsp).empty(), "[13] 错误 token 不下发 Set-Cookie");
    const std::string rsp2 = Http(&engine, "GET", "/", "", "", headers);
    Check(SetCookieValue(rsp2).empty(), "[13] 无 token 的 GET / 不下发 Set-Cookie");
  }

  // ---- [14] HMAC/base64url 原语与 RFC 向量对拍 ----
  {
    // RFC 4231 Test Case 2：key="Jefe"，data="what do ya want for nothing?"
    const std::string key = "Jefe";
    const std::string data = "what do ya want for nothing?";
    const std::string expected_hex =
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843";
    Check(dsh::HexEncode(dsh::Bytes(dsh::browserauth::HmacSha256(key, data))) ==
              expected_hex,
          "[14] HMAC-SHA256 与 RFC 4231 Test Case 2 逐字节一致");
    // base64url：'\xff\xff\xff' -> "__-__" ... 用已知向量 "-_-_" 不直观，改用往返。
    const std::string raw = "\x00\x01\xfe\xff";
    std::string round;
    Check(dsh::browserauth::Base64UrlDecode(dsh::browserauth::Base64UrlEncode(raw), &round) &&
              round == raw,
          "[14] base64url 编解码往返一致");
    std::string junk;
    Check(!dsh::browserauth::Base64UrlDecode("AA==", &junk),
          "[14] 非规范 base64url（含 '='）被拒（原版 :55-58）");
  }

  // ---- [15] 认证器单元级：签发->验证 / 过期 / 错 authority ----
  {
    const dsh::browserauth::BrowserAuth auth =
        dsh::browserauth::BrowserAuth::FromLaunchToken(token);
    const std::int64_t now = 1'800'000'000'000LL;
    const std::string value = auth.IssueCookie("127.0.0.1:1", now);
    Check(auth.IsAuthenticated(value, "127.0.0.1:1", now), "[15] 刚签发 -> 立即通过");
    Check(auth.IsAuthenticated(value, "127.0.0.1:1", now + 29LL * 86400 * 1000),
          "[15] 29 天后仍通过");
    Check(!auth.IsAuthenticated(value, "127.0.0.1:1", now + 31LL * 86400 * 1000),
          "[15] 31 天后失败");
    Check(!auth.IsAuthenticated(value, "127.0.0.1:2", now), "[15] authority 不符失败");
    Check(!auth.IsAuthenticated(value, "127.0.0.1:1", now - 1000),
          "[15] 签发时刻在未来失败（原版 :380）");
    // v2（API operator）不得当成浏览器会话放行（原版 :356-358）。
    Json v2(dsh::JsonObject{});
    v2["version"] = Json(static_cast<std::int64_t>(2));
    v2["authority"] = Json(std::string("127.0.0.1:1"));
    v2["issuedAt"] = Json(now);
    v2["expiresAt"] = Json(now + 1000);
    v2["id"] = Json(std::string("peer-1"));
    const std::string body = dsh::browserauth::Base64UrlEncode(v2.dump());
    const std::string v2_value =
        "v2." + body + "." +
        dsh::browserauth::Base64UrlEncode(
            dsh::browserauth::HmacSha256(auth.secret(), body));
    Check(!auth.IsAuthenticated(v2_value, "127.0.0.1:1", now),
          "[15] v2 载荷不得当作浏览器会话放行");
  }

  // ---- [16] launch token 轮换后旧 cookie 立即失效 ----
  {
    const dsh::browserauth::BrowserAuth auth1 =
        dsh::browserauth::BrowserAuth::FromLaunchToken(token);
    const dsh::browserauth::BrowserAuth auth2 =
        dsh::browserauth::BrowserAuth::FromLaunchToken("rotated-token");
    const std::int64_t now = 1'800'000'000'000LL;
    const std::string value = auth1.IssueCookie("127.0.0.1:1", now);
    Check(auth1.IsAuthenticated(value, "127.0.0.1:1", now), "[16] 原 token 的 cookie 有效");
    Check(!auth2.IsAuthenticated(value, "127.0.0.1:1", now),
          "[16] 换 token 后旧 cookie 立即失效（fail-closed）");
  }

  std::printf("\n== 汇总：%d 处失败 ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
