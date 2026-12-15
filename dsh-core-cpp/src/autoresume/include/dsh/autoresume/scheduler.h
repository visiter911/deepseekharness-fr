// SPDX-License-Identifier: Apache-2.0
// src/autoresume/include/dsh/autoresume/scheduler.h —— 自动续跑的状态与转换。
//
// 逐条对照原版 rc2 session-auto-resume/src/index.ts:227-456。本类**不做 IO**：
// 存储读写、会话恢复、推帧都由调用方（Engine）注入，因此下面每个方法都是
// 同步、可重入的纯状态转换，可以用单测逐条钉住。
#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "dsh/autoresume/state.h"

namespace dsh {
namespace autoresume {

/// 一次恢复尝试的结局（原版 index.ts:292-317 的 outcome）。
enum class ResumeOutcome {
  /// 有人先开始了回合 / 服务正在停止：什么都不做，标记留给下次启动。
  kSkipped,
  /// 最近的回合其实已经结束（陈旧标记）：忘记它。
  kFinished,
  /// 「未稳定」状态没能写进存储：不发送续跑消息，标记留着。
  kUnarmed,
  /// 续跑消息已发送且被持久化确认。
  kDelivered,
  /// 续跑消息已发送但持久化没有确认（带 kUnflushedCode）。
  kUnsaved,
  /// 恢复本身失败（原版 :335-352 的 catch 分支）：错误码与说明一并带出。
  kFailed,
};

/// 恢复结果（原版 index.ts:287-356 的 try/catch 归一之后）。
struct ResumeReport {
  ResumeOutcome outcome = ResumeOutcome::kSkipped;
  /// 失败码（原版 codeOf(error)，例如 session/not-found、session/agent-busy）。
  std::optional<std::string> error_code;
  /// 人读的错误说明（原版 error.message）。
  std::optional<std::string> error;
};

/// 会话自动续跑的内存状态机（原版 SessionAutoResume 去掉 IO 之后的部分）。
class Scheduler final {
 public:
  /// @param config 已校验的配置（policy/unsettledPolicy/settleMs/concurrency/selectionLimit）。
  /// @param started_at 本次 Host 运行起点（epoch ms，原版 index.ts:108 的 Date.now()）。
  /// @param run_id 本次运行的报告 id（原版 index.ts:107）。
  explicit Scheduler(Config config, std::int64_t started_at, std::string run_id);

  /// 原版 index.ts:129-167 的 init 结尾：设好上一次运行的结论并扫描标记。
  /// @param previous_run 上一次 Host 进程是 settled 还是 unsettled。
  /// @param markers 存储里的运行标记（按插入顺序，即原版 Map 的迭代顺序）。
  /// @param special_case_is_running 判定「这个会话还在本进程里跑」：为真则保留标记并跳过。
  /// @returns 本次运行要恢复的会话（按队列顺序）。
  std::vector<std::string> StartScan(PreviousRun previous_run,
                                     std::map<std::string, RunningMarker> markers,
                                     bool (*is_running)(const std::string&, void*), void* user);

  /// 原版 index.ts:227-247 的 observe：一个会话事件对标记的影响。
  /// @param session_id 会话 id。
  /// @param is_subagent header.origin == 'subagent'（从不标记，:228）。
  /// @param event_type 事件类型。
  /// @param data 事件 data。
  /// @param title 现在该会话的最新标题（原版 :239 的 turns.stateOf(session).title）。
  /// @returns true 表示标记表被改动（调用方据此落盘）。
  bool Observe(const std::string& session_id, bool is_subagent, const std::string& event_type,
               const Json& data, const std::optional<std::string>& title);

  /// 原版 index.ts:204-225 的 decide：应用一条用户决定。
  /// @param resume 待决定的会话：状态落为 queued 并进队列，标记只保留 title。
  /// @param dismiss 待决定的会话：忘记（删标记）；已结束（resumed/failed）的：从本次报告移除。
  /// @param acknowledge 要关闭的旧运行报告 id。
  /// @returns 本次新排进队列的会话（调用方据此 pump）。
  std::vector<std::string> Decide(const std::vector<std::string>& resume,
                                  const std::vector<std::string>& dismiss,
                                  const std::vector<std::string>& acknowledge);

  /// 原版 index.ts:275-285 的 pump：按并发上限取出待排队会话。
  std::vector<std::string> Pump();

  /// 一个 worker 结束（原版 pump 的 finally：从 workers 集合删掉并再 pump）。
  /// @returns 结束后可以继续 pump 出来的会话。
  std::vector<std::string> FinishWorker(const std::string& session_id);

  /// 排队中的会话即将开始恢复（原版 index.ts:289-290）。
  /// @returns true 表示它仍是 queued（可以继续恢复）；false 表示已被别人取走。
  bool BeginResume(const std::string& session_id);

  /// 应用一次恢复结果（原版 index.ts:318-355）。
  /// @returns true 表示标记表被改动（调用方据此落盘）与报告需要保存。
  bool ApplyResumeReport(const std::string& session_id, const ResumeReport& report);

  /// 原版 index.ts:353-355 的 finally：清掉「被别的东西继续了」的记录。
  void EndResume(const std::string& session_id) { continued_.erase(session_id); }

  /// 原版 index.ts:297 的 superseded()：正在停止、会话已被别人续上、或它已在跑。
  bool Superseded(const std::string& session_id, bool already_running) const;

  /// 标记表（要落盘的完整快照）。
  const std::map<std::string, RunningMarker>& markers() const noexcept { return markers_; }
  /// 启动时装入的旧运行报告（原版 :156 从存储读出的未关闭报告）。
  void ReplaceEarlierRuns(std::map<std::string, RunReport> runs) {
    earlier_ = std::move(runs);
  }
  /// 旧运行报告（按 id；publish 时按 startedAt 升序）。
  const std::map<std::string, RunReport>& earlier_runs() const noexcept { return earlier_; }
  /// 本次运行的候选（原版 items）。
  const std::map<std::string, Item>& items() const noexcept { return items_; }
  /// 本次运行起点。
  std::int64_t started_at() const noexcept { return started_at_; }
  /// 本次运行报告 id。
  const std::string& run_id() const noexcept { return run_id_; }
  /// 未决的恢复 worker 数（并发上限判据）。
  std::size_t worker_count() const noexcept { return workers_.size(); }
  /// 是否还有排队中的会话。
  bool queue_empty() const noexcept { return queue_.empty(); }
  /// 存储里是否还有未结束的标记（决定是否继续落盘）。
  bool HasMarkers() const noexcept { return !markers_.empty(); }

  /// 原版 index.ts:373-384 的 update + saveReport 的组合：把一个候选改成终态。
  void SetTerminal(const std::string& session_id, ItemStatus status,
                   std::optional<std::string> error, std::optional<std::string> error_code);

  /// 原版 index.ts:382-394 的 saveReport：本次运行的已结束条目，空则删除报告。
  /// @returns true 表示有变化需要落盘。
  bool SaveReport();

  /// 原版 index.ts:396-400 的 forget：从视图移除并删掉标记。
  /// @returns true 表示标记表被改动。
  bool Forget(const std::string& session_id);

  /// 原版 index.ts:407-418 的 mark：按 next(current) 计算的新标记改写，未变化则不写。
  /// @param next 返回 nullopt 表示删除标记。
  /// @returns true 表示标记表被改动。
  bool Mark(const std::string& session_id,
            const std::function<std::optional<RunningMarker>(
                const std::optional<RunningMarker>&)>& next);

  /// 原版 index.ts:75-80 / :239 / :245 的 titled()：没有标题就是空标记。
  static RunningMarker Titled(const std::optional<std::string>& title);

  /// 完整帧（原版 types.ts:74-84 的 SessionAutoResumeView）。
  Json View() const;

  Config config() const noexcept { return config_; }
  /// 本次运行的候选快照（供调用方拼帧）。
  const std::map<std::string, Item>& all_items() const noexcept { return items_; }

 private:
  Config config_;
  std::int64_t started_at_ = 0;
  std::string run_id_;
  PreviousRun previous_run_ = PreviousRun::kSettled;
  std::map<std::string, RunningMarker> markers_;
  std::map<std::string, RunReport> earlier_;
  std::map<std::string, Item> items_;
  std::vector<std::string> queue_;
  std::set<std::string> workers_;
  /// 正在恢复、且「别人开始了一个 turn」的会话（原版 continued，:106）。
  std::set<std::string> continued_;
  /// 本进程里仍在跑的会话（scan 跳过的那些，原版 :257）。
  std::set<std::string> running_in_process_;
};

}  // namespace autoresume
}  // namespace dsh
