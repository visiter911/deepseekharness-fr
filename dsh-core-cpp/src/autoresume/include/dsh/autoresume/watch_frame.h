// SPDX-License-Identifier: Apache-2.0
// src/autoresume/include/dsh/autoresume/watch_frame.h —— watch 流帧的构造（纯函数）。
//
// 帧形状（客户端按 streamId 分流，见 dsh-flutter/lib/dsh/client.dart:1612）：
//   {"type":"item","streamId":<该流的 id>,
//    "value":{"type":"session-auto-resume","view":<SessionAutoResumeView>}}
//
// 早先 Engine 只构造**一份**没有 streamId 的字符串广播给所有 watcher，客户端把它当
// 未知 item 丢弃，恢复卡永不出现（1.9.13 回归）。把构造收成这里的纯函数，
// 才能用探针逐字节钉住「首帧/publish 帧都带各自的 streamId」。
#pragma once

#include <string>

#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {

/// 一条 watch 帧（原版 @Remote({mode:'stream'}) 的 yield 值）。
/// @param stream_id 这条流自己的 id（绝不能省略：客户端按它分流）。
/// @param view SessionAutoResumeView 本体。
/// @returns 可直接 dump 后发出去的 JSON 对象。
Json BuildWatchFrame(const std::string& stream_id, const Json& view);

/// 流结束帧：`{"type":"end","streamId":<id>}`。
Json BuildWatchEndFrame(const std::string& stream_id);

}  // namespace autoresume
}  // namespace dsh
