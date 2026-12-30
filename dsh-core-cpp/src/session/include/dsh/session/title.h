#pragma once

// 会话标题的规范化与截断（原版 @deepseek-ai/dsh-session-title/src/normalize.ts 的 C++ 对应）。
//
// 上游口径（dsh-v0.4.0-alpha.1）：
//   * cleanTitleText          去 OSC/CSI/ESC 控制序列、去 C0/C1 控制字符、
//                             去方向性/不可见控制字符，空白折叠成单空格并 trim；
//   * truncateTitleUtf8       按 **UTF-8 字节** 预算截断，**不切码点**；
//   * normalizeSessionTitle   clean 后再按 maxBytes 截断 + trimEnd；
//   * fallbackSessionTitle    clean 后按空格分词，取前 maxWords 个词、空格拼接，
//                             按 maxBytes 截断 + trimEnd（**不添加省略号**）。
//
// 为什么集中在这里：首条消息 fallback、session/rename、schedule 命名会话三处都
// 接受同一类不可信文本，必须走同一套清理，否则「同一个标题在三条路径上不一样」。

#include <cstddef>
#include <string>

namespace dsh {

// 实际生效的上游默认值 = base bundle 的覆盖值
// （packages/bundle/base/cordis.patch.yml:63-65 的 session-title 段）：
//   fallbackMaxWords: 5 / fallbackMaxBytes: 40 / maxTitleBytes: 80
// 插件本身无默认（三个字段都是 required），README 里的 8/96/120 只是示例，以 bundle 为准。
// 三个数值集中在这里，避免三处调用点各写一套。
inline constexpr std::size_t kSessionTitleMaxBytes = 80;
inline constexpr std::size_t kSessionTitleFallbackMaxWords = 5;
inline constexpr std::size_t kSessionTitleFallbackMaxBytes = 40;

/// 去控制序列/控制字符/方向性字符，空白折叠成一个空格，两端 trim。
/// @param input 任意不可信文本（可含 ANSI 转义、终端标题串、bidi 控制符）。
/// @returns 单行文本；全是控制字符时返回空串。
std::string CleanTitleText(const std::string& input);

/// 按 UTF-8 字节预算截断，**不切码点**（不会把多字节字符截一半）。
/// @param input 已规范化的文本。
/// @param max_bytes 正的字节预算；<=0 视作非法（返回空串）。
/// @returns 预算内最长的码点前缀。
std::string TruncateTitleUtf8(const std::string& input, std::size_t max_bytes);

/// 规范化一条**被接受**的会话标题：clean -> 截断到 max_bytes -> trimEnd。
/// @returns 可能为空（全部被清理掉），调用方据此判 invalid。
std::string NormalizeSessionTitle(const std::string& input, std::size_t max_bytes);

/// 首条人类消息的确定性 fallback：clean 后取前 max_words 个词，空格拼接，
/// 截到 max_bytes 字节再 trimEnd。**不添加省略号**。
/// CJK 没有空格时整段算一个词，因此按字节截断（不会截半个汉字）。
std::string FallbackSessionTitle(const std::string& input, std::size_t max_words,
                                  std::size_t max_bytes);

}  // namespace dsh
