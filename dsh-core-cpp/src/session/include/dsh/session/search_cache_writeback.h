// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/search_cache_writeback.h —— 搜索缓存「是否写回」的**纯判定**。
//
// 为什么单独抽出来：`Engine::SessionSearch` 的回写判定曾经写成
//
//     if (capacity > 0 && search_cache_.find(id) != search_cache_.end()) { ... }
//
// 冷启动时 `search_cache_` 是空 map，`find` **永远返回 end()**，于是条目一次都写不进去 ——
// 缓存 100% miss，而且表永远是空的（没有任何其它插入点），所以「命中后才发现被淘汰」
// 这种情形在这份实现里根本走不到。这是个典型的「条件写反了就静默失效」的 bug。
//
// 修法是让判定**状态感知**：记住第一次短临界区里是否命中（had_cache）；
//   * 没命中（had_cache == false）-> 允许新建（冷启动/从未缓存过的会话必须能进去）；
//   * 命中过（had_cache == true）  -> 只有**条目仍然存在**才允许写回。
// 后者的意义是保住之前那个防止「复活」的竞态修复：读盘在两段临界区之间（锁外），
// 期间另一线程的搜索可能因超容量把本条目淘汰掉；如果此时无条件 `search_cache_[id] = ...`，
// 会把一条已经不在 LRU 链里的 entry 塞回去，它既不淘汰也不再失效。
//
// 把判定抽成纯函数是为了**能单测**：`dsh_tests` 不链接 core engine（见下），
// `Engine::SessionSearch` 整链在 MSVC 上跑不起来，但这段判定必须能被回归钉住。
// 生产代码调用的是**同一个**函数，不存在「测试测的是另一份逻辑」。
#pragma once

#include <cstddef>

namespace dsh {

/// 一次搜索读盘结束后，是否应该把结果写回缓存。
///
/// @param capacity_positive 容量 > 0（容量 0 = 关闭缓存，一律不写）。
/// @param had_cache        第一次短临界区里**是否命中**了已有条目。
/// @param still_present    写回临界区内复查：该 sessionId 的条目**此刻是否仍在表里**。
/// @returns true = 允许写入 slot.cursor / slot.texts 并 Touch+Trim（同一临界区内）。
///
/// 真值表：
///
///   capacity>0 | had_cache | still_present | 写回
///   -----------+-----------+---------------+------
///     false    |     *     |       *       |  否  （容量 0 关闭缓存）
///     true     |   false   |       *       |  是  （冷插入：★ 曾经漏掉的分支）
///     true     |   true    |     true      |  是  （命中且仍在 -> 正常更新）
///     true     |   true    |     false     |  否  （命中过但读盘期间被并发淘汰 -> 不复活）
inline bool SearchCacheShouldWriteBack(bool capacity_positive, bool had_cache, bool still_present) {
  if (!capacity_positive) return false;
  // 没命中过：这是一次冷插入，必须允许 —— 否则缓存永远空着（原 bug）。
  if (!had_cache) return true;
  // 命中过：只有条目还在才写回，避免把被淘汰的条目复活。
  return still_present;
}

}  // namespace dsh