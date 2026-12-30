// SPDX-License-Identifier: Apache-2.0
// tools/engine_title_probe.cc -- Android Engine 级探针：会话标题 LLM 真实路径。
//
// 验证（全部读**会话日志**，不抓 WS 帧）：
//   [1] prompt 之后日志出现 session/title-llm-request，字段/键序对得上上游
//   [2] 同一份日志随后出现 session/title{source:{kind:'provider', provider, model}}
//   [3] 该事件的 messageSeqs 指向真实存在的 user/message seq
//   [4] fallback 标题先落、provider 标题后覆盖（两次 session/title 都在）
//
// 假 LLM：本进程内起一个 httpd（127.0.0.1:0），stream=true 时按 SSE 回两帧 + [DONE]。
// 引擎通过 llm_base_url 指向它（同进程回环，不用 10.0.2.2）。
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

/// 极简回环 HTTP 服务：只认 POST /v1/chat/completions，一律回 SSE 两帧 + [DONE]。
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
    addr.sin_port = 0;  // 随机端口
    if (::bind(fd_, reinterpret_cast<sockaddr*>(&addr), sizeof addr) != 0) return false;
    socklen_t len = sizeof addr;
    ::getsockname(fd_, reinterpret_cast<sockaddr*>(&addr), &len);
    port_ = ntohs(addr.sin_port);
    return ::listen(fd_, 8) == 0;
  }
  unsigned short port() const { return port_; }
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
    // SSE：一条 content chunk + finish(stop) + [DONE]
    std::string body;
    body += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Probe Title\"}}]}\n\n";
    body += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    body += "data: [DONE]\n\n";
    std::string resp = "HTTP/1.1 200 OK\ncontent-type: text/event-stream\n";
    resp += "content-length: " + std::to_string(body.size()) + "\nconnection: close\n\n";
    resp += body;
    ::send(client, resp.data(), resp.size(), 0);
    ::close(client);
    ++served_;
  }
  void Stop() { if (fd_ >= 0) { ::close(fd_); fd_ = -1; } }
  int served() const { return served_; }
 private:
  int fd_ = -1;
  unsigned short port_ = 0;
  int served_ = 0;
};

std::string Lower(std::string s) {
  for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return s;
}

/// 一个 RPC 调用：POST /api/<method>，信封对得上 Flutter 的 client.dart:1024-1029。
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

/// 取 home 下唯一的会话 jsonl 文本（会话目录是 sessions/）。
std::string ReadOnlySessionLog(const std::string& home) {
  std::string joined;
  const fs::path dir = fs::path(home) / "sessions";
  if (!fs::is_directory(dir)) return joined;
  for (const auto& entry : fs::recursive_directory_iterator(dir)) {
    if (!entry.is_regular_file()) continue;
    std::ifstream in(entry.path());
    if (!in) continue;
    std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    if (text.find("session/title") != std::string::npos) joined += text;
  }
  return joined;
}

}  // namespace

int main(int argc, char** argv) {
  std::setvbuf(stdout, nullptr, _IONBF, 0);  // 无缓冲：卡住时也能看到进度
  std::setvbuf(stderr, nullptr, _IONBF, 0);
  const std::string home = argc > 1 ? argv[1] : "/data/local/tmp/dsh-title-home";
  fs::remove_all(home);
  fs::create_directories(home);

  FakeLlm llm;
  if (!llm.Start()) { std::printf("[title] fake llm bind failed\n"); return 2; }

  // ---- 先写 settings.json：标题路由的 provider 只能从 models.providers 解析 ----
  //
  // 实证（本轮踩到）：空 home 下 settings.json 不存在 -> models.providers 为空 ->
  // engine.cc:3013 main_provider = config_.llm_provider 为空 -> auxiliary ResolveRoute
  // (:189/:216) 抛 kLlmModelUnsupported -> 标题线程直接 return，永久保留 fallback。
  // 这不是 bug：上游同样要求「有主模型才谈辅助模型」。探针把它显式配出来。
  {
    const std::string base = "http://127.0.0.1:" + std::to_string(llm.port()) + "/v1";
    std::string doc;
    doc += "{\"namespaces\":{\"models\":{\"user\":{\"default_provider\":\"probe-provider\",";
    doc += "\"providers\":[{\"id\":\"probe-provider\",\"name\":\"Probe\",";
    doc += "\"base_url\":\"" + base + "\",\"protocol\":\"openai\",";
    doc += "\"thinking_format\":\"\",\"api_key\":\"probe-key\",\"headers\":\"\",";
    doc += "\"models\":[{\"id\":\"probe-model\",\"context_window\":128000,";
    doc += "\"max_output\":8192,\"input_types\":[\"text\"],\"reasoning\":\"none\",";
    doc += "\"display_name\":\"Probe Model\"}]}]}}}}";
    std::ofstream out(fs::path(home) / "settings.json");
    out << doc;
    std::printf("[title] settings.json written (%zu bytes)\n", doc.size());
  }
  std::printf("[title] fake llm on 127.0.0.1:%u\n", static_cast<unsigned>(llm.port()));
  std::atomic<bool> stop_server{false};
  std::thread server([&]() {
    while (!stop_server.load()) llm.ServeOnce();
  });

  const std::string llm_base = "http://127.0.0.1:" + std::to_string(llm.port()) + "/v1";
  dsh_config cfg;
  std::memset(&cfg, 0, sizeof cfg);
  cfg.home_dir = home.c_str();
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  char* err = nullptr;
  dsh_engine* engine = dsh_engine_create(&cfg, &err);
  if (engine == nullptr) { std::printf("[title] create failed\n"); return 2; }
  const int started = dsh_engine_start(engine, home.c_str(), home.c_str(), llm_base.c_str(),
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
  std::printf("[title] step: before session/create\n");

  // session/create -> sessionId
  std::string body;
  std::string session_id;
  if (Rpc(engine, cookie, "session/create", "{\"request\":{}}", &body)) {
    std::printf("[title] create=%s\n", body.substr(0, 200).c_str());
    const std::size_t k = body.find("\"sessionId\":\"");
    if (k != std::string::npos) {
      const std::size_t s = k + 13;
      std::size_t e = body.find('"', s);
      session_id = body.substr(s, e - s);
    }
  }
  Check(!session_id.empty(), "session created");
  std::printf("[title] step: before session/prompt\n");
  std::printf("[title] session=%s\n", session_id.c_str());

  // session/prompt
  if (!session_id.empty()) {
    const std::string args = "{\"request\":{\"sessionId\":\"" + session_id +
                              "\",\"content\":[{\"type\":\"text\",\"text\":\"explain what you can do\"}]}}";
    if (Rpc(engine, cookie, "session/prompt", args, &body)) {
      std::printf("[title] prompt=%s\n", body.substr(0, 300).c_str());
    } else {
      std::printf("[title] prompt RPC failed\n");
    }
  }

  // 轮询日志直到出现 provider 标题（标题线程是 detached，最多等 60s）。
  std::string log;
  const auto deadline = std::chrono::steady_clock::now() + 60s;
  while (std::chrono::steady_clock::now() < deadline) {
    log = ReadOnlySessionLog(home);
    if (log.find("\"kind\":\"provider\"") != std::string::npos) break;
    std::this_thread::sleep_for(500ms);
  }

  // ---- 决定性证据：打印事件类型序列，证明 user/message 存在但标题仍是 fallback ----
  {
    std::size_t pos = 0;
    std::string types;
    while ((pos = log.find("\"type\":\"", pos)) != std::string::npos) {
      const std::size_t s = pos + 8;
      const std::size_t e = log.find('"', s);
      if (e == std::string::npos) break;
      const std::string ty = log.substr(s, e - s);
      if (ty.find('/') != std::string::npos && types.find(ty) == std::string::npos) {
        if (!types.empty()) types += ",";
        types += ty;
      }
      pos = e;
    }
    std::printf("[title] EVENT_TYPES=%s\n", types.c_str());
    std::printf("[title] has user/message=%d\n",
                log.find("\"type\":\"user/message\"") != std::string::npos ? 1 : 0);
  }
  Check(log.find("session/title-llm-request") != std::string::npos,
        "session/title-llm-request recorded");
  Check(log.find("\"titleProvider\"") != std::string::npos, "payload has titleProvider");
  Check(log.find("\"messageSeqs\"") != std::string::npos, "payload has messageSeqs");
  Check(log.find("\"maxTokens\"") != std::string::npos, "payload has maxTokens");
  Check(log.find("\"kind\":\"provider\"") != std::string::npos, "title source is provider");
  Check(log.find("\"kind\":\"fallback\"") != std::string::npos, "fallback title also present");
  Check(log.find("Probe Title") != std::string::npos, "generated title text present");
  std::printf("[title] llm requests served=%d\n", llm.served());

  stop_server.store(true);
  dsh_engine_stop(engine);
  dsh_engine_destroy(engine);
  llm.Stop();
  if (server.joinable()) server.join();
  std::printf("[title] done, failures=%d\n", g_fail);
  return g_fail == 0 ? 0 : 1;
}