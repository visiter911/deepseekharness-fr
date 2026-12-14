// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/event_bus.cc —— 宿主事件 -> 插件订阅者的异步派发通道。
//
// 为什么是异步（本文件唯一的设计约束，其余都是它的推论）：
//   调用点（Engine::AppendEvent、goals 端点）几乎都在**持锁**状态下跑：
//     * AppendEvent 的调用方持有 Engine::mu_；
//     * goals 端点由 Router 分发，handler 自己会锁 Engine::mu_。
//   而插件订阅者一旦被唤醒，很可能立刻通过 global.__dshHostBridge 回调内核
//   （data_bridge.h -> Router -> goals/get -> Engine::mu_）。std::mutex 不可重入，
//   同步派发等于在调用点上自锁。所以 BroadcastPluginEvent 只入队；派发由本文件
//   自己的一条线程做：它拿 plugin_mu_ 调 JS，但**不**持 Engine::mu_，锁序与既有
//   代码（render/install 先 plugin_mu_ 再 mu_）一致，不会形成环。
//
// 生命周期：装配层（Engine::Start / Stop）调 Attach / Detach。Detach 先停线程
// 再清指针，因此派发线程永远看不到已释放的宿主。Attach 幂等，且未装配时
// BroadcastPluginEvent 只是一次原子读 + 返回。
//
// 订阅者探测：observed 是派发线程回填的结论 + 500 ms TTL。调用点先用
// HasPluginEventSubscribers 判断，没有订阅者就直接返回，连载荷都不序列化。
// 结论未知（从未派发过 / 已过期）时返回 true —— 宁可多推一次，也不要把第一个
// 订阅者饿死；插件热载入后最多沉默一个 TTL 就会重新探明。
#include "dsh/pluginhost/event_bus.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "dsh/pluginhost/host.h"
#include "dsh/pluginhost/js.h"

namespace dsh::pluginhost {
namespace {

/// 队列上限：事件是「状态已经变了」的通知，过期的中间态没有价值，满了丢最旧的。
constexpr std::size_t kMaxQueuedEvents = 256;

/// 订阅者探测结论的有效期（毫秒）。插件热载入/卸载后最多沉默这么久。
constexpr std::int64_t kSubscriberCacheTtlMs = 500;

/// 丢弃计数打日志的最小间隔（毫秒）。热路径上不能每条都打。
constexpr std::int64_t kDropLogIntervalMs = 5000;

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

/// 一条待派发事件。
struct Item {
  std::string name;
  std::string payload;
};

/// 订阅者探明结论（由派发线程写，任何线程读）。
struct Observation {
  bool has_subscribers = true;
  std::int64_t checked_at = 0;
};

/// 通道的进程内唯一实例。故意做成函数内静态：dsh_pluginhost 是静态库，
/// 每个可执行文件各自持有一份是正确的（一个进程一个内核、一条派发线程）。
struct Bus {
  /// 队列 + 派发线程的启停。
  std::mutex mu;
  std::condition_variable work_cv;  ///< 有新事件 / 要求退出
  std::condition_variable idle_cv;  ///< 队列排空且不在派发中（WaitForPluginEvents 用）
  std::deque<Item> queue;
  std::thread worker;
  bool stopping = false;
  bool busy = false;  ///< 派发线程手上是否还有一条在处理

  /// 目标宿主与保护它的互斥量。两者都由装配层给，只在 Attach/Detach 里改。
  std::atomic<PluginHost*> host{nullptr};
  std::atomic<std::mutex*> host_mutex{nullptr};

  std::atomic<std::uint64_t> dropped{0};
  std::atomic<std::uint64_t> dispatched{0};

  /// 探测缓存：名字 -> 结论。一把普通 mutex（不是 shared_mutex：实测
  /// pthread_rwlock 在 Android 上比 uncontended mutex 还贵一倍多）。
  /// map 用透明比较器，查询直接吃 string_view，不构造 std::string。
  std::mutex observed_mu;
  std::map<std::string, Observation, std::less<>> observed;
};

Bus& GetBus() {
  static Bus bus;
  return bus;
}

// --------------------------------------------- 插件 needsRender 的节流合并
//
// 与上面的 Bus 分开：那一条是「宿主 -> 插件 JS」，这一条是「插件 JS ->
// 客户端」，两者的收件人、线程与生命周期都不同，混在一起会让任何一边的
// 改动都要重新论证另一边。

/// 合并窗口（毫秒）。与一帧对齐：一次点击里几十个 setState 合成一帧一次重绘。
constexpr std::int64_t kNeedsRenderWindowMs = 16;

/// 一条待推送的重绘通知（键 = 插件 + 会话 + 组件路径）。
struct RenderKey {
  std::string plugin_id;
  std::string session_id;
  std::string component_path;

  bool operator<(const RenderKey& other) const {
    return std::tie(plugin_id, session_id, component_path) <
           std::tie(other.plugin_id, other.session_id, other.component_path);
  }
};

/// 节流状态：dirty 集合 + 尾部合并的截止时刻 + 一条推送线程。
struct RenderThrottle {
  std::mutex mu;
  std::condition_variable cv;
  std::set<RenderKey> pending;
  /// 这一批的推送时刻；0 表示没有在等。
  std::int64_t deadline_ms = 0;
  bool stopping = false;
  std::thread worker;
  /// 已合并掉的中间条数（诊断：证明节流真的在起作用）。
  std::atomic<std::uint64_t> coalesced{0};
  std::atomic<std::uint64_t> pushed{0};
  std::mutex sink_mu;
  ClientEventSink sink;  ///< 受 sink_mu 保护（装配层任意线程写）
};

RenderThrottle& GetRenderThrottle() {
  static RenderThrottle state;
  return state;
}

/// JSON 字符串转义（只处理协议里会破坏帧的那几个字符；UTF-8 原样透传）。
void TextEscape(const std::string& in, std::string* out);

/// 把一批 dirty 打成 $events 的 item 帧，逐个交给客户端 sink。
///
/// 为什么在锁外调 sink：sink 内部会遍历连接的 socket 并写网络；任何慢客户端
/// 都不该把节流线程的锁攥住，更不该反压回 setState 的调用线程。
void PushRenderBatch(std::set<RenderKey> batch) {
  RenderThrottle& state = GetRenderThrottle();
  ClientEventSink sink;
  {
    std::lock_guard<std::mutex> lock(state.sink_mu);
    sink = state.sink;
  }
  if (!sink) return;
  for (const RenderKey& key : batch) {
    // 交给 sink 的是**value 本体**（不含 type/streamId）：streamId 是每条连接
    // 自己的，只有装配层知道往哪些流上发，所以由它套帧：
    //   {type:'item', streamId, value:{type:'plugin/needsRender', event, ...}}
    std::string text = "{\"type\":\"";
    text += kNeedsRenderEvent;
    text += "\",\"event\":\"";
    text += kNeedsRenderEvent;
    text += "\",\"pluginId\":\"";
    TextEscape(key.plugin_id, &text);
    text += "\"";
    if (!key.component_path.empty()) {
      text += ",\"componentPath\":\"";
      TextEscape(key.component_path, &text);
      text += "\"";
    }
    if (!key.session_id.empty()) {
      text += ",\"sessionId\":\"";
      TextEscape(key.session_id, &text);
      text += "\"";
    }
    text += "}";
    sink(text);
    state.pushed.fetch_add(1, std::memory_order_relaxed);
  }
}

/// 推送线程：等到 deadline，把当时攒下的一整批推出去并清空（尾部合并）。
void RenderWorkerMain(RenderThrottle& state) {
  for (;;) {
    std::set<RenderKey> batch;
    {
      std::unique_lock<std::mutex> lock(state.mu);
      for (;;) {
        if (state.stopping) return;
        if (state.pending.empty()) {
          state.deadline_ms = 0;
          state.cv.wait(lock);
          continue;
        }
        if (state.deadline_ms == 0) state.deadline_ms = NowMs() + kNeedsRenderWindowMs;
        const std::int64_t wait = state.deadline_ms - NowMs();
        if (wait <= 0) break;  // 窗口到点：取走这一批
        state.cv.wait_for(lock, std::chrono::milliseconds(wait));
        // 醒来后重算：窗口内又来了 dirty 会推后 deadline（尾部合并）。
      }
      batch.swap(state.pending);
      state.deadline_ms = 0;
    }
    PushRenderBatch(std::move(batch));
  }
}

void TextEscape(const std::string& in, std::string* out) {
  for (const char c : in) {
    switch (c) {
      case '"': out->append("\\\""); break;
      case '\\': out->append("\\\\"); break;
      case '\n': out->append("\\n"); break;
      case '\r': out->append("\\r"); break;
      case '\t': out->append("\\t"); break;
      default:
        if (static_cast<unsigned char>(c) < 0x20) {
          out->push_back(' ');
        } else {
          out->push_back(c);
        }
    }
  }
}

// -------------------------------------- 内核数据变化 -> 客户端的节流合并
//
// 与 needsRender 完全同构（16 ms 尾部合并 + 独立线程 send），但键不同：
// needsRender 的键是「插件 + 会话 + 组件」，这里的键是「类别 + 会话 + 细节」
// （goal 的细节是 goalId，会话事件的细节是事件类型）。同一窗口里对同一个
// goal 连改十次只推一条，客户端不会因为「改了十次」而重拉十次。

/// 数据变化的键：类别 + 会话 + 细节。
struct DataChangeKey {
  std::string kind;
  std::string session_id;
  std::string detail;  ///< goal 用 goalId；会话事件用事件类型。

  bool operator<(const DataChangeKey& other) const {
    return std::tie(kind, session_id, detail) <
           std::tie(other.kind, other.session_id, other.detail);
  }
};

/// 数据变化的节流状态（与 RenderThrottle 同构；sink 复用同一个）。
struct DataChangeThrottle {
  std::mutex mu;
  std::condition_variable cv;
  std::set<DataChangeKey> pending;
  std::int64_t deadline_ms = 0;
  bool stopping = false;
  std::thread worker;
  std::atomic<std::uint64_t> coalesced{0};
  std::atomic<std::uint64_t> pushed{0};
  std::atomic<std::uint64_t> dropped{0};
};

DataChangeThrottle& GetDataChangeThrottle() {
  static DataChangeThrottle state;
  return state;
}

/// 取当前客户端 sink（拷贝一份，锁外使用）。
ClientEventSink CurrentClientSink() {
  RenderThrottle& state = GetRenderThrottle();
  std::lock_guard<std::mutex> lock(state.sink_mu);
  return state.sink;
}

/// 把一批数据变化打成 $events 的 item 帧，逐个交给客户端 sink。
///
/// 载荷只带定位键，不带数据本体：客户端收到后自己重拉（goals/get 等），
/// 内核不为客户端决定「该显示什么」。
void PushDataChangeBatch(std::set<DataChangeKey> batch) {
  DataChangeThrottle& state = GetDataChangeThrottle();
  ClientEventSink sink = CurrentClientSink();
  if (!sink) return;
  for (const DataChangeKey& key : batch) {
    std::string text = "{\"type\":\"";
    text += kKernelDataChangedEvent;
    text += "\",\"event\":\"";
    text += kKernelDataChangedEvent;
    text += "\",\"kind\":\"";
    TextEscape(key.kind, &text);
    text += "\"";
    if (!key.session_id.empty()) {
      text += ",\"sessionId\":\"";
      TextEscape(key.session_id, &text);
      text += "\"";
    }
    if (key.kind == data_kind::kGoal && !key.detail.empty()) {
      text += ",\"goalId\":\"";
      TextEscape(key.detail, &text);
      text += "\"";
    }
    if (key.kind == data_kind::kSession && !key.detail.empty()) {
      text += ",\"eventType\":\"";
      TextEscape(key.detail, &text);
      text += "\"";
    }
    text += "}";
    sink(text);
    state.pushed.fetch_add(1, std::memory_order_relaxed);
  }
}

/// 数据变化的推送线程（尾部合并，逻辑与 RenderWorkerMain 一致）。
void DataChangeWorkerMain(DataChangeThrottle& state) {
  for (;;) {
    std::set<DataChangeKey> batch;
    {
      std::unique_lock<std::mutex> lock(state.mu);
      for (;;) {
        if (state.stopping) return;
        if (state.pending.empty()) {
          state.deadline_ms = 0;
          state.cv.wait(lock);
          continue;
        }
        if (state.deadline_ms == 0) state.deadline_ms = NowMs() + kNeedsRenderWindowMs;
        const std::int64_t wait = state.deadline_ms - NowMs();
        if (wait <= 0) break;
        state.cv.wait_for(lock, std::chrono::milliseconds(wait));
      }
      batch.swap(state.pending);
      state.deadline_ms = 0;
    }
    PushDataChangeBatch(std::move(batch));
  }
}

/// 启动数据变化的推送线程（幂等：已经在跑就直接返回）。
void StartDataChangeWorker() {
  DataChangeThrottle& state = GetDataChangeThrottle();
  std::lock_guard<std::mutex> lock(state.mu);
  if (state.worker.joinable()) return;
  state.stopping = false;
  state.worker = std::thread(DataChangeWorkerMain, std::ref(state));
}

/// 停掉数据变化的推送线程并丢弃攒着的一批。
///
/// 与 RenderThrottle 同一条纪律：不能持 state.mu 去 join（推送线程要拿它
/// 才能看到 stopping 位）。
void StopDataChangeWorker() {
  DataChangeThrottle& state = GetDataChangeThrottle();
  {
    std::lock_guard<std::mutex> lock(state.mu);
    state.stopping = true;
    state.pending.clear();
    state.deadline_ms = 0;
  }
  state.cv.notify_all();
  std::thread worker;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    worker = std::move(state.worker);
  }
  if (worker.joinable()) worker.join();
}

/// global.__dshPluginNeedsRender(pluginId, componentPath, sessionId)
JSValue NeedsRenderBridge(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                          JSValueConst* argv) {
  if (argc < 1 || !JS_IsString(argv[0])) return jsapi::Undefined();
  const char* raw_id = JS_ToCString(ctx, argv[0]);
  if (raw_id == nullptr) return jsapi::Undefined();
  RenderKey key;
  key.plugin_id.assign(raw_id);
  JS_FreeCString(ctx, raw_id);
  if (key.plugin_id.empty()) return jsapi::Undefined();
  if (argc >= 2 && JS_IsString(argv[1])) {
    const char* raw = JS_ToCString(ctx, argv[1]);
    if (raw != nullptr) {
      key.component_path.assign(raw);
      JS_FreeCString(ctx, raw);
    }
  }
  if (argc >= 3 && JS_IsString(argv[2])) {
    const char* raw = JS_ToCString(ctx, argv[2]);
    if (raw != nullptr) {
      key.session_id.assign(raw);
      JS_FreeCString(ctx, raw);
    }
  }
  RenderThrottle& state = GetRenderThrottle();
  {
    std::lock_guard<std::mutex> lock(state.mu);
    if (state.stopping) return jsapi::Undefined();
    if (!state.pending.insert(std::move(key)).second) {
      // 同一个键在同一窗口里重复变脏：合并掉，只推一次。
      state.coalesced.fetch_add(1, std::memory_order_relaxed);
    }
    if (state.deadline_ms != 0) {
      // 尾部合并：窗口内又来 dirty，重新计时，保证最后那次状态一定被推出去。
      state.deadline_ms = NowMs() + kNeedsRenderWindowMs;
    }
  }
  state.cv.notify_all();
  return jsapi::Undefined();
}

/// 派发线程主体：取一条 -> 拿宿主锁调 EmitEvent -> 回填探测结论。
void WorkerMain(Bus& bus) {
  std::uint64_t last_drop_logged = 0;
  std::int64_t last_drop_log_at = 0;
  for (;;) {
    Item item;
    {
      std::unique_lock<std::mutex> lock(bus.mu);
      bus.work_cv.wait(lock, [&bus] { return bus.stopping || !bus.queue.empty(); });
      if (bus.stopping) return;
      item = std::move(bus.queue.front());
      bus.queue.pop_front();
      bus.busy = true;
    }

    PluginHost* host = bus.host.load(std::memory_order_acquire);
    std::mutex* host_mutex = bus.host_mutex.load(std::memory_order_acquire);
    int delivered = 0;
    if (host != nullptr && host_mutex != nullptr) {
      // 宿主侧的单线程约定：所有 JS 调用都在 host_mutex 下串行（host.h）。
      std::lock_guard<std::mutex> host_lock(*host_mutex);
      // 锁内再读一次：Detach 可能刚把指针摘掉（Detach 会先 join 本线程，
      // 所以这里其实不可能看到 null；保留判断是为了不依赖那个顺序）。
      if (bus.host.load(std::memory_order_acquire) == host) {
        // 单个 handler 抛异常不会影响其它 handler，但会返回失败状态；
        // 事件推送是尽力而为，失败只记日志，不向上抛。
        const Status st = host->EmitEvent(item.name, item.payload, &delivered);
        if (!st.ok()) {
          host->Log("[event_bus] dispatch " + item.name + " failed: " + st.message());
        }
      }
    }

    {
      std::lock_guard<std::mutex> lock(bus.observed_mu);
      Observation& obs = bus.observed[item.name];
      obs.has_subscribers = delivered > 0;
      obs.checked_at = NowMs();
    }
    bus.dispatched.fetch_add(1, std::memory_order_relaxed);

    {
      std::lock_guard<std::mutex> lock(bus.mu);
      bus.busy = false;
      if (bus.queue.empty()) bus.idle_cv.notify_all();
    }
    // 丢弃计数节流上报：丢了事件必须能在 plugin/endpoints 的日志里看到，
    // 否则「推送静默丢失」会表现成「插件偶尔不刷新」，排查成本极高。
    const std::uint64_t dropped = bus.dropped.load(std::memory_order_relaxed);
    if (dropped != last_drop_logged) {
      const std::int64_t now = NowMs();
      if (now - last_drop_log_at >= kDropLogIntervalMs) {
        last_drop_log_at = now;
        last_drop_logged = dropped;
        if (host != nullptr) {
          host->Log("[event_bus] dropped " + std::to_string(dropped) +
                    " event(s): queue is full (slow plugin handler?)");
        }
      }
    }
  }
}

}  // namespace

const char* const kNeedsRenderEvent = "plugin/needsRender";
const char* const kKernelDataChangedEvent = "kernel/dataChanged";

namespace data_kind {
const char* const kGoal = "goal";
const char* const kSession = "session";
}  // namespace data_kind

/// 装 global.__dshPluginNeedsRender：协调器在非渲染期 setState 时调它。
///
/// 为什么做成全局 C 函数而不是 ctx 成员：setState 发生在协调器内部（没有 ctx
/// 引用），它只知道 fiber 归属的插件 id；ctx 是 apply 期的一次性对象，而 fiber
/// 活得比 apply 久。全局函数与 __dshExpandBegin 等既有入口同一风格。
bool InstallNeedsRenderBridge(JSContext* ctx) {
  if (ctx == nullptr) return false;
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return false;
  }
  JS_SetPropertyStr(
      ctx, global, "__dshPluginNeedsRender",
      JS_NewCFunction(ctx, NeedsRenderBridge, "__dshPluginNeedsRender", 3));
  JS_FreeValue(ctx, global);
  return true;
}

void AttachClientEventSink(ClientEventSink sink) {
  RenderThrottle& state = GetRenderThrottle();
  const bool attached = static_cast<bool>(sink);
  {
    std::lock_guard<std::mutex> lock(state.sink_mu);
    state.sink = std::move(sink);
  }
  if (attached) {
    // 数据变化通道共用同一个 sink，所以它的节流线程也在这里启停：
    // 两条通道的收件人都是客户端，生命周期必须一致（Engine::Start 装、
    // Engine::Stop 摘）。已经在跑就只换 sink，不重起线程。
    StartDataChangeWorker();
    std::lock_guard<std::mutex> lock(state.mu);
    if (state.worker.joinable()) return;  // 已经在跑（换 sink 不需要重起线程）
    state.stopping = false;
    state.worker = std::thread(&RenderWorkerMain, std::ref(state));
    return;
  }
  // 摘 sink：先停数据变化通道（丢掉攒着的一批），再停 needsRender。
  StopDataChangeWorker();
  // 摘 sink：先置停止位并丢掉攒着的一批（引擎正在停，没人收），再 join。
  // join 不能持 state.mu —— 推送线程要拿它才能看到 stopping。
  {
    std::lock_guard<std::mutex> lock(state.mu);
    state.stopping = true;
    state.pending.clear();
    state.deadline_ms = 0;
  }
  state.cv.notify_all();
  std::thread worker;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    worker = std::move(state.worker);
  }
  if (worker.joinable()) worker.join();
}

std::int64_t FlushNeedsRender() {
  RenderThrottle& state = GetRenderThrottle();
  std::set<RenderKey> batch;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    batch.swap(state.pending);
    state.deadline_ms = 0;
  }
  const std::int64_t count = static_cast<std::int64_t>(batch.size());
  PushRenderBatch(std::move(batch));
  return count;
}

NeedsRenderStats GetNeedsRenderStats() {
  RenderThrottle& state = GetRenderThrottle();
  NeedsRenderStats stats;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    stats.pending = static_cast<std::int64_t>(state.pending.size());
  }
  stats.coalesced = state.coalesced.load(std::memory_order_relaxed);
  stats.pushed = state.pushed.load(std::memory_order_relaxed);
  return stats;
}

std::int64_t PendingNeedsRender() {
  RenderThrottle& state = GetRenderThrottle();
  std::lock_guard<std::mutex> lock(state.mu);
  return static_cast<std::int64_t>(state.pending.size());
}

void PublishKernelDataChanged(std::string_view kind,
                              const std::string& session_id,
                              const std::string& goal_id,
                              const std::string& event_type) {
  if (kind.empty()) return;
  // 没有客户端 sink 时不入队：这条通道的收件人只有客户端，插件不订阅它。
  // 先做一次廉价判定，避免在 AppendEvent 这种热路径上累积无用的 pending。
  DataChangeThrottle& state = GetDataChangeThrottle();
  {
    std::lock_guard<std::mutex> lock(state.mu);
    if (state.stopping) {
      state.dropped.fetch_add(1, std::memory_order_relaxed);
      return;
    }
  }
  if (!CurrentClientSink()) {
    state.dropped.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  DataChangeKey key;
  key.kind.assign(kind);
  key.session_id = session_id;
  key.detail = (kind == data_kind::kGoal) ? goal_id : event_type;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    if (!state.pending.insert(std::move(key)).second) {
      // 同一窗口里同一个键又变了：中间态对「重画一次」没有意义，合并掉。
      state.coalesced.fetch_add(1, std::memory_order_relaxed);
    }
    if (state.deadline_ms != 0) {
      // 尾部合并：窗口内又来变化就重新计时，保证最后一次状态一定推出去。
      state.deadline_ms = NowMs() + kNeedsRenderWindowMs;
    }
  }
  state.cv.notify_all();
}

KernelDataChangedStats GetKernelDataChangedStats() {
  DataChangeThrottle& state = GetDataChangeThrottle();
  KernelDataChangedStats stats;
  stats.coalesced = state.coalesced.load(std::memory_order_relaxed);
  stats.pushed = state.pushed.load(std::memory_order_relaxed);
  stats.dropped = state.dropped.load(std::memory_order_relaxed);
  return stats;
}

std::int64_t FlushKernelDataChanged() {
  DataChangeThrottle& state = GetDataChangeThrottle();
  std::set<DataChangeKey> batch;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    batch.swap(state.pending);
    state.deadline_ms = 0;
  }
  const std::int64_t count = static_cast<std::int64_t>(batch.size());
  PushDataChangeBatch(std::move(batch));
  return count;
}

std::int64_t PendingKernelDataChanged() {
  DataChangeThrottle& state = GetDataChangeThrottle();
  std::lock_guard<std::mutex> lock(state.mu);
  return static_cast<std::int64_t>(state.pending.size());
}

// ------------------------------------------------ 原版 $events 转发事件（emit）
//
// 形状与阈值的全部原版出处见 event_bus.h 里这一节的注释。这里只写实现。
//
// 为什么是一个独立的有序队列 + 独立线程，而不复用上面两个节流器：
//   * 那两个是「状态合并」（同一键在一个窗口里只推最后态），emit 语义是
//     「事件流」——顺序与条数都有意义，合并会丢事件；
//   * 收件人相同（都走同一个客户端 sink），但发送时机不同：emit 必须尽快
//     发（插件安装进度这类事件迟 16ms 以上就影响体验），所以没有窗口。

const char* const kForwardedEmitType = "emit";

namespace {

/// 转发白名单：**只有**本内核真的有触发点、且形状对得上原版声明的事件才准在这里。
///
/// 顺序与原版 remote-events.ts:27-59 的声明顺序一致（便于逐条对账）。
/// 每条后面的注释是原版的类型声明位置，改名字/改载荷前先读那里。
struct AllowlistEntry {
  const char* name;
};

constexpr AllowlistEntry kForwardedAllowlist[] = {
    {"api-session/added"},          // dsh-api-session-controller/src/types.ts:685
    {"api-session/status"},         // types.ts:698
    {"api-session/activity"},       // types.ts:705
    {"api-session/error"},          // types.ts:712
    {"llm/adapters-updated"},       // dsh-llm/src/types.ts:24
    {"llm/models-updated"},         // dsh-llm/src/types.ts:30（provider）
    {"plugin-manager/changed"},     // dsh-plugin-manager/src/types.ts:455
    {"schedule/changed"},           // dsh-schedule/src/types.ts:634
    {"settings/document-updated"},  // dsh-settings/src/types.ts:75
    // 注意：web/providers-changed 曾列在原版白名单里（dsh-web/src/types.ts:21），
    // 但本内核的 search/fetch provider 是**编译期内置**的，没有 provider 注册/
    // 注销路径（原版在 dsh-web/src/index.ts:182-191 的 emitProvidersChanged 之前
    // 有一段 register/unregister 的 fiber effect）。没有真实触发点就不上表 ——
    // 加了它客户端会订阅一个永远不响的源。
};

/// 转发队列上限。比插件事件队列（256）小：emit 是给客户端的，积压意味着
/// 客户端读不过来；过期的中间态反而会让 UI 显示错值。
constexpr std::size_t kMaxForwardedQueue = 128;

/// 一条待转发的 emit。args 存 JSON 文本：入队时序列化一次，出队时只拼帧头，
/// 避免在推送线程上反复拷贝 Json 树。
struct ForwardedItem {
  std::string event;
  std::string args_json;
};

/// 转发通道状态。sink 与 needsRender 共享同一个 ClientEventSink 类型，
/// 但存在自己的一把锁里（见 AttachForwardedEventSink 的说明）。
struct ForwardedThrottle {
  std::mutex mu;
  std::condition_variable cv;
  std::deque<ForwardedItem> queue;
  bool stopping = false;
  std::thread worker;
  std::atomic<std::uint64_t> queued{0};
  std::atomic<std::uint64_t> pushed{0};
  std::atomic<std::uint64_t> dropped{0};
  std::mutex sink_mu;
  ClientEventSink sink;
};

ForwardedThrottle& GetForwardedThrottle() {
  static ForwardedThrottle state;
  return state;
}

/// 取当前转发通道的 sink（拷贝一份，锁外使用）。
ClientEventSink CurrentForwardedSink() {
  ForwardedThrottle& state = GetForwardedThrottle();
  std::lock_guard<std::mutex> lock(state.sink_mu);
  return state.sink;
}

/// 用 JSON 字符串转义拼出 emit 帧。
///
/// 帧形逐字对齐原版 RemoteEventEmitFrame（dsh-api-gateway/src/stream-protocol.ts:44-49）：
///   {type:"emit", event:"<name>", args:[...]}
/// args 已经是 JSON 文本（入队前序列化过），所以这里只需要转义事件名。
std::string BuildEmitFrame(const std::string& event, const std::string& args_json) {
  std::string text = "{\"type\":\"";
  text += kForwardedEmitType;
  text += "\",\"event\":\"";
  TextEscape(event, &text);
  text += "\",\"args\":";
  text += args_json;
  text += "}";
  return text;
}

/// 把一批 emit 逐个交给客户端 sink。
///
/// 不合并、不去重：按入队顺序逐条发。sink 返回 void，失败由调用方（装配层）
/// 自己记日志 —— 这里拿不到每条流的状态，也不应该为此改 sink 签名。
void PushForwardedBatch(std::deque<ForwardedItem> batch) {
  ForwardedThrottle& state = GetForwardedThrottle();
  ClientEventSink sink = CurrentForwardedSink();
  if (!sink) {
    state.dropped.fetch_add(batch.size(), std::memory_order_relaxed);
    return;
  }
  for (const ForwardedItem& item : batch) {
    sink(BuildEmitFrame(item.event, item.args_json));
    state.pushed.fetch_add(1, std::memory_order_relaxed);
  }
}

/// 转发推送线程：队列空则睡，非空则取走整批一次发完（减少 sink 调用次数）。
void ForwardedWorkerMain(ForwardedThrottle& state) {
  for (;;) {
    std::deque<ForwardedItem> batch;
    {
      std::unique_lock<std::mutex> lock(state.mu);
      state.cv.wait(lock, [&state] { return state.stopping || !state.queue.empty(); });
      if (state.stopping) return;
      batch.swap(state.queue);
    }
    PushForwardedBatch(std::move(batch));
  }
}

void StartForwardedWorkerLocked(ForwardedThrottle& state) {
  if (state.worker.joinable()) return;  // 已经在跑（换 sink 不需要重起线程）
  state.stopping = false;
  state.worker = std::thread(ForwardedWorkerMain, std::ref(state));
}

/// 停掉转发线程；不能持 state.mu 去 join（推送线程要拿它才能看到 stopping）。
void StopForwardedWorker() {
  ForwardedThrottle& state = GetForwardedThrottle();
  {
    std::lock_guard<std::mutex> lock(state.mu);
    state.stopping = true;
    state.dropped.fetch_add(state.queue.size(), std::memory_order_relaxed);
    state.queue.clear();
  }
  state.cv.notify_all();
  std::thread worker;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    worker = std::move(state.worker);
  }
  if (worker.joinable()) worker.join();
}

}  // namespace

bool IsForwardedEmitAllowed(std::string_view event) {
  for (const AllowlistEntry& entry : kForwardedAllowlist) {
    if (event == entry.name) return true;
  }
  return false;
}

std::size_t ForwardedEmitAllowlistSize() {
  return sizeof(kForwardedAllowlist) / sizeof(kForwardedAllowlist[0]);
}

void AttachForwardedEventSink(ClientEventSink sink) {
  ForwardedThrottle& state = GetForwardedThrottle();
  const bool attached = static_cast<bool>(sink);
  {
    std::lock_guard<std::mutex> lock(state.sink_mu);
    state.sink = std::move(sink);
  }
  if (attached) {
    std::lock_guard<std::mutex> lock(state.mu);
    StartForwardedWorkerLocked(state);
    return;
  }
  StopForwardedWorker();
}

void PublishForwardedEvent(std::string event, Json args) {
  if (event.empty()) return;
  ForwardedThrottle& state = GetForwardedThrottle();
  // 不在白名单 = 本内核没有这条的真实触发点。丢弃并计数，绝不发一个
  // 客户端订阅不到对应源的假事件。
  if (!IsForwardedEmitAllowed(event)) {
    state.dropped.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  // 没有客户端 sink 时不入队：这条通道的收件人只有客户端。
  if (!CurrentForwardedSink()) {
    state.dropped.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  const std::string args_json = args.is_array() ? args.dump() : std::string("[]");
  {
    std::lock_guard<std::mutex> lock(state.mu);
    if (state.stopping) {
      state.dropped.fetch_add(1, std::memory_order_relaxed);
      return;
    }
    while (state.queue.size() >= kMaxForwardedQueue) {
      state.queue.pop_front();
      state.dropped.fetch_add(1, std::memory_order_relaxed);
    }
    state.queue.push_back(ForwardedItem{std::move(event), args_json});
    state.queued.fetch_add(1, std::memory_order_relaxed);
  }
  state.cv.notify_all();
}

ForwardedEventStats GetForwardedEventStats() {
  ForwardedThrottle& state = GetForwardedThrottle();
  ForwardedEventStats stats;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    stats.queued = state.queued.load(std::memory_order_relaxed);
    stats.dropped = state.dropped.load(std::memory_order_relaxed);
  }
  stats.pushed = state.pushed.load(std::memory_order_relaxed);
  return stats;
}

std::int64_t FlushForwardedEvents() {
  ForwardedThrottle& state = GetForwardedThrottle();
  std::deque<ForwardedItem> batch;
  {
    std::lock_guard<std::mutex> lock(state.mu);
    batch.swap(state.queue);
  }
  const std::int64_t count = static_cast<std::int64_t>(batch.size());
  PushForwardedBatch(std::move(batch));
  return count;
}
void AttachEventBusHost(PluginHost* host, std::mutex* host_mutex) {
  if (host == nullptr || host_mutex == nullptr) return;
  Bus& bus = GetBus();
  bus.host.store(host, std::memory_order_release);
  bus.host_mutex.store(host_mutex, std::memory_order_release);
  std::lock_guard<std::mutex> lock(bus.mu);
  if (bus.worker.joinable()) return;  // 已经在跑（换宿主不需要重起线程）
  bus.stopping = false;
  bus.worker = std::thread(&WorkerMain, std::ref(bus));
}

void DetachEventBusHost(PluginHost* host) {
  Bus& bus = GetBus();
  if (host != nullptr && bus.host.load(std::memory_order_acquire) != host) {
    // 不是当前宿主（例如上一代的 Stop）：不动当前通道，避免误停。
    return;
  }
  bus.host.store(nullptr, std::memory_order_release);
  bus.host_mutex.store(nullptr, std::memory_order_release);
  {
    std::lock_guard<std::mutex> lock(bus.mu);
    bus.stopping = true;
    bus.queue.clear();
  }
  bus.work_cv.notify_all();
  std::thread worker;
  {
    std::lock_guard<std::mutex> lock(bus.mu);
    worker = std::move(bus.worker);
  }
  if (worker.joinable()) worker.join();
  {
    std::lock_guard<std::mutex> lock(bus.observed_mu);
    bus.observed.clear();
  }
}

void BroadcastPluginEvent(std::string_view name, const std::string& payload_json) {
  if (name.empty()) return;
  Bus& bus = GetBus();
  if (bus.host.load(std::memory_order_acquire) == nullptr) return;
  {
    std::lock_guard<std::mutex> lock(bus.mu);
    if (bus.stopping) return;
    while (bus.queue.size() >= kMaxQueuedEvents) {
      bus.queue.pop_front();
      bus.dropped.fetch_add(1, std::memory_order_relaxed);
    }
    bus.queue.push_back(Item{std::string(name), payload_json});
  }
  bus.work_cv.notify_one();
}

bool HasPluginEventSubscribers(std::string_view name) {
  Bus& bus = GetBus();
  if (bus.host.load(std::memory_order_acquire) == nullptr) return false;
  bool has_subscribers = true;
  std::int64_t checked_at = 0;
  {
    std::lock_guard<std::mutex> lock(bus.observed_mu);
    const auto it = bus.observed.find(name);
    if (it == bus.observed.end()) return true;  // 从未探明：宁可多推一次
    has_subscribers = it->second.has_subscribers;
    checked_at = it->second.checked_at;
  }
  if (has_subscribers) return true;
  // 只有「结论是 false」这一支才读时钟：真有订阅者时热路径上没有 clock 调用。
  // 结论会过期（插件可能在上一秒刚订阅 —— apply 之后才注册 ctx.on），过期后
  // 返回 true 让调用点多推一次，派发线程会用新一轮结果刷新它。
  return NowMs() - checked_at > kSubscriberCacheTtlMs;
}

bool WaitForPluginEvents(std::int64_t timeout_ms) {
  Bus& bus = GetBus();
  std::unique_lock<std::mutex> lock(bus.mu);
  const auto idle = [&bus] { return bus.queue.empty() && !bus.busy; };
  if (idle()) return true;
  if (timeout_ms <= 0) return false;
  return bus.idle_cv.wait_for(lock, std::chrono::milliseconds(timeout_ms), idle);
}

EventBusStats GetEventBusStats() {
  Bus& bus = GetBus();
  EventBusStats stats;
  {
    std::lock_guard<std::mutex> lock(bus.mu);
    stats.queued = static_cast<std::uint64_t>(bus.queue.size());
  }
  stats.dropped = bus.dropped.load(std::memory_order_relaxed);
  stats.dispatched = bus.dispatched.load(std::memory_order_relaxed);
  return stats;
}

}  // namespace dsh::pluginhost
