// SPDX-License-Identifier: Apache-2.0
// src/schedule/scheduler.cc —— 定时任务触发线程的实现。
//
// 为什么是「拉模型」而不是「把任务表搬进线程」：任务可能被 RPC 线程增删改、
// 被其它进程重建，线程每轮向 store 要一次 due 列表，就不需要维护任何镜像，
// 也就不会出现内存与磁盘两套真相。

#include "dsh/schedule/scheduler.h"

#include <chrono>
#include <memory>
#include <thread>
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
  // 析构即停机。三条路径（1.9.21 审查高 #3 的连带项）：
  //
  //   1. 从未 Start / 已正常 Stop：没有线程，Stop() 直接返回；
  //   2. 后台线程在 wait_for 里：Stop() 移出 worker_ 并在锁外 join，
  //      此时不会再有任何 TickOnce，可以安全析构；
  //   3. 后台线程正**在 fire 钩子里**、钩子又一路走到本对象的析构：
  //      join 它会永久阻塞（它要等本对象还活着），detach 又会让它在本对象
  //      析构后继续读 store_ / hooks_。所以 Stop() 转入「排空」：置 parked_、
  //      把「已开始的这一轮」记进 ticks_parked_，之后该轮越过检查点只做收尾，
  //      不读任何成员。这里等 ticks_parked_ 归零再返回，给一个 1 秒上界：
  //      极端情况下宁可少等（那一轮此后只会碰它自己栈上的局部变量），
  //      也不让析构无限阻塞拖死进程。
  Stop();
  std::unique_lock<std::mutex> lock(mu_);
  if (!parked_) return;
  // 轮询而不是条件变量：钩子返回之后的归零发生在 TickOnce 的守卫里，
  // 那里不 notify（notify 需要 condition_variable，而这里只在析构用一次）。
  for (int waited = 0; waited < 10 && ticks_parked_ > 0; ++waited) {
    lock.unlock();
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    lock.lock();
  }
}

void Scheduler::Start() {
  std::lock_guard<std::mutex> lock(mu_);
  if (running_) return;  // 幂等：已经起过就不再起第二个线程
  // 上一轮（析构排空或自线程 Stop 留下的 detach 线程）若已收尾，解除排空，
  // 允许重新起线程；未收尾时不启，避免两条线程同时越过检查点。
  if (parked_ && ticks_parked_ == 0) parked_ = false;
  if (parked_) return;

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
  // 普通 Stop 的语义不变（幂等、锁外 join），额外两种情形：
  //   * 调用方是 worker 自己（fire 钩子线程）：转入排空，绝不 join 自己；
  //   * 调用方是其它线程：照旧移出 worker_ 并在锁外 join。
  //
  // 注意：Stop 可能被「析构路径」调用，而析构可能发生在 fire 钩子里。
  // 那种情形下本对象正处于被析构的线程栈里，但 mu_ / 标志位仍然合法
  // （没有线程能销毁一个正在被析构的对象），所以只碰状态字段是安全的；
  // 唯一不能碰的是「会被其它线程同时读取的成员」（store_ 等），这里不碰。
  std::thread to_join;
  {
    std::lock_guard<std::mutex> lock(mu_);
    const bool self = worker_.joinable() && worker_.get_id() == std::this_thread::get_id();
    if (self) {
      ParkFromWorker();
      return;  // 已 detach，没有可 join 的句柄
    }
    stop_requested_ = true;
    running_ = false;
    cv_.notify_all();  // 立刻打断 1 秒的 wait_for，否则最坏要等一个周期
    if (worker_.joinable()) to_join = std::move(worker_);  // 锁外 join，避免持锁等待
  }
  if (to_join.joinable()) to_join.join();
}

void Scheduler::ParkFromWorker() {
  // 调用方必须已持 mu_（Stop 与析构两条路径都在锁内调它）。
  // 只写状态字段：store_ / hooks_ 可能正处于析构，一个字节也不读。
  stop_requested_ = true;
  running_ = false;
  parked_ = true;
  if (worker_.joinable()) {
    // 自线程不能 join；detach 后本线程会在本轮收尾里让 ticks_parked_ 归零，
    // 之后的轮次由 RunLoop 的排空分支直接退出，不再碰任何成员。
    worker_.detach();
  }
}

bool Scheduler::IsParked() const {
  const std::lock_guard<std::mutex> lock(mu_);
  return parked_;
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
  // 本轮是否在排空之后才开始：排空后 TickOnce 只做收尾，不读 store_ / hooks_。
  bool parked_round = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    // 重入保护：RPC 线程手动调 TickOnce 时不能和后台线程同时取同一批任务，
    // 否则两条路径会对同一 id 各 Advance 一次。
    if (ticking_) return;
    ticking_ = true;
    parked_round = parked_ || stop_requested_;
    if (parked_round) ++ticks_parked_;  // 让析构方等这一轮收尾
  }

  // 本轮结束无条件清标志；提前 return 也要走到这里，所以用一个局部守卫。
  struct TickingReset {
    Scheduler* self;
    bool counted;
    ~TickingReset() {
      std::lock_guard<std::mutex> lock(self->mu_);
      self->ticking_ = false;
      if (counted) --self->ticks_parked_;
    }
  } reset{this, parked_round};
  if (parked_round) return;  // 排空轮：立即收尾，不碰任何成员

  ScheduleStore* store = store_;
  if (store == nullptr) return;

  const std::int64_t now_ms = NowMs();
  // 一次持锁取齐 due 快照：返回的是 Task 的值拷贝，之后哪条被删、被改都
  // 与这本副本无关（1.9.21 审查高 #3：原来是先取 id 列表再逐条 Find 指针，
  // 指针在 fire 钩子长跑期间被并发的 schedule/create 令 vector 重分配而悬垂）。
  const std::vector<Task> due = store->DueTasks(now_ms);
  for (const Task& task : due) {
    // 排空检查点：每个任务投递前判一次。Stop 之后新开始的投递一律拒绝，
    // 已开始的投递（下面那句 hooks_.fire）由排空等待它返回，之后再析构。
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (parked_) return;
    }

    const std::string id = task.id;
    FireOutcome outcome = FireOutcome::kDrop;
    if (hooks_.fire) {
      try {
        outcome = hooks_.fire(task);  // 传的是本轮持有的值副本，不是内部指针
      } catch (...) {
        // 钩子抛异常一律按终态失败处理：继续跑下一个任务，别让一条坏任务
        // 阻塞整个定时队列。
        outcome = FireOutcome::kDrop;
      }
    }

    // 钩子返回后可能已经排空（钩子里调过 Stop / 析构）：排空后 store_ 不可用，
    // 直接收尾，不推进、不落盘。
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (parked_) return;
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
    // Advance / SetStatus 内部已经持锁落盘（store.cc 的 WriteLockedNoRelock），
    // 失败时还会把内存回滚成写前状态；这里再调一次 Save() 就是纯重复写盘，
    // 去掉它 —— 每次到期触发只落一次盘，Stop() 也不会被第二次写挡住。
    if (outcome == FireOutcome::kOk) {
      store->Advance(id, now_ms);
    } else {
      store->SetStatus(id, "ended");
    }
  }
}

}  // namespace dsh::schedule