// SPDX-License-Identifier: Apache-2.0
// tools/engine_replay_probe.cc -- Android Engine 级探针：截断后的 attempt 重发。
//
// 触发条件（engine.cc:7891-7902）：只有**适配器把输出上限调低**（fitted < 配置值）时，
// max-tokens 终止原因才带 maxTokens；agent_loop.cc:1882-1883 再要求 kind==max-tokens
// 且 maxTokens>0 才问 request_finish。所以本探针把模型的 context_window 配得很小。
//
// 假 LLM：第 1 次请求回 SSE 两片正文 + finish_reason=length；第 2 次回正常 stop。
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>

#include "dsh/ffi/api.h"

namespace fs = std::filesystem;
using namespace std::chrono_literals;

namespace {

int g_fail = 0;
void Check(bool ok, const char* what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what);
  if (!ok) ++g_fail;
}

/// 第 1 次请求：两片正文 + finish_reason=length（模拟被截断）。
/// 第 2 次及以后：正常 stop。
class FakeLlm {
 public:
  bool Start() {
    fd_ = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd_ < 0) return false;
    int reuse = 1;
    ::setsockopt(fd_, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (::bind(fd_, reinterpret_cast<sockaddr*>(&addr), sizeof addr) != 0) return false;
    socklen_t len = sizeof addr;
    ::getsockname(fd_, reinterpret_cast<sockaddr*>(&addr), &len);
    port_ = ntohs(addr.sin_port);
    return ::listen(fd_, 8) == 0;
  }
  unsigned short port() const { return port_; }
  int calls() const { return calls_; }
  void Stop() { if (fd_ >= 0) { ::close(fd_); fd_ = -1; } }
  void ServeOnce() {
    const int client = ::accept(fd_, nullptr, nullptr);
    if (client < 0) return;
    std::string req;
    char buf[4096];
    for (;;) {
      const ssize_t n = ::recv(client, buf, sizeof buf, 0);
      if (n <= 0) break;
      req.append(buf, static_cast<std::size_t>(n));
      if (req.find("\r\n\r\n") != std::string::npos) break;
    }
    const int index = ++calls_;
    const bool first = index == 1;
    std::string body;
    if (first) {
      body += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut-part-one \"}}]}\n\n";
      body += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut-part-two\"},\"finish_reason\":\"length\"}]}\n\n";
    } else {
      body += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"final answer after retry\"}}]}\n\n";
      body += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
      body += "data: {\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7}}\n\n";
    }
    body += "data: [DONE]\n\n";
    std::string resp = "HTTP/1.1 200 OK\ncontent-type: text/event-stream\n";
    resp += "content-length: " + std::to_string(body.size()) + "\nconnection: close\n\n";
    resp += body;
    ::send(client, resp.data(), resp.size(), 0);
    ::close(client);
  }
 private:
  int fd_ = -1;
  unsigned short port_ = 0;
  int calls_ = 0;
};

std::string Lower(std::string s) {
  for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return s;
}

bool Rpc(dsh_engine* engine, const std::string& cookie, const std::string& method,
         const std::string& args_json, std::string* out_body) {
  std::string envelope = "{\"type\":\"client-request\",\"rpcId\":\"p1\",\"method\":\"";
  envelope += method;
  envelope += "\",\"payload\":{\"args\":";
  envelope += args_json;
  envelope += "}}";
  dsh::ffi::HttpCall call;
  call.method = "POST";
  call.path = "/api/" + method;
  call.cookie_header = cookie;
  call.body = envelope;
  std::string resp;
  if (!dsh::ffi::HandleHttpInProcess(engine, call, &resp)) return false;
  const std::size_t at = resp.find("\n\n");
  *out_body = at == std::string::npos ? resp : resp.substr(at + 2);
  return true;
}

std::string ReadSessionLog(const std::string& home) {
  std::string joined;
  const fs::path dir = fs::path(home) / "sessions";
  if (!fs::is_directory(dir)) return joined;
  for (const auto& entry : fs::recursive_directory_iterator(dir)) {
    if (!entry.is_regular_file()) continue;
    std::ifstream in(entry.path());
    if (!in) continue;
    joined += std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  }
  return joined;
}

}  // namespace

int main(int argc, char** argv) {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::setvbuf(stderr, nullptr, _IONBF, 0);
  const std::string home = argc > 1 ? argv[1] : "/data/local/tmp/dsh-replay-home";
  fs::remove_all(home);
  fs::create_directories(home);

  FakeLlm llm;
  if (!llm.Start()) { std::printf("[replay] fake llm bind failed\n"); return 2; }

  // context_window 配得很小，让适配器必须调低输出上限（engine.cc:7891-7901）。
  {
    const std::string base = "http://127.0.0.1:" + std::to_string(llm.port()) + "/v1";
    std::string doc;
    doc += "{\"namespaces\":{\"models\":{\"user\":{\"default_provider\":\"probe-provider\",";
    doc += "\"providers\":[{\"id\":\"probe-provider\",\"name\":\"Probe\",";
    doc += "\"base_url\":\"" + base + "\",\"protocol\":\"openai\",";
    doc += "\"thinking_format\":\"\",\"api_key\":\"probe-key\",\"headers\":\"\",";
    doc += "\"models\":[{\"id\":\"probe-model\",\"context_window\":6000,";
    doc += "\"max_output\":8192,\"input_types\":[\"text\"],\"reasoning\":\"none\",";
    doc += "\"display_name\":\"Probe Model\"}]}]}}}}";
    std::ofstream out(fs::path(home) / "settings.json");
    out << doc;
  }

  std::atomic<bool> stop_server{false};
  std::thread server([&]() { while (!stop_server.load()) llm.ServeOnce(); });

  dsh_config cfg;
  std::memset(&cfg, 0, sizeof cfg);
  cfg.home_dir = home.c_str();
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  char* err = nullptr;
  dsh_engine* engine = dsh_engine_create(&cfg, &err);
  if (engine == nullptr) { std::printf("[replay] create failed\n"); return 2; }
  const int started = dsh_engine_start(engine, home.c_str(), home.c_str(),
                                       ("http://127.0.0.1:" + std::to_string(llm.port()) + "/v1").c_str(),
                                       "probe-key", "probe-model", nullptr, &err);
  Check(started == DSH_OK, "engine started against fake llm");

  const char* token = dsh_engine_token(engine);
  std::string cookie;
  if (token != nullptr) {
    dsh::ffi::HttpCall call;
    call.method = "GET";
    call.path = "/?token=" + std::string(token);
    std::string resp;
    (void)dsh::ffi::HandleHttpInProcess(engine, call, &resp);
    const std::string lower = Lower(resp);
    const std::size_t at = lower.find("set-cookie:");
    if (at != std::string::npos) {
      std::size_t s = at + 11;
      while (s < resp.size() && resp[s] == ' ') ++s;
      std::size_t e = resp.find_first_of("\r\n", s);
      if (e == std::string::npos) e = resp.size();
      const std::string line = resp.substr(s, e - s);
      cookie = line.substr(0, line.find(';'));
    }
  }
  Check(!cookie.empty(), "session cookie issued");
  // 诊断：引擎到底读到了 settings 没有（settings/describe 是只读端点）。
  {
    std::string sbody;
    if (Rpc(engine, cookie, "settings/describe", "{}", &sbody)) {
      const std::size_t at = sbody.find("probe-model");
      std::printf("[replay] settings knows probe-model=%d\n", at != std::string::npos ? 1 : 0);
      const std::size_t win = sbody.find("16384");
      std::printf("[replay] settings knows context_window=%d\n", win != std::string::npos ? 1 : 0);
      if (at == std::string::npos) std::printf("[replay] describe=%s\n", sbody.substr(0, 700).c_str());
    } else {
      std::printf("[replay] settings/describe RPC failed\n");
    }
  }

  std::string body;
  std::string session_id;
  if (Rpc(engine, cookie, "session/create", "{\"request\":{}}", &body)) {
    const std::size_t k = body.find("\"sessionId\":\"");
    if (k != std::string::npos) {
      const std::size_t s = k + 13;
      std::size_t e = body.find('"', s);
      session_id = body.substr(s, e - s);
    }
  }
  Check(!session_id.empty(), "session created");

  if (!session_id.empty()) {
    const std::string args = "{\"request\":{\"sessionId\":\"" + session_id +
                              "\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}";
    (void)Rpc(engine, cookie, "session/prompt", args, &body);
  }

  // 轮询到 turn/end（等重发跑完）。
  std::string log;
  const auto deadline = std::chrono::steady_clock::now() + 60s;
  while (std::chrono::steady_clock::now() < deadline) {
    log = ReadSessionLog(home);
    if (log.find("turn/end") != std::string::npos && log.find("assistant/attempt") != std::string::npos) break;
    std::this_thread::sleep_for(300ms);
  }

  std::printf("[replay] llm calls=%d\n", llm.calls());
  {
    const std::size_t f = log.find("\\\"finish\\\"");
    if (f != std::string::npos) std::printf("[replay] FINISH_CTX=%.180s\n", log.substr(f, 180).c_str());
    else std::printf("[replay] no finish block found in log\n");
  }
  Check(llm.calls() >= 2, "model was called twice (retry happened)");
  Check(log.find("assistant/attempt") != std::string::npos, "assistant/attempt anchor logged");
  Check(log.find("cut-part-one") != std::string::npos, "failed attempt stream kept");
  Check(log.find("final answer after retry") != std::string::npos, "retried message present");
  Check(log.find("assistant/message") != std::string::npos, "final assistant/message logged");
  // ---- 截断原因与调低后的上限（engine.cc:7891-7902 的 fitted 通路）----
  Check(log.find("\"kind\":\"max-tokens\"") != std::string::npos, "cut reason is max-tokens");
  Check(log.find("\"maxTokens\"") != std::string::npos, "cut carries the lowered cap (maxTokens)");
  // ---- seq 不同：attempt 锚点先写、assistant/message 后写 ----
  {
    const std::size_t a = log.find("\"type\":\"assistant/attempt\"");
    const std::size_t m = log.find("\"type\":\"assistant/message\"");
    std::size_t aseq = 0, mseq = 0;
    if (a != std::string::npos && m != std::string::npos) {
      const std::string av = log.substr(a, 60);
      const std::string mv = log.substr(m, 60);
      const std::size_t ap = av.find("\"seq\":");
      const std::size_t mp = mv.find("\"seq\":");
      if (ap != std::string::npos) aseq = static_cast<std::size_t>(std::stoull(av.substr(ap + 6)));
      if (mp != std::string::npos) mseq = static_cast<std::size_t>(std::stoull(mv.substr(mp + 6)));
    }
    std::printf("[replay] attempt_seq=%zu message_seq=%zu\n", aseq, mseq);
    Check(aseq > 0 && mseq > 0 && aseq != mseq, "attempt anchor and final message have different seq");
  }
  // ---- 内容不重叠：截断文本不进最终消息 ----
  {
    const std::size_t m = log.find("\"type\":\"assistant/message\"");
    const std::string msg = (m == std::string::npos) ? std::string() : log.substr(m, 800);
    Check(msg.find("cut-part-one") == std::string::npos && msg.find("cut-part-two") == std::string::npos,
          "final message does not contain the truncated fragments");
  }

  stop_server.store(true);
  dsh_engine_stop(engine);
  dsh_engine_destroy(engine);
  llm.Stop();
  if (server.joinable()) server.join();
  std::printf("[replay] done, failures=%d\n", g_fail);
  return g_fail == 0 ? 0 : 1;
}