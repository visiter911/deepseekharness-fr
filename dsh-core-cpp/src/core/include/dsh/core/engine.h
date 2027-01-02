// SPDX-License-Identifier: Apache-2.0
// src/core/include/dsh/core/engine.h —— 装配层：把各模块接成一个可跑的服务器。
//
// 这是唯一同时知道所有模块的地方。其它模块之间互不依赖（只依赖 foundation），
// 装配成本集中在这里，代价是这一个文件较大，收益是下层全部可单测。
//
// 职责：
//   1. 凭据交换（GET /?token= → Set-Cookie 303）
//   2. 一元 RPC 分发（POST /api/<ns>/<method> → Router）
//   3. WebSocket 流（/api/remote.mux）：$events 瀑布 + session/follow
//   4. 会话生命周期（create / list / messages / prompt → AgentLoop）
#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <deque>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "dsh/autoresume/scheduler.h"
#include "dsh/autoresume/storage.h"
// BuildCompactionDeps 的签名用到 dsh::CompactSpec / dsh::CompactionDeps。
#include "dsh/session/compaction.h"
#include "dsh/auxiliary/auxiliary_title.h"
#include "dsh/core/json.h"
// 思考等级表 + 生效档位解析（ReasoningRank / ResolveReasoningEffort 等）定义在这里。
#include "dsh/llm/openai.h"
#include "dsh/core/status.h"
#include "dsh/plugins/inventory.h"
#include "dsh/schedule/endpoints.h"
#include "dsh/schedule/scheduler.h"
#include "dsh/schedule/store.h"
#include "dsh/session/events.h"
#include "dsh/session/store.h"
#include "dsh/settings/endpoints.h"
#include "dsh/settings/store.h"
#include "dsh/wire/router.h"

namespace dsh {

namespace llm { struct LlmConfig; }
namespace pluginhost {
class PluginHost;
}  // namespace pluginhost
namespace questions {
class WaterfallBroker;
struct PendingEvent;
}  // namespace questions
namespace tools { class FsTools; }
/// 内置 PowerShell 7 的进程内托管宿主（Android：fork + dlopen(libhostfxr)）。
namespace tools { class PwshHosted; }
class AgentLoop;
class AssistantStream;
class ShellTool;
class WorkspaceStore;
struct WorkspaceView;

/// 插件自己 listen 的一个 node:http 服务器（定义在 engine.cc，见 Engine::PluginHttpServerListen）。
///
/// 为什么在头文件里只给前置声明：服务器本体持有 std::unique_ptr<Listener> 与
/// std::thread，需要 net.h 的完整类型；而 engine.h 刻意不 include net.h（那会把
/// socket 头文件带进每个用 Engine 的编译单元）。Engine 的析构函数在 engine.cc 里
/// 定义，那里 net.h 是完整的，所以 unique_ptr 的删除器能正常实例化。
struct PluginHttpServer;

/// 引擎配置。
struct EngineConfig {
  /// $DSH_HOME（放 sessions / workspaces.json）。
  std::string home_dir;
  /// 会话默认工作目录（决定 sessions 子目录名）。
  std::string cwd;
  /// 监听地址；只接受具体 IP 字面量。
  std::string bind_host = "127.0.0.1";
  /// 0 表示由 OS 分配。
  std::uint16_t bind_port = 0;
  /// 凭据交换用的 launch token；空则自动生成。
  std::string launch_token;
  /// 模型网关（OpenAI 兼容）。
  ///
  /// 三个字段**出厂全空**：网关地址与模型 id 都取决于用户用谁家的 API，
  /// 硬编码任何一个具体服务商都会让别的用户装上去就是错的。
  /// 空值时调用方应提示「还没配置模型」，而不是拿一个默认地址去连。
  std::string llm_base_url;
  std::string llm_api_key;
  std::string llm_model;
  std::string llm_provider = "deepseek-official";
  /// 部署级沙箱/权限缺省模式（read-only / workspace-write / danger-full-access）。
  ///
  /// 语义对齐原版 dsh-sandbox-policy 的 deployment default
  /// （dsh-sandbox-policy/src/index.ts:95-97、137-143；原版 fail-safe 缺省是 read-only）。
  ///
  /// 生效顺序（原版 resolve 的优先级，dsh-sandbox-policy/src/index.ts:208-220）：
  ///   设置层 permission.mode 的**用户层** > 这里的缺省。
  /// 由 core/permission.cc 的 EffectiveSandboxMode 统一解析，工具派发前每次现算
  /// （见 engine.cc 的 cb.call_tool 第一段），所以设置页/`/权限` 命令改完下一条
  /// 工具调用立即生效。
  ///
  /// 早先这里写「仅写入会话元数据」并真的没人读——那是死配置（审计 A6 P5 判 P0），
  /// 现在它是权限判定的部署缺省值，不再是摆设。
  std::string permission_mode = "workspace-write";
  /// 默认工作区根（App 私有目录下的 workspace）。
  /// 启动时若清单为空会自动注册它，用户不必手动选。
  std::string default_workspace_root;
};

/// 模型 wire 协议。
///
/// engine 只负责「选哪个客户端去发」，具体报文与流解析在 llm/ 各自的实现里：
///   openai-chat        -> OpenAiClient::Stream（/v1/chat/completions，默认）
///   openai-responses   -> OpenAiClient::StreamResponses（/v1/responses）
///   anthropic-messages -> AnthropicClient::Stream（/v1/messages）
enum class LlmProtocol {
  kOpenAiChat = 0,
  kOpenAiResponses,
  kAnthropicMessages,
};

/// 枚举的规范名（与设置、wire 上的字符串一致）。
const char* LlmProtocolName(LlmProtocol protocol) noexcept;

/// 配置字符串 -> 枚举。未知值按 openai-chat 兜底（这是默认行为，不因为
/// 一个拼错的协议名就让会话完全发不出请求）。
///
/// 兼容设置层 models.providers[].protocol 的旧取值：
///   "openai"    -> openai-chat
///   "anthropic" -> anthropic-messages
/// 新取值 "openai-responses" / "anthropic-messages" 原样识别。
LlmProtocol ParseLlmProtocol(std::string_view text) noexcept;

// ---- 思考（推理）等级 ----
//
// 档位表与「生效档位」的**唯一实现**在 `dsh/llm/openai.h`：
//   ReasoningRank / ReasoningName / IsReasoningLevel / ResolveReasoningEffort。
// 为什么放那儿：core 依赖 llm 而不能反过来（openai.cc / anthropic.cc 也要判档位），
// 且 core/engine.h 会拽进 autoresume/plugins/schedule 等一堆模块头 ——
// 测试（dsh_tests 不链 core engine）根本 include 不动它，纯逻辑就测不到了。
//
// 档位按强弱升序：none < minimal < low < medium < high < xhigh < max。
// 这里只做同名转出，core 内既有写法（ReasoningRank(...) 等）完全不变。
using dsh::IsReasoningLevel;
using dsh::IsValidReasoningEffort;
using dsh::ReasoningName;
using dsh::ReasoningRank;
using dsh::ResolveReasoningEffort;

/// 当前生效的模型调用参数（设置层覆盖后的结果）。
struct LlmRuntime {
  std::string base_url;
  std::string api_key;
  std::string model;
  /// **本次真正生效的 provider id**（用量/请求上下文/压缩目标键的归属都用它）。
  ///
  /// 优先级与 base_url/api_key 完全同一条（CurrentLlm 里算出来的同一个 want）：
  ///   运行期 selected_provider_ > models.default_provider > config_.llm_provider。
  ///
  /// 为什么必须单独有这个字段：以前调用方各自去读 `config_.llm_provider`，那是
  /// **编译期默认**（默认 "deepseek-official"）。用户选的是别家时，用量面板的
  /// provider 却恒为 deepseek-official —— 归属错了，统计自然错。
  /// 空串 = 设置层没解析出 provider（调用方回落 config_.llm_provider）。
  std::string provider;
  /// wire 协议。优先级：models.providers[default_provider].protocol
  /// > 设置 llm.protocol > 默认 openai-chat。
  LlmProtocol protocol = LlmProtocol::kOpenAiChat;
  /// 本次生效的思考等级（已按当前模型的能力上限裁剪）：none/low/medium/high。
  /// 由 CurrentLlm 每轮现算，保证「设置里改完下一条消息就变」。
  std::string reasoning_effort = "none";
  /// 当前模型声明的能力上限（models[*].reasoning），供目录/UI 决定能选哪几档。
  std::string reasoning_cap = "none";
  /// 当前模型的**可选等级集合**（models[*].reasoning_levels），已归一化：
  /// 只含合法档位（**含 "none"**）、按强弱升序（none 最前）、已去重。
  /// 空 = 未配置，沿用旧语义（choices = none..reasoning_cap 全档）；
  /// 非空 = 只有这些档可选（客户端据此渲染多选 chips，直接照这份列）。
  std::vector<std::string> reasoning_levels;
  /// 关闭思考时用的兼容写法（空串＝沿用协议默认）。
  /// 取值目前只认 "deepseek"：none 发送 thinking:{type:"disabled"}，
  /// 其余档再发 thinking:{type:"enabled"}（桌面版 compat.thinkingFormat 的等价物）。
  std::string thinking_format;
};

/// 一条已建立的 WebSocket 连接（由传输层提供写回通道）。
class StreamSink {
 public:
  virtual ~StreamSink() = default;
  /// 投递一个文本帧；返回失败表示连接已断，引擎应清理该连接的所有流。
  virtual Status SendText(const std::string& text) = 0;
  /// 返回指向自己的强引用（传输层用 enable_shared_from_this::shared_from_this）。
  ///
  /// Engine 把 sink 存进 followers / connection_streams_ / deferred_sends_ 以及
  /// 「锁内收集、锁外发送」的局部批次时，用 HoldSink 取强引用保活：连接读线程
  /// 在 HandleWsClose 之后就会释放自己的 sink，若批次里只剩裸指针，锁外 SendText
  /// 会打到已析构的 ConnectionSink 上（UAF）。
  /// 默认返回空 = 不是 shared_ptr 管理的 sink（探针里的栈对象），HoldSink 用不拥有
  /// 的别名指针兜底，生命周期仍由调用方负责（与改动前一致）。
  virtual std::shared_ptr<StreamSink> shared_this() { return nullptr; }
};

/// 引擎内部持有的 sink 强引用类型。
using SinkPtr = std::shared_ptr<StreamSink>;

/// 取得 sink 的强引用：shared_ptr 管理的 sink（真实传输层 ConnectionSink）返回
/// 它自己的 shared_ptr；非 shared_ptr 管理的 sink（探针/测试里的栈对象）返回一个
/// 不拥有的别名指针（deleter 为空），行为与改动前的裸指针一致。
inline SinkPtr HoldSink(StreamSink* sink) {
  if (sink == nullptr) return nullptr;
  SinkPtr owned = sink->shared_this();
  if (owned) return owned;
  return SinkPtr(sink, [](StreamSink*) {});
}

/// 一个会话的运行时状态（事件折叠 + 订阅者）。
struct SessionRuntime {
  std::string session_id;
  /// 用户按过「停止」：本会话后续所有轮次都立刻以 turn/end{kind:"cancelled"} 收尾。
  ///
  /// **不能**用全局 stopped_：那是引擎关机（Stop() 之后所有会话都不能再跑）。
  /// 取消是单会话的，且必须能被下一条用户消息清掉 —— 否则用户取消一次，
  /// 这个会话就永久死了。RunPrompt 在开跑时清零，SessionCancel 置位。
  std::atomic<bool> cancel_requested{false};
  std::string workspace_id;
  std::string cwd;
  std::int64_t created_at = 0;
  EventFolder folder;
  /// 尚未落盘的 wire 事件（只可能是装饰事件：session/title、session/archive）。
  ///
  /// 场景：客户端连上内核就 session/create，但用户可能一条消息都不发。
  /// 若 session/title、session/archive 立刻写盘，磁盘上就会留下只有一条
  /// title/archive 的「空会话」文件。所以这两种装饰事件在「会话还没物化且还
  /// 没有对话内容」时先折叠进 folder、同时暂存在这里，等第一条真正需要落盘的
  /// 事件到达时再按原顺序补写。
  ///
  /// **只有装饰事件会进这里**：goal/change 这类 durable 事件必须立刻物化
  /// （否则「空白会话设目标 -> 不发消息 -> 重启」就丢目标，见 AppendEvent 的
  /// 判定注释），所以它们不会出现在本向量里。
  std::vector<Json> pending_wire_events;
  /// 该会话上的 follow 订阅：streamId → sink。
  /// 持 shared_ptr：AppendEvent 的帧在锁外发送，批次要能把 sink 保活到发送结束。
  std::map<std::string, SinkPtr> followers;
};

class Engine final {
 public:
  /// 这条会话的 origin 是否属于「不进列表」的两类（rc2 的 list 语义）。
  ///
  /// 依据 rc2 `api/session-controller/src/list.ts:181-183`：
  /// subagent 与 side 不是侧栏行，rewind 是普通行。判据取持久化的会话头：
  /// 热会话看运行期缓存的 header，冷会话读盘（只读首行）。
  ///
  /// 为什么放在 public：`src/core/endpoints.cc` 的 SessionList 与单测都要用；
  /// 实现本身只读，不改变任何会话状态。
  bool SessionOriginUnlisted(const std::string& session_id);

  /// 运行期缓存里的 origin；**调用方必须已持 `mu_`**（本函数不自锁）。
  ///
  /// `SessionList` 持 mu_ 遍历 `sessions_` 时用它；用 SessionOriginUnlisted 会
  /// 在同一个 std::mutex 上二次加锁（不可重入 → 自死锁，1.9.13 回归）。
  std::string OriginOfLocked(const std::string& session_id) const;

  explicit Engine(EngineConfig config);
  ~Engine();

  Engine(const Engine&) = delete;
  Engine& operator=(const Engine&) = delete;

  /// 初始化：建目录、加载工作区、注册端点。
  Status Start();

  /// 停止：断开所有流、等后台任务。
  void Stop();

  // ---- 传输层入口 ----

  /// 处理一个进站 HTTP 请求；写出完整响应字节。
  ///
  /// 五参数形态是传输层的既有调用（只带 cookie 头）。插件路由（ctx.webServer）
  /// 的 handler 需要读 req.headers（dsh-live-tps 靠 host / origin /
  /// sec-fetch-site 判来源可信），所以另给出六参数重载，由 Server 传入全量表。
  Status HandleHttp(const std::string& method, const std::string& target,
                    const std::string& cookie_header, const std::string& body,
                    std::string* response_bytes);

  /// 六参数形态：@param headers 完整请求头（头名已小写），null 表示调用方没给
  ///        （此时插件路由的 req.headers 退化成「cookie + host」最小集）。
  Status HandleHttp(const std::string& method, const std::string& target,
                    const std::string& cookie_header, const std::string& body,
                    std::string* response_bytes,
                    const std::map<std::string, std::string>* headers);

  /// 处理一个 WebSocket 帧（文本）。
  /// @param connection_key 连接标识（同一连接的多条流共用）。
  /// @param sink 回写通道；引擎不持有其生命周期。
  Status HandleWsFrame(const std::string& connection_key, StreamSink* sink,
                       const std::string& text);

  /// 连接断开：清理该连接上的全部流。
  void HandleWsClose(const std::string& connection_key);

  // ---- 供 FFI 读取 ----

  const EngineConfig& config() const noexcept { return config_; }
  const std::string& launch_token() const noexcept { return launch_token_; }
  std::uint16_t bound_port() const noexcept { return bound_port_.load(); }
  void set_bound_port(std::uint16_t port) noexcept { bound_port_.store(port); }

  /// 插件宿主（未启动时 nullptr）。调用方必须持 plugin_mu_（见 host.h 的线程约定）。
  ///
  /// 为什么把锁单独暴露：PluginHost 内部持有一个 JSRuntime，QuickJS 只允许
  /// 单线程访问，而 RPC 分发发生在服务线程上（可能并发），所以串行化只能由
  /// 装配层做。所有用到宿主的端点（render/invoke/load/unload/reload）都必须
  /// 先 lock 这把锁，再碰 plugin_host_。
  pluginhost::PluginHost* plugin_host() const noexcept { return plugin_host_.get(); }
  std::mutex& plugin_mutex() noexcept { return plugin_mu_; }

 private:
  // ---- 端点实现 ----
  void RegisterEndpoints();

  // ---- 自动上下文压缩（rc3 agent/pre-step 的 compactIfNeeded 等价物）----
  /// step 边界上的自动压缩。由 `AgentLoop` 的 `LoopCallbacks::auto_compaction`
  /// 在**每个 step 一次**（attempt 重试不会重入）调用。
  ///
  /// 流程（逐条对齐 `dsh-compaction-basic/src/index.ts:348-403,414-429`）：
  ///   1. `auto_compaction == false` -> 直接返回（原版 `:169`）；
  ///   2. 读 compaction 设置 -> `ResolveCompactPolicy` -> `ContextWindowForModel`/
  ///      `MaxOutputForModel` -> `DecidePressure`；
  ///   3. 未越阈值 -> 静默返回；
  ///   4. 越阈值 -> `MeasureSurface`（若无）-> `SelectCompactableRange(..., spec.retain_tokens)`
  ///      -> 区间为 null 时静默返回 -> `RunCompactionTransaction`
  ///      （owner=current-turn、stability=whole-surface、source_command_id 空）。
  ///
  /// **任何失败都只记日志并返回**：绝不中断本轮（原版 `:221-228` 只 warn 后继续）。
  /// **从不抛异常/不写 turn/end**；本函数返回 void 正是为了让调用方无法据此
  /// 改变控制流。
  /// @param session 当前会话（非空）。
  /// @returns true = 这次真的写了日志（剪枝或摘要），调用方据此重建 history_。
  bool AutoCompactAtStepBoundary(SessionRuntime* session);

  /// 子代理继承创建者环境 id（0.4 environment/change）：
  /// 会话头 origin=subagent 时，沿 parentSession 逐级向上，取创建者日志里**最后一条**
  /// `environment/change` 的 id。找不到（或不是子代理）返回空串 = 不写、不报错。
  std::string InheritedEnvironmentId(SessionRuntime* session);

  // ---- 0.4 会话标题 LLM 提供方（原版 session-title-first-prompt-llm）----
  //
  // 触发条件（上游 sessionTitle 服务 + first-prompt 提供方）：
  //   * 全新会话、非 fork、无父会话、非 subagent；
  //   * **恰有一条**合格的人类 user 消息（source.kind=='user' 且规范化后非空）；
  //   * 已有 fallback 标题**不阻止**被 LLM 标题替换（上游是后写覆盖）。
  // 行为：在后台线程跑一次，**不阻塞**主 agent；较新的请求取代旧的工作；
  // 失败只警告、保留 fallback、不重试（本内核没有 refresh 机制，见汇报）。
  void MaybeGenerateSessionTitle(SessionRuntime* session);

  /// 该会话是否已经在做标题生成（诊断/测试用）。
  bool TitleRequestInFlight(const std::string& session_id);

  /// 标题请求的启发式：设置层没配 models/providers 时的目录兜底。
  /// 返回空串 = 不认这个模型（上游 llm.isModelInCatalog 失败）。
  std::string TitleCatalogProvider(const std::string& model) const;

  /// 一次标题生成用的路由与推理等级（设置解析结果）。
  struct TitleRoute {
    std::string provider;
    std::string model;
    std::string base_url;
    std::string api_key;
    std::string protocol;
    std::string thinking_format;
    std::string idle_provider;
    std::string effort;
    std::int64_t context_window = 0;
  };
  /// 解析本次标题请求的路由（失败时 Status 的 code 描述原因）。
  Status ResolveTitleRoute(const std::string& primary_provider,
                             const std::string& primary_model, TitleRoute* out) const;
  /// gateway 目录：provider 存在且列出了该 model。
  bool TitleModelInCatalog(const std::string& provider, const std::string& model) const;

  // ---- 0.4 image_search：两种「内核侧」图片输入解析 ----
  /// 取该会话**最近一条 user/message** 里的**最后一张** image 附件，读回字节并转 base64。
  /// @param base64_out 成功时写入纯 base64（无 data: 前缀）。
  /// @param error 失败时写入人读原因（无图 / 读不到 / 校验不过 / 超 32 MiB）。
  Status LatestUserImageBase64(const std::string& session_id, std::string* base64_out,
                               std::string* error);
  /// 读本地绝对路径图片文件并转 base64（<= 32 MiB）。
  /// @param error 失败时写入人读原因（非绝对路径 / 不存在 / 过大 / 读取失败）。
  Status ReadLocalImageBase64(const std::string& path, std::string* base64_out,
                              std::string* error);

  /// 构造压缩事务的依赖注入（读日志 / append / summarize / 取消位 / 预算）。
  ///
  /// 手动端点 `session/compact` 与自动路径**共用这一份**：两条路径的语义相同，
  /// 各写一份会在摘要调用、append 锁、取消位这些地方漂移。
  /// @param session     目标会话。
  /// @param spec        `ResolveCompactSpec` 的产物（`max_tokens` 取摘要输出上限）。
  /// @param reserved    输出预留 O。
  /// @param summary_max 摘要调用输出上限。
  /// @param out         成功时写入。
  Status BuildCompactionDeps(SessionRuntime* session, const dsh::CompactSpec& spec,
                             std::int64_t reserved, std::int64_t summary_max,
                             dsh::CompactionDeps* out);

  // ---- 流管理 ----
  Status HandleStreamOpen(const std::string& connection_key, StreamSink* sink,
                          const Json& frame);
  Status HandleStreamItem(const std::string& connection_key, StreamSink* sink,
                          const Json& frame);
  void HandleStreamCancel(const std::string& connection_key,
                          const std::string& stream_id);

  /// 打开 $events 流：下发 ready 帧并记住 clientId。
  Status OpenEventsStream(const std::string& connection_key, StreamSink* sink,
                          const std::string& stream_id);

  /// 打开 session/follow：下发 snapshot，之后增量由 AppendEvent 推送。
  Status OpenSessionFollow(const std::string& connection_key, StreamSink* sink,
                           const std::string& stream_id, const Json& args);

  /// 追加一条持久事件：写盘 + 折叠 + 广播给 followers。
  ///
  /// **锁契约（重要）**：本函数**不取 `mu_`**，前提是**调用方已持 `mu_`**。
  /// 全部 20+ 个调用点（`session_ops` 的 archive/title、`endpoints.cc:999` 的
  /// 标题、`engine.cc` 的 loop emit / schedule / session 事件、`team`/`agent_ops`
  /// 的宏）都在 `mu_` 临界区内调用它，语义是「持锁者把一批变更一次性折进日志」。
  ///
  /// [AppendEventLocked] 是同一实现的**自解释别名**：与 L2 的
  /// [InboxSpliceLocked] 配对使用，从名字上就能看出「调用方已持锁」，
  /// 避免有人误以为它内部会自己加锁而再包一层 `lock_guard(mu_)`（那会自死锁，
  /// 因为 `mu_` 是非递归 `std::mutex`）。
  void AppendEvent(SessionRuntime* session, SessionEvent event);

  /// 与 `AppendEvent` **同一实现**（别名），仅用于在调用点显式表达「已持锁」。
  /// 内部会断言式地复用 `AppendEvent`（不新增加锁逻辑）。
  void AppendEventLocked(SessionRuntime* session, SessionEvent event) {
    AppendEvent(session, std::move(event));
  }

  /// 把 AppendEvent 在 `mu_` 内收集到的 follower 帧统一发出去。
  ///
  /// **锁契约**：调用方必须**未持 `mu_`**（内部会取 `mu_` 取批）。AppendEvent 的
  /// 调用方都持 `mu_`，所以 AppendEvent 只把 (sessionId, sink, frameText) 压进
  /// `deferred_sends_`；释放 `mu_` 之后必须调用本函数。发送在 `flush_mu_` 下
  /// 串行（保证同一 sink 的帧序），发送失败（含写超时）的 sink 再短锁从该会话的
  /// followers 摘掉。把 SendText 放在 `mu_` 之外，是为了避免「对端不读 socket →
  /// 写阻塞 → mu_ 被永久占住 → 所有 RPC 一起卡死」。
  void FlushDeferredSends();

  // ---- 会话自动续跑（rc2 session-auto-resume 的内核等价物）----
  //
  // 原版是 Host 插件：storageDomain 三张表 + host-only 投影 + typert Remote
  // 命名空间（sessionAutoResume/watch 流与 decide）。本内核没有那三套机制，
  // 等价实现是：一份 JSON 存储（src/autoresume/storage.h）、重放日志现算投影
  // （src/autoresume/log_scan.h）、WS stream 端点 + 一元端点（本文件下面两个
  // Op* 函数）。状态机本身在 src/autoresume/scheduler.cc，不碰 IO。

  /// 启动时读存储、判定上次运行是否 settled、扫描标记并按策略排队恢复。
  /// @returns 恢复失败不影响引擎启动（原版 index.ts:160-165 的 try/catch 同一口径）。
  void StartAutoResume();

  /// 停止：不再写存储，也不再恢复（原版 :132-140 的 stopped 语义）。
  void StopAutoResume();

  /// 一个会话事件对续跑标记的影响（原版 index.ts:227-247 的 observe）。
  void ObserveAutoResume(SessionRuntime* session, const SessionEvent& event);

  /// 把当前状态落盘（原版 :425-447 的 write/store：停止之后一律不写）。
  void PersistAutoResume();

  /// 推一帧完整视图给所有订阅者（原版 :449-455 的 publish）。
  void PublishAutoResume();

  /// 当前完整视图（原版 types.ts:74-84 的 SessionAutoResumeView）。
  Json AutoResumeView();

  /// `sessionAutoResume/decide` 端点（原版 :204-225）。
  static Status SessionAutoResumeDecide(const Json& args, Json* value, void* user);

  /// `sessionAutoResume/watch` 流端点（原版 :175-195）。
  Status OpenAutoResumeWatch(const std::string& connection_key, StreamSink* sink,
                             const std::string& stream_id);

  /// 按并发上限启动恢复 worker（原版 :275-285 / :287-356）。
  void PumpAutoResume();

  /// 恢复一个会话：确认被中断 -> 守「未稳定」标志 -> 注入续跑消息 -> 等持久化确认。
  void ResumeOneAutoResume(const std::string& session_id);

  /// 读取会话日志事件（供 log_scan 用）；读不到返回 false。
  bool ReadAutoResumeEvents(const std::string& session_id, std::vector<Json>* out);

  /// 读配置（原版 :88-99 的 Config；本内核读设置层同名命名空间，读不到用原版默认值）。
  autoresume::Config ResolveAutoResumeConfig() const;

  /// 投一条续跑消息并起一轮（原版 :306-309 的 agent.followup）。
  Status DeliverAutoResumeContinuation(const std::string& session_id);

  /// 把一条现成的 user 消息交给本线程的 RunPrompt（引擎内部的 pending 交接）。
  ///
  /// 定义在 engine.cc 里，因为 pending_user_message 是那个翻译单元的 thread_local；
  /// 其它翻译单元（session_ops / auto_resume_ops）通过它投递消息，与 SessionPrompt
  /// 走同一条「消息体 + 纯文本」入口。
  Status RunPromptWithMessage(SessionRuntime* session, const Json& message,
                              const std::string& text_for_pending);

  /// settle 到点：把 settled 写回 true（原版 :368-370）。
  void MarkAutoResumeSettled();

  /// 已持 auto_resume_mu_ 的落盘（内部使用）。
  void PersistAutoResumeLocked();

  /// 向所有连接的 $events 流投递一个瀑布事件。
  void BroadcastWaterfall(const questions::PendingEvent& pending);

  /// 把插件 setState 的重绘通知投给所有 $events 流。
  ///
  /// @param value_json 事件 payload 本体（{type,event,pluginId,componentPath?,
  ///        sessionId?}），由 pluginhost::event_bus 的节流线程产生。
  /// 端到端：插件 setState -> 协调器 __dshPluginNeedsRender -> event_bus
  /// 16ms 合并 -> 这里 -> 客户端 -> 只重渲染该 plugin 的 slot。
  void BroadcastPluginNeedsRender(const std::string& value_json);

  /// 把一条原版 emit 转发事件投给所有 $events 流。
  ///
  /// @param value_json 事件 payload 本体（{type:"emit", event, args}），由
  ///        pluginhost::event_bus 的转发线程产生。端到端：
  ///        宿主状态变化 -> PublishForwardedEvent -> 转发线程 ->
  ///        这里 -> 客户端 -> ctx.remote.$on(name, fn) 的回调。
  /// 形状依据：原版 RemoteEventEmitFrame（dsh-api-gateway/src/stream-protocol.ts:44-49）。
  void BroadcastForwardedEvent(const std::string& value_json);

  /// 向某会话的 followers 投递一个 assistant-stream chunk。
  void BroadcastChunk(SessionRuntime* session, const Json& chunk);

  /// 向所有 workspace/follow 订阅者投递一个 upsert。
  /// 新建工作区后必须推，否则客户端清单不会更新（只有 baseline 是全量）。
  void BroadcastWorkspaceUpsert(const WorkspaceView* workspace);
  /// 0.4：把任意 workspace/follow 增量（value 已是 {type,...}）发给所有 workspace 流。
  void BroadcastWorkspaceValue(Json value);

  // ---- 会话 ----
  SessionRuntime* FindSession(const std::string& session_id);
  /// @param session_id 指定会话 id；空串表示现生成 `session-<uuid>`（默认行为）。
  ///        定时任务的 new_once 必须指定预留 id，否则每次触发都会换一个会话。
  /// @param workspace_id 空串表示不归属任何工作区。
  /// @param cwd 空串表示用 config_.cwd。
  /// @param lineage 非空时用它的血缘字段覆盖默认值（子代理 S1-a 用）。
  ///        为 nullptr 时行为与旧签名**逐字节相同**（isSeeded=false、depth=0、
  ///        parentSession/origin 留空），既有调用方（session_ops 的 fork、
  ///        endpoints 的 session/create、scheduler 的 new_once）一个都不用改。
  ///
  /// 只接受四个血缘位（parentSessionId / origin / delegationDepth / isSeeded）：
  /// 其余字段（version/id/createdAt/cwd）始终由本函数按现场状态填，避免
  /// 调用方写出自相矛盾的头（例如 createdAt 与 folder 的创建时间不一致）。
  struct SessionLineage {
    std::string parent_session_id;
    std::string origin;
    std::int64_t delegation_depth = 0;
    bool is_seeded = false;
  };
  SessionRuntime* CreateSession(const std::string& workspace_id,
                                const std::string& cwd,
                                const std::string& session_id = std::string(),
                                const SessionLineage* lineage = nullptr);
  Status LoadSessions();

  /// 跑一轮对话（在后台线程上）。
  void RunPrompt(SessionRuntime* session, const std::string& text);
  /// 0.4 rc.1 inbox driver 线程：调用方必须已用 SessionRunGate::TryAcquireExclusive 占住
  /// 该会话的闸（本函数开的线程退出时 Release）。线程内循环消费 inbox 直到没有待发消息。
  void SpawnInboxDriver(SessionRuntime* session);

  // ---- 端点 handler（签名受 wire::Router 约束：自由函数 + void*） ----
  static Status SessionList(const Json& args, Json* value, void* user);
  static Status SessionCreate(const Json& args, Json* value, void* user);
  static Status SessionMessages(const Json& args, Json* value, void* user);
  static Status SessionPrompt(const Json& args, Json* value, void* user);
  static Status SessionCancel(const Json& args, Json* value, void* user);

  // ---- 0.4 rc.1 inbox（agent/inbox/spliced）：next-turn / next-step 两队列 ----
  /// 在会话 inbox 的一个队列上落盘一次 agent/inbox/spliced（原版 ReactLoopInbox.mutate 的落盘半边）。
  /// @param target "next-turn" | "next-step"。
  /// @param start  <0 = 追加到末尾（append）；否则按原版 splice 归一化（越界夹取）。
  /// @param delete_count 要移除的条数（0 = 纯插入）。
  /// @param discard_removed true = outcome:'canceled'（公开 splice/remove/replace）；false = claim。
  /// @param removed 输出被移除的消息（可空）。
  /// @returns 落盘事件 seq；0 = 会话不存在或参数非法。
  std::int64_t InboxSplice(const std::string& session_id, const std::string& target,
                           std::int64_t start, std::int64_t delete_count,
                           const std::vector<Json>& inserted, bool discard_removed,
                           std::vector<Json>* removed = nullptr);

  /// **调用方已持 `mu_`** 时用的 InboxSplice（L2 的原子临界区基础）。
  ///
  /// 为什么要有它：`session/updateQueue` 的「按 itemId 定位」与「按定位结果 splice」
  /// 必须在同一把锁里完成，否则中间会被 driver 的 `InboxClaim` 或并发的队列请求
  /// 把条目移走 —— 保存下来的 index 失效，可能删/改到**另一条消息**，或让 remove
  /// 在长度变短时被夹成 0 条而静默「成功」。
  ///
  /// 前置条件：调用方已持 `mu_`（本函数不自取锁，也不做 FindSession 之外的校验）。
  /// 与 [AppendEvent] 的约定一致（它也假定调用方持锁）。
  /// @returns 落盘事件 seq；0 = 会话不存在或参数非法。
  std::int64_t InboxSpliceLocked(SessionRuntime* session, const std::string& target,
                                 std::int64_t start, std::int64_t delete_count,
                                 const std::vector<Json>& inserted, bool discard_removed,
                                 std::vector<Json>* removed = nullptr);

  /// **调用方已持 `mu_`** 时落盘一条 `agent/inbox/moved`：把一条消息从一个队列
  /// 原子地搬到另一个队列（L2 跨进程原子性的落盘半边）。
  ///
  /// 与 [InboxSpliceLocked] 的区别是**一个事件改两个队列**：崩溃在事件落盘前 =
  /// 无变化，落盘后 = 完整迁移，不存在「删了没插」的空洞。折叠侧见
  /// `dsh::InboxApplyEvent` 的 `agent/inbox/moved` 分支。
  /// @returns 落盘事件 seq；0 = 会话不存在 / 参数非法 / 源队列里没有该 id。
  std::int64_t InboxMoveLocked(SessionRuntime* session, const std::string& from,
                               const std::string& to, const std::string& message_id);
  /// 领取本 step 的消息（原版 ReactLoopInbox.claim）：next-step 全部 + (turn_start 时) next-turn 第一条；
  /// 落盘无 outcome 的 splice（removed 进 claim.pending），返回被领走的消息（next-step → next-turn 顺序）。
  std::vector<Json> InboxClaim(const std::string& session_id, bool turn_start);
  bool InboxHasPending(const std::string& session_id);
  bool InboxHasNextStep(const std::string& session_id);
  /// inbox 的 wire 视图（{next-turn, next-step}）；会话不存在返回空对象。
  Json InboxWire(const std::string& session_id);
  /// session/updateQueue（原版 commands.ts:481-545）：edit / remove / steer。
  static Status SessionUpdateQueue(const Json& args, Json* value, void* user);
  /// session/resumeQueue（原版 commands.ts:553-563）：唤醒空闲 driver 消费已有队列。
  static Status SessionResumeQueue(const Json& args, Json* value, void* user);
  /// 手动压缩一个空闲会话（原版 ctx.compaction.compactNow，task-101 S2）。
  ///
  /// args 扁平 {sessionId, sourceCommandId?}：
  ///   * 成功且真的压了：{compacted:true, compactionId, shadowedItems, shadowedTokens,
  ///     summarySeq, compactionStartSeq, compactionEndSeq, message}；
  ///   * 没有可压区间：{compacted:false}（原版「一个字节都不写」，region.ts:141/148）。
  /// 失败六类码照原版（dsh-compaction/src/index.ts:35-41）：busy / cancelled / changed /
  /// summary / commit / persistence，落在 compactError，message 用原版文案逐字。
  static Status SessionCompact(const Json& args, Json* value, void* user);
  /// `session/modelCatalog`：兼容别名，与 `models/catalog` 同一个实现。
  /// 旧客户端（bridge/桌面）仍按这个名字读，两条都注册，形状一致。
  static Status SessionModelCatalog(const Json& args, Json* value, void* user);
  /// `models/catalog`：全局模型目录（原版 rc2 api/settings-controller 的
  /// `ModelController.catalog`，src/models.ts:169-172；类型在 src/types.ts:41-90）。
  /// 不依赖 Session；形状叠加本内核既有的字段（items / reasoningEffort /
  /// 模型能力 contextWindow/maxOutput/inputTypes），见 endpoints.cc 的实现注释。
  static Status ModelsCatalog(const Json& args, Json* value, void* user);
  /// `models/initializeDefaultModel`（原版 src/models.ts:79-104）。
  /// 没有任何 provider API key 时，把默认模型设为首个账户 provider 的模型。
  /// 本内核没有 DeepSeek 账户模型目录（account 端点恒未登录），所以只在
  /// 已配置 provider 里找 `deepseek-account`；找不到时按原版语义报
  /// `models/provider-models-unavailable`。
  static Status ModelsInitializeDefaultModel(const Json& args, Json* value, void* user);
  static Status SessionSelectModel(const Json& args, Json* value, void* user);
  /// 设置思考等级（args 扁平 {effort}）：写 ui-chat.reasoning_effort 并回生效值。
  static Status SessionSetReasoning(const Json& args, Json* value, void* user);
  static Status WorkspaceCreate(const Json& args, Json* value, void* user);
  static Status WorkspaceList(const Json& args, Json* value, void* user);
  /// 0.4 workspace/follow（**流式**端点，走 HandleStreamOpen）：
  ///   * 首帧 baseline = {items:[WorkspaceView(含 defaultEnvironmentId)], environments:[EnvironmentView]}；
  ///   * 增量 `upsert`（新建/改名）、`environment`（updateEnvironment 后）、
  ///     `remove`（workspace/delete 后，带 workspaceId）、
  ///     `environmentRemoved`（紧随 `remove`，带 environmentId）。
  /// 客户端按 defaultEnvironmentId 关联 environments；先主体后附属的顺序与 upsert 通路一致。
  static Status WorkspaceFollow(const Json& args, Json* value, void* user);
  /// 0.4 workspace/edit：改名（标题允许与其它工作区同名）。
  static Status WorkspaceEdit(const Json& args, Json* value, void* user);
  /// 0.4 workspace/updateEnvironment：替换某环境的资源（{kind:'dir',path} 有序非空）。
  static Status WorkspaceUpdateEnvironment(const Json& args, Json* value, void* user);
  /// 0.4 workspace/delete：只删工作区注册与其环境（**不删目录、不删会话**），
  /// 返回 {deleted:true}；未知 id -> workspace/not-found（kWorkspaceNotFound）。
  /// 成功后落盘 workspaces.json，并向 workspace/follow 推 remove + environmentRemoved。
  static Status WorkspaceDelete(const Json& args, Json* value, void* user);

  /// 0.4 workspace/checkResources：报告哪些资源在当前 Host 上不可用。
  static Status WorkspaceCheckResources(const Json& args, Json* value, void* user);

  // ---- 0.4 rc.1：注册表级置顶 / 归档（原版 workspace-controller/src/index.ts:230-243）----
  // 端点名与参数逐字照上游：@Remote('pinSession') / @Remote('unpinSession')，
  // 请求体 {sessionId}，返回 {pinnedSessionIds}（完整集合，最近的在前）。

  /// workspace/pinSession：把一个**已知且未归档**的会话加入置顶集合。
  /// 会话不存在 -> session/not-found（原版 commands.ts:284-286）；
  /// 已归档 -> gateway/bad-request（原版 :287-289）。
  static Status WorkspacePinSession(const Json& args, Json* value, void* user);

  /// workspace/unpinSession：从置顶集合移除，幂等（不在集合里也算成功）。
  static Status WorkspaceUnpinSession(const Json& args, Json* value, void* user);

  /// workspace/archiveSession：加入归档集合并**同时**清掉置顶；
  /// 已归档时幂等成功。会话存在性由端点校验（本内核没有 activity 瀑布，
  /// 因此不做原版 stopActivity / session-active 那一支，见端点注释）。
  static Status WorkspaceArchiveSession(const Json& args, Json* value, void* user);

  /// workspace/unarchiveSession：移出归档集合，不恢复置顶。
  static Status WorkspaceUnarchiveSession(const Json& args, Json* value, void* user);

  /// 会话是否存在（活跃运行期缓存**或**会话持久化里）。置顶/归档的存在性探测。
  ///
  /// 锁序纪律与 `SessionOriginUnlisted` 一致：热路径在函数内部持 `mu_`，冷路径
  /// **释放锁之后**才 `ReadHeader` 读盘（读盘进 SessionStore 自己的锁，两把锁绝不嵌套）。
  /// 因此调用方**不得**持 `mu_` 调用它。
  bool SessionExistsForRegistry(const std::string& session_id);

  /// 把会话的归档事件同步到**注册表级**归档集合（原版 archiveSession 的同一件写入）。
  ///
  /// `session/archive` 与 `session/unarchive`（Flutter 走的路）写的是会话事件流；
  /// `workspace/follow` 的 baseline 与 `pinned`/`archived` 增量读的是 WorkspaceStore 的
  /// 集合。只写事件流会让 baseline 的归档集合恒空，且置顶过的会话被归档后仍留在 pinned。
  ///
  /// @param archived true=归档（同一次写入里清掉置顶），false=取消归档（不恢复置顶）。
  /// @note 调用方**不得**持 `mu_`：本函数会进 `WorkspaceStore::mutex_` 并落盘。
  ///   成功时已向 workspace/follow 推 `archived` / `pinned` 增量。
  Status SyncWorkspaceArchiveRegistry(const std::string& session_id, bool archived);

  /// 把工作区注册表落盘到 `<home>/workspaces.json` —— 端点层唯一的落盘入口。
  ///
  /// 为什么是**成员方法**而不是 `endpoints.cc` 里的自由函数：它要读 `workspaces_` 与
  /// `config_.home_dir`，两者都是 Engine 的私有成员，自由函数无权访问（Android/arm64
  /// 的 clang 上这是硬错误，见 `apk_build_l1l11.log`）。做成成员方法后私有访问天然合法，
  /// 且成员函数在类内声明，**不受「定义前后」的可见性影响** —— 早先那份自由函数定义在
  /// 三个调用点之后，MSVC 恰好容忍、clang 直接报 use of undeclared identifier。
  ///
  /// 所有 workspace 写端点（edit / updateEnvironment / delete / pin / unpin / archive /
  /// unarchive）都必须调用它并**检查返回值**：落盘失败要让调用方回滚并如实报错，
  /// 不允许静默吞掉（审计 L6）。
  /// @returns SaveTo 的错误（kIo）；调用方不得忽略。
  Status SaveWorkspaces();

  static Status DirectoryList(const Json& args, Json* value, void* user);
  static Status EventsResult(const Json& args, Json* value, void* user);
  static Status PluginSetEnabled(const Json& args, Json* value, void* user);
  static Status CommandsList(const Json& args, Json* value, void* user);
  static Status CommandsExecute(const Json& args, Json* value, void* user);
  static Status FeedbackList(const Json& args, Json* value, void* user);
  static Status FeedbackPut(const Json& args, Json* value, void* user);
  static Status FeedbackDelete(const Json& args, Json* value, void* user);
  Status SaveFeedback() const;
  Status LoadFeedback();
  static Status SessionRename(const Json& args, Json* value, void* user);
  static Status SessionArchive(const Json& args, Json* value, void* user);
  static Status SessionUnarchive(const Json& args, Json* value, void* user);
  static Status SessionSearch(const Json& args, Json* value, void* user);
  static Status SessionFork(const Json& args, Json* value, void* user);
  // 目标（原版 goal 包）与后台作业（原版 job-controller）；实现在 agent_ops.cc。
  static Status GoalsGet(const Json& args, Json* value, void* user);
  static Status GoalsCreate(const Json& args, Json* value, void* user);
  static Status GoalsEdit(const Json& args, Json* value, void* user);
  static Status GoalsPause(const Json& args, Json* value, void* user);
  static Status GoalsResume(const Json& args, Json* value, void* user);
  static Status GoalsClear(const Json& args, Json* value, void* user);
  /// 两个终态入口：mark complete（active/paused/blocked -> complete）与
  /// mark blocked（active -> blocked，带 {code,message} reason）。
  ///
  /// 原版对应 dsh-goal/src/index.ts:392-402（complete，@Remote）与 :411-426
  /// （block，**不是** Remote —— 它是进程内服务方法，只被 goal-round-driver 与
  /// goal 工具直调）。本内核没有进程内服务层，故两者都开成端点；goals/block 的
  /// 端点名是**有意的形状扩展**，详见 agent_ops.cc 的 GoalsBlock 注释。
  static Status GoalsComplete(const Json& args, Json* value, void* user);
  static Status GoalsBlock(const Json& args, Json* value, void* user);
  static Status JobList(const Json& args, Json* value, void* user);
  static Status JobKill(const Json& args, Json* value, void* user);

  /// 为一条 shell 命令登记/结算作业记录（实现在 agent_ops.cc）。
  /// shell 是同步的，所以这两件事是「包住一次调用」，不是异步句柄。
  static std::string BeginShellJob(const std::string& session_id,
                                   const std::string& command);
  static void FinishShellJob(const std::string& job_id, int exit_code,
                             bool timed_out, const std::string& output);
  /// 目标类端点共用的会话存在性校验（原版 assertLive，goal/index.ts:472-475）。
  static Status EnsureSession(Engine* engine, const std::string& session_id);

  EngineConfig config_;
  std::string launch_token_;
  std::atomic<std::uint16_t> bound_port_{0};
  std::atomic<bool> stopped_{false};


  std::mutex mu_;  ///< 保护下面全部容器
  std::map<std::string, std::unique_ptr<SessionRuntime>> sessions_;
  /// sessions_ 的**结构**小锁（叶子锁）：只保护「按 id 取 / 插入 SessionRuntime*」
  /// 这一步，与 mu_ 分开。为什么要有它：session/cancel 必须尽量不被别的持 mu_ 的
  /// 长操作（读盘、广播）拖住，而裸遍历 sessions_ 与并发插入竞争（std::map 节点
  /// 重平衡时裸读是 UB）。写入方持 mu_ 后再取本锁；拿本锁时不取 mu_（锁序
  /// mu_ → 本锁）。SessionRuntime 对象从不从 sessions_ 摘除，拿到裸指针后在锁外
  /// 使用是安全的（与 FindSession 的既有约定一致）。
  mutable std::mutex sessions_index_mu_;

  /// AppendEvent 在 `mu_` 内收集、待锁外发送的一条 follower 帧。
  /// 为什么要延后：AppendEvent 的调用方持 `mu_`，而在锁内 SendText 时对端不读
  /// socket 会永久阻塞，把整把 `mu_` 连同所有 RPC 一起卡死。
  struct DeferredSend {
    std::string session_id;
    SinkPtr sink;
    std::string text;
  };
  /// 待发送的 follower 帧，受 `mu_` 保护；只由 AppendEvent 追加、FlushDeferredSends 取走。
  std::vector<DeferredSend> deferred_sends_;
  /// 串行化 FlushDeferredSends 的整批发送：保证同一 sink 的帧顺序，且发送（可能被
  /// 写超时拖到秒级）不持 `mu_`。锁序固定为 `flush_mu_` → `mu_`；全仓没有持
  /// `mu_` 再取 `flush_mu_` 的路径（FlushDeferredSends 只由释放 `mu_` 后的调用方调用）。
  std::mutex flush_mu_;

  /// 会话 id -> 标题生成世代号（0.4 会话标题 LLM）：每派发一次 +1，
  /// 后台线程在**写事件前**比对，发现不是自己那一代就放弃 —— 这就是
  /// 「较新的请求取代旧的工作」（上游 supersede）。**自己带锁**，不借用 mu_：
  /// 后台线程判定时绝不能等待主线程持锁的窗口。
  std::mutex title_mu_;
  std::map<std::string, std::uint64_t> title_generation_;

  /// in-flight 标题线程计数与握手（与 plugin_load_mu_/cv 同一套「detached 线程」做法）。
  /// **为什么不 join**：std::thread 一旦 detach 就 join 不了，所以沿用本文件已有的
  /// 「运行标志 + 条件变量」握手：线程进入时 +1、退出时 -1 并 notify，Stop() 先等它清零。
  /// **Stop() 是无限等待到 0，没有超时分支**：标题请求带 60s idle 超时
  /// （request.idle_timeout_ms = auxiliary::kTitleTimeoutMs）＋ on_delta 里的 60s 累计
  /// 超时，所以线程一定会有限时间退出（最坏约 120s，不是严格的 socket deadline）。
  /// 其余路径（解析失败/输入超限/输出不合格）都是立即返回，所以这里不会挂死关机。
  /// 计数只在 title_threads_mu_ 内加减，且**只在 mu_ / title_mu_ 之外**做，锁不成环。
  std::mutex title_threads_mu_;
  std::condition_variable title_threads_cv_;
  std::size_t title_threads_running_ = 0;

  /// connection_key → (streamId → sink)：用于断连清理。
  /// 持 shared_ptr：Broadcast* 都是锁内收集 sink、锁外 SendText，批次要保活。
  std::map<std::string, std::map<std::string, SinkPtr>> connection_streams_;
  /// 每条连接上 $events 流的 streamId（一条连接最多一个）。
  std::map<std::string, std::string> events_streams_;
  std::string event_client_id_;

  std::unique_ptr<SessionStore> store_;

  // ---- L7：session/search 的可搜索文本缓存 ----
  //
  // 旧实现每次搜索对**每个候选会话** store_->ReadAll（整份 JSONL 读盘 + 解析）+
  // BuildSessionSearchTexts（重新抽字段）。会话几百个、单日志几 MB 时，每次输入
  // 搜索词都要全盘重扫一遍。这里缓存「提取后的可搜索文本」，用
  // (sessionId, folder.cursor()) 做失效键：游标是折叠器的权威进度，日志只追加，
  // 所以游标变了就说明有新事件。
  //
  // **增量 + LRU（修订）**：缓存记住上次读盘锚点（`SessionStore::ReadCursor` = 字节
  // offset + 文件指纹），只读 offset 之后的新行并**追加**文本；文件被 compaction
  // 重写/截断/替换时指纹变化，`ReadFrom` 整份重读并返回 restarted=true，此时整体
  // 替换缓存（绝不留旧文本）。淘汰是真正的 LRU：`search_lru_` 双向链，表头最近使用，
  // 超容量从表尾淘汰。
  //
  // 锁纪律：search_mu_ 只保护这张表，**绝不**在持 mu_ 时取它、也不在持它时取 mu_。
  // 搜索流程因此是「mu_ 内取快照 → 放锁 → search_mu_ 内查缓存 → 放锁 → 读盘/匹配」。
  struct SearchCacheEntry {
    /// 上次读盘锚点（offset + 文件指纹）。
    SessionStore::ReadCursor cursor;
    /// 已抽取的可搜索文本（按 Json 存，避免内部头文件依赖索引类型）。
    std::vector<Json> texts;
  };
  mutable std::mutex search_mu_;
  std::map<std::string, SearchCacheEntry> search_cache_;
  /// LRU 链：表头最近使用，表尾最久未用。
  std::list<std::string> search_lru_;
  /// 缓存条数上限（`SetSearchCacheCapacity` 可在测试里调小以覆盖淘汰路径）。
  static constexpr std::size_t kSearchCacheMaxEntries = 256;
  std::size_t search_cache_capacity_ = kSearchCacheMaxEntries;

  /// 测试入口：调整搜索缓存容量（0 = 关闭缓存）。
  void SetSearchCacheCapacity(std::size_t capacity);
  /// 测试入口：当前缓存条目数。
  std::size_t SearchCacheSize() const;
  /// 调用方须持 search_mu_：从表尾淘汰到容量上限。
  void TrimSearchCacheLocked();
  /// 调用方须持 search_mu_：把 session_id 提到 LRU 表头。
  void TouchSearchCacheLocked(const std::string& session_id);

  std::unique_ptr<settings::SettingsStore> settings_;
  std::unique_ptr<schedule::ScheduleStore> schedules_;
  std::unique_ptr<schedule::Scheduler> scheduler_;

  // ---- 会话自动续跑（rc2 session-auto-resume 等价物）----
  //
  // auto_resume_mu_ 保护下面整组状态；它同时串行化「标记改写 + 落盘」与
  // 「恢复 worker 的结局写回」。不要在持有 mu_ 时取它，也不要反过来，
  // 避免与 AppendEvent / 恢复路径形成锁序环。
  mutable std::mutex auto_resume_mu_;
  std::unique_ptr<autoresume::Scheduler> auto_resume_;
  std::unique_ptr<autoresume::Storage> auto_resume_storage_;
  /// 定稿的停止位：Stop 之后一律不写存储、不再恢复（原版 :434 的 stopping）。
  bool auto_resume_stopping_ = true;
  /// 存储里的 global.settled 镜像（原版 domain.global）。落盘时直接写它。
  bool auto_resume_settled_ = true;
  /// settleMs 计时器（原版 :362-372 的 armSettle）。
  std::atomic<bool> auto_resume_settle_stop_{true};
  /// settle 线程的唤醒条件（Stop 时 notify 让它立刻退出）。
  std::condition_variable auto_resume_settle_cv_;
  std::thread auto_resume_settle_thread_;
  /// 恢复 worker（原版 workers 集合；数量受 concurrency 限制）。
  std::vector<std::thread> auto_resume_workers_;
  /// watch 流订阅者：每条流一个发帧回调（与 questions 的挂接表同一做法）。
  struct AutoResumeWatcher {
    std::string connection_key;
    std::function<void(const std::string&)> send;
  };
  std::map<std::string, AutoResumeWatcher> auto_resume_watchers_;

  // ---- 0.4 摘要失败暂停（maxPressureFailures）----
  // 连续失败达到阈值即暂停压力摘要；成功或模型路由变化清零（原版 noteFailure/noteSuccess）。
  mutable std::mutex compaction_pause_mu_;
  dsh::CompactionPauseGate compaction_pause_gate_;  // 策略在 session 层（可单测）
  /// 0.4 request-finish 截断重发计数（每 session 一条；成功即清零，原版 overflowRetries）。
  std::map<std::string, std::int64_t> overflow_retries_;

  // ---- 子代理（原版 dsh-subagent / dsh-tool-subagent）S1-a ----
  //
  // 只有一组：正在跑的**一次性子会话**线程。刻意与 auto_resume_workers_ 分开，
  // 因为两者的停止语义不同（子会话线程在 Stop 时必须 join 到底，不留 detached）。
  // 不要与 auto_resume_mu_ 共用锁：子会话线程结束时要向**父会话** AppendEvent，
  // 那条路径会取 mu_；若共用 auto_resume_mu_ 会引入新的锁序环。
  mutable std::mutex subagent_mu_;
  /// 子会话线程句柄 + 完成标志（1.9.21 审计 #12）。
  ///
  /// 早先只把 `std::thread` 塞进 vector、仅 Stop 时才 join —— 长期运行下 vector
  /// 无限增长，已退出但未 join 的线程仍占栈/句柄。现在每个 worker 结束时置
  /// `done`，`SpawnSubagent` 在起新线程前把已完成的那些 join 并移出。
  struct SubagentWorker {
    std::thread thread;
    std::shared_ptr<std::atomic<bool>> done;
  };
  std::vector<SubagentWorker> subagent_workers_;
  /// join 并移出所有已完成的 worker（幂等；Spawn 前与 Stop 时调用）。
  ///
  /// 为什么不能 join 自己：本函数在父线程/其它子代理线程上被调用，而 worker 自己
  /// 从不调用它（它只置 done 标志）。StopSubagentWorkers 的 `swap + join` 语义不变：
  /// 那里仍是「全部 join」，只是来源从裸 thread 变成 SubagentWorker。
  void ReapFinishedSubagentWorkers();
  /// 每个根会话当前有多少个一次性子级在跑（原版按树根分池的计数，S1-a 只用于
  /// 「Stop 之后不再派生新子会话」与调试可观测性；限额在后续切片再加）。
  std::map<std::string, int> subagent_active_;
  /// 根会话 → **单调递增**的子代理序号（1.9.21 审计 #13）。
  ///
  /// 与 `subagent_active_` 分开：后者是「当前活跃数」（满额判定用，结束即减），
  /// 若拿它做名字序号，第一个 agent-1 结束后下一个又拿到 agent-1，父会话/日志里
  /// 会出现两个不同子代理同名。本表**永不清零**（只在树根消失时顺带清）。
  std::map<std::string, int> subagent_seq_;
  /// 定稿停止位：Stop 之后拒绝再起子会话。
  bool subagent_stopping_ = true;
  /// 停掉并 join 全部子会话线程（幂等；由 Stop() 调用）。
  void StopSubagentWorkers();
  /// 会话所属**树的根**：delegationDepth==0 就是根，否则沿 parentSession 上溯。
  ///
  /// 原版 `ctx.subagents.rootOf(agent)`；本内核没有活 Agent 表，只能靠会话头的血缘
  /// 上溯。找不到父（父已关闭/头损坏）时退回该会话自己 —— 与 rc2 list-agents.ts:69
  /// 「父不在列表里就当根」同一兜底。
  std::string RootOfSession(const std::string& session_id);
  /// 某棵树里当前在跑的一次性子级数（原版 rootPool.size）。
  int SubagentActiveCount(const std::string& root_session_id) const;
  /// 父会话**正在跑**时暂存的一条子代理结算通知：等它到 turn 边界再起下一轮。
  ///
  /// 为什么需要它：父会话自己的线程在整个 RunPrompt 期间占着 SessionRunGate
  /// （endpoints.cc:993 的 Acquire 包住整个 RunPrompt），子代理线程结算时父几乎
  /// 一定还持着闸 —— 此时并发起第二个 loop 会打乱同一份日志的事件序。所以
  /// 父忙时只把消息**排队**，由父自己在 RunPrompt 的 turn 边界取走
  /// （与 userQuestions/answer 的 TakeQueuedReply 同一条纪律）。
  struct QueuedSubagentNotice {
    /// 通知消息本体（user/message 的 data）。
    Json message;
    /// 纯文本兜底（RunPrompt 的最小形状用）。
    std::string text;
  };
  /// 根会话 → 待投递的子代理通知（先进先出）。键用根会话 id，子级再派时也落在同一队列。
  std::map<std::string, std::deque<QueuedSubagentNotice>> subagent_notices_;
  /// 取走一条待投递通知（父会话在 RunPrompt 的 turn 边界调）。
  /// @param session_id 父会话 id。
  /// @param out_message 成功时写入消息本体。
  /// @param out_text 成功时写入纯文本兜底。
  /// @returns 有可取的通知时 true。
  bool TakeQueuedSubagentNotice(const std::string& session_id, Json* out_message,
                                std::string* out_text);
  /// 一次 spawn 的同步段结果。
  struct SpawnSubagentResult {
    bool ok = false;
    Status status;
    std::string error;
    std::string session_id;
    std::string name;
  };
  /// 起一个一次性子会话并立即返回（**不等待**子会话跑完）。
  ///
  /// 同步段：校验 -> 建子会话（origin=subagent, parent=parent_session_id,
  /// depth=父+1, isSeeded=false, cwd 继承父）-> 占 SessionRunGate -> 起线程。
  /// 子线程段：RunPrompt 跑一轮 -> 结束后向父会话写 subagent-settled 通知。
  /// @param parent 父会话（可为空指针时直接失败，绝不写半截状态）。
  /// @param parent_session_id 父会话 id（父会话事件与血缘都写它）。
  /// @param description 模型给的 3-5 词摘要（进结算通知的 summary）。
  /// @param given_name 模型给的可选名字（空串则按原版规则自动取 agent-N）。
  /// @param prompt 子会话的完整任务（零父上下文，整段作为它的首条 user 消息）。
  SpawnSubagentResult SpawnSubagent(SessionRuntime* parent,
                                    const std::string& parent_session_id,
                                    const std::string& description,
                                    const std::string& given_name,
                                    const std::string& prompt);
  /// 子会话结束时向父会话写 subagent-settled 通知（原版
  /// continuation-messages.ts:30-44 的 SubagentSettledMessageSource）。
  /// @param parent_session_id 父会话。
  /// @param child_session_id 子会话（senderSessionId）。
  /// @param stop_reason completed / error / cancelled（原版 SubagentResult.stopReason）。
  /// @param summary 一行说明「子会话落得什么结局」。
  void AppendSubagentSettled(const std::string& parent_session_id,
                             const std::string& child_session_id,
                             const std::string& stop_reason,
                             const std::string& summary);
  /// 新模块的端点上下文：必须是成员，生命周期不短于 router_。
  settings::EndpointContext settings_ctx_;
  schedule::EndpointContext schedule_ctx_;
  plugins::EndpointContext plugins_ctx_;

  /// 插件宿主（QuickJS）。懒创建：Start() 里只建对象，JSRuntime 等真正要
  /// 编译/载入插件时才在 PluginHost::EnsureRuntime 里建，所以没有 plugins
  /// 目录时不会白建一个 JS 运行时。
  std::unique_ptr<pluginhost::PluginHost> plugin_host_;
  /// 保护 plugin_host_ 的全部调用：QuickJS 的 JSRuntime 只能被一个线程访问。
  /// 单独一把锁（不用 mu_）：render/invoke 里会跑 JS，可能耗时，不该挡住会话。
  std::mutex plugin_mu_;

  /// 后台「载入已装插件」线程的握手（Start 里 detached，没有 join 可用）。
  ///
  /// 为什么需要：detached 线程若在 Engine 析构之后才第一次跑起来，它读的
  /// plugin_mu_ / plugin_host_ 已经是释放过的内存。所以 Stop() 在拿宿主锁之前
  /// 先等它退出（线程进去时置 running，退出时置回并 notify）。
  std::mutex plugin_load_mu_;
  std::condition_variable plugin_load_cv_;
  bool plugin_load_running_ = false;

  /// 运行期显式选择的模型（空表示用设置层的默认值）。
  /// 热切换只改这里，下一次 RunPrompt 立即生效，不重启任何东西。
  std::string selected_model_;
  /// 运行期显式选择的 provider id（空表示用 `models.default_provider`）。
  /// 目录会把多个 provider 的模型都列出来，选了别家的模型就必须连别家的
  /// base_url/api_key/protocol，否则等于拿 A 家的地址发 B 家的模型名。
  std::string selected_provider_;
  /// 专门保护 selected_model_：CurrentLlm 是 const，需要 mutable 锁；
  /// 不把整个 mu_ 改成 mutable，避免别的 const 方法误用。
  mutable std::mutex model_mu_;

  /// 插件开关状态：插件名 -> 是否启用。缺省视为启用。
  std::map<std::string, bool> plugin_enabled_;
  /// 端点 -> 所属插件名。用于门禁判定。
  std::map<std::string, std::string> endpoint_owner_;

  /// 插件元数据覆盖（plugins.json 的 meta 段）：改文案不用重编译。
  struct PluginMeta {
    std::string title;
    std::string description;
  };
  std::map<std::string, PluginMeta> plugin_meta_;

  /// 消息反馈：键是 "<sessionId>\n<messageId>"，值是反馈记录。
  std::map<std::string, Json> feedback_;
  /// 专门保护 feedback_：SaveFeedback 是 const，需要 mutable 锁。
  mutable std::mutex feedback_mu_;

  /// 桥接连通性状态：bridge/probe 写、bridge/status 读。
  ///
  /// 刻意不落盘：进程重启后「上次连通」就该重新验证，拿一份旧结论当现状
  /// 是网络类问题里最误导人的那种。lastError 保留最近一次失败原文，
  /// 供设置页在用户没点「自检」时也能看到上一次为什么没通。
  mutable std::mutex bridge_mu_;
  std::string bridge_last_error_;
  bool bridge_connected_ = false;

  /// shell 后台句柄 id -> 作业记录 id（供 job/list 轮询真实状态）。
  std::map<std::string, std::string> bg_job_ids_;

 public:
  /// 把 shell 后台句柄的最新状态同步进作业表（job/list 前调用）。
  void SyncBackgroundJobs();

  /// 按作业记录 id 找到后台句柄并发 SIGKILL（job/kill 用）。
  void KillBackgroundForJob(const std::string& job_id);

  /// 当前 Agent 预设 id（读 `agent-preset.default`，缺省 standard）。
  std::string CurrentPreset() const;

  /// 命令是否命中「需人工审批」的危险模式（实现在 engine.cc）。
  bool CommandNeedsApproval(const std::string& command) const;

  /// 弹审批并等结果（供 shell/run 端点与 shell 工具共用）。
  Status AskCommandApproval(const std::string& session_id,
                            const std::string& command, bool* approved);

  // 终端用的直接 shell 端点（实现在 shell_ops.cc）。
  static Status ShellRun(const Json& args, Json* value, void* user);
  static Status ShellStart(const Json& args, Json* value, void* user);
  static Status ShellPoll(const Json& args, Json* value, void* user);
  static Status ShellKill(const Json& args, Json* value, void* user);
  // 交互式 PTY（终端面板用）。
  static Status ShellPtyOpen(const Json& args, Json* value, void* user);
  static Status ShellPtyWrite(const Json& args, Json* value, void* user);
  static Status ShellPtyRead(const Json& args, Json* value, void* user);
  static Status ShellPtyResize(const Json& args, Json* value, void* user);
  static Status ShellPtyClose(const Json& args, Json* value, void* user);
  // 文件预览（右侧栏用）：直接读原文，不经过 read 工具。
  static Status FsReadFile(const Json& args, Json* value, void* user);
  // 文件写入（右侧栏/编辑器用）：整文件覆盖，父目录缺失自动补建。
  static Status FsWriteFile(const Json& args, Json* value, void* user);
  // 目录树列举（文件树用）：递归、跳过隐藏项与符号链接、单目录限 500 项。
  static Status FsListTree(const Json& args, Json* value, void* user);
  // 删除单个文件（文件树用）：目录一律拒绝，不做递归删除。
  static Status FsDelete(const Json& args, Json* value, void* user);
  // 上游模型列表（设置页用）：GET {baseUrl}/v1/models，回 {models:[{id, owned_by?}]}。
  // args 扁平 {baseUrl, apiKey, protocol}；TLS 由 net 层负责（https 时 opts.tls=true）。
  static Status ModelsFetch(const Json& args, Json* value, void* user);
  // 局域网桥接（手机内核 -> 电脑 LAN bridge，实现在 engine.cc）：
  //   bridge/status 无参数 -> {connected,host,port,deviceId,paired,lastError}
  //   bridge/probe  无参数 -> {ok:true, endpoints:<session/list 的原样 value>}
  //                       或 {ok:false, error:<原样错误>}
  // 配置来自设置层 bridge namespace（见 settings/endpoints.cc），不走 FFI 结构体：
  // 电脑 IP / 端口 / 设备 id / ticket / 钉住的自签 CA 都是用户可填的运行时参数，
  // 改一次不该重编译或重启内核。
  static Status BridgeStatus(const Json& args, Json* value, void* user);
  static Status BridgeProbe(const Json& args, Json* value, void* user);
  // 配对与换票（实现在 engine.cc）：device.json 里的设备身份让手机自己完成
  // /bridge/pair 与 /bridge/auth，用户不必再手工粘 device_id/ticket。
  //   bridge/pair   无参数 -> {ok:true, deviceId, publicKey, ticket, expiresAt, generatedKey}
  //   bridge/ticket 无参数 -> {ok:true, ticket, expiresAt, reused}（未过期就不换票）
  //   bridge/rekey  无参数 -> {ok:true, cleared}（清掉本机设备密钥，便于换电脑）
  // 失败一律 200 + {ok:false, error:{code,message}}：这些失败要原样显示给用户。
  /// 在压力达标后、选摘要范围前做无模型 tool/result 剪枝（原版 tool-result-pruner）。
  /// @returns true = 确实写了 compaction/prune + 替换事件（调用方据此 remeasure）。
  bool PruneToolResultsAtStepBoundary(SessionRuntime* session,
                                      const std::vector<Json>& events,
                                      const dsh::SurfaceFoldResult& surface);


  /// 把「日志里的表面变了」告诉正在跑的本轮 AgentLoop（重建 history_）。
  /// 没有当前 loop 时是空操作。
  void NotifyHistoryChanged();

  static Status BridgePair(const Json& args, Json* value, void* user);
  static Status BridgeTicket(const Json& args, Json* value, void* user);
  static Status BridgeRekey(const Json& args, Json* value, void* user);
  // 把本地会话搬到电脑：读 SessionStore 的全部事件 -> jsonl -> POST /bridge/import。
  // args 扁平 {sessionId, cwd?, sessionIdOnDesktop?}
  //   -> {ok:true, sessionId:"<电脑侧 id>", eventCount:N, localEventCount:M}
  //   或 {ok:false, error:"no-such-session" | {code,message}}（200 + ok:false，不抛错误码）。
  // 公开是为了让探针（tools/bridge_import_probe.cc）能直接驱动这个 handler。
  static Status BridgeImport(const Json& args, Json* value, void* user);
  // 插件安装链路（实现在 src/pluginhost/install_rpc.cc）。
  //   plugin/install   扁平 {spec, registry?} -> {id,dir,version,entry,spec}
  //   plugin/uninstall 扁平 {id}              -> {id,removed}
  //   plugin/list      无参数                  -> {plugins:[...],dir}
  // 公开是为了让探针（tools/install_rpc_probe.cc）能直接驱动这三个 handler，
  // 与 shell/fs 那批端点的可见性一致；Router 的注册仍在 endpoints.cc。
  //   plugin/load     扁平 {id}  -> {id, ok, error?}
  //   plugin/unload   扁平 {id}  -> {id, unloaded}
  //   plugin/reload   扁平 {id}  -> {id, ok, error?}（先 Unload 再 Load）
  static Status PluginInstall(const Json& args, Json* value, void* user);
  static Status PluginUninstall(const Json& args, Json* value, void* user);
  static Status PluginList(const Json& args, Json* value, void* user);
  /// 载入一个已安装插件（实现在 install_rpc.cc）；需要 plugin_host_ 已装配。
  static Status PluginLoad(const Json& args, Json* value, void* user);
  /// 卸载一个已载入插件（幂等）。
  static Status PluginUnload(const Json& args, Json* value, void* user);
  /// 重新载入一个插件：Unload 后 Load，等价于热重载字节码。
  static Status PluginHotReload(const Json& args, Json* value, void* user);
  /// 把插件在 ctx-compat 里登记的 slot 元数据摊平给 Flutter（实现同 install_rpc.cc）。
  static Status PluginSlots(const Json& args, Json* value, void* user);

  /// 插件侧 IO 端口（实现在 engine.cc）：node:fs/os/crypto 三个 shim 的唯一后端。
  ///
  /// 为什么要有它：桌面插件用 node:fs 写文件、node:os 取 homedir、node:crypto 取
  /// 随机字节；手机宿主没有这些内置模块，也不能在 JS 里自己造 IO（没有 libc
  /// 绑定）。所以由内核开一个**同步**端点，JS shim 经 global.__dshHostBridge
  /// 调它（bridge 是同步的，所以 fs 的同步 API 与 promises API 都能落地）。
  ///
  /// args 扁平 {op, path?, data?, length?, recursive?}，op ∈
  ///   writeBase64 | readBase64 | mkdir | exists | paths | randomBytes
  /// 见实现处的注释。
  static Status PluginFs(const Json& args, Json* value, void* user);

  /// 插件侧出站 HTTP 端口（实现在 engine.cc）：插件 shim 的 fetch 的唯一后端。
  ///
  /// 原版桌面插件用 fetch 下载图片 / 调 API；手机宿主没有 Node 网络栈，也没有
  /// 事件循环，所以由内核做真正的 HTTP 往返（底层是 src/net/http_request.cc），
  /// JS 侧把同步结果包成 Promise，宿主 DrivePromise 再把它 drain 到 settled。
  ///
  /// args 扁平 {method?, url, headers?, body?, timeoutMs?, maxResponseBytes?}
  ///   -> {ok:true, status, headers:{...}, body, truncated, finalUrl}
  ///   失败 -> {ok:false, error:{code,message}}（200 上的 ok:false，不抛错误码）
  /// 安全：只允许 http/https；**允许**回环与私网地址（本机 llm-router /
  /// image-gen 这类场景就要连 127.0.0.1），这一事实写在 shims/README.md 里，
  /// 让用户知情。响应体上限 8 MiB、超时上限 120 s，超过就截断/超时。
  static Status PluginHttp(const Json& args, Json* value, void* user);

  /// 插件侧 node:zlib 端口（实现在 src/pluginhost/host.cc 的 ZlibTransform）。
  ///
  /// args 扁平 {op, dataBase64}，op ∈ inflate | gunzip | deflate | gzip
  ///   -> {dataBase64}
  /// 单次输入/输出都限 16 MiB（压缩炸弹挡在输出这一侧），超限报可读错误。
  /// 与 plugin/fs、plugin/http 同一口径：**不是**给客户端用的。
  static Status PluginZlib(const Json& args, Json* value, void* user);

  // ---- 插件自己的 node:http 服务器（真监听端口）----
  //
  // 与上面的 ctx.webServer 是两条通道：webServer 挂在内核自己的 HTTP 服务上
  // （要 cookie 鉴权）；这里是插件自己 listen 的端口（插件自己决定鉴权）。
  //
  // 端点（ArgsShape::kFlat，插件侧专用）：
  //   plugin/httpServer/listen  {id, pluginId, host, port} -> {port}
  //   plugin/httpServer/close   {id}                      -> {closed}
  //
  // 线程模型：每个服务器一条 accept 线程（不是线程池 —— 手机上插件服务器通常
  // 只有 1-2 个、并发请求也少）。accept 到连接后**就地**读完一个请求，再持
  // plugin_mu_ 进插件 context 调 handler（QuickJS 单线程，插件之间本来就要串行），
  // 于是「同一服务器上的并发请求」自然排成一队。不做 keep-alive（响应固定
  // Connection: close），每个请求一条连接、处理完即关。
  //
  // 安全边界：host 只允许回环（127.0.0.1 / 127.x / ::1 / localhost）。0.0.0.0
  // 与任何外部地址**明确报错**，不静默改成 loopback —— 插件一句 listen 不该把
  // 内核暴露到局域网，但也不该让插件误以为自己对外可访问。
  static Status PluginHttpServerListen(const Json& args, Json* value, void* user);
  static Status PluginHttpServerClose(const Json& args, Json* value, void* user);

  // ---- 插件 HTTP 路由（ctx.webServer 的内核侧登记）----
  //
  // 桌面 DSH 的 webServer 服务让插件真挂 HTTP 路由；dsh-live-tps / dsh-thinking-guard /
  // dsh-custom-sysprompt 三个插件的全部功能都走它。手机内核的 HTTP 栈就是
  // HandleHttp，所以「插件路由」必须是这里的一等公民，而不是另开一个服务器。
  //
  // 分工：
  //   * 内核（本文件）只做**路由表 + 请求分发**：按 kind 匹配路径，组 req/res 描述，
  //     把 handler 交给插件 context 里跑，再把结果序列化成 HTTP 响应；
  //   * 宿主（PluginHost::WebRoutes / DispatchWebRoute）持有路由身份并在插件 context
  //     里调用 JS；handler 本体留在 JS 注册表（ctx-compat.js 的 __dshWebRoutes）。
  //   * 注册/注销经数据桥走下面两个端点（与 plugin/fs 同一口径：插件侧专用）。
  //   plugin/webServer/register   扁平 {kind, path, pluginId} -> {id, kind, path}
  //   plugin/webServer/unregister 扁平 {id}                 -> {id, removed}
  static Status PluginWebServerRegister(const Json& args, Json* value, void* user);
  static Status PluginWebServerUnregister(const Json& args, Json* value, void* user);

  /// @returns 某个插件登记的 HTTP 路由的 "kind path" 文本清单（诊断用；
  ///          供 plugin/endpoints 把 webServer 路由一并投影给客户端/探针）。
  /// 传空 plugin_id 返回全部。按登记顺序（seq 升序）。
  std::vector<std::string> PluginWebRoutesText(const std::string& plugin_id);

  // ---- 插件系统提示段落（ctx.systemPrompt 的内核侧登记）----
  //
  // 桌面 DSH 的 systemPrompt 服务让插件用 section({name, order, text}) 注册
  // 具名段落，组装时按 order 升序（同 order 按 name 的 code-unit 序）拼成系统提示。
  // dsh-custom-sysprompt 正是靠它遮蔽 harness:identity / deployment:persona-prefix /
  // deployment:persona-suffix 三段。手机内核以前没有这个服务，插件 apply 里
  //   sub.systemPrompt.section({...})
  // 直接 TypeError（cannot read property 'section' of undefined）。
  //
  // 分工与 ctx.webServer 同形：
  //   * 内核只记**身份**（name/order/pluginId/providerKey）+ 独立的
  //     system_prompt_mu_，不碰 plugin_mu_；
  //   * 段落文本（可能是 JS 函数，每次组装求值）留在插件 context 的
  //     global.__dshSysPromptProviders 里；组装时由宿主在插件 context 里调
  //     PluginHost::EvalSystemPromptProvider。
  //
  // 端点（ArgsShape::kFlat，插件侧专用）：
  //   plugin/systemPrompt/section     {pluginId, name, order, providerKey}
  //                                   -> {name, order}
  //   plugin/systemPrompt/unregister  {name} -> {name, removed}
  //   plugin/systemPrompt/orders      {}     -> {SECTION_ORDERS}
  static Status PluginSystemPromptSection(const Json& args, Json* value, void* user);
  static Status PluginSystemPromptUnregister(const Json& args, Json* value, void* user);
  static Status PluginSystemPromptOrders(const Json& args, Json* value, void* user);

  /// 逐条求值已登记的插件段落，返回 [{name, order, text}]（text 已求值成字符串）。
  ///
  /// 线程约定：由 AgentLoop 的模型线程调用（不持 plugin_mu_）；内部对每条段落
  /// 各拿一次 plugin_mu_ 再调 JS，与 Engine::TryPluginHttp 同一套锁序。
  /// 插件已卸载（宿主 context 不在）的段落在这里**自愈摘除**，与 webServer
  /// 路由「下一次请求自然摘掉」同一口径（卸载路径不额外回内核删表）。
  std::vector<Json> PluginSystemPromptSections();

 private:

  /// 尝试用插件的 webServer 路由处理一个已认证的请求。
  ///
  /// 匹配顺序：先 kind=="exact" 的全等匹配，再 kind=="prefix" 的最长前缀匹配
  /// （同一前缀长度时取先登记的那条）。命中返回 true 并写好 response_bytes；
  /// 未命中返回 false，调用方继续走既有的 404 分支。绝不在这里放开鉴权：
  /// 调用点已经在 HandleHttp 的「认证」之后。
  /// @param headers 已解析的请求头（头名小写）；null 表示传输层没给（合成最小集）。
  bool TryPluginHttp(const std::string& method, const std::string& target,
                     const std::string& path, const std::string& query,
                     const std::string& cookie_header, const std::string& body,
                     const std::map<std::string, std::string>* headers,
                     std::string* response_bytes);

  /// 插件热更新相关端点。
  static Status PluginReload(const Json& args, Json* value, void* user);
  /// React 元素树渲染（实现在 src/pluginhost/render_rpc.cc）。
  static Status PluginRender(const Json& args, Json* value, void* user);
  /// 触发插件元素上的函数 prop（回调），实现在 src/pluginhost/render_rpc.cc。
  static Status PluginInvoke(const Json& args, Json* value, void* user);
  static Status PluginSetMeta(const Json& args, Json* value, void* user);

  /// 读 / 写 plugins.json。
  Status LoadPluginState();
  Status SavePluginState();
  /// 重新安装 Router 门禁（开关变化后调用）。
  void RefreshPluginGate();

  /// 读当前生效的模型参数（EngineConfig 默认值 + settings 覆盖）。
  LlmRuntime CurrentLlm() const;

  // ---- 插件工具（ctx.tools 在内核侧的合并与分发）----
  //
  // 桌面 DSH 的 @deepseek-ai/dsh-tools 把插件工具登记进 ToolsService 并与原生
  // 工具合进同一份模型工具表。手机内核的原生工具是硬写在 RunPrompt 的
  // list_tools / call_tool 里的，所以这里补两件事：
  //   1) AppendPluginToolDeclarations：把插件宿主里已注册的工具追加到模型工具表
  //      （原生在前、插件在后；同名时**原生优先**，插件那条被遮蔽并记日志）；
  //   2) RunPluginTool：分发链末尾的兜底，命中的名字交给 PluginHost 执行。
  // 两者都必须在 plugin_mu_ 保护下碰宿主；plugin_host_ 为空（未装配/已 Stop）
  // 时分别退化成「空列表」与「未命中」，绝不抛。

  /// 把已注册的插件工具追加进 tools；与原生同名的被跳过并记一条日志。
  void AppendPluginToolDeclarations(std::vector<Json>* tools);

  /// 分发链兜底：name 命中插件注册表时执行它并写 result。
  /// @returns true 表示已处理（status 是执行结果）；false 表示不是插件工具。
  bool RunPluginTool(const std::string& name, const Json& args, Json* result,
                     Status* status);

  /// 给插件 apply 组装的配置（JSON 对象文本，见 PluginHost::Options::apply_config）。
  ///
  /// 现在只服务于原版 dsh-image-gen：settings.image 的六个字段要按**插件认识的
  /// 键名**（baseURL / model / apiKey / size / outDir / timeoutMs，注意大小写）
  /// 传给 `apply(ctx, config)`，否则插件退回自己写死的 DEFAULTS 端点，
  /// 设置页改的 base_url 就成了「改了不生效」。
  ///
  /// 空值一律**不写进**这个对象：插件那边是 `String(cfg.baseURL || DEFAULTS.baseURL)`，
  /// 传空串会让它拿到 '' 而不是兜底（再拼出来就是 "/images/generations" 这种坏 URL）。
  /// 拿不到设置（settings_ 为空）或没有可传的值时返回空串（宿主按 {} 处理）。
  /// @param plugin_id   插件目录 id（<plugins>/<id>）
  /// @param plugin_name manifest 里的包名（package.json 的 name）
  std::string BuildPluginApplyConfig(const std::string& plugin_id,
                                     const std::string& plugin_name);

  // ---- 插件 HTTP 路由表（ctx.webServer）----
  //
  // 为什么路由表在 Engine 而不是 PluginHost：登记发生在 apply(ctx) 期间，调用方
  // 已经持 plugin_mu_；路由表如果也归宿主管，就变成「同一把锁在 JS 调用栈里
  // 重入」的问题。这里用独立的 web_mu_，登记/摘除都不碰 plugin_mu_。
  //
  // 表项只存身份（kind/path/pluginId/handle），handler 本体留在插件 context 的
  // JS 注册表里（ctx-compat.js 的 global.__dshWebRoutes）—— 所以这里没有 JSValue，
  // 也就不存在跨 context 的生命周期问题。插件卸载后，分发时发现
  // PluginContext(id)==nullptr 就把这条路由摘掉（见 TryPluginHttp）。
  struct WebRouteRecord {
    std::string handle_id;  ///< JS 注册表里的键（由 ctx-compat 生成）
    std::string kind;       ///< "exact" | "prefix"
    std::string path;       ///< 请求路径（含前导 '/'）
    std::string plugin_id;  ///< 注册它的插件
    std::uint64_t seq = 0;  ///< 登记序号：前缀同长度时先登记者优先
  };
  /// 当前路由快照（按 seq 升序）。持 web_mu_。
  std::vector<WebRouteRecord> WebRouteSnapshot();

  /// 摘掉某个插件登记过的全部 HTTP 路由（插件卸载 / 热重载时调用）。
  /// 幂等：没有登记过就什么都不做。不持 plugin_mu_，所以可以在任何时机调用。
  void DropPluginWebRoutes(const std::string& plugin_id);

  std::mutex web_mu_;
  std::map<std::string, WebRouteRecord> web_routes_;              ///< handle -> 路由
  std::map<std::string, std::vector<std::string>> web_routes_by_plugin_;  ///< 插件 -> handle
  std::uint64_t web_route_seq_ = 0;

  // ---- 插件系统提示段落表（ctx.systemPrompt）----
  //
  // 为什么表在 Engine 而不是 PluginHost：登记发生在 apply(ctx) 期间，调用方
  // 已经持 plugin_mu_；表若也归宿主管，就变成「同一把锁在 JS 调用栈里重入」。
  // 这里用独立的 system_prompt_mu_，登记/摘除都不碰 plugin_mu_。
  //
  // 表项只存身份（name/order/pluginId/providerKey），文本（可能是 JS 函数）
  // 留在插件 context 的 global.__dshSysPromptProviders —— 所以这里没有 JSValue，
  // 也就不存在跨 context 的生命周期问题。
  struct SystemSectionRecord {
    std::string name;         ///< 段落名（跨插件全局唯一；重名报错）
    double order = 0;         ///< 升序拼接；同 order 按 name 的 code-unit 序
    std::string plugin_id;    ///< 注册它的插件
    std::string provider_key; ///< JS 注册表（__dshSysPromptProviders）里的键
    bool complete = false;    ///< 当成唯一系统提示（最多一个生效）
  };
  /// 取当前段落快照（按 order 升序、同 order 按 name 升序）。持 system_prompt_mu_。
  std::vector<SystemSectionRecord> SystemSectionSnapshot();
  /// 摘掉某个插件登记过的全部系统提示段落（插件卸载 / 热重载时调用；幂等）。
  /// 不持 plugin_mu_，所以可以在任何时机调用。
  void DropPluginSystemPromptSections(const std::string& plugin_id);
  /// 摘掉一条已失效的段落（provider 的插件 context 已不在时由求值路径自愈调用）。
  void DropSystemPromptSection(const std::string& name);

  std::mutex system_prompt_mu_;
  std::map<std::string, SystemSectionRecord> system_sections_;  ///< name -> 段落

  // ---- 插件自己的 node:http 服务器表 ----
  //
  // 为什么表住在 Engine 而不是插件宿主：listen 发生在插件的 apply 期间（调用方
  // 已持 plugin_mu_），而 accept 线程每来一个请求都要拿 plugin_mu_ 进插件 context；
  // 表如果也由宿主管，就会出现「同一把锁在 JS 调用栈里重入」的问题。这里用独立
  // 的 http_server_mu_，只在登记/摘除时短暂持有，**绝不**在持有它的时候跑 JS。
  //
  // 与 web_routes_ 的差别：这里每个条目还持有一条 accept 线程与一个 listener，
  // 所以 Stop() 必须先把所有 listener Close 掉并 join 线程（见 engine.cc 的
  // StopPluginHttpServers）。线程用 shared_ptr 持有条目，Engine 侧摘表不会让
  // 正在收尾的线程踩到已释放的内存。
  std::mutex http_server_mu_;
  std::map<std::string, std::shared_ptr<PluginHttpServer>> http_servers_;
  /// 已停但线程可能还没退出的条目：**不能**在 plugin_mu_ 持有处 join 它们。
  ///
  /// 为什么（死锁）：listen / close / unload 这些动作本身就发生在插件 JS 调用栈里
  /// （apply(ctx) 或某个请求 handler 中），调用方正持着 plugin_mu_；而 accept 线程
  /// 处理请求时也要拿 plugin_mu_。若在 close 里直接 join，就是在「持锁等一个等锁
  /// 的线程」—— 立刻死锁。所以这里只置 closing + Close listener，把条目挪到这张
  /// 表；线程自己会退出，标记 finished 后由下一次 reap 或 Engine::Stop 回收。
  std::vector<std::shared_ptr<PluginHttpServer>> http_servers_retired_;

  /// 停掉并 join 全部插件 HTTP 服务器（Engine::Stop 与析构共用；幂等）。
  void StopPluginHttpServers();

  /// 回收已经跑完的 retired 条目（只 join 已 finished 的线程；永不阻塞）。
  void ReapPluginHttpServers();

  /// 停掉并 retire 某一个 id 的服务器（幂等；不 join，见 ReapPluginHttpServers）。
  ///
  /// 与 DropPluginHttpServers 的区别：后者按**插件**批量停（卸载时用），本函数只停
  /// 一个 id（listen 重入时用）。按插件停会把同一插件别的端口一起带走。
  void ClosePluginHttpServer(const std::string& id);

  /// 本线程内联地把一次请求交给某个插件的 node:http handler（不走 socket）。
  ///
  /// 只用于「插件正在自己的 JS 调用里 fetch 自己的监听端口」这一种情形（见
  /// engine.cc 里 g_inline_http_depth 的说明）：那条链路会「持 plugin_mu_ 等
  /// accept 线程拿 plugin_mu_」，必然死锁。
  /// @param server 目标服务器条目（读 plugin_id / id / host / port）。
  /// @param headers 请求头表（Host 缺失时补一条）。
  /// @returns 成功写入 plugin/http 的成功信封；失败返回 false 并写 error_out。
  bool InlinePluginHttpRequest(const std::shared_ptr<PluginHttpServer>& server,
                               const std::string& method, const std::string& url,
                               const std::vector<std::pair<std::string, std::string>>& headers,
                               const std::string& body, Json* out,
                               std::string* error_out);

  /// 摘掉某插件的全部 HTTP 服务器（插件卸载时用；幂等）。
  ///
  /// 注意调用时机：本函数会 join accept 线程，所以**不能**在持有 plugin_mu_ 的
  /// 地方调用（线程可能正在等那把锁）。卸载路径上它排在 Unload 之后，那里
  /// 已经不持锁。
  void DropPluginHttpServers(const std::string& plugin_id);

  /// 已被原生同名工具遮蔽的插件工具（name -> pluginId）。
  ///
  /// 为什么要有它：list_tools 每个 step 都会被调一次（system prompt 一次 +
  /// 请求一次），遮蔽日志如果每次都打，logcat 会被同一句话刷满。这里记住
  /// 「已经记过的」，只在第一次（或换了插件）时打一条。受 mu_ 保护。
  std::map<std::string, std::string> plugin_tool_shadow_logged_;
  std::unique_ptr<WorkspaceStore> workspaces_;
  std::unique_ptr<questions::WaterfallBroker> waterfall_;
  std::unique_ptr<tools::FsTools> fs_tools_;
  std::unique_ptr<ShellTool> shell_;
  /// 内置 pwsh（<home>/pwsh）。未解压/架构不符时 Available() 会给原因，
  /// pwsh 工具退化成「不可用」纯文本，绝不影响 /bin/sh 那条路径。
  std::unique_ptr<tools::PwshHosted> pwsh_;
  Router router_;
};

}  // namespace dsh
