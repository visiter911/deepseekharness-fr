// SPDX-License-Identifier: Apache-2.0
// tools/r2h_auto_resume_probe.cc —— 批次3 会话自动续跑的纯逻辑探针。
//
// 只测 src/autoresume/（状态机 + 日志扫描 + 存储），不碰 Engine、不需要 quickjs：
// 每一项对拍原版 packages/experimental/session-auto-resume/src/index.ts 与
// src/domain.ts 的对应行（注释里写明）。
#include <cstdint>
#include <cstdio>
#include <map>
#include <optional>
#include <string>
#include <vector>

#include "dsh/autoresume/log_scan.h"
#include "dsh/autoresume/scheduler.h"
#include "dsh/autoresume/state.h"
#include "dsh/autoresume/storage.h"
#include "dsh/autoresume/watch_frame.h"
#include "dsh/core/json.h"

namespace {

int g_failed = 0;

void Check(bool ok, const char* what) {
  if (!ok) {
    ++g_failed;
    std::printf("FAIL %s\n", what);
  } else {
    std::printf("ok   %s\n", what);
  }
}

dsh::Json Turn(const char* type) {
  dsh::Json event(dsh::JsonObject{});
  event["type"] = dsh::Json(std::string(type));
  return event;
}

dsh::Json TurnEnd(const char* kind, const char* inner) {
  dsh::Json event(dsh::JsonObject{});
  event["type"] = dsh::Json(std::string("turn/end"));
  dsh::Json reason(dsh::JsonObject{});
  reason["kind"] = dsh::Json(std::string(kind));
  if (inner != nullptr) {
    dsh::Json inner_reason(dsh::JsonObject{});
    inner_reason["kind"] = dsh::Json(std::string(inner));
    reason["reason"] = std::move(inner_reason);
  }
  event["data"] = dsh::Json(dsh::JsonObject{{std::string("reason"), std::move(reason)}});
  return event;
}

}  // namespace

int main() {
  using dsh::autoresume::Config;
  using dsh::autoresume::ItemStatus;
  using dsh::autoresume::LatestTurn;
  using dsh::autoresume::Policy;
  using dsh::autoresume::PreviousRun;
  using dsh::autoresume::RunningMarker;
  using dsh::autoresume::Scheduler;

  std::printf("== rc2 session-auto-resume 纯逻辑对拍 ==\n");

  // ---- domain.ts:15 续跑文本 / :21 错误码 ----
  Check(std::string(dsh::autoresume::kContinuationText).rfind(
            "The Harness was restarted while you were working in this session.", 0) ==
            0,
        "CONTINUATION_TEXT 以原版开头逐字一致");
  Check(std::string(dsh::autoresume::kUnflushedCode) == "SESSION_AUTO_RESUME_UNFLUSHED",
        "UNFLUSHED_CODE 逐字");

  // ---- domain.ts:89-94 / :114-116 wasInterrupted ----
  {
    Check(dsh::autoresume::WasInterrupted(LatestTurn::kOpen), "未结束算被中断");
    Check(dsh::autoresume::WasInterrupted(LatestTurn::kInterrupted), "interrupted 算被中断");
    Check(!dsh::autoresume::WasInterrupted(LatestTurn::kEnded), "已结束不算");
    Check(!dsh::autoresume::WasInterrupted(LatestTurn::kNone), "没回合不算");
  }
  {
    std::vector<dsh::Json> events;
    events.push_back(Turn("turn/start"));
    dsh::autoresume::SessionScan scan = dsh::autoresume::ScanSessionEvents(events);
    Check(scan.latest_turn == LatestTurn::kOpen, "turn/start -> open");
    events.push_back(TurnEnd("aborted", "disposed"));
    scan = dsh::autoresume::ScanSessionEvents(events);
    Check(scan.latest_turn == LatestTurn::kInterrupted, "aborted+disposed -> interrupted");
    events.push_back(Turn("turn/start"));
    events.push_back(TurnEnd("completed", nullptr));
    scan = dsh::autoresume::ScanSessionEvents(events);
    Check(scan.latest_turn == LatestTurn::kEnded, "completed -> ended");
    Check(!dsh::autoresume::WasInterrupted(scan.latest_turn), "最近回合已结束 => 不续跑");
  }
  {
    // 标题：更晚的 session/title 覆盖；aborted(user) 也算结束（原版 :93）。
    std::vector<dsh::Json> events;
    dsh::Json t1(dsh::JsonObject{});
    t1["type"] = dsh::Json(std::string("session/title"));
    t1["data"] = dsh::Json(dsh::JsonObject{{std::string("title"), dsh::Json(std::string("旧标题"))}});
    events.push_back(t1);
    dsh::Json t2 = t1;
    t2["data"] = dsh::Json(dsh::JsonObject{{std::string("title"), dsh::Json(std::string("新标题"))}});
    events.push_back(t2);
    events.push_back(TurnEnd("aborted", "user"));
    dsh::autoresume::SessionScan scan = dsh::autoresume::ScanSessionEvents(events);
    Check(scan.title.has_value() && *scan.title == "新标题", "标题取最新");
    Check(scan.latest_turn == LatestTurn::kEnded, "aborted(user) 算已结束");
  }

  // ---- index.ts:254-273 启动扫描 + 策略 ----
  {
    Config config;  // policy=resume, unsettledPolicy=ask, concurrency=2, selectionLimit=10
    Scheduler s(config, 1000, "run-1");
    std::map<std::string, RunningMarker> markers;
    RunningMarker m;
    markers["s1"] = m;
    markers["s2"] = m;
    const std::vector<std::string> queued =
        s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    Check(queued.size() == 2 && queued[0] == "s1" && queued[1] == "s2", "settled+resume -> 全部排队");
    Check(s.items().size() == 2, "两个候选都在视图里");
    Check(s.items().at("s1").status == ItemStatus::kQueued, "resume 策略状态是 queued");
  }
  {
    Config config;
    Scheduler s(config, 1000, "run-2");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    const std::vector<std::string> queued =
        s.StartScan(PreviousRun::kUnsettled, markers, nullptr, nullptr);
    Check(queued.empty(), "unsettled+ask -> 不自动续跑");
    Check(s.items().at("s1").status == ItemStatus::kAwaitingDecision, "ask -> awaiting-decision");
    Check(s.markers().at("s1").awaiting_decision, "ask 时标记记 awaitingDecision");
  }
  {
    Config config;
    Scheduler s(config, 1000, "run-3");
    std::map<std::string, RunningMarker> markers;
    RunningMarker pending;
    pending.awaiting_decision = true;  // 上次就待决定，这次策略是 resume
    markers["s1"] = pending;
    const std::vector<std::string> queued =
        s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    Check(queued.empty() && s.items().at("s1").status == ItemStatus::kAwaitingDecision,
          "上次待决定 + 本次 resume -> 仍然再问（:260）");
  }
  {
    Config config;
    config.policy = Policy::kOff;
    Scheduler s(config, 1000, "run-4");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    Check(s.markers().find("s1") == s.markers().end(), "off -> 启动时忘记（:261-263）");
    Check(s.items().empty(), "off 不进视图");
  }
  {
    // :257 仍在本进程运行的跳过且保留标记。
    Config config;
    Scheduler s(config, 1000, "run-5");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    bool (*running)(const std::string&, void*) = [](const std::string& id, void*) {
      return id == "s1";
    };
    s.StartScan(PreviousRun::kSettled, markers, running, nullptr);
    Check(s.markers().count("s1") == 1, "在跑的会话保留标记");
    Check(s.items().empty(), "在跑的会话不进候选");
  }

  // ---- index.ts:227-247 observe ----
  {
    Config config;
    Scheduler s(config, 1000, "run-6");
    Check(!s.Observe("sub", true, "turn/start", dsh::Json(), std::nullopt),
          "subagent 会话从不标记（:228）");
    Check(s.Observe("s1", false, "turn/start", dsh::Json(), std::optional<std::string>("标题")),
          "turn/start 写标记");
    Check(s.markers().at("s1").title.has_value(), "标记带本轮标题");
    Check(s.Observe("s1", false, "turn/end",
                    dsh::Json(dsh::JsonObject{{std::string("reason"),
                                               dsh::Json(dsh::JsonObject{{std::string("kind"),
                                                                          dsh::Json(std::string("completed"))}})}}),
                    std::nullopt),
          "turn/end(completed) 删标记");
    Check(s.markers().empty(), "标记已删");
    // aborted + disposed：保留（那是崩溃/释放的中断）。
    s.Observe("s2", false, "turn/start", dsh::Json(), std::nullopt);
    dsh::Json disposed(dsh::JsonObject{});
    disposed["reason"] = dsh::Json(dsh::JsonObject{
        {std::string("kind"), dsh::Json(std::string("aborted"))},
        {std::string("reason"),
         dsh::Json(dsh::JsonObject{{std::string("kind"), dsh::Json(std::string("disposed"))}})}});
    const bool changed = s.Observe("s2", false, "turn/end", disposed, std::nullopt);
    Check(!changed && s.markers().count("s2") == 1, "turn/end(aborted+disposed) 保留标记");
    // session/title 只在已有标记时更新。
    s.Observe("s3", false, "session/title",
              dsh::Json(dsh::JsonObject{{std::string("title"), dsh::Json(std::string("新"))}}),
              std::nullopt);
    Check(s.markers().count("s3") == 0, "无标记时 title 不凭空建标记");
    s.Observe("s2", false, "session/title",
              dsh::Json(dsh::JsonObject{{std::string("title"), dsh::Json(std::string("改名"))}}),
              std::nullopt);
    Check(s.markers().at("s2").title.has_value() && *s.markers().at("s2").title == "改名",
          "session/title 更新已有标记的标题（:243-246）");
  }

  // ---- index.ts:275-285 pump 并发上限 ----
  {
    Config config;
    Scheduler s(config, 1000, "run-7");
    std::map<std::string, RunningMarker> markers;
    for (const char* id : {"a", "b", "c"}) markers[id] = RunningMarker();
    s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    const std::vector<std::string> started = s.Pump();
    Check(started.size() == 2, "concurrency=2 一次只起两个");
    Check(s.worker_count() == 2, "两个 worker 在跑");
    const std::vector<std::string> next = s.FinishWorker("a");
    Check(next.size() == 1 && next[0] == "c", "worker 结束再 pump 出第三个");
    Check(s.queue_empty(), "三个都已被取走");
  }

  // ---- index.ts:204-225 decide ----
  {
    Config config;
    Scheduler s(config, 1000, "run-8");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kUnsettled, markers, nullptr, nullptr);  // ask -> 待决定
    const std::vector<std::string> queued = s.Decide({"s1"}, {"other"}, {});
    Check(queued.size() == 1 && queued[0] == "s1", "resume 生效：待决定 -> queued");
    Check(s.items().at("s1").status == ItemStatus::kQueued, "状态 queued");
    Check(!s.markers().at("s1").awaiting_decision, "decide 后清 awaitingDecision（:214）");
    Check(s.markers().count("other") == 0, "dismiss 一个不存在的 id 是空操作");
  }
  {
    Config config;
    Scheduler s(config, 1000, "run-9");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kUnsettled, markers, nullptr, nullptr);
    s.Decide({}, {"s1"}, {});  // ask -> 忘记
    Check(s.items().empty() && s.markers().empty(), "dismiss 待决定 -> 忘记（:218-219）");
  }
  {
    // 已结束条目：dismiss 只从本次报告移除，不动存储标记。
    Config config;
    Scheduler s(config, 1000, "run-10");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    s.BeginResume("s1");
    s.ApplyResumeReport("s1", dsh::autoresume::ResumeReport{
                                    .outcome = dsh::autoresume::ResumeOutcome::kDelivered});
    Check(s.items().at("s1").status == ItemStatus::kResumed, "delivered -> resumed");
    s.Decide({}, {"s1"}, {});
    Check(s.items().count("s1") == 0, "dismiss 已结束条目 -> 移出本次报告（:220）");
  }

  // ---- index.ts:287-356 恢复结局 ----
  {
    Config config;
    Scheduler s(config, 1000, "run-11");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    s.BeginResume("s1");
    // unsaved：继续消息可能没保存（:329-334）。
    s.ApplyResumeReport("s1", dsh::autoresume::ResumeReport{
                                    .outcome = dsh::autoresume::ResumeOutcome::kUnsaved});
    Check(s.items().at("s1").status == ItemStatus::kResumed &&
              s.items().at("s1").error_code.has_value() &&
              *s.items().at("s1").error_code == "SESSION_AUTO_RESUME_UNFLUSHED",
          "unsaved -> resumed + SESSION_AUTO_RESUME_UNFLUSHED");
  }
  {
    Config config;
    Scheduler s(config, 1000, "run-12");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    s.BeginResume("s1");
    s.ApplyResumeReport("s1", dsh::autoresume::ResumeReport{
                                    .outcome = dsh::autoresume::ResumeOutcome::kFinished});
    Check(s.markers().empty(), "finished -> 忘记标记（:321-323）");
    Check(s.items().count("s1") == 0, "finished -> 候选也移出（Forget）");
  }
  {
    Config config;
    Scheduler s(config, 1000, "run-13");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    s.StartScan(PreviousRun::kSettled, markers, nullptr, nullptr);
    s.BeginResume("s1");
    dsh::autoresume::ResumeReport failed;
    failed.outcome = dsh::autoresume::ResumeOutcome::kFailed;
    failed.error = "busy";
    failed.error_code = "session/agent-busy";
    s.ApplyResumeReport("s1", failed);
    Check(s.items().at("s1").status == ItemStatus::kFailed, "failed 留在卡片里");
    // M2：失败码原样上报（agent-busy 就报 agent-busy，不伪装成 session/not-found），
    // 且在 View 里作为 errorCode 键出现，供卡片本地化。
    Check(s.items().at("s1").error_code.has_value() &&
              *s.items().at("s1").error_code == "session/agent-busy",
          "agent-busy 按真实码上报（M2）");
    const dsh::Json view = s.View();
    const dsh::Json& row = view.find("items")->array()[0];
    Check(row.get_string("errorCode") == "session/agent-busy", "View 帧里带 errorCode");
  }

  // ---- types.ts:74-84 帧形状 ----
  {
    Config config;
    Scheduler s(config, 1000, "run-14");
    std::map<std::string, RunningMarker> markers;
    RunningMarker m;
    m.title = std::string("带标题");
    markers["s1"] = m;
    s.StartScan(PreviousRun::kUnsettled, markers, nullptr, nullptr);
    const dsh::Json view = s.View();
    Check(view.get_string("previousRun") == "unsettled", "previousRun 键");
    Check(view.find("selectionLimit")->as_int64(0) == 10, "selectionLimit 默认 10");
    Check(view.find("items")->is_array() && view.find("items")->array().size() == 1,
          "items 数组");
    const dsh::Json& item = view.find("items")->array()[0];
    Check(item.get_string("sessionId") == "s1" && item.get_string("status") == "awaiting-decision",
          "条目字段 sessionId/status");
    Check(item.get_string("title") == "带标题", "条目带 title");
    Check(view.find("earlierRuns")->is_array(), "earlierRuns 键");
  }

  // ---- index.ts:204-225 decide（端点 SessionAutoResumeDecide 的状态机一半）----
  // 端点在持 auto_resume_mu_ 之后调的就是这里；它只动状态机的表，
  // persist/publish/pump 由端点负责（r2m 修复的另一半不在本探针范围）。
  {
    Config config;
    config.unsettled_policy = Policy::kAsk;
    Scheduler s(config, 1000, "run-15");
    std::map<std::string, RunningMarker> markers;
    markers["s1"] = RunningMarker();
    markers["s2"] = RunningMarker();
    s.StartScan(PreviousRun::kUnsettled, markers, nullptr, nullptr);
    Check(s.items().at("s1").status == ItemStatus::kAwaitingDecision, "两条都待决定");
    // resume：待决定的 -> queued 并进队列，标记只保留 title（:210-216）。
    const std::vector<std::string> queued = s.Decide({"s1"}, {}, {});
    Check(queued.size() == 1 && queued[0] == "s1", "resume -> 入队并回队列");
    Check(s.items().at("s1").status == ItemStatus::kQueued, "状态变 queued");
    Check(!s.markers().at("s1").awaiting_decision, "标记清掉 awaitingDecision");
    // 已不在待决定（queued）的会话再 resume：忽略（:212 continue）。
    Check(s.Decide({"s1"}, {}, {}).empty(), "非待决定的 resume 忽略，不重复入队");
    // dismiss：待决定的 -> 忘记（标记与候选一起消失，:219-221）。
    (void)s.Decide({}, {"s2"}, {});
    Check(s.markers().count("s2") == 0, "dismiss 待决定 -> 标记删除");
    Check(s.items().count("s2") == 0, "dismiss 待决定 -> 候选移除");
    // dismiss：已结束（resumed）的 -> 从本次报告移除（:220-221 的另一个分支）。
    s.BeginResume("s1");
    dsh::autoresume::ResumeReport delivered;
    delivered.outcome = dsh::autoresume::ResumeOutcome::kDelivered;
    s.ApplyResumeReport("s1", delivered);
    Check(s.items().at("s1").status == ItemStatus::kResumed, "resumed 留在报告里");
    (void)s.Decide({}, {"s1"}, {});
    Check(s.items().count("s1") == 0, "dismiss 已结束 -> 从本次报告移除");
  }
  {
    // acknowledge：关闭上一次运行的报告（只有养过 earlierRuns 才可能命中）。
    Config config;
    Scheduler s(config, 1000, "run-16");
    s.ReplaceEarlierRuns({});
    Check(s.Decide({}, {}, {"no-such-run"}).empty(), "acknowledge 未知 runId 忽略");
    Check(s.View().find("earlierRuns")->array().empty(), "earlierRuns 仍为空");
  }
  // ---- watch 帧必带各自的 streamId（1.9.13 回归：缺 streamId 客户端整帧丢弃）----
  {
    const dsh::Json view = dsh::Json(dsh::JsonObject{{std::string("previousRun"),
                                                      dsh::Json(std::string("settled"))}});
    const dsh::Json a = dsh::autoresume::BuildWatchFrame("autoresume-1", view);
    const dsh::Json b = dsh::autoresume::BuildWatchFrame("autoresume-2", view);
    Check(a.get_string("type") == "item", "watch 帧 type=item");
    Check(a.get_string("streamId") == "autoresume-1", "首帧/发布帧带本流 streamId");
    Check(b.get_string("streamId") == "autoresume-2", "不同 watcher 的 streamId 各自不同");
    Check(a.get_string("streamId") != b.get_string("streamId"), "两条帧的 streamId 不相等");
    const dsh::Json* av = a.find("value");
    const dsh::Json* bv = b.find("value");
    Check(av != nullptr && bv != nullptr && av != bv, "每条帧各自持有 value（不共用对象）");
    Check(av != nullptr && av->get_string("type") == "session-auto-resume", "value.type 不变");
    Check(av != nullptr && av->find("view") != nullptr, "value.view 存在");
    Check(av != nullptr && av->find("view")->get_string("previousRun") == "settled", "view 内容透传");
    const dsh::Json end = dsh::autoresume::BuildWatchEndFrame("autoresume-1");
    Check(end.get_string("type") == "end" && end.get_string("streamId") == "autoresume-1",
          "end 帧形状不变（type=end + streamId）");
    Check(end.find("value") == nullptr, "end 帧没有 value");
  }
  std::printf("\n%s: failed=%d\n", g_failed == 0 ? "PASS" : "FAIL", g_failed);
  return g_failed == 0 ? 0 : 1;
}