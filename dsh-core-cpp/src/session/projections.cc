// SPDX-License-Identifier: MIT
// src/session/projections.cc —— 四个投影单元的折叠实现。
//
// 逐行对照原版 apply 分支：
//   contextPressure  <- token-meter/src/usage-projection.ts:172-201
//   contextBreakdown <- token-meter/src/breakdown-projection.ts:153-178
//   sessionStats     <- session-stats/src/projection.ts:124-192
//   tokenUsage       <- token-meter/src/usage-projection.ts:147-160
//
// 与原版的**唯一**取舍：本内核的 assistant/message 事件才刚由 K1 补上 usage/stream
// （agent_loop.cc 的 AssistantStreamRecorder），所以 usage 取数与原版同源；
// 在此之前这些字段恒为 0，与「没有 projection 值」同效。
#include "dsh/session/projections.h"

#include <algorithm>
#include <string>

namespace dsh {
namespace {

/// 空对象哨兵：Apply 的 data 不是对象时用它，避免每次构造一个 Json。
const Json kEmptyData = Json(JsonObject{});

// turnOutline 的两条预览预算（原版 projection.ts:17-20）：
//   PROMPT_PREVIEW_LIMIT = 50（轨道卡一行）、RESPONSE_PREVIEW_LIMIT = 120（三行）。
constexpr std::size_t kPromptPreviewLimit = 50;
constexpr std::size_t kResponsePreviewLimit = 120;

int64_t IntOf(const Json& obj, const char* key, int64_t fallback = 0) {
  if (!obj.is_object()) return fallback;
  const Json* v = obj.find(key);
  if (v == nullptr || !v->is_number()) return fallback;
  return v->as_int64();
}

/// 从 usage 记录里读一个非负整数；缺失/非法返回 -1（原版 `isCount` 的守卫）。
int64_t CountOf(const Json& usage, const char* key, int64_t fallback = 0) {
  const Json* v = usage.is_object() ? usage.find(key) : nullptr;
  if (v == nullptr || !v->is_number()) return fallback;
  const int64_t n = v->as_int64();
  return n < 0 ? fallback : n;
}

/// assistant/message 的 usage：优先 data.usage，回落到 data.stream 里最后一条 usage chunk。
/// 原版 usage-projection.ts:82-86 的 usageOf 同序。
bool UsageOf(const Json& data, Json* out) {
  if (!data.is_object()) return false;
  if (const Json* u = data.find("usage"); u != nullptr && u->is_object()) {
    *out = *u;
    return true;
  }
  const Json* stream = data.find("stream");
  if (stream == nullptr || !stream->is_array()) return false;
  const auto& arr = stream->array();
  for (auto it = arr.rbegin(); it != arr.rend(); ++it) {
    if (!it->is_object()) continue;
    if (it->get_string("type") != "usage") continue;
    if (const Json* u = it->find("usage"); u != nullptr && u->is_object()) {
      *out = *u;
      return true;
    }
  }
  return false;
}

/// 首 token 时刻：stream 里第一条非空 text/reasoning delta 的 time。
/// turnOutline 的预览：空格拼接 text 块、折叠空白、超限以 '…' 收尾。
///
/// 逐条对齐原版 session-turn-outline/src/projection.ts 的 preview()：
///   * 只取 type=='text' 的块；每块先按 limit*2 截断（防止单块几 MB 被整段拼接）；
///   * 块与块之间补一个空格，然后 `\s+` 折成一个空格并 trim；
///   * 规范化后长度 > limit-1 -> 取前 limit-1 个字符、trimEnd、再补 '…'；
///   * 有被截断的块但没超限 -> 也补 '…'（提示还有内容）。
/// 长度一律按 **UTF-8 码点** 计（原版 JS 的 string.length 是 UTF-16 码元；本内核的
/// 预览是给人看的固定宽度文本，按码点计更稳定，且不会把一个汉字算成两格）。
namespace {

/// UTF-8 码点数（不切码点）。本模块只用于预览截断，简单按码点计。
std::size_t OutlineUtf8Len(const std::string& text) {
  std::size_t count = 0;
  for (unsigned char c : text) {
    if ((c & 0xC0) != 0x80) ++count;
  }
  return count;
}

/// 取前 n 个**码点**（不切半个多字节字符）。
std::string OutlineUtf8Prefix(const std::string& text, std::size_t code_points) {
  std::size_t seen = 0;
  std::size_t i = 0;
  while (i < text.size()) {
    const unsigned char c = static_cast<unsigned char>(text[i]);
    std::size_t len = 1;
    if ((c & 0xE0) == 0xC0) len = 2;
    else if ((c & 0xF0) == 0xE0) len = 3;
    else if ((c & 0xF8) == 0xF0) len = 4;
    if (seen >= code_points) break;
    i += len;
    ++seen;
  }
  return text.substr(0, i);
}

/// 空白折叠成单空格并 trim（等价 JS 的 `\s+` -> ' ' 与 trim）。
std::string OutlineCollapseWhitespace(const std::string& text) {
  std::string out;
  bool pending = false;
  for (char c : text) {
    const bool is_space = c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
    if (is_space) {
      if (!out.empty()) pending = true;
      continue;
    }
    if (pending) {
      out.push_back(' ');
      pending = false;
    }
    out.push_back(c);
  }
  return out;
}

std::string OutlineTrimEnd(const std::string& text) {
  std::string out = text;
  while (!out.empty() && (out.back() == ' ' || out.back() == '\t')) out.pop_back();
  return out;
}

}  // namespace

std::string OutlinePreview(const Json& content, std::size_t limit) {
  std::string text;
  bool unread = false;
  if (content.is_array()) {
    for (const Json& block : content.array()) {
      if (block.get_string("type") != "text") continue;
      if (OutlineUtf8Len(text) >= limit * 2) {
        unread = true;
        break;
      }
      const std::string block_text = block.get_string("text");
      const bool clipped = OutlineUtf8Len(block_text) > limit * 2;
      const std::string chunk = clipped ? OutlineUtf8Prefix(block_text, limit * 2) : block_text;
      if (!text.empty()) text += ' ';
      text += chunk;
      if (clipped) {
        unread = true;
        break;
      }
    }
  } else if (content.is_string()) {
    text = content.as_string();
  }
  const std::string normalized = OutlineCollapseWhitespace(text);
  if (OutlineUtf8Len(normalized) > limit - 1) {
    return OutlineTrimEnd(OutlineUtf8Prefix(normalized, limit - 1)) + "\xE2\x80\xA6";  // …
  }
  return unread ? normalized + "\xE2\x80\xA6" : normalized;
}
/// 原版 assistantStreamFirstTokenTime（session-stats/src/projection.ts:186-191）。
int64_t FirstTokenTime(const Json& data) {
  const Json* stream = data.find("stream");
  if (stream == nullptr || !stream->is_array()) return -1;
  for (const Json& chunk : stream->array()) {
    if (!chunk.is_object()) continue;
    const std::string t = chunk.get_string("type");
    if (t != "text-delta" && t != "reasoning-delta") continue;
    if (chunk.get_string("text").empty()) continue;
    if (const Json* time = chunk.find("time"); time != nullptr && time->is_number()) {
      return time->as_int64();
    }
    return -1;
  }
  return -1;
}

}  // namespace

void SessionProjections::Reset() {
  pressure_ = Pressure{};
  breakdown_ = Breakdown{};
  stats_ = Stats{};
  usage_ = Usage{};
  open_step_ = OpenStep{};
  outline_turns_.clear();
  outline_draft_.clear();
  turn_outline_version_ = 0;
}

void SessionProjections::Apply(const std::string& type, std::int64_t time,
                              const Json& payload, std::int64_t seq) {
  // 空对象哨兵放命名空间级（见文件头 kEmptyData），避免函数内 static 的
  // guard 检查落在「每个事件」的热路径上。
  const Json& data = payload.is_object() ? payload : kEmptyData;

  // ---- turnOutline（原版 session-turn-outline/src/projection.ts）----
  //
  // 四条规则的逐字对照：
  //   * turn/start：追加 {turn, seq, prompt:'', response:''}；**顺序守卫**——turn 号不
  //     前进就不追加（保证按 turn 严格递增，也把重试轮的预览落在既有条目上）。
  //   * user/message：只认 source.kind=='user'，且只填**最新一轮**（同一轮后续的
  //     人类消息是 steering，保留首条预览）；预览为空则不写。
  //   * assistant/message：把最新带文本消息的预览放进 draft（不投影到 wire）。
  //   * turn/end：draft 非空则提交为最新一轮的 response 并清空 draft。
  // 版本号只在 turns 真正变化时 +1：draft-only 的变化**不算**变化（上游靠 state 引用
  // 相同让 change feed 静默，本内核用版本号等价）。
  if (type == "turn/start") {
    const std::int64_t turn_number = IntOf(data, "turn");
    const bool advances = outline_turns_.empty() || turn_number > outline_turns_.back().turn;
    if (advances) {
      OutlineEntry entry;
      entry.turn = turn_number;
      entry.seq = seq;
      outline_turns_.push_back(std::move(entry));
      outline_draft_.clear();
      ++turn_outline_version_;
    }
  } else if (type == "user/message") {
    const Json* source = data.find("source");
    if (source != nullptr && source->is_object() &&
        source->get_string("kind") == "user" && !outline_turns_.empty() &&
        outline_turns_.back().prompt.empty()) {
      const Json* content = data.find("content");
      const std::string prompt =
          content == nullptr ? std::string() : OutlinePreview(*content, kPromptPreviewLimit);
      if (!prompt.empty()) {
        outline_turns_.back().prompt = prompt;
        ++turn_outline_version_;
      }
    }
  } else if (type == "assistant/message") {
    // data 本体是 message（原版 event.data.message），兼容 {message:{...}} 的包装形状。
    const Json* message = data.find("message");
    const Json& body = (message != nullptr && message->is_object()) ? *message : data;
    const Json* content = body.find("content");
    const std::string draft =
        content == nullptr ? std::string() : OutlinePreview(*content, kResponsePreviewLimit);
    if (!draft.empty() && draft != outline_draft_) outline_draft_ = draft;
  } else if (type == "turn/end") {
    if (!outline_draft_.empty() && !outline_turns_.empty() &&
        outline_turns_.back().response != outline_draft_) {
      outline_turns_.back().response = outline_draft_;
      ++turn_outline_version_;
    }
    outline_draft_.clear();
  }


  // ---- request/context：压力分母的来源（原版 usage-projection.ts:175-185）----
  //
  // 原版从 request/context 事件的 contextWindow 取窗口；本内核由 K1 的配套改动
  // 在 call_model 落这个事件。没有该事件时 pressure_ 不写 contextWindow 键，
  // 与客户端「拿不到就不画环」同效。
  if (type == "request/context") {
    const int64_t window = IntOf(data, "contextWindow", 0);
    if (window > 0) pressure_.context_window = window;
    return;
  }

  if (type == "step/start") {
    open_step_.valid = true;
    open_step_.turn = IntOf(data, "turn");
    open_step_.step = IntOf(data, "step");
    open_step_.start_time = time;
    open_step_.first_token_time = -1;
    return;
  }

  if (type == "assistant/attempt") {
    // 原版 sessionStats 只在 openStep 匹配时补首 token（projection.ts:180-190）。
    if (open_step_.valid && open_step_.turn == IntOf(data, "turn") &&
        open_step_.step == IntOf(data, "step") && open_step_.first_token_time < 0) {
      const int64_t first = FirstTokenTime(data);
      if (first >= 0) open_step_.first_token_time = first;
    }
    return;
  }

  if (type == "assistant/message") {
    Json usage;
    const bool has_usage = UsageOf(data, &usage);

    // ---- sessionStats（projection.ts:192-204）----
    if (open_step_.valid && open_step_.turn == IntOf(data, "turn") &&
        open_step_.step == IntOf(data, "step")) {
      int64_t first = open_step_.first_token_time;
      if (first < 0) first = FirstTokenTime(data);
      const int64_t elapsed = std::max<int64_t>(0, time - open_step_.start_time);
      stats_.llm_ms += elapsed;
      if (first >= 0) {
        stats_.ttft_ms += std::max<int64_t>(0, first - open_step_.start_time);
        stats_.ttft_steps += 1;
        // 只有 usage 报了合法 outputTokens 才计解码时间——没有分子就没速度可算。
        if (has_usage) {
          const Json* out = usage.find("outputTokens");
          if (out != nullptr && out->is_number() && out->as_int64() >= 0) {
            stats_.decode_ms += std::max<int64_t>(0, time - first);
            stats_.decode_tokens += out->as_int64();
          }
        }
      }
      open_step_ = OpenStep{};  // 每 step 一条 message：关闭边界防重复计入
    }

    // ---- tokenUsage（usage-projection.ts:147-160）----
    // 原版用 (turn,step) 的 `last` 槽做「替换而非累加」；本内核同一 step 的
    // assistant/attempt 与 assistant/message 都可能带 usage，所以这里**只累计一次**：
    // 以 assistant/message 为准（它是该 step 的终态样本，原版 :137-141 同序）。
    if (has_usage) {
      usage_.uncached_input = CountOf(usage, "inputTokens");
      usage_.output = CountOf(usage, "outputTokens");
      usage_.cache_read = CountOf(usage, "cacheReadTokens");
      usage_.cache_write = CountOf(usage, "cacheWriteTokens");
      // 压力分子：prompt 侧三项之和（usage-projection.ts:93-95 的 pressureFrom）
      pressure_.pressure_tokens =
          usage_.uncached_input + usage_.cache_read + usage_.cache_write;
    }
    return;
  }

  if (type == "tool/call") {
    return;  // 本内核的 toolMs 折叠未实现（原版按 callId 配对，见注释）
  }

  if (type == "step/end") {
    const int64_t turn = IntOf(data, "turn");
    // 原版 projection.ts:206-212：同一轮的第二个 step 不再给 turns 加一。
    if (stats_.last_turn != turn) {
      stats_.turns += 1;
      stats_.last_turn = turn;
    }
    stats_.steps += 1;
    open_step_ = OpenStep{};
    return;
  }

  if (type == "turn/end") {
    open_step_ = OpenStep{};
    return;
  }

  // ---- contextBreakdown ----
  //
  // 原版靠 estimateMessage 逐节点计价（breakdown-projection.ts 引用 estimate.ts），
  // 本内核还没有等价实现（压缩阈值用的是 compaction.cc 的 MeasureSurface）。
  // 所以 breakdown 恒为**三字段皆 0**：客户端照原版「breakdown 为空就不画图例」
  // 的分支渲染（ContextMeter.tsx:155）。不伪造组成比例。

  // （turnOutline 的折叠在 Apply 开头单独处理，见那里；它要 seq、且要精确复刻原版
  //   「draft 变化不动 turns」的语义，混在这串 if 里容易被别的 return 抢掉。）
}

Json SessionProjections::TurnOutline() const {
  // 原版 wire.view = state.turns（**不含 draft**）：只在 turn 边界变化，草稿期保持
  // 同一个数组，客户端的 change feed 因此不会在流式期间抖动。
  JsonArray turns;
  turns.reserve(outline_turns_.size());
  for (const OutlineEntry& entry : outline_turns_) {
    JsonObject item;
    item.emplace_back("turn", Json(entry.turn));
    item.emplace_back("seq", Json(entry.seq));
    item.emplace_back("prompt", Json(entry.prompt));
    item.emplace_back("response", Json(entry.response));
    turns.push_back(Json(JsonObject(std::move(item))));
  }
  return Json(std::move(turns));
}
Json SessionProjections::Values() const {
  JsonObject values;

  // contextPressure：只有拿到 contextWindow 才出该键（原版 wire schema 里它是 optional）。
  // 这是客户端 `if (context === null) return null` 的判据，画 0% 假环比不画更坏。
  if (pressure_.context_window > 0) {
    JsonObject p;
    p.emplace_back("contextWindow", Json(pressure_.context_window));
    if (pressure_.pressure_tokens > 0) {
      p.emplace_back("pressureTokens", Json(pressure_.pressure_tokens));
      // projectedTokens = max(0, pressure + surface 位移 - 采样时 surface)
      // （usage-projection.ts:204-210）。本内核没有 surface 折叠，位移恒 0，
      // 所以 projectedTokens == pressureTokens；仍照原式写，便于将来接 surface。
      p.emplace_back("projectedTokens", Json(pressure_.pressure_tokens));
    }
    values.emplace_back("contextPressure", Json(JsonObject(std::move(p))));
  }

  // sessionStats：八字段全出（原版 viewSchema 全是 required）。
  {
    JsonObject s;
    s.emplace_back("turns", Json(stats_.turns));
    s.emplace_back("steps", Json(stats_.steps));
    s.emplace_back("llmMs", Json(stats_.llm_ms));
    s.emplace_back("toolMs", Json(stats_.tool_ms));
    s.emplace_back("ttftMs", Json(stats_.ttft_ms));
    s.emplace_back("ttftSteps", Json(stats_.ttft_steps));
    s.emplace_back("decodeMs", Json(stats_.decode_ms));
    s.emplace_back("decodeTokens", Json(stats_.decode_tokens));
    values.emplace_back("sessionStats", Json(JsonObject(std::move(s))));
  }

  // tokenUsage：四桶全出（原版 viewSchema 全是 required nonnegative）。
  {
    JsonObject u;
    u.emplace_back("uncachedInputTokens", Json(usage_.uncached_input));
    u.emplace_back("outputTokens", Json(usage_.output));
    u.emplace_back("cacheReadTokens", Json(usage_.cache_read));
    u.emplace_back("cacheWriteTokens", Json(usage_.cache_write));
    values.emplace_back("tokenUsage", Json(JsonObject(std::move(u))));
  }

  return Json(JsonObject(std::move(values)));
}

}  // namespace dsh