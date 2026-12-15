// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/include/dsh/pluginhost/fetch.h —— 插件「下载 + 解包」链路。
//
// 这一层只做**取件与落盘**，不碰 JS：把 npm tarball / github codeload tar.gz
// 拉下来，或者把本地的目录 / zip 包取过来，解包、校验路径、写 manifest.json。
// 编译成字节码是 PluginHost::Compile 的事（另一个文件），所以本层产出的目录
// 对宿主来说就是「已安装、待编译」。
//
// 取件形态（详见下面 Install 的注释）：
//   npm:foo@1.0           网络 tarball
//   github:owner/repo     网络 tar.gz
//   local:/abs/plugin-dir 本地目录，复制（跳过 node_modules 与 .git）
//   zip:/abs/plugin.zip   本地 zip，中央目录 + raw deflate 解包
//
// ---------------------------------------------------------------------------
// 支持的归档格式
//   tar.gz —— npm 与 codeload 的产物（tar 的实现范围见下面一节）
//   zip    —— 只认 stored / deflate；加密、zip64、bzip2/lzma/zstd 明确拒绝
// ---------------------------------------------------------------------------
//
// ---------------------------------------------------------------------------
// tar / gzip 的处理范围（重要，别指望它是完整 tar 实现）
// ---------------------------------------------------------------------------
// * gzip：优先用 zlib 的 inflate（windowBits=15+32，自动识别 gzip/zlib 头）。
//   没编入 zlib 的构建（例如桌面 MSVC 没有 zlib 开发包）退回本文件自带的最小
//   inflate —— 只吃 raw deflate，支持 stored / fixed-huffman / dynamic-huffman
//   三种块，够解 npm 与 github 的产物。
// * tar：只认 ustar（含 GNU 的 'L' 长文件名与 PAX 'x' 的 path 覆盖）。
//   处理的类型：
//     '0' / '\0'  普通文件  -> 写出
//     '5'         目录      -> 建目录
//     'x' / 'g'   PAX 扩展头 -> 只取 path=（'x'）；其余跳过
//     'L'         GNU 长文件名 -> 取其数据当下一项的 name
//   一律**跳过**的类型：符号链接 '2'、硬链接 '1'、字符/块设备 '3'/'4'、FIFO '6'。
//   跳过而不是报错：npm 包里偶尔有 bin 软链，没必要为它整包装不上；但绝不
//   按链接目标去落盘，否则 tar 里一个 ../../etc/x 的软链就能让后续写入逃逸。
// * 大小：下载体与解压后总量都受 20 MB 上限约束（见 kMaxDownloadBytes）。
//   单个条目数上限 4096，路径长度上限 1024。
//
// ---------------------------------------------------------------------------
// 安全边界
// ---------------------------------------------------------------------------
// * 所有条目路径先规范化（去掉前导 "./"、折叠重复 '/'），再逐段校验：
//   拒绝绝对路径、盘符、以及任何 ".." 段；然后**拼接后**再做一次前缀校验
//   （dest + '/' 必须是最终路径的前缀），双保险 —— 只做字符串过滤容易被
//   "a/../../b" 这种折叠后仍然合法的写法骗过。
//   tar、zip、local 目录复制三条路径都走同一个 SafeRelativePath + SafeJoin，
//   没有例外分支。zip 额外把 '\\' 归一成 '/'（Windows 的 Compress-Archive 会
//   写反斜杠），这个归一只会让更多字符被当成分隔符，因此只加强、不削弱校验。
// * 解包目标是 pluginsDir 下的临时暂存目录（.staging-*），全部目录由本层创建，
//   不跟随任何既有符号链接；成功后整体 rename 成 <plugins>/<id>，失败即删。
// * id 必须是合法目录名（internal::IsValidPluginId），不允许 '/'、'..' 之类。
// * 不做「解压炸弹」以外的资源承诺：20 MB 上限 + 条目数上限就是全部约束。
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "dsh/core/status.h"

namespace dsh::pluginhost {

/// 一次安装的结果。失败时 error 非空、其余字段可能为空。
struct FetchResult {
  std::string id;       ///< 插件 id（package.json 的 name，或 github repo 名）
  std::string name;     ///< package.json 的 name 原文（id 是它的目录名投影）
  std::string dir;      ///< 解包后的目录（<pluginsDir>/<id>）
  std::string version;  ///< 版本（npm 的 version / github 的 package.json version）
  std::string entry;    ///< 入口 JS 相对路径；原版客户端插件是 "lib/client.js"
  std::string platform; ///< dsh.client.platform（如 "web"）；非原版插件为空
  std::string inject;   ///< dsh.client.inject 的 JSON 文本（数组）；可为空
  std::string source;   ///< 安装来源："npm" | "github" | "local" | "zip"
  std::string error;    ///< 失败原因（人读）
};

/// 已安装插件的一条记录（manifest.json 的投影）。
///
/// 刻意不复用 host.h 的 Manifest：那个头会把 quickjs 拖进来，而 fetch 这一层
/// 是纯 IO，测试和工具链不该为了读一个 manifest 去链 JS 运行时。
struct InstalledPlugin {
  std::string id;
  std::string name;
  std::string version;
  std::string entry;
  std::string source;         ///< "npm" | "github" | "local"（目录）| "zip"（本地 zip）
  /// 原版 DSH 客户端插件（package.json 有 dsh.client）的诊断字段：platform 如
  /// "web"，inject 是依赖注入清单的 JSON 文本。都允许为空——空只说明「不是
  /// 原版客户端插件」或「该包没写」，不代表出错。
  std::string platform;
  std::string inject;
  std::int64_t installed_at = 0;
  std::string dir;
};

/// 取件并落盘安装一个插件（下载 / 复制 / 解包，四选一取决于 spec 形态）。
///
/// spec 的四种形态：
///   * npm：       "dsh-plugin-foo"、"@scope/name"、"foo@1.2.3"、"npm:foo@1.2.3"
///                 —— 走 registry 下载 tarball（tar.gz）。
///   * github：    "github:owner/repo"、"github:owner/repo#branch"
///                 —— 走 codeload 下载 tar.gz。
///   * 本地目录：  "local:/abs/path/to/plugin-dir"
///                 —— 该目录必须含 package.json；**复制**（不是移动）到
///                    <plugins>/<id>/，递归复制普通文件，跳过每一层的
///                    node_modules 与 .git，符号链接不跟随。总字节数同样受
///                    20 MB 上限约束。适合「用户手上有原版插件的编译产物」。
///   * 本地 zip：  "zip:/abs/path/to/plugin.zip"
///                 —— 解包到暂存目录，再走与 npm 相同的 package.json / 入口
///                    选择流程。只支持 stored / deflate 两种压缩方法；
///                    加密、zip64、bzip2/lzma/zstd 一律明确拒绝。
///   两种本地形态都要求**绝对路径**（Windows 盘符形式如 <盘符>:\pkg 也可以），
///   路径本身不做规范化，交给 std::filesystem；不存在时返回 kNotFound。
///
/// 四种形态在解包/复制之后完全汇合：读 package.json -> 选入口（dsh.client /
/// exports["./client"] / main，见 ParsePackageJson）-> 写 manifest.json ->
/// 整体 rename 成 <plugins>/<id>。所以本地包装出来的结果与 npm 装的没有区别。
///
/// @param spec 见上（npm 包名、github:owner/repo[/#ref]、local:/path、zip:/path）
/// @param pluginsDir 目标根目录（通常是 <home>/plugins）
/// @param npmRegistry npm 注册表根地址；空串取 https://registry.npmjs.org
/// @param out 成功/失败都会写（失败时 out->error 有原因）；可为 nullptr
/// @returns 失败时 code 说明大类：
///          kNotFound  包/版本不存在（HTTP 404、versions 里没有该版本）
///          kTransport 网络失败（连接/TLS/非 2xx/超时）
///          kParse     解包失败（gzip/tar/JSON/manifest 坏了）
///          kForbidden 路径逃逸被拦截
///          kArgumentsInvalid spec 语法不对
///          kIo        落盘失败
Status Install(const std::string& spec, const std::string& pluginsDir,
               const std::string& npmRegistry, FetchResult* out);

/// 列出 pluginsDir 下所有能读出 manifest.json 的插件（按 id 升序）。
Status ListInstalled(const std::string& pluginsDir, std::vector<InstalledPlugin>* out);

/// 删除一个插件目录（递归）。id 非法或目录在 pluginsDir 之外一律拒绝。
Status Uninstall(const std::string& id, const std::string& pluginsDir);

}  // namespace dsh::pluginhost
