// SPDX-License-Identifier: Apache-2.0
// src/core/include/dsh/core/browser_auth.h —— 浏览器会话 cookie 的**签名载荷**。
//
// 本文件解决审计 A4（notes/audit/A4-endpoints.md）§5 #99（P0）：
//   * 旧实现：凭据交换成功后 `Set-Cookie: dsh-auth-<16hex>=<launch token 明文>`
//     （见修复前的 engine.cc:975），认证就是 `presented != launch_token_` 的
//     字符串相等（engine.cc:989）。cookie 值 == 万能钥匙，且无签名、无有效期、
//     不绑定 authority，泄露后不可撤销。
//   * 新实现：cookie 值 = `v1.<base64url(payload)>.<base64url(HMAC-SHA256)>`，
//     payload = {version, authority, issuedAt, expiresAt}，认证 = 验签名 + 绑
//     authority + 验有效期。
//
// ---- 原版依据（逐条抄，不自创）----
// 全部出自 @deepseek-ai/dsh-client-connection/src/browser-auth.ts
// （安装路径：C:\\Users\\cheny\\AppData\\Local\\Programs\\DeepSeek Harness\\
//   resources\\app\\dsh\\node_modules\\@deepseek-ai\\dsh-client-connection\\src\\browser-auth.ts）
//
// 1) 签名算法（:142-149）：
//      signature(secret, body) = HMAC-SHA256(secret, body)          // :142-144
//      encodeCookie(payload)   = `v${version}.${b64url(body)}.${b64url(sig)}`  // :146-149
//                                body = base64url(JSON.stringify(payload))
// 2) payload 字段（:29-34）：{ version: 1, authority: string,
//                            issuedAt: int(ms), expiresAt: int(ms) }
//    v2（:36-39）在同样四字段上多一个 `id: PeerId`（API operator，:314-348）。
// 3) 有效期（:15、:216-220、:271-284、:380-381）：
//      maxAgeMilliseconds = cookieMaxAgeDays * 86400000
//      cookieMaxAgeDays 默认 30（dsh-client-connection/src/index.ts:106-107,115）
//      签发：issuedAt = Date.now()，expiresAt = issuedAt + maxAge
//      校验：issuedAt <= now && expiresAt > now && expiresAt > issuedAt
//            && expiresAt - issuedAt <= maxAgeMilliseconds
// 4) 校验步骤（:371-383 authenticate + :151-180 decodeCookie）：
//      a. authority 取自 Host 头（:79-88 requestAudience：http 用 url.host，
//         https 用 url.origin；host 缺失 → undefined → 拒绝）
//      b. 从 Cookie 头按**算出来的 cookie 名**取值（:120-128 cookieValue）
//      c. 值按 '.' 切三段，版本必须是 v1/v2，base64url 必须**规范**
//         （:54-59 decodeBase64Url 用「重新编码后与输入相等」来拒绝非规范编码）
//      d. HMAC 比较必须长度相同 + timingSafeEqual（:157-161）
//      e. 解 JSON，逐字段校验类型与 Number.isSafeInteger（:170-179）
//      f. payload.authority 必须等于本次请求的 authority（:378）
//      g. 时间窗校验（见上）
//      h. 浏览器 cookie 只认 v1（:356-358 isAuthenticated 要求
//         version === COOKIE_PAYLOAD_VERSION(=1)）；v2 是 API operator 凭据，
//         需要 peers 注册表（:366-369），本内核没有 Peer 概念，所以只做结构
//         解析、绝不当成浏览器会话放行。
// 5) cookie 名（:18、:116-118）：`dsh-auth-` + base64url(sha256(authority))，
//    即**完整**摘要，不是旧实现的 16 个 hex 前缀。
// 6) cookie 属性（:131-140 sessionCookie）：
//      `${name}=${value}; Max-Age=${s}; Path=/; Expires=${utc}; HttpOnly; SameSite=Strict`
//      （TLS 监听额外加 `Secure`；本内核只有 http，恒不加）
//
// ---- 密钥从哪来 ----
// 原版把签名密钥持久化在 credentials（:14、:182-199），所以重启后 cookie 仍有效。
// 本内核的约束（task-68 要求 5、6）：密钥由 `RandomBytes` 派生、**不得落盘**到
// 会话日志或明文配置；重启后旧 cookie 失效、客户端重新交换一次凭据是可接受的。
// 因此这里不引入持久化密钥文件，而是用 engine 已有的根凭据（launch token 本身
// 就是 RandomBytes(32) 的输出，engine.cc:376）做一次 HMAC-SHA256 派生：
//      secret = HMAC-SHA256(key = launch_token, msg = "dsh-browser-auth/v1")
// 派生物是 32 字节，出现在 cookie 里的只有它的 HMAC 结果，反推不出 token；
// token 一旦轮换，所有旧 cookie 立即失效（fail-closed）。
#pragma once

#include <cstdint>
#include <map>
#include <mutex>
#include <string>
#include <string_view>

namespace dsh {
namespace browserauth {

/// 原版 cookieMaxAgeDays 的默认 30 天（dsh-client-connection/src/index.ts:115）。
inline constexpr std::int64_t kDefaultCookieMaxAgeDays = 30;
inline constexpr std::int64_t kMillisecondsPerDay = 24 * 60 * 60 * 1000;
inline constexpr std::int64_t kDefaultCookieMaxAgeMs =
    kDefaultCookieMaxAgeDays * kMillisecondsPerDay;

/// 原版 SECRET_BYTES = 32（browser-auth.ts:16）。
inline constexpr std::size_t kSecretBytes = 32;

/// cookie 载荷版本（原版 COOKIE_PAYLOAD_VERSION = 1，browser-auth.ts:19）。
inline constexpr int kCookiePayloadVersion = 1;
/// API operator 载荷版本（原版 ApiCookiePayload.version = 2，browser-auth.ts:36-39）。
inline constexpr int kApiCookiePayloadVersion = 2;

/// operator 的 launch-token 交换路由（原版 CONNECT_PATH，connect-protocol.ts:7）。
inline constexpr char kConnectPath[] = "/connect";

/// /connect 成功后 302 的目标（原版 browser-auth.ts:341 的 location）。
inline constexpr char kMuxPath[] = "/api/remote.mux";

/// interactions 声明值（原版 ConnectionInteractions，connect-protocol.ts:4）。
inline constexpr char kInteractionsAnswer[] = "answer";
inline constexpr char kInteractionsNone[] = "none";

/// 一份已解码的 cookie 载荷（原版 BrowserCookiePayload / ApiCookiePayload 的联合）。
struct CookiePayload {
  /// 1 = 浏览器会话（原版 :29-34）；2 = API operator（原版 :36-39）。
  int version = kCookiePayloadVersion;
  /// 绑定的 authority：http 下是 host[:port]（原版 :79-88）。
  std::string authority;
  /// 签发时刻（毫秒，原版 :32）。
  std::int64_t issued_at = 0;
  /// 过期时刻（毫秒，原版 :33）。
  std::int64_t expires_at = 0;
  /// 仅 v2：PeerId（原版 :38）。本内核没有 Peer，解析出来只为形状完整。
  std::string id;
};

/// 一个已发布的 API operator（原版 Peer 的可验证子集，peer.ts:26-47）。
///
/// 原版 peers 表里存的是 Peer 对象，Peer 同时携带 principal 与 interactions；
/// 本内核没有 Peer/principal 分层（RPC 一律按 owner 对待），所以注册表只保留
/// **认证需要的两项**：id 与 interactions。principal 的语义由「能通过 mux 准入」
/// 本身承载（原版 /connect 的 publish 固定 principal = owner，rpc-host.ts:170）。
struct ApiOperator {
  /// 原版 Peer.id = randomUUID()（peer.ts:27）；本内核用 RandomUuidV4()。
  std::string id;
  /// interactions 声明的解析结果（connect-protocol.ts:4）：answer = true。
  bool answers = false;
  /// 发布时刻 / 过期时刻（毫秒），与 cookie 载荷同口径（原版 :335-336）。
  std::int64_t issued_at = 0;
  std::int64_t expires_at = 0;
  /// 是否已有一条 mux 连接占用这个 operator（原版 PeerRecord.ownsSocket，rpc-host.ts:73、150）。
  bool owns_socket = false;
};

/// ClaimSocket 的结果（原版 admitConnection 的三种出口，rpc-host.ts:145-162）。
enum class ClaimOutcome {
  kClaimed,   ///< 认领成功（原版 :152-153 返回带 release 的 admission）
  kMissing,   ///< 注册表里没有（原版 :149，或已被 release 删除）→ 401
  kConflict,  ///< 已被别的 socket 占用（原版 :150 的 409）
};

/// 进程内 operator 注册表（原版 rpc-host.ts:73 的 `peers: Map<PeerId, PeerRecord>`）。
///
/// 为什么必须有它（不是可选的加固）：原版 admit 的判定是**两步**
/// （rpc-host.ts:134-136）——先由 cookie 签名解出 PeerId，再到 peers 表里查；
/// 查不到就 401。也就是说「一张签名正确的 v2 cookie」本身**不构成**通行证，
/// 它只是指向一个当时发布、现在仍存活的 operator。mux 断开时原版会 release
/// （index.ts:281-295 的 admission.release → peers.delete），cookie 立即失效。
/// 我们照抄这个生命周期：/connect 发布，mux 连接结束释放。
///
/// 为什么按 tenant 分区：原版 peers 表挂在 HostConnectionService 实例上；本内核
/// 的 Engine 可以在同一进程里建多个（所有探针都这么干）。tenant 取
/// `base64url(sha256(派生 secret))`，于是「不同 launch_token 的两个 Engine」
/// 天然是两张表，token 轮换后旧 operator 立即失效（与 v1 cookie 的 fail-closed
/// 口径一致，见下方 FromLaunchToken 的说明）。
///
/// 线程安全：内部持锁；Engine 的服务线程会并发调用。
class ApiOperatorRegistry final {
 public:
  /// 进程级单例（与原版「每个 Host 一张表」对应到「每个 tenant 一张表」）。
  static ApiOperatorRegistry& Instance();

  /// tenant 键：base64url(sha256(secret))。secret 是 FromLaunchToken 的派生物。
  static std::string TenantKey(const std::string& secret);

  /// 发布一个 operator 并返回其 id（原版 rpc-host.ts:169-173 publishPeer）。
  /// @param tenant TenantKey 的结果。
  /// @param answers interactions == 'answer'。
  /// @param now_ms 发布时刻。
  /// @param max_age_ms 绝对寿命（与 cookie 一致）。
  /// @returns 新 operator 的 id；表满（清理过期后仍满）时返回空串。
  std::string Publish(std::string_view tenant, bool answers, std::int64_t now_ms,
                      std::int64_t max_age_ms);

  /// 查一个 operator 是否仍然存活（原版 `this.peers.get(id)`，rpc-host.ts:135）。
  bool Find(std::string_view tenant, std::string_view id, std::int64_t now_ms,
            ApiOperator* out) const;

  /// 认领 mux socket：把 owns_socket 置 true（原版 admitConnection，rpc-host.ts:145-162）。
  /// 与 Find 分开是因为「先查后置位」必须原子，否则同一张 v2 cookie 能升级两条 socket。
  ClaimOutcome ClaimSocket(std::string_view tenant, std::string_view id,
                           std::int64_t now_ms);

  /// 释放一个 operator（原版 admission.release → `peers.delete`，index.ts:281-295）。
  /// 原版是**整条删除**而不是清标志：cookie 从此指向一个不存在的 Peer，
  /// 下一次 mux 升级必然 401，必须重新 /connect。本内核照抄这一点（fail-closed）。
  /// @returns 是否确实删除了一条。
  bool Release(std::string_view tenant, std::string_view id);

  /// 当前表内条目数（探针断言用）。
  std::size_t size() const;

  /// 清空（探针/单测用；生产路径不调用）。
  void Clear();

 private:
  ApiOperatorRegistry() = default;
  /// 调用方必须持 mu_。惰性清理过期条目。
  void PruneLocked(std::int64_t now_ms);

  mutable std::mutex mu_;
  /// tenant -> (id -> operator)；id 在 tenant 内唯一。
  std::map<std::string, std::map<std::string, ApiOperator>> by_tenant_;
};

/// 浏览器会话 cookie 的签发与校验。
///
/// 线程安全：无状态（只有不可变的 secret 与 max_age），可自由拷贝给每个请求。
class BrowserAuth final {
 public:
  /// @param secret 32 字节 HMAC 密钥（原版 SECRET_BYTES，browser-auth.ts:16）。
  /// @param max_age_ms cookie 绝对寿命（原版 maxAgeMilliseconds，:216）。
  BrowserAuth(std::string secret, std::int64_t max_age_ms);

  /// 用 launch token 派生密钥（派生公式见文件头注释）。
  /// @param launch_token 进程启动凭据（engine.cc:376 由 RandomBytes(32) 生成）。
  /// @param max_age_ms 缺省 30 天（原版 :15 与 index.ts:115）。
  static BrowserAuth FromLaunchToken(std::string_view launch_token,
                                     std::int64_t max_age_ms = kDefaultCookieMaxAgeMs);

  /// 纯随机密钥（探针/自测用；原版等价物是 initializeSecret 里的 randomBytes(32)，
  /// browser-auth.ts:182-186）。
  static BrowserAuth Random(std::int64_t max_age_ms = kDefaultCookieMaxAgeMs);

  /// cookie 名：`dsh-auth-` + base64url(sha256(authority))（原版 :18、:116-118）。
  static std::string CookieName(std::string_view authority);

  /// 从 Cookie 头里取指定名字的值；缺失返回空串（原版 :120-128）。
  static std::string CookieValue(std::string_view header, std::string_view name);

  /// 本次请求的 authority（原版 requestAudience，:79-88）。
  ///
  /// @param headers 完整请求头（头名小写）；nullptr 或没有 host 时用 fallback。
  /// @param fallback 进程内调用（探针 / FFI）没有 Host 头，用监听地址兜底。
  static std::string RequestAuthority(const std::map<std::string, std::string>* headers,
                                      std::string_view fallback);

  /// 签发 cookie 值（原版 encodeCookie，:146-149）。
  std::string IssueCookie(std::string_view authority, std::int64_t now_ms) const;

  /// 校验并把 cookie 值解成载荷（原版 authenticate，:371-383）。
  /// @returns 通过「签名 + authority 绑定 + 有效期」时 true。
  bool Authenticate(std::string_view value, std::string_view authority,
                    std::int64_t now_ms, CookiePayload* out) const;

  /// 浏览器会话认证：只认 v1（原版 :356-358）。
  bool IsAuthenticated(std::string_view value, std::string_view authority,
                       std::int64_t now_ms) const;

  /// 签发 **v2** operator 凭据（原版 encodeCookie({version:2, authority, id, ...})，
  /// browser-auth.ts:338）。只在 /connect 成功、且 operator 已发布之后调用。
  /// @param id 已发布 operator 的 PeerId。
  std::string IssueApiCookie(std::string_view authority, std::string_view id,
                             std::int64_t now_ms) const;

  /// API 凭据认证：只认 v2，返回其 id（原版 authenticateApi，:366-369）。
  ///
  /// @note 与原版的一处有意偏差：原版 admit（rpc-host.ts:129-137）在 v1 之后还会
  ///       试 authenticateApi，所以原版的 v2 **能过 /api**（拿到的是 API Peer，
  ///       不是共享 browserPeer）。本内核没有 Peer/principal 分层，照抄会让只为
  ///       mux 签发的 operator 直接获得 owner 级 RPC，故 task-85 规定 v2 走普通
  ///       RPC 必须 401；本方法只被 mux 准入（server.cc）调用。
  ///
  /// **不查注册表** —— 注册表查询是调用方的事（原版 rpc-host.ts:134-136 也是
  /// 两步）。这样本方法保持纯函数、可单测，而「cookie 有效但 operator 已释放」
  /// 的语义留给准入层判定。
  /// @returns 认证通过且是 v2 时写入 id 并返回 true；v1/过期/错签名一律 false。
  bool AuthenticateApi(std::string_view value, std::string_view authority,
                       std::int64_t now_ms, std::string* id) const;

  /// v2 的完整 Set-Cookie 头值（原版 :343-345 复用 sessionCookie，属性完全一致）。
  std::string ApiSessionCookie(std::string_view authority, std::string_view id,
                               std::int64_t now_ms, bool secure) const;

  /// 完整 Set-Cookie 头值（原版 sessionCookie，:131-140）。
  std::string SessionCookie(std::string_view authority, std::int64_t now_ms,
                            bool secure) const;

  std::int64_t max_age_ms() const noexcept { return max_age_ms_; }
  const std::string& secret() const noexcept { return secret_; }

 private:
  /// 离线解码：只验签名与结构，不绑 authority、不看时间（原版 decodeCookie，:151-180）。
  /// 私有：外部只能用 Authenticate/IsAuthenticated/AuthenticateApi，避免有人绕过时间窗。
  bool Decode(std::string_view value, CookiePayload* out) const;

  std::string secret_;
  std::int64_t max_age_ms_;
};

// ---- 底层原语（实现细节，导出只为让探针能逐条对拍原版算法）----

/// HMAC-SHA256(key, message) -> 32 字节原始摘要（原版 createHmac('sha256', ...)，:142-144）。
std::string HmacSha256(std::string_view key, std::string_view message);

/// base64url 编码（无 padding，'+/' 换 '-_'；原版 :47-52）。
std::string Base64UrlEncode(std::string_view raw);

/// base64url 解码；非规范编码（重编码后与输入不同）一律失败（原版 :54-59）。
bool Base64UrlDecode(std::string_view input, std::string* out);

/// 定长比较（原版 timingSafeEqual，:110-114、:157-161）。
bool ConstantTimeEquals(std::string_view a, std::string_view b);

/// HTTP-date（RFC 7231 IMF-fixdate）；等价于原版 `new Date(ms).toUTCString()`
/// （browser-auth.ts:138 用它填 Expires）。
std::string HttpDate(std::int64_t epoch_ms);

}  // namespace browserauth
}  // namespace dsh
