// SPDX-License-Identifier: Apache-2.0
// tests/workspace_pin_040_tests.cc —— 0.4 rc.1 注册表级置顶 / 归档集合。
//
// 契约逐条对应原版 packages/workspace/workspace/src/index.ts:562-732：
//   * 两个集合都是会话 id 字符串数组，默认空，无逐项对象或时间戳；
//   * 置顶数组把**最近置顶的 id 放在最前**（pinSession 前插 :708）；
//   * 置顶与归档互斥：归档在同一次写入里清掉置顶（:606-607），
//     置顶已归档会话失败（:699-701），取消归档**不**恢复置顶（:671-674）；
//   * 重复置顶不重排（:698）；取消置顶对不在集合里的 id 不是错误（:726）；
//     archive 对已归档 id 直接返回（:593）；unarchive 对未归档 id 直接返回（:669）；
//   * unarchive **不做**存在性探测（README:150）。
//
// 这里只测 store 层（dsh::WorkspaceStore 的真实实现）。端点的存在性探测与错误码映射
// 在 core/endpoints.cc，那层要拉起 Engine（链 quickjs），在 MSVC 上编不了，
// 因此本文件用 store 的返回码断言「已归档 -> kWorkspaceArchivedSessionPin」这一环。
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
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
    std::snprintf(buffer, sizeof buffer, "dsh-wspin-%p", static_cast<const void*>(this));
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

/// 把字符串数组拼成可比对的紧凑文本，失败信息一眼能看出顺序。
std::string Join(const std::vector<std::string>& ids) {
  std::string out;
  for (const std::string& id : ids) {
    if (!out.empty()) out += ",";
    out += id;
  }
  return out;
}

/// 读整个文件（落盘断言用）。
std::string ReadAll(const std::string& path) {
  std::ifstream stream(path.c_str(), std::ios::binary);
  return std::string((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
}

/// 写一份最小 v3 文件（只有 workspaces/environments），用来验证「缺两段时按空处理」。
bool WriteFile(const std::string& path, const std::string& text) {
  std::ofstream stream(path.c_str(), std::ios::binary | std::ios::trunc);
  if (!stream) return false;
  stream.write(text.data(), static_cast<std::streamsize>(text.size()));
  return static_cast<bool>(stream);
}
}  // namespace

// --------------------------------------------------------------- 置顶前插顺序

RUN_TEST(WorkspacePin040_PinPrependsMostRecentFirst) {
  // 原版 :708 `pinnedSessionIds: [sessionId, ...state.pinnedSessionIds]`：
  // 先 pin A 再 pin B -> [B, A]（最近的在前）。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_EQ(Join(pinned), std::string("sA"));
  EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
  EXPECT_EQ(Join(pinned), std::string("sB,sA"));
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB,sA"));
}

RUN_TEST(WorkspacePin040_RepeatedPinDoesNotReorder) {
  // 原版 :698：已置顶则直接返回，不重排（否则每点一次都会跳回最前）。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB,sA"));
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB,sA"));
  EXPECT_EQ(Join(pinned), std::string("sB,sA"));
}

RUN_TEST(WorkspacePin040_UnpinIsIdempotentForUnknownId) {
  // 原版 :726：不在集合里不是错误（与并发归档的竞态输了也不报）。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.UnpinSession("nobody", &pinned).ok());
  EXPECT_EQ(Join(pinned), std::string(""));
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
  EXPECT_TRUE(store.UnpinSession("sA", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB"));
  EXPECT_TRUE(store.UnpinSession("sA", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB"));
}

// --------------------------------------------------------- 置顶与归档互斥

RUN_TEST(WorkspacePin040_PinArchivedSessionIsRefused) {
  // 原版 :699-701 -> WorkspaceArchivedSessionPinError；端点把它映射成 gateway/bad-request。
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.ArchiveSession("s1").ok());
  std::vector<std::string> pinned;
  const dsh::Status pin = store.PinSession("s1", &pinned);
  EXPECT_TRUE(!pin.ok());
  EXPECT_TRUE(pin.code() == dsh::ErrorCode::kWorkspaceArchivedSessionPin);
  EXPECT_EQ(dsh::ErrorCodeName(pin.code()), std::string("gateway/bad-request"));
  // 拒绝时**不写**：置顶集合仍是空的。
  EXPECT_EQ(store.PinnedSessionIds().size(), static_cast<std::size_t>(0));
}

RUN_TEST(WorkspacePin040_ArchiveDropsPinInSameWrite) {
  // 原版 :582 / :606-607：归档在同一次写入里清掉置顶。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB,sA"));
  EXPECT_TRUE(store.ArchiveSession("sA").ok());
  // 只掉被归档那个，另一个的**相对顺序**不变。
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB"));
  EXPECT_EQ(Join(store.ArchivedSessionIds()), std::string("sA"));
}

RUN_TEST(WorkspacePin040_ArchiveIsIdempotent) {
  // 原版 :593：已归档直接返回，不写、不探测；集合里不出现两次。
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.ArchiveSession("s1").ok());
  EXPECT_TRUE(store.ArchiveSession("s1").ok());
  EXPECT_EQ(Join(store.ArchivedSessionIds()), std::string("s1"));
}

RUN_TEST(WorkspacePin040_UnarchiveDoesNotRestorePin) {
  // 原版 :671-674：取消归档只动 archived 集合，**不**把置顶加回来。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
  EXPECT_TRUE(store.ArchiveSession("sA").ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB"));
  EXPECT_TRUE(store.UnarchiveSession("sA").ok());
  EXPECT_EQ(Join(store.ArchivedSessionIds()), std::string(""));
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sB"));
  // 取消归档之后可以再重新置顶（互斥已经解除）。
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sA,sB"));
}

RUN_TEST(WorkspacePin040_UnarchiveUnknownIdIsNoOp) {
  // 原版 :669：不在集合里直接返回；README:150：不做存在性探测。
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.UnarchiveSession("never-existed").ok());
  EXPECT_EQ(store.ArchivedSessionIds().size(), static_cast<std::size_t>(0));
}

// ------------------------------------------------------------ 落盘 / 读回

RUN_TEST(WorkspacePin040_SaveReloadKeepsBothSetsInOrder) {
  // 原版 README:150：两个集合落在全局状态里，置顶数组最近的在前。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  {
    dsh::WorkspaceStore store;
    dsh::WorkspaceView view;
    bool created = false;
    EXPECT_TRUE(store.CreateOrGet(Utf8(temp.Make("w")), &view, &created).ok());
    std::vector<std::string> pinned;
    EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
    EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
    EXPECT_TRUE(store.PinSession("sC", &pinned).ok());
    EXPECT_TRUE(store.ArchiveSession("old1").ok());
    EXPECT_TRUE(store.ArchiveSession("old2").ok());
    EXPECT_TRUE(store.ArchiveSession("sA").ok());
    EXPECT_TRUE(store.SaveTo(file).ok());
  }
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(file).ok());
  // 置顶：[C, B]（sA 被归档清掉，且仍保持最近在前的序）。
  EXPECT_EQ(Join(reloaded.PinnedSessionIds()), std::string("sC,sB"));
  EXPECT_EQ(Join(reloaded.ArchivedSessionIds()), std::string("old1,old2,sA"));
}

RUN_TEST(WorkspacePin040_SavedFileCarriesBothArrays) {
  // 落盘文本层面：两段都是字符串数组（不是逐项对象），且顺序原样保留。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("sB", &pinned).ok());
  EXPECT_TRUE(store.PinSession("sA", &pinned).ok());
  EXPECT_TRUE(store.ArchiveSession("z1").ok());
  EXPECT_TRUE(store.SaveTo(file).ok());
  const std::string text = ReadAll(file);
  EXPECT_TRUE(text.find("\"pinnedSessionIds\":[\"sA\",\"sB\"]") != std::string::npos);
  EXPECT_TRUE(text.find("\"archivedSessionIds\":[\"z1\"]") != std::string::npos);
}

RUN_TEST(WorkspacePin040_MissingSectionsDefaultToEmpty) {
  // v3 文件若没有这两段（例如更早的 v3 写入），读回按空处理，不报错。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  const std::string minimal =
      "{\"version\":3,\"workspaces\":[],\"environments\":[]}";
  EXPECT_TRUE(WriteFile(file, minimal));
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.LoadFrom(file).ok());
  EXPECT_EQ(store.PinnedSessionIds().size(), static_cast<std::size_t>(0));
  EXPECT_EQ(store.ArchivedSessionIds().size(), static_cast<std::size_t>(0));
}

RUN_TEST(WorkspacePin040_MalformedSectionsAreRejected) {
  // 非数组 / 混入非字符串：都是解析错误，不猜语义（读写往返必须对称）。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  EXPECT_TRUE(WriteFile(file, "{\"version\":3,\"workspaces\":[],\"environments\":[],"
                                 "\"pinnedSessionIds\":\"s1\"}"));
  {
    dsh::WorkspaceStore store;
    const dsh::Status status = store.LoadFrom(file);
    EXPECT_TRUE(!status.ok());
    EXPECT_TRUE(status.code() == dsh::ErrorCode::kParse);
  }
  EXPECT_TRUE(WriteFile(file, "{\"version\":3,\"workspaces\":[],\"environments\":[],"
                                 "\"archivedSessionIds\":[1]}"));
  {
    dsh::WorkspaceStore store;
    const dsh::Status status = store.LoadFrom(file);
    EXPECT_TRUE(!status.ok());
    EXPECT_TRUE(status.code() == dsh::ErrorCode::kParse);
  }
}

RUN_TEST(WorkspacePin040_DuplicateIdInFileKeepsFirstOccurrence) {
  // 同一 id 在文件里出现两次：只保留首次，顺序按首次出现（与 pin 前插语义一致）。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  EXPECT_TRUE(WriteFile(file, "{\"version\":3,\"workspaces\":[],\"environments\":[],"
                                 "\"pinnedSessionIds\":[\"sA\",\"sB\",\"sA\"]}"));
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.LoadFrom(file).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("sA,sB"));
}

RUN_TEST(WorkspacePin040_EmptyIdIsRejected) {
  // 空 id 既不该进集合，也不该被当成合法请求。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(!store.PinSession("", &pinned).ok());
  EXPECT_TRUE(!store.UnpinSession("", &pinned).ok());
  EXPECT_TRUE(!store.ArchiveSession("").ok());
  EXPECT_TRUE(!store.UnarchiveSession("").ok());
  EXPECT_EQ(store.PinnedSessionIds().size(), static_cast<std::size_t>(0));
  EXPECT_EQ(store.ArchivedSessionIds().size(), static_cast<std::size_t>(0));
}

// ---------------------------------------- session/archive 同步到注册表集合
//
// 这三条钉住的是「会话归档命令与注册表集合必须一起动」的**存储层前提**：
// `Engine::SyncWorkspaceArchiveRegistry` 就是把下面这串调用原样执行（archive -> 落盘），
// 端点层再补一次推送。若这里的行为变了，端点同步也会跟着错。

RUN_TEST(WorkspacePin040_ArchivingPinnedSessionClearsPinAndUpdatesArchive) {
  // 复刻 lead 报的真 bug 路径：先置顶，再归档 —— 置顶必须掉，归档集合必须进。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  {
    dsh::WorkspaceStore store;
    std::vector<std::string> pinned;
    EXPECT_TRUE(store.PinSession("s1", &pinned).ok());
    EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("s1"));
    EXPECT_EQ(store.ArchivedSessionIds().size(), static_cast<std::size_t>(0));
    EXPECT_TRUE(store.ArchiveSession("s1").ok());
    // 置顶被清：不再出现在 pinned（否则客户端会把它钉在最前）。
    EXPECT_EQ(Join(store.PinnedSessionIds()), std::string(""));
    // 归档集合有它：baseline.archivedSessionIds 因此不再恒空。
    EXPECT_EQ(Join(store.ArchivedSessionIds()), std::string("s1"));
    // 一次写入两个集合都变，落盘后重启一致。
    EXPECT_TRUE(store.SaveTo(file).ok());
  }
  dsh::WorkspaceStore reloaded;
  EXPECT_TRUE(reloaded.LoadFrom(file).ok());
  EXPECT_EQ(reloaded.PinnedSessionIds().size(), static_cast<std::size_t>(0));
  EXPECT_EQ(Join(reloaded.ArchivedSessionIds()), std::string("s1"));
}

RUN_TEST(WorkspacePin040_UnarchiveAfterArchiveDoesNotRestorePin) {
  // 归档过的会话被取消归档后，**不会**凭空回到置顶集合（原版 :671-674）。
  dsh::WorkspaceStore store;
  std::vector<std::string> pinned;
  EXPECT_TRUE(store.PinSession("s1", &pinned).ok());
  EXPECT_TRUE(store.PinSession("s2", &pinned).ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("s2,s1"));
  EXPECT_TRUE(store.ArchiveSession("s1").ok());
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("s2"));
  EXPECT_TRUE(store.UnarchiveSession("s1").ok());
  EXPECT_EQ(Join(store.ArchivedSessionIds()), std::string(""));
  // 关键断言：取消归档**没有**把 s1 加回置顶。
  EXPECT_EQ(Join(store.PinnedSessionIds()), std::string("s2"));
}

RUN_TEST(WorkspacePin040_ArchiveSyncIsNoOpWhenSetUnchanged) {
  // SyncWorkspaceArchiveRegistry 只在集合真的变了才落盘/推送：
  // 「已归档再归档」「未归档再取消」都不该改动文件（也就不该发增量帧）。
  TempDir temp;
  const std::string file = Utf8(temp.path() / "workspaces.json");
  dsh::WorkspaceStore store;
  EXPECT_TRUE(store.ArchiveSession("s1").ok());
  EXPECT_TRUE(store.SaveTo(file).ok());
  const std::string baseline = ReadAll(file);
  // 已归档再归档：集合不变。
  EXPECT_TRUE(store.ArchiveSession("s1").ok());
  EXPECT_EQ(Join(store.ArchivedSessionIds()), std::string("s1"));
  EXPECT_TRUE(store.SaveTo(file).ok());
  EXPECT_EQ(ReadAll(file), baseline);
  // 未归档再取消：集合不变。
  EXPECT_TRUE(store.UnarchiveSession("never").ok());
  EXPECT_TRUE(store.SaveTo(file).ok());
  EXPECT_EQ(ReadAll(file), baseline);
}