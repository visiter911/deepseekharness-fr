// SPDX-License-Identifier: Apache-2.0
// src/recommend/include/dsh/recommend/market_index.h —— 插件市场索引 format 1 的校验器。
//
// 原版出处（逐字段照抄，不增不减）：
//   @deepseek-ai/dsh-plugin-market-index/src/types.ts:1-111  （数据结构）
//   @deepseek-ai/dsh-plugin-market-index/src/index.ts:1-334  （校验规则与错误）
//   @deepseek-ai/dsh-plugin-market/src/index-url.ts:1-26    （index URL 规范化）
//
// 为什么这个模块值得原样搬：原版这一层是**纯离线**的 JSON 校验 + 相对图标解析 +
// 安装参数拼装，不碰任何公司服务端。手机内核要读「用户自己填的索引 URL」就必须
// 有同一套校验，否则同一个索引在桌面读得进、在手机读不进（或反过来把非法索引
// 当成合法，给 UI 喂错形状）。这里做的事与原版完全同构：
//   * 校验失败 -> MarketIndexError{path, reason}，path 是 JSON 路径；
//   * format 未定义的成员**丢弃**（原版 index.ts:295 原文：Members the format
//     does not define are ignored and dropped）；
//   * 缺席的 metadata 组补成空记录；null 的插件 metadata 字段按缺席处理；
//   * 每个插件的 versions 按 SemVer 优先级降序排好。
//
// 与原版的**唯一**差别（详见 README 的偏离清单）：SemVer 范围校验实现的是
// node-semver validRange 的**子集**（原版直接 import npm 的 semver 包）。
// 子集覆盖「精确版本 / x 范围 / ~ / ^ / > >= < <= = / 连字符范围 / || / * /
// 空串」，不认识的构造一律按原版同一句 must be a SemVer range 拒绝。
#pragma once

#include <cstddef>
#include <string>

#include "dsh/core/json.h"

namespace dsh::recommend {

/// 原版 MAX_INLINE_ICON_BYTES（index.ts:42）：内联 data: 图标的解码后字节上限。
inline constexpr std::size_t kMaxInlineIconBytes = 32 * 1024;

/// 原版 index.ts:43 的 MAX_PUBLISH_TIMESTAMP：publishTimestamp 上界（不含）。
inline constexpr double kMaxPublishTimestamp = 1e11;

/// 原版 MarketIndexError（index.ts:17-26）：JSON 路径 + 违反的规则。
struct MarketIndexError {
  std::string path;
  std::string reason;
};

/// 一次解析的结果。失败时 index 为空、error 有效。
struct MarketIndexParseResult {
  bool ok = false;
  /// 校验后的 format-1 索引（键序：format, title, description?, metadata, plugins）。
  Json index;
  MarketIndexError error;
};

/// 校验一份已解析的 format-1 索引（原版 parseMarketIndex，index.ts:303-320）。
/// @param value     已解析的 JSON 文档。
/// @param index_url 索引被读取的绝对 URL；相对图标引用按它解析。
/// @returns 失败时 error.path 形如 $.plugins[0].versions[1].version。
MarketIndexParseResult ParseMarketIndex(const Json& value,
                                        const std::string& index_url);

/// 原版 normalizeIndexUrl（index-url.ts:11-25）的拒绝原因；wire 上落在
/// plugin-market/invalid-index-url 的 details.reason 里，取值逐字照抄。
enum class IndexUrlReason {
  kNone,
  kNotAbsolute,           ///< not-absolute
  kScheme,                ///< scheme
  kCredentialsOrFragment, ///< credentials-or-fragment
};

/// 原版 details.reason 的字符串值（IndexUrlReasonName）。
const char* IndexUrlReasonName(IndexUrlReason reason);

/// 规范化结果。
struct NormalizedIndexUrl {
  bool ok = false;
  /// 规范化后的 URL（原版 url.href）。
  std::string url;
  IndexUrlReason reason = IndexUrlReason::kNone;
  /// 人读说明（原版 RemoteError.message 的口径）。
  std::string message;
};

/// 校验并规范化一个索引源 URL（原版 normalizeIndexUrl）。
/// 规则逐条照抄 index-url.ts：先 trim，必须能解析成绝对 URL，协议只能是
/// http/https，且不得带凭据或 fragment（**query 允许** —— 原版只拒 fragment）。
NormalizedIndexUrl NormalizeIndexUrl(const std::string& text);

/// 一个 http(s) URL 的解析结果（只保留本模块要判的字段）。
struct ParsedUrl {
  bool ok = false;
  std::string scheme;    ///< https / http（不含冒号）
  std::string host;      ///< 主机名（已转小写）
  std::string port;      ///< 显式非默认端口；空表示默认端口
  std::string path;      ///< 路径（引用已展开，以 / 开头）
  std::string query;     ///< 含前导问号；无则空
  std::string fragment;  ///< 含前导井号；无则空
  std::string href;      ///< 原版 URL.href 的等价物
  bool username = false; ///< 原版 url.username 非空
  bool password = false; ///< 原版 url.password 非空

  /// @returns scheme://host[:port]（原版 URL.origin；非 http(s) 时为 null）。
  std::string origin() const;
};

/// 解析一个绝对 URL（原版 new URL(text) 的等价物；只认 http/https）。
ParsedUrl ParseAbsoluteUrl(const std::string& text);

/// 以 base 为基准解析一个引用（原版 new URL(text, base) 的等价物）。
/// @returns ok=false 表示解析失败（原版此处抛 TypeError）。
ParsedUrl ResolveUrl(const std::string& text, const ParsedUrl& base);

/// 原版 MarketInstallTarget（types.ts:105-111）。
struct MarketInstallTarget {
  /// pnpm add 接受的安装 spec：npm 是 name@version；git 是
  /// git+<url>.git#<commit>[&path:/<dir>]。
  std::string spec;
  /// 显式 registry；空表示用安装端配置的 registry。
  std::string registry;
};

/// 拼装一个版本的安装参数（原版 marketInstallTarget，index.ts:329-334）。
MarketInstallTarget InstallTargetOf(const std::string& name,
                                    const Json& version);

/// SemVer 2.0.0 精确版本语法（原版 SEMVER，index.ts:31-36）。
bool IsExactSemver(const std::string& text);

/// SemVer 2.0.0 优先级比较（-1 / 0 / 1；build 元数据不参与比较）。
/// @returns 任一不是精确版本时返回 0。
int CompareSemver(const std::string& left, const std::string& right);

/// node-semver validRange 的子集判定（原版 engines.dsh 用它校验，index.ts:216）。
bool IsSemverRange(const std::string& text);

/// @returns 该版本是否带 prerelease 段（原版 semver.prerelease(...) !== null）。
bool HasPrerelease(const std::string& text);

}  // namespace dsh::recommend
