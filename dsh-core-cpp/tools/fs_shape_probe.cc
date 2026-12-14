// SPDX-License-Identifier: Apache-2.0
// tools/fs_shape_probe.cc —— task-53 验收探针：read / write 的形状对齐原版。
//
// 原版依据（逐条）：
//   * read 参数名 file_path                dsh-tool-fs/src/read.ts:81
//   * read 窗口/字节预算/信封              dsh-tool-fs/src/read-render.ts:11-170
//   * read output schema + presentationMeta dsh-tool-fs/src/read.ts:85-133
//   * write 参数名 file_path/content        dsh-tool-fs/src/write.ts:77-82
//   * write 信封 + operation/before/after   dsh-tool-fs/src/write.ts:36-43、:85-110
//   * diff hunk 算法                        dsh-tool-fs/src/diff.ts:35-59
//                                           + diff@9.0.0 libesm/patch/create.js:93-217
//
// 用法：fs_shape_probe <workspace_dir>。所有断言都打印 PASS/FAIL 与实测值。
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/tools/fs_tools.h"

namespace {

int g_failures = 0;

void Check(bool condition, const std::string& what) {
  std::printf("%s %s\n", condition ? "PASS" : "FAIL", what.c_str());
  if (!condition) ++g_failures;
}

std::string ReadBack(const std::filesystem::path& p) {
  std::ifstream in(p, std::ios::binary);
  return std::string(std::istreambuf_iterator<char>(in),
                     std::istreambuf_iterator<char>());
}

void WriteText(const std::filesystem::path& p, const std::string& text) {
  std::filesystem::create_directories(p.parent_path());
  std::ofstream out(p, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
}

dsh::Json Args(const std::string& json) {
  dsh::Json out;
  const dsh::Status status = dsh::Json::Parse(json, &out);
  if (!status.ok()) std::printf("ARGS PARSE FAILED %s\n", status.message().c_str());
  return out;
}

// 统计某个子串出现次数（用来断言「信封出现一次」）。
int CountOf(const std::string& haystack, const std::string& needle) {
  if (needle.empty()) return 0;
  int count = 0;
  std::size_t at = 0;
  while ((at = haystack.find(needle, at)) != std::string::npos) {
    ++count;
    at += needle.size();
  }
  return count;
}

// hunk 随机对拍的期望值：由原版 diff@9.0.0 生成（脚本 _diff_random_cases.cjs）。
struct ExpectHunk {
  bool old_is_null;
  std::string old_text;
  std::string new_text;
};
struct RandomCase {
  std::string before;
  std::string after;
  std::vector<ExpectHunk> hunks;
};
// 生成文件里的路径由构建脚本用 -I 指到 build 目录（不落进源码树）。
#include "fs_diff_random_cases.inc"

}  // namespace

int main(int argc, char** argv) {
  if (argc < 2) {
    std::printf("usage: fs_shape_probe <workspace_dir>\n");
    return 2;
  }
  const std::filesystem::path root(argv[1]);
  std::error_code ec;
  std::filesystem::remove_all(root, ec);
  std::filesystem::create_directories(root, ec);

  dsh::tools::FsTools tools(root);

  // --dump <dir>：把 read 的模型可见正文原样落盘，供与原版 JS 实现逐字节比对
  // （脚本 _read_expected.cjs / _compare_read.cjs）。
  if (argc >= 3 && std::string(argv[2]) == "--dump") {
    const std::filesystem::path dump = root / "dump";
    std::filesystem::create_directories(dump, ec);
    struct DumpCase {
      const char* file;
      const char* body;
    };
    std::string big;
    for (int i = 0; i < 3000; ++i) {
      char line[64];
      std::snprintf(line, sizeof(line), "line-%04d-012345678901234567890123456", i);
      big += line;
      big += "\n";
    }
    std::string ten;
    for (const char* one : {"a", "b", "c", "d", "e", "f", "g", "h", "i", "j"}) {
      ten += one;
      ten += "\n";
    }
    for (const DumpCase& one : {DumpCase{"hello.txt", "a\nb\nc\n"},
                                DumpCase{"empty.txt", ""},
                                DumpCase{"ten.txt", ten.c_str()},
                                DumpCase{"crlf.txt", "a\r\nb\r\nc\r\n"}}) {
      WriteText(root / one.file, one.body);
      const std::string args_json =
          std::string("{\"file_path\":\"") + one.file + "\"}";
      const auto read = tools.Read(Args(args_json));
      std::ofstream out(dump / (std::string(one.file) + std::string(".text")),
                        std::ios::binary | std::ios::trunc);
      out.write(read.text.data(), static_cast<std::streamsize>(read.text.size()));
      std::printf("DUMP %s ok=%d totalLines=%lld rows=%zu\n", one.file,
                  read.ok ? 1 : 0,
                  static_cast<long long>(read.meta.get_int64("totalLines", -1)),
                  read.meta.find("lines") != nullptr &&
                          read.meta.find("lines")->is_array()
                      ? read.meta.find("lines")->array().size()
                      : 0);
    }
    WriteText(root / "big.txt", big);
    const auto big_read = tools.Read(Args(R"({"file_path":"big.txt"})"));
    std::ofstream big_out(dump / "big.txt.text", std::ios::binary | std::ios::trunc);
    big_out.write(big_read.text.data(), static_cast<std::streamsize>(big_read.text.size()));
    std::printf("DUMP big.txt ok=%d totalLines=%lld rows=%zu\n", big_read.ok ? 1 : 0,
                static_cast<long long>(big_read.meta.get_int64("totalLines", -1)),
                big_read.meta.find("lines") != nullptr &&
                        big_read.meta.find("lines")->is_array()
                    ? big_read.meta.find("lines")->array().size()
                    : 0);
    // offset / limit 用例
    const auto win = tools.Read(Args(R"({"file_path":"ten.txt","offset":10,"limit":2})"));
    std::ofstream win_out(dump / "ten.txt.offset10.text", std::ios::binary | std::ios::trunc);
    win_out.write(win.text.data(), static_cast<std::streamsize>(win.text.size()));
    std::printf("DUMP ten.txt offset=10 limit=2 ok=%d rows=%zu\n", win.ok ? 1 : 0,
                win.meta.find("lines") != nullptr && win.meta.find("lines")->is_array()
                    ? win.meta.find("lines")->array().size()
                    : 0);
    return 0;
  }

  // ======================================================================
  // 1) 参数名兼容：file_path（原版）与 path（历史）都走通，取值等价
  // ======================================================================
  std::printf("\n== 1 参数名 ==\n");
  WriteText(root / "hello.txt", "a\nb\nc\n");
  {
    const dsh::Json by_new = Args(R"({"file_path":"hello.txt"})");
    const dsh::Json by_old = Args(R"({"path":"hello.txt"})");
    const auto r_new = tools.Read(by_new);
    const auto r_old = tools.Read(by_old);
    Check(r_new.ok, "read(file_path=hello.txt) ok");
    Check(r_old.ok, "read(path=hello.txt) ok（历史参数仍可用）");
    Check(r_new.text == r_old.text, "两种参数名输出逐字节相同");
    // 信封：<path>/<type>/<content> 三行头 + 结尾 </content>
    Check(r_new.text.find("<path>") == 0, "信封以 <path> 开头");
    Check(r_new.text.find("\n<type>file</type>\n") != std::string::npos,
          "信封含 <type>file</type>");
    Check(r_new.text.find("\n<content>\n") != std::string::npos, "信封含 <content>");
    Check(r_new.text.size() > 11 &&
              r_new.text.compare(r_new.text.size() - 11, 11, "\n</content>") == 0,
          "信封以换行+</content> 结尾");
    // footer：整文件读完 -> End of file - total 3 lines（read-render.ts:160）
    Check(r_new.text.find("(End of file - total 3 lines)") != std::string::npos,
          "footer 是 End of file - total 3 lines");
    // 行号行是 "1: a\n2: b\n3: c"（read-render.ts:163）
    Check(r_new.text.find("\n1: a\n2: b\n3: c\n\n(End of file") != std::string::npos,
          "行号正文为 1: a / 2: b / 3: c");
    // presentationMeta：lines 是对象数组带正文（read-render.ts:192-203）
    const dsh::Json* meta_lines = r_new.meta.find("lines");
    Check(meta_lines != nullptr && meta_lines->is_array() && meta_lines->array().size() == 3,
          "meta.lines 是 3 条结构化行");
    if (meta_lines != nullptr && meta_lines->is_array() && !meta_lines->array().empty()) {
      const dsh::Json& first = meta_lines->array()[0];
      Check(first.get_int64("number", -1) == 1 && first.get_string("text") == "a",
            "meta.lines[0] = {number:1, text:\"a\"}");
    }
    Check(r_new.meta.get_int64("totalLines", -1) == 3, "meta.totalLines = 3");
    Check(r_new.meta.get_int64("offset", -1) == 1, "meta.offset = 1");
    // 原版 dsh-util-code-language/src/index.ts:30-92 的扩展名表里没有 txt，
    // 所以 .txt 不给 lang（read.ts:131 的 spread 会省掉这个键）。
    Check(r_new.meta.find("lang") == nullptr, "meta.lang：.txt 不在原版表里 -> 不写 lang 键");
  }
  {
    // lang 表：.ps1 -> ps1、.tsx -> tsx、.h -> c、.tfvars -> tfvars
    WriteText(root / "a.PS1", "x\n");
    WriteText(root / "a.tsx", "x\n");
    WriteText(root / "a.h", "x\n");
    WriteText(root / "a.tfvars", "x\n");
    WriteText(root / "a.unknown", "x\n");
    Check(tools.Read(Args(R"({"file_path":"a.PS1"})")).meta.get_string("lang") == "ps1",
          "lang: a.PS1 -> ps1（大小写不敏感，原版 :214）");
    Check(tools.Read(Args(R"({"file_path":"a.tsx"})")).meta.get_string("lang") == "tsx",
          "lang: a.tsx -> tsx（READ_LANG_BY_EXTENSION 覆盖，原版 :118）");
    Check(tools.Read(Args(R"({"file_path":"a.h"})")).meta.get_string("lang") == "c",
          "lang: a.h -> c（原版 :42）");
    Check(tools.Read(Args(R"({"file_path":"a.tfvars"})")).meta.get_string("lang") == "tfvars",
          "lang: a.tfvars -> tfvars（原版 :119）");
    Check(tools.Read(Args(R"({"file_path":"a.unknown"})")).meta.find("lang") == nullptr,
          "lang: 未知后缀不写 lang 键（原版 undefined）");
  }

  // ======================================================================
  // 2) limit 语义：默认 2000，超 2000 报错（read.ts:59）
  // ======================================================================
  std::printf("\n== 2 limit 语义 ==\n");
  {
    const auto huge = tools.Read(Args(R"({"file_path":"hello.txt","limit":2001})"));
    Check(!huge.ok, "limit=2001 被拒（原版 limit 上限 2000）");
    Check(huge.text.find("limit must be less than or equal to 2000") != std::string::npos,
          "报错文案 = limit must be less than or equal to 2000");
    const auto zero = tools.Read(Args(R"({"file_path":"hello.txt","offset":0})"));
    Check(!zero.ok && zero.text.find("offset must be a positive integer") != std::string::npos,
          "offset=0 -> offset must be a positive integer");
  }

  // ======================================================================
  // 3) offset 越界 -> FS_NOT_FOUND（read-render.ts:95-100）
  // ======================================================================
  std::printf("\n== 3 offset 越界 ==\n");
  {
    const auto over = tools.Read(Args(R"({"file_path":"hello.txt","offset":99})"));
    Check(!over.ok, "offset=99 越界 -> 失败");
    // 原版错误文案里的 displayPath 是**绝对路径**（fs-local/src/fsio.ts:162-168）
    const std::string abs_hello = (root / "hello.txt").string();
    Check(over.text == "offset 99 is out of range for \"" + abs_hello + "\" (3 lines)",
          "越界文案逐字对齐原版（FS_NOT_FOUND，绝对路径）");
    std::printf("     text=\"%s\"\n", over.text.c_str());
    // 空文件 + offset=1 不算越界（read-render.ts:96 的例外）
    WriteText(root / "empty.txt", "");
    const auto empty = tools.Read(Args(R"({"file_path":"empty.txt"})"));
    Check(empty.ok, "空文件 offset=1 可读（原版例外条款）");
    Check(empty.text.find("(End of file - total 0 lines)") != std::string::npos,
          "空文件 footer = End of file - total 0 lines");
  }

  // ======================================================================
  // 4) 50 KiB 字节预算（read-render.ts:14、:73-89）
  // ======================================================================
  std::printf("\n== 4 50 KiB 窗口预算 ==\n");
  {
    // 准备 3000 行、每行 40 字节：总量约 123 KB，必然触发 50 KiB 上限。
    std::string big;
    for (int i = 0; i < 3000; ++i) {
      char line[48];
      std::snprintf(line, sizeof(line), "line-%04d-012345678901234567890123456", i);
      big += line;
      big += "\n";
    }
    WriteText(root / "big.txt", big);
    const auto capped = tools.Read(Args(R"({"file_path":"big.txt"})"));
    Check(capped.ok, "读 123KB 文件成功（不是 64 MiB 整读后全给模型）");
    // 已收行的字节数（含非首行的 1 字节换行）必须 <= 50 KiB
    const std::size_t body_begin = capped.text.find("<content>\n");
    const std::size_t footer_begin = capped.text.find("\n\n(Output capped.");
    Check(body_begin != std::string::npos && footer_begin != std::string::npos,
          "窗口输出带 (Output capped. ...) footer");
    if (body_begin != std::string::npos && footer_begin != std::string::npos) {
      const std::string body = capped.text.substr(body_begin + 10, footer_begin - body_begin - 10);
      // body 里每行是 "<number>: <text>"，按原版口径「选中行文本 + 非首行换行」
      // 统计字节数（不含行号前缀，原版 lineByteSize 只算行文本）。
      std::size_t bytes = 0;
      std::size_t pos = 0;
      int rows = 0;
      while (pos < body.size()) {
        const std::size_t nl = body.find('\n', pos);
        const std::string row = body.substr(pos, (nl == std::string::npos ? body.size() : nl) - pos);
        const std::size_t sep = row.find(": ");
        const std::string text = sep == std::string::npos ? row : row.substr(sep + 2);
        bytes += text.size() + (rows > 0 ? 1 : 0);
        ++rows;
        if (nl == std::string::npos) break;
        pos = nl + 1;
      }
      std::printf("     窗口 %d 行，选中行文本 %zu 字节（上限 51200）\n", rows, bytes);
      Check(bytes <= 50 * 1024, "选中行文本字节数 <= 50 KiB");
      Check(bytes + 41 > 50 * 1024, "恰好逼近上限（再加一行就会超）—— 预算真的在生效");
      const dsh::Json* lines = capped.meta.find("lines");
      Check(lines != nullptr && lines->is_array() &&
                static_cast<int>(lines->array().size()) == rows,
            "meta.lines 条数与窗口行数一致");
    }
    // footer 里的续读提示使用 endLine+1（read-render.ts:156）
    Check(capped.text.find("Use offset=") != std::string::npos, "footer 给出续读 offset");
  }

  // ======================================================================
  // 5) 单行截断文案（read-render.ts:69-71）
  // ======================================================================
  std::printf("\n== 5 单行截断 ==\n");
  {
    std::string long_line(2005, 'x');
    WriteText(root / "long.txt", long_line + "\n");
    const auto read = tools.Read(Args(R"({"file_path":"long.txt"})"));
    Check(read.text.find("... (line truncated to 2000 chars)") != std::string::npos,
          "超长行带 ... (line truncated to 2000 chars)");
    Check(read.text.find("（本行已截断") == std::string::npos, "旧中文截断文案已移除");
  }

  // ======================================================================
  // 6) 二进制文件（fsio.ts:395-403，文案照 :400）
  // ======================================================================
  std::printf("\n== 6 二进制拒绝 ==\n");
  {
    WriteText(root / "bin.dat", std::string("ab\0cd", 5));
    const auto read = tools.Read(Args(R"({"file_path":"bin.dat"})"));
    Check(!read.ok, "含 NUL 的文件读失败");
    Check(read.text == "cannot read \"" + (root / "bin.dat").string() + "\": binary file",
          "二进制文案 = cannot read \"<绝对路径>\": binary file（fsio.ts:400）");
    std::printf("     text=\"%s\"\n", read.text.c_str());
  }

  // ======================================================================
  // 7) write：信封 + operation + 真实 before + hunk diffs
  // ======================================================================
  std::printf("\n== 7 write ==\n");
  {
    const auto created = tools.Write(Args(R"({"file_path":"sub/dir/new.txt","content":"x\ny\n"})"));
    Check(created.ok, "write 新建成功（自动建父目录）");
    const std::string abs_new = (root / "sub" / "dir" / "new.txt").string();
    Check(created.text == "<path>" + abs_new +
                              "</path>\n<type>file</type>\n<content>\nCreated file\n</content>",
          "新建信封 = <path>绝对路径</path>…Created file（write.ts:36-43）");
    Check(created.meta.get_string("operation") == "create", "meta.operation = create");
    Check(created.meta.find("before") != nullptr && created.meta.find("before")->is_null(),
          "新建时 meta.before = null");
    Check(created.meta.get_string("after") == "x\ny\n", "meta.after = 写入后文本");
    if (const dsh::Json* diffs = created.meta.find("diffs"); diffs != nullptr) {
      Check(diffs->is_array() && diffs->array().size() == 1,
            "新建的 diffs 只有 1 条（整文件）");
      Check(diffs->array()[0].find("oldText") != nullptr &&
                diffs->array()[0].find("oldText")->is_null(),
            "新建 hunk 的 oldText = null（diff.ts:56）");
    }
  }
  {
    // 覆盖写：before 必须真实、diffs 必须是 3 行上下文的 hunk（不是整文件）
    std::string before;
    for (int i = 1; i <= 20; ++i) before += "l" + std::to_string(i) + "\n";
    WriteText(root / "mod.txt", before);
    const std::string after = [&] {
      std::string s;
      for (int i = 1; i <= 20; ++i) s += (i == 10 ? std::string("CHANGED") : "l" + std::to_string(i)) + "\n";
      return s;
    }();
    std::string args_json = "{\"file_path\":\"mod.txt\",\"content\":";
    args_json += dsh::Json(after).dump();
    args_json += "}";
    const auto updated = tools.Write(Args(args_json));
    Check(updated.ok, "write 覆盖成功");
    Check(updated.text == "<path>" + (root / "mod.txt").string() +
                              "</path>\n<type>file</type>\n<content>\nUpdated file\n</content>",
          "覆盖信封 = …Updated file");
    Check(updated.meta.get_string("operation") == "update", "meta.operation = update");
    const dsh::Json* before_json = updated.meta.find("before");
    Check(before_json != nullptr && before_json->is_string() && before_json->as_string() == before,
          "meta.before = 覆盖前的真实全文（write.ts:141）");
    Check(ReadBack(root / "mod.txt") == after, "write 后 read 回来与写入内容一致");
    const dsh::Json* diffs = updated.meta.find("diffs");
    Check(diffs != nullptr && diffs->is_array() && diffs->array().size() == 1,
          "改动 1 行 -> 1 个 hunk");
    if (diffs != nullptr && diffs->is_array() && !diffs->array().empty()) {
      const dsh::Json& hunk = diffs->array()[0];
      const std::string old_text = hunk.find("oldText") && hunk.find("oldText")->is_string()
                                       ? hunk.find("oldText")->as_string()
                                       : std::string("<null>");
      const std::string new_text = hunk.get_string("newText");
      // 3 行上下文：l7..l9 + l10 + l11..l13
      Check(old_text == "l7\nl8\nl9\nl10\nl11\nl12\nl13",
            "hunk.oldText = 改动行 + 两侧各 3 行上下文");
      Check(new_text == "l7\nl8\nl9\nCHANGED\nl11\nl12\nl13",
            "hunk.newText = 上下文 + 新行");
      std::printf("     oldText=%s\n", dsh::Json(old_text).dump().c_str());
      std::printf("     newText=%s\n", dsh::Json(new_text).dump().c_str());
    }
  }
  {
    // 尾部插入：hunk 带旧侧上下文，所以 oldText 是字符串（原版 diff@9 实测）。
    // oldText 为 null 只发生在旧侧一行上下文都取不到时（diff.ts:56）。
    WriteText(root / "ins.txt", "a\nb\n");
    const auto inserted = tools.Write(Args(R"({"file_path":"ins.txt","content":"a\nb\nc\nd\n"})"));
    const dsh::Json* diffs = inserted.meta.find("diffs");
    Check(inserted.ok && diffs != nullptr && diffs->is_array() && diffs->array().size() == 1,
          "尾部插入 -> 1 个 hunk");
    if (diffs != nullptr && diffs->is_array() && !diffs->array().empty()) {
      const dsh::Json* old_text = diffs->array()[0].find("oldText");
      Check(old_text != nullptr && old_text->is_string() &&
                old_text->as_string() == "a\nb",
            "尾部插入 hunk 的 oldText = 旧侧上下文 a/b（与 diff@9 实测一致）");
      Check(diffs->array()[0].get_string("newText") == "a\nb\nc\nd",
            "尾部插入 hunk 的 newText = a/b/c/d（带上下文）");
    }
  }
  {
    // 覆盖成完全相同内容：原版 hunk 为空 -> 退回整文件一条（write.ts:146-150）
    WriteText(root / "same.txt", "same\n");
    const auto same = tools.Write(Args(R"({"file_path":"same.txt","content":"same\n"})"));
    const dsh::Json* diffs = same.meta.find("diffs");
    Check(same.ok, "内容不变的覆盖写成功");
    Check(diffs != nullptr && diffs->is_array() && diffs->array().size() == 1,
          "无改动时 diffs 退回整文件一条");
  }
  {
    // 参数校验：file_path 空白
    const auto blank = tools.Write(Args(R"({"file_path":"   ","content":"x"})"));
    Check(!blank.ok && blank.text == "file_path must be a non-empty string",
          "file_path 空白 -> file_path must be a non-empty string");
    const auto legacy = tools.Write(Args(R"({"path":"legacy.txt","content":"ok"})"));
    Check(legacy.ok && ReadBack(root / "legacy.txt") == "ok",
          "write 仍接受历史 path 参数");
  }

  // ======================================================================
  // 8) CRLF 覆盖写：diff 基准两侧统一 LF，不能读成「每行都改了」
  // ======================================================================
  std::printf("\n== 8 CRLF 基准 ==\n");
  {
    WriteText(root / "crlf.txt", "a\r\nb\r\nc\r\n");
    const auto updated = tools.Write(Args(R"({"file_path":"crlf.txt","content":"a\r\nB\r\nc\r\n"})"));
    const dsh::Json* diffs = updated.meta.find("diffs");
    Check(updated.ok && diffs != nullptr && diffs->is_array() && diffs->array().size() == 1,
          "CRLF 覆盖写只产生 1 个 hunk（不是整文件重写）");
    if (diffs != nullptr && diffs->is_array() && !diffs->array().empty()) {
      const dsh::Json* old_text = diffs->array()[0].find("oldText");
      Check(old_text != nullptr && old_text->is_string() &&
                old_text->as_string() == "a\nb\nc",
            "hunk.oldText 是 LF 归一化后的文本（fs-local/index.ts:242-245）");
    }
    Check(ReadBack(root / "crlf.txt") == "a\r\nB\r\nc\r\n",
          "落盘内容逐字节等于写入内容（write 不改行尾）");
  }

  // ======================================================================
  // 9) hunk 算法对拍：期望值由原版 diff@9.0.0 的 structuredPatch +
  //    dsh-tool-fs/src/diff.ts:35-59 的 computeHunkDiffs 实测生成
  //    （脚本 _diff_expected.cjs，见报告）。
  // ======================================================================
  std::printf("\n== 9 hunk 对拍（vs 原版 diff@9）==\n");
  {
    struct Case {
      const char* name;
      const char* before;
      const char* after;
      std::vector<std::pair<std::string, std::string>> expected;  // (oldText|null标记, newText)
    };
    const std::vector<Case> cases = {
        {"单行改动",
         "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\nl13\nl14\nl15\nl16\nl17\nl18\nl19\nl20\n",
         "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nCHANGED\nl11\nl12\nl13\nl14\nl15\nl16\nl17\nl18\nl19\nl20\n",
         {{"l7\nl8\nl9\nl10\nl11\nl12\nl13", "l7\nl8\nl9\nCHANGED\nl11\nl12\nl13"}}},
        {"尾部插入", "a\nb\n", "a\nb\nc\nd\n",
         {{"a\nb", "a\nb\nc\nd"}}},
        {"头部插入", "a\nb\n", "x\na\nb\n",
         {{"a\nb", "x\na\nb"}}},
        {"新建（before 空）", "", "x\ny\n",
         {{"<null>", "x\ny"}}},
        {"两处相隔", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n",
         "A\nb\nc\nd\ne\nf\ng\nh\ni\nJ\n",
         {{"a\nb\nc\nd", "A\nb\nc\nd"}, {"g\nh\ni\nj", "g\nh\ni\nJ"}}},
        {"无末尾换行", "a\nb", "a\nc",
         {{"a\nb", "a\nc"}}},
        {"含空行", "a\n\nb\n", "a\n\nB\n",
         {{"a\n\nb", "a\n\nB"}}},
    };
    for (const Case& one : cases) {
      std::string args_json = "{\"file_path\":\"hunk_case.txt\",\"content\":";
      args_json += dsh::Json(std::string(one.after)).dump();
      args_json += "}";
      WriteText(root / "hunk_case.txt", one.before);
      const auto written = tools.Write(Args(args_json));
      const dsh::Json* diffs = written.meta.find("diffs");
      const std::size_t got = (diffs != nullptr && diffs->is_array()) ? diffs->array().size() : 0;
      bool ok = written.ok && got == one.expected.size();
      std::string detail;
      if (!written.ok) detail += "  write failed: " + written.text;
      if (got != one.expected.size()) {
        detail += "  hunks got=" + std::to_string(got) + " want=" +
                  std::to_string(one.expected.size()) + " raw=" +
                  (diffs == nullptr ? std::string("<none>") : dsh::Json(*diffs).dump());
      }
      for (std::size_t i = 0; ok && i < one.expected.size(); ++i) {
        const dsh::Json& hunk = diffs->array()[i];
        const dsh::Json* old_text = hunk.find("oldText");
        const std::string got_old =
            (old_text == nullptr || old_text->is_null()) ? "<null>" : old_text->as_string();
        const std::string got_new = hunk.get_string("newText");
        if (got_old != one.expected[i].first || got_new != one.expected[i].second) {
          ok = false;
          detail = "  old: got=" + dsh::Json(got_old).dump() +
                   " want=" + dsh::Json(one.expected[i].first).dump() +
                   "  new: got=" + dsh::Json(got_new).dump() +
                   " want=" + dsh::Json(one.expected[i].second).dump();
        }
      }
      Check(ok, std::string("hunk 对拍：") + one.name + "（" +
                    std::to_string(one.expected.size()) + " 个 hunk）" + detail);
    }
  }

  // ======================================================================
  // 10) 随机对拍：40 组随机 before/after，期望值由原版 diff@9.0.0 的
  //     structuredPatch + dsh-tool-fs/src/diff.ts:35-59 生成
  //     （脚本 _diff_random_cases.cjs -> _diff_random_cases.inc）。
  // ======================================================================
  std::printf("\n== 10 随机 hunk 对拍（40 组）==\n");
  {
    std::size_t mismatched = 0;
    std::size_t total_hunks = 0;
    for (const RandomCase& one : kRandomCases) {
      std::string args_json = "{\"file_path\":\"random_case.txt\",\"content\":";
      args_json += dsh::Json(one.after).dump();
      args_json += "}";
      WriteText(root / "random_case.txt", one.before);
      const auto written = tools.Write(Args(args_json));
      const dsh::Json* diffs = written.meta.find("diffs");
      const std::size_t got = (diffs != nullptr && diffs->is_array()) ? diffs->array().size() : 0;
      bool ok = written.ok && got == one.hunks.size();
      std::string detail;
      for (std::size_t i = 0; ok && i < one.hunks.size(); ++i) {
        const dsh::Json& hunk = diffs->array()[i];
        const dsh::Json* old_text = hunk.find("oldText");
        const bool got_is_null = old_text == nullptr || old_text->is_null();
        const std::string got_old = got_is_null ? std::string() : old_text->as_string();
        const std::string got_new = hunk.get_string("newText");
        if (got_is_null != one.hunks[i].old_is_null ||
            got_old != one.hunks[i].old_text ||
            got_new != one.hunks[i].new_text) {
          ok = false;
          detail = "  hunk#" + std::to_string(i) + " oldNull got=" +
                   std::string(got_is_null ? "true" : "false") + " want=" +
                   std::string(one.hunks[i].old_is_null ? "true" : "false") +
                   " oldText got=" + dsh::Json(got_old).dump() + " want=" +
                   dsh::Json(one.hunks[i].old_text).dump() + " newText got=" +
                   dsh::Json(got_new).dump() + " want=" +
                   dsh::Json(one.hunks[i].new_text).dump();
        }
      }
      if (!ok) {
        ++mismatched;
        const std::string before_preview =
            one.before.size() > 120 ? one.before.substr(0, 120) + "..." : one.before;
        std::printf("     MISMATCH before=%s\n", dsh::Json(before_preview).dump().c_str());
        if (!detail.empty()) std::printf("     %s\n", detail.c_str());
        if (written.ok && got != one.hunks.size()) {
          std::printf("     hunks got=%zu want=%zu\n", got, one.hunks.size());
        }
      }
      total_hunks += one.hunks.size();
    }
    std::printf("     40 组用例共 %zu 个期望 hunk，%zu 组不一致\n", total_hunks, mismatched);
    Check(mismatched == 0, "全部 40 组随机用例 hunk 与原版 diff@9 逐字一致");
  }

  // ======================================================================
  // 11) 大文件：50 KiB 窗口预算在 12 MiB 文件上仍然只给窗口（不把整文件塞给模型）
  // ======================================================================
  std::printf("\n== 11 大文件窗口 ==\n");
  {
    std::string huge;
    huge.reserve(13u * 1024u * 1024u);
    for (int i = 0; huge.size() < 12u * 1024u * 1024u; ++i) {
      huge += "row-" + std::to_string(i) + "-abcdefghijklmnopqrstuvwxyz\n";
    }
    WriteText(root / "huge.txt", huge);
    const auto read = tools.Read(Args(R"({"file_path":"huge.txt"})"));
    Check(read.ok, "12 MiB 文件可读");
    std::printf("     模型可见正文 %zu 字节，文件 %zu 字节\n", read.text.size(), huge.size());
    // 预算口径照原版 read-render.ts:73-75 lineByteSize：只算**行文本**字节 + 非首行
    // 的 1 字节换行，**不含**行号前缀（"123456: "）。所以模型可见正文会略超 50 KiB，
    // 超出量恰好是各行行号前缀之和 —— 这是原版行为，不是本实现的偏差。
    std::size_t row_text_bytes = 0;
    std::size_t gutter_bytes = 0;
    const dsh::Json* meta_lines = read.meta.find("lines");
    if (meta_lines != nullptr && meta_lines->is_array()) {
      for (std::size_t i = 0; i < meta_lines->array().size(); ++i) {
        const dsh::Json& row = meta_lines->array()[i];
        row_text_bytes += row.get_string("text").size() + (i > 0 ? 1 : 0);
        const std::string number = std::to_string(row.get_int64("number", 0));
        gutter_bytes += number.size() + 2;  // "<number>: "
      }
    }
    std::printf("     行文本 %zu 字节（预算 51200）+ 行号前缀 %zu 字节\n",
                row_text_bytes, gutter_bytes);
    Check(row_text_bytes <= 50 * 1024, "行文本字节 <= 50 KiB（原版预算口径）");
    Check(read.text.size() <= 52u * 1024u + gutter_bytes + 8,
          "模型可见正文 = 行文本 + 行号前缀 + footer（前缀不计入预算，read-render.ts:73-75）");
    Check(read.text.find("(Output capped.") != std::string::npos, "大文件命中字节预算，footer 是 Output capped");
    Check(read.meta.get_int64("totalLines", -1) > 300000, "metadata 仍给出精确 totalLines（扫完了整个文件）");
  }

  std::printf("\n%s failures=%d\n", g_failures == 0 ? "ALL PASS" : "FAILED", g_failures);
  return g_failures == 0 ? 0 : 1;
}
