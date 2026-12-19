// SPDX-License-Identifier: Apache-2.0
#include "dsh/session/tool_result_prune_plan.h"

#include "dsh/session/compaction.h"

namespace dsh {

Status PlanToolResultPrunes(const std::vector<Json>& events,
                            const SurfaceFoldResult& surface,
                            const ToolResultPruneConfig& config,
                            std::vector<ToolResultPrunePlan>* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  out->clear();
  if (surface.nodes.size() != surface.node_indices.size()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "prune: surface nodes and node indices disagree");
  }
  for (std::size_t n = 0; n < surface.nodes.size(); ++n) {
    const std::size_t idx = surface.node_indices[n];
    if (idx >= events.size()) continue;
    const Json& env = events[idx];
    if (env.get_string("type") != "tool/result") continue;
    const Json* data = env.find("data");
    if (data == nullptr || !data->is_object()) continue;
    const Json* message = data->find("message");
    if (message == nullptr || !message->is_object()) continue;
    const Json* content = message->find("content");
    if (content == nullptr || !content->is_array()) continue;
    JsonArray pruned;
    ToolResultPruneStats stats;
    if (!PruneToolResultContent(content->array(), config, &pruned, &stats)) continue;
    ToolResultPrunePlan plan;
    plan.seq = surface.nodes[n];
    plan.event_index = idx;
    plan.pruned_content = std::move(pruned);
    plan.stats = stats;
    plan.shadowed_token_count = EstimateMessageTokens(*message);
    out->push_back(std::move(plan));
  }
  return Status();
}

}  // namespace dsh
