// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/tool_result_prune.h —— tool/result 的确定性中段裁剪。
//
// 逐条对齐原版 @deepseek-ai/dsh-compaction-tool-result-pruner：
//   * config.ts:6-12   PRUNE_MARKER = "\n\n[... tool result middle pruned ...]\n\n"，
//                      DEFAULTS = {thresholdChars:8192, headChars:4096, tailChars:1024}；
//   * config.ts:42-45  codePointLength = Array.from(text).length（**Unicode 码点**，
//                      不是 UTF-16 码元、也绝不是字节）；
//   * index.ts:68-74   measureContent：只累加 text 块的码点，非 text 块计 0；
//   * index.ts:83-122  pruneContent：全局头尾预算跨块切，被移除区间 [removedStart,
//                      removedEnd) 与文本块相交时把标记**插一次**（第一个相交块），
//                      非 text 块原样保序且不占配额。
//
// 为什么单独成纯函数：触发条件、per-block 切法、marker 只插一次这三件事都是
// 「做了就很难看出来错了」的细节，单测要能在不开引擎的情况下逐格钉死。
#pragma once

#include <cstddef>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {

/// 原版 config.ts:6：固定替换标记（前后各两个换行）。
inline constexpr char kToolResultPruneMarker[] =
    "\n\n[... tool result middle pruned ...]\n\n";

/// 原版 config.ts:8-12 的默认预算：超过 8192 码点就保留前 4096 + 尾 1024。
inline constexpr std::size_t kToolResultPruneThresholdChars = 8192;
inline constexpr std::size_t kToolResultPruneHeadChars = 4096;
inline constexpr std::size_t kToolResultPruneTailChars = 1024;

/// 一次裁剪的预算（原版 resolveConfig 的产物；默认值即原版 DEFAULTS）。
struct ToolResultPruneConfig {
  std::size_t threshold_chars = kToolResultPruneThresholdChars;
  std::size_t head_chars = kToolResultPruneHeadChars;
  std::size_t tail_chars = kToolResultPruneTailChars;
};

/// 一次裁剪的统计（原版 PrunedEntry 里与定价无关的那部分）。
struct ToolResultPruneStats {
  std::size_t chars_before = 0;  ///< 原 content 的码点总数
  std::size_t chars_after = 0;   ///< 裁剪后的码点总数
  std::size_t chars_removed = 0; ///< chars_before - chars_after
};

/// 数一段 UTF-8 字符串的 **Unicode 码点数**（原版 codePointLength 的等价物）。
///
/// 注意：不能按字节数（中文 3 字节 / emoji 4 字节会高估），也不能按 UTF-16 码元
/// 数（代理对会算成 2）。这里只按 UTF-8 的「非续字节」（0xxxxxxx / 110xxxxx /
/// 1110xxxx / 11110xxx）计数，等价于 Array.from(text).length。
std::size_t CodePointLength(const std::string& text);

/// 按原版 measureContent 统计一组内容块的码点总数（非 text 块计 0）。
std::size_t MeasureToolResultChars(const JsonArray& blocks);

/// 剪一段 tool/result 的 content（原版 pruneContent 的逐格等价物）。
///
/// @param blocks 原始 content 块数组（tool/result 的 message.content）。
/// @param config 预算（默认即原版 8192/4096/1024）。
/// @param out    被裁剪后的块数组（**只在返回 true 时**有效）。
/// @param stats  可选统计。
/// @returns true = 超出 threshold 且已裁剪（out 比原 content 更短）；
///          false = 未超预算，调用方必须保持原 content 一个字节不变。
bool PruneToolResultContent(const JsonArray& blocks,
                            const ToolResultPruneConfig& config, JsonArray* out,
                            ToolResultPruneStats* stats = nullptr);

}  // namespace dsh
