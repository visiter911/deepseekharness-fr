// SPDX-License-Identifier: Apache-2.0
// src/schedule/scheduler.cc —— 定时任务触发线程的实现。
//
// 为什么是「拉模型」而不是「把任务表搬进线程」：任务可能被 RPC 线程增删改、
// 被其它进程重建，线程每轮向 store 要一次 due 列表，就不需要维护任何镜像，
// 也就不会出现内存与磁盘两套真相。

#include "dsh/schedule/scheduler.h"

#include <chrono>
#include <utility>
#include <vector>

#include "dsh/core/status.h"

namespace dsh::schedule {
namespace {

/// 连续 retry 这么多次就当作终态失败：宿主长期不在线时，任务不该无限重试，
/// 而应该显式结束，让用户在列表里看到它真的停了。
constexpr int kMaxConsecutiveRetries = 30;

/// 触发线程的检查周期。1 秒足够细（定时任务的最小粒度是秒），
/// 又不至于让待机功耗变差。
constexpr std::chrono::seconds kTickInterval{1};

/// 系统时钟毫秒。与 store 的 due 判定共用同一时间基准。
std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

}  // namespace

Scheduler::Scheduler(ScheduleStore* store, SchedulerHooks hooks)
    : store_(store), hooks_(std::move(hooks)) {}

Scheduler::~Scheduler() {
  // 析构即停机：线程还在跑就会读已析构的成员。
  Stop();
}

void Scheduler::Start() {
  std::lock_guard<std::mutex> lock(mu_);
  if (running_) return;  // 幂等：已经起过就不再起第二个线程

  stop_requested_ = false;
  running_ = true;
  try {
    worker_ = std::thread(&Scheduler::RunLoop, this);
  } catch (...) {
    // 线程资源枯竭时退化为手动 TickOnce，不让构造/启动路径把进程带崩。
    running_ = false;
  }
}

void Scheduler::Stop() {
  std::thread to_join;
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (!running_ && !worker_.joinable()) return;  // 幂等：重复调用直接返回
    stop_requested_ = true;
    running_ = false;
    cv_.notify_all();  // 立刻打断 1 秒的 wait_for，否则最坏要等一个周期

    if (worker_.joinable()) {
      if (worker_.get_id() == std::this_thread::get_id()) {
        // 在 fire 钩子里调 Stop()：join 自己会永久阻塞，只能 detach；
        // 线程会在本轮 TickOnce 后看到 stop_requested_ 自行退出。
        worker_.detach();
      } else {
        to_join = std::move(worker_);  // 锁外 join，避免持锁等待
      }
    }
  }
  if (to_join.joinable()) to_join.join();
}

void Scheduler::RunLoop() {
  for (;;) {
    TickOnce();

    std::unique_lock<std::mutex> lock(mu_);
    if (stop_requested_) break;
    // 用 wait_for 而不是 sleep_for：Stop() 里的 notify_all 能立刻唤醒。
    cv_.wait_for(lock, kTickInterval, [this] { return stop_requested_; });
    if (stop_requested_) break;
  }
}

void Scheduler::TickOnce() {
  {
    std::lock_guard<std::mutex> lock(mu_);
    // 重入保护：RPC 线程手动调 TickOnce 时不能和后台线程同时取同一批任务，
    // 否则两条路径会对同一 id 各 Advance 一次。
    if (ticking_) return;
    ticking_ = true;
  }

  ScheduleStore* store = store_;

  // 本轮结束无条件清标志；提前 return 也要走到这里，所以用一个局部守卫。
  struct TickingReset {
    Scheduler* self;
    ~TickingReset() {
      std::lock_guard<std::mutex> lock(self->mu_);
      self->ticking_ = false;
    }
  } reset{this};

  if (store == nullptr) return;

  const std::int64_t now_ms = NowMs();
  const std::vector<std::string> due = store->DueTasks(now_ms);
  for (const std::string& id : due) {
    // 不持锁调 store/钩子：钩子里的投递可能耗时几百毫秒，持锁会让 Stop() 卡住。
    const Task* task = store->Find(id);
    if (task == nullptr) {
      // 取到 due 列表之后任务被删掉了；丢掉这条的计数即可。
      std::lock_guard<std::mutex> lock(mu_);
      retry_counts_.erase(id);
      continue;
    }

    FireOutcome outcome = FireOutcome::kDrop;
    if (hooks_.fire) {
      try {
        outcome = hooks_.fire(*task);
      } catch (...) {
        // 钩子抛异常一律按终态失败处理：继续跑下一个任务，别让一条坏任务
        // 阻塞整个定时队列。
        outcome = FireOutcome::kDrop;
      }
    }

    if (outcome == FireOutcome::kDefer) {
      // 目标暂时不可投递（归档 / 会话不在）：保持 armed，等用户处理后再试。
      // 不计入 retry 计数，否则「归档 30 秒后任务自己被结束」——用户根本没
      // 要求结束它，只是不想让提醒写进那个会话。
      continue;
    }

    if (outcome == FireOutcome::kRetry) {
      int attempts = 0;
      {
        std::lock_guard<std::mutex> lock(mu_);
        attempts = ++retry_counts_[id];
      }
      if (attempts <= kMaxConsecutiveRetries) continue;  // 本轮不推进，下个 tick 再试
      // 超过上限：按 kDrop 收口，落到下面统一处理。
      outcome = FireOutcome::kDrop;
    }

    {
      // 只在改自有状态时持锁：store 的调用（尤其 Save 的写盘）在锁外做，
      // 否则 Stop() 会被一次落盘挡住，唤醒就不再「立刻」了。
      std::lock_guard<std::mutex> lock(mu_);
      retry_counts_.erase(id);
    }
    if (outcome == FireOutcome::kOk) {
      store->Advance(id, now_ms);
    } else {
      store->SetStatus(id, "ended");
    }
    // 落盘失败不回滚内存状态：内存是权威，下一轮成功 Save 会把积压一起写下去。
    store->Save();
  }
}

}  // namespace dsh::schedule
