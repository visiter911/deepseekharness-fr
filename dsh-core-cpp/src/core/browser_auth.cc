// SPDX-License-Identifier: Apache-2.0
// src/core/browser_auth.cc —— 浏览器会话 cookie 的签名载荷实现。
// 设计说明与全部原版出处见同目录的 include/dsh/core/browser_auth.h 顶部注释；
// 这里只写实现，逐函数标注对应的原版行号。
#include "dsh/core/browser_auth.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <string>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/json.h"

namespace dsh {
namespace browserauth {
namespace {

/// SHA-256 的块长与摘要长度（FIPS 180-4）。
constexpr std::size_t kSha256BlockBytes = 64;
constexpr std::size_t kSha256DigestBytes = 32;

// ---- HMAC-SHA256（RFC 2104 + FIPS 180-4）----
//
// 为什么自己写：foundation 只导出 Sha256Raw / Sha256Hex（include/dsh/core/bytes.h:34-37），
// 全仓改动前没有任何 HMAC 实现（grep "Hmac|HMAC" 在 dsh-core-cpp 下 0 命中），
// 而引入 OpenSSL 会破坏 Android 静态链接的单二进制约束。HMAC 是 30 行组合，
// 两个坑写死在这里：
//   1. 密钥长度 > 64 字节时先哈希成 32 字节（RFC 2104 §2）；
//   2. ipad/opad 是 0x36 / 0x5c 重复到 64 字节块长。
std::string HmacSha256Raw(std::string_view key, std::string_view message) {
  std::string block_key(kSha256BlockBytes, '\0');
  if (key.size() > kSha256BlockBytes) {
    std::uint8_t digest[kSha256DigestBytes];
    Sha256Raw(Bytes(key), digest);
    std::copy(digest, digest + kSha256DigestBytes, block_key.begin());
  } else {
    std::copy(key.begin(), key.end(), block_key.begin());
  }

  std::string inner;
  inner.resize(kSha256BlockBytes);
  for (std::size_t i = 0; i < kSha256BlockBytes; ++i) {
    inner[i] = static_cast<char>(static_cast<unsigned char>(block_key[i]) ^ 0x36);
  }
  inner.append(message);

  std::uint8_t inner_digest[kSha256DigestBytes];
  Sha256Raw(Bytes(inner), inner_digest);

  std::string outer;
  outer.resize(kSha256BlockBytes);
  for (std::size_t i = 0; i < kSha256BlockBytes; ++i) {
    outer[i] = static_cast<char>(static_cast<unsigned char>(block_key[i]) ^ 0x5c);
  }
  outer.append(reinterpret_cast<const char*>(inner_digest), kSha256DigestBytes);

  std::uint8_t out[kSha256DigestBytes];
  Sha256Raw(Bytes(outer), out);
  return std::string(reinterpret_cast<const char*>(out), kSha256DigestBytes);
}

/// base64url 字母表（原版 :47-52 是 Buffer.toString('base64') 再替换 '+/' 与去 padding）。
constexpr char kBase64UrlTable[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

int Base64UrlValue(char c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '-') return 62;
  if (c == '_') return 63;
  return -1;
}

/// 载荷 JSON -> CookiePayload，逐字段照原版 decodeCookie 的类型校验（:170-179）。
bool ParsePayloadJson(std::string_view text, CookiePayload* out) {
  Json parsed;
  if (!Json::Parse(text, &parsed).ok()) return false;
  if (!parsed.is_object()) return false;

  const Json* version = parsed.find("version");
  if (version == nullptr || !version->is_number()) return false;
  // 原版用 Number.isSafeInteger 校验所有数值（:174-175）；这里同时挡掉小数，
  // 否则 1.5 会被 as_int64 截断成 1，与原版行为不一致。
  if (version->as_double() != static_cast<double>(version->as_int64())) return false;

  const Json* authority = parsed.find("authority");
  if (authority == nullptr || !authority->is_string()) return false;

  const Json* issued = parsed.find("issuedAt");
  const Json* expires = parsed.find("expiresAt");
  if (issued == nullptr || !issued->is_number()) return false;
  if (expires == nullptr || !expires->is_number()) return false;
  if (issued->as_double() != static_cast<double>(issued->as_int64())) return false;
  if (expires->as_double() != static_cast<double>(expires->as_int64())) return false;

  CookiePayload payload;
  payload.version = static_cast<int>(version->as_int64());
  payload.authority = authority->as_string();
  payload.issued_at = issued->as_int64();
  payload.expires_at = expires->as_int64();

  if (payload.version == kApiCookiePayloadVersion) {
    // 原版 v2 要求 id 是非空字符串（:178）。
    const Json* id = parsed.find("id");
    if (id == nullptr || !id->is_string() || id->as_string().empty()) return false;
    payload.id = id->as_string();
  }
  *out = std::move(payload);
  return true;
}

}  // namespace

// ---- 导出原语 ----

std::string HmacSha256(std::string_view key, std::string_view message) {
  return HmacSha256Raw(key, message);
}

std::string Base64UrlEncode(std::string_view raw) {
  const auto* data = reinterpret_cast<const std::uint8_t*>(raw.data());
  const std::size_t n = raw.size();
  std::string out;
  out.reserve(((n + 2) / 3) * 4);
  for (std::size_t i = 0; i < n; i += 3) {
    const std::uint32_t b0 = data[i];
    const std::uint32_t b1 = (i + 1 < n) ? data[i + 1] : 0;
    const std::uint32_t b2 = (i + 2 < n) ? data[i + 2] : 0;
    const std::uint32_t triple = (b0 << 16) | (b1 << 8) | b2;
    // 无 padding 的 base64 输出长度：3 字节 -> 4 字符，2 字节 -> 3 字符，1 字节 -> 2 字符。
    // 即：第 1、2 个字符在有任何字节时恒有；第 3 个需要剩余 >= 2 字节；第 4 个需要
    // 剩余 >= 3 字节（不足时 base64 会补 '='，base64url 去掉 padding，就不输出）。
    //
    // 实测踩过两个同类错误，都表现为「短出一截」：先是把第 4 个字符的条件写成
    // `i + 3 < n`（恒假），后又把第 3 个字符也算成需要 3 字节（末组 2 字节时少一个
    // 字符）。两种错法都产出长度 % 4 == 1 的非法串，而 Base64UrlDecode 按原版规则
    // （browser-auth.ts:55）拒绝这种长度 —— 整条 cookie 直接失效，且因为签名段也
    // 一起短了，连失败原因都指向签名。长度必须由这里保证正确。
    out.push_back(kBase64UrlTable[(triple >> 18) & 0x3f]);
    out.push_back(kBase64UrlTable[(triple >> 12) & 0x3f]);
    if (i + 1 < n) out.push_back(kBase64UrlTable[(triple >> 6) & 0x3f]);
    if (i + 2 < n) out.push_back(kBase64UrlTable[triple & 0x3f]);
  }
  return out;
}

bool Base64UrlDecode(std::string_view input, std::string* out) {
  // 原版 BASE64URL_PATTERN = /^[A-Za-z0-9_-]*$/ 且 length % 4 === 1 直接失败（:21、:55）。
  if (input.size() % 4 == 1) return false;
  for (const char c : input) {
    if (Base64UrlValue(c) < 0) return false;
  }
  std::string decoded;
  decoded.reserve((input.size() * 3) / 4 + 3);
  std::uint32_t acc = 0;
  int bits = 0;
  for (const char c : input) {
    acc = (acc << 6) | static_cast<std::uint32_t>(Base64UrlValue(c));
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      decoded.push_back(static_cast<char>((acc >> bits) & 0xffu));
    }
  }
  // 原版用「重编码后等于输入」判定规范性（:58）。非规范编码（尾部有非零填充位）
  // 必须拒绝：否则同一个载荷存在多个可接受编码，签名校验就出现等价类。
  if (Base64UrlEncode(decoded) != input) return false;
  *out = std::move(decoded);
  return true;
}

bool ConstantTimeEquals(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  unsigned char diff = 0;
  for (std::size_t i = 0; i < a.size(); ++i) {
    diff = static_cast<unsigned char>(
        diff | (static_cast<unsigned char>(a[i]) ^ static_cast<unsigned char>(b[i])));
  }
  return diff == 0;
}

std::string HttpDate(std::int64_t epoch_ms) {
  // 原版用 new Date(expiresAt).toUTCString()（:138）："Www, DD Mon YYYY HH:MM:SS GMT"。
  static const char* kDays[] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
  static const char* kMonths[] = {"Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"};
  std::int64_t seconds = epoch_ms / 1000;
  std::int64_t days = seconds / 86400;
  std::int64_t rem = seconds % 86400;
  if (rem < 0) {
    rem += 86400;
    days -= 1;
  }
  const int hour = static_cast<int>(rem / 3600);
  const int minute = static_cast<int>((rem % 3600) / 60);
  const int second = static_cast<int>(rem % 60);
  // 1970-01-01 是周四：weekday = (days + 4) mod 7。
  int weekday = static_cast<int>((days + 4) % 7);
  if (weekday < 0) weekday += 7;
  // 民用历反解（Howard Hinnant 的 days_from_civil 逆变换）。
  const std::int64_t z = days + 719468;
  const std::int64_t era = (z >= 0 ? z : z - 146096) / 146097;
  const std::int64_t doe = z - era * 146097;
  const std::int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
  const std::int64_t y = yoe + era * 400;
  const std::int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
  const std::int64_t mp = (5 * doy + 2) / 153;
  const std::int64_t d = doy - (153 * mp + 2) / 5 + 1;
  const std::int64_t m = mp < 10 ? mp + 3 : mp - 9;
  const std::int64_t year = m <= 2 ? y + 1 : y;

  char buf[64];
  std::snprintf(buf, sizeof(buf), "%s, %02d %s %04lld %02d:%02d:%02d GMT",
                kDays[weekday], static_cast<int>(d), kMonths[m - 1],
                static_cast<long long>(year), hour, minute, second);
  return std::string(buf);
}

// ---- BrowserAuth ----

BrowserAuth::BrowserAuth(std::string secret, std::int64_t max_age_ms)
    : secret_(std::move(secret)), max_age_ms_(max_age_ms) {
  if (max_age_ms_ <= 0) max_age_ms_ = kDefaultCookieMaxAgeMs;
}

BrowserAuth BrowserAuth::FromLaunchToken(std::string_view launch_token,
                                        std::int64_t max_age_ms) {
  // 派生公式见头文件「密钥从哪来」：HMAC-SHA256(key=launch_token, msg=域分隔串)。
  // 域分隔串必须固定：轮换它等于让所有已签 cookie 立即失效，那是有意的回滚开关，
  // 不是可调参数。
  const std::string derived = HmacSha256Raw(launch_token, "dsh-browser-auth/v1");
  return BrowserAuth(derived, max_age_ms);
}

BrowserAuth BrowserAuth::Random(std::int64_t max_age_ms) {
  return BrowserAuth(RandomBytes(kSecretBytes), max_age_ms);
}

std::string BrowserAuth::CookieName(std::string_view authority) {
  // 原版 :116-118：COOKIE_PREFIX + base64url(sha256(authority))。
  // sha256 的原始字节要 base64url，而 foundation 只给十六进制，所以先解回字节。
  const std::string hex = Sha256Hex(Bytes(authority));
  std::string raw;
  raw.resize(hex.size() / 2);
  for (std::size_t i = 0; i < raw.size(); ++i) {
    auto nibble = [](char c) -> int {
      if (c >= '0' && c <= '9') return c - '0';
      if (c >= 'a' && c <= 'f') return c - 'a' + 10;
      return 0;
    };
    raw[i] = static_cast<char>((nibble(hex[i * 2]) << 4) | nibble(hex[i * 2 + 1]));
  }
  return "dsh-auth-" + Base64UrlEncode(raw);
}

std::string BrowserAuth::CookieValue(std::string_view header, std::string_view name) {
  // 原版 :120-128：按 ';' 切段，取第一个键名完全相等的段。
  std::size_t pos = 0;
  while (pos <= header.size()) {
    std::size_t semi = header.find(';', pos);
    if (semi == std::string_view::npos) semi = header.size();
    const std::string_view segment = header.substr(pos, semi - pos);
    const std::size_t at = segment.find('=');
    if (at != std::string_view::npos) {
      std::string_view key = segment.substr(0, at);
      while (!key.empty() && (key.front() == ' ' || key.front() == '\t')) key.remove_prefix(1);
      while (!key.empty() && (key.back() == ' ' || key.back() == '\t')) key.remove_suffix(1);
      if (key == name) {
        std::string_view value = segment.substr(at + 1);
        while (!value.empty() && (value.front() == ' ' || value.front() == '\t')) {
          value.remove_prefix(1);
        }
        while (!value.empty() && (value.back() == ' ' || value.back() == '\t')) {
          value.remove_suffix(1);
        }
        return std::string(value);
      }
    }
    if (semi == header.size()) break;
    pos = semi + 1;
  }
  return std::string();
}

std::string BrowserAuth::RequestAuthority(
    const std::map<std::string, std::string>* headers, std::string_view fallback) {
  if (headers != nullptr) {
    const auto it = headers->find("host");
    if (it != headers->end() && !it->second.empty()) return it->second;
  }
  // 进程内调用（探针 / FFI）没有 Host 头；原版在这种情况下 authority === undefined，
  // 直接拒绝（:79-88 + :374）。本内核保留 fallback 只给「没有传输层」的调用方，
  // 由调用方显式传入监听地址，绝不从不可信输入推导。
  return std::string(fallback);
}

std::string BrowserAuth::IssueApiCookie(std::string_view authority, std::string_view id,
                                      std::int64_t now_ms) const {
  // 原版 :335-338：issuedAt/expiresAt 与 v1 同口径，载荷多一个 id（:178-179 要求
  // id 是非空字符串，v1 不校验它）。键序也照原版对象字面量：version, authority,
  // id, issuedAt, expiresAt（browser-auth.ts:338）——签名覆盖序列化字节，键序
  // 本身不影响正确性，但保持一致能让两端的 cookie 逐字节对拍。
  Json payload(JsonObject{});
  payload["version"] = Json(static_cast<std::int64_t>(kApiCookiePayloadVersion));
  payload["authority"] = Json(std::string(authority));
  payload["id"] = Json(std::string(id));
  payload["issuedAt"] = Json(now_ms);
  payload["expiresAt"] = Json(now_ms + max_age_ms_);
  const std::string body = Base64UrlEncode(payload.dump());
  const std::string sig = Base64UrlEncode(HmacSha256Raw(secret_, body));
  return "v" + std::to_string(kApiCookiePayloadVersion) + "." + body + "." + sig;
}

bool BrowserAuth::AuthenticateApi(std::string_view value, std::string_view authority,
                                  std::int64_t now_ms, std::string* id) const {
  // 原版 authenticateApi（:366-369）：先走 authenticate（:371-383 全套校验），
  // 再要求 version === 2，最后取 id。
  CookiePayload payload;
  if (!Authenticate(value, authority, now_ms, &payload)) return false;
  if (payload.version != kApiCookiePayloadVersion) return false;
  if (id != nullptr) *id = payload.id;
  return true;
}

std::string BrowserAuth::ApiSessionCookie(std::string_view authority, std::string_view id,
                                         std::int64_t now_ms, bool secure) const {
  // 原版 :343-345 直接复用 sessionCookie（不是另写一份），属性与 v1 完全一致；
  // 唯一差别是值里的版本号。这里同样复用同一段拼接逻辑。
  const std::string expires_at = HttpDate(now_ms + max_age_ms_);
  std::string header =
      CookieName(authority) + "=" + IssueApiCookie(authority, id, now_ms);
  header += "; Max-Age=" + std::to_string(max_age_ms_ / 1000);
  header += "; Path=/";
  header += "; Expires=" + expires_at;
  header += "; HttpOnly; SameSite=Strict";
  if (secure) header += "; Secure";
  return header;
}

std::string BrowserAuth::IssueCookie(std::string_view authority, std::int64_t now_ms) const {
  // 原版 :271-278：issuedAt = now，expiresAt = now + maxAge；
  // 原版 :146-149：body = b64url(JSON(payload))，值 = "v1." + body + "." + b64url(sig)。
  Json payload(JsonObject{});
  payload["version"] = Json(static_cast<std::int64_t>(kCookiePayloadVersion));
  payload["authority"] = Json(std::string(authority));
  payload["issuedAt"] = Json(now_ms);
  payload["expiresAt"] = Json(now_ms + max_age_ms_);
  const std::string body = Base64UrlEncode(payload.dump());
  const std::string sig = Base64UrlEncode(HmacSha256Raw(secret_, body));
  return "v" + std::to_string(kCookiePayloadVersion) + "." + body + "." + sig;
}

bool BrowserAuth::Decode(std::string_view value, CookiePayload* out) const {
  // 原版 decodeCookie（:151-180）：必须恰好三段。
  std::vector<std::string> parts;
  std::size_t pos = 0;
  while (true) {
    const std::size_t dot = value.find('.', pos);
    if (dot == std::string_view::npos) {
      parts.emplace_back(value.substr(pos));
      break;
    }
    parts.emplace_back(value.substr(pos, dot - pos));
    pos = dot + 1;
  }
  if (parts.size() != 3) return false;                     // :154
  if (parts[0] != "v1" && parts[0] != "v2") return false;  // :154
  const std::string& body = parts[1];

  std::string actual_sig;
  if (!Base64UrlDecode(parts[2], &actual_sig)) return false;          // :157-158
  const std::string expected_sig = HmacSha256Raw(secret_, body);      // :159
  if (!ConstantTimeEquals(actual_sig, expected_sig)) return false;    // :160-161

  std::string body_bytes;
  if (!Base64UrlDecode(body, &body_bytes)) return false;              // :164-165
  CookiePayload payload;
  if (!ParsePayloadJson(body_bytes, &payload)) return false;          // :166-179
  // 原版要求外层版本号与载荷里的 version 一致（:172）。
  if (parts[0] != "v" + std::to_string(payload.version)) return false;
  *out = std::move(payload);
  return true;
}

bool BrowserAuth::Authenticate(std::string_view value, std::string_view authority,
                               std::int64_t now_ms, CookiePayload* out) const {
  CookiePayload payload;
  if (!Decode(value, &payload)) return false;
  // 原版 :378：payload.authority 必须等于本次请求的 authority。
  if (payload.authority != authority) return false;
  // 原版 :380-381：issuedAt <= now < expiresAt，且寿命不超过 maxAge。
  if (payload.issued_at > now_ms) return false;
  if (payload.expires_at <= now_ms) return false;
  if (payload.expires_at <= payload.issued_at) return false;
  if (payload.expires_at - payload.issued_at > max_age_ms_) return false;
  if (out != nullptr) *out = std::move(payload);
  return true;
}

bool BrowserAuth::IsAuthenticated(std::string_view value, std::string_view authority,
                                  std::int64_t now_ms) const {
  CookiePayload payload;
  if (!Authenticate(value, authority, now_ms, &payload)) return false;
  // 原版 :356-358：浏览器会话只认 v1；v2 是 API operator 凭据（需要 Peer 注册表）。
  return payload.version == kCookiePayloadVersion;
}

// ---- ApiOperatorRegistry（原版 rpc-host.ts:73、134-136、169-173）----

ApiOperatorRegistry& ApiOperatorRegistry::Instance() {
  // 函数内 static：C++11 起的线程安全初始化，且不会像全局对象那样有静态析构顺序
  // 问题（Engine 的析构可能在 main 之后，注册表必须活到最后一次 Release）。
  static ApiOperatorRegistry* registry = new ApiOperatorRegistry();
  return *registry;
}

std::string ApiOperatorRegistry::TenantKey(const std::string& secret) {
  // 用摘要而不是 secret 本身做键：注册表的键会出现在调试输出/探针断言里，
  // 而 secret 一旦出现在日志里等于签发能力泄露。sha256 之后仍能区分 tenant。
  const std::string hex = Sha256Hex(Bytes(secret));
  std::string raw;
  raw.resize(hex.size() / 2);
  for (std::size_t i = 0; i < raw.size(); ++i) {
    auto nibble = [](char c) -> int {
      if (c >= '0' && c <= '9') return c - '0';
      if (c >= 'a' && c <= 'f') return c - 'a' + 10;
      return 0;
    };
    raw[i] = static_cast<char>((nibble(hex[i * 2]) << 4) | nibble(hex[i * 2 + 1]));
  }
  return Base64UrlEncode(raw);
}

std::string ApiOperatorRegistry::Publish(std::string_view tenant, bool answers,
                                         std::int64_t now_ms, std::int64_t max_age_ms) {
  if (tenant.empty()) return std::string();
  std::lock_guard<std::mutex> lock(mu_);
  PruneLocked(now_ms);
  // 上限：原版 peers 表没有显式上限（Peer 随连接释放），但本内核的 /connect 是
  // 无状态的 HTTP 端点，请求方可以无限循环签发。留一个宽松上限（1024），满了就
  // 拒绝发布并回 503，而不是让内存无界增长。
  constexpr std::size_t kMaxOperatorsPerTenant = 1024;
  auto& table = by_tenant_[std::string(tenant)];
  if (table.size() >= kMaxOperatorsPerTenant) return std::string();
  ApiOperator op;
  op.id = RandomUuidV4();
  op.answers = answers;
  op.issued_at = now_ms;
  op.expires_at = now_ms + max_age_ms;
  table[op.id] = op;
  return op.id;
}

bool ApiOperatorRegistry::Find(std::string_view tenant, std::string_view id,
                               std::int64_t now_ms, ApiOperator* out) const {
  if (tenant.empty() || id.empty()) return false;
  std::lock_guard<std::mutex> lock(mu_);
  const auto tenant_it = by_tenant_.find(std::string(tenant));
  if (tenant_it == by_tenant_.end()) return false;
  const auto it = tenant_it->second.find(std::string(id));
  if (it == tenant_it->second.end()) return false;
  // 过期条目视同不存在（原版靠 Peer 生命周期，本内核的 HTTP /connect 不持有
  // 长连接，所以额外用 cookie 同口径的绝对寿命兜底）。
  if (it->second.expires_at <= now_ms) return false;
  if (out != nullptr) *out = it->second;
  return true;
}

ClaimOutcome ApiOperatorRegistry::ClaimSocket(std::string_view tenant, std::string_view id,
                                              std::int64_t now_ms) {
  if (tenant.empty() || id.empty()) return ClaimOutcome::kMissing;
  std::lock_guard<std::mutex> lock(mu_);
  const auto tenant_it = by_tenant_.find(std::string(tenant));
  if (tenant_it == by_tenant_.end()) return ClaimOutcome::kMissing;
  const auto it = tenant_it->second.find(std::string(id));
  if (it == tenant_it->second.end()) return ClaimOutcome::kMissing;
  if (it->second.expires_at <= now_ms) return ClaimOutcome::kMissing;
  if (it->second.owns_socket) return ClaimOutcome::kConflict;
  it->second.owns_socket = true;
  return ClaimOutcome::kClaimed;
}

bool ApiOperatorRegistry::Release(std::string_view tenant, std::string_view id) {
  if (tenant.empty() || id.empty()) return false;
  std::lock_guard<std::mutex> lock(mu_);
  const auto tenant_it = by_tenant_.find(std::string(tenant));
  if (tenant_it == by_tenant_.end()) return false;
  const bool erased = tenant_it->second.erase(std::string(id)) != 0;
  if (tenant_it->second.empty()) by_tenant_.erase(tenant_it);
  return erased;
}

std::size_t ApiOperatorRegistry::size() const {
  std::lock_guard<std::mutex> lock(mu_);
  std::size_t total = 0;
  for (const auto& kv : by_tenant_) total += kv.second.size();
  return total;
}

void ApiOperatorRegistry::Clear() {
  std::lock_guard<std::mutex> lock(mu_);
  by_tenant_.clear();
}

void ApiOperatorRegistry::PruneLocked(std::int64_t now_ms) {
  for (auto tenant_it = by_tenant_.begin(); tenant_it != by_tenant_.end();) {
    auto& table = tenant_it->second;
    for (auto it = table.begin(); it != table.end();) {
      if (it->second.expires_at <= now_ms) {
        it = table.erase(it);
      } else {
        ++it;
      }
    }
    if (table.empty()) {
      tenant_it = by_tenant_.erase(tenant_it);
    } else {
      ++tenant_it;
    }
  }
}

std::string BrowserAuth::SessionCookie(std::string_view authority, std::int64_t now_ms,
                                       bool secure) const {
  // 原版 sessionCookie（:131-140）。
  const std::string expires_at = HttpDate(now_ms + max_age_ms_);
  std::string header = CookieName(authority) + "=" + IssueCookie(authority, now_ms);
  header += "; Max-Age=" + std::to_string(max_age_ms_ / 1000);
  header += "; Path=/";
  header += "; Expires=" + expires_at;
  header += "; HttpOnly; SameSite=Strict";
  if (secure) header += "; Secure";
  return header;
}

}  // namespace browserauth
}  // namespace dsh
