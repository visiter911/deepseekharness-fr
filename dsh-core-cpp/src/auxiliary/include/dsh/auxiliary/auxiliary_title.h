#pragma once

// 辅助模型（0.4 @deepseek-ai/dsh-auxiliary-model）+ 会话标题 LLM 生成
// （@deepseek-ai/dsh-session-title-first-prompt-llm）的**纯逻辑层**。
//
// 为什么单独抽出来：路线解析、推理等级、提示词、输出解析都必须能被单测覆盖，
// 而 Engine 本体在 MSVC 下受 quickjs 所限编不了。所以这里只做纯函数：
// 输入是设置文档（普通 JSON）与调用方给的主路由，输出是选中的路由/推理等级/
// 提示词/标题；**不做真实网络调用**（那部分在 engine.cc 的标题提供方里）。
//
// 上游依据（dsh-v0.4.0-alpha.1）：
//   packages/llm/auxiliary-model/src/index.ts      select/capture（路线与推理等级）
//   packages/llm/auxiliary-model/src/preference.ts SLOT_PREFIX / exact / reasoningEffort
//   packages/llm/auxiliary-model/src/slot.ts       auxiliary-model-<task> 偏好行
//   packages/session/session-title-first-prompt-llm/src/index.ts  提示词/输出解析
//   packages/session/session-title-llm/src/index.ts  输入字节上限/超时/终止原因
//   packages/bundle/base/cordis.patch.yml:60-90   实际生效默认值

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace auxiliary {

// ---- base bundle 的生效默认值（cordis.patch.yml）----

/// common auxiliary-model 默认 candidates（顺序 = 部署优先级）。
inline constexpr const char* kDefaultCandidateProvider0 = "deepseek-account";
inline constexpr const char* kDefaultCandidateModel0 = "deepseek-flash";
inline constexpr const char* kDefaultCandidateProvider1 = "deepseek-official";
inline constexpr const char* kDefaultCandidateModel1 = "deepseek-flash";

/// session-title-llm 的生效默认值（cordis.patch.yml:79-90）。
inline constexpr std::size_t kTitleTargetWords = 5;
inline constexpr std::size_t kTitleTargetCjkCharacters = 10;
inline constexpr std::size_t kTitleMaxInputBytes = 4096;
inline constexpr std::int64_t kTitleMaxOutputTokens = 4096;
inline constexpr std::int64_t kTitleTimeoutMs = 60000;

/// 标题最终的字节预算（base bundle 的 session-title.maxTitleBytes）。
inline constexpr std::size_t kTitleMaxBytes = 80;

/// 写进 session/title 事件 source.provider 的提供方 id。
inline constexpr const char* kTitleProviderId = "session-title-first-prompt-llm";

/// 设置行 auxiliary-model-session-title 的任务 id（前缀去掉后的部分）。
inline constexpr const char* kSessionTitleTaskId = "session-title";

// ---- 设置形状 ----

/// 一个精确路由：provider + model。
struct Route {
  std::string provider;
  std::string model;
  bool empty() const { return provider.empty() || model.empty(); }
};

/// 共用 auxiliary-model 设置（namespace: auxiliary-model）。
struct CommonConfig {
  /// 缺省 automatic；否则是固定路由（fixed 非空）。
  bool automatic = true;
  Route fixed;
  /// 部署顺序；只有「provider 不存在 / 未列出该 model」才继续下一个。
  std::vector<Route> candidates;
  /// 共用推理等级；空串 = 未指定。
  std::string reasoning_effort;
};

/// 任务行设置（namespace: auxiliary-model-session-title）。
struct TaskConfig {
  /// "auxiliary"（缺省：跟随共用）/ "primary"（跟随主模型）/ "fixed"。
  std::string model_kind = "auxiliary";
  Route fixed;
  /// 任务显式推理等级；空串 = 未指定。
  std::string reasoning_effort;
};

/// 选路时需要的环境：主路由与目录查询。
struct ResolveEnv {
  /// 主路由（当前会话的 provider/model）；空 = 没有主模型。
  Route primary;
  /// 目录查询：provider 存在且列出了该 model 才算命中（上游 llm.isModelInCatalog）。
  std::function<bool(const std::string& provider, const std::string& model)> has_model;
};

/// 解析结果。
struct Resolved {
  Route route;
  /// 实际下发的推理等级；空串 = 不下发该字段（协议默认）。
  std::string reasoning_effort;
  /// 选路来源："automatic" / "auxiliary" / "primary" / "fixed"。
  std::string source;
  /// 结论说明（失败时是给人看的句子）。
  std::string detail;
};

// ---- 设置读取 ----

/// 读共用配置。键缺席按上游默认（model=automatic、candidates 见常量）；
/// 显式非法值返回错误。@param value 该 namespace 的**合并后**取值。
Status ReadCommonConfig(const Json& value, CommonConfig* out);

/// 读任务行。键缺席 = model:"auxiliary"。
Status ReadTaskConfig(const Json& value, TaskConfig* out);

// ---- 路线与推理等级解析 ----

/// 上游 select/capture 的等价实现：
///   任务 model 缺省/auxiliary -> 跟随共用；共用 automatic 按 candidates 顺序，
///   只有 provider 不存在/未列出该 model 才继续，全部未命中回落主模型；
///   共用是固定路由则直接用；任务 primary 跟随主模型；任务 fixed 直接用。
/// 缺主模型 -> kLlmUnavailable（上游 AUXILIARY_MODEL_UNAVAILABLE）。
Status ResolveRoute(const CommonConfig& common, const TaskConfig& task,
                     const ResolveEnv& env, Resolved* out);

/// 推理等级（上游 capture 的 configure）：
///   * 任务显式等级 -> 适用于任何来源；模型不支持时**发送前失败**
///     （kLlmUnsupportedContent，上游 UNSUPPORTED_REASONING_EFFORT）；
///   * 未指定 -> session-title 用模型支持的**最低**等级（defaultEffort:'lowest'，
///     忽略共用等级）。
/// 本内核 models[*].reasoning 只是「能力上限」（none/low/medium/high），没有上游的
/// efforts 列表，所以等价口径是：
///   cap=none -> 不支持任何思考（显式等级即失败；不指定则不发）；
///   cap=low  -> 支持 {low}；cap=medium -> {low,medium}；cap=high -> {low,medium,high}。
/// @param warning_out 非空时写入「显式等级不支持、已回落到最低」的提示（不致命）。
Status ResolveEffort(const TaskConfig& task, const std::string& cap,
                      const std::string& model_label, std::string* effort_out,
                      std::string* warning_out);

// ---- 标题请求的纯逻辑 ----

/// first-prompt-llm 的 system 提示词（逐句照抄上游 systemPrompt）。
std::string TitleSystemPrompt(std::size_t target_words, std::size_t target_cjk_chars);

/// 把消息帧成 JSON（上游 frameMessages）：用户文本不能破坏结构分隔符。
std::string FrameTitleMessages(const std::vector<std::pair<std::int64_t, std::string>>& messages);

/// 从模型输出取标题：**首个非空行**，去掉整行包裹的 1-3 个星号强调。
std::string TitleFromOutput(const std::string& text);

/// `session/title-llm-request` 预派发日志事件的 data（纯日志，不打开轮次、不是 surface）。
///
/// 上游依据（dsh-v0.4.0-alpha.1 packages/session/session-title-llm/src/index.ts:247）：
///   request.session.append('session/title-llm-request', {
///     titleProvider, messageSeqs, route, system, messages, maxTokens,
///     ...reasoningEffort === undefined ? {} : { reasoningEffort },
///   })
/// 落盘时机：`prepareCall` 之后、`call.stream(...)` 之前 —— 也就是「路由与执行控制都已
/// 解析、输入字节上限已通过」但**还没发请求**的那一刻。本内核没有 prepareCall，
/// 等价落点是「ResolveTitleRoute + FrameTitleMessages 长度检查之后、Stream 之前」。
///
/// messages 里只有**一条**用户消息（上游 createUserMessage）:
///   { content: [{type:'text', text: <帧>}], source: { kind: 'dsh-session-title-llm' } }
///
/// @param title_provider  提供方 id（写进 titleProvider）。
/// @param message_seqs    被引用的 user/message 的 seq（升序；空数组由调用方拒绝）。
/// @param provider        实际选中的路由 provider。
/// @param model           实际选中的路由 model。
/// @param system          system 提示词原文。
/// @param frame           已通过字节上限检查的用户输入（JSON 帧）。
/// @param max_tokens      输出上限。
/// @param reasoning_effort 实际下发的推理等级；**空串表示上游的 undefined**（该键整个缺席）。
/// @returns 事件的 data 对象（键序照上游：titleProvider/messageSeqs/route/system/
///          messages/maxTokens/[reasoningEffort]）。
Json TitleLlmRequestData(const std::string& title_provider,
                         const std::vector<std::int64_t>& message_seqs,
                         const std::string& provider, const std::string& model,
                         const std::string& system, const std::string& frame,
                         std::int64_t max_tokens, const std::string& reasoning_effort);

/// 终止原因（上游 SessionTitleLlmFinish 只认 stop/tool-calls/max-tokens）。
enum class TitleFinish { kStop, kToolCalls, kMaxTokens, kError, kAborted, kUnknown };

/// 由「终止原因 + 是否工具调用 + 正文」算最终标题（上游 titleFromResponse）：
///   工具调用 / max-tokens / 空文本一律算失败；成功时取首个非空行并规范化。
Status TitleFromResponse(const std::string& text, bool saw_tool_call,
                          TitleFinish finish, std::size_t max_bytes,
                          std::string* title_out);

}  // namespace auxiliary
}  // namespace dsh
