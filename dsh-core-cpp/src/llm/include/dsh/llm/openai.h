// SPDX-License-Identifier: Apache-2.0
// src/llm/include/dsh/llm/openai.h —— OpenAI 兼容的流式 chat/completions 客户端。
//
// 设计约束：
//   * 只依赖 foundation（Json/Status）与 net.h 的出站连接，不引 libcurl；
//   * 回调返回非空 Status 立即中止，错误不跨模块抛异常；
//   * 思考（reasoning）与正文用同一个 delta 结构区分，避免上层拼接时混淆。
#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

// ---- 思考（推理）等级：唯一真源 ----
//
// 放在 llm 层而不是 core/engine.h，理由有两条：
//  1. core 依赖 llm，反过来不行；openai.cc / anthropic.cc 必须能判「档位合不合法」；
//  2. core/engine.h 会拽进 autoresume/plugins/schedule 等一堆模块头，
//     测试（dsh_tests 不链 core engine）根本 include 不动它 ——
//     等级表放在这里，纯逻辑才测得到。core 侧对这几个函数是 using。
//
// 档位按强弱**升序**：none < minimal < low < medium < high < xhigh < max。
// 与上游 DSH 的 reasoningEfforts 对齐（上游是 off/minimal/low/medium/high/xhigh/max，
// 本内核用 none 代表 off）。

namespace dsh {

/// 档位 -> 强弱序号。none 与未知值都是 0（未知值一律按 none，绝不外泄内部枚举）。
inline int ReasoningRank(std::string_view name) noexcept {
  if (name == "minimal") return 1;
  if (name == "low") return 2;
  if (name == "medium") return 3;
  if (name == "high") return 4;
  if (name == "xhigh") return 5;
  if (name == "max") return 6;
  return 0;  // none / 未知值
}

/// 序号 -> 规范名。越界一律 none。
inline std::string ReasoningName(int rank) {
  switch (rank) {
    case 1: return "minimal";
    case 2: return "low";
    case 3: return "medium";
    case 4: return "high";
    case 5: return "xhigh";
    case 6: return "max";
    default: return "none";
  }
}

/// 是否合法档位（含 none）。
inline bool IsReasoningLevel(std::string_view name) noexcept {
  return name == "none" || ReasoningRank(name) > 0;
}

/// 是否是可以**发出去的**思考档（none 之外的全部：none 一律不发 effort 字段）。
inline bool IsValidReasoningEffort(std::string_view effort) {
  return effort == "minimal" || effort == "low" || effort == "medium" ||
         effort == "high" || effort == "xhigh" || effort == "max";
}

/// **生效档位的唯一实现**（纯函数、有单测）：把「用户选择」按模型可用集合收口。
///
/// 规则（按优先级）：
///   1. `levels` 为空 -> **旧语义**：选择与上限 `cap` 取小（cap 为 none 表示上限
///      没配，视为不限制，直接用所选档 —— 与多选特性引入前逐字节一致）；
///   2. `levels` 非空且**所选档就在集合里** -> 用它；
///   3. 否则取集合中 `<= 所选` 的**最高档**；
///   4. 集合里没有 `<= 所选` 的档 -> 取集合的**最低档**。
///
/// **集合里的 "none" 是正常一档**（rank 0），不是「没配」：UI 的 chips 七档全有，
/// 用户点亮「无」+「高」写的就是 `["none","high"]`。此时：
///   * 选 none 且在集合里 -> none（规则 2）；
///   * 选 low -> 集合里 <= low 的最高档是 none（规则 3）—— 这是对的：
///     模型只提供「无」和「高」，用户要 low 就给他「无」，而不是硬塞 high。
///
/// @param want   用户选择（ui-chat.reasoning_effort；非法值一律按 none）。
/// @param levels 模型的可选集合（非法项静默忽略；"none" 是合法项）。
/// @param cap    旧式能力上限（只在 levels 为空时参与）。
/// @returns 规范名。
inline std::string ResolveReasoningEffort(std::string_view want,
                                          const std::vector<std::string>& levels,
                                          std::string_view cap) {
  const int chosen = IsReasoningLevel(want) ? ReasoningRank(want) : 0;
  if (levels.empty()) {
    const int cap_rank = ReasoningRank(cap);
    // cap_rank == 0（没配上限）不裁剪：设置页对未配上限的模型按「全档可选」展示，
    // 内核必须同口径，否则「点了思考强度完全没反应」。
    const int effective = (cap_rank == 0) ? chosen : (chosen < cap_rank ? chosen : cap_rank);
    return ReasoningName(effective);
  }
  int lowest = -1;
  int best_below = -1;
  bool contains_chosen = false;
  for (const std::string& raw : levels) {
    if (!IsReasoningLevel(raw)) continue;
    const int r = ReasoningRank(raw);
    if (lowest < 0 || r < lowest) lowest = r;
    if (r == chosen) contains_chosen = true;
    if (r <= chosen && r > best_below) best_below = r;
  }
  // 集合里一个合法档都没有（全是垃圾值）：当作没配，回 none。
  // 注意 none(rank 0) 是合法项，所以含 none 的集合不会走到这里。
  if (lowest < 0) return "none";
  if (contains_chosen) return ReasoningName(chosen);
  if (best_below >= 0) return ReasoningName(best_below);
  return ReasoningName(lowest);
}

}  // namespace dsh

namespace dsh {

/// 一次工具调用的完整形态（流式增量已按 index 累积完毕）。
///
/// 必须定义在 LlmMessage 之前：assistant 消息要带 `tool_calls` 数组。
struct LlmToolCall {
  std::string id;
  std::string name;
  /// 参数的原始 JSON 字符串（服务端分片给，这里已拼好）。
  std::string arguments;
};

/// 一条对话消息。role 原样透传给服务端（system/user/assistant/tool）。
///
/// 工具调用要求**成对**出现：assistant 消息带 `tool_calls`，紧跟的 tool 消息
/// 带 `tool_call_id`。少任一半，服务端会以 400/502 拒绝整个请求
/// （实测：只发 tool 结果、assistant 侧丢了 tool_calls，网关回 502）。
/// 一条随消息发送的图片（已从附件库读回的原始字节，base64 编码）。
///
/// 为什么存 base64 而不是原字节：下游两个适配器都直接要 base64 串
/// （OpenAI 的 data URL、Anthropic 的 source.data），在这里编码一次比
/// 各适配器各编一次省事，也避免把几 MB 的 vector<char> 复制两遍。
struct LlmImage {
  /// 例如 "image/png" / "image/jpeg" / "image/webp" / "image/gif"。
  std::string media_type;
  /// 标准 base64（含 padding）的图片字节。
  std::string base64;
};

struct LlmMessage {
  std::string role;
  std::string content;
  /// 本消息发起的工具调用（仅 assistant 用）。
  std::vector<LlmToolCall> tool_calls;
  /// 本消息回应的工具调用 id（仅 tool 用）。
  std::string tool_call_id;

  // ---- 三个「原版有、本内核原先没有」的通道 ----
  //
  // 通道名对照（原版 -> 本结构体）：
  //   * ToolResultMessage.isError           -> is_error
  //     （dsh-llm/src/message.ts:173-180 "Whether the tool invocation failed."；
  //      构造处 :288-306 createToolResultMessage 的 isError 是必填布尔）
  //   * pi-ai 的 thinking content block 的 thinking      -> reasoning
  //   * pi-ai 的 thinking content block 的 thinkingSignature -> reasoning_signature
  //     （pi-ai/dist/api/anthropic-messages.js:523-543 建块
  //       {type:"thinking", thinking, thinkingSignature}；签名增量 :599-606；
  //       dsh-llm-pi-ai/src/replay.ts:17-20 把这两个字段持久化成
  //       {type:'reasoning', thinkingSignature?, redacted?}）
  //
  // 为什么单列成通道而不是塞进 content：content 在协议层是**正文**
  // （openai-chat 的 content 字符串 / anthropic 的 text 块），思考既不能混进正文
  // （会被当成可见回复），也不能丢（anthropic 开思考后必须把上一轮的 thinking 块
  // 连同签名原样回传，否则服务端 400；见 A2-llm-protocols D4/J1-J3）。

  /// 本次工具调用是否失败（仅 tool 消息用）。
  ///
  /// anthropic 的 wire 字段就是 `is_error`：原版
  /// pi-ai/dist/api/anthropic-messages.js:1036-1043 的 convertToolResult
  /// 逐字发 {type:"tool_result", tool_use_id, content, is_error: msg.isError}。
  /// 缺这个通道时，工具失败对模型表现为「成功但输出是错误文本」——
  /// 模型会继续基于那段文本推理，而不是换一条路重试。
  bool is_error = false;

  // ---- 图片输入通道（1.9.16：用户发图模型看不到）----
  //
  // 原版 dsh-llm/src/types.ts:68-119 的 ContentBlock 里 image 块是
  //   {type:'image', attachment: ImageAttachmentRef}；请求适配器再把它投影成
  // 各协议的图片字段（pi-ai 的 openai-completions: `{type:'image_url',
  // image_url:{url:'data:<mime>;base64,<...>'}}`；anthropic: `{type:'image',
  // source:{type:'base64', media_type, data}}`）。
  //
  // 本内核原先只有 content 一个字符串，图片在投影期就被压成了占位文本
  // （attachment::TextOnlyImageText），base64 从未进入请求。这条通道把
  // 「已存进附件库的图片字节」带上来，由 openai.cc / anthropic.cc 各自投影。
  /// 一条消息附带的图片（仅 user 用）。空 = 纯文本消息，请求形状逐字节不变。
  std::vector<LlmImage> images;

  /// 思考内容（assistant 专用，来自 reasoning 内容块）。
  ///
  /// 载体是 pi-ai 的 thinking 块正文（anthropic-messages.js:526 的
  /// `thinking: event.content_block.thinking`）。本内核的会话事件里对应
  /// 块类型 "reasoning"（agent_loop.cc 的 MakeBlock("reasoning", ...)）。
  std::string reasoning;

  /// 思考块的签名（assistant 专用，与 reasoning 配对）。
  ///
  /// 对应 pi-ai 的 thinkingSignature（anthropic-messages.js:1143-1167）：
  /// anthropic 把每块思考绑定在生成它时的请求前缀上，回传时必须原样带上
  /// signature；缺失时原版降级成普通 text 块（:1150-1160，allowEmptySignature
  /// 默认 false，:148）。空串＝没有签名，回传侧按原版降级处理。
  std::string reasoning_signature;
};

/// 一个可调用工具的声明（OpenAI tools[] 的形状）。
///
/// 原版把工具能力装配在 Host 侧，模型请求里带 `tools`；本内核早期版本
/// **没有发这个字段**，所以模型永远不知道能读写文件，也从不发 tool_calls
/// —— 表现为「模型说自己没有文件访问能力」。这里补齐。
struct LlmToolSpec {
  /// 工具名，与 `LoopCallbacks::call_tool` 的第一个参数一致。
  std::string name;
  std::string description;
  /// JSON Schema 对象（`{"type":"object","properties":{...},"required":[...]}`）。
  Json parameters;
};

/// 一次补全请求。
struct LlmRequest {
  /// 形如 http://127.0.0.1:18080 或 https://api.example.com/v1 前缀均可。
  std::string base_url;
  /// 可为空（本地免 key 网关），非空时以 Bearer 形式发送。
  std::string api_key;
  std::string model;
  std::vector<LlmMessage> messages;
  /// false 时走一次性 JSON 响应（无 SSE）。
  bool stream = true;
  /// <=0 表示不发送该字段，交给服务端默认值。
  int max_tokens = 8192;
  /// 最大输出 token 的**字段名**：原版按 provider 二选一
  /// （pi-ai/dist/api/openai-completions.js:594-602，字段名来自
  /// compat.maxTokensField；判定在 detectCompat L1261-1268、L1278：
  /// DeepSeek/Moonshot/chutes 等非标准网关用 "max_tokens"，
  /// 标准 OpenAI 用 "max_completion_tokens"）。
  /// 本内核**保守**取 "max_tokens"（老行为、也是 detectCompat 对
  /// DeepSeek 这类网关的取值）；上游确知是标准 OpenAI 时再显式传
  /// "max_completion_tokens"。空串按 "max_tokens" 处理。
  std::string max_tokens_field = "max_tokens";

  // ---- pi-ai compat 三态开关（openai-completions.js:1272-1354） ----
  //
  // 原版把「provider 兼容差异」收在一个 compat 对象里：显式 model.compat
  // 优先，没有时由 detectCompat(provider, baseUrl) 自动判定（getCompat
  // L1320-1354）。本内核还没有这一层，所以在这份请求结构上留三态：
  //   -1 = 未配置 -> 按 detectCompat 的规则自动判定（见 openai.cc ResolveCompat）
  //    0 = 明确关闭
  //    1 = 明确开启
  // 将来设置层接上 models.providers[*].compat 时，直接把 0/1 填进来即可，
  // openai.cc 的请求体代码不用再动。

  /// compat.requiresReasoningContentOnAssistantMessages
  /// （L1057-1061）：为真时每条 assistant 都必须带 reasoning_content 字段，
  /// 哪怕是空串。detectCompat 里它等价于 isDeepSeek（L1282），
  /// DeepSeek V4 两个模型的元数据也显式开了（providers/data/deepseek.json）。
  /// 不发会让服务端收不到思考链，多轮推理质量直接崩。
  int compat_requires_reasoning_content = -1;

  /// compat.requiresAssistantAfterToolResult（L911-915 合成 assistant
  /// "I have processed the tool results."；L969 让空正文用 "" 而不是 null）。
  /// detectCompat 默认 false（L1280），providers/data 里无模型开启。
  int compat_requires_assistant_after_tool_result = -1;

  /// compat.supportsStrictMode（convertTools L1160-1169：
  /// `...(compat.supportsStrictMode !== false && { strict: strict ?? false })`）。
  /// detectCompat 默认 false（L1302「OpenAI 兼容不等于支持 strict」），
  /// 只有内置模型元数据显式开（deepseek/azure/openai/openrouter 等 24 个
  /// provider 数据文件里有 supportsStrictMode:true）。
  /// 开启时本内核恒发 `"strict": false`：原版 strict 为 true 的前提是工具带
  /// constrainedSampling.type=="json_schema"（constrained-sampling.js:174-195），
  /// 而本内核 LlmToolSpec 没有该字段，strict 恒为 undefined -> `?? false`。
  int compat_supports_strict_mode = -1;
  /// 可调用工具；为空时不发 `tools` 字段（但历史里有工具往来时原版会发
  /// 空数组，见 openai.cc 的注释与 openai-completions.js:606-615）。
  std::vector<LlmToolSpec> tools;
  /// 思考等级，按强弱升序：none / minimal / low / medium / high / xhigh / max。
  /// （none 代表「不思考」；其余为合法档，由 core 层按模型能力/可选集合裁剪后填进来。）
  ///
  /// 各协议的下发口径不同，逐条写清楚，避免日后靠猜字段名：
  ///   * openai-chat      -> 顶层 `reasoning_effort: "<档位>"`；
  ///                          **只排除 none**，其余合法档一律发（见 IsValidReasoningEffort）。
  ///                          [推测] 这是 OpenAI 官方的命名，兼容网关多数认；
  ///                          不认的网关会忽略未知字段，不会因此 400。
  ///   * openai-responses -> 同 `reasoning_effort`，另按官方形状给
  ///                          `reasoning: {effort: ...}`；[推测] 未实测端点。
  ///   * anthropic        -> `thinking: {type:"enabled", budget_tokens:N}`，
  ///                          N 由等级映射（minimal 512 / low 1024 / medium 4096 /
  ///                          high 8192 / xhigh 16384 / max 32768），none 时不发；
  ///                          要求 max_tokens > budget_tokens，发送处会把 max_tokens 顶上去。
  std::string reasoning_effort = "none";
  /// 关闭思考时用什么写法（设 `thinking_format == "deepseek"` 才生效）。
  ///
  /// 为什么需要这个：OpenAI 兼容网关后面挂 DeepSeek V4 这类模型时，
  /// **不显式关它就会一直思考**（"按请求才思考"不成立），而 openai-chat 协议
  /// 本身没有"关思考"的标准字段。桌面版用 compat.thinkingFormat:deepseek 表达
  /// 这件事：off 发 `thinking:{type:"disabled"}`，其余档发 `{type:"enabled"}`。
  /// 不设（空串）时保持原行为：none 不发任何字段，交给服务端默认。
  std::string thinking_format;
  /// 流式读的空闲上限：相邻两次收到数据之间的最大间隔（毫秒）。
  ///
  /// 原版口径：
  ///   * 默认值 300000ms —— dsh-llm-pi-ai/src/config.ts:47
  ///     DEFAULT_STREAM_IDLE_TIMEOUT_MS = 300_000；
  ///   * 逐 provider 可覆盖 —— 同文件 config.ts:373（schema 默认值）、
  ///     :460-466（校验：必须是正有限数，**没有** 0=关闭 的哨兵；
  ///     "zero is not a public disable-timeout sentinel" 另见
  ///     dsh-timeout/src/index.ts:33-36 的 clampTimeout 注释）；
  ///   * 语义是**空闲**而不是总时长 —— dsh-timeout/src/index.ts:123-128
  ///     "The timer exists only while next() is outstanding"；
  ///   * 到点映射成 LLM 失败码 TIMEOUT —— dsh-llm-pi-ai/src/adapter.ts:504-506，
  ///     dsh-llm/src/error.ts:63。
  ///
  /// <=0 在本内核按「用上面默认 300000ms」处理（不提供关闭语义，与原版一致）。
  /// 实现见 dsh/llm/stream_idle_timeout.h。
  int idle_timeout_ms = 300000;

  /// 取消探针（可为空 = 不检查）。
  ///
  /// 为什么需要：流式读的空闲超时看门狗在等待数据时最多等 idle_timeout_ms
  /// （默认 300000ms = 5 分钟），而 on_delta 里的 cancelled() 只有「下一个 chunk
  /// 到达」才有机会跑。模型停顿/长思考（或网关 accept 后不回字节）时用户按「停止」
  /// 就完全没反应。引擎的 call_model 把会话的 cancel_requested 装在这里：
  ///   * 读等待：StreamIdleTimeout 每 <=100ms 查一次，命中立刻返回 kLlmAborted；
  ///   * 连接/写请求阶段：openai.cc / anthropic.cc 在 Connect 前后、WriteAll 的
  ///     每块之间查一次（WriteAllCancellable）。
  /// 命中后的 kLlmAborted 一路原样上抛（IsLlmFailureCode 认它、不重试）→ call_model
  /// 非 ok → agent loop 的 cancelled() 分支以 turn/end{kind:"cancelled"} 收尾。
  /// 为空时不改变原行为（标题生成等后台请求没有用户可见的停止按钮）。
  std::function<bool()> cancel_probe;

  /// 用户自定义的额外请求头（来自设置 models.providers[*].headers 的多行文本）。
  ///
  /// 只增不覆盖：拼装请求时逐条追加到请求头块里，与内核自有头同名（大小写
  /// 不敏感）的条目会被跳过；头名/头值里的 CR、LF 会被过滤掉（防头注入）。
  /// 走 llm namespace 单网关（没有 models providers）时这里是空列表。
  std::vector<std::pair<std::string, std::string>> extra_headers;
};

/// 一次模型调用的终止原因（原版 FinishReason 的三类成功取值）。
///
/// 原版依据（逐条实读）：
///   * pi-ai 层先按 provider 的 finish_reason / stop_reason 归一成
///     `stopReason`，取值只有四个："stop" / "length" / "toolUse" /
///     "error"（另有 pending / aborted 两个中间态）：
///       - openai-completions.js:1203-1225 mapStopReason：
///           "stop"|"end"                      -> "stop"
///           "length"                           -> "length"
///           "function_call"|"tool_calls"      -> "toolUse"
///           "content_filter"/"network_error"/未知 -> "error" + errorMessage
///       - anthropic-messages.js:1331-1353 mapStopReason：
///           "end_turn"/"pause_turn"/"stop_sequence" -> "stop"
///           "max_tokens"                        -> "length"
///           "tool_use"                          -> "toolUse"
///           "refusal"/"sensitive"/未知         -> "error"
///       - openai-responses-shared.js:687-714 mapStopReason（status 版）：
///           "completed"/"in_progress"/"queued" -> "stop"
///           "incomplete" + incomplete_details.reason=="max_output_tokens"
///                                               -> "length"
///           "incomplete" 其它原因 / "failed" / "cancelled" -> "error"
///   * dsh-llm-pi-ai/src/stream.ts:103-135 再把 pi-ai 的 stopReason 翻成 harness 的
///     FinishReason（dsh-llm/src/types.ts:163-172 FinishReasonMap）：
///           "stop"    -> {kind:'stop'}
///           "length"  -> {kind:'max-tokens'}
///           "toolUse" -> {kind:'tool-calls'}
///           "error"   -> {kind:'error', failure}（会被抛成 LlmError）
///
/// 也就是说：**"被 token 上限截断"在整条链上只有一个终态叫 max-tokens**，
/// 它既不是成功也不是失败，必须由调用方显式处置。本内核此前把 finish_reason
/// 只用来 flush 工具调用、取值直接丢弃（审计 A2 的 B7/D13），于是「截断但非空」
/// 的模型输出与「正常结束」在链路里不可区分 —— 摘要被截断也照样当完整摘要写进
/// 不可删的日志。这个枚举就是补上的那个通道。
///
/// 取值口径与本内核 Status 的分工：**错误态不进这个枚举**。
/// 原版把 "error" 终态翻成 LlmError 抛出，本内核对应「Stream() 返回非 ok 的
/// Status」，所以这里只保留三种成功态。
enum class LlmFinishReason {
  /// 没有收到终止原因（少数网关只发 [DONE]、或流被中途切断）。
  /// 与 "stop" 严格区分：未知不等于正常结束。
  kUnknown = 0,
  /// 正常结束（原版 stop）。
  kStop,
  /// 命中 max_tokens / max_output_tokens 被截断（原版 max-tokens）。
  kMaxTokens,
  /// 模型要求调用工具（原版 tool-calls）。
  kToolCalls,
};

/// 终止原因的稳定小写名（诊断/探针/日志用）："unknown" / "stop" /
/// "max-tokens" / "tool-calls"，与原版 FinishReasonMap 的键逐字一致。
const char* LlmFinishReasonName(LlmFinishReason reason);

/// 一个增量片段。is_reasoning=true 表示这是思考，不得并入正文。
///
/// 本结构承载两类东西：
///   1. **内容片段**：正文（is_reasoning=false 的 text）、思考（is_reasoning=true）、
///      或一次性给全的工具调用；
///   2. **终止帧**：`finish_reason != kUnknown`，且 text / tool_calls / signature
///      全空。它总在同一路流的最后一个内容片段之后到达，给出这次调用「为什么停」。
///      终止帧不产生任何内容 —— 消费方必须容忍它（按 text 为空、tool_calls 为空
///      提前返回即可）。
struct LlmDelta {
  bool is_reasoning = false;
  std::string text;
  /// 本片携带的完整工具调用（累积完成后才填，非增量）。
  std::vector<LlmToolCall> tool_calls;

  /// 本片携带的思考块签名（仅 is_reasoning 时有意义）。
  ///
  /// 原版依据 pi-ai/dist/api/anthropic-messages.js：
  ///   * 建块 :523-543 —— content_block_start 的 thinking 块带
  ///     `thinkingSignature: event.content_block.signature ?? ""`；
  ///   * 签名增量 :599-606 —— content_block_delta 的 signature_delta 事件把
  ///     `event.delta.signature` **累加**进 block.thinkingSignature（无 text 输出，
  ///     原版也只在这里更新块状态、不推 stream 事件）；
  ///   * 回传 :1162-1167 —— 有签名发 {type:"thinking", thinking, signature}，
  ///     无签名才降级成 text 块（:1150-1160）。
  ///
  /// 因此签名是**块级状态**而不是「一段正文」：本内核的 LlmDelta 是「一段文本 +
  /// 元信息」的形状，所以这里把它当作「本片带的签名片段」——适配层原样传，
  /// 上层按到达顺序**追加**（与 :603-604 的 += 同语义）。空串＝本片没有签名。
  ///
  /// 为什么不能让上层按 text 里找：签名与思考正文是两个独立 delta 类型，
  /// 交错到达，且签名本身是 base64 文本，混进正文就是把它当可见回复回放。
  ///
  /// 注意**不要**把这个字段当 OpenAI 的 reasoning_content / Gemini 的
  /// thought_signature 用：前者是明文推理正文（无签名语义），后者按原版
  /// openai-completions.js:1040-1050 落在 **tool-call 块**的
  /// `extra_content.google.thought_signature` 上，与 thinking 块无关。
  std::string signature;

  /// 本片是否为**终止帧**：非 kUnknown 时表示这一片不带内容，只带
  /// 「这次调用为何停下」。它在一路流的最后一个内容片段之后到达。
  ///
  /// 为什么用一个额外的片段而不是改 Stream() 的函数签名：
  ///   * 三条协议（openai-chat / openai-responses / anthropic）的完成事件形状完全不同
  ///     （finish_reason / response.incomplete+incomplete_details / message_delta.stop_reason），
  ///     改签名要同时改三个实现与所有调用方；而片段是三路已有的共同语言；
  ///   * 本实现不拒绝不支持该字段的接线层（返回空 Status、不读它），
  ///     所以新增片段是**向后兼容**的靠边变更；
  ///   * 正文与工具调用都闭口的语义不变：终止帧不改变任何已发送内容。
  LlmFinishReason finish_reason = LlmFinishReason::kUnknown;
};

/// usage 的归一化视图；缺失字段保持 0。
struct LlmUsage {
  std::int64_t prompt_tokens = 0;
  std::int64_t completion_tokens = 0;
  std::int64_t total_tokens = 0;
  /// prompt_tokens_details.cached_tokens 是否存在。
  bool has_cached_tokens = false;
  std::int64_t cached_tokens = 0;
};

/// 从原始 usage JSON 取出各计数字段（不存在时返回全 0）。
LlmUsage ParseUsage(const Json& usage);

/// 流式工具调用累积器（审查 #11 修法抽出，便于无网络单测）。
///
/// 原实现在 `chat/completions` 的 `handle_event` 里就地维护一份
/// `std::map<index, LlmToolCall>`，并在**收到 finish_reason 时**才交付。四个
/// 缺陷都出在这段：① 只认 finish_reason，[DONE] 或 finish_reason 非字符串
/// 时已拼好的调用永远不交付；② 每片 `slot.name = nm` 直接覆盖，网关把函数名
/// 拆成多片时只剩最后一片；③ finish_reason 分支先 return，同 chunk 的 delta 被
/// 丢。把「累积」与「何时交付」拆开后，交付时机由调用方显式决定（见
/// [FlushInto]），累积规则只有这一处。
class StreamToolAccumulator final {
 public:
  /// 吸收一个 `delta.tool_calls` 数组（流式分片）。
  ///
  /// name 的处理（兼容两种网关行为）：
  ///   * 首片：直接赋值；
  ///   * 后续片 `nm` 与已存名**完全相同**：忽略（有的网关每片都重发全名）；
  ///   * `nm` 以已存名为前缀：视为更完整的名字，替换（增量补全的常见形态）；
  ///   * 已存名以 `nm` 为前缀：视为重复片段，忽略；
  ///   * 其余（真正被拆成不同片段）：拼接。
  /// 已有的「直接覆盖」会让 `get_weather` 被拆成 `get_` / `weather` 时只剩
  /// `weather` —— 工具名找不回来，整轮工具调用报废。
  /// @param tool_calls `delta.tool_calls` 的 JSON 数组（非数组时什么都不做）。
  void Absorb(const Json& tool_calls);

  /// 把累积结果追加进一个增量（按 index 升序），并清空累积态。
  ///
  /// **幂等**：没有累积内容时不改 `delta`、不复位任何状态，所以「[DONE]、
  /// 循环退出、finish_reason」三条出口都可以无脑调用一次，不会重复交付。
  /// @returns 本次是否真的追加了调用（调用方据此决定要不要发这一帧）。
  bool FlushInto(LlmDelta* delta);

  /// 是否已有待交付的调用。
  bool empty() const noexcept { return acc_.empty(); }

 private:
  std::map<std::int64_t, LlmToolCall> acc_;
};

/// SSE 行解析：按 SSE 规范累积 `data:` 行，到空行才派发（多行 data 不会被拆成
/// 半个 JSON）。`event:` / `id:` / `retry:` 与 `:` 注释行一律忽略。
///
/// 从 openai.cc 的出站逻辑里挪出来（纯数据、不碰网络），是为了能单测分帧行为：
/// `[DONE]` 何时派发、最后一行没有换行时 `Finish()` 怎样补派，直接决定
/// 「工具调用还有没有机会交付」（审查 #11 ①）。
class SseLineParser final {
 public:
  using EventFn = std::function<Status(std::string_view)>;

  /// @param fn   每条完整 data 载荷的回调；返回非空即中止。
  /// @param stop 外部停止旗标；为真后 Feed/Finish 直接返回空 Status。
  SseLineParser(EventFn fn, bool* stop) : fn_(std::move(fn)), stop_(stop) {}

  /// 喂入一段字节；按行解析并派发已完整的 data 帧。
  Status Feed(const char* data, std::size_t n) {
    if (stop_ && *stop_) return Status();
    buf_.append(data, n);
    std::size_t start = 0;
    for (;;) {
      const std::size_t nl = buf_.find('\n', start);
      if (nl == std::string::npos) break;
      std::string_view line(buf_.data() + start, nl - start);
      start = nl + 1;
      if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
      Status st = OnLine(line);
      if (!st || (stop_ && *stop_)) {
        buf_.erase(0, start);
        return st;
      }
    }
    buf_.erase(0, start);
    return Status();
  }

  /// 流在最后一行没有换行时结束时，把残余行当作一行处理并补派发一次。
  Status Finish() {
    if (stop_ && *stop_) return Status();
    if (!buf_.empty()) {
      std::string_view line(buf_);
      if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
      // 先 OnLine 再 clear：OnLine 会从 line（buf_ 的视图）里取值写进 pending_。
      // 早先这里先 clear 再 OnLine，视图的内容已经不是原字节 —— 表现为「流结束时
      // 尾部无换行的那一行永远不派发」，下游 `got[0]` 越界访问直接崩溃
      // （1.9.24 回归，见 tests/openai_stream_tool_call_tests.cc 的
      // sse_parser_finish_dispatches_trailing_line_without_newline）。
      Status st = OnLine(line);
      buf_.clear();
      if (!st || (stop_ && *stop_)) return st;
    }
    return Dispatch();
  }

 private:
  Status OnLine(std::string_view line) {
    if (line.empty()) return Dispatch();
    if (line.front() == ':') return Status();  // 注释/心跳
    const std::size_t colon = line.find(':');
    if (colon == std::string_view::npos) return Status();
    const std::string_view field = line.substr(0, colon);
    if (field != "data") return Status();  // event/id/retry 用不上
    std::string_view value = line.substr(colon + 1);
    if (!value.empty() && value.front() == ' ') value.remove_prefix(1);
    if (!pending_.empty()) pending_.push_back('\n');
    pending_.append(value);
    return Status();
  }

  Status Dispatch() {
    if (pending_.empty()) return Status();
    std::string payload = std::move(pending_);
    pending_.clear();
    return fn_(payload);
  }

  EventFn fn_;
  bool* stop_ = nullptr;
  std::string buf_;
  std::string pending_;
};

class OpenAiClient final {
 public:
  /// 正文/思考增量回调；返回非空 Status 立即中止流并把它原样返回。
  using DeltaCallback = std::function<Status(const LlmDelta&)>;
  /// usage 回调（原始 JSON，字段名见 WIRE 约定）；可为空。
  using UsageCallback = std::function<Status(const Json&)>;

  /// 发起一次请求并消费响应。
  /// @returns 成功表示流正常结束；失败时 code 见 .cc 注释（kTransport 可重试）。
  Status Stream(const LlmRequest& req, DeltaCallback on_delta,
                UsageCallback on_usage = nullptr);

  /// OpenAI Responses API（POST {base_url}/v1/responses）。
  ///
  /// 与 Stream 的差别只在报文形状与流式事件：
  ///   * 请求体用 `input` 而不是 `messages`，system 提到顶层 `instructions`；
  ///   * tools 是扁平形状 `{type:"function", name, description, parameters}`；
  ///   * 流式事件是 `response.output_text.delta` / `response.output_text.done` /
  ///     `response.output_item.added`（item.type=="function_call"）/
  ///     `response.completed`，出现 `{"type":"error"}` 即报错。
  ///
  /// 未对真实 Responses 端点验证：字段名取自公开规范，但本仓库没有可用的
  /// Responses 端点做端到端对拍。tool 消息/工具调用回传那一小段（function_call、
  /// function_call_output）尤其属于“按规范写、未实测”的部分。
  Status StreamResponses(const LlmRequest& req, DeltaCallback on_delta,
                         UsageCallback on_usage = nullptr);
};

/// 用户自定义请求头：解析设置里的多行 "Name: Value" 文本，并把它拼进请求头块。
///
/// 为什么放在头文件、用 inline 纯函数实现：openai.cc 与 anthropic.cc 各有一套
/// 独立的请求头拼装（一个 BuildRequestHead、一个内联 wire 串），两处必须严格
/// 同口径；复制两份实现迟早在某一条规则上漂移（例如一处过滤 CR、一处不过滤），
/// 那正好是安全边界。这里只依赖标准库，任何调用方都能直接用，也便于单测。
namespace llm_headers {
/// 一次请求可携带的图片原始字节总预算（1.9.24 真机 CONTEXT_WINDOW_EXCEEDED）。
///
/// 为什么按**原始字节**而不是 base64 长度：用户直传的是附件库里的原字节，
/// 到这一步才 base64；512 KB 原始字节编码后约 699 KB 字符（base64 膨胀 4/3）。
/// 若网关按「1 字符约 1 token」计（1.9.24 现场即如此：约 4.2M 字符被记成
/// 4.2M tokens），这条预算对应**约 700K token 级**的上限，在 1M 上下文里留约
/// 300K 余量给对话正文与输出。这不是「512K tokens」的承诺，是字节口径。
inline constexpr std::size_t kLlmImageBudgetBytes = 512u * 1024u;

// ------------------------------------------------ 输出上限拟合（output-cap.ts，0.4）

/// 固定文本密度：4 字符约 1 token（output-cap.ts CHARS_PER_TOKEN）。
inline constexpr int kOutputCapCharsPerToken = 4;
inline constexpr int kOutputCapBlockOverhead = 4;
inline constexpr int kOutputCapRoleOverhead = 4;
/// 估算误差余量上限与占比（MARGIN_TOKENS / MARGIN_ROOM_SHARE）。
inline constexpr std::int64_t kOutputCapMarginTokens = 32768;
inline constexpr std::int64_t kOutputCapMarginRoomShare = 4;
/// 请求输出上限被调低后的**下限**（MIN_REQUEST_TOKENS）。
inline constexpr std::int64_t kOutputCapMinRequestTokens = 1024;

/// 估算一次请求的输入 token（output-cap.ts estimateRequestInputTokens，逐字同口径）：
///   * system 提示：Text.Trim 后按 4 字符/token + ROLE_OVERHEAD；
///   * 普通消息：正文 + 工具调用名/参数 + ROLE_OVERHEAD；
///   * tools：整段 JSON 4 字符/token + BLOCK_OVERHEAD。
/// 本内核 LlmMessage 是**已扁平化**的形态（content 字符串 + tool_calls + reasoning），
/// 这里按同一密度价复刻：text/reasoning 用 content 与 reasoning 长度。
inline std::int64_t EstimateRequestInputTokens(const LlmRequest& request,
                                               const Json* tools = nullptr) {
  auto chars_to_tokens = [](std::size_t chars) {
    return static_cast<std::int64_t>((chars + kOutputCapCharsPerToken - 1) /
                                     kOutputCapCharsPerToken);
  };
  std::int64_t tokens = 0;
  for (const LlmMessage& message : request.messages) {
    if (message.role == "system") {
      // 系统消息：正文 trim 后计价（空则 0，否则 +ROLE_OVERHEAD）。
      const std::string& text = message.content;
      std::size_t begin = 0;
      std::size_t end = text.size();
      while (begin < end && (text[begin] == ' ' || text[begin] == '\t' || text[begin] == '\n')) ++begin;
      while (end > begin && (text[end - 1] == ' ' || text[end - 1] == '\t' || text[end - 1] == '\n')) --end;
      if (end > begin) tokens += chars_to_tokens(end - begin) + kOutputCapRoleOverhead;
      continue;
    }
    // 非系统消息：content + reasoning（每块 +BLOCK_OVERHEAD）+ tool-call。
    if (!message.content.empty()) {
      tokens += chars_to_tokens(message.content.size()) + kOutputCapBlockOverhead;
    }
    if (!message.reasoning.empty()) {
      tokens += chars_to_tokens(message.reasoning.size()) + kOutputCapBlockOverhead;
    }
    for (const LlmToolCall& call : message.tool_calls) {
      tokens += chars_to_tokens(call.name.size()) + chars_to_tokens(call.arguments.size()) +
                kOutputCapBlockOverhead;
    }
    tokens += kOutputCapRoleOverhead;
  }
  if (tools != nullptr && tools->is_array() && !tools->array().empty()) {
    tokens += chars_to_tokens(tools->dump().size()) + kOutputCapBlockOverhead;
  }
  return tokens;
}

/// 一次请求的输出上限拟合（output-cap.ts fittedRequestCap，逐字）：
///   room    = contextWindow - inputTokens
///   margin  = min(MARGIN_TOKENS, room / MARGIN_ROOM_SHARE)
///   fitted  = min(maxTokens, floor(room - margin))
///   result  = max(min(MIN_REQUEST_TOKENS, maxTokens), fitted)
/// 即：调低后的上限**不低于 1024**，除非配置本身就更低。
inline std::int64_t FittedRequestCap(std::int64_t max_tokens, std::int64_t context_window,
                                     std::int64_t input_tokens) {
  const std::int64_t room = context_window - input_tokens;
  const std::int64_t margin = std::min<std::int64_t>(kOutputCapMarginTokens,
                                                     room / kOutputCapMarginRoomShare);
  const std::int64_t fitted = std::min<std::int64_t>(max_tokens, room - margin);
  return std::max(std::min<std::int64_t>(kOutputCapMinRequestTokens, max_tokens), fitted);
}

/// 适配器侧的最终上限（output-cap.ts fitOutputCap）：
/// 配置值或窗口缺席 -> 原样返回配置值（**不发送**就是原样）。
inline std::int64_t FitOutputCap(std::int64_t max_tokens, std::int64_t context_window,
                                 std::int64_t input_tokens) {
  if (max_tokens <= 0 || context_window <= 0) return max_tokens;
  return FittedRequestCap(max_tokens, context_window, input_tokens);
}

/// 一段 base64 串对应的原始字节数（不含 padding）。
/// @param base64 标准 base64（可含 '=' padding）。
/// @returns 原始字节数；按 4 字符一组折算。
inline std::size_t Base64RawBytes(std::string_view base64) {
  std::size_t padding = 0;
  while (padding < 2 && padding < base64.size() &&
         base64[base64.size() - 1 - padding] == '=') {
    ++padding;
  }
  const std::size_t usable = base64.size() - padding;
  return usable / 4 * 3 + (usable % 4 == 2 ? 1 : usable % 4 == 3 ? 2 : 0);
}

/// 一次请求的图片裁剪结果（纯数据，便于日志与单测）。
struct LlmImageBudgetResult {
  /// 保留的图片索引：按**原顺序**排列（每条消息内相对它自己的 images）。
  std::vector<std::size_t> kept;
  /// 因总预算被跳过的图片索引。
  std::vector<std::size_t> dropped_budget;
  /// 因单张就超预算被跳过的图片索引（dropped_budget 的子集）。
  std::vector<std::size_t> dropped_oversize;
  /// 保留下来的原始字节合计。
  std::size_t kept_bytes = 0;
};

/// 给**一条消息**的图片做字节预算：保留最新的、跳过最旧的。
///
/// 规则（从后往前扫）：
///   1. 单张原始字节就超过 [budget] 的，整张跳过（记 dropped_oversize）；
///   2. 累加会超过 [budget] 的，跳过该张并继续看更旧的；
///   3. 没有图片的消息完全不受影响。
///
/// 为什么跳过最旧的：最近的图才是用户此刻在问的东西；历史里一张 2.9 MB 的图
/// 不该让当前会话从此永远 400（1.9.24 真机就是历史里的原图撑爆整轮）。
/// 被跳过的图在请求里表现为「没有这张图」——正文里原有的占位文本仍在。
/// @param images 该消息的图片。
/// @param budget 原始字节总预算，默认 [kLlmImageBudgetBytes]。
/// @returns 保留/跳过的索引与实际发出字节数。
inline LlmImageBudgetResult PlanImageBudget(
    const std::vector<LlmImage>& images,
    std::size_t budget = kLlmImageBudgetBytes) {
  LlmImageBudgetResult result;
  std::size_t remaining = budget;
  for (std::size_t i = images.size(); i-- > 0;) {
    const std::size_t raw = Base64RawBytes(images[i].base64);
    if (raw > budget) {
      result.dropped_oversize.push_back(i);
      result.dropped_budget.push_back(i);
      continue;
    }
    if (raw > remaining) {
      result.dropped_budget.push_back(i);
      continue;
    }
    remaining -= raw;
    result.kept_bytes += raw;
    result.kept.push_back(i);
  }
  // 扫描是「新到旧」，翻回来让 kept 按原顺序；dropped 保持「从新到旧」的删除序。
  std::reverse(result.kept.begin(), result.kept.end());
  return result;
}

/// 按 [PlanImageBudget] 就地删掉要跳过的图片。
///
/// 只动 images，不碰 content / tool_calls / role —— 纯文本消息完全不受影响。
/// 调用时机：一次请求的 lreq.messages **全部建好之后**（engine.cc 的收集点与
/// llm/stream 中间件都经此处），OpenAI 与 Anthropic 两条序列化路径都拿同一份结果。
/// @param messages 要就地修改的请求消息。
/// @param budget 原始字节总预算。
/// @returns 实际删掉了几张。
inline std::size_t ApplyImageBudget(std::vector<LlmMessage>* messages,
                                   std::size_t budget = kLlmImageBudgetBytes) {
  if (messages == nullptr) return 0;
  std::size_t dropped = 0;
  for (auto& message : *messages) {
    if (message.images.empty()) continue;
    const LlmImageBudgetResult plan = PlanImageBudget(message.images, budget);
    // 从后往前删：索引不会因为前面的删除而失效。
    for (std::size_t k = plan.dropped_budget.size(); k-- > 0;) {
      const std::size_t idx = plan.dropped_budget[k];
      if (idx < message.images.size()) {
        message.images.erase(message.images.begin() + static_cast<std::ptrdiff_t>(idx));
        ++dropped;
      }
    }
  }
  return dropped;
}

/// 去掉两侧的空格与制表符（不处理换行：换行属于切行阶段的活）。
inline std::string_view TrimSpaces(std::string_view s) {
  while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.remove_prefix(1);
  while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.remove_suffix(1);
  return s;
}

/// 过滤 CR / LF / NUL：在第一个出现处截断，后面的字节整体丢弃。
///
/// 只截断、不保留残余是刻意的：一个值只要能跨过换行，它就能凭空多出一行
/// 请求头（头注入）；而那半截残余通常也不是用户真正想要的值。
inline std::string SanitizeHeaderToken(std::string_view text) {
  std::size_t cut = text.size();
  for (std::size_t i = 0; i < text.size(); ++i) {
    const char c = text[i];
    if (c == '\r' || c == '\n' || c == '\0') {
      cut = i;
      break;
    }
  }
  return std::string(text.substr(0, cut));
}

/// 头名必须是 RFC 9110 的 token：出现空格、冒号或其他控制字符的行整行丢弃。
///
/// 为什么不做「尽力修正」：名字非法时各网关的解析口径会分叉，与其猜，不如
/// 让它明确失效 —— 用户还能在设置页看到自己写的原文并改掉。
inline bool IsValidHeaderName(std::string_view name) {
  if (name.empty()) return false;
  for (const char raw : name) {
    const unsigned char c = static_cast<unsigned char>(raw);
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) continue;
    if (c >= '0' && c <= '9') continue;
    switch (c) {
      case '!':
      case '#':
      case '$':
      case '%':
      case '&':
      case '\'':
      case '*':
      case '+':
      case '-':
      case '.':
      case '^':
      case '_':
      case '`':
      case '|':
      case '~':
        continue;
      default:
        return false;
    }
  }
  return true;
}

/// 头名大小写不敏感比较（HTTP 头名本来就不区分大小写）。
inline bool SameHeaderName(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  for (std::size_t i = 0; i < a.size(); ++i) {
    char x = a[i];
    char y = b[i];
    if (x >= 'A' && x <= 'Z') x = static_cast<char>(x - 'A' + 'a');
    if (y >= 'A' && y <= 'Z') y = static_cast<char>(y - 'A' + 'a');
    if (x != y) return false;
  }
  return true;
}

/// 把多行 "Name: Value" 文本解析成 (name, value) 列表。
///
/// 规则（与设置页 description 里的说明必须逐条一致）：
///   * 按 CR / LF 切行（\r\n、单个 \n、单个 \r 都认）；
///   * 跳过空行，以及 trim 后以 '#' 开头的注释行；
///   * 每行在**第一个** ':' 处一分为二（值里可以再出现冒号，例如 URL）；
///   * 名字与值两侧的空白（空格/制表符）都 trim；
///   * 名字为空或不是合法 token（含空格/冒号/控制字符）的行整行丢弃；
///   * 名字/值里出现 CR、LF、NUL 时在第一个出现处截断（防头注入）。
inline std::vector<std::pair<std::string, std::string>> ParseHeaderLines(
    std::string_view text) {
  std::vector<std::pair<std::string, std::string>> out;
  std::string_view rest = text;
  while (!rest.empty()) {
    const std::size_t nl = rest.find_first_of("\r\n");
    const std::string_view line =
        nl == std::string_view::npos ? rest : rest.substr(0, nl);
    if (nl == std::string_view::npos) {
      rest = std::string_view();
    } else {
      rest.remove_prefix(nl + 1);
      // "\r\n" 是两个字节：吃掉第二个字节，别把一条换行算成两条。
      if (!rest.empty() && (rest.front() == '\n' || rest.front() == '\r')) {
        rest.remove_prefix(1);
      }
    }
    const std::string_view trimmed = TrimSpaces(line);
    if (trimmed.empty() || trimmed.front() == '#') continue;
    const std::size_t colon = trimmed.find(':');
    if (colon == std::string_view::npos) continue;  // 没有冒号的行不是头，忽略
    const std::string name =
        SanitizeHeaderToken(TrimSpaces(trimmed.substr(0, colon)));
    if (!IsValidHeaderName(name)) continue;
    const std::string value =
        SanitizeHeaderToken(TrimSpaces(trimmed.substr(colon + 1)));
    out.emplace_back(name, value);
  }
  return out;
}

/// 内核在所有协议下都会自己发的头：用户条目与它们同名（大小写不敏感）一律跳过。
///
/// Host/Content-Length 被改会让请求直接坏掉；Authorization 被覆盖等于丢凭据；
/// Connection/Accept/Content-Type/User-Agent 由内核按协议自己决定。
inline const std::vector<std::string_view>& CommonReservedHeaderNames() {
  static const std::vector<std::string_view> kReserved = {
      "Host", "Content-Type", "Content-Length", "Connection", "User-Agent",
      "Authorization", "Accept",
  };
  return kReserved;
}

/// 把 extra_headers 逐条追加进请求头块（头块尚未收尾，末尾还没加空行）。
///
/// @param head     已有请求头文本（内核自有头，行尾带 CRLF）。
/// @param extra    解析好的 (name, value) 列表。
/// @param reserved 内核自己会发的头名；命中的（大小写不敏感）直接跳过 ——
///                 用户可以补头，但不能改内核的 Host/Content-Length 这类
///                 一旦被覆盖就直接坏请求的头。
/// @returns 实际追加的行数（诊断/单测用）。
inline std::size_t AppendExtraHeaders(
    std::string* head,
    const std::vector<std::pair<std::string, std::string>>& extra,
    const std::vector<std::string_view>& reserved) {
  if (head == nullptr) return 0;
  std::size_t appended = 0;
  for (const auto& item : extra) {
    const std::string name = SanitizeHeaderToken(TrimSpaces(item.first));
    if (!IsValidHeaderName(name)) continue;
    bool blocked = false;
    for (const std::string_view reserved_name : reserved) {
      if (SameHeaderName(name, reserved_name)) {
        blocked = true;
        break;
      }
    }
    if (blocked) continue;
    const std::string value = SanitizeHeaderToken(TrimSpaces(item.second));
    *head += name;
    *head += ": ";
    *head += value;
    *head += "\r\n";
    ++appended;
  }
  return appended;
}

/// base_url 的 path 段（已去尾斜杠；根路径为空串）-> 端点路径。
///
/// **/v1 重复 bug 的修法**（1.9.16 真机：网关对 /prefix/v1/v1/chat/completions 回 404）：
/// 早先只在 `path == "/v1"`（精确等值）时清空，于是
///   base_url = http://h/prefix/v1  -> /prefix/v1 + /v1/chat/completions = /prefix/v1/v1/...
/// 现在改成**前缀无关的「以 /v1 结尾」判定**：只要 path 以 /v1（或 /v1/）结尾就不再重复追加。
/// 与 anthropic.cc:167-172 的既有口径一致（那份早就是「结尾判」而不是「等值判」）。
///
/// @param base_path base_url 的 path 段，如 ""、"/v1"、"/prefix/v1"、"/api"。
/// @param endpoint  端点后缀，如 "/chat/completions" 或 "/responses"。
/// @returns 拼好的路径，**总是以 endpoint 开头前带版本段**：
///          无 /v1 结尾 -> base_path + "/v1" + endpoint；有 -> base_path + endpoint。
inline std::string EndpointPathFor(std::string_view base_path, std::string_view endpoint) {
  std::string path(base_path);
  while (!path.empty() && path.back() == '/') path.pop_back();
  // 「以 /v1 结尾」两端都要判：'/v1' 本身就是结尾；'/prefix/v1' 同样命中。
  const std::size_t version_len = 3;  // "/v1"
  const bool ends_with_v1 =
      path.size() >= version_len &&
      path.compare(path.size() - version_len, version_len, "/v1") == 0;
  if (!ends_with_v1) path += "/v1";
  path += endpoint;
  return path;
}

/// 一条带图片的 user 消息的 content array（OpenAI 兼容 chat/completions 形状）。
///
/// 形状取自 pi-ai openai-completions 的图片块投影：先 text part（正文非空才发），
/// 再每张图一个 image_url part（url 为 `data:<mime>;base64,<...>`）。
/// @param text   正文；空串不产出 text part（原版数组分支同样「非空才 push」）。
/// @param images 图片列表；base64 或 mediaType 为空的条目跳过。
/// @returns content 数组；**空数组表示没有任何可用 part**，调用方应回退成字符串形状。
/// 从一条（可能经过历史规整的）消息里取出**图片块数组**（纯函数，供单测与实现共用）。
///
/// 取数优先级（1.9.18 400 `empty_message_content` 的根因）：
///   1. 有 `blocks` 数组就用它 —— 那是 RebuildHistoryFromEvents 原样带上的**原始块数组**；
///   2. 否则用 `content` 是数组时的它本身 —— 同一轮内刚提交的 pending message 是这个形状。
///
/// 为什么 `blocks` 必须优先：跨轮历史先经 agent_loop.cc 的 NormalizeInjectedHistory，
/// 那里把 content 字符串包成 `[{type:'text', ...}]` —— 此时 content 虽仍是数组，但
/// **只剩 text 块**。若优先取 content，图片 ref 就全丢了，纯图片历史会被压成空内容。
///
/// @param message 历史消息对象（含 role/content，可能含 blocks）。
/// @returns 可作为图片来源的块数组；没有则 nullptr。
inline const Json* ImageSourceBlocks(const Json& message) {
  if (message.get_string("role") != "user") return nullptr;
  if (const Json* carried = message.find("blocks");
      carried != nullptr && carried->is_array()) {
    return carried;
  }
  if (const Json* content = message.find("content");
      content != nullptr && content->is_array()) {
    return content;
  }
  return nullptr;
}

inline Json UserContentParts(std::string_view text,
                             const std::vector<LlmImage>& images) {
  JsonArray parts;
  if (!text.empty()) {
    JsonObject part;
    part.emplace_back("type", Json(std::string("text")));
    part.emplace_back("text", Json(std::string(text)));
    parts.push_back(Json(JsonObject(std::move(part))));
  }
  for (const LlmImage& image : images) {
    if (image.base64.empty() || image.media_type.empty()) continue;
    JsonObject url;
    url.emplace_back("url", Json(std::string("data:") + image.media_type +
                                    ";base64," + image.base64));
    JsonObject part;
    part.emplace_back("type", Json(std::string("image_url")));
    part.emplace_back("image_url", Json(JsonObject(std::move(url))));
    parts.push_back(Json(JsonObject(std::move(part))));
  }
  return Json(std::move(parts));
}


/// 一段 delta 里应发几片思考内容（1.9.30 本地网关实测：同一段文字同时写在
/// `reasoning_content` 与 `reasoning`，旧实现两个 key 各发一次 -> 界面 "TheThe useruser"）。
///
/// 规则：`reasoning_content` 非空就发它；否则 `reasoning` 非空就发它；都空不发。
/// 这样两字段同时出现时只发一片（协议上它们指同一条思考片段）。
/// @param delta 流式 delta 对象。
/// @param out 非空时写入要发的文本。
/// @returns true 表示调用方应发一片 reasoning delta。
inline bool PickReasoningDelta(const Json& delta, std::string* out) {
  const Json* primary = delta.find("reasoning_content");
  if (primary != nullptr && primary->is_string() && !primary->as_string().empty()) {
    *out = primary->as_string();
    return true;
  }
  const Json* fallback = delta.find("reasoning");
  if (fallback != nullptr && fallback->is_string() && !fallback->as_string().empty()) {
    *out = fallback->as_string();
    return true;
  }
  return false;
}


/// 1.9.38 修复：出站请求是否允许落盘。
///
/// 背景（用户报告）：1.9.38 及之前 `openai.cc` 在每次请求后都往固定路径追加
/// 整包 body（含全部历史、system prompt、工具输出），永不轮转 —— 长会话即可到
/// 300+ MB，且把整段对话落在外部私有目录。现在默认**关闭**。
/// @param env_value `DSH_LLM_DUMP` 的当前值（Android 上通常为空）。
/// @returns true 表示应落盘（仅在显式给了非空值时）。
inline bool LlmDumpEnabled(const char* env_value) {
  return env_value != nullptr && env_value[0] != 0;
}

/// 1.9.38 修复：旧版本固定落盘文件的位置。
///
/// 旧版 `openai.cc` 无条件往这里追加整包请求 body（用户实测到 300 MB）；
/// 新逻辑默认关闭，但那份旧文件仍会一直占存储，需要启动时删掉。
inline const char* LlmDumpLegacyPath() {
  return "/storage/emulated/0/Android/data/com.deepseek.dsh_flutter/files/"
         "dsh_llm_dump.json";
}

/// 单份 dump 文件的大小上限：8 MiB。超过就停止追加。
constexpr std::size_t kLlmDumpMaxBytes = 8u * 1024u * 1024u;

/// 1.9.38 修复：这次追加是否会超过上限（超过就不写，避免无限增长）。
/// @param current_size 现有文件字节数。
/// @param append_size 这次要追加的字节数。
/// @returns true 表示可以写。
inline bool LlmDumpAllows(std::size_t current_size, std::size_t append_size) {
  return current_size < kLlmDumpMaxBytes &&
         append_size <= kLlmDumpMaxBytes - current_size;
}

/// 1.9.38 修复：启动时删掉旧版本留下的固定路径 dump（用户实测 300 MB）。
/// 定义在 openai.cc 里；删不掉（不存在/无权限）就忽略，不影响启动。
void RemoveLegacyLlmDump();

}  // namespace llm_headers

/// 配额/余额类措辞判定（原版 `dsh-llm/src/error.ts:158-166` 的
/// `isQuotaExceededError`，逐条移植）。
///
/// 为什么放在头文件、用 inline 纯函数实现：两张协议（openai.cc 的
/// `HttpErrorStatus`/`ErrorFromJson` 与 anthropic.cc 的同类判定）共用同一条
/// 语义；分成两份实现迟早在某个分支上漂移。只依赖标准库，便于单测。
///
/// 规则（与原版五条正则一一对应，且**逐字**对齐其边界）：
///   1. `/\binsufficient[\s_-]+(?:quota|balance|credits?)\b/i`
///   2. `/\b(?:quota|usage[\s_-]+limit)[\s_-]+(?:exceeded|exhausted|reached)\b/i`
///   3. `/\bexceed(?:ed|s)?[\s_-]+(?:(?:your|the)[\s_-]+)?(?:current[\s_-]+)?quota\b/i`
///   4. `/\b(?:balance|credits?)[\s_-]+(?:exhausted|depleted)\b/i`
///   5. `/\bout[\s_-]+of[\s_-]+(?:credits?|budget)\b/i`
/// 大小写不敏感；`\s` / `_` / `-` 互相等价；`\b` 按「字母数字与下划线算词字符」
/// 判（`.NET/MDU` 与 JS 的 `\b` 同一口径，下划线是词字符）。
///
/// **裸 `usage limit` 不命中**：原版第 2 条要求它后面还必须跟
/// exceeded/exhausted/reached。早先本内核用的是裸 `has("usage limit")`，
/// 任何 body 里出现这两个词的非 2xx 都会被判 QUOTA —— 这是把普通业务错误
/// 说成「额度已用尽」的来源之一（真机 1.9.24 的误报）。
namespace llm_quota {

inline bool IsWordChar(char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '_';
}

inline char LowerAscii(char c) {
  return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
}

/// 整段按 ASCII 规则小写；顺带把 UTF-8 里 EF BC A0-`EF BC 9A`（全角 A-Z）与
/// C3 80-`C3 9E`（À-Þ）折成 ASCII —— 网关偶尔用全角字母回错误文本，正则的 `/i`
/// 在 JS 里同样能匹配它们。其它非 ASCII 字节原样保留（不影响 ASCII 关键字的边界判）。
inline std::string FoldAsciiLower(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  for (std::size_t i = 0; i < text.size(); ++i) {
    const char c = text[i];
    if (i + 2 < text.size() && static_cast<unsigned char>(c) == 0xEF &&
        static_cast<unsigned char>(text[i + 1]) == 0xBC) {
      const unsigned char tail = static_cast<unsigned char>(text[i + 2]);
      if (tail >= 0xA1 && tail <= 0xBA) {  // 全角 A-Z -> 半角 a-z
        out.push_back(static_cast<char>('a' + (tail - 0xA1)));
        i += 2;
        continue;
      }
      if (tail >= 0x80 && tail <= 0x9A) {  // 全角 a-z 原样
        out.push_back(static_cast<char>('a' + (tail - 0x80)));
        i += 2;
        continue;
      }
    }
    if (i + 1 < text.size() && static_cast<unsigned char>(c) == 0xC3) {
      const unsigned char tail = static_cast<unsigned char>(text[i + 1]);
      if (tail >= 0x80 && tail <= 0x9E) {  // À-Þ
        out.push_back(static_cast<char>('a' + (tail - 0x80)));
        i += 1;
        continue;
      }
    }
    out.push_back(LowerAscii(c));
  }
  return out;
}

/// 位置 i 是否位于词边界（`\b`）：文本端点或两侧词性不同。
inline bool AtWordBoundary(std::string_view t, std::size_t i) {
  if (i > t.size()) return false;
  const bool left = i > 0 && IsWordChar(t[i - 1]);
  const bool right = i < t.size() && IsWordChar(t[i]);
  return left != right;
}

/// 从 i 起按 `[\s_-]+` 吃掉分隔符；至少一个返回新位置，否则 npos。
inline std::size_t SkipSeparators(std::string_view t, std::size_t i) {
  const std::size_t begin = i;
  while (i < t.size()) {
    const char c = t[i];
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' ||
        c == '\v' || c == '_' || c == '-') {
      ++i;
      continue;
    }
    if (c == '\xC2' && i + 1 < t.size() &&
        static_cast<unsigned char>(t[i + 1]) == 0xA0) {  // U+00A0 为 JS \s
      i += 2;
      continue;
    }
    if (c == '\xE2' && i + 2 < t.size() &&
        static_cast<unsigned char>(t[i + 1]) == 0x80 &&
        static_cast<unsigned char>(t[i + 2]) == 0xAF) {  // U+202F
      i += 3;
      continue;
    }
    if (c == '\xE3' && i + 2 < t.size() &&
        static_cast<unsigned char>(t[i + 1]) == 0x80 &&
        static_cast<unsigned char>(t[i + 2]) == 0x80) {  // U+3000 全角空格
      i += 3;
      continue;
    }
    break;
  }
  return i == begin ? std::string_view::npos : i;
}

/// 吃掉分隔符之后再匹配 word：用于正则里分隔段之后的那个词。
///
/// 为什么不能像 JS 那样用词边界判：下划线是 JS 的词字符，所以
/// insufficient_quota 里下划线与 q 之间没有词边界；但正则里的分隔段
/// 已经吃掉了那个下划线，接下来按 q 逐字匹配即可（正则本身不要求再补边界）。
inline std::size_t MatchWordAfterSeparators(std::string_view t, std::size_t i,
                                            std::string_view word) {
  if (i + word.size() > t.size()) return std::string_view::npos;
  for (std::size_t k = 0; k < word.size(); ++k) {
    if (LowerAscii(t[i + k]) != word[k]) return std::string_view::npos;
  }
  return i + word.size();
}

/// 在 i 处（要求词边界）匹配一整词 word；命中返回其后位置，否则 npos。
inline std::size_t MatchWord(std::string_view t, std::size_t i,
                             std::string_view word) {
  if (i > t.size() || !AtWordBoundary(t, i)) return std::string_view::npos;
  if (i + word.size() > t.size()) return std::string_view::npos;
  for (std::size_t k = 0; k < word.size(); ++k) {
    if (LowerAscii(t[i + k]) != word[k]) return std::string_view::npos;
  }
  return i + word.size();
}

/// 在 i 处匹配「可选前缀 + 必须词」：opt 为空表示没有该可选段。
/// 命中返回末尾位置（已要求末尾是词边界或后面跟分隔符可继续）。
inline std::size_t MatchOptionalThen(std::string_view t, std::size_t i,
                                     std::string_view opt,
                                     std::string_view word) {
  std::size_t p = i;
  if (!opt.empty()) {
    p = SkipSeparators(t, i);
    if (p == std::string_view::npos) return std::string_view::npos;
    p = MatchWord(t, p, opt);
    if (p == std::string_view::npos) return std::string_view::npos;
  }
  p = SkipSeparators(t, p);
  if (p == std::string_view::npos) return std::string_view::npos;
  return MatchWordAfterSeparators(t, p, word);
}

/// 末尾是否词边界（`\b` 在词后也成立 = 后面不是词字符）。
inline bool EndsAtWordBoundary(std::string_view t, std::size_t end) {
  if (end > t.size()) return false;
  return end == t.size() || !IsWordChar(t[end]);
}

/// 第 2 条：`(quota|usage[\s_-]+limit)[\s_-]+(exceeded|exhausted|reached)`。
inline bool HasSubjectExceeded(std::string_view lower, std::size_t i) {
  std::size_t p = std::string_view::npos;
  if (MatchWord(lower, i, "quota") != std::string_view::npos) {
    p = SkipSeparators(lower, i + 5);
  } else if (const std::size_t q = MatchWord(lower, i, "usage");
             q != std::string_view::npos) {
    const std::size_t sep = SkipSeparators(lower, q);
    if (sep == std::string_view::npos) return false;
    if (MatchWordAfterSeparators(lower, sep, "limit") == std::string_view::npos) return false;
    p = SkipSeparators(lower, sep + 5);
  }
  if (p == std::string_view::npos) return false;
  for (std::string_view verb : {std::string_view("exceeded"),
                                std::string_view("exhausted"),
                                std::string_view("reached")}) {
    const std::size_t end = MatchWordAfterSeparators(lower, p, verb);
    if (end != std::string_view::npos && EndsAtWordBoundary(lower, end)) {
      return true;
    }
  }
  return false;
}

/// 原版 `isQuotaExceededError(text)`：五条正则的完整语义（大小写不敏感）。
inline bool IsQuotaExceededWording(std::string_view text) {
  const std::string lower = FoldAsciiLower(text);

  for (std::size_t i = 0; i < lower.size(); ++i) {
    if (!AtWordBoundary(lower, i)) continue;

    // 1) insufficient (quota|balance|credits?); 5) out of (credits?|budget)。
    if (const std::size_t a = MatchWord(lower, i, "insufficient");
        a != std::string_view::npos) {
      for (std::string_view n : {std::string_view("quota"),
                                 std::string_view("balance"),
                                 std::string_view("credit"),
                                 std::string_view("credits")}) {
        const std::size_t end = MatchOptionalThen(lower, a, std::string_view(), n);
        if (end != std::string_view::npos && EndsAtWordBoundary(lower, end)) return true;
      }
    }
    // 5) out of (credits?|budget)。
    if (const std::size_t o = MatchWord(lower, i, "out");
        o != std::string_view::npos) {
      const std::size_t sep = SkipSeparators(lower, o);
      if (sep != std::string_view::npos &&
          MatchWordAfterSeparators(lower, sep, "of") != std::string_view::npos) {
        const std::size_t sep2 = SkipSeparators(lower, sep + 2);
        if (sep2 != std::string_view::npos) {
          for (std::string_view n : {std::string_view("credit"),
                                     std::string_view("credits"),
                                     std::string_view("budget")}) {
            const std::size_t end = MatchWordAfterSeparators(lower, sep2, n);
            if (end != std::string_view::npos && EndsAtWordBoundary(lower, end)) return true;
          }
        }
      }
    }
    // 2) (quota|usage limit) (exceeded|exhausted|reached)。
    if (HasSubjectExceeded(lower, i)) return true;
    // 3) exceed(ed|s)? ((your|the) )?current? ?quota。
    if (const std::size_t e = MatchWord(lower, i, "exceed");
        e != std::string_view::npos) {
      // exceed(?:ed|s)? —— 紧接读取，不是分隔后续读：ed/s 直接粘在 exceed 后面。
      std::size_t after = e;
      if (e + 2 <= lower.size() && lower.substr(e, 2) == "ed") {
        after = e + 2;
      } else if (e + 1 <= lower.size() && lower.substr(e, 1) == "s") {
        after = e + 1;
      }
      // ((your|the) )?
      std::size_t q = after;
      for (std::string_view det : {std::string_view("your"),
                                    std::string_view("the")}) {
        const std::size_t sep = SkipSeparators(lower, after);
        if (sep == std::string_view::npos) break;
        if (const std::size_t det_end = MatchWordAfterSeparators(lower, sep, det);
            det_end != std::string_view::npos) {
          q = det_end;
          break;
        }
      }
      // (current )?
      if (const std::size_t sep = SkipSeparators(lower, q);
          sep != std::string_view::npos &&
          MatchWordAfterSeparators(lower, sep, "current") != std::string_view::npos) {
        q = sep + 7;
      }
      const std::size_t kw = SkipSeparators(lower, q);
      if (kw != std::string_view::npos &&
          MatchWordAfterSeparators(lower, kw, "quota") != std::string_view::npos) {
        return true;
      }
    }
    // 4) (balance|credits?) (exhausted|depleted)。
    for (std::string_view subject : {std::string_view("balance"),
                                      std::string_view("credit"),
                                      std::string_view("credits")}) {
      const std::size_t end = MatchWord(lower, i, subject);
      if (end == std::string_view::npos) continue;
      for (std::string_view verb : {std::string_view("exhausted"),
                                    std::string_view("depleted")}) {
        const std::size_t v = MatchOptionalThen(lower, end, std::string_view(), verb);
        if (v != std::string_view::npos && EndsAtWordBoundary(lower, v)) return true;
      }
    }
  }
  return false;
}

}  // namespace llm_quota

inline bool IsQuotaExceededWording(std::string_view text) {
  return llm_quota::IsQuotaExceededWording(text);
}

// ---- 测试入口（只暴露给 tests/，生产路径不经这里）----
//
// HttpErrorStatus / ErrorFromJson 是 openai.cc 的匿名命名空间函数，测试看不到；
// 为了能对**真实分类器**做端到端断言（而不是只测措辞纯函数），这里给两个薄壳：
//   * ClassifyHttpErrorForTest(status, body)：等价于 HttpErrorStatus(head{status}, body)；
//   * ClassifyStreamErrorForTest(errorJson)：等价于 ErrorFromJson({error: <json>})。
// 两个薄壳只做「构造参数 + 转发」，分类逻辑本身仍只有 openai.cc 里那一份。
Status ClassifyHttpErrorForTest(int status, std::string_view body);
Status ClassifyStreamErrorForTest(const Json& error_value);

}  // namespace dsh
