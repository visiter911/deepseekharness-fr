// SPDX-License-Identifier: Apache-2.0
// src/schedule/include/dsh/schedule/scheduler.h —— 定时任务的触发线程。
//
// 设计约束：
//   * 触发是「到点查一次」的拉模型：线程不持有任务表，每轮向 ScheduleStore
//     要 DueTasks，因此进程重启、任务没落盘、时钟漂移都不会让内存状态与磁盘分叉；
//   * Stop() 必须能被重复调用、也能在 fire 钩子里被调用（客户端在钩子里关流很常见），
//     所以用标志 + condition_variable 唤醒线程，而不是 sleep_for；
//   * 投递失败的分级（重试 / 丢弃）由钩子决定，Scheduler 只负责「连续失败太多次就收口」，
//     这样业务侧不必自己记住每条任务失败了几次。
#pragma once

#include <condition_variable>
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>

#include "dsh/schedule/store.h"

namespace dsh::schedule {

/// 一次触发的结果。语义与 store 的状态机解耦：调度器只按这三档推进。
enum class FireOutcome {
  kOk,     ///< 投递成功：推进到下一次触发时刻
  kRetry,  ///< 暂时失败（如宿主不在线）：本轮不推进，下个 tick 再试；
           ///< 连续失败到上限会收口成 kDrop
  kDefer,  ///< 本轮不投递、不推进、也不计失败次数：等下个 tick 再判断。
           ///< 用于「目标当前不可投递但任务不该被结束」的情况 —— 归档的
           ///< 会话、绑定的会话暂时不存在（原版 runtime.ts:428-431 抛
           ///< schedule/target-archived 后任务保持 armed，用户取消归档就恢复）。
  kDrop,   ///< 终态失败：任务结束，不再触发
};

/// 投递钩子。由上层注入（会话投递、水合、日志都挂在这里）。
struct SchedulerHooks {
  /// 触发一次任务。可能抛异常，Scheduler 会当作 kDrop 吞掉并继续下一个任务。
  std::function<FireOutcome(const Task& task)> fire;
};

/// 后台调度器：每 1 秒 TickOnce() 一次。
///
/// **平台限制**：手机上进程被系统杀死后定时任务不会执行——没有常驻进程时
/// 没有人跑这个线程，也没有系统级闹钟可用。恢复执行只能等下次进程被拉起时
/// 由 DueTasks 补触发（错过的那次不会补投多次）。这是平台限制，不是实现缺陷。
class Scheduler final {
 public:
  /// @param store 任务表；不可为 nullptr（为 nullptr 时 TickOnce 空转）。
  /// @param hooks 投递钩子；未设置 fire 时任务按 kDrop 收口，避免永远卡在 due 列表里。
  Scheduler(ScheduleStore* store, SchedulerHooks hooks);
  ~Scheduler();

  Scheduler(const Scheduler&) = delete;
  Scheduler& operator=(const Scheduler&) = delete;

  /// 起后台线程；重复调用是幂等的。线程起不来时退化为手动 TickOnce。
  ///
  /// 重复启动（Stop 之后再 Start）总是**新建线程**，不复用可能已被 Stop 自线程
  /// detach 的旧 worker_——detach 后 get_id 不再可查，复用会让「后来析构时
  /// join」变成不可预期的阻塞。
  void Start();

  /// 停后台线程；幂等，重复调用安全，也**可以**在 fire 钩子里调用。
  ///
  /// 自线程调用走「排空」路径：只置 stop_requested_ / running_ / parked_ 并
  /// detach，绝不 join 自己、也不读 store_ / hooks_（调用方可能正处于析构）；
  /// 被 detach 的线程其后的轮次不再投递，析构方最多等 1 秒它收尾。
  /// 其它线程调用是普通停机：移出 worker_ 并在锁外 join。
  void Stop();

  /// 跑一轮：取 due 任务逐个投递。线程内由 RunLoop 调用，测试也可直接调。
  void TickOnce();

 private:
  void RunLoop();

  /// 从 fire 钩子线程（worker 自己）里调 Stop() 时进入「排空」路径。
  ///
  /// 只置 stop_requested_ / running_ / parked_ 三个标志并把 worker_ 移出后
  /// detach —— **不读** store_、hooks_ 等成员，因为调用方可能正处于析构里；
  /// 被 detach 的线程其后的 TickOnce 轮次也不再碰 store_ 与 hooks_，
  /// 直到 ticks_parked_ 归零（见 .cc 的完整说明）。
  void ParkFromWorker();

  /// 排空标志的快速读：为 true 时调用方不得读 store_ / 调 hooks_.fire。
  bool IsParked() const;

  ScheduleStore* store_ = nullptr;  ///< 不持有所有权（排空后不再读它）
  SchedulerHooks hooks_;

  mutable std::mutex mu_;          ///< 内部状态唯一的一把锁
  std::condition_variable cv_;     ///< Stop() 用它立刻打断 1 秒等待
  std::thread worker_;             ///< Start() 起；正常 Stop 移出后 join，自线程 Stop 移出后 detach
  bool running_ = false;           ///< 线程已起且未停
  bool stop_requested_ = false;    ///< 让 RunLoop 退出
  bool ticking_ = false;           ///< 防止两轮 TickOnce 并发重入
  bool parked_ = false;            ///< 本对象已被 Stop（析构排空）：此后 TickOnce 不再投递
  int ticks_parked_ = 0;           ///< 排空后仍在跑、还没到守卫收尾的 TickOnce 轮数
  std::map<std::string, int> retry_counts_;  ///< 每条 id 的连续 retry 次数
};

}  // namespace dsh::schedule