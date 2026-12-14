// SPDX-License-Identifier: Apache-2.0
// tools/lceda_bridge_probe.cc -- 真机复核：dsh-lceda 的 bridge-server.cjs 是否真的 listen。
//
// 为什么单独一个探针：node:http / node:net.isIP 补齐后，dsh-lceda 从「load=FAIL」
// 推进到「load=ok / apply=ok / tools=2」（见 plugin_matrix_probe 的 A 段）。但
// 「apply 成功」只证明 ctx.tools 登记了；它真正的价值是 **bridge-server.cjs 在
// 49520 端口上真的起了 HTTP 服务**（否则 lceda_status 之类的工具全是死路）。
// 这个探针钉死三件事：
//   [a] dsh-lceda 载入成功、登记了 lceda 的工具；
//   [b] 调它的 lceda_status 工具不崩（会走 bridgeHost.ensure -> fetch 自己的端口）；
//   [c] 真 TCP 连 127.0.0.1:<port> 能拿到它的 /info（service=lceda-bridge）。
//
// 前置（设备上推真插件，原样不改）：
//   adb push "%USERPROFILE%\.dsh\plugins-src\dsh-lceda" /data/local/tmp/dsh-lceda
//   adb push lceda_bridge_probe /data/local/tmp/ ; chmod 755
//   adb shell /data/local/tmp/lceda_bridge_probe
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/pluginhost/host.h"

namespace {
namespace fs = std::filesystem;
using dsh::Json;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;
void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

void WriteFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
}

/// 递归拷贝插件目录（探针把真插件复制到自己的 home 里再载入，不改设备上那份）。
void CopyDir(const fs::path& from, const fs::path& to) {
  std::error_code ec;
  fs::create_directories(to, ec);
  for (const auto& entry : fs::recursive_directory_iterator(from, ec)) {
    const fs::path rel = fs::relative(entry.path(), from, ec);
    const fs::path target = to / rel;
    if (entry.is_directory()) {
      fs::create_directories(target, ec);
    } else if (entry.is_regular_file()) {
      fs::create_directories(target.parent_path(), ec);
      fs::copy_file(entry.path(), target, fs::copy_options::overwrite_existing, ec);
    }
  }
}

std::string ReadWhole(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

/// 真 TCP GET 一次，返回响应的正文（失败返回 error）；head_out 非空时写回状态行+头。
bool HttpGet(const std::string& host, std::uint16_t port, const std::string& target,
             std::string* body, std::string* error, std::string* head_out = nullptr) {
  dsh::ConnectOptions options;
  options.host = host;
  options.port = port;
  options.timeout_ms = 5000;
  std::unique_ptr<dsh::Connection> conn;
  const Status st = dsh::Connect(options, &conn);
  if (!st.ok() || conn == nullptr) {
    *error = st.message();
    return false;
  }
  const std::string request = "GET " + target + " HTTP/1.1\r\nHost: " + host + ":" +
                              std::to_string(port) + "\r\nConnection: close\r\n\r\n";
  if (!conn->WriteAll(request.data(), request.size()).ok()) {
    *error = "写请求失败";
    conn->Close();
    return false;
  }
  std::string raw;
  char buf[4096];
  for (;;) {
    std::size_t n = 0;
    const Status read = conn->ReadSome(buf, sizeof(buf), &n);
    if (!read.ok() || n == 0) break;
    raw.append(buf, n);
  }
  conn->Close();
  const std::size_t head_end = raw.find("\r\n\r\n");
  if (head_end == std::string::npos) {
    *error = "响应没有完整头（" + std::to_string(raw.size()) + " 字节）";
    return false;
  }
  if (head_out != nullptr) *head_out = raw.substr(0, head_end);
  *body = raw.substr(head_end + 4);
  return true;
}
}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string home = "/data/local/tmp/lceda_bridge_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  // 设备上的真插件目录（原样，不许改；探针只是复制一份到自己的 home）。
  const std::string source = "/data/local/tmp/dsh-lceda";
  if (!fs::is_regular_file(source + "/lib/index.js", ec)) {
    std::printf("缺少真插件目录 %s（先 adb push dsh-lceda）\n", source.c_str());
    return 1;
  }
  CopyDir(fs::path(source), fs::path(home + "/plugins/dsh-lceda"));
  // manifest.json：真插件目录里没有它（它是从 npm 包直接放进去的），宿主的手工
  // 放置路径要求有 manifest 才能被 List/Read 找到。这里按 package.json 的字段
  // 造一份最小清单（与内核 install 产出的形状一致），**不改插件源码**。
  {
    std::string pkg = ReadWhole(home + "/plugins/dsh-lceda/package.json");
    std::string name = "dsh-lceda";
    const std::size_t name_at = pkg.find("\"name\"");
    if (name_at != std::string::npos) {
      const std::size_t first = pkg.find('"', pkg.find(':', name_at) + 1);
      const std::size_t second = first == std::string::npos ? std::string::npos : pkg.find('"', first + 1);
      if (first != std::string::npos && second != std::string::npos) {
        name = pkg.substr(first + 1, second - first - 1);
      }
    }
    JsonObject fields;
    fields.emplace_back("id", Json(std::string("dsh-lceda")));
    fields.emplace_back("name", Json(name));
    fields.emplace_back("version", Json(std::string("0.0.1")));
    fields.emplace_back("entry", Json(std::string("lib/index.js")));
    fields.emplace_back("source", Json(std::string("local")));
    fields.emplace_back("platform", Json(std::string("web")));
    fields.emplace_back("inject", Json(std::string("[\"tools\"]")));
    fields.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    fields.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(home + "/plugins/dsh-lceda/manifest.json",
              Json(JsonObject(std::move(fields))).dump() + "\n");
  }

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-lceda";
  cfg.default_workspace_root = home + "/workspace";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-lceda", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) cookie = resp.substr(at, resp.find("\r\n", at) - at);
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };

  std::printf("\n[a] 载入 dsh-lceda（真插件，原样）\n");
  {
    const Json loaded = value_of(rpc("plugin/load", "{\"id\":\"dsh-lceda\"}"));
    const bool ok = loaded.get_bool("ok", false);
    if (!ok) std::printf("    load 失败: %s\n", loaded.get_string("error").c_str());
    Check(ok, "plugin/load 成功（node:http / node:net.isIP / node:timers/promises 都解析通过）");
    if (!ok) {
      std::printf("\n=== failures: %d ===\n", g_failures);
      return g_failures;
    }
    std::vector<dsh::pluginhost::PluginHost::PluginToolInfo> tools;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      if (engine.plugin_host() != nullptr) tools = engine.plugin_host()->PluginTools();
    }
    std::printf("    登记的插件工具 %zu 个\n", tools.size());
    bool has_status = false;
    for (const auto& info : tools) {
      std::printf("      %s\n", info.name.c_str());
      if (info.name == "lceda_status") has_status = true;
    }
    Check(has_status, "登记了 lceda_status（apply 真的跑完了）");
  }

  std::printf("\n[b] 调 lceda_status（会走 bridgeHost.ensure -> fetch 自己的端口）\n");
  {
    std::string text;
    std::string error;
    Status st;
    const auto started_at = std::chrono::steady_clock::now();
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      if (engine.plugin_host() != nullptr) {
        st = engine.plugin_host()->InvokePluginTool("lceda_status", "{}", &text, &error);
      }
    }
    const long long elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                                  std::chrono::steady_clock::now() - started_at)
                                  .count();
    std::printf("    耗时 %lldms，ok=%d\n    文本: %s\n", elapsed, st.ok() ? 1 : 0,
                text.substr(0, 400).c_str());
    Check(st.ok(), "工具调用没有卡死（内联直通/或真 fetch 都能回）");
    // 工具本身可能报「EDA 未连接」——那是业务结论，不是宿主故障；这里只要求
    // 调用能返回而不是超时。真正的硬证据是下面的真 TCP。
    std::printf("    error(若有): %s\n", error.c_str());
  }

  std::printf("\n[c] 真 TCP 打 bridge 的 /info（真监听端口）\n");
  {
    // 默认端口 49520（dsh-lceda 的 DEFAULTS）；插件若改过设置，这里会连不上，
    // 所以同时报出实际尝试的端口。
    constexpr std::uint16_t kPort = 49520;
    std::string body;
    std::string error;
    std::string head;
    const bool ok = HttpGet("127.0.0.1", kPort, "/info", &body, &error, &head);
    std::printf("    port=%u connected=%d error=%s\n    head:\n%s\n    body=%s\n", kPort,
                ok ? 1 : 0, error.c_str(), head.c_str(), body.substr(0, 400).c_str());
    Check(ok, "bridge 的 49520 端口真的在监听（node:http 落地）");
    Check(body.find("lceda-bridge") != std::string::npos,
          "回的是 lceda-bridge 的 /info（service 字段对）");
  }

  std::printf("\n[d] 卸载后宿主仍然健康\n");
  {
    const Json unloaded = value_of(rpc("plugin/unload", "{\"id\":\"dsh-lceda\"}"));
    Check(unloaded.get_bool("unloaded", false), "plugin/unload 成功");
    const Json after = rpc("plugin/list", "{}");
    Check(after.find("result") != nullptr, "卸载后 RPC 仍可分发（监听线程没有拖坏宿主）");
  }

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
