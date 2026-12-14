// SPDX-License-Identifier: Apache-2.0
// tools/forwarded_events_probe.cc —— task-72：$events 转发白名单（emit）的线形状探针。
//
// 原版依据：@deepseek-ai/dsh-api-remotes/src/remote-events.ts:27-59 的 31 条白名单
// （29 条 emit + 2 条 waterfall），emit 帧形见 dsh-api-gateway/src/stream-protocol.ts:44-49。
//
// 这个探针只测 pluginhost 的转发通道这一层：帧形状、不合并语义、白名单闸门
// （只有真接了触发点的名字才准发）。整条链路（Engine -> socket）由同目录的
// forwarded_events_e2e.cc 覆盖。
//
// 构建与运行见 tools/build_forwarded_events_probe.ps1。
//
// 只测 pluginhost 的转发通道这一层（不启 Engine、不启 HTTP）：这一层决定了
// 「客户端收到什么形状」「什么名字永远不发」。触发点是否真的被调到，靠报告里的
// file:line 对账 + 各调用点的语法检查，不在这里伪造。
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/pluginhost/event_bus.h"

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

int g_failures = 0;
void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::mutex g_frames_mu;
std::vector<std::string> g_frames;

void Sink(const std::string& text) {
  std::lock_guard<std::mutex> lock(g_frames_mu);
  g_frames.push_back(text);
}

std::vector<std::string> TakeFrames() {
  std::lock_guard<std::mutex> lock(g_frames_mu);
  std::vector<std::string> out;
  out.swap(g_frames);
  return out;
}

/// 拆一帧 emit：要求恰好三个键 type/event/args，type 是 "emit"。
bool ParseEmit(const std::string& text, std::string* event, Json* args) {
  Json v;
  if (!Json::Parse(text, &v).ok() || !v.is_object()) return false;
  if (v.get_string("type") != "emit") return false;
  *event = v.get_string("event");
  const Json* a = v.find("args");
  if (a == nullptr || !a->is_array()) return false;
  *args = *a;
  return v.object().size() == 3;
}

}  // namespace

int main() {
  std::printf("== task-72 $events 转发白名单探针 ==\n");

  // ---- 1. 白名单闸门：只有真接了触发点的名字才准发 ----
  const char* const kEmitted[] = {
      "api-session/added",       "api-session/status",  "api-session/activity",
      "api-session/error",       "llm/adapters-updated", "llm/models-updated",
      "plugin-manager/changed",  "schedule/changed",    "settings/document-updated",
  };
  const std::size_t emitted_count = sizeof(kEmitted) / sizeof(kEmitted[0]);
  Check(dsh::pluginhost::ForwardedEmitAllowlistSize() == emitted_count,
        "白名单条数 = " + std::to_string(dsh::pluginhost::ForwardedEmitAllowlistSize()) +
            "（期望 " + std::to_string(emitted_count) + "）");
  for (const char* name : kEmitted) {
    Check(dsh::pluginhost::IsForwardedEmitAllowed(name),
          std::string("已接通在白名单里：") + name);
  }

  // 原版白名单里有、但本内核**没有真实触发点**的名字：必须一律拒绝转发，
  // 否则就是「只在白名单加名字却不 emit」—— 客户端会订阅一个永远不响的源。
  const char* const kNotEmitted[] = {
      "web/providers-changed",      "goal/activation-changed",
      "agent-preset/selected",      "commands/change",
      "api-session/removed",        "credentials/record-updated",
      "plugin-manager/install-log", "cordis/request-run",
  };
  for (const char* name : kNotEmitted) {
    Check(!dsh::pluginhost::IsForwardedEmitAllowed(name),
          std::string("无触发点者在白名单外：") + name);
  }

  // ---- 2. 无 sink 时不入队、只计丢弃（不会攒起来在以后突然喷一波旧事件）----
  const auto before_attach = dsh::pluginhost::GetForwardedEventStats();
  dsh::pluginhost::PublishForwardedEvent("schedule/changed", Json(JsonArray{}));
  const auto after_nosink = dsh::pluginhost::GetForwardedEventStats();
  Check(after_nosink.dropped > before_attach.dropped, "无客户端时丢弃并计数");
  Check(TakeFrames().empty(), "无客户端时没有任何帧");

  dsh::pluginhost::AttachForwardedEventSink(&Sink);

  // ---- 3. 逐条发：帧形 {type:"emit", event, args:[...]}，顺序保持 ----
  {
    JsonArray added;
    added.push_back(Json(JsonObject{{"sessionId", Json(std::string("session-1"))},
                                    {"updatedAt", Json(std::int64_t(1700000000000LL))},
                                    {"running", Json(false)},
                                    {"blank", Json(false)}}));
    dsh::pluginhost::PublishForwardedEvent("api-session/added", Json(std::move(added)));

    JsonArray status;
    status.push_back(Json(std::string("session-1")));
    status.push_back(Json(true));
    dsh::pluginhost::PublishForwardedEvent("api-session/status", Json(std::move(status)));

    JsonArray doc;
    doc.push_back(Json(std::string("models")));
    doc.push_back(Json(std::int64_t(7)));
    dsh::pluginhost::PublishForwardedEvent("settings/document-updated", Json(std::move(doc)));

    dsh::pluginhost::FlushForwardedEvents();
    const std::vector<std::string> frames = TakeFrames();
    Check(frames.size() == 3, "三条 emit 全部发出（实际 " + std::to_string(frames.size()) + "）");

    std::string ev;
    Json args;
    if (frames.size() == 3 && ParseEmit(frames[0], &ev, &args)) {
      Check(ev == "api-session/added", "第 1 帧 event=api-session/added");
      Check(args.is_array() && args.array().size() == 1 && args.array()[0].is_object(),
            "第 1 帧 args 是单元素数组（SessionSummary 本体）");
      Check(args.array()[0].get_string("sessionId") == "session-1", "summary.sessionId 透传");
    } else {
      Check(false, "第 1 帧可解析为 emit");
    }
    if (frames.size() == 3 && ParseEmit(frames[1], &ev, &args)) {
      Check(ev == "api-session/status", "第 2 帧 event=api-session/status");
      Check(args.array().size() == 2 && args.array()[1].is_bool() &&
                args.array()[1].as_bool(),
            "status 载荷 = (sessionId, running=true)");
    } else {
      Check(false, "第 2 帧可解析为 emit");
    }
    if (frames.size() == 3 && ParseEmit(frames[2], &ev, &args)) {
      Check(ev == "settings/document-updated", "第 3 帧 event=settings/document-updated");
      Check(args.array().size() == 2 && args.array()[0].as_string() == "models" &&
                args.array()[1].as_int64() == 7,
            "document-updated 载荷 = (ns, revision)");
    } else {
      Check(false, "第 3 帧可解析为 emit");
    }
  }

  // ---- 4. 不合并：同一事件连发两次必须产出两帧（emit 是事件流，不是状态）----
  {
    dsh::pluginhost::PublishForwardedEvent("schedule/changed", Json(JsonArray{}));
    dsh::pluginhost::PublishForwardedEvent("schedule/changed", Json(JsonArray{}));
    dsh::pluginhost::FlushForwardedEvents();
    Check(TakeFrames().size() == 2, "同事件连发两次 = 两帧（不合并）");
  }

  // ---- 5. 白名单外的名字必须一帧都不发（防「只加名字不 emit」）----
  {
    const auto before = dsh::pluginhost::GetForwardedEventStats();
    dsh::pluginhost::PublishForwardedEvent("web/providers-changed", Json(JsonArray{}));
    const auto after = dsh::pluginhost::GetForwardedEventStats();
    Check(after.dropped == before.dropped + 1, "白名单外的名字被丢弃并计数");
    dsh::pluginhost::FlushForwardedEvents();
    Check(TakeFrames().empty(), "白名单外的名字一帧都不发");
  }

  // ---- 6. 空参数事件（llm/adapters-updated、schedule/changed）args 是空数组 ----
  {
    dsh::pluginhost::PublishForwardedEvent("llm/adapters-updated", Json(JsonArray{}));
    dsh::pluginhost::FlushForwardedEvents();
    const std::vector<std::string> frames = TakeFrames();
    std::string ev;
    Json args;
    Check(frames.size() == 1 && ParseEmit(frames[0], &ev, &args) &&
              ev == "llm/adapters-updated" && args.array().empty(),
          "无载荷事件：args = []");
  }

  // ---- 7. 断流后不残留：摘 sink -> 后续投递只计数、不攒 ----
  {
    dsh::pluginhost::AttachForwardedEventSink(dsh::pluginhost::ClientEventSink{});
    dsh::pluginhost::PublishForwardedEvent("schedule/changed", Json(JsonArray{}));
    Check(TakeFrames().empty(), "摘掉 sink 后不再推帧");
    const std::int64_t pending = dsh::pluginhost::FlushForwardedEvents();
    Check(pending == 0, "摘掉 sink 后队列为空（不残留旧事件）");
  }

  const auto stats = dsh::pluginhost::GetForwardedEventStats();
  std::printf("  stats: queued=%llu pushed=%llu dropped=%llu\n",
              static_cast<unsigned long long>(stats.queued),
              static_cast<unsigned long long>(stats.pushed),
              static_cast<unsigned long long>(stats.dropped));
  std::printf("== failures: %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
