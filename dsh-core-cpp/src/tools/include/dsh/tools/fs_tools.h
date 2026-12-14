// SPDX-License-Identifier: Apache-2.0
// src/tools/include/dsh/tools/fs_tools.h —— 文件系统工具（read / write / edit / glob / grep）。
//
// 设计约束：
//   * 不抛异常：所有失败都折成 ToolResult{ok=false, text=<人读原因>}；
//   * 入参字段名是对外契约（客户端与模型按名取用），只允许**向原版收敛**：
//     read / write 的路径参数名是原版的 file_path（dsh-tool-fs/src/read.ts:81、
//     write.ts:77-82），历史版本用过的 path 仍然接受但不再对外声明；
//   * 写类工具只允许落在工作区根内，只读工具（Read/Grep）允许任意绝对路径。
#pragma once

#include <filesystem>
#include <string>
#include <string_view>

#include "dsh/core/json.h"

namespace dsh::tools {

/// 一次工具调用的结果。
///
/// text 是给模型看的正文（行号前缀、匹配行、文件列表等）；meta 是给宿主的
/// 结构化补充，恒为 JSON 对象，失败时至少含 {"code": "<ErrorCode 名>"}。
struct ToolResult {
  bool ok = false;
  std::string text;
  Json meta;
};

/// Read / Write / Edit / Glob / Grep 的宿主侧实现。
///
/// 路径语义：
///   * 相对路径以 workspace_root 为基准（相当于工具视角的 cwd）；
///   * 绝对路径按其本身，不回退到 root。
///
/// 安全边界：
///   * Write / Edit 的目标、Glob 的搜索起点必须落在 workspace_root 内；
///   * Read / Grep 只读，允许任意绝对路径（例如看系统头文件）；
///   * 落盘前用 weakly_canonical 解开 ".." 与符号链接再做包含判断，
///     避免用 "../.." 绕过边界。
///
/// 各方法的 args 形状（字段名固定）与 meta 键：
///
/// Read / Write 的形状逐条对齐原版 dsh-tool-fs：
///   Read  {file_path, offset?, limit?}（read.ts:80-84）
///         * offset 1 基、默认 1；limit 默认 2000 且**上限也是 2000**（read.ts:15、:59）
///         * 文本是 <path>/<type>file</type>/<content> 信封 + 三种 footer
///           （read-render.ts:152-170）
///         * 整窗按 50 KiB 字节预算截断（read-render.ts:14、:77-89），单行 2000 字符
///           （read-render.ts:11、:69-71）
///         * 二进制拒绝文案照 fsio.ts:400
///         * meta: path, offset, lines[{number,text}], totalLines, lang?,
///           truncatedByBytes?（read.ts:85-133、read-render.ts:192-203）
///   Write {file_path, content}（write.ts:77-82），自动创建父目录（fsio.ts:616）
///         * 文本是 <path>/<type>file</type>/<content>\nCreated file|Updated file\n</content>
///           （write.ts:36-43）
///         * meta: path, operation:'create'|'update', before:string|null, after, diffs
///           （write.ts:85-110）；diffs 是带 3 行上下文的 hunk（diff.ts:35-59），
///           before 取不到时退回整文件一条。
/// Read 的 args 仍接受历史键 path（声明里不写），见 ReadPathArg 的说明：
/// 两个键都给时以 file_path 为准。
///
/// 其余方法：
///   Edit  {file_path, old_string, new_string, replace_all?}
///         在文件里替换字面串：replace_all 缺省 false 时 old_string 必须恰好
///         出现一次，否则报错并给出出现次数。字段名逐字照原版
///         dsh-tool-fs/src/edit.ts:31-38（参数）与 edit.ts:47-57（校验）。
///         meta: path, before, after, diffs
///   Glob  {pattern, path?}          pattern 支持 * ? 与 **（跨目录）
///         meta: pattern, path, count, total, truncated
///   Grep  {pattern, path?, include?} pattern 是自实现正则；include 是文件名 glob
///         meta: pattern, path, matches, truncated
class FsTools final {
 public:
  /// @param workspace_root 工作区根；空路径表示进程当前目录。
  explicit FsTools(std::filesystem::path workspace_root);

  /// @returns 归一化后的绝对根路径。
  const std::filesystem::path& workspace_root() const noexcept { return root_; }

  /// 读文本文件的窗口。args: {file_path, offset?, limit?}（历史 path 键仍接受）。
  ///
  /// 输出与 meta 的形状照原版 dsh-tool-fs/src/read.ts:80-133 与
  /// read-render.ts:11-203：text 是 <path>/<type>/<content> 信封 + footer，
  /// meta 是 {path, offset, lines[{number,text}], totalLines, lang?}。
  ToolResult Read(const Json& args);

  /// 整文件写。args: {file_path, content}（历史 path 键仍接受）。
  ///
  /// 输出与 meta 的形状照原版 dsh-tool-fs/src/write.ts:36-110：
  /// text 是 Created/Updated file 信封，meta 是
  /// {path, operation, before, after, diffs}。
  ToolResult Write(const Json& args);

  /// 按字面串改文件（唯一匹配，replace_all 才全替换）。
  /// args: {file_path, old_string, new_string, replace_all?}。
  ///
  /// 语义逐条照原版 dsh-fs-local/src/fsio.ts:848-868（applyLiteralEdit）：
  ///   * old_string / new_string 里的 CRLF 先归一成 LF 再匹配；
  ///   * 计数是非重叠计数（fsio.ts:740-749 countOccurrences）；
  ///   * 0 次命中 -> "old_string was not found in \"<path>\""（fsio.ts:862）；
  ///   * 多次命中且 replace_all != true -> 报错并带出现次数（fsio.ts:864-866）；
  ///   * 写回前按读到的行尾风格还原 CRLF（fsio.ts:736-738、index.ts:272）。
  /// 文案常量照 dsh-tool-fs/src/edit.ts:47-69（parseEditArgs / formatEditOutput）。
  ToolResult Edit(const Json& args);

  /// 按 glob 找文件。args: {pattern, path?}；结果按修改时间倒序，最多 100 条。
  ToolResult Glob(const Json& args);

  /// 按正则搜内容。args: {pattern, path?, include?}；最多 250 条匹配。
  ToolResult Grep(const Json& args);

 private:
  std::filesystem::path root_;
};

}  // namespace dsh::tools
