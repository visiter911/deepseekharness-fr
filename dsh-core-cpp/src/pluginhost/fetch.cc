// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/fetch.cc —— 插件「下载 + 解包」链路（不含 JS 编译）。
//
// ===========================================================================
// tar / gzip 的处理范围（本文件只实现到「够装插件」为止）
// ===========================================================================
// gzip：
//   * 构建时找到 zlib（NDK sysroot 自带 zlib.h + libz.a）就用 inflateInit2(15+32)，
//     支持 gzip 与 zlib 两种头；找不到（例如桌面 MSVC 没有 zlib 开发包）就退回
//     本文件自带的最小 inflate —— 只吃 raw deflate 的三种块（stored /
//     fixed-huffman / dynamic-huffman），足够解 npm 与 codeload 的产物。
//   * 两种情况都会校验 gzip 尾部（CRC32 + ISIZE 低 32 位），截断/损坏能报出来。
//   * 多成员 gzip（两个 concat 的 gzip 流）只解第一个成员，其余忽略——npm 与
//     codeload 都不会产生多成员流，不为它增加复杂度。
//
// tar：
//   * 只认 ustar（含 GNU 的 'L' 长文件名、PAX 'x' 的 path= 覆盖）。
//   * 处理：普通文件（'0' / '\0'）、目录（'5'）、PAX 'x'、GNU 长名 'L'。
//   * 一律跳过：符号链接 '2'、硬链接 '1'、字符/块设备 '3'/'4'、FIFO '6'、
//     GNU sparse 'S' 等。跳过而不是报错，是因为 npm 包里经常带 bin 链接；
//     但绝不按链接目标落盘——否则一个 ../../etc/x 的软链就能让后续写入逃逸。
//   * 上限：下载体 20 MB、解压后总量 20 MB、单条目 20 MB、条目 8192 个、
//     单个路径 1024 字节。单条目上限是 1.9.21 审计高 #4 补的：tar 头里的
//     size 是攻击者可控的 12 位八进制（最大约 8 GiB），原先用 `data_off + size`
//     判越界，size 取大值时会回绕通过检查。
//   * 只解第一层，不递归解包内嵌的 .tar.gz / .zip（插件里不该有）。
//
// ===========================================================================
// 安全边界
// ===========================================================================
// 1) 条目名先规范化：拒绝绝对路径、盘符（C:\ / C:/）、任何 ".." 段、NUL 字符；
//    然后**拼接之后**再做一次前缀校验（root + '/' 必须是最终路径的前缀）。
//    只做字符串过滤是不够的：像 "a/../../b" 这种写法折叠后仍可能指向 root 外，
//    所以规范化和拼接后校验两道都要有，缺一不可。
// 2) 解包先落到 pluginsDir 下的临时暂存目录（.staging-<pid>-<rand>），全部目录
//    由本层创建，不跟随既有符号链接；成功后才整体 rename 成 <plugins>/<id>，
//    任何一步失败都删掉暂存目录，不留下半个插件。
// 3) id 必须是安全目录名（只含 [A-Za-z0-9._@-]，不以 '.' 开头，不含 '/'），
//    从 package.json 的 name 派生；不合法直接拒绝，不允许退化成 "把 name
//    当路径拼进去"。
// 4) 不解压到 pluginsDir 之外、不写 pluginsDir 之外：所有写路径都过 SafeJoin。
// 5) 不执行、不 eval 解包出来的任何内容；本层只产出文件与 manifest.json。
#include "dsh/pluginhost/fetch.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <system_error>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "fetch_internal.h"

#if defined(DSH_HAVE_ZLIB)
#include <zlib.h>
#endif

namespace fs = std::filesystem;

namespace dsh::pluginhost {
namespace archive {
namespace {

// ---------------------------------------------------------------- 路径工具

/// 把 fs::path 转 std::string（C++20 的 u8string 是 char8_t，不能隐式转）。
std::string Utf8(const fs::path& p) {
  const auto s = p.u8string();
  return std::string(s.begin(), s.end());
}

bool IsDigit(char c) { return c >= '0' && c <= '9'; }

/// 去掉首尾空白的视图（只处理 ASCII 空白，够用）。
std::string Trim(std::string_view s) {
  std::size_t b = 0;
  std::size_t e = s.size();
  while (b < e && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) ++b;
  while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' ||
                   s[e - 1] == '\n')) {
    --e;
  }
  return std::string(s.substr(b, e - b));
}

/// 读八进制数字段；GNU base-256（首字节 0x80）也认。
bool ParseTarNumber(const char* field, std::size_t len, std::uint64_t* out) {
  if (len == 0) return false;
  const auto* p = reinterpret_cast<const unsigned char*>(field);
  if ((p[0] & 0x80) != 0) {  // GNU base-256
    std::uint64_t v = p[0] & 0x7f;
    for (std::size_t i = 1; i < len; ++i) v = (v << 8) | p[i];
    *out = v;
    return true;
  }
  std::size_t i = 0;
  while (i < len && (p[i] == ' ' || p[i] == '\0')) ++i;
  std::uint64_t v = 0;
  bool any = false;
  for (; i < len; ++i) {
    if (p[i] == ' ' || p[i] == '\0') break;
    if (p[i] < '0' || p[i] > '7') return false;
    v = v * 8 + static_cast<std::uint64_t>(p[i] - '0');
    any = true;
  }
  if (!any) {
    *out = 0;
    return true;  // 空字段按 0 处理（ustar 的目录 size 常为空）
  }
  *out = v;
  return true;
}

}  // namespace

bool IsSafePluginId(std::string_view id) {
  if (id.empty() || id.size() > 128) return false;
  if (id.front() == '.' || id.front() == '/') return false;
  for (char c : id) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' ||
                    c == '@';
    if (!ok) return false;
  }
  return true;
}

bool SafeRelativePath(std::string_view raw, std::string* normalized) {
  if (normalized == nullptr) return false;
  normalized->clear();
  if (raw.empty() || raw.size() > 1024) return false;
  // NUL 会让文件名在系统调用处被截断，等价于绕过校验。
  if (raw.find('\0') != std::string_view::npos) return false;
  // 绝对路径与盘符一律拒绝（Windows 上 "C:foo" 也是绝对引用）。
  if (raw.front() == '/') return false;
  if (raw.size() >= 2 && raw[1] == ':' && ((raw[0] >= 'A' && raw[0] <= 'Z') ||
                                          (raw[0] >= 'a' && raw[0] <= 'z'))) {
    return false;
  }
  std::string out;
  out.reserve(raw.size());
  std::size_t start = 0;
  while (start <= raw.size()) {
    std::size_t slash = raw.find('/', start);
    if (slash == std::string_view::npos) slash = raw.size();
    const std::string_view seg = raw.substr(start, slash - start);
    if (!seg.empty() && seg != ".") {
      if (seg == "..") return false;  // 任何 ".." 段都拒绝，不做折叠
      if (seg.find('\\') != std::string_view::npos) return false;  // 反斜杠不分段
      if (!out.empty()) out.push_back('/');
      out.append(seg);
    }
    if (slash == raw.size()) break;
    start = slash + 1;
  }
  if (out.empty() || out.size() > 1024) return false;
  *normalized = std::move(out);
  return true;
}

Status SafeJoin(const std::string& root, std::string_view normalized,
                std::string* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "SafeJoin: out is null");
  }
  std::string norm;
  if (!SafeRelativePath(normalized, &norm)) {
    return Status::Error(ErrorCode::kForbidden,
                         "路径不安全（绝对路径/.. 段/非法字符）: " +
                             std::string(normalized));
  }
  std::error_code ec;
  const fs::path root_abs = fs::weakly_canonical(fs::path(root), ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo, "canonical " + root + ": " + ec.message());
  }
  std::string joined = Utf8(root_abs);
  if (!joined.empty() && joined.back() != '/') joined.push_back('/');
  joined += norm;
  // 拼接后再校验一次：正常路径不会包含 ".."，这里等于再确认一遍。
  if (joined.find("/../") != std::string::npos) {
    return Status::Error(ErrorCode::kForbidden, "路径逃逸被拦截: " + std::string(normalized));
  }
  *out = std::move(joined);
  return Status();
}

// ---------------------------------------------------------------- gzip

namespace {

// ---- 最小 inflate（zlib 缺失时的退路；只做 raw deflate） ----
//
// 整段只在**没有** zlib 的构建里才有意义，所以用 DSH_HAVE_ZLIB 圈起来：
// 否则编进 zlib 的构建会留下「未使用函数」告警（-Wall -Wextra 下很扎眼）。
#if !defined(DSH_HAVE_ZLIB)

constexpr int kMaxHuffBits = 15;

struct BitCursor {
  const std::uint8_t* data = nullptr;
  std::size_t size = 0;
  std::size_t pos = 0;
  std::uint32_t buf = 0;
  int count = 0;

  bool Need(int n) {
    while (count < n) {
      if (pos >= size) return false;
      buf |= static_cast<std::uint32_t>(data[pos++]) << count;
      count += 8;
    }
    return true;
  }
  /// @returns 0 成功；-1 数据不足。
  int Bits(int n, std::uint32_t* out) {
    if (n == 0) {
      *out = 0;
      return 0;
    }
    if (!Need(n)) return -1;
    *out = buf & ((1u << n) - 1u);
    buf >>= n;
    count -= n;
    return 0;
  }
  void Align() {
    buf = 0;
    count = 0;
  }
};

struct Huffman {
  std::uint16_t count[kMaxHuffBits + 1];
  std::uint16_t symbol[288];
};

/// 构建 canonical Huffman 表；返回 -1 表示超订（非法码表）。
int BuildHuffman(Huffman* h, const std::uint8_t* lengths, int n) {
  for (int i = 0; i <= kMaxHuffBits; ++i) h->count[i] = 0;
  for (int i = 0; i < n; ++i) h->count[lengths[i]]++;
  if (h->count[0] == n) return 0;  // 没有码字：留空表
  int left = 1;
  for (int len = 1; len <= kMaxHuffBits; ++len) {
    left <<= 1;
    left -= h->count[len];
    if (left < 0) return -1;
  }
  std::uint16_t offs[kMaxHuffBits + 2];
  offs[1] = 0;
  for (int len = 1; len <= kMaxHuffBits; ++len) {
    offs[len + 1] = static_cast<std::uint16_t>(offs[len] + h->count[len]);
  }
  for (int i = 0; i < n; ++i) {
    if (lengths[i] != 0) h->symbol[offs[lengths[i]]++] = static_cast<std::uint16_t>(i);
  }
  return 0;
}

/// @returns 符号值，或 -1（数据不足/非法码）。
int DecodeSym(BitCursor* br, const Huffman* h) {
  int code = 0;
  int first = 0;
  int index = 0;
  for (int len = 1; len <= kMaxHuffBits; ++len) {
    std::uint32_t b = 0;
    if (br->Bits(1, &b) != 0) return -1;
    code |= static_cast<int>(b);
    const int count = h->count[len];
    if (code - count < first) {
      return h->symbol[index + (code - first)];
    }
    index += count;
    first += count;
    first <<= 1;
    code <<= 1;
  }
  return -1;
}

// RFC 1951 §3.2.5 的长度/距离基表。
constexpr std::uint16_t kLenBase[29] = {
    3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23, 27,
    31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
constexpr std::uint8_t kLenExtra[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1,
                                        1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4,
                                        4, 4, 5, 5, 5, 5, 0};
constexpr std::uint16_t kDistBase[30] = {
    1,    2,    3,    4,    5,    7,     9,     13,    17,  25,
    33,   49,   65,   97,   129,  193,   257,   385,   513, 769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
constexpr std::uint8_t kDistExtra[30] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3,
                                         4, 4, 5, 5, 6, 6, 7, 7, 8, 8,
                                         9, 9, 10, 10, 11, 11, 12, 12, 13, 13};

/// @returns 0 成功；-1 数据错误；-2 输出超限。
int InflateCodes(BitCursor* br, const Huffman* lencode, const Huffman* distcode,
                 std::string* out, std::size_t max_out) {
  for (;;) {
    const int sym = DecodeSym(br, lencode);
    if (sym < 0) return -1;
    if (sym < 256) {
      if (out->size() >= max_out) return -2;
      out->push_back(static_cast<char>(sym));
      continue;
    }
    if (sym == 256) return 0;  // end of block
    const int li = sym - 257;
    if (li < 0 || li >= 29) return -1;
    std::uint32_t extra = 0;
    if (br->Bits(kLenExtra[li], &extra) != 0) return -1;
    const std::size_t len = static_cast<std::size_t>(kLenBase[li]) + extra;
    const int dsym = DecodeSym(br, distcode);
    if (dsym < 0 || dsym >= 30) return -1;
    if (br->Bits(kDistExtra[dsym], &extra) != 0) return -1;
    const std::size_t dist = static_cast<std::size_t>(kDistBase[dsym]) + extra;
    if (dist == 0 || dist > out->size()) return -1;
    if (out->size() + len > max_out) return -2;
    for (std::size_t i = 0; i < len; ++i) {
      out->push_back((*out)[out->size() - dist]);
    }
  }
}

int InflateStored(BitCursor* br, std::string* out, std::size_t max_out) {
  br->Align();
  std::uint32_t len = 0;
  std::uint32_t nlen = 0;
  if (br->Bits(16, &len) != 0 || br->Bits(16, &nlen) != 0) return -1;
  if ((len & 0xffffu) != ((~nlen) & 0xffffu)) return -1;
  if (out->size() + len > max_out) return -2;
  if (br->pos + len > br->size) return -1;
  out->append(reinterpret_cast<const char*>(br->data + br->pos), len);
  br->pos += len;
  return 0;
}

int InflateFixed(BitCursor* br, std::string* out, std::size_t max_out) {
  std::uint8_t lengths[288];
  int i = 0;
  for (; i < 144; ++i) lengths[i] = 8;
  for (; i < 256; ++i) lengths[i] = 9;
  for (; i < 280; ++i) lengths[i] = 7;
  for (; i < 288; ++i) lengths[i] = 8;
  Huffman lencode{};
  if (BuildHuffman(&lencode, lengths, 288) != 0) return -1;
  std::uint8_t dist_lengths[30];
  for (i = 0; i < 30; ++i) dist_lengths[i] = 5;
  Huffman distcode{};
  if (BuildHuffman(&distcode, dist_lengths, 30) != 0) return -1;
  return InflateCodes(br, &lencode, &distcode, out, max_out);
}

int InflateDynamic(BitCursor* br, std::string* out, std::size_t max_out) {
  std::uint32_t hlit = 0;
  std::uint32_t hdist = 0;
  std::uint32_t hclen = 0;
  if (br->Bits(5, &hlit) != 0 || br->Bits(5, &hdist) != 0 ||
      br->Bits(4, &hclen) != 0) {
    return -1;
  }
  const int nlen = 257 + static_cast<int>(hlit);
  const int ndist = 1 + static_cast<int>(hdist);
  const int ncode = 4 + static_cast<int>(hclen);
  static const std::uint8_t kOrder[19] = {16, 17, 18, 0, 8,  7, 9,  6, 10, 5,
                                          11, 4,  12, 3, 13, 2, 14, 1, 15};
  std::uint8_t lengths[320] = {0};
  for (int i = 0; i < ncode; ++i) {
    std::uint32_t v = 0;
    if (br->Bits(3, &v) != 0) return -1;
    lengths[kOrder[i]] = static_cast<std::uint8_t>(v);
  }
  Huffman lencode{};
  if (BuildHuffman(&lencode, lengths, 19) != 0) return -1;
  int index = 0;
  while (index < nlen + ndist) {
    const int sym = DecodeSym(br, &lencode);
    if (sym < 0) return -1;
    if (sym < 16) {
      lengths[index++] = static_cast<std::uint8_t>(sym);
      continue;
    }
    int rep = 0;
    std::uint8_t value = 0;
    std::uint32_t extra = 0;
    if (sym == 16) {
      if (index == 0) return -1;
      value = lengths[index - 1];
      if (br->Bits(2, &extra) != 0) return -1;
      rep = 3 + static_cast<int>(extra);
    } else if (sym == 17) {
      if (br->Bits(3, &extra) != 0) return -1;
      rep = 3 + static_cast<int>(extra);
    } else if (sym == 18) {
      if (br->Bits(7, &extra) != 0) return -1;
      rep = 11 + static_cast<int>(extra);
    } else {
      return -1;
    }
    if (index + rep > nlen + ndist) return -1;
    while (rep-- > 0) lengths[index++] = value;
  }
  if (lengths[256] == 0) return -1;  // 缺 end-of-block 码
  Huffman distcode{};
  if (BuildHuffman(&lencode, lengths, nlen) < 0) return -1;
  if (BuildHuffman(&distcode, lengths + nlen, ndist) < 0) return -1;
  return InflateCodes(br, &lencode, &distcode, out, max_out);
}

/// raw deflate 解码。
/// @returns 0 成功；-1 数据错误；-2 输出超限。
int InflateRaw(const std::uint8_t* data, std::size_t size, std::string* out,
               std::size_t max_out) {
  BitCursor br{data, size, 0, 0, 0};
  bool last = false;
  while (!last) {
    std::uint32_t bfinal = 0;
    std::uint32_t btype = 0;
    if (br.Bits(1, &bfinal) != 0) return -1;
    if (br.Bits(2, &btype) != 0) return -1;
    int rc = -1;
    switch (btype) {
      case 0: rc = InflateStored(&br, out, max_out); break;
      case 1: rc = InflateFixed(&br, out, max_out); break;
      case 2: rc = InflateDynamic(&br, out, max_out); break;
      default: return -1;
    }
    if (rc != 0) return rc;
    last = (bfinal != 0);
  }
  return 0;
}

#endif  // !DSH_HAVE_ZLIB

/// CRC32（poly 0xEDB88320），只用于校验 gzip 尾部。
///
/// 表用立即求值的 constexpr 数组：原先的 `static bool init` 是非原子的读-改-写，
/// 两个线程同时首次调用会并发写 table（1.9.21 审计低 #17）。
/// 编译期算完就不存在初始化竞争，也不需要 call_once 的锁。
struct Crc32Table {
  std::uint32_t v[256];
};
constexpr Crc32Table MakeCrc32Table() {
  Crc32Table t{};
  for (std::uint32_t i = 0; i < 256; ++i) {
    std::uint32_t c = i;
    for (int k = 0; k < 8; ++k) c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
    t.v[i] = c;
  }
  return t;
}
constexpr Crc32Table kCrc32Table = MakeCrc32Table();

std::uint32_t Crc32(const std::uint8_t* data, std::size_t n) {
  const std::uint32_t* table = kCrc32Table.v;
  std::uint32_t crc = 0xFFFFFFFFu;
  for (std::size_t i = 0; i < n; ++i) {
    crc = table[(crc ^ data[i]) & 0xffu] ^ (crc >> 8);
  }
  return crc ^ 0xFFFFFFFFu;
}

/// 解析 gzip 头，返回 deflate 数据的起始偏移；不是 gzip 返回 npos。
std::size_t GzipHeaderSize(const std::uint8_t* d, std::size_t n, std::string* err) {
  if (n < 18) {
    if (err != nullptr) *err = "gzip 数据不足 18 字节";
    return std::string::npos;
  }
  if (d[0] != 0x1f || d[1] != 0x8b) {
    if (err != nullptr) *err = "不是 gzip 流（magic 不符）";
    return std::string::npos;
  }
  if (d[2] != 8) {
    if (err != nullptr) *err = "gzip 压缩方法不是 deflate";
    return std::string::npos;
  }
  const std::uint8_t flags = d[3];
  std::size_t pos = 10;
  if ((flags & 0x04) != 0) {  // FEXTRA
    if (pos + 2 > n) return std::string::npos;
    const std::size_t xlen = static_cast<std::size_t>(d[pos]) |
                             (static_cast<std::size_t>(d[pos + 1]) << 8);
    pos += 2 + xlen;
    if (pos > n) return std::string::npos;
  }
  if ((flags & 0x08) != 0) {  // FNAME
    while (pos < n && d[pos] != 0) ++pos;
    if (pos >= n) return std::string::npos;
    ++pos;
  }
  if ((flags & 0x10) != 0) {  // FCOMMENT
    while (pos < n && d[pos] != 0) ++pos;
    if (pos >= n) return std::string::npos;
    ++pos;
  }
  if ((flags & 0x02) != 0) pos += 2;  // FHCRC
  if (pos > n) return std::string::npos;
  return pos;
}

}  // namespace

Status Gunzip(std::string_view input, std::size_t max_out, std::string* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "Gunzip: out is null");
  }
  out->clear();
  const auto* d = reinterpret_cast<const std::uint8_t*>(input.data());
  std::string header_err;
  const std::size_t start = GzipHeaderSize(d, input.size(), &header_err);
  if (start == std::string::npos) {
    return Status::Error(ErrorCode::kParse, "gzip 解包失败: " + header_err);
  }
  // 尾部 8 字节：CRC32 + ISIZE。
  if (input.size() < start + 8) {
    return Status::Error(ErrorCode::kParse, "gzip 解包失败: 缺少尾部校验");
  }
  const std::size_t deflate_end = input.size() - 8;
#if defined(DSH_HAVE_ZLIB)
  z_stream stream{};
  // 15 表示 deflate 窗口上限，+32 让 zlib 自动识别 gzip 头。
  if (::inflateInit2(&stream, 15 + 32) != Z_OK) {
    return Status::Error(ErrorCode::kGatewayInternal, "zlib inflateInit2 失败");
  }
  stream.next_in = const_cast<Bytef*>(reinterpret_cast<const Bytef*>(input.data()));
  stream.avail_in = static_cast<uInt>(input.size());
  std::string buffer;
  buffer.resize(64 * 1024);
  int rc = Z_OK;
  for (;;) {
    stream.next_out = reinterpret_cast<Bytef*>(buffer.data());
    stream.avail_out = static_cast<uInt>(buffer.size());
    rc = ::inflate(&stream, Z_NO_FLUSH);
    const std::size_t produced = buffer.size() - stream.avail_out;
    if (out->size() + produced > max_out) {
      ::inflateEnd(&stream);
      return Status::Error(ErrorCode::kParse,
                           "解压后超过上限（" + std::to_string(max_out) + " 字节）");
    }
    out->append(buffer.data(), produced);
    if (rc == Z_STREAM_END) break;
    if (rc != Z_OK && rc != Z_BUF_ERROR) {
      const std::string why = stream.msg != nullptr ? stream.msg : "未知错误";
      ::inflateEnd(&stream);
      return Status::Error(ErrorCode::kParse, "gzip 解包失败: " + why);
    }
    if (produced == 0 && stream.avail_in == 0) {
      ::inflateEnd(&stream);
      return Status::Error(ErrorCode::kParse, "gzip 解包失败: 数据被截断");
    }
  }
  ::inflateEnd(&stream);
#else
  const int rc = InflateRaw(d + start, deflate_end - start, out, max_out);
  if (rc == -2) {
    return Status::Error(ErrorCode::kParse,
                         "解压后超过上限（" + std::to_string(max_out) + " 字节）");
  }
  if (rc != 0) {
    return Status::Error(ErrorCode::kParse, "gzip 解包失败: deflate 数据损坏或被截断");
  }
#endif
  // 尾部校验：CRC32 与 ISIZE（允许 ISIZE 是 2^32 取模后的值）。
  const std::uint32_t want_crc = static_cast<std::uint32_t>(d[deflate_end]) |
                                 (static_cast<std::uint32_t>(d[deflate_end + 1]) << 8) |
                                 (static_cast<std::uint32_t>(d[deflate_end + 2]) << 16) |
                                 (static_cast<std::uint32_t>(d[deflate_end + 3]) << 24);
  const std::uint32_t want_size =
      static_cast<std::uint32_t>(d[deflate_end + 4]) |
      (static_cast<std::uint32_t>(d[deflate_end + 5]) << 8) |
      (static_cast<std::uint32_t>(d[deflate_end + 6]) << 16) |
      (static_cast<std::uint32_t>(d[deflate_end + 7]) << 24);
  if ((out->size() & 0xffffffffu) != want_size) {
    return Status::Error(ErrorCode::kParse, "gzip 解包失败: ISIZE 不匹配");
  }
  if (Crc32(reinterpret_cast<const std::uint8_t*>(out->data()), out->size()) !=
      want_crc) {
    return Status::Error(ErrorCode::kParse, "gzip 解包失败: CRC32 不匹配");
  }
  return Status();
}

// ---------------------------------------------------------------- tar

namespace {

constexpr std::size_t kTarBlock = 512;
constexpr std::size_t kMaxTarEntries = 8192;
/// 单个 tar 条目（解压后）的字节上限：tar 头里的 size 是 12 位八进制（最大约
/// 8 GiB），且是攻击者可控的 64 位值，不设上限会让 'L'/'x' 直接按它构造字符串。
constexpr std::uint64_t kMaxUntarEntryBytes = 20ull * 1024 * 1024;

/// 一个待写出的条目（数据只是 tar 缓冲里的视图，不复制）。
struct TarEntry {
  std::string name;  ///< 已应用 PAX/GNU 长名后的原始名字
  char type = '0';
  const char* data = nullptr;
  std::size_t size = 0;
};

/// 取 tar 头里的字符串字段（不以 NUL 结尾时取满）。
std::string Field(const char* block, std::size_t off, std::size_t len) {
  std::size_t n = 0;
  while (n < len && block[off + n] != '\0') ++n;
  return std::string(block + off, n);
}

/// 校验 tar 头 checksum（同时接受有符号与无符号累加，GNU 两种都有）。
bool ChecksumOk(const char* block) {
  std::uint64_t want = 0;
  if (!ParseTarNumber(block + 148, 8, &want)) return false;
  std::uint64_t unsigned_sum = 0;
  std::int64_t signed_sum = 0;
  for (std::size_t i = 0; i < kTarBlock; ++i) {
    const unsigned char c =
        (i >= 148 && i < 156) ? static_cast<unsigned char>(' ')
                              : static_cast<unsigned char>(block[i]);
    unsigned_sum += c;
    signed_sum += static_cast<std::int8_t>(c);
  }
  return want == unsigned_sum ||
         (signed_sum >= 0 && want == static_cast<std::uint64_t>(signed_sum));
}

/// 解析 PAX 记录（"<len> <key>=<value>\n"），只关心 path。
std::string PaxPath(const char* data, std::size_t size) {
  std::string path;
  std::size_t pos = 0;
  while (pos < size) {
    std::size_t sp = pos;
    while (sp < size && IsDigit(data[sp])) ++sp;
    if (sp == pos || sp >= size || data[sp] != ' ') break;
    std::size_t record_len = 0;
    for (std::size_t i = pos; i < sp; ++i) {
      record_len = record_len * 10 + static_cast<std::size_t>(data[i] - '0');
    }
    if (record_len == 0 || pos + record_len > size) break;
    const std::string_view record(data + pos, record_len);
    const std::size_t eq = record.find('=');
    if (eq != std::string_view::npos) {
      std::string_view key = record.substr(sp - pos + 1, eq - (sp - pos + 1));
      std::string_view value = record.substr(eq + 1);
      while (!value.empty() && (value.back() == '\n' || value.back() == '\0')) {
        value.remove_suffix(1);
      }
      if (key == "path") path = std::string(value);
    }
    pos += record_len;
  }
  return path;
}

}  // namespace

Status Untar(std::string_view tar, const std::string& dest_dir,
             std::size_t max_total, bool strip_single_root, Stats* stats) {
  Stats local;
  Stats* st = stats != nullptr ? stats : &local;
  *st = Stats{};

  // ---- 1. 先把全部头解析成条目（数据用视图），期间不做任何写 ----
  std::vector<TarEntry> entries;
  entries.reserve(64);
  std::string long_name;   // GNU 'L' 提供的下一个名字
  std::string pax_path;    // PAX 'x' 提供的下一个名字
  std::size_t pos = 0;
  while (pos + kTarBlock <= tar.size()) {
    const char* block = tar.data() + pos;
    // 全零块 = 归档结束。
    bool all_zero = true;
    for (std::size_t i = 0; i < kTarBlock; ++i) {
      if (block[i] != '\0') {
        all_zero = false;
        break;
      }
    }
    if (all_zero) break;
    if (entries.size() >= kMaxTarEntries) {
      return Status::Error(ErrorCode::kParse, "tar 条目数超过上限");
    }
    if (!ChecksumOk(block)) {
      return Status::Error(ErrorCode::kParse, "tar 头 checksum 校验失败");
    }
    std::uint64_t size = 0;
    if (!ParseTarNumber(block + 124, 12, &size)) {
      return Status::Error(ErrorCode::kParse, "tar 头 size 字段非法");
    }
    const char type = block[156];
    const std::size_t data_off = pos + kTarBlock;
    // 边界一律用**减法**比较：`data_off + size` 在 size 取 64 位大值时回绕，
    // 回绕后会「通过」检查，接着 'L' 就以这个巨大长度构造字符串
    // （length_error / bad_alloc / 越过缓冲读取）。先比上限再比剩余空间，
    // 且 data_off <= tar.size() 已由 while 条件保证，减法不会下溢。
    if (size > kMaxUntarEntryBytes) {
      return Status::Error(ErrorCode::kParse, "tar 条目过大");
    }
    if (size > static_cast<std::uint64_t>(tar.size() - data_off)) {
      return Status::Error(ErrorCode::kParse, "tar 数据被截断");
    }
    // ustar 的 prefix 字段（长路径的旧式拼法）。
    std::string name = Field(block, 0, 100);
    if (std::strncmp(block + 257, "ustar", 5) == 0) {
      const std::string prefix = Field(block, 345, 155);
      if (!prefix.empty()) name = prefix + "/" + name;
    }
    // 对齐步进：只做取模与减法，不做 `size + 511` 这种可能溢出的加法。
    {
      const std::size_t r = static_cast<std::size_t>(size) % kTarBlock;
      const std::size_t pad = r == 0 ? 0 : (kTarBlock - r);
      // 剩余空间必须容得下「补齐块」，否则下一个头会落在缓冲之外。
      const std::size_t remaining =
          tar.size() - data_off - static_cast<std::size_t>(size);
      if (pad > remaining) {
        return Status::Error(ErrorCode::kParse, "tar 数据被截断");
      }
      pos = data_off + static_cast<std::size_t>(size) + pad;
    }

    if (type == 'L') {  // GNU 长文件名：数据就是下一个条目的名字
      long_name.assign(block + kTarBlock, static_cast<std::size_t>(size));
      const std::size_t nul = long_name.find('\0');
      if (nul != std::string::npos) long_name.resize(nul);
      continue;
    }
    if (type == 'x') {  // PAX 扩展头
      pax_path = PaxPath(block + kTarBlock, static_cast<std::size_t>(size));
      continue;
    }
    if (type == 'g') continue;  // 全局 PAX 头：忽略
    if (!pax_path.empty()) {
      name = pax_path;
      pax_path.clear();
    } else if (!long_name.empty()) {
      name = long_name;
      long_name.clear();
    }
    TarEntry entry;
    entry.name = name;
    entry.type = type;
    entry.data = block + kTarBlock;
    entry.size = static_cast<std::size_t>(size);
    entries.push_back(std::move(entry));
  }
  if (entries.empty()) {
    return Status::Error(ErrorCode::kParse, "tar 里没有任何条目");
  }

  // ---- 2. 决定是否剥掉唯一的顶层目录（npm 的 "package/"、github 的 "repo-ref/"）----
  std::string root_name;
  bool single_root = strip_single_root;
  if (single_root) {
    for (const TarEntry& e : entries) {
      std::string norm;
      if (!SafeRelativePath(e.name, &norm)) {
        // 不安全路径留给第 3 步统一报错，这里不吞。
        single_root = false;
        break;
      }
      const std::size_t slash = norm.find('/');
      if (slash == std::string::npos) {
        single_root = false;  // 顶层直接是文件：不能剥
        break;
      }
      const std::string top = norm.substr(0, slash);
      if (root_name.empty()) {
        root_name = top;
      } else if (root_name != top) {
        single_root = false;
        break;
      }
    }
  }
  if (single_root && !root_name.empty()) {
    st->root_stripped = root_name;
  } else {
    root_name.clear();
  }

  // ---- 3. 逐条落盘（每条都过 SafeJoin，拼接后校验前缀）----
  std::error_code ec;
  for (const TarEntry& e : entries) {
    std::string norm;
    if (!SafeRelativePath(e.name, &norm)) {
      return Status::Error(ErrorCode::kForbidden,
                           "路径逃逸被拦截（绝对路径或含 .. 段）: " + e.name);
    }
    if (!root_name.empty()) {
      // 只剥一次，且必须真的匹配前缀（"package" vs "package-evil" 不能混）。
      if (norm == root_name) continue;
      if (norm.size() > root_name.size() + 1 &&
          norm.compare(0, root_name.size(), root_name) == 0 &&
          norm[root_name.size()] == '/') {
        norm = norm.substr(root_name.size() + 1);
      }
    }
    if (norm.empty()) continue;

    std::string target;
    const Status joined = SafeJoin(dest_dir, norm, &target);
    if (!joined.ok()) {
      return Status::Error(ErrorCode::kForbidden,
                           "路径逃逸被拦截: " + e.name + " -> " + joined.message());
    }

    const bool is_dir = (e.type == '5') || (!norm.empty() && norm.back() == '/');
    if (is_dir) {
      fs::create_directories(fs::path(target), ec);
      if (ec) {
        return Status::Error(ErrorCode::kIo, "建目录失败 " + target + ": " + ec.message());
      }
      ++st->dirs;
      continue;
    }
    // 符号链接/硬链接/设备/FIFO 等一律跳过（不按链接目标写盘）。
    if (e.type != '0' && e.type != '\0' && e.type != '7') {
      ++st->skipped;
      continue;
    }
    if (e.size > max_total || st->total_bytes + e.size > max_total) {
      return Status::Error(ErrorCode::kParse,
                           "解压后总量超过上限（" + std::to_string(max_total) + " 字节）");
    }
    fs::path target_path(target);
    if (target_path.has_parent_path()) {
      fs::create_directories(target_path.parent_path(), ec);
      if (ec) {
        return Status::Error(ErrorCode::kIo,
                             "建目录失败 " + Utf8(target_path.parent_path()) + ": " +
                                 ec.message());
      }
    }
    std::ofstream out(target, std::ios::binary | std::ios::trunc);
    if (!out) {
      return Status::Error(ErrorCode::kIo, "打开文件失败 " + target);
    }
    out.write(e.data, static_cast<std::streamsize>(e.size));
    out.flush();
    if (!out) {
      return Status::Error(ErrorCode::kIo, "写文件失败 " + target);
    }
    ++st->files;
    st->total_bytes += e.size;
  }
  if (st->files == 0) {
    return Status::Error(ErrorCode::kParse, "tar 里没有可写出的普通文件");
  }
  return Status();
}

// ---------------------------------------------------------------- zip
//
// 为什么不用现成的 zip 库：插件包是 20 MB 以内的普通 zip，需要的只是
// 「中央目录 + local header + deflate」这一小段；本文件已经为 gzip 备了
// raw deflate 解码器，而 zip 的 deflate 流正是 raw deflate（没有 zlib/gzip 头），
// 于是直接复用同一套解码路径，不再引第三方依赖。
//
// 支持的写法：
//   * 压缩方法 0（stored）与 8（deflate）；其余（bzip2/lzma/zstd）与加密条目拒绝；
//   * **以中央目录为准**：带 data descriptor（flag bit 3）的包也能解，长度取
//     中央目录里的值，不依赖 local header 的 size；
//   * 不做 zip64（EOCD/条目里出现 0xFFFFFFFF 就明确报「不支持 zip64」而不是猜）；
//   * 不递归解包内嵌的 .zip。
//
// 安全边界与 tar 完全一致（做法见文件头「安全边界」）：
//   条目名先按 '/' 分段规范化 -> 拒绝绝对路径、盘符、任何 ".." 段 -> SafeJoin
//   做**拼接后**校验 -> 符号链接（unix mode 的 S_IFLNK）跳过不落盘 ->
//   写出总量受 20 MB 上限约束。

namespace {

constexpr std::uint32_t kZipLocalSig = 0x04034b50;
constexpr std::uint32_t kZipCentralSig = 0x02014b50;
constexpr std::uint32_t kZipEndSig = 0x06054b50;
constexpr std::size_t kMaxZipEntries = 8192;
constexpr std::uint32_t kZip64Marker = 0xffffffffu;

std::uint16_t ZipU16(const std::uint8_t* p) {
  return static_cast<std::uint16_t>(p[0] | (static_cast<std::uint16_t>(p[1]) << 8));
}

std::uint32_t ZipU32(const std::uint8_t* p) {
  return static_cast<std::uint32_t>(p[0]) | (static_cast<std::uint32_t>(p[1]) << 8) |
         (static_cast<std::uint32_t>(p[2]) << 16) |
         (static_cast<std::uint32_t>(p[3]) << 24);
}

/// 把 zip 条目名规范成「只用 '/' 分段」的形式。
///
/// zip 规范要求 '/'，但 Windows 上的工具（PowerShell 5.1 的 Compress-Archive、
/// 老 .NET Framework 的 ZipFile）真的会写 '\\'。这里一律换成 '/'：多出来的字符只会
/// 被当成目录分隔符，因而**只会加强**后面的 ".." / 绝对路径拦截，不会削弱。
void ZipNameSlashes(std::string_view raw, std::string* out) {
  out->assign(raw.begin(), raw.end());
  std::replace(out->begin(), out->end(), '\\', '/');
}

/// 解一段 raw deflate（zip 的 method=8）到 out。
Status InflateZipDeflate(const std::uint8_t* data, std::size_t size,
                         std::size_t max_out, std::string* out) {
  out->clear();
#if defined(DSH_HAVE_ZLIB)
  z_stream stream{};
  // 负数 windowBits = raw deflate（跳过 zlib/gzip 头）。Android 的 zlib 只带
  // inflate、没有 deflate，这里正好够用。
  if (::inflateInit2(&stream, -15) != Z_OK) {
    return Status::Error(ErrorCode::kGatewayInternal, "zlib inflateInit2(-15) 失败");
  }
  stream.next_in = const_cast<Bytef*>(reinterpret_cast<const Bytef*>(data));
  stream.avail_in = static_cast<uInt>(size);
  std::string buffer(64 * 1024, '\0');
  int rc = Z_OK;
  for (;;) {
    stream.next_out = reinterpret_cast<Bytef*>(buffer.data());
    stream.avail_out = static_cast<uInt>(buffer.size());
    rc = ::inflate(&stream, Z_NO_FLUSH);
    const std::size_t produced = buffer.size() - stream.avail_out;
    if (out->size() + produced > max_out) {
      ::inflateEnd(&stream);
      return Status::Error(ErrorCode::kParse,
                           "解压后总量超过上限（" + std::to_string(max_out) + " 字节）");
    }
    out->append(buffer.data(), produced);
    if (rc == Z_STREAM_END) break;
    if (rc != Z_OK && rc != Z_BUF_ERROR) {
      const std::string why = stream.msg != nullptr ? stream.msg : "未知错误";
      ::inflateEnd(&stream);
      return Status::Error(ErrorCode::kParse, "zip deflate 解压失败: " + why);
    }
    if (produced == 0 && stream.avail_in == 0) {
      ::inflateEnd(&stream);
      return Status::Error(ErrorCode::kParse, "zip deflate 解压失败: 数据被截断");
    }
  }
  ::inflateEnd(&stream);
  return Status();
#else
  const int rc = InflateRaw(data, size, out, max_out);
  if (rc == -2) {
    return Status::Error(ErrorCode::kParse,
                         "解压后总量超过上限（" + std::to_string(max_out) + " 字节）");
  }
  if (rc != 0) {
    return Status::Error(ErrorCode::kParse, "zip deflate 解压失败: 数据损坏或被截断");
  }
  return Status();
#endif
}

}  // namespace

/// 解 zip 到 dest_dir（必须已存在；由调用方新建）。
///
/// @param max_total 写出的字节总量上限（与 tar 同一套 20 MB 约束）。
/// @returns kForbidden 条目试图逃出 dest_dir；kUnsupported 加密/zip64/未知压缩
///          方法；kParse 结构损坏、CRC/长度不符、超过上限。
Status Unzip(std::string_view zip_bytes, const std::string& dest_dir,
             std::size_t max_total, Stats* stats) {
  Stats local;
  Stats* st = stats != nullptr ? stats : &local;
  *st = Stats{};

  const auto* d = reinterpret_cast<const std::uint8_t*>(zip_bytes.data());
  const std::size_t size = zip_bytes.size();
  if (size < 22) {
    return Status::Error(ErrorCode::kParse, "zip 数据不足 22 字节");
  }

  // ---- 1. 从尾部找 EOCD（允许最多 65535 字节的归档注释）----
  const std::size_t tail = size > (22 + 65535) ? size - (22 + 65535) : 0;
  std::size_t eocd = std::string::npos;
  for (std::size_t i = size - 22;; --i) {
    if (ZipU32(d + i) == kZipEndSig) {
      eocd = i;
      break;
    }
    if (i == tail) break;
  }
  if (eocd == std::string::npos) {
    return Status::Error(ErrorCode::kParse, "zip 里找不到中央目录尾（EOCD）");
  }
  const std::uint16_t entry_count = ZipU16(d + eocd + 10);
  const std::uint32_t cd_size = ZipU32(d + eocd + 12);
  const std::uint32_t cd_offset = ZipU32(d + eocd + 16);
  if (cd_offset == kZip64Marker || cd_size == kZip64Marker || entry_count == 0xffffu) {
    return Status::Error(ErrorCode::kUnsupported, "不支持 zip64 包（20 MB 以内不该用到）");
  }
  if (entry_count > kMaxZipEntries) {
    return Status::Error(ErrorCode::kParse, "zip 条目数超过上限");
  }
  const std::uint64_t cd_end = static_cast<std::uint64_t>(cd_offset) + cd_size;
  if (cd_end > size) {
    return Status::Error(ErrorCode::kParse, "zip 中央目录越界（数据被截断）");
  }

  // ---- 2. 逐条读中央目录 ----
  std::error_code ec;
  std::size_t pos = cd_offset;
  std::size_t seen = 0;
  while (pos + 46 <= cd_end) {
    if (ZipU32(d + pos) != kZipCentralSig) {
      return Status::Error(ErrorCode::kParse, "zip 中央目录条目签名不对");
    }
    const std::uint16_t flags = ZipU16(d + pos + 8);
    const std::uint16_t method = ZipU16(d + pos + 10);
    const std::uint32_t want_crc = ZipU32(d + pos + 16);
    const std::uint32_t compressed = ZipU32(d + pos + 20);
    const std::uint32_t uncompressed = ZipU32(d + pos + 24);
    const std::uint16_t name_len = ZipU16(d + pos + 28);
    const std::uint16_t extra_len = ZipU16(d + pos + 30);
    const std::uint16_t comment_len = ZipU16(d + pos + 32);
    const std::uint32_t external_attr = ZipU32(d + pos + 38);
    const std::uint32_t local_offset = ZipU32(d + pos + 42);
    if (pos + 46 + name_len + extra_len + comment_len > cd_end) {
      return Status::Error(ErrorCode::kParse, "zip 中央目录条目超出边界");
    }
    if ((flags & 0x0001u) != 0) {
      return Status::Error(ErrorCode::kUnsupported, "不支持加密的 zip 条目");
    }
    if (compressed == kZip64Marker || uncompressed == kZip64Marker ||
        local_offset == kZip64Marker) {
      return Status::Error(ErrorCode::kUnsupported, "不支持 zip64 条目");
    }
    std::string raw_name;
    ZipNameSlashes(std::string_view(reinterpret_cast<const char*>(d + pos + 46), name_len),
                   &raw_name);
    pos += 46 + static_cast<std::size_t>(name_len) + extra_len + comment_len;
    ++seen;

    std::string norm;
    if (!SafeRelativePath(raw_name, &norm)) {
      return Status::Error(ErrorCode::kForbidden,
                           "路径逃逸被拦截（绝对路径/盘符/.. 段）: " + raw_name);
    }
    const bool is_dir = !raw_name.empty() && raw_name.back() == '/';
    std::string target;
    const Status joined = SafeJoin(dest_dir, norm, &target);
    if (!joined.ok()) {
      return Status::Error(ErrorCode::kForbidden,
                           "路径逃逸被拦截: " + raw_name + " -> " + joined.message());
    }
    if (is_dir) {
      fs::create_directories(fs::path(target), ec);
      if (ec) {
        return Status::Error(ErrorCode::kIo, "建目录失败 " + target + ": " + ec.message());
      }
      ++st->dirs;
      continue;
    }
    // 符号链接：unix mode 在 external_attr 的高 16 位，S_IFLNK = 0120000。
    // 跳过而不是按链接目标写盘（同 tar 的处理）。
    if (((external_attr >> 16) & 0xf000u) == 0xa000u) {
      ++st->skipped;
      continue;
    }

    // ---- 3. 定位 local header，取出压缩数据 ----
    if (static_cast<std::uint64_t>(local_offset) + 30 > size) {
      return Status::Error(ErrorCode::kParse, "zip local header 越界: " + raw_name);
    }
    if (ZipU32(d + local_offset) != kZipLocalSig) {
      return Status::Error(ErrorCode::kParse, "zip local header 签名不对: " + raw_name);
    }
    const std::uint16_t local_name_len = ZipU16(d + local_offset + 26);
    const std::uint16_t local_extra_len = ZipU16(d + local_offset + 28);
    const std::uint64_t data_off = static_cast<std::uint64_t>(local_offset) + 30 +
                                   local_name_len + local_extra_len;
    if (data_off + compressed > size) {
      return Status::Error(ErrorCode::kParse, "zip 条目数据被截断: " + raw_name);
    }
    if (uncompressed > max_total || st->total_bytes + uncompressed > max_total) {
      return Status::Error(ErrorCode::kParse,
                           "解压后总量超过上限（" + std::to_string(max_total) + " 字节）");
    }

    // ---- 4. 解压（stored 直接拷贝，deflate 走 inflate）----
    std::string body;
    if (method == 0) {
      body.assign(reinterpret_cast<const char*>(d + data_off), compressed);
    } else if (method == 8) {
      const Status inflate = InflateZipDeflate(d + data_off, compressed,
                                               max_total - st->total_bytes, &body);
      if (!inflate.ok()) {
        return Status::Error(inflate.code(), inflate.message() + "（条目 " + raw_name + "）");
      }
    } else {
      return Status::Error(ErrorCode::kUnsupported,
                           "不支持的 zip 压缩方法 " + std::to_string(method) + "（条目 " +
                               raw_name + "）");
    }
    if (body.size() != static_cast<std::size_t>(uncompressed)) {
      return Status::Error(ErrorCode::kParse,
                           "zip 条目解压后长度不符（期望 " + std::to_string(uncompressed) +
                               "，实际 " + std::to_string(body.size()) + "）: " + raw_name);
    }
    if (Crc32(reinterpret_cast<const std::uint8_t*>(body.data()), body.size()) != want_crc) {
      return Status::Error(ErrorCode::kParse, "zip 条目 CRC32 不匹配: " + raw_name);
    }

    // ---- 5. 落盘（父目录按需创建；路径已过 SafeJoin）----
    const fs::path target_path(target);
    if (target_path.has_parent_path()) {
      fs::create_directories(target_path.parent_path(), ec);
      if (ec) {
        return Status::Error(ErrorCode::kIo,
                             "建目录失败 " + Utf8(target_path.parent_path()) + ": " +
                                 ec.message());
      }
    }
    std::ofstream out(target, std::ios::binary | std::ios::trunc);
    if (!out) return Status::Error(ErrorCode::kIo, "打开文件失败 " + target);
    out.write(body.data(), static_cast<std::streamsize>(body.size()));
    out.flush();
    if (!out) return Status::Error(ErrorCode::kIo, "写文件失败 " + target);
    ++st->files;
    st->total_bytes += body.size();
  }
  if (seen != entry_count) {
    return Status::Error(ErrorCode::kParse,
                         "zip 中央目录条目数与 EOCD 不符（" + std::to_string(seen) + " vs " +
                             std::to_string(entry_count) + "）");
  }
  if (st->files == 0) {
    return Status::Error(ErrorCode::kParse, "zip 里没有可写出的普通文件");
  }
  return Status();
}

}  // namespace archive

namespace {

using archive::Stats;

// archive 命名空间里的这两个小工具在本层也要用；IsDigit 直接重定义一份，
// 避免跨匿名命名空间做限定查找（Trim 用 archive::Trim 限定就够了）。
bool IsDigit(char c) { return c >= '0' && c <= '9'; }

// ---------------------------------------------------------------- 常量

constexpr std::size_t kMaxDownloadBytes = 20u * 1024u * 1024u;  // 20 MB
constexpr std::size_t kMaxUnpackedBytes = 20u * 1024u * 1024u;   // 解压后 20 MB
constexpr std::size_t kMaxMetaBytes = 8u * 1024u * 1024u;        // npm 元数据 8 MB
constexpr const char* kDefaultRegistry = "https://registry.npmjs.org";

std::int64_t NowMillis() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

std::string LowerAscii(std::string_view s) {
  std::string out(s);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

/// URL 路径转义：保留 '/'、'@'、'.'、'-'、'_'、'~'，其余百分号编码。
std::string UrlEncodePath(std::string_view s) {
  static const char* kHex = "0123456789ABCDEF";
  std::string out;
  out.reserve(s.size() + 8);
  for (const char ch : s) {
    const unsigned char c = static_cast<unsigned char>(ch);
    const bool keep = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      (c >= '0' && c <= '9') || c == '/' || c == '@' || c == '.' ||
                      c == '-' || c == '_' || c == '~';
    if (keep) {
      out.push_back(static_cast<char>(c));
    } else {
      out.push_back('%');
      out.push_back(kHex[c >> 4]);
      out.push_back(kHex[c & 0x0f]);
    }
  }
  return out;
}

/// 拆 "https://host[:port]/path"。
struct Url {
  bool tls = true;
  std::string host;
  std::uint16_t port = 443;
  std::string path = "/";
};

Status ParseUrl(std::string_view url, Url* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ParseUrl: out is null");
  }
  Url u;
  std::string_view rest = url;
  if (rest.substr(0, 7) == "http://") {
    u.tls = false;
    u.port = 80;
    rest.remove_prefix(7);
  } else if (rest.substr(0, 8) == "https://") {
    u.tls = true;
    u.port = 443;
    rest.remove_prefix(8);
  } else {
    return Status::Error(ErrorCode::kArgumentsInvalid, "URL 必须以 http:// 或 https:// 开头");
  }
  const std::size_t slash = rest.find('/');
  const std::string_view host_port = slash == std::string_view::npos ? rest : rest.substr(0, slash);
  u.path = slash == std::string_view::npos ? std::string("/") : std::string(rest.substr(slash));
  if (host_port.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "URL 缺少主机名");
  }
  const std::size_t colon = host_port.rfind(':');
  if (colon == std::string_view::npos) {
    u.host = std::string(host_port);
  } else {
    u.host = std::string(host_port.substr(0, colon));
    std::uint32_t p = 0;
    for (const char c : host_port.substr(colon + 1)) {
      if (!IsDigit(c)) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "URL 端口非法");
      }
      p = p * 10 + static_cast<std::uint32_t>(c - '0');
      if (p > 65535) return Status::Error(ErrorCode::kArgumentsInvalid, "URL 端口越界");
    }
    if (p == 0) return Status::Error(ErrorCode::kArgumentsInvalid, "URL 端口非法");
    u.port = static_cast<std::uint16_t>(p);
  }
  if (u.host.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "URL 缺少主机名");
  }
  *out = std::move(u);
  return Status();
}

// ---------------------------------------------------------------- HTTP

struct HttpResponse {
  int status = 0;
  std::map<std::string, std::string> headers;  // 键小写
  std::string body;

  std::string Header(std::string_view name) const {
    const auto it = headers.find(LowerAscii(name));
    return it == headers.end() ? std::string() : it->second;
  }
};

/// 找响应头结束位置；返回 {头长, 分隔符长}。
std::pair<std::size_t, std::size_t> FindHeadEnd(std::string_view buf) {
  const std::size_t crlf = buf.find("\r\n\r\n");
  if (crlf != std::string_view::npos) return {crlf, 4};
  const std::size_t lf = buf.find("\n\n");
  if (lf != std::string_view::npos) return {lf, 2};
  return {std::string_view::npos, 0};
}

Status ParseHead(std::string_view head_text, HttpResponse* out) {
  std::size_t pos = 0;
  bool first = true;
  while (pos <= head_text.size()) {
    std::size_t nl = head_text.find('\n', pos);
    if (nl == std::string_view::npos) nl = head_text.size();
    std::string_view line = head_text.substr(pos, nl - pos);
    pos = nl + 1;
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    if (first) {
      first = false;
      if (line.substr(0, 5) != "HTTP/") {
        return Status::Error(ErrorCode::kParse, "响应状态行非法");
      }
      const std::size_t sp1 = line.find(' ');
      if (sp1 == std::string_view::npos) {
        return Status::Error(ErrorCode::kParse, "响应缺少状态码");
      }
      std::string_view rest = line.substr(sp1 + 1);
      const std::size_t sp2 = rest.find(' ');
      std::string_view code = (sp2 == std::string_view::npos) ? rest : rest.substr(0, sp2);
      int status = 0;
      for (const char c : code) {
        if (!IsDigit(c)) return Status::Error(ErrorCode::kParse, "响应状态码非法");
        status = status * 10 + (c - '0');
      }
      out->status = status;
      continue;
    }
    if (line.empty()) continue;
    const std::size_t colon = line.find(':');
    if (colon == std::string_view::npos) continue;
    const std::string name = LowerAscii(archive::Trim(line.substr(0, colon)));
    const std::string value = archive::Trim(line.substr(colon + 1));
    if (name.empty()) continue;
    auto it = out->headers.find(name);
    if (it == out->headers.end()) {
      out->headers.emplace(name, value);
    } else {
      it->second += ", ";
      it->second += value;
    }
  }
  if (out->status == 0) {
    return Status::Error(ErrorCode::kParse, "响应头缺少状态行");
  }
  return Status();
}

/// chunked 解码（整包攒完再切；插件包不会大到需要流式）。
Status DecodeChunked(std::string_view raw, std::size_t max_bytes, std::string* out) {
  std::size_t pos = 0;
  std::string body;
  for (;;) {
    const std::size_t nl = raw.find('\n', pos);
    if (nl == std::string_view::npos) {
      return Status::Error(ErrorCode::kParse, "chunk 长度行不完整");
    }
    std::string_view line = raw.substr(pos, nl - pos);
    pos = nl + 1;
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    std::size_t size = 0;
    std::size_t digits = 0;
    for (const char c : line) {
      if (c == ';') break;
      int v = -1;
      if (c >= '0' && c <= '9') v = c - '0';
      else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
      else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
      if (v < 0) break;
      size = size * 16 + static_cast<std::size_t>(v);
      ++digits;
      if (size > max_bytes) {
        return Status::Error(ErrorCode::kParse, "chunk 长度超过上限");
      }
    }
    if (digits == 0) return Status::Error(ErrorCode::kParse, "chunk 长度行非法");
    if (size == 0) break;
    if (pos + size > raw.size()) {
      return Status::Error(ErrorCode::kParse, "chunk 数据不完整");
    }
    if (body.size() + size > max_bytes) {
      return Status::Error(ErrorCode::kParse, "响应体超过上限");
    }
    body.append(raw.data() + pos, size);
    pos += size;
    if (pos < raw.size() && raw[pos] == '\r') ++pos;
    if (pos < raw.size() && raw[pos] == '\n') ++pos;
  }
  *out = std::move(body);
  return Status();
}

/// 发一次 GET（不处理重定向）。复用 dsh::Connect，TLS 由 net 层负责。
Status HttpGetOnce(const Url& url, std::string_view user_agent, std::string_view accept,
                   std::size_t max_bytes, HttpResponse* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "HttpGetOnce: out is null");
  }
  ConnectOptions opts;
  opts.host = url.host;
  opts.port = url.port;
  opts.tls = url.tls;
  opts.tls_server_name = url.host;
  opts.timeout_ms = 20000;

  std::unique_ptr<Connection> conn;
  Status st = Connect(opts, &conn);
  if (!st) {
    return Status::Error(ErrorCode::kTransport,
                         "连接失败 " + url.host + ":" + std::to_string(url.port) + ": " +
                             st.message());
  }
  if (!conn) {
    return Status::Error(ErrorCode::kTransport, "Connect 返回空连接");
  }
  struct Closer {
    Connection* c;
    ~Closer() { c->Close(); }
  } closer{conn.get()};

  const bool ipv6 = url.host.find(':') != std::string::npos;
  std::string host_header = ipv6 ? "[" + url.host + "]" : url.host;
  const std::uint16_t default_port = url.tls ? 443 : 80;
  if (url.port != default_port) host_header += ":" + std::to_string(url.port);

  std::string head;
  head += "GET " + url.path + " HTTP/1.1\r\n";
  head += "Host: " + host_header + "\r\n";
  head += "User-Agent: " + std::string(user_agent) + "\r\n";
  head += "Accept: " + std::string(accept) + "\r\n";
  // 不声明 Accept-Encoding：让服务端发明文，省掉一层 gzip 解码分支。
  head += "Connection: close\r\n";
  head += "\r\n";
  st = conn->WriteAll(head.data(), head.size());
  if (!st) {
    return Status::Error(ErrorCode::kTransport, "写请求失败: " + st.message());
  }

  std::vector<char> buf(64 * 1024);
  std::string head_buf;
  std::size_t head_len = 0;
  std::size_t sep_len = 0;
  for (;;) {
    const auto found = FindHeadEnd(head_buf);
    if (found.first != std::string::npos) {
      head_len = found.first;
      sep_len = found.second;
      break;
    }
    if (head_buf.size() > 256 * 1024) {
      return Status::Error(ErrorCode::kParse, "响应头超过上限");
    }
    std::size_t got = 0;
    st = conn->ReadSome(buf.data(), buf.size(), &got);
    if (!st) {
      return Status::Error(ErrorCode::kTransport, "读响应头失败: " + st.message());
    }
    if (got == 0) {
      return Status::Error(ErrorCode::kTransport, "服务端在响应头完成前关闭了连接");
    }
    head_buf.append(buf.data(), got);
  }

  HttpResponse resp;
  st = ParseHead(std::string_view(head_buf).substr(0, head_len), &resp);
  if (!st) return st;

  std::string body(std::string_view(head_buf).substr(head_len + sep_len));
  const bool chunked =
      LowerAscii(resp.Header("transfer-encoding")).find("chunked") != std::string::npos;
  bool has_length = false;
  std::size_t content_length = 0;
  if (!chunked) {
    const std::string len_text = resp.Header("content-length");
    if (!len_text.empty()) {
      std::size_t v = 0;
      for (const char c : len_text) {
        if (!IsDigit(c)) {
          return Status::Error(ErrorCode::kParse, "Content-Length 非法: " + len_text);
        }
        v = v * 10 + static_cast<std::size_t>(c - '0');
        if (v > max_bytes) {
          return Status::Error(ErrorCode::kParse,
                               "响应体超过上限（" + std::to_string(max_bytes) + " 字节）");
        }
      }
      has_length = true;
      content_length = v;
    }
  }

  for (;;) {
    if (has_length && body.size() >= content_length) break;
    std::size_t got = 0;
    st = conn->ReadSome(buf.data(), buf.size(), &got);
    if (!st) {
      // 已收到完整长度时，对端提前 RST 也不算失败。
      if (has_length && body.size() >= content_length) break;
      return Status::Error(ErrorCode::kTransport, "读响应体失败: " + st.message());
    }
    if (got == 0) break;
    if (body.size() + got > max_bytes) {
      return Status::Error(ErrorCode::kParse,
                           "响应体超过上限（" + std::to_string(max_bytes) + " 字节）");
    }
    body.append(buf.data(), got);
  }
  if (has_length && body.size() > content_length) body.resize(content_length);
  if (chunked) {
    std::string decoded;
    st = DecodeChunked(body, max_bytes, &decoded);
    if (!st) return st;
    body = std::move(decoded);
  }
  resp.body = std::move(body);
  *out = std::move(resp);
  return Status();
}

/// GET 并跟随最多 3 次重定向（定义在本节的下面，这里先声明给重试包装用）。
Status HttpGet(const std::string& url_text, std::string_view user_agent,
               std::string_view accept, std::size_t max_bytes, HttpResponse* out);

/// GET 并跟随最多 3 次重定向。非 2xx 时把状态码拼进 message（供上层分类）。
///
/// 传输层失败重试一次：移动网络（Android）上偶发的连接超时很常见，一次重试
/// 就能把「网络抖动」与「真的连不上」区分开，同时不会让错误变得不可见。
Status HttpGetOnceWithRetry(const std::string& url_text, std::string_view user_agent,
                            std::string_view accept, std::size_t max_bytes,
                            HttpResponse* out) {
  Status last = Status::Error(ErrorCode::kTransport, "未发起请求");
  for (int attempt = 0; attempt < 2; ++attempt) {
    last = HttpGet(url_text, user_agent, accept, max_bytes, out);
    if (last.ok() || last.code() != ErrorCode::kTransport) return last;
  }
  return last;
}

Status HttpGet(const std::string& url_text, std::string_view user_agent,
               std::string_view accept, std::size_t max_bytes, HttpResponse* out) {
  std::string current = url_text;
  for (int hop = 0; hop <= 3; ++hop) {
    Url url;
    Status st = ParseUrl(current, &url);
    if (!st) return st;
    HttpResponse resp;
    st = HttpGetOnce(url, user_agent, accept, max_bytes, &resp);
    if (!st) return st;
    if (resp.status == 301 || resp.status == 302 || resp.status == 303 ||
        resp.status == 307 || resp.status == 308) {
      std::string location = resp.Header("location");
      if (location.empty()) {
        return Status::Error(ErrorCode::kTransport,
                             "HTTP " + std::to_string(resp.status) + " 缺少 Location");
      }
      if (location.front() == '/') {
        current = (url.tls ? "https://" : "http://") + url.host +
                  (url.port == (url.tls ? 443 : 80) ? "" : ":" + std::to_string(url.port)) +
                  location;
      } else {
        current = location;
      }
      continue;
    }
    if (resp.status < 200 || resp.status >= 300) {
      ErrorCode code = ErrorCode::kTransport;
      if (resp.status == 404) code = ErrorCode::kNotFound;
      std::string detail = resp.body.substr(0, std::min<std::size_t>(resp.body.size(), 256));
      if (!detail.empty()) detail = "：" + detail;
      return Status::Error(code, "HTTP " + std::to_string(resp.status) + detail,
                           "{\"status\":" + std::to_string(resp.status) + "}");
    }
    *out = std::move(resp);
    return Status();
  }
  return Status::Error(ErrorCode::kTransport, "重定向次数过多");
}

// ---------------------------------------------------------------- spec 解析

struct Spec {
  enum class Kind { kNpm, kGithub, kLocal, kZip } kind = Kind::kNpm;
  std::string name;     ///< npm 包名（含 scope），或 github 的 owner/repo
  std::string version;  ///< npm 版本（空表示 latest）
  std::string ref = "HEAD";  ///< github 的 ref
  /// local: / zip: 形态的源路径（绝对路径，见 ParseSpec）。
  std::string path;
};

/// 解析 "foo"、"foo@1.2.3"、"@scope/name"、"@scope/name@1.2.3"、
/// "github:owner/repo"、"github:owner/repo#branch"、"npm:foo@1.2.3"，
/// 以及本地的两种形态：
///   "local:/abs/path/to/plugin-dir"  —— 目录（复制，原目录保留）
///   "zip:/abs/path/to/plugin.zip"    —— 本地 zip 包（解包）
/// 两者都只做**语法**检查（非空、不含 NUL、长度合理）；路径存在与否、
/// 是不是目录/文件，留到真正取件时再判（错误码更准：kNotFound vs kParse）。
namespace {

/// 大小写不敏感的前缀判断（URL 的 scheme 与 host 都可能写成大写）。
bool HasPrefixCI(std::string_view text, std::string_view prefix) {
  if (text.size() < prefix.size()) return false;
  for (std::size_t i = 0; i < prefix.size(); ++i) {
    char a = text[i];
    char b = prefix[i];
    if (a >= 'A' && a <= 'Z') a = static_cast<char>(a - 'A' + 'a');
    if (b >= 'A' && b <= 'Z') b = static_cast<char>(b - 'A' + 'a');
    if (a != b) return false;
  }
  return true;
}

/// 大小写不敏感的后缀判断（GitHub 仓库名末尾的 .git 要剥掉）。
bool EndsWithCI(std::string_view text, std::string_view suffix) {
  if (text.size() < suffix.size()) return false;
  return HasPrefixCI(text.substr(text.size() - suffix.size()), suffix);
}

/// 按 / 切分路径段；空段丢弃（连续斜杠与首尾斜杠都不产生空 segment）。
std::vector<std::string> SplitPathSegments(std::string_view path) {
  std::vector<std::string> out;
  std::size_t begin = 0;
  while (begin <= path.size()) {
    const std::size_t slash = path.find('/', begin);
    const std::size_t end = slash == std::string_view::npos ? path.size() : slash;
    if (end > begin) out.emplace_back(path.substr(begin, end - begin));
    if (slash == std::string_view::npos) break;
    begin = slash + 1;
  }
  return out;
}

/// GitHub 的 owner / repo 段字符校验，规则与下面的 github: 分支一致。
bool ValidRepoSegment(std::string_view part) {
  if (part.empty()) return false;
  for (const char c : part) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || IsDigit(c) ||
                    c == '-' || c == '_' || c == '.';
    if (!ok) return false;
  }
  return true;
}

/// 把用户直接粘贴的网址归一成内部的 spec 写法。
///
/// 为什么需要：安装页的输入框允许「粘一条 GitHub / npm 网址就装」，而
/// ParseSpec 原本只认 github:owner/repo 这种**带前缀**的写法 —— 用户粘
/// 一整条 https://github.com/... 会被当成 npm 包名，报「npm spec 含非法字符」，
/// 看起来像功能坏了。这里只做**归一化**，不新增下载路径：归一出来的结果一定
/// 会被下面既有的 github: / npm: 分支接住。
///
/// 支持的形态（其余一律给出可读原因，不猜、不退化成 npm 包名）：
///   https://github.com/<owner>/<repo>[.git]              -> github:<owner>/<repo>
///   https://github.com/<owner>/<repo>/tree/<ref>         -> github:<owner>/<repo>#<ref>
///   https://github.com/<owner>/<repo>/releases/tag/<tag> -> github:<owner>/<repo>#<tag>
///   https://github.com/<owner>/<repo>/commit/<sha>       -> github:<owner>/<repo>#<sha>
///   https://www.npmjs.com/package/<name>                 -> npm:<name>
///   https://www.npmjs.com/package/<name>/v/<version>     -> npm:<name>@<version>
///   以及不带 scheme 的同样写法（github.com/... 、npmjs.com/...）。
///
/// @param[out] out 归一化结果（仅当返回 true 时有效）。
/// @param[out] error 看起来是 URL 但无法处理时的可读原因；不是 URL 时留空。
/// @returns true = 输入是 URL 且已成功归一化；false = 见 error。
bool NormalizeSpecUrl(std::string_view text, std::string* out, std::string* error) {
  if (out == nullptr || error == nullptr) return false;
  *out = std::string();
  *error = std::string();

  // ---- 1. 剥协议，并判断「到底是不是 URL」----
  std::string_view rest = text;
  const std::size_t scheme_sep = rest.find("://");
  if (scheme_sep != std::string_view::npos) {
    const std::string scheme = LowerAscii(rest.substr(0, scheme_sep));
    if (scheme != "http" && scheme != "https" && scheme != "git" &&
        scheme != "git+https" && scheme != "git+ssh") {
      *error = "不支持的网址协议 " + scheme + "://（只认 http(s) / git）";
      return false;
    }
    rest.remove_prefix(scheme_sep + 3);
  } else {
    // 没协议时只有明确以已知 host 开头才当 URL。否则可能是一个名字里
    // 恰好带点的 npm 包（点号在 npm 包名里是合法字符），不能误判。
    if (!HasPrefixCI(rest, "github.com/") && !HasPrefixCI(rest, "www.github.com/") &&
        !HasPrefixCI(rest, "npmjs.com/") && !HasPrefixCI(rest, "www.npmjs.com/")) {
      return false;  // 不是 URL，交给下面的既有分支
    }
  }

  // ---- 2. 去掉 userinfo / query / fragment / 尾斜杠 ----
  {
    const std::size_t at = rest.find('@');
    const std::size_t first_slash = rest.find('/');
    if (at != std::string_view::npos && first_slash != std::string_view::npos &&
        at < first_slash) {
      rest.remove_prefix(at + 1);
    }
  }
  if (const std::size_t mark = rest.find_first_of("?#");
      mark != std::string_view::npos) {
    rest = rest.substr(0, mark);
  }
  while (!rest.empty() && rest.back() == '/') rest.remove_suffix(1);

  // ---- 3. 切 host / path ----
  const std::size_t host_end = rest.find('/');
  std::string_view host = host_end == std::string_view::npos ? rest
                                                             : rest.substr(0, host_end);
  const std::string_view path =
      host_end == std::string_view::npos ? std::string_view() : rest.substr(host_end + 1);
  std::string host_lower = LowerAscii(host);
  if (const std::size_t port = host_lower.find(':'); port != std::string::npos) {
    host_lower.resize(port);  // github.com:443 这类端口按默认端口处理
  }
  const std::vector<std::string> segs = SplitPathSegments(path);

  // ---- 4. GitHub 仓库 ----
  if (host_lower == "github.com" || host_lower == "www.github.com") {
    if (segs.size() < 2) {
      *error = "GitHub 地址需要包含 owner/repo，例如 https://github.com/owner/repo";
      return false;
    }
    std::string owner = segs[0];
    std::string repo = segs[1];
    if (EndsWithCI(repo, ".git")) repo.resize(repo.size() - 4);
    if (!ValidRepoSegment(owner) || !ValidRepoSegment(repo)) {
      *error = std::string("GitHub 地址里的 owner/repo 含非法字符: ") + std::string(text);
      return false;
    }
    std::string ref;
    // 常见的「指向某个分支/标签/提交」的页面形态，把最后一段当 ref。
    if (segs.size() >= 4 && segs[2] == "tree") {
      ref = segs[3];
    } else if (segs.size() >= 5 && segs[2] == "releases" && segs[3] == "tag") {
      ref = segs[4];
    } else if (segs.size() >= 4 && segs[2] == "commit") {
      ref = segs[3];
    }
    *out = "github:" + owner + "/" + repo + (ref.empty() ? std::string() : "#" + ref);
    return true;
  }

  // ---- 5. npm 包页面 ----
  if (host_lower == "npmjs.com" || host_lower == "www.npmjs.com") {
    if (segs.size() < 2 || segs[0] != "package") {
      *error = "npm 页面地址要形如 https://www.npmjs.com/package/<包名>";
      return false;
    }
    std::string name;
    std::size_t next = 0;
    if (segs[1][0] == '@') {
      if (segs.size() < 3) {
        *error = "scope 包要在 npm 页面地址里带上包名: /package/@scope/name";
        return false;
      }
      name = segs[1] + "/" + segs[2];
      next = 3;
    } else {
      name = segs[1];
      next = 2;
    }
    std::string version;
    if (segs.size() >= next + 2 && segs[next] == "v") version = segs[next + 1];
    *out = "npm:" + name + (version.empty() ? std::string() : "@" + version);
    return true;
  }

  *error = std::string("不支持该网址的站点（只认 github.com 与 npmjs.com）: ") + std::string(text);
  return false;
}

}  // namespace

Status ParseSpec(const std::string& spec, Spec* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ParseSpec: out is null");
  }
  const std::string text = archive::Trim(spec);
  if (text.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "插件 spec 不能为空");
  }
  if (text.size() > 512) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "插件 spec 过长");
  }
  Spec parsed;
  std::string_view rest = text;

  // 用户从安装页粘贴的一整条网址先归一成内部 spec 写法（github: / npm:）。
  // 位置必须在下面所有分支之前：npm 分支会把 https://github.com/a/b 当成
  // 包名并报「含非法字符」，那是把「能粘网址」这个能力整个挡在门外。
  // 归一化只做字符串改写，不新增任何下载路径。
  {
    std::string normalized;
    std::string why;
    if (NormalizeSpecUrl(text, &normalized, &why)) {
      return ParseSpec(normalized, out);  // 递归一次，交给既有分支
    }
    if (!why.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, why);
  }
  // local:/zip: 直接吃剩下的整段当路径（Windows 的盘符冒号在路径里，不能再切）。
  for (const auto& prefix_kind :
       {std::pair<std::string_view, Spec::Kind>{"local:", Spec::Kind::kLocal},
        std::pair<std::string_view, Spec::Kind>{"zip:", Spec::Kind::kZip}}) {
    if (rest.substr(0, prefix_kind.first.size()) != prefix_kind.first) continue;
    std::string path = archive::Trim(std::string(rest.substr(prefix_kind.first.size())));
    if (path.empty()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           std::string(prefix_kind.first) + " 后面必须跟路径");
    }
    if (path.find('\0') != std::string::npos) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "本地路径含 NUL 字符");
    }
    if (path.size() > 1000) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "本地路径过长");
    }
    parsed.kind = prefix_kind.second;
    parsed.path = std::move(path);
    *out = std::move(parsed);
    return Status();
  }
  if (rest.substr(0, 7) == "github:") {
    parsed.kind = Spec::Kind::kGithub;
    rest.remove_prefix(7);
    const std::size_t hash = rest.find('#');
    std::string repo = std::string(hash == std::string_view::npos ? rest : rest.substr(0, hash));
    if (hash != std::string_view::npos) {
      parsed.ref = std::string(rest.substr(hash + 1));
      if (parsed.ref.empty()) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "github spec 的 ref 为空");
      }
    }
    while (!repo.empty() && repo.back() == '/') repo.pop_back();
    const std::size_t slash = repo.find('/');
    if (slash == std::string::npos || slash == 0 || slash + 1 >= repo.size() ||
        repo.find('/', slash + 1) != std::string::npos) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "github spec 必须是 owner/repo 形式: " + text);
    }
    for (const char c : repo) {
      const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      IsDigit(c) || c == '-' || c == '_' || c == '.' || c == '/';
      if (!ok) {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "github spec 含非法字符: " + text);
      }
    }
    parsed.name = repo;
    *out = std::move(parsed);
    return Status();
  }
  if (rest.substr(0, 4) == "npm:") rest.remove_prefix(4);
  std::string name = std::string(rest);
  std::string version;
  // scope 的第一个 '@' 是前缀，不是版本分隔符。
  const std::size_t at = rest.find('@', rest.empty() ? 0 : (rest.front() == '@' ? 1 : 0));
  if (at != std::string_view::npos) {
    name = std::string(rest.substr(0, at));
    version = std::string(rest.substr(at + 1));
  }
  if (name.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "npm spec 缺少包名: " + text);
  }
  for (const char c : name) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    IsDigit(c) || c == '-' || c == '_' || c == '.' || c == '@' ||
                    c == '/';
    if (!ok) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "npm spec 含非法字符: " + text);
    }
  }
  if (!version.empty()) {
    for (const char c : version) {
      const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      IsDigit(c) || c == '-' || c == '_' || c == '.' || c == '+';
      if (!ok) {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "npm 版本号含非法字符: " + version);
      }
    }
  }
  parsed.name = name;
  parsed.version = version;
  *out = std::move(parsed);
  return Status();
}

// ---------------------------------------------------------------- 文件工具

Status ReadWholeFile(const fs::path& path, std::string* out) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return Status::Error(ErrorCode::kIo, "打开失败 " + archive::Utf8(path));
  out->assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
  if (in.bad()) return Status::Error(ErrorCode::kIo, "读取失败 " + archive::Utf8(path));
  return Status();
}

Status WriteWholeFile(const fs::path& path, std::string_view text) {
  std::error_code ec;
  if (path.has_parent_path()) {
    fs::create_directories(path.parent_path(), ec);
    if (ec) {
      return Status::Error(ErrorCode::kIo,
                           "建目录失败 " + archive::Utf8(path.parent_path()) + ": " +
                               ec.message());
    }
  }
  const std::string tmp = archive::Utf8(path) + ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return Status::Error(ErrorCode::kIo, "打开失败 " + tmp);
    out.write(text.data(), static_cast<std::streamsize>(text.size()));
    out.flush();
    if (!out) {
      std::remove(tmp.c_str());
      return Status::Error(ErrorCode::kIo, "写入失败 " + tmp);
    }
  }
  fs::rename(tmp, path, ec);
  if (ec) {
    std::remove(tmp.c_str());
    return Status::Error(ErrorCode::kIo,
                         "rename 失败 " + tmp + " -> " + archive::Utf8(path) + ": " +
                             ec.message());
  }
  return Status();
}

/// 把入口路径规范化成相对插件目录的形式，并**拒绝任何越界写法**。
///
/// 早先只剥开头的 "./" 与 "/"：`"main": "../../../DCIM/x.js"` 会被原样保留，
/// 拼到 `plugin_root/` 之后再 `is_regular_file` / 读源码编译，等于把插件目录外的
/// 任意 .js 当入口加载（审计 round2 #73）。
///
/// 现在复用归档解包同一套 `SafeRelativePath`：拒绝绝对路径、盘符、NUL、
/// 任何 `..` 段、以及含反斜杠的段；`./`、`//` 这类冗余写法会被折叠成规范相对路径。
/// @param entry 入口路径（原地改写为规范相对路径）。
/// @returns 越界/非法返回 kParse；合法（含空串由调用方回退默认入口）返回 ok。
Status NormalizeEntryPath(std::string* entry) {
  if (entry == nullptr) return Status::Error(ErrorCode::kParse, "入口路径为空指针");
  if (entry->empty()) return Status();
  // 注意**不做**前导 '/' 的宽容剥离：`"/tmp/evil.js"` 剥成 `tmp/evil.js` 就等于把绝对
  // 路径偷偷转成相对路径（旧代码就是这么做的），而那正是本条目要堵的越界写法。
  // 历史包若写了 "/lib/a.js"，现在会被拒；这类写法在 npm 规范里本就非法，
  // 且实测包都写 "./lib/a.js"，风险远小于放行绝对路径。
  std::string normalized;
  if (!archive::SafeRelativePath(std::string_view(*entry), &normalized)) {
    return Status::Error(ErrorCode::kParse,
                         "入口路径越界或非法（不允许绝对路径/.. /盘符/反斜杠）: " + *entry);
  }
  *entry = std::move(normalized);
  return Status();
}

/// 从一个 exports 子项里取实际文件路径。
///
/// exports 的写法有三种（都是 npm 允许的）：
///   "exports": {"./client": "./lib/client.js"}                    —— 字符串
///   "exports": {"./client": {"default": "./lib/client.js"}}       —— 条件对象
///   "exports": {"./client": {"import": "...", "require": "..."}}  —— 条件对象（多键）
/// 这里按 default -> import -> require -> node 的顺序取第一个非空字符串；
/// 都没有就返回空串（调用方退回猜 lib/client.js）。
std::string EntryFromExportsValue(const Json& value) {
  if (value.is_string()) return value.as_string();
  if (!value.is_object()) return std::string();
  static const char* kConditions[] = {"default", "import", "require", "node", "browser"};
  for (const char* condition : kConditions) {
    const Json* hit = value.find(condition);
    if (hit == nullptr) continue;
    const std::string text = EntryFromExportsValue(*hit);
    if (!text.empty()) return text;
  }
  return std::string();
}

/// 取 exports["./client"] 对应的文件路径；没有或形状不认识时返回空串。
std::string ClientEntryFromExports(const Json& json) {
  const Json* exports = json.find("exports");
  if (exports == nullptr || !exports->is_object()) return std::string();
  const Json* client = exports->find("./client");
  if (client == nullptr) return std::string();
  std::string path = EntryFromExportsValue(*client);
  if (path.empty()) return std::string();
  if (!NormalizeEntryPath(&path)) return std::string();  // 越界 exports 入口一律不认
  if (path.empty()) return std::string();
  return path;
}

/// 从 package.json 文本里取 {name, version, entry} 以及 dsh.client 元信息；坏 JSON 返回 kParse。
///
/// 入口选择的优先级（**这是兼容原版插件包的关键**）：
///   1. package.json 里有 "dsh"."client" 字段 —— 这是 DSH 原版客户端插件的标记。
///      这类包的主入口 main 指向 **Node 宿主侧**（lib/index.js，通常只有一个空
///      apply），真正带 apply(ctx) 的浏览器侧代码在 exports["./client"]
///      （例如 lib/client.js，十几 KB，内部是 window.__ModuleLoader__.load({...})）。
///      只认 main 会装上那个空壳：文件都在、编译也"成功"，但界面上什么都不出现。
///      所以先看 exports["./client"]，取不到再退回猜 lib/client.js。
///   2. 没有 dsh.client，但有 exports["./client"] —— 少数包没写 dsh 字段，结构一样，
///      同样按客户端插件处理。
///   3. 否则沿用 main -> index.js（传统 Node 插件，行为不变）。
///
/// @param platform 写 dsh.client.platform（如 "web"），可为空。
/// @param inject 写 dsh.client.inject 的 JSON 文本（数组序列化），可为空。
Status ParsePackageJson(const std::string& text, std::string* name, std::string* version,
                        std::string* entry, std::string* platform,
                        std::string* inject) {
  Json json;
  Status st = Json::Parse(text, &json);
  if (!st) {
    return Status::Error(ErrorCode::kParse, "package.json 不是合法 JSON: " + st.message());
  }
  if (!json.is_object()) {
    return Status::Error(ErrorCode::kParse, "package.json 不是 JSON 对象");
  }
  *name = json.get_string("name");
  *version = json.get_string("version");

  // ---- dsh.client 元信息（诊断用：plugin/list 据此看出「这是不是原版插件」）----
  platform->clear();
  inject->clear();
  const Json* dsh = json.find("dsh");
  const Json* dsh_client = (dsh != nullptr && dsh->is_object()) ? dsh->find("client")
                                                               : nullptr;
  const bool has_dsh_client = dsh_client != nullptr && dsh_client->is_object();
  if (has_dsh_client) {
    *platform = dsh_client->get_string("platform");
    const Json* inject_value = dsh_client->find("inject");
    if (inject_value != nullptr && inject_value->is_array()) {
      // 存成 JSON 文本：manifest 是扁平字符串表，数组序列化后原样可读、可解析。
      *inject = inject_value->dump();
    }
  }

  // ---- 入口选择 ----
  std::string client_entry = ClientEntryFromExports(json);
  if (has_dsh_client) {
    // 原版客户端插件：exports["./client"] 优先；取不到再按约定猜 lib/client.js。
    *entry = client_entry.empty() ? std::string("lib/client.js") : client_entry;
  } else if (!client_entry.empty()) {
    // 没写 dsh 字段但结构相同的包，按同样的规则处理。
    *entry = client_entry;
  } else {
    *entry = json.get_string("main");
    if (entry->empty()) *entry = "index.js";
  }
  // 入口统一成相对路径：npm 包里有的写 "./dist/index.js"。
  // 越界入口（绝对路径 / .. / 反斜杠）在这里就失败，绝不落到下面「拼目录 + 读文件」。
  Status norm = NormalizeEntryPath(entry);
  if (!norm) return norm;
  return Status();
}

/// package.json 的 name -> 插件 id。
std::string IdFromPackageName(const std::string& name) {
  std::string id = name;
  // scope 里的 '/' 不能进目录名（@scope/name -> @scope__name）。
  std::replace(id.begin(), id.end(), '/', '_');
  return id;
}

std::string RandomSuffix() {
  const std::int64_t now = NowMillis();
  std::uint64_t x = static_cast<std::uint64_t>(now) * 6364136223846793005ull + 1;
  x ^= x >> 33;
  static const char* kHex = "0123456789abcdef";
  std::string out;
  for (int i = 0; i < 8; ++i) {
    out.push_back(kHex[(x >> (i * 4)) & 0x0f]);
  }
  return out;
}

/// 删目录（失败不致命，但要报给调用方判断）。
void RemoveDirQuiet(const fs::path& dir) {
  std::error_code ec;
  fs::remove_all(dir, ec);
}

/// 在 temp_dir 里找到要作为插件根的那一层：优先含 package.json 的目录，
/// 其次是唯一的子目录，最后是 temp_dir 自己。
Status FindPackageRoot(const fs::path& temp_dir, fs::path* out) {
  std::error_code ec;
  if (fs::exists(temp_dir / "package.json", ec)) {
    *out = temp_dir;
    return Status();
  }
  std::vector<fs::path> subdirs;
  fs::directory_iterator it(temp_dir, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "读取暂存目录失败 " + archive::Utf8(temp_dir) + ": " + ec.message());
  }
  for (const fs::directory_entry& e : it) {
    std::error_code ec2;
    if (e.is_directory(ec2)) subdirs.push_back(e.path());
  }
  for (const fs::path& d : subdirs) {
    if (fs::exists(d / "package.json", ec)) {
      *out = d;
      return Status();
    }
  }
  if (subdirs.size() == 1) {
    *out = subdirs.front();
    return Status();
  }
  return Status::Error(ErrorCode::kParse,
                       "解包后找不到 package.json（顶层条目数 " +
                           std::to_string(subdirs.size()) + "）");
}

/// 目录树里某一段是不是要跳过的目录名。
///
/// 为什么跳 node_modules 与 .git：前者是**依赖**不是插件本体，动辄几十 MB，
/// 直接把 20 MB 上限撞穿；后者是仓库元数据，装进插件目录既没用又占地方。
bool SkipLocalDirName(std::string_view name) {
  return name == "node_modules" || name == ".git";
}

/// local: 形态 —— 把 src_root 目录**复制**成插件目录树（原目录保持不动）。
///
/// 规则：
///   * 只复制普通文件与目录；符号链接/设备/FIFO 一律跳过（**不跟随**链接目标，
///     否则源目录里一个 ../../etc 的软链就能把任意文件带进插件）；
///   * 跳过每层的 node_modules 与 .git（见 SkipLocalDirName）；
///   * 每个相对路径都过 SafeRelativePath + SafeJoin（拼接后前缀校验），
///     与 tar/zip 走的是同一套边界检查；
///   * 写出总量受 max_total 约束（与解包同一套 20 MB 上限）。
///
/// @param src_root 源目录（调用方已确认存在且含 package.json）。
/// @param dest_dir 目标目录（必须已存在；由调用方新建）。
/// @returns kNotFound 源目录/package.json 不存在；kIo 读写失败；kForbidden 路径越界。
Status CopyLocalTree(const fs::path& src_root, const std::string& dest_dir,
                     std::size_t max_total, archive::Stats* stats) {
  archive::Stats local;
  archive::Stats* st = stats != nullptr ? stats : &local;
  *st = archive::Stats{};

  std::error_code ec;
  if (!fs::is_directory(src_root, ec)) {
    return Status::Error(ErrorCode::kNotFound, "本地目录不存在: " + archive::Utf8(src_root));
  }
  if (!fs::is_regular_file(src_root / "package.json", ec)) {
    return Status::Error(ErrorCode::kNotFound,
                         "本地目录里没有 package.json: " + archive::Utf8(src_root));
  }

  fs::recursive_directory_iterator it(src_root, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "读取本地目录失败 " + archive::Utf8(src_root) + ": " + ec.message());
  }
  const fs::recursive_directory_iterator end;
  while (it != end) {
    const fs::directory_entry& entry = *it;
    std::error_code entry_ec;
    const fs::file_status link_status = entry.symlink_status(entry_ec);
    if (entry_ec) {
      return Status::Error(ErrorCode::kIo,
                           "读取条目状态失败 " + archive::Utf8(entry.path()) + ": " +
                               entry_ec.message());
    }
    const std::string base = archive::Utf8(entry.path().filename());
    // 目录先判跳过：disable_recursion_pending 之后不会进它的子树。
    if (fs::is_directory(link_status) && SkipLocalDirName(base)) {
      it.disable_recursion_pending();
      ++st->skipped;
      it.increment(ec);
      if (ec) break;
      continue;
    }
    // 符号链接/设备/FIFO：跳过，绝不跟随。
    if (fs::is_symlink(link_status) ||
        (!fs::is_directory(link_status) && !fs::is_regular_file(link_status))) {
      ++st->skipped;
      it.increment(ec);
      if (ec) break;
      continue;
    }
    // 相对路径统一成正斜杠：Windows 的 preferred separator 是 '\\'，
    // SafeRelativePath 见到 '\\' 会直接拒绝，先规整掉再校验。
    std::string rel = archive::Utf8(entry.path().lexically_relative(src_root));
    std::replace(rel.begin(), rel.end(), '\\', '/');
    std::string norm;
    if (!archive::SafeRelativePath(rel, &norm)) {
      return Status::Error(ErrorCode::kForbidden,
                           "路径不安全（绝对路径/盘符/.. 段）: " + rel);
    }
    std::string target;
    const Status joined = archive::SafeJoin(dest_dir, norm, &target);
    if (!joined.ok()) {
      return Status::Error(ErrorCode::kForbidden,
                           "路径逃逸被拦截: " + rel + " -> " + joined.message());
    }
    if (fs::is_directory(link_status)) {
      fs::create_directories(fs::path(target), entry_ec);
      if (entry_ec) {
        return Status::Error(ErrorCode::kIo,
                             "建目录失败 " + target + ": " + entry_ec.message());
      }
      ++st->dirs;
      it.increment(ec);
      if (ec) break;
      continue;
    }
    const std::uintmax_t file_size = entry.file_size(entry_ec);
    if (entry_ec) {
      return Status::Error(ErrorCode::kIo,
                           "读取文件大小失败 " + archive::Utf8(entry.path()));
    }
    if (file_size > max_total || st->total_bytes + file_size > max_total) {
      return Status::Error(ErrorCode::kParse,
                           "复制后总量超过上限（" + std::to_string(max_total) + " 字节）");
    }
    std::string body;
    const Status read = ReadWholeFile(entry.path(), &body);
    if (!read.ok()) {
      return Status::Error(ErrorCode::kIo,
                           "读取失败 " + archive::Utf8(entry.path()) + ": " + read.message());
    }
    // WriteWholeFile 负责建父目录 + 原子替换（先写 .tmp 再 rename）。
    const Status write = WriteWholeFile(fs::path(target), body);
    if (!write.ok()) return write;
    ++st->files;
    st->total_bytes += body.size();
    it.increment(ec);
    if (ec) break;
  }
  if (ec) {
    return Status::Error(ErrorCode::kIo, "遍历本地目录失败: " + ec.message());
  }
  if (st->files == 0) {
    // 两种诱因完全不同，报错必须分开，否则用户按「目录是空的」去排查，
    // 而真因是 Android 的 scoped storage 让 App 读不进 /sdcard/Download 这类
    // 公共目录（文件明明在那里，但 opendir/stat 全部失败，遍历计数为 0）。
    // 先 stat 一下源目录本身：能 stat 到却一个文件都读不出 => 权限问题。
    std::error_code probe_ec;
    const bool dir_readable = fs::exists(src_root, probe_ec) && !probe_ec;
    if (dir_readable) {
      return Status::Error(
          ErrorCode::kParse,
          "本地目录读不出任何文件：目录存在但内容不可读（Android 上通常是"
          "scoped storage 限制——请把插件放到 App 自己的可读位置，例如 "
          "/sdcard/Android/data/<包名>/files/ 下，而不是 /sdcard/Download）");
    }
    return Status::Error(ErrorCode::kParse,
                         "本地目录不存在或不可访问: " + archive::Utf8(src_root));
  }
  return Status();
}

// ---------------------------------------------------------------- npm 元数据

Status FetchNpmTarball(const Spec& spec, const std::string& registry,
                       std::string* tarball_url, std::string* resolved_version) {
  const std::string base = [&] {
    std::string b = registry.empty() ? std::string(kDefaultRegistry) : registry;
    while (!b.empty() && b.back() == '/') b.pop_back();
    return b;
  }();
  const std::string meta_url = base + "/" + UrlEncodePath(spec.name);
  HttpResponse resp;
  Status st = HttpGetOnceWithRetry(meta_url, "dsh-core-cpp/0.1 (plugin installer)",
                                   "application/json", kMaxMetaBytes, &resp);
  if (!st) {
    if (st.code() == ErrorCode::kNotFound) {
      return Status::Error(ErrorCode::kNotFound,
                           "npm 包不存在: " + spec.name + "（" + meta_url + " 返回 404）");
    }
    return Status::Error(st.code(), "拉取 npm 元数据失败: " + st.message());
  }
  Json meta;
  st = Json::Parse(resp.body, &meta);
  if (!st) {
    return Status::Error(ErrorCode::kParse, "npm 元数据不是合法 JSON: " + st.message());
  }
  if (!meta.is_object()) {
    return Status::Error(ErrorCode::kParse, "npm 元数据不是 JSON 对象");
  }
  const Json* versions = meta.find("versions");
  if (versions == nullptr || !versions->is_object()) {
    return Status::Error(ErrorCode::kParse, "npm 元数据缺少 versions");
  }
  std::string want = spec.version;
  if (want.empty()) {
    if (const Json* tags = meta.find("dist-tags"); tags != nullptr && tags->is_object()) {
      want = tags->get_string("latest");
    }
    if (want.empty()) {
      return Status::Error(ErrorCode::kParse, "npm 元数据缺少 dist-tags.latest");
    }
  }
  const Json* entry = versions->find(want);
  if (entry == nullptr || !entry->is_object()) {
    return Status::Error(ErrorCode::kNotFound,
                         "npm 包 " + spec.name + " 没有版本 " + want + "（可用版本 " +
                             std::to_string(versions->object().size()) + " 个）");
  }
  const Json* dist = entry->find("dist");
  if (dist == nullptr || !dist->is_object()) {
    return Status::Error(ErrorCode::kParse, "版本 " + want + " 缺少 dist 字段");
  }
  *tarball_url = dist->get_string("tarball");
  if (tarball_url->empty()) {
    return Status::Error(ErrorCode::kParse, "版本 " + want + " 缺少 dist.tarball");
  }
  *resolved_version = entry->get_string("version");
  if (resolved_version->empty()) *resolved_version = want;
  return Status();
}

// ---------------------------------------------------------------- manifest

/// 写 manifest.json。
///
/// platform / inject 是原版客户端插件（package.json 的 dsh.client）的诊断投影：
/// plugin/list 靠它们区分「这是原版浏览器插件」还是「普通 Node 插件」。
/// 两者**都允许为空**，缺省写成空串，不引入任何失败路径。
Status WriteManifestJson(const fs::path& dir, const std::string& id,
                         const std::string& name, const std::string& version,
                         const std::string& entry, const std::string& source,
                         const std::string& platform, const std::string& inject) {
  Json json(JsonObject{});
  json["id"] = Json(id);
  json["name"] = Json(name);
  json["version"] = Json(version);
  json["entry"] = Json(entry.empty() ? std::string("index.js") : entry);
  json["source"] = Json(source);
  json["installedAt"] = Json(NowMillis());
  json["platform"] = Json(platform);
  json["inject"] = Json(inject);
  return WriteWholeFile(dir / "manifest.json", json.dump() + "\n");
}

}  // namespace

// ================================================================== 安装

Status Install(const std::string& spec, const std::string& pluginsDir,
               const std::string& npmRegistry, FetchResult* out) {
  FetchResult result;
  const auto fail = [&](const Status& st) {
    result.error = st.message();
    if (out != nullptr) *out = result;
    return st;
  };

  if (pluginsDir.empty()) {
    return fail(Status::Error(ErrorCode::kArgumentsInvalid, "pluginsDir 不能为空"));
  }
  Spec parsed;
  Status st = ParseSpec(spec, &parsed);
  if (!st) return fail(st);
  if (parsed.kind == Spec::Kind::kGithub) result.id = parsed.name;

  std::error_code ec;
  fs::create_directories(pluginsDir, ec);
  if (ec) {
    return fail(Status::Error(ErrorCode::kIo,
                              "建 plugins 目录失败 " + pluginsDir + ": " + ec.message()));
  }

  // ---- 1. 取包体（先放内存，20 MB 上限；插件包不值得流式落盘再读回来）----
  // 四种形态在这里分叉，之后全部汇合到同一条「解包 -> 读 package.json ->
  // 选入口 -> 写 manifest -> 落位」的流程：
  //   npm / github  -> 网络 tarball（tar.gz）
  //   local:/path   -> 本地目录（复制，不走内存）
  //   zip:/path     -> 本地 zip（读进内存再解）
  std::string archive_bytes;
  std::string source;
  std::string resolved_version;
  // local: 形态没有包体，解包阶段直接复用源目录；其它形态都走 archive_bytes。
  fs::path local_src_root;
  if (parsed.kind == Spec::Kind::kLocal) {
    source = "local";
    local_src_root = fs::path(parsed.path);
    std::error_code local_ec;
    if (!fs::is_directory(local_src_root, local_ec)) {
      return fail(Status::Error(ErrorCode::kNotFound,
                                "本地目录不存在: " + parsed.path));
    }
    if (!fs::is_regular_file(local_src_root / "package.json", local_ec)) {
      return fail(Status::Error(ErrorCode::kNotFound,
                                "本地目录里没有 package.json: " + parsed.path));
    }
  } else if (parsed.kind == Spec::Kind::kZip) {
    source = "zip";
    const fs::path zip_path(parsed.path);
    std::error_code local_ec;
    if (!fs::is_regular_file(zip_path, local_ec)) {
      return fail(Status::Error(ErrorCode::kNotFound, "本地 zip 不存在: " + parsed.path));
    }
    const std::uintmax_t zip_size = fs::file_size(zip_path, local_ec);
    if (local_ec) {
      return fail(Status::Error(ErrorCode::kIo,
                                "读取 zip 大小失败 " + parsed.path + ": " + local_ec.message()));
    }
    if (zip_size > kMaxDownloadBytes) {
      return fail(Status::Error(ErrorCode::kParse,
                                "zip 超过上限（" + std::to_string(kMaxDownloadBytes) +
                                    " 字节）: " + parsed.path));
    }
    st = ReadWholeFile(zip_path, &archive_bytes);
    if (!st) return fail(Status::Error(ErrorCode::kIo, "读取 zip 失败: " + st.message()));
  } else if (parsed.kind == Spec::Kind::kGithub) {
    source = "github";
    const std::string url = "https://codeload.github.com/" +
                            UrlEncodePath(parsed.name) + "/tar.gz/" +
                            UrlEncodePath(parsed.ref);
    HttpResponse resp;
    st = HttpGetOnceWithRetry(url, "dsh-core-cpp/0.1 (plugin installer)",
                              "application/x-gzip", kMaxDownloadBytes, &resp);
    if (!st) {
      if (st.code() == ErrorCode::kNotFound) {
        return fail(Status::Error(ErrorCode::kNotFound,
                                  "github 仓库/分支不存在: " + parsed.name + "#" + parsed.ref +
                                      "（" + url + " 返回 404）"));
      }
      return fail(Status::Error(st.code(), "下载 github 归档失败: " + st.message()));
    }
    archive_bytes = std::move(resp.body);
  } else {
    source = "npm";
    std::string tarball_url;
    st = FetchNpmTarball(parsed, npmRegistry, &tarball_url, &resolved_version);
    if (!st) return fail(st);
    HttpResponse resp;
    st = HttpGetOnceWithRetry(tarball_url, "dsh-core-cpp/0.1 (plugin installer)", "*/*",
                              kMaxDownloadBytes, &resp);
    if (!st) {
      return fail(Status::Error(st.code(), "下载 npm tarball 失败: " + st.message()));
    }
    archive_bytes = std::move(resp.body);
  }
  if (parsed.kind != Spec::Kind::kLocal && archive_bytes.size() < 18) {
    return fail(Status::Error(ErrorCode::kParse, "包体过小，不是合法 tar.gz / zip"));
  }

  // ---- 2. 解压到暂存目录（不直接写 <plugins>/<id>，失败时不留半成品）----
  fs::path temp_dir = fs::path(pluginsDir) / (".staging-" + RandomSuffix());
  // 建之前先确认父目录确实存在；create_directory 不递归，避免意外创建设计外的层级。
  if (!fs::create_directory(temp_dir, ec) || ec) {
    return fail(Status::Error(ErrorCode::kIo,
                              "建暂存目录失败 " + archive::Utf8(temp_dir) + ": " +
                                  ec.message()));
  }
  struct TempGuard {
    fs::path dir;
    bool keep = false;
    ~TempGuard() {
      if (!keep) RemoveDirQuiet(dir);
    }
  } guard{temp_dir};

  Stats stats;
  if (local_src_root.empty()) {
    // zip: 形态走中央目录 + raw deflate（zip 有自己的目录结构，不是 tar）；
    // npm / github 仍走 gzip + tar。
    if (parsed.kind == Spec::Kind::kZip) {
      st = archive::Unzip(archive_bytes, archive::Utf8(temp_dir), kMaxUnpackedBytes, &stats);
    } else {
      std::string tar_bytes;
      st = archive::Gunzip(archive_bytes, kMaxUnpackedBytes, &tar_bytes);
      if (!st) return fail(Status::Error(ErrorCode::kParse, st.message()));
      st = archive::Untar(tar_bytes, archive::Utf8(temp_dir), kMaxUnpackedBytes,
                          /*strip_single_root=*/true, &stats);
    }
    if (!st) {
      if (st.code() == ErrorCode::kForbidden) {
        return fail(Status::Error(ErrorCode::kForbidden, "解包被拒绝: " + st.message()));
      }
      return fail(Status::Error(st.code(), "解包失败: " + st.message()));
    }
  } else {
    // local: 形态：复制（不移动）源目录，跳过 node_modules 与 .git。
    st = CopyLocalTree(local_src_root, archive::Utf8(temp_dir), kMaxUnpackedBytes, &stats);
    if (!st) {
      if (st.code() == ErrorCode::kForbidden) {
        return fail(Status::Error(ErrorCode::kForbidden, "复制被拒绝: " + st.message()));
      }
      return fail(Status::Error(st.code(), "复制本地插件失败: " + st.message()));
    }
  }

  // ---- 3. 定位 package.json，取 id/版本/入口 ----
  fs::path package_root;
  st = FindPackageRoot(temp_dir, &package_root);
  if (!st) return fail(st);

  std::string package_text;
  st = ReadWholeFile(package_root / "package.json", &package_text);
  if (!st) {
    return fail(Status::Error(ErrorCode::kParse,
                              "解包后没有 package.json（" + st.message() + "）"));
  }
  std::string pkg_name;
  std::string pkg_version;
  std::string entry;
  std::string platform;
  std::string inject;
  st = ParsePackageJson(package_text, &pkg_name, &pkg_version, &entry, &platform, &inject);
  if (!st) return fail(st);
  if (pkg_name.empty()) {
    // package.json 缺 name：用 spec 里的名字兜底（github 是 owner/repo 的 repo 段；
    // local 是目录名；zip 是去掉 .zip 后缀的文件名）。
    switch (parsed.kind) {
      case Spec::Kind::kGithub:
        pkg_name = parsed.name.substr(parsed.name.rfind('/') + 1);
        break;
      case Spec::Kind::kLocal:
        pkg_name = archive::Utf8(local_src_root.filename());
        break;
      case Spec::Kind::kZip: {
        const std::string file = archive::Utf8(fs::path(parsed.path).filename());
        const std::size_t dot = file.rfind('.');
        pkg_name = (dot == std::string::npos || dot == 0) ? file : file.substr(0, dot);
        break;
      }
      default:
        pkg_name = parsed.name;
        break;
    }
  }
  // resolved_version 只对 npm/github 有值（本地形态没有注册表元数据可读），
  // 所以本地包装出来的版本号就等于 package.json 里写的那个，缺了就是空串。
  if (pkg_version.empty()) pkg_version = resolved_version;
  const std::string id = IdFromPackageName(pkg_name);
  if (!archive::IsSafePluginId(id)) {
    return fail(Status::Error(ErrorCode::kForbidden,
                              "插件 id 不能用作目录名: " + id + "（来自 package.json 的 name）"));
  }
  result.id = id;
  result.name = pkg_name;
  result.source = source;
  result.version = pkg_version;
  result.entry = entry;
  result.platform = platform;
  result.inject = inject;

  // 入口文件必须真的存在：写错 main 的包装进去也跑不起来，这里提前报。
  if (!fs::is_regular_file(package_root / entry, ec)) {
    return fail(Status::Error(ErrorCode::kNotFound,
                              "入口文件不存在: " + entry + "（包 " + pkg_name + "）"));
  }

  // ---- 4. 写 manifest.json（在暂存目录里写，随后整体 rename）----
  st = WriteManifestJson(package_root, id, pkg_name, pkg_version, entry, source,
                         platform, inject);
  if (!st) return fail(st);

  // ---- 5. 落位：<plugins>/<id> ----
  const fs::path target_dir = fs::path(pluginsDir) / id;
  std::string target_text;
  st = archive::SafeJoin(pluginsDir, id, &target_text);
  if (!st) return fail(st);
  if (fs::exists(target_dir, ec)) {
    // 重装：先删旧的。失败直接报错，不留两份。
    fs::remove_all(target_dir, ec);
    if (ec) {
      return fail(Status::Error(ErrorCode::kIo,
                                "删除旧版本失败 " + archive::Utf8(target_dir) + ": " +
                                    ec.message()));
    }
  }
  fs::rename(package_root, target_dir, ec);
  if (ec) {
    return fail(Status::Error(ErrorCode::kIo,
                              "落位失败 " + archive::Utf8(package_root) + " -> " +
                                  archive::Utf8(target_dir) + ": " + ec.message()));
  }
  guard.keep = true;  // 暂存目录可能还留着包体外壳，交给析构清理
  RemoveDirQuiet(temp_dir);

  result.dir = archive::Utf8(target_dir);
  if (out != nullptr) *out = result;
  return Status();
}

// ================================================================== 列表 / 卸载

Status ListInstalled(const std::string& pluginsDir, std::vector<InstalledPlugin>* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ListInstalled: out is null");
  }
  out->clear();
  std::error_code ec;
  const fs::path root(pluginsDir);
  if (!fs::is_directory(root, ec)) return Status();  // 目录不存在 == 没有插件
  fs::directory_iterator it(root, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "读取 " + pluginsDir + " 失败: " + ec.message());
  }
  std::vector<InstalledPlugin> found;
  for (const fs::directory_entry& entry : it) {
    std::error_code ec2;
    if (!entry.is_directory(ec2)) continue;
    const std::string name = archive::Utf8(entry.path().filename());
    if (!name.empty() && name.front() == '.') continue;  // 跳过 .staging-*
    std::string text;
    if (!ReadWholeFile(entry.path() / "manifest.json", &text).ok()) continue;
    Json json;
    if (!Json::Parse(text, &json).ok() || !json.is_object()) continue;
    InstalledPlugin plugin;
    plugin.id = json.get_string("id");
    if (plugin.id.empty()) plugin.id = name;
    plugin.name = json.get_string("name");
    plugin.version = json.get_string("version");
    plugin.entry = json.get_string("entry");
    if (plugin.entry.empty()) plugin.entry = "index.js";
    plugin.source = json.get_string("source");
    plugin.platform = json.get_string("platform");
    plugin.inject = json.get_string("inject");
    plugin.installed_at = json.get_int64("installedAt", 0);
    plugin.dir = archive::Utf8(entry.path());
    found.push_back(std::move(plugin));
  }
  std::sort(found.begin(), found.end(),
            [](const InstalledPlugin& a, const InstalledPlugin& b) { return a.id < b.id; });
  *out = std::move(found);
  return Status();
}

Status Uninstall(const std::string& id, const std::string& pluginsDir) {
  if (!archive::IsSafePluginId(id)) {
    return Status::Error(ErrorCode::kForbidden, "插件 id 非法: " + id);
  }
  if (pluginsDir.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "pluginsDir 不能为空");
  }
  std::string target;
  Status st = archive::SafeJoin(pluginsDir, id, &target);
  if (!st) return st;
  std::error_code ec;
  if (!fs::exists(fs::path(target), ec)) {
    return Status::Error(ErrorCode::kNotFound, "插件不存在: " + id);
  }
  fs::remove_all(fs::path(target), ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "删除插件目录失败 " + target + ": " + ec.message());
  }
  return Status();
}

}  // namespace dsh::pluginhost
