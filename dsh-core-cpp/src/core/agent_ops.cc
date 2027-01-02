// SPDX-License-Identifier: Apache-2.0
// src/core/agent_ops.cc —— 目标（goal）与后台作业（job）端点。
//
// 两件事在原版分属两个包，本文件把它们收在一处，因为两者都只是「会话级
// 小状态 + 一张表」，没有自己的后台线程：
//   * 目标：packages/goal/goal/src/index.ts（Remote('get') 279、create 306/646、
//     edit 332、pause 355、resume 367、clear 436；默认轮次上限 256 在 241）。
//   * 作业：packages/api/job-controller/src/index.ts（list 流式、kill 一元），
//     wire 形状取自 packages/jobs/jobs/src/view.ts 的 JobView。
//
// 与其它 core 端点一样，这里只做「校验 args -> 改状态 -> 包形状」，不碰 socket。
//
// 目标的状态**存在会话事件流里**（'goal/change' 事件），不再存 goals.json；
// 折叠规则在 src/session/goal_fold.cc（逐条照 dsh-goal/src/fold.ts 移植）。
// goals.json 现在只剩一个用途：把升级前的旧记录迁移成一条基线事件。
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <map>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/pluginhost/event_bus.h"
#include "dsh/session/goal_fold.h"
#include "dsh/session/store.h"
#include "dsh/tools/jobs_tool.h"
#include "dsh/tools/shell.h"

namespace dsh {
namespace {

namespace fs = std::filesystem;

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

// u8string 在各平台都是 UTF-8，用它做 path <-> string 的桥，避免 Windows 上
// 掉进 ANSI 代码页（home 目录含中文就会直接坏掉）。
std::string ToUtf8(const fs::path& path) {
  const std::u8string text = path.u8string();
  return std::string(reinterpret_cast<const char*>(text.data()), text.size());
}

fs::path FromUtf8(const std::string& text) {
  if (text.empty()) return fs::path();
  const auto* data = reinterpret_cast<const char8_t*>(text.data());
  return fs::path(std::u8string(data, text.size()));
}

bool IsSpace(unsigned char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

// 目标正文的「非空」是 trim 后判定（原版 resolveObjective 先 trim 再判空，
// index.ts:204-209），客户端随手输空格不能变成一条空目标。
std::string Trim(std::string_view text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && IsSpace(static_cast<unsigned char>(text[begin]))) ++begin;
  while (end > begin && IsSpace(static_cast<unsigned char>(text[end - 1]))) --end;
  return std::string(text.substr(begin, end - begin));
}

// ------------------------------------------------------------------ 目标
//
// **目标的状态在会话日志里，不在旁路文件里。**
//
// 原版是事件溯源的：每次目标变更 append 一条 'goal/change' 事件（完整快照或
// clear 墓碑），当前目标由日志折叠出来（dsh-goal/src/index.ts:607-625 的 commit ->
// session.append('goal/change', change)；严格折叠在 src/fold.ts:313-348；本内核的
// 纯折叠实现在 dsh/session/goal_fold.h 与 src/session/goal_fold.cc）。
//
// 本文件原先把它降级成一个静态表 $DSH_HOME/goals.json。后果（审计 A6 的 G2/G3）：
//   * 会话导出/搬移（bridge/import 只搬 jsonl）不带目标，换设备目标消失；
//   * 无法回放「目标何时被改成什么」；
//   * 与客户端投影（'goal' 键，types.ts:128-138）对不上，Web 插件 dsh-client-ui-goal
//     永远读不到目标。
//
// 现在改成：
//   * 读：折叠该会话的事件流（含引擎内存里尚未落盘的 pending 事件）；
//   * 写：向该会话 append 一条 'goal/change'；
//   * goals.json 只作为**升级前的输入**：第一次读到某个会话的目标时，把旧记录写成
//     一条「基线 create」（goal_fold.h 的偏差 D1），然后把该记录从文件里删掉。
//     文件不再被写入新状态 —— 两份真相必然漂移，这里只留一份。
//
// 已知的行为差异（如实记录，不要当成已对齐）：
//   * 空白会话（还没有任何对话内容）上的 goal/change **会立刻物化落盘**
//     （task-94 修复）：AppendEvent 现在只把 session/title、session/archive 这两种
//     装饰事件暂存进 pending_wire_events，goal/change 属 durable 事件，直接触发
//     「写 header -> 补写 pending -> 写自己」的物化路径。所以
//     「新建会话 -> 设目标 -> 不发消息 -> 重启」目标仍在（探针 tools/blank_goal_probe.cc
//     D1-D3 实测通过）。
//     **遗留的用户可见限制**：这种会话的 blank 位不会因 goal/change 而清
//     （原版同样如此，dsh-api-session-controller/src/list.ts:51 只有 turn/start 清
//     blank），所以它仍然被 session/list 的 blank 过滤挡住（endpoints.cc:463-491），
//     重启后侧栏不会出现这一行。目标本身不丢（知道 sessionId 就能读回），
//     但用户在界面上要先点进那个会话才看得到目标条。服务端不过滤 blank 是
//     A1 审计的 P1 第 8 条，属另一个改动。
//   * 端点仍然只收 {sessionId}，没有原版的 GoalRef CAS（index.ts:458-468 的
//     expectCurrent）：那属于审计 G5，是另一个改动，这里不顺手改 wire 形状，
//     以免打断已经在跑的 Flutter 客户端。

/// 轮次上限的部署默认值（原版 Config.defaultMaxGoalRounds = 256，index.ts:240-241）。
constexpr std::int64_t kDefaultMaxGoalRounds = 256;

/// goals.json 的读-改-写要串行（迁移是一次性写，但可能与并发读撞上）。
std::mutex g_goals_mu;

/// 目标域错误。ErrorCode 里没有 goal/* 码位，沿用 schedule 的做法把稳定子码
/// 写进 message 前缀并放进 details.code，客户端按子码判别（原版是
/// GoalError.code，goal/src/runtime.ts:14-27 与 domain.ts:92-102）。
Status GoalRejected(const char* code, std::string detail) {
  Json details(JsonObject{});
  details["code"] = Json(std::string(code));
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       std::string("goal/input-invalid: ") + code + ": " + detail,
                       details.dump());
}

/// @returns <home>/goals.json；home 为空时退化成当前目录，保证落盘不丢。
std::string GoalsFilePath(const std::string& home_dir) {
  if (home_dir.empty()) return std::string("goals.json");
  fs::path path = FromUtf8(home_dir);
  path /= "goals.json";
  return ToUtf8(path);
}

/// 读 goals.json（**只用于迁移旧安装**）；文件不存在视为「没有旧目标」。
/// @param goals 输出：sessionId -> 旧目标记录对象。
Status LoadGoals(const std::string& file_path, Json* goals) {
  *goals = Json(JsonObject{});
  const fs::path source = FromUtf8(file_path);
  std::ifstream stream(source, std::ios::binary);
  if (!stream) {
    std::error_code ec;
    const bool exists = fs::exists(source, ec);
    if (!ec && !exists) return Status();
    return Status::Error(ErrorCode::kIo, "cannot open '" + file_path + "'");
  }
  const std::string text((std::istreambuf_iterator<char>(stream)),
                         std::istreambuf_iterator<char>());
  if (stream.bad()) {
    return Status::Error(ErrorCode::kIo, "cannot read '" + file_path + "'");
  }
  Json document;
  Status status = Json::Parse(text, &document);
  if (!status.ok()) return status;
  if (!document.is_object()) {
    return Status::Error(ErrorCode::kParse,
                         "goals file is not a JSON object: '" + file_path + "'");
  }
  const Json* records = document.find("goals");
  if (records == nullptr || records->is_null()) return Status();
  if (!records->is_object()) {
    return Status::Error(ErrorCode::kParse,
                         "goals file has a non-object 'goals': '" + file_path + "'");
  }
  *goals = *records;
  return Status();
}

/// 原子写 goals.json：先写 .tmp 再改名，进程中途被杀不会留下半个 JSON。
Status SaveGoals(const std::string& file_path, const Json& goals) {
  JsonObject root;
  root.reserve(2);
  root.emplace_back("version", Json(std::int64_t{1}));
  root.emplace_back("goals", goals);
  const std::string text = Json(std::move(root)).dump();

  const fs::path target = FromUtf8(file_path);
  std::error_code ec;
  if (target.has_parent_path()) {
    fs::create_directories(target.parent_path(), ec);
    if (ec) {
      return Status::Error(ErrorCode::kIo,
                           "cannot create goal directory: " + ec.message());
    }
  }
  fs::path temporary = target;
  temporary += ".tmp";
  {
    std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
    if (!stream) {
      return Status::Error(ErrorCode::kIo,
                           "cannot open temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.write(text.data(), static_cast<std::streamsize>(text.size()));
    stream.flush();
    if (!stream) {
      stream.close();
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot write temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.close();
    if (stream.fail()) {
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot flush temporary file: '" + ToUtf8(temporary) + "'");
    }
  }
  ec.clear();
  fs::rename(temporary, target, ec);
  if (ec) {
    // Windows 的 rename 不覆盖已存在文件：先删目标再改名（与 settings/schedule 一致）。
    ec.clear();
    fs::remove(target, ec);
    ec.clear();
    fs::rename(temporary, target, ec);
    if (ec) {
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot replace '" + file_path + "': " + ec.message());
    }
  }
  return Status();
}

// ---------------------------------------- 目标的事件流：读（折叠）与写（append）
//
// 目标的唯一真源是会话事件流，而事件流有两个来源：磁盘上的 jsonl（已落盘）与
// Engine::SessionRuntime::pending_wire_events（空白会话上还没落盘的那几条）。
// 端点必须把两者按顺序拼起来才算「这个会话的完整日志」，所以读侧不能只读文件。
// 但 pending 与 AppendEvent 都是 Engine 的私有成员，只有 Engine 的成员函数碰得到，
// 于是这里定义一对回调，由每个端点在成员函数里就地构造。
struct GoalEventIo {
  /// 读出该会话的全部事件（磁盘 + 内存 pending，按发生顺序）。
  std::function<Status(std::vector<Json>*)> read;
  /// 追加一条事件（由 Engine 负责 seq、落盘、广播、折叠）。
  std::function<Status(const Json&)> append;
};

/// 在 Engine 的成员函数里构造事件读写通道。
///
/// 为什么是宏而不是普通函数：read 要碰 Engine::store_ 与 SessionRuntime::
/// pending_wire_events、append 要调私有的 Engine::AppendEvent，这些都是成员私有
/// 状态；写成自由函数就得给 Engine 加 friend 或把它整段搬出 engine.h（engine.h
/// 不在本任务的写范围内）。宏展开在成员函数体内，天然有访问权，也不会污染头文件。
///
/// 读顺序必须与 AppendEvent 的补写顺序一致：pending 里的就是「还没落盘的那几条」，
/// 一旦会话产生内容事件，AppendEvent 会先把 pending 按原顺序补写再写新的，所以
/// 「磁盘全部 + pending 全部」正好等于真实事件顺序。
#define DSH_GOAL_EVENT_IO(engine_ptr, sid, variable)                       \
  GoalEventIo variable;                                                    \
  variable.read = [engine_ptr, sid](std::vector<Json>* out) -> Status {     \
    out->clear();                                                          \
    SessionRuntime* runtime = (engine_ptr)->FindSession(sid);              \
    std::vector<Json> persisted;                                           \
    const Status read = (engine_ptr)->store_->ReadAll(sid, &persisted);    \
    /* ReadAll 已经跳过首行 header（store.cc 的首行判定），所以这里只有事件。 */ \
    if (read.ok()) {                                                       \
      out->insert(out->end(), persisted.begin(), persisted.end());        \
    } else if (read.code() == ErrorCode::kIo) {                            \
      return read;                                                         \
    }                                                                      \
    if (runtime != nullptr) {                                              \
      out->insert(out->end(), runtime->pending_wire_events.begin(),        \
                   runtime->pending_wire_events.end());                    \
    }                                                                      \
    return Status();                                                       \
  };                                                                       \
  variable.append = [engine_ptr, sid](const Json& event) -> Status {       \
    SessionRuntime* runtime = (engine_ptr)->FindSession(sid);              \
    if (runtime == nullptr) {                                              \
      return Status::Error(ErrorCode::kSessionNotFound,                    \
                           "no such session: " + sid);                    \
    }                                                                      \
    SessionEvent ev;                                                       \
    ev.type = event.get_string("type");                                    \
    ev.time = NowMs();                                                     \
    const Json* data = event.find("data");                                 \
    ev.data = (data != nullptr) ? *data : Json(JsonObject{});              \
    {                                                                      \
      const std::lock_guard<std::mutex> lock((engine_ptr)->mu_);           \
      ev.seq = runtime->folder.cursor() + 1;                               \
      (engine_ptr)->AppendEvent(runtime, std::move(ev));                   \
    }                                                                      \
    (engine_ptr)->FlushDeferredSends();                                    \
    return Status();                                                       \
  }

// ---------------------------------------------- 会话日志定位（读磁盘 jsonl）

/// 找到某个会话的 jsonl 文件。
///
/// 会话目录布局是 <home>/sessions/--<消毒 cwd>--/<session>.jsonl（store.cc:101-109），
/// 而目标端点只拿得到 sessionId —— 不知道它属于哪个工作区目录，所以要枚举
/// sessions/ 下的一层子目录按文件名找。子目录数量 = 用过的 cwd 数量，通常个位数，
/// 一次目录遍历的代价远小于「目标读错/读不到」的代价。
/// @param out_path 成功时写入路径（UTF-8）。
/// @returns 找到为 true；session id 非法或没有该文件为 false。
bool FindSessionLogPath(const std::string& home_dir, const std::string& session_id,
                        std::string* out_path) {
  if (out_path == nullptr || session_id.empty()) return false;
  // 文件名安全栅栏：session id 来自 wire，不能让它拼出 ../。
  if (!SessionStore::IsValidSessionId(session_id)) return false;
  fs::path root = FromUtf8(home_dir.empty() ? std::string(".") : home_dir);
  root /= "sessions";
  std::error_code ec;
  if (!fs::is_directory(root, ec)) return false;
  const std::string file_name = session_id + ".jsonl";
  for (fs::directory_iterator it(root, ec), end; !ec && it != end; it.increment(ec)) {
    std::error_code inner;
    if (!it->is_directory(inner)) continue;
    const fs::path candidate = it->path() / FromUtf8(file_name);
    if (fs::exists(candidate, inner)) {
      *out_path = ToUtf8(candidate);
      return true;
    }
  }
  return false;
}

/// 读出该会话的全部事件（逐行解析，坏行跳过 —— 与 SessionStore::ReadAll 同口径）。
/// 文件不存在不是错误：返回空列表（会话可能还没产生内容）。
Status ReadSessionLog(const std::string& home_dir, const std::string& session_id,
                      std::vector<Json>* events) {
  events->clear();
  std::string path;
  if (!FindSessionLogPath(home_dir, session_id, &path)) return Status();
  std::ifstream stream(FromUtf8(path), std::ios::binary);
  if (!stream) return Status();
  std::string line;
  while (std::getline(stream, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty()) continue;
    Json value;
    if (!Json::Parse(line, &value).ok()) continue;  // 坏行（断电半行）跳过
    if (!value.is_object()) continue;
    events->push_back(std::move(value));
  }
  return Status();
}

// 迁移用的三个助手定义在本文件稍后（它们只服务于"把旧 goals.json 写进日志"），
// 读路径先用它们，所以在这里前置声明。
bool LegacyRecordToBaselineChange(const Json& record, Json* change);
Status RemoveLegacyGoal(const std::string& home_dir, const std::string& session_id);
Status ReadLegacyGoal(const std::string& home_dir, const std::string& session_id,
                      Json* record, bool* found);

/// 折叠一条事件流（失败 = 日志里有坏掉的 goal 事件，必须报错而不是当成空目标）。
Status FoldGoalEventStream(const std::vector<Json>& events, GoalFoldState* state) {
  return FoldGoalEvents(events, state);
}

/// 只读折叠：直接读磁盘 jsonl 后折叠（会话日志定位见 FindSessionLogPath）。
///
/// 只给 engine.cc 的续跑驱动用：它每轮末尾调一次，只关心「已落盘」的目标状态。
/// 空白会话上还没落盘的目标事件不在其中，但那种会话本来也跑不了续跑（没有 turn）。
/// 端点自己走 LoadGoalState（磁盘 + pending + 旧文件迁移），两者不要混用。
Status LoadGoalFold(const std::string& home_dir, const std::string& session_id,
                    GoalFoldState* state) {
  std::vector<Json> events;
  const Status read = ReadSessionLog(home_dir, session_id, &events);
  if (!read.ok()) return read;
  return FoldGoalEventStream(events, state);
}

/// 读折叠结果：日志事件 + 升级前遗留的 goals.json 基线迁移。
///
/// 迁移只在「日志里还没有任何目标」且「goals.json 里有这个会话的记录」时发生：
/// 把旧记录写成一条 goal/change(create) 追加进日志，成功后再从文件里删掉。
/// 这样旧安装升级后第一次打开会话就能看到原目标，之后的一切都在日志里。
/// @param io 事件读写通道。
/// @param home_dir 用于定位 goals.json（仅迁移用）。
/// @param session_id 会话 id。
/// @param state 输出：折叠结果。
Status LoadGoalState(const GoalEventIo& io, const std::string& home_dir,
                     const std::string& session_id, GoalFoldState* state) {
  std::vector<Json> events;
  Status status = io.read(&events);
  if (!status.ok()) return status;
  status = FoldGoalEventStream(events, state);
  if (!status.ok()) return status;
  if (state->has_goal || state->saw_change) return Status();  // 已在事件流里，不迁移

  Json legacy;
  bool found = false;
  status = ReadLegacyGoal(home_dir, session_id, &legacy, &found);
  if (!status.ok() || !found) return status;
  Json change;
  if (!LegacyRecordToBaselineChange(legacy, &change)) {
    // 坏到无法迁移的旧记录：删掉并在日志里留不下任何东西，直接当没有目标。
    (void)RemoveLegacyGoal(home_dir, session_id);
    return Status();
  }
  Json event(JsonObject{});
  event["type"] = Json(std::string("goal/change"));
  event["data"] = change;
  status = io.append(event);
  if (!status.ok()) return status;
  status = ApplyGoalEventToFold(event, state);
  if (!status.ok()) return status;
  // 迁移成功、日志里已经有了这条基线，旧记录就没用了：删掉它，避免"文件里还留着
  // 一份更旧的副本"造成两份真相（下次读到日志会以日志为准，但文件会越积越旧）。
  (void)RemoveLegacyGoal(home_dir, session_id);
  return Status();
}

/// 一条目标记录的进程内激活状态：**直接复用** goal_fold.cc 的判定。
///
/// 原版把它存在进程内（index.ts:485-514 的 setActivation），由 create/resume 置
/// armed、pause/complete/block/agent-error/轮次耗尽置 disarmed。本内核没有那份
/// 运行时状态，改为从折叠结果推导同一个判据（GoalActivationOf，
/// goal_fold.h 里有完整对照），这里只是转发，避免两处规则漂移。
const char* ActivationFor(const GoalFoldState& state) {
  return GoalActivationOf(state);
}

/// 折叠结果 -> wire 视图（原版 GoalView：types.ts:89-99，共 10 个字段）。
/// 字段构成与"没有目标时给 null"的口径都在 GoalViewOf 里（goal_fold.cc）。
Json GoalViewJson(const GoalFoldState& state) {
  return GoalViewOf(state, GoalActivationOf(state));
}

// ------------------------------------------ 旧 goals.json -> 基线 goal/change
//
// 升级前装过的 App 里，目标只存在于 goals.json。第一次读到某会话的目标时把它
// 转成一条 goal/change（operation=create），追加进日志后从文件里删掉 —— 之后的
// 读写全在日志里。字段对照（旧记录 -> 事件）：
//   id            -> goal.id（缺失则生成 goal-<uuid>）
//   revision      -> goal.revision（缺失按 1；旧内核每次写 +1，语义一致）
//   objective     -> goal.objective（trim 后必须非空，否则整条丢弃）
//   phase         -> goal.phase（blocked 但缺合法 blockedReason 时降级 paused）
//   maxGoalRounds -> goal.maxGoalRounds（缺失按 256）
//   roundsStarted -> change.roundsStarted（缺失按 0）
//   createdAt     -> change.createdAt（缺失按 updatedAt / now）
//   updatedAt     -> change.updatedAt（缺失按 createdAt）
/// @returns 造出合法基线变更时为 true；记录坏到无法迁移时为 false（丢弃）。
bool LegacyRecordToBaselineChange(const Json& record, Json* change) {
  const std::string objective = Trim(record.get_string("objective"));
  if (objective.empty()) return false;
  std::string id = record.get_string("id");
  if (id.empty()) id = "goal-" + RandomUuidV4();
  std::int64_t revision = record.get_int64("revision", 1);
  if (revision < 1) revision = 1;
  std::int64_t max_rounds = record.get_int64("maxGoalRounds", kDefaultMaxGoalRounds);
  if (max_rounds < 1) max_rounds = kDefaultMaxGoalRounds;
  std::int64_t rounds = record.get_int64("roundsStarted", 0);
  if (rounds < 0) rounds = 0;
  const std::int64_t now = NowMs();
  std::int64_t created = record.get_int64("createdAt", 0);
  std::int64_t updated = record.get_int64("updatedAt", 0);
  if (created <= 0) created = updated > 0 ? updated : now;
  if (updated < created) updated = created;

  std::string phase = record.get_string("phase");
  if (phase != "active" && phase != "paused" && phase != "complete" &&
      phase != "blocked") {
    phase = "paused";  // 未知阶段一律当成「暂停」，绝不让它自动续跑
  }
  JsonObject snapshot;
  snapshot.emplace_back("id", Json(id));
  snapshot.emplace_back("revision", Json(revision));
  snapshot.emplace_back("objective", Json(objective));
  if (phase == "blocked") {
    const Json* reason = record.find("blockedReason");
    if (reason != nullptr && reason->is_object() &&
        reason->get_string("code") == "round-limit" &&
        !Trim(reason->get_string("message")).empty()) {
      JsonObject blocked;
      blocked.emplace_back("code", Json(std::string("round-limit")));
      blocked.emplace_back("message", Json(Trim(reason->get_string("message"))));
      snapshot.emplace_back("phase", Json(phase));
      snapshot.emplace_back("maxGoalRounds", Json(max_rounds));
      snapshot.emplace_back("blockedReason", Json(JsonObject(std::move(blocked))));
    } else {
      // 旧内核从不写 blockedReason（旧实现只有 active/paused），所以这里降级成
      // paused：语义上「不再自动跑」，且不伪造一个 reason。
      snapshot.emplace_back("phase", Json(std::string("paused")));
      snapshot.emplace_back("maxGoalRounds", Json(max_rounds));
    }
  } else {
    snapshot.emplace_back("phase", Json(phase));
    snapshot.emplace_back("maxGoalRounds", Json(max_rounds));
  }

  JsonObject out;
  out.emplace_back("kind", Json(std::string("goal/change")));
  out.emplace_back("version", Json(std::int64_t{1}));
  out.emplace_back("operation", Json(std::string("create")));
  out.emplace_back("goal", Json(JsonObject(std::move(snapshot))));
  out.emplace_back("roundsStarted", Json(rounds));
  out.emplace_back("createdAt", Json(created));
  out.emplace_back("updatedAt", Json(updated));
  *change = Json(JsonObject(std::move(out)));
  return true;
}

/// 从 goals.json 里删掉某会话的旧记录（迁移完成后调）。
Status RemoveLegacyGoal(const std::string& home_dir, const std::string& session_id) {
  const std::string file_path = GoalsFilePath(home_dir);
  const std::lock_guard<std::mutex> lock(g_goals_mu);
  Json goals;
  const Status status = LoadGoals(file_path, &goals);
  if (!status.ok()) return status;
  if (goals.find(session_id) == nullptr) return Status();
  JsonObject kept;
  kept.reserve(goals.object().size());
  for (const auto& kv : goals.object()) {
    if (kv.first == session_id) continue;
    kept.emplace_back(kv.first, kv.second);
  }
  return SaveGoals(file_path, Json(std::move(kept)));
}

/// 读旧记录（没有该会话时 *found=false）。
Status ReadLegacyGoal(const std::string& home_dir, const std::string& session_id,
                      Json* record, bool* found) {
  *found = false;
  const std::lock_guard<std::mutex> lock(g_goals_mu);
  Json goals;
  const Status status = LoadGoals(GoalsFilePath(home_dir), &goals);
  if (!status.ok()) return status;
  const Json* current = goals.find(session_id);
  if (current == nullptr) return Status();
  *record = *current;
  *found = true;
  return Status();
}

/// 一次目标变更的两条通知：`goal/activation-changed` 与 `goal/changed`。
///
/// 原版在 commit 里发两条不同的东西，语义不同、形状不同，不能互相顶替：
///
///   1. `goal/activation-changed`（domain.ts:140-148 的 GoalActivationChanged）
///      载荷 {sessionId, goal?:{id,revision,activation}}。**进程内激活态**变化，
///      由 setActivation（index.ts:497-514）在真的变了时才发（同一值不重发）。
///      它是原版 ui-goal 订阅的那条（activation-source.ts:125 的
///      subscribeActivation -> ctx.remote.$on('goal/activation-changed')），
///      也在 api-remotes 的转发白名单里（remote-events.ts:40）。
///
///   2. `goal/changed`（domain.ts:84-115 的 GoalChanged）
///      载荷 {operation, ref, goal?}：**每次 durable 变更后**都发，operation 是
///      七个动词之一，ref 是这次变更后的 {id,revision}（goalChangeRef，
///      fold.ts:260-264：clear 取 cleared，其余取 goal 自己的 id+revision），
///      goal 是 GoalView（clear 时缺省）。触发点唯一：commit（index.ts:607-625
///      的 append 之后 append 事件 -> 重读投影 -> emit）。
///
/// 本内核此前只发 (1)，把 (2) 当成「不许顺便推」的东西 —— 那是把「不要用
/// activation 的形状去凑 GoalChanged 的载荷」误读成了「不要发 goal/changed」。
/// 两者形状本来就不同，各发各的即可。缺 (2) 的后果：goal-round-driver 靠
/// `ctx.on('goal/changed')` 重启驱动（dsh-goal-round-driver/src/index.ts:302-313），
/// 插件侧也靠它知道「目标被改了」。
///
/// 线程：调用点已经 append 完事件并释放了锁；本函数只入队，不同步跑 JS
/// （见 event_bus.h：同步派发会在插件反向回调时自锁）。
/// @param session_id 会话 id（不参与两条载荷，只用于客户端 dataChanged 定位）。
/// @param state 本次变更**之后**的折叠结果（视图与 lastRef 都从这里取）。
/// @param operation 本次变更的 verb（create/edit/pause/resume/complete/block/clear）。
void PublishGoalChanged(const std::string& session_id, const GoalFoldState& state,
                        const std::string& operation) {
  Json payload(JsonObject{});
  payload["sessionId"] = Json(session_id);
  if (state.has_goal) {
    Json goal(JsonObject{});
    goal["id"] = Json(state.goal.get_string("id"));
    goal["revision"] = Json(state.goal.get_int64("revision", 1));
    const std::string activation = ActivationFor(state);
    goal["activation"] = Json(activation == "armed" ? std::string("armed")
                                                    : std::string("disarmed"));
    payload["goal"] = std::move(goal);
  }
  pluginhost::BroadcastPluginEvent("goal/activation-changed", payload.dump());

  // ---- goal/changed：每次 durable 变更都发（原版 commit，index.ts:607-625）----
  //
  // 载荷字段与顺序照 GoalChanged（domain.ts:84-90）：
  //   operation  verb 本身；
  //   ref        这次变更后的 GoalRef（取折叠结果的 lastRef：clear 时是墓碑
  //              {id, revision+1}，其它是快照自己的 id+revision，见 fold.ts:260-264）；
  //   goal       GoalView；clear 之后没有当前目标，字段**缺省**（不是 null ——
  //              原版是条件展开，没有目标时根本不写这个键）。
  //
  // 与 activation-changed 是两条不同名字的事件，各发各的：前者是进程内激活态
  // （同值不重发），后者是 durable 变更（每次都有）。少了后者，goal-round-driver
  // 的 ctx.on("goal/changed")（dsh-goal-round-driver/src/index.ts:302-313）永远不响。
  if (state.has_last_ref) {
    Json changed(JsonObject{});
    changed["operation"] = Json(operation);
    changed["ref"] = state.last_ref;
    if (state.has_goal) changed["goal"] = GoalViewJson(state);
    pluginhost::BroadcastPluginEvent("goal/changed", changed.dump());
  }

  // 第三条通道：**客户端**。插件订阅者拿到了事件不代表界面会变 ——
  // Flutter 的目标条只读服务端数据（goals/get），没人推它就停在旧值上
  // （实测过：用 RPC 把目标改回 active，界面仍停在「已暂停」）。
  // 只带定位键（sessionId + goalId），客户端收到后自己重拉。
  pluginhost::PublishKernelDataChanged(
      pluginhost::data_kind::kGoal, session_id,
      state.has_goal ? state.goal.get_string("id") : std::string());
}

/// 提交一条 goal/change 的通用骨架。
///
/// 顺序是 **先追加事件、再按事件重算投影**：投影必须由日志折叠出来，不能由
/// 「我以为写进去的东西」拼出来，否则一旦折叠规则拒绝这条事件，回给客户端的
/// 视图就和日志不一致了（原版 commit 也是 append 之后重新读投影，
/// goal/src/index.ts:607-625）。
/// @param io 事件读写通道。
/// @param home_dir 用于 goals.json 基线的迁移（仅读侧）。
/// @param change 已构造好的 goal/change 载荷（domain.ts:24-44）。
/// @param out_view 输出 GoalView（成功时）。
Status CommitGoalChange(const GoalEventIo& io, const std::string& home_dir,
                        const std::string& session_id, const Json& change,
                        Json* out_view) {
  GoalFoldState state;
  Status status = LoadGoalState(io, home_dir, session_id, &state);
  if (!status.ok()) return status;
  // 追加前先在内存里试算一次：折叠规则不接受的事件绝不能落盘，否则这条会话
  // 从此永远折不出来（fold 是严格的，一条坏事件会污染后面所有读）。
  Json event(JsonObject{});
  event["type"] = Json(std::string("goal/change"));
  event["data"] = change;
  GoalFoldState next = state;
  status = ApplyGoalEventToFold(event, &next);
  if (!status.ok()) return status;
  status = io.append(event);
  if (!status.ok()) return status;
  // 迁移成功后删掉旧记录（失败不影响这次写：下次读还会再试一次迁移，
  // 而基线 create 已被 saw_change 拦住不会重复追加）。
  (void)RemoveLegacyGoal(home_dir, session_id);
  // operation 从载荷本身读（GoalSnapshotChangeMeta 与 GoalClearChangeMeta 都有该字段，
  // domain.ts:27/:38），所以 CommitGoalChange 不必再加一个参数 —— 少一个参数就少一处
  // 「传的 operation 与载荷里的不一致」的可能。
  PublishGoalChanged(session_id, next, change.get_string("operation"));
  if (out_view != nullptr) *out_view = GoalViewJson(next);
  return Status();
}

/// 校验整数字段（maxGoalRounds）：必须是 >= 1 的整数（原版 resolveMaxGoalRounds，
/// index.ts:194-200）。
Status ReadMaxGoalRounds(const Json& args, std::int64_t* out, bool* present) {
  *present = false;
  const Json* raw = args.find("maxGoalRounds");
  if (raw == nullptr || raw->is_null()) {
    *out = kDefaultMaxGoalRounds;
    return Status();
  }
  if (!raw->is_number()) {
    return GoalRejected("GOAL_INVALID_MAX_ROUNDS",
                        "maxGoalRounds must be a positive safe integer");
  }
  const std::int64_t value = raw->as_int64(0);
  if (value < 1) {
    return GoalRejected("GOAL_INVALID_MAX_ROUNDS",
                        "maxGoalRounds must be a positive safe integer");
  }
  *out = value;
  *present = true;
  return Status();
}

/// 当前阶段不允许这次转换时的统一错误（原版 transitionError，index.ts:543-549）。
Status GoalTransitionRejected(const Json& snapshot, const char* operation,
                              const char* allowed) {
  return GoalRejected("GOAL_INVALID_TRANSITION",
                      "cannot " + std::string(operation) + " goal \"" +
                          snapshot.get_string("id") + "\" from phase \"" +
                          snapshot.get_string("phase") + "\"; expected " + allowed);
}

/// 由当前快照派生「下一个 revision」的同定义快照（原版 withPhase，index.ts:516-525）。
/// @param phase 新阶段；空串表示沿用当前阶段（edit）。
Json NextSnapshot(const Json& current, const std::string& phase, bool has_objective,
                  const std::string& objective, bool has_max_rounds,
                  std::int64_t max_rounds) {
  JsonObject snapshot;
  snapshot.emplace_back("id", Json(current.get_string("id")));
  snapshot.emplace_back("revision", Json(current.get_int64("revision", 1) + 1));
  snapshot.emplace_back("objective",
                        Json(has_objective ? objective : current.get_string("objective")));
  const std::string next_phase = phase.empty() ? current.get_string("phase") : phase;
  snapshot.emplace_back("phase", Json(next_phase));
  snapshot.emplace_back("maxGoalRounds",
                        Json(has_max_rounds ? max_rounds
                                            : current.get_int64("maxGoalRounds",
                                                                kDefaultMaxGoalRounds)));
  if (next_phase == "blocked") {
    const Json* reason = current.find("blockedReason");
    if (reason != nullptr && reason->is_object()) {
      snapshot.emplace_back("blockedReason", *reason);
    }
  }
  return Json(JsonObject(std::move(snapshot)));
}

/// 造一条快照型 goal/change（domain.ts:24-32 的 GoalSnapshotChangeMeta）。
Json SnapshotChange(const std::string& operation, Json snapshot,
                    std::int64_t rounds_started, std::int64_t created_at,
                    std::int64_t updated_at) {
  JsonObject change;
  change.emplace_back("kind", Json(std::string("goal/change")));
  change.emplace_back("version", Json(std::int64_t{1}));
  change.emplace_back("operation", Json(operation));
  change.emplace_back("goal", std::move(snapshot));
  change.emplace_back("roundsStarted", Json(rounds_started));
  change.emplace_back("createdAt", Json(created_at));
  change.emplace_back("updatedAt", Json(updated_at));
  return Json(JsonObject(std::move(change)));
}

/// 造一份 blocked 状态的同定义快照（原版 block 的 `{...withPhase(current,'blocked'),
/// blockedReason}`，index.ts:418-425）。
///
/// 为什么不能用 NextSnapshot(…, "blocked", …)：它只会**沿用**当前快照的
/// blockedReason，而从 active 转 blocked 时当前快照根本没有该字段 —— 折出来的
/// 载荷会缺 blockedReason，被 DecodeSnapshot（fold.ts:88-115，blocked 阶段的字段集
/// 必须恰好含 blockedReason）整条拒绝。所以 block 必须自己带上刚校验过的 reason。
/// @param current 当前 GoalSnapshot。
/// @param reason 已校验的 {code,message}。
Json BlockedSnapshot(const Json& current, const Json& reason) {
  JsonObject snapshot;
  snapshot.emplace_back("id", Json(current.get_string("id")));
  snapshot.emplace_back("revision", Json(current.get_int64("revision", 1) + 1));
  snapshot.emplace_back("objective", Json(current.get_string("objective")));
  snapshot.emplace_back("phase", Json(std::string("blocked")));
  snapshot.emplace_back("maxGoalRounds",
                        Json(current.get_int64("maxGoalRounds", kDefaultMaxGoalRounds)));
  snapshot.emplace_back("blockedReason", reason);
  return Json(JsonObject(std::move(snapshot)));
}

/// 校验并拆出一条 block 的 reason（原版 resolveBlockReason，index.ts:218-233）。
///
/// 规则逐条照原版：reason 必须是对象、code 是 lower-kebab-case 字符串、
/// message 是非空字符串；返回值里的 message 已 trim（原版 message.trim()），
/// code 保持原样。失败是 GOAL_INVALID_BLOCK_REASON（domain.ts:100）。
/// @param reason wire 上的 reason 值（可能缺失/类型不对）。
/// @param out 输出 {code,message}（顺序与 GoalBlockReason 一致）。
Status ReadBlockReason(const Json& reason, Json* out) {
  const Json* code = reason.is_object() ? reason.find("code") : nullptr;
  const Json* message = reason.is_object() ? reason.find("message") : nullptr;
  const std::string code_text = (code != nullptr && code->is_string()) ? code->as_string() : "";
  const std::string message_text =
      (message != nullptr && message->is_string()) ? Trim(message->as_string()) : "";
  if (!IsGoalBlockReasonCode(code_text) || message_text.empty()) {
    return GoalRejected(
        "GOAL_INVALID_BLOCK_REASON",
        "goal block reason requires a lower-kebab-case code and a non-empty message");
  }
  JsonObject out_object;
  out_object.emplace_back("code", Json(code_text));
  out_object.emplace_back("message", Json(message_text));
  *out = Json(JsonObject(std::move(out_object)));
  return Status();
}

/// 一次写操作的 CAS 令牌（原版 GoalRef，goal/src/types.ts:19-25）。
///
/// 形状 `{id, revision}`；revision 必须是正整数（每次 durable 变更 +1）。
struct GoalRefArg {
  bool present = false;   ///< wire 上给了 ref（给了就必须合法且必须匹配）
  std::string id;
  std::int64_t revision = 0;
};

/// 解析可选的 `ref` 参数（本轮 CAS 的方案 A：可选）。
///
/// **为什么可选**：原版所有非 create 写操作的 ref 都是必填位置参数
/// （index.ts:331/354/366/393/435 的签名），原版 wire 上一旦缺就编不过。
/// 但本内核唯一在跑的客户端（Flutter）从不传它（client.dart 的 mutateGoal
/// 只传 {sessionId, ...request}），若照原版必填，老版本 App 调 goals/pause
/// 会被拒且无法自救。所以这里做成：**给了就严格按原版校验，没给就跳过**。
/// 「跳过」等价于 CAS 上线前的行为，是回归底线；等 Flutter 补上 ref 之后
/// CAS 才真正生效。这条偏差必须写进 WIRE-CONTRACT，不能当成已对齐。
///
/// 形态错误（给了一个不是对象的 ref、或字段类型不对、或 revision 非正整数）
/// 不算「没给」—— 那是调用方写错了 wire 形状，报 GOAL_STALE_REVISION 之外
/// 的参数错误更诚实。这里统一用 GOAL_STALE_REVISION 之外的方式：参数的
/// 结构性错误交给 kArgumentsInvalid（与其它端点的 args 校验同一口径）。
/// @param args 已按 ArgsShape::kRequest 剥壳的对象（即 request 内层）。
/// @param out 输出解析结果。
/// @returns 成功（含「没给 ref」的情况）或参数错误。
Status ReadGoalRefArg(const Json& args, GoalRefArg* out) {
  *out = GoalRefArg();
  const Json* raw = args.find("ref");
  if (raw == nullptr || raw->is_null()) return Status();  // 没给：跳过 CAS
  if (!raw->is_object()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "goal ref must be an object with id and revision");
  }
  const Json* id = raw->find("id");
  const Json* revision = raw->find("revision");
  if (id == nullptr || !id->is_string() || id->as_string().empty() ||
      revision == nullptr || !revision->is_number()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "goal ref must be an object with id and revision");
  }
  const double revision_raw = revision->as_double(0);
  if (!(revision_raw >= 1) || std::floor(revision_raw) != revision_raw ||
      revision_raw > 9007199254740991.0) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "goal ref revision must be a positive safe integer");
  }
  out->present = true;
  out->id = id->as_string();
  out->revision = static_cast<std::int64_t>(revision_raw);
  return Status();
}

/// 原版 expectCurrent（index.ts:457-468）：没有当前目标 -> GOAL_NOT_FOUND；
/// id 或 revision 与当前不符 -> GOAL_STALE_REVISION。
///
/// 错误文案逐字照原版 index.ts:462-464：
///   `stale goal ref "<refId>" revision <refRev>; current is "<curId>" revision <curRev>`
/// 注意原版把整句放在 GoalError 的 message 里、code 是 GOAL_STALE_REVISION；
/// 本内核的 GoalRejected 会把 code 放 details、message 加 "goal/input-invalid: 
/// <code>: " 前缀（既有约定，所有 goal 子码同一口径），所以这里的 detail 只写原版
/// 那句正文。
/// @param state 当前折叠结果（调用方保证 state->has_goal）。
/// @param ref 解析后的 ref（present 为 true）。
Status ExpectCurrentGoalRef(const GoalFoldState& state, const GoalRefArg& ref) {
  if (!ref.present) return Status();
  if (!state.has_goal) return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  const std::string current_id = state.goal.get_string("id");
  const std::int64_t current_revision = state.goal.get_int64("revision", 1);
  if (ref.id != current_id || ref.revision != current_revision) {
    return GoalRejected("GOAL_STALE_REVISION",
                        "stale goal ref \"" + ref.id + "\" revision " +
                            std::to_string(ref.revision) + "; current is \"" +
                            current_id + "\" revision " +
                            std::to_string(current_revision));
  }
  return Status();
}

/// nextMutationTime：取 max(now, updatedAt)，系统时钟回拨时不倒退
/// （goal/src/index.ts:572-576）。
std::int64_t NextMutationTime(const GoalFoldState& state) {
  const std::int64_t now = NowMs();
  return state.has_updated_at && state.updated_at > now ? state.updated_at : now;
}

// ---------------------------------------------------------------- 后台作业

/// 一条后台作业的记录。字段对齐原版 JobView 的可见子集（jobs/view.ts:65-101）：
/// id / command(label) / status / startedAt / finishedAt / exitCode / output。
struct JobRecord {
  /// 模型可见的**唯一**作业 id（task-117 / 审计 A3 B8 起是唯一命名空间）。
  ///
  /// 原版形状是 {@code <kind>-<short-uuid>}（jobs-local/src/index.ts:242：
  /// `${spec.kind}-${randomUUID().replaceAll('-','').slice(0,16)}`，例如
  /// `bash-e1c83949a66d4a6b`），生成点只有一个、由注册表统一发；shell 生产者
  /// 把同一个 id 回给模型（dsh-tool-bash/src/index.ts:533 的 {kind:'background',
  /// jobId}）。它**没有**第二套「shell 句柄 id」，也没有任何别名解析
  /// （job_kill 只做「非空」校验，查不到就是 unknown job）。
  ///
  /// 本内核沿用早先的 `job-<uuid36>` 形状（见 BeginShellJob 的说明），但
  /// **与 job_list / job_output / job_kill 是同一个 id** —— 命名空间分裂（缺陷 B8）
  /// 已经修掉。剩下的只是「前缀字面量」与原版不同（原版前缀取自生产者 kind，
  /// 不是固定的 "job"），不影响任何调用路径。
  std::string id;
  std::string command;   ///< 原版 JobView.label（jobs/view.ts:70-73）
  std::string status;    ///< running | stopping | completed | killed | failed（view.ts:21-23）
  std::string owner;     ///< 归属会话；空表示无主作业，任何会话都能看到
  std::int64_t started_at = 0;
  bool has_finished_at = false;
  std::int64_t finished_at = 0;
  bool has_exit_code = false;
  int exit_code = 0;
  std::string output;    ///< 已保留的输出（本实现不分 channel，拼接即可）
  /// 原版 JobView.kind（jobs/view.ts:72）：生产者种类，也进作业 id 前缀
  /// （jobs/view.ts:65-66 的 <kind>-<short-uuid>）。本内核的生产者只有 shell/pwsh
  /// 两条路，所以只可能是这两个值。
  std::string kind = "shell";
  /// 终态原因（原版 JobView.detail，jobs/view.ts:83-84）。原版把 kill 的 reason
  /// 并进这里（jobs/src/types.ts:70-77），所以它不是能从 exitCode 推出来的派生值。
  bool has_detail = false;
  std::string detail;
};

std::mutex g_jobs_mu;
std::map<std::string, JobRecord> g_jobs;

Json JobViewJson(const JobRecord& job) {
  Json out(JsonObject{});
  out["id"] = Json(job.id);
  // 原版 JobView.kind / label（jobs/view.ts:72-74）。此前内核只发 command，客户端
  // （ui-jobs 与 ctx-data.js:974-1033 的 jobViewOf）只好各自推导 kind/label，两份
  // 推导必然漂移；这里据实补上原字段。老客户端按可选读取，不受影响。
  out["kind"] = Json(job.kind.empty() ? std::string("shell") : job.kind);
  out["label"] = Json(job.command);
  out["command"] = Json(job.command);
  out["status"] = Json(job.status);
  out["startedAt"] = Json(job.started_at);
  if (job.has_detail) out["detail"] = Json(job.detail);
  if (job.has_finished_at) out["finishedAt"] = Json(job.finished_at);
  if (job.has_exit_code) out["exitCode"] = Json(static_cast<std::int64_t>(job.exit_code));
  if (!job.output.empty()) out["output"] = Json(job.output);
  return out;
}

// ---------------------------------------------------------- 作业采集（供 shell 用）

// shell 工具是同步的，所以这里记的不是「还在跑的后台进程」，
// 而是「跑过的命令 + 结果」。原版的作业是异步句柄，本内核没有异步执行，
// 这条差异写在这里，避免后来者以为漏了实现。

/// 为一条即将执行的 shell 命令登记作业，返回作业 id。
std::string BeginShellJob(const std::string& session_id, const std::string& command,
                          const std::string& kind) {
  JobRecord job;
  job.id = "job-" + RandomUuidV4();
  job.command = command;
  job.kind = kind;
  job.status = "running";
  job.owner = session_id;
  job.started_at = NowMs();
  const std::lock_guard<std::mutex> lock(g_jobs_mu);
  const std::string id = job.id;
  g_jobs[id] = std::move(job);
  // 只保留最近 50 条，避免长期运行后无限增长。
  while (g_jobs.size() > 50) g_jobs.erase(g_jobs.begin());
  return id;
}

/// 把 shell 后台句柄的最新状态同步进作业表。
///
/// shell 侧持有真实 pid 与输出缓冲；作业表只是投影。
/// 每次 job/list 前调一次，保证 status/output 是新鲜的。
void SyncFromShell(ShellTool* shell, std::map<std::string, std::string>* map) {
  if (shell == nullptr || map == nullptr) return;
  for (const auto& kv : *map) {
    ShellResult r;
    bool running = false;
    if (!shell->PollBackground(kv.first, &r, &running).ok()) continue;
    const std::lock_guard<std::mutex> lock(g_jobs_mu);
    const auto it = g_jobs.find(kv.second);
    if (it == g_jobs.end()) continue;
    JobRecord& job = it->second;
    // 已经被判定为 killed / failed 的记录，不再被句柄快照改回 completed。
    //
    // 为什么必须挡这一下（task-117 探针 [E4b] 实测发现，非本次缺陷引入）：
    // job_kill 走 EngineJobHost::Kill -> Engine::KillBackgroundForJob ->
    // ShellTool::KillBackground，那里 SIGKILL + waitpid 立即回收，所以下一次
    // SyncFromShell 看到的是 running=false / exit_code=-1。若照下面那两行无条件
    // 覆盖，刚被杀掉的作业在 job_list / job_output 里会变成
    // "completed [status: completed, exit code: -1]" —— 模型刚执行完 job_kill，
    // 回头读到的却是「已完成」，与它自己的动作直接矛盾。
    //
    // 原版没有这个问题的结构性原因：状态由注册表持有，killJob 把 status 置
    // 'stopping'、生产者结算后才是 'killed'（dsh-jobs-local/src/index.ts:495-505），
    // 之后没有任何「同步」会再改写一条已结算记录的终态。
    const bool already_settled = job.status == "killed" || job.status == "failed";
    if (!already_settled) {
      // 终态口径照原版 processOutcome（dsh-tool-bash/src/background.ts:54-65）：
      // 其它一律 completed，detail = "exit code: N"（非零退出也不是 failed）。
      job.status = running ? "running" : "completed";
    }
    job.output = r.stdout_text + r.stderr_text;
    if (!running && !already_settled) {
      job.has_finished_at = true;
      job.finished_at = NowMs();
      job.has_exit_code = true;
      job.exit_code = r.exit_code;
      job.has_detail = true;
      job.detail = "exit code: " + std::to_string(r.exit_code);
    }
  }
}

/// 命令结束后回填结果。
void FinishShellJob(const std::string& job_id, int exit_code, bool timed_out,
                    const std::string& output) {
  const std::lock_guard<std::mutex> lock(g_jobs_mu);
  const auto it = g_jobs.find(job_id);
  if (it == g_jobs.end()) return;
  JobRecord& job = it->second;
  // 终态口径照原版 processOutcome（dsh-tool-bash/src/background.ts:54-65）：
  //   * 超时/取消 -> killed，detail = 'killed before exit'（拿不到信号名时的兜底，
  //     background.ts:60-62）；与「启动就失败」的 -1 分开：那种仍是 failed；
  //   * 其它（含非零退出）-> completed，detail = "exit code: N"。
  const bool launch_failed = !timed_out && exit_code == -1;
  job.status = timed_out ? "killed" : (launch_failed ? "failed" : "completed");
  job.has_detail = true;
  job.detail = timed_out ? std::string("killed before exit")
                         : (launch_failed ? std::string("failed to start")
                                          : ("exit code: " + std::to_string(exit_code)));
  job.has_finished_at = true;
  job.finished_at = NowMs();
  job.has_exit_code = true;
  job.exit_code = exit_code;
  job.output = output.size() > 4096 ? output.substr(0, 4096) : output;
}

}  // namespace

// ------------------------------------------------------------------ goal 续跑
//
// 下面两个函数给 engine.cc 的 goal-round 驱动用（RunPrompt 轮末决定要不要再跑
// 一轮）。状态的唯一真源是会话事件流，而 engine.cc 拿不到 Engine::AppendEvent
// （私有成员）也拿不到 pending 事件表，所以由这里把「读折叠 / 写 goal/change」
// 暴露成最小入口；engine.cc 就地前置声明这两个符号（见那里的注释）。
//
// 与原版的对应关系：
//   * ReadGoalView             ~ goal/src/index.ts:278-282 的 Remote('get')。
//   * AdvanceGoalRound         ~ fold.ts:321-331 的轮次账本：原版靠「goal 来源的
//                                user/message 事件」被动推进 roundsStarted，本内核
//                                显式写一条同形状的 user/message 来推进（引擎负责
//                                拼事件，见 engine.cc 的续跑分支），这里只做「校验
//                                这一次续跑确实该被记上」。
//
// 为什么不把轮次写进 goal/change：roundsStarted 不是用户发起的 durable mutation，
// 推进它不能让 revision 前进，否则每跑一轮就把客户端的 CAS 令牌顶掉（原版同样
// 不推进 revision，fold.ts:321-331 只改累积器）。

/// 读某会话当前目标 -> wire 视图（没有目标时写 null，不是错误）。
///
/// engine.cc 只能给出 home_dir / session_id，没有事件读写通道，所以这里退化成
/// 「只读磁盘 jsonl」：驱动每轮重读，读到的是**已落盘**的目标状态。缺口：空白会话
/// 上刚 create 的目标还在内存 pending 里，读不到 —— 但那种会话本来也跑不了续跑
/// （没有对话内容就没有 turn），不影响判定。
Status ReadGoalView(const std::string& home_dir, const std::string& session_id,
                    Json* out_view) {
  GoalFoldState state;
  const Status read = LoadGoalFold(home_dir, session_id, &state);
  if (!read.ok()) {
    *out_view = Json();
    return read;
  }
  *out_view = GoalViewJson(state);
  return Status();
}

/// 判断「轮次预算是否已经用完」（原版 goal-round-driver/src/index.ts:182-188 的
/// `goal.roundsStarted >= goal.maxGoalRounds` 那一条）。
///
/// 为什么单独拆出来：这条判定决定的是「该不该把目标自动 block 成
/// {code:'round-limit'}」，而真正写入发生在 engine.cc 的驱动尾部（那里才有
/// Engine 的成员访问权）。engine.cc 只需读一次视图、调本函数、再调
/// Engine::GoalsBlock 就能对齐原版，不必把判定规则抄第二份。
///
/// 语义细节：cap <= 0 视为「不限轮次」（与 GoalActivationOf 的既有口径一致，
/// goal_fold.cc:581-583），永不耗尽；否则 roundsStarted >= cap 就是耗尽。
/// **注意它和 activation 的区别**：activation 为 disarmed 可能因为 paused /
/// complete / blocked / 耗尽四种原因，本函数只认「耗尽」这一种 —— 其它三种
/// 不该被自动 block（原版 drive() 里 drivable() 先挡掉 phase!=active，只有
/// active 才会走到这一条）。
/// @param goal_view ReadGoalView 的输出（GoalView；非对象视为不耗尽）。
/// @returns 预算已耗尽为 true。
bool GoalRoundBudgetExhausted(const Json& goal_view) {
  if (!goal_view.is_object()) return false;
  if (goal_view.get_string("phase") != "active") return false;
  const std::int64_t cap = goal_view.get_int64("maxGoalRounds", 0);
  if (cap <= 0) return false;
  return goal_view.get_int64("roundsStarted", 0) >= cap;
}

/// 造轮次耗尽那条 block 的 reason（原版文案逐字：
/// goal-round-driver/src/index.ts:183-186 的
/// `{code:'round-limit', message:`Goal reached its configured limit of N rounds.`}`）。
/// @param goal_view ReadGoalView 的输出。
/// @returns {code,message} 对象。
Json GoalRoundLimitReason(const Json& goal_view) {
  const std::int64_t cap = goal_view.get_int64("maxGoalRounds", 0);
  JsonObject reason;
  reason.emplace_back("code", Json(std::string("round-limit")));
  reason.emplace_back(
      "message",
      Json("Goal reached its configured limit of " + std::to_string(cap) + " rounds."));
  return Json(JsonObject(std::move(reason)));
}

/// 校验并接受一次续跑轮次（roundsStarted 由引擎随后写的 user/message 事件推进）。
///
/// 为什么这里不落任何东西：轮次账本是 fold 从「goal 来源的 user/message」算出来的
/// （fold.ts:321-331），引擎紧接着就会 append 那条消息。若在这里另存一份计数，
/// 就有了两个真相（旧实现的 goals.json 正是这么漂移的）。所以本函数只做校验：
///   * 目标还在且 active（用户可能刚暂停/清空/完成）；
///   * round 不超过 maxGoalRounds（fold.ts:327 的 source.round > maxGoalRounds 拒绝）；
///   * round 恰好是 roundsStarted + 1（fold.ts:326 的连续性要求）。
/// 任一不满足就让本次续跑作废（引擎据此跳过这一轮）。
Status AdvanceGoalRound(const std::string& home_dir, const std::string& session_id,
                        std::int64_t round, Json* out_view) {
  GoalFoldState state;
  const Status read = LoadGoalFold(home_dir, session_id, &state);
  if (!read.ok()) return read;
  if (!state.has_goal) {
    return Status::Error(ErrorCode::kNotFound, "goal/not-found: no current goal");
  }
  if (state.goal.get_string("phase") != "active") {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "goal is no longer active: " +
                             state.goal.get_string("phase"));
  }
  const std::int64_t cap = state.goal.get_int64("maxGoalRounds", kDefaultMaxGoalRounds);
  if (cap > 0 && round > cap) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "goal round " + std::to_string(round) +
                             " exceeds maxGoalRounds " + std::to_string(cap));
  }
  if (round != state.rounds_started + 1) {
    return Status::Error(
        ErrorCode::kGatewayInternal,
        "goal round " + std::to_string(round) + " is not the next admitted round (" +
            std::to_string(state.rounds_started + 1) + ")");
  }
  *out_view = GoalViewJson(state);
  return Status();
}
// ------------------------------------------------------------------ 会话校验

// Engine 侧薄封装：shell 分支在 engine.cc，那里看不到本文件的匿名命名空间。
void Engine::SyncBackgroundJobs() {
  SyncFromShell(shell_.get(), &bg_job_ids_);
}

void Engine::KillBackgroundForJob(const std::string& job_id) {
  if (shell_ == nullptr) return;
  std::string bg_id;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : bg_job_ids_) {
      if (kv.second == job_id) {
        bg_id = kv.first;
        break;
      }
    }
  }
  if (!bg_id.empty()) shell_->KillBackground(bg_id);
}


std::string Engine::BeginShellJob(const std::string& session_id,
                                  const std::string& command) {
  // 原版 shell 工具登记作业时 kind 是 'bash'（dsh-tool-bash/src/index.ts:290-291）。
  // 本内核的同位工具叫 shell（engine.cc 的 shell 分支），所以用 "shell"。
  return dsh::BeginShellJob(session_id, command, "shell");
}

/// pwsh 分支专用的登记入口（原版 kind:'pwsh'，dsh-tool-pwsh/src/index.ts:304-306）。
/// 为什么不加进 engine.h：本轮 engine.h 由别的改动方持有，而引擎侧只要一个符号名
/// （engine.cc 用同命名空间前置声明，与 ReadGoalView 同一条做法）。
std::string BeginPwshJob(const std::string& session_id, const std::string& command) {
  return dsh::BeginShellJob(session_id, command, "pwsh");
}

void Engine::FinishShellJob(const std::string& job_id, int exit_code,
                            bool timed_out, const std::string& output) {
  dsh::FinishShellJob(job_id, exit_code, timed_out, output);
}

/// 所有目标端点都要求会话存在（原版 assertLive，index.ts:472-475：
/// agent 必须还在注册表里）。集中在这里，避免每个 handler 复制一遍加锁。
Status Engine::EnsureSession(Engine* engine, const std::string& session_id) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "sessionId is required");
  }
  const std::lock_guard<std::mutex> lock(engine->mu_);
  if (engine->FindSession(session_id) == nullptr) {
    return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
  }
  return Status();
}

// ------------------------------------------------------------------ goals/get
//
// `goals/get` 的 args 是扁平 `{sessionId}`（与原版 Remote('get') 的摊平一致，
// goal/src/index.ts:278-282）。返回 `{goal: null | GoalView}`：没有目标是正常
// 空态，不是错误（原版 get 返回 undefined，wire 上就是 null）。
//
// 视图形状 = GoalView（types.ts:89-99），10 个字段：GoalSnapshot 的 6 个 +
// roundsStarted / createdAt / updatedAt / activation。
Status Engine::GoalsGet(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;
  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  Json out(JsonObject{});
  out["goal"] = GoalViewJson(state);
  *value = std::move(out);
  return Status();
}

// --------------------------------------------------------------- goals/create
//
// args: `{request:{sessionId, objective, maxGoalRounds?}}`。原版 create 先校验
// 目标与轮次上限（index.ts:305-321），已存在且未完成的目标必须 clear 或 resume，
// 不允许覆盖 —— 这里保留该约束，只放行「替换一条已完成目标」。
Status Engine::GoalsCreate(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  const std::string objective = Trim(args.get_string("objective"));
  if (objective.empty()) {
    // 原版 resolveObjective（index.ts:202-208）：trim 后为空即 GOAL_INVALID_OBJECTIVE。
    return GoalRejected("GOAL_INVALID_OBJECTIVE",
                        "goal objective must be a non-empty string");
  }
  std::int64_t max_rounds = kDefaultMaxGoalRounds;
  bool has_max = false;
  const Status status = ReadMaxGoalRounds(args, &max_rounds, &has_max);
  (void)has_max;  // create 未给上限时用默认值，与 has_max 无关
  if (!status.ok()) return status;

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (state.has_goal && state.goal.get_string("phase") != "complete") {
    // 原版 GOAL_ALREADY_EXISTS（index.ts:308-312）。
    return GoalRejected("GOAL_ALREADY_EXISTS",
                        "goal \"" + state.goal.get_string("id") +
                            "\" already exists with phase \"" +
                            state.goal.get_string("phase") + "\"");
  }
  const std::int64_t now = NowMs();
  // 目标 id 形如 goal-<uuid>（原版 index.ts:312-319），revision 从 1 起
  // （fold.ts:289-294 要求 create 必须是 revision-one）。
  JsonObject snapshot;
  snapshot.emplace_back("id", Json(std::string("goal-") + RandomUuidV4()));
  snapshot.emplace_back("revision", Json(std::int64_t{1}));
  snapshot.emplace_back("objective", Json(objective));
  snapshot.emplace_back("phase", Json(std::string("active")));
  snapshot.emplace_back("maxGoalRounds", Json(max_rounds));
  const Json change = SnapshotChange("create", Json(JsonObject(std::move(snapshot))),
                                     0, now, now);
  Json view;
  const Status committed =
      CommitGoalChange(io, e->config_.home_dir, session_id, change, &view);
  if (!committed.ok()) return committed;
  Json out(JsonObject{});
  out["goal"] = view;
  *value = std::move(out);
  return Status();
}

// ----------------------------------------------------------------- goals/edit
//
// args: `{request:{sessionId, objective?, maxGoalRounds?}}`。原版 edit 只改正文与
// 轮次上限、不动 phase（index.ts:330-345），且两者至少给一个（GOAL_INVALID_EDIT）；
// 没有任何当前目标时是 GOAL_NOT_FOUND（index.ts:457-468 的 expectCurrent）。
Status Engine::GoalsEdit(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  const Json* raw_objective = args.find("objective");
  std::string objective;
  bool has_objective = false;
  if (raw_objective != nullptr && !raw_objective->is_null()) {
    if (!raw_objective->is_string()) {
      return GoalRejected("GOAL_INVALID_OBJECTIVE", "objective must be a string");
    }
    objective = Trim(raw_objective->as_string());
    if (objective.empty()) {
      return GoalRejected("GOAL_INVALID_OBJECTIVE",
                          "goal objective must be a non-empty string");
    }
    has_objective = true;
  }
  std::int64_t max_rounds = kDefaultMaxGoalRounds;
  bool has_max = false;
  const Status status = ReadMaxGoalRounds(args, &max_rounds, &has_max);
  if (!status.ok()) return status;
  if (!has_objective && !has_max) {
    // 原版 GOAL_INVALID_EDIT（index.ts:334-338）。
    return GoalRejected("GOAL_INVALID_EDIT",
                        "goal edit requires objective and/or maxGoalRounds");
  }

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (!state.has_goal) {
    return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  }
  // CAS（原版 expectCurrent，index.ts:457-468）。ref 可选，缺失即跳过（方案 A）。
  GoalRefArg ref;
  const Status ref_status = ReadGoalRefArg(args, &ref);
  if (!ref_status.ok()) return ref_status;
  const Status current_status = ExpectCurrentGoalRef(state, ref);
  if (!current_status.ok()) return current_status;
  const Json snapshot = NextSnapshot(state.goal, std::string(), has_objective,
                                     objective, has_max, max_rounds);
  const Json change = SnapshotChange("edit", snapshot, state.rounds_started,
                                     state.created_at, NextMutationTime(state));
  Json view;
  const Status committed =
      CommitGoalChange(io, e->config_.home_dir, session_id, change, &view);
  if (!committed.ok()) return committed;
  Json out(JsonObject{});
  out["goal"] = view;
  *value = std::move(out);
  return Status();
}

// ---------------------------------------------------------------- goals/pause
//
// args: `{request:{sessionId}}`。原版只允许从 active 暂停（index.ts:352-356），
// 已暂停/已完成再暂停是 GOAL_INVALID_TRANSITION（fold.ts:221-224 也会拒）。
Status Engine::GoalsPause(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (!state.has_goal) return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  // CAS（expectCurrent，index.ts:457-468）：原版 pause 的 ref 是第二个位置参数
  // （index.ts:353-356），在同一函数里先于阶段检查（:537 -> :539 的顺序是
  // expectCurrent 先、allowed 检查后），所以这里也放在阶段检查之前。
  GoalRefArg ref;
  const Status ref_status = ReadGoalRefArg(args, &ref);
  if (!ref_status.ok()) return ref_status;
  const Status current_status = ExpectCurrentGoalRef(state, ref);
  if (!current_status.ok()) return current_status;
  if (state.goal.get_string("phase") != "active") {
    return GoalTransitionRejected(state.goal, "pause", "active");
  }
  const Json snapshot = NextSnapshot(state.goal, std::string("paused"), false,
                                     std::string(), false, 0);
  const Json change = SnapshotChange("pause", snapshot, state.rounds_started,
                                     state.created_at, NextMutationTime(state));
  Json view;
  const Status committed =
      CommitGoalChange(io, e->config_.home_dir, session_id, change, &view);
  if (!committed.ok()) return committed;
  Json out(JsonObject{});
  out["goal"] = view;
  *value = std::move(out);
  return Status();
}

// --------------------------------------------------------------- goals/resume
//
// args: `{request:{sessionId}}`。原版可恢复 active/paused/blocked（index.ts:365-384
// 的 resumable 集合），但「已 active 且 armed」要拒；本内核没有进程内 activation，
// 等价约束是「只有 paused / blocked 能恢复」。轮次预算耗尽时同样拒绝，必须先编辑上限
// （index.ts:377-383 与 fold.ts:225-236 都查这一条）。
Status Engine::GoalsResume(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (!state.has_goal) return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  // CAS：原版 resume 先 expectCurrent（index.ts:368）再校验 resumable 集合（:370-376），
  // 顺序照抄。
  GoalRefArg ref;
  const Status ref_status = ReadGoalRefArg(args, &ref);
  if (!ref_status.ok()) return ref_status;
  const Status current_status = ExpectCurrentGoalRef(state, ref);
  if (!current_status.ok()) return current_status;
  const std::string phase = state.goal.get_string("phase");
  if (phase != "paused" && phase != "blocked") {
    return GoalTransitionRejected(state.goal, "resume", "paused or blocked");
  }
  const std::int64_t cap = state.goal.get_int64("maxGoalRounds", kDefaultMaxGoalRounds);
  if (state.rounds_started >= cap) {
    // 原版 index.ts:377-383。
    return GoalRejected("GOAL_INVALID_TRANSITION",
                        "goal \"" + state.goal.get_string("id") + "\" exhausted " +
                            std::to_string(cap) +
                            " goal rounds; increase maxGoalRounds before resuming");
  }
  const Json snapshot = NextSnapshot(state.goal, std::string("active"), false,
                                     std::string(), false, 0);
  const Json change = SnapshotChange("resume", snapshot, state.rounds_started,
                                     state.created_at, NextMutationTime(state));
  Json view;
  const Status committed =
      CommitGoalChange(io, e->config_.home_dir, session_id, change, &view);
  if (!committed.ok()) return committed;
  Json out(JsonObject{});
  out["goal"] = view;
  *value = std::move(out);
  return Status();
}

// ---------------------------------------------------------------- goals/clear
//
// args: `{request:{sessionId}}` -> `{}`。原版 clear 写一条墓碑事件并保留历史
// （index.ts:428-449：GoalClearChangeMeta，cleared.revision = 当前 + 1；
// fold.ts:273-288 折叠时把当前目标清空但记住 lastRef）。
// 本内核同样追加墓碑事件，日志里能回放出「什么时候清掉过哪个目标」；
// 没有当前目标时仍是 GOAL_NOT_FOUND。
Status Engine::GoalsClear(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (!state.has_goal) return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  // CAS：原版 clear 先 expectCurrent（index.ts:437）再拼墓碑，顺序照抄。
  GoalRefArg ref;
  const Status ref_status = ReadGoalRefArg(args, &ref);
  if (!ref_status.ok()) return ref_status;
  const Status current_status = ExpectCurrentGoalRef(state, ref);
  if (!current_status.ok()) return current_status;
  const std::int64_t tombstone_revision = state.goal.get_int64("revision", 1) + 1;
  const std::int64_t cleared_at = NextMutationTime(state);
  JsonObject tombstone;
  tombstone.emplace_back("id", Json(state.goal.get_string("id")));
  tombstone.emplace_back("revision", Json(tombstone_revision));
  JsonObject change;
  change.emplace_back("kind", Json(std::string("goal/change")));
  change.emplace_back("version", Json(std::int64_t{1}));
  change.emplace_back("operation", Json(std::string("clear")));
  change.emplace_back("cleared", Json(JsonObject(std::move(tombstone))));
  change.emplace_back("clearedAt", Json(cleared_at));
  Json view;
  const Status committed = CommitGoalChange(
      io, e->config_.home_dir, session_id, Json(JsonObject(std::move(change))), &view);
  if (!committed.ok()) return committed;
  *value = Json(JsonObject{});
  return Status();
}

// ------------------------------------------------------------- goals/complete
//
// args: `{request:{sessionId}}` -> `{goal: GoalView}`。
//
// 原版（dsh-goal/src/index.ts:392-402）是一个通用 transition：允许从
// active / paused / blocked 三种阶段转 complete，其它阶段（含已 complete）
// 报 GOAL_INVALID_TRANSITION，错误文案由 transitionError（index.ts:543-549）统一
// 渲染成 'cannot complete goal "<id>" from phase "<phase>"; expected <allowed>'。
// 折叠侧还有第二道闸（fold.ts:237-240：当前已 complete 或下一个不是 complete 都拒），
// 本实现自然是两道都过。
//
// 与 pause 的差别只有两处：允许的来源阶段多两个、目标阶段是 complete。
// 结果快照用 NextSnapshot + "complete"：blocked -> complete 时 blockedReason 会被
// 丢掉，这与原版 withPhase（index.ts:517-525）逐字段重建快照的行为一致（原版
// withPhase 不带 blockedReason，所以 blocked 转 complete 时该字段必然消失）。
Status Engine::GoalsComplete(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (!state.has_goal) return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  // CAS：原版 complete 走 transition()，内部先 expectCurrent 再查 allowed
  // （index.ts:536-540），顺序照抄。
  GoalRefArg ref;
  const Status ref_status = ReadGoalRefArg(args, &ref);
  if (!ref_status.ok()) return ref_status;
  const Status current_status = ExpectCurrentGoalRef(state, ref);
  if (!current_status.ok()) return current_status;
  const std::string phase = state.goal.get_string("phase");
  if (phase != "active" && phase != "paused" && phase != "blocked") {
    // 原版 allowed 集合是 ['active','paused','blocked']（index.ts:394-401）。
    return GoalTransitionRejected(state.goal, "complete", "active or paused or blocked");
  }
  const Json snapshot = NextSnapshot(state.goal, std::string("complete"), false,
                                     std::string(), false, 0);
  const Json change = SnapshotChange("complete", snapshot, state.rounds_started,
                                     state.created_at, NextMutationTime(state));
  Json view;
  const Status committed =
      CommitGoalChange(io, e->config_.home_dir, session_id, change, &view);
  if (!committed.ok()) return committed;
  Json out(JsonObject{});
  out["goal"] = view;
  *value = std::move(out);
  return Status();
}

// ---------------------------------------------------------------- goals/block
//
// args: `{request:{sessionId, reason:{code,message}}}` -> `{goal: GoalView}`。
//
// 原版 block（dsh-goal/src/index.ts:411-426）只允许 active -> blocked，且 reason
// 必须过 resolveBlockReason（index.ts:218-233）：code 为 lower-kebab-case、
// message 非空；否则 GOAL_INVALID_BLOCK_REASON。折叠侧同样要求
// （fold.ts:241-244 + DecodeBlockReason fold.ts:73-85，blocked 阶段快照的字段集
// 必须恰好含 blockedReason）。
//
// **注意 wire 形状**：原版的 `goals/block` 不是 Remote（只有 get/create/edit/
// pause/resume/complete/clear 七个带 @Remote，见 dsh-goal/lib/typert.host.js 的
// goals/* 清单），block 与 disarm 一样是**进程内服务方法**，由 goal-round-driver
// （index.ts:183/:215/:431 三处）与 goal 工具（dsh-tool-goal/src/index.ts:296）
// 直接调 ctx.goals.block(...)。本内核没有进程内服务层，模型/驱动也没有直连通道，
// 所以这里把它开成一个 RPC 端点 —— 这是**有意的形状扩展**，不是对齐原版 wire：
// 原版 wire 上根本没有这个名字，所以不会与任何原版客户端冲突；等内核有进程内
// 服务层后它可以退役。审计 A6 的 G4 要求补的是「complete / block 两个终态入口」，
// 该需求由本端点满足。
Status Engine::GoalsBlock(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  const Status live = EnsureSession(e, session_id);
  if (!live.ok()) return live;

  DSH_GOAL_EVENT_IO(e, session_id, io);
  GoalFoldState state;
  const Status folded =
      LoadGoalState(io, e->config_.home_dir, session_id, &state);
  if (!folded.ok()) return folded;
  if (!state.has_goal) return GoalRejected("GOAL_NOT_FOUND", "no current goal");
  // CAS：原版 block 的 expectCurrent 在最前（index.ts:413），比阶段检查（:415-417）
  // 与 resolveBlockReason（:418-425 的实参求值）都早。
  GoalRefArg ref;
  const Status ref_status = ReadGoalRefArg(args, &ref);
  if (!ref_status.ok()) return ref_status;
  const Status current_status = ExpectCurrentGoalRef(state, ref);
  if (!current_status.ok()) return current_status;
  if (state.goal.get_string("phase") != "active") {
    return GoalTransitionRejected(state.goal, "block", "active");
  }
  // reason 的校验顺序必须放在「当前目标 + 阶段」之后：原版 block() 里
  // expectCurrent（index.ts:413）与阶段检查（:415-417）都在最前，而
  // resolveBlockReason 是在构造 commitCurrent 的实参时才算的（:418-425）。
  // 顺序反过来会让「没有目标 + reason 也坏」报成 GOAL_INVALID_BLOCK_REASON，
  // 而原版报 GOAL_NOT_FOUND —— 错误子码是稳定的机器契约，不能换。
  // reason 在 request 的 `reason` 字段里（原版 block(agent, ref, reason) 的第三个
  // 位置参数摊平后就是它）。缺失 / null / 非对象一律走同一句 GOAL_INVALID_BLOCK_REASON。
  static const Json kNoReason;  // 默认构造 = null
  const Json* raw_reason = args.find("reason");
  Json reason;
  const Status reason_status =
      ReadBlockReason(raw_reason == nullptr ? kNoReason : *raw_reason, &reason);
  if (!reason_status.ok()) return reason_status;
  const Json snapshot = BlockedSnapshot(state.goal, reason);
  const Json change = SnapshotChange("block", snapshot, state.rounds_started,
                                     state.created_at, NextMutationTime(state));
  Json view;
  const Status committed =
      CommitGoalChange(io, e->config_.home_dir, session_id, change, &view);
  if (!committed.ok()) return committed;
  Json out(JsonObject{});
  out["goal"] = view;
  *value = std::move(out);
  return Status();
}
// ------------------------------------------------------------------ job/list

// `job/list` 的 args 是扁平 `{sessionId}`（原版 list(request) 的 request 只含
// sessionId，job-controller/src/types.ts:24-28）；返回 `{items:[JobView...]}`。
// 采集口径与原版一致：自己的作业 + 所有无主作业（rows.ts 的 owner 过滤）。
//
// 后台作业采集待接 shell.cc：当前内核的 ShellTool 只有同步 Run()，没有作业句柄
// 与可枚举表（src/tools/include/dsh/tools/shell.h:4-6）。所以在采集接通之前，
// 这张表恒为空，job/list 返回空数组而不是编造行；表与锁先就位，接的时候只改
// 生产者，不动这里的 wire 形状。
Status Engine::JobList(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  e->SyncBackgroundJobs();

  JsonArray items;
  {
    const std::lock_guard<std::mutex> lock(g_jobs_mu);
    for (const auto& kv : g_jobs) {
      if (!kv.second.owner.empty() && kv.second.owner != session_id) continue;
      items.push_back(JobViewJson(kv.second));
    }
  }
  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------------------ job/kill

// args: 扁平 `{id}`；回 `{}`。原版 kill 先做归属围栏，查不到就是 job/not-found
// （job-controller/src/index.ts 的 kill）。人触发的终止不是模型自己发起的，所以
// 只改作业状态、不碰会话事件；采集接通后这里还要通知生产者取消。
Status Engine::JobKill(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string id = args.get_string("id");
  if (id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "id is required");
  }

  {
    const std::lock_guard<std::mutex> lock(g_jobs_mu);
    const auto it = g_jobs.find(id);
    if (it == g_jobs.end()) {
      Json details(JsonObject{});
      details["code"] = Json(std::string("job/not-found"));
      details["jobId"] = Json(id);
      return Status::Error(ErrorCode::kNotFound, "job/not-found: " + id, details.dump());
    }
    JobRecord& job = it->second;
    if (job.status == "running" || job.status == "stopping") {
      job.status = "killed";
      job.has_finished_at = true;
      job.finished_at = NowMs();
    }
  }
  // 真去杀进程：找到这个作业记录对应的后台句柄，发 SIGKILL。
  // 只改状态不杀进程的话，UI 显示「已终止」但命令还在跑（很坑）。
  e->KillBackgroundForJob(id);

  *value = Json(JsonObject{});
  return Status();
}

// ==================================================================== job_* 工具端口
//
// 模型可见的 job_output / job_list / job_kill（原版 dsh-tool-jobs）要读作业表，
// 而作业表是本文件匿名命名空间里的 g_jobs。工具层（src/tools/jobs_tool.cc）只认
// 端口接口 JobHost（src/tools/include/dsh/tools/jobs_tool.h），这里给出内核侧实现。
//
// 为什么适配器放在本文件而不是 src/tools/：JobRecord / g_jobs / g_jobs_mu 都在
// 本文件的匿名命名空间里，只有这里看得见；搬进 tools/ 就得把作业表挪进公共头，
// 等于重排数据面（还会与别的改动冲突）。
//
// 三条口径翻译（都是原版有明确出处、本内核数据面没表达的）：
//   1) kind：原版由生产者登记（bash 生产者 dsh-tool-bash/src/index.ts:290-291
//      kind:'bash'、pwsh 生产者 dsh-tool-pwsh/src/index.ts:304-306 kind:'pwsh'）。
//      本内核给 JobRecord 补 kind 字段，由登记点填（缺省 "shell"），端口原样回。
//   2) 非零退出码：原版是 **completed + detail "exit code: N"**，不是 failed
//      （dsh-tool-bash/src/background.ts:54-65 processOutcome）。exitCode == -1 是
//      「启动就失败」的哨兵（engine.cc:5192 / :5246 的 FinishShellJob(-1)），
//      那种保持 failed。
//   3) 被 kill 的任务：原版 detail 拿不到信号名时是 'killed before exit'
//      （dsh-tool-bash/src/background.ts:60-62）。
namespace {

/// 把 JobRecord 翻成模型可见投影（原版 render.ts:38-49 publicJob 的字段集）。
tools::JobSnapshot SnapshotOfJobRecord(const JobRecord& job) {
  tools::JobSnapshot out;
  out.id = job.id;
  // 缺省 kind 用 "shell"：此前所有作业只经 shell/pwsh 两条路进来，不存在别的生产者。
  out.kind = job.kind.empty() ? std::string("shell") : job.kind;
  // 原版 label 是「生产者给的一行标签」，shell/pwsh 生产者给的就是命令原文
  // （dsh-tool-bash/src/index.ts:291 label: args.command）。
  out.label = job.command;
  out.status = job.status;
  out.started_at = job.started_at;
  out.has_finished_at = job.has_finished_at;
  out.finished_at = job.finished_at;
  if (job.has_detail) {
    out.has_detail = true;
    out.detail = job.detail;
  } else if (job.status == "killed") {
    out.has_detail = true;
    out.detail = "killed before exit";
  } else if (job.has_exit_code && job.status == "failed" && job.exit_code != -1) {
    out.status = "completed";
    out.has_detail = true;
    out.detail = "exit code: " + std::to_string(job.exit_code);
  } else if (job.has_exit_code && job.status == "completed") {
    out.has_detail = true;
    out.detail = "exit code: " + std::to_string(job.exit_code);
  }
  return out;
}

/// JobHost 的内核实现：直接读 g_jobs（归属围栏与错误文案照原版）。
class EngineJobHost final : public tools::JobHost {
 public:
  explicit EngineJobHost(Engine* engine) : engine_(engine) {}

  Status List(const std::string& session_id,
              std::vector<tools::JobSnapshot>* out) override {
    if (engine_ == nullptr || out == nullptr) {
      return Status::Error(ErrorCode::kGatewayInternal, "job host is not attached");
    }
    // 后台句柄的真实状态由 shell 侧持有：读表前先同步一次，口径与
    // Engine::JobList 端点一致（本文件 :1092-1109）。
    engine_->SyncBackgroundJobs();
    const std::lock_guard<std::mutex> lock(g_jobs_mu);
    for (const auto& kv : g_jobs) {
      // 采集口径与原版一致：自己的作业 + 所有无主作业。
      if (!kv.second.owner.empty() && kv.second.owner != session_id) continue;
      out->push_back(SnapshotOfJobRecord(kv.second));
    }
    return Status();
  }

  Status Read(const std::string& session_id, const std::string& job_id,
              tools::JobCumulative* out) override {
    if (out == nullptr) {
      return Status::Error(ErrorCode::kGatewayInternal, "job host is not attached");
    }
    if (engine_ != nullptr) engine_->SyncBackgroundJobs();
    const std::lock_guard<std::mutex> lock(g_jobs_mu);
    const auto it = g_jobs.find(job_id);
    if (it == g_jobs.end()) {
      // 原版文案：dsh-jobs-local/src/index.ts:411 unknown job <id>。
      return Status::Error(ErrorCode::kNotFound, "unknown job " + job_id);
    }
    if (!it->second.owner.empty() && it->second.owner != session_id) {
      // 原版文案：dsh-jobs-local/src/index.ts:423。
      return Status::Error(ErrorCode::kForbidden,
                           "job " + job_id + " belongs to another session");
    }
    // 本内核把 stdout/stderr 拼成一个 output 字段（JobRecord.output，:629），没有分道，
    // 所以全部从 stdout 一侧给；stderr 恒空 —— 工具层因此渲染不出 [stderr] 段落。
    // 这是数据面差距（见报告），不是工具层取舍。
    out->stdout_text = it->second.output;
    out->stderr_text.clear();
    out->lossy = false;
    out->spill_paths.clear();
    out->job = SnapshotOfJobRecord(it->second);
    return Status();
  }

  Status Kill(const std::string& session_id, const std::string& job_id,
              const std::string& reason, bool* requested,
              tools::JobSnapshot* out) override {
    if (requested == nullptr || out == nullptr) {
      return Status::Error(ErrorCode::kGatewayInternal, "job host is not attached");
    }
    bool kill_now = false;
    {
      const std::lock_guard<std::mutex> lock(g_jobs_mu);
      const auto it = g_jobs.find(job_id);
      if (it == g_jobs.end()) {
        return Status::Error(ErrorCode::kNotFound, "unknown job " + job_id);
      }
      if (!it->second.owner.empty() && it->second.owner != session_id) {
        return Status::Error(ErrorCode::kForbidden,
                             "job " + job_id + " belongs to another session");
      }
      JobRecord& job = it->second;
      // 原版 killJob（dsh-jobs-local/src/index.ts:495-505）：已结算直接回
      // 'already-finished'；否则请求取消，等生产者结算 killed。
      const bool live = job.status == "running" || job.status == "stopping";
      if (!live) {
        *requested = false;
      } else {
        *requested = true;
        kill_now = true;
        job.status = "killed";
        job.has_finished_at = true;
        job.finished_at = NowMs();
        // 原版把 kill reason 并进终态 detail（jobs/src/types.ts:70-77）；没有 reason
        // 时用 background.ts:60-62 的兜底文案。
        job.has_detail = true;
        job.detail = reason.empty() ? std::string("killed before exit")
                                    : ("killed before exit; " + reason);
      }
      *out = SnapshotOfJobRecord(job);
    }
    // 真去杀进程：只改状态不杀进程的话 UI 显示已终止但命令还在跑。
    if (kill_now) engine_->KillBackgroundForJob(job_id);
    return Status();
  }

 private:
  Engine* engine_ = nullptr;
};

}  // namespace

// ------------------------------------------------- job_* 工具实例（装配层入口）
//
// 每个 Engine 一个 JobsTool：模型游标是「会话 x 作业」的状态，必须跟着引擎走。
// 用 g_jobs_tools 而不是 Engine 成员，是因为本轮不允许改 engine.h（它由别的改动
// 持有）；生命周期在 Engine::~Engine 里 ReleaseEngineJobsTool 结束（engine.cc）。
namespace {

std::mutex g_jobs_tool_mu;
std::map<Engine*, std::unique_ptr<tools::JobsTool>> g_jobs_tools;

}  // namespace

tools::JobsTool* EngineJobsTool(Engine* engine) {
  if (engine == nullptr) return nullptr;
  const std::lock_guard<std::mutex> lock(g_jobs_tool_mu);
  const auto it = g_jobs_tools.find(engine);
  if (it != g_jobs_tools.end()) return it->second.get();
  auto tool = std::make_unique<tools::JobsTool>(
      std::make_unique<EngineJobHost>(engine));
  tools::JobsTool* raw = tool.get();
  g_jobs_tools[engine] = std::move(tool);
  return raw;
}

void ReleaseEngineJobsTool(Engine* engine) {
  const std::lock_guard<std::mutex> lock(g_jobs_tool_mu);
  g_jobs_tools.erase(engine);
}

}  // namespace dsh
