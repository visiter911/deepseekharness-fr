// SPDX-License-Identifier: Apache-2.0
// src/loop/include/dsh/loop/assistant_stream.h —— 模型 delta 流 -> 客户端 assistant-stream chunk。
//
// 为什么单独抽一层：provider 侧的块索引由模型/适配器决定（可能跳号、重号、跨块复用），
// 而客户端靠 chunk.index 判重排，必须是本地稠密递增且跨块不重置的。这层同时负责
// 累积整块文本，让 block-end 能给出完整文本供客户端对账（增量丢失时可修复）。
#pragma once

#include <cstdint>
#include <map>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {

class AssistantStream final {
 public:
  AssistantStream() = default;
  AssistantStream(const AssistantStream&) = delete;
  AssistantStream& operator=(const AssistantStream&) = delete;

  /// 开始一个块（reasoning 决定 blockType）。同一 provider 索引重复 start 只生效一次。
  void BlockStart(int index, bool reasoning);

  /// 追加增量。空增量被丢弃（不产生空帧）；未 start 过的索引会补发 block-start。
  void Delta(int index, const std::string& text, bool reasoning);

  /// 结束块并给出整块文本。full_text 为空时用累积文本兜底；重复 end 幂等。
  ///
  /// @param signature reasoning 块的 provider 原生签名（anthropic 的
  ///        thinkingSignature，原版 anthropic-messages.js:599-606 累加、
  ///        :1162-1167 回传）。空串＝没有签名，block-end 里不写该键（保持
  ///        既有帧形状逐字节不变）。非 reasoning 块忽略它。
  void BlockEnd(int index, const std::string& full_text, bool reasoning,
                const std::string& signature = std::string());

  /// 透传 usage（形状由调用方决定，本层不解释字段）。
  void Usage(const Json& usage);

  /// 发 finish。重复调用只发一次。
  ///
  /// @param reason_kind     终止原因（"stop"/"max-tokens"/"tool-calls"…；空 = 不写）
  /// @param reason_max_tokens 0.4：上限被适配器**调低**时的实际上限；>0 才写进 reason
  ///        （原版只在被调低时给 max-tokens 带 maxTokens，自身上限截断不带）。
  void Finish(const std::string& reason_kind = std::string(),
              std::int64_t reason_max_tokens = 0);

  /// 取走已生成的 chunk（调用后缓冲清空，方便按帧发送）。
  std::vector<Json> TakeChunks();

  /// 复用对象开新一轮：索引回到 0，缓冲与累积文本清空。
  void Reset();

 private:
  struct Block {
    std::int64_t wire_index = 0;  ///< 客户端可见索引
    bool reasoning = false;
    bool closed = false;
    std::string text;  ///< 已发出的增量之和，block-end 兜底用
  };

  /// 取 provider 索引对应的块；首次出现时分配新索引并补发 block-start。
  /// 已结束块的同号重入视为新一轮复用了该索引，换新号避免客户端误判为重排。
  Block& EnsureBlock(int index, bool reasoning);
  void EmitBlockStart(std::int64_t wire_index, bool reasoning);

  std::vector<Json> chunks_;
  std::map<int, Block> blocks_;
  std::int64_t next_index_ = 0;
  bool finished_ = false;
};

}  // namespace dsh
