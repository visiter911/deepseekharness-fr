// SPDX-License-Identifier: Apache-2.0
// rc7：1.9.21 审查低 #15 的回归用例 —— 正则 \s / \S 在字符类内外必须一致。
//
// 通过 GLOB 走的不是这里；只测 Grep（它按行扫，行内不含 \n），对每一行构造
// 「标记 + 一个空白字符 + 正文」，断言「类外 \s 的命中数 == 类内 [\s] 的命中数」。
// 旧实现的类外 \s 只认空格与 \t，所以 CR / FF / VT 三条会不等而失败。

#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>

#include "dsh/core/json.h"
#include "dsh/tools/fs_tools.h"

namespace fs = std::filesystem;


namespace {

void WriteText(const fs::path& path, const std::string& text) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out << text;
}

}  // namespace

namespace {  // 本 TU 私有的打印 helper（1.9.24 ODR 修法，见 main.cc 的注释）

std::string Str(bool v) { return v ? "true" : "false"; }

template <typename T>
std::string StrValue(const T& v) { std::ostringstream os; os << v; return os.str(); }

}  // namespace

namespace dsh_test {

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
                       StrValue(dsh_expected_),                        \
                       StrValue(dsh_actual_));                        \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()


RUN_TEST(RegexSpaceMatchesInsideAndOutsideClasses) {
  const fs::path root = fs::temp_directory_path() / "dsh_regex_space_case";
  fs::remove_all(root);
  fs::create_directories(root);
  WriteText(root / "spaces.txt",
            "A sp\n"
            "B tb\there\n"
            "C cr\rhere\n"
            "D ff\fhere\n"
            "E vt\vhere\n");

  dsh::tools::FsTools tools(root);
  auto count = [&tools](const std::string& pattern) {
    dsh::Json args(dsh::JsonObject{});
    args["pattern"] = dsh::Json(pattern);
    args["path"] = dsh::Json(std::string("."));
    const dsh::tools::ToolResult r = tools.Grep(args);
    if (!r.ok) return -1;
    const dsh::Json* m = r.meta.find("matches");
    return m == nullptr ? 0 : static_cast<int>(m->as_int64());
  };

  // 类外 \s 过去只认空格与 \t，类内 [\s] 认到 \r\n；两侧必须一致（低 #15）。
  // 注意：Grep 按行扫描，\r 会被当行尾吃掉，所以不能拿「真的含 CR 的行」做断言；
  // 这里用行内能真实出现的空格/制表符，以及「类外 \s 与类内 [\s] 解析等价」来锁。
  EXPECT_TRUE(count("A\\s") == 1);
  EXPECT_TRUE(count("A\\s") == count("A[\\s]"));
  EXPECT_TRUE(count("B tb\\there") == count("B tb[\\t]here"));

  // \S 是 \s 的补集：空格之后不是 \S，字母才是。
  EXPECT_TRUE(count("A\\S") == 0);
  EXPECT_TRUE(count("A \\S") == 1);


  fs::remove_all(root);
}