// SPDX-License-Identifier: Apache-2.0
#include "dsh/loop/assistant_stream.h"

namespace dsh {

void AssistantStream::EmitBlockStart(std::int64_t wire_index, bool reasoning) {
  JsonObject o;
  o.emplace_back("type", Json(std::string("block-start")));
  o.emplace_back("index", Json(wire_index));
  o.emplace_back("blockType", Json(std::string(reasoning ? "reasoning" : "text")));
  chunks_.push_back(Json(std::move(o)));
}

AssistantStream::Block& AssistantStream::EnsureBlock(int index, bool reasoning) {
  auto it = blocks_.find(index);
  if (it != blocks_.end()) {
    if (!it->second.closed) return it->second;
    // 上一块已收尾却又来同号：provider 跨块复用了索引，换新号保证稠密递增。
    blocks_.erase(it);
  }
  auto pos = blocks_.try_emplace(index);
  Block& block = pos.first->second;
  block.wire_index = next_index_++;
  block.reasoning = reasoning;
  EmitBlockStart(block.wire_index, reasoning);
  return block;
}

void AssistantStream::BlockStart(int index, bool reasoning) {
  // 重复 start 不再补发，避免同一块出现两条 block-start。
  EnsureBlock(index, reasoning);
}

void AssistantStream::Delta(int index, const std::string& text, bool reasoning) {
  if (text.empty()) return;  // 空增量发出去只会制造噪声帧
  Block& block = EnsureBlock(index, reasoning);
  block.text += text;
  // 块内类型统一以开块时为准，同一 index 不能混出两种 delta。
  JsonObject o;
  o.emplace_back("type", Json(std::string(block.reasoning ? "reasoning-delta" : "text-delta")));
  o.emplace_back("index", Json(block.wire_index));
  o.emplace_back("text", Json(text));
  chunks_.push_back(Json(std::move(o)));
}

void AssistantStream::BlockEnd(int index, const std::string& full_text, bool reasoning,
                               const std::string& signature) {
  auto it = blocks_.find(index);
  if (it != blocks_.end() && it->second.closed) return;  // 重复 end 幂等
  Block& block = EnsureBlock(index, reasoning);
  block.closed = true;

  JsonObject body;
  body.emplace_back("type", Json(std::string(block.reasoning ? "reasoning" : "text")));
  // 调用方给的全文权威；缺省时用累积增量兜底，保证 block-end 不比 delta 少。
  body.emplace_back("text", Json(full_text.empty() ? block.text : full_text));
  // 签名只在**有值且是 reasoning 块**时出现：没有签名的 provider（openai /
  // thinking 关掉的 anthropic）帧形状与改动前逐字节相同。
  if (block.reasoning && !signature.empty()) {
    body.emplace_back("signature", Json(signature));
  }

  JsonObject o;
  o.emplace_back("type", Json(std::string("block-end")));
  o.emplace_back("index", Json(block.wire_index));
  o.emplace_back("block", Json(std::move(body)));
  chunks_.push_back(Json(std::move(o)));
}

void AssistantStream::Usage(const Json& usage) {
  if (usage.is_null()) return;  // 没有 usage 时按契约什么都不发
  JsonObject o;
  o.emplace_back("type", Json(std::string("usage")));
  o.emplace_back("usage", usage);
  chunks_.push_back(Json(std::move(o)));
}

void AssistantStream::Finish(const std::string& reason_kind, std::int64_t reason_max_tokens) {
  if (finished_) return;
  finished_ = true;
  JsonObject o;
  o.emplace_back("type", Json(std::string("finish")));
  // 0.4：带终止原因与（仅在调低时）实际上限 —— 客户端 `max-tokens` 判定与
  // request-finish 的截断重发都读这两个字段。空 kind = 老行为（只发 type）。
  if (!reason_kind.empty()) {
    JsonObject reason;
    reason.emplace_back("kind", Json(reason_kind));
    if (reason_max_tokens > 0) reason.emplace_back("maxTokens", Json(reason_max_tokens));
    o.emplace_back("reason", Json(std::move(reason)));
  }
  chunks_.push_back(Json(std::move(o)));
}

std::vector<Json> AssistantStream::TakeChunks() {
  std::vector<Json> out;
  out.swap(chunks_);  // swap 而非 move，保证取走后对象仍可继续累积
  return out;
}

void AssistantStream::Reset() {
  chunks_.clear();
  blocks_.clear();
  next_index_ = 0;
  finished_ = false;
}

}  // namespace dsh
