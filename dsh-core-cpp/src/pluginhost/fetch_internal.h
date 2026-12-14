// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/fetch_internal.h —— 下载/解包链路的内部可测单元。
//
// 为什么单独一个头：fetch.cc 里的 gzip/tar 是「安全敏感 + 纯字节」的两段逻辑，
// 探针（tools/fetch_probe.cc）要能单独喂它一段手工构造的 tar.gz 来验证
// 「../ 逃逸被拦截」，而不是只能对着公网赌运气。所以把这两段与路径校验
// 暴露到 pluginhost::archive 命名空间，仅本模块内部使用。
#pragma once

#include <cstddef>
#include <string>
#include <string_view>

#include "dsh/core/status.h"

namespace dsh::pluginhost::archive {

/// 解包统计（探针打印 / 失败定位用）。
struct Stats {
  std::size_t files = 0;       ///< 写出的普通文件数
  std::size_t dirs = 0;        ///< 建出的目录数
  std::size_t skipped = 0;     ///< 跳过的条目数（链接/设备/PAX 等）
  std::size_t total_bytes = 0; ///< 写出字节总数
  std::string root_stripped;   ///< 被剥掉的唯一顶层目录名（没有则为空）
};

/// gunzip 整个字节流。
/// @param input 完整 gzip 流（也接受 zlib 头）。
/// @param max_out 输出上限；超限返回 kParse。
/// @param out 成功时写入解压后的字节。
/// @returns kParse 表示不是合法 gzip / 数据被截断 / 超过上限。
Status Gunzip(std::string_view input, std::size_t max_out, std::string* out);

/// 解 ustar 到 dest_dir（必须已存在；由调用方新建）。
///
/// 处理的类型：普通文件（'0'/'\\0'）、目录（'5'）、PAX 'x'（只认 path=）、
/// GNU 长文件名 'L'。符号链接/硬链接/设备/FIFO 一律跳过并计入 skipped。
///
/// @param max_total 写出的字节总量上限。
/// @param strip_single_root 只含一个顶层目录时剥掉它（npm 的 "package/"、
///        github 的 "<repo>-<ref>/"），避免装出来是 <id>/package/index.js。
/// @returns kForbidden 表示有条目试图逃出 dest_dir（调用方应把整个目录删掉）；
///          kParse 表示 tar 结构损坏/校验和不对/条目数超限。
Status Untar(std::string_view tar, const std::string& dest_dir,
             std::size_t max_total, bool strip_single_root, Stats* stats);

/// 校验并规范化一个 tar 条目路径。
///
/// @param raw 原始条目名（可能带 "./"、重复 '/'、甚至 ".."）
/// @param normalized 成功时写入规范化的相对路径（正斜杠分隔，无前导 '/'）
/// @returns false 表示绝对路径 / 盘符 / 含 ".." 段 / 为空。
bool SafeRelativePath(std::string_view raw, std::string* normalized);

/// 把 normalized 相对路径拼到 root 下，并做**拼接后**的前缀校验。
/// @returns 失败表示路径越界（kForbidden）。
Status SafeJoin(const std::string& root, std::string_view normalized, std::string* out);

/// 校验插件 id 是否是安全目录名（与 pluginhost::internal::IsValidPluginId 同规则，
/// 这里独立一份，避免 fetch 层为了一个字符判断去链 quickjs）。
bool IsSafePluginId(std::string_view id);

}  // namespace dsh::pluginhost::archive
