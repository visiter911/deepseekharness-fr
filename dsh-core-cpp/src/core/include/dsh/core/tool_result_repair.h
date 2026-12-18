// SPDX-License-Identifier: Apache-2.0
// src/core/include/dsh/core/tool_result_repair.h —— 强杀/崩溃后补齐缺失的 tool 结果。
//
// 日志可能在 tool/call 与 tool/result 之间被截断（用户点停止后立刻强杀 App，或进程被杀）。
// 那时派生历史里 assistant(tool_calls) 后面没有配对的 tool 消息，上游一律 400
// （「tool_calls must be followed by tool messages」），该会话从此发不出消息 ——
// 用户实测的「强停后会话无法打开」正是这条路径。
//
// 处理口径沿用原版 pi-ai 的 closePendingToolCalls（dist/api/transform-messages.js:138-166）：
// 为每条没有结果的调用合成 {role:'tool', content:'No result provided', isError:true}，
// 插在承诺它的 assistant 消息之后，其余历史不动。
#pragma once

#include <cstddef>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {

/// 补缺失结果的合成文案（与原版 pi-ai 逐字一致）。
inline const char* MissingToolResultText() { return "No result provided"; }

/// 一条 assistant 消息承诺的 tool_call：id + 它在 out 里的下标。
struct PendingToolCall {
  std::string call_id;
  std::size_t message_index;
};

/// 在 out 里为「没有结果的 call」合成 tool 消息。
///
/// @param out           已投影好的 wire 消息序列（会被就地插入）。
/// @param pending       所有 assistant 消息承诺过的调用（顺序 = 日志顺序）。
/// @param known_results 日志里出现过的 tool_call_id（有结果的）。
inline void RepairMissingToolResults(JsonArray* out,
                                     const std::vector<PendingToolCall>& pending,
                                     const std::vector<std::string>& known_results) {
  if (out == nullptr || pending.empty()) return;
  std::vector<std::string> have;
  have.reserve(known_results.size());
  for (const std::string& id : known_results) have.push_back(id);
  // 倒序插入：插到 index 之后会把它后面的元素整体后移，从后往前就不会错位。
  for (std::size_t k = pending.size(); k > 0; --k) {
    const PendingToolCall& item = pending[k - 1];
    bool found = false;
    for (const std::string& id : have) {
      if (id == item.call_id) {
        found = true;
        break;
      }
    }
    if (found) continue;
    JsonObject msg;
    msg.emplace_back("role", Json(std::string("tool")));
    msg.emplace_back("tool_call_id", Json(item.call_id));
    msg.emplace_back("content", Json(std::string(MissingToolResultText())));
    msg.emplace_back("is_error", Json(true));
    const std::size_t at = item.message_index + 1;
    if (at <= out->size()) {
      out->insert(out->begin() + static_cast<std::ptrdiff_t>(at),
                  Json(JsonObject(std::move(msg))));
    } else {
      out->push_back(Json(JsonObject(std::move(msg))));
    }
  }
}

}  // namespace dsh
