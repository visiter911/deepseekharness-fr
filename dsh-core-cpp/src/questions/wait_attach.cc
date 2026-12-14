// SPDX-License-Identifier: Apache-2.0
// src/questions/wait_attach.cc —— userQuestions/attachWait 的挂接表实现。
//
// 协议与全部原版 file:line 见 wait_attach.h 顶部注释；这里只补实现细节。
//
// ---- 帧形状（**逐字**照原版 api-gateway，不许自创信封）----
//   item: {"type":"item","streamId":<id>,"value":{"remainingMs":<number>}}
//         src/@deepseek-ai/dsh-api-gateway/src/stream-protocol.ts:254-257
//   end : {"type":"end","streamId":<id>}
//         src/@deepseek-ai/dsh-api-gateway/src/stream-server.ts:297-298
//
// 注意 value 里**没有** type 字段：原版 attachWait 的 AsyncIterable 直接 yield
// {remainingMs}（user-questions/src/index.ts:221），客户端按 streamId 分流
// （dsh-flutter/lib/dsh/client.dart:610-619）。加任何包装都会让客户端取不到 remainingMs。
#include "dsh/questions/wait_attach.h"

#include <chrono>
#include <utility>

#include "dsh/core/json.h"

namespace dsh {
namespace questions {
namespace {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

/// item 帧。remainingMs 必须是 JSON number（描述符里是 {"type":"number"}）。
std::string ItemFrame(const std::string& stream_id, std::int64_t remaining_ms) {
  JsonObject value;
  value.emplace_back("remainingMs", Json(remaining_ms));
  JsonObject frame;
  frame.emplace_back("type", Json(std::string("item")));
  frame.emplace_back("streamId", Json(stream_id));
  frame.emplace_back("value", Json(std::move(value)));
  return Json(std::move(frame)).dump();
}

/// end 帧。
std::string EndFrame(const std::string& stream_id) {
  JsonObject frame;
  frame.emplace_back("type", Json(std::string("end")));
  frame.emplace_back("streamId", Json(stream_id));
  return Json(std::move(frame)).dump();
}

}  // namespace

WaitAttachHub& WaitAttachHub::Instance() {
  // 函数内静态：C++11 起线程安全（magic static），不需要额外锁。
  static WaitAttachHub hub;
  return hub;
}

std::string WaitAttachHub::KeyOf(const std::string& agent_id, const std::string& call_id) {
  // agentId 是 session-<uuid>、callId 是 call_<uuid>，都不会含 '\n'；
  // 仍然用 '\n' 分隔而不是拼接，避免两个不同 (a,b) 拼出同一个键。
  return agent_id + "\n" + call_id;
}

std::string WaitAttachHub::AttachmentKey(const std::string& connection_key,
                                         const std::string& stream_id) {
  return connection_key + "\n" + stream_id;
}

std::uint64_t WaitAttachHub::Register(const std::string& agent_id,
                                      const std::string& call_id,
                                      std::int64_t deadline_ms) {
  std::lock_guard<std::mutex> lock(mutex_);
  const std::string key = KeyOf(agent_id, call_id);
  Wait wait;
  wait.agent_id = agent_id;
  wait.call_id = call_id;
  wait.deadline_ms = deadline_ms;
  // 同一个 (agentId, callId) 重复登记：原版是 this.waits.get(agent)?.get(callId)，
  // 一个 callId 只有一条 wait（重复会让 attachWait 挂到哪一条变得不确定），
  // 所以这里覆盖旧登记 —— 旧登记若还挂着流，先各自补 end 再丢弃。
  auto old = by_key_.find(key);
  if (old != by_key_.end()) {
    auto it = waits_.find(old->second);
    if (it != waits_.end()) {
      for (const auto& kv : it->second.attachments) {
        if (kv.second.send_text) kv.second.send_text(EndFrame(kv.second.stream_id));
      }
      waits_.erase(it);
    }
    by_key_.erase(old);
  }
  const std::uint64_t id = next_id_++;
  by_key_.emplace(key, id);
  waits_.emplace(id, std::move(wait));
  return id;
}

void WaitAttachHub::Unregister(std::uint64_t id) {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = waits_.find(id);
  if (it == waits_.end()) return;  // 幂等
  // 结算即结束：每个挂着的流补一帧 end（原版 stream-server.ts:297-298
  // 「生成器返回 -> send end」），然后把挂接摘掉。
  for (const auto& kv : it->second.attachments) {
    if (kv.second.send_text) kv.second.send_text(EndFrame(kv.second.stream_id));
  }
  by_key_.erase(KeyOf(it->second.agent_id, it->second.call_id));
  waits_.erase(it);
}

Status WaitAttachHub::Open(const std::string& connection_key, const std::string& stream_id,
                           const std::string& agent_id, const std::string& call_id,
                           std::function<void(const std::string&)> send_text,
                           bool* attached_out) {
  if (attached_out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "attached_out is null");
  }
  *attached_out = false;
  if (agent_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "attachWait requires agentId");
  }
  if (call_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "attachWait requires callId");
  }
  if (!send_text) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "attachWait requires a stream sink");
  }

  std::lock_guard<std::mutex> lock(mutex_);
  auto key_it = by_key_.find(KeyOf(agent_id, call_id));
  const std::int64_t now = NowMs();
  if (key_it == by_key_.end()) {
    // 调用方补 end（原版：生成器立刻返回 -> gateway 发 end）。
    // 原版 index.ts:223-224：没有登记中的等待时生成器直接返回 —— 一个帧都不发。
    // 这里同样什么都不发；Engine 侧的 open 会因此进入「流已开完」的收尾路径。
    return Status();
  }
  auto wait_it = waits_.find(key_it->second);
  if (wait_it == waits_.end()) return Status();
  Wait& wait = wait_it->second;
  if (now >= wait.deadline_ms) {
    // 原版 timed-wait.ts:47-50：已过 deadline 且没有 claim -> close(timeout) 后返回，不发帧。
    return Status();
  }
  // 首帧：Host 现算的剩余毫秒（timed-wait.ts:64）。
  send_text(ItemFrame(stream_id, wait.deadline_ms - now));
  Attachment attachment;
  attachment.connection_key = connection_key;
  attachment.stream_id = stream_id;
  attachment.send_text = std::move(send_text);
  wait.attachments[AttachmentKey(connection_key, stream_id)] = std::move(attachment);
  *attached_out = true;
  return Status();
}

void WaitAttachHub::Close(const std::string& connection_key, const std::string& stream_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  const std::string akey = AttachmentKey(connection_key, stream_id);
  for (auto& kv : waits_) {
    // 关闭流只释放 claim，不结算提问（timed-wait.ts:52-58 的 release + schedule）。
    if (kv.second.attachments.erase(akey) != 0) return;
  }
}

void WaitAttachHub::DropConnection(const std::string& connection_key) {
  std::lock_guard<std::mutex> lock(mutex_);
  for (auto& kv : waits_) {
    for (auto it = kv.second.attachments.begin(); it != kv.second.attachments.end();) {
      if (it->second.connection_key == connection_key) it = kv.second.attachments.erase(it);
      else ++it;
    }
  }
}

void WaitAttachHub::DropAll() {
  std::lock_guard<std::mutex> lock(mutex_);
  waits_.clear();
  by_key_.clear();
}

std::size_t WaitAttachHub::PendingWaitCount() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return waits_.size();
}

std::size_t WaitAttachHub::AttachedStreamCount() const {
  std::lock_guard<std::mutex> lock(mutex_);
  std::size_t total = 0;
  for (const auto& kv : waits_) total += kv.second.attachments.size();
  return total;
}

}  // namespace questions
}  // namespace dsh
