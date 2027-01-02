// SPDX-License-Identifier: Apache-2.0
#include "dsh/core/server.h"

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <map>
#include <string>
#include <string_view>

#include "dsh/core/browser_auth.h"
#include "dsh/core/wire.h"

namespace dsh {
namespace {

// ------------------------------------------------------------------ 信任栅栏
//
// 审计出处：notes/audit/A4-endpoints.md §5 #104（P0）与 §4 #77（P0）。
// 修复前的实测事实（同一份审计，我逐行复核过）：
//   * HTTP 侧 Engine::HandleHttp 只校验 cookie，**从不读 Host / Origin**
//     （修复前的 engine.cc:967-973；cookie 部分已由 task-68 换成签名载荷）；
//   * WebSocket 侧 Server::ServeConnection 只要头里有 upgrade: websocket 就
//     101（修复前的 server.cc:124-146），**连 cookie 都不查**；
//   * 全仓 grep 佐证：net 层只有**客户端**发 Host 头的代码
//     （bridge_forward.cc:225/460、http_request.cc:437），服务端零校验。
// 后果：DNS rebinding 之后本机任意网页可以直连 /api；mux 更是裸升级。
//
// ---- 原版依据（逐条照抄，不自创判定）----
// 全部出自 @deepseek-ai/dsh-client-connection/src/api-request-trust.ts 的
// isTrustedApiRequest（:121-151），调用点 rpc-host.ts:129-137、164-167：
//   1. Host 栅栏（:134-140，防 DNS rebinding）：Host 头必须存在且能解析成
//      bare authority；其 hostname 必须命中三选一 —— 回环（:138，规则见
//      loopback-hostname.ts:12-18：localhost / [::1] / 127.0.0.0-127.255.255.255）、
//      trustedHosts 声明（:139）、监听器自己的绑定 IP 字面量（:140、:105-111，
//      比较时**忽略端口**）。这一道对**每个**请求生效，不看有没有 Origin /
//      sec-fetch：纯 HTTP 的浏览器读取（图片、导航）两个标记头都不带，与 curl
//      不可区分，而 Host 是 rebinding 唯一伪造不了的头（:5-12 的注释原文）。
//   2. sec-fetch-site 栅栏（:143）：值为 cross-site 直接拒，不论 Origin。
//   3. Origin 栅栏（:148-150、:160-176）：没有 Origin 直接放行（Host 栅栏已经
//      绑定来源）；有 Origin 则必须是 http(s)（其它 scheme、以及字面量 "null"
//      这种 opaque origin 一律拒），且其 host 必须与 Host 逐字一致 —— 两侧走
//      同一套 authority 归一化（hostname 小写、默认端口剥掉）。
//   4. 顺序（rpc-host.ts:130-136）：**先栅栏后认证** —— 不可信来源回 403，
//      可信但未认证回 401。原版 mux 升级同样如此（dsh-api-gateway/src/
//      index.ts:276-279 先 admitConnection，拒绝走 rejectRemoteStreamUpgrade，
//      stream-server.ts:486-497，401/403/409 全是纯文本）。
//
// ---- 为什么落在传输层（server.cc）而不是 engine.cc ----
//   * 原版的栅栏本来就装在**载体**上：/api 前缀路由 handler 的第一句是
//     connection.admit(req)（dsh-client-connection/src/index.ts:151）；mux 升级
//     handler 的第一句是 connection.admitConnection(req)（dsh-api-gateway/src/
//     index.ts:276）。对应到本内核就是 Server::ServeConnection —— 它是唯一同时
//     看得到 /api 与 WS 升级两类入口的地方。
//   * 只装一处 => /api 与 mux 的栅栏不可能各自漂移（A4 判 P0 的原话正是
//     「HTTP 侧和 mux 侧各缺一套」）。
//   * engine.cc 此刻被其它任务的改动方持有（task-57/58/68/72/75 的写入范围都
//     含它），把栅栏塞进 HandleHttp 既制造合并冲突，又会让 FFI 的进程内调用
//     （没有 Host 头）无谓失败。
//
// ---- 与探针 / FFI 的边界（不是漏洞）----
//   Engine::HandleHttp 的直接调用方是 tools/*.cc 的探针与 ffi/api.cc:429 的
//   dsh_engine_http。它们没有传输层、也没有 Host 头，在**进程内**把字节喂给
//   engine，浏览器/局域网都够不到，因此不经过本栅栏；这与原版「栅栏在载体上」
//   的分层一致（原版进程内的 in-process Peer 同样不带 HTTP 头）。
//
// ---- 与现有配置的兼容性（实测口径，见 tools/trust_fence_probe.cc 与模拟器实跑）----
//   本内核默认 bind_host = 127.0.0.1（engine.h:70；Flutter 侧 main.dart:104 也
//   传 127.0.0.1），客户端 Host 恒为 127.0.0.1:<port> => 回环，直接通过。
//   绑定具体局域网 IP 时客户端 Host 就是这个 IP 字面量 => 命中「绑定 IP」分支，
//   同样通过。**通配绑定（0.0.0.0 / ::）不再放行**：原版根本不允许通配绑定
//   （dsh-host-webserver/src/index.ts:363 直接抛错），本内核的 fail-closed 选择
//   与之一致；要对外服务请绑具体 IP（将来补 trustedHosts 配置后再放开）。
//
// ---- 本内核未实现的原版分支（如实标注，不假装）----
//   * trustedHosts：原版由配置注入（dsh-client-connection/src/index.ts:99-105、
//     114），本内核 EngineConfig 没有这个字段，而 engine.h 不在本任务写入范围，
//     所以等效于原版的**默认配置** trustedHosts = []（原版默认值见同处 :114）。
//   * 409「一个 Peer 一个 socket」：原版 rpc-host.ts:145-162 的 admitConnection
//     在重复升级时回 409，靠的是它有 Peer 注册表；本内核没有 Peer 概念，
//     因此不做该判定 —— 这是 A4 §4 #77 的另一半，需要 Peer 层，不在本次范围。

/// ASCII 小写化（只处理 A-Z；Host/Origin 的 scheme 与 hostname 只需要这一档）。
std::string AsciiLower(std::string_view text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

/// 去掉首尾空格与制表（HTTP 头的 OWS）。解析层已经 Trim 过，这里给手工构造的
/// 请求（探针）与将来别的调用方兜底：不做这一步，尾随一个空格就会让 Host 判非法。
std::string TrimOws(std::string_view text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && (text[begin] == ' ' || text[begin] == '\t')) ++begin;
  while (end > begin && (text[end - 1] == ' ' || text[end - 1] == '\t')) --end;
  return std::string(text.substr(begin, end - begin));
}

bool IsDigitChar(char c) { return c >= '0' && c <= '9'; }

/// 取一个头（头名小写；HttpRequest 解析层已把键归一化成小写）。
std::string HeaderValue(const std::map<std::string, std::string>& headers, const char* name) {
  const auto it = headers.find(name);
  return it == headers.end() ? std::string() : TrimOws(it->second);
}

/// 一个已归一化的 authority。
///
/// 对应原版 new URL(scheme + "//" + authority)（api-request-trust.ts:30-37）的
/// 可观测结果：hostname 小写、IPv6 保留方括号、**scheme 默认端口被剥掉**
/// （WHATWG 的 special scheme 归一化，:30-37 与 :66-69 的注释都明说这一点）。
struct Authority {
  std::string hostname;  ///< 小写；IPv6 带方括号
  std::string port;      ///< 空 = 未写端口，或写的就是 scheme 默认端口
  std::string host;      ///< hostname，或 hostname:port
};

/// 解析 bare authority（host / host:port / [v6] / [v6]:port）。
///
/// @param scheme "http" 或 "https"，只用于判定哪个端口是默认端口（与
///        api-request-trust.ts:30-37 的 scheme 参数同义）。
/// @returns 只有在整串就是一个规范 authority 时才 true —— 带 userinfo、路径、
///          query、fragment、未加方括号的 IPv6、非法端口都被拒，这与原版
///          assertTrustedAuthority（:53-57）「解析会悄悄改写的一律拒绝」同向。
bool ParseAuthority(const std::string& text, const std::string& scheme, Authority* out) {
  if (out == nullptr) return false;
  const std::string value = TrimOws(text);
  if (value.empty()) return false;
  // userinfo / path / query / fragment / 反斜杠（WHATWG 把 \ 当 / 处理）都不允许。
  if (value.find_first_of("@/?#\\") != std::string::npos) return false;

  std::string hostname;
  std::string port;
  if (value.front() == '[') {
    const std::size_t close = value.find(']');
    if (close == std::string::npos) return false;
    hostname = AsciiLower(value.substr(0, close + 1));
    if (close + 1 < value.size()) {
      if (value[close + 1] != ':') return false;
      port = value.substr(close + 2);
    }
  } else {
    const std::size_t colon = value.find(':');
    if (colon == std::string::npos) {
      hostname = AsciiLower(value);
    } else {
      // 冒号后又出现冒号 = 没加方括号的 IPv6，WHATWG 同样拒绝。
      if (value.find(':', colon + 1) != std::string::npos) return false;
      hostname = AsciiLower(value.substr(0, colon));
      port = value.substr(colon + 1);
    }
  }
  if (hostname.empty()) return false;

  const bool ipv6 = hostname.front() == '[';
  for (const char c : hostname) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || IsDigitChar(c) ||
                    c == '-' || c == '_' || c == '.' ||
                    (ipv6 && (c == '[' || c == ']' || c == ':' || c == '%'));
    if (!ok) return false;
  }

  if (!port.empty()) {
    for (const char c : port) {
      if (!IsDigitChar(c)) return false;
    }
    std::int64_t number = 0;
    for (const char c : port) {
      number = number * 10 + (c - '0');
      if (number > 65535) return false;
    }
    if (number == 0) return false;
    const std::int64_t default_port = scheme == "https" ? 443 : 80;
    port = number == default_port ? std::string() : std::to_string(number);
  }

  out->hostname = std::move(hostname);
  out->port = std::move(port);
  out->host = out->hostname + (out->port.empty() ? std::string() : ":" + out->port);
  return true;
}

/// 回环判定，逐条对齐 loopback-hostname.ts:12-18：
/// localhost、IPv6 回环 [::1]、以及 127/8 里任意四段点分十进制地址。
bool IsLoopbackHostname(const std::string& hostname) {
  if (hostname == "localhost" || hostname == "[::1]") return true;
  int parts = 0;
  std::size_t pos = 0;
  for (;;) {
    const std::size_t dot = hostname.find('.', pos);
    const std::string_view part =
        dot == std::string::npos ? std::string_view(hostname).substr(pos)
                                 : std::string_view(hostname).substr(pos, dot - pos);
    if (part.empty() || part.size() > 3) return false;
    int value = 0;
    for (const char c : part) {
      if (!IsDigitChar(c)) return false;
      value = value * 10 + (c - '0');
    }
    if (value > 255) return false;
    if (parts == 0 && value != 127) return false;
    ++parts;
    if (dot == std::string::npos) break;
    pos = dot + 1;
  }
  return parts == 4;
}

/// Host 是否指向**监听器自己的绑定 IP 字面量**（api-request-trust.ts:105-111）。
///
/// 比较**忽略端口**（:105-111 注释 "Matching ignores the port"），并剥掉接口
/// zone id（%eth0 是接口选择器，不是地址文本，:108-109）。
bool IsBindAddressAuthority(const Authority& host_url, const std::string& bind_host) {
  if (bind_host.empty()) return false;
  const std::size_t zone_at = bind_host.find('%');
  const std::string address =
      zone_at == std::string::npos ? bind_host : bind_host.substr(0, zone_at);
  if (address.empty()) return false;
  // 通配绑定不是「自己的 IP 字面量」。原版直接禁止通配绑定
  // （dsh-host-webserver/src/index.ts:363 抛错），这里 fail-closed。
  if (address == "0.0.0.0" || address == "::") return false;
  const std::string text =
      address.find(':') != std::string::npos ? "[" + address + "]" : address;
  Authority bind_url;
  if (!ParseAuthority(text, "http", &bind_url)) return false;
  return bind_url.hostname == host_url.hostname;
}

/// Origin 是否就是这个 authority（api-request-trust.ts:160-176）。
///
/// @param origin 原样的 Origin 头值；@param host 已通过 Host 栅栏的 Host 头值。
/// @returns 只有 http(s) 且 host 段与 Host 同归一化结果时才 true。
bool IsSameAuthorityOrigin(const std::string& origin, const std::string& host) {
  const std::string raw = TrimOws(origin);
  const std::string lower = AsciiLower(raw);
  std::string scheme;
  std::size_t skip = 0;
  if (lower.rfind("http://", 0) == 0) {
    scheme = "http";
    skip = 7;
  } else if (lower.rfind("https://", 0) == 0) {
    scheme = "https";
    skip = 8;
  } else {
    // 字面量 "null"（沙盒 iframe / file:）与 file:/ftp: 等全部拒绝（:167-173）。
    return false;
  }
  const std::string rest = raw.substr(skip);
  const std::size_t end = rest.find_first_of("/?#");
  const std::string authority_text = end == std::string::npos ? rest : rest.substr(0, end);
  Authority origin_url;
  if (!ParseAuthority(authority_text, scheme, &origin_url)) return false;
  Authority host_url;
  if (!ParseAuthority(host, scheme, &host_url)) return false;
  // 原版比较 originUrl.host === hostUrl.host（:174-175），默认端口已在解析时剥掉。
  return origin_url.host == host_url.host;
}

/// 判定一个入站请求的来源是否可信（原版 isTrustedApiRequest，:121-151）。
///
/// @param headers 完整请求头（头名小写）。
/// @param bind_host 监听器绑定地址（EngineConfig::bind_host）。
/// @param reject_reason 非空时写入拒绝原因（host-missing / host-unparsable /
///        host-untrusted / sec-fetch-site / origin），只用于日志与探针断言。
/// @returns true = 可信；false = 应回 403。
bool IsTrustedApiRequest(const std::map<std::string, std::string>& headers,
                         const std::string& bind_host, std::string* reject_reason) {
  auto reject = [reject_reason](const char* why) {
    if (reject_reason != nullptr) *reject_reason = why;
    return false;
  };

  // 1. Host 栅栏（:134-140）。Host 缺失 = 无法证明来源，fail-closed。
  const std::string host = HeaderValue(headers, "host");
  if (host.empty()) return reject("host-missing");
  Authority host_url;
  if (!ParseAuthority(host, "http", &host_url)) return reject("host-unparsable");
  if (!IsLoopbackHostname(host_url.hostname) &&
      !IsBindAddressAuthority(host_url, bind_host)) {
    // trustedHosts 分支：本内核没有该配置，等价于原版默认空列表（:114）。
    return reject("host-untrusted");
  }

  // 2. sec-fetch-site 栅栏（:143）：显式跨站标记直接拒，不论 Origin。
  if (HeaderValue(headers, "sec-fetch-site") == "cross-site") return reject("sec-fetch-site");

  // 3. Origin 栅栏（:148-150）。
  const std::string origin = HeaderValue(headers, "origin");
  if (origin.empty()) return true;
  if (!IsSameAuthorityOrigin(origin, host)) return reject("origin");
  return true;
}

/// 当前时刻（毫秒），与 engine.cc 的 NowMs 同口径（system_clock）。
std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

/// 回一个不带 upgrade 的纯文本拒绝（原版 rejectRemoteStreamUpgrade，
/// dsh-api-gateway/src/stream-server.ts:486-497：固定 Connection: close、
/// Content-Type: text/plain、正文是 reason 的小写；401/403/409 三档）。
///
/// 为什么必须是「纯文本 + close」而不是 JSON：升级被拒时客户端还在 HTTP 握手
/// 阶段，看到的是状态行；原版就是这么回的，本内核跟随，避免客户端分叉。
void RejectUpgrade(Connection* conn, int status, const char* reason_lower) {
  HttpResponse reject;
  reject.status = status;
  // 原版 stream-server.ts:487：401/403/409 三档，节的 reason 逐字对应。
  reject.reason = status == 403 ? "Forbidden" : status == 409 ? "Conflict" : "Unauthorized";
  reject.SetHeader("Content-Type", "text/plain; charset=utf-8");
  reject.body = reason_lower;
  const std::string bytes = reject.Serialize(false);  // false = Connection: close
  if (conn != nullptr) conn->WriteAll(bytes.data(), bytes.size());
}

/// WebSocket 升级时的凭据校验（v1 浏览器会话 / v2 API operator 两条通道）。
///
/// 严格程度与原版一致：cookie 必须绑在**本次升级请求的 authority** 上。
/// 这条约束有一个可观测后果，写在这里免得后来人当成 bug ——
/// 若客户端换 token 时用的 Host 是 "127.0.0.1"（不带端口），而升级时 WS 握手
/// 的 Host 是 "127.0.0.1:<port>"（RFC 6455 客户端天然会带端口），两处 authority
/// 不同 => cookie 名不同 => 401。原版同样如此（browser-auth.ts:79-88 的
/// requestAudience 直接取 Host；:116-118 的 cookie 名由 authority 决定），所以
/// 真实客户端必须两处 Host 一致（Flutter 侧 client.dart:589 的 WS URL 与
/// main.dart:132 的 baseUrl 都带端口，实测一致）。
///
/// tools/llm_stream_probe.cc 曾踩过这个坑：它四处手写请求
/// （凭据交换 / 一元 RPC / 插件 HTTP PUT / 插件 HTTP GET）都发不带端口的
/// "Host: 127.0.0.1"，而 WsClient 握手发 "127.0.0.1:<port>"，于是两套 cookie 名
/// => mux 升级 401。该探针已修（抽出一个 authority 常量供四处引用，见
/// llm_stream_probe.cc:428 与它的修复报告 build-k-probe-fix/REPORT.md）。
///
/// 教训：凡是在信任栅栏之后跑的探针，手写请求的 Host 必须与真实客户端同形
/// （带端口），否则会以「探针自身缺陷」的形式表现为假失败。
///
/// 与 engine.cc 的 HandleHttp 第 2 段是**同一套算法**（cookie 已是原版 v1 签名
/// 载荷）：authority 取 Host（缺失时退回监听地址）→ cookie 名
/// dsh-auth-<b64url(sha256(authority))>（browser-auth.ts:116-118）→ 验 HMAC 签名
/// + authority 绑定 + 有效期（:371-383，浏览器会话只认 v1）。
///
/// 为什么在 server.cc 重写一遍而不调 Engine：Engine 没有「只认证不响应」的公开
/// 入口，而 engine.h 正被其它任务持有，本次只允许改 server.cc。判定本身仍然走
/// browserauth 的公开 API，规则只有一份实现（browser_auth.cc）。
/// task-85 起本函数被 AdmitMuxUpgrade 取代：它先试 v1（同一套算法），失败再试
/// v2 + operator 注册表（原版 rpc-host.ts:129-137 的两步判定）。
/// mux 升级的准入结果。
///
/// 原版 admitConnection 的出口（rpc-host.ts:145-162）映射到这里：
///   * 403 = 来源不可信（栅栏，已在上游判掉，不在本函数）；
///   * 401 = 可信但凭据无效，或 v2 指向的 operator 已不存在（:136、:149）；
///   * 409 = 该 operator 已有一条 socket（:150）；
///   * 允许 = 浏览器会话（v1，共享 browserPeer）或 API operator（v2，独占）。
struct MuxAdmission {
  bool allowed = false;
  int rejection = 401;               ///< allowed=false 时的状态码（401/409）
  bool is_operator = false;          ///< true = 用了 v2（连接结束要 release）
  std::string tenant;                ///< v2 时注册表分区键
  std::string operator_id;           ///< v2 时的 PeerId
};

/// 两条凭据通道的判定，顺序与原版 admit 完全一致（rpc-host.ts:129-137）：
/// 先试浏览器会话（v1，:133），再试 API 凭据（v2，:134-136）。
///
/// **v1 与 v2 的用途在这里正式分开**：v1 只代表浏览器会话（可走 /api 与 mux），
/// v2 只代表 operator（只走 mux）。engine.cc 的 HandleHttp 第 2 段调
/// IsAuthenticated（只认 v1），所以一张 v2 cookie 在 /api 上必然 401；
/// 本函数反过来，对 v2 还要求注册表里确有这个 operator —— 这正是原版
/// `this.peers.get(id)` 的两步判定，缺了注册表查询，任何一张被删掉的旧 v2
/// cookie 都能无限次重新升级（原版不会）。
MuxAdmission AdmitMuxUpgrade(const HttpRequest& request, const Engine& engine) {
  MuxAdmission result;
  const std::string fallback =
      engine.config().bind_host + ":" + std::to_string(engine.bound_port());
  const std::string authority =
      browserauth::BrowserAuth::RequestAuthority(&request.headers, fallback);
  const std::string name = browserauth::BrowserAuth::CookieName(authority);
  const std::string value =
      browserauth::BrowserAuth::CookieValue(request.Header("cookie"), name);
  if (value.empty()) {
    result.rejection = 401;
    return result;
  }
  const browserauth::BrowserAuth auth = browserauth::BrowserAuth::FromLaunchToken(
      engine.launch_token(), browserauth::kDefaultCookieMaxAgeMs);
  const std::int64_t now = NowMs();
  // 1. 浏览器会话（原版 :133 browserAuth.isAuthenticated）
  if (auth.IsAuthenticated(value, authority, now)) {
    result.allowed = true;
    return result;
  }
  // 2. API operator（原版 :134-136：authenticateApi 拿 id，再查 peers 表）
  std::string operator_id;
  if (!auth.AuthenticateApi(value, authority, now, &operator_id) || operator_id.empty()) {
    result.rejection = 401;
    return result;
  }
  const std::string tenant = browserauth::ApiOperatorRegistry::TenantKey(auth.secret());
  const browserauth::ClaimOutcome claim =
      browserauth::ApiOperatorRegistry::Instance().ClaimSocket(tenant, operator_id, now);
  if (claim == browserauth::ClaimOutcome::kMissing) {
    result.rejection = 401;
    return result;
  }
  if (claim == browserauth::ClaimOutcome::kConflict) {
    result.rejection = 409;
    return result;
  }
  result.allowed = true;
  result.is_operator = true;
  result.tenant = tenant;
  result.operator_id = operator_id;
  return result;
}

/// 把 Engine 包成 StreamSink：WS 帧经这条路径回写。
///
/// 生命周期：由 ServeConnection 用 make_shared 创建，Engine 的 followers /
/// connection_streams_ / deferred_sends_ / 广播局部批次都持 shared_ptr 保活；
/// 同时持有 Connection 的 shared_ptr（Server::connections_ 也持一份），所以即使
/// 连接读线程已退出并 Close 了连接，锁外发送也不会打到悬垂的 Connection 上
/// （Close 后 SendText 走 WriteAllWithTimeout 的 closed 检查直接回错误）。
class ConnectionSink final : public StreamSink,
                             public std::enable_shared_from_this<ConnectionSink> {
 public:
  explicit ConnectionSink(std::shared_ptr<Connection> conn) : conn_(std::move(conn)) {}

  Status SendText(const std::string& text) override {
    if (conn_ == nullptr) return Status::Error(ErrorCode::kDisconnected, "closed");
    WsFrame frame;
    frame.fin = true;
    frame.opcode = WsOpcode::kText;
    frame.payload = text;
    // 服务端方向不加掩码（RFC 6455 §5.1）。
    const std::string bytes = WsEncodeFrame(frame, false);
    std::lock_guard<std::mutex> lock(write_mu_);
    // 写 socket 必须有上界：广播路径会写 followers（见 Engine::FlushDeferredSends /
    // BroadcastChunk），对端（同进程 UI）忙或退后台暂时不读时，阻塞写会把调用方
    // 无限期卡住；超时按 kDisconnected 返回，上层把这条 sink 从 followers 摘掉。
    constexpr int kSinkWriteTimeoutMs = 2000;
    return conn_->WriteAllWithTimeout(bytes.data(), bytes.size(), kSinkWriteTimeoutMs);
  }

  SinkPtr shared_this() override {
    return std::static_pointer_cast<StreamSink>(shared_from_this());
  }

 private:
  std::shared_ptr<Connection> conn_;
  std::mutex write_mu_;  ///< 多个流的广播可能并发写同一 socket
};

}  // namespace

Server::Server(Engine* engine, std::string host, std::uint16_t port)
    : engine_(engine), host_(std::move(host)), port_(port) {}

Server::~Server() { Stop(); }

Status Server::Start() {
  Status st = Listen(host_, port_, 128, &listener_);
  if (!st) return st;
  port_ = listener_->Port();
  engine_->set_bound_port(port_);
  accept_thread_ = std::thread([this]() {
    while (!stopping_.load()) {
      std::unique_ptr<Connection> conn;
      Status accepted = listener_->Accept(200, &conn);
      if (stopping_.load()) break;
      if (!accepted) {
        if (accepted.message() == "timeout") continue;
        if (accepted.message() == "closed") break;
        continue;
      }
      const std::string key = "c" + std::to_string(next_key_.fetch_add(1));
      {
        // shared_ptr 所有权：Server 的 connections_ 持一份；ServeConnection 取一份
        // 交给 ConnectionSink 持有，保证引擎里可能还活着的 sink 引用不会悬垂。
        std::shared_ptr<Connection> shared(std::move(conn));
        std::lock_guard<std::mutex> lock(mu_);
        connections_[key] = std::move(shared);
      }
      // 每个连接一条读线程。数量上远小于线程池上限（手机端通常 1-3 条）。
      readers_.emplace_back([this, key]() {
        ServeConnection(std::unique_ptr<Connection>(), key);
      });
    }
  });
  return Status();
}

void Server::Stop() {
  if (stopping_.exchange(true)) return;
  if (listener_) listener_->Close();
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (auto& kv : connections_) kv.second->Close();
  }
  if (accept_thread_.joinable()) accept_thread_.join();
  for (auto& t : readers_) if (t.joinable()) t.join();
  readers_.clear();
  std::lock_guard<std::mutex> lock(mu_);
  connections_.clear();
}

void Server::ServeConnection(std::unique_ptr<Connection>, std::string key) {
  std::shared_ptr<Connection> conn;
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = connections_.find(key);
    if (it == connections_.end()) return;
    conn = it->second;
  }
  if (conn == nullptr) return;
  // sink 由 shared_ptr 管理：Engine 的订阅容器/延迟发送批次持强引用；sink 自己又
  // 持有 Connection 的 shared_ptr，所以锁外发送时即使读线程已退出也不会 UAF。
  std::shared_ptr<ConnectionSink> sink = std::make_shared<ConnectionSink>(conn);
  HttpRequestParser http;
  WsFrameParser ws;
  bool upgraded = false;
  // 通过 v2 凭据升级的 operator：本 socket 结束时必须从注册表里删掉
  // （原版 index.ts:281-295 的 admission.release）。放在函数作用域而不是
  // 内层 for 里，否则出循环就析构、清理时机完全错。
  std::string operator_tenant;
  std::string operator_id;
  std::vector<char> buf(64 * 1024);

  while (!stopping_.load()) {
    std::size_t n = 0;
    Status st = conn->ReadSome(buf.data(), buf.size(), &n);
    if (!st) break;
    if (n == 0) break;  // 对端关闭

    if (!upgraded) {
      http.Feed(buf.data(), n);

      // 必须把缓冲区里**所有**完整请求都处理完再回去读。
      // 只处理一个就 continue 会丢包：客户端（Dart HttpClient）会在收到
      // 303 后立刻在同一连接上发下一个请求，那份字节已经躺在 parser 的
      // 缓冲里；若此时去阻塞读 socket，就会永远等不到数据，
      // 客户端表现为 "Connection closed before full header was received"。
      bool connection_closing = false;
      for (;;) {
        HttpRequest request;
        bool ready = false;
        Status parsed = http.TryTake(&request, &ready);
        if (!parsed) {
          connection_closing = true;
          break;
        }
        if (!ready) break;

        // 升级到 WebSocket？
        //
        // ---- /api/remote.mux 到底实现了没有（task-69 要求 3：现场核实，如实报告）----
        // **已实现，而且 mux 的全部业务逻辑一直就在 engine.cc 里**，只是修复前
        // 没有任何准入控制。证据链（都是本次实测的 file:line）：
        //   * 握手：本文件这一分支 WsAcceptHandshake -> 101；
        //   * 帧循环：本文件下方 ws.Feed + engine_->HandleWsFrame（文本帧分派）；
        //   * 逻辑流：engine.cc:1060-1108 HandleWsFrame 认 open/item/cancel/end，
        //     engine.cc:1091-1127 HandleStreamOpen 认 $events / session/follow /
        //     workspace/follow；
        //   * 客户端在用：dsh-flutter/lib/dsh/client.dart:544 连的正是
        //     ws://127.0.0.1:<port>/api/remote.mux。
        // 审计里被误当成「未实现」的两处 501 **不是这条路径**：
        //   * engine.cc:2332-2336 的注释 + engine.cc:2626 的 501 属于**插件自己
        //     listen 的 node:http 服务器**（Engine::PluginHttpServerListen 的
        //     每连接循环），因为宿主没给插件 Socket 对象，dsh-lceda 的
        //     handleWsUpgrade 走不通；
        //   * engine.h:10 只是架构注释。
        // 结论：mux 不是「未实现」，是「实现了但零准入」——修复前任意本机页面
        // 都能裸升级（无 Host/Origin 校验、无 cookie）。所以本次加的是准入，
        // 不是补一个假的保护层。
        //
        // 修复前只要 upgrade: websocket 就 101（审计 A4 §4 #77、§5 #104），
        // 现在按原版两段判定：
        //   1. 信任栅栏（dsh-api-gateway/src/index.ts:276 admitConnection 的第一句
        //      => 失败走 rejectRemoteStreamUpgrade，401/403 纯文本，
        //      stream-server.ts:486-497）；
        //   2. 浏览器会话凭据（admitConnection 内部先过 isTrusted 再验 cookie，
        //      rpc-host.ts:130-136：403 = 来源不可信，401 = 可信但未认证）。
        // **顺序不能反**：先栅栏后认证，否则未认证的跨源请求会得到「401 需要
        // 认证」这种误导响应，且 rebinding 页面能靠 401/200 的差异做嗅探。
        // 头值大小写不敏感（RFC 7230 §3.2.4，Upgrade 的协议名按 token 比较）：
        // 修复前只认 "websocket" / "WebSocket" 两种拼写，改为归一化后比较。
        const std::string upgrade_value = AsciiLower(TrimOws(request.Header("upgrade")));
        if (upgrade_value == "websocket") {
          // ---- 路径白名单（原版 webserver 的升级路由表语义）----
          // 原版只登记了一条升级路由：REMOTE_STREAM_MUX_PATH = '/api/remote.mux'
          // （dsh-api-gateway/src/stream-protocol.ts:7）；升级请求按 pathname 精确
          // 查表，查不到就 socket.destroy()（dsh-host-webserver/src/index.ts:594-606）。
          // 修复前本内核是「任何路径只要带 upgrade 头都 101」，等于把 WebSocket
          // 面开到全站；这里收回到只认这一条路径。
          // 与原版的唯一差异：原版**静默销毁** socket，这里回 404 纯文本。理由是
          // 可观测性（客户端/探针能区分「没有这条路由」与「网络断了」），语义上
          // 同样是拒绝升级、不建立帧通道。
          const std::string upgrade_path = [&request]() {
            const std::size_t q = request.target.find('?');
            return q == std::string::npos ? request.target : request.target.substr(0, q);
          }();
          if (upgrade_path != "/api/remote.mux") {
            std::fprintf(stderr, "[trust-fence] reject ws upgrade path: %s\n",
                         upgrade_path.c_str());
            HttpResponse not_found;
            not_found.status = 404;
            not_found.reason = "Not Found";
            not_found.SetHeader("Content-Type", "text/plain; charset=utf-8");
            not_found.body = "not-found";
            const std::string bytes = not_found.Serialize(false);
            conn->WriteAll(bytes.data(), bytes.size());
            connection_closing = true;
            break;
          }
          std::string reject_reason;
          if (!IsTrustedApiRequest(request.headers, engine_->config().bind_host,
                                   &reject_reason)) {
            std::fprintf(stderr, "[trust-fence] reject ws upgrade: %s\n",
                         reject_reason.c_str());
            RejectUpgrade(conn.get(), 403, "forbidden");
            connection_closing = true;
            break;
          }
          // mux 准入：v1 浏览器会话 或 v2 API operator（原版 admitConnection，
          // rpc-host.ts:145-162）。401/409 都是纯文本 + Connection: close，
          // 与 rejectRemoteStreamUpgrade（stream-server.ts:486-497）逐字一致。
          const MuxAdmission admission = AdmitMuxUpgrade(request, *engine_);
          if (!admission.allowed) {
            RejectUpgrade(conn.get(), admission.rejection,
                          admission.rejection == 409 ? "conflict" : "unauthorized");
            connection_closing = true;
            break;
          }
          // operator 的生命周期与这条 socket 绑定：原版 index.ts:281-295 在
          // close/error 两个事件上都 release（release 内部是 peers.delete）。
          // 这里只登记，清理挂在 ServeConnection 的唯一出口（见函数末尾 done:）。
          if (admission.is_operator) {
            operator_tenant = admission.tenant;
            operator_id = admission.operator_id;
          }
          HttpResponse response;
          Status hs = WsAcceptHandshake(request, &response);
          if (!hs) {
            HttpResponse err;
            err.status = 400;
            err.reason = "Bad Request";
            err.body = "{\"error\":\"bad websocket handshake\"}";
            const std::string bytes = err.Serialize(false);
            conn->WriteAll(bytes.data(), bytes.size());
            connection_closing = true;
            break;
          }
          const std::string bytes = response.Serialize(false);
          Status wrote = conn->WriteAll(bytes.data(), bytes.size());
          if (!wrote) {
            connection_closing = true;
            break;
          }
          upgraded = true;
          break;
        }

        // 普通 HTTP：交给 Engine。
        //
        // 头表整份传进去（不只是 cookie）：插件路由（ctx.webServer）的 handler 要读
        // req.headers —— dsh-live-tps 的 isTrustedLocalApiRequest 靠 host /
        // sec-fetch-site / origin 判断来源，写接口还要求 x-all-usage-request-token，
        // 只给 cookie 会让它们稳定 403。头名在解析层已经是小写
        // （见 wire.h 的 HttpRequest::headers 约定），与 req.headers 的契约一致。
        // ---- 信任栅栏（原版 /api 前缀路由的第一句：connection.admit(req)，
        //      dsh-client-connection/src/index.ts:150-158）----
        //
        // 栅栏范围 = /api/** 与 /connect，逐条对应原版的两条路由：
        //   * /api 前缀路由的第一句就是 connection.admit(req)
        //     （dsh-client-connection/src/index.ts:150-158）；
        //   * /connect 是 exact 路由，但它的 handler 第一句同样是栅栏
        //     （rpc-host.ts:180-188：`if (!this.isTrusted(request) || this.disposed)
        //     response.writeHead(403)`）。
        // 根路径的凭据交换（GET /?token=）走 frontend-static 的 authorizeIndex
        // （rpc-host.ts:193-195），**不过栅栏** —— 那里的防线是 launch token 本身
        // （256 位随机，rebinding 页面拿不到）。三条路由的范围至此与原版一一对齐。
        //
        // 为什么 /connect 必须过栅栏（task-85 补齐）：不过栅栏的话，一条伪造 Host
        // 的 /connect 会拿到 302 + 一张 v2 cookie，比 401 更糟 —— DNS rebinding
        // 页面能据此直接拿到 mux 升级的入场券。
        const bool fenced = request.path.rfind("/api/", 0) == 0 ||
                            request.path == browserauth::kConnectPath;
        std::string response_bytes;
        if (fenced) {
          std::string reject_reason;
          if (!IsTrustedApiRequest(request.headers, engine_->config().bind_host,
                                   &reject_reason)) {
            std::fprintf(stderr, "[trust-fence] reject http %s %s: %s\n",
                         request.method.c_str(), request.target.c_str(),
                         reject_reason.c_str());
            // 原版：res.writeHead(403); res.end('forbidden')（index.ts:152-155），
            // 纯文本、不带 JSON 信封 —— 客户端不会把它当 RPC 结果解析。
            HttpResponse forbidden;
            forbidden.status = 403;
            forbidden.reason = "Forbidden";
            forbidden.SetHeader("Content-Type", "text/plain; charset=utf-8");
            forbidden.body = "forbidden";
            response_bytes = forbidden.Serialize(true);
          }
        }
        if (response_bytes.empty()) {
          engine_->HandleHttp(request.method, request.target, request.Header("cookie"),
                              request.body, &response_bytes, &request.headers);
        }
        if (!response_bytes.empty()) {
          Status wrote = conn->WriteAll(response_bytes.data(), response_bytes.size());
          if (!wrote) {
            connection_closing = true;
            break;
          }
          // 响应自己声明了 close 就照办，否则保持长连接继续处理缓冲里的下一个。
          const std::size_t head_end = response_bytes.find("\r\n\r\n");
          const std::string head = response_bytes.substr(0, head_end);
          if (head.find("Connection: close") != std::string::npos ||
              head.find("connection: close") != std::string::npos) {
            connection_closing = true;
            break;
          }
        }
        if (!http.keep_alive()) {
          connection_closing = true;
          break;
        }
      }
      if (connection_closing || upgraded) {
        if (upgraded) continue;
        break;
      }
      continue;
    }

    // WebSocket 数据帧
    ws.Feed(buf.data(), n);
    for (;;) {
      WsFrame frame;
      bool ready = false;
      Status parsed = ws.TryTake(&frame, &ready);
      if (!parsed || !ready) break;
      if (frame.opcode == WsOpcode::kText) {
        // 帧处理失败必须回给客户端：早期版本直接忽略返回值，于是
        // 「切换到一个内核不认识的会话」这种错误在界面上完全静默，
        // 用户只觉得「点了没反应」。这里转成一条 error 帧。
        const Status handled = engine_->HandleWsFrame(key, sink.get(), frame.payload);
        if (!handled.ok()) {
          Json err(JsonObject{});
          err["code"] = Json(std::string(ErrorCodeName(handled.code())));
          err["message"] = Json(handled.message());
          Json error_frame(JsonObject{});
          error_frame["type"] = Json(std::string("error"));
          error_frame["error"] = std::move(err);
          // streamId 尽量回填，便于客户端把错误挂到对应流上。
          Json parsed;
          if (Json::Parse(frame.payload, &parsed).ok()) {
            const std::string stream_id = parsed.get_string("streamId");
            if (!stream_id.empty()) error_frame["streamId"] = Json(stream_id);
          }
          sink->SendText(error_frame.dump());
        }
      } else if (frame.opcode == WsOpcode::kClose) {
        WsFrame reply;
        reply.opcode = WsOpcode::kClose;
        const std::string bytes = WsEncodeFrame(reply, false);
        conn->WriteAll(bytes.data(), bytes.size());
        // **不要**在这里复位 stopping_（1.9.21 审查 #6）：它是 Start/Stop 共用的
        // 停机标志，任意客户端发一个 Close 帧就能在 Stop() 进行中把它改回 false，
        // 使仍活着的读循环/accept 循环继续跑下去。这里只回 Close 帧并结束**本条连接**。
        goto done;
      } else if (frame.opcode == WsOpcode::kPing) {
        WsFrame pong;
        pong.opcode = WsOpcode::kPong;
        pong.payload = frame.payload;
        const std::string bytes = WsEncodeFrame(pong, false);
        conn->WriteAll(bytes.data(), bytes.size());
      }
    }
  }
done:
  // operator 释放：本 socket 一关，这张 v2 cookie 立即作废（原版 release 是
  // peers.delete 而不是清标志，index.ts:281-295 + rpc-host.ts:156-160）——
  // 想再走 mux 必须重新 /connect。这是 fail-closed：旧的 operator 凭据不能被
  // 反复重放去开新 socket。
  if (!operator_id.empty()) {
    browserauth::ApiOperatorRegistry::Instance().Release(operator_tenant, operator_id);
  }
  engine_->HandleWsClose(key);
  conn->Close();
  std::lock_guard<std::mutex> lock(mu_);
  connections_.erase(key);
}

}  // namespace dsh
