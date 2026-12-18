// SPDX-License-Identifier: Apache-2.0
// src/session/tool_result_prune.cc —— 见同名头文件的契约说明。
#include "dsh/session/tool_result_prune.h"

#include <algorithm>

namespace dsh {
namespace {

// 每个 block 的「码点序列」只需用于切片，所以预先按 UTF-8 边界切成码点串再拼回。
std::vector<std::string> CodePointUnits(const std::string& text) {
  std::vector<std::string> units;
  units.reserve(text.size());
  std::size_t i = 0;
  while (i < text.size()) {
    const unsigned char lead = static_cast<unsigned char>(text[i]);
    std::size_t width = 1;
    if ((lead & 0x80) == 0x00) width = 1;
    else if ((lead & 0xE0) == 0xC0) width = 2;
    else if ((lead & 0xF0) == 0xE0) width = 3;
    else if ((lead & 0xF8) == 0xF0) width = 4;
    // 越界或非法字节：按单字节切，绝不吞掉超出字符串末尾的字节。
    if (i + width > text.size()) width = 1;
    units.push_back(text.substr(i, width));
    i += width;
  }
  return units;
}

}  // namespace

std::size_t CodePointLength(const std::string& text) {
  std::size_t count = 0;
  for (char c : text) {
    // UTF-8 的续字节一律是 10xxxxxx；其余字节都是一个码点的开头。
    if ((static_cast<unsigned char>(c) & 0xC0) != 0x80) ++count;
  }
  return count;
}

std::size_t MeasureToolResultChars(const JsonArray& blocks) {
  std::size_t chars = 0;
  for (const Json& block : blocks) {
    if (block.get_string("type") != "text") continue;
    chars += CodePointLength(block.get_string("text"));
  }
  return chars;
}

bool PruneToolResultContent(const JsonArray& blocks,
                            const ToolResultPruneConfig& config, JsonArray* out,
                            ToolResultPruneStats* stats) {
  if (out == nullptr) return false;
  const std::size_t total = MeasureToolResultChars(blocks);
  if (stats != nullptr) stats->chars_before = total;
  // index.ts:85-86：**超过**阈值才剪（等于阈值不动）。
  if (total <= config.threshold_chars) return false;

  const std::size_t removed_start = config.head_chars;
  const std::size_t removed_end = total > config.tail_chars ? total - config.tail_chars : 0;
  JsonArray pruned;
  pruned.reserve(blocks.size());
  std::size_t consumed = 0;
  bool marker_inserted = false;

  for (const Json& block : blocks) {
    // index.ts:93-96：非 text 块原样保序，且不参与头/尾配额。
    if (block.get_string("type") != "text") {
      pruned.push_back(block);
      continue;
    }
    const std::string text = block.get_string("text");
    const std::vector<std::string> points = CodePointUnits(text);
    const std::size_t n = points.size();
    const std::size_t block_start = consumed;
    const std::size_t block_end = block_start + n;
    // index.ts:102-104：本块内保留的头段 / 尾段按**全局**预算折算。
    const std::size_t head_end = std::min(n, removed_start > block_start ? removed_start - block_start : 0);
    const std::size_t tail_start = std::min(n, removed_end > block_start ? removed_end - block_start : 0);
    const bool intersects_removed = block_start < removed_end && block_end > removed_start;
    const bool use_marker = intersects_removed && !marker_inserted;
    if (use_marker) marker_inserted = true;
    std::string next;
    for (std::size_t k = 0; k < head_end; ++k) next += points[k];
    if (use_marker) next += kToolResultPruneMarker;
    for (std::size_t k = tail_start; k < n; ++k) next += points[k];
    // index.ts:110：空文本块不进结果（原版 `if (text.length > 0)`）。
    if (next.empty()) continue;
    // 保留其余字段（原版 {...block, text}）。
    Json copy = block;
    copy["text"] = Json(next);
    pruned.push_back(std::move(copy));
    consumed = block_end;
  }

  // index.ts:115：超阈值 + 合法预算必然能找到被移除的文本区间。
  if (!marker_inserted) return false;
  const std::size_t after = MeasureToolResultChars(pruned);
  // index.ts:118-120：必须更短且回到阈值以内，否则宁可不动。
  if (after > config.threshold_chars || after >= total) return false;
  if (stats != nullptr) {
    stats->chars_after = after;
    stats->chars_removed = total - after;
  }
  *out = std::move(pruned);
  return true;
}

}  // namespace dsh
