// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/image_gen.h —— 原生生图工具（等价桌面插件 dsh-image-gen 的纯文字出图路径）。
//
// 为什么在内核里做：桌面插件 inject:['tools'] 调 ctx.tools.register，而手机插件宿主
// 没有 tools 服务；它还依赖 node:fs/os/crypto 与 fetch/FormData/Buffer，手机宿主只
// 暴露 node:path / node:url 两个 shim，且宿主不支持 async handler。所以生图必须由
// 内核原生实现，端点走设置层（settings 的 image namespace，用户可改）。
//
// 契约（与桌面插件同名同义，模型不必重新学）：
//   args: prompt(required string) / size(string) / n(integer 1..4)
//         output_format(png|webp|jpeg|gif)
//         frame_count(integer 2..16) / frame_duration_ms(integer >=20)   // 仅 gif
//         images(string[] 本地绝对路径, 1..16) / mask(string 本地 PNG 路径) // 图生图
//   成功：纯文本，每张一行「绝对路径 + 字节数」
//   失败：纯文本「生图失败：…」（绝不抛异常、绝不写非 ok 的 Status）
//
// 两条路径（官方 Images API，2027-01）：
//   * **纯文字**（images 为空）-> `POST {base}/images/generations`，JSON body：
//     model/prompt/n/size/response_format=b64_json，**output_format（给了才发）**，
//     gif 时另加 frame_count/frame_duration_ms。
//     response_format=b64_json 是既有行为，保持不变（未给 output_format 时 body 逐字不变）。
//     output_format 必须发：服务端默认产物是 png，而落盘扩展名由 args 的格式决定 ——
//     不发的话 output_format=webp/jpeg/gif 会「扩展名说 gif、内容却是 png」，GIF 等于
//     没生效。
//   * **图生图**（images 非空）-> `POST {base}/images/edits`，Content-Type: application/json。
//     body：model/prompt/n/size/output_format（给了才发）/images:[{image_url}]/mask{image_url}/
//     gif 的 frame 参数。每个 image_url 是 `data:<mime>;base64,<...>`。
//     **不发 response_format**：官方 edits 文档里没有这个字段（发了属于未定义字段，
//     有的网关会直接 400）。edits 响应仍然是 data[].b64_json。
//
// GIF：output_format=gif 才允许 frame_count(2..16) / frame_duration_ms(>=20)；未给就走服务端
// 默认（9 帧 / 200ms）。给了 frame 参数却不是 gif -> 明确报错。gif + mask -> 报错（官方
// GIF 不支持 mask；图生图场景的文案会提示改用 png/webp/jpeg）。GIF 也不支持
// output_compression，本工具不发该字段。
//
// n：**沿用 generations 的 1..4**（Run 里夹取），不采用官方 edits 的 1..10。刻意收窄是
// 为了让两条路径的 n 语义一致 —— 模型不需要记得「纯文字最多 4、图生图最多 10」这种
// 由端点决定的差异；真要放开 edits 到 10，改 Run 的夹取上限与这里一句话即可。
//
// **信任边界（重要）**：images / mask 是**模型给的本地路径**，本工具只做三项校验 ——
// 存在且是普通文件、大小上限、扩展名支持。它**不嗅探文件头**（把 .png 改名的 .jpg 会
// 按 png 发出去）、**不做工作区白名单/目录限制**。这与「模型本来就能用文件工具读任意
// 可读路径」是同一级信任模型，多挡一层只会误伤（用户的图库/相册往往在工作区之外）。
// 因此加目录白名单是不做的 —— 真要收紧，正确的位置是文件工具的路径策略，而不是这里。
//
// 为什么把校验与请求构造放在公开命名空间：`ImageGenTool::Run` 里那两段逻辑必须有回归覆盖，
// 但 Run 会真的发 HTTP；把 `PrepareImageGenRequest`（纯函数：校验 + 拼 body）抽出来，
// 测试可以直接断言请求形状，生产代码调的是**同一个**函数，不存在两份逻辑。
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/tools/fs_tools.h"

namespace dsh::tools {

/// 一张已落盘的图（成功返回里的 meta.files 元素）。
struct ImageGenFile {
  std::string path;      ///< 绝对路径
  std::int64_t bytes = 0;
};

/// images / mask 里的一张本地参考图（路径 + 由扩展名推断出的 mime）。
struct ImageGenInputFile {
  std::string path;   ///< 用户给的路径（原样，未规范化）
  std::string mime;   ///< image/png | image/jpeg | image/webp | image/gif
};

/// 一次生图请求的**完整形状**（`PrepareImageGenRequest` 的产物，纯数据）。
///
/// 有了它，`Run` 只需要「按 kind 选 target 头、发 HTTP、解析 data[]」，而测试可以
/// 直接把这份数据拿去断言，不必真的发请求。
struct ImageGenRequest {
  /// 打到哪个端点：`/images/generations`（纯文字）或 `/images/edits`（图生图）。
  enum class Kind { kGenerations, kEdits };
  Kind kind = Kind::kGenerations;
  /// 相对端点基址的路径片段，如 "/images/generations"。
  std::string path;
  /// 请求体（已 dump 成 JSON 文本，可直接当 HTTP body 发）。
  std::string body;
  /// 落盘用的扩展名（png/webp/jpg/gif）。
  std::string ext;
  /// 图生图专用的结构化字段（body 里也已包含；这里留一份便于断言/调试）。
  std::vector<ImageGenInputFile> images;
  bool has_mask = false;
  /// 实际发出去的 output_format（空串 = 没发）。
  std::string output_format;
};

/// 从 args 校验并构造一次请求（**纯函数**，不碰文件系统以外的任何 IO，不发网络）。
///
/// 会读取 images / mask 指向的本地文件并做 base64；其余都是纯计算。
/// @param args        模型给的入参（见文件头契约）。
/// @param final_model 已解析的模型 id（args 无此字段，由设置层决定）。
/// @param final_size  已解析的尺寸（args.size > 设置项 > 默认，Run 负责这个优先级）。
/// @param n           已夹好的张数。
/// @param out         输出请求。
/// @param error       失败时填「生图失败：…」文本（不含这 5 个字的调用方不要再拼）。
/// @returns true = 成功；false = 已填 error，调用方直接把它当结果文本返回。
bool PrepareImageGenRequest(const Json& args, const std::string& final_model,
                            const std::string& final_size, std::int64_t n,
                            ImageGenRequest* out, std::string* error);

/// 生图工具。构造参数全部来自设置层 image namespace（见 settings/endpoints.cc）。
///
/// 无网络状态、无线程，Run() 是纯同步的一次 HTTP 往返；调用方（engine 的
/// cb.call_tool）可以放心在模型线程上直接调用。
class ImageGenTool final {
 public:
  /// @param base_url  端点基址，如 https://api.example.com/v1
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
