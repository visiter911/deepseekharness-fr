// SPDX-License-Identifier: Apache-2.0
// tools/engine_smoke_probe.cc -- Android Engine 级探针第 0 步：能否在设备上起引擎并打通 HTTP。
//
// 目的：先证明「Engine 能在 Android/emulator 上创建 + listen + 应答一元端点」，
// 再谈标题 LLM / attempt replay 这类需要假 LLM 的场景。
//
// 只依赖 dsh_ffi 的 C ABI（libdsh_core.so），不碰任何生产源码。
#include <cstdio>
#include <cctype>
#include <cstring>
#include <string>

#include "dsh/ffi/api.h"

namespace {

/// 从 HTTP 响应字节里取 JSON 体（跳过头，找首个 '{'）。
std::string BodyOf(const char* resp) {
  if (resp == nullptr) return std::string();
  const char* p = std::strstr(resp, "\r\n\r\n");
  if (p == nullptr) return std::string();
  return std::string(p + 4);
}

int g_fail = 0;
void Check(bool ok, const char* what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what);
  if (!ok) ++g_fail;
}

}  // namespace

int main(int argc, char** argv) {
  const std::string home = argc > 1 ? argv[1] : "/data/local/tmp/dsh-probe-home";
  std::printf("[smoke] home=%s\n", home.c_str());

  dsh_config cfg;
  std::memset(&cfg, 0, sizeof cfg);
  cfg.home_dir = home.c_str();
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;  // 让 OS 分配
  char* err = nullptr;

  std::printf("[smoke] creating engine...\n");
  dsh_engine* engine = dsh_engine_create(&cfg, &err);
  if (engine == nullptr) {
    std::printf("[smoke] create FAILED: %s\n", err != nullptr ? err : "(no message)");
    if (err != nullptr) dsh_free(err);
    return 2;
  }
  std::printf("[smoke] created\n");
  Check(true, "engine created");

  std::printf("[smoke] starting...\n");
  // dsh_engine_start(engine, home_dir, cwd, llm_base_url, llm_api_key, llm_model,
  //                  default_workspace_root, err_out) -- 八个参数。
  // llm_base_url 指向本机假 LLM（emulator 里 10.0.2.2 是宿主机）。
  const char* llm_base = argc > 2 ? argv[2] : "http://10.0.2.2:18080/v1";
  const std::string cwd = home;
  const int started = dsh_engine_start(engine, home.c_str(), cwd.c_str(), llm_base,
                                       "probe-key", "probe-model", nullptr, &err);
  if (err != nullptr) { std::printf("[smoke] start err=%s\n", err); dsh_free(err); err = nullptr; }
  std::printf("[smoke] start rc=%d\n", started);
  Check(started == DSH_OK, "engine started");

  const unsigned short port = dsh_engine_port(engine);
  std::printf("[smoke] port=%u\n", static_cast<unsigned>(port));
  Check(port != 0, "listening port assigned");

  const char* token = dsh_engine_token(engine);
  std::printf("[smoke] token_len=%zu\n", token != nullptr ? std::strlen(token) : 0u);
  Check(token != nullptr && std::strlen(token) > 0, "launch token present");

  // ---- 凭据交换：GET /?token=... -> 303 + Set-Cookie（engine.cc:1990-2017）----
  std::string cookie;
  if (token != nullptr) {
    dsh::ffi::HttpCall call;
    call.method = "GET";
    call.path = "/?token=" + std::string(token);
    std::string resp;
    const bool handled = dsh::ffi::HandleHttpInProcess(engine, call, &resp);
    Check(handled, "credential exchange accepted");
    // 响应头大小写与换行都可能不同：统一小写后按 "set-cookie:" 找。
    std::string lower = resp;
    for (char& ch : lower) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    const std::size_t at = lower.find("set-cookie:");
    if (at != std::string::npos) {
      const std::size_t start = at + 11;
      std::size_t end = resp.find_first_of("\r\n", start);
      if (end == std::string::npos) end = resp.size();
      const std::string line = resp.substr(start, end - start);
      const std::size_t semi = line.find(';');
      cookie = line.substr(0, semi);
      while (!cookie.empty() && cookie.front() == ' ') cookie.erase(cookie.begin());
    }
    std::printf("[smoke] status=%.16s cookie_len=%zu\n", resp.c_str(), cookie.size());
    Check(!cookie.empty(), "session cookie issued");
  }

  // 一元端点：session/list。用 HandleHttpInProcess 直接交给进程内 Router
  // （不装 handler 时 dsh_engine_http 恒回 501 "not mounted"，见 api.h:74）。
  if (port != 0 && token != nullptr) {
    dsh::ffi::HttpCall call;
    call.method = "GET";
    call.path = "/api/session/list";
    call.cookie_header = cookie;
    call.method = "POST";
    call.body = "{\"_request\":{}}";  // kUnderscoreRequest（endpoints.cc:244）
    std::string resp;
    const bool handled = dsh::ffi::HandleHttpInProcess(engine, call, &resp);
    std::printf("[smoke] in-process handled=%d len=%zu\n", handled ? 1 : 0, resp.size());
    Check(handled, "in-process http accepted");
    const std::string body = BodyOf(resp.c_str());
    std::printf("[smoke] body[0..160]=%.160s\n", body.c_str());
    Check(body.find("not mounted") == std::string::npos, "router is mounted (not 501)");
    Check(body.find("\"ok\"") != std::string::npos || body.find("\"items\"") != std::string::npos,
          "session/list answered by router");
  }

  dsh_engine_stop(engine);
  dsh_engine_destroy(engine);
  std::printf("[smoke] done, failures=%d\n", g_fail);
  return g_fail == 0 ? 0 : 1;
}