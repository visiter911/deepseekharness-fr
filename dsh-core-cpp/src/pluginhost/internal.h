// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/internal.h —— pluginhost 内部工具（不对外导出）。
//
// 只给 host.cc / context.cc / store.cc 用：目录布局、原子写、manifest 读写、
// 源码哈希、异常格式化。放这里的目的是把「文件系统长什么样」「JS 运行时怎么跑」
// 「错误文本怎么拼」三件事分开，各自可替换而不牵动别的文件。
#pragma once

#include <cstdint>
#include <functional>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/status.h"
#include "dsh/pluginhost/host.h"

namespace dsh::pluginhost::internal {

/// 插件 id 是否可安全用作目录名：非空、≤128、只含 [A-Za-z0-9._@-]、首字符不是 '.' 或 '/'。
bool IsValidPluginId(std::string_view id);

/// @returns "<plugins_dir>/<id>"（无尾斜杠；plugins_dir 为空时返回 id）。
std::string PluginDir(const std::string& plugins_dir, const std::string& id);

/// @returns 源码 sha256 的前 16 位小写十六进制（写进 manifest.bytecodeHash）。
std::string SourceHash(std::string_view source);

/// @returns 当前 UTC 毫秒。
std::int64_t NowMillis();

/// 原子写：先写 <path>.tmp 再 rename；失败时清理 tmp 并返回 kIo。
Status WriteFileAtomic(const std::string& path, std::string_view bytes);

/// 整文件读；不存在/读失败返回 kIo。
Status ReadFile(const std::string& path, std::string* out);

/// @returns 是否是已存在的普通文件。
bool FileExists(const std::string& path);

/// 读 <dir>/manifest.json；坏 JSON 返回 kParse，缺文件返回 kIo。
Status ReadManifestFile(const std::string& dir, Manifest* out);

/// 写 <dir>/manifest.json（原子替换）。字段顺序固定，便于人读 diff。
Status WriteManifestFile(const std::string& dir, const Manifest& manifest);

/// 扫描 plugins 目录，按 id 升序返回全部可解析的 manifest；坏条目跳过并回调 log。
Status ListManifestDirs(const std::string& plugins_dir, std::vector<Manifest>* out,
                        const std::function<void(const std::string&)>& log);

/// 把一个已取出的异常值格式化成可人读文本：
///   "SyntaxError: unexpected token\n    at index.js:3:15"
/// 行列号原样保留，不重排、不缩写，调用方直接塞进 LoadResult.error。
std::string DescribeExceptionValue(JSContext* ctx, JSValueConst exception);

/// 取出当前挂起的异常并格式化（会清掉 ctx 里的异常状态）。
std::string DescribeException(JSContext* ctx);

/// 在指定 context 里造 ctx 对象（只有 log/endpoint/settings/on 四个方法）。
/// @returns 新对象（调用方持有）；失败返回 JS_EXCEPTION。
JSValue NewContextObject(PluginHost* host, JSContext* ctx);

/// 规范化端点路径：去掉前导 '/'，其余原样。两边（注册与调用）都走这里，
/// 这样 "session/list" 与 "/session/list" 视为同一端点。
std::string NormalizeEndpointPath(std::string_view path);

}  // namespace dsh::pluginhost::internal