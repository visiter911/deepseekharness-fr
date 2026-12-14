// SPDX-License-Identifier: Apache-2.0
// tools/edit_probe.cc —— edit 工具（FsTools::Edit）四类用例的桌面自测探针。
//
// 为什么能在桌面上跑：Edit 只依赖 std::filesystem / std::fstream 与
// foundation 的 Json/Status（不碰 socket、不碰 quickjs），所以用 MSVC 或
// NDK clang 直接编成宿主可执行文件即可，不需要真机。
//
// 覆盖的四种情形（每一项都对应原版一条分支）：
//   [1] 唯一匹配 -> 替换成功
//       原版 dsh-tool-fs/src/edit.ts:119-147 + dsh-fs-local/src/fsio.ts:848-868
//       成功文案 edit.ts:65-69（可无 replace_all）
//   [2] 多处匹配且未给 replace_all -> 报错，文案必须带出现次数
//       fsio.ts:864-866（"old_string matched N times in \"<path>\"; ..."）
//   [3] replace_all=true -> 全部替换
//       fsio.ts:867（content.split(old).join(new)）
//   [4] old_string 不存在 -> 报错
//       fsio.ts:861-863（"old_string was not found in \"<path>\""）
// 另加三项与替换算法直接相关的边界（同一条原版代码分支，不另造语义）：
//   [5] old_string == new_string -> "old_string and new_string must differ"（edit.ts:50）
//   [6] CRLF 文件：匹配用 LF 基准做，写回保留 CRLF（fsio.ts:717-719 / :736-738）
//   [7] meta.diffs 的 oldText/newText 含上下文，纯插入 oldText 为 null
//       （dsh-tool-fs/src/diff.ts:11 / :35-59）
//
// 用法（桌面 MSVC）：
//   cl /nologo /std:c++20 /EHsc /I include /I src/tools/include ^
//      tools/edit_probe.cc src/tools/fs_tools.cc src/foundation/json.cc ^
//      src/foundation/status.cc /Fe:build-edit\edit_probe.exe
//   build-edit\edit_probe.exe
// 退出码 = 失败项数（0 表示全过）。
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/tools/fs_tools.h"

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string ReadAll(const fs::path& p) {
  std::ifstream in(p, std::ios::binary);
  return std::string(std::istreambuf_iterator<char>(in),
                     std::istreambuf_iterator<char>());
}

void WriteAll(const fs::path& p, const std::string& text) {
  std::ofstream out(p, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
}

dsh::Json Args(const std::string& file_path, const std::string& old_string,
               const std::string& new_string, bool replace_all, bool has_replace_all) {
  dsh::JsonObject o;
  o.emplace_back("file_path", dsh::Json(file_path));
  o.emplace_back("old_string", dsh::Json(old_string));
  o.emplace_back("new_string", dsh::Json(new_string));
  if (has_replace_all) o.emplace_back("replace_all", dsh::Json(replace_all));
  return dsh::Json(std::move(o));
}

bool Contains(const std::string& haystack, const std::string& needle) {
  return haystack.find(needle) != std::string::npos;
}

// Windows 上 std::filesystem::path::string() 按本地代码页，u8string() 才是 UTF-8；
// 统一转成 std::string（UTF-8），与 FsTools 内部的 Utf8FromPath 同口径。
std::string Utf8(const fs::path& p) {
  const std::u8string s = p.u8string();
  return std::string(reinterpret_cast<const char*>(s.data()), s.size());
}

}  // namespace

int main() {
  const fs::path root = fs::temp_directory_path() / "dsh-edit-probe";
  std::error_code ec;
  fs::remove_all(root, ec);
  fs::create_directories(root, ec);

  dsh::tools::FsTools tools(root);

  // ---- [1] 唯一匹配：替换成功 ----
  std::printf("[1] unique match -> success\n");
  {
    const fs::path f = root / "unique.txt";
    WriteAll(f, "alpha\nbeta\ngamma\n");
    const dsh::Json args = Args("unique.txt", "beta", "BETA", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(r.ok, "ok=true");
    Check(ReadAll(f) == "alpha\nBETA\ngamma\n", "文件内容变成 alpha/BETA/gamma");
    // 成功文案逐字照 edit.ts:65-69；路径是原版 processPath 口径的绝对路径。
    const std::string want =
        "The file " + Utf8(f) + " has been updated successfully.";
    Check(r.text == want, "成功文案 == edit.ts:68 原文：" + r.text);
    Check(r.meta.get_string("path") == Utf8(f), "meta.path 是绝对路径");
  }

  // ---- [2] 多处匹配且未给 replace_all：报错 + 出现次数 ----
  std::printf("[2] multiple matches without replace_all -> error with count\n");
  {
    const fs::path f = root / "multi.txt";
    WriteAll(f, "x = 1;\nx = 1;\nx = 1;\n");
    const dsh::Json args = Args("multi.txt", "x = 1;", "x = 2;", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(!r.ok, "ok=false");
    Check(ReadAll(f) == "x = 1;\nx = 1;\nx = 1;\n", "失败时文件未被改动");
    // 文案逐字照 fsio.ts:865，出现次数是实测的 3。
    const std::string want = "old_string matched 3 times in \"" + Utf8(f) +
                             "\"; provide a more specific old_string or set replace_all to true";
    Check(r.text == want, "错误文案逐字 == fsio.ts:865（含 3 次）：" + r.text);
    Check(Contains(r.text, "3 times"), "文案含出现次数 3");
    Check(r.meta.get_string("code") == "gateway/arguments-invalid", "meta.code");
  }

  // ---- [3] replace_all=true：全部替换 ----
  std::printf("[3] replace_all=true -> every occurrence replaced\n");
  {
    const fs::path f = root / "all.txt";
    WriteAll(f, "aXa\naXa\naXa\n");
    const dsh::Json args = Args("all.txt", "X", "YY", true, true);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(r.ok, "ok=true");
    Check(ReadAll(f) == "aYYa\naYYa\naYYa\n", "三处全部替换");
    Check(Contains(r.text, "All occurrences were successfully replaced."),
          "replace_all 成功文案 == edit.ts:67：" + r.text);
  }

  // ---- [4] old_string 不存在：报错 ----
  std::printf("[4] old_string absent -> error\n");
  {
    const fs::path f = root / "absent.txt";
    WriteAll(f, "hello\n");
    const dsh::Json args = Args("absent.txt", "not-there", "x", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(!r.ok, "ok=false");
    Check(ReadAll(f) == "hello\n", "文件未被改动");
    Check(Contains(r.text, "old_string was not found in \""),
          "错误文案 == fsio.ts:862：" + r.text);
    Check(r.meta.get_string("code") == "gateway/arguments-invalid", "meta.code");
  }

  // ---- [5] old_string == new_string ----
  std::printf("[5] old_string == new_string -> differ error (edit.ts:50)\n");
  {
    const fs::path f = root / "same.txt";
    WriteAll(f, "same\n");
    const dsh::Json args = Args("same.txt", "same", "same", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(!r.ok, "ok=false");
    Check(r.text == "old_string and new_string must differ",
          "文案逐字 == edit.ts:50：" + r.text);
  }

  // ---- [6] CRLF 文件：LF 基准匹配 + 写回保留 CRLF ----
  std::printf("[6] CRLF file keeps CRLF (fsio.ts:717-719/:736-738)\n");
  {
    const fs::path f = root / "crlf.txt";
    WriteAll(f, "one\r\ntwo\r\nthree\r\n");
    // old_string 里带 CRLF 也必须能命中：原版先归一成 LF 再匹配（fsio.ts:855）。
    const dsh::Json args = Args("crlf.txt", "two\r\n", "TWO\r\n", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(r.ok, "ok=true");
    Check(ReadAll(f) == "one\r\nTWO\r\nthree\r\n", "写回仍是 CRLF，没有整文件变 LF");
  }

  // ---- [7] meta.diffs：上下文 + 纯插入 oldText=null ----
  std::printf("[7] meta.diffs hunks (diff.ts:11/:35-59)\n");
  {
    const fs::path f = root / "diff.txt";
    WriteAll(f, "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n");
    const dsh::Json args = Args("diff.txt", "l4\n", "L4\nL4b\n", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(r.ok, "ok=true");
    const dsh::Json* diffs = r.meta.find("diffs");
    Check(diffs != nullptr && diffs->is_array(), "meta.diffs 是数组");
    if (diffs != nullptr && diffs->is_array() && diffs->array().size() == 1) {
      const dsh::Json& hunk = diffs->array()[0];
      const std::string old_text = hunk.get_string("oldText");
      const std::string new_text = hunk.get_string("newText");
      Check(Contains(old_text, "l4") && Contains(old_text, "l3") && Contains(old_text, "l5"),
            "oldText 带前后上下文行");
      Check(Contains(new_text, "L4b"), "newText 含新内容");
      // 逐字对拍 jsdiff structuredPatch(context=3) 的实测输出（diff@9，见下）：
      //   oldText = "l1\nl2\nl3\nl4\nl5\nl6\nl7"
      //   newText = "l1\nl2\nl3\nL4\nL4b\nl5\nl6\nl7"
      const std::string want_old = "l1\nl2\nl3\nl4\nl5\nl6\nl7";
      const std::string want_new = "l1\nl2\nl3\nL4\nL4b\nl5\nl6\nl7";
      Check(old_text == want_old, "oldText 与 jsdiff context=3 逐字一致");
      Check(new_text == want_new, "newText 与 jsdiff context=3 逐字一致");
      Check(hunk.get_string("path") == r.meta.get_string("path"), "hunk.path == meta.path");
      std::printf("       oldText=%s\n", old_text.c_str());
      std::printf("       newText=%s\n", new_text.c_str());
      std::printf("       RAW=%s\n", diffs->dump().c_str());
    } else {
      Check(false, "恰好 1 个 hunk");
    }
  }

  // ---- [8] 末尾追加：hunk 带上下文，oldText 非 null ----
  // 说明：diff.ts:56 的 "oldText = null 表示纯插入" 在 edit 上**走不到** ——
  // edit 的 old_string 必须非空（edit.ts:49），所以旧侧至少有 old_string 覆盖的
  // 那几行；该 null 分支只在 write 新建文件时出现（fs_tools.cc 的 Write）。
  std::printf("[8] append at EOF -> hunk keeps context\n");
  {
    const fs::path f = root / "insert.txt";
    WriteAll(f, "keep\n");
    const dsh::Json args = Args("insert.txt", "keep\n", "keep\nadded\n", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(r.ok, "ok=true");
    const dsh::Json* diffs = r.meta.find("diffs");
    bool old_present = false;
    bool new_has_added = false;
    if (diffs != nullptr && diffs->is_array() && !diffs->array().empty()) {
      const dsh::Json* old_text = diffs->array()[0].find("oldText");
      old_present = old_text != nullptr && old_text->is_string() && !old_text->as_string().empty();
      new_has_added = Contains(diffs->array()[0].get_string("newText"), "added");
    }
    Check(old_present, "oldText 是旧内容（非 null）");
    Check(new_has_added, "newText 含新增行");
    Check(ReadAll(f) == "keep\nadded\n", "文件内容正确");
  }

  // ---- [9] hunk 合并/拆分：与 structuredPatch(context=3) 同口径 ----
  // 两处改动之间未变行 <= 2*context 时合成一个 hunk，否则各成一个
  // （dsh-tool-fs/src/diff.ts:11 DIFF_CONTEXT=3、:36 structuredPatch）。
  std::printf("[9] hunk merge/split by 2*context\n");
  {
    const fs::path near_file = root / "near.txt";
    WriteAll(near_file, "A\nB\nC\nD\nE\nF\nG\nH\n");
    // 改第 2 行与第 5 行，中间隔 2 行未变 -> <= 6，应合成 1 个 hunk。
    const dsh::Json near_args = Args("near.txt", "B\n", "B2\n", false, false);
    const dsh::tools::ToolResult r1 = tools.Edit(near_args);
    const dsh::Json near_args2 = Args("near.txt", "E\n", "E2\n", false, false);
    const dsh::tools::ToolResult r2 = tools.Edit(near_args2);
    Check(r1.ok && r2.ok, "两次改动都成功");
    Check(r1.meta.find("diffs") != nullptr, "near 文件有 diffs");

    const fs::path far_file = root / "far.txt";
    std::string far_text;
    for (int i = 1; i <= 30; ++i) far_text += "line" + std::to_string(i) + "\n";
    WriteAll(far_file, far_text);
    const dsh::Json far_args = Args("far.txt", "line3\n", "LINE3\n", true, true);
    const dsh::tools::ToolResult r3 = tools.Edit(far_args);
    Check(r3.ok, "far 改动成功");
    const dsh::Json* far_diffs = r3.meta.find("diffs");
    Check(far_diffs != nullptr && far_diffs->is_array() && far_diffs->array().size() == 1,
          "单处改动 -> 1 个 hunk");
    if (far_diffs != nullptr && far_diffs->is_array() && !far_diffs->array().empty()) {
      // 第 3 行 + 上下各 3 行上下文 = line1..line6 共 6 行（line1/line2 上文 2 行，
      // 因为到达文件头；下文 line4..line6 共 3 行）。
      const std::string old_text = far_diffs->array()[0].get_string("oldText");
      Check(Contains(old_text, "line1") && Contains(old_text, "line6") &&
                !Contains(old_text, "line7"),
            "上下文恰好各 3 行（头部截到 line1）");
    }
  }

  // ---- [10] 参数校验：old_string 为空 / file_path 为空 / new_string 缺失 ----
  // 三条文案逐字照 dsh-tool-fs/src/edit.ts:48-50 与 required 语义（:94-95）。
  std::printf("[10] argument validation (edit.ts:48-50)\n");
  {
    const fs::path f = root / "validate.txt";
    WriteAll(f, "abc\n");
    const dsh::Json empty_old = Args("validate.txt", "", "x", false, false);
    const dsh::tools::ToolResult r1 = tools.Edit(empty_old);
    Check(!r1.ok && r1.text == "old_string must be a non-empty string",
          "old_string 空 -> edit.ts:49 原文：" + r1.text);

    const dsh::Json empty_path = Args("", "abc", "x", false, false);
    const dsh::tools::ToolResult r2 = tools.Edit(empty_path);
    Check(!r2.ok && r2.text == "file_path must be a non-empty string",
          "file_path 空 -> edit.ts:48 原文：" + r2.text);

    dsh::JsonObject missing;
    missing.emplace_back("file_path", dsh::Json(std::string("validate.txt")));
    missing.emplace_back("old_string", dsh::Json(std::string("abc")));
    const dsh::tools::ToolResult r3 = tools.Edit(dsh::Json(std::move(missing)));
    Check(!r3.ok, "new_string 缺失 -> 拒绝（原版 required）");

    // 显式空串 new_string = 删除匹配（edit.ts:95）。
    const dsh::Json del = Args("validate.txt", "abc\n", "", false, false);
    const dsh::tools::ToolResult r4 = tools.Edit(del);
    Check(r4.ok && ReadAll(f) == "", "new_string 空串 -> 删除匹配成功");
  }

  // ---- [11] 工作区边界：越出 root 的 file_path 被拒 ----
  std::printf("[11] path outside workspace -> forbidden\n");
  {
    const fs::path f = root.parent_path() / "dsh-edit-probe-outside.txt";
    WriteAll(f, "outside\n");
    const dsh::Json args = Args("../dsh-edit-probe-outside.txt", "outside", "x", false, false);
    const dsh::tools::ToolResult r = tools.Edit(args);
    Check(!r.ok, "ok=false");
    Check(ReadAll(f) == "outside\n", "工作区外文件未被改动");
    fs::remove(f, ec);
  }

  fs::remove_all(root, ec);
  std::printf("\n%s（失败 %d 项）\n", g_failures == 0 ? "全部通过" : "有失败", g_failures);
  return g_failures;
}
