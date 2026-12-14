// SPDX-License-Identifier: Apache-2.0
// tools/bridge_pair_probe.cc —— 真机探针：内核自己完成配对与换票。
//
// 覆盖六段断言（配对后的凭据全走 <home>/bridge/device.json，设置层
// 的 device_id/ticket 故意留空，证明内核不再依赖手填值）：
//   A) bridge/pair 成功：拿到 deviceId / publicKey / ticket / expiresAt。
//   B) device.json 落盘，且公钥可从文件读回、与 A 段回报一致。
//   C) 票未过期时 bridge/ticket **不换**新票（两次拿到的 ticket 完全相同）。
//   D) 把 device.json 的 ticketExpiresAt 改到过去后，bridge/ticket 会换出新票。
//   E) bridge/rekey 清掉 device.json，紧接着 bridge/pair 能重新配对（新 deviceId）。
//   F) 配对之后 bridge/import 仍然可用（电脑侧 stub persistence 会打日志）。
// 外加 0) 内核 ed25519 可用性、以及一份供宿主 node:crypto 独立验签的向量
// （PUB / MSG / SIG 全部 hex 打印：本机自验通过不代表跨端可用）。
//
// 目标是一个**只提供端点、不替设备配对**的桌面对端：
//   lan-bridge/tools/stand-in-desktop.mjs --no-self-pair
// 它会真起 lan-bridge 插件、真 TLS、真 /bridge/pair 与 /bridge/auth，但不再
// 自己造一对密钥去 pair，所以这里的配对是「设备自己配自己」。
//
// 用法（NDK 交叉编译，推到模拟器跑；见 tools/build_bridge_probe.ps1 第四个探针）：
//   adb reverse tcp:<port> tcp:<port>
//   adb push bridge_pair_probe /data/local/tmp/
//   adb push cert.pem /data/local/tmp/bridge_pair_ca.pem
//   adb shell chmod 755 /data/local/tmp/bridge_pair_probe
//   adb shell /data/local/tmp/bridge_pair_probe 127.0.0.1 <port> /data/local/tmp/bridge_pair_ca.pem
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>

#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/net/ed25519.h"
#include "dsh/session/store.h"

namespace {

namespace fs = std::filesystem;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 读 <home>/bridge/device.json（不存在返回空 Json）。
dsh::Json ReadDevice(const std::string& home) {
  const std::string path = (fs::path(home) / "bridge" / "device.json").string();
  std::FILE* f = std::fopen(path.c_str(), "rb");
  if (f == nullptr) return dsh::Json();
  std::string raw;
  char buf[4096];
  std::size_t got = 0;
  while ((got = std::fread(buf, 1, sizeof(buf), f)) > 0) raw.append(buf, got);
  std::fclose(f);
  dsh::Json doc;
  if (!dsh::Json::Parse(raw, &doc).ok()) return dsh::Json();
  return doc;
}

/// 覆写 device.json 里的 ticketExpiresAt（D 段用：把票人为改成过期）。
bool ForceTicketExpired(const std::string& home, std::int64_t expires_at) {
  const std::string path = (fs::path(home) / "bridge" / "device.json").string();
  const dsh::Json doc = ReadDevice(home);
  if (!doc.is_object()) return false;
  dsh::Json next(dsh::JsonObject{});
  for (const auto& kv : doc.object()) {
    next[kv.first] = kv.second;
  }
  next["ticketExpiresAt"] = dsh::Json(expires_at);
  const std::string text = next.dump();
  std::FILE* f = std::fopen((path + ".probe.tmp").c_str(), "wb");
  if (f == nullptr) return false;
  std::fwrite(text.data(), 1, text.size(), f);
  std::fclose(f);
  std::error_code ec;
  fs::rename(path + ".probe.tmp", path, ec);
  return !ec;
}

bool DeviceFileExists(const std::string& home) {
  std::error_code ec;
  return fs::exists((fs::path(home) / "bridge" / "device.json").string(), ec);
}

}  // namespace

int main(int argc, char** argv) {
  // Android 上 stdout 被 adb shell 重定向时是全缓冲：崩溃会把已打出的日志一起丢。
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  if (argc < 4) {
    std::printf("usage: %s <host> <port> <ca_file>\n", argv[0]);
    return 2;
  }
  const std::string host = argv[1];
  const std::string port_text = argv[2];
  const std::string ca_file = argv[3];

  const std::string home = "/data/local/tmp/bridge_pair_home";
  const std::string cwd = home;
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  // ------------------------------------------------ 0. ed25519 可用性 + 向量
  std::printf("\n[0] 内核 ed25519（dlopen 系统 libcrypto）\n");
  {
    std::string reason;
    const bool available = dsh::net::Ed25519Available(&reason);
    std::printf("    Ed25519Available=%s detail=%s\n", available ? "true" : "false",
                reason.c_str());
    Check(available, "ED25519_keypair / ED25519_sign / ED25519_verify 三个符号都可用");

    // 独立向量：让宿主用 node:crypto 对同一份 (PUB,MSG,SIG) 验签。
    unsigned char pub[32] = {0};
    unsigned char priv[64] = {0};
    const dsh::Status gen = dsh::net::GenerateDeviceKey(pub, priv);
    Check(gen.ok(), "GenerateDeviceKey 成功（keypair 返回 void 也要判对）");
    const std::string msg = "dsh-probe-ed25519-vector";
    unsigned char sig[64] = {0};
    const dsh::Status sign_st = dsh::net::SignWithDeviceKey(priv, msg, sig);
    Check(sign_st.ok(), "SignWithDeviceKey 成功且自验通过（能挡住 5 参误用）");
    std::printf("    PUB=%s\n", dsh::HexEncode(dsh::Bytes(pub, 32)).c_str());
    std::printf("    MSG=%s\n",
                dsh::HexEncode(dsh::Bytes(
                                   reinterpret_cast<const std::uint8_t*>(msg.data()), msg.size()))
                    .c_str());
    std::printf("    SIG=%s\n", dsh::HexEncode(dsh::Bytes(sig, 64)).c_str());
  }

  // ------------------------------------------------ 造一个真会话（F 段要搬它）
  const std::string session_id = "session-probe-pair-1";
  int seeded_events = 0;
  {
    dsh::SessionStore store(home, cwd);
    auto append = [&](const std::string& type, std::int64_t seq, const dsh::Json& data) {
      dsh::Json event(dsh::JsonObject{});
      event["type"] = dsh::Json(type);
      event["seq"] = dsh::Json(seq);
      event["time"] = dsh::Json(static_cast<std::int64_t>(1700000000000) +
                                static_cast<std::int64_t>(seq) * 10);
      event["data"] = data;
      if (!store.Append(session_id, event).ok()) return;
      ++seeded_events;
    };
    dsh::Json user_data(dsh::JsonObject{});
    dsh::Json user_msg(dsh::JsonObject{});
    user_msg["role"] = dsh::Json(std::string("user"));
    dsh::JsonArray blocks;
    dsh::Json block(dsh::JsonObject{});
    block["type"] = dsh::Json(std::string("text"));
    block["text"] = dsh::Json(std::string("探针：配对之后把这条会话搬到电脑"));
    blocks.push_back(std::move(block));
    user_msg["content"] = dsh::Json(std::move(blocks));
    user_data["message"] = dsh::Json(user_msg);
    user_data["source"] = dsh::Json(dsh::JsonObject{{"kind", dsh::Json(std::string("user"))}});
    append("user/message", 0, user_data);

    dsh::Json title_data(dsh::JsonObject{});
    title_data["title"] = dsh::Json(std::string("配对探针会话"));
    append("session/title", 1, title_data);

    dsh::Json turn_data(dsh::JsonObject{});
    turn_data["turn"] = dsh::Json(static_cast<std::int64_t>(1));
    append("turn/start", 2, turn_data);
  }
  std::printf("\n[0b] 本地会话 %s：%d 条事件（F 段要搬它）\n", session_id.c_str(),
              seeded_events);

  // ------------------------------------------------ 起 Engine
  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = cwd;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-pair";
  cfg.default_workspace_root = home + "/workspace";

  dsh::Engine engine(cfg);
  const dsh::Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-pair", "", "", &resp);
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
  auto call0 = [&](const std::string& method) -> dsh::Json {
    return value_of(rpc(method, "{}"));
  };
  auto error_text = [](const dsh::Json& v) -> std::string {
    const dsh::Json* error = v.find("error");
    return error == nullptr ? std::string() : error->dump();
  };

  // ------------------------------------------------ 填 bridge 地址（不填票）
  std::printf("\n[1] settings/update 填 bridge 地址（device_id / ticket 故意留空）\n");
  {
    dsh::JsonObject patch;
    patch.emplace_back("host", dsh::Json(host));
    patch.emplace_back("port", dsh::Json(port_text));
    patch.emplace_back("device_id", dsh::Json(std::string("")));
    patch.emplace_back("ticket", dsh::Json(std::string("")));
    patch.emplace_back("ca_file", dsh::Json(ca_file));
    patch.emplace_back("server_name", dsh::Json(std::string("localhost")));
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    const dsh::Json v =
        value_of(rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump()));
    const dsh::Json* value = v.find("value");
    Check(value != nullptr && value->get_string("host") == host, "设置里读回 host");
    Check(value != nullptr && value->get_string("ticket").empty(),
          "设置里的 ticket 是空串（下面全靠 device.json）");
  }

  // ------------------------------------------------ A. pair
  std::printf("\n[A] bridge/pair：设备自己生成密钥、登记公钥、立刻换票\n");
  std::string first_device_id;
  std::string first_public_key;
  std::string first_ticket;
  std::int64_t first_expires_at = 0;
  {
    const dsh::Json v = call0("bridge/pair");
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", false) == true, "bridge/pair ok=true");
    first_device_id = v.get_string("deviceId");
    first_public_key = v.get_string("publicKey");
    first_ticket = v.get_string("ticket");
    first_expires_at = v.get_int64("expiresAt", 0);
    Check(first_device_id.rfind("phone-", 0) == 0,
          "deviceId 形如 phone-<uuid>（不绑 host，换电脑靠 rekey）");
    std::string pub_raw;
    Check(dsh::Base64Decode(first_public_key, &pub_raw) && pub_raw.size() == 32,
          "publicKey 是 base64(raw 32B)");
    Check(v.get_bool("generatedKey", false) == true, "首次配对生成了新密钥");
    Check(!first_ticket.empty(), "配对后立刻拿到了 ticket");
    Check(first_expires_at > 0, "expiresAt 是有效的毫秒时间戳");
    if (error_text(v).empty() == false) std::printf("    error: %s\n", error_text(v).c_str());
  }

  // ------------------------------------------------ B. device.json 落盘
  std::printf("\n[B] device.json 落盘，公钥可回读\n");
  {
    Check(DeviceFileExists(home), "device.json 已落盘");
    const dsh::Json doc = ReadDevice(home);
    std::printf("    path: %s\n", (fs::path(home) / "bridge" / "device.json").string().c_str());
    Check(doc.is_object(), "device.json 是合法 JSON 对象");
    Check(doc.get_string("publicKey") == first_public_key,
          "文件里的 publicKey 与 A 段回报一致");
    Check(doc.get_string("deviceId") == first_device_id, "文件里的 deviceId 与 A 段一致");
    Check(doc.get_string("ticket") == first_ticket, "文件里的 ticket 就是刚换到的那张");
    Check(doc.get_int64("ticketExpiresAt", 0) == first_expires_at,
          "文件里的 ticketExpiresAt 与 A 段一致");
    std::string priv_raw;
    const bool priv_ok =
        dsh::Base64Decode(doc.get_string("privateKey"), &priv_raw) && priv_raw.size() == 64;
    Check(priv_ok, "privateKey 是 base64(64B)（seed||pub，私钥不外泄到 settings）");
    Check(!doc.get_string("host").empty(), "文件里记了配对目标 host:port");
  }

  // ------------------------------------------------ C. 未过期不换票
  std::printf("\n[C] 票未过期时 bridge/ticket 不换新票\n");
  {
    const dsh::Json v1 = call0("bridge/ticket");
    const dsh::Json v2 = call0("bridge/ticket");
    std::printf("    第一次: ticket=%s reused=%d\n", v1.get_string("ticket").c_str(),
                v1.get_bool("reused", false) ? 1 : 0);
    Check(v1.get_bool("ok", false) == true, "bridge/ticket ok=true");
    Check(v1.get_bool("reused", false) == true, "第一次调用就是复用（票还没过期）");
    Check(v1.get_string("ticket") == first_ticket, "返回的 ticket 与 A 段拿到的那张相同");
    Check(v2.get_string("ticket") == v1.get_string("ticket"),
          "连续两次调用拿到**完全相同**的 ticket（没有换票）");
    Check(v2.get_int64("expiresAt", 0) == first_expires_at, "两次的 expiresAt 也相同");
  }

  // ------------------------------------------------ D. 过期则换票
  std::printf("\n[D] 把 ticketExpiresAt 改到过去 -> bridge/ticket 换出新票\n");
  {
    const bool forced = ForceTicketExpired(home, 1000);  // 1970 年，必然过期
    Check(forced, "把 device.json 的 ticketExpiresAt 改成 1000（已过期）");
    const dsh::Json v = call0("bridge/ticket");
    std::printf("    换票结果: ok=%d reused=%d ticket=%s\n", v.get_bool("ok", false) ? 1 : 0,
                v.get_bool("reused", true) ? 1 : 0, v.get_string("ticket").c_str());
    Check(v.get_bool("ok", false) == true, "过期后 bridge/ticket 仍然 ok=true");
    Check(v.get_bool("reused", true) == false, "这次不是复用（确实换了票）");
    const std::string fresh = v.get_string("ticket");
    Check(!fresh.empty() && fresh != first_ticket, "换出的 ticket 与旧票不同");
    const dsh::Json doc = ReadDevice(home);
    Check(doc.get_string("ticket") == fresh, "新票已落盘回 device.json");
    Check(doc.get_int64("ticketExpiresAt", 0) == v.get_int64("expiresAt", 0),
          "新的 ticketExpiresAt 也落盘了");
  }

  // ------------------------------------------------ E. rekey + 重新配对
  std::printf("\n[E] bridge/rekey 清身份 -> bridge/pair 能重新配\n");
  {
    const dsh::Json v = call0("bridge/rekey");
    std::printf("    rekey: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", false) == true, "bridge/rekey ok=true");
    Check(!DeviceFileExists(home), "device.json 已被清掉");
    const dsh::Json ticket_after = call0("bridge/ticket");
    Check(ticket_after.get_bool("ok", false) == false,
          "rekey 之后 bridge/ticket 失败（没有身份）");
    Check(error_text(ticket_after).find("not-paired") != std::string::npos ||
              error_text(ticket_after).find("还没有设备身份") != std::string::npos,
          "错误里指向 bridge/pair（不是让人去设置页翻字段）");

    const dsh::Json re = call0("bridge/pair");
    std::printf("    重新配对: %s\n", re.dump().c_str());
    Check(re.get_bool("ok", false) == true, "rekey 之后 bridge/pair 仍能成功");
    Check(re.get_string("deviceId") != first_device_id, "重新配对生成了新的 deviceId");
    Check(re.get_bool("generatedKey", false) == true, "重新配对用的是新密钥");
    Check(DeviceFileExists(home), "device.json 重新落盘");
    const dsh::Json doc = ReadDevice(home);
    Check(doc.get_string("publicKey") == re.get_string("publicKey"),
          "新公钥与回报一致");
    first_device_id = re.get_string("deviceId");
    first_public_key = re.get_string("publicKey");
    first_ticket = re.get_string("ticket");
    first_expires_at = re.get_int64("expiresAt", 0);
  }

  // ------------------------------------------------ F. 配对后 import 可用
  std::printf("\n[F] 配对后 bridge/import 仍然可用（凭据来自 device.json）\n");
  {
    const dsh::Json v = value_of(rpc("bridge/import",
                                     "{\"sessionId\":\"" + session_id + "\"}"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", false) == true, "导入成功 ok=true");
    Check(!v.get_string("sessionId").empty(), "拿到了电脑侧落的会话 id");
    Check(v.get_int64("eventCount", -1) > 0, "eventCount > 0（电脑侧真落了事件）");
    Check(v.get_int64("localEventCount", -1) == seeded_events,
          "localEventCount == 本地事件条数（jsonl 一行不少）");
  }

  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
