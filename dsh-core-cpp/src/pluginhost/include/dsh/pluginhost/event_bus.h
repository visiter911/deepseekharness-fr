// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/include/dsh/pluginhost/event_bus.h —— 宿主事件 -> 插件订阅者的推送通道。
//
// 背景：插件用 ctx.on(name, fn)（context.cc）登记订阅，登记项落在
// PluginHost::owned_events_，由 PluginHost::EmitEvent 派发。在本模块出现之前，
// 没有任何内核代码在状态变化后调 EmitEvent —— 于是订阅者永远等不到事件，
// 插件的数据层（ctx-data.js 的 ctx.remote.$on）只能退化成「登记 + 惰性轮询」。
// 本模块就是那条缺失的「状态变化 -> 订阅者」通路。
//
// 语义（明确的取舍，不是假装）：
//   * **异步**：BroadcastPluginEvent 只把 (name, payload) 放进一个有界队列，
//     由一条后台派发线程逐个 PluginHost::EmitEvent。调用点绝不碰 JS、绝不拿
//     宿主锁，因此可以放心地放在 AppendEvent 这种热路径上。
//   * 为什么不能同步：AppendEvent 的调用方持有 Engine::mu_，而插件 handler 一旦
//     走 global.__dshHostBridge 回调内核（data_bridge.h），就会再次锁 Engine::mu_
//     —— std::mutex 不可重入，同步派发等于把内核锁死。目标端点那条路更糟：从
//     插件自己的 JS 里改目标时，宿主锁（plugin_mu_）已经在当前线程上。
//   * 有界：队列满时丢**最旧**的一条。陈旧的中间状态没有价值，新的才驱动界面。
//   * 生命周期：宿主由装配层（Engine）在 Start 里 Attach、在 Stop 里 Detach。
//     Detach 先摘指针再 join 派发线程，因此销毁宿主之前不会再有 JS 调用。
//
// 线程约定：本模块的函数可以被任意线程调用（内部自有序言）；但插件 JS 只在
// 派发线程上、且持装配层给的宿主锁执行，这与 host.h 的单线程约定一致。
#pragma once

#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <string_view>

// 需要 JSContext（InstallNeedsRenderBridge 的实参）。必须在 namespace 之外
// include：js.h 里是 C 头，放进 namespace 会把 JSContext 声明成
// dsh::pluginhost::JSContext，与其它翻译单元里的 ::JSContext 对不上。
#include "dsh/pluginhost/js.h"
// 转发事件通道（PublishForwardedEvent）的载荷类型：Json 数组。
// 放在 js.h 之后：两者都是 C/C++ 混编边界上的头，顺序保持与既有调用方一致。
#include "dsh/core/json.h"

namespace dsh::pluginhost {

class PluginHost;


/// 装配层登记宿主与它的互斥量（Engine::plugin_mu_），并启动派发线程。
///
/// 必须在插件载入与任何 BroadcastPluginEvent 之前调用；重复调用（换宿主）会先
/// 停掉旧的派发线程。
/// @param host 插件宿主；必须比 DetachEventBusHost 活得久。
/// @param host_mutex 保护 host 的那把锁（与 plugin/render、plugin/load 共用）。
void AttachEventBusHost(PluginHost* host, std::mutex* host_mutex);

/// 停掉派发线程并清空队列；之后 BroadcastPluginEvent 是空操作。
///
/// 必须在销毁宿主**之前**调用，并且**不要**在持有 host_mutex 的状态下调用：
/// 派发线程可能正持着它跑插件 JS，本函数要 join 它。
/// @param host 当前宿主；传 nullptr 表示「无论哪个，当前的就拆」。
void DetachEventBusHost(PluginHost* host);

/// 把一条宿主事件投给所有订阅它的插件。
///
/// 只入队，不同步执行 JS；没有宿主时立即返回。
/// @param name 事件名，逐字节比较（与 ctx.on(name, fn) 的名字一致）。
/// @param payload_json 载荷 JSON 文本；由 EmitEvent 解析后作为单参数传给 handler。
void BroadcastPluginEvent(std::string_view name, const std::string& payload_json);

/// @returns 该事件当前是否可能有订阅者（调用点用它跳过无谓的载荷序列化）。
///
/// 走的是派发线程回填的「探明结论」缓存：从未探明过 -> true（宁可多推一次）；
/// 探明有订阅者 -> true；探明没有且未过期（500 ms）-> false。插件热载入后最多
/// 沉默一个 TTL，之后会重新探明。
bool HasPluginEventSubscribers(std::string_view name);

/// 等队列排空且当前这条派发完成（诊断/探针用，内核运行路径不需要它）。
/// @param timeout_ms 上限；0 表示只查一次状态。
/// @returns true 表示已经排空。
bool WaitForPluginEvents(std::int64_t timeout_ms);

// ------------------------------------------------- 插件 needsRender -> 客户端
//
// 为什么还要一条「到客户端」的通路：event_bus 上面那条只把事件派给插件的
// ctx.on 订阅者（JS 侧），而 setState 之后要重画的是**客户端**（Flutter 的
// slot 宿主）。插件里点一次按钮可能连打几十个 setState，所以这里必须节流：
//
//   * 合并窗口 16 ms（trailing debounce，按插件 id + 会话 + 组件路径为键）：
//     与一帧（~16.7 ms）对齐 —— 一次交互里同一帧内的所有 setState 合成一条
//     通知，客户端一帧最多重渲染一次，RPC 量从 O(setState) 降到 O(帧)。
//     取 16 而不是更大：大于一帧的窗口会让「点完按钮到看见变化」跨帧，人眼
//     能看出迟滞；取更小（例如 0/立即）则退化成每 setState 一次 RPC。
//   * 窗口内又来 dirty 就**重新计时**（尾部合并），绝不会丢最后一次状态 ——
//     被丢的只会是中间态，而中间态对「重画一次」没有意义。
//   * 独立的一条节流线程 send（不在调用线程里 sleep）：setState 发生在
//     QuickJS 线程上，阻塞它就是阻塞插件。
//   * 客户端 sink 由装配层给（Engine::Start），锁内收集、锁外写 socket，
//     与 BroadcastWaterfall 同一套模式。

/// 客户端推送回调：收到一条 JSON 文本帧（实现方负责发给所有 $events 连接）。
using ClientEventSink = std::function<void(const std::string& json)>;

/// 插件渲染期 setState 的通知事件名（推给客户端的 value.event）。
extern const char* const kNeedsRenderEvent;

/// 往插件 context 装 global.__dshPluginNeedsRender(pluginId, componentPath, sessionId)。
///
/// 协调器（shims/reconciler.js）在「非渲染期」的 setState 上调用它；本函数只
/// 入 dirty 集合，真正的推送由节流线程做。
/// @returns 成功 true；ctx 为空返回 false。
bool InstallNeedsRenderBridge(JSContext* ctx);

/// 装配客户端 sink（Engine::Start 里调；传空函数即摘掉）。
void AttachClientEventSink(ClientEventSink sink);

/// needsRender 通道的计数（诊断用：证明节流真的合并掉了中间态）。
struct NeedsRenderStats {
  std::uint64_t coalesced = 0;  ///< 同一窗口内被合并掉的重复 dirty
  std::uint64_t pushed = 0;     ///< 真正推给客户端的条数
  std::int64_t pending = 0;     ///< 还攒着没推的条数
};

/// @returns 计数快照。
NeedsRenderStats GetNeedsRenderStats();

/// 立刻把攒着的 needsRender 全部推出去（诊断/探针用；内核运行路径不需要）。
std::int64_t FlushNeedsRender();

// ------------------------------------------------- 内核数据变化 -> 客户端
//
// 第三条通道。前两条各自只覆盖一半：
//   * 上面的 event_bus 队列只喂**插件**的 ctx.on 订阅者（JS 侧）；
//   * plugin/needsRender 只在**插件自己 setState** 时推（插件内部状态）；
// 于是剩下一个缺口：插件只是读服务端数据（ctx.remote.$on 的数据层、或者客户端
// 直接读 goals/get），内核那边（另一个客户端 / 自动轮次 / 定时任务）把数据改了，
// 界面完全没有通知。实测症状：用 RPC 直接把 goal 改回 active，界面仍停在
// 「已暂停」，必须点一下按钮（走 setState）才变。
//
// 本通道补的就是它：调用点（goal 落盘、会话事件追加）只投一条极轻的
// 「数据变了」通知，payload 只带**定位用的键**（哪个会话、哪类数据、goalId），
// 不带数据本体 —— 客户端收到后自己去重拉/重渲染，避免大载荷进热路径，
// 也避免内核替客户端决定「该显示什么」。
//
// 节流与 needsRender 完全同构（16 ms 尾部合并、按键去重、独立线程 send），
// 因此同一个 16 ms 窗口里改十次 goal 只推一条。

/// 内核数据变化的客户端事件名（推给客户端的 value.type）。
extern const char* const kKernelDataChangedEvent;

/// 数据变化的类别（payload 的 kind 字段）。
namespace data_kind {
/// 目标（goals.json）变了：create / edit / pause / resume / clear / 轮次推进。
extern const char* const kGoal;
/// 会话事件流追加了关键事件：标题 / 归档 / 轮次起止 / 用户消息 / 助手消息。
extern const char* const kSession;
}  // namespace data_kind

/// 投一条「内核数据变了」通知给所有客户端。
///
/// 只入队，不同步写 socket（调用点几乎都在持锁路径上：AppendEvent 持
/// Engine::mu_、goals 端点持 g_goals_mu）；真正的推送由节流线程做。
/// 没有客户端 sink 时是一次原子读 + 返回。
/// @param kind 变化类别，见 data_kind。
/// @param session_id 受影响的会话；空字符串表示「与具体会话无关」。
/// @param goal_id 目标 id（kind == kGoal 时给，其余留空）。
/// @param event_type 会话事件类型（kind == kSession 时给，其余留空），
///        让客户端能在合并后的通知里看出是哪类事件触发的。
void PublishKernelDataChanged(std::string_view kind,
                              const std::string& session_id,
                              const std::string& goal_id = std::string(),
                              const std::string& event_type = std::string());

/// 数据变化通道的计数（诊断用：证明合并在起作用）。
struct KernelDataChangedStats {
  std::uint64_t coalesced = 0;  ///< 同一窗口内被合并掉的重复变化
  std::uint64_t pushed = 0;     ///< 真正推给客户端的条数
  std::uint64_t dropped = 0;    ///< 没有客户端 sink 时被丢弃的条数
};

/// @returns 计数快照（诊断用）。
KernelDataChangedStats GetKernelDataChangedStats();

/// 立刻把攒着的「数据变了」全部推出去（诊断/探针用）。
std::int64_t FlushKernelDataChanged();

/// @returns 当前攒着还没推出去的数据变化条数（诊断用）。
std::int64_t PendingKernelDataChanged();

/// @returns 当前攒着还没推出去的 needsRender 条数（诊断用）。
std::int64_t PendingNeedsRender();

// ------------------------------------------------- 原版 $events 转发事件（emit）
//
// 第四条通道，也是唯一一条**形状与线协议逐字节对齐原版**的通道：
//
//   原版 @deepseek-ai/dsh-api-remotes/src/remote-events.ts:27-59 声明了 31 条
//   转发白名单（29 条 emit + 2 条 waterfall）。emit 条目在宿主事件发生时被包成
//   **{type:"emit", event, args:[...]}**（帧形见 dsh-api-gateway/src/
//   stream-protocol.ts:44-49 的 RemoteEventEmitFrame；args 是宿主监听器的
//   位置参数数组，见 dsh-api-remotes/src/index.ts:56-58 的 queue.push），
//   客户端侧逐条 subscribe（dsh-client-ui-*/src/client 里全是
//   ctx.remote.$on(name, fn)）。
//
//   本内核此前一条 emit 都没有：$events 只推 2 条 waterfall 与 2 条自创
//   （plugin/needsRender、kernel/dataChanged）。于是侧栏会话增删/状态、
//   设置文档变更、日程变更、插件安装进度这些**原版客户端本来依赖的推送**
//   一律收不到，只能轮询或被自创事件兜住（审计 A4 §4.2 #85）。
//
// 什么时候能进这张表（这是本文件的硬约束）：
//   **只有在本内核找得到真实触发点、且载荷形状与原版声明一致的条目才准进来。**
//   只在白名单里加个名字却不 emit，等于骗客户端 —— 客户端会去订阅一个永远
//   不响的源，比「明确不支持」更难排查。
//
// 已接通（9 条，逐条附原版声明；触发点见各自的 PublishForwardedEvent 调用点）：
//   * api-session/added(summary)              api-session-controller/src/types.ts:685
//       -> engine.cc CreateSession 末尾
//   * api-session/status(sessionId, running)  types.ts:698
//       -> engine.cc AppendEvent（turn/start -> true，turn/end -> false）
//   * api-session/activity(sessionId, updatedAt) types.ts:705
//       -> engine.cc AppendEvent（source.kind=="user" 的 user/message）
//   * api-session/error(sessionId, message)   types.ts:712
//       -> engine.cc RunPrompt 末尾（RunTurn 失败时）
//   * llm/adapters-updated()                  dsh-llm/src/types.ts:24
//   * llm/models-updated(provider)            dsh-llm/src/types.ts:30
//       -> endpoints.cc AfterSettingsWrite（models ns 写成功后逐条 diff）
//   * plugin-manager/changed(change)          dsh-plugin-manager/src/types.ts:455
//       -> endpoints.cc PluginSetEnabled / PluginReload / PluginSetMeta
//   * schedule/changed()                      dsh-schedule/src/types.ts:634
//       -> endpoints.cc ScheduleCreateForwarded / ScheduleEditForwarded
//   * settings/document-updated(ns, rev)      dsh-settings/src/types.ts:75
//       -> endpoints.cc AfterSettingsWrite（settings/update|replace|mutate 成功后）
//
// 未接（20 条，原因逐条见 notes/audit/A4 之后的 task-72 报告；**不在白名单里，
// 也绝不会被转发**）：
//   agent-preset/selected、api-session/removed、commands/change、
//   deepseek-account/session-expired、deepseek-account/model-sign-in-required、
//   credentials/record-updated、credentials/reference-updated、
//   cordis/request-run、cordis/request-run-resolved、cordis/dynamic-package、
//   cordis/dynamic-retract、cordis/inspect-query、cordis/inspect-query-resolved、
//   goal/activation-changed、permission-presets/catalog-changed、
//   plugin-manager/install-log、plugin-manager/install-state、
//   plugin-manager/update-state、plugin-market/changed、web/providers-changed。
//   缺的能力要真做出来才准上表。
//
// 特别说明 goal/activation-changed：core/agent_ops.cc:283-307 的 PublishGoalChanged
// 已经推了插件侧的那一条（BroadcastPluginEvent），客户端侧用的则是自创的
// kernel/dataChanged。它没有进本表，原因是 agent_ops.cc 由 task-60（目标事件溯源）
// 持有；本任务不跨文件抢写，也不先加一个「表里有、emit 在别人手里」的名字。
// task-60 落地时应在那条路径上直接 PublishForwardedEvent("goal/activation-changed"
// 写一次即可 —— 载荷形状已备好（GoalActivationChanged，dsh-goal/src/types.ts:75-87）。

/// 转发事件帧的 type 字段（原版 RemoteEventEmitFrame.type，stream-protocol.ts:46）。
extern const char* const kForwardedEmitType;

/// 一条转发事件的名字是否在「已接通」白名单里。
///
/// 存在的意义不是拦截调用方（调用点都是本仓库自己写死的常量），而是让
/// 「有哪些 emit 真的通了」在代码里只有一个可读的答案：想加一条必须先在这里
/// 登记，登记就意味着必须给出真实触发点。
/// @param event 原版 Cordis 事件名（逐字节比较）。
/// @returns 在白名单内为 true。
bool IsForwardedEmitAllowed(std::string_view event);

/// @returns 已接通白名单条数（诊断/探针用，当前 9）。
std::size_t ForwardedEmitAllowlistSize();

/// 投递一条原版 emit 转发事件给所有 $events 客户端。
///
/// 只入队，不同步写 socket：调用点大多在持锁路径上（Engine::AppendEvent 持
/// Engine::mu_、settings 端点持 SettingsStore::mutex_），而 sink 侧要再锁
/// Engine::mu_ 收集流句柄 —— 同步调用会自锁。真正的发送在推送线程上。
///
/// 与 needsRender / dataChanged 两条通道的关键差异：**不合并**。emit 是
/// 「发生了一件事」，每个载荷都要送（setting 改了 3 次客户端就该收到 3 次），
/// 所以这里是有序队列而不是 dirty 集合；队列满时丢**最旧**的一条并计数。
/// @param event 事件名；不在白名单内直接丢弃并计数（不转发未接通的名字）。
/// @param args 原版监听器的位置参数数组（wire 上的 args: [...]）。
void PublishForwardedEvent(std::string event, Json args);

/// 装配转发通道的客户端 sink（Engine::Start 里调；传空函数即摘掉）。
///
/// 与 AttachClientEventSink 分开是刻意的：两条通道的**收件人相同，语义不同**
/// （一条是「重画这个插件」，一条是「原版事件 X 发生了」）。合成一个 sink 就只能
/// 靠解析载荷来判别类型，那是把协议判断塞进传输层。
void AttachForwardedEventSink(ClientEventSink sink);

/// 转发通道计数（诊断用：证明「投了」与「真发出去了」是两件事）。
struct ForwardedEventStats {
  std::uint64_t queued = 0;   ///< 入队条数
  std::uint64_t pushed = 0;   ///< 真正交给 sink 的条数
  std::uint64_t dropped = 0;  ///< 队列满/无 sink/不在白名单被丢掉的条数
};

/// @returns 计数快照。
ForwardedEventStats GetForwardedEventStats();

/// 立刻把队列里的转发事件全部推出去（诊断/探针用；内核运行路径不需要）。
/// @returns 本次推出去的条数。
std::int64_t FlushForwardedEvents();

/// 派发通道的计数（诊断用）。
struct EventBusStats {
  std::uint64_t queued = 0;      ///< 还在队列里的条数
  std::uint64_t dropped = 0;     ///< 因队列满被丢掉的条数
  std::uint64_t dispatched = 0;  ///< 已经派发完的条数
};

/// @returns 计数快照。
EventBusStats GetEventBusStats();

}  // namespace dsh::pluginhost
