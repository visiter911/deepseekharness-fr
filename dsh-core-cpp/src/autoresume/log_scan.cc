// SPDX-License-Identifier: Apache-2.0
// src/autoresume/log_scan.cc —— 会话日志扫描（原版 host 投影的等价实现）。
#include "dsh/autoresume/log_scan.h"

#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {
namespace {

/// 一条 turn/end 的结局（原版 domain.ts:89-94 的 latestTurnOf）。
LatestTurn LatestTurnOf(const Json& event) {
  const std::string type = event.get_string("type");
  if (type == "turn/start") return LatestTurn::kOpen;
  if (type != "turn/end") return LatestTurn::kNone;
  const Json* data = event.find("data");
  if (data == nullptr || !data->is_object()) return LatestTurn::kEnded;
  const Json* reason = data->find("reason");
  if (reason == nullptr || !reason->is_object()) return LatestTurn::kEnded;
  const std::string kind = reason->get_string("kind");
  // interrupted：崩溃/强制停止后由 agent-loop resume 补写的收尾标记。
  if (kind == "interrupted") return LatestTurn::kInterrupted;
  // aborted 且原因是 disposed（Agent 释放）：同样算「被中断」。
  if (kind == "aborted") {
    const Json* inner = reason->find("reason");
    if (inner != nullptr && inner->is_object() &&
        inner->get_string("kind") == "disposed") {
      return LatestTurn::kInterrupted;
    }
  }
  // 其余（completed / error / blocked / max-tokens / aborted(user) / forked）都算已结束。
  return LatestTurn::kEnded;
}

}  // namespace

SessionScan ScanSessionEvents(const std::vector<Json>& events) {
  SessionScan scan;
  for (const Json& event : events) {
    if (!event.is_object()) continue;
    // 原版 domain.ts:103-105：标题与回合结局各自独立更新，其余事件不动状态。
    if (event.get_string("type") == "session/title") {
      const Json* data = event.find("data");
      if (data != nullptr && data->is_object()) {
        const std::string title = data->get_string("title");
        if (!title.empty()) scan.title = title;
      }
      continue;
    }
    const LatestTurn latest = LatestTurnOf(event);
    if (latest != LatestTurn::kNone) scan.latest_turn = latest;
  }
  return scan;
}

bool WasInterrupted(LatestTurn latest_turn) {
  return latest_turn == LatestTurn::kOpen || latest_turn == LatestTurn::kInterrupted;
}

}  // namespace autoresume
}  // namespace dsh
