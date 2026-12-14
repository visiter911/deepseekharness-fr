// SPDX-License-Identifier: Apache-2.0
// src/questions/probe/answer_endpoint_probe.cc —— userQuestions/answer 的独立探针（纯逻辑层）。
//
// 验证目标（task-90）：
//   [1] continued 状态表：登记 / 查 / CAS 占坑 / 回滚 / 摘除 / 会话级与全局清空
//   [2] 答复批次校验逐条对齐原版 index.ts:180-190 的 BAD_ANSWER 判定
//   [3] 答复消息形状逐字对齐原版 index.ts:191-200（source/content 两处）
//   [4] SessionRunGate：计数语义 + 独占语义（答复侧靠它避免并发开第二个 loop）
//   [5] 分发器缺席时 answer 必须显式失败（kUnsupported），不能假装接受
//
// 为什么是独立探针：它只依赖 dsh_questions 的纯逻辑，不起 Engine、不碰网络，
// 因此在 Windows/MSVC 上就能跑；端到端（真起 Engine + 假网关 + HTTP 一元 RPC）
// 由同目录的 answer_endpoint_e2e_probe.cc 在真机上跑。
//
// 构建：同目录 build_answer_probe.bat（MSVC，只编 waterfall.cc / question_answer.cc
// 与 foundation 的 json/status/bytes）。
// 运行：src\questions\probe\build_answer_probe.bat && src\questions\probe\answer_endpoint_probe.exe
#include <cstdio>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/questions/question_answer.h"
#include "dsh/questions/waterfall.h"

namespace {

int g_failures = 0;

void Check(bool cond, const std::string& what) {
  std::printf("%s %s\n", cond ? "PASS" : "FAIL", what.c_str());
  if (!cond) ++g_failures;
}

dsh::questions::QuestionItem MakeQuestion(const std::string& id, const std::string& text,
                                          const std::vector<std::string>& labels,
                                          bool multi = false) {
  dsh::questions::QuestionItem item;
  item.id = id;
  item.question = text;
  item.header = "标题";
  for (const std::string& label : labels) {
    dsh::questions::QuestionOption option;
    option.label = label;
    option.description = "";
    item.options.push_back(std::move(option));
  }
  item.multi_select = multi;
  return item;
}

dsh::Json MakeAnswer(const std::vector<std::pair<std::string, std::vector<std::string>>>& items,
                     const std::string& custom_id = std::string(),
                     const std::string& custom_text = std::string()) {
  dsh::JsonArray answers;
  for (const auto& kv : items) {
    dsh::JsonObject entry;
    entry.emplace_back("id", dsh::Json(kv.first));
    dsh::JsonArray selected;
    for (const std::string& label : kv.second) selected.emplace_back(dsh::Json(label));
    entry.emplace_back("selected", dsh::Json(std::move(selected)));
    if (kv.first == custom_id) entry.emplace_back("custom", dsh::Json(custom_text));
    answers.emplace_back(dsh::Json(dsh::JsonObject(std::move(entry))));
  }
  dsh::JsonObject out;
  out.emplace_back("answers", dsh::Json(std::move(answers)));
  return dsh::Json(dsh::JsonObject(std::move(out)));
}

/// 取 JSON 对象里某个键的直接文本（探针内部断言用）。
std::string TextOf(const dsh::Json& value) { return value.dump(); }

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  auto& hub = dsh::questions::QuestionStateHub::Instance();

  // ================================================================
  // [1] continued 状态表
  // ================================================================
  std::printf("[1] continued 状态表（原版投影 active[] 里 state=continued 的最小等价物）\n");
  hub.DropAll();
  Check(hub.EntryCount() == 0, "初始为空");
  {
    const std::vector<dsh::questions::QuestionItem> qs = {
        MakeQuestion("q1", "选哪个方案？", {"方案A", "方案B"})};
    hub.MarkContinued("session-1", "call-1", qs);
    Check(hub.EntryCount() == 1, "登记后 1 条");

    dsh::questions::ContinuedQuestion looked;
    Check(hub.Lookup("session-1", "call-1", &looked), "Lookup 命中");
    Check(looked.questions.size() == 1 && looked.questions[0].id == "q1",
          "Lookup 带回原提问（id=q1）");
    Check(!looked.replied, "新登记项 replied=false");
    // 键是 (agent, call) 复合：换一个 agentId 必须查不到。
    Check(!hub.Lookup("session-2", "call-1", &looked), "不同 agentId 不串号");

    // CAS：第一次成功，第二次失败（并发/重复作答必须只有一个赢）。
    dsh::questions::ContinuedQuestion claimed;
    Check(hub.ClaimReply("session-1", "call-1", &claimed), "ClaimReply 第一次成功");
    Check(!hub.ClaimReply("session-1", "call-1", nullptr), "ClaimReply 第二次失败（CAS）");
    Check(hub.Lookup("session-1", "call-1", &looked) && looked.replied,
          "占坑后 Lookup 可见 replied=true");
    Check(!hub.Lookup("session-2", "call-1", &looked), "占坑不影响其它 agentId");

    // 回滚：投递失败必须能退回未答复状态。
    hub.CancelReply("session-1", "call-1");
    Check(hub.ClaimReply("session-1", "call-1", nullptr), "CancelReply 后可再次占坑");

    hub.DropAnswered("session-1", "call-1");
    Check(hub.EntryCount() == 0, "DropAnswered 摘除表项");
    Check(!hub.Lookup("session-1", "call-1", &looked), "摘除后 Lookup 不再命中");

    // 幂等与空参数。
    hub.DropAnswered("session-1", "call-1");
    Check(hub.EntryCount() == 0, "重复 DropAnswered 幂等");
    hub.MarkContinued("", "call-x", qs);
    hub.MarkContinued("session-1", "", qs);
    hub.MarkContinued("session-1", "call-y", {});
    Check(hub.EntryCount() == 0, "空 agentId / 空 callId / 空提问一律不登记");

    // 覆盖语义：同一 (agent, call) 重复登记只保留一条。
    hub.MarkContinued("session-1", "call-1", qs);
    hub.MarkContinued("session-1", "call-1", qs);
    Check(hub.EntryCount() == 1, "重复登记覆盖而不是追加");

    // 会话级清理。
    hub.MarkContinued("session-1", "call-2", qs);
    hub.MarkContinued("session-2", "call-9", qs);
    Check(hub.EntryCount() == 3, "三个会话/调用各 1 条");
    hub.DropAgent("session-1");
    Check(hub.EntryCount() == 1, "DropAgent 只清该会话");
    dsh::questions::ContinuedQuestion leftover;
    Check(hub.Lookup("session-2", "call-9", &leftover), "别的会话不受影响");

    // 排队 FIFO。
    hub.DropAll();
    hub.MarkContinued("session-1", "call-1", qs);
    hub.MarkContinued("session-1", "call-2", qs);
    hub.QueueReply("session-1", "call-1", dsh::Json(std::string("m1")), "t1");
    hub.QueueReply("session-1", "call-2", dsh::Json(std::string("m2")), "t2");
    Check(hub.QueuedCount("session-1") == 2, "排队 2 条");
    {
      std::string call;
      dsh::Json msg;
      std::string text;
      Check(hub.TakeQueuedReply("session-1", &call, &msg, &text) && call == "call-1" &&
                text == "t1",
            "TakeQueuedReply 按 FIFO 取最早一条（call-1）");
      Check(hub.TakeQueuedReply("session-1", &call, &msg, &text) && call == "call-2",
            "第二条是 call-2");
      Check(!hub.TakeQueuedReply("session-1", &call, &msg, &text), "取空后返回 false");
      Check(hub.QueuedCount("session-1") == 0, "队列清空");
      Check(hub.QueuedCount("") == 0, "全局排队数为 0");
    }
    hub.QueueReply("session-2", "call-3", dsh::Json(), "t3");
    Check(hub.QueuedCount("") == 1, "全局排队数统计跨会话");
    hub.DropAll();
    Check(hub.QueuedCount("") == 0 && hub.EntryCount() == 0, "DropAll 清掉两张表");
  }

  // ================================================================
  // [2] 答复批次校验（原版 index.ts:180-190 的 BAD_ANSWER）
  // ================================================================
  std::printf("\n[2] 答复批次校验（原版只查 id：题数相等、每个 id 恰好一次）\n");
  {
    const std::vector<dsh::questions::QuestionItem> qs = {
        MakeQuestion("q1", "第一题", {"A", "B"}),
        MakeQuestion("q2", "第二题", {"C", "D"})};
    dsh::Json normalized;
    auto norm = [&](const dsh::Json& answer, const std::vector<dsh::questions::QuestionItem>& set) {
      normalized = dsh::Json();
      return dsh::questions::NormalizeAnswerBatch(answer, set, &normalized);
    };

    Check(norm(MakeAnswer({{"q1", {"A"}}, {"q2", {"C"}}}), qs).ok(), "完整批次通过");
    Check(normalized.dump() ==
              "{\"answers\":[{\"id\":\"q1\",\"selected\":[\"A\"]},"
              "{\"id\":\"q2\",\"selected\":[\"C\"]}]}",
          "规范化结果键序是 id/selected（逐字对拍）");

    // 少一题。
    Check(!norm(MakeAnswer({{"q1", {"A"}}}), qs).ok(), "少一题被拒");
    // 多一题。
    Check(!norm(MakeAnswer({{"q1", {"A"}}, {"q2", {"C"}}, {"q3", {"E"}}}), qs).ok(),
          "多一题被拒");
    // 重复 id。
    Check(!norm(MakeAnswer({{"q1", {"A"}}, {"q1", {"B"}}}), qs).ok(), "重复 id 被拒");
    // 未知 id。
    Check(!norm(MakeAnswer({{"q1", {"A"}}, {"q9", {"C"}}}), qs).ok(), "未知 id 被拒");
    // 空 selected 是合法的「跳过」（原版 types.ts:29 的 skippedAnswerGuidance）。
    Check(norm(MakeAnswer({{"q1", {}}, {"q2", {"C"}}}), qs).ok(),
          "空 selected 合法（用户跳过该题）");
    // custom 合法且保留。
    Check(norm(MakeAnswer({{"q1", {"A"}}, {"q2", {}}}, "q2", "我自己写的"), qs).ok(),
          "带 custom 的批次通过");
    Check(normalized.dump().find("\"custom\":\"我自己写的\"") != std::string::npos,
          "custom 被保留进规范化结果");
    // 原版不校验 label：label 不在选项表里也照收（对账在瀑布回执侧）。
    Check(norm(MakeAnswer({{"q1", {"不存在的标签"}}, {"q2", {"C"}}}), qs).ok(),
          "未声明的 selected 标签不在这里拒绝（与原版同口径）");

    // 形状错误。
    Check(!norm(dsh::Json(std::string("x")), qs).ok(), "answer 不是对象被拒");
    Check(!norm(dsh::Json(dsh::JsonObject{}), qs).ok(), "缺 answers 被拒");
    {
      dsh::JsonObject with_extra;
      with_extra.emplace_back("answers", dsh::Json(dsh::JsonArray{}));
      with_extra.emplace_back("extra", dsh::Json(true));
      Check(!norm(dsh::Json(dsh::JsonObject(std::move(with_extra))), qs).ok(),
            "answer 多一个键被拒（描述符 additionalProperties:false）");
    }
    {
      dsh::JsonObject entry;
      entry.emplace_back("id", dsh::Json(std::string("q1")));
      entry.emplace_back("selected", dsh::Json(dsh::JsonArray{}));
      entry.emplace_back("bogus", dsh::Json(true));
      dsh::JsonArray answers;
      answers.emplace_back(dsh::Json(dsh::JsonObject(std::move(entry))));
      dsh::JsonObject out;
      out.emplace_back("answers", dsh::Json(std::move(answers)));
      Check(!norm(dsh::Json(dsh::JsonObject(std::move(out))), qs).ok(),
            "answers[i] 多一个键被拒");
    }
    // 空提问集合：调用方只能从表里拿 questions，空表说明表项坏了。
    Check(!norm(MakeAnswer({{"q1", {"A"}}}), {}).ok(), "空提问集合被拒");
  }

  // ================================================================
  // [3] 答复消息形状（原版 index.ts:191-200）
  // ================================================================
  std::printf("\n[3] 答复 user message 形状\n");
  {
    const std::vector<dsh::questions::QuestionItem> qs = {
        MakeQuestion("q1", "选哪个方案？", {"方案A", "方案B"}, /*multi=*/true)};
    dsh::Json normalized;
    Check(dsh::questions::NormalizeAnswerBatch(
              MakeAnswer({{"q1", {"方案A", "方案B"}}}, "q1", "补充说明"), qs, &normalized)
              .ok(),
          "多选 + custom 批次通过");
    const dsh::Json message =
        dsh::questions::BuildReplyMessage("call-1", qs, normalized);

    Check(message.get_string("role") == "user", "role == 'user'");
    Check(message.get_string("id").rfind("user-question-reply-", 0) == 0,
          "id 前缀 user-question-reply-（每次唯一）");

    const dsh::Json* source = message.find("source");
    Check(source != nullptr && source->get_string("kind") == "user-question-reply",
          "source.kind == 'user-question-reply'（types.ts:134 的 persistenceAttribution）");
    Check(source != nullptr && source->get_string("callId") == "call-1",
          "source.callId 原样带回");
    Check(source != nullptr && source->get_string("outcome") == "answered",
          "source.outcome == 'answered'");
    Check(source != nullptr && source->object().size() == 3,
          "source 恰好三个键 {kind, callId, outcome}");

    const dsh::Json* content = message.find("content");
    Check(content != nullptr && content->is_array() && content->array().size() == 1,
          "content 恰好一个文本块");
    const std::string text = content->array()[0].get_string("text");
    Check(content->array()[0].get_string("type") == "text", "content[0].type == 'text'");

    dsh::Json body;
    Check(dsh::Json::Parse(text, &body).ok(), "content[0].text 是 JSON 文本（可回放）");
    Check(body.get_string("kind") == "answer_to_pending_question",
          "正文 kind == 'answer_to_pending_question'");
    Check(body.get_string("tool") == "ask_user_question", "正文 tool == 'ask_user_question'");
    Check(body.get_string("callId") == "call-1", "正文 callId 一致");

    const dsh::Json* questions = body.find("questions");
    Check(questions != nullptr && questions->is_array() && questions->array().size() == 1,
          "正文带原提问");
    const dsh::Json& q = questions->array()[0];
    Check(q.get_string("id") == "q1" && q.get_string("question") == "选哪个方案？",
          "提问 id/question 原样");
    Check(q.get_string("header") == "标题", "提问 header 原样（有值才展开）");
    Check(q.get_bool("multiSelect"), "multiSelect 有值才展开且为 true");
    const dsh::Json* options = q.find("options");
    Check(options != nullptr && options->is_array() && options->array().size() == 2,
          "options 两条");
    Check(options != nullptr && options->array()[0].get_string("label") == "方案A" &&
              options->array()[0].find("description") == nullptr,
          "options[0].label 原样、空 description 不展开");

    // 正文与 ReplyText 完全一致（同一份文本既进 content 也作 RunPrompt 入参）。
    Check(dsh::questions::ReplyText("call-1", qs, normalized) == text,
          "ReplyText 与 content[0].text 逐字相同");
    // 键序逐字照原版对象字面量。
    const std::string expected_prefix =
        "{\"kind\":\"answer_to_pending_question\",\"tool\":\"ask_user_question\","
        "\"callId\":\"call-1\",\"questions\":[";
    Check(text.rfind(expected_prefix, 0) == 0, "正文键序 kind/tool/callId/questions/answers");

    // 两条消息的 id 必须不同（客户端按消息 id 去重）。
    const dsh::Json second = dsh::questions::BuildReplyMessage("call-1", qs, normalized);
    Check(second.get_string("id") != message.get_string("id"), "两次构造的消息 id 不同");
  }

  // ================================================================
  // [4] SessionRunGate（答复侧据此决定「起一轮」还是「排队」）
  // ================================================================
  std::printf("\n[4] SessionRunGate 计数/独占语义\n");
  {
    auto& gate = dsh::questions::SessionRunGate::Instance();
    gate.DropAll();
    Check(!gate.Busy("s1"), "初始空闲");
    Check(gate.TryAcquireExclusive("s1"), "空闲时独占成功");
    Check(gate.Busy("s1"), "独占后 Busy=true");
    Check(!gate.TryAcquireExclusive("s1"), "已占用时独占失败（答复必须排队）");
    gate.Release("s1");
    Check(!gate.Busy("s1"), "释放后空闲");
    // 计数：既有并发 prompt 行为不变（Acquire 允许多个）。
    gate.Acquire("s1");
    gate.Acquire("s1");
    Check(gate.Busy("s1"), "两个 driver 在跑时 Busy=true");
    Check(!gate.TryAcquireExclusive("s1"), "有 driver 在跑时独占失败");
    gate.Release("s1");
    Check(gate.Busy("s1"), "只释放一个仍 Busy");
    gate.Release("s1");
    Check(!gate.Busy("s1"), "全部释放后空闲");
    gate.Release("s1");
    Check(!gate.Busy("s1"), "重复释放幂等");
    // 不同会话互不影响。
    gate.Acquire("s1");
    Check(!gate.Busy("s2"), "别的会话不受影响");
    Check(gate.TryAcquireExclusive("s2"), "别的会话可独占");
    gate.DropAll();
    Check(!gate.Busy("s1") && !gate.Busy("s2"), "DropAll 清空");
  }

  // ================================================================
  // [5] 分发器缺席时必须显式失败
  // ================================================================
  std::printf("\n[5] 分发器未注册时不得假装接受答复\n");
  {
    dsh::questions::SetReplyDispatcher(dsh::questions::ReplyDispatcher{});
    Check(!dsh::questions::HasReplyDispatcher(), "初始未注册");
    const dsh::Status st = dsh::questions::DispatchReply(
        "session-1", "call-1", dsh::Json(dsh::JsonObject{}), "t");
    Check(!st.ok() && st.code() == dsh::ErrorCode::kUnsupported,
          "未注册时分发返回 kUnsupported（不是静默成功）");
    Check(st.message().find("dispatcher") != std::string::npos,
          "错误信息点名 dispatcher 缺失");

    std::string seen_agent;
    dsh::questions::SetReplyDispatcher(
        [&](const std::string& agent_id, const std::string& call_id, const dsh::Json& message,
            const std::string& text) -> dsh::Status {
          seen_agent = agent_id;
          (void)call_id;
          (void)message;
          (void)text;
          return dsh::Status();
        });
    Check(dsh::questions::HasReplyDispatcher(), "注册后可见");
    Check(dsh::questions::DispatchReply("session-7", "call-7", dsh::Json(), "t").ok(),
          "注册后分发成功");
    Check(seen_agent == "session-7", "分发器收到 agentId");
    dsh::questions::SetReplyDispatcher(dsh::questions::ReplyDispatcher{});
    Check(!dsh::questions::HasReplyDispatcher(), "清除后回到未注册");
  }

  std::printf("\n=== 失败项: %d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
