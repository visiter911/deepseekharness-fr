// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/compaction.h —— compaction（上下文压缩）纯函数层。
//
// 原版依据（一律实测核对；K = <DSH 安装目录>/node_modules/@deepseek-ai）：
//   * 计价     dsh-token-meter/src/estimate.ts:13-19（CHARS_PER_TOKEN=4、
//              BLOCK_OVERHEAD=4、ROLE_OVERHEAD=4）、:29-102（estimateStructuralBlock /
//              estimateContent / estimateSystemMessage / estimateMessage /
//              estimateToolsTokens）；
//   * 配置     dsh-compaction-basic/src/config.ts:20/:23/:75-77/:105-108、
//              220-227（resolveRetention）、230-241（validateRatioRetention）、
//              153-217（resolveCompactSpec，错误文本逐字照抄）；
//   * 选段     dsh-compaction-basic/src/region.ts:117-155（selectCompactableRange）；
//              工具配对 dsh-compaction/src/tool-pairing.ts:29-102；
//   * 事务     dsh-compaction-basic/src/region.ts:173-276（compactSurfaceRegion）、
//              308-334（assertCompactionInactive）、336-358（validateSurfaceRegion）、
//              360-384（prepareCompaction）、386-428（summarizeCompaction + 收缩校验）、
//              430-468（两类稳定性复核）、470-530（commitCompactionBody/complete）、
//              565-600（inspectCompactionEntryState）；
//   * 摘要     dsh-compaction-basic/src/summarizer.ts:22-23（标签）、:32-67（指令全文）、
//              :69-71（替换消息前言）、:188-194（frameSummary）、:196-211（max-tokens 硬失败）；
//   * 事件形状 dsh-compaction/src/types.ts:17-120、dsh-session/src/types.ts:470-529。
//
// 本模块**不认识 Engine、不碰文件、不发网络**：日志读/写、摘要模型调用、取消位都由
// 调用方（engine.cc 的接线）以回调注入，因此整个压缩语义可以离线单测
// （探针见 src/session/probes/compaction_probe.cc）。
//
// 三处**有意偏差**（都写进 COMPACTION.md，不许偷偷做）：
//   D1 计价只有启发式一轨。原版 measure() 的 tokens 是路由价（图片视觉 token 走
//      adapter 定价），heuristicTokens 才是固定启发式。本内核无图片输入，两轨恒等，
//      因此本模块只给一轨并同时填进两个字段（tokens == heuristic_tokens）。
//   D2 原版用异常表达失败，本模块用 Status（全库约定，见 core/status.h）。错误
//      message 文本逐字沿用原版，便于与桌面端日志对照；六类手动失败码另外用
//      CompactFailure 表达（原版 ManualCompactionError 的 code，见
//      dsh-compaction/src/index.ts:35-41）。
//   D3 原版 compaction/summary-error 瀑布允许「摘要失败 -> 重新取段重试」；本模块
//      提供 recover 回调钩子，S2 的接线传空（不重试），把失败如实上报 —— 这条是
//      设计文档 §9 的分阶段取舍，不是能力缺失的掩盖。
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/session/surface_fold.h"

namespace dsh {

// ---------------------------------------------------------------- 计价（estimate.ts）

/// 固定文本密度：4 字符 = 1 token（estimate.ts:13）。
inline constexpr int kCharsPerToken = 4;
/// 每个内容块的结构开销（estimate.ts:16）。
inline constexpr int kBlockOverhead = 4;
/// 每条消息的角色开销（estimate.ts:19，导出名 ROLE_OVERHEAD）。
inline constexpr int kRoleOverhead = 4;

/// JS 字符串长度口径：UTF-16 code unit 数（不是码点数、也不是字节数）。
///
/// 原版 estimate.ts 里的 block.text.length / JSON.stringify(x).length 都是 JS 的
/// string.length，即 UTF-16 码元数。UTF-8 里一个补充平面字符（如 emoji）占 4 字节
/// 但只算 2 个码元；按码点或字节数算都会与原版数字不可比。
std::size_t Utf16Length(std::string_view utf8);

/// 一个内容块的启发式价（estimate.ts:42-63 estimateContent 的块分支）。
/// @param block 内容块（type 为 text/reasoning/tool-call/其它）。
double EstimateBlockTokens(const Json& block);

/// 一组内容块的启发式价（estimate.ts:42-63）。
double EstimateContentTokens(const JsonArray& blocks);

/// system 角色的价（estimate.ts:73-80）：文本密度 + 角色开销，无逐块开销。
double EstimateSystemMessageTokens(const Json& message);

/// 一条消息的价（estimate.ts:88-91）。content 支持块数组与字符串两种形态。
double EstimateMessageTokens(const Json& message);

/// 工具声明的价（estimate.ts:99-102）：整段 tools JSON 的密度价 + 一个块开销。
/// @param tools request/header 里的 tools 数组；nullptr 或空数组时为 0。
double EstimateToolsTokens(const Json* tools);

/// 把一条会话事件投影成「原版形状」的 priced message（对齐
/// dsh-session/src/surface.ts:120-152 的 deriveEventMessage）。
///
/// 为什么不能直接价内核 wire 投影：wire 投影把 tool-call 折进 tool_calls、把
/// content 压成字符串，价会与原版（按 content block 计价）不可比。这里按原版
/// message 形状投影：user/message 的 data 本体、system/developer/assistant 的
/// data.message、tool/result 的 data.message；content 为空时投影成「无消息」。
/// @param event 会话事件（信封）。
/// @param out 成功时写入；事件不产生消息时返回 false（原版 deriveEventMessage 的 null）。
bool ProjectEventMessage(const Json& event, Json* out);

/// 一次 surface 计价的结果（原版 TokenMeasurement 的最小等价物）。
struct TokenMeasurement {
  /// 与 surface 节点一一对应（原版 measurement.nodes）。
  struct Node {
    std::int64_t seq = 0;
    /// 请求价。D1：本内核无图片，恒等于 heuristic_tokens。
    double tokens = 0;
    /// 阴影价协议用的固定启发式价（原版 heuristicTokens）。
    double heuristic_tokens = 0;
  };
  std::vector<Node> nodes;
  /// surface 节点价之和（原版 surfaceTokens）。
  double surface_tokens = 0;
  /// 请求压力 = tools 价 + surface 价（原版 baseline 的 estimated 分支 + delta）。
  /// 内核 loop 丢 usage（设计文档 K-10），没有 usage 基线可复用，只能用估算基线。
  double total_tokens = 0;
};

/// 按当前 surface 顺序给每个节点计价。
/// @param events  日志事件（store_->ReadAll 的原样输出）。
/// @param surface FoldSurface 的折叠结果（nodes/node_indices 与事件对齐）。
/// @param tools   最新 request/header 里的 tools；可为 nullptr。
/// @param out     成功时写入。
Status MeasureSurface(const std::vector<Json>& events, const SurfaceFoldResult& surface,
                      const Json* tools, TokenMeasurement* out);
// ---------------------------------------------------------------- 配置（config.ts）

/// 压缩策略（原版 CompactionPolicyConfig 的默认层）。
struct CompactPolicy {
  double threshold_ratio = 0.8;              ///< config.ts DEFAULT_THRESHOLD_RATIO
  std::int64_t headroom_tokens = 65536;      ///< config.ts:75
  /// 0.4：缺省 false = **引用态**（不保留原始尾部，改在检查点里引用近期对话）。
  /// retainRatio/retainTokens 只在 retain_tail=true 时校验并生效。
  bool retain_tail = false;
  /// retainRatio 与 retainTokens 互斥（config.ts:292-294）；两个 optional 都空表示
  /// 「继承上一层」，顶层解析时落成 retain_ratio=0.16（DEFAULT_RETAIN_RATIO）。
  std::optional<double> retain_ratio = 0.16;
  std::optional<std::int64_t> retain_tokens;
  /// 0.4 引用块预算：min(quoteRatio * contextWindow, quoteTokens)，quoteTokens=0 不引用。
  double quote_ratio = 0.16;
  std::int64_t quote_tokens = 32768;
  bool quote_before_summary = false;         ///< 引用块放 <compacted-summary> 前后
  bool include_failed_tool_calls = false;    ///< 引用块是否带上失败工具调用
  std::int64_t max_tokens = 65536;           ///< 缺省 = headroomTokens（config.ts:76）
  std::int64_t min_summary_tokens = 16384;   ///< 摘要请求输出下限
  std::int64_t max_summary_omissions = 3;    ///< 放不下时最多省略多少条最旧消息
  std::int64_t summary_tool_threshold_chars = 2048;
  std::int64_t summary_tool_head_chars = 1536;
  std::int64_t summary_tool_tail_chars = 448;
  std::int64_t max_pressure_failures = 3;    ///< 连续失败多少次后暂停压力摘要
  /// compactionRetries **已删除**（0.4.0-alpha.1）：保留字段会让人以为它还生效。
  std::int64_t max_overflow_retries = 1;     ///< config.ts:106
  bool auto_compaction = true;               ///< config.ts:108
  std::string summarization_provider;        ///< config.ts:102
  std::string summarization_model;           ///< config.ts:103
};

/// 按路由模型容量解析出的具体预算（原版 ResolvedCompactSpec）。
struct CompactSpec {
  std::int64_t context_window = 0;
  double threshold_ratio = 0.8;
  std::int64_t threshold_tokens = 0;
  /// 仅 retainTail=true 时参与选择（引用态下不使用）。
  std::int64_t retain_tokens = 0;
  bool retain_tail = false;
  /// 引用块预算 = min(quoteRatio * contextWindow, quoteTokens)（原版 without retainTail 时
  /// 按**整个窗口**缩放，不是按 messageBudget）。
  std::int64_t quote_tokens = 0;
  bool quote_before_summary = false;
  bool include_failed_tool_calls = false;
  std::int64_t max_tokens = 0;
  std::int64_t min_summary_tokens = 0;
  std::int64_t max_summary_omissions = 0;
  std::int64_t summary_tool_threshold_chars = 0;
  std::int64_t summary_tool_head_chars = 0;
  std::int64_t summary_tool_tail_chars = 0;
  std::int64_t max_pressure_failures = 0;
  std::int64_t max_overflow_retries = 0;
  std::string summarization_provider;
  std::string summarization_model;
};

/// 从设置层 Json 解析策略（config.ts:68-110 的 validatePolicy/resolveConfig）。
///
/// 只接受原版的键名（camelCase，task-81 决策 3），未知键报错而不是静默忽略
/// （config.ts:329-334 validateKeys）。错误文本逐字照抄原版（含字段名与非法值）。
/// 摘要请求该带什么 reasoningEffort（原版 compaction-basic/src/summarizer.ts:214-234）。
///
/// 上游语义（dsh-v0.4.0-rc.1，commit ebd9fad9f4）：摘要请求会复用对话前缀以命中
/// provider 的暖缓存；**当摘要的目标路由与「最新一次路由请求」的 route 相同**时，
/// 它沿用那次请求的 reasoningEffort，让参数与缓存里的请求一致。两个条件都要满足：
///   1. 最新路由请求的 provider+model 与摘要目标 provider+model **完全相同**；
///   2. 该模型确实支持这个档位（上游 `info.reasoning?.efforts.some(id === routedEffort)`）。
/// 任一不满足就**不带**该参数（返回值空串 = 请求里不写 reasoningEffort）。
///
/// 本内核的等价物（与 CurrentLlm 的能力上限口径一致）：`cap` 是当前模型声明的
/// reasoning 上限（none/low/medium/high），等价于上游 efforts 列表的上界：
///   cap=none  -> 只有 none 受支持；
///   cap=low   -> {none, low}；cap=medium -> {none, low, medium}；cap=high -> 全部。
/// @param routed_provider 最新路由请求的 provider（未知时传空串）。
/// @param routed_model    最新路由请求的 model（未知时传空串）。
/// @param routed_effort   最新路由请求实际下发的 reasoningEffort（未指定时传空串）。
/// @param target_provider 摘要目标 provider。
/// @param target_model    摘要目标 model。
/// @param cap 该摘要目标模型的能力上限（none/low/medium/high）。
/// @returns 要写进摘要请求的 reasoningEffort；空串表示不写该字段。
std::string SummaryReasoningEffort(const std::string& routed_provider,
                                   const std::string& routed_model,
                                   const std::string& routed_effort,
                                   const std::string& target_provider,
                                   const std::string& target_model,
                                   const std::string& cap);
/// @param config compaction namespace 的生效值（settings store 的 value/user 合成）。
/// @param out    成功时写入。
Status ResolveCompactPolicy(const Json& config, CompactPolicy* out);

/// 把策略按模型容量展开成具体预算（config.ts:153-217，逐字照抄三段式与错误文本）。
///
///   messageBudget  = contextWindow - reservedCompletionTokens
///   pressureBudget = messageBudget - headroomTokens
///   threshold      = floor(min(contextWindow * thresholdRatio, pressureBudget))
///   retain         = retainTokens ?? floor(messageBudget * retainRatio)
///   约束           retain < threshold
///
/// @param policy                    已校验的策略。
/// @param context_window            模型上下文窗口（正整数）。
/// @param reserved_completion_tokens 一次请求预留的输出 token（O）。
/// @param target_key                "provider/model"，只用于错误文本（原版 targetKey）。
/// @param out                       成功时写入。
Status ResolveCompactSpec(const CompactPolicy& policy, std::int64_t context_window,
                          std::int64_t reserved_completion_tokens,
                          const std::string& target_key, CompactSpec* out);

// ------------------------------------------------------- 自动压缩判定（pre-step）

/// 一次 pre-step 压力判定的结论（原版 compactIfNeeded('pressure') 的前半段）。
struct PressureDecision {
  /// 是否越过阈值、应当触发自动压缩。
  bool should_compact = false;
   /// 本次判定用的预算（`ResolveCompactSpec` 展开后原样带回，调用方据此选保留区）。
  CompactSpec spec;
  /// 实测请求压力（`TokenMeasurement::total_tokens`）。
  double measured_tokens = 0;
};

/// 按 rc3 `agent/pre-step` 语义判定本次 step 是否需要自动压缩。
///
/// 原版 `dsh-compaction-basic/src/index.ts:369-374`：
///   ```
///   const spec = resolveCompactSpec(policy, info.context.contextWindow, reservedCompletionTokens(header, info.defaultMaxTokens))
///   if (measurement.totalTokens < spec.thresholdTokens) return null   // 不压
///   ```
/// 即：**严格小于 threshold 才跳过**；等于或超过就要压。
///
/// 判定本身**只读**：不写事件、不改 surface，调用方拿到 `should_compact` 后再自行跑
/// `SelectCompactableRange` + `RunCompactionTransaction`。
///
/// 与手动路径的关系：手动压缩无视阈值（原版 index.ts:334-340 的 `context-overflow`
/// 同样绕过），所以这个函数**只用于自动路径**；手动仍直接调 `SelectCompactableRange`。
///
/// @param policy                     已校验的策略（`ResolveCompactPolicy` 的产物）。
/// @param context_window             目标路由模型的上下文窗口（正整数；<=0 视为「无容量」，
///                                   按原版 `TargetPressureConfigError` 语义返回错误）。
/// @param reserved_completion_tokens 本次请求预留的输出 token（O）。
/// @param target_key                 "provider/model"，只用于错误文本（原版 targetKey）。
/// @param measurement                `MeasureSurface` 的产物。
/// @param out                        成功时写入判定结论。
Status DecidePressure(const CompactPolicy& policy, std::int64_t context_window,
                      std::int64_t reserved_completion_tokens,
                      const std::string& target_key,
                      const TokenMeasurement& measurement, PressureDecision* out);

/// 便捷判据：只回答「要不要压」，不返回预算。
/// @returns `DecidePressure` 成功且 `should_compact` 为真时返回 true；失败按 `ok=false`。
Status ShouldCompact(const CompactPolicy& policy, std::int64_t context_window,
                     std::int64_t reserved_completion_tokens,
                     const std::string& target_key,
                     const TokenMeasurement& measurement, bool* should_compact);

// ---------------------------------------------------------------- 选段（region.ts）

/// 一个「当前 surface 位置区间」（原版 SurfaceSelection）。
struct SurfaceSelection {
  std::int64_t start = 0;                   ///< 区间首节点 seq
  std::int64_t end = 0;                     ///< 区间末节点 seq
  std::size_t start_idx = 0;                ///< 在 surface.nodes 里的下标
  std::size_t end_idx = 0;
  std::vector<std::int64_t> shadowed_seqs;  ///< 区间内全部节点 seq，按表面顺序
};

/// 工具配对平衡表（tool-pairing.ts:29-102 的纯函数版）。
///
/// 语义：一个 N 节点的 surface 有 N+1 个切点，cuts[i] 表示「节点 i 之前」是否平衡；
/// cuts[N] 是尾部切点。平衡 = 没有任何未应答的 tool-call 跨过该切点。
/// assistant/message 的 delta = tool-call 块数，tool/result 的 delta = -1，其余 0。
/// 负计数（tool/result 没有对应 tool-call）是坏表面，按原版抛错（返回 Status 错误）。
Status BuildToolPairingCuts(const std::vector<Json>& events,
                            const std::vector<std::int64_t>& nodes,
                            std::vector<bool>* cuts);

/// 校验一段显式区间能不能当压缩目标（region.ts:336-358）。
/// 四条：两端都在当前 surface、start 不晚于 end、start 前平衡、end 后平衡。
Status ValidateSurfaceRegion(const std::vector<Json>& events,
                             const std::vector<std::int64_t>& nodes, std::int64_t start,
                             std::int64_t end, SurfaceSelection* out);

/// 选出下一个可压缩区间（region.ts selectCompactableRange，0.4.0-alpha.1）。
///
/// 语义：区间 = [第一个非 system 节点, 切点)；切点从尾部往前：
///   1. 保留预算：keepFrom 越过「未读步骤起点」或累计到 retainTokens 的较大者；
///      **引用态**（retainTail=false）传 retain_tokens=0 —— 那时保留的只有未读步骤；
///   2. 再回退到「已应答且工具配对平衡」的切点（answered 判定见 region.ts）；
///   3. keepFrom <= firstIdx 表示没有可压区间 -> nullopt（一个字节都不写）。
/// @param events        日志事件（配对表要按事件内容算 delta）。
/// @param nodes         当前 surface 节点 seq（FoldSurface 的 nodes）。
/// @param measurement   同一 surface 的计价结果（长度与 seq 必须严格对齐）。
/// @param retain_tokens 保留下来的尾部预算（引用态传 0）。
/// @param keep_unread   是否保住未应答的输入步骤（**自动路径必须 true**；手动/compact 传 false）。
/// @param out           成功时写入；无可压区间为 nullopt。
Status SelectCompactableRange(const std::vector<Json>& events,
                              const std::vector<std::int64_t>& nodes,
                              const TokenMeasurement& measurement,
                              std::int64_t retain_tokens,
                              std::optional<SurfaceSelection>* out, bool keep_unread = true);

// ---------------------------------------------------------------- 事务状态（region.ts）

/// 会话当前的压缩入口状态（region.ts:565-600）。
struct CompactionEntryState {
  std::optional<int> open_turn;           ///< 从尾部第一个 turn/start|end 得来
  std::int64_t unmatched_start_seq = -1;  ///< 尾部倒扫到的未闭合 compaction/start（-1 = 无）
  std::string unmatched_compaction_id;
  std::int64_t latest_end_seed_seq = -1;  ///< 最新 session/end-seed（-1 = 无）
};

/// 尾部倒扫出入口状态（region.ts:566-600，提前终止条件同原版）。
Status InspectCompactionEntryState(const std::vector<Json>& events,
                                   CompactionEntryState* out);

// ------------------------------------------- 检查点引用块（recent-messages.ts，0.4）

/// 工具参数/结果的截断预算（原版 ToolResultLimits）。
struct ToolResultLimits {
  std::int64_t threshold_chars = 2048;
  std::int64_t head_chars = 1536;
  std::int64_t tail_chars = 448;
};

/// 承载真人或外部任务输入的 user source 类型（DIALOGUE_SOURCE_KINDS，8 个）。
bool IsDialogueSourceKind(const std::string& kind);

/// 码点数（原版 Array.from(text).length 的等价物，**不是**字节数也不是 UTF-16 长度）。
std::int64_t CountCodePoints(const std::string& text);

/// 中段截断（recent-messages.ts cutMiddle，逐字）：
///   "<head>\n[... <N> characters omitted ...]\n<tail>"
/// 只有码点数 > threshold 才截；否则原样返回。
std::string CutMiddle(const std::string& text, const ToolResultLimits& limits);

/// 把一段派生消息记录成检查点里的引用文本（recent-messages.ts recentMessages，逐字语义）：
///   * 从**最新**往前逐条累加，超过预算即停（整条消息整体取舍）；
///   * assistant 的工具调用与其结果同进同出（结果错误则整对省略，除非 failed_tool_calls）；
///   * user 只收 DIALOGUE_SOURCE_KINDS 的 8 类，image 只留名字、file 走句柄文本；
///   * 记录行首标记 `[User]` / `[Assistant]` / `[Tool call]` / `[Tool result]` / `[Tool error]`；
///   * 成品按对话顺序以空行连接（原版 kept.reverse().join('\n\n')）。
/// @param messages      派生消息数组（原版 Message[]，按对话顺序）。
/// @param budget_tokens 引用预算（min(quoteRatio*W, quoteTokens)）。
/// @param limits        工具参数/结果截断预算。
/// @param failed_tool_calls includeFailedToolCalls。
/// @param charge        单条消息计价回调（原版 price；测试可注入）。
/// @returns 非空时写入引用文本；没有可记录的消息时为空（函数返回 false）。
/// 摘要请求能容纳的最大输入（原版 output-cap.ts inputBudget，逐字）：
///   room = minSummaryTokens <= MARGIN*(SHARE-1) ? ceil(minSummaryTokens*SHARE/(SHARE-1))
///                                              : minSummaryTokens + MARGIN
///   预算 = contextWindow - room
inline constexpr std::int64_t kOutputCapMarginTokens = 32768;
inline constexpr std::int64_t kOutputCapMarginShare = 4;
std::int64_t SummaryInputBudget(std::int64_t min_summary_tokens, std::int64_t context_window);

/// 摘要请求收缩结果（0.4 shrink-and-retry）。
struct SummaryShrink {
  JsonArray messages;           ///< 收缩后的请求消息（必要时以 OmissionNote 开头）
  std::vector<std::int64_t> omitted_seqs;  ///< 被省略的最旧 shadowedSeqs
};

/// 把摘要请求缩到 inputBudget 之内（原版：先截长工具结果中段，再从**最旧**处丢弃消息）。
///
/// 语义：
///   * 每条消息按 EstimateMessageTokens 计价；被丢弃消息的 seq 记进 omitted_seqs；
///   * 丢弃上限 max_summary_omissions（**0 合法且表示「从不丢弃」** —— 直接失败）；
///   * 丢弃后若剩下部分不以 user 开头，前面加 OMISSION_NOTE（原版 OMISSION_NOTE）；
///   * 只丢 shadowed 区间内的消息，系统头（节点 0）永不丢。
/// @returns 成功时写入 shrink；放不下返回 kArgumentsInvalid + 上游 SummaryTooLargeError 文案。
Status ShrinkSummaryRequest(const JsonArray& messages, const std::vector<std::int64_t>& shadowed_seqs,
                            const std::vector<std::int64_t>& node_seqs,
                            std::int64_t min_summary_tokens, std::int64_t context_window,
                            std::int64_t max_summary_omissions, SummaryShrink* out);

bool BuildRecentMessagesText(const JsonArray& messages, std::int64_t budget_tokens,
                             const ToolResultLimits& limits, bool failed_tool_calls,
                             const std::function<double(const Json&)>& charge,
                             std::string* out);

/// 未闭合 start 视为占用（region.ts:308-320，错误文本逐字照抄）。
/// @param state 入口状态。
/// @param stage 操作名（写进错误文本，如 "compaction"）。
Status AssertNoActiveCompaction(const CompactionEntryState& state, const std::string& stage);

/// 手动压缩的六类失败码（dsh-compaction/src/index.ts:35-41）。
enum class CompactFailure {
  kNone = 0,
  kBusy,
  kCancelled,
  kChanged,
  kSummary,
  kCommit,
  kPersistence,
};

// ---------------------------------------------------------------- 摘要（summarizer.ts）

/// <compacted-summary> 开标签（summarizer.ts:22）。
extern const char* const kSummaryOpenTag;
/// </compacted-summary> 闭标签（summarizer.ts:23）。
extern const char* const kSummaryCloseTag;
/// 替换消息前言（summarizer.ts:70-71，逐字）。
extern const char* const kCheckpointPreamble;
/// 摘要指令全文（summarizer.ts:32-67，逐字；作为最后一条 user 消息追加）。
extern const char* const kCompactionInstruction;

/// 把安全摘要块包进 checkpoint 框架（summarizer.ts:188-194 frameSummary）：
///   [{text: preamble + "\n\n" + <compacted-summary>}, ...summary, {text: </compacted-summary>}]
JsonArray FrameSummary(const JsonArray& summary);

/// 0.4 检查点框架：在 FrameSummary 基础上，
///   * 前言后追加 `<recent-messages>` 说明句（recentMessagesNote，failed 两态）；
///   * 按 `quote_before_summary` 把引用块放在 `<compacted-summary>` 之前或之后。
/// @param quote 引用文本（空串 = 不引用，等价于 FrameSummary）。
JsonArray FrameSummaryWithQuote(const JsonArray& summary, const std::string& quote,
                                bool failed_tool_calls, bool quote_before_summary);

/// <recent-messages> 开/闭标签。
extern const char* const kRecentOpenTag;
extern const char* const kRecentCloseTag;
/// OMISSION_NOTE 文本（省略最旧消息后请求开头的 user 消息）。
extern std::string kOmissionNote;

/// 组装摘要调用的回放输入（region.ts:532-563 buildSummarizationInput）：
/// 节点 0 的 system message（若存在）+ 被遮蔽区间的派生消息，按表面顺序。
/// @param events        日志事件。
/// @param nodes         当前 surface 节点。
/// @param shadowed_seqs 被遮蔽区间的节点 seq（surface 顺序）。
/// @param messages_out  成功时写入消息数组（原版形状）。
Status BuildSummarizationMessages(const std::vector<Json>& events,
                                  const std::vector<std::int64_t>& nodes,
                                  const std::vector<std::int64_t>& shadowed_seqs,
                                  JsonArray* messages_out);

// ---------------------------------------------------------------- 事件构造（types.ts）

/// 一条待落盘事件；面事件的两个可选信封字段原样承载（null = 不写）。
struct PendingSessionEvent {
  std::string type;
  Json data;
  /// surfaceOp：null 表示不写（compaction/* 是 log-only）；replace 时写对象。
  Json surface_op;
  /// sourceEventSeqs：null 表示不写。
  Json source_event_seqs;
};

/// compaction/start 的 data（types.ts:24）：{compactionId, sourceCommandId?, turn}。
Json BuildCompactionStartData(const std::string& compaction_id,
                              const std::string& source_command_id,
                              std::optional<int> owner_turn);

/// compaction/end 的 data（types.ts:72）：{compactionId, sourceCommandId?, turn, error?}。
Json BuildCompactionEndData(const std::string& compaction_id,
                            const std::string& source_command_id,
                            std::optional<int> owner_turn, const std::string& error);

/// 一次摘要调用的记录（compaction/summary 的模型侧字段）。
struct SummaryRecord {
  JsonArray summary;     ///< 安全摘要块（只含 text）
  JsonArray raw_output;  ///< provider 原始输出块
  bool llm_stream_call = true;
  std::string provider;
  std::string model;
  std::int64_t max_tokens = 0;
  Json usage;  ///< 可空（内核 loop 丢 usage，见设计文档 K-10）

  /// 摘要调用的终止原因（llm 层 LlmFinishReason 的稳定小写名）。
  ///
  /// 为什么要存成字符串而不是枚举：本头文件对 llm 层一字不依赖
  /// （compaction.cc 只链 dsh_foundation，连 dsh_llm 都不链，见 src/session/CMakeLists.txt）；
  /// 而「被 token 上限截断」是一个**语义判定**，不是一个类型。
  /// 取值与 dsh/llm/openai.h 的 LlmFinishReasonName 逐字一致：
  /// `空串（未上报）/ "unknown" / "stop" / "max-tokens" / "tool-calls"`。
  /// 空串与 "unknown" 都表示「接线层没送或网关没给」，不当「正常结束」处理。
  std::string finish_reason;
};

/// compaction/summary 的 data（region.ts:491-505 + types.ts:34-67）。
/// 键集与顺序照抄原版：compactionId, sourceCommandId?, summary, rawOutput,
/// llmStreamCall, shadowedRange, shadowedSeqs, shadowedTokenCount, provider,
/// model, maxTokens?, usage?。
/// 摘要请求的裁剪/省略记录（0.4 事件的可选字段）。
struct SummaryRequestFacts {
  /// 因放不下而被**省略**的最旧 shadowedSeqs（空 = 全部进了请求）。
  std::vector<std::int64_t> omitted_seqs;
  /// 长工具结果被截中段时用的预算（空 = 全部原样）。
  bool tool_result_trimmed = false;
  ToolResultLimits tool_result_limits;
};

Json BuildCompactionSummaryData(const std::string& compaction_id,
                                const std::string& source_command_id,
                                const SummaryRecord& record,
                                const SurfaceSelection& selection,
                                std::int64_t shadowed_token_count,
                                const SummaryRequestFacts& facts = {});

/// 替换体 user/message 的 data（types.ts:369-381）：data 本体就是 message
/// （surface.ts:132-134），带 source{kind:'compact-checkpoint', compactionId}。
Json BuildCheckpointMessageData(const JsonArray& framed_summary,
                                const std::string& compaction_id,
                                const std::string& source_command_id);

/// 替换事件（region.ts:506-509）：user/message + surfaceOp{replace} +
/// sourceEventSeqs:[startEvent, summaryEvent, ...shadowedSeqs]。
PendingSessionEvent BuildCompactionReplaceEvent(const Json& checkpoint_message_data,
                                                std::int64_t start_seq,
                                                std::int64_t end_seq,
                                                std::int64_t start_event_seq,
                                                std::int64_t summary_event_seq,
                                                const std::vector<std::int64_t>& shadowed_seqs);

/// 收缩校验（region.ts:410-422）：框架后摘要的启发式价必须小于被遮蔽区间的请求价。
/// @param framed_summary        框架后的摘要块。
/// @param shadowed_route_tokens 被遮蔽区间的请求价（D1 下等于启发式价）。
/// @returns 通过时 ok；否则 kArgumentsInvalid，message 逐字照抄原版。
Status AssertSummarySmaller(const JsonArray& framed_summary, double shadowed_route_tokens);

// ------------------------------------------- 失败暂停门控（0.4 maxPressureFailures）

/// 摘要失败暂停的门控（原版 compaction-basic 的 noteFailure / noteSuccess 策略）。
///
/// 语义（逐条对齐原版）：
///   * 连续失败达到 `max_failures` 即暂停压力摘要；
///   * **一次「放不下」立即暂停**（不等计数）—— 原版 summarize 预算失败即 `pause()`；
///   * 摘要成功清零并恢复；
///   * 模型路由变化清零并恢复；
///   * `max_failures<=0` 视为不启用（永不暂停）。
///
/// 抽成独立类是为了可测：engine 的三个钩子（note_failure / note_success / is_paused）
/// 直接委托给它，测试用同一份实现验证策略，而不是另抄一份计数逻辑。
class CompactionPauseGate final {
 public:
  /// @param max_failures 达到多少次连续失败即暂停（<=0 = 不启用）。
  explicit CompactionPauseGate(std::int64_t max_failures = 3) : max_failures_(max_failures) {}

  /// 记一次失败；达到阈值暂停。
  void NoteFailure(const std::string& route);
  /// 「放不下」：**立即**暂停（原版 SummaryTooLargeError 分支）。
  void NoteBudgetFailure(const std::string& route);
  /// 成功：清零并恢复。
  void NoteSuccess();
  /// 当前是否暂停；路由变化（与上次记录不同）时自动清零并返回 false。
  bool IsPaused(const std::string& route);
  /// 连续失败计数（诊断/测试用）。
  std::int64_t failure_count() const { return failures_; }
  bool paused() const { return paused_; }

 private:
  void ObserveRoute(const std::string& route);

  std::int64_t max_failures_ = 3;
  std::string route_;
  std::int64_t failures_ = 0;
  bool paused_ = false;
};

// ---------------------------------------------------------------- 事务驱动（region.ts:173-276）

/// 事务 owner 口径：自动路径属于当前打开的 turn；手动路径写 turn:null。
enum class CompactionOwner { kCurrentTurn, kManual };

/// 事务的稳定性口径（region.ts:211-213）：
///   * 自动压缩要求整张 surface 未变（whole-surface）；
///   * 手动压缩只要求被选中的 span 仍是同一个、连续、等价的替换目标（selected-span）。
enum class CompactionStability { kWholeSurface, kSelectedSpan };

/// 事务依赖：全部由接线层注入，模块自己不碰 Engine/IO/网络。
struct CompactionDeps {
  /// 读整份日志（每次需要新快照时都会调；原版读 session 当前 surface）。
  std::function<Status(std::vector<Json>*)> read_events;
  /// 追加一条事件并返回其 seq；失败必须让事务可检测地半途（留孤儿 start）。
  std::function<Status(const PendingSessionEvent&, std::int64_t* seq_out)> append;
  /// 摘要调用：messages 是回放输入，tools 可为 nullptr，instruction 由接线层拼成
  /// 最后一条 user 消息（本模块不重复拼）；max_tokens 是显式覆盖（65536 级输出）。
  std::function<Status(const JsonArray& messages, const Json* tools, std::int64_t max_tokens,
                       SummaryRecord* out)>
      summarize;
  /// 摘要失败后的恢复钩子（原版 compaction/summary-error 瀑布）；空 = 不恢复（D3）。
  std::function<bool(const std::string& error, const std::vector<std::int64_t>& shadowed_seqs)>
      recover;
  /// 已取消（原版 signal.aborted / throwIfAborted 的四个位置）。
  std::function<bool()> is_cancelled;
  /// 手动路径成功关锁后的持久化点（原版 options.flush）。
  std::function<Status()> flush;
  /// O（输出预留）：来自路由模型的 max_output（task-81 决策 1，读不到回退 8192）。
  std::int64_t reserved_completion_tokens = 8192;
  /// 摘要调用的输出上限（原版 maxTokens 缺省 = headroomTokens = 65536）。
  std::int64_t summary_max_tokens = 65536;
  /// 摘要失败暂停：连续 maxPressureFailures 次后暂停压力摘要；成功或模型路由变化即恢复。
  /// 空 = 不启用（0.3 口径），保证旧调用点语义不变。
  std::function<bool()> is_paused;        ///< 当前是否处于暂停
  std::function<void()> note_failure;     ///< 记一次失败（达到阈值后自身置暂停）
  std::function<void()> note_success;     ///< 成功则清零并恢复
  std::function<std::string()> route_key;  ///< 当前模型路由（变化则恢复）
  std::function<std::int64_t()> summary_context_window;  ///< 摘要模型窗口（0 = 未知，不做收缩）
  /// 0.4 检查点引用块的解析预算（retainTail=false 时由 quoteRatio/quoteTokens 展开）。
  /// 空 = 沿用 0.3 口径（不引用），保证旧调用点行为不变。
  std::optional<CompactSpec> spec;
};

/// 事务入参。
struct CompactionRequest {
  CompactionOwner owner = CompactionOwner::kManual;
  CompactionStability stability = CompactionStability::kSelectedSpan;
  std::string source_command_id;  ///< 手动命令 id（自动路径为空）
  std::int64_t start = 0;         ///< 区间首节点 seq
  std::int64_t end = 0;           ///< 区间末节点 seq
};

/// 事务结果（CompactionResult，types.ts:94-120）。
struct CompactionResult {
  std::string compaction_id;
  std::string source_command_id;
  std::int64_t start_seq = 0;    ///< compaction/start 的 seq
  std::int64_t summary_seq = 0;  ///< compaction/summary 的 seq
  std::int64_t end_seq = 0;      ///< compaction/end 的 seq
  JsonArray summary;
  std::int64_t shadow_start = 0;
  std::int64_t shadow_end = 0;
  std::vector<std::int64_t> shadowed_seqs;
  std::int64_t shadowed_token_count = 0;
};

/// 跑一次压缩事务（region.ts:173-276 的逐阶段等价物）：
///   校验 -> 锁检查 -> owner -> compaction/start -> 计价+摘要 -> 收缩校验 ->
///   稳定性复核 -> compaction/summary -> replace(user/message) -> compaction/end
///   （恰好一次）。
///
/// 失败语义：任何错误都会尝试恰好一次 compaction/end{error}；**end 写失败则故意
/// 留孤儿 start**（原版 region.ts:240-251），让下一次可检测出「锁还占着」。
/// @param deps    依赖注入。
/// @param request 区间与 owner 口径。
/// @param out     成功时写入。
/// @param failure 失败时写入六类失败码（成功不改）。
Status RunCompactionTransaction(const CompactionDeps& deps, const CompactionRequest& request,
                                CompactionResult* out, CompactFailure* failure);

}  // namespace dsh
