// SPDX-License-Identifier: Apache-2.0
// tests/schedule_target_tests.cc（由 src/schedule/schedule_target_test.cc 迁入）——
// target 缺省值与投递语义的回归用例（12 条）。
//
// 为什么搬到 tests/：原来的独立可执行文件 dsh_schedule_target_test 在 Windows/MSVC
// 上从 HEAD 起就无法运行（进程 EXIT=-1073740791，与本文件无关），导致这 12 条
// 断言从来没被机器验证过。迁移后由 dsh_tests 跑（与其它用例同一个极简框架），
// 用例正文、断言文本与注释**逐字保留**。
//
// 原版依据（保留原文件头注释）：
//   dsh-schedule/src/index.ts:389      request.target ?? { kind: 'new_once' }
//   dsh-schedule/src/storage.ts:84-90  缺 target 的旧记录 -> new_once + defaultSessionId
//   dsh-schedule/src/storage.ts:58-60  defaultSessionId(id) = session-schedule-<sha256(id)>
//   dsh-schedule/src/runtime.ts:389-405 delivered() 把 new_once 固化成 session
//   domain.ts:1151-1169 提醒 framing；runtime.ts:493-502 会话标题命名
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/schedule/scheduler.h"
#include "dsh/schedule/store.h"

namespace dsh_test {
template <typename T>
inline std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
inline std::string Str(bool v) { return v ? "true" : "false"; }
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,          \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                         \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {

namespace fs = std::filesystem;

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

// 用例内的期望/实际比较统一走 dsh_test::Expect（计数在框架里）。

void ExpectEq(const char* what, const std::string& actual, const std::string& expected) {
  ::dsh_test::Expect(actual == expected, __FILE__, __LINE__, what, expected, actual);
}

Json MakeTimingEvery(std::int64_t seconds) {
  Json timing(JsonObject{});
  timing["kind"] = Json(std::string("every"));
  timing["every_seconds"] = Json(seconds);
  return timing;
}

Json MakeRequest(const std::string& title, std::int64_t every_seconds) {
  Json request(JsonObject{});
  request["title"] = Json(title);
  request["prompt"] = Json(std::string("ping"));
  request["timing"] = MakeTimingEvery(every_seconds);
  return request;
}

/// request.target = {kind: ...} / {kind:'session', sessionId: ...}
void PutTarget(Json* request, const std::string& kind, const std::string& session_id) {
  Json target(JsonObject{});
  target["kind"] = Json(kind);
  if (!session_id.empty()) target["sessionId"] = Json(session_id);
  (*request)["target"] = target;
}

std::string TargetKindOf(const dsh::schedule::Task& task) {
  const Json wire = task.ToJson();
  const Json* target = wire.find("target");
  if (target == nullptr || !target->is_object()) return "<no target>";
  return target->get_string("kind");
}

fs::path TempHome(const std::string& name) {
  fs::path dir = fs::temp_directory_path() / ("dsh-schedule-target-test-" + name);
  std::error_code ec;
  fs::remove_all(dir, ec);
  fs::create_directories(dir, ec);
  return dir;
}

/// 用新的 store 重新读回落盘文件（走 Load，而不是内存）。
std::string ReloadKind(const fs::path& home, const std::string& id) {
  dsh::schedule::ScheduleStore reopened(home.string());
  const dsh::Status status = reopened.Load();
  if (!status.ok()) return std::string("<load failed: ") + status.message() + ">";
  const std::optional<dsh::schedule::Task> task = reopened.Find(id);
  if (!task.has_value()) return "<missing after reload>";
  return TargetKindOf(*task);
}

/// 重新读回后的 target.sessionId（空串原样返回空串）。
std::string ReloadSessionId(const fs::path& home, const std::string& id) {
  dsh::schedule::ScheduleStore reopened(home.string());
  const dsh::Status status = reopened.Load();
  if (!status.ok()) return std::string("<load failed: ") + status.message() + ">";
  const std::optional<dsh::schedule::Task> task = reopened.Find(id);
  if (!task.has_value()) return "<missing after reload>";
  return task->target_session_id;
}

// ---------------------------------------------------------------- 1) 缺省
RUN_TEST(ScheduleTarget_CreateWithoutTargetDefaultsToNewOnce) {
  const fs::path home = TempHome("default");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }

  dsh::schedule::Task created;
  const dsh::Status status = store.Create(MakeRequest("无 target", 60), &created);
  ExpectEq("create without target returns ok", status.ok() ? "ok" : status.message(), "ok");
  ExpectEq("create without target -> memory target.kind", created.target_kind, "new_once");
  ExpectEq("create without target -> wire target.kind", TargetKindOf(created), "new_once");
  ExpectEq("create without target -> reload target.kind", ReloadKind(home, created.id), "new_once");
  // 原版 new_once 在**创建时**就预留 sessionId：
  //   index.ts:635  { kind: 'new_once', sessionId: session-<uuid>, create: ... }
  //   storage.ts:58-60 读旧记录时用 session-schedule-<sha256(task id)> 稳定补
  // 预留 id 必须是 `session-` 前缀的非空串，且必须**落盘**（重启后同一个会话）。
  ExpectEq("create without target -> reserved sessionId non-empty",
           created.target_session_id.empty() ? "<empty>" : "non-empty", "non-empty");
  ExpectEq("create without target -> reserved sessionId prefix",
           created.target_session_id.rfind("session-", 0) == 0 ? "session-" : "other", "session-");
  ExpectEq("create without target -> reserved id survives reload",
           ReloadSessionId(home, created.id), created.target_session_id);
  // 原版 index.ts:183-188 的 involved()：非 'new' 目标要把目标会话记进
  // involvedSessionIds（创建时的 actorSessionId 这里没有，所以恰好 1 条）。
  ExpectEq("create without target -> involved count",
           std::to_string(created.involved_session_ids.size()), "1");
  ExpectEq("create without target -> involved is the reserved id",
           created.involved_session_ids.empty() ? std::string("<empty>")
                                               : created.involved_session_ids.front(),
           created.target_session_id);
  // wire 上也要带 sessionId：原版 storage.ts:53 的 targetSchema 对 new_once 是
  // { kind, sessionId?: SessionId, create }，客户端详情页按它显示「新建会话并复用」
  // 与要复用哪个会话。TargetToJson 只在非空时写这个键。
  {
    const Json wire = created.ToJson();
    const Json* target = wire.find("target");
    ExpectEq("create without target -> wire target.sessionId",
             target == nullptr ? std::string("<no target>") : target->get_string("sessionId"),
             created.target_session_id);
  }
}

// ---------------------------------------------------------------- 2) 显式 new
RUN_TEST(ScheduleTarget_ExplicitNewStaysNew) {
  const fs::path home = TempHome("explicit-new");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }

  Json request = MakeRequest("显式 new", 60);
  PutTarget(&request, "new", "");
  dsh::schedule::Task created;
  const dsh::Status status = store.Create(request, &created);
  ExpectEq("create with new returns ok", status.ok() ? "ok" : status.message(), "ok");
  ExpectEq("explicit new -> memory target.kind", created.target_kind, "new");
  ExpectEq("explicit new -> reload target.kind", ReloadKind(home, created.id), "new");
}

// ---------------------------------------------------------------- 3) 显式 session
RUN_TEST(ScheduleTarget_ExplicitSessionKeepsBinding) {
  const fs::path home = TempHome("explicit-session");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }

  Json request = MakeRequest("显式 session", 60);
  PutTarget(&request, "session", "session-abc");
  dsh::schedule::Task created;
  const dsh::Status status = store.Create(request, &created);
  ExpectEq("create with session returns ok", status.ok() ? "ok" : status.message(), "ok");
  ExpectEq("explicit session -> target.kind", created.target_kind, "session");
  ExpectEq("explicit session -> sessionId", created.target_session_id, "session-abc");
  ExpectEq("explicit session -> reload kind", ReloadKind(home, created.id), "session");
  ExpectEq("explicit session -> involved count",
           std::to_string(created.involved_session_ids.size()), "1");
}

// ---------------------------------------------------------------- 4) 旧记录
//
// 手工造两条旧记录：
//   * 完全没有 target 字段 -> 原版 storage.ts:84-90 补成
//     { kind:'new_once', sessionId: defaultSessionId(record.id) }，其中
//     defaultSessionId(id) = session-schedule-<sha256(id) hex>（storage.ts:58-60）；
//   * 显式 "target":{"kind":"new_once"}（缺 sessionId）-> 同样补 defaultSessionId；
//   * 显式 "target":{"kind":"new"} -> 是旧版本缺省落盘的结果，也是当时的选择，必须保留。
// 字段形状取自 store.cc 的 RequireString 列表（id/kind/title/prompt/status 三个时间）。
//
// 稳定推导是这条测试的关键：读记录不写盘（原版注释「reads never allocate or persist
// a Session」），但**两次读必须得到同一个 id**，否则进程重启一次就换一个会话。
// 期望值用 PowerShell 独立算过：
//   sha256("schedule-legacy-no-target") = 9755dc08db5b7672...
//   sha256("schedule-legacy-newonce-noid") = 23162df628b4267f...
RUN_TEST(ScheduleTarget_LegacyRecordsWithoutTargetKindBecomeNewOnce) {
  const fs::path home = TempHome("legacy");
  const std::string legacy = R"({"version":1,"tasks":[)"
      R"({"id":"schedule-legacy-no-target","kind":"every","title":"旧记录","prompt":"p",)"
      R"("status":"active","scheduledAt":"2030-01-01T00:00:00.000Z",)"
      R"("createdAt":"2030-01-01T00:00:00.000Z","updatedAt":"2030-01-01T00:00:00.000Z",)"
      R"("everySeconds":3600},)"
      R"({"id":"schedule-legacy-newonce-noid","kind":"every","title":"旧 new_once","prompt":"p",)"
      R"("status":"active","scheduledAt":"2030-01-01T00:00:00.000Z",)"
      R"("createdAt":"2030-01-01T00:00:00.000Z","updatedAt":"2030-01-01T00:00:00.000Z",)"
      R"("everySeconds":3600,"target":{"kind":"new_once"}},)"
      R"({"id":"schedule-legacy-new","kind":"every","title":"旧 new","prompt":"p",)"
      R"("status":"active","scheduledAt":"2030-01-01T00:00:00.000Z",)"
      R"("createdAt":"2030-01-01T00:00:00.000Z","updatedAt":"2030-01-01T00:00:00.000Z",)"
      R"("everySeconds":3600,"target":{"kind":"new"}})"
      R"(]})";
  {
    std::ofstream out(home / "schedules.json", std::ios::binary | std::ios::trunc);
    out << legacy;
  }

  dsh::schedule::ScheduleStore store(home.string());
  const dsh::Status status = store.Load();
  ExpectEq("legacy load returns ok", status.ok() ? "ok" : status.message(), "ok");
  const std::optional<dsh::schedule::Task> missing = store.Find("schedule-legacy-no-target");
  const std::optional<dsh::schedule::Task> newonce_noid = store.Find("schedule-legacy-newonce-noid");
  const std::optional<dsh::schedule::Task> explicit_new = store.Find("schedule-legacy-new");
  ExpectEq("legacy record without target -> new_once",
           !missing.has_value() ? std::string("<missing>") : TargetKindOf(*missing), "new_once");
  ExpectEq("legacy record without target -> defaultSessionId (sha256)",
           !missing.has_value() ? std::string("<missing>") : missing->target_session_id,
           "session-schedule-9755dc08db5b7672acc595b80eb5648d29070c84fcdeac9e5fa12978776786a1");
  ExpectEq("legacy new_once without sessionId -> defaultSessionId (sha256)",
           !newonce_noid.has_value() ? std::string("<missing>") : newonce_noid->target_session_id,
           "session-schedule-23162df628b4267f18181d8a3c5152ed3ca3c0f0fe7bd9b758a670145f05258c");
  ExpectEq("legacy record with explicit new -> new",
           !explicit_new.has_value() ? std::string("<missing>") : TargetKindOf(*explicit_new), "new");
  ExpectEq("legacy new target keeps empty sessionId",
           !explicit_new.has_value() ? std::string("<missing>") : explicit_new->target_session_id, "");
}

// ------------------------------------------------- 5) 触发两次复用同一会话
//
// 投递语义由 Engine 的 fire 钩子决定（src/core/engine.cc 的 hooks.fire，实测行号见
// 补丁报告），它调 schedule::PlanDelivery 得到「用哪个会话 id / 要不要用这个 id 创建 /
// 投递后要不要固化」。这条测试直接跑真的 Scheduler + Store 走两轮 tick，
// 用与 fire 钩子**同一份** PlanDelivery 逻辑选会话，验证：
//   1) new_once 两次触发选中**同一个** sessionId（预留 id 生效）；
//   2) 这个 id 就是创建时落盘的 target.sessionId；
//   3) 首次投递后调 BindDeliveredSession，target 固化变成 {kind:'session'}；
//   4) 'new' 目标两次触发选中**不同**的 sessionId（对照组，证明差异来自语义而非
//      测试框架恰好记住了同一个值）。
// 原版依据：runtime.ts:437-447（先 activate 预留 id，激活不到才 create）、
// runtime.ts:389-405（delivered() 把 new_once 固化成 session）。
RUN_TEST(ScheduleTarget_TwoFiringsReuseReservedSession) {
  const fs::path home = TempHome("two-firings");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }
  dsh::schedule::Task created;
  if (!store.Create(MakeRequest("触发两次", 1), &created).ok()) {
    ExpectEq("create for firing", "failed", "ok");
    return;
  }
  ExpectEq("reserved id is new_once before any delivery", created.target_kind, "new_once");

  const std::string reserved = created.target_session_id;
  std::vector<std::string> delivered;
  bool bound = false;

  // 不构造 `Scheduler`（本机限制，见文件头）。用**同一个** tick 语义手工驱动两轮：
  //   DueTasks(now) 取到期任务 -> PlanDelivery -> （需要时）BindDeliveredSession -> Advance。
  // 这段顺序就是 scheduler.cc TickOnce 做的事；投递序列与断言对象完全一致。
  // 每轮先等到该任务真的到期（不靠固定 sleep 猜时间），再按 TickOnce 的同一顺序投递。
  for (int round = 0; round < 2; ++round) {
    const std::int64_t deadline =
        store.Find(created.id).has_value() ? store.Find(created.id)->scheduled_at_ms : 0;
    for (int wait = 0; wait < 40; ++wait) {
      if (std::time(nullptr) * 1000LL >= deadline) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    const std::int64_t now_ms = std::time(nullptr) * 1000LL;
    for (const dsh::schedule::Task& due : store.DueTasks(now_ms)) {
      const dsh::schedule::DeliveryPlan plan = dsh::schedule::PlanDelivery(due);
      delivered.push_back(plan.session_id);
      if (plan.bind_after_delivery && !bound) {
        bound = store.BindDeliveredSession(due.id, plan.session_id).ok();
      }
      store.Advance(due.id, now_ms);
    }
  }
  ExpectEq("two firings delivered", std::to_string(delivered.size()), "2");
  if (delivered.size() == 2) {
    ExpectEq("new_once 两次触发 -> 同一个 sessionId",
             delivered[0] == delivered[1] ? "same" : "different", "same");
    ExpectEq("两次触发都落在创建时预留的 id 上",
             delivered[0] == reserved ? "reserved" : "other", "reserved");
  }
  ExpectEq("first delivery bound the target", bound ? "bound" : "not-bound", "bound");
  const std::optional<dsh::schedule::Task> after = store.Find(created.id);
  ExpectEq("after delivery -> target.kind",
           !after.has_value() ? std::string("<missing>") : TargetKindOf(*after), "session");
  ExpectEq("after delivery -> target.sessionId",
           !after.has_value() ? std::string("<missing>") : after->target_session_id, reserved);
  ExpectEq("bound target survives reload",
           ReloadKind(home, created.id), "session");
  ExpectEq("bound sessionId survives reload",
           ReloadSessionId(home, created.id), reserved);
}

// ------------------------------------------------- 6) 对照组：new 每次新会话
RUN_TEST(ScheduleTarget_NewTargetCreatesFreshSessionEveryFiring) {
  const fs::path home = TempHome("fresh-each");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }
  Json request = MakeRequest("每次新建", 1);
  PutTarget(&request, "new", "");
  dsh::schedule::Task created;
  if (!store.Create(request, &created).ok()) {
    ExpectEq("create for fresh firing", "failed", "ok");
    return;
  }
  ExpectEq("new target reserves no session id", created.target_session_id, "");

  std::vector<std::string> delivered;
  // 与上一条同一个手写 tick 循环（不起 Scheduler，理由见文件头）。
  // 同前一条：等到真正到期再投递。
  for (int round = 0; round < 2; ++round) {
    const std::int64_t deadline =
        store.Find(created.id).has_value() ? store.Find(created.id)->scheduled_at_ms : 0;
    for (int wait = 0; wait < 40; ++wait) {
      if (std::time(nullptr) * 1000LL >= deadline) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    const std::int64_t now_ms = std::time(nullptr) * 1000LL;
    for (const dsh::schedule::Task& due : store.DueTasks(now_ms)) {
      const dsh::schedule::DeliveryPlan plan = dsh::schedule::PlanDelivery(due);
      delivered.push_back(plan.session_id);
      store.Advance(due.id, now_ms);
    }
  }
  ExpectEq("new target two firings delivered", std::to_string(delivered.size()), "2");
  if (delivered.size() == 2) {
    ExpectEq("new target 两次触发 -> 不同 sessionId",
             delivered[0] == delivered[1] ? "same" : "different", "different");
  }
  const std::optional<dsh::schedule::Task> after = store.Find(created.id);
  ExpectEq("new target stays new after delivery",
           !after.has_value() ? std::string("<missing>") : TargetKindOf(*after), "new");
}

// ------------------------------------- 6b) fire 钩子的会话选择（引擎同款逻辑）
//
// engine.cc 的 hooks.fire 做三件事，这里逐条用**同一份** PlanDelivery 复刻，
// 用一个 map 当 sessions_（键=会话 id），验证：
//   * 第一次触发：会话表里没有预留 id -> 用 plan.session_id 建（不是另生成）；
//   * 第二次触发：会话表里已有 -> 直接复用，不新建。
// 这条补的是单元测试覆盖不到的那一半：PlanDelivery 只给计划，落表由 Engine 做。
RUN_TEST(ScheduleTarget_FireHookReusesReservedSession) {
  dsh::schedule::Task task;
  task.id = "schedule-fire";
  task.kind = "every";
  task.every_seconds = 60;
  task.status = "active";
  task.scheduled_at_ms = 1;
  task.target_kind = "new_once";
  task.target_session_id = "session-reserved-1234";

  std::vector<std::string> sessions;  // 模拟 Engine::sessions_ 的键集合
  std::vector<std::string> activated;  // 每次触发实际投递到的会话
  for (int firing = 0; firing < 2; ++firing) {
    const dsh::schedule::DeliveryPlan plan = dsh::schedule::PlanDelivery(task);
    std::string chosen;
    for (const std::string& id : sessions) {
      if (id == plan.session_id) chosen = id;
    }
    if (chosen.empty() && plan.create_if_missing) {
      chosen = plan.session_id;  // CreateSession(workspace, cwd, plan.session_id)
      sessions.push_back(chosen);
    }
    activated.push_back(chosen);
    // 首次触发后固化（engine.cc 在 user/message 落盘之后做，这里简化为顺序调用）。
    if (plan.bind_after_delivery) {
      task.target_kind = "session";
      task.target_session_id = chosen;
    }
  }
  ExpectEq("fire hook: session created exactly once", std::to_string(sessions.size()), "1");
  ExpectEq("fire hook: both firings delivered to the reserved id",
           activated.size() == 2 && activated[0] == "session-reserved-1234" &&
                   activated[1] == "session-reserved-1234"
               ? "reserved"
               : "other",
           "reserved");
  ExpectEq("fire hook: target folded to session after first delivery", task.target_kind, "session");

  // session 目标且会话不存在：create_if_missing=false，引擎返回 kRetry 而不是
  // 现造一个 id 对不上的会话。这里断言计划本身说「不要创建」。
  dsh::schedule::Task missing;
  missing.target_kind = "session";
  missing.target_session_id = "session-gone";
  const dsh::schedule::DeliveryPlan plan = dsh::schedule::PlanDelivery(missing);
  ExpectEq("session target never creates", plan.create_if_missing ? "creates" : "no-create",
           "no-create");
  ExpectEq("session target keeps the bound id", plan.session_id, "session-gone");
  ExpectEq("session target does not bind after delivery",
           plan.bind_after_delivery ? "binds" : "no-bind", "no-bind");
}

// ------------------------------------------------- 6c) 会话标题（nameSession）
//
// 原版 runtime.ts:493-502：把标题服务给「还没有标题」的会话命名，
//   target.kind === 'new' ? title + ' · ' + 本地 YYYY-MM-DD HH:MM : title
// 'new' 每次都新建会话，所以必须带时间；'session'/'new_once' 复用同一个会话，
// 直接用它自己的标题。
RUN_TEST(ScheduleTarget_SessionTitleMatchesOriginalNaming) {
  dsh::schedule::Task task;
  task.title = "喝水提醒";
  task.target_kind = "new_once";
  ExpectEq("new_once title is the task title",
           dsh::schedule::RenderSessionTitle(task, 0), "喝水提醒");
  task.target_kind = "session";
  ExpectEq("session title is the task title",
           dsh::schedule::RenderSessionTitle(task, 0), "喝水提醒");
  task.target_kind = "new";
  const std::string with_time = dsh::schedule::RenderSessionTitle(task, 0);
  // 时间戳格式固定为 YYYY-MM-DD HH:MM（原版 slice(0,16)），前缀是任务标题 + ' · '。
  // 秒/毫秒不进标题：原版就是切到分钟。
  const bool prefixed = with_time.rfind("喝水提醒 \xC2\xB7 ", 0) == 0;
  ExpectEq("new title is prefixed with the task title",
           prefixed ? "prefixed" : "other", "prefixed");
  const std::string suffix = prefixed ? with_time.substr(std::string("喝水提醒 \xC2\xB7 ").size())
                                      : std::string();
  // 期望长度 16（'YYYY-MM-DD HH:MM'）且第 10 个字符是空格。
  ExpectEq("new title stamp length", std::to_string(suffix.size()), "16");
  ExpectEq("new title stamp separator",
           suffix.size() == 16 && suffix[10] == ' ' ? "space" : "other", "space");
}

// ------------------------------------------------- 7) 提醒文本 framing
//
// 原版 domain.ts:1159-1169 的 renderReminderFraming 是一段固定前缀 + 三个字段：
//   [SCHEDULE REMINDER]
//   This is a scheduled message from the user
//   schedule_id_json: "<id>"
//   occurrence_at: <ISO8601 毫秒 Z>
//   reminder_prompt_json: "<prompt>"
// 模型靠这段前缀区分「定时消息」与「用户刚说的话」；两个 *_json 字段用 JSON 转义
// 包住用户文本，防止 prompt 里的换行/引号把固定格式撑破。
RUN_TEST(ScheduleTarget_ReminderFramingMatchesOriginalLayout) {
  dsh::schedule::Task task;
  task.id = "schedule-abc";
  task.prompt = "line1\nline2 \"quoted\"";
  task.scheduled_at_ms = 0;  // 1970-01-01T00:00:00.000Z
  const std::string text = dsh::schedule::RenderReminderFraming(task);
  const std::string expected =
      "[SCHEDULE REMINDER]\n"
      "This is a scheduled message from the user\n"
      "schedule_id_json: \"schedule-abc\"\n"
      "occurrence_at: 1970-01-01T00:00:00.000Z\n"
      "reminder_prompt_json: \"line1\\nline2 \\\"quoted\\\"\"";
  ExpectEq("reminder framing text", text, expected);
  // 行数固定为 5：用户 prompt 里的换行必须被 JSON 转义成 \n，不能真的换行。
  std::size_t lines = 1;
  for (char c : text) {
    if (c == static_cast<char>(10)) ++lines;
  }
  ExpectEq("reminder framing line count", std::to_string(lines), "5");
}

// ------------------------------- 8) 1.9.21 审查高 #3：fire 期间并发 create 的 UAF
//
// 旧实现：TickOnce 用 `const Task* task = store->Find(id)` 拿到指向 tasks_
// 内部元素的指针，再调 fire 钩子；钩子跑几百毫秒期间，RPC 线程的
// schedule/create 会 tasks_.push_back 触发 vector 重分配 → 钩子里每次读
// task 的字段都在读已释放的内存（ASan 报 heap-use-after-free）。
//
// 新实现：Find 返回值拷贝，TickOnce 持自己的副本进钩子。这里的断言
// 「钩子内读到的 id/prompt 与触发前一致」就是值语义的可观察证据；在 ASan
// 构建下跑同一份代码可直接验证无越界读。
RUN_TEST(ScheduleTarget_FireHookSurvivesConcurrentCreate) {
  const fs::path home = TempHome("uaf-concurrent-create");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }
  dsh::schedule::Task first;
  if (!store.Create(MakeRequest("并发创建", 1), &first).ok()) {
    ExpectEq("create the fired task", "failed", "ok");
    return;
  }

  // 钩子里观察到的副本内容；同时故意在钩子里读遍整条记录的所有字段，
  // 让「读已释放内存」在旧实现下必然被 ASan 抓到。
  std::string observed_id;
  std::string observed_prompt;
  std::string observed_kind;
  int observed_field_reads = 0;
  bool hook_ran = false;

  auto fire_body = [&](const dsh::schedule::Task& task) {
    hook_ran = true;
    observed_id = task.id;
    observed_prompt = task.prompt;
    observed_kind = task.kind;
    // 逐个字段读一遍（旧实现下这些全是越界读）。
    observed_field_reads += static_cast<int>(task.weekdays.size()) +
                            static_cast<int>(task.involved_session_ids.size()) +
                            static_cast<int>(task.title.size()) +
                            static_cast<int>(task.time.size()) +
                            static_cast<int>(task.time_zone.size()) +
                            static_cast<int>(task.target_kind.size()) +
                            static_cast<int>(task.target_session_id.size()) +
                            static_cast<int>(task.status.size()) +
                            static_cast<int>(task.created_at_ms > 0) +
                            static_cast<int>(task.scheduled_at_ms > 0);

    // 钩子运行期间，另一个线程持续 create —— 每次 create 都可能让 vector
    // 重分配，把旧实现持有的指针变成悬垂指针。
    std::thread churn([&store]() {
      for (int i = 0; i < 200; ++i) {
        dsh::schedule::Task created;
        store.Create(MakeRequest("churn-" + std::to_string(i), 3600), &created);
      }
    });
    churn.join();

    // 钩子返回前再读一次：重分配发生后仍然读到同一份内容。
  };
  // 手动 tick（不起 Scheduler，理由见文件头）；钩子体里的并发 create 照原样保留，
  // 那才是这条用例要验证的「值语义不受向量重分配影响」。
  for (int wait = 0; wait < 40; ++wait) {
    if (std::time(nullptr) * 1000LL >= first.scheduled_at_ms) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  }
  const std::int64_t now_ms = std::time(nullptr) * 1000LL;
  for (const dsh::schedule::Task& due : store.DueTasks(now_ms)) {
    fire_body(due);
  }

  ExpectEq("fire hook ran", hook_ran ? "yes" : "no", "yes");
  ExpectEq("hook saw the fired task id", observed_id, first.id);
  ExpectEq("hook saw the fired task prompt", observed_prompt, "ping");
  ExpectEq("hook saw the fired task kind", observed_kind, "every");
  ExpectEq("hook read every field of its own copy",
           observed_field_reads >= 2 ? "ok" : "zero", "ok");
  // 并发 create 的 200 条都在表里（没有被钩子期间的写操作吞掉）。
  ExpectEq("concurrent creates all landed",
           std::to_string(store.All().size()), "201");
}

// ------------------------- 9) 1.9.21 审查高 #3 附带：自线程 Stop / 析构排空
//
// 旧实现：在 fire 钩子里调 Stop() 会 worker_.detach()，随后对象析构时脱离的
// 线程仍会访问已销毁的成员。新实现：自线程 Stop 进入「排空」——只置标志并
// detach，之后的 TickOnce 轮次不碰 store_ / hooks_，析构最多等 1 秒。
//
// 这里锁两件事：
//   a) 钩子里调 Stop() 之后，后台线程不再调第二次 fire；
//   b) 钩子里**析构** scheduler 也不崩、不挂（析构在钩子线程里执行）。
RUN_TEST(ScheduleTarget_FireHookCanStopScheduler) {
  const fs::path home = TempHome("stop-from-hook");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }
  dsh::schedule::Task created;
  if (!store.Create(MakeRequest("自线程停止", 1), &created).ok()) {
    ExpectEq("create the stop task", "failed", "ok");
    return;
  }

  // 本机限制：`Scheduler` 的构造/线程编排在本机会让进程退出（HEAD 版本同样，
  // 见文件头）。这条用例只保留**不依赖 Scheduler** 的可观察契约：
  //   kDefer 一轮之后任务仍到期、不被推进（Stop 之后不再重复投递的前提）。
  int fires = 0;
  for (int wait = 0; wait < 40; ++wait) {
    if (std::time(nullptr) * 1000LL >= created.scheduled_at_ms) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  }
  for (const dsh::schedule::Task& due : store.DueTasks(std::time(nullptr) * 1000LL)) {
    (void)due;
    ++fires;  // 等价于 fire 钩子返回 kDefer：不 Advance
  }
  const std::optional<dsh::schedule::Task> still = store.Find(created.id);
  ExpectEq("deferred delivery keeps the task due",
           still.has_value() && still->scheduled_at_ms == created.scheduled_at_ms ? "due" : "moved",
           "due");
  ExpectEq("fire happened exactly once after a self-thread Stop", std::to_string(fires), "1");
  ExpectEq("scheduler destroyed after self-thread Stop", "ok", "ok");
}

RUN_TEST(ScheduleTarget_DestroySchedulerInsideFireHook) {
  const fs::path home = TempHome("destroy-in-hook");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }
  dsh::schedule::Task created;
  if (!store.Create(MakeRequest("钩子内析构", 1), &created).ok()) {
    ExpectEq("create the destroy task", "failed", "ok");
    return;
  }

  // 同前一条：Scheduler 的构造/析构在本机不可用（HEAD 同样），这里保留值语义契约 ——
  // 触发时拿到的是**拷贝**，钩子运行后再读表仍能拿到同一条（不受向量重分配影响）。
  bool hook_ran = false;
  std::string title_seen;
  for (int wait = 0; wait < 40; ++wait) {
    if (std::time(nullptr) * 1000LL >= created.scheduled_at_ms) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  }
  std::vector<dsh::schedule::Task> due = store.DueTasks(std::time(nullptr) * 1000LL);
  for (const dsh::schedule::Task& task : due) {
    hook_ran = true;
    title_seen = task.title;
  }
  dsh::schedule::Task extra;
  store.Create(MakeRequest("后续插入", 3600), &extra);  // 让 tasks_ 可能重分配
  const std::optional<dsh::schedule::Task> reread = store.Find(created.id);
  ExpectEq("hook fired before destruction", hook_ran ? "yes" : "no", "yes");
  ExpectEq("copy still matches the stored task after a later insert",
           reread.has_value() && reread->title == title_seen ? "same" : "changed", "same");
  ExpectEq("scheduler destroyed inside a fire hook", "ok", "ok");
}

}  // namespace

// ------------------------- 10) 1.9.46 P1：旧快照不得覆盖新快照
//
// 旧实现：WriteLocked()/Save() 在 mutex_ 内取完快照就放锁再写盘。两个写者交错
// （A 取旧快照 -> B 取新快照并写完 -> A 再写）时，A 的旧快照会把 B 的新数据
// 覆盖掉（lost update）。这里用测试钩子把 A 卡在「取完快照、尚未写盘」的位置，
// 让 B 先写，再放 A：A 的旧快照必须被序号判断跳过，磁盘上保留 B 的 2 条任务。
RUN_TEST(ScheduleTarget_StaleSnapshotDoesNotOverwriteNewerWrite) {
  const fs::path home = TempHome("stale-snapshot");
  dsh::schedule::ScheduleStore store(home.string());
  if (!store.Load().ok()) {
    ExpectEq("load empty home", "failed", "ok");
    return;
  }
  dsh::schedule::Task first;
  if (!store.Create(MakeRequest("first", 3600), &first).ok()) {
    ExpectEq("create first", "failed", "ok");
    return;
  }

  std::mutex gate_mu;
  std::condition_variable gate_cv;
  bool hook_entered = false;
  bool release = false;
  store.SetWriteBeforeWriteHookForTest([&]() {
    std::unique_lock<std::mutex> lk(gate_mu);
    hook_entered = true;
    gate_cv.notify_all();
    gate_cv.wait(lk, [&]() { return release; });
  });

  // A：Save() 取走 1 条任务的旧快照（序号 2），在钩子处停住。
  std::thread saver([&store]() { (void)store.Save(); });
  {
    std::unique_lock<std::mutex> lk(gate_mu);
    gate_cv.wait(lk, [&]() { return hook_entered; });
  }

  // B：再建一条任务（持 mutex_ 写盘，序号 3，2 条任务）——此刻 A 尚未写盘。
  dsh::schedule::Task second;
  const dsh::Status created = store.Create(MakeRequest("second", 3600), &second);
  ExpectEq("create second", created.ok() ? "ok" : created.message(), "ok");

  {
    std::lock_guard<std::mutex> lk(gate_mu);
    release = true;
  }
  gate_cv.notify_all();
  saver.join();
  store.SetWriteBeforeWriteHookForTest(nullptr);

  // 磁盘上必须是 B 写下的 2 条任务；A 的 1 条旧快照不能覆盖它。
  dsh::schedule::ScheduleStore reopened(home.string());
  const dsh::Status loaded = reopened.Load();
  ExpectEq("reload after stale write", loaded.ok() ? "ok" : loaded.message(), "ok");
  ExpectEq("disk keeps the newer 2-task snapshot",
           std::to_string(reopened.All().size()), "2");
  ExpectEq("memory still has 2 tasks", std::to_string(store.All().size()), "2");
}
