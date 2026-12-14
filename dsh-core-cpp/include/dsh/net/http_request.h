// SPDX-License-Identifier: Apache-2.0
// include/dsh/net/http_request.h —— 出站 HTTP/1.1 一元请求（插件 fetch 的收发内核）。
//
// 来源：本文件与 http_request.cc 是从 src/tools/image_gen.cc 的收发代码「抄」出来的
// （端点 URL 解析、Content-Length / chunked 收尾、墙钟超时）。image_gen 暂未切换，
// 后续可切：两边的报文风格一致（手写 HTTP/1.1、Connection: close、按 Content-Length
// 或 chunked 收尾），切换不会改变生图对上游的行为，但需要单独一轮验证。
//
// 与 image_gen 那一段的差别（本模块是通用客户端，不是生图专用）：
//   * 支持任意方法（GET/POST/PUT/DELETE/HEAD…），请求体可选；
//   * 支持任意请求头（调用方给什么就发什么，自己只补 Host/Content-Length/
//     Connection/Accept/User-Agent 这几条）；
//   * 支持跟随最多 5 次重定向（301/302/303 换成 GET，307/308 保留方法与请求体），
//     并把最终 URL 回给调用方（fetch 语义里的 res.url）；
//   * 响应体有上限，超限**截断并标记**（truncated=true），而不是像生图那样直接报错；
//   * 超时用「看门狗线程 + Close()」兜住：net 的 ReadSome 内部 poll 超时会自己重试，
//     所以没有外部手段就可能在一条死连接上无限等待。
#pragma once

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/status.h"

namespace dsh::net {

/// 一次请求的参数。
struct HttpRequestOptions {
  /// 完整 URL（http:// 或 https://）。file:// / ftp:// 等一律拒绝。
  std::string url;
  /// 方法名，大小写不敏感；空串按 GET。
  std::string method = "GET";
  /// 额外请求头（名原样发出；Host/Content-Length/Connection 由本模块自己写）。
  std::vector<std::pair<std::string, std::string>> headers;
  /// 请求体（GET/HEAD 之外的方法才发；空串表示无体）。
  std::string body;
  /// 整轮（连接 + 读响应 + 全部重定向）的墙钟上限；<=0 用 60000。内部裁到 120000。
  int timeout_ms = 60000;
  /// 响应体字节上限；<=0 用 8 MiB。内部裁到 8 MiB（超过截断并置 truncated）。
  int max_response_bytes = 8 * 1024 * 1024;
};

/// 一次请求的结果。
struct HttpResponseData {
  /// HTTP 状态码（0 表示没拿到状态行）。
  int status = 0;
  /// 响应头（名统一小写，取值去首尾空白）。
  std::vector<std::pair<std::string, std::string>> headers;
  /// 响应体（已按 Content-Length / chunked 归一化，且不超过上限）。
  std::string body;
  /// 响应体因超过 max_response_bytes 被截断。
  bool truncated = false;
  /// 跟随重定向后的最终 URL（没有重定向时就是入参 URL）。
  std::string final_url;

  /// 按名字取头（大小写不敏感）；没有返回空串。
  std::string Header(const std::string& name) const;
};

/// 发一次请求（含重定向跟随）。
///
/// @param options 请求参数。
/// @param out 连接级成功时写入状态码、头、正文；HTTP 4xx/5xx 也算成功（调用方按
///        status 判断），只有「协议不支持 / 连不上 / 写失败 / 读失败 / 超时 /
///        响应头坏了 / 重定向过多」才返回非 ok。
/// @param error_out 失败时写入一句人读的说明（可以给 nullptr）。
/// @returns 见上。
Status HttpRequest(const HttpRequestOptions& options, HttpResponseData* out,
                   std::string* error_out);

}  // namespace dsh::net
