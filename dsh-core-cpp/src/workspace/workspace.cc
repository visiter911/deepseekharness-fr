// SPDX-License-Identifier: Apache-2.0
#include "dsh/workspace/workspace.h"

#include <chrono>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <mutex>
#include <string_view>
#include <utility>
#include <vector>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <unistd.h>
#endif

#include "dsh/core/bytes.h"

namespace dsh {
namespace {

namespace fs = std::filesystem;

// u8string 在各平台上都是 UTF-8，用它做 path <-> string 的桥，避免 Windows 上
// 掉进 ANSI 代码页（中文路径会直接坏掉）。
std::string ToUtf8(const fs::path& path) {
  const std::u8string text = path.u8string();
  return std::string(reinterpret_cast<const char*>(text.data()), text.size());
}

fs::path FromUtf8(const std::string& text) {
  if (text.empty()) return fs::path();
  const auto* data = reinterpret_cast<const char8_t*>(text.data());
  return fs::path(std::u8string(data, text.size()));
}

// ------------------------------------------------------ 落盘的进程与替换原语

/// 当前进程号（拼进临时文件名，避免同一文件被两个进程共用同一个 `.tmp`）。
std::size_t ProcessId() {
#if defined(_WIN32)
  return static_cast<std::size_t>(GetCurrentProcessId());
#else
  return static_cast<std::size_t>(::getpid());
#endif
}

/// 把 `temporary` 原子地盖到 `target` 上。
///
/// * Windows：`MoveFileExW(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)`。
///   整个替换由**一次**系统调用完成，目标要么是旧文件、要么是新文件，不存在
///   「已删除、尚未改名」的窗口。`MOVEFILE_WRITE_THROUGH` 让改名在被确认返回前
///   落到盘上，避免掉电后看到「改名成功但内容还是旧的」。
/// * 其它平台：`std::filesystem::rename`（同目录内 POSIX 保证原子替换）。
///
/// 失败时**两边都不动**：目标保持原样，`temporary` 原封不动留给上层排障。
///
/// 这里刻意不出现「先 remove(target) 再 rename」的写法：Windows 上 rename 不能覆盖
/// 已存在的文件，早先正是靠 remove 绕开它，结果第二条 rename 一再失败（杀软、搜索
/// 索引占用都极常见）时，原文件已删、`.tmp` 又被清理，磁盘上的整份注册表直接消失。
Status ReplaceFileAtomically(const fs::path& temporary, const fs::path& target) {
#if defined(_WIN32)
  const std::wstring from = temporary.wstring();
  const std::wstring to = target.wstring();
  const DWORD flags = MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH;
  if (!MoveFileExW(from.c_str(), to.c_str(), flags)) {
    const DWORD error = GetLastError();
    // Win32 -> HRESULT，借 std::error_code 取到系统给的文本（与 std 同一套措辞）。
    const std::error_code code(static_cast<int>(error), std::system_category());
    return Status::Error(ErrorCode::kIo,
                         "cannot replace '" + ToUtf8(target) + "': " + code.message() +
                             " (temp kept: '" + ToUtf8(temporary) + "')");
  }
  return Status();
#else
  std::error_code ec;
  fs::rename(temporary, target, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "cannot replace '" + ToUtf8(target) + "': " + ec.message() +
                             " (temp kept: '" + ToUtf8(temporary) + "')");
  }
  return Status();
#endif
}

/// 残留临时文件多久没被动过才算「够旧」可以删。
///
/// 这是**保守**窗口：一次保存从「写临时文件」到「替换完成」只会持续毫秒级，哪怕磁盘
/// 极慢、临时文件被写满再落盘也远不到 10 分钟。反过来，超过这个窗口还没被替换掉的
/// `.tmp.*` 只可能是崩溃/杀进程/替换失败留下的死文件 —— 其拥有者进程早已不在（或
/// 至少没有任何线程还在写它），删掉不会伤到活跃写入。
///
/// 用 mtime 而不是 pid 做判据，正是为了修掉「跨进程重启后旧 pid 前缀的文件永不清理」：
/// 进程号会被复用，靠 pid 判断既可能误判旧文件属于自己、也可能让旧 pid 的文件一直留着。
constexpr std::int64_t kStaleTemporaryAgeSeconds = 600;

/// 清掉同目录下**够旧**的残留临时文件（历史失败/崩溃留下的）。
///
/// 判据只有两条，都不依赖「是哪个进程写的」：
///   1. 名字以 `<target>.tmp.` 开头（本 store 自己的临时文件命名空间）；
///   2. mtime 距今超过 [kStaleTemporaryAgeSeconds]（活跃进程的临时文件绝不会那么旧）。
/// 本次刚写的那一个不会被删（它要么已被替换走，要么还新鲜）。
///
/// 清理失败不影响保存结果：残留只是多占一点空间，下一次成功后还会再扫一遍。
void CleanupStaleTemporaries(const fs::path& target) {
  const std::string filename = ToUtf8(target.filename());
  if (filename.empty()) return;
  const std::string prefix = filename + ".tmp.";
  const fs::path directory = target.parent_path().empty() ? fs::path(".") : target.parent_path();
  const auto now = fs::file_time_type::clock::now();
  std::error_code ec;
  for (fs::directory_iterator it(directory, ec), end; !ec && it != end; it.increment(ec)) {
    const std::string name = ToUtf8(it->path().filename());
    if (name.size() <= prefix.size() || name.compare(0, prefix.size(), prefix) != 0) continue;
    std::error_code stamp_ec;
    const auto mtime = fs::last_write_time(it->path(), stamp_ec);
    if (stamp_ec) continue;  // 读不到时间就不动它（保守）
    const auto age = std::chrono::duration_cast<std::chrono::seconds>(now - mtime).count();
    // 时钟回拨导致 mtime 在未来（age 为负）时也算「新鲜」，不删。
    if (age < kStaleTemporaryAgeSeconds) continue;
    std::error_code ignored;
    fs::remove(it->path(), ignored);
  }
}

// ISO 8601 毫秒 + Z，原版 new Date().toISOString() 就是这个精度与写法。
std::string NowIso8601Millis() {
  using Clock = std::chrono::system_clock;
  auto millis = std::chrono::duration_cast<std::chrono::milliseconds>(
                    Clock::now().time_since_epoch())
                    .count();
  if (millis < 0) millis = 0;  // 系统时钟回拨时不产生负年份
  const auto seconds = static_cast<std::time_t>(millis / 1000);
  const long remainder = static_cast<long>(millis % 1000);

  std::tm utc{};
#if defined(_WIN32)
  if (gmtime_s(&utc, &seconds) != 0) return std::string();
#else
  if (gmtime_r(&seconds, &utc) == nullptr) return std::string();
#endif
  char buffer[40];
  std::snprintf(buffer, sizeof(buffer), "%04d-%02d-%02dT%02d:%02d:%02d.%03ldZ",
                utc.tm_year + 1900, utc.tm_mon + 1, utc.tm_mday, utc.tm_hour,
                utc.tm_min, utc.tm_sec, remainder);
  return std::string(buffer);
}

// 默认标题：末段目录名；根目录没有末段时退回根本身（"C:\" 这类要有可读名）。
std::string DefaultTitle(const fs::path& path) {
  std::string leaf = ToUtf8(path.filename());
  if (!leaf.empty()) return leaf;
  std::string root = ToUtf8(path.root_path());
  if (!root.empty()) return root;
  return ToUtf8(path);
}

// 把调用方给的路径规范化成唯一身份；不存在的路径在这里被拒绝。
// weakly_canonical 解析符号链接且容忍末段缺失，所以规范化后再判目录存在性。
Status CanonicalizeDirectory(const std::string& raw, std::string* out) {
  if (raw.empty()) {
    return Status::Error(ErrorCode::kWorkspaceInvalidPath, "workspace path is empty");
  }
  const fs::path given = FromUtf8(raw);
  if (!given.is_absolute()) {
    return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                         "workspace path is not fully qualified: '" + raw + "'");
  }

  std::error_code ec;
  const bool directory = fs::is_directory(given, ec);
  if (ec || !directory) {
    return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                         "workspace path is not an existing directory: '" + raw + "'");
  }

  fs::path canonical = fs::weakly_canonical(given, ec);
  if (ec) {
    ec.clear();
    canonical = given.lexically_normal();
  }
  *out = ToUtf8(canonical);
  return Status();
}

// 从 JSON 里取必须存在的字符串字段；缺失或类型不符都算解析失败。
Status RequireString(const Json& object, std::string_view key, std::size_t index,
                     std::string* out) {
  const Json* value = object.find(key);
  if (value == nullptr || !value->is_string()) {
    return Status::Error(ErrorCode::kParse,
                         "workspace record #" + std::to_string(index) + " misses string field '" +
                             std::string(key) + "'");
  }
  *out = value->as_string();
  return Status();
}

Json JsonArrayOfStrings(const std::vector<std::string>& values) {
  JsonArray array;
  array.reserve(values.size());
  for (const std::string& value : values) array.emplace_back(Json(value));
  return Json(std::move(array));
}

}  // namespace

Json EnvironmentView::ToJson() const {
  JsonObject object;
  JsonArray list;
  list.reserve(resources.size());
  for (const EnvironmentResource& resource : resources) {
    JsonObject item;
    item.emplace_back("kind", Json(resource.kind));
    item.emplace_back("path", Json(resource.path));
    list.emplace_back(Json(std::move(item)));
  }
  object.emplace_back("environmentId", Json(environment_id));
  object.emplace_back("resources", Json(std::move(list)));
  object.emplace_back("createdAt", Json(created_at));
  object.emplace_back("updatedAt", Json(updated_at));
  return Json(std::move(object));
}

Json WorkspaceView::ToJson(const std::string& main_directory) const {
  JsonObject object;
  object.reserve(7);
  object.emplace_back("workspaceId", Json(workspace_id));
  // 线上名不变，值改为默认环境的主目录（0.4 指南明确要求）。
  object.emplace_back("path", Json(main_directory));
  object.emplace_back("title", Json(title));
  object.emplace_back("defaultEnvironmentId", Json(default_environment_id));
  object.emplace_back("sessionIds", JsonArrayOfStrings(session_ids));
  object.emplace_back("createdAt", Json(created_at));
  object.emplace_back("updatedAt", Json(updated_at));
  return Json(std::move(object));
}

namespace {

// 规范化一条「已存」资源路径：**不要求目录存在**（已存目录后来被删也保留）。
Status CanonicalizeStoredDirectory(const std::string& raw, std::string* out) {
  if (raw.empty()) {
    return Status::Error(ErrorCode::kWorkspaceInvalidPath, "environment resource path is empty");
  }
  const fs::path given = FromUtf8(raw);
  if (!given.is_absolute()) {
    return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                         "environment resource path is not fully qualified: '" + raw + "'");
  }
  std::error_code ec;
  fs::path canonical = fs::weakly_canonical(given, ec);
  if (ec) {
    ec.clear();
    canonical = given.lexically_normal();
  }
  *out = ToUtf8(canonical);
  return Status();
}

// 校验并规范化 setResources 的资源列表（原版 setResources 口径）。
//
// 关键区别（原版要求）：**已经存在于此环境**的目录即使后来被删除也要保留，
// 所以这类路径只做「不要求存在」的规范化；**新加入**的条目才要求目录存在。
Status NormalizeResources(const std::vector<EnvironmentResource>& input,
                          const std::vector<EnvironmentResource>& existing,
                          std::vector<EnvironmentResource>* out) {
  if (input.empty()) {
    return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                         "environment resources must not be empty");
  }
  std::vector<EnvironmentResource> normalized;
  normalized.reserve(input.size());
  for (const EnvironmentResource& resource : input) {
    if (resource.kind != "dir") {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "environment resource kind must be 'dir', got '" + resource.kind + "'");
    }
    std::string canonical;
    const Status canonicalized = CanonicalizeStoredDirectory(resource.path, &canonical);
    if (!canonicalized.ok()) return canonicalized;
    // 是否是「已存目录」：按不要求存在的规范化结果比对（两侧都同一口径）。
    bool already_stored = false;
    for (const EnvironmentResource& kept : existing) {
      std::string kept_canonical;
      if (CanonicalizeStoredDirectory(kept.path, &kept_canonical).ok() && kept_canonical == canonical) {
        already_stored = true;
        break;
      }
    }
    // 新条目：目录必须真的存在（原版 ValidateNewDirectory）。
    if (!already_stored) {
      std::error_code ec;
      if (!fs::is_directory(FromUtf8(canonical), ec) || ec) {
        return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                             "workspace path is not an existing directory: '" + resource.path + "'");
      }
    }
    for (const EnvironmentResource& seen : normalized) {
      if (seen.path == canonical) {
        return Status::Error(ErrorCode::kWorkspaceInvalidPath,
                             "duplicate directory in environment resources: '" + canonical + "'");
      }
    }
    normalized.push_back(EnvironmentResource{"dir", canonical});
  }
  *out = std::move(normalized);
  return Status();
}

// 从 wire/磁盘的 resources 数组读回（迁移与加载共用）。
Status ParseResources(const Json& array, std::size_t index, std::vector<EnvironmentResource>* out) {
  if (!array.is_array() || array.array().empty()) {
    return Status::Error(ErrorCode::kParse,
                         "environment resources " + std::to_string(index) +
                             " must be a non-empty array");
  }
  std::vector<EnvironmentResource> parsed;
  for (const Json& item : array.array()) {
    const std::string kind = item.get_string("kind");
    const std::string path = item.get_string("path");
    if (kind != "dir" || path.empty()) {
      return Status::Error(ErrorCode::kParse,
                           "environment resource " + std::to_string(index) +
                               " must have kind 'dir' and a non-empty path");
    }
    std::string canonical;
    const Status canonicalized = CanonicalizeStoredDirectory(path, &canonical);
    if (!canonicalized.ok()) return canonicalized;
    parsed.push_back(EnvironmentResource{"dir", canonical});
  }
  *out = std::move(parsed);
  return Status();
}

}  // namespace
Status WorkspaceStore::CreateOrGet(const std::string& path, WorkspaceView* out, bool* created) {
  if (created != nullptr) *created = false;
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "CreateOrGet requires a non-null out");
  }
  std::string canonical;
  Status status = CanonicalizeDirectory(path, &canonical);
  if (!status.ok()) return status;

  const std::lock_guard<std::mutex> lock(mutex_);
  // 0.4：按**主目录**匹配，取注册表顺序中的第一个（多个工作区可同主目录）。
  for (const WorkspaceView& existing : workspaces_) {
    const auto env = environments_.find(existing.default_environment_id);
    if (env != environments_.end() && !env->second.resources.empty() &&
        env->second.resources.front().path == canonical) {
      *out = existing;
      return Status();
    }
  }
  const std::string now = NowIso8601Millis();
  EnvironmentView environment;
  environment.environment_id = RandomUuidV4();
  environment.resources.push_back(EnvironmentResource{"dir", canonical});
  environment.created_at = now;
  environment.updated_at = now;

  WorkspaceView view;
  view.workspace_id = RandomUuidV4();
  view.title = DefaultTitle(FromUtf8(canonical));
  view.default_environment_id = environment.environment_id;
  view.created_at = now;
  view.updated_at = now;

  environments_.emplace(environment.environment_id, environment);
  workspaces_.push_back(view);
  *out = view;
  if (created != nullptr) *created = true;
  return Status();
}

std::optional<WorkspaceView> WorkspaceStore::ResolveByPath(const std::string& path) const {
  std::string canonical;
  if (!CanonicalizeStoredDirectory(path, &canonical).ok()) return std::nullopt;
  const std::lock_guard<std::mutex> lock(mutex_);
  for (const WorkspaceView& existing : workspaces_) {
    const auto env = environments_.find(existing.default_environment_id);
    if (env != environments_.end() && !env->second.resources.empty() &&
        env->second.resources.front().path == canonical) {
      return existing;
    }
  }
  return std::nullopt;
}

std::vector<WorkspaceView> WorkspaceStore::All() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  return workspaces_;
}

std::map<std::string, EnvironmentView> WorkspaceStore::AllEnvironments() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  return environments_;
}

std::optional<EnvironmentView> WorkspaceStore::DefaultEnvironment(
    const std::string& workspace_id) const {
  const std::lock_guard<std::mutex> lock(mutex_);
  for (const WorkspaceView& view : workspaces_) {
    if (view.workspace_id != workspace_id) continue;
    const auto env = environments_.find(view.default_environment_id);
    if (env == environments_.end()) return std::nullopt;
    return env->second;
  }
  return std::nullopt;
}

std::string WorkspaceStore::MainDirectory(const std::string& workspace_id) const {
  const auto environment = DefaultEnvironment(workspace_id);
  if (!environment.has_value() || environment->resources.empty()) return std::string();
  return environment->resources.front().path;
}

Status WorkspaceStore::SetResources(const std::string& environment_id,
                                    const std::vector<EnvironmentResource>& resources,
                                    EnvironmentView* out) {
  // 先取该环境当前的资源（「已存目录」集合），再校验（锁内完成，避免 TOCTOU）。
  const std::lock_guard<std::mutex> lock(mutex_);
  const auto env = environments_.find(environment_id);
  if (env == environments_.end()) {
    return Status::Error(ErrorCode::kWorkspaceNotFound,
                         "environment not found: '" + environment_id + "'");
  }
  std::vector<EnvironmentResource> normalized;
  const Status validated = NormalizeResources(resources, env->second.resources, &normalized);
  if (!validated.ok()) return validated;
  env->second.resources = std::move(normalized);
  env->second.updated_at = NowIso8601Millis();
  if (out != nullptr) *out = env->second;
  return Status();
}

Status WorkspaceStore::Remove(const std::string& workspace_id,
                              std::string* removed_environment_id) {
  if (removed_environment_id != nullptr) removed_environment_id->clear();
  const std::lock_guard<std::mutex> lock(mutex_);
  for (auto it = workspaces_.begin(); it != workspaces_.end(); ++it) {
    if (it->workspace_id != workspace_id) continue;
    // 连同它的默认环境一起删：v3 的环境只属于一个工作区。
    // 注意：**只**删注册与环境 —— 目录、会话、日志一律不动（原版 delete 语义）。
    const std::string environment_id = it->default_environment_id;
    environments_.erase(environment_id);
    workspaces_.erase(it);
    if (removed_environment_id != nullptr) *removed_environment_id = environment_id;
    return Status();
  }
  return Status::Error(ErrorCode::kWorkspaceNotFound, "workspace not found: '" + workspace_id + "'");
}

// --------------------------------------------- 事务式删除的配套原语（复审 M2）

Status WorkspaceStore::SnapshotForRestore(const std::string& workspace_id,
                                           WorkspaceView* out_workspace,
                                           EnvironmentView* out_environment,
                                           std::size_t* out_index) const {
  if (out_workspace == nullptr || out_environment == nullptr || out_index == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "snapshot outputs must not be null");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  for (std::size_t index = 0; index < workspaces_.size(); ++index) {
    if (workspaces_[index].workspace_id != workspace_id) continue;
    *out_workspace = workspaces_[index];
    *out_index = index;
    // 环境按 id 现取：理论上一定存在（v3 不变量），但缺了也不当成错误 ——
    // 回滚时按空 id 处理，不做凭空的补齐。
    *out_environment = EnvironmentView{};
    const auto env = environments_.find(workspaces_[index].default_environment_id);
    if (env != environments_.end()) *out_environment = env->second;
    return Status();
  }
  return Status::Error(ErrorCode::kWorkspaceNotFound, "workspace not found: '" + workspace_id + "'");
}

Status WorkspaceStore::RestoreDeleted(const WorkspaceView& workspace,
                                      const EnvironmentView& environment,
                                      std::size_t index) {
  if (workspace.workspace_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspace id is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  // 幂等：已经在了就什么都不做（回滚路径可能被重入，或删除本身没生效）。
  for (const WorkspaceView& existing : workspaces_) {
    if (existing.workspace_id == workspace.workspace_id) return Status();
  }
  if (!environment.environment_id.empty() && environments_.count(environment.environment_id) == 0) {
    environments_.emplace(environment.environment_id, environment);
  }
  // 放回原位置：位置越界就夹到末尾（注册表可能已被并发请求改过大小）。
  const std::size_t position = index < workspaces_.size() ? index : workspaces_.size();
  workspaces_.insert(workspaces_.begin() + static_cast<std::ptrdiff_t>(position), workspace);
  return Status();
}

Status WorkspaceStore::AttachSession(const std::string& workspace_id,
                                     const std::string& session_id) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session id is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  WorkspaceView* target = nullptr;
  for (WorkspaceView& view : workspaces_) {
    if (view.workspace_id == workspace_id) target = &view;
    // 0.4：同一会话只能被**一个**工作区记账（原版 WorkspaceSessionOwnedError）。
    if (view.workspace_id != workspace_id) {
      for (const std::string& owned : view.session_ids) {
        if (owned == session_id) {
          return Status::Error(ErrorCode::kWorkspaceSessionOwned,
                               "session '" + session_id + "' already belongs to workspace '" +
                                   view.workspace_id + "'");
        }
      }
    }
  }
  if (target == nullptr) {
    return Status::Error(ErrorCode::kWorkspaceNotFound,
                         "workspace not found: '" + workspace_id + "'");
  }
  for (const std::string& owned : target->session_ids) {
    if (owned == session_id) return Status();  // 已属本工作区：幂等
  }
  target->session_ids.insert(target->session_ids.begin(), session_id);
  target->updated_at = NowIso8601Millis();
  return Status();
}

std::string WorkspaceStore::OwnerOfSession(const std::string& session_id) const {
  const std::lock_guard<std::mutex> lock(mutex_);
  for (const WorkspaceView& view : workspaces_) {
    for (const std::string& owned : view.session_ids) {
      if (owned == session_id) return view.workspace_id;
    }
  }
  return std::string();
}

Status WorkspaceStore::Rename(const std::string& workspace_id, const std::string& title,
                              WorkspaceView* out) {
  if (title.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "workspace title is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  for (WorkspaceView& view : workspaces_) {
    if (view.workspace_id != workspace_id) continue;
    // 0.4：标题允许与其它工作区相同（workspace/name-conflict 不再存在）。
    view.title = title;
    view.updated_at = NowIso8601Millis();
    if (out != nullptr) *out = view;
    return Status();
  }
  return Status::Error(ErrorCode::kWorkspaceNotFound, "workspace not found: '" + workspace_id + "'");
}
Status WorkspaceStore::SaveTo(const std::string& file_path) {
  if (file_path.empty()) {
    return Status::Error(ErrorCode::kIo, "SaveTo requires a file path");
  }
  std::string text;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    JsonArray records;
    records.reserve(workspaces_.size());
    for (const WorkspaceView& view : workspaces_) {
      const auto env = environments_.find(view.default_environment_id);
      const std::string main_directory =
          env != environments_.end() && !env->second.resources.empty() ? env->second.resources.front().path
                                                                       : std::string();
      records.emplace_back(view.ToJson(main_directory));
    }
    JsonArray environment_array;
    environment_array.reserve(environments_.size());
    for (const auto& kv : environments_) environment_array.emplace_back(kv.second.ToJson());
    JsonObject root;
    root.reserve(5);
    // 0.4：workspace 域版本 3（更早的版本读到它会以 version-mismatch 拒绝）。
    root.emplace_back("version", Json(kVersion));
    root.emplace_back("workspaces", Json(std::move(records)));
    root.emplace_back("environments", Json(std::move(environment_array)));
    // 0.4 rc.1 全局状态（原版 workspace/src/index.ts:150 的 global 段）：两个集合都是
    // 会话 id 字符串数组、默认空、无逐项对象或时间戳；置顶数组最近的在前。
    root.emplace_back("archivedSessionIds", Json(JsonArrayOfStrings(archived_session_ids_)));
    root.emplace_back("pinnedSessionIds", Json(JsonArrayOfStrings(pinned_session_ids_)));
    text = Json(std::move(root)).dump();
  }

  const fs::path target = FromUtf8(file_path);
  // 整段串行化：取快照的顺序必须与覆盖文件的顺序一致，否则后来的请求可能带着**更旧**
  // 的快照先落地（内存改动的先后被打乱）。所以 save_mutex_ 从取快照一直持到替换完成。
  const std::lock_guard<std::mutex> save_lock(save_mutex_);
  // 临时文件名唯一：`.tmp.<pid>.<seq>`。不同调用方不再共用同一个 `.tmp`
  //（早先固定是 `.tmp`，两个并发写会同时以 trunc 打开它，内容交错）。
  const std::size_t sequence = ++save_sequence_;
  fs::path temporary = target;
  temporary += ".tmp." + std::to_string(ProcessId()) + "." + std::to_string(sequence);
  {
    std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
    if (!stream) {
      return Status::Error(ErrorCode::kIo, "cannot open temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.write(text.data(), static_cast<std::streamsize>(text.size()));
    stream.flush();
    if (!stream) {
      stream.close();
      // 写失败：这份临时文件是我们自己刚创建的残片，删掉它不影响任何既有数据。
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo, "cannot write temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.close();
  }
  // 替换：**绝不**先删目标再改名（那样会出现「目标不存在」的窗口，改名再失败就
  // 把原文件与临时文件一起弄丢）。失败时两份都留着，交给上层报错与排障。
  const Status replaced = ReplaceFileAtomically(temporary, target);
  if (!replaced.ok()) return replaced;
  // 成功之后顺手清掉够旧的残留临时文件（历史失败/崩溃留下的，含别的进程写的）。
  CleanupStaleTemporaries(target);
  return Status();
}

Status WorkspaceStore::LoadFrom(const std::string& file_path) {
  if (file_path.empty()) {
    return Status::Error(ErrorCode::kIo, "LoadFrom requires a file path");
  }
  const fs::path source = FromUtf8(file_path);
  std::ifstream stream(source, std::ios::binary);
  if (!stream) {
    std::error_code ec;
    const bool exists = fs::exists(source, ec);
    if (!ec && !exists) {
      const std::lock_guard<std::mutex> lock(mutex_);
      workspaces_.clear();
      environments_.clear();
      return Status();
    }
    return Status::Error(ErrorCode::kIo, "cannot open '" + file_path + "'");
  }
  const std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
  if (stream.bad()) return Status::Error(ErrorCode::kIo, "cannot read '" + file_path + "'");

  Json document;
  Status status = Json::Parse(text, &document);
  if (!status.ok()) return status;
  if (!document.is_object()) {
    return Status::Error(ErrorCode::kParse, "workspace file is not a JSON object: '" + file_path + "'");
  }
  const std::int64_t version = document.get_int64("version", 1);
  if (version > kVersion) {
    // 单向迁移：v3 只能被 v3 及以后读懂，旧版本会拒绝（这里也一样，不猜语义）。
    return Status::Error(ErrorCode::kParse, "workspace store version-mismatch: file has version " +
                                               std::to_string(version) + ", this build writes " +
                                               std::to_string(kVersion));
  }
  const Json* records = document.find("workspaces");
  if (records == nullptr || !records->is_array()) {
    return Status::Error(ErrorCode::kParse,
                         "workspace file misses 'workspaces' array: '" + file_path + "'");
  }

  std::vector<WorkspaceView> parsed;
  std::map<std::string, EnvironmentView> parsed_environments;
  parsed.reserve(records->array().size());
  // ---- v3：先读 environments 表（工作区引用它）。----
  if (version >= 3) {
    const Json* environment_field = document.find("environments");
    if (environment_field == nullptr || !environment_field->is_array()) {
      return Status::Error(ErrorCode::kParse, "workspace v3 file misses 'environments' array");
    }
    std::size_t environment_index = 0;
    for (const Json& record : environment_field->array()) {
      EnvironmentView environment;
      const Status id_status = RequireString(record, "environmentId", environment_index, &environment.environment_id);
      if (!id_status.ok()) return id_status;
      const Json* resources_json = record.find("resources");
      if (resources_json == nullptr) {
        return Status::Error(ErrorCode::kParse, "environment record misses 'resources'");
      }
      const Status resources_status = ParseResources(*resources_json, environment_index, &environment.resources);
      if (!resources_status.ok()) return resources_status;
      environment.created_at = record.get_string("createdAt");
      environment.updated_at = record.get_string("updatedAt");
      parsed_environments.emplace(environment.environment_id, std::move(environment));
      ++environment_index;
    }
  }

  std::size_t index = 0;
  for (const Json& record : records->array()) {
    if (!record.is_object()) {
      return Status::Error(ErrorCode::kParse, "workspace record #" + std::to_string(index) + " is not an object");
    }
    WorkspaceView view;
    const Status id_status = RequireString(record, "workspaceId", index, &view.workspace_id);
    if (!id_status.ok()) return id_status;
    view.title = record.get_string("title");
    view.created_at = record.get_string("createdAt");
    view.updated_at = record.get_string("updatedAt");
    if (const Json* sessions = record.find("sessionIds"); sessions != nullptr && sessions->is_array()) {
      for (const Json& id : sessions->array()) {
        if (id.is_string()) view.session_ids.push_back(id.as_string());
      }
    }
    if (version >= 3) {
      const Status environment_status =
          RequireString(record, "defaultEnvironmentId", index, &view.default_environment_id);
      if (!environment_status.ok()) return environment_status;
      if (parsed_environments.find(view.default_environment_id) == parsed_environments.end()) {
        return Status::Error(ErrorCode::kParse, "workspace '" + view.workspace_id +
                                                 "' references a missing environment '" +
                                                 view.default_environment_id + "'");
      }
    } else {
      // ---- v1/v2 -> v3 单向迁移：旧记录里的 path 生成「只含该目录」的环境。----
      const std::string legacy_path = record.get_string("path");
      if (legacy_path.empty()) {
        return Status::Error(ErrorCode::kParse, "legacy workspace record misses 'path'");
      }
      std::string canonical;
      const Status canonicalized = CanonicalizeStoredDirectory(legacy_path, &canonical);
      if (!canonicalized.ok()) return canonicalized;
      EnvironmentView environment;
      // 确定性 id：同一旧记录迁移两次得到同一个环境 id（幂等写回不会抖动）。
      environment.environment_id = "env-" + view.workspace_id;
      environment.resources.push_back(EnvironmentResource{"dir", canonical});
      environment.created_at = view.created_at;
      environment.updated_at = view.updated_at;
      view.default_environment_id = environment.environment_id;
      parsed_environments.emplace(environment.environment_id, std::move(environment));
    }
    parsed.push_back(std::move(view));
    ++index;
  }
  // 0.4 rc.1 全局状态：两个集合缺省为空（v1/v2 文件本来就没有这两段）。
  std::vector<std::string> parsed_archived;
  std::vector<std::string> parsed_pinned;
  for (const char* key : {"archivedSessionIds", "pinnedSessionIds"}) {
    const Json* field = document.find(key);
    std::vector<std::string>* target_list =
        std::string(key) == "archivedSessionIds" ? &parsed_archived : &parsed_pinned;
    if (field == nullptr || field->is_null()) continue;
    if (!field->is_array()) {
      return Status::Error(ErrorCode::kParse,
                           std::string("workspace file '") + key + "' must be an array");
    }
    for (const Json& id : field->array()) {
      if (!id.is_string() || id.as_string().empty()) {
        return Status::Error(ErrorCode::kParse,
                             std::string("workspace file '") + key +
                                 "' holds a non-string session id");
      }
      // 同一 id 重复出现：只保留首次（置顶顺序即首次出现顺序）。
      const std::string value = id.as_string();
      bool seen = false;
      for (const std::string& existing : *target_list) {
        if (existing == value) {
          seen = true;
          break;
        }
      }
      if (!seen) target_list->push_back(value);
    }
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  workspaces_ = std::move(parsed);
  environments_ = std::move(parsed_environments);
  archived_session_ids_ = std::move(parsed_archived);
  pinned_session_ids_ = std::move(parsed_pinned);
  return Status();
}
// ------------------------------------------- 0.4 rc.1 置顶 / 归档集合
//
// 原版 workspace/src/index.ts:562-732。两个集合是**注册表级**的（不挂在某个工作区上），
// 因此这里不校验 workspaceId；它们只影响界面排序与显隐。
// 置顶与归档互斥（原版 :582，"pinning and archival are mutually exclusive"）：
//   * 归档在同一次写入里清掉置顶（:606-607）；
//   * 置顶已归档的会话失败（:699-701 WorkspaceArchivedSessionPinError）；
//   * 取消归档**不**恢复置顶（:671-674 只动 archived 集合）。

std::vector<std::string> WorkspaceStore::ArchivedSessionIds() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  return archived_session_ids_;
}

std::vector<std::string> WorkspaceStore::PinnedSessionIds() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  return pinned_session_ids_;
}

Status WorkspaceStore::ArchiveSession(const std::string& session_id) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session id is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  // 已归档：原版 :593 直接返回，不写、不探测。
  for (const std::string& id : archived_session_ids_) {
    if (id == session_id) return Status();
  }
  archived_session_ids_.push_back(session_id);
  // 同一次写入里清掉置顶（:607）。
  for (auto it = pinned_session_ids_.begin(); it != pinned_session_ids_.end();) {
    if (*it == session_id) it = pinned_session_ids_.erase(it); else ++it;
  }
  return Status();
}

Status WorkspaceStore::UnarchiveSession(const std::string& session_id) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session id is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  // 不在集合里：原版 :669 直接返回，不写。
  bool present = false;
  for (const std::string& id : archived_session_ids_) {
    if (id == session_id) {
      present = true;
      break;
    }
  }
  if (!present) return Status();
  for (auto it = archived_session_ids_.begin(); it != archived_session_ids_.end();) {
    if (*it == session_id) it = archived_session_ids_.erase(it); else ++it;
  }
  // 刻意**不**把置顶加回来：归档时已经清掉，恢复归档只恢复可见性。
  return Status();
}

Status WorkspaceStore::PinSession(const std::string& session_id,
                                  std::vector<std::string>* out_pinned) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session id is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  // 已置顶：原版 :698 直接返回，不写、不重排（再次置顶不会把它提到最前）。
  for (const std::string& id : pinned_session_ids_) {
    if (id == session_id) {
      if (out_pinned != nullptr) *out_pinned = pinned_session_ids_;
      return Status();
    }
  }
  // 已归档：置顶与归档互斥，拒绝（原版 :699-701）。
  for (const std::string& id : archived_session_ids_) {
    if (id == session_id) {
      return Status::Error(ErrorCode::kWorkspaceArchivedSessionPin,
                           "cannot pin session '" + session_id +
                               "': the session is archived");
    }
  }
  pinned_session_ids_.insert(pinned_session_ids_.begin(), session_id);
  if (out_pinned != nullptr) *out_pinned = pinned_session_ids_;
  return Status();
}

Status WorkspaceStore::UnpinSession(const std::string& session_id,
                                    std::vector<std::string>* out_pinned) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session id is empty");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  // 不在集合里：原版 :726 不是错误（幂等，丢掉与归档的竞态也不报）。
  for (auto it = pinned_session_ids_.begin(); it != pinned_session_ids_.end();) {
    if (*it == session_id) it = pinned_session_ids_.erase(it); else ++it;
  }
  if (out_pinned != nullptr) *out_pinned = pinned_session_ids_;
  return Status();
}

std::optional<WorkspaceView> WorkspaceStore::Get(const std::string& workspace_id) const {
  if (workspace_id.empty()) return std::nullopt;
  const std::lock_guard<std::mutex> lock(mutex_);
  for (const WorkspaceView& view : workspaces_) {
    if (view.workspace_id == workspace_id) return view;
  }
  return std::nullopt;
}

std::size_t WorkspaceStore::CountStartingIn(const std::string& canonical_path) const {
  if (canonical_path.empty()) return 0;
  const std::lock_guard<std::mutex> lock(mutex_);
  std::size_t count = 0;
  for (const WorkspaceView& view : workspaces_) {
    const auto env = environments_.find(view.default_environment_id);
    if (env == environments_.end() || env->second.resources.empty()) continue;
    if (env->second.resources.front().path == canonical_path) ++count;
  }
  return count;
}

std::vector<std::string> WorkspaceStore::MainDirectories() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  std::vector<std::string> out;
  out.reserve(workspaces_.size());
  for (const WorkspaceView& view : workspaces_) {
    const auto env = environments_.find(view.default_environment_id);
    out.push_back(env != environments_.end() && !env->second.resources.empty()
                      ? env->second.resources.front().path
                      : std::string());
  }
  return out;
}

}  // namespace dsh
