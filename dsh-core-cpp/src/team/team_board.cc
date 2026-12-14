// SPDX-License-Identifier: Apache-2.0
// src/team/team_board.cc —— Agent Teams 任务板：折叠、视图推导、四条命令。
//
// 逐条照 dsh-agent-team/src/ 的五个纯逻辑文件（见 team_board.h 的头注释）。
// 本文件**不碰** Engine、不碰日志：只吃 Json 事件与 Json 参数，吐 Json 快照。
// 于是它可以被探针单独编译运行（不需要装配层）。
#include "dsh/team/team_board.h"

#include <algorithm>
#include <cmath>
#include <ctime>
#include <cstdio>
#include <string>
#include <utility>

namespace dsh::team {
namespace {

// ---------------------------------------------------------------- JS 语义小工具
//
// 原版是 TypeScript + zod，本文件是 C++。三个 JS 语义必须显式复刻，否则校验
// 会与原版分叉（都写在报告里）：
//   1) String.prototype.trim()：去掉首尾 WhiteSpace + LineTerminator（含 NBSP 等
//      非 ASCII 空白）。std::isspace 只认 ASCII，所以下面是手工表。
//   2) JSON.stringify(value)（writeScope 的错误文案里用）：只在该失败路径上，
//      用 Json::dump 的紧凑形式即可（字符串转义规则一致）。
//   3) Number.isSafeInteger：见 kTeamMaxSafeInteger。
/// 是否是 JS 的 WhiteSpace / LineTerminator（ECMA-262 第 12 章的表）。
bool JsIsSpace(std::uint32_t c) {
  if (c == 0x09 || c == 0x0A || c == 0x0B || c == 0x0C || c == 0x0D || c == 0x20) return true;
  if (c == 0xA0 || c == 0x1680 || c == 0x2028 || c == 0x2029 || c == 0x202F ||
      c == 0x205F || c == 0x3000 || c == 0xFEFF) return true;
  return c >= 0x2000 && c <= 0x200A;
}

/// 按 JS 口径去掉首尾空白。输入按 UTF-8 解码（本文件的字段都是人写的短文本）。
std::string JsTrim(const std::string& text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  // 先把 UTF-8 解成码点位置，再裁两端：只有两端可能落在多字节码点内部。
  auto codepointAt = [&text](std::size_t pos, std::uint32_t* out) -> std::size_t {
    const unsigned char c = static_cast<unsigned char>(text[pos]);
    if (c < 0x80) { *out = c; return 1; }
    std::size_t len = 2;
    std::uint32_t value = c & 0x1F;
    if ((c & 0xE0) == 0xC0) { len = 2; value = c & 0x1F; }
    else if ((c & 0xF0) == 0xE0) { len = 3; value = c & 0x0F; }
    else if ((c & 0xF8) == 0xF0) { len = 4; value = c & 0x07; }
    else { *out = c; return 1; }  // 非法首字节：当单字节处理，不吞数据
    if (pos + len > text.size()) { *out = c; return 1; }
    for (std::size_t i = 1; i < len; ++i) {
      value = (value << 6) | (static_cast<unsigned char>(text[pos + i]) & 0x3F);
    }
    *out = value;
    return len;
  };
  while (begin < end) {
    std::uint32_t cp = 0;
    const std::size_t len = codepointAt(begin, &cp);
    if (!JsIsSpace(cp)) break;
    begin += len;
  }
  while (end > begin) {
    // 从 end-1 往回找码点起点：最多回退 4 字节。
    std::size_t start = end - 1;
    std::size_t back = 0;
    while (start > begin && back < 3 && (static_cast<unsigned char>(text[start]) & 0xC0) == 0x80) {
      --start;
      ++back;
    }
    std::uint32_t cp = 0;
    codepointAt(start, &cp);
    if (!JsIsSpace(cp)) break;
    end = start;
  }
  return text.substr(begin, end - begin);
}

/// JS 的 String.length（UTF-16 码元数）。zod 的 maxLength / min(1) 都按 UTF-16 计。
std::size_t Utf16Length(const std::string& text) {
  std::size_t units = 0;
  for (std::size_t i = 0; i < text.size();) {
    const unsigned char c = static_cast<unsigned char>(text[i]);
    if (c < 0x80) { i += 1; units += 1; continue; }
    if ((c & 0xE0) == 0xC0) { i += 2; units += 1; continue; }
    if ((c & 0xF0) == 0xE0) { i += 3; units += 1; continue; }
    if ((c & 0xF8) == 0xF0) {
      // 4 字节 UTF-8 = 一个代理对 = 两个 UTF-16 码元。
      i += 4;
      units += 2;
      continue;
    }
    i += 1; units += 1;
  }
  return units;
}

bool IsSafeInteger(std::int64_t value) {
  return value >= -kTeamMaxSafeInteger && value <= kTeamMaxSafeInteger;
}

/// 严格对象解码：只允许列出的键（zod 的 .strict()）。
bool HasOnlyKeys(const Json& obj, std::initializer_list<const char*> allowed) {
  if (!obj.is_object()) return false;
  for (const auto& kv : obj.object()) {
    bool known = false;
    for (const char* key : allowed) {
      if (kv.first == key) { known = true; break; }
    }
    if (!known) return false;
  }
  return true;
}

/// 取字符串成员（必须存在且是字符串）。
const Json* RequiredString(const Json& obj, const char* key) {
  const Json* value = obj.find(key);
  if (value == nullptr || !value->is_string() || value->as_string().empty()) return nullptr;
  return value;
}

/// 取字符串数组（必须存在且是数组，元素必须全是字符串）。
bool ReadStringArray(const Json& obj, const char* key, std::vector<std::string>* out) {
  const Json* value = obj.find(key);
  if (value == nullptr || !value->is_array()) return false;
  out->clear();
  out->reserve(value->array().size());
  for (const Json& item : value->array()) {
    if (!item.is_string()) return false;
    out->push_back(item.as_string());
  }
  return true;
}

// ---------------------------------------------------------------- 严格解码
//
// projection.ts:20-52 的 zod schema。任何一条不过 -> false，调用方把
// "persisted Agent Teams <type> payload is invalid" 记进 failure（原版同理，
// 具体 zod issue 只进 cause 不进 message）。

// projection.ts:24-28 的 teamTaskIdSchema：非空 + 数值后缀必须是安全整数。
bool IsTeamTaskId(const std::string& id) {
  if (id.empty()) return false;
  if (id.size() < 5 || id.compare(0, 5, "task-") != 0) return true;
  const std::string digits = id.substr(5);
  if (!std::all_of(digits.begin(), digits.end(), [](unsigned char c) { return c >= '0' && c <= '9'; })) {
    return true;  // /^task-(\\d+)$/ 不匹配 -> 不做数值检查
  }
  // 数字串可能超出 int64：逐位比较长度即可（前导零会让长度变长，也不算溢出）。
  if (digits.size() > 16) return false;
  const long long value = std::atoll(digits.c_str());
  return value >= 0 && value <= kTeamMaxSafeInteger;
}

// projection.ts:29-41 的 teamTaskSnapshotSchema。
bool DecodeTaskSnapshot(const Json& value, TeamTaskSnapshot* out) {
  if (!HasOnlyKeys(value, {"id", "revision", "subject", "description", "status",
                            "ownerId", "ownerName", "blockedBy", "writeScopes"})) {
    return false;
  }
  const Json* id = RequiredString(value, "id");
  if (id == nullptr || !IsTeamTaskId(id->as_string())) return false;
  const Json* revision = value.find("revision");
  if (revision == nullptr || !revision->is_number()) return false;
  const std::int64_t rev = revision->as_int64(-1);
  if (rev < 1 || !IsSafeInteger(rev)) return false;
  const Json* subject = value.find("subject");
  if (subject == nullptr || !subject->is_string()) return false;
  const Json* description = value.find("description");
  if (description == nullptr || !description->is_string()) return false;
  TeamTaskStatus status = TeamTaskStatus::kPending;
  if (!ParseTeamTaskStatus(value.get_string("status"), &status)) return false;
  TeamTaskSnapshot task;
  task.id = id->as_string();
  task.revision = rev;
  task.subject = subject->as_string();
  task.description = description->as_string();
  task.status = status;
  if (const Json* owner = value.find("ownerId"); owner != nullptr) {
    if (!owner->is_string() || owner->as_string().empty()) return false;
    task.has_owner_id = true;
    task.owner_id = owner->as_string();
  }
  if (const Json* name = value.find("ownerName"); name != nullptr) {
    if (!name->is_string() || name->as_string().empty()) return false;
    task.has_owner_name = true;
    task.owner_name = name->as_string();
  }
  // projection.ts:39-41 的 refine：ownerName 必须伴随 ownerId。
  if (task.has_owner_name && !task.has_owner_id) return false;
  if (!ReadStringArray(value, "blockedBy", &task.blocked_by)) return false;
  for (const std::string& blocker : task.blocked_by) {
    if (!IsTeamTaskId(blocker)) return false;
  }
  if (!ReadStringArray(value, "writeScopes", &task.write_scopes)) return false;
  *out = std::move(task);
  return true;
}

// projection.ts:87 的 teamModeSchema：{enabled: boolean}，严格。
bool DecodeTeamMode(const Json& value, bool* enabled) {
  if (!HasOnlyKeys(value, {"enabled"})) return false;
  const Json* flag = value.find("enabled");
  if (flag == nullptr || !flag->is_bool()) return false;
  *enabled = flag->as_bool();
  return true;
}

// projection.ts:43-52 的两个 selector / payload schema。
// teamEventSelectorSchema 是 .loose()（多余键允许），teamTaskEventSchema 是 strict。
bool DecodeTeamTaskEvent(const Json& value, const std::string& team_id,
                         std::string* failure, TeamTaskSnapshot* task) {
  // selector 先解：{version: 非负安全整数, teamId: 非空字符串}，其余键忽略。
  const Json* version = value.find("version");
  const Json* event_team = RequiredString(value, "teamId");
  if (version == nullptr || !version->is_number() || event_team == nullptr) {
    *failure = "persisted Agent Teams team/task payload is invalid";
    return false;
  }
  const std::int64_t v = version->as_int64(-1);
  if (v < 0 || !IsSafeInteger(v)) {
    *failure = "persisted Agent Teams team/task payload is invalid";
    return false;
  }
  if (event_team->as_string() != team_id) return false;  // 别的 Team 的事件：跳过
  if (v != 2) {
    *failure = "unsupported Agent Teams event version " + std::to_string(v);
    return false;
  }
  if (!HasOnlyKeys(value, {"version", "teamId", "task"})) {
    *failure = "persisted Agent Teams team/task payload is invalid";
    return false;
  }
  const Json* payload = value.find("task");
  if (payload == nullptr || !DecodeTaskSnapshot(*payload, task)) {
    *failure = "persisted Agent Teams team/task payload is invalid";
    return false;
  }
  return true;
}

// ---------------------------------------------------------------- 依赖图校验
//
// task-graph.ts:26-69 的 assertTaskGraphCandidate。原版 throw TeamTaskGraphError，
// 调用方（projection 的 try/catch）把它记进 failure；这里返回 false + message。
bool AssertTaskGraphCandidate(const std::vector<TeamTaskSnapshot>& current,
                              const TeamTaskSnapshot& candidate, std::string* message) {
  std::vector<TeamTaskSnapshot> tasks = current;
  bool replaced = false;
  for (TeamTaskSnapshot& task : tasks) {
    if (task.id == candidate.id) {
      task = candidate;
      replaced = true;
      break;
    }
  }
  if (!replaced) tasks.push_back(candidate);

  for (const TeamTaskSnapshot& task : tasks) {
    if (task.status == TeamTaskStatus::kDeleted) continue;
    std::vector<std::string> seen;
    for (const std::string& blocker_id : task.blocked_by) {
      if (blocker_id == task.id) {
        *message = "team task \"" + task.id + "\" cannot block itself";
        return false;
      }
      if (std::find(seen.begin(), seen.end(), blocker_id) != seen.end()) {
        *message = "team task \"" + task.id + "\" repeats blocker \"" + blocker_id + "\"";
        return false;
      }
      const TeamTaskSnapshot* blocker = nullptr;
      for (const TeamTaskSnapshot& other : tasks) {
        if (other.id == blocker_id) { blocker = &other; break; }
      }
      if (blocker == nullptr || blocker->status == TeamTaskStatus::kDeleted) {
        *message = "blocker task \"" + blocker_id + "\" for \"" + task.id +
                   "\" is missing or deleted";
        return false;
      }
      seen.push_back(blocker_id);
    }
  }

  // 环检测：原版是 DFS 三色（visiting / visited）。
  std::vector<std::string> visiting;
  std::vector<std::string> visited;
  std::function<bool(const std::string&)> visit = [&](const std::string& id) -> bool {
    if (std::find(visiting.begin(), visiting.end(), id) != visiting.end()) {
      *message = "task dependency cycle includes \"" + id + "\"";
      return false;
    }
    if (std::find(visited.begin(), visited.end(), id) != visited.end()) return true;
    const TeamTaskSnapshot* task = nullptr;
    for (const TeamTaskSnapshot& other : tasks) {
      if (other.id == id) { task = &other; break; }
    }
    if (task == nullptr || task->status == TeamTaskStatus::kDeleted) return true;
    visiting.push_back(id);
    for (const std::string& blocker_id : task->blocked_by) {
      if (!visit(blocker_id)) return false;
    }
    visiting.erase(std::remove(visiting.begin(), visiting.end(), id), visiting.end());
    visited.push_back(id);
    return true;
  };
  for (const TeamTaskSnapshot& task : tasks) {
    if (!visit(task.id)) return false;
  }
  return true;
}

// ---------------------------------------------------------------- applyTask
//
// projection.ts:126-153 的 replaceAt / applyTask。
bool ApplyTask(TeamState* state, TeamTaskSnapshot task) {
  const TeamTaskSnapshot* prior = nullptr;
  for (const TeamTaskSnapshot& other : state->tasks) {
    if (other.id == task.id) { prior = &other; break; }
  }
  if (prior == nullptr && task.revision != 1) {
    state->failure = "team task \"" + task.id + "\" must begin at revision 1";
    return false;
  }
  if (prior != nullptr && task.revision != prior->revision + 1) {
    state->failure = "team task \"" + task.id + "\" revision is not contiguous";
    return false;
  }
  std::string graph_message;
  if (!AssertTaskGraphCandidate(state->tasks, task, &graph_message)) {
    state->failure = graph_message;
    return false;
  }
  // nextTaskNumber：数值 id 的后缀推进到 max(当前, n+1)（projection.ts:143-151）。
  if (task.id.size() >= 5 && task.id.compare(0, 5, "task-") == 0) {
    const std::string digits = task.id.substr(5);
    if (!digits.empty() &&
        std::all_of(digits.begin(), digits.end(),
                    [](unsigned char c) { return c >= '0' && c <= '9'; })) {
      if (digits.size() <= 16) {
        long long number = std::atoll(digits.c_str());
        if (number >= 0 && number <= kTeamMaxSafeInteger) {
          const std::int64_t next = number == kTeamMaxSafeInteger ? kTeamMaxSafeInteger : number + 1;
          if (next > state->next_task_number) state->next_task_number = next;
        }
      }
    }
  }
  // `enabled: state.enabled ?? true`（projection.ts:152）：写进一条任务等于隐式开启。
  if (!state->has_enabled) {
    state->has_enabled = true;
    state->enabled = true;
  }
  bool replaced = false;
  for (TeamTaskSnapshot& other : state->tasks) {
    if (other.id == task.id) {
      other = task;
      replaced = true;
      break;
    }
  }
  if (!replaced) state->tasks.push_back(std::move(task));
  return true;
}

// ---------------------------------------------------------------- 输入归一
//
// validation.ts:12-34 的 requiredText / writeScope。
bool RequiredText(const std::string& value, const char* field, std::size_t max_length,
                  std::string* out, TeamFailure* failure) {
  std::string text = JsTrim(value);
  if (text.empty()) {
    failure->code = "TEAM_INVALID_ARGUMENT";
    failure->message = std::string(field) + " must be non-empty";
    return false;
  }
  if (Utf16Length(text) > max_length) {
    failure->code = "TEAM_INVALID_ARGUMENT";
    failure->message = std::string(field) + " exceeds " + std::to_string(max_length) +
                       " characters";
    return false;
  }
  *out = std::move(text);
  return true;
}

bool NormalizeWriteScope(const std::string& value, std::string* out, TeamFailure* failure) {
  std::string normalized = value;
  std::replace(normalized.begin(), normalized.end(), '\\', '/');
  // .replace(/^\\.\\//u, '')：只去掉**一次**开头的 "./"。
  if (normalized.size() >= 2 && normalized[0] == '.' && normalized[1] == '/') {
    normalized.erase(0, 2);
  }
  // .replace(/\\/+$/u, '')：去掉尾部一个或多个 '/'。
  while (!normalized.empty() && normalized.back() == '/') normalized.pop_back();
  bool invalid = normalized.empty() || normalized.front() == '/';
  // /^[a-z]:/iu：Windows 盘符（含大小写）。
  if (!invalid && normalized.size() >= 2) {
    const unsigned char first = static_cast<unsigned char>(normalized[0]);
    const bool is_alpha = (first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z');
    if (is_alpha && normalized[1] == ':') invalid = true;
  }
  if (!invalid) {
    std::size_t start = 0;
    while (true) {
      const std::size_t slash = normalized.find('/', start);
      const std::string segment =
          normalized.substr(start, slash == std::string::npos ? std::string::npos : slash - start);
      if (segment.empty() || segment == "." || segment == "..") { invalid = true; break; }
      if (slash == std::string::npos) break;
      start = slash + 1;
    }
  }
  if (invalid) {
    failure->code = "TEAM_INVALID_WRITE_SCOPE";
    Json quoted((std::string(value)));  // 括号消歧义：避免 vexing parse
    failure->message = "invalid workspace-relative write scope " + quoted.dump();
    return false;
  }
  *out = std::move(normalized);
  return true;
}

/// 归一 + 去重（task-board.ts:262-264 的 writeScopes：new Set(values.map(writeScope))）。
bool NormalizeWriteScopes(const std::vector<std::string>& values,
                          std::vector<std::string>* out, TeamFailure* failure) {
  out->clear();
  for (const std::string& value : values) {
    std::string normalized;
    if (!NormalizeWriteScope(value, &normalized, failure)) return false;
    if (std::find(out->begin(), out->end(), normalized) == out->end()) {
      out->push_back(std::move(normalized));
    }
  }
  return true;
}

const TeamTaskSnapshot* FindTask(const TeamState& state, const std::string& id) {
  for (const TeamTaskSnapshot& task : state.tasks) {
    if (task.id == id) return &task;
  }
  return nullptr;
}

/// task-board.ts:241-259 的 dependencies：拒绝自依赖 / 重复 / 缺失或已删的 blocker。
bool ReadDependencies(const std::vector<std::string>& values, const TeamState& state,
                      const std::string& self_id, std::vector<std::string>* out,
                      TeamFailure* failure) {
  out->clear();
  for (const std::string& id : values) {
    if (!self_id.empty() && id == self_id) {
      failure->code = "TEAM_TASK_DEPENDENCY_CYCLE";
      failure->message = "a team task cannot block itself";
      return false;
    }
    if (std::find(out->begin(), out->end(), id) != out->end()) {
      failure->code = "TEAM_INVALID_ARGUMENT";
      failure->message = "duplicate blocker \"" + id + "\"";
      return false;
    }
    const TeamTaskSnapshot* task = FindTask(state, id);
    if (task == nullptr || task->status == TeamTaskStatus::kDeleted) {
      failure->code = "TEAM_TASK_NOT_FOUND";
      failure->message = "blocker task \"" + id + "\" not found";
      return false;
    }
    out->push_back(id);
  }
  return true;
}

/// 去掉两个可选负责人字段（task-board.ts:278-281 的 withoutOwner）。
TeamTaskSnapshot WithoutOwner(TeamTaskSnapshot task) {
  task.has_owner_id = false;
  task.owner_id.clear();
  task.has_owner_name = false;
  task.owner_name.clear();
  return task;
}

/// 任务快照 -> 事件载荷（projection.ts:29-41 的 schema 键序）。
Json TaskSnapshotJson(const TeamTaskSnapshot& task) {
  JsonObject out;
  out.emplace_back("id", Json(task.id));
  out.emplace_back("revision", Json(task.revision));
  out.emplace_back("subject", Json(task.subject));
  out.emplace_back("description", Json(task.description));
  out.emplace_back("status", Json(std::string(TeamTaskStatusName(task.status))));
  if (task.has_owner_id) out.emplace_back("ownerId", Json(task.owner_id));
  if (task.has_owner_name) out.emplace_back("ownerName", Json(task.owner_name));
  JsonArray blocked;
  blocked.reserve(task.blocked_by.size());
  for (const std::string& id : task.blocked_by) blocked.emplace_back(Json(id));
  out.emplace_back("blockedBy", Json(std::move(blocked)));
  JsonArray scopes;
  scopes.reserve(task.write_scopes.size());
  for (const std::string& scope : task.write_scopes) scopes.emplace_back(Json(scope));
  out.emplace_back("writeScopes", Json(std::move(scopes)));
  return Json(JsonObject(std::move(out)));
}

/// task-view.ts:12-14 的 scopesOverlap：按路径分量重叠（要么相等、要么一方是另一方前缀）。
bool ScopesOverlap(const std::string& left, const std::string& right) {
  return left == right ||
         (left.size() > right.size() && left.compare(0, right.size(), right) == 0 &&
          left[right.size()] == '/') ||
         (right.size() > left.size() && right.compare(0, left.size(), left) == 0 &&
          right[left.size()] == '/');
}

}  // namespace

// ---------------------------------------------------------------- 类型名

const char* TeamTaskStatusName(TeamTaskStatus status) noexcept {
  switch (status) {
    case TeamTaskStatus::kPending: return "pending";
    case TeamTaskStatus::kInProgress: return "in_progress";
    case TeamTaskStatus::kCompleted: return "completed";
    case TeamTaskStatus::kDeleted: return "deleted";
  }
  return "pending";
}

bool ParseTeamTaskStatus(std::string_view text, TeamTaskStatus* out) noexcept {
  if (text == "pending") { *out = TeamTaskStatus::kPending; return true; }
  if (text == "in_progress") { *out = TeamTaskStatus::kInProgress; return true; }
  if (text == "completed") { *out = TeamTaskStatus::kCompleted; return true; }
  if (text == "deleted") { *out = TeamTaskStatus::kDeleted; return true; }
  return false;
}

std::int64_t NowMs() {
  // 不用 <chrono>：NDK 27.2 的 libc++ <chrono> 在 Android 目标下会与 sysroot 的
  // __chrono/calendar.h 冲突（'time_point' 模板找不到），这是本机工具链的已知问题。
  // 内核其它模块（agent_ops.cc:42、actioncards/runtime.cc:15）都用同一套
  // 「直接取 epoch 毫秒」的实现，这里照同款做法，不为取一次时间引入 <chrono>。
  struct timespec ts{};
  clock_gettime(CLOCK_REALTIME, &ts);
  return static_cast<std::int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

bool EffectiveTeamEnabled(const TeamState& state) {
  return state.has_enabled ? state.enabled : kTeamDefaultEnabled;
}

TeamState EmptyTeamState() { return TeamState(); }

// ---------------------------------------------------------------- 投影折叠

void ApplyTeamEventToFold(const Json& event, std::string_view team_id, TeamState* state) {
  if (state == nullptr) return;
  const std::string type = event.get_string("type");
  // projection.ts:109-112：team/mode 先于 failure 判定 —— 模式选择在投影失败时
  // 仍然生效（README「模式选择仍可保存并生效，包括关闭 Team；投影错误持续可见」）。
  if (type == "team/mode") {
    bool enabled = false;
    const Json* data = event.find("data");
    if (data == nullptr || !DecodeTeamMode(*data, &enabled)) {
      if (state->failure.empty()) {
        state->failure = "persisted Agent Teams team/mode payload is invalid";
      }
      return;
    }
    state->has_enabled = true;
    state->enabled = enabled;
    return;
  }
  // projection.ts:113：一旦失败就冻结（含 team/task 的后续合法事件）。
  if (!state->failure.empty()) return;
  if (type != "team/task") return;
  const Json* data = event.find("data");
  if (data == nullptr) {
    state->failure = "persisted Agent Teams team/task payload is invalid";
    return;
  }
  std::string failure;
  TeamTaskSnapshot task;
  if (!DecodeTeamTaskEvent(*data, std::string(team_id), &failure, &task)) {
    if (!failure.empty()) state->failure = failure;
    return;
  }
  const std::string previous_failure = state->failure;
  ApplyTask(state, std::move(task));
  // ApplyTask 自己会写 failure；失败时保持这份（原版 catch 后 state 不变，
  // 也就是 tasks 不动 —— ApplyTask 里所有写 state 的动作都排在失败判定之后）。
  (void)previous_failure;
}

Status FoldTeamEvents(const std::vector<Json>& events, std::string_view team_id,
                      TeamState* state) {
  if (state == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "team state is null");
  *state = EmptyTeamState();
  for (const Json& event : events) ApplyTeamEventToFold(event, team_id, state);
  return Status();
}

// ---------------------------------------------------------------- 视图推导

bool TaskReady(const TeamState& state, const TeamTaskSnapshot& task) {
  for (const std::string& id : task.blocked_by) {
    const TeamTaskSnapshot* blocker = FindTask(state, id);
    if (blocker == nullptr || blocker->status != TeamTaskStatus::kCompleted) return false;
  }
  return true;
}

Json ProjectTaskViewJson(const TeamState& state, const TeamTaskSnapshot& task) {
  // 写域重叠告警（task-view.ts:36-42）：只看**兄弟**且**in_progress**的任务，
  // 文案 "write scopes overlap with <id>"，按出现顺序去重（原版是 Set）。
  std::vector<std::string> warnings;
  for (const TeamTaskSnapshot& other : state.tasks) {
    if (other.id == task.id || other.status != TeamTaskStatus::kInProgress) continue;
    bool overlap = false;
    for (const std::string& left : task.write_scopes) {
      for (const std::string& right : other.write_scopes) {
        if (ScopesOverlap(left, right)) { overlap = true; break; }
      }
      if (overlap) break;
    }
    if (!overlap) continue;
    const std::string warning = "write scopes overlap with " + other.id;
    if (std::find(warnings.begin(), warnings.end(), warning) == warnings.end()) {
      warnings.push_back(warning);
    }
  }
  JsonObject out;
  out.emplace_back("id", Json(task.id));
  out.emplace_back("revision", Json(task.revision));
  out.emplace_back("subject", Json(task.subject));
  out.emplace_back("description", Json(task.description));
  out.emplace_back("status", Json(std::string(TeamTaskStatusName(task.status))));
  JsonArray blocked;
  blocked.reserve(task.blocked_by.size());
  for (const std::string& id : task.blocked_by) blocked.emplace_back(Json(id));
  out.emplace_back("blockedBy", Json(std::move(blocked)));
  JsonArray scopes;
  scopes.reserve(task.write_scopes.size());
  for (const std::string& scope : task.write_scopes) scopes.emplace_back(Json(scope));
  out.emplace_back("writeScopes", Json(std::move(scopes)));
  if (task.has_owner_id) out.emplace_back("ownerId", Json(task.owner_id));
  if (task.has_owner_name) out.emplace_back("ownerName", Json(task.owner_name));
  out.emplace_back("ready", Json(task.status == TeamTaskStatus::kPending && TaskReady(state, task)));
  JsonArray warning_array;
  warning_array.reserve(warnings.size());
  for (const std::string& warning : warnings) warning_array.emplace_back(Json(warning));
  out.emplace_back("writeScopeWarnings", Json(std::move(warning_array)));
  return Json(JsonObject(std::move(out)));
}

Json NamedTaskViewJson(const TeamState& state, const TeamTaskSnapshot& task) {
  // tool-agent-team/src/index.ts:100-101 的 withOwnerName：剥掉 ownerId/ownerName，
  // 没有 ownerId 时原样返回（不写 owner 键）；否则追加 owner = ownerName ?? ownerId。
  Json view = ProjectTaskViewJson(state, task);
  JsonObject out;
  for (const auto& kv : view.object()) {
    if (kv.first == "ownerId" || kv.first == "ownerName") continue;
    out.emplace_back(kv.first, kv.second);
  }
  if (task.has_owner_id) {
    out.emplace_back("owner", Json(task.has_owner_name ? task.owner_name : task.owner_id));
  }
  return Json(JsonObject(std::move(out)));
}

Json TeamProjectionOf(const TeamState& state) {
  // projection.ts:178-186 的 buildTeamProjection：
  //   enabled: state.enabled === true（未保存选择时为 false）
  //   tasks:   只出未删除的任务，逐条 projectTaskView（含 ready / warnings）
  //   failure: 只有失败时才出现该键（原版是 ...failure === undefined ? {} : {failure}）
  JsonObject out;
  // 见头注释 D1：未保存选择时取部署缺省（原版此处是 state.enabled === true）。
  out.emplace_back("enabled", Json(EffectiveTeamEnabled(state)));
  JsonArray tasks;
  for (const TeamTaskSnapshot& task : state.tasks) {
    if (task.status == TeamTaskStatus::kDeleted) continue;
    tasks.push_back(ProjectTaskViewJson(state, task));
  }
  out.emplace_back("tasks", Json(std::move(tasks)));
  if (!state.failure.empty()) out.emplace_back("failure", Json(state.failure));
  return Json(JsonObject(std::move(out)));
}

// ---------------------------------------------------------------- 命令层

namespace {

/// task-board.ts:41-45 的 state()：Team 未开启时一律拒绝。
bool RequireEnabled(const TeamState& state, TeamFailure* failure) {
  if (!EffectiveTeamEnabled(state)) {
    failure->code = "TEAM_DISABLED";
    failure->message = "enable Agent Teams for this Session before using the task board";
    return false;
  }
  return true;
}

TeamOutcome Fail(const char* code, std::string message) {
  TeamOutcome outcome;
  outcome.ok = false;
  outcome.failure.code = code;
  outcome.failure.message = std::move(message);
  return outcome;
}

}  // namespace

TeamOutcome CreateTask(const TeamState& state, const TeamCreateRequest& request,
                       std::size_t max_tasks) {
  TeamOutcome outcome;
  if (!RequireEnabled(state, &outcome.failure)) return outcome;
  // task-board.ts:59-62：未删除任务数达到 maxTasks 就拒绝（失败时明确失败、不复用 id）。
  std::size_t active = 0;
  for (const TeamTaskSnapshot& task : state.tasks) {
    if (task.status != TeamTaskStatus::kDeleted) ++active;
  }
  if (active >= max_tasks) {
    return Fail("TEAM_TASK_LIMIT", "Team task limit " + std::to_string(max_tasks) + " reached");
  }
  const std::string id = "task-" + std::to_string(state.next_task_number);
  for (const TeamTaskSnapshot& task : state.tasks) {
    if (task.id == id) return Fail("TEAM_TASK_LIMIT", "Team task id space exhausted");
  }
  TeamTaskSnapshot task;
  task.id = id;
  task.revision = 1;
  if (!RequiredText(request.subject, "subject", 200, &task.subject, &outcome.failure)) {
    return outcome;
  }
  if (!RequiredText(request.description, "description", 16384, &task.description,
                    &outcome.failure)) {
    return outcome;
  }
  task.status = TeamTaskStatus::kPending;
  if (!ReadDependencies(request.blocked_by, state, std::string(), &task.blocked_by,
                        &outcome.failure)) {
    return outcome;
  }
  if (!NormalizeWriteScopes(request.write_scopes, &task.write_scopes, &outcome.failure)) {
    return outcome;
  }
  std::string graph_message;
  if (!AssertTaskGraphCandidate(state.tasks, task, &graph_message)) {
    // task-board.ts:22-26 的 TASK_GRAPH_ERROR_CODES 只能给出 missing/duplicate/cycle
    // 三类；这里是 create 的候选图（新任务没有依赖别人之外的边），missing 已在上面的
    // dependencies 拦掉，所以只剩 duplicate/cycle 两种，都归到 INVALID_ARGUMENT。
    return Fail("TEAM_INVALID_ARGUMENT", std::move(graph_message));
  }
  outcome.ok = true;
  outcome.task = std::move(task);
  return outcome;
}

TeamOutcome GetTask(const TeamState& state, const std::string& task_id) {
  TeamOutcome outcome;
  if (!RequireEnabled(state, &outcome.failure)) return outcome;
  const TeamTaskSnapshot* task = FindTask(state, task_id);
  if (task == nullptr) {
    return Fail("TEAM_TASK_NOT_FOUND", "team task \"" + task_id + "\" not found");
  }
  outcome.ok = true;
  outcome.task = *task;
  return outcome;
}

std::vector<TeamTaskSnapshot> ListTasks(const TeamState& state, TeamFailure* failure) {
  std::vector<TeamTaskSnapshot> out;
  if (!RequireEnabled(state, failure)) return out;
  for (const TeamTaskSnapshot& task : state.tasks) {
    if (task.status == TeamTaskStatus::kDeleted) continue;
    out.push_back(task);
  }
  return out;
}

TeamOutcome UpdateTask(const TeamState& state, const TeamUpdateRequest& request,
                       bool caller_is_root, const std::string& caller_id) {
  TeamOutcome outcome;
  if (!RequireEnabled(state, &outcome.failure)) return outcome;
  const TeamTaskSnapshot* current = FindTask(state, request.task_id);
  if (current == nullptr) {
    return Fail("TEAM_TASK_NOT_FOUND", "team task \"" + request.task_id + "\" not found");
  }
  if (current->revision != request.expected_revision) {
    return Fail("TEAM_TASK_STALE_REVISION",
                "stale team task \"" + current->id + "\" revision " +
                    std::to_string(request.expected_revision) +
                    "; current revision is " + std::to_string(current->revision));
  }
  if (current->status == TeamTaskStatus::kDeleted) {
    return Fail("TEAM_TASK_DELETED", "team task \"" + current->id + "\" is deleted");
  }
  // task-board.ts:135-139：Lead 或当前 owner 才有修改权。
  const bool lead = caller_is_root;
  const bool owner = current->has_owner_id && current->owner_id == caller_id;
  const bool authorized = lead || owner;

  TeamTaskSnapshot next = *current;
  const std::string& action = request.action;
  if (action == "claim") {
    if (current->has_owner_id && current->owner_id != caller_id) {
      return Fail("TEAM_TASK_ALREADY_CLAIMED",
                  "team task \"" + current->id + "\" is owned by another member");
    }
    if (current->status != TeamTaskStatus::kPending || !TaskReady(state, *current)) {
      return Fail("TEAM_TASK_BLOCKED",
                  "team task \"" + current->id + "\" is not ready to claim");
    }
    next = WithoutOwner(*current);
    next.status = TeamTaskStatus::kInProgress;
    next.has_owner_id = true;
    next.owner_id = caller_id;
    // 见头注释 D2：本内核没有 agent 名称服务，恒走「name === caller.id」那一支
    // （原版此时**不写** ownerName）。
  } else if (action == "release") {
    if (!authorized) {
      return Fail("TEAM_TASK_UNAUTHORIZED", "task mutation requires its owner or Team Lead");
    }
    if (current->status != TeamTaskStatus::kInProgress) {
      return Fail("TEAM_TASK_INVALID_TRANSITION", "only an in-progress task can be released");
    }
    next = WithoutOwner(*current);
    next.status = TeamTaskStatus::kPending;
  } else if (action == "edit") {
    if (!authorized) {
      return Fail("TEAM_TASK_UNAUTHORIZED", "task mutation requires its owner or Team Lead");
    }
    if (!request.has_subject && !request.has_description && !request.has_write_scopes) {
      return Fail("TEAM_INVALID_ARGUMENT",
                  "task edit requires subject, description, or write_scopes");
    }
    next = *current;
    if (request.has_subject &&
        !RequiredText(request.subject, "subject", 200, &next.subject, &outcome.failure)) {
      return outcome;
    }
    if (request.has_description && !RequiredText(request.description, "description", 16384,
                                                &next.description, &outcome.failure)) {
      return outcome;
    }
    if (request.has_write_scopes &&
        !NormalizeWriteScopes(request.write_scopes, &next.write_scopes, &outcome.failure)) {
      return outcome;
    }
  } else if (action == "set_dependencies") {
    if (!authorized) {
      return Fail("TEAM_TASK_UNAUTHORIZED", "task mutation requires its owner or Team Lead");
    }
    if (!request.has_blocked_by) {
      return Fail("TEAM_INVALID_ARGUMENT", "set_dependencies requires blocked_by");
    }
    next = *current;
    if (!ReadDependencies(request.blocked_by, state, current->id, &next.blocked_by,
                          &outcome.failure)) {
      return outcome;
    }
  } else if (action == "complete") {
    if (!authorized) {
      return Fail("TEAM_TASK_UNAUTHORIZED", "task mutation requires its owner or Team Lead");
    }
    if (current->status != TeamTaskStatus::kInProgress) {
      return Fail("TEAM_TASK_INVALID_TRANSITION", "only an in-progress task can complete");
    }
    next = *current;
    next.status = TeamTaskStatus::kCompleted;
  } else if (action == "reopen") {
    if (!authorized) {
      return Fail("TEAM_TASK_UNAUTHORIZED", "task mutation requires its owner or Team Lead");
    }
    if (current->status != TeamTaskStatus::kCompleted) {
      return Fail("TEAM_TASK_INVALID_TRANSITION", "only a completed task can reopen");
    }
    next = WithoutOwner(*current);
    next.status = TeamTaskStatus::kPending;
  } else if (action == "reassign") {
    if (!lead) {
      return Fail("TEAM_LEAD_REQUIRED", "only the Team Lead can reassign tasks");
    }
    if (current->status != TeamTaskStatus::kPending &&
        current->status != TeamTaskStatus::kInProgress) {
      return Fail("TEAM_TASK_INVALID_TRANSITION",
                  "only a pending or in-progress task can be reassigned");
    }
    if (!request.has_owner) {
      next = WithoutOwner(*current);
      next.status = TeamTaskStatus::kPending;
    } else {
      if (!TaskReady(state, *current)) {
        return Fail("TEAM_TASK_BLOCKED", "team task \"" + current->id + "\" is blocked");
      }
      // task-board.ts:232-238 的 resolveAssignee：只接受根本身或可继续后代。
      // 本内核没有 subagent 树（见头注释 D2），所以只有 caller_id 自己可解析。
      if (request.owner != caller_id) {
        return Fail("TEAM_MEMBER_NOT_FOUND",
                    "agent \"" + request.owner +
                        "\" is not a continuable descendant of this task board's root");
      }
      next = WithoutOwner(*current);
      next.status = TeamTaskStatus::kInProgress;
      next.has_owner_id = true;
      next.owner_id = request.owner;
    }
  } else if (action == "delete") {
    if (!authorized) {
      return Fail("TEAM_TASK_UNAUTHORIZED", "task mutation requires its owner or Team Lead");
    }
    // task-board.ts:206-210：仍有别人依赖它时不许删。
    for (const TeamTaskSnapshot& task : state.tasks) {
      if (task.status == TeamTaskStatus::kDeleted || task.id == current->id) continue;
      if (std::find(task.blocked_by.begin(), task.blocked_by.end(), current->id) !=
          task.blocked_by.end()) {
        return Fail("TEAM_TASK_HAS_DEPENDENTS",
                    "team task \"" + current->id + "\" still blocks \"" + task.id + "\"");
      }
    }
    next = *current;
    next.status = TeamTaskStatus::kDeleted;
  } else {
    return Fail("TEAM_INVALID_ARGUMENT", "unsupported task action " + action);
  }

  TeamTaskSnapshot committed = next;
  committed.revision = current->revision + 1;
  std::string graph_message;
  if (!AssertTaskGraphCandidate(state.tasks, committed, &graph_message)) {
    // task-board.ts:267-275：把共享图校验映射成稳定码（missing/duplicate/cycle）。
    return Fail("TEAM_TASK_DEPENDENCY_CYCLE", std::move(graph_message));
  }
  outcome.ok = true;
  outcome.task = std::move(committed);
  return outcome;
}

Json TeamTaskEventDataJson(std::string_view team_id, const TeamTaskSnapshot& task) {
  // projection.ts:48-52 的 teamTaskEventSchema：{version: literal(2), teamId, task}，strict。
  JsonObject out;
  out.emplace_back("version", Json(std::int64_t{2}));
  out.emplace_back("teamId", Json(std::string(team_id)));
  out.emplace_back("task", TaskSnapshotJson(task));
  return Json(JsonObject(std::move(out)));
}

Json TeamModeEventDataJson(bool enabled) {
  // types.ts:177 的 'team/mode': { enabled: boolean }。
  return Json(JsonObject{{"enabled", Json(enabled)}});
}

ErrorCode TeamFailureToErrorCode(const std::string& code) {
  // 本内核的 Status 只有 ErrorCode 枚举（原版是带字符串 code 的 HarnessError）。
  // 映射原则："没有权限/前置条件不满足" -> kForbidden；"参数或状态冲突" ->
  // kArgumentsInvalid；"找不到" -> kNotFound。原版码原样进 details（见工具层）。
  if (code == "TEAM_DISABLED" || code == "TEAM_TASK_UNAUTHORIZED" ||
      code == "TEAM_LEAD_REQUIRED" || code == "TEAM_TASK_ALREADY_CLAIMED") {
    return ErrorCode::kForbidden;
  }
  if (code == "TEAM_TASK_NOT_FOUND" || code == "TEAM_TASK_DELETED" ||
      code == "TEAM_MEMBER_NOT_FOUND") {
    return ErrorCode::kNotFound;
  }
  return ErrorCode::kArgumentsInvalid;
}

}  // namespace dsh::team
