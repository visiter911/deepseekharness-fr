// SPDX-License-Identifier: Apache-2.0
// src/recommend/market_index.cc —— format-1 索引校验 / URL 规范化 / SemVer。
//
// 逐条对照 @deepseek-ai/dsh-plugin-market-index/src/index.ts 与
// @deepseek-ai/dsh-plugin-market/src/index-url.ts。**规则文案逐字照抄**：
// 那些句子会经 plugin-market/invalid-index 的 details.reason 冒到客户端。

#include "dsh/recommend/market_index.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace dsh::recommend {
namespace {

// ---- 原版正则（index.ts:28-40）的等价手写实现 ----
//
// 原版用正则：LANGUAGE_ID / PACKAGE_NAME / PATH_SEGMENT / COMMIT / DATA_ICON /
// BASE64。这里逐条手写同名判定，避免把 <regex> 拖进手机内核。

/// 原版 LANGUAGE_ID = /^[a-z]{2,8}(?:-[a-z0-9]{1,8})*$/
bool IsLanguageId(std::string_view text) {
  std::size_t i = 0;
  std::size_t letters = 0;
  while (i < text.size() && text[i] >= 'a' && text[i] <= 'z') {
    ++i;
    ++letters;
  }
  if (letters < 2 || letters > 8) return false;
  while (i < text.size()) {
    if (text[i] != '-') return false;
    ++i;
    std::size_t run = 0;
    while (i < text.size() &&
           ((text[i] >= 'a' && text[i] <= 'z') || (text[i] >= '0' && text[i] <= '9'))) {
      ++i;
      ++run;
    }
    if (run < 1 || run > 8) return false;
  }
  return true;
}

/// 原版 PACKAGE_NAME 的单段：首字符 alnum，其余 [a-z0-9._~-]。
bool IsPackageNameSegment(std::string_view text) {
  if (text.empty()) return false;
  const char first = text[0];
  if (!((first >= 'a' && first <= 'z') || (first >= '0' && first <= '9'))) return false;
  for (char c : text) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' ||
                    c == '_' || c == '~' || c == '-';
    if (!ok) return false;
  }
  return true;
}

/// 原版 PACKAGE_NAME，长度上限 PACKAGE_NAME_MAX_LENGTH = 214（index.ts:30）。
bool IsPackageName(std::string_view text) {
  if (text.empty() || text.size() > 214) return false;
  if (text[0] == '@') {
    const std::size_t slash = text.find('/');
    if (slash == std::string_view::npos) return false;
    if (!IsPackageNameSegment(text.substr(1, slash - 1))) return false;
    return IsPackageNameSegment(text.substr(slash + 1));
  }
  return IsPackageNameSegment(text);
}

/// 原版 COMMIT = /^[0-9a-f]{40}$/。
bool IsLowerHexSha(std::string_view text) {
  if (text.size() != 40) return false;
  for (char c : text) {
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
  }
  return true;
}

/// 原版 PATH_SEGMENT = /^[A-Za-z0-9._@+-]+$/。
bool IsPathSegment(std::string_view text) {
  if (text.empty()) return false;
  for (char c : text) {
    const bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                    (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '@' ||
                    c == '+' || c == '-';
    if (!ok) return false;
  }
  return true;
}

/// 原版 BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/。
bool IsBase64(std::string_view text) {
  if (text.size() % 4 != 0) return false;
  std::size_t pad = 0;
  for (std::size_t i = 0; i < text.size(); ++i) {
    const char c = text[i];
    const bool alpha = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                       (c >= '0' && c <= '9') || c == '+' || c == '/';
    if (alpha) {
      if (pad != 0) return false;
      continue;
    }
    if (c != '=') return false;
    if (i + 2 < text.size()) return false;  // 等号只能在最后两个位置
    ++pad;
    if (pad > 2) return false;
  }
  return true;
}

/// 原版 stringAt（index.ts:56-59）：非字符串或全空白即失败。
bool NonBlankString(const Json& value, const char* path, std::string* out,
                    MarketIndexError* error) {
  const char* kReason = "must be a string with a non-whitespace character";
  if (!value.is_string()) {
    *error = {std::string(path), kReason};
    return false;
  }
  const std::string& text = value.as_string();
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && std::isspace(static_cast<unsigned char>(text[begin])) != 0) ++begin;
  while (end > begin && std::isspace(static_cast<unsigned char>(text[end - 1])) != 0) --end;
  if (begin == end) {
    *error = {std::string(path), kReason};
    return false;
  }
  *out = text;
  return true;
}

/// 原版 objectAt（index.ts:51-54）。
bool ObjectAt(const Json& value, const char* path, MarketIndexError* error) {
  if (!value.is_object()) {
    *error = {std::string(path), "must be an object"};
    return false;
  }
  return true;
}

// 原版 optional（index.ts:61-63）：Object.hasOwn 才读；没有返回 nullptr。
// **null 也算「有」**，交给 read 去失败 —— 这决定了 null 成员是报错还是按缺席。
// 调用点直接用 Json::find：它同样是「存在才返回」，语义与原版一致。

std::string JoinPath(const char* base, std::string_view key) {
  return std::string(base) + "." + std::string(key);
}

std::string JoinIndex(const std::string& base, std::size_t position) {
  return base + "[" + std::to_string(position) + "]";
}

std::string Lowered(std::string_view text) {
  std::string out(text);
  for (char& c : out) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return out;
}

bool EndsWith(const std::string& text, const char* suffix) {
  const std::size_t n = std::string_view(suffix).size();
  return text.size() >= n && text.compare(text.size() - n, n, suffix) == 0;
}

/// 原版 localizedText（index.ts:65-75）：字符串或 {language: text}，对象必须含 en。
bool LocalizedText(const Json& value, const char* path, Json* out,
                   MarketIndexError* error) {
  if (value.is_string()) {
    std::string text;
    if (!NonBlankString(value, path, &text, error)) return false;
    *out = Json(text);
    return true;
  }
  if (!ObjectAt(value, path, error)) return false;
  JsonObject text_object;
  bool has_en = false;
  for (const auto& kv : value.object()) {
    if (!IsLanguageId(kv.first)) {
      *error = {JoinPath(path, kv.first), "must be keyed by a lowercase language id"};
      return false;
    }
    std::string text;
    const std::string member_path = JoinPath(path, kv.first);
    if (!NonBlankString(kv.second, member_path.c_str(), &text, error)) return false;
    if (kv.first == "en") has_en = true;
    text_object.emplace_back(kv.first, Json(text));
  }
  if (!has_en) {
    *error = {std::string(path), "must contain en"};
    return false;
  }
  *out = Json(std::move(text_object));
  return true;
}

/// 原版 httpUrl（index.ts:146-159）：绝对 URL + 协议白名单 + 无凭据 + 无 query/fragment。
bool HttpUrl(const Json& value, const char* path,
             const std::vector<std::string>& protocols, ParsedUrl* out,
             MarketIndexError* error) {
  std::string text;
  if (!NonBlankString(value, path, &text, error)) return false;
  ParsedUrl parsed = ParseAbsoluteUrl(text);
  if (!parsed.ok) {
    *error = {std::string(path), "must be an absolute URL"};
    return false;
  }
  std::string joined;
  for (std::size_t i = 0; i < protocols.size(); ++i) {
    if (i != 0) joined += " or ";
    joined += protocols[i];
  }
  const std::string scheme_with_colon = parsed.scheme + ":";
  if (std::find(protocols.begin(), protocols.end(), scheme_with_colon) ==
      protocols.end()) {
    *error = {std::string(path), "must use " + joined};
    return false;
  }
  if (parsed.username || parsed.password) {
    *error = {std::string(path), "must not contain credentials"};
    return false;
  }
  if (!parsed.query.empty() || !parsed.fragment.empty()) {
    *error = {std::string(path), "must not contain a query or fragment"};
    return false;
  }
  *out = std::move(parsed);
  return true;
}

/// 原版 homepageUrl（index.ts:162-168）：绝对 URL，协议 https/http，
/// **保留** query 与 fragment（npm 的 homepage 常带 #readme）。
bool HomepageUrl(const Json& value, const char* path, std::string* out,
                 MarketIndexError* error) {
  std::string text;
  if (!NonBlankString(value, path, &text, error)) return false;
  ParsedUrl parsed = ParseAbsoluteUrl(text);
  if (!parsed.ok) {
    *error = {std::string(path), "must be an absolute URL"};
    return false;
  }
  if (parsed.scheme != "https" && parsed.scheme != "http") {
    *error = {std::string(path), "must use https: or http:"};
    return false;
  }
  *out = parsed.href;
  return true;
}

/// 原版 gitUrl（index.ts:170-176）。
bool GitUrl(const Json& value, const char* path, std::string* out,
            MarketIndexError* error) {
  ParsedUrl parsed;
  if (!HttpUrl(value, path, {"https:"}, &parsed, error)) return false;
  std::string text;
  if (!NonBlankString(value, path, &text, error)) return false;
  if (parsed.href != text) {
    *error = {std::string(path), "must be a canonical URL"};
    return false;
  }
  const std::string lowered_path = Lowered(parsed.path);
  if (EndsWith(lowered_path, ".tgz") || EndsWith(lowered_path, ".tar.gz")) {
    *error = {std::string(path), "must name a repository, not a tarball"};
    return false;
  }
  // 原版 /^(?:\/[^/]+){2,}$/u 作用在 URL.pathname 上：性必须「/段/段」，
  // 至少两段、每段非空、**不能有尾斜杠**（尾斜杠会产生空段，[^/]+ 不匹配）。
  const std::string& pathname = parsed.path;
  bool path_ok = pathname.size() >= 2 && pathname[0] == '/' &&
                 pathname.back() != '/' && pathname.find("//") == std::string::npos;
  std::vector<std::string> segments;
  if (path_ok) {
    std::size_t begin = 1;
    for (std::size_t i = 1; i <= pathname.size(); ++i) {
      if (i != pathname.size() && pathname[i] != '/') continue;
      segments.push_back(pathname.substr(begin, i - begin));
      begin = i + 1;
    }
    path_ok = segments.size() >= 2;
    for (const std::string& segment : segments) {
      if (segment.empty()) path_ok = false;
    }
  }
  if (!path_ok) {
    *error = {std::string(path), "must name a repository with at least two path segments"};
    return false;
  }
  *out = parsed.href;
  return true;
}

/// 原版 packagePath（index.ts:178-185）。
bool PackagePath(const Json& value, const char* path, std::string* out,
                 MarketIndexError* error) {
  std::string text;
  if (!NonBlankString(value, path, &text, error)) return false;
  std::size_t begin = 0;
  for (std::size_t i = 0; i <= text.size(); ++i) {
    if (i != text.size() && text[i] != '/') continue;
    const std::string segment = text.substr(begin, i - begin);
    begin = i + 1;
    if (segment == "." || segment == ".." || !IsPathSegment(segment)) {
      *error = {std::string(path),
                "must be a relative directory of letters, digits, and ._@+- segments "
                "without . or .."};
      return false;
    }
  }
  *out = text;
  return true;
}

/// 原版 icon（index.ts:222-241）：data: 内联图标或相对/绝对引用。
bool Icon(const Json& value, const char* path, const ParsedUrl& index_url,
          std::string* out, MarketIndexError* error) {
  std::string text;
  if (!NonBlankString(value, path, &text, error)) return false;
  const char* kDataReason =
      "must be a base64 SVG, PNG, JPEG, or WebP data URL";
  if (text.rfind("data:", 0) == 0) {
    // 原版 DATA_ICON = /^data:(?:image\/svg\+xml|image\/png|image\/jpeg|image\/webp);base64,([A-Za-z0-9+/]*={0,2})$/
    const std::string prefix_media = text.substr(5);
    const std::size_t comma = prefix_media.find(";base64,");
    if (comma == std::string::npos) {
      *error = {std::string(path), kDataReason};
      return false;
    }
    const std::string media = prefix_media.substr(0, comma);
    if (media != "image/svg+xml" && media != "image/png" && media != "image/jpeg" &&
        media != "image/webp") {
      *error = {std::string(path), kDataReason};
      return false;
    }
    const std::string payload = prefix_media.substr(comma + 8);
    if (payload.empty() || !IsBase64(payload)) {
      *error = {std::string(path), kDataReason};
      return false;
    }
    const float bytes = static_cast<float>(payload.size()) / 4 * 3 -
                        (EndsWith(payload, "==") ? 2 : EndsWith(payload, "=") ? 1 : 0);
    if (bytes > static_cast<float>(kMaxInlineIconBytes)) {
      *error = {std::string(path),
                "must not exceed " + std::to_string(kMaxInlineIconBytes / 1024) +
                    " KiB of decoded bytes"};
      return false;
    }
    *out = text;
    return true;
  }
  ParsedUrl resolved = ResolveUrl(text, index_url);
  if (!resolved.ok) {
    *error = {std::string(path), "must be a URL reference"};
    return false;
  }
  // 原版 index.ts:239:
  //   if (resolved.protocol !== 'https:' && (resolved.origin === 'null'
  //       || resolved.origin !== indexUrl.origin)) fail(path, ...)
  if (resolved.scheme != "https" && resolved.origin() != index_url.origin()) {
    *error = {std::string(path), "must resolve to https or the index origin"};
    return false;
  }
  *out = resolved.href;
  return true;
}

}  // namespace

// ---------------------------------------------------------------- URL 解析

std::string ParsedUrl::origin() const {
  if (!ok) return "null";
  if (scheme != "https" && scheme != "http") return "null";
  return scheme + "://" + host + (port.empty() ? std::string() : ":" + port);
}

ParsedUrl ParseAbsoluteUrl(const std::string& text) {
  ParsedUrl out;
  const std::size_t colon = text.find(':');
  if (colon == std::string::npos || colon == 0) return out;
  std::string scheme;
  for (char c : text.substr(0, colon)) {
    const char lowered = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    if (!((lowered >= 'a' && lowered <= 'z') || (lowered >= '0' && lowered <= '9') ||
          lowered == '+' || lowered == '-' || lowered == '.')) {
      return out;
    }
    scheme.push_back(lowered);
  }
  // 只认 http(s)：本模块的调用点（httpUrl / index URL / 图标）本来就只放这两个。
  if (scheme != "https" && scheme != "http") return out;
  std::string rest = text.substr(colon + 1);
  if (rest.size() < 2 || rest[0] != '/' || rest[1] != '/') return out;
  rest = rest.substr(2);

  std::size_t authority_end = rest.size();
  for (std::size_t i = 0; i < rest.size(); ++i) {
    if (rest[i] == '/' || rest[i] == '?' || rest[i] == '#') {
      authority_end = i;
      break;
    }
  }
  const std::string authority = rest.substr(0, authority_end);
  const std::string tail = rest.substr(authority_end);
  if (authority.empty()) return out;

  std::string userinfo;
  std::string hostport = authority;
  const std::size_t at = authority.rfind('@');
  if (at != std::string::npos) {
    userinfo = authority.substr(0, at);
    hostport = authority.substr(at + 1);
  }
  std::string host;
  std::string port;
  if (!hostport.empty() && hostport[0] == '[') {
    const std::size_t close = hostport.find(']');
    if (close == std::string::npos) return out;
    host = Lowered(hostport.substr(0, close + 1));
    if (close + 1 < hostport.size()) {
      if (hostport[close + 1] != ':') return out;
      port = hostport.substr(close + 2);
    }
  } else {
    const std::size_t port_colon = hostport.rfind(':');
    if (port_colon != std::string::npos) {
      host = Lowered(hostport.substr(0, port_colon));
      port = hostport.substr(port_colon + 1);
    } else {
      host = Lowered(hostport);
    }
  }
  if (host.empty()) return out;
  if (!port.empty()) {
    for (char c : port) {
      if (c < '0' || c > '9') return out;
    }
    const std::int64_t number = std::strtoll(port.c_str(), nullptr, 10);
    if (number < 0 || number > 65535) return out;
    if ((scheme == "https" && number == 443) || (scheme == "http" && number == 80)) {
      port.clear();  // 原版 URL.href 省掉默认端口
    } else {
      port = std::to_string(number);
    }
  }

  out.ok = true;
  out.scheme = scheme;
  out.host = host;
  out.port = port;
  if (at != std::string::npos) {
    const std::size_t colon_in_userinfo = userinfo.find(':');
    out.username = !userinfo.empty();
    out.password = colon_in_userinfo != std::string::npos &&
                   colon_in_userinfo + 1 < userinfo.size();
  }

  std::size_t q = tail.find('?');
  std::size_t h = tail.find('#');
  std::size_t path_end = tail.size();
  if (q != std::string::npos && (h == std::string::npos || q < h)) path_end = q;
  else if (h != std::string::npos) path_end = h;
  out.path = tail.substr(0, path_end);
  if (out.path.empty()) out.path = "/";
  out.query = q == std::string::npos ? std::string() : tail.substr(q);
  out.fragment = h == std::string::npos ? std::string() : tail.substr(h);

  std::string href = scheme + "://";
  if (at != std::string::npos) href += userinfo + "@";
  href += host;
  if (!port.empty()) href += ":" + port;
  href += out.path;
  href += out.query;
  href += out.fragment;
  out.href = href;
  return out;
}

ParsedUrl ResolveUrl(const std::string& text, const ParsedUrl& base) {
  if (text.find("://") != std::string::npos) return ParseAbsoluteUrl(text);
  ParsedUrl out;
  if (!base.ok) return out;
  if (text.size() >= 2 && text[0] == '/' && text[1] == '/') {
    return ParseAbsoluteUrl(base.scheme + ":" + text);
  }

  std::size_t q = text.find('?');
  std::size_t h = text.find('#');
  std::size_t path_end = text.size();
  if (q != std::string::npos && (h == std::string::npos || q < h)) path_end = q;
  else if (h != std::string::npos) path_end = h;
  const std::string ref_path = text.substr(0, path_end);
  const std::string ref_query =
      q == std::string::npos ? std::string()
                             : text.substr(q, (h == std::string::npos ? text.size() : h) - q);
  const std::string ref_fragment =
      h == std::string::npos ? std::string() : text.substr(h);

  std::string merged;
  if (ref_path.empty()) {
    merged = base.path;
  } else if (ref_path[0] == '/') {
    merged = ref_path;
  } else {
    const std::size_t slash = base.path.rfind('/');
    merged = (slash == std::string::npos ? std::string("/")
                                         : base.path.substr(0, slash + 1)) + ref_path;
  }
  std::vector<std::string> segments;
  std::size_t begin = 0;
  const bool trailing_slash = !merged.empty() && merged.back() == '/';
  for (std::size_t i = 0; i <= merged.size(); ++i) {
    if (i != merged.size() && merged[i] != '/') continue;
    const std::string segment = merged.substr(begin, i - begin);
    begin = i + 1;
    if (segment.empty() || segment == ".") continue;
    if (segment == "..") {
      if (!segments.empty()) segments.pop_back();
      continue;
    }
    segments.push_back(segment);
  }
  std::string path = "/";
  for (std::size_t i = 0; i < segments.size(); ++i) {
    if (i != 0) path += "/";
    path += segments[i];
  }
  if (trailing_slash && !segments.empty()) path += "/";

  const std::string href = base.scheme + "://" + base.host +
                           (base.port.empty() ? std::string() : ":" + base.port) + path +
                           (ref_path.empty() ? base.query : ref_query) + ref_fragment;
  return ParseAbsoluteUrl(href);
}

NormalizedIndexUrl NormalizeIndexUrl(const std::string& text) {
  NormalizedIndexUrl out;
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && std::isspace(static_cast<unsigned char>(text[begin])) != 0) ++begin;
  while (end > begin && std::isspace(static_cast<unsigned char>(text[end - 1])) != 0) --end;
  const std::string trimmed = text.substr(begin, end - begin);
  ParsedUrl parsed = ParseAbsoluteUrl(trimmed);
  if (!parsed.ok) {
    out.reason = IndexUrlReason::kNotAbsolute;
    out.message = "Not an absolute URL: " + text;
    return out;
  }
  if (parsed.scheme != "https" && parsed.scheme != "http") {
    out.reason = IndexUrlReason::kScheme;
    out.message = "Index URLs use http or https: " + text;
    return out;
  }
  if (parsed.username || parsed.password || !parsed.fragment.empty()) {
    out.reason = IndexUrlReason::kCredentialsOrFragment;
    out.message = "Index URLs carry no credentials or fragment: " + text;
    return out;
  }
  out.ok = true;
  out.url = parsed.href;
  return out;
}

const char* IndexUrlReasonName(IndexUrlReason reason) {
  switch (reason) {
    case IndexUrlReason::kNotAbsolute: return "not-absolute";
    case IndexUrlReason::kScheme: return "scheme";
    case IndexUrlReason::kCredentialsOrFragment: return "credentials-or-fragment";
    default: return "";
  }
}

// ---------------------------------------------------------------- SemVer
//
// 原版直接用 npm 的 semver 包（semver.validRange / semver.rcompare /
// semver.prerelease）。手机内核没有那棵树，所以这里实现它用到的**同一套语法
// 子集**；行为对齐点写在每个函数上。

namespace {

/// 解析成 major/minor/patch + prerelease 标识符列表。
struct SemverParts {
  std::int64_t major = 0;
  std::int64_t minor = 0;
  std::int64_t patch = 0;
  std::vector<std::string> prerelease;
};

bool IsNumericIdentifier(std::string_view text) {
  if (text.empty()) return false;
  if (text.size() > 1 && text[0] == '0') return false;  // 不许前导 0
  for (char c : text) {
    if (c < '0' || c > '9') return false;
  }
  return true;
}

bool IsPrereleaseIdentifier(std::string_view text) {
  if (text.empty()) return false;
  bool numeric_only = true;
  for (char c : text) {
    const bool digit = c >= '0' && c <= '9';
    const bool alpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-';
    if (!digit && !alpha) return false;
    if (!digit) numeric_only = false;
  }
  if (numeric_only && text.size() > 1 && text[0] == '0') return false;
  return true;
}

std::vector<std::string> SplitDots(std::string_view text) {
  std::vector<std::string> out;
  std::size_t begin = 0;
  for (std::size_t i = 0; i <= text.size(); ++i) {
    if (i != text.size() && text[i] != '.') continue;
    out.push_back(std::string(text.substr(begin, i - begin)));
    begin = i + 1;
  }
  return out;
}

/// 原版 NUMERIC / PRERELEASE_PART / SEMVER（index.ts:32-36）的等价解析。
bool ParseSemver(const std::string& text, SemverParts* out) {
  std::size_t plus = text.find('+');
  std::string core = plus == std::string::npos ? text : text.substr(0, plus);
  if (plus != std::string::npos) {
    const std::string build = text.substr(plus + 1);
    if (build.empty()) return false;
    for (const std::string& part : SplitDots(build)) {
      if (part.empty()) return false;
      for (char c : part) {
        const bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
                        (c >= 'A' && c <= 'Z') || c == '-';
        if (!ok) return false;
      }
    }
  }
  std::size_t dash = core.find('-');
  const std::string numbers = dash == std::string::npos ? core : core.substr(0, dash);
  const std::string prerelease_text =
      dash == std::string::npos ? std::string() : core.substr(dash + 1);
  const std::vector<std::string> fields = SplitDots(numbers);
  if (fields.size() != 3) return false;
  for (const std::string& field : fields) {
    if (!IsNumericIdentifier(field)) return false;
  }
  out->major = std::strtoll(fields[0].c_str(), nullptr, 10);
  out->minor = std::strtoll(fields[1].c_str(), nullptr, 10);
  out->patch = std::strtoll(fields[2].c_str(), nullptr, 10);
  out->prerelease.clear();
  if (dash != std::string::npos) {
    if (prerelease_text.empty()) return false;
    for (const std::string& part : SplitDots(prerelease_text)) {
      if (!IsPrereleaseIdentifier(part)) return false;
      out->prerelease.push_back(part);
    }
  }
  return true;
}

int ComparePrerelease(const std::vector<std::string>& left,
                      const std::vector<std::string>& right) {
  // 原版 semver：有 prerelease 的排在无 prerelease 的前面。
  if (left.empty() && right.empty()) return 0;
  if (left.empty()) return 1;
  if (right.empty()) return -1;
  const std::size_t n = std::min(left.size(), right.size());
  for (std::size_t i = 0; i < n; ++i) {
    const std::string& a = left[i];
    const std::string& b = right[i];
    const bool a_num = IsNumericIdentifier(a);
    const bool b_num = IsNumericIdentifier(b);
    if (a_num && b_num) {
      const std::int64_t x = std::strtoll(a.c_str(), nullptr, 10);
      const std::int64_t y = std::strtoll(b.c_str(), nullptr, 10);
      if (x != y) return x < y ? -1 : 1;
    } else if (a_num) {
      return -1;  // 数字标识符优先级低于字母标识符
    } else if (b_num) {
      return 1;
    } else if (a != b) {
      return a < b ? -1 : 1;
    }
  }
  if (left.size() == right.size()) return 0;
  return left.size() < right.size() ? -1 : 1;
}

/// 一个 primitive 比较器：{op, 目标版本}。
struct Comparator {
  std::string op;  ///< "=", ">", ">=", "<", "<=", "~", "^"
  SemverParts parts;
};

/// 解析一个 primitive 比较器（如 ">=1.2.3"、"~1.2"、"^1"、"1.x"、"*"）。
bool ParseComparator(std::string text, std::vector<Comparator>* out) {
  std::string compact;
  for (char c : text) {
    if (std::isspace(static_cast<unsigned char>(c)) != 0) continue;
    compact.push_back(c);
  }
  if (compact.empty()) return true;
  if (compact == "*" || compact == "x" || compact == "X" || compact == "latest") {
    return true;  // 任意版本
  }
  std::string op;
  std::size_t i = 0;
  const char* kOps[] = {">=", "<=", ">", "<", "=", "~", "^"};
  for (const char* candidate : kOps) {
    const std::size_t n = std::string(candidate).size();
    if (compact.size() >= n && compact.compare(0, n, candidate) == 0) {
      op = candidate;
      i = n;
      break;
    }
  }
  const std::string rest = compact.substr(i);
  if (rest.empty()) return false;
  std::size_t dash = rest.find('-');
  std::string numbers = rest;
  std::string prerelease_text;
  if (dash != std::string::npos) {
    numbers = rest.substr(0, dash);
    prerelease_text = rest.substr(dash);
  }
  std::vector<std::string> fields = SplitDots(numbers);
  if (fields.size() > 3) return false;
  bool wildcard = false;
  for (std::size_t k = 0; k < fields.size(); ++k) {
    const std::string& field = fields[k];
    if (field == "x" || field == "X" || field == "*") {
      wildcard = true;
      fields.resize(k);
      break;
    }
    if (!IsNumericIdentifier(field)) return false;
  }
  while (fields.size() < 3) fields.push_back("0");
  SemverParts parts;
  parts.major = std::strtoll(fields[0].c_str(), nullptr, 10);
  parts.minor = std::strtoll(fields[1].c_str(), nullptr, 10);
  parts.patch = std::strtoll(fields[2].c_str(), nullptr, 10);
  if (!prerelease_text.empty()) {
    SemverParts probe;
    if (!ParseSemver(fields[0] + "." + fields[1] + "." + fields[2] + prerelease_text,
                     &probe)) {
      return false;
    }
    parts.prerelease = probe.prerelease;
  }
  if (op.empty() && wildcard) return true;
  Comparator comparator;
  comparator.op = op.empty() ? "=" : op;
  comparator.parts = std::move(parts);
  out->push_back(std::move(comparator));
  return true;
}

int CompareCore(const SemverParts& version, const SemverParts& target) {
  if (version.major != target.major) return version.major < target.major ? -1 : 1;
  if (version.minor != target.minor) return version.minor < target.minor ? -1 : 1;
  if (version.patch != target.patch) return version.patch < target.patch ? -1 : 1;
  return 0;
}

}  // namespace

bool IsExactSemver(const std::string& text) {
  SemverParts parts;
  return ParseSemver(text, &parts);
}

bool HasPrerelease(const std::string& text) {
  SemverParts parts;
  if (!ParseSemver(text, &parts)) return false;
  return !parts.prerelease.empty();
}

int CompareSemver(const std::string& left, const std::string& right) {
  SemverParts a;
  SemverParts b;
  if (!ParseSemver(left, &a) || !ParseSemver(right, &b)) return 0;
  const int core = CompareCore(a, b);
  if (core != 0) return core;
  return ComparePrerelease(a.prerelease, b.prerelease);
}

bool IsSemverRange(const std::string& text) {
  // 原版 semver.validRange：空串合法（等价 '*'）；'||' 是并集，空白是交集。
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && std::isspace(static_cast<unsigned char>(text[begin])) != 0) ++begin;
  while (end > begin && std::isspace(static_cast<unsigned char>(text[end - 1])) != 0) --end;
  const std::string trimmed = text.substr(begin, end - begin);
  if (trimmed.empty()) return true;
  std::size_t clause_begin = 0;
  for (;;) {
    std::size_t next = trimmed.find("||", clause_begin);
    const std::string clause = next == std::string::npos
                                   ? trimmed.substr(clause_begin)
                                   : trimmed.substr(clause_begin, next - clause_begin);
    const std::size_t hyphen = clause.find(" - ");
    if (hyphen != std::string::npos) {
      const std::string low = clause.substr(0, hyphen);
      const std::string high = clause.substr(hyphen + 3);
      if (low.find_first_of(" \t") != std::string::npos ||
          high.find_first_of(" \t") != std::string::npos) {
        return false;
      }
      std::vector<Comparator> probe;
      if (!ParseComparator(low, &probe) || !ParseComparator(high, &probe)) return false;
    } else {
      std::size_t at = 0;
      while (at < clause.size()) {
        while (at < clause.size() &&
               std::isspace(static_cast<unsigned char>(clause[at])) != 0) {
          ++at;
        }
        std::size_t token_end = at;
        while (token_end < clause.size() &&
               std::isspace(static_cast<unsigned char>(clause[token_end])) == 0) {
          ++token_end;
        }
        if (token_end == at) break;
        std::vector<Comparator> probe;
        if (!ParseComparator(clause.substr(at, token_end - at), &probe)) return false;
        at = token_end;
      }
    }
    if (next == std::string::npos) break;
    clause_begin = next + 2;
  }
  return true;
}

// ---------------------------------------------------------------- 安装参数

MarketInstallTarget InstallTargetOf(const std::string& name, const Json& version) {
  MarketInstallTarget out;
  const Json* source = version.find("source");
  const std::string type = source == nullptr ? std::string() : source->get_string("type");
  if (type == "git") {
    std::string url = source->get_string("url");
    const std::string repository = EndsWith(url, ".git") ? url : url + ".git";
    out.spec = "git+" + repository + "#" + source->get_string("commit");
    const Json* path = source->find("path");
    if (path != nullptr && path->is_string()) out.spec += "&path:/" + path->as_string();
    return out;
  }
  out.spec = name + "@" + version.get_string("version");
  const Json* registry = source == nullptr ? nullptr : source->find("registry");
  if (registry != nullptr && registry->is_string()) out.registry = registry->as_string();
  return out;
}

// ---------------------------------------------------------------- 校验主体
//
// 与 index.ts 一一对应：declarations / declaration / sortKeyDeclaration /
// indexMetadata / declaredId / pluginMetadata / repository / source / engines /
// marketVersion / versions / plugin / parseMarketIndex。

namespace {

/// 原版 declarations（index.ts:82-89）：id 非空，逐项 read。
template <typename Read>
bool Declarations(const Json& value, const char* path, Read read, Json* out,
                  MarketIndexError* error) {
  if (!ObjectAt(value, path, error)) return false;
  JsonObject result;
  for (const auto& kv : value.object()) {
    if (kv.first.empty()) {
      *error = {std::string(path), "must not declare an empty id"};
      return false;
    }
    Json member;
    if (!read(kv.second, JoinPath(path, kv.first), &member, error)) return false;
    result.emplace_back(kv.first, std::move(member));
  }
  *out = Json(std::move(result));
  return true;
}

/// 原版 declaration（index.ts:91-93）：只有 title。
bool Declaration(const Json& value, const std::string& path, Json* out,
                 MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  const Json* title = value.find("title");
  const std::string title_path = path + ".title";
  if (title == nullptr) {
    *error = {title_path, "must be a string with a non-whitespace character"};
    return false;
  }
  Json title_value;
  if (!LocalizedText(*title, title_path.c_str(), &title_value, error)) return false;
  JsonObject object;
  object.emplace_back("title", std::move(title_value));
  *out = Json(std::move(object));
  return true;
}

/// 原版 sortKeyDeclaration（index.ts:95-98）：title + order。
bool SortKeyDeclaration(const Json& value, const std::string& path, Json* out,
                        MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  const Json* title = value.find("title");
  const std::string title_path = path + ".title";
  if (title == nullptr) {
    *error = {title_path, "must be a string with a non-whitespace character"};
    return false;
  }
  Json title_value;
  if (!LocalizedText(*title, title_path.c_str(), &title_value, error)) return false;
  const Json* order = value.find("order");
  const std::string order_path = path + ".order";
  if (order == nullptr || !order->is_string() ||
      (order->as_string() != "asc" && order->as_string() != "desc")) {
    *error = {order_path, "must be \"asc\" or \"desc\""};
    return false;
  }
  JsonObject object;
  object.emplace_back("title", std::move(title_value));
  object.emplace_back("order", Json(order->as_string()));
  *out = Json(std::move(object));
  return true;
}

/// 原版 indexMetadata（index.ts:100-107）：三组缺席补空记录。
bool IndexMetadata(const Json* value, const char* path, Json* out,
                   MarketIndexError* error) {
  JsonObject object;
  const char* groups[] = {"categories", "labels", "sortKeys"};
  for (const char* group : groups) {
    Json group_value(JsonObject{});
    const Json* member = value == nullptr ? nullptr : value->find(group);
    if (member != nullptr) {
      const std::string group_path = JoinPath(path, group);
      Json parsed;
      const bool is_sort_keys = std::string(group) == "sortKeys";
      const bool ok = is_sort_keys
                          ? Declarations(*member, group_path.c_str(),
                                         &SortKeyDeclaration, &parsed, error)
                          : Declarations(*member, group_path.c_str(), &Declaration,
                                         &parsed, error);
      if (!ok) return false;
      group_value = std::move(parsed);
    }
    object.emplace_back(group, std::move(group_value));
  }
  *out = Json(std::move(object));
  return true;
}

/// 原版 declaredId（index.ts:109-113）：必须是已声明的 id。
bool DeclaredId(const Json& value, const std::string& path, const Json* declared,
                std::string* out, MarketIndexError* error) {
  std::string id;
  if (!NonBlankString(value, path.c_str(), &id, error)) return false;
  if (declared == nullptr || declared->find(id) == nullptr) {
    *error = {path, "references undeclared id \"" + id + "\""};
    return false;
  }
  *out = std::move(id);
  return true;
}

/// 原版 pluginMetadata（index.ts:115-144）。
bool PluginMetadata(const Json* value, const char* path, const Json& index_metadata,
                    Json* out, MarketIndexError* error) {
  static const Json kEmptyObject(JsonObject{});
  if (value != nullptr && !value->is_object()) {
    *error = {std::string(path), "must be an object"};
    return false;
  }
  JsonObject result;
  const Json* categories = index_metadata.find("categories");
  const Json* declared_labels = index_metadata.find("labels");
  const Json* declared_sort_keys = index_metadata.find("sortKeys");

  // category：null 或缺席 => 不输出该键。
  const Json* category = value == nullptr ? nullptr : value->find("category");
  if (category != nullptr && !category->is_null()) {
    const std::string category_path = JoinPath(path, "category");
    std::string id;
    if (!DeclaredId(*category, category_path, categories, &id, error)) return false;
    result.emplace_back("category", Json(id));
  }

  // keywords：null 或缺席 => []。
  JsonArray keywords;
  const Json* keywords_value = value == nullptr ? nullptr : value->find("keywords");
  if (keywords_value != nullptr && !keywords_value->is_null()) {
    const std::string keywords_path = JoinPath(path, "keywords");
    if (!keywords_value->is_array()) {
      *error = {keywords_path, "must be an array"};
      return false;
    }
    for (std::size_t i = 0; i < keywords_value->array().size(); ++i) {
      const Json& keyword = keywords_value->array()[i];
      if (!keyword.is_string()) {
        *error = {JoinIndex(keywords_path, i), "must be a string"};
        return false;
      }
      keywords.push_back(Json(keyword.as_string()));
    }
  }

  // labels：null 或缺席 => []；必须是已声明 id 且不重复。
  JsonArray labels;
  const Json* labels_value = value == nullptr ? nullptr : value->find("labels");
  if (labels_value != nullptr && !labels_value->is_null()) {
    const std::string labels_path = JoinPath(path, "labels");
    if (!labels_value->is_array()) {
      *error = {labels_path, "must be an array"};
      return false;
    }
    std::vector<std::string> ids;
    for (std::size_t i = 0; i < labels_value->array().size(); ++i) {
      std::string id;
      if (!DeclaredId(labels_value->array()[i], JoinIndex(labels_path, i),
                      declared_labels, &id, error)) {
        return false;
      }
      ids.push_back(id);
    }
    std::vector<std::string> sorted_ids = ids;
    std::sort(sorted_ids.begin(), sorted_ids.end());
    if (std::adjacent_find(sorted_ids.begin(), sorted_ids.end()) != sorted_ids.end()) {
      *error = {labels_path, "must not repeat a label"};
      return false;
    }
    for (const std::string& id : ids) labels.push_back(Json(id));
  }

  // sortKeys：null 值被跳过（0 保留），id 必须已声明。
  JsonObject sort_keys;
  const Json* sort_keys_value = value == nullptr ? nullptr : value->find("sortKeys");
  if (sort_keys_value != nullptr && !sort_keys_value->is_null()) {
    const std::string sort_keys_path = JoinPath(path, "sortKeys");
    if (!sort_keys_value->is_object()) {
      *error = {sort_keys_path, "must be an object"};
      return false;
    }
    for (const auto& kv : sort_keys_value->object()) {
      const std::string member_path = JoinPath(sort_keys_path.c_str(), kv.first);
      if (declared_sort_keys == nullptr || declared_sort_keys->find(kv.first) == nullptr) {
        *error = {member_path, "references undeclared id \"" + kv.first + "\""};
        return false;
      }
      if (kv.second.is_null()) continue;
      if (!kv.second.is_number() || !std::isfinite(kv.second.as_double())) {
        *error = {member_path, "must be a finite number"};
        return false;
      }
      sort_keys.emplace_back(kv.first, Json(kv.second.as_double()));
    }
  }

  result.emplace_back("keywords", Json(std::move(keywords)));
  result.emplace_back("labels", Json(std::move(labels)));
  result.emplace_back("sortKeys", Json(std::move(sort_keys)));
  *out = Json(std::move(result));
  return true;
}

/// 原版 repository（index.ts:187-192）。
bool Repository(const Json& value, const std::string& path, Json* out,
                MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  const Json* url = value.find("url");
  const std::string url_path = path + ".url";
  if (url == nullptr) {
    *error = {url_path, "must be a string with a non-whitespace character"};
    return false;
  }
  ParsedUrl parsed;
  if (!HttpUrl(*url, url_path.c_str(), {"https:", "http:"}, &parsed, error)) return false;
  JsonObject object;
  object.emplace_back("url", Json(parsed.href));
  const Json* directory = value.find("directory");
  if (directory != nullptr) {
    const std::string directory_path = path + ".directory";
    std::string text;
    if (!PackagePath(*directory, directory_path.c_str(), &text, error)) return false;
    object.emplace_back("directory", Json(text));
  }
  *out = Json(std::move(object));
  return true;
}

/// 原版 source（index.ts:194-209）：npm | git。
bool Source(const Json& value, const std::string& path, Json* out,
            MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  const std::string type = value.get_string("type");
  JsonObject object;
  if (type == "npm") {
    object.emplace_back("type", Json(std::string("npm")));
    const Json* registry = value.find("registry");
    if (registry != nullptr) {
      const std::string registry_path = path + ".registry";
      ParsedUrl parsed;
      if (!HttpUrl(*registry, registry_path.c_str(), {"https:", "http:"}, &parsed,
                   error)) {
        return false;
      }
      object.emplace_back("registry", Json(parsed.href));
    }
  } else if (type == "git") {
    const Json* commit = value.find("commit");
    const std::string commit_path = path + ".commit";
    if (commit == nullptr) {
      *error = {commit_path, "must be a string with a non-whitespace character"};
      return false;
    }
    std::string commit_text;
    if (!NonBlankString(*commit, commit_path.c_str(), &commit_text, error)) return false;
    if (!IsLowerHexSha(commit_text)) {
      *error = {commit_path, "must be a lowercase 40-hex-digit commit SHA"};
      return false;
    }
    const Json* url = value.find("url");
    const std::string url_path = path + ".url";
    if (url == nullptr) {
      *error = {url_path, "must be a string with a non-whitespace character"};
      return false;
    }
    std::string url_text;
    if (!GitUrl(*url, url_path.c_str(), &url_text, error)) return false;
    object.emplace_back("type", Json(std::string("git")));
    object.emplace_back("url", Json(url_text));
    object.emplace_back("commit", Json(commit_text));
    const Json* package_dir = value.find("path");
    if (package_dir != nullptr) {
      const std::string package_path = path + ".path";
      std::string text;
      if (!PackagePath(*package_dir, package_path.c_str(), &text, error)) return false;
      object.emplace_back("path", Json(text));
    }
  } else {
    *error = {path + ".type", "must be \"npm\" or \"git\""};
    return false;
  }
  *out = Json(std::move(object));
  return true;
}

/// 原版 engines（index.ts:211-220）：只有可选的 dsh 范围。
bool Engines(const Json& value, const std::string& path, Json* out,
             MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  JsonObject object;
  const Json* dsh = value.find("dsh");
  if (dsh != nullptr) {
    const std::string dsh_path = path + ".dsh";
    std::string range;
    if (!NonBlankString(*dsh, dsh_path.c_str(), &range, error)) return false;
    if (range.rfind("workspace:", 0) == 0) {
      *error = {dsh_path, "must not be a workspace: range"};
      return false;
    }
    if (!IsSemverRange(range)) {
      *error = {dsh_path, "must be a SemVer range"};
      return false;
    }
    object.emplace_back("dsh", Json(range));
  }
  *out = Json(std::move(object));
  return true;
}

/// 原版 marketVersion（index.ts:243-256）。
bool MarketVersionEntry(const Json& value, const std::string& path, Json* out,
                        MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  const Json* version = value.find("version");
  const std::string version_path = path + ".version";
  if (version == nullptr) {
    *error = {version_path, "must be a string with a non-whitespace character"};
    return false;
  }
  std::string version_text;
  if (!NonBlankString(*version, version_path.c_str(), &version_text, error)) return false;
  if (!IsExactSemver(version_text)) {
    *error = {version_path, "must be an exact SemVer version"};
    return false;
  }
  const Json* timestamp = value.find("publishTimestamp");
  const std::string timestamp_path = path + ".publishTimestamp";
  if (timestamp == nullptr || !timestamp->is_number() ||
      !std::isfinite(timestamp->as_double()) ||
      timestamp->as_double() != std::floor(timestamp->as_double()) ||
      timestamp->as_double() < 0 || timestamp->as_double() >= kMaxPublishTimestamp) {
    *error = {timestamp_path, "must be an integer number of Unix seconds in [0, 10^11)"};
    return false;
  }
  JsonObject object;
  object.emplace_back("version", Json(version_text));
  object.emplace_back("publishTimestamp", Json(timestamp->as_double()));
  const Json* source = value.find("source");
  const std::string source_path = path + ".source";
  if (source == nullptr) {
    *error = {source_path, "must be an object"};
    return false;
  }
  Json source_value;
  if (!Source(*source, source_path, &source_value, error)) return false;
  object.emplace_back("source", std::move(source_value));
  Json engines_value(JsonObject{});
  const Json* engines = value.find("engines");
  if (engines != nullptr) {
    const std::string engines_path = path + ".engines";
    if (!Engines(*engines, engines_path, &engines_value, error)) return false;
  }
  object.emplace_back("engines", std::move(engines_value));
  *out = Json(std::move(object));
  return true;
}

/// 原版 versions（index.ts:258-269）：非空、唯一、按 SemVer 降序。
bool Versions(const Json& value, const std::string& path, Json* out,
              MarketIndexError* error) {
  if (!value.is_array() || value.array().empty()) {
    *error = {path, "must be a non-empty array"};
    return false;
  }
  std::vector<Json> parsed;
  for (std::size_t i = 0; i < value.array().size(); ++i) {
    const std::string at = JoinIndex(path, i);
    Json entry;
    if (!MarketVersionEntry(value.array()[i], at, &entry, error)) return false;
    const std::string version = entry.get_string("version");
    for (const Json& existing : parsed) {
      if (existing.get_string("version") == version) {
        *error = {at + ".version", "duplicates " + version};
        return false;
      }
    }
    parsed.push_back(std::move(entry));
  }
  std::sort(parsed.begin(), parsed.end(), [](const Json& left, const Json& right) {
    return CompareSemver(left.get_string("version"), right.get_string("version")) > 0;
  });
  JsonArray result;
  result.reserve(parsed.size());
  for (Json& entry : parsed) result.push_back(std::move(entry));
  *out = Json(std::move(result));
  return true;
}

/// 原版 plugin（index.ts:271-292）。
bool PluginEntry(const Json& value, const std::string& path,
                 const Json& index_metadata, const ParsedUrl& index_url, Json* out,
                 MarketIndexError* error) {
  if (!ObjectAt(value, path.c_str(), error)) return false;
  const Json* name_value = value.find("name");
  const std::string name_path = path + ".name";
  if (name_value == nullptr) {
    *error = {name_path, "must be a string with a non-whitespace character"};
    return false;
  }
  std::string name;
  if (!NonBlankString(*name_value, name_path.c_str(), &name, error)) return false;
  if (!IsPackageName(name)) {
    *error = {name_path, "must be a valid npm package name"};
    return false;
  }
  JsonObject object;
  object.emplace_back("name", Json(name));
  const Json* title = value.find("title");
  if (title != nullptr) {
    const std::string title_path = path + ".title";
    Json title_value;
    if (!LocalizedText(*title, title_path.c_str(), &title_value, error)) return false;
    object.emplace_back("title", std::move(title_value));
  }
  const Json* description = value.find("description");
  if (description != nullptr) {
    const std::string description_path = path + ".description";
    Json description_value;
    if (!LocalizedText(*description, description_path.c_str(), &description_value,
                       error)) {
      return false;
    }
    object.emplace_back("description", std::move(description_value));
  }
  const Json* icon = value.find("icon");
  if (icon != nullptr) {
    const std::string icon_path = path + ".icon";
    std::string icon_value;
    if (!Icon(*icon, icon_path.c_str(), index_url, &icon_value, error)) return false;
    object.emplace_back("icon", Json(icon_value));
  }
  const Json* author = value.find("author");
  if (author != nullptr) {
    const std::string author_path = path + ".author";
    std::string author_value;
    if (!NonBlankString(*author, author_path.c_str(), &author_value, error)) return false;
    object.emplace_back("author", Json(author_value));
  }
  const Json* homepage = value.find("homepage");
  if (homepage != nullptr) {
    const std::string homepage_path = path + ".homepage";
    std::string homepage_value;
    if (!HomepageUrl(*homepage, homepage_path.c_str(), &homepage_value, error)) {
      return false;
    }
    object.emplace_back("homepage", Json(homepage_value));
  }
  const Json* repository = value.find("repository");
  if (repository != nullptr) {
    const std::string repository_path = path + ".repository";
    Json repository_value;
    if (!Repository(*repository, repository_path, &repository_value, error)) return false;
    object.emplace_back("repository", std::move(repository_value));
  }
  // metadata：原版 value === undefined || value === null ? {} : objectAt(...)
  Json metadata_value;
  const Json* metadata = value.find("metadata");
  const std::string metadata_path = path + ".metadata";
  const Json* metadata_input = (metadata != nullptr && !metadata->is_null()) ? metadata
                                                                             : nullptr;
  if (!PluginMetadata(metadata_input, metadata_path.c_str(), index_metadata,
                      &metadata_value, error)) {
    return false;
  }
  object.emplace_back("metadata", std::move(metadata_value));
  const Json* versions = value.find("versions");
  const std::string versions_path = path + ".versions";
  if (versions == nullptr) {
    *error = {versions_path, "must be a non-empty array"};
    return false;
  }
  Json versions_value;
  if (!Versions(*versions, versions_path, &versions_value, error)) return false;
  object.emplace_back("versions", std::move(versions_value));
  *out = Json(std::move(object));
  return true;
}

}  // namespace

MarketIndexParseResult ParseMarketIndex(const Json& value,
                                        const std::string& index_url) {
  MarketIndexParseResult result;
  ParsedUrl base = ParseAbsoluteUrl(index_url);
  if (!base.ok) {
    result.error = {"$", "index URL \"" + index_url + "\" must be an absolute URL"};
    return result;
  }
  if (!ObjectAt(value, "$", &result.error)) return result;
  const Json* format = value.find("format");
  if (format == nullptr || !format->is_number() || format->as_double() != 1) {
    result.error = {"$.format", "must be 1"};
    return result;
  }
  Json metadata_value;
  const Json* metadata = value.find("metadata");
  if (!IndexMetadata(metadata, "$.metadata", &metadata_value, &result.error)) {
    return result;
  }
  const Json* plugins = value.find("plugins");
  if (plugins == nullptr || !plugins->is_array()) {
    result.error = {"$.plugins", "must be an array"};
    return result;
  }
  JsonArray plugin_values;
  for (std::size_t i = 0; i < plugins->array().size(); ++i) {
    const std::string at = JoinIndex("$.plugins", i);
    Json plugin_value;
    if (!PluginEntry(plugins->array()[i], at, metadata_value, base, &plugin_value,
                     &result.error)) {
      return result;
    }
    const std::string name = plugin_value.get_string("name");
    for (const Json& existing : plugin_values) {
      if (existing.get_string("name") == name) {
        result.error = {at + ".name", "duplicates " + name};
        return result;
      }
    }
    plugin_values.push_back(std::move(plugin_value));
  }
  const Json* title = value.find("title");
  if (title == nullptr) {
    result.error = {"$.title", "must be a string with a non-whitespace character"};
    return result;
  }
  Json title_value;
  if (!LocalizedText(*title, "$.title", &title_value, &result.error)) return result;

  JsonObject index;
  index.emplace_back("format", Json(static_cast<double>(1)));
  index.emplace_back("title", std::move(title_value));
  const Json* description = value.find("description");
  if (description != nullptr) {
    Json description_value;
    if (!LocalizedText(*description, "$.description", &description_value,
                       &result.error)) {
      return result;
    }
    index.emplace_back("description", std::move(description_value));
  }
  index.emplace_back("metadata", std::move(metadata_value));
  index.emplace_back("plugins", Json(std::move(plugin_values)));
  result.ok = true;
  result.index = Json(std::move(index));
  return result;
}

}  // namespace dsh::recommend
