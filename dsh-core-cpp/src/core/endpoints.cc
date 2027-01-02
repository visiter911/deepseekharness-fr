// SPDX-License-Identifier: Apache-2.0
// src/core/endpoints.cc —— 全部一元 RPC 端点。
//
// 每个端点都要对齐 docs/WIRE-CONTRACT.md §2 的 args 形状：
//   session/list       -> {_request:{}}
//   session/create     -> {request:{...}}
//   workspace/create   -> {request:{path}}
//   $events/result     -> 扁平 {clientId,eventId,outcome}
// 形状注册在 Engine::RegisterEndpoints，这里只写业务。

#include "dsh/core/engine.h"

#include <algorithm>
#include <chrono>
#include <filesystem>
#include <map>
#include <set>
#include <string>
#include <thread>
#include <utility>

#include "dsh/core/bytes.h"
#include "dsh/loop/agent_loop.h"
// 原版 emit 转发事件（plugin-manager/changed、schedule/changed 等）。
#include "dsh/pluginhost/event_bus.h"
#include "dsh/settings/store.h"
#include "dsh/loop/assistant_stream.h"
#include "dsh/llm/openai.h"
// userQuestions/answer 的一元端点 + continued 状态表 / 答复消息构造
// （原版 dsh-user-questions/src/index.ts:169-211）。
#include "dsh/account/endpoints.h"
// actionCards/act（原版 dsh-action-cards/src/index.ts:341-353 的 @Remote act）。
// 端点实现与逐条原版依据见 src/actioncards/endpoints.cc 与 endpoints.h 文件头。
#include "dsh/actioncards/endpoints.h"
// 附件读取端点（session/attachment）：image/file 块的持久化引用 -> 字节。
// 原版 dsh-api-session-controller/src/index.ts:499-501 的 @Remote('attachment')。
#include "dsh/attachment/attachment.h"
#include "dsh/questions/question_answer.h"
#include "dsh/questions/waterfall.h"
// pluginMarket 四个 @Remote + pluginRecommendations/describe（new：src/recommend）。
#include "dsh/recommend/plugin_market.h"
#include "dsh/pluginhost/fetch.h"
#include "dsh/settings/store.h"
#include "dsh/tools/fs_tools.h"
#include "dsh/tools/shell.h"
#include "dsh/tools/web_tools.h"
// skills/list 一元端点（原版 @deepseek-ai/dsh-api-session-controller 的 sessionSkillCatalog
// service：skill-catalog.ts:35-91；结果 schema 见 dsh-api-remotes/lib/client.js 的
// "skills/list" 条目）。实现在 src/skills/skill_tool.cc。
#include "dsh/skills/skills.h"
#include "dsh/session/title.h"
#include "dsh/workspace/workspace.h"

namespace dsh {

/// 只读诊断端点（实现在 src/pluginhost/install_rpc.cc）：回宿主里已注册的
/// 端点与设置命名空间。这里只是前向声明，注册处只 +1 行。
Status PluginEndpointsRpc(const Json& args, Json* value, void* user);

namespace {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

/// 投一条原版 emit 转发事件（args 用位置参数数组，与原版监听器签名一致）。
///
/// 与 engine.cc 里那份同名的匿名命名空间函数是**两份独立的实例**：两个翻译单元
/// 各有一份 internal linkage 的小工具，不构成 ODR 冲突，也避免为了一个两行的
/// 转发函数去动 engine.h 的公开面（那个头正被多个并行任务持有）。
///
/// 载荷形状的对账点在 pluginhost/include/dsh/pluginhost/event_bus.h 的
/// 「原版 $events 转发事件（emit）」一节：只有那里的白名单条目才会真的发出去。
void EmitForwarded(const char* event, JsonArray args) {
  pluginhost::PublishForwardedEvent(event, Json(std::move(args)));
}
Engine* Eng(void* user) { return static_cast<Engine*>(user); }

/// 插件市场索引服务的端点上下文（本文件的静态对象）。
///
/// 为什么住在 endpoints.cc 而不是 Engine 成员：Engine 的 settings_ 是私有成员，
/// 而本任务的写入范围只允许 endpoints.cc 的注册行 + src/recommend。这个静态
/// 对象的生命周期是进程（Router 只存指针、从不 delete），与 router_ 的实际使用
/// 期一致；Engine 只有一个实例（FFI 层单例），所以不存在「第二个引擎覆盖它」。
struct RecommendContextHolder {
  recommend::EndpointContext ctx;
  bool initialized = false;
};

RecommendContextHolder& RecommendContext() {
  static RecommendContextHolder holder;
  return holder;
}

/// 附件库的端点上下文（文件级静态对象，Router 只存指针、从不 delete）。
/// 与 RecommendContextHolder 同一条理由：Engine 的 config() 是公开接口，但
/// Router 的 user 参数只存一个 void*，所以 `$DSH_HOME` 在注册时一并填进来。
attachment::EndpointContext g_attachment_ctx;

/// C++20 的 `u8string()` 返回 `std::u8string`（char8_t），
/// 与 `std::string` 不隐式互转。所有落 Json 的路径都要过这一层。
std::string Utf8(const std::filesystem::path& p) {
  const auto s = p.u8string();
  return std::string(s.begin(), s.end());
}

}  // namespace

// ------------------------------------------------------------------ 注册


// ------------------------------------------------- 原版 $events 转发（emit）接线
//
// 为什么用「端点包装器」而不是改各自的实现文件：
//   * settings/ 与 schedule/ 两个模块是并行任务正在写的文件，越界改会撞车；
//   * 这里（core/endpoints.cc）本来就是「注册表 + 装配」的地方，包一层正好；
//   * 转发是**纯观察**：原实现一行不改，行为在包装器里「成功之后加一条推送」。
//
// 三条事件的原版依据（声明与发出点都写在这里，改之前先对账）：
//   settings/document-updated(ns, revision)
//     dsh-settings/src/types.ts:75；发出点 src/index.ts:317、:338（每次写文档成功后）
//   llm/adapters-updated() / llm/models-updated(provider)
//     dsh-llm/src/types.ts:24、:30；发出点 src/index.ts:382-399（注册表提交点）
//   schedule/changed()
//     dsh-schedule/src/types.ts:634；发出点 src/index.ts:603（每次成功变更后）

/// 从 settings store 里取某个 ns 的生效值（写前/写后快照与 revision 共用）。
Json SettingsValueSnapshot(settings::EndpointContext* ctx, const std::string& ns) {
  if (ctx == nullptr || ctx->store == nullptr || ns.empty()) return Json(JsonObject{});
  const settings::NamespaceView* view = ctx->store->Find(ns);
  return view == nullptr ? Json(JsonObject{}) : view->value;
}

/// 写成功后发 settings/document-updated(ns, revision)，ns==models 时再发 llm 目录事件。
///
/// revision 由 store 在写时递增，写成功后重查一次视图即得（原版就是回写后的值）。
/// 失败（含 ns 未注册）不推：客户端没东西可重读。
void AfterSettingsWrite(settings::EndpointContext* ctx, const std::string& ns,
                       const Json& before_models) {
  if (ctx == nullptr || ctx->store == nullptr || ns.empty()) return;
  const settings::NamespaceView* view = ctx->store->Find(ns);
  if (view == nullptr) return;
  {
    JsonArray args;
    args.push_back(Json(ns));
    args.push_back(Json(static_cast<std::int64_t>(view->revision)));
    EmitForwarded("settings/document-updated", std::move(args));
  }
  if (ns != "models") return;
  // provider 目录 = models.providers[]；身份是 protocol，内容是 models 数组。
  // 两者分开比较，才能区分「这个 provider 换了协议」（adapters）与「模型表变了」
  // （models）—— 原版就是两个独立事件。
  auto provider_map = [](const Json& doc) {
    std::map<std::string, std::string> out;
    if (!doc.is_object()) return out;
    const Json* providers = doc.find("providers");
    if (providers == nullptr || !providers->is_array()) return out;
    for (const Json& item : providers->array()) {
      if (!item.is_object()) continue;
      const std::string id = item.get_string("id");
      if (id.empty()) continue;
      std::string fingerprint = item.get_string("protocol");
      fingerprint += "\n";
      const Json* models = item.find("models");
      fingerprint += (models != nullptr) ? models->dump() : std::string("[]");
      out[id] = std::move(fingerprint);
    }
    return out;
  };
  const std::map<std::string, std::string> old_map = provider_map(before_models);
  const std::map<std::string, std::string> new_map = provider_map(view->value);
  bool directory_changed = old_map.size() != new_map.size();
  for (const auto& kv : old_map) {
    auto it = new_map.find(kv.first);
    if (it == new_map.end()) { directory_changed = true; continue; }
    if (kv.second.substr(0, kv.second.find('\n')) !=
        it->second.substr(0, it->second.find('\n'))) {
      directory_changed = true;
    }
  }
  if (directory_changed) {
    // 无载荷事件：args 是空数组（原版声明 () => void）。
    EmitForwarded("llm/adapters-updated", JsonArray{});
  }
  for (const auto& kv : new_map) {
    auto it = old_map.find(kv.first);
    if (it != old_map.end() && it->second == kv.second) continue;  // 没变
    JsonArray args;
    args.push_back(Json(kv.first));
    EmitForwarded("llm/models-updated", std::move(args));
  }
}

/// settings/update|replace|mutate 的共同包装：写前抓 models 快照 -> 原实现 ->
/// 成功后推事件。@param impl 原模块的处理函数（一行不改地调用它）。
Status SettingsWriteWithEvents(Handler impl, const std::string& what,
                              const Json& args, Json* value, void* user) {
  settings::EndpointContext* ctx = static_cast<settings::EndpointContext*>(user);
  const std::string ns = args.get_string("ns");
  const Json before_models = SettingsValueSnapshot(ctx, ns);
  const Status st = impl(args, value, user);
  if (!st.ok()) return st;  // 失败不推（原版在 commit 之后 emit）
  (void)what;
  AfterSettingsWrite(ctx, ns, before_models);
  return st;
}

Status SettingsUpdateForwarded(const Json& args, Json* value, void* user) {
  return SettingsWriteWithEvents(&settings::SettingsUpdate, "settings/update", args, value, user);
}
Status SettingsReplaceForwarded(const Json& args, Json* value, void* user) {
  return SettingsWriteWithEvents(&settings::SettingsReplace, "settings/replace", args, value, user);
}
Status SettingsMutateForwarded(const Json& args, Json* value, void* user) {
  return SettingsWriteWithEvents(&settings::SettingsMutate, "settings/mutate", args, value, user);
}

/// schedule/create 与 schedule/edit 的共同包装：成功后发 schedule/changed()。
///
/// 只包这两个写端点：list/view/catalog 不改任务集，推了会让客户端白白重拉。
/// 原版也是「每次成功变更之后」发（src/index.ts:603），不是每次读都发。
Status ScheduleWriteWithEvents(Handler impl, const Json& args, Json* value,
                              void* user) {
  const Status st = impl(args, value, user);
  if (!st.ok()) return st;
  EmitForwarded("schedule/changed", JsonArray{});
  return st;
}

Status ScheduleCreateForwarded(const Json& args, Json* value, void* user) {
  return ScheduleWriteWithEvents(&schedule::ScheduleCreate, args, value, user);
}
Status ScheduleEditForwarded(const Json& args, Json* value, void* user) {
  return ScheduleWriteWithEvents(&schedule::ScheduleEdit, args, value, user);
}
void Engine::RegisterEndpoints() {
  // session
  // 会话自动续跑（rc2 sessionAutoResume 命名空间）。watch 是 WS stream 端点，
  // 在 engine.cc 的 HandleStreamOpen 里单独分发（与 userQuestions/attachWait 同路径）。
  router_.Register("sessionAutoResume/decide", &Engine::SessionAutoResumeDecide, this,
                  ArgsShape::kFlat);

  router_.Register("session/list", &Engine::SessionList, this, ArgsShape::kUnderscoreRequest);
  router_.Register("session/create", &Engine::SessionCreate, this, ArgsShape::kRequest);
  router_.Register("session/messages", &Engine::SessionMessages, this, ArgsShape::kRequest);
  router_.Register("session/prompt", &Engine::SessionPrompt, this, ArgsShape::kRequest);
  router_.Register("session/cancel", &Engine::SessionCancel, this, ArgsShape::kRequest);
  // 0.4 rc.1 inbox 队列操作（原版 @Remote('updateQueue') / @Remote('resumeQueue')，
  // api/session-controller/src/index.ts:358-370）。请求体经 kRequest 剥壳：
  //   updateQueue {sessionId, itemId, action:{kind:'edit'|'remove'|'steer', content?}}
  //   resumeQueue {sessionId}
  router_.Register("session/updateQueue", &Engine::SessionUpdateQueue, this, ArgsShape::kRequest);
  router_.Register("session/resumeQueue", &Engine::SessionResumeQueue, this, ArgsShape::kRequest);
  // session/compact：手动压缩（原版 ctx.compaction.compactNow / 命令 /compact）。
  // args 扁平 {sessionId, sourceCommandId?}：本内核的手动压缩在 HTTP 线程同步跑完
  // （摘要是一次秒级往返），所以不复用 prompt 的「后台线程 + 立即返回」模式 ——
  // 调用方要拿到六类失败码与压缩量做 UI 反馈。
  router_.Register("session/compact", &Engine::SessionCompact, this, ArgsShape::kFlat);
  // 模型目录：rc2 把它从 session-controller 挪到 settings-controller 的 models 命名空间
  // （api/settings-controller/src/models.ts:113-115 的 namespace:'models'，
  //  :169-172 的 @Remote catalog）。新名 models/catalog 是权威入口；
  //  session/modelCatalog 保留为兼容别名（bridge/桌面旧客户端仍按它读），
  // 两条都注册、同一个实现、同一份形状。
  router_.Register("models/catalog", &Engine::ModelsCatalog, this, ArgsShape::kFlat);
  // models/initializeDefaultModel（原版 models.ts:79-104）：登录后若无 provider
  // API key，把默认模型设为首个账户模型。无参（kFlat）。
  router_.Register("models/initializeDefaultModel", &Engine::ModelsInitializeDefaultModel,
                   this, ArgsShape::kFlat);
  router_.Register("session/modelCatalog", &Engine::SessionModelCatalog, this, ArgsShape::kFlat);
  router_.Register("session/selectModel", &Engine::SessionSelectModel, this, ArgsShape::kRequest);
  // 思考等级热切换：写 ui-chat.reasoning_effort，下一轮请求立即用新值。
  // 单独开一个端点而不是让客户端直接 settings/update：客户端要同时拿到
  // 「裁剪后的生效值」，这个裁剪逻辑在内核里（能力上限 vs 选择）。
  router_.Register("session/setReasoning", &Engine::SessionSetReasoning, this, ArgsShape::kFlat);
  // workspace
  router_.Register("workspace/create", &Engine::WorkspaceCreate, this, ArgsShape::kRequest);
  router_.Register("workspace/list", &Engine::WorkspaceList, this, ArgsShape::kFlat);
  // 0.4：工作区环境（多目录）/ 改名 / 资源可用性。
  // workspace/follow 是**流式**端点（server.cc 的 open 帧直接走 HandleStreamOpen），
  // 不是一元 RPC：不要在这里注册成 kFlat，否则与流式语义冲突。
  // （保留 Engine::WorkspaceFollow 仅供单测/诊断拿到同一份 baseline。）
  router_.Register("workspace/edit", &Engine::WorkspaceEdit, this, ArgsShape::kFlat);
  router_.Register("workspace/updateEnvironment", &Engine::WorkspaceUpdateEnvironment, this,
                    ArgsShape::kFlat);
  router_.Register("workspace/checkResources", &Engine::WorkspaceCheckResources, this,
                    ArgsShape::kFlat);
  router_.Register("workspace/delete", &Engine::WorkspaceDelete, this, ArgsShape::kFlat);
  // 0.4 rc.1：注册表级置顶 / 归档（原版 workspace-controller/src/index.ts:230-243
  // 的 @Remote('pinSession') / @Remote('unpinSession')，外加 archive/unarchive 两个
  // 会话归档命令；请求体都是 {sessionId}）。
  router_.Register("workspace/pinSession", &Engine::WorkspacePinSession, this, ArgsShape::kFlat);
  router_.Register("workspace/unpinSession", &Engine::WorkspaceUnpinSession, this,
                    ArgsShape::kFlat);
  router_.Register("workspace/archiveSession", &Engine::WorkspaceArchiveSession, this,
                    ArgsShape::kFlat);
  router_.Register("workspace/unarchiveSession", &Engine::WorkspaceUnarchiveSession, this,
                    ArgsShape::kFlat);
  // 目录选择器：本实现走 browse 后端，可直接列目录。
  router_.Register("directoryPicker/list", &Engine::DirectoryList, this, ArgsShape::kFlat);
  // 事件回执
  router_.Register("$events/result", &Engine::EventsResult, this, ArgsShape::kFlat);
  // userQuestions/answer（一元）：超时转 continued 之后的事后作答。
  // 原版 dsh-user-questions/src/index.ts:169-211 的 @Remote('answer')，
  // 描述符 typert.host.js:48-119。args 扁平 {agentId, callId, answer}，
  // 回**布尔**（true=仍可作答且已受理 / false=不是可作答的 continued 提问）。
  // 注意与 attachWait 的分工：attachWait 是 stream（engine.cc 的 HandleStreamOpen），
  // 本端点是**一元**，走的是这张 router_ 表 —— 这也是 task-90 报告里
  // 「写进 endpoints.cc 的 Register」与 task-71「stream 落在 engine.cc」的差别所在。
  router_.Register("userQuestions/answer", &questions::UserQuestionsAnswerRpc, this,
                   ArgsShape::kFlat);
  // 设置：四个写方法的 args 都是扁平位置参数摊平，describe 是空对象。
  router_.Register("settings/describe", &settings::SettingsDescribe, &settings_ctx_, ArgsShape::kFlat);
  // 三个写端点走转发包装器：行为与原实现逐字节相同，成功后多推
  // settings/document-updated（ns==models 时再推 llm 的目录事件）。
  router_.Register("settings/update", &SettingsUpdateForwarded, &settings_ctx_, ArgsShape::kFlat);
  router_.Register("settings/replace", &SettingsReplaceForwarded, &settings_ctx_, ArgsShape::kFlat);
  router_.Register("settings/mutate", &SettingsMutateForwarded, &settings_ctx_, ArgsShape::kFlat);
  // 自动化任务
  router_.Register("schedule/deliveryLimits", &schedule::ScheduleDeliveryLimits, &schedule_ctx_, ArgsShape::kFlat);
  // 写端点走转发包装器：成功后推 schedule/changed()。
  router_.Register("schedule/create", &ScheduleCreateForwarded, &schedule_ctx_, ArgsShape::kFlat);
  router_.Register("schedule/list", &schedule::ScheduleList, &schedule_ctx_, ArgsShape::kFlat);
  router_.Register("schedule/catalog", &schedule::ScheduleCatalog, &schedule_ctx_, ArgsShape::kFlat);
  router_.Register("schedule/view", &schedule::ScheduleView, &schedule_ctx_, ArgsShape::kFlat);
  router_.Register("schedule/edit", &ScheduleEditForwarded, &schedule_ctx_, ArgsShape::kFlat);
  // 插件（能力）清单
  router_.Register("plugin-inventory/list", &plugins::PluginInventoryList, &plugins_ctx_, ArgsShape::kFlat);
  // 插件开关：与原版 pluginManager 的 setBundleEnabled/setPluginEnabled 对齐。
  router_.Register("plugin-manager/setEnabled", &Engine::PluginSetEnabled, this, ArgsShape::kFlat);
  // 斜杠命令：原版 remote.commands.list/execute 的对应物。
  router_.Register("commands/list", &Engine::CommandsList, this, ArgsShape::kFlat);
  router_.Register("commands/execute", &Engine::CommandsExecute, this, ArgsShape::kFlat);
  // 插件热更新：重读 plugins.json，立即生效，不重启进程。
  router_.Register("plugin-manager/reload", &Engine::PluginReload, this, ArgsShape::kFlat);
  router_.Register("plugin-manager/setMeta", &Engine::PluginSetMeta, this, ArgsShape::kFlat);
  router_.Register("plugin/render", &Engine::PluginRender, this, ArgsShape::kFlat);
  router_.Register("plugin/invoke", &Engine::PluginInvoke, this, ArgsShape::kFlat);
  // 插件安装（npm / github 下载 + 解包），实现在 src/pluginhost/install_rpc.cc。
  router_.Register("plugin/install", &Engine::PluginInstall, this, ArgsShape::kFlat);
  router_.Register("plugin/uninstall", &Engine::PluginUninstall, this, ArgsShape::kFlat);
  router_.Register("plugin/list", &Engine::PluginList, this, ArgsShape::kFlat);
  // 只读诊断：宿主里已注册的端点/设置 ns（验证插件 apply(ctx) 是否真的跑了）。
  router_.Register("plugin/endpoints", &PluginEndpointsRpc, this, ArgsShape::kFlat);
  // 载入 / 卸载 / 热重载（实现在 src/pluginhost/install_rpc.cc）：install 之后
  // 由 UI 显式控制某个插件是否在跑，不必重启内核。
  router_.Register("plugin/load", &Engine::PluginLoad, this, ArgsShape::kFlat);
  router_.Register("plugin/unload", &Engine::PluginUnload, this, ArgsShape::kFlat);
  router_.Register("plugin/reload", &Engine::PluginHotReload, this, ArgsShape::kFlat);
  // 插件登记的 slot 元数据（给 Flutter 编排渲染用）：扁平空参数。
  router_.Register("plugin/slots", &Engine::PluginSlots, this, ArgsShape::kFlat);
  // 会话级操作：原版分散在 session-controller 与 ui-workspace。
  router_.Register("session/rename", &Engine::SessionRename, this, ArgsShape::kRequest);
  router_.Register("session/archive", &Engine::SessionArchive, this, ArgsShape::kRequest);
  router_.Register("session/unarchive", &Engine::SessionUnarchive, this, ArgsShape::kRequest);
  router_.Register("session/search", &Engine::SessionSearch, this, ArgsShape::kFlat);
  router_.Register("session/fork", &Engine::SessionFork, this, ArgsShape::kRequest);
  // 消息反馈：原版 message-feedback 的 list/put/delete。
  router_.Register("messageFeedback/list", &Engine::FeedbackList, this, ArgsShape::kFlat);
  router_.Register("messageFeedback/put", &Engine::FeedbackPut, this, ArgsShape::kRequest);
  router_.Register("messageFeedback/delete", &Engine::FeedbackDelete, this, ArgsShape::kFlat);
  // 终端用的直接 shell 端点（不经过模型）。
  router_.Register("shell/run", &Engine::ShellRun, this, ArgsShape::kFlat);
  router_.Register("shell/start", &Engine::ShellStart, this, ArgsShape::kFlat);
  router_.Register("shell/poll", &Engine::ShellPoll, this, ArgsShape::kFlat);
  router_.Register("shell/kill", &Engine::ShellKill, this, ArgsShape::kFlat);
  // 交互式 PTY：终端面板的正解。
  router_.Register("shell/ptyOpen", &Engine::ShellPtyOpen, this, ArgsShape::kFlat);
  router_.Register("shell/ptyWrite", &Engine::ShellPtyWrite, this, ArgsShape::kFlat);
  router_.Register("shell/ptyRead", &Engine::ShellPtyRead, this, ArgsShape::kFlat);
  router_.Register("shell/ptyResize", &Engine::ShellPtyResize, this, ArgsShape::kFlat);
  router_.Register("shell/ptyClose", &Engine::ShellPtyClose, this, ArgsShape::kFlat);
  router_.Register("fs/readFile", &Engine::FsReadFile, this, ArgsShape::kFlat);
  router_.Register("fs/writeFile", &Engine::FsWriteFile, this, ArgsShape::kFlat);
  router_.Register("fs/listTree", &Engine::FsListTree, this, ArgsShape::kFlat);
  router_.Register("fs/delete", &Engine::FsDelete, this, ArgsShape::kFlat);
  // 插件侧 IO 端口：node:fs / node:os / node:crypto 三个 shim 的唯一后端。
  //
  // 为什么是**内核端点**而不是 ctx 上的 C 函数：插件已经能通过全局数据桥
  // (global.__dshHostBridge.invoke) 调 Router，多开一个端点不需要在 QuickJS
  // 边界上再加一个函数面，也让参数校验/错误信封沿用同一套。
  // 注意：它**不是**给客户端用的（插件侧专用，形状见 Engine::PluginFs）。
  router_.Register("plugin/fs", &Engine::PluginFs, this, ArgsShape::kFlat);
  // 插件侧 IO 端口：node:fs / node:os / node:crypto 三个 shim 的唯一后端。
  //
  // 为什么是**内核端点**而不是 ctx 上的 C 函数：插件已经能通过全局数据桥
  // (global.__dshHostBridge.invoke) 调 Router，多开一个端点不需要在 QuickJS
  // 边界上再加一个函数面，也让参数校验/错误信封沿用同一套。
  // 注意：它**不是**给客户端用的（插件侧专用，形状见 Engine::PluginFs）。
  router_.Register("plugin/fs", &Engine::PluginFs, this, ArgsShape::kFlat);
  // 插件侧出站 HTTP 端口：shim 的 fetch 唯一后端（Engine::PluginHttp 在 engine.cc）。
  // 与 plugin/fs 同一口径：**不是**给客户端用的；同样刻意不归属任何插件
  // （门禁对未归属端点放行，见下面的 endpoint_owner_ 注释）。
  // 只允许 http/https，**允许**回环与私网（本机 llm-router / 生图端点要用）。
  router_.Register("plugin/http", &Engine::PluginHttp, this, ArgsShape::kFlat);
  // 插件侧压缩端口：shim 的 node:zlib 唯一后端（Engine::PluginZlib 在 engine.cc，
  // 真实现是 src/pluginhost/host.cc 的 ZlibTransform —— 那里链接 libz）。
  // 与 plugin/fs、plugin/http 同一口径：**不是**给客户端用的。
  //   plugin/zlib 扁平 {op, dataBase64} -> {dataBase64, size}
  router_.Register("plugin/zlib", &Engine::PluginZlib, this, ArgsShape::kFlat);
  // 插件自己的 node:http 服务器（真监听端口）。与 ctx.webServer 是两条通道：
  // webServer 挂在内核自己的 HTTP 服务上（要 cookie 鉴权）；这里是插件自己
  // listen 的端口（插件自己决定鉴权，内核只限制绑定地址必须是回环）。
  //   plugin/httpServer/listen 扁平 {id, pluginId, host, port} -> {port, host, id}
  //   plugin/httpServer/close  扁平 {id}                     -> {id, closed}
  router_.Register("plugin/httpServer/listen", &Engine::PluginHttpServerListen, this,
                   ArgsShape::kFlat);
  router_.Register("plugin/httpServer/close", &Engine::PluginHttpServerClose, this,
                   ArgsShape::kFlat);
  // 插件 HTTP 路由（ctx.webServer）：shim 的 register/unregister 唯一后端。
  // 与 plugin/fs、plugin/http 同一口径：**不是**给客户端用的，也不归属任何插件
  // （门禁对未归属端点放行，见 endpoint_owner_ 的注释）。
  //   plugin/webServer/register   扁平 {kind, path, pluginId, id?} -> {id, kind, path}
  //   plugin/webServer/unregister 扁平 {id}                       -> {id, removed}
  router_.Register("plugin/webServer/register", &Engine::PluginWebServerRegister, this,
                   ArgsShape::kFlat);
  router_.Register("plugin/webServer/unregister", &Engine::PluginWebServerUnregister, this,
                   ArgsShape::kFlat);
  // 插件系统提示段落（ctx.systemPrompt）：shim 的 section/unregister/getSectionOrder
  // 唯一后端。与 plugin/fs、plugin/http、plugin/webServer 同一口径：
  // **不是**给客户端用的，也不归属任何插件（门禁对未归属端点放行）。
  //   plugin/systemPrompt/section     {pluginId, name, order, providerKey} -> {name, order}
  //   plugin/systemPrompt/unregister  {name}                              -> {name, removed}
  //   plugin/systemPrompt/orders      {}                                  -> {SECTION_ORDERS...}
  router_.Register("plugin/systemPrompt/section", &Engine::PluginSystemPromptSection, this,
                   ArgsShape::kFlat);
  router_.Register("plugin/systemPrompt/unregister", &Engine::PluginSystemPromptUnregister,
                   this, ArgsShape::kFlat);
  router_.Register("plugin/systemPrompt/orders", &Engine::PluginSystemPromptOrders, this,
                   ArgsShape::kFlat);
  // 上游模型列表：设置页点「从上游拉取」时调，GET {base}/v1/models。
  router_.Register("models/fetch", &Engine::ModelsFetch, this, ArgsShape::kFlat);
  // 局域网桥接：手机内核主动外连电脑侧 LAN bridge。
  // 两个都是无参数端点（kFlat），配置全从设置层 bridge namespace 现读现用，
  // 所以 UI 改完地址/票即刻生效，不必重启内核。
  router_.Register("bridge/status", &Engine::BridgeStatus, this, ArgsShape::kFlat);
  router_.Register("bridge/probe", &Engine::BridgeProbe, this, ArgsShape::kFlat);
  // 把本机会话搬到电脑（POST 电脑侧 /bridge/import）。
  // args 扁平 {sessionId,cwd?,sessionIdOnDesktop?}：与 bridge/probe 同口径，
  // 配置全从设置层 bridge namespace 现读现用，不额外引入状态。
  router_.Register("bridge/import", &Engine::BridgeImport, this, ArgsShape::kFlat);
  // 配对与换票：同样无参数（kFlat），配置仍然只从设置层读地址/CA。
  //   bridge/pair   -> 生成/复用设备密钥，POST 电脑侧 /bridge/pair，再立刻 auth 换票
  //   bridge/ticket -> 票没到期就别换（留 60 秒余量），到期才 auth 一次
  //   bridge/rekey  -> 清掉本机 device.json（换电脑/对端被撤销时用）
  router_.Register("bridge/pair", &Engine::BridgePair, this, ArgsShape::kFlat);
  // bridge/ticket：Flat args，可选 {force:bool}（缺省 false = 未过期就复用旧票；true = 强制做一次 auth 换新票，
  // 用于电脑端重启后 ticket 全部 401 的恢复）。
  router_.Register("bridge/ticket", &Engine::BridgeTicket, this, ArgsShape::kFlat);
  router_.Register("bridge/rekey", &Engine::BridgeRekey, this, ArgsShape::kFlat);
  // 目标：原版 goal 包的 Remote('get'/'create'/'edit'/'pause'/'resume'/'clear')。
  // get 与 job/list 一样是位置参数摊平（args 扁平），其余带 request 包装。
  router_.Register("goals/get", &Engine::GoalsGet, this, ArgsShape::kFlat);
  router_.Register("goals/create", &Engine::GoalsCreate, this, ArgsShape::kRequest);
  router_.Register("goals/edit", &Engine::GoalsEdit, this, ArgsShape::kRequest);
  router_.Register("goals/pause", &Engine::GoalsPause, this, ArgsShape::kRequest);
  router_.Register("goals/resume", &Engine::GoalsResume, this, ArgsShape::kRequest);
  router_.Register("goals/clear", &Engine::GoalsClear, this, ArgsShape::kRequest);
  // 两个终态入口（审计 A6 的 G4）。原版 complete 是 Remote('complete')
  // （dsh-goal/src/index.ts:392-402，args 是 (agent, ref)）；block 是进程内方法
  // （index.ts:411-426），本内核开成同名端点并把 reason 放进 request
  // （{sessionId, reason:{code,message}}），形状见 agent_ops.cc 的 GoalsBlock 注释。
  router_.Register("goals/complete", &Engine::GoalsComplete, this, ArgsShape::kRequest);
  router_.Register("goals/block", &Engine::GoalsBlock, this, ArgsShape::kRequest);
  // 后台作业：原版 api/job-controller 的 list（流式，本实现取首帧）与 kill。
  router_.Register("job/list", &Engine::JobList, this, ArgsShape::kFlat);
  router_.Register("job/kill", &Engine::JobKill, this, ArgsShape::kFlat);
  // 网页提供方清单：原版 ctx.web 服务的 @Remote 方法（dsh-web/src/index.ts:173-179
  // 的 listProviders()）。客户端经 web Remote 命名空间调用同一方法，即
  // ctx.remote.web.listProviders()（dsh-web/README.zh.md:89、:92-93）。
  //
  // 无参数（原版 listProviders() 形参表为空，见
  // node_modules/@deepseek-ai/dsh-web/lib/typert.host.js:31-32 的 parameters: []），
  // 所以是 kFlat。返回值是 {search:[{id,description}], fetch:[{id,description}]}，
  // 形状逐字照 WebProviderList（dsh-web/src/types.ts:193-198）与 typert 生成的结果
  // schema（dsh-web/lib/typert.host.js:7-22）。
  //
  // 为什么放在这里而不是插件里：手机插件宿主没有 ctx.web 服务（理由同
  // src/tools/CMakeLists.txt:11-14 的 web 工具），四个提供方全部编进内核，
  // 所以「已注册」恒为这四个，见 web_tools.cc 的 WebListProviders。
  router_.Register("web/listProviders", &tools::WebListProviders, nullptr, ArgsShape::kFlat);
  // skills/list：人类可调用技能目录（原版 sessionSkillCatalog 的唯一 @Remote）。
  //
  // args 形状是 kRequest —— 与原版描述符一致：parameters 只有一个、name 与 wire 都是
  // request、source=json（dsh-api-remotes/lib/client.js 的 "skills/list" 条目），
  // 所以客户端发 {request:{sessionId}}（与 session/create 同一种包装）。
  // 会话定位（cwd）由装配层在 Engine::Start 里通过 skills::Attach 交的回调给出，
  // 冷会话则退回磁盘 header.cwd（见 src/skills/skill_tool.cc 的 ReadSessionHeaderCwd）。
  //
  // 刻意**不**写进 endpoint_owner_：原版 sessionSkillCatalog 是 ctx 上的服务（不是插件），
  // 插件开关不该连带关掉技能目录（门禁对未归属端点一律放行，同 web/listProviders）。
  router_.Register("skills/list", &skills::SkillsList, this, ArgsShape::kRequest);

  // 附件读取（原版 dsh-api-session-controller 的 session/attachment，
  // src/index.ts:499-501 的 @Remote('attachment')，业务在 commands.ts:427-440）。
  //
  // 为什么需要它：客户端的图片画廊靠「引用 -> 字节」这一步才能渲染
  // （dsh-client-ui-attachment/src/MessageImage.tsx:103-110 的 load(attachment)；
  // 原版客户端等价物是 client/sessions/session.ts:352-363 的 readAttachment，
  // 它内部就是这一个 Remote）。本内核此前没有任何按 attachmentId 取字节的路径，
  // 于是 image 块只能被丢弃。
  //
  // args 形状：描述符 parameters[0] 名为 request、source 为 json
  // （lib/typert.host.js:1926-1939），所以是 kRequest（{request:{sessionId,attachment}}）。
  // 刻意**不**写进 endpoint_owner_：原版的附件服务是 ctx 上的服务（不是插件），
  // 插件开关不该连带关掉它（门禁对未归属端点放行，同 web/listProviders）。
  g_attachment_ctx.home_dir = config_.home_dir;
  router_.Register("session/attachment", &attachment::SessionAttachment, &g_attachment_ctx,
                   ArgsShape::kRequest);

  // 附件上传（本内核新增；桌面版是客户端直连 Host 的 file-upload 服务，手机端没有
  // 那条链路）。kRequest 与 session/attachment 同形：{request:{sessionId,name?,data,mediaType?}}。
  // 客户端拿回 {file:{...}} / {image:{...}} 后原样放进 session/prompt 的 content 块。
  router_.Register("fileUploads/uploadFile", &attachment::UploadFile, &g_attachment_ctx,
                   ArgsShape::kRequest);
  router_.Register("fileUploads/uploadImage", &attachment::UploadImage, &g_attachment_ctx,
                   ArgsShape::kRequest);

  // 操作卡片：actionCards/act（原版 dsh-action-cards/src/index.ts:341-353 的 @Remote act）。
  //
  // args 形状是 **kFlat** —— 依据是原版描述符本身：四个形参里 agent 走 lookup
  // （scope.context=agent、scope.wire=agentId），其余三个 source=json，所以 wire 上就是
  // 扁平的 {agentId, callId, verb, payload?}，没有 request/_request 包装
  // （lib/typert.remote-client.js:41-135 / lib/typert.host.js:44-133）。
  //
  // user 传 nullptr：act 不需要 Engine 实例 —— 会话事件的读写走
  // actioncards::Runtime 端口（Engine::Start 里装、Stop 里摘）。这样端点本身不碰
  // 任何 Engine 私有成员，也就不必再为它加 friend/宏。
  //
  // 刻意**不**写进 endpoint_owner_：原版 actionCards 是 ctx 上的服务（不是插件），
  // 插件开关不该连带关掉卡片动作（门禁对未归属端点一律放行，同 web/listProviders）。
  router_.Register("actionCards/act", &actioncards::ActionCardsAct, nullptr, ArgsShape::kFlat);

  // 插件市场索引（原版 @deepseek-ai/dsh-plugin-market 的四个 @Remote 方法，
  // 端点名 = <service>/<method>；方法表见 dsh-plugin-market/lib/typert.host.js:196-393）。
  //
  // 为什么放在内核而不是插件里：原版这三个包都要 cordis 服务（pluginManager /
  // actionCards / settings / profileContext），手机插件宿主一个都没有。索引校验
  // 与抓取是纯离线逻辑（原版 dsh-plugin-market-index 也是纯校验器），所以内核
  // 直接实现同一套。**不预置任何官方索引 URL** —— 来源只有用户填的设置项。
  //
  // args 形状：这四个方法的形参都是 JSON 标量/对象（lib/typert.host.js 里
  // parameters[].source === "json"），按 Gateway 的 args 编码即扁平键值，
  // 所以是 kFlat。
  //
  // 上下文：context 必须活得比 router_ 长，而 Engine 只有一个实例，所以用
  // endpoints.cc 的静态 holder（见上面的 RecommendContextHolder 注释）。
  // 已装清单从 <home>/plugins 现读（原版 pluginManager.listBundles 的等价物）：
  // 只投影 market 视图真正用到的 name + version —— 原版 BundleInfo 的 official /
  // optional / availability / readOnlyReason / error 五个字段在本内核没有对应
  // 概念，凭空造出来就是假数据（README 偏离清单里写明）。
  recommend::EndpointContext* market_ctx = &RecommendContext().ctx;
  market_ctx->store = settings_.get();
  market_ctx->list_installed = [this](std::vector<recommend::InstalledBundle>* out) {
    if (out == nullptr || config_.home_dir.empty()) return;
    const std::string plugins_dir = config_.home_dir + "/plugins";
    std::vector<pluginhost::InstalledPlugin> installed;
    if (!pluginhost::ListInstalled(plugins_dir, &installed)) return;
    out->reserve(installed.size());
    for (const pluginhost::InstalledPlugin& plugin : installed) {
      recommend::InstalledBundle bundle;
      bundle.name = plugin.name;
      bundle.version = plugin.version;
      bundle.installed = true;
      out->push_back(std::move(bundle));
    }
  };
  router_.Register("pluginMarket/listIndexes", &recommend::PluginMarketListIndexes,
                   market_ctx, ArgsShape::kFlat);
  router_.Register("pluginMarket/setIndexes", &recommend::PluginMarketSetIndexes,
                   market_ctx, ArgsShape::kFlat);
  router_.Register("pluginMarket/search", &recommend::PluginMarketSearch,
                   market_ctx, ArgsShape::kFlat);
  router_.Register("pluginMarket/readEntryDetail",
                   &recommend::PluginMarketReadEntryDetail, market_ctx,
                   ArgsShape::kFlat);
  // 原版 dsh-plugin-recommendations 唯一的 @Remote（index.ts:87-98）：读一条
  // 推荐卡片的目录文案。本内核没有 actionCards 与 pluginManager，只回空态，
  // 理由见 src/recommend/plugin_market.cc 的 PluginRecommendationDescribe。
  router_.Register("pluginRecommendations/describe",
                   &recommend::PluginRecommendationDescribe, nullptr,
                   ArgsShape::kFlat);
  // 账号：**占位**端点组（实现见 src/account/endpoints.cc，恒为未登录态）。
  // 原版 dsh-deepseek-account 的五个一元 Remote（lib/typert.host.js:446/414/301/574/542）。
  // args 全部扁平：描述符的 parameters 就是 {client} / {client,callbackOrigin,loginSource}，
  // 没有被包装成 request/_request（与 session/create 的差别正来自描述符本身）。
  // 刻意**不**写进 endpoint_owner_：原版的账号是 ctx 上的服务（不是插件），
  // 插件开关不该连带关掉它（门禁对未归属端点一律放行，同 web/listProviders）。
  router_.Register("account/getState", &account::AccountGetState, nullptr, ArgsShape::kFlat);
  router_.Register("account/getProfile", &account::AccountGetProfile, nullptr, ArgsShape::kFlat);
  router_.Register("account/getBalance", &account::AccountGetBalance, nullptr, ArgsShape::kFlat);
  router_.Register("account/startSignIn", &account::AccountStartSignIn, nullptr, ArgsShape::kFlat);
  router_.Register("account/signOut", &account::AccountSignOut, nullptr, ArgsShape::kFlat);


  // 端点 -> 所属插件映射。门禁用它在「插件被禁用」时拒绝该插件名下的全部端点。
  // 名字必须与 plugins/inventory.cc 的静态表一致，否则清单与门禁会不一致。
  endpoint_owner_ = {
      {"session/list", "session-controller"},
      {"session/create", "session-controller"},
      {"session/messages", "session-controller"},
      {"session/prompt", "session-controller"},
      {"session/cancel", "session-controller"},
      {"models/catalog", "session-model"},
      {"models/initializeDefaultModel", "session-model"},
      {"session/modelCatalog", "session-model"},
      {"session/selectModel", "session-model"},
      {"workspace/create", "workspace-controller"},
      {"workspace/list", "workspace-controller"},
    {"workspace/follow", "workspace-controller"},
    {"workspace/edit", "workspace-controller"},
    {"workspace/updateEnvironment", "workspace-controller"},
    {"workspace/checkResources", "workspace-controller"},
    {"workspace/delete", "workspace-controller"},
    // 0.4 rc.1：置顶 / 归档同属 workspace-controller（原版同一个 plugin 的 @Remote）。
    {"workspace/pinSession", "workspace-controller"},
    {"workspace/unpinSession", "workspace-controller"},
    {"workspace/archiveSession", "workspace-controller"},
    {"workspace/unarchiveSession", "workspace-controller"},
      {"directoryPicker/list", "directory-picker"},
      {"$events/result", "remote-events"},
      {"settings/describe", "settings-controller"},
      {"settings/update", "settings-controller"},
      {"settings/replace", "settings-controller"},
      {"settings/mutate", "settings-controller"},
      {"schedule/deliveryLimits", "schedule"},
      {"schedule/create", "schedule"},
      {"schedule/list", "schedule"},
      {"schedule/catalog", "schedule"},
      {"schedule/view", "schedule"},
      {"schedule/edit", "schedule"},
      {"plugin-inventory/list", "plugin-inventory"},
      {"commands/list", "session-controller"},
      {"commands/execute", "session-controller"},
      {"plugin-manager/reload", "plugin-inventory"},
      {"plugin-manager/setMeta", "plugin-inventory"},
      {"plugin/render", "plugin-manager"},
      {"plugin/invoke", "plugin-manager"},
      {"plugin/install", "plugin-manager"},
      {"plugin/uninstall", "plugin-manager"},
      {"plugin/list", "plugin-manager"},
      {"plugin/endpoints", "plugin-manager"},
      {"plugin/load", "plugin-manager"},
      {"plugin/unload", "plugin-manager"},
      {"plugin/reload", "plugin-manager"},
      {"plugin/slots", "plugin-manager"},
      {"session/rename", "session-controller"},
      {"session/archive", "session-controller"},
      {"session/unarchive", "session-controller"},
      {"session/search", "session-controller"},
      {"session/fork", "session-controller"},
      {"messageFeedback/list", "message-feedback"},
      {"messageFeedback/put", "message-feedback"},
      {"messageFeedback/delete", "message-feedback"},
      {"shell/run", "shell-terminal"},
      {"shell/start", "shell-terminal"},
      {"shell/poll", "shell-terminal"},
      {"shell/kill", "shell-terminal"},
      {"shell/ptyOpen", "shell-terminal"},
      {"shell/ptyWrite", "shell-terminal"},
      {"shell/ptyRead", "shell-terminal"},
      {"shell/ptyResize", "shell-terminal"},
      {"shell/ptyClose", "shell-terminal"},
      {"fs/readFile", "shell-terminal"},
      {"fs/writeFile", "shell-terminal"},
      {"fs/listTree", "shell-terminal"},
      {"fs/delete", "shell-terminal"},
      // web/listProviders 同样**不**归属任何插件：原版的 web 是 ctx 上的服务（不是
      // 插件），它的 listProviders 不该被任何插件开关连带关掉；本内核四个 provider
      // 恒编进内核，门禁这里一律放行（RefreshPluginGate 对未归属端点返回 true）。
      //
      // plugin/fs 与 plugin/http 刻意**不**归属任何插件：它们是插件的 IO / 网络能力，
      // 插件是否被「禁用」不该连带把其它插件的文件访问与联网一起关掉。门禁对未归属
      // 端点一律放行（见 Engine::RefreshPluginGate）。
      {"models/fetch", "session-model"},
      {"goals/get", "goal"},
      {"goals/create", "goal"},
      {"goals/edit", "goal"},
      {"goals/pause", "goal"},
      {"goals/resume", "goal"},
      {"goals/clear", "goal"},
      {"goals/complete", "goal"},
      {"goals/block", "goal"},
      {"job/list", "jobs"},
      {"job/kill", "jobs"},
      // pluginMarket / pluginRecommendations 与原版 web/listProviders 同一口径：
      // 原版这两个是 ctx 上的服务（不是插件），不该被任何插件开关连带关掉，
      // 门禁对未归属端点放行（见以上注释）。
  };
  RefreshPluginGate();
}

// ------------------------------------------------------------------ session

/// 这条会话的 origin 是否属于「不进列表」的那几类（声明见 engine.h）。
///
/// rc2 `api/session-controller/src/list.ts:181-183`：
///   `.filter(record => record.header.cwd !== undefined && record.header.origin
///    !== 'subagent' && record.header.origin !== 'side')`
/// —— subagent（子智能体）与 side（侧边对话）不是侧栏行；rewind（回退分支）
/// 是普通行。origin 缺失 = 普通会话（`core/session/src/validation.ts:46-48`）。
///
/// 判据取**持久化的会话头**：先看运行期缓存（热会话已经在内存里，省一次读盘），
/// 冷会话再读 header 文件，保证「本次进程没加载过」的会话也按同一口径排除。
/// 读不到 header（文件坏/还没写过）按普通会话放行：藏掉一个能正常打开的会话，
/// 比多出一行更糟。
///
/// **冷路径自锁、热路径分段加锁**（1.9.13 回归 + 1.9.21 审计 #19 的合并修法）：
///
///   1.9.13 那次回归的教训是：本函数当时自己 `lock(mu_)`，而 `SessionList` 原本
///   已持有 `mu_` 再调它 —— `std::mutex` 不可重入 → 每次 `session/list` 自死锁，
///   客户端 connect 卡在列表读取。所以 `SessionList` 改用了不自锁的 `OriginOfLocked`。
///
///   但「不自锁」的另一半代价是：**任何其它调用方**读 `sessions_` 都是数据竞争
///   （1.9.21 审计 #19）。这里改成两段式：
///     * 热路径：在**本函数内部**持 `mu_` 读运行期缓存（调用方不再负责加锁）；
///     * 冷路径：**释放锁之后**才 `ReadHeader` 读盘 —— 读盘会进 SessionStore 自己
///       的锁，`SessionStore::mu_` 与 `Engine::mu_` 绝不嵌套。
///   于是本函数对调用方无锁序要求（既不会自死锁，也不会竞争），`OriginOfLocked`
///   保留给已持锁的 `SessionList` 用。
bool Engine::SessionOriginUnlisted(const std::string& session_id) {
  std::string origin;
  {
    const std::lock_guard<std::mutex> lock(mu_);
    origin = OriginOfLocked(session_id);
  }
  // 到这里 mu_ 已释放：下面的读盘安全（也是「读盘不持 mu_」这条纪律本身）。
  if (origin.empty() && store_ != nullptr) {
    // 冷会话：读盘会进 SessionStore 自己的锁 —— 调用方不得持 mu_（见上）。
    SessionHeader header;
    bool has_header = false;
    const Status st = store_->ReadHeader(session_id, &header, &has_header);
    (void)st;  // 会话日志不存在 / 首行坏：都按「没有 origin」处理（放行）
    if (has_header) origin = header.origin;
  }
  return origin == "subagent" || origin == "side";
}

/// 运行期缓存里的 origin，**调用方必须已持 `mu_`**（本函数不自锁）。
std::string Engine::OriginOfLocked(const std::string& session_id) const {
  const auto it = sessions_.find(session_id);
  if (it == sessions_.end()) return std::string();
  return it->second->folder.header().origin;
}

Status Engine::SessionList(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* e = Eng(user);
  std::lock_guard<std::mutex> lock(e->mu_);
  JsonArray items;
  for (const auto& kv : e->sessions_) {
    // 归档的会话不出现在列表里（原版就是靠归档让会话「消失」，没有删除）。
    if (kv.second->folder.archived()) continue;
    // 起源（origin）的**列表**语义照 rc2 `api/session-controller/src/list.ts:181-183`：
    //   「Subagent children and side conversations are not sidebar rows, so they
    //    take no result slot; a rewind child is one.」
    // 即 subagent 与 side 不进列表，rewind 照常进。本内核以前只按 archived
    // 过滤，side 会话会混进侧栏（B2 内核验收 B2-4）。
    //
    // 判定用**持久化的会话头**（header.json 的 origin），不是运行期缓存：
    // 冷会话（这次进程还没加载过）也要按同一口径排除。header 读取失败（文件
    // 坏了/还没写过）时按「普通会话」放行 —— 与原版「origin 缺失即普通会话」
    // 同一口径（`core/session/src/validation.ts:46-48` 的三值 + 缺省），
    // 宁可多显示一行，也不把可能正常的会话藏掉。
    // 本函数已持 mu_：用**不自锁**的 OriginOfLocked 读缓存 header。
    // （冷会话不在 sessions_ 里，本就不会出现在这个列表；读盘那条路径只服务
    //  SessionOriginUnlisted 的不持锁调用方。）
    const std::string origin = e->OriginOfLocked(kv.first);
    if (origin == "subagent" || origin == "side") continue;
    // 空白会话**照常返回**，显隐交给客户端 —— 原版本来就是三件事分开做的：
    //   1. 每条事件照写盘（dsh-session-persistence-jsonl/src/storage.ts:549-553
    //      的 enqueueLive，无事件类型过滤）；
    //   2. 列表照返回 blank 行、**不丢弃**（dsh-api-session-controller/src/list.ts
    //      的 list()，方法体在 :145-178；blank 口径在 list.ts:51，
    //      blank = state.blank && event.type !== 'turn/start'，只有 turn/start 清）；
    //   3. 显隐交给客户端（dsh-client-ui-workspace/src/client/tree.ts:229-248 的
    //      sessionVisible()：if (session.blank && session.id !== current) return false）。
    // 本内核以前用 !folder.has_content() 在这里过滤 blank —— 那是把第 3 步的规则
    // 错放到服务端，副作用是「新建会话 -> 设目标 -> 不发消息 -> 重启」之后该会话
    // 连列表都进不来，用户看不到目标条（A1 审计 P1 第 8 条，task-107）。
    // 现在恢复原版口径：服务端返回**全部未归档**会话（blank 位由 summary() 给），
    // Flutter 侧 DshClient.visibleSessions 实现等价的 sessionVisible。
    // 归档仍然在这里过滤（原版靠归档让会话从列表里消失，没有删除）。
    // 摘要里的血缘三项（parentSessionId / origin）与 cwd 由 EventFolder::summary()
    // 从会话头产出，delegationDepth 也在那里总是输出（顶层为 0）。
    // 原版 listFields 的形状见 dsh-api-session-controller/src/list.ts:372-382；
    // 三个键的语义与「有值才展开」的取舍写在 events.h 的 summary() 注释里。
    items.push_back(kv.second->folder.summary());
  }
  std::sort(items.begin(), items.end(), [](const Json& a, const Json& b) {
    return a.get_int64("updatedAt") > b.get_int64("updatedAt");
  });
  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  *value = std::move(out);
  return Status();
}

Status Engine::SessionCreate(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string workspace_id = args.get_string("workspaceId");
  const std::string cwd = args.get_string("cwd");
  // 原版 SessionCreateRequest 的两个可选参数（dsh-api-session-controller/src/types.ts:
  // 268-277 的 SessionCreateRequest）：
  //   * sessionId?：复用空白会话。原版语义在 agent.ts:229-233 的 createSession ->
  //     claim（:332-380）：named 且「可复用 + 日志里没有 turn/start」就复用同一个
  //     Agent；否则 createMinted 现生成新 id。reusable 判定在 commands.ts:140-141
  //     （未归档、且属于目标工作区）。**这是 task-94 遗留的第二步**：不实现它，
  //     用户每点一次「新建」就多留一个空会话（只有当前那个可见，其余永远沉底）。
  //     本内核的等价实现：named 且存在、blank()、未归档、且没要求别的 cwd -> 复用；
  //     其余情况一律现生成新 id（与原版 createMinted 一致）。
  //     偏离点（已在 task-107 报告里写明）：原版 cwd 不符会抛 session/conflict，
  //     本内核的 cwd 缺省来自 EngineConfig（workspace 路径与它在 Flutter 侧本来就
  //     可能不同源），抛错只会让「新建」按钮报一个用户无从处理的错，所以改为
  //     「不复用、新建一个」，用户行为正确、只是多一个空会话。
  //   * agentPreset?：本内核的 preset 只是字符串白名单（engine.cc 的 CurrentPreset()），
  //     没有「按 preset 组装 agent」的概念，写进 header 会是一条谁也不读的假记录。
  //     该参数仍然刻意**不写 header** —— 现在的 header 里 agentPreset 省略，正好对应
  //     原版「未保存 preset」的合法形态（原版注释 types.ts:129-135：只有部署按会话
  //     组装时才写）。
  const std::string named_id = args.get_string("sessionId");
  // ---- 锁区间拆成三段：mu_ 只护 sessions_ 本身，不护文件 IO / 事件派发 ----
  //
  // 为什么拆：整段一把大锁时，「建会话」这个最热路径把 CreateSession（内部要
  // 调 summary() 与 EmitForwarded）和 AttachSession（要写 workspaces.json）
  // 全包在 mu_ 里。一旦其中任一步在 Android 上慢下来（文件系统 / 派发队列），
  // 后续所有持 mu_ 的端点（session/prompt、session/list、skills/list…）都会
  // 排在它后面 —— 实测表现为「点发送后永久卡在 lock(mu_)」，而 CPU 空转、
  // 内核无任何日志。
  //
  // 新结构：锁内只做 sessions_ 的读写与快照（session_id 立即拷出），锁外做
  // AttachSession。session 指针**不出锁区间**，避免锁外悬垂。
  SessionRuntime* session = nullptr;
  std::string create_id = named_id;
  std::string created_session_id;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    if (!named_id.empty()) {
      SessionRuntime* existing = e->FindSession(named_id);
      if (existing != nullptr) {
        const std::string effective_cwd = cwd.empty() ? e->config().cwd : cwd;
        const bool reusable = existing->folder.blank() && !existing->folder.archived() &&
                              existing->cwd == effective_cwd;
        if (reusable) {
          session = existing;
        } else {
          create_id.clear();  // 不可复用：原版的 createMinted 分支
        }
      }
    }
    if (session == nullptr) {
      session = e->CreateSession(workspace_id, cwd, create_id);
      if (session == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "cannot create session");
      }
    }
    created_session_id = session->session_id;
  }
  // AttachSession 落盘（workspaces.json 读-改-写）移到锁外：它不碰 sessions_。
  if (!workspace_id.empty()) {
    e->workspaces_->AttachSession(workspace_id, created_session_id);
  }
  Json out(JsonObject{});
  out["sessionId"] = Json(created_session_id);
  *value = std::move(out);
  return Status();
}

Status Engine::SessionMessages(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  const std::int64_t max_messages = args.get_int64("maxMessages", 60);
  std::lock_guard<std::mutex> lock(e->mu_);
  if (e->FindSession(session_id) == nullptr) {
    return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
  }
  std::vector<Json> events;
  Status st = e->store_->ReadAll(session_id, &events);
  // 场景：空白会话（还没产生对话内容）现在根本不会落盘，读日志自然是
  // "not found"。这不是错误：客户端刚 create 完就可能拉一次历史，
  // 必须回空列表而不是报错，否则当前会话就「发不出消息」了。
  // 只在会话确实空白时容忍；已有内容的会话读失败仍旧照常上抛。
  if (!st && !(st.code() == ErrorCode::kSessionNotFound &&
               !e->FindSession(session_id)->folder.has_content())) {
    return st;
  }
  if (max_messages > 0 && static_cast<std::int64_t>(events.size()) > max_messages) {
    events.erase(events.begin(), events.end() - static_cast<std::ptrdiff_t>(max_messages));
  }
  JsonArray records;
  for (const auto& ev : events) {
    Json envelope(JsonObject{});
    envelope["type"] = Json(std::string("event"));
    envelope["event"] = ev;
    records.push_back(std::move(envelope));
  }
  Json out(JsonObject{});
  out["records"] = Json(std::move(records));
  out["cursor"] = Json(e->FindSession(session_id)->folder.cursor());
  *value = std::move(out);
  return Status();
}

Status Engine::SessionPrompt(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  // ---- 内容块收集：text 拼正文，image/file 留作附件块原样下发 ----
  //
  // 附件块的形状就是上传端点回的引用（{type:'image'|'file', attachment:{...}}），
  // 与原版 resolvePromptFileReceipts 之后的 AttachmentAdmissionPart 一致：客户端
  // 只把已保存的引用回贴，本内核不在 prompt 入口再解析字节。
  // **纯文本路径不变**：没有任何 image/file 块时，下面仍然只走 text。
  std::string text;
  JsonArray kept_blocks;  // 原样保留的块（text + 已校验的 image/file）
  bool has_attachment = false;
  const Json* content = args.find("content");
  if (content != nullptr && content->is_array()) {
    for (const auto& block : content->array()) {
      const std::string type = block.get_string("type");
      if (type == "text") {
        text += block.get_string("text");
        kept_blocks.push_back(block);
        continue;
      }
      if (type != "image" && type != "file") continue;
      const Json* attachment = block.find("attachment");
      if (attachment == nullptr || !attachment->is_object()) continue;
      // 只接受**已经保存**的引用：attachmentId / mediaType 等必填键缺一即拒。
      const std::string attachment_id = attachment->get_string("attachmentId");
      if (attachment_id.empty()) continue;
      // 引用必须能被解析成已保存的附件：解析不过的块直接丢（不把坏引用写进日志）。
      bool valid = false;
      if (type == "image") {
        attachment::ImageAttachmentRef ref;
        std::string reason;
        valid = attachment::ImageRefFromJson(*attachment, &ref, &reason);
      } else {
        attachment::FileAttachmentRef ref;
        std::string reason;
        valid = attachment::FileRefFromJson(*attachment, &ref, &reason);
      }
      if (!valid) continue;
      kept_blocks.push_back(block);
      has_attachment = true;
    }
  }
  if (text.empty() && !has_attachment) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "content has no text block");
  }
  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
  }
  // 这里**不写** user/message：原版由 step() 在 system/message 之后追加
  // （dsh-agent-loop/lib/index.js:867 先提交 system、873-879 才 append user、
  // :881 才 buildRequest），所以日志顺序是 [system, user]。本内核早先在 prompt
  // 入口落盘 user/message，日志变成 user 在 system 之前，只能靠 loop 内存
  // history 的 insert(begin) 纠正 —— 「日志是唯一真源」被破坏（task-44）。
  // 现在只把文本交给 RunPrompt，由它在首个 step 的 system 提交之后落盘。
  // 会话标题仍在入口生成（纯文本派生，与事件顺序无关）。标题是装饰事件，
  // 会先由 AppendEvent 的 pending_wire_events 暂存，等第一条 durable 事件
  // （turn/start、goal/change 等）到达时按原顺序补写。
  {
    std::lock_guard<std::mutex> lock(e->mu_);

    // 会话标题：首条用户消息生成一次，之后不再覆盖。
    // 原版由 Host 的 title 生成器做（走 session/title 事件）；
    // 本实现没有那个插件，就地取首条消息的前 N 个字符当标题，
    // 否则侧栏只能显示 session-xxxx 这种 id，用户没法区分会话。
    //
    // 子代理会话（origin == 'subagent'）**跳过**：它的首条 user 消息是模型写给
    // 子会话的委派书，拿它当标题既不进侧栏（SessionList 会滤掉 subagent），又会
    // 白占一条 session/title 事件。原版的标题由独立 title 服务生成，本内核没有
    // 那层，所以这里按 origin 直接跳过（与 notes/subagent-mvp-plan.md §5 风险 3 一致）。
    const std::string session_origin = session->folder.header().origin;
    if (!session->folder.has_title() && session_origin != "subagent") {
      // 标题用正文；纯附件（没有 text）时给一个固定词，别让侧栏只剩 session-id。
      // 占位词也要走同一套规范化（上游：任何进 session/title 的文本都先 clean）。
      std::string title = text.empty() ? std::string("附件") : text;
      // 0.4 fallback 口径（原版 normalize.ts:fallbackSessionTitle）：
      //   clean（去控制序列/控制字符/方向性字符 + 空白折叠）-> 取前 5 个词 ->
      //   按 40 字节截断 -> trimEnd；**不添加省略号**。CJK 无空格时整段算一个词，
      //   按字节截断且不切码点。
      const std::string flat = dsh::FallbackSessionTitle(
          title, dsh::kSessionTitleFallbackMaxWords, dsh::kSessionTitleFallbackMaxBytes);
      if (!flat.empty()) {
        SessionEvent title_event;
        title_event.type = "session/title";
        title_event.seq = session->folder.cursor() + 1;
        title_event.time = NowMs();
        Json title_data(JsonObject{});
        title_data["title"] = Json(flat);
        title_data["source"] = Json(JsonObject{{"kind", Json(std::string("fallback"))}});
        title_event.data = std::move(title_data);
        e->AppendEvent(session, title_event);
      }
    }
  }
  // AppendEvent 只在 mu_ 内收集 follower 帧；上面那段已放锁，这里锁外统一发。
  e->FlushDeferredSends();

  // ---- 0.4 会话标题 LLM 在这里**不**触发 ----
  //
  // 曾经在这里调过 Engine::MaybeGenerateSessionTitle，但那是个**死调用**：
  // 本入口明确不写 user/message（它要到 AgentLoop 首个 step 的 CommitUserMessage
  // 才落盘，见上面那段注释「这里**不写** user/message」），所以此刻日志里
  // 一条合格人类消息都没有，条件 `eligible == 1` 永不成立 —— 标题 LLM 从不触发
  //（Android probe 实测：session/title-llm-request 与 provider 标题都没出现）。
  // ---- 0.4 rc.1 inbox：mode 决定投递路径（原版 commands.ts:406-407）----
  //
  //   * mode == "steer" → 追加到 next-step（下一 step 注入；空闲时唤醒 driver 起一轮）；
  //   * mode == "queue" → 追加到 next-turn（每条起一轮；忙时排队到当前 driver 的 turn 边界）；
  //   * mode 缺省（或其它值）→ 保持本内核旧行为：立即起轮（不经过 inbox，即使忙也并发）。
  //     上游 type 里 mode 是必填 'queue'|'steer'；Flutter 恒发 'queue'，旧调用方不带 mode
  //     时沿用旧路径，保证既有「立即 prompt」语义与测试不回归。
  const std::string mode = args.get_string("mode");
  const bool queue_mode = (mode == "queue" || mode == "steer");

  // 带附件 / 队列消息本体：完整块数组（text + image/file）作为 UserMessage 交给
  // inbox 或 RunPrompt（与原版 createUserMessage 同形：{id, role, content, source}）。
  Json pending_message;
  if (has_attachment || queue_mode) {
    JsonObject message;
    message.emplace_back("id", Json(std::string("user-") + RandomUuidV4()));
    message.emplace_back("role", Json(std::string("user")));
    message.emplace_back("content", Json(std::move(kept_blocks)));
    message.emplace_back("source", Json(JsonObject{{std::string("kind"),
                                                Json(std::string("user"))}}));
    pending_message = Json(JsonObject(std::move(message)));
  }

  if (queue_mode) {
    // 0.4 rc.1 inbox：mode=='queue' → next-turn（每条起一轮）；mode=='steer' → next-step
    // （下一步注入；空闲时唤醒 driver 起一轮，与原版 agent.steer/followup 的
    // send(message, target, wakeup=true) 一致）。
    // 忙（SessionRunGate 已被 driver 占住）时只入队，不并发起轮；当前 driver 在
    // turn 边界消费（engine.cc RunPrompt 末尾的 inbox 消费块）。
    const std::string target = mode == "steer" ? "next-step" : "next-turn";
    const std::int64_t seq =
        e->InboxSplice(session_id, target, -1, 0, std::vector<Json>{pending_message}, true);
    if (seq == 0) {
      return Status::Error(ErrorCode::kGatewayInternal, "failed to enqueue prompt into inbox");
    }
    // 空闲 → 独占闸占住 driver 槽再开线程；忙 → 不抢闸（避免并发 driver）。
    if (questions::SessionRunGate::Instance().TryAcquireExclusive(session_id)) {
      e->SpawnInboxDriver(session);
    }
    Json out(JsonObject{});
    out["accepted"] = Json(true);
    out["requestId"] = Json(args.get_string("requestId"));
    *value = std::move(out);
    return Status();
  }

  // ---- legacy（mode 缺省或未知）：真正跑模型放到后台线程，prompt 立即返回。 ----
  //
  // 线程入口先记一次 SessionRunGate（计数 +1），退出释放。为什么要它：
  // userQuestions/answer（endpoints.cc 的 UserQuestionsAnswerRpc）必须知道
  // 「这个会话现在有没有 turn 在跑」——有就排队到下一个 turn 边界，没有才独占起一轮。
  // 本内核原先没有任何这种可观测点（EventFolder::running() 是折叠结果，turn/start
  // 落盘前恒为 false，来不及挡并发），所以由这条线程在**起跑前**显式登记。
  // 计数而非布尔：并发多条 prompt 是既有可见行为，本任务不改它。
  // 带附件时把**完整块数组**（text + image/file）作为 user message 本体交给
  // RunPrompt：与目标续跑同一条路 —— 本线程先设 t_pending_user_message，再同线程
  // 调 RunPrompt，由 AgentLoop 在首个 step 的 system/message 之后落盘 user/message
  // （原版 system -> user 时序不变）。
  // 正文为空（纯附件）时给 RunPrompt 一个占位串：它只用于
  // 「pending 为空时拼最小形状」的分支，带附件时 pending 恒非空，占位不会被写进日志。
  const std::string prompt_text = text.empty() ? std::string("附件") : text;
  std::thread([e, session, session_id, prompt_text, pending_message]() {
    struct GateRelease {
      std::string session_id;
      ~GateRelease() { questions::SessionRunGate::Instance().Release(session_id); }
    } release{session_id};
    questions::SessionRunGate::Instance().Acquire(session_id);
    if (pending_message.is_object()) {
      // 消息本体与纯文本必须交给**同一个**线程上的 RunPrompt（t_pending_user_message
      // 是 engine.cc 的 thread_local），所以走 Engine::RunPromptWithMessage ——
      // 与自动续跑同一条入口，避免在 endpoints.cc 里够不到那个 thread_local。
      (void)e->RunPromptWithMessage(session, pending_message, prompt_text);
    } else {
      e->RunPrompt(session, prompt_text);
    }
  }).detach();

  Json out(JsonObject{});
  out["requestId"] = Json(args.get_string("requestId"));
  *value = std::move(out);
  return Status();
}

Status Engine::SessionCancel(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  // args 形状按 kRequest 剥壳：{request:{sessionId}}（原版 session/cancel）。
  const Json* req = args.find("request");
  const Json& body = (req != nullptr && req->is_object()) ? *req : args;
  const std::string session_id = body.get_string("sessionId");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId 不能为空");
  }
  // 按 id 查表只取 sessions_ 的结构小锁（sessions_index_mu_，叶子锁）：不能拿 mu_ ——
  // 那会被别的线程持 mu_ 的读盘/广播拖住，而「停止」必须最快。裸遍历 sessions_ 与
  // 并发插入（session/create、子代理）竞争是 UB，所以这里必须取这把小锁。
  // SessionRuntime 对象从不从 sessions_ 摘除，拿到裸指针后在锁外使用是安全的。
  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> index_lock(e->sessions_index_mu_);
    session = e->FindSession(session_id);
  }
  if (session == nullptr) {
    return Status::Error(ErrorCode::kSessionNotFound, "会话不存在：" + session_id);
  }
  // 置位由 RunPrompt 的 is_cancelled 每块读一次（原子读，无锁）：
  // 模型读循环会立刻返回非 ok，本轮以 turn/end{kind:"cancelled"} 收尾。
  session->cancel_requested.store(true);
  // 审批/提问的等待不在读循环里：它们阻塞在 WaterfallBroker 的 condition_variable
  // 上（AskCommandApproval / ask_user_question 的 call_tool 分支），只置取消位唤不醒，
  // 要等满 10 分钟默认超时 —— 用户按停止后仍卡在「正在运行命令」。置位后立刻把本会话
  // 挂起的 waterfall 事件结算为 cancelled：审批 fail-closed 为 kCancelled（绝不放行，
  // 上层叙述成 APPROVAL_CANCELLED），提问以 kForbidden 失败返回，模型线程马上退出等待。
  if (e->waterfall_ != nullptr) {
    (void)e->waterfall_->CancelPendingForAgent(session_id);
  }
  Json out(JsonObject{});
  out["cancelled"] = Json(true);
  *value = std::move(out);
  return Status();
}

Status Engine::SessionModelCatalog(const Json& args, Json* value, void* user) {
  // 兼容别名：形状与 models/catalog 完全一致（同一个实现）。
  // 原版 rc2 已把目录从 session-controller 挪到 settings-controller
  // （api/session-controller/src/types.ts 删掉 ModelCatalog*，
  //  api/settings-controller/src/models.ts:169-172 的 @Remote catalog），
  // 但 bridge/桌面旧客户端仍按 session/modelCatalog 读，所以两条都注册。
  return ModelsCatalog(args, value, user);
}

Status Engine::ModelsCatalog(const Json& args, Json* value, void* user) {
  (void)args;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "models/catalog needs an output slot");
  }
  Engine* e = Eng(user);
  // 目录必须反映**当前设置**（base_url / model），而不是启动时的 config_。
  // 否则设置页改了模型，模型菜单还显示旧值 ——「选模型」就不是热切换了。
  const LlmRuntime llm = e->CurrentLlm();

  // 一个模型条目的完整形状。客户端旧版只读 id/name，所以这两种新老字段
  // 同时给；provider 让「选模型」能把 provider 一起带上（见 selectModel）。
  auto make_entry = [](const std::string& provider_id, const std::string& provider_name,
                       const std::string& id, const std::string& display_name,
                       const Json* capability) -> Json {
    const std::string name = display_name.empty() ? id : display_name;
    Json item(JsonObject{});
    item["id"] = Json(id);
    item["name"] = Json(name);
    item["displayName"] = Json(name);
    item["provider"] = Json(provider_id);
    item["providerName"] = Json(provider_name);
    // 能力字段缺省值 = 最保守的纯文本模型（与设置 schema 的默认一致）。
    std::string cap_name = "none";
    std::int64_t context_window = 128000;
    std::int64_t max_output = 8192;
    JsonArray input_types;
    input_types.push_back(Json(std::string("text")));
    if (capability != nullptr && capability->is_object()) {
      const std::string cap = capability->get_string("reasoning");
      if (ReasoningRank(cap) > 0) cap_name = cap;
      const std::int64_t cw = capability->get_int64("context_window", 0);
      if (cw > 0) context_window = cw;
      const std::int64_t mo = capability->get_int64("max_output", 0);
      if (mo > 0) max_output = mo;
      const Json* types = capability->find("input_types");
      if (types != nullptr && types->is_array() && !types->array().empty()) {
        input_types.clear();
        for (const Json& t : types->array()) {
          if (t.is_string()) input_types.push_back(t);
        }
        if (input_types.empty()) input_types.push_back(Json(std::string("text")));
      }
    }
    item["contextWindow"] = Json(context_window);
    item["maxOutput"] = Json(max_output);
    item["inputTypes"] = Json(std::move(input_types));
    // reasoning 是**能力上限**（这个模型最高支持到哪一档），不是当前选择；
    // 当前选择在顶层 reasoningEffort（来自 ui-chat.reasoning_effort）。
    item["reasoning"] = Json(cap_name);
    return item;
  };

  // 按 (provider, id) 去重。顺序即「设置里 providers 的书写顺序 + 每个
  // provider 内 models 的顺序」——用户看到的菜单顺序与设置页一致。
  std::set<std::pair<std::string, std::string>> seen;
  JsonArray groups;
  JsonArray items;  // 扁平清单：老客户端没有分组概念时也能直接用

  const settings::NamespaceView* models_ns =
      e->settings_ != nullptr ? e->settings_->Find("models") : nullptr;
  if (models_ns != nullptr) {
    const Json* mv = models_ns->has_user ? &models_ns->user : &models_ns->value;
    const Json* providers = mv->find("providers");
    if (providers != nullptr && providers->is_array()) {
      for (const Json& provider : providers->array()) {
        const std::string pid = provider.get_string("id");
        if (pid.empty()) continue;  // 半截配置（用户还没填 id）：整条跳过
        std::string pname = provider.get_string("name");
        if (pname.empty()) pname = pid;
        const Json* list = provider.find("models");
        if (list == nullptr || !list->is_array() || list->array().empty()) continue;

        JsonArray group_models;
        for (const Json& m : list->array()) {
          if (!m.is_object()) continue;
          const std::string id = m.get_string("id");
          if (id.empty()) continue;
          if (!seen.insert({pid, id}).second) continue;
          Json entry = make_entry(pid, pname, id, m.get_string("display_name"), &m);
          group_models.push_back(entry);
          items.push_back(std::move(entry));
        }
        if (group_models.empty()) continue;
        Json group(JsonObject{});
        group["id"] = Json(pid);
        group["name"] = Json(pname);
        group["models"] = Json(std::move(group_models));
        groups.push_back(std::move(group));
      }
    }
  }

  // 兼容：llm.model（以及运行期显式选中的模型）若不在 providers 里，
  // 作为一条「默认」条目补上——否则从旧式单网关配置升级上来的用户
  // 打开菜单会发现当前模型不见了。
  auto already_listed = [&](const std::string& model_id) {
    for (const auto& key : seen) {
      if (key.second == model_id) return true;
    }
    return false;
  };
  auto append_legacy = [&](const std::string& provider_id, const std::string& model_id) {
    if (model_id.empty()) return;
    // 只要 providers 里已经有同名模型就不再补：菜单里同一个模型出现两次
    // 比少一条更糟（用户点哪条都可能选到别的 provider）。
    if (already_listed(model_id)) return;
    if (!seen.insert({provider_id, model_id}).second) return;
    Json entry = make_entry(provider_id, provider_id, model_id, std::string(), nullptr);
    // 旧式 llm 配置没有能力声明，用 llm 里能读到的值补上下文窗口。
    if (e->settings_ != nullptr) {
      const settings::NamespaceView* view = e->settings_->Find("llm");
      if (view != nullptr) {
        const Json* user = view->has_user ? &view->user : nullptr;
        if (user != nullptr) {
          const std::int64_t cw = user->get_int64("context_window", 0);
          if (cw > 0) entry["contextWindow"] = Json(cw);
        }
      }
    }
    // 该条目属于哪个分组：优先用本次生效的 provider（含运行期选择），
    // 再退 default_provider，最后才是编译期默认。
    std::string group_id = llm.provider;
    if (models_ns != nullptr) {
      const Json* mv = models_ns->has_user ? &models_ns->user : &models_ns->value;
      const std::string want = mv->get_string("default_provider");
      if (group_id.empty() && !want.empty()) group_id = want;
    }
    if (group_id.empty()) group_id = e->config_.llm_provider;
    items.push_back(entry);
    for (Json& g : groups) {
      if (g.get_string("id") != group_id) continue;
      JsonArray& arr = g["models"].array();
      arr.push_back(std::move(entry));
      return;
    }
    Json group(JsonObject{});
    group["id"] = Json(group_id);
    group["name"] = Json(group_id);
    JsonArray arr;
    arr.push_back(std::move(entry));
    group["models"] = Json(std::move(arr));
    groups.push_back(std::move(group));
  };
  // 先拷出来再补目录：append_legacy 里要读 settings（有自己的锁），
  // 不该在持 model_mu_ 的情况下进去——两把锁的嵌套顺序要尽量少。
  std::string selected;
  {
    std::lock_guard<std::mutex> lock(e->model_mu_);
    selected = e->selected_model_;
  }
  append_legacy("default", llm.model);
  append_legacy("default", selected);

  const std::string current = selected.empty() ? llm.model : selected;
  // 当前选中项所属 provider：客户端 selectModel 要把 provider 一起带上。
  // 先用本次生效的 provider（运行期选择也算），再按模型条目反查
  // （反查命中就以条目为准，因为它才是这个模型真正挂在哪家），最后才是编译期默认。
  std::string current_provider =
      llm.provider.empty() ? e->config_.llm_provider : llm.provider;
  for (const Json& it : items) {
    if (it.get_string("id") == current) {
      current_provider = it.get_string("provider");
      break;
    }
  }
  Json def(JsonObject{});
  def["provider"] = Json(current_provider);
  def["model"] = Json(current);
  def["reasoningEffort"] = Json(llm.reasoning_effort);
  Json out(JsonObject{});
  out["groups"] = Json(std::move(groups));
  out["items"] = Json(std::move(items));
  out["default"] = std::move(def);
  // 当前生效的思考等级（已按模型能力上限裁剪），客户端据此显示 chip 文案。
  out["reasoningEffort"] = Json(llm.reasoning_effort);
  // ---- rc2 对齐的全局目录字段（api/settings-controller/src/types.ts:31-90）----
  // 下面这些键是本内核在 rc2 基础上**叠加**的：groups/items/default/reasoningEffort
  // 以上是既有形状（旧客户端与 Flutter 都在用），新键只在能如实填出时才出现，
  // 不为凑形状去造数据（见本函数各段的注释）。
  //
  // 1) 模型名与 reasoning efforts（ModelCatalogModel.name / .reasoning）：
  {
    // rc2 的模型项带 name（缺省同 id）与可选 reasoning{efforts[], defaultEffort}。
    // 本内核的模型能力声明只有单个上限档（models[*].reasoning = none/low/medium/high），
    // 不是一个档位表：reasoningEffort 是**当前生效值**而非 provider 声明的
    // 档位清单。因此这里把 reasoning 如实报成 {capabilities:[...]}，
    // 不冒充 rc2 的 efforts 数组（那需要 provider 声明档位，本内核没有这份数据）。
    for (Json& it : items) {
      const std::string cap = it.get_string("reasoning");
      const int rank = ReasoningRank(cap);
      JsonArray caps;
      // 模型配了 reasoning_levels（可选集合）时，capabilities **就是那个集合本身**
      // （不再无条件塞 none —— "none" 是用户可点亮的一档，配了才有；
      //  客户端 reasoningChoices 直接把这份集合当 chips 用）。
      // 没配则沿用旧语义 none..上限。
      const Json* levels = it.find("reasoning_levels");
      const bool has_levels = levels != nullptr && levels->is_array() &&
                              !levels->array().empty();
      if (has_levels) {
        // 归一化：只收合法档位（**含 none**），按强弱升序（none 最前），去重。
        // 早先把 none 滤掉，导致用户点「无」后它在 chips 里消失 —— 与设置的存值
        // 语义不一致（存 ["none","high"]、显示的却是 ["high"]）。
        std::vector<std::string> declared;
        for (const Json& one : levels->array()) {
          const std::string name = one.get_string("");
          if (IsReasoningLevel(name)) declared.push_back(name);
        }
        std::stable_sort(declared.begin(), declared.end(),
                         [](const std::string& a, const std::string& b) {
                           return ReasoningRank(a) < ReasoningRank(b);
                         });
        declared.erase(std::unique(declared.begin(), declared.end()), declared.end());
        JsonArray declared_json;
        for (const std::string& name : declared) {
          declared_json.push_back(Json(name));
          caps.push_back(Json(name));
        }
        it["reasoning_levels"] = Json(std::move(declared_json));
      } else {
        caps.push_back(Json(std::string("none")));
        for (int r = 1; r <= rank; ++r) caps.push_back(Json(ReasoningName(r)));
        it["reasoning_levels"] = Json(JsonArray{});
      }
      Json reasoning(JsonObject{});
      reasoning["capabilities"] = Json(std::move(caps));
      it["reasoningDetail"] = std::move(reasoning);
    }
  }
  // 2) 可路由 provider 列表（ModelCatalog.routableProviders）：有至少一个模型的
  //    分组才算「可路由」（rc2 models.ts:73-74 的 filter(models.length > 0)）。
  {
    JsonArray routable;
    for (const Json& g : groups) {
      const std::string id = g.get_string("id");
      if (!id.empty()) routable.push_back(Json(id));
    }
    out["routableProviders"] = Json(std::move(routable));
  }
  // 3) 失败隔离（ModelCatalog.failures）：原版对每个 provider 的 listModels
  //    单独 try/catch，一个 provider 读不到不影响其余分组。本内核的目录直接
  //    从设置读声明，读声明本身不失败；唯一算「读不到」的情形是某个 provider
  //    声明没有任何可用模型（models[] 为空或全无 id），这类 provider 在分组
  //    阶段就被跳过了（见上面的 `if (group_models.empty()) continue;`），
  //    这里如实把它们列为 failures，message 说明原因，不编造网络错误。
  {
    JsonArray failures;
    if (models_ns != nullptr) {
      const Json* mv = models_ns->has_user ? &models_ns->user : &models_ns->value;
      const Json* providers = mv->find("providers");
      if (providers != nullptr && providers->is_array()) {
        for (const Json& provider : providers->array()) {
          const std::string pid = provider.get_string("id");
          if (pid.empty()) continue;
          const Json* list = provider.find("models");
          if (list != nullptr && list->is_array()) {
            bool has_model = false;
            for (const Json& m : list->array()) {
              if (m.is_object() && !m.get_string("id").empty()) {
                has_model = true;
                break;
              }
            }
            if (has_model) continue;
          }
          std::string pname = provider.get_string("name");
          if (pname.empty()) pname = pid;
          Json failure(JsonObject{});
          failure["id"] = Json(pid);
          failure["name"] = Json(pname);
          failure["message"] = Json(std::string("provider 没有可用模型"));
          failures.push_back(std::move(failure));
        }
      }
    }
    out["failures"] = Json(std::move(failures));
  }
  *value = std::move(out);
  return Status();
}

/// 逐 provider 探测「有没有配置任何 API key」（原版 hasProviderApiKey，
/// api/settings-controller/src/models.ts:74-100）。
///
/// 原版遍历 ctx.llm.listConfigurableProviders()，按 settingsPath 取到 profile，
/// 再读 profile.apiKeyEnv 并按凭据服务查 configured。本内核没有 provider 档位
/// 描述表（原版那份声明在 LLM registry 里），等价判据是：
///   * models.providers[*] 里 `api_key` 非空（原版这一档的 apiKeyEnv 最终落到
///     凭据存储；本内核把用户填的 key 存在同一条 provider 记录里），或
///   * 旧式单网关 llm.api_key 非空（本内核的兼容档，engine.cc:2627 同口径）。
/// 两者都没有 ⇒ 没有任何 provider API key。
static bool HasProviderApiKey(const settings::SettingsStore& settings) {
  bool has_key = false;
  {
    const settings::NamespaceView* llm_ns = settings.Find("llm");
    if (llm_ns != nullptr) {
      // api_key 是 secret：value 里已脱敏，只能从 user 层读原始值
      // （与 engine.cc:2626 的注释同一条理由）。
      const Json* user = llm_ns->has_user ? &llm_ns->user : nullptr;
      if (user != nullptr && !user->get_string("api_key").empty()) has_key = true;
    }
  }
  {
    const settings::NamespaceView* models_ns = settings.Find("models");
    if (models_ns != nullptr) {
      const Json* mv = models_ns->has_user ? &models_ns->user : &models_ns->value;
      const Json* providers = mv->find("providers");
      if (providers != nullptr && providers->is_array()) {
        for (const Json& provider : providers->array()) {
          if (provider.get_string("id").empty()) continue;
          if (!provider.get_string("api_key").empty()) has_key = true;
        }
      }
    }
  }
  return has_key;
}


Status Engine::ModelsInitializeDefaultModel(const Json& args, Json* value, void* user) {
  (void)args;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "models/initializeDefaultModel needs an output slot");
  }
  Engine* e = Eng(user);
  // 原版顺序（api/settings-controller/src/models.ts:79-104）：
  //   1. 有任何 provider API key -> 什么都不做（用户已经自己配好了）；
  //   2. 否则取账户 provider（'deepseek-account'）分组里的第一个模型；
  //   3. 分组里没有模型 -> models/provider-models-unavailable；
  //   4. 已保存的默认就指向某个账户模型 -> 保留它（连带它的 reasoning effort）；
  //   5. 否则保存 {provider, model, reasoningEffort?}。
  //
  // 第 1 步失败的原版语义：settings 或 credentials 服务缺失 ->
  // models/provider-credentials-unavailable。本内核的凭据就在 settings 里
  // （见 HasProviderApiKey 的注释），没有独立凭据服务可缺，所以这一支
  // 只在 settings_ 整块不可用（引擎没装配设置层）时命中。
  if (e->settings_ == nullptr) {
    return Status::Error(
        ErrorCode::kGatewayInternal,
        "models/provider-credentials-unavailable: provider credentials are unavailable",
        "{\"subcode\":\"models/provider-credentials-unavailable\"}");
  }
  if (HasProviderApiKey(*e->settings_)) {
    // 已有 API key：原版直接返回（void）；本端回一个说明性的结果，
    // 便于调用方区分「没做任何事」与失败。
    Json out(JsonObject{});
    out["changed"] = Json(false);
    out["reason"] = Json(std::string("provider-api-key-configured"));
    *value = std::move(out);
    return Status();
  }
  const std::string kAccountProvider = "deepseek-account";
  const settings::NamespaceView* models_ns = e->settings_->Find("models");
  const Json* mv =
      models_ns == nullptr
          ? nullptr
          : (models_ns->has_user ? &models_ns->user : &models_ns->value);
  // 账户 provider 分组里的第一个模型（buildModelCatalog 同口径：组内顺序即声明顺序）。
  std::string account_model;
  if (mv != nullptr) {
    const Json* providers = mv->find("providers");
    if (providers != nullptr && providers->is_array()) {
      for (const Json& provider : providers->array()) {
        if (provider.get_string("id") != kAccountProvider) continue;
        const Json* list = provider.find("models");
        if (list != nullptr && list->is_array()) {
          for (const Json& m : list->array()) {
            if (!m.is_object()) continue;
            const std::string id = m.get_string("id");
            if (id.empty()) continue;
            account_model = id;
            break;
          }
        }
        break;
      }
    }
  }
  if (account_model.empty()) {
    // 原版 message：`provider "deepseek-account" has no available models`，
    // details 带 provider。本内核不改 ErrorCode 枚举，把原版 code 放进 message
    // 前缀与 details 的 subcode（见报告「需要主线程后续处理」）。
    return Status::Error(
        ErrorCode::kGatewayInternal,
        "models/provider-models-unavailable: provider \"deepseek-account\" has no available models",
        "{\"subcode\":\"models/provider-models-unavailable\",\"provider\":\"deepseek-account\"}");
  }
  // 已保存的默认就指向账户 provider 的这个模型 -> 保留（原版 :97-98）。
  // 本内核的「已保存默认」= llm.model + models.default_provider，
  // 没有独立的 selection 结构，所以按「provider 与 model 都对上」核。
  const settings::NamespaceView* llm_ns = e->settings_->Find("llm");
  const Json* llm_user =
      (llm_ns != nullptr && llm_ns->has_user) ? &llm_ns->user : nullptr;
  bool keep = false;
  if (llm_user != nullptr && mv != nullptr) {
    const std::string saved_model = llm_user->get_string("model");
    const std::string saved_provider = mv->get_string("default_provider");
    keep = !saved_model.empty() && saved_model == account_model &&
           saved_provider == kAccountProvider;
  }
  if (keep) {
    Json out(JsonObject{});
    out["changed"] = Json(false);
    out["reason"] = Json(std::string("default-already-account-model"));
    *value = std::move(out);
    return Status();
  }
  // 保存默认：与 SessionSelectModel 同一条写回路径（llm.model +
  // models.default_provider），设置页与输入卡看到同一个值，重启后也保持。
  {
    settings::NamespaceView view;
    const Status st = e->settings_->Update(
        "llm", Json(JsonObject{{"model", Json(account_model)}}),
        settings::kAnyRevision, &view);
    if (!st) return st;
  }
  {
    settings::NamespaceView mview;
    const Status mst = e->settings_->Update(
        "models", Json(JsonObject{{"default_provider", Json(kAccountProvider)}}),
        settings::kAnyRevision, &mview);
    if (!mst) return mst;
  }
  (void)e->settings_->Save();
  // 运行期选择同步更新：否则设置页已切换、输入卡还按旧模型发请求（与
  // SessionSelectModel 的既有口径一致）。
  {
    std::lock_guard<std::mutex> lock(e->model_mu_);
    e->selected_model_ = account_model;
    e->selected_provider_ = kAccountProvider;
  }
  Json out(JsonObject{});
  out["changed"] = Json(true);
  Json def(JsonObject{});
  def["provider"] = Json(kAccountProvider);
  def["model"] = Json(account_model);
  out["default"] = std::move(def);
  *value = std::move(out);
  return Status();
}

Status Engine::SessionSelectModel(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  // args 是 {request:{sessionId, selection:{provider, model}}}（原版形状）。
  const std::string session_id = args.get_string("sessionId");
  std::string model;
  std::string provider;
  const Json* selection = args.find("selection");
  if (selection != nullptr) {
    model = selection->get_string("model");
    provider = selection->get_string("provider");
  }
  if (model.empty()) model = args.get_string("model");
  if (provider.empty()) provider = args.get_string("provider");
  if (model.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "selection.model is required");
  }
  if (!session_id.empty()) {
    std::lock_guard<std::mutex> lock(e->mu_);
    if (e->FindSession(session_id) == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
  }
  {
    // 热切换：只记选择，下一次 RunPrompt 立即用新模型。
    // 不重开连接、不重启内核、不动已经跑起来的轮次。
    std::lock_guard<std::mutex> lock(e->model_mu_);
    e->selected_model_ = model;
    // 目录里有多个 provider，选中项自带 provider 时必须一起记住：
    // 只记模型名的话，下一轮还会拿 default_provider 的 base_url/api_key 去
    // 发另一家的模型名，服务端必然 404/400。
    // "default" 是目录为旧式单网关配置补的那一条，等价于「不指定 provider」
    // ——这时必须**清掉**运行期 provider，否则会继续拿上一家网关发请求。
    if (!provider.empty() && provider != "default") {
      e->selected_provider_ = provider;
    } else if (!provider.empty()) {
      e->selected_provider_.clear();
    }
  }
  // 同时写回设置层，让「设置页 → 模型」与「输入卡 → 模型」看到同一个值，
  // 并且重启后仍然保持（settings.json 持久化）。
  if (e->settings_ != nullptr) {
    settings::NamespaceView view;
    const Status st = e->settings_->Update(
        "llm", Json(JsonObject{{"model", Json(model)}}), settings::kAnyRevision, &view);
    if (st.ok()) (void)e->settings_->Save();
    if (!provider.empty() && provider != "default") {
      settings::NamespaceView mview;
      const Status mst = e->settings_->Update(
          "models", Json(JsonObject{{"default_provider", Json(provider)}}),
          settings::kAnyRevision, &mview);
      if (mst.ok()) (void)e->settings_->Save();
    }
  }
  Json out(JsonObject{});
  out["model"] = Json(model);
  if (!provider.empty()) out["provider"] = Json(provider);
  *value = std::move(out);
  return Status();
}

Status Engine::SessionSetReasoning(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  // args 扁平：{effort:"none"|"minimal"|"low"|"medium"|"high"|"xhigh"|"max"}
  // （端点按 kFlat 注册，带 request 包装会被路由层直接拒掉，所以这里只读扁平字段）。
  const std::string effort = args.get_string("effort");
  // 空值不当作 none：静默把用户的档位清成默认值是最难排查的那类行为。
  if (!IsReasoningLevel(effort)) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "effort must be one of none/minimal/low/medium/high/xhigh/max");
  }
  // 写进 ui-chat（与设置页同一个字段），所以设置页看到的就是聊天里选的。
  if (e->settings_ != nullptr) {
    settings::NamespaceView view;
    const Status st = e->settings_->Update(
        "ui-chat", Json(JsonObject{{"reasoning_effort", Json(effort)}}),
        settings::kAnyRevision, &view);
    if (!st.ok()) return st;
    (void)e->settings_->Save();
  }
  // 回**生效值**（已是能力上限裁剪后的结果）而不是请求值：
  // 模型只支持到 low 时，用户点 high 也要看到 chip 上写 low。
  const LlmRuntime llm = e->CurrentLlm();
  Json out(JsonObject{});
  out["effort"] = Json(llm.reasoning_effort);
  out["requested"] = Json(effort);
  out["cap"] = Json(llm.reasoning_cap);
  // 可选集合一并回给客户端（多选 UI 要知道这个模型到底能选哪几档）。
  // **与 catalog 的 reasoning_levels 是同一份数据**：都来自
  // CurrentLlm().reasoning_levels（ReasoningCapForModel 归一化后的结果，
  // 含 "none"、按强弱升序、已去重），客户端两处拿到的集合必然一致。
  {
    JsonArray levels;
    for (const std::string& one : llm.reasoning_levels) levels.push_back(Json(one));
    out["levels"] = Json(std::move(levels));
  }
  *value = std::move(out);
  return Status();
}

// ---------------------------------------------------------------- workspace

Status Engine::WorkspaceCreate(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string path = args.get_string("path");
  // 「新建工作区」允许给一个还不存在的目录：先建出来再注册。
  // 用户从 App 里手输路径时几乎总是想要这个行为。
  if (!path.empty()) {
    std::error_code mk_ec;
    const std::filesystem::path given = std::filesystem::path(path);
    if (given.is_absolute() && !std::filesystem::exists(given, mk_ec)) {
      std::filesystem::create_directories(given, mk_ec);
      if (mk_ec) {
        return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                             "cannot create directory: " + path + " (" + mk_ec.message() + ")");
      }
    }
  }
  WorkspaceView view;
  bool created = false;
  Status st = e->workspaces_->CreateOrGet(path, &view, &created);
  if (!st) return st;
  // 落盘与推送都不需要 mu_：SaveTo 只读写工作区内存表（自带 mutex_），
  // BroadcastWorkspaceUpsert 自己会在锁内收集 sink、锁外发帧。
  // **曾在这里持 mu_ 调用它**：BroadcastWorkspaceUpsert 修成加锁版本后，
  // 这里就成了 std::mutex 的自我重入 —— 不可重入，当场自死锁（实测表现：
  // 建工作区后整个内核卡死，点发送永远转圈、网关零请求）。
  e->workspaces_->SaveTo(
      (std::filesystem::path(e->config_.home_dir) / "workspaces.json").string());
  // 新建后必须推送，否则客户端菜单看不到它（baseline 只在开流时发一次）。
  e->BroadcastWorkspaceUpsert(&view);
  Json out(JsonObject{});
  out["workspace"] = view.ToJson(e->workspaces_->MainDirectory(view.workspace_id));
  out["created"] = Json(created);
  *value = std::move(out);
  return Status();
}

Status Engine::WorkspaceList(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* e = Eng(user);
  JsonArray items;
  for (const auto& ws : e->workspaces_->All()) {
    items.push_back(ws.ToJson(e->workspaces_->MainDirectory(ws.workspace_id)));
  }
  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  *value = std::move(out);
  return Status();
}

// ---------------------------------------------------------------- workspace 0.4

Status Engine::WorkspaceFollow(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspace/follow needs an output slot");
  }
  // 0.4 WorkspaceBaseline：items（WorkspaceView，含必填 defaultEnvironmentId）
  // + environments（每个 item 一条 EnvironmentView，必填）。
  JsonArray items;
  for (const auto& ws : e->workspaces_->All()) {
    items.push_back(ws.ToJson(e->workspaces_->MainDirectory(ws.workspace_id)));
  }
  JsonArray environment_list;
  for (const auto& kv : e->workspaces_->AllEnvironments()) {
    environment_list.push_back(kv.second.ToJson());
  }
  JsonArray archived_list;
  for (const std::string& id : e->workspaces_->ArchivedSessionIds()) archived_list.emplace_back(id);
  JsonArray pinned_list;
  for (const std::string& id : e->workspaces_->PinnedSessionIds()) pinned_list.emplace_back(id);
  JsonObject baseline;
  baseline.emplace_back("items", Json(std::move(items)));
  baseline.emplace_back("environments", Json(std::move(environment_list)));
  // 0.4 rc.1：baseline 也带注册表级两个集合（原版 workspace-controller/src/feed.ts:135）。
  // 置顶数组最近的在前；两者默认空数组，客户端不按「缺失」猜测。
  baseline.emplace_back("archivedSessionIds", Json(std::move(archived_list)));
  baseline.emplace_back("pinnedSessionIds", Json(std::move(pinned_list)));
  Json out(JsonObject{});
  out["baseline"] = Json(std::move(baseline));
  *value = std::move(out);
  return Status();
}

Status Engine::WorkspaceEdit(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspace/edit needs an output slot");
  }
  // 参数壳：本端点是 **kFlat**（endpoints.cc 注册处 ArgsShape::kFlat）。
  //
  // 这里**不要**再写 `args.find("request")` 之类的兼容分支（审计 L1）：Router::Dispatch
  // 对 kFlat 在**进入 handler 之前**就把带 `request`/`_request` 键的请求拒掉了
  // （wire/router.cc:32-40），handler 里那段永远执行不到 —— 只会误导后来的人以为
  // 「两种壳都认」，而客户端真发 `{request:{...}}` 时 100% 失败。
  const std::string workspace_id = args.get_string("workspaceId");
  const std::string title = args.get_string("title");
  if (workspace_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspaceId is required");
  }
  // 改名前的标题：落盘失败时要靠它把内存改回去（见下）。
  const auto before = e->workspaces_->Get(workspace_id);
  dsh::WorkspaceView updated;
  const Status renamed = e->workspaces_->Rename(workspace_id, title, &updated);
  if (!renamed.ok()) return renamed;
  // 落盘失败必须被看见（审计 L6）：早先这里丢弃 SaveTo 的返回值，磁盘满/权限不足时
  // 接口照样回 {workspace} 并广播 upsert，内存与 UI 都显示成功，重启后静默回滚。
  // 现在优先**回滚内存**（改名可逆：把旧标题写回去），失败时内存与磁盘都还是旧值；
  // 回滚本身再失败就只能如实报错并说明「内存已改」——绝不谎报成功。
  const Status saved = e->SaveWorkspaces();
  if (!saved.ok()) {
    if (before.has_value()) {
      const Status restored = e->workspaces_->Rename(workspace_id, before->title, nullptr);
      if (restored.ok()) return saved;
    }
    return Status::Error(saved.code(),
                         saved.message() + " (memory already updated; disk not saved)");
  }
  // 广播与返回都**重新读一次**当前内存值，而不是用 `Rename` 当场返回的那个 `updated`
  // （复审 M3）。
  //
  // 陈旧窗口在哪：`updated` 是 Rename 那一刻的拷贝，之后到 `BroadcastWorkspaceUpsert`
  // 之间隔着一次真实落盘（save_mutex 排队 + 磁盘 IO，毫秒级）。若另一个并发请求在这段
  // 时间里改了同一个工作区（例如同时 updateEnvironment 改了主目录），它的改动会先进
  // 内存、先落盘（save_mutex 先到先得），而本请求随后广播的仍是**旧拷贝** —— 客户端
  // 收到一条陈旧 upsert，offset 到落后状态，直到下一次事件才自愈。
  //
  // 修法（低成本、不需要跨 store 与 Engine 的额外锁）：落盘成功后按 id 重读一次内存，
  // 广播与返回都用「此刻的真实值」。这样即使中间被并发改动，广播出去的是最新状态，
  // 不会把旧值推给客户端。
  //
  // 仍然存在的边界（登记在报告里，不在本次返工范围）：重读到广播之间还有一个极短的
  // 窗口（同进程内微秒级，且广播在锁外）。要做到**零窗口**需要把「读内存 + 发广播」
  // 放进同一把覆盖 workspace store 与 connection_streams_ 的锁里，那会引入
  // WorkspaceStore ↔ Engine::mu_ 的新锁边（本引擎刻意不建立这种嵌套）。权衡后选择
  // 「重读」：把窗口从「整个落盘耗时」压到「一次 getter 到一次帧序列化」。
  const dsh::WorkspaceView broadcast_view =
      e->workspaces_->Get(workspace_id).value_or(updated);
  e->BroadcastWorkspaceUpsert(&broadcast_view);
  Json out(JsonObject{});
  out["workspace"] =
      broadcast_view.ToJson(e->workspaces_->MainDirectory(broadcast_view.workspace_id));
  *value = std::move(out);
  return Status();
}

Status Engine::WorkspaceUpdateEnvironment(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "workspace/updateEnvironment needs an output slot");
  }
  // 参数壳：本端点是 **kFlat**。同理，不要在这里写 `request` 兼容分支：
  // Router 在进 handler 之前就把带包装键的请求拒了（wire/router.cc:32-40），
  // 那段是永远走不到的死代码（审计 L1）。
  const std::string environment_id = args.get_string("environmentId");
  const Json* resources_json = args.find("resources");
  if (environment_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "environmentId is required");
  }
  if (resources_json == nullptr || !resources_json->is_array()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "resources must be an array");
  }
  std::vector<dsh::EnvironmentResource> resources;
  for (const Json& item : resources_json->array()) {
    resources.push_back(dsh::EnvironmentResource{item.get_string("kind"), item.get_string("path")});
  }
  // 改动前的资源：落盘失败时用它们把内存改回去（SetResources 可逆）。
  std::vector<dsh::EnvironmentResource> previous_resources;
  for (const auto& kv : e->workspaces_->AllEnvironments()) {
    if (kv.first == environment_id) previous_resources = kv.second.resources;
  }
  dsh::EnvironmentView updated;
  const Status replaced = e->workspaces_->SetResources(environment_id, resources, &updated);
  if (!replaced.ok()) return replaced;
  // 落盘失败必须被看见（审计 L6）：早先这里丢弃返回值，接口照样回 {environment} 并
  // 广播 environment 增量，客户端显示已保存，重启后静默回滚。现在优先回滚内存。
  const Status saved = e->SaveWorkspaces();
  if (!saved.ok()) {
    const Status restored =
        e->workspaces_->SetResources(environment_id, previous_resources, nullptr);
    if (restored.ok()) return saved;
    return Status::Error(saved.code(),
                         saved.message() + " (memory already updated; disk not saved)");
  }
  // 增量 environment（WorkspaceFollowIncrement.environment）：客户端按
  // environmentId 覆盖本地那份 EnvironmentView。
  {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("environment"));
    increment["environment"] = updated.ToJson();
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  Json out(JsonObject{});
  out["environment"] = updated.ToJson();
  *value = std::move(out);
  return Status();
}

Status Engine::WorkspaceDelete(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspace/delete needs an output slot");
  }
  // 参数壳：本端点是 **kFlat**，请求形如 {workspaceId}。
  // 不要写 `request` 兼容分支：Router 对 kFlat 在进 handler 前就拒掉包装键
  // （wire/router.cc:32-40），那种分支永远走不到（审计 L1）。
  const std::string workspace_id = args.get_string("workspaceId");
  if (workspace_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspaceId is required");
  }
  // 事务式删除（复审 M2）：先取登记快照，再删，落盘失败就把内存恢复回去。
  //
  // 早先这里是「Remove -> SaveTo -> 失败直接 return」：内存已经删了、磁盘没删，
  // 于是本次进程里工作区消失、重启后又回来（半状态）。现在要么两边都删、要么两边都留。
  //
  // 为什么先快照再删（而不是删了再想办法）：`Remove` 会把工作区连同默认环境一起丢弃，
  // 事后没有别的地方能重建它的 created_at / session_ids 顺序 / 环境资源列表。
  dsh::WorkspaceView snapshot_workspace;
  dsh::EnvironmentView snapshot_environment;
  std::size_t snapshot_index = 0;
  const Status snapshotted = e->workspaces_->SnapshotForRestore(
      workspace_id, &snapshot_workspace, &snapshot_environment, &snapshot_index);
  if (!snapshotted.ok()) return snapshotted;  // 未知 id -> workspace/not-found
  // 只删注册与环境；目录/会话/日志一律不动（原版 delete）。
  std::string removed_environment_id;
  const Status removed = e->workspaces_->Remove(workspace_id, &removed_environment_id);
  if (!removed.ok()) return removed;
  // 落盘（删除必须持久化，否则重启后工作区又回来）。
  const Status saved = e->SaveWorkspaces();
  if (!saved.ok()) {
    // 回滚内存：内存与磁盘都回到「没删过」的状态，再如实报错。
    const Status restored = e->workspaces_->RestoreDeleted(
        snapshot_workspace, snapshot_environment, snapshot_index);
    if (restored.ok()) return saved;
    // 回滚都失败：只能如实说明两边不一致，绝不谎报成功。
    return Status::Error(saved.code(),
                         saved.message() + " (workspace removed in memory but disk save failed,"
                         " and rollback also failed: " + restored.message() + ")");
  }
  // follow 增量：先推 workspace 的 remove，再推 environmentRemoved
  // （客户端按 defaultEnvironmentId 关联，顺序与 upsert 通路的「先主体后附属」一致）。
  {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("remove"));
    increment["workspaceId"] = Json(workspace_id);
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  if (!removed_environment_id.empty()) {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("environmentRemoved"));
    increment["environmentId"] = Json(removed_environment_id);
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  Json out(JsonObject{});
  out["deleted"] = Json(true);
  *value = std::move(out);
  return Status();
}

// ------------------------------------ 0.4 rc.1 workspace 置顶 / 归档

namespace {

/// 取 `{sessionId}`（扁平壳）。
///
/// pin/unpin/archive/unarchive 四个端点共用这一份，壳的口径只改这里就不会分叉。
/// 它们全部注册为 **kFlat**，所以这里**不认** `{request:{sessionId}}`：Router 对 kFlat
/// 在进 handler 之前就把包装键拒了（wire/router.cc:32-40），写了也是永远走不到的死分支
/// （审计 L1 要清理的就是这类）。
std::string SessionIdArg(const Json& args) { return args.get_string("sessionId"); }

/// 把置顶集合写成端点返回值 {pinnedSessionIds:[...]}（最近的在前，原版 WorkspacePinValue）。
void FillPinValue(const std::vector<std::string>& pinned, Json* value) {
  JsonArray ids;
  ids.reserve(pinned.size());
  for (const std::string& id : pinned) ids.emplace_back(id);
  Json out(JsonObject{});
  out["pinnedSessionIds"] = Json(std::move(ids));
  *value = std::move(out);
}

}  // namespace

/// 把工作区注册表落盘到 `<home>/workspaces.json`（端点层唯一的落盘入口）。
///
/// 审计 L6 之后就靠这一处拼路径：早先每个 handler 各自写一遍表达式，其中 edit /
/// updateEnvironment 还把返回值直接丢掉，落盘失败被静默吞掉。集中成一个方法后，
/// 「必须检查返回值」在调用点一眼可见。
///
/// **必须是成员方法**：这里读的是 `workspaces_` 与 `config_.home_dir`（Engine 的私有
/// 成员），自由函数无权访问。早先它是本文件里一个自由函数，MSVC 放过了，Android/arm64
/// 的 clang 直接报 `'workspaces_' is a private member of 'dsh::Engine'`（见
/// `apk_build_l1l11.log`）。
/// @returns SaveTo 的错误（kIo），调用方**不得忽略**。
Status Engine::SaveWorkspaces() {
  if (workspaces_ == nullptr) return Status();
  return workspaces_->SaveTo(
      (std::filesystem::path(config_.home_dir) / "workspaces.json").string());
}

/// 把「会话自己的归档事件」同步到注册表级归档集合（原版的同一件 durable 写入）。
///
/// 为什么需要这一步：`session/archive` / `session/unarchive` 写的是**会话事件流**
/// （折叠器据此决定列表显隐），而 `workspace/follow` 的 baseline 与 `pinned`/`archived`
/// 增量读的是 **WorkspaceStore 的注册表集合**。两份存储必须一起动：
///   * 只写事件流 -> baseline.archivedSessionIds 恒空；
///   * 置顶过的会话被归档后仍留在 pinned -> 客户端把它钉在最前。
///
/// **锁纪律（本函数的核心约束）**：调用方**不得**持 `Engine::mu_`。这里会进
/// `WorkspaceStore::mutex_` 并落盘，与 `Engine::mu_` 之间绝不留嵌套边 —— 本引擎所有
/// workspace 端点也都在 mu_ 之外调 store，口径一致。
///
/// 归档清置顶是**一次**写入（store 的 ArchiveSession 内部同时改两个集合），不是两次。
/// @param archived true=归档（清置顶），false=取消归档（不恢复置顶）。
/// @returns store 或落盘失败时的错误；成功时已向 workspace/follow 推增量。
Status Engine::SyncWorkspaceArchiveRegistry(const std::string& session_id, bool archived) {
  if (workspaces_ == nullptr || session_id.empty()) return Status();
  const std::vector<std::string> pinned_before = workspaces_->PinnedSessionIds();
  const std::vector<std::string> archived_before = workspaces_->ArchivedSessionIds();
  const Status changed = archived ? workspaces_->ArchiveSession(session_id)
                                : workspaces_->UnarchiveSession(session_id);
  if (!changed.ok()) return changed;
  const std::vector<std::string> pinned_after = workspaces_->PinnedSessionIds();
  const std::vector<std::string> archived_after = workspaces_->ArchivedSessionIds();
  // 集合没变（已归档再归档 / 未归档再取消）：不落盘、不推送，与 feed「与上次不同才发」同口径。
  if (pinned_after == pinned_before && archived_after == archived_before) return Status();
  const Status saved = workspaces_->SaveTo(
      (std::filesystem::path(config_.home_dir) / "workspaces.json").string());
  if (!saved.ok()) return saved;
  if (archived_after != archived_before) {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("archived"));
    JsonArray ids;
    for (const std::string& id : archived_after) ids.emplace_back(id);
    increment["archivedSessionIds"] = Json(std::move(ids));
    BroadcastWorkspaceValue(std::move(increment));
  }
  if (pinned_after != pinned_before) {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("pinned"));
    JsonArray ids;
    for (const std::string& id : pinned_after) ids.emplace_back(id);
    increment["pinnedSessionIds"] = Json(std::move(ids));
    BroadcastWorkspaceValue(std::move(increment));
  }
  return Status();
}

/// 会话是否存在（活跃运行期缓存**或**会话持久化里）。
///
/// 锁序纪律与 `SessionOriginUnlisted`（本文件 :700-716）完全一致：
///   * 热路径在**本函数内部**持 mu_ 查 `sessions_`，调用方不再负责加锁；
///   * 冷路径**释放锁之后**才 `ReadHeader` 读盘 —— 读盘会进 SessionStore 自己的锁，
///     `SessionStore::mu_` 与 `Engine::mu_` 绝不嵌套（否则 session/list 那次自死锁重演）。
/// 原版 `archiveSession`/`pinSession` 的注释都写明「live sessions and session persistence」：
/// 归档/置顶认的是**持久化里的会话**，不是「当前挂在内存里的」那一个。
bool Engine::SessionExistsForRegistry(const std::string& session_id) {
  if (session_id.empty()) return false;
  {
    const std::lock_guard<std::mutex> lock(mu_);
    if (sessions_.find(session_id) != sessions_.end()) return true;
  }
  // 到这里 mu_ 已释放：下面的读盘安全。
  if (store_ == nullptr) return false;
  SessionHeader header;
  bool has_header = false;
  const Status st = store_->ReadHeader(session_id, &header, &has_header);
  // 日志不存在 -> kSessionNotFound（没有 header 的旧日志也算存在，见 ReadHeader 约定）。
  return st.ok();
}

Status Engine::WorkspacePinSession(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspace/pinSession needs an output slot");
  }
  const std::string session_id = SessionIdArg(args);
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  // 原版 pinSession(index.ts:694-711)：先认会话存在（:703-706 -> WorkspaceUnknownSessionError），
  // 再进 store 的「已归档则拒绝」。存在性探测放在 store 之外，因为它要读盘、
  // 而 store 的方法只持自己的短锁；顺序必须是「先存在性、后归档判断」，
  // 否则一个不存在的 id 会先被归档集合拒成 bad-request（与原版码不符）。
  if (!e->SessionExistsForRegistry(session_id)) {
    return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
  }
  std::vector<std::string> pinned;
  const Status pin = e->workspaces_->PinSession(session_id, &pinned);
  if (!pin.ok()) return pin;  // 已归档 -> kWorkspaceArchivedSessionPin（wire: gateway/bad-request）
  const Status saved = e->workspaces_->SaveTo(
      (std::filesystem::path(e->config_.home_dir) / "workspaces.json").string());
  if (!saved.ok()) return saved;
  // feed.ts:180-183：集合变化推 {type:'pinned', pinnedSessionIds}。
  {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("pinned"));
    JsonArray ids;
    for (const std::string& id : pinned) ids.emplace_back(id);
    increment["pinnedSessionIds"] = Json(std::move(ids));
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  FillPinValue(pinned, value);
  return Status();
}

Status Engine::WorkspaceUnpinSession(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "workspace/unpinSession needs an output slot");
  }
  const std::string session_id = SessionIdArg(args);
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  // 原版 unpinSession(index.ts:721-732)：**不做**存在性探测，也不把「本来没置顶」当错误
  // （:726 —— 与并发归档的竞态输了也不算失败）。所以这里一路成功。
  std::vector<std::string> pinned;
  const Status unpin = e->workspaces_->UnpinSession(session_id, &pinned);
  if (!unpin.ok()) return unpin;
  const Status saved = e->workspaces_->SaveTo(
      (std::filesystem::path(e->config_.home_dir) / "workspaces.json").string());
  if (!saved.ok()) return saved;
  {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("pinned"));
    JsonArray ids;
    for (const std::string& id : pinned) ids.emplace_back(id);
    increment["pinnedSessionIds"] = Json(std::move(ids));
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  FillPinValue(pinned, value);
  return Status();
}

Status Engine::WorkspaceArchiveSession(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "workspace/archiveSession needs an output slot");
  }
  const std::string session_id = SessionIdArg(args);
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  const std::vector<std::string> before = e->workspaces_->PinnedSessionIds();
  const std::vector<std::string> archived_before = e->workspaces_->ArchivedSessionIds();
  bool already_archived = false;
  for (const std::string& id : archived_before) {
    if (id == session_id) { already_archived = true; break; }
  }
  // 原版 archiveSession(index.ts:589-612)：**已归档则直接返回，不写、不探测**（:593）。
  // 因此存在性探测只在「真的要入档」之前做 —— 顺序与原版逐条对齐。
  if (!already_archived && !e->SessionExistsForRegistry(session_id)) {
    return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
  }
  // 有意偏离（必须写在这里，免得后来者当成漏实现）：
  //   原版在没有 `stopActivity` 时先问 `workspace/session-activity` 瀑布，有活动就抛
  //   WorkspaceActiveSessionError -> RemoteError('workspace/session-active')，并在请求里带
  //   `stopActivity:true` 时先让 `workspace/session-stop` 提供者停掉工作。
  //   本内核**没有** activity 瀑布，也没有可停的 provider 集合（Engine 里没有会话活动
  //   订阅表），所以这一支不实现：archiveSession 一律当作「直接入档」。
  //   后果：带 stopActivity 的请求也能成功，但**不会**真的去停该会话正在跑的工作；
  //   客户端若依赖 session-active 来先停后归档，会看到归档直接成功。
  //   这一支若要补齐，前提是先在引擎里长出活动/停止两级提供者，属于另一件事。
  const Status archived = e->workspaces_->ArchiveSession(session_id);
  if (!archived.ok()) return archived;
  const Status saved = e->workspaces_->SaveTo(
      (std::filesystem::path(e->config_.home_dir) / "workspaces.json").string());
  if (!saved.ok()) return saved;
  // 增量：先推 archived（集合新增），再推 pinned（归档清掉置顶时集合变了，feed.ts:180-183
  // 只在「与上次不同」时发；这里同一次写入里两个集合可能同时变，所以两条都按实际变化发）。
  if (!already_archived) {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("archived"));
    JsonArray ids;
    for (const std::string& id : e->workspaces_->ArchivedSessionIds()) ids.emplace_back(id);
    increment["archivedSessionIds"] = Json(std::move(ids));
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  const std::vector<std::string> pinned_after = e->workspaces_->PinnedSessionIds();
  if (pinned_after != before) {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("pinned"));
    JsonArray ids;
    for (const std::string& id : pinned_after) ids.emplace_back(id);
    increment["pinnedSessionIds"] = Json(std::move(ids));
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  Json out(JsonObject{});
  JsonArray ids;
  for (const std::string& id : e->workspaces_->ArchivedSessionIds()) ids.emplace_back(id);
  out["archivedSessionIds"] = Json(std::move(ids));
  *value = std::move(out);
  return Status();
}

Status Engine::WorkspaceUnarchiveSession(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "workspace/unarchiveSession needs an output slot");
  }
  const std::string session_id = SessionIdArg(args);
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  // 原版 unarchiveSession(index.ts:664-676)：不在集合里直接返回；**不做存在性探测**
  // （README:150 —— 从集合里删 id 不可能引入未知 id）；**不恢复置顶**（:671-674 只动
  // archived 集合；置顶早在归档那一刻就被清掉了）。
  const std::vector<std::string> before = e->workspaces_->ArchivedSessionIds();
  const Status un = e->workspaces_->UnarchiveSession(session_id);
  if (!un.ok()) return un;
  const std::vector<std::string> after = e->workspaces_->ArchivedSessionIds();
  if (after == before) {
    // 幂等：没变化就不落盘、不推送（省一次写盘，也与 feed「与上次不同才发」同口径）。
    Json out(JsonObject{});
    JsonArray ids;
    for (const std::string& id : after) ids.emplace_back(id);
    out["archivedSessionIds"] = Json(std::move(ids));
    *value = std::move(out);
    return Status();
  }
  const Status saved = e->workspaces_->SaveTo(
      (std::filesystem::path(e->config_.home_dir) / "workspaces.json").string());
  if (!saved.ok()) return saved;
  {
    Json increment(JsonObject{});
    increment["type"] = Json(std::string("archived"));
    JsonArray ids;
    for (const std::string& id : after) ids.emplace_back(id);
    increment["archivedSessionIds"] = Json(std::move(ids));
    e->BroadcastWorkspaceValue(std::move(increment));
  }
  Json out(JsonObject{});
  JsonArray ids;
  for (const std::string& id : after) ids.emplace_back(id);
  out["archivedSessionIds"] = Json(std::move(ids));
  *value = std::move(out);
  return Status();
}

Status Engine::WorkspaceCheckResources(const Json& args, Json* value, void* user) {
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "workspace/checkResources needs an output slot");
  }
  // 参数壳 kFlat：请求形如 {resources:[...]}。不写 `request` 兼容分支（理由同上，审计 L1）。
  const Json* resources_json = args.find("resources");
  if (resources_json == nullptr || !resources_json->is_array()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "resources must be an array");
  }
  JsonArray unavailable;
  for (const Json& item : resources_json->array()) {
    const std::string kind = item.get_string("kind");
    const std::string path = item.get_string("path");
    std::error_code ec;
    const bool available = kind == "dir" && !path.empty() &&
                           std::filesystem::is_directory(std::filesystem::path(path), ec) && !ec;
    if (!available) {
      Json entry(JsonObject{});
      entry["kind"] = Json(kind);
      entry["path"] = Json(path);
      unavailable.push_back(std::move(entry));
    }
  }
  Json out(JsonObject{});
  out["unavailable"] = Json(std::move(unavailable));
  *value = std::move(out);
  return Status();
}

Status Engine::DirectoryList(const Json& args, Json* value, void* user) {
  (void)user;
  namespace fs = std::filesystem;
  fs::path dir = args.get_string("path");
  std::error_code ec;
  if (dir.empty()) {
    const char* home = std::getenv("USERPROFILE");
    if (home == nullptr) home = std::getenv("HOME");
    dir = home != nullptr ? fs::path(home) : fs::current_path(ec);
  }
  dir = fs::weakly_canonical(dir, ec);
  if (ec || !fs::is_directory(dir, ec)) {
    return Status::Error(ErrorCode::kNotFound, "not a directory: " + dir.string());
  }
  JsonArray entries;
  for (const auto& de : fs::directory_iterator(dir, ec)) {
    const std::string name = Utf8(de.path().filename());
    const bool hidden = !name.empty() && name[0] == '.';
    Json item(JsonObject{});
    item["name"] = Json(name);
    item["path"] = Json(Utf8(de.path()));
    item["kind"] = Json(std::string(de.is_directory(ec) ? "directory" : "file"));
    item["hidden"] = Json(hidden);
    entries.push_back(std::move(item));
  }
  // 面包屑：根到当前目录的每一级。
  JsonArray crumbs;
  {
    std::vector<std::string> chain;
    fs::path cur = dir;
    for (;;) {
      const fs::path parent = cur.parent_path();
      chain.push_back(parent == cur ? Utf8(cur) : Utf8(cur.filename()));
      if (parent == cur) break;
      cur = parent;
    }
    for (auto it = chain.rbegin(); it != chain.rend(); ++it) {
      crumbs.push_back(Json(*it));
    }
  }
  Json out(JsonObject{});
  out["path"] = Json(Utf8(dir));
  out["crumbs"] = Json(std::move(crumbs));
  out["entries"] = Json(std::move(entries));
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------------------ events

Status Engine::EventsResult(const Json& args, Json* value, void* user) {
  (void)value;
  Engine* e = Eng(user);
  // 不能持 mu_ 调 Deliver：它内部要拿 broker 自己的锁并唤醒等待者，
  // 而等待者在锁外继续跑模型——持 mu_ 会让整条链路互等。
  return e->waterfall_->Deliver(args);
}

// ---------------------------------------------------------- userQuestions/answer
//
// 端点定义、返回值语义、答复消息形状与全部原版 file:line 见
// src/questions/include/dsh/questions/question_answer.h 顶部注释。
//
// args **扁平**（没有 request/_request 包装），键集合恰为 {agentId, callId, answer}：
//   * 描述符里 agent 的 wire 名是 "agentId"（typert.host.js:57-75），
//     source=lookup（Host 侧按 SessionId 解析成 Agent 对象）；
//   * callId / answer 是普通 json 参数；
//   * api-gateway 的 assertExactArguments（dsh-api-gateway/src/index.ts:1630-1656）
//     对这三个 wire 名做 exactKeys 校验 —— 多一层包装就是 gateway/arguments-invalid，
//     这也是为什么本端点必须注册成 ArgsShape::kFlat。
//
// 返回值是**布尔**（描述符 result jsonSchema = {"type":"boolean"}）：
//   * true  —— 该 continued 提问仍可作答，答复已被受理（原版 index.ts:210）；
//   * false —— 该 callId 不是一条仍可作答的 continued 提问（原版 index.ts:173）。
//     **不是错误**：客户端把「提问早就结算了」与「协议坏了」区分开全靠这个布尔。
Status questions::UserQuestionsAnswerRpc(const Json& args, Json* value, void* user) {
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "value must not be null");
  }
  if (!args.is_object()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "args must be an object");
  }
  // 字段集合封闭：与 gateway 的 exactKeys 同口径，错误信息比 gateway 那句更直白。
  for (const auto& kv : args.object()) {
    if (kv.first != "agentId" && kv.first != "callId" && kv.first != "answer") {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "unexpected \"" + kv.first + "\" in userQuestions/answer args");
    }
  }
  const std::string agent_id = args.get_string("agentId");
  const std::string call_id = args.get_string("callId");
  const Json* answer = args.find("answer");
  if (agent_id.empty() || call_id.empty() || answer == nullptr) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "userQuestions/answer requires agentId, callId and answer");
  }

  auto& hub = questions::QuestionStateHub::Instance();
  // 先看这条提问是否还「可作答」。原版用投影算 continued()（index.ts:152-154），
  // 本内核用产生 pending 结果时登记的那张表（见 question_answer.h 顶部 §3）。
  questions::ContinuedQuestion continued;
  if (!hub.Lookup(agent_id, call_id, &continued) || continued.replied) {
    // 两种情形都返回 false：
    //   * 表里没有 —— 这条 call 从来没超时过（前台就答掉了），或进程重启后没重建；
    //   * 表里有但已受理过答复 —— 原版这个分支抛 REPLY_QUEUED（index.ts:177-179）。
    // 第二个情形原版是**异常**；这里选 false 而不是伪造一个错误码：原版的
    // 'REPLY_QUEUED' 不在 gateway 的基础设施错误码表里（remote-error-codes.ts:16-38），
    // 透传出去客户端也无法判别；而 Flutter 的 answerQuestions（client.dart:926-932）
    // 把任何失败都当错误文本上屏，两者对用户的可观察结果一致。该取舍在报告里单列。
    *value = Json(false);
    return Status();
  }

  Json normalized;
  const Status checked =
      questions::NormalizeAnswerBatch(*answer, continued.questions, &normalized);
  if (!checked.ok()) {
    // 原版同一位置抛 UserQuestionError('BAD_ANSWER')（index.ts:183-190）。
    // 校验失败不占坑、不动表项：用户改完可以重试。
    return checked;
  }

  // CAS 占坑：从这一刻起这条提问视为「已有答复在途」，并发/重复的第二次作答
  // 走到上面的 replied 分支返回 false。
  questions::ContinuedQuestion claimed;
  if (!hub.ClaimReply(agent_id, call_id, &claimed)) {
    *value = Json(false);
    return Status();
  }

  const Json message =
      questions::BuildReplyMessage(call_id, claimed.questions, normalized);
  const std::string text = questions::ReplyText(call_id, claimed.questions, normalized);
  const Status steered = questions::DispatchReply(agent_id, call_id, message, text);
  if (!steered.ok()) {
    // 投递失败必须回滚占坑，否则这条提问会被一条没送出去的答复永久锁死。
    hub.CancelReply(agent_id, call_id);
    return steered;
  }
  // 答复已进日志/已被 loop 收下 = 这条 call 从 active 挪进 settled
  // （原版 projection.ts:295-300 的 'user/message' 分支）。表项到此摘掉。
  hub.DropAnswered(agent_id, call_id);
  *value = Json(true);
  return Status();
}


// ------------------------------------------------------------------ 插件开关

Status Engine::PluginSetEnabled(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string entry_id = args.get_string("entryId");
  if (entry_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "entryId is required");
  }
  const Json* raw = args.find("enabled");
  if (raw == nullptr || !raw->is_bool()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "enabled must be a boolean");
  }
  const bool enabled = raw->as_bool();
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    e->plugin_enabled_[entry_id] = enabled;
  }
  const Status saved = e->SavePluginState();
  if (!saved.ok()) return saved;
  e->RefreshPluginGate();

  // plugin-manager/changed({reason}) —— 原版在每次 profile/插件/组合包变更落地后发
  // （dsh-plugin-manager/src/index.ts:1397 的 emitChange），载荷是
  // PluginChange{reason: 'plugin'|'bundle'|'install'|'remove'}（types.ts:408-411）。
  // 本内核这一条触发点是「启用/禁用某个插件」，语义对应 reason:'plugin'。
  // 客户端据此重读插件清单（dsh-client-ui-plugin-manager/src/client/index.ts:117）。
  {
    JsonObject change;
    change.emplace_back("reason", Json(std::string("plugin")));
    JsonArray args;
    args.push_back(Json(JsonObject(std::move(change))));
    EmitForwarded("plugin-manager/changed", std::move(args));
  }

  Json out(JsonObject{});
  out["entryId"] = Json(entry_id);
  out["enabled"] = Json(enabled);
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------------ 插件热更新

Status Engine::PluginReload(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* e = Eng(user);
  // 重读 plugins.json（开关 + 元数据覆盖），不重启进程、不断开连接。
  const Status st = e->LoadPluginState();
  if (!st.ok()) return st;
  e->RefreshPluginGate();
  // 同 PluginSetEnabled：插件清单/组合变了就发 plugin-manager/changed。
  // reason 仍取 'plugin' —— 原版的四个值里，只有它表示「条目自身的开关或元数据
  // 变了」；'install'/'remove'/'bundle' 是安装器与组合包路径的语义，本内核的
  // plugin/install 走另一支（那条路径的 install-* 事件本任务未接，见报告）。
  {
    JsonObject change;
    change.emplace_back("reason", Json(std::string("plugin")));
    JsonArray args;
    args.push_back(Json(JsonObject(std::move(change))));
    EmitForwarded("plugin-manager/changed", std::move(args));
  }
  Json out(JsonObject{});
  out["reloaded"] = Json(true);
  *value = std::move(out);
  return Status();
}

Status Engine::PluginSetMeta(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string entry_id = args.get_string("entryId");
  if (entry_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "entryId is required");
  }
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    Engine::PluginMeta& meta = e->plugin_meta_[entry_id];
    const Json* title = args.find("title");
    if (title != nullptr && title->is_string()) meta.title = title->as_string();
    const Json* desc = args.find("description");
    if (desc != nullptr && desc->is_string()) meta.description = desc->as_string();
  }
  const Status saved = e->SavePluginState();
  if (!saved.ok()) return saved;
  // 元数据（标题/描述覆盖）也是插件清单的一部分，改了同样要通知客户端重读。
  {
    JsonObject change;
    change.emplace_back("reason", Json(std::string("plugin")));
    JsonArray args2;
    args2.push_back(Json(JsonObject(std::move(change))));
    EmitForwarded("plugin-manager/changed", std::move(args2));
  }
  Json out(JsonObject{});
  out["entryId"] = Json(entry_id);
  *value = std::move(out);
  return Status();
}

}  // namespace dsh
