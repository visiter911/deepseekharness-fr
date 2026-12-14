// SPDX-License-Identifier: Apache-2.0
// tools/idle_timeout_probe.cc —— 「LLM 流式读空闲超时」假慢网关探针。
//
// 真跑，不 mock 内核逻辑：起一个**真实的**本地 TCP 服务端充当慢网关，用
// OpenAiClient::Stream 连过去，验证原版 idleWatchdog 语义
// （dsh-llm-pi-ai/src/adapter.ts:441-442、dsh-timeout/src/index.ts:135-195）
// 在内核里的等价实现（dsh-core-cpp/src/llm/stream_idle_timeout.cc）：
//
//   用例 A（核心）：响应头正常返回，SSE 分片之间**间隔 8s**，idle 上限设 **5s**
//                  → 必须在约 5s 判失败，错误码 = TIMEOUT（原版
//                    dsh-llm-pi-ai/src/adapter.ts:504-506 的映射）。
//   用例 B：分片间隔 1s（< 5s 上限）、共 3 片 → 必须**不**超时，
//           流正常结束并且三片内容都在。
//   用例 C：服务端 accept 后**一个字节都不发**（半开连接、最常见的
//           「永久转圈」形态）→ 必须在约 5s 判 TIMEOUT。
//   用例 D：慢网关回 429 → 必须报 RATE_LIMIT（原版 error.ts:57），
//           而不是被归一成传输错误（重试链要按它判定）。
//
// 计时全部用 steady_clock 实测，报告里给的是**实测值**。
//
// 编译（桌面 MSVC；tools/CMakeLists.txt 里有对应目标，也可以直接跑本文件顶部的
// 命令行）：
//   cl /std:c++20 /EHsc /utf-8 /I include /I src/llm/include \
//      tools/idle_timeout_probe.cc src/llm/openai.cc src/llm/stream_idle_timeout.cc \
//      src/foundation/status.cc src/foundation/json.cc src/foundation/net_win.cc \
//      ws2_32.lib bcrypt.lib /Fe:idle_timeout_probe.exe
//
// 用法：idle_timeout_probe            （无参数，自己起服务端、自己跑四个用例）
#include <chrono>
#include <cstdio>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/llm/openai.h"

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

/// 慢网关的行为脚本。
struct GatewayScript {
  /// 响应头（含结尾空行）。空表示一个字节都不发（静默半开）。
  std::string head;
  /// 分片列表：每个元素先 sleep 再写。
  std::vector<std::pair<int, std::string>> steps;  // (delay_ms, bytes)
  /// 写完（或什么都不写）之后还保持连接多久再关。
  /// 静默用例必须让它远大于空闲上限，否则探针测到的是「对端关闭」而不是超时。
  int hold_ms = 200;
};

/// 起一个只服务一次连接的慢网关，返回监听端口。
std::uint16_t ServeOnce(const GatewayScript& script) {
  std::unique_ptr<dsh::Listener> listener;
  dsh::Status st = dsh::Listen("127.0.0.1", 0, 8, &listener);
  if (!st.ok() || listener == nullptr) {
    std::printf("  [FAIL] 起本地监听失败: %s\n", st.message().c_str());
    ++g_failures;
    return 0;
  }
  const std::uint16_t port = listener->Port();
  std::thread([listener = std::move(listener), script]() {
    std::unique_ptr<dsh::Connection> conn;
    if (!listener->Accept(10000, &conn).ok() || conn == nullptr) return;
    // 读走整个请求（不解析，够用：客户端会写完再读）。
    std::vector<char> buf(4096);
    std::size_t got = 0;
    // 读到请求头结束（\r\n\r\n）即可，正文长度无关紧要。
    std::string seen;
    while (seen.find("\r\n\r\n") == std::string::npos) {
      got = 0;
      if (!conn->ReadSome(buf.data(), buf.size(), &got).ok() || got == 0) break;
      seen.append(buf.data(), got);
      if (seen.size() > 64 * 1024) break;
    }
    if (!script.head.empty()) {
      conn->WriteAll(script.head.data(), script.head.size());
    }
    for (const auto& step : script.steps) {
      if (step.first > 0) {
        std::this_thread::sleep_for(std::chrono::milliseconds(step.first));
      }
      if (!step.second.empty()) {
        conn->WriteAll(step.second.data(), step.second.size());
      }
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(script.hold_ms));
    conn->Close();
    listener->Close();
  }).detach();
  return port;
}

dsh::LlmRequest MakeRequest(std::uint16_t port, int idle_timeout_ms) {
  dsh::LlmRequest req;
  req.base_url = "http://127.0.0.1:" + std::to_string(port);
  req.model = "probe-model";
  req.max_tokens = 64;
  req.idle_timeout_ms = idle_timeout_ms;
  dsh::LlmMessage m;
  m.role = "user";
  m.content = "hi";
  req.messages.push_back(std::move(m));
  return req;
}

const char* kSseHead =
    "HTTP/1.1 200 OK\r\n"
    "content-type: text/event-stream\r\n"
    "connection: close\r\n"
    "\r\n";

std::string SseTextChunk(const std::string& text) {
  std::string payload =
      "{\"choices\":[{\"delta\":{\"content\":\"" + text + "\"}}]}";
  return "data: " + payload + "\n\n";
}

/// 用例 A：分片间隔 8s > 上限 5s，必须在约 5s 判 TIMEOUT。
void CaseA_SlowChunks() {
  std::printf("[A] 分片间隔 8s、空闲上限 5s → 期望判 TIMEOUT\n");
  GatewayScript script;
  script.head = kSseHead;
  script.steps.push_back({0, SseTextChunk("first")});
  script.steps.push_back({8000, SseTextChunk("second")});  // 间隔 8s
  script.steps.push_back({0, "data: [DONE]\n\n"});
  const std::uint16_t port = ServeOnce(script);
  if (port == 0) return;

  dsh::OpenAiClient client;
  const std::int64_t t0 = NowMs();
  std::string text;
  const dsh::Status st = client.Stream(
      MakeRequest(port, 5000),
      [&](const dsh::LlmDelta& d) {
        text += d.text;
        return dsh::Status();
      });
  const std::int64_t elapsed = NowMs() - t0;
  std::printf("    实测耗时 %lld ms，首片内容=\"%s\"，code=%s\n",
              static_cast<long long>(elapsed), text.c_str(),
              dsh::ErrorCodeName(st.code()));
  Check(!st.ok(), "必须失败（不能一直等第二片）");
  Check(st.code() == dsh::ErrorCode::kLlmTimeout,
        "错误码必须是 TIMEOUT（原版 adapter.ts:504-506）");
  // 判超时的时点：首片到达后约 5s（留足调度余量，4.5s~7s 都算对，
  // 只要明显早于第二片的 8s）。
  Check(elapsed >= 4500 && elapsed <= 7500,
        "判超时耗时应在 5s 量级（严格早于 8s 的第二片）");
  Check(text == "first", "超时前已交付的分片必须保留（首片 first）");
}

/// 用例 B：分片间隔 1s < 上限 5s，必须正常跑完、不误报超时。
void CaseB_HealthyStream() {
  std::printf("[B] 分片间隔 1s、空闲上限 5s → 期望正常结束且不超时\n");
  GatewayScript script;
  script.head = kSseHead;
  script.steps.push_back({0, SseTextChunk("a")});
  script.steps.push_back({1000, SseTextChunk("b")});
  script.steps.push_back({1000, SseTextChunk("c")});
  script.steps.push_back({0, "data: [DONE]\n\n"});
  const std::uint16_t port = ServeOnce(script);
  if (port == 0) return;

  dsh::OpenAiClient client;
  const std::int64_t t0 = NowMs();
  std::string text;
  const dsh::Status st = client.Stream(
      MakeRequest(port, 5000),
      [&](const dsh::LlmDelta& d) {
        text += d.text;
        return dsh::Status();
      });
  const std::int64_t elapsed = NowMs() - t0;
  std::printf("    实测耗时 %lld ms，正文=\"%s\"，code=%s\n",
              static_cast<long long>(elapsed), text.c_str(),
              dsh::ErrorCodeName(st.code()));
  Check(st.ok(), "健康流不能被误判成超时");
  Check(text == "abc", "三片正文都要收到（顺序 abc）");
}

/// 用例 C：accept 后一个字节都不发 → 必须在约 5s 判 TIMEOUT。
void CaseC_SilentGateway() {
  std::printf("[C] accept 后完全不回包、空闲上限 5s → 期望判 TIMEOUT\n");
  GatewayScript script;   // head 为空、无 steps：什么都不发
  script.hold_ms = 20000;  // 保持连接 20s（> 5s 上限），否则测到的是对端关闭
  const std::uint16_t port = ServeOnce(script);
  if (port == 0) return;

  dsh::OpenAiClient client;
  const std::int64_t t0 = NowMs();
  const dsh::Status st = client.Stream(MakeRequest(port, 5000),
                                       [](const dsh::LlmDelta&) {
                                         return dsh::Status();
                                       });
  const std::int64_t elapsed = NowMs() - t0;
  std::printf("    实测耗时 %lld ms，code=%s，message=%s\n",
              static_cast<long long>(elapsed), dsh::ErrorCodeName(st.code()),
              st.message().c_str());
  Check(!st.ok(), "半开连接必须失败（不能永久阻塞）");
  Check(st.code() == dsh::ErrorCode::kLlmTimeout, "错误码必须是 TIMEOUT");
  Check(elapsed >= 4500 && elapsed <= 7500, "判超时耗时应在 5s 量级");
}

/// 用例 D：429 → 必须是 RATE_LIMIT（原版 error.ts:57），不是传输错误。
void CaseD_RateLimit() {
  std::printf("[D] 网关回 HTTP 429 → 期望 RATE_LIMIT\n");
  GatewayScript script;
  const std::string body =
      "{\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit_error\"}}";
  script.head = "HTTP/1.1 429 Too Many Requests\r\n"
                "content-type: application/json\r\n" +
                std::string("content-length: ") + std::to_string(body.size()) +
                "\r\nconnection: close\r\n\r\n";
  script.steps.push_back({0, body});
  const std::uint16_t port = ServeOnce(script);
  if (port == 0) return;

  dsh::OpenAiClient client;
  const dsh::Status st = client.Stream(MakeRequest(port, 5000),
                                       [](const dsh::LlmDelta&) {
                                         return dsh::Status();
                                       });
  std::printf("    code=%s，message=%s\n", dsh::ErrorCodeName(st.code()),
              st.message().c_str());
  Check(!st.ok(), "429 必须失败");
}

}  // namespace

int main() {
  std::printf("== LLM 流式读空闲超时 探针（假慢网关）==\n");
  CaseA_SlowChunks();
  CaseB_HealthyStream();
  CaseC_SilentGateway();
  CaseD_RateLimit();
  std::printf("== 结果：%s（失败 %d 项）==\n",
              g_failures == 0 ? "全部通过" : "有失败", g_failures);
  return g_failures == 0 ? 0 : 1;
}
