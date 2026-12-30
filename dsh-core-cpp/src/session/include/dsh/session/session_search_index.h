// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/session_search_index.h —— 会话全文搜索的纯函数层。
//
// 对照上游 dsh-v0.4.0-rc.1：
//   * packages/session-search/session-search/src/types.ts:10-16（SessionSearchField）
//   * packages/session-search/session-search-sqlite/src/extract.ts:72-105（事件 → 字段文本）
//   * packages/session-search/session-search-sqlite/src/match.ts:280-326（buildExcerpt：片段 + 高亮）
//   * packages/session-search/session-search-sqlite/src/text.ts:156-158（cleanText）
//   * packages/session-search/session-search-sqlite/src/index.ts:185-191（字段权重）
//
// 与上游的取舍（本内核单进程、全量扫 durable 事件，没有 sqlite/FTS 倒排）：
//   * 匹配是 ASCII 大小写无关的子串比较（中文没有大小写）；不做 NFKC / Unicode 全量
//     case-fold（没有 ICU 依赖），也不做 CJK bigram 索引 —— 直接扫字段文本。
//   * 排序按字段优先级（title > prompt > response > thinking > tool-call > tool-result）
//     → 命中数降序 → updatedAt 降序（上游是权重 × matchScore 的连续打分）。
//   * 片段约 60 个代码点（与上游 buildExcerpt 的 maxChars 同量级）：命中点前 1/4、
//     截断处补 '…'；高亮为 snippet 内的 UTF-16 半开区间、升序不重叠。
//
// 这一层不碰 Engine / 文件 IO：只吃事件 JSON 与查询文本，方便 dsh_tests 直接单测。
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {

/// 字段优先级：数字越小越靠前；未知字段返回 100（排在所有已知字段之后）。
int SessionSearchFieldPriority(const std::string& field);

/// 一条从 durable 事件抽出来的可搜索文本（已做空白清理）。
struct SessionSearchText {
  std::string field;   ///< title | prompt | response | thinking | tool-call | tool-result
  std::string text;    ///< 清理后的正文
  std::int64_t seq = 0;
  std::int64_t time = 0;
};

/// 编译后的查询：去重后的 ASCII 小写 terms（空查询 → 空 terms）。
struct SessionSearchQuery {
  std::vector<std::string> terms;
  bool Empty() const { return terms.empty(); }
};

/// 按原版 compileQuery 的口径把查询拆成 terms：引号内是一个 term（可含空格，未闭合的
/// 引号延伸到结尾），其余按空白切分；去重、去空。
SessionSearchQuery CompileSessionSearchQuery(const std::string& query);

/// 从一条 durable 事件（type/data/seq/time）抽取可搜索文本（extract.ts:72-105）：
///   session/title → title；user/message（source.kind=user）→ prompt；
///   assistant/message → response（text 块）+ thinking（reasoning 块）+ tool-call 块；
///   tool/call → tool-call（name + arguments）；tool/result → tool-result（text 块 + error）。
std::vector<SessionSearchText> ExtractSessionSearchTexts(const std::string& type, const Json& data,
                                                         std::int64_t seq, std::int64_t time);

/// 从整个会话的 durable 事件构建可搜索文本。
///
/// assistant/message 的 tool-call 块与对应的 tool/call 事件是同一次调用的两份记录
/// （name + arguments 相同）：有 tool/call 事件（按 callId 配对）时只收 tool/call 那条
/// （extract.ts:87-91 只从 tool/call 取）；没有对应 tool/call 事件（如中断前只落了
/// assistant/message）才从块里补，避免命中数被同一调用翻倍。
std::vector<SessionSearchText> BuildSessionSearchTexts(const std::vector<Json>& events);

/// 字段文本是否命中全部 terms（AND）；hits = 各 term 不重叠出现次数之和；
/// first_byte = 所有 term 里最早的命中字节偏移。
bool MatchSessionSearchField(const std::string& text, const SessionSearchQuery& query,
                             std::size_t* hits, std::size_t* first_byte);

/// 片段 + 高亮（snippet 内的 UTF-16 半开区间，升序不重叠）。
struct SessionSearchExcerpt {
  std::string snippet;
  std::vector<std::pair<std::size_t, std::size_t>> highlights;
};

/// 在命中位置周围取至多 max_code_points 个代码点的片段（默认 60；截断处补 '…'，
/// 省略号也计入 max_code_points，与上游 buildExcerpt 的 fits 口径一致）。
/// 片段内所有 term 的出现都高亮（重叠/相接的合并）。
SessionSearchExcerpt BuildSessionSearchExcerpt(const std::string& text, const SessionSearchQuery& query,
                                               std::size_t first_byte, std::size_t max_code_points = 60);

/// 一个会话的匹配结果：最高优先级命中字段 + 该字段的片段/高亮 + 全会话命中数。
struct SessionSearchSessionMatch {
  std::string field;
  std::string snippet;
  std::vector<std::pair<std::size_t, std::size_t>> highlights;
  std::size_t hits = 0;
};

/// 对一个会话的所有可搜索文本做匹配；没有字段命中全部 terms 时返回 false。
/// 代表字段取优先级最高的命中字段（同优先级取事件顺序里的第一条）。
bool MatchSessionSearchSession(const std::vector<SessionSearchText>& texts,
                               const SessionSearchQuery& query,
                               SessionSearchSessionMatch* out);

/// 会话级过滤（rc.1 list.ts:158-178）：归档三态、origin、requireCwd、seen 翻页。
struct SessionSearchFilter {
  std::string archived = "exclude";  ///< exclude | include | only
  std::vector<std::string> seen;     ///< 上一页已返回的会话 id
  bool require_cwd = true;
};

/// archived 取值是否合法（exclude | include | only）。
bool SessionSearchArchivedChoiceValid(const std::string& choice);

/// 候选会话是否参与搜索：archived 三态、origin 只允许缺省 / rewind（排除 subagent、side）、
/// require_cwd 要求 cwd 非空、seen 排除上一页已返回的会话。
bool SessionSearchSessionAllowed(const std::string& session_id, bool archived,
                                 const std::string& origin, const std::string& cwd,
                                 const SessionSearchFilter& filter);

/// 本页上限：expanded=false → 20（SESSION_SEARCH_RESULT_LIMIT），expanded=true → 100
/// （searchExpandedLimit 默认）；显式 limit（正数）优先并夹在 [1, 100]（provider maxLimit）。
std::size_t SessionSearchResolveLimit(bool expanded, const Json* limit_value);

/// 排序键：字段优先级 → 命中数降序 → updatedAt 降序 → sessionId 升序。
struct SessionSearchRankKey {
  std::string session_id;
  std::string field;
  std::size_t hits = 0;
  std::int64_t updated_at = 0;
};

bool SessionSearchRankLess(const SessionSearchRankKey& a, const SessionSearchRankKey& b);
void SortSessionSearchRankKeys(std::vector<SessionSearchRankKey>* keys);

}  // namespace dsh