// SPDX-License-Identifier: Apache-2.0
#include "dsh/loop/agent_loop.h"

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/loop/latest_reminder.h"
#include "dsh/loop/runtime_context.h"

namespace dsh {
namespace {

/// 事件时间用毫秒 epoch，与 WIRE-CONTRACT §4 的 time 字段一致。
std::int64_t NowMillis() {
  using namespace std::chrono;
  return static_cast<std::int64_t>(
      duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count());
}

std::string GetStr(const Json& obj, std::string_view key) {
  const Json* v = obj.find(key);
  return (v && v->is_string()) ? v->as_string() : std::string();
}

/// 是否全为空白字符（`trim() !== ''` 的 C++ 等价物）。
///
/// 只用于中断路径：原版 interruptedBlocks() 用 `block.text.trim() !== ''`
/// 过滤（dsh-llm/src/assembler.ts:177-178），纯空白块不进 content。
bool IsBlank(const std::string& text) {
  for (char c : text) {
    if (c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != '\f' && c != '\v') return false;
  }
  return true;
}

/// 一条消息的 source.kind；两种承载形状都认（与 runtime_context.cc:32-42 同口径）。
std::string MessageSourceKind(const Json& message) {
  const Json* source = message.find("source");
  if (source == nullptr || !source->is_object()) return std::string();
  return source->get_string("kind");
}

/// OpenAI 形状把 name/arguments 包在 function 里；扁平形状直接放在条目上。
const Json* FunctionOf(const Json& entry) {
  const Json* fn = entry.find("function");
  return (fn && fn->is_object()) ? fn : nullptr;
}

/// 预设追加到系统提示尾部的行为说明。
///
/// 原版每个预设是一份独立的模式清单（工具集合 + 提示词 + 能力声明）；
/// 这里只保留**能观测到的差异**：工具集合由 list_tools 过滤，
/// 提示词差异由这段文字表达。没有假装实现不存在的运行时能力。
std::string PresetHint(const std::string& preset) {
  if (preset == "ptc") {
    return "\nMode: PTC. You may call several tools in one step, then filter, "
           "organize, deduplicate, count or summarize the results in bulk.";
  }
  if (preset == "minimal") {
    return "\nMode: minimal. You have only a terminal tool. Everything is done "
           "by running commands; do not expect file or search tools.";
  }
  if (preset == "cordis") {
    return "\nMode: creator. You can extend DSH itself by writing plugins that "
           "add features or interface, and by combining tools and prompts into "
           "your own modes.";
  }
  return "";
}

Json MakeBlock(const char* type, const std::string& text) {
  Json block;
  block["type"] = Json(std::string(type));
  block["text"] = Json(text);
  return block;
}

/// reasoning 块专用的建块函数：正文 + provider 原生签名。
///
/// 为什么签名要进 content 块：原版把 thinking 块的 thinkingSignature 持久化在
/// **source.replayState** 里（dsh-llm-pi-ai/src/replay.ts:17-20、94-115：
/// `blocks[i] = {type:'reasoning', thinkingSignature?}`，与 content 块下标对齐），
/// 而 content 块本身只有 `{type:'reasoning', text}`（dsh-llm/src/types.ts:74-78）。
/// 本内核没有 replayState 信封（那是一整套 {kind,version,api,provider,model,
/// stopReason,blocks} 的形状，stopReason 等字段当前没有采集通道），所以把
/// thinkingSignature 直接放在 reasoning 块上 —— 这是**有意的偏差**，已在
/// 任务报告里登记：读侧（engine.cc 的历史 -> LlmMessage）对块的
/// signature / thinkingSignature 两个键名都认，因此存哪一侧都能回传。
///
/// 空签名时不写该键：没有思考签名的 provider（openai / anthropic 关思考）产生
/// 的事件形状与改动前逐字节相同。
Json MakeReasoningBlock(const std::string& text, const std::string& signature) {
  Json block = MakeBlock("reasoning", text);
  if (!signature.empty()) block["signature"] = Json(signature);
  return block;
}

/// 内核兜底系统提示段落在排序中的 order。
///
/// 为什么定 1000：桌面 @deepseek-ai/dsh-system-prompt 的 SECTION_ORDERS 里 1000
/// 是第一条工具说明段（TOOL_BASH），而这段兜底文案讲的正是「你能用这些工具、
/// 怎么选」，同一个位置最自然。由此得到期望顺序：
///   harness:identity(-1000) < deployment:persona-prefix(0) < 内核兜底(1000)
///   < deployment:persona-suffix(10200)
/// 也就是插件作者的本意：预设的前缀/后缀夹住内核正文。
constexpr double kFallbackSectionOrder = 1000;

/// 「当前工作目录」在 system prompt 里的位置。
///
/// 原版 rc2 `packages/core/system-prompt/src/index.ts:235` 的
/// `CONTEXT_ORDERS.WORKING_DIRECTORY = 100`；条目名与文本见
/// `packages/context/working-directory-context/src/index.ts:18,35-40,41-47`：
///   name = 'working-directory:current'，required: true，interpolate: false，
///   text = `Current working directory: ${JSON.stringify(path)}.`
/// 本内核把它作为一条**隐式**段落参与排序（同兜底段落的做法），于是它永远
/// 排在所有默认段落（≥ kFallbackSectionOrder）之前，且不与插件段落撞名。
constexpr double kWorkingDirectorySectionOrder = 100;
constexpr char kWorkingDirectorySectionName[] = "working-directory:current";

/// 一条待拼接的系统提示段落（已求值）。
struct PromptPiece {
  std::string name;
  double order = 0;
  std::string text;
  bool complete = false;
};

/// 按 order 升序、同 order 按 name 的 code-unit 序排（与桌面 comparePromptSections 一致）。
bool PromptPieceLess(const PromptPiece& a, const PromptPiece& b) {
  if (a.order != b.order) return a.order < b.order;
  return a.name < b.name;
}

/// 拼成最终系统提示：丢掉空文本、段落之间用空行分隔（与桌面 renderPrompt 一致）。
std::string JoinPromptPieces(const std::vector<PromptPiece>& pieces) {
  std::string out;
  for (const PromptPiece& piece : pieces) {
    if (piece.text.empty()) continue;
    if (!out.empty()) out += "\n\n";
    out += piece.text;
  }
  return out;
}

/// 工具结果转成模型可读文本：工具自己给 text 时优先，否则整个结果序列化。
std::string ToolResultText(const Json& result) {
  if (result.is_string()) return result.as_string();
  if (result.is_object()) {
    const Json* text = result.find("text");
    if (text && text->is_string()) return text->as_string();
  }
  return result.is_null() ? std::string() : result.dump();
}

/// 工具失败的结构化身份：原版 `data.error` 的**完整**形状。
///
/// 原版依据（逐条核实，file:line 见下）：
///   * `data.error` 就是 `result.error.info` **原样搬运**，不包装、不补字段 ——
///     dsh-tools/src/batch.ts:252-266（BatchSettlement.commit；
///     编译产物 dsh-tools/lib/pipeline.js:196-213）。
///     skip 的合成结果走同一条路：batch.ts:271-280 / lib/pipeline.js:220-235。
///   * info 的字段集只有 {name, code} —— dsh-tools/src/contracts.ts:270-276：
///       export interface ToolErrorInfo { name: string; code: string; reason?: string }
///     reason?: 是「durable projections preserve it but model-facing content does
///     not include it」的可选逃生口；原版四个构造点
///     （pipeline.ts:700 approvalDenial、:774 toolAbortedResult、
///       :788 toolAbortedBeforeDispatchResult、batch.ts:277 skip）
///     **只给 {name, code}**，全仓无一处给 reason 赋值，所以这里也不写。
///   * name 是**错误类名**（HarnessError 的 new.target.name，dsh-error/src/index.ts:13-21），
///     不是工具名；code 是各子包导出的稳定常量码（SCREAMING_SNAKE）。
///   * info 只在抛出的是 HarnessError 时才存在 —— pipeline.ts:689-696 errorInfo()：
///       return error instanceof HarnessError ? { name: error.name, code: error.code } : undefined
///     非 HarnessError 的失败 data.error **整个缺席**，只剩 message.isError 与
///     content 里的 'Error: …' 文本。所以「反推不出身份」时本内核也不写 data.error，
///     绝不拿兜底码充数（`TOOL_ERROR` 正是这样的自创码，已删除）。
struct ToolErrorIdentity {
  /// 错误类名；空表示「无身份」，不写 data.error。
  ///
  /// 为什么是 std::string 而不是 const char*：身份有两个来源 —— message 文本
  /// 特征（编译期字面量）与 Status.details 的结构化 JSON（运行期解析结果，
  /// 见 IdentityFromDetails）。后者活不过解析函数的作用域，必须持有所有权。
  std::string name;
  /// 稳定码值；name 非空时必非空。
  std::string code;
};

bool StartsWith(std::string_view text, std::string_view prefix) {
  return text.size() >= prefix.size() && text.compare(0, prefix.size(), prefix) == 0;
}

bool Contains(std::string_view text, std::string_view needle) {
  return text.find(needle) != std::string_view::npos;
}

/// 稳定码的字符集：SCREAMING_SNAKE（A-Z / 0-9 / _）。
///
/// 用途见 IdentityFromDetails：它是「这份 details 到底是不是错误身份」的
/// 判别式之一，不是文案匹配 —— 见下面 IdentityFromDetails 为什么不直接信 details。
bool LooksLikeErrorCodeValue(std::string_view text) {
  if (text.empty()) return false;
  for (const char c : text) {
    const bool upper = c >= 'A' && c <= 'Z';
    const bool digit = c >= '0' && c <= '9';
    if (!upper && !digit && c != '_') return false;
  }
  return true;
}

/// 错误类名的字符集：首字母大写、其余字母数字（HarnessError 的类名形态）。
bool LooksLikeErrorClassName(std::string_view text) {
  if (text.empty() || text.front() < 'A' || text.front() > 'Z') return false;
  for (const char c : text) {
    const bool upper = c >= 'A' && c <= 'Z';
    const bool lower = c >= 'a' && c <= 'z';
    const bool digit = c >= '0' && c <= '9';
    if (!upper && !lower && !digit) return false;
  }
  return true;
}

/// 结构化身份通道：从 `Status.details` 里读原版 `error.info` 的 `{name, code}`。
///
/// 这是本文件**唯一**的身份来源；文本特征匹配（InferToolErrorIdentity 里的
/// StartsWith/Contains 分支）只是给「没有结构化通道的旧产生方」兜底。
///
/// 为什么 details 能承载它：`Status` 自带 details（JSON 文本）通道，产错方
/// 可以给结构化载荷；engine.cc 的审批拒绝已经这么做了 ——
/// `ApprovalErrorDetails()`（engine.cc:311-317）写
/// `{"name":"ApprovalError","code":"APPROVAL_*"}`，四值分型的三个码
/// （error-codes.ts:11-18）都是 SCREAMING_SNAKE。所以审批身份**不必再从
/// 中文文案反推**：改文案不再影响 data.error，这正是本任务要断开的隐式契约。
///
/// 为什么不能「details 里只要有 name/code 就信」：details 在本内核是通用的
/// 结构化载荷，不止错误身份一种 —— settings/store.cc 放 {code}，
/// waterfall.cc 放 {code, message, error}，bridge_forward.cc / ws_client.cc
/// 直接放**上游原始响应体**。上游响应体完全可能恰好带 name/code 两个键，
/// 那是数据不是身份。所以接受条件收紧成「**恰好两个键、都是非空字符串、
/// 且各自符合原版词法的形态**」，三条同时成立才认：
///   * 键集恰好是 {name, code}（多一个 reason 之类的都不认 —— 原版四个
///     构造点只给这两个键，contracts.ts:270-276 的 reason 没有任何
///     构造点赋值，见 ToolErrorIdentity 的说明）；
///   * name 形如错误类名（LooksLikeErrorClassName）；
///   * code 形如稳定码（LooksLikeErrorCodeValue）。
/// 误判的代价是双向的：认错了会给模型/客户端一个**假身份**（比缺席更坏，
/// 与 task-76「宁可缺席也不编」同一条原则），所以判别式刻意偏严。
///
/// @param status 失败状态（携带 details）。
/// @param out 命中时写入；未命中不改动。
/// @returns 是否从 details 拿到了身份。
bool IdentityFromDetails(const Status& status, ToolErrorIdentity* out) {
  if (out == nullptr || status.details().empty()) return false;
  Json details;
  if (!Json::Parse(status.details(), &details).ok()) return false;
  if (!details.is_object()) return false;
  // 恰好两个键。注意 Json 的 object() 保留重复键，这里用 size 判等就已经
  // 排除重复键的形状（重复 name 会得到 3 个成员）。
  if (details.object().size() != 2) return false;
  const std::string name = details.get_string("name");
  const std::string code = details.get_string("code");
  if (name.empty() || code.empty()) return false;
  if (!LooksLikeErrorClassName(name) || !LooksLikeErrorCodeValue(code)) return false;
  out->name = name;
  out->code = code;
  return true;
}

/// 取一条失败 Status 的原版身份 (错误类名, 稳定码)，两个通道按优先级：
///
///   1. **结构化通道（首选）**：`Status.details` 里的 `{name, code}`
///      （见 IdentityFromDetails）。产错方直接给原版身份，**与文案无关** ——
///      改中文文案不会再有静默降级。
///   2. **文本特征兜底**：没有 details 的历史产错方，按 (Status 码, 失败文本)
///      反推。这里的 StartsWith/Contains 是**兼容垫片**，不是契约：
///      新增产错方应给 details，不要往这里加分支。
///
/// 为什么需要反推：本内核的 `call_tool` 返回 Status，原版那一对
/// {name, code} 来自各子包的 HarnessError 子类（pipeline.ts:689-696 的
/// errorInfo 只在 instanceof HarnessError 时给）。本内核把它放在 details 里，
/// 形状与原版 error.info 逐字一致。
///
/// 兜底映射表（本内核 call_tool 实际能产生的码；engine.cc 的执行分发器）：
///   Unsupported + 'unknown tool: …'      -> ToolNotFoundError / UNKNOWN_TOOL
///       contracts.ts:292-308（ToolNotFoundError extends HarnessError，
///       code 'UNKNOWN_TOOL'）；pipeline.ts:276-278 在解析不到工具时抛它。
///   ArgumentsInvalid                     -> ToolArgsError / INVALID_ARGS
///       dsh-tools/src/schema.ts:461-471（构造码 'INVALID_ARGS'）、
///       :598-601（execute 校验失败即抛）。
///   Forbidden + 沙箱 denial marker        -> FsError / FS_SANDBOX_DENIED
///       dsh-fs-sandbox/src/index.ts:161、:175（new FsError(…, 'FS_SANDBOX_DENIED')）；
///       dsh-tool-fs/src/sandbox.ts:139-143（原样重抛 FsError）。
///   （审批三档**不在**兜底表里：它们走上面的结构化通道。engine.cc 的
///     ApprovalDeniedStatus 把 {ApprovalError, APPROVAL_REJECTED |
///     APPROVAL_CANCELLED | APPROVAL_UNAVAILABLE} 放进 details，
///     所以 cancelled / unavailable 也能表达 —— 早先只有 rejected 能命中，
///     另外两档因为「ErrorCode 只有 kForbidden 一种」而被迫缺席。）
///   GatewayInternal + 'is not attached'  -> ToolContextUnavailableError / TOOL_CONTEXT_UNAVAILABLE
///       contracts.ts:310-325（「工具缺它需要的注入服务」时抛的正是它）。
///   NotFound + 'no such background job:' -> JobError / JOB_NOT_FOUND
///       dsh-jobs/src/error.ts:16-24（JOB_ERROR_CODES 含 JOB_NOT_FOUND）、:30-42。
/// 明确**不映射**（原版信息在本内核已被抹掉，宁可缺席也不编）：
///   * fs 工具的一切失败：engine.cc 把 ToolResult 折成
///     `Status::Error(ErrorCode::kIo, r.text)`，原版的 FS_NOT_FOUND /
///     FS_PERMISSION_DENIED / FS_IO_ERROR 等码在此丢失（fs_tools.cc 的 meta.code
///     里只剩 gateway 码），无法从文本可靠区分；
///   * web_search / web_fetch 失败：原版是 WebError 的 WEB_* 开放码表
///     （dsh-web/src/types.ts:200-208 明说 open-string），本内核同样只剩 kIo；
///   * shell / pwsh 启动失败：原版 SubprocessError 的 SUBPROCESS_* 需要 errno
///     才能分辨（dsh-subprocess/src/error.ts:15-23），本内核只剩一句文本；
///   * pty / 其他 kNotFound、kParse、kTransport、kGatewayInternal 的其余情形。
bool InferToolErrorIdentity(const Status& status, ToolErrorIdentity* out) {
  if (out == nullptr) return false;
  // 1) 结构化通道优先：details 里带原版 {name, code} 就直接用，**完全不看文案**。
  //    审批拒绝（engine.cc 的 ApprovalDeniedStatus）就走这条，
  //    所以「改动那句中文文案」不再影响 data.error —— 隐式契约到此断开。
  if (IdentityFromDetails(status, out)) return true;
  // 2) 兜底：没有结构化通道的产错方，仍按 (码, 文本特征) 反推。
  //    这些分支的文案匹配是**向下兼容历史产生方**，不是契约：新增产错方
  //    应当直接给 details（见 IdentityFromDetails），不要往这里加分支。
  const ErrorCode code = status.code();
  const std::string& message = status.message();
  switch (code) {
    case ErrorCode::kUnsupported:
      if (StartsWith(message, "unknown tool: ")) {
        *out = ToolErrorIdentity{"ToolNotFoundError", "UNKNOWN_TOOL"};
        return true;
      }
      return false;
    case ErrorCode::kArgumentsInvalid:
      *out = ToolErrorIdentity{"ToolArgsError", "INVALID_ARGS"};
      return true;
    case ErrorCode::kForbidden:
      if (StartsWith(message, "[sandbox: file access denied under ")) {
        *out = ToolErrorIdentity{"FsError", "FS_SANDBOX_DENIED"};
        return true;
      }
      // 审批拒绝**不再在这里匹配**：engine.cc 的 ApprovalDeniedStatus 把原版
      // {name:"ApprovalError", code:"APPROVAL_*"} 放进了 Status.details，
      // 上面 IdentityFromDetails 已经接住它（rejected / cancelled / unavailable
      // 三个码都能表达，而不是只有 rejected 一个）。
      //
      // 历史：这里曾经是 `Contains(message, "用户拒绝了这条命令")` —— 中文文案
      // 成了唯一契约，改一句文案 data.error 就静默消失，且 cancelled /
      // unavailable 两档根本表达不出来（本任务修的正是这两件事）。
      // 现在文本匹配只可能出现在「真的有人只给 kForbidden + 文本」时；
      // 本内核已无这样的审批产生方，所以这里不保留任何「用户拒绝」字样匹配。
      return false;
    case ErrorCode::kGatewayInternal:
      if (Contains(message, "is not attached")) {
        *out = ToolErrorIdentity{"ToolContextUnavailableError", "TOOL_CONTEXT_UNAVAILABLE"};
        return true;
      }
      return false;
    case ErrorCode::kNotFound:
      if (StartsWith(message, "no such background job:")) {
        *out = ToolErrorIdentity{"JobError", "JOB_NOT_FOUND"};
        return true;
      }
      return false;
    default:
      return false;
  }
}

// ============================================================================
// assistant/message 的 usage 与 stream（task-135 / 作业 K1）
// ============================================================================
//
// 为什么需要这两个东西：原版 append('assistant/message') 的 data 里带
//   {turn, step, message, usage?, stream}（dsh-agent-loop/src/agent.ts:582-589），
// 其中
//   * stream 是本 attempt 的**紧凑流记录**（AssistantStreamRecord[]），是
//     首 token 与解码时长的唯一载体
//     （dsh-session-stats/src/projection.ts:135-158 的 assistantStreamFirstTokenTime）；
//   * usage 是 provider 报的 TokenUsage（dsh-token-meter/src/usage-projection.ts:82-86
//     的 usageOf：先取 data.usage，取不到才回落到 stream 里最后一条 usage raw chunk）。
// 本内核此前两样都没有，所以客户端两侧投影都只能空转（本任务要修的就是这个）。

/// 一条 usage 记录归一成原版 TokenUsage（dsh-llm/src/types.ts:182-196）。
///
/// 为什么需要归一：原版**适配层**就已经把 provider 原生 usage 翻成 TokenUsage
/// （dsh-llm-pi-ai/src/stream.ts:24-32 的 mapUsage），chunk 里带的就是它；
/// 而本内核 llm 层（openai.cc 的 on_usage / anthropic.cc 的 BuildUsageJson）
/// 直接透传 provider 形状的 JSON 文本（openai.cc:1268-1291 ParseUsage、
/// anthropic.cc:802-819 BuildUsageJson），转换这一环缺在 loop 这一层。
///
/// 两条 provider 口径（逐条照抄，不合并成一条含糊规则）：
///
/// **A) anthropic 原生三桶**（判据：usage 里有 input_tokens 键）——
///   pi-ai/dist/api/anthropic-messages.js:497-504 与 :657-683：
///     input      = input_tokens
///     output     = output_tokens
///     cacheRead  = cache_read_input_tokens
///     cacheWrite = cache_creation_input_tokens
///   注意 anthropic 的 input_tokens **本来就是未缓存部分**（缓存读写单独报），
///   所以这里**不能**再减 cacheRead（那会算成负数）。
///
/// **B) OpenAI 兼容口径**（其余情况）——
///   pi-ai/dist/api/openai-completions.js:1174-1190（parseChunkUsage）：
///     prompt     = prompt_tokens
///     cacheRead  = prompt_tokens_details.cached_tokens，没有则 prompt_cache_hit_tokens，
///                  再没有则顶层 cached_tokens
///     cacheWrite = prompt_tokens_details.cache_write_tokens
///     input      = max(0, prompt - cacheRead - cacheWrite)
///     output     = completion_tokens
///   「先 details.cached_tokens、再 prompt_cache_hit_tokens、再顶层 cached_tokens」
///   这条链逐字照 :1175 的空值合并（**存在即取**，哪怕值是 0；写成「或」运算会把
///   显式报 0 命中的网关当成「没报」）。
///
/// 最后一段照 mapUsage（dsh-llm-pi-ai/src/stream.ts:24-32）：
///     totalTokens = input + output + cacheRead + cacheWrite（**自算**，不用
///                   provider 的 total_tokens：原版 totalTokens 就是 pi-ai
///                   自己算的这个数，openai-completions.js:1197）
///     cacheReadTokens / cacheWriteTokens **只在 > 0 时出现**（stream.ts:29-30 的
///       条件展开，注释明确 "pi-ai reports zeros, not absence" —— 0 是「没有」
///       不是「报了 0」）
///     reasoningTokens 原版 mapUsage **不产出**（它把 reasoning 折进 output，
///       stream.ts:19-20 的注释），所以这里也不写。
///
/// @param usage provider 形状的 usage JSON（anthropic 原生 / openai-chat 原始 /
///              openai-responses 归一后的任一种）。
/// @param out   成功时写入 TokenUsage 对象。
/// @returns 无法映射（不是对象）时返回 false —— 调用方**不写** data.usage，
///          与 usage-projection.ts:126 的「取不到样本就不动状态」同口径。
bool NormalizeUsageToTokenUsage(const Json& usage, Json* out) {
  if (out == nullptr || !usage.is_object()) return false;
  std::int64_t input = 0;
  std::int64_t output = 0;
  std::int64_t cache_read = 0;
  std::int64_t cache_write = 0;
  if (usage.find("input_tokens") != nullptr) {
    // A) anthropic 原生三桶。
    input = usage.get_int64("input_tokens", 0);
    output = usage.get_int64("output_tokens", 0);
    cache_read = usage.get_int64("cache_read_input_tokens", 0);
    cache_write = usage.get_int64("cache_creation_input_tokens", 0);
  } else {
    // B) OpenAI 兼容口径。
    const std::int64_t prompt = usage.get_int64("prompt_tokens", 0);
    output = usage.get_int64("completion_tokens", 0);
    const Json* details = usage.find("prompt_tokens_details");
    const Json* details_cached =
        (details != nullptr && details->is_object()) ? details->find("cached_tokens") : nullptr;
    if (details_cached != nullptr && details_cached->is_number()) {
      cache_read = details_cached->as_int64();
    } else if (const Json* hit = usage.find("prompt_cache_hit_tokens");
               hit != nullptr && hit->is_number()) {
      cache_read = hit->as_int64();
    } else if (const Json* top = usage.find("cached_tokens");
               top != nullptr && top->is_number()) {
      cache_read = top->as_int64();
    }
    if (details != nullptr && details->is_object()) {
      if (const Json* write = details->find("cache_write_tokens");
          write != nullptr && write->is_number()) {
        cache_write = write->as_int64();
      }
    }
    input = prompt - cache_read - cache_write;
    if (input < 0) input = 0;  // Math.max(0, …)
  }
  JsonObject token_usage;
  token_usage.emplace_back("inputTokens", Json(input));
  token_usage.emplace_back("outputTokens", Json(output));
  // 键序与 mapUsage 的展开顺序一致：total 在 cacheRead 之前（stream.ts:28-30）。
  token_usage.emplace_back("totalTokens", Json(input + output + cache_read + cache_write));
  if (cache_read > 0) token_usage.emplace_back("cacheReadTokens", Json(cache_read));
  if (cache_write > 0) token_usage.emplace_back("cacheWriteTokens", Json(cache_write));
  *out = Json(JsonObject(std::move(token_usage)));
  return true;
}

/// 一次 attempt 的紧凑流记录（原版 AssistantStreamAccumulator 的等价物）。
///
/// 逐条对齐 dsh-llm/src/assistant-stream.ts:100-194 的 push 判据：
///   * text-delta / reasoning-delta -> 打包成 text-chunks / reasoning-chunks
///     （条件：**上一条记录**是同类同 index，且时间差可安全相加；否则新开 run）；
///   * tool-call-delta -> 打包成 tool-call-chunks（条件：上一条是 tool-call run
///     且 index / id / name 的**存在性与值**都相同）；id 为空或 name 显式空串时
///     **不打包**，整条存 raw（:138-141）；
///   * block-start / block-end / usage / finish -> 一律 raw chunk 记录
///     （:168-173 的四个 case 一起落到 records.push({type:'chunk',time,chunk})）；
///   * 其它类型（内核特有的 tool_calls 批次帧）同样存 raw —— 见下面的偏差 D2。
///
/// 记录形状逐字照 :21-44：
///   text-chunks      {type, time0, index, dt, texts}            （:21-27）
///   tool-call-chunks {type, time0, index, dt, id, name?, args}  （:35-43）
///   raw chunk        {type:'chunk', time, chunk}                （:44）
/// dt 是**相邻成员的时间差**（validateRun:513-515 要求长度 = 成员数 - 1，且加到
/// time0 上仍是安全整数），所以「什么时候到的」不丢：客户端能把逐条到达时刻
/// 还原出来（sessionStats 的首 token 就是这么算的）。
///
/// **偏差 D1**（登记进报告）：原版 push 遇到非法 index / 非字符串 text 会**抛
/// TypeError**（:116-117、:131-137 的校验），本内核不用异常跨模块，改成返回
/// Status 错误 —— 语义等价：原版那个 TypeError 也是让整个 attempt 失败
/// （agent.ts:500-505 的 try 接住后走 assistant/attempt 结算），本内核对应
/// 「call_model 回调返回错误」，是同一条路径。
///
/// **偏差 D2**（同样登记）：原版 StreamChunk 联合（dsh-llm/src/types.ts:496-508）
/// 里没有内核这种 {type:'tool_calls'} **批次帧**（engine.cc on_delta:6303-6321
/// 把整段工具调用一次性交给 StepChunks），原版对应物是逐条 tool-call-delta 增量。
/// 批次帧在这里按「非增量帧存 raw」处理 —— 原版 raw 记录本来就是**原样保留**的
/// 通道（:44、:168-173），不拆成假增量：拆了就等于伪造原版从未产生过的 delta 边界。
class AssistantStreamRecorder final {
 public:
  /// 追加一条 chunk 并记住它的到达时刻。
  ///
  /// @param chunk 引擎真正推给客户端的那个 chunk（与发出去的一模一样，不改写 ——
  ///              原版 accumulator 收的也是模型层交出来的那个，agent.ts:500-503）。
  /// @param time  毫秒 epoch 到达时刻（原版 agent.ts:501 push 里 Date.now()）。
  Status Push(const Json& chunk, std::int64_t time) {
    if (!chunk.is_object()) {
      return Status::Error(ErrorCode::kGatewayInternal,
                           "assistant stream chunk must be a lossless JSON object");
    }
    const std::string type = chunk.get_string("type");
    if (type == "text-delta" || type == "reasoning-delta") {
      std::int64_t index = 0;
      if (!ReadDeltaIndex(chunk, &index)) return BadIndex(type);
      const Json* text = chunk.find("text");
      if (text == nullptr || !text->is_string()) {
        return Status::Error(ErrorCode::kGatewayInternal,
                             "assistant stream " + type + " text must be a string");
      }
      const RunKind kind = type == "text-delta" ? RunKind::kText : RunKind::kReasoning;
      if (kind_ == kind && run_index_ == index) {
        AppendRunMember(text->as_string(), time);
        return Status();
      }
      JsonObject record;
      record.emplace_back("type", Json(std::string(kind == RunKind::kText
                                                       ? "text-chunks" : "reasoning-chunks")));
      record.emplace_back("time0", Json(time));
      record.emplace_back("index", Json(index));
      record.emplace_back("dt", Json(JsonArray{}));
      JsonArray texts;
      texts.push_back(Json(text->as_string()));
      record.emplace_back("texts", Json(std::move(texts)));
      records_.push_back(Json(JsonObject(std::move(record))));
      SetRun(kind, index, time);
      return Status();
    }
    if (type == "tool-call-delta") {
      std::int64_t index = 0;
      if (!ReadDeltaIndex(chunk, &index)) return BadIndex(type);
      const Json* id = chunk.find("id");
      if (id == nullptr || !id->is_string()) {
        return Status::Error(ErrorCode::kGatewayInternal,
                             "assistant stream tool-call-delta id must be a string");
      }
      const std::string id_text = id->as_string();
      // name 的**存在性**要单独记：:143-149 的 sameName 判据是「两边都有 name
      // 或都没有，且值相同」—— 所以「有没有 name」本身就是打包条件的一部分。
      const Json* name = chunk.find("name");
      const bool has_name = name != nullptr;
      std::string name_text;
      if (has_name) {
        if (!name->is_string()) {
          return Status::Error(ErrorCode::kGatewayInternal,
                               "assistant stream tool-call-delta name must be a string");
        }
        name_text = name->as_string();
      }
      const Json* args = chunk.find("argumentsDelta");
      if (args == nullptr || !args->is_string()) {
        return Status::Error(ErrorCode::kGatewayInternal,
                             "assistant stream tool-call-delta argumentsDelta must be a string");
      }
      // :138-141：id 为空或 name 显式为空串 -> 整条存 raw，不打包。
      if (id_text.empty() || (has_name && name_text.empty())) {
        PushRaw(chunk, time);
        return Status();
      }
      const bool same_name =
          kind_ == RunKind::kToolCall && has_name_ == has_name && name_text == run_name_;
      if (kind_ == RunKind::kToolCall && run_index_ == index && id_text == run_id_ &&
          same_name) {
        Json& record = records_.back();
        record["dt"].array().push_back(Json(time - last_member_time_));
        record["args"].array().push_back(Json(args->as_string()));
        last_member_time_ = time;
        return Status();
      }
      JsonObject record;
      record.emplace_back("type", Json(std::string("tool-call-chunks")));
      record.emplace_back("time0", Json(time));
      record.emplace_back("index", Json(index));
      record.emplace_back("dt", Json(JsonArray{}));
      record.emplace_back("id", Json(id_text));
      if (has_name) record.emplace_back("name", Json(name_text));
      JsonArray args_list;
      args_list.push_back(Json(args->as_string()));
      record.emplace_back("args", Json(std::move(args_list)));
      records_.push_back(Json(JsonObject(std::move(record))));
      run_id_ = id_text;
      has_name_ = has_name;
      run_name_ = name_text;
      SetRun(RunKind::kToolCall, index, time);
      return Status();
    }
    // block-start / block-end / usage / finish：raw 记录。
    //
    // usage 走一处**形状修正**（偏差 D3，登记进报告）：原版 StreamChunk 联合里
    // usage chunk 的载荷**本身就是 TokenUsage**（dsh-llm/src/types.ts:502
    // `| { type: 'usage'; usage: TokenUsage }`），因为归一发生在适配层
    // （dsh-llm-pi-ai/src/stream.ts:24-32 的 mapUsage）；而本内核的归一只能落在
    // 这一层（llm 层透传的是 provider 原生形状）。所以这里把记录里那份 chunk 的
    // usage 换成归一后的 TokenUsage —— 只有这样 stream 才满足原版契约，客户端的
    // 兜底路径（dsh-token-meter/src/usage-projection.ts:85 的
    // lastAssistantStreamChunk(stream,'usage')、以及 flutter 侧同名实现）才读得出
    // 四桶。live 帧里发的仍是 provider 原生形状（那是 engine.cc 的事，不在本任务
    // 可改范围，已写进报告「接线需求」）。
    //
    // usage 另外进「本 attempt 的 usage 样本」槽：BlockAssembler.push 的
    // case 'usage' -> this._usage = chunk.usage（assembler.ts:85-88）是**无条件
    // 覆盖**（last-wins），所以 anthropic 的 message_start + message_delta 两条
    // usage 最终留下的是后一条。
    Json recorded = chunk;
    if (type == "usage") {
      const Json* usage = chunk.find("usage");
      Json token_usage;
      if (usage != nullptr && NormalizeUsageToTokenUsage(*usage, &token_usage)) {
        usage_ = token_usage;
        has_usage_ = true;
        recorded["usage"] = std::move(token_usage);
      }
    }
    PushRaw(recorded, time);
    return Status();
  }

  /// 本 attempt 的紧凑流记录（原版 assistant-stream.ts:111-114 的 stream 快照）。
  const JsonArray& records() const noexcept { return records_; }

  /// 本 attempt 最后一条 usage 的 TokenUsage；没报过返回 nullptr
  /// （原版 assistant-stream.ts:126-129 的 usage getter，取不到是 undefined）。
  const Json* usage() const noexcept { return has_usage_ ? &usage_ : nullptr; }

 private:
  enum class RunKind { kNone, kText, kReasoning, kToolCall };

  /// index 必须是**非负**整数（原版 safeIndex:81-86 拒负数、拒非安全整数）。
  bool ReadDeltaIndex(const Json& chunk, std::int64_t* out) const {
    const Json* index = chunk.find("index");
    if (index == nullptr || !index->is_number()) return false;
    const std::int64_t value = index->as_int64();
    if (value < 0) return false;
    *out = value;
    return true;
  }

  Status BadIndex(const std::string& type) const {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "assistant stream " + type + " index must be a non-negative integer");
  }

  /// 追加一个增量成员到当前 run 的 tail（时间差写进 dt）。
  void AppendRunMember(const std::string& text, std::int64_t time) {
    Json& record = records_.back();
    record["dt"].array().push_back(Json(time - last_member_time_));
    record["texts"].array().push_back(Json(text));
    last_member_time_ = time;
  }

  void SetRun(RunKind kind, std::int64_t index, std::int64_t time) {
    kind_ = kind;
    run_index_ = index;
    last_member_time_ = time;
  }

  /// 存一条 raw chunk 记录。raw 记录会**打断**打包（原版判据看的是「上一条
  /// 记录」，上一条变成 raw 之后同类增量只能新开 run，:119-125 的 previous 判断）。
  void PushRaw(const Json& chunk, std::int64_t time) {
    JsonObject record;
    record.emplace_back("type", Json(std::string("chunk")));
    record.emplace_back("time", Json(time));
    record.emplace_back("chunk", chunk);
    records_.push_back(Json(JsonObject(std::move(record))));
    kind_ = RunKind::kNone;
    has_name_ = false;
    run_name_.clear();
    run_id_.clear();
  }

  JsonArray records_;
  Json usage_;
  bool has_usage_ = false;

  // 打包游标（原版把 lastTime 存在 run 记录里；这里拆成成员，语义相同）。
  RunKind kind_ = RunKind::kNone;
  std::int64_t run_index_ = -1;
  std::int64_t last_member_time_ = 0;
  std::string run_id_;
  bool has_name_ = false;
  std::string run_name_;
};

/// 累积一次 step（准确说：一个 attempt）的模型输出。
///
/// 只认 WIRE-CONTRACT §3.3 的 chunk 类型做**内容**累积；同时把**整条 chunk 流**
/// 原样喂给 AssistantStreamRecorder —— 后者是 assistant/message 的 data.stream
/// 来源（task-135）。usage / finish 这类不带内容的 chunk 不进内容桶，但必须进
/// 流记录：原版 Accumulator 把它们存成 raw chunk 记录（assistant-stream.ts:168-173），
/// 而客户端的 token 计量与首 token 时间全靠这条流
/// （dsh-token-meter/src/usage-projection.ts:82-86、dsh-session-stats/src/projection.ts:132-158）。
class StepChunks final {
 public:
  struct ToolCall {
    std::string id;
    std::string name;
    std::string args;
  };

  Status Consume(const Json& chunk) {
    if (!chunk.is_object()) return Status();
    const std::string type = chunk.get_string("type");
    // 先落流记录：它按**到达顺序**保存原文，与下面按类型分桶的内容累积并行，
    // 两套状态互不影响（原版 assembler 与 accumulator 也是各存一份，
    // assistant-stream.ts:59-71 push 同时喂两者）。
    {
      const Status recorded = stream_.Push(chunk, NowMillis());
      if (!recorded.ok()) return recorded;
    }

    // 0.4：记下终止原因与「被调低的上限」，供 agent/request-finish 判截断重发
    // （原版 reason.kind==='max-tokens' 且 reason.maxTokens !== undefined）。
    if (type == "finish") {
      const Json* reason = chunk.find("reason");
      if (reason != nullptr && reason->is_object()) {
        finish_kind_ = reason->get_string("kind");
        const Json* max_tokens = reason->find("maxTokens");
        if (max_tokens != nullptr && max_tokens->is_number()) {
          finish_max_tokens_ = max_tokens->as_int64(0);
        }
      }
    }
    if (type == "reasoning-delta" || type == "reasoning") {
      const Json* text = chunk.find("text");
      if (text && text->is_string()) reasoning_ += text->as_string();
      // 思考块签名（anthropic 的 signature_delta）：帧上可能只带签名、不带
      // text（引擎侧就是这么发的，见 engine.cc 的 on_delta），所以要**独立于
      // text 判断**地收。按到达顺序追加，与原版
      // anthropic-messages.js:603-604 的 block.thinkingSignature += 同语义。
      if (const Json* sig = chunk.find("signature");
          sig != nullptr && sig->is_string() && !sig->as_string().empty()) {
        reasoning_signature_ += sig->as_string();
      }
    } else if (type == "text-delta" || type == "text") {
      const Json* text = chunk.find("text");
      if (text && text->is_string()) text_ += text->as_string();
    } else if (type == "block-end") {
      // 流式分片已累加过的块不再重复累加，只补「无 delta、直接给整块」的适配层。
      const Json* block = chunk.find("block");
      if (block && block->is_object()) {
        const std::string block_type = block->get_string("type");
        const Json* text = block->find("text");
        if (block_type == "reasoning") {
          if (reasoning_.empty() && text && text->is_string()) reasoning_ = text->as_string();
          // 整块收口（无 delta 的适配层）也带签名：引擎侧 block-end 就把签名
          // 放在 block.signature 上（assistant_stream.cc 的 BlockEnd）。
          if (const Json* sig = block->find("signature");
              sig != nullptr && sig->is_string() && reasoning_signature_.empty()) {
            reasoning_signature_ = sig->as_string();
          }
        } else if (block_type == "text") {
          if (text_.empty() && text && text->is_string()) text_ = text->as_string();
        } else if (block_type == "tool-call") {
          AddCall(*block, true);
        }
      }
    }

    // 两种工具调用载体：数组（OpenAI tool_calls）与单条增量帧。
    const Json* calls = chunk.find("tool_calls");
    if (calls == nullptr) calls = chunk.find("toolCalls");
    if (calls != nullptr && calls->is_array()) {
      for (const Json& entry : calls->array()) {
        if (entry.is_object()) AddCall(entry, false);
      }
    }
    if (type == "tool-call" || type == "tool_call") AddCall(chunk, false);
    return Status();
  }

  const std::string& reasoning() const noexcept { return reasoning_; }
  /// 思考块的 provider 原生签名（可能为空：provider 不签名 / 关思考）。
  const std::string& reasoning_signature() const noexcept { return reasoning_signature_; }
  const std::string& text() const noexcept { return text_; }
  const std::vector<ToolCall>& calls() const noexcept { return calls_; }
  /// 0.4：终止原因与「被调低的上限」（原版 finish.reason.kind / reason.maxTokens）。
  const std::string& finish_kind() const noexcept { return finish_kind_; }
  std::int64_t finish_max_tokens() const noexcept { return finish_max_tokens_; }
  /// 本 attempt 的紧凑流记录（assistant/message 的 data.stream，原版必填键）。
  const JsonArray& stream_records() const noexcept { return stream_.records(); }
  /// 本 attempt 最后一条 usage 的 TokenUsage；没报过为 nullptr（原版该键可缺）。
  const Json* usage() const noexcept { return stream_.usage(); }

 private:
  /// @param complete true 表示 entry 携带完整参数（整块收口），false 表示流式分片需追加。
  void AddCall(const Json& entry, bool complete) {
    const std::string id = GetStr(entry, "id");
    const Json* fn = FunctionOf(entry);
    std::string name = entry.get_string("name");
    if (name.empty() && fn != nullptr) name = GetStr(*fn, "name");

    std::string args;
    const Json* raw = entry.find("arguments");
    if (raw == nullptr && fn != nullptr) raw = fn->find("arguments");
    if (raw != nullptr) args = raw->is_string() ? raw->as_string() : raw->dump();

    if (!id.empty()) {
      for (ToolCall& call : calls_) {
        if (call.id != id) continue;
        if (!name.empty()) call.name = name;
        if (complete) {
          call.args = args;
        } else {
          call.args += args;
        }
        return;
      }
    }

    ToolCall call;
    // 无 id 的适配层按到达顺序编号，保证 tool/call 与 tool/result 仍能配对。
    call.id = id.empty() ? "call_" + std::to_string(calls_.size() + 1) : id;
    call.name = name;
    call.args = args;
    calls_.push_back(std::move(call));
  }

  std::string reasoning_;
  std::string reasoning_signature_;
  std::string text_;
  std::vector<ToolCall> calls_;
  std::string finish_kind_;
  std::int64_t finish_max_tokens_ = 0;
  /// 整条 chunk 流的紧凑记录 + usage 样本（原版 AssistantStreamAttempt 的两项状态）。
  AssistantStreamRecorder stream_;
};

}  // namespace

AgentLoop::AgentLoop(LoopCallbacks cb) : cb_(std::move(cb)) {
  // 设置值在 Engine 侧已经 clamp 过；这里再兜一层：<=0 视为「没配」，回默认。
  if (cb_.max_steps <= 0) cb_.max_steps = kMaxSteps;
}

std::int64_t AgentLoop::EmitEvent(const std::string& type, Json data,
                                  const char* surface_op) {
  if (!cb_.emit) return 0;
  const std::int64_t seq = seq_++;
  JsonObject envelope;
  envelope.emplace_back("type", Json(type));
  envelope.emplace_back("seq", Json(seq));
  envelope.emplace_back("time", Json(NowMillis()));
  // surface 标记是**信封级**字段，不是 data 里的字段：原版
  // session.append(type, data, {surfaceOp:'append'}) 把 intent 放在事件外层
  // （dsh-agent-loop/src/agent.ts:962-968；持久化必填见
  // dsh/docs/persistence-catalog.md:8304-8311 的 surfaceOp required 表）。
  // 只有五种表面事件带它；turn/step/tool-call 等不带。
  if (surface_op != nullptr) envelope.emplace_back("surfaceOp", Json(std::string(surface_op)));
  envelope.emplace_back("data", std::move(data));
  const Json envelope_json = Json(std::move(envelope));
  // 0.4 attempt END 的 outcome 需要「那条 durable 事件**落盘后的** seq」。
  // 本内核的落盘汇聚点是接线层的 emit：它在 AppendEvent 前按折叠器游标现取 seq，
  // 所以真值只能由它**回传**（const Json& 形参改不了内容，早先那句
  // `envelope_json.get_int64("seq")` 读到永远是自己写的值，是无效代码）。
  // 回传 0（或没接线）时退回本 loop 的分配值。
  const std::int64_t committed = cb_.emit(envelope_json);
  return committed > 0 ? committed : seq;
}

void AgentLoop::SetRuntimeContextFromEvents(std::vector<Json> events) {
  // 原版 RuntimeContextProjection 构造函数（runtime-context.ts:134-143）：
  // 先按会话历史恢复一次「当前保留的那份快照」，之后由 session/event 跟进。
  runtime_context_.RestoreFromEvents(events);

  // ---- 轮号续接（原版 phase.turn 的等价物）----
  //
  // 原版一个 Agent 实例贯穿整个会话，phase.turn 是**跨轮累加**的
  // （dsh-agent-loop/lib/index.js:742 `const turn = phase.turn + 1`、
  //  :748 `phase.turn = turn`），所以第二轮记 turn/start{turn:2}。
  //
  // 本内核每轮新建 AgentLoop（= 原版一次 loop 实例），turn_count_ 从 0 起，
  // 不恢复就会「第二轮又写 turn:1」——日志里出现两个 turn:1，客户端底部
  // 按 turn 去重后显示「1 轮 2 步」而不是「2 轮 2 步」（实测复现）。
  //
  // 续接口径：取日志里**已出现过的最大 turn 号**，下一个就是 max+1。
  // 为什么用 max 而不是「最后一条 turn 结束号」：分叉/重放出来的日志可能
  // 尾部有乱序，max 是不会倒退的那个口径；而 turn 号本身只增不减。
  std::int64_t max_turn = 0;
  for (const Json& event : events) {
    if (!event.is_object()) continue;
    if (event.get_string("type") != "turn/start") continue;
    const Json* data = event.find("data");
    if (data == nullptr || !data->is_object()) continue;
    const std::int64_t turn = data->get_int64("turn", 0);
    if (turn > max_turn) max_turn = turn;
  }
  // 只抬高不降低：同一 loop 实例内若已经跑过轮次，计数器比日志更权威
  // （日志写盘可能滞后），所以取两者较大值。
  if (max_turn > turn_count_) turn_count_ = static_cast<int>(max_turn);
}

Json AgentLoop::BuildRequest(const std::string& model, const std::string& provider) const {
  Json request;
  request["provider"] = Json(provider);
  request["model"] = Json(model);
  request["stream"] = Json(true);
  request["messages"] = Json(history_);
  // 工具声明：不发给模型，它就不知道能调工具，永远不会发 tool_calls。
  if (cb_.list_tools) {
    std::vector<Json> tools = cb_.list_tools();
    if (!tools.empty()) {
      JsonArray arr;
      for (auto& t : tools) arr.push_back(std::move(t));
      request["tools"] = Json(std::move(arr));
    }
  }
  return request;
}

Status AgentLoop::EndTurnWithError(int turn, ErrorCode code, const std::string& message) {
  Json data;
  data["turn"] = Json(static_cast<std::int64_t>(turn));
  Json error;
  error["message"] = Json(message);
  error["code"] = Json(std::string(ErrorCodeName(code)));
  Json reason;
  reason["kind"] = Json(std::string("error"));
  // WIRE-CONTRACT 未固定 error 的内层字段：同时给扁平的 message 与结构化的 error，
  // 两种消费方都能读到原因，且不改变 kind 的判别语义。
  reason["message"] = Json(message);
  reason["error"] = std::move(error);
  data["reason"] = std::move(reason);
  EmitEvent("turn/end", std::move(data));
  return Status::Error(code, message);
}

Status AgentLoop::EndTurnCancelled(int turn) {
  Json data;
  data["turn"] = Json(static_cast<std::int64_t>(turn));
  Json reason;
  reason["kind"] = Json(std::string("cancelled"));
  data["reason"] = std::move(reason);
  EmitEvent("turn/end", std::move(data));
  // 返回成功：取消不是故障。调用方靠 reason.kind 区分，
  // 引擎侧不该因为用户按了停止就记 stderr / 触发目标续跑。
  return Status();
}

/// 把注入的跨轮历史规整成**规范消息形状**（块数组 + tool-call 块）。
///
/// 为什么要这一步：会话层从日志派生的历史是 **wire 形状**
/// （engine.cc 的 RebuildHistoryFromEvents:3936-3949 把 tool-call 写成
/// assistant 顶层的 `tool_calls:[{id,type:'function',function:{...}}]`，
/// content 是**字符串**），而内核 llm 层的消息转换只认块数组里的
/// `{type:'tool-call'}`（engine.cc:4114-4132，与 openai.cc:501-537 的
/// BuildAssistantMessage 同一条路径）。不规整的后果实测过：跨轮的
/// assistant(tool_calls) 会被整条丢掉 —— 只剩配对的 tool 消息，服务端 400。
///
/// 规范形状的原版依据（wire 形状属于适配层，不属于消息模型）：
///   * dsh-llm/src/types.ts:111-119  ToolCallBlock {type:'tool-call', id, name, arguments}
///   * dsh-llm/src/types.ts:149       ContentBlock 联合里 'tool-call'
///   * dsh-llm/src/message.ts:299-306 createToolResultMessage：tool 结果消息
///     `{role:'tool', source:{kind,callId}, toolCallId, content:<blocks>, isError}`
///   * 派生侧 dsh-session/src/surface.ts:120-152 deriveEventMessage 返回的正是
///     **块数组**的 Message（不是 wire 形状），所以「注入历史 = 规范形状」
///     与原版 deriveMessages() 的返回口径一致。
///
/// 只做形状搬运，不增删内容：字符串 content 包成一个 text 块；assistant 顶层
/// `tool_calls` 逐条搬成 tool-call 块；tool 消息的 `tool_call_id` 同时补上
/// 内核对内的 camelCase 写法（engine.cc:4137-4139 两种都认，这里只是让两种
/// 承载不再依赖下游的兼容分支）。
void NormalizeInjectedHistory(JsonArray* history) {
  if (history == nullptr) return;
  for (Json& m : *history) {
    if (!m.is_object()) continue;
    // content：字符串 -> 单个 text 块。
    if (const Json* content = m.find("content");
        content != nullptr && content->is_string()) {
      JsonArray blocks;
      Json block(JsonObject{});
      block["type"] = Json(std::string("text"));
      block["text"] = Json(content->as_string());
      blocks.push_back(std::move(block));
      m["content"] = Json(std::move(blocks));
    }
    // assistant 顶层 reasoning / reasoning_signature -> content 里的 reasoning 块
    // （task-92）。
    //
    // 为什么在这层搬：会话层从日志派生的历史是 **wire 形状**（见上面的说明），
    // 而内核 llm 层的消息转换只认**块数组**里的 reasoning 块
    // （engine.cc 的 content 分流：t == "reasoning" || t == "thinking"）。
    // engine.cc 的 RebuildHistoryFromEvents 把思考投影成顶层
    // reasoning/reasoning_signature 两个键（这样既不改既有 content 字符串的形状、
    // 也不会把思考混进正文），由这里搬成规范块 —— 与 tool_calls 的搬法同一条路。
    //
    // 顺序：reasoning 块必须在 text 块**之前**（agent_loop.cc 的 content_of 与
    // anthropic-messages.js:1134-1168 都是思考先行；块序决定回传的 content 顺序，
    // 服务端对 thinking 块的位置有要求）。
    if (m.get_string("role") == "assistant") {
      const std::string reasoning = m.get_string("reasoning");
      const std::string reasoning_sig = m.get_string("reasoning_signature");
      if (!reasoning.empty() || !reasoning_sig.empty()) {
        Json block(JsonObject{});
        block["type"] = Json(std::string("reasoning"));
        block["text"] = Json(reasoning);
        if (!reasoning_sig.empty()) block["signature"] = Json(reasoning_sig);
        JsonArray blocks;
        blocks.push_back(std::move(block));
        const Json* content = m.find("content");
        if (content != nullptr && content->is_array()) {
          for (const Json& b : content->array()) blocks.push_back(b);
        } else if (content != nullptr && content->is_string() && !content->as_string().empty()) {
          Json text_block(JsonObject{});
          text_block["type"] = Json(std::string("text"));
          text_block["text"] = Json(content->as_string());
          blocks.push_back(std::move(text_block));
        }
        m["content"] = Json(std::move(blocks));
        // 顶层字段搬走后删掉（理由同 tool_calls：两个权威同时存在会让下游各读一半）。
        JsonObject rebuilt;
        for (const auto& kv : m.object()) {
          if (kv.first == "reasoning" || kv.first == "reasoning_signature") continue;
          rebuilt.push_back(kv);
        }
        m = Json(JsonObject(std::move(rebuilt)));
      }
    }
    // assistant 顶层 tool_calls -> content 里的 tool-call 块（openai-completions.js
    // :1027-1052 的反向映射；字段 id/name/arguments 一一对应）。
    if (m.get_string("role") == "assistant") {
      const Json* calls = m.find("tool_calls");
      if (calls != nullptr && calls->is_array() && !calls->array().empty()) {
        JsonArray blocks;
        const Json* content = m.find("content");
        if (content != nullptr && content->is_array()) blocks = content->array();
        for (const Json& entry : calls->array()) {
          if (!entry.is_object()) continue;
          const Json* fn = entry.find("function");
          Json block(JsonObject{});
          block["type"] = Json(std::string("tool-call"));
          block["id"] = Json(entry.get_string("id"));
          block["name"] = Json(entry.get_string("name").empty() && fn != nullptr
                                   ? fn->get_string("name")
                                   : entry.get_string("name"));
          const std::string args = fn != nullptr ? fn->get_string("arguments") : std::string();
          block["arguments"] = Json(args);
          blocks.push_back(std::move(block));
        }
        m["content"] = Json(std::move(blocks));
        // 顶层 wire 字段搬走后删掉：留在消息上会让「块数组 + tool_calls」两个
        // 权威同时存在，下游各读一半就分叉。
        //
        // Json 没有 erase，JsonObject 是 std::vector<std::pair<...>>，按值重建
        // 一份不含该键的对象即可（键序保留，其余成员原样拷贝）。
        JsonObject rebuilt;
        for (const auto& kv : m.object()) {
          if (kv.first == "tool_calls") continue;
          rebuilt.push_back(kv);
        }
        m = Json(JsonObject(std::move(rebuilt)));
      }
    }
    // tool 消息：内核对内的 camelCase 键补齐（值相同，不改变语义）。
    if (m.get_string("role") == "tool" && m.find("toolCallId") == nullptr) {
      const std::string call_id = m.get_string("tool_call_id");
      if (!call_id.empty()) m["toolCallId"] = Json(call_id);
    }
  }
}

Status AgentLoop::RunTurn(const std::string& user_text, const std::string& model,
                          const std::string& provider) {
  if (!cb_.call_model) {
    return Status::Error(ErrorCode::kGatewayInternal, "loop: call_model is not provided");
  }
  const int turn = ++turn_count_;

  // 注入历史先规整形状（见 NormalizeInjectedHistory 的说明）：会话层给的是
  // wire 形状，本循环内部与 llm 层要的是块数组形状。
  NormalizeInjectedHistory(&history_);

  // 首轮补一条 system message：只说「你能用工具、怎么用」，不说业务。
  // （本轮 user 的入历史位置见下面的 CommitUserMessage：原版在 system 之后才
  // append user，lib/index.js:867 -> :873-879，所以它不在 RunTurn 开头。）
  // 没有它时模型经常回「我没有文件访问能力」——即使 tools 已经声明，
  // 它也会按训练里的默认假设回答（实测踩过）。
  //
  // 插件段落（ctx.systemPrompt）**不改变**上面这段兜底文案：它始终作为一条
  // 隐式段落参与排序（order = kFallbackSectionOrder），注册与否只决定「除了它
  // 还有没有别的段落」，兜底文案本身由声明表决定（见 has_tool 那几条）。
  // 排序规则与桌面 @deepseek-ai/dsh-system-prompt 一致：
  // 段落按 order 升序、同 order 按 name 的 code-unit 序，段落之间空行分隔；
  // complete=true 的段落成为唯一系统提示（其余全丢）。
  // 系统提示只在「渲染文本与历史里那条 system 的文本不同」时补。
  //
  // 早先的条件是 history_.empty()，只在**第一条消息**那一轮成立。现在引擎会
  // 从会话事件注入跨轮历史（engine.cc 的 RunPrompt），第二轮起 history_ 非空，
  // 于是 system message 再也不会被插入 —— 模型从第二轮开始就丢掉「你有工具、
  // 工具怎么用」这段关键指令，表现为反复 cd/ls 试探环境（实机截图里连发
  // 4 条 ls/cd、思考 2 分 15 秒）。
  //
  // 现在改成与**历史里已有的那条**比文本：一致就不提交（不重复往日志里追加
  // 相同 system 节点），不一致才提交新的一条 system/message 事件。
  // ---- 注入历史里的 system 节点：先归位到最前，再取有效文本 ----
  //
  // 原版 surface 第 0 号节点是 system（DSH-B.md:96），deriveMessages 按 surface
  // 顺序投影（dsh-session/src/index.ts:1079-1100）。旧内核的对数顺序是
  // user/message（prompt 入口先写）-> turn/start -> step/start -> system/message，
  // 派生出来的历史里 system 落在 user 之后，所以这里靠 stable_partition 纠正。
  // task-44 之后日志顺序已经是 [system, user]（user 改在 step 内、system 之后写），
  // 这段归位对**新日志**是幂等的空操作；保留它是为了升级前落盘的旧会话：
  // 那些日志里 user 在前，重放时仍需要把 system 提到最前，否则请求里 system
  // 不在最前会被 pi-ai openai-completions.js convertMessages 当「system 段落
  // 更新」渲染，且前缀随轮次漂移（缓存命中率归零）。
  // 只有「日志顺序里 system 确实不是第 0 条」时才归位，避免对新日志做无谓搬动。
  std::stable_partition(history_.begin(), history_.end(),
                        [](const Json& m) { return m.get_string("role") == "system"; });

  // 一条历史消息的「可读文本」：两种 content 承载形状都要认。
  //
  // 为什么必须两种都认：引擎注入的跨轮历史来自日志投影
  // （engine.cc 的 RebuildHistoryFromEvents:3828-3831），那里按 **wire 口径**
  // 产出 `content` 是**字符串**；而本 turn 内新追加的 system/assistant/tool
  // 消息是**块数组**。只认数组会让「有效系统提示」恒为空串，于是每一轮都判定
  // 「渲染文本 != 已有文本」而再追加一条**逐字节相同**的 system/message ——
  // 实测第 2 轮请求就出现位置 0 与 4 两条相同 system，日志每轮多一个节点。
  // 原版的判据只比**文本**，与承载形状无关：
  //   dsh-agent-loop/src/runtime-context.ts:105-106
  //     const latest = nodes.findLast(node => node.text !== '') ?? head
  //   :112  if (latest.text === rendered) return []      // 文本相同 -> 一个字节都不写
  // 其中 node.text 由 :32-35 的 textOf() 取「恰好一个 text 块」的文本。
  const auto message_text_of = [](const Json& m) -> std::string {
    std::string text;
    const Json* content = m.find("content");
    if (content == nullptr) return text;
    if (content->is_string()) return content->as_string();
    if (!content->is_array()) return text;
    for (const Json& block : content->array()) {
      if (block.get_string("type") == "text") text += block.get_string("text");
    }
    return text;
  };

  // 历史里「文本完全相同」的多余 system 节点在这里折掉（只折请求投影，不动日志）。
  //
  // 原版不会产生重复节点（runtime-context.ts:112 文本相同即返回空列表），但历史
  // 版本的内核确实每轮追加过一条（上一段的形状不匹配导致判空失效），已落盘的
  // 日志不能改。文本**不同**的节点原样保留 —— 那是原版 in-history 更新的语义
  // （runtime-context.ts:113 文本变化才 append 一条新的）。
  {
    //
    // 注意：下面把元素 **move** 进 deduped，所以无论有没有删掉东西都必须把
    // deduped 写回 history_ —— 漏写会让 history_ 里留下一堆 moved-from 的空
    // Json（实测第二轮直接段错误）。
    std::vector<std::string> seen_system_texts;
    JsonArray deduped;
    deduped.reserve(history_.size());
    for (Json& m : history_) {
      if (m.get_string("role") != "system") {
        deduped.push_back(std::move(m));
        continue;
      }
      const std::string text = message_text_of(m);
      bool duplicate = false;
      for (const std::string& seen : seen_system_texts) {
        if (seen == text) { duplicate = true; break; }
      }
      if (duplicate) continue;
      seen_system_texts.push_back(text);
      deduped.push_back(std::move(m));
    }
    history_ = std::move(deduped);
  }

  // 有效系统提示 = **最后一个非空** system 节点的文本（README.md:158
  // 「the latest non-empty system/message node as the effective prompt」；
  // 对应 runtime-context.ts:105 的 `nodes.findLast(node => node.text !== '')`）。
  std::string existing_system_text;
  bool has_system = false;
  for (const Json& m : history_) {
    if (m.get_string("role") != "system") continue;
    has_system = true;
    std::string text = message_text_of(m);
    if (!text.empty()) existing_system_text = std::move(text);
  }
  // 本次要提交的 system 消息（空对象 = 渲染文本与历史里那条一致，不提交）。
  //
  // 原版每个 step 都拿 renderPrompt 的结果去 reconcile surface 上的
  // system/message 节点：文本相同则出空列表、不同才产出 commit
  // （dsh-agent-loop/src/agent.ts:448-467、src/runtime-context.ts:99-114：
  //  `if (latest.text === rendered) return []`）。本内核等价的判据是
  // 「渲染文本 != 历史第 0 条 system 的文本」。这条消息不再只躺在内存
  // history_ 里，而是作为 system/message 事件提交（见下面 step/start 之后）。
  Json pending_system_message;
  if (cb_.list_tools) {
    std::vector<Json> tools = cb_.list_tools();
    std::vector<PromptPiece> plugin_pieces;
    if (cb_.build_system_sections) {
      for (const Json& item : cb_.build_system_sections()) {
        if (!item.is_object()) continue;
        PromptPiece piece;
        piece.name = item.get_string("name");
        piece.order = item.find("order") != nullptr ? item.find("order")->as_double(0) : 0;
        piece.text = item.get_string("text");
        piece.complete = item.get_bool("complete", false);
        if (piece.name.empty()) continue;
        plugin_pieces.push_back(std::move(piece));
      }
    }
    // 工作目录段落（rc2 `working-directory-context/src/index.ts:41-59`）：原版把它
    // 注册成 system prompt 的 required context（order 100）、**不进**运行时快照。
    // 本内核没有 systemPrompt 的 context 半边，由 AgentLoop 就地并进系统提示文本；
    // 值与运行时快照的 cwd 同源（引擎回调 cb_.working_directory）。
    if (cb_.working_directory) {
      const std::string cwd = cb_.working_directory();
      if (!cwd.empty()) {
        PromptPiece piece;
        piece.name = kWorkingDirectorySectionName;
        piece.order = kWorkingDirectorySectionOrder;
        piece.text = RenderWorkingDirectorySection(cwd);
        plugin_pieces.push_back(std::move(piece));
      }
    }
    if (!tools.empty() || !plugin_pieces.empty()) {
      std::string names;
      for (const auto& t : tools) {
        const Json* fn = t.find("function");
        if (fn == nullptr) continue;
        if (!names.empty()) names += ", ";
        names += fn->get_string("name");
      }
      // 下面几句静态文案里点名的工具，必须在**这次的声明表**里真的存在，
      // 否则系统提示就在教模型调一个不存在的工具（minimal 预设只声明 shell，
      // 其余预设才全量声明 —— 不判断的话 minimal 下整段都在说谎）。
      // 判据用同一份 `tools`（就是随后发给模型的 tools 数组），不另抄名单。
      const auto has_tool = [&tools](const char* name) -> bool {
        for (const auto& t : tools) {
          const Json* fn = t.find("function");
          if (fn != nullptr && fn->get_string("name") == name) return true;
        }
        return false;
      };
      // 兜底段落：没有插件注册时它就是全部内容。
      PromptPiece fallback;
      fallback.name = "dsh:kernel-tool-guidance";
      fallback.order = kFallbackSectionOrder;
      // 静态工具说明**逐句按声明表把关**：每句只在它点名的工具都真被声明时才出现。
      // 原因是这些句子是写死在源码里的（不是从工具描述生成的），minimal 预设的
      // 声明表只剩 shell，照抄整段就会让系统提示教模型调四个不存在的工具。
      std::string guidance =
          "You are a coding agent with real tools available: " + names +
          ". Call them with tool calls instead of saying you cannot access "
          "files or run commands.";
      if (has_tool("glob") && has_tool("grep") && has_tool("read") && has_tool("write")) {
        guidance += " Prefer glob/grep to explore, read to inspect, write to "
                    "create or overwrite files.";
      }
      guidance += "\n";
      // 工具选择规则：不写清楚模型会用最熟的那个，长命令会阻塞对话。
      if (has_tool("shell")) {
        guidance +=
            "- shell runs a command and WAITS for it. Use it only for quick "
            "commands that finish in seconds.\n";
      }
      // job 那条只写**本内核真能走通**的那一段：
      //   * `shell_background` 回显的是 shell 句柄 id（`bg-<pid>`），
      //     与 `job_list` / `job_kill` 用的作业 id（`job-<uuid>`）**不是
      //     同一个命名空间**（缺陷 B8，尚未修）。所以这里不写「拿返回的
      //     id 去 job_kill」—— 那条路第一步就断。要停作业，先 `job_list`
      //     拿 `job-` 开头的 id，再交给 `job_kill`。
      //   * 本内核**没有**完成通知（JobHost 只有 List/Read/Kill，没有
      //     注入通道；实测作业结算后日志零新增）。所以这里也不承诺
      //     「会被通知」—— 只能显式 poll。原版那句 "You are notified
      //     in-session when a job finishes"（dsh-tool-jobs/index.js:298）
      //     是**能力缺口**，不是文案缺口，本段不抄。
      //   * 三个工具名句内点满，缺一个就不出这句（避免只说了半条路）。
      if (has_tool("shell_background") && has_tool("job_list") &&
          has_tool("job_output") && has_tool("job_kill")) {
        guidance +=
            "- shell_background starts a command and returns immediately. "
            "Use it for anything long-running (servers, builds, sleeps, "
            "watches, anything over ~30 seconds). It returns a shell handle id "
            "(bg-...), which is NOT the job id: to inspect or stop the job, "
            "call job_list first and use the job-... id it returns with "
            "job_output / job_kill. You are not notified when a job finishes; "
            "poll job_list yourself while it still matters.\n";
      }
      if (has_tool("ask_question")) {
        guidance += "- ask_question asks the user when requirements are unclear.";
      }
      fallback.text = guidance + PresetHint(cb_.preset);

      std::vector<PromptPiece> pieces = std::move(plugin_pieces);
      // 兜底段落只在真的有工具声明时才参与：没有工具表时它讲的「这些工具」
      // 无从谈起（改动前这种情形本来就不插 system 消息）。
      if (!tools.empty()) pieces.push_back(fallback);
      // complete 段落：桌面契约里最多一个生效；多个时取 order 最小、同 order
      // 按 name 最靠前的那个（而不是让整轮组装失败 —— 手机端不该因为插件
      // 之间争抢 complete 就把用户消息发不出去）。
      const PromptPiece* complete = nullptr;
      for (const PromptPiece& piece : pieces) {
        if (!piece.complete) continue;
        if (complete == nullptr || PromptPieceLess(piece, *complete)) complete = &piece;
      }
      if (complete != nullptr) {
        // complete 是唯一系统提示：兜底段落也丢掉（桌面契约如此）。
        pieces.assign(1, *complete);
      } else {
        std::sort(pieces.begin(), pieces.end(), PromptPieceLess);
      }
      const std::string prompt_text = JoinPromptPieces(pieces);
      // 渲染文本 == 历史里那条 system 的文本时**不提交**：原版
      // SystemPromptProjection.project() 命中 `latest.text === rendered` 就
      // 返回空列表（src/runtime-context.ts:112），一个字节都不往日志里写。
      // 不同才提交一条 system/message（同一段文本不重复追加，前缀缓存才稳）。
      if (!prompt_text.empty() && prompt_text != existing_system_text) {
        Json sys;
        // id 在提交时补：system-<turn>，与本文件 user-<turn> /
        // assistant-<turn>-<step> 的命名一致（原版是随机 uuid，
        // dsh-llm/src/message.ts:221-228 的 createMessage，这里只要会话内唯一）。
        sys["role"] = Json(std::string("system"));
        JsonArray content;
        content.push_back(MakeBlock("text", prompt_text));
        sys["content"] = Json(std::move(content));
        Json source;
        source["kind"] = Json(std::string("system-prompt"));
        sys["source"] = std::move(source);
        pending_system_message = std::move(sys);
      }
    }
  }

  // 本轮 user/message **不在这里入历史**：原版由 step() 在 system 提交之后
  // 才 append（dsh-agent-loop/lib/index.js:867 system -> 873-879 user -> 881
  // buildRequest），本内核照同一顺序在首个 step 内提交（见下面 user_committed）。
  // 早先在这里入历史，是为了让第一条请求能看到用户输入；现在改到 step 内，
  // 位置仍然在 BuildRequest 之前，行为等价，但日志与内存历史的顺序一致。

  {
    Json data;
    data["turn"] = Json(static_cast<std::int64_t>(turn));
    EmitEvent("turn/start", std::move(data));
  }

  // 不再累积整轮的 reasoning/text：assistant/message 改为每 step 一条，
  // 各自的 content 直接取该 step 的 StepChunks（原版 live.blocks() 也是每
  // attempt 一份，agent.ts:954-961）。
  int step = 0;
  // system/message 只在本轮第一次 step 里提交一次（与 turn 的原子性一致：
  // 原版在 step() 的首个 attempt 提交，重试不重复提交，agent.ts:465-467）。
  bool system_committed = false;
  // user/message 同样只在首个 step 提交一次，且必须在 system 之后
  // （原版 lib/index.js:867 vs :873-879，task-44 的验收点）。
  bool user_committed = false;

  // 提交本轮的 user/message（日志事件 + 内存历史各一份，内容同源）。
  //
  // data **本体**就是 UserMessage（surface.ts:132-134 的 deriveEventMessage
  // 对 user/message 直接 return event.data），不是 {message} 包裹。
  // 会话层注入的本体优先（它带 source{kind:'user'|'goal'|'schedule',…} 与 id）；
  // 没注入时用 user_text 拼一条最小形状兜底（纯文本调用方/单测）。
  //
  // 为什么几何上必须在 system 之后：原版 step() 先提交 system 再 append user
  // （lib/index.js:867 -> :873-879），日志与内存历史因此都是 [system, user]。
  // 若提前到 turn/start 之前写（旧实现是在 prompt 入口写），日志里 user 会在
  // system 之前，只能靠内存 insert(begin) 纠正，日志与历史就分叉了（task-44）。
  // 提交一条 user/message（日志事件 + 内存历史各一份，内容同源）。
  // 返回该消息是否是「人说的话」（source.kind == "user"）。
  const auto CommitOneUserMessage = [&](Json message) -> bool {
    const bool is_user_input = message.get_string("role") == "user" &&
                                MessageSourceKind(message) == "user";
    // 历史与日志同源：这条消息就是 surface 节点（deriveMessages 从日志投影
    // 得到的就是它），所以先 push_back 进 history_ 再发请求，位置在
    // BuildRequest 之前，模型本轮就能看到自己的输入。
    history_.push_back(message);
    EmitEvent("user/message", std::move(message), "append");
    // 0.4：这条人类消息**已经落盘**了 —— 通知接线层（会话标题 LLM 的触发点）。
    // 上游在同名 session/event 订阅里做（dsh-session-title/src/index.ts:557）。
    if (is_user_input && cb_.after_user_message) cb_.after_user_message(turn, step);
    return is_user_input;
  };

  // rc2 latest-reminder（packages/context/latest-reminder/src/index.ts:86-93）：
  // 本 step 接纳了**人说的话**（source.kind == 'user'）时，紧跟其后追加一行
  // 「日期,星期,,App,语言」。工具结果 step 没有用户消息，因此天然不加 ——
  // 每个 step 只加一次（原版 findLast 只看 decision.messages，重试同一个 step 不会重复追加）。
  const auto AppendLatestReminder = [&]() {
    const std::string language = ReminderLanguageOf(cb_.client_locale ? cb_.client_locale() : std::string());
    const std::string timezone = cb_.client_time_zone ? cb_.client_time_zone() : std::string();
    const std::string line = RenderReminder(NowMillis(), timezone, language);
    if (line.empty()) return;
    Json reminder = LatestReminderMessage(line, "latest-reminder-" + std::to_string(turn));
    history_.push_back(reminder);
    EmitEvent("user/message", std::move(reminder), "append");
  };

  // 本轮首个 step 的 user/message：会话层注入的本体优先（附件 / 目标续跑 / 队列）；
  // 没注入时用 user_text 拼一条最小形状兜底（旧调用方）。inbox 驱动的轮次没有
  // legacy 本体（pending_user_message_ 为空），其 user/message 全部来自 claim。
  const auto CommitUserMessage = [&]() -> bool {
    if (user_committed) return false;
    user_committed = true;
    Json message;
    if (pending_user_message_.is_object()) {
      message = std::move(pending_user_message_);
      pending_user_message_ = Json();
    } else {
      message["id"] = Json("user-" + std::to_string(turn));
      message["role"] = Json(std::string("user"));
      JsonArray content;
      content.push_back(MakeBlock("text", user_text));
      message["content"] = Json(std::move(content));
      Json source;
      source["kind"] = Json(std::string("user"));
      message["source"] = std::move(source);
    }
    return CommitOneUserMessage(std::move(message));
  };

  // 一条 assistant/message 的 content：思考 -> 正文 -> 工具调用。
  //
  // 原版 live.blocks() 严格按 stream index 顺序组装（assistant-stream.ts:158-160），
  // 允许 reasoning/text 交错。StepChunks 只按类型分桶累积，拿不到原始 index，
  // 所以这里是**固定顺序**而非真实交错顺序 —— 对 reasoning 在前、正文在后、
  // tool-call 收尾的主流流形状等价；真正交错（同一 step 里 text/reasoning 来回
  // 切换）时会与 wire 顺序不同。这是已知偏差，已在报告里登记。
  //
  // 空块不进数组：原版 deriveEventMessage 对 content 为空的 assistant/message
  // 投影成 null，不产生 request 消息（dsh-session/src/surface.ts:120-152）；
  // 这里连事件都不发，避免在日志里留下一条投影为空的节点。
  auto content_of = [](const StepChunks& c, bool interrupted) {
    JsonArray content;
    // 中断时的 content 走 interruptedBlocks()：只保留 text/reasoning 且文本
    // 非全空白的块，tool-call 一律丢掉 —— 中断发生在派发之前，保留一个调用
    // 就得伪造一条结果（dsh-llm/src/assembler.ts:162-179）。
    // reasoning 块带 provider 原生签名（task-92）：有签名的 thinking 块回传时
    // 原版发 {type:"thinking", thinking, signature}（anthropic-messages.js:1162-1167），
    // 没签名才降级成 text（:1150-1160）。签名只在这一处随块落盘，事件与内存历史
    // 同源（下面 emit_assistant_message 把同一份 content 既进 history_ 又发事件）。
    //
    // 中断路径同样带上：原版 interruptedBlocks() 保留的是 text/reasoning 块本身
    // （dsh-llm/src/assembler.ts:169-179 只按 type 与正文非空过滤），块内的
    // 签名属于块内容，不因中断而失效。
    if (!c.reasoning().empty() && (!interrupted || !IsBlank(c.reasoning()))) {
      content.push_back(MakeReasoningBlock(c.reasoning(), c.reasoning_signature()));
    }
    if (!c.text().empty() && (!interrupted || !IsBlank(c.text()))) {
      content.push_back(MakeBlock("text", c.text()));
    }
    if (!interrupted) {
      for (const auto& call : c.calls()) {
        Json block;
        block["type"] = Json(std::string("tool-call"));
        block["id"] = Json(call.id);
        block["name"] = Json(call.name);
        block["arguments"] = Json(call.args);
        content.push_back(std::move(block));
      }
    }
    return content;
  };

  // 每个 step 一条 assistant/message，content 取该 step 的 live 块。
  //
  // 原版：流结束后 createAssistantMessage({content: live.blocks()}) 再
  // append('assistant/message', {turn, step, message, usage?, stream},
  // {surfaceOp:'append'})（dsh-agent-loop/src/agent.ts:954-968、lib/index.js:954-968）。
  // 也就是**每 step 一条**，不是整轮一条 —— 上一版实现丢掉了这条不变量。
  //
  // @param at_step   step 序号，写入 data.step 与 message id。
  // @param interrupted 取消中断时的那条：原版带 interrupted:true
  //                    且 content 为 interruptedBlocks()（agent.ts:899-918）。
  // @returns 是否真的发了一条（content 为空时不发）。
  // @returns 落盘 seq；<0 表示投影为空、什么都没发。
  auto emit_assistant_message = [&](const StepChunks& c, int at_step,
                                    bool interrupted) -> std::int64_t {
    JsonArray content = content_of(c, interrupted);
    if (content.empty()) return -1;  // 投影为空：不发，避免空的 surface 节点

    Json message;
    message["id"] = Json("assistant-" + std::to_string(turn) + "-" + std::to_string(at_step));
    message["role"] = Json(std::string("assistant"));
    message["content"] = Json(std::move(content));
    Json source;
    source["kind"] = Json(std::string("model"));
    source["provider"] = Json(provider);
    source["model"] = Json(model);
    message["source"] = std::move(source);

    // data 形状 {turn, step, message, usage?, stream}：
    // 原版 dsh-agent-loop/src/agent.ts:582-589 是
    //   session.append('assistant/message', {
    //     turn, step, message,
    //     ...live.usage === undefined ? {} : { usage: live.usage },
    //     stream: live.stream,
    //   }, { surfaceOp:'append' })
    // 键序也一样照抄（JSON 语义与键序无关，但探针按这个顺序对拍）；
    // usage 是**条件展开**：没有 usage 时整个键缺席，不写 0 也不写 null
    // （:586 的条件展开本身就是这个意思）。
    Json data;
    data["turn"] = Json(static_cast<std::int64_t>(turn));
    data["step"] = Json(static_cast<std::int64_t>(at_step));
    data["message"] = message;  // 拷贝：历史与事件各持一份
    if (interrupted) data["interrupted"] = Json(true);
    const Json* usage = c.usage();
    if (usage != nullptr) data["usage"] = *usage;
    // stream 是**必填**键：原版没有「无 stream」的分支（live.stream 恒为数组，
    // 空流就是 []）。这里拷贝一份而不是 move —— c 之后还要被下面判 has_calls 读。
    data["stream"] = Json(c.stream_records());
    const std::int64_t committed_seq = EmitEvent("assistant/message", std::move(data), "append");
    // 事件与历史同源：这条 message 已经是日志里的 surface 节点，下一步请求
    // 由日志派生时必然包含它，内存历史也必须包含（否则两边分叉）。
    //
    // 中断那条例外：本轮已经结束，不再有「下一步模型调用」；而且原版中断
    // 锚点的 content 是 interruptedBlocks()（可能缺 tool-call），把它当正常
    // assistant 轮次喂回模型会造成调用/结果不成对。日志里仍然有它（用户
    // 看到的内容必须可回放），只是不进当前这轮的内存历史。
    if (!interrupted) history_.push_back(std::move(message));
    return committed_seq;
  };

  const auto cancelled = [this]() -> bool {
    return cb_.is_cancelled != nullptr && cb_.is_cancelled();
  };

  while (true) {
    // 两步之间也是取消窗口：模型可能刚跑完一步还没进工具调用。
    if (cancelled()) {
      // 两步之间按停止：这一步还没开流，没有新块可发。
      // 原版此时由 abort 收尾，若本轮此前已有 assistant/message 就是终态
      // （agent.ts:408-414 的 aborted 分支），不会补发聚合消息。
      return EndTurnCancelled(turn);
    }
    if (step >= cb_.max_steps) {
      // 超限说明模型在反复请求工具：已发的 assistant/message 就是真源，
      // 这里只用错误收尾（原版 max-tokens / step 上限同样不补发消息）。
      return EndTurnWithError(turn, ErrorCode::kGatewayInternal, "step limit");
    }
    // 0.4 rc.1 inbox：每个 step 开头先领取待注入的用户消息（原版 preStep 的
    // inbox.claim(target, turn)）。claim 的 durable 事件由接线层在回调里落盘
    // （agent/inbox/spliced），随后的 step/start 把 claim.pending 结清。
    const bool turn_start = (step == 0);
    std::vector<Json> claimed_messages;
    if (cb_.claim_inbox) claimed_messages = cb_.claim_inbox(turn, step + 1, turn_start);
    // 原版 agent.ts:345-351：被删掉的唤醒消息仍占本轮 turn 边界，但不花模型调用。
    // 本内核的等价：inbox 驱动的轮次在首 step 既没有 pending 本体、也没领到消息、
    // 也没有 legacy 文本 → 直接以 completed 收尾（不写 step/start，不发请求）。
    if (turn_start && claimed_messages.empty() && !pending_user_message_.is_object() &&
        user_text.empty()) {
      break;
    }
    ++step;
    {
      Json data;
      data["turn"] = Json(static_cast<std::int64_t>(turn));
      data["step"] = Json(static_cast<std::int64_t>(step));
      EmitEvent("step/start", std::move(data));
    }
    // 系统提示在首个 step 的 step/start 之后、模型请求之前提交。
    // 原版顺序：step/start（lib/index.js:770）-> system/message 提交
    // （:867，project() 返回空则不提交）-> user/message（:873-879）-> 发请求
    // （:881 buildRequest）。本内核两条都在这里提交，顺序相同。
    if (!system_committed) {
      system_committed = true;
      if (!pending_system_message.is_null() && pending_system_message.is_object()) {
        // 内存历史与日志必须一致：这条 system 会进请求前缀，前提是它已经
        // 作为事件落盘（原版不变式「模型可见即已记录」，
        // dsh-session/src/index.ts:1079-1100 的 deriveMessages 是 surface 的纯函数）。
        //
        // **没有 system 节点时必须插在最前面**，不能 push_back。原版 pi-ai
        // openai-completions.js convertMessages()：`if (msg.role === "system") {
        // const text = i === 0 ? getSystemMessageText(msg)
        // : renderSystemMessageUpdate(msg) }` —— 只有 i===0 那条是完整系统提示，
        // 后面的会被渲染成 "Updated system prompt section ..."。而且 LLM 网关按
        // 请求前缀做 prompt cache，system 位置一旦随轮次漂移，前缀每轮都变、
        // 命中率归零。
        //
        // 已经有 system 节点、但渲染文本变了：走**追加更新**（不替换第 0 条），
        // 与原版 in-history 路径一致 —— runtime-context.ts:99-114 的
        // project()：`if (latest.text === rendered) return []`；既有序列又
        // 非 series 起点且文本变化时 append 一个新节点，历史节点原地不动，
        // 请求前缀只增长不改写（pi-ai convertMessages 把后续 system 渲染成
        // "Updated system prompt section ..."）。
        pending_system_message["id"] = Json("system-" + std::to_string(turn));
        if (has_system) {
          history_.push_back(pending_system_message);
        } else {
          history_.insert(history_.begin(), pending_system_message);
        }
        Json data;
        data["turn"] = Json(static_cast<std::int64_t>(turn));
        data["step"] = Json(static_cast<std::int64_t>(step));
        // data 形状 {turn, step, message}：原版
        // session.append('system/message', {turn, step, message}, intent)
        // （dsh-agent-loop/src/agent.ts:465-467，lib/index.js:867-879）。
        data["message"] = std::move(pending_system_message);
        EmitEvent("system/message", std::move(data), "append");
      }
    }

    // user/message 在本 step 的 system/message **之后**、发请求之前提交 ——
    // 与原版同序（dsh-agent-loop/lib/index.js:867 system -> :873-879 user ->
    // :881 buildRequest）。本轮首个 step 的 legacy 本体只提交一次（firstAttempt
    // 语义，原版 :873 的 if (firstAttempt)；重试不重复追加）。
    bool human_committed = false;
    if (turn_start) {
      if (pending_user_message_.is_object() || !user_text.empty()) {
        human_committed = CommitUserMessage() || human_committed;
      } else {
        user_committed = true;  // inbox 驱动：没有 legacy 本体，user/message 全部来自 claim
      }
    }
    // 0.4 rc.1 inbox：本 step 领取的消息（next-step 全部 + 首 step 的 next-turn 一条）。
    // 原版 agent.ts:295-316 的 decision.messages → step() 里逐条 append user/message。
    for (Json& claimed_message : claimed_messages) {
      if (!claimed_message.is_object()) continue;
      human_committed = CommitOneUserMessage(std::move(claimed_message)) || human_committed;
    }
    if (human_committed) AppendLatestReminder();

    // ---- rc3：step 边界的自动上下文压缩（原版 agent/pre-step 的 compactIfNeeded）----
    //
    // 位置与原版一致：system/user 已提交、**发请求之前**（index.ts:193 的
    // agent/pre-step 在 buildRequest 之前返回 decision）。
    //
    // **必须在 attempt 循环之外**：原版 pre-step 每个 step 只走一次，attempt 重试
    // 属于同一个 step（agent.ts:450 的 while 只重跑 attempt，不再走 pre-step）。
    // 因此重试不会重复压缩 —— 也不需要额外的「每 step只压一次」标记。
    //
    // 回调实现方（Engine）负责 policy/measure/判定/事务；这里只保证时机。
    // 失败语义由实现方遵守（只记日志、不中断本轮），所以这里**不看返回值、
    // 也不因此改变控制流**：压缩失败时本轮照常继续（原版 :221-228）。
    if (cb_.auto_compaction) {
      if (cancelled()) return EndTurnCancelled(turn);
      // **只有真的写了日志**（剪枝或摘要）才重建 history_：否则每 step 都要重读
      // 整份日志 + 投影一次，未压缩路径还会与旧行为产生额外 I/O。
      const bool surface_changed = cb_.auto_compaction(turn, step);
      // history_ 是轮开始时的一次快照；压缩/剪枝一旦改了表面，必须用与轮开始
      // **同一份**派生逻辑重建，否则压缩对同一 turn 的后续 step 完全不生效。
      if (surface_changed && cb_.rebuild_history) {
        JsonArray rebuilt = cb_.rebuild_history();
        if (!rebuilt.empty()) SetHistory(std::move(rebuilt));
      }
    }

    // 本 step 的模型输出累积器。**在 attempt 循环外声明**、每个 attempt 开头
    // 重新赋值：循环结束后（失败收尾/取消收尾）还要读它里面最后那次 attempt 的
    // 已交付前缀（emit_assistant_message 的 interrupted 分支）。
    StepChunks chunks;

    // ---- 一个 step 内的 attempt 循环（原版的 while (true) + firstAttempt）----
    //
    // 原版 dsh-agent-loop/src/agent.ts:450 的 while (true) 里，**每次** attempt 都会
    // 重新 prepareRequest -> refreshContext -> runtimeContext.project ->
    // systemPrompt.project -> （仅 firstAttempt）decision.messages -> buildRequest
    // （:451-485），然后重开一条 AssistantStreamAttempt（:486-493）。失败时
    // （finish.kind 为 error/aborted）先落 assistant/attempt 锚点（:549-553），
    // 再把 failure 交给 agent/request-error waterfall（:554-564）：
    //   * 返回 {kind:'retry'} -> continue（:566-569）：**重跑同一个 step**，
    //     step 号不变、step/start 不重发、system/user 不重发（firstAttempt 已假）；
    //   * 否则 throw LlmError（:567）。
    // 本内核因此把「运行时上下文提交 + 一次模型调用」放进下面这个 attempt 循环，
    // 而 step/start、system/message、user/message 留在循环外（=firstAttempt 语义）。
    //
    // 一个必须记录的差异：原版每个 attempt 有**独立的 attemptId**，所以失败
    // attempt 已推给客户端的半截内容会随 assistant/attempt 锚点结算、被客户端
    // 摘掉；本内核的 attempt 流是「一次 RunPrompt 一条 start 帧」（engine.cc 的
    // attempt_id + 稠密 revision/index 约定），重试会把新分片接在同一批客户端行
    // 里。因此**已交付过分片的 attempt 一律不重试**（见下面的 delivered_chunk），
    // 否则用户会看到「半截回答 + 重来一遍」。这是本任务唯一保留的权宜判据，
    // 与「一个分片都没交付」等价，已登记在报告里。
    int attempt = 0;
    bool delivered_chunk = false;
    Status model_status;
    // ---- 0.4 attempt 级重放：每个 attempt 有独立身份与成对的 start/end ----
    //
    // 原版 agent.ts:467-481 每个 attempt 新建 AssistantStreamAttempt（attemptId =
    // `${sessionId}:${++this.assistantAttemptCounter}`）并立即 live.start()；
    // assistant-stream.ts 的 settle() 先 append 拿到 seq，再 emit
    // {type:'end', attemptId, revision, index, outcome:{kind:'committed', eventType, seq}}，
    // abandon() 则发 outcome:{kind:'abandoned'}。
    //
    // 本内核把这套帧交给接线层（cb_.attempt_frames）：loop 只用**当前 attempt 的
    // attempt_id** 调用，绝不跨 attempt 复用 —— 这正是「新 attempt 重新锚定」的
    // 客户端基础。为空（未接线的老调用方）时整段退化为旧行为，一帧都不发。
    std::string attempt_id;
    bool attempt_open = false;  // 本 attempt 的 start 已发、end 未发
    bool attempt_settled = false;  // 本 attempt 已用 assistant/attempt 结算过（不再重复）
    auto open_attempt = [&]() {
      attempt_id = cb_.next_attempt_id ? cb_.next_attempt_id() : std::string();
      attempt_settled = false;
      attempt_open = false;
      if (attempt_id.empty() || !cb_.attempt_frames.start) return;
      cb_.attempt_frames.start(attempt_id, turn, step);
      attempt_open = true;
    };
    // 结算成 assistant/attempt 锚点（先落盘拿 seq，再发 end —— 上游 settle 的顺序）。
    auto settle_attempt = [&](const StepChunks& c) -> std::int64_t {
      Json attempt_data;
      attempt_data["turn"] = Json(static_cast<std::int64_t>(turn));
      attempt_data["step"] = Json(static_cast<std::int64_t>(step));
      attempt_data["stream"] = Json(c.stream_records());
      const std::int64_t seq = EmitEvent("assistant/attempt", std::move(attempt_data));
      attempt_settled = true;
      attempt_open = false;
      if (cb_.attempt_frames.settle) {
        cb_.attempt_frames.settle(attempt_id, "assistant/attempt", seq);
      }
      return seq;
    };
    // 统一的 attempt 收尾兜底：**每个出口**在返回前都必须保证「start 有配对的 end」。
    //
    // 为什么需要：成功路径只在 assistant/message 真的落盘（message_seq >= 0）时结算；
    // 模型正常结束但正文/思考/工具调用**全空**（内容过滤返回空 content、推理模型把
    // 输出预算耗尽在内部、provider 返回 0 字）时 emit_assistant_message 返回 -1，
    // attempt 既不 settle 也不 abandon，客户端拿不到 end 帧、_attemptId 永久残留，
    // streaming 卡在 true（按钮一直显示「停止」）。
    //
    // 口径与上游一致：有 durable 结算可提交就 settle（assistant/attempt 锚点 +
    // end{committed}），否则 abandon（end{abandoned}）。
    auto ensure_attempt_closed = [&]() {
      if (!attempt_open || attempt_id.empty()) return;
      if (!attempt_settled) settle_attempt(chunks);
      if (attempt_open && cb_.attempt_frames.abandon) {
        cb_.attempt_frames.abandon(attempt_id);
      }
      attempt_open = false;
    };
    while (true) {
      ++attempt;
      open_attempt();
      // 原版每次 attempt 都重新投影运行时上下文（agent.ts:452-456）。内容不变时
      // ProjectMessage 返回 false，一条都不提交 —— 所以重试不会产生重复快照。
      {
        std::vector<RuntimeContextSection> runtime_sections;
        if (cb_.build_runtime_context) {
          ParseRuntimeContextSections(cb_.build_runtime_context(), &runtime_sections);
        }
        Json runtime_message;
        if (runtime_context_.ProjectMessage(
                runtime_sections,
                "runtime-context-" + std::to_string(turn) + "-" + std::to_string(step) +
                    "-" + std::to_string(attempt),
                &runtime_message)) {
          EmitEvent("user/message", runtime_message, "append");
          runtime_context_.Commit(runtime_sections);
          history_.push_back(std::move(runtime_message));
        }
      }

      // 每个 attempt 从空的累积器开始：上一次 attempt 的半截正文/调用不能带进
      // 下一次（原版每次新建 AssistantStreamAttempt 同一个理由，agent.ts:486-493）。
      chunks = StepChunks();
      delivered_chunk = false;
      // on_chunk 里判取消：这是唯一能**中途**打断同步模型读的位置。
      // 返回非 ok 会让 ll/ 的读循环立刻中止（它每读一块就看回调返回值），
      // 不必等整段响应读完 —— 否则用户按停止后还要盯着转圈几十秒。
      model_status = cb_.call_model(
          BuildRequest(model, provider),
          [&chunks, &cancelled, &delivered_chunk, this](const Json& chunk) ->
              Status {
            if (cancelled()) {
              return Status::Error(ErrorCode::kDisconnected, "cancelled by user");
            }
            // **不要**在这里再调 `cb_.attempt_frames.chunk` 去发 chunk 帧。
            //
            // 1.9.44 实机抓帧：一条消息收到 342 条 chunk（index 0..341 稠密），
            // 按类型全部精确 ×2（text-delta 210=105×2、reasoning-delta 122=61×2）
            // —— 同一段文字被广播了两次。原因就是这里：engine 的 `send_chunk`
            // 已经拼好帧并 BroadcastChunk（engine.cc:7569-7589），再把 chunk
            // 交给 loop 时，loop 又经 attempt_frames.chunk 走 engine 的
            // send_attempt_chunk **二次 BroadcastChunk**；两条路共用同一个
            // revision/chunk_index 递增器，于是同一内容以连续两个 index 各发一次，
            // 客户端（水位/稠密序号都合法）只能照单全收 → 正文翻倍。
            //
            // 设计分工（engine.cc:9480 的注释）：loop 决定「何时开新 attempt、
            // 何时结算」，engine 负责「分 id、发 start、发 chunk、发 end」。帧的
            // 发放点因此**只能有 engine 的 send_chunk 一处**；loop 这里只把 chunk
            // 累积进 StepChunks（见下面的 `chunks.Consume`）。
            // 只有**用户可见的正文/思考增量**才算「已交付分片」。
            //
            // 0.4 起这个判据**只回答「取消时有没有可见前缀」**，不再拿它拦重试：
            // 有了独立 attemptId + 旧 attempt 结算（assistant/attempt 锚点 + end 帧）后，
            // 客户端会把旧 attempt 那一行摘掉/结算，重试的新 attempt 另起一行，
            // 所以「半截回答 + 重来」不再出现 —— 已交付分片的重试失败也能按
            // retryPolicy 正常重试（网络抖动/限流）。
            //
            // 为什么不能见 chunk 就算：引擎在失败路径上也会无条件收口 ——
            // engine.cc 的 call_model 尾部是 close_block() -> stream.Finish()
            // -> flush_stream()，**先 flush 再判 if (!streamed.ok()) return**，
            // 所以一次 HTTP 429 也会推一个 finish 帧过来。把 finish/usage 当
            // 「已交付」会让取消收尾误判成「有前缀」。
            //
            // 判据口径与客户端一致：dsh-flutter/lib/dsh/models.dart 的 chunkText()
            // 只把 text-delta / reasoning-delta（以及已累积形态的 text / reasoning）
            // 转成可见行；block-start/block-end/usage/finish 都不产生任何可见字符。
            const std::string chunk_type = chunk.get_string("type");
            if (chunk_type == "text-delta" || chunk_type == "reasoning-delta" ||
                chunk_type == "text" || chunk_type == "reasoning") {
              const Json* text = chunk.find("text");
              if (text != nullptr && text->is_string() && !text->as_string().empty()) {
                delivered_chunk = true;
              }
            }
            return chunks.Consume(chunk);
          });
      if (model_status.ok()) {
        // ---- rc2：派发前的参数校验（原版 llm-deepseek/src/translate.ts:91-104）----
        //
        // 模型给的 tool-call 参数**必须是单个 JSON 对象**，否则在任何工具运行之前
        // 以 INVALID_TOOL_ARGUMENTS 失败。原版在**适配器层**抛出，因此它和流错误同属
        // 「本次 attempt 失败」，走同一条 agent/request-error 重试链（该码标 retryChoice，
        // error.ts:50，并在默认重试集合里，retry-policy.ts:19-26）。这里在同一个位置
        // 校验，就能复用下面已有的 assistant/attempt 锚点 + should_retry 逻辑：
        // 同一个 step 重跑、respect 重试策略与次数上限，不另起一套。
        //
        // 与协议违规的分界：流本身不合法才是 MALFORMED_RESPONSE；这里只是参数不是对象，
        // 属于模型输出错误、可重试。
        std::string invalid_detail;
        const std::vector<StepChunks::ToolCall>& produced = chunks.calls();
        for (const StepChunks::ToolCall& call : produced) {
          Json parsed;
          // 空参数串原版按 '{}' 处理（translate.ts 只 reject 非对象）。
          const Status parse =
              call.args.empty() ? Status() : Json::Parse(call.args, &parsed);
          if (parse.ok() && (call.args.empty() || parsed.is_object())) continue;
          const std::string problem =
              parse.ok() ? std::string("Tool arguments must be a JSON object") : parse.message();
          invalid_detail = "Tool call \"" + call.name + "\": " + problem +
                           "\n\nReceived arguments:\n" + call.args;
          break;
        }
        if (invalid_detail.empty()) break;
        model_status = Status::Error(ErrorCode::kLlmInvalidToolArguments, invalid_detail);
      }
      // 取消导致的读中断不在这里重试：下面那条 cancelled() 分支统一按取消收尾
      // （原版 llm-retry/index.ts:196 在 signal.aborted 时直接返回）。
      if (cancelled()) break;

      // 原版 agent.ts:529-535 / :549-553：finish.kind 为 error/aborted 时**先**落
      // 一条 assistant/attempt 锚点，形状是 {turn, step, stream}，再问 waterfall：
      //   session.append('assistant/attempt', { turn, step, stream: live.stream })
      // stream 同样是**必填**键（这里的流是失败 attempt 的已交付前缀；客户端据它
      // 把半截内容摘掉、并按 assistantStreamFirstTokenTime 保住已记录的首 token ——
      // session-stats/src/projection.ts:132-138 正是读这条 stream）。
      //
      // 0.4：这条锚点同时是**本 attempt 的 durable 结算** —— settle_attempt 先落盘
      // 拿 seq，再发 end{outcome:{kind:'committed', eventType:'assistant/attempt', seq}}。
      const std::int64_t attempt_seq = settle_attempt(chunks);
      (void)attempt_seq;
      // 0.4 起**不再**因「已交付过分片」而拒重试：旧 attempt 已被 assistant/attempt
      // 结算且发了 end，客户端摘掉那一行；重试回到同一个 step、用新的 attemptId、
      // 重新 start。重试策略/计数/退避全由接线层（should_retry）决定，loop 不另判。
      // delivered_chunk 现在只用于取消收尾（有无可见前缀）。
      (void)delivered_chunk;
      // waterfall 的等价物：为空即「不重试」，行为与改动前逐字节一致。
      if (!cb_.should_retry) break;
      if (!cb_.should_retry(turn, step, provider, model_status.code(),
                            model_status.message())) {
        break;
      }
      // 重试：回到循环头，用**同一个** step 号再发一次请求（原版 :569 的 continue）。
    }
    if (!model_status.ok() && cancelled()) {
      // 取消导致的读中断不是故障：按 cancelled 收尾，不记 error。
      //
      // 中断的流要留一条 assistant/message{interrupted:true}，content 是
      // 「已交付给用户的前缀」—— 原版 agent.ts:899-918：
      //   if (signal.aborted) { const content = live.interruptedBlocks();
      //     if (content.length > 0) session.append('assistant/message',
      //       {turn, step, message: createAssistantMessage({content, source}),
      //        interrupted: true, ...}, {surfaceOp:'append'}) }
      // 这样下一次请求包含用户**已经看到**的内容（README.md:120「a cancelled
      // stream appends an interrupted:true anchor with the delivered prefix」）。
      // 0.4 结算（上游 :899-918）：有可见前缀 -> assistant/message{interrupted:true}；
      // **没有内容** -> 落 assistant/attempt 锚点（原版 else 分支同样是
      //   live.settle('assistant/attempt', () => session.append('assistant/attempt', …).seq)）。
      const std::int64_t interrupted_seq =
          emit_assistant_message(chunks, step, /*interrupted=*/true);
      if (interrupted_seq >= 0) {
        // 有可见前缀：这条 interrupted 的 assistant/message 就是本 attempt 的结算。
        if (attempt_open && !attempt_id.empty() && cb_.attempt_frames.settle) {
          cb_.attempt_frames.settle(attempt_id, "assistant/message", interrupted_seq);
        }
        attempt_open = false;
      } else if (!attempt_settled) {
        settle_attempt(chunks);
      }
      {
        Json end_data;
        end_data["turn"] = Json(static_cast<std::int64_t>(turn));
        end_data["step"] = Json(static_cast<std::int64_t>(step));
        EmitEvent("step/end", std::move(end_data));
      }
      // 每个 attempt 的 start 都必须有 end：这里仍开着的（取消时没走上面两条
      // settle 的）统一用 abandoned 收尾 —— 那是上游「没有 durable 结算可提交」的口径。
      if (attempt_open && !attempt_id.empty() && cb_.attempt_frames.abandon) {
        cb_.attempt_frames.abandon(attempt_id);
        attempt_open = false;
      }
      return EndTurnCancelled(turn);
    }
    if (!model_status.ok()) {
      // 模型失败即中止本轮：半截输出不能成为回答。
      // 仍补齐 step/end，让「每个 step/start 都有配对」这条消费方假设继续成立。
      // 失败路径**不**发 assistant/message：原版只在 finish.kind 为 error 且
      // request-error waterfall 决定重试时 continue，否则抛 LlmError
      // （agent.ts:934-952），没有成功流就没有 message 锚点。
      Json end_data;
      end_data["turn"] = Json(static_cast<std::int64_t>(turn));
      end_data["step"] = Json(static_cast<std::int64_t>(step));
      EmitEvent("step/end", std::move(end_data));
      // 失败 attempt 已在上面 settle_attempt 结算（assistant/attempt + end committed）；
      // 若某条路径没走到（极少见），仍要保证 start 有配对的 end。
      if (attempt_open && !attempt_id.empty() && cb_.attempt_frames.abandon) {
        cb_.attempt_frames.abandon(attempt_id);
        attempt_open = false;
      }
      return EndTurnWithError(turn, model_status.code(), model_status.message());
    }

    // 本 step 的 assistant 消息：先发事件（每 step 一条），同一条进内存历史，
    // 下一步模型据此续写。事件与历史必须同源同内容，否则「模型看到的」
    // 与「日志记录的」会分叉（原版把 message 本身 append 进 session，
    // deriveMessages 再从日志派生，只有一份真源）。
    //
    // 事件位置：模型流结束之后、工具派发之前 —— 原版 agent.ts:954-971：
    //   const message = createAssistantMessage({content: live.blocks(), ...})
    //   live.settle('assistant/message', () => session.append('assistant/message',
    //     {turn, step, message, usage?, stream}, {surfaceOp:'append'}).seq)
    //   const toolCalls = message.content.filter(b => b.type === 'tool-call')
    // 也就是 step 内的 model 结果一定先落盘，tool/call 才跟着来。
    //
    // ---- 0.4 agent/request-finish：截断重发（原版 compaction-basic 的监听器）----
    //
    // 语义：reason.kind == 'max-tokens' 且**带 maxTokens**（= 上限被适配器调低过）
    // 才视为「截断重发」；自身上限截断（没有 maxTokens）不重发。重发前先让接线层
    // 尝试压缩（若它压了 surface 或至少消费了这次失败），再 discardAttempt 丢掉本次
    // 产出、重跑同一个 step（原版返回 {kind:'retry'} 的等价物）。
    //
    // 只重发一次由接线层判定（maxOverflowRetries）；取消绝不重发（上面已 return）。
    if (cb_.request_finish && !cancelled() && chunks.finish_kind() == "max-tokens" &&
        chunks.finish_max_tokens() > 0) {
      // 0.4：载荷改成结构体 —— 至少带上**当前 attempt 的 id**（上游 waterfall 的
      // attemptId），再带 usage（本 attempt 最后一条）。config/retryPolicy/signal 本内核
      // 没有等价对象，理由写在 agent_loop.h 的 RequestFinish 注释里。
      RequestFinish query;
      query.turn = turn;
      query.step = step;
      query.attempt_id = attempt_id;
      query.finish_reason = chunks.finish_kind();
      query.cut_max_tokens = chunks.finish_max_tokens();
      query.usage = chunks.usage();
      const bool again = cb_.request_finish(query);
      if (again) {
        // ---- 0.4：上游 agent.ts:572-582 的顺序 ----
        //   if (action?.kind === 'retry') {
        //     if (!live.ended) live.settle('assistant/attempt', () =>
        //       session.append('assistant/attempt', {turn, step, stream: live.stream}).seq)
        //     … continue
        //   }
        // 也就是**先给本次 attempt 落一条 durable 锚点并结算 end**，再重发。
        // 早先本内核直接 discard_attempt/continue、什么都不落，客户端看到的
        // 「已推的半截分片」没有任何 durable 归属。现在补上。
        if (!attempt_settled) settle_attempt(chunks);
        // discard_attempt 不再是空实现：它让接线层**结算当前 attempt 的帧状态**
        // （换掉 attempt_id），保证旧 attempt 的流不会被新 attempt 续写。
        if (cb_.discard_attempt) cb_.discard_attempt();
        // 丢掉本次 attempt 已累积的正文/调用与流记录，重跑同一个 step。
        chunks = StepChunks();
        delivered_chunk = false;
        // 下一个 attempt 用**新的** attemptId 重新 start（open_attempt 在循环头调用）。
        continue;
      }
    }
    // 成功结算：先落 assistant/message 拿到 seq，再发 end{committed, 'assistant/message', seq}
    // （上游 live.settle('assistant/message', () => session.append(...).seq)）。
    const std::int64_t message_seq = emit_assistant_message(chunks, step, /*interrupted=*/false);
    if (attempt_open && !attempt_id.empty() && message_seq >= 0) {
      if (cb_.attempt_frames.settle) {
        cb_.attempt_frames.settle(attempt_id, "assistant/message", message_seq);
      }
      attempt_open = false;
    } else if (attempt_open && !attempt_id.empty() && !attempt_settled) {
      // 模型正常结束（model_status.ok）但投影为空：没有 assistant/message 可挂，
      // 仍要落一条 assistant/attempt 空流锚点并 end{committed} —— 与上游
      //   live.settle('assistant/attempt', () => session.append('assistant/attempt',
      //     {turn, step, stream: live.stream}).seq)
      // 完全对齐（stream 为空时该锚点的 stream 就是空数组）。
      // 不这样做的话 attempt_open 一直为真，客户端 streaming 永久卡 true。
      settle_attempt(chunks);
    }

    const bool has_calls = !chunks.calls().empty();

    // 一条 tool/result 的**唯一**构造点：发事件 + 进内存历史。
    //
    // 正常结果与「取消后补的跳过结果」共用它，两条路径的消息形状不会漂移。
    // 形状逐字段依据（原版 file:line）：
    //   * 消息本体 dsh-llm/src/message.ts:299-306 createToolResultMessage():
    //       {role:'tool', source:{kind:'tool',callId}, toolCallId, content, isError}
    //     （id 原版由 createMessage 生成随机 uuid，本内核沿用 result-<callId>）
    //   * 事件载荷 dsh-tools/src/batch.ts:252-266 BatchSettlement.commit():
    //       {turn, step, message, ...result.error?.info ? {error: info} : {},
    //        ...result.meta !== undefined ? {meta} : {}}, surfaceOp:'append'
    //   * 进历史不变式：surface 节点即历史（dsh-session/src/surface.ts:144-146
    //     tool/result 投影成 event.data.message；engine.cc 的 RebuildHistoryFromEvents
    //     按同一规则从日志重建），所以事件与 history_ 必须同源同内容。
    //
    // data.error 的形状统一走 ToolErrorIdentity（见文件上方 InferToolErrorIdentity
    // 的完整依据）：**只有 {name, code} 两个键**，name 是错误类名、code 是稳定码；
    // 没有 reason、没有工具名。取不到原版身份时**不写** data.error
    // （原版 pipeline.ts:689-696 对非 HarnessError 就是 info 缺席）。
    // 失败文本只走 message.content（给模型看的那份，原版 pipeline.ts:719-726）。
    //
    // @param raw_result     非空时写入 data.result（客户端画卡用；跳过的调用没有结果）
    // @param error_identity 非空且 name 非空时写入 data.error（原版只在存在 error.info 时写）
    auto commit_tool_result = [&](const std::string& call_id, const std::string& name,
                                  Json content, bool is_error,
                                  const ToolErrorIdentity* error_identity,
                                  const Json* raw_result) {
      (void)name;
      Json tool_message;
      tool_message["id"] = Json("result-" + call_id);
      tool_message["role"] = Json(std::string("tool"));
      tool_message["toolCallId"] = Json(call_id);
      tool_message["isError"] = Json(is_error);
      Json tool_source;
      tool_source["kind"] = Json(std::string("tool"));
      tool_source["callId"] = Json(call_id);
      tool_message["source"] = std::move(tool_source);
      tool_message["content"] = std::move(content);

      Json data;
      data["turn"] = Json(static_cast<std::int64_t>(turn));
      data["step"] = Json(static_cast<std::int64_t>(step));
      data["message"] = tool_message;  // 拷贝：历史与事件各持一份
      // 原始结果（含 meta.diffs）：客户端据此画 diff 卡、取结构化输出。
      // 只给 message 文本的话 read/write 的结构化信息全丢。
      if (raw_result != nullptr) data["result"] = *raw_result;
      // 严格两个键：name（错误类名）+ code（稳定码）。顺序与原版对象字面量一致。
      if (error_identity != nullptr && !error_identity->name.empty() &&
          !error_identity->code.empty()) {
        Json error_info;
        error_info["name"] = Json(error_identity->name);
        error_info["code"] = Json(error_identity->code);
        data["error"] = std::move(error_info);
      }
      EmitEvent("tool/result", std::move(data));
      history_.push_back(std::move(tool_message));
    };

    // 取消时把「已落盘但未派发」的调用补齐成跳过结果。
    //
    // 为什么必须有这一步：assistant/message 已经把**全部** tool-call 块写进日志
    // （上一行的 emit_assistant_message），不再派发的调用如果一条结果都不补，
    // 下一轮请求就是「assistant 有 tool_calls、后面对不出 tool 消息」——
    // OpenAI/Anthropic 都会 400 拒绝整个请求，而且这条坏历史在日志里永久存在，
    // 会话从此发不出消息（notes/audit/A2-llm-protocols.md 的 I1/P0）。
    //
    // 原版行为（照抄，不发明）：
    //   * dsh-tools/src/batch.ts:225-229 —— abort 时
    //       for (const call of group.slice(started)) settlement.skip(call.block)
    //     即「所有没开始执行的模型调用」都补一条结果，然后整批返回 aborted。
    //   * batch.ts:271-280 skip()：commit(block, {content:[{type:'text',
    //       text:'Error: tool call aborted before dispatch'}], isError:true,
    //       error:{message:'tool call aborted before dispatch',
    //              info:{name:'AbortError', code: TOOL_ABORTED_BEFORE_DISPATCH}}},
    //       this.start(block))
    //     —— 注意 skip 也调 this.start(block)，所以**补结果前先补 tool/call**，
    //        tool/call 与 tool/result 条数守恒（日志可回放）。
    //   * batch.ts:15 + contracts.ts:268：code 字面量是 'ABORTED_BEFORE_DISPATCH'
    //     （导出符号名 TOOL_ABORTED_BEFORE_DISPATCH），名字不是错误码。
    //   * batch.ts:259 只把 result.error.info 放进 data.error —— 因此
    //     data.error = {name:'AbortError', code:'ABORTED_BEFORE_DISPATCH'}，
    //     没有 reason/info 之外的字段。
    // 另外与 pi-ai/dist/api/transform-messages.js:138-166 的
    // closePendingToolCalls 同义（那是**请求投影**侧的兜底：为没有结果的
    // tool_call 合成 {role:'toolResult', content:'No result provided',
    // isError:true}）；本内核选择在**写日志**侧补齐，让日志本身可回放，
    // 这样投影侧不需要事后猜测。
    //
    // @param from 第一条未派发的调用下标（含当前这条：判取消发生在派发之前）。
    auto skip_undispatched_calls = [&](std::size_t from) {
      const std::vector<StepChunks::ToolCall>& calls = chunks.calls();
      for (std::size_t i = from; i < calls.size(); ++i) {
        const StepChunks::ToolCall& call = calls[i];
        {
          Json call_data;
          call_data["turn"] = Json(static_cast<std::int64_t>(turn));
          call_data["step"] = Json(static_cast<std::int64_t>(step));
          call_data["callId"] = Json(call.id);
          call_data["name"] = Json(call.name);
          call_data["arguments"] = Json(call.args);
          EmitEvent("tool/call", std::move(call_data));
        }
        JsonArray content;
        content.push_back(MakeBlock("text", "Error: tool call aborted before dispatch"));
        // 取消在派发之前：与原版 batch.ts:271-280 skip() 同形 ——
        // error:{message:'tool call aborted before dispatch',
        //        info:{name:'AbortError', code: TOOL_ABORTED_BEFORE_DISPATCH}}
        // 落到 data.error 的只有 info 那两个键（batch.ts:259）。
        const ToolErrorIdentity aborted{"AbortError", "ABORTED_BEFORE_DISPATCH"};
        commit_tool_result(call.id, call.name, Json(std::move(content)),
                           /*is_error=*/true, &aborted, /*raw_result=*/nullptr);
      }
    };

    // ---- rc2：派发前统一校验本轮全部 tool-call 的参数 ----------------
    //
    // 原版 `packages/llm/llm-deepseek/src/translate.ts:91-104` 的
    // checkToolArguments：模型给的参数**必须是单个 JSON 对象**，否则在任何工具
    // 运行之前以 `INVALID_TOOL_ARGUMENTS` 失败（错误消息点名工具、原因与收到的
    // 原文）；该码标 retryChoice（error.ts:50），并进默认重试集合
    // （retry-policy.ts:19-26），所以本内核走 should_retry -> 重跑同一 step。
    //
    // 与协议违规的分界（rc2 llm-deepseek README.zh.md:127）：流本身不合法才是
    // MALFORMED_RESPONSE；这里只是**参数不是对象**，属于模型输出错误、可重试。
    //
    // 一条都不派发：原版在适配器层失败，此时还没有任何 tool/call 进入会话，
    // 所以这里也不能先给部分调用建 tool/call 行 —— 否则日志里会留下
    // 参数校验已上移到 attempt 循环之内（见上面「派发前的参数校验」）。
    // 非法参数的 attempt 在那里就被判失败并走重试链；能走到这里的批次，
    // chunks.calls() 的参数全部是合法 JSON 对象（或本轮没有重试机会）。

    const std::vector<StepChunks::ToolCall>& step_calls = chunks.calls();
    for (std::size_t call_index = 0; call_index < step_calls.size(); ++call_index) {
      const StepChunks::ToolCall& call = step_calls[call_index];
      // 工具调用前再判一次：模型可能一口气发了十几个 call，
      // 用户在这期间按了停止，剩下的不该再执行（有副作用的工具尤其）。
      if (cancelled()) {
        // 模型结果已经在上面落盘（含全部 tool-call 块），这里只是不再派发。
        // 原版同一位置 abort：已提交的 assistant/message 保留，未开始的调用
        // 逐个补跳过结果（batch.ts:225-229），所以这里先补再收尾。
        skip_undispatched_calls(call_index);
        ensure_attempt_closed();
        return EndTurnCancelled(turn);
      }
      {
        Json data;
        data["turn"] = Json(static_cast<std::int64_t>(turn));
        data["step"] = Json(static_cast<std::int64_t>(step));
        data["callId"] = Json(call.id);
        data["name"] = Json(call.name);
        data["arguments"] = Json(call.args);
        EmitEvent("tool/call", std::move(data));
      }

      Json args = Json(JsonObject{});
      // 失败状态**整条**保留（不是只留 code + message）：data.error 的结构化
      // 身份从 Status.details 读（见 IdentityFromDetails）。只留那两个字段会把
      // 审批的 APPROVAL_* 身份丢掉 —— 早先正是这样，才不得不回头去猜中文文案。
      Status failure_status;
      if (!call.args.empty()) {
        Status parsed = Json::Parse(call.args, &args);
        if (!parsed.ok()) {
          args = Json(JsonObject{});
          // 原版对模型给的坏参数就是 ToolArgsError/INVALID_ARGS：
          // batch.ts:98-106 parseArguments 把原文当参数往下传，
          // defineTool 的校验在 schema.ts:598-601 抛 ToolArgsError。
          failure_status = Status::Error(
              ErrorCode::kArgumentsInvalid,
              "tool arguments are not valid JSON: " + parsed.message());
        }
      }

      Json result;
      bool is_error = false;
      // 本条工具是否在执行途中被用户取消（见下面 call_tool 之后的判定）。
      bool cancelled_mid_tool = false;
      if (!failure_status.ok()) {
        is_error = true;
      } else if (!cb_.call_tool) {
        // 原版没有工具执行器时抛 ToolExecutorUnavailableError
        // （dsh-tools/src/executor.ts:96-101，code 'TOOL_EXECUTOR_UNAVAILABLE'）。
        failure_status =
            Status::Error(ErrorCode::kGatewayInternal, "tool runner is not provided");
        is_error = true;
      } else {
        // 工具失败不打断整轮：模型需要看到错误再决定下一步。
        Status ran = cb_.call_tool(call.name, args, &result);
        if (!ran.ok()) {
          failure_status = ran;  // 原样保留 details
          is_error = true;
        }
        // 工具在执行途中被用户取消（shell/pwsh 的前台 Run 发现取消 -> 杀掉进程并
        // 报 cancelled）：结果已经按「已中止」落盘（tool/result 不能缺，否则历史
        // 无法回放），这里立即收尾 —— 不再派发本轮剩余调用，也不让模型继续跑。
        // 注意：这是「已经执行过的」那一条，不能走 skip_undispatched_calls（那套
        // 只给**未派发**的调用补 ABORTED_BEFORE_DISPATCH）。
        // 收尾位置：在下面 tool/result 落盘**之后**再判（见 commit_tool_result 之后），
        // 这里只记下「这条是被取消的」，避免在 content 尚未组装时就 return。
        cancelled_mid_tool = !is_error && cancelled();
      }

      JsonArray content;
      content.push_back(
          MakeBlock("text", is_error ? failure_status.message() : ToolResultText(result)));
      // 失败身份：原版形状是 error.info = {name: 错误类名, code: 稳定码}，
      // 没有 reason、name 不是工具名（contracts.ts:270-276 + pipeline.ts:689-696）。
      // 原来的 {name:<工具名>, code:'TOOL_ERROR', reason:<失败文本>} 是本内核自创，
      // 已按原版改掉；'TOOL_ERROR' 在原版词表里不存在。失败文本仍走上面那条
      // content（模型可见），不在 error 里重复。
      // 反推不出原版身份时不写 data.error（与 pipeline.ts:689-696 对非
      // HarnessError 的处理一致），见 InferToolErrorIdentity 的映射表与不映射清单。
      ToolErrorIdentity error_identity;
      const bool has_identity =
          is_error && InferToolErrorIdentity(failure_status, &error_identity);
      commit_tool_result(call.id, call.name, Json(std::move(content)), is_error,
                         has_identity ? &error_identity : nullptr, &result);

      // 命令执行途中被用户取消：这条结果已经落盘（不能缺，否则历史无法回放），
      // 现在立刻按取消收尾 —— 不再派发本轮剩余调用，也不让模型继续。（原版
      // batch.ts:225-229 的 abort 语义：已提交的 assistant/message 保留，
      // 未开始的调用逐个补跳过结果。）
      if (cancelled_mid_tool) {
        skip_undispatched_calls(call_index + 1);
        ensure_attempt_closed();
        return EndTurnCancelled(turn);
      }
    }

    {
      Json data;
      data["turn"] = Json(static_cast<std::int64_t>(turn));
      data["step"] = Json(static_cast<std::int64_t>(step));
      EmitEvent("step/end", std::move(data));
    }

    // 没有工具调用即为最终回答，本轮结束 —— 除非 inbox 的 next-step 队列还有待注入消息
    // （原版 agent.ts:383-388：turn 本要结束时若 next-step 非空，继续下一步，target='next-step'）。
    if (!has_calls) {
      if (cb_.inbox_has_next_step && cb_.inbox_has_next_step()) continue;
      // 正常结束的出口：attempt 变量在本 step 块内，收尾也只能在这里做
      // （见 ensure_attempt_closed 的说明）。
      ensure_attempt_closed();
      break;
    }
  }

  // 轮末**不再**补发聚合的 assistant/message：每 step 已经发过自己那条，
  // 再发一条会让同一个 turn 出现重复回答（客户端会渲染出两段）。原版一轮
  // 里 assistant/message 的条数恒等于模型成功调用次数（agent.ts:962-968）。
  {
    Json data;
    data["turn"] = Json(static_cast<std::int64_t>(turn));
    Json reason;
    reason["kind"] = Json(std::string("completed"));
    data["reason"] = std::move(reason);
    EmitEvent("turn/end", std::move(data));
  }
  return Status();
}

}  // namespace dsh
