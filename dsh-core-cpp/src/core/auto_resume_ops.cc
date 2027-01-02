// SPDX-License-Identifier: Apache-2.0
// src/core/auto_resume_ops.cc —— 会话自动续跑的装配层（rc2 session-auto-resume 等价物）。
//
// 原版是 Host 插件 packages/experimental/session-auto-resume：
//   * storageDomain `session_auto_resume`（running/runs/global 三张表）
//     -> 本内核一份 home_dir/session_auto_resume.json（src/autoresume/storage.h）；
//   * host-only 会话投影 `sessionAutoResumeTurn`（domain.ts:96-116）
//     -> 恢复前重放日志现算（src/autoresume/log_scan.h）；
//   * typert Remote `sessionAutoResume.watch`（流）/`decide`（一元）
//     -> WS stream 端点 + 一元 RPC（本文件 SessionAutoResumeDecide /
//        Engine::OpenAutoResumeWatch）；
//   * `ctx.agents.withoutInitiator(resolveAgent + followup)`（index.ts:292-317）
//     -> RunPrompt + SessionRunGate（与原版 steer 的「空闲即起一轮、在跑就排队」
//        同一语义；本内核一次的恢复是「注入一条 user 消息并起一轮」）。
//
// 状态机本身不在这里：src/autoresume/scheduler.cc 是纯逻辑，本文件只做 IO 与
// 线程编排。
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/autoresume/log_scan.h"
#include "dsh/autoresume/scheduler.h"
#include "dsh/autoresume/storage.h"
#include "dsh/autoresume/watch_frame.h"
#include "dsh/core/engine.h"
#include "dsh/questions/question_answer.h"

namespace dsh {
namespace fs = std::filesystem;
namespace {

/// agent-busy 的识别前缀（M2）。本内核 status.cc 没有 session/agent-busy 码，
/// 唯一的等价物是 SessionRunGate 拿不到独占闸，所以用固定前缀在调用方分类，
/// 避免把它伪装成 session/not-found。
constexpr char kAgentBusyMarker[] = "session/agent-busy: ";

std::int64_t NowMillis() {
  using namespace std::chrono;
  return static_cast<std::int64_t>(
      duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count());
}

/// 端点 args 既可能是 {request:{...}}（kRequest），也可能是平铺（kFlat），两种都认。
const Json& Body(const Json& args) {
  const Json* request = args.find("request");
  return (request != nullptr && request->is_object()) ? *request : args;
}

std::vector<std::string> StringList(const Json& body, const char* key) {
  std::vector<std::string> out;
  const Json* value = body.find(key);
  if (value == nullptr || !value->is_array()) return out;
  for (const Json& item : value->array()) {
    if (item.is_string() && !item.as_string().empty()) out.push_back(item.as_string());
  }
  return out;
}

/// 「这个会话还在本进程里跑」的判据（原版 :257 的 agents.get(id)?.status !== 'running'）。
bool AutoResumeIsRunning(const std::string&, void* user) {
  (void)user;
  // 扫描发生在 Start() 末尾，此时本进程还没有任何一轮在跑，所以恒为 false。
  // 保留回调形态是为了与状态机接口一致，并为将来「插件重载」场景留位置。
  return false;
}

}  // namespace

// ---------------------------------------------------------------- 启动 / 停止

void Engine::StartAutoResume() {
  auto_resume_storage_.reset();
  auto_resume_.reset();
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    auto_resume_stopping_ = true;  // 先三位：下面的装载失败时要能干净退出
  }
  const autoresume::Config config = ResolveAutoResumeConfig();
  auto_resume_storage_ = std::make_unique<autoresume::Storage>(
      (fs::path(config_.home_dir) / "session_auto_resume.json").string());
  autoresume::PersistentState state;
  const Status loaded = auto_resume_storage_->Load(&state);
  if (!loaded) {
    // 读坏了按首次启动处理（原版 domain 打开失败也只影响续跑，不影响 Host 启动）。
    state = autoresume::PersistentState();
  }
  auto_resume_settled_ = state.settled;
  // 原版 :149：上次进程 settled 与否（存储里 written 的 global.settled）。
  const autoresume::PreviousRun previous =
      state.settled ? autoresume::PreviousRun::kSettled : autoresume::PreviousRun::kUnsettled;
  auto scheduler = std::make_unique<autoresume::Scheduler>(
      config, NowMillis(),
      std::to_string(NowMillis()) + "-" +
          std::to_string(static_cast<unsigned long long>(std::rand())));
  scheduler->ReplaceEarlierRuns(std::move(state.runs));
  std::vector<std::string> to_resume = scheduler->StartScan(
      previous, std::move(state.markers), &AutoResumeIsRunning, nullptr);
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    auto_resume_ = std::move(scheduler);
    auto_resume_stopping_ = false;
    auto_resume_settle_stop_.store(false);
    // 原版 :153-154：启动先把 settled 写成 false，再起 settle 计时 —— 进程若在
    // settleMs 之内退出（崩溃循环），下次启动看到的就是 unsettled。
    auto_resume_settled_ = false;
    PersistAutoResumeLocked();
  }
  PublishAutoResume();

  // 原版 :159：armSettle 一次。线程在 settleMs 之后把 settled 写回 true。
  const std::int64_t settle_ms = config.settle_ms;
  auto_resume_settle_thread_ = std::thread([this, settle_ms]() {
    std::unique_lock<std::mutex> lock(auto_resume_mu_);
    auto_resume_settle_cv_.wait_for(lock, std::chrono::milliseconds(settle_ms),
                                    [this] { return auto_resume_settle_stop_.load(); });
    if (auto_resume_settle_stop_.load() || auto_resume_stopping_) return;
    lock.unlock();
    MarkAutoResumeSettled();
  });

  // 原版 :165-166：publish + pump。
  //
  // **不在这里 pump**：本函数由 Engine::Start() 在中途调用，后面还有 scheduler_
  // 的构造与插件异步载入。原版是 Host 完全启动后才激活插件，本内核若在 Start 内
  // 就起恢复 worker，worker 会立刻 RunPrompt（发模型请求、写日志），此时引擎尚未
  // 就绪 —— 一旦出现异常，用户看到的就是「强杀后重开、所有会话不响应」。
  // 改为只 publish，由 Start() 末尾调 PumpAutoResume()（见 engine.cc）。
  PublishAutoResume();
}

void Engine::StopAutoResume() {
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_stopping_) return;
    auto_resume_stopping_ = true;
  }
  auto_resume_settle_stop_.store(true);
  // 唤醒 settle 线程（condition_variable 需持锁 notify 才稳妥）。
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    auto_resume_settle_cv_.notify_all();
  }
  if (auto_resume_settle_thread_.joinable()) auto_resume_settle_thread_.join();
  // 等所有恢复 worker：它们会写报告，必须在本函数返回前结束（原版 :136-138）。
  //
  // **必须在 auto_resume_mu_ 下取句柄再 join**：worker 结束时会调 PumpAutoResume()，
  // 那里持 auto_resume_mu_ 对 auto_resume_workers_ push_back。早先这里无锁遍历该
  // vector 并逐个 join，与并发的 push_back 构成数据竞争（迭代器失效 -> 崩溃/UB），
  // 正是「强杀后重开不可用」的可疑根因之一。现在：先持锁把 vector 整体换出来，
  // 再在锁外 join 换出来的那些句柄（此时没人能再往里追加 —— stopping 已置位，
  // worker 的 continue_pump 分支不会再 pump）。
  std::vector<std::thread> workers;
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    workers.swap(auto_resume_workers_);
  }
  for (std::thread& worker : workers) {
    if (worker.joinable()) worker.join();
  }
  // watch 流：Stop 之后不再有帧（连接由 Stop 统一清理）。
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    auto_resume_watchers_.clear();
  }
}

// ---------------------------------------------------------------- 存储 / 推送

void Engine::PersistAutoResume() {
  // 原版 :429-447：storing 之后一律不写；写失败只记日志（丢一次标记最多少续一次）。
  std::lock_guard<std::mutex> lock(auto_resume_mu_);
  if (auto_resume_stopping_ || auto_resume_ == nullptr || auto_resume_storage_ == nullptr) return;
  autoresume::PersistentState state;
  // settled 由 settle 计时线程负责；这里保留存储里已有的值，只改标记与报告。
  state.settled = auto_resume_settled_;
  state.markers = auto_resume_->markers();
  state.runs = auto_resume_->earlier_runs();
  (void)auto_resume_storage_->Save(state);
}

void Engine::MarkAutoResumeSettled() {
  std::lock_guard<std::mutex> lock(auto_resume_mu_);
  if (auto_resume_stopping_ || auto_resume_ == nullptr || auto_resume_storage_ == nullptr) return;
  auto_resume_settled_ = true;
  PersistAutoResumeLocked();
}

void Engine::PersistAutoResumeLocked() {
  // 调用方已持 auto_resume_mu_。
  autoresume::PersistentState state;
  state.settled = auto_resume_settled_;
  state.markers = auto_resume_->markers();
  state.runs = auto_resume_->earlier_runs();
  (void)auto_resume_storage_->Save(state);
}

void Engine::PublishAutoResume() {
  // 原版 :449-455：整帧替换 view，再逐个唤醒订阅者。
  //
  // **每条 watcher 各自一帧**：帧必须带 `streamId`，客户端按 `frame['streamId'] ===
  // _autoResumeStreamId` 分流（dsh-flutter client.dart:1612）。早先这里只构造**一份**
  // 无 streamId 的字符串广播给所有人，客户端把它当未知 item 丢弃 —— 恢复卡永不出现。
  // watcher 的 key 就是该流的 streamId，view 由调用方各拷一份（不同帧不能共用同一
  // 个字符串对象，否则将来若加 per-stream 差异会互相污染）。
  struct Outgoing {
    std::string stream_id;
    std::function<void(const std::string&)> send;
  };
  std::vector<Outgoing> sends;
  Json view;
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_ == nullptr) return;
    view = auto_resume_->View();
    sends.reserve(auto_resume_watchers_.size());
    for (const auto& kv : auto_resume_watchers_) sends.push_back(Outgoing{kv.first, kv.second.send});
  }
  for (const Outgoing& out : sends) {
    if (!out.send) continue;
    // 帧构造收在 autoresume::BuildWatchFrame（纯函数，探针逐字节钉住 streamId）。
    out.send(autoresume::BuildWatchFrame(out.stream_id, view).dump());
  }
}

Json Engine::AutoResumeView() {
  std::lock_guard<std::mutex> lock(auto_resume_mu_);
  if (auto_resume_ == nullptr) return Json(JsonObject{});
  return auto_resume_->View();
}

// ---------------------------------------------------------------- 观察事件

void Engine::ObserveAutoResume(SessionRuntime* session, const SessionEvent& event) {
  if (session == nullptr) return;
  const bool is_subagent = session->folder.header().origin == "subagent";
  if (is_subagent) return;  // 原版 :228：subagent 从不标记
  // 状态机在 auto_resume_mu_ 之下调用（它会改标记表）。
  std::lock_guard<std::mutex> lock(auto_resume_mu_);
  if (auto_resume_stopping_ || auto_resume_ == nullptr) return;
  // 标题：原版 :239 用投影里的 title；本内核把最新标题放在 SessionRuntime::title，
  // 由 AppendEvent 在折叠之前更新。
  std::optional<std::string> title;
  const std::string& current_title = session->folder.title();
  if (session->folder.has_title() && !current_title.empty()) title = current_title;
  const bool markers_changed = auto_resume_->Observe(
      session->session_id, false, event.type, event.data, title);
  if (!markers_changed) return;
  PersistAutoResumeLocked();
}

// ---------------------------------------------------------------- 视图订阅

Status Engine::OpenAutoResumeWatch(const std::string& connection_key, StreamSink* sink,
                                   const std::string& stream_id) {
  if (sink == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "sink is null");
  // watcher 的 send 捕获 SinkPtr（不是裸指针）：连接读线程在 HandleWsClose 之后
  // 会释放自己的 sink；PublishAutoResume 锁外发送时可能已把 send 拷进局部批次，
  // 强引用把 sink 保活到发送结束。HandleWsClose 也会按 connection_key 摘 watcher。
  const SinkPtr held = HoldSink(sink);
  const auto send = [held](const std::string& text) {
    if (held) (void)held->SendText(text);
  };
  bool stopping = false;
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_stopping_ || auto_resume_ == nullptr) {
      // 服务没开（或已停）：先记下，锁外发 end 帧（见下方注释）。
      stopping = true;
    } else {
      auto_resume_watchers_[stream_id] = AutoResumeWatcher{connection_key, send};
    }
  }
  // 帧在锁外发（照 PublishAutoResume 的「锁内收集、锁外发」）：持 auto_resume_mu_
  // 写 socket 时对端不读会阻塞，而 AppendEvent（持 Engine::mu_）会经
  // ObserveAutoResume 取 auto_resume_mu_，等于把整把 mu_ 一起卡死。
  if (stopping) {
    // 服务没开（或已停）：一帧 end 收尾，客户端据此关流（与原版生成器立即返回同义）。
    (void)held->SendText(autoresume::BuildWatchEndFrame(stream_id).dump());
    return Status();
  }
  // 首帧：完整视图（原版 :180-182 的「打开时先给一帧」）。
  // 与 publish 帧同形，**必须带这条流自己的 streamId**（客户端按它分流）。
  return held->SendText(autoresume::BuildWatchFrame(stream_id, AutoResumeView()).dump());
}

// ---------------------------------------------------------------- 恢复

bool Engine::ReadAutoResumeEvents(const std::string& session_id, std::vector<Json>* out) {
  if (out == nullptr || store_ == nullptr) return false;
  std::vector<Json> raw;
  std::size_t bad = 0;
  SessionHeader header;
  bool has_header = false;
  const Status read = store_->ReadLog(session_id, &raw, &bad, &header, &has_header);
  if (!read) return false;
  // ReadLog 交出的是信封对象（{type,seq,time,data,...}），log_scan 直接读这些键。
  *out = std::move(raw);
  return true;
}

void Engine::PumpAutoResume() {
  // 原版 index.ts:275-285 的 pump：只要 worker 数没到并发上限就取一个排队会话。
  // 并发计数由调度器持有（Pump 内部按 config.concurrency 判），所以这里拿到几个
  // 就起几个线程；每个 worker 结束时再递归 pump（等价原版 :279-284 的 finally）。
  std::vector<std::string> started;
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_stopping_ || auto_resume_ == nullptr) return;
    started = auto_resume_->Pump();
  }
  for (const std::string& session_id : started) {
    // 线程句柄必须放进 auto_resume_workers_，Stop 才能 join（它在持锁区间外，
    // 所以先起线程再单独追加，避免把「起线程」放进锁里）。
    std::thread worker([this, session_id]() {
      ResumeOneAutoResume(session_id);
      // 交还配额并继续 pump。
      //
      // 停止/未初始化时**不能直接 return**：那样会把 FinishWorker 跳过（本次
      // 运行的 workers 集合里永远留着这个会话，报告与视图就跟实际不符）。
      // 原版 index.ts:279-284 的 finally 无论成败都会把这一次的占位交还，
      // 所以这里一律先交还、再决定要不要继续 pump。
      bool continue_pump = true;
      {
        std::lock_guard<std::mutex> lock(auto_resume_mu_);
        if (auto_resume_stopping_ || auto_resume_ == nullptr) {
          // 状态机已经不在（StopAutoResume 之后）：没有配额可交，停手。
          continue_pump = false;
        } else {
          (void)auto_resume_->FinishWorker(session_id);
        }
      }
      if (continue_pump) PumpAutoResume();
    });
    {
      std::lock_guard<std::mutex> lock(auto_resume_mu_);
      auto_resume_workers_.push_back(std::move(worker));
    }
  }
}

// ---------------------------------------------------------------- 配置

autoresume::Config Engine::ResolveAutoResumeConfig() const {
  // 原版 :88-99 的 Config 默认值：policy=resume、unsettledPolicy=ask、
  // settleMs=60000、concurrency=2、selectionLimit=10。
  autoresume::Config config;
  // 本内核没有 profile patch 机制；设置层若将来给出 sessionAutoResume 命名空间就照读，
  // 读不到一律用原版默认值（不是自造值）。
  if (settings_ != nullptr) {
    const settings::NamespaceView* view = settings_->Find("sessionAutoResume");
    if (view != nullptr && view->value.is_object()) {
      autoresume::Policy policy;
      if (autoresume::ParsePolicy(view->value.get_string("policy"), &policy)) config.policy = policy;
      if (autoresume::ParsePolicy(view->value.get_string("unsettledPolicy"), &policy)) {
        config.unsettled_policy = policy;
      }
      const Json* settle = view->value.find("settleMs");
      if (settle != nullptr && settle->as_int64(60000) > 0) config.settle_ms = settle->as_int64(60000);
      const Json* concurrency = view->value.find("concurrency");
      if (concurrency != nullptr && concurrency->as_int64(2) > 0) {
        config.concurrency = static_cast<int>(concurrency->as_int64(2));
      }
      const Json* limit = view->value.find("selectionLimit");
      if (limit != nullptr && limit->as_int64(10) > 0) {
        config.selection_limit = static_cast<int>(limit->as_int64(10));
      }
    }
  }
  return config;
}

// ---------------------------------------------------------------- 续跑消息投递

Status Engine::DeliverAutoResumeContinuation(const std::string& session_id) {
  // 等价于原版 :306-309 的 `agent.followup(createUserMessage(...))`。
  //
  // 本内核没有 inbox：RunPrompt 是「注入一条 user 消息并跑一轮」的唯一入口，
  // 消息本体走 thread-local pending_user_message（SessionPrompt 同一条路径）。
  // 并发保护交给 SessionRunGate：拿不到独占闸说明别的 turn 在跑，调用方那里
  // 已经按 superseded 判掉，走到这里必然是空闲态。
  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> lock(mu_);
    session = FindSession(session_id);
  }
  if (session == nullptr) return Status::Error(ErrorCode::kSessionNotFound, session_id);
  if (stopped_.load()) return Status::Error(ErrorCode::kGatewayInternal, "engine is stopping");
  if (!questions::SessionRunGate::Instance().TryAcquireExclusive(session_id)) {
    // 原版 rc2 这里抛 session/agent-busy（index.ts:293 的 resolveAgent 结果）；
    // 本内核没有这个错误码（status.cc 里没有对应枚举值），但**卡片不能显示错码**：
    // 调用方（ResumeOneAutoResume）按 message 前缀识别它并报 session/agent-busy，
    // 见 kAgentBusyMarker。标记留在存储里，下次启动再试。
    return Status::Error(ErrorCode::kSessionNotFound, std::string(kAgentBusyMarker) + session_id);
  }
  Json message(JsonObject{});
  message["id"] = Json("auto-resume-" + std::to_string(NowMillis()));
  message["role"] = Json(std::string("user"));
  JsonArray content;
  Json block(JsonObject{});
  block["type"] = Json(std::string("text"));
  block["text"] = Json(std::string(autoresume::kContinuationText));
  content.push_back(std::move(block));
  message["content"] = Json(std::move(content));
  JsonObject source;
  source.emplace_back("kind", Json(std::string("session-auto-resume")));
  message["source"] = Json(JsonObject(std::move(source)));

  // M1 修复：**不再 detach**。续跑注入必须与 StopAutoResume 的 join 对齐 ——
  // 原来的 detached 线程既不在 auto_resume_workers_（Stop 已 join 完），也不持有
  // FFI 的 EngineState 共享，dsh_engine_destroy 立即析构 Engine 时它若正处
  // RunPrompt 内就是对已析构对象访问（UAF）。
  //
  // 本函数只由 ResumeOneAutoResume 调用，而后者本身就跑在受管理的 worker 线程里，
  // 所以直接同步执行：StopAutoResume join 完 worker，就一定没有任何线程还在
  // 触碰 Engine。RunPromptWithMessage 里的 stopped_ 检查仍是第一道闸。
  {
    struct GateRelease {
      std::string session_id;
      ~GateRelease() { questions::SessionRunGate::Instance().Release(session_id); }
    } release{session_id};
    // 与 SessionPrompt 同一条纪律：交接必须在 RunPrompt 同一个线程上，
    // 所以消息体与纯文本都走 Engine 的 RunPromptWithMessage（定义在 engine.cc，
    // 那里能看到那个 thread_local）。
    (void)RunPromptWithMessage(session, message, std::string(autoresume::kContinuationText));
  }
  return Status();
}
// ---------------------------------------------------------------- 决定（decide）

Status Engine::SessionAutoResumeDecide(const Json& args, Json* value, void* user) {
  // Eng() 是 endpoints.cc 内部的匿名命名空间助手，本翻译单元看不到：直接转型
  // （注册时 user 恒为 Engine* 的 this，其它端点同理）。
  Engine* e = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "sessionAutoResume/decide needs an output slot");
  }
  // 参数形状照原版 `SessionAutoResumeDecision`（rc2
  // packages/experimental/session-auto-resume/src/types.ts:87-94）：
  //   resume: SessionId[]（必填）、dismiss: SessionId[]（必填，缺省空——
  //   原版 index.ts:206 与 :217 直接 `?? []` 访问，空白决定等价于什么都不做）、
  //   acknowledge?: SessionAutoResumeRunId[]（可选）。
  // 端点按 kFlat 注册（endpoints.cc），但为兼容既有客户端习惯，
  // Body() 同时认 {request:{...}} 包裹（与 session 系列其它端点一致）。
  const Json& body = Body(args);
  const std::vector<std::string> resume = StringList(body, "resume");
  const std::vector<std::string> dismiss = StringList(body, "dismiss");
  const std::vector<std::string> acknowledge = StringList(body, "acknowledge");
  // 原版 @Remote decide 的返回类型是 void（index.ts:204-205）：决定本身没有
  // 结果需要回给界面，副作用（入队/遗忘/删除报告）全在状态机里。
  // 本内核回一个空对象，客户端只判 ok。
  *value = Json(JsonObject{});
  // 服务没开（StopAutoResume 之后 / Start 之前）：决定没人接，按无副作用成功
  // 返回（原版服务停止后也不会再被调，这里保持一致而不是报错）。
  if (e == nullptr) return Status();
  // 锁序：只持 auto_resume_mu_，绝不嵌套 mu_（Decide 只动状态机自己的表；
  // PersistAutoResumeLocked 是「已持锁」版本，Publish/Pump 自己取锁，所以
  // 必须先放掉 auto_resume_mu_ 再调它们，否则会自锁)。
  {
    std::lock_guard<std::mutex> lock(e->auto_resume_mu_);
    if (e->auto_resume_stopping_ || e->auto_resume_ == nullptr ||
        e->auto_resume_storage_ == nullptr) {
      return Status();
    }
    // 原版 index.ts:206-221 的三段（acknowledge -> resume -> dismiss）与
    // :222 的 saveReport 都在 Scheduler::Decide 里（scheduler.cc:199-228）。
    (void)e->auto_resume_->Decide(resume, dismiss, acknowledge);
    e->PersistAutoResumeLocked();
  }
  // 原版 :223-224 的 publish + pump：**漏掉这两步，点「继续」只会把状态改掉、
  // 卡片不会刷新，也不会真的开始续跑**。
  e->PublishAutoResume();
  e->PumpAutoResume();
  return Status();
}
void Engine::ResumeOneAutoResume(const std::string& session_id) {
  autoresume::ResumeReport report;
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_stopping_ || auto_resume_ == nullptr) return;
    if (!auto_resume_->BeginResume(session_id)) return;  // 排队期间已被别人取走
  }
  PublishAutoResume();

  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> lock(mu_);
    session = FindSession(session_id);
  }
  if (session == nullptr) {
    // 原版 :337-343：标记可能比会话活得久 -> 忘记它，不报告。
    // 状态机（auto_resume_）的所有读写都在 auto_resume_mu_ 下（与 Decide / 其它
    // 恢复 worker 并发改同一张标记表）：这里原来裸调 Forget 是数据竞争。
    // PersistAutoResume/PublishAutoResume 自己会取锁，必须放在本 block 之外。
    {
      std::lock_guard<std::mutex> lock(auto_resume_mu_);
      if (auto_resume_ != nullptr) (void)auto_resume_->Forget(session_id);
    }
    PersistAutoResume();
    PublishAutoResume();
    return;
  }
  // 原版 :297 的 superseded()：会话已经在跑就不重复续跑。
  const bool running = questions::SessionRunGate::Instance().Busy(session_id);
  bool superseded = false;
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    superseded = auto_resume_stopping_ || auto_resume_ == nullptr ||
                 auto_resume_->Superseded(session_id, running);
  }
  if (superseded) {
    // 状态机把这视为 skipped（标记留给下次启动）。
    {
      std::lock_guard<std::mutex> lock(auto_resume_mu_);
      if (auto_resume_ != nullptr) {
        autoresume::ResumeReport skipped;
        skipped.outcome = autoresume::ResumeOutcome::kSkipped;
        auto_resume_->ApplyResumeReport(session_id, skipped);
        auto_resume_->EndResume(session_id);
      }
    }
    PersistAutoResume();
    PublishAutoResume();
    return;
  }
  // 原版 :300-302：最近回合其实结束了 -> 陈旧标记，忘记它。
  std::vector<Json> events;
  const bool readable = ReadAutoResumeEvents(session_id, &events);
  const autoresume::SessionScan scan =
      readable ? autoresume::ScanSessionEvents(events) : autoresume::SessionScan();
  if (readable && !autoresume::WasInterrupted(scan.latest_turn)) {
    {
      std::lock_guard<std::mutex> lock(auto_resume_mu_);
      if (auto_resume_ != nullptr) {
        autoresume::ResumeReport finished;
        finished.outcome = autoresume::ResumeOutcome::kFinished;
        auto_resume_->ApplyResumeReport(session_id, finished);
        auto_resume_->EndResume(session_id);
      }
    }
    PersistAutoResume();
    PublishAutoResume();
    return;
  }
  // 原版 :303-306：续跑消息只在「未稳定」写进存储之后才发（崩溃必须留 unsettled）。
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_stopping_ || auto_resume_ == nullptr) return;
    if (auto_resume_settled_) {
      auto_resume_settled_ = false;
      PersistAutoResumeLocked();
    }
  }
  // 原版 :306-309：followup(createUserMessage(CONTINUATION_TEXT, source))。
  // 本内核的等价物是 RunPrompt：消息先落到 pending_user_message，RunPrompt 在
  // 首个 step 的 system/message 之后把它作为 user/message 提交（与原版
  // followup 排队、下一轮取走同序）。
  const Status delivered = DeliverAutoResumeContinuation(session_id);
  if (!delivered.ok()) {
    // 原版 :335-352：失败留在卡片与报告里，不再重试。两处**如实标注**：
    //
    //   1) 原版 :336-343 把 session/not-found 当「标记比会话活得久」直接忘记；
    //      本内核会话不存在的情况在上面（FindSession == nullptr）已经处理，
    //      能走到这里的 status 只剩「闸被占」与「引擎停止」，所以不能用
    //      ErrorCodeName 直接当分类键（那会把 agent-busy 报成 session/not-found）。
    //   2) 原版 :346-347 对 session/writer-held **保留标记**（写锁属另一个进程）；
    //      本内核是**单进程**，没有 storage 写锁、也没有这个错误码（全仓 grep 0 命中），
    //      所以 writer-held 分支在本内核**不存在**，失败一律按普通失败忘记标记。
    //      多进程共享 storage root 的场景下这会与桌面语义不同，已登记在报告里。
    std::string code;
    const std::string text = delivered.message();
    if (text.rfind(kAgentBusyMarker, 0) == 0) {
      // 原版 session/agent-busy：会话正忙，标记留给下次启动。
      code = "session/agent-busy";
    } else {
      code = std::string(ErrorCodeName(delivered.code()));
    }
    report.outcome = autoresume::ResumeOutcome::kFailed;
    report.error = text;
    report.error_code = code;
    // 只有 agent-busy 保留标记（原版 :347 对 writer-held 的理由，本内核换成
    // 「另一个 turn 正在跑，下次启动/下次 decide 再试」）；其余按普通失败忘记。
    if (code != "session/agent-busy") {
      std::lock_guard<std::mutex> lock(auto_resume_mu_);
      if (auto_resume_ != nullptr) auto_resume_->Forget(session_id);
    }
  } else {
    // 原版 :310-316：flush 确认。本内核 RunPrompt 返回即表示 user/message 已随
    // turn/start 落盘（AppendEvent 同步写），所以这里是 delivered。但这只有在
    // 本轮真的开跑后才有意义：gate 已被本线程占用时说明另一个 turn 在跑。
    report.outcome = autoresume::ResumeOutcome::kDelivered;
  }
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    if (auto_resume_ != nullptr) {
      auto_resume_->ApplyResumeReport(session_id, report);
      auto_resume_->EndResume(session_id);
    }
  }
  PersistAutoResume();
  PublishAutoResume();
}

}  // namespace dsh
