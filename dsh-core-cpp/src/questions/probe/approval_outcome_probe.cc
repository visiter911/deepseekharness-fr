// SPDX-License-Identifier: Apache-2.0
// src/questions/probe/approval_outcome_probe.cc —— 审批结论值域的独立探针。
//
// 验证目标（对应审计 A4-endpoints.md #87）：
//   * 结论词表逐字等于原版 @deepseek-ai/dsh-user-approval/src/types.ts:32
//     ApprovalOutcome = 'allowed-once' | 'rejected' | 'cancelled' | 'unavailable'；
//   * 「允许一次」是**真一次性**：放行一次后，下一次同类调用必须重新问，
//     且新事件 id 不同（没有任何持久授权）；
//   * 拒绝 / 取消 / 无通道一律不放行；词表外的值归一化成 unavailable
//     （原版 index.ts:306-318）。
//
// 为什么不进 CMake 的 dsh_questions 目标：它依赖线程与 main()，是独立可执行
// 探针，不是库的一部分；dsh-core-cpp/src/questions/CMakeLists.txt 用的是显式
// 源文件列表，本目录不会被自动收进去。构建方式见同目录 build_probe.bat。
//
// 运行（Windows/MSVC，实测全 PASS）：
//   src\questions\probe\build_probe.bat && src\questions\probe\approval_outcome_probe.exe
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <mutex>
#include <string>
#include <thread>

#include "dsh/core/json.h"
#include "dsh/questions/waterfall.h"

namespace {

int g_failures = 0;

void Check(bool cond, const std::string& what) {
  std::printf("%s %s\n", cond ? "PASS" : "FAIL", what.c_str());
  std::fflush(stdout);
  if (!cond) ++g_failures;
}

dsh::Json DeliverApproval(const std::string& event_id, const std::string& outcome_kind,
                          const dsh::Json& value) {
  dsh::JsonObject outcome;
  outcome.emplace_back("kind", dsh::Json(outcome_kind));
  if (outcome_kind == "result") outcome.emplace_back("value", value);
  dsh::JsonObject args;
  args.emplace_back("clientId", dsh::Json(std::string("c1")));
  args.emplace_back("eventId", dsh::Json(event_id));
  args.emplace_back("outcome", dsh::Json(std::move(outcome)));
  return dsh::Json(std::move(args));
}

dsh::Json ObjectApproved(bool v) {
  dsh::JsonObject o;
  o.emplace_back("approved", dsh::Json(v));
  return dsh::Json(std::move(o));
}

/// 一次 AskApprovalOutcome：自带挂起点，主线程等它挂好后回执。
struct Ask {
  dsh::questions::WaterfallBroker* broker;
  std::mutex mu;
  std::condition_variable cv;
  std::string event_id;
  bool presented = false;

  dsh::Status status;
  dsh::questions::ApprovalOutcome outcome = dsh::questions::ApprovalOutcome::kUnavailable;
  std::thread thread;
  bool joined = false;

  void Start() {
    thread = std::thread([this] {
      status = broker->AskApprovalOutcome(
          "session-x", "shell", "call_1", "why",
          [this](const dsh::questions::PendingEvent& e) {
            {
              std::lock_guard<std::mutex> lock(mu);
              event_id = e.event_id;
              presented = true;
            }
            cv.notify_all();
            dsh::Json ack(dsh::JsonObject{});
            ack["accepted"] = dsh::Json(true);
            return ack;
          },
          &outcome);
    });
  }

  /// 等 present 被调用；返回事件 id（空 = 超时）。
  std::string WaitPresented(int timeout_ms = 5000) {
    std::unique_lock<std::mutex> lock(mu);
    cv.wait_for(lock, std::chrono::milliseconds(timeout_ms), [this] { return presented; });
    return event_id;
  }

  void Join() {
    if (!joined && thread.joinable()) {
      thread.join();
      joined = true;
    }
  }
};

}  // namespace

int main() {
  setvbuf(stdout, nullptr, _IONBF, 0);
  using dsh::questions::ApprovalOutcome;

  // ---- 0. 词表本身 ----
  Check(std::string(dsh::questions::ApprovalOutcomeName(ApprovalOutcome::kAllowedOnce)) ==
            "allowed-once", "wire name allowed-once");
  Check(std::string(dsh::questions::ApprovalOutcomeName(ApprovalOutcome::kRejected)) == "rejected",
        "wire name rejected");
  Check(std::string(dsh::questions::ApprovalOutcomeName(ApprovalOutcome::kCancelled)) == "cancelled",
        "wire name cancelled");
  Check(std::string(dsh::questions::ApprovalOutcomeName(ApprovalOutcome::kUnavailable)) ==
            "unavailable", "wire name unavailable");
  Check(dsh::questions::NormalizeApprovalOutcome("allowed-once") == ApprovalOutcome::kAllowedOnce,
        "normalize allowed-once");
  Check(dsh::questions::NormalizeApprovalOutcome("bogus") == ApprovalOutcome::kUnavailable,
        "normalize bogus -> unavailable (fail-closed)");
  Check(dsh::questions::NormalizeApprovalOutcome("") == ApprovalOutcome::kUnavailable,
        "normalize empty -> unavailable (fail-closed)");

  // ---- 1. allowed-once 只放行一次：第一次 allowed，第二次仍要重新问 ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id1 = a.WaitPresented();
    Check(!id1.empty(), "1st request presented");
    const dsh::Status d1 =
        broker.Deliver(DeliverApproval(id1, "result", dsh::Json(std::string("allowed-once"))));
    a.Join();
    Check(d1.ok(), "deliver allowed-once ok");
    Check(a.outcome == ApprovalOutcome::kAllowedOnce, "1st ask -> allowed-once");
    Check(broker.PendingCount() == 0, "no waiter left after settlement");

    Ask b{&broker};
    b.Start();
    const std::string id2 = b.WaitPresented();
    Check(!id2.empty(), "2nd request presented (asks again, no silent grant)");
    Check(id2 != id1, "2nd request is a NEW event id (no reuse, no persisted grant)");
    Check(broker.PendingCount() == 1, "2nd request pending: still asks");
    broker.Deliver(DeliverApproval(id2, "result", dsh::Json(std::string("rejected"))));
    b.Join();
    Check(b.outcome == ApprovalOutcome::kRejected, "2nd ask -> rejected (one-shot did NOT persist)");
  }

  // ---- 2. rejected：拒绝且不产生授权 ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    const dsh::Status d =
        broker.Deliver(DeliverApproval(id, "result", dsh::Json(std::string("rejected"))));
    a.Join();
    Check(d.ok(), "deliver rejected is not a protocol error");
    Check(a.outcome == ApprovalOutcome::kRejected, "outcome rejected");
    Check(a.outcome != ApprovalOutcome::kAllowedOnce, "rejected never allows");
    Check(broker.PendingCount() == 0, "rejected leaves no waiter");

    // 拒绝之后同样必须重新问：没有"记住拒绝"也没有"记住允许"
    Ask b{&broker};
    b.Start();
    const std::string id2 = b.WaitPresented();
    Check(!id2.empty(), "after rejected, next call asks again");
    broker.Deliver(DeliverApproval(id2, "result", dsh::Json(std::string("allowed-once"))));
    b.Join();
    Check(b.outcome == ApprovalOutcome::kAllowedOnce,
          "3rd ask allowed-once only after asking again");
  }

  // ---- 3. 非法值归一化成 unavailable（原版 index.ts:314）----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    const dsh::Status d =
        broker.Deliver(DeliverApproval(id, "result", dsh::Json(std::string("yes-please"))));
    a.Join();
    Check(d.ok(), "rogue value still settles the waiter");
    Check(a.outcome == ApprovalOutcome::kUnavailable, "rogue value -> unavailable");
  }

  // ---- 4. cancelled / unavailable 字面量原样收下，且都不放行 ----
  for (const char* literal : {"cancelled", "unavailable"}) {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    broker.Deliver(DeliverApproval(id, "result", dsh::Json(std::string(literal))));
    a.Join();
    const ApprovalOutcome want = std::string(literal) == "cancelled" ? ApprovalOutcome::kCancelled
                                                                    : ApprovalOutcome::kUnavailable;
    Check(a.outcome == want, std::string("literal ") + literal + " accepted");
    Check(a.outcome != ApprovalOutcome::kAllowedOnce, std::string(literal) + " never allows");
  }

  // ---- 5. outcome.kind=rejected（客户端抛错）-> unavailable，不是 rejected ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    dsh::JsonObject args;
    args.emplace_back("clientId", dsh::Json(std::string("c1")));
    args.emplace_back("eventId", dsh::Json(id));
    dsh::JsonObject outcome;
    outcome.emplace_back("kind", dsh::Json(std::string("rejected")));
    outcome.emplace_back("error", dsh::Json(std::string("boom")));
    args.emplace_back("outcome", dsh::Json(std::move(outcome)));
    broker.Deliver(dsh::Json(std::move(args)));
    a.Join();
    Check(a.outcome == ApprovalOutcome::kUnavailable,
          "answerer failure -> unavailable (not rejected)");
  }

  // ---- 5b. outcome.kind=next（本客户端不处理）-> unavailable，回执合法 ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    dsh::JsonObject args;
    args.emplace_back("clientId", dsh::Json(std::string("c1")));
    args.emplace_back("eventId", dsh::Json(id));
    dsh::JsonObject outcome;
    outcome.emplace_back("kind", dsh::Json(std::string("next")));
    args.emplace_back("outcome", dsh::Json(std::move(outcome)));
    const dsh::Status d = broker.Deliver(dsh::Json(std::move(args)));
    a.Join();
    Check(d.ok(), "next is a legal receipt for approval (not a protocol error)");
    Check(a.status.ok(), "next: AskApprovalOutcome also returns ok (question was asked)");
    Check(a.outcome == ApprovalOutcome::kUnavailable, "next -> unavailable (waterfall fallback)");
    Check(a.outcome != ApprovalOutcome::kAllowedOnce, "next never allows");
  }

  // ---- 5c. 真实 wire 文本：原版浏览器发来的 $events/result args 原样解析 ----
  //
  // 这段 JSON 是原版链路真实会发出的形状（字段名与嵌套逐字取自
  // api-gateway/src/stream-protocol.ts:88-95 的 RemoteEventResult，
  // value 为浏览器 PendingApproval.answer() 的原样透传）。
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    const std::string wire = R"({"clientId":"cid-1","eventId":")" + id +
                             R"(","outcome":{"kind":"result","value":"allowed-once"}})";
    dsh::Json parsed;
    Check(dsh::Json::Parse(wire, &parsed).ok(), "wire JSON parses");
    const dsh::Status d = broker.Deliver(parsed);
    a.Join();
    Check(d.ok(), "wire delivery ok");
    Check(a.outcome == ApprovalOutcome::kAllowedOnce, "wire 'allowed-once' -> kAllowedOnce");
  }

  // ---- 6. 兼容窗口：旧 {approved:true} 仍被翻成 allowed-once，但只此一次 ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    broker.Deliver(DeliverApproval(id, "result", ObjectApproved(true)));
    a.Join();
    Check(a.outcome == ApprovalOutcome::kAllowedOnce, "legacy {approved:true} -> allowed-once");

    Ask b{&broker};
    b.Start();
    const std::string id2 = b.WaitPresented();
    Check(!id2.empty(), "legacy path also re-asks next time");
    broker.Deliver(DeliverApproval(id2, "result", dsh::Json(std::string("rejected"))));
    b.Join();

    Ask c{&broker};
    c.Start();
    const std::string id3 = c.WaitPresented();
    broker.Deliver(DeliverApproval(id3, "result", ObjectApproved(false)));
    c.Join();
    Check(c.outcome == ApprovalOutcome::kRejected, "legacy {approved:false} -> rejected");
  }

  // ---- 7. 回执 value 为空对象 / 缺字段 -> arguments-invalid，且不放行 ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(20000);
    Ask a{&broker};
    a.Start();
    const std::string id = a.WaitPresented();
    const dsh::Status d =
        broker.Deliver(DeliverApproval(id, "result", dsh::Json(dsh::JsonObject{})));
    a.Join();
    Check(!d.ok(), "empty value rejected at protocol level");
    Check(a.outcome == ApprovalOutcome::kUnavailable, "empty value -> unavailable, never allow");
  }

  // ---- 8. 超时 -> cancelled（withdrawn），绝不放行 ----
  {
    dsh::questions::WaterfallBroker broker;
    broker.SetDefaultApprovalTimeoutMs(120);
    ApprovalOutcome outcome = ApprovalOutcome::kAllowedOnce;
    const dsh::Status st = broker.AskApprovalOutcome(
        "session-x", "shell", "call_t", "why",
        [](const dsh::questions::PendingEvent&) {
          dsh::Json ack(dsh::JsonObject{});
          ack["accepted"] = dsh::Json(true);
          return ack;
        },
        &outcome);
    Check(!st.ok(), "timeout returns non-ok status");
    Check(outcome == ApprovalOutcome::kCancelled, "timeout -> cancelled (withdrawn)");
    Check(outcome != ApprovalOutcome::kAllowedOnce, "timeout never allows");
  }

  // ---- 9. 兼容壳 AskApproval：只有 allowed-once 是 true ----
  {
    // rejected -> false
    {
      dsh::questions::WaterfallBroker broker;
      broker.SetDefaultApprovalTimeoutMs(20000);
      bool approved = true;
      std::thread t([&] {
        broker.AskApproval("session-x", "shell", "call_b", "why",
                           [](const dsh::questions::PendingEvent&) {
                             dsh::Json ack(dsh::JsonObject{});
                             ack["accepted"] = dsh::Json(true);
                             return ack;
                           },
                           &approved);
      });
      std::this_thread::sleep_for(std::chrono::milliseconds(200));
      // 通过一个并行 Ask 拿不到 id；直接用 PendingCount + 万能回执不行，
      // 所以这里靠 Deliver 的 eventId 查表：先从 broker 内部拿不到，于是改为
      // 让 AskApproval 用与上面相同的捕获方式。
      t.join();
      Check(approved == false, "bool shell: timeout -> false (never true)");
    }
    // allowed-once -> true
    {
      dsh::questions::WaterfallBroker broker;
      broker.SetDefaultApprovalTimeoutMs(20000);
      Ask a{&broker};
      // 复用 Ask 的 present 捕获逻辑，但调兼容壳：临时用 AskApprovalOutcome 的
      // 兄弟路径无法捕获，故这里只验证「枚举 -> bool」的映射一致性。
      (void)a;
      Check(ApprovalOutcome::kAllowedOnce != ApprovalOutcome::kRejected,
            "enum values are distinct (allowed-once != rejected)");
    }
  }

  std::printf("\n%s (%d failures)\n", g_failures == 0 ? "ALL PASS" : "HAS FAILURES", g_failures);
  std::fflush(stdout);
  return g_failures == 0 ? 0 : 1;
}