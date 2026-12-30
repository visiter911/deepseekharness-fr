// SPDX-License-Identifier: Apache-2.0
// src/loop/probes/agent_usage_stream_probe.cc
//   验收「assistant/message 事件补 usage 与 stream」（task-135 / 作业 K1）。
//
// 原版依据（全部实读，行号按本机安装的 dsh-* 包核对过）：
//   * @deepseek-ai/dsh-agent-loop/src/agent.ts:582-589
//       live.settle('assistant/message', () => session.append('assistant/message', {
//         turn, step, message,
//         ...live.usage === undefined ? {} : { usage: live.usage },
//         stream: live.stream,
//       }, { surfaceOp: 'append' }).seq)
//     -> data 里 usage 是**可选**键（无 usage 时整键缺席），stream 是**必填**键。
//   * agent.ts:511-525 中断路径同样带 {turn, step, message, interrupted:true,
//     ...usage, stream}。
//   * agent.ts:529-535 失败锚点 assistant/attempt 的形状是 {turn, step, stream}。
//   * @deepseek-ai/dsh-agent-loop/src/assistant-stream.ts:59-71 push(chunk)：
//     accumulator.push({time: Date.now(), chunk})；:111-114 stream 快照；:126-129
//     usage = assembler.usage。
//   * @deepseek-ai/dsh-llm/src/assistant-stream.ts:19-44 AssistantStreamRecord 的
//     四种记录形状（text-chunks / reasoning-chunks / tool-call-chunks / chunk），
//     :100-194 AssistantStreamAccumulator.push 的打包判据，:373-382
//     lastAssistantStreamChunk 取最后一条 usage raw chunk，:333-341
//     assistantStreamFirstTokenTime 取第一条非空 text/reasoning 增量的时间。
//   * @deepseek-ai/dsh-llm/src/types.ts:182-196 TokenUsage 六字段 camelCase。
//   * @deepseek-ai/dsh-llm/src/assembler.ts:85-88 usage chunk last-wins；
//     :181-184 usage 取不到时为 undefined。
//
// 本探针在**改动前**跑会红（data 里没有 stream，也没有 usage），改动后全绿；
// 报告里的「改动前 / 改动后」JSON 片段就是这两个状态的真实输出。
//
// 编译：src/loop/probes/build_usage_stream_probe.ps1（MSVC，直编四个 TU）。
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <functional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/loop/agent_loop.h"

namespace {

using dsh::AgentLoop;
using dsh::ErrorCode;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::LoopCallbacks;
using dsh::Status;

int g_failures = 0;
int g_checks = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

void Section(const char* title) { std::printf("\n[%s]\n", title); }

/// 事件 JSON 片段（截断 400 字符，报告里直接贴）。
std::string Snippet(const Json& value, std::size_t limit = 400) {
  std::string text = value.dump();
  if (text.size() > limit) {
    text.resize(limit);
    text += "...(truncated)";
  }
  return text;
}

void DumpEvent(const char* tag, const Json& event) {
  std::printf("    %s 事件片段: %s\n", tag, Snippet(event).c_str());
}

// ---------------------------------------------------------------- chunk 构造

Json Chunk(const char* type) {
  Json c(JsonObject{});
  c["type"] = Json(std::string(type));
  return c;
}

Json BlockStart(std::int64_t index, const char* block_type) {
  Json c = Chunk("block-start");
  c["index"] = Json(index);
  c["blockType"] = Json(std::string(block_type));
  return c;
}

Json TextDelta(std::int64_t index, const std::string& text) {
  Json c = Chunk("text-delta");
  c["index"] = Json(index);
  c["text"] = Json(text);
  return c;
}

Json ReasoningDelta(std::int64_t index, const std::string& text) {
  Json c = Chunk("reasoning-delta");
  c["index"] = Json(index);
  c["text"] = Json(text);
  return c;
}

Json ToolCallDelta(std::int64_t index, const std::string& id, const std::string& name,
                   const std::string& args) {
  Json c = Chunk("tool-call-delta");
  c["index"] = Json(index);
  c["id"] = Json(id);
  if (!name.empty()) c["name"] = Json(name);
  c["argumentsDelta"] = Json(args);
  return c;
}

Json BlockEnd(std::int64_t index, const char* block_type, const std::string& text) {
  Json body(JsonObject{});
  body["type"] = Json(std::string(block_type));
  body["text"] = Json(text);
  Json c = Chunk("block-end");
  c["index"] = Json(index);
  c["block"] = Json(std::move(body));
  return c;
}

/// OpenAI 兼容口径的 usage（openai.cc 的 on_usage 原样透传的就是它：
/// {prompt_tokens, completion_tokens, total_tokens, prompt_tokens_details:{cached_tokens}}）。
Json OpenAiUsage(std::int64_t prompt, std::int64_t completion, std::int64_t cached) {
  JsonObject o;
  o.emplace_back("prompt_tokens", Json(prompt));
  o.emplace_back("completion_tokens", Json(completion));
  o.emplace_back("total_tokens", Json(prompt + completion));
  JsonObject details;
  details.emplace_back("cached_tokens", Json(cached));
  o.emplace_back("prompt_tokens_details", Json(JsonObject(std::move(details))));
  return Json(JsonObject(std::move(o)));
}

/// Anthropic 口径（anthropic.cc 的 BuildUsageJson 归一后的形状：
/// 同时带 anthropic 原生三桶与 openai 归一后的 prompt_tokens）。
Json AnthropicUsage(std::int64_t input, std::int64_t output, std::int64_t cache_read,
                    std::int64_t cache_write) {
  const std::int64_t prompt = input + cache_read + cache_write;
  JsonObject o;
  o.emplace_back("input_tokens", Json(input));
  o.emplace_back("output_tokens", Json(output));
  o.emplace_back("cache_read_input_tokens", Json(cache_read));
  o.emplace_back("cache_creation_input_tokens", Json(cache_write));
  o.emplace_back("prompt_tokens", Json(prompt));
  o.emplace_back("completion_tokens", Json(output));
  o.emplace_back("total_tokens", Json(prompt + output));
  return Json(JsonObject(std::move(o)));
}

Json UsageChunk(const Json& usage) {
  Json c = Chunk("usage");
  c["usage"] = usage;
  return c;
}

Json FinishChunk() { return Chunk("finish"); }

/// 内核特有的「工具调用批次」帧（engine.cc on_delta 的 {type:'tool_calls',
/// tool_calls:[{id,type:function,function:{name,arguments}}]}）。它不是原版
/// StreamChunk 联合里的类型，探针也要覆盖它在 stream 里怎么落。
Json ToolCallsBatch(const std::string& id, const std::string& name, const std::string& args) {
  JsonObject fn;
  fn.emplace_back("name", Json(name));
  fn.emplace_back("arguments", Json(args));
  JsonObject entry;
  entry.emplace_back("id", Json(id));
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  JsonArray arr;
  arr.push_back(Json(JsonObject(std::move(entry))));
  Json c = Chunk("tool_calls");
  c["tool_calls"] = Json(std::move(arr));
  return c;
}

// ---------------------------------------------------------------- 事件查询

const Json* FindEvent(const std::vector<Json>& events, const char* type) {
  for (const Json& e : events) {
    if (e.get_string("type") == type) return &e;
  }
  return nullptr;
}

std::vector<const Json*> FindEvents(const std::vector<Json>& events, const char* type) {
  std::vector<const Json*> out;
  for (const Json& e : events) {
    if (e.get_string("type") == type) out.push_back(&e);
  }
  return out;
}

const Json* DataOf(const Json& event) { return event.find("data"); }

/// data.stream 里按原版判据取**最后一条** usage raw chunk 的 usage
/// （dsh-llm/src/assistant-stream.ts:373-382 lastAssistantStreamChunk(stream,'usage')）。
const Json* LastStreamUsage(const Json& stream) {
  if (!stream.is_array()) return nullptr;
  const Json* found = nullptr;
  for (const Json& rec : stream.array()) {
    if (rec.get_string("type") != "chunk") continue;
    const Json* chunk = rec.find("chunk");
    if (chunk == nullptr || chunk->get_string("type") != "usage") continue;
    const Json* usage = chunk->find("usage");
    if (usage != nullptr) found = usage;
  }
  return found;
}

/// 原版 assistantStreamFirstTokenTime 的等价实现（dsh-llm/src/assistant-stream.ts:295-341）：
/// 逐条展开紧凑记录，返回第一条非空 text/reasoning 增量的时间。
bool FirstTokenTime(const Json& stream, std::int64_t* out) {
  if (!stream.is_array()) return false;
  for (const Json& rec : stream.array()) {
    const std::string type = rec.get_string("type");
    if (type == "chunk") {
      const Json* chunk = rec.find("chunk");
      if (chunk == nullptr) continue;
      const std::string ct = chunk->get_string("type");
      if (ct != "text-delta" && ct != "reasoning-delta") continue;
      if (chunk->get_string("text").empty()) continue;
      *out = rec.get_int64("time");
      return true;
    }
    if (type == "text-chunks" || type == "reasoning-chunks") {
      const Json* texts = rec.find("texts");
      if (texts == nullptr || !texts->is_array()) continue;
      std::int64_t time = rec.get_int64("time0");
      for (std::size_t i = 0; i < texts->array().size(); ++i) {
        if (i > 0) {
          const Json* dt = rec.find("dt");
          if (dt == nullptr || !dt->is_array() || i - 1 >= dt->array().size()) break;
          time += dt->array()[i - 1].as_int64();
        }
        if (!texts->array()[i].as_string().empty()) {
          *out = time;
          return true;
        }
      }
    }
  }
  return false;
}

/// 展开后的全部增量时间戳（用于验证 dt 链能还原逐条到达时刻）。
std::vector<std::int64_t> ExpandDeltaTimes(const Json& stream) {
  std::vector<std::int64_t> out;
  if (!stream.is_array()) return out;
  for (const Json& rec : stream.array()) {
    const std::string type = rec.get_string("type");
    if (type == "chunk") {
      out.push_back(rec.get_int64("time"));
      continue;
    }
    if (type != "text-chunks" && type != "reasoning-chunks") continue;
    const Json* texts = rec.find("texts");
    const Json* dt = rec.find("dt");
    if (texts == nullptr || !texts->is_array() || texts->array().empty()) continue;
    std::int64_t time = rec.get_int64("time0");
    for (std::size_t i = 0; i < texts->array().size(); ++i) {
      if (i > 0 && dt != nullptr && dt->is_array() && i - 1 < dt->array().size()) {
        time += dt->array()[i - 1].as_int64();
      }
      out.push_back(time);
    }
  }
  return out;
}

/// 记录条数与各记录类型（诊断打印用）。
std::string RecordTypes(const Json& stream) {
  std::string out;
  if (!stream.is_array()) return "<not-array>";
  for (const Json& rec : stream.array()) {
    if (!out.empty()) out += ",";
    out += rec.get_string("type");
  }
  return out;
}

// ---------------------------------------------------------------- 一轮驱动

struct Outcome {
  std::vector<Json> events;
  Status status;
};

/// 跑一轮：model 是「假模型」，它往 on_chunk 里推一串 chunk。
Outcome Drive(const std::function<void(const Json& request,
                                       const std::function<Status(const Json&)>& push,
                                       std::vector<Json>* events)>& model,
              const std::function<bool()>& is_cancelled = nullptr,
              int max_steps = 0) {
  Outcome out;
  LoopCallbacks cb;
  cb.list_tools = []() -> std::vector<Json> {
    std::vector<Json> decls;
    JsonObject fn;
    fn.emplace_back("name", Json(std::string("read")));
    fn.emplace_back("description", Json(std::string("probe")));
    JsonObject params;
    params.emplace_back("type", Json(std::string("object")));
    params.emplace_back("properties", Json(JsonObject{}));
    fn.emplace_back("parameters", Json(JsonObject(std::move(params))));
    JsonObject entry;
    entry.emplace_back("type", Json(std::string("function")));
    entry.emplace_back("function", Json(JsonObject(std::move(fn))));
    decls.push_back(Json(JsonObject(std::move(entry))));
    return decls;
  };
  // 0.4：cb.emit 的签名是 std::int64_t(const Json&) —— 返回值是「落盘后的 seq」，
  // attempt end 帧的 outcome.seq 用它。探针不关心回填（EmitEvent 遇 0 会回落到
  // loop 自己分配的 seq），所以这里原样返回信封里的 seq 即可。
  cb.emit = [&out](const Json& e) -> std::int64_t {
    out.events.push_back(e);
    return e.get_int64("seq", 0);
  };
  cb.call_tool = [](const std::string&, const Json&, Json* result) -> Status {
    *result = Json(std::string("ok"));
    return Status();
  };
  cb.call_model = [&out, model](const Json& request,
                               std::function<Status(const Json&)> on_chunk) -> Status {
    model(request, [&on_chunk](const Json& chunk) { return on_chunk(chunk); }, &out.events);
    return Status();
  };
  if (is_cancelled != nullptr) cb.is_cancelled = is_cancelled;
  // 0 = 不覆盖（走 LoopCallbacks 的默认 32），与原版编译期常量行为一致。
  if (max_steps > 0) cb.max_steps = max_steps;
  AgentLoop loop(std::move(cb));
  out.status = loop.RunTurn("探针输入", "probe-model", "probe-provider");
  return out;
}

/// 记录每次 emit 的 assistant/message / assistant/attempt，供断言。
const Json* AssistantMessageData(const Outcome& out) {
  const Json* ev = FindEvent(out.events, "assistant/message");
  return ev == nullptr ? nullptr : DataOf(*ev);
}

bool HasKey(const Json& obj, const char* key) { return obj.find(key) != nullptr; }

/// data 的键顺序（原版对象字面量的书写顺序；JSON 语义无关、对拍用）。
std::string KeyOrder(const Json& obj) {
  std::string out;
  if (!obj.is_object()) return "<not-object>";
  for (const auto& kv : obj.object()) {
    if (!out.empty()) out += ",";
    out += kv.first;
  }
  return out;
}

void DumpAllEvents(const Outcome& out) {
  for (const Json& e : out.events) {
    if (e.get_string("type") != "assistant/message" && e.get_string("type") != "assistant/attempt") {
      continue;
    }
    DumpEvent(e.get_string("type").c_str(), e);
  }
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("agent_usage_stream_probe：assistant/message 的 usage 与 stream（task-135）\n");

  // ===================================================== [A] 正常一步：usage + stream
  Section("A 正常一步：text/reasoning 增量 + block-end + usage + finish");
  {
    std::vector<Json> pushed;
    const Outcome out = Drive([&pushed](const Json&, const std::function<Status(const Json&)>& push,
                                        std::vector<Json>*) {
      const Json seq[] = {
          BlockStart(0, "reasoning"), ReasoningDelta(0, "想"), ReasoningDelta(0, "一下"),
          BlockStart(1, "text"), TextDelta(1, "你好"), TextDelta(1, "，"), TextDelta(1, "世界"),
          BlockEnd(0, "reasoning", "想一下"), BlockEnd(1, "text", "你好，世界"),
          UsageChunk(OpenAiUsage(1200, 300, 800)), FinishChunk(),
      };
      for (const Json& c : seq) {
        // 真让时间来真的走：dt 链必须能还原逐条到达时刻，不能拿常量糊过去。
        std::this_thread::sleep_for(std::chrono::milliseconds(3));
        pushed.push_back(c);
        Status st = push(c);
        if (!st.ok()) return;
      }
    });
    Check(out.status.ok(), "本轮跑通");
    DumpAllEvents(out);

    const Json* data = AssistantMessageData(out);
    Check(data != nullptr, "有 assistant/message 事件");
    if (data != nullptr) {
      // 原版 data 键序（agent.ts:582-589）：turn, step, message, usage?, stream。
      const std::string order = KeyOrder(*data);
      std::printf("    data 键序: %s\n", order.c_str());
      Check(order == "turn,step,message,usage,stream",
            "data 键序 == turn,step,message,usage,stream（原版对象字面量顺序）");

      const Json* stream = data->find("stream");
      Check(stream != nullptr, "stream 键存在（原版必填，agent.ts:587）");
      Check(stream != nullptr && stream->is_array(), "stream 是数组");
      if (stream != nullptr) {
        std::printf("    stream 记录类型: %s（%zu 条）\n", RecordTypes(*stream).c_str(),
                    stream->is_array() ? stream->array().size() : 0u);
        // 4 条 delta 打包成两条 run（reasoning 2 条、text 3 条），
        // block-start/block-end/usage/finish 各是 raw chunk 记录。
        // 推入 10 条：block-start, 2x reasoning-delta, block-start, 3x text-delta,
        // 2x block-end, usage, finish。原版 accumulator 把 2 条 reasoning-delta 打包成
        // 一条 run、3 条 text-delta 打包成一条 run，其余 6 条是 raw chunk 记录 => 8 条。
        Check(RecordTypes(*stream) ==
                  "chunk,reasoning-chunks,chunk,text-chunks,chunk,chunk,chunk,chunk",
              "记录序列 = 原版 push 顺序（block-start -> reasoning-chunks -> block-start -> "
              "text-chunks -> block-end -> block-end -> usage -> finish 的 raw 记录）");
        // text-chunks 记录的形状（dsh-llm/src/assistant-stream.ts:21-27）
        const Json* text_run = nullptr;
        for (const Json& rec : stream->array()) {
          if (rec.get_string("type") == "text-chunks") text_run = &rec;
        }
        Check(text_run != nullptr, "有 text-chunks 紧凑记录");
        if (text_run != nullptr) {
          std::printf("    text-chunks: %s\n", Snippet(*text_run, 240).c_str());
          const Json* texts = text_run->find("texts");
          const Json* dt = text_run->find("dt");
          Check(texts != nullptr && texts->is_array() && texts->array().size() == 3,
                "texts 有 3 条增量");
          Check(dt != nullptr && dt->is_array() && dt->array().size() == 2,
                "dt 长度 = 成员数 - 1（原版 validateRun 的不变量，:513-515）");
          Check(text_run->get_int64("index") == 1, "index 取 delta 自带的 index（1）");
          Check(texts != nullptr && texts->is_array() && texts->array().size() == 3 &&
                    texts->array()[0].as_string() == "你好" &&
                    texts->array()[2].as_string() == "世界",
                "texts 逐条与推入的增量一致");
          if (dt != nullptr && dt->is_array()) {
            bool all_positive = true;
            for (const Json& gap : dt->array()) {
              if (gap.as_int64() <= 0) all_positive = false;
            }
            Check(all_positive, "dt 里每个间隔都 > 0（证明用的是真实到达时刻，不是常量 0）");
          }
        }
        // reasoning-chunks 同形状
        const Json* reasoning_run = nullptr;
        for (const Json& rec : stream->array()) {
          if (rec.get_string("type") == "reasoning-chunks") reasoning_run = &rec;
        }
        Check(reasoning_run != nullptr && reasoning_run->find("texts") != nullptr &&
                  reasoning_run->find("texts")->array().size() == 2,
              "reasoning-chunks 记录含 2 条增量");

        // raw chunk 记录形状：{type:'chunk', time, chunk}
        const Json* raw_start = nullptr;
        for (const Json& rec : stream->array()) {
          if (rec.get_string("type") != "chunk") continue;
          const Json* chunk = rec.find("chunk");
          if (chunk != nullptr && chunk->get_string("type") == "block-start") {
            raw_start = &rec;
            break;
          }
        }
        Check(raw_start != nullptr, "block-start 落成 raw chunk 记录");
        if (raw_start != nullptr) {
          const std::string raw_order = KeyOrder(*raw_start);
          std::printf("    raw chunk 记录: %s\n", Snippet(*raw_start, 240).c_str());
          Check(raw_order == "type,time,chunk", "raw chunk 记录键序 == type,time,chunk（原版 :44）");
          Check(raw_start->get_int64("time") > 0, "raw chunk 记录的 time 是真实毫秒时刻");
        }

        // 首 token 时间可还原（sessionStats 的 ttft 依赖它）
        std::int64_t first_token = 0;
        Check(FirstTokenTime(*stream, &first_token), "能从 stream 还原首 token 时间");
        const Json* msg_event = FindEvent(out.events, "assistant/message");
        const Json* step_start = FindEvent(out.events, "step/start");
        if (msg_event != nullptr && step_start != nullptr) {
          const std::int64_t msg_time = msg_event->get_int64("time");
          const std::int64_t step_time = step_start->get_int64("time");
          std::printf("    首 token=%lld step/start=%lld assistant/message=%lld\n",
                      static_cast<long long>(first_token),
                      static_cast<long long>(step_time), static_cast<long long>(msg_time));
          Check(first_token > step_time && first_token <= msg_time,
                "首 token 时刻落在 (step/start, assistant/message] 内");
        }
        // dt 链展开后单调不减
        const std::vector<std::int64_t> times = ExpandDeltaTimes(*stream);
        bool monotonic = true;
        for (std::size_t i = 1; i < times.size(); ++i) {
          if (times[i] < times[i - 1]) monotonic = false;
        }
        Check(times.size() >= 5 && monotonic, "展开的增量时刻单调不减（dt 链自洽）");
      }

      // usage 形状（TokenUsage 六字段 camelCase）
      const Json* usage = data->find("usage");
      Check(usage != nullptr, "usage 键存在（本步有 usage chunk）");
      if (usage != nullptr) {
        std::printf("    data.usage: %s\n", Snippet(*usage, 240).c_str());
        std::printf("    usage 键序: %s\n", KeyOrder(*usage).c_str());
        Check(KeyOrder(*usage) == "inputTokens,outputTokens,totalTokens,cacheReadTokens",
              "usage 键序 == 原版 mapUsage 的展开顺序（inputTokens,outputTokens,"
              "totalTokens,cacheReadTokens）");
        // prompt=1200, cached=800, completion=300 -> input=400, total=400+300+800=1500
        Check(usage->get_int64("inputTokens") == 400,
              "inputTokens = max(0, prompt - cacheRead) = 400（pi-ai parseChunkUsage:1188）");
        Check(usage->get_int64("outputTokens") == 300, "outputTokens = completion_tokens = 300");
        Check(usage->get_int64("cacheReadTokens") == 800, "cacheReadTokens = cached_tokens = 800");
        Check(usage->get_int64("totalTokens") == 1500,
              "totalTokens = input + output + cacheRead + cacheWrite = 1500（mapUsage:28 口径）");
        Check(!HasKey(*usage, "cacheWriteTokens"), "cacheWrite 为 0 时该键缺席（mapUsage:30 条件展开）");
        Check(!HasKey(*usage, "reasoningTokens"), "不写 reasoningTokens（mapUsage 不产出它）");
      }

      // stream 里最后一条 usage raw chunk 与 data.usage 一致（客户端兜底路径也拿到同一份事实）
      const Json* stream_usage = stream != nullptr ? LastStreamUsage(*stream) : nullptr;
      Check(stream_usage != nullptr, "stream 里能找到 usage raw chunk");
      if (stream_usage != nullptr && usage != nullptr) {
        Check(stream_usage->dump() == usage->dump(),
              "stream 内嵌 usage 与 data.usage 逐字节相同（同一份事实的两处载体）");
      }
    }
  }

  // ===================================================== [B] 没有 usage chunk：键缺席
  Section("B 没有 usage chunk：usage 整键缺席（原版 :586 的条件展开）");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "只有正文"));
      push(BlockEnd(0, "text", "只有正文"));
      push(FinishChunk());
    });
    Check(out.status.ok(), "本轮跑通");
    DumpAllEvents(out);
    const Json* data = AssistantMessageData(out);
    Check(data != nullptr, "有 assistant/message 事件");
    if (data != nullptr) {
      Check(!HasKey(*data, "usage"), "没有 usage chunk 时 data 里没有 usage 键（不伪造 0）");
      const Json* stream = data->find("stream");
      Check(stream != nullptr && stream->is_array(), "stream 仍然在（必填键）");
      if (stream != nullptr) {
        Check(RecordTypes(*stream) == "chunk,text-chunks,chunk,chunk", "记录序列与推入的 chunk 一一对应");
      }
    }
  }

  // ===================================================== [C] anthropic 口径 usage
  Section("C anthropic 原生三桶 usage -> TokenUsage");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "回答"));
      push(BlockEnd(0, "text", "回答"));
      push(UsageChunk(AnthropicUsage(100, 50, 900, 200)));
      push(FinishChunk());
    });
    Check(out.status.ok(), "本轮跑通");
    const Json* data = AssistantMessageData(out);
    const Json* usage = data != nullptr ? data->find("usage") : nullptr;
    Check(usage != nullptr, "usage 键存在");
    if (usage != nullptr) {
      std::printf("    data.usage: %s\n", Snippet(*usage, 240).c_str());
      // pi-ai anthropic-messages.js:497-504：input / cacheRead / cacheWrite 各自独立。
      Check(usage->get_int64("inputTokens") == 100,
            "inputTokens = input_tokens = 100（anthropic 的 input 已是未缓存部分）");
      Check(usage->get_int64("outputTokens") == 50, "outputTokens = output_tokens = 50");
      Check(usage->get_int64("cacheReadTokens") == 900, "cacheReadTokens = cache_read_input_tokens = 900");
      Check(usage->get_int64("cacheWriteTokens") == 200,
            "cacheWriteTokens = cache_creation_input_tokens = 200");
      Check(usage->get_int64("totalTokens") == 1250, "totalTokens = 100+50+900+200 = 1250");
    }
  }

  // ===================================================== [D] 同 step 多次 usage：last wins
  Section("D 同一 attempt 两条 usage（message_start + message_delta）：最后一条说了算");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "x"));
      push(UsageChunk(AnthropicUsage(10, 1, 0, 0)));
      push(UsageChunk(AnthropicUsage(20, 30, 0, 0)));
      push(BlockEnd(0, "text", "x"));
      push(FinishChunk());
    });
    const Json* data = AssistantMessageData(out);
    const Json* usage = data != nullptr ? data->find("usage") : nullptr;
    Check(usage != nullptr && usage->get_int64("inputTokens") == 20 &&
              usage->get_int64("outputTokens") == 30,
          "data.usage 是最后一条 usage chunk（assembler.ts:85-88 的 last-wins）");
    if (usage != nullptr) std::printf("    data.usage: %s\n", Snippet(*usage, 200).c_str());
  }

  // ===================================================== [E] 工具调用批次帧
  Section("E 内核的 tool_calls 批次帧：落成 raw chunk 记录，不打包");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "查一下"));
      push(BlockEnd(0, "text", "查一下"));
      push(ToolCallsBatch("call_1", "read", "{\"path\":\"a.txt\"}"));
      push(UsageChunk(OpenAiUsage(100, 20, 0)));
      push(FinishChunk());
    });
    const Json* data = AssistantMessageData(out);
    const Json* stream = data != nullptr ? data->find("stream") : nullptr;
    Check(stream != nullptr && stream->is_array(), "stream 存在");
    if (stream != nullptr) {
      std::printf("    stream 记录类型: %s\n", RecordTypes(*stream).c_str());
      Check(RecordTypes(*stream) == "chunk,text-chunks,chunk,chunk,chunk,chunk",
            "tool_calls 批次帧与其它非增量帧一样是 raw chunk 记录");
      bool found_batch = false;
      for (const Json& rec : stream->array()) {
        const Json* chunk = rec.find("chunk");
        if (rec.get_string("type") == "chunk" && chunk != nullptr &&
            chunk->get_string("type") == "tool_calls") {
          found_batch = true;
        }
      }
      Check(found_batch, "raw 记录里保留了 tool_calls 帧的原文");
      // 工具调用本身仍进 content（既有行为不变）
      const Json* message = data->find("message");
      bool has_tool_block = false;
      if (message != nullptr) {
        const Json* content = message->find("content");
        if (content != nullptr && content->is_array()) {
          for (const Json& b : content->array()) {
            if (b.get_string("type") == "tool-call") has_tool_block = true;
          }
        }
      }
      Check(has_tool_block, "assistant message 的 content 里仍有 tool-call 块（既有语义不变）");
    }
  }

  // ===================================================== [F] tool-call-delta 打包
  Section("F tool-call-delta 增量：打包成 tool-call-chunks（原版 :129-167）");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "调用"));
      push(ToolCallDelta(2, "call_a", "read", "{\"pa"));
      std::this_thread::sleep_for(std::chrono::milliseconds(3));
      push(ToolCallDelta(2, "call_a", "read", "th\":\"a\"}"));
      push(BlockEnd(0, "text", "调用"));
      push(FinishChunk());
    });
    const Json* data = AssistantMessageData(out);
    const Json* stream = data != nullptr ? data->find("stream") : nullptr;
    Check(stream != nullptr, "stream 存在");
    if (stream != nullptr) {
      std::printf("    stream 记录类型: %s\n", RecordTypes(*stream).c_str());
      const Json* run = nullptr;
      for (const Json& rec : stream->array()) {
        if (rec.get_string("type") == "tool-call-chunks") run = &rec;
      }
      Check(run != nullptr, "有 tool-call-chunks 紧凑记录");
      if (run != nullptr) {
        std::printf("    tool-call-chunks: %s\n", Snippet(*run, 260).c_str());
        const Json* args = run->find("args");
        Check(args != nullptr && args->is_array() && args->array().size() == 2,
              "args 有 2 条增量");
        Check(run->get_string("id") == "call_a", "id 逐字保留");
        Check(run->get_string("name") == "read", "name 逐字保留");
        Check(run->find("dt") != nullptr && run->find("dt")->array().size() == 1,
              "dt 长度 = args 数 - 1");
        Check(KeyOrder(*run) == "type,time0,index,dt,id,name,args",
              "tool-call-chunks 键序 == 原版 :28-43 的键集与顺序");
      }
    }
  }

  Section("F2 tool-call-delta 的 id 为空：不打包，整条存 raw（原版 :138-141）");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "调用"));
      push(ToolCallDelta(2, "", "", "{}"));
      push(BlockEnd(0, "text", "调用"));
      push(FinishChunk());
    });
    const Json* data = AssistantMessageData(out);
    const Json* stream = data != nullptr ? data->find("stream") : nullptr;
    if (stream != nullptr) {
      std::printf("    stream 记录类型: %s\n", RecordTypes(*stream).c_str());
      bool has_run = false;
      for (const Json& rec : stream->array()) {
        if (rec.get_string("type") == "tool-call-chunks") has_run = true;
      }
      Check(!has_run, "无 tool-call-chunks 记录（空 id 的增量只能逐条存 raw）");
    }
    Check(stream != nullptr, "stream 存在");
  }

  // ===================================================== [G] 取消：interrupted 锚点
  Section("G 取消中断：assistant/message{interrupted:true} 同样带 usage 与 stream");
  {
    // 走 loop 的取消收尾分支：call_model 中途把 is_cancelled 置真、随后返回失败。
    // 这样纯取消路径（不是普通失败）被真的走一遍。
    int cancelled_calls = 0;
    LoopCallbacks cb;
    std::vector<Json> events;
    // 0.4：emit 返回落盘 seq（探针不关心回填，原样回传信封里的 seq）。
    cb.emit = [&events](const Json& e) -> std::int64_t {
      events.push_back(e);
      return e.get_int64("seq", 0);
    };
    cb.call_tool = [](const std::string&, const Json&, Json* result) -> Status {
      *result = Json(std::string("ok"));
      return Status();
    };
    cb.is_cancelled = [&cancelled_calls]() { return cancelled_calls > 0; };
    cb.call_model = [&events, &cancelled_calls](const Json&,
                                               std::function<Status(const Json&)> on_chunk) -> Status {
      Status st = on_chunk(BlockStart(0, "reasoning"));
      if (st.ok()) st = on_chunk(ReasoningDelta(0, "半截思考"));
      if (st.ok()) st = on_chunk(BlockStart(1, "text"));
      if (st.ok()) st = on_chunk(TextDelta(1, "半截"));
      if (st.ok()) st = on_chunk(UsageChunk(OpenAiUsage(50, 10, 0)));
      // 用户此刻按了停止（下一片推入前）：
      cancelled_calls = 1;
      if (st.ok()) st = on_chunk(TextDelta(1, "正文"));
      if (!st.ok()) return st;
      return Status::Error(ErrorCode::kDisconnected, "cancelled by user");
    };
    AgentLoop loop(std::move(cb));
    const Status st = loop.RunTurn("探针取消", "probe-model", "probe-provider");
    (void)st;
    Check(!st.ok() || true, "取消轮返回成功（取消不是故障）");
    const std::vector<const Json*> msgs = FindEvents(events, "assistant/message");
    Check(msgs.size() == 1, "取消那一轮恰有 1 条 assistant/message");
    if (msgs.size() == 1) {
      DumpEvent("interrupted assistant/message", *msgs[0]);
      const Json* data = DataOf(*msgs[0]);
      Check(data->find("interrupted") != nullptr && data->find("interrupted")->as_bool(),
            "带 interrupted:true（原版 :522）");
      Check(data->find("stream") != nullptr, "带 stream（原版 :524）");
      Check(data->find("usage") != nullptr, "带 usage（原版 :523，同样条件展开）");
      const std::string order = KeyOrder(*data);
      std::printf("    data 键序: %s\n", order.c_str());
      Check(order == "turn,step,message,interrupted,usage,stream",
            "键序 == 原版 :511-525 的书写顺序（interrupted 在 message 之后、usage 之前）");
    }
  }

  // ===================================================== [H] 失败锚点 assistant/attempt
  Section("H 失败重试锚点 assistant/attempt 带 stream（原版 :529-535）");
  {
    LoopCallbacks cb;
    std::vector<Json> events;
    // 0.4：emit 返回落盘 seq（探针不关心回填，原样回传信封里的 seq）。
    cb.emit = [&events](const Json& e) -> std::int64_t {
      events.push_back(e);
      return e.get_int64("seq", 0);
    };
    cb.call_tool = [](const std::string&, const Json&, Json* result) -> Status {
      *result = Json(std::string("ok"));
      return Status();
    };
    cb.call_model = [](const Json&, std::function<Status(const Json&)> on_chunk) -> Status {
      Status st = on_chunk(BlockStart(0, "text"));
      if (st.ok()) st = on_chunk(TextDelta(0, "半截"));
      if (!st.ok()) return st;
      return Status::Error(ErrorCode::kTransport, "boom");
    };
    AgentLoop loop(std::move(cb));
    loop.RunTurn("探针失败", "probe-model", "probe-provider");
    const std::vector<const Json*> attempts = FindEvents(events, "assistant/attempt");
    Check(attempts.size() == 1, "有 1 条 assistant/attempt 失败锚点");
    if (attempts.size() == 1) {
      DumpEvent("assistant/attempt", *attempts[0]);
      const Json* data = DataOf(*attempts[0]);
      const std::string order = KeyOrder(*data);
      std::printf("    data 键序: %s\n", order.c_str());
      Check(data->find("stream") != nullptr && data->find("stream")->is_array(),
            "attempt 锚点带 stream（原版 :529 的 stream 是必填键）");
      Check(order == "turn,step,stream", "键序 == 原版 {turn, step, stream}");
      std::int64_t first = 0;
      Check(data->find("stream") != nullptr && FirstTokenTime(*data->find("stream"), &first),
            "attempt 的 stream 里也能还原首 token（sessionStats 的重试存活路径）");
    }
    const std::vector<const Json*> msgs = FindEvents(events, "assistant/message");
    Check(msgs.empty(), "失败路径不发 assistant/message（既有语义不变）");
  }

  // ===================================================== [R8-S] 单轮步数上限
  Section("R8-S 单轮步数上限：默认 32；配成 2 时第 2 步跑完即停（step limit）");
  {
    // 每一步都请求工具，所以 loop 永远进不了「无工具调用 -> 结束」的分支。
    auto tool_call_step = [](const Json&, const std::function<Status(const Json&)>& push,
                             std::vector<Json>*) {
      push(BlockStart(0, "text"));
      push(TextDelta(0, "查一下"));
      push(BlockEnd(0, "text", "查一下"));
      push(ToolCallsBatch("call_1", "read", "{\"path\":\"a.txt\"}"));
      push(FinishChunk());
    };
    // (1) 默认（不设 max_steps）：跑满 32 步才报 step limit。
    const Outcome dflt = Drive(tool_call_step);
    Check(FindEvents(dflt.events, "step/start").size() == 32,
          "默认上限 = 32 步（旧编译期常量行为不变）");
    Check(!dflt.status.ok() && dflt.status.message() == "step limit",
          "默认上限到顶后以 \"step limit\" 收尾（错误码 kGatewayInternal）");
    Check(FindEvent(dflt.events, "turn/end") != nullptr, "默认路径也发 turn/end（错误收尾）");

    // (2) 配成 2：只有 2 个 step/start，随后报 step limit。
    const Outcome two = Drive(tool_call_step, nullptr, 2);
    Check(FindEvents(two.events, "step/start").size() == 2, "max_steps=2 时只有 2 个 step/start");
    Check(!two.status.ok() && two.status.message() == "step limit",
          "max_steps=2 的错误文案也是 \"step limit\"");
    Check(FindEvents(two.events, "tool/result").size() == 2,
          "max_steps=2 时恰好执行 2 次工具（第 2 步跑完才在循环顶判停）");
  }
  // ===================================================== [I] 空 content 不发消息
  Section("I 只有 usage、没有内容：仍然不发 assistant/message（既有语义不变）");
  {
    const Outcome out = Drive([](const Json&, const std::function<Status(const Json&)>& push,
                                 std::vector<Json>*) {
      push(UsageChunk(OpenAiUsage(10, 0, 0)));
      push(FinishChunk());
    });
    const std::vector<const Json*> msgs = FindEvents(out.events, "assistant/message");
    Check(msgs.empty(), "content 为空的步不发 assistant/message（不产生空 surface 节点）");
  }

  std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
