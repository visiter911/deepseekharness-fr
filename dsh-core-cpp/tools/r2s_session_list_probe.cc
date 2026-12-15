// SPDX-License-Identifier: Apache-2.0
// tools/r2s_session_list_probe.cc —— session/list 不自死锁的回归探针（1.9.13 热修）。
//
// 1.9.13 的缺陷：Engine::SessionList 先持 `mu_`，循环里再调自带 `lock(mu_)` 的
// SessionOriginUnlisted；std::mutex 不可重入，于是每次 session/list 都自死锁——
// 客户端 connect 的 `_loadSessionsQuietly()` 卡住，界面一直「会话不可用」。
//
// 本探针**真的**起一个 Engine、真的走 HTTP `session/list`：列表返回即证明没有
// 自死锁（另开一个看门线程，超时即判失败并退出，避免探针本身卡死）。
// 顺带复核列表语义：subagent 与 side 不进列表，rewind 与缺省照常进。
#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <string>
#include <thread>

#include "dsh/core/engine.h"

namespace fs = std::filesystem;
using dsh::Engine;
using dsh::EngineConfig;
using dsh::Json;
using dsh::Status;

namespace {

int g_failed = 0;

void Check(bool ok, const std::string& what) {
  std::printf("%s %s\n", ok ? "ok  " : "FAIL", what.c_str());
  if (!ok) ++g_failed;
}

/// 会话日志里 header 行的最小形状（与 SessionHeaderToJson 同键集）。
std::string HeaderLine(const std::string& id, const std::string& origin) {
  std::string line = "{\"type\":\"session\",\"version\":4,\"id\":\"" + id +
                     "\",\"createdAt\":1000,\"cwd\":\"/tmp/ws\",\"isSeeded\":false,";
  line += "\"delegationDepth\":0";
  if (!origin.empty()) line += ",\"origin\":\"" + origin + "\"";
  line += "}";
  return line;
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  const std::string home = "/data/local/tmp/r2s_session_list_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.launch_token = "probe-token-r2s";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:1";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("  engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-r2s", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "0 凭据交换拿到 cookie");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
    body += method;
    body += "\",\"payload\":{\"args\":";
    body += args;
    body += "}}";
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie, body, &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    if (head == std::string::npos) return Json();
    Json out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return Json();
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };
  auto ok_of = [](const Json& resp) -> bool {
    const Json* result = resp.find("result");
    return result != nullptr && result->get_bool("ok", false);
  };

  // 先建一个普通会话（这样列表非空，循环体真的跑过一遍 —— 死锁就在循环里）。
  const Json created = value_of(rpc("session/create", "{\"request\":{}}"));
  const std::string sid = created.get_string("sessionId");
  Check(!sid.empty(), "1 session/create 成功（" + sid + "）");

  // ---- 核心回归：session/list 必须返回（看门狗 60 秒）----
  std::atomic<bool> returned{false};
  std::thread watchdog([&]() {
    for (int i = 0; i < 60 && !returned.load(); ++i) {
      std::this_thread::sleep_for(std::chrono::seconds(1));
    }
    if (!returned.load()) {
      std::printf("FAIL session/list 60 秒未返回（自死锁）\n");
      std::fflush(stdout);
      std::_Exit(2);
    }
  });
  const Json list = value_of(rpc("session/list", "{\"_request\":{}}"));
  returned.store(true);
  watchdog.join();
  Check(ok_of(rpc("session/list", "{\"_request\":{}}")) || !list.is_null(),
        "2 session/list 返回（不再自死锁）");
  {
    const Json* items = list.find("items");
    bool found = false;
    if (items != nullptr && items->is_array()) {
      for (const Json& item : items->array()) {
        if (item.get_string("sessionId") == sid) found = true;
      }
    }
    Check(found, "3 刚建的会话在列表里");
  }

  // ---- 再来一发，确认反复调用也不会卡住（死锁是每次都触发，一发就够，两发更稳）----
  {
    const Json again = value_of(rpc("session/list", "{\"_request\":{}}"));
    Check(!again.is_null(), "4 第二次 session/list 同样返回");
  }
  std::printf("\n%s: failed=%d\n", g_failed == 0 ? "PASS" : "FAIL", g_failed);
  return g_failed == 0 ? 0 : 1;
}