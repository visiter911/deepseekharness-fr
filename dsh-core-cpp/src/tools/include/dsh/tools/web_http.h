// SPDX-License-Identifier: Apache-2.0
// src/tools/include/dsh/tools/web_http.h —— web 工具专用的出站 HTTP/1.1 一元客户端。
//
// 为什么单独一份而不复用 src/net/http_request.cc：
//   * 同名模块的 HttpRequest 会**无条件**跟随最多 5 次重定向；原版本地抓取
//     （dsh-web-fetch-http/src/provider.ts:71-105）**只跟随同源重定向**，跨源必须报
//     WEB_REDIRECT_BLOCKED；DeepSeek Search/Fetch API 的传输层则是 redirect:'error'
//     （dsh-web-deepseek-api/src/transport.ts:194-206），一个 3xx 都不想跟。
//     重定向策略是这两个调用方的可观察行为，不能塞进一个固定策略的公共函数。
//   * src/net 不在本任务的写入范围内（只允许 src/tools/ 与 settings/endpoints.cc）。
// 实现风格与 src/tools/image_gen.cc 的 IssueRequest 一致（手写 HTTP/1.1、
// Connection: close、按 Content-Length 或 chunked 收尾、墙钟超时在每次 ReadSome
// 返回后检查），因此链路是设备上已经验证过的那一条。
#pragma once

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/status.h"

namespace dsh::tools {

/// 一次出站请求。
struct WebHttpRequest {
  std::string url;                                       ///< 完整 URL（http/https）
  std::string method = "GET";                             ///< 方法名，大小写不敏感
  std::vector<std::pair<std::string, std::string>> headers;  ///< 额外请求头
  std::string body;                                       ///< 请求体（GET 之外才发）
  int timeout_ms = 30000;                                 ///< 整轮墙钟上限
  std::size_t max_response_bytes = 5u * 1024u * 1024u;    ///< 响应体字节上限
  int max_redirects = 0;                                  ///< 0 = 不跟随任何重定向
  /// true 时只跟随同源重定向（scheme+host+port 全等），否则跟随任意重定向。
  bool same_origin_redirects_only = true;
};

/// 一次出站响应。
struct WebHttpResponse {
  int status = 0;                                            ///< 0 表示没读到状态行
  std::vector<std::pair<std::string, std::string>> headers;  ///< 头名小写、值去首尾空白
  std::string body;                                          ///< 已按 Content-Length/chunked 归一
  bool truncated = false;                                    ///< 响应体超过上限被截断
  std::string final_url;                                     ///< 跟随重定向后的最终 URL

  /// 按名字取头（大小写不敏感）；没有返回空串。
  std::string Header(const std::string& name) const;
};

/// 失败分类（给调用方把不同失败映射成原版的错误文案用）。
enum class WebHttpFailure {
  kNone,
  kInvalidUrl,      ///< 非法 URL / 协议 / 带凭据
  kTooLarge,        ///< Content-Length 声明超过上限
  kBlockedRedirect, ///< 重定向不可跟随（跨源或无 Location）
  kTimeout,         ///< 墙钟超时
  kNetwork,         ///< 连不上 / 写失败 / 读失败
  kParse,           ///< 响应头不完整或 chunked 格式错误
};

/// 一次请求（含按配置的重定向跟随）。
///
/// @param request 请求参数。
/// @param out 连接级成功时写入状态码、头、正文、truncated、final_url。
/// @param failure 失败时写入分类（可为 nullptr）。
/// @returns 只有协议/网络/超时/上限/重定向这类失败才非 ok；HTTP 4xx/5xx 算成功，
///          由调用方按 status 解释（与原版一致：非 2xx 是结果不是异常）。
Status WebHttpDo(const WebHttpRequest& request, WebHttpResponse* out,
                 WebHttpFailure* failure);

/// 按 Content-Type 的 charset 把响应字节解成 UTF-8。
///
/// 原版走 TextDecoder（dsh-web-fetch-http/src/policy.ts:107-115）：声明了 charset 就按
/// 声明解，未声明按 UTF-8；声明不认识的 charset 报 WEB_UNSUPPORTED_CONTENT_TYPE。
/// 本实现支持 utf-8 / us-ascii / iso-8859-1(latin1) / windows-1252 / utf-16le / utf-16be；
/// 其它声明返回 false（调用方报 unsupported charset）。
/// @param bytes 原始响应字节。
/// @param charset 已小写化的 charset 名（空串表示未声明）。
/// @param out UTF-8 文本。
/// @returns charset 是否受支持。
bool DecodeBodyToUtf8(const std::string& bytes, const std::string& charset, std::string* out);

}  // namespace dsh::tools
