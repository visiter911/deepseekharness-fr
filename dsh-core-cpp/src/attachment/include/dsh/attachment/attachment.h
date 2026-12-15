// SPDX-License-Identifier: Apache-2.0
// src/attachment/include/dsh/attachment/attachment.h —— 图片/文件附件的数据通道。
//
// 本模块是本内核「附件」能力的唯一住处，逐条照抄原版三处实现（只读 src/*.ts，
// 不照搬 lib/）：
//
//   * @deepseek-ai/dsh-attachment/src/types.ts:11-32  ImageAttachmentRef
//       {attachmentId, mediaType, bytes, width, height, name?, originalDimensions?}
//     :39-46 FileAttachmentRef {attachmentId, name, bytes}
//   * @deepseek-ai/dsh-attachment-local/src/store.ts   图片落盘（内容寻址）
//       :22       ID_PATTERN = /^sha256:([a-f0-9]{64})$/
//       :29-37    displayName()：剥路径、去控制字符、trim、截 255
//       :51-54    normalizedImagePath() = <root>/objects/<sha[0:2]>/<sha>
//       :180      root = join(dshHome, 'attachments', 'v1')
//       :186-228  commitPreparedImageFile / publishImmutableObject（tmp -> 目标、去重、只读）
//       :431-457  readImageFile：读字节、校验 digest、再按引用核对 format/尺寸/长度
//   * @deepseek-ai/dsh-attachment-local/src/file-store.ts
//       :45-56    fileLeafName()：Windows 保留字符换 _、设备名加前导 _、UTF-8 截 255
//       :75-83    storedFilePath() = <root>/files/<sha[0:2]>/<sha>/<name>
//                 与规范对象 <root>/file-objects/<sha[0:2]>/<sha>
//   * @deepseek-ai/dsh-attachment/src/admission.ts:15-24
//       上传必须是**规范 base64**（解码后再编码必须与输入逐字节相同）
//   * @deepseek-ai/dsh-attachment-local/src/image.ts:45-133
//       probeImage()：只读**文件头**取 mediaType/width/height（digest 已证明字节完整，
//       读路径不重新整幅解码）；detectImage() 额外做像素/单边上限判定
//
// **与桌面版的唯一替换**：桌面版用 sharp/libvips 解码与规范化（store.ts 的
// normalizeImage 质量阶梯、EXIF 旋转、元数据剥离、转 8-bit sRGB）。安卓内核
// 没有图像编解码库，所以本模块**不做规范化**：admit 时只按文件头判格式/尺寸并
// 做上限判定，然后**原样**落盘字节（digest 正是这些字节的 sha256，与原版
// 「attachmentId 就是存下来那份字节的 sha256」一致，见 types.ts:36-38）。
// 缺规范化这一层是能力缺口，如实登记在报告里，不伪造 originalDimensions。
#pragma once

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace attachment {

/// 版本化附件根：<DSH_HOME>/attachments/v1（store.ts:180）。
inline constexpr char kAttachmentRootDir[] = "attachments";
inline constexpr char kAttachmentVersionDir[] = "v1";

/// 引用 id 的前缀（store.ts:22 的 ID_PATTERN）。
inline constexpr char kAttachmentIdPrefix[] = "sha256:";

/// 一个规范 id 的十六进制体长度（sha256 = 64 hex）。
inline constexpr std::size_t kAttachmentIdHexLength = 64;

// ---- 部署级图片准入上限：逐条等于原版 index.ts:33-58 的 DEFAULT_* ----
/// index.ts:34 DEFAULT_MAX_IMAGE_BYTES = 50 MiB。
inline constexpr std::int64_t kDefaultMaxImageBytes = 50 * 1024 * 1024;
/// index.ts:36 DEFAULT_MAX_IMAGES_PER_MESSAGE = 20。
inline constexpr std::int64_t kDefaultMaxImagesPerMessage = 20;
/// index.ts:38 DEFAULT_MAX_MESSAGE_IMAGE_BYTES = 200 MiB。
inline constexpr std::int64_t kDefaultMaxMessageImageBytes = 200 * 1024 * 1024;
/// index.ts:40 DEFAULT_MAX_IMAGE_PIXELS = 64_000_000。
inline constexpr std::int64_t kDefaultMaxImagePixels = 64000000;
/// index.ts:46 DEFAULT_MAX_IMAGE_DIMENSION = 65_535。
inline constexpr std::int64_t kDefaultMaxImageDimension = 65535;

/// 版本一接受的四种栅格格式（types.ts:8 ImageMediaType，逐字同集）。
bool IsAcceptedImageMediaType(std::string_view media_type);

/// 一张图的固有元信息（image.ts:9-25 DetectedImage 里本模块能给出的部分）。
///
/// 原版还有 animated/carriesMetadata/depth/space/hasAlpha 四项 —— 它们是 sharp
/// 解码产物，只服务于规范化（normalizeImage）。本模块不做规范化，因此**不产出**
/// 这些字段：宁缺勿造。
struct DetectedImage {
  std::string media_type;
  std::int64_t width = 0;
  std::int64_t height = 0;
};

/// 一张持久化图片的引用（types.ts:11-32）。
///
/// 可选字段用 has_* 表示「这个键在不在」：原版用条件展开写键
/// （store.ts:120-121 的 `...(name !== undefined ? {name} : {})`），所以
/// **空 name 与「没有 name」是两回事**，这里按键存在性建模，序列化逐条照抄。
struct ImageAttachmentRef {
  std::string attachment_id;  ///< "sha256:<64 hex>"，恒有
  std::string media_type;     ///< 自字节验证出的 mediaType，恒有
  std::int64_t bytes = 0;     ///< 精确字节长度，恒有
  std::int64_t width = 0;     ///< 固有宽（像素），恒有
  std::int64_t height = 0;    ///< 固有高（像素），恒有
  bool has_name = false;      ///< 键在不在（不是「名字是否为空」）
  std::string name;
  /// 规范化把图缩小时才有的「原始尺寸」（types.ts:24-31、store.ts:111-121）。
  /// 本模块不规范化，恒为 false；字段保留是为了原样透传桌面版写入的旧日志引用。
  bool has_original_dimensions = false;
  std::int64_t original_width = 0;
  std::int64_t original_height = 0;
};

/// 一份逐字节存下的文件引用（types.ts:39-46）。
struct FileAttachmentRef {
  std::string attachment_id;  ///< 存下来那些字节的 sha256，恒有
  std::string name;           ///< 消毒后的叶名（file-store.ts:45-56），恒有
  std::int64_t bytes = 0;
};

/// 引用 -> wire 形状。键序与可选键的展开规则逐条照 types.ts:11-46：
/// 必填键恒写；name 只在存在时写；originalDimensions 只在缩小时写。
Json ImageRefToJson(const ImageAttachmentRef& ref);
Json FileRefToJson(const FileAttachmentRef& ref);

/// wire 形状 -> 引用。失败时 *reason 给原版 AttachmentError 的 code
/// （error.ts:20-33），供端点放进 details.reason。
bool ImageRefFromJson(const Json& value, ImageAttachmentRef* out, std::string* reason);
bool FileRefFromJson(const Json& value, FileAttachmentRef* out, std::string* reason);

/// 读文件头取格式与固有尺寸（image.ts:92-100 probeImage 的等价物）。
///
/// 只解析容器头，不解码像素：digest 已证明这份字节是准入时校验过的同一份，
/// 读路径只重算引用字段（这正是原版 :84-88 的说明）。
/// @param data 完整编码字节。
/// @param out 成功时写入 mediaType/width/height。
/// @param reason 失败时给原版错误码（INVALID_IMAGE）。
/// @returns 是否解析成功。
bool ProbeImage(std::string_view data, DetectedImage* out, std::string* reason);

/// 完整准入判定（image.ts:116-133 detectImage + 上传上限）：
/// 格式必须是四种之一且与声明一致（store.ts:56-65 inspectMetadata 的
/// IMAGE_TYPE_MISMATCH），单张字节/像素/单边上限按部署缺省。
/// @returns 是否准入。
bool DetectImage(std::string_view data, const std::string& declared_media_type,
                 DetectedImage* out, std::string* reason);

/// 本地内容寻址附件库（store.ts / file-store.ts 的 C++ 等价物）。
class LocalAttachmentStore final {
 public:
  /// @param dsh_home $DSH_HOME；根为 <home>/attachments/v1（store.ts:180）。
  explicit LocalAttachmentStore(std::string dsh_home);

  /// @returns 绝对（调用方给的形态）版本化根。
  const std::string& root() const noexcept { return root_; }

  /// 规范图片对象路径（store.ts:51-54）：<root>/objects/<sha[0:2]>/<sha>。
  /// @param attachment_id 引用 id；非法时返回空串（不猜）。
  std::string ImageObjectPath(const std::string& attachment_id) const;

  /// 规范文件对象路径（file-store.ts:81-83）：<root>/file-objects/<sha[0:2]>/<sha>。
  std::string FileObjectPath(const std::string& attachment_id) const;

  /// 带显示名的文件别名路径（file-store.ts:75-78）：
  /// <root>/files/<sha[0:2]>/<sha>/<name>。
  std::string FileAliasPath(const FileAttachmentRef& ref) const;

  /// 准入并落盘一张图（store.ts:99-124 prepareImageFile + :191-202 commit）。
  ///
  /// 与桌面版的差别只有一处：跳过 sharp 规范化，存准入后的**原样**字节。
  /// @param data 编码字节。
  /// @param declared_media_type 调用方声明的格式（会与字节核对）。
  /// @param name 可选显示名（会按 store.ts:29-37 消毒）。
  /// @param out 成功时写入引用。
  /// @param reason 失败时给原版错误码。
  Status SaveImage(std::string_view data, const std::string& declared_media_type,
                   const std::string* name, ImageAttachmentRef* out,
                   std::string* reason) const;

  /// 读一张图并逐项校验引用（store.ts:431-457 readImageFile）。
  ///
  /// 校验顺序照原版：先判 id 形状（INVALID_ATTACHMENT_REF），再读字节
  /// （缺失 ATTACHMENT_NOT_FOUND / 读错 ATTACHMENT_READ_FAILED），
  /// 再比 digest（ATTACHMENT_CORRUPT），最后按引用比 format/长度/宽高
  /// （ATTACHMENT_CORRUPT）。
  Status ReadImage(const ImageAttachmentRef& ref, std::string* data,
                   std::string* reason) const;

  /// 逐字节落盘一份文件（file-store.ts:91-105 saveFileVerbatim）。
  Status SaveFile(std::string_view data, const std::string* name,
                  FileAttachmentRef* out, std::string* reason) const;

  /// 逐字节读回并校验（file-store.ts:147-181 readFileStreamVerbatim）。
  Status ReadFile(const FileAttachmentRef& ref, std::string* data,
                  std::string* reason) const;

 private:
  std::string root_;
};

/// 显示名消毒（store.ts:29-37）：剥两种分隔符前的部分、去控制字符、trim、
/// 按 UTF-8 字符边界截到 255 字节；为空则「没有名字」。
bool SanitizeImageDisplayName(const std::string& value, std::string* out);

/// 文件叶名消毒（file-store.ts:45-56）：同一套剥离 + Windows 保留字符换 _、
/// 设备名前导 _、尾部点/空格去掉、UTF-8 截 255、空/./.. 退回 "file"。
std::string FileLeafName(const std::string* value);

/// 模型可见的「这张图这次没发」占位文本（content.ts:72-80 textOnlyImageText）。
///
/// 逐字：`[image omitted because this model accepts text only; attachment sha256:<8 hex>]`。
/// 本内核的模型路由都是文本路由（LlmRequest 只有 content 字符串，没有图片通道），
/// 所以这是**唯一**正确的投影结果 —— 与原版对 text-only 模型的处置逐字相同。
std::string TextOnlyImageText(const ImageAttachmentRef& ref);

/// 模型可见的文件句柄文本（content.ts:144-159 fileHandleText）。
std::string FileHandleText(const FileAttachmentRef& ref, const std::string& readonly_path);

/// 一个内容块投影到 wire 正文的**附加**文本（image/file 块用；其余块返回空串）。
///
/// 这是 engine.cc 投影段唯一需要的入口：原版派生出的 Message 保留完整块数组
/// （surface.ts:120-152 直接 return data.message），真正的「块 -> 请求文本」投影
/// 发生在 llm 层（content.ts）。本内核把这两步合在投影里，所以这里给出与
/// llm 层对 text-only 路由逐字一致的文本。
std::string BlockWireText(const Json& block);

/// session/attachment 端点的上下文。
///
/// 为什么需要它：附件库根由 `$DSH_HOME` 决定，而 `$DSH_HOME` 只有引擎知道。
/// Router 的 user 参数是一个 void*（wire/router.h:59-60），本模块又刻意不依赖
/// core（core 链接本模块，反向 include engine.h 会成环），所以装配层注册时把
/// 根目录填进这个纯数据结构，handler 只读它。
struct EndpointContext {
  /// `$DSH_HOME`；空串时端点回 gateway/internal（不猜路径）。
  std::string home_dir;
};

/// session/attachment 一元端点（原版 session-controller/src/index.ts:499-501 的
/// @Remote('attachment')，业务在 commands.ts:427-440）。
///
/// args 形状 {request:{sessionId, attachment}}：描述符的 parameters[0] 名为
/// request、source 为 json（见 lib/typert.host.js:1926-1939），所以注册形状是
/// support::kRequest，这里拿到的是**剥壳后**的 {sessionId, attachment}。
/// 回 {attachment, data}：data 是规范 base64 的字节（commands.ts:430-433）。
/// 失败时 details.reason 带原版 ATTACHMENT_* 码（error.ts:20-33），
/// 外层码用本内核最近的等价码（原版是 session/attachment-invalid +
/// {reason}，commands.ts:436 —— 那个码本内核没有，不新造错误码表）。
/// @param user EndpointContext*。
Status SessionAttachment(const Json& args, Json* value, void* user);

// ---------------------------------------------------------------- 上传端点
//
// 本内核新增：桌面版由客户端直接调 Host 的 file-upload 服务，手机端没有那条链路，
// 所以给一个最小可用的上传面 —— 客户端把规范 base64 的字节发上来，内核落进
// 内容寻址的附件库，回**与消息块同形的引用**（image / file），随后客户端把该引用
// 原样放进 session/prompt 的 content 块（{type:'image', attachment:{...}}）。
//
// 单条上限：文件 16 MiB、图片沿用 kDefaultMaxImageBytes。base64 会膨胀 4/3，
// 这条上限同时防住「一条 JSON 太大」把手机内存打爆。

/// fileUploads/uploadFile 一元端点：落一个逐字节保存的文件。
/// args（kRequest 剥壳后）：{sessionId, name?, data(base64)}。
/// @returns {file:{attachmentId,name,bytes}} —— 与消息里的 file 块 attachment 同形。
Status UploadFile(const Json& args, Json* value, void* user);

/// fileUploads/uploadImage 一元端点：准入并落一张图。
/// args（kRequest 剥壳后）：{sessionId, name?, data(base64), mediaType}。
/// mediaType 只认 image/png / image/jpeg / image/webp / image/gif。
/// @returns {image:{attachmentId,mediaType,bytes,width,height,name?}} —— 与消息里的
///          image 块 attachment 同形（可直接放进 session/prompt 的 content）。
Status UploadImage(const Json& args, Json* value, void* user);

/// 上传的字节上限（base64 解码后的原始字节）。
/// 文件 16 MiB 是手机端保守值；图片直接沿用 kDefaultMaxImageBytes。
inline constexpr std::int64_t kMaxUploadFileBytes = 16 * 1024 * 1024;

}  // namespace attachment
}  // namespace dsh