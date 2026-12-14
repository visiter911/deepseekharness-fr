// SPDX-License-Identifier: Apache-2.0
// src/tools/include/dsh/tools/web_markdown.h —— 原版 dsh-tool-web 的 HTML→Markdown 等价实现。
//
// 原版链路（node_modules/@deepseek-ai/dsh-tool-web/src/fetch.ts:25-30）：
//   new TurndownService({headingStyle:'atx', codeBlockStyle:'fenced', bulletListMarker:'-'})
//   + @joplin/turndown-plugin-gfm + 三条自定义规则（removeNonVisibleContent /
//   tableCellWithoutSpanExpansion / tableRowWithoutSpanExpansion）。
// turndown 的 DOM 解析依赖 @mixmark-io/domino，设备上未随包提供（fetch.ts 的 import 链
// 只有 turndown 与 gfm，domino 是 turndown 的 optional 依赖），所以内核在 C++ 里复刻
// 同一套规则与合并算法，输出与原版逐字对齐（见 .cc 顶部逐条对照表）。
//
// 深度守卫：fetch.ts:120 MAX_CONVERSION_DEPTH=512 与 fetch.ts:156-223
// exceedsConversionDepth()。>512 层不做转换，直接给固定省略标记，保证原始活动标记
// 永远进不了模型可见文本。
#pragma once

#include <string>

namespace dsh::tools {

/// 一次 HTML→Markdown 转换的结果。
struct MarkdownResult {
  /// 转换后的 markdown；omitted 为 true 时是固定省略标记。
  std::string text;
  /// 源 HTML 嵌套超过 MAX_CONVERSION_DEPTH（或解析/转换不可安全进行）时为 true。
  bool omitted = false;
};

/// 原版 fetch.ts:247/254 的固定省略标记（逐字）。
inline constexpr char kHtmlOmittedMarker[] = "[HTML content omitted: unable to convert safely.]";

/// 原版 fetch.ts:120：转换嵌套深度上限（不是可调参数）。
inline constexpr std::size_t kMaxConversionDepth = 512;

/// 复刻 fetch.ts:156-223 的词法嵌套守卫：只做单遍扫描，忽略注释里的闭合标签、
/// 跳过 raw-text 元素正文、尊重引号里的 '>'，只接受与当前元素同名的闭合标签；
/// 病态输入因此只会**多算**嵌套，不会藏起嵌套。
/// @returns 嵌套是否超过 kMaxConversionDepth。
bool ExceedsConversionDepth(const std::string& html);

/// 把一段 HTML 转成面向模型的 markdown。
///
/// @param html 已解码的 HTML 正文（调用方负责字符集解码与长度截断）。
/// @returns text 为 markdown；源嵌套过深时返回 kHtmlOmittedMarker 且 omitted=true。
///          绝不返回原始 HTML 标签：未覆盖的标签按纯文本降级（fetch.ts:242-262 的语义）。
MarkdownResult HtmlToMarkdown(const std::string& html);

}  // namespace dsh::tools
