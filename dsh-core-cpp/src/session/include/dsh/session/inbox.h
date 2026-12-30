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

}  // namespace dsh