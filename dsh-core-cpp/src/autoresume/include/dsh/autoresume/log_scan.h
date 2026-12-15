// SPDX-License-Identifier: Apache-2.0
// src/autoresume/include/dsh/autoresume/log_scan.h —— 会话日志的纯扫描。
//
// 替代原版 `sessionAutoResumeTurn` 这个 host-only 会话投影
// （packages/experimental/session-auto-resume/src/domain.ts:96-116）：本内核没有
// sessionProjections 服务，续跑前对每个候选会话重放一次日志即可得到同样的两件事：
//   * 最近回合的结局（latestTurn）；
//   * 最新标题（title）。
#pragma once

#include <string>
#include <vector>

#include "dsh/autoresume/state.h"
#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {

/// 从一条日志推出「最近回合结局」与「最新标题」。
struct SessionScan {
  LatestTurn latest_turn = LatestTurn::kNone;
  /// 最新一次 session/title 的标题；没有出现过则为 nullopt。
  std::optional<std::string> title;
};

/// 扫一遍会话事件（原版 domain.ts:89-94 的 latestTurnOf + :102-106 的 apply）。
/// @param events 已解码的事件对象（每条含 type/data，按 seq 升序）。
SessionScan ScanSessionEvents(const std::vector<Json>& events);

/// 原版 domain.ts:114-116 的 wasInterrupted。
/// @returns 最近回合从未结束、以 interrupted 结束，或因 Agent 释放被取消。
bool WasInterrupted(LatestTurn latest_turn);

}  // namespace autoresume
}  // namespace dsh
