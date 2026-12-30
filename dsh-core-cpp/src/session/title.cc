// 会话标题的规范化与截断：见 include/dsh/session/title.h 的口径说明。

#include "dsh/session/title.h"

#include <cstddef>
#include <cstdint>
#include <string>

namespace dsh {
namespace {

constexpr char kEsc = '\x1B';
constexpr char kBell = '\x07';
constexpr char kCsi = '\x9B';   // C1 控制序列引导符（UTF-8 里是 0xC2 0x9B）
constexpr char kOsc = '\x9D';   // C1 OSC

/// 判断 s[i] 处是否是 C1 字节（U+0080..U+009F 的 UTF-8 尾字节），是则输出其码点。
bool C1At(const std::string& s, std::size_t i, std::uint32_t* out) {
  if (i + 1 >= s.size()) return false;
  if (static_cast<unsigned char>(s[i]) != 0xC2) return false;
  const unsigned char tail = static_cast<unsigned char>(s[i + 1]);
  if (tail < 0x80 || tail > 0x9F) return false;
  if (out != nullptr) *out = 0x80U + (static_cast<std::uint32_t>(tail) - 0x80U);
  return true;
}

/// 把 s[i] 处的 UTF-8 码点长度与码点值解出来（非法/截断序列按 1 字节处理）。
std::size_t DecodeCodePoint(const std::string& s, std::size_t i, std::uint32_t* out) {
  const unsigned char lead = static_cast<unsigned char>(s[i]);
  std::size_t len = 0;
  std::uint32_t cp = 0;
  if (lead < 0x80) {
    len = 1;
    cp = lead;
  } else if ((lead & 0xE0) == 0xC0 && i + 1 < s.size()) {
    len = 2;
    cp = (static_cast<std::uint32_t>(lead & 0x1F) << 6) |
         (static_cast<std::uint32_t>(static_cast<unsigned char>(s[i + 1]) & 0x3F));
  } else if ((lead & 0xF0) == 0xE0 && i + 2 < s.size()) {
    len = 3;
    cp = (static_cast<std::uint32_t>(lead & 0x0F) << 12) |
         (static_cast<std::uint32_t>(static_cast<unsigned char>(s[i + 1]) & 0x3F) << 6) |
         (static_cast<std::uint32_t>(static_cast<unsigned char>(s[i + 2]) & 0x3F));
  } else if ((lead & 0xF8) == 0xF0 && i + 3 < s.size()) {
    len = 4;
    cp = (static_cast<std::uint32_t>(lead & 0x07) << 18) |
         (static_cast<std::uint32_t>(static_cast<unsigned char>(s[i + 1]) & 0x3F) << 12) |
         (static_cast<std::uint32_t>(static_cast<unsigned char>(s[i + 2]) & 0x3F) << 6) |
         (static_cast<std::uint32_t>(static_cast<unsigned char>(s[i + 3]) & 0x3F));
  } else {
    len = 1;
    cp = lead;
  }
  if (out != nullptr) *out = cp;
  return len;
}

/// 空白判定：上游用 JS 的 `\s`（含 \t\n\v\f\r 空格、NBSP、全角空格、U+2028/2029、BOM）。
bool IsBlankCodePoint(std::uint32_t cp) {
  switch (cp) {
    case 0x09: case 0x0A: case 0x0B: case 0x0C: case 0x0D: case 0x20:
    case 0xA0: case 0x1680: case 0x2028: case 0x2029: case 0x202F:
    case 0x205F: case 0x3000: case 0xFEFF:
      return true;
    default:
      break;
  }
  return cp >= 0x2000 && cp <= 0x200A;
}

/// 方向性/不可见控制字符（上游 DIRECTIONAL_CONTROL）。BOM(0xFEFF) 同时是空白，
/// 上游两条规则都会命中；这里按方向性字符丢弃（结果相同）。
bool IsDirectionalControl(std::uint32_t cp) {
  if (cp == 0x200B || cp == 0x200E || cp == 0x200F) return true;
  if (cp >= 0x202A && cp <= 0x202E) return true;
  if (cp >= 0x2060 && cp <= 0x2064) return true;
  if (cp >= 0x2066 && cp <= 0x206F) return true;
  return cp == 0xFEFF;
}

/// 非空白 C0/C1 控制字符（上游 CONTROL_CHARACTER）。
bool IsControlByte(std::uint32_t cp) {
  if (cp <= 0x08) return true;
  if (cp == 0x0B || cp == 0x0C) return true;
  if (cp >= 0x0E && cp <= 0x1F) return true;
  return cp >= 0x7F && cp <= 0x9F;
}

}  // namespace

std::string CleanTitleText(const std::string& input) {
  std::string stripped;
  stripped.reserve(input.size());
  // ---- 第一步：按上游顺序删 OSC -> CSI -> ESC -> 控制字符 ----
  std::size_t i = 0;
  while (i < input.size()) {
    // OSC：(ESC ] 或 C1 OSC) 到 BEL / ESC \ 或串尾（未终止的尾巴整段删）。
    bool osc_start = false;
    std::size_t osc_len = 1;
    if (input[i] == kEsc && i + 1 < input.size() && input[i + 1] == ']') {
      osc_start = true;
      osc_len = 2;
    } else {
      std::uint32_t cp = 0;
      if (C1At(input, i, &cp) && cp == 0x9D) {
        osc_start = true;
        osc_len = 2;
      }
    }
    if (osc_start) {
      std::size_t j = i + osc_len;
      bool terminated = false;
      while (j < input.size()) {
        if (input[j] == kBell) { j += 1; terminated = true; break; }
        if (input[j] == kEsc && j + 1 < input.size() && input[j + 1] == '\\') {
          j += 2; terminated = true; break;
        }
        j += 1;
      }
      // terminated 与否都整段丢弃（上游 `(?:BEL|ESC \\ | $)`）。
      (void)terminated;
      i = j;
      continue;
    }
    // CSI：(ESC [ 或 C1 CSI) params intermediates final-byte。
    bool csi_start = false;
    std::size_t csi_len = 1;
    if (input[i] == kEsc && i + 1 < input.size() && input[i + 1] == '[') {
      csi_start = true;
      csi_len = 2;
    } else {
      std::uint32_t cp = 0;
      if (C1At(input, i, &cp) && cp == 0x9B) {
        csi_start = true;
        csi_len = 2;
      }
    }
    if (csi_start) {
      std::size_t j = i + csi_len;
      // params 0x30-0x3F、intermediates 0x20-0x2F、final 0x40-0x7E。
      while (j < input.size()) {
        const unsigned char c = static_cast<unsigned char>(input[j]);
        if (c >= 0x30 && c <= 0x3F) { j += 1; continue; }
        if (c >= 0x20 && c <= 0x2F) { j += 1; continue; }
        if (c >= 0x40 && c <= 0x7E) { j += 1; }  // 吃掉 final byte
        break;
      }
      i = j;
      continue;
    }
    // ESC ESC ...：两字节 ESC 序列 ESC [@-_]（0x40-0x5F）。
    if (input[i] == kEsc && i + 1 < input.size()) {
      const unsigned char c = static_cast<unsigned char>(input[i + 1]);
      if (c >= 0x40 && c <= 0x5F) { i += 2; continue; }
      // 单独的 ESC 属于 C0 控制字符，交给下面统一删。
    }
    // 控制字符 / 方向性字符：删。
    std::size_t len = 1;
    std::uint32_t cp = 0;
    {
      std::uint32_t c1 = 0;
      if (C1At(input, i, &c1)) {
        if (IsControlByte(c1)) { i += 2; continue; }
        len = 2;
        cp = c1;
      } else {
        len = DecodeCodePoint(input, i, &cp);
      }
    }
    if (IsControlByte(cp)) {
      i += len;
      continue;
    }
    if (IsDirectionalControl(cp)) {
      i += len;
      continue;
    }
    stripped.append(input, i, len);
    i += len;
  }

  // ---- 第二步：空白折叠成单空格并 trim（对应上游 `\s+` -> ' ' 然后 trim）----
  std::string out;
  out.reserve(stripped.size());
  bool pending_space = false;
  i = 0;
  while (i < stripped.size()) {
    std::uint32_t cp = 0;
    const std::size_t len = DecodeCodePoint(stripped, i, &cp);
    if (IsBlankCodePoint(cp)) {
      // 只有「已经有内容」时才把空白挂起；前导空白直接丢弃（等价 trim）。
      if (!out.empty()) pending_space = true;
      i += len;
      continue;
    }
    if (pending_space) {
      out.push_back(' ');
      pending_space = false;
    }
    out.append(stripped, i, len);
    i += len;
  }
  // 尾随空白（pending_space）自然被丢掉 = trimEnd。
  return out;
}

std::string TruncateTitleUtf8(const std::string& input, std::size_t max_bytes) {
  if (max_bytes == 0) return std::string();
  if (input.size() <= max_bytes) return input;
  // 逐码点累加，放不下就停 —— 绝不切半个码点。
  std::size_t used = 0;
  std::string out;
  out.reserve(max_bytes);
  std::size_t i = 0;
  while (i < input.size()) {
    std::uint32_t cp = 0;
    std::size_t len = DecodeCodePoint(input, i, &cp);
    (void)cp;
    if (i + len > input.size()) len = input.size() - i;
    if (used + len > max_bytes) break;
    out.append(input, i, len);
    used += len;
    i += len;
  }
  return out;
}

namespace {

/// 逐码点 trimEnd：截断可能把尾随空格/全角空格留在末尾（上游 `.trimEnd()`）。
/// 从尾部逐码点回退，遇第一个非空白码点即止（不会误删内部空白）。
std::string TrimEndBlank(const std::string& input) {
  // 单遍：cut 始终指向「当前末尾那段空白」的起点；遇到非空白就把它推回 size()。
  std::size_t cut = input.size();
  std::size_t i = 0;
  while (i < input.size()) {
    std::uint32_t cp = 0;
    const std::size_t len = DecodeCodePoint(input, i, &cp);
    if (IsBlankCodePoint(cp)) {
      if (cut == input.size()) cut = i;
    } else {
      cut = input.size();
    }
    i += len;
  }
  return input.substr(0, cut);
}

}  // namespace

std::string NormalizeSessionTitle(const std::string& input, std::size_t max_bytes) {
  return TrimEndBlank(TruncateTitleUtf8(CleanTitleText(input), max_bytes));
}

std::string FallbackSessionTitle(const std::string& input, std::size_t max_words,
                                  std::size_t max_bytes) {
  if (max_words == 0 || max_bytes == 0) return std::string();
  const std::string cleaned = CleanTitleText(input);
  // clean 之后词之间恰好是一个空格（上游 `split(' ').filter(Boolean)`）。
  std::string joined;
  std::size_t words = 0;
  std::size_t start = 0;
  while (start <= cleaned.size() && words < max_words) {
    std::size_t end = cleaned.find(' ', start);
    if (end == std::string::npos) end = cleaned.size();
    if (end > start) {
      if (!joined.empty()) joined.push_back(' ');
      joined.append(cleaned, start, end - start);
      ++words;
    }
    if (end >= cleaned.size()) break;
    start = end + 1;
  }
  std::string out = TruncateTitleUtf8(joined, max_bytes);
  while (!out.empty() && out.back() == ' ') out.pop_back();
  return out;
}

}  // namespace dsh