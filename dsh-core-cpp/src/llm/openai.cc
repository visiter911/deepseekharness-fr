// SPDX-License-Identifier: Apache-2.0
#include "dsh/llm/openai.h"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <map>
#include <memory>
#include <cstdlib>
#include <fstream>
#include <sys/stat.h>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/net.h"
#include "dsh/llm/stream_idle_timeout.h"

namespace dsh {
namespace {

// 头部上限：防止对端用超长头把内存吃光（正常响应头远小于此值）。
constexpr std::size_t kMaxHeadBytes = 256u * 1024u;
// 出错时只保留正文前若干字节，够定位问题即可。
constexpr std::size_t kErrorBodyCap = 8u * 1024u;
// 诊断用：流式响应也留一小段原始字节，便于解释“这不是 SSE”。
constexpr std::size_t kRawProbeCap = 4u * 1024u;
constexpr std::size_t kReadChunk = 16u * 1024u;

std::string ToLower(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (const char c : s) {
    out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
  }
  return out;
}

std::string_view Trim(std::string_view s) {
  while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.remove_prefix(1);
  while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.remove_suffix(1);
  return s;
}

std::string Truncate(std::string_view s, std::size_t max) {
  if (s.size() <= max) return std::string(s);
  return std::string(s.substr(0, max)) + "...";
}

int HexVal(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

// ---- URL 拆分 ----

struct UrlParts {
  std::string scheme;  // "http" / "https"
  std::string host;
  std::uint16_t port = 0;
  std::string path;  // 已去尾斜杠；根路径为空串
  bool tls = false;
};

// 只支持 http(s)://host[:port][/prefix]；base_url 里带查询串是配置错误，直接报出来。
Status ParseBaseUrl(const std::string& base_url, UrlParts* out) {
  const std::size_t sep = base_url.find("://");
  if (sep == std::string::npos) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "llm: base_url 需以 http:// 或 https:// 开头: " + base_url);
  }
  const std::string scheme = ToLower(std::string_view(base_url).substr(0, sep));
  if (scheme != "http" && scheme != "https") {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "llm: 不支持的 scheme: " + scheme);
  }
  std::string rest = base_url.substr(sep + 3);
  // 结尾的 '/' 一律去掉，后面统一拼 "/v1/chat/completions"，避免出现 "//v1/..."。
  while (!rest.empty() && rest.back() == '/') rest.pop_back();
  if (rest.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 缺少主机名");
  }
  const std::size_t slash = rest.find('/');
  std::string hostport = rest.substr(0, slash);
  std::string path = (slash == std::string::npos) ? std::string() : rest.substr(slash);
  if (hostport.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 缺少主机名");
  }

  std::string host;
  std::string port_text;
  if (hostport.front() == '[') {  // IPv6 字面量
    const std::size_t close = hostport.find(']');
    if (close == std::string::npos) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "llm: IPv6 地址缺少 ]");
    }
    host = hostport.substr(1, close - 1);
    if (close + 1 < hostport.size()) {
      if (hostport[close + 1] != ':') {
        return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 端口格式错误");
      }
      port_text = hostport.substr(close + 2);
    }
  } else {
    const std::size_t colon = hostport.rfind(':');
    if (colon == std::string::npos) {
      host = hostport;
    } else {
      host = hostport.substr(0, colon);
      port_text = hostport.substr(colon + 1);
    }
  }
  if (host.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 缺少主机名");
  }

  UrlParts parts;
  parts.scheme = scheme;
  parts.host = std::move(host);
  parts.tls = (scheme == "https");
  if (port_text.empty()) {
    parts.port = parts.tls ? 443 : 80;
  } else {
    std::uint32_t v = 0;
    for (const char c : port_text) {
      if (c < '0' || c > '9') {
        return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 端口非法: " + port_text);
      }
      v = v * 10 + static_cast<std::uint32_t>(c - '0');
      if (v > 65535) {
        return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 端口越界: " + port_text);
      }
    }
    if (v == 0) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "llm: base_url 端口非法: " + port_text);
    }
    parts.port = static_cast<std::uint16_t>(v);
  }
  // 根路径记为空串，拼接时按前缀处理。
  if (path == "/") path.clear();
  parts.path = std::move(path);
  *out = std::move(parts);
  return Status();
}

// ---- HTTP 响应头 ----

struct ResponseHead {
  int status = 0;
  std::string reason;
  std::map<std::string, std::string> headers;  // 头名小写

  std::string Header(std::string_view name) const {
    const auto it = headers.find(ToLower(name));
    return it == headers.end() ? std::string() : it->second;
  }
};

// 找头部结束位置；返回 {头长度, 分隔符长度}，未完成时 first==npos。
std::pair<std::size_t, std::size_t> FindHeadEnd(std::string_view buf) {
  const std::size_t crlf = buf.find("\r\n\r\n");
  if (crlf != std::string_view::npos) return {crlf, 4};
  const std::size_t lf = buf.find("\n\n");  // 容忍没有 CR 的实现
  if (lf != std::string_view::npos) return {lf, 2};
  return {std::string_view::npos, 0};
}

Status ParseResponseHead(std::string_view text, ResponseHead* out) {
  ResponseHead head;
  std::size_t pos = 0;
  bool first = true;
  while (pos <= text.size()) {
    std::size_t nl = text.find('\n', pos);
    if (nl == std::string_view::npos) nl = text.size();
    std::string_view line = text.substr(pos, nl - pos);
    pos = nl + 1;
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    if (first) {
      first = false;
      if (line.substr(0, 5) != "HTTP/") {
        return Status::Error(ErrorCode::kParse, "llm: 响应状态行非法");
      }
      const std::size_t sp1 = line.find(' ');
      if (sp1 == std::string_view::npos) {
        return Status::Error(ErrorCode::kParse, "llm: 响应状态行缺少状态码");
      }
      std::string_view rest = line.substr(sp1 + 1);
      const std::size_t sp2 = rest.find(' ');
      std::string_view code = (sp2 == std::string_view::npos) ? rest : rest.substr(0, sp2);
      int status = 0;
      if (code.empty() || code.size() > 3) {
        return Status::Error(ErrorCode::kParse, "llm: 响应状态码非法");
      }
      for (const char c : code) {
        if (c < '0' || c > '9') return Status::Error(ErrorCode::kParse, "llm: 响应状态码非法");
        status = status * 10 + (c - '0');
      }
      head.status = status;
      if (sp2 != std::string_view::npos) head.reason = std::string(Trim(rest.substr(sp2 + 1)));
      continue;
    }
    if (line.empty()) continue;
    const std::size_t colon = line.find(':');
    if (colon == std::string_view::npos) continue;
    const std::string name = ToLower(Trim(line.substr(0, colon)));
    const std::string value = std::string(Trim(line.substr(colon + 1)));
    if (name.empty()) continue;
    // 同名头按规范用 ", " 合并（Transfer-Encoding 可能就是多行）。
    auto it = head.headers.find(name);
    if (it == head.headers.end()) {
      head.headers.emplace(name, value);
    } else {
      it->second += ", ";
      it->second += value;
    }
    if (pos > text.size()) break;
  }
  if (head.status == 0) {
    return Status::Error(ErrorCode::kParse, "llm: 响应头缺少状态行");
  }
  *out = std::move(head);
  return Status();
}

// ---- chunked 解码 ----
//
// 只在客户端方向用：响应体可能分块到达，逐块交给 sink，不整包缓存。
class ChunkedDecoder final {
 public:
  using Sink = std::function<Status(const char*, std::size_t)>;

  Status Feed(const char* data, std::size_t n, const Sink& sink) {
    buf_.append(data, n);
    for (;;) {
      switch (state_) {
        case State::kNeedSize: {
          const std::size_t nl = buf_.find('\n');
          if (nl == std::string::npos) return Status();
          std::string_view line(buf_.data(), nl);
          if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
          std::size_t size = 0;
          std::size_t digits = 0;
          for (const char c : line) {
            if (c == ';') break;  // 分块扩展，忽略
            const int v = HexVal(c);
            if (v < 0) break;
            size = size * 16 + static_cast<std::size_t>(v);
            ++digits;
            if (size > (1u << 30)) {
              return Status::Error(ErrorCode::kParse, "llm: chunk 长度过大");
            }
          }
          if (digits == 0) {
            return Status::Error(ErrorCode::kParse, "llm: chunk 长度行非法");
          }
          buf_.erase(0, nl + 1);
          if (size == 0) {
            state_ = State::kTrailer;
          } else {
            remaining_ = size;
            state_ = State::kBody;
          }
          break;
        }
        case State::kBody: {
          if (remaining_ == 0) {
            state_ = State::kBodyCrlf;
            break;
          }
          if (buf_.empty()) return Status();
          const std::size_t take = std::min(remaining_, buf_.size());
          Status st = sink(buf_.data(), take);
          if (!st) return st;
          buf_.erase(0, take);
          remaining_ -= take;
          if (remaining_ == 0) state_ = State::kBodyCrlf;
          break;
        }
        case State::kBodyCrlf: {
          const std::size_t nl = buf_.find('\n');
          if (nl == std::string::npos) return Status();
          buf_.erase(0, nl + 1);
          state_ = State::kNeedSize;
          break;
        }
        case State::kTrailer: {
          const std::size_t nl = buf_.find('\n');
          if (nl == std::string::npos) return Status();
          std::string_view line(buf_.data(), nl);
          buf_.erase(0, nl + 1);
          if (line.empty() || line == "\r") state_ = State::kDone;
          break;
        }
        case State::kDone:
          return Status();
      }
    }
  }

  bool Done() const noexcept { return state_ == State::kDone; }
  // @returns 是否收到了终止块（0 长度块 + 尾随空行）。
  bool saw_terminal_chunk() const noexcept { return state_ == State::kTrailer || state_ == State::kDone; }

 private:
  enum class State { kNeedSize, kBody, kBodyCrlf, kTrailer, kDone };

  std::string buf_;
  std::size_t remaining_ = 0;
  State state_ = State::kNeedSize;
};

// ---- SSE 行解析 ----
//
// 定义见 openai.h 的 SseLineParser（挪出去是为了能脱离网络单测分帧行为：
// [DONE] 与多行 data 的派发直接决定工具调用交付时机，属于审查 #11 的接线面）。

// ---- 请求体 ----
//
// 逐字段对照原版（行号均指
// node_modules/@earendil-works/pi-ai/dist/api/openai-completions.js，
// 除非另注 utils/text.js 等）：
//   * 消息循环骨架              ↔ convertMessages L907-1138
//   * system：只有 i===0 是完整提示；i>0 是「系统段落更新」帧
//                               ↔ L917-929（getSystemMessageText 见
//                                 utils/text.js:11-18，更新帧见 :24-35）
//   * user：content 恒为字符串   ↔ L931-937
//   * assistant：content 为字符串；无正文时 content=null；既无正文又无
//     tool_calls 的整条丢弃      ↔ L965-1073（null 见 L969，丢弃见 L1070-1072）
//   * tool_calls 形状           ↔ L1027-1052
//     [{id, type:"function", function:{name, arguments}}]
//   * tool：text 块用 "\n" 连接、空正文占位、tool_call_id
//                               ↔ L1075-1098
//   * tools[]：{type, function:{name, description, parameters, strict?}}
//                               ↔ convertTools L1141-1172
//   * max_tokens / max_completion_tokens 二选一 ↔ L594-602
//   * stream_options.include_usage ↔ L588-590（supportsUsageInStreaming 默认 true）
//
// 明确**不**移植的原版分支（依赖本内核没有的字段/能力，见报告）：
//   * developer 角色（L905，需要 compat.supportsDeveloperRole；本内核恒 system）
//   * 图片块 / image_url（L938-963、L1099-1131，本内核无图片输入）
//   * reasoning_details / thinking 签名回填（L981-1018、L1054-1056）：历史里
//     不回放 thinking（engine.cc 的 RebuildHistoryFromEvents 明确丢弃
//     reasoning 块），所以「把思考塞进 assistantMsg[signature]」那一路不可达；
//     requiresReasoningContentOnAssistantMessages 的空串补位**已实现**（L1057-1061）
//   * grammar 工具（custom/grammar，L1144-1158）：需要 tool.constrainedSampling
//   * system 消息里补工具（L918-925 的 kimiToolMessage）：需要
//     compat.supportsMidConvoSystemMessages + supportsMidConvoToolAdditions，
//     且本内核的 tools 只有一份、不随消息增量变化
//   * 一工具多图时补 "Attached image(s) from tool result:" 的 user 消息
//     （L1099-1131）：本内核无图片输入
//   * prompt_cache_key / store / tool_choice 等 buildParams 专有字段（L578-624）

// ---- pi-ai compat 判定（原版 detectCompat 的等价物） ----
//
// 原版 getCompat（openai-completions.js:1320-1354）：显式 model.compat 优先，
// 缺省时用 detectCompat(model)（L1231-1315）按 provider 名与 baseUrl 推断。
// 本内核还没有 compat 设置层，所以取值按三层：LlmRequest 上的 compat_* 三态
// 字段（0/1）> detectCompat 的 baseUrl 判定 > 保守默认。
struct ResolvedCompat {
  bool requires_reasoning_content = false;
  bool requires_assistant_after_tool_result = false;
  bool supports_strict_mode = false;
};

ResolvedCompat ResolveCompat(const LlmRequest& req) {
  // detectCompat L1246：isDeepSeek = provider === "deepseek" ||
  //   baseUrl.toLowerCase().includes("deepseek.com")。
  // 本内核的 LlmRequest 没有 provider 名字段，两个可得信号都用上：
  //   * baseUrl 含 deepseek.com（原版判据的 baseUrl 那一半）；
  //   * thinking_format == "deepseek" —— 这是本内核 settings 里
  //     compat.thinkingFormat 的等价物（engine.cc:3931 传下来）。原版
  //     detectCompat L1283-1284 里 thinkingFormat 取 "deepseek" 的**充要**
  //     条件就是 isDeepSeek，所以这条信号不是新发明，而是同一个谓词的另一半。
  const std::string url = ToLower(req.base_url);
  const bool is_deepseek = url.find("deepseek.com") != std::string::npos ||
                           req.thinking_format == "deepseek";

  ResolvedCompat out;
  // L1282：requiresReasoningContentOnAssistantMessages = isDeepSeek
  out.requires_reasoning_content = is_deepseek;
  // L1280：requiresAssistantAfterToolResult 默认 false；providers/data/*.json
  // 里也没有任何模型把它打开，detectCompat 同样恒 false。
  out.requires_assistant_after_tool_result = false;
  // L1302：supportsStrictMode 默认 false，注释原文「OpenAI compatibility
  // alone does not imply strict JSON-schema tool support」。
  out.supports_strict_mode = false;

  // 三态覆盖：-1 = 未配置（按上面的自动判定），0 = 明确关闭，1 = 明确开启。
  if (req.compat_requires_reasoning_content >= 0) {
    out.requires_reasoning_content = req.compat_requires_reasoning_content != 0;
  }
  if (req.compat_requires_assistant_after_tool_result >= 0) {
    out.requires_assistant_after_tool_result =
        req.compat_requires_assistant_after_tool_result != 0;
  }
  if (req.compat_supports_strict_mode >= 0) {
    out.supports_strict_mode = req.compat_supports_strict_mode != 0;
  }
  return out;
}

/// 原版 utils/text.js:11-18 getSystemMessageText：i===0 的完整系统提示 =
/// contentText(content) 与 sections 的值按 "\n\n" 连接，空段丢弃。
/// 本内核的 LlmMessage 没有 sections（wire 上只有 role/content），退化成
/// 「原样返回 content」，不发明段落机制。
std::string SystemMessageText(const LlmMessage& m) { return m.content; }

/// 原版 utils/text.js:24-35 renderSystemMessageUpdate：i>0 的 system 被渲染成
/// "Updated system prompt section \"name\":\n\n<value>" /
/// "Removed system prompt section \"name\"." 这类更新帧。
/// 同样因为本内核没有 sections，这里与 SystemMessageText 等价（只返回正文）；
/// 将来 wire 上补了 sections，改这两个函数即可，调用点已按 i===0 分流。
std::string SystemUpdateText(const LlmMessage& m) { return m.content; }

/// 原版用 JS 的 `text.trim().length > 0` 判「有正文」（L973）。
/// 差异：这里只认 C 的 isspace（空格/\t/\n/\v/\f/\r），不含 U+00A0 等
/// Unicode 空白 —— 与原版相比只是「更不容易判空」，不会误删正文。
bool IsBlank(std::string_view text) {
  for (const char c : text) {
    if (std::isspace(static_cast<unsigned char>(c)) == 0) return false;
  }
  return true;
}

/// 历史里是否有工具往来（原版 L41-53 hasToolHistory：toolResult 消息，或带
/// toolCall 块的 assistant）。用于「本轮没有工具声明但历史有工具」时补空
/// tools 数组（L612-615）。
bool HasToolHistory(const std::vector<LlmMessage>& messages) {
  for (const auto& m : messages) {
    if (!m.tool_calls.empty()) return true;
    if (m.role == "tool") return true;  // 原版按 role === "toolResult" 判
  }
  return false;
}

/// assistant 消息（openai-completions.js:965-1073）。
/// @returns false 表示整条丢弃（L1070-1072）。
bool BuildAssistantMessage(const LlmMessage& m, const ResolvedCompat& compat,
                           Json* out) {
  JsonObject mo;
  mo.emplace_back("role", Json(std::string("assistant")));
  // L971-978：先滤掉 trim 后为空的 text 块，再 join("") 得到 assistantText。
  // 本内核的 content 已在 engine.cc:3984/3989 按块累加成单串（块边界丢了），
  // 所以这里退化成「整串 trim 后为空＝没有正文」——对单文本块消息与原版
  // 逐字节相同；多文本块时原版会丢掉纯空白块，本内核会把它们留在串里。
  const bool has_text = !IsBlank(m.content);
  // L967-970：content 初值是 null；只有 compat.requiresAssistantAfterToolResult
  // 才是 ""（有些网关不接受 null content）。
  if (has_text) {
    mo.emplace_back("content", Json(m.content));
  } else if (compat.requires_assistant_after_tool_result) {
    mo.emplace_back("content", Json(std::string()));
  } else {
    mo.emplace_back("content", Json());  // JSON null
  }
  if (!m.tool_calls.empty()) {
    // L1027-1052：[{id, type:"function", function:{name, arguments}}]；
    // arguments 是 JSON.stringify(tc.arguments)，本内核存的已是原始 JSON 串。
    JsonArray calls;
    calls.reserve(m.tool_calls.size());
    for (const auto& tc : m.tool_calls) {
      JsonObject fn;
      fn.emplace_back("name", Json(tc.name));
      fn.emplace_back("arguments", Json(tc.arguments));
      JsonObject entry;
      entry.emplace_back("id", Json(tc.id));
      entry.emplace_back("type", Json(std::string("function")));
      entry.emplace_back("function", Json(std::move(fn)));
      calls.emplace_back(Json(std::move(entry)));
    }
    mo.emplace_back("tool_calls", Json(std::move(calls)));
  }
  // L1057-1061：requiresReasoningContentOnAssistantMessages && model.reasoning
  // && reasoning_content === undefined -> reasoning_content = ""。
  //
  // 原版 L989-1018 的「有 thinking 块」分支在这里不可达：本内核的历史里
  // 没有 thinking 块（engine.cc:3814-3833 明确不回放 reasoning，LlmMessage
  // 也没有 thinking 字段），所以原版「把 thinking 塞进 assistantMsg[signature]」
  // 那一路不会发生，reasoning_content 恒为 undefined -> 恒补空串。
  // 也就是说：flag 打开时，每条 assistant 都带 reasoning_content（要么思考，
  // 要么空串），与原版在「该消息没有 thinking」情形下的结果一致。
  //
  // 原版还有一个 model.reasoning 前置条件（模型元数据声明会思考）。本内核
  // 没有单独的 model.reasoning 字段：自动判定路径只在 DeepSeek 网关命中
  // （detectCompat 的 isDeepSeek 本来就是可思考模型的家），显式路径由
  // compat_* 三态交给调用方决定。这一处差异见报告「未确定项」。
  if (compat.requires_reasoning_content) {
    mo.emplace_back("reasoning_content", Json(std::string()));
  }
  // L1070-1072：既无 content 又无 tool_calls 的 assistant 整条丢弃
  // （被中断/中止的助手轮次会留下这种空消息，服务端会以 400 拒绝）。
  if (!has_text && m.tool_calls.empty()) return false;
  *out = Json(std::move(mo));
  return true;
}

/// 工具结果消息（openai-completions.js:1075-1098）。
void BuildToolMessage(const LlmMessage& m, Json* out) {
  JsonObject mo;
  mo.emplace_back("role", Json(std::string("tool")));
  // L1081-1088：一个工具结果里的 text 块用 "\n" 连接；连接后为空时回落占位：
  // 只有图片 -> "(see attached image)"，什么都没有 -> "(no tool output)"。
  // 本内核没有图片块，且 content 已由 engine.cc:3989 拼成单串（块边界丢失），
  // 所以这里只实现「空 -> (no tool output)」这一半。
  mo.emplace_back("content", Json(m.content.empty()
                                      ? std::string("(no tool output)")
                                      : m.content));
  // L1093：tool_call_id 必带。L1095-1097 的 name 只在 compat.
  // requiresToolResultName 为真时才发（L1279 默认 false，内置模型也没有
  // 开启它的），所以不发。
  mo.emplace_back("tool_call_id", Json(m.tool_call_id));
  *out = Json(std::move(mo));
}

// 注意：OpenAI 官方流式响应默认不带 usage，需要 stream_options.include_usage；
// 兼容网关忽略该字段，因此始终发送（原版 L588-590 同样恒发：
// supportsUsageInStreaming 在 detectCompat 里恒为 true，L1276）。
std::string BuildRequestBody(const LlmRequest& req) {
  const ResolvedCompat compat = ResolveCompat(req);
  JsonObject root;
  root.emplace_back("model", Json(req.model));

  JsonArray messages;
  messages.reserve(req.messages.size());
  // L906/L1137：lastRole 用来判「上一条是不是 toolResult」。原版在每条消息
  // 处理完后执行 lastRole = msg.role（system 分支 continue 之前不赋值也不影响：
  // L1137 在循环末尾，system 也会走到）。这里每个分支末尾显式赋值，等价。
  std::string last_role;
  for (std::size_t i = 0; i < req.messages.size(); ++i) {
    const LlmMessage& m = req.messages[i];
    // L911-915：有些网关不允许 tool 结果后面直接跟 user，插一条合成的
    // assistant 桥接。compat 默认 false（L1280），只有显式开启才发。
    if (compat.requires_assistant_after_tool_result && last_role == "tool" &&
        m.role == "user") {
      JsonObject bridge;
      bridge.emplace_back("role", Json(std::string("assistant")));
      bridge.emplace_back("content",
                          Json(std::string("I have processed the tool results.")));
      messages.emplace_back(Json(std::move(bridge)));
    }
    if (m.role == "system") {
      // L917-929：i===0 用 getSystemMessageText（完整提示），i>0 用
      // renderSystemMessageUpdate（更新帧）；两者都只发非空文本（L927-928）。
      const std::string text =
          i == 0 ? SystemMessageText(m) : SystemUpdateText(m);
      if (text.empty()) continue;
      JsonObject mo;
      // L905 的 developer 角色要 compat.supportsDeveloperRole 才用；
      // 本内核没有该 compat 字段，恒用 "system"（detectCompat 里 DeepSeek 等
      // 非标准 provider 也是 false，L1274）。
      mo.emplace_back("role", Json(std::string("system")));
      mo.emplace_back("content", Json(text));
      messages.emplace_back(Json(std::move(mo)));
      last_role = "system";
      continue;
    }
    if (m.role == "tool") {
      Json out;
      BuildToolMessage(m, &out);
      messages.emplace_back(std::move(out));
      // L1132-1133：没有图片块时 lastRole 记 "toolResult"。
      last_role = "tool";
      continue;
    }
    if (m.role == "assistant") {
      Json out;
      if (!BuildAssistantMessage(m, compat, &out)) continue;
      messages.emplace_back(std::move(out));
      last_role = "assistant";
      continue;
    }
    if (m.role == "user") {
      // L931-937：无图片时 content 恒为**字符串**（原版 L938-963 的数组分支只在
      // 有图片块时触发）。空串照发 —— 原版 string 分支没有「空则跳过」的判断。
      //
      // **有图片时改用标准 content array**（1.9.16：用户发图模型看不到）：
      //   [{type:'text', text:<正文>}, {type:'image_url',
      //     image_url:{url:'data:<mediaType>;base64,<...>'}}, ...]
      // 形状取自 pi-ai openai-completions 的图片块投影。空正文时不发 text part
      // （原版数组分支 L957-958 同样是「非空才 push」），只剩图片也能成立。
      JsonObject mo;
      mo.emplace_back("role", Json(std::string("user")));
      if (m.images.empty()) {
        mo.emplace_back("content", Json(m.content));
      } else {
        // 纯函数拼 part（与单测同一份实现，见 openai.h 的 UserContentParts）。
        const Json parts = llm_headers::UserContentParts(m.content, m.images);
        // 图片全部不可用（base64 或 mediaType 为空）时退回字符串形状，
        // 保证「带图片但什么都没带上」不会变成空 content 数组被服务端拒。
        mo.emplace_back("content",
                        parts.is_array() && !parts.array().empty()
                            ? parts
                            : Json(m.content));
      }
      messages.emplace_back(Json(JsonObject(std::move(mo))));
      last_role = "user";
      continue;
    }
    // 其它 role 原版没有分支（L917/931/965/1075 之外一律不进 params），同样丢弃。
  }
  root.emplace_back("messages", Json(std::move(messages)));
  root.emplace_back("stream", Json(req.stream));
  if (req.stream) {
    JsonObject stream_options;
    stream_options.emplace_back("include_usage", Json(true));
    root.emplace_back("stream_options", Json(std::move(stream_options)));
  }
  if (req.max_tokens > 0) {
    // L594-602：字段名由 compat.maxTokensField 决定，L1278 的 take 是
    // "max_tokens" / "max_completion_tokens" 二选一；其它值按 "max_tokens"。
    root.emplace_back(
        req.max_tokens_field == "max_completion_tokens"
            ? "max_completion_tokens"
            : "max_tokens",
        Json(static_cast<std::int64_t>(req.max_tokens)));
  }
  // 思考等级：openai-chat 的下发字段是顶层 reasoning_effort。
  // none 不发（服务端默认不思考）；未知值也不发，绝不把内部枚举漏出去。
  //
  // 等级集合已扩到 none/minimal/low/medium/high/xhigh/max（见 core/engine.h 的
  // ReasoningRank）。这里**只排除 none**，其余合法档一律照发 —— 早先只白名单
  // low/medium/high，导致 minimal/xhigh/max 选了却发不出去（等于白选）。
  if (req.reasoning_effort != "none" && IsValidReasoningEffort(req.reasoning_effort)) {
    root.emplace_back("reasoning_effort", Json(req.reasoning_effort));
  }
  // compat.thinkingFormat:deepseek（桌面版同一套语义）：
  //   开启档 -> thinking:{type:"enabled"}（effort 另发，见上面）
  //   none   -> thinking:{type:"disabled"}
  // 为什么必须显式关：DeepSeek V4 这类模型经 OpenAI 兼容网关时，
  // 不传任何思考字段＝按服务端默认（开着），用户选「无」也照样思考。
  if (req.thinking_format == "deepseek") {
    JsonObject thinking;
    thinking.emplace_back(
        "type", Json(std::string(req.reasoning_effort == "none" ? "disabled" : "enabled")));
    root.emplace_back("thinking", Json(JsonObject(std::move(thinking))));
  }
  // 工具声明：OpenAI 的 tools:[{type:function, function:{name,description,parameters}}]。
  // 不发送它，模型就不知道能调工具，永远不会返回 tool_calls。
  //
  // L606-615 的两条分支：
  //   * 有工具声明 -> params.tools = convertTools(...)
  //   * 没有工具声明但历史里有 tool_calls/tool 消息 -> params.tools = []
  //     （注释原文：Anthropic via LiteLLM/proxy 在历史含工具往来时要求
  //      tools 字段存在）
  const bool has_tools = !req.tools.empty();
  if (has_tools || HasToolHistory(req.messages)) {
    JsonArray tools;
    tools.reserve(req.tools.size());
    for (const auto& t : req.tools) {
      JsonObject fn;
      fn.emplace_back("name", Json(t.name));
      fn.emplace_back("description", Json(t.description));
      fn.emplace_back("parameters", t.parameters);
      // convertTools L1160-1169：strict 只在该 provider 支持时出现，
      // 且值为 `strict ?? false`；本内核 LlmToolSpec 没有 constrainedSampling，
      // 所以 strict 恒为 false。
      if (compat.supports_strict_mode) {
        fn.emplace_back("strict", Json(false));
      }
      JsonObject entry;
      entry.emplace_back("type", Json(std::string("function")));
      entry.emplace_back("function", Json(std::move(fn)));
      tools.emplace_back(Json(std::move(entry)));
    }
    root.emplace_back("tools", Json(std::move(tools)));
  }
  const std::string body_text = Json(std::move(root)).dump();
  // 调试落盘（1.9.38 修复）：原先**无条件**追加整包 body 到固定路径，永不轮转，
  // 长会话可到 300+ MB（用户实测），且把整段对话落在外部私有目录。现在：
  //   * 默认关闭 —— 只有显式设置了 `DSH_LLM_DUMP` 才写；
  //   * 有硬上限（8 MiB），已满就不再追加；
  //   * 启动时由 [RemoveLegacyDump] 清掉旧版本留下的那份文件。
  // 单行可能很长，所以先查大小再打开：不在内存里多缓存一份 body。
  {
    const char* dump_path = std::getenv("DSH_LLM_DUMP");
    if (llm_headers::LlmDumpEnabled(dump_path)) {
      std::size_t current = 0;
      if (struct stat st{}; ::stat(dump_path, &st) == 0) {
        current = static_cast<std::size_t>(st.st_size);
      }
      const std::size_t append_size = body_text.size() + 5 /* "\n---\n" */;
      if (llm_headers::LlmDumpAllows(current, append_size)) {
        std::ofstream dump_out(dump_path, std::ios::binary | std::ios::app);
        if (dump_out) dump_out << body_text << "\n---\n";
      }
    }
  }
  return body_text;
}

std::string BuildRequestHead(const LlmRequest& req, const UrlParts& url,
                             const std::string& path, std::size_t body_len) {
  const std::uint16_t default_port = url.tls ? 443 : 80;
  std::string host = url.host;
  if (url.port != default_port) host += ":" + std::to_string(url.port);

  std::string head;
  head.reserve(256);
  head += "POST " + path + " HTTP/1.1\r\n";
  head += "Host: " + host + "\r\n";
  head += "Content-Type: application/json\r\n";
  if (req.stream) head += "Accept: text/event-stream\r\n";
  if (!req.api_key.empty()) head += "Authorization: Bearer " + req.api_key + "\r\n";
  head += "Content-Length: " + std::to_string(body_len) + "\r\n";
  head += "User-Agent: dsh-core-cpp/0.1\r\n";
  // 用户自定义头（设置 models.providers[*].headers）：逐条追加，同名（大小写
  // 不敏感）与内核自有头冲突的跳过，头名/头值里的 CR、LF 在追加时再过滤一次
  // ——解析阶段已经过滤过，这里做的是最后一道防线，防止别处手工塞进来的条目。
  llm_headers::AppendExtraHeaders(&head, req.extra_headers,
                                  llm_headers::CommonReservedHeaderNames());
  // 一次请求一条连接：流的长短不可预知，keep-alive 复用收益低。
  head += "Connection: close\r\n";
  head += "\r\n";
  return head;
}

// 非 2xx → 原版 LLM 失败码。
//
// 逐条照 @deepseek-ai/dsh-llm-deepseek/src/transport.ts:29-36 的分类顺序
// （原版两个协议的 HTTP 层共用这一条分类链，见审计 H4/H5：
// notes/audit/A2-llm-protocols.md:188-189）：
//   :30  401/403 或 authentication_error/permission_error -> AUTH
//   :31  isQuotaExceededError(detail) 或 402               -> QUOTA
//   :32  429 或 rate_limit_error                            -> RATE_LIMIT
//   :33  isContextWindowExceededError(detail)              -> CONTEXT_WINDOW_EXCEEDED
//   :34  400/413 或 invalid_request_error                  -> INVALID_REQUEST
//   :35  >=500 或 api_error/overloaded_error               -> SERVER
//   :36  其余 有 status -> HTTP_<status>；无 status -> SERVER
// 本内核的枚举里没有动态 `HTTP_<number>` 成员（error.ts:74 的模板字面量分支，
// C++ enum 表达不了），那一支退化为 SERVER —— 已在报告里登记为已知差异。
//
// 与改动前的差别（可观察）：401/403 由 gateway/unauthenticated|forbidden 改成
// AUTH；429 由 transport/error 改成 RATE_LIMIT；5xx 由 gateway/internal 改成
// SERVER；400/413 由 gateway/internal 改成 INVALID_REQUEST。这些都是重试、
// 压缩、凭据修复三条链的判定依据（审计 H1）。
Status HttpErrorStatus(const ResponseHead& head, const std::string& body) {
  const std::string detail = body.empty() ? std::string() : (": " + Truncate(body, 512));
  const std::string text = Truncate(body, 512);
  // 原版 isQuotaExceededError（dsh-llm/src/error.ts:158-166）的五条正则，逐条移植在
  // 头文件的 dsh::IsQuotaExceededWording 里（大小写不敏感、\s/_/- 等价、\b 边界），
  // 与 ErrorFromJson（流内 in-band error）共用同一份实现。
  //
  // 早先这里是手写的 has(...) 前缀判断：漏了原版多条分支（quota reached、
  // exceeding your current quota、credits depleted 等），却**多收**了裸
  // "usage limit"（原版要求后面还必须跟 exceeded/exhausted/reached）—— 任何
  // body 里出现这两个词的非 2xx 都会被误判成 QUOTA，界面就说「当前请求的额度
  // 已用尽」（真机 1.9.24 的误报）。
  const bool quota_wording = IsQuotaExceededWording(text);
  // 原版 isContextWindowExceededError（error.ts:141-147）里最稳的两类措辞。
  auto has = [&text](const char* needle) {
    return text.find(needle) != std::string::npos;
  };
  const bool context_wording = has("context length") || has("context window") ||
                               has("maximum context") || has("too long for this model");

  if (head.status == 401 || head.status == 403) {
    return Status::Error(ErrorCode::kLlmAuth,
                         "llm: HTTP " + std::to_string(head.status) +
                             " 未授权（检查 api_key）" + detail);
  }
  if (head.status == 402 || quota_wording) {
    return Status::Error(ErrorCode::kLlmQuota,
                         "llm: HTTP " + std::to_string(head.status) + " 配额/余额不足" + detail);
  }
  if (head.status == 429) {
    return Status::Error(ErrorCode::kLlmRateLimit,
                         "llm: HTTP 429 限流，可退避重试" + detail);
  }
  if (context_wording) {
    return Status::Error(ErrorCode::kLlmContextWindowExceeded,
                         "llm: 请求超出模型上下文窗口" + detail);
  }
  if (head.status == 400 || head.status == 413) {
    return Status::Error(ErrorCode::kLlmInvalidRequest,
                         "llm: HTTP " + std::to_string(head.status) +
                             " 请求被拒（参数/体积）" + detail);
  }
  if (head.status >= 500) {
    return Status::Error(ErrorCode::kLlmServer,
                         "llm: HTTP " + std::to_string(head.status) +
                             (head.reason.empty() ? std::string() : " " + head.reason) + detail);
  }
  return Status::Error(ErrorCode::kLlmServer,
                       "llm: HTTP " + std::to_string(head.status) +
                           (head.reason.empty() ? std::string() : " " + head.reason) + detail);
}

std::string StrMember(const Json& obj, std::string_view key) {
  const Json* v = obj.find(key);
  if (v == nullptr || !v->is_string()) return std::string();
  return v->as_string();
}



// 思考片段的挑选规则见 openai.h 的 llm_headers::PickReasoningDelta（与单测同一份实现）。

// 响应里带 error 对象时优先报它，比状态码更有信息量。
//
// 分类照原版 providerError（@deepseek-ai/dsh-llm-deepseek/src/transport.ts:23-45）：
//   * 用 error.type / error.code / error.message 三个字段拼 detail（:28）；
//   * 分类只看 detail 与 status（:29-36，分类链与 HttpErrorStatus 同一份）；
//   * message 用 provider 的原文（:26）。
// 这里没有 HTTP status（是**流内**的 in-band error 事件），按原版
// "status === undefined -> SERVER"（:36）落到 SERVER；但上下文超限与配额
// 两类措辞仍要先判 —— 否则一次「context too long」会被当成可重试的 SERVER，
// 重试链会白白重发同一份超长历史（原版 :31/:33 的顺序也把这两类排在 429 前）。
Status ErrorFromJson(const Json& root) {
  const Json* err = root.find("error");
  if (err == nullptr) return Status();
  std::string message;
  std::string type;
  std::string code;
  if (err->is_object()) {
    message = StrMember(*err, "message");
    type = StrMember(*err, "type");
    const Json* c = err->find("code");
    if (c != nullptr && c->is_string()) code = c->as_string();
    if (message.empty() && c != nullptr && c->is_number()) {
      message = std::to_string(c->as_int64());
    }
  } else if (err->is_string()) {
    message = err->as_string();
  }
  if (message.empty()) message = "服务端返回 error";
  const std::string detail = (type.empty() ? std::string() : " " + type) +
                             (code.empty() ? std::string() : " " + code) + " " + message;
  ErrorCode failure = ErrorCode::kLlmServer;  // 原版 :36 status===undefined -> SERVER
  if (detail.find("authentication_error") != std::string::npos ||
      detail.find("permission_error") != std::string::npos) {
    failure = ErrorCode::kLlmAuth;  // :30
  } else if (IsQuotaExceededWording(detail)) {
    // 与 HttpErrorStatus 同一份实现（原版 error.ts:158-166 的五条正则）：
    // 大小写不敏感、\s/_/- 等价、\b 边界齐全，且不认裸 "usage limit"。
    failure = ErrorCode::kLlmQuota;  // :31
  } else if (detail.find("rate_limit_error") != std::string::npos) {
    failure = ErrorCode::kLlmRateLimit;  // :32
  } else if (detail.find("context length") != std::string::npos ||
             detail.find("context window") != std::string::npos ||
             detail.find("maximum context") != std::string::npos ||
             detail.find("too long for this model") != std::string::npos) {
    failure = ErrorCode::kLlmContextWindowExceeded;  // :33
  } else if (detail.find("invalid_request_error") != std::string::npos) {
    failure = ErrorCode::kLlmInvalidRequest;  // :34
  } else if (detail.find("api_error") != std::string::npos ||
             detail.find("overloaded_error") != std::string::npos) {
    failure = ErrorCode::kLlmServer;  // :35
  }
  return Status::Error(failure,
                       "llm: " + message + (code.empty() ? std::string() : " (code=" + code + ")"));
}

/// 把 OpenAI `finish_reason` 归一成 LlmFinishReason。
///
/// 逐字照 pi-ai/dist/api/openai-completions.js:1203-1225 的 mapStopReason，
/// 再看 dsh-llm-pi-ai/src/stream.ts:116-118 翻成 harness 的 FinishReason：
///   "stop" | "end"                    -> kStop     （:1207-1209）
///   "length"                          -> kMaxTokens（:1210-1211）
///   "function_call" | "tool_calls"    -> kToolCalls（:1212-1214）
///   "content_filter" / "network_error" / 其它未知 -> 原版归成 error 终态并抛出
///                                          （:1215-1223），所以这里返回 false。
/// @param raw  服务端原始 finish_reason。
/// @param out  成功（返回 true）时写入归一值。
/// @param err  返回 false 时写入原版的 errorMessage 文本（逐字）。
/// @returns true 表示这是三种成功终态之一；false 表示原版会把它当错误终止。
bool MapOpenAiFinishReason(std::string_view raw, LlmFinishReason* out, std::string* err) {
  if (raw == "stop" || raw == "end") {
    if (out != nullptr) *out = LlmFinishReason::kStop;
    return true;
  }
  if (raw == "length") {
    if (out != nullptr) *out = LlmFinishReason::kMaxTokens;
    return true;
  }
  if (raw == "function_call" || raw == "tool_calls") {
    if (out != nullptr) *out = LlmFinishReason::kToolCalls;
    return true;
  }
  if (err != nullptr) *err = "Provider finish_reason: " + std::string(raw);
  return false;
}

/// 同 MapOpenAiFinishReason，但把失败直接变成 Status（原版在流里抛过）。
/// 同 MapOpenAiFinishReason，但把失败直接变成 Status（原版在流里抛过）。
Status OpenAiFinishReasonOrError(std::string_view raw, LlmFinishReason* out) {
  std::string message;
  if (MapOpenAiFinishReason(raw, out, &message)) return Status();
  // 原版 pi-ai 把它当 provider 错误终止；dsh-llm-pi-ai 的 classifyPiAiError
  // （stream.ts:49-76）对这段文本给不出更细的分类，落到 PI_AI_ERROR。
  return Status::Error(ErrorCode::kLlmPiAiError, "llm: " + message);
}

// 非流式响应：一次性解析 message 里的正文/思考与 usage。
Status HandleFullResponse(const std::string& body,
                          const OpenAiClient::DeltaCallback& on_delta,
                          const OpenAiClient::UsageCallback& on_usage) {
  Json root;
  Status st = Json::Parse(body, &root);
  if (!st) return Status::Error(ErrorCode::kParse, "llm: 响应体不是合法 JSON: " + st.message());
  if (!root.is_object()) {
    return Status::Error(ErrorCode::kParse, "llm: 响应体不是 JSON 对象");
  }
  st = ErrorFromJson(root);
  if (!st) return st;

  const Json* choices = root.find("choices");
  if (choices == nullptr || !choices->is_array() || choices->array().empty()) {
    return Status::Error(ErrorCode::kParse, "llm: 响应缺少 choices");
  }
  const Json* first = choices->at(0);
  if (first == nullptr || !first->is_object()) {
    return Status::Error(ErrorCode::kParse, "llm: choices[0] 不是对象");
  }
  if (const Json* msg = first->find("message"); msg != nullptr && msg->is_object()) {
    const std::string reasoning = StrMember(*msg, "reasoning_content").empty()
                                      ? StrMember(*msg, "reasoning")
                                      : StrMember(*msg, "reasoning_content");
    if (!reasoning.empty()) {
      LlmDelta d;
      d.is_reasoning = true;
      d.text = reasoning;
      st = on_delta(d);
      if (!st) return st;
    }
    const std::string content = StrMember(*msg, "content");
    if (!content.empty()) {
      LlmDelta d;
      d.is_reasoning = false;
      d.text = content;
      st = on_delta(d);
      if (!st) return st;
    }
  }
  // 非流式也要把 finish_reason 交上去：它在 choices[0].finish_reason，
  // 形状与流式完全一致（同一份响应 schema）。
  //
  // 注意：原版 pi-ai 的 openai-completions 只有流式路径
  // （openai-completions.js:581 写死 stream:true），非流式是本内核自有的降级路径；
  // 这里按同一份 finish_reason 语义处理，以免两条路径在「截断」上出现分岔。
  if (const Json* fr = first->find("finish_reason");
      fr != nullptr && fr->is_string() && !fr->as_string().empty()) {
    LlmFinishReason finish = LlmFinishReason::kUnknown;
    st = OpenAiFinishReasonOrError(fr->as_string(), &finish);
    if (!st) return st;
    LlmDelta terminal;
    terminal.finish_reason = finish;
    st = on_delta(terminal);
    if (!st) return st;
  }
  if (const Json* usage = root.find("usage"); usage != nullptr && usage->is_object() && on_usage) {
    st = on_usage(*usage);
    if (!st) return st;
  }
  return Status();
}

Status TransportReadError(const std::string& what, const std::string& detail) {
  // kTransport 是“可重试”的语义标记：调用方据此决定退避重连。
  return Status::Error(ErrorCode::kTransport, "llm: 读失败(" + what + "): " + detail);
}

// 读失败的归一：**看门狗给出的 LLM 失败码原样保留**。
//
// 原版把空闲超时抛成 LlmError(..., 'TIMEOUT')（dsh-llm-pi-ai/src/adapter.ts:504-506），
// 重试策略正是按这个码判定（dsh-llm/src/retry-policy.ts:19-25 的
// DEFAULT_RETRYABLE_CODES 含 TIMEOUT）。若在这里把它重新包成 kTransport，
// 码就丢了 —— 表面上还能重试，但「超时」与「网络断」在客户端/统计里再也分不开。
// 其余底层错误仍按既有口径归成 kTransport（与本文件 TransportReadError 一致）。
Status ClassifyReadError(const std::string& what, const Status& st) {
  if (IsLlmFailureCode(st.code()) && !st.ok()) return st;
  return TransportReadError(what, st.message());
}

// ---- 传输：发一次 JSON 请求并消费响应体 ----
//
// chat/completions 与 responses 只有「请求路径」和「事件载荷」不同；连接、
// 请求头、chunked 解码、SSE 分帧、非 2xx 的正文收集完全一样，所以收在这里共用。
// 协议差异全部交给 on_event：流式模式下每个 SSE data 载荷调用一次，
// 非流式模式下把完整正文调用一次。
struct ExchangeOptions {
  std::string path;      ///< 已含版本段，如 "/v1/chat/completions"
  std::string body;      ///< JSON 请求体
  bool want_stream = true;
};

struct ExchangeResult {
  bool stopped = false;
  /// 流式响应开头若干字节，仅在报错时用来解释“这不是 SSE”。
  std::string raw_probe;
};

using EventHandler = std::function<Status(std::string_view)>;

/// 流正常结束后的一次性回调（[DONE] / 长度读完 / 对端关闭三条出口都会走）。
///
/// 为什么放在传输层而不是让调用方在 Stream() 返回后再做：`result->stopped`
/// 只有这里知道，而「工具调用还要不要补交付」正取决于它（审查 #11 ①：
/// 网关只发 [DONE] 不发 finish_reason 时，交付只能靠这条出口）。
typedef std::function<Status(const ExchangeResult&)> StreamEndHandler;

// 响应头与响应体的读都走 `reads` 这一个读口：默认直连 conn->ReadSome（与改动前
// 逐字节一致），req.idle_timeout_ms > 0 时换成空闲超时看门狗
// （dsh/llm/stream_idle_timeout.h，原版 idleWatchdog 的等价物）。
Status ExchangeJson(const LlmRequest& req, const ExchangeOptions& opts,
                    const EventHandler& on_event, ExchangeResult* result,
                    const StreamEndHandler& on_stream_end = nullptr) {
  UrlParts url;
  Status st = ParseBaseUrl(req.base_url, &url);
  if (!st) return st;

  const std::string request_head =
      BuildRequestHead(req, url, opts.path, opts.body.size());

  ConnectOptions con_opt;
  con_opt.host = url.host;
  con_opt.port = url.port;
  con_opt.tls = url.tls;
  con_opt.tls_server_name = url.host;
  con_opt.timeout_ms = 10000;

  // 取消探针：连接建立（最多 10s）之前先查一次；连接成功后、写请求前再查一次。
  // 读等待阶段由看门狗每 <=100ms 查（见下方 watchdog.SetCancelProbe）。
  if (req.cancel_probe && req.cancel_probe()) {
    return Status::Error(ErrorCode::kLlmAborted,
                         "llm: 已按用户取消中止请求（stream cancelled）");
  }
  std::unique_ptr<Connection> conn;
  st = Connect(con_opt, &conn);
  if (!st || !conn) {
    return Status::Error(ErrorCode::kTransport,
                         "llm: 连接失败 " + url.host + ":" + std::to_string(url.port) +
                             (st.ok() ? std::string(": 未返回连接") : ": " + st.message()));
  }
  // 无论从哪条路径返回都要关连接；析构器比在每个 return 前手写 Close 可靠。
  //
  // 必须持有 unique_ptr 的**引用**而不是裸指针：下面的看门狗会把连接所有权
  // `std::move` 走，裸指针就悬空了 —— 而 closer 声明在 watchdog 之前、析构在
  // watchdog 之后（局部对象逆序析构），正好会在 watchdog 已经关掉连接之后再
  // 对同一对象调一次 Close()，典型的 use-after-free。持引用则 move 后这里是
  // 空指针，析构器什么都不做，关闭由看门狗负责。
  struct Closer {
    std::unique_ptr<Connection>& c;
    ~Closer() { if (c != nullptr) c->Close(); }
  } closer{conn};

  if (req.cancel_probe && req.cancel_probe()) {
    return Status::Error(ErrorCode::kLlmAborted,
                         "llm: 已按用户取消中止请求（stream cancelled）");
  }
  // 可取消的整段写：请求可能很大（长上下文 + 工具声明 + 图片），对端不读时
  // WriteAll 会无限期卡在 send 上；WriteAllCancellable 分块并在块间查取消探针。
  st = WriteAllCancellable(conn.get(), request_head.data(), request_head.size(),
                           req.cancel_probe);
  if (st.ok()) {
    st = WriteAllCancellable(conn.get(), opts.body.data(), opts.body.size(),
                             req.cancel_probe);
  }
  if (!st) {
    if (st.code() == ErrorCode::kLlmAborted) return st;
    return Status::Error(ErrorCode::kTransport, "llm: 写请求失败: " + st.message());
  }

  // ---- 空闲超时看门狗接线 ----
  //
  // 原版把整个流（含响应头与大模型吐 token 的全过程）套在一把空闲超时伞下：
  //   dsh-llm-pi-ai/src/adapter.ts:441-442
  //     const streamIdleTimeoutMs = profile.streamIdleTimeoutMs
  //     using watchdog = idleWatchdog(upstream, streamIdleTimeoutMs, 'LLM_STREAM_IDLE_TIMEOUT')
  //   dsh-llm-pi-ai/src/adapter.ts:475-482（watchdog.signal 交给 SDK 的 stream）
  //   dsh-llm-pi-ai/src/adapter.ts:487  （每次 next() 都在看门狗下等待）
  // 语义是「相邻两次收到数据之间的最大间隔」，不是总时长
  //   （dsh-timeout/src/index.ts:123-128）。
  //
  // 本内核的读基元没有超时参数（include/dsh/core/net.h:23-27），所以等价物
  // 由 dsh/llm/stream_idle_timeout.h 的后台预读线程提供。TLS 连接不能跨线程
  // Close（net_posix.cc:1175-1193 的 SSL_free），传 false 让看门狗自己收尾。
  StreamIdleTimeout watchdog;
  watchdog.Start(std::move(conn), req.idle_timeout_ms, /*cross_thread_close=*/!url.tls);
  // 取消探针交给看门狗：模型停顿/长思考（对端很久不发字节）时 ReadSome 每
  // <=100ms 查一次，命中立刻返回 kLlmAborted，不必等下一个 chunk 或空闲超时。
  if (req.cancel_probe) watchdog.SetCancelProbe(req.cancel_probe);

  std::vector<char> buf(kReadChunk);

  // ---- 1. 读响应头 ----
  std::string head_buf;
  std::size_t head_len = 0;
  std::size_t sep_len = 0;
  while (true) {
    const auto found = FindHeadEnd(head_buf);
    if (found.first != std::string_view::npos) {
      head_len = found.first;
      sep_len = found.second;
      break;
    }
    if (head_buf.size() > kMaxHeadBytes) {
      return Status::Error(ErrorCode::kParse, "llm: 响应头超过上限");
    }
    std::size_t got = 0;
    // 响应头同样受空闲上限约束：网关 accept 之后不回任何字节（静默半开）是
    // 移动端最常见的一种「永久转圈」，阻塞在第一个 ReadSome 上。原版把看门狗
    // 装在整个流上面（dsh-llm-pi-ai/src/adapter.ts:441-442、:475-482），
    // 所以头也在这把伞下。
    st = watchdog.ReadSome(buf.data(), buf.size(), &got);
    if (!st) return ClassifyReadError("响应头", st);
    if (got == 0) {
      return TransportReadError("响应头", "服务端在响应头完成前关闭了连接");
    }
    head_buf.append(buf.data(), got);
  }

  ResponseHead head;
  st = ParseResponseHead(std::string_view(head_buf).substr(0, head_len), &head);
  if (!st) return st;

  // ---- 2. 准备响应体解码 ----
  const bool want_stream = opts.want_stream;
  const bool chunked = ToLower(head.Header("transfer-encoding")).find("chunked") !=
                       std::string::npos;
  bool has_length = false;
  std::size_t content_length = 0;
  if (!chunked) {
    const std::string len_text = head.Header("content-length");
    if (!len_text.empty()) {
      bool ok = true;
      std::size_t v = 0;
      for (const char c : len_text) {
        if (c < '0' || c > '9') {
          ok = false;
          break;
        }
        v = v * 10 + static_cast<std::size_t>(c - '0');
        if (v > (1u << 30)) {
          ok = false;
          break;
        }
      }
      if (!ok) {
        return Status::Error(ErrorCode::kParse, "llm: Content-Length 非法: " + len_text);
      }
      has_length = true;
      content_length = v;
    }
  }

  bool done = false;        // 收到协议级收尾标记（[DONE] / response.completed）
  std::string error_body;   // 非 2xx 的正文
  std::string raw_body;     // 非流式响应的完整正文
  std::string raw_probe;    // 流式响应前若干字节，仅用于报错
  std::size_t length_left = content_length;

  SseLineParser sse(
      [&](std::string_view payload) -> Status {
        if (payload == "[DONE]") {
          done = true;
          return Status();
        }
        if (payload.empty()) return Status();
        return on_event(payload);
      },
      &done);
  ChunkedDecoder chunk_decoder;

  auto deliver = [&](const char* p, std::size_t n) -> Status {
    if (head.status < 200 || head.status >= 300) {
      if (error_body.size() < kErrorBodyCap) {
        const std::size_t take = std::min(n, kErrorBodyCap - error_body.size());
        error_body.append(p, take);
      }
      return Status();
    }
    if (!want_stream) {
      raw_body.append(p, n);
      return Status();
    }
    if (raw_probe.size() < kRawProbeCap) {
      const std::size_t take = std::min(n, kRawProbeCap - raw_probe.size());
      raw_probe.append(p, take);
    }
    return sse.Feed(p, n);
  };

  auto process_bytes = [&](const char* p, std::size_t n) -> Status {
    if (n == 0) return Status();
    if (chunked) return chunk_decoder.Feed(p, n, deliver);
    if (has_length) {
      const std::size_t take = std::min(n, length_left);
      if (take == 0) return Status();
      Status dst = deliver(p, take);
      length_left -= take;
      return dst;
    }
    return deliver(p, n);
  };

  // 头部之后可能已经带了部分正文，先消化掉。
  const std::size_t body_offset = head_len + sep_len;
  if (head_buf.size() > body_offset) {
    st = process_bytes(head_buf.data() + body_offset, head_buf.size() - body_offset);
    if (!st) return st;
  }
  head_buf.clear();
  head_buf.shrink_to_fit();

  // ---- 3. 边读边解 ----
  while (true) {
    if (chunked && chunk_decoder.Done()) break;
    if (has_length && length_left == 0) break;
    if (done) break;
    std::size_t got = 0;
    // 空闲超时点：相邻两个分片之间超过 idle_timeout_ms 没有字节就报 TIMEOUT
    // （原版 dsh-llm-pi-ai/src/adapter.ts:441-442 + :504-506）。
    st = watchdog.ReadSome(buf.data(), buf.size(), &got);
    if (!st) return ClassifyReadError("响应体", st);
    if (got == 0) break;  // 对端关闭
    st = process_bytes(buf.data(), got);
    if (!st) return st;
  }

  if (head.status < 200 || head.status >= 300) {
    return HttpErrorStatus(head, error_body);
  }

  if (!want_stream) {
    if (chunked && !chunk_decoder.saw_terminal_chunk()) {
      return TransportReadError("响应体", "chunked 传输在终止块前中断");
    }
    st = on_event(raw_body);
    if (!st) return st;
    if (result != nullptr) result->stopped = true;
    return Status();
  }

  // 流式：处理最后一行可能没有换行的情况。
  if (!done) {
    st = sse.Finish();
    if (!st) return st;
  }
  if (result != nullptr) {
    result->stopped = done;
    result->raw_probe = std::move(raw_probe);
  }
  // 审查 #11 ①：流已到这条「正常收尾」出口（[DONE] / 长度读完 / 对端关闭都
  // 汇聚到这里），把收尾信号交给调用方补交一次工具调用。错误路径（上面的
  // return）不走这里 —— 失败不交付半成品，与原行为一致。
  if (on_stream_end != nullptr && result != nullptr) {
    st = on_stream_end(*result);
    if (!st) return st;
  }
  return Status();
}

}  // namespace

void StreamToolAccumulator::Absorb(const Json& tool_calls) {
  if (!tool_calls.is_array()) return;
  for (const auto& tc : tool_calls.array()) {
    if (!tc.is_object()) continue;
    const std::int64_t idx = tc.get_int64("index", 0);
    auto& slot = acc_[idx];
    const std::string id = StrMember(tc, "id");
    if (!id.empty()) slot.id = id;
    const Json* fn = tc.find("function");
    if (fn == nullptr || !fn->is_object()) continue;
    const std::string nm = StrMember(*fn, "name");
    if (!nm.empty()) {
      // 名字拼接规则见头文件注释：首片赋值 / 完全相同忽略 / 前缀补全替换
      // / 已是重复片段忽略 / 其余拼接。**绝不能**直接覆盖——那会把被拆成
      // 两片的名字截掉前半截。
      const std::size_t hl = slot.name.size();
      if (hl == 0) {
        slot.name = nm;
      } else if (nm.size() >= hl && nm.compare(0, hl, slot.name) == 0) {
        // `nm` 以已存名为前缀：更完整的名字（增量补全的常见形态），替换。
        if (nm != slot.name) slot.name = nm;
      } else if (slot.name.size() >= nm.size() &&
                 slot.name.compare(0, nm.size(), nm) == 0) {
        // `nm` 是已存名的前缀：重复片段，保留更长的那个（什么都不做）。
      } else {
        slot.name += nm;
      }
    }
    if (const Json* args = fn->find("arguments");
        args != nullptr && args->is_string()) {
      slot.arguments += args->as_string();
    }
  }
}

/// @inheritdoc
bool StreamToolAccumulator::FlushInto(LlmDelta* delta) {
  if (acc_.empty() || delta == nullptr) return false;
  // 按 index 升序交付（std::map 天然有序，与「同一次 assistant 消息里工具
  // 调用按 index 排列」的语义一致）。
  for (auto& kv : acc_) delta->tool_calls.push_back(kv.second);
  acc_.clear();
  return true;
}

const char* LlmFinishReasonName(LlmFinishReason reason) {
  switch (reason) {
    case LlmFinishReason::kStop:
      return "stop";
    case LlmFinishReason::kMaxTokens:
      return "max-tokens";
    case LlmFinishReason::kToolCalls:
      return "tool-calls";
    case LlmFinishReason::kUnknown:
    default:
      return "unknown";
  }
}

LlmUsage ParseUsage(const Json& usage) {
  LlmUsage out;
  if (!usage.is_object()) return out;
  out.prompt_tokens = usage.get_int64("prompt_tokens");
  out.completion_tokens = usage.get_int64("completion_tokens");
  out.total_tokens = usage.get_int64("total_tokens");
  if (const Json* details = usage.find("prompt_tokens_details");
      details != nullptr && details->is_object()) {
    if (const Json* cached = details->find("cached_tokens");
        cached != nullptr && cached->is_number()) {
      out.has_cached_tokens = true;
      out.cached_tokens = cached->as_int64();
    }
  }
  // DeepSeek 把缓存命中放在顶层 prompt_cache_hit_tokens，作为兜底。
  if (!out.has_cached_tokens) {
    if (const Json* cached = usage.find("prompt_cache_hit_tokens");
        cached != nullptr && cached->is_number()) {
      out.has_cached_tokens = true;
      out.cached_tokens = cached->as_int64();
    }
  }
  return out;
}

Status OpenAiClient::Stream(const LlmRequest& req, DeltaCallback on_delta,
                            UsageCallback on_usage) {
  if (!on_delta) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm: on_delta 回调为空");
  }
  if (req.model.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm: model 为空");
  }

  UrlParts url;
  Status st = ParseBaseUrl(req.base_url, &url);
  if (!st) return st;

  // base_url 的 path 以 /v1 结尾（任意前缀）时不再重复拼 /v1（见 EndpointPathFor）。
  const std::string path = llm_headers::EndpointPathFor(url.path, "/chat/completions");

  bool saw_finish = false;  // 见过 finish_reason（少数网关不发 [DONE]）

  // 工具调用累积器（审查 #11）：index -> 完整调用（流式分片拼完才交给上层）。
  StreamToolAccumulator tool_acc;

  // 非 JSON `data:` 行的计数，仅用于错误信息里说明「跳过了几条」。
  std::size_t skipped_non_json = 0;

  // 把累积好的工具调用交付一次。**幂等**：没有累积内容时什么都不发。
  //
  // 审查 #11 ①：原实现只在 finish_reason 分支里交付，于是 [DONE] 但不带
  // finish_reason、或 finish_reason 非字符串时，拼好的调用永远不交付。现在
  // 三条出口（finish_reason / [DONE] / 循环退出）都调它一次，多调不会重复。
  auto flush_tool_calls = [&]() -> Status {
    LlmDelta d;
    if (!tool_acc.FlushInto(&d)) return Status();
    return on_delta(d);
  };

  auto handle_event = [&](std::string_view payload) -> Status {
    if (payload.empty()) return Status();
    Json chunk;
    Status pst = Json::Parse(payload, &chunk);
    if (!pst) {
      // 审查 #11 ④：非 JSON 的 `data:` 行（心跳、注释性文本、网关调试输出）
      // 原实现当致命解析错误终止整条流。只有**明确的 JSON 解析失败**才宽容：
      // 记一笔并跳过；其余（传输 / 看门狗）错误仍各自上报。
      ++skipped_non_json;
      return Status();
    }
    if (!chunk.is_object()) return Status();
    pst = ErrorFromJson(chunk);
    if (!pst) return pst;

    if (const Json* usage = chunk.find("usage");
        usage != nullptr && usage->is_object() && on_usage) {
      pst = on_usage(*usage);
      if (!pst) return pst;
    }

    const Json* choices = chunk.find("choices");
    if (choices == nullptr || !choices->is_array() || choices->array().empty()) {
      return Status();
    }
    // 只认 choices[0]（原版同口径：`choices[0]` 的第一条）。
    const Json* first = choices->at(0);
    if (first == nullptr || !first->is_object()) return Status();

    // ---- 1. 先处理 delta（含正文 / 思考 / 工具调用分片） ----
    //
    // 审查 #11 ③：原实现先判 finish_reason 并在那里 return，于是同一个
    // chunk 里「finish_reason + 最后一段正文/工具调用」时 delta 被整个丢掉
    // （网关把收尾与最后一片合并在一个 chunk 很常见）。现在唯一会提前 return
    // 的是「delta 本身不存在」，两者互不短路。
    const Json* delta = first->find("delta");
    const bool has_delta = delta != nullptr && delta->is_object();
    if (has_delta) {
      // 工具调用：流式分片交给累积器（拼接规则见 StreamToolAccumulator）。
      if (const Json* tcs = delta->find("tool_calls")) {
        tool_acc.Absorb(*tcs);
      }

      // 正文优先；思考字段两种写法都要认（DeepSeek 系用 reasoning_content，
      // 部分兼容网关用 reasoning）。思考绝不能当正文追加。
      const std::string content = StrMember(*delta, "content");
      if (!content.empty()) {
        LlmDelta d;
        d.is_reasoning = false;
        d.text = content;
        pst = on_delta(d);
        if (!pst) return pst;
      }
      // 本地网关实测（1.9.30）：19/19 个 reasoning chunk 把**同一段文字**同时写在
      // `delta.reasoning_content` 与 `delta.reasoning` 两个字段里。旧代码逐个 key
      // 都发一次 delta，界面就会把思考内容追加两遍（"TheThe useruser"）。
      //
      // 语义按原版（pi-ai 的 openai-completions 适配）：**reasoning_content 优先**；
      // 只有它为空时才回落到 reasoning。两字段同时出现时只发一片（它们指同一条思考）。
      std::string reasoning;
      if (llm_headers::PickReasoningDelta(*delta, &reasoning)) {
        LlmDelta d;
        d.is_reasoning = true;
        d.text = std::move(reasoning);
        pst = on_delta(d);
        if (!pst) return pst;
      }
    }

    // ---- 2. 再处理 finish_reason（可能与本 chunk 的 delta 同时出现） ----
    const Json* fr = first->find("finish_reason");
    if (fr == nullptr || fr->is_null()) return Status();
    saw_finish = true;
    // 原版只认字符串形式的 finish_reason（openai-completions.js:374 `if
    // (choice.finish_reason)`）；不是字符串就当没收到，保持原行为。
    //
    // 审查 #11 ①：这里**不再**提前 return —— 累积的工具调用仍由下面的
    // flush 交出，不会因为 finish_reason 形状异常而整轮丢失。
    if (!fr->is_string()) return Status();
    const std::string raw_finish = fr->as_string();
    // 终止原因优先：原版对 content_filter / network_error / 未知取值直接当
    // 错误终止（mapStopReason 的 default 分支），不会把它们当成一次成功完成。
    // 所以先报错，且**在交付工具调用之前**报错（保持「失败不交付半成品」）。
    LlmFinishReason finish = LlmFinishReason::kUnknown;
    pst = OpenAiFinishReasonOrError(raw_finish, &finish);
    if (!pst) return pst;

    // ---- 3. 交付累积好的工具调用，再发终止帧 ----
    // 审查 #11 ①：交付与 finish_reason 解耦（flush_tool_calls 在 [DONE] 与
    // 循环退出处也会调用一次，幂等不重复）。
    pst = flush_tool_calls();
    if (!pst) return pst;
    // 终止帧：在内容片段之后把「为何停下」交给上层。它不带内容，
    // 只有 finish_reason；接线层不读它也不会影响已发内容（向后兼容）。
    LlmDelta terminal;
    terminal.finish_reason = finish;
    return on_delta(terminal);
  };

  ExchangeOptions opts;
  opts.path = path;
  opts.body = BuildRequestBody(req);
  opts.want_stream = req.stream;

  ExchangeResult result;
  st = ExchangeJson(
      req, opts,
      [&](std::string_view payload) -> Status {
        if (!req.stream) return HandleFullResponse(std::string(payload), on_delta, on_usage);
        return handle_event(payload);
      },
      &result,
      // 审查 #11 ①③④：传输层结束后再补一次交付。走到这里说明流确实收尾了
      // （[DONE] / 长度读完 / 对端关闭），此时 tool_acc 里若还留着调用，就说明
      // 网关没发 finish_reason —— 不补就永久丢。flush 幂等，正常路径下这里是空操作。
      [&](const ExchangeResult&) -> Status { return flush_tool_calls(); });
  if (!st) return st;

  if (!req.stream) return Status();
  // 审查 #11 ①：循环退出的出口也交付一次。走到这里说明流已经走完（对端关闭 /
  // [DONE] / 长度读完），如果网关既没发 finish_reason 也没发 [DONE]，前面两条
  // 出口都没触发 —— 这时若不 flush，已拼好的工具调用就永久丢失。幂等。
  st = flush_tool_calls();
  if (!st) return st;

  // 流式：SSE 尾部没有换行的最后一行已由 ExchangeJson 消化；
  // 这里只剩「流是不是正常收尾」的判定。
  //
  // 非 JSON 的 data 行只跳过不致命（审查 #11 ④）；把它们记进错误信息，
  // 免得「跳过了一堆垃圾、最后一个字都没有」看起来像正常空回复。
  if (!result.stopped && !saw_finish) {
    std::string detail = "已收 " + std::to_string(result.raw_probe.size()) +
                         " 字节，开头: " + Truncate(result.raw_probe, 200);
    if (skipped_non_json > 0) {
      detail += "；另跳过 " + std::to_string(skipped_non_json) +
                " 条非 JSON 的 data 行";
    }
    return Status::Error(ErrorCode::kTransport,
                         "llm: 流在 [DONE] 前被关闭（可能是网关/网络中断，可重试）; " +
                             detail);
  }
  return Status();
}

// ---- OpenAI Responses API ----
//
// 说明（重要）：本节按公开的 Responses 规范书写，但本仓库**没有可用的
// Responses 端点**做过端到端对拍，因此下面每处字段都标了把握程度：
//   [确证] 来自公开规范、与 chat/completions 语义一致的字段
//   [推测] 规范里存在但我没有实测过的字段/事件
// 禁止凭感觉发明字段名：不确定的地方宁可退回 input/content 这套最小形状。

namespace {

/// Responses 的 input 里，assistant 的工具调用与工具结果不是 message 的
/// content 块，而是**平级的独立 item**：
///   {type:"function_call", call_id, name, arguments}
///   {type:"function_call_output", call_id, output}
/// 这一点属于 [推测]：规范里 function_call / function_call_output 作为
/// input item 是存在的，但我没有实测过服务端对它们的校验细节。
std::string BuildResponsesBody(const LlmRequest& req) {
  std::string instructions;
  JsonArray input;
  input.reserve(req.messages.size());

  for (const auto& m : req.messages) {
    if (m.role == "system") {
      // [确证] Responses 把系统提示放在顶层 instructions，不进 input。
      if (!instructions.empty()) instructions += "\n\n";
      instructions += m.content;
      continue;
    }
    if (m.role == "tool") {
      // [推测] 工具结果以 function_call_output item 回传。
      JsonObject item;
      item.emplace_back("type", Json(std::string("function_call_output")));
      item.emplace_back("call_id", Json(m.tool_call_id));
      item.emplace_back("output", Json(m.content));
      input.emplace_back(Json(std::move(item)));
      continue;
    }
    // [确证] user / assistant 的正文直接放进 message item 的 content 字符串。
    if (!m.content.empty() || m.tool_calls.empty()) {
      JsonObject item;
      item.emplace_back("role", Json(m.role));
      item.emplace_back("content", Json(m.content));
      input.emplace_back(Json(std::move(item)));
    }
    // assistant 发起过的工具调用要作为独立 item 重新喂回去，否则下一轮
    // 服务端会认为 function_call_output 找不到对应的调用。
    for (const auto& tc : m.tool_calls) {
      JsonObject call;
      call.emplace_back("type", Json(std::string("function_call")));
      call.emplace_back("call_id", Json(tc.id));
      call.emplace_back("name", Json(tc.name));
      call.emplace_back("arguments", Json(tc.arguments));
      input.emplace_back(Json(std::move(call)));
    }
  }

  JsonObject root;
  root.emplace_back("model", Json(req.model));
  // [确证] Responses 用 input 而不是 messages。
  root.emplace_back("input", Json(std::move(input)));
  root.emplace_back("stream", Json(req.stream));
  if (!instructions.empty()) root.emplace_back("instructions", Json(std::move(instructions)));
  // [确证] 上限字段名是 max_output_tokens（不是 max_tokens）。
  if (req.max_tokens > 0) {
    root.emplace_back("max_output_tokens", Json(static_cast<std::int64_t>(req.max_tokens)));
  }
  // 思考等级：[推测] Responses 的形状是顶层 reasoning:{effort}，不是
  // reasoning_effort —— 与 chat/completions 不同，别照抄那一份。
  // 本条分支整体未对真实端点验证（见头文件注释），none 时不发。
  // 同理只排除 none，其余合法档（含 minimal/xhigh/max）都发。
  if (req.reasoning_effort != "none" && IsValidReasoningEffort(req.reasoning_effort)) {
    JsonObject reasoning;
    reasoning.emplace_back("effort", Json(req.reasoning_effort));
    root.emplace_back("reasoning", Json(std::move(reasoning)));
  }
  // [确证] tools 是扁平形状：{type:"function", name, description, parameters}，
  // 没有 chat/completions 那层嵌套的 function 对象。
  if (!req.tools.empty()) {
    JsonArray tools;
    tools.reserve(req.tools.size());
    for (const auto& t : req.tools) {
      JsonObject entry;
      entry.emplace_back("type", Json(std::string("function")));
      entry.emplace_back("name", Json(t.name));
      entry.emplace_back("description", Json(t.description));
      entry.emplace_back("parameters", t.parameters);
      tools.emplace_back(Json(std::move(entry)));
    }
    root.emplace_back("tools", Json(std::move(tools)));
  }
  return Json(std::move(root)).dump();
}

/// Responses 的 usage 是 {input_tokens, output_tokens, total_tokens,
/// input_tokens_details:{cached_tokens}}；上层按 OpenAI 口径读，这里归一化。
/// [确证] 字段名；[推测] details 的嵌套层数（按规范就是一层）。
Json NormalizeResponsesUsage(const Json& usage) {
  JsonObject out;
  out.emplace_back("prompt_tokens", Json(usage.get_int64("input_tokens")));
  out.emplace_back("completion_tokens", Json(usage.get_int64("output_tokens")));
  std::int64_t total = usage.get_int64("total_tokens");
  if (total == 0) {
    total = usage.get_int64("input_tokens") + usage.get_int64("output_tokens");
  }
  out.emplace_back("total_tokens", Json(total));
  if (const Json* details = usage.find("input_tokens_details");
      details != nullptr && details->is_object()) {
    if (const Json* cached = details->find("cached_tokens");
        cached != nullptr && cached->is_number()) {
      JsonObject det;
      det.emplace_back("cached_tokens", Json(cached->as_int64()));
      out.emplace_back("prompt_tokens_details", Json(std::move(det)));
    }
  }
  return Json(std::move(out));
}

/// 一次 Responses 流里累积的工具调用（参数是分片到的，要拼完整才算数）。
struct ResponsesCallAcc {
  std::string id;      ///< call_id（优先）
  std::string name;
  std::string arguments;
  bool emitted = false;
};

/// 非流式响应的 output 数组：正文在 message 的 content[].output_text，
/// 工具调用是独立的 function_call item。
Status ConsumeResponsesFull(const Json& root,
                            const OpenAiClient::DeltaCallback& on_delta,
                            const OpenAiClient::UsageCallback& on_usage) {
  const Json* output = root.find("output");
  if (output == nullptr || !output->is_array()) {
    return Status::Error(ErrorCode::kParse, "llm(responses): 响应缺少 output");
  }
  LlmDelta calls;
  for (const Json& item : output->array()) {
    const std::string type = item.get_string("type");
    if (type == "message") {
      const Json* content = item.find("content");
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& block : content->array()) {
        // [确证] 正文块类型是 output_text；个别网关可能省掉 type 只给 text。
        const std::string bt = block.get_string("type");
        if (!bt.empty() && bt != "output_text" && bt != "text") continue;
        const std::string text = block.get_string("text");
        if (text.empty()) continue;
        LlmDelta d;
        d.text = text;
        Status st = on_delta(d);
        if (!st) return st;
      }
    } else if (type == "function_call") {
      LlmToolCall tc;
      tc.id = item.get_string("call_id");
      if (tc.id.empty()) tc.id = item.get_string("id");
      tc.name = item.get_string("name");
      tc.arguments = item.get_string("arguments");
      if (!tc.name.empty()) calls.tool_calls.push_back(std::move(tc));
    }
    // [推测] reasoning item（type=="reasoning"）的正文形态未实测，先跳过：
    // 把思考当正文拼进去比丢一段思考更糟。
  }
  if (!calls.tool_calls.empty()) {
    Status st = on_delta(calls);
    if (!st) return st;
  }
  // 非流式的终止原因在顶层 status + incomplete_details，
  // 与流式的 response.completed/incomplete 同一份口径
  // （openai-responses-shared.js:475-483 对两条路径共用 mapStopReason）。
  if (const Json* status = root.find("status"); status != nullptr && status->is_string()) {
    const std::string value = status->as_string();
    LlmFinishReason finish = LlmFinishReason::kStop;
    if (value == "incomplete") {
      std::string incomplete_reason;
      if (const Json* details = root.find("incomplete_details");
          details != nullptr && details->is_object()) {
        incomplete_reason = StrMember(*details, "reason");
      }
      if (incomplete_reason == "max_output_tokens") {
        finish = LlmFinishReason::kMaxTokens;
      } else {
        return Status::Error(
            ErrorCode::kLlmPiAiError,
            incomplete_reason.empty()
                ? std::string("llm(responses): Response incomplete without a provider reason")
                : ("llm(responses): Response incomplete: " + incomplete_reason));
      }
    } else if (value == "failed" || value == "cancelled") {
      // 原版 :703-705 把这两种归成 error 终态（无额外文本）。
      return Status::Error(ErrorCode::kLlmPiAiError,
                           "llm(responses): response status " + value);
    }
    LlmDelta terminal;
    terminal.finish_reason = finish;
    const Status st = on_delta(terminal);
    if (!st) return st;
  }
  if (const Json* usage = root.find("usage");
      usage != nullptr && usage->is_object() && on_usage) {
    return on_usage(NormalizeResponsesUsage(*usage));
  }
  return Status();
}

}  // namespace

Status OpenAiClient::StreamResponses(const LlmRequest& req, DeltaCallback on_delta,
                                     UsageCallback on_usage) {
  if (!on_delta) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm(responses): on_delta 回调为空");
  }
  if (req.model.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "llm(responses): model 为空");
  }

  UrlParts url;
  Status st = ParseBaseUrl(req.base_url, &url);
  if (!st) return st;

  // 同 chat/completions：/v1 结尾（任意前缀）不再重复追加。
  const std::string path = llm_headers::EndpointPathFor(url.path, "/responses");

  ExchangeOptions opts;
  opts.path = path;
  opts.body = BuildResponsesBody(req);
  opts.want_stream = req.stream;

  // 流里的工具调用累积：item_id -> 完整调用。Responses 的 function_call
  // 参数是分片到达的，必须在 output_item.done / response.completed 时才完整。
  std::map<std::string, ResponsesCallAcc> call_acc;
  // 见到 response.completed / response.incomplete 才算流正常收尾；否则可能是
  // 网关/网络中途断开，此时工具调用的 arguments 只拼了一半，不能交出去。
  bool saw_completed = false;

  auto emit_calls = [&]() -> Status {
    LlmDelta d;
    for (auto& kv : call_acc) {
      if (kv.second.emitted) continue;
      if (kv.second.name.empty()) continue;
      kv.second.emitted = true;
      LlmToolCall tc;
      tc.id = kv.second.id;
      tc.name = kv.second.name;
      tc.arguments = kv.second.arguments;
      d.tool_calls.push_back(std::move(tc));
    }
    if (d.tool_calls.empty()) return Status();
    return on_delta(d);
  };

  auto handle_event = [&](std::string_view payload) -> Status {
    Json event;
    Status pst = Json::Parse(payload, &event);
    if (!pst) {
      return Status::Error(ErrorCode::kParse,
                           "llm(responses): SSE data 不是合法 JSON: " + pst.message());
    }
    if (!event.is_object()) return Status();
    const std::string type = event.get_string("type");
    // [确证] 流中出错用 {"type":"error", ...}；另外兼容带 error 对象的形状。
    if (type == "error") {
      const Json* err = event.find("error");
      std::string message = err != nullptr ? StrMember(*err, "message") : std::string();
      if (message.empty()) message = payload;
      // 分类走与 chat/completions 完全相同的 ErrorFromJson（原版两协议共用一条
      // 分类链，见 dsh-llm-deepseek/src/transport.ts:29-36）；这里把 error 对象
      // 包成同一形状再交给它，避免 Responses 分支自成一套（审计 H5 指出的漂移）。
      Json envelope(JsonObject{});
      if (err != nullptr) {
        envelope["error"] = *err;
      } else {
        envelope["error"] = Json(message);
      }
      const Status classified = ErrorFromJson(envelope);
      if (!classified.ok()) {
        return Status::Error(classified.code(), "llm(responses): " + classified.message(),
                             std::string(payload));
      }
      return Status::Error(ErrorCode::kLlmServer, "llm(responses): " + message,
                           std::string(payload));
    }
    if (const Status e = ErrorFromJson(event); !e.ok()) return e;

    if (type == "response.output_text.delta") {
      // [确证] 增量正文在 delta 字段（字符串）。
      const std::string text = event.get_string("delta");
      if (!text.empty()) {
        LlmDelta d;
        d.text = text;
        return on_delta(d);
      }
      return Status();
    }
    if (type == "response.output_text.done") {
      // [确证] 文本结束标记，整段全文在 text 里。上层已按增量累积，这里不再
      // 重发全文——重发会让正文重复一遍。
      return Status();
    }
    if (type == "response.reasoning_summary_text.delta" ||
        type == "response.reasoning_text.delta") {
      // [推测] 思考增量的两种事件名；未实测，只做宽松识别，字段与正文同为 delta。
      const std::string text = event.get_string("delta");
      if (text.empty()) return Status();
      LlmDelta d;
      d.is_reasoning = true;
      d.text = text;
      return on_delta(d);
    }
    if (type == "response.output_item.added") {
      // [确证] item.type=="function_call" 表示工具调用开始；此时 arguments
      // 通常是空串，真正的参数靠后面的 delta 事件分片补齐。
      const Json* item = event.find("item");
      if (item == nullptr || !item->is_object()) return Status();
      if (item->get_string("type") != "function_call") return Status();
      std::string key = item->get_string("id");
      if (key.empty()) key = item->get_string("call_id");
      if (key.empty()) return Status();
      auto& slot = call_acc[key];
      slot.id = item->get_string("call_id");
      if (slot.id.empty()) slot.id = key;
      slot.name = item->get_string("name");
      const std::string args = item->get_string("arguments");
      if (!args.empty()) slot.arguments = args;
      return Status();
    }
    if (type == "response.function_call_arguments.delta") {
      // [推测] 参数分片事件；按 item_id 归到对应调用上。
      const std::string key = event.get_string("item_id");
      const std::string text = event.get_string("delta");
      if (key.empty() || text.empty()) return Status();
      call_acc[key].arguments += text;
      return Status();
    }
    if (type == "response.function_call_arguments.done") {
      // [推测] 参数收尾事件；优先用完整 arguments 覆盖拼出来的值。
      const std::string key = event.get_string("item_id");
      const std::string args = event.get_string("arguments");
      if (!key.empty() && !args.empty()) call_acc[key].arguments = args;
      return Status();
    }
    if (type == "response.output_item.done") {
      const Json* item = event.find("item");
      if (item == nullptr || !item->is_object()) return Status();
      if (item->get_string("type") != "function_call") return Status();
      std::string key = item->get_string("id");
      if (key.empty()) key = item->get_string("call_id");
      auto& slot = call_acc[key];
      if (slot.id.empty()) slot.id = item->get_string("call_id");
      if (slot.name.empty()) slot.name = item->get_string("name");
      const std::string args = item->get_string("arguments");
      if (!args.empty()) slot.arguments = args;
      return Status();
    }
    if (type == "response.completed" || type == "response.incomplete") {
      // [确证] 收尾事件：它们都是「流正常结束」，但 incomplete 意味着被
      // max_output_tokens 截断 —— 原版 mapStopReason（openai-responses-shared.js:687-714）
      // 对 `response.incomplete` + `incomplete_details.reason=="max_output_tokens"` 返回
      // stopReason "length"，由 dsh-llm-pi-ai/src/stream.ts:117 翻成 max-tokens；
      // 其余 incomplete 原因（:697-702）与 failed/cancelled（:703-705）都是 error 终态。
      saw_completed = true;
      LlmFinishReason finish = LlmFinishReason::kStop;
      if (type == "response.incomplete") {
        // [确证] incomplete 的原因在 response.incomplete_details.reason。
        std::string incomplete_reason;
        if (const Json* resp = event.find("response");
            resp != nullptr && resp->is_object()) {
          if (const Json* details = resp->find("incomplete_details");
              details != nullptr && details->is_object()) {
            incomplete_reason = StrMember(*details, "reason");
          }
        }
        if (incomplete_reason == "max_output_tokens") {
          finish = LlmFinishReason::kMaxTokens;
        } else {
          // 原版逐字："Response incomplete: <reason>"；无 reason 时是
          // "Response incomplete without a provider reason"（:697-702）。
          return Status::Error(
              ErrorCode::kLlmPiAiError,
              incomplete_reason.empty()
                  ? std::string("llm(responses): Response incomplete without a provider reason")
                  : ("llm(responses): Response incomplete: " + incomplete_reason));
        }
      }
      if (const Json* resp = event.find("response");
          resp != nullptr && resp->is_object()) {
        if (const Json* usage = resp->find("usage");
            usage != nullptr && usage->is_object() && on_usage) {
          pst = on_usage(NormalizeResponsesUsage(*usage));
          if (!pst) return pst;
        }
      }
      pst = emit_calls();
      if (!pst) return pst;
      // 终止帧：工具调用之后再给「为何停下」。
      LlmDelta terminal;
      terminal.finish_reason = finish;
      return on_delta(terminal);
    }
    // 其余事件（response.created / in_progress / content_part.* 等）与文本无关。
    return Status();
  };

  ExchangeResult result;
  st = ExchangeJson(req, opts, [&](std::string_view payload) -> Status {
    if (!req.stream) {
      Json root;
      Status pst = Json::Parse(payload, &root);
      if (!pst) {
        return Status::Error(ErrorCode::kParse,
                             "llm(responses): 响应不是 JSON: " + pst.message());
      }
      if (root.is_object()) {
        if (const Status e = ErrorFromJson(root); !e.ok()) return e;
      }
      return ConsumeResponsesFull(root, on_delta, on_usage);
    }
    return handle_event(payload);
  }, &result);
  if (!st) return st;

  if (req.stream) {
    if (!saw_completed && !result.stopped) {
      return Status::Error(
          ErrorCode::kTransport,
          "llm(responses): 流在 response.completed 之前被关闭（可能是网关/网络中断，可重试）; 已收 " +
              std::to_string(result.raw_probe.size()) + " 字节，开头: " +
              Truncate(result.raw_probe, 200));
    }
    // 收尾：补发尚未交出去的工具调用（正常情况下 completed 已发过，这里是兜底）。
    st = emit_calls();
    if (!st) return st;
  }
  return Status();
}

}  // namespace dsh

namespace dsh {

// ---- 测试入口（声明在 openai.h 末尾；分类逻辑仍只有本文件那一份）----
Status ClassifyHttpErrorForTest(int status, std::string_view body) {
  ResponseHead head;
  head.status = status;
  return HttpErrorStatus(head, std::string(body));
}

Status ClassifyStreamErrorForTest(const Json& error_value) {
  Json root(JsonObject{});
  root["error"] = error_value;
  return ErrorFromJson(root);
}

// 1.9.38 修复：删掉旧版本留下的固定路径 dump（引擎启动时调用一次）。
// 删不掉（权限/不存在）就忽略：只影响磁盘占用，不影响功能。
void llm_headers::RemoveLegacyLlmDump() { std::remove(LlmDumpLegacyPath()); }

}  // namespace dsh
