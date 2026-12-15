// SPDX-License-Identifier: Apache-2.0
// src/autoresume/scheduler.cc —— 自动续跑状态机的实现（原版 index.ts:75-456）。
#include "dsh/autoresume/scheduler.h"

#include <algorithm>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {

// 原版 domain.ts:15 CONTINUATION_TEXT（逐字）。
const char kContinuationText[] =
    "The Harness was restarted while you were working in this session. The user wants "
    "you to continue the previous work. Review the conversation, check the outcome of "
    "any interrupted tool calls before repeating them, and continue from where you "
    "stopped. Subagents that were running were interrupted too and will not reply on "
    "their own; continue them or delegate again if you still need their results.";

// 原版 domain.ts:21。
const char kUnflushedCode[] = "SESSION_AUTO_RESUME_UNFLUSHED";

const char* PolicyName(Policy policy) {
  switch (policy) {
    case Policy::kResume: return "resume";
    case Policy::kAsk: return "ask";
    case Policy::kOff: return "off";
  }
  return "resume";
}

bool ParsePolicy(const std::string& name, Policy* out) {
  if (out == nullptr) return false;
  if (name == "resume") { *out = Policy::kResume; return true; }
  if (name == "ask") { *out = Policy::kAsk; return true; }
  if (name == "off") { *out = Policy::kOff; return true; }
  return false;
}

const char* StatusName(ItemStatus status) {
  switch (status) {
    case ItemStatus::kAwaitingDecision: return "awaiting-decision";
    case ItemStatus::kQueued: return "queued";
    case ItemStatus::kResuming: return "resuming";
    case ItemStatus::kResumed: return "resumed";
    case ItemStatus::kFailed: return "failed";
  }
  return "queued";
}

const char* PreviousRunName(PreviousRun run) {
  return run == PreviousRun::kSettled ? "settled" : "unsettled";
}

namespace {

bool IsTerminal(ItemStatus status) {
  return status == ItemStatus::kResumed || status == ItemStatus::kFailed;
}

/// 把可选字符串展开成 wire 键（原版 `...(x === undefined ? {} : {x})`）。
void PutOptional(JsonObject* obj, const char* key, const std::optional<std::string>& value) {
  if (!value.has_value()) return;
  obj->emplace_back(key, Json(*value));
}

}  // namespace

Scheduler::Scheduler(Config config, std::int64_t started_at, std::string run_id)
    : config_(config), started_at_(started_at), run_id_(std::move(run_id)) {}

RunningMarker Scheduler::Titled(const std::optional<std::string>& title) {
  // 原版 index.ts:75-80：title 缺席 -> 空标记；有标题才写 title。
  RunningMarker marker;
  marker.title = title;
  return marker;
}

std::vector<std::string> Scheduler::StartScan(PreviousRun previous_run,
                                              std::map<std::string, RunningMarker> markers,
                                              bool (*is_running)(const std::string&, void*),
                                              void* user) {
  previous_run_ = previous_run;
  markers_ = std::move(markers);
  items_.clear();
  queue_.clear();
  workers_.clear();
  continued_.clear();
  running_in_process_.clear();

  // 原版 index.ts:257：仍在本进程里跑的会话（例如插件重载之后）保留标记并跳过。
  std::set<std::string> candidates;
  for (const auto& kv : markers_) {
    if (is_running != nullptr && is_running(kv.first, user)) {
      running_in_process_.insert(kv.first);
      continue;
    }
    candidates.insert(kv.first);
  }
  // 原版 index.ts:258：settled 用 policy，unsettled 用 unsettledPolicy。
  const Policy selected = previous_run == PreviousRun::kSettled ? config_.policy : config_.unsettled_policy;
  for (const std::string& session_id : candidates) {
    const RunningMarker& marker = markers_[session_id];
    // 原版 :260：上次就是待决定、而这次策略是 resume -> 仍然再问一次。
    const Policy policy = (marker.awaiting_decision && selected == Policy::kResume)
                              ? Policy::kAsk
                              : selected;
    if (policy == Policy::kOff) {
      // 原版 :261-263：off 直接忘记（删标记）。
      markers_.erase(session_id);
      continue;
    }
    Item item;
    item.session_id = session_id;
    item.title = marker.title;
    item.status = policy == Policy::kAsk ? ItemStatus::kAwaitingDecision : ItemStatus::kQueued;
    items_[session_id] = item;
    if (policy == Policy::kResume) {
      queue_.push_back(session_id);
    } else {
      // 原版 :271：ask 时把 awaitingDecision 记进标记，下次仍会问。
      markers_[session_id].awaiting_decision = true;
    }
  }
  return queue_;
}

bool Scheduler::Observe(const std::string& session_id, bool is_subagent,
                        const std::string& event_type, const Json& data,
                        const std::optional<std::string>& title) {
  // 原版 :228：subagent 会话从不被标记（由父 agent 决定是否重新委派）。
  if (is_subagent) return false;
  if (event_type == "turn/start") {
    // 原版 :230-239：被别人继续的会话不再需要本服务。
    auto it = items_.find(session_id);
    if (it != items_.end() && (it->second.status == ItemStatus::kAwaitingDecision ||
                               it->second.status == ItemStatus::kQueued)) {
      items_.erase(it);
    } else if (it != items_.end() && it->second.status == ItemStatus::kResuming) {
      continued_.insert(session_id);
    }
    return Mark(session_id, [&](const std::optional<RunningMarker>&) {
      return std::optional<RunningMarker>(Titled(title));
    });
  }
  if (event_type == "turn/end") {
    // 原版 :241-242：只有「aborted + disposed」保留标记（那是崩溃/释放的中断），
    // 其余任何结局一律删标记。
    bool keep = false;
    const Json* reason = data.is_object() ? data.find("reason") : nullptr;
    if (reason != nullptr && reason->is_object() && reason->get_string("kind") == "aborted") {
      const Json* inner = reason->find("reason");
      keep = inner != nullptr && inner->is_object() && inner->get_string("kind") == "disposed";
    }
    if (keep) return false;
    return Mark(session_id, [](const std::optional<RunningMarker>&) {
      return std::optional<RunningMarker>();
    });
  }
  if (event_type == "session/title") {
    // 原版 :243-246：已有标记才更新标题；没有标记不凭空创建。
    const std::string new_title = data.is_object() ? data.get_string("title") : std::string();
    return Mark(session_id, [&](const std::optional<RunningMarker>& current)
                   -> std::optional<RunningMarker> {
      if (!current.has_value()) return std::nullopt;
      RunningMarker next = *current;
      if (!new_title.empty()) next.title = new_title;
      return std::optional<RunningMarker>(std::move(next));
    });
  }
  return false;
}

bool Scheduler::Mark(const std::string& session_id,
                     const std::function<std::optional<RunningMarker>(
                         const std::optional<RunningMarker>&)>& next) {
  std::optional<RunningMarker> current;
  auto it = markers_.find(session_id);
  if (it != markers_.end()) current = it->second;
  std::optional<RunningMarker> computed = next(current);
  // 原版 :407-418：未变化不写；undefined 且原本也没有 -> 不写。
  if (computed.has_value()) {
    if (current.has_value() && current->title == computed->title &&
        current->awaiting_decision == computed->awaiting_decision) {
      return false;
    }
    markers_[session_id] = *computed;
    return true;
  }
  if (!current.has_value()) return false;
  markers_.erase(session_id);
  return true;
}

std::vector<std::string> Scheduler::Decide(const std::vector<std::string>& resume,
                                           const std::vector<std::string>& dismiss,
                                           const std::vector<std::string>& acknowledge) {
  // 原版 :206-209：关闭旧报告。
  for (const std::string& run_id : acknowledge) earlier_.erase(run_id);
  std::vector<std::string> queued;
  // 原版 :210-216：待决定的会话 -> queued，标记只留 title（清 awaitingDecision）。
  for (const std::string& session_id : resume) {
    auto it = items_.find(session_id);
    if (it == items_.end() || it->second.status != ItemStatus::kAwaitingDecision) continue;
    it->second.status = ItemStatus::kQueued;
    Mark(session_id, [](const std::optional<RunningMarker>& current) {
      return std::optional<RunningMarker>(Titled(current ? current->title : std::nullopt));
    });
    queue_.push_back(session_id);
    queued.push_back(session_id);
  }
  // 原版 :217-221：待决定的忘记；已结束的从本次报告移除。其他状态忽略。
  for (const std::string& session_id : dismiss) {
    auto it = items_.find(session_id);
    if (it == items_.end()) continue;
    if (it->second.status == ItemStatus::kAwaitingDecision) {
      Forget(session_id);
    } else if (IsTerminal(it->second.status)) {
      items_.erase(it);
    }
  }
  SaveReport();
  return queued;
}

std::vector<std::string> Scheduler::Pump() {
  std::vector<std::string> started;
  // 原版 :275-285：并发上限内逐个取出队列。
  while (static_cast<int>(workers_.size()) < config_.concurrency) {
    if (queue_.empty()) break;
    const std::string session_id = queue_.front();
    queue_.erase(queue_.begin());
    workers_.insert(session_id);
    started.push_back(session_id);
  }
  return started;
}

std::vector<std::string> Scheduler::FinishWorker(const std::string& session_id) {
  workers_.erase(session_id);
  return Pump();
}

bool Scheduler::BeginResume(const std::string& session_id) {
  // 原版 :288-290：排队期间已有回合开始的会话，条目已被 observe 删掉。
  auto it = items_.find(session_id);
  if (it == items_.end() || it->second.status != ItemStatus::kQueued) return false;
  it->second.status = ItemStatus::kResuming;
  return true;
}

bool Scheduler::Superseded(const std::string& session_id, bool already_running) const {
  // 原版 :297：停止中、已被别人续上、或它已经在跑。
  return continued_.count(session_id) > 0 || already_running;
}

bool Scheduler::ApplyResumeReport(const std::string& session_id, const ResumeReport& report) {
  // 返回值只表示「状态确实变了，调用方应落盘」；下面每个终态分支都会 SaveReport，
  // 所以不需要单独的 markers_changed 标记（旧版留着但从未被读）。
  switch (report.outcome) {
    case ResumeOutcome::kSkipped:
      // 原版 :318-320：只从视图移除，标记留在下次启动。
      items_.erase(session_id);
      break;
    case ResumeOutcome::kFinished:
      // 原版 :321-323：陈旧标记 -> forget()（既移出视图又删标记）。
      Forget(session_id);
      // 条目已经不存在，不能再走下面的 items_[session_id]，否则会凭空重建一个。
      return true;
    case ResumeOutcome::kUnarmed:
      // 原版 :324-326：标记留着，候选标失败。
      items_[session_id].status = ItemStatus::kFailed;
      items_[session_id].error = std::string("the restoration start could not be stored");
      items_[session_id].error_code.reset();
      // 报告条目新增，下面的 SaveReport 会让调用方落盘。
      break;
    case ResumeOutcome::kDelivered:
      // 原版 :327-328。
      items_[session_id].status = ItemStatus::kResumed;
      break;
    case ResumeOutcome::kFailed:
      // 原版 :344-352：失败留在卡片与报告里，不重试。
      items_[session_id].status = ItemStatus::kFailed;
      items_[session_id].error = report.error;
      items_[session_id].error_code = report.error_code;
      break;
    case ResumeOutcome::kUnsaved:
      // 原版 :329-334：继续消息可能没写进存储，但回合照跑。
      items_[session_id].status = ItemStatus::kResumed;
      items_[session_id].error =
          "session persistence did not acknowledge the continuation message of session \"" +
          session_id + "\"";
      items_[session_id].error_code = std::string(kUnflushedCode);
      break;
  }
  // 只有终态才有报告条目；条目可能在上面被删掉，所以按 find 读而不是 operator[]。
  const auto it = items_.find(session_id);
  if (it != items_.end() && IsTerminal(it->second.status)) SaveReport();
  return true;
}

void Scheduler::SetTerminal(const std::string& session_id, ItemStatus status,
                            std::optional<std::string> error,
                            std::optional<std::string> error_code) {
  Item& item = items_[session_id];
  item.session_id = session_id;
  item.status = status;
  item.error = std::move(error);
  item.error_code = std::move(error_code);
  if (IsTerminal(status)) SaveReport();
}

bool Scheduler::SaveReport() {
  // 原版 :382-394：只收本次运行的已结束条目；没有就删报告。
  RunReport report;
  report.started_at = started_at_;
  for (const auto& kv : items_) {
    if (!IsTerminal(kv.second.status)) continue;
    ReportItem entry;
    entry.session_id = kv.second.session_id;
    entry.title = kv.second.title;
    entry.status = kv.second.status;
    entry.error = kv.second.error;
    entry.error_code = kv.second.error_code;
    report.items.push_back(std::move(entry));
  }
  if (report.items.empty()) {
    if (earlier_.erase(run_id_) == 0) return false;
    return true;
  }
  earlier_[run_id_] = std::move(report);
  return true;
}

bool Scheduler::Forget(const std::string& session_id) {
  items_.erase(session_id);
  return Mark(session_id, [](const std::optional<RunningMarker>&) {
    return std::optional<RunningMarker>();
  });
}

Json Scheduler::View() const {
  // 原版 types.ts:74-84 的 SessionAutoResumeView。
  JsonArray items;
  for (const auto& kv : items_) {
    JsonObject item;
    item.emplace_back("sessionId", Json(kv.second.session_id));
    PutOptional(&item, "title", kv.second.title);
    item.emplace_back("status", Json(std::string(StatusName(kv.second.status))));
    PutOptional(&item, "error", kv.second.error);
    PutOptional(&item, "errorCode", kv.second.error_code);
    items.push_back(Json(JsonObject(std::move(item))));
  }
  // 原版 :450-452：旧报告按 startedAt 升序。
  std::vector<std::pair<std::string, const RunReport*>> ordered;
  for (const auto& kv : earlier_) ordered.emplace_back(kv.first, &kv.second);
  std::sort(ordered.begin(), ordered.end(), [](const auto& a, const auto& b) {
    return a.second->started_at < b.second->started_at;
  });
  JsonArray earlier;
  for (const auto& entry : ordered) {
    JsonObject run;
    run.emplace_back("runId", Json(entry.first));
    run.emplace_back("startedAt", Json(entry.second->started_at));
    JsonArray report_items;
    for (const ReportItem& item : entry.second->items) {
      JsonObject row;
      row.emplace_back("sessionId", Json(item.session_id));
      PutOptional(&row, "title", item.title);
      row.emplace_back("status", Json(std::string(StatusName(item.status))));
      PutOptional(&row, "error", item.error);
      PutOptional(&row, "errorCode", item.error_code);
      report_items.push_back(Json(JsonObject(std::move(row))));
    }
    run.emplace_back("items", Json(std::move(report_items)));
    earlier.push_back(Json(JsonObject(std::move(run))));
  }
  JsonObject view;
  view.emplace_back("previousRun", Json(std::string(PreviousRunName(previous_run_))));
  view.emplace_back("selectionLimit", Json(static_cast<std::int64_t>(config_.selection_limit)));
  view.emplace_back("items", Json(std::move(items)));
  view.emplace_back("earlierRuns", Json(std::move(earlier)));
  return Json(JsonObject(std::move(view)));
}

}  // namespace autoresume
}  // namespace dsh
