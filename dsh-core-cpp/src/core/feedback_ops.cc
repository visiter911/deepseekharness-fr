// SPDX-License-Identifier: Apache-2.0
// src/core/feedback_ops.cc —— 消息反馈（点赞/点踩）。
//
// 原版 `packages/message-feedback/message-feedback` 的 Remote：
//   list(agent, sessionId, messageId?) -> FeedbackView[]
//   put(agent, request)                -> FeedbackView
//   delete(agent, ref)                 -> void
// 反馈按 (sessionId, messageId) 存一条，落 `<home>/feedback.json`。
//
// 为什么单独一份文件而不是写进会话事件流：反馈不改变对话内容，
// 塞进事件流会让 `/export` 导出和轨迹页多出大量无关行。
#include <chrono>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include "dsh/core/engine.h"

namespace dsh {
namespace {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

Engine* Eng(void* user) { return static_cast<Engine*>(user); }

/// 反馈文件的路径。
std::string FeedbackFilePath(const std::string& home_dir) {
  if (home_dir.empty()) return "feedback.json";
  return home_dir + "/feedback.json";
}

}  // namespace

// args 扁平 `{sessionId, messageId?}`；回 `{items:[...]}`。
Status Engine::FeedbackList(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  JsonArray items;
  {
    std::lock_guard<std::mutex> lock(e->feedback_mu_);
    for (const auto& kv : e->feedback_) {
      const Json& row = kv.second;
      if (!session_id.empty() && row.get_string("sessionId") != session_id) continue;
      items.push_back(row);
    }
  }
  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  *value = std::move(out);
  return Status();
}

// args `{request:{sessionId, messageId, rating, reasons?, detail?}}`。
// rating 取 `like` / `dislike`（原版 `FeedbackRating`）。
Status Engine::FeedbackPut(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string session_id = args.get_string("sessionId");
  const std::string message_id = args.get_string("messageId");
  const std::string rating = args.get_string("rating");
  if (session_id.empty() || message_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "sessionId and messageId are required");
  }
  if (rating != "like" && rating != "dislike") {
    return Status::Error(ErrorCode::kArgumentsInvalid, "rating must be like or dislike");
  }
  Json row(JsonObject{});
  row["sessionId"] = Json(session_id);
  row["messageId"] = Json(message_id);
  row["rating"] = Json(rating);
  row["updatedAt"] = Json(NowMs());
  if (const Json* reasons = args.find("reasons"); reasons != nullptr) {
    row["reasons"] = *reasons;
  }
  if (const Json* detail = args.find("detail"); detail != nullptr) {
    row["detail"] = *detail;
  }
  {
    std::lock_guard<std::mutex> lock(e->feedback_mu_);
    e->feedback_[session_id + "\n" + message_id] = row;
  }
  const Status saved = e->SaveFeedback();
  if (!saved.ok()) return saved;
  Json out(JsonObject{});
  out["feedback"] = std::move(row);
  *value = std::move(out);
  return Status();
}

// args 扁平 `{sessionId, messageId}`。
Status Engine::FeedbackDelete(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  const std::string key =
      args.get_string("sessionId") + "\n" + args.get_string("messageId");
  {
    std::lock_guard<std::mutex> lock(e->feedback_mu_);
    e->feedback_.erase(key);
  }
  const Status saved = e->SaveFeedback();
  if (!saved.ok()) return saved;
  *value = Json(JsonObject{});
  return Status();
}

// 落盘：`{feedback: {"<sid>\n<mid>": {...}}}`。
Status Engine::SaveFeedback() const {
  JsonObject rows;
  {
    // 用专用 mutable 锁：SaveFeedback 是 const（被 const 上下文调用），
    // 不能让整个 mu_ 变 mutable。
    std::lock_guard<std::mutex> lock(feedback_mu_);
    for (const auto& kv : feedback_) rows.emplace_back(kv.first, kv.second);
  }
  Json doc(JsonObject{});
  doc["feedback"] = Json(std::move(rows));
  const std::string path = FeedbackFilePath(config_.home_dir);
  std::string text = doc.dump();
  text.push_back('\n');
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out) return Status::Error(ErrorCode::kIo, "cannot write " + path);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  return out ? Status() : Status::Error(ErrorCode::kIo, "write failed: " + path);
}

// 读盘：坏行/坏结构一律忽略，反馈丢了不影响主流程。
Status Engine::LoadFeedback() {
  const std::string path = FeedbackFilePath(config_.home_dir);
  std::ifstream in(path, std::ios::binary);
  if (!in) return Status();  // 还没有反馈文件不是错误
  std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  Json doc;
  if (!Json::Parse(text, &doc).ok()) return Status();
  const Json* rows = doc.find("feedback");
  if (rows == nullptr || !rows->is_object()) return Status();
  std::lock_guard<std::mutex> lock(feedback_mu_);
  for (const auto& kv : rows->object()) feedback_[kv.first] = kv.second;
  return Status();
}

}  // namespace dsh