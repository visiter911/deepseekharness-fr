#pragma once

// fork 继承切点（0.4.0-rc.1 P3，上游 0e637d5766 的 SubagentManager.forkPoint）。
//
// 上游最终形态（该提交中途引入过 FORK_REQUIRES_ACTIVE_STEP，**随即在同一提交里移除**，
// 改为允许在 step 外 fork —— 所以本内核不实现那个错误码）：
//   const { openTurnStartSeq, lastStepBoundary: step } = turnBoundaryOf(session)
//   const inStep = openTurnStartSeq !== null && step?.kind === 'start' && step.seq > openTurnStartSeq
//   const end = inStep ? step.seq : session.seq
//   return end === 0 ? null : SessionSeq(end - 1)
//
// 语义：
//   * 父在 step 内：子级继承到该 step/start **之前**（本轮已完成的步骤都继承，
//     当前这步的整个工具批留给父级独占）；
//   * 父不在 step 内（空闲/轮间/首轮未开始）：继承到**最新事件**（含轮间压缩等）；
//   * 一个事件都没有：不继承（新子级）。

#include <cstdint>

namespace dsh {
namespace subagentfork {

/// fork 的继承点。
struct ForkCut {
  /// 是否继承（false = 全新子级，零父上下文）。
  bool inherit = false;
  /// 继承到的**最后一个事件的 seq**（含）；inherit 为 false 时无意义（恒 0）。
  std::int64_t last_seq = 0;
};

/// 计算 fork 的继承点。
/// @param parent_cursor           父会话折叠器游标（= 最新事件的 seq；0 = 没有事件）。
/// @param open_turn_start_seq     当前打开的 turn/start 的 seq；0 = 没有打开的轮次。
/// @param last_step_boundary_seq  最近一条 step 边界（step/start 或 step/end）的 seq。
/// @param last_step_boundary_is_start 该边界是 step/start 吗（否则是 step/end）。
ForkCut ComputeForkCut(std::int64_t parent_cursor, std::int64_t open_turn_start_seq,
                       std::int64_t last_step_boundary_seq,
                       bool last_step_boundary_is_start);

}  // namespace subagentfork
}  // namespace dsh
