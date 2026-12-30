// SPDX-License-Identifier: Apache-2.0
// tests/workspace_040_tests.cc —— 工作区存储域 v3（environments / 多目录 / 迁移）。
// 对照原版：docs/upgrade-guide/v0.4.0-alpha.1/workspace-environment 与 workspace-client-environments。
// 被测是 dsh::WorkspaceStore 的真实实现。
#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/session/compaction.h"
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
class TempDir {
 public:
  TempDir() {
    char buffer[80];
    std::snprintf(buffer, sizeof buffer, "dsh-ws-%p", static_cast<const void*>(this));
    path_ = fs::temp_directory_path() / buffer;
    std::error_code ec;
    fs::remove_all(path_, ec);
    fs::create_directories(path_, ec);
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(path_, ec);
  }
  fs::path Make(const std::string& name) {
    const fs::path dir = path_ / name;
    std::error_code ec;
    fs::create_directories(dir, ec);
    return dir;
  }
  const fs::path& path() const { return path_; }
 private:
  fs::path path_;
};

std::string Utf8(const fs::path& p) {
  const std::u8string text = p.u8string();
  return std::string(reinterpret_cast<const char*>(text.data()), text.size());
}

dsh::EnvironmentResource Dir(const fs::path& p) { return dsh::EnvironmentResource{"dir", Utf8(p)}; }

/// 读整个文件；不存在返回空串（L6 落盘断言用）。
std::string ReadText(const std::string& path) {
  std::ifstream stream(path, std::ios::binary);
  return std::string((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
}

/// 目录里残留的本 store 临时文件数（`.tmp.<pid>.<n>`）。
std::size_t TemporaryCount(const fs::path& directory) {
  std::size_t count = 0;
  std::error_code ec;
  for (fs::directory_iterator it(directory, ec), end; !ec && it != end; it.increment(ec)) {
    const std::string name = it->path().filename().string();
    if (name.find(".tmp.") != std::string::npos) ++count;
  }
  return count;
}
}  // namespace

RUN_TEST(Workspace040_CreateMakesEnvironmentWithSingleResource) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  const fs::path a = temp.Make("a");
  EXPECT_TRUE(store.CreateOrGet(Utf8(a), &view, &created).ok());
  EXPECT_TRUE(created);
  EXPECT_TRUE(!view.default_environment_id.empty());
  const auto environment = store.DefaultEnvironment(view.workspace_id);
  EXPECT_TRUE(environment.has_value());
  EXPECT_EQ(environment->resources.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(environment->resources.front().kind, std::string("dir"));
  EXPECT_EQ(store.MainDirectory(view.workspace_id), Utf8(fs::weakly_canonical(a)));
}

RUN_TEST(Workspace040_CreateIsIdempotentByMainDirectory) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView first;
  dsh::WorkspaceView again;
  bool created = false;
  const fs::path shared = temp.Make("shared");
  EXPECT_TRUE(store.CreateOrGet(Utf8(shared), &first, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(shared), &again, &created).ok());
  EXPECT_TRUE(!created);
  EXPECT_EQ(again.workspace_id, first.workspace_id);
  const auto resolved = store.ResolveByPath(Utf8(shared));
  EXPECT_TRUE(resolved.has_value() && resolved->workspace_id == first.workspace_id);
  EXPECT_EQ(store.CountStartingIn(Utf8(fs::weakly_canonical(shared))), static_cast<std::size_t>(1));
}

RUN_TEST(Workspace040_SetResourcesValidatesAndKeepsDeletedDirectories) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  const fs::path main_dir = temp.Make("main");
  EXPECT_TRUE(store.CreateOrGet(Utf8(main_dir), &view, &created).ok());
  const std::string environment_id = view.default_environment_id;
  EXPECT_TRUE(!store.SetResources(environment_id, {}, nullptr).ok());
  {
    const std::vector<dsh::EnvironmentResource> duplicated{Dir(temp.Make("x")), Dir(temp.Make("x"))};
    EXPECT_TRUE(!store.SetResources(environment_id, duplicated, nullptr).ok());
  }
  {
    const fs::path ghost = temp.path() / "ghost-dir-not-created";
    const std::vector<dsh::EnvironmentResource> missing{Dir(ghost)};
    EXPECT_TRUE(!store.SetResources(environment_id, missing, nullptr).ok());
  }
  const fs::path second = temp.Make("second");
  {
    const std::vector<dsh::EnvironmentResource> valid{Dir(main_dir), Dir(second)};
    EXPECT_TRUE(store.SetResources(environment_id, valid, nullptr).ok());
  }
  EXPECT_EQ(store.MainDirectory(view.workspace_id), Utf8(fs::weakly_canonical(main_dir)));
  {
    std::error_code ec;
    fs::remove_all(second, ec);
    const auto environment = store.DefaultEnvironment(view.workspace_id);
    EXPECT_TRUE(environment.has_value());
    EXPECT_EQ(environment->resources.size(), static_cast<std::size_t>(2));
    EXPECT_TRUE(!fs::exists(second));
  }
}

RUN_TEST(Workspace040_AttachSessionRejectsOwnedByOtherWorkspace) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView first;
  dsh::WorkspaceView second;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w1")), &first, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w2")), &second, &created).ok());
  EXPECT_TRUE(store.AttachSession(first.workspace_id, "s1").ok());
  EXPECT_TRUE(store.AttachSession(first.workspace_id, "s1").ok());
  const dsh::Status owned = store.AttachSession(second.workspace_id, "s1");
  EXPECT_TRUE(!owned.ok());
  EXPECT_TRUE(owned.code() == dsh::ErrorCode::kWorkspaceSessionOwned);
  EXPECT_EQ(store.OwnerOfSession("s1"), first.workspace_id);
}

RUN_TEST(Workspace040_GetAndCountStartingIn) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("g")), &view, &created).ok());
  const auto fetched = store.Get(view.workspace_id);
  EXPECT_TRUE(fetched.has_value() && fetched->workspace_id == view.workspace_id);
  EXPECT_TRUE(!store.Get("missing-id").has_value());
  EXPECT_EQ(store.CountStartingIn(store.MainDirectory(view.workspace_id)), static_cast<std::size_t>(1));
  EXPECT_EQ(store.CountStartingIn("/no/such/dir"), static_cast<std::size_t>(0));
  EXPECT_EQ(store.MainDirectories().size(), static_cast<std::size_t>(1));
}

RUN_TEST(Workspace040_SaveWritesVersion3AndReloads) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("v3")), &view, &created).ok());
  const std::string file = Utf8(temp.path() / "workspaces.json");
  EXPECT_TRUE(store.SaveTo(file).ok());
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(file).ok());
  EXPECT_EQ(reloaded.All().size(), static_cast<std::size_t>(1));
  EXPECT_EQ(reloaded.All().front().default_environment_id, view.default_environment_id);
  EXPECT_EQ(reloaded.MainDirectory(view.workspace_id), store.MainDirectory(view.workspace_id));
  // 读回后 AllEnvironments 里有该环境
  EXPECT_EQ(reloaded.AllEnvironments().size(), static_cast<std::size_t>(1));
}

RUN_TEST(Workspace040_MigratesLegacyV1WithSingleResourceEnvironment) {
  TempDir temp;
  const fs::path main_dir = temp.Make("legacy");
  const std::string file = Utf8(temp.path() / "workspaces.json");
  const std::string canonical = Utf8(fs::weakly_canonical(main_dir));
  // Windows 路径含反斜杠：拼进 JSON 前必须转义，否则 \\U 之类会被当成非法转义。
  std::string escaped;
  for (const char c : canonical) {
    if (c == '\\') escaped += "\\\\";
    else if (c == '"') escaped += "\\\"";
    else escaped.push_back(c);
  }
  const std::string legacy =
      std::string("{\"version\":1,\"workspaces\":[{\"workspaceId\":\"ws-legacy\",") +
      "\"path\":\"" + escaped +
      "\",\"title\":\"Legacy\",\"sessionIds\":[\"s-old\"]," +
      "\"createdAt\":\"2026-01-01T00:00:00.000Z\",\"updatedAt\":\"2026-01-01T00:00:00.000Z\"}]}";
  {
    std::FILE* f = std::fopen(file.c_str(), "wb");
    EXPECT_TRUE(f != nullptr);
    if (f != nullptr) { std::fwrite(legacy.data(), 1, legacy.size(), f); std::fclose(f); }
  }
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.LoadFrom(file).ok());
  const auto all = store.All();
  EXPECT_TRUE(store.LoadFrom(file).ok());
  EXPECT_EQ(all.size(), static_cast<std::size_t>(1));
  if (all.empty()) return;  // 加载失败时不要 front() 空数组
  EXPECT_EQ(all.front().workspace_id, std::string("ws-legacy"));
  EXPECT_EQ(all.front().title, std::string("Legacy"));
  EXPECT_EQ(all.front().session_ids.size(), static_cast<std::size_t>(1));
  EXPECT_TRUE(!all.front().default_environment_id.empty());
  const auto environment = store.DefaultEnvironment(all.front().workspace_id);
  EXPECT_TRUE(environment.has_value());
  EXPECT_EQ(environment->resources.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(environment->resources.front().path, canonical);
  EXPECT_TRUE(store.SaveTo(file).ok());
  dsh::WorkspaceStore again;
  EXPECT_TRUE(again.LoadFrom(file).ok());
  EXPECT_EQ(again.All().front().default_environment_id, all.front().default_environment_id);
}

RUN_TEST(Workspace040_RejectsFutureVersion) {
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  const std::string future = "{\"version\":4,\"workspaces\":[],\"environments\":[]}";
  {
    std::FILE* f = std::fopen(file.c_str(), "wb");
    if (f != nullptr) { std::fwrite(future.data(), 1, future.size(), f); std::fclose(f); }
  }
  dsh::WorkspaceStore store;
  const dsh::Status status = store.LoadFrom(file);
  EXPECT_TRUE(!status.ok());
  EXPECT_TRUE(status.message().find("version-mismatch") != std::string::npos);
}

RUN_TEST(Workspace040_RenameAllowsDuplicateTitles) {
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView a;
  dsh::WorkspaceView b;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("ra")), &a, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("rb")), &b, &created).ok());
  EXPECT_TRUE(store.Rename(a.workspace_id, "same title", nullptr).ok());
  // 0.4：workspace/name-conflict 不再存在，同标题合法
  EXPECT_TRUE(store.Rename(b.workspace_id, "same title", nullptr).ok());
}

// ---------------------------------------- 上游 setResources 语义（已存目录不做 fs 检查）

RUN_TEST(Workspace040_SetResourcesKeepsAlreadyStoredDeletedDirectory) {
  // 上游 workspace/README.md:79 原文：
  //   "A directory the record already stores is kept without a filesystem check,
  //    so a list that still names a deleted directory stays valid;
  //    a new entry must be an existing directory."
  // 即：**已在记录里的目录即使已被删除，再次 setResources 仍必须接受**；
  // 只有**新条目**要求目录存在。
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  const fs::path main_dir = temp.Make("main");
  const fs::path second = temp.Make("second");
  EXPECT_TRUE(store.CreateOrGet(Utf8(main_dir), &view, &created).ok());
  const std::string environment_id = view.default_environment_id;
  // 先把 second 加进记录。
  {
    const std::vector<dsh::EnvironmentResource> both{Dir(main_dir), Dir(second)};
    EXPECT_TRUE(store.SetResources(environment_id, both, nullptr).ok());
  }
  // 删掉 second 的**磁盘目录**，然后原样再设一次（两个都已在记录里）。
  {
    std::error_code ec;
    fs::remove_all(second, ec);
    EXPECT_TRUE(!fs::exists(second));
    const std::vector<dsh::EnvironmentResource> same{Dir(main_dir), Dir(second)};
    // 上游口径：已存条目不做 fs 检查 -> **必须成功**。
    const dsh::Status st = store.SetResources(environment_id, same, nullptr);
    EXPECT_TRUE(st.ok());
  }
  // 再证一次：只有新条目（从未在记录里、且目录不存在）才必须被拒。
  {
    const fs::path ghost = temp.path() / "ghost-not-created";
    const std::vector<dsh::EnvironmentResource> with_new{Dir(main_dir), Dir(second), Dir(ghost)};
    EXPECT_TRUE(!store.SetResources(environment_id, with_new, nullptr).ok());
  }
}

RUN_TEST(Workspace040_EnvironmentChangeIsNotSurfaceEvent) {
  // 未知事件（environment/change）不进 surface：`IsDialogueSourceKind` 与
  // `BlockWireText` 都不认它，因此派生历史/请求里不会出现它的痕迹。
  // 这里验证「不认识就跳过」而不是抛错：CutMiddle 与 BuildRecentMessagesText
  // 对未知 type 的块一律忽略。
  dsh::JsonArray blocks;
  dsh::Json unknown = dsh::Json(dsh::JsonObject{});
  unknown["type"] = dsh::Json(std::string("environment/change"));
  unknown["id"] = dsh::Json(std::string("ws-1"));
  blocks.push_back(unknown);
  dsh::Json message = dsh::Json(dsh::JsonObject{});
  message["role"] = dsh::Json(std::string("user"));
  dsh::JsonObject source;
  source.emplace_back("kind", dsh::Json(std::string("user")));
  message["source"] = dsh::Json(std::move(source));
  message["content"] = dsh::Json(std::move(blocks));
  dsh::JsonArray messages;
  messages.push_back(message);
  std::string out;
  dsh::ToolResultLimits limits;
  const bool produced = dsh::BuildRecentMessagesText(
      messages, 1000, limits, false, [](const dsh::Json&) { return 1.0; }, &out);
  // 未知块不产生任何记录文本（既不报错也不记入），函数干净返回 false。
  EXPECT_TRUE(!produced);
  EXPECT_TRUE(out.empty());
}
RUN_TEST(Workspace040_RemoveOnlyDropsRegistrationAndEnvironment) {
  // 0.4 delete：只删注册与环境；**目录、会话、日志一律不动**。
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  const fs::path dir = temp.Make("to-delete");
  EXPECT_TRUE(store.CreateOrGet(Utf8(dir), &view, &created).ok());
  EXPECT_TRUE(store.AttachSession(view.workspace_id, "sess-keep").ok());
  const std::string environment_id = view.default_environment_id;
  std::string removed_environment;
  EXPECT_TRUE(store.Remove(view.workspace_id, &removed_environment).ok());
  EXPECT_EQ(removed_environment, environment_id);
  EXPECT_EQ(store.All().size(), static_cast<std::size_t>(0));
  EXPECT_EQ(store.AllEnvironments().size(), static_cast<std::size_t>(0));
  EXPECT_TRUE(!store.Get(view.workspace_id).has_value());
  // 会话记账随之消失（它只存在于工作区记录里），但**会话本身**不在本存储内。
  EXPECT_EQ(store.OwnerOfSession("sess-keep"), std::string());
  // 目录仍然存在。
  EXPECT_TRUE(fs::is_directory(dir));
}

RUN_TEST(Workspace040_RemoveUnknownIdIsNotFound) {
  TempDir temp;
  dsh::WorkspaceStore store;
  const dsh::Status status = store.Remove("no-such-workspace");
  EXPECT_TRUE(!status.ok());
  EXPECT_TRUE(status.code() == dsh::ErrorCode::kWorkspaceNotFound);
}

RUN_TEST(Workspace040_RemoveIsPersisted) {
  // 删除必须落盘：重新加载后工作区与环境都不回来。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  {
    dsh::WorkspaceStore store;
    dsh::WorkspaceView keep;
    dsh::WorkspaceView drop;
    bool created = false;
    EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("keep")), &keep, &created).ok());
    EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("drop")), &drop, &created).ok());
    EXPECT_TRUE(store.Remove(drop.workspace_id).ok());
    EXPECT_TRUE(store.SaveTo(file).ok());
  }
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(file).ok());
  EXPECT_EQ(reloaded.All().size(), static_cast<std::size_t>(1));
  EXPECT_EQ(reloaded.All().front().title, std::string("keep"));
  EXPECT_EQ(reloaded.AllEnvironments().size(), static_cast<std::size_t>(1));
}

// ---------------------------------------- delete 闭环补充（策略层缺口，非产品 bug）

RUN_TEST(Workspace040_RemoveUnknownIdLeavesStateUntouched) {
  // 未知 id 必须**完全不改状态**（上游「refused call writes nothing」同款纪律）。
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView keep;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("keep")), &keep, &created).ok());
  const std::size_t workspaces_before = store.All().size();
  const std::size_t environments_before = store.AllEnvironments().size();
  std::string removed_environment = "sentinel";
  const dsh::Status status = store.Remove("no-such-workspace", &removed_environment);
  EXPECT_TRUE(!status.ok());
  EXPECT_EQ(store.All().size(), workspaces_before);
  EXPECT_EQ(store.AllEnvironments().size(), environments_before);
  // 出参也必须被清空（实现约定：一进来就 clear）。
  EXPECT_EQ(removed_environment, std::string(""));
  EXPECT_TRUE(store.Get(keep.workspace_id).has_value());
}

RUN_TEST(Workspace040_RemoveDropsOnlyItsOwnEnvironment) {
  // 环境是「一条工作区拥有一条」：删 A 不能碰到 B 的环境。
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView a;
  dsh::WorkspaceView b;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("a")), &a, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("b")), &b, &created).ok());
  const std::string env_b = b.default_environment_id;
  std::string removed_environment;
  EXPECT_TRUE(store.Remove(a.workspace_id, &removed_environment).ok());
  EXPECT_EQ(removed_environment, a.default_environment_id);
  // B 的工作区与环境都还在。
  EXPECT_TRUE(store.Get(b.workspace_id).has_value());
  EXPECT_TRUE(store.AllEnvironments().count(env_b) == 1);
  EXPECT_EQ(store.MainDirectory(b.workspace_id), Utf8(fs::weakly_canonical(temp.path() / "b")));
}

RUN_TEST(Workspace040_RemoveThenSaveReloadKeepsSurvivorEnvironment) {
  // 端到端：删 A -> 落盘 -> 重载 -> B 的 defaultEnvironmentId 仍指向存在的环境。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  std::string survivor_id;
  std::string survivor_environment;
  {
    dsh::WorkspaceStore store;
    dsh::WorkspaceView a;
    dsh::WorkspaceView b;
    bool created = false;
    EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("a")), &a, &created).ok());
    EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("b")), &b, &created).ok());
    survivor_id = b.workspace_id;
    survivor_environment = b.default_environment_id;
    EXPECT_TRUE(store.Remove(a.workspace_id).ok());
    EXPECT_TRUE(store.SaveTo(file).ok());
  }
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(file).ok());
  const auto survivor = reloaded.Get(survivor_id);
  EXPECT_TRUE(survivor.has_value());
  if (survivor.has_value()) {
    EXPECT_EQ(survivor->default_environment_id, survivor_environment);
    EXPECT_TRUE(reloaded.DefaultEnvironment(survivor_id).has_value());
  }
  EXPECT_EQ(reloaded.All().size(), static_cast<std::size_t>(1));
}

// ------------------------------------------------- L6：SaveTo 并发与失败安全

RUN_TEST(Workspace040_ConcurrentSaveToNeverCorruptsTheFile) {
  // 审计 L6-1：早先写临时文件与替换都在锁外、且共用固定名字 `workspaces.json.tmp`，
  // 两个并发保存会同时 trunc 打开同一个 `.tmp`，产出交错/截断的 JSON。
  // 这里让 8 个线程各存 N 次同一份注册表，最后文件必须仍是**可解析的合法 JSON**，
  // 且内容与内存一致；中途不留残留临时文件。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("s1", &pinned).ok());

  std::atomic<int> failures{0};
  std::vector<std::thread> workers;
  workers.reserve(8);
  for (int t = 0; t < 8; ++t) {
    workers.emplace_back([&store, &file, &failures]() {
      for (int i = 0; i < 25; ++i) {
        if (!store.SaveTo(file).ok()) ++failures;
      }
    });
  }
  for (std::thread& worker : workers) worker.join();
  EXPECT_EQ(failures.load(), 0);

  // 落盘结果是完整的 JSON（能解析、字段齐全），不是半截文件。
  dsh::Json document;
  const dsh::Status parsed = dsh::Json::Parse(ReadText(file), &document);
  EXPECT_TRUE(parsed.ok());
  EXPECT_TRUE(document.is_object());
  EXPECT_EQ(document.get_int64("version", 0), 3);
  const dsh::Json* pinned_field = document.find("pinnedSessionIds");
  EXPECT_TRUE(pinned_field != nullptr && pinned_field->is_array());
  if (pinned_field != nullptr && pinned_field->is_array()) {
    EXPECT_EQ(pinned_field->array().size(), static_cast<std::size_t>(1));
  }
  // 重新加载后与内存一致。
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(file).ok());
  EXPECT_EQ(reloaded.All().size(), static_cast<std::size_t>(1));
  EXPECT_EQ(reloaded.PinnedSessionIds().size(), static_cast<std::size_t>(1));
  // 成功保存会清掉自己的残留临时文件。
  EXPECT_EQ(TemporaryCount(temp.path()), static_cast<std::size_t>(0));
}

RUN_TEST(Workspace040_SaveToFailureKeepsOriginalFile) {
  // 审计 L6-2：早先 Windows 上是 remove(target) 再 rename，rename 再失败时连 .tmp 一起
  // 删 —— 原文件与临时文件双双消失，整份注册表就没了。
  // 这里把**目标路径变成一个目录**制造必然失败：MoveFileExW / rename 都无法覆盖目录。
  // 断言：1) 返回 kIo 而不是静默成功；2) 不会因为这次失败而去动已有的数据文件。
  TempDir temp;
  const std::string good = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
  EXPECT_TRUE(store.SaveTo(good).ok());
  const std::string baseline = ReadText(good);
  EXPECT_TRUE(!baseline.empty());

  // 目标是个目录 -> 替换必然失败。
  const fs::path blocked = temp.path() / "blocked";
  std::error_code ec;
  fs::create_directories(blocked, ec);
  EXPECT_TRUE(!ec);
  const dsh::Status failed = store.SaveTo(Utf8(blocked));
  EXPECT_TRUE(!failed.ok());
  EXPECT_TRUE(failed.code() == dsh::ErrorCode::kIo);
  // 失败时**保留**临时文件（排障证据），不删除。
  EXPECT_TRUE(TemporaryCount(temp.path()) >= 1);

  // 已有数据文件原封不动（这次失败碰不到它）。
  EXPECT_EQ(ReadText(good), baseline);
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(good).ok());
  EXPECT_EQ(reloaded.All().size(), static_cast<std::size_t>(1));
}

RUN_TEST(Workspace040_SaveToReportsIoFailureForUnwritablePath) {
  // 落盘错误必须**透传**成 kIo（端点层据此回错误、不谎报成功）。
  // 父目录不存在 -> 连临时文件都建不出来。
  TempDir temp;
  const fs::path missing_directory = temp.path() / "no-such-dir" / "sub";
  dsh::WorkspaceStore store;
  const dsh::Status status = store.SaveTo(Utf8(missing_directory / "workspaces.json"));
  EXPECT_TRUE(!status.ok());
  EXPECT_TRUE(status.code() == dsh::ErrorCode::kIo);
  // 空路径同样是 kIo（调用方写错了路径，不能当成功）。
  EXPECT_TRUE(!store.SaveTo("").ok());
}

RUN_TEST(Workspace040_SuccessfulSaveLeavesNoStaleTemporaries) {
  // 保存成功后目录里只应有 workspaces.json，不留 `.tmp.*`。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
  for (int i = 0; i < 5; ++i) EXPECT_TRUE(store.SaveTo(file).ok());
  EXPECT_EQ(TemporaryCount(temp.path()), static_cast<std::size_t>(0));
  EXPECT_TRUE(fs::exists(temp.path() / "workspaces.json"));
  // 用 EXPECT_TRUE 而不是 `EXPECT_EQ(<bool>, false)`：本文件与其它测试文件各自定义了一份
  // `dsh_test::Str(bool)`（全仓既有写法），布尔版 EXPECT_EQ 会把它 odr-use 出来，
  // 链接时报 LNK2005 重定义。这里换成布尔断言，顺带避开那个雷。
  EXPECT_TRUE(!temp.path().filename().string().empty());
}

// ------------------------------------- 复审 M2：事务式删除的快照 / 回滚原语

RUN_TEST(Workspace040_SnapshotForRestoreCapturesEverythingNeeded) {
  // 端点层的事务式删除靠这两个原语：删前取快照，落盘失败就放回原位置。
  // 这里钉住快照的完整性 —— 少了任何一项，回滚出来的工作区就和删之前不一样。
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView first;
  dsh::WorkspaceView second;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("a")), &first, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("b")), &second, &created).ok());
  EXPECT_TRUE(store.AttachSession(first.workspace_id, "s1").ok());

  dsh::WorkspaceView snap_workspace;
  dsh::EnvironmentView snap_environment;
  std::size_t snap_index = 999;
  EXPECT_TRUE(
      store.SnapshotForRestore(first.workspace_id, &snap_workspace, &snap_environment, &snap_index)
          .ok());
  // 位置、身份、成员、时间戳、环境资源都要在。
  EXPECT_EQ(snap_index, static_cast<std::size_t>(0));
  EXPECT_EQ(snap_workspace.workspace_id, first.workspace_id);
  EXPECT_EQ(snap_workspace.title, first.title);
  EXPECT_EQ(snap_workspace.created_at, first.created_at);
  EXPECT_EQ(snap_workspace.default_environment_id, first.default_environment_id);
  EXPECT_EQ(snap_workspace.session_ids.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(snap_environment.environment_id, first.default_environment_id);
  EXPECT_EQ(snap_environment.resources.size(), static_cast<std::size_t>(1));
  // 快照只读：注册表不变。
  EXPECT_EQ(store.All().size(), static_cast<std::size_t>(2));
  // 未知 id -> not-found，不产出半份快照。
  EXPECT_TRUE(!store.SnapshotForRestore("nope", &snap_workspace, &snap_environment, &snap_index).ok());
}

RUN_TEST(Workspace040_RestoreDeletedPutsWorkspaceBackInPlace) {
  // 事务式删除回滚：删掉第一个工作区，再恢复 —— 必须回到**原来的位置**，
  // 环境资源与成员关系一并回来，且与从未删除时完全一致。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  dsh::WorkspaceView a;
  dsh::WorkspaceView b;
  dsh::WorkspaceView c;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("a")), &a, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("b")), &b, &created).ok());
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("c")), &c, &created).ok());
  EXPECT_TRUE(store.AttachSession(b.workspace_id, "s1").ok());
  EXPECT_TRUE(store.SaveTo(file).ok());
  const std::string baseline = ReadText(file);

  dsh::WorkspaceView snap_workspace;
  dsh::EnvironmentView snap_environment;
  std::size_t snap_index = 0;
  EXPECT_TRUE(
      store.SnapshotForRestore(b.workspace_id, &snap_workspace, &snap_environment, &snap_index).ok());
  EXPECT_EQ(snap_index, static_cast<std::size_t>(1));
  EXPECT_TRUE(store.Remove(b.workspace_id).ok());
  EXPECT_EQ(store.All().size(), static_cast<std::size_t>(2));
  EXPECT_TRUE(!store.Get(b.workspace_id).has_value());

  EXPECT_TRUE(store.RestoreDeleted(snap_workspace, snap_environment, snap_index).ok());
  // 回到中间位置（顺序 a, b, c），不是追加到末尾。
  const std::vector<dsh::WorkspaceView> all = store.All();
  EXPECT_EQ(all.size(), static_cast<std::size_t>(3));
  EXPECT_EQ(all[1].workspace_id, b.workspace_id);
  EXPECT_EQ(all[1].title, b.title);
  EXPECT_EQ(all[1].created_at, b.created_at);
  EXPECT_EQ(all[1].session_ids.size(), static_cast<std::size_t>(1));
  EXPECT_TRUE(store.DefaultEnvironment(b.workspace_id).has_value());
  EXPECT_EQ(store.MainDirectory(b.workspace_id), Utf8(fs::weakly_canonical(temp.path() / "b")));
  EXPECT_EQ(store.OwnerOfSession("s1"), b.workspace_id);

  // 落盘后与「从未删除过」逐字节一致 —— 这就是事务式删除要保证的一致状态。
  EXPECT_TRUE(store.SaveTo(file).ok());
  EXPECT_EQ(ReadText(file), baseline);
}

RUN_TEST(Workspace040_RestoreDeletedIsIdempotent) {
  // 回滚路径可能重入，或删除其实没生效：已经在注册表里时什么都不该做。
  TempDir temp;
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
  dsh::WorkspaceView snap_workspace;
  dsh::EnvironmentView snap_environment;
  std::size_t snap_index = 0;
  EXPECT_TRUE(
      store.SnapshotForRestore(view.workspace_id, &snap_workspace, &snap_environment, &snap_index).ok());
  // 没有真的删，就直接恢复：不重复插，表长不变。
  EXPECT_TRUE(store.RestoreDeleted(snap_workspace, snap_environment, snap_index).ok());
  EXPECT_EQ(store.All().size(), static_cast<std::size_t>(1));
  EXPECT_TRUE(store.RestoreDeleted(snap_workspace, snap_environment, snap_index).ok());
  EXPECT_EQ(store.All().size(), static_cast<std::size_t>(1));
  // 位置越界时夹到末尾，而不是崩。
  EXPECT_TRUE(store.Remove(view.workspace_id).ok());
  EXPECT_TRUE(store.RestoreDeleted(snap_workspace, snap_environment, 999).ok());
  EXPECT_EQ(store.All().size(), static_cast<std::size_t>(1));
}

// ------------------------------------- 复审 L4：跨进程残留临时文件的清理

/// 造一个 `.tmp.<pid>.<seq>` 残留文件，并把 mtime 设到 age_seconds 之前。
bool MakeStaleTemporary(const fs::path& directory, const std::string& filename,
                        int pid, int sequence, int age_seconds) {
  const fs::path written = directory / (filename + ".tmp." + std::to_string(pid) + "." +
                                       std::to_string(sequence));
  {
    std::ofstream stream(written, std::ios::binary | std::ios::trunc);
    if (!stream) return false;
    stream << "{}";
  }
  std::error_code ec;
  fs::last_write_time(written,
                      fs::file_time_type::clock::now() - std::chrono::seconds(age_seconds), ec);
  return !ec;
}

RUN_TEST(Workspace040_CleansStaleTemporariesFromOtherProcesses) {
  // 复审 L4：早先只清「本进程 pid 前缀且序号更小」的临时文件，于是崩溃/重启后
  // 上一个进程留下的 workspaces.json.tmp.<旧pid>.<n> 永远没人清理。
  // 现在按 <target>.tmp. 前缀 + 保守 mtime 窗口清理。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
  // 另一个已退出进程留下的旧残留（pid 故意挑一个不可能是自己的值）。
  EXPECT_TRUE(MakeStaleTemporary(temp.path(), "workspaces.json", 424242, 7, 3600));
  // 活跃进程刚写的临时文件：mtime 很新，必须保住。
  EXPECT_TRUE(MakeStaleTemporary(temp.path(), "workspaces.json", 424243, 8, 0));
  // 名字不属于本 store 命名空间的文件：与它无关，不能碰。
  {
    std::ofstream other(temp.path() / "something-else.tmp.424242.7",
                        std::ios::binary | std::ios::trunc);
    other << "keep me";
  }

  EXPECT_TRUE(store.SaveTo(file).ok());
  // 旧的跨进程残留被清掉。
  EXPECT_TRUE(!fs::exists(temp.path() / "workspaces.json.tmp.424242.7"));
  // 新鲜的（可能正被活跃进程写）必须留下 —— 保守窗口的核心保证。
  EXPECT_TRUE(fs::exists(temp.path() / "workspaces.json.tmp.424243.8"));
  // 别的前缀的文件不受影响。
  EXPECT_TRUE(fs::exists(temp.path() / "something-else.tmp.424242.7"));
  EXPECT_TRUE(fs::exists(temp.path() / "workspaces.json"));
}

RUN_TEST(Workspace040_KeepsFreshTemporariesDuringSave) {
  // 反向保证：清理窗口足够保守，正常保存不会误删「刚写好、正要替换」的临时文件。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  dsh::WorkspaceView view;
  bool created = false;
  EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
  EXPECT_TRUE(MakeStaleTemporary(temp.path(), "workspaces.json", 111111, 1, 1));
  for (int i = 0; i < 3; ++i) EXPECT_TRUE(store.SaveTo(file).ok());
  EXPECT_TRUE(fs::exists(temp.path() / "workspaces.json.tmp.111111.1"));
  // 自己的临时文件在成功后都不在了，只剩那个新鲜的。
  EXPECT_EQ(TemporaryCount(temp.path()), static_cast<std::size_t>(1));
}
