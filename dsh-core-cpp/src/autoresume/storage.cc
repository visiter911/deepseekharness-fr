// SPDX-License-Identifier: Apache-2.0
// src/autoresume/storage.cc —— 标记/报告的 JSON 落盘（原版 storageDomain 的等价物）。
#include "dsh/autoresume/storage.h"

#include <filesystem>
#include <fstream>
#include <map>
#include <string>
#include <utility>

#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {
namespace {

namespace fs = std::filesystem;

constexpr const char kVersionKey[] = "version";
constexpr std::int64_t kVersion = 1;

std::optional<std::string> OptionalString(const Json& obj, const char* key) {
  const Json* value = obj.find(key);
  if (value == nullptr || !value->is_string() || value->as_string().empty()) return std::nullopt;
  return value->as_string();
}

Status ParseMarker(const Json& item, std::pair<std::string, RunningMarker>* out) {
  if (!item.is_object()) return Status::Error(ErrorCode::kParse, "running marker is not an object");
  const std::string session_id = item.get_string("sessionId");
  if (session_id.empty()) return Status::Error(ErrorCode::kParse, "running marker without sessionId");
  RunningMarker marker;
  marker.title = OptionalString(item, "title");
  marker.awaiting_decision = item.find("awaitingDecision") != nullptr &&
                             item.find("awaitingDecision")->as_bool(false);
  *out = {session_id, marker};
  return Status();
}

Status ParseReportItem(const Json& item, ReportItem* out) {
  if (!item.is_object()) return Status::Error(ErrorCode::kParse, "report item is not an object");
  out->session_id = item.get_string("sessionId");
  out->title = OptionalString(item, "title");
  ItemStatus row_status = ItemStatus::kFailed;
  const std::string name = item.get_string("status");
  if (name == "resumed") {
    row_status = ItemStatus::kResumed;
  } else if (name == "failed") {
    row_status = ItemStatus::kFailed;
  } else {
    return Status::Error(ErrorCode::kParse, "report item status must be resumed or failed");
  }
  out->status = row_status;
  out->error = OptionalString(item, "error");
  out->error_code = OptionalString(item, "errorCode");
  return Status();
}

}  // namespace

Storage::Storage(std::string path) : path_(std::move(path)) {}

Status Storage::Load(PersistentState* out) const {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  *out = PersistentState();
  std::error_code ec;
  if (!fs::exists(path_, ec) || ec) return Status();  // 首次启动
  std::ifstream in(path_, std::ios::binary);
  if (!in) return Status::Error(ErrorCode::kIo, "cannot read " + path_);
  std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  Json root;
  Status parsed = Json::Parse(text, &root);
  if (!parsed) return parsed;
  if (!root.is_object()) return Status::Error(ErrorCode::kParse, "auto-resume state is not an object");
  const Json* version = root.find(kVersionKey);
  if (version != nullptr && version->as_int64(kVersion) != kVersion) {
    // 版本不认识就按首次启动重来：标记丢了最坏只是少续一次，比读错安全。
    return Status();
  }
  if (const Json* global = root.find("global"); global != nullptr && global->is_object()) {
    out->settled = global->find("settled") == nullptr || global->find("settled")->as_bool(true);
  }
  if (const Json* running = root.find("running"); running != nullptr && running->is_array()) {
    for (const Json& item : running->array()) {
      std::pair<std::string, RunningMarker> entry;
      Status st = ParseMarker(item, &entry);
      if (!st) return st;
      out->markers[entry.first] = std::move(entry.second);
    }
  }
  if (const Json* runs = root.find("runs"); runs != nullptr && runs->is_array()) {
    for (const Json& run : runs->array()) {
      if (!run.is_object()) continue;
      const std::string run_id = run.get_string("runId");
      if (run_id.empty()) continue;
      RunReport report;
      report.started_at = run.find("startedAt") != nullptr ? run.find("startedAt")->as_int64(0) : 0;
      const Json* items = run.find("items");
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          ReportItem row;
          Status st = ParseReportItem(item, &row);
          if (!st) return st;
          report.items.push_back(std::move(row));
        }
      }
      out->runs[run_id] = std::move(report);
    }
  }
  return Status();
}

Status Storage::Save(const PersistentState& state) const {
  JsonObject root;
  root.emplace_back(kVersionKey, Json(kVersion));
  JsonObject global;
  global.emplace_back("settled", Json(state.settled));
  root.emplace_back("global", Json(JsonObject(std::move(global))));

  JsonArray running;
  for (const auto& kv : state.markers) {
    JsonObject item;
    item.emplace_back("sessionId", Json(kv.first));
    if (kv.second.title.has_value()) item.emplace_back("title", Json(*kv.second.title));
    if (kv.second.awaiting_decision) item.emplace_back("awaitingDecision", Json(true));
    running.push_back(Json(JsonObject(std::move(item))));
  }
  root.emplace_back("running", Json(std::move(running)));

  JsonArray runs;
  for (const auto& kv : state.runs) {
    JsonObject run;
    run.emplace_back("runId", Json(kv.first));
    run.emplace_back("startedAt", Json(kv.second.started_at));
    JsonArray items;
    for (const ReportItem& row : kv.second.items) {
      JsonObject item;
      item.emplace_back("sessionId", Json(row.session_id));
      if (row.title.has_value()) item.emplace_back("title", Json(*row.title));
      item.emplace_back("status", Json(std::string(StatusName(row.status))));
      if (row.error.has_value()) item.emplace_back("error", Json(*row.error));
      if (row.error_code.has_value()) item.emplace_back("errorCode", Json(*row.error_code));
      items.push_back(Json(JsonObject(std::move(item))));
    }
    run.emplace_back("items", Json(std::move(items)));
    runs.push_back(Json(JsonObject(std::move(run))));
  }
  root.emplace_back("runs", Json(std::move(runs)));

  const std::string tmp = path_ + ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return Status::Error(ErrorCode::kIo, "cannot write " + tmp);
    out << Json(JsonObject(std::move(root))).dump();
    if (!out) return Status::Error(ErrorCode::kIo, "cannot write " + tmp);
  }
  std::error_code ec;
  fs::rename(tmp, path_, ec);
  if (ec) return Status::Error(ErrorCode::kIo, "cannot replace " + path_);
  return Status();
}

}  // namespace autoresume
}  // namespace dsh
