// SPDX-License-Identifier: Apache-2.0
// tools/bridge_roundtrip_probe.cc —— 真机探针：WS 客户端 + 桥接一元转发。
//
// 不碰 App、不连外网：目标是一个**宿主侧假 bridge**（TLS，自签证书），
// 通过 adb reverse 让模拟器用 127.0.0.1:<port> 访问宿主进程。
//
// 覆盖五段断言：
//   A) TLS：自签 CA 钉住后握手成功（证书 SAN 是 localhost，故 tls_server_name 用它）。
//   B) 一元转发无 ticket：必须失败，且错误里看得出 401 / unauthenticated。
//   C) 一元转发带正确 ticket：拿到 value，且 value 就是桥接给的原样内容。
//   D) 一元转发带错 ticket：必须失败。
//   E) WS 客户端：带正确 ticket 握手 + 发一帧 + 收到一帧；无 ticket 时握手被拒。
//
// 用法（NDK 交叉编译，推到模拟器跑；见 tools/build_bridge_probe.ps1）：
//   adb push bridge_roundtrip_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/bridge_roundtrip_probe
//   adb shell /data/local/tmp/bridge_roundtrip_probe <host> <port> <cert.pem> <ticket>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/status.h"
#include "dsh/net/bridge_forward.h"
#include "dsh/net/ws_client.h"

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string Describe(const dsh::Status& st) {
  std::string out = std::string(dsh::ErrorCodeName(st.code())) + ": " + st.message();
  return out;
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 5) {
    std::printf("usage: %s <host> <port> <ca_file> <ticket>\n", argv[0]);
    return 2;
  }
  const std::string host = argv[1];
  const std::uint16_t port = static_cast<std::uint16_t>(std::atoi(argv[2]));
  const std::string ca_file = argv[3];
  const std::string ticket = argv[4];
  // 证书的 SAN 是 DNS:localhost（lan-bridge/tools/make-cert.mjs 的固定产物）。
  const std::string server_name = "localhost";

  std::printf("[0] 目标 %s:%u（SNI=%s，钉住 CA=%s）\n", host.c_str(),
              static_cast<unsigned>(port), server_name.c_str(), ca_file.c_str());
  std::printf("    net caps: %s\n", dsh::NetCapabilities().c_str());

  dsh::net::BridgeEndpoint base;
  base.host = host;
  base.port = port;
  base.tls = true;
  base.tls_server_name = server_name;
  base.ca_file = ca_file;
  base.device_id = "phone-probe";
  base.timeout_ms = 12000;

  // ---------------------------------------------------------------- A. TLS
  std::printf("\n[A] TLS + 钉住自签 CA\n");
  {
    // 用一次「无 ticket」调用验证 TLS 层：连得上、握手成、且错误来自桥接的 401
    // 而不是 TLS 校验失败。这是「自签 CA 能用」的间接但足够硬的证据
    // （证书链验不过的话根本到不了 HTTP 层）。
    dsh::net::BridgeEndpoint ep = base;
    std::string value;
    std::string error;
    const dsh::Status st =
        dsh::net::BridgeInvoke(ep, "probe-tls", "session/list", "{}", &value, &error);
    std::printf("    invoke: %s\n", Describe(st).c_str());
    std::printf("    error_out: %s\n", error.c_str());
    const bool tls_ok =
        st.code() == dsh::ErrorCode::kUnauthenticated || st.code() == dsh::ErrorCode::kForbidden;
    Check(tls_ok, "自签 CA 下 TLS 握手成功（失败点已到达 HTTP 401/403，而非 TLS 校验）");
    Check(!tls_ok || st.message().find("401") != std::string::npos ||
              st.message().find("403") != std::string::npos,
          "错误文本里带状态码");
  }

  // ------------------------------------------------- B. 无 ticket 的失败
  std::printf("\n[B] 无 ticket -> 必须失败且看得出 401\n");
  {
    dsh::net::BridgeEndpoint ep = base;
    ep.ticket.clear();
    std::string value;
    std::string error;
    const dsh::Status st =
        dsh::net::BridgeInvoke(ep, "probe-no-ticket", "session/list", "{}", &value, &error);
    std::printf("    invoke: %s\n", Describe(st).c_str());
    std::printf("    error_out: %s\n", error.c_str());
    Check(!st.ok(), "无 ticket 调用失败");
    const bool sees_401 = st.message().find("401") != std::string::npos ||
                          st.message().find("unauthenticated") != std::string::npos ||
                          error.find("unauthenticated") != std::string::npos;
    Check(sees_401, "错误里能看出 401 / unauthenticated");
    Check(value.empty(), "失败时 value 为空");
  }

  // ------------------------------------------------- C. 正确 ticket
  std::printf("\n[C] 正确 ticket -> 拿到 value\n");
  {
    dsh::net::BridgeEndpoint ep = base;
    ep.ticket = ticket;
    std::string value;
    std::string error;
    const dsh::Status st =
        dsh::net::BridgeInvoke(ep, "probe-ok", "session/list", "{}", &value, &error);
    std::printf("    invoke: %s\n", Describe(st).c_str());
    std::printf("    value: %s\n", value.c_str());
    Check(st.ok(), "正确 ticket 调用成功");
    dsh::Json parsed;
    const bool is_json = dsh::Json::Parse(value, &parsed).ok();
    Check(is_json && parsed.is_object(), "value 是对象（原样透传，未被二次包装）");
    const dsh::Json* items = parsed.find("items");
    Check(items != nullptr && items->is_array() && !items->array().empty(),
          "value.items 非空（对端返回的会话清单原样到达）");
  }

  // ------------------------------------------------- D. 错 ticket
  std::printf("\n[D] 错 ticket -> 必须失败\n");
  {
    dsh::net::BridgeEndpoint ep = base;
    ep.ticket = "wrong-ticket";
    std::string value;
    std::string error;
    const dsh::Status st =
        dsh::net::BridgeInvoke(ep, "probe-wrong-ticket", "session/list", "{}", &value, &error);
    std::printf("    invoke: %s\n", Describe(st).c_str());
    std::printf("    error_out: %s\n", error.c_str());
    Check(!st.ok(), "错 ticket 调用失败");
    Check(st.code() == dsh::ErrorCode::kUnauthenticated, "错 ticket 归到 kUnauthenticated");
  }

  // ------------------------------------------------- E. WS 客户端
  std::printf("\n[E] WS 客户端：握手 + 一发一收\n");
  {
    dsh::net::WsClientOptions opts;
    opts.host = host;
    opts.port = port;
    opts.tls = true;
    opts.tls_server_name = server_name;
    opts.ca_file = ca_file;
    opts.timeout_ms = 12000;
    opts.read_timeout_ms = 12000;
    opts.resource = "/bridge/mux";
    opts.extra_headers["x-bridge-ticket"] = ticket;
    opts.extra_headers["x-bridge-device"] = "phone-probe";

    dsh::net::WsClient client(opts);
    const dsh::Status st = client.Connect();
    std::printf("    connect: %s\n", Describe(st).c_str());
    Check(st.ok(), "WS 握手成功（101 + Sec-WebSocket-Accept 校验）");
    if (st.ok()) {
      const std::string frame =
          "{\"type\":\"open\",\"streamId\":\"s1\",\"endpoint\":\"session/messages\"}";
      const dsh::Status send = client.SendText(frame);
      std::printf("    send: %s\n", Describe(send).c_str());
      Check(send.ok(), "发送一帧（客户端掩码编码）");
      std::string got;
      const dsh::Status recv = client.RecvText(&got);
      std::printf("    recv: %s\n", Describe(recv).c_str());
      std::printf("    payload: %s\n", got.c_str());
      Check(recv.ok() && !got.empty(), "收到一帧文本");
      dsh::Json parsed;
      Check(dsh::Json::Parse(got, &parsed).ok() && parsed.find("value") != nullptr,
            "收到的帧是合法 JSON 且带对端给的 value");
      client.Close();
    } else {
      ++g_failures;
    }
  }

  // ------------------------------------------------- F. 钉错证书必须被拒
  std::printf("\n[F] 钉住一张不是对端在用的证书 -> 必须被拒\n");
  {
    // 参数 5 可选：另一份 cert.pem（与服务器密钥不匹配）。给了才跑这段，
    // 用来证明「pin 是真的在比对」，而不是配了 ca_file 就当放行。
    if (argc >= 6) {
      dsh::net::BridgeEndpoint ep = base;
      ep.ca_file = argv[5];
      ep.ticket = ticket;
      std::string value;
      std::string error;
      const dsh::Status st =
          dsh::net::BridgeInvoke(ep, "probe-wrong-pin", "session/list", "{}", &value, &error);
      std::printf("    wrong-pin cert: %s\n", argv[5]);
      std::printf("    invoke: %s\n", Describe(st).c_str());
      Check(!st.ok(), "钉错证书时握手失败");
      Check(st.message().find("逐字节比对") != std::string::npos,
            "错误说明是「逐字节比对失败」（而不是含糊的证书错误）");
      Check(value.empty(), "钉错证书时拿不到 value");
    } else {
      std::printf("    （未提供第 5 个参数，跳过）\n");
    }
  }

  {
    // 无 ticket 的 WS 握手必须被拒：桥接在 Upgrade 阶段就回 401。
    dsh::net::WsClientOptions opts;
    opts.host = host;
    opts.port = port;
    opts.tls = true;
    opts.tls_server_name = server_name;
    opts.ca_file = ca_file;
    opts.timeout_ms = 12000;
    opts.resource = "/bridge/mux";
    opts.extra_headers["x-bridge-device"] = "phone-probe";
    dsh::net::WsClient client(opts);
    const dsh::Status st = client.Connect();
    std::printf("    无 ticket connect: %s\n", Describe(st).c_str());
    Check(!st.ok(), "无 ticket 时 WS 握手被拒");
    Check(st.message().find("401") != std::string::npos ||
              st.code() == dsh::ErrorCode::kUnauthenticated,
          "WS 拒绝原因带 401 / unauthenticated");
  }

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
