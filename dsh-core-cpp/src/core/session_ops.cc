// SPDX-License-Identifier: Apache-2.0
// src/core/session_ops.cc —— 会话级操作：重命名 / 归档 / 搜索 / 分支。
//
// 原版这几件事都不在 session-controller 里，而是分散在：
//   * `session/rename`        —— api/session-controller/src/index.ts:410
//   * `workspace/archiveSession` / `unarchiveSession` —— ui-workspace/src/client/index.ts:255-283
//   * `session/search`        —— api/session-controller/src/list.ts:202-210
//   * `session/fork`          —— ui-workspace 的 context-menu（fork(300)）
// 本实现把它们收在一处，语义按上面几处对齐。
//
// 为什么归档用「事件」而不是删文件：原版就是把归档记进会话日志，
// 删除只存在于工作区（`workspace/delete`）。这样归档可撤销，也不丢数据。
#include <algorithm>
#include <cctype>
#include <string>
#include <vector>

#include <chrono>

#include "dsh/core/engine.h"
#include "dsh/questions/question_answer.h"
#include "dsh/session/inbox.h"
#include "dsh/session/search_cache_writeback.h"
#include "dsh/session/session_search_index.h"
#include "dsh/session/title.h"

namespace dsh {
namespace {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

Engine* Eng(void* user) { return static_cast<Engine*>(user); }


}  // namespace

// ---- session/rename ----
// args: `{request:{sessionId, title}}`。原版双入口：行菜单与标题双击。
Status Engine::SessionRename(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  std::string title = args.get_string("title");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  // 0.4 接受口径（原版 session-title/src/index.ts 的 SessionTitleService.rename）：
  //   normalizeSessionTitle(title, maxTitleBytes=80) —— clean + 按 UTF-8 字节截断 + trimEnd；
  //   规范化后为空则拒绝（上游抛 SessionTitleInvalidError，wire 上是 title-invalid）。
  // 本内核没有单独的 title-invalid 错误码，沿用 kArgumentsInvalid（见汇报里的映射说明）。
  const std::string flat = dsh::NormalizeSessionTitle(title, dsh::kSessionTitleMaxBytes);
  if (flat.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "session title must contain visible characters");
  }

  {
    std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
    SessionEvent event;
    event.type = "session/title";
    event.seq = session->folder.cursor() + 1;
    event.time = NowMs();
    Json data(JsonObject{});
    data["title"] = Json(flat);
    data["source"] = Json(JsonObject{{"kind", Json(std::string("user"))}});
    event.data = std::move(data);
    e->AppendEvent(session, std::move(event));
  }
  e->FlushDeferredSends();

  Json out(JsonObject{});
  out["sessionId"] = Json(session_id);
  out["title"] = Json(flat);
  *value = std::move(out);
  return Status();
}

// ---- session/archive + session/unarchive ----
// 原版没有「删除会话」，移除语义是归档（可撤销）。归档态记在事件流里，
// 折叠器据此决定列表是否返回该会话。
Status Engine::SessionArchive(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  {
    const std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
    SessionEvent event;
    event.type = "session/archive";
    event.seq = session->folder.cursor() + 1;
    event.time = NowMs();
    event.data = Json(JsonObject{{"archived", Json(true)}});
    e->AppendEvent(session, std::move(event));
  }
  e->FlushDeferredSends();
  // ---------------- 同步注册表级归档集合（原版 archiveSession 的同一件写入）----------------
  //
  // 上面写的是**会话自己的**事件流（折叠器据此决定列表显隐）；workspace/follow 的
  // baseline.archivedSessionIds 与 pinnedSessionIds 读的是 **WorkspaceStore 的注册表集合**
  // （engine.cc 的 OpenStream 直接读 workspaces_->ArchivedSessionIds()）。两者是两份存储：
  // 只写事件流会让 baseline 的归档集合恒空，而置顶过的会话被归档后仍留在 pinned 里
  // （客户端按 pinned 排序，会把它钉在最前）。所以这里必须同步一次。
  //
  // **锁纪律**：绝不把 workspace 调用放进上面的 `lock(e->mu_)` 里 —— Engine::mu_ 与
  // WorkspaceStore::mutex_ 之间不留任何嵌套边（本引擎里没有任何持有 mu_ 时调
  // workspaces_ 的先例：workspace 端点全都在 mu_ 之外调 store）。归档会清置顶，
  // 这是一次「一次写入改两个集合」的原子操作。
  //
  // 失败不改变端点语义：事件流已经落了（归档对会话列表已生效），注册表集合同步失败
  // 只打日志。原版两者在同一次 durable 写入里，这里没有跨域事务，宁可不一致也不回滚
  // 已落的事件（回滚要再写一条 unarchive 事件，反而制造两条互相矛盾的记录）。
  const Status registry = e->SyncWorkspaceArchiveRegistry(session_id, true);
  if (!registry.ok()) {
    std::fprintf(stderr, "[session] 归档注册表集合同步失败 %s: %s\n", session_id.c_str(),
                 registry.message().c_str());
  }
  Json out(JsonObject{});
  out["sessionId"] = Json(session_id);
  *value = std::move(out);
  return Status();
}

Status Engine::SessionUnarchive(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  {
    const std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
    SessionEvent event;
    event.type = "session/archive";
    event.seq = session->folder.cursor() + 1;
    event.time = NowMs();
    event.data = Json(JsonObject{{"archived", Json(false)}});
    e->AppendEvent(session, std::move(event));
  }
  e->FlushDeferredSends();
  // 同步注册表级归档集合（锁外，理由同 SessionArchive）。unarchive **不恢复置顶**
  // （原版 index.ts:671-674：取消归档只动 archived 集合），所以这里只删不补。
  const Status registry = e->SyncWorkspaceArchiveRegistry(session_id, false);
  if (!registry.ok()) {
    std::fprintf(stderr, "[session] 取消归档注册表集合同步失败 %s: %s\n", session_id.c_str(),
                 registry.message().c_str());
  }
  Json out(JsonObject{});
  out["sessionId"] = Json(session_id);
  *value = std::move(out);
  return Status();
}

// ---- session/search ----
// args: 扁平 `{query, limit?, archived?: exclude|include|only, expanded?: bool, seen?: [ids]}`；
// 回 `{items:[summary + field/snippet/highlights], hasMore, available, complete}`。
//
// 上游 rc.1 的检索契约在 api/session-controller/src/list.ts:156-209 的 searchStream
// （流式帧）；本内核沿用既有的**一元** session/search（Flutter 抽屉与插件 shim 都是
// rpc），把同一份查询参数与结果字段一次性返回（不分帧，不造 stream 框架）：
//   * archived 三态（list.ts:158-161 / :168-178）：exclude（缺省，只搜未归档）、
//     include（两者都搜）、only（只搜已归档）；
//   * seen（list.ts:171）：上一页已返回的会话 id，与 archived 的排除集合并；
//   * expanded（list.ts:169-176）：缺省窗口 20（SESSION_SEARCH_RESULT_LIMIT），展开
//     窗口 100（searchExpandedLimit 默认值）；显式 limit 夹在 [1, 100]；
//   * origins 只要 [null, rewind]（list.ts:174）：subagent / side 不参与；
//   * requireCwd（list.ts:175）：没有记录 cwd 的会话不参与；
//   * 数据源：store_->ReadAll 的 durable 事件（title / user/message / assistant/message /
//     tool/call / tool/result → title/prompt/response/thinking/tool-call/tool-result）。
//     字段抽取、片段与高亮、排序都在 session_search_index.{h,cc}（纯函数，可单测）。
//
// 锁纪律：mu_ 只护 sessions_ 的快照（summary + cwd/origin/archived）；ReadAll 读盘与
// 匹配都在锁外做（与 SessionOriginUnlisted 的「读盘不持 mu_」同一条纪律）。
void Engine::TouchSearchCacheLocked(const std::string& session_id) {
  // 调用方持 search_mu_。把该 id 提到 LRU 表头（最近使用）。
  for (auto it = search_lru_.begin(); it != search_lru_.end(); ++it) {
    if (*it == session_id) {
      if (it != search_lru_.begin()) search_lru_.splice(search_lru_.begin(), search_lru_, it);
      return;
    }
  }
  search_lru_.push_front(session_id);
}

void Engine::TrimSearchCacheLocked() {
  // 调用方持 search_mu_。从表尾（最久未用）淘汰到容量上限。
  while (search_lru_.size() > search_cache_capacity_) {
    const std::string victim = search_lru_.back();
    search_lru_.pop_back();
    search_cache_.erase(victim);
  }
  // 容量被调到小于现有缓存时，上面的循环已经把多余条目清掉；
  // 这里再兜一次「map 里还有但 LRU 链里已经没有」的孤儿（防御性）。
  for (auto it = search_cache_.begin(); it != search_cache_.end();) {
    bool in_lru = false;
    for (const std::string& id : search_lru_) {
      if (id == it->first) { in_lru = true; break; }
    }
    it = in_lru ? std::next(it) : search_cache_.erase(it);
  }
}

void Engine::SetSearchCacheCapacity(std::size_t capacity) {
  const std::lock_guard<std::mutex> lock(search_mu_);
  search_cache_capacity_ = capacity;
  TrimSearchCacheLocked();
}

std::size_t Engine::SearchCacheSize() const {
  const std::lock_guard<std::mutex> lock(search_mu_);
  return search_cache_.size();
}

Status Engine::SessionSearch(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const dsh::SessionSearchQuery query = dsh::CompileSessionSearchQuery(args.get_string("query"));

  // 会话级过滤：archived 三态（缺省 exclude；未知取值是参数错，上游 list.ts:159-161
  // 同一句文案）、seen 翻页排除、origin 只留缺省/rewind、requireCwd（cwd 非空）。
  dsh::SessionSearchFilter filter;
  if (const Json* raw = args.find("archived"); raw != nullptr) {
    if (!raw->is_string() || !dsh::SessionSearchArchivedChoiceValid(raw->as_string())) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "session search archived must be exclude, include, or only");
    }
    filter.archived = raw->as_string();
  }
  if (const Json* raw = args.find("seen"); raw != nullptr && raw->is_array()) {
    for (const Json& id : raw->array()) {
      if (id.is_string() && !id.as_string().empty()) filter.seen.push_back(id.as_string());
    }
  }
  const std::size_t limit = dsh::SessionSearchResolveLimit(args.get_bool("expanded", false),
                                                          args.find("limit"));

  JsonArray items;
  auto finish = [&](JsonArray out_items, bool more) {
    Json out(JsonObject{});
    out["items"] = Json(std::move(out_items));
    out["hasMore"] = Json(more);
    // 本内核全量扫 durable 事件，没有异步索引：总是可用且覆盖完整。
    out["available"] = Json(true);
    out["complete"] = Json(true);
    *value = std::move(out);
    return Status();
  };
  if (query.Empty()) return finish(std::move(items), false);

  struct Candidate {
    Json summary;
    std::string session_id;
    dsh::SessionSearchRankKey rank;
    dsh::SessionSearchSessionMatch match;
  };

  // 1) 锁内快照：只读 sessions_ 的元数据，不做文件 IO。
  std::vector<Candidate> candidates;
  {
    const std::lock_guard<std::mutex> lock(e->mu_);
    for (const auto& kv : e->sessions_) {
      const SessionRuntime& s = *kv.second;
      if (!dsh::SessionSearchSessionAllowed(kv.first, s.folder.archived(),
                                            s.folder.header().origin, s.cwd, filter)) {
        continue;
      }
      Candidate candidate;
      candidate.summary = s.folder.summary();
      candidate.session_id = s.session_id;
      // L7：缓存失效键**不是**折叠器游标，而是 `SessionStore::ReadCursor`
      // （字节 offset + 锚点哨兵），在下面的读盘段按实际读到的位置维护。
      candidates.push_back(std::move(candidate));
    }
  }

  // 2) 锁外读 durable 事件并匹配（读盘不持 mu_）。
  //
  // L7（增量 + LRU）：对每个候选会话，用缓存的读盘锚点做 `ReadFrom`：
  //   * 文件只追加 -> 只读 offset 之后的新行，把新事件抽出的文本**追加**进缓存；
  //   * 文件被 compaction 重写/截断/替换 -> 指纹变化，ReadFrom 整份重读并返回
  //     `restarted=true`，此时用重读结果**整体替换**缓存（绝不留旧文本）；
  //   * 首次读 -> 整份读。
  // 缓存命中与否都要重新匹配：匹配是纯内存计算，比读盘便宜得多。
  std::vector<Candidate> matched;
  matched.reserve(candidates.size());
  for (Candidate& candidate : candidates) {
    // ---- 取缓存锚点与已有文本（短临界区，不读盘）----
    SessionStore::ReadCursor from;
    std::vector<Json> cached_texts;
    bool had_cache = false;
    {
      const std::lock_guard<std::mutex> cache_lock(e->search_mu_);
      const auto it = e->search_cache_.find(candidate.session_id);
      if (it != e->search_cache_.end()) {
        from = it->second.cursor;
        cached_texts = it->second.texts;
        had_cache = true;
        // 命中即标记为最近使用（LRU 表头）。
        e->TouchSearchCacheLocked(candidate.session_id);
      }
    }

    // ---- 增量读盘（锁外）----
    std::vector<dsh::SessionSearchText> texts;
    if (had_cache) {
      for (const Json& raw : cached_texts) {
        if (!raw.is_object()) continue;
        dsh::SessionSearchText t;
        t.field = raw.get_string("field");
        t.text = raw.get_string("text");
        t.seq = raw.get_int64("seq", 0);
        t.time = raw.get_int64("time", 0);
        texts.push_back(std::move(t));
      }
    }

    std::vector<Json> delta_events;
    SessionStore::ReadCursor next_cursor = from;
    bool restarted = false;
    if (e->store_ != nullptr) {
      if (!e->store_->ReadFrom(candidate.session_id, from, &delta_events, nullptr, &next_cursor,
                               &restarted).ok()) {
        continue;
      }
    } else {
      continue;
    }
    if (restarted) {
      // 指纹失效：整份重读，缓存整体重建（丢弃旧文本）。
      texts.clear();
    }
    {
      const std::vector<dsh::SessionSearchText> added = dsh::BuildSessionSearchTexts(delta_events);
      texts.insert(texts.end(), added.begin(), added.end());
    }

    // ---- 回写缓存（短临界区）----
    //
    // 是否写回由 `dsh::SearchCacheShouldWriteBack` 判定（**纯函数**，抽到
    // `dsh/session/search_cache_writeback.h`，单测直接覆盖它 —— 生产代码与测试
    // 调的是同一个函数，不存在两份逻辑）。判据是**状态感知**的三元组：
    //
    //   * 容量 0（缓存关闭）-> 一律不写；
    //   * **没命中过**（had_cache == false）-> 允许**新建**。
    //     ★ 这一支是必须的：冷启动时 `search_cache_` 是空 map，若拿「条目是否已存在」
    //       当写回条件，`find(id) != end()` 在**第一轮永远为假**，而这张表没有别的
    //       插入点 —— 缓存将 100% miss 且永远空着。判定写反过一次，回归用例钉住。
    //   * 命中过且条目**仍在** -> 正常更新（增量续读后把新文本写回去）；
    //   * 命中过但**已被淘汰** -> 不写。读盘在两段临界区之间（锁外），期间另一线程
    //     的搜索可能因超容量把本条目淘汰；此时若无条件 `search_cache_[id] = ...`，
    //     会把一条已不在 LRU 链里的 entry 塞回去（复活，既不淘汰也不再失效）。
    //
    // `still_present` 必须在**本临界区内**取：锁外看到的值已经可能是过期的。
    // 写回与 Touch/Trim 也在同一临界区内，中间不会被插队。
    {
      const std::lock_guard<std::mutex> cache_lock(e->search_mu_);
      const bool still_present =
          e->search_cache_.find(candidate.session_id) != e->search_cache_.end();
      if (dsh::SearchCacheShouldWriteBack(e->search_cache_capacity_ > 0, had_cache,
                                         still_present)) {
        JsonArray snapshot;
        for (const dsh::SessionSearchText& t : texts) {
          JsonObject row;
          row.emplace_back("field", Json(t.field));
          row.emplace_back("text", Json(t.text));
          row.emplace_back("seq", Json(t.seq));
          row.emplace_back("time", Json(t.time));
          snapshot.push_back(Json(JsonObject(std::move(row))));
        }
        auto& slot = e->search_cache_[candidate.session_id];
        slot.cursor = next_cursor;
        slot.texts = std::move(snapshot);
        e->TouchSearchCacheLocked(candidate.session_id);
        e->TrimSearchCacheLocked();
      }
    }

    dsh::SessionSearchSessionMatch match;
    if (!dsh::MatchSessionSearchSession(texts, query, &match)) continue;
    candidate.match = std::move(match);
    candidate.rank.session_id = candidate.session_id;
    candidate.rank.field = candidate.match.field;
    candidate.rank.hits = candidate.match.hits;
    candidate.rank.updated_at = candidate.summary.get_int64("updatedAt", 0);
    matched.push_back(std::move(candidate));
  }

  // 3) 排序：字段优先级 → 命中数降序 → updatedAt 降序（sessionId 升序兜底）。
  std::sort(matched.begin(), matched.end(), [](const Candidate& a, const Candidate& b) {
    return dsh::SessionSearchRankLess(a.rank, b.rank);
  });

  const bool has_more = matched.size() > limit;
  const std::size_t take = has_more ? limit : matched.size();
  for (std::size_t i = 0; i < take; ++i) {
    // 旧字段原样保留：sessionId/updatedAt/running/blank/goal/projections/cwd/...
    Json item = matched[i].summary;
    item["field"] = Json(matched[i].match.field);
    item["snippet"] = Json(matched[i].match.snippet);
    JsonArray highlights;
    for (const auto& span : matched[i].match.highlights) {
      JsonObject highlight;
      highlight.emplace_back("start", Json(static_cast<std::int64_t>(span.first)));
      highlight.emplace_back("end", Json(static_cast<std::int64_t>(span.second)));
      highlights.push_back(Json(std::move(highlight)));
    }
    item["highlights"] = Json(std::move(highlights));
    items.push_back(std::move(item));
  }
  return finish(std::move(items), has_more);
}

// ---- session/fork ----
// args: `{request:{sessionId}}`；回 `{sessionId}`（新会话）。
// 原版语义：复制到当前光标为止的历史，分出一条新会话继续。
// 本实现的会话日志是 JSONL，直接复制事件前缀即可。
Status Engine::SessionFork(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }

  std::string new_id;
  std::string cwd;
  std::string workspace_id;
  SessionHeader fork_header;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* src = e->FindSession(session_id);
    if (src == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
    cwd = src->cwd;
    workspace_id = src->workspace_id;
    SessionRuntime* dst = e->CreateSession(workspace_id, cwd);
    if (dst == nullptr) {
      return Status::Error(ErrorCode::kGatewayInternal, "cannot create fork session");
    }
    new_id = dst->session_id;
    // ---- 新会话的 header（task-67）----
    //
    // 必须在**拷贝事件之前**落下：fork 走的是 store_->Append 直写，不经过
    // AppendEvent 那条「首次落盘事件先发 header」的汇聚点；先拷事件再补 header 时
    // 文件已经非空，EnsureHeader 会（按设计）一个字节都不动，fork 出来的会话就永远
    // 没有 header —— 重启后 LoadSessions 读不到 cwd，又退回全局 cwd，正是本任务要修的
    // 「重启即丢」。
    //
    // 字段照原版 fork 语义（dsh-session/src/types.ts:95-136 与
    // notes/subagent-design.md §2.4 的对照表）：
    //   * parentSession：普通 fork **省略**（表 :151）。不能写源会话 id ——
    //     原版 dsh-subagent/src/index.ts:300-302 明说普通 fork 不属于任何 subagent 树，
    //     写了会让客户端的 lineage 把 fork 当成子代理会话去缩进。
    //   * origin：不写（同上；origin 是「由另一会话产生」的分类，rc2 types.ts:131-139
    //     的三值 subagent|side|rewind 都不覆盖普通 fork —— 普通 fork 只是整段复制，
    //     不是子智能体、不是侧会话、也不是撤回后的替身会话）。
    //   * delegationDepth：0（fork 不是委派，深度不继承）。
    //   * isSeeded：**已知偏差**。原版 fork 恒为 true（表 :153），但本内核的事件是
    //     「整段复制」而不是「继承前缀」，也不写 session/end-seed 标记；写 true 会让
    //     原版 reader 去找那条标记（format.ts:79-82 说 inherited cut 就在它上面），
    //     那是比 false 更严重的欺骗。等 seed/inheritedEventCount 落地时一并改。
    //   * cwd/createdAt：从新会话自己的运行时取（继承源会话的 cwd）。
    fork_header = dst->folder.header();
    fork_header.id = new_id;
    fork_header.created_at = dst->created_at;
    fork_header.parent_session.clear();
    fork_header.origin.clear();
    fork_header.delegation_depth = 0;
    fork_header.is_seeded = false;
    if (e->store_->EnsureHeader(new_id, fork_header).ok()) {
      dst->folder.MarkHeaderPersisted();
    }
  }

  // 把原会话的事件整段搬过来（在原锁外做 IO，避免长事务卡住其它端点）。
  // ReadAll 会自动跳过源日志的 header 行，所以拷过来的是纯事件流。
  std::vector<Json> events;
  if (e->store_->ReadAll(session_id, &events).ok()) {
    for (const auto& ev : events) {
      (void)e->store_->Append(new_id, ev);
    }
  }
  // 重放给折叠器，让新会话的标题/光标与源一致。
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* dst = e->FindSession(new_id);
    if (dst != nullptr) {
      for (const auto& ev : events) {
        SessionEvent parsed;
        if (SessionEventFromJson(ev, &parsed)) dst->folder.Apply(parsed);
      }
    }
  }

  Json out(JsonObject{});
  out["sessionId"] = Json(new_id);
  *value = std::move(out);
  return Status();
}

// ---- 0.4 rc.1 inbox：next-turn / next-step 队列（原版 core/agent-loop/src/inbox.ts）----
//
// 事件 agent/inbox/spliced 是唯一 durable 载体：{target, start, removedCount?, inserted,
// outcome?}。折叠在 EventFolder（events.cc → InboxApplyEvent，纯函数在 session/inbox.{h,cc}），
// 本文件只负责按原版 ReactLoopInbox 的语义把变更落成事件（日志是唯一真源：重启后
// 从事件重放得到同样的队列，claim 账本同样由事件折叠）。
//
// 与上游的取舍（最小可用集）：
//   * 没有独立 Agent 生命周期（SessionRuntime + RunPrompt 线程就是 driver），因此不发
//     agent/inbox/claimed|inserted|discarded 这类进程内 agent 事件；队列/claim 的 durable
//     状态与 wire 视图与上游一致。
//   * claim.interrupted 的恢复（原版 restoreInterrupted：turn 中断后把 claim 还回
//     next-turn）**未实现** —— 本内核的 turn/end 只用 completed|cancelled|error，
//     从不产生 interrupted 原因；claim.interrupted 字段仍按原版折叠（interrupted 才保留），
//     只是没有回填入口。

std::int64_t Engine::InboxSplice(const std::string& session_id, const std::string& target,
                                 std::int64_t start, std::int64_t delete_count,
                                 const std::vector<Json>& inserted, bool discard_removed,
                                 std::vector<Json>* removed) {
  if (target != "next-turn" && target != "next-step") return 0;
  std::int64_t seq = 0;
  {
    std::lock_guard<std::mutex> lock(mu_);
    SessionRuntime* session = FindSession(session_id);
    if (session == nullptr) return 0;
    seq = InboxSpliceLocked(session, target, start, delete_count, inserted, discard_removed,
                            removed);
  }
  // AppendEvent 只在 mu_ 内收集 follower 帧，这里锁外统一发。
  FlushDeferredSends();
  return seq;
}

std::int64_t Engine::InboxSpliceLocked(SessionRuntime* session, const std::string& target,
                                       std::int64_t start, std::int64_t delete_count,
                                       const std::vector<Json>& inserted,
                                       bool discard_removed, std::vector<Json>* removed) {
  // L2：本函数**不自取 mu_**（调用方已持）—— 让「定位 + splice」成为同一个临界区。
  if (session == nullptr) return 0;
  if (target != "next-turn" && target != "next-step") return 0;
  const InboxState& inbox = session->folder.inbox();
  const std::vector<Json>& queue = target == "next-turn" ? inbox.next_turn : inbox.next_step;
  // start < 0 → 追加到队尾（原版 append 用 length；这里用 -1 表示「队尾」）。
  const std::int64_t actual_start = start < 0 ? static_cast<std::int64_t>(queue.size()) : start;
  const InboxSpliceRange range = NormalizeInboxSplice(queue.size(), actual_start, delete_count);
  // 预演一次（校验跨队列 id 唯一 / 拿到 removed）—— 不合法就不落事件。
  InboxState preview = inbox;
  std::vector<Json> taken;
  if (!InboxApplySplice(&preview, target, actual_start, delete_count, inserted, discard_removed,
                        &taken)) {
    return 0;
  }
  Json data(JsonObject{});
  data["target"] = Json(target);
  data["start"] = Json(static_cast<std::int64_t>(range.start));
  if (range.removed > 0) data["removedCount"] = Json(static_cast<std::int64_t>(range.removed));
  JsonArray inserted_array;
  inserted_array.reserve(inserted.size());
  for (const Json& m : inserted) inserted_array.push_back(m);
  data["inserted"] = Json(std::move(inserted_array));
  if (discard_removed && range.removed > 0) data["outcome"] = Json(std::string("canceled"));
  SessionEvent event;
  event.type = "agent/inbox/spliced";
  event.time = NowMs();
  event.seq = session->folder.cursor() + 1;
  event.data = std::move(data);
  const std::int64_t seq = event.seq;
  // 用显式「已持锁」的名字：本函数与 AppendEvent 都不自取 mu_，调用方（
  // SessionUpdateQueue 的临界区）已持。若这里误用会自加锁的版本，配合
  // 非递归 std::mutex 会直接自死锁。
  AppendEventLocked(session, std::move(event));
  if (removed != nullptr) *removed = std::move(taken);
  return seq;
}

std::int64_t Engine::InboxMoveLocked(SessionRuntime* session, const std::string& from,
                                     const std::string& to, const std::string& message_id) {
  // L2 跨进程原子性：**一条** agent/inbox/moved 事件同时改两个队列。
  //
  // 旧做法是两条 agent/inbox/spliced（删 + 插 + 失败补偿）：进程内同临界区是原子的，
  // 但两次 AppendEvent 之间崩溃/断电就留下「删了没插」的永久空洞，重放恢复不回来。
  // 单事件迁移把这个窗口彻底消掉：崩溃在事件前 = 日志无变化；事件后 = 完整迁移。
  //
  // 本函数不自取 mu_（与 InboxSpliceLocked 同契约：调用方已持）。
  if (session == nullptr) return 0;
  if (from != "next-turn" && from != "next-step") return 0;
  if (to != "next-turn" && to != "next-step") return 0;
  if (from == to) return 0;
  if (message_id.empty()) return 0;

  // 预演：确认源队列里真有这条、且迁移后仍满足跨队列 id 唯一（纯函数判，不落事件）。
  InboxState preview = session->folder.inbox();
  Json data(JsonObject{});
  data["from"] = Json(from);
  data["to"] = Json(to);
  data["messageId"] = Json(message_id);
  if (!InboxApplyMove(&preview, data)) return 0;
  // 幂等分支：源队列里没有这条（已被 claim 领走）—— 不落事件、返回 0 让调用方知道
  // 「没有发生迁移」，避免把一条无副作用的 moved 塞进日志。
  {
    const std::vector<Json>& src = from == "next-turn" ? preview.next_turn : preview.next_step;
    const std::vector<Json>& dst = to == "next-turn" ? preview.next_turn : preview.next_step;
    bool moved_in_dst = false;
    for (const Json& m : dst) {
      if (InboxMessageId(m) == message_id) {
        moved_in_dst = true;
        break;
      }
    }
    bool still_in_src = false;
    for (const Json& m : src) {
      if (InboxMessageId(m) == message_id) {
        still_in_src = true;
        break;
      }
    }
    // 源里没有 + 目标里有了 = 确实发生了迁移；否则视为幂等 no-op。
    if (!moved_in_dst || still_in_src) return 0;
  }

  SessionEvent event;
  event.type = "agent/inbox/moved";
  event.time = NowMs();
  event.seq = session->folder.cursor() + 1;
  event.data = std::move(data);
  const std::int64_t seq = event.seq;
  AppendEventLocked(session, std::move(event));
  return seq;
}

std::vector<Json> Engine::InboxClaim(const std::string& session_id, bool turn_start) {
  std::vector<Json> claimed;
  {
    std::lock_guard<std::mutex> lock(mu_);
    SessionRuntime* session = FindSession(session_id);
    if (session == nullptr) return claimed;
    // 原版 claim(target, turn)：先领 next-step 全部，target=='next-turn' 时再领 next-turn 一条；
    // 两次都是「无 outcome 的 splice」（removed 进 claim.pending，由随后的 step/start 结清）。
    auto claim_queue = [&](const char* target, std::size_t count) {
      if (count == 0) return;
      const InboxState& inbox = session->folder.inbox();
      const std::vector<Json>& queue = std::string(target) == "next-turn" ? inbox.next_turn : inbox.next_step;
      const std::size_t take = std::min(count, queue.size());
      for (std::size_t i = 0; i < take; ++i) claimed.push_back(queue[i]);
      if (take == 0) return;
      Json data(JsonObject{});
      data["target"] = Json(std::string(target));
      data["start"] = Json(static_cast<std::int64_t>(0));
      data["removedCount"] = Json(static_cast<std::int64_t>(take));
      data["inserted"] = Json(JsonArray{});
      SessionEvent event;
      event.type = "agent/inbox/spliced";
      event.time = NowMs();
      event.seq = session->folder.cursor() + 1;
      event.data = std::move(data);
      AppendEvent(session, std::move(event));
    };
    claim_queue("next-step", session->folder.inbox().next_step.size());
    if (turn_start) claim_queue("next-turn", 1);
  }
  // AppendEvent 只在 mu_ 内收集 follower 帧，这里锁外统一发。
  FlushDeferredSends();
  return claimed;
}

bool Engine::InboxHasPending(const std::string& session_id) {
  std::lock_guard<std::mutex> lock(mu_);
  SessionRuntime* session = FindSession(session_id);
  if (session == nullptr) return false;
  const InboxState& inbox = session->folder.inbox();
  return !inbox.next_turn.empty() || !inbox.next_step.empty();
}

bool Engine::InboxHasNextStep(const std::string& session_id) {
  std::lock_guard<std::mutex> lock(mu_);
  SessionRuntime* session = FindSession(session_id);
  if (session == nullptr) return false;
  return !session->folder.inbox().next_step.empty();
}

Json Engine::InboxWire(const std::string& session_id) {
  std::lock_guard<std::mutex> lock(mu_);
  SessionRuntime* session = FindSession(session_id);
  if (session == nullptr) return Json(JsonObject{});
  return session->folder.Inbox();
}

namespace {

bool HasNonWhitespaceText(const std::string& text) {
  for (char c : text) {
    if (!std::isspace(static_cast<unsigned char>(c))) return true;
  }
  return false;
}

Status QueueItemNotFound() {
  // 本内核 status.cc 没有 session/queue-item-not-found 码；沿用既有做法：
  // 用 kArgumentsInvalid，消息以原版 wire 码开头（调用方可按前缀识别）。
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "session/queue-item-not-found: queued item is no longer pending");
}

Status SteerUnavailable() {
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "session/steer-unavailable: current turn no longer accepts steering");
}

}  // namespace

// ---- session/updateQueue（原版 commands.ts:481-545）----
// args（kRequest 剥壳后）：{sessionId, itemId, action:{kind:'edit'|'remove'|'steer', content?}}。
// 回 {accepted:true}。
//   * edit：content 必须是 text 块数组且含非空白文本（原版 :483-497）；原地替换（同 id）。
//   * remove：从所在队列移除（outcome:'canceled'）。
//   * steer：仅当消息在 next-turn 且 agent 在跑（本内核 = SessionRunGate::Busy）时可用
//     （原版 :518-520）；把消息从 next-turn 迁移到 next-step（agent.steer）。
//     迁移用**一条** `agent/inbox/moved` 事件（`Engine::InboxMoveLocked`）——
//     一次 AppendEvent 同时改两个队列，所以跨进程崩溃也不会留下「删了没插」的空洞
//     （见函数体内 L2 注释）。旧的「两条 splice + 补偿」方案已移除。
//
// L2：定位（itemId → target/index）与落盘在**同一个 mu_ 临界区**内完成，
// 消除「锁外缓存 index 失效」造成改错/删错条目或 remove 静默假成功的 TOCTOU。
Status Engine::SessionUpdateQueue(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  const std::string item_id = args.get_string("itemId");
  const Json* action = args.find("action");
  if (session_id.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  if (item_id.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "itemId is required");
  if (action == nullptr || !action->is_object()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "action must be an object");
  }
  const std::string kind = action->get_string("kind");
  if (kind != "edit" && kind != "remove" && kind != "steer") {
    return Status::Error(ErrorCode::kArgumentsInvalid, "unknown queue action: " + kind);
  }
  // ---- edit 的 content 校验（纯参数校验，与队列状态无关，可以在锁外先做完）----
  JsonArray edit_blocks;
  if (kind == "edit") {
    const Json* content = action->find("content");
    if (content == nullptr || !content->is_array()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "gateway/bad-request: queue edit content must be an array of text blocks");
    }
    bool has_text = false;
    for (const Json& block : content->array()) {
      if (!block.is_object() || block.get_string("type") != "text") {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "session/attachment-invalid: queue edits accept text content only");
      }
      if (HasNonWhitespaceText(block.get_string("text"))) has_text = true;
      edit_blocks.push_back(block);
    }
    if (!has_text) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "gateway/bad-request: queue edit content must include non-whitespace text");
    }
  }

  // ---- L2：定位 + splice 在同一把 mu_ 里完成 ----
  //
  // 旧实现先在锁内 `InboxLocate` 记住 (target,index)，放锁后才 `InboxSplice`。这两步
  // 之间 driver 的 `InboxClaim` 或另一条并发队列请求可能移走条目：index 失效后会
  // **删/改到另一条消息**；或队列变短后 `NormalizeInboxSplice` 把 removed 夹成 0，
  // remove 于是「空 splice 成功」——用户看到的消息被撤了、实际还在队列里。
  //
  // 现在整段在一个临界区内：重新定位 → 校验 → 落盘。任何一步失败都不改状态。
  const bool busy = questions::SessionRunGate::Instance().Busy(session_id);
  std::string target;
  std::size_t index = 0;
  Json located;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    SessionRuntime* session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
    // 锁内**重新**定位：这是修复 TOCTOU 的核心一步。
    if (!InboxLocate(session->folder.inbox(), item_id, &target, &index)) return QueueItemNotFound();
    const InboxState& inbox = session->folder.inbox();
    located = target == "next-turn" ? inbox.next_turn[index] : inbox.next_step[index];
    const std::int64_t at = static_cast<std::int64_t>(index);

    if (kind == "edit") {
      Json replacement = located;
      replacement["content"] = Json(JsonArray(edit_blocks));
      const std::vector<Json> inserted{replacement};
      if (e->InboxSpliceLocked(session, target, at, 1, inserted, true, nullptr) == 0) {
        return QueueItemNotFound();
      }
    } else if (kind == "remove") {
      if (e->InboxSpliceLocked(session, target, at, 1, std::vector<Json>(), true, nullptr) == 0) {
        return QueueItemNotFound();
      }
    } else {  // steer
      if (target != "next-turn" || !busy) return SteerUnavailable();
      // L2（跨进程原子性）：steer = **一条** `agent/inbox/moved` 事件把消息从
      // next-turn 搬到 next-step。
      //
      // 为什么不能再做「两条 splice（删 + 插 + 失败补偿）」：那套在进程内同临界区是
      // 原子的，但**两次 AppendEvent 之间崩溃/断电**会留下「删了没插」的永久空洞，
      // 重放日志恢复不回来。而且顺序也不能反过来（先插会被跨队列 id 唯一直接拒）。
      //
      // 单事件迁移把窗口消干净：
      //   * 事件落盘前崩溃 -> 日志里什么都没有 -> 无变化；
      //   * 事件落盘后崩溃 -> 完整迁移 -> 不丢不重。
      // 折叠/回放侧见 `dsh::InboxApplyMove`（inbox.cc）。
      //
      // `InboxMoveLocked` 返回 0 有两种来源：参数/状态非法（源队列里没有该 id，通常是被
      // 并发 claim 领走了）与幂等分支（确实没有发生迁移）。两者对调用方都是
      // 「这条已不在队列」—— 回 queue-item-not-found，与原版 agent.steer 对已领走条目
      // 的处理一致（不是内部错误）。
      if (e->InboxMoveLocked(session, target, "next-step", item_id) == 0) {
        return QueueItemNotFound();
      }
    }
  }
  // AppendEvent/AppendEventLocked 只在 mu_ 内收集 follower 帧，这里锁外统一发。
  e->FlushDeferredSends();
  Json out(JsonObject{});
  out["accepted"] = Json(true);
  *value = std::move(out);
  return Status();
}

// ---- session/resumeQueue（原版 commands.ts:553-563）----
// args（kRequest 剥壳后）：{sessionId}；回 {accepted:true}。
// 原版 agent.wake()：inbox 没有待发消息时什么也不做；空闲且有待发 → 开 driver 消费；
// 忙（driver 在跑）→ 由它在 turn 边界继续消费（本内核 driver 结束时还会再检查一次）。
Status Engine::SessionResumeQueue(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  if (session_id.empty()) return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    session = e->FindSession(session_id);
    if (session == nullptr) {
      return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
    }
  }
  if (e->InboxHasPending(session_id) &&
      questions::SessionRunGate::Instance().TryAcquireExclusive(session_id)) {
    e->SpawnInboxDriver(session);
  }
  Json out(JsonObject{});
  out["accepted"] = Json(true);
  *value = std::move(out);
  return Status();
}

}  // namespace dsh
