// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/surface_fold.h —— surface 折叠（nodes + replace 遮蔽）。
//
// 原版依据（逐条对齐，行号为 dsh-session/src/surface.ts）：
//   * :50-56   SURFACE_EVENT_TYPES —— 五种会产生模型可见消息的事件类型；
//   * :72-76   isSurfaceEvent —— type 命中且 surfaceOp !== undefined；
//   * :102-106 isReplacementSurfaceEvent —— replace 是「遮蔽既有表面区间」；
//   * :277-287 折叠状态 nodes（SessionSeq 数组，模型可见序）；
//   * :413-434 replacementRange —— startSeq/endSeq 必须都在**当前** surface 上，
//              且 start 的下标不得晚于 end；
//   * :568-591 applySurfacePlan —— append 是 nodes.push_back，replace 是
//              nodes.splice(startIdx, endIdx-startIdx+1, seq)：把整段被遮蔽节点
//              **从表面里删掉**，只留这一条新节点；
//   * :600-615 foldSurface —— 从零重放整份日志得到 nodes；
//   * :329-365 assertSourceEventReferences —— sourceEventSeqs 必须是更早的、
//              不重复的 seq 数组，且 replace 时必须覆盖全部被遮蔽节点；
//   * :454-483 assertToolResultRewrite —— tool/result 的替换只能改 content；
//   * :485-504 assertSystemHeadRewrite —— 节点 0 是系统提示时只允许被
//              「恰好覆盖该节点的 system/message」重写。
//
// 与原版的两处**有意偏离**（读侧可用性，见 task-57 的教训：不能因为一条坏
// 元数据让整段历史消失）：
//   1. allow_missing_surface_op=true（默认）：旧内核落盘的日志里五种表面事件
//      都没有 surfaceOp，此时按 append 处理（原版走迁移器补齐，本内核没有迁移器）；
//   2. degrade_invalid_replace=true（默认）：一条非法的 replace（区间对不上 nodes、
//      区间次序反了、sourceEventSeqs 缺项等）**降级为该节点的 append** 并记进
//      degraded 列表，而不是像原版那样抛错让整份日志不可读。严格模式
//      （两个开关都 false）逐条等于原版：返回 Status 错误，message 也照抄原版。
//
// 需要严格等价原版时传 SurfaceFoldOptions{false, false}。
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {

/// 一次已经落地的 replace（原版 SurfaceFoldReplacement）。
struct SurfaceReplace {
  /// 执行替换的事件 seq（新节点）。
  std::int64_t seq = 0;
  /// surfaceOp.startSeq / endSeq，原样保留给上层核对。
  std::int64_t start = 0;
  std::int64_t end = 0;
  /// 被遮蔽的节点 seq，按表面顺序（含首尾，等于原版的 shadowedSeqs）。
  std::vector<std::int64_t> shadowed_seqs;
};

/// 一条被**降级为 append** 的非法 replace（只有兼容模式会产生）。
struct SurfaceFoldDegraded {
  /// 该事件的有效 seq。
  std::int64_t seq = 0;
  /// 原版在这种情况下会抛出的错误文本（这里只记原因）。
  std::string reason;
  /// 遮蔽是否仍然生效。
  ///   * true  —— 区间合法、只是 sourceEventSeqs 引用不全（审计瑕疵），
  ///     遮蔽照做（startSeq/endSeq 已唯一确定范围），只记下来；
  ///   * false —— 该节点被按 append 收下，没有遮蔽任何东西。
  bool shadow_applied = false;
};

/// 折叠策略。默认两个开关都开＝本内核读侧口径；都关＝原版严格口径。
struct SurfaceFoldOptions {
  /// 表面事件缺少 surfaceOp 时是否视同 append（旧日志兼容，task-57 的底线）。
  bool allow_missing_surface_op = true;
  /// 非法 replace 是否降级为 append（而不是整份日志失败）。
  bool degrade_invalid_replace = true;
};

/// 折叠结果（原版 SurfaceFoldResult 的等价物，外加 events 下标）。
struct SurfaceFoldResult {
  /// 当前模型可见的节点 seq，按模型可见序（原版 nodes）。
  std::vector<std::int64_t> nodes;
  /// 与 nodes 一一对应的 events 下标，供调用方直接取事件本体。
  std::vector<std::size_t> node_indices;
  /// 本次折叠发生的 replace，按日志顺序。
  std::vector<SurfaceReplace> replacements;
  /// 被降级的非法 replace（严格模式下恒为空，因为那时直接返回错误）。
  std::vector<SurfaceFoldDegraded> degraded;
  /// events[i] 的有效 seq（信封里有合法的非负整数 seq 就用它，否则用下标 i）。
  std::vector<std::int64_t> seqs;
};

/// 是否是五种「会产生模型可见消息」的事件类型（surface.ts:50-56）。
/// @param type 事件类型字符串。
/// @returns 是否 surface-eligible。
bool IsSurfaceEventType(const std::string& type);

/// 从零重放整份日志，折叠出当前 surface。
/// @param events 会话事件（按日志顺序；seq 合法时用信封 seq，否则用下标）。
/// @param options 折叠策略（见 SurfaceFoldOptions）。
/// @param out 成功时写入折叠结果；失败时不改动。
/// @returns 严格模式下遇到非法元数据时返回 kArgumentsInvalid，message 照抄原版；
///          兼容模式下只有底层不可恢复的情形才会失败。
Status FoldSurface(const std::vector<Json>& events, const SurfaceFoldOptions& options,
                   SurfaceFoldResult* out);

/// 兼容模式的便捷重载（本内核读侧默认口径）。
Status FoldSurface(const std::vector<Json>& events, SurfaceFoldResult* out);

}  // namespace dsh