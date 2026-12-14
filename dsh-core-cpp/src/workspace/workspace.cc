// SPDX-License-Identifier: Apache-2.0
#include "dsh/workspace/workspace.h"

#include <chrono>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string_view>
#include <utility>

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

Json WorkspaceView::ToJson() const {
  JsonObject object;
  object.reserve(6);
  object.emplace_back("workspaceId", Json(workspace_id));
  object.emplace_back("path", Json(path));
  object.emplace_back("title", Json(title));
  object.emplace_back("sessionIds", JsonArrayOfStrings(session_ids));
  object.emplace_back("createdAt", Json(created_at));
  object.emplace_back("updatedAt", Json(updated_at));
  return Json(std::move(object));
}

Status WorkspaceStore::CreateOrGet(const std::string& path, WorkspaceView* out, bool* created) {
  if (created != nullptr) *created = false;
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "CreateOrGet requires a non-null out");
  }

  std::string canonical;
  Status status = CanonicalizeDirectory(path, &canonical);
  if (!status.ok()) return status;

  const std::lock_guard<std::mutex> lock(mutex_);
  for (const WorkspaceView& existing : workspaces_) {
    if (existing.path == canonical) {
      *out = existing;  // 幂等：同一目录永远返回同一条记录与同一个 id
      return Status();
    }
  }

  WorkspaceView view;
  view.workspace_id = RandomUuidV4();
  view.path = canonical;
  view.title = DefaultTitle(FromUtf8(canonical));
  view.created_at = NowIso8601Millis();
  view.updated_at = view.created_at;
  workspaces_.push_back(view);

  *out = view;
  if (created != nullptr) *created = true;
  return Status();
}

std::vector<WorkspaceView> WorkspaceStore::All() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  return workspaces_;
}

Status WorkspaceStore::Remove(const std::string& workspace_id) {
  const std::lock_guard<std::mutex> lock(mutex_);
  for (auto it = workspaces_.begin(); it != workspaces_.end(); ++it) {
    if (it->workspace_id == workspace_id) {
      workspaces_.erase(it);
      return Status();
    }
  }
  return Status::Error(ErrorCode::kWorkspaceNotFound,
                       "workspace not found: '" + workspace_id + "'");
}

Status WorkspaceStore::AttachSession(const std::string& workspace_id,
                                    const std::string& session_id) {
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "session id is empty");
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  for (WorkspaceView& view : workspaces_) {
    if (view.workspace_id != workspace_id) continue;
    for (const std::string& attached : view.session_ids) {
      if (attached == session_id) return Status();  // 已挂载：不写、不动时间戳
    }
    view.session_ids.insert(view.session_ids.begin(), session_id);
    view.updated_at = NowIso8601Millis();
    return Status();
  }
  return Status::Error(ErrorCode::kWorkspaceNotFound,
                       "workspace not found: '" + workspace_id + "'");
}

Status WorkspaceStore::SaveTo(const std::string& file_path) {
  if (file_path.empty()) {
    return Status::Error(ErrorCode::kIo, "SaveTo requires a file path");
  }

  // 先在锁内取一致快照，再在锁外做慢 I/O，避免持锁写盘。
  std::string text;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    JsonArray records;
    records.reserve(workspaces_.size());
    for (const WorkspaceView& view : workspaces_) records.emplace_back(view.ToJson());
    JsonObject root;
    root.reserve(2);
    root.emplace_back("version", Json(std::int64_t{1}));
    root.emplace_back("workspaces", Json(std::move(records)));
    text = Json(std::move(root)).dump();
  }

  const fs::path target = FromUtf8(file_path);
  fs::path temporary = target;
  temporary += ".tmp";

  {
    std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
    if (!stream) {
      return Status::Error(ErrorCode::kIo, "cannot open temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.write(text.data(), static_cast<std::streamsize>(text.size()));
    stream.flush();
    if (!stream) {
      stream.close();
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo, "cannot write temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.close();
    if (stream.fail()) {
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo, "cannot flush temporary file: '" + ToUtf8(temporary) + "'");
    }
  }

  std::error_code ec;
  fs::rename(temporary, target, ec);
  if (ec) {
    // Windows 的 rename 不覆盖已存在文件：先删目标再改名。仅在必要时才删，
    // 这样常规路径上仍是单步原子替换。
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
      // 首次启动：没有落盘文件不是错误，注册表就是空的。
      const std::lock_guard<std::mutex> lock(mutex_);
      workspaces_.clear();
      return Status();
    }
    return Status::Error(ErrorCode::kIo, "cannot open '" + file_path + "'");
  }

  const std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
  if (stream.bad()) {
    return Status::Error(ErrorCode::kIo, "cannot read '" + file_path + "'");
  }

  Json document;
  Status status = Json::Parse(text, &document);
  if (!status.ok()) return status;
  if (!document.is_object()) {
    return Status::Error(ErrorCode::kParse, "workspace file is not a JSON object: '" + file_path + "'");
  }

  const Json* records = document.find("workspaces");
  if (records == nullptr || !records->is_array()) {
    return Status::Error(ErrorCode::kParse, "workspace file misses 'workspaces' array: '" + file_path + "'");
  }

  std::vector<WorkspaceView> parsed;
  parsed.reserve(records->array().size());
  std::size_t index = 0;
  for (const Json& record : records->array()) {
    if (!record.is_object()) {
      return Status::Error(ErrorCode::kParse,
                           "workspace record #" + std::to_string(index) + " is not an object");
    }
    WorkspaceView view;
    status = RequireString(record, "workspaceId", index, &view.workspace_id);
    if (!status.ok()) return status;
    status = RequireString(record, "path", index, &view.path);
    if (!status.ok()) return status;
    status = RequireString(record, "title", index, &view.title);
    if (!status.ok()) return status;
    status = RequireString(record, "createdAt", index, &view.created_at);
    if (!status.ok()) return status;
    status = RequireString(record, "updatedAt", index, &view.updated_at);
    if (!status.ok()) return status;

    if (view.workspace_id.empty() || view.path.empty()) {
      return Status::Error(ErrorCode::kParse,
                           "workspace record #" + std::to_string(index) + " has an empty id or path");
    }

    const Json* sessions = record.find("sessionIds");
    if (sessions != nullptr) {
      if (!sessions->is_array()) {
        return Status::Error(ErrorCode::kParse, "workspace record #" + std::to_string(index) +
                                                    " has a non-array 'sessionIds'");
      }
      for (const Json& session : sessions->array()) {
        if (!session.is_string()) {
          return Status::Error(ErrorCode::kParse, "workspace record #" + std::to_string(index) +
                                                      " has a non-string session id");
        }
        view.session_ids.push_back(session.as_string());
      }
    }

    parsed.push_back(std::move(view));
    ++index;
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  workspaces_ = std::move(parsed);
  return Status();
}

}  // namespace dsh
