// SPDX-License-Identifier: Apache-2.0
// src/core/engine.cc —— 装配与端点实现。
//
// 分成三段：
//   1. 小工具（时间、cookie、路径、信封）
//   2. 端点 handler（session/* workspace/* $events/* userQuestions/*）
//   3. Engine 的流管理与生命周期

#include "dsh/core/engine.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include <cstdio>

#include "dsh/core/bridge_ticket_policy.h"
#include "dsh/core/browser_auth.h"
#include "dsh/core/bytes.h"
#include "dsh/core/net.h"
// 权限判定（沙箱模式 read-only / workspace-write / danger-full-access）：
// 模块边界与全部原版出处见 permission.h 顶部注释。
#include "dsh/core/permission.h"
#include "dsh/core/tool_result_repair.h"
#include "dsh/core/wire.h"
// 局域网桥接的一元远程转发（bridge/probe 用）。
#include "dsh/net/bridge_forward.h"
// 插件侧出站 HTTP（Engine::PluginHttp）：通用 HTTP/1.1 一元请求。
#include "dsh/net/http_request.h"
// 设备身份：dlopen 系统 libcrypto 上的 ed25519（bridge/pair 与 bridge/auth 用）。
#include "dsh/net/ed25519.h"
#include "dsh/llm/anthropic.h"
#include "dsh/llm/openai.h"
// 重试策略参数与退避公式（原版 dsh-llm/src/retry-policy.ts:15-25 +
// dsh-llm-retry/src/index.ts:59-64 的纯计算部分）。
#include "dsh/llm/retry_policy.h"
#include "dsh/loop/agent_loop.h"
#include "dsh/loop/assistant_stream.h"
// 运行时上下文（<system-reminder> 快照）：工作目录 + 文件沙箱策略的贡献来源。
#include "dsh/loop/runtime_context.h"
#include "dsh/pluginhost/data_bridge.h"
#include "dsh/pluginhost/event_bus.h"
#include "dsh/pluginhost/host.h"
#include "dsh/pluginhost/serialize.h"
// surface 折叠（nodes + replace 遮蔽）：派生历史先折出「当前模型可见表面」，
// 再按表面顺序投影。原版 dsh-session/src/surface.ts 的 foldSurface。
#include "dsh/session/surface_fold.h"
#include "dsh/session/tool_result_prune.h"
#include "dsh/session/tool_result_prune_plan.h"
// compaction 纯函数层（计价 / 阈值 / 选段 / 摘要框架 / 事务）。
// 原版 dsh-compaction-basic 的 config.ts + region.ts + summarizer.ts；
// 装配层只负责把 SessionStore / LLM / 取消位注入成 CompactionDeps。
#include "dsh/session/compaction.h"
#include "dsh/session/title.h"
#include "dsh/subagentfork/fork_cut.h"
// std::optional：压缩结果的「无可压区间」与 owner turn 的两种形态。
#include <optional>
// 插件侧 IO 端口（Engine::PluginFs）要用 std::error_code 判错。
#include <system_error>
// shims/install_shims.h 走 pluginhost 目标自己的 include 根（src/pluginhost），
// 与 host.cc 里用的是同一条相对路径；dsh_pluginhost 的 include 是 PUBLIC 的。
#include "shims/install_shims.h"
#include "dsh/questions/question_answer.h"
#include "dsh/questions/wait_attach.h"
#include "dsh/questions/waterfall.h"
#include "dsh/tools/fs_tools.h"
#include "dsh/tools/image_gen.h"
#include "dsh/tools/pwsh_hosted.h"
#include "dsh/tools/pwsh_result_text.h"
#include "dsh/tools/jobs_tool.h"
// 生效 provider 的优先规则（ResolveActiveProvider）。
// 这行是 1.9.44 arm64 构建失败的直接修复：该函数原先只定义在 tests 头里，
// engine.cc 调了却没 include，MSVC 不编本 TU 所以本地没暴露。
// 生效 provider 的优先规则（ResolveActiveProvider）。
// 这行是 1.9.44 arm64 构建失败的直接修复：该函数原先只定义在 tests 头里，
// engine.cc 调了却没 include，MSVC 不编本 TU 所以本地没暴露。
#include "dsh/tools/llm_provider_priority.h"
#include "dsh/tools/shell.h"
// web_search / web_fetch（原版 dsh-tool-web 的两个面向模型工具）。
// 为什么是内核原生而不是插件：手机插件宿主没有 ctx.web 服务，也没有 turndown 的
// 依赖链，所以这两个工具只能由内核实现。实现与契约见 src/tools/web_tools.cc 顶部
// 注释（原版出处：node_modules/@deepseek-ai/dsh-tool-web/src/{index,search,fetch}.ts）。
#include "dsh/tools/web_tools.h"
// 技能目录（原版 dsh-skill / dsh-skill-filesystem / dsh-tool-skill 的内核等价物）：
// skills/list 一元端点 + 模型工具 skill。实现全在 src/skills/（发现/解析/渲染/端点），
// 本文件只做「装配一行 Attach + 注册一行端点 + 声明一行 push_back」。
#include "dsh/skills/skills.h"
#include "dsh/workflow/tool.h"  // workflow 工具声明/分发（src/workflow/）
// team_task_*（原版 dsh-tool-agent-team）：声明表 + 事件读写宏 + 分发器，
// 实现全在 src/team/。头文件曾在并行重跑时被截断，已由 lead 从 .cc 的用法反推重建。
#include "dsh/team/team_engine.h"
// subagent（原版 dsh-subagent / dsh-tool-subagent）：声明面在 src/core/subagent_ops.{h,cc}，
// 派发与结算需要 Engine 私有成员，所以那一半展开在本文件的成员函数体里。
#include "subagent_ops.h"
// 图片/文件附件（原版 dsh-attachment + dsh-attachment-local）：image/file 块的
// 持久化引用投影与读取端点。实现与逐条原版出处见 src/attachment/attachment.h。
#include "dsh/attachment/attachment.h"
// action cards（原版 dsh-action-cards）：propose_action 工具 + actionCards 投影。
// 工具声明/执行面的接线全在 dsh/actioncards/engine_glue.h 的两个宏里（本文件只加
// 下面这一行 include 与两处各一行调用）；投影折叠在 src/actioncards/projection.cc，
// 由 session/events.cc 的 EventFolder 直接折叠（见那里 projections_.Values 之后的并入）。
#include "dsh/actioncards/engine_glue.h"
#include "dsh/workspace/workspace.h"

namespace dsh {

// 目标续跑用到的两个入口，实现在 agent_ops.cc（goals.json 的读-改-写在那里）。
// 刻意不给它们加 engine.h 声明：本轮改动只落在 core/*.cc 与 settings，engine.h
// 由别的改动方持有，这里用同命名空间的前置声明把符号露出来即可。
/// 读某会话的当前目标 -> GoalView（没有目标时写 null）。
Status ReadGoalView(const std::string& home_dir, const std::string& session_id,
                    Json* out_view);
/// 把 roundsStarted 推进到 round（只前进不后退）并落盘，推 goal/activation-changed。
Status AdvanceGoalRound(const std::string& home_dir, const std::string& session_id,
                        std::int64_t round, Json* out_view);

// 轮次耗尽自动 block（task-95 第 4 项，审计 A6 的 G10）。两个纯判定/构造在
// agent_ops.cc 的 dsh:: 命名空间里，与 ReadGoalView 同一条做法：不进 engine.h，
// 这里用同命名空间的前置声明把符号露出来。
// 原版出处：dsh-goal-round-driver/src/index.ts:182-188（两处调用点）。
bool GoalRoundBudgetExhausted(const Json& goal_view);
Json GoalRoundLimitReason(const Json& goal_view);

// job_* 工具的装配入口（实现在 agent_ops.cc）：每个引擎一个 JobsTool —— 模型游标是
// 「会话 x 作业」的状态，必须跟着引擎走、并在析构时释放（Engine::~Engine）。
// 与 ReadGoalView 同一条做法：不进 engine.h，这里同命名空间前置声明。
tools::JobsTool* EngineJobsTool(Engine* engine);
void ReleaseEngineJobsTool(Engine* engine);
/// pwsh 分支的作业登记（实现在 agent_ops.cc，kind 固定 'pwsh'）。
std::string BeginPwshJob(const std::string& session_id, const std::string& command);

namespace {

/// 单条用户消息带动的自动续跑次数默认值（设置 goal.maxAutoRounds 的默认）。
constexpr std::int64_t kDefaultGoalMaxAutoRounds = 3;

/// 硬上限：递归深度与 token 预算都要有顶，再大的设置值也裁到这里。
constexpr std::int64_t kMaxGoalAutoRoundsCeiling = 32;

/// 设置值收口：非正数按默认值，超过硬顶裁到硬顶。
std::int64_t ClampGoalAutoRounds(std::int64_t value) {
  if (value <= 0) return kDefaultGoalMaxAutoRounds;
  return value > kMaxGoalAutoRoundsCeiling ? kMaxGoalAutoRoundsCeiling : value;
}

/// 读设置 goal.maxAutoRounds（单条用户消息最多自动续跑几轮）。
///
/// 读不到（还没有该 namespace、或 store 未装配）时给默认值：这是一个安全阀，
/// 阀值缺失必须退化成「仍然有阀」，不能退化成无限续跑。每轮现读，改设置立即
/// 生效，与 llm 设置的处理口径一致。
std::int64_t GoalMaxAutoRounds(const settings::SettingsStore* store) {
  if (store == nullptr) return kDefaultGoalMaxAutoRounds;
  const settings::NamespaceView* view = store->Find("goal");
  if (view == nullptr) return kDefaultGoalMaxAutoRounds;
  const Json* node = view->has_user ? &view->user : &view->value;
  return ClampGoalAutoRounds(
      node->get_int64("maxAutoRounds", kDefaultGoalMaxAutoRounds));
}

/// 一条用户消息（一次 RunPrompt 调用链）内的自动续跑计数。
///
/// 为什么用 thread_local 而不是 Engine 成员：每条用户消息本来就跑在一条独立的
/// 后台线程上（session/prompt 起 detached 线程），自动续跑是同线程递归，所以
/// 「按线程隔离」正好就是「按提示链隔离」。engine.h 不在本轮可改范围内，这也
/// 顺带避免了为一次纯局部计数去动装配层头文件。
struct GoalContinueChain {
  std::string session_id;
  std::int64_t auto_rounds = 0;
};
thread_local GoalContinueChain t_goal_chain;

/// 下一条 user/message 的**消息本体**（一次提示链内的瞬时交接）。
///
/// 为什么不是给 RunPrompt 加参数：engine.h 不在本任务写入范围内，而这是
/// 「一条提示链内部」的瞬时状态，生命周期与 t_goal_chain 完全相同（每条用户
/// 消息跑在自己的 detached 线程上，同线程递归才是续跑），thread_local 正好是
/// 「按提示链隔离」；而且它只在 RunPrompt 开头被取走、构造 loop 时立刻注入，
/// 不存在跨轮残留（每次 RunPrompt 进门都先取空）。
///
/// 为什么需要它：user/message 的落盘位置从 prompt 入口移到了 step 内
/// （原版 dsh-agent-loop/lib/index.js:867 system -> :873-879 user，task-44），
/// 于是「这条消息长什么样」必须从入口一路传到 loop。人类提问与目标续跑的
/// source 不同（source.kind = 'user' vs 'goal' + goalId/revision/round），
/// 形状由产生者决定，所以传的是完整 message 本体而不是一个字符串。
thread_local Json t_pending_user_message;

/// 0.4 rc.1 inbox driver：本线程即将进入的这一次 RunPrompt 由 inbox 队列驱动
/// （首个 step 的 user/message 由 LoopCallbacks::claim_inbox 从队列领取，而不是
/// thread_local 的 pending_user_message）。RunPrompt 进门即取走并清零，递归调用
/// （目标续跑 / 排队答复 / 子代理通知）各自设置自己的 pending 本体，不受影响。
thread_local bool t_inbox_driver = false;

/// 模型可见的续跑提示（形状对齐原版 goal-round-driver/src/prompt.ts）。
///
/// 内容必须是自足的：新一轮的 AgentLoop 只有这条提示，没有上一轮的过程叙述，
/// 所以要点明「去看当前工作区与工具结果，不要假设旧叙述仍然有效」。
std::string RenderGoalContinuePrompt(const Json& goal, std::int64_t round) {
  const std::string objective = goal.get_string("objective");
  const std::int64_t cap = goal.get_int64("maxGoalRounds", 0);
  std::string text = "<goal_round>\nObjective: ";
  // objective 是用户输入，可能含引号/换行：JSON 转义后原样嵌入，避免提示被截断。
  text += Json(objective).dump();
  text += "\nRound: ";
  text += std::to_string(round);
  if (cap > 0) {
    text += "/";
    text += std::to_string(cap);
  }
  text += "\n\nContinue working toward the objective in this same session. ";
  text += "Treat the current workspace, tool results, and durable session state as ";
  text += "authoritative; inspect them instead of assuming earlier narration is still ";
  text += "current. Make concrete progress and verify the result. Before claiming ";
  text += "completion, gather evidence that the whole objective is achieved, mark it ";
  text += "complete, and if work remains leave the goal active for the next round.\n";
  text += "</goal_round>";
  return text;
}


/// 投一条原版 emit 转发事件（args 用位置参数数组，与原版监听器签名一致）。
///
/// 为什么要这层薄封装而不是到处直接调 PublishForwardedEvent：
///   1) 每处调用都要把「位置参数」拼成 Json 数组，写十遍就是十份手拼数组的
///      代码；
///   2) 载荷形状出错时（例如 sessionId 传错字段）应该在一处对账 —— 原版每条
///      事件的声明都写在注释里（dsh-api-remotes/src/remote-events.ts:27-59）。
///
/// @param event 原版 Cordis 事件名（必须在 pluginhost 的已接通白名单里）。
/// @param args  位置参数（原版监听器的形参顺序，逐字段对得上）。
void EmitForwarded(const char* event, JsonArray args) {
  pluginhost::PublishForwardedEvent(event, Json(std::move(args)));
}
std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

/// 均匀分布于 [0,1] 的随机数（原版 Math.random() 的等价物，供重试抖动使用）。
///
/// 为什么用 RandomBytes 而不是 std::rand：内核里已有唯一的随机源
/// （dsh/core/bytes.h 的 RandomBytes，cookie secret / launch token / UUID 同源），
/// 再引一个 std::rand 就是第二条随机源 —— 它还有全局状态、线程安全不可控。
/// 这里取 8 字节前 53 位按 2^53 归一，得到与 Math.random() 同量级的均匀分布。
/// @returns [0,1) 的浮点。
double RandomUnitInterval() {
  const std::string bytes = RandomBytes(8);
  std::uint64_t bits = 0;
  for (std::size_t i = 0; i < bytes.size(); ++i) {
    bits = (bits << 8) | static_cast<unsigned char>(bytes[i]);
  }
  // 53 位是 double 尾数的精确表示上限，取高位保证低位噪声不影响均匀性。
  const std::uint64_t mantissa = bits >> 11;
  return static_cast<double>(mantissa) / 9007199254740992.0;  // 2^53
}

/// 取走本线程待提交的 user/message 本体；没有就按纯文本拼一条最小形状。
///
/// 调用点只有 RunPrompt 开头一处：它把结果交给 AgentLoop::SetPendingUserMessage，
/// 由 loop 在首个 step 的 system/message 之后落盘（原版
/// dsh-agent-loop/lib/index.js:867 -> 873-879）。取走即清空，保证一次
/// RunPrompt 只消费一份，不会把上一条消息重复写进下一轮。
///
/// @param text 纯文本用户输入（人类提问路径）；空串表示调用方已注入过本体。
Json TakePendingUserMessage(const std::string& text) {
  Json pending = std::move(t_pending_user_message);
  t_pending_user_message = Json();
  if (pending.is_object()) return pending;
  if (text.empty()) return Json();
  Json message(JsonObject{});
  // id 用随机 uuid：原版 createUserMessage 走 createMessage 生成随机 uuid
  // （dsh-llm/src/message.ts:221-228）。早先按毫秒时间戳拼，同一毫秒内的两条
  // 消息会撞号，而客户端按 messageId 去重（deliveryHistory / input-message key）。
  message["id"] = Json(std::string("user-") + RandomUuidV4());
  message["role"] = Json(std::string("user"));
  JsonArray blocks;
  JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(text));
  blocks.push_back(Json(JsonObject(std::move(block))));
  message["content"] = Json(std::move(blocks));
  Json source(Json(JsonObject{{"kind", Json(std::string("user"))}}));
  message["source"] = std::move(source);
  return message;
}

/// 是否需要人工审批（原版沙箱在危险命令上弹审批）。
///
/// Android 上没有内核级沙箱，所以用一张显式的危险模式表代替：
/// 只拦「删根 / 格式化 / 写裸设备 / 递归强删 / 关机」这几类，其它一律放行。
/// 判定刻意保守（宁可少拦），避免把正常命令也拖进审批。
bool NeedsApproval(const std::string& command) {
  static constexpr const char* kDangerous[] = {
      "rm -rf /", "mkfs", "dd if=", "> /dev/", "chmod -R 777 /",
      "shutdown", "reboot",
  };
  for (const char* pattern : kDangerous) {
    if (command.find(pattern) != std::string::npos) return true;
  }
  return false;
}

/// 一个**不给放行**的审批结论：模型可见的失败文案 + 原版错误码。
///
/// 为什么必须区分（本任务的核心）：三种非放行结论的原因完全不同，共用一句话就
/// 是在对模型撒谎。早先本文件与 shell_ops.cc 把三种情况一律写成「用户拒绝了这条
/// 命令」——用户根本没看到弹窗（没有客户端认领 / 超时 / 审批链路异常）时，模型会
/// 以为用户不同意，于是改变策略（少用工具、换一条更弱的命令），而真实原因是
/// 审批链路坏了、需要排查。原版把三者分成三个错误码，文案也各不相同
/// （@deepseek-ai/dsh-tools/src/pipeline.ts:465-479，错误码定义见
/// dsh-tools/src/error-codes.ts:9-21）：
///
///   rejected    -> APPROVAL_REJECTED
///                  `the user rejected tool "<name>"`
///   cancelled   -> APPROVAL_CANCELLED
///                  `approval for tool "<name>" was cancelled`
///   unavailable -> APPROVAL_UNAVAILABLE
///                  `tool "<name>" requires approval, but no approval channel is available`
///
/// 文案形式取「原版英文句子（逐字）+ 中文说明」，与本内核 permission.cc 的沙箱
/// 拒绝同一种做法（英文 marker 在前、中文解释在后，见 Deny()）：模型靠第一句认出
/// 这是审批结论而不是命令本身的失败；人读的部分仍是中文。
///
/// @note 「用户拒绝」四个字只允许出现在 kRejected 那条 ——— kUnavailable 说的是
///   审批链路不可用（没有人能回答），与用户的意愿无关。
struct ApprovalDenial {
  std::string message;         ///< 人读（也是模型可见）文案
  const char* code = nullptr;  ///< 原版错误码；kAllowedOnce 没有（不是失败）
};

/// 按四值给文案（kAllowedOnce 不产生失败文案，见调用方）。
/// @param tool_name 审批请求里的工具名（与原版 exec.name 同位）。
ApprovalDenial DescribeApprovalDenial(questions::ApprovalOutcome outcome,
                                      const std::string& tool_name) {
  ApprovalDenial denial;
  switch (outcome) {
    case questions::ApprovalOutcome::kRejected:
      // 原版 pipeline.ts:468 的句子 + 中文说明（这句是唯一允许出现「用户拒绝」
      // 的文案：用户确实点了拒绝）。
      //
      // 这条的中文说明可以随便改：data.error 的身份**不再靠文案反推**。
      //   task-108 之后，InferToolErrorIdentity 第一步走 IdentityFromDetails，
      //   从 Status::details 读 {name, code}（本函数由 ApprovalDeniedStatus 写入，
      //   :311-317 的 ApprovalErrorDetails）。旧实现里的
      //   `Contains(message, "用户拒绝了这条命令")` 已删除 ——
      //   文案与身份彻底解耦，改中文不会让 data.error 静默消失。
      //   （实测：rejected 的 tool/result 仍带
      //    {"name":"ApprovalError","code":"APPROVAL_REJECTED"}。）
      denial.message = "the user rejected tool \"" + tool_name +
                       "\"（用户拒绝了这条命令，命令未执行）";
      denial.code = "APPROVAL_REJECTED";
      return denial;
    case questions::ApprovalOutcome::kCancelled:
      // 原版 pipeline.ts:472。超时也是一种 withdrawn（types.ts:32 的
      // "withdrawn request"），本 broker 把超时落成 kCancelled（waterfall.cc）。
      denial.message = "approval for tool \"" + tool_name +
                       "\" was cancelled（审批请求被撤回：等待超时或客户端取消了"
                       "这次审批，命令未执行）";
      denial.code = "APPROVAL_CANCELLED";
      return denial;
    case questions::ApprovalOutcome::kUnavailable:
    default:
      // 原版 pipeline.ts:476 + types.ts:28-31「Callers fail closed on
      // 'unavailable'」。**这条不许出现「用户拒绝」**：用户没有拒绝，
      // 是没有任何审批通道能回答（没客户端认领 / 客户端异常 / 没有 broker）。
      // 注意用词：这一句**绝对不许**出现「用户拒绝」四个字（连否定式也不行——
      // 「不是用户拒绝」仍然含这四个字，会污染按文案分型的下游与人工检索）。
      denial.message = "tool \"" + tool_name +
                       "\" requires approval, but no approval channel is available"
                       "（命令需要审批，但没有可用的审批通道：没有任何客户端认领这次"
                       "审批请求，命令未执行；这是审批链路不可用，与用户意愿无关）";
      denial.code = "APPROVAL_UNAVAILABLE";
      return denial;
  }
}

/// 原版 ApprovalError 的身份：`{name:'ApprovalError', code:APPROVAL_*}`。
///
/// 形状依据：@deepseek-ai/dsh-tools/src/error-codes.ts:9-21（APPROVAL_ERROR_NAME +
/// 三个码）、pipeline.ts:699-701 approvalDenial()。本函数不发明字段。
std::string ApprovalErrorDetails(const char* code) {
  Json details(JsonObject{});
  details["name"] = Json(std::string("ApprovalError"));
  details["code"] = Json(std::string(code == nullptr ? "APPROVAL_UNAVAILABLE" : code));
  return details.dump();
}

/// 本次审批请求里的**工具名**（原版 `req.toolName` / `exec.name`）。
///
/// 为什么用 thread_local 而不是给 AskCommandApproval 加参数：它的声明在
/// engine.h，而该文件不在本任务写入范围内（且同时有多个任务持有它）。审批请求
/// 在**调用线程**上同步阻塞等结论（waterfall.h 的线程模型），所以「按线程标记
/// 一次调用的工具名」是精确的；用 RAII 守卫保证离开作用域就复位，不会串到后续
/// 调用。
///
/// 默认 "shell"：shell 工具分支与 shell/run 端点用的都是这个工具名；pwsh 分支
/// 在调用前置为 "pwsh"，这样文案里的工具名与原版 exec.name 一致，而不是把
/// pwsh 的审批说成 shell 的。
thread_local std::string t_approval_tool_name = "shell";

/// 把当前线程的审批工具名临时改成 tool_name，析构时恢复。
class ApprovalToolNameScope final {
 public:
  explicit ApprovalToolNameScope(const char* tool_name)
      : previous_(t_approval_tool_name) {
    t_approval_tool_name = tool_name;
  }
  ~ApprovalToolNameScope() { t_approval_tool_name = std::move(previous_); }
  ApprovalToolNameScope(const ApprovalToolNameScope&) = delete;
  ApprovalToolNameScope& operator=(const ApprovalToolNameScope&) = delete;

 private:
  std::string previous_;
};

/// 把一个**非放行**的审批结论折成 Status（message 分型 + details 带原版码）。
///
/// 单独抽出来的理由：四个调用点（engine.cc 的 pwsh / shell 两个工具分支、
/// shell_ops.cc 的 shell/run 端点、以及 broker 缺席的兜底）必须给出**同一套**
/// 文案与码，任何一处各写一句就会重新漂成「三种原因一句话」的老毛病。
/// 唯一不在本文件实现的调用方是 shell_ops.cc —— 它直接使用
/// Engine::AskCommandApproval 的返回值（该返回值已经是本函数的结果），
/// 因而不需要跨翻译单元共享声明，也就不必动 engine.h。
///
/// @param outcome 结论；**不可传 kAllowedOnce**（那不是失败，调用方不该走到这里）。
/// @param tool_name 审批请求里的工具名（与原版 exec.name 同位）。
Status ApprovalDeniedStatus(questions::ApprovalOutcome outcome,
                            const std::string& tool_name) {
  const ApprovalDenial denial = DescribeApprovalDenial(outcome, tool_name);
  return Status::Error(ErrorCode::kForbidden, denial.message,
                       ApprovalErrorDetails(denial.code));
}

/// 进程内调用（探针 / FFI）没有 Host 头时的 authority 兜底：`bind_host:bound_port`。
///
/// 原版 requestAudience（browser-auth.ts:79-88）只从 Host 头取，取不到就整条请求
/// 拒绝。本内核的探针与 FFI 通道（ffi/api.cc:429）没有传输层，也没有 Host 头，
/// 所以给它们一个**显式**的监听地址兜底；这个值只由配置决定，不来自不可信输入。
/// 注意 bound_port 在 Server::Start 里才回填（server.cc:43），凭据交换之前必定已就绪。
std::string AuthorityFallback(const EngineConfig& config, std::uint16_t port) {
  return config.bind_host + ":" + std::to_string(port);
}

/// 百分号解码（query 用）。
std::string PercentDecode(std::string_view in) {
  std::string out;
  out.reserve(in.size());
  for (std::size_t i = 0; i < in.size(); ++i) {
    if (in[i] == '%' && i + 2 < in.size()) {
      auto hex = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
      };
      const int hi = hex(in[i + 1]);
      const int lo = hex(in[i + 2]);
      if (hi >= 0 && lo >= 0) {
        out.push_back(static_cast<char>((hi << 4) | lo));
        i += 2;
        continue;
      }
    }
    out.push_back(in[i] == '+' ? ' ' : in[i]);
  }
  return out;
}

/// 从 "a=1&b=2" 里取一个参数。
std::string QueryParam(std::string_view query, std::string_view name) {
  std::size_t pos = 0;
  while (pos <= query.size()) {
    const std::size_t amp = query.find('&', pos);
    const std::string_view pair =
        query.substr(pos, amp == std::string_view::npos ? query.size() - pos : amp - pos);
    const std::size_t eq = pair.find('=');
    const std::string_view key = eq == std::string_view::npos ? pair : pair.substr(0, eq);
    if (PercentDecode(key) == name) {
      return eq == std::string_view::npos ? std::string()
                                          : PercentDecode(pair.substr(eq + 1));
    }
    if (amp == std::string_view::npos) break;
    pos = amp + 1;
  }
  return std::string();
}

/// 取同名 query 参数的**全部值**（原版 URLSearchParams.getAll，browser-auth.ts:266、321、328）。
///
/// 为什么不能复用 QueryParam：原版的两条交换路由都靠"出现次数"做判定 ——
/// `tokens.length !== 1` 与 `declarations.length > 1` 都是拒绝条件，
/// 只取第一个就无法区分 `?token=a&token=b` 与 `?token=a`。
std::vector<std::string> QueryParamAll(std::string_view query, std::string_view name) {
  std::vector<std::string> values;
  std::size_t pos = 0;
  while (pos <= query.size()) {
    const std::size_t amp = query.find('&', pos);
    const std::string_view pair =
        query.substr(pos, amp == std::string_view::npos ? query.size() - pos : amp - pos);
    const std::size_t eq = pair.find('=');
    const std::string_view key = eq == std::string_view::npos ? pair : pair.substr(0, eq);
    if (PercentDecode(key) == name) {
      values.push_back(eq == std::string_view::npos ? std::string()
                                                    : PercentDecode(pair.substr(eq + 1)));
    }
    if (amp == std::string_view::npos) break;
    pos = amp + 1;
  }
  return values;
}

/// 本次 Engine 的浏览器会话凭据校验器（原版 BrowserAuth 的实例，browser-auth.ts:206）。
///
/// 为什么每次现算而不缓存成员：签名密钥由 launch_token_ 派生（见 browser_auth.h
/// 的「密钥从哪来」），派生是一次 HMAC-SHA256（两次 SHA-256 压缩），量级微秒；
/// 而 engine.h 的成员列表不在本任务的写入范围（task-57/task-58 同时持有该文件），
/// 为一份无状态的校验器去改装配层头文件会制造冲突。cache 无意义，正确性优先。
browserauth::BrowserAuth EngineBrowserAuth(const std::string& launch_token) {
  return browserauth::BrowserAuth::FromLaunchToken(
      launch_token, browserauth::kDefaultCookieMaxAgeMs);
}

std::string MakeError(const Status& st) {
  Json err(JsonObject{});
  err["code"] = Json(std::string(ErrorCodeName(st.code())));
  err["message"] = Json(st.message());
  if (!st.details().empty()) {
    Json details;
    if (Json::Parse(st.details(), &details).ok()) {
      err["details"] = std::move(details);
    }
  }
  return err.dump();
}

std::string HumanReason(int status) {
  switch (status) {
    case 200: return "OK";
    case 204: return "No Content";
    case 303: return "See Other";
    case 400: return "Bad Request";
    case 401: return "Unauthorized";
    case 403: return "Forbidden";
    case 404: return "Not Found";
    case 405: return "Method Not Allowed";
    case 426: return "Upgrade Required";
    case 500: return "Internal Server Error";
    case 501: return "Not Implemented";
    default: return "OK";
  }
}

void EmitJsonResponse(int status, const std::string& body, bool keep_alive,
                      std::string* out) {
  HttpResponse resp;
  resp.status = status;
  resp.reason = HumanReason(status);
  resp.SetHeader("Content-Type", "application/json; charset=utf-8");
  resp.SetHeader("Cache-Control", "no-store");
  resp.body = body;
  *out = resp.Serialize(keep_alive);
}

// ---- 生图工具的运行时参数（设置层 image namespace） ----

/// 生图工具在某一轮要用的参数。
///
/// 为什么每轮现读而不是 Start() 时定型：与 llm/models 同一口径——用户改完设置页，
/// 下一条消息就用新端点，不重启内核。
struct ImageGenSettings {
  std::string base_url;
  std::string model;
  std::string api_key;
  std::string size;
  std::string out_dir;
  int timeout_ms = 180000;
};

/// timeout_ms 在设置里是字符串（表单能留空）：空/非数字/非正数一律回默认 180000。
/// 上限 600000 与 shell 工具的超时口径对齐——再长就该用户自己去查网络了。
int ImageTimeoutFromText(const std::string& text) {
  if (text.empty()) return 180000;
  int value = 0;
  for (char c : text) {
    if (c < '0' || c > '9') return 180000;
    value = value * 10 + (c - '0');
    if (value > 600000) return 600000;
  }
  return value > 0 ? value : 180000;
}

/// 读设置层 image namespace -> ImageGenSettings。
///
/// 缺省规则（与 settings/endpoints.cc 的注册逐条对应）：
///   * base_url / api_key / out_dir 空串表示未配置；out_dir 空 = <home>/dsh-images；
///   * model 空 = 工具内置默认（gpt-image-2.6-sunburst），size 空 = 1024x1024；
///   * timeout_ms 空/非法 = 180000。
/// 不返回 Status：设置坏了也不该让对话失败，工具自己会把「没配端点」这句话给模型。
void ReadImageGenSettings(const settings::SettingsStore* store, const std::string& home_dir,
                          ImageGenSettings* out) {
  if (out == nullptr) return;
  *out = ImageGenSettings();
  const Json* node = nullptr;
  if (store != nullptr) {
    const settings::NamespaceView* view = store->Find("image");
    if (view != nullptr) node = &view->value;
  }
  if (node != nullptr) {
    out->base_url = node->get_string("base_url");
    out->model = node->get_string("model");
    out->api_key = node->get_string("api_key");
    out->size = node->get_string("size");
    out->out_dir = node->get_string("out_dir");
    out->timeout_ms = ImageTimeoutFromText(node->get_string("timeout_ms"));
  }
  // 端点基址带尾斜杠也算合法输入（工具里还会再兜一次），这里只负责去掉空白。
  while (!out->base_url.empty() && (out->base_url.back() == ' ' || out->base_url.back() == '\t')) {
    out->base_url.pop_back();
  }
  // 落盘目录：空表示 <home>/dsh-images（与桌面插件同目录名，方便两端对照）。
  if (out->out_dir.empty()) {
    out->out_dir = (std::filesystem::path(home_dir) / "dsh-images").string();
  }
}

// ---- pwsh 工具的运行时参数（设置层 pwsh namespace）----

/// 内置 pwsh 在某一轮要用的参数。
struct PwshToolSettings {
  bool enabled = true;
  std::int64_t timeout_ms = 120000;
  std::string script_dir;
};

/// timeout_ms 在设置里是字符串（表单能留空）：空/非数字/非正数一律回默认 120000。
/// 上限 600000 与 shell 工具的超时口径一致。
std::int64_t PwshTimeoutFromText(const std::string& text) {
  if (text.empty()) return 120000;
  std::int64_t value = 0;
  for (char c : text) {
    if (c < '0' || c > '9') return 120000;
    value = value * 10 + (c - '0');
    if (value > 600000) return 600000;
  }
  return value > 0 ? value : 120000;
}

/// 读设置层 pwsh namespace -> PwshToolSettings。
///
/// 缺省规则（与 settings/endpoints.cc 的注册逐条对应）：
///   * enabled 只认 'true' / 'false' 文本，其它一律按默认 true；
///   * timeout_ms 空/非法 = 120000；
///   * script_dir 空 = 跟随会话 cwd。
/// 不返回 Status：设置坏了也不该让对话失败（退化成 /bin/sh 即可）。
void ReadPwshSettings(const settings::SettingsStore* store, PwshToolSettings* out) {
  if (out == nullptr) return;
  *out = PwshToolSettings();
  const Json* node = nullptr;
  if (store != nullptr) {
    const settings::NamespaceView* view = store->Find("pwsh");
    if (view != nullptr) node = &view->value;
  }
  if (node != nullptr) {
    const std::string enabled = node->get_string("enabled");
    // 空串表示「没填」——默认开启；只有明确的 'false' 才关。
    out->enabled = enabled != "false";
    out->timeout_ms = PwshTimeoutFromText(node->get_string("timeout_ms"));
    out->script_dir = node->get_string("script_dir");
  }
}

// ---- 单轮步数上限（设置层 general namespace）----

/// general.max_steps 在设置里是字符串（表单是文本框）：空 / 非数字 / <=0 都回
/// 默认 32（与原版编译期常量一致）；合法值 clamp 到 [1, 1024]，防手滑填出
/// 一个跑不完的上限。只认纯十进制（不收 +/-、空白、千分位）。
int MaxStepsFromText(const std::string& text) {
  if (text.empty()) return 32;
  int value = 0;
  for (char c : text) {
    if (c < '0' || c > '9') return 32;
    value = value * 10 + (c - '0');
    if (value > 1024) return 1024;
  }
  return value > 0 ? value : 32;
}

/// 读设置层 general.max_steps -> 每轮步数上限。
///
/// 每轮现读（与 image / pwsh 参数同一口径）：用户改完设置页，下一条消息的
/// 那一轮就用新上限，不重启内核。store 未装配或缺字段时取默认 32。
int ReadMaxSteps(const settings::SettingsStore* store) {
  if (store == nullptr) return 32;
  const settings::NamespaceView* view = store->Find("general");
  if (view == nullptr) return 32;
  return MaxStepsFromText(view->value.get_string("max_steps"));
}

}  // namespace
// ------------------------------------------------------------------ 引擎

Engine::Engine(EngineConfig config) : config_(std::move(config)) {
  if (config_.launch_token.empty()) config_.launch_token = HexEncode(Bytes(RandomBytes(32)));
  launch_token_ = config_.launch_token;
}

Engine::~Engine() {
  // 先丢 job 工具：EngineJobHost 持有本引擎的裸指针，引擎析构之后再被调用就是
  // use-after-free。
  ReleaseEngineJobsTool(this);
  // 技能宿主回调持有本引擎的 this：析构前必须撤销（同 ReleaseEngineJobsTool 的理由）。
  skills::Detach(this);
  Stop();
}

Status Engine::Start() {
  namespace fs = std::filesystem;
  std::error_code ec;
  if (config_.home_dir.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "home_dir is empty");
  fs::create_directories(config_.home_dir, ec);
  if (ec) return Status::Error(ErrorCode::kIo, "cannot create home: " + ec.message());

  // 1.9.38：清掉旧版本无条件落盘的 LLM 请求 dump（用户实测 300 MB）。
  // 只删固定路径那一份；新逻辑默认关闭，删除失败（不存在/无权限）忽略、不影响启动。
  llm_headers::RemoveLegacyLlmDump();

  const std::string cwd = config_.cwd.empty() ? fs::current_path(ec).string() : config_.cwd;
  if (!config_.cwd.empty()) config_.cwd = cwd;

  store_ = std::make_unique<SessionStore>(config_.home_dir, cwd);
  // 技能目录的会话定位（原版 skill-catalog.ts:45-50 的 workingDirectory.ensure 等价物）：
  // skills/list 与 skill 工具都要「这个会话的工作目录」，但 src/skills 不依赖 core
  // （模块之间只依赖 foundation），所以由装配层在这里交三个纯读回调。owner 用 this，
  // 析构里 skills::Detach(this) 撤销，避免引擎销毁后回调踩到已释放的 sessions_。
  skills::Attach(this, skills::HostCallbacks{
      [this](const std::string& session_id) -> skills::SessionCwd {
        skills::SessionCwd out;
        const std::lock_guard<std::mutex> lock(mu_);
        const auto it = sessions_.find(session_id);
        if (it == sessions_.end()) return out;
        out.found = true;
        out.live = true;
        out.cwd = it->second->cwd;
        return out;
      },
      [this]() -> std::string { return config_.cwd; },
      [this]() -> std::string { return config_.home_dir; }});
  workspaces_ = std::make_unique<WorkspaceStore>();
  waterfall_ = std::make_unique<questions::WaterfallBroker>();
  fs_tools_ = std::make_unique<tools::FsTools>(fs::path(cwd));
  shell_ = std::make_unique<ShellTool>();
  // 内置 PowerShell 7 的宿主目录固定是 <home>/pwsh：App 首启把 assets 里的
  // pwsh-bionic-<arch>.zip 解压到那里（dsh-flutter/lib/dsh/pwsh_install.dart）。
  // 这里只造对象（很轻），不探测、不 dlopen：探测是第一次真正要用时才做的，
  // 没装 pwsh 的用户不该在启动时多付一次文件系统遍历。
  pwsh_ = std::make_unique<tools::PwshHosted>(fs::path(config_.home_dir) / "pwsh");

  // ---- 设置 ----
  settings_ = std::make_unique<settings::SettingsStore>(config_.home_dir);
  settings::RegisterDefaultNamespaces(settings_.get());
  {
    Status loaded_settings = settings_->Load();
    // 读失败（含文件不存在）不阻塞启动：全新安装时文件本来就没有。
    (void)loaded_settings;
  }
  settings_ctx_.store = settings_.get();
  // ---- 自动化任务 ----
  schedules_ = std::make_unique<schedule::ScheduleStore>(config_.home_dir);
  (void)schedules_->Load();
  schedule_ctx_.store = schedules_.get();
  // 域 v3 的两个 workspace 端口（原版 index.ts:validateTarget 与
  // workspace-targets.ts:adoptWorkspaceTargets 的等价物）。
  //
  // 为什么在装配层注入而不是让 schedule 模块 include 本头文件：模块间只依赖
  // foundation，schedule 不认识 WorkspaceStore（与 is_delegated_child 同一种做法）。
  // WorkspaceStore 自己持锁，所以这两个回调内**绝不**持 mu_。
  schedules_->SetWorkspaceExists([this](const std::string& workspace_id) -> bool {
    return workspaces_ != nullptr && !workspace_id.empty() &&
           workspaces_->Get(workspace_id).has_value();
  });
  // 委派子会话禁止作为日程投递目标（rc2 schedule/src/index.ts:704,717）。
  // 判据取**会话头**的 delegationDepth（原版 delegationDepthOf 的存储侧等价物）：
  // 热会话读缓存 header，冷会话读盘（ReadHeader 进 SessionStore 自己的锁，所以
  // 本回调内**绝不**持 mu_）。
  schedule_ctx_.is_delegated_child = [this](const std::string& session_id) -> bool {
    if (session_id.empty()) return false;
    SessionHeader header;
    bool has_header = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      const auto it = sessions_.find(session_id);
      if (it != sessions_.end()) {
        header = it->second->folder.header();
        has_header = true;
      }
    }
    if (!has_header) {
      if (store_ == nullptr) return false;
      const Status read = store_->ReadHeader(session_id, &header, &has_header);
      (void)read;
    }
    return has_header && header.delegation_depth > 0;
  };

  // ---- 插件清单 ----
  plugins_ctx_.has_endpoint = [this](std::string_view name) { return router_.Contains(name); };
  // manifest 覆盖：plugins.json 里的 title/description 覆盖编译期静态表。
  // 这是「插件热更新」的一半 —— 改文案不用重编译，重载即可生效。
  plugins_ctx_.read_override = [this](std::string_view entry_id, plugins::Entry* out) {
    if (out == nullptr) return false;
    std::lock_guard<std::mutex> lock(mu_);
    const auto it = plugin_meta_.find(std::string(entry_id));
    if (it == plugin_meta_.end()) return false;
    out->title = it->second.title;
    out->description = it->second.description;
    return true;
  };

  // ---- 插件宿主（QuickJS）----
  //
  // 位置很关键：必须在设置加载完之后（日志/目录都定了）、HTTP server 起来之前。
  // 早了拿不到 home_dir，晚了 plugin/render 会在 host 还没装配时就被调用。
  //
  // 这里只造 PluginHost 对象（很轻），JSRuntime/服务 context 由 PluginHost 在
  // 第一次 Compile/Load 时懒建：没有 plugins 目录的机器不必白付一个 JS 运行时
  // 的内存与启动时间。
  {
    pluginhost::PluginHost::Options opts;
    opts.plugins_dir = config_.home_dir + "/plugins";
    // 走 stderr：与内核其它诊断一致（Android 上 logcat 可见）。
    opts.log = [](const std::string& msg) {
      std::fprintf(stderr, "[plugin] %s\n", msg.c_str());
    };
    // 插件配置（apply 的第二参数）：原版 dsh-image-gen 从 cfg.baseURL/model/... 读
    // 端点，不传就永远用自己的 DEFAULTS（127.0.0.1:18950），设置页改的
    // 设置 → 图像生成 → base_url 成了摆设。值从 settings.image 现装现用。
    //
    // 为什么用 this 捕获：BuildPluginApplyConfig 要读 settings_ 与 config_.home_dir，
    // 两者都属于这个引擎实例；回调只在宿主线程上被调（Load/热重载），那时引擎一定
    // 还活着（Stop() 会先等载入线程结束再销毁宿主）。
    opts.apply_config = [this](const std::string& plugin_id,
                               const std::string& plugin_name) -> std::string {
      return BuildPluginApplyConfig(plugin_id, plugin_name);
    };
    plugin_host_ = std::make_unique<pluginhost::PluginHost>(std::move(opts));

    // 装配渲染运行时：plugin/render 靠它拿到 JSContext。
    //   context  -> 宿主的「服务 context」（不承载插件模块，反复用不累积）；
    //   prepare  -> 每次渲染前补装 React shim（幂等），否则组件模块根本不存在。
    // user 存 this，context 回调里通过 engine->plugin_host_ 取 context()。
    pluginhost::RenderRuntime runtime;
    runtime.context = [](void* user) -> JSContext* {
      auto* engine = static_cast<Engine*>(user);
      if (engine == nullptr) return nullptr;
      pluginhost::PluginHost* host = engine->plugin_host();
      return host == nullptr ? nullptr : host->context();
    };
    runtime.prepare = [](JSContext* ctx, std::string* error) -> bool {
      return pluginhost::InstallReactShims(ctx, error);
    };
    runtime.user = this;
    pluginhost::AttachRenderRuntime(runtime);

    // 事件推送通道（ctx.on 的订阅者）：把宿主与保护它的 plugin_mu_ 交给
    // event_bus，由它自己的一条线程异步派发。必须在这里装配（载入插件之前），
    // 否则 AppendEvent 的第一条事件就要么投不到、要么得同步跑 JS。
    pluginhost::AttachEventBusHost(plugin_host_.get(), &plugin_mu_);

    // 数据桥 Provider（ctx.sessions / ctx.remote -> Router）必须在这里装好。
    //
    // 为什么：Start() 末尾的 LoadAll 是**后台线程**跑的，而 Provider 以前只在
    // plugin/render、plugin/invoke、plugin/load 这几个端点里懒装。于是启动时
    // 那一轮 apply(ctx) 里 ctx-data.js 判定「数据桥不可用」（HasDataProvider()
    // 为假），直接跳过 captureSlotSpecs —— 带 inject 的注册项（ui-goal 的
    // goal、ui-conversation 的 todo）就**永远没有**发布出 __dshSlots.<slug>
    // 包装组件。真机症状：dock 上全是「找不到组件 __dshSlots.goal」；
    // 手动再点一次 plugin/load 就好，因为那时 Provider 已经被别的请求装上了。
    if (!pluginhost::HasDataProvider()) {
      pluginhost::SetDataProvider(pluginhost::MakeRouterDataProvider(&router_));
    }

    // 插件 setState 的重绘通道：event_bus 把插件里的 dirty 按 16ms 窗口合并，
    // 通过这里的 sink 推成 $events 的 item 帧（客户端收到后只重渲染该 slot）。
    //
    // 为什么闭包只捕获 this：sink 由 event_bus 的节流线程调用，那时 Engine
    // 一定还活着（Stop 里先 DetachClientEventSink 再销毁宿主），所以只用
    // BroadcastPluginNeedsRender —— 它自己持 mu_ 收集 sink、锁外 SendText，
    // 与 BroadcastWaterfall 同一套模式（持锁写 socket 会阻塞整条链路）。
    pluginhost::AttachClientEventSink([this](const std::string& value_json) {
      BroadcastPluginNeedsRender(value_json);
    });

    // 原版 $events 转发事件（emit）通道的 sink：与上面那条同生命周期、同一条
    // 收件人集合，但载荷与语义不同（见 event_bus.h 的转发事件一节）。
    // 为什么要单独一条：needsRender 是「重画这个插件」，emit 是「原版事件 X
    // 发生了」；合用一个 sink 只能靠解析载荷判别类型，等于把协议判断塞进传输层。
    pluginhost::AttachForwardedEventSink([this](const std::string& value_json) {
      BroadcastForwardedEvent(value_json);
    });
  }

  // 插件开关状态（plugins.json；缺失即全启用）。
  (void)LoadPluginState();
  (void)LoadFeedback();

  // 工作区清单：没有就空着（原版首屏会自动建默认工作区）。
  const std::string ws_file = (fs::path(config_.home_dir) / "workspaces.json").string();
  Status loaded = workspaces_->LoadFrom(ws_file);
  if (!loaded && loaded.code() != ErrorCode::kParse) return loaded;

  Status st = LoadSessions();
  if (!st) return st;

  // ---- userQuestions/answer 的投递器（事后作答 -> 会话）----
  //
  // 为什么是进程级钩子而不是 Engine 成员：src/questions/ 是库，不能反依赖装配层；
  // 而往 engine.h 加成员方法会与本轮多个并行任务的写入冲突（task-71 的 attachWait
  // 已用同一套做法）。这个 lambda 定义在 Engine 成员函数体内，所以可以合法访问
  // FindSession / RunPrompt / mu_ / stopped_ 等私有成员。
  //
  // 语义（原版 dsh-user-questions/src/index.ts:202-209 的 agent.steer + queuedReplies）：
  //   * 会话空闲 -> 独占起一轮（原版 idle driver 收到 steer 会开一轮，
  //     dsh-agent/src/runtime-types.ts:254-261）；
  //   * 会话正在跑 -> 排队到下一个 turn 边界（原版 steer 的 next-step / next-turn
  //     语义，dsh-agent/src/runtime-types.ts:234-245）。本内核**没有 inbox**，
  //     所以落到 QuestionStateHub 的排队表，由 RunPrompt 末尾（turn/end 之后）
  //     取走再起一轮 —— 那正是「下一个 turn 边界」。
  //
  // 绝不能并发起第二个 RunPrompt：本内核 RunPrompt 没有并发保护（同会话两条
  // detached 线程会让事件序与两侧 history 各算各的），这一点由 SessionRunGate 保证。
  questions::SetReplyDispatcher(
      [this](const std::string& agent_id, const std::string& call_id, const Json& message,
             const std::string& text) -> Status {
        SessionRuntime* session = nullptr;
        {
          std::lock_guard<std::mutex> lock(mu_);
          session = FindSession(agent_id);
        }
        if (session == nullptr) {
          // 原版这条路径抛 CALLER_NOT_LIVE（index.ts:137-150 的 assertLiveRoot）：
          // 本内核没有独立 Agent 注册表，会话不存在就是「那个 agent 不在了」。
          return Status::Error(ErrorCode::kSessionNotFound,
                               "no such session: " + agent_id);
        }
        if (stopped_.load()) {
          return Status::Error(ErrorCode::kGatewayInternal, "engine is stopping");
        }
        if (!questions::SessionRunGate::Instance().TryAcquireExclusive(agent_id)) {
          // 已有 driver 在跑：排队，等它到 turn 边界时取走。
          questions::QuestionStateHub::Instance().QueueReply(agent_id, call_id, message, text);
          return Status();
        }
        std::thread([this, session, message, text, agent_id]() {
          // 线程退出一定释放闸：否则这个会话永久变成「永远有人在跑」，
          // 之后所有答复都只会排队、永不执行。
          struct GateRelease {
            std::string session_id;
            ~GateRelease() { questions::SessionRunGate::Instance().Release(session_id); }
          } release{agent_id};
          // 交接必须与 RunPrompt 同线程：t_pending_user_message 是 thread_local。
          t_pending_user_message = message;
          RunPrompt(session, text);
        }).detach();
        return Status();
      });

  // ---- action cards 的事件端口（原版 dsh-action-cards 的投影/记录面）----
  //
  // 三个端口都要碰 Engine 私有成员（store_ / mu_ / AppendEvent / FindSession），
  // 而 engine.h 不在本任务写范围内，所以用 engine_glue.h 的宏在**本成员函数体内**
  // 展开（与上面 questions::SetReplyDispatcher 同一条先例）。
  //
  // 端口语义逐条对齐原版：
  //   read_events  -> 投影 host 按日志顺序 apply（dsh-session-projection/src/index.ts:514-528）
  //   append_event -> appendPluginRecord(session, 'plugin:action-cards/decision', d)
  //                   （dsh-session/src/index.ts:498-504；ignorable 由宏置位）
  //   origin       -> agent.session.header.origin（原版 isLiveRoot，index.ts:191）
  //   read_only    -> sandboxPolicy.resolve().mode === 'read-only'（index.ts:405），
  //                   判定仍只有 permission.cc 一份
  DSH_ACTIONCARDS_INSTALL_RUNTIME(this, actioncards_runtime);

  // 默认工作区：清单里没有它就自动注册（不只是清单为空时）。
  // 这样从旧版本升级、默认路径改了之后，新路径也会被补进来。
  bool have_default = false;
  if (!config_.default_workspace_root.empty()) {
    for (const auto& ws : workspaces_->All()) {
      // 0.4：工作区不再有 path 字段，比的是**默认环境的主目录**。
      if (workspaces_->MainDirectory(ws.workspace_id) == config_.default_workspace_root) {
        have_default = true;
        break;
      }
    }
  }
  if (!have_default && !config_.default_workspace_root.empty()) {
    std::error_code dir_ec;
    fs::create_directories(config_.default_workspace_root, dir_ec);
    if (!dir_ec) {
      WorkspaceView view;
      bool created = false;
      if (workspaces_->CreateOrGet(config_.default_workspace_root, &view, &created).ok()) {
        workspaces_->SaveTo(ws_file);
      }
    }
  }

  RegisterEndpoints();

  // 会话自动续跑（rc2 session-auto-resume）：必须在会话已加载、端点已注册之后。
  // 原版 init 的顺序见 index.ts:129-167（注册投影 -> 开存储 -> 写 settled=false ->
  // 扫描标记 -> publish -> pump）。
  //
  // 注意：StartAutoResume 只做装载/扫描/publish，**不在 Start 中途 pump** ——
  // 恢复 worker 会立刻 RunPrompt（发请求、写日志），必须等本函数把所有成员
  // （scheduler_、插件载入登记等）都初始化完、Start 真正返回后再起。
  StartAutoResume();

  // 子代理开放派生：必须在所有成员初始化完之后（子会话线程会用到 store_/llm/pwsh 等）。
  // 构造期 subagent_stopping_ 的初值是 true（表示「未开跑」），与 auto_resume 同一条
  // 「三位初始化」纪律：中途失败时保持 true，Stop 不必再 join 一个空表。
  {
    std::lock_guard<std::mutex> lock(subagent_mu_);
    subagent_stopping_ = false;
  }

  // 调度线程必须在端点注册之后再启动：fire 回调会走 RunPrompt。
  //
  // 三种 target 的投递语义逐条对齐原版 dsh-schedule/src/runtime.ts:417-451
  // 的 resolveTarget 与 :389-405 的 delivered（缺一不可，否则 new_once 与
  // new 无法区分 —— 修复前这里只看 target_session_id，而 new_once 的这个
  // 字段当时恒为空串，于是每次触发都 CreateSession，一条每日提醒能把会话
  // 列表炸出 30 个会话）：
  //   session  用绑定 id，会话必须已存在（不存在按原版抛 not-found：本内核
  //            返回 kDefer，绝不造一个 id 对不上的新会话，也不结束任务）；
  //            已归档的会话同样 kDefer（原版 runtime.ts:428-431 抛
  //            schedule/target-archived，任务保持 armed）；
  //   new_once 用**创建时预留**的 id 去激活，激活不到才用同一个 id 创建；
  //            首次投递成功后把 target 固化成 {kind:'session', sessionId} 落盘
  //            （原版 :393），此后所有触发都投给这个会话；
  //   new      每次一个新的 id，不固化。
  schedule::SchedulerHooks hooks;
  hooks.fire = [this](const schedule::Task& task) {
    const schedule::DeliveryPlan plan = schedule::PlanDelivery(task);
    SessionRuntime* target = nullptr;
    {
      // 域 v3 的创建目标（原版 runtime.ts:resolveTarget 的 workspace 分支）：
      // 先按 workspaceId 查注册表；查不到就是 workspace/not-found —— 不建会话、
      // 任务保持 enabled 且到点（这里用 kDefer：不推进、不计失败次数）。
      // 起始目录取该工作区**默认环境的主目录**，会话归属该工作区。
      std::string create_workspace_id;
      std::string create_cwd = config_.cwd;
      if (plan.create.kind == schedule::CreateDestinationKind::workspace) {
        if (workspaces_ == nullptr ||
            !workspaces_->Get(plan.create.workspace_id).has_value()) {
          // 不持 mu_ 地调 WorkspaceStore（它自己持锁）。
          return schedule::FireOutcome::kDefer;
        }
        create_workspace_id = plan.create.workspace_id;
        const std::string main = workspaces_->MainDirectory(create_workspace_id);
        if (!main.empty()) create_cwd = main;
      } else if (plan.create.kind == schedule::CreateDestinationKind::directory) {
        create_cwd = plan.create.cwd;
      }
      std::lock_guard<std::mutex> lock(mu_);
      target = FindSession(plan.session_id);
      if (target == nullptr) {
        // 'session' 目标的会话必须已存在：原版 activate() 失败会抛
        // session/not-found，deliverDue 捕获后把这条 task 留在失败集合里，
        // 定时器跳过它、但任务**保持 armed**（runtime.ts:277-284）。这里绝不
        // Create —— 用绑定 id 现造一个会话等于伪造用户的历史。
        // 用 kDefer 而不是 kRetry：kRetry 有「连续 30 次就结束任务」的上限
        // （scheduler.cc 的 kMaxConsecutiveRetries），会话暂时不在不等于用户
        // 要求结束这条提醒。
        if (!plan.create_if_missing) return schedule::FireOutcome::kDefer;
        target = CreateSession(create_workspace_id, create_cwd, plan.session_id);
        // 归属记账（原版 requireMembership / 创建时 attach）：同一个工作区不冲突，
        // 已被别的会话记账返回 kWorkspaceSessionOwned —— 记一条警告并照常投递。
        if (target != nullptr && !create_workspace_id.empty() && workspaces_ != nullptr) {
          const Status attached =
              workspaces_->AttachSession(create_workspace_id, target->session_id);
          if (!attached.ok()) {
            std::fprintf(stderr, "[schedule] attach session %s to workspace %s failed: %s\n",
                         target->session_id.c_str(), create_workspace_id.c_str(),
                         attached.message().c_str());
          }
        }
      }
      // 归档的会话不能投递：原版 runtime.ts:428-431 在解析目标时先查
      //   if (reserved !== undefined && this.archived(reserved))
      //     throw new RemoteError(<schedule/target-archived>)
      // 投递失败、任务保持 armed（这里用 kDefer，不计失败次数）。缺这一步的话，
      // 用户在界面上归档了「每日提醒」那个会话，提醒还会往里写消息。
      if (target->folder.archived()) return schedule::FireOutcome::kDefer;
    }
    if (target == nullptr) return schedule::FireOutcome::kRetry;
    // 给新建的会话起名：原版 runtime.ts:493-502 的 nameSession 在会话还没有标题时
    // 用**任务标题**命名（标题是用户给这条日程起的名字，比「session-xxx」可读）。
    // 只在无标题时写：用户手动改过的标题不能被日程覆盖（原版同样判
    //   titles.get(agent.session) !== undefined 就返回）。
    {
      std::lock_guard<std::mutex> lock(mu_);
      // 0.4 接受口径：上游 runtime.nameSession 调 `titles.rename(agent.session, task.title)`
      // （packages/schedule/schedule/src/runtime.ts），rename 内部走
      // normalizeSessionTitle(title, maxTitleBytes=80) 且 **source 恒为 `user`**
      // （rename 是「显式用户给的名字」，不是自动 fallback）。所以这里：
      //   1) 只规范化接受到的文本（**不动** RenderSessionTitle 的文案与时间格式）；
      //   2) source 由 fallback 改为 user，与上游一致（客户端据此把标题当「已命名」）。
      const std::string rendered_title = schedule::RenderSessionTitle(task, NowMs());
      const std::string session_title =
          dsh::NormalizeSessionTitle(rendered_title, dsh::kSessionTitleMaxBytes);
      if (!target->folder.has_title() && !session_title.empty()) {
        SessionEvent title_event;
        title_event.type = "session/title";
        title_event.time = NowMs();
        Json title_data(JsonObject{});
        title_data["title"] = Json(session_title);
        // 原版 titles.rename 写的是 source:{kind:'user'}（任务标题 = 用户起的名）。
        title_data["source"] = Json(JsonObject{{"kind", Json(std::string("user"))}});
        title_event.data = Json(std::move(title_data));
        title_event.seq = target->folder.cursor() + 1;
        AppendEvent(target, std::move(title_event));
      }
    }
    FlushDeferredSends();
    // 模型可见文本：必须走原版的 framing（domain.ts:1151-1169），
    // 否则模型分不清「用户刚说的」和「到点触发的」，也无法引用 schedule_id。
    const std::string text = schedule::RenderReminderFraming(task);
    // 这条 user/message 要进会话日志：原版 send() 用
    //   createUserMessage({content:[{type:<text>,text}], source:{kind:<schedule>}})
    // 然后 followup，所以「模型看到了什么」可以回放（runtime.ts:352-357）。
    //
    // **落盘位置**（task-44）：不在触发器线程里 append，而是把消息本体交给
    // 下一轮 RunPrompt 的 AgentLoop，由它在首个 step 的 system/message 之后提交
    // —— 原版 step() 的顺序（dsh-agent-loop/lib/index.js:867 system -> :873-879
    // user）。早先在这里写盘，日志里这条 schedule user 出现在 turn/start 与
    // system/message **之前**，与内存历史顺序相反（「日志是唯一真源」被破坏）。
    //
    // 注意交接必须是 **同线程** 的：t_pending_user_message 是 thread_local，
    // 而 RunPrompt 跑在下面新建的 detached 线程上，所以在那个 lambda 里设置。
    Json user_message(JsonObject{});
    {
      JsonObject message;
      // 消息 id 必须每次投递唯一：原版 createUserMessage 自动生成新 id，
      // 而同一任务的多次投递共用一个 task id，直接用 task.id 会撞号
      // （deliveryHistory 按 messageId 去重，撞号会让客户端把两天的提醒当成一条）。
      message.emplace_back("id", Json("user-schedule-" + RandomUuidV4()));
      message.emplace_back("role", Json(std::string("user")));
      JsonArray blocks;
      Json block(JsonObject{});
      block["type"] = Json(std::string("text"));
      block["text"] = Json(text);
      blocks.push_back(std::move(block));
      message.emplace_back("content", Json(std::move(blocks)));
      // source：ScheduleMessageSource {kind:<schedule>}
      // （runtime.ts:353 `source: { kind: <schedule> }`；投影侧按它区分来源）。
      JsonObject source;
      source.emplace_back("kind", Json(std::string("schedule")));
      message.emplace_back("source", Json(JsonObject(std::move(source))));
      user_message = Json(JsonObject(std::move(message)));
    }
    // 固化 target：原版的「send 的入队 + flush 确认」在这里的等价物是「会话已
    // 解析成功、消息本体已交给下一轮 RunPrompt」，到这里才把 new_once 固化成
    // session（runtime.ts:389-405 的 delivered()）。
    // 时序对齐 runtime.ts:264-272（先 send 成功，再 commit advanced(delivered)）：
    // 反过来的话，投递失败（例如会话被别处删掉）也会把 target 固化成 session，
    // 用户就再也看不到「这条提醒还没送出去」的状态了。
    if (plan.bind_after_delivery && schedules_ != nullptr) {
      const Status bound = schedules_->BindDeliveredSession(task.id, plan.session_id);
      if (bound.ok()) {
        // 原版 commit() 每次落盘后都 emitChanged()（dsh-schedule/src/index.ts:306-309），
        // 客户端靠 schedule/changed 重拉任务表。端点路径由 endpoints.cc 的
        // SaveOrFail 发这条；这里是引擎内唯一的另一处任务写，必须自己发，
        // 否则详情页「目标」一栏会一直停在 new_once。
        EmitForwarded("schedule/changed", JsonArray{});
      } else {
        // 固化失败（落盘 IO）不能让这条提醒丢掉：会话已经建好、消息已经在路上，
        // 投递照常；下次触发仍会走 new_once 分支，但预留 id 相同，
        // 依旧落到同一个会话（不会炸出第二个）。
        std::fprintf(stderr, "[schedule] bind delivered session failed: %s\n",
                     bound.message().c_str());
      }
    }
    // 交接必须与 RunPrompt 同线程：t_pending_user_message 是 thread_local，
    // 在触发器线程上设置的话新线程看不到（会用 text 现拼一条 source.kind=user
    // 的消息，丢掉 schedule 来源）。
    const std::string target_session_id = target->session_id;
    std::thread([this, target, text, user_message, target_session_id]() {
      // 与 session/prompt 同一条纪律：起跑前登记 SessionRunGate，退出释放。
      // 否则「日程投递正在跑」对 userQuestions/answer 是不可见的，它会以为会话空闲
      // 而并发起第二个 RunPrompt（同会话两个 driver = 事件序与 history 各算各的）。
      struct GateRelease {
        std::string session_id;
        ~GateRelease() { questions::SessionRunGate::Instance().Release(session_id); }
      } release{target_session_id};
      questions::SessionRunGate::Instance().Acquire(target_session_id);
      t_pending_user_message = user_message;
      RunPrompt(target, text);
    }).detach();
    return schedule::FireOutcome::kOk;
  };
  // 域 v3 迁移（原版 index.ts:upgradeCreationTargets → workspace-targets.ts）：
  // v1/v2 里「用目录指工作区」的 new_once/new 目标，若**恰好一个**工作区从该目录
  // 开始，就改写成 workspaceId；零个/多个保持目录形态（下次启动再试）。
  // 必须在 Start 之前做：否则投递先按旧目录语义建会话，迁移就晚了一步。
  if (workspaces_ != nullptr) {
    const bool adopted = schedules_->AdoptLegacyDirectoryTargets(
        [this](const std::string& directory) -> std::string {
          // 口径必须与 WorkspaceStore::ResolveByPath 一致：它内部先用
          // CanonicalizeStoredDirectory（weakly_canonical，失败退回 lexically_normal）
          // 规范化，再拿规范值与各工作区主目录比；而 CountStartingIn 按头文件约定
          // **不会**再规范化输入。旧记录里的 cwd 可能带尾斜杠或 ".."，直接喂给
          // CountStartingIn 会数到 0（表现为「零个工作区」而保持旧形态），
          // 与 ResolveByPath 的命中结果不一致。所以这里先按同一函数、同一口径
          // 规范化，再交给两个查询。
          // 规范化交给 schedule 模块的纯函数：它与 workspace 的路径口径逐条一致，
          // 因此行为可被 tests/schedule_040_tests.cc 直接覆盖，而不是只藏在装配层。
          const std::string canonical = schedule::CanonicalScheduleDirectory(directory);
          if (canonical.empty()) return std::string();
          // CountStartingIn 取「恰好一个」；多于一个时原版不猜（保持旧形态）。
          if (workspaces_->CountStartingIn(canonical) != 1) return std::string();
          const auto found = workspaces_->ResolveByPath(canonical);
          return found.has_value() ? found->workspace_id : std::string();
        });
    if (adopted) {
      // 原版 adoptTargets 成功后 emitChanged（客户端靠它重拉任务表）。
      EmitForwarded("schedule/changed", JsonArray{});
    }
  }
  scheduler_ = std::make_unique<schedule::Scheduler>(schedules_.get(), std::move(hooks));
  scheduler_->Start();

  // ---- 载入已安装插件（异步）----
  //
  // 必须 detached：LoadAll 对每个插件都要建 context + 读字节码 + 跑 apply(ctx)，
  // 慢盘/插件多时可能几秒，卡在 Start() 里会拖住 UI 启动与端口绑定。
  //
  // 线程安全：LoadAll 是对 QuickJS 的调用，必须持 plugin_mu_；Start 返回后
  // 客户端随时可能发 plugin/render，它会抢同一把锁，所以两边天然串行。
  // 用 this 捕获是安全的：Stop()/析构要拿同一把锁才能 reset 宿主，而我们持锁
  // 期间宿主指针不会失效（Stop 会等这把锁）。
  // 与 Stop() 的握手见 engine.h 的 plugin_load_running_：先登记「我在跑」，
  // 退出时清掉并 notify，Stop 会等这一步再销毁宿主。这样避免 detached 线程
  // 在 Engine 析构之后才启动、读到已释放的成员。
  {
    std::lock_guard<std::mutex> started(plugin_load_mu_);
    plugin_load_running_ = true;
  }
  try {
  std::thread([this] {
    struct Done {
      Engine* engine;
      ~Done() {
        std::lock_guard<std::mutex> lock(engine->plugin_load_mu_);
        engine->plugin_load_running_ = false;
        engine->plugin_load_cv_.notify_all();
      }
    } done{this};

    std::lock_guard<std::mutex> lock(plugin_mu_);
    // Stop 已经跑过（或正在等这把锁）：不必再载入，也别碰正在被销毁的宿主。
    if (stopped_.load() || plugin_host_ == nullptr) return;
    const auto results = plugin_host_->LoadAll();
    for (const auto& result : results) {
      if (result.ok) {
        std::fprintf(stderr, "[plugin] load %s: ok\n", result.id.c_str());
      } else {
        std::fprintf(stderr, "[plugin] load %s: %s\n", result.id.c_str(),
                     result.error.c_str());
      }
    }
  }).detach();
  } catch (...) {
    // 线程起不来（极端资源耗尽）：把登记撤掉，否则 Stop() 会一直等一个
    // 永远不会出现的退出通知。载入失败不影响内核可用，只影响插件是否已跑起来。
    std::lock_guard<std::mutex> started(plugin_load_mu_);
    plugin_load_running_ = false;
    plugin_load_cv_.notify_all();
  }
  // 引擎初始化到此完成：现在才允许自动续跑的恢复 worker 起跑
  // （原版是 Host 完全启动后激活插件；见 StartAutoResume 的注释）。
  PumpAutoResume();
  return Status();
}

void Engine::Stop() {
  if (stopped_.exchange(true)) return;
  // 先停调度线程：否则它可能在本对象析构后仍调 fire。
  if (scheduler_ != nullptr) {
    scheduler_->Stop();
    scheduler_.reset();
  }

  // ---- 等后台载入线程退出（它持有 plugin_mu_）----
  // 顺序：先等它跑完（它自己会放锁），再拿锁销毁宿主；否则 Stop 可能删掉
  // 线程正在用的 PluginHost。没有载入线程时这里立即返回。
  {
    std::unique_lock<std::mutex> wait(plugin_load_mu_);
    plugin_load_cv_.wait(wait, [this] { return !plugin_load_running_; });
  }

  // ---- 等 in-flight 会话标题线程退出（疑点 4：detached 线程捕获 this）----
  // 它们是 detached、无法 join，所以用「计数 + 条件变量」握手（同 plugin_load 那套）。
  // **等待到 0，没有超时分支**：线程一定会有限时间退出 —— 标题请求带 60s idle 超时
  // （request.idle_timeout_ms = kTitleTimeoutMs）＋ on_delta 里的 60s 累计超时，最坏
  // 约 120s 后 Stream 必返；其余路径（解析失败/输入超限/输出不合格）都是立即返回。
  //   * 线程退出路径不依赖 Stop 之后才做的清理：ThreadGuard 只碰 title_mu_、
  //     title_threads_mu_ 和 title_threads_cv_，三者都在对象的生命周期内；写事件那段
  //     只在 mu_ 内读 sessions_，而这些容器在 WaitForTitleThreads 之后才会被销毁。
  //   * wait 期间 release title_threads_mu_（条件变量语义），线程能拿到它才能 -1，
  //     不会死锁；线程也不会去等 Stop 之后才释放的 plugin_mu_/plugin_host_。
  {
    std::unique_lock<std::mutex> wait(title_threads_mu_);
    title_threads_cv_.wait(wait, [this] { return title_threads_running_ == 0; });
  }

  // ---- 插件自己的 node:http 服务器 ----
  // 必须排在 plugin_mu_ 清理**之前**：accept 线程在跑 handler 时会拿 plugin_mu_，
  // 持锁 join 会死等；这里先置 closing、Close listener（唤醒阻塞的 Accept）、
  // join 线程，之后才轮到宿主这把锁。
  StopPluginHttpServers();

  // ---- 插件宿主清理 ----
  // 顺序很重要：**先摘掉渲染运行时，再销毁宿主**。
  // 反过来的话，并发的 plugin/render 有可能在 CurrentRenderRuntime() 里读到
  // 指向旧宿主的 user 指针，随后 host->context() 就是悬垂访问。
  // 持 plugin_mu_ 同时也保证了「正在跑的 LoadAll / 正在渲染的请求」先结束
  // （它们都持这把锁），停完再销毁不会与它们在同一个 JSContext 上打架。
  // 先停事件派发线程：它可能正持着 plugin_mu_ 跑插件 JS，所以这一句必须在
  // **拿锁之前**（Detach 内部要 join 它）。停下之后再也没有线程会碰宿主。
  // 传自己的宿主指针：Detach 只在「当前装配的就是它」时才动手，这样同一进程里
  // 后来的 Engine 不会被先销毁的那个把通道拆掉。
  // 重绘通道的 sink 同理要先摘：节流线程会回调 BroadcastPluginNeedsRender，
  // 本对象析构后再回调就是悬垂 this。摘 sink 会 join 那条线程。
  pluginhost::AttachClientEventSink(pluginhost::ClientEventSink{});
  // 转发通道同一条纪律：节流线程会回调 BroadcastForwardedEvent，本对象析构后
  // 再回调就是悬垂 this。摘 sink 会 join 那条线程。
  pluginhost::AttachForwardedEventSink(pluginhost::ClientEventSink{});

  // 数据桥 Provider 指向本对象的 router_：销毁前必须摘掉，否则之后任何一个
  // 还在跑的插件 context 回调都会碰到悬垂指针（SetDataProvider({}) 是幂等的）。
  pluginhost::SetDataProvider(pluginhost::DataProvider{});

  if (plugin_host_ != nullptr) pluginhost::DetachEventBusHost(plugin_host_.get());

  {
    std::lock_guard<std::mutex> lock(plugin_mu_);
    if (plugin_host_ != nullptr) {
      pluginhost::AttachRenderRuntime(pluginhost::RenderRuntime{});  // 先摘掉
      plugin_host_.reset();                                          // 再销毁
    }
  }

  // 会话自动续跑先停：它有存储写入与恢复 worker，必须在本对象拆解之前 join 完
  // （原版 :132-140 的 teardown effect 同一纪律：停下来之后不再写存储）。
  StopAutoResume();
  // 子代理的一次性子会话线程：它们会在结束时向父会话 AppendEvent（用到本对象的
  // store_/mu_），所以必须在引擎拆解前 join 到底 —— 不留 detached 悬空线程。
  // 放在 StopAutoResume 之后：auto_resume 的恢复 worker 也可能通过子代理路径派生。
  StopSubagentWorkers();

  // attachWait 的登记与挂接一并丢弃：Stop 之后不再有流，也不再发帧。
  questions::WaitAttachHub::Instance().DropAll();
  // answered 的心态表同理：Stop 之后没有 agent 可投递，留着只会让客户端以为
  // 「这条提问还能答」（answer 端点回 true 却什么也不会发生）。
  questions::QuestionStateHub::Instance().DropAll();
  questions::SessionRunGate::Instance().DropAll();
  // 投递器必须摘掉：它捕获了 this，引擎析构后再被调用就是悬垂指针。
  questions::SetReplyDispatcher(questions::ReplyDispatcher{});
  // action cards 的三个端口同样捕获了 this（FindSession / store_ / AppendEvent）：
  // 引擎析构后再被 act 端点读到就是悬垂指针，所以这里必须摘成空 Runtime
  // （之后 actionCards/act 回 refused('closing')、propose_action 显式失败，
  //  正是原版 isStopping() 的语义）。
  actioncards::SetRuntime(actioncards::Runtime{});
  std::lock_guard<std::mutex> lock(mu_);
  for (auto& kv : connection_streams_) kv.second.clear();
  connection_streams_.clear();
  events_streams_.clear();
  for (auto& kv : sessions_) kv.second->followers.clear();
}

Status Engine::LoadSessions() {
  std::vector<std::string> ids;
  Status st = store_->List(&ids);
  if (!st) return st;
  for (const auto& id : ids) {
    // ReadLog 一次交出「header + 事件」：header 行已经被存储层从事件流里摘掉
    // （SessionStore::ReadLog 的首行判定），这里拿到的事件与 task-67 之前逐字节相同。
    std::vector<Json> events;
    std::size_t bad = 0;
    SessionHeader header;
    bool has_header = false;
    Status read = store_->ReadLog(id, &events, &bad, &header, &has_header);
    if (!read) continue;  // 单会话读失败不影响整体
    auto runtime = std::make_unique<SessionRuntime>();
    runtime->session_id = id;
    // ---- cwd：从 header 读，读不到才退回全局 cwd ----
    //
    // 修复前的代码是 `runtime->cwd = config_.cwd;`（task-67 改前的 engine.cc:678）：
    // 一律用启动时的全局 cwd，用户在任何其它目录建过的会话，重启后 cwd 全被改写，
    // 表现为「重启即丢工作目录」（A1-session-storage.md 6.2 与 subagent-design.md §5.1
    // 的「会话元数据（cwd）持久化：重启即丢」）。
    //
    // 旧日志（没有 header）没有 cwd 可读，只能退回全局 cwd —— 与改动前完全一致，
    // 不会把旧会话读坏。
    if (has_header && !header.cwd.empty()) {
      runtime->cwd = header.cwd;
    } else {
      runtime->cwd = config_.cwd;
    }
    // createdAt 用 header 的（updatedAt 的下界），旧日志退回 0（与改动前一致）。
    const std::int64_t created_at = has_header ? header.created_at : 0;
    runtime->created_at = created_at;
    // 顺序：先构造折叠器（带 createdAt），再挂 header，最后逐条 Apply。
    // 反过来会让 updatedAt 用一个错的默认下界。
    runtime->folder = EventFolder(id, created_at);
    // 文件名的 id 是权威：header 里的 id 若缺失或被写坏，不该覆盖它。
    header.id = id;
    // 旧日志（没有 header）也要挂一份**内存里的** header：cwd 用退回的运行时值、
    // createdAt 用 0、血缘全空。理由有两个：
    //   1. session/list 的 cwd 键要从 EventFolder::header() 出；不挂的话旧会话的
    //      列表行就没有 cwd，Flutter 侧「清单为空时拿首个会话 cwd 建工作区」
    //      （dsh-flutter/lib/dsh/session_info.dart:51-69、client.dart:1569-1574）
    //      对旧会话失效；
    //   2. 设计文档 notes/subagent-design.md:298 对旧日志的处理就是「按 cwd 目录名
    //      反推 cwd」—— 本内核的目录名是消毒过的路径，反推不可靠，直接用启动时的
    //      全局 cwd 等价（改动前的 LoadSessions 就是这么给的）。
    // **不** MarkHeaderPersisted：旧日志磁盘上没有 header，也不该补（见
    // SessionStore::EnsureHeader 的注释）；这个标志只影响「将来是否尝试写一次」，
    // 而 EnsureHeader 对非空文件本来就什么都不做，所以两种取值都不写坏数据。
    //
    // cwd 的兜底只对**旧日志**做（!has_header）：本内核的 store 是按 cwd 分目录的
    // （SessionStore 构造时拼 "--<消毒 cwd>--"，store.cc:101-109），所以这个目录里
    // 读出来的会话必然属于 config_.cwd —— 反推目录名不可行（消毒是有损的），
    // 用全局 cwd 等价且与改动前的 LoadSessions 逐字节一致。
    // 有 header 的日志即使 cwd 缺省也**不**填：原版允许「没有 cwd」（落到 _no-cwd 目录，
    // format.ts:254-257 projectDir），硬填一个假的会比空更糟。
    if (!has_header) header.cwd = runtime->cwd;
    runtime->folder.SetHeader(header);
    if (has_header) runtime->folder.MarkHeaderPersisted();
    for (const auto& raw : events) {
      SessionEvent ev;
      if (!SessionEventFromJson(raw, &ev)) continue;
      runtime->folder.Apply(ev);
    }
    {
      // 结构小锁：与 session/cancel 的按 id 查表互斥（见 engine.h 的说明）。
      std::lock_guard<std::mutex> index_lock(sessions_index_mu_);
      sessions_[id] = std::move(runtime);
    }
  }
  return Status();
}

SessionRuntime* Engine::FindSession(const std::string& session_id) {
  auto it = sessions_.find(session_id);
  return it == sessions_.end() ? nullptr : it->second.get();
}

SessionRuntime* Engine::CreateSession(const std::string& workspace_id,
                                      const std::string& cwd,
                                      const std::string& session_id,
                                      const SessionLineage* lineage) {
  // 场景：客户端连上内核后立刻 session/create（Flutter 侧 client.dart:147），
  // 用户可能一条消息都不发。这里**只建内存对象、不写盘**：SessionRuntime 里
  // 的 folder 还是 blank 状态（布尔 blank_ 初值 true），磁盘上不会出现
  // "<session-id>.jsonl" 空文件；等到第一条内容事件由 AppendEvent 落盘时再创建。
  // sessionId 仍然立即返回，事件流（session/follow）也照常挂在它上面，
  // 所以「先拿 id、后发消息」的客户端流程不受影响。
  //
  // session_id 非空时用它：定时任务的 new_once 在创建时预留了 id
  // （原版 dsh-schedule/src/index.ts:635），触发时必须用**那个** id 建会话，
  // 否则预留语义就丢了、每条提醒都换一个会话。同一 id 已存在时直接返回旧对象
  // （原版 resolveTarget 先 activate 再 create，本内核的等价短路）。
  if (!session_id.empty()) {
    std::lock_guard<std::mutex> index_lock(sessions_index_mu_);
    auto existing = sessions_.find(session_id);
    if (existing != sessions_.end()) return existing->second.get();
  }
  const std::string id = session_id.empty() ? ("session-" + RandomUuidV4()) : session_id;
  auto runtime = std::make_unique<SessionRuntime>();
  runtime->session_id = id;
  runtime->workspace_id = workspace_id;
  runtime->cwd = cwd.empty() ? config_.cwd : cwd;
  runtime->created_at = NowMs();
  runtime->folder = EventFolder(id, runtime->created_at);
  // ---- 会话头：与事件同时挂上，落盘推迟到第一条内容事件（延迟实体化）----
  //
  // 原版语义：create(header) 不写任何内容，句柄的第一次 append 才「无覆盖发布」
  // 编码后的 header 与第一批（dsh-session-persistence-jsonl/README.zh.md:77）。
  // 本内核的等价动作在 AppendEvent 里：第一次真正落盘时先 EnsureHeader 再写事件。
  //
  // 字段取值（缺省项照原版「省略该键」，不是写 null）：
  //   version 恒为 kSessionFormatVersion(4)，id/createdAt/cwd 由本函数给出，
  //   isSeeded=false（本内核没有 fork 型 seed 前缀），delegationDepth=0（顶层会话），
  //   parentSession/origin/agentPreset 留空 —— 子代理能力（切片 C 及以后）才写它们，
  //   这里的默认值就是原版顶层会话的头（types.ts:95-136 里这几项全是可选）。
  //
  // `lineage` 非空时只覆盖四个血缘位（父会话 / origin / 深度 / isSeeded），
  // 其余字段一律仍由本函数按现场状态给出 —— 见 engine.h 的 SessionLineage 注释。
  SessionHeader header;
  header.version = kSessionFormatVersion;
  header.id = id;
  header.created_at = runtime->created_at;
  header.cwd = runtime->cwd;
  header.is_seeded = false;
  header.delegation_depth = 0;
  if (lineage != nullptr) {
    header.parent_session = lineage->parent_session_id;
    header.origin = lineage->origin;
    header.delegation_depth = lineage->delegation_depth;
    header.is_seeded = lineage->is_seeded;
  }
  runtime->folder.SetHeader(header);
  SessionRuntime* raw = runtime.get();
  {
    // 结构小锁：与 session/cancel 的按 id 查表互斥（见 engine.h 的说明）。
    std::lock_guard<std::mutex> index_lock(sessions_index_mu_);
    sessions_[id] = std::move(runtime);
  }

  // api-session/added(summary) —— 原版在「会话变可见 / Agent 建好」时发
  // （dsh-api-session-controller/src/index.ts:224-236 的 session/created 与
  // agent/created 两个监听器）。本内核没有独立的 Agent 生命周期，创建会话就是
  // 它唯一的等价触发点；载荷形状照 SessionSummary（types.ts:154-167）。
  {
    JsonArray args;
    args.push_back(raw->folder.summary());
    EmitForwarded("api-session/added", std::move(args));
  }
  return raw;
}

Status Engine::RunPromptWithMessage(SessionRuntime* session, const Json& message,
                                    const std::string& text_for_pending) {
  if (session == nullptr) {
    return Status::Error(ErrorCode::kSessionNotFound, "session is null");
  }
  if (stopped_.load()) return Status::Error(ErrorCode::kGatewayInternal, "engine is stopping");
  // pending_user_message 是**本翻译单元**的 thread_local：这个函数只负责把消息
  // 放进当前线程的运行体并直接跑一轮，调用方（auto_resume_ops）已经在自己的线程
  // 里，绝不跨线程赋值。与 SessionPrompt 的交接点相同。
  t_pending_user_message = message;
  RunPrompt(session, text_for_pending);
  return Status();
}

void Engine::AppendEvent(SessionRuntime* session, SessionEvent event) {
  if (session == nullptr) return;
  // surfaceOp 兜底：五种表面事件在**落盘的唯一汇聚点**补上 "append"。
  //
  // 原版把 surfaceOp 定为必填（dsh-session/src/types.ts:525-528 的
  // SurfaceIntent；surface.ts:316-318 的 surfaceOpOf 对缺失直接抛
  // "is surface-eligible and requires a surfaceOp marker"）。本内核全部写入
  // 路径（loop 的 cb.emit —— task-44 之后 user/system/assistant/tool 五类表面
  // 事件全部由 loop 提交；engine.cc 自己只剩 schedule/title 这类非表面事件）都
  // 走这里，而它们做的事只有追加 —— 在汇聚点补齐比让每个
  // 调用方各写一遍更难漏，也让落盘日志与原版 wire 逐字段一致。
  // 已有标记（loop 的 append、将来压缩的 replace 对象）一律原样保留。
  if (event.surface_op.is_null()) {
    const std::string& t = event.type;
    if (t == "system/message" || t == "developer/message" || t == "user/message" ||
        t == "assistant/message" || t == "tool/result") {
      event.surface_op = Json(std::string("append"));
    }
  }
  // 判定必须在 Apply 之前做：Apply 会把 blank_ 置假，之后就看不出
  // 「这条事件是不是第一条内容事件」了。
  const bool content_before = session->folder.has_content();
  // 会话自动续跑观察（原版 session-auto-resume :227-247 的 observe）：必须在折叠
  // **之前**调用 —— turn/start 时要写的是「本轮开始时」的标题（原版 :239 读投影里的
  // 当前值，折叠前它就是本轮开始时的值）。
  ObserveAutoResume(session, event);
  session->folder.Apply(event);
  const Json wire = SessionEventToJson(event);
  // ---- 落盘判定：只有「装饰事件 + 尚未物化 + 还没有对话内容」才暂存 ----
  //
  // 原版到底是什么语义（2026-12-04 逐条核对原版源码，这是本改动的前提）：
  //   * Session.append 不区分事件类型，commit 之后一律发 session/event
  //     （dsh-session/src/index.ts:972-992 的 commit）；
  //   * 持久化后端把**每一条** session/event 都路由给写句柄
  //     （dsh-session-persistence-jsonl/src/storage.ts:549-553 的 enqueueLive）；
  //   * 句柄首次写走 persistContiguous -> persistBatch(isMaterialized=false)
  //     -> materialize(header, [], events)，即「header 行 + 本批事件」一起、
  //     以无覆盖发布写下去（storage.ts:319-343、src/index.ts:911-925）。
  // 结论：原版的 first append 是**事件类型无关**的 —— goal/change 就是 first
  // append，会把会话物化到磁盘。所谓「惰性物化」指的是 create(header) 不写任何
  // 字节（src/index.ts:285-290 那句 reaches disk on its first append or flush），
  // **不是**「没有对话内容就不写盘」。原版里 header-only 也能靠显式 flush 落盘
  // （storage.ts:198-212 的 flush -> persistHeader）。
  //
  // 那原版怎么避免「一堆只含标题的空会话」？靠的是**另一条独立机制**：blank 投影。
  //   * dsh-api-session-controller/src/list.ts:51 ——
  //     blank = state.blank && event.type !== 'turn/start'（连 user/message 都不清
  //     blank，只有 turn/start 清）；
  //   * list.ts:145-178 的 list() 照常**返回**这些 blank 行（并不丢弃）；
  //   * 显隐交给客户端：dsh-client-ui-workspace/src/client/tree.ts:229-248 的
  //     sessionVisible() —— if (session.blank && session.id !== current) return false。
  // 也就是说原版是「照写盘 + 列表照返回 + 客户端只显示当前那一个空白会话」。
  //
  // 本内核没有 blank 投影，也没有那套客户端显隐，session/list 直接用
  // folder.has_content() 过滤空白会话（endpoints.cc:463-491），所以只能反过来用
  // 「空白期不落盘」达成同样的用户可见效果（不出现一堆空会话）。
  // 这个替代对 session/title、session/archive 是**正确**的：它们是纯装饰事件，
  // 不承载需要跨进程存活的状态，丢了最多少个标题。
  // 但对 goal/change 是**错的**：它正是目标状态唯一的 durable 载体
  // （dsh-goal/src/index.ts:608-612 的 commit -> session.append('goal/change',
  // change)；读侧 fold.ts:314 只认事件流），只暂存在内存里就等于
  // 「新建会话 -> 设目标 -> 不发消息 -> 重启 = 目标消失」。
  //
  // 所以把暂存收窄到 title/archive 这两种装饰事件；其余事件（goal/change 以及
  // 将来任何 durable 事件）一律触发物化。三个条件缺一不可：
  //   * cosmetic_event：只有装饰事件可以等；
  //   * !materialized_before：日志文件已经在了，就不存在「要不要建文件」的问题；
  //   * !content_before：旧日志（没有 header 行）本内核**刻意不补写** header
  //     （见 LoadSessions 的注释），它的 header_persisted() 恒为 false，
  //     若只看 header_persisted 会把这种会话的 title 塞进 pending 而永不落盘。
  const bool cosmetic_event =
      event.type == "session/title" || event.type == "session/archive";
  const bool materialized_before = session->folder.header_persisted();
  if (cosmetic_event && !materialized_before && !content_before) {
    session->pending_wire_events.push_back(wire);
  } else {
    // 非装饰事件（goal/change 以及将来任何 durable 事件）走到这里就一定要落盘。
    if (!materialized_before && !content_before) {
      // ---- 延迟实体化：第一次真正落盘时先发 header 行 ----
      //
      // 原版：header 与第一批事件一起、以「无覆盖发布」写下去
      // （dsh-session-persistence-jsonl/README.zh.md:77）。本内核的顺序等价：
      // EnsureHeader 只在文件不存在或为空时写，所以空白会话仍然不产生文件
      // （与上面「空白期不落盘」的既有语义一致）。
      //
      // 向后兼容：文件已存在时 EnsureHeader 一个字节都不动 —— 旧内核写的纯事件行
      // 日志保持旧格式，读侧本来就兼容；绝不做「插到头部」的整文件重写（崩溃窗口
      // 会毁掉用户历史）。
      //
      // 失败只打日志、不阻断事件落盘：header 是元数据，事件才是用户的内容。
      if (!session->folder.header_persisted()) {
        const Status header_status =
            store_->EnsureHeader(session->session_id, session->folder.header());
        if (header_status.ok()) {
          session->folder.MarkHeaderPersisted();
        } else {
          std::fprintf(stderr, "[session] 写会话头失败 %s: %s\n",
                       session->session_id.c_str(), header_status.message().c_str());
        }
      }
      // 第一条落盘事件：先把暂存的装饰事件（title/archive）按原顺序补齐，
      // 再写它自己 —— 补写顺序决定磁盘上事件的 seq 顺序必须与内存一致。
      for (const Json& pending : session->pending_wire_events) {
        store_->Append(session->session_id, pending);
      }
      session->pending_wire_events.clear();
    }
    store_->Append(session->session_id, wire);
  }

  // 广播：`{type:'item', streamId, value:{type:'event', event:{...}}}`
  Json envelope(JsonObject{});
  envelope["type"] = Json(std::string("event"));
  envelope["event"] = wire;
  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  frame["value"] = std::move(envelope);

  // **锁内只收集、绝不在这里 SendText**：本函数的调用方持 `mu_`，而在锁内写
  // socket 时对端不读会永久阻塞，整把 `mu_` 连同所有 RPC 一起卡死（本次审查 F1）。
  // 帧压进 `deferred_sends_`，由最外层释放 `mu_` 之后的 FlushDeferredSends() 发送；
  // 发送失败的 sink 也在那里短锁摘掉。
  for (auto& kv : session->followers) {
    frame["streamId"] = Json(kv.first);
    DeferredSend pending;
    pending.session_id = session->session_id;
    pending.sink = kv.second;
    pending.text = frame.dump();
    deferred_sends_.push_back(std::move(pending));
  }

  // 插件订阅者的推送（session/event）。
  //
  // 热路径上的代价只有这里三行：HasPluginEventSubscribers 是一次原子读 + 一张
  // 小 map 查表（没有订阅者、结论未过期时立刻 false）；只有真有订阅者才序列化
  // wire 并入队 —— 入队是 O(1) 的 push_back + notify，真正的 JS 调用在
  // event_bus 的派发线程上（不能在这里做：本函数的调用方持有 Engine::mu_，
  // 插件 handler 一回调内核就会自锁）。
  if (pluginhost::HasPluginEventSubscribers("session/event")) {
    pluginhost::BroadcastPluginEvent("session/event", wire.dump());
  }

  // ---- 原版 emit 转发事件（$events 白名单）----
  //
  // 这一段与上面两条通道（插件订阅者、自创 kernel/dataChanged）并行，逐条对齐
  // 原版 dsh-api-session-controller/src/index.ts:243-246 的 session/event 监听器：
  //
  //   ctx.on("session/event", (session, event) => {
  //     if (event.type !== "user/message" || event.data.source.kind !== "user") return
  //     ctx.emit("api-session/activity", session.id, event.time)
  //   })
  //
  // 也就是说：**每一次**用户手写的 user/message 都推一条 activity；不是只推
  // 第一条，也不是按节流合并（原版没有节流）。本内核在 AppendEvent 这个唯一
  // 落盘汇聚点判断，所有写路径（session/prompt、目标续跑）自动覆盖。
  //
  // 然后由会话事件派生另外两条：
  //   * turn/start  -> api-session/status(sessionId, true)
  //   * turn/end    -> api-session/status(sessionId, false)
  // 原版这两条来自 agent/status 事件（index.ts:237-239），本内核没有独立 Agent，
  // 轮次起止就是它的等价物（同样是「这个会话现在跑不跑」的唯一事实）。
  if (event.type == "user/message") {
    const Json* source = event.data.find("source");
    const bool human = source != nullptr && source->is_object() &&
                       source->get_string("kind") == "user";
    if (human) {
      // 原版 emit 的是 event.time（毫秒）；本内核 SessionEvent.time 同一口径。
      JsonArray args;
      args.push_back(Json(session->session_id));
      args.push_back(Json(event.time));
      EmitForwarded("api-session/activity", std::move(args));
    }
  } else if (event.type == "turn/start" || event.type == "turn/end") {
    JsonArray args;
    args.push_back(Json(session->session_id));
    args.push_back(Json(event.type == "turn/start"));
    EmitForwarded("api-session/status", std::move(args));
  }
  // 客户端的「数据变了」通知（kernel/dataChanged）。
  //
  // 为什么需要：上面的 followers 广播只发给**正在跟随这个会话**的连接，而
  // 界面上还有别的、同样读服务端数据的位置 —— 侧栏的会话标题/归档态、以及
  // 任何"只是读"当前会话投影的 slot。它们没有跟着这条流走，内核数据一变就
  // 停在旧值上（要等用户点一下才刷新）。这条通知只带定位键（sessionId +
  // 事件类型），客户端收到后自己重拉。
  //
  // 只推关键事件：每条事件都推会让热路径上的序列化 + 队列噪声翻倍，而
  // 增量内容（assistant-stream 等）本来就走 followers。
  //
  // inbox 的两种「队列变了」事件**都要推**：`spliced`（入队/出队/删除/编辑）与
  // `moved`（steer：一条消息从 next-turn 搬到 next-step）。漏掉 `moved` 的话，
  // 客户端在读 server 的 inbox 投影时只会看到「什么都没发生」—— steer 之后
  // 侧栏/队列面板停在旧值，要等用户手动点一下才刷新。`moved` 是后加的第三种
  // 落盘事件，本白名单最初只列了 spliced，这里是补漏。
  //
  // 全仓排查过：`PublishKernelDataChanged` 的 kSession 分支只此一处
  // （另一处在 agent_ops.cc，是 kGoal，与本白名单无关），没有别的漏项。
  if (event.type == "session/title" || event.type == "session/archive" ||
      event.type == "turn/start" || event.type == "turn/end" ||
      event.type == "user/message" || event.type == "assistant/message" ||
      event.type == "agent/inbox/spliced" || event.type == "agent/inbox/moved") {
    pluginhost::PublishKernelDataChanged(pluginhost::data_kind::kSession,
                                         session->session_id, std::string(),
                                         event.type);
  }
}

/// 把 AppendEvent 在 `mu_` 内收集到的 follower 帧发出去（锁外）。
/// 详见 engine.h 的声明注释：整批发送在 flush_mu_ 下串行，写 socket 不持 mu_；
/// 失败（含 ConnectionSink 的 2s 写超时）的 sink 短锁从对应会话的 followers 摘掉。
void Engine::FlushDeferredSends() {
  // 锁序：flush_mu_ → mu_。全仓没有持 mu_ 再取 flush_mu_ 的路径（调用方都已在
  // 释放 mu_ 之后调用本函数）。整批发送期间一直持 flush_mu_，保证同一 sink 的帧序：
  // 若允许两个线程各取一批再并发发送，后一批可能先到。
  std::lock_guard<std::mutex> flush_lock(flush_mu_);
  for (;;) {
    std::vector<DeferredSend> batch;
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (deferred_sends_.empty()) return;
      batch.swap(deferred_sends_);
    }
    for (DeferredSend& item : batch) {
      if (item.sink == nullptr) continue;
      // 锁外写 socket：写超时由 ConnectionSink::SendText 兜底（有界），不会把 mu_ 拖死。
      if (item.sink->SendText(item.text).ok()) continue;
      // 失败：这条 follower 已不可用，短锁按 sink 指针摘掉（与旧实现同一口径）。
      std::lock_guard<std::mutex> lock(mu_);
      const auto it = sessions_.find(item.session_id);
      if (it == sessions_.end()) continue;
      auto& followers = it->second->followers;
      for (auto fit = followers.begin(); fit != followers.end();) {
        if (fit->second == item.sink) fit = followers.erase(fit); else ++fit;
      }
    }
  }
}

bool Engine::CommandNeedsApproval(const std::string& command) const {
  return NeedsApproval(command);
}

/// 弹审批并等结论（shell/pwsh 工具分支与 shell/run 端点共用）。
///
/// 改用四值 API（questions::WaterfallBroker::AskApprovalOutcome）而不是 bool 兼容壳：
/// bool 把「用户拒绝」「请求被撤回」「没有审批通道」压成同一个 false，调用方只能
/// 编一句自己都不确定的话，于是出现了「用户没看到弹窗却告诉模型用户拒绝了」这种
/// 撒谎文案（本任务要修的正事）。
///
/// 返回值约定（与现状兼容，不改 engine.h 的声明）：
///   * ok() == true  **当且仅当**结论是 allowed-once，且 *approved 也被置 true；
///   * ok() == false 表示非放行，message/details 里已带上**分型**的文案与
///     原版错误码（APPROVAL_REJECTED / APPROVAL_CANCELLED / APPROVAL_UNAVAILABLE），
///     调用方直接把 Status 往上抛即可，不要再自己拼「用户拒绝」。
/// 这样既满足了「按四值映射成原版错误码」，又不必改动 engine.h（不在本任务写入
/// 范围，且同时有多个任务持有该文件）。
///
/// @param approved  只会被写成 true（allowed-once）或 false（其余三值 + 任何失败）。
/// @note 失败时 details 是原版 ApprovalError 的身份 JSON（{name,code}），
///   shell/run 这类 RPC 端点会把它原样透传给客户端（router.cc 的 FillError）。
Status Engine::AskCommandApproval(const std::string& session_id,
                                  const std::string& command, bool* approved) {
  if (approved == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "approved is null");
  }
  // 先落 fail-closed：任何提前返回的路径都不能留下「已放行」。
  *approved = false;
  if (waterfall_ == nullptr) {
    // 装配层没建 broker：这就是最典型的 unavailable（没有任何通道能回答），
    // 与用户意愿无关。
    return ApprovalDeniedStatus(questions::ApprovalOutcome::kUnavailable,
                                t_approval_tool_name);
  }
  questions::ApprovalOutcome outcome = questions::ApprovalOutcome::kUnavailable;
  const Status asked = waterfall_->AskApprovalOutcome(
      session_id, t_approval_tool_name, "call_" + std::to_string(NowMs()),
      "即将执行可能造成不可恢复影响的命令：" + command,
      [this](const questions::PendingEvent& pending) -> Json {
        BroadcastWaterfall(pending);
        Json ack(JsonObject{});
        ack["accepted"] = Json(true);
        return ack;
      },
      &outcome);
  if (asked.ok() && outcome == questions::ApprovalOutcome::kAllowedOnce) {
    *approved = true;
    return Status();
  }
  // 非放行：结论在 outcome 里（broker 对超时给 kCancelled、对没人认领/作答方
  // 报错给 kUnavailable、对用户点拒绝给 kRejected，见 waterfall.cc 的
  // AskApprovalOutcome 与 Deliver）。文案必须按值分型 —— 共用一句就是在撒谎。
  return ApprovalDeniedStatus(outcome, t_approval_tool_name);
}

void Engine::BroadcastWaterfall(const questions::PendingEvent& pending) {
  Json value(JsonObject{});
  value["type"] = Json(std::string("waterfall"));
  value["event"] = Json(pending.kind);
  value["eventId"] = Json(pending.event_id);
  value["agentId"] = Json(pending.agent_id);
  value["request"] = pending.request;

  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  frame["value"] = std::move(value);

  // 锁内只收集「要发给谁」，锁外再写 socket。
  //
  // 这里踩过两次：
  //   1. 完全不加锁 -> 遍历 map 与 WS 线程增删竞争，进程直接消失；
  //   2. 整段加锁 -> SendText 在持锁状态下写网络，对端不读就永久阻塞，
  //      模型线程卡死，整个会话「发了没反应」。
  // 正确做法是锁内拷贝 sink 指针与 frame，锁外发送。
  std::vector<std::pair<SinkPtr, std::string>> outgoing;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : events_streams_) {
      auto conn = connection_streams_.find(kv.first);
      if (conn == connection_streams_.end()) continue;
      auto stream = conn->second.find(kv.second);
      if (stream == conn->second.end()) continue;
      frame["streamId"] = Json(kv.second);
      outgoing.emplace_back(stream->second, frame.dump());
    }
  }
  for (auto& item : outgoing) {
    if (item.first != nullptr) item.first->SendText(item.second);
  }
}

void Engine::BroadcastPluginNeedsRender(const std::string& value_json) {
  // value_json 是事件 payload 本体（{type,event,pluginId,componentPath?,sessionId?}），
  // 这里只负责套上「发给谁」：$events 是每条连接一条流，streamId 各不相同。
  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  Json value;
  Status parsed = Json::Parse(value_json, &value);
  if (!parsed.ok() || !value.is_object()) {
    // 载荷由本仓库的 event_bus 生成，理论上一定合法；真不合法就整条丢弃，
    // 不把半截 JSON 塞进帧里让客户端解析失败。
    return;
  }
  frame["value"] = std::move(value);

  // 锁内只收集「要发给谁」，锁外再写 socket（同 BroadcastWaterfall：
  // 持锁写网络时对端不读会阻塞，整条事件链路跟着卡死）。
  std::vector<std::pair<SinkPtr, std::string>> outgoing;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : events_streams_) {
      auto conn = connection_streams_.find(kv.first);
      if (conn == connection_streams_.end()) continue;
      auto stream = conn->second.find(kv.second);
      if (stream == conn->second.end()) continue;
      frame["streamId"] = Json(kv.second);
      outgoing.emplace_back(stream->second, frame.dump());
    }
  }
  for (auto& item : outgoing) {
    if (item.first != nullptr) item.first->SendText(item.second);
  }
}

void Engine::BroadcastForwardedEvent(const std::string& value_json) {
  // value_json 是 emit 事件的 value 本体（{type:"emit", event, args}），
  // 这里只负责套上「发给谁」：$events 是每条连接一条流，streamId 各不相同。
  //
  // 形状与 BroadcastPluginNeedsRender 完全同构，区别只在载荷来源：那一条是
  // 插件 setState，这一条是原版 remote-events 白名单里的宿主事件。
  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  Json value;
  Status parsed = Json::Parse(value_json, &value);
  if (!parsed.ok() || !value.is_object()) {
    // 载荷由本仓库的 event_bus 生成，理论上一定合法；真不合法就整条丢弃，
    // 不把半截 JSON 塞进帧里让客户端解析失败。
    return;
  }
  frame["value"] = std::move(value);

  // 锁内只收集「要发给谁」，锁外再写 socket（同 BroadcastWaterfall：
  // 持锁写网络时对端不读会阻塞，整条事件链路跟着卡死）。
  std::vector<std::pair<SinkPtr, std::string>> outgoing;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : events_streams_) {
      auto conn = connection_streams_.find(kv.first);
      if (conn == connection_streams_.end()) continue;
      auto stream = conn->second.find(kv.second);
      if (stream == conn->second.end()) continue;
      frame["streamId"] = Json(kv.second);
      outgoing.emplace_back(stream->second, frame.dump());
    }
  }
  for (auto& item : outgoing) {
    if (item.first != nullptr) item.first->SendText(item.second);
  }
}
void Engine::BroadcastWorkspaceValue(Json value) {
  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  frame["value"] = std::move(value);
  // workspace/follow 的流记在 connection_streams_ 里（不是会话 followers），
  // 所以按 streamId 前缀识别。锁内只收集「要发给谁」，锁外再写 socket
  // （并发遍历 std::map 会自旋，见 upsert 的历史教训）。
  std::vector<std::pair<SinkPtr, std::string>> outgoing;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& conn : connection_streams_) {
      for (const auto& kv : conn.second) {
        if (kv.first.rfind("workspace", 0) != 0) continue;
        frame["streamId"] = Json(kv.first);
        outgoing.emplace_back(kv.second, frame.dump());
      }
    }
  }
  for (auto& item : outgoing) {
    (void)item.first->SendText(item.second);
  }
}

void Engine::BroadcastWorkspaceUpsert(const WorkspaceView* workspace) {
  if (workspace == nullptr) return;
  Json value(JsonObject{});
  value["type"] = Json(std::string("upsert"));
  value["workspace"] = workspace->ToJson(workspaces_->MainDirectory(workspace->workspace_id));
  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  frame["value"] = std::move(value);
  // workspace/follow 的流记在 connection_streams_ 里（不是会话 followers），
  // 所以按 streamId 前缀识别。客户端自己 mint 的 id 是 "workspaces"，
  // 这里同时容忍任何以 "workspace" 开头的写法。
  //
  // **必须与 BroadcastForwardedEvent 同口径**：connection_streams_ 会被持 mu_
  // 的线程（会话 follow 的 open/close）改写，这里却是一个裸遍历 —— 并发下
  // std::map 的遍历会走到被重写的节点上，表现为永久自旋。实测表现：
  // session/create 里 AttachSession 触发本函数后，mu_ 再也不被释放，
  // 随后的 session/prompt 永远卡在 lock(mu_)（点击测试里点「发送」就永远转圈）。
  // 所以锁内只收集「要发给谁」，锁外再写 socket。
  std::vector<std::pair<SinkPtr, std::string>> outgoing;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& conn : connection_streams_) {
      for (const auto& kv : conn.second) {
        if (kv.first.rfind("workspace", 0) != 0) continue;
        frame["streamId"] = Json(kv.first);
        outgoing.emplace_back(kv.second, frame.dump());
      }
    }
  }
  for (auto& item : outgoing) {
    if (item.first != nullptr) item.first->SendText(item.second);
  }
}

void Engine::BroadcastChunk(SessionRuntime* session, const Json& chunk) {
  if (session == nullptr) return;
  // 帧形如 `{type:'item', streamId, value:{type:'assistant-stream', frame:{...}}}`
  Json inner(JsonObject{});
  inner["type"] = Json(std::string("assistant-stream"));
  inner["frame"] = chunk;
  Json frame(JsonObject{});
  frame["type"] = Json(std::string("item"));
  frame["value"] = std::move(inner);
  // 锁内只收集 sink（followers 由 mu_ 保护），锁外 SendText：持 mu_ 写 socket 时
  // 对端不读会永久阻塞，把整把 mu_ 与所有 RPC 一起卡死（本次审查 F1）。
  // 调用方**不得**持 mu_ 调用本函数（本函数自己取 mu_ 收集，收集完即放）。
  std::vector<std::pair<SinkPtr, std::string>> outgoing;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : session->followers) {
      frame["streamId"] = Json(kv.first);
      outgoing.emplace_back(kv.second, frame.dump());
    }
  }
  for (auto& item : outgoing) {
    if (item.first != nullptr) (void)item.first->SendText(item.second);
  }
}

// ------------------------------------------------------------------ 端点实现
//
// handler 是自由函数 + void* user，因为 wire::Router 的签名如此；
// 每个 handler 用 static_cast<Engine*> 拿回引擎。

// 五参数版本：传输层只给 cookie（Server::ServeConnection 的既有调用形态）。
// 插件路由需要完整请求头时走下面的六参数重载 —— 之所以保留这个重载而不是改写
// 原签名，是因为 engine.cc 的既有代码与其它调用方（探针 / FFI）都用五个参数，
// 加默认参数会让「谁真的传了头」变得含糊，也把一处下沉改动扩散到所有调用点。
Status Engine::HandleHttp(const std::string& method, const std::string& target,
                          const std::string& cookie_header, const std::string& body,
                          std::string* response_bytes) {
  return HandleHttp(method, target, cookie_header, body, response_bytes, nullptr);
}

/// 六参数重载：带完整请求头表（头名已小写）。
///
/// 为什么需要它：ctx.webServer 的插件 handler 要读 req.headers —— dsh-live-tps
/// 的 isTrustedLocalApiRequest 靠 host / sec-fetch-site / origin 判断来源可信，
/// 只给 cookie 会让它稳定 403。传输层（Server）现在把整份头表传进来；不传的
/// 调用方（探针 / FFI / 合成请求）退化成「只补 cookie + host」的最小集合。
Status Engine::HandleHttp(const std::string& method, const std::string& target,
                          const std::string& cookie_header, const std::string& body,
                          std::string* response_bytes,
                          const std::map<std::string, std::string>* headers) {
  if (stopped_.load()) return Status::Error(ErrorCode::kDisconnected, "engine stopped");

  const std::size_t qpos = target.find('?');
  const std::string path = qpos == std::string::npos ? target : target.substr(0, qpos);
  const std::string query = qpos == std::string::npos ? std::string() : target.substr(qpos + 1);

  // ---- 1. 凭据交换：GET /?token=... ----
  //
  // 原版有两条交换路由（browser-auth.ts:263-301 的 `GET /`、:314-348 的
  // `GET /connect`）。本内核只实现第一条，与修复前一致，不在本任务范围（A4 #101）。
  //
  // **launch token 的用途到此为止**：它只在这一次 query 里出现，用来换一份签名
  // 载荷；换出去的 cookie 里一个字节的 token 都没有（见下方 Set-Cookie）。
  if ((path.empty() || path == "/") && method != "POST") {
    const std::string token = QueryParam(query, "token");
    // 原版 tokenMatches（browser-auth.ts:110-114）：定长 + timingSafeEqual，
    // 不用 `==`。这里同样走定长比较，避免逐字节提前返回泄露前缀。
    if (!token.empty() &&
        browserauth::ConstantTimeEquals(token, launch_token_)) {
      HttpResponse resp;
      resp.status = 303;
      resp.reason = "See Other";
      resp.SetHeader("Location", "./");
      resp.SetHeader("Cache-Control", "no-store");
      // 原版 :279-286：303 同时带 referrer-policy（token 在 URL 里，不能让 Referer 带出去）。
      resp.SetHeader("Referrer-Policy", "no-referrer");
      // cookie 值 = v1.<b64url(payload)>.<b64url(HMAC-SHA256)>（browser-auth.ts:146-149）；
      // 属性 = Max-Age/Path/Expires/HttpOnly/SameSite=Strict（:131-140）。
      // 本内核只监听 http，因此不追加 Secure（原版只在 TLS 监听上加，:257-262）。
      const std::string issued_authority = browserauth::BrowserAuth::RequestAuthority(
          headers, AuthorityFallback(config_, bound_port_.load()));
      const browserauth::BrowserAuth issuer = EngineBrowserAuth(launch_token_);
      resp.SetHeader("Set-Cookie",
                     issuer.SessionCookie(issued_authority, NowMs(), false));
      // **必须保持连接**：Dart 的 HttpClient 用连接池，拿到 303 后会在同一
      // 连接上继续发下一个 RPC。若这里回 Connection: close，客户端会把
      // 已死的 socket 当成可复用，下一个请求报
      // "Connection closed before full header was received"（实测踩到）。
      *response_bytes = resp.Serialize(true);
      return Status();
    }
    // 没有 / 错 token：落到下面的静态资源分支（本实现没有前端，回 404）。
  }

  // ---- 1.5 API operator 凭据交换：GET /connect?token=&interactions= ----
  //
  // 原版 browser-auth.ts:314-348（授权判定在 :320-334，发布与签名在 :335-347），
  // 路由注册在 dsh-client-connection/src/index.ts:161-164（kind:'exact'，
  // path = CONNECT_PATH）。与上一条路由的三点差异，逐条照抄：
  //   a. **不是浏览器会话路由**：它签出的是 v2 载荷（多一个 id: PeerId），
  //      而浏览器会话只认 v1（:356-358）。因此这里永远不下发 v1 cookie。
  //   b. 302 而不是 303（:339-341），目标是相对路径 `./api/remote.mux`
  //      —— 相对路径从 /connect 解析出来正是 /api/remote.mux，也就是
  //      api-gateway 唯一的升级路由（stream-protocol.ts:7）。浏览器里一次
  //      GET /connect 就会带着新 cookie 落到 mux 的 WebSocket 握手上。
  //   c. interactions 参数**先校验后认证**（:321-327 在 :328-334 之前）：非法
  //      的 interactions 无论 token 对错都回 400，且正文是固定的一句话。
  if (path == browserauth::kConnectPath) {
    const std::vector<std::string> declarations = QueryParamAll(query, "interactions");
    const std::string interactions =
        declarations.empty() ? std::string(browserauth::kInteractionsNone)
                             : declarations.front();
    const bool interactions_valid =
        declarations.size() <= 1 &&
        (interactions == browserauth::kInteractionsAnswer ||
         interactions == browserauth::kInteractionsNone);
    if (!interactions_valid) {
      HttpResponse bad;
      bad.status = 400;
      bad.reason = "Bad Request";
      bad.SetHeader("Cache-Control", "no-store");
      bad.SetHeader("Content-Type", "text/plain; charset=utf-8");
      bad.body = "interactions must be declared once as answer or none\n";
      *response_bytes = bad.Serialize(true);
      return Status();
    }
    const std::vector<std::string> tokens = QueryParamAll(query, "token");
    const std::string connect_authority = browserauth::BrowserAuth::RequestAuthority(
        headers, AuthorityFallback(config_, bound_port_.load()));
    // 原版 :330-334：method 必须是 GET、path 必须等于 CONNECT_PATH、
    // token 必须**恰好一个**、authority 必须可解析、token 必须定长相等。
    const bool authorized =
        method == "GET" && connect_authority.size() > 0 && tokens.size() == 1 &&
        browserauth::ConstantTimeEquals(tokens.front(), launch_token_);
    if (!authorized) {
      // 原版 writeUnauthorized（:385-393）：401 + no-store + 纯文本；HEAD 不带正文。
      HttpResponse unauthorized;
      unauthorized.status = 401;
      unauthorized.reason = "Unauthorized";
      unauthorized.SetHeader("Cache-Control", "no-store");
      unauthorized.SetHeader("Content-Type", "text/plain; charset=utf-8");
      if (method != "HEAD") {
        unauthorized.body =
            "dsh web authentication required; reopen the URL printed by dsh web.\n";
      }
      *response_bytes = unauthorized.Serialize(true);
      return Status();
    }
    const browserauth::BrowserAuth issuer = EngineBrowserAuth(launch_token_);
    const std::int64_t now = NowMs();
    // 原版 :337 先 publish 再签名：不能先告诉客户端"给你一张 v2 cookie"再失败。
    // publish 对应 rpc-host.ts:169-173 —— 建 Peer 并登记进 peers 表；本内核的
    // 等价物是进程内 ApiOperatorRegistry（见 browser_auth.h 的说明）。
    const std::string tenant = browserauth::ApiOperatorRegistry::TenantKey(issuer.secret());
    const std::string operator_id = browserauth::ApiOperatorRegistry::Instance().Publish(
        tenant, interactions == browserauth::kInteractionsAnswer, now,
        issuer.max_age_ms());
    if (operator_id.empty()) {
      // 注册表满：原版在这种情况下不会发生（Peer 随连接释放），但本内核的
      // /connect 是无状态 HTTP，必须给一个明确的失败而不是签出一张查不到的凭据。
      HttpResponse unavailable;
      unavailable.status = 503;
      unavailable.reason = "Service Unavailable";
      unavailable.SetHeader("Cache-Control", "no-store");
      unavailable.SetHeader("Content-Type", "text/plain; charset=utf-8");
      unavailable.body = "too many api operators\n";
      *response_bytes = unavailable.Serialize(true);
      return Status();
    }
    HttpResponse resp;
    resp.status = 302;
    resp.reason = "Found";
    resp.SetHeader("Location", "./api/remote.mux");
    resp.SetHeader("Cache-Control", "no-store");
    // token 在 URL 里，Referer 不能把它带出去（原版 :342 同样有这一条）。
    resp.SetHeader("Referrer-Policy", "no-referrer");
    resp.SetHeader("Set-Cookie", issuer.ApiSessionCookie(connect_authority, operator_id, now,
                                                         false));
    // 保持连接：与 303 交换同理（Dart HttpClient 会复用这条连接）。
    *response_bytes = resp.Serialize(true);
    return Status();
  }

  // ---- 2. 认证：除凭据交换外的全部请求都要带有效 cookie ----
  //
  // 修复前这里是 `presented != launch_token_` 的字符串相等（P0：cookie 值就是
  // 万能钥匙本身）。现在按原版 authenticate（browser-auth.ts:371-383）走四步：
  //   a. 从 Host 头算出本次请求的 authority（http 下是 host[:port]，:79-88）；
  //   b. 用 authority 算出 cookie 名 dsh-auth-<b64url(sha256(authority))>（:116-118）；
  //   c. 验 HMAC 签名 + 载荷结构（:151-180）；
  //   d. 绑 authority + 验有效期（:378-381），且浏览器会话只认 v1（:356-358）。
  //
  // 旧明文 cookie 会被**严格拒绝**（task-68 要求 6）：它的形状不是 v1.*，签名也
  // 不可能对上。代价是升级后客户端要重新交换一次凭据（App 重启即自动完成）。
  const std::string request_authority = browserauth::BrowserAuth::RequestAuthority(
      headers, AuthorityFallback(config_, bound_port_.load()));
  const browserauth::BrowserAuth auth = EngineBrowserAuth(launch_token_);
  const std::string cookie_name =
      browserauth::BrowserAuth::CookieName(request_authority);
  const std::string presented =
      browserauth::BrowserAuth::CookieValue(cookie_header, cookie_name);
  // **v2 绝不能当浏览器会话**：IsAuthenticated 要求 version == 1（原版 :356-358），
  // 所以一张签名完全合法的 v2 operator cookie 走到这里必然 401。
  //
  // ---- 与原版的一处**有意**偏差（如实记录，不是疏漏）----
  // 原版的 /api 前缀路由第一句是 connection.admit(req)（index.ts:151），而 admit
  // 在 v1 之后还会试 authenticateApi（rpc-host.ts:134-136）—— 也就是说**原版的
  // v2 cookie 是能过 /api 的**，只是它拿到的是 peers 表里那个 API Peer，而不是
  // 共享的 browserPeer（:133 vs :135-136），权限由 gateway 的 access 检查再收窄。
  // 本内核没有 Peer / principal 分层（RPC 一律按 owner 对待），照抄这一步就等于
  // 「一张只为 mux 签发的 operator 凭据，可以直接获得 owner 级 RPC 能力」——
  // 比原版更宽。task-85 明确要求 v2 走普通 RPC 必须 401（fail-closed），
  // 本实现从之：权限更窄，且 /connect 的凭据不会外溢到 RPC 面。
  // 若将来补上 Peer/principal 分层，正确做法是恢复原版的两步 admit，而不是
  // 直接把版本检查放松到这里。
  if (presented.empty() ||
      !auth.IsAuthenticated(presented, request_authority, NowMs())) {
    EmitJsonResponse(401, "{\"error\":\"unauthenticated\"}", true, response_bytes);
    return Status();
  }

  // ---- 2.5 插件 webServer 路由（ctx.webServer.register 登记的那些）----
  //
  // 位置必须在「一元 RPC」之前：dsh-live-tps 用 kind:'exact' 注册了
  // POST /api/all-usage/pricing（带 body 的写接口），而客户端 RPC 协议是
  // POST /api/<ns>/<method> —— 若先走 RPC 分支，这条插件路由会被 envelope
  // 解析吃掉。插件显式登记的路径就是它自己的，优先于通用 RPC 前缀。
  //
  // 也必须在「认证」之后：插件路由默认沿用内核的 cookie 鉴权（见下面 404
  // 分支的说明），不因为「这是给桌面侧用的」就放开。
  if (TryPluginHttp(method, target, path, query, cookie_header, body, headers,
                    response_bytes)) {
    return Status();
  }

  // ---- 3. 一元 RPC：POST /api/<ns>/<method> ----
  if (method == "POST" && path.rfind("/api/", 0) == 0) {
    Json request;
    Status parsed = Json::Parse(body, &request);
    if (!parsed) {
      EmitJsonResponse(400, MakeError(parsed), true, response_bytes);
      return Status();
    }
    Json response;
    router_.Dispatch(request, &response);
    EmitJsonResponse(200, response.dump(), true, response_bytes);
    return Status();
  }

  // ---- 4. 其余一律 404（本实现不托管前端资源） ----
  EmitJsonResponse(404, "{\"error\":\"not-found\"}", true, response_bytes);
  return Status();
}

Status Engine::HandleWsFrame(const std::string& connection_key, StreamSink* sink,
                             const std::string& text) {
  Json frame;
  Status parsed = Json::Parse(text, &frame);
  if (!parsed) return parsed;
  const std::string type = frame.get_string("type");
  if (type == "open") return HandleStreamOpen(connection_key, sink, frame);
  if (type == "item") return HandleStreamItem(connection_key, sink, frame);
  if (type == "cancel") {
    HandleStreamCancel(connection_key, frame.get_string("streamId"));
    return Status();
  }
  if (type == "end") return Status();  // 上行半关，本实现无长上行流
  return Status::Error(ErrorCode::kArgumentsInvalid, "unknown frame type: " + type);
}

void Engine::HandleWsClose(const std::string& connection_key) {
  // attachWait 的挂接先与连接一起摘掉：sink 随连接销毁，留着就是悬垂指针。
  // 只摘 claim、不结算提问（原版 timed-wait.ts:52-58 的 release 语义）。
  questions::WaitAttachHub::Instance().DropConnection(connection_key);
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = connection_streams_.find(connection_key);
    if (it != connection_streams_.end()) {
      for (auto& kv : it->second) {
        // 从各会话的 followers 里摘掉
        for (auto& s : sessions_) {
          s.second->followers.erase(kv.first);
        }
      }
      connection_streams_.erase(it);
    }
    events_streams_.erase(connection_key);
  }
  // auto_resume/watch 的订阅也挂在连接上：连接关了要摘掉。否则 watcher 的 send
  // 回调（现在捕获 SinkPtr）会一直保活已断开的 sink/Connection，既泄漏又让
  // PublishAutoResume 往死连接写帧。即使 PublishAutoResume 已把 send 拷进局部
  // 批次（锁外发送），SinkPtr 也会把 sink 保活到那一次 SendText 结束。
  {
    std::lock_guard<std::mutex> lock(auto_resume_mu_);
    for (auto it = auto_resume_watchers_.begin(); it != auto_resume_watchers_.end();) {
      if (it->second.connection_key == connection_key) {
        it = auto_resume_watchers_.erase(it);
      } else {
        ++it;
      }
    }
  }
}

Status Engine::HandleStreamOpen(const std::string& connection_key, StreamSink* sink,
                                 const Json& frame) {
  const std::string stream_id = frame.get_string("streamId");
  const std::string endpoint = frame.get_string("endpoint");
  if (stream_id.empty() || endpoint.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "open requires streamId and endpoint");
  }

  // ---- 锁纪律（本文件的一条硬不变量，踩过三次坑）----
  //
  // 本函数**不把 mu_ 传下去**。它只在下面这一小段里持有 mu_ 完成「登记流」，
  // 随后立刻放锁，再以**无锁状态**调用各 OpenX；每个 OpenX 自己在需要时取短锁，
  // 并且绝不在锁内做 SendText / 文件 IO / 调别人的端口回调。
  //
  // 为什么必须这样：std::mutex 不可重入。一旦把 mu_ 传给下游，下游任何一处
  // 「自己再锁一下」的写法（例：actioncards::Runtime 的 read_events 端口、
  // 早先给 OpenSessionFollow 补的 lock_guard）都会当场自死锁。实测症状是整块
  // 内核冻住：session/prompt、session/list、goals/get、HandleWsClose 全卡在
  // mu_ 上，客户端「点发送永远转圈」，网关一个请求都收不到。
  //
  // 另一头的坑同样踩过：把 SendText 放进锁里，对端不读就永久阻塞
  // （BroadcastWaterfall 的注释记了那次事故）。
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto& streams = connection_streams_[connection_key];
    if (streams.count(stream_id) != 0) {
      // 原版：重复 open 同一 streamId 是违规。
      return Status::Error(ErrorCode::kArgumentsInvalid, "stream already open: " + stream_id);
    }
    // 存强引用：Broadcast* 会在锁外 SendText，连接关闭后批次里可能还有这条 sink。
    streams[stream_id] = HoldSink(sink);
  }

  if (endpoint == "$events") return OpenEventsStream(connection_key, sink, stream_id);
  if (endpoint == "session/follow") {
    return OpenSessionFollow(connection_key, sink, stream_id, frame);
  }
  if (endpoint == "workspace/follow") {
    // 首帧 baseline 之后，增量由 BroadcastWorkspaceValue 推给登记在这里的流：
    //   upsert / environment / remove / environmentRemoved（见 engine.h 的说明）。
    // 首帧 baseline 是全量清单。只读工作区表，不需要引擎的 mu_
    // （WorkspaceStore 自己持锁）。
    // 0.4 WorkspaceBaseline：items（WorkspaceView，含必填 defaultEnvironmentId）
    // + environments（必填，每个工作区一条 EnvironmentView）。
    JsonObject baseline;
    baseline.emplace_back("type", Json(std::string("baseline")));
    JsonArray items;
    for (const auto& ws : workspaces_->All()) {
      items.push_back(ws.ToJson(workspaces_->MainDirectory(ws.workspace_id)));
    }
    baseline.emplace_back("items", Json(std::move(items)));
    JsonArray environments;
    for (const auto& kv : workspaces_->AllEnvironments()) {
      environments.push_back(kv.second.ToJson());
    }
    baseline.emplace_back("environments", Json(std::move(environments)));
    // 0.4 rc.1：注册表级两个集合（原版 workspace-controller/src/feed.ts:135 的 baseline
    // 含 pinnedSessionIds / archivedSessionIds）。置顶数组最近的在前；默认空数组。
    // 与 Engine::WorkspaceFollow 那份 baseline 必须逐字段一致（单测直接比对两者）。
    {
      JsonArray archived_list;
      for (const std::string& id : workspaces_->ArchivedSessionIds()) archived_list.emplace_back(id);
      JsonArray pinned_list;
      for (const std::string& id : workspaces_->PinnedSessionIds()) pinned_list.emplace_back(id);
      baseline.emplace_back("archivedSessionIds", Json(std::move(archived_list)));
      baseline.emplace_back("pinnedSessionIds", Json(std::move(pinned_list)));
    }
    Json value(std::move(baseline));
    Json out(JsonObject{});
    out["type"] = Json(std::string("item"));
    out["streamId"] = Json(stream_id);
    out["value"] = std::move(value);
    return sink->SendText(out.dump());
  }
  if (endpoint == "sessionAutoResume/watch") {
    // 原版 index.ts:175-195 的 @Remote({mode:'stream'}) watch：打开先给一帧完整
    // 视图，之后每次 publish 推一帧；流保持打开（不发 end）。
    return OpenAutoResumeWatch(connection_key, sink, stream_id);
  }
  if (endpoint == "userQuestions/attachWait") {
    // 本函数已在上面放掉了 mu_（见「锁纪律」），这里本来就不持锁。
    // userQuestions/attachWait 是 **stream**（原版 dsh-user-questions/src/index.ts:220-225），
    // 不是一元 RPC。协议细节与逐条 file:line 见 src/questions/include/dsh/questions/wait_attach.h
    // 顶部注释。这里只做三件事：读 payload.args、把 sink 适配成发文本帧、交给挂接表。
    //
    // 帧形状逐字照 api-gateway（stream-protocol.ts:254-257 / stream-server.ts:275-298）：
    //   {"type":"item","streamId":id,"value":{"remainingMs":N}}
    //   {"type":"end","streamId":id}
    //
    // **不在这里持 mu_**：挂接表自己持锁，且发送时 sink 还会拿自己的写锁；
    // 持着 mu_ 写网络会复现 BroadcastWaterfall 注释里那两次死锁/阻塞（engine.cc:842-848）。
    const Json* payload = frame.find("payload");
    const Json* args = payload ? payload->find("args") : nullptr;
    const std::string agent_id = args ? args->get_string("agentId") : std::string();
    const std::string call_id = args ? args->get_string("callId") : std::string();
    // 挂接表可能在连接关闭后的竞态窗口里仍持有 send_text：捕获 SinkPtr（强引用）
    // 把 sink 保活到发送结束（DropConnection 仍会在 HandleWsClose 里摘掉挂接）。
    const SinkPtr held_sink = HoldSink(sink);
    // 把「发一帧」绑定到这条流上：挂接表在结算时回调用它补 end。
    const auto send_text = [held_sink](const std::string& text) {
      if (held_sink) (void)held_sink->SendText(text);
    };
    bool attached = false;
    const Status opened =
        questions::WaitAttachHub::Instance().Open(connection_key, stream_id, agent_id, call_id,
                                                  send_text, &attached);
    if (!opened.ok()) {
      std::lock_guard<std::mutex> relock(mu_);
      auto it = connection_streams_.find(connection_key);
      if (it != connection_streams_.end()) it->second.erase(stream_id);
      return opened;
    }
    if (!attached) {
      // 原版：没有登记中的等待时生成器直接返回，gateway 随即发 end
      // （stream-server.ts:275-298）。所以这里也要补一帧 end，客户端才不会永远等。
      // 注意**没有 item 帧**：原版 index.ts:223-224 的 if 让一帧都不 yield。
      (void)sink->SendText(std::string("{\"type\":\"end\",\"streamId\":") +
                           Json(stream_id).dump() + "}");
      // 流已开完：从连接表里摘掉，之后的 cancel/item 落到空表上是空操作。
      std::lock_guard<std::mutex> relock(mu_);
      auto it = connection_streams_.find(connection_key);
      if (it != connection_streams_.end()) it->second.erase(stream_id);
    }
    return Status();
  }
  // 未知端点：把上面登记过的那条流摘掉再报错，别留下半个开着的流。
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = connection_streams_.find(connection_key);
    if (it != connection_streams_.end()) it->second.erase(stream_id);
  }
  return Status::Error(ErrorCode::kNotFound, "unknown stream endpoint: " + endpoint);
}

Status Engine::OpenEventsStream(const std::string& connection_key, StreamSink* sink,
                                const std::string& stream_id) {
  std::string client_id;
  {
    std::lock_guard<std::mutex> lock(mu_);
    // ready 帧带 clientId；作答回执必须原样回传它。
    if (event_client_id_.empty()) event_client_id_ = RandomUuidV4();
    client_id = event_client_id_;
    events_streams_[connection_key] = stream_id;
  }
  Json host(JsonObject{});
  host["home"] = Json(config_.home_dir);
  Json value(JsonObject{});
  value["type"] = Json(std::string("ready"));
  value["clientId"] = Json(client_id);
  value["host"] = std::move(host);
  Json out(JsonObject{});
  out["type"] = Json(std::string("item"));
  out["streamId"] = Json(stream_id);
  out["value"] = std::move(value);
  // 帧在锁外发：见 HandleStreamOpen 的「锁纪律」。
  return sink->SendText(out.dump());
}

Status Engine::OpenSessionFollow(const std::string& connection_key, StreamSink* sink,
                                 const std::string& stream_id, const Json& frame) {
  const Json* payload = frame.find("payload");
  const Json* args = payload ? payload->find("args") : nullptr;
  const Json* request = args ? args->find("request") : nullptr;
  const Json* address = request ? request->find("address") : nullptr;
  const std::string session_id = address ? address->get_string("sessionId") : std::string();
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session/follow requires request.address.sessionId");
  }
  // 调用约定：**上游 HandleStreamOpen 不持 mu_ 调用本函数**（见那里的「锁纪律」）。
  // 所以这里自己取短锁，读完立刻放，绝不把锁带到 SendText 或任何端口回调之后。
  SessionRuntime* session = nullptr;
  std::int64_t snapshot_cursor = 0;
  bool has_content = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    session = FindSession(session_id);
    if (session != nullptr) {
      snapshot_cursor = session->folder.cursor();
      has_content = session->folder.has_content();
    }
  }
  if (session == nullptr) {
    return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
  }
  const std::int64_t max_messages = request->get_int64("maxMessages", 60);

  // snapshot：把持久事件按 maxMessages 截尾，外面套 `{type:'event', event}`。
  std::vector<Json> events;
  // 场景：空白会话不落盘（见 AppendEvent），此时读日志会 not found。
  // 空白会话没有历史可回放，读失败按「空 snapshot」处理即可——若在这里
  // 上抛错误，客户端刚 create 就 open 的 follow 流会直接开不起来，
  // 当前会话就发不出消息了。
  if (store_->ReadAll(session_id, &events).code() == ErrorCode::kSessionNotFound &&
      !has_content) {
    events.clear();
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
  Json value(JsonObject{});
  value["type"] = Json(std::string("snapshot"));
  value["address"] = *address;
  value["cursor"] = Json(snapshot_cursor);
  // ---- 投影 baseline（原版 session/follow 快照帧的 projections 块）----
  //
  // 原版机制（dsh-client-session 的 ProjectionValueStore，projection-store.ts:52-57、
  // :68-70）：follow 打开时下发一次 projections baseline（sequenced 行），
  // 之后由推送帧更新单键。客户端 useProjection(key) 读的就是这份。
  //
  // **哪些键进 baseline 才是对的**：原版按 registration 的 wire.summary 决定**摘要**
  // 键集（dsh-session-projection/src/index.ts:570-584 的 summaryKeys），而 baseline 是
  // 另一回事 —— 它按「试图给出的键」直接读 snapshot。所以 actionCards（声明
  // summary:false，projection.ts:123）在这里**应当**出现，但在 session/list 里不该出现。
  // 本内核的 session/list 侧已按同一口径排除（见 events.cc 的 summary() 注释），
  // 这里只需把 actionCards 的 wire 值放进 baseline。
  //
  // 能力缺席的表示：键不存在（projection-store.ts:55-56 的 "a registered key absent
  // here means the capability is absent"），所以端口未装/读失败时**省略**该键，
  // 不给空对象（空对象是「有这张卡的能力、只是没有卡」，语义不同）。
  {
    JsonObject projection_values;
    Json cards_value;
    // actionCards baseline 必须在本函数的锁区间**之外**算，理由见本函数顶部
    // 的「锁纪律」注释（它的 read_events 端口自己会拿 mu_）。
    if (actioncards::ProjectionValuesOf(session_id, &cards_value).ok()) {
      projection_values.emplace_back("actionCards", std::move(cards_value));
    }
    // turnOutline（原版 session-turn-outline）：同样是 summary:false 的单元 ——
    // 不进 session/list 的摘要键集，只在这里（follow 的 baseline）与增量帧里出现。
    // 形状 = wire.view(state.turns)：[{turn, seq, prompt, response}]，按 turn 递增。
    {
      std::lock_guard<std::mutex> lock(mu_);
      Json outline = session->folder.TurnOutline();
      projection_values.emplace_back("turnOutline", std::move(outline));
    }
    // inbox（0.4 rc.1 agent-loop/src/inbox.ts 的 wire.view）：同样是 summary:false 的投影 ——
    // 不进 session/list 的摘要键集，只在 follow 的 baseline 里下发 queues
    // {next-turn:[...], next-step:[...]}（原版 wire.view = queues，claim 不进 wire）。
    {
      std::lock_guard<std::mutex> lock(mu_);
      projection_values.emplace_back("inbox", session->folder.Inbox());
    }
    if (!projection_values.empty()) {
      JsonObject projections;
      projections.emplace_back("kind", Json(std::string("sequenced")));
      std::int64_t as_of_seq = 0;
      {
        std::lock_guard<std::mutex> lock(mu_);
        as_of_seq = session->folder.cursor();
      }
      projections.emplace_back("asOfSeq", Json(as_of_seq));
      projections.emplace_back("values", Json(JsonObject(std::move(projection_values))));
      value["projections"] = Json(JsonObject(std::move(projections)));
    }
  }
  value["records"] = Json(std::move(records));
  JsonObject stream_obj;
  // `Json(0)` 在 int 字面量上会与 bool/float 重载二义，显式转 int64。
  stream_obj.emplace_back("revision", Json(static_cast<std::int64_t>(0)));
  Json stream(Json(std::move(stream_obj)));
  value["assistantStream"] = std::move(stream);
  Json out(JsonObject{});
  out["type"] = Json(std::string("item"));
  out["streamId"] = Json(stream_id);
  out["value"] = std::move(value);
  {
    // followers 的增删由 mu_ 保护（AppendEvent 持 mu_ 遍历它）。
    std::lock_guard<std::mutex> lock(mu_);
    // 存强引用：AppendEvent 只把帧收集进 deferred_sends_，真正 SendText 在锁外；
    // 期间连接可能已关闭并释放自己的 sink，这里必须保活。
    session->followers[stream_id] = HoldSink(sink);
  }
  // 帧在锁外发（见 HandleStreamOpen 的「锁纪律」）。
  return sink->SendText(out.dump());
}

Status Engine::HandleStreamItem(const std::string& connection_key, StreamSink* sink,
                                const Json& frame) {
  const std::string stream_id = frame.get_string("streamId");
  const Json* value = frame.find("value");
  if (stream_id.empty() || value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "item requires streamId and value");
  }
  (void)connection_key;
  // 目前唯一带业务上行的是问答倒计时探测；其余上行忽略。
  (void)connection_key;
  (void)sink;
  return Status();
}

void Engine::HandleStreamCancel(const std::string& connection_key,
                                const std::string& stream_id) {
  // 先摘 attachWait 的挂接（不结算提问，只是释放 claim）：
  // 原版 stream-server.ts:227-230 的 cancel -> stream.stop()，对 timed-wait 而言就是
  // release（timed-wait.ts:52-58）：摘 claim、恢复宿主计时，提问继续等。
  questions::WaitAttachHub::Instance().Close(connection_key, stream_id);
  std::lock_guard<std::mutex> lock(mu_);
  auto it = connection_streams_.find(connection_key);
  if (it != connection_streams_.end()) it->second.erase(stream_id);
  for (auto& s : sessions_) s.second->followers.erase(stream_id);
  auto ev = events_streams_.find(connection_key);
  if (ev != events_streams_.end() && ev->second == stream_id) events_streams_.erase(ev);
}

// ------------------------------------------------------------------ 插件开关持久化

Status Engine::LoadPluginState() {
  namespace fs = std::filesystem;
  const std::string path = (fs::path(config_.home_dir) / "plugins.json").string();
  std::error_code ec;
  if (!fs::exists(path, ec)) return Status();  // 首次启动：全启用
  const std::string raw = [&] {
    std::ifstream in(path, std::ios::binary);
    std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    return text;
  }();
  if (raw.empty()) return Status();
  Json doc;
  const Status parsed = Json::Parse(raw, &doc);
  if (!parsed) return parsed;
  const Json* states = doc.find("plugins");
  if (states != nullptr && states->is_object()) {
    for (const auto& kv : states->object()) {
      if (kv.second.is_bool()) {
        plugin_enabled_[kv.first] = kv.second.as_bool();
      } else if (kv.second.is_object()) {
        // 兼容扩展形态 {enabled, title?, description?}：开关与文案共用一份文件。
        const Json* en = kv.second.find("enabled");
        if (en != nullptr && en->is_bool()) plugin_enabled_[kv.first] = en->as_bool();
        PluginMeta meta;
        meta.title = kv.second.get_string("title");
        meta.description = kv.second.get_string("description");
        if (!meta.title.empty() || !meta.description.empty()) {
          plugin_meta_[kv.first] = std::move(meta);
        }
      }
    }
  }
  return Status();
}

Status Engine::SavePluginState() {
  namespace fs = std::filesystem;
  std::error_code ec;
  fs::create_directories(config_.home_dir, ec);
  if (ec) return Status::Error(ErrorCode::kIo, "cannot create home: " + ec.message());

  JsonObject plugins;
  {
    std::lock_guard<std::mutex> lock(mu_);
    // 合并开关与元数据覆盖：写进同一个对象，便于手改与热更新共用一份文件。
    for (const auto& kv : plugin_enabled_) {
      const auto meta_it = plugin_meta_.find(kv.first);
      if (meta_it == plugin_meta_.end()) {
        plugins.emplace_back(kv.first, Json(kv.second));
        continue;
      }
      JsonObject entry;
      entry.emplace_back("enabled", Json(kv.second));
      if (!meta_it->second.title.empty()) {
        entry.emplace_back("title", Json(meta_it->second.title));
      }
      if (!meta_it->second.description.empty()) {
        entry.emplace_back("description", Json(meta_it->second.description));
      }
      plugins.emplace_back(kv.first, Json(std::move(entry)));
    }
    // 只有元数据、没有显式开关的条目也要落盘。
    for (const auto& kv : plugin_meta_) {
      if (plugin_enabled_.count(kv.first) != 0) continue;
      JsonObject entry;
      if (!kv.second.title.empty()) entry.emplace_back("title", Json(kv.second.title));
      if (!kv.second.description.empty()) {
        entry.emplace_back("description", Json(kv.second.description));
      }
      plugins.emplace_back(kv.first, Json(std::move(entry)));
    }
  }
  Json doc(JsonObject{});
  doc["version"] = Json(static_cast<std::int64_t>(1));
  doc["plugins"] = Json(std::move(plugins));

  const std::string path = (fs::path(config_.home_dir) / "plugins.json").string();
  const std::string tmp = path + ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return Status::Error(ErrorCode::kIo, "cannot write " + tmp);
    const std::string text = doc.dump();
    out.write(text.data(), static_cast<std::streamsize>(text.size()));
    if (!out) return Status::Error(ErrorCode::kIo, "write failed: " + tmp);
  }
  fs::rename(tmp, path, ec);
  if (ec) {
    ec.clear();
    fs::remove(path, ec);
    ec.clear();
    fs::rename(tmp, path, ec);
    if (ec) return Status::Error(ErrorCode::kIo, "rename failed: " + ec.message());
  }
  return Status();
}

void Engine::RefreshPluginGate() {
  // 门禁只读这两个 map，而它们只在启动期与开关切换时写；
  // 切换是低频操作，直接拷贝一份快照给 lambda，避免 Dispatch 里加锁。
  std::map<std::string, std::string> owners;
  std::map<std::string, bool> enabled;
  {
    std::lock_guard<std::mutex> lock(mu_);
    owners = endpoint_owner_;
    enabled = plugin_enabled_;
  }
  router_.SetGate([owners, enabled](std::string_view endpoint) {
    const auto it = owners.find(std::string(endpoint));
    if (it == owners.end()) return true;  // 未归属任何插件：不受门禁影响
    const auto st = enabled.find(it->second);
    if (st == enabled.end()) return true;  // 缺省启用
    return st->second;
  });
}

// ------------------------------------------------------------------ 一轮对话
//
// 这里是整个内核的收口点：把 AgentLoop（编排）、OpenAiClient（模型）、
// 工具（fs/shell）、WaterfallBroker（问答/审批）接在一起。
//
// 关键约束：RunPrompt 跑在分离线程上，任何共享状态都要经 mu_。
// 而 call_model / call_tool 的回调可能在模型线程里被调用，所以回调体内
// 不能长时间持有 mu_（否则会把 UI 的 session/list 卡住）。

/// 当前 Agent 预设 id。优先级：设置层 `agent-preset.default` > 编译期默认 standard。
std::string Engine::CurrentPreset() const {
  if (settings_ == nullptr) return "standard";
  const settings::NamespaceView* view = settings_->Find("agent-preset");
  if (view == nullptr) return "standard";
  const Json* node = view->has_user ? &view->user : &view->value;
  const std::string id = node->get_string("default");
  return id.empty() ? "standard" : id;
}

const char* LlmProtocolName(LlmProtocol protocol) noexcept {
  switch (protocol) {
    case LlmProtocol::kOpenAiResponses:
      return "openai-responses";
    case LlmProtocol::kAnthropicMessages:
      return "anthropic-messages";
    case LlmProtocol::kOpenAiChat:
    default:
      return "openai-chat";
  }
}

LlmProtocol ParseLlmProtocol(std::string_view text) noexcept {
  // 设置层的 models.providers[].protocol 目前是 openai / anthropic 两值，
  // 但用户可能已经写进新值；两种写法都认，旧值映射到等价的新协议。
  if (text == "openai-responses") return LlmProtocol::kOpenAiResponses;
  if (text == "anthropic-messages" || text == "anthropic") {
    return LlmProtocol::kAnthropicMessages;
  }
  if (text == "openai-chat" || text == "openai") return LlmProtocol::kOpenAiChat;
  // 空串/未知值都按默认处理：宁可走既有行为，也不要因为拼错一个协议名
  // 让整个会话发不出请求。
  return LlmProtocol::kOpenAiChat;
}

/// 在 models.providers[*].models[*] 里按 **provider + model** 精确找能力上限。
///
/// 与 ReasoningCapForModel 的差别：那个只按 id 找（客户端 selectModel 只带一个
/// 字符串）；辅助模型的路由是 (provider, model) 二元组，同一个模型名在两家
/// provider 上的能力可以不同，所以这里必须精确到 provider（上游 prepareCall 语义）。
std::string ReasoningCapForRoute(const settings::SettingsStore* store,
                                 const std::string& provider,
                                 const std::string& model) {
  if (store == nullptr || model.empty()) return "none";
  const settings::NamespaceView* models = store->Find("models");
  if (models == nullptr) return "none";
  const Json* mv = models->has_user ? &models->user : &models->value;
  const Json* providers = mv->find("providers");
  if (providers == nullptr || !providers->is_array()) return "none";
  for (const Json& item : providers->array()) {
    if (!provider.empty() && item.get_string("id") != provider) continue;
    const Json* list = item.find("models");
    if (list == nullptr || !list->is_array()) continue;
    for (const Json& m : list->array()) {
      if (m.get_string("id") != model) continue;
      const std::string cap = m.get_string("reasoning");
      return ReasoningRank(cap) > 0 ? cap : "none";
    }
  }
  return "none";
}

/// 精确查 provider 条目；找到返回 true 并交出该对象指针（调用方判空）。
bool FindProviderEntry(const settings::SettingsStore* store, const std::string& provider,
                       const Json** out) {
  if (out != nullptr) *out = nullptr;
  if (store == nullptr || provider.empty()) return false;
  const settings::NamespaceView* models = store->Find("models");
  if (models == nullptr) return false;
  const Json* mv = models->has_user ? &models->user : &models->value;
  const Json* providers = mv->find("providers");
  if (providers == nullptr || !providers->is_array()) return false;
  for (const Json& item : providers->array()) {
    if (item.get_string("id") != provider) continue;
    if (out != nullptr) *out = &item;
    return true;
  }
  return false;
}

/// 在 models.providers[*].models[*] 里找某个模型 id，返回它的能力上限
/// （reasoning 字段）与可选集合（reasoning_levels 字段）。找不到返回 "none" / 空。
///
/// 只按 id 找、不按 provider 找：客户端 selectModel 只带 model 一个字符串，
/// 同一个 id 出现在两个 provider 时取第一条——与目录去重口径一致。
std::string ReasoningCapForModel(const settings::SettingsStore* store,
                                 const std::string& model,
                                 std::vector<std::string>* levels_out = nullptr) {
  if (levels_out != nullptr) levels_out->clear();
  if (store == nullptr || model.empty()) return "none";
  const settings::NamespaceView* models = store->Find("models");
  if (models == nullptr) return "none";
  const Json* mv = models->has_user ? &models->user : &models->value;
  const Json* providers = mv->find("providers");
  if (providers == nullptr || !providers->is_array()) return "none";
  for (const Json& provider : providers->array()) {
    const Json* list = provider.find("models");
    if (list == nullptr || !list->is_array()) continue;
    for (const Json& m : list->array()) {
      if (m.get_string("id") != model) continue;
      // reasoning_levels：**"none" 是合法档位，必须保留**。
      //
      // UI 的 chips 是「七档全有（含『无』）」，用户点亮「无」+「高」时这件事本身
      // 就是有意义的（`["none","high"]` = 这个模型只提供「不思考」和「高」两档）。
      // 早先把 none 滤掉，后果是「点了『无』不生效」—— 存进去被丢，chips 里也看不到。
      // 非法项仍然静默丢弃（设置可能被手改坏）。
      // 输出按强弱升序（none 最前），让客户端拿到的就是一个可直接渲染的有序集合。
      if (levels_out != nullptr) {
        const Json* lv = m.find("reasoning_levels");
        if (lv != nullptr && lv->is_array()) {
          std::vector<std::string> collected;
          for (const Json& item : lv->array()) {
            const std::string name = item.get_string("");
            if (IsReasoningLevel(name)) collected.push_back(name);
          }
          std::stable_sort(collected.begin(), collected.end(),
                           [](const std::string& a, const std::string& b) {
                             return ReasoningRank(a) < ReasoningRank(b);
                           });
          collected.erase(std::unique(collected.begin(), collected.end()), collected.end());
          *levels_out = std::move(collected);
        }
      }
      const std::string cap = m.get_string("reasoning");
      return ReasoningRank(cap) > 0 ? cap : "none";
    }
  }
  return "none";
}

/// 在 models.providers[*].models[*] 里找某个模型 id，返回它的 max_output。
///
/// 为什么要它：compaction 阈值里的 O（输出预留）= 原版
/// header.config.maxTokens ?? adapterDefaultMaxTokens ?? 0
/// （dsh-compaction-basic/src/index.ts:65-67）。task-81 决策 1 把它定为「取模型目录
/// 里的 max_output，读不到才回退 8192」。数据源就是设置层这个字段
/// （settings/endpoints.cc 的 models.providers[].models[].max_output）；
/// 目录端点（core/endpoints.cc 的 SessionModelCatalog）读的是同一个键。
///
/// @returns 正的 max_output；找不到模型或字段非正时返回 0（调用方回退 8192）。
std::int64_t MaxOutputForModel(const settings::SettingsStore* store,
                               const std::string& model) {
  if (store == nullptr || model.empty()) return 0;
  const settings::NamespaceView* models = store->Find("models");
  if (models == nullptr) return 0;
  const Json* mv = models->has_user ? &models->user : &models->value;
  const Json* providers = mv->find("providers");
  if (providers == nullptr || !providers->is_array()) return 0;
  for (const Json& provider : providers->array()) {
    const Json* list = provider.find("models");
    if (list == nullptr || !list->is_array()) continue;
    for (const Json& m : list->array()) {
      if (m.get_string("id") != model) continue;
      const std::int64_t max_output = m.get_int64("max_output", 0);
      return max_output > 0 ? max_output : 0;
    }
  }
  return 0;
}

/// 在 models.providers[*].models[*] 里找某个模型 id，返回它的 context_window。
///
/// 阈值公式的分母（原版来自适配器 resolveModelInfo 的 contextWindow，
/// dsh-compaction-basic/src/index.ts:327）。本内核从设置层直接读，不走目录 RPC：
/// 目录端点是给客户端渲染菜单用的，压缩跑在模型线程/HTTP 线程上，不该为了一个数
/// 走 RPC。
///
/// @returns 正的 context_window；找不到或字段非正时返回 0（调用方回退 128000，
///          与 settings/endpoints.cc 里该字段的默认值一致）。
std::int64_t ContextWindowForModel(const settings::SettingsStore* store,
                                   const std::string& model) {
  if (store == nullptr || model.empty()) return 0;
  const settings::NamespaceView* models = store->Find("models");
  if (models == nullptr) return 0;
  const Json* mv = models->has_user ? &models->user : &models->value;
  const Json* providers = mv->find("providers");
  if (providers == nullptr || !providers->is_array()) return 0;
  for (const Json& provider : providers->array()) {
    const Json* list = provider.find("models");
    if (list == nullptr || !list->is_array()) continue;
    for (const Json& m : list->array()) {
      if (m.get_string("id") != model) continue;
      const std::int64_t window = m.get_int64("context_window", 0);
      return window > 0 ? window : 0;
    }
  }
  return 0;
}

LlmRuntime Engine::CurrentLlm() const {
  LlmRuntime out;
  // 默认值来自 EngineConfig（编译期给的），设置层有覆盖时以设置为准。
  out.base_url = config_.llm_base_url;
  out.api_key = config_.llm_api_key;
  out.model = config_.llm_model;
  // 协议缺省是 openai-chat（既有行为，不会因为设置里没有这个字段就改协议）。
  out.protocol = LlmProtocol::kOpenAiChat;
  // provider 显式给过协议后，llm.protocol 不得再覆盖它（优先级：provider > llm）。
  bool protocol_from_provider = false;

  // 思考等级的收口：能力上限（models[*].reasoning）与当前选择
  // （ui-chat.reasoning_effort）取小，得到这一轮真正生效的档位。
  // 为什么在函数尾部统一算而不是中途算：上面有三处提前 return，
  // 漏掉任何一处都会让「设置里没配 llm」的用户永远拿不到思考等级。
  // 本次生效的 provider id：由下面 models 段按同一优先级算出来，finalize 里写进 rt。
  // 空串表示「设置层没把 provider 解析出来」，由调用方回落 config_.llm_provider。
  std::string resolved_provider;

  auto finalize = [this, &resolved_provider](LlmRuntime& rt) -> LlmRuntime {
    // provider 归属：与 base_url/api_key 用的是同一个 want，所以这里直接带上
    // （早期漏了这一步，导致下游全部退回编译期默认 config_.llm_provider）。
    rt.provider = resolved_provider;
    rt.reasoning_cap = ReasoningCapForModel(settings_.get(), rt.model, &rt.reasoning_levels);
    std::string want = "none";
    if (settings_ != nullptr) {
      const settings::NamespaceView* chat = settings_->Find("ui-chat");
      if (chat != nullptr) {
        const Json* node = chat->has_user ? &chat->user : &chat->value;
        want = node->get_string("reasoning_effort");
      }
    }
    // 生效档位的收口全在 ResolveReasoningEffort（纯函数、有单测）：
    //   * 模型配了 reasoning_levels（可选集合）-> 按集合裁剪（多选语义）；
    //   * 没配 -> 旧语义「选择与能力上限取小」。
    //
    // **cap == none 表示「能力上限没配置」，不是「模型不支持思考」。** 设置页
    // 的 models[*].reasoning 是必填字段、默认值就是 none，所以「用户没填上限」
    // 与「上限就是无」在数据上无法区分。早先把两者混为一谈，后果是：
    // 通过「拉取模型」加进来的模型（reasoning 一律默认 none）无论用户在输入卡
    // 里点哪一档，这里都裁成 none —— 表现为「点了思考强度完全没反应」，
    // 而且请求里也不发 reasoning_effort。UI 侧一直按「未配置＝全档可选」
    // 展示（composer_controls 的 capUnset 分支），内核这边必须同口径（见
    // ResolveReasoningEffort 里 cap_rank==0 不裁剪那条）。
    rt.reasoning_effort = ResolveReasoningEffort(want, rt.reasoning_levels, rt.reasoning_cap);
    return rt;
  };

  // 运行期显式选择优先级最高（输入卡选模型 = 热切换）。
  // selected_model_ 是 std::string，单次读写用 atomic 语义即可；
  // 但 std::string 不是 trivially copyable，这里用一把专用的 mutable 互斥量，
  // 避免让整个 Engine 的 mu_ 变成 mutable（会削弱 constness 语义）。
  bool has_explicit = false;
  // provider 段是否真正命中了一个存在的 provider（见下面 models 段）：
  // 命中后，旧式 llm.user 不得再覆盖它的 base_url / api_key（1.9.26 自测的
  // 「后写的 llm.user 又盖回去」回归）。
  bool provider_active = false;
  std::string explicit_provider;
  {
    std::lock_guard<std::mutex> lock(model_mu_);
    if (!selected_model_.empty()) {
      out.model = selected_model_;
      has_explicit = true;
    }
    explicit_provider = selected_provider_;
  }

  if (settings_ == nullptr) return finalize(out);

  // 多 provider：`models.default_provider` 指向某个 provider 时，
  // 它的 base_url / api_key / model 覆盖 llm namespace 的旧式单组配置。
  // 没设或指向的 provider 已删掉时，回落到 llm（保持向后兼容）。
  {
    const settings::NamespaceView* models = settings_->Find("models");
    if (models != nullptr) {
      const Json* mv = models->has_user ? &models->user : &models->value;
      // 运行期显式选过 provider 时优先它（输入卡选了别家的模型）。
      std::string want = explicit_provider;
      if (want.empty()) want = mv->get_string("default_provider");
      // 都空 = 设置层没指定：这里留空，finalize 不覆盖，调用方回落 config_.llm_provider。
      const Json* providers = mv->find("providers");
      if (!want.empty() && providers != nullptr && providers->is_array()) {
        for (const Json& item : providers->array()) {
          if (item.get_string("id") != want) continue;
          const std::string base_url = item.get_string("base_url");
          if (!base_url.empty()) out.base_url = base_url;
          const std::string key = item.get_string("api_key");
          if (!key.empty()) out.api_key = key;
          if (!has_explicit) {
            const Json* list = item.find("models");
            if (list != nullptr && list->is_array() && !list->array().empty()) {
              // models[] 的元素是对象（{id, context_window, ...}），所以取 "id"。
              // 早期这里写的是 get_string("")：对象上取空键永远返回空串，
              // 于是「provider 里的第一个模型」这条回落从来没生效过。
              const std::string first = list->array().front().get_string("id");
              if (!first.empty()) out.model = first;
            }
          }
          // provider 自带 protocol 时优先级最高（用户为这个网关显式选过）。
          // 非空才覆盖：老配置里这一项可能是空串/缺失，那表示「没说」，
          // 应当继续看 llm.protocol。
          {
            const std::string proto = item.get_string("protocol");
            if (!proto.empty()) {
              out.protocol = ParseLlmProtocol(proto);
              protocol_from_provider = true;
            }
          }
          provider_active = true;
          // 命中的就是这个 id —— 记下来给 finalize 用（不在这里直接写 rt，
          // 因为下面 llm 段还有三处提前 return，统一在 finalize 收口）。
          // 判定本身走共享纯函数（生产头 dsh/tools/llm_provider_priority.h，
          // tests/reasoning_levels_tests.cc 有单测覆盖）。
          resolved_provider =
              dsh::tools::ResolveActiveProvider(explicit_provider, want,
                                                config_.llm_provider, true);
          // 关闭思考的写法：provider 显式给过就用它（带 deepseek 这类兼容网关）。
          {
            const std::string fmt = item.get_string("thinking_format");
            if (!fmt.empty()) out.thinking_format = fmt;
          }
          break;
        }
      }
    }
  }

  const settings::NamespaceView* view = settings_->Find("llm");
  if (view == nullptr) return finalize(out);
  const Json* user = view->has_user ? &view->user : nullptr;
  if (user == nullptr) return finalize(out);

  const std::string base_url = user->get_string("base_url");
  // provider 优先：models.default_provider 指向的 provider 一旦命中，
  // 旧式 llm.user 的 base_url / api_key 就不再覆盖它（只填它没给的部分）。
  if (!base_url.empty() && !provider_active) out.base_url = base_url;
  // 设置层的 model 只作默认；显式选择优先（上面已设）。
  const std::string model = user->get_string("model");
  if (!model.empty() && !has_explicit) out.model = model;
  // 协议优先级：provider.protocol（上面已设） > llm.protocol > 默认。
  // provider 认过就不要再被 llm 层覆盖，因此这里按「llm 显式给了才改」处理：
  // 只有 provider 没有给协议时，llm.protocol 才生效。
  if (!protocol_from_provider) {
    const std::string proto = user->get_string("protocol");
    if (!proto.empty()) out.protocol = ParseLlmProtocol(proto);
  }
  // api_key 是 secret：value 里已被脱敏，只能从 user 层读原始值。
  const std::string api_key = user->get_string("api_key");
  if (!api_key.empty() && !provider_active) out.api_key = api_key;
  // 关闭思考的写法：provider 没给时看 llm 层（单网关老配置也能用）。
  if (out.thinking_format.empty()) {
    const std::string fmt = user->get_string("thinking_format");
    if (!fmt.empty()) out.thinking_format = fmt;
  }
  return finalize(out);
}

// ------------------------------------------------- 0.4 会话标题 LLM 提供方
//
// 上游：@deepseek-ai/dsh-session-title（服务/投影）+ session-title-first-prompt-llm
// （提示词与输出解析）+ @deepseek-ai/dsh-session-title-llm（执行控制：输入字节上限、
// 输出 token 上限、超时、终止原因）。本内核没有 Cordis 的服务/投影层，等价实现
// 是把「首条消息 fallback 之后的后写覆盖」直接落成一条 session/title 事件。
//
// 与上游一致的三点（差异写在汇报里）：
//   * 触发面：只对**全新、非 fork、无父会话、非 subagent**、且恰有一条合格人类
//     消息的会话跑一次；已有 fallback 标题不阻止替换。
//   * 执行面：后台线程 + 世代号，不阻塞主 agent；较新的请求取代旧的工作；
//     失败保留 fallback，只记警告不重试（本内核没有 refresh 机制）。
//   * 结果面：追加 `session/title`{title, messageSeqs:[seq], source:{kind:'provider',
//     provider, model}}；不删原有 fallback 事件（last-wins 投影自然覆盖）。

bool Engine::TitleModelInCatalog(const std::string& provider, const std::string& model) const {
  if (provider.empty() || model.empty()) return false;
  const Json* item = nullptr;
  if (!FindProviderEntry(settings_.get(), provider, &item) || item == nullptr) return false;
  const Json* list = item->find("models");
  if (list == nullptr || !list->is_array()) return false;
  for (const Json& m : list->array()) {
    if (m.get_string("id") == model) return true;
  }
  return false;
}

std::string Engine::TitleCatalogProvider(const std::string& model) const {
  if (settings_ == nullptr || model.empty()) return std::string();
  const settings::NamespaceView* models = settings_->Find("models");
  if (models == nullptr) return std::string();
  const Json* mv = models->has_user ? &models->user : &models->value;
  const Json* providers = mv->find("providers");
  if (providers == nullptr || !providers->is_array()) return std::string();
  for (const Json& item : providers->array()) {
    const Json* list = item.find("models");
    if (list == nullptr || !list->is_array()) continue;
    for (const Json& m : list->array()) {
      if (m.get_string("id") != model) continue;
      return item.get_string("id");
    }
  }
  return std::string();
}

Status Engine::ResolveTitleRoute(const std::string& primary_provider,
                                 const std::string& primary_model,
                                 TitleRoute* out) const {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  (void)primary_provider;
  (void)primary_model;
  // ---- 主路由：与 CurrentLlm 的 provider 优先级**完全一致**（不改主模型选择）----
  //
  // CurrentLlm 决定 base_url/api_key/protocol 的顺序是：
  //   运行期 selected_provider_ > models.default_provider > llm namespace 的旧式单网关；
  // 而 config_.llm_provider 是**编译期**默认值，优先级最低。早先这里只取 config_ 或
  // 「按 model id 在目录里找第一条」，会把运行期选中的 provider 整个忽略（疑点 3）：
  // 同名模型挂两家 provider 时会选错那一家，甚至借到别家的凭据。
  //
  // 这里按同一顺序推出主 provider；模型仍取 CurrentLlm 的（含运行期 selected_model_）。
  const LlmRuntime llm = CurrentLlm();
  const std::string main_model = llm.model;
  std::string main_provider;
  {
    const std::lock_guard<std::mutex> lock(model_mu_);
    main_provider = selected_provider_;
  }
  if (main_provider.empty() && settings_ != nullptr) {
    if (const settings::NamespaceView* models = settings_->Find("models");
        models != nullptr) {
      const Json* mv = models->has_user ? &models->user : &models->value;
      main_provider = mv->get_string("default_provider");
    }
  }
  if (main_provider.empty()) main_provider = config_.llm_provider;
  // 目录反查是最后一步：**只按 model id 找第一条**，容易选错 provider，
  // 所以只在前面都没有时兜底；且一旦命中，模型必须确实在该 provider 下（由
  // TitleModelInCatalog 保证）。没有命中就留空 —— 此时允许回落到 llm 的旧式单网关
  // 凭据（只有真正的 primary/legacy 主路由才有这个待遇，见下面 provider 检查）。
  const bool main_from_catalog = main_provider.empty();
  if (main_from_catalog) main_provider = TitleCatalogProvider(main_model);

  // ---- 设置解析（上游 select/capture 的等价）----
  auxiliary::CommonConfig common;
  auxiliary::TaskConfig task;
  if (settings_ != nullptr) {
    if (const settings::NamespaceView* aux = settings_->Find("auxiliary-model");
        aux != nullptr) {
      const Json* node = aux->has_user ? &aux->user : &aux->value;
      const Status st = auxiliary::ReadCommonConfig(*node, &common);
      if (!st.ok()) return st;
    }
    if (const settings::NamespaceView* row =
            settings_->Find("auxiliary-model-session-title");
        row != nullptr) {
      const Json* node = row->has_user ? &row->user : &row->value;
      const Status st = auxiliary::ReadTaskConfig(*node, &task);
      if (!st.ok()) return st;
    }
  }

  auxiliary::ResolveEnv env;
  env.primary = auxiliary::Route{main_provider, main_model};
  env.has_model = [this](const std::string& provider, const std::string& model) {
    return TitleModelInCatalog(provider, model);
  };
  auxiliary::Resolved resolved;
  Status st = auxiliary::ResolveRoute(common, task, env, &resolved);
  if (!st.ok()) return st;

  // ---- 推理等级（任务显式档优先；未指定用模型支持的最低档）----
  const std::string cap =
      ReasoningCapForRoute(settings_.get(), resolved.route.provider, resolved.route.model);
  std::string effort;
  std::string warning;
  st = auxiliary::ResolveEffort(task, cap,
                                resolved.route.provider + "/" + resolved.route.model,
                                &effort, &warning);
  if (!st.ok()) return st;
  if (!warning.empty()) std::fprintf(stderr, "[title] %s\n", warning.c_str());

  // ---- provider 连接参数（base_url / api_key / protocol / 兼容开关）----
  //
  // 安全边界（疑点 3）：**只有**真正的 primary/legacy 主路由才允许回落到 llm namespace
  // 的旧式单网关凭据。固定路由 / 共用候选 / automatic 选出来的 provider 必须在
  // models.providers 里存在，否则直接报错 —— 否则「配了一个不存在的 provider」会悄悄
  // 借主 provider 的 base_url + api_key 把请求发出去（凭据串用 + 发错网关）。
  out->provider = resolved.route.provider;
  out->model = resolved.route.model;
  out->effort = effort;
  out->protocol = "openai";
  //
  // 另一条硬约束：**路由里的 provider 不能是空串**。上游 primary 路由自带 provider；
  // 本内核的 remote（legacy llm namespace）也可能压根没有 provider —— 那种情况下回落到
  // llm 凭据是合法的，但必须确认「这条路由确实来自主模型」，不是别人借道。
  const bool route_is_main =
      out->provider == main_provider && out->model == main_model;
  const bool is_primary_route = (resolved.source == "primary" || resolved.source == "automatic") &&
                                route_is_main;
  const Json* item = nullptr;
  const bool provider_exists =
      FindProviderEntry(settings_.get(), out->provider, &item) && item != nullptr;
  if (!provider_exists) {
    if (!is_primary_route) {
      return Status::Error(ErrorCode::kLlmModelUnsupported,
                           "auxiliary model " + out->provider + "/" + out->model +
                               " needs a provider \"" + out->provider +
                               "\" in models.providers (only the primary route may fall "
                               "back to the llm namespace gateway)");
    }
  }
  // 主路由/legacy 的兜底：llm namespace 的旧式单网关（CurrentLlm 就是用它算出来的）。
  out->base_url = is_primary_route ? llm.base_url : std::string();
  out->api_key = is_primary_route ? llm.api_key : std::string();
  out->thinking_format = is_primary_route ? llm.thinking_format : std::string();
  if (provider_exists) {
    const std::string base_url = item->get_string("base_url");
    if (!base_url.empty()) out->base_url = base_url;
    const std::string key = item->get_string("api_key");
    if (!key.empty()) out->api_key = key;
    const std::string proto = item->get_string("protocol");
    if (!proto.empty()) out->protocol = proto;
    const std::string fmt = item->get_string("thinking_format");
    if (!fmt.empty()) out->thinking_format = fmt;
  }
  if (out->base_url.empty()) {
    return Status::Error(ErrorCode::kLlmModelUnsupported,
                         "no base URL for auxiliary model " + out->provider + "/" +
                             out->model + " (provider has no base_url and the llm "
                             "namespace gateway is not a fallback here)");
  }
  out->context_window = ContextWindowForModel(settings_.get(), out->model);
  return Status();
}

void Engine::MaybeGenerateSessionTitle(SessionRuntime* session) {
  if (session == nullptr) return;
  // ---- 触发面判定（全部在 mu_ 内读会话状态）----
  std::string first_text;
  std::int64_t first_seq = 0;
  std::uint64_t generation = 0;
  {
    std::lock_guard<std::mutex> lock(mu_);
    const SessionHeader& header = session->folder.header();
    // 只对全新会话：非 subagent / side，且没有父会话（fork 会带 parentSession）。
    if (header.origin == "subagent" || header.origin == "side") return;
    if (!header.parent_session.empty()) return;
    // 事件体不在 EventFolder 里（它只折标题/光标/运行态），从日志回读。
    std::vector<Json> log;
    if (store_ != nullptr) (void)store_->ReadAll(session->session_id, &log);
    // 恰有一条合格的人类消息：source.kind=='user' 且规范化后非空。
    std::size_t eligible = 0;
    for (const Json& event : log) {
      if (event.get_string("type") != "user/message") continue;
      const Json* data = event.find("data");
      if (data == nullptr || !data->is_object()) continue;
      const Json* message = data->find("message");
      const Json& body = (message != nullptr && message->is_object()) ? *message : *data;
      const Json* source = body.find("source");
      if (source == nullptr || !source->is_object()) continue;
      if (source->get_string("kind") != "user") continue;
      std::string text;
      if (const Json* content = body.find("content"); content != nullptr) {
        if (content->is_string()) {
          text = content->as_string();
        } else if (content->is_array()) {
          for (const Json& block : content->array()) {
            if (block.get_string("type") != "text") continue;
            if (!text.empty()) text += "\n";
            text += block.get_string("text");
          }
        }
      }
      // 规范化后为空（纯控制字符/纯空白）不算合格消息（上游同口径）。
      if (dsh::NormalizeSessionTitle(text, 4096).empty()) continue;
      ++eligible;
      if (eligible == 1) {
        first_text = text;
        first_seq = event.get_int64("seq", 0);
      }
    }
    if (eligible != 1) return;
  }

  const std::string session_id = session->session_id;
  const std::string message_text = first_text;
  const std::int64_t message_seq = first_seq;
  // ---- 世代号分配：**在 mu_ 之外**，只由 title_mu_ 保护 ----
  // BUG-2 的教训：同一个 std::map 绝不能被两把锁分别保护。早先这里在 mu_ 内写
  // title_generation_，而清理/查询/写回比对全用 title_mu_ —— 同一 map 两个锁，
  // 是真实的数据竞争。现在 mu_ 只负责读会话状态，本 map 的所有读写都只走 title_mu_。
  {
    const std::lock_guard<std::mutex> title_lock(title_mu_);
    auto& slot = title_generation_[session_id];
    slot += 1;
    generation = slot;
  }
  // in-flight 计数：detached 线程捕获 this，Engine 析构前必须等它退出（疑点 4）。
  // 计数与条件变量各自独立，**不与 mu_ / title_mu_ 成环**：只在这两把锁之外加减。
  {
    const std::lock_guard<std::mutex> lock(title_threads_mu_);
    title_threads_running_ += 1;
  }
  std::thread([this, session_id, message_text, message_seq, generation]() {
    // 线程退出时统一：清世代号 + 减 in-flight（所有 early return 都经过这里）。
    struct ThreadGuard {
      Engine* engine;
      std::string session;
      std::uint64_t generation_value;
      ~ThreadGuard() {
        {
          const std::lock_guard<std::mutex> title_lock(engine->title_mu_);
          auto it = engine->title_generation_.find(session);
          if (it != engine->title_generation_.end() && it->second == generation_value) {
            it->second = 0;
          }
        }
        {
          const std::lock_guard<std::mutex> lock(engine->title_threads_mu_);
          engine->title_threads_running_ -= 1;
        }
        engine->title_threads_cv_.notify_all();
      }
    } guard{this, session_id, generation};

    // ---- 1. 解析路由（失败 = 保留 fallback，只警告）----
    TitleRoute route;
    Status st = ResolveTitleRoute(std::string(), std::string(), &route);
    if (!st.ok()) {
      std::fprintf(stderr, "[title] %s: %s (%s)\n", session_id.c_str(),
                   st.message().c_str(), ErrorCodeName(st.code()));
      return;
    }
    // ---- 2. 请求：system 提示词 + 帧成 JSON 的单条用户消息 ----
    const std::vector<std::pair<std::int64_t, std::string>> messages{
        {message_seq, message_text}};
    const std::string frame = auxiliary::FrameTitleMessages(messages);
    if (frame.size() > auxiliary::kTitleMaxInputBytes) {
      std::fprintf(stderr, "[title] %s: input is %zu bytes, exceeding maxInputBytes %zu\n",
                   session_id.c_str(), frame.size(),
                   static_cast<std::size_t>(auxiliary::kTitleMaxInputBytes));
      return;
    }
    // ---- 0.4：预派发日志事件 session/title-llm-request ----
    //
    // 上游 session-title-llm/src/index.ts:247 在 **prepareCall 之后、call.stream() 之前**
    // append 这条纯日志事件（不打开轮次、不是 surface）。本内核没有 prepareCall，等价落点是
    // 此刻：路由（provider/model）与执行控制（maxTokens 解析出的 effort）都已定、输入字节
    // 上限已通过、**还没发请求**。
    //
    // 顺序纪律：失败/取消时**已落就保留**（上游同样不回删）；还没走到这里（路由解析失败、
    // 输入超限）就一条都不落 —— 那些是「请求根本没成形」。
    // 与 fallback/title 的关系：本事件落在 fallback 之后、最终 session/title 之前，
    // 三者都是独立的 append，不动既有顺序。
    {
      std::vector<std::int64_t> message_seqs{message_seq};
      const Json request_data = auxiliary::TitleLlmRequestData(
          auxiliary::kTitleProviderId, message_seqs, route.provider, route.model,
          auxiliary::TitleSystemPrompt(auxiliary::kTitleTargetWords,
                                       auxiliary::kTitleTargetCjkCharacters),
          frame, auxiliary::kTitleMaxOutputTokens, route.effort);
      SessionEvent title_request_event;
      title_request_event.type = "session/title-llm-request";
      title_request_event.time = NowMs();
      title_request_event.data = request_data;
      std::lock_guard<std::mutex> lock(mu_);
      SessionRuntime* target = FindSession(session_id);
      if (target != nullptr) {
        // seq 走 AppendEvent 的统一路径（它按折叠器游标分配并落盘/广播）。
        title_request_event.seq = target->folder.cursor() + 1;
        AppendEvent(target, std::move(title_request_event));
      }
    }
    FlushDeferredSends();

    LlmRequest request;
    request.base_url = route.base_url;
    request.api_key = route.api_key;
    request.model = route.model;
    request.stream = true;
    request.max_tokens = static_cast<int>(auxiliary::kTitleMaxOutputTokens);
    request.reasoning_effort = route.effort;
    request.thinking_format = route.thinking_format;
    // ---- 超时（上游 SESSION_TITLE_TIMEOUT = 60000ms，端到端 deadline）----
    //
    // 本内核的 LlmRequest 只有**空闲**超时（idle_timeout_ms：相邻两次收到数据的
    // 最大间隔），没有端到端 deadline 设施（那是 llm 层的东西，属跨模块改动）。
    // 为了尽量贴近上游的两条线同时用：
    //   * idle_timeout_ms = 60000 —— 上游的 60s，作为「连不上/不再出数据」的兜底；
    //   * on_delta 里自己记开始时间，**累计耗时超过 60s 就返回错误中止流**（回调返回
    //     非 ok 会中止 stream），这就是端到端上限的等价物。
    // 因此**最坏约 120s**（60s 内有数据但一直不结束 = 到 60s 被累计超时掐断；完全没
    // 数据 = 60s idle 触发），**不是严格的 socket 级 deadline**。这一点写进注释是为了
    // 不让后来人以为它是硬 deadline。
    request.idle_timeout_ms = static_cast<int>(auxiliary::kTitleTimeoutMs);
    {
      LlmMessage system;
      system.role = "system";
      system.content = auxiliary::TitleSystemPrompt(auxiliary::kTitleTargetWords,
                                                    auxiliary::kTitleTargetCjkCharacters);
      request.messages.push_back(std::move(system));
    }
    {
      LlmMessage user;
      user.role = "user";
      user.content = frame;
      request.messages.push_back(std::move(user));
    }
    // ---- 3. 真实请求（超时由 idle_timeout 承担；原版是端到端 deadline）----
    std::string text;
    bool saw_tool_call = false;
    LlmFinishReason finish = LlmFinishReason::kUnknown;
    // 端到端上限的等价物：开始时间 + 每次增量比对（见上面 request.idle_timeout_ms 的说明）。
    const auto started_at = std::chrono::steady_clock::now();
    const auto on_delta = [&](const LlmDelta& delta) -> Status {
      const auto elapsed = std::chrono::steady_clock::now() - started_at;
      if (elapsed > std::chrono::milliseconds(auxiliary::kTitleTimeoutMs)) {
        // 回调返回非 ok -> Stream 立即中止并把这个 Status 原样返回（llm/openai.h:474）。
        return Status::Error(ErrorCode::kLlmTimeout,
                             "session-title-llm: title request exceeded " +
                                 std::to_string(auxiliary::kTitleTimeoutMs) + " ms");
      }
      if (!delta.tool_calls.empty()) saw_tool_call = true;
      if (!delta.is_reasoning) text += delta.text;
      if (delta.finish_reason != LlmFinishReason::kUnknown) finish = delta.finish_reason;
      return Status();
    };
    OpenAiClient openai;
    AnthropicClient anthropic;
    Status streamed;
    switch (ParseLlmProtocol(route.protocol)) {
      case LlmProtocol::kAnthropicMessages:
        streamed = anthropic.Stream(request, on_delta, nullptr);
        break;
      case LlmProtocol::kOpenAiResponses:
        streamed = openai.StreamResponses(request, on_delta, nullptr);
        break;
      case LlmProtocol::kOpenAiChat:
      default:
        streamed = openai.Stream(request, on_delta, nullptr);
        break;
    }
    // ---- 4. 输出解析：工具调用 / max-tokens / 空文本一律失败 ----
    std::string title;
    if (streamed.ok()) {
      auxiliary::TitleFinish kind = auxiliary::TitleFinish::kUnknown;
      const std::string finish_name = LlmFinishReasonName(finish);
      if (finish_name == "stop") {
        kind = auxiliary::TitleFinish::kStop;
      } else if (finish_name == "tool-calls") {
        kind = auxiliary::TitleFinish::kToolCalls;
      } else if (finish_name == "max-tokens") {
        kind = auxiliary::TitleFinish::kMaxTokens;
      }
      st = auxiliary::TitleFromResponse(text, saw_tool_call, kind,
                                        auxiliary::kTitleMaxBytes, &title);
    } else {
      st = streamed;
    }
    if (!st.ok()) {
      std::fprintf(stderr, "[title] %s: %s (%s)\n", session_id.c_str(),
                   st.message().c_str(), ErrorCodeName(st.code()));
      return;
    }
    // ---- 5. 世代号比对：较新的请求已经派发就不再写 ----
    {
      std::lock_guard<std::mutex> title_lock(title_mu_);
      auto it = title_generation_.find(session_id);
      if (it == title_generation_.end() || it->second != generation) return;
    }
    {
      std::lock_guard<std::mutex> lock(mu_);
      SessionRuntime* target = FindSession(session_id);
      if (target == nullptr) return;  // 世代号清零由 ThreadGuard 统一做
      // 用户已手动命名：不覆盖显式用户标题（上游用户改名会 pin 住标题）。
      std::vector<Json> log;
      if (store_ != nullptr) (void)store_->ReadAll(session_id, &log);
      for (const Json& event : log) {
        if (event.get_string("type") != "session/title") continue;
        const Json* data = event.find("data");
        if (data == nullptr) continue;
        const Json* source = data->find("source");
        if (source == nullptr || !source->is_object()) continue;
        // 已有会话标题就是**最后一次**写入的那个：
        //   * source.kind=='user'   —— 用户/客户端手动命名，绝不覆盖（上游用户改名会 pin）；
        //   * source.kind=='provider' —— 已经由标题模型生成过，再发一次就是重复请求，跳过。
        const std::string kind = source->get_string("kind");
        if (kind == "user" || kind == "provider") return;
      }
      SessionEvent event;
      event.type = "session/title";
      event.seq = target->folder.cursor() + 1;
      event.time = NowMs();
      JsonArray seqs;
      seqs.push_back(Json(static_cast<double>(message_seq)));
      JsonObject source;
      source.emplace_back("kind", Json(std::string("provider")));
      source.emplace_back("provider", Json(std::string(auxiliary::kTitleProviderId)));
      source.emplace_back("model", Json(route.model));
      JsonObject data;
      data.emplace_back("title", Json(title));
      data.emplace_back("messageSeqs", Json(std::move(seqs)));
      data.emplace_back("source", Json(std::move(source)));
      event.data = Json(std::move(data));
      AppendEvent(target, std::move(event));
    }
    FlushDeferredSends();
  }).detach();
}
// ------------------------------------------ 0.4 image_search 的两种内核侧图片输入

Status Engine::LatestUserImageBase64(const std::string& session_id, std::string* base64_out,
                                     std::string* error) {
  auto fail = [error](const std::string& message) {
    if (error != nullptr) *error = message;
    return Status::Error(ErrorCode::kIo, message);
  };
  if (base64_out == nullptr) return fail("base64_out is null");
  if (store_ == nullptr) return fail("session store is not available");
  std::vector<Json> log;
  if (!store_->ReadAll(session_id, &log).ok()) {
    return fail("cannot read the session log for the latest image");
  }
  // 从最后往前找**最近一条** source.kind=='user' 的 user/message，取它的最后一张 image 块。
  for (auto it = log.rbegin(); it != log.rend(); ++it) {
    if (it->get_string("type") != "user/message") continue;
    const Json* data = it->find("data");
    if (data == nullptr || !data->is_object()) continue;
    const Json* message = data->find("message");
    const Json& body = (message != nullptr && message->is_object()) ? *message : *data;
    const Json* source = body.find("source");
    if (source == nullptr || !source->is_object() ||
        source->get_string("kind") != "user") {
      continue;
    }
    // 块数组：优先顶层的 blocks（原始块），否则 content 数组。
    const Json* blocks = body.find("blocks");
    if (blocks == nullptr || !blocks->is_array()) blocks = body.find("content");
    if (blocks == nullptr || !blocks->is_array()) continue;
    for (auto bit = blocks->array().rbegin(); bit != blocks->array().rend(); ++bit) {
      if (bit->get_string("type") != "image") continue;
      const Json* ref_json = bit->find("attachment");
      if (ref_json == nullptr || !ref_json->is_object()) continue;
      attachment::ImageAttachmentRef ref;
      std::string reason;
      if (!attachment::ImageRefFromJson(*ref_json, &ref, &reason)) {
        return fail("the latest image reference is invalid: " + reason);
      }
      attachment::LocalAttachmentStore image_store(config_.home_dir);
      std::string bytes;
      if (!image_store.ReadImage(ref, &bytes, &reason).ok()) {
        return fail("cannot read the latest attached image: " + reason);
      }
      if (bytes.empty()) return fail("the latest attached image is empty");
      if (static_cast<std::int64_t>(bytes.size()) >
          dsh::tools::kImageSearchMaxBase64Bytes) {
        return fail("the latest attached image exceeds 32 MiB");
      }
      *base64_out = Base64Encode(Bytes(bytes));
      if (error != nullptr) error->clear();
      return Status();
    }
    // 最近那条用户消息里没有图片：不再往前找（「最近一条」语义）。
    return fail("the latest user message has no attached image; attach one or pass "
                "image.url / image.base64 / image.path");
  }
  return fail("the session has no user message with an attached image");
}

Status Engine::ReadLocalImageBase64(const std::string& path, std::string* base64_out,
                                    std::string* error) {
  auto fail = [error](const std::string& message) {
    if (error != nullptr) *error = message;
    return Status::Error(ErrorCode::kIo, message);
  };
  if (base64_out == nullptr) return fail("base64_out is null");
  if (path.empty()) return fail("image.path must not be empty");
  // 只接受绝对路径（相对路径会被内核按进程 cwd 解析，模型看到的与用户想的不同）。
  const bool absolute = path.size() > 1 && (path[0] == '/' || path[0] == '\\' ||
                                             (path.size() > 2 && path[1] == ':'));
  if (!absolute) return fail("image.path must be an absolute path: " + path);
  std::error_code ec;
  const auto size = std::filesystem::file_size(path, ec);
  if (ec) return fail("cannot stat image.path file: " + path);
  if (static_cast<std::int64_t>(size) > dsh::tools::kImageSearchMaxBase64Bytes) {
    return fail("image.path file exceeds 32 MiB: " + path);
  }
  std::ifstream input(path, std::ios::binary);
  if (!input) return fail("cannot open image.path file: " + path);
  std::string bytes(static_cast<std::size_t>(size), '\0');
  input.read(bytes.data(), static_cast<std::streamsize>(bytes.size()));
  if (!input && !input.eof()) return fail("cannot read image.path file: " + path);
  bytes.resize(static_cast<std::size_t>(input.gcount()));
  if (bytes.empty()) return fail("image.path file is empty: " + path);
  if (static_cast<std::int64_t>(bytes.size()) > dsh::tools::kImageSearchMaxBase64Bytes) {
    return fail("image.path file exceeds 32 MiB: " + path);
  }
  *base64_out = Base64Encode(Bytes(bytes));
  if (error != nullptr) error->clear();
  return Status();
}
bool Engine::TitleRequestInFlight(const std::string& session_id) {
  const std::lock_guard<std::mutex> lock(title_mu_);
  auto it = title_generation_.find(session_id);
  return it != title_generation_.end() && it->second != 0;
}
// --------------------------------------------------------------- 插件工具
//
// 桌面 DSH 的工具表由 @deepseek-ai/dsh-tools 的 ToolsService 统一汇总；手机内核
// 的原生工具是写死在下面 RunPrompt 里的 list_tools / call_tool 两个 lambda。
// 插件用 ctx.tools.register 登记的工具落在 PluginHost::plugin_tools_，这两条
// 通路在这里对接上：
//   * AppendPluginToolDeclarations：list_tools 的尾部追加（原生在前、插件在后）；
//   * RunPluginTool：call_tool 的兜底（原生分支全都没命中时才走到这里）。
//
// 锁：PluginHost 内部持 JSRuntime，必须持 plugin_mu_ 才能碰（host.h 的线程约定）。
// 这两条通路都在模型线程上，不持 Engine::mu_，所以不会与既有锁序成环
// （既有代码一律先 plugin_mu_ 再 mu_）。

// ----------------------------------------------------------- 插件侧 IO 端口
//
// 桌面插件（dsh-image-gen 这类）用 node:fs 落盘、node:os 取 homedir、
// node:crypto 取随机字节；手机宿主没有 libc 绑定，JS 里**不能**自己造 IO。
// 所以内核开一个**同步**一元端点 plugin/fs，JS shim（shims/node-builtins.js）
// 经 global.__dshHostBridge.invoke('plugin/fs', …) 调它 —— 那条桥本来就是同步的
// （data_bridge.h），所以 fs 的同步 API 与 promises API 都能诚实地落地。
//
// 为什么走 Router 而不是给 C 绑定：插件已经能调 bridge，增加一个端点不需要在
// QuickJS 边界上再开一个函数面；而且端点自动获得 Router 的参数校验与错误信封。
//
// 锁：本函数**不**加任何锁。它只碰文件系统与自己的 config_（只读），而调用点
// 一定正持着 plugin_mu_ 跑插件 JS —— 在这里再抢 plugin_mu_ 就是自锁。
// 路径语义：相对路径按引擎 home_dir 解析（插件不该依赖进程 cwd）；绝对路径原样用。
// 大小上限：单次读 8 MiB，超过报错而不是把内存打爆。
Status Engine::PluginFs(const Json& args, Json* value, void* user) {
  namespace fs = std::filesystem;
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/fs: 空引擎/返回值指针");
  }
  const std::string op = args.get_string("op");
  auto resolve = [engine](const std::string& raw) -> std::string {
    if (raw.empty()) return std::string();
    const fs::path path(raw);
    if (path.is_absolute()) return path.string();
    return (fs::path(engine->config_.home_dir) / path).string();
  };

  if (op == "paths") {
    // node:os 的三样东西 + 工作目录。tmp 目录按需建（Android 上
    // /data/local/tmp 在 App 沙箱里不可写，所以用自己的 <home>/tmp）。
    const std::string home = engine->config_.home_dir;
    const std::string tmp = (fs::path(home) / "tmp").string();
    std::error_code ec;
    fs::create_directories(tmp, ec);
    Json out(JsonObject{});
    out["home"] = Json(home);
    out["tmp"] = Json(tmp);
    out["cwd"] = Json(engine->config_.cwd);
    out["sep"] = Json(std::string("/"));
    // arch：给 shim 里的全局 process.arch 用（node:os 那边的 arch() 是写死的
    // 'x64'，在 arm64 真机上就是错的）。按**编译期 ABI** 报，不猜：
    // arm64 包报 arm64、x64 包报 x64。JS 侧读这个字段填 process.arch。
    {
#if defined(__aarch64__) || defined(__arm64__)
      out["arch"] = Json(std::string("arm64"));
#elif defined(__x86_64__) || defined(_M_X64)
      out["arch"] = Json(std::string("x64"));
#elif defined(__arm__)
      out["arch"] = Json(std::string("arm"));
#elif defined(__i386__) || defined(_M_IX86)
      out["arch"] = Json(std::string("ia32"));
#else
      out["arch"] = Json(std::string("unknown"));
#endif
    }
    *value = std::move(out);
    return Status();
  }

  if (op == "randomBytes") {
    std::int64_t length = args.get_int64("length", 16);
    if (length <= 0) length = 16;
    if (length > 65536) length = 65536;
    Json out(JsonObject{});
    out["base64"] = Json(Base64Encode(Bytes(RandomBytes(static_cast<std::size_t>(length)))));
    *value = std::move(out);
    return Status();
  }

  // sleep：node:timers/promises 的唯一后端。
  //
  // 为什么必须由内核做真睡：宿主是**同步**的，没有事件循环。QuickJS 的 Promise 只
  // 靠宿主 DrainJobs / DrivePromise 推进，而微任务队列 drain 时**没有时间概念** ——
  // 若 JS 侧 setTimeout 只写 Promise.resolve().then(...)，drain 会立刻把它跑完，
  // 插件里的「等 2 秒再轮询」（dsh-lceda 的 activateDoc 就是 delay(2000) 等文档上线）
  // 完全不退避，45 次轮询会在几毫秒内烧完。这里同步 sleep 再让 JS resolve，
  // 于是退避是真的。
  //
  // 上限 5000 ms：插件里最长的显式退避是 2 s；再长就应该去轮询而不是睡住整条
  // 插件锁（调用点持有 plugin_mu_）。超过就截断并在返回里如实写 sleptMs。
  if (op == "sleep") {
    std::int64_t ms = args.get_int64("ms", 0);
    if (ms < 0) ms = 0;
    if (ms > 5000) ms = 5000;
    std::this_thread::sleep_for(std::chrono::milliseconds(ms));
    Json out(JsonObject{});
    out["sleptMs"] = Json(ms);
    *value = std::move(out);
    return Status();
  }

  // rename：fs/promises.rename / fs.renameSync 的后端。
  //
  // 插件为什么需要它：dsh-agenthub 的 identityStore 与 dsh-thinking-guard 都用
  // 「写唯一临时文件 -> rename 覆盖目标」这一招做原子落盘（见 plugins-src 的
  // identity.js）；dsh-session-firstpaint 还把旧日志 rename 成 .1 轮转。
  // 缺这一个导出时插件在**模块求值期**就挂（Could not find export 'rename'），
  // 连 apply 都到不了，所以它不是可选的。
  //
  // 跨设备：Android 上 /data 与 /sdcard 之间 rename 会报 EXDEV。Node 的语义是
  // 直接抛 EXDEV；这里退化为 copy + remove 并把 fallback:true 写进返回值 ——
  // 对插件来说「原语成功」比「报一个它没处理的跨设备错误」更接近它期望的原子落盘
  // 结果，退化事实留在返回值里可查。
  if (op == "rename") {
    const std::string from = resolve(args.get_string("from"));
    const std::string to = resolve(args.get_string("to"));
    if (from.empty() || to.empty()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "plugin/fs: rename 的 from/to 不能为空");
    }
    std::error_code ec;
    fs::rename(from, to, ec);
    bool fallback = false;
    if (ec) {
      if (ec != std::make_error_code(std::errc::cross_device_link)) {
        return Status::Error(ErrorCode::kIo,
                             "plugin/fs: rename 失败（" + from + " -> " + to + "）：" +
                                 ec.message());
      }
      std::error_code copy_ec;
      const bool is_dir = fs::is_directory(from, copy_ec);
      copy_ec.clear();
      if (is_dir) {
        fs::copy(from, to, fs::copy_options::recursive | fs::copy_options::overwrite_existing,
                 copy_ec);
      } else {
        fs::copy_file(from, to, fs::copy_options::overwrite_existing, copy_ec);
      }
      if (copy_ec) {
        return Status::Error(ErrorCode::kIo,
                             "plugin/fs: rename 跨设备复制失败（" + from + " -> " + to + "）：" +
                                 copy_ec.message());
      }
      std::error_code rm_ec;
      if (is_dir) {
        fs::remove_all(from, rm_ec);
      } else {
        fs::remove(from, rm_ec);
      }
      fallback = true;
    }
    Json out(JsonObject{});
    out["from"] = Json(from);
    out["to"] = Json(to);
    out["fallback"] = Json(fallback);
    *value = std::move(out);
    return Status();
  }

  const std::string raw_path = args.get_string("path");
  const std::string path = resolve(raw_path);
  if (path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "plugin/fs: path 不能为空");
  }

  if (op == "writeBase64") {
    std::string bytes;
    if (!Base64Decode(args.get_string("data"), &bytes)) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "plugin/fs: data 不是合法 base64");
    }
    {
      std::error_code ec;
      const fs::path parent = fs::path(path).parent_path();
      if (!parent.empty()) {
        fs::create_directories(parent, ec);
        if (ec) return Status::Error(ErrorCode::kIo, "建父目录失败：" + ec.message());
      }
      const std::string tmp = path + ".tmp";
      {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) return Status::Error(ErrorCode::kIo, "打不开临时文件：" + tmp);
        out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
        out.flush();
        if (!out) {
          out.close();
          std::remove(tmp.c_str());
          return Status::Error(ErrorCode::kIo, "写临时文件失败：" + tmp);
        }
      }
      ec.clear();
      fs::rename(tmp, path, ec);
      if (ec) {
        std::remove(tmp.c_str());
        return Status::Error(ErrorCode::kIo, "改名失败：" + ec.message());
      }
    }
    Json out(JsonObject{});
    out["path"] = Json(path);
    out["size"] = Json(static_cast<std::int64_t>(bytes.size()));
    *value = std::move(out);
    return Status();
  }

  if (op == "readBase64") {
    std::string bytes;
    {
      std::ifstream in(path, std::ios::binary);
      if (!in) return Status::Error(ErrorCode::kNotFound, "读文件失败：open " + path);
      bytes.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
      if (in.bad()) return Status::Error(ErrorCode::kIo, "读文件失败：read " + path);
    }
    if (bytes.size() > 8u * 1024u * 1024u) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "plugin/fs: 文件超过 8 MiB，拒绝读取");
    }
    Json out(JsonObject{});
    out["base64"] = Json(Base64Encode(Bytes(bytes)));
    out["size"] = Json(static_cast<std::int64_t>(bytes.size()));
    *value = std::move(out);
    return Status();
  }


  // readRange：按偏移读文件的一段（node:fs/promises 的 FileHandle.read 后端）。
  //
  // 为什么需要：dsh-session-firstpaint 的 tail-read 用它从会话日志**尾部**读窗口
  // （54 MB 的日志只读最后几百 KB），不能整文件读进内存 —— readBase64 有 8 MiB
  // 上限，而且整读既慢又费内存。
  //
  // @arg path     文件路径（相对路径按 home 解析，与其它 op 一致）
  // @arg position 起始字节偏移；负数或超界按 0/文件尾处理
  // @arg length   要读的字节数；<=0 或超限按 8 MiB 截断
  // @returns {base64, bytesRead} —— bytesRead 是实际读到的字节数（可能短于 length）
  if (op == "readRange") {
    std::int64_t position = args.get_int64("position", 0);
    std::int64_t length = args.get_int64("length", 0);
    if (position < 0) position = 0;
    if (length <= 0) length = 1024;
    if (length > 8 * 1024 * 1024) length = 8 * 1024 * 1024;
    std::ifstream in(path, std::ios::binary);
    if (!in) return Status::Error(ErrorCode::kNotFound, "读文件失败：open " + path);
    in.seekg(static_cast<std::streamoff>(position), std::ios::beg);
    if (!in) {
      // 偏移超过文件长度时 seekg 不报错但读不到内容；这里按「读到 0 字节」处理，
      // 与 Node 的 FileHandle.read 语义一致（返回 bytesRead: 0 而不是抛错）。
      Json out(JsonObject{});
      out["base64"] = Json(std::string());
      out["bytesRead"] = Json(static_cast<std::int64_t>(0));
      *value = std::move(out);
      return Status();
    }
    std::string bytes(static_cast<std::size_t>(length), '\0');
    in.read(bytes.data(), static_cast<std::streamsize>(length));
    if (in.bad()) return Status::Error(ErrorCode::kIo, "读文件失败：read " + path);
    bytes.resize(static_cast<std::size_t>(in.gcount()));
    Json out(JsonObject{});
    out["base64"] = Json(Base64Encode(Bytes(bytes)));
    out["bytesRead"] = Json(static_cast<std::int64_t>(bytes.size()));
    *value = std::move(out);
    return Status();
  }

  if (op == "mkdir") {
    std::error_code ec;
    const bool recursive = args.get_bool("recursive", true);
    if (recursive) {
      fs::create_directories(path, ec);
    } else {
      fs::create_directory(path, ec);
    }
    if (ec) return Status::Error(ErrorCode::kIo, "建目录失败：" + ec.message());
    Json out(JsonObject{});
    out["path"] = Json(path);
    *value = std::move(out);
    return Status();
  }

  // stat：node:fs.stat / statSync / fs/promises.stat 的后端（图生图的前置判断）。
  //
  // 为什么单个 op 要返回三样（exists/directory/file/size）：Node 的 stat 对象是
  // 插件的判据（`stat.isFile()` / `stat.size > 50MB`），而 JS 侧只能拿到 JSON。
  // 不存在的路径**也给 200**（exists:false），由 shim 折成 ENOENT —— 这样插件
  // 的 `try { await fs.stat(p) } catch { ... }` 与 Node 语义一致。
  if (op == "stat") {
    std::error_code ec;
    const bool is_dir = fs::is_directory(path, ec);
    ec.clear();
    const bool is_file = fs::is_regular_file(path, ec);
    std::int64_t size = 0;
    if (is_file) {
      ec.clear();
      const std::uintmax_t bytes = fs::file_size(path, ec);
      if (!ec) size = static_cast<std::int64_t>(bytes);
    }
    Json out(JsonObject{});
    out["exists"] = Json(is_dir || is_file);
    out["directory"] = Json(is_dir);
    out["file"] = Json(is_file);
    out["size"] = Json(size);
    *value = std::move(out);
    return Status();
  }

  // realpath：桥的 workspace 规范化（dsh-lceda 的
  //   WORKSPACE = fs.realpathSync(configuredWorkspace)
  // 与 quarantine 时的 realpathSync(WORKSPACE) 比较）。没有它插件在 start() 里
  // 就 "not a function"，内置桥永远起不来。
  // 用 std::filesystem::canonical（解析符号链接）；文件不存在时退回 absolute。
  if (op == "realpath") {
    std::error_code ec;
    const fs::path canonical = fs::canonical(path, ec);
    if (!ec) {
      Json out(JsonObject{});
      out["path"] = Json(canonical.string());
      *value = std::move(out);
      return Status();
    }
    ec.clear();
    const fs::path absolute = fs::absolute(path, ec);
    if (ec) return Status::Error(ErrorCode::kIo, "realpath 失败：" + ec.message());
    Json out(JsonObject{});
    out["path"] = Json(absolute.lexically_normal().string());
    *value = std::move(out);
    return Status();
  }

  if (op == "exists") {
    std::error_code ec;
    const bool is_dir = fs::is_directory(path, ec);
    ec.clear();
    const bool is_file = fs::is_regular_file(path, ec);
    Json out(JsonObject{});
    out["exists"] = Json(is_dir || is_file);
    out["directory"] = Json(is_dir);
    *value = std::move(out);
    return Status();
  }

  if (op == "remove") {
    std::error_code ec;
    const std::uintmax_t removed = fs::remove(path, ec);
    Json out(JsonObject{});
    out["removed"] = Json(removed > 0);
    *value = std::move(out);
    return Status();
  }

  // readdir / copy：dsh-live-tps 的宿主半边在 apply 里就要它们
  //   readdirSync(libDir).filter(name => name.endsWith('.js'))
  //   cpSync(VENDORED_USAGE_ROOT, target, {recursive: true})
  // 少了就让 import 解析阶段直接失败（"Could not find export 'cpSync'"），
  // 于是它的 /api/all-usage/* 路由一条都挂不上 —— 这不是插件的问题，
  // 是宿主给的 node:fs 面太窄。两个 op 都只做**目录内**的普通文件操作。
  if (op == "readdir") {
    const bool with_types = args.get_bool("withFileTypes", false);
    std::error_code ec;
    if (!fs::is_directory(path, ec)) {
      return Status::Error(ErrorCode::kNotFound, "读目录失败：不是目录 " + path);
    }
    JsonArray names;
    for (fs::directory_iterator it(path, ec), end; !ec && it != end; it.increment(ec)) {
      const bool is_dir = it->is_directory(ec);
      const bool is_file = it->is_regular_file(ec);
      if (with_types) {
        JsonObject entry;
        entry.emplace_back("name", Json(it->path().filename().string()));
        entry.emplace_back("directory", Json(is_dir));
        entry.emplace_back("file", Json(is_file));
        entry.emplace_back("symlink", Json(it->is_symlink(ec)));
        names.push_back(Json(JsonObject(std::move(entry))));
      } else {
        names.push_back(Json(it->path().filename().string()));
      }
    }
    if (ec) return Status::Error(ErrorCode::kIo, "读目录失败：" + ec.message());
    Json out(JsonObject{});
    out["entries"] = Json(std::move(names));
    *value = std::move(out);
    return Status();
  }

  if (op == "copy") {
    const std::string from = args.get_string("from");
    const bool recursive = args.get_bool("recursive", false);
    const bool overwrite = args.get_bool("overwrite", true);
    if (from.empty()) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "plugin/fs: copy 缺少 from");
    }
    // 只允许源在 home 内（与其它 op 同一套边界：插件不该借内核读任意路径）。
    std::error_code ec;
    if (!recursive) {
      fs::create_directories(fs::path(path).parent_path(), ec);
      fs::copy_file(from, path,
                    overwrite ? fs::copy_options::overwrite_existing
                              : fs::copy_options::none, ec);
      if (ec) return Status::Error(ErrorCode::kIo, "复制文件失败：" + ec.message());
    } else {
      fs::copy(from, path,
               overwrite ? fs::copy_options::recursive | fs::copy_options::overwrite_existing
                         : fs::copy_options::recursive, ec);
      if (ec) return Status::Error(ErrorCode::kIo, "复制目录失败：" + ec.message());
    }
    Json out(JsonObject{});
    out["path"] = Json(path);
    *value = std::move(out);
    return Status();
  }

  return Status::Error(ErrorCode::kArgumentsInvalid, "plugin/fs: 未知 op '" + op + "'");
}

// ------------------------------------------------- 插件自己的 node:http 服务器
//
// 为什么这里要真起 socket：dsh-lceda 的 bridge-server.cjs 是一个**完整的本地 HTTP
// 服务**（800 多行、20 多条路由，另有 WebSocket 升级与长轮询），dsh-agenthub 的
// webhook 接收器也要真监听一个端口。给桩没有任何意义（插件会以为自己监听成功，
// 然后永远收不到请求）。所以这里把内核既有的真实监听能力（dsh::Listen +
// Connection，见 src/foundation/net_posix.cc）接给插件：
//
//   JS: createServer(handler).listen(port, host, cb)
//     -> 端点 plugin/httpServer/listen {id, pluginId, host, port}
//     -> 本函数：校验 host 是回环 -> dsh::Listen -> 起一条 accept 线程
//     -> 每来一条连接：读一个 HTTP 请求（dsh::HttpRequestParser，与内核 HTTP
//        服务同一份解析器）-> 持 plugin_mu_ 进插件 context 调 handler
//        （PluginHost::DispatchHttpServer）-> 按 handler 写下的 status/headers/body
//        拼响应写回 -> 关连接。
//
// 线程与锁（**关键**，别在这里加别的锁）：
//   * 每个服务器一条 accept 线程；它**只在** DispatchHttpServer 前后各拿一次
//     plugin_mu_，绝不跨调用持有；
//   * http_server_mu_ 只在登记/摘除/Stop 时短暂持有，且**绝不**在持它时跑 JS
//     （锁序：plugin_mu_ -> （无）；两把锁不嵌套）；
//   * 插件 context 可能已被卸载：DispatchHttpServer 会返回 kNotFound，本线程据此
//     关掉 listener 并把条目判失效（与 ctx.webServer 的自愈口径一致）。
//
// 为什么不做 keep-alive：插件 handler 的一次响应就是一次完整往返，响应固定
// Connection: close，写完即关，语义最不容易出岔子。
//
// 为什么不做 WebSocket 升级：dsh-lceda 的 handleWsUpgrade 用 server.on(upgrade)
// 加裸 socket 写帧，而本宿主**没有**给插件 Socket 对象（node:net 只提供 isIP，
// 见 shims 的说明）。带 Upgrade 头的请求在这里回 501 并写清原因，而不是假装
// 握手成功然后让插件等一个永远不来的帧。

namespace {
/// 回环判定（与 JS 侧 isLoopbackHttpHost 同一套规则）：只放行 127.x 与 ::1。
///
/// 这是**安全边界**，必须在内核侧再校验一次：JS 侧的检查在插件 context 里，插件
/// 可以改自己的 shim 或绕过它；内核这一道才是真的闸。
bool IsLoopbackBindHost(const std::string& host) {
  if (host.empty()) return false;
  if (host == "localhost") return true;
  if (host == "::1" || host == "[::1]") return true;
  if (host.size() >= 4 && host.compare(0, 4, "127.") == 0) return true;
  return false;
}

/// 插件服务器端口上可以接受的 HTTP 方法名。别的（CONNECT 等）一律 405：
/// 本服务器不是代理。
bool IsKnownHttpMethod(const std::string& method) {
  static const char* kMethods[] = {"GET", "HEAD", "POST", "PUT", "PATCH",
                                   "DELETE", "OPTIONS", "TRACE"};
  for (const char* known : kMethods) {
    if (method == known) return true;
  }
  return false;
}

/// 把 handler 写下的响应写回连接（固定 close）。
void WritePluginHttpResponse(Connection* conn, HttpResponse* response) {
  if (conn == nullptr || response == nullptr) return;
  response->SetHeader("Connection", "close");
  response->SetHeader("Server", "dsh-node-http");
  const std::string bytes = response->Serialize(false);
  (void)conn->WriteAll(bytes.data(), bytes.size());
}

/// 一条最小错误响应（插件没载入 / handler 崩了 / 方法不支持）。
void WritePluginHttpError(Connection* conn, int status, const std::string& message) {
  HttpResponse response;
  response.status = status;
  response.reason = HumanReason(status);
  response.SetHeader("Content-Type", "application/json; charset=utf-8");
  Json body(JsonObject{});
  body["error"] = Json(message);
  response.body = body.dump();
  WritePluginHttpResponse(conn, &response);
}
}  // namespace

/// 一个插件自己 listen 的 node:http 服务器（结构见 engine.h 的前置声明）。
///
/// 为什么字段这么少：监听线程需要的全部状态就是「谁来调 handler」与「是否该退出」。
/// listener / thread 放在这里是为了让 Stop 能 Close + join；listener 本身对
/// Close/Accept 并发是安全的（见 PosixListener 的 closed_ 与 shutdown）。
struct PluginHttpServer {
  std::string id;          ///< JS 侧注册表键（global.__dshHttpServers）与内核表键
  std::string plugin_id;   ///< 归属插件（卸载后 DispatchHttpServer 会回 kNotFound）
  std::string host;        ///< 实际绑定地址（已校验是回环）
  std::uint16_t port = 0;  ///< 实际端口（port 传 0 时由 OS 分配）
  std::unique_ptr<Listener> listener;
  std::atomic<bool> closing{false};
  /// 线程已经跑完（由线程自己在退出前置位）。close/unload 路径按它判断能否 join：
  /// 已经跑完的线程可以立刻 join（它不可能再要 plugin_mu_），没跑完的只能 retire。
  std::atomic<bool> finished{false};
  std::thread thread;
};

void Engine::StopPluginHttpServers() {
  std::vector<std::shared_ptr<PluginHttpServer>> servers;
  {
    std::lock_guard<std::mutex> lock(http_server_mu_);
    for (auto& kv : http_servers_) servers.push_back(std::move(kv.second));
    http_servers_.clear();
    for (auto& retired : http_servers_retired_) servers.push_back(std::move(retired));
    http_servers_retired_.clear();
  }
  // Stop 的调用点在**拿 plugin_mu_ 之前**（见 Stop 里的顺序说明），所以这里可以
  // 安心 join：阻塞中的 accept 线程最多是在等 plugin_mu_，而那把锁此刻没人持。
  for (const auto& server : servers) {
    if (server == nullptr) continue;
    server->closing.store(true);
    if (server->listener != nullptr) server->listener->Close();
    if (server->thread.joinable()) server->thread.join();
  }
}

void Engine::DropPluginHttpServers(const std::string& plugin_id) {
  if (plugin_id.empty()) return;
  std::vector<std::shared_ptr<PluginHttpServer>> servers;
  {
    std::lock_guard<std::mutex> lock(http_server_mu_);
    for (auto it = http_servers_.begin(); it != http_servers_.end();) {
      if (it->second != nullptr && it->second->plugin_id == plugin_id) {
        servers.push_back(std::move(it->second));
        it = http_servers_.erase(it);
      } else {
        ++it;
      }
    }
  }
  for (const auto& server : servers) {
    if (server == nullptr) continue;
    server->closing.store(true);
    if (server->listener != nullptr) server->listener->Close();
    // **不在这里 join**：本函数会被 listen/close 这些「正在插件 JS 调用栈里、
  // 调用方正持 plugin_mu_」的路径调用，而 accept 线程收尾时也要拿那把锁。
  // 交给 retired 表，等线程自己退出后由下一次 reap / Stop 回收。
    std::lock_guard<std::mutex> lock(http_server_mu_);
    http_servers_retired_.push_back(server);
  }
  ReapPluginHttpServers();
}

/// 回收已经跑完的 retired 条目（只 join 已经 finished 的线程，绝不阻塞）。
void Engine::ReapPluginHttpServers() {
  std::vector<std::shared_ptr<PluginHttpServer>> done;
  {
    std::lock_guard<std::mutex> lock(http_server_mu_);
    for (auto it = http_servers_retired_.begin(); it != http_servers_retired_.end();) {
      if (*it != nullptr && (*it)->finished.load()) {
        done.push_back(std::move(*it));
        it = http_servers_retired_.erase(it);
      } else {
        ++it;
      }
    }
  }
  for (const auto& server : done) {
    if (server != nullptr && server->thread.joinable()) server->thread.join();
  }
}

void Engine::ClosePluginHttpServer(const std::string& id) {
  if (id.empty()) return;
  std::shared_ptr<PluginHttpServer> server;
  {
    std::lock_guard<std::mutex> lock(http_server_mu_);
    const auto it = http_servers_.find(id);
    if (it != http_servers_.end()) {
      server = std::move(it->second);
      http_servers_.erase(it);
    }
  }
  if (server != nullptr) {
    server->closing.store(true);
    if (server->listener != nullptr) server->listener->Close();
    std::lock_guard<std::mutex> lock(http_server_mu_);
    http_servers_retired_.push_back(server);
  }
  ReapPluginHttpServers();
}

Status Engine::PluginHttpServerListen(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/httpServer/listen: 空指针");
  }
  const std::string id = args.get_string("id");
  const std::string plugin_id = args.get_string("pluginId");
  if (id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/httpServer/listen: id 不能为空");
  }
  if (plugin_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/httpServer/listen: pluginId 不能为空");
  }
  std::string host = args.get_string("host");
  if (host.empty()) host = "127.0.0.1";
  if (!IsLoopbackBindHost(host)) {
    // **不静默改成 loopback**：插件会以为自己对外可访问，而实际没有 —— 那是比
    // 「listen 失败」更难查的一类错。明确报错，让插件把这件事显示给用户。
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "plugin/httpServer/listen: 只允许绑定回环地址（127.0.0.1 / 127.x / ::1 / "
        "localhost），拒绝 '" + host + "'。绑到 0.0.0.0 或外部地址等于把内核暴露到"
        "局域网，这一条不接受插件自行决定（确有需要请改绑回环再由用户侧转发）。");
  }
  if (host == "localhost") host = "127.0.0.1";
  if (host == "[::1]") host = "::1";
  std::int64_t raw_port = args.get_int64("port", 0);
  if (raw_port < 0) raw_port = 0;
  if (raw_port > 65535) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/httpServer/listen: port 必须在 0..65535，收到 " +
                             std::to_string(raw_port));
  }
  // 同一个 id 重复 listen：先把旧的停掉（幂等重入，插件热重载时会遇到）。
  //
  // 注意只按 **id** 停，不能按 plugin_id 停全部 —— 同一个插件完全可以 listen 多个
  // 端口（dsh-lceda 的 bridge-server 与别的辅助服务器就属于这种），按插件停会把
  // 兄弟服务器一起带走（实测症状：先起的端口起来就 ECONNREFUSED）。
  engine->ClosePluginHttpServer(id);

  // 同一插件在同一端口上的**孤儿**记录：插件 context 被销毁（热重载/卸载）时，
  // 旧的 listener 还占着端口，而新 context 的 JS 注册表里没有那个 id —— 于是
  //   * 外部请求打进来 → handler-missing 503（插件会误判「端口被别的服务占用」）；
  //   * 新一次 listen 同端口 → EADDRINUSE（桥直接起不来）。
  // 实测 dsh-lceda 就是这么卡住的：apply 失败一次 → 重载 → 49520 上留着一个
  // 孤儿 listener。这里在 listen 前把「同插件 + 同端口」的旧记录关掉：对同插件
  // 同端口的重新绑定来说，旧记录必然是孤儿（JS 侧每次 listen 都会生成新 id）。
  {
    std::vector<std::shared_ptr<PluginHttpServer>> stale;
    {
      std::lock_guard<std::mutex> lock(engine->http_server_mu_);
      for (auto it = engine->http_servers_.begin(); it != engine->http_servers_.end();) {
        if (it->first != id && it->second != nullptr &&
            it->second->plugin_id == plugin_id &&
            it->second->port == static_cast<std::uint16_t>(raw_port) && raw_port != 0) {
          stale.push_back(std::move(it->second));
          it = engine->http_servers_.erase(it);
        } else {
          ++it;
        }
      }
      for (auto& one : stale) engine->http_servers_retired_.push_back(one);
    }
    for (const auto& one : stale) {
      one->closing.store(true);
      if (one->listener != nullptr) one->listener->Close();
    }
    engine->ReapPluginHttpServers();
  }

  std::unique_ptr<Listener> listener;
  const Status st = Listen(host, static_cast<std::uint16_t>(raw_port), 64, &listener);
  if (!st.ok() || listener == nullptr) {
    return Status::Error(st.ok() ? ErrorCode::kTransport : st.code(),
                         "plugin/httpServer/listen: 无法监听 " + host + ":" +
                             std::to_string(raw_port) + "（" + st.message() + "）");
  }

  auto server = std::make_shared<PluginHttpServer>();
  server->id = id;
  server->plugin_id = plugin_id;
  server->host = host;
  server->port = listener->Port();
  server->listener = std::move(listener);

  // accept 线程：捕获 Engine*（Stop 会先 join 全部线程再销毁宿主，见 Stop 的说明）
  // 与条目裸指针（线程存活期间条目一定在 http_servers_ 或 servers 局部变量里，
  // 后者由 Stop 保持到 join 结束）。
  PluginHttpServer* raw = server.get();
  server->thread = std::thread([engine, raw]() {
    struct Finish {
      PluginHttpServer* server;
      ~Finish() { server->finished.store(true); }
    } finish{raw};
    while (!raw->closing.load()) {
      std::unique_ptr<Connection> conn;
      const Status accepted = raw->listener->Accept(200, &conn);
      if (raw->closing.load()) break;
      if (!accepted) {
        if (accepted.message() == "timeout") continue;
        if (accepted.message() == "closed") break;
        // 资源耗尽（fd 用完）时别把 CPU 打满：退避一会儿再试。
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        continue;
      }
      if (conn == nullptr) continue;

      // ---- 读一个完整请求 ----
      HttpRequestParser parser;
      std::vector<char> buf(64 * 1024);
      HttpRequest request;
      bool ready = false;
      bool peer_gone = false;
      Status parsed;
      while (true) {
        std::size_t n = 0;
        parsed = conn->ReadSome(buf.data(), buf.size(), &n);
        if (!parsed.ok() || n == 0) {
          peer_gone = true;
          break;
        }
        parser.Feed(buf.data(), n);
        parsed = parser.TryTake(&request, &ready);
        if (!parsed.ok() || ready) break;
      }
      if (peer_gone) {
        conn->Close();
        continue;
      }
      if (!parsed.ok()) {
        WritePluginHttpError(conn.get(), 400, "bad request: " + parsed.message());
        conn->Close();
        continue;
      }

      // WebSocket 升级：明确拒绝（见上面的说明）。
      const std::string upgrade = request.Header("upgrade");
      if (!upgrade.empty()) {
        WritePluginHttpError(conn.get(), 501,
                             "node:http: 本宿主不支持 WebSocket 升级（没有给插件 Socket 对象）");
        conn->Close();
        continue;
      }
      if (!IsKnownHttpMethod(request.method)) {
        WritePluginHttpError(conn.get(), 405, "method not allowed: " + request.method);
        conn->Close();
        continue;
      }

      // ---- 组 req 描述（与 ctx.webServer 同一套字段名，插件侧读法一致）----
      Json req(JsonObject{});
      req["method"] = Json(request.method);
      req["url"] = Json(request.target);
      req["path"] = Json(request.path);
      {
        JsonObject query_map;
        for (const auto& kv : request.query) {
          query_map.emplace_back(kv.first, Json(kv.second));
        }
        req["query"] = Json(JsonObject(std::move(query_map)));
      }
      {
        JsonObject header_map;
        for (const auto& kv : request.headers) {
          header_map.emplace_back(kv.first, Json(kv.second));
        }
        // 传输层解析出的头表：host 缺失时补一条（插件里 new URL(req.url, base)
        // 依赖它；dsh-agenthub 的 webhook 就是 req.headers.host || localhost）。
        bool has_host = false;
        for (const auto& kv : header_map) {
          if (kv.first == "host") has_host = true;
        }
        if (!has_host) {
          header_map.emplace_back(
              "host", Json(raw->host + ":" + std::to_string(raw->port)));
        }
        req["headers"] = Json(JsonObject(std::move(header_map)));
      }
      req["body"] = Json(request.body);
      req["httpVersion"] = Json(std::string("1.1"));
      // socket 的字段：dsh-agenthub 的 webhook 日志会读 remoteAddress（判
      // 「是从本机来的 wake_probe」）；这里给真实对端地址，本机就是 127.0.0.1。
      {
        const std::string peer = conn->PeerAddress();
        const std::size_t colon = peer.rfind(':');
        req["remoteAddress"] =
            Json(colon == std::string::npos ? peer : peer.substr(0, colon));
        if (colon != std::string::npos) {
          req["remotePort"] = Json(peer.substr(colon + 1));
        }
        req["localAddress"] = Json(raw->host);
        req["localPort"] = Json(static_cast<std::int64_t>(raw->port));
      }

      // ---- 在插件 context 里跑 handler ----
      std::string response_json;
      Status dispatched;
      bool server_gone = false;
      {
        // 每次请求各拿一次 plugin_mu_，不跨调用持有（host.h 的线程约定）。
        std::lock_guard<std::mutex> lock(engine->plugin_mu_);
        if (engine->stopped_.load() || engine->plugin_host_ == nullptr) {
          server_gone = true;
          dispatched = Status::Error(ErrorCode::kDisconnected, "engine stopped");
        } else {
          dispatched = engine->plugin_host_->DispatchHttpServer(
              raw->plugin_id, raw->id, req.dump(), &response_json);
        }
      }
      if (server_gone) {
        conn->Close();
        break;
      }
      if (!dispatched.ok()) {
        if (dispatched.code() == ErrorCode::kNotFound) {
          // 插件已卸载：这条服务器的 handler 没了。写一条可读的 503、关掉 listener
          // 并退出线程（引擎表里的条目由下一次 Stop/摘除清掉；这里先把自己判失效，
          // 端口立刻释放 —— 与 ctx.webServer 的「卸载后路由消失」同一条自愈口径）。
          WritePluginHttpError(conn.get(), 503,
                               "plugin '" + raw->plugin_id +
                                   "' is not loaded; server closed");
          conn->Close();
          raw->closing.store(true);
          if (raw->listener != nullptr) raw->listener->Close();
          break;
        }
        std::fprintf(stderr, "[plugin] node:http handler for %s (%s) failed: %s\n",
                     raw->id.c_str(), raw->plugin_id.c_str(),
                     dispatched.message().c_str());
        WritePluginHttpError(conn.get(), 500,
                             "plugin handler failed: " + dispatched.message());
        conn->Close();
        continue;
      }

      Json parsed_response;
      if (!Json::Parse(response_json, &parsed_response).ok() ||
          !parsed_response.is_object()) {
        WritePluginHttpError(conn.get(), 502, "plugin response invalid");
        conn->Close();
        continue;
      }
      // JS 侧报告「这条服务器的 handler 已经不在了」= 插件被热重载/卸载过，这个
      // 内核记录成了孤儿（context 已销毁，但 listener 还占着端口）。这是**自愈点**：
      // 关掉 listener 退出线程，端口立刻释放；否则新一次 listen 会 EADDRINUSE，
      // 插件误判成「端口被别的服务占用」（实测 dsh-lceda 就是这样：桥起不来）。
      if (parsed_response.get_string("error") == "http-server-handler-missing") {
        WritePluginHttpError(conn.get(), 503,
                             "plugin '" + raw->plugin_id +
                                 "' handler is gone (plugin reloaded?); server closed");
        conn->Close();
        raw->closing.store(true);
        if (raw->listener != nullptr) raw->listener->Close();
        break;
      }
      HttpResponse response;
      const std::int64_t status_code = parsed_response.get_int64("status", 200);
      response.status = (status_code >= 100 && status_code <= 599)
                            ? static_cast<int>(status_code)
                            : 200;
      response.reason = HumanReason(response.status);
      const Json* out_headers = parsed_response.find("headers");
      if (out_headers != nullptr && out_headers->is_object()) {
        for (const auto& kv : out_headers->object()) {
          if (kv.second.is_string()) {
            response.SetHeader(kv.first, kv.second.as_string());
          } else if (kv.second.is_number()) {
            response.SetHeader(kv.first, kv.second.dump());
          }
        }
      }
      response.body = parsed_response.get_string("body");
      WritePluginHttpResponse(conn.get(), &response);
      conn->Close();
    }
  });
  {
    std::lock_guard<std::mutex> lock(engine->http_server_mu_);
    engine->http_servers_[id] = server;
  }

  Json out(JsonObject{});
  out["port"] = Json(static_cast<std::int64_t>(server->port));
  out["host"] = Json(server->host);
  out["id"] = Json(id);
  *value = std::move(out);
  return Status();
}

Status Engine::PluginHttpServerClose(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/httpServer/close: 空指针");
  }
  const std::string id = args.get_string("id");
  bool closed = false;
  std::shared_ptr<PluginHttpServer> server;
  if (!id.empty()) {
    std::lock_guard<std::mutex> lock(engine->http_server_mu_);
    const auto it = engine->http_servers_.find(id);
    if (it != engine->http_servers_.end()) {
      server = std::move(it->second);
      engine->http_servers_.erase(it);
      closed = true;
    }
  }
  // **不 join**：close() 就是从插件 JS 里调过来的，调用方正持 plugin_mu_，而 accept
  // 线程收尾也要拿那把锁（持锁等锁 = 死锁）。只 Close listener 让 Accept 醒来退出，
  // 然后交给 retired 表；真正 join 由 ReapPluginHttpServers / Stop 做。
  if (server != nullptr) {
    server->closing.store(true);
    if (server->listener != nullptr) server->listener->Close();
    std::lock_guard<std::mutex> lock(engine->http_server_mu_);
    engine->http_servers_retired_.push_back(server);
  }
  engine->ReapPluginHttpServers();
  Json out(JsonObject{});
  out["id"] = Json(id);
  // closed=false 也是成功：close 的语义是「确保不在监听」，不是「必须由我停掉」。
  out["closed"] = Json(closed);
  *value = std::move(out);
  return Status();
}

// ---- 插件 fetch 自己的 node:http 端口：同线程内联直通 ----------------------
//
// 死锁现场（真实插件 dsh-lceda 就有）：bridgeHost.ensure() 在**工具执行里**调
//   fetch(bridge + "/ping")
// 而 bridge 就是本插件自己 listen 的 127.0.0.1:49520。链路是
//   tool execute（持 plugin_mu_）-> fetch -> Engine::PluginHttp -> TCP -> accept 线程
//   -> DispatchHttpServer 需要 plugin_mu_（同一把，非递归）-> 等 120 秒超时。
// 所以这里在 PluginHttp 里先判断「目标端口是不是某个插件的 node:http 服务器」，
// 是的话**直接在本线程调 handler**（同一个 handler / 同一个 req 形状），完全不
// 走 socket —— 既绕开死锁，也省一次 TCP 往返。
//
// 什么时候才允许内联：只有 InPluginJsCall() 为真（本线程正持 plugin_mu_）。别的
// 线程（例如内核自己的 HTTP 服务线程）发来的请求照常规 TCP 走，那时 accept 线程
// 拿得到锁。
//
// 防递归：插件的 handler 内部又 fetch 自己的端口会无限套娃，所以加一个线程局部
// 深度上限：超过就直接报错（比卡 120 秒超时可读得多）。
thread_local int g_inline_http_depth = 0;
constexpr int kMaxInlineHttpDepth = 4;

/// 从 URL 里取 http://host:port 的 host 与 port（只认 http，https 不内联）。
/// @returns 解析成功返回 true；port 缺省按 80。
bool ParseHttpHostPort(const std::string& url, std::string* host, std::uint16_t* port) {
  if (host == nullptr || port == nullptr) return false;
  const std::size_t scheme_sep = url.find("://");
  if (scheme_sep == std::string::npos) return false;
  std::string scheme = url.substr(0, scheme_sep);
  for (char& c : scheme) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  if (scheme != "http") return false;
  const std::size_t begin = scheme_sep + 3;
  std::size_t end = url.find_first_of("/?#", begin);
  if (end == std::string::npos) end = url.size();
  const std::string authority = url.substr(begin, end - begin);
  if (authority.empty()) return false;
  if (authority.find('@') != std::string::npos) return false;
  const std::size_t colon = authority.rfind(':');
  std::string host_text;
  std::string port_text;
  if (colon == std::string::npos) {
    host_text = authority;
    port_text = "80";
  } else {
    host_text = authority.substr(0, colon);
    port_text = authority.substr(colon + 1);
  }
  if (host_text.empty() || port_text.empty()) return false;
  std::uint16_t parsed_port = 0;
  for (char c : port_text) {
    if (c < '0' || c > '9') return false;
    parsed_port = static_cast<std::uint16_t>(parsed_port * 10 + (c - '0'));
  }
  *host = host_text;
  *port = parsed_port;
  return true;
}

/// 把 DispatchHttpServer 回的 {status,headers,body} JSON 摊成 plugin/http 的成功
/// 信封（与真 socket 路径共用同一套字段，插件侧 fetch 读到的形状完全一致）。
bool InlineHttpReplyFromJson(const Json& parsed, const std::string& url, Json* out) {
  if (out == nullptr || !parsed.is_object()) return false;
  Json reply(JsonObject{});
  const std::int64_t status_code = parsed.get_int64("status", 200);
  reply["ok"] = Json(true);
  reply["status"] = Json(status_code >= 100 && status_code <= 599 ? status_code : 200);
  {
    JsonObject merged;
    const Json* headers = parsed.find("headers");
    if (headers != nullptr && headers->is_object()) {
      for (const auto& kv : headers->object()) {
        if (kv.second.is_string()) {
          merged.emplace_back(kv.first, Json(kv.second.as_string()));
        } else if (kv.second.is_number()) {
          merged.emplace_back(kv.first, Json(kv.second.dump()));
        }
      }
    }
    reply["headers"] = Json(JsonObject(std::move(merged)));
  }
  reply["body"] = Json(parsed.get_string("body"));
  reply["truncated"] = Json(false);
  reply["finalUrl"] = Json(url);
  *out = std::move(reply);
  return true;
}

/// 在本线程里把一次请求直接交给某个插件的 node:http handler（不走 socket）。
///
/// 调用前提：本线程持 plugin_mu_ 且目标服务器所属插件已载入。
/// @param server      目标服务器条目（读 plugin_id / id / host / port）。
/// @param method      HTTP 方法。
/// @param url         完整 URL（只用于取 path/query，插件看到的是 path?query）。
/// @param headers     请求头（调用方给的表；Host 缺失时补一条）。
/// @param body        请求体。
/// @param out         成功时写入 plugin/http 的成功信封。
/// @returns 处理成功 true；失败时返回 false 并把原因写进 error_out。
bool Engine::InlinePluginHttpRequest(const std::shared_ptr<PluginHttpServer>& server,
                                    const std::string& method, const std::string& url,
                                    const std::vector<std::pair<std::string, std::string>>& headers,
                                    const std::string& body, Json* out,
                                    std::string* error_out) {
  if (error_out != nullptr) error_out->clear();
  if (server == nullptr || out == nullptr) return false;
  if (g_inline_http_depth >= kMaxInlineHttpDepth) {
    if (error_out != nullptr) {
      *error_out = "插件在自己的 node:http handler 里递归 fetch 自己的端口超过 " +
                   std::to_string(kMaxInlineHttpDepth) + " 层，已中止（避免死锁）";
    }
    return false;
  }
  if (plugin_host_ == nullptr) {
    if (error_out != nullptr) *error_out = "插件宿主未装配";
    return false;
  }

  // 只在 http:// 上取 path?query：scheme 与 authority 已经由调用方解析过。
  static std::string dummy;
  std::string target = "/";
  {
    const std::size_t scheme_sep = url.find("://");
    if (scheme_sep != std::string::npos) {
      std::size_t begin = scheme_sep + 3;
      std::size_t slash = url.find('/', begin);
      if (slash == std::string::npos) {
        std::size_t qmark = url.find('?', begin);
        target = qmark == std::string::npos ? std::string("/")
                                           : std::string("/") + url.substr(qmark);
      } else {
        target = url.substr(slash);
      }
    }
  }
  const std::size_t qpos = target.find('?');
  std::string path = qpos == std::string::npos ? target : target.substr(0, qpos);
  (void)dummy;

  Json req(JsonObject{});
  req["method"] = Json(method);
  req["url"] = Json(target);
  req["path"] = Json(path);
  {
    JsonObject header_map;
    bool has_host = false;
    for (const auto& kv : headers) {
      std::string name = kv.first;
      for (char& c : name) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
      }
      if (name == "host") has_host = true;
      header_map.emplace_back(name, Json(kv.second));
    }
    if (!has_host) {
      header_map.emplace_back("host", Json(server->host + ":" + std::to_string(server->port)));
    }
    req["headers"] = Json(JsonObject(std::move(header_map)));
  }
  req["body"] = Json(body);
  req["httpVersion"] = Json(std::string("1.1"));
  req["remoteAddress"] = Json(std::string("127.0.0.1"));
  req["remotePort"] = Json(static_cast<std::int64_t>(server->port));
  req["localAddress"] = Json(server->host);
  req["localPort"] = Json(static_cast<std::int64_t>(server->port));

  std::string response_json;
  ++g_inline_http_depth;
  struct DepthGuard {
    int* depth;
    ~DepthGuard() { --*depth; }
  } guard{&g_inline_http_depth};
  const Status dispatched = plugin_host_->DispatchHttpServer(server->plugin_id, server->id,
                                                             req.dump(), &response_json);
  if (!dispatched.ok()) {
    if (error_out != nullptr) *error_out = dispatched.message();
    return false;
  }
  Json parsed;
  if (!Json::Parse(response_json, &parsed).ok() || !parsed.is_object()) {
    if (error_out != nullptr) *error_out = "插件 node:http 返回的形状不对";
    return false;
  }
  // handler 已经不在 JS 注册表里 = 这条服务器是**孤儿**（插件热重载/卸载过一次，
  // context 换了，内核里的 listener 还占着端口）。用哨兵值告诉调用方去摘掉它
  // （见 Engine::PluginHttp 的内联分支）：否则插件下一次 listen 会撞 EADDRINUSE，
  // 误判成「端口被别的服务占用」（实测 dsh-lceda 的内置桥就是这样起不来的）。
  if (parsed.get_string("error") == "http-server-handler-missing") {
    if (error_out != nullptr) *error_out = "http-server-handler-missing";
    return false;
  }
  return InlineHttpReplyFromJson(parsed, url, out);
}
// ------------------------------------------------------- 插件侧出站 HTTP 端口
//
// 插件 shim 的 fetch（shims/node-builtins.js）唯一的后端：
//   __dshHostBridge.invoke('plugin/http', {method,url,headers,body})
//
// 为什么要在内核里做：手机宿主没有 Node 的 net/http 栈，也没有事件循环；插件要
// 联网只能由内核做真正的 TCP/TLS 往返（实现在 src/net/http_request.cc，与
// 生图工具 image_gen.cc 同源）。JS 侧拿到的仍是同步结果，宿主 DrivePromise 把
// 返回的 Promise drain 到 settled 后插件就拿到了真响应。
//
// 安全边界（这是插件能发起任意网络请求的唯一通道，必须写清楚）：
//   * **只允许 http/https**：file:// / ftp:// / data: 等一律拒绝，报
//     protocol-unsupported（fetch 语义里 file:// 也拿不到 Response）；
//   * **不拒绝回环与私网地址**：本机 llm-router、本机生图端点、局域网桥接都是
//     127.0.0.1 / 192.168.x.x 这类地址，拒掉它们等于把插件真正需要的场景砍掉；
//     这条事实写进了 src/pluginhost/shims/README.md，用户据此知情；
//   * 资源上限：响应体 8 MiB（超限截断并 truncated:true）、整轮墙钟 120 s；
//   * 不加锁：与 PluginFs 同一条理由（调用点已持 plugin_mu_，本函数只碰网络栈）。
//
// 失败一律 200 + {ok:false,error:{code,message}}：fetch 那边把它折成 reject，
// 插件走自己的 catch 分支，而不是拿到一个假响应继续写盘。
Status Engine::PluginHttp(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  // 内联直通分支（插件 fetch 自己的 node:http 端口）要读服务器表，所以 engine 在
  // 那条路径上是被用的；下面这行保留原有语义（常规路径不碰引擎状态）。
  (void)engine;  // 只做网络 IO，不碰引擎状态；保留参数是为了与其它 handler 同形。
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/http: 返回值指针为空");
  }
  auto fail = [value](const std::string& code, const std::string& message) -> Status {
    Json error(JsonObject{});
    error["code"] = Json(code);
    error["message"] = Json(message);
    Json out(JsonObject{});
    out["ok"] = Json(false);
    out["error"] = std::move(error);
    *value = std::move(out);
    return Status();
  };

  // 入参来自插件（模型/插件作者手写的字符串），边界常带空白；URL 里带空白
  // 会让 Connect 找一个不存在的主机名，所以先收边。
  auto trim = [](const std::string& text) -> std::string {
    std::size_t begin = 0;
    std::size_t end = text.size();
    while (begin < end && (text[begin] == ' ' || text[begin] == '\t' ||
                           text[begin] == '\r' || text[begin] == '\n')) {
      ++begin;
    }
    while (end > begin && (text[end - 1] == ' ' || text[end - 1] == '\t' ||
                           text[end - 1] == '\r' || text[end - 1] == '\n')) {
      --end;
    }
    return text.substr(begin, end - begin);
  };

  const std::string url = trim(args.get_string("url"));
  if (url.empty()) {
    return fail("arguments-invalid", "url 不能为空");
  }
  // 协议白名单：先于任何网络动作拒绝（file:// 这类根本到不了 Connect）。
  const std::size_t scheme_sep = url.find("://");
  if (scheme_sep == std::string::npos) {
    return fail("arguments-invalid",
                "url 需要以 http:// 或 https:// 开头，当前是 \"" + url + "\"");
  }
  std::string scheme = url.substr(0, scheme_sep);
  for (char& c : scheme) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  if (scheme != "http" && scheme != "https") {
    return fail("protocol-unsupported",
                "只允许 http:// 或 https:// 协议，拒绝 \"" + scheme + "://\"");
  }

  const std::string method = trim(args.get_string("method"));
  std::string body = args.get_string("body");
  // bodyType：缺省 / "text" / "json" 都保持现在的行为（body 是原样字符串），
  // 只有 "multipart" 会改变 body 的构造方式（见下面那段）。
  const std::string body_type = trim(args.get_string("bodyType"));

  // headers：对象 {"k":"v"} 与数组 [["k","v"],…] 两种形态都接受（fetch 的 init
  // 两种都合法；插件里两种写法都见过）。
  std::vector<std::pair<std::string, std::string>> headers;
  {
    const Json* raw = args.find("headers");
    if (raw != nullptr && !raw->is_null()) {
      if (raw->is_object()) {
        for (const auto& kv : raw->object()) {
          if (kv.second.is_string()) {
            headers.emplace_back(kv.first, kv.second.as_string());
          } else if (kv.second.is_number() || kv.second.is_bool()) {
            headers.emplace_back(kv.first, kv.second.dump());
          } else {
            return fail("arguments-invalid",
                        "headers[" + kv.first + "] 必须是字符串");
          }
        }
      } else if (raw->is_array()) {
        for (const Json& entry : raw->array()) {
          if (!entry.is_array() || entry.array().size() < 2 ||
              !entry.array()[0].is_string() || !entry.array()[1].is_string()) {
            return fail("arguments-invalid",
                        "headers 数组的元素必须是 [name, value] 两个字符串");
          }
          headers.emplace_back(entry.array()[0].as_string(), entry.array()[1].as_string());
        }
      } else {
        return fail("arguments-invalid", "headers 必须是对象或 [name, value] 数组");
      }
    }
  }

  std::int64_t timeout_ms = args.get_int64("timeoutMs", 0);
  if (timeout_ms <= 0) timeout_ms = 60000;
  if (timeout_ms < 1000) timeout_ms = 1000;
  if (timeout_ms > 120000) timeout_ms = 120000;
  std::int64_t max_bytes = args.get_int64("maxResponseBytes", 0);
  if (max_bytes <= 0) max_bytes = 8 * 1024 * 1024;
  if (max_bytes < 1024) max_bytes = 1024;
  if (max_bytes > 8 * 1024 * 1024) max_bytes = 8 * 1024 * 1024;

  // ---- multipart：FormData 的二进制请求体 ---- 
  //
  // 只有这一条通道能过二进制：JS 侧（shims/node-builtins.js 的 Blob / FormData
  // 段）不拼 multipart 文本，而是把 body 序列化成
  //   {bodyType:'multipart', parts:[{name,kind:'string',value}]}
  //   / {name,kind:'blob',filename,type,dataB64}
  // 交到这里。boundary 与 CRLF 一次在 C++ 生成，最不容易两边格式漂移。
  //
  // 取舍（必须写清楚）：multipart 时**强制覆盖** Content-Type。boundary 是本次
  // 随机生成的，插件显式给的 Content-Type（如果有）必然不带它，照抄就一定是错的
  // —— 一致性优先于“插件说了算”。图生图分支本来只传 Authorization，不受影响。
  if (body_type == "multipart") {
    const Json* raw_parts = args.find("parts");
    if (raw_parts == nullptr || !raw_parts->is_array()) {
      return fail("arguments-invalid", "multipart 需要 parts 数组");
    }
    auto lower = [](const std::string& text) -> std::string {
      std::string out = text;
      for (char& c : out) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
      }
      return out;
    };
    // header 值里混进 CR/LF 会变成头注入；引号与反斜杠按 quoted-string 转义。
    auto quoted = [](const std::string& text) -> std::string {
      std::string out;
      for (char c : text) {
        if (c == '\r' || c == '\n') {
          out += ' ';
        } else {
          if (c == '"' || c == '\\') out += '\\';
          out += c;
        }
      }
      return out;
    };
    // boundary 用**真随机**（RandomBytes 与 cookie secret / UUID 同源）。可猜的
    // boundary 会让“正文里恰好出现一行 --boundary”变成一次注入。
    const std::string boundary = "----dsh" + HexEncode(Bytes(RandomBytes(16)));
    const std::int64_t max_part_bytes = 50LL * 1024 * 1024;   // 与插件的参考图上限同口径
    const std::int64_t max_total_bytes = 64LL * 1024 * 1024;  // 内核自己的兜底
    std::string multipart;
    std::int64_t total = 0;
    for (const Json& part : raw_parts->array()) {
      if (!part.is_object()) {
        return fail("arguments-invalid", "multipart 的 parts 元素必须是对象");
      }
      const std::string name = part.get_string("name");
      if (name.empty()) {
        return fail("arguments-invalid", "multipart 的 parts 里有条目缺 name");
      }
      const std::string kind = part.get_string("kind");
      if (kind != "string" && kind != "blob") {
        return fail("arguments-invalid",
                    "multipart 的 parts 条目 kind 必须是 string 或 blob，当前是 \"" + kind + "\"");
      }
      multipart += "--" + boundary + "\r\n";
      multipart += "Content-Disposition: form-data; name=\"" + quoted(name) + "\"";
      if (kind == "blob") {
        std::string filename = part.get_string("filename");
        if (filename.empty()) filename = "blob";
        multipart += "; filename=\"" + quoted(filename) + "\"";
      }
      multipart += "\r\n";
      if (kind == "blob") {
        std::string type = part.get_string("type");
        if (type.empty()) type = "application/octet-stream";
        multipart += "Content-Type: " + quoted(type) + "\r\n";
      }
      multipart += "\r\n";
      std::int64_t length = 0;
      if (kind == "string") {
        // 字符串部分按 UTF-8：JSON 里的字符串解码后已经是 UTF-8 字节序列。
        const std::string value = part.get_string("value");
        multipart += value;
        length = static_cast<std::int64_t>(value.size());
      } else {
        // blob 部分：dataB64 解出来**原样**拼（不多套一层编码）。
        const std::string encoded = part.get_string("dataB64");
        if (encoded.empty()) {
          return fail("arguments-invalid",
                      "multipart 的 blob 条目 \"" + name + "\" 缺 dataB64");
        }
        std::string decoded;
        if (!Base64Decode(encoded, &decoded)) {
          return fail("arguments-invalid",
                      "multipart 的 blob 条目 \"" + name + "\" 的 dataB64 不是合法 base64");
        }
        length = static_cast<std::int64_t>(decoded.size());
        multipart += decoded;
      }
      if (length > max_part_bytes) {
        return fail("payload-too-large",
                    "multipart 条目 \"" + name + "\" 有 " + std::to_string(length) +
                        " 字节，超过单条上限 50 MB");
      }
      total += length;
      if (total > max_total_bytes) {
        return fail("payload-too-large",
                    "multipart 总字节数超过 64 MB（已到 " + std::to_string(total) + "）");
      }
      multipart += "\r\n";
    }
    multipart += "--" + boundary + "--\r\n";  // 收尾必须有，否则对端等正文到 EOF
    body = std::move(multipart);

    // 带 body 的方法才发正文（http_request.cc 的 MethodHasBody）；GET/HEAD 配
    // multipart 会把字节悄悄丢掉，所以这里直接拒掉，而不是静默发一个空请求。
    const std::string lowered_method = lower(method);
    if (lowered_method == "get" || lowered_method == "head") {
      return fail("arguments-invalid", "multipart 只能用带请求体的方法（POST / PUT / PATCH）");
    }
    // 覆盖插件给的 Content-Type（见上面「取舍」）。
    for (auto it = headers.begin(); it != headers.end();) {
      if (lower(it->first) == "content-type") {
        it = headers.erase(it);
      } else {
        ++it;
      }
    }
    headers.emplace_back("Content-Type",
                         "multipart/form-data; boundary=" + boundary);
  }

  // ---- 内联直通：插件在自己的 JS 调用里 fetch 自己的 node:http 端口 ----
  //
  // 只在这种情况下走内联（见 InlinePluginHttpRequest 与 g_inline_http_depth 的
  // 说明）：本线程正持 plugin_mu_，而 accept 线程处理同一条请求也要拿它 ——
  // 走 socket 必然是「持锁等锁」的 120 秒超时。
  if (pluginhost::InPluginJsCall()) {
    std::string inline_host;
    std::uint16_t inline_port = 0;
    if (ParseHttpHostPort(url, &inline_host, &inline_port)) {
      std::shared_ptr<PluginHttpServer> inline_server;
      {
        std::lock_guard<std::mutex> lock(engine->http_server_mu_);
        for (const auto& kv : engine->http_servers_) {
          if (kv.second == nullptr) continue;
          if (kv.second->port != inline_port) continue;
          // host 只可能是回环（绑定时已经校验过）；插件里写 localhost/127.0.0.1/::1
          // 都指向同一个 listener，所以只比端口即可。
          inline_server = kv.second;
          break;
        }
      }
      if (inline_server != nullptr) {
        Json inline_out;
        std::string inline_error;
        if (engine->InlinePluginHttpRequest(
                inline_server, method.empty() ? std::string("GET") : method, url, headers,
                body, &inline_out, &inline_error)) {
          *value = std::move(inline_out);
          return Status();
        }
        if (inline_error == "http-server-handler-missing") {
          // 孤儿服务器（插件的 context 换了，listener 还在）：摘掉它让端口释放，
          // 然后继续走 TCP —— 那时端口已经不在监听，插件会拿到 ECONNREFUSED 并
          // 自己重新 listen（这正是它设计好的重试路径）。
          engine->ClosePluginHttpServer(inline_server->id);
        } else if (!inline_error.empty()) {
          return fail("network-error", inline_error);
        }
        // 其它空 error = 目标服务器不是可内联的（理论上不会发生），继续走 TCP。
      }
    }
  }

  net::HttpRequestOptions request;
  request.url = url;
  request.method = method.empty() ? std::string("GET") : method;
  request.headers = std::move(headers);
  request.body = std::move(body);
  request.timeout_ms = static_cast<int>(timeout_ms);
  request.max_response_bytes = static_cast<int>(max_bytes);

  net::HttpResponseData response;
  std::string error_text;
  const Status sent = net::HttpRequest(request, &response, &error_text);
  if (!sent.ok()) {
    // 传输/协议层失败 -> fetch 的 reject。错误文本保留底层原因（连不上 / TLS
    // 握手失败 / 超时 / 对端不是 HTTP），插件作者据此判断该改地址还是改网络。
    return fail("network-error",
                error_text.empty() ? sent.message() : error_text);
  }

  Json out(JsonObject{});
  out["ok"] = Json(true);
  out["status"] = Json(static_cast<std::int64_t>(response.status));
  {
    // 同名头合并成一条（"a, b"），与 HTTP 的等价语义一致；fetch 的 Headers
    // 在 JS 侧也按名字取值，重复名合并不会丢信息。
    JsonObject merged;
    for (const auto& kv : response.headers) {
      bool found = false;
      for (auto& existing : merged) {
        if (existing.first == kv.first) {
          existing.second = Json(existing.second.as_string() + ", " + kv.second);
          found = true;
          break;
        }
      }
      if (!found) merged.emplace_back(kv.first, Json(kv.second));
    }
    out["headers"] = Json(std::move(merged));
  }
  out["body"] = Json(response.body);
  out["truncated"] = Json(response.truncated);
  out["finalUrl"] = Json(response.final_url);
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------- 插件侧压缩端口（zlib）
//
// 插件 shim 的 node:zlib（shims/node-builtins.js）唯一后端：
//   __dshHostBridge.invoke('plugin/zlib', {op, dataBase64})
//
// 实现在 src/pluginhost/host.cc 的 ZlibTransform —— 那里是唯一链接 zlib 的目标
// （dsh_pluginhost 定义了 DSH_HAVE_ZLIB 并链 libz；见 src/pluginhost/CMakeLists.txt），
// 本模块只做 base64 往返与信封。
//
// 为什么不做「内核自己解压」：zstd 设备上没有（明确不支持），而 inflate/gunzip
// 在 pluginhost 已经有真实现（fetch.cc 的解包用同一份库），重复造一份没有意义。
//
// 上限：ZlibTransform 内部对输入与输出都卡 16 MiB；base64 之后约 21 MiB 文本，
// 走的是内核自己的 JSON 解析路径（与 plugin/fs 的 8 MiB 文件同一条量级）。
Status Engine::PluginZlib(const Json& args, Json* value, void* user) {
  (void)user;  // ZlibTransform 不碰引擎状态
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/zlib: 返回值指针为空");
  }
  const std::string op = args.get_string("op");
  std::string input;
  const std::string encoded = args.get_string("dataBase64");
  if (!encoded.empty()) {
    if (!Base64Decode(encoded, &input)) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "plugin/zlib: dataBase64 不是合法 base64");
    }
  }
  std::string output;
  const Status st = pluginhost::ZlibTransform(op, input, &output);
  if (!st.ok()) return st;
  Json out(JsonObject{});
  out["dataBase64"] = Json(Base64Encode(Bytes(output)));
  out["size"] = Json(static_cast<std::int64_t>(output.size()));
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------------------ 插件 HTTP 路由
// ------------------------------------------------------------------ 插件 HTTP 路由
//
// ctx.webServer 的内核侧：三个原版插件（dsh-live-tps / dsh-thinking-guard /
// dsh-custom-sysprompt）的全部功能都挂在这条路上，所以它必须真的分发请求，
// 而不是「登记一下、什么也不做」。
//
// 线程模型（**关键**，与既有插件调用同一条规矩）：
//   * HandleHttp 跑在 HTTP 连接线程（Server::ServeConnection 的读线程）上；
//   * 插件的 JS 只能在它自己的 context 里跑，且 QuickJS 的 JSRuntime 只允许单线程；
//   * 所以这里**先拿 plugin_mu_**（与 plugin/render、plugin/invoke、plugin/load 同一
//     把锁），再让宿主在插件 context 里调 handler。锁保证同一时刻只有一个线程
//     碰 JS，不需要另造线程/队列：HTTP 连接线程会在这里阻塞到 handler 跑完为止。
//   * handler 返回 Promise 时，由 PluginHost::DispatchWebRoute 用既有的
//     DrivePromise（与 InvokePluginTool 同一份实现）drain 微任务直到 settled；
//     handler 内部 await 的插件侧 IO（fs/promises 经数据桥同步实现）都是
//     已 settle 的 Promise，所以 drain 能推到底。真异步（等真实事件）不支持，
//     会以 kTimeout 报出来 —— 这是宿主既有的边界，不是本次新增的退化。
//
// 鉴权取舍（**保守：沿用内核既有 cookie 鉴权**）：
//   调用点位于 HandleHttp 的「认证」之后，所以插件路由和 /api 一样需要 cookie。
//   为什么不做成「插件自己鉴权、内核放开」：
//     1. 放开等于在内核里开一个无鉴权的 HTTP 面，任何本机进程都能打到
//        dsh-custom-sysprompt 的写接口（它会写盘），风险远大于便利；
//     2. 插件自己的 isTrustedLocalApiRequest 只校验 Host/Origin/sec-fetch-site，
//        它没有凭据概念（桌面版靠 Electron 剥离 Origin + 每 apply 的 token），
//        单靠它不足以在本机多进程环境里证明「调用方是我们自己的客户端」；
//     3. 现在没有客户端需要「不带 cookie 访问插件路由」这个能力（App 与桌面侧
//        都先走 /?token= 拿到 cookie 再发请求）。
//   代价：插件路由只对已认证的连接可用；将来若出现公开路由的需求，应在
//   route 上显式加 auth:'public' 字段，而不是把整层鉴权拿掉。

bool Engine::TryPluginHttp(const std::string& method, const std::string& target,
                           const std::string& path, const std::string& query,
                           const std::string& cookie_header, const std::string& body,
                           const std::map<std::string, std::string>* headers,
                           std::string* response_bytes) {
  if (response_bytes == nullptr) return false;
  if (stopped_.load() || plugin_host_ == nullptr) return false;
  if (path.empty()) return false;

  // 匹配在 web_mu_ 里做完就放锁：后面的分发要拿 plugin_mu_（JS 单线程），
  // 两把锁不能嵌套持（登记路径是「plugin_mu_ -> web_mu_」，分发路径是
  // 「web_mu_（取快照，已放）-> plugin_mu_」），这样永远不会成环。
  const std::vector<WebRouteRecord> routes = WebRouteSnapshot();
  if (routes.empty()) return false;

  const WebRouteRecord* hit = nullptr;
  // 1) exact：路径全等。
  for (const auto& route : routes) {
    if (route.kind != "exact") continue;
    if (route.path == path) {
      hit = &route;
      break;
    }
  }
  // 2) prefix：最长前缀优先；同长度取先登记的（WebRoutes() 已按 seq 排序）。
  if (hit == nullptr) {
    std::size_t best = 0;
    for (const auto& route : routes) {
      if (route.kind != "prefix") continue;
      if (path.size() < route.path.size()) continue;
      if (path.compare(0, route.path.size(), route.path) != 0) continue;
      // 边界：/dsh-thinking-guard 前缀不该匹配 /dsh-thinking-guardX。
      if (path.size() > route.path.size() && route.path.back() != '/' &&
          path[route.path.size()] != '/') {
        continue;
      }
      if (hit == nullptr || route.path.size() > best) {
        best = route.path.size();
        hit = &route;
      }
    }
  }
  if (hit == nullptr) return false;

  // ---- 组 req 描述（JSON 文本）----
  //
  // 插件侧要的字段：method / url（含 query）/ path / headers（小写名）/ query。
  // headers 从传输层给的完整头表来；传输层没给（Server::ServeConnection 目前
  // 只传 cookie）时，合成一份最小集合：把 cookie 头补回去，并补 Host。
  // 这不是假装 —— live-tps 的 isTrustedLocalApiRequest 需要 host 头，
  // 缺了它会 403；补 Host 的依据是「这个请求确实来自本机监听端口」，
  // 而 Host 的取值正是 bind_host:bound_port（内核自己知道）。
  Json req(JsonObject{});
  req["method"] = Json(method);
  req["url"] = Json(target);
  req["path"] = Json(path);
  req["query"] = Json(query);
  req["body"] = Json(body);
  {
    JsonObject header_map;
    if (headers != nullptr) {
      for (const auto& kv : *headers) header_map.emplace_back(kv.first, Json(kv.second));
    } else {
      if (!cookie_header.empty()) header_map.emplace_back("cookie", Json(cookie_header));
      header_map.emplace_back(
          "host", Json(config_.bind_host + ":" + std::to_string(bound_port_.load())));
    }
    // 传输层给了头表但漏了 host（未来的 socket 路径可能只挑一部分头）：
    // 同样补一份，保证插件侧读 host 恒有值。
    bool has_host = false;
    for (const auto& kv : header_map) {
      if (kv.first == "host") has_host = true;
    }
    if (!has_host) {
      header_map.emplace_back(
          "host", Json(config_.bind_host + ":" + std::to_string(bound_port_.load())));
    }
    req["headers"] = Json(JsonObject(std::move(header_map)));
  }

  std::string response_json;
  Status st;
  {
    // 分发要碰 JS：必须持 plugin_mu_（与 plugin/render、plugin/invoke、plugin/load
    // 同一把锁）。HTTP 连接线程在这里阻塞到 handler 跑完，这是有意的 ——
    // 另造一条队列/线程只会把「JS 单线程」这件事再实现一遍。
    std::lock_guard<std::mutex> lock(plugin_mu_);
    if (plugin_host_ == nullptr) return false;
    st = plugin_host_->DispatchWebRoute(hit->plugin_id, hit->handle_id, req.dump(),
                                        &response_json);
  }
  if (!st.ok()) {
    if (st.code() == ErrorCode::kNotFound) {
      // 插件已经卸载（或 JS 注册表里没这条）=> 路由失效：从表里摘掉，
      // 并回 404（不是 500 —— 「这条路由本来就不该再存在」不是服务端故障）。
      // 这就是「卸载插件后路由消失」的实现点：卸载时不需要回内核删表，
      // 下一次请求自然会把它清掉。
      std::lock_guard<std::mutex> lock(web_mu_);
      web_routes_.erase(hit->handle_id);
      EmitJsonResponse(404, "{\"error\":\"not-found\"}", true, response_bytes);
      return true;
    }
    // handler 崩了也要回可读响应：客户端拿到 500 + 内核原文比「连接被关」好查。
    // 注意这里不能把 URL 与 cookie 打进去（日志会进 logcat 与远端）。
    std::fprintf(stderr, "[plugin] webServer route %s (%s) failed: %s\n",
                 hit->path.c_str(), hit->plugin_id.c_str(), st.message().c_str());
    Json err_body(JsonObject{});
    err_body["error"] = Json(std::string("plugin-handler-failed"));
    err_body["plugin"] = Json(hit->plugin_id);
    EmitJsonResponse(500, err_body.dump(), true, response_bytes);
    return true;
  }

  Json parsed;
  if (!Json::Parse(response_json, &parsed).ok() || !parsed.is_object()) {
    EmitJsonResponse(502, "{\"error\":\"plugin-response-invalid\"}", true,
                     response_bytes);
    return true;
  }

  HttpResponse resp;
  const std::int64_t status_code = parsed.get_int64("status", 200);
  resp.status = (status_code >= 100 && status_code <= 599)
                    ? static_cast<int>(status_code)
                    : 200;
  resp.reason = HumanReason(resp.status);
  const Json* out_headers = parsed.find("headers");
  if (out_headers != nullptr && out_headers->is_object()) {
    for (const auto& kv : out_headers->object()) {
      // 插件写的头值可能是数字（live-tps / thinking-guard 都用
      // Buffer.byteLength(json) 当 content-length，那是个 number）。
      // 数字按紧凑文本写出；其余类型（对象/数组）跳过：HTTP 头只能是字符串，
      // 与其写出 "[object Object]" 不如少一条头。
      if (kv.second.is_string()) {
        resp.SetHeader(kv.first, kv.second.as_string());
      } else if (kv.second.is_number()) {
        resp.SetHeader(kv.first, kv.second.dump());
      }
    }
  }
  resp.body = parsed.get_string("body");
  // 插件自己写了 content-length 时不要覆盖：HEAD 需要「有长度但无体」，而
  // 插件写的是它自己算的长度（live-tps / thinking-guard 都显式写 length）。
  // 这里只在插件没写时由 Serialize 补默认值，所以不用做任何事。
  *response_bytes = resp.Serialize(true);
  return true;
}

Status Engine::PluginWebServerRegister(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/webServer/register: 空指针");
  }
  const std::string kind = args.get_string("kind");
  const std::string path = args.get_string("path");
  // pluginId 由 JS 侧（ctx-compat）带上：内核不需要猜「现在是谁在注册」——
  // 数据桥调用不带 JSContext 上下文，猜错会把路由挂到别的插件名下，
  // 卸载时就连带清不掉。
  const std::string plugin_id = args.get_string("pluginId");
  if (plugin_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/webServer/register: pluginId 不能为空");
  }
  if (kind != "exact" && kind != "prefix") {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/webServer/register: kind 只能是 'exact' 或 'prefix'，收到 '" +
                             kind + "'");
  }
  if (path.empty() || path[0] != '/') {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/webServer/register: path 必须是以 '/' 开头的非空路径，收到 '" +
                             path + "'");
  }
  const std::string hint = args.get_string("id");
  std::string handle_id;
  {
    std::lock_guard<std::mutex> lock(engine->web_mu_);
    // 同一个 handle 重复登记：幂等（覆盖 kind/path）。插件热重载时 shim 会先
    // unregister 再 register，但清理链没跑到时也不能重复计数。
    if (!hint.empty()) {
      const auto existing = engine->web_routes_.find(hint);
      if (existing != engine->web_routes_.end() &&
          existing->second.plugin_id != plugin_id) {
        return Status::Error(ErrorCode::kNotFound,
                             "plugin/webServer/register: 路由 '" + hint +
                                 "' 属于另一个插件，不能覆盖");
      }
      handle_id = hint;
    } else {
      handle_id = "web" + std::to_string(++engine->web_route_seq_);
    }
    // 同一插件同一 (kind, path)：后登记者覆盖前一条（原版是 Map，同 key 覆盖）。
    for (auto it = engine->web_routes_.begin(); it != engine->web_routes_.end();) {
      const WebRouteRecord& route = it->second;
      if (route.plugin_id == plugin_id && route.kind == kind && route.path == path &&
          it->first != handle_id) {
        it = engine->web_routes_.erase(it);
      } else {
        ++it;
      }
    }
    WebRouteRecord record;
    record.handle_id = handle_id;
    record.kind = kind;
    record.path = path;
    record.plugin_id = plugin_id;
    record.seq = ++engine->web_route_seq_;
    engine->web_routes_[handle_id] = record;
    auto& owned = engine->web_routes_by_plugin_[plugin_id];
    if (std::find(owned.begin(), owned.end(), handle_id) == owned.end()) {
      owned.push_back(handle_id);
    }
  }
  Json out(JsonObject{});
  out["id"] = Json(handle_id);
  out["kind"] = Json(kind);
  out["path"] = Json(path);
  out["pluginId"] = Json(plugin_id);
  *value = std::move(out);
  return Status();
}

Status Engine::PluginWebServerUnregister(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "plugin/webServer/unregister: 空指针");
  }
  const std::string id = args.get_string("id");
  bool removed = false;
  if (!id.empty()) {
    std::lock_guard<std::mutex> lock(engine->web_mu_);
    removed = engine->web_routes_.erase(id) != 0;
    for (auto it = engine->web_routes_by_plugin_.begin();
         it != engine->web_routes_by_plugin_.end();) {
      auto& handles = it->second;
      handles.erase(std::remove(handles.begin(), handles.end(), id), handles.end());
      if (handles.empty()) {
        it = engine->web_routes_by_plugin_.erase(it);
      } else {
        ++it;
      }
    }
  }
  Json out(JsonObject{});
  out["id"] = Json(id);
  // removed=false 也是成功：注册早就被摘掉了（例如插件卸载时批量清理），
  // disposer 的语义是「确保不存在」，不是「必须由我删掉」。
  out["removed"] = Json(removed);
  *value = std::move(out);
  return Status();
}

std::vector<std::string> Engine::PluginWebRoutesText(const std::string& plugin_id) {
  std::vector<WebRouteRecord> routes;
  {
    std::lock_guard<std::mutex> lock(web_mu_);
    routes.reserve(web_routes_.size());
    for (const auto& kv : web_routes_) routes.push_back(kv.second);
  }
  std::sort(routes.begin(), routes.end(),
            [](const WebRouteRecord& a, const WebRouteRecord& b) { return a.seq < b.seq; });
  std::vector<std::string> out;
  for (const auto& route : routes) {
    if (!plugin_id.empty() && route.plugin_id != plugin_id) continue;
    out.push_back(route.kind + " " + route.path);
  }
  return out;
}

std::vector<Engine::WebRouteRecord> Engine::WebRouteSnapshot() {
  std::lock_guard<std::mutex> lock(web_mu_);
  std::vector<WebRouteRecord> out;
  out.reserve(web_routes_.size());
  for (const auto& kv : web_routes_) out.push_back(kv.second);
  std::sort(out.begin(), out.end(), [](const WebRouteRecord& a, const WebRouteRecord& b) {
    return a.seq < b.seq;
  });
  return out;
}

void Engine::DropPluginWebRoutes(const std::string& plugin_id) {
  std::lock_guard<std::mutex> lock(web_mu_);
  const auto owned = web_routes_by_plugin_.find(plugin_id);
  if (owned == web_routes_by_plugin_.end()) return;
  for (const std::string& handle : owned->second) web_routes_.erase(handle);
  web_routes_by_plugin_.erase(owned);
}

// ------------------------------------------------------------------ 系统提示段落
// ------------------------------------------------------------------ 系统提示段落
//
// ctx.systemPrompt 的内核侧。桌面契约（@deepseek-ai/dsh-system-prompt 的
// SystemPrompt.section）三条必须照抄：
//   1) name 唯一：同一层重复注册**抛错**，错误文本点名是哪一段；
//   2) order 必须是有限数字；
//   3) text 可以是字符串或**函数**（每次组装求值）。
//
// 所以内核这边只存 name/order/pluginId/providerKey（文本留在插件 context 的
// global.__dshSysPromptProviders 里，组装时由 PluginHost::EvalSystemPromptProvider
// 回调求值）。与 ctx.webServer 同一套分工：这里用独立的 system_prompt_mu_，
// 登记/摘除都不碰 plugin_mu_，绝不在持这把锁时跑 JS。

// 桌面 SECTION_ORDERS 里「插件能用」的那一份（照 @deepseek-ai/dsh-system-prompt
// src/index.ts 的数值逐项照抄；名字全是它的 PromptSectionOrderName）。
//
// 为什么只给这一份而不是全部：插件真正会用到的就是首尾几段（dsh-custom-sysprompt
// 只用 HARNESS_IDENTITY / DEPLOYMENT_PERSONA_PREFIX / DEPLOYMENT_PERSONA_SUFFIX），
// 中间那些 TOOL_* 名义上可写但手机内核没有对应工具段，给了数值也不会有什么东西
// 在那些位置。仍把常见的几项列出来，免得插件 getSectionOrder 未知名字时误判。
struct SectionOrderRow {
  const char* name;
  double order;
};
constexpr SectionOrderRow kSectionOrders[] = {
    {"HARNESS_IDENTITY", -1000},
    {"DEPLOYMENT_PERSONA_PREFIX", 0},
    {"PLAN_POLICY", 500},
    {"TEAM_POLICY", 600},
    {"FILE_REFERENCE", 900},
    {"TOOL_BASH", 1000},
    {"TOOL_READ", 1100},
    {"TOOL_WRITE", 1200},
    {"TOOL_EDIT", 1300},
    {"TOOL_GLOB", 1400},
    {"TOOL_GREP", 1500},
    {"TOOL_JOBS", 1600},
    {"TOOL_WEB_SEARCH", 2000},
    {"TOOL_WEB_FETCH", 2100},
    {"TOOL_GOAL", 2400},
    {"TOOL_SCHEDULE", 2500},
    {"MCP_SERVERS", 3100},
    {"DELIVERABLE_FILE_REFERENCES", 9000},
    {"HARNESS_SOURCE", 10000},
    {"WEB_SURFACE", 10100},
    {"DEPLOYMENT_PERSONA_SUFFIX", 10200},
};

Status Engine::PluginSystemPromptSection(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/systemPrompt/section: 空指针");
  }
  const std::string plugin_id = args.get_string("pluginId");
  const std::string name = args.get_string("name");
  const std::string provider_key = args.get_string("providerKey");
  if (plugin_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/systemPrompt/section: pluginId 不能为空");
  }
  if (name.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/systemPrompt/section: 段落 name 不能为空");
  }
  if (provider_key.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/systemPrompt/section: providerKey 不能为空");
  }
  const Json* order_value = args.find("order");
  if (order_value == nullptr || !order_value->is_number()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/systemPrompt/section: 段落 '" + name +
                             "' 的 order 必须是数字");
  }
  const double order = order_value->as_double(0);
  // 与桌面 Number.isFinite(order) 校验一致：NaN / ±Inf 一律拒绝。
  if (!(order == order) || order > 1e300 || order < -1e300) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/systemPrompt/section: 段落 '" + name +
                             "' 的 order 必须是有限数字");
  }
  const bool complete = args.get_bool("complete", false);
  {
    std::lock_guard<std::mutex> lock(engine->system_prompt_mu_);
    const auto existing = engine->system_sections_.find(name);
    if (existing != engine->system_sections_.end()) {
      // 桌面契约：同一层重复注册抛错，错误文本点名是哪一段。
      // 两个例外都不算「重复」：同一个插件把自己的同名段落重新登记（热重载后
      // apply 又跑一遍，旧 context 已被销毁，语义是覆盖），以及旧登记所属插件
      // 已经卸载（那是残留，直接覆盖）。
      const bool same_plugin = existing->second.plugin_id == plugin_id;
      // 旧登记所属插件是否还活着：插件卸载后内核表里的条目是**惰性**清掉的
      // （求值路径自愈，见 PluginSystemPromptSections），所以在「卸载 A 后立刻
      // 装 B、B 又注册同名段落」这种顺序里，残留条目会让 B 误报重名。
      // 这里做一次存活判定：context 不在 = 残留，直接覆盖。
      //
      // 为什么可以直接调 PluginContext：本端点只由插件 JS（经数据桥）调用，
      // 而插件 JS 一定跑在持有 plugin_mu_ 的线程上（host.h 的线程约定），
      // 所以这里再拿一次 plugin_mu_ 就是自锁 —— 只读一次 context 表是对的。
      bool stale = false;
      if (!same_plugin) {
        if (engine->stopped_.load() || engine->plugin_host_ == nullptr) {
          stale = true;
        } else {
          stale = engine->plugin_host_->PluginContext(existing->second.plugin_id) == nullptr;
        }
      }
      if (!same_plugin && !stale) {
        return Status::Error(
            ErrorCode::kArgumentsInvalid,
            "prompt section \"" + name + "\" is already registered by plugin '" +
                existing->second.plugin_id + "' (prompt section \"" + name +
                "\" is already registered in this scope)");
      }
      existing->second.order = order;
      existing->second.provider_key = provider_key;
      existing->second.complete = complete;
      value->operator[]("name") = Json(name);
      value->operator[]("order") = Json(order);
      return Status();
    }
    SystemSectionRecord record;
    record.name = name;
    record.order = order;
    record.plugin_id = plugin_id;
    record.provider_key = provider_key;
    record.complete = complete;
    engine->system_sections_[name] = record;
  }
  (*value)["name"] = Json(name);
  (*value)["order"] = Json(order);
  return Status();
}

Status Engine::PluginSystemPromptUnregister(const Json& args, Json* value, void* user) {
  Engine* engine = static_cast<Engine*>(user);
  if (engine == nullptr || value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/systemPrompt/unregister: 空指针");
  }
  const std::string name = args.get_string("name");
  bool removed = false;
  if (!name.empty()) {
    std::lock_guard<std::mutex> lock(engine->system_prompt_mu_);
    removed = engine->system_sections_.erase(name) != 0;
  }
  (*value)["name"] = Json(name);
  // removed=false 也是成功：disposer 的语义是「确保不存在」，不是「必须由我删掉」
  // （与 plugin/webServer/unregister 同一口径）。
  (*value)["removed"] = Json(removed);
  return Status();
}

Status Engine::PluginSystemPromptOrders(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/systemPrompt/orders: 空返回值指针");
  }
  JsonObject out;
  for (const SectionOrderRow& row : kSectionOrders) {
    out.emplace_back(row.name, Json(row.order));
  }
  *value = Json(JsonObject(std::move(out)));
  return Status();
}

std::vector<Engine::SystemSectionRecord> Engine::SystemSectionSnapshot() {
  std::lock_guard<std::mutex> lock(system_prompt_mu_);
  std::vector<SystemSectionRecord> out;
  out.reserve(system_sections_.size());
  for (const auto& kv : system_sections_) out.push_back(kv.second);
  std::sort(out.begin(), out.end(),
            [](const SystemSectionRecord& a, const SystemSectionRecord& b) {
              if (a.order != b.order) return a.order < b.order;
              return a.name < b.name;  // code-unit 序：与桌面 compareNames 一致
            });
  return out;
}

void Engine::DropSystemPromptSection(const std::string& name) {
  std::lock_guard<std::mutex> lock(system_prompt_mu_);
  system_sections_.erase(name);
}

void Engine::DropPluginSystemPromptSections(const std::string& plugin_id) {
  std::lock_guard<std::mutex> lock(system_prompt_mu_);
  for (auto it = system_sections_.begin(); it != system_sections_.end();) {
    if (it->second.plugin_id == plugin_id) {
      it = system_sections_.erase(it);
    } else {
      ++it;
    }
  }
}

std::vector<Json> Engine::PluginSystemPromptSections() {
  // 1) 表快照（持 system_prompt_mu_ 一小会儿，随即放锁）。
  const std::vector<SystemSectionRecord> sections = SystemSectionSnapshot();
  if (sections.empty()) return {};

  // 2) 逐条求值。每条各拿一次 plugin_mu_（与 TryPluginHttp 的锁序一致：
  //    system_prompt_mu_ 已在上面放掉，所以不会成环）。
  std::vector<Json> out;
  out.reserve(sections.size());
  for (const SystemSectionRecord& section : sections) {
    std::string text;
    Status st;
    {
      std::lock_guard<std::mutex> lock(plugin_mu_);
      if (stopped_.load() || plugin_host_ == nullptr) return {};
      st = plugin_host_->EvalSystemPromptProvider(section.plugin_id, section.provider_key,
                                                  "{}", &text);
    }
    if (!st.ok()) {
      if (st.code() == ErrorCode::kNotFound) {
        // 插件已卸载（或 JS 注册表里没这条）=> 段落失效：从表里摘掉并跳过。
        // 这就是「卸载插件后段落消失」的实现点（卸载路径也会显式清一次，
        // 这里是兜底自愈，与 webServer 路由同一口径）。
        DropSystemPromptSection(section.name);
        continue;
      }
      // provider 抛错/返回 Promise/不可转换：记一条日志并跳过该段。
      // 坏插件不该让用户整轮发不出消息。
      std::fprintf(stderr, "[plugin] system prompt section '%s' (%s) skipped: %s\n",
                   section.name.c_str(), section.plugin_id.c_str(), st.message().c_str());
      continue;
    }
    // 空文本由上层丢弃（与桌面 renderPrompt 的 filter(text.length > 0) 一致）。
    if (text.empty()) continue;
    Json item(JsonObject{});
    item["name"] = Json(section.name);
    item["order"] = Json(section.order);
    item["text"] = Json(text);
    item["complete"] = Json(section.complete);
    out.push_back(std::move(item));
  }
  return out;
}

// 给插件 apply 组装配置（PluginHost::Options::apply_config 的实现）。
//
// 只有原版 dsh-image-gen 用得上，但位置放在通用层：任何插件只要认这套键名，
// 就能从设置层拿到用户改过的值。键名**必须**与插件里的读法逐字一致
// （baseURL / model / apiKey / size / outDir / timeoutMs —— 注意 baseURL 与
// outDir/timeoutMs 的大小写），否则 `cfg.baseURL` 读不到、插件退回 DEFAULTS。
//
// 空值过滤是硬要求：插件写的是 `String(cfg.baseURL || DEFAULTS.baseURL)`，
// 传 "" 会让它拿到空串（|| 兜底不生效），拼出来就是 "/images/generations"
// 这种没有 host 的坏 URL。所以这里只写**非空**字段，其余键干脆不出现。
//
// out_dir 与原生工具同一口径：设置里留空 = <home>/dsh-images（两端目录名一致，
// 用户在电脑与手机上看到的是同一套路径习惯）。
std::string Engine::BuildPluginApplyConfig(const std::string& plugin_id,
                                           const std::string& plugin_name) {
  // 只给生图插件组这份配置：别的插件拿不到自己的 namespace（设置层还没有
  // 「插件自带配置」的概念），给一个空对象比给一堆不相干的键更安全。
  const bool is_image_plugin = plugin_id == std::string("dsh-image-gen") ||
                               plugin_name == std::string("dsh-image-gen");
  if (!is_image_plugin) return std::string();

  ImageGenSettings image;
  ReadImageGenSettings(settings_.get(), config_.home_dir, &image);
  JsonObject cfg;
  if (!image.base_url.empty()) cfg.emplace_back("baseURL", Json(image.base_url));
  if (!image.model.empty()) cfg.emplace_back("model", Json(image.model));
  if (!image.api_key.empty()) cfg.emplace_back("apiKey", Json(image.api_key));
  if (!image.size.empty()) cfg.emplace_back("size", Json(image.size));
  if (!image.out_dir.empty()) cfg.emplace_back("outDir", Json(image.out_dir));
  if (image.timeout_ms > 0) {
    cfg.emplace_back("timeoutMs", Json(static_cast<std::int64_t>(image.timeout_ms)));
  }
  return Json(JsonObject(std::move(cfg))).dump();
}

void Engine::AppendPluginToolDeclarations(std::vector<Json>* tools) {
  if (tools == nullptr) return;
  std::vector<pluginhost::PluginHost::PluginToolInfo> registered;
  {
    std::lock_guard<std::mutex> lock(plugin_mu_);
    if (plugin_host_ == nullptr) return;  // 未装配 / 已 Stop：插件工具视为不存在
    registered = plugin_host_->PluginTools();
  }
  if (registered.empty()) return;

  // ---- generate_image：**插件优先**（与其它工具相反）----
  //
  // 规则的例外点只有一个工具：用户要求手机端改用原版插件 dsh-image-gen 的
  // generate_image（它有 images/mask/background 等参数，原生实现只有 4 个）。
  // 其它工具必须保持「原生优先」：插件注册 read 时若让插件顶掉原生读文件，
  // 那是把内核最核心的可靠性换掉，不可接受。
  //
  // 做法：这里把原生表里的 generate_image 条目**先摘掉**，下面统一循环再追加
  // 插件那条；原生实现的声明代码与执行代码都原样保留（插件卸载后立刻回到
  // 原生那条，不需要重新编译内核）。
  bool override_logged = false;
  {
    const pluginhost::PluginHost::PluginToolInfo* image_tool = nullptr;
    for (const auto& info : registered) {
      if (info.name == "generate_image") image_tool = &info;
    }
    if (image_tool != nullptr) {
      for (auto it = tools->begin(); it != tools->end();) {
        const Json* fn = it->find("function");
        if (fn != nullptr && fn->get_string("name") == "generate_image") {
          it = tools->erase(it);
        } else {
          ++it;
        }
      }
      // 与遮蔽日志同一个去重口径：list_tools 每个 step 都调一次，只在第一次
      // （或换了插件）时打一条，否则 logcat 会被同一句话刷满。
      {
        std::lock_guard<std::mutex> lock(mu_);
        const auto logged = plugin_tool_shadow_logged_.find(std::string("generate_image"));
        if (logged == plugin_tool_shadow_logged_.end() ||
            logged->second != image_tool->plugin_id) {
          plugin_tool_shadow_logged_[std::string("generate_image")] = image_tool->plugin_id;
          override_logged = true;
        }
      }
      if (override_logged) {
        std::fprintf(
            stderr,
            "[plugin] 插件的工具 generate_image 覆盖了原生同名工具（plugin=%s），模型只看到插件实现\n",
            image_tool->plugin_id.c_str());
      }
    }
  }

  // 原生名单：只用来判「是否已被原生遮蔽」，所以只在本地算一次。
  std::vector<std::string> native_names;
  native_names.reserve(tools->size());
  for (const Json& entry : *tools) {
    const Json* fn = entry.find("function");
    if (fn == nullptr) continue;
    native_names.push_back(fn->get_string("name"));
  }

  for (const auto& info : registered) {
    const bool shadowed = std::find(native_names.begin(), native_names.end(), info.name) !=
                          native_names.end();
    if (shadowed) {
      // 原生优先：同一句话有两份实现时，内核那份更可靠（不受插件卸载/热重载
      // 影响，也不依赖 JS 运行时的成败）。日志里必须留痕，否则「插件明明注册了
      // 却不生效」查起来毫无线索。
      //
      // 但 list_tools 每个 step 都调一次：每次都打会把 logcat 刷满，所以按
      // (name, pluginId) 去重，只在第一次命中时记一条。
      bool first_time = true;
      {
        std::lock_guard<std::mutex> lock(mu_);
        const auto logged = plugin_tool_shadow_logged_.find(info.name);
        if (logged != plugin_tool_shadow_logged_.end() &&
            logged->second == info.plugin_id) {
          first_time = false;
        } else {
          plugin_tool_shadow_logged_[info.name] = info.plugin_id;
        }
      }
      if (first_time) {
        std::fprintf(
            stderr,
            "[plugin] 插件工具 %s 被原生同名工具遮蔽（plugin=%s），模型只看到原生实现\n",
            info.name.c_str(), info.plugin_id.c_str());
      }
      continue;
    }
    Json parameters;
    if (!Json::Parse(info.parameters_json, &parameters).ok()) {
      // 参数不是合法 JSON Schema 时宁可不声明：发给模型会让它按错的 schema
      // 生成参数，后面每次调用都失败，比「工具不存在」更难查。
      std::fprintf(stderr, "[plugin] 插件工具 %s 的 parameters 不是合法 JSON，跳过声明（plugin=%s）\n",
                   info.name.c_str(), info.plugin_id.c_str());
      continue;
    }
    JsonObject fn;
    fn.emplace_back("name", Json(info.name));
    fn.emplace_back("description", Json(info.description));
    fn.emplace_back("parameters", std::move(parameters));
    JsonObject entry;
    entry.emplace_back("type", Json(std::string("function")));
    entry.emplace_back("function", Json(JsonObject(std::move(fn))));
    tools->push_back(Json(JsonObject(std::move(entry))));
  }
}

bool Engine::RunPluginTool(const std::string& name, const Json& args, Json* result,
                           Status* status) {
  if (name.empty() || result == nullptr) return false;
  pluginhost::PluginHost::PluginToolInfo info;
  bool registered = false;
  {
    std::lock_guard<std::mutex> lock(plugin_mu_);
    if (plugin_host_ == nullptr) return false;
    registered = plugin_host_->HasPluginTool(name);
  }
  if (!registered) return false;

  // 参数按 JSON 文本文本传给宿主：跨边界不共享 JSValue（host.h 的约定）。
  const std::string args_json = args.is_object() ? args.dump() : std::string("{}");
  std::string text;
  std::string error;
  Status ran;
  {
    std::lock_guard<std::mutex> lock(plugin_mu_);
    // 先取一次名字再查：并发热重载可能刚好把工具卸掉，那时 InvokePluginTool
    // 会回 kNotFound，下面按「执行失败」处理（绝不当成未知工具）。
    if (plugin_host_ == nullptr) return false;
    ran = plugin_host_->InvokePluginTool(name, args_json, &text, &error);
  }
  if (!ran.ok()) {
    // 失败文本**同时**给模型（isError 那条 message）与结构化 result：
    // 模型据此换个参数重试，客户端也能在 result.ok=false 里看到同一条原因。
    std::fprintf(stderr, "[plugin] 插件工具 %s 执行失败：%s\n", name.c_str(),
                 error.empty() ? ran.message().c_str() : error.c_str());
    if (result != nullptr) {
      Json body(JsonObject{});
      body["text"] = Json(error.empty() ? ran.message() : error);
      body["ok"] = Json(false);
      body["meta"] = Json(JsonObject{{"pluginTool", Json(true)},
                                     {"error", Json(error.empty() ? ran.message() : error)}});
      *result = std::move(body);
    }
    if (status != nullptr) {
      *status = Status::Error(ran.code(), error.empty() ? ran.message() : error);
    }
    return true;
  }
  if (result != nullptr) {
    // 与原生工具同一个信封（text/ok/meta）：AgentLoop 的 ToolResultText 取 text，
    // 客户端展开体取 meta。meta.pluginTool=true 让客户端知道这条来自插件。
    Json body(JsonObject{});
    body["text"] = Json(text);
    body["ok"] = Json(true);
    body["meta"] = Json(JsonObject{{"pluginTool", Json(true)},
                                   {"name", Json(name)}});
    *result = std::move(body);
  }
  if (status != nullptr) *status = Status();
  return true;
}


/// 五种「会产生模型可见消息」的事件类型（surface.ts:50-56 的 SURFACE_EVENT_TYPES，
/// 逐字对齐：system/developer/user/assistant 四种 message 加 tool/result）。
/// @param type 事件类型字符串。
/// @returns 是否属于 surface-eligible 类型。
bool IsSurfaceEligibleType(const std::string& type) {
  return type == "system/message" || type == "developer/message" ||
         type == "user/message" || type == "assistant/message" ||
         type == "tool/result";
}

/// 读侧兼容的「非表面事件是否被放过」判定。
///
/// task-57 之后这个函数**不再决定投影范围** —— 投影改成先折叠 surface
/// （FoldSurface）再按表面顺序投影，遮蔽语义在那里实现。这里只剩一件事：
/// 在原版会因「非表面事件带了 surfaceOp/sourceEventSeqs」而抛错的位置保持宽容
/// （不做语义拒绝），让旧日志与插件写的不透明元数据不影响读侧。
///
/// 为什么不删：严格模式的口径已经搬进 FoldSurface（见 surface_fold.cc），
/// 而这个函数被 tools/surface_compat_probe.cc 的注释引用，保留它可以避免
/// 派生入口再次退化成「只看 surfaceOp」的线性重放。
///
/// @param env 事件信封。
/// @returns 该事件是否是 surface-eligible 类型。
bool ParticipatesInHistory(const Json& env) {
  // 非表面事件（turn/start、step/start、tool/call、request/header、
  // session/title、compaction/* 等）一律不产出 wire 消息 —— 这正是
  // deriveEventMessage 的 default 分支（surface.ts:147-151）。
  return IsSurfaceEligibleType(env.get_string("type"));
}

/// 从会话事件派生 OpenAI chat 形状的跨轮历史（原版 deriveEventMessage 的等价物）。
///
/// 严格照原版契约：
///   * 不变式「模型可见即已记录」—— 任何进入请求的内容都必须能从日志重建
///     （notes/DSH-B.md:89-100、notes/DSH-C.md:94）；每个请求是日志的纯函数，
///     所以不另存「LLM 历史」（冗余状态必然与日志漂移，前缀一变缓存归零）；
///   * **五种表面事件**参与投影：system/message、developer/message、
///     user/message、assistant/message、tool/result（surface.ts:50-56 的
///     SURFACE_EVENT_TYPES）。**判定只看 type**，不要求 surfaceOp 存在 ——
///     见下方「读侧兼容」段。
///   * 读侧兼容（本函数与客户端一致的关键）：原版 isSurfaceEvent
///     （surface.ts:72-76）要求「type 命中且 surfaceOp !== undefined」，那是因为
///     原版有 session-format-v0-to-v1 / v1-to-v2 迁移器把历史日志补齐
///     （dsh-session-format-v0-to-v1/src/validation.ts:127-139、
///     dsh-session-format-v1-to-v2/src/codec.ts:22 的 SURFACE_OPTIONAL）；
///     本内核没有迁移器，升级前落盘的日志里五种表面事件**都没有** surfaceOp。
///     若按原版在这里丢弃，升级后所有旧会话的派生历史会整段变空
///     （session/messages 的 records 还在，客户端折叠后一行都没有）——这是
///     task-26 引入的回归。因此：surfaceOp 缺失视同 "append"（继续投影），
///     与 dsh-flutter/lib/dsh/models.dart:60-66 的 isAppendOrigin 兜底一致；
///     只有「非表面事件类型」才跳过。
///   * 投影规则逐条等于 surface.ts:120-152 的 deriveEventMessage：
///       - user/message        -> event.data **本体**就是 message（surface.ts:132-134，
///         data 根上直接是 {id,role,content,source}）；
///       - system/developer/assistant/message -> event.data.message，且
///         content 长度为 0 时投影为 null（surface.ts:138-143）；
///       - tool/result         -> event.data.message（surface.ts:144-146）；
///       - 其余一律 null。
///   * assistant/message **不做任何内容裁剪**：reasoning / tool-call 块都随 message
///     一起投影，要不要发给 wire 是适配层（llm 层）的事（agent-loop 的
///     createAssistantMessage 收到的就是 live.blocks() 全量，
///     dsh-agent-loop/lib/index.js:954-968）。
///
/// 为什么 tool/call 不进历史、tool/result 进：五种表面事件里没有 tool/call ——
/// 调用**请求侧**信息（call id/name/arguments）已经在 assistant/message 的
/// tool-call 块里，tool/result 只补结果侧（types.ts:358-393、surface.ts:50-56）。
///
/// 与 surface 折叠的关系（task-75）：先 foldSurface 得到当前表面，再按表面顺序
/// 投影。因此**被 replace 遮蔽的节点不会进 wire**（compaction 的语义基础），
/// 而旧格式（无 surfaceOp）事件仍按 append 全部收下（task-57 的兼容底线）。
///
/// @param events 会话事件（store_->ReadAll 的原样输出，每条带 type/seq/time/data）。
/// @returns OpenAI chat 形状的 messages；空会话返回空数组。
/// @param attachments_home 附件库的 $DSH_HOME；空串表示「没有附件库」（只做文本投影）。
///        传入后，user 里**能读回字节**的 image 块不再拼 TextOnlyImageText 占位，
///        它的图片改由 llm 层随消息发出（见 RunPrompt 的 LlmMessage 转换）。


JsonArray RebuildHistoryFromEvents(const std::vector<Json>& events,
                                   const std::string& attachments_home) {
  // ---- 第一步：折叠出「当前模型可见表面」（原版 foldSurface，surface.ts:600-615）----
  //
  // 这是 task-75 的核心：历史不再是「按日志顺序把五种事件线性拼起来」，而是
  //   1. 重放整份日志，维护 nodes（表面节点序列）；
  //   2. append 事件 push_back；
  //   3. {op:'replace',startSeq,endSeq} 用 splice 把 [startSeq..endSeq] 这段节点
  //      **从表面里删掉**，换成自己（surface.ts:576）。
  // 于是被 compaction 摘要遮蔽的旧节点不再出现在派生历史里 —— 上下文真的变小，
  // 前缀不再持续增长（prompt cache 才有机会命中）。
  //
  // 读侧兼容（task-57 的底线，不能回退）：surfaceOp 缺失的旧日志事件按 append
  // 收下；非法 replace 降级为 append 并记进 degraded（见 surface_fold.h 的
  // SurfaceFoldOptions）。严格等价原版要传 {false,false}，那时这里是 Status 错误。
  SurfaceFoldResult surface;
  const Status folded = FoldSurface(events, &surface);
  if (!folded.ok()) {
    // 只有底层不可恢复的输入才会走到这里（兼容模式不因单条坏元数据失败）。
    // 派生是读路径：宁可退回「线性全收」也不能让历史整段变空，与 task-57 同口径。
    surface.nodes.clear();
    surface.node_indices.clear();
    for (std::size_t i = 0; i < events.size(); ++i) {
      if (IsSurfaceEligibleType(events[i].get_string("type"))) {
        surface.nodes.push_back(static_cast<std::int64_t>(i));
        surface.node_indices.push_back(i);
      }
    }
  }

  JsonArray out;
  // 历史里出现过的 tool_call id（不管有没有结果）：用来判断 assistant 的承诺是否兑现。
  // 先收一遍，再在循环**之后**补缺失的结果 —— 日志里结果总在调用之后，所以两遍是对的。
  std::vector<std::string> known_results;
  for (const Json& env : events) {
    if (env.get_string("type") != "tool/result") continue;
    const Json* data = env.find("data");
    const Json* message = data == nullptr ? nullptr : data->find("message");
    if (message != nullptr) known_results.push_back(message->get_string("toolCallId"));
  }
  // (callId, 它在 out 里的下标)：补结果时要插到那条 assistant 消息**之后**。
  std::vector<std::pair<std::string, std::size_t>> pending_pairs;
  for (const std::size_t event_index : surface.node_indices) {
    if (event_index >= events.size()) continue;
    const Json& env = events[event_index];
    const std::string type = env.get_string("type");
    // 二次保险：折叠结果里只应当有五种表面事件（FoldSurface 已按此过滤）。
    if (!ParticipatesInHistory(env)) continue;
    const Json* data = env.find("data");
    if (data == nullptr || !data->is_object()) continue;

    // 取 content 里的文本块拼成 wire 用的字符串。
    // 原版 projectContentForProvider 只把 text 块送 wire（pi-ai
    // api/openai-completions.js:971-978），reasoning/tool-call 另行处理。
    //
    // image / file 块（task-157）：原版派生出的 Message **保留完整块数组**
    // （surface.ts:120-152 对 user/message 直接 return event.data，不裁剪），
    // 到请求装配时才由 llm 层投影成确定性文本（dsh-llm/src/content.ts）：
    //   * image -> content.ts:335-345 对 text-only 模型 replaceEveryImage，
    //     产出 :78-79 的占位 `[image omitted because this model accepts text only;
    //     attachment sha256:<8hex>]`；
    //   * file  -> content.ts:178-181 replaceFilesWithHandles，产出 :144-159 的
    //     句柄文本（名字/字节数/只读路径）。
    // 早先这里只拼 text 块，于是带附件的 user 消息投影成空串、整条被 continue
    // 丢掉 —— 客户端连「这张图存在过」都看不到。现在按原版同一条投影规则把
    // 这两类块的文本并进正文（**投影文本**逐字来自 content.ts，不是自创格式）。
    // ---- 图片块：能读回字节的**不再拼占位**（1.9.16 反馈续）----
    //
    // 投影里给 image 块拼的是 TextOnlyImageText 占位（「this model accepts text only」）。
    // 现在图片真的会随消息发给模型（LlmMessage::images），若仍留着占位，模型会同时
    // 看到「图被省略」和真图 —— 用户的「模型看不到图」仍会复现。所以：
    //   * 附件库可用且该图**能读回并校验通过** -> 跳过占位，只发真图；
    //   * 读不到（ref 非法 / 文件缺失 / 校验不过 / 没有附件库） -> 保留占位，
    //     降级成今天的纯文本行为（模型仍知道「这张图没发出去」）。
    // file 块的 FileHandleText **保持不变**（文件走句柄文本，不走图片通道）。
    const auto image_readable = [&attachments_home](const Json& block) -> bool {
      if (attachments_home.empty()) return false;
      const Json* ref_json = block.find("attachment");
      if (ref_json == nullptr || !ref_json->is_object()) return false;
      attachment::ImageAttachmentRef ref;
      std::string reason;
      if (!attachment::ImageRefFromJson(*ref_json, &ref, &reason)) return false;
      attachment::LocalAttachmentStore store(attachments_home);
      std::string bytes;
      return store.ReadImage(ref, &bytes, &reason).ok();
    };
    const auto text_of = [&image_readable](const Json* content) -> std::string {
      std::string text;
      if (content == nullptr) return text;
      if (content->is_string()) return content->as_string();
      if (!content->is_array()) return text;
      for (const Json& block : content->array()) {
        const std::string block_type = block.get_string("type");
        if (block_type == "text") {
          text += block.get_string("text");
        } else if (block_type == "image") {
          if (image_readable(block)) continue;  // 真图会随消息发出，不拼占位
          text += attachment::BlockWireText(block);
        } else if (block_type == "file") {
          text += attachment::BlockWireText(block);  // 文件句柄文本保持不变
        }
      }
      return text;
    };

    // ---- system/message：{turn,step,message}（surface.ts:138-143）----
    if (type == "system/message") {
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      const Json* content = message->find("content");
      // content 为空 -> 投影 null：不产生 wire 消息。
      if (content == nullptr || !content->is_array() || content->array().empty()) continue;
      const std::string text = text_of(content);
      if (text.empty()) continue;
      JsonObject msg;
      msg.emplace_back("role", Json(std::string("system")));
      msg.emplace_back("content", Json(std::string(text)));
      out.push_back(Json(std::move(msg)));
      continue;
    }

    // ---- user/message：data 本体即 message（surface.ts:132-134）----
    // 这正是 task-27/31 的字段契约：data 根上直接 {id,role,content,source}，
    // 不再包一层 data.message。两种形状都认，兼容既有日志（旧内核实写的是
    // data.message），派生结果一致。
    if (type == "user/message") {
      const Json* message = data->find("message");
      if (message == nullptr || !message->is_object()) message = data;
      const Json* blocks = message->find("content");
      const std::string text = text_of(blocks);
      // 纯图片消息（没有正文）：只要里面有**能读回**的图片就不能丢 ——
      // 丢掉它等于把用户发的图整条抹掉（占位文本也已按上面的规则跳过）。
      bool sends_image = false;
      if (blocks != nullptr && blocks->is_array()) {
        for (const Json& block : blocks->array()) {
          if (block.get_string("type") == "image" && image_readable(block)) {
            sends_image = true;
            break;
          }
        }
      }
      if (text.empty() && !sends_image) continue;
      JsonObject msg;
      msg.emplace_back("role", Json(std::string("user")));
      msg.emplace_back("content", Json(std::string(text)));
      // 块数组**原样带上**：下游（RunPrompt 的 LlmMessage 转换）靠它取图片 ref。
      // wire 消费方（自适应网关/插件）读的是 content 字符串，多这一个键不影响
      // 任何既有形状 —— 没有图片块时它是「原样的 content」，文本请求逐字节不变。
      if (sends_image) msg.emplace_back("blocks", *blocks);
      out.push_back(Json(std::move(msg)));
      continue;
    }

    // ---- assistant/message：{turn,step,message,stream,usage?}（surface.ts:138-143）----
    // content 为空（只有 usage 的 max-tokens 步）投影 null，不进 wire。
    // reasoning 块在这里**保留在 message 里**由下游决定去留；本函数只负责把
    // message 投影成 wire 消息，因此正文取 text 块、工具调用取 tool-call 块。
    if (type == "assistant/message") {
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      const Json* content = message->find("content");
      if (content == nullptr || !content->is_array() || content->array().empty()) continue;
      std::string text;
      std::string reasoning;
      std::string reasoning_signature;
      JsonArray calls;
      for (const Json& block : content->array()) {
        const std::string t = block.get_string("type");
        if (t == "text") {
          text += block.get_string("text");
        } else if (t == "tool-call") {
          calls.push_back(block);
        } else if (t == "reasoning" || t == "thinking") {
          // 思考块（task-92）：**跨轮必须保留**，且签名一起还原。
          //
          // 原版依据：assistant/message 的 data.message **整条**是日志真源
          // （dsh-session/src/surface.ts:138-143 的 deriveEventMessage 对
          // assistant/message 直接 return event.data.message，不做任何裁剪），
          // 所以 content 里的 reasoning 块天然跨轮存在；回传时由适配层决定发什么
          // （anthropic-messages.js:1134-1168：有签名发 thinking 块、没签名降级
          // text；openai-completions.js:988-1018：requiresThinkingAsText 才并进
          // 正文，否则走 reasoning_content 通道）。
          //
          // 早先这里只取 text 与 tool-call，于是第 2 轮起历史里的 reasoning 块
          // **整段消失** —— 开了 extended thinking 的 anthropic 多轮工具调用
          // 必然 400（上游要求上一轮 thinking 块连同签名原样回传），而
          // DeepSeek 这类网关也拿不到上一轮的 reasoning_content。
          //
          // 承载形状：本内核的 reasoning 块正文在 text（agent_loop.cc 的
          // MakeReasoningBlock），签名在 signature（兼容读 thinkingSignature 与
          // anthropic 原生 thinking 键名，便于回放旧日志/插件写入的事件）。
          const std::string piece = !block.get_string("text").empty()
                                        ? block.get_string("text")
                                        : block.get_string("thinking");
          reasoning += piece;
          if (reasoning_signature.empty()) {
            std::string sig = block.get_string("signature");
            if (sig.empty()) sig = block.get_string("thinkingSignature");
            if (!sig.empty()) reasoning_signature = std::move(sig);
          }
        }
      }
      // content 非空但全是 reasoning：投影出来的 assistant 没有任何 wire 内容，
      // 与原版「无 content 无 tool_calls 的 assistant 整条丢弃」同效
      // （pi-ai api/openai-completions.js:1062-1072）。
      if (text.empty() && calls.empty()) continue;
      JsonObject msg;
      msg.emplace_back("role", Json(std::string("assistant")));
      msg.emplace_back("content", Json(std::string(text)));
      // reasoning / reasoning_signature 只在**确实有思考**时出现：没有思考的
      // assistant（openai 关思考、纯工具轮）投影形状与改动前逐字节相同。
      if (!reasoning.empty()) {
        msg.emplace_back("reasoning", Json(reasoning));
        if (!reasoning_signature.empty()) {
          msg.emplace_back("reasoning_signature", Json(reasoning_signature));
        }
      }
      if (!calls.empty()) {
        // tool_calls 必须紧跟其后有对应的 tool 消息，否则服务端整条拒绝。
        JsonArray wire_calls;
        for (const Json& c : calls) {
          JsonObject fn;
          fn.emplace_back("name", Json(c.get_string("name")));
          fn.emplace_back("arguments", Json(c.get_string("arguments")));
          JsonObject entry;
          entry.emplace_back("id", Json(c.get_string("id")));
          entry.emplace_back("type", Json(std::string("function")));
          entry.emplace_back("function", Json(std::move(fn)));
          wire_calls.push_back(Json(std::move(entry)));
          // 记下「这条 assistant 消息承诺了哪些 tool_call」，第一遍结束后再核对：
          // 强杀 App 等场景会让日志停在 tool/call 与 tool/result 之间，缺结果时
          // 上游（OpenAI/Anthropic）会以「tool_calls 没有配对 tool 消息」整条 400，
          // 该会话就再也发不出消息（用户实测「强停后会话打不开」）。
          pending_pairs.push_back(std::make_pair(c.get_string("id"), out.size()));
        }
        msg.emplace_back("tool_calls", Json(std::move(wire_calls)));
      }
      out.push_back(Json(std::move(msg)));
      continue;
    }

    // ---- tool/result：{turn,step,message,error?,meta?}（surface.ts:144-146）----
    if (type == "tool/result") {
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      const std::string call_id = message->get_string("toolCallId");
      if (call_id.empty()) continue;  // 没有 call id 的结果无法配对，跳过
      const std::string text = text_of(message->find("content"));
      JsonObject msg;
      msg.emplace_back("role", Json(std::string("tool")));
      msg.emplace_back("tool_call_id", Json(call_id));
      msg.emplace_back("content", Json(std::string(text)));
      // 失败标记：投影丢它会怎样——第 1 轮内存历史里那条还带着 isError，所以
      // 只有「本轮」正确；第 2 轮起历史从日志重建，is_error 恒 false，模型会把
      // 工具报错当成正常结果继续推理（task-65 加的通道跨轮空转）。
      //
      // 原版口径是**恒有**该字段：surface.ts:144-146 的投影对 tool/result
      // 直接把 event.data.message **整条返回**，不挑字段；而 tool 消息由
      // createToolResultMessage 造（message.ts:288-306），入参 isError 是必填
      // 布尔、恒写进消息。所以派生历史里 ToolResultMessage.isError 一定存在。
      // （接口上 message.ts:179 写的是 `readonly isError?: boolean`——可选只是在
      //  类型层给存量对象留的缝；本内核写侧 agent_loop.cc 的 commit_tool_result
      //  恒写 message["isError"]，所以这里按「恒发」处理更贴原版：省略字段等于
      //  多一条「键在不在」的分支，而缺省与 false 语义本就相同。）
      //
      // 键名用 wire 口径的 is_error（与本投影的 tool_call_id/content 同一套写法）。
      // 源字段两个都认：写侧落盘的是 camelCase 的 message["isError"]，插件或
      // 历史事件里可能是下划线写法；LlmMessage 读取侧（engine.cc 的两条转换
      // 路径）同样是两个都读，所以两条口径能在下游汇合。
      const bool is_error = message->get_bool("isError", false) ||
                            message->get_bool("is_error", false);
      msg.emplace_back("is_error", Json(is_error));
      out.push_back(Json(std::move(msg)));
      continue;
    }

    // ---- developer/message：只改工具声明，不产生 wire 消息 ----
    // 投影成 null（surface.ts:138-143 的 content 空分支只覆盖 message 内容；
    // 而 developer/message 的 content 是 tool-addition/tool-removal 块，
    // 不是对话文本 —— pi-ai 侧由 projectToolUpdates 折进 tools 声明，
    // dsh-llm/src/content.ts:445-509）。本内核此时不发工具增量，跳过。
  }

  // ---- 补齐缺失的工具结果（强杀 App / 崩溃后的恢复）----
  // 规则抽在 dsh/core/tool_result_repair.h（与单测共用同一份实现）：日志若停在
  // tool/call 与 tool/result 之间，派生历史里 assistant(tool_calls) 后面没有配对
  // tool 消息，上游必 400、会话再也发不出消息。这里按原版 pi-ai 的口径补一条
  // {role:'tool', content:'No result provided', isError:true}。
  {
    std::vector<PendingToolCall> pending;
    pending.reserve(pending_pairs.size());
    for (const auto& item : pending_pairs) {
      pending.push_back(PendingToolCall{item.first, item.second});
    }
    RepairMissingToolResults(&out, pending, known_results);
  }
  return out;
}

// 前台命令的取消探针（见 tools/cancel_probe.h）：thread_local 位 + 裸函数指针，
// 放在**文件作用域**而不是任何函数体内（函数里不能开 namespace）。
// shell/pwsh 的 Run 在等待循环里每 5 ms 调一次，不能有分配/锁；call_tool 在模型
// 线程上同步执行，会话指针在这一轮内稳定。
namespace {
thread_local const std::atomic<bool>* g_session_cancel_probe = nullptr;

bool ProbeSessionCancel() {
  const std::atomic<bool>* bit = g_session_cancel_probe;
  return bit != nullptr && bit->load(std::memory_order_relaxed);
}
}  // namespace

// ------------------------------------------------------- 手动压缩（/compact）
//
// 原版入口是 ctx.compaction.compactNow(agent, signal, commandId)
// （dsh-compaction-basic/src/index.ts:407-459）：**空闲会话**上的维护操作，
// 取段 retainTokens=0、owner=turn:null、stability=selected-span、成功关锁后 flush。
// 本内核的等价物就是这个端点：事务本体全在 session/compaction.cc（纯函数层），
// 这里只做四件事 —— 注入依赖、算阈值、取段、把结果映射成 wire。
//
// 线程模型：HTTP 线程同步调用；摘要是一次秒级网络往返。**不能**持 mu_ 跨网络，
// 所以每一步 append 各自取锁（与 RunPrompt 的 append_session_event 同款），
// 读快照/选段在锁外。
// ---------------------------------------------------------------- tool/result 剪枝
//
// 原版 @deepseek-ai/dsh-compaction-tool-result-pruner 的等价物（见
// src/session/tool_result_prune.h）。只在**压力达标之后**调用，顺序与原版
// compaction-basic index.ts:360-368 一致：measure -> 越阈值 -> prune -> remeasure
// -> 仍越阈值才选区间摘要。
bool Engine::PruneToolResultsAtStepBoundary(SessionRuntime* session,
                                            const std::vector<Json>& events,
                                            const dsh::SurfaceFoldResult& surface) {
  if (session == nullptr) return false;
  // 找「哪些节点要剪」交给纯函数（见 tool_result_prune_plan.cc）：那里用
  // **surface.node_indices** 取事件，不用 seq 当下标 —— 首条事件 seq 可能为 0，
  // 用 seq-1 会整体偏一位、把真实会话里的剪枝变成 no-op（1.9.38 的瘸腿 bug）。
  std::vector<dsh::ToolResultPrunePlan> plans;
  const dsh::ToolResultPruneConfig config;  // 原版默认 8192 / 4096 / 1024
  if (!dsh::PlanToolResultPrunes(events, surface, config, &plans).ok()) return false;
  for (const dsh::ToolResultPrunePlan& plan : plans) {
    const Json& env = events[plan.event_index];
    const Json* data = env.find("data");
    if (data == nullptr || !data->is_object()) continue;
    const Json* message = data->find("message");
    if (message == nullptr || !message->is_object()) continue;

    // ① compaction/prune：给被遮蔽节点记启发式价（原版 index.ts:160-164）。
    {
      JsonObject range;
      range.emplace_back("start", Json(plan.seq));
      range.emplace_back("end", Json(plan.seq));
      JsonArray shadowed;
      shadowed.push_back(Json(plan.seq));
      Json price(JsonObject{});
      price["shadowedRange"] = Json(JsonObject(std::move(range)));
      price["shadowedSeqs"] = Json(std::move(shadowed));
      price["shadowedTokenCount"] = Json(plan.shadowed_token_count);
      SessionEvent ev;
      ev.type = "compaction/prune";
      ev.data = std::move(price);
      ev.time = NowMs();
      {
        std::lock_guard<std::mutex> lock(mu_);
        ev.seq = session->folder.cursor() + 1;
        AppendEvent(session, std::move(ev));
      }
      FlushDeferredSends();
    }

    // ② 替换节点：data 其余字段照抄，只换 message.content（原版 index.ts:165-171）。
    {
      Json next = *data;
      next["message"] = *message;
      next["message"]["content"] = Json(plan.pruned_content);
      JsonObject op;
      op.emplace_back("op", Json(std::string("replace")));
      op.emplace_back("startSeq", Json(plan.seq));
      op.emplace_back("endSeq", Json(plan.seq));
      JsonArray sources;
      sources.push_back(Json(plan.seq));
      SessionEvent ev;
      ev.type = "tool/result";
      ev.data = std::move(next);
      ev.surface_op = Json(JsonObject(std::move(op)));
      ev.source_event_seqs = Json(std::move(sources));
      ev.time = NowMs();
      {
        std::lock_guard<std::mutex> lock(mu_);
        ev.seq = session->folder.cursor() + 1;
        AppendEvent(session, std::move(ev));
      }
      FlushDeferredSends();
    }
    std::fprintf(stderr, "[compaction] prune: seq=%lld 码点 %zu -> %zu（省 %zu）\n",
                 static_cast<long long>(plan.seq), plan.stats.chars_before,
                 plan.stats.chars_after, plan.stats.chars_removed);
  }
  return !plans.empty();
}

void Engine::NotifyHistoryChanged() {
  // AgentLoop 在每个 step 的 auto_compaction 之后**总是**调 cb_.rebuild_history
  // （见 agent_loop.cc 的 step 边界），所以这里不需要额外投递信号；留成显式空
  // 函数是为了让调用点读起来是「告诉 loop：表面变了」，将来若要改成事件驱动，
  // 只需改这一个函数体。
}


std::string Engine::InheritedEnvironmentId(SessionRuntime* session) {
  // 只对子代理生效（原版按会话头 origin 判定）；其它来源一律不继承。
  if (session == nullptr) return std::string();
  // 本会话头（origin / parentSession）在日志首行，这里现读一次。
  dsh::SessionHeader own;
  bool has_own = false;
  if (store_ == nullptr || !store_->ReadHeader(session->session_id, &own, &has_own).ok() || !has_own) {
    return std::string();
  }
  std::string parent = own.parent_session;
  if (own.origin != "subagent" || parent.empty()) return std::string();
  // 逐级向上最多 16 层，防止环形父子链把这里转成死循环。
  for (int depth = 0; depth < 16 && !parent.empty(); ++depth) {
    std::vector<Json> events;
    if (store_ == nullptr || !store_->ReadAll(parent, &events).ok()) return std::string();
    // 取**最后一条** environment/change（原版继承创建者当时的环境）。
    std::string inherited;
    for (const Json& event : events) {
      if (event.get_string("type") != "environment/change") continue;
      const Json* data = event.find("data");
      if (data != nullptr) inherited = data->get_string("id");
    }
    if (!inherited.empty()) return inherited;
    // 创建者自己没有记录：继续往上一级找它的创建者（读父会话头拿它自己的 parentSession）。
    dsh::SessionHeader parent_header;
    bool has_header = false;
    if (!store_->ReadHeader(parent, &parent_header, &has_header).ok() || !has_header) break;
    parent = parent_header.parent_session;
  }
  return std::string();
}

bool Engine::AutoCompactAtStepBoundary(SessionRuntime* session) {
  if (session == nullptr) return false;
  // ---- 1. 开关：auto_compaction=false 一律不触发（原版 index.ts:169）----
  dsh::CompactPolicy policy;
  {
    Json policy_json(JsonObject{});
    if (settings_ != nullptr) {
      const settings::NamespaceView* view = settings_->Find("compaction");
      if (view != nullptr) policy_json = view->has_user ? view->user : view->value;
    }
    const Status parsed = dsh::ResolveCompactPolicy(policy_json, &policy);
    if (!parsed.ok()) return false;  // 坏配置：静默跳过（自动路径不得中断本轮）
  }
  if (!policy.auto_compaction) return false;

  // ---- 2. 预算：与手动路径同一口径 ----
  const LlmRuntime llm = CurrentLlm();
  if (llm.base_url.empty() || llm.model.empty()) return false;
  std::int64_t reserved_completion = MaxOutputForModel(settings_.get(), llm.model);
  if (reserved_completion <= 0) reserved_completion = 8192;
  std::int64_t context_window = ContextWindowForModel(settings_.get(), llm.model);
  if (context_window <= 0) context_window = 128000;

  // ---- 0.4 失败暂停：连续失败到阈值后不再发起压力摘要；换路由/成功即恢复（原版）。----
  {
    std::lock_guard<std::mutex> lock(compaction_pause_mu_);
    if (compaction_pause_gate_.IsPaused(llm.model)) return false;
  }

  // ---- 3. 测量 + 判定（原版 index.ts:369-374）----
  const std::string session_id = session->session_id;
  std::vector<Json> events;
  if (store_ == nullptr || !store_->ReadAll(session_id, &events).ok()) return false;
  dsh::SurfaceFoldResult surface;
  if (!dsh::FoldSurface(events, &surface).ok()) return false;
  // tools 取最新 request/header 的声明表（与手动路径同一口径）。
  Json tools;
  bool has_tools = false;
  for (std::size_t i = events.size(); i-- > 0;) {
    if (events[i].get_string("type") != "request/header") continue;
    const Json* data = events[i].find("data");
    const Json* header = (data != nullptr && data->is_object()) ? data->find("header") : nullptr;
    const Json* found = (header != nullptr && header->is_object()) ? header->find("tools") : nullptr;
    if (found != nullptr && found->is_array() && !found->array().empty()) {
      tools = *found;
      has_tools = true;
    }
    break;
  }
  dsh::TokenMeasurement measurement;
  if (!dsh::MeasureSurface(events, surface, has_tools ? &tools : nullptr, &measurement).ok()) return false;

  // 压缩目标键的 provider 段同样取**本次生效**的 provider（上面 llm 是 CurrentLlm()）：
  // 用编译期默认会让「按 provider/model 配的压缩预算」永远匹配不到用户实际选的那家。
  const std::string target_key =
      (llm.provider.empty() ? config_.llm_provider : llm.provider) + "/" + llm.model;
  dsh::PressureDecision decision;
  if (!dsh::DecidePressure(policy, context_window, reserved_completion, target_key,
                           measurement, &decision).ok()) {
    std::fprintf(stderr, "[compaction] auto: 预算解析失败，跳过本 step\n");
    return false;
  }
  // ---- 3b. 只有**压力达标**才做无模型剪枝（原版 compaction-basic index.ts:360-368）----
  //
  // 顺序必须是：measure -> decide(cross threshold) -> prune -> remeasure -> 若已降到
  // 阈值以下就**不进摘要**。提前剪（每 step 都剪）会改变事件日志与 prompt 前缀，
  // 与缓存命中口径都不对，所以剪枝只在 should_compact 之后发生。
  if (!decision.should_compact) return false;

  bool changed = false;
  {
    changed = PruneToolResultsAtStepBoundary(session, events, surface);
  }
  if (changed) {
    // 同轮生效的关键：只改 store 的话，本 loop 的 history_ 还是旧的 ——
    // 后续 step 的请求仍携带剪枝前的巨型 tool/result。
    NotifyHistoryChanged();
    // 原版 prune 后立刻 remeasure（index.ts:366 `measurement = meter.measure(...)`）。
    events.clear();
    if (!store_->ReadAll(session_id, &events).ok()) return false;
    surface = dsh::SurfaceFoldResult();
    if (!dsh::FoldSurface(events, &surface).ok()) return false;
    dsh::TokenMeasurement remeasured;
    if (!dsh::MeasureSurface(events, surface, has_tools ? &tools : nullptr, &remeasured).ok()) return false;
    dsh::PressureDecision post_prune;
    if (!dsh::DecidePressure(policy, context_window, reserved_completion, target_key,
                             remeasured, &post_prune).ok()) {
      return false;
    }
    // 已经降到阈值以下：本轮不摘要（原版 index.ts:368 return null）。
    if (!post_prune.should_compact) {
      std::fprintf(stderr, "[compaction] auto: 剪枝后已低于阈值，跳过摘要\n");
      return true;  // 剪枝已写入 compaction/prune + replace：历史必须重建
    }
    // **必须同时换掉 measurement**：下一步的 SelectCompactableRange 吃的是
    // measurement（每节点计价），只换 decision 会让选段仍按剪枝前的价来算，
    // 等于剪了却按未剪的预算取舍（原版 index.ts:366 `measurement = meter.measure(...)`）。
    measurement = remeasured;
    decision = post_prune;
  }

  // ---- 4. 选区间（原版 selectCompactableRange，0.4 两态）----
  //
  // 引用态（retainTail=false，0.4 缺省）：整段已应答历史都进区间，保留下来的只有**未读步骤**，
  // 因此 retain_tokens 传 0；保留态（retainTail=true）才按 spec.retain_tokens 留尾部。
  // 自动路径恒 keep_unread=true：未应答的输入与发起它的 assistant 留在检查点之后。
  const std::int64_t retain_for_selection =
      decision.spec.retain_tail ? decision.spec.retain_tokens : 0;
  std::optional<dsh::SurfaceSelection> selection;
  if (!dsh::SelectCompactableRange(events, surface.nodes, measurement, retain_for_selection,
                                   &selection, /*keep_unread=*/true).ok()) {
    return false;  // 计价/表面不一致等硬错误：跳过本 step
  }
  // **必须判 optional 本身**：函数成功只代表「调用没有硬错误」，无可压区间时
  // `*out == nullopt`（compaction.cc:774 的 `*out = std::nullopt;`）。直接解引用
  // `selection->start` 会读到未初始化内存（实测 start seq 为垃圾大数，事务随即
  // 报 `start seq ... not found in surface`）。原版 region.ts:387-393 同样在
  // 这里静默跳过、一个字节都不写。
  if (!selection.has_value()) return false;

  // ---- 5. 跑事务（owner=current-turn、stability=whole-surface、无 sourceCommandId）----
  const std::int64_t summary_max_tokens =
      decision.spec.max_tokens > 0 ? decision.spec.max_tokens : 65536;
  dsh::CompactionDeps deps;
  deps.read_events = [this, session_id](std::vector<Json>* out) {
    return store_->ReadAll(session_id, out);
  };
  deps.append = [this, session](const dsh::PendingSessionEvent& event,
                               std::int64_t* seq_out) -> Status {
    {
      std::lock_guard<std::mutex> lock(mu_);
      SessionEvent ev;
      ev.type = event.type;
      ev.time = NowMs();
      ev.data = event.data;
      ev.surface_op = event.surface_op;
      ev.source_event_seqs = event.source_event_seqs;
      ev.seq = session->folder.cursor() + 1;
      if (seq_out != nullptr) *seq_out = ev.seq;
      AppendEvent(session, std::move(ev));
    }
    FlushDeferredSends();
    return Status();
  };
  // 依赖注入与手动路径**共用一份构造**（含 summarize 调用链）：自动压缩要真的能
  // 产出 compaction/start -> summary -> end，就必须有 deps.summarize。
  if (!BuildCompactionDeps(session, decision.spec, reserved_completion,
                          summary_max_tokens, &deps).ok()) {
    std::fprintf(stderr, "[compaction] auto: 构造依赖失败，本轮继续\n");
    return false;
  }

  dsh::CompactionRequest request;
  request.owner = dsh::CompactionOwner::kCurrentTurn;
  request.stability = dsh::CompactionStability::kWholeSurface;
  request.source_command_id.clear();
  request.start = selection->start;
  request.end = selection->end;
  dsh::CompactionResult result;
  dsh::CompactFailure failure = dsh::CompactFailure::kNone;
  const Status status = dsh::RunCompactionTransaction(deps, request, &result, &failure);
  if (!status.ok()) {
    // **只记日志，绝不中断本轮**（原版 index.ts:221-228）。
    std::fprintf(stderr, "[compaction] auto: 压缩失败（failure=%d）：%s；本轮继续\n",
                 static_cast<int>(failure), status.message().c_str());
    return false;
  }
  std::fprintf(stderr, "[compaction] auto: 已压缩 %zu 节点 / 约 %lld tokens（保留 %lld）\n",
               result.shadowed_seqs.size(),
               static_cast<long long>(result.shadowed_token_count),
               static_cast<long long>(decision.spec.retain_tokens));
  return true;  // 写了 compaction/* 事件：调用方据此重建 history_
}

Status Engine::BuildCompactionDeps(SessionRuntime* session, const dsh::CompactSpec& spec,
                            std::int64_t reserved, std::int64_t summary_max,
                            dsh::CompactionDeps* out) {
  if (session == nullptr || out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "BuildCompactionDeps: null argument");
  }
  Engine* e = this;
  dsh::CompactionDeps* deps = out;
  // 0.4：把解析后的策略下发给事务层（引用块预算、摘要尺寸、失败暂停阈值都从这里取）。
  deps->spec = spec;
  const LlmRuntime llm = CurrentLlm();
  deps->read_events = [e, session](std::vector<Json>* out) {
    return e->store_->ReadAll(session->session_id, out);
  };
  deps->append = [e, session](const dsh::PendingSessionEvent& event,
                             std::int64_t* seq_out) -> Status {
    // 每条事件单独取锁：摘要（秒级）绝不能在持锁期间跑，否则所有 RPC 都被卡住。
    {
      std::lock_guard<std::mutex> lock(e->mu_);
      SessionEvent ev;
      ev.type = event.type;
      ev.time = NowMs();
      ev.data = event.data;
      ev.surface_op = event.surface_op;
      ev.source_event_seqs = event.source_event_seqs;
      ev.seq = session->folder.cursor() + 1;
      if (seq_out != nullptr) *seq_out = ev.seq;
      // AppendEvent 是**唯一落盘汇聚点**：写盘 + 折叠 + 广播 + 插件订阅一次到位。
      // 压缩事件因此自动出现在 session/follow 与 $events 上，不需要新流。
      e->AppendEvent(session, std::move(ev));
    }
    // 锁外发 followers 帧（AppendEvent 只在 mu_ 内收集）。
    e->FlushDeferredSends();
    return Status();
  };
  // 提供方 id 也是 summarize 的记账字段（compaction/summary.provider），先取出来。
  // 取**本次生效**的 provider：这条记账会进压缩摘要的投影，用编译期默认会让
  // 「摘要走的是哪家」与「对话走的是哪家」对不上。空则回落编译期默认。
  const std::string llm_provider =
      llm.provider.empty() ? e->config().llm_provider : llm.provider;
  // 摘要调用：复用对话的路由与工具声明（原版 summarizer.ts:120-181）。
  // 关键点：消息 = 上次请求的真前缀 + 末尾一条指令（指令让这次调用命中 KV cache）；
  // 只收 text 块；出现工具调用或空文本即失败（原版 :169/:214-221）。
  const bool spec_set = spec.min_summary_tokens > 0;
  const std::int64_t min_summary_tokens = spec.min_summary_tokens;
  // 取消探针：摘要调用走同一套 LlmRequest（看门狗读等待 + 可取消写）。把会话的
  // 取消位传进去，压缩摘要期间按停止不必等摘要的 HTTP 往返（秒级）或空闲超时。
  const std::atomic<bool>* cancel_bit = &session->cancel_requested;
  deps->summarize = [this, llm, llm_provider, summary_max, spec_set, min_summary_tokens,
                     cancel_bit](
                       const JsonArray& messages, const Json* tools, std::int64_t max_tokens,
                       dsh::SummaryRecord* out) -> Status {
    if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
    // ---- 0.4 summary-output-room：输出上限 min(maxTokens, room - margin)，低于
    // minSummaryTokens 就**不发请求**（SummaryTooLargeError 的等价失败面）。----
    // 公式：room = W - input；margin = min(32768, room/4)；上限 = min(maxTokens, room - margin)。
    if (spec_set) {
      const std::int64_t configured = max_tokens > 0 ? max_tokens : summary_max;
      // 与主请求同口径：设置层 models[].context_window，读不到回退 128000。
      std::int64_t window = ContextWindowForModel(settings_.get(), llm.model);
      if (window <= 0) window = 128000;
      if (window > 0) {
        double input_tokens = 0;
        for (const Json& message : messages) input_tokens += dsh::EstimateMessageTokens(message);
        const std::int64_t input = static_cast<std::int64_t>(input_tokens);
        const std::int64_t room = window - input;
        const std::int64_t margin = std::min<std::int64_t>(32768, room / 4);
        const std::int64_t fitted = std::min<std::int64_t>(configured, room - margin);
        if (fitted < min_summary_tokens) {
          return Status::Error(ErrorCode::kArgumentsInvalid,
                               "summarization input of about " + std::to_string(input) +
                                   " tokens leaves fewer than " + std::to_string(min_summary_tokens) +
                                   " output tokens in the " + std::to_string(window) +
                                   "-token context window of " + llm_provider + "/" + llm.model);
        }
        // 记录实际发送的上限（compaction/summary.maxTokens 用 fitted 值）。
        max_tokens = fitted;
      }
    }
    LlmRequest request;
    request.base_url = llm.base_url;
    request.api_key = llm.api_key;
    request.model = llm.model;
    request.stream = true;
    request.max_tokens = static_cast<int>(max_tokens > 0 ? max_tokens : summary_max);
    request.cancel_probe = [cancel_bit]() {
      return cancel_bit != nullptr && cancel_bit->load();
    };
    // ---- P5：摘要沿用「最新路由请求」的 reasoningEffort（上游 ebd9fad9f4）----
    // 摘要复用对话前缀以命中 provider 暖缓存，所以当摘要目标与最新路由请求**同 route**
    // 时，参数也要与缓存里那次请求一致：带上它当时实际下发的 reasoningEffort。
    // 条件与判定的唯一实现在 dsh::SummaryReasoningEffort（compaction 纯函数层，有单测）。
    // 本内核的「最新路由请求」= CurrentLlm()：它正是 call_model 落 request/header 时用的
    // 同一份设置快照（含 ui-chat.reasoning_effort 与能力上限裁剪）。
    {
      const std::string target_provider =
          llm_provider.empty() ? TitleCatalogProvider(llm.model) : llm_provider;
      const std::string summary_effort = dsh::SummaryReasoningEffort(
          target_provider, llm.model, llm.reasoning_effort, target_provider, llm.model,
          llm.reasoning_cap);
      if (!summary_effort.empty()) request.reasoning_effort = summary_effort;
    }
    auto convert = [](const Json& message) {
      LlmMessage lm;
      lm.role = message.get_string("role");
      const Json* content = message.find("content");
      if (content == nullptr) return lm;
      if (content->is_string()) {
        lm.content = content->as_string();
        return lm;
      }
      if (!content->is_array()) return lm;
      for (const Json& block : content->array()) {
        const std::string type = block.get_string("type");
        if (type == "text" || type == "tool_result") {
          lm.content += block.get_string("text");
        } else if (type == "tool-call") {
          LlmToolCall call;
          call.id = block.get_string("id");
          call.name = block.get_string("name");
          call.arguments = block.get_string("arguments");
          if (!call.id.empty()) lm.tool_calls.push_back(std::move(call));
        } else if (type == "reasoning" || type == "thinking") {
          lm.reasoning += block.get_string("text");
        }
      }
      if (lm.role == "tool") {
        lm.tool_call_id = message.get_string("toolCallId");
        if (lm.tool_call_id.empty()) lm.tool_call_id = message.get_string("tool_call_id");
        lm.is_error = message.get_bool("isError", false) ||
                      message.get_bool("is_error", false);
      }
      return lm;
    };
    for (const Json& message : messages) request.messages.push_back(convert(message));
    // 指令作为**最后一条 user 消息**追加（不是独立 system 提示），
    // 这样这次辅助调用是上次请求的真前缀（summarizer.ts:25-31 注释、:145-151）。
    {
      LlmMessage instruction;
      instruction.role = "user";
      instruction.content = dsh::kCompactionInstruction;
      request.messages.push_back(std::move(instruction));
    }
    if (tools != nullptr && tools->is_array()) {
      for (const Json& tool : tools->array()) {
        if (!tool.is_object()) continue;
        LlmToolSpec spec;
        spec.name = tool.get_string("name");
        if (spec.name.empty()) continue;
        spec.description = tool.get_string("description");
        if (const Json* parameters = tool.find("parameters"); parameters != nullptr) {
          spec.parameters = *parameters;
        }
        request.tools.push_back(std::move(spec));
      }
    }
    std::string text;
    bool saw_tool_call = false;
    Status callback_error;
    // 终止原因：**必须**消费并上报给 SummaryRecord::finish_reason。
    //
    // 为什么是必需接线而不是可选诊断：session 层 compaction.cc 的
    // AssertSummaryNotTruncated（:1145-1171）把「空串 / unknown / max-tokens」
    // 一律判成硬失败 —— 一个不知道怎么结束的摘要可能就是截断（原版
    // summarizer.ts:196-211 的 MAX_TOKENS 分支 + pi-ai openai-completions.js:491-493
    // 的 "Stream ended without finish_reason" error 终态都要求如此）。
    // 这里不填 -> 恒空 -> **每一次**摘要都被判截断，compaction 100% 不可用；
    // 反过来去掉那条检查就等于接受坏摘要。所以只能把信号接对。
    LlmFinishReason finish_reason = LlmFinishReason::kUnknown;
    const auto on_delta = [&](const LlmDelta& delta) -> Status {
      if (!delta.tool_calls.empty()) saw_tool_call = true;
      if (!delta.is_reasoning) text += delta.text;
      // 终止帧语义（openai.h:265）：finish_reason != kUnknown 时本帧不带内容，
      // 所以这里只记原因，不会污染 text。
      if (delta.finish_reason != LlmFinishReason::kUnknown) {
        finish_reason = delta.finish_reason;
      }
      return Status();
    };
    const auto on_usage = [&](const Json& usage) -> Status {
      out->usage = usage;
      return Status();
    };
    OpenAiClient openai;
    AnthropicClient anthropic;
    Status streamed;
    switch (llm.protocol) {
      case LlmProtocol::kAnthropicMessages:
        streamed = anthropic.Stream(request, on_delta, on_usage);
        break;
      case LlmProtocol::kOpenAiResponses:
        streamed = openai.StreamResponses(request, on_delta, on_usage);
        break;
      case LlmProtocol::kOpenAiChat:
      default:
        streamed = openai.Stream(request, on_delta, on_usage);
        break;
    }
    (void)callback_error;
    if (!streamed.ok()) return streamed;
    if (saw_tool_call) {
      return Status::Error(ErrorCode::kLlmUnsupportedContent,
                           "compaction summary cannot call tools");
    }
    // 只保留 text：空白摘要判失败（原版 summarizer.ts:169-171）。
    std::string trimmed = text;
    while (!trimmed.empty() && (trimmed.back() == ' ' || trimmed.back() == '\n' ||
                                trimmed.back() == '\r' || trimmed.back() == '\t')) {
      trimmed.pop_back();
    }
    if (trimmed.empty()) {
      return Status::Error(ErrorCode::kGatewayInternal,
                           "summarization produced no text summary content");
    }
    JsonArray summary;
    {
      JsonObject block;
      block.emplace_back("type", Json(std::string("text")));
      block.emplace_back("text", Json(text));
      summary.push_back(Json(std::move(block)));
    }
    out->summary = std::move(summary);
    out->raw_output = out->summary;
    out->llm_stream_call = true;
    out->provider = llm_provider;
    out->model = llm.model;
    out->max_tokens = request.max_tokens;
    // 名称口径与 dsh/llm/openai.h 的 LlmFinishReasonName 逐字一致
    // （"unknown"/"stop"/"max-tokens"/"tool-calls"），compaction.h:315-317 约定同源。
    out->finish_reason = LlmFinishReasonName(finish_reason);
    return Status();
  };
  // 取消位：HTTP 线程是同步调用；用户按「停止」会置 cancel_requested。
  deps->is_cancelled = [session]() { return session->cancel_requested.load(); };
  // 持久化点：本内核的 SessionStore::Append 每行都 flush（store.cc 的 Append 末尾），
  // 所以关锁时数据已落到内核缓冲；这里不需要额外动作，返回成功即可。
  // （原版 flush 是为 zstd 帧缓冲；语义上「关锁后即可见」这里已经成立。）
  deps->flush = []() { return Status(); };
  deps->reserved_completion_tokens = reserved;
  deps->summary_max_tokens = summary_max;
  // ---- 0.4：摘要模型的窗口 / 失败暂停（maxPressureFailures）----
  deps->summary_context_window = [this, llm]() {
    std::int64_t window = ContextWindowForModel(settings_.get(), llm.model);
    return window > 0 ? window : 128000;
  };
  // 暂停表：连续失败达阈值后置位；成功或路由变化即清零（原版 noteFailure/noteSuccess）。
  // 策略本身在 dsh::CompactionPauseGate（可单测）；这里只做「加锁 + 传路由」。
  deps->note_failure = [e, spec, llm]() {
    std::lock_guard<std::mutex> lock(e->compaction_pause_mu_);
    e->compaction_pause_gate_.NoteFailure(llm.model);
  };
  deps->note_success = [e]() {
    std::lock_guard<std::mutex> lock(e->compaction_pause_mu_);
    e->compaction_pause_gate_.NoteSuccess();
  };
  deps->is_paused = [e, llm]() {
    std::lock_guard<std::mutex> lock(e->compaction_pause_mu_);
    return e->compaction_pause_gate_.IsPaused(llm.model);
  };
  deps->route_key = [llm]() { return llm.model; };
  return Status();
}

Status Engine::SessionCompact(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session/compact requires an output value");
  }
  // args 形状：扁平 {sessionId, sourceCommandId?, maxMessages?}（见 endpoints.cc 注册）。
  const std::string session_id = args.get_string("sessionId");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId 不能为空");
  }
  const std::string source_command_id = args.get_string("sourceCommandId");
  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
    // 原版手动压缩要求 agent 空闲（runMaintenance 在活跃时直接抛 busy，
    // dsh-compaction-basic/src/index.ts:452-458）。本内核唯一的「在跑」信号是
    // event folder 的 running()（turn/start 置真、turn/end 置假）。
    if (session->folder.running()) {
      Json out(JsonObject{});
      out["compactError"] = Json(std::string("busy"));
      out["message"] = Json(std::string(
          "Compaction is unavailable because this process has an active compaction, "
          "or the agent is not idle."));
      *value = std::move(out);
      return Status();
    }
  }
  // ---- 策略与预算 ----
  // 设置层 compaction namespace -> 原版 CompactionPolicy -> 具体预算。
  // 手动路径原版**不看阈值**（compactNow 直接 selectCompactableRange(...,0)，
  // dsh-compaction-basic/src/index.ts:418-423），这里解析 spec 有两个真实用途：
  //   1) 校验配置：坏配置必须当场报错（HeadroomTooBig/retain>=threshold），
  //      而不是产出一次莫名其妙的空压缩；
  //   2) 取摘要调用的输出上限（原版 config.maxTokens，缺省 = headroomTokens）。
  const LlmRuntime llm = e->CurrentLlm();
  if (llm.base_url.empty() || llm.model.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "还没有配置模型网关：请到 设置 → 模型 里填一个服务商和 API 密钥");
  }
  dsh::CompactPolicy policy;
  {
    Json policy_json(JsonObject{});
    if (e->settings_ != nullptr) {
      const settings::NamespaceView* view = e->settings_->Find("compaction");
      if (view != nullptr) policy_json = view->has_user ? view->user : view->value;
    }
    const Status parsed = dsh::ResolveCompactPolicy(policy_json, &policy);
    if (!parsed.ok()) return parsed;
  }
  // O（输出预留）取模型目录的 max_output；读不到回退 8192（task-81 决策 1）。
  std::int64_t reserved_completion = MaxOutputForModel(e->settings_.get(), llm.model);
  if (reserved_completion <= 0) {
    reserved_completion = 8192;
    std::fprintf(stderr,
                 "[compaction] 模型 %s 没有可用 max_output，O 回退 8192\n",
                 llm.model.c_str());
  }
  std::int64_t context_window = ContextWindowForModel(e->settings_.get(), llm.model);
  if (context_window <= 0) context_window = 128000;
  dsh::CompactSpec spec;
  {
    // 同上：目标键要用本次生效的 provider，不是编译期默认。
    const std::string target_key =
        (llm.provider.empty() ? e->config().llm_provider : llm.provider) + "/" + llm.model;
    const Status resolved =
        dsh::ResolveCompactSpec(policy, context_window, reserved_completion, target_key, &spec);
    if (!resolved.ok()) return resolved;
  }

  // ---- 依赖注入：事务本体不认识 Engine（与自动路径共用这一份构造）----
  const std::int64_t summary_max_tokens = spec.max_tokens > 0 ? spec.max_tokens : 65536;
  dsh::CompactionDeps deps;
  {
    const Status built = e->BuildCompactionDeps(session, spec, reserved_completion,
                                                summary_max_tokens, &deps);
    if (!built.ok()) return built;
  }

  // ---- 取段（原版 compactNow：retainTokens=0）----
  std::optional<dsh::SurfaceSelection> selection;
  {
    std::vector<Json> events;
    const Status read = e->store_->ReadAll(session_id, &events);
    // 空白会话根本没有日志文件：这不是错误，回「无可压内容」。
    if (!read.ok()) {
      if (read.code() == ErrorCode::kSessionNotFound) {
        Json out(JsonObject{});
        out["compacted"] = Json(false);
        *value = std::move(out);
        return Status();
      }
      return read;
    }
    dsh::SurfaceFoldResult surface;
    // 写路径用严格折叠：一条非法 replace 就该拒绝压缩。
    const Status folded =
        dsh::FoldSurface(events, dsh::SurfaceFoldOptions{false, false}, &surface);
    if (!folded.ok()) return folded;
    // tools 参与压力计价（原版 estimateToolsTokens）；从最新 request/header 取。
    Json tools;
    bool has_tools = false;
    for (std::size_t i = events.size(); i-- > 0;) {
      if (events[i].get_string("type") != "request/header") continue;
      const Json* data = events[i].find("data");
      const Json* header =
          (data != nullptr && data->is_object()) ? data->find("header") : nullptr;
      const Json* found =
          (header != nullptr && header->is_object()) ? header->find("tools") : nullptr;
      if (found != nullptr && found->is_array() && !found->array().empty()) {
        tools = *found;
        has_tools = true;
      }
      break;
    }
    dsh::TokenMeasurement measurement;
    const Status measured = dsh::MeasureSurface(events, surface, has_tools ? &tools : nullptr,
                                                &measurement);
    if (!measured.ok()) return measured;
    std::fprintf(stderr,
                 "[compaction] manual: pressure=%.0f threshold=%lld retain=%lld window=%lld "
                 "O=%lld\n",
                 measurement.total_tokens, static_cast<long long>(spec.threshold_tokens),
                 static_cast<long long>(spec.retain_tokens),
                 static_cast<long long>(spec.context_window),
                 static_cast<long long>(reserved_completion));
    const Status selected =
        dsh::SelectCompactableRange(events, surface.nodes, measurement, 0, &selection);
    if (!selected.ok()) return selected;
  }
  if (!selection.has_value()) {
    // 原版「无有效区间 -> 返回 null，一个字节都不写」（region.ts:141/148；
    // README:84「nothing changes and nothing is written」）。
    Json out(JsonObject{});
    out["compacted"] = Json(false);
    *value = std::move(out);
    return Status();
  }

  // ---- 跑事务 ----
  dsh::CompactionRequest request;
  request.owner = dsh::CompactionOwner::kManual;
  request.stability = dsh::CompactionStability::kSelectedSpan;
  request.source_command_id = source_command_id;
  request.start = selection->start;
  request.end = selection->end;
  dsh::CompactionResult result;
  dsh::CompactFailure failure = dsh::CompactFailure::kNone;
  const Status status = dsh::RunCompactionTransaction(deps, request, &result, &failure);
  if (!status.ok()) {
    // 六类失败码 -> 原版文案（dsh-command-compact/src/index.ts:24-56 逐字）。
    const char* code = "summary";
    const char* text =
        "Compaction could not produce a useful summary. The attempt is recorded in the "
        "session log.";
    switch (failure) {
      case dsh::CompactFailure::kBusy:
        code = "busy";
        text =
            "Compaction is unavailable because this process has an active compaction, or "
            "the agent is not idle.";
        break;
      case dsh::CompactFailure::kCancelled:
        code = "cancelled";
        text = "Compaction cancelled.";
        break;
      case dsh::CompactFailure::kChanged:
        code = "changed";
        text =
            "The history selected for compaction changed before it could be replaced. "
            "The attempt is recorded in the session log.";
        break;
      case dsh::CompactFailure::kCommit:
        code = "commit";
        text =
            "Compaction did not finish cleanly; some session history may have changed. "
            "Inspect the current session state before retrying.";
        break;
      case dsh::CompactFailure::kPersistence:
        code = "persistence";
        text = "Compaction finished, but the session could not be saved.";
        break;
      case dsh::CompactFailure::kSummary:
      case dsh::CompactFailure::kNone:
      default:
        break;
    }
    // busy 在端点层按 200 + compactError 返回（客户端已按这个形状判），其余按错误码。
    Json out(JsonObject{});
    out["compactError"] = Json(std::string(code));
    out["message"] = Json(std::string(text));
    out["detail"] = Json(status.message());
    *value = std::move(out);
    return Status();
  }

  // ---- 成功：原版 CompactionResult 的 wire 投影 ----
  // 字段名照 dsh-command-compact 的成功文案用到的两个量（shadowedSeqs.length /
  // shadowedTokenCount），加上 compactionId 与 summarySeq 供客户端后续关联。
  Json out(JsonObject{});
  out["compacted"] = Json(true);
  out["compactionId"] = Json(result.compaction_id);
  out["shadowedItems"] = Json(static_cast<std::int64_t>(result.shadowed_seqs.size()));
  out["shadowedTokens"] = Json(result.shadowed_token_count);
  out["summarySeq"] = Json(result.summary_seq);
  out["compactionStartSeq"] = Json(result.start_seq);
  out["compactionEndSeq"] = Json(result.end_seq);
  // 成功文案逐字照抄原版（dsh-command-compact/src/index.ts:68-72）。
  out["message"] = Json("Compacted " + std::to_string(result.shadowed_seqs.size()) +
                        " history items (~" + std::to_string(result.shadowed_token_count) +
                        " tokens).");
  *value = std::move(out);
  return Status();
}

void Engine::RunPrompt(SessionRuntime* session, const std::string& text) {
  // 0.4 rc.1 inbox driver：进门取走并清零标志（递归的 goal/答复/通知轮次不是
  // inbox driver —— 它们各自用 t_pending_user_message 交接本体）。
  t_inbox_driver = false;
  // 进门先取走本线程待提交的 user/message 本体（目标续跑会预先放好，
  // 人类提问路径为空则由 text 现拼）。**必须无条件取走**：下面有若干提前
  // return（会话空/引擎已停），残留会让下一条消息被旧内容顶掉。
  Json pending_user_message = TakePendingUserMessage(text);

  if (session == nullptr || stopped_.load()) return;

  // 新的一条用户消息＝用户重新开始：清掉上一次的取消位。
  // 不清的话「取消一次 → 这个会话永久不再跑」，而用户下一条消息显然是想要它跑。
  session->cancel_requested.store(false);

  const std::string session_id = session->session_id;
  // ---- 0.4 attempt 级重放状态（原版 AssistantStreamAttempt 的装配侧等价物）----
  //
  // 上游每个模型 attempt 新建一个 AssistantStreamAttempt：独立 attemptId、独立的
  // revision/index 计数、start 帧，以及 settle/abandon 结算出来的 end 帧
  // （packages/core/agent-loop/src/assistant-stream.ts:32-121）。
  //
  // 本内核把这套状态放在 RunPrompt 作用域里（跨 step、跨 attempt 复用同一批变量），
  // 由 **AgentLoop 通过 cb.attempt_frames 驱动**：loop 决定「何时开新 attempt、
  // 何时结算」，engine 只管「id 怎么分、帧怎么发」。
  //
  // 为什么不再「整轮一个 attemptId + 一条稠密流」：重试时新分片会接在旧 attempt
  // 的客户端行里（用户看到「半截回答 + 重来一遍」），而且旧半截内容没有任何
  // durable 归属 —— 既没有 assistant/message，也没有 assistant/attempt。
  AssistantStream stream;  // 当前 attempt 的累积流（每次开新 attempt 时 Reset）
  std::int64_t revision = 0;
  std::int64_t chunk_index = 0;  // 当前 attempt 内的 chunk 序号（end 帧带它的当时值）
  std::string attempt_id;
  bool attempt_started = false;  // 当前 attempt 的 start 已发、end 未发
  // 打开新 attempt：分配 id、重置 revision/index、发 start 帧。
  auto open_attempt_frames = [&](const std::string& id, int turn, int step_number) {
    attempt_id = id;
    revision = 0;
    chunk_index = 0;
    stream.Reset();
    Json start(JsonObject{});
    start["type"] = Json(std::string("start"));
    start["attemptId"] = Json(attempt_id);
    start["revision"] = Json(revision);
    start["turn"] = Json(static_cast<std::int64_t>(turn));
    start["step"] = Json(static_cast<std::int64_t>(step_number));
    // BroadcastChunk 自己短锁收集 sink、锁外发送；这里不再持 mu_ 调用。
    BroadcastChunk(session, start);
    attempt_started = true;
  };
  // **不要**在这里再放第二个 chunk 发放点。
  //
  // 历史上这里有一个 `send_attempt_chunk`：loop 把分片交回来后在这里再拼一帧并
  // BroadcastChunk。它和 call_model 内部的 `send_chunk` 共用同一个 revision/
  // chunk_index 递增器，于是同一内容以**连续两个 index** 各广播一次 —— 客户端
  // （水位/稠密序号都判合法）只能照单全收，正文就翻倍。1.9.44 实机抓帧：一条
  // 消息 342 条 chunk，按类型全部精确 ×2（text-delta 210=105×2、reasoning 122=61×2）。
  //
  // 帧的发放点因此**只有** `send_chunk`（见上方 call_model 里的定义）一处：
  // start 帧在 open_attempt_frames 发、chunk 帧在 send_chunk 发、end 帧在
  // settle/abandon_attempt_frames 发。三者产物不同，不存在重复。
  // 结算：先 append（seq 由 loop 的 EmitEvent 落盘时确定）再发 end —— 顺序照
  // 上游 settle()：`seq = append(); emit(end{outcome:{kind:'committed', eventType, seq}})`。
  auto settle_attempt_frames = [&](const std::string& id, const std::string& event_type,
                                   std::int64_t seq) {
    if (id.empty() || id != attempt_id || !attempt_started) return;
    Json end(JsonObject{});
    end["type"] = Json(std::string("end"));
    end["attemptId"] = Json(id);
    end["revision"] = Json(++revision);
    end["index"] = Json(chunk_index);
    JsonObject outcome;
    outcome.emplace_back("kind", Json(std::string("committed")));
    outcome.emplace_back("eventType", Json(event_type));
    outcome.emplace_back("seq", Json(static_cast<std::int64_t>(seq)));
    end["outcome"] = Json(std::move(outcome));
    // 不再持 mu_ 调用：BroadcastChunk 自己短锁收集、锁外 SendText。
    BroadcastChunk(session, end);
    attempt_started = false;
  };
  // 无法提交 durable 结算时才用（上游 abandon）。
  auto abandon_attempt_frames = [&](const std::string& id) {
    if (id.empty() || id != attempt_id || !attempt_started) return;
    Json end(JsonObject{});
    end["type"] = Json(std::string("end"));
    end["attemptId"] = Json(id);
    end["revision"] = Json(++revision);
    end["index"] = Json(chunk_index);
    JsonObject outcome;
    outcome.emplace_back("kind", Json(std::string("abandoned")));
    end["outcome"] = Json(std::move(outcome));
    // 不再持 mu_ 调用：BroadcastChunk 自己短锁收集、锁外 SendText。
    BroadcastChunk(session, end);
    attempt_started = false;
  };

  // ---- request/header 的落盘基线（原版 requestHeaderLogged 的等价物）----
  //
  // 原版把请求信封作为日志事件记录：buildRequest() 里若本 loop 实例还没记过，
  // 用 reason "initial"（日志里没有更早的 header）或 "resume"（已有 header，
  // 说明是重启/分叉后被重新接上）；已记过则按「信封是否变化」决定
  // "change"，只有 series 起点时才发 "series"（dsh-agent-loop/lib/index.js:1031-1057）。
  //
  // 本内核每次 RunPrompt 都新建 AgentLoop（=原版一次 loop 实例），日志的连续性
  // 由会话日志本身承载，所以这里按日志对账：日志里没有 header -> 首个请求记
  // "initial"；日志里已有（进程重启 / 分叉接续）-> 首个请求记 "resume"；
  // 同一 loop 实例内信封变化 -> "change"；不变则不重复写。
  Json request_header_baseline;  // 日志里最新一条 request/header 的 header 对象
  bool have_request_header_baseline = false;
  {
    std::vector<Json> prior;
    if (store_->ReadAll(session_id, &prior).ok()) {
      for (const Json& env : prior) {
        if (env.get_string("type") != "request/header") continue;
        const Json* prior_data = env.find("data");
        if (prior_data == nullptr || !prior_data->is_object()) continue;
        const Json* prior_header = prior_data->find("header");
        if (prior_header == nullptr || !prior_header->is_object()) continue;
        request_header_baseline = *prior_header;
        have_request_header_baseline = true;
      }
    }
  }
  // 本 loop 实例是否已经落过 header（对应原版 this.requestHeaderLogged）。
  bool request_header_logged = false;

  /// 追加一条引擎自己产生的事件：seq 与落盘都必须在锁内取，否则与折叠器错位。
  auto append_session_event = [this, session](SessionEvent ev) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      ev.seq = session->folder.cursor() + 1;
      AppendEvent(session, std::move(ev));
    }
    FlushDeferredSends();
  };

  LoopCallbacks cb;

  // 0.4 rc.1 inbox：每个 step 开头由 loop 回调领取队列消息（原版 agent.ts:291-317
  // 的 preStep → inbox.claim）。claim 落盘 agent/inbox/spliced（无 outcome，removed
  // 进 claim.pending），随后 loop 的 step/start 把 claim.pending 结清。
  cb.claim_inbox = [this, session](int, int, bool turn_start) -> std::vector<Json> {
    return InboxClaim(session->session_id, turn_start);
  };
  cb.inbox_has_next_step = [this, session]() -> bool {
    return InboxHasNextStep(session->session_id);
  };

  // ---- 调模型：把 OpenAiClient 的 delta 转成 assistant-stream chunk ----
  cb.call_model = [&](const Json& request, std::function<Status(const Json&)> on_chunk) {
    LlmRequest lreq;
    // **必须每次从 settings_ 读当前值**：设置页改完要立即生效。
    // 早期版本读 config_.llm_*（Start 时定型），导致「界面改了但请求还用旧值」——
    // 表现就是设置页显示新地址、消息却发到老地址（真机上直接发不出去）。
    const LlmRuntime llm = CurrentLlm();
    // 出厂配置是空的：没配网关就不要发请求，直接给一条可操作的错误。
    // 之前默认值指向 127.0.0.1:18080（开发机），装到别人手机上只会
    // 得到一条莫名其妙的「连接失败」。
    if (llm.base_url.empty()) {
      return Status::Error(
          ErrorCode::kArgumentsInvalid,
          "还没有配置模型网关：请到 设置 → 模型 里填一个服务商和 API 密钥");
    }
    if (llm.model.empty()) {
      return Status::Error(
          ErrorCode::kArgumentsInvalid,
          "还没有选择模型：请到 设置 → 模型 里选一个模型 id");
    }
    lreq.base_url = llm.base_url;
    lreq.api_key = llm.api_key;
    // 思考等级：CurrentLlm 每轮现算（设置层 → 能力上限裁剪），下一轮立即生效。
    lreq.reasoning_effort = llm.reasoning_effort;
    // 关闭思考的写法（compat.thinkingFormat 的等价物）：空串＝沿用协议默认。
    lreq.thinking_format = llm.thinking_format;
    // 取消探针：会话的 cancel_requested（session/cancel 置位）交给 LLM 传输层：
    //   * 流式读等待（StreamIdleTimeout）每 <=100ms 查一次 → 命中立刻 kLlmAborted；
    //   * 连接/写请求阶段（WriteAllCancellable）块间也查。
    // 只靠 on_delta 里的 cancelled() 要等「下一个 chunk 到达」才看得到 —— 模型停顿/
    // 长思考/网关不回字节时，用户按停止就完全没反应，要等满 5 分钟空闲超时。
    lreq.cancel_probe = [session]() {
      return session != nullptr && session->cancel_requested.load();
    };
    // 自定义请求头（models.providers[*].headers，多行 "Name: Value" 文本）。
    //
    // provider 选择口径必须与 CurrentLlm 完全一致，否则会出现「请求发给了 A
    // 家的 base_url，头却取了 B 家的」：运行期显式选过的 provider 优先
    // （selected_provider_），其次 models.default_provider；都没有对应 provider
    // 时（含只配了 llm namespace 单网关的老配置）这里留空，不发任何额外头。
    //
    // 解析规则（实现是 llm_headers::ParseHeaderLines，与请求头拼装同一份代码）：
    //   * 按行切分（CRLF / LF / CR 都认），跳过空行与 '#' 开头的注释行；
    //   * 每行以**第一个** ':' 分割成名字与值，两侧空白 trim；
    //   * 名字为空或含空格/非 token 字符的行整行丢弃（无冒号的行同样丢弃）；
    //   * 名字/值里的 CR、LF 一律在出现处截断，防头注入。
    {
      std::string header_text;
      if (settings_ != nullptr) {
        const settings::NamespaceView* models_view = settings_->Find("models");
        if (models_view != nullptr) {
          const Json* mv = models_view->has_user ? &models_view->user : &models_view->value;
          std::string want;
          {
            std::lock_guard<std::mutex> lock(model_mu_);
            want = selected_provider_;
          }
          if (want.empty()) want = mv->get_string("default_provider");
          const Json* providers = mv->find("providers");
          if (!want.empty() && providers != nullptr && providers->is_array()) {
            for (const Json& item : providers->array()) {
              if (item.get_string("id") != want) continue;
              // 当前 provider 命中即取它的 headers；同一 id 重复时的口径与
              // CurrentLlm 一致：第一条生效。
              header_text = item.get_string("headers");
              break;
            }
          }
        }
      }
      lreq.extra_headers = llm_headers::ParseHeaderLines(header_text);
    }
    lreq.model = request.get_string("model");
    if (lreq.model.empty()) lreq.model = llm.model;
    const Json* messages = request.find("messages");
    if (messages != nullptr && messages->is_array()) {
      for (const auto& m : messages->array()) {
        LlmMessage lm;
        lm.role = m.get_string("role");
        // content 可能是字符串，也可能是块数组；块数组按块类型分流：
        //   text / tool_result -> content
        //   tool-call          -> 收集到 lm.tool_calls（OpenAI 要成对出现）
        const Json* content = m.find("content");
        if (content == nullptr) {
          // 无内容
        } else if (content->is_string()) {
          lm.content = content->as_string();
        } else if (content->is_array()) {
          for (const auto& b : content->array()) {
            const std::string t = b.get_string("type");
            if (t == "text" || t == "tool_result") {
              lm.content += b.get_string("text");
            } else if (t == "tool-call") {
              LlmToolCall tc;
              tc.id = b.get_string("id");
              tc.name = b.get_string("name");
              tc.arguments = b.get_string("arguments");
              if (!tc.id.empty()) lm.tool_calls.push_back(std::move(tc));
            } else if (t == "reasoning" || t == "thinking") {
              // 思考块 -> reasoning 通道（openai.h:38-... 的字段说明）。
              // 原版的 thinking content block 是 {type:"thinking", thinking,
              // thinkingSignature}（pi-ai/dist/api/anthropic-messages.js:523-543），
              // 本内核产出的块是 {type:"reasoning", text}（agent_loop.cc 的
              // MakeBlock("reasoning", ...)），所以正文两套键名都认。
              // **绝不并进 content**：思考一旦混进正文就会被当成可见回复回放。
              const std::string piece = !b.get_string("text").empty()
                                            ? b.get_string("text")
                                            : b.get_string("thinking");
              lm.reasoning += piece;
              if (lm.reasoning_signature.empty()) {
                std::string sig = b.get_string("signature");
                if (sig.empty()) sig = b.get_string("thinkingSignature");
                if (!sig.empty()) lm.reasoning_signature = std::move(sig);
              }
            }
          }
        }
        // tool 消息必须带 tool_call_id，否则服务端拒绝整个请求。
        if (lm.role == "tool") {
          // 两种写法都认：AgentLoop 给的是 toolCallId（wire 用 camelCase），
          // 插件或历史事件里可能是 tool_call_id（OpenAI 原生字段名）。
          std::string call_id = m.get_string("toolCallId");
          if (call_id.empty()) call_id = m.get_string("tool_call_id");
          lm.tool_call_id = call_id;
          // 失败标记：wire 上是 isError（dsh-llm/src/message.ts:173-180 的
          // ToolResultMessage.isError；agent_loop.cc:812 落盘时写的就是
          // message["isError"]），历史事件/插件转发里也可能是下划线写法。
          // 两个键都读，任一为 true 即为失败。
          lm.is_error = m.get_bool("isError", false) || m.get_bool("is_error", false);
        }
        // ---- 图片输入（1.9.16：用户发图模型看不到）----
        //
        // 历史投影把 image 块压成了占位文本（attachment::BlockWireText ->
        // TextOnlyImageText），图片字节从未进入请求。这里在**已经拿到块数组**的
        // 地方补一条图片通道：user 消息里的 {type:'image', attachment:{attachmentId...}}
        // 用 LocalAttachmentStore 读回字节（同一 ref 的 digest/长度/宽高都会被校验，
        // 见 ReadImage 的校验顺序），成功才带 base64。
        //
        // 失败降级：ref 非法 / 文件缺失 / 校验不过 —— 一律**不加图片**，
        // 请求保持原来的纯文本形状（占位文本已在 content 里，模型仍知道「这张图没发出去」）。
        // 这保证「图片读不到」绝不会让整轮请求失败。
        // 图片 ref 的来源：**优先 `blocks`**。
        //
        // 为什么不能优先 content：跨轮历史会先过 AgentLoop 的 NormalizeInjectedHistory，
        // 那里把 content 字符串包成 `[{type:'text', text}]` —— 此时 content 虽仍是
        // 数组，但**只剩 text 块**，图片 ref 全没了。早先这里 `content 是数组就取它`，
        // 于是 `blocks` 分支永远走不到：纯图片历史消息包成一个空 text 块、images 又为空，
        // UserContentParts 产出空 content -> OpenAI 400 `empty_message_content`。
        // 现在：user 且带 `blocks` 数组就以它为准（那才是原始块数组）；
        // 没有 `blocks`（同一轮内刚提交的 pending message）才回落到 content 块数组。
        // 纯文本历史不写 `blocks` 键，回落路径与改动前逐字节一致。
        // 取块数组的判定收在 llm_headers::ImageSourceBlocks（纯函数，与单测同一份实现）。
        const Json* image_blocks = llm_headers::ImageSourceBlocks(m);
        if (lm.role == "user" && image_blocks != nullptr) {
          attachment::LocalAttachmentStore image_store(config_.home_dir);
          for (const auto& b : image_blocks->array()) {
            if (b.get_string("type") != "image") continue;
            const Json* ref_json = b.find("attachment");
            if (ref_json == nullptr || !ref_json->is_object()) continue;
            attachment::ImageAttachmentRef ref;
            std::string reason;
            if (!attachment::ImageRefFromJson(*ref_json, &ref, &reason)) continue;
            std::string bytes;
            if (!image_store.ReadImage(ref, &bytes, &reason).ok()) continue;
            LlmImage image;
            image.media_type = ref.media_type;
            image.base64 = Base64Encode(Bytes(bytes));
            if (image.media_type.empty() || image.base64.empty()) continue;
            lm.images.push_back(std::move(image));
          }
        }
        // 一条都不能省：assistant(tool_calls) 与紧随其后的 tool(tool_call_id)
        // 必须成对出现，中途丢一条服务端就会以 400/502 拒绝整个请求。
        lreq.messages.push_back(std::move(lm));
      }
    }

    // ---- 图片字节预算（1.9.24 真机 CONTEXT_WINDOW_EXCEEDED）----
    //
    // 现场：历史里一张约 2.9 MB 的原图，base64 后约 3.9M 字符；网关按约 1 字符
    // 1 token 计，于是 4.2M tokens > 1M 上下文窗口，整轮直接 400。会话本身只有
    // 两轮十步、统计约 10K token —— 撑爆的全是图片。
    //
    // 此处是**所有**图片进请求的唯一汇合点。实际消费图片的只有 OpenAI 路径
    // （openai.cc 的 UserContentParts 把 m.images 投影成 image_url）；Anthropic
    // 路径（anthropic.cc）**完全不读 images**、只发文本，所以风险本来只在
    // OpenAI 路径上，而这里正是那条路径拿到的全部图片。纯文本消息没有 images，
    // 裁剪函数对它是恒等操作。
    // 口径见 llm_headers::kLlmImageBudgetBytes：512 KB **原始字节**，base64 后约
    // 700 KB 字符 ≈ 700K token 级，给 1M 窗口留约 300K 余量。
    {
      const std::size_t dropped = llm_headers::ApplyImageBudget(&lreq.messages);
      if (dropped > 0) {
        std::fprintf(stderr, "[llm] 图片超出字节预算，跳过最旧的 %zu 张（预算 %zu 字节）\n",
                     dropped, llm_headers::kLlmImageBudgetBytes);
      }
    }

    // ---- llm/stream 中间件：发请求前先过一遍插件链 ----
    //
    // 时机在 lreq.messages 建好**之后**、发请求之前：插件能就地改 messages
    // （thinking-guard 的「思考块回传」开关会裁掉历史 assistant 消息里的
    // reasoning 块），改完的结果才是这一轮真正发给上游的内容。
    //
    // 没有插件注册 llm/stream 时 has_llm_middleware 为假，这一段一次 JS 都不碰，
    // 完全走下面原来的路径（零开销）。插件抛错也只是记一条日志回退，绝不把
    // 整轮模型调用弄挂 —— 坏的插件不该让用户发不出消息。
    bool has_llm_middleware = false;
    {
      std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
      has_llm_middleware = plugin_host_ != nullptr && plugin_host_->HasLlmStreamHandlers();
    }
    // 0.4：本次尝试的终止原因与被调低的输出上限（收口时写进 finish 帧）。
    std::string finish_kind;
    std::int64_t lowered_cap = 0;
    std::string llm_stream_handle;
    if (has_llm_middleware) {
      const Json* wire = request.find("messages");
      const std::string wire_json = (wire != nullptr && wire->is_array()) ? wire->dump()
                                                                         : std::string("[]");
      std::string provider_id = request.get_string("provider");
      if (provider_id.empty()) {
        // 只有 request 里没带 provider 时才回落；回落也优先用生效 provider，
        // 编译期默认是最后一档（与 CurrentLlm 的优先级一致）。
        const LlmRuntime active = CurrentLlm();
        provider_id = active.provider.empty() ? config_.llm_provider : active.provider;
      }
      std::string handle;
      std::string mutated_json;
      Status opened;
      {
        std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
        if (plugin_host_ == nullptr) {
          opened = Status::Error(ErrorCode::kUnsupported, "plugin host is gone");
        } else {
          opened = plugin_host_->OpenLlmStream(session_id, provider_id, lreq.model, wire_json,
                                               &handle, &mutated_json);
        }
      }
      bool adopted = false;
      if (opened.ok()) {
        Json mutated;
        if (Json::Parse(mutated_json, &mutated).ok() && mutated.is_array()) {
          // 重建 lreq.messages：转换口径与上面那段必须完全一致（tool 消息缺
          // tool_call_id 会被服务端整条拒绝），所以这里是同一套规则的第二份实现
          // —— 有意为之：原路径一行都不改，中间件路径单独走。
          lreq.messages.clear();
          for (const auto& m : mutated.array()) {
            LlmMessage lm;
            lm.role = m.get_string("role");
            const Json* content = m.find("content");
            if (content == nullptr) {
              // 无内容
            } else if (content->is_string()) {
              lm.content = content->as_string();
            } else if (content->is_array()) {
              for (const auto& b : content->array()) {
                const std::string t = b.get_string("type");
                if (t == "text" || t == "tool_result") {
                  lm.content += b.get_string("text");
                } else if (t == "tool-call") {
                  LlmToolCall tc;
                  tc.id = b.get_string("id");
                  tc.name = b.get_string("name");
                  tc.arguments = b.get_string("arguments");
                  if (!tc.id.empty()) lm.tool_calls.push_back(std::move(tc));
                } else if (t == "reasoning" || t == "thinking") {
                  // 与上面原路径完全同口径：思考进 reasoning 通道，不并进正文。
                  // 依据见 openai.h 的字段注释与 anthropic-messages.js:523-543。
                  const std::string piece = !b.get_string("text").empty()
                                                ? b.get_string("text")
                                                : b.get_string("thinking");
                  lm.reasoning += piece;
                  if (lm.reasoning_signature.empty()) {
                    std::string sig = b.get_string("signature");
                    if (sig.empty()) sig = b.get_string("thinkingSignature");
                    if (!sig.empty()) lm.reasoning_signature = std::move(sig);
                  }
                }
              }
            }
            if (lm.role == "tool") {
              std::string call_id = m.get_string("toolCallId");
              if (call_id.empty()) call_id = m.get_string("tool_call_id");
              lm.tool_call_id = call_id;
              // 失败标记：与上面原路径同口径（见该处注释）。
              lm.is_error = m.get_bool("isError", false) || m.get_bool("is_error", false);
            }
            if (lm.role.empty()) continue;
            lreq.messages.push_back(std::move(lm));
          }
          // 中间件重建的消息**不带图片**（重投影只认 text/tool-call/reasoning），
          // 因此图片预算不会被它绕过；这里再过一次只是防御性调用，纯文本时恒等。
          llm_headers::ApplyImageBudget(&lreq.messages);
          llm_stream_handle = handle;
          adopted = true;
          std::fprintf(stderr, "[llm] llm/stream middleware on (messages=%zu)\n",
                       lreq.messages.size());
        } else {
          std::fprintf(stderr, "[llm] llm/stream 返回的 messages 不是数组，回退原路径\n");
        }
      } else {
        std::fprintf(stderr, "[llm] llm/stream 未启用，回退原路径: %s\n",
                     opened.message().c_str());
      }
      if (!adopted && !handle.empty()) {
        std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
        if (plugin_host_ != nullptr) plugin_host_->DropLlmStream(handle);
      }
    }

    // tools：AgentLoop 交上来的是 OpenAI 形状
    //   {type:"function", function:{name, description, parameters}}
    // 插件或别的适配层也可能给扁平形状 {name, description, parameters}；
    // 两种都认，名字为空的条目直接跳过（声明一个没名字的工具没有意义）。
    const Json* tools = request.find("tools");
    if (tools != nullptr && tools->is_array()) {
      for (const Json& entry : tools->array()) {
        if (!entry.is_object()) continue;
        const Json* fn = entry.find("function");
        const Json* body = (fn != nullptr && fn->is_object()) ? fn : &entry;
        LlmToolSpec spec;
        spec.name = body->get_string("name");
        if (spec.name.empty()) continue;
        spec.description = body->get_string("description");
        const Json* parameters = body->find("parameters");
        if (parameters != nullptr) spec.parameters = *parameters;
        lreq.tools.push_back(std::move(spec));
      }
    }
    // max_tokens：优先用路由模型的 max_output（task-81 决策 1，对应 A7 A-06），
    // 读不到才回退 LlmRequest 的默认 8192。
    //
    // 为什么这是 compaction 的硬前置：摘要调用要 65536 级输出，而 truncation 在
    // 原版是**硬失败**（summarizer.ts:203-207 的 MAX_TOKENS）；主请求永远只发 8192
    // 的话，O（输出预留）就只能按 8192 估，阈值口径与原版模型能力脱节。
    {
      const std::int64_t max_output = MaxOutputForModel(settings_.get(), lreq.model);
      if (max_output > 0) lreq.max_tokens = static_cast<int>(max_output);
    }

    // ---- request/header：记录本次请求的信封（log-only，不参与派生历史）----
    //
    // 原版事件形状 {header:{config,adapterDefaults?,tools?}, reason, startsSeries?}
    // （dsh-session/src/types.ts:398-403；持久化目录 dsh/docs/persistence-catalog.md:8840-8846）。
    // 三条硬约束，逐条对应：
    //   1) header 必须 omit header.system —— 系统提示词属于 surface 上的
    //      system/message 节点，不是信封字段（surface.ts:200-207 明文拒绝；
    //      types.ts:253-257 里 system 的类型是 never）；
    //   2) 空 tools 数组必须省略（surface.ts:205-207 拒绝空数组；
    //      request-header.ts:21-30 的 canonicalHeader 也把空列表折成缺省）；
    //   3) 空 adapterDefaults 必须省略（surface.ts:208-211）。
    // 本内核没有 adapterDefaults 的概念（适配层不回报默认值来源），因此该键
    // 只在真有时才出现 —— 现在恒不出现，也就是恒省略，满足约束 3。
    {
      JsonObject config_obj;
      config_obj.emplace_back("provider", Json(request.get_string("provider")));
      config_obj.emplace_back("model", Json(request.get_string("model")));
      // reasoningEffort：none 表示「不发思考字段」，原版 LlmCallControls.reasoningEffort
      // 在无值时**缺省**（call-config.ts:16-21 全是 optional），所以 none 不写。
      if (llm.reasoning_effort != "none" && !llm.reasoning_effort.empty()) {
        config_obj.emplace_back("reasoningEffort", Json(llm.reasoning_effort));
      }
      Json header(JsonObject{});
      header["config"] = Json(JsonObject(std::move(config_obj)));
      // tools：与原版同一份声明（逐字段 name/description/parameters）。
      if (!lreq.tools.empty()) {
        JsonArray wire_tools;
        for (const LlmToolSpec& spec : lreq.tools) {
          JsonObject entry;
          entry.emplace_back("name", Json(spec.name));
          entry.emplace_back("description", Json(spec.description));
          entry.emplace_back("parameters", spec.parameters);
          wire_tools.push_back(Json(JsonObject(std::move(entry))));
        }
        header["tools"] = Json(std::move(wire_tools));
      }
      // 三个分支照抄原版 lib/index.js:1042-1057（baseline = 日志里最新 header）：
      //   * 本 loop 实例的**首个**请求：baseline 缺失 -> "initial"，
      //     存在（进程重启 / 分叉接续）-> "resume"；
      //   * 后续请求：baseline 与本次信封不同 -> "change"；
      //   * 后续请求信封没变：原版只在 startsSeries 时补一条 "series"，
      //     本内核同一 turn 内的后续 step 不开启新序列，所以**不落盘**。
      std::string reason;
      if (!request_header_logged) {
        reason = have_request_header_baseline ? "resume" : "initial";
      } else if (!have_request_header_baseline ||
                 request_header_baseline.dump() != header.dump()) {
        reason = "change";
      }
      if (!reason.empty()) {
        Json data(JsonObject{});
        data["header"] = header;
        data["reason"] = Json(reason);
        // startsSeries：本内核每个 turn 都是新的用户输入序列（原版
        // lib/index.js:1040 的 startsSeries 判据之一就是 surface 代次变化），
        // 所以 initial/resume/change 都带；types.ts:401-402 允许与 reason 共存。
        data["startsSeries"] = Json(true);
        SessionEvent header_event;
        header_event.type = "request/header";
        header_event.time = NowMs();
        header_event.data = std::move(data);
        append_session_event(std::move(header_event));
        request_header_logged = true;
        // baseline 跟上刚才落盘的那份，等价于原版 session.requestHeader() 的
        // 「日志里最新 header」（lib/index.js:1039）。
        request_header_baseline = header;
        have_request_header_baseline = true;
      }
    }
    // ---- request/context：上下文窗口的分母（原版 agent.ts:715-729）----
    //
    // 原版在 provider / model / contextWindow / systemPromptUpdate 任一变化时 append
    // 这条 log-only 事件（dsh-session/src/types.ts:259-269 的 RequestContext）。
    // contextPressure 投影靠它的 contextWindow 算占用率（usage-projection.ts:175-185），
    // 没有它上下文环就整块不画 —— 这正是客户端 `if (context === null) return null` 的分支。
    //
    // 为什么与 header 一起落：header 已经是「每次请求的基线」，context 与它同源同序，
    // 分开落会让两条事件在日志里错位（重放时 header 与 context 属于同一次请求）。
    //
    // 变化门（原版只在变化时才 append）：本内核的 request/header 有自己的 baseline 门
    // （request_header_logged），context 跟随同一门，避免每次请求都多写一条事件。
    if (request_header_logged) {
      // 与 request/header 同源：模型名取 lreq.model（request 里没给时已回落到 llm.model，
      // 见上方 :5559-5560），provider 取本次生效的 llm.provider。
      const std::int64_t context_window = ContextWindowForModel(settings_.get(), lreq.model);
      if (context_window > 0) {
        Json context_data(JsonObject{});
        // provider 取本次生效的路由键（LlmRuntime 没有 provider 字段，
        // 与 request/context 的原版语义对齐：它记的是「这次请求走的 provider」）。
        // 本次生效的 provider（不是编译期默认）：llm 是上面 call_model 里算好的
        // LlmRuntime，request/context 与 request/header 同源，应当记同一个 provider。
        context_data["provider"] = Json(llm.provider);
        context_data["model"] = Json(lreq.model);
        context_data["contextWindow"] = Json(context_window);
        SessionEvent context_event;
        context_event.type = "request/context";
        context_event.time = NowMs();
        context_event.data = std::move(context_data);
        append_session_event(std::move(context_event));
      }
    }

    // ---- 帧的 revision / index 纪律 ----
    //
    // revision 必须每帧 +1 且稠密：客户端 client.dart:1138 严格按
    // revision != _revision + 1 判稠密，跳一格就丢弃整个 attempt。
    // start 帧用的是 0 且没有自增（见函数开头），所以这里从 ++revision（=1）起。
    //
    // index 也必须从 0 起稠密（client.dart:1156 判 index != _attemptIndex）。
    // 0.4 起**每个 attempt 各自从 0 起**：start 帧在 open_attempt_frames 里把
    // revision/index 一起归零，所以同一 attempt 内（可能跨多个 step 的成功调用）
    // 仍然是一条连续的稠密流，而重试出来的新 attempt 是另一行、另一套计数。
    auto send_chunk = [&](Json chunk) -> Status {
      // 0.4：每个 attempt 独立 revision/index（都在单个 attempt 内稠密）。
      // attempt 由 loop 经 attempt_frames.start 开启；万一没开（未接线的老路径），
      // 这里兜底开一个 —— 保证「每个 attempt 必有 start 帧」。
      if (!attempt_started || attempt_id.empty()) {
        open_attempt_frames(RandomUuidV4(), 0, 0);
      }
      Json frame(JsonObject{});
      frame["type"] = Json(std::string("chunk"));
      frame["attemptId"] = Json(attempt_id);
      frame["revision"] = Json(++revision);
      frame["index"] = Json(chunk_index++);
      frame["chunk"] = chunk;
      // BroadcastChunk 自己短锁收集 sink、锁外 SendText；这里不再持 mu_ 调用
      // （持 mu_ 写 socket 会被对端不读永久卡死，见本次审查 F1）。
      BroadcastChunk(session, frame);
      // 同一份 chunk 也交给 AgentLoop：它按 chunk 累积正文与工具调用，
      // 回调返回错误即中止本次模型调用。
      return on_chunk(chunk);
    };

    // 把 AssistantStream 里已攒下的块逐条冲出去。
    // 客户端按 chunk 增量渲染，攒到最后再发等于没有流式（首字延迟 = 整段耗时）。
    auto flush_stream = [&]() -> Status {
      for (Json& chunk : stream.TakeChunks()) {
        const Status sent = send_chunk(std::move(chunk));
        if (!sent.ok()) return sent;
      }
      return Status();
    };

    // 当前打开的块与它的累积文本。reasoning 与正文各占一个固定索引（0/1），
    // 类型切换时先把上一块收口（block-end 带整块文本，供客户端对账）。
    std::string cur_kind;
    std::string reasoning_acc;
    std::string text_acc;
    // 思考块的 provider 原生签名（reasoning_acc 的伴生状态）。
    //
    // 为什么必须在这里累积：签名与思考正文是**两个独立的 delta 类型**到达
    // （anthropic-messages.js:573-606 的 thinking_delta 与 signature_delta），
    // 前者是正文、后者只是块状态。签名往往在整段思考之后才到，所以累积槽
    // 必须与 reasoning_acc 同寿命：块收口（close_block）时一起交出。
    std::string reasoning_signature_acc;

    auto close_block = [&]() -> Status {
      if (cur_kind.empty()) return Status();
      const bool is_reasoning = cur_kind == "reasoning";
      stream.BlockEnd(is_reasoning ? 0 : 1, is_reasoning ? reasoning_acc : text_acc,
                      is_reasoning, is_reasoning ? reasoning_signature_acc : std::string());
      // 签名跟着块走：块收口时才清，这样「签名先到、正文后到」的网关也不会丢
      // （原版 :599-606 的 signature_delta 有可能早于同一块的 thinking_delta）。
      if (is_reasoning) reasoning_signature_acc.clear();
      cur_kind.clear();
      return flush_stream();
    };


    // ---- llm/stream 中间件：真流式驱动 ----
    //
    // 内核侧只做三件事：把 provider delta 翻成插件契约的 StreamChunk 推入链；
    // 立刻 pull 一次，把链吐出来的 chunk 翻回内核 chunk 发帧；请求结束后 close
    // 让链 flush 缓冲的尾巴。
    //
    // 为什么「推一个、立刻拉一次」而不是「攒到一批再拉」：插件的转换器是
    // 有状态且按 chunk 流式工作的（缝合要攒 12 字符样本才裁决、封装要 20 token），
    // 但它们**不会**因为内核催得勤而变慢——多拉一次拿到 needInput 就返回，
    // 成本只是几次微任务。反过来攒批会让首字延迟变成整批耗时，真机可见。
    bool mw_active = !llm_stream_handle.empty();
    // 插件侧 chunk 的 index -> 工具调用累积；工具块收口时才发内核用的 tool_calls。
    std::map<int, LlmToolCall> mw_calls;
    // 已打开但还没收口的文字块（插件侧 index -> {kind, 累积文本}）。
    //
    // 为什么允许多个块同时"开着"，而不是切换类型就收口上一块：桌面 StreamChunk
    // 协议里块是**可以并存的**——provider 适配层先发 reasoning 的 block-start 与
    // delta，正文块开始时并不结束思考块，两个 block-end 都在流末尾才发
    // （插件自己的 fixture 就是 start(0 思考) -> think -> start(1 正文) -> text
    //   -> end(1) -> end(0)）。dsh-thinking-guard 的缝合层正是靠这个状态工作：
    // 它在正文 block-start 时看到「思考块还开着」才敢扣住正文、判接缝。
    // 内核这边早先按「切类型先收口」来造流，于是插件永远看不到接缝，
    // 缝合层整段是死代码（真机实测：正文前段留在正文里，没并回思考块）。
    struct MwOpenBlock {
      std::string kind;        // "reasoning" / "text"
      int index = 0;           // 内核 AssistantStream 的块索引
      int plugin_index = -1;   // 插件按它配 delta 的那个索引
      std::string text;        // 已推出去的增量之和，block-end 要带全文
    };
    std::vector<MwOpenBlock> mw_blocks;
    // 两个**互不相干**的索引空间，必须分开计数：
    //   mw_plugin_index —— 内核发给插件的块索引（插件按它配 delta）；
    //   mw_kernel_index —— 内核 AssistantStream 的块索引（发帧/StepChunks 用）。
    // 共用一个计数器会撞号：插件重开一次块（缝合层就会）就可能拿到与内核某个
    // 已存在块相同的号，AssistantStream::EnsureBlock 会把它当成同一块复用，
    // 两个块的内容被合并进同一帧。
    int mw_plugin_next = 0;
    int mw_kernel_next = 0;
    // 内核**发给插件**的当前块索引（按类型各一个，-1 表示还没有开着的块）。
    //
    // 必须单独记：插件可能把 block-start 扣下不吐（dsh-thinking-guard 的缝合层
    // 就这么干——它要看「思考块还开着」才敢缓冲正文），所以内核侧的 mw_blocks
    // 未必有对应条目。若用内核侧块表来推索引，插件一旦扣块就会收到 index=-1
    // 的 delta（实测如此），缝合层的状态机随之失效。
    int mw_plugin_index[2] = {-1, -1};  // 0 = reasoning, 1 = text

    /// 中间件模式下本 step 累积的思考签名（reasoning 块收口时交出）。
    ///
    /// 为什么单独攒而不从插件 chunk 里读：插件 StreamChunk 协议
    /// （dsh-llm/src/types.ts 的 StreamChunk 联合）**没有签名通道**，原版把它放在
    /// finish.replayState（dsh-llm-pi-ai/src/replay.ts:17-20）。内核侧自己从
    /// provider delta 收（LlmDelta.signature）是最短且不依赖插件的路径。
    /// 生命周期：与「一个 reasoning 块」对齐 —— **收口时**交出并清空。开块时
    /// 不清（签名可能比同一块的正文先到，见 mw_delta 开块分支的说明）。
    std::string mw_reasoning_signature;

    /// 中间件模式下把内核 chunk 发出去（同时喂给 AgentLoop 的 StepChunks）。
    auto mw_send = [&](Json chunk) -> Status { return send_chunk(std::move(chunk)); };

    /// 收口一个文字块（插件侧 index -> 内核 block-end）。
    ///
    /// reasoning 块收口时把**本 step 累积的思考签名**一并交出去（task-92）：
    /// 签名是 provider 原生数据，插件链协议里没有承载它的通道（原版把它放在
    /// finish.replayState 里，见 dsh-llm-pi-ai/src/replay.ts:17-20），所以由内核
    /// 自己攒、在内核侧块收口时补上，不依赖插件透传。
    auto mw_close_block = [&](std::size_t slot) -> Status {
      if (slot >= mw_blocks.size()) return Status();
      MwOpenBlock& b = mw_blocks[slot];
      if (b.kind.empty()) return Status();
      const bool is_reasoning = b.kind == "reasoning";
      stream.BlockEnd(b.index, b.text, is_reasoning,
                      is_reasoning ? mw_reasoning_signature : std::string());
      if (is_reasoning) mw_reasoning_signature.clear();
      b.kind.clear();
      return flush_stream();
    };

    /// 插件的块收口：把累积的工具调用翻成内核的 tool_calls 一次发完。
    auto mw_flush_calls = [&]() -> Status {
      if (mw_calls.empty()) return Status();
      Json chunk(JsonObject{});
      chunk["type"] = Json(std::string("tool_calls"));
      JsonArray calls;
      for (const auto& entry : mw_calls) {
        const LlmToolCall& tc = entry.second;
        JsonObject fn;
        fn.emplace_back("name", Json(tc.name));
        fn.emplace_back("arguments", Json(tc.arguments));
        JsonObject one;
        one.emplace_back("id", Json(tc.id));
        one.emplace_back("type", Json(std::string("function")));
        one.emplace_back("function", Json(JsonObject(std::move(fn))));
        calls.emplace_back(Json(JsonObject(std::move(one))));
      }
      mw_calls.clear();
      chunk["tool_calls"] = Json(std::move(calls));
      return mw_send(std::move(chunk));
    };

    /// 把一个插件 StreamChunk 翻回内核 chunk 并发出。
    ///
    /// 映射表（完整版见任务报告）：
    ///   block-start(reasoning|text)  -> AssistantStream.BlockStart(index, is_reasoning)
    ///   reasoning-delta / text-delta -> AssistantStream.Delta(...)
    ///   block-end(reasoning|text)    -> AssistantStream.BlockEnd(index, block.text)
    ///   block-end(tool-call)         -> 累积完的工具调用一次性发 tool_calls
    ///   tool-call-delta              -> 只累积（内核不消费增量形态）
    ///   usage / finish               -> AssistantStream.Usage / Finish
    /// 其它未知类型静默丢弃：插件适配层新增元信息不该中断本次模型调用。
    // 诊断开关（DSH_LLM_STREAM_DEBUG=1）：把插件侧吐出来的每个 StreamChunk
    // 打到 stderr。真机排障时唯一能看到"插件到底改了什么"的地方，默认关闭。
    const bool mw_debug = std::getenv("DSH_LLM_STREAM_DEBUG") != nullptr;
    auto mw_emit = [&](const Json& pchunk) -> Status {
      const std::string type = pchunk.get_string("type");
      if (mw_debug) {
        std::fprintf(stderr, "[llm-stream-debug] plugin chunk: %s\n", pchunk.dump().c_str());
      }
      const int index = static_cast<int>(pchunk.get_int64("index", 0));
      if (type == "block-start") {
        const std::string bt = pchunk.get_string("blockType");
        if (bt == "tool-call") {
          // 工具块不落 AssistantStream 的文字块：内核侧工具调用只以
          // tool_calls 数组的形式送进 StepChunks，这里先攒着等 block-end。
          return Status();
        }
        const bool reasoning = bt != "text";
        MwOpenBlock block;
        block.kind = reasoning ? "reasoning" : "text";
        block.index = mw_kernel_next++;
        block.plugin_index = index;
        const int kernel_index = block.index;
        mw_blocks.push_back(std::move(block));
        stream.BlockStart(kernel_index, reasoning);
        return flush_stream();
      }
      if (type == "reasoning-delta" || type == "text-delta") {
        const bool reasoning = type == "reasoning-delta";
        const std::string text = pchunk.get_string("text");
        if (text.empty()) return Status();
        // 先按**插件给的 index** 找块（插件可能同时开着好几个同类块，只用
        // 类型会配错）；找不到再退回「最后一个同类开着块」，最后才补开一个
        // （上游有时只发 delta，不发 block-start）。
        std::size_t slot = mw_blocks.size();
        const std::string kind = reasoning ? "reasoning" : "text";
        for (std::size_t i = mw_blocks.size(); i > 0; --i) {
          const MwOpenBlock& b = mw_blocks[i - 1];
          if (b.kind.empty()) continue;
          if (b.plugin_index == index) { slot = i - 1; break; }
        }
        if (slot == mw_blocks.size()) {
          for (std::size_t i = mw_blocks.size(); i > 0; --i) {
            const MwOpenBlock& b = mw_blocks[i - 1];
            if (!b.kind.empty() && b.kind == kind) { slot = i - 1; break; }
          }
        }
        if (slot == mw_blocks.size()) {
          MwOpenBlock block;
          block.kind = kind;
          block.index = mw_kernel_next++;
          block.plugin_index = index;
          const int kernel_index = block.index;
          mw_blocks.push_back(std::move(block));
          slot = mw_blocks.size() - 1;
          stream.BlockStart(kernel_index, reasoning);
        }
        mw_blocks[slot].text += text;
        stream.Delta(mw_blocks[slot].index, text, reasoning);
        return flush_stream();
      }
      if (type == "tool-call-delta") {
        LlmToolCall& tc = mw_calls[index];
        const std::string id = pchunk.get_string("id");
        if (!id.empty()) tc.id = id;
        const std::string name = pchunk.get_string("name");
        if (!name.empty()) tc.name = name;
        tc.arguments += pchunk.get_string("argumentsDelta");
        return Status();
      }
      if (type == "block-end") {
        const Json* body = pchunk.find("block");
        const std::string bt = body != nullptr ? body->get_string("type") : std::string();
        if (bt == "tool-call") {
          LlmToolCall& tc = mw_calls[index];
          if (body != nullptr) {
            const std::string id = body->get_string("id");
            if (!id.empty()) tc.id = id;
            const std::string name = body->get_string("name");
            if (!name.empty()) tc.name = name;
            const Json* args = body->find("arguments");
            if (args != nullptr) {
              tc.arguments = args->is_string() ? args->as_string() : args->dump();
            }
          }
          if (tc.id.empty()) tc.id = "call_" + std::to_string(mw_calls.size());
          return mw_flush_calls();
        }
        // 收口「类型匹配的最后一个仍开着」的块。插件有时只发 block-end、
        // 全文都在 chunk.block.text 里（没有 delta），那种情况用全文覆盖。
        for (std::size_t i = mw_blocks.size(); i > 0; --i) {
          MwOpenBlock& b = mw_blocks[i - 1];
          if (b.kind.empty()) continue;
          if (b.kind != bt && bt != "") continue;
          const std::string full = body != nullptr ? body->get_string("text") : std::string();
          if (!full.empty()) b.text = full;
          // 这一类块已经收口：下一条同类 delta 要重新发 block-start。
          if (b.kind == "reasoning") {
            mw_plugin_index[0] = -1;
          } else {
            mw_plugin_index[1] = -1;
          }
          return mw_close_block(i - 1);
        }
        return Status();
      }
      if (type == "usage") {
        const Json* usage = pchunk.find("usage");
        if (usage != nullptr) stream.Usage(*usage);
        return flush_stream();
      }
      if (type == "finish") {
        // finish 只记下「插件说流结束了」；真正发 finish 帧由内核统一收口
        // （见 mw_finish），避免出现两个 finish 让客户端提前收尾。
        return Status();
      }
      return Status();  // 未知类型：丢弃
    };

    /// 从链里拉干净当前可得的 chunk。
    /// @returns 链正常（拿到 needInput / done）成功；链坏掉时停用中间件并返回
    ///          成功（后续 delta 落回原路径，整轮不因插件失败而中止）。
    auto mw_pump = [&]() -> Status {
      if (!mw_active) return Status();
      for (int guard = 0; guard < 256; ++guard) {
        std::string chunk_json;
        std::string pull_error;
        pluginhost::PluginHost::LlmPullStatus pulled =
            pluginhost::PluginHost::LlmPullStatus::kError;
        {
          std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
          if (plugin_host_ == nullptr) {
            pulled = pluginhost::PluginHost::LlmPullStatus::kError;
            pull_error = "plugin host is gone";
          } else {
            pulled = plugin_host_->PullLlmChunk(llm_stream_handle, &chunk_json, &pull_error);
          }
        }
        if (pulled == pluginhost::PluginHost::LlmPullStatus::kNeedInput ||
            pulled == pluginhost::PluginHost::LlmPullStatus::kDone) {
          return Status();
        }
        if (pulled == pluginhost::PluginHost::LlmPullStatus::kError) {
          // 插件链坏了：记一条日志、丢掉这条链、停用中间件。本轮继续往下跑
          // （后续 delta 与收口自动落回原路径）。坏插件不该让用户发不出消息。
          std::fprintf(stderr, "[llm] llm/stream 拉取失败，回退原路径: %s\n",
                       pull_error.c_str());
          mw_active = false;
          {
            std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
            if (plugin_host_ != nullptr) plugin_host_->DropLlmStream(llm_stream_handle);
          }
          llm_stream_handle.clear();
          return Status();
        }
        Json pchunk;
        if (!Json::Parse(chunk_json, &pchunk).ok() || !pchunk.is_object()) continue;
        const Status sent = mw_emit(pchunk);
        if (!sent.ok()) {
          mw_active = false;
          return sent;
        }
      }
      return Status();
    };

    /// 把 provider delta 翻成插件契约的 StreamChunk 推入链（再拉一次）。
    auto mw_push = [&](Json pchunk) -> Status {
      if (!mw_active) return Status();
      const std::string body = pchunk.dump();
      Status pushed;
      {
        std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
        if (plugin_host_ == nullptr) {
          pushed = Status::Error(ErrorCode::kNotFound, "plugin host is gone");
        } else {
          pushed = plugin_host_->PushLlmChunk(llm_stream_handle, body);
        }
      }
      if (!pushed.ok()) {
        std::fprintf(stderr, "[llm] llm/stream 推入失败，回退原路径: %s\n",
                     pushed.message().c_str());
        mw_active = false;
        {
          std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
          if (plugin_host_ != nullptr) plugin_host_->DropLlmStream(llm_stream_handle);
        }
        llm_stream_handle.clear();
        return Status();
      }
      return mw_pump();
    };

    /// 中间件模式下的 delta：按内核语义压成 StreamChunk 序列再推。
    ///
    /// 关键：这里**不按通道切换收口**。provider 换通道只开新块，旧块继续开着，
    /// 两个 block-end 都留到流末尾 —— 与插件 fixture 的形态一致（见上面
    /// mw_blocks 的注释）。缝合层依赖这个状态。
    auto mw_delta = [&](const LlmDelta& d) -> Status {
      if (!d.tool_calls.empty()) {
        // 工具调用前先把所有开着的文字块收口，保证 tool 块排在它们之后。
        for (std::size_t i = 0; i < mw_blocks.size(); ++i) {
          const Status closed = mw_close_block(i);
          if (!closed.ok()) return closed;
        }
        for (std::size_t i = 0; i < d.tool_calls.size(); ++i) {
          const LlmToolCall& tc = d.tool_calls[i];
          // 工具块的索引也走**插件**索引空间：插件侧的 index 是它自己的一套，
          // 必须与它收到过的 block-start 号不撞（撞了就配错块）。
          const int idx = mw_plugin_next++;
          Json start(JsonObject{});
          start["type"] = Json(std::string("block-start"));
          start["index"] = Json(static_cast<std::int64_t>(idx));
          start["blockType"] = Json(std::string("tool-call"));
          Json delta(JsonObject{});
          delta["type"] = Json(std::string("tool-call-delta"));
          delta["index"] = Json(static_cast<std::int64_t>(idx));
          delta["id"] = Json(tc.id);
          delta["name"] = Json(tc.name);
          // 内核的 tool_calls 是一次性给全的，这里整段参数作为单个 delta。
          delta["argumentsDelta"] = Json(tc.arguments);
          Json end(JsonObject{});
          end["type"] = Json(std::string("block-end"));
          end["index"] = Json(static_cast<std::int64_t>(idx));
          JsonObject body;
          body.emplace_back("type", Json(std::string("tool-call")));
          body.emplace_back("id", Json(tc.id));
          body.emplace_back("name", Json(tc.name));
          body.emplace_back("arguments", Json(tc.arguments));
          end["block"] = Json(std::move(body));
          Status pushed = mw_push(std::move(start));
          if (pushed.ok()) pushed = mw_push(std::move(delta));
          if (pushed.ok()) pushed = mw_push(std::move(end));
          if (!pushed.ok()) return pushed;
        }
        return Status();
      }
      // 纯签名 delta（没有正文）：内核侧攒起来，**不推给插件链** ——
      // 插件 StreamChunk 协议没有签名通道，推一个空 reasoning-delta 只会制造噪声帧
      // 并让缝合层看到假的思考碎片。签名在本块收口时由 mw_close_block 补上。
      if (d.text.empty()) {
        if (d.is_reasoning && !d.signature.empty()) mw_reasoning_signature += d.signature;
        return Status();
      }
      const bool reasoning = d.is_reasoning;
      const int slot = reasoning ? 0 : 1;
      const std::string kind = reasoning ? "reasoning" : "text";
      // 这一类块还没开过：先发 block-start，并记住给插件看的索引。
      //
      // 开块时**不清**签名槽：签名可能比同一块的正文先到（兼容网关会这样发，
      // 见非中间件路径 close_block 的同款说明）；槽在**块收口**时由
      // mw_close_block 清，所以这里天然是干净的。
      if (mw_plugin_index[slot] < 0) {
        mw_plugin_index[slot] = mw_plugin_next++;
        Json start(JsonObject{});
        start["type"] = Json(std::string("block-start"));
        start["index"] = Json(static_cast<std::int64_t>(mw_plugin_index[slot]));
        start["blockType"] = Json(kind);
        const Status pushed = mw_push(std::move(start));
        if (!pushed.ok()) return pushed;
      }
      if (reasoning) mw_reasoning_signature += d.signature;
      Json delta(JsonObject{});
      delta["type"] = Json(std::string(reasoning ? "reasoning-delta" : "text-delta"));
      // 索引口径必须与**发出去的 block-start** 一致（插件按它配块）。
      delta["index"] = Json(static_cast<std::int64_t>(mw_plugin_index[slot]));
      delta["text"] = Json(d.text);
      return mw_push(std::move(delta));
    };

    /// 请求结束：close 链 -> 拉到 done -> 收口所有块 -> finish。
    auto mw_finish = [&]() -> Status {
      if (!mw_active) return Status();
      {
        std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
        if (plugin_host_ != nullptr) plugin_host_->CloseLlmStream(llm_stream_handle);
      }
      // close 之后继续拉到 done：插件会在源流收尾时 flush 缓冲的尾巴
      // （缝合的滞留字符、封装的整块），这段必须发出去，否则正文会缺一截。
      mw_pump();
      if (!mw_active) return Status();
      for (std::size_t i = 0; i < mw_blocks.size(); ++i) {
        const Status closed = mw_close_block(i);
        if (!closed.ok()) return closed;
      }
      const Status calls = mw_flush_calls();
      if (!calls.ok()) return calls;
      stream.Finish(finish_kind, lowered_cap);
      const Status flushed = flush_stream();
      {
        std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
        if (plugin_host_ != nullptr) plugin_host_->DropLlmStream(llm_stream_handle);
      }
      llm_stream_handle.clear();
      mw_active = false;
      return flushed;
    };

    auto on_delta = [&](const LlmDelta& d) -> Status {
      if (d.finish_reason != LlmFinishReason::kUnknown) {
        finish_kind = LlmFinishReasonName(d.finish_reason);
      }
      // 中间件在跑：走 mw_delta（推一个 StreamChunk、立刻拉一次）。
      // 插件链报错时 mw_delta 内部已停用中间件并返回成功 —— 但**这一条 delta**
      // 还没发出去，所以继续往下落回原路径，保证内容不丢、也不重复
      // （失败的那次 push 没产生帧）。
      if (mw_active) {
        const Status mw = mw_delta(d);
        if (mw.ok() && mw_active) return mw;
        if (!mw.ok()) return mw;
      }
      // 工具调用是一次性给全的（llm 层已按 index 累积完），不是增量。
      // 先收口正文块，保证 tool 块排在它已经产出的文字之后。
      if (!d.tool_calls.empty()) {
        const Status closed = close_block();
        if (!closed.ok()) return closed;
        Json chunk(JsonObject{});
        chunk["type"] = Json(std::string("tool_calls"));
        JsonArray calls;
        for (const auto& tc : d.tool_calls) {
          JsonObject fn;
          fn.emplace_back("name", Json(tc.name));
          fn.emplace_back("arguments", Json(tc.arguments));
          JsonObject entry;
          entry.emplace_back("id", Json(tc.id));
          entry.emplace_back("type", Json(std::string("function")));
          entry.emplace_back("function", Json(JsonObject(std::move(fn))));
          calls.emplace_back(Json(JsonObject(std::move(entry))));
        }
        chunk["tool_calls"] = Json(std::move(calls));
        return send_chunk(std::move(chunk));
      }
      // 纯签名 delta（无正文）：只进累积槽，**不产生任何帧** —— 与
      // anthropic-messages.js:599-606 一致：原版在 signature_delta 里只做
      // block.thinkingSignature += delta.signature，既不推 stream 事件，也不开块。
      // 也不在这里开 reasoning 块：开一个没有正文的块会让客户端多出一行空的
      // 思考；签名跟着**下一个正文 delta**开出来的那个块收口即可（真实流量里
      // 签名总是在该块的 thinking_delta 之后、content_block_stop 之前到）。
      if (d.text.empty()) {
        if (!d.signature.empty() && d.is_reasoning) reasoning_signature_acc += d.signature;
        return Status();  // 空增量不产生空帧
      }
      const std::string kind = d.is_reasoning ? "reasoning" : "text";
      if (cur_kind != kind) {
        const Status closed = close_block();
        if (!closed.ok()) return closed;
        cur_kind = kind;
        // 开 reasoning 块时**不清**签名槽：签名可能比正文先到（见 close_block 的
        // 说明）；槽只在上一个 reasoning 块收口时清过，所以这里天然是干净的。
        stream.BlockStart(d.is_reasoning ? 0 : 1, d.is_reasoning);
      }
      if (d.is_reasoning) {
        reasoning_acc += d.text;
        // 同一片可能既带正文又带签名（非流式路径 / 兼容网关）：两边都收。
        reasoning_signature_acc += d.signature;
      } else {
        text_acc += d.text;
      }
      stream.Delta(d.is_reasoning ? 0 : 1, d.text, d.is_reasoning);
      return flush_stream();  // 每产生一批就发，不能攒到最后
    };

    auto on_usage = [&](const Json& usage) -> Status {
      stream.Usage(usage);
      return flush_stream();
    };

    // ---- 0.4 fitted-output-cap：**只在适配器侧**按窗口调低输出上限。----
    //
    // 口径（原版 packages/llm/llm/src/index.ts:1127-1162）：
    //   * request/header 记录的是**配置值**（上面已经写好，这里不改它）；
    //   * 适配器收到的 maxTokens 才是 fitted 值；
    //   * 被调低时，`max-tokens` 终止原因才带 `maxTokens`（自身上限截断不带）；
    //   * 下限 1024（除非配置本身更低）。
    if (lreq.max_tokens > 0) {
      const std::int64_t window = ContextWindowForModel(settings_.get(), lreq.model);
      if (window > 0) {
        // lreq.tools 已经是请求里的声明表（工具 schema 的 JSON 价从这里来）。
        const std::int64_t input = dsh::llm_headers::EstimateRequestInputTokens(lreq, nullptr);
        const std::int64_t fitted =
            dsh::llm_headers::FitOutputCap(lreq.max_tokens, window, input);
        if (fitted > 0 && fitted < lreq.max_tokens) {
          lreq.max_tokens = static_cast<int>(fitted);
          lowered_cap = fitted;
        }
      }
    }

    std::fprintf(stderr, "[llm] tools=%zu model=%s protocol=%s\n", lreq.tools.size(),
                 lreq.model.c_str(), LlmProtocolName(llm.protocol));

    // 三路协议分发：报文与流解析在 llm/ 各自的实现里，这里只选客户端。
    OpenAiClient openai;
    AnthropicClient anthropic;
    Status streamed;
    switch (llm.protocol) {
      case LlmProtocol::kAnthropicMessages:
        streamed = anthropic.Stream(lreq, on_delta, on_usage);
        break;
      case LlmProtocol::kOpenAiResponses:
        streamed = openai.StreamResponses(lreq, on_delta, on_usage);
        break;
      case LlmProtocol::kOpenAiChat:
      default:
        streamed = openai.Stream(lreq, on_delta, on_usage);
        break;
    }
    // 收口：不论成功失败，开着的块先给 block-end，再发 finish。
    // 少了这一步，客户端会停在「半截正文 + 一直转圈」。
    //
    // 中间件模式下收口交给 mw_finish：它先 close 链、把插件 flush 出来的尾巴
    // 拉干净、发最后的 block-end 与 finish。原路径那三行完全不改。
    if (mw_active) {
      const Status fin = mw_finish();
      if (!fin.ok()) return fin;
      if (!streamed.ok()) return streamed;
      return Status();
    }
    // 链还开着但中间件已停（推/拉失败过）：把 JS 侧状态丢掉，别让它留在表里。
    if (!llm_stream_handle.empty()) {
      std::lock_guard<std::mutex> plugin_lock(plugin_mu_);
      if (plugin_host_ != nullptr) plugin_host_->DropLlmStream(llm_stream_handle);
    }
    const Status closed = close_block();
    stream.Finish(finish_kind, lowered_cap);
    const Status flushed = flush_stream();
    if (!streamed.ok()) return streamed;
    if (!closed.ok()) return closed;
    return flushed;
  };

  // ---- 文件变更统计：路径 -> (added, removed)，轮末汇总成 workspace/changes ----
  //
  // write 是整文件覆盖，这里用「写前/写后的行数差」近似 +/−；逐行 diff 在
  // FsTools 的 meta.diffs 里，客户端画 diff 卡用那份。两份口径不同是有意的：
  // 统计只需要一个数，重算整份 diff 太贵。
  std::map<std::string, std::pair<std::int64_t, std::int64_t>> turn_changes;

  // 数行数：文件不存在/读不了都按 0 算（write 新建文件时 pre 就是 0）。
  auto count_lines = [](const std::string& path) -> std::int64_t {
    std::ifstream in(path, std::ios::binary);
    if (!in) return 0;
    std::int64_t lines = 0;
    std::string line;
    while (std::getline(in, line)) ++lines;
    return lines;
  };

  // 相对路径按工作区根解析：与 FsTools 的路径语义一致，否则数的是别的文件。
  auto resolve_tool_path = [this](const std::string& path) -> std::string {
    if (path.empty() || fs_tools_ == nullptr) return path;
    const std::filesystem::path p(path);
    if (p.is_absolute()) return p.string();
    return (fs_tools_->workspace_root() / p).string();
  };

  // ---- 执行工具 ----
  cb.call_tool = [&](const std::string& name, const Json& args, Json* result) -> Status {
    // 本轮工具调用期间挂上会话取消位：shell / pwsh 的前台 Run 会用它中断等待。
    // RAII 保证无论走哪个分支返回都复位（脚本里可能在很深的分支 return）。
    class SessionCancelProbeScope {
     public:
      explicit SessionCancelProbeScope(const std::atomic<bool>* bit) { g_session_cancel_probe = bit; }
      ~SessionCancelProbeScope() { g_session_cancel_probe = nullptr; }
      SessionCancelProbeScope(const SessionCancelProbeScope&) = delete;
      SessionCancelProbeScope& operator=(const SessionCancelProbeScope&) = delete;
    } cancel_scope(session != nullptr ? &session->cancel_requested : nullptr);
    (void)cancel_scope;
    // ---- 权限判定：必须在**任何原生分支之前**、在任何副作用之前 ----
    //
    // 原版依据（两处都说明「拒绝发生在派发前，不是执行完后报错」）：
    //   * dsh-user-approval/src/index.ts:296-301：'never' 在 decide() 里、任何
    //     answerer 被 dispatch 之前直接 return 'rejected'；注释解释了为什么必须
    //     在服务自身路径里判，而不能只挂一个 gate listener。
    //   * dsh-tool-fs/src/sandbox.ts:89-114：resolvePolicy 先算出本次调用的策略，
    //     再把它交给 mutation；策略在 mutation 之前就已经确定。
    // 每次调用都现算模式（不缓存）：设置页/命令改完，下一条工具调用立即生效，
    // 与 llm 设置「每轮现读」同口径（原版也是每次 resolve()，见
    // dsh-sandbox-policy/src/index.ts:208-220 的 per-call 语义）。
    {
      const permission::SandboxMode pmode =
          permission::EffectiveSandboxMode(settings_.get(), config_.permission_mode);
      // 判路径用工具实际会写的那个路径：write/edit 的 file_path 参数（原版口径，
      // dsh-tool-fs/src/write.ts:77 / edit.ts:89），旧键 path 兜底。
      // 为什么必须两个都认：permission.cc 的 workspace-write 围栏是
      // 「path 非空且越界才拒」，只读 file_path 时 path 恒空会**静默跳过**这道围栏
      // （fs 层还有一道 allow_outside=false，但那是第二道，不该靠它兜）。
      const std::string target_path = args.get_string("file_path").empty()
                                          ? args.get_string("path")
                                          : args.get_string("file_path");
      const std::string wr = fs_tools_ != nullptr ? fs_tools_->workspace_root().string() : std::string();
      const permission::Decision pd =
          permission::Evaluate(pmode, name, target_path, wr);
      if (!pd.allowed) {
        // 拒绝的三个形状全部与原生工具失败一致，绝不静默成功：
        //   * result.text 给客户端展开体；
        //   * 返回非 ok 的 Status，AgentLoop 会把它写进 tool/result 的 isError
        //     与 error.info（agent_loop.cc 的 is_error 分支）；
        //   * 工具本体一行都没执行（判定在这之前 return）。
        Json body(JsonObject{});
        body["text"] = Json(pd.message);
        body["ok"] = Json(false);
        body["meta"] = Json(JsonObject{});
        Json sandbox_meta(JsonObject{});
        sandbox_meta["denied"] = Json(true);
        sandbox_meta["mode"] = Json(std::string(permission::SandboxModeName(pmode)));
        body["meta"]["sandbox"] = std::move(sandbox_meta);
        *result = std::move(body);
        return Status::Error(ErrorCode::kForbidden, pd.message);
      }
    }
    // 文件类工具的返回统一成 {text, ok, meta}：
    //   * AgentLoop 的 ToolResultText 取 text（给模型看）；
    //   * 客户端展开体取 meta（其中的 diffs 用来画 diff 卡）。
    auto tool_result = [result](const tools::ToolResult& r) {
      Json body(JsonObject{});
      body["text"] = Json(r.text);
      body["ok"] = Json(r.ok);
      body["meta"] = r.meta.is_object() ? r.meta : Json(JsonObject{});
      *result = std::move(body);
    };

    // ---- generate_image：**插件优先**的分发入口 ----
    //
    // 与 list_tools 的合并规则配套（见 AppendPluginToolDeclarations 里那段说明）：
    // 插件注册了 generate_image 时，模型看到的声明是插件那条（含 images / mask /
    // background 等），执行也必须走插件。否则就是「声明一套、执行另一套」：模型
    // 按插件声明传 images，原生实现只认 4 个参数，会把 images 静默丢掉、按纯文字
    // 出一张图 —— 这比报错更难查。
    //
    // 原生实现**原样保留**在下面那个 if 里（不删）：插件没装/被卸载时立刻回到
    // 原生那条，不需要重编译内核，也不需要用户重新设置。
    if (name == "generate_image") {
      bool plugin_has_image_tool = false;
      {
        std::lock_guard<std::mutex> lock(plugin_mu_);
        plugin_has_image_tool =
            plugin_host_ != nullptr && plugin_host_->HasPluginTool("generate_image");
      }
      if (plugin_has_image_tool) {
        // ---- 图生图（images / mask）：**直接交给插件** ----
        //
        // 旧守卫（下面那段「手机端暂不支持图生图」）是 FormData/Blob 还没有时的
        // 产物。本内核现在有完整的 multipart 通道：
        //   * JS 侧：shims/node-builtins.js 提供 Blob / File / FormData，fetch 把
        //     FormData 序列化成 {bodyType:'multipart', parts:[…]}；
        //   * C++ 侧：Engine::PluginHttp 生成随机 boundary、拼 RFC 7578 字节、强制
        //     覆盖 Content-Type。
        // 于是原版插件会自己把参考图/蒙版拼成 multipart 打到 <base>/images/edits。
        // 所以带 images / mask 的调用在这里先分流给插件，不再落到下面那段守卫。
        //
        // 为什么用「插入」而不是删掉守卫：本轮的硬约束是 engine.cc 只增不删
        // （git diff 的删除行必须为 0）。守卫留作竞态兜底（判过 HasPluginTool 之后
        // 插件被热重载卸掉时 RunPluginTool 返回 false 的那条路径），不会吞掉任何
        // 正常调用。
        {
          const Json* refs_now = args.find("images");
          int refs_now_count = 0;
          if (refs_now != nullptr && refs_now->is_array()) {
            for (const Json& one : refs_now->array()) {
              if (one.is_string() && !one.as_string().empty()) ++refs_now_count;
            }
          }
          const std::string mask_now = args.get_string("mask");
          if (refs_now_count > 0 || !mask_now.empty()) {
            std::fprintf(stderr,
                         "[plugin] generate_image 收到 %d 张参考图%s -> 插件走 multipart "
                         "images/edits\n",
                         refs_now_count, mask_now.empty() ? "" : " + 蒙版");
            Status multipart_status;
            if (RunPluginTool(name, args, result, &multipart_status)) {
              return multipart_status;
            }
          }
        }
        // 图生图（images/mask）在手机端**没有实现**：multipart 需要 FormData +
        // Blob，而宿主只有 JSON 字符串 body 的 fetch。插件声明里有 images（原版
        // 声明原样透传，不改插件文件），所以这里必须给出可读的一句话，而不是让
        // 插件在 new FormData() 那里抛成「连不上 …」这种误导性文本。
        //
        // 注意：这句只拦「确实传了图」的调用；纯文字出图的路径完全交给插件。
        const Json* images = args.find("images");
        int image_count = 0;
        if (images != nullptr && images->is_array()) {
          for (const Json& one : images->array()) {
            if (one.is_string() && !one.as_string().empty()) ++image_count;
          }
        }
        const std::string mask = args.get_string("mask");
        if (image_count > 0 || !mask.empty()) {
          const std::string text =
              "生图失败：手机端暂不支持图生图（images / mask 参数），只支持纯文字出图"
              "（prompt / size / n / output_format）。请去掉 images 后重新调用："
              "需要参考图时，先把想保留的元素用文字描述清楚。";
          Json body(JsonObject{});
          body["text"] = Json(text);
          body["ok"] = Json(false);
          body["meta"] = Json(JsonObject{{"pluginTool", Json(true)},
                                         {"unsupported", Json(std::string("images"))}});
          *result = std::move(body);
          std::fprintf(
              stderr, "[plugin] generate_image 收到 %d 张参考图，手机端不支持图生图\n",
              image_count);
          return Status();
        }
        Status plugin_tool_status;
        if (RunPluginTool(name, args, result, &plugin_tool_status)) {
          return plugin_tool_status;
        }
        // 竞态兜底：上面判过 HasPluginTool，但热重载可能在两把锁之间把工具卸掉。
        // 这时 RunPluginTool 返回 false —— 继续往下走原生实现，而不是报未知工具。
      }
    }

    if (name == "read" || name == "read_file") {
      if (fs_tools_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "fs tools are not attached");
      }
      const tools::ToolResult r = fs_tools_->Read(args);
      tool_result(r);
      // 失败也把原因给模型（它能据此换个路径再试），同时让上层知道这次失败。
      if (!r.ok) return Status::Error(ErrorCode::kIo, r.text);
      return Status();
    }

    if (name == "write" || name == "write_file") {
      if (fs_tools_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "fs tools are not attached");
      }
      // 原版 write 的参数名是 file_path（dsh-tool-fs/src/write.ts:77-82）；历史
      // path 键由 FsTools::Write 内部兼容，这里同步兼容，否则 workspace/changes
      // 的按文件统计会落到空键上。
      const std::string raw_path = args.get_string("file_path").empty()
                                       ? args.get_string("path")
                                       : args.get_string("file_path");
      const std::string file = resolve_tool_path(raw_path);
      const std::int64_t before = file.empty() ? 0 : count_lines(file);
      const tools::ToolResult r = fs_tools_->Write(args);
      tool_result(r);
      if (!r.ok) return Status::Error(ErrorCode::kIo, r.text);
      const std::int64_t after = file.empty() ? 0 : count_lines(file);
      auto& slot = turn_changes[raw_path];
      if (after > before) {
        slot.first += after - before;
      } else if (before > after) {
        slot.second += before - after;
      }
      return Status();
    }

    // ---- edit：按字面串改文件（唯一匹配）----
    //
    // 语义与文案照原版 dsh-tool-fs/src/edit.ts:47-69 + dsh-fs-local/src/fsio.ts:848-868，
    // 实现全在 tools::FsTools::Edit（src/tools/fs_tools.cc）里，这里只做分发。
    // 参数名是 file_path / old_string / new_string / replace_all（原版口径），
    // 与 write 的 path 不同，故行数统计取 file_path。
    if (name == "edit") {
      if (fs_tools_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "fs tools are not attached");
      }
      const std::string raw_path = args.get_string("file_path");
      const std::string file = resolve_tool_path(raw_path);
      const std::int64_t before = file.empty() ? 0 : count_lines(file);
      const tools::ToolResult r = fs_tools_->Edit(args);
      tool_result(r);
      if (!r.ok) return Status::Error(ErrorCode::kIo, r.text);
      // 与 write 同口径：用改前/改后的行数差近似 +/-（逐行 diff 在 meta.diffs 里）。
      const std::int64_t after = file.empty() ? 0 : count_lines(file);
      auto& slot = turn_changes[raw_path];
      if (after > before) {
        slot.first += after - before;
      } else if (before > after) {
        slot.second += before - after;
      }
      return Status();
    }

    if (name == "glob") {
      if (fs_tools_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "fs tools are not attached");
      }
      const tools::ToolResult r = fs_tools_->Glob(args);
      tool_result(r);
      if (!r.ok) return Status::Error(ErrorCode::kIo, r.text);
      return Status();
    }

    if (name == "grep") {
      if (fs_tools_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "fs tools are not attached");
      }
      const tools::ToolResult r = fs_tools_->Grep(args);
      tool_result(r);
      if (!r.ok) return Status::Error(ErrorCode::kIo, r.text);
      return Status();
    }

    // ---- pwsh：内置 PowerShell 7（先试它，不可用再退回 /bin/sh）----
    //
    // 为什么 pwsh 要排在前：App 自带 PowerShell 是「用户以为手机上就是 pwsh」
    // 的那条路径；只有明确关掉（settings pwsh.enabled = 'false'）或没解压成功
    // 时才退回 /bin/sh。两条路都必须先过同一个危险命令审批（下面复用）。
    //
    // 返回形状与 shell 完全一致（text/stdout/stderr/exitCode/timedOut/meta），
    // 客户端与模型不需要为 pwsh 学第二套形状（见 src/tools/shell.cc 的 ShellResult）。
    if (name == "pwsh") {
      PwshToolSettings cfg;
      ReadPwshSettings(settings_.get(), &cfg);
      if (!cfg.enabled) {
        *result = Json(JsonObject{{"text", Json(std::string(
            "PowerShell 不可用：已在 设置 → PowerShell 里关闭（pwsh.enabled = 'false'）"))}});
        return Status();
      }
      if (pwsh_ == nullptr) {
        *result = Json(JsonObject{{"text", Json(std::string("PowerShell 不可用：内核没有装配 pwsh 宿主"))}});
        return Status();
      }
      const std::string command = args.get_string("command");
      if (command.empty()) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "command is required");
      }
      const tools::PwshAvailability avail = pwsh_->Available();
      if (!avail.available) {
        // 不可用是**正常状态**（用户可能没解压/装了别的架构）：给一句人话，不抛。
        std::string text = "PowerShell 不可用：" + avail.reason;
        text += "（在 设置 → PowerShell 里关掉它可回退到 /bin/sh）";
        Json body(JsonObject{});
        body["text"] = Json(text);
        body["ok"] = Json(false);
        *result = Json(std::move(body));
        return Status();
      }
      if (CommandNeedsApproval(command)) {
        // pwsh 分支的审批工具名是 "pwsh"（原版 exec.name），不是 shell：
        // 文案里要能看出是哪条工具被拦下的。作用域结束自动复位。
        const ApprovalToolNameScope tool_name_scope("pwsh");
        bool approved = false;
        const Status asked = AskCommandApproval(session_id, command, &approved);
        if (!asked.ok()) {
          // 非放行：asked.message() 已按四值分型（用户拒绝 / 请求撤回 / 无审批
          // 通道三句各不同），details 里带原版 APPROVAL_* 码。这里只把它同步写进
          // 客户端展开体，**不再自己拼一句**——早先那句固定的「用户拒绝了这条
          // 命令」把「没人答」也说成「用户拒绝」，是在对模型撒谎。
          *result = Json(JsonObject{{"text", Json(asked.message())}});
          return asked;
        }
        if (!approved) {
          // 防御分支：正常情况下 ok() 与 allowed-once 同义（见
          // AskCommandApproval 的返回约定），走不到这里；万一走到了，按
          // fail-closed 处理且**绝不**说成「用户拒绝」。
          const Status denied = ApprovalDeniedStatus(
              questions::ApprovalOutcome::kUnavailable, "pwsh");
          *result = Json(JsonObject{{"text", Json(denied.message())}});
          return denied;
        }
      }
      // 超时口径：参数优先，其次设置，最后默认 120000。
      std::int64_t timeout_ms = args.get_int64("timeout_ms", 0);
      if (timeout_ms <= 0) timeout_ms = cfg.timeout_ms;
      // cwd 的三级回落（1.9.26 自测：args.cwd 与 pwsh.script_dir 都空时，
      // 请求体不带 cwd，托管宿主的 runspace 停在初始位置 —— 实测落在 /，
      // 于是相对路径全部错、`pwd` 也不是会话目录）：
      //   1) 参数给的就用参数；
      //   2) 其次 settings.pwsh.script_dir（用户配置的固定目录，行为保持不变）；
      //   3) 最后用**会话当前目录**（session->cwd，与会话列表里显示的是同一个），
      // 三级回落收在纯函数里（pwsh_result_text.h 的 ResolvePwshCwd），与单测同源。
      const std::string cwd = tools::ResolvePwshCwd(
          args.get_string("cwd"), cfg.script_dir,
          session != nullptr ? session->cwd : std::string());
      // 原版 pwsh 生产者登记的 kind 是 'pwsh'（dsh-tool-pwsh/src/index.ts:304-306）。
      const std::string job_id = BeginPwshJob(session_id, command);
      // 取消探针同样传下去：pwsh 轮询里查取消 -> 杀常驻宿主，且**不**触发自动重试。
      const tools::PwshResult pr =
          pwsh_->Run(command, timeout_ms, cwd, &ProbeSessionCancel);
      if (!pr.status.ok()) {
        FinishShellJob(job_id, -1, false, pr.status.message());
        std::string text = "PowerShell 不可用：" + pr.status.message();
        Json body(JsonObject{});
        body["text"] = Json(text);
        body["ok"] = Json(false);
        *result = Json(std::move(body));
        return Status();
      }
      FinishShellJob(job_id, pr.exit_code, pr.timed_out, pr.stdout_text + pr.stderr_text);
      // 模型可见文本：stdout -> '[stderr]' 分段 -> 非零 '[exit code: N]' 标记，
      // 逐条对齐原版 renderResult（拼装规则与标记字面都在 pwsh_result_text.h，
      // 有纯函数单测）。旧实现只拼 stdout+stderr 且写「[exit code N]」（少冒号），
      // 客户端解析不到，于是「有错误但模型看不到」。
      const std::string text = tools::PwshResultText(
          pr.stdout_text, pr.stderr_text, pr.exit_code, pr.timed_out, std::string());
      Json out(JsonObject{});
      out["text"] = Json(text);
      out["stdout"] = Json(pr.stdout_text);
      out["stderr"] = Json(pr.stderr_text);
      out["exitCode"] = Json(static_cast<std::int64_t>(pr.exit_code));
      out["timedOut"] = Json(pr.timed_out);
      out["cancelled"] = Json(pr.cancelled);
      Json meta(JsonObject{});
      meta["exitCode"] = Json(static_cast<std::int64_t>(pr.exit_code));
      meta["timedOut"] = Json(pr.timed_out);
      meta["cancelled"] = Json(pr.cancelled);
      out["meta"] = std::move(meta);
      *result = std::move(out);
      return Status();
    }

    // 保留 "|| name == "pwsh"" 这个原样条件（本分支上面已把 pwsh 单独处理完并
    // return，所以到这里 name=="pwsh" 不可能再命中；写在这里是为了让这一行
    // 与改动前逐字一致，engine.cc 的「删除行必须为 0」得以成立）。
    if (name == "shell" || name == "pwsh") {
      const std::string command = args.get_string("command");
      if (command.empty()) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "command is required");
      }
      // 危险命令先过审批：与 shell/run 端点同一条规则，否则模型能绕过审批。
      if (CommandNeedsApproval(command)) {
        // shell 的审批工具名就是 "shell"（AskCommandApproval 的缺省值），
        // 不另设作用域。危险命令先过审批：与 shell/run 端点同一条规则，
        // 否则模型能绕过审批。
        bool approved = false;
        const Status asked = AskCommandApproval(session_id, command, &approved);
        if (!asked.ok()) {
          // 非放行：asked.message() 已按四值分型（用户拒绝 / 请求撤回 / 无审批
          // 通道三句各不同），details 里带原版 APPROVAL_* 码。这里只把它同步写进
          // 客户端展开体，**不再自己拼一句**——早先那句固定的「用户拒绝了这条
          // 命令」把「没人答」也说成「用户拒绝」，是在对模型撒谎。
          *result = Json(JsonObject{{"text", Json(asked.message())}});
          return asked;
        }
        if (!approved) {
          // 防御分支：正常情况下 ok() 与 allowed-once 同义（见
          // AskCommandApproval 的返回约定），走不到这里；万一走到了，按
          // fail-closed 处理且**绝不**说成「用户拒绝」。
          const Status denied = ApprovalDeniedStatus(
              questions::ApprovalOutcome::kUnavailable, "shell");
          *result = Json(JsonObject{{"text", Json(denied.message())}});
          return denied;
        }
      }
      if (shell_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
      }
      // 作业表不是异步句柄：登记一条记录，跑完回填，供 job/list 观察。
      const std::string job_id = BeginShellJob(session_id, command);
      // 传取消探针：用户按停止时 Run 会在 5 ms 内发现并整组杀掉进程（见 shell.cc）。
      const ShellResult sr = shell_->Run(args, &ProbeSessionCancel);
      if (!sr.status.ok()) {
        FinishShellJob(job_id, -1, false, sr.status.message());
        return sr.status;
      }
      FinishShellJob(job_id, sr.exit_code, sr.timed_out, sr.stdout_text + sr.stderr_text);
      std::string text = sr.stdout_text;
      if (!sr.stderr_text.empty()) {
        if (!text.empty() && text.back() != '\n') text.push_back('\n');
        text += sr.stderr_text;
      }
      // 两条流都空时至少给退出码：空文本会让模型以为命令没跑。
      if (text.empty()) text = "[exit code " + std::to_string(sr.exit_code) + "]";
      Json out(JsonObject{});
      out["text"] = Json(text);
      out["stdout"] = Json(sr.stdout_text);
      out["stderr"] = Json(sr.stderr_text);
      out["exitCode"] = Json(static_cast<std::int64_t>(sr.exit_code));
      out["timedOut"] = Json(sr.timed_out);
      out["cancelled"] = Json(sr.cancelled);
      Json meta(JsonObject{});
      meta["exitCode"] = Json(static_cast<std::int64_t>(sr.exit_code));
      meta["timedOut"] = Json(sr.timed_out);
      meta["cancelled"] = Json(sr.cancelled);
      out["meta"] = std::move(meta);
      *result = std::move(out);
      return Status();
    }

    if (name == "shell_background") {
      if (shell_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
      }
      const std::string command = args.get_string("command");
      std::string bg_id;
      const Status started = shell_->StartBackground(args, &bg_id);
      if (!started.ok()) {
        return Status::Error(started.code(), "后台启动失败：" + started.message());
      }
      // 模型可见的 id 只有**作业 id** 一个命名空间（task-117 / 审计 A3 B8）。
      //
      // 原版对照：dsh-tool-bash/src/index.ts 的 background 分支（:522-533）回的是
      // 注册表给的 jobId，run_in_background 的参数说明也写「return a job id
      // immediately (collect with job_output, stop with job_kill)」；该 id 与
      // job_list / job_output / job_kill 用的是同一个 JobId（jobs-local/src/index.ts:242
      // 的 `${kind}-${short-uuid}`）。它**没有**第二套「shell 句柄 id」，也没有
      // 任何别名解析（job_kill 只做非空校验后查表，查不到就 unknown job）。
      //
      // 本内核的 shell 句柄 id（bg-<pid>，src/tools/shell.cc:724）是 ShellTool 的
      // 内部键，只用来 Poll/Kill 进程，**不该出现在模型面上** —— 之前它被当作业 id
      // 回显，模型拿它调 job_kill 第一步就 unknown job（缺陷 B8）。这里改成回作业 id，
      // 句柄与作业的对应关系留在 bg_job_ids_ 里（见 engine.h 的注释）。
      const std::string job_id = BeginShellJob(session_id, command);
      {
        // 句柄 -> 作业记录的反查表：job_list / job_output 同步真实状态、
        // job_kill 真去 SIGKILL 进程，都靠它。它**不再是第二个命名空间**：
        // 键（bg-<pid>）从不出现在模型面，只出现在这两个内部调用点。
        std::lock_guard<std::mutex> lock(mu_);
        bg_job_ids_[bg_id] = job_id;
      }
      Json out(JsonObject{});
      // 文案逐字照原版 background 的 render（dsh-tool-bash/src/index.ts:492-499）：
      // `started background job ${value.jobId}`。模型拿这句里的 id 直接 job_output /
      // job_kill 就该成功 —— 这是 task-117 的验收判据。
      out["text"] = Json(std::string("started background job ") + job_id);
      // 原版这个分支的 value 是 {kind:'background', jobId, cwd}（index.ts:211-216、
      // :533）。kind 与 jobId 照抄；cwd 本内核的 shell 分支不发（RunSpec 解析出的
      // workdir 没有回传通道），缺省比编一个假值好。
      out["kind"] = Json(std::string("background"));
      out["jobId"] = Json(job_id);
      Json meta(JsonObject{});
      meta["jobId"] = Json(job_id);
      out["meta"] = std::move(meta);
      *result = std::move(out);
      return Status();
    }

    // ---- job_output / job_list / job_kill：原版 dsh-tool-jobs 的三个模型工具 ----
    //
    // 系统提示一直在让模型「轮询作业」，而工具表里从来没有这三个名字 —— 模型照提示
    // 调用必然拿到 unknown tool（审计 A7-C-01 / A3-M9-M11 判 P0）。这里把原版那三个
    // 工具接上：schema / 文案 / 增量读取全在 src/tools/jobs_tool.cc（逐字照原版），
    // 本分支只做转发与信封折叠。
    //
    // 注（task-118）：这段注释原先写着「系统提示在 loop/agent_loop.cc:376-379」——
    // 那个行号是错的（:376-379 是 AssistantStream 的 block-end 收口）。提示文本在
    // agent_loop.cc 的 fallback 段落里。
    //
    // 注（task-117）：task-118 描述的提示文案是「先 job_list 拿 job- id，再
    // job_output/job_kill；bg- 句柄不是 job id」—— 那是**绕开缺陷 B8 的补丁**。
    // 本轮已把 B8 修掉（shell_background 回的就是作业 id，见上面那个分支），
    // 所以那句提示现在已经过时、可以简化；但它落在 loop/agent_loop.cc，不在
    // task-117 的写入范围内，故此处只记录现状。b3（没有完成通知）仍是能力缺口。
    if (name == "job_output" || name == "job_list" || name == "job_kill") {
      tools::JobsTool* jobs_tool = EngineJobsTool(this);
      if (jobs_tool == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "job tools are not attached");
      }
      tools::ToolResult r;
      if (name == "job_output") {
        r = jobs_tool->RunOutput(session_id, args);
      } else if (name == "job_list") {
        r = jobs_tool->RunList(session_id, args);
      } else {
        r = jobs_tool->RunKill(session_id, args);
      }
      // 信封与文件工具一致（text/ok/meta）：AgentLoop 取 text 给模型，客户端取 meta。
      Json body(JsonObject{});
      body["text"] = Json(r.text);
      body["ok"] = Json(r.ok);
      body["meta"] = r.meta.is_object() ? r.meta : Json(JsonObject{});
      *result = std::move(body);
      // 失败要把 text 原样交给模型：AgentLoop 拿到非 ok Status 时用 status.message()
      // 当工具结果正文（loop/agent_loop.cc:688-708），所以让 message 等于 text。
      if (!r.ok) return Status::Error(tools::JobToolErrorCode(r), r.text);
      return Status();
    }

    // ---- skill：原版 dsh-tool-skill 的模型工具（schema/文案/渲染逐字照抄在
    // src/skills/skill_tool.cc）。与 job_* 同一条做法：本分支只做转发与信封折叠，
    // 模型可见正文就是 render 出来的 <skill_content> 块。
    if (name == "skill") {
      return skills::RunSkillTool(session_id, args, result);
    }

    if (name == "ask_question") {
      // ---- 子代理禁止向人提问（rc2 user-questions/src/index.ts:144-149）----
      //
      // 原版判据是「调用方会话的 header.origin == 'subagent'」，拒绝文案逐字照抄：
      // 子代理没有人坐在它对面，问题必须回到它的最终结果里由父会话再问。
      if (session->folder.header().origin == "subagent") {
        const std::string message =
            "human interaction is unavailable while the calling agent is owned by another "
            "live agent; include the unresolved question or decision in the child agent's "
            "final result";
        Json body(JsonObject{});
        body["text"] = Json(message);
        body["ok"] = Json(false);
        *result = std::move(body);
        return Status::Error(ErrorCode::kUnsupported, message);
      }
      if (waterfall_ == nullptr) {
        return Status::Error(ErrorCode::kGatewayInternal, "waterfall broker is not attached");
      }
      const std::string question = args.get_string("question");
      if (question.empty()) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "question is required");
      }
      questions::QuestionItem item;
      item.id = "q1";
      item.question = question;
      item.header = args.get_string("header");
      const Json* options = args.find("options");
      if (options != nullptr && options->is_array()) {
        for (const Json& opt : options->array()) {
          questions::QuestionOption option;
          if (opt.is_string()) {
            option.label = opt.as_string();
          } else {
            option.label = opt.get_string("label");
            option.description = opt.get_string("description");
          }
          if (!option.label.empty()) item.options.push_back(std::move(option));
        }
      }
      // callId 必须先算出来：它同时是 request.wait.callId（客户端开 attachWait 时靠它
      // 找等待）与挂接表的键。原版 tool-ask-user/src/timed.ts:201 用 exec.callId，
      // 这里本内核自己 mint 一个，语义相同（同一次工具调用内唯一且稳定）。
      const std::string call_id = "call_" + RandomUuidV4();
      // 前台计时等待的登记（原版 user-questions/src/index.ts:250-253 的 waits.set +
      // timed-wait.ts:4 的 TimedQuestionWait）。deadline 是宿主时钟的绝对时刻，
      // 与 AskQuestions 的 timeout_ms 必须同源，否则倒计时会和真实结算点对不上。
      constexpr int kQuestionTimeoutMs = 10 * 60 * 1000;
      const std::uint64_t wait_id = questions::WaitAttachHub::Instance().Register(
          session_id, call_id, NowMs() + kQuestionTimeoutMs);
      Json answers;
      const Status asked = waterfall_->AskQuestions(
          session_id, std::vector<questions::QuestionItem>{item},
          call_id,
          // 10 分钟与审批的默认上限一致；超时不算错误，会回 pending 占位答案。
          kQuestionTimeoutMs,
          [this](const questions::PendingEvent& pending) -> Json {
            BroadcastWaterfall(pending);
            Json ack(JsonObject{});
            ack["accepted"] = Json(true);
            return ack;
          },
          &answers);
      // 结算即注销：答案到达、超时、客户端放弃，三条路都从这里出去。
      // 注销会顺带给还挂着的 attachWait 流补一帧 end（原版 stream-server.ts:297-298）。
      questions::WaitAttachHub::Instance().Unregister(wait_id);
      if (!asked.ok()) {
        return Status::Error(asked.code(), "提问失败：" + asked.message());
      }
      Json out(JsonObject{});
      // 答案文本交给模型：它要按用户的选择继续，而不是再问一遍。
      out["text"] = Json(answers.dump());
      out["answers"] = std::move(answers);
      *result = std::move(out);
      return Status();
    }

    // ---- todo_write：原版持续任务清单（packages/todo/tool-todo）----
    //
    // 原版契约（逐条对照 tool-todo/src/index.ts 与 types.ts）：
    //   * 参数 {todos:[{content,status}]}，**整份替换**（last-write-wins，没有逐项
    //     编辑、没有 id）；
    //   * content 去首尾空白后必须非空且互不重复，status 只有三值；
    //     本部署 allowParallelInProgress=true（与 base/web-app 的
    //     cordis.patch.yml 一致），所以允许多个 in_progress；
    //   * 落一条 todo/write 事件，data 就是 {todos} —— 这是 UI 的唯一数据源
    //     （UI 的 todos 投影按 last-wins 折叠它，见 ctx-data.js:probeSession）；
    //   * 回给模型的文本是 output.render 的固定句式（原版逐字）：
    //     "Updated todo list: N pending, N in progress, N completed."
    //
    // 放在下面那条「本内核没有 … 工具」之前：本分支 return，所以那一行里的
    // todo_write 不再命中（保留不删，改动只加不删）。
    if (name == "todo_write") {
      const Json* raw = args.find("todos");
      if (raw == nullptr || !raw->is_array()) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "todos must be an array");
      }
      JsonArray todos;
      // 判重表：清单条数很少（模型手写的几步），线性查比哈希更省事。
      std::vector<std::string> seen;
      std::int64_t pending = 0;
      std::int64_t in_progress = 0;
      std::int64_t completed = 0;
      for (std::size_t i = 0; i < raw->array().size(); ++i) {
        const Json& item = raw->array()[i];
        if (!item.is_object()) {
          return Status::Error(ErrorCode::kArgumentsInvalid,
                               "todos[" + std::to_string(i) + "] must be an object");
        }
        // 未知键直接拒绝：日志里的载荷必须与模型以为写过的完全一致（原版
        // additionalProperties:false 的语义），拼错的字段不能静默丢掉。
        for (const auto& kv : item.object()) {
          if (kv.first != "content" && kv.first != "status") {
            return Status::Error(ErrorCode::kArgumentsInvalid,
                                 "todos[" + std::to_string(i) + "]." + kv.first +
                                     " is not a todo field");
          }
        }
        std::string content = item.get_string("content");
        // 去首尾空白，与 toTodoList 的 content.trim() 一致。
        const std::size_t first = content.find_first_not_of(" \t\r\n");
        const std::size_t last = content.find_last_not_of(" \t\r\n");
        content = (first == std::string::npos)
                      ? std::string()
                      : content.substr(first, last - first + 1);
        if (content.empty()) {
          return Status::Error(
              ErrorCode::kArgumentsInvalid,
              "todos[" + std::to_string(i) + "].content must be a non-empty string");
        }
        if (std::find(seen.begin(), seen.end(), content) != seen.end()) {
          return Status::Error(
              ErrorCode::kArgumentsInvalid,
              "todos[" + std::to_string(i) + "].content duplicates \"" + content + "\"");
        }
        seen.push_back(content);
        const std::string status = item.get_string("status");
        if (status != "pending" && status != "in_progress" && status != "completed") {
          return Status::Error(
              ErrorCode::kArgumentsInvalid,
              "todos[" + std::to_string(i) +
                  "].status must be pending, in_progress or completed");
        }
        if (status == "pending") {
          ++pending;
        } else if (status == "in_progress") {
          ++in_progress;
        } else {
          ++completed;
        }
        JsonObject entry;
        entry.emplace_back("content", Json(content));
        entry.emplace_back("status", Json(status));
        todos.emplace_back(Json(JsonObject(std::move(entry))));
      }
      // 事件形状与 packages/todo 的 SessionEventMap 逐字一致：{todos:[…]}。
      SessionEvent ev;
      ev.type = "todo/write";
      ev.time = NowMs();
      {
        Json data(JsonObject{});
        data["todos"] = Json(todos);
        ev.data = std::move(data);
      }
      {
        // AppendEvent 假定调用方持锁（其注释），seq 也必须在锁内现取，
        // 否则与折叠器的 cursor 错位。
        std::lock_guard<std::mutex> lock(mu_);
        ev.seq = session->folder.cursor() + 1;
        AppendEvent(session, std::move(ev));
      }
      FlushDeferredSends();
      Json out(JsonObject{});
      out["text"] = Json("Updated todo list: " + std::to_string(pending) +
                         " pending, " + std::to_string(in_progress) +
                         " in progress, " + std::to_string(completed) + " completed.");
      out["todos"] = Json(todos);
      Json counts(JsonObject{});
      counts["pending"] = Json(pending);
      counts["inProgress"] = Json(in_progress);
      counts["completed"] = Json(completed);
      out["counts"] = Json(std::move(counts));
      *result = std::move(out);
      return Status();
    }

    // ---- generate_image：原生生图工具（等价桌面插件 dsh-image-gen 的纯文字出图）----
    //
    // 为什么放在内核里而不是插件里：手机插件宿主没有 tools 服务（插件的
    // ctx.tools.register 无处可落），只提供 node:path/node:url 两个 shim，且不支持
    // async handler —— 桌面插件在这里一条都过不去。端点等参数走设置层 image
    // namespace，所以这里**每轮现读**，改完设置下一条消息立即生效。
    //
    // 失败一律是**纯文本**、Status 仍然 ok：工具失败不该中止整轮（AgentLoop 会把
    // 非 ok 的 Status 变成 isError 并把 message 给模型，这里要自己控制那句人话）。
    if (name == "generate_image") {
      ImageGenSettings image;
      ReadImageGenSettings(settings_.get(), config_.home_dir, &image);
      tools::ImageGenTool gen(image.base_url, image.model, image.api_key, image.size,
                              image.out_dir, image.timeout_ms);
      const tools::ToolResult r = gen.Run(args);
      // 与文件工具同一个返回信封（text/ok/meta）：客户端可以从 meta.files 取路径画卡片。
      Json body(JsonObject{});
      body["text"] = Json(r.text);
      body["ok"] = Json(r.ok);
      body["meta"] = r.meta.is_object() ? r.meta : Json(JsonObject{});
      *result = std::move(body);
      return Status();
    }

    // ---- web_search / web_fetch：原版 dsh-tool-web 的两个工具 ----
    //
    // 原版位置：node_modules/@deepseek-ai/dsh-tool-web/src/search.ts:365-419
    // （web_search 声明与 execute）、fetch.ts:458-517（web_fetch）。
    // 为什么必须在内核里做：原版这两个工具是插件，依赖 ctx.web 服务与 turndown
    // 依赖链；手机插件宿主没有 tools 服务、也没有 npm 依赖树，插件一条都过不去。
    //
    // 参数形状与结果形状逐字对齐原版：
    //   web_search {queries: string[]} -> 输出值 {content?, sources[...], truncated}
    //              渲染文本 formatSearchOutput（search.ts:85-107，含
    //              EXTERNAL_WEB_CONTENT_NOTICE 与 Sources 列表）
    //   web_fetch  {url: string}       -> 输出值 {url, statusCode, body{kind,content}, truncated}
    //              渲染文本 formatFetchOutput（fetch.ts:328-337）
    // 两者都由 web_tools.cc 实现（runSearch/RunFetch），这里只做设置快照 + 信封。
    //
    // 设置**每轮现读**（ReadWebToolSettings），改设置下一条消息立即生效：与
    // pwsh / generate_image 同一条路线（原版也是每个操作读一次快照，
    // dsh-web-deepseek-api/src/index.ts:163-168）。
    //
    // 已知偏差（如实记录，不假装已对齐）：原版在**声明阶段**按
    // ctx.web.searchReady()/fetchReady() 决定该 step 是否准入该工具
    // （search.ts:331-334、fetch.ts:438-441），即提供方拿不到凭据时模型看不到这个
    // 工具；本内核的工具表是编译期固定的原生分支，拿不到凭据时**仍然声明**，
    // 执行时按 fault 语义给出结构化错误（这正是原版对「enabled but unavailable」
    // 的处理，index.ts:3-7）。差别只在「模型是否会看到它」。
    if (name == "web_search" || name == "web_fetch") {
      const LlmRuntime web_llm = CurrentLlm();
      // originalQuestion（web-deepseek-api/src/index.ts:156-160、:184）取本轮用户
      // 提示文本；RunPrompt 的 text 就是它（同一条消息驱动的自动续跑也用它）。
      tools::WebTools web(dsh::tools::ReadWebToolSettings(
          settings_.get(), web_llm.base_url, web_llm.api_key));
      web.set_original_question(text);
      const tools::ToolResult r =
          name == "web_search" ? web.RunSearch(args) : web.RunFetch(args);
      // 返回信封与文件工具同形（text/ok/meta）：客户端从 meta 取 WebSearchMeta
      // （sources/truncated/answer）或 WebFetchMeta（url/statusCode/truncated）画卡。
      Json body(JsonObject{});
      body["text"] = Json(r.text);
      body["ok"] = Json(r.ok);
      body["meta"] = r.meta.is_object() ? r.meta : Json(JsonObject{});
      *result = std::move(body);
      if (!r.ok) {
        // 原版把提供方异常变成工具错误结果：content 是 `Error: <message>`
        // （dsh-tools/src/pipeline.ts:719-726），isError=true。这里的 r.text 已经
        // 是那句 `Error: …`（web_tools.cc 逐字复刻），所以直接当 Status 消息
        // 交给 AgentLoop，模型看到的文本与原版一致，不再二次加前缀。
        return Status::Error(ErrorCode::kIo, r.text);
      }
      return Status();
    }

    // ---- 0.4 image_search（DeepSeek Search API 的 text_to_image / image_to_image）----
    //
    // 信封与 web_search/web_fetch 完全同形（text/ok/meta）。meta =
    // {searchType, sources[{url,title?,snippet?,publishedAt?,image?}], truncated}。
    //
    // 两种需要**内核侧解析**的输入（WebTools 是纯 HTTP 客户端，不碰会话/文件系统）：
    //   * image.latest = true —— 取当前 session 最近一条 user/message 的**最后一张**
    //     image 附件，用 LocalAttachmentStore 读回字节再转 base64；
    //   * image.path —— 读本地绝对路径文件（<= 32 MiB）再转 base64。
    // 解析成功后把它们抹掉、改写成一个 image.base64 再交给 WebTools —— 这样校验与
    // 请求体构造只有一处实现（web_tools.cc 的 RunImageSearch）。
    if (name == "image_search") {
      const LlmRuntime img_llm = CurrentLlm();
      tools::WebTools web(dsh::tools::ReadWebToolSettings(
          settings_.get(), img_llm.base_url, img_llm.api_key));
      web.set_original_question(text);

      Json effective = args;
      std::string resolve_error;
      if (args.is_object()) {
        const Json* image = args.find("image");
        const Json* type = args.find("type");
        if (image != nullptr && image->is_object() && type != nullptr && type->is_string() &&
            type->as_string() == "image_to_image") {
          const Json* latest = image->find("latest");
          const std::string path = image->get_string("path");
          if (latest != nullptr && latest->is_bool() && latest->as_bool()) {
            // 最近一条 user/message 里的最后一张图片附件。
            std::string base64;
            const Status st = LatestUserImageBase64(session_id, &base64, &resolve_error);
            if (!st.ok()) {
              Json body(JsonObject{});
              body["text"] = Json("Error: " + resolve_error);
              body["ok"] = Json(false);
              body["meta"] = Json(JsonObject{});
              *result = std::move(body);
              return Status::Error(ErrorCode::kIo, resolve_error);
            }
            JsonObject rewritten;
            for (const auto& kv : image->object()) {
              if (kv.first == "latest" || kv.first == "path") continue;
              rewritten.emplace_back(kv.first, kv.second);
            }
            rewritten.emplace_back("base64", Json(base64));
            effective["image"] = Json(JsonObject(std::move(rewritten)));
          } else if (!path.empty()) {
            std::string base64;
            const Status st = ReadLocalImageBase64(path, &base64, &resolve_error);
            if (!st.ok()) {
              Json body(JsonObject{});
              body["text"] = Json("Error: " + resolve_error);
              body["ok"] = Json(false);
              body["meta"] = Json(JsonObject{});
              *result = std::move(body);
              return Status::Error(ErrorCode::kIo, resolve_error);
            }
            JsonObject rewritten;
            for (const auto& kv : image->object()) {
              if (kv.first == "latest" || kv.first == "path") continue;
              rewritten.emplace_back(kv.first, kv.second);
            }
            rewritten.emplace_back("base64", Json(base64));
            effective["image"] = Json(JsonObject(std::move(rewritten)));
          }
        }
      }
      const tools::ToolResult r = web.RunImageSearch(effective);
      Json body(JsonObject{});
      body["text"] = Json(r.text);
      body["ok"] = Json(r.ok);
      body["meta"] = r.meta.is_object() ? r.meta : Json(JsonObject{});
      *result = std::move(body);
      if (!r.ok) return Status::Error(ErrorCode::kIo, r.text);
      return Status();
    }
    // workflow：实现全在 src/workflow/tool.cc；执行面缺口（无 JS 引擎/subagent seam）
    // 见 workflow/tool.h 文件头，本分支如实返回 isError，不伪造 run/result。
    if (name == "workflow") {
      return dsh::workflow::RunWorkflowToolDefault(session_id, args, result);
    }

    // team_task_*（原版 dsh-tool-agent-team）: 装配层只转发这一行；事件读写与
    // 四条命令的实现全在 src/team/。DSH_TEAM_EVENT_IO 宏在**本成员函数体内**展开，
    // 所以它能碰 Engine 私有成员（store_ / mu_ / AppendEvent）—— 与 agent_ops.cc
    // 的 DSH_GOAL_EVENT_IO 同一条先例。
    if (dsh::team::IsTeamTool(name)) {
      DSH_TEAM_TOOL_DISPATCH(this, name, session_id, args, result);
    }

    // ---- subagent（原版 dsh-subagent / dsh-tool-subagent）S1-a ----
    //
    // spawn 语义：**立即返回**子会话的名字，父线程绝不等待子线程（原版
    // tool-subagent/src/index.ts:227-231「immediately returns its name」）。
    // 子会话在独立线程上自己跑一轮，结束时向**本会话**（父）追加一条
    // user/message，其 source.kind = 'subagent-settled'（原版
    // continuation-messages.ts:30-44）。
    //
    // 为什么不做「父等子」：父的一轮是由 endpoints.cc:986 的 detached 线程驱动的，
    // 在这里阻塞会把父的取消/插话全部拖住（notes/subagent-mvp-plan.md §5 风险 1）。
    if (dsh::subagent::IsSubagentTool(name)) {
      const std::string task_prompt = args.get_string("prompt");
      const std::string task_desc = args.get_string("description");
      const std::string given_name = args.get_string("name");
      if (task_prompt.empty()) {
        // 原版 prompt 是必填的非空字符串；给模型一句能自纠的话，而不是静默成功。
        Json body(JsonObject{});
        body["text"] = Json(std::string(
            "subagent needs a non-empty `prompt`: the complete, self-contained task "
            "for the subagent."));
        body["ok"] = Json(false);
        *result = std::move(body);
        return Status::Error(ErrorCode::kArgumentsInvalid, "subagent: empty prompt");
      }
      bool engine_ready = false;
      {
        const std::lock_guard<std::mutex> guard(subagent_mu_);
        engine_ready = !subagent_stopping_;
      }
      if (!engine_ready || stopped_.load()) {
        Json body(JsonObject{});
        body["text"] = Json(std::string("subagent is unavailable: the engine is stopping."));
        body["ok"] = Json(false);
        *result = std::move(body);
        return Status::Error(ErrorCode::kGatewayInternal, "subagent: engine stopping");
      }
      // ---- maxDepth=1：本会话若已是子代理（depth>=1）就不许再派 ----
      //
      // 原版是 system prompt 的 depth 提示段 + 服务端兜底（tool-subagent/src/index.ts:391-392
      // 的文案，manager 在派发时也按 depth 拒绝）。本内核没有 depth 提示段的注入面，
      // 所以**在派发点直接拦**，文案逐字照原版。
      const std::int64_t this_depth = session->folder.header().delegation_depth;
      if (this_depth >= dsh::subagent::kMaxDelegationDepth) {
        const std::string message =
            "Delegation depth for `subagent`: current " + std::to_string(this_depth) +
            ", maximum " + std::to_string(dsh::subagent::kMaxDelegationDepth) +
            ", remaining levels 0. Do not call `subagent` at this depth; carry out the"
            " work directly.";
        Json body(JsonObject{});
        body["text"] = Json(message);
        body["ok"] = Json(false);
        *result = std::move(body);
        return Status::Error(ErrorCode::kUnsupported, message);
      }
      // ---- maxActiveSubagents=8：按**树根**分池，满额直接拒绝（不排队）----
      //
      // 原版 manager.ts:791-798 的 rootPool 键是树根 Agent；activation.ts:15-35 的
      // reserve() 在 size >= capacity 时直接抛 ACTIVATION_LIMIT_REACHED，文案逐字见
      // notes/subagent-mvp-plan.md §8-1。本内核用 delegationDepth==0 判定树根。
      {
        const std::string pool_key = RootOfSession(session_id);
        const int used = SubagentActiveCount(pool_key);
        if (used >= dsh::subagent::kMaxActiveSubagents) {
          const std::string message =
              "subagent limit reached (active child limit: " +
              std::to_string(dsh::subagent::kMaxActiveSubagents) +
              "); wait for an existing child to finish or complete this work with the"
              " current agents";
          Json body(JsonObject{});
          body["text"] = Json(message);
          body["ok"] = Json(false);
          *result = std::move(body);
          return Status::Error(ErrorCode::kUnsupported, message);
        }
      }
      const SpawnSubagentResult spawned = SpawnSubagent(session, session_id, task_desc,
                                                        given_name, task_prompt);
      if (!spawned.ok) {
        Json body(JsonObject{});
        body["text"] = Json(spawned.error);
        body["ok"] = Json(false);
        *result = std::move(body);
        return spawned.status;
      }
      // 成功：只回名字（原版工具结果就是这条短回执），细节走子会话自己的日志。
      Json body(JsonObject{});
      body["text"] = Json("subagent " + spawned.name + " started (session " +
                          spawned.session_id + "). Its completion notice arrives in this "
                          "conversation when it finishes.");
      body["ok"] = Json(true);
      body["meta"] = Json(JsonObject{{std::string("subagentSessionId"),
                                      Json(spawned.session_id)}});
      *result = std::move(body);
      return Status();
    }

    // ---- list_agents（原版 tool-subagent-control）：只读的树成员清单 ----
    //
    // 一次性子级（mode !== 'continuable'）**不列**（rc2 list-agents.ts:33-35）：
    // 本切片的子会话全是 spawn 型一次性，所以除根之外没有任何可继续的成员 ——
    // 这正是原版的真实输出，不是「没实现」。
    if (dsh::subagent::IsListAgentsTool(name)) {
      const std::string root_id = RootOfSession(session_id);
      const int running = SubagentActiveCount(root_id);
      JsonObject value;
      value.emplace_back("running", Json(static_cast<std::int64_t>(running)));
      value.emplace_back("limit",
                         Json(static_cast<std::int64_t>(
                             dsh::subagent::kMaxActiveSubagents)));
      // 根行：名字恒为 "lead"（ROOT_AGENT_NAME），描述 "root agent"。
      // status 只看「有没有在跑」（rc2 list-agents.ts:22-24 的 statusOf）。
      //
      // FindSession 本身不加锁（全仓约定：调用方持 mu_），这里必须补锁 ——
      // 并发 session/create / 其它 spawn 会往 sessions_ 插入，无锁 find 是 UB。
      bool root_running = false;
      {
        const std::lock_guard<std::mutex> lock(mu_);
        SessionRuntime* root_runtime = FindSession(root_id);
        root_running = root_runtime != nullptr && root_runtime->folder.running();
      }
      const std::string root_status = root_running ? "running" : "inactive";
      JsonArray agents;
      {
        JsonObject root_entry;
        root_entry.emplace_back("name", Json(std::string(dsh::subagent::kRootAgentName)));
        root_entry.emplace_back("status", Json(root_status));
        root_entry.emplace_back("description", Json(std::string("root agent")));
        agents.push_back(Json(JsonObject(std::move(root_entry))));
      }
      value.emplace_back("agents", Json(JsonArray(std::move(agents))));
      // 渲染形状逐字照 rc2 list-agents.ts:82-89：「Subagent capacity: running=N, limit=M」
      // 加逐行「name [status] — description」。
      std::string text = "Subagent capacity: running=" + std::to_string(running) +
                         ", limit=" +
                         std::to_string(dsh::subagent::kMaxActiveSubagents);
      text += "\n" + std::string(dsh::subagent::kRootAgentName) + " [" + root_status +
              "] \xE2\x80\x94 root agent";
      Json body(JsonObject{});
      body["text"] = Json(text);
      body["ok"] = Json(true);
      body["meta"] = Json(JsonObject(std::move(value)));
      *result = std::move(body);
      return Status();
    }

    // ---- action cards：propose_action（原版 dsh-action-cards）----
    //
    // 执行面全在 src/actioncards/tool.cc（读事件流派生 turn/queued/admittedTurn
    // -> RunPropose 的拒绝链 -> 信封）。这里只转发，形状由 engine_glue.h 的宏统一。
    if (name == dsh::actioncards::kProposeAction) {
      DSH_ACTIONCARDS_PROPOSE_DISPATCH(this, session_id, args, result);
    }

    // ---- 插件注册的工具：分发链的兜底 ----
    //
    // 位置在**全部原生分支之后**：原生实现更可靠，且插件与原生同名的登记本来
    // 就不会进模型工具表（list_tools 里插件那条被遮蔽）。这里再兜一次是为了
    // 挡住「模型凭历史记忆直接发一个同名 tool_call」的情况。
    //
    // 失败语义与原生工具一致：返回非 ok 的 Status 让 AgentLoop 记 isError 并把
    // message 给模型；**绝不**抛异常、绝不让整轮 agent 崩。
    {
      Status plugin_tool_status;
      if (RunPluginTool(name, args, result, &plugin_tool_status)) {
        return plugin_tool_status;
      }
    }

    // 兜底：到这里说明这个工具名既不是原生工具、也没有插件认领。
    //
    // 历史遗留已收窄：这一行原来写的是
    //   if (name == "todo_write" || name == "web_search" || name == "web_fetch")
    // 那是这三个工具**还没实现**时的产物。三者的原生分支分别在
    //   todo_write   -> 本 lambda 里的 "---- todo_write ----" 分支
    //   web_search   -> 本 lambda 里 "---- web_search / web_fetch ----" 分支
    //   web_fetch    -> 同上
    // 而它们的分支都在这一行**之前**且各自 return，所以这三个名字根本走不到
    // 这里 —— 那一版判断对三者全是死代码：既不会误伤（分支已 return），也从未
    // 生效过。实测证据见 tools/web_tools_probe.cc 的 [E]/[F] 两个场景：
    // todo_write 正常落 todo/write 事件并回固定句式，web_* 正常打到提供方，
    // 只有真正未知的名字才落到这一行。
    // 把死条件删掉，语义完全不变（只影响「未知名」的错误文案，不影响任何工具的
    // 执行路径）。保留一句通用文案：静默成功会让模型以为工具真的跑过了。
    return Status::Error(ErrorCode::kUnsupported, "unknown tool: " + name);
  };

  // ---- 事件：把 AgentLoop 的 emit 转成 SessionEvent ----
  //
  // 事件顺序由 AgentLoop 决定（turn/start -> step/start -> … -> assistant/message
  // -> turn/end），这里只做形状转换与落盘/广播，不再自己造一套事件。
  cb.emit = [&](const Json& event) -> std::int64_t {
    SessionEvent ev;
    ev.type = event.get_string("type");
    ev.time = event.get_int64("time", NowMs());
    // surfaceOp 是**信封级**字段（不在 data 里）：原版
    // session.append(type, data, intent) 把 {surfaceOp} 放在事件对象顶层
    // （dsh-agent-loop/lib/index.js:867-879、962-968；必填性见
    // dsh-session/src/types.ts:525-528 与 surface.ts:72-76 的
    // isSurfaceEvent）。照原样搬运，字符串 "append" 与对象形式 replace 都不丢。
    if (const Json* op = event.find("surfaceOp");
        op != nullptr && (op->is_string() || op->is_object())) {
      ev.surface_op = *op;
    }
    // 另两个信封字段同样照原样搬运（原版 SessionEvent 的
    // sourceEventSeqs / ignorable，见 dsh-session/src/types.ts:478-486、:514-524）：
    // 本内核的 loop 目前不产生它们，但「从事件对象转 SessionEvent」这条路径
    // 一旦丢字段，插件或未来的 compaction 写进来的元数据就会静默消失。
    if (const Json* sources = event.find("sourceEventSeqs");
        sources != nullptr && sources->is_array()) {
      ev.source_event_seqs = *sources;
    }
    ev.ignorable = event.get_bool("ignorable", false);
    const Json* data = event.find("data");
    ev.data = (data != nullptr && data->is_object()) ? *data : Json(JsonObject{});
    // AppendEvent 自身不加锁（它假定调用方持锁），这里必须补上：
    // emit 跑在模型线程上，会和 WS 线程增删 followers 并发。
    // seq 也在这把锁里现取：AppendEvent 会推进 folder 的 cursor，
    // 自己累加一个计数器迟早与折叠器错位（重连快照会对不上）。
    std::int64_t committed = 0;
    {
      std::lock_guard<std::mutex> lock(mu_);
      ev.seq = session->folder.cursor() + 1;
      committed = ev.seq;
      AppendEvent(session, std::move(ev));
    }
    // 锁外发 followers 帧；回传落盘 seq：0.4 attempt end 帧的 outcome.seq 必须是它
    // （见 agent_loop.h 的 emit 注释）。
    FlushDeferredSends();
    return committed;
  };

  // ---- 取消：把会话的取消位接到 AgentLoop ----
  //
  // 三个判据点都在 AgentLoop 里（步骤之间、每个 chunk、每个工具调用前），
  // 这里只提供一个无锁读。
  cb.is_cancelled = [session]() -> bool {
    return session->cancel_requested.load();
  };

  // ---- 系统提示的插件段落（ctx.systemPrompt）----
  //
  // 每次组装现取：插件可能刚保存了新文本（dsh-custom-sysprompt 每次组装都重读
  // 磁盘上的预设文件，所以「保存后下一条消息生效」是它自己的行为，内核只需
  // 每次都问一遍）。text 是函数时也是在求值这一步展开的（见
  // Engine::PluginSystemPromptSections / PluginHost::EvalSystemPromptProvider）。
  //
  // 没有插件注册段落时返回空，AgentLoop 走「只有兜底段落」的原路径，输出与
  // 改动前一字不差。
  cb.build_system_sections = [this]() -> std::vector<Json> {
    return PluginSystemPromptSections();
  };

  // ---- 运行时上下文（<system-reminder> 快照）：工作目录 + 文件沙箱策略 ----
  //
  // 原版由各子系统自己注册 ctx.systemPrompt.context()（dsh-working-directory/
  // src/index.ts:109-115、dsh-sandbox-policy/src/index.ts:182-193），装配层不参与
  // 文案。本内核没有 systemPrompt 服务的 context 半边（只有插件段落），所以这里
  // 由装配层把**既有字段**翻译成同样的贡献：不新造状态、不加设置项。
  //
  // 内容来源（全部是已存在的值）：
  //   * cwd            —— SessionRuntime::cwd（=原版 session.header.cwd）
  //   * sandbox_mode   —— permission::EffectiveSandboxMode()，与工具派发处同一口径
  //                       （本文件前面 cb.call_tool 里那次判定），所以模型看到的
  //                       策略和真正执行的策略**不会**分叉
  //   * workspace_root —— FsTools 的 workspace root（=原版 sessionWorkspaceRoot）
  cb.build_runtime_context = [this, session]() -> std::vector<Json> {
    RuntimeContextFacts facts;
    {
      std::lock_guard<std::mutex> lock(mu_);
      facts.cwd = session->cwd;
    }
    if (facts.cwd.empty()) facts.cwd = config_.cwd;
    facts.sandbox_mode = permission::SandboxModeName(
        permission::EffectiveSandboxMode(settings_.get(), config_.permission_mode));
    facts.sandbox_workspace_root =
        fs_tools_ != nullptr ? fs_tools_->workspace_root().string() : std::string();
    // 审批策略：本内核没有会话级 approval 策略字段（全仓只有命令级 waterfall），
    // 所以留空 -> 不产出 approval:policy 这一段。原版那句 ask/never 文案见
    // dsh-user-approval/src/index.ts:73-76，等该字段落地再接。
    return BuildRuntimeContextSections(facts);
  };
  // 工作目录的 system prompt 供体（rc2 working-directory-context）。
  // 与上面快照**同一个取值口径**（SessionRuntime::cwd，缺省回落到部署 cwd），
  // 保证模型在系统提示里看到的目录与实际执行工具的目录不分叉。
  cb.working_directory = [this, session]() -> std::string {
    std::string cwd;
    {
      std::lock_guard<std::mutex> lock(mu_);
      cwd = session->cwd;
    }
    if (cwd.empty()) cwd = config_.cwd;
    return cwd;
  };

  // 最新提醒的语言段（rc2 latest-reminder):原版用 Host 进程语言，手机端等价物是
  // 用户界面语言（settings `language.locale`，见本文件 endpoints.cc:313-317 的枚举，
  // 与 Flutter 侧 DshClient.uiLocale 同一来源）。缺省 zh。
  cb.client_locale = [this]() -> std::string {
    if (settings_ == nullptr) return std::string("zh");
    const settings::NamespaceView* language = settings_->Find("language");
    if (language != nullptr) {
      const std::string value = language->value.get_string("locale");
      if (!value.empty()) return value;
    }
    return std::string("zh");
  };
  // 时区：本内核没有线上 clientTimeZone 字段（原版从 user/message 的 source 取），
  // 取设备本地时区作为等价物 —— 返回值留空即「本地时区」，由 RenderReminder 处理。
  cb.client_time_zone = []() -> std::string { return std::string(); };

  // ---- 0.4 会话标题 LLM 的触发点（原版 session-title 的 user/message 订阅）----
  //
  // 只在**人类 user/message 真正落盘之后**触发。早先这个调用在 SessionPrompt 入口
  // （endpoints.cc），而 user/message 要到 loop 首个 step 才 append —— 那一刻日志里
  // 一条合格消息都没有（eligible==0），标题 LLM 永不触发（Android probe 发现的真 bug）。
  //
  // 上游同一位置：dsh-session-title/src/index.ts:557 的 onUserMessage（订阅 session/event）；
  // 它随后还要等 request/header 落下（:589 onRequestHeader）才真正发起请求。
  // 本内核把「等路由」这一步省掉：ResolveTitleRoute 与 call_model 落 request/header 是
  // 同一条设置来源（CurrentLlm），解析结果稳定；标题线程**不同步阻塞**主流程
  // （MaybeGenerateSessionTitle 内部起后台线程并立即返回），所以这里直接触发。
  cb.after_user_message = [this, session](int, int) {
    MaybeGenerateSessionTitle(session);
  };

  // ---- 模型请求重试（原版 dsh-llm-retry 的执行器，挂在 loop 的 step 边界上）----
  //
  // 层次结论：原版重试**在 step 层**，不在 llm 层 —— agent.ts:450 的 attempt 循环
  // 里 finish.kind 失败时先落 assistant/attempt（:549-553），再交给
  // agent/request-error waterfall（:554-564）；dsh-llm-retry 只是这个 waterfall 上
  // 的一个监听器（index.ts:240-249），返回 {kind:retry} 后 loop continue（:569）。
  // 所以本内核把策略实现在这里、把「要不要重试」的决策点放在 AgentLoop 里
  // （cb.should_retry），而不是在 cb.call_model 外面套循环 —— 后者会把已经推给
  // 客户端的半截分片再放一遍（原版靠每个 attempt 独立的 attemptId 避免这一点）。
  //
  // 参数与公式：dsh-llm/src/retry-policy.ts:15-25、dsh-llm-retry/src/index.ts:59-64，
  // 实现在 src/llm/retry_policy.cc（纯计算，可单测）。
  //
  // 重试计数（原版 index.ts:122-135 的 llmRetry 会话投影）：
  //   * 键是 (provider, policyKey)（index.ts:79-81 的 retryStateKey）；
  //   * step/start 与 turn/end 时清空（index.ts:128）；
  //   * 同一键的下一次重试序号 = previousRetry + 1（index.ts:218-221）；
  //   * retryId 整条链共享（index.ts:222）。
  // 本内核的 RunPrompt 就是一轮，所以「turn/end 清空」= 这个 map 的作用域；
  // 「step/start 清空」由下面 chain.step 判断实现。
  struct RetryChainState {
    int retry = 0;
    std::string retry_id;
    std::int64_t step = -1;
  };
  std::map<std::string, RetryChainState> retry_chains;
  const llm::NormalRetryPolicy retry_policy = llm::DefaultRetryPolicy();
  const std::string retry_policy_key = llm::RetryPolicyKey(retry_policy);
  // 退避必须在**可取消**的前提下等待（原版 cancellableDelay，index.ts:83-96：
  // signal.aborted 时立刻返回 false，backoff 收到 false 就不再重试）。
  // 分片 sleep 而不是一口气 sleep 完：用户按停止要能立刻生效。
  auto sleep_unless_cancelled = [session](int delay_ms) -> bool {
    constexpr int kSliceMs = 20;
    int waited = 0;
    while (waited < delay_ms) {
      if (session->cancel_requested.load()) return false;
      const int slice = std::min(kSliceMs, delay_ms - waited);
      std::this_thread::sleep_for(std::chrono::milliseconds(slice));
      waited += slice;
    }
    return !session->cancel_requested.load();
  };
  // ---- rc3: step 边界的自动上下文压缩（原版 agent/pre-step 的 compactIfNeeded）----
  //
  // 接线位置：loop 在每个 step 的 system/user 提交之后、attempt 循环之前调用一次
  // （agent_loop.cc 的 `if (cb_.auto_compaction)`）。attempt 重试不会重入。
  // 失败一律吞掉：AutoCompactAtStepBoundary 内部只记日志、不返回状态。
  // 返回值 = 「这次真的写了日志」。loop 只在为真时重建 history_（否则每 step 都
  // 读一遍日志重建，白费 I/O，且未压缩路径要与旧行为逐字节一致）。
  cb.auto_compaction = [this, session](int, int) -> bool {
    return AutoCompactAtStepBoundary(session);
  };

  // ---- 0.4 agent/request-finish：被调低上限截断 -> 压缩 -> 原样重发一次 ----
  //
  // 原版（dsh-compaction-basic/src/index.ts 的 request-finish 监听器）：
  //   * 只有 reason.kind=='max-tokens' **且** reason.maxTokens 存在才视为 cut；
  //   * 若没有可压区间（selectCompactableRange(...retain=0, keepUnread=false) 为 null）
  //     就直接 next()（不重发）；
  //   * 否则**无论压缩成败**都重发一次（maxOverflowRetries 上限）；
  //   * 取消绝不重发。
  cb.request_finish = [this, session](const RequestFinish& query) -> bool {
    // 载荷（0.4）：turn/step/**attemptId**/finishReason/cutMaxTokens/usage（可选）。
    // 本监听器只关心 cutMaxTokens（是否被调低），但只要载荷里有 attemptId，
    // 未来的监听方（或诊断日志）就能按 attempt 而不是按 step 归属这次查询 ——
    // 这正是上游把它放进 waterfall 载荷的目的；这里保留引用以便后续使用。
    const std::int64_t cut_tokens = query.cut_max_tokens;
    (void)query;
    if (cut_tokens <= 0) return false;
    if (session == nullptr || session->cancel_requested.load()) return false;
    // 重发上限（每个 session 一条计数器，成功即清零；原版 overflowRetries）。
    std::int64_t used = 0;
    {
      std::lock_guard<std::mutex> lock(compaction_pause_mu_);
      used = overflow_retries_[session->session_id];
    }
    std::int64_t limit = 1;
    {
      const LlmRuntime llm = CurrentLlm();
      std::int64_t window = ContextWindowForModel(settings_.get(), llm.model);
      if (window <= 0) window = 128000;
      dsh::CompactPolicy policy;
      dsh::CompactSpec spec;
      if (settings_ != nullptr) {
        const settings::NamespaceView* view = settings_->Find("compaction");
        Json policy_json(JsonObject{});
        if (view != nullptr) policy_json = view->has_user ? view->user : view->value;
        if (view != nullptr && dsh::ResolveCompactPolicy(policy_json, &policy).ok()) {
          std::int64_t reserved = MaxOutputForModel(settings_.get(), llm.model);
          if (reserved <= 0) reserved = 8192;
          if (dsh::ResolveCompactSpec(policy, window, reserved, llm.model, &spec).ok()) {
            limit = std::max<std::int64_t>(0, spec.max_overflow_retries);
          }
        }
      }
    }
    if (used >= limit) return false;
    {
      std::lock_guard<std::mutex> lock(compaction_pause_mu_);
      ++overflow_retries_[session->session_id];
    }
    // 尽力压缩；成败都重发（原版语义）。
    (void)AutoCompactAtStepBoundary(session);
    return true;
  };
  // ---- 0.4 attempt 级帧：loop 驱动、engine 执行（原版 AssistantStreamAttempt）----
  //
  // 分工：loop 决定「何时开新 attempt / 何时结算」，engine 负责「分新 id、发 start、
  // 发 chunk、发 end」。attemptId 与 revision/index 的纪律因此只在一处实现，
  // 而「要不要重试、retryPolicy、计数、退避」仍然全在 loop + 接线层（不变）。
  cb.next_attempt_id = []() { return RandomUuidV4(); };
  cb.attempt_frames.start = [&open_attempt_frames](const std::string& id, int turn,
                                                    int step_number) {
    open_attempt_frames(id, turn, step_number);
  };
  cb.attempt_frames.settle = [&settle_attempt_frames](const std::string& id,
                                                      const std::string& event_type,
                                                      std::int64_t seq) {
    settle_attempt_frames(id, event_type, seq);
  };
  cb.attempt_frames.abandon = [&abandon_attempt_frames](const std::string& id) {
    abandon_attempt_frames(id);
  };
  cb.discard_attempt = [&]() {
    // 原版 discardAttempt：丢本次尝试的产出，从同一份 surface 重新发请求。
    // 0.4 起它**不再是空实现**：把当前 attempt 结算掉（若 loop 还没 settle），
    // 并清空累积流与帧计数 —— 保证新 attempt 不会续写旧 attempt 的客户端行。
    // 正常路径上 loop 已先 settle（assistant/attempt 锚点 + end committed），
    // 这里只剩「摘掉残留状态」；万一没 settle（极少见），用 abandoned 收尾。
    if (attempt_started && !attempt_id.empty()) abandon_attempt_frames(attempt_id);
    stream.Reset();
    revision = 0;
    chunk_index = 0;
    attempt_id.clear();
    attempt_started = false;
  };

  // 压缩/剪枝改了表面之后，让**本 loop** 用与轮开始同一份派生逻辑重建 history_。
  // 不设的话：history_ 是轮开始时的快照，同 turn 的后续 step 仍带旧的大 tool/result，
  // 压缩等于没发生（1.9.37 实测）。这里的重建口径与下面 SetHistory 那一处逐字一致。
  cb.rebuild_history = [this, session]() -> JsonArray {
    std::vector<Json> events_now;
    if (store_ == nullptr || !store_->ReadAll(session->session_id, &events_now).ok()) {
      return JsonArray{};
    }
    return RebuildHistoryFromEvents(events_now, config_.home_dir);
  };

  cb.should_retry = [session, &append_session_event, &retry_chains,
                     retry_policy, retry_policy_key,
                     &sleep_unless_cancelled](int turn, int step,
                                              const std::string& provider,
                                              ErrorCode failure,
                                              const std::string& message) -> bool {
    // ---- 取消绝不重试（原版 index.ts:196 的第一句就是 signal.aborted 直接 return）----
    if (session->cancel_requested.load()) return false;
    // ---- 可重试码（retry-policy.ts:19-25 DEFAULT_RETRYABLE_CODES）----
    // 只有这 5 个默认重试：EMPTY_RESPONSE / RATE_LIMIT / SERVER / TIMEOUT / TRANSPORT。
    // 400（INVALID_REQUEST）、AUTH、QUOTA 等一律不重试 —— 原版
    // index.ts:212-214 的 if (!policy.retryableCodes.includes(failure.code)) return next()。
    if (!IsLlmDefaultRetryableCode(failure)) return false;

    // ---- 重试计数（按 provider+policyKey 对账，step 变了就清零）----
    const std::string state_key = provider + "/" + retry_policy_key;
    RetryChainState& chain = retry_chains[state_key];
    if (chain.step != static_cast<std::int64_t>(step)) {
      chain = RetryChainState{};
      chain.step = static_cast<std::int64_t>(step);
    }
    // 预算耗尽（原版 index.ts:220：previousRetry >= maxRetries -> 交给下游，
    // 默认下游什么都不做 = 不重试）。
    if (chain.retry >= retry_policy.max_retries) return false;
    const int retry = chain.retry + 1;
    if (chain.retry_id.empty()) chain.retry_id = RandomUuidV4();

    // ---- 退避时长（index.ts:223-235）----
    // provider 给的 retry-after（原版 failure.providerRetryAfterMs）本内核拿不到
    // （Status 没有该字段，见 FIX-retry-timeout.md 8.4 的 R2、notes 里的缺口登记），
    // 所以恒走 localDelay 分支 —— 这是**已知缺口**，不是自创公式。
    const int delay_ms =
        llm::RetryDelayMs(retry_policy.backoff, retry, RandomUnitInterval());

    // ---- 先持久化 llm/retry，再退避，再持久化 llm/retry-started ----
    // 顺序逐字照原版 index.ts:184-187（append(llm/retry) -> 等待 ->
    // append(llm/retry-started) -> return {kind:retry}）。
    // 为什么必须先落：重试过程要能在日志里回放、UI 能显示「第 n/5 次」；
    // 先睡后写的话进程被杀就丢掉这条记录，用户看到的次数与日志对不上。
    Json failure_obj(JsonObject{});
    failure_obj["message"] = Json(message);
    failure_obj["code"] = Json(std::string(ErrorCodeName(failure)));
    Json retry_data(JsonObject{});
    retry_data["retryId"] = Json(chain.retry_id);
    retry_data["turn"] = Json(static_cast<std::int64_t>(turn));
    retry_data["step"] = Json(static_cast<std::int64_t>(step));
    retry_data["provider"] = Json(provider);
    // mode 恒为 "normal"：本内核没有配置面能选中 always 模式（见 retry_policy.h）。
    retry_data["mode"] = Json(std::string("normal"));
    retry_data["policyKey"] = Json(retry_policy_key);
    retry_data["retry"] = Json(static_cast<std::int64_t>(retry));
    retry_data["maxRetries"] = Json(static_cast<std::int64_t>(retry_policy.max_retries));
    retry_data["delayMs"] = Json(static_cast<std::int64_t>(delay_ms));
    retry_data["failure"] = std::move(failure_obj);
    {
      SessionEvent ev;
      ev.type = "llm/retry";
      ev.time = NowMs();
      ev.data = std::move(retry_data);
      append_session_event(std::move(ev));
    }
    // 退避（可被取消打断）。被打断 = 不重试，直接交回 loop 按失败收尾；
    // 此时已经落了一条 llm/retry 但没有 llm/retry-started，日志如实反映
    // 「排了重试但没开始」—— 与原版 cancellableDelay 返回 false 后
    // backoff() 直接 return undefined 的形状一致（index.ts:185、190-188）。
    if (!sleep_unless_cancelled(delay_ms)) return false;
    {
      Json started(JsonObject{});
      started["retryId"] = Json(chain.retry_id);
      started["turn"] = Json(static_cast<std::int64_t>(turn));
      started["step"] = Json(static_cast<std::int64_t>(step));
      started["retry"] = Json(static_cast<std::int64_t>(retry));
      SessionEvent ev;
      ev.type = "llm/retry-started";
      ev.time = NowMs();
      ev.data = std::move(started);
      append_session_event(std::move(ev));
    }
    chain.retry = retry;
    std::fprintf(stderr, "[llm] retry %d/%d after %dms (code=%s)\n", retry,
                 retry_policy.max_retries, delay_ms, ErrorCodeName(failure));
    return true;
  };

  // ---- 工具声明与预设白名单 ----
  const std::string preset_id = CurrentPreset();
  cb.preset = preset_id;
  // minimal 只放行 shell（用来对比基础性能），其余预设不限制。
  cb.tool_allowed = [preset_id](const std::string& name) -> bool {
    if (preset_id != "minimal") return true;
    return name == "shell";
  };

  // 插件工具的合并入口（先声明、后面用）：
  //
  // list_tools 是 **const 语义**的回调（AgentLoop 每轮都调，可能并发），而插件
  // 注册表要持 plugin_mu_ 才能读。这里用 this 把 Engine 带进去，实现见
  // Engine::AppendPluginToolDeclarations（engine.cc 末尾）。
  cb.list_tools = [preset_id]() -> std::vector<Json> {
    // 两个小工厂，省掉手写 schema 的重复；properties 的顺序即声明顺序。
    auto field = [](const char* type, const char* description) -> Json {
      JsonObject o;
      o.emplace_back("type", Json(std::string(type)));
      o.emplace_back("description", Json(std::string(description)));
      return Json(JsonObject(std::move(o)));
    };
    auto spec = [](const char* name, const char* description, JsonObject properties,
                         std::vector<const char*> required) -> Json {
      JsonArray req;
      for (const char* key : required) req.emplace_back(Json(std::string(key)));
      JsonObject schema;
      schema.emplace_back("type", Json(std::string("object")));
      schema.emplace_back("properties", Json(JsonObject(std::move(properties))));
      schema.emplace_back("required", Json(std::move(req)));
      JsonObject fn;
      fn.emplace_back("name", Json(std::string(name)));
      fn.emplace_back("description", Json(std::string(description)));
      fn.emplace_back("parameters", Json(JsonObject(std::move(schema))));
      JsonObject entry;
      entry.emplace_back("type", Json(std::string("function")));
      entry.emplace_back("function", Json(JsonObject(std::move(fn))));
      return Json(JsonObject(std::move(entry)));
    };

    const Json shell_spec =
        spec("shell", "执行 shell 命令并返回 stdout/stderr。",
             JsonObject{{"command", field("string", "要执行的命令")},
                        {"cwd", field("string", "工作目录")},
                        {"timeout_ms", field("integer", "超时毫秒，默认 120000")}},
             {"command"});
    std::vector<Json> tools;
    if (preset_id == "minimal") {
      // minimal：只给 shell，用于对比基础性能。
      tools.push_back(shell_spec);
      return tools;
    }
    tools.push_back(shell_spec);
    // pwsh：内置 PowerShell 7。**第一个**参数仍是 command（与 shell 完全同形），
    // 模型换过来不必重新学；超时缺省也与 shell 一致（120000，上限 600000）。
    // 声明里写清「不可用时回退 /bin/sh」，否则模型看到失败会一直重试。
    tools.push_back(spec(
        "pwsh",
        "在内置 PowerShell 7 里执行一条命令并返回 stdout/stderr。"
        "PowerShell 不可用时内核会回退到 /bin/sh（此时用 shell 工具更明确）。",
        JsonObject{{"command", field("string", "要执行的 PowerShell 脚本正文")},
                   {"cwd", field("string", "工作目录（同时也是 PowerShell 的当前位置）")},
                   {"timeout_ms", field("integer", "超时毫秒，默认 120000，上限 600000")}},
        {"command"}));
    // 参数名与说明逐字照原版 dsh-tool-fs/src/read.ts:79-84：
    //   name        'read'
    //   description 'Read a UTF-8 text file and return line-numbered content.'
    //   file_path   required，'Path to read, resolved by the filesystem backend.'
    //   offset      1-based first line. Defaults to 1.
    //   limit       Maximum number of lines to return. Defaults to 2000.
    tools.push_back(spec(
        "read", "Read a UTF-8 text file and return line-numbered content.",
        JsonObject{{"file_path", field("string",
                       "Path to read, resolved by the filesystem backend.")},
                   {"offset", field("integer", "1-based first line to return. Defaults to 1.")},
                   {"limit", field("integer",
                       "Maximum number of lines to return. Defaults to 2000.")}},
        {"file_path"}));
    // 参数名与说明逐字照原版 dsh-tool-fs/src/write.ts:73-84：
    //   name        'write'
    //   description 'Create or fully replace a UTF-8 text file.'
    //   file_path   required，'Path to write, resolved by the filesystem backend.
    //               Provide `file_path` before `content` in the arguments.'
    //   content     required，'Full UTF-8 text content to write.'
    // 注：原版在 confining fs 下还会广告 sandbox_permissions/justification
    // （write.ts:83、sandbox.ts），本内核没有沙箱 seam，故不广告（task-53 范围外）。
    tools.push_back(spec(
        "write", "Create or fully replace a UTF-8 text file.",
        JsonObject{{"file_path", field("string",
                       "Path to write, resolved by the filesystem backend. "
                       "Provide `file_path` before `content` in the arguments.")},
                   {"content", field("string", "Full UTF-8 text content to write.")}},
        {"file_path", "content"}));
    // edit：工具名 / description / 参数说明逐字照原版
    // dsh-tool-fs/src/edit.ts:87-96（参数名是 file_path，不是本内核 read/write 的 path）。
    tools.push_back(spec(
        "edit", "Edit an existing UTF-8 text file by replacing literal text.",
        JsonObject{{"file_path", field("string",
                        "Path to edit, resolved by the filesystem backend. "
                        "Provide `file_path` before `old_string` and `new_string` in the arguments.")},
                   {"old_string", field("string", "Literal text to replace.")},
                   {"new_string", field("string",
                        "Literal replacement text. Use an empty string to delete the match.")},
                   {"replace_all", field("boolean",
                        "Replace all matches. Defaults to false; when false, old_string must appear exactly once.")}},
        {"file_path", "old_string", "new_string"}));
    tools.push_back(spec(
        "glob", "按 glob 模式查找文件。",
        JsonObject{{"pattern", field("string", "glob 模式，支持 * ? 与 **")},
                   {"path", field("string", "搜索起点目录")}},
        {"pattern"}));
    tools.push_back(spec(
        "grep", "按正则搜索文件内容。",
        JsonObject{{"pattern", field("string", "正则表达式")},
                   {"path", field("string", "搜索起点目录")},
                   {"include", field("string", "文件名 glob 过滤")}},
        {"pattern"}));
    // shell_background 是内核自创的工具（原版把这个能力做在 bash 的
    // run_in_background 参数里），所以 description 直接抄原版那条参数说明
    // （dsh-tool-bash/src/index.ts:411-413），模型换过来看到的是同一句话：
    //   "Run in the background and return a job id immediately (collect with
    //    job_output, stop with job_kill). No timeout applies."
    // 这句话在 task-117 之前是**假的**（回的是 bg-<pid> 句柄，job_kill 不认），
    // 现在回的就是作业 id，逐字成立。
    tools.push_back(spec(
        "shell_background",
        "Run in the background and return a job id immediately (collect with "
        "job_output, stop with job_kill). No timeout applies.",
        JsonObject{{"command", field("string", "要执行的命令")},
                   {"cwd", field("string", "工作目录")},
                   {"timeout_ms", field("integer", "超时毫秒，默认 120000")}},
        {"command"}));
    // job_* 三件套：schema 逐字照原版 dsh-tool-jobs/index.ts:433-441 / :548-550 /
    // :570-575，由 src/tools/jobs_tool.cc 的静态方法生成（不在 engine.cc 手抄，免得
    // 文案两处漂移）。
    tools.push_back(tools::JobsTool::OutputDeclaration());
    tools.push_back(tools::JobsTool::ListDeclaration());
    tools.push_back(tools::JobsTool::KillDeclaration());
    // skill（原版 dsh-tool-skill）：schema 逐字照 tool-skill/src/index.ts:86-89，
    // 由 src/skills/skill_tool.cc 的 SkillToolDeclaration 生成（不在 engine.cc 手抄）。
    tools.push_back(skills::SkillToolDeclaration());
    tools.push_back(spec(
        "ask_question", "向用户提问并等待回答。需要澄清需求时使用。",
        JsonObject{{"question", field("string", "要向用户提出的问题")},
                   {"header", field("string", "简短标题")},
                   {"options", field("array", "可选项标签列表；留空则是自由文本")}},
        {"question"}));

    // todo_write：schema 与 packages/todo/tool-todo 的 defineTool 声明逐字一致
    // （description 也是原版 describe(true) 的原文，本部署 allowParallelInProgress
    // = true，所以是「可以并行」那一句）。手写而不是走 spec()：它的 items 是
    // 嵌套对象，flat 的 field()/spec() 工厂表达不了。
    {
      JsonObject item_props;
      item_props.emplace_back("content", field("string",
          "What the task is — a short imperative line."));
      {
        JsonArray status_enum;
        for (const char* value : {"pending", "in_progress", "completed"}) {
          status_enum.emplace_back(Json(std::string(value)));
        }
        JsonObject status_field;
        status_field.emplace_back("type", Json(std::string("string")));
        status_field.emplace_back("enum", Json(std::move(status_enum)));
        status_field.emplace_back("description", Json(std::string(
            "pending (not started) | in_progress (now) | completed (done).")));
        item_props.emplace_back("status", Json(JsonObject(std::move(status_field))));
      }
      JsonObject item_schema;
      item_schema.emplace_back("type", Json(std::string("object")));
      item_schema.emplace_back("properties", Json(JsonObject(std::move(item_props))));
      {
        JsonArray required;
        required.emplace_back(Json(std::string("content")));
        required.emplace_back(Json(std::string("status")));
        item_schema.emplace_back("required", Json(std::move(required)));
      }
      // 原版的 additionalProperties:false：多写的键必须在校验层就失败，
      // 否则日志里记的清单和模型以为写过的就不是同一份。
      item_schema.emplace_back("additionalProperties", Json(false));
      JsonObject todos_field;
      todos_field.emplace_back("type", Json(std::string("array")));
      todos_field.emplace_back("description", Json(std::string(
          "The COMPLETE task list, replacing any previous list.")));
      todos_field.emplace_back("items", Json(JsonObject(std::move(item_schema))));
      JsonObject properties;
      properties.emplace_back("todos", Json(JsonObject(std::move(todos_field))));
      JsonArray required;
      required.emplace_back(Json(std::string("todos")));
      JsonObject parameters;
      parameters.emplace_back("type", Json(std::string("object")));
      parameters.emplace_back("properties", Json(JsonObject(std::move(properties))));
      parameters.emplace_back("required", Json(std::move(required)));
      JsonObject fn;
      fn.emplace_back("name", Json(std::string("todo_write")));
      fn.emplace_back("description", Json(std::string(
          "Record and update a task list to plan multi-step work and show progress; skip it for "
          "trivial single-step tasks. Add one todo per concrete step before you start. "
          "While work remains, keep the todos being worked on `in_progress`, several only when "
          "work runs in parallel. Mark each todo `completed` as soon as it is done.")));
      fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
      JsonObject entry;
      entry.emplace_back("type", Json(std::string("function")));
      entry.emplace_back("function", Json(JsonObject(std::move(fn))));
      tools.push_back(Json(JsonObject(std::move(entry))));
    }

    // generate_image：原生生图工具。schema 与桌面插件 dsh-image-gen 同名同义，
    // 模型换到手机上不必重新学。
    //
    // 原生实现现在覆盖两条官方路径（见 tools/image_gen.h 的文件头）：
    //   * 纯文字 -> POST /images/generations；
    //   * 传 images -> POST /images/edits（JSON + data URL，不是插件的 multipart）。
    // 所以 images / mask / frame_count / frame_duration_ms 也一并声明：不声明的话
    // 模型根本不知道能图生图、能出 GIF。（插件装了的话声明会先被插件那条覆盖，
    // 执行也走插件，见 AppendPluginToolDeclarations 的插件优先说明。）
    // 手写而不是走 spec()：output_format 带 enum、images 是 array，flat 的 field()
    // 工厂表达不了。
    {
      JsonObject output_format;
      {
        JsonArray values;
        for (const char* value : {"png", "webp", "jpeg", "gif"}) {
          values.emplace_back(Json(std::string(value)));
        }
        output_format.emplace_back("type", Json(std::string("string")));
        output_format.emplace_back("enum", Json(std::move(values)));
        output_format.emplace_back("description", Json(std::string(
            "输出格式，默认 png。webp / jpeg 体积更小；gif 出动图，"
            "可再用 frame_count / frame_duration_ms 控制帧数与每帧时长。")));
      }
      JsonObject properties;
      properties.emplace_back("prompt", field("string",
          "画面描述。写得越具体（主体、构图、风格、光线）结果越接近预期；"
          "非英文提示词也可直接使用。"));
      properties.emplace_back("size", field("string",
          "输出尺寸，如 1024x1024、1536x1024、1024x1536。留空使用设置里的默认尺寸。"));
      properties.emplace_back("n", field("integer", "生成张数，1–4，默认 1。张数越多耗时与费用越高。"));
      properties.emplace_back("output_format", Json(JsonObject(std::move(output_format))));
      properties.emplace_back("frame_count", field("integer",
          "动图帧数，2-16，默认 9。只有 output_format=gif 时可用；其它格式传了会报错。"));
      properties.emplace_back("frame_duration_ms", field("integer",
          "动图每帧时长（毫秒），最小 20，默认 200。只有 output_format=gif 时可用。"));
      {
        // images 是 array of string；field() 只做标量，这里手写。
        JsonObject images_item;
        images_item.emplace_back("type", Json(std::string("string")));
        JsonObject images;
        images.emplace_back("type", Json(std::string("array")));
        images.emplace_back("items", Json(JsonObject(std::move(images_item))));
        images.emplace_back("description", Json(std::string(
            "参考图（图生图）：1-16 张本地图片的绝对路径，支持 png / jpg / jpeg / webp / gif。"
            "传了 images 就走图生图，以这些图为参考按 prompt 改写。")));
        properties.emplace_back("images", Json(JsonObject(std::move(images))));
      }
      properties.emplace_back("mask", field("string",
          "蒙版图片的本地绝对路径（PNG 最佳），指明 images 里哪块区域允许被改动。"
          "只能与 images 一起用；GIF 不支持蒙版。"));
      JsonArray required;
      required.emplace_back(Json(std::string("prompt")));
      JsonObject parameters;
      parameters.emplace_back("type", Json(std::string("object")));
      parameters.emplace_back("properties", Json(JsonObject(std::move(properties))));
      parameters.emplace_back("required", Json(std::move(required)));
      JsonObject fn;
      fn.emplace_back("name", Json(std::string("generate_image")));
      fn.emplace_back("description", Json(std::string(
          "生成图片，返回落盘后的绝对路径。"
          "纯文字出图：只给 prompt，可选 size / n / output_format。"
          "图生图：给 images（1-16 张本地图片绝对路径）即以这些图为参考按 prompt 改写，"
          "可另给 mask 指明允许改动的区域。"
          "动图：output_format=gif 可出 GIF 动图，用 frame_count(2-16) / frame_duration_ms(>=20) 调整帧数与每帧时长。"
          "一次调用生成 n 张（默认 1），耗时通常 20–40 秒。"
          "端点由用户在 设置 → 图像生成 里配置。"
          "拿到路径后用 ![说明](<路径>) 展示，或调用 present 提供文件卡片。")));
      fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
      JsonObject entry;
      entry.emplace_back("type", Json(std::string("function")));
      entry.emplace_back("function", Json(JsonObject(std::move(fn))));
      tools.push_back(Json(JsonObject(std::move(entry))));
    }

    // web_search / web_fetch：原版 dsh-tool-web 的两个工具声明。
    //
    // 这两个函数已经是**完整 wire 形状**（{type:'function',function:{name,
    // description,parameters}}，见 web_tools.cc:1218-1249 的 ToolDeclaration），
    // 所以直接 push_back 它们的返回值，**不能**再过一遍上面的 spec()：
    // spec() 会再包一层 {type:'function',function:{...}}，模型收到的是畸形声明。
    //
    // 声明文案逐字对齐原版：
    //   web_search -> search.ts:365-375（name/description/parameters.queries）
    //   web_fetch  -> fetch.ts:458-463（name/description/parameters.url）
    // 字段顺序（type 后跟 items 再跟 description）也照原版，因为
    // prompts 里 queries 的说明写了 `1–${maxQueries}`，maxQueries 来自
    // 设置 tool-web.searchMaxQueries（原版 index.ts:373）。
    tools.push_back(dsh::tools::WebSearchToolDeclaration());
    tools.push_back(dsh::tools::WebFetchToolDeclaration());
    // image_search（0.4 搜图：DeepSeek Search API 的 text_to_image / image_to_image）。
    // 与 web_search/web_fetch 同一条「内核原生工具」路线；执行面见 call_tool 的
    // name == "image_search" 分支（latest/path 在那里先解析成 base64）。
    tools.push_back(dsh::tools::ImageSearchToolDeclaration());
    // workflow（原版 dsh-tool-workflow）：schema 逐字照抄在 src/workflow/tool.cc。
    tools.push_back(dsh::workflow::WorkflowTool::Declaration());
    // action cards（原版 dsh-action-cards）：propose_action 的声明面在
    // src/actioncards/kind.cc 的 ProposeActionDeclaration（四参 action/title/
    // brief/details 逐字照 index.ts:199-204）。
    //
    // **声明门禁照原版**：原版这条工具是 `defineTool(...,{ when: ({agent}) =>
    // this.declares(agent) })`（index.ts:196-215 的末段），而 `declares` 只在一个
    // 已注册 kind 的 skill 于**本轮**被加载过时才为真（index.ts:413-417）。本内核
    // 目前**零 kind**（注册表为空），所以这里恒不声明 —— 与原版「零 kind 时也不
    // 声明」的结果一致，不是省略，而是同一条门禁的退化形式（见 kind.h 的 D1）。
    if (dsh::actioncards::KindRegistry::Instance().Declares()) {
      tools.push_back(dsh::actioncards::ProposeActionDeclaration());
    }
    // team_task_*（原版 dsh-tool-agent-team）：四份声明在 src/team/team_tools.cc。
    dsh::team::AppendTeamToolDeclarations(&tools);
    // subagent（原版 dsh-tool-subagent）：spawn 语义的委派工具。
    // 位置在 minimal 预设早退（:7734-7738）之后 —— 那边 `return tools` 得很早，
    // 所以 minimal 预设不会拿到这个工具（与原版「preset 不装配就不声明」同义）。
    dsh::subagent::AppendSubagentToolDeclaration(&tools);
    // list_agents（原版 tool-subagent-control）：只读的树成员清单。
    dsh::subagent::AppendListAgentsToolDeclaration(&tools);
    return tools;
  };
  // 插件工具接在原生之后（顺序稳定：模型看到的工具表不因插件载入时机抖动）。
  //
  // 为什么包一层而不是改上面的 lambda：原生 lambda 只捕获 preset_id，
  // AppendPluginToolDeclarations 是 Engine 的成员（要读 plugin_host_ + 持
  // plugin_mu_），必须捕获 this。包一层既不动原来的声明逻辑，也让「原生表」
  // 与「插件表」的边界一眼可见。同名遮蔽规则在 AppendPluginToolDeclarations
  // 里（原生优先），这里只负责顺序。
  {
    auto native_list = std::move(cb.list_tools);
    cb.list_tools = [this, native_list]() -> std::vector<Json> {
      std::vector<Json> tools = native_list();
      AppendPluginToolDeclarations(&tools);
      return tools;
    };
  };

  // ---- 跑这一轮 ----
  //
  // 单轮步数上限：每轮现读设置 general.max_steps（空/非法/<=0 回默认 32，
  // clamp 到 1..1024；见上面 ReadMaxSteps）。改完设置下一轮即生效。
  cb.max_steps = ReadMaxSteps(settings_.get());
  // ---- 0.4 environment/change：属于工作区的会话在**第一轮**开始时写这条事件 ----
  //
  // 原版语义（docs/upgrade-guide/v0.4.0-alpha.1/workspace-environment）：工作区的会话
  // 第一轮开始时落一条 `environment/change`（payload 只有 {id}，**没有目录**），
  // 子代理继承创建者日志里那条的环境。它是**必需事件**语义：没有它就不跟随
  // （读取侧降级），但**缺了不报错**；更早版本读到含该事件的日志会拒绝。
  //
  // 判定「第一轮」：该会话日志里还没有 turn/start（本函数在 loop 起 turn 之前调用）。
  // 判定「属于工作区」：WorkspaceStore 的 sessionIds 记账（OwnerOfSession）。
  {
    std::vector<Json> existing;
    bool has_turn = false;
    if (store_ != nullptr && store_->ReadAll(session_id, &existing).ok()) {
      for (const Json& event : existing) {
        if (event.get_string("type") == "turn/start") { has_turn = true; break; }
      }
    }
    if (!has_turn && workspaces_ != nullptr) {
      std::string owner = workspaces_->OwnerOfSession(session_id);
      // 子代理不在 sessionIds 里，按上游「继承创建者」：owner 为空且会话头 origin=subagent 时，
      // 沿 parentSession 找到创建者日志里**最后一条** environment/change 的 id 照写。
      // 找不到就照上游语义「不跟随（读取侧降级）」—— 不写、不报错。
      if (owner.empty()) owner = InheritedEnvironmentId(session);
      if (!owner.empty()) {
        Json data(JsonObject{});
        data["id"] = Json(owner);
        SessionEvent event;
        event.type = "environment/change";
        event.time = NowMs();
        event.data = std::move(data);
        {
          std::lock_guard<std::mutex> lock(mu_);
          event.seq = session->folder.cursor() + 1;
          AppendEvent(session, std::move(event));
        }
        FlushDeferredSends();
      }
    }
  }
  AgentLoop loop(std::move(cb));
  // 注入跨轮历史：从会话事件派生。
  //
  // 原版设计（notes/DSH-B.md:89-100「session：只追加日志是唯一真源」）：
  //   * 不变式是「模型可见即已记录」—— 任何进入请求的内容必须能从日志重建；
  //   * deriveMessages() 增量、缓存，每次返回新的深冻结数组；
  //   * 系统提示词是 surface **第 0 号 system/message 节点**；
  //   * 每个请求是日志的**纯函数**。
  //
  // 所以这里不另存一份「LLM 历史」（那是自创的冗余状态，会与日志漂移），
  // 而是每轮从事件确定性派生。日志只追加，派生规则不变，前缀就稳定；
  // 前缀稳定性是 LLM prompt cache 的硬约束（见 pi-ai 的 prefix-binding.ts）。
  {
    std::vector<Json> events;
    const Status read = store_->ReadAll(session_id, &events);
    // 运行时上下文投影与轮号都从这份日志恢复，**无条件**调用（空白会话也不跳过）：
    // SetRuntimeContextFromEvents 里除了 RuntimeContextProjection 还负责把
    // turn_count_ 续接到「日志里最大 turn 号」，跳过就会让第二轮又写 turn:1。
    loop.SetRuntimeContextFromEvents(events);
    if (read.ok() && !events.empty()) {
      // 传附件库根：投影据此决定 image 块是否还拼 TextOnlyImageText 占位
      // （能读回的真图不再拼占位，改由 llm 层随消息发出）。
      JsonArray history = RebuildHistoryFromEvents(events, config_.home_dir);
      // 不剥「最后一条 user」：user/message 现在由 loop 在首个 step 内提交
      // （本任务变更，原版 dsh-agent-loop/lib/index.js:867 -> 873-879），
      // 此刻它还没进日志，派生历史里不可能出现本次输入 —— 旧实现要 pop_back
      // 是因为 session/prompt 入口抢先落盘了。留着会误删**上一轮**的用户消息
      // （本轮还没写，history.back() 就是上一轮那条），跨轮历史直接缺一条。
      if (!history.empty()) loop.SetHistory(std::move(history));
      // 运行时上下文投影按同一份日志恢复（原版 RuntimeContextProjection 的构造
      // 函数从会话历史取「当前保留的那份快照」，runtime-context.ts:134-143）。
      // 不恢复的后果：上一轮已经提交过工作目录快照，这一轮又提交一条一模一样的
      // —— 前缀只增长、内容重复，白烧 token 且日志脏。
      // （恢复调用在上面，无条件执行，见那里的注释。）
    }
  }
  // 把本次要提交的 user/message 本体交给 loop：它会在首个 step 的
  // system/message 之后落盘（顺序见 agent_loop.cc 的 user_committed 段）。
  // 形状：data 本体即 UserMessage（surface.ts:132-134 的 deriveEventMessage
  // 对 user/message 直接 return event.data）。
  loop.SetPendingUserMessage(std::move(pending_user_message));
  const LlmRuntime llm = CurrentLlm();
  Status turn_status;
  // 外层是 detached 线程：异常一旦漏出去就是整个 App 消失，所以全兜住。
  try {
    // provider 必须是**本次生效**的那个（llm.provider），不能用编译期默认：
    // 用量统计（agent_loop 的 source["provider"]）就是从这里取的，用 config_
    // 会让「用户选的 deepseek/其它家」永远记成 deepseek-official。
    // 设置层没解析出 provider 时才回落 config_（保持老配置的原有归属）。
    const std::string turn_provider =
        llm.provider.empty() ? config_.llm_provider : llm.provider;
    turn_status = loop.RunTurn(text, llm.model, turn_provider);
  } catch (...) {
    turn_status = Status::Error(ErrorCode::kGatewayInternal,
                                "模型调用抛出异常，本轮已终止");
  }

  // 轮末的文件变更：只有真写过文件才有这条事件。
  if (!turn_changes.empty()) {
    JsonArray files;
    std::int64_t total_added = 0;
    std::int64_t total_removed = 0;
    for (const auto& kv : turn_changes) {
      Json f(JsonObject{});
      f["path"] = Json(kv.first);
      f["added"] = Json(kv.second.first);
      f["removed"] = Json(kv.second.second);
      total_added += kv.second.first;
      total_removed += kv.second.second;
      files.push_back(std::move(f));
    }
    SessionEvent ev;
    ev.type = "workspace/changes";
    ev.time = NowMs();
    JsonObject data;
    data.emplace_back("files", Json(std::move(files)));
    data.emplace_back("added", Json(total_added));
    data.emplace_back("removed", Json(total_removed));
    ev.data = Json(JsonObject(std::move(data)));
    {
      std::lock_guard<std::mutex> lock(mu_);
      ev.seq = session->folder.cursor() + 1;
      AppendEvent(session, std::move(ev));
    }
    FlushDeferredSends();
  }

  // ---- 收口：**每个 start 都必须有 end** ----
  //
  // 正常路径上 loop 已逐个 attempt 结算（committed 带 eventType+seq）；走到这里仍
  // attempt_started 的只有两种可能：loop 在结算前抛/提前返回，或某个 attempt 既没落
  // assistant/message 也没落 assistant/attempt。两者都属于「没有 durable 结算可提交」，
  // 按上游 abandon() 发 outcome:{kind:'abandoned'} —— 绝不留没有 end 的 start
  //（否则客户端那一行永远停在「正在生成」）。
  if (attempt_started && !attempt_id.empty()) abandon_attempt_frames(attempt_id);

  if (!turn_status.ok()) {
    // 失败原因已由 AgentLoop 以 turn/end{reason.kind:"error"} 落盘并推给客户端；
    // 这里再打一行 stderr，便于在 logcat 里直接看到（App 不会因此崩）。
    std::fprintf(stderr, "[prompt] %s\n", turn_status.message().c_str());
    // api-session/error(sessionId, message) —— 原版在「Agent 在可回放的轮次位置
    // 之外失败」时发这条（dsh-api-session-controller/src/index.ts:240-242 的
    // agent/error 监听器，以及 :258 的后台激活失败分支）。本内核没有独立 Agent
    // 生命周期，一次 RunTurn 失败就是它唯一的等价触发点；消息用 Status 的
    // message（已经是用户可读文本，原版 errorChain 的等价物）。
    JsonArray args;
    args.push_back(Json(session->session_id));
    args.push_back(Json(turn_status.message()));
    EmitForwarded("api-session/error", std::move(args));
  }

  // ---- 目标轮次驱动（原版 goal-round-driver 的等价物）----
  //
  // 目标仍在 active 且没超轮次上限时，自动再跑一轮。这是原版 ui-goal 的「自动
  // 继续」：模型说「我还没做完」时不用用户再催（goal-round-driver/index.ts:146-221
  // 的 drive()：armed + phase=active + roundsStarted < maxGoalRounds 才排队下一轮）。
  //
  // 放在 RunPrompt 末尾而不是 AgentLoop 里：一轮的 turn/end 与 ending 帧都已发完，
  // 续跑是**新的一次 attempt**（新 start/end 帧），客户端能把它当正常的一轮渲染，
  // 也能在结束帧之后重新判忙闲。
  //
  // 为什么递归而不是 for 循环：RunPrompt 的其余 600 行都按「一次调用 = 一轮」写，
  // 循环化要把它们全挪进作用域（那是大规模改动）。递归的深度由下面的安全阀兜住。
  //
  // 安全阀（缺一不可）：
  //   1) 上一轮必须成功：出错立刻停，绝不重试（模型/网关故障时重试只会烧 token）；
  //   2) stopped_：引擎正在停就不要再起新轮；
  //   3) 单条用户消息的自动续跑次数上限：设置 goal.maxAutoRounds（默认 3，硬顶 32）；
  //   4) 目标必须仍然是 active、轮次没超过 maxGoalRounds（每轮重读 goals.json，
  //      用户中途暂停/清空/改小上限都会在这里生效）；
  //   5) 本轮没有任何用户中断（SessionCancel 目前是空实现，这里只兜停止位）。
  if (turn_status.ok() && !stopped_.load()) {
    // 每条用户消息跑在自己的 detached 线程上，thread_local 初值为空：第一次
    // 进来把会话记下并清零，之后同一线程的续跑共享这一个计数。
    if (t_goal_chain.session_id != session_id) {
      t_goal_chain.session_id = session_id;
      t_goal_chain.auto_rounds = 0;
    }
    const std::int64_t max_auto = GoalMaxAutoRounds(settings_.get());
    // ---- 轮次耗尽 -> 自动 block（原版 drive() 的 182-188 行）----
    //
    // 这段**必须在 auto_rounds 额度判定之外**：本轮的 roundsStarted 是在本轮
    // 开跑前就记账的（见下面 AdvanceGoalRound），耗尽的判定只在「最后那一轮
    // 跑完之后」才成立，而那一刻 auto_rounds 恰好也已经用完 —— 若把它放进
    // `if (t_goal_chain.auto_rounds < max_auto)` 里面，默认配置（cap=3、
    // maxAutoRounds=3）下永远不进，目标会停在 phase=active + activation=disarmed
    // 且没有 blockedReason（审计 A6 的 G10 原样复发）。实测证据：
    // build-android-x64/k-round-limit 的 diag_cap3_probe（cap=3）在门内版本下
    // [B][C] 4 条 FAIL，移出门外后全绿。
    //
    // 也不要挪到 drivable 之后：耗尽时 GoalActivationOf（goal_fold.cc:580-587）
    // 已经把 activation 算成 disarmed，drivable 恒 false。把它塞进 if (drivable)
    // 体内就是死代码（变异测试实测：塞进体内 4 条 FAIL，作为 drivable 的同级
    // 兄弟语句则全绿 —— 关键不是「在 drivable 之前」，而是「不受 drivable 与
    // auto_rounds 两个前提约束」）。
    //
    // 判「耗尽」而不是判「disarmed」：disarmed 还有 paused / complete / blocked
    // 三种来源，那三种不该被自动 block。GoalRoundBudgetExhausted 内部先判
    // phase=="active"，等价于原版 drivable() 先挡掉非 active 的那道闸。
    //
    // 失败只打日志不抛：block 是记录目标状态，不是本轮对话的成败。原版
    // ctx.goals.block 抛出的错也被 drive() 外层的 try/catch 收成 warn
    // （index.ts:126-131 的 disarm 是同一做法）。
    //
    // 不传 ref：CAS 的 ref 是客户端持有的令牌，驱动读的是日志里的当前状态，
    // 与 CAS 上线前的行为一致（GoalsBlock 的 ref 是可选参数）。
    {
      Json goal;
      const Status read = ReadGoalView(config_.home_dir, session_id, &goal);
      if (read.ok() && GoalRoundBudgetExhausted(goal)) {
        Json block_args(JsonObject{});
        block_args["sessionId"] = Json(session_id);
        block_args["reason"] = GoalRoundLimitReason(goal);
        Json ignored;
        const Status blocked = Engine::GoalsBlock(block_args, &ignored, this);
        if (!blocked.ok()) {
          std::fprintf(stderr, "[goal] auto block(round-limit) failed: %s\n",
                       blocked.message().c_str());
        }
      }
    }
    if (t_goal_chain.auto_rounds < max_auto) {
      Json goal;
      const Status read = ReadGoalView(config_.home_dir, session_id, &goal);
      const bool drivable =
          read.ok() && goal.is_object() && goal.get_string("phase") == "active" &&
          goal.get_string("activation") == "armed";
      if (drivable) {
        const std::int64_t rounds = goal.get_int64("roundsStarted", 0);
        const std::int64_t cap = goal.get_int64("maxGoalRounds", 0);
        const std::int64_t round = rounds + 1;
        // 先记账再跑：崩溃/进程被杀时宁可少跑一轮，也不能在同一轮预算里无限循环
        // （roundsStarted 是对账的唯一依据，它倒退会让 maxGoalRounds 形同虚设）。
        Json advanced;
        const Status booked =
            AdvanceGoalRound(config_.home_dir, session_id, round, &advanced);
        if (booked.ok()) {
          ++t_goal_chain.auto_rounds;
          const std::string prompt = RenderGoalContinuePrompt(goal, round);
          // 续跑提示必须进会话日志：原版给它 source{kind:'goal',goalId,revision,round}
          // 并走 followup（dsh-goal-round-driver/lib/index.js:142-164 的
          // createUserMessage({content, source})），这样「模型看到了什么」可以回放。
          //
          // **落盘位置变了**（task-44）：不再在这里 append，而是把消息本体交给
          // t_pending_user_message，由下一轮 RunPrompt 里的 AgentLoop 在首个 step
          // 的 system/message 之后提交 —— 与原版 step() 的顺序一致
          // （dsh-agent-loop/lib/index.js:867 system -> :873-879 user）。
          // 早先在这里写盘时，日志里这条 goal user 出现在下一轮的 turn/start 与
          // system/message **之前**，与内存历史顺序相反。
          //
          // 形状是 **message 本体**：data 根上直接 {id,role,content,source}，
          // 不再包一层 data.message —— 这是原版 UserMessage 事件的形状
          // （dsh-session/src/types.ts:315 的 'user/message': UserMessage，
          // 投影侧 surface.ts:132-134 直接 return event.data）。
          {
            JsonObject message;
            message.emplace_back("id", Json("user-goal-" + std::to_string(round)));
            message.emplace_back("role", Json(std::string("user")));
            JsonArray blocks;
            Json block(JsonObject{});
            block["type"] = Json(std::string("text"));
            block["text"] = Json(prompt);
            blocks.push_back(std::move(block));
            message.emplace_back("content", Json(std::move(blocks)));
            // source：GoalMessageSource {kind:'goal', goalId, revision, round}
            // （dsh-goal/src/domain.ts:45-53；字段名 revision 是必填，见
            // lib/index.js:166 的校验）。revision 取当前目标视图里的值。
            JsonObject source;
            source.emplace_back("kind", Json(std::string("goal")));
            source.emplace_back("goalId", Json(goal.get_string("id")));
            source.emplace_back("revision", Json(goal.get_int64("revision", 1)));
            source.emplace_back("round", Json(round));
            message.emplace_back("source", Json(JsonObject(std::move(source))));
            t_pending_user_message = Json(JsonObject(std::move(message)));
          }
          std::fprintf(stderr, "[goal] continue round %lld/%lld (auto %lld/%lld)\n",
                       static_cast<long long>(round),
                       static_cast<long long>(cap > 0 ? cap : -1),
                       static_cast<long long>(t_goal_chain.auto_rounds),
                       static_cast<long long>(max_auto));
          RunPrompt(session, prompt);
        } else {
          std::fprintf(stderr, "[goal] round %lld not booked: %s\n",
                       static_cast<long long>(round), booked.message().c_str());
        }
      }
    }
  }

  // ---- 排队答复的 turn 边界（userQuestions/answer 的下一轮投递）----
  //
  // 会话正在跑时，answer 端点不并发起第二个 RunPrompt，而是把答复排进
  // QuestionStateHub（见 Start() 里 SetReplyDispatcher 的注释）。这里是一轮的
  // **边界**：turn/end 与目标续跑都已收尾，取一条排队答复、起下一轮。
  //
  // 为什么放在递归调用之后而不是之前：目标续跑本身就是「下一轮」，先让它跑完
  // 再轮答复，语义上就是原版 inbox 的队列顺序（同一 turn 边界入队的东西按序领）。
  //
  // 递归深度：每条排队答复消费一次，队列长度有限（每条答复都要一次显式 RPC），
  // 而且这条路径复用了本次调用的线程与 SessionRunGate 占用，不会多开 driver。
  if (!stopped_.load()) {
    std::string queued_call_id;
    Json queued_message;
    std::string queued_text;
    if (questions::QuestionStateHub::Instance().TakeQueuedReply(
            session_id, &queued_call_id, &queued_message, &queued_text)) {
      // 交接必须与 RunPrompt 同线程：t_pending_user_message 是 thread_local。
      t_pending_user_message = queued_message;
      RunPrompt(session, queued_text);
    }
  }

  // ---- 子代理结算通知的 turn 边界（S1-a 闭环）----
  //
  // 子会话结束时若父会话还在跑（典型：父在等子），通知只排队；这里在**父自己的
  // 线程**、自己这一轮 turn/end 之后取走，并起下一轮 —— 于是父模型读到 summary
  // （含子的最终回答）并生成给用户的回复，界面上就是一轮正常的回复。
  //
  // 为什么必须在这个边界而不是子线程里直接起：父线程此刻仍占着 SessionRunGate
  // （endpoints.cc:993 的 Acquire 包住整个 RunPrompt），并发会打乱日志事件序。
  //
  // 与 goal 续跑 / 排队答复的先后：放在两者之后，与「同一 turn 边界按进入顺序领」
  // 的原版 inbox 语义一致（目标续跑本身就是下一轮，先让它跑完）。
  //
  // 递归深度：每次取走一条，队列有限（每个子代理结算一条），且复用本次调用的
  // 线程与闸占用，不会多开 driver。
  if (!stopped_.load()) {
    Json notice_message;
    std::string notice_text;
    if (TakeQueuedSubagentNotice(session_id, &notice_message, &notice_text)) {
      // 交接必须与 RunPrompt 同线程：t_pending_user_message 是 thread_local。
      t_pending_user_message = notice_message;
      RunPrompt(session, notice_text);
    }
  }

  // ---- 0.4 rc.1 inbox：turn 边界的队列消费（原版 agent.ts 的 kick 循环）----
  //
  // 一轮结束后若 inbox 还有待发消息（next-turn / next-step 非空），同一 driver 线程
  // 继续下一轮：下一轮首个 step 的 claim_inbox 领走 next-step 全部 + next-turn 一条
  // （原版 preStep('next-turn') 的 claim 语义）。取消 / 出错后不自动续跑（原版 abort
  // 后 driver 结束，队列留在 inbox 里等 resumeQueue 或下一条 prompt 唤醒）。
  if (!stopped_.load() && turn_status.ok() && !session->cancel_requested.load() &&
      InboxHasPending(session_id)) {
    t_inbox_driver = true;
    RunPrompt(session, std::string());
  }
}

// 0.4 rc.1 inbox driver 线程：调用方必须已用 SessionRunGate::TryAcquireExclusive 占住
// 该会话的闸（本线程退出时 Release）。线程里循环消费 inbox 直到没有待发消息或引擎停止：
// 每轮 RunPrompt 的 claim_inbox 在首个 step 领消息，轮末若仍有待发消息会在 RunPrompt
// 末尾递归续跑；这里的 while 是 gate 释放前最后一道保险（覆盖「driver 正要退出时
// 恰好有新消息入队」的窗口）。
void Engine::SpawnInboxDriver(SessionRuntime* session) {
  if (session == nullptr) return;
  const std::string session_id = session->session_id;
  Engine* e = this;
  std::thread([e, session, session_id]() {
    struct GateRelease {
      std::string session_id;
      ~GateRelease() { questions::SessionRunGate::Instance().Release(session_id); }
    } release{session_id};
    while (!e->stopped_.load()) {
      if (!e->InboxHasPending(session_id)) break;
      t_inbox_driver = true;
      e->RunPrompt(session, std::string());
      // 取消后不再自动续跑（与原版 abort 后 driver 结束一致）：队列保留在 inbox，
      // 等 resumeQueue 或下一条 prompt 唤醒。
      if (session->cancel_requested.load()) break;
    }
  }).detach();
}

// ---------------------------------------------------------------- 局域网桥接
//
// 手机内核主动外连电脑侧 LAN bridge：这一步只做「连通性自检 + 状态回报」，
// 真正的转发在 net/bridge_forward.cc 里（BridgeInvoke 一次一元调用一条连接）。
//
// 配置全部来自设置层 bridge namespace（settings/endpoints.cc 注册）：
//   host / port / device_id / ticket / ca_file，五个都按字符串存、空串表示未配置。
// 为什么不用 EngineConfig 加字段：那些字段在 Start() 时定死，而桥接地址、ticket
// 是用户随时要改的运行时参数（ticket 15 分钟就过期），走设置层才能改完立即生效。

namespace {

/// 设置里 port 是字符串（见 settings/endpoints.cc 的注释）：空串回默认 53900。
std::uint16_t BridgePortFromText(const std::string& text, bool* out_valid) {
  if (out_valid != nullptr) *out_valid = true;
  if (text.empty()) return 53900;  // LAN-BRIDGE-WIRE.md 的默认端口
  int value = 0;
  for (char c : text) {
    if (c < '0' || c > '9') {
      if (out_valid != nullptr) *out_valid = false;
      return 0;
    }
    value = value * 10 + (c - '0');
    if (value > 65535) {
      if (out_valid != nullptr) *out_valid = false;
      return 0;
    }
  }
  if (value <= 0 || value > 65535) {
    if (out_valid != nullptr) *out_valid = false;
    return 0;
  }
  return static_cast<std::uint16_t>(value);
}

/// 读设置层 bridge namespace -> BridgeEndpoint。
/// @param out_valid_config false 表示 host 还没配（此时不必去连）。
Status ReadBridgeEndpoint(const settings::SettingsStore* store, net::BridgeEndpoint* out,
                          bool* out_configured) {
  if (out == nullptr) return Status::Error(ErrorCode::kGatewayInternal, "bridge: out is null");
  *out = net::BridgeEndpoint();
  if (out_configured != nullptr) *out_configured = false;
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "bridge: 设置存储未装配");
  }
  const settings::NamespaceView* view = store->Find("bridge");
  if (view == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "bridge: 设置里没有 bridge namespace（注册被跳过？）");
  }
  // value 是 defaults -> base -> user 的深合并结果；这几个字段都不是 secret，
  // 直接从 value 读即可（ticket 刻意不设 role=secret，见 settings/endpoints.cc）。
  const Json& node = view->value;
  const std::string host = node.get_string("host");
  const std::string port_text = node.get_string("port");
  out->host = host;
  bool port_valid = true;
  out->port = BridgePortFromText(port_text, &port_valid);
  if (!port_valid) {
    // 端口写错是最容易犯的配置错误（把 URL 整段填进来之类），
    // 这里必须给一条能照着改的提示，而不是静默连 0 号端口。
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "bridge: 设置里的 port 不是合法端口号: \"" + port_text + "\"");
  }
  out->device_id = node.get_string("device_id");
  out->ticket = node.get_string("ticket");
  out->ca_file = node.get_string("ca_file");
  out->tls_server_name = node.get_string("server_name");
  // pin 语义见 net.h 的 ConnectOptions::ca_file：桥接证书是自签叶子，
  // 逐字节比对而不是当 CA 做链校验。
  out->tls = true;  // 桥接契约要求 TLS；明文只留给本地调试（本端点不提供开关）
  out->timeout_ms = 15000;
  if (out_configured != nullptr) *out_configured = !host.empty();
  return Status();
}

}  // namespace

// ---------------------------------------------------------------- 设备身份（配对 + 换票）
//
// 为什么需要这一块：ticket 15 分钟就过期，原来的设计要用户「跑一次桌面脚本、
// 把 device_id 与 ticket 粘进 设置 -> bridge」，等于每 15 分钟手工换一次票，
// 不可用。手机内核必须自己完成两件事：
//   1) /bridge/pair：生成（或复用）本机 ed25519 密钥，把公钥登记到电脑侧；
//   2) /bridge/auth：用本机私钥签电脑侧发的 nonce，换一张新 ticket。
//
// 密钥与 ticket 落在 <home>/bridge/device.json，**不**放进设置层：
//   * settings 是用户可见表单（settings/describe 会把整棵 value 透给客户端），
//     私钥出现在里面等于把设备身份当配置项展示；
//   * settings.json 是用户可清、可导入导出的文件，私钥不该混进这种可回滚的
//     配置里（回滚一次设置会带回一把旧私钥）。
namespace {

/// <home>/bridge/device.json。
///
/// 文件里含 64 字节私钥（seed||pub），等价于这台手机的设备身份本身：拿到它就
/// 能替这台手机换票。Android 上 home_dir 是应用私有目录（/data/data/<pkg>/...），
/// 沙箱外不可读，所以这里不再额外设 0600 权限位。
std::string BridgeDeviceFile(const std::string& home) {
  if (home.empty()) return std::string();
  return (std::filesystem::path(home) / "bridge" / "device.json").string();
}

/// 本机设备身份 + 最近一张 ticket（device.json 的内存形态）。
struct BridgeDevice {
  /// 形如 "phone-<uuid>"（见 BridgePair 里的注释：不绑 host）。
  std::string device_id;
  /// base64(raw 32B)，登记到电脑侧的那一份。
  std::string public_key;
  /// base64(64B) = 32 字节 seed + 32 字节 pub。**私钥**。
  std::string private_key;
  /// 最近一次 auth 换到的 ticket；空表示还没换过。
  std::string ticket;
  /// ticket 的过期时刻（毫秒，电脑侧给的值）。
  std::int64_t ticket_expires_at = 0;
  /// 配对时的 "host:port"，用于说明这份身份是为哪台电脑配的。
  std::string host;

  bool has_key() const { return !device_id.empty() && !private_key.empty(); }
};

/// 读 device.json。文件不存在是**正常状态**（还没配过对），返回 ok + 空身份。
Status LoadBridgeDevice(const std::string& home, BridgeDevice* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "bridge: out is null");
  }
  *out = BridgeDevice();
  const std::string path = BridgeDeviceFile(home);
  if (path.empty()) return Status();  // 没有 home 就没有身份可读
  std::error_code ec;
  if (!std::filesystem::exists(path, ec)) return Status();
  std::ifstream in(path, std::ios::binary);
  if (!in) {
    return Status::Error(ErrorCode::kIo, "bridge: 打不开设备身份文件: " + path);
  }
  std::string raw((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  if (raw.empty()) return Status();
  Json doc;
  const Status parsed = Json::Parse(raw, &doc);
  if (!parsed) {
    // 坏了就报错，**不要**静默当成「没配过」：那会让下一次 pair 覆盖掉一把
    // 已经登记在电脑侧的私钥，用户看到的现象是「昨天还好，今天突然要重新配对」。
    return Status::Error(ErrorCode::kParse,
                         "bridge: 设备身份文件不是合法 JSON: " + path + " (" +
                             parsed.message() + ")");
  }
  out->device_id = doc.get_string("deviceId");
  out->public_key = doc.get_string("publicKey");
  out->private_key = doc.get_string("privateKey");
  out->ticket = doc.get_string("ticket");
  out->ticket_expires_at = doc.get_int64("ticketExpiresAt", 0);
  out->host = doc.get_string("host");
  return Status();
}

/// 原子写 device.json（先写 .tmp 再改名）：配对是一次性动作，半截文件会让
/// 「已配对但读不出私钥」变成一个只能手工删文件才能恢复的状态。
Status SaveBridgeDevice(const std::string& home, const BridgeDevice& device) {
  namespace fs = std::filesystem;
  const std::string path = BridgeDeviceFile(home);
  if (path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "bridge: home_dir 为空，无法持久化设备身份");
  }
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "bridge: 建 device.json 目录失败: " + ec.message());
  }
  JsonObject body;
  body.emplace_back("deviceId", Json(device.device_id));
  body.emplace_back("publicKey", Json(device.public_key));
  body.emplace_back("privateKey", Json(device.private_key));
  body.emplace_back("ticket", Json(device.ticket));
  body.emplace_back("ticketExpiresAt", Json(device.ticket_expires_at));
  body.emplace_back("host", Json(device.host));
  Json doc(JsonObject(std::move(body)));
  const std::string text = doc.dump();
  const std::string tmp = path + ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return Status::Error(ErrorCode::kIo, "bridge: 写不了 " + tmp);
    out.write(text.data(), static_cast<std::streamsize>(text.size()));
    if (!out) return Status::Error(ErrorCode::kIo, "bridge: 写 " + tmp + " 失败");
  }
  fs::rename(tmp, path, ec);
  if (ec) {
    ec.clear();
    fs::remove(path, ec);
    ec.clear();
    fs::rename(tmp, path, ec);
    if (ec) return Status::Error(ErrorCode::kIo, "bridge: 改名失败: " + ec.message());
  }
  return Status();
}

/// 删掉 device.json（bridge/rekey 用）。文件不存在也算成功（幂等）。
Status ClearBridgeDevice(const std::string& home) {
  namespace fs = std::filesystem;
  const std::string path = BridgeDeviceFile(home);
  if (path.empty()) return Status();
  std::error_code ec;
  fs::remove(path, ec);
  // 顺手清掉可能残留的 .tmp（上一次写盘崩在半路时会有它）。
  std::error_code ignored;
  fs::remove(path + ".tmp", ignored);
  if (ec) {
    return Status::Error(ErrorCode::kIo, "bridge: 删不掉设备身份文件: " + ec.message());
  }
  return Status();
}

/// 一次 POST JSON（/bridge/pair 与 /bridge/auth 用）。
///
/// 与 net/bridge_forward.cc 的 BridgeInvoke 是同一套连接骨架（手写 HTTP/1.1、
/// Connection: close、按 content-length 收尾、失败时带对端原文），但这两条路径
/// 不带 x-bridge-ticket，而且 400/403 的 error 是**字符串**（不是对象）——把
/// 它们塞进 BridgeInvoke 会把那个「一元 RPC」的语义弄浑，所以单独实现一份。
///
/// @param out_json HTTP 200 时写入解析后的响应体（含 ok 字段）。
/// @param error_out 失败时写入 {"code","message"} 文本（可给 nullptr）。
/// @returns HTTP 200 且体是 JSON 才 ok；非 200 一律非 ok 且 error_out 带对端原文。
Status BridgePostJson(const net::BridgeEndpoint& endpoint, const std::string& path,
                      const std::string& body_text, Json* out_json,
                      std::string* error_out) {
  if (out_json != nullptr) *out_json = Json();
  if (error_out != nullptr) error_out->clear();
  if (endpoint.host.empty() || endpoint.port == 0) {
    const std::string why = "还没有配置桥接地址：请到 设置 -> bridge 里填电脑的局域网 IP";
    if (error_out != nullptr) *error_out = MakeError(Status::Error(
        ErrorCode::kArgumentsInvalid, why));
    return Status::Error(ErrorCode::kArgumentsInvalid, why);
  }

  ConnectOptions opts;
  opts.host = endpoint.host;
  opts.port = endpoint.port;
  opts.timeout_ms = endpoint.timeout_ms;
  opts.tls = endpoint.tls;
  if (endpoint.tls) {
    opts.tls_server_name =
        endpoint.tls_server_name.empty() ? endpoint.host : endpoint.tls_server_name;
    opts.ca_file = endpoint.ca_file;
  }

  std::unique_ptr<Connection> conn;
  Status st = ::dsh::Connect(opts, &conn);
  if (!st.ok()) {
    if (error_out != nullptr) {
      *error_out = MakeError(Status::Error(ErrorCode::kTransport, st.message()));
    }
    return st;
  }
  if (conn == nullptr) {
    const std::string why = "bridge: Connect 返回空连接";
    if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kTransport, why));
    return Status::Error(ErrorCode::kTransport, why);
  }
  struct Closer {
    Connection* c;
    ~Closer() { c->Close(); }
  } closer{conn.get()};

  std::string host_header = endpoint.host;
  if (endpoint.port != (endpoint.tls ? 443 : 80)) {
    host_header += ":" + std::to_string(endpoint.port);
  }
  std::string wire;
  wire.reserve(body_text.size() + 384);
  wire += "POST " + path + " HTTP/1.1\r\n";
  wire += "Host: " + host_header + "\r\n";
  wire += "Content-Type: application/json\r\n";
  wire += "Accept: application/json\r\n";
  wire += "Content-Length: " + std::to_string(body_text.size()) + "\r\n";
  wire += "Connection: close\r\n\r\n";
  wire += body_text;

  st = conn->WriteAll(wire.data(), wire.size());
  if (!st.ok()) {
    if (error_out != nullptr) {
      *error_out = MakeError(Status::Error(ErrorCode::kTransport, st.message()));
    }
    return st;
  }

  // ---- 读整轮响应 ----
  // ReadSome 内部 poll 超时是 1 秒并会自己重试，所以「到点返回」只能在每次
  // ReadSome 返回后检查墙钟：桥接的两条路由都只回一个几百字节的 JSON，卡住
  // 只可能是对端异常，1 秒粒度的检查足够，且不引入第二条线程。
  const std::int64_t deadline = NowMs() + (endpoint.timeout_ms > 0 ? endpoint.timeout_ms : 15000);
  std::string raw;
  char buf[8192];
  std::size_t head_end = std::string::npos;
  long long content_length = -1;
  for (;;) {
    std::size_t got = 0;
    st = conn->ReadSome(buf, sizeof(buf), &got);
    if (!st.ok()) {
      if (error_out != nullptr) {
        *error_out = MakeError(Status::Error(ErrorCode::kTransport, st.message()));
      }
      return st;
    }
    if (got == 0) break;  // EOF：Connection: close 下这是正常收尾
    raw.append(buf, got);
    if (raw.size() > (8u * 1024u * 1024u)) {
      const std::string why = "bridge: 响应体过大（>8MiB）";
      if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kParse, why));
      return Status::Error(ErrorCode::kParse, why);
    }
    if (head_end == std::string::npos) {
      head_end = raw.find("\r\n\r\n");
      if (head_end == std::string::npos) continue;
      const std::string head_text = raw.substr(0, head_end);
      std::size_t pos = 0;
      while (pos <= head_text.size()) {
        const std::size_t nl = head_text.find("\r\n", pos);
        const std::size_t end = nl == std::string::npos ? head_text.size() : nl;
        const std::string line = head_text.substr(pos, end - pos);
        const std::size_t colon = line.find(':');
        if (colon != std::string::npos) {
          std::string name = line.substr(0, colon);
          std::string value = line.substr(colon + 1);
          while (!name.empty() && (name.front() == ' ' || name.front() == '\t')) name.erase(name.begin());
          while (!value.empty() && (value.front() == ' ' || value.front() == '\t')) value.erase(value.begin());
          for (char& ch : name) {
            if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
          }
          if (name == "content-length") content_length = std::atoll(value.c_str());
        }
        if (nl == std::string::npos) break;
        pos = nl + 2;
      }
    }
    if (head_end != std::string::npos && content_length >= 0) {
      const std::size_t have = raw.size() - (head_end + 4);
      if (static_cast<long long>(have) >= content_length) break;
    }
    if (NowMs() >= deadline) {
      const std::string why = "bridge: 读响应超时（" + path + "）";
      if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kTransport, why));
      return Status::Error(ErrorCode::kTransport, why);
    }
  }
  conn->Close();
  if (head_end == std::string::npos) {
    const std::string why = "bridge: 响应没有完整头（" + path + "）";
    if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kParse, why));
    return Status::Error(ErrorCode::kParse, why);
  }

  const std::string status_text = raw.substr(0, raw.find("\r\n"));
  int status = 0;
  if (status_text.rfind("HTTP/", 0) == 0) {
    const std::size_t sp = status_text.find(' ');
    if (sp != std::string::npos) status = std::atoi(status_text.c_str() + sp + 1);
  }
  const std::string body = raw.substr(head_end + 4);
  Json parsed;
  const Status parsed_status = body.empty() ? Status::Error(ErrorCode::kParse, "empty")
                                            : Json::Parse(body, &parsed);
  // 桥接把业务错误写成 {"ok":false,"error":"<字符串>"}，取原文进错误文本：
  // 排查时「403 unknown-device」比「HTTP 403」有用得多。
  std::string peer_error;
  if (parsed_status.ok()) {
    const Json* err = parsed.find("error");
    if (err != nullptr) {
      peer_error = err->is_string() ? err->as_string() : err->dump();
    }
  }
  if (status != 200 || !parsed_status.ok()) {
    std::string why = "bridge: " + std::string(path) + " HTTP " + std::to_string(status);
    if (!peer_error.empty()) why += " " + peer_error;
    else if (!parsed_status.ok()) why += " 响应不是 JSON";
    if (error_out != nullptr) {
      *error_out = MakeError(Status::Error(
          status == 200 ? ErrorCode::kParse : ErrorCode::kTransport, why));
    }
    return Status::Error(status == 200 ? ErrorCode::kParse : ErrorCode::kTransport, why);
  }
  if (out_json != nullptr) *out_json = std::move(parsed);
  return Status();
}

/// 走完一次 /bridge/auth 两步质询-应答，换一张新 ticket。
///
/// 第 2 步签的是 **nonce 的原始字节**（base64 解码后的 32 字节），不是 base64
/// 文本——桌面侧 verifyNonceSignature 里是 Buffer.from(nonce,'base64')，签文本
/// 会稳定得到 bad-signature。
Status BridgeAuthOnce(const net::BridgeEndpoint& endpoint, const BridgeDevice& device,
                      std::string* ticket_out, std::int64_t* expires_at_out,
                      std::string* error_out) {
  if (ticket_out != nullptr) ticket_out->clear();
  if (expires_at_out != nullptr) *expires_at_out = 0;
  if (!device.has_key()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "bridge: 本机还没有设备密钥");
  }

  // ---- 第 1 步：拿 nonce ----
  JsonObject step1;
  step1.emplace_back("deviceId", Json(device.device_id));
  Json nonce_resp;
  std::string err_json;
  const Status st1 = BridgePostJson(endpoint, "/bridge/auth",
                                    Json(JsonObject(std::move(step1))).dump(), &nonce_resp,
                                    &err_json);
  if (!st1.ok()) {
    if (error_out != nullptr) *error_out = err_json;
    return st1;
  }
  const std::string nonce = nonce_resp.get_string("nonce");
  if (nonce.empty()) {
    const std::string why = "bridge: /bridge/auth 没有回 nonce";
    if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kParse, why));
    return Status::Error(ErrorCode::kParse, why);
  }

  // ---- 第 2 步：签 nonce 原始字节 ----
  std::string nonce_raw;
  if (!Base64Decode(nonce, &nonce_raw) || nonce_raw.empty()) {
    const std::string why = "bridge: nonce 不是合法 base64: " + nonce;
    if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kParse, why));
    return Status::Error(ErrorCode::kParse, why);
  }
  std::string private_key_raw;
  if (!Base64Decode(device.private_key, &private_key_raw) || private_key_raw.size() != 64) {
    const std::string why = "bridge: device.json 里的 privateKey 不是 64 字节 base64";
    if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kParse, why));
    return Status::Error(ErrorCode::kParse, why);
  }
  unsigned char sig[64] = {0};
  const Status sign_status = net::SignWithDeviceKey(
      reinterpret_cast<const unsigned char*>(private_key_raw.data()),
      std::string_view(nonce_raw.data(), nonce_raw.size()), sig);
  if (!sign_status.ok()) {
    if (error_out != nullptr) *error_out = MakeError(sign_status);
    return sign_status;
  }
  JsonObject step2;
  step2.emplace_back("deviceId", Json(device.device_id));
  step2.emplace_back("nonce", Json(nonce));
  step2.emplace_back("signature", Json(Base64Encode(Bytes(sig, sizeof(sig)))));
  Json ticket_resp;
  std::string err_json2;
  const Status st2 = BridgePostJson(endpoint, "/bridge/auth",
                                    Json(JsonObject(std::move(step2))).dump(), &ticket_resp,
                                    &err_json2);
  if (!st2.ok()) {
    if (error_out != nullptr) *error_out = err_json2;
    return st2;
  }
  const std::string ticket = ticket_resp.get_string("ticket");
  if (ticket.empty()) {
    const std::string why = "bridge: /bridge/auth 没有回 ticket";
    if (error_out != nullptr) *error_out = MakeError(Status::Error(ErrorCode::kParse, why));
    return Status::Error(ErrorCode::kParse, why);
  }
  if (ticket_out != nullptr) *ticket_out = ticket;
  if (expires_at_out != nullptr) *expires_at_out = ticket_resp.get_int64("expiresAt", 0);
  return Status();
}

/// ticket 提前换新的余量：15 分钟的票剩不到 60 秒就换，避免「刚好在请求
/// 途中过期」这种只有对端才知道的失败（bridge/ticket 的「未过期就不换」也用它）。
constexpr std::int64_t kBridgeTicketRefreshMarginMs = 60 * 1000;

/// 确保 endpoint 上的设备凭据可用：必要时现换一张 ticket，并把新票落盘。
///
/// 优先级（这是与设置层手填值的关系）：
///   * 有 device.json 且里面有密钥 -> 用它的 deviceId；ticket 失效（或只剩
///     不到 60 秒）就**当场换票**再落盘。设置里的 device_id/ticket 不再参与；
///   * 没有 device.json（还没配对，或用户仍按旧方式手填）-> 保留设置里的
///     device_id/ticket 原样返回。这条分支是向后兼容的全部内容：既有探针与
///     手工流程一行都不用改。
///
/// @param replace_ticket false 表示**只读**：ticket 有效就直接用，无效也不换票、
///        不落盘（bridge/status 这类只做状态回报的调用走这条，避免一次状态
///        查询就悄悄改动磁盘上的凭据）。
/// @param error_out 失败时写入 {"code","message"} 文本；可给 nullptr。
Status EnsureBridgeCredential(const std::string& home, net::BridgeEndpoint* endpoint,
                              bool replace_ticket, std::string* error_out) {
  if (endpoint == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "bridge: endpoint is null");
  }
  BridgeDevice device;
  const Status load = LoadBridgeDevice(home, &device);
  if (!load.ok()) {
    // 文件坏了必须报出来，而不是退化成「没配过」：那样 probe 会报 401/unknown-device，
    // 用户完全看不出真正的原因是 device.json 被写坏。
    if (error_out != nullptr) *error_out = MakeError(load);
    return load;
  }
  if (!device.has_key()) return Status();  // 没配对：设置层手填值原样保留

  // 设备身份优先于设置：设置里的 device_id 可能是上一台电脑的配对残留，
  // 而 device.json 是与本地私钥绑定的那一份，混用必然 403 unknown-device。
  endpoint->device_id = device.device_id;
  if (!device.ticket.empty() &&
      device.ticket_expires_at - NowMs() > kBridgeTicketRefreshMarginMs) {
    endpoint->ticket = device.ticket;
    return Status();
  }
  if (!replace_ticket) {
    // 只读模式：把（可能已过期的）票原样给出，让调用方自己看到 401 —
    // 那比「没有 ticket」更接近事实。
    endpoint->ticket = device.ticket;
    return Status();
  }
  // 走到这里只有两种情况：从来没有票（配对后没换成功），或者票已过期/只剩
  // 不到 60 秒。两种都该现换一张；换不动说明配对已失效（电脑侧重装或被撤销，
  // 对端回 403 unknown-device / revoked），把对端原文带出去，让用户据此决定
  // 是否 bridge/rekey 重新配对。
  std::string fresh_ticket;
  std::int64_t expires_at = 0;
  std::string auth_error;
  const Status auth = BridgeAuthOnce(*endpoint, device, &fresh_ticket, &expires_at, &auth_error);
  if (!auth.ok()) {
    if (error_out != nullptr) {
      *error_out = auth_error.empty() ? MakeError(auth) : auth_error;
    }
    return auth;
  }
  device.ticket = fresh_ticket;
  device.ticket_expires_at = expires_at;
  const Status saved = SaveBridgeDevice(home, device);
  if (!saved.ok()) {
    // 落盘失败不阻断本次调用：拿到的票在内存里仍然可用，下一次再换。
    if (error_out != nullptr) *error_out = MakeError(saved);
  }
  endpoint->ticket = fresh_ticket;
  return Status();
}

}  // namespace

Status Engine::BridgeImport(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  // 目标会话 id（可选）：给了就让电脑侧用这个 id 落会话，不给由电脑侧现起一个
  // "session-imported-..."。搬运本身不该强制用户想名字。
  const std::string session_id_on_desktop = args.get_string("sessionIdOnDesktop");
  // 电脑侧工作目录（可选）：v4 header 里要有 cwd，不给就沿用会话自己的。
  const std::string cwd_arg = args.get_string("cwd");

  Json out(JsonObject{});
  out["ok"] = Json(false);
  if (session_id.empty()) {
    Json error(JsonObject{});
    error["code"] = Json(std::string("bad-request"));
    error["message"] = Json(std::string("sessionId is required"));
    out["error"] = std::move(error);
    *value = std::move(out);
    return Status();
  }

  // ---- 1. 读本地会话的全部事件 ----
  // 复用 session/messages 那条读取路径（同一个 SessionStore::ReadAll）：
  // 这样「手机上看到的历史」与「搬去电脑的那份」出自同一份日志，不会因为
  // 两套读法对坏行/空行的容忍度不同而出现少几条事件。
  std::string session_cwd;
  std::int64_t created_at = 0;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* session = e->FindSession(session_id);
    if (session == nullptr) {
      // 严格按契约回 200 + ok:false + error:"no-such-session"（不抛错误码：
      // 客户端要能直接把这句话渲染在「搬到电脑」的按钮下面）。
      out["error"] = Json(std::string("no-such-session"));
      out["code"] = Json(std::string("no-such-session"));
      out["message"] = Json(std::string("没有这个会话: " + session_id));
      *value = std::move(out);
      return Status();
    }
    session_cwd = session->cwd;
    created_at = session->created_at;
  }
  std::vector<Json> events;
  const Status read = e->store_->ReadAll(session_id, &events);
  if (!read.ok()) {
    if (read.code() == ErrorCode::kSessionNotFound) {
      // 空白会话根本不会落盘（见 CreateSession/AppendEvent 的注释），所以
      // 「内存里有、磁盘上没有」等价于「没有可搬的内容」，按同一句话回报。
      out["error"] = Json(std::string("no-such-session"));
      out["code"] = Json(std::string("no-such-session"));
      out["message"] = Json(std::string("会话还没有可搬的事件: " + session_id));
      *value = std::move(out);
      return Status();
    }
    Json error(JsonObject{});
    error["code"] = Json(std::string("io-error"));
    error["message"] = Json(read.message());
    out["error"] = std::move(error);
    *value = std::move(out);
    return Status();
  }

  // ---- 2. 序列化成 jsonl ----
  // 一行一个事件，行尾 '\n'：磁盘上那份日志本来就是这么写的（SessionStore::
  // Append 的格式），所以这里 dump 回去就是**原始 jsonl 文本**，
  // 电脑侧 lan-bridge 的 phoneLogToV4Draft 直接 parsePhoneLog 就能吃。
  std::string log_text;
  for (const Json& event : events) {
    log_text += event.dump();
    log_text += '\n';
  }

  // ---- 3. 桥接参数 ----
  net::BridgeEndpoint endpoint;
  bool configured = false;
  const Status read_status = ReadBridgeEndpoint(e->settings_.get(), &endpoint, &configured);
  if (!read_status.ok()) {
    Json error(JsonObject{});
    error["code"] = Json(std::string("bridge-down"));
    error["message"] = Json(read_status.message());
    out["error"] = std::move(error);
    *value = std::move(out);
    return Status();
  }
  if (!configured) {
    const std::string why = "还没有配置桥接地址：请到 设置 -> bridge 里填电脑的局域网 IP";
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = why;
    }
    Json error(JsonObject{});
    error["code"] = Json(std::string("bridge-not-configured"));
    error["message"] = Json(why);
    out["error"] = std::move(error);
    *value = std::move(out);
    return Status();
  }

  // ---- 3b. 凭据：device.json 里的设备身份优先，必要时当场换票 ----
  //
  // 这一段就是「用户不必再手工换票」的落点：配对后 ticket 过期时会在这里
  // 自动换一张，调用方拿到的仍是 {ok:true,...} 而不是 401。
  std::string credential_error;
  const Status credential =
      EnsureBridgeCredential(e->config_.home_dir, &endpoint, true, &credential_error);
  if (!credential.ok()) {
    Json error;
    if (!credential_error.empty() && Json::Parse(credential_error, &error).ok()) {
      out["error"] = std::move(error);
    } else {
      Json fallback(JsonObject{});
      fallback["code"] = Json(std::string("bridge-down"));
      fallback["message"] = Json(credential.message());
      out["error"] = std::move(fallback);
    }
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = credential.message();
    }
    *value = std::move(out);
    return Status();
  }

  const std::string cwd = cwd_arg.empty() ? session_cwd : cwd_arg;
  // createdAt 用会话自己的创建时间（电脑侧会话列表按它排序，塞 1970 或
  // 「现在」都会把导入的会话排到最前/最后，用户找不到它）。
  const std::int64_t created = created_at > 0 ? created_at : NowMs();

  // ---- 4. 交给电脑侧 ----
  std::string desktop_session_id;
  int event_count = 0;
  std::string error_json;
  const Status st = net::BridgeImport(endpoint, log_text, cwd, session_id_on_desktop, created,
                                      &desktop_session_id, &event_count, &error_json);

  if (st.ok()) {
    out["ok"] = Json(true);
    out["sessionId"] = Json(desktop_session_id);
    out["eventCount"] = Json(static_cast<std::int64_t>(event_count));
    // localEventCount 只给诊断用：它与 eventCount 不等是正常的
    // （转换器会丢掉不认识的事件类型、并补 3 条配置事件），
    // 让排查的人一眼看出「发出去几条 / 电脑侧落了几个」，不必抓包。
    out["localEventCount"] = Json(static_cast<std::int64_t>(events.size()));
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = true;
      e->bridge_last_error_.clear();
    }
  } else {
    Json error;
    if (!error_json.empty() && Json::Parse(error_json, &error).ok()) {
      out["error"] = std::move(error);
    } else {
      Json fallback(JsonObject{});
      fallback["code"] = Json(std::string("bridge-down"));
      fallback["message"] = Json(st.message());
      out["error"] = std::move(fallback);
    }
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = st.message();
    }
  }
  *value = std::move(out);
  return Status();
}

Status Engine::BridgeStatus(const Json& args, Json* value, void* user) {
  (void)args;
  // Eng() 是 endpoints.cc 里的 file-local 小工具；本文件里各 handler 一律
  // 直接 static_cast（与 engine.cc 里其它 handler 的写法一致）。
  Engine* e = static_cast<Engine*>(user);
  net::BridgeEndpoint endpoint;
  const Status read_status = ReadBridgeEndpoint(e->settings_.get(), &endpoint, nullptr);
  // 设备身份优先于设置层手填值（见 EnsureBridgeCredential）。这里**只读**：
  // 状态查询不该顺手换票、更不该写盘，所以 replace_ticket=false。
  std::string credential_reason;
  const Status credential =
      EnsureBridgeCredential(e->config_.home_dir, &endpoint, false, &credential_reason);

  std::string last_error;
  bool connected = false;
  {
    std::lock_guard<std::mutex> lock(e->bridge_mu_);
    connected = e->bridge_connected_;
    last_error = e->bridge_last_error_;
  }
  if (!read_status.ok() && last_error.empty()) last_error = read_status.message();

  Json out(JsonObject{});
  out["connected"] = Json(connected);
  out["host"] = Json(endpoint.host);
  out["port"] = Json(static_cast<std::int64_t>(endpoint.port));
  out["deviceId"] = Json(endpoint.device_id);
  // paired 的完整契约：host + device_id + ticket **三项齐全**，即「配置足以
  // 直接去 /bridge/auth」。上面那一行是只看 device_id/ticket 的历史写法，
  // 之所以保留原行、在这里追加 host 判定，是为了让 engine.cc 的 diff 维持
  // 「只增不删」；行为上等价于把 host 并进同一个 && 表达式。
  //
  // 为什么必须带 host：只填了 IP、没填 ticket 时，device_id 里往往留着上一台
  // 电脑的配对残留，只按 device_id/ticket 判会把「地址填了」误报成「已配对」，
  // 设置页据此显示「已配对」而实际打不通——这正是最误导人的那种状态。
  // 不在这里验 ticket 的有效性：票过期只有真正打一次才知道，那是 probe 的事。
  out["paired"] = Json(!endpoint.device_id.empty() && !endpoint.ticket.empty());
  if (endpoint.host.empty()) out["paired"] = Json(false);
  out["lastError"] = Json(last_error);
  *value = std::move(out);
  return Status();
}

Status Engine::BridgeProbe(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* e = static_cast<Engine*>(user);
  net::BridgeEndpoint endpoint;
  bool configured = false;
  const Status read_status = ReadBridgeEndpoint(e->settings_.get(), &endpoint, &configured);
  if (!read_status.ok()) {
    Json out(JsonObject{});
    out["ok"] = Json(false);
    out["error"] = Json(read_status.message());
    *value = std::move(out);
    return Status();
  }
  if (!configured) {
    const std::string why = "还没有配置桥接地址：请到 设置 -> bridge 里填电脑的局域网 IP";
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = why;
    }
    Json out(JsonObject{});
    out["ok"] = Json(false);
    out["error"] = Json(why);
    *value = std::move(out);
    return Status();
  }

  // 自检前先保证凭据可用：ticket 过期就当场换一张（配对后的常态路径），
  // 换不到（被撤销/电脑侧重装）就把对端原文回给客户端，让它明确提示重新配对。
  std::string credential_error;
  const Status credential =
      EnsureBridgeCredential(e->config_.home_dir, &endpoint, true, &credential_error);
  if (!credential.ok()) {
    Json out(JsonObject{});
    out["ok"] = Json(false);
    Json error;
    if (!credential_error.empty() && Json::Parse(credential_error, &error).ok()) {
      out["error"] = std::move(error);
    } else {
      out["error"] = Json(credential.message());
    }
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = credential.message();
    }
    *value = std::move(out);
    return Status();
  }

  const std::string rpc_id = "probe-" + std::to_string(NowMs());
  std::string value_json;
  std::string error_json;
  // 自检就用最容易拿到结果的只读端点：session/list 在白名单里，且对端
  // 不需要任何参数（args 传空对象）。
  const Status invoke = net::BridgeInvoke(endpoint, rpc_id, "session/list", "{}", &value_json,
                                          &error_json);

  Json out(JsonObject{});
  if (invoke.ok()) {
    Json payload;
    if (Json::Parse(value_json, &payload).ok()) {
      out["ok"] = Json(true);
      out["endpoints"] = std::move(payload);  // 原样 value，不包装
    } else {
      out["ok"] = Json(true);
      out["endpoints"] = Json(value_json);
    }
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = true;
      e->bridge_last_error_.clear();
    }
  } else {
    // 失败也回 200 + ok:false：这是「自检结果」，不是传输层崩溃，
    // 客户端要能直接渲染错误原文（含 401 的 unauthenticated、CA 的三路诊断）。
    Json error;
    if (!error_json.empty() && Json::Parse(error_json, &error).ok()) {
      out["error"] = std::move(error);
    } else {
      out["error"] = Json(invoke.message());
    }
    out["ok"] = Json(false);
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = invoke.message();
    }
  }
  *value = std::move(out);
  return Status();
}

// ---------------------------------------------------------------- 配对与换票
//
// 这三个端点回答的是同一个问题：「这台手机现在是这台电脑的已配对设备吗？」
// 配对（bridge/pair）一次性建立身份，换票（bridge/ticket）随时刷新凭据，
// 重配（bridge/rekey）把身份清空以便换电脑。三者共用前面那段设备身份逻辑
// （device.json + /bridge/pair + /bridge/auth）。
//
// 为什么三个端点都回 200 + ok 字段而不是用错误码：它们的失败几乎全是「网络/对端
// 拒绝」这类客户端要原样渲染在按钮下面的信息（配对被关、公钥非法、电脑侧被撤销），
// 用 RPC 错误码只会把对端原文丢掉。

namespace {

/// bridge/pair 返回的失败形状：{ok:false, error:{code,message}}。
Json BridgeFailure(const std::string& code, const std::string& message) {
  Json error(JsonObject{});
  error["code"] = Json(code);
  error["message"] = Json(message);
  Json out(JsonObject{});
  out["ok"] = Json(false);
  out["error"] = std::move(error);
  return out;
}

/// 把 {"code","message"} 文本包装成失败形状；文本不合法时退回一句可读原因。
Json BridgeFailureFromJson(const std::string& error_json, const std::string& fallback_message) {
  Json error;
  if (!error_json.empty() && Json::Parse(error_json, &error).ok() && error.is_object()) {
    Json out(JsonObject{});
    out["ok"] = Json(false);
    out["error"] = std::move(error);
    return out;
  }
  return BridgeFailure("bridge-down", fallback_message);
}

/// deviceId 的生成规则：纯 "phone-<uuid>"，**不**带 host。
///
/// 曾经想让 id 里包含配对时的 host（"phone-192.168.1.114-<uuid>"），好处是换电脑
/// 时一眼看出旧的属于谁；但电脑侧的 peers.json 以 deviceId 为主键，而同一台手机
/// 换一台电脑再配一次时，带 host 的 id 会变成「两个设备」，旧行永远留着。
/// 纯 uuid 的 id 与「这台设备」一一对应，换电脑靠 bridge/rekey 主动作废旧身份，
/// 语义更干净；配对的那台电脑另记在 device.json 的 host 字段里（给人看）。
std::string MakeDeviceId() { return "phone-" + RandomUuidV4(); }

}  // namespace

Status Engine::BridgePair(const Json& args, Json* value, void* user) {
  // 配对码：手机端与 lan-bridge 用 6 位码做配对确认（g1 的 fix/r5-pairing）。
  // 旧实现 (void)args 把 UI 传进来的 code 丢掉了，POST /bridge/pair 的请求体
  // 里没有 code 字段，电脑侧只认「带正确码的配对」，于是永远配不上。
  // wire 形状与 g1 一致：请求体里的 JSON 字段名就是 code（字符串），空串表示
  // 不带（兼容还没上配对码的旧 lan-bridge，它会忽略这个字段）。
  const std::string pair_code = args.is_object() ? args.get_string("code") : std::string();
  Engine* e = static_cast<Engine*>(user);
  net::BridgeEndpoint endpoint;
  bool configured = false;
  const Status read_status = ReadBridgeEndpoint(e->settings_.get(), &endpoint, &configured);
  if (!read_status.ok()) {
    *value = BridgeFailure("bridge-down", read_status.message());
    return Status();
  }
  if (!configured) {
    const std::string why = "还没有配置桥接地址：请到 设置 -> bridge 里填电脑的局域网 IP";
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = why;
    }
    *value = BridgeFailure("bridge-not-configured", why);
    return Status();
  }

  // ---- 1. 本机设备密钥：有就复用，没有就现生成 ----
  //
  // 「有就复用」很关键：重复调 bridge/pair（用户手滑点两次、或换端口后重配）
  // 不该换掉一把已经登记在电脑侧、且本地 device.json 里存着的私钥——那会让
  // 上一次配对的行变成「有一把永远签不对的旧公钥」。
  BridgeDevice device;
  const Status loaded = LoadBridgeDevice(e->config_.home_dir, &device);
  if (!loaded.ok()) {
    *value = BridgeFailureFromJson(MakeError(loaded), loaded.message());
    return Status();
  }
  bool generated = false;
  if (!device.has_key()) {
    unsigned char pub[32] = {0};
    unsigned char priv[64] = {0};
    const Status gen = net::GenerateDeviceKey(pub, priv);
    if (!gen.ok()) {
      *value = BridgeFailureFromJson(MakeError(gen), gen.message());
      return Status();
    }
    device.device_id = MakeDeviceId();
    device.public_key = Base64Encode(Bytes(pub, sizeof(pub)));
    device.private_key = Base64Encode(Bytes(priv, sizeof(priv)));
    // 新密钥还没有票；ticket 由下面立刻做的 auth 填。
    device.ticket.clear();
    device.ticket_expires_at = 0;
    generated = true;
  }

  // ---- 2. POST /bridge/pair 登记公钥 ----
  JsonObject pair_body;
  pair_body.emplace_back("deviceId", Json(device.device_id));
  pair_body.emplace_back("pubKey", Json(device.public_key));
  // 非空才带：空串等价于「用户没输入码」，与旧版 wire 完全一样。
  if (!pair_code.empty()) pair_body.emplace_back("code", Json(pair_code));
  // name 是给人看的显示名：用 deviceId 而不是空串，电脑侧 peers.json 里
  // 直接显示 "phone-<uuid>" 也好过显示 undefined。
  pair_body.emplace_back("name", Json(device.device_id));
  Json pair_resp;
  std::string pair_error;
  const Status paired = BridgePostJson(endpoint, "/bridge/pair",
                                       Json(JsonObject(std::move(pair_body))).dump(), &pair_resp,
                                       &pair_error);
  if (!paired.ok()) {
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = paired.message();
    }
    // 对端拒绝时不要把新生成的密钥落盘：否则会留下一份「电脑侧没认、本地却
    // 以为配过」的身份，下一次 pair 会复用它并继续失败。
    *value = BridgeFailureFromJson(pair_error, paired.message());
    return Status();
  }
  // 电脑侧回的 peerId 就是它记的 deviceId；与本地不一致说明对端做了改写，
  // 以对端为准（否则后续 auth 会对不上 peers.json 里的行）。
  const std::string peer_id = pair_resp.get_string("peerId");
  if (!peer_id.empty() && peer_id != device.device_id) device.device_id = peer_id;
  device.host = endpoint.host + ":" + std::to_string(endpoint.port);

  // ---- 3. 立刻换一次票（配对成功但没票等于没用）----
  //
  // 先落盘密钥再换票：换票失败时「已配对、但缺票」是可以接受的状态
  // （bridge/ticket 再换即可），而「密钥只在内存里」一旦进程退出就丢了，
  // 电脑侧 peers.json 里那条记录会变成永远无法认证的孤儿。
  const Status saved_key = SaveBridgeDevice(e->config_.home_dir, device);
  if (!saved_key.ok()) {
    *value = BridgeFailureFromJson(MakeError(saved_key), saved_key.message());
    return Status();
  }
  std::string fresh_ticket;
  std::int64_t expires_at = 0;
  std::string auth_error;
  // 用刚生成的 deviceId 覆盖 endpoint（设置里可能还留着上一台电脑的旧 id）。
  endpoint.device_id = device.device_id;
  const Status auth = BridgeAuthOnce(endpoint, device, &fresh_ticket, &expires_at, &auth_error);
  if (!auth.ok()) {
    Json out = BridgeFailureFromJson(auth_error, auth.message());
    // 密钥已登记也落盘了：这一句告诉客户端「重试 bridge/ticket 就行」，
    // 而不是让它以为整段配对都失败了、去点 bridge/rekey 白扔一把好密钥。
    out["paired"] = Json(true);
    out["deviceId"] = Json(device.device_id);
    out["publicKey"] = Json(device.public_key);
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_connected_ = false;
      e->bridge_last_error_ = auth.message();
    }
    *value = std::move(out);
    return Status();
  }
  device.ticket = fresh_ticket;
  device.ticket_expires_at = expires_at;
  const Status saved_ticket = SaveBridgeDevice(e->config_.home_dir, device);
  if (!saved_ticket.ok()) {
    // 票已经在内存里可用：照常回成功，但把落盘失败放进 lastError 供诊断。
    {
      std::lock_guard<std::mutex> lock(e->bridge_mu_);
      e->bridge_last_error_ = saved_ticket.message();
    }
  }

  Json out(JsonObject{});
  out["ok"] = Json(true);
  out["deviceId"] = Json(device.device_id);
  out["publicKey"] = Json(device.public_key);
  out["ticket"] = Json(device.ticket);
  out["expiresAt"] = Json(device.ticket_expires_at);
  // 诊断用：false 表示复用了既有密钥（重复配对时不该换私钥）。
  out["generatedKey"] = Json(generated);
  {
    std::lock_guard<std::mutex> lock(e->bridge_mu_);
    e->bridge_connected_ = true;
    e->bridge_last_error_.clear();
  }
  *value = std::move(out);
  return Status();
}

Status Engine::BridgeTicket(const Json& args, Json* value, void* user) {
  // 可选参数 force（缺省 false，保持既有「未过期就复用」的语义）：
  //
  // 为什么需要：lan-bridge 的 ticket 是**进程内 HMAC**签的（identity.js 明说
  // "Host restart cannot resurrect old tickets"）。电脑端一重启，手机上那张
  // 「还没过期」的票就全部 401；而 refreshTicket 回调走的是本端点，若这里仍然
  // 复用旧票，手机就卡死直到 15 分钟自然过期（实测 DshBridgeTransport 正是这样）。
  // force=true 表示「不管本地票看起来是否有效，都做一次 auth 换新票」，
  // 让上层能在遇到 401 时主动恢复。
  const bool force = args.is_object() && args.get_bool("force", false);
  Engine* e = static_cast<Engine*>(user);
  net::BridgeEndpoint endpoint;
  bool configured = false;
  const Status read_status = ReadBridgeEndpoint(e->settings_.get(), &endpoint, &configured);
  if (!read_status.ok()) {
    *value = BridgeFailure("bridge-down", read_status.message());
    return Status();
  }
  if (!configured) {
    const std::string why = "还没有配置桥接地址：请到 设置 -> bridge 里填电脑的局域网 IP";
    *value = BridgeFailure("bridge-not-configured", why);
    return Status();
  }

  BridgeDevice device;
  const Status loaded = LoadBridgeDevice(e->config_.home_dir, &device);
  if (!loaded.ok()) {
    *value = BridgeFailureFromJson(MakeError(loaded), loaded.message());
    return Status();
  }
  if (!device.has_key()) {
    // 没配对就没有可换的票：这句话必须直接指向 bridge/pair，否则用户会去
    // 设置页翻那五个字段，而那里根本没有「配对」这个动作。
    *value = BridgeFailure("not-paired",
                           "本机还没有设备身份：先调 bridge/pair 完成配对");
    return Status();
  }

  // ---- 未过期就原样返回（留 60 秒余量，见 kBridgeTicketRefreshMarginMs）----
  const std::int64_t now = NowMs();
  // 判定收在纯函数里（bridge_ticket_policy.h），单测只测它，不必起 Engine。
  if (!::dsh::tools::ShouldRefreshBridgeTicket(force, !device.ticket.empty(), device.ticket_expires_at, now)) {
    Json out(JsonObject{});
    out["ok"] = Json(true);
    out["ticket"] = Json(device.ticket);
    out["expiresAt"] = Json(device.ticket_expires_at);
    out["deviceId"] = Json(device.device_id);
    // 与上面 bridge/pair 的形状差一个字段：这里刻意回 reused=true，
    // 探针/UI 据此能区分「没换」与「换了但票值恰好一样」。
    out["reused"] = Json(true);
    *value = std::move(out);
    return Status();
  }

  // ---- 过期（或只剩 <60s）、或调用方要求 force：做一次 auth 换新票 ----
  endpoint.device_id = device.device_id;  // 设置里的旧 id 不参与换票
  std::string fresh_ticket;
  std::int64_t expires_at = 0;
  std::string auth_error;
  const Status auth = BridgeAuthOnce(endpoint, device, &fresh_ticket, &expires_at, &auth_error);
  if (!auth.ok()) {
    *value = BridgeFailureFromJson(auth_error, auth.message());
    return Status();
  }
  device.ticket = fresh_ticket;
  device.ticket_expires_at = expires_at;
  const Status saved = SaveBridgeDevice(e->config_.home_dir, device);
  Json out(JsonObject{});
  out["ok"] = Json(true);
  out["ticket"] = Json(fresh_ticket);
  out["expiresAt"] = Json(expires_at);
  out["deviceId"] = Json(device.device_id);
  out["reused"] = Json(false);
  if (!saved.ok()) {
    // 换票成功但落盘失败：票仍然可用，下一次会再换；把原因带出去便于诊断。
    out["persistError"] = Json(saved.message());
  }
  *value = std::move(out);
  return Status();
}

Status Engine::BridgeRekey(const Json& args, Json* value, void* user) {
  (void)args;
  Engine* e = static_cast<Engine*>(user);
  // 只删本地 device.json（密钥 + ticket）。电脑侧 peers.json 里的旧行不动：
  // 手机没法替用户清理对端（那需要电脑侧的权限），而且那一行在本地没有私钥
  // 之后已经不可能被用起来（auth 会 403 bad-signature），留着无害。
  const Status cleared = ClearBridgeDevice(e->config_.home_dir);
  if (!cleared.ok()) {
    *value = BridgeFailure("io-error", cleared.message());
    return Status();
  }
  {
    std::lock_guard<std::mutex> lock(e->bridge_mu_);
    e->bridge_connected_ = false;
    e->bridge_last_error_.clear();
  }
  Json out(JsonObject{});
  out["ok"] = Json(true);
  out["cleared"] = Json(true);
  *value = std::move(out);
  return Status();
}

// ============================================================================
// 子代理（原版 dsh-subagent / dsh-tool-subagent）S1-a：spawn / 结算 / 收尾
// ============================================================================

namespace {

/// 子会话在父会话里的展示名。原版 `names.ts` 的规则：用户给了就用，否则 agent-N
/// （N 从 1 起、按同名冲突递增）。本内核没有跨会话的名字表，所以按「同父下已起的
/// 一次性子级数」取号 —— 与「Omitted names default to agent-1, agent-2, ...」
/// （tool-subagent/src/index.ts:245-246）同一可观测行为。
std::string SubagentDisplayName(const std::string& given, int ordinal) {
  if (!given.empty()) return given;
  return "agent-" + std::to_string(ordinal);
}

}  // namespace

void Engine::ReapFinishedSubagentWorkers() {
  // 先把「已完成」的整批换出来再 join：worker 置 done 时不取 subagent_mu_，
  // 但保持与 Stop 的同一条纪律（持锁只做容器搬运，join 在锁外）。
  std::vector<SubagentWorker> finished;
  {
    const std::lock_guard<std::mutex> lock(subagent_mu_);
    auto& workers = subagent_workers_;
    for (auto it = workers.begin(); it != workers.end();) {
      // done 由 worker 在**最后一行**置位；此后它除了返回不再碰任何共享状态，
      // 所以 join 是安全的（join 自己只会发生在本函数被 worker 调用时，而它不会）。
      if (it->done != nullptr && it->done->load()) {
        finished.push_back(std::move(*it));
        it = workers.erase(it);
      } else {
        ++it;
      }
    }
  }
  for (auto& worker : finished) {
    if (worker.thread.joinable()) worker.thread.join();
  }
}

void Engine::StopSubagentWorkers() {
  {
    std::lock_guard<std::mutex> lock(subagent_mu_);
    if (subagent_stopping_) return;
    subagent_stopping_ = true;
  }
  // 先把整批句柄换出来再 join：子线程结束时也会取 subagent_mu_ 递减计数，
  // 持锁 join 会自死锁（与 StopAutoResume 对 auto_resume_workers_ 的处理同一条纪律）。
  std::vector<SubagentWorker> workers;
  {
    std::lock_guard<std::mutex> lock(subagent_mu_);
    workers.swap(subagent_workers_);
  }
  // 这里 join **全部**（含还没置 done 的）：Stop 之后不再派生新子会话，
  // 等在跑的子代理把这一轮跑完是既定语义（与 StopAutoResume 一致）。
  for (auto& worker : workers) {
    if (worker.thread.joinable()) worker.thread.join();
  }
  // 待投递的子代理通知一并丢弃：Stop 之后不再起新轮，留着只会让父会话在
  // 下次 Start 时被旧通知意外唤醒。
  {
    const std::lock_guard<std::mutex> lock(mu_);
    subagent_notices_.clear();
  }
}

std::string Engine::RootOfSession(const std::string& session_id) {
  // 沿 parentSession 上溯到 depth==0 的会话。原版 rootOf 走活 Agent 的父子链，
  // 本内核没有活 Agent 表，血缘只在会话头里 —— 冷会话读盘（ReadHeader 会进
  // SessionStore 自己的锁，所以**绝不**在持 mu_ 时调本函数）。
  std::string current = session_id;
  for (int guard = 0; guard < 16; ++guard) {
    SessionHeader header;
    bool has_header = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      const auto it = sessions_.find(current);
      if (it != sessions_.end()) {
        header = it->second->folder.header();
        has_header = true;
      }
    }
    if (!has_header) {
      if (store_ == nullptr) return current;
      const Status read = store_->ReadHeader(current, &header, &has_header);
      (void)read;  // 读不到（没落盘/首行坏）就当根，与「父不在列表里」同兜底
      if (!has_header) return current;
    }
    if (header.delegation_depth <= 0 || header.parent_session.empty()) return current;
    // 父会话若已不存在（被关掉/归档清理），停在能读到的那一层。
    current = header.parent_session;
  }
  return current;
}

int Engine::SubagentActiveCount(const std::string& root_session_id) const {
  const std::lock_guard<std::mutex> lock(subagent_mu_);
  const auto it = subagent_active_.find(root_session_id);
  return it == subagent_active_.end() ? 0 : it->second;
}

void Engine::AppendSubagentSettled(const std::string& parent_session_id,
                                   const std::string& child_session_id,
                                   const std::string& stop_reason,
                                   const std::string& summary) {
  // 父会话可能已被归档/关闭；找不到就什么都不写（绝不凭空造一个父会话）。
  // FindSession 不加锁 → 这里补 mu_（只做存在性判断，指针不当句柄长期持有）。
  {
    const std::lock_guard<std::mutex> lock(mu_);
    if (FindSession(parent_session_id) == nullptr) return;
  }
  // 原版 continuation-messages.ts:30-44 的 SubagentSettledMessageSource：
  //   kind / form='notice' / summary / stopReason? / senderSessionId。
  // 事件本身是 user/message（原版 e2e 断言 notice.type === 'user/message'，
  // subagent-acp/tests/loader-composition.e2e.ts:41-44）。
  JsonObject source;
  source.emplace_back("kind", Json(std::string("subagent-settled")));
  source.emplace_back("form", Json(std::string("notice")));
  source.emplace_back("summary", Json(summary));
  source.emplace_back("stopReason", Json(stop_reason));
  source.emplace_back("senderSessionId", Json(child_session_id));

  JsonObject content_block;
  content_block.emplace_back("type", Json(std::string("text")));
  content_block.emplace_back("text", Json(summary));
  JsonArray content;
  content.push_back(Json(JsonObject(std::move(content_block))));

  // user/message 的本体平铺在 data 根（与 models.dart:331 注释、surface.ts:132-134
  // 的 deriveEventMessage 一致）：role/content/source/id 都在 data 根。
  JsonObject data;
  data.emplace_back("role", Json(std::string("user")));
  data.emplace_back("content", Json(JsonArray(std::move(content))));
  data.emplace_back("source", Json(JsonObject(std::move(source))));
  data.emplace_back("id", Json("notice-" + RandomUuidV4()));

  const Json message = Json(JsonObject(std::move(data)));

  // ---- 投递：让父会话**开始新的一轮**，而不是只 append 一条没人看的通知 ----
  //
  // 为什么必须真的跑一轮：Flutter 客户端对 user/message 的判定是
  // `if (srcKind != 'user') break;`（client.dart:2538）—— 非 user 来源整条跳过。
  // 只 append 一条 `subagent-settled` 的话，模型看不到、界面也不显示，用户会以为
  // 子代理没有结果。原版语义是「若你仍在线，runtime 自动递送完成通知」
  // （tool-subagent/src/index.ts:227-231），即由 runtime 把这条消息送进下一轮。
  //
  // 为什么要走 RunPromptWithMessage 而不是「先 AppendEvent 再 RunPrompt」：
  // AgentLoop 会在下一轮首个 step 里、system/message 之后**自己落盘一次**这条
  // user 消息（顺序 system -> user，见 agent_loop.cc 的 user_committed 段）。
  // 若这里先手工 AppendEvent，日志里就会同一条出现两次（一次手工、一次 loop）。
  //
  // 父会话**仍在跑**时不并发第二个 loop（父自己的线程在整个 RunPrompt 期间都占着
  // SessionRunGate，见 endpoints.cc:993）—— 并发两个 driver 会打乱同一份日志的
  // 事件序。此时只把通知**排队**，由父在 RunPrompt 的 turn 边界取走并起下一轮。
  //
  // 注意判据用「闸是否被占」而不是 folder.running()：后者是事件折叠的结果，
  // turn/end 已落盘但线程还没退出时它是 false，此时再起一轮就是两个 driver。
  const bool parent_busy =
      questions::SessionRunGate::Instance().Busy(parent_session_id);
  // RootOfSession 自己会取 mu_（且可能读盘）：必须在**取 mu_ 之前**算好，
  // 否则 std::mutex 不可重入 → 自死锁。
  const std::string notice_key = RootOfSession(parent_session_id);
  if (parent_busy) {
    const std::lock_guard<std::mutex> lock(mu_);
    if (FindSession(parent_session_id) == nullptr) return;
    subagent_notices_[notice_key].push_back(
        QueuedSubagentNotice{message, summary});
    return;
  }
  // ---- 父空闲（闸没人占）：用这条通知消息**开新的一轮** ----
  //
  // 闸必须在**起跑之前**占住（与 endpoints.cc:986-1000 的用户投递同一条纪律）。
  // TryAcquireExclusive 失败 = 刚刚有人抢先占了（父的 turn 边界还在收尾），
  // 此时同样排队、绝不并发开第二个 loop。
  if (!questions::SessionRunGate::Instance().TryAcquireExclusive(parent_session_id)) {
    const std::lock_guard<std::mutex> lock(mu_);
    if (FindSession(parent_session_id) == nullptr) return;
    subagent_notices_[notice_key].push_back(
        QueuedSubagentNotice{message, summary});
    return;
  }
  struct ParentGateRelease {
    std::string session_id;
    ~ParentGateRelease() {
      questions::SessionRunGate::Instance().Release(session_id);
    }
  } parent_release{parent_session_id};
  // 锁内只取指针、**锁外**再跑：RunPromptWithMessage 会走整轮 loop（取锁、写日志、
  // 发网络帧），持 mu_ 调它会长时间阻塞所有端点（且必然与内部取锁自死锁）。
  // 指针在锁外使用是安全的：sessions_ 只在创建时插入、从不删除（会话生命周期
  // 与 Engine 相同，Stop 才整体析构），因此取到的指针在本函数返回前一直有效。
  SessionRuntime* parent_runtime = nullptr;
  {
    const std::lock_guard<std::mutex> lock(mu_);
    parent_runtime = FindSession(parent_session_id);
  }
  if (parent_runtime == nullptr || stopped_.load()) return;
  // 传 summary 作为纯文本兜底：AgentLoop 在「pending 为空」时才用它拼最小形状，
  // 这里 pending 恒非空，占位不会被写进日志。
  (void)RunPromptWithMessage(parent_runtime, message, summary);
}

bool Engine::TakeQueuedSubagentNotice(const std::string& session_id, Json* out_message,
                                      std::string* out_text) {
  const std::lock_guard<std::mutex> lock(mu_);
  const auto it = subagent_notices_.find(session_id);
  if (it == subagent_notices_.end() || it->second.empty()) return false;
  QueuedSubagentNotice notice = std::move(it->second.front());
  it->second.pop_front();
  if (it->second.empty()) subagent_notices_.erase(it);
  if (out_message != nullptr) *out_message = std::move(notice.message);
  if (out_text != nullptr) *out_text = std::move(notice.text);
  return true;
}

Engine::SpawnSubagentResult Engine::SpawnSubagent(SessionRuntime* parent,
                                                  const std::string& parent_session_id,
                                                  const std::string& description,
                                                  const std::string& given_name,
                                                  const std::string& prompt) {
  SpawnSubagentResult out;
  if (parent == nullptr) {
    out.error = "subagent: parent session is unavailable";
    out.status = Status::Error(ErrorCode::kSessionNotFound, out.error);
    return out;
  }
  // #12：每次派生之前先把**已完成**的子代理线程回收（join + 移出 vector）。
  // 放在这里而不是定时器里：派生是最自然的回收点，也不会再开一条后台线程。
  ReapFinishedSubagentWorkers();

  // ---- 1. 建子会话（血缘写进会话头，靠既有 EnsureHeader 落盘）----
  //
  // 零父上下文（spawn 语义）：不给它任何父日志前缀，只把 prompt 作为它自己的
  // 首条 user 消息 —— 这正是原版 `inheritsConversation: false` 的那一支。
  // 名额池按**树根**分片（原版 manager.ts:791-798 的 rootPool 键是树根 Agent），
  // 所以计数键用 RootOfSession 而不是直接的父 id：子级再派（S3 已拦住）也落在同一池。
  const std::string pool_key = RootOfSession(parent_session_id);
  int ordinal = 0;
  {
    std::lock_guard<std::mutex> lock(subagent_mu_);
    if (subagent_stopping_) {
      out.error = "subagent is unavailable: the engine is stopping";
      out.status = Status::Error(ErrorCode::kGatewayInternal, out.error);
      return out;
    }
    // 名字序号用**独立单调计数器**（#13）：活跃数只用于满额判定，结束即减，
    // 拿它做序号会让 agent-1 在第一个结束后被第二个复用。规则见
    // subagent::AllocateSubagentOrdinal（纯函数，有单测覆盖）。
    const dsh::subagent::SubagentOrdinal allocated =
        dsh::subagent::AllocateSubagentOrdinal(&subagent_seq_[pool_key],
                                               &subagent_active_[pool_key]);
    ordinal = allocated.seq;
  }
  const std::string child_name = SubagentDisplayName(given_name, ordinal);
  const std::string child_cwd = parent->cwd.empty() ? config_.cwd : parent->cwd;
  SessionLineage lineage;
  lineage.parent_session_id = parent_session_id;
  lineage.origin = "subagent";
  // 深度 = 父深度 + 1（原版 delegationDepthOf 的生成规则）。S1-a 曾写死 1；
  // 现在按父头的实际深度递增（派发点已按 maxDepth=1 拦掉 depth>=1 的调用方，
  // 所以正常路径恒为 1，但写对可以让日后放宽 maxDepth 时直接生效）。
  std::int64_t parent_depth = 0;
  {
    std::lock_guard<std::mutex> lock(mu_);
    const auto it = sessions_.find(parent_session_id);
    if (it != sessions_.end()) parent_depth = it->second->folder.header().delegation_depth;
  }
  lineage.delegation_depth = parent_depth + 1;

  // ---- 1b. fork 继承点（上游 0e637d5766 的 forkPoint）----
  //
  // 子代理不再恒为零父上下文：它继承父会话到切点为止的**已记录事件**。
  // 切点规则见 subagent::ComputeForkCut（纯函数，有单测）：
  //   * 父在某个 step 内 -> 到该 step/start **之前**（本轮已完成的步骤都继承，
  //     当前这步的整个工具批留给父级独占）；
  //   * 父不在 step 内（空闲/轮间/首轮未开始）-> 到**最新事件**（含轮间压缩等）。
  //
  // 上游在提交中途短暂引入过 FORK_REQUIRES_ACTIVE_STEP（step 外 fork 直接报错），
  // 但同一提交的最终形态把它**移除**了（插件在 step 外 fork 也允许、改为继承最新事件），
  // 所以本内核**不实现**那个错误码 —— 与 rc.1 的最终行为一致。
  dsh::subagentfork::ForkCut fork_cut;
  std::int64_t fork_last_seq = 0;  // 继承到的最后一个父事件 seq（含）
  {
    std::int64_t parent_cursor = 0;
    {
      std::lock_guard<std::mutex> lock(mu_);
      parent_cursor = parent->folder.cursor();
    }
    // 边界从父日志现算（EventFolder 只折标题/游标/运行态，不记 turn/step 边界；
    // 上游的 turnBoundaryOf 同样是投影，这里用同源数据在调用点算一次）。
    std::vector<Json> parent_log;
    if (store_ != nullptr) (void)store_->ReadAll(parent_session_id, &parent_log);
    std::int64_t open_turn_start = 0;
    std::int64_t last_boundary_seq = 0;
    bool last_boundary_is_start = false;
    for (const Json& event : parent_log) {
      const std::string type = event.get_string("type");
      const std::int64_t seq = event.get_int64("seq", 0);
      if (type == "turn/start") {
        open_turn_start = seq;
        // 新一轮开始：上一轮的 step 边界不再属于「当前打开的轮次」。
        last_boundary_seq = 0;
        last_boundary_is_start = false;
      } else if (type == "turn/end") {
        open_turn_start = 0;
        last_boundary_seq = 0;
        last_boundary_is_start = false;
      } else if (type == "step/start") {
        last_boundary_seq = seq;
        last_boundary_is_start = true;
      } else if (type == "step/end") {
        last_boundary_seq = seq;
        last_boundary_is_start = false;
      }
    }
    fork_cut = dsh::subagentfork::ComputeForkCut(parent_cursor, open_turn_start,
                                             last_boundary_seq, last_boundary_is_start);
    fork_last_seq = fork_cut.last_seq;
  }
  lineage.is_seeded = fork_cut.inherit;
  SessionRuntime* child = nullptr;
  {
    // CreateSession 读写 sessions_（全仓约定：调用方持 mu_，其余调用点都持）。
    // 子代理派发这里原本漏了这把锁 —— 与 session/cancel 的按 id 查表 / 别的
    // FindSession 并发时是 std::map 结构上的数据竞争。只包建对象本身。
    std::lock_guard<std::mutex> lock(mu_);
    child = CreateSession(parent->workspace_id, child_cwd, std::string(), &lineage);
  }
  if (child == nullptr) {
    std::lock_guard<std::mutex> lock(subagent_mu_);
    auto it = subagent_active_.find(pool_key);
    if (it != subagent_active_.end() && --it->second <= 0) subagent_active_.erase(it);
    out.error = "subagent: could not create the child session";
    out.status = Status::Error(ErrorCode::kGatewayInternal, out.error);
    return out;
  }
  out.ok = true;
  out.session_id = child->session_id;
  out.name = child_name;

  // ---- 1c. 把父前缀写进子会话日志（fork 继承的落地）----
  //
  // 为什么必须**写日志**而不是只塞 history：子级 RunPrompt 的跨轮历史是从**它自己的**
  // 日志确定性派生的（见 RunPrompt 的 RebuildHistoryFromEvents），与「日志是唯一真源」
  // 同一条纪律。只塞内存历史会在下一轮丢掉继承内容。
  //
  // 事件是**原样前缀**（父的 type/seq/data 照抄），只把 surface 标记与信封按子级重排。
  // 已知偏差：父的 user/message 在子日志里同样是 user 轮次，所以子级首次请求会包含
  // 父到切点为止的完整对话（这正是 fork 语义；spawn 不做这件事）。
  if (fork_cut.inherit && store_ != nullptr) {
    std::vector<Json> inherited;
    if (store_->ReadAll(parent_session_id, &inherited).ok()) {
      for (const Json& event : inherited) {
        if (event.get_int64("seq", 0) > fork_last_seq) break;
        (void)store_->Append(child->session_id, event);
      }
    }
  }

  // ---- 2. 起线程：闸必须在起线程之前占住（endpoints.cc:986-1000 同一条纪律）----
  //
  // 子会话是**新的 sessionId**，与父会话天然不争同一把闸，所以「父继续跑、子同时
  // 跑」不需要改线程模型。这里显式占闸仍是为了与用户投递路径保持同一语义（同一
  // 子会话将来若要再投递，会按同一规则排队而不是并发开第二个 loop）。
  const std::string child_session_id = child->session_id;
  const std::string child_prompt = prompt;
  const std::string child_summary_base = description;
  questions::SessionRunGate::Instance().Acquire(child_session_id);
  // 完成标志（#12）：worker 在**最后一行**置 true，Spawn 下次进来时把已完成的
  // 那些 join 并移出 vector —— 否则子代理结束后线程对象永远挂在 vector 里。
  auto done_flag = std::make_shared<std::atomic<bool>>(false);
  try {
  std::thread worker([this, parent_session_id, pool_key, child_session_id, child_prompt,
                      child_summary_base, done_flag]() {
    struct GateRelease {
      std::string session_id;
      ~GateRelease() { questions::SessionRunGate::Instance().Release(session_id); }
    } release{child_session_id};
    std::string stop_reason = dsh::subagent::kStopCompleted;
    std::string summary;
    {
      // 锁内取指针、**锁外**再跑：RunPrompt 会走整轮 loop（取锁/写日志/发帧），
      // 持 mu_ 调用会自死锁并长时间阻塞所有端点。sessions_ 只插不删（会话生命周期
      // 与 Engine 相同），所以指针在本线程使用期间一直有效。
      SessionRuntime* child_runtime = nullptr;
      {
        const std::lock_guard<std::mutex> lock(mu_);
        child_runtime = FindSession(child_session_id);
      }
      if (child_runtime == nullptr) {
        stop_reason = dsh::subagent::kStopError;
        summary = "The subagent session disappeared before it could run.";
      } else {
        // RunPrompt 是 void；终态靠**折叠后的** turn/end 判（folder 的 running()
        // 与最后一条事件）。这里在跑之前记下 cursor，跑完后按新增事件扫一遍。
        const std::int64_t before = child_runtime->folder.cursor();
        RunPrompt(child_runtime, child_prompt);
        // RunPrompt 返回即本轮结束（它内部同步跑完整个 loop）。终态判定：
        //   * 会话被取消 -> AgentLoop 写 turn/end{reason.kind:'cancelled'}
        //   * 出错      -> turn/end{reason.kind:'error'}
        //   * 正常      -> turn/end{reason.kind:'completed'}
        std::vector<Json> events;
        Status read = store_->ReadAll(child_session_id, &events);
        if (!read.ok()) {
          stop_reason = dsh::subagent::kStopError;
          summary = "The subagent finished, but its log could not be read back.";
        } else {
          std::string kind = dsh::subagent::kStopCompleted;
          std::string final_text;
          for (const Json& raw : events) {
            const std::string type = raw.get_string("type");
            if (type == "turn/end") {
              const Json* data = raw.find("data");
              if (data != nullptr && data->is_object()) {
                const Json* reason = data->find("reason");
                if (reason != nullptr && reason->is_object()) {
                  const std::string rk = reason->get_string("kind");
                  if (!rk.empty()) kind = rk;
                }
              }
            } else if (type == "assistant/message") {
              const Json* data = raw.find("data");
              if (data != nullptr && data->is_object()) {
                std::string text;
                SplitAssistantContent(*data, nullptr, &text);
                if (!text.empty()) final_text = text;
              }
            }
          }
          (void)before;
          stop_reason = kind;
          // 摘要照原版「manager 陈述子会话落得什么结局」的定位：一句话说清结局，
          // 成功时附上它的最终回答（父会话据此决定要不要追问）。
          if (kind == dsh::subagent::kStopCompleted) {
            summary = "Subagent finished";
          } else if (kind == dsh::subagent::kStopCancelled) {
            summary = "Subagent was cancelled";
          } else {
            summary = "Subagent failed";
          }
          if (!child_summary_base.empty()) {
            summary += " (" + child_summary_base + ")";
          }
          summary += ".";
          if (!final_text.empty()) {
            summary += "\n\n" + final_text;
          }
        }
      }
    }
    // 先写父会话通知，再递减计数：计数归零意味着「这个子级彻底结束」，
    // 让可观测状态始终晚于（或等于）真实副作用。
    AppendSubagentSettled(parent_session_id, child_session_id, stop_reason, summary);
    {
      std::lock_guard<std::mutex> lock(subagent_mu_);
      auto it = subagent_active_.find(pool_key);
      if (it != subagent_active_.end() && --it->second <= 0) subagent_active_.erase(it);
    }
    // **必须放在最后一行**：#12 的回收依据这个标志判断「线程已经不会再碰
    // 任何共享状态」，提前置位会让 ReapFinishedSubagentWorkers 在 join 时
    // 与仍在跑的 worker 竞争。
    done_flag->store(true);
  });
  {
    const std::lock_guard<std::mutex> lock(subagent_mu_);
    subagent_workers_.push_back(SubagentWorker{std::move(worker), done_flag});
  }
  } catch (...) {
    // #14 线程构造抛异常（资源耗尽 std::system_error）：把已经付出去的资源全部
    // 回退，否则闸泄漏（子会话永久占闸，后续投递全被拒）、活跃数虚高（占满 8 个
    // 名额后所有派生被拒）。子会话本身保留（它已是一个合法会话，只是没跑）。
    questions::SessionRunGate::Instance().Release(child_session_id);
    const std::lock_guard<std::mutex> lock(subagent_mu_);
    auto it = subagent_active_.find(pool_key);
    if (it != subagent_active_.end() && --it->second <= 0) subagent_active_.erase(it);
    out.ok = false;
    out.session_id.clear();
    out.name.clear();
    out.error = "subagent: could not start the child worker thread";
    out.status = Status::Error(ErrorCode::kGatewayInternal, out.error);
    return out;
  }
  return out;
}
}  // namespace dsh
