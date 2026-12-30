// SPDX-License-Identifier: Apache-2.0
// src/session/session_search_index.cc —— 会话全文搜索纯函数层（见头文件注释）。
#include "dsh/session/session_search_index.h"

#include <algorithm>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace dsh {
namespace {

bool IsAsciiSpace(char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

std::string TrimAscii(std::string_view text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && IsAsciiSpace(text[begin])) ++begin;
  while (end > begin && IsAsciiSpace(text[end - 1])) --end;
  return std::string(text.substr(begin, end - begin));
}

/// 原版 cleanText（text.ts:156-158）：NUL → 空格，连续空白折成一个空格，去首尾。
/// 不做 NFC（没有 ICU 依赖；ASCII / 中文不受影响）。
std::string CleanSearchText(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  bool pending_space = false;
  for (char c : text) {
    if (c == '\0' || IsAsciiSpace(c)) {
      if (!out.empty()) pending_space = true;
      continue;
    }
    if (pending_space) {
      out.push_back(' ');
      pending_space = false;
    }
    out.push_back(c);
  }
  return out;
}

std::string LowerAscii(std::string_view text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

/// 取 content 里指定类型的 text 块（trim 后非空的），按原版 textBlocks 用 '\n' 连接。
std::string TextBlocksText(const Json& content, std::initializer_list<const char*> types) {
  if (!content.is_array()) return std::string();
  std::string joined;
  for (const Json& block : content.array()) {
    if (!block.is_object()) continue;
    const std::string type = block.get_string("type");
    bool wanted = false;
    for (const char* candidate : types) {
      if (type == candidate) {
        wanted = true;
        break;
      }
    }
    if (!wanted) continue;
    const std::string text = TrimAscii(block.get_string("text"));
    if (text.empty()) continue;
    if (!joined.empty()) joined.push_back('\n');
    joined += text;
  }
  return joined;
}

SessionSearchText MakeSearchText(const char* field, std::string raw, std::int64_t seq,
                                 std::int64_t time) {
  SessionSearchText out;
  out.field = field;
  out.text = CleanSearchText(raw);
  out.seq = seq;
  out.time = time;
  return out;
}

/// tool/call 事件与 assistant/message 的 tool-call 块同形：name 与 arguments 用 '\n' 连接。
std::string JoinToolCallText(const std::string& name, const std::string& arguments) {
  const std::string trimmed_name = TrimAscii(name);
  const std::string trimmed_args = TrimAscii(arguments);
  std::string raw;
  if (!trimmed_name.empty()) raw += trimmed_name;
  if (!trimmed_args.empty()) {
    if (!raw.empty()) raw.push_back('\n');
    raw += trimmed_args;
  }
  return raw;
}

struct CodePoint {
  std::size_t byte_begin = 0;
  std::size_t byte_end = 0;
  std::uint32_t value = 0;
  std::size_t utf16_units = 1;
};

std::vector<CodePoint> DecodeCodePoints(const std::string& text) {
  std::vector<CodePoint> out;
  std::size_t i = 0;
  while (i < text.size()) {
    const unsigned char lead = static_cast<unsigned char>(text[i]);
    std::size_t len = 1;
    std::uint32_t cp = lead;
    if ((lead & 0x80) == 0) {
      len = 1;
      cp = lead;
    } else if ((lead & 0xE0) == 0xC0) {
      len = 2;
      cp = lead & 0x1F;
    } else if ((lead & 0xF0) == 0xE0) {
      len = 3;
      cp = lead & 0x0F;
    } else if ((lead & 0xF8) == 0xF0) {
      len = 4;
      cp = lead & 0x07;
    } else {
      len = 1;
      cp = lead;
    }
    bool valid = (i + len <= text.size());
    if (valid) {
      for (std::size_t k = 1; k < len; ++k) {
        const unsigned char cc = static_cast<unsigned char>(text[i + k]);
        if ((cc & 0xC0) != 0x80) {
          valid = false;
          break;
        }
        cp = (cp << 6) | (cc & 0x3F);
      }
    }
    if (!valid) {
      len = 1;
      cp = lead;
    }
    CodePoint point;
    point.byte_begin = i;
    point.byte_end = i + len;
    point.value = cp;
    point.utf16_units = cp > 0xFFFF ? 2 : 1;
    out.push_back(point);
    i += len;
  }
  return out;
}

/// byte_pos 之前（byte_begin < byte_pos）的码点的 UTF-16 码元总数。
std::size_t Utf16OffsetForByte(const std::vector<CodePoint>& points,
                               const std::vector<std::size_t>& utf16_prefix, std::size_t byte_pos) {
  std::size_t lo = 0;
  std::size_t hi = points.size();
  while (lo < hi) {
    const std::size_t mid = lo + (hi - lo) / 2;
    if (points[mid].byte_begin < byte_pos) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return utf16_prefix[lo];
}

/// 排序 + 合并重叠/相接的区间（原版 mergeSpans：span.start <= previous.end 合并）。
std::vector<std::pair<std::size_t, std::size_t>> MergeSpans(
    std::vector<std::pair<std::size_t, std::size_t>> spans) {
  std::sort(spans.begin(), spans.end());
  std::vector<std::pair<std::size_t, std::size_t>> merged;
  for (const auto& span : spans) {
    if (span.first >= span.second) continue;
    if (!merged.empty() && span.first <= merged.back().second) {
      if (span.second > merged.back().second) merged.back().second = span.second;
    } else {
      merged.push_back(span);
    }
  }
  return merged;
}

}  // namespace

int SessionSearchFieldPriority(const std::string& field) {
  if (field == "title") return 0;
  if (field == "prompt") return 1;
  if (field == "response") return 2;
  if (field == "thinking") return 3;
  if (field == "tool-call") return 4;
  if (field == "tool-result") return 5;
  return 100;
}

SessionSearchQuery CompileSessionSearchQuery(const std::string& query) {
  SessionSearchQuery out;
  const std::string normalized = CleanSearchText(query);
  std::vector<std::string> raw_terms;
  std::size_t i = 0;
  while (i < normalized.size()) {
    while (i < normalized.size() && normalized[i] == ' ') ++i;
    if (i >= normalized.size()) break;
    if (normalized[i] == '"') {
      const std::size_t close = normalized.find('"', i + 1);
      if (close == std::string::npos) {
        raw_terms.push_back(normalized.substr(i + 1));
        i = normalized.size();
      } else {
        raw_terms.push_back(normalized.substr(i + 1, close - i - 1));
        i = close + 1;
      }
    } else {
      std::size_t j = i;
      while (j < normalized.size() && normalized[j] != ' ') ++j;
      raw_terms.push_back(normalized.substr(i, j - i));
      i = j;
    }
  }
  for (const std::string& raw : raw_terms) {
    const std::string term = LowerAscii(CleanSearchText(raw));
    if (term.empty()) continue;
    if (std::find(out.terms.begin(), out.terms.end(), term) != out.terms.end()) continue;
    out.terms.push_back(term);
  }
  return out;
}

std::vector<SessionSearchText> ExtractSessionSearchTexts(const std::string& type, const Json& data,
                                                         std::int64_t seq, std::int64_t time) {
  std::vector<SessionSearchText> out;
  if (!data.is_object()) return out;
  if (type == "session/title") {
    const Json* title = data.find("title");
    if (title == nullptr || !title->is_string()) return out;
    SessionSearchText text = MakeSearchText("title", title->as_string(), seq, time);
    if (!text.text.empty()) out.push_back(std::move(text));
    return out;
  }
  if (type == "user/message") {
    // 只收用户自己发的消息：harness 注入的上下文（reminder / runtime 等）不进 prompt。
    const Json* source = data.find("source");
    if (source == nullptr || !source->is_object() || source->get_string("kind") != "user") return out;
    const Json* content = data.find("content");
    if (content == nullptr) return out;
    SessionSearchText text =
        MakeSearchText("prompt", TextBlocksText(*content, {"text"}), seq, time);
    if (!text.text.empty()) out.push_back(std::move(text));
    return out;
  }
  if (type == "assistant/message") {
    const Json* message = data.find("message");
    const Json* content =
        (message != nullptr && message->is_object()) ? message->find("content") : nullptr;
    if (content == nullptr) return out;
    SessionSearchText response =
        MakeSearchText("response", TextBlocksText(*content, {"text"}), seq, time);
    if (!response.text.empty()) out.push_back(std::move(response));
    SessionSearchText thinking = MakeSearchText(
        "thinking", TextBlocksText(*content, {"reasoning", "thinking"}), seq, time);
    if (!thinking.text.empty()) out.push_back(std::move(thinking));
    return out;
  }
  if (type == "tool/call") {
    SessionSearchText text = MakeSearchText(
        "tool-call", JoinToolCallText(data.get_string("name"), data.get_string("arguments")),
        seq, time);
    if (!text.text.empty()) out.push_back(std::move(text));
    return out;
  }
  if (type == "tool/result") {
    std::string raw;
    const Json* message = data.find("message");
    const Json* content =
        (message != nullptr && message->is_object()) ? message->find("content") : nullptr;
    if (content != nullptr) raw = TextBlocksText(*content, {"text"});
    const Json* error = data.find("error");
    if (error != nullptr && error->is_object()) {
      for (const char* key : {"code", "reason", "name"}) {
        const Json* value = error->find(key);
        if (value == nullptr || !value->is_string()) continue;
        const std::string trimmed = TrimAscii(value->as_string());
        if (trimmed.empty()) continue;
        if (!raw.empty()) raw.push_back('\n');
        raw += trimmed;
      }
    }
    SessionSearchText text = MakeSearchText("tool-result", raw, seq, time);
    if (!text.text.empty()) out.push_back(std::move(text));
    return out;
  }
  return out;
}

std::vector<SessionSearchText> BuildSessionSearchTexts(const std::vector<Json>& events) {
  std::vector<SessionSearchText> out;
  std::set<std::string> called_ids;
  struct PendingToolCall {
    std::string call_id;
    SessionSearchText text;
  };
  std::vector<PendingToolCall> pending;
  for (const Json& event : events) {
    if (!event.is_object()) continue;
    const std::string type = event.get_string("type");
    const Json* data = event.find("data");
    if (data == nullptr || !data->is_object()) continue;
    const std::int64_t seq = event.get_int64("seq", 0);
    const std::int64_t time = event.get_int64("time", 0);
    if (type == "tool/call") {
      const std::string call_id = data->get_string("callId");
      if (!call_id.empty()) called_ids.insert(call_id);
      for (SessionSearchText& text : ExtractSessionSearchTexts(type, *data, seq, time)) {
        out.push_back(std::move(text));
      }
      continue;
    }
    if (type == "assistant/message") {
      for (SessionSearchText& text : ExtractSessionSearchTexts(type, *data, seq, time)) {
        out.push_back(std::move(text));
      }
      const Json* message = data->find("message");
      const Json* content =
          (message != nullptr && message->is_object()) ? message->find("content") : nullptr;
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& block : content->array()) {
        if (!block.is_object() || block.get_string("type") != "tool-call") continue;
        SessionSearchText text = MakeSearchText(
            "tool-call", JoinToolCallText(block.get_string("name"), block.get_string("arguments")),
            seq, time);
        if (text.text.empty()) continue;
        PendingToolCall pending_call;
        pending_call.call_id = block.get_string("id");
        pending_call.text = std::move(text);
        pending.push_back(std::move(pending_call));
      }
      continue;
    }
    for (SessionSearchText& text : ExtractSessionSearchTexts(type, *data, seq, time)) {
      out.push_back(std::move(text));
    }
  }
  for (PendingToolCall& pending_call : pending) {
    if (!pending_call.call_id.empty() && called_ids.count(pending_call.call_id) != 0) continue;
    out.push_back(std::move(pending_call.text));
  }
  return out;
}

bool MatchSessionSearchField(const std::string& text, const SessionSearchQuery& query,
                             std::size_t* hits, std::size_t* first_byte) {
  if (query.terms.empty() || text.empty()) return false;
  const std::string folded = LowerAscii(text);
  std::size_t total = 0;
  std::size_t earliest = std::string::npos;
  for (const std::string& term : query.terms) {
    if (term.empty()) continue;
    std::size_t at = folded.find(term, 0);
    if (at == std::string::npos) return false;
    while (at != std::string::npos) {
      ++total;
      if (earliest == std::string::npos || at < earliest) earliest = at;
      at = folded.find(term, at + term.size());
    }
  }
  if (total == 0 || earliest == std::string::npos) return false;
  if (hits != nullptr) *hits = total;
  if (first_byte != nullptr) *first_byte = earliest;
  return true;
}

SessionSearchExcerpt BuildSessionSearchExcerpt(const std::string& text, const SessionSearchQuery& query,
                                               std::size_t first_byte, std::size_t max_code_points) {
  SessionSearchExcerpt out;
  if (text.empty() || query.terms.empty()) return out;
  const std::vector<CodePoint> points = DecodeCodePoints(text);
  if (points.empty()) return out;
  std::vector<std::size_t> utf16_prefix(points.size() + 1, 0);
  for (std::size_t i = 0; i < points.size(); ++i) {
    utf16_prefix[i + 1] = utf16_prefix[i] + points[i].utf16_units;
  }

  // 所有 term 的全部不重叠出现（字节区间），合并重叠/相接（原版 mergeSpans）。
  const std::string folded = LowerAscii(text);
  std::vector<std::pair<std::size_t, std::size_t>> spans;
  for (const std::string& term : query.terms) {
    if (term.empty()) continue;
    std::size_t at = folded.find(term, 0);
    while (at != std::string::npos) {
      spans.emplace_back(at, at + term.size());
      at = folded.find(term, at + term.size());
    }
  }
  const std::vector<std::pair<std::size_t, std::size_t>> all = MergeSpans(std::move(spans));
  if (all.empty()) return out;

  // 把字节区间 [from, to) 内的命中映射成 snippet 内的 UTF-16 半开区间。
  auto highlights_in = [&](std::size_t from, std::size_t to, std::size_t prefix_units) {
    std::vector<std::pair<std::size_t, std::size_t>> highlights;
    const std::size_t base = Utf16OffsetForByte(points, utf16_prefix, from);
    for (const auto& span : all) {
      const std::size_t clipped_start = std::max(from, span.first);
      const std::size_t clipped_end = std::min(to, span.second);
      if (clipped_start >= clipped_end) continue;
      highlights.emplace_back(
          prefix_units + Utf16OffsetForByte(points, utf16_prefix, clipped_start) - base,
          prefix_units + Utf16OffsetForByte(points, utf16_prefix, clipped_end) - base);
    }
    return MergeSpans(std::move(highlights));
  };

  const std::size_t total = points.size();
  const std::size_t max_chars = max_code_points < 3 ? 3 : max_code_points;
  if (total <= max_chars) {
    out.snippet = text;
    out.highlights = highlights_in(0, text.size(), 0);
    return out;
  }

  // 命中点所在码点下标。
  std::size_t focus = 0;
  {
    std::size_t lo = 0;
    std::size_t hi = total;
    while (lo < hi) {
      const std::size_t mid = lo + (hi - lo) / 2;
      if (points[mid].byte_begin <= first_byte) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    focus = lo == 0 ? 0 : lo - 1;
  }

  // 原版 buildExcerpt：最多 maxChars 个代码点（省略号也计入），命中点前 1/4。
  auto fits = [&](std::size_t start, std::size_t end) {
    const std::size_t len = (end - start) + (start > 0 ? 1 : 0) + (end < total ? 1 : 0);
    return len <= max_chars;
  };
  std::size_t start_point = focus > max_chars / 4 ? focus - max_chars / 4 : 0;
  std::size_t end_point = std::min(total, start_point + max_chars);
  while (end_point > start_point + 1 && !fits(start_point, end_point)) --end_point;
  if (end_point == total) {
    start_point = total > max_chars ? total - max_chars : 0;
    while (start_point + 1 < total && !fits(start_point, total)) ++start_point;
  }
  const bool prefix_ellipsis = start_point > 0;
  const bool suffix_ellipsis = end_point < total;
  const std::size_t from = points[start_point].byte_begin;
  const std::size_t to = end_point < total ? points[end_point].byte_begin : text.size();
  std::string snippet;
  if (prefix_ellipsis) snippet += "\xE2\x80\xA6";  // '…' U+2026
  snippet += text.substr(from, to - from);
  if (suffix_ellipsis) snippet += "\xE2\x80\xA6";
  out.snippet = std::move(snippet);
  out.highlights = highlights_in(from, to, prefix_ellipsis ? 1 : 0);
  return out;
}

bool MatchSessionSearchSession(const std::vector<SessionSearchText>& texts,
                               const SessionSearchQuery& query, SessionSearchSessionMatch* out) {
  if (query.terms.empty()) return false;
  bool found = false;
  int best_priority = std::numeric_limits<int>::max();
  std::string best_field;
  std::string best_text;
  std::size_t best_first = 0;
  std::size_t total_hits = 0;
  for (const SessionSearchText& text : texts) {
    std::size_t hits = 0;
    std::size_t first = 0;
    if (!MatchSessionSearchField(text.text, query, &hits, &first)) continue;
    found = true;
    total_hits += hits;
    const int priority = SessionSearchFieldPriority(text.field);
    if (priority < best_priority) {
      best_priority = priority;
      best_field = text.field;
      best_text = text.text;
      best_first = first;
    }
  }
  if (!found) return false;
  SessionSearchExcerpt excerpt = BuildSessionSearchExcerpt(best_text, query, best_first);
  if (out != nullptr) {
    out->field = std::move(best_field);
    out->snippet = std::move(excerpt.snippet);
    out->highlights = std::move(excerpt.highlights);
    out->hits = total_hits;
  }
  return true;
}

bool SessionSearchArchivedChoiceValid(const std::string& choice) {
  return choice == "exclude" || choice == "include" || choice == "only";
}

bool SessionSearchSessionAllowed(const std::string& session_id, bool archived,
                                 const std::string& origin, const std::string& cwd,
                                 const SessionSearchFilter& filter) {
  if (filter.archived == "exclude" && archived) return false;
  if (filter.archived == "only" && !archived) return false;
  // origins: [null, 'rewind'] —— subagent / side 不是侧栏行（list.ts:149-150、:174）。
  if (origin == "subagent" || origin == "side") return false;
  if (filter.require_cwd && cwd.empty()) return false;
  for (const std::string& id : filter.seen) {
    if (id == session_id) return false;
  }
  return true;
}

std::size_t SessionSearchResolveLimit(bool expanded, const Json* limit_value) {
  std::size_t limit = expanded ? 100 : 20;
  if (limit_value != nullptr && limit_value->is_number()) {
    const std::int64_t requested = limit_value->as_int64(0);
    if (requested > 0) limit = static_cast<std::size_t>(requested);
  }
  if (limit > 100) limit = 100;
  if (limit < 1) limit = 1;
  return limit;
}

bool SessionSearchRankLess(const SessionSearchRankKey& a, const SessionSearchRankKey& b) {
  const int priority_a = SessionSearchFieldPriority(a.field);
  const int priority_b = SessionSearchFieldPriority(b.field);
  if (priority_a != priority_b) return priority_a < priority_b;
  if (a.hits != b.hits) return a.hits > b.hits;
  if (a.updated_at != b.updated_at) return a.updated_at > b.updated_at;
  return a.session_id < b.session_id;
}

void SortSessionSearchRankKeys(std::vector<SessionSearchRankKey>* keys) {
  if (keys == nullptr) return;
  std::sort(keys->begin(), keys->end(), SessionSearchRankLess);
}

}  // namespace dsh