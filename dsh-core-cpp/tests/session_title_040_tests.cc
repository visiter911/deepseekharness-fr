// SPDX-License-Identifier: Apache-2.0
// tests/session_title_040_tests.cc -- 0.4 会话标题规范化/fallback 验收。
//
// 被测：dsh::CleanTitleText / TruncateTitleUtf8 / NormalizeSessionTitle /
//       FallbackSessionTitle（src/session/title.cc）。
// 对照原版 @deepseek-ai/dsh-session-title/src/normalize.ts：
//   cleanTitleText  去 OSC/CSI/ESC 序列 + C0/C1 控制字符 + 方向性不可见字符，
//                   再把空白折叠成单空格并 trim；
//   truncateTitleUtf8  按 UTF-8 **字节** 截断，绝不切码点；
//   normalizeSessionTitle = truncate(clean(x), maxBytes).trimEnd；
//   fallbackSessionTitle  = clean -> 前 maxWords 个空格词 -> truncate -> trimEnd，
//                   **不加省略号**；CJK 无空格时整段算一个词。

#include <cstddef>
#include <sstream>
#include <string>
#include <type_traits>

#include "dsh/session/title.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}

namespace {  // 本 TU 私有 Str：放进 dsh_test 会被链接器跨 TU 合并成随机其一
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}
}  // namespace

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { ::dsh_test::Register(#name, &name); }           \
  } reg_##name;                                                   \
  void name()
#define EXPECT_TRUE(cond)                                         \
  ::dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  ::dsh_test::Expect((actual) == (expected), __FILE__, __LINE__, \
                   #actual " == " #expected, Str(expected),       \
                   Str(actual))

namespace {

// 测试用转义（避免源文件里出现真控制字节）。
const char kEsc = '\x1B';
const char kBel = '\x07';

/// 断言没有半个码点：逐字节验证结果是合法 UTF-8。
bool IsValidUtf8(const std::string& s) {
  std::size_t i = 0;
  while (i < s.size()) {
    const unsigned char c = static_cast<unsigned char>(s[i]);
    std::size_t need = 0;
    if (c < 0x80) {
      need = 0;
    } else if ((c & 0xE0) == 0xC0) {
      need = 1;
    } else if ((c & 0xF0) == 0xE0) {
      need = 2;
    } else if ((c & 0xF8) == 0xF0) {
      need = 3;
    } else {
      return false;
    }
    if (i + need >= s.size() && need > 0) return false;
    for (std::size_t k = 1; k <= need; ++k) {
      if ((static_cast<unsigned char>(s[i + k]) & 0xC0) != 0x80) return false;
    }
    i += need + 1;
  }
  return true;
}

}  // namespace

// ---------------------------------------------------------------- clean

RUN_TEST(SessionTitle040_CleanStripsAnsiSequences) {
  // CSI（SGR 颜色）与 OSC（终端标题，BEL 终止）都要消失，可见文本保留。
  std::string input = std::string("红") + kEsc + "[31m文字" + kEsc + "[0m";
  input += std::string(" ") + kEsc + "]0;窗口标题" + kBel + "尾巴";
  EXPECT_EQ(dsh::CleanTitleText(input), std::string("红文字 尾巴"));
}

RUN_TEST(SessionTitle040_CleanKeepsUnterminatedOscLookingEmpty) {
  // 上游 OSC 允许「$（串尾）」终止：未终止的 OSC 一直吃到结尾，整段删。
  const std::string input = std::string("前缀") + kEsc + "]2;没有终止符的很长标题";
  EXPECT_EQ(dsh::CleanTitleText(input), std::string("前缀"));
  // 只剩未终止 OSC 时结果为空。
  EXPECT_TRUE(dsh::CleanTitleText(std::string(1, kEsc) + "]2;只有转义").empty());
}

RUN_TEST(SessionTitle040_CleanStripsDirectionalControls) {
  // U+202E（RLO）、U+200B（零宽空格）、U+2066..U+2069（bidi isolate）、U+FEFF、U+200E。
  std::string input = "a";
  input += "\xE2\x80\xAE";  // U+202E
  input += "b\xE2\x80\x8B";  // U+200B
  input += "\xE2\x81\xA6\xE2\x81\xA9";  // U+2066 U+2069
  input += "\xEF\xBB\xBF";  // U+FEFF (BOM)
  input += "\xE2\x80\x8E";  // U+200E
  input += "c";
  EXPECT_EQ(dsh::CleanTitleText(input), std::string("abc"));
}

RUN_TEST(SessionTitle040_CleanCollapsesWhitespace) {
  // 空白（含 \t \r \n、全角空格、NBSP）折叠成一个空格，两端 trim。
  const std::string input = std::string("  \t新\n\n行\r 标题 \xE3\x80\x80尾巴  ");
  EXPECT_EQ(dsh::CleanTitleText(input), std::string("新 行 标题 尾巴"));
  EXPECT_TRUE(dsh::CleanTitleText(std::string("\t \n  ")).empty());
}

RUN_TEST(SessionTitle040_CleanRemovesAllControlsToEmpty) {
  // 全是控制序列/控制字符 -> 空串（rename 据此判 invalid）。
  std::string input;
  input += kEsc;
  input += "[1;31m";
  input += "\x01\x02\x7F";
  EXPECT_TRUE(dsh::CleanTitleText(input).empty());
  // 无终止字节的 CSI（例如串尾只剩 C1 CSI 引导符）**对齐上游正则**：
  // CSI_SEQUENCE 要求 final byte，匹配不上就不删；CONST chars 只含 0x7F-0x9F 区段，
  // 而 0x9B 本身属于 C1，所以会被 CONTROL_CHARACTER 单独删掉。
  std::string c1_only;
  c1_only += "\xC2\x9B";
  EXPECT_TRUE(dsh::CleanTitleText(c1_only).empty());
  // 真正完整的 C1 CSI（引导符 + final byte 'm'）整段删。
  std::string c1_csi = "\xC2\x9B";
  c1_csi += "0m正文";
  EXPECT_EQ(dsh::CleanTitleText(c1_csi), std::string("正文"));
}

// ---------------------------------------------------------------- truncate

RUN_TEST(SessionTitle040_TruncateCountsBytesNotChars) {
  // 汉字 3 字节：预算 6 字节 -> 恰好 2 个汉字。
  const std::string cjk = "\xE5\xAD\x97\xE5\xAD\x97\xE5\xAD\x97";  // 字字字
  EXPECT_EQ(dsh::TruncateTitleUtf8(cjk, 6), cjk.substr(0, 6));
  EXPECT_EQ(dsh::TruncateTitleUtf8(cjk, 6).size(), static_cast<std::size_t>(6));
  // 预算 7 字节仍只能放 2 个汉字（第 3 个要 9 字节）——**不切码点**。
  const std::string budget7 = dsh::TruncateTitleUtf8(cjk, 7);
  EXPECT_EQ(budget7.size(), static_cast<std::size_t>(6));
  EXPECT_TRUE(IsValidUtf8(budget7));
  // 4 字节 emoji 也一样：预算 5 只放 1 个。
  const std::string emoji = "\xF0\x9F\x98\x80\xF0\x9F\x98\x80";
  const std::string one = dsh::TruncateTitleUtf8(emoji, 5);
  EXPECT_EQ(one.size(), static_cast<std::size_t>(4));
  EXPECT_TRUE(IsValidUtf8(one));
  // 不超预算时原样返回。
  EXPECT_EQ(dsh::TruncateTitleUtf8(std::string("abc"), 80), std::string("abc"));
}

// ---------------------------------------------------------------- normalize

RUN_TEST(SessionTitle040_NormalizeUsesMaxTitleBytesBudget) {
  // 常量必须等于 base bundle 的 maxTitleBytes:80。
  EXPECT_EQ(dsh::kSessionTitleMaxBytes, static_cast<std::size_t>(80));
  // 280 字节 -> 只有 80。用 ASCII 便于精确计数。
  const std::string long_ascii(280, 'a');
  const std::string out = dsh::NormalizeSessionTitle(long_ascii, dsh::kSessionTitleMaxBytes);
  EXPECT_EQ(out.size(), static_cast<std::size_t>(80));
  // CJK：26 个汉字 = 78 字节（放得下）；27 个再截只能到 78 字节（不切码点）。
  const std::string cjk_unit = "\xE5\xAD\x97";
  std::string cjk26;
  for (int i = 0; i < 26; ++i) cjk26 += cjk_unit;
  EXPECT_EQ(dsh::NormalizeSessionTitle(cjk26, 80).size(), static_cast<std::size_t>(78));
  const std::string cjk27 = cjk26 + cjk_unit;
  const std::string cut = dsh::NormalizeSessionTitle(cjk27, 80);
  EXPECT_EQ(cut.size(), static_cast<std::size_t>(78));
  EXPECT_TRUE(IsValidUtf8(cut));
}

RUN_TEST(SessionTitle040_NormalizeTrimsTrailingSpaceAfterTruncate) {
  // 截断点恰好落在空格上：trimEnd 要去掉（上游 .trimEnd()）。
  std::string input(79, 'a');
  input += " bcdef";  // 第 80 字节是空格
  const std::string out = dsh::NormalizeSessionTitle(input, 80);
  EXPECT_EQ(out.size(), static_cast<std::size_t>(79));
  EXPECT_TRUE(out.back() == 'a');
}

RUN_TEST(SessionTitle040_NormalizeEmptyAfterClean) {
  EXPECT_TRUE(dsh::NormalizeSessionTitle(std::string(), 120).empty());
  EXPECT_TRUE(dsh::NormalizeSessionTitle(std::string("   \t"), 80).empty());
  EXPECT_TRUE(dsh::NormalizeSessionTitle(std::string(1, kEsc) + "[0m", 80).empty());
}
// ---------------------------------------------------------------- fallback

RUN_TEST(SessionTitle040_FallbackKeepsAtMostWords) {
  // base bundle: fallbackMaxWords = 5。
  EXPECT_EQ(dsh::kSessionTitleFallbackMaxWords, static_cast<std::size_t>(5));
  const std::string input = "一 二 三 四 五 六 七 八";
  EXPECT_EQ(dsh::FallbackSessionTitle(input, dsh::kSessionTitleFallbackMaxWords,
                                     dsh::kSessionTitleFallbackMaxBytes),
            std::string("一 二 三 四 五"));
  // 少于 5 词：原样（词间恰好一个空格）。
  EXPECT_EQ(dsh::FallbackSessionTitle(std::string("只有 两个"), 5, 40),
            std::string("只有 两个"));
}

RUN_TEST(SessionTitle040_FallbackCapsAtBytesWithoutEllipsis) {
  // base bundle: fallbackMaxBytes = 40。
  EXPECT_EQ(dsh::kSessionTitleFallbackMaxBytes, static_cast<std::size_t>(40));
  // 5 个 20 字节的 ASCII 词 = 5*20 + 4 空格 = 104 字节 -> 截到 40 字节并 trimEnd。
  std::string input;
  for (int i = 0; i < 5; ++i) {
    if (i != 0) input += " ";
    input += std::string(20, static_cast<char>('a' + i));
  }
  const std::string out = dsh::FallbackSessionTitle(input, 5, 40);
  EXPECT_TRUE(out.size() <= static_cast<std::size_t>(40));
  EXPECT_TRUE(IsValidUtf8(out));
  // **不添加省略号**：不含 …(U+2026) 也不含 ...
  EXPECT_TRUE(out.find("\xE2\x80\xA6") == std::string::npos);
  EXPECT_TRUE(out.find("...") == std::string::npos);
  // trimEnd：结尾必须是词内的字母，不是空格。
  EXPECT_TRUE(!out.empty() && out.back() != ' ');
}

RUN_TEST(SessionTitle040_FallbackCjkIsOneWordAndByteCut) {
  // 无空格的中文整段算一个词：不按词数截，而是按 40 字节截 -> 13 个汉字（39 字节）。
  const std::string cjk_unit = "\xE5\xAD\x97";
  std::string input;
  for (int i = 0; i < 50; ++i) input += cjk_unit;
  const std::string out = dsh::FallbackSessionTitle(input, 5, 40);
  EXPECT_EQ(out.size(), static_cast<std::size_t>(39));
  EXPECT_TRUE(IsValidUtf8(out));
  EXPECT_EQ(out.size() % 3, static_cast<std::size_t>(0));
}

RUN_TEST(SessionTitle040_FallbackCleansControlSequences) {
  // 首条消息带 ANSI 颜色与 bidi 控制符：fallback 里必须一个都不剩。
  std::string input = std::string(1, kEsc) + "[32m帮我";
  input += "\xE2\x80\xAE";  // RLO
  input += "修 bug\n第二行";
  const std::string out = dsh::FallbackSessionTitle(input, 5, 40);
  EXPECT_EQ(out, std::string("帮我修 bug 第二行"));
  EXPECT_TRUE(dsh::FallbackSessionTitle(std::string(1, kEsc) + "[0m", 5, 40).empty());
}

RUN_TEST(SessionTitle040_FallbackPlaceholderAttachmentIsNormalized) {
  // 纯附件（没有正文）时的占位词也要能走同一套规范化并保持可见。
  EXPECT_EQ(dsh::FallbackSessionTitle(std::string("附件"), 5, 40), std::string("附件"));
}

// ---------------------------------------------------------------- schedule

RUN_TEST(SessionTitle040_ScheduleTitleGoesThroughSameNormalize) {
  // schedule 命名会话接受的是 RenderSessionTitle 的产物，再走同一 normalize(maxTitleBytes=80)。
  // 这里验证「render -> normalize」这条接受链路两端一致：短标题不变，
  // 而超长/含控制序列的标题被规范化到 <=80 字节。
  const std::string short_title = "喝水提醒";
  EXPECT_EQ(dsh::NormalizeSessionTitle(short_title, dsh::kSessionTitleMaxBytes),
            short_title);
  std::string noisy = std::string(1, kEsc) + "[1m" + short_title + "\xE2\x80\xAE";
  EXPECT_EQ(dsh::NormalizeSessionTitle(noisy, dsh::kSessionTitleMaxBytes), short_title);
  const std::string too_long(300, 'x');
  EXPECT_EQ(dsh::NormalizeSessionTitle(too_long, dsh::kSessionTitleMaxBytes).size(),
            static_cast<std::size_t>(80));
}

// ---------------------------------------- 边界补充（对照上游正则逐条）

RUN_TEST(SessionTitle040_CleanStripsC1CsiAndC1Osc) {
  // 上游 CSI_SEQUENCE / OSC_SEQUENCE 也认 **C1** 形式（U+009B / U+009D，UTF-8 是 C2 9B / C2 9D）。
  const std::string c1_csi = "\xC2\x9B" "31mRED";           // C1 CSI + 31m
  EXPECT_EQ(dsh::CleanTitleText(c1_csi), std::string("RED"));
  const std::string c1_osc = std::string("before") + "\xC2\x9D" + "title" + "\x07" + "after";
  EXPECT_EQ(dsh::CleanTitleText(c1_osc), std::string("beforeafter"));
}

RUN_TEST(SessionTitle040_CleanKeepsC1NonControlPassThrough) {
  // U+009F 是 C1 控制字符（应删）；而 U+00A1 不是 —— 边界两侧都要对。
  const std::string c1_ctrl = std::string("a") + "\xC2\x9F" + "b";
  EXPECT_EQ(dsh::CleanTitleText(c1_ctrl), std::string("ab"));
  const std::string not_ctrl = std::string("a") + "\u00A1" + "b";  // U+00A1 ¡
  EXPECT_EQ(dsh::CleanTitleText(not_ctrl), std::string("a\u00A1b"));
}

RUN_TEST(SessionTitle040_CleanOscTerminatorVariants) {
  // 上游 OSC 终止符三种：BEL、ESC \\、或串尾。
  EXPECT_EQ(dsh::CleanTitleText(std::string("x") + "\x1B]0;t" + "\x07" + "y"), std::string("xy"));
  EXPECT_EQ(dsh::CleanTitleText(std::string("x") + "\x1B]0;t" + "\x1B\\" + "y"), std::string("xy"));
}

RUN_TEST(SessionTitle040_FallbackFiveWordsFortyBytes) {
  // base bundle 默认：5 词 / 40 字节（不是 README 示例的 8/96）。
  EXPECT_EQ(dsh::kSessionTitleFallbackMaxWords, static_cast<std::size_t>(5));
  EXPECT_EQ(dsh::kSessionTitleFallbackMaxBytes, static_cast<std::size_t>(40));
  EXPECT_EQ(dsh::kSessionTitleMaxBytes, static_cast<std::size_t>(80));
  const std::string six = "w1 w2 w3 w4 w5 w6";
  EXPECT_EQ(dsh::FallbackSessionTitle(six, dsh::kSessionTitleFallbackMaxWords,
                                      dsh::kSessionTitleFallbackMaxBytes),
            std::string("w1 w2 w3 w4 w5"));
}

RUN_TEST(SessionTitle040_FallbackNoEllipsisEver) {
  // 上游 fallback 不加省略号；我们的实现也不该加。
  const std::string long_word = std::string(200, 'z');
  const std::string out = dsh::FallbackSessionTitle(long_word, 5, 40);
  EXPECT_EQ(out.size(), static_cast<std::size_t>(40));
  EXPECT_TRUE(out.find("\\u2026") == std::string::npos);
  EXPECT_TRUE(out.find("...") == std::string::npos);
}

RUN_TEST(SessionTitle040_TruncateNeverSplitsCjkAtBudget) {
  // 80 字节预算下放 26 个 3 字节汉字（78B），第 27 个放不下就停。
  std::string cjk;
  for (int i = 0; i < 30; ++i) cjk += "\u4F60";  // 每个 3 字节
  const std::string cut = dsh::TruncateTitleUtf8(cjk, 80);
  EXPECT_EQ(cut.size(), static_cast<std::size_t>(78));
  EXPECT_EQ(cut.size() % 3, static_cast<std::size_t>(0));  // 没有半个汉字
}

RUN_TEST(SessionTitle040_NormalizeRejectsZeroBudget) {
  // maxBytes<=0 视为非法：上游 assertPositiveInteger 抛错；我们返回空串（调用方据此判 invalid）。
  EXPECT_EQ(dsh::NormalizeSessionTitle("hello", 0), std::string(""));
  EXPECT_EQ(dsh::TruncateTitleUtf8("hello", 0), std::string(""));
}