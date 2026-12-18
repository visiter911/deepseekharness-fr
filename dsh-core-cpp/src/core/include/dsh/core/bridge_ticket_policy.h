// SPDX-License-Identifier: Apache-2.0
// src/core/include/dsh/core/bridge_ticket_policy.h —— bridge/ticket 的「复用 or 换票」判定。
//
// 背景（1.9.33 远控实测）：lan-bridge 的 ticket 是进程内 HMAC 签的，电脑端一重启，
// 手机上「还没过期」的旧票全部 401。DshBridgeTransport 的 refreshTicket 回调会调本地
// `bridge/ticket`，而这个端点旧实现「未过期就原样复用」——于是手机卡死到自然过期。
//
// 判定抽成纯函数，engine.cc 与单测共用同一份实现。
#pragma once

namespace dsh {
namespace tools {

/// 票还剩多久会被判定为「够用」（与 engine.cc 的 kBridgeTicketRefreshMarginMs 一致）。
inline constexpr long long kBridgeTicketRefreshMarginMs = 60 * 1000;

/// 是否需要做一次 auth 换新票。
/// @param force             调用方显式要求强制换票（`bridge/ticket {"force":true}`）。
/// @param has_ticket        本地是否有票。
/// @param expires_at_ms     本地票的过期时刻（epoch ms）。
/// @param now_ms            当前时刻。
/// @returns true = 换票；false = 原样复用。
inline bool ShouldRefreshBridgeTicket(bool force, bool has_ticket, long long expires_at_ms,
                                      long long now_ms) {
  if (force) return true;
  if (!has_ticket) return true;
  return expires_at_ms - now_ms <= kBridgeTicketRefreshMarginMs;
}

}  // namespace tools
}  // namespace dsh
