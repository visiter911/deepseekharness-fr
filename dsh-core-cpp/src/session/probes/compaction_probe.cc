// compaction 纯函数层自测（真机 NDK x86_64 跑）。
//
// 覆盖 task-101 的四条硬验收（
//   R1 压缩后上下文真的变小（按原版 token 估价口径算）
//   R2 前缀稳定性不被破坏
//   R3 事务时序：start -> summary+replace -> end 恰好一次；end 失败留孤儿 start
//   R4 工具配对不被打断（切在 tool-call/result 中间必须被拒）
// 外加阈值/选段/配置错误文本的逐字对照。
//
// 原版数字全部来自实测核对：
//   * config.ts:20/:23/:75/:105/:106/:153-217
//   * region.ts:117-155 / 173-276 / 336-358 / 410-422 / 565-600
//   * tool-pairing.ts:29-102、estimate.ts:13-102、summarizer.ts:22-71/188-194
#include <cstdio>
#include <cstdlib>
#include <string>
#include <utility>
#include <vector>

#include <algorithm>
#include <filesystem>
#include <system_error>

#include "dsh/core/json.h"
#include "dsh/session/compaction.h"
#include "dsh/session/header.h"
#include "dsh/session/store.h"
#include "dsh/session/surface_fold.h"

namespace {

using dsh::CompactFailure;
using dsh::CompactPolicy;
using dsh::CompactionDeps;
using dsh::CompactionEntryState;
using dsh::CompactionOwner;
using dsh::CompactionRequest;
using dsh::CompactionResult;
using dsh::CompactionStability;
using dsh::CompactSpec;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::PendingSessionEvent;
using dsh::Status;
using dsh::SummaryRecord;
using dsh::SurfaceFoldResult;
using dsh::SurfaceSelection;
using dsh::TokenMeasurement;

int g_failures = 0;
int g_checks = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

void Section(const char* title) { std::printf("\n[%s]\n", title); }

Json Obj(std::initializer_list<std::pair<const char*, Json>> items) {
  JsonObject out;
  for (const auto& kv : items) out.emplace_back(kv.first, kv.second);
  return Json(std::move(out));
}

Json TextBlock(const std::string& text) {
  return Obj({{"type", Json(std::string("text"))}, {"text", Json(text)}});
}

Json ToolCallBlock(const std::string& id, const std::string& name, const std::string& args) {
  return Obj({{"type", Json(std::string("tool-call"))},
              {"id", Json(id)},
              {"name", Json(name)},
              {"arguments", Json(args)}});
}

/// 一条事件：{type, seq, time, data}（+ 可选 surfaceOp/sourceEventSeqs）。
Json Event(const char* type, std::int64_t seq, Json data) {
  JsonObject out;
  out.emplace_back("type", Json(std::string(type)));
  out.emplace_back("seq", Json(seq));
  out.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL + seq)));
  out.emplace_back("surfaceOp", Json(std::string("append")));
  out.emplace_back("data", std::move(data));
  return Json(std::move(out));
}

Json UserMessage(const std::string& text) {
  return Obj({{"id", Json(std::string("u"))},
              {"role", Json(std::string("user"))},
              {"content", Json(JsonArray{TextBlock(text)})}});
}

Json SystemMessage(const std::string& text) {
  return Obj({{"turn", Json(static_cast<std::int64_t>(1))},
              {"step", Json(static_cast<std::int64_t>(1))},
              {"message", Obj({{"role", Json(std::string("system"))},
                               {"content", Json(JsonArray{TextBlock(text)})}})}});
}

Json AssistantMessage(JsonArray content) {
  return Obj({{"turn", Json(static_cast<std::int64_t>(1))},
              {"step", Json(static_cast<std::int64_t>(1))},
              {"message", Obj({{"role", Json(std::string("assistant"))},
                               {"content", Json(std::move(content))}})}});
}

Json ToolResult(const std::string& call_id, const std::string& text, bool is_error) {
  return Obj({{"turn", Json(static_cast<std::int64_t>(1))},
              {"step", Json(static_cast<std::int64_t>(1))},
              {"message", Obj({{"role", Json(std::string("tool"))},
                               {"toolCallId", Json(call_id)},
                               {"content", Json(JsonArray{TextBlock(text)})},
                               {"isError", Json(is_error)}})}});
}

/// 造一段「够长」的会话：system + N 轮 (user, assistant 带 tool-call, tool/result)。
/// 每轮正文 400 字符（= 100 token 级），N 轮后可超过 54272 的阈值。
std::vector<Json> BuildLongConversation(int rounds, bool with_tools) {
  std::vector<Json> events;
  std::int64_t seq = 0;
  events.push_back(Event("system/message", seq++, SystemMessage(std::string(2000, 's'))));
  for (int i = 0; i < rounds; ++i) {
    const std::string body(400, static_cast<char>('a' + (i % 26)));
    events.push_back(Event("user/message", seq++, UserMessage("问题 " + std::to_string(i) + body)));
    if (with_tools) {
      const std::string id = "call_" + std::to_string(i);
      events.push_back(Event(
          "assistant/message", seq++,
          AssistantMessage(JsonArray{TextBlock("回答 " + std::to_string(i)),
                                     ToolCallBlock(id, "read", "{\"file_path\":\"x\"}")})));
      events.push_back(Event(
          "tool/result", seq++,
          ToolResult(id, std::string(600, static_cast<char>('A' + (i % 26))), false)));
      events.push_back(Event("assistant/message", seq++,
                             AssistantMessage(JsonArray{TextBlock("结论 " + std::to_string(i))})));
    } else {
      events.push_back(Event("assistant/message", seq++,
                             AssistantMessage(JsonArray{TextBlock("回答 " + std::to_string(i))})));
    }
  }
  return events;
}

Status FoldAndMeasure(const std::vector<Json>& events, SurfaceFoldResult* surface,
                      TokenMeasurement* measurement) {
  const Status folded = dsh::FoldSurface(events, surface);
  if (!folded.ok()) return folded;
  return dsh::MeasureSurface(events, *surface, nullptr, measurement);
}

}  // namespace

int main() {
  // ================================================================ 1 计价
  Section("1 计价：4 字符/token、块开销 4、角色开销 4（estimate.ts:13-19）");
  {
    Check(dsh::kCharsPerToken == 4 && dsh::kBlockOverhead == 4 && dsh::kRoleOverhead == 4,
          "三个常数逐字等于原版（4/4/4）");
    // "hello" = 5 字符 -> ceil(5/4)=2，+4 = 6
    Check(dsh::EstimateBlockTokens(TextBlock("hello")) == 6, "text 块 'hello' = 2+4 = 6");
    // 400 字符 -> 100 + 4 = 104
    Check(dsh::EstimateBlockTokens(TextBlock(std::string(400, 'a'))) == 104,
          "text 块 400 字符 = 100+4 = 104");
    // 一条 user 消息 = 角色 4 + 块 104
    Json msg = UserMessage(std::string(400, 'a'));
    Check(dsh::EstimateMessageTokens(msg) == 108, "user 消息 400 字符 = 4+104 = 108");
    // system 消息：只有密度 + 角色开销，无逐块开销 -> ceil(400/4)+4 = 104
    Json sys = SystemMessage(std::string(400, 's'));
    const Json* sys_msg = sys.find("message");
    Check(sys_msg != nullptr && dsh::EstimateSystemMessageTokens(*sys_msg) == 104,
          "system 消息 400 字符 = 100+4 = 104（无逐块开销）");
    // UTF-16 口径：ASCII 1、CJK 1、emoji 2
    Check(dsh::Utf16Length("abc") == 3, "Utf16Length(ascii 3) = 3");
    Check(dsh::Utf16Length("中文") == 2, "Utf16Length(2 个 CJK) = 2");
    Check(dsh::Utf16Length("\xF0\x9F\x98\x80") == 2, "Utf16Length(emoji) = 2（代理对）");
    // 工具声明价：JSON 密度 + 一个块开销
    Json tools(JsonArray{Obj({{"type", Json(std::string("function"))},
                              {"function", Obj({{"name", Json(std::string("read"))}})}})}) ;
    const double tools_tokens = dsh::EstimateToolsTokens(&tools);
    const std::string dumped = tools.dump();
    const std::size_t expected =
        static_cast<std::size_t>((dumped.size() + 3) / 4) + 4;  // ceil(len/4)+4
    Check(static_cast<std::size_t>(tools_tokens) == expected,
          "工具声明价 = ceil(JSON 长度/4)+4（实测 " + std::to_string(expected) + "）");
    Check(dsh::EstimateToolsTokens(nullptr) == 0, "无 tools 声明价为 0");
  }

  // ================================================================ 2 阈值
  Section("2 阈值：floor(min(W*0.8, W-O-headroom)) / floor((W-O)*0.16)（config.ts:153-217）");
  {
    CompactPolicy policy;
    CompactSpec spec;
    const Status status = dsh::ResolveCompactSpec(policy, 128000, 8192, "deepseek-official/m", &spec);
    Check(status.ok(), "W=128000 / O=8192 解析成功");
    // messageBudget = 119808；pressureBudget = 54272；W*0.8 = 102400
    Check(spec.threshold_tokens == 54272, "thresholdTokens = 54272（被 headroom 压住）");
    Check(spec.retain_tokens == 19169, "retainTokens = floor(119808*0.16) = 19169");
    Check(spec.threshold_ratio == 0.8, "thresholdRatio 回填 0.8");
    Check(spec.max_tokens == 65536, "maxTokens 缺省 = headroom = 65536");
    Check(spec.compaction_retries == 1 && spec.max_overflow_retries == 1,
          "两个重试缺省都是 1");

    // 大窗口：W*0.8 起决定作用（W=1000000, O=8192 -> 压力预算 926272 > 800000）
    CompactSpec big;
    Check(dsh::ResolveCompactSpec(policy, 1000000, 8192, "t", &big).ok() && big.threshold_tokens == 800000,
          "W=1000000 -> threshold = W*0.8 = 800000");

    // 小窗口：W-O-headroom <= 0 必须明确报错（不是静默跳过）
    CompactSpec too_small;
    const Status small = dsh::ResolveCompactSpec(policy, 65536, 8192, "t", &too_small);
    Check(!small.ok() && small.message().find("leaving no pressure budget") != std::string::npos,
          "W=65536 报 'leaving no pressure budget'（config.ts:183-189 逐字）");
    std::printf("      msg=%s\n", small.message().c_str());

    // O 太大：messageBudget <= 0
    CompactSpec no_budget;
    const Status bad_o = dsh::ResolveCompactSpec(policy, 4096, 4096, "t", &no_budget);
    Check(!bad_o.ok() && bad_o.message().find("leaving no message budget") != std::string::npos,
          "O >= W 报 'leaving no message budget'（config.ts:174-178）");

    // W<=0
    CompactSpec zero;
    Check(!dsh::ResolveCompactSpec(policy, 0, 8192, "t", &zero).ok(),
          "W=0 被拒（config.ts:159-163）");

    // retain >= threshold（config.ts:198-204）
    CompactPolicy tight;
    tight.retain_tokens = 60000;
    CompactSpec tight_spec;
    const Status tight_status = dsh::ResolveCompactSpec(tight, 128000, 8192, "p/m", &tight_spec);
    Check(!tight_status.ok() &&
              tight_status.message().find("must be less than threshold tokens") != std::string::npos,
          "retainTokens 60000 >= threshold 54272 被拒（缺省 headroom 在，阈值=54272）");
    std::printf("      msg=%s\n", tight_status.message().c_str());
  }

  // ================================================================ 3 配置解析
  Section("3 配置：未知键/互斥/成对/取值域（config.ts:68-110,277-362）");
  {
    CompactPolicy policy;
    Check(dsh::ResolveCompactPolicy(Json(), &policy).ok(), "空对象用全部缺省");
    Check(policy.threshold_ratio == 0.8 && policy.headroom_tokens == 65536 &&
              policy.retain_ratio.has_value() && *policy.retain_ratio == 0.16 &&
              policy.max_tokens == 65536 && policy.auto_compaction,
          "缺省 0.8/65536/0.16/65536/auto=true");

    Json unknown = Obj({{"threshold_ratio", Json(0.8)}});
    const Status unknown_status = dsh::ResolveCompactPolicy(unknown, &policy);
    Check(!unknown_status.ok() &&
              unknown_status.message().find("unknown key \"threshold_ratio\"") != std::string::npos,
          "snake_case 键被拒（原版键是 camelCase，config.ts:329-334）");

    Json exclusive = Obj({{"retainRatio", Json(0.2)}, {"retainTokens", Json(static_cast<std::int64_t>(1000))}});
    Check(!dsh::ResolveCompactPolicy(exclusive, &policy).ok() &&
              dsh::ResolveCompactPolicy(exclusive, &policy).message().find(
                  "retainRatio and retainTokens are mutually exclusive") != std::string::npos,
          "retainRatio 与 retainTokens 互斥（config.ts:292-294）");

    Json bad_ratio = Obj({{"thresholdRatio", Json(1.5)}});
    const Status bad_ratio_status = dsh::ResolveCompactPolicy(bad_ratio, &policy);
    Check(!bad_ratio_status.ok() &&
              bad_ratio_status.message().find("must be a number in (0, 1]") != std::string::npos,
          "thresholdRatio 1.5 被拒（config.ts:358-362）");

    Json ratio_conflict = Obj({{"thresholdRatio", Json(0.1)}});
    const Status conflict = dsh::ResolveCompactPolicy(ratio_conflict, &policy);
    Check(!conflict.ok() &&
              conflict.message().find("must be less than the resolved thresholdRatio") !=
                  std::string::npos,
          "retainRatio 0.16 >= thresholdRatio 0.1 被拒（config.ts:235-240）");

    Json pair_a = Obj({{"summarizationProvider", Json(std::string("p"))}});
    Check(!dsh::ResolveCompactPolicy(pair_a, &policy).ok() &&
              dsh::ResolveCompactPolicy(pair_a, &policy).message().find(
                  "must be set together as an empty or non-empty pair") != std::string::npos,
          "只设 provider 不设 model 被拒（config.ts:320-327）");

    Json pair_b = Obj({{"summarizationProvider", Json(std::string("p"))},
                       {"summarizationModel", Json(std::string("m"))}});
    Check(dsh::ResolveCompactPolicy(pair_b, &policy).ok() &&
              policy.summarization_provider == "p" && policy.summarization_model == "m",
          "成对的 provider/model 被接受");

    // D5：设置层 wire 的空串 = 未设置
    Json wire = Obj({{"retainTokens", Json(std::string(""))},
                     {"maxTokens", Json(std::string(""))}});
    const bool wire_ok = dsh::ResolveCompactPolicy(wire, &policy).ok();
    Check(wire_ok && !policy.retain_tokens.has_value() && policy.max_tokens == 65536,
          "空串 retainTokens/maxTokens 视作未设置（设置层 wire 口径 D5）");

    // D4：modelPolicies 显式拒绝
    Json policies = Obj({{"modelPolicies", Json(JsonArray{})}});
    const Status policies_status = dsh::ResolveCompactPolicy(policies, &policy);
    Check(!policies_status.ok() &&
              policies_status.message().find("modelPolicies is not supported") != std::string::npos,
          "modelPolicies 显式拒绝（D4，不静默忽略）");
  }

  // ================================================================ 4 工具配对
  Section("4 工具配对：N 节点 -> N+1 切点；tool-call/result 中间不平衡（tool-pairing.ts:29-102）");
  {
    std::vector<Json> events = BuildLongConversation(3, true);
    SurfaceFoldResult surface;
    TokenMeasurement measurement;
    const Status ok = FoldAndMeasure(events, &surface, &measurement);
    Check(ok.ok(), "折叠+计价成功");
    std::vector<bool> cuts;
    const Status paired = dsh::BuildToolPairingCuts(events, surface.nodes, &cuts);
    Check(paired.ok() && cuts.size() == surface.nodes.size() + 1,
          "切点数 = 节点数+1（实测 " + std::to_string(cuts.size()) + " vs " +
              std::to_string(surface.nodes.size() + 1) + "）");
    Check(!cuts.empty() && cuts.front() && cuts.back(), "首尾切点都平衡（空表面/整表面）");
    // 找出 assistant 带 tool-call 之后的那个切点：它必须不平衡。
    bool found_split = false;
    for (std::size_t i = 0; i < surface.nodes.size(); ++i) {
      const Json& env = events[static_cast<std::size_t>(surface.nodes[i])];
      if (env.get_string("type") != "assistant/message") continue;
      const Json* data = env.find("data");
      const Json* message = (data != nullptr) ? data->find("message") : nullptr;
      const Json* content = (message != nullptr) ? message->find("content") : nullptr;
      bool has_call = false;
      if (content != nullptr && content->is_array()) {
        for (const Json& b : content->array()) {
          if (b.get_string("type") == "tool-call") has_call = true;
        }
      }
      if (has_call && i + 1 < cuts.size()) {
        Check(!cuts[i + 1], "assistant(tool-call) 之后的切点不平衡（i=" + std::to_string(i) + "）");
        found_split = true;
      }
    }
    Check(found_split, "找到 tool-call 边界样例");

    // 显式区间校验：切在 tool-call 与 result 中间必须被拒。
    SurfaceSelection rejected;
    std::int64_t call_seq = -1;
    std::int64_t result_seq = -1;
    for (std::size_t i = 0; i < surface.nodes.size(); ++i) {
      const std::string type = events[static_cast<std::size_t>(surface.nodes[i])].get_string("type");
      if (type == "assistant/message" && call_seq < 0 &&
          events[static_cast<std::size_t>(surface.nodes[i])]
                  .find("data")
                  ->find("message")
                  ->find("content") != nullptr) {
        const Json* content = events[static_cast<std::size_t>(surface.nodes[i])]
                                  .find("data")->find("message")->find("content");
        bool has_call = false;
        for (const Json& b : content->array()) {
          if (b.get_string("type") == "tool-call") has_call = true;
        }
        if (has_call) call_seq = surface.nodes[i];
      }
      if (type == "tool/result" && call_seq >= 0 && result_seq < 0) result_seq = surface.nodes[i];
    }
    if (call_seq >= 0 && result_seq >= 0) {
      const Status split =
          dsh::ValidateSurfaceRegion(events, surface.nodes, call_seq, result_seq - 1, &rejected);
      Check(!split.ok() && split.message().find("is not a balanced boundary") != std::string::npos,
            "区间终点切在 tool-call 与 result 中间被拒（R3）");
      std::printf("      msg=%s\n", split.message().c_str());
    } else {
      Check(false, "没找到 tool-call/result 样例（构造错误）");
    }
  }

  // ================================================================ 5 选段
  Section("5 选段：跳过系统提示 + 保留尾 + 回退到平衡点（region.ts:117-155）");
  {
    std::vector<Json> events = BuildLongConversation(400, true);
    SurfaceFoldResult surface;
    TokenMeasurement measurement;
    Check(FoldAndMeasure(events, &surface, &measurement).ok(), "400 轮折叠+计价成功");
    std::printf("      surfaceTokens=%.0f totalTokens=%.0f nodes=%zu\n",
                measurement.surface_tokens, measurement.total_tokens, measurement.nodes.size());
    // 按阈值口径：这个会话肯定超过 54272
    Check(measurement.total_tokens > 54272, "400 轮压力超过阈值 54272（实测 " +
                                                std::to_string(static_cast<int>(measurement.total_tokens)) + "）");

    std::optional<SurfaceSelection> selection;
    const Status selected = dsh::SelectCompactableRange(events, surface.nodes, measurement, 19169,
                                                        &selection);
    Check(selected.ok() && selection.has_value(), "选出一个可压区间");
    if (selection.has_value()) {
      Check(selection->start == surface.nodes[1],
            "区间起点是节点 1（节点 0 是 system/message，永不被压）");
      Check(selection->end_idx + 1 == surface.nodes.size() ||
                selection->end_idx < surface.nodes.size(),
            "区间终点在表面范围内");
      // 保留尾的价必须 >= retainTokens（这是选段的定义）
      double tail = 0;
      for (std::size_t i = selection->end_idx + 1; i < measurement.nodes.size(); ++i) {
        tail += measurement.nodes[i].tokens;
      }
      std::printf("      shadowed=%zu tail=%.0f retain=19169\n", selection->shadowed_seqs.size(), tail);
      Check(tail >= 19169 || selection->end_idx + 1 >= measurement.nodes.size(),
            "保留尾价 >= retainTokens（或已到表面尾）");
      // 起点切点平衡、终点切点平衡
      std::vector<bool> cuts;
      Check(dsh::BuildToolPairingCuts(events, surface.nodes, &cuts).ok() &&
                cuts[selection->start_idx] && cuts[selection->end_idx + 1],
            "选出区间的两端都是平衡切点（R3）");
    }
    // retainTokens 调到极大 -> 无区间可压（返回 nullopt，一个字节都不写）
    std::optional<SurfaceSelection> none;
    const Status no_range =
        dsh::SelectCompactableRange(events, surface.nodes, measurement, 1 << 30, &none);
    Check(no_range.ok() && !none.has_value(), "retainTokens 极大 -> 无区间（nullopt）");
    // 空 surface -> nullopt
    std::optional<SurfaceSelection> empty_out;
    TokenMeasurement empty_measure;
    Check(dsh::SelectCompactableRange({}, {}, empty_measure, 0, &empty_out).ok() &&
              !empty_out.has_value(),
          "空 surface 直接返回 nullopt");
  }

  // ================================================================ 6 压缩真的变小
  Section("6 R1：压缩后上下文真的变小（按原版估价口径）");
  {
    std::vector<Json> events = BuildLongConversation(200, true);
    SurfaceFoldResult before;
    TokenMeasurement before_measure;
    Check(FoldAndMeasure(events, &before, &before_measure).ok(), "压缩前折叠+计价");
    const double before_tokens = before_measure.total_tokens;

    std::optional<SurfaceSelection> selection;
    Check(dsh::SelectCompactableRange(events, before.nodes, before_measure, 19169, &selection).ok() &&
              selection.has_value(),
          "选出可压区间");

    if (selection.has_value()) {
      // 造一份「摘要」：按被遮蔽内容的 1/10 长度（真实摘要的典型比例）。
      double shadowed_tokens = 0;
      for (std::size_t i = selection->start_idx; i <= selection->end_idx; ++i) {
        shadowed_tokens += before_measure.nodes[i].tokens;
      }
      const std::size_t summary_chars = static_cast<std::size_t>(shadowed_tokens * 4 / 10);
      JsonArray summary{TextBlock(std::string(summary_chars, 'z'))};
      const JsonArray framed = dsh::FrameSummary(summary);

      // 落一条 replace（模拟事务的落盘结果），再折叠+计价。
      Json replace = Event("user/message", static_cast<std::int64_t>(events.size()),
                           Obj({{"id", Json(std::string("checkpoint"))},
                                {"role", Json(std::string("user"))},
                                {"content", Json(framed)}}));
      replace["surfaceOp"] = Obj({{"op", Json(std::string("replace"))},
                                  {"startSeq", Json(selection->start)},
                                  {"endSeq", Json(selection->end)}});
      {
        JsonArray cites;
        cites.push_back(Json(static_cast<std::int64_t>(events.size() - 1)));
        cites.push_back(Json(static_cast<std::int64_t>(events.size())));
        for (const std::int64_t seq : selection->shadowed_seqs) cites.push_back(Json(seq));
        replace["sourceEventSeqs"] = Json(std::move(cites));
      }
      std::vector<Json> after_events = events;
      after_events.push_back(replace);
      SurfaceFoldResult after;
      TokenMeasurement after_measure;
      const Status after_ok = FoldAndMeasure(after_events, &after, &after_measure);
      Check(after_ok.ok(), "压缩后折叠+计价成功");
      std::printf("      before=%.0f after=%.0f delta=%.0f\n", before_tokens,
                  after_measure.total_tokens, before_tokens - after_measure.total_tokens);
      Check(after_measure.total_tokens < before_tokens, "R1 勾 压缩后总价下降");
      Check(after.nodes.size() < before.nodes.size(), "R1 勾 surface 节点数减少");
      // 下降量约等于（被遮蔽价 - 摘要价），误差只来自框架与角色开销
      const double saved = before_tokens - after_measure.total_tokens;
      Check(saved > shadowed_tokens * 0.5, "R1 勾 节省量 > 被遮蔽价的一半（实测 " +
                                               std::to_string(static_cast<int>(saved)) + " vs " +
                                               std::to_string(static_cast<int>(shadowed_tokens)) + "）");
      // 保留尾（未被遮蔽的部分）必须仍在 surface 上
      bool tail_kept = true;
      for (std::size_t i = selection->end_idx + 1; i < before.nodes.size(); ++i) {
        bool found = false;
        for (const std::int64_t seq : after.nodes) {
          if (seq == before.nodes[i]) found = true;
        }
        if (!found) tail_kept = false;
      }
      Check(tail_kept, "R1 勾 保留尾未被遮蔽");
      // 系统提示仍在节点 0
      Check(!after.nodes.empty() && after.nodes[0] == before.nodes[0], "R1 勾 系统提示仍在节点 0");
    }
  }

  // ================================================================ 7 前缀稳定
  Section("7 R2：前缀稳定性（第 N 轮的派生 messages 是第 N+1 轮的严格前缀）");
  {
    // 无 replace 的会话：追加一条 user+assistant 后，旧的派生消息序列必须原样在前。
    std::vector<Json> events;
    std::int64_t seq = 0;
    events.push_back(Event("system/message", seq++, SystemMessage("sys")));
    for (int i = 0; i < 5; ++i) {
      events.push_back(Event("user/message", seq++, UserMessage("u" + std::to_string(i))));
      events.push_back(Event(
          "assistant/message", seq++,
          AssistantMessage(JsonArray{TextBlock("a" + std::to_string(i))})));
    }
    auto derive = [](const std::vector<Json>& source) {
      SurfaceFoldResult surface;
      dsh::FoldSurface(source, &surface);
      JsonArray messages;
      for (const std::int64_t s : surface.nodes) {
        Json message;
        if (dsh::ProjectEventMessage(source[static_cast<std::size_t>(s)], &message)) {
          messages.push_back(std::move(message));
        }
      }
      return messages;
    };
    const JsonArray before = derive(events);
    events.push_back(Event("user/message", seq++, UserMessage("tail")));
    events.push_back(Event("assistant/message", seq++,
                           AssistantMessage(JsonArray{TextBlock("tail-answer")})));
    const JsonArray after = derive(events);
    Check(after.size() == before.size() + 2, "追加 2 条消息后派生消息 +2");
    bool prefix_ok = true;
    for (std::size_t i = 0; i < before.size(); ++i) {
      if (after[i].dump() != before[i].dump()) prefix_ok = false;
    }
    Check(prefix_ok, "R2 勾 旧派生消息逐字节是新的前缀（append 保前缀）");
  }

  // ================================================================ 8 事务
  Section("8 R3/R4：事务时序 start -> summary+replace -> end 恰好一次，含崩溃可检测");
  {
    // 内存日志 + 追加器：模拟 engine 的 append。
    struct Journal {
      std::vector<PendingSessionEvent> appended;
      std::vector<Json> events;
      std::int64_t next_seq = 0;
      bool fail_end = false;
      bool fail_summary = false;
      bool unstable = false;
      /// 摘要调用的终止原因（默认 "stop"）。
      std::string summary_finish_reason = "stop";
      std::vector<std::pair<std::string, std::int64_t>> order;
    };
    Journal journal;
    journal.events = BuildLongConversation(200, true);
    journal.next_seq = static_cast<std::int64_t>(journal.events.size());

    CompactionDeps deps;
    deps.read_events = [&journal](std::vector<Json>* out) {
      *out = journal.events;
      return Status();
    };
    deps.append = [&journal](const PendingSessionEvent& event, std::int64_t* seq_out) {
      if (journal.fail_end && event.type == "compaction/end") {
        return Status::Error(dsh::ErrorCode::kIo, "disk full");
      }
      // 落成一条真事件，后续折叠能看到它。
      JsonObject envelope;
      envelope.emplace_back("type", Json(event.type));
      envelope.emplace_back("seq", Json(journal.next_seq));
      envelope.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL + journal.next_seq)));
      if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
      if (!event.source_event_seqs.is_null()) {
        envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
      }
      envelope.emplace_back("data", event.data);
      journal.events.push_back(Json(std::move(envelope)));
      journal.order.emplace_back(event.type, journal.next_seq);
      if (seq_out != nullptr) *seq_out = journal.next_seq;
      ++journal.next_seq;
      return Status();
    };
    deps.summarize = [&journal](const JsonArray& messages, const Json*, std::int64_t max_tokens,
                                SummaryRecord* out) {
      if (journal.fail_summary) {
        return Status::Error(dsh::ErrorCode::kGatewayInternal, "summarizer exploded");
      }
      (void)max_tokens;
      // 摘要价远小于被遮蔽价（真实摘要的典型比例）。
      out->summary = JsonArray{TextBlock(std::string(200, 'y'))};
      out->raw_output = JsonArray{TextBlock(std::string(220, 'y'))};
      out->llm_stream_call = true;
      out->provider = "deepseek-official";
      out->model = "deepseek-v4.1-flash";
      out->max_tokens = max_tokens;
      // 用例可改写的终止原因（默认 "stop"）。注意 deps.summarize 是按引用捕获
      // journal 的，所以**新用例必须自己覆盖 deps.summarize**，不能只改自己那份
      // journal 拷贝 —— 否则读到的是外层 journal 的值（实测踩过：断言全绿假象）。
      out->finish_reason = journal.summary_finish_reason;
      if (messages.empty()) {
        return Status::Error(dsh::ErrorCode::kArgumentsInvalid, "no replay messages");
      }
      return Status();
    };
    deps.recover = [](const std::string&, const std::vector<std::int64_t>&) { return false; };

    // ---- 8.1 成功路径 ----
    {
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(journal.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(journal.events, surface.nodes, measurement, 19169, &selection);
      Check(selection.has_value(), "事务前选出区间");
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kManual;
        request.stability = CompactionStability::kSelectedSpan;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(deps, request, &result, &failure);
        Check(status.ok(), "手动事务成功");
        Check(failure == CompactFailure::kNone, "成功时无失败码");
        Check(journal.order.size() == 4, "恰好 4 条事件（start/summary/replace/end），实测 " +
                                             std::to_string(journal.order.size()) + " 条");
        if (journal.order.size() == 4) {
          Check(journal.order[0].first == "compaction/start", "第 1 条是 compaction/start");
          Check(journal.order[1].first == "compaction/summary", "第 2 条是 compaction/summary");
          Check(journal.order[2].first == "user/message", "第 3 条是 user/message(replace)");
          Check(journal.order[3].first == "compaction/end", "第 4 条是 compaction/end");
        }
        Check(result.start_seq < result.summary_seq && result.summary_seq < result.end_seq,
              "seq 单调：start < summary < end");
        Check(result.shadowed_seqs == selection->shadowed_seqs, "结果带回全部被遮蔽 seq");
        Check(result.shadowed_token_count > 0, "shadowedTokenCount > 0");
        // replace 事件的信封字段逐字
        const Json& replace = journal.events[static_cast<std::size_t>(result.end_seq - 1)];
        Check(replace.get_string("type") == "user/message", "replace 类型是 user/message");
        const Json* op = replace.find("surfaceOp");
        Check(op != nullptr && op->is_object() && op->get_string("op") == "replace" &&
                  op->get_int64("startSeq") == selection->start &&
                  op->get_int64("endSeq") == selection->end,
              "surfaceOp = {op:replace, startSeq, endSeq}（region.ts:507）");
        const Json* cites = replace.find("sourceEventSeqs");
        Check(cites != nullptr && cites->is_array() &&
                  cites->array().size() == selection->shadowed_seqs.size() + 2,
              "sourceEventSeqs = start + summary + 全部被遮蔽 seq（region.ts:508）");
        // 压缩后压力真的变小
        SurfaceFoldResult after;
        TokenMeasurement after_measure;
        Check(FoldAndMeasure(journal.events, &after, &after_measure).ok(),
              "事务后折叠+计价成功");
        std::printf("      before=%.0f after=%.0f\n", measurement.total_tokens,
                    after_measure.total_tokens);
        Check(after_measure.total_tokens < measurement.total_tokens, "R1 勾 事务落盘后总价下降");
        // 压缩后 surface 首节点仍是 system
        Check(!after.nodes.empty() && after.nodes[0] == surface.nodes[0], "R1 勾 系统提示仍为节点 0");
        // 配对仍然完整
        std::vector<bool> cuts;
        Check(dsh::BuildToolPairingCuts(journal.events, after.nodes, &cuts).ok() &&
                  cuts.back(),
              "R4 勾 压缩后工具配对仍完整（尾部切点平衡）");
        // 锁已释放：再查一次必须是 inactive
        CompactionEntryState entry;
        Check(dsh::InspectCompactionEntryState(journal.events, &entry).ok() &&
                  dsh::AssertNoActiveCompaction(entry, "compaction").ok(),
              "R3 勾 关锁后无活跃压缩锁");
      }
    }

    // ---- 8.2 busy：已有未闭合 start ----
    {
      Journal busy = journal;
      // 手工塞一个未闭合 start（模拟"上次压缩中途崩了"）。
      JsonObject start;
      start.emplace_back("type", Json(std::string("compaction/start")));
      start.emplace_back("seq", Json(busy.next_seq));
      start.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
      start.emplace_back("data", Obj({{"compactionId", Json(std::string("dead"))},
                                      {"turn", Json()}}));
      busy.events.push_back(Json(std::move(start)));
      ++busy.next_seq;
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(busy.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(busy.events, surface.nodes, measurement, 19169, &selection);
      CompactionDeps busy_deps = deps;
      busy_deps.read_events = [&busy](std::vector<Json>* out) {
        *out = busy.events;
        return Status();
      };
      busy_deps.append = [&busy](const PendingSessionEvent& event, std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(busy.next_seq));
        envelope.emplace_back("data", event.data);
        busy.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = busy.next_seq;
        ++busy.next_seq;
        return Status();
      };
      CompactionRequest request;
      request.owner = CompactionOwner::kManual;
      request.stability = CompactionStability::kSelectedSpan;
      if (selection.has_value()) {
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(busy_deps, request, &result, &failure);
        Check(!status.ok() && failure == CompactFailure::kBusy,
              "R3 勾 遗留未闭合 start 判 busy（不是虚假成功）");
        Check(status.message().find("compaction lock is already active") != std::string::npos,
              "busy 文本逐字照抄原版（region.ts:316-319）");
        std::printf("      msg=%s\n", status.message().c_str());
      }
    }

    // ---- 8.3 end 写失败 -> 故意留孤儿 start（可检测）----
    {
      Journal crash = journal;
      crash.fail_end = true;
      CompactionDeps crash_deps = deps;
      crash_deps.read_events = [&crash](std::vector<Json>* out) {
        *out = crash.events;
        return Status();
      };
      crash_deps.append = [&crash](const PendingSessionEvent& event, std::int64_t* seq_out) {
        if (crash.fail_end && event.type == "compaction/end") {
          return Status::Error(dsh::ErrorCode::kIo, "disk full");
        }
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(crash.next_seq));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        crash.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = crash.next_seq;
        ++crash.next_seq;
        return Status();
      };
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(crash.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(crash.events, surface.nodes, measurement, 19169, &selection);
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kManual;
        request.stability = CompactionStability::kSelectedSpan;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(crash_deps, request, &result, &failure);
        Check(!status.ok() && failure == CompactFailure::kCommit,
              "end 写失败 -> 失败码 commit");
        // 原版手动路径的文案刻意是通用的（region.ts:280-285 的 'manual compaction did
        // not commit cleanly'，孤儿细节在 cause 里）；这里断言「码正确 + 孤儿可检测」。
        Check(status.message() == "manual compaction did not commit cleanly",
              "手动路径文案逐字照抄原版（region.ts:280-285）");
        std::printf("      msg=%s\n", status.message().c_str());
        // 孤儿 start 必须真的在日志里，且下一次压缩判 busy
        CompactionEntryState entry;
        dsh::InspectCompactionEntryState(crash.events, &entry);
        Check(!dsh::AssertNoActiveCompaction(entry, "compaction").ok(),
              "R3 勾 孤儿 start 让下一次压缩判 busy（不留虚假成功）");
      }
    }

    // ---- 8.5 自动路径（开着的 turn）下 end 写失败 -> 错误文本直接说孤儿 start ----
    {
      Journal crash = journal;
      crash.fail_end = true;
      // 自动路径要求有一个开着的 turn（region.ts:198-201）。
      JsonObject turn_start;
      turn_start.emplace_back("type", Json(std::string("turn/start")));
      turn_start.emplace_back("seq", Json(crash.next_seq));
      turn_start.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
      turn_start.emplace_back("data", Obj({{"turn", Json(static_cast<std::int64_t>(1))}}));
      crash.events.push_back(Json(std::move(turn_start)));
      ++crash.next_seq;
      CompactionDeps crash_deps = deps;
      crash_deps.read_events = [&crash](std::vector<Json>* out) {
        *out = crash.events;
        return Status();
      };
      crash_deps.append = [&crash](const PendingSessionEvent& event, std::int64_t* seq_out) {
        if (crash.fail_end && event.type == "compaction/end") {
          return Status::Error(dsh::ErrorCode::kIo, "disk full");
        }
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(crash.next_seq));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        crash.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = crash.next_seq;
        ++crash.next_seq;
        return Status();
      };
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(crash.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(crash.events, surface.nodes, measurement, 19169, &selection);
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kCurrentTurn;
        request.stability = CompactionStability::kWholeSurface;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(crash_deps, request, &result, &failure);
        Check(!status.ok() &&
                  status.message().find("orphan compaction/start") != std::string::npos,
              "R3 勾 自动路径 end 写失败 -> 文本明确说留了孤儿 start（可检测）");
        std::printf("      msg=%s\n", status.message().c_str());
      }
      // 自动路径 owner 数字来自日志里开着的 turn/start。
      CompactionEntryState entry;
      dsh::InspectCompactionEntryState(crash.events, &entry);
      Check(entry.open_turn.has_value() && *entry.open_turn == 1,
            "自动路径从 turn/start 取出 owner turn=1（region.ts:587-594）");
    }

    // ---- 8.4 摘要失败 -> summary 失败码 + end 带 error ----
    {
      Journal boom = journal;
      boom.fail_summary = true;
      CompactionDeps boom_deps = deps;
      boom_deps.read_events = [&boom](std::vector<Json>* out) {
        *out = boom.events;
        return Status();
      };
      boom_deps.append = [&boom](const PendingSessionEvent& event, std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(boom.next_seq));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        boom.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = boom.next_seq;
        ++boom.next_seq;
        return Status();
      };
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(boom.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(boom.events, surface.nodes, measurement, 19169, &selection);
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kManual;
        request.stability = CompactionStability::kSelectedSpan;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(boom_deps, request, &result, &failure);
        Check(!status.ok() && failure == CompactFailure::kSummary,
              "摘要失败 -> 失败码 summary");
        // end 必须带 error 字段（types.ts:72）
        bool found_error_end = false;
        for (const Json& env : boom.events) {
          if (env.get_string("type") != "compaction/end") continue;
          const Json* data = env.find("data");
          if (data != nullptr && data->find("error") != nullptr) found_error_end = true;
        }
        Check(found_error_end, "R3 勾 失败的 end 带 error 字段");
      }
    }

    // ---- 8.6 摘要被 token 上限截断 -> 硬失败，不写摘要 ----
    //
    // 原版 summarizer.ts:196-211 finishError 的 max-tokens 分支：被截断的
    // checkpoint 是不完整的，必须当失败丢出。本段靠三个断言钉死它：
    //   ① 事务失败且失败码是 summary（与摘要调用失败同一档）；
    //   ② 本次事务**没有**新增 compaction/summary、**没有**新增 replace；
    //   ③ 新增的恰好是一条带 error 的 compaction/end（锁已释放）。
    //
    // 每个用例都从**干净日志**起算：8.1 的成功事务已经在 journal 里留下
    // 1 条 compaction/summary 与 1 条 replace，直接复用 journal 会把它们
    // 数成「本次写进去的」，断言就永远错。
    {
      Journal trunc;
      trunc.events = BuildLongConversation(200, true);
      trunc.next_seq = static_cast<std::int64_t>(trunc.events.size());
      trunc.summary_finish_reason = "max-tokens";
      CompactionDeps trunc_deps = deps;
      {
        // 覆盖摘要桩的终止原因：基础桩按引用捕获外层 journal，只改自己那份拷贝
        // 不会生效（见 8.1 处的注释）。
        auto base_summarize = trunc_deps.summarize;
        trunc_deps.summarize = [base_summarize](const JsonArray& messages, const Json* tools,
                                        std::int64_t max_tokens, SummaryRecord* out) -> Status {
          const Status st = base_summarize(messages, tools, max_tokens, out);
          if (st.ok() && out != nullptr) out->finish_reason = "max-tokens";
          return st;
        };
      }
      trunc_deps.read_events = [&trunc](std::vector<Json>* out) {
        *out = trunc.events;
        return Status();
      };
      trunc_deps.append = [&trunc](const PendingSessionEvent& event, std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(trunc.next_seq));
        envelope.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL + trunc.next_seq)));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        trunc.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = trunc.next_seq;
        ++trunc.next_seq;
        return Status();
      };
      const std::size_t before_count = trunc.events.size();
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(trunc.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(trunc.events, surface.nodes, measurement, 19169, &selection);
      Check(selection.has_value(), "8.6 前提：能选出可压区间");
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kManual;
        request.stability = CompactionStability::kSelectedSpan;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(trunc_deps, request, &result, &failure);
        std::printf("      msg=%s\n", status.message().c_str());
        Check(!status.ok(), "8.6 勾 截断的摘要必须使事务失败（不能当成功接受）");
        Check(failure == CompactFailure::kSummary,
              "8.6 勾 失败码是 summary（与摘要调用失败同一档）");
        int summary_events = 0;
        int replace_events = 0;
        int end_with_error = 0;
        for (std::size_t i = before_count; i < trunc.events.size(); ++i) {
          const Json& env = trunc.events[i];
          const std::string type = env.get_string("type");
          if (type == "compaction/summary") ++summary_events;
          const Json* op = env.find("surfaceOp");
          if (type == "user/message" && op != nullptr && op->is_object() &&
              op->get_string("op") == "replace") {
            ++replace_events;
          }
          if (type == "compaction/end") {
            const Json* data = env.find("data");
            if (data != nullptr && data->find("error") != nullptr) ++end_with_error;
          }
        }
        Check(summary_events == 0,
              "8.6 勾 本次事务没写 compaction/summary（半截摘要没落盘），实测 " +
                  std::to_string(summary_events) + " 条");
        Check(replace_events == 0,
              "8.6 勾 本次事务没写 replace（surface 未被改写），实测 " +
                  std::to_string(replace_events) + " 条");
        Check(end_with_error == 1,
              "8.6 勾 恰好一条带 error 的 compaction/end（锁已释放），实测 " +
                  std::to_string(end_with_error) + " 条");
        Check(trunc.events.size() == before_count + 2,
              "8.6 勾 净新增恰好 2 条（compaction/start + compaction/end），实测 " +
                  std::to_string(trunc.events.size() - before_count) + " 条");
      }
    }

    // ---- 8.7 摘要没有结束原因 -> 同样硬失败（「不知道怎么结束」不等于正常）----
    //
    // 口径说明（实测踩到过）：手动路径的对外文案**故意通用**——
    // 原版 region.ts:279-299 throwManualFailure 对任何非 commit / 非
    // SurfaceChanged 的失败一律抛 'manual compaction could not produce a
    // smaller summary'，真正原因挂在 cause 上。所以这里不能断言「文案里有
    // without a finish reason」，只能断言：失败 + summary 码 + 没写摘要。
    // 精确文案由自动路径的 8.8 / 8.9 两条断言保证（原版 region.ts:262-265：
    // 自动路径原样上报原始错误，手动路径才包成固定文案）。
    {
      Journal silent;
      silent.events = BuildLongConversation(200, true);
      silent.next_seq = static_cast<std::int64_t>(silent.events.size());
      silent.summary_finish_reason.clear();
      CompactionDeps silent_deps = deps;
      {
        // 覆盖摘要桩的终止原因：基础桩按引用捕获外层 journal，只改自己那份拷贝
        // 不会生效（见 8.1 处的注释）。
        auto base_summarize = silent_deps.summarize;
        silent_deps.summarize = [base_summarize](const JsonArray& messages, const Json* tools,
                                        std::int64_t max_tokens, SummaryRecord* out) -> Status {
          const Status st = base_summarize(messages, tools, max_tokens, out);
          if (st.ok() && out != nullptr) out->finish_reason = "";
          return st;
        };
      }
      silent_deps.read_events = [&silent](std::vector<Json>* out) {
        *out = silent.events;
        return Status();
      };
      silent_deps.append = [&silent](const PendingSessionEvent& event, std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(silent.next_seq));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        silent.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = silent.next_seq;
        ++silent.next_seq;
        return Status();
      };
      const std::size_t before_count = silent.events.size();
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(silent.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      dsh::SelectCompactableRange(silent.events, surface.nodes, measurement, 19169, &selection);
      Check(selection.has_value(), "8.7 前提：能选出可压区间");
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kManual;
        request.stability = CompactionStability::kSelectedSpan;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status = dsh::RunCompactionTransaction(silent_deps, request, &result, &failure);
        std::printf("      msg=%s\n", status.message().c_str());
        Check(!status.ok(), "8.7 勾 无结束原因的摘要不能当正常结果");
        Check(failure == CompactFailure::kSummary,
              "8.7 勾 失败码是 summary（与截断同一档）");
        int summary_events = 0;
        for (std::size_t i = before_count; i < silent.events.size(); ++i) {
          if (silent.events[i].get_string("type") == "compaction/summary") ++summary_events;
        }
        Check(summary_events == 0,
              "8.7 勾 无结束原因时也没写 compaction/summary，实测 " +
                  std::to_string(summary_events) + " 条");
      }
    }

    // ---- 8.8 自动路径把原因原样上报（手动路径的文案是故意通用的）----
    //
    // region.ts:262-265：失败时手动路径走 throwManualFailure（四类固定文案），
    // 自动路径则 `throw failure.error` —— 原始错误**原样**上报。
    // 所以「被截断」的精确文本只能在自动路径上被观察到，
    // 这也是下面两条断言只能放这里的原因。
    {
      Journal auto_trunc;
      auto_trunc.events = BuildLongConversation(200, true);
      auto_trunc.next_seq = static_cast<std::int64_t>(auto_trunc.events.size());
      auto_trunc.summary_finish_reason = "max-tokens";
      // 自动路径要求嵌在一个开着的 turn 里（region.ts:198-201）。
      JsonObject turn_start;
      turn_start.emplace_back("type", Json(std::string("turn/start")));
      turn_start.emplace_back("seq", Json(auto_trunc.next_seq));
      turn_start.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
      turn_start.emplace_back("data", Obj({{"turn", Json(static_cast<std::int64_t>(1))}}));
      auto_trunc.events.push_back(Json(std::move(turn_start)));
      ++auto_trunc.next_seq;
      CompactionDeps auto_deps = deps;
      {
        // 覆盖摘要桩的终止原因：基础桩按引用捕获外层 journal，只改自己那份拷贝
        // 不会生效（见 8.1 处的注释）。
        auto base_summarize = auto_deps.summarize;
        auto_deps.summarize = [base_summarize](const JsonArray& messages, const Json* tools,
                                        std::int64_t max_tokens, SummaryRecord* out) -> Status {
          const Status st = base_summarize(messages, tools, max_tokens, out);
          if (st.ok() && out != nullptr) out->finish_reason = "max-tokens";
          return st;
        };
      }
      auto_deps.read_events = [&auto_trunc](std::vector<Json>* out) {
        *out = auto_trunc.events;
        return Status();
      };
      auto_deps.append = [&auto_trunc](const PendingSessionEvent& event, std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(auto_trunc.next_seq));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        auto_trunc.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = auto_trunc.next_seq;
        ++auto_trunc.next_seq;
        return Status();
      };
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(auto_trunc.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      // retain=0：让区间延伸到表面尾。task-123 修掉整表面分支的比较口径之前，
      // 这里必须 retain=0 才能看到真正的截断文本（否则会被伪 "surface changed" 盖住）；
      // 现在已修，本段保留 retain=0 只是为了让本用例聚焦「截断」，
      // 「区间没吃到表尾」的正常放行由 8.10.1 单独覆盖。
      dsh::SelectCompactableRange(auto_trunc.events, surface.nodes, measurement, 0,
                                  &selection);
      if (selection.has_value()) {
        // task-123 已修：AssertStable 的整表面分支改为「整表逐项深等」
        // （原版 region.ts:436-439 的 isDeepStrictEqual(current.nodes, ...)），
        // 不再拿 span 末端下标当整表长度。所以这里现在能断言**精确文案**。
        std::printf("      sel start=%lld end=%lld startIdx=%zu endIdx=%zu nodes=%zu\n",
                    static_cast<long long>(selection->start),
                    static_cast<long long>(selection->end), selection->start_idx,
                    selection->end_idx, surface.nodes.size());
        const std::size_t before_count = auto_trunc.events.size();
        CompactionRequest request;
        request.owner = CompactionOwner::kCurrentTurn;
        request.stability = CompactionStability::kWholeSurface;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status =
            dsh::RunCompactionTransaction(auto_deps, request, &result, &failure);
        std::printf("      msg=%s\n", status.message().c_str());
        Check(!status.ok(), "8.8 勾 自动路径也拒绝被截断的摘要");
        int summary_events = 0;
        for (std::size_t i = before_count; i < auto_trunc.events.size(); ++i) {
          if (auto_trunc.events[i].get_string("type") == "compaction/summary") ++summary_events;
        }
        Check(summary_events == 0,
              "8.8 勾 自动路径也没把半截摘要写进日志，实测 " +
                  std::to_string(summary_events) + " 条");
        // 精确文案（task-123 修掉整表面口径后收紧为逐字断言）。
        Check(status.message() ==
                  "summarization truncated at the token cap (incomplete checkpoint)",
              "8.8 勾 截断文本逐字照抄原版（summarizer.ts:204），实测「" +
                  status.message() + "」");
      }
    }

    // ---- 8.9 自动路径：「没结束原因」的文本也原样上报 ----
    {
      Journal auto_silent;
      auto_silent.events = BuildLongConversation(200, true);
      auto_silent.next_seq = static_cast<std::int64_t>(auto_silent.events.size());
      auto_silent.summary_finish_reason.clear();
      JsonObject turn_start;
      turn_start.emplace_back("type", Json(std::string("turn/start")));
      turn_start.emplace_back("seq", Json(auto_silent.next_seq));
      turn_start.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
      turn_start.emplace_back("data", Obj({{"turn", Json(static_cast<std::int64_t>(1))}}));
      auto_silent.events.push_back(Json(std::move(turn_start)));
      ++auto_silent.next_seq;
      CompactionDeps auto_deps = deps;
      {
        // 覆盖摘要桩的终止原因：基础桩按引用捕获外层 journal，只改自己那份拷贝
        // 不会生效（见 8.1 处的注释）。
        auto base_summarize = auto_deps.summarize;
        auto_deps.summarize = [base_summarize](const JsonArray& messages, const Json* tools,
                                        std::int64_t max_tokens, SummaryRecord* out) -> Status {
          const Status st = base_summarize(messages, tools, max_tokens, out);
          if (st.ok() && out != nullptr) out->finish_reason = "";
          return st;
        };
      }
      auto_deps.read_events = [&auto_silent](std::vector<Json>* out) {
        *out = auto_silent.events;
        return Status();
      };
      auto_deps.append = [&auto_silent](const PendingSessionEvent& event, std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(auto_silent.next_seq));
        envelope.emplace_back("data", event.data);
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        auto_silent.events.push_back(Json(std::move(envelope)));
        if (seq_out != nullptr) *seq_out = auto_silent.next_seq;
        ++auto_silent.next_seq;
        return Status();
      };
      SurfaceFoldResult surface;
      TokenMeasurement measurement;
      FoldAndMeasure(auto_silent.events, &surface, &measurement);
      std::optional<SurfaceSelection> selection;
      // retain=0：同 8.8，本用例聚焦「无结束原因」；区间没吃到表尾的正常放行见 8.10.1。
      dsh::SelectCompactableRange(auto_silent.events, surface.nodes, measurement, 0,
                                  &selection);
      if (selection.has_value()) {
        CompactionRequest request;
        request.owner = CompactionOwner::kCurrentTurn;
        request.stability = CompactionStability::kWholeSurface;
        request.start = selection->start;
        request.end = selection->end;
        CompactionResult result;
        CompactFailure failure = CompactFailure::kNone;
        const Status status =
            dsh::RunCompactionTransaction(auto_deps, request, &result, &failure);
        std::printf("      msg=%s\n", status.message().c_str());
        Check(!status.ok(), "8.9 勾 无结束原因在自动路径也被拒");
        // 精确文案（task-123 修掉整表面口径后收紧为逐字断言）。
        Check(status.message() ==
                  "summarization ended without a finish reason (cannot prove the checkpoint is "
                  "complete)",
              "8.9 勾 无结束原因文本逐字照抄原版（summarizer.ts:196-211），实测「" +
                  status.message() + "」");
      }
    }

    // ---- 8.10 整表面口径（task-123）：区间没吃到表尾时必须放行 ----
    //
    // 原版 region.ts:436-439 的判据是「整张计价节点表与快照深等」；
    // 修复前本内核拿「start_idx + span 长度」（= span 末端下标）去比「整表长度」，
    // 只要区间没吃到表尾就必判 "session surface changed"，把真实失败原因盖掉。
    // 本段三条断言：
    //   ① 自动路径 + 区间没吃到表尾 + 摘要正常 -> 事务**成功**（不再误判）；
    //   ② 摘要期间 surface 真的变长（追加一条表面事件）-> 仍能检出；
    //   ③ 摘要期间 surface 被原地改写（长度不变、价变了）-> 仍能检出。
    {
      // 摘要返回前对日志做的事（模拟异步摘要窗口里的并发修改）。
      enum class Tweak { kNone, kAppendSurface, kRewriteInPlace };
      // 每个用例一份独立日志 + 独立 deps（桩必须绑定到自己的日志）。
      const auto make_deps_for = [](Journal* j, const Tweak* tweak) {
        CompactionDeps d;
        d.read_events = [j](std::vector<Json>* out) {
          *out = j->events;
          return Status();
        };
        d.append = [j](const PendingSessionEvent& event, std::int64_t* seq_out) {
          JsonObject envelope;
          envelope.emplace_back("type", Json(event.type));
          envelope.emplace_back("seq", Json(j->next_seq));
          envelope.emplace_back("time",
                                Json(static_cast<std::int64_t>(1700000000000LL + j->next_seq)));
          if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
          if (!event.source_event_seqs.is_null()) {
            envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
          }
          envelope.emplace_back("data", event.data);
          j->events.push_back(Json(std::move(envelope)));
          j->order.emplace_back(event.type, j->next_seq);
          if (seq_out != nullptr) *seq_out = j->next_seq;
          ++j->next_seq;
          return Status();
        };
        d.summarize = [j, tweak](const JsonArray& messages, const Json*,
                                 std::int64_t max_tokens, SummaryRecord* out) {
          (void)max_tokens;
          if (*tweak == Tweak::kAppendSurface) {
            // 追加一条**表面**事件：整表变长。
            j->events.push_back(Event("user/message", j->next_seq, UserMessage("并发追加的问题")));
            ++j->next_seq;
          } else if (*tweak == Tweak::kRewriteInPlace) {
            // 原地改写**表尾的表面事件**：节点数与 seq 都不变，只有价变了。
            // 不能改 events.back()（那可能是 turn/start，改掉会让整表变长）。
            for (std::size_t i = j->events.size(); i > 0; --i) {
              const Json& candidate = j->events[i - 1];
              if (candidate.get_string("type") != "assistant/message") continue;
              const std::int64_t tail_seq = candidate.get_int64("seq", 0);
              j->events[i - 1] =
                  Event("assistant/message", tail_seq,
                        AssistantMessage(JsonArray{TextBlock(std::string(4000, 'z'))}));
              break;
            }
          }
          out->summary = JsonArray{TextBlock(std::string(200, 'y'))};
          out->raw_output = JsonArray{TextBlock(std::string(220, 'y'))};
          out->llm_stream_call = true;
          out->provider = "deepseek-official";
          out->model = "deepseek-v4.1-flash";
          out->finish_reason = "stop";
          if (messages.empty()) {
            return Status::Error(dsh::ErrorCode::kArgumentsInvalid, "no replay messages");
          }
          return Status();
        };
        d.recover = [](const std::string&, const std::vector<std::int64_t>&) { return false; };
        return d;
      };

      // 造一份「有开着的 turn」的自动路径日志（region.ts:198-201 要求）。
      const auto make_auto_journal = [](Journal* j) {
        j->events = BuildLongConversation(200, true);
        j->next_seq = static_cast<std::int64_t>(j->events.size());
        JsonObject turn_start;
        turn_start.emplace_back("type", Json(std::string("turn/start")));
        turn_start.emplace_back("seq", Json(j->next_seq));
        turn_start.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
        turn_start.emplace_back("data", Obj({{"turn", Json(static_cast<std::int64_t>(1))}}));
        j->events.push_back(Json(std::move(turn_start)));
        ++j->next_seq;
      };

      // ---- 8.10.1 区间没吃到表尾 -> 必须成功 ----
      {
        Journal ok_journal;
        make_auto_journal(&ok_journal);
        SurfaceFoldResult surface;
        TokenMeasurement measurement;
        FoldAndMeasure(ok_journal.events, &surface, &measurement);
        std::optional<SurfaceSelection> selection;
        // retain=19169（缺省值）：保留尾，区间**故意**不吃到表尾。
        dsh::SelectCompactableRange(ok_journal.events, surface.nodes, measurement, 19169,
                                    &selection);
        Check(selection.has_value(), "8.10.1 前提：选出可压区间");
        if (selection.has_value()) {
          const std::size_t nodes = measurement.nodes.size();
          std::printf("      sel start=%lld end=%lld startIdx=%zu endIdx=%zu nodes=%zu\n",
                      static_cast<long long>(selection->start),
                      static_cast<long long>(selection->end), selection->start_idx,
                      selection->end_idx, nodes);
          // 前提必须是「区间没吃到表尾」，否则这条断言没有意义。
          Check(selection->end_idx + 1 < nodes,
                "8.10.1 前提：选中区间没吃到表尾（endIdx+1 < nodes，实测 " +
                    std::to_string(selection->end_idx + 1) + " < " + std::to_string(nodes) + "）");
          const Tweak none = Tweak::kNone;
          const CompactionDeps ok_deps = make_deps_for(&ok_journal, &none);
          CompactionRequest request;
          request.owner = CompactionOwner::kCurrentTurn;
          request.stability = CompactionStability::kWholeSurface;
          request.start = selection->start;
          request.end = selection->end;
          CompactionResult result;
          CompactFailure failure = CompactFailure::kNone;
          const Status status =
              dsh::RunCompactionTransaction(ok_deps, request, &result, &failure);
          std::printf("      status=%s\n",
                      status.ok() ? "ok" : status.message().c_str());
          Check(status.ok(), "8.10.1 勾 区间没吃到表尾时整表面口径放行（不再误判 surface changed）");
          Check(failure == CompactFailure::kNone, "8.10.1 勾 成功时无失败码");
          Check(ok_journal.order.size() == 4,
                "8.10.1 勾 恰好 4 条事件（start/summary/replace/end），实测 " +
                    std::to_string(ok_journal.order.size()) + " 条");
        }
      }

      // ---- 8.10.2 surface 真的变长 -> 必须检出 ----
      {
        Journal grew;
        make_auto_journal(&grew);
        SurfaceFoldResult surface;
        TokenMeasurement measurement;
        FoldAndMeasure(grew.events, &surface, &measurement);
        std::optional<SurfaceSelection> selection;
        dsh::SelectCompactableRange(grew.events, surface.nodes, measurement, 19169, &selection);
        if (selection.has_value()) {
          const Tweak append_surface = Tweak::kAppendSurface;
          const CompactionDeps grew_deps = make_deps_for(&grew, &append_surface);
          CompactionRequest request;
          request.owner = CompactionOwner::kCurrentTurn;
          request.stability = CompactionStability::kWholeSurface;
          request.start = selection->start;
          request.end = selection->end;
          CompactionResult result;
          CompactFailure failure = CompactFailure::kNone;
          const Status status =
              dsh::RunCompactionTransaction(grew_deps, request, &result, &failure);
          std::printf("      msg=%s\n", status.message().c_str());
          Check(!status.ok(), "8.10.2 勾 surface 变长时整表面口径仍拒绝");
          Check(status.message() == "compaction: session surface changed during summarization",
                "8.10.2 勾 文案逐字照抄原版（region.ts:438）");
          int summary_events = 0;
          for (const Json& env : grew.events) {
            if (env.get_string("type") == "compaction/summary") ++summary_events;
          }
          Check(summary_events == 0, "8.10.2 勾 未把摘要写进日志，实测 " +
                                         std::to_string(summary_events) + " 条");
        }
      }

      // ---- 8.10.3 surface 原地改写（长度不变、价变了）-> 必须检出 ----
      {
        Journal rewritten;
        make_auto_journal(&rewritten);
        SurfaceFoldResult surface;
        TokenMeasurement measurement;
        FoldAndMeasure(rewritten.events, &surface, &measurement);
        const std::size_t nodes_before = measurement.nodes.size();
        std::optional<SurfaceSelection> selection;
        dsh::SelectCompactableRange(rewritten.events, surface.nodes, measurement, 19169,
                                    &selection);
        if (selection.has_value()) {
          const Tweak rewrite = Tweak::kRewriteInPlace;
          const CompactionDeps rewrite_deps = make_deps_for(&rewritten, &rewrite);
          CompactionRequest request;
          request.owner = CompactionOwner::kCurrentTurn;
          request.stability = CompactionStability::kWholeSurface;
          request.start = selection->start;
          request.end = selection->end;
          CompactionResult result;
          CompactFailure failure = CompactFailure::kNone;
          const Status status =
              dsh::RunCompactionTransaction(rewrite_deps, request, &result, &failure);
          std::printf("      msg=%s\n", status.message().c_str());
          Check(!status.ok(), "8.10.3 勾 原地改写（长度不变）时整表面口径仍拒绝");
          Check(status.message() == "compaction: session surface changed during summarization",
                "8.10.3 勾 文案逐字照抄原版（region.ts:438）");
          // 确认这条用例的前提：节点数没变（否则测的是长度分支）。
          SurfaceFoldResult after;
          TokenMeasurement after_measure;
          const bool remeasured = FoldAndMeasure(rewritten.events, &after, &after_measure).ok();
          Check(remeasured && after_measure.nodes.size() == nodes_before,
                "8.10.3 前提：改写前后节点数不变（实测 " +
                    std::to_string(after_measure.nodes.size()) + " vs " +
                    std::to_string(nodes_before) + "）");
        }
      }
    }
  }

  // ================================================================ 9 摘要框架逐字
  Section("9 摘要框架：标签/前言逐字（summarizer.ts:22-23,70-71,188-194）");
  {
    Check(std::string(dsh::kSummaryOpenTag) == "<compacted-summary>", "开标签逐字");
    Check(std::string(dsh::kSummaryCloseTag) == "</compacted-summary>", "闭标签逐字");
    Check(std::string(dsh::kCheckpointPreamble).find(
              "Treat the captured context as established background") != std::string::npos,
          "前言含原版关键句");
    JsonArray summary{TextBlock("## Primary Request and Intent\n- x")};
    const JsonArray framed = dsh::FrameSummary(summary);
    Check(framed.size() == 3, "框架后 = 前言块 + 摘要块 + 闭标签块");
    if (framed.size() == 3) {
      const std::string head = framed[0].get_string("text");
      Check(head.compare(0, std::string(dsh::kCheckpointPreamble).size(),
                         dsh::kCheckpointPreamble) == 0,
            "首块以原版前言逐字开头");
      Check(head.size() >= 2 && head.compare(head.size() - std::string(dsh::kSummaryOpenTag).size(),
                                             std::string(dsh::kSummaryOpenTag).size(),
                                             dsh::kSummaryOpenTag) == 0,
            "首块以开标签结尾");
      Check(framed[2].get_string("text") == dsh::kSummaryCloseTag, "末块就是闭标签");
    }
    // 指令正文关键段落逐字
    const std::string instruction = dsh::kCompactionInstruction;
    Check(instruction.find("## Primary Request and Intent") != std::string::npos &&
              instruction.find("## Critical Context") != std::string::npos &&
              instruction.find("Do NOT mention this summarization request") != std::string::npos,
          "指令含八个 section 与关键规则");
    // 收缩校验：摘要必须真的更小
    SurfaceSelection selection;
    selection.start = 1;
    selection.end = 2;
    selection.shadowed_seqs = {1, 2};
    const Status smaller = dsh::AssertSummarySmaller(framed, 100000);
    Check(smaller.ok(), "摘要价远小于被遮蔽价 -> 通过");
    const Status not_smaller = dsh::AssertSummarySmaller(framed, 1);
    Check(!not_smaller.ok() &&
              not_smaller.message().find("summary is not smaller than the shadowed content") !=
                  std::string::npos,
          "摘要价 >= 被遮蔽价 -> 拒绝（region.ts:419-421 逐字）");
    std::printf("      msg=%s\n", not_smaller.message().c_str());
  }

  // ================================================================ 10 落盘端到端
  Section("10 落盘端到端：真 SessionStore（JSONL）写 4 条事件 -> 重读 -> 上下文真的变小");
  {
    namespace fs = std::filesystem;
    const std::string home = "/data/local/tmp/compaction_probe_home";
    std::error_code ec;
    fs::remove_all(home, ec);
    fs::create_directories(home, ec);
    Check(!ec, "临时 home 目录可创建（" + home + "）");

    dsh::SessionStore store(home);
    const std::string session_id = "session-compaction-probe";
    // 会话头（原版 JSONL 首行）；EnsureHeader 只在文件不存在/为空时写。
    {
      dsh::SessionHeader header;
      header.version = dsh::kSessionFormatVersion;
      header.id = session_id;
      header.created_at = 1700000000000LL;
      header.cwd = "/data/local/tmp";
      const Status status = store.EnsureHeader(session_id, header);
      Check(status.ok(), "写会话头成功");
    }
    std::vector<Json> seeded = BuildLongConversation(200, true);
    std::size_t appended = 0;
    for (const Json& event : seeded) {
      if (store.Append(session_id, event).ok()) ++appended;
    }
    Check(appended == seeded.size(), "逐条 Append 全部成功（" +
                                          std::to_string(appended) + "/" +
                                          std::to_string(seeded.size()) + "）");

    std::vector<Json> reloaded;
    std::size_t bad_lines = 0;
    Check(store.ReadAll(session_id, &reloaded, &bad_lines).ok(), "从磁盘读回成功");
    Check(bad_lines == 0, "没有坏行（实测 " + std::to_string(bad_lines) + "）");
    Check(reloaded.size() == seeded.size(), "读回事件数 = 写入数（" +
                                                std::to_string(reloaded.size()) + " vs " +
                                                std::to_string(seeded.size()) + "）");

    SurfaceFoldResult before;
    TokenMeasurement before_measure;
    Check(FoldAndMeasure(reloaded, &before, &before_measure).ok(), "磁盘日志折叠+计价成功");
    std::optional<SurfaceSelection> selection;
    Check(dsh::SelectCompactableRange(reloaded, before.nodes, before_measure, 0, &selection).ok() &&
              selection.has_value(),
          "手动路径（retainTokens=0）选出区间");

    if (selection.has_value()) {
      // 依赖全部指向真 store：读=ReadAll、追加=Append（seq 由调用点给，与 engine 一致）。
      std::int64_t next_seq = static_cast<std::int64_t>(reloaded.size());
      CompactionDeps deps;
      deps.read_events = [&store, &session_id](std::vector<Json>* out) {
        return store.ReadAll(session_id, out);
      };
      deps.append = [&store, &session_id, &next_seq](const PendingSessionEvent& event,
                                                    std::int64_t* seq_out) {
        JsonObject envelope;
        envelope.emplace_back("type", Json(event.type));
        envelope.emplace_back("seq", Json(next_seq));
        envelope.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL + next_seq)));
        if (!event.surface_op.is_null()) envelope.emplace_back("surfaceOp", event.surface_op);
        if (!event.source_event_seqs.is_null()) {
          envelope.emplace_back("sourceEventSeqs", event.source_event_seqs);
        }
        envelope.emplace_back("data", event.data);
        const Status status = store.Append(session_id, Json(std::move(envelope)));
        if (!status.ok()) return status;
        if (seq_out != nullptr) *seq_out = next_seq;
        ++next_seq;
        return Status();
      };
      deps.summarize = [](const JsonArray& messages, const Json* tools, std::int64_t max_tokens,
                          SummaryRecord* out) {
        // 真实摘要价远小于被遮蔽价：这里按「回放输入字符数/10」造一份文本。
        std::size_t chars = 0;
        for (const Json& message : messages) chars += message.dump().size();
        if (tools != nullptr) chars += tools->dump().size();
        out->summary = JsonArray{TextBlock(std::string(std::max<std::size_t>(200, chars / 10), 'z'))};
        out->raw_output = JsonArray{TextBlock(std::string(std::max<std::size_t>(220, chars / 10), 'z'))};
        out->llm_stream_call = true;
        out->provider = "deepseek-official";
        out->model = "deepseek-v4.1-flash";
        out->max_tokens = max_tokens;
        out->finish_reason = "stop";
        return Status();
      };
      CompactionRequest request;
      request.owner = CompactionOwner::kManual;
      request.stability = CompactionStability::kSelectedSpan;
      request.start = selection->start;
      request.end = selection->end;
      CompactionResult result;
      CompactFailure failure = CompactFailure::kNone;
      const Status status = dsh::RunCompactionTransaction(deps, request, &result, &failure);
      Check(status.ok(), "落盘事务成功");
      if (!status.ok()) std::printf("      msg=%s\n", status.message().c_str());

      // 重读磁盘：4 条新事件 + 折叠后上下文变小。
      std::vector<Json> after_events;
      Check(store.ReadAll(session_id, &after_events, &bad_lines).ok(), "事务后重读磁盘成功");
      Check(after_events.size() == seeded.size() + 4,
            "磁盘多了恰好 4 条事件（" + std::to_string(after_events.size()) + " vs " +
                std::to_string(seeded.size() + 4) + "）");
      SurfaceFoldResult after;
      TokenMeasurement after_measure;
      Check(FoldAndMeasure(after_events, &after, &after_measure).ok(), "事务后折叠+计价成功");
      std::printf("      磁盘 before=%.0f after=%.0f\n", before_measure.total_tokens,
                  after_measure.total_tokens);
      Check(after_measure.total_tokens < before_measure.total_tokens,
            "R1 勾 从磁盘重放后上下文真的变小");
      std::vector<bool> cuts;
      Check(dsh::BuildToolPairingCuts(after_events, after.nodes, &cuts).ok() && cuts.back(),
            "R4 勾 从磁盘重放后工具配对完整");
      // 磁盘上的 replace 行必须有 surfaceOp 与 sourceEventSeqs（可审计）
      const Json& replace = after_events[static_cast<std::size_t>(result.summary_seq + 1)];
      Check(replace.get_string("type") == "user/message" &&
                replace.find("surfaceOp") != nullptr &&
                replace.find("sourceEventSeqs") != nullptr,
            "R3 勾 磁盘上的 replace 行带 surfaceOp + sourceEventSeqs（可审计）");
    }

    // ---- 磁盘日志在 start 与 end 之间崩掉：重读后必须是 busy（可检测）----
    {
      // 手工写一个未闭合 start（模拟进程在 summary 网络调用中被杀）。
      const std::string crash_id = "session-compaction-crash";
      dsh::SessionHeader header;
      header.version = dsh::kSessionFormatVersion;
      header.id = crash_id;
      header.created_at = 1700000000000LL;
      header.cwd = "/data/local/tmp";
      store.EnsureHeader(crash_id, header);
      for (const Json& event : BuildLongConversation(20, false)) store.Append(crash_id, event);
      JsonObject start;
      start.emplace_back("type", Json(std::string("compaction/start")));
      start.emplace_back("seq", Json(static_cast<std::int64_t>(21)));
      start.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
      start.emplace_back("data", dsh::BuildCompactionStartData("crashed-id", "", std::nullopt));
      store.Append(crash_id, Json(std::move(start)));
      std::vector<Json> crash_events;
      Check(store.ReadAll(crash_id, &crash_events).ok(), "崩溃日志可读回");
      CompactionEntryState entry;
      Check(dsh::InspectCompactionEntryState(crash_events, &entry).ok() &&
                entry.unmatched_start_seq >= 0,
            "R3 勾 磁盘上的孤儿 start 被识别");
      Check(!dsh::AssertNoActiveCompaction(entry, "compaction").ok(),
            "R3 勾 崩溃后重读判 busy（不是虚假成功）");

      // 写一条 session/end-seed（上一生命周期边界）-> 锁应被视为陈旧而放行。
      JsonObject seed;
      seed.emplace_back("type", Json(std::string("session/end-seed")));
      seed.emplace_back("seq", Json(static_cast<std::int64_t>(22)));
      seed.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL)));
      seed.emplace_back("data", Json(JsonObject{}));
      store.Append(crash_id, Json(std::move(seed)));
      std::vector<Json> seeded_events;
      store.ReadAll(crash_id, &seeded_events);
      CompactionEntryState seeded_entry;
      dsh::InspectCompactionEntryState(seeded_events, &seeded_entry);
      Check(dsh::AssertNoActiveCompaction(seeded_entry, "compaction").ok(),
            "R3 勾 晚于孤儿 start 的 session/end-seed 让锁判为陈旧（region.ts:313-315）");
    }
    fs::remove_all(home, ec);
  }

  std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
