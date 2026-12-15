// SPDX-License-Identifier: Apache-2.0
// src/autoresume/watch_frame.cc —— watch 流帧构造。
#include "dsh/autoresume/watch_frame.h"

#include <string>
#include <utility>

#include "dsh/core/json.h"

namespace dsh {
namespace autoresume {

Json BuildWatchFrame(const std::string& stream_id, const Json& view) {
  Json out(JsonObject{});
  out["type"] = Json(std::string("item"));
  // streamId 是分流键：缺了它客户端整帧丢弃（client.dart:1612）。
  out["streamId"] = Json(stream_id);
  Json value(JsonObject{});
  value["type"] = Json(std::string("session-auto-resume"));
  // 拷贝而不是共享引用：每条帧各自持有 view（将来若加 per-stream 差异不会互相污染）。
  value["view"] = view;
  out["value"] = std::move(value);
  return out;
}

Json BuildWatchEndFrame(const std::string& stream_id) {
  Json out(JsonObject{});
  out["type"] = Json(std::string("end"));
  out["streamId"] = Json(stream_id);
  return out;
}

}  // namespace autoresume
}  // namespace dsh
