// SPDX-License-Identifier: Apache-2.0
// src/actioncards/include/dsh/actioncards/kind.h —— 动作种类（kind）注册表与 propose_action 工具。
//
// 原版位置：node_modules/@deepseek-ai/dsh-action-cards/src/index.ts（全 455 行）
//   Config                       :18-23   queuedMessageLimit（默认 2）
//   DISMISS / DERIVED_PHASES /   :30-34   'dismiss'、['replaced']、['dismissed','replaced']
//     FINAL_PHASES               :35-37   SKILL_TOOL='skill'
//   ActionCardError              :65      HarnessError 子类（工具失败身份）
//   ActionCardVerb               :68-73   global? / writes?
//   ActionCardKind<Details>      :79-127  action/skill/invitation/details/verbs/
//                                         openPhases?/statusGuidance?/statusFields?/
//                                         dismissal?/reconcile?/act
//   ownEntry                     :148-150 只认自有条目（浏览器给的 'toString' 不落到原型链）
//   issuesOf                     :156-158 'Invalid details: <path>: <msg>; ...'
//   ActionCards.register         :270-306 重复 action 报错；卸载后进 retired
//   ActionCards.record           :314-320 派生的 phase 不许记录
//   ActionCards.view             :327-329
//   ActionCards.act              :341-353 @Remote（见 endpoints.h）
//   dismiss / perform            :381-407 共享检查 + 记录 dismissed
//   declares                     :413-417
//   propose                      :419-448 全部拒绝分支与文案（逐字）
//
// 与原版的**两处能力性偏差**（都写在这里，禁止扩散，探针/报告要引用）：
//   D1 skill 门禁：原版 `declares(agent)` 要求「本轮加载过某个已注册 kind 的 skill」，
//      `loaded` 由 'tools/result' 里 name==='skill' 的成功结果累积（index.ts:216-232）。
//      本内核**没有 skill 工具**（全树 tools 表里没有 skill 声明），也没有
//      agents.turnBoundaryOf 这类 turn 边界服务，所以这份「本轮加载」状态无从产生。
//      门禁因此退化成「注册表非空」：Declares() 只要有一个 kind 就为真。
//      后果：本内核目前**零 kind**，propose_action 不会被声明 —— 与原版「零 kind 时
//      declares 恒 false」的结果一致，所以这条退化在当前状态下不改变任何可见行为。
//   D2 参数校验的实现代替品：原版 details 是 zod 的 ZodType<Details>；C++ 没有 zod，
//      这里换成 DetailsValidator（safeParse 的等价：返回 false 并给原版口径的
//      'Invalid details: …' 文案，index.ts:156-158）。语义一致，形态不同。
#pragma once

#include <functional>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "dsh/actioncards/types.h"
#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace actioncards {

/// 部署可调的卡片上限（原版 index.ts:18-23 的 Config）。
inline constexpr std::int64_t kDefaultQueuedMessageLimit = 2;

/// 用户动作里共享的那一个动词（原版 index.ts:30 的 DISMISS）。
inline constexpr const char* kDismiss = "dismiss";

/// 由日志推导、**不许记录**的 phase（原版 index.ts:32 的 DERIVED_PHASES）。
inline constexpr const char* kPhaseReplaced = "replaced";

/// 之后任何用户动作都改不动卡片的 phase（原版 index.ts:34 的 FINAL_PHASES）。
inline constexpr const char* kPhaseDismissed = "dismissed";

/// 工具失败的身份（原版 index.ts:65 的 ActionCardError extends HarnessError）。
/// name 是错误类名、code 是稳定码 —— 与本内核其它 HarnessError 身份同形
/// （agent_loop.cc 的 ToolErrorIdentity）；落到 tool/result 的 data.error。
inline constexpr const char* kActionCardErrorName = "ActionCardError";

/// 一个用户动作的共享检查（原版 index.ts:68-73 的 ActionCardVerb）。
struct Verb {
  /// 连接必须持有全局 Remote 访问（同 profile 改动）。
  bool global = false;
  /// 会话沙箱为只读时拒绝。
  bool writes = false;
};

/// details 校验（原版 ZodType<Details>.safeParse 的等价物）。
/// @param details 模型给的 details（必为 JSON 对象）
/// @param error 失败时写入原版口径文案（'Invalid details: …'）
/// @returns 通过为 true。
using DetailsValidator = std::function<bool(const Fields& details, std::string* error)>;

/// 记录一条决定所需的最小事件写口（原版 appendPluginRecord 的等价物；
/// 见 dsh-session/src/index.ts:498-504）。
/// @param decision_record 形状 {callId,action,phase[,data]} 的决策本体
/// @returns 失败时不记录，调用方把动作降级成 refused。
using DecisionRecorder = std::function<Status(const Decision& decision)>;

/// 一个 kind 的宿主侧实现（原版 index.ts:79-127 的 ActionCardKind）。
struct Kind {
  /// propose_action 的 action 参数取值（原版 :81）。
  std::string action;
  /// 提议它的 skill 名（原版 :83）。本内核没有 skill 工具，仅作登记信息（见 D1）。
  std::string skill;
  /// 受理后工具结果里给模型的那句邀请（原版 :88-92，逐字用用户语言）。
  std::string invitation;
  /// 校验 details（原版 :91）。
  DetailsValidator details;
  /// dismiss 之外的用户动作及其共享检查（原版 :93）。
  std::map<std::string, Verb> verbs;
  /// 仍然提供动作的已记录 phase（原版 :95）；缺省空。
  std::vector<std::string> open_phases;
  /// 状态通告追加的句子（原版 :97）。本内核暂无 pre-step 通告通道，仅登记。
  std::string status_guidance;
  /// 状态通告上报的 data 字段（原版 :99）；缺省表示全部。
  std::optional<std::vector<std::string>> status_fields;
  /// 记录 dismissal 时的 data（原版 :106）。
  std::function<std::optional<Fields>(const Proposal&, const std::optional<Fields>&)> dismissal;
  /// 与外部状态对账（原版 :116）。本内核没有外部状态服务，留空即可。
  std::function<Status(const Proposal&)> reconcile;
  /// 执行一个用户动作（原版 :126）。
  std::function<Result(const Proposal&, const std::string& verb,
                       const std::optional<Fields>& payload)> act;
};

/// kind 注册表（原版 ActionCards 的服务半边；本内核没有 cordis 服务，故为纯登记表）。
///
/// 线程约定：Register/Unregister 只在装配期调用；Lookup/Declares 可能在 WS 线程
/// （act 端点）读，全部走同一把内部锁。
class KindRegistry final {
 public:
  static KindRegistry& Instance();

  KindRegistry(const KindRegistry&) = delete;
  KindRegistry& operator=(const KindRegistry&) = delete;

  /// 登记一个 kind（原版 index.ts:297-305）。同一 action 重复登记按原版报错。
  /// @returns 失败时 message 逐字照原版 'action-cards: action "<x>" is already registered'。
  Status Register(Kind kind);

  /// 注销（原版卸载时把 action 挪进 retired，见 index.ts:300-303）。
  /// @returns 是否真的注销了一个已登记的 kind。
  bool Unregister(const std::string& action);

  /// @returns 已登记的 kind；不存在时 nullptr（原版 kinds.get）。
  /// @param out 拷贝一份（调用方不持锁操作）。
  bool Lookup(const std::string& action, Kind* out) const;

  /// @returns 注册表非空（原版 declares(agent) 的等价物，见 D1）。
  bool Declares() const;

  /// @returns 已登记的 action 名（按登记顺序），供原版 ACTION_CARD_UNKNOWN 文案拼串。
  std::vector<std::string> Actions() const;

  /// @returns 该 action 是否**曾经**登记过（原版 retired 集合，index.ts:170）。
  bool WasRegistered(const std::string& action) const;

  /// 清空（探针/引擎停止用）。
  void Clear();

 private:
  KindRegistry() = default;

  mutable std::mutex mutex_;
  std::map<std::string, Kind> kinds_;
  std::map<std::string, bool> retired_;
};

/// propose_action 的工具声明（原版 index.ts:196-215 的 defineTool 声明面）。
///
/// schema 逐字照原版四参（:199-204）：
///   action  required 'Action name from the skill.'
///   title   required 'Card title.'
///   brief   required 'What the action does, in the user\'s language.'
///   details required object 'Fields the skill lists for this action.'
/// description 逐字 :198。
/// 形状是 OpenAI function（{type:'function',function:{name,description,parameters}}），
/// 与 engine.cc 其它工具声明同形（本内核的 list_tools 只认这一种）。
Json ProposeActionDeclaration();

/// 一次 propose_action 调用（原版 index.ts:419-448 的 propose）。
///
/// @param session_id 发起调用的会话（原版 exec.agent 的归属）
/// @param args 工具参数（四键）
/// @param current_turn 本轮 turn 号（调用方从日志派生，见 tool.cc 的 DeriveCurrentTurn）
/// @param admitted_turn 投影里「最近受理的提案所在轮」，没有则 -1
/// @param queued 仍在后续轮次里的用户消息数（投影的 state.queued）
/// @param accepted_turn 本会话已受理但结果还没失败的那个轮次，没有则 -1
/// @param origin 会话头 origin（'subagent' 时不是活根）
/// @param value 成功时写入 {action, title, invitation}（原版 :447）；失败时不改动。
/// @returns 失败时 Status 带原版错误身份 {name:'ActionCardError', code:'ACTION_CARD_*'}
///          与逐字文案（agent_loop.cc 的 IdentityFromDetails 会把它写进 data.error）。
Status RunPropose(const std::string& session_id, const Json& args, std::int64_t current_turn,
                  std::int64_t admitted_turn, std::int64_t queued, std::int64_t accepted_turn,
                  const std::string& origin, Json* value);

}  // namespace actioncards
}  // namespace dsh
