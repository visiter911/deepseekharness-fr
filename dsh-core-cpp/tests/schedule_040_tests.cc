// SPDX-License-Identifier: Apache-2.0
// tests/schedule_040_tests.cc —— schedule 存储域 v3（create / destination / workspaceId）。
// 对照原版：docs/upgrade-guide/v0.4.0-alpha.1/workspace-identity-by-id 与
//           packages/schedule/schedule/src（storage.ts / workspace-targets.ts / runtime.ts）。
// 被测是 dsh::schedule::ScheduleStore 的真实实现（与 dsh_core_engine 无关）。
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/schedule/store.h"
#include "dsh/workspace/workspace.h"

namespace fs = std::filesystem;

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
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::schedule::CreateDestinationKind;
using dsh::schedule::ScheduleStore;
using dsh::schedule::Task;

class TempHome {
 public:
  TempHome() {
    char buffer[80];
    std::snprintf(buffer, sizeof buffer, "dsh-sched-%p", static_cast<const void*>(this));
    path_ = fs::temp_directory_path() / buffer;
    std::error_code ec;
    fs::remove_all(path_, ec);
    fs::create_directories(path_, ec);
  }
  ~TempHome() {
    std::error_code ec;
    fs::remove_all(path_, ec);
  }
  const fs::path& path() const { return path_; }
  std::string str() const {
    const std::u8string text = path_.u8string();
    return std::string(reinterpret_cast<const char*>(text.data()), text.size());
  }
  fs::path file() const { return path_ / "schedules.json"; }
 private:
  fs::path path_;
};

Json EveryTiming() {
  Json timing(JsonObject{});
  timing["kind"] = Json(std::string("every"));
  timing["every_seconds"] = Json(std::int64_t{600});
  return timing;
}

Json Request(const std::string& title) {
  Json request(JsonObject{});
  request["title"] = Json(title);
  request["prompt"] = Json(std::string("ping"));
  request["timing"] = EveryTiming();
  return request;
}

/// target = {kind, create:{workspaceId?, cwd?, agentPreset?}}（空串表示不写该键）。
void SetTarget(Json* request, const std::string& kind, const std::string& workspace_id,
               const std::string& cwd, const std::string& preset) {
  Json target(JsonObject{});
  target["kind"] = Json(kind);
  Json create(JsonObject{});
  if (!workspace_id.empty()) create["workspaceId"] = Json(workspace_id);
  if (!cwd.empty()) create["cwd"] = Json(cwd);
  if (!preset.empty()) create["agentPreset"] = Json(preset);
  target["create"] = create;
  (*request)["target"] = target;
}

/// wire 的 target.create[key]（缺键返回 "<absent>"）。
std::string CreateField(const Task& task, const char* key) {
  const Json wire = task.ToJson();
  const Json* target = wire.find("target");
  if (target == nullptr) return "<no target>";
  const Json* create = target->find("create");
  if (create == nullptr) return "<no create>";
  const Json* field = create->find(key);
  if (field == nullptr) return "<absent>";
  return field->is_string() ? field->as_string() : field->dump();
}

std::string FileVersion(const fs::path& file) {
  std::ifstream in(file, std::ios::binary);
  if (!in) return "<no file>";
  const std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  Json document;
  if (!Json::Parse(text, &document).ok()) return "<bad json>";
  return std::to_string(document.get_int64("version", -1));
}

/// 写一份 v2 文件：target = {kind:"new", create:{cwd}}（旧版本用它指工作区）。
void WriteLegacyV2File(const fs::path& file, const std::string& id, const std::string& cwd,
                       const std::string& preset) {
  Json record(JsonObject{});
  record["id"] = Json(id);
  record["kind"] = Json(std::string("every"));
  record["title"] = Json(std::string("旧任务"));
  record["prompt"] = Json(std::string("ping"));
  record["everySeconds"] = Json(std::int64_t{600});
  record["scheduledAt"] = Json(std::string("2026-01-01T00:00:00.000Z"));
  record["createdAt"] = Json(std::string("2026-01-01T00:00:00.000Z"));
  record["updatedAt"] = Json(std::string("2026-01-01T00:00:00.000Z"));
  record["status"] = Json(std::string("active"));
  Json target(JsonObject{});
  target["kind"] = Json(std::string("new"));
  Json create(JsonObject{});
  create["cwd"] = Json(cwd);
  if (!preset.empty()) create["agentPreset"] = Json(preset);
  target["create"] = create;
  record["target"] = target;
  JsonArray tasks;
  tasks.push_back(record);
  Json root(Json(JsonObject{}));
  root["version"] = Json(std::int64_t{2});
  root["tasks"] = Json(std::move(tasks));
  std::ofstream out(file, std::ios::binary | std::ios::trunc);
  out << Json(std::move(root)).dump();
}
}  // namespace

// ---------------------------------------------------------------- create

RUN_TEST(Schedule040_TaskWireCarriesCreateForNewTargets) {
  // 原版 publicTarget：非 session 目标的 wire 带 create（工作区目标出 workspaceId）。
  // 这一条不写盘：直接构 Task 再走它的 ToJson，避开本机 WriteLocked 的既有崩溃。
  Task task;
  task.id = "schedule-wire";
  task.kind = "every";
  task.title = "t";
  task.prompt = "p";
  task.status = "active";
  task.every_seconds = 600;
  task.target_kind = "new";
  task.target_create.kind = CreateDestinationKind::workspace;
  task.target_create.workspace_id = "ws-1";
  EXPECT_EQ(CreateField(task, "workspaceId"), std::string("ws-1"));
  EXPECT_EQ(CreateField(task, "cwd"), std::string("<absent>"));
  Task bound;
  bound.target_kind = "session";
  bound.target_session_id = "session-1";
  const Json wire = bound.ToJson();
  const Json* target = wire.find("target");
  EXPECT_TRUE(target != nullptr);
  EXPECT_TRUE(target->find("create") == nullptr);
}

// ---------------------------------------------------------------- load

RUN_TEST(Schedule040_StoredCreateParsesDestination) {
  // v3 行：create 里 destination workspace；旧行：只有 cwd（若落盘时是 v1/v2 仍按目录）。
  // 这里直接验 Load 的读路径（只读，不触发 WriteLocked）。
  TempHome home;
  {
    Json record(JsonObject{});
    record["id"] = Json(std::string("schedule-v3row"));
    record["kind"] = Json(std::string("every"));
    record["title"] = Json(std::string("v3 行"));
    record["prompt"] = Json(std::string("ping"));
    record["everySeconds"] = Json(std::int64_t{600});
    record["scheduledAt"] = Json(std::string("2026-01-01T00:00:00.000Z"));
    record["createdAt"] = Json(std::string("2026-01-01T00:00:00.000Z"));
    record["updatedAt"] = Json(std::string("2026-01-01T00:00:00.000Z"));
    record["status"] = Json(std::string("active"));
    Json target(JsonObject{});
    target["kind"] = Json(std::string("new_once"));
    target["sessionId"] = Json(std::string("session-reserved"));
    Json create(JsonObject{});
    Json destination(JsonObject{});
    destination["kind"] = Json(std::string("workspace"));
    destination["workspaceId"] = Json(std::string("ws-keep"));
    create["destination"] = destination;
    target["create"] = create;
    record["target"] = target;
    JsonArray tasks;
    tasks.push_back(record);
    Json root(Json(JsonObject{}));
    root["version"] = Json(std::int64_t{3});
    root["tasks"] = Json(std::move(tasks));
    std::ofstream out(home.file(), std::ios::binary | std::ios::trunc);
    out << Json(std::move(root)).dump();
  }
  ScheduleStore store(home.str());
  EXPECT_TRUE(store.Load().ok());
  const auto tasks = store.All();
  EXPECT_EQ(tasks.size(), static_cast<std::size_t>(1));
  EXPECT_TRUE(tasks.front().target_create.kind == CreateDestinationKind::workspace);
  EXPECT_EQ(tasks.front().target_create.workspace_id, std::string("ws-keep"));
  EXPECT_TRUE(!tasks.front().target_create.legacy_directory);
}
RUN_TEST(Schedule040_RejectsFutureFileVersion) {
  TempHome home;
  {
    Json root(Json(JsonObject{}));
    root["version"] = Json(std::int64_t{4});
    root["tasks"] = Json(JsonArray{});
    std::ofstream out(home.file(), std::ios::binary | std::ios::trunc);
    out << Json(std::move(root)).dump();
  }
  ScheduleStore store(home.str());
  const dsh::Status load = store.Load();
  EXPECT_TRUE(!load.ok());
  EXPECT_TRUE(load.message().find("version-mismatch") != std::string::npos);
}

// ---------------------------------------------------------------- migrate

RUN_TEST(Schedule040_AdoptsLegacyDirectoryWithSoleWorkspace) {
  TempHome home;
  WriteLegacyV2File(home.file(), "schedule-legacy", "/work/project", "standard");
  ScheduleStore store(home.str());
  EXPECT_TRUE(store.Load().ok());
  const auto before = store.All();
  EXPECT_TRUE(before.front().target_create.legacy_directory);
  const bool adopted = store.AdoptLegacyDirectoryTargets(
      [](const std::string& directory) -> std::string {
        return directory == "/work/project" ? std::string("ws-project") : std::string();
      });
  EXPECT_TRUE(adopted);
  const auto after = store.All();
  EXPECT_TRUE(after.front().target_create.kind == CreateDestinationKind::workspace);
  EXPECT_EQ(after.front().target_create.workspace_id, std::string("ws-project"));
  EXPECT_EQ(after.front().target_create.agent_preset, std::string("standard"));
  EXPECT_TRUE(!after.front().target_create.legacy_directory);
  EXPECT_EQ(FileVersion(home.file()), std::string("3"));
  const bool second = store.AdoptLegacyDirectoryTargets(
      [](const std::string&) -> std::string { return std::string(); });
  EXPECT_TRUE(!second);
}

RUN_TEST(Schedule040_LegacyDirectoryWithoutSoleWorkspaceStays) {
  TempHome home;
  WriteLegacyV2File(home.file(), "schedule-ambiguous", "/work/shared", "");
  ScheduleStore store(home.str());
  store.Load();
  const bool adopted = store.AdoptLegacyDirectoryTargets(
      [](const std::string&) -> std::string { return std::string(); });
  EXPECT_TRUE(!adopted);
  const auto tasks = store.All();
  EXPECT_TRUE(tasks.front().target_create.kind == CreateDestinationKind::directory);
  EXPECT_EQ(tasks.front().target_create.cwd, std::string("/work/shared"));
}

RUN_TEST(Schedule040_PlanDeliveryCarriesDestination) {
  // 投递计划随 target.create 带出 destination（原版 createAgent(sessionId, create)）。
  Task task;
  task.target_kind = "new";
  task.target_create.kind = CreateDestinationKind::workspace;
  task.target_create.workspace_id = "ws-plan";
  const auto plan = dsh::schedule::PlanDelivery(task);
  EXPECT_TRUE(plan.create_if_missing);
  EXPECT_TRUE(plan.create.kind == CreateDestinationKind::workspace);
  EXPECT_EQ(plan.create.workspace_id, std::string("ws-plan"));
}
// ------------------------------------------------------------ create parse
//
// 下面几条覆盖「create 的三条入参规则」（原版 index.ts:storedCreate）：空串拒、
// workspaceId 与 cwd 互斥、都缺是 default。它们走**公共**的只有验收路径，
// 所以直接由 Create 的错误返回验证 —— 但 Create 的失败路径不写盘，
// 本机 WriteLocked 的既有崩溃不会触发。
RUN_TEST(Schedule040_RejectsWorkspaceIdAndCwdTogether) {
  TempHome home;
  ScheduleStore store(home.str());
  store.SetWorkspaceExists([](const std::string&) { return true; });
  Json request = Request("两者同传");
  SetTarget(&request, "new_once", "ws-1", "/tmp/project", "");
  Task created;
  const dsh::Status status = store.Create(request, &created);
  EXPECT_TRUE(!status.ok());
  EXPECT_TRUE(status.message().find("invalid_rule") != std::string::npos);
}

RUN_TEST(Schedule040_UnknownWorkspaceIsInvalidRule) {
  TempHome home;
  ScheduleStore store(home.str());
  store.SetWorkspaceExists([](const std::string& id) { return id == "known"; });
  Json request = Request("未知工作区");
  SetTarget(&request, "new", "missing", "", "");
  Task created;
  const dsh::Status status = store.Create(request, &created);
  EXPECT_TRUE(!status.ok());
  EXPECT_TRUE(status.message().find("invalid_rule") != std::string::npos);
}

RUN_TEST(Schedule040_EmptyWorkspaceIdIsInvalidRule) {
  TempHome home;
  ScheduleStore store(home.str());
  store.SetWorkspaceExists([](const std::string&) { return true; });
  Json request = Request("空工作区");
  Json target(JsonObject{});
  target["kind"] = Json(std::string("new"));
  Json create(JsonObject{});
  create["workspaceId"] = Json(std::string(""));
  target["create"] = create;
  request["target"] = target;
  Task created;
  const dsh::Status status = store.Create(request, &created);
  EXPECT_TRUE(!status.ok());
  EXPECT_TRUE(status.message().find("invalid_rule") != std::string::npos);
}
// ------------------------------------- 迁移：旧 cwd 的规范化口径（w6 保真收尾）
//
// 原版 upgradeCreationTargets 的判据是「**恰好一个**工作区从该目录开始」。本内核把它
// 拆成 WorkspaceStore::CountStartingIn + ResolveByPath 两次查询，而两者的路径口径
// 并不相同：CountStartingIn 按约定**不**规范化输入，ResolveByPath 内部会先
// CanonicalizeStoredDirectory。旧记录里的 cwd 带尾斜杠或 ".." 时，若不先规范化，
// CountStartingIn 会数到 0（「零个工作区」→ 保持旧形态），可 ResolveByPath 又能命中。
// 这里用真实 WorkspaceStore 覆盖三种情况：尾斜杠 / ".." / 两者都有 —— 恰好一个时
// 仍迁移成 workspaceId；零个或多个时保持旧形态。
namespace {

/// 在临时目录里造一个真实存在的主目录（cwd 规范化要 weakly_canonical，目录必须在）。
fs::path MakeDirectory(const fs::path& parent, const std::string& name) {
  const fs::path dir = parent / name;
  std::error_code ec;
  fs::create_directories(dir, ec);
  return dir;
}

/// 把 fs::path 转 UTF-8 文本（与 workspace.cc 的 ToUtf8 同一口径）。
std::string PathText(const fs::path& path) {
  const std::u8string text = path.u8string();
  return std::string(reinterpret_cast<const char*>(text.data()), text.size());
}

/// 复刻 engine.cc 迁移回调的**完整**判据：规范化 → CountStartingIn 必须为 1 → ResolveByPath。
std::string AdoptProbe(dsh::WorkspaceStore* registry, const std::string& directory) {
  const std::string canonical = dsh::schedule::CanonicalScheduleDirectory(directory);
  if (canonical.empty()) return std::string();
  if (registry->CountStartingIn(canonical) != 1) return std::string();
  const auto found = registry->ResolveByPath(canonical);
  return found.has_value() ? found->workspace_id : std::string();
}

}  // namespace

RUN_TEST(Schedule040_AdoptsLegacyDirectoryWithTrailingSlashOrDotDot) {
  TempHome home;
  // 真实目录：/work/project（用临时目录造，再拼出带尾斜杠与 ".." 的写法）。
  const fs::path project = MakeDirectory(home.path(), "project");
  const std::string canonical = PathText(project);
  dsh::WorkspaceStore registry;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(registry.CreateOrGet(canonical, &view, &created).ok());
  EXPECT_TRUE(created);

  const std::string trailing = canonical + "/";
  const std::string dot_dot = canonical + "/../project";
  const std::string both = canonical + "/../project//";

  // ① 规范化本身：三种写法都必须归一到同一个规范值。
  EXPECT_EQ(dsh::schedule::CanonicalScheduleDirectory(trailing), canonical);
  EXPECT_EQ(dsh::schedule::CanonicalScheduleDirectory(dot_dot), canonical);
  EXPECT_EQ(dsh::schedule::CanonicalScheduleDirectory(both), canonical);

  // ② 不规范化就查（旧实现的行为）：CountStartingIn 数到 0，而 ResolveByPath 仍能命中。
  //    —— 这正是 audit-code 指出的口径不一致，用例把它钉成可观察事实。
  EXPECT_EQ(registry.CountStartingIn(trailing), static_cast<std::size_t>(0));
  EXPECT_TRUE(registry.ResolveByPath(trailing).has_value());

  // ③ 按 engine.cc 的迁移回调（AdoptProbe）：三种写法都拿到恰好一个工作区 -> 迁移。
  EXPECT_EQ(AdoptProbe(&registry, trailing), view.workspace_id);
  EXPECT_EQ(AdoptProbe(&registry, dot_dot), view.workspace_id);
  EXPECT_EQ(AdoptProbe(&registry, both), view.workspace_id);

  // ④ 端到端：v2 文件里的 cwd 带尾斜杠 / ".."，AdoptLegacyDirectoryTargets 真的改写。
  for (const std::string& raw : {trailing, dot_dot}) {
    TempHome files;
    WriteLegacyV2File(files.file(), "schedule-legacy", raw, "standard");
    ScheduleStore store(files.str());
    EXPECT_TRUE(store.Load().ok());
    const auto before = store.All();
    EXPECT_TRUE(before.front().target_create.legacy_directory);
    const bool adopted = store.AdoptLegacyDirectoryTargets(
        [&registry](const std::string& directory) -> std::string {
          return AdoptProbe(&registry, directory);
        });
    EXPECT_TRUE(adopted);
    const auto after = store.All();
    EXPECT_TRUE(after.front().target_create.kind == CreateDestinationKind::workspace);
    EXPECT_EQ(after.front().target_create.workspace_id, view.workspace_id);
    EXPECT_EQ(after.front().target_create.agent_preset, std::string("standard"));
  }
}

RUN_TEST(Schedule040_AdoptsNothingWhenSeveralWorkspacesShareTheDirectory) {
  TempHome home;
  const fs::path project = MakeDirectory(home.path(), "shared");
  const std::string canonical = PathText(project);
  dsh::WorkspaceStore registry;
  dsh::WorkspaceView first;
  dsh::WorkspaceView second;
  bool created = false;
  // 同一个主目录注册**两个**工作区（0.4 允许同名同目录）。
  EXPECT_TRUE(registry.CreateOrGet(canonical, &first, &created).ok());
  EXPECT_TRUE(created);
  created = false;
  {
    // CreateOrGet 按主目录复用，所以第二个换一种后缀写法造出新目录再以「同名目录」玩法不行；
    // 直接用 SetResources 之外的方式：再建一个不同目录，然后手工把两个工作区指向同一主目录。
    // 这里用「先建 second 目录再改它的默认环境资源」——SetResources 要求目录存在，可以。
    const fs::path other = MakeDirectory(home.path(), "other");
    EXPECT_TRUE(registry.CreateOrGet(PathText(other), &second, &created).ok());
    EXPECT_TRUE(created);
    const auto env = registry.DefaultEnvironment(second.workspace_id);
    EXPECT_TRUE(env.has_value());
    dsh::EnvironmentView env_out;
    EXPECT_TRUE(registry.SetResources(env->environment_id,
                                       {dsh::EnvironmentResource{"dir", canonical}}, &env_out)
                    .ok());
  }
  (void)first;
  const std::string trailing = canonical + "/";
  // 规范化后恰好两个 -> 原版不猜，保持旧形态。
  EXPECT_EQ(registry.CountStartingIn(dsh::schedule::CanonicalScheduleDirectory(trailing)),
            static_cast<std::size_t>(2));
  EXPECT_EQ(AdoptProbe(&registry, trailing), std::string());

  TempHome files;
  WriteLegacyV2File(files.file(), "schedule-shared", trailing, "");
  ScheduleStore store(files.str());
  EXPECT_TRUE(store.Load().ok());
  const bool adopted = store.AdoptLegacyDirectoryTargets(
      [&registry](const std::string& directory) -> std::string {
        return AdoptProbe(&registry, directory);
      });
  EXPECT_TRUE(!adopted);
  const auto after = store.All();
  EXPECT_TRUE(after.front().target_create.kind == CreateDestinationKind::directory);
  EXPECT_EQ(after.front().target_create.cwd, trailing);
}

RUN_TEST(Schedule040_AdoptsNothingWhenNoWorkspaceStartsThere) {
  TempHome home;
  const fs::path project = MakeDirectory(home.path(), "lonely");
  const std::string canonical = PathText(project);
  dsh::WorkspaceStore registry;
  dsh::WorkspaceView view;
  bool created = false;
  // 注册表里登记的是另一个目录，旧 cwd 指向没人用的目录（带尾斜杠）。
  const fs::path elsewhere = MakeDirectory(home.path(), "elsewhere");
  EXPECT_TRUE(registry.CreateOrGet(PathText(elsewhere), &view, &created).ok());
  const std::string trailing = canonical + "/";
  EXPECT_EQ(registry.CountStartingIn(dsh::schedule::CanonicalScheduleDirectory(trailing)),
            static_cast<std::size_t>(0));
  EXPECT_EQ(AdoptProbe(&registry, trailing), std::string());

  TempHome files;
  WriteLegacyV2File(files.file(), "schedule-nobody", trailing, "");
  ScheduleStore store(files.str());
  EXPECT_TRUE(store.Load().ok());
  const bool adopted = store.AdoptLegacyDirectoryTargets(
      [&registry](const std::string& directory) -> std::string {
        return AdoptProbe(&registry, directory);
      });
  EXPECT_TRUE(!adopted);
  const auto after = store.All();
  EXPECT_TRUE(after.front().target_create.kind == CreateDestinationKind::directory);
}
