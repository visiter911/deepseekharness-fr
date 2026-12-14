// SPDX-License-Identifier: Apache-2.0
#include "dsh/settings/store.h"

#include <algorithm>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <utility>

namespace dsh {
namespace settings {
namespace {

namespace fs = std::filesystem;

// u8string 在各平台都是 UTF-8；用它做 path <-> string 的桥，避免 Windows 上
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

Status Rejected(ErrorCode code, const std::string& message) {
  Json details(JsonObject{});
  details["code"] = Json(std::string(kSettingRejected));
  return Status::Error(code, std::string(kSettingRejected) + ": " + message, details.dump());
}

Status Conflict(int expected, int actual) {
  Json details(JsonObject{});
  details["code"] = Json(std::string(kSettingConflict));
  details["expectedRevision"] = Json(std::int64_t{expected});
  details["revision"] = Json(std::int64_t{actual});
  return Status::Error(ErrorCode::kGatewayInternal,
                       std::string(kSettingConflict) + ": expected revision " +
                           std::to_string(expected) + ", actual " + std::to_string(actual),
                       details.dump());
}

// 深合并：对象逐键递归，数组与标量整体替换。等价于原版 schemastery 的
// defaults -> base -> user 合成语义。
Json DeepMerge(const Json& base, const Json& overlay) {
  if (!base.is_object() || !overlay.is_object()) return overlay;
  Json result = base;
  for (const auto& kv : overlay.object()) {
    const Json* existing = result.find(kv.first);
    if (existing != nullptr && existing->is_object() && kv.second.is_object()) {
      result[kv.first] = DeepMerge(*existing, kv.second);
    } else {
      result[kv.first] = kv.second;
    }
  }
  return result;
}

// 浅合并：只在最外层覆盖键，Update 用它（原版 settings/update 就是 merge 一层）。
Json ShallowMerge(const Json& base, const Json& overlay) {
  Json result = base.is_object() ? base : Json(JsonObject{});
  for (const auto& kv : overlay.object()) result[kv.first] = kv.second;
  return result;
}

void EraseKey(Json* object, const std::string& key) {
  if (object == nullptr || !object->is_object()) return;
  JsonObject& entries = object->object();
  for (auto it = entries.begin(); it != entries.end(); ++it) {
    if (it->first == key) {
      entries.erase(it);
      return;
    }
  }
}

// path 为空即 section 根：直接把整个节点换成 value。
void SetAtPath(Json* node, const std::vector<std::string>& path, std::size_t index, Json value) {
  if (index >= path.size()) {
    *node = std::move(value);
    return;
  }
  if (!node->is_object()) *node = Json(JsonObject{});
  SetAtPath(&(*node)[path[index]], path, index + 1, std::move(value));
}

void UnsetAtPath(Json* node, const std::vector<std::string>& path, std::size_t index) {
  if (index >= path.size()) {
    *node = Json(JsonObject{});  // 根：清空整层
    return;
  }
  if (!node->is_object()) return;
  if (index + 1 == path.size()) {
    EraseKey(node, path[index]);
    return;
  }
  for (auto& kv : node->object()) {
    if (kv.first == path[index]) {
      UnsetAtPath(&kv.second, path, index + 1);
      return;
    }
  }
}

// 脱敏时整条路径删掉，不保留占位（原版行为：value 里根本看不到这个键）。
void DeleteAtPath(Json* node, const std::vector<std::string>& path, std::size_t index) {
  if (node == nullptr || !node->is_object() || path.empty()) return;
  if (index + 1 == path.size()) {
    EraseKey(node, path[index]);
    return;
  }
  for (auto& kv : node->object()) {
    if (kv.first == path[index]) {
      DeleteAtPath(&kv.second, path, index + 1);
      return;
    }
  }
}

bool GetAtPath(const Json& node, const std::vector<std::string>& path, const Json** out) {
  const Json* current = &node;
  for (const std::string& key : path) {
    if (!current->is_object()) return false;
    const Json* next = current->find(key);
    if (next == nullptr) return false;
    current = next;
  }
  *out = current;
  return true;
}

// 解析 ops 里的 path 数组；元素必须全是字符串。
bool ParsePath(const Json& raw, std::vector<std::string>* out, std::string* error) {
  if (!raw.is_array()) {
    *error = "path must be an array of strings";
    return false;
  }
  out->clear();
  out->reserve(raw.array().size());
  for (const Json& item : raw.array()) {
    if (!item.is_string()) {
      *error = "path must be an array of strings";
      return false;
    }
    out->push_back(item.as_string());
  }
  return true;
}

// schemastery 子集里 role == 'secret' 的字段路径：[字段名]。
std::vector<std::vector<std::string>> ExtractSecretPaths(const Json& schema) {
  std::vector<std::vector<std::string>> paths;
  if (!schema.is_object()) return paths;
  const Json* dict = schema.find("dict");
  if (dict == nullptr || !dict->is_object()) return paths;
  for (const auto& kv : dict->object()) {
    if (!kv.second.is_object()) continue;
    if (kv.second.get_string("role") == "secret") paths.push_back({kv.first});
  }
  return paths;
}

bool IsEmptyObject(const Json& value) {
  return value.is_object() && value.object().empty();
}

}  // namespace

// ------------------------------------------------------------------ 视图

Json SecretSlot::ToJson() const {
  JsonObject object;
  object.reserve(2);
  JsonArray keys;
  keys.reserve(path.size());
  for (const std::string& key : path) keys.emplace_back(Json(key));
  object.emplace_back("path", Json(std::move(keys)));
  object.emplace_back("set", Json(set));
  return Json(std::move(object));
}

Json NamespaceView::ToJson() const {
  // secret 只在这里脱敏：内存里保留真值供 provider 使用，wire 上永远不出现。
  Json safe_value = value;
  Json safe_base = base;
  Json safe_user = has_user ? user : Json(JsonObject{});
  for (const SecretSlot& secret : secrets) {
    DeleteAtPath(&safe_value, secret.path, 0);
    DeleteAtPath(&safe_base, secret.path, 0);
    if (has_user) DeleteAtPath(&safe_user, secret.path, 0);
  }

  JsonObject object;
  object.reserve(9);
  object.emplace_back("autoGenerate", Json(false));
  object.emplace_back("ns", Json(ns));
  object.emplace_back("schema", Json(schema));
  object.emplace_back("value", std::move(safe_value));
  object.emplace_back("base", std::move(safe_base));
  if (has_user) object.emplace_back("user", std::move(safe_user));
  object.emplace_back("applies", Json(std::string("live")));
  JsonArray slots;
  slots.reserve(secrets.size());
  for (const SecretSlot& secret : secrets) slots.emplace_back(secret.ToJson());
  object.emplace_back("secrets", Json(std::move(slots)));
  object.emplace_back("revision", Json(std::int64_t{revision}));
  return Json(std::move(object));
}

// ------------------------------------------------------------------ 构造

SettingsStore::SettingsStore(std::string home_dir) : home_dir_(std::move(home_dir)) {
  if (!home_dir_.empty()) {
    file_path_ = ToUtf8(FromUtf8(home_dir_) / "settings.json");
  }
}

// ------------------------------------------------------------------ 注册

void SettingsStore::Register(std::string ns, Json schema, Json defaults) {
  if (ns.empty()) return;
  Entry entry;
  entry.ns = ns;
  entry.schema = schema.is_object() ? std::move(schema) : Json(JsonObject{});
  entry.defaults = defaults.is_object() ? std::move(defaults) : Json(JsonObject{});
  entry.secret_paths = ExtractSecretPaths(entry.schema);

  const std::lock_guard<std::mutex> lock(mutex_);
  for (Entry& existing : entries_) {
    if (existing.ns != ns) continue;
    existing = std::move(entry);  // 重复注册只刷新 schema/defaults，user 与 revision 不动
    view_cache_.erase(ns);
    return;
  }
  entries_.push_back(std::move(entry));
}

const SettingsStore::Entry* SettingsStore::FindEntry(std::string_view ns) const {
  for (const Entry& entry : entries_) {
    if (entry.ns == ns) return &entry;
  }
  return nullptr;
}

SettingsStore::Layer SettingsStore::LayerFor(const std::string& ns) const {
  const auto it = layers_.find(ns);
  return it == layers_.end() ? Layer() : it->second;
}

// ------------------------------------------------------------------ 视图构建

NamespaceView SettingsStore::BuildView(const Entry& entry) const {
  const Layer layer = LayerFor(entry.ns);

  NamespaceView view;
  view.ns = entry.ns;
  view.schema = entry.schema;
  view.base = entry.defaults;
  view.user = layer.has_user ? layer.user : Json(JsonObject{});
  view.has_user = layer.has_user;
  view.revision = layer.revision;
  // 合成顺序 defaults -> base -> user；本实现没有独立 base 层，base 即 defaults。
  view.value = DeepMerge(view.base, view.user);

  view.secrets.reserve(entry.secret_paths.size());
  for (const std::vector<std::string>& path : entry.secret_paths) {
    SecretSlot slot;
    slot.path = path;
    const Json* found = nullptr;
    if (layer.has_user && GetAtPath(layer.user, path, &found) && found != nullptr) {
      // 「存在且非空串」才算配过；空串视为清空。
      slot.set = !found->is_null() && !(found->is_string() && found->as_string().empty());
    }
    view.secrets.push_back(std::move(slot));
  }
  return view;
}

std::vector<NamespaceView> SettingsStore::Describe() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  std::vector<NamespaceView> views;
  views.reserve(entries_.size());
  for (const Entry& entry : entries_) {
    views.push_back(BuildView(entry));
    view_cache_[entry.ns] = views.back();
  }
  return views;
}

const NamespaceView* SettingsStore::Find(std::string_view ns) const {
  const std::lock_guard<std::mutex> lock(mutex_);
  const Entry* entry = FindEntry(ns);
  if (entry == nullptr) return nullptr;
  NamespaceView& cached = view_cache_[entry->ns];
  cached = BuildView(*entry);
  return &cached;
}

std::vector<SecretSlot> SettingsStore::Secrets(const std::string& ns) const {
  const std::lock_guard<std::mutex> lock(mutex_);
  const Entry* entry = FindEntry(ns);
  if (entry == nullptr) return {};
  return BuildView(*entry).secrets;
}

bool SettingsStore::HasDocument() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  if (file_path_.empty()) return false;
  std::error_code ec;
  return fs::exists(FromUtf8(file_path_), ec) && !ec;
}

// ------------------------------------------------------------------ 写

Status SettingsStore::CheckRevision(const Entry& entry, int expected_revision) const {
  if (expected_revision == kAnyRevision) return Status();
  const Layer layer = LayerFor(entry.ns);
  if (layer.revision == expected_revision) return Status();
  return Conflict(expected_revision, layer.revision);
}

Status SettingsStore::Commit(const Entry& entry, Json next_user, NamespaceView* out) {
  Layer& layer = layers_[entry.ns];
  layer.user = std::move(next_user);
  // user 为空对象等同于「没有任何覆盖」，wire 上就不输出 user。
  layer.has_user = !(layer.user.is_null() || IsEmptyObject(layer.user));
  ++layer.revision;
  if (out != nullptr) *out = BuildView(entry);
  return Status();
}

Status SettingsStore::Update(const std::string& ns, const Json& patch, int expected_revision,
                             NamespaceView* out) {
  if (!patch.is_object()) {
    return Rejected(ErrorCode::kArgumentsInvalid, "patch must be an object");
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  const Entry* entry = FindEntry(ns);
  if (entry == nullptr) {
    return Rejected(ErrorCode::kNotFound, "namespace not registered: '" + ns + "'");
  }
  Status status = CheckRevision(*entry, expected_revision);
  if (!status.ok()) return status;

  const Layer layer = LayerFor(ns);
  const Json current = layer.has_user ? layer.user : Json(JsonObject{});
  return Commit(*entry, ShallowMerge(current, patch), out);
}

Status SettingsStore::Replace(const std::string& ns, const Json& section, int expected_revision,
                              NamespaceView* out) {
  if (!section.is_object()) {
    return Rejected(ErrorCode::kArgumentsInvalid, "section must be an object");
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  const Entry* entry = FindEntry(ns);
  if (entry == nullptr) {
    return Rejected(ErrorCode::kNotFound, "namespace not registered: '" + ns + "'");
  }
  Status status = CheckRevision(*entry, expected_revision);
  if (!status.ok()) return status;
  return Commit(*entry, section, out);
}

Status SettingsStore::Mutate(const std::string& ns, const Json& ops, int expected_revision,
                             NamespaceView* out) {
  if (!ops.is_array()) {
    return Rejected(ErrorCode::kArgumentsInvalid, "ops must be an array");
  }

  // 两趟：先全量校验，再改副本。任何一条非法都不留半截状态。
  struct Operation {
    bool set = false;
    std::vector<std::string> path;
    Json value;
  };
  std::vector<Operation> parsed;
  parsed.reserve(ops.array().size());
  for (const Json& raw : ops.array()) {
    if (!raw.is_object()) {
      return Rejected(ErrorCode::kArgumentsInvalid, "each op must be an object");
    }
    Operation op;
    const std::string kind = raw.get_string("op");
    if (kind == "set") {
      op.set = true;
    } else if (kind == "unset") {
      op.set = false;
    } else {
      return Rejected(ErrorCode::kArgumentsInvalid, "unknown op: '" + kind + "'");
    }
    const Json* raw_path = raw.find("path");
    if (raw_path == nullptr) {
      return Rejected(ErrorCode::kArgumentsInvalid, "op misses 'path'");
    }
    std::string error;
    if (!ParsePath(*raw_path, &op.path, &error)) {
      return Rejected(ErrorCode::kArgumentsInvalid, error);
    }
    if (op.set) {
      const Json* raw_value = raw.find("value");
      if (raw_value == nullptr) {
        return Rejected(ErrorCode::kArgumentsInvalid, "set op misses 'value'");
      }
      op.value = *raw_value;
    }
    parsed.push_back(std::move(op));
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  const Entry* entry = FindEntry(ns);
  if (entry == nullptr) {
    return Rejected(ErrorCode::kNotFound, "namespace not registered: '" + ns + "'");
  }
  Status status = CheckRevision(*entry, expected_revision);
  if (!status.ok()) return status;

  const Layer layer = LayerFor(ns);
  Json next_user = layer.has_user ? layer.user : Json(JsonObject{});
  if (!next_user.is_object()) next_user = Json(JsonObject{});
  for (const Operation& op : parsed) {
    if (op.set) {
      SetAtPath(&next_user, op.path, 0, op.value);
    } else {
      UnsetAtPath(&next_user, op.path, 0);
    }
  }
  return Commit(*entry, std::move(next_user), out);
}

// ------------------------------------------------------------------ 落盘

Status SettingsStore::Save() const {
  std::string text;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    if (file_path_.empty()) {
      return Status::Error(ErrorCode::kIo, "settings store has no home directory");
    }
    JsonObject namespaces;
    namespaces.reserve(layers_.size());
    for (const auto& kv : layers_) {
      // 只有写过 user 的 namespace 才落盘；全新安装就是空对象。
      if (!kv.second.has_user) continue;
      JsonObject record;
      record.reserve(2);
      record.emplace_back("revision", Json(std::int64_t{kv.second.revision}));
      record.emplace_back("user", kv.second.user);
      namespaces.emplace_back(kv.first, Json(std::move(record)));
    }
    JsonObject root;
    root.reserve(2);
    root.emplace_back("version", Json(std::int64_t{1}));
    root.emplace_back("namespaces", Json(std::move(namespaces)));
    text = Json(std::move(root)).dump();
  }

  const fs::path target = FromUtf8(file_path_);
  std::error_code ec;
  const fs::path parent = target.parent_path();
  if (!parent.empty()) {
    fs::create_directories(parent, ec);
    if (ec) {
      return Status::Error(ErrorCode::kIo,
                           "cannot create settings directory: " + ec.message());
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

  // Windows 的 rename 不覆盖已存在文件：先删目标再改名。仅在必要时才删，
  // 这样常规路径上仍是单步原子替换。
  ec.clear();
  fs::rename(temporary, target, ec);
  if (ec) {
    ec.clear();
    fs::remove(target, ec);
    ec.clear();
    fs::rename(temporary, target, ec);
    if (ec) {
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot replace '" + file_path_ + "': " + ec.message());
    }
  }
  return Status();
}

Status SettingsStore::Load() {
  std::string text;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    if (file_path_.empty()) {
      return Status::Error(ErrorCode::kIo, "settings store has no home directory");
    }
    std::ifstream stream(FromUtf8(file_path_), std::ios::binary);
    if (!stream) {
      std::error_code ec;
      const bool exists = fs::exists(FromUtf8(file_path_), ec);
      if (!ec && !exists) {
        layers_.clear();  // 首次启动：没有落盘文件不是错误
        view_cache_.clear();
        return Status();
      }
      return Status::Error(ErrorCode::kIo, "cannot open '" + file_path_ + "'");
    }
    text.assign(std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>());
    if (stream.bad()) {
      return Status::Error(ErrorCode::kIo, "cannot read '" + file_path_ + "'");
    }
  }

  Json document;
  Status status = Json::Parse(text, &document);
  if (!status.ok()) return status;
  if (!document.is_object()) {
    return Status::Error(ErrorCode::kParse,
                         "settings file is not a JSON object: '" + file_path_ + "'");
  }

  std::map<std::string, Layer> parsed;
  const Json* namespaces = document.find("namespaces");
  if (namespaces != nullptr) {
    if (!namespaces->is_object()) {
      return Status::Error(ErrorCode::kParse,
                           "settings file has a non-object 'namespaces': '" + file_path_ + "'");
    }
    for (const auto& kv : namespaces->object()) {
      if (!kv.second.is_object()) {
        return Status::Error(ErrorCode::kParse,
                             "settings namespace '" + kv.first + "' is not an object");
      }
      Layer layer;
      layer.revision = static_cast<int>(kv.second.get_int64("revision", 0));
      const Json* user = kv.second.find("user");
      if (user != nullptr) {
        if (!user->is_object()) {
          return Status::Error(ErrorCode::kParse,
                               "settings namespace '" + kv.first + "' has a non-object 'user'");
        }
        layer.user = *user;
        layer.has_user = true;
      }
      parsed.emplace(kv.first, std::move(layer));
    }
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  layers_ = std::move(parsed);
  view_cache_.clear();
  return Status();
}

}  // namespace settings
}  // namespace dsh
