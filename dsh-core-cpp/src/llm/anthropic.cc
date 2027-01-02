// SPDX-License-Identifier: Apache-2.0
#include "dsh/llm/anthropic.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/net.h"
#include "dsh/llm/stream_idle_timeout.h"

namespace dsh {
namespace {

constexpr std::size_t kReadChunk = 8192;
constexpr std::size_t kMaxHeaderBytes = 64 * 1024;
constexpr std::size_t kMaxBodyBytes = 32 * 1024 * 1024;
constexpr int kConnectTimeoutMs = 30000;
constexpr std::int64_t kFallbackMaxTokens = 8192;

// ---- 文本小工具 ----

void ToLowerAscii(std::string* s) {
  for (char& c : *s) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
}

std::string TrimCopy(std::string_view s) {
  std::size_t begin = 0;
  std::size_t end = s.size();
  while (begin < end && (s[begin] == ' ' || s[begin] == '\t')) ++begin;
  while (end > begin && (s[end - 1] == ' ' || s[end - 1] == '\t')) --end;
  return std::string(s.substr(begin, end - begin));
}

bool ContainsToken(std::string_view haystack, std::string_view needle) {
  return haystack.find(needle) != std::string_view::npos;
}

Status ParsePort(std::string_view text, std::uint16_t* out) {
  if (text.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: 端口为空");
  unsigned value = 0;
  for (char c : text) {
    if (c < '0' || c > '9') return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: 端口不是数字");
    value = value * 10 + static_cast<unsigned>(c - '0');
    if (value > 65535) return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: 端口越界");
  }
  if (value == 0) return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: 端口不能为 0");
  *out = static_cast<std::uint16_t>(value);
  return Status();
}

std::int64_t ParseContentLength(const std::string& text) {
  std::int64_t value = 0;
  bool any = false;
  for (char c : text) {
    if (c < '0' || c > '9') break;
    any = true;
    value = value * 10 + (c - '0');
    if (value > (std::int64_t{1} << 50)) return -1;
  }
  return any ? value : -1;
}

std::int64_t ParseChunkSize(std::string_view line) {
  std::size_t i = 0;
  while (i < line.size() && (line[i] == ' ' || line[i] == '\t')) ++i;
  std::int64_t value = 0;
  bool any = false;
  for (; i < line.size(); ++i) {
    const char c = line[i];
    int digit = -1;
    if (c >= '0' && c <= '9') digit = c - '0';
    else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
    else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
    else break;
    any = true;
    value = value * 16 + digit;
    if (value > (std::int64_t{1} << 40)) return -1;
  }
  return any ? value : -1;
}

// ---- 端点解析 ----

struct Endpoint {
  bool tls = false;
  bool ipv6 = false;
  std::string host;
  std::uint16_t port = 0;
  std::string host_header;
  std::string path;
};

Status ParseBaseUrl(std::string_view base, Endpoint* out) {
  std::string_view rest = base;
  if (rest.size() >= 7 && rest.compare(0, 7, "http://") == 0) {
    out->tls = false;
    rest.remove_prefix(7);
  } else if (rest.size() >= 8 && rest.compare(0, 8, "https://") == 0) {
    out->tls = true;
    rest.remove_prefix(8);
  } else {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "anthropic: base_url 必须以 http:// 或 https:// 开头");
  }

  const std::size_t slash = rest.find('/');
  const std::string_view authority =
      (slash == std::string_view::npos) ? rest : rest.substr(0, slash);
  std::string prefix = (slash == std::string_view::npos) ? std::string()
                                                         : std::string(rest.substr(slash));
  if (authority.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: base_url 缺主机名");
  }

  std::string_view port_text;
  if (authority.front() == '[') {
    const std::size_t close = authority.find(']');
    if (close == std::string_view::npos) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: IPv6 字面量缺 ]");
    }
    out->ipv6 = true;
    out->host = std::string(authority.substr(1, close - 1));
    const std::string_view after = authority.substr(close + 1);
    if (!after.empty()) {
      if (after.front() != ':') {
        return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: IPv6 字面量后有多余字符");
      }
      port_text = after.substr(1);
    }
  } else {
    const std::size_t colon = authority.rfind(':');
    if (colon == std::string_view::npos) {
      out->host = std::string(authority);
    } else {
      out->host = std::string(authority.substr(0, colon));
      port_text = authority.substr(colon + 1);
    }
  }
  if (out->host.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: base_url 缺主机名");
  }

  if (port_text.empty()) {
    out->port = out->tls ? 443 : 80;
  } else {
    Status st = ParsePort(port_text, &out->port);
    if (!st) return st;
  }

  const bool default_port = out->tls ? (out->port == 443) : (out->port == 80);
  if (default_port) {
    out->host_header = out->ipv6 ? "[" + out->host + "]" : out->host;
  } else {
    const std::string suffix = ":" + std::to_string(out->port);
    out->host_header = (out->ipv6 ? "[" + out->host + "]" : out->host) + suffix;
  }

  while (!prefix.empty() && prefix.back() == '/') prefix.pop_back();
  // 调用方可能已经把版本段写进 base_url；再拼一次会得到 /v1/v1/messages。
  if (prefix.size() >= 3 && prefix.compare(prefix.size() - 3, 3, "/v1") == 0) {
    prefix += "/messages";
  } else {
    prefix += "/v1/messages";
  }
  out->path = prefix;
  return Status();
}

// ---- 请求体 ----

/// 全空白文本判定（原版用 String.prototype.trim()，含 \n/\r）。
bool IsBlankText(std::string_view s) {
  for (char c : s) {
    if (c != ' ' && c != '\t' && c != '\r' && c != '\n') return false;
  }
  return true;
}

/// Anthropic 的工具调用 id 有字符集与长度约束。
///
/// 原版 pi-ai/dist/api/anthropic-messages.js:1033-1035：
///   id.replace(/[^a-zA-Z0-9_-]/g, "_").slice(0, 64)
/// 跨协议来的 id（例如 Responses 的 call_id 与 item_id 拼接串）不归一化
/// 会被服务端 400；这里逐字照抄该规则。
std::string NormalizeToolUseId(std::string_view id) {
  std::string out;
  out.reserve(id.size() < 64 ? id.size() : 64);
  for (char c : id) {
    if (out.size() >= 64) break;
    const bool allowed = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                         (c >= '0' && c <= '9') || c == '_' || c == '-';
    out.push_back(allowed ? c : '_');
  }
  return out;
}

/// 工具参数 JSON 文本 -> JSON 对象（解析失败/非对象时给空对象）。
///
/// 原版 pi-ai/dist/api/utils/json-parse.js:91-107 parseToolCallArguments：
/// 空文本 -> {}；解析成功且是对象 -> 该对象；解析失败或不是对象 -> {}。
/// 差别只有一处：原版失败前会先过 repairJson（json-parse.js:28-70），本内核
/// 没有 repair 器，直接退到 {}（已登记在报告里）。
/// 本内核的 LlmToolCall.arguments 是**文本**（openai.h:29-30），所以这里返回
/// 对象、由调用方决定是 dump 还是直接放进 input。
Json ParseToolArgumentsObject(const std::string& text) {
  Json parsed;
  if (IsBlankText(text)) return Json(JsonObject{});
  if (!Json::Parse(text, &parsed).ok() || !parsed.is_object()) return Json(JsonObject{});
  return parsed;
}

Status BuildRequestBody(const LlmRequest& req, std::string* out) {
  std::string system_prompt;
  JsonArray messages;
  // 连续的 tool 结果必须合并成**一条** user 消息：Anthropic 没有 tool 角色，
  // tool_result 块只能挂在 user 消息里，且必须紧跟在带 tool_use 的 assistant
  // 消息之后（前面插一条别的消息就会被判 400）。原版
  // pi-ai/dist/api/anthropic-messages.js:1193-1215：把连续的 toolResult 收集成
  // toolResults 数组后一次 push 成 role:"user"。
  JsonArray pending_tool_results;
  auto flush_tool_results = [&messages, &pending_tool_results]() {
    if (pending_tool_results.empty()) return;
    JsonObject item;
    item.emplace_back("role", Json(std::string("user")));
    item.emplace_back("content", Json(std::move(pending_tool_results)));
    messages.emplace_back(Json(std::move(item)));
    pending_tool_results = JsonArray();
  };
  for (const LlmMessage& message : req.messages) {
    if (message.role == "system") {
      // Anthropic 的 system 是顶层字段；留在 messages 里会被服务端判 400。
      if (!system_prompt.empty()) system_prompt += "\n\n";
      system_prompt += message.content;
      continue;
    }

    if (message.role == "tool") {
      // tool 消息 -> user 消息里的 tool_result 块（Anthropic 与 OpenAI 的关键
      // 差异，原版就是这么做的，照抄）。
      // 形状 {type:"tool_result", tool_use_id, content, is_error}：原版
      // anthropic-messages.js:1036-1043 convertToolResult；content 由
      // convertContentBlocks 给出，纯文本时就是字符串（同文件 :91-96）。
      //
      // is_error：原版恒发该字段、值取 msg.isError（:1041）。本内核由
      // LlmMessage.is_error 承载（openai.h 的字段注释；来源是会话事件里
      // tool/result 的 message.isError，engine.cc 两条转换路径已填充）。
      // 缺了它，工具失败对模型表现为「成功但输出是错误文本」——模型会把错误
      // 文本当结果继续推理，而不是换路重试。
      if (message.tool_call_id.empty()) continue;  // 没有 id 的 tool_result 不合法
      JsonObject block;
      block.emplace_back("type", Json(std::string("tool_result")));
      block.emplace_back("tool_use_id", Json(NormalizeToolUseId(message.tool_call_id)));
      block.emplace_back("content", Json(message.content));
      block.emplace_back("is_error", Json(message.is_error));
      pending_tool_results.emplace_back(Json(std::move(block)));
      continue;
    }

    // 出现非 tool 消息即收口累积的 tool_result，保证配对顺序不被打断。
    flush_tool_results();

    if (message.role == "assistant") {
      // assistant 的 content 是**块数组**：正文 text 块 + 每个工具调用一个
      // tool_use 块。原版 anthropic-messages.js:1122-1192：文本块（trim 后为空
      // 的丢掉，:1126-1128）在前，toolCall -> tool_use 块（:1170-1177）依次追加；
      // 一块都没有时整条消息丢掉（:1179-1180）。
      JsonArray blocks;
      // 思考块：**必须原样回传**，否则开了 extended thinking 的多轮工具调用会被
      // 服务端 400 拒绝（A2-llm-protocols 的 D4；签名绑定在生成它时的请求前缀上，
      // 见 dsh-llm-pi-ai/src/prefix-binding.ts:3-11）。
      //
      // 原版 anthropic-messages.js:1134-1168 逐条规则（本内核照抄）：
      //   * 正文 trim 后为空且没有签名 -> 整块丢弃（:1145-1146）；
      //   * 有签名 -> {type:"thinking", thinking, signature}（:1162-1167）；
      //   * 没签名 -> 降级成普通 {type:"text", text: thinking}（:1157-1160），
      //     因为 Anthropic 不接受缺签名的 thinking 块；allowEmptySignature
      //     默认 false（:148），本内核不做该 compat 通道，恒走降级分支。
      // 已知偏差（不在本任务范围，已报告）：redacted_thinking（:1136-1141）
      // 需要「密文思考」通道，本内核还没有该通道。
      //
      // 顺序：本内核的 assistant content 规范顺序是 reasoning -> text ->
      // tool-call（agent_loop.cc 的 content_of 就按这个顺序建块），所以思考块
      // 排在正文之前，与原版按 content 顺序输出的结果一致。
      if (!message.reasoning.empty() || !message.reasoning_signature.empty()) {
        const bool has_signature = !IsBlankText(message.reasoning_signature);
        if (!IsBlankText(message.reasoning) || has_signature) {
          JsonObject thinking_block;
          if (has_signature) {
            thinking_block.emplace_back("type", Json(std::string("thinking")));
            thinking_block.emplace_back("thinking", Json(message.reasoning));
            thinking_block.emplace_back("signature", Json(message.reasoning_signature));
          } else {
            thinking_block.emplace_back("type", Json(std::string("text")));
            thinking_block.emplace_back("text", Json(message.reasoning));
          }
          blocks.emplace_back(Json(std::move(thinking_block)));
        }
      }
      if (!IsBlankText(message.content)) {
        JsonObject text_block;
        text_block.emplace_back("type", Json(std::string("text")));
        text_block.emplace_back("text", Json(message.content));
        blocks.emplace_back(Json(std::move(text_block)));
      }
      for (const LlmToolCall& call : message.tool_calls) {
        JsonObject use;
        use.emplace_back("type", Json(std::string("tool_use")));
        use.emplace_back("id", Json(NormalizeToolUseId(call.id)));
        use.emplace_back("name", Json(call.name));
        use.emplace_back("input", ParseToolArgumentsObject(call.arguments));
        blocks.emplace_back(Json(std::move(use)));
      }
      if (blocks.empty()) continue;
      JsonObject item;
      item.emplace_back("role", Json(std::string("assistant")));
      item.emplace_back("content", Json(std::move(blocks)));
      messages.emplace_back(Json(std::move(item)));
      continue;
    }

    // user：纯字符串内容（原版 :1088-1094 字符串同样原样发出；全空白的
    // 原版不 push，这里保持同口径）。其余角色原版一律不产生消息
    // （anthropic-messages.js:1059-1216 只认 system/user/assistant/toolResult），
    // 这里同样跳过，避免把未知角色原样漏给服务端。
    if (message.role != "user") continue;
    if (IsBlankText(message.content)) continue;
    JsonObject item;
    item.emplace_back("role", Json(message.role));
    item.emplace_back("content", Json(message.content));
    messages.emplace_back(Json(std::move(item)));
  }
  flush_tool_results();

  if (messages.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "anthropic: messages 里至少要有一条非 system 消息");
  }

  // 思考预算：Anthropic 的 thinking 只有「开/关 + 预算 token 数」，没有档位名，
  // 所以等级 -> 预算在上层映射好再塞进来。预算必须小于 max_tokens，
  // 否则服务端直接 400；这里在必要时把 max_tokens 顶到预算之上。
  // 等级集合已扩到 none/minimal/low/medium/high/xhigh/max（见 openai.h 的
  // IsValidReasoningEffort）。向上取整到更强的档位容易超出预算，这里按档递增地给；
  // max_tokens 会被顶到 budget 之上，所以高档位的预算不会把自己憋死。
  std::int64_t budget = 0;
  if (req.reasoning_effort == "minimal") budget = 512;
  else if (req.reasoning_effort == "low") budget = 1024;
  else if (req.reasoning_effort == "medium") budget = 4096;
  else if (req.reasoning_effort == "high") budget = 8192;
  else if (req.reasoning_effort == "xhigh") budget = 16384;
  else if (req.reasoning_effort == "max") budget = 32768;

  std::int64_t max_tokens =
      req.max_tokens > 0 ? static_cast<std::int64_t>(req.max_tokens) : kFallbackMaxTokens;
  if (budget > 0 && max_tokens <= budget) max_tokens = budget + 1024;

  JsonObject root;
  root.emplace_back("model", Json(req.model));
  root.emplace_back("max_tokens", Json(max_tokens));
  if (budget > 0) {
    JsonObject thinking;
    thinking.emplace_back("type", Json(std::string("enabled")));
    thinking.emplace_back("budget_tokens", Json(budget));
    root.emplace_back("thinking", Json(std::move(thinking)));
  }
  if (!system_prompt.empty()) root.emplace_back("system", Json(std::move(system_prompt)));
  root.emplace_back("messages", Json(std::move(messages)));
  // 工具声明：Anthropic 的 tools 是扁平形状 {name, description, input_schema}。
  //
  // 原版 pi-ai/dist/api/anthropic-messages.js:963-976（params.tools =
  // convertToolDefinitions(...)）与 :1300-1330（convertTools 的逐字段产出）。
  // 不发这个字段，模型就完全不知道有工具可用，永远不会返回 tool_use —— 这是
  // D1 断点。
  //
  // input_schema 的口径照原版 :1310-1320 的 legacyInputSchema（strict 未开启时
  // 就走这一支）：{type:"object", properties: schema.properties ?? {},
  // required: schema.required ?? []}，不是把整个 JSON Schema 原样塞进去。
  if (!req.tools.empty()) {
    JsonArray tools;
    tools.reserve(req.tools.size());
    for (const LlmToolSpec& spec : req.tools) {
      if (spec.name.empty()) continue;
      const Json* props = spec.parameters.is_object() ? spec.parameters.find("properties")
                                                     : nullptr;
      const Json* required = spec.parameters.is_object() ? spec.parameters.find("required")
                                                         : nullptr;
      JsonObject input_schema;
      input_schema.emplace_back("type", Json(std::string("object")));
      input_schema.emplace_back("properties",
                                props != nullptr && props->is_object() ? *props : Json(JsonObject{}));
      input_schema.emplace_back(
          "required", required != nullptr && required->is_array() ? *required : Json(JsonArray{}));
      JsonObject entry;
      entry.emplace_back("name", Json(spec.name));
      entry.emplace_back("description", Json(spec.description));
      entry.emplace_back("input_schema", Json(std::move(input_schema)));
      tools.emplace_back(Json(std::move(entry)));
    }
    if (!tools.empty()) root.emplace_back("tools", Json(std::move(tools)));
  }
  root.emplace_back("stream", Json(req.stream));
  *out = Json(std::move(root)).dump();
  return Status();
}

// ---- 读连接 ----

// 把 Connection 的字节流变成“按行/按长度取”的带缓冲读取器。
class SocketReader final {
 public:
  /// 读口类型：带空闲超时的看门狗（dsh/llm/stream_idle_timeout.h）。
  ///
  /// 原版对整个流套一把空闲超时伞（dsh-llm-pi-ai/src/adapter.ts:441-442），
  /// 本内核的 Connection::ReadSome 没有超时参数（include/dsh/core/net.h:23-27），
  /// 所以把阻塞读挪进看门狗，这里只换持有的对象，读循环一行不动。
  explicit SocketReader(StreamIdleTimeout* conn) : conn_(conn) {}

  std::size_t buffered() const noexcept { return buf_.size() - pos_; }
  bool at_eof() const noexcept { return eof_; }

  Status Fill() {
    if (eof_) return Status::Error(ErrorCode::kDisconnected, "anthropic: 连接已到 EOF");
    char tmp[kReadChunk];
    std::size_t got = 0;
    Status st = conn_->ReadSome(tmp, sizeof(tmp), &got);
    // 空闲超时（code=kLlmTimeout）原样上抛，让上层与重试链看到 TIMEOUT 而不是
    // 被归一成「传输错误」（原版 dsh-llm-pi-ai/src/adapter.ts:504-506）。
    if (!st) return st;
    if (got == 0) {
      eof_ = true;
      return Status::Error(ErrorCode::kDisconnected, "anthropic: 连接已到 EOF");
    }
    buf_.append(tmp, got);
    return Status();
  }

  void Take(std::size_t n, std::string* out) {
    const std::size_t avail = buffered();
    if (n > avail) n = avail;
    out->append(buf_, pos_, n);
    pos_ += n;
    Compact();
  }

  Status ReadLine(std::string* line) {
    for (;;) {
      const std::size_t nl = buf_.find('\n', pos_);
      if (nl != std::string::npos) {
        line->assign(buf_, pos_, nl - pos_);
        pos_ = nl + 1;
        Compact();
        StripCr(line);
        return Status();
      }
      Status st = Fill();
      if (!st) {
        // 对端在最后一行没给换行就关了：把残余交出去，避免丢最后一条。
        if (buffered() > 0) {
          line->assign(buf_, pos_, buffered());
          pos_ = buf_.size();
          Compact();
          StripCr(line);
          return Status();
        }
        return st;
      }
    }
  }

  Status ReadExact(std::size_t n, std::string* out) {
    out->clear();
    out->reserve(n);
    while (out->size() < n) {
      if (buffered() == 0) {
        Status st = Fill();
        if (!st) return st;
        continue;
      }
      const std::size_t take = std::min(n - out->size(), buffered());
      out->append(buf_, pos_, take);
      pos_ += take;
      Compact();
    }
    return Status();
  }

  Status ReadAll(std::string* out) {
    out->clear();
    for (;;) {
      if (buffered() > 0) {
        out->append(buf_, pos_, buffered());
        pos_ = buf_.size();
        Compact();
      }
      Status st = Fill();
      if (!st) return eof_ ? Status() : st;
    }
  }

 private:
  static void StripCr(std::string* line) {
    if (!line->empty() && line->back() == '\r') line->pop_back();
  }

  void Compact() {
    if (pos_ >= kReadChunk && pos_ * 2 >= buf_.size()) {
      buf_.erase(0, pos_);
      pos_ = 0;
    }
  }

  StreamIdleTimeout* conn_;
  std::string buf_;
  std::size_t pos_ = 0;
  bool eof_ = false;
};

// ---- 响应体分帧（chunked / content-length / 读到关闭） ----

class BodyReader final {
 public:
  BodyReader(SocketReader* in, bool chunked, std::int64_t content_length)
      : in_(in), chunked_(chunked), content_left_(chunked ? -1 : content_length) {}

  // 追加一段解好的响应体字节；ok 且 *chunk 为空表示响应体结束。
  Status ReadSome(std::string* chunk) {
    chunk->clear();
    if (done_) return Status();
    return chunked_ ? ReadChunked(chunk) : ReadPlain(chunk);
  }

 private:
  Status ReadPlain(std::string* chunk) {
    if (content_left_ == 0) {
      done_ = true;
      return Status();
    }
    if (in_->buffered() == 0) {
      Status st = in_->Fill();
      if (!st) {
        // 没有 content-length 时对端关闭就是正常结束；有长度时算截断。
        if (in_->at_eof() && content_left_ < 0) {
          done_ = true;
          return Status();
        }
        return st;
      }
    }
    std::size_t take = in_->buffered();
    if (content_left_ >= 0 && static_cast<std::int64_t>(take) > content_left_) {
      take = static_cast<std::size_t>(content_left_);
    }
    in_->Take(take, chunk);
    if (content_left_ >= 0) {
      content_left_ -= static_cast<std::int64_t>(take);
      if (content_left_ == 0) done_ = true;
    }
    return Status();
  }

  Status ReadChunked(std::string* chunk) {
    while (chunk->empty()) {
      if (chunk_left_ == 0) {
        std::string line;
        Status st = in_->ReadLine(&line);
        if (!st) return st;
        const std::int64_t size = ParseChunkSize(line);
        if (size < 0) {
          return Status::Error(ErrorCode::kParse,
                               "anthropic: 非法的 chunk 长度行: " + line);
        }
        if (size == 0) {
          // 0 块后面可能跟 trailer 头，读到空行为止。
          for (;;) {
            std::string trailer;
            Status ts = in_->ReadLine(&trailer);
            if (!ts || trailer.empty()) break;
          }
          done_ = true;
          return Status();
        }
        chunk_left_ = size;
      }
      if (in_->buffered() == 0) {
        Status st = in_->Fill();
        if (!st) return st;
      }
      const std::size_t take = std::min(
          static_cast<std::size_t>(chunk_left_), in_->buffered());
      in_->Take(take, chunk);
      chunk_left_ -= static_cast<std::int64_t>(take);
      if (chunk_left_ == 0) {
        std::string crlf;
        Status st = in_->ReadExact(2, &crlf);
        if (!st) return st;
      }
    }
    return Status();
  }

  SocketReader* in_;
  bool chunked_ = false;
  std::int64_t content_left_ = -1;
  std::int64_t chunk_left_ = 0;
  bool done_ = false;
};

// ---- SSE ----

class SseReader final {
 public:
  SseReader(SocketReader* in, bool chunked, std::int64_t content_length)
      : body_(in, chunked, content_length) {}

  // 取下一个事件；*has=false 表示流已结束。
  Status Next(std::string* name, std::string* data, bool* has) {
    name->clear();
    data->clear();
    *has = false;
    for (;;) {
      for (;;) {
        const std::size_t nl = pending_.find('\n');
        if (nl == std::string::npos) break;
        std::string line = pending_.substr(0, nl);
        pending_.erase(0, nl + 1);
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (ConsumeLine(line, name, data)) {
          *has = true;
          return Status();
        }
      }
      std::string chunk;
      Status st = body_.ReadSome(&chunk);
      if (!st) return st;
      if (chunk.empty()) {
        if (!pending_.empty()) {
          std::string line = pending_;
          pending_.clear();
          if (!line.empty() && line.back() == '\r') line.pop_back();
          if (ConsumeLine(line, name, data)) {
            *has = true;
            return Status();
          }
        }
        // 少数网关省掉末尾空行，仍把最后一个 data 交出去。
        if (!data->empty()) *has = true;
        return Status();
      }
      pending_ += chunk;
    }
  }

 private:
  // @returns 是否凑齐一个事件（空行且已有 data）。SSE 以空行分帧。
  bool ConsumeLine(const std::string& line, std::string* name, std::string* data) {
    if (line.empty()) {
      if (data->empty()) {
        name->clear();
        return false;
      }
      return true;
    }
    if (line.front() == ':') return false;  // 注释/保活
    const std::size_t colon = line.find(':');
    if (colon == std::string::npos) return false;
    const std::string field = line.substr(0, colon);
    std::string value = line.substr(colon + 1);
    if (!value.empty() && value.front() == ' ') value.erase(0, 1);
    if (field == "event") {
      *name = value;
    } else if (field == "data") {
      if (!data->empty()) data->push_back('\n');
      data->append(value);
    }
    return false;
  }

  BodyReader body_;
  std::string pending_;
};

// ---- HTTP 响应头 ----

struct ResponseHead {
  int code = 0;
  std::map<std::string, std::string> headers;
};

Status ReadStatusLine(SocketReader* reader, int* code) {
  std::string line;
  for (int attempt = 0; attempt < 4; ++attempt) {
    Status st = reader->ReadLine(&line);
    if (!st) {
      // LLM 失败码（空闲超时 kLlmTimeout / 用户取消 kLlmAborted）原样上抛：它们是
      // 正常控制流，不能被归一成可重试的 kTransport（与 openai.cc 的
      // ClassifyReadError「看门狗给出的 LLM 失败码原样保留」同口径）。
      if (IsLlmFailureCode(st.code()) && !st.ok()) return st;
      return Status::Error(ErrorCode::kTransport, "anthropic: 读状态行失败: " + st.message());
    }
    if (!line.empty()) break;
  }
  if (line.empty()) return Status::Error(ErrorCode::kParse, "anthropic: 状态行是空行");
  if (line.compare(0, 5, "HTTP/") != 0) {
    return Status::Error(ErrorCode::kParse, "anthropic: 不是 HTTP 响应: " + line);
  }
  const std::size_t space = line.find(' ');
  if (space == std::string::npos) {
    return Status::Error(ErrorCode::kParse, "anthropic: 状态行缺状态码: " + line);
  }
  int value = 0;
  bool any = false;
  std::size_t i = space + 1;
  while (i < line.size() && line[i] >= '0' && line[i] <= '9') {
    any = true;
    value = value * 10 + (line[i] - '0');
    ++i;
  }
  if (!any || value < 100 || value > 999) {
    return Status::Error(ErrorCode::kParse, "anthropic: 状态码非法: " + line);
  }
  *code = value;
  return Status();
}

Status ReadHead(SocketReader* reader, ResponseHead* head) {
  for (;;) {
    Status st = ReadStatusLine(reader, &head->code);
    if (!st) return st;
    head->headers.clear();
    std::size_t total = 0;
    for (;;) {
      std::string line;
      st = reader->ReadLine(&line);
      if (!st) {
        if (IsLlmFailureCode(st.code()) && !st.ok()) return st;
        return Status::Error(ErrorCode::kTransport, "anthropic: 读响应头失败: " + st.message());
      }
      if (line.empty()) break;
      total += line.size();
      if (total > kMaxHeaderBytes) {
        return Status::Error(ErrorCode::kParse, "anthropic: 响应头超长");
      }
      const std::size_t colon = line.find(':');
      if (colon == std::string::npos) continue;
      std::string name = line.substr(0, colon);
      ToLowerAscii(&name);
      // 同名头取最后一个：content-length/transfer-encoding 都只需一个生效值。
      head->headers[name] = TrimCopy(line.substr(colon + 1));
    }
    // 100-continue / 103 之类只是中间响应，真正的响应头跟在后面。
    if (head->code >= 100 && head->code < 200) continue;
    return Status();
  }
}

// 非 2xx → 原版 LLM 失败码（与 openai.cc 的 HttpErrorStatus 用**同一条分类链**）。
//
// 原版两个协议共用一份分类（审计 H5：notes/audit/A2-llm-protocols.md:189 指出
// 本内核 anthropic 与 openai 两侧口径不一致；这里改成一致）：
//   @deepseek-ai/dsh-llm-deepseek/src/transport.ts:29-36
//   401/403 -> AUTH；402/quota 措辞 -> QUOTA；429 -> RATE_LIMIT；
//   上下文超限措辞 -> CONTEXT_WINDOW_EXCEEDED；400/413 -> INVALID_REQUEST；
//   >=500 -> SERVER；其余 -> SERVER（原版本支是动态 HTTP_<status>，C++ enum 表达
//   不了，统一落到 SERVER，已在报告里登记）。
ErrorCode CodeForHttpStatus(int status) {
  if (status == 401 || status == 403) return ErrorCode::kLlmAuth;
  if (status == 402) return ErrorCode::kLlmQuota;
  if (status == 429) return ErrorCode::kLlmRateLimit;
  if (status == 400 || status == 413 || status == 422) return ErrorCode::kLlmInvalidRequest;
  // 原版 :36 的兜底是 SERVER（有 status 时是 HTTP_<status>，无 status 才是
  // SERVER；本枚举没有动态成员，两者都并到 SERVER）。>=500 同属 SERVER。
  return ErrorCode::kLlmServer;
}

Status ReadErrorBody(SocketReader* reader, bool chunked, std::int64_t content_length,
                     std::string* text) {
  text->clear();
  BodyReader body(reader, chunked, content_length);
  for (;;) {
    std::string chunk;
    Status st = body.ReadSome(&chunk);
    if (!st) return Status();  // 错误体读不出来就放弃，状态码本身已是主信息
    if (chunk.empty()) return Status();
    text->append(chunk);
    if (text->size() >= 4096) {
      text->resize(4096);
      return Status();
    }
  }
}

// ---- usage ----

void ReadUsage(const Json& usage, std::int64_t* input_tokens, std::int64_t* output_tokens,
               std::int64_t* cache_read, std::int64_t* cache_write) {
  *input_tokens = usage.get_int64("input_tokens", *input_tokens);
  *output_tokens = usage.get_int64("output_tokens", *output_tokens);
  // Anthropic 把缓存读/写从 input_tokens 里拆出来单独报，缺字段时保持原值。
  *cache_read = usage.get_int64("cache_read_input_tokens", *cache_read);
  *cache_write = usage.get_int64("cache_creation_input_tokens", *cache_write);
}

// 归一化口径：openai 的 prompt_tokens 是含缓存的总提示量，这里把 Anthropic 拆开的
// 三段折回去，调用方可以直接复用 LlmUsage/ParseUsage，不必为两家写两套读法。
Json BuildUsageJson(std::int64_t input_tokens, std::int64_t output_tokens,
                    std::int64_t cache_read, std::int64_t cache_write) {
  const std::int64_t prompt = input_tokens + cache_read + cache_write;
  JsonObject usage;
  usage.emplace_back("input_tokens", Json(input_tokens));
  usage.emplace_back("output_tokens", Json(output_tokens));
  usage.emplace_back("cache_read_input_tokens", Json(cache_read));
  usage.emplace_back("cache_creation_input_tokens", Json(cache_write));
  usage.emplace_back("prompt_tokens", Json(prompt));
  usage.emplace_back("completion_tokens", Json(output_tokens));
  usage.emplace_back("total_tokens", Json(prompt + output_tokens));
  if (cache_read > 0) {
    JsonObject details;
    details.emplace_back("cached_tokens", Json(cache_read));
    usage.emplace_back("prompt_tokens_details", Json(std::move(details)));
  }
  return Json(std::move(usage));
}

/// 把 Anthropic `stop_reason` 归一成 LlmFinishReason。
///
/// 逐字照 pi-ai/dist/api/anthropic-messages.js:1331-1353 的 mapStopReason：
///   "end_turn" | "pause_turn" | "stop_sequence" -> kStop
///       （:1333-1334 / :1344-1345 / :1346-1347；后两者原版注释：
///        pause_turn "Stop is good enough -> resubmit"、我们不发 stop
///        sequences 所以 stop_sequence 不会出现）
///   "max_tokens"                          -> kMaxTokens（:1335-1336）
///   "tool_use"                            -> kToolCalls（:1337-1338）
///   "refusal" | "sensitive" | 未知       -> 原版停在 error（:1339-1353），
///                                              未知取值直接 throw。
/// @returns true = 三种成功终态之一；false = 应当报错终止，原因写入 err。
bool MapAnthropicStopReason(std::string_view raw, LlmFinishReason* out, std::string* err) {
  if (raw == "end_turn" || raw == "pause_turn" || raw == "stop_sequence") {
    if (out != nullptr) *out = LlmFinishReason::kStop;
    return true;
  }
  if (raw == "max_tokens") {
    if (out != nullptr) *out = LlmFinishReason::kMaxTokens;
    return true;
  }
  if (raw == "tool_use") {
    if (out != nullptr) *out = LlmFinishReason::kToolCalls;
    return true;
  }
  if (raw == "refusal") {
    // 原版 :1339-1343：stop_details.explanation 优先，否则用固定文本。
    if (err != nullptr) *err = "The model refused to complete the request";
    return false;
  }
  if (raw == "sensitive") {
    if (err != nullptr) *err = "Provider stopped with: sensitive";
    return false;
  }
  if (err != nullptr) *err = "Unhandled stop reason: " + std::string(raw);
  return false;
}

/// 一次性（stream=false）响应的 content 数组。
Status ConsumeFinalMessage(const Json& message,
                           const AnthropicClient::DeltaCallback& on_delta,
                           const AnthropicClient::UsageCallback& on_usage) {
  const Json* content = message.find("content");
  if (content && content->is_array()) {
    for (const Json& block : content->array()) {
      const std::string type = block.get_string("type");
      LlmDelta delta;
      if (type == "text") {
        delta.text = block.get_string("text");
      } else if (type == "thinking") {
        delta.is_reasoning = true;
        delta.text = block.get_string("thinking");
        // 一次性响应里的 thinking 块同样带签名（原版建块处
        // anthropic-messages.js:523-543 的 thinkingSignature，值取
        // content_block.signature ?? ""）：非流式里签名与正文在**同一个块**上，
        // 不取它就只能回传无签名块（:1150-1160 降级成 text）。
        delta.signature = block.get_string("signature");
        if (delta.signature.empty()) delta.signature = block.get_string("thinkingSignature");
      } else if (type == "tool_use") {
        // 一次性响应里的 tool_use 块 {id, name, input}：映射成 LlmToolCall，
        // 字段口径与流式收口那条路径完全一致（原版 anthropic-messages.js:544-557
        // 建的块就是 {type:"toolCall", id, name, arguments}）。
        // 原版请求恒为 stream:true（:926）；非流式是本内核自有的降级路径，
        // 这里补齐是为了关掉流式时不丢工具调用。
        LlmToolCall call;
        call.id = block.get_string("id");
        call.name = block.get_string("name");
        const Json* input = block.find("input");
        call.arguments = (input != nullptr && input->is_object()) ? input->dump() : std::string("{}");
        if (!call.id.empty() || !call.name.empty()) {
          LlmDelta call_delta;
          call_delta.tool_calls.push_back(std::move(call));
          Status call_st = on_delta(call_delta);
          if (!call_st) return call_st;
        }
        continue;
      } else {
        continue;
      }
      // 空正文的块一般不打扰上层；但**带签名的思考块**例外：原版 :1145-1146
      // 的丢弃条件是「正文 trim 后为空 **且** 没有签名」，也就是「空正文但有
      // 签名」的块必须活下来（它是合法回传的 thinking 块），这里同口径。
      if (delta.text.empty() && delta.signature.empty()) continue;
      Status st = on_delta(delta);
      if (!st) return st;
    }
  }
  const Json* usage = message.find("usage");
  if (usage && on_usage) {
    std::int64_t input_tokens = 0;
    std::int64_t output_tokens = 0;
    std::int64_t cache_read = 0;
    std::int64_t cache_write = 0;
    ReadUsage(*usage, &input_tokens, &output_tokens, &cache_read, &cache_write);
    Json normalized = BuildUsageJson(input_tokens, output_tokens, cache_read, cache_write);
    Status st = on_usage(normalized);
    if (!st) return st;
  }
  // 非流式也要把 stop_reason 交上去（它与流式的
  // message_delta.delta.stop_reason 同一份语义）。原版只有流式路径
  // （anthropic-messages.js:926 写死 stream:true），这里按同一口径处理。
  const std::string stop_reason = message.get_string("stop_reason");
  if (!stop_reason.empty()) {
    LlmFinishReason finish = LlmFinishReason::kUnknown;
    std::string reason_text;
    if (!MapAnthropicStopReason(stop_reason, &finish, &reason_text)) {
      return Status::Error(ErrorCode::kLlmPiAiError, "anthropic: " + reason_text);
    }
    LlmDelta terminal;
    terminal.finish_reason = finish;
    return on_delta(terminal);
  }
  return Status();
}

/// 本协议自己会发的头 = 通用保留头 + anthropic 独有几项。
///
/// 通用部分直接复用 llm_headers::CommonReservedHeaderNames()，与 openai.cc
/// 用同一份清单；这里只补凭据（x-api-key）、版本协商与编码协商三项。
const std::vector<std::string_view>& AnthropicReservedHeaders() {
  static const std::vector<std::string_view> kReserved = [] {
    std::vector<std::string_view> out = llm_headers::CommonReservedHeaderNames();
    out.push_back("anthropic-version");
    out.push_back("x-api-key");
    out.push_back("accept-encoding");
    return out;
  }();
  return kReserved;
}

}  // namespace

Status AnthropicClient::Stream(const LlmRequest& req, DeltaCallback on_delta,
                               UsageCallback on_usage) {
  if (!on_delta) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: on_delta 不可为空");
  }
  if (req.model.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: model 不可为空");
  }
  // 头是手工拼的，凭据里混进换行会变成头注入。
  if (req.api_key.find_first_of("\r\n") != std::string::npos) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "anthropic: api_key 含换行");
  }

  Endpoint endpoint;
  Status st = ParseBaseUrl(req.base_url, &endpoint);
  if (!st) return st;

  std::string body;
  st = BuildRequestBody(req, &body);
  if (!st) return st;

  ConnectOptions options;
  options.host = endpoint.host;
  options.port = endpoint.port;
  options.timeout_ms = kConnectTimeoutMs;
  options.tls = endpoint.tls;
  options.tls_server_name = endpoint.tls ? endpoint.host : std::string();

  // 取消探针：连接（最多 kConnectTimeoutMs）之前先查一次；连接成功后、写请求前
  // 再查一次；读等待由看门狗每 <=100ms 查（见下方 watchdog.SetCancelProbe）。
  if (req.cancel_probe && req.cancel_probe()) {
    return Status::Error(ErrorCode::kLlmAborted,
                         "llm: 已按用户取消中止请求（stream cancelled）");
  }
  std::unique_ptr<Connection> conn;
  st = Connect(options, &conn);
  if (!st) return st;
  if (!conn) return Status::Error(ErrorCode::kTransport, "anthropic: Connect 返回空连接");

  // 必须持有 unique_ptr 的**引用**：下面的看门狗会把连接所有权 move 走。
  // 若持裸指针，move 之后它悬空，而 guard 声明在 watchdog 之前、析构在它之后
  // （局部对象逆序析构），就会在 watchdog 关掉连接后再对同一对象 Close() 一次
  // —— use-after-free。持引用则 move 后判空即可，关闭交给看门狗。
  struct CloseGuard final {
    std::unique_ptr<Connection>& conn;
    ~CloseGuard() { if (conn != nullptr) conn->Close(); }
  } guard{conn};

  std::string wire;
  wire.reserve(body.size() + 512);
  wire += "POST " + endpoint.path + " HTTP/1.1\r\n";
  wire += "host: " + endpoint.host_header + "\r\n";
  wire += "anthropic-version: 2023-06-01\r\n";
  wire += "content-type: application/json\r\n";
  wire += req.stream ? "accept: text/event-stream\r\n" : "accept: application/json\r\n";
  // 自己不解压，明确要求不压缩，避免收到 gzip 后当成 SSE 乱解析。
  wire += "accept-encoding: identity\r\n";
  if (!req.api_key.empty()) wire += "x-api-key: " + req.api_key + "\r\n";
  wire += "content-length: " + std::to_string(body.size()) + "\r\n";
  // 用户自定义头（设置 models.providers[*].headers）。过滤/追加逻辑与
  // openai.cc 共用 llm_headers（同一份实现），这里只声明本协议自己会发的头，
  // 免得用户把 host/anthropic-version/x-api-key 覆掉。必须排在 connection 前
  // ——头块以空行收尾，追加只能发生在收尾之前。
  llm_headers::AppendExtraHeaders(&wire, req.extra_headers,
                                  AnthropicReservedHeaders());
  wire += "connection: close\r\n\r\n";
  wire += body;

  if (req.cancel_probe && req.cancel_probe()) {
    return Status::Error(ErrorCode::kLlmAborted,
                         "llm: 已按用户取消中止请求（stream cancelled）");
  }
  // 可取消的整段写（与 openai.cc 共用）：对端不读时 WriteAll 会无限期卡在 send 上，
  // 分块写并在块间查取消探针；命中返回 kLlmAborted，原样上抛。
  st = WriteAllCancellable(conn.get(), wire.data(), wire.size(), req.cancel_probe);
  if (!st) return st;

  // ---- 空闲超时看门狗接线（与 openai.cc 同一份实现、同一条原版依据）----
  //   dsh-llm-pi-ai/src/adapter.ts:441-442  把整个流套在 idleWatchdog 下；
  //   dsh-timeout/src/index.ts:123-128      语义是「相邻两次数据的最大间隔」；
  //   dsh-llm-pi-ai/src/adapter.ts:504-506  到点映射成 LLM 失败码 TIMEOUT。
  // TLS 连接不能跨线程 Close（net_posix.cc:1175-1193 的 SSL_free），传 false。
  StreamIdleTimeout watchdog;
  watchdog.Start(std::move(conn), req.idle_timeout_ms, /*cross_thread_close=*/!endpoint.tls);
  // 取消探针：模型停顿/长思考（对端很久不发字节）时 ReadSome 每 <=100ms 查一次，
  // 命中立刻返回 kLlmAborted（读循环原样上抛），不必等下一个 chunk 或空闲超时。
  if (req.cancel_probe) watchdog.SetCancelProbe(req.cancel_probe);

  SocketReader reader(&watchdog);
  ResponseHead head;
  st = ReadHead(&reader, &head);
  if (!st) return st;

  bool chunked = false;
  std::int64_t content_length = -1;
  const auto transfer = head.headers.find("transfer-encoding");
  if (transfer != head.headers.end()) {
    std::string value = transfer->second;
    ToLowerAscii(&value);
    chunked = ContainsToken(value, "chunked");
  }
  if (!chunked) {
    const auto declared = head.headers.find("content-length");
    if (declared != head.headers.end()) content_length = ParseContentLength(declared->second);
  }

  if (head.code < 200 || head.code >= 300) {
    std::string text;
    ReadErrorBody(&reader, chunked, content_length, &text);
    std::string provider_message;
    std::string provider_type;
    Json parsed;
    if (Json::Parse(text, &parsed).ok()) {
      const Json* error = parsed.find("error");
      if (error) {
        provider_message = error->get_string("message");
        // error.type 参与分类：原版 providerError（dsh-llm-deepseek/src/transport.ts:27-35）
        // 用 type 决定 AUTH / RATE_LIMIT / INVALID_REQUEST / SERVER。
        provider_type = error->get_string("type");
      }
    }
    std::string message = "anthropic: HTTP " + std::to_string(head.code);
    if (!provider_message.empty()) message += ": " + provider_message;
    ErrorCode failure = CodeForHttpStatus(head.code);
    // 状态码是粗口径；provider 的 type 更准（同一个 400 可能是 invalid_request_error
    // 也可能是 authentication_error）。原版两侧都看，这里照做（:30、:32、:34、:35）。
    if (provider_type == "authentication_error" || provider_type == "permission_error") {
      failure = ErrorCode::kLlmAuth;
    } else if (provider_type == "rate_limit_error") {
      failure = ErrorCode::kLlmRateLimit;
    } else if (provider_type == "invalid_request_error") {
      failure = ErrorCode::kLlmInvalidRequest;
    } else if (provider_type == "overloaded_error" || provider_type == "api_error") {
      failure = ErrorCode::kLlmServer;
    }
    return Status::Error(failure, std::move(message), text);
  }

  if (!req.stream) {
    std::string payload;
    BodyReader body_reader(&reader, chunked, content_length);
    for (;;) {
      std::string chunk;
      Status read_status = body_reader.ReadSome(&chunk);
      if (!read_status) return read_status;
      if (chunk.empty()) break;
      payload += chunk;
      if (payload.size() > kMaxBodyBytes) {
        return Status::Error(ErrorCode::kParse, "anthropic: 响应体过大");
      }
    }
    Json message;
    st = Json::Parse(payload, &message);
    if (!st) return Status::Error(ErrorCode::kParse, "anthropic: 响应不是 JSON: " + st.message());
    return ConsumeFinalMessage(message, on_delta, on_usage);
  }

  SseReader sse(&reader, chunked, content_length);
  // tool_use 块的累积槽，按 content_block 的 index 对齐。
  //
  // 原版 pi-ai/dist/api/anthropic-messages.js 的做法是：content_block_start
  // 时若 type=="tool_use" 就建一个 {type:"toolCall", id, name, arguments:{},
  // partialJson:""} 块（:544-557）；content_block_delta 的
  // "input_json_delta" 把 partial_json 拼进 partialJson（:586-598）；
  // content_block_stop 时 Object.assign(block, parseToolCallArguments(
  // block.partialJson)) 再把 partialJson 删掉（:629-640）—— 也就是**参数是
  // 一段段 JSON 文本拼起来、块收口时才解析成对象**。
  //
  // 本内核的 LlmDelta.tool_calls 是「一次性给全的完整调用」（openai.h:104-110），
  // 所以在这里累积、块收口时整批发一个 LlmDelta。
  struct ToolUseSlot {
    std::string id;
    std::string name;
    std::string partial_json;  // 原版 partialJson
  };
  std::map<std::int64_t, ToolUseSlot> tool_uses;
  std::int64_t input_tokens = 0;
  std::int64_t output_tokens = 0;
  std::int64_t cache_read = 0;
  std::int64_t cache_write = 0;
  bool saw_message_stop = false;
  // 最后一次在 message_delta 里看到的 stop_reason（已归一）。
  LlmFinishReason pending_finish = LlmFinishReason::kUnknown;
  bool saw_stop_reason = false;
  /// 流是被 [DONE] 哨兵收尾的（这类网关不发 message_delta）。
  bool saw_done_sentinel = false;

  for (;;) {
    std::string event_name;
    std::string data;
    bool has_event = false;
    st = sse.Next(&event_name, &data, &has_event);
    if (!st) return st;
    if (!has_event) break;
    if (data == "[DONE]") {  // 少数兼容网关用这个哨兵代替 message_stop
      saw_message_stop = true;
      saw_done_sentinel = true;
      break;
    }

    Json event;
    st = Json::Parse(data, &event);
    if (!st) {
      return Status::Error(ErrorCode::kParse, "anthropic: SSE data 不是 JSON", data);
    }
    std::string type = event.get_string("type");
    if (type.empty()) type = event_name;  // 事件名与 data.type 通常一致，缺一个也能走

    if (type == "ping") continue;

    if (type == "error") {
      const Json* error = event.find("error");
      const std::string error_type = error ? error->get_string("type") : std::string();
      const std::string message = error ? error->get_string("message") : data;
      // 流内 error 事件 → 原版 LLM 失败码。
      //
      // 原版分类见 dsh-llm-deepseek/src/transport.ts:29-36（与 HTTP 层同一条链）：
      //   rate_limit_error -> RATE_LIMIT（:32）、overloaded_error -> SERVER（:35）、
      //   authentication_error/permission_error -> AUTH（:30）、
      //   invalid_request_error -> INVALID_REQUEST（:34）。
      // 改前这里 overloaded 也被归成 kTransport（可重试的传输错误），语义上把
      // 「上游过载」当成了「网络断了」；两者重试都成立，但客户端分级提示与统计
      // 会分不清（审计 H1/H4：notes/audit/A2-llm-protocols.md:194-196）。
      ErrorCode code = ErrorCode::kLlmServer;  // 原版 :36 的兜底
      if (error_type == "rate_limit_error") {
        code = ErrorCode::kLlmRateLimit;
      } else if (error_type == "authentication_error" ||
                 error_type == "permission_error") {
        code = ErrorCode::kLlmAuth;
      } else if (error_type == "invalid_request_error") {
        code = ErrorCode::kLlmInvalidRequest;
      }
      return Status::Error(
          code,
          "anthropic: " + (error_type.empty() ? std::string("error") : error_type) + ": " + message,
          data);
    }

    if (type == "message_start") {
      const Json* message = event.find("message");
      const Json* usage = message ? message->find("usage") : nullptr;
      if (usage) {
        ReadUsage(*usage, &input_tokens, &output_tokens, &cache_read, &cache_write);
        if (on_usage) {
          Json normalized = BuildUsageJson(input_tokens, output_tokens, cache_read, cache_write);
          st = on_usage(normalized);
          if (!st) return st;
        }
      }
      continue;
    }

    if (type == "content_block_start") {
      const Json* block = event.find("content_block");
      const std::string block_type = block ? block->get_string("type") : std::string();
      const std::int64_t index = event.get_int64("index", -1);
      // tool_use 块开始：记下 id/name，参数从 input_json_delta 里拼
      // （原版 anthropic-messages.js:544-557 的 toolCall 块创建）。
      // 原版对缺 id/name 的 malformed 块会报错（D12），本内核暂未加该校验。
      if (block_type == "tool_use" && index >= 0 && block != nullptr) {
        ToolUseSlot& use = tool_uses[index];
        use.id = block->get_string("id");
        use.name = block->get_string("name");
        // 少数网关在 start 里就给完整 input：此时直接当参数文本用，
        // 后续没有 input_json_delta 也能收口（原版 :551 的
        // arguments: input ?? {} 是同一层意思）。
        const Json* input = block->find("input");
        if (input != nullptr && input->is_object() && !input->object().empty()) {
          use.partial_json = input->dump();
        }
      }
      continue;
    }

    if (type == "content_block_delta") {
      const Json* delta_json = event.find("delta");
      if (!delta_json) continue;
      const std::string delta_type = delta_json->get_string("type");
      // 工具参数增量：按 content_block index 拼进对应 tool_use 槽。
      // 原版 anthropic-messages.js:586-598：
      //   block.partialJson += event.delta.partial_json
      // 参数是**一段段 JSON 文本**，块收口（content_block_stop）时才解析。
      if (delta_type == "input_json_delta") {
        // 只往**已经开过**的 tool_use 槽里拼：原版 :586-598 是
        // `if (block && block.type === "toolCall") block.partialJson += ...`，
        // 没有对应块就丢弃。凭空建槽会在块收口时发出一个 id/name 全空的假调用。
        const std::int64_t index = event.get_int64("index", -1);
        if (index >= 0) {
          auto slot = tool_uses.find(index);
          if (slot != tool_uses.end()) {
            slot->second.partial_json += delta_json->get_string("partial_json");
          }
        }
        continue;
      }
      LlmDelta delta;
      if (delta_type == "text_delta") {
        delta.text = delta_json->get_string("text");
      } else if (delta_type == "thinking_delta") {
        // 硬约束：思考增量必须打上 is_reasoning，否则会被拼进正文。
        delta.is_reasoning = true;
        delta.text = delta_json->get_string("thinking");
        if (delta.text.empty()) delta.text = delta_json->get_string("text");  // 兼容网关的别名
      } else if (delta_type == "signature_delta") {
        // 思考块签名增量（anthropic-messages.js:599-606）：
        //   block.thinkingSignature += event.delta.signature
        // 原版在这里**只更新块状态、不推 stream 事件**，所以这段没有 text；
        // 但签名必须送到上层 —— 否则回传时拿不到签名，只能走 :1150-1160 的
        // 「降级成 text 块」分支，服务端会把它当成可见正文（A2 的 D4/J3）。
        //
        // 本内核的 LlmDelta 是「文本 + 元信息」：is_reasoning 置真（签名属于
        // 思考块），text 留空，signature 带上本片。上层按到达顺序做 +=，
        // 与 :603-604 的累加语义一致。
        delta.is_reasoning = true;
        delta.signature = delta_json->get_string("signature");
        if (delta.signature.empty()) delta.signature = delta_json->get_string("thinking_signature");
        if (delta.signature.empty()) continue;  // 空签名片段不打扰上层
        st = on_delta(delta);
        if (!st) return st;
        continue;
      } else {
        continue;  // 其余 delta（含未知类型）与文本无关
      }
      if (delta.text.empty()) continue;  // 空增量不打扰上层
      st = on_delta(delta);
      if (!st) return st;
      continue;
    }

    if (type == "content_block_stop") {
      // 工具调用收口：参数文本拼完了，解析成对象并整批交给上层。
      // 原版 anthropic-messages.js:608-640：content_block_stop 时
      // Object.assign(block, parseToolCallArguments(block.partialJson))，
      // 然后发 toolcall_end。解释器（json-parse.js:91-107）对空文本给 {}，
      // 解析失败/非对象也给 {}，绝不把半截 JSON 交出去。
      const std::int64_t index = event.get_int64("index", -1);
      auto it = tool_uses.find(index);
      if (it == tool_uses.end()) continue;
      ToolUseSlot use = std::move(it->second);
      tool_uses.erase(it);
      LlmToolCall call;
      call.id = use.id;
      call.name = use.name;
      // LlmToolCall.arguments 是 JSON 文本（openai.h:29-30）：解析后重新
      // dump，保证交给上层的是一段合法 JSON（解析失败时给 "{}"）。
      call.arguments = ParseToolArgumentsObject(use.partial_json).dump();
      LlmDelta delta;
      delta.tool_calls.push_back(std::move(call));
      st = on_delta(delta);
      if (!st) return st;
      continue;
    }

    if (type == "message_delta") {
      // 终止原因就在这个事件里（anthropic-messages.js:647-654：
      //   if (event.delta.stop_reason) output.stopReason = mapStopReason(...)
      // ）。原版先写 output.stopReason、再在流收尾时统一判定
      // —— 所以这里也先把它存下来，等 message_stop 到了才交给上层，
      // 避免在中间事件上提前宣告结束。
      if (const Json* delta_json = event.find("delta");
          delta_json != nullptr && delta_json->is_object()) {
        const std::string raw_stop = delta_json->get_string("stop_reason");
        if (!raw_stop.empty()) {
          // 原版 :1349-1352 对 refusal 会取 stop_details.explanation；本内核的
          // 失败文本不承诺与 provider 原文一致，只保留可分类的
          // 固定措辞（与非流式同一份实现）。
          std::string stop_args;
          if (const Json* details = delta_json->find("stop_details");
              details != nullptr && details->is_object()) {
            stop_args = details->get_string("explanation");
          }
          LlmFinishReason mapped = LlmFinishReason::kUnknown;
          std::string reason_text;
          if (!MapAnthropicStopReason(raw_stop, &mapped, &reason_text)) {
            if (raw_stop == "refusal" && !stop_args.empty()) reason_text = stop_args;
            return Status::Error(ErrorCode::kLlmPiAiError, "anthropic: " + reason_text);
          }
          pending_finish = mapped;
          saw_stop_reason = true;
        }
      }
      const Json* usage = event.find("usage");
      if (usage) {
        ReadUsage(*usage, &input_tokens, &output_tokens, &cache_read, &cache_write);
        if (on_usage) {
          Json normalized = BuildUsageJson(input_tokens, output_tokens, cache_read, cache_write);
          st = on_usage(normalized);
          if (!st) return st;
        }
      }
      continue;
    }

    if (type == "message_stop") {
      saw_message_stop = true;
      break;  // 显式结束，不必等对端关连接
    }
    // 其余事件（signature_delta 所在块已由 content_block_stop 收口、ping 之外的
    // 未知事件）无文本可发，忽略即可 —— 与解析前的行为一致，不因新增 tool_use
    // 分支而改变其它事件的可忽略性。
  }

  if (!saw_message_stop) {
    return Status::Error(ErrorCode::kTransport, "anthropic: 流在 message_stop 之前结束");
  }
  // 原版在收尾时把 `stopReason === "pending"` 当成“流没给结果”报错
  // （anthropic-messages.js:690-692："Anthropic stream ended without a stop reason"）。
  // 本内核对应：message_stop 到了但从未看到 stop_reason。
  // 注意这不是新加的严格性：它描述的是已有事实（没有结束原因），
  // 只是原来没有人去看这一位。
  //
  // 存在一个已知的宽松口径：少数兼容网关用 `data: [DONE]` 代替
  // message_stop（本文件 :1075-1078），那条路径不会有 message_delta，也就
  // 不会有 stop_reason。报错会让这类网关下每次调用都失败 —— 它们
  // 在改动前是能工作的。所以这里只对「真正走完 message_stop
  // 协议」的流报错，对「用 [DONE] 提前收尾」的流保持旧行为。
  if (!saw_stop_reason && !saw_done_sentinel) {
    return Status::Error(ErrorCode::kLlmPiAiError,
                         "anthropic: Anthropic stream ended without a stop reason");
  }
  // 终止帧：内容已经全部交上去了，这里只补「为何停下」。
  // 对 [DONE] 提前收尾的网关，它从来没给过 stop_reason，
  // pending_finish 仍是 kUnknown —— 不发终止帧，保持改动前的可观察行为
  // （上层不会因为多一个 unknown 帧而误判）。
  if (pending_finish != LlmFinishReason::kUnknown) {
    LlmDelta terminal;
    terminal.finish_reason = pending_finish;
    const Status emitted = on_delta(terminal);
    if (!emitted) return emitted;
  }
  return Status();
}

}  // namespace dsh
