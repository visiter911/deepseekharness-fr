// SPDX-License-Identifier: Apache-2.0
// tools/bridge_endpoint_probe.cc —— 真机探针：Engine 的 bridge/status 与 bridge/probe。
//
// **这个探针必须链整套 core，仅用于装配层验证。**
// 它要真起 Engine 并走 /api/，因此至少拖进 core_engine + settings + pluginhost +
// quickjs；与 bridge_roundtrip_probe.cc（只链 net/wire/foundation，3.3 MB）不同，
// 它没法瘦到同量级。产物大小实测（x86_64，NDK 27.2）：
//   * 不 strip：31 MB（约 31,052,944 字节，绝大部分是静态库里的 DWARF/符号）；
//   * 加 -Wl,-s,--gc-sections：3.97 MB（约 3,968,952 字节）。
// 所以 tools/build_bridge_probe.ps1 对第二个探针固定加 strip + gc-sections，
// 仓库里不出现 31 MB 的产物路径。
//
// 与 bridge_roundtrip_probe.cc 的分工：
//   * 那个验证「net 层」：BridgeInvoke 与 WsClient（不需要 Engine，产物 3.3 MB）；
//   * 这个验证「装配层」：设置层 bridge namespace -> Engine -> /api/bridge/probe
//     整条链路，包括 cookie 认证、路由分发、状态回报，以及失败时 lastError 的更新。
//     这段覆盖**不能**搬进前者：一旦包含 engine.h 并调用 Engine::HandleHttp，
//     链接就必然把整个 core 拖进来——代码可以搬，大小搬不动。
//
// 目标仍是宿主侧假 bridge（TLS，自签 CA），通过 adb reverse 让模拟器访问。
// 用法见 tools/build_bridge_probe.ps1（同一脚本编两个探针）。
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"

namespace {

namespace fs = std::filesystem;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

}  // namespace

int main(int argc, char** argv) {
  // Android 上 stdout 重定向到 adb shell 时是全缓冲；任何 abort 都会把已经
  // 打出的日志一起丢掉（上一版崩溃时连一行都没留下），所以关掉缓冲。
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  if (argc < 5) {
    std::printf("usage: %s <host> <port> <ca_file> <ticket>\n", argv[0]);
    return 2;
  }
  const std::string host = argv[1];
  const std::string port_text = argv[2];
  const std::string ca_file = argv[3];
  const std::string ticket = argv[4];

  const std::string home = "/data/local/tmp/bridge_endpoint_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-bridge";
  cfg.default_workspace_root = home + "/workspace";

  dsh::Engine engine(cfg);
  const dsh::Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  // 凭据交换拿 cookie：与 App 走的是同一条 HandleHttp。
  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-bridge", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  auto rpc = [&](const std::string& method, const std::string& args) -> dsh::Json {
    std::string response;
    const std::string body =
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
        "\",\"payload\":{\"args\":" + args + "}}";
    (void)engine.HandleHttp("POST", "/api/" + method, cookie, body, &response);
    const std::size_t head = response.find("\r\n\r\n");
    dsh::Json out;
    if (head == std::string::npos) return out;
    if (!dsh::Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const dsh::Json& resp) -> dsh::Json {
    const dsh::Json* result = resp.find("result");
    if (result == nullptr) return dsh::Json();
    const dsh::Json* value = result->find("value");
    return value == nullptr ? dsh::Json() : *value;
  };

  // ------------------------------------------------------- 1. 未配置时的 status
  std::printf("\n[1] bridge/status（设置还没填）\n");
  {
    const dsh::Json v = value_of(rpc("bridge/status", "{}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.is_object(), "bridge/status 返回对象");
    Check(v.get_bool("connected", true) == false, "connected=false");
    Check(v.get_string("host").empty(), "host 为空（还没配置）");
    Check(v.get_bool("paired", true) == false, "paired=false");
  }

  // ------------------------------------------------------- 2. 填设置（走 settings/update）
  std::printf("\n[2] settings/update 填 bridge namespace\n");
  {
    std::printf("    ca_file=%s\n", ca_file.c_str());
    dsh::JsonObject patch;
    patch.emplace_back("host", dsh::Json(host));
    patch.emplace_back("port", dsh::Json(port_text));
    patch.emplace_back("device_id", dsh::Json(std::string("phone-probe")));
    patch.emplace_back("ticket", dsh::Json(ticket));
    patch.emplace_back("ca_file", dsh::Json(ca_file));
    // 证书 SAN 是 DNS:localhost（+ IP:127.0.0.1）。按 IP 连时 BoringSSL 的
    // SSL_set1_host 只做 DNS 匹配，必须显式给主机名校验名。
    patch.emplace_back("server_name", dsh::Json(std::string("localhost")));
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    const dsh::Json resp = rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump());
    const dsh::Json v = value_of(resp);
    std::printf("    ns=%s value=%s\n", v.get_string("ns").c_str(),
                v.find("value") == nullptr ? "<none>" : v.find("value")->dump().c_str());
    Check(v.get_string("ns") == "bridge", "settings/update 命中 bridge namespace");
    const dsh::Json* value = v.find("value");
    Check(value != nullptr && value->get_string("host") == host, "设置里读回 host");
    Check(value != nullptr && value->get_string("port") == port_text, "设置里读回 port");
  }

  // ------------------------------------------------------- 3. status 反映配置
  std::printf("\n[3] bridge/status（配置后，还没自检）\n");
  {
    const dsh::Json v = value_of(rpc("bridge/status", "{}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_string("host") == host, "status 回报 host");
    // port 在 wire 上是数字（客户端要拿它拼地址），这里按数字比对。
    Check(v.get_int64("port", -1) == std::atoll(port_text.c_str()), "status 回报 port");
    Check(v.get_string("deviceId") == "phone-probe", "status 回报 deviceId");
    Check(v.get_bool("paired", false) == true, "paired=true（device_id 与 ticket 都有）");
    Check(v.get_bool("connected", true) == false, "还没自检，connected=false");
  }

  // -------------------------------------------------- 3b. paired 的三项契约
  //
  // 只填地址、清掉 device_id/ticket 时必须 paired=false：否则设置页会把
  // 「地址填了」显示成「已配对」，而实际连 auth 都过不了。
  std::printf("\n[3b] paired = host + device_id + ticket 三项齐全\n");
  {
    dsh::JsonObject patch;
    patch.emplace_back("device_id", dsh::Json(std::string("")));
    patch.emplace_back("ticket", dsh::Json(std::string("")));
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    (void)rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump());

    const dsh::Json v = value_of(rpc("bridge/status", "{}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_string("host") == host, "host 仍是配置过的");
    Check(v.get_bool("paired", true) == false, "只有 host、没有 device_id/ticket 时 paired=false");

    dsh::JsonObject patch2;
    patch2.emplace_back("device_id", dsh::Json(std::string("phone-probe")));
    patch2.emplace_back("ticket", dsh::Json(ticket));
    dsh::JsonObject args2;
    args2.emplace_back("ns", dsh::Json(std::string("bridge")));
    args2.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch2))));
    (void)rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args2))).dump());
    const dsh::Json v2 = value_of(rpc("bridge/status", "{}"));
    Check(v2.get_bool("paired", false) == true, "补回 device_id/ticket 后 paired=true");
  }

  // ------------------------------------------------------- 4. probe 成功
  std::printf("\n[4] bridge/probe（正确 ticket）\n");
  {
    const dsh::Json v = value_of(rpc("bridge/probe", "{}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", false) == true, "probe ok=true");
    const dsh::Json* endpoints = v.find("endpoints");
    Check(endpoints != nullptr && endpoints->is_object(), "endpoints 是对象（原样 value）");
    const dsh::Json* items = endpoints == nullptr ? nullptr : endpoints->find("items");
    Check(items != nullptr && items->is_array() && !items->array().empty(),
          "endpoints.items 非空（对端返回原样到达）");
    const dsh::Json status_value = value_of(rpc("bridge/status", "{}"));
    std::printf("    status after probe: %s\n", status_value.dump().c_str());
    Check(status_value.get_bool("connected", false) == true, "probe 成功后 connected=true");
    Check(status_value.get_string("lastError").empty(), "probe 成功后 lastError 清空");
  }

  // ------------------------------------------------------- 5. probe 失败（错 ticket）
  std::printf("\n[5] bridge/probe（错 ticket）\n");
  {
    dsh::JsonObject patch;
    patch.emplace_back("ticket", dsh::Json(std::string("wrong-ticket")));
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    (void)rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump());

    const dsh::Json v = value_of(rpc("bridge/probe", "{}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", true) == false, "错 ticket 时 probe ok=false");
    const dsh::Json* error = v.find("error");
    Check(error != nullptr, "错误原文被带出来");
    Check(error != nullptr && error->dump().find("unauthenticated") != std::string::npos,
          "错误里能看出 unauthenticated");

    const dsh::Json status_value = value_of(rpc("bridge/status", "{}"));
    std::printf("    status after failed probe: %s\n", status_value.dump().c_str());
    Check(status_value.get_bool("connected", true) == false, "失败后 connected=false");
    Check(!status_value.get_string("lastError").empty(), "失败后 lastError 有内容");
  }

  // ------------------------------------------------------- 6. 探活超时不会挂死
  std::printf("\n[6] bridge/probe 打不通的端口\n");
  {
    dsh::JsonObject patch;
    patch.emplace_back("ticket", dsh::Json(ticket));
    patch.emplace_back("port", dsh::Json(std::string("1")));  // 谁都不监听
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    (void)rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump());
    const dsh::Json v = value_of(rpc("bridge/probe", "{}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", true) == false, "连不上时 probe ok=false（不崩）");
    Check(v.find("error") != nullptr, "连不上时也有 error 原文");
  }

  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
