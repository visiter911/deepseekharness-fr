// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/store.cc —— 插件目录布局、manifest 读写、源码哈希、原子落盘。
//
// 数据布局（一个插件一个目录）：
//   <plugins>/<id>/manifest.json   {id,name,version,entry,source,installedAt,bytecodeHash}
//   <plugins>/<id>/source.js       原始源码（保留，便于查看/重编）
//   <plugins>/<id>/plugin.bc       QuickJS 字节码（固化产物）
//
// 设计约束：
//   * 所有写都是「写 .tmp 再 rename」的原子替换：进程被杀时最坏丢掉本次产物，
//     不会留下半个 JSON 让下次启动解析失败；
//   * manifest 里的 bytecodeHash 是**源码**的 sha256[:16]，不是字节码的——
//     它回答的是「源码变了没有」，字节码本身由 runtime 版本决定；
//   * 坏 manifest 只跳过并回报，不让一个坏插件把整个目录读挂；
//   * 这里刻意不碰 JSValue：本文件是纯 IO 层，便于单独替换（例如以后换 ZIP 包）。
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <system_error>
#include <utility>

#include "dsh/core/bytes.h"
#include "dsh/core/json.h"
#include "dsh/pluginhost/host.h"
#include "internal.h"

namespace fs = std::filesystem;

namespace dsh::pluginhost::internal {
namespace {

bool IdCharOk(char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' || c == '@';
}

std::string PathJoin(const std::string& a, const std::string& b) {
  if (a.empty()) return b;
  const char last = a.back();
  if (last == '/' || last == '\\') return a + b;
  return a + "/" + b;
}

}  // namespace

bool IsValidPluginId(std::string_view id) {
  if (id.empty() || id.size() > 128) return false;
  if (id.front() == '.' || id.front() == '/') return false;
  for (char c : id) {
    if (!IdCharOk(c)) return false;
  }
  return true;
}

std::string PluginDir(const std::string& plugins_dir, const std::string& id) {
  return PathJoin(plugins_dir, id);
}

std::string SourceHash(std::string_view source) {
  const std::string hex = dsh::Sha256Hex(dsh::Bytes(source));
  return hex.size() >= 16 ? hex.substr(0, 16) : hex;
}

std::int64_t NowMillis() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

Status WriteFileAtomic(const std::string& path, std::string_view bytes) {
  std::error_code ec;
  const fs::path target(path);
  if (target.has_parent_path()) {
    fs::create_directories(target.parent_path(), ec);
    if (ec) {
      return Status::Error(ErrorCode::kIo, "create dir " +
                                               target.parent_path().string() + ": " +
                                               ec.message());
    }
  }
  const std::string tmp = path + ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return Status::Error(ErrorCode::kIo, "open " + tmp + " for write");
    out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    out.flush();
    if (!out) {
      out.close();
      std::remove(tmp.c_str());
      return Status::Error(ErrorCode::kIo, "write " + tmp);
    }
  }
  fs::rename(tmp, target, ec);
  if (ec) {
    std::remove(tmp.c_str());
    return Status::Error(ErrorCode::kIo,
                         "rename " + tmp + " -> " + path + ": " + ec.message());
  }
  return Status();
}

Status ReadFile(const std::string& path, std::string* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  }
  std::ifstream in(path, std::ios::binary);
  if (!in) return Status::Error(ErrorCode::kIo, "open " + path);
  std::string data((std::istreambuf_iterator<char>(in)),
                   std::istreambuf_iterator<char>());
  if (in.bad()) return Status::Error(ErrorCode::kIo, "read " + path);
  *out = std::move(data);
  return Status();
}

bool FileExists(const std::string& path) {
  std::error_code ec;
  return fs::is_regular_file(fs::path(path), ec) && !ec;
}

Status ReadManifestFile(const std::string& dir, Manifest* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  }
  std::string text;
  const Status rd = ReadFile(PathJoin(dir, "manifest.json"), &text);
  if (!rd.ok()) return rd;
  dsh::Json json;
  const Status parsed = dsh::Json::Parse(text, &json);
  if (!parsed.ok()) {
    return Status::Error(ErrorCode::kParse,
                         "manifest.json is not valid JSON: " + parsed.message());
  }
  if (!json.is_object()) {
    return Status::Error(ErrorCode::kParse, "manifest.json is not a JSON object");
  }
  Manifest m;
  m.id = json.get_string("id");
  m.name = json.get_string("name");
  m.version = json.get_string("version");
  m.entry = json.get_string("entry");
  if (m.entry.empty()) m.entry = "index.js";
  m.source = json.get_string("source");
  // dsh.client 元信息（可为空）：只做诊断，缺字段不是错误。
  m.platform = json.get_string("platform");
  m.inject = json.get_string("inject");
  m.installed_at = json.get_int64("installedAt", 0);
  m.bytecode_hash = json.get_string("bytecodeHash");
  if (m.id.empty()) {
    // 目录名兜底：老版本 manifest 可能没写 id。
    std::error_code ec;
    m.id = fs::path(dir).filename().string();
    if (m.id.empty() || ec) m.id.clear();
  }
  *out = std::move(m);
  return Status();
}

Status WriteManifestFile(const std::string& dir, const Manifest& manifest) {
  dsh::Json json(dsh::JsonObject{});
  json["id"] = dsh::Json(manifest.id);
  json["name"] = dsh::Json(manifest.name);
  json["version"] = dsh::Json(manifest.version);
  json["entry"] = dsh::Json(manifest.entry.empty() ? std::string("index.js")
                                                   : manifest.entry);
  json["source"] = dsh::Json(manifest.source);
  // 原版客户端插件的诊断字段：空串照写，读回时同样是空串。
  json["platform"] = dsh::Json(manifest.platform);
  json["inject"] = dsh::Json(manifest.inject);
  json["installedAt"] = dsh::Json(manifest.installed_at);
  json["bytecodeHash"] = dsh::Json(manifest.bytecode_hash);
  return WriteFileAtomic(PathJoin(dir, "manifest.json"), json.dump() + "\n");
}

Status ListManifestDirs(const std::string& plugins_dir, std::vector<Manifest>* out,
                        const std::function<void(const std::string&)>& log) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  }
  out->clear();
  std::error_code ec;
  const fs::path root(plugins_dir);
  if (!fs::is_directory(root, ec)) return Status();  // 目录不存在 == 没有插件
  fs::directory_iterator it(root, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo,
                         "read " + plugins_dir + ": " + ec.message());
  }
  std::vector<Manifest> found;
  for (const fs::directory_entry& entry : it) {
    std::error_code ec2;
    if (!entry.is_directory(ec2)) continue;
    Manifest m;
    const Status st = ReadManifestFile(entry.path().string(), &m);
    if (!st.ok()) {
      if (log) log("skip plugin dir " + entry.path().string() + ": " + st.message());
      continue;
    }
    found.push_back(std::move(m));
  }
  std::sort(found.begin(), found.end(),
            [](const Manifest& a, const Manifest& b) { return a.id < b.id; });
  *out = std::move(found);
  return Status();
}

}  // namespace dsh::pluginhost::internal
