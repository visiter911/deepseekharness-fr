// fork 继承切点：见 include/dsh/subagentfork/fork_cut.h 的口径。

#include "dsh/subagentfork/fork_cut.h"

namespace dsh {
namespace subagentfork {

ForkCut ComputeForkCut(std::int64_t parent_cursor, std::int64_t open_turn_start_seq,
                       std::int64_t last_step_boundary_seq,
                       bool last_step_boundary_is_start) {
  ForkCut cut;
  // 父在 step 内：有 step/start，且它开在当前 turn/start 之后（上游 inStep）。
  const bool in_step = open_turn_start_seq > 0 && last_step_boundary_is_start &&
                       last_step_boundary_seq > open_turn_start_seq;
  const std::int64_t end = in_step ? last_step_boundary_seq : parent_cursor;
  // 上游 `end === 0 ? null : SessionSeq(end - 1)`：只有「一条事件都没有」才不继承；
  // end==1 时 last_seq 就是 0（继承到第 0 条之后=空前缀，与不继承等价，交回调用方处理）。
  if (end <= 0) return cut;      // 一个事件都没有：新子级
  cut.inherit = true;
  cut.last_seq = end - 1;        // 含式上界 = end 的前一条
  return cut;
}

}  // namespace subagentfork
}  // namespace dsh
