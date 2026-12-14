// SPDX-License-Identifier: Apache-2.0
// src/llm/include/dsh/llm/anthropic.h —— Anthropic Messages 的流式客户端。
//
// 设计约束：
//   * 复用 openai.h 的 LlmRequest/LlmDelta，全库只保留一套消息词汇；
//   * Anthropic 把 system 放在顶层，发送时从 messages 里剥离，不在消息数组里留 system；
//   * 正文与思考共用一个 LlmDelta，靠 is_reasoning 区分，上层不会把思考当正文拼；
//   * HTTP/1.1 与 SSE 解析自包含，只借用 net.h 的 Connection 抽象。
//
// 工具调用的三条链路（此前整条缺失，模型在 anthropic 协议下不能用工具）：
//   * 请求：req.tools -> 顶层 tools 数组 {name, description, input_schema}
//     （原版 pi-ai/dist/api/anthropic-messages.js:963-976、:1300-1330）；
//   * 响应：content_block_start(tool_use) + input_json_delta 拼接，块收口时
//     以一个 LlmDelta.tool_calls 交出完整调用（原版 :544-557、:586-598、:629-640）；
//   * 历史：assistant 的 tool_calls -> content 里的 tool_use 块；role=="tool" 的
//     消息 -> **user** 消息里的 tool_result 块，连续结果合并成一条 user 消息
//     （原版 :1170-1177、:1036-1043、:1193-1215）。Anthropic 没有 tool 角色。
#pragma once

#include <functional>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/llm/openai.h"

namespace dsh {

class AnthropicClient final {
 public:
  /// 正文/思考增量回调；返回非空 Status 立即中止流并把它原样返回。
  using DeltaCallback = std::function<Status(const LlmDelta&)>;
  /// usage 回调；见 .cc 里“usage 口径”的说明。
  using UsageCallback = std::function<Status(const Json&)>;

  /// 发起一次 POST {base_url}/v1/messages 并消费响应。
  /// @param req base_url 可带路径前缀（末段是 /v1 时不会重复拼）；messages 里 role=system
  ///            的条目会被提到顶层 system 字段；stream=false 时走一次性 JSON 响应。
  /// @param on_delta 必需。
  /// @param on_usage 可为空；流式时在 message_start 与 message_delta 各回调一次。
  /// @returns 正常结束以 message_stop（或 [DONE] 哨兵）为准；对端提前断开会返回 kTransport。
  Status Stream(const LlmRequest& req, DeltaCallback on_delta,
                UsageCallback on_usage = nullptr);
};

}  // namespace dsh
