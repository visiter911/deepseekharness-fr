// SPDX-License-Identifier: Apache-2.0
// tests/tool_result_prune_tests.cc —— 原版 tool-result pruner 的纯函数回归。
//
// 钉死三件事（都很容易「看着对、其实错」）：
//   1) 阈值判据：**超过** 8192 码点才剪（等于阈值不动）；
//   2) 切片按 **Unicode 码点**（中文/emoji 不能被算成 3/4 或 2）；
//   3) 全局头 4096 + 尾 1024 + 单个 marker，非 text 块保序且不占配额。
#include <cstddef>
#include <sstream>
#include <string>

#include "dsh/core/json.h"
#include "dsh/session/tool_result_prune.h"

namespace dsh_test {
template <typename T>
std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
std::string Str(bool v) { return v ? "true" : "false"; }
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                        \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {
dsh::Json TextBlock(const std::string& text) {
  dsh::Json block(dsh::JsonObject{});
  block["type"] = dsh::Json(std::string("text"));
  block["text"] = dsh::Json(text);
  return block;
}
dsh::Json ImageBlock() {
  dsh::Json block(dsh::JsonObject{});
  block["type"] = dsh::Json(std::string("image"));
  block["url"] = dsh::Json(std::string("data:image/png;base64,AAAA"));
  return block;
}
const dsh::ToolResultPruneConfig kDefault{};
}  // namespace

RUN_TEST(CodePointLengthCountsCodePoints) {
  // ASCII 1、中文 1（3 字节）、emoji 1（4 字节，UTF-16 里是 2 码元）。
  EXPECT_EQ(dsh::CodePointLength("abc"), static_cast<std::size_t>(3));
  EXPECT_EQ(dsh::CodePointLength("\u4e2d\u6587"), static_cast<std::size_t>(2));
  EXPECT_EQ(dsh::CodePointLength("\U0001F600"), static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::CodePointLength(std::string()), static_cast<std::size_t>(0));
}

RUN_TEST(AtThresholdIsNotPruned) {
  // 恰好 8192 码点 -> 不剪（原版 totalChars <= threshold 时返回 null）。
  const std::string exactly(8192, 'x');
  dsh::JsonArray out;
  dsh::JsonArray blocks;
  blocks.push_back(TextBlock(exactly));
  EXPECT_TRUE(!dsh::PruneToolResultContent(blocks, kDefault, &out));
  // 8193 -> 剪，且保留头 4096 + marker + 尾 1024。
  const std::string over(8193, 'x');
  dsh::JsonArray blocks2;
  blocks2.push_back(TextBlock(over));
  dsh::ToolResultPruneStats stats;
  EXPECT_TRUE(dsh::PruneToolResultContent(blocks2, kDefault, &out, &stats));
  EXPECT_EQ(stats.chars_before, static_cast<std::size_t>(8193));
  EXPECT_EQ(stats.chars_after,
            static_cast<std::size_t>(4096 + std::string(dsh::kToolResultPruneMarker).size()
                                     - 0 + 1024));
  EXPECT_EQ(stats.chars_after, dsh::MeasureToolResultChars(out));
}

RUN_TEST(PrunedTextKeepsHeadAndTail) {
  std::string text;
  text.append(4096, 'A');   // 头段
  text.append(4096, 'M');   // 中段（被移除）
  text.append(1024, 'Z');   // 尾段
  dsh::JsonArray blocks;
  blocks.push_back(TextBlock(text));
  dsh::JsonArray out;
  dsh::ToolResultPruneStats stats;
  EXPECT_TRUE(dsh::PruneToolResultContent(blocks, kDefault, &out, &stats));
  EXPECT_EQ(out.size(), static_cast<std::size_t>(1));
  const std::string pruned = out[0].get_string("text");
  EXPECT_EQ(pruned.substr(0, 4096), std::string(4096, 'A'));
  EXPECT_TRUE(pruned.find(dsh::kToolResultPruneMarker) != std::string::npos);
  EXPECT_EQ(pruned.substr(pruned.size() - 1024), std::string(1024, 'Z'));
  EXPECT_TRUE(pruned.find('M') == std::string::npos);
}

RUN_TEST(MarkerIsInsertedOnceAndNonTextBlocksPreserved) {
  // 两个文本块 + 中间一张图：头/尾预算跨块切，marker 只在第一个相交块出现。
  std::string a; a.append(4096, 'A'); a.append(3000, 'B');
  std::string c; c.append(1096, 'C'); c.append(1024, 'D');
  dsh::JsonArray blocks;
  blocks.push_back(TextBlock(a));
  blocks.push_back(ImageBlock());
  blocks.push_back(TextBlock(c));
  dsh::JsonArray out;
  EXPECT_TRUE(dsh::PruneToolResultContent(blocks, kDefault, &out));
  int markers = 0;
  int images = 0;
  for (const dsh::Json& b : out) {
    const std::string type = b.get_string("type");
    if (type == "image") { images++; continue; }
    const std::string txt = b.get_string("text");
    size_t at = txt.find(dsh::kToolResultPruneMarker);
    if (at != std::string::npos) markers++;
  }
  EXPECT_EQ(markers, 1);
  EXPECT_EQ(images, 1);
}

RUN_TEST(NonTextBlocksCostZeroChars) {
  // 只有图片、没有文本：码点为 0，不剪。
  dsh::JsonArray blocks;
  blocks.push_back(ImageBlock());
  dsh::JsonArray out;
  EXPECT_TRUE(!dsh::PruneToolResultContent(blocks, kDefault, &out));
  EXPECT_EQ(dsh::MeasureToolResultChars(blocks), static_cast<std::size_t>(0));
}
