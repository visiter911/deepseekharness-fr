#pragma once

// —— 为可测性抽出的「按当前 surface 找超限 tool/result」纯函数。
//
// engine.cc 的 PruneToolResultsAtStepBoundary 负责写事件；本函数只负责
// **从 events + surface 里找出哪些节点该被剪、剪成什么**，好让单测在不起
// Engine 的情况下覆盖「seq 起点」「node_indices 对齐」这类最容易出错的地方。

#include <cstdint>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/session/surface_fold.h"
#include "dsh/session/tool_result_prune.h"

namespace dsh {

/// 一个待写入的剪枝计划（原版 PrunedEntry 的输入侧）。
struct ToolResultPrunePlan {
  std::int64_t seq = 0;              ///< 被遮蔽节点的事件 seq
  std::size_t event_index = 0;       ///< 它在 events 里的下标（node_indices 的值）
  JsonArray pruned_content;          ///< 替换后的 content 块数组
  ToolResultPruneStats stats;        ///< 码点统计
  double shadowed_token_count = 0;   ///< EstimateMessageTokens(原 message)
};

/// 扫当前 surface，找出「text 码点总数超阈值」的 tool/result 并给出剪枝计划。
///
/// 只读：不写事件、不改 events。调用方（engine）拿到计划后自行 append。
/// @param events        会话事件（ReadAll 的产物，首条事件 seq 可能为 0）
/// @param surface       FoldSurface 的产物
/// @param config        剪枝预算（默认即原版 8192/4096/1024）
/// @param out           成功时写入全部计划（可能为空 = 无需剪枝）
/// @returns 成功时 Status()；参数不一致（nodes 与 node_indices 不齐）返回错误。
Status PlanToolResultPrunes(const std::vector<Json>& events,
                            const SurfaceFoldResult& surface,
                            const ToolResultPruneConfig& config,
                            std::vector<ToolResultPrunePlan>* out);

}  // namespace dsh
