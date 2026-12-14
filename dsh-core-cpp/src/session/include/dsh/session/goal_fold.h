// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/goal_fold.h —— 目标（goal）的事件溯源折叠。
//
// 为什么要有这个文件：本内核原先只把目标状态存在旁路文件 `$DSH_HOME/goals.json`
// 里（agent_ops.cc 的历史实现），目标是**唯一**不走会话日志的状态。后果是会话
// 导出/搬移（bridge/import）只带 jsonl、不带 goals.json，目标就丢了；也没法
// 回放"目标何时被谁改成什么"。
//
// 原版是事件溯源的，本文件逐条对齐它的纯折叠部分（不含 cordis Service）：
//   * 事件与载荷形状 ....... dsh-goal/src/domain.ts:24-44（GoalSnapshotChangeMeta /
//                            GoalClearChangeMeta）、:61-68（SessionEventMap 注册
//                            'goal/change'）、:46-53（GoalMessageSource）
//   * 严格解码 + 转移校验 ... dsh-goal/src/fold.ts:134-172（decodeGoalChange）、
//                            :186-197（requireSameDefinition / requireNextRevision）、
//                            :199-253（validateSnapshotTransition）
//   * 折叠状态与应用 ....... dsh-goal/src/fold.ts:27-34（GoalFoldState）、
//                            :271-306（applyGoalChange）、:313-332（applyGoalEvent）、
//                            :339-348（foldGoal）
//   * 投影值形状 ........... dsh-goal/src/types.ts:89-99（GoalView）、:107-116
//                            （GoalProjection）、:118-126（GoalProjectionState）、
//                            :128-138（SessionProjectionMap 的 'goal' 键）
//   * 事件名注册 ........... dsh-session/src/known-event-types.ts:41（'goal/change'）
//   * v0 载荷清单 ......... dsh-session-format-v0-to-v1/src/dispositions.ts:61-64
//                            （required: kind/version/operation；optional: goal/
//                             roundsStarted/createdAt/updatedAt/cleared/clearedAt）
//   * v0->v1 迁移 ......... dsh-session-format-v1-to-v2/src/migration.ts:428-448
//                            （旧格式把 change 塞在 user/message 的 source.change 里，
//                             迁移器把它拆成独立的 'goal/change' 事件）
//
// surfaceOp：'goal/change' **不是**表面事件（surface.ts:50-56 的五种里没有它），
// 所以落盘时不得带 surfaceOp（types.ts:525-528 的 `surfaceOp?: never`）。
//
// 与原版的两处**有意偏差**（读侧兼容，必须写在这里，禁止扩散）：
//   D1 迁移基线：原版有 session-format-v0-to-v1 / v1-to-v2 迁移器把旧日志补齐，
//      本内核没有迁移器。为了让升级前就存在的 goals.json 记录能进入事件流，
//      允许一条"基线 create"：state 里还没有目标时，create 接受 revision>=1、
//      roundsStarted>=0（原版 fold.ts:289-294 要求 revision===1 && roundsStarted===0
//      && phase==='active'）。之后所有转移仍按原版严格校验（revision+1 等）。
//   D2 无变更期的续跑消息：本内核在 goal/change 上线之前就已经往日志里写过
//      source.kind==='goal' 的 user/message（engine.cc 的续跑提示），它们前面没有
//      create。fold 在**见到第一条 goal/change 之前**忽略 goal 来源的 user/message，
//      否则任何旧会话的历史都会整段判失败（原版 fold.ts:321-331 会抛
//      "requires a current goal"）。见到 change 之后一律严格。
#pragma once

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {

/// 目标变更操作的闭集（domain.ts:14-21 的 GoalOperation）。
inline constexpr const char* kGoalOperations[] = {
    "create", "edit", "pause", "resume", "complete", "block", "clear"};

/// blockedReason.code 的形态判定：lower-kebab-case（fold.ts:77 的正则
/// /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/）。
///
/// 为什么导出来：同一个判定在两处要用 —— 折叠侧解码 goal/change 的
/// blockedReason（fold.ts:73-85）与端点侧校验 block 请求的 reason
/// （index.ts:219-233 的 resolveBlockReason）。两处各写一份必然漂移，所以只有
/// 一份实现（goal_fold.cc），端点侧直接调它。
/// @param text 候选 code。
/// @returns 合形态为 true。
bool IsGoalBlockReasonCode(std::string_view text);

/// 一次 goal/change 的折叠累加器（fold.ts:27-34 的 GoalFoldState）。
///
/// goal 用 Json 原样承载 GoalSnapshot（id/revision/objective/phase/maxGoalRounds
/// 以及仅 blocked 时出现的 blockedReason），避免在 C++ 里再造一套结构体后又
/// 与 wire 形状漂移。
struct GoalFoldState {
  /// 当前目标（GoalSnapshot）；没有目标时 has_goal=false。
  bool has_goal = false;
  Json goal;
  /// 已获准的续跑轮次（fold.ts:321-331 只在 goal 来源 user/message 上推进）。
  std::int64_t rounds_started = 0;
  bool has_created_at = false;
  std::int64_t created_at = 0;
  bool has_updated_at = false;
  std::int64_t updated_at = 0;
  /// 最近一次变更的 CAS 引用（clear 墓碑也写这里，fold.ts:260-264、:286）。
  bool has_last_ref = false;
  Json last_ref;
  /// 本会话里出现过的 goal id（fold.ts:33、:292 拒绝 id 复用）。
  std::vector<std::string> seen_goal_ids;
  /// 是否已经见过第一条 goal/change（见头注释 D2）。
  bool saw_change = false;
};

/// 严格解码并应用一条事件（fold.ts:313-332 的 applyGoalEvent）。
///
/// 只认两种事件：
///   * 'goal/change'：载荷整块解码后做转移校验并落地；
///   * 'user/message'：data 本体就是 message（surface.ts:132-134），其
///     source.kind==='goal' 时推进 rounds_started（fold.ts:321-331）。
/// 其余事件一律忽略（返回成功、状态不变）。
/// @param event 一条会话事件（{type,seq,time,data}）。
/// @param state 累加器；失败时不保证回滚（原版也是"首个失败即整段失败"）。
/// @returns 失败时 message 是原版那条校验错误的中文/英文说明（带 seq 由调用方补）。
Status ApplyGoalEventToFold(const Json& event, GoalFoldState* state);

/// 折叠整段会话日志（fold.ts:339-348 的 foldGoal）。
/// @param events store_->ReadAll 的原样输出。
/// @param state 输出：折叠结果。
/// @returns 首个严格校验失败的错误；成功即整段合法。
Status FoldGoalEvents(const std::vector<Json>& events, GoalFoldState* state);

/// 折叠结果 -> 投影值（types.ts:107-116 的 GoalProjection | null）。
///
/// 没有当前目标（从未 create 或已 clear）时返回 JSON null —— 原版投影的"无目标"
/// 就是 null，不是 undefined（types.ts:128-138 的注释）。
/// 有目标时形状：{goal:{id,revision,objective,phase,maxGoalRounds[,blockedReason]},
///               roundsStarted, createdAt, updatedAt}。
Json GoalProjectionOf(const GoalFoldState& state);

/// 折叠结果 -> 进程内激活判定（原版 GoalActivation：'armed' | 'disarmed'）。
///
/// 原版把它存在进程内（dsh-goal/src/index.ts:485-514 的 setActivation），由 create/
/// resume 置 armed、pause/complete/block/agent-error/轮次耗尽置 disarmed（types.ts:71-72
/// 声明，types.ts:97-99 明确「永远不落盘」）。本内核没有那份运行时状态，改为从持久
/// 状态推导同一个判据：
///
///   armed    <=> phase == "active" 且 roundsStarted < maxGoalRounds
///   disarmed <=> 其余全部（paused / complete / blocked / 轮次耗尽）
///
/// 与 goal-round-driver 的 drive()（dsh-goal-round-driver/src/index.ts:172-188：
/// drivable(goal) 且 roundsStarted < maxGoalRounds 才排队下一轮）同构。
/// @returns "armed" 或 "disarmed"（静态字符串）。
const char* GoalActivationOf(const GoalFoldState& state);

/// 折叠结果 -> wire 视图（原版 GoalView：dsh-goal/src/types.ts:89-99，共 10 个字段）。
///
/// 组成 = GoalSnapshot 的 6 个字段 + roundsStarted / createdAt / updatedAt +
/// activation。没有当前目标时返回 JSON null —— 原版投影的「无目标」就是 null
/// （types.ts:128-138 的注释），不是 undefined。
/// @param activation 由调用方给（见 GoalActivationOf；单独传是为了让端点能把
///        进程内状态与持久状态分开标注）。
Json GoalViewOf(const GoalFoldState& state, const char* activation);

}  // namespace dsh
