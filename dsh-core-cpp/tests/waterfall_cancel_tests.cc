// SPDX-License-Identifier: Apache-2.0
// tests/waterfall_cancel_tests.cc —— session/cancel 唤醒挂起的审批/提问等待。
//
// 背景：审批（AskApprovalOutcome）与提问（AskQuestions）阻塞在 WaterfallBroker 的
// condition_variable 上，不读会话的 cancel_requested 原子位；只置取消位唤不醒，
// 要等满 10 分钟默认超时。CancelPendingForAgent(agent_id) 把该会话名下挂起的事件
// 一次性结算并唤醒：
//   1) 审批 -> outcome=kCancelled、ok=false、code=kForbidden、立即返回（fail-closed）；
//   2) AskApproval 兼容壳 -> approved=false、立即返回；
//   3) 只取消目标 agent 的事件，别家的事件照常等并可由 Deliver 正常结算（一次性）；
//   4) 提问 -> kForbidden 错误、立即返回；
//   5) 取消后 pending_ 清空；迟到的回执得到 no pending event；重复取消是幂等的。
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/questions/waterfall.h"

namespace dsh_test {
std::string Str(bool v);
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto& dsh_a_ = (actual);                                           \
    const auto& dsh_e_ = (expected);                                         \
    ::dsh_test::Expect(dsh_a_ == dsh_e_, __FILE__, __LINE__, #actual " == " #expected, \
                       ::dsh_test::Str(dsh_e_), ::dsh_test::Str(dsh_a_));     \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {

using dsh::Json;
using dsh::Status;
using dsh::questions::ApprovalOutcome;
using dsh::questions::QuestionItem;
using dsh::questions::QuestionOption;
using dsh::questions::WaterfallBroker;

/// present 回调里「已经推给客户端」的信号：等到它再取消，保证取消的是挂起中的事件。
struct PresentGate {
  std::mutex mu;
  std::condition_variable cv;
  bool presented = false;
  std::string event_id;
};

std::function<Json(const dsh::questions::PendingEvent&)> Presenter(PresentGate* gate) {
  return [gate](const dsh::questions::PendingEvent& pending) -> Json {
    {
      std::lock_guard<std::mutex> lock(gate->mu);
      gate->event_id = pending.event_id;
      gate->presented = true;
    }
    gate->cv.notify_all();
    Json ack(dsh::JsonObject{});
    ack["clientId"] = Json(std::string("client-1"));
    return ack;
  };
}

bool WaitPresented(PresentGate* gate) {
  std::unique_lock<std::mutex> lock(gate->mu);
  return gate->cv.wait_for(lock, std::chrono::seconds(5),
                           [gate] { return gate->presented; });
}

/// 客户端回执：{clientId, eventId, outcome:{kind:'result', value:'allowed-once'}}。
Json ApprovalReceipt(const std::string& event_id, const std::string& value) {
  dsh::JsonObject outcome;
  outcome.emplace_back("kind", Json(std::string("result")));
  outcome.emplace_back("value", Json(value));
  dsh::JsonObject args;
  args.emplace_back("clientId", Json(std::string("client-1")));
  args.emplace_back("eventId", Json(event_id));
  args.emplace_back("outcome", Json(std::move(outcome)));
  return Json(std::move(args));
}

long long MsSince(std::chrono::steady_clock::time_point t0) {
  return static_cast<long long>(
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now() - t0)
          .count());
}

}  // namespace

RUN_TEST(WaterfallCancel_ApprovalWakesImmediatelyAndFailsClosed) {
  WaterfallBroker broker;
  // 取消若没生效最多等 3s（而不是默认 10 分钟），让失败用例也能结束并报红。
  broker.SetDefaultApprovalTimeoutMs(3000);
  PresentGate gate;
  ApprovalOutcome outcome = ApprovalOutcome::kUnavailable;
  Status asked;
  std::thread worker([&]() {
    asked = broker.AskApprovalOutcome("agent-A", "pwsh", "call_1", "rm -rf /tmp/x",
                                     Presenter(&gate), &outcome);
  });
  EXPECT_TRUE(WaitPresented(&gate));
  EXPECT_EQ(broker.PendingCount(), std::size_t{1});
  const auto t0 = std::chrono::steady_clock::now();
  const std::size_t cancelled = broker.CancelPendingForAgent("agent-A");
  worker.join();
  const long long ms = MsSince(t0);
  EXPECT_EQ(cancelled, std::size_t{1});
  EXPECT_TRUE(ms < 1000);  // 立刻唤醒，不是等到 3s 超时
  EXPECT_TRUE(asked.ok());  // 协议走完；结论在 outcome 里
  EXPECT_TRUE(outcome == ApprovalOutcome::kCancelled);
  EXPECT_EQ(broker.PendingCount(), std::size_t{0});  // 结算即摘除，不泄漏
  // 幂等：再取消一次没有任何事件可取消。
  EXPECT_EQ(broker.CancelPendingForAgent("agent-A"), std::size_t{0});
  // 迟到的回执不能再结算（一次性语义）：事件已不在 pending_。
  const Status late = broker.Deliver(ApprovalReceipt(gate.event_id, "allowed-once"));
  EXPECT_TRUE(!late.ok());
  EXPECT_TRUE(late.code() == dsh::ErrorCode::kNotFound);
}

RUN_TEST(WaterfallCancel_AskApprovalBoolReturnsFalseImmediately) {
  WaterfallBroker broker;
  broker.SetDefaultApprovalTimeoutMs(3000);
  PresentGate gate;
  bool approved = true;
  Status asked;
  std::thread worker([&]() {
    asked = broker.AskApproval("agent-A", "shell", "call_2", "danger",
                              Presenter(&gate), &approved);
  });
  EXPECT_TRUE(WaitPresented(&gate));
  const auto t0 = std::chrono::steady_clock::now();
  const std::size_t cancelled = broker.CancelPendingForAgent("agent-A");
  worker.join();
  EXPECT_EQ(cancelled, std::size_t{1});
  EXPECT_TRUE(MsSince(t0) < 1000);
  EXPECT_TRUE(asked.ok());
  EXPECT_TRUE(!approved);  // fail-closed：绝不因取消变成放行
  EXPECT_EQ(broker.PendingCount(), std::size_t{0});
}

RUN_TEST(WaterfallCancel_OnlyMatchingAgentAndDeliverStillWorks) {
  WaterfallBroker broker;
  broker.SetDefaultApprovalTimeoutMs(3000);
  PresentGate gate_a;
  PresentGate gate_b;
  ApprovalOutcome outcome_a = ApprovalOutcome::kUnavailable;
  ApprovalOutcome outcome_b = ApprovalOutcome::kUnavailable;
  Status asked_a;
  Status asked_b;
  std::thread wa([&]() {
    asked_a = broker.AskApprovalOutcome("agent-A", "pwsh", "call_a", "danger-a",
                                       Presenter(&gate_a), &outcome_a);
  });
  std::thread wb([&]() {
    asked_b = broker.AskApprovalOutcome("agent-B", "shell", "call_b", "danger-b",
                                       Presenter(&gate_b), &outcome_b);
  });
  EXPECT_TRUE(WaitPresented(&gate_a));
  EXPECT_TRUE(WaitPresented(&gate_b));
  EXPECT_EQ(broker.PendingCount(), std::size_t{2});
  // 只取消 A：B 的等待不能被误伤。
  EXPECT_EQ(broker.CancelPendingForAgent("agent-A"), std::size_t{1});
  wa.join();
  EXPECT_TRUE(asked_a.ok());
  EXPECT_TRUE(outcome_a == ApprovalOutcome::kCancelled);
  EXPECT_EQ(broker.PendingCount(), std::size_t{1});
  // B 仍可由客户端回执正常结算（Deliver 的一次性语义不受影响）。
  const Status delivered = broker.Deliver(ApprovalReceipt(gate_b.event_id, "allowed-once"));
  EXPECT_TRUE(delivered.ok());
  wb.join();
  EXPECT_TRUE(asked_b.ok());
  EXPECT_TRUE(outcome_b == ApprovalOutcome::kAllowedOnce);
  EXPECT_EQ(broker.PendingCount(), std::size_t{0});
  // 同一回执再来一次：事件已结算并摘除，不会二次放行。
  const Status again = broker.Deliver(ApprovalReceipt(gate_b.event_id, "allowed-once"));
  EXPECT_TRUE(!again.ok());
  // 取消已结算/已摘除的事件是 no-op。
  EXPECT_EQ(broker.CancelPendingForAgent("agent-B"), std::size_t{0});
}

RUN_TEST(WaterfallCancel_QuestionFailsWithForbidden) {
  WaterfallBroker broker;
  QuestionItem item;
  item.id = "q1";
  item.question = "Continue?";
  QuestionOption yes;
  yes.label = "Yes";
  QuestionOption no;
  no.label = "No";
  item.options.push_back(yes);
  item.options.push_back(no);
  PresentGate gate;
  Json answers;
  Status asked;
  std::thread worker([&]() {
    asked = broker.AskQuestions("agent-Q", std::vector<QuestionItem>{item}, "call_q",
                               3000, Presenter(&gate), &answers);
  });
  EXPECT_TRUE(WaitPresented(&gate));
  EXPECT_EQ(broker.PendingCount(), std::size_t{1});
  const auto t0 = std::chrono::steady_clock::now();
  const std::size_t cancelled = broker.CancelPendingForAgent("agent-Q");
  worker.join();
  EXPECT_EQ(cancelled, std::size_t{1});
  EXPECT_TRUE(MsSince(t0) < 1000);
  EXPECT_TRUE(!asked.ok());
  EXPECT_TRUE(asked.code() == dsh::ErrorCode::kForbidden);
  EXPECT_TRUE(asked.message().find("cancelled") != std::string::npos);
  EXPECT_TRUE(answers.is_null());  // 没写成「已作答」/pending 占位
  EXPECT_EQ(broker.PendingCount(), std::size_t{0});
  // 空 agentId 不匹配任何事件，也不报错。
  EXPECT_EQ(broker.CancelPendingForAgent(""), std::size_t{0});
}

RUN_TEST(WaterfallCancel_UnrelatedAgentLeavesPendingUntouched) {
  WaterfallBroker broker;
  broker.SetDefaultApprovalTimeoutMs(3000);
  PresentGate gate;
  ApprovalOutcome outcome = ApprovalOutcome::kUnavailable;
  Status asked;
  std::thread worker([&]() {
    asked = broker.AskApprovalOutcome("agent-A", "pwsh", "call_x", "danger",
                                     Presenter(&gate), &outcome);
  });
  EXPECT_TRUE(WaitPresented(&gate));
  EXPECT_EQ(broker.CancelPendingForAgent("agent-other"), std::size_t{0});
  EXPECT_EQ(broker.PendingCount(), std::size_t{1});
  // 目标 agent 取消仍然生效，等待者正常退出（不挂住用例）。
  EXPECT_EQ(broker.CancelPendingForAgent("agent-A"), std::size_t{1});
  worker.join();
  EXPECT_TRUE(outcome == ApprovalOutcome::kCancelled);
  EXPECT_EQ(broker.PendingCount(), std::size_t{0});
}
