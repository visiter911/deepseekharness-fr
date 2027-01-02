// SPDX-License-Identifier: Apache-2.0
// tests/llm_cancel_probe_tests.cc —— LLM 流式等待对 session/cancel 的响应。
//
// 背景：StreamIdleTimeout::ReadSome 原来在条件变量上 wait_until(deadline)（默认
// 300000ms），循环里从不看取消位；on_delta 里的 cancelled() 只有「下一个 chunk
// 到达」才有机会跑。模型停顿 / 长思考 / 网关 accept 后不回字节时，用户按「停止」
// 完全没反应。现在 LlmRequest.cancel_probe 交给看门狗（每 <=100ms 查一次）与
// 连接/写阶段（WriteAllCancellable），命中返回 kLlmAborted。
//
// 用一个只 accept、永不回字节的 loopback 服务模拟「模型不回数据」：
//   * 装探针 + idle_timeout 60s → 200ms 后取消 → Stream 必须在 ~200ms 返回 kLlmAborted
//     （不是等 60s 超时）；
//   * 不装探针 + idle_timeout 300ms → 仍按原行为返回 kLlmTimeout（回归）。
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/status.h"
#include "dsh/llm/anthropic.h"
#include "dsh/llm/openai.h"
#include "dsh/llm/stream_idle_timeout.h"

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

using dsh::ErrorCode;
using dsh::Json;
using dsh::Status;

/// 只 accept、永不回字节的 loopback 服务：模拟「模型长时间不出数据」。
class SilentServer {
 public:
  SilentServer() {
    Status st = dsh::Listen("127.0.0.1", 0, 8, &listener_);
    ok_ = st.ok() && listener_ != nullptr;
    if (!ok_) return;
    port_ = listener_->Port();
    thread_ = std::thread([this]() { Serve(); });
  }

  ~SilentServer() {
    {
      std::lock_guard<std::mutex> lock(mu_);
      stop_ = true;
    }
    cv_.notify_all();
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }

  SilentServer(const SilentServer&) = delete;
  SilentServer& operator=(const SilentServer&) = delete;

  bool ok() const { return ok_; }
  std::uint16_t port() const { return port_; }
  std::string base_url() const {
    return "http://127.0.0.1:" + std::to_string(port_);
  }

 private:
  void Serve() {
    std::unique_ptr<dsh::Connection> conn;
    const Status accepted = listener_->Accept(5000, &conn);
    if (!accepted.ok() || conn == nullptr) return;
    // 故意不读也不写：客户端的请求可能已经躺在 socket 缓冲里，回包永远不来。
    std::unique_lock<std::mutex> lock(mu_);
    cv_.wait_for(lock, std::chrono::seconds(15), [this] { return stop_; });
    lock.unlock();
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::mutex mu_;
  std::condition_variable cv_;
  bool stop_ = false;
  bool ok_ = false;
  std::uint16_t port_ = 0;
};

long long MsSince(std::chrono::steady_clock::time_point t0) {
  return static_cast<long long>(
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now() - t0)
          .count());
}

/// 200ms 后置位的取消探针（模拟用户按停止）。
struct DelayedCancel {
  std::atomic<bool> cancelled{false};
  std::thread thread;
  explicit DelayedCancel(int delay_ms) {
    thread = std::thread([this, delay_ms]() {
      std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms));
      cancelled.store(true);
    });
  }
  ~DelayedCancel() {
    if (thread.joinable()) thread.join();
  }
  std::function<bool()> probe() {
    return [this]() { return cancelled.load(); };
  }
};

dsh::LlmRequest MakeRequest(const std::string& base_url, int idle_timeout_ms) {
  dsh::LlmRequest req;
  req.base_url = base_url;
  req.api_key = "test-key";
  req.model = "mock-model";
  req.idle_timeout_ms = idle_timeout_ms;
  // anthropic 要求至少一条非 system 消息（openai 对空 messages 不校验）。
  dsh::LlmMessage user;
  user.role = "user";
  user.content = "hi";
  req.messages.push_back(std::move(user));
  return req;
}

const dsh::OpenAiClient::DeltaCallback kNoopDelta = [](const dsh::LlmDelta&) {
  return Status();
};

}  // namespace

RUN_TEST(LlmCancel_StreamIdleTimeoutProbeWakesRead) {
  SilentServer server;
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;
  dsh::ConnectOptions opt;
  opt.host = "127.0.0.1";
  opt.port = server.port();
  opt.timeout_ms = 2000;
  std::unique_ptr<dsh::Connection> conn;
  const Status connected = dsh::Connect(opt, &conn);
  EXPECT_TRUE(connected.ok());
  EXPECT_TRUE(conn != nullptr);
  if (conn == nullptr) return;

  dsh::StreamIdleTimeout watchdog;
  watchdog.Start(std::move(conn), 60000);  // 60s 空闲上限：只可能是探针让它返回
  DelayedCancel cancel(200);
  watchdog.SetCancelProbe(cancel.probe());

  char buf[64];
  std::size_t got = 0;
  const auto t0 = std::chrono::steady_clock::now();
  const Status st = watchdog.ReadSome(buf, sizeof(buf), &got);
  const long long ms = MsSince(t0);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == ErrorCode::kLlmAborted);
  EXPECT_EQ(got, std::size_t{0});
  EXPECT_TRUE(ms < 3000);  // 实测 ~200-300ms；旧实现要等 60s 超时
  EXPECT_TRUE(!watchdog.timed_out());
}

RUN_TEST(LlmCancel_OpenAiStreamAbortsOnProbeWhileWaiting) {
  SilentServer server;
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;
  dsh::LlmRequest req = MakeRequest(server.base_url(), 60000);
  DelayedCancel cancel(200);
  req.cancel_probe = cancel.probe();
  dsh::OpenAiClient client;
  const auto t0 = std::chrono::steady_clock::now();
  const Status st = client.Stream(req, kNoopDelta, nullptr);
  const long long ms = MsSince(t0);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == ErrorCode::kLlmAborted);
  EXPECT_TRUE(ms < 3000);  // 旧实现：等满 idle_timeout 60s（或 300s 默认）
}

RUN_TEST(LlmCancel_AnthropicStreamAbortsOnProbeWhileWaiting) {
  SilentServer server;
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;
  dsh::LlmRequest req = MakeRequest(server.base_url(), 60000);
  DelayedCancel cancel(200);
  req.cancel_probe = cancel.probe();
  dsh::AnthropicClient client;
  const auto t0 = std::chrono::steady_clock::now();
  const Status st = client.Stream(req, kNoopDelta, nullptr);
  const long long ms = MsSince(t0);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == ErrorCode::kLlmAborted);
  EXPECT_TRUE(ms < 3000);
}

RUN_TEST(LlmCancel_IdleTimeoutStillFiresWithoutProbe) {
  SilentServer server;
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;
  // 不装探针 + 很短的 idle 上限：原行为必须保持（kLlmTimeout，不是 kLlmAborted）。
  dsh::LlmRequest req = MakeRequest(server.base_url(), 300);
  dsh::OpenAiClient client;
  const auto t0 = std::chrono::steady_clock::now();
  const Status st = client.Stream(req, kNoopDelta, nullptr);
  const long long ms = MsSince(t0);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == ErrorCode::kLlmTimeout);
  EXPECT_TRUE(ms < 5000);
  EXPECT_TRUE(ms >= 250);
}

RUN_TEST(LlmCancel_ProbeAlreadyCancelledSkipsConnect) {
  // 127.0.0.1:1 没有监听者：若真的去 Connect 会失败（kTransport / 连接失败）。
  // 探针一开始就命中 → 必须在 Connect 之前返回 kLlmAborted。
  dsh::LlmRequest req = MakeRequest("http://127.0.0.1:1", 60000);
  std::atomic<bool> cancelled{true};
  req.cancel_probe = [&cancelled]() { return cancelled.load(); };
  dsh::OpenAiClient client;
  const Status st = client.Stream(req, kNoopDelta, nullptr);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == ErrorCode::kLlmAborted);
  dsh::AnthropicClient anthropic;
  const Status st2 = anthropic.Stream(req, kNoopDelta, nullptr);
  EXPECT_TRUE(!st2.ok());
  EXPECT_TRUE(st2.code() == ErrorCode::kLlmAborted);
}

RUN_TEST(LlmCancel_WriteAllCancellableHonoursProbe) {
  SilentServer server;
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;
  dsh::ConnectOptions opt;
  opt.host = "127.0.0.1";
  opt.port = server.port();
  opt.timeout_ms = 2000;
  std::unique_ptr<dsh::Connection> conn;
  const Status connected = dsh::Connect(opt, &conn);
  EXPECT_TRUE(connected.ok());
  if (conn == nullptr) return;
  std::atomic<bool> cancelled{true};
  const std::string payload(64 * 1024, 'x');
  const Status st = dsh::WriteAllCancellable(conn.get(), payload.data(), payload.size(),
                                             [&cancelled]() { return cancelled.load(); });
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == ErrorCode::kLlmAborted);
}
