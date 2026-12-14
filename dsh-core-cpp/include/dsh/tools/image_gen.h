// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/image_gen.h —— 原生生图工具（等价桌面插件 dsh-image-gen 的纯文字出图路径）。
//
// 为什么在内核里做：桌面插件 inject:['tools'] 调 ctx.tools.register，而手机插件宿主
// 没有 tools 服务；它还依赖 node:fs/os/crypto 与 fetch/FormData/Buffer，手机宿主只
// 暴露 node:path / node:url 两个 shim，且宿主不支持 async handler。所以生图必须由
// 内核原生实现，端点走设置层（settings 的 image namespace，用户可改）。
//
// 契约（与桌面插件同名同义，模型不必重新学）：
//   args: prompt(required string) / size(string) / n(integer 1..4) / output_format(png|webp|jpeg)
//   成功：纯文本，每张一行「绝对路径 + 字节数」
//   失败：纯文本「生图失败：…」（绝不抛异常、绝不写非 ok 的 Status）
#pragma once

#include <cstdint>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/tools/fs_tools.h"

namespace dsh::tools {

/// 一张已落盘的图（成功返回里的 meta.files 元素）。
struct ImageGenFile {
  std::string path;      ///< 绝对路径
  std::int64_t bytes = 0;
};

/// 生图工具。构造参数全部来自设置层 image namespace（见 settings/endpoints.cc）。
///
/// 无网络状态、无线程，Run() 是纯同步的一次 HTTP 往返；调用方（engine 的
/// cb.call_tool）可以放心在模型线程上直接调用。
class ImageGenTool final {
 public:
  /// @param base_url  端点基址，如 http://192.168.1.114:18950/out/quna-image/v1
  ///                  （结尾的 / 会被去掉，内核自己拼 /images/generations）。
  /// @param model     模型 id，空串用内置默认 gpt-image-2.6-sunburst。
  /// @param api_key   可空；空则不发送 Authorization 头。
  /// @param size      默认尺寸（args 里的 size 优先），空串用 1024x1024。
  /// @param out_dir   落盘目录；空串表示调用方没给（本类按空目录报错，解析成
  ///                  <home>/dsh-images 由 engine 负责）。
  /// @param timeout_ms 整个请求（连接 + 发 + 收 + 下载）的墙钟上限，<=0 用 180000。
  ImageGenTool(std::string base_url, std::string model, std::string api_key,
               std::string size, std::string out_dir, int timeout_ms);

  /// 执行一次生图。
  /// @param args 见文件头契约；字段类型不符时按「生图失败：…」文本返回。
  /// @returns ok=true 表示至少落盘一张；text 是给模型看的纯文本（成功/失败都填）。
  ToolResult Run(const Json& args);

  const std::string& base_url() const noexcept { return base_url_; }
  const std::string& out_dir() const noexcept { return out_dir_; }

 private:
  std::string base_url_;
  std::string model_;
  std::string api_key_;
  std::string size_;
  std::string out_dir_;
  int timeout_ms_ = 180000;
};

}  // namespace dsh::tools
