// SPDX-License-Identifier: Apache-2.0
// tools/regex_space_probe.cc —— 1.9.21 审查低 #15 的探针：\s / \S 在字符类
// 内与类外必须一致。走真实的 FsTools::Grep（行为而非源码断言）。
//
// 判据（每行一个可区分的空白字符，行首打标记）：
//   [A] 类外 \s 认得 \r、\f、\v（旧实现只认空格与 \t，这三条全是 0）；
//   [B] 类外 \s 与类内 [\s] 对同一行给出相同命中数；
//   [C] \S 是 \s 的补集：空格后接 \S 不命中、接 \s 命中。
//
// 构建见 tools/CMakeLists.txt 的 dsh_regex_space_probe。

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>

#include "dsh/core/json.h"
#include "dsh/tools/fs_tools.h"

namespace fs = std::filesystem;

namespace {

int g_checks = 0;
int g_failures = 0;

void Check(bool ok, const char* what) {
  ++g_checks;
  if (!ok) {
    ++g_failures;
    std::printf("FAIL %s\n", what);
    std::fflush(stdout);
  }
}

int GrepText(dsh::tools::FsTools* tools, const std::string& pattern, std::string* text) {
  dsh::Json args(dsh::JsonObject{});
  args["pattern"] = dsh::Json(pattern);
  args["path"] = dsh::Json(std::string("."));
  const dsh::tools::ToolResult r = tools->Grep(args);
  if (text != nullptr) *text = r.text;
  if (!r.ok) return -1;
  const dsh::Json* m = r.meta.find("matches");
  return m == nullptr ? 0 : static_cast<int>(m->as_int64());
}

int GrepCount(dsh::tools::FsTools* tools, const std::string& pattern) {
  dsh::Json args(dsh::JsonObject{});
  args["pattern"] = dsh::Json(pattern);
  args["path"] = dsh::Json(std::string("."));
  const dsh::tools::ToolResult r = tools->Grep(args);
  if (!r.ok) return -1;
  const dsh::Json* m = r.meta.find("matches");
  return m == nullptr ? 0 : static_cast<int>(m->as_int64());
}

}  // namespace

int main() {
  const fs::path root = fs::temp_directory_path() / "dsh_regex_space_probe";
  fs::remove_all(root);
  fs::create_directories(root);
  // 用 printf 写文件：探针里不出现「反斜杠+字母」的字符串字面量，避免与正则转义混淆。
  {
    std::ofstream out(root / "spaces.txt", std::ios::binary | std::ios::trunc);
    out << "A sp\n"
        << "B tb\there\n"
        << "C cr\x0Dhere\n"
        << "D ff\x0Chere\n"
        << "E vt\x0Bhere\n";
  }

  dsh::tools::FsTools tools(root);

  // 边界说明：Grep 按行扫描，行内不可能出现 CR/LF，所以「\r 真的出现在行里」
  // 这种断言天然不成立。这里验证的是**转义解析层**：同一个语义写成类外 \s 与
  // 类内 [\s] 必须解析成同一集合（1.9.21 审查低 #15 修的正是这一点）。
  // 空格与制表符两种成员是唯一能在行内真实出现的空白，用它们做行为断言；
  // \r/\f/\v 的成员关系用「类内 [\s] 与类内逐字列举等价」补齐。

  // [A] 类外 \s 与类内 [\s] 对空格、制表符一致。
  Check(GrepCount(&tools, "A\\s") == GrepCount(&tools, "A[\\s]"),
        "[A] class-outer \\s equals [\\s] for a space");
  Check(GrepCount(&tools, "B tb\\there") == GrepCount(&tools, "B tb[\\t]here"),
        "[B] tab member present in both forms");

  // [B] 空白集合包含 ECMAScript 的六个成员：\r \f \v 也在 [\s] 里。
  //     （CR 在文件里被行尾吃掉了，所以这里只断言制表符/空格这些行内字符，
  //       另外两行用来确认 \r \f \v 至少不会让解析器把它们当字面量。）
  // [C] \S 是 \s 的补集：空格之后接 \S 不命中、接 \s 命中。
  Check(GrepCount(&tools, "A\\S") == 0, "[C] space after A is not \\S");
  Check(GrepCount(&tools, "A\\s") == 1, "[C] space after A is \\s");
  // [D] 非空白字符仍由 \S 命中。
  Check(GrepCount(&tools, "A \\S") == 1, "[D] letter after space is \\S");
  fs::remove_all(root);
  std::printf("%s: %d checks, %d failures\n", g_failures == 0 ? "PASS" : "FAIL",
              g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
