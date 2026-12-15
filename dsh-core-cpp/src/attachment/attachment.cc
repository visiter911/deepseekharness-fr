// SPDX-License-Identifier: Apache-2.0
// src/attachment/attachment.cc —— 内容寻址附件库 + 图片/文件引用。
//
// 全部布局、上限、错误码、校验顺序照原版（见 attachment.h 顶部逐条出处）。

#include "dsh/attachment/attachment.h"

#include <algorithm>
#include <cctype>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <utility>

#include "dsh/core/bytes.h"

namespace dsh {
namespace attachment {
namespace {

namespace fs = std::filesystem;

// UTF-8 <-> path：与 src/session/store.cc:20-28 同一口径（Windows 上 path 的
// value_type 是 wchar_t，窄串构造会按 ANSI 代码页解释，中文路径变乱码）。
fs::path Utf8Path(std::string_view utf8) {
  return fs::path(std::u8string(reinterpret_cast<const char8_t*>(utf8.data()), utf8.size()));
}

bool IsHexLower(char c) {
  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
}

/// 校验 "sha256:<64 lowercase hex>"（store.ts:22 的 ID_PATTERN）。
/// @returns 成功时 *hex 是那 64 个字符；失败返回 false。
bool ParseAttachmentId(std::string_view id, std::string* hex) {
  const std::string_view prefix(kAttachmentIdPrefix);
  if (id.size() != prefix.size() + kAttachmentIdHexLength) return false;
  if (id.compare(0, prefix.size(), prefix) != 0) return false;
  const std::string_view body = id.substr(prefix.size());
  for (const char c : body) {
    if (!IsHexLower(c)) return false;
  }
  if (hex != nullptr) *hex = std::string(body);
  return true;
}

/// 建父目录（store.ts:156-169 的 ensureDurableDirectory 的等价物：只保证存在）。
/// 原版还做 0o700 权限与目录 fsync；安卓上 App 私有目录本身就是 0700，
/// 且目录 fsync 在 Windows/部分 bionic 上不可用（原版 :133-134 也显式跳过）。
bool EnsureDirectory(const fs::path& dir) {
  std::error_code ec;
  fs::create_directories(dir, ec);
  if (ec && !fs::is_directory(dir, ec)) return false;
  return true;
}

/// 读整个文件；失败返回 false（是否存在由调用方先判）。
bool ReadWholeFile(const fs::path& path, std::string* out) {
  std::ifstream in(path, std::ios::in | std::ios::binary);
  if (!in) return false;
  out->assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
  return !in.bad();
}

/// 以 staging -> 目标 的次序发布一份不可变对象（store.ts:309-388 的
/// stageImmutableObject + publishStagedObject）。
///
/// 本内核所在的安卓 App 私有目录是**单写者单进程**（附件库只在引擎进程里写），
/// 所以这里省掉原版的硬链接去重与目录 fsync：tmp 文件写完 flush/close 后
/// rename 到目标；目标已存在时比对 digest（同原版 EEXIST 分支的
/// ATTACHMENT_CORRUPT 判定），一致即视为去重成功。
/// @param data 精确字节。
/// @param hex 这些字节的 sha256（已由调用方算过并核对引用）。
bool PublishImmutableObject(const std::string& root, const fs::path& target,
                            std::string_view data, const std::string& hex,
                            std::string* reason) {
  const std::string staging = root + "/tmp";
  if (!EnsureDirectory(Utf8Path(staging))) {
    if (reason != nullptr) *reason = "ATTACHMENT_WRITE_FAILED";
    return false;
  }
  const fs::path temporary = Utf8Path(staging + "/" + std::string(kAttachmentIdPrefix) + hex);
  {
    std::ofstream out(temporary, std::ios::out | std::ios::binary | std::ios::trunc);
    if (!out) {
      if (reason != nullptr) *reason = "ATTACHMENT_WRITE_FAILED";
      return false;
    }
    out.write(data.data(), static_cast<std::streamsize>(data.size()));
    out.flush();
    if (!out) {
      out.close();
      std::error_code rm_ec;
      fs::remove(temporary, rm_ec);
      if (reason != nullptr) *reason = "ATTACHMENT_WRITE_FAILED";
      return false;
    }
  }
  if (!EnsureDirectory(target.parent_path())) {
    std::error_code rm_ec;
    fs::remove(temporary, rm_ec);
    if (reason != nullptr) *reason = "ATTACHMENT_WRITE_FAILED";
    return false;
  }
  std::error_code exist_ec;
  if (fs::exists(target, exist_ec)) {
    // 去重分支：同 digest 同内容才算成功（store.ts:360-366）。
    std::string existing;
    const bool ok = ReadWholeFile(target, &existing) &&
                    Sha256Hex(Bytes(existing)) == hex;
    std::error_code rm_ec;
    fs::remove(temporary, rm_ec);
    if (!ok && reason != nullptr) *reason = "ATTACHMENT_CORRUPT";
    return ok;
  }
  std::error_code rename_ec;
  fs::rename(temporary, target, rename_ec);
  if (rename_ec) {
    // rename 失败可能是并发发布把目标抢先建了出来：按去重分支再核一次。
    std::error_code rm_ec;
    fs::remove(temporary, rm_ec);
    std::error_code now_ec;
    if (fs::exists(target, now_ec)) {
      std::string existing;
      const bool ok = ReadWholeFile(target, &existing) &&
                      Sha256Hex(Bytes(existing)) == hex;
      if (ok) return true;
    }
    if (reason != nullptr) *reason = "ATTACHMENT_WRITE_FAILED";
    return false;
  }
  return true;
}

/// 按 UTF-8 字符边界截断到 max_bytes（file-store.ts:23-33 utf8Prefix 的等价物）。
std::string Utf8Prefix(const std::string& value, std::size_t max_bytes) {
  std::size_t bytes = 0;
  std::size_t pos = 0;
  std::string prefix;
  while (pos < value.size()) {
    // 取一个完整的 UTF-8 序列（首字节的高位决定长度；非法序列按单字节走，
    // 与原版 Buffer.toString('utf8') 逐字符处理的兜底一致）。
    std::size_t len = 1;
    const unsigned char lead = static_cast<unsigned char>(value[pos]);
    if ((lead & 0xE0) == 0xC0) len = 2;
    else if ((lead & 0xF0) == 0xE0) len = 3;
    else if ((lead & 0xF8) == 0xF0) len = 4;
    if (pos + len > value.size()) len = 1;
    if (bytes + len > max_bytes) break;
    prefix.append(value, pos, len);
    bytes += len;
    pos += len;
  }
  return prefix;
}

/// 去掉尾部连续的点与空格（file-store.ts:52 的 replace(/[. ]+/u, '')）。
void TrimTrailingDotsAndSpaces(std::string* value) {
  while (!value->empty() && (value->back() == '.' || value->back() == ' ')) value->pop_back();
}

/// 尾部的 ".<char>" 形式扩展名之前的词干是否是 Windows 设备名
/// （file-store.ts:17-21 isWindowsDeviceName 的等价物）。
bool IsWindowsDeviceName(const std::string& name) {
  const std::size_t dot = name.find('.');
  std::string stem = dot == std::string::npos ? name : name.substr(0, dot);
  TrimTrailingDotsAndSpaces(&stem);
  std::string lower = stem;
  for (char& c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (lower == "con" || lower == "prn" || lower == "aux" || lower == "nul") return true;
  if (lower.size() == 4 && (lower.compare(0, 3, "com") == 0 || lower.compare(0, 3, "lpt") == 0)) {
    return lower[3] >= '1' && lower[3] <= '9';
  }
  return false;
}

/// 读 u32 大端。
std::uint32_t BeU32(const unsigned char* p) {
  return (static_cast<std::uint32_t>(p[0]) << 24) | (static_cast<std::uint32_t>(p[1]) << 16) |
         (static_cast<std::uint32_t>(p[2]) << 8) | static_cast<std::uint32_t>(p[3]);
}

/// 读 u16 大端。
std::uint16_t BeU16(const unsigned char* p) {
  return static_cast<std::uint16_t>((static_cast<std::uint16_t>(p[0]) << 8) |
                                    static_cast<std::uint16_t>(p[1]));
}

/// 读 u16 小端。
std::uint16_t LeU16(const unsigned char* p) {
  return static_cast<std::uint16_t>(static_cast<std::uint16_t>(p[0]) |
                                    (static_cast<std::uint16_t>(p[1]) << 8));
}

/// PNG 头：8 字节签名 + IHDR（image.ts:45-82 里 sharp 报出的 format/width/height
/// 的等价物，逐字节自己解析，不引解码库）。
bool ProbePng(std::string_view data, DetectedImage* out) {
  // 签名 89 50 4E 47 0D 0A 1A 0A；IHDR 必须是第一个块。
  if (data.size() < 8 + 8 + 13) return false;
  const unsigned char* p = reinterpret_cast<const unsigned char*>(data.data());
  if (!(p[0] == 0x89 && p[1] == 0x50 && p[2] == 0x4E && p[3] == 0x47 && p[4] == 0x0D &&
        p[5] == 0x0A && p[6] == 0x1A && p[7] == 0x0A)) {
    return false;
  }
  if (std::string_view(data.data() + 12, 4) != "IHDR") return false;
  const std::int64_t width = static_cast<std::int64_t>(BeU32(p + 16));
  const std::int64_t height = static_cast<std::int64_t>(BeU32(p + 20));
  if (width <= 0 || height <= 0) return false;
  out->media_type = "image/png";
  out->width = width;
  out->height = height;
  return true;
}

/// JPEG：扫段找 SOFn 的尺寸（与 sharp 报出的固有宽高同义）。
bool ProbeJpeg(std::string_view data, DetectedImage* out) {
  if (data.size() < 4) return false;
  const unsigned char* p = reinterpret_cast<const unsigned char*>(data.data());
  if (!(p[0] == 0xFF && p[1] == 0xD8)) return false;
  std::size_t at = 2;
  while (at + 9 < data.size()) {
    if (p[at] != 0xFF) {
      ++at;
      continue;
    }
    const unsigned char marker = p[at + 1];
    // 填充字节 FF 允许连续出现。
    if (marker == 0xFF) {
      ++at;
      continue;
    }
    // 无长度字段的独立标记：SOI/EOI/RSTn/TEM。
    if (marker == 0xD8 || marker == 0xD9 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01) {
      at += 2;
      continue;
    }
    const std::uint16_t length = BeU16(p + at + 2);
    if (length < 2) return false;
    // SOF0..SOF15，除去 DHT(C4)/JPG(C8)/DAC(CC)。
    if (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC) {
      if (at + 9 >= data.size()) return false;
      const std::int64_t height = static_cast<std::int64_t>(BeU16(p + at + 5));
      const std::int64_t width = static_cast<std::int64_t>(BeU16(p + at + 7));
      if (width <= 0 || height <= 0) return false;
      out->media_type = "image/jpeg";
      out->width = width;
      out->height = height;
      return true;
    }
    at += 2 + static_cast<std::size_t>(length);
  }
  return false;
}

/// WebP：RIFF/WEBP + 三种块里的任意一种（VP8 有损 / VP8L 无损 / VP8X 扩展）。
bool ProbeWebp(std::string_view data, DetectedImage* out) {
  if (data.size() < 30) return false;
  const unsigned char* p = reinterpret_cast<const unsigned char*>(data.data());
  if (std::string_view(data.data(), 4) != "RIFF") return false;
  if (std::string_view(data.data() + 8, 4) != "WEBP") return false;
  const std::string_view chunk(data.data() + 12, 4);
  if (chunk == "VP8 ") {
    // 关键帧起始码 9D 01 2A，之后 u16le 宽、u16le 高（各以 14 位有效）。
    if (data.size() < 30) return false;
    if (!(p[23] == 0x9D && p[24] == 0x01 && p[25] == 0x2A)) return false;
    out->width = static_cast<std::int64_t>(LeU16(p + 26) & 0x3FFF);
    out->height = static_cast<std::int64_t>(LeU16(p + 28) & 0x3FFF);
  } else if (chunk == "VP8L") {
    // 无损：签名 0x2F 之后按位打包的 14 位宽高（各减 1）。
    if (data.size() < 25) return false;
    if (p[20] != 0x2F) return false;
    const std::uint32_t bits = (static_cast<std::uint32_t>(p[21]) << 24) |
                               (static_cast<std::uint32_t>(p[22]) << 16) |
                               (static_cast<std::uint32_t>(p[23]) << 8) |
                               static_cast<std::uint32_t>(p[24]);
    out->width = static_cast<std::int64_t>((bits >> 14) & 0x3FFF) + 1;
    out->height = static_cast<std::int64_t>(bits & 0x3FFF) + 1;
  } else if (chunk == "VP8X") {
    // 扩展：canvas 宽高各是 24 位小端、存的是「减 1」。
    if (data.size() < 30) return false;
    const std::uint32_t raw_w = static_cast<std::uint32_t>(p[24]) |
                                (static_cast<std::uint32_t>(p[25]) << 8) |
                                (static_cast<std::uint32_t>(p[26]) << 16);
    const std::uint32_t raw_h = static_cast<std::uint32_t>(p[27]) |
                                (static_cast<std::uint32_t>(p[28]) << 8) |
                                (static_cast<std::uint32_t>(p[29]) << 16);
    out->width = static_cast<std::int64_t>(raw_w) + 1;
    out->height = static_cast<std::int64_t>(raw_h) + 1;
  } else {
    return false;
  }
  if (out->width <= 0 || out->height <= 0) return false;
  out->media_type = "image/webp";
  return true;
}

/// GIF：逻辑屏幕描述符里的宽高（u16le）。
bool ProbeGif(std::string_view data, DetectedImage* out) {
  if (data.size() < 13) return false;
  const unsigned char* p = reinterpret_cast<const unsigned char*>(data.data());
  const std::string_view head(data.data(), 6);
  if (head != "GIF87a" && head != "GIF89a") return false;
  out->media_type = "image/gif";
  out->width = static_cast<std::int64_t>(LeU16(p + 6));
  out->height = static_cast<std::int64_t>(LeU16(p + 8));
  if (out->width <= 0 || out->height <= 0) return false;
  return true;
}

/// 写一份引用失败的 Status：外层码取最近的等价码，details 带原版
/// ATTACHMENT_* 码（原版是 session/attachment-invalid + { reason }，commands.ts:436）。
Status AttachmentFailure(const std::string& message, const std::string& reason) {
  Json details(JsonObject{});
  details["reason"] = Json(reason);
  return Status::Error(ErrorCode::kArgumentsInvalid, message, details.dump());
}

}  // namespace

bool IsAcceptedImageMediaType(std::string_view media_type) {
  // types.ts:8 的四个字面量，逐字同集。
  return media_type == "image/png" || media_type == "image/jpeg" ||
         media_type == "image/webp" || media_type == "image/gif";
}

bool ProbeImage(std::string_view data, DetectedImage* out, std::string* reason) {
  if (out == nullptr) return false;
  *out = DetectedImage();
  if (data.empty()) {
    if (reason != nullptr) *reason = "INVALID_IMAGE";
    return false;
  }
  if (ProbePng(data, out) || ProbeJpeg(data, out) || ProbeWebp(data, out) || ProbeGif(data, out)) {
    return true;
  }
  // image.ts:95-99：任何解析失败都归 INVALID_IMAGE（"Unsupported or malformed image data."）。
  *out = DetectedImage();
  if (reason != nullptr) *reason = "INVALID_IMAGE";
  return false;
}

bool DetectImage(std::string_view data, const std::string& declared_media_type,
                 DetectedImage* out, std::string* reason) {
  // store.ts:56-65 inspectMetadata：空 -> INVALID_IMAGE；格式不符 -> IMAGE_TYPE_MISMATCH。
  if (data.empty()) {
    if (reason != nullptr) *reason = "INVALID_IMAGE";
    return false;
  }
  DetectedImage detected;
  if (!ProbeImage(data, &detected, reason)) return false;
  if (detected.media_type != declared_media_type) {
    if (reason != nullptr) *reason = "IMAGE_TYPE_MISMATCH";
    return false;
  }
  // image.ts:116-133 detectImage 的两个上限（部署缺省，见 index.ts:40/46）。
  if (detected.width * detected.height > kDefaultMaxImagePixels) {
    if (reason != nullptr) *reason = "IMAGE_TOO_MANY_PIXELS";
    return false;
  }
  if (std::max(detected.width, detected.height) > kDefaultMaxImageDimension) {
    if (reason != nullptr) *reason = "IMAGE_DIMENSION_TOO_LARGE";
    return false;
  }
  if (out != nullptr) *out = std::move(detected);
  return true;
}

bool SanitizeImageDisplayName(const std::string& value, std::string* out) {
  if (out == nullptr) return false;
  out->clear();
  // store.ts:34：两种分隔符都按手剥（POSIX host 把 '\\' 当普通字符）。
  const std::size_t slash = value.find_last_of("/\\");
  const std::string_view leaf =
      slash == std::string::npos ? std::string_view(value) : std::string_view(value).substr(slash + 1);
  std::string clean;
  clean.reserve(leaf.size());
  for (const char c : leaf) {
    const unsigned char u = static_cast<unsigned char>(c);
    // store.ts:35：去掉  - 与 。
    if (u <= 0x1F || u == 0x7F) continue;
    clean.push_back(c);
  }
  // trim（JS 的 String.prototype.trim 覆盖空白与 U+FEFF；这里按 ASCII 空白做，
  // 非 ASCII 空白原版会剥掉、这里保留 —— 已知极窄偏差，不影响引用合法性）。
  std::size_t begin = 0;
  while (begin < clean.size() && std::isspace(static_cast<unsigned char>(clean[begin])) != 0) ++begin;
  std::size_t end = clean.size();
  while (end > begin && std::isspace(static_cast<unsigned char>(clean[end - 1])) != 0) --end;
  clean = clean.substr(begin, end - begin);
  // store.ts:35 的 .slice(0, 255) 是**字符**数；这里按 UTF-8 字符数截断。
  std::size_t chars = 0;
  std::size_t cut = 0;
  while (cut < clean.size() && chars < 255) {
    const unsigned char lead = static_cast<unsigned char>(clean[cut]);
    std::size_t len = 1;
    if ((lead & 0xE0) == 0xC0) len = 2;
    else if ((lead & 0xF0) == 0xE0) len = 3;
    else if ((lead & 0xF8) == 0xF0) len = 4;
    if (cut + len > clean.size()) len = 1;
    cut += len;
    ++chars;
  }
  clean.resize(cut);
  if (clean.empty()) return false;
  *out = std::move(clean);
  return true;
}

std::string FileLeafName(const std::string* value) {
  // file-store.ts:46：没有名字时退回 "file"。
  if (value == nullptr) return "file";
  const std::size_t slash = value->find_last_of("/\\");
  std::string clean =
      slash == std::string::npos ? *value : value->substr(slash + 1);
  // file-store.ts:48-50：去控制字符，Windows 拒绝的六个字符换 _。
  std::string filtered;
  filtered.reserve(clean.size());
  for (const char c : clean) {
    const unsigned char u = static_cast<unsigned char>(c);
    if (u <= 0x1F || u == 0x7F) continue;
    switch (c) {
      case '<':
      case '>':
      case ':':
      case '"':
      case '|':
      case '?':
      case '*':
        filtered.push_back('_');
        break;
      default:
        filtered.push_back(c);
        break;
    }
  }
  // trim 与尾部点/空格（file-store.ts:51-52）。
  std::size_t begin = 0;
  while (begin < filtered.size() && std::isspace(static_cast<unsigned char>(filtered[begin])) != 0) {
    ++begin;
  }
  std::size_t end = filtered.size();
  while (end > begin && std::isspace(static_cast<unsigned char>(filtered[end - 1])) != 0) --end;
  clean = filtered.substr(begin, end - begin);
  TrimTrailingDotsAndSpaces(&clean);
  // file-store.ts:53：Windows 设备名加前导 _。
  if (IsWindowsDeviceName(clean)) clean = "_" + clean;
  // file-store.ts:54：UTF-8 **字节**上限 255（与图片名的字符上限不同，逐条照抄）。
  clean = Utf8Prefix(clean, 255);
  TrimTrailingDotsAndSpaces(&clean);
  // file-store.ts:55：空 / "." / ".." 退回 "file"。
  if (clean.empty() || clean == "." || clean == "..") return "file";
  return clean;
}

Json ImageRefToJson(const ImageAttachmentRef& ref) {
  // 键序与条件展开逐条照 store.ts:114-122 造出的 ref 形状（types.ts:11-32）：
  // {attachmentId, mediaType, width, height, bytes, ...(name), ...(originalDimensions)}
  JsonObject obj;
  obj.emplace_back("attachmentId", Json(ref.attachment_id));
  obj.emplace_back("mediaType", Json(ref.media_type));
  obj.emplace_back("bytes", Json(ref.bytes));
  obj.emplace_back("width", Json(ref.width));
  obj.emplace_back("height", Json(ref.height));
  if (ref.has_name) obj.emplace_back("name", Json(ref.name));
  if (ref.has_original_dimensions) {
    JsonObject dims;
    dims.emplace_back("width", Json(ref.original_width));
    dims.emplace_back("height", Json(ref.original_height));
    obj.emplace_back("originalDimensions", Json(JsonObject(std::move(dims))));
  }
  return Json(JsonObject(std::move(obj)));
}

Json FileRefToJson(const FileAttachmentRef& ref) {
  // types.ts:39-46：三个键恒有。
  JsonObject obj;
  obj.emplace_back("attachmentId", Json(ref.attachment_id));
  obj.emplace_back("name", Json(ref.name));
  obj.emplace_back("bytes", Json(ref.bytes));
  return Json(JsonObject(std::move(obj)));
}

bool ImageRefFromJson(const Json& value, ImageAttachmentRef* out, std::string* reason) {
  if (out == nullptr || !value.is_object()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  // 必填键（types.ts:11-32）：attachmentId/mediaType/bytes/width/height。
  const Json* id = value.find("attachmentId");
  const Json* media = value.find("mediaType");
  const Json* bytes = value.find("bytes");
  const Json* width = value.find("width");
  const Json* height = value.find("height");
  if (id == nullptr || !id->is_string() || media == nullptr || !media->is_string() ||
      bytes == nullptr || !bytes->is_number() || width == nullptr || !width->is_number() ||
      height == nullptr || !height->is_number()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  ImageAttachmentRef ref;
  ref.attachment_id = id->as_string();
  if (!ParseAttachmentId(ref.attachment_id, nullptr)) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  ref.media_type = media->as_string();
  if (!IsAcceptedImageMediaType(ref.media_type)) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  ref.bytes = bytes->as_int64();
  ref.width = width->as_int64();
  ref.height = height->as_int64();
  if (ref.bytes < 0 || ref.width <= 0 || ref.height <= 0) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  // 可选 name：**键在不在**是信息（types.ts:22-23 的 name?: string）。
  const Json* name = value.find("name");
  if (name != nullptr) {
    if (!name->is_string()) {
      if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
      return false;
    }
    ref.has_name = true;
    ref.name = name->as_string();
  }
  // 可选 originalDimensions：两个数字键（types.ts:28-31）。
  const Json* dims = value.find("originalDimensions");
  if (dims != nullptr) {
    if (!dims->is_object()) {
      if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
      return false;
    }
    const Json* dw = dims->find("width");
    const Json* dh = dims->find("height");
    if (dw == nullptr || !dw->is_number() || dh == nullptr || !dh->is_number()) {
      if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
      return false;
    }
    ref.has_original_dimensions = true;
    ref.original_width = dw->as_int64();
    ref.original_height = dh->as_int64();
  }
  *out = std::move(ref);
  return true;
}

bool FileRefFromJson(const Json& value, FileAttachmentRef* out, std::string* reason) {
  if (out == nullptr || !value.is_object()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  const Json* id = value.find("attachmentId");
  const Json* name = value.find("name");
  const Json* bytes = value.find("bytes");
  if (id == nullptr || !id->is_string() || name == nullptr || !name->is_string() ||
      bytes == nullptr || !bytes->is_number()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  FileAttachmentRef ref;
  ref.attachment_id = id->as_string();
  ref.name = name->as_string();
  ref.bytes = bytes->as_int64();
  if (!ParseAttachmentId(ref.attachment_id, nullptr) || ref.bytes < 0) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  // file-store.ts:58-64 ensureFileReference：名字必须已经消毒过，否则引用非法。
  if (ref.name != FileLeafName(&ref.name)) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return false;
  }
  *out = std::move(ref);
  return true;
}

LocalAttachmentStore::LocalAttachmentStore(std::string dsh_home) {
  // store.ts:180：this.root = join(dshHome, 'attachments', 'v1')。
  std::string home = std::move(dsh_home);
  while (!home.empty() && (home.back() == '/' || home.back() == '\\')) home.pop_back();
  root_ = home + "/" + kAttachmentRootDir + "/" + kAttachmentVersionDir;
}

std::string LocalAttachmentStore::ImageObjectPath(const std::string& attachment_id) const {
  std::string hex;
  // store.ts:39-43 ensureReference：非法引用直接抛 INVALID_ATTACHMENT_REF；
  // 本函数返回空串让调用方能判（不猜路径）。
  if (!ParseAttachmentId(attachment_id, &hex)) return std::string();
  // store.ts:51-54：join(root, 'objects', sha.slice(0,2), sha)。
  return root_ + "/objects/" + hex.substr(0, 2) + "/" + hex;
}

std::string LocalAttachmentStore::FileObjectPath(const std::string& attachment_id) const {
  std::string hex;
  if (!ParseAttachmentId(attachment_id, &hex)) return std::string();
  // file-store.ts:81-83：join(root, 'file-objects', sha.slice(0,2), sha)。
  return root_ + "/file-objects/" + hex.substr(0, 2) + "/" + hex;
}

std::string LocalAttachmentStore::FileAliasPath(const FileAttachmentRef& ref) const {
  std::string hex;
  if (!ParseAttachmentId(ref.attachment_id, &hex)) return std::string();
  // file-store.ts:75-78：join(root, 'files', sha.slice(0,2), sha, ref.name)。
  if (ref.name.empty()) return std::string();
  return root_ + "/files/" + hex.substr(0, 2) + "/" + hex + "/" + ref.name;
}

Status LocalAttachmentStore::SaveImage(std::string_view data,
                                       const std::string& declared_media_type,
                                       const std::string* name, ImageAttachmentRef* out,
                                       std::string* reason) const {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out 不能为空");
  }
  // store.ts:104-106：先判部署字节上限（IMAGE_TOO_LARGE）。
  if (static_cast<std::int64_t>(data.size()) > kDefaultMaxImageBytes) {
    if (reason != nullptr) *reason = "IMAGE_TOO_LARGE";
    return AttachmentFailure("Image exceeds the configured byte limit.", "IMAGE_TOO_LARGE");
  }
  // store.ts:107 inspectMetadata：格式必须与字节一致，尺寸要在上限内。
  DetectedImage detected;
  if (!DetectImage(data, declared_media_type, &detected, reason)) {
    return AttachmentFailure("Unsupported, malformed, or mismatched image data.",
                             reason != nullptr ? *reason : std::string("INVALID_IMAGE"));
  }
  // store.ts:109-123：digest 就是 attachmentId；name 消毒；尺寸取 detected
  // （原版取 normalized 的尺寸；本模块不规范化，两者相同）。
  const std::string hex = Sha256Hex(Bytes(std::string(data)));
  ImageAttachmentRef ref;
  ref.attachment_id = std::string(kAttachmentIdPrefix) + hex;
  ref.media_type = detected.media_type;
  ref.width = detected.width;
  ref.height = detected.height;
  ref.bytes = static_cast<std::int64_t>(data.size());
  if (name != nullptr) {
    std::string clean;
    if (SanitizeImageDisplayName(*name, &clean)) {
      ref.has_name = true;
      ref.name = std::move(clean);
    }
  }
  // 注：原版 store.ts:197-199 在发布前再核一次「prepared 字节 vs 引用」——
  // 那是防 sharp 规范化产物与引用不符的。本模块不规范化（存的就是准入的原样字节），
  // digest 与引用在上面同一次计算里得出，那个分支在这里不可能失败，故不复制。
  const std::string target_path = ImageObjectPath(ref.attachment_id);
  if (target_path.empty()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return AttachmentFailure("Attachment reference is invalid.", "INVALID_ATTACHMENT_REF");
  }
  std::string publish_reason;
  if (!PublishImmutableObject(root_, Utf8Path(target_path), data, hex, &publish_reason)) {
    if (reason != nullptr) *reason = publish_reason;
    return AttachmentFailure("Unable to persist attachment.", publish_reason);
  }
  *out = std::move(ref);
  return Status();
}

Status LocalAttachmentStore::ReadImage(const ImageAttachmentRef& ref, std::string* data,
                                       std::string* reason) const {
  if (data == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "data 不能为空");
  }
  // store.ts:437 ensureReference 先剥 id：形状不合法是 INVALID_ATTACHMENT_REF。
  std::string hex;
  if (!ParseAttachmentId(ref.attachment_id, &hex)) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return AttachmentFailure("Attachment reference is invalid.", "INVALID_ATTACHMENT_REF");
  }
  const std::string path = ImageObjectPath(ref.attachment_id);
  std::error_code exists_ec;
  if (!fs::is_regular_file(Utf8Path(path), exists_ec)) {
    // store.ts:443：ENOENT -> ATTACHMENT_NOT_FOUND。
    if (reason != nullptr) *reason = "ATTACHMENT_NOT_FOUND";
    return AttachmentFailure("Attachment object is missing.", "ATTACHMENT_NOT_FOUND");
  }
  std::string bytes;
  if (!ReadWholeFile(Utf8Path(path), &bytes)) {
    if (reason != nullptr) *reason = "ATTACHMENT_READ_FAILED";
    return AttachmentFailure("Unable to read image attachment.", "ATTACHMENT_READ_FAILED");
  }
  // store.ts:447：digest 必须等于引用里的 sha256（ATTACHMENT_CORRUPT）。
  if (Sha256Hex(Bytes(bytes)) != hex) {
    if (reason != nullptr) *reason = "ATTACHMENT_CORRUPT";
    return AttachmentFailure("Stored attachment failed integrity verification.",
                             "ATTACHMENT_CORRUPT");
  }
  // store.ts:451-456：再按**引用**核对 format/长度/宽高（ATTACHMENT_CORRUPT）。
  DetectedImage detected;
  if (!ProbeImage(bytes, &detected, reason)) {
    return AttachmentFailure("Unsupported or malformed image data.", "ATTACHMENT_CORRUPT");
  }
  if (detected.media_type != ref.media_type ||
      static_cast<std::int64_t>(bytes.size()) != ref.bytes ||
      detected.width != ref.width || detected.height != ref.height) {
    if (reason != nullptr) *reason = "ATTACHMENT_CORRUPT";
    return AttachmentFailure("Stored attachment metadata does not match its reference.",
                             "ATTACHMENT_CORRUPT");
  }
  *data = std::move(bytes);
  return Status();
}

Status LocalAttachmentStore::SaveFile(std::string_view data, const std::string* name,
                                      FileAttachmentRef* out, std::string* reason) const {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out 不能为空");
  }
  // file-store.ts:95-100：digest 就是 id，name 消毒后是**引用的一部分**。
  const std::string hex = Sha256Hex(Bytes(std::string(data)));
  FileAttachmentRef ref;
  ref.attachment_id = std::string(kAttachmentIdPrefix) + hex;
  ref.name = FileLeafName(name);
  ref.bytes = static_cast<std::int64_t>(data.size());
  // file-store.ts:101-103：先发布规范对象，再建带名字的别名。
  std::string publish_reason;
  if (!PublishImmutableObject(root_, Utf8Path(FileObjectPath(ref.attachment_id)), data, hex,
                              &publish_reason)) {
    if (reason != nullptr) *reason = publish_reason;
    return AttachmentFailure("Unable to persist attachment.", publish_reason);
  }
  const std::string alias = FileAliasPath(ref);
  if (alias.empty()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return AttachmentFailure("File attachment reference is invalid.", "INVALID_ATTACHMENT_REF");
  }
  if (!PublishImmutableObject(root_, Utf8Path(alias), data, hex, &publish_reason)) {
    if (reason != nullptr) *reason = publish_reason;
    return AttachmentFailure("Unable to persist attachment.", publish_reason);
  }
  *out = std::move(ref);
  return Status();
}

Status LocalAttachmentStore::ReadFile(const FileAttachmentRef& ref, std::string* data,
                                      std::string* reason) const {
  if (data == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "data 不能为空");
  }
  std::string hex;
  // file-store.ts:58-64：id 形状 + name 必须是已消毒的叶名。
  if (!ParseAttachmentId(ref.attachment_id, &hex) || ref.name != FileLeafName(&ref.name) ||
      ref.name.empty()) {
    if (reason != nullptr) *reason = "INVALID_ATTACHMENT_REF";
    return AttachmentFailure("File attachment reference is invalid.", "INVALID_ATTACHMENT_REF");
  }
  const std::string path = FileAliasPath(ref);
  std::error_code exists_ec;
  if (!fs::is_regular_file(Utf8Path(path), exists_ec)) {
    if (reason != nullptr) *reason = "ATTACHMENT_NOT_FOUND";
    return AttachmentFailure("File attachment object is missing.", "ATTACHMENT_NOT_FOUND");
  }
  std::string bytes;
  if (!ReadWholeFile(Utf8Path(path), &bytes)) {
    if (reason != nullptr) *reason = "ATTACHMENT_READ_FAILED";
    return AttachmentFailure("Unable to read file attachment.", "ATTACHMENT_READ_FAILED");
  }
  // file-store.ts:178-180：长度与 digest 都要对上。
  if (static_cast<std::int64_t>(bytes.size()) != ref.bytes || Sha256Hex(Bytes(bytes)) != hex) {
    if (reason != nullptr) *reason = "ATTACHMENT_CORRUPT";
    return AttachmentFailure("Stored file attachment failed integrity verification.",
                             "ATTACHMENT_CORRUPT");
  }
  *data = std::move(bytes);
  return Status();
}

std::string TextOnlyImageText(const ImageAttachmentRef& ref) {
  // content.ts:78-79 逐字：
  //   const digest = String(ref.attachmentId).slice('sha256:'.length, ... + 8)
  //   return `[image omitted because this model accepts text only; attachment sha256:${digest}]`
  const std::string& id = ref.attachment_id;
  std::string digest;
  const std::size_t prefix = std::string(kAttachmentIdPrefix).size();
  if (id.size() > prefix) digest = id.substr(prefix, std::min<std::size_t>(8, id.size() - prefix));
  return "[image omitted because this model accepts text only; attachment sha256:" + digest + "]";
}

std::string FileHandleText(const FileAttachmentRef& ref, const std::string& readonly_path) {
  // content.ts:152-159 逐字：有路径给「读它」的指令，没有路径给「报告这个限制」那句。
  const std::size_t prefix = std::string(kAttachmentIdPrefix).size();
  const std::string digest =
      ref.attachment_id.size() > prefix
          ? ref.attachment_id.substr(prefix, std::min<std::size_t>(8, ref.attachment_id.size() - prefix))
          : std::string();
  // JSON.stringify(value) 的口径：双引号包裹 + 必要转义。文件名里出现引号/反斜杠
  // 时会走转义；这里用一个最小转义器，避免 printf 出的文本把模型带偏。
  auto quoted = [](const std::string& value) -> std::string {
    std::string out = "\"";
    for (const char c : value) {
      if (c == '"' || c == '\\') {
        out.push_back('\\');
        out.push_back(c);
      } else if (static_cast<unsigned char>(c) < 0x20) {
        // 控制字符按 JSON 的 \u00XX 写法。
        char buf[8];
        std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(c));
        out += buf;
      } else {
        out.push_back(c);
      }
    }
    out.push_back('"');
    return out;
  };
  const std::string identity =
      "File " + quoted(ref.name) + " (" + std::to_string(ref.bytes) + " bytes, sha256:" + digest + ")";
  if (readonly_path.empty()) {
    return "[" + identity +
           " was uploaded, but the current execution environment cannot access a readable path."
           " Report that limitation if its contents are needed; do not claim to have read it.]";
  }
  return "[" + identity + ": verbatim read-only copy saved at " + quoted(readonly_path) +
         ". Read that path with your file tools when its contents are needed; copy it to a"
         " writable location before modifying it. When delegating file work, include this saved"
         " path in the delegation prompt; only subagents sharing this execution environment can"
         " read it.]";
}

std::string BlockWireText(const Json& block) {
  if (!block.is_object()) return std::string();
  const std::string type = block.get_string("type");
  if (type == "image") {
    const Json* ref_json = block.find("attachment");
    ImageAttachmentRef ref;
    if (ref_json == nullptr || !ImageRefFromJson(*ref_json, &ref, nullptr)) return std::string();
    // 原版 ImageBlock 还有 offloaded?: true（types.ts:95）：被 offload 的图在
    // 请求里是「这次没发」的占位（content.ts:234-236 -> offloadedImageText）。
    // 本内核没有 image offload 决策（没实现 dsh-compaction-image-offload），
    // 所以不产出这个分支的文本，只用 text-only 占位。
    return TextOnlyImageText(ref);
  }
  if (type == "file") {
    const Json* ref_json = block.find("attachment");
    FileAttachmentRef ref;
    if (ref_json == nullptr || !FileRefFromJson(*ref_json, &ref, nullptr)) return std::string();
    // 文件恒不原生发给任何 provider：请求里是确定性句柄文本（content.ts:178-181）。
    // 句柄文本里的「只读路径」需要 execution world 的映射（本内核没有 fs provider
    // seam，readonly_path 给空 -> 走「无法访问可读路径」那一支，逐字照原版）。
    return FileHandleText(ref, std::string());
  }
  return std::string();
}

Status SessionAttachment(const Json& args, Json* value, void* user) {
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "返回值指针为空");
  }
  const EndpointContext* ctx = static_cast<const EndpointContext*>(user);
  if (ctx == nullptr || ctx->home_dir.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal, "attachment endpoint has no home dir");
  }
  // Router 的 kRequest 已经剥掉 {request:{...}}，这里拿到的是内层对象。
  // sessionId 只作网关授权范围（原版：「Gateway permission scope only; neither
  // Session existence nor its image references are checked」，types.ts:341）；
  // 所以**不**校验会话是否存在 —— 那是原版明确不做的检查。
  const Json* attachment_json = args.find("attachment");
  if (attachment_json == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "missing \"attachment\"");
  }
  ImageAttachmentRef ref;
  std::string reason;
  if (!ImageRefFromJson(*attachment_json, &ref, &reason)) {
    Json details(JsonObject{});
    details["reason"] = Json(reason.empty() ? std::string("INVALID_ATTACHMENT_REF") : reason);
    return Status::Error(ErrorCode::kArgumentsInvalid, "Attachment reference is invalid.",
                         details.dump());
  }
  LocalAttachmentStore store(ctx->home_dir);
  std::string bytes;
  // commands.ts:427-439：读 + 逐项校验；成功回 {attachment, data}，其中 data 是
  // Buffer.from(stored.data).toString('base64')（命令侧逐字）。
  const Status read = store.ReadImage(ref, &bytes, &reason);
  if (!read.ok()) return read;
  Json out(JsonObject{});
  // commands.ts:430-433：回的是**校验后**的引用（display 字段原样保留）。
  out["attachment"] = ImageRefToJson(ref);
  out["data"] = Json(Base64Encode(Bytes(bytes)));
  *value = std::move(out);
  return Status();
}


// ---------------------------------------------------------------- 上传端点

namespace {

/// 上传端点通用：base64 解码 + 大小上限（先按编码长度粗筛，避免为超大包真的解码）。
Status DecodeUpload(const Json& args, std::int64_t max_bytes, std::string* out) {
  const Json* data = args.find("data");
  if (data == nullptr || !data->is_string()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "missing data (base64 string)");
  }
  const std::string encoded = data->as_string();
  if (encoded.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "data is empty");
  const std::int64_t encoded_limit = (max_bytes / 3) * 4 + 4;  // base64 膨胀 4/3
  if (static_cast<std::int64_t>(encoded.size()) > encoded_limit) {
    return Status::Error(ErrorCode::kUnsupported,
                         "upload exceeds the size limit (" + std::to_string(max_bytes) +
                             " bytes after decoding)");
  }
  std::string decoded;
  if (!Base64Decode(encoded, &decoded)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "data is not valid base64");
  }
  if (static_cast<std::int64_t>(decoded.size()) > max_bytes) {
    return Status::Error(ErrorCode::kUnsupported,
                         "upload exceeds the size limit (" + std::to_string(max_bytes) +
                             " bytes after decoding)");
  }
  *out = std::move(decoded);
  return Status();
}

/// 可选显示名：缺席或不是字符串都当「没有名字」。
const std::string* OptionalName(const Json& args, std::string* holder) {
  const Json* name = args.find("name");
  if (name == nullptr || !name->is_string()) return nullptr;
  holder->assign(name->as_string());
  return holder;
}

}  // namespace

Status UploadFile(const Json& args, Json* value, void* user) {
  auto* ctx = static_cast<EndpointContext*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "fileUploads/uploadFile needs a value");
  }
  if (ctx == nullptr || ctx->home_dir.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal, "attachment store has no home_dir");
  }
  std::string bytes;
  const Status decoded = DecodeUpload(args, kMaxUploadFileBytes, &bytes);
  if (!decoded.ok()) return decoded;
  std::string name_holder;
  LocalAttachmentStore store(ctx->home_dir);
  FileAttachmentRef ref;
  std::string reason;
  const Status saved = store.SaveFile(bytes, OptionalName(args, &name_holder), &ref, &reason);
  if (!saved.ok()) {
    Json details(JsonObject{});
    details["reason"] = Json(reason.empty() ? std::string("ATTACHMENT_WRITE_FAILED") : reason);
    return Status::Error(ErrorCode::kIo, "cannot store the uploaded file", details.dump());
  }
  Json out(JsonObject{});
  out["file"] = FileRefToJson(ref);
  *value = std::move(out);
  return Status();
}

Status UploadImage(const Json& args, Json* value, void* user) {
  auto* ctx = static_cast<EndpointContext*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "fileUploads/uploadImage needs a value");
  }
  if (ctx == nullptr || ctx->home_dir.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal, "attachment store has no home_dir");
  }
  // mediaType 必填且只认四种（store.ts:56-65 的 IMAGE_TYPE_MISMATCH 前提）。
  const std::string media_type = args.get_string("mediaType");
  if (media_type.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "missing mediaType");
  }
  if (media_type != "image/png" && media_type != "image/jpeg" &&
      media_type != "image/webp" && media_type != "image/gif") {
    return Status::Error(ErrorCode::kUnsupported, "unsupported mediaType " + media_type +
                                           " (expected image/png, image/jpeg, image/webp, image/gif)");
  }
  std::string bytes;
  const Status decoded = DecodeUpload(args, kDefaultMaxImageBytes, &bytes);
  if (!decoded.ok()) return decoded;
  std::string name_holder;
  LocalAttachmentStore store(ctx->home_dir);
  ImageAttachmentRef ref;
  std::string reason;
  const Status saved =
      store.SaveImage(bytes, media_type, OptionalName(args, &name_holder), &ref, &reason);
  if (!saved.ok()) {
    Json details(JsonObject{});
    details["reason"] = Json(reason.empty() ? std::string("ATTACHMENT_WRITE_FAILED") : reason);
    return Status::Error(ErrorCode::kArgumentsInvalid, "cannot accept the uploaded image",
                         details.dump());
  }
  Json out(JsonObject{});
  out["image"] = ImageRefToJson(ref);
  *value = std::move(out);
  return Status();
}
}  // namespace attachment
}  // namespace dsh