// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/inbox.h —— 0.4 rc.1 agent inbox 的纯函数层。
//
// 对照上游 dsh-v0.4.0-rc.1 packages/core/agent-loop/src/inbox.ts：
//   * inboxProjectionDefinition（:94-129）—— agent/inbox/spliced 的折叠、
//     step/start 清 pending claim、turn/end 结算 claim、session/end-seed 清 claim；
//   * wire.view（:124-127）= queues {next-turn, next-step}（claim 不进 wire）；
//   * ReactLoopInbox.mutate（:280-317）—— splice 的归一化（负 start 从尾算、越界夹取）、
//     outcome:'canceled' 的语义（discardRemoved）。
// 本内核把「折叠」和「变更」拆成纯函数：Engine 的 InboxSplice/InboxClaim 负责落盘
// agent/inbox/spliced 事件（日志是唯一真源；状态由 EventFolder 折叠事件得到）。
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {

/// inbox 折叠状态（原版 InboxProjectionState）：
///   queues —— 两个待发队列（wire 只暴露这两个）；
///   claim  —— 已从队列领走、等待 step 开跑的批次（原版 claim.pending / claim.interrupted）。
struct InboxState {
  std::vector<Json> next_turn;
  std::vector<Json> next_step;
  std::vector<Json> claim_pending;
  std::vector<Json> claim_interrupted;
};

/// 把一条事件折进 inbox 状态（原版 inboxProjectionDefinition.apply）：
///   agent/inbox/spliced / step/start / turn/end / session/end-seed；其余事件不动。
/// 非法 splice（target/start/removedCount 越界、插入后跨队列 id 重复）返回 false 且不改状态。
bool InboxApplyEvent(InboxState* state, const std::string& type, const Json& data);

/// wire 视图（原版 wire.view = queues）：{"next-turn":[...],"next-step":[...]}。
Json InboxWireView(const InboxState& state);

/// 在队列里按消息 id 定位：返回是否找到；target 输出 "next-turn"/"next-step"，index 输出下标。
bool InboxLocate(const InboxState& state, const std::string& message_id,
                 std::string* target, std::size_t* index);

/// 归一化 splice 位置（原版 ReactLoopInbox.mutate：负 start 从尾算、越界夹取；deleteCount 夹取）。
struct InboxSpliceRange {
  std::size_t start = 0;
  std::size_t removed = 0;
};
InboxSpliceRange NormalizeInboxSplice(std::size_t length, std::int64_t start, std::int64_t delete_count);

/// 在内存状态上应用一次标准 splice（与 ReactLoopInbox.splice/claim 同语义）：
///   * 归一化 start/deleteCount；插入 inserted、移除 removed 条；
///   * discard_removed=true（公开 splice/replace/remove）：outcome='canceled' —— removed 不进
///     claim.pending，并从 claim 里剔除（inserted 里重新出现的 id 保留）；
///   * discard_removed=false（claim）：removed 进 claim.pending（无 outcome）；
///   * 删除 0 条且无插入时不动状态。
/// 插入后跨队列 id 重复返回 false（状态不变）。
/// @param removed 输出被移除的消息（可空）。
bool InboxApplySplice(InboxState* state, const std::string& target, std::int64_t start,
                      std::int64_t delete_count, const std::vector<Json>& inserted,
                      bool discard_removed, std::vector<Json>* removed);

/// 消息的 id（UserMessage.id；非对象/缺 id 时为空串）。
std::string InboxMessageId(const Json& message);

// ---- agent/inbox/moved：**单条事件的原子队列迁移** ----
//
// 为什么需要它：`steer` 的原语是「把一条消息从 next-turn 搬到 next-step」。用两条
// `agent/inbox/spliced`（先删后插 + 失败补偿）做，进程内靠同一临界区是原子的，但
// **两次 AppendEvent 之间崩溃/断电**会留下「删了没插」的永久空洞 —— 重放日志恢复
// 不回来。而且顺序也不能反过来：`InboxApplySplice` 强制跨队列 id 唯一，先插会因为
// 原件还在 next-turn 而被直接拒（inbox.cc 的 id 唯一检查）。
//
// 所以引入一条**只做迁移**的事件：一次 AppendEvent 同时改两个队列。
//   * 崩溃在事件落盘**之前** -> 日志里什么都没有 -> 无变化；
//   * 崩溃在事件落盘**之后** -> 完整迁移 —— 不丢、不重。
//
// 事件形状（`type` 固定为 `agent/inbox/moved`）：
//   { "from": "next-turn"|"next-step",
//     "to":   "next-turn"|"next-step",   // 必须与 from 不同
//     "messageId": "<id>" }              // 要搬的那条（必须有 id）
//
// 事件**只带 id、不带下标**：定位完全靠 from 队列里的 id 唯一性。日志回放期间
// 队列内容会因 claim/其它事件而变化，任何「上一次回放时的下标」都可能已失效；
// 带一个只做校验的下标只会引入「校验失败就得判坏日志」的额外分支，没有收益。
//
// 语义（`InboxApplyMove`）：
//   * 在 `from` 里**按 id 精确查找**（不用下标定位，避免日志偏移导致搬错条目）；
//   * 找到则从 from 移除、**追加到 to 队尾**（与原版 agent.steer 的 append 一致）；
//   * 迁移后仍满足跨队列 id 唯一（搬的是同一条，总量不变）；
//   * 找不到 -> **无条件幂等 no-op**，返回 true 且不改状态。
//
// 关于这条「找不到」分支：它是**无条件**的 no-op，不区分原因。三种情形都会落到这里，
// 且都是安全的：
//     1) **写入方已校验**：`Engine::InboxMoveLocked` 落事件前先在同一临界区内预演，
//        源队列没有该 id 时**根本不落事件**（返回 0）。所以正常写出的日志里，
//        moved 事件在回放时应当能找到目标 —— 找不到说明后面这些情形发生了；
//     2) **重放/幂等**：同一条 moved 被回放第二次时，源队列里已经没有它了；
//     3) **已被 claim 领走**：事件落盘后、回放前，这条可能已被 claim 移出队列。
//     4) **损坏日志**：日志被外部篡改、或手工删掉了前面某条事件，导致这条 id 缺失 ——
//        同样走这个分支被跳过，不判坏日志。
//   选择「无条件 no-op」而不是「判非法」，是因为**判非法会让整个会话的重放失败**；
//   而漏搬一条消息最多是「它没被搬过去」，状态仍是自洽的（每条消息仍在且仅在某一个
//   队列里）。宁可少一次迁移，也不要整条会话打不开。
//   * from/to 非法、相等、messageId 为空：判非法，返回 false 且不改状态。
//
// 兼容性（按**实测行为**写，不是推测）：
//   * 旧日志里没有 `agent/inbox/moved`，回放完全不受影响（新增类型，旧日志不产生它）；
//   * 新内核写出的日志在**旧内核**上：旧内核的 `InboxApplyEvent` 对未知事件类型走末尾
//     的兜底分支 —— 那是 **`return true`（静默忽略、不报错）**，不是返回 false。
//     也就是说旧内核**不会把日志判成损坏**，但那次迁移**不会被折叠**：steer 过的消息
//     会留在原队列，且**不会出现在 next-step 里**。旧内核上这个 steer 相当于没发生。
//     这是可接受的：日志格式随版本前进，旧内核只用于读旧日志/降级只读；同版本内
//     （写入与回放都是本内核）语义完整。
//   * 注意这个行为是**静默**的：旧内核不会告警。若将来需要严格的版本门槛，应在会话
//     header 里加大版本字段并由旧内核拒绝加载，而不是靠事件类型兜底 —— 本内核没有该
//     字段，故此处仅如实记录。
/// 迁移事件的数据是否合法（只校验形状，不查状态）。
bool InboxValidateMove(const Json& data, std::string* from, std::string* to,
                       std::string* message_id);

/// 在**内存状态**上应用一次迁移（纯函数，不改状态当返回 false）。
/// @returns true = 已应用或幂等跳过（状态可能未变）。
bool InboxApplyMove(InboxState* state, const Json& data);

}  // namespace dsh