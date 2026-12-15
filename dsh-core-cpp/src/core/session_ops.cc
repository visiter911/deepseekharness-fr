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
#include <string>
#include <vector>

#include <chrono>

#include "dsh/core/engine.h"

namespace dsh {
namespace {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

Engine* Eng(void* user) { return static_cast<Engine*>(user); }

/// 搜索结果的默认上限，与原版 `SESSION_SEARCH_RESULT_LIMIT` 一致（types.ts:168）。
constexpr std::size_t kSearchLimit = 20;

/// 大小写无关的子串匹配（只处理 ASCII；中文没有大小写）。
bool ContainsNoCase(std::string_view haystack, std::string_view needle) {
  if (needle.empty()) return true;
  if (needle.size() > haystack.size()) return false;
  auto lower = [](char c) {
    return static_cast<char>((c >= 'A' && c <= 'Z') ? c - 'A' + 'a' : c);
  };
  for (std::size_t i = 0; i + needle.size() <= haystack.size(); ++i) {
    bool hit = true;
    for (std::size_t j = 0; j < needle.size(); ++j) {
      if (lower(haystack[i + j]) != lower(needle[j])) {
        hit = false;
        break;
      }
    }
    if (hit) return true;
  }
  return false;
}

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
  // 标题折叠空白 + 截断，规则与首条消息自动生成标题一致，
  // 否则用户手填一个超长标题会把侧栏行高撑开。
  std::string flat;
  flat.reserve(title.size());
  bool prev_space = false;
  for (char c : title) {
    const bool is_space = (c == ' ' || c == '\n' || c == '\r' || c == '\t');
    if (is_space) {
      if (!prev_space && !flat.empty()) flat.push_back(' ');
      prev_space = true;
    } else {
      flat.push_back(c);
      prev_space = false;
    }
  }
  while (!flat.empty() && flat.back() == ' ') flat.pop_back();
  if (flat.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "title must not be empty");
  }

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
  std::lock_guard<std::mutex> lock(e->mu_);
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
  std::lock_guard<std::mutex> lock(e->mu_);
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
  Json out(JsonObject{});
  out["sessionId"] = Json(session_id);
  *value = std::move(out);
  return Status();
}

// ---- session/search ----
// args: 扁平 `{query, limit?}`；回 `{items:[summary...], hasMore}`。
// 原版匹配三条：标题模糊、工作区名、会话 id 子串（list.ts:202-210）
// + Host 端消息内容检索。本实现先做前三项；消息正文检索需要扫全部事件，
// 在手机上代价太高，只扫最近一条 assistant 文本。
Status Engine::SessionSearch(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string query = args.get_string("query");
  const std::int64_t limit_raw = args.get_int64("limit", static_cast<std::int64_t>(kSearchLimit));
  const std::size_t limit = limit_raw > 0 ? static_cast<std::size_t>(limit_raw) : kSearchLimit;

  std::lock_guard<std::mutex> lock(e->mu_);
  JsonArray items;
  bool has_more = false;
  if (query.empty()) {
    Json out(JsonObject{});
    out["items"] = Json(std::move(items));
    out["hasMore"] = Json(false);
    *value = std::move(out);
    return Status();
  }

  std::vector<Json> hits;
  for (const auto& kv : e->sessions_) {
    const SessionRuntime& s = *kv.second;
    if (s.folder.archived()) continue;
    // 空白会话不参与搜索：与 session/list 的过滤保持一致，
    // 否则「列表里看不到、搜索却能搜到」会让人以为列表漏了东西。
    if (!s.folder.has_content()) continue;
    const std::string& title = s.folder.title();
    const bool hit = ContainsNoCase(title, query) ||
                     ContainsNoCase(s.session_id, query) ||
                     ContainsNoCase(s.cwd, query) ||
                     ContainsNoCase(s.folder.last_text(), query);
    if (hit) hits.push_back(s.folder.summary());
  }
  std::sort(hits.begin(), hits.end(), [](const Json& a, const Json& b) {
    return a.get_int64("updatedAt") > b.get_int64("updatedAt");
  });
  if (hits.size() > limit) {
    has_more = true;
    hits.resize(limit);
  }
  for (auto& h : hits) items.push_back(std::move(h));
  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  out["hasMore"] = Json(has_more);
  *value = std::move(out);
  return Status();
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

}  // namespace dsh