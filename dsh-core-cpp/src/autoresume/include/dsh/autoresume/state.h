// SPDX-License-Identifier: Apache-2.0
// src/autoresume/include/dsh/autoresume/state.h —— 会话自动续跑的纯逻辑状态机。
//
// 逐条对照原版 rc2 `packages/experimental/session-auto-resume/src/index.ts`
// 与 `src/domain.ts`。本模块**只持有内存状态与转换规则**：存储读写、会话恢复、
// 远端推帧都由装配层（Engine）注入，这样策略/decide/标记规则可以用纯单测钉死。
//
// 与桌面原版的机制差异（本内核没有 storageDomain / sessionProjections / typert）：
//   * `session_auto_resume` 存储域 -> 一份 JSON 文件（SessionAutoResumeStorage）；
//   * host-only 投影 `sessionAutoResumeTurn` -> 重放会话日志现算（LatestTurnState）；
//   * `@Remote watch()` 流 -> WS stream 端点（帧形状照 SessionAutoResumeView）。
#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {

/// 启动时如何处理被中断的会话（原版 types.ts:10）。
enum class Policy { kResume, kAsk, kOff };

/// 上一次 Host 进程是否在更新恢复起点之后稳定跑满 settleMs（原版 types.ts:16）。
enum class PreviousRun { kSettled, kUnsettled };

/// 一个启动候选的进度（原版 types.ts:22）。
enum class ItemStatus { kAwaitingDecision, kQueued, kResuming, kResumed, kFailed };

/// 一轮里最新回合的结局（原版 domain.ts:77-80 的 TurnState.latestTurn）。
enum class LatestTurn { kNone, kOpen, kInterrupted, kEnded };

/// 原版 domain.ts:15 的 CONTINUATION_TEXT（逐字，送给模型看的续跑请求）。
extern const char kContinuationText[];

/// 原版 domain.ts:21：继续消息未被持久化确认时携带的错误码。
///
/// **本内核当前不可达（M3 如实标注）**：原版在 followup 之后 await
/// `ctx.sessions.flush()`（index.ts:310-316），flush 失败才报这个码；本内核没有
/// 异步 flush —— RunPrompt 的 user/message 在首个 step 由 AppendEvent **同步**
/// 落盘，投递成功即等于已确认，所以 resume 结局只可能是 kDelivered。
/// 常量与 scheduler 的 kUnsaved 分支保留，是为了将来若引入异步持久化能直接接上；
/// 在那之前 `ApplyResumeReport(kUnsaved)` 不会被调用。
extern const char kUnflushedCode[];

/// 标记的来源（原版 domain.ts:28-31 的 RunningMarker）。
struct RunningMarker {
  /// 标记写入（或标题变更）时会话的标题；缺省 = 当时没有标题。
  std::optional<std::string> title;
  /// `ask` 策略下列为待决定后，下次启动即便策略是 resume 也仍然再问（原版 :260）。
  bool awaiting_decision = false;
};

/// 一次 Host 运行里一个会话的结局（原版 types.ts:45-62）。
struct ReportItem {
  std::string session_id;
  std::optional<std::string> title;
  /// 只可能是 kResumed / kFailed。
  ItemStatus status = ItemStatus::kResumed;
  std::optional<std::string> error;
  std::optional<std::string> error_code;
};

/// 一次 Host 运行未关闭的报告（原版 domain.ts:34-37 的 RunReport）。
struct RunReport {
  std::int64_t started_at = 0;
  std::vector<ReportItem> items;
};

/// 本次运行里的一个候选（原版 types.ts:25-42）。
struct Item {
  std::string session_id;
  std::optional<std::string> title;
  ItemStatus status = ItemStatus::kQueued;
  std::optional<std::string> error;
  std::optional<std::string> error_code;
};

/// 配置（原版 index.ts:59-70 的 Config，默认值见 :88-99）。
struct Config {
  Policy policy = Policy::kResume;
  Policy unsettled_policy = Policy::kAsk;
  std::int64_t settle_ms = 60000;
  int concurrency = 2;
  int selection_limit = 10;
};

/// 原版 types.ts:10 的 wire 字面量 <-> Policy。
const char* PolicyName(Policy policy);
bool ParsePolicy(const std::string& name, Policy* out);
const char* StatusName(ItemStatus status);
const char* PreviousRunName(PreviousRun run);

}  // namespace autoresume
}  // namespace dsh
