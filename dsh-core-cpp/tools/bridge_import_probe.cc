// SPDX-License-Identifier: Apache-2.0
// tools/bridge_import_probe.cc —— 真机探针：内核 bridge/import（把本地会话搬到电脑）。
//
// 覆盖四段断言：
//   A) 未配置 bridge 时给可读提示（ok:false + error.code=bridge-not-configured）。
//   B) 不存在的 sessionId 返回 ok:false / error="no-such-session"（200 而不是错误码）。
//   C) 真实会话导入成功：sessionId 是电脑侧给的 id，eventCount 与**探针自己算**
//      的「3 条配置事件 + 转换器认的本地事件」一致，且 localEventCount 等于本地
//      条数（说明发出去的 jsonl 一行不少）。
//   D) 无 ticket 时失败，且错误里看得出 401 / unauthenticated。
//
// 目标是一个**宿主侧假 bridge**（Node + TLS + 自签证书，证书由
// lan-bridge/tools/make-cert.mjs 生成；脚本与证书是一次性临时产物，跑完即删）。
// 假 bridge 做三件事，缺一不可：
//   1. 校验 x-bridge-ticket / x-bridge-device（缺或错一律 401）；
//   2. 把收到的 logText 用 lan-bridge/src/convert/phone-to-v4.js 的
//      **phoneLogToV4Draft 真解析一遍**（解析失败或行数不对就回 ok:false）；
//   3. 回 {ok:true, sessionId:"imported-1", eventCount:<draft.events.length>}。
// 于是 C 段通过本身就等于「内核发的 jsonl 能被桌面侧转换器解析、且事件数对得上」
// ——这是跨两端唯一真正重要的契约。
//
// 用法（NDK 交叉编译，推到模拟器跑；见 tools/build_bridge_probe.ps1 的第三个探针）：
//   adb reverse tcp:<port> tcp:<port>
//   adb push bridge_import_probe /data/local/tmp/
//   adb push cert.pem /data/local/tmp/bridge_import_cert.pem
//   adb shell chmod 755 /data/local/tmp/bridge_import_probe
//   adb shell /data/local/tmp/bridge_import_probe 127.0.0.1 <port> /data/local/tmp/bridge_import_cert.pem <ticket>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/session/store.h"

namespace {

namespace fs = std::filesystem;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 电脑侧转换器只认这七种事件（lan-bridge/src/convert/phone-to-v4.js 的
/// CARRIED_TYPES）；其余会被丢掉并计入 dropped。探针留一份同样的清单，
/// 用来**独立算出**电脑侧应该回多少条 —— 这样 C 段是在对两个独立算出来的
/// 数，而不是把电脑侧的回包当答案抄一遍。
bool IsCarriedByV4(const std::string& type) {
  static const char* kCarried[] = {
      "user/message", "assistant/message", "session/title", "turn/start",
      "turn/end", "step/start", "step/end",
  };
  for (const char* name : kCarried) {
    if (type == name) return true;
  }
  return false;
}

}  // namespace

int main(int argc, char** argv) {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  if (argc < 5) {
    std::printf("usage: %s <host> <port> <ca_file> <ticket>\n", argv[0]);
    return 2;
  }
  const std::string host = argv[1];
  const std::string port_text = argv[2];
  const std::string ca_file = argv[3];
  const std::string ticket = argv[4];

  const std::string home = "/data/local/tmp/bridge_import_home";
  const std::string cwd = home;
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  // ------------------------------------------- 0. 用内核自己的 SessionStore 造会话
  //
  // 不往文件里手写字符串：走 SessionStore 落盘的才是**内核真实格式**的日志
  // （一行一条、带 type/seq/time/data），也才能证明 bridge/import 读的就是
  // session/messages 那条读取路径上的同一份数据。
  const std::string session_id = "session-probe-import-1";
  int seeded_events = 0;
  int expected_carried = 0;
  {
    dsh::SessionStore store(home, cwd);
    auto append = [&](const std::string& type, std::int64_t seq, const dsh::Json& data) {
      dsh::Json event(dsh::JsonObject{});
      event["type"] = dsh::Json(type);
      event["seq"] = dsh::Json(seq);
      // 显式 int64：1.7e12 落 double 会丢精度，而 Json 的 1LL 又是 long long，
      // 与 Json(double)/Json(int64) 两个构造函数都"差不多近"，必须写明类型。
      event["time"] = dsh::Json(static_cast<std::int64_t>(1700000000000) +
                                static_cast<std::int64_t>(seq) * 10);
      event["data"] = data;
      const dsh::Status st = store.Append(session_id, event);
      if (!st.ok()) {
        std::printf("  seed append(%s) 失败: %s\n", type.c_str(), st.message().c_str());
        ++g_failures;
        return;
      }
      ++seeded_events;
      if (IsCarriedByV4(type)) ++expected_carried;
    };

    dsh::Json user_data(dsh::JsonObject{});
    dsh::Json user_msg(dsh::JsonObject{});
    user_msg["role"] = dsh::Json(std::string("user"));
    dsh::JsonArray blocks;
    dsh::Json block(dsh::JsonObject{});
    block["type"] = dsh::Json(std::string("text"));
    block["text"] = dsh::Json(std::string("探针：把这条会话搬到电脑"));
    blocks.push_back(std::move(block));
    user_msg["content"] = dsh::Json(std::move(blocks));
    user_data["message"] = dsh::Json(user_msg);
    user_data["source"] = dsh::Json(dsh::JsonObject{{"kind", dsh::Json(std::string("user"))}});
    append("user/message", 0, user_data);

    dsh::Json title_data(dsh::JsonObject{});
    title_data["title"] = dsh::Json(std::string("探针会话"));
    append("session/title", 1, title_data);

    dsh::Json turn_data(dsh::JsonObject{});
    turn_data["turn"] = dsh::Json(static_cast<std::int64_t>(1));
    append("turn/start", 2, turn_data);

    dsh::Json step_data(dsh::JsonObject{});
    step_data["turn"] = dsh::Json(static_cast<std::int64_t>(1));
    step_data["step"] = dsh::Json(static_cast<std::int64_t>(1));
    append("step/start", 3, step_data);

    dsh::Json asst_data(dsh::JsonObject{});
    asst_data["turn"] = dsh::Json(static_cast<std::int64_t>(1));
    asst_data["step"] = dsh::Json(static_cast<std::int64_t>(1));
    dsh::Json asst_msg(dsh::JsonObject{});
    asst_msg["id"] = dsh::Json(std::string("assistant-1-1"));
    asst_msg["role"] = dsh::Json(std::string("assistant"));
    dsh::JsonArray asst_blocks;
    dsh::Json asst_block(dsh::JsonObject{});
    asst_block["type"] = dsh::Json(std::string("text"));
    asst_block["text"] = dsh::Json(std::string("探针回答"));
    asst_blocks.push_back(std::move(asst_block));
    asst_msg["content"] = dsh::Json(std::move(asst_blocks));
    asst_data["message"] = dsh::Json(asst_msg);
    append("assistant/message", 4, asst_data);

    append("step/end", 5, step_data);

    dsh::Json end_data(dsh::JsonObject{});
    end_data["turn"] = dsh::Json(static_cast<std::int64_t>(1));
    end_data["reason"] = dsh::Json(dsh::JsonObject{{"kind", dsh::Json(std::string("completed"))}});
    append("turn/end", 6, end_data);

    // 两条电脑侧转换器**不认**的事件：它们唯一的作用是把 dropped 计数坐实，
    // 也就是证明「eventCount != 本地条数」是设计如此（转换器丢未建模类型），
    // 而不是内核少发了数据。
    dsh::Json tool_data(dsh::JsonObject{});
    tool_data["turn"] = dsh::Json(static_cast<std::int64_t>(1));
    append("tool/call", 7, tool_data);
    dsh::Json archive_data(dsh::JsonObject{});
    archive_data["archived"] = dsh::Json(true);
    append("session/archive", 8, archive_data);
  }
  const int expected_event_count = 3 + expected_carried;  // 3 = 桌面侧补的配置事件
  std::printf("\n[0] 本地会话 %s：%d 条事件（转换器认得 %d 条，桌面侧应回 %d 条）\n",
              session_id.c_str(), seeded_events, expected_carried, expected_event_count);
  Check(seeded_events == 9, "本机写出 9 条事件");
  Check(expected_carried == 7, "其中转换器认 7 条（另 2 条是 tool/call 与 session/archive）");

  // ---------------------------------------------------------------- 起 Engine
  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = cwd;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-import";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-import", "", "", &resp);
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
  auto do_import = [&](const std::string& args_json) -> dsh::Json {
    return value_of(rpc("bridge/import", args_json));
  };
  auto import_args = [&](const std::string& sid) {
    return "{\"sessionId\":\"" + sid + "\"}";
  };
  auto error_text = [](const dsh::Json& v) -> std::string {
    const dsh::Json* error = v.find("error");
    return error == nullptr ? std::string() : error->dump();
  };

  // ------------------------------------------------ A. 未配置 bridge 的可读提示
  std::printf("\n[A] 未配置 bridge -> 必须给可读提示\n");
  {
    const dsh::Json v = do_import(import_args(session_id));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", true) == false, "未配置时 ok=false");
    const std::string text = error_text(v);
    Check(text.find("还没有配置桥接地址") != std::string::npos,
          "错误里是能照着做的一句话（不是空串/英文码）");
    Check(text.find("bridge-not-configured") != std::string::npos,
          "机器可读的 code 是 bridge-not-configured");
  }

  // ------------------------------------------------ B. 不存在的会话
  std::printf("\n[B] 不存在的 sessionId -> ok:false + no-such-session\n");
  {
    const dsh::Json v = do_import(import_args("session-does-not-exist"));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", true) == false, "ok=false");
    const dsh::Json* error = v.find("error");
    // 契约写的是 error:"no-such-session"（字符串，不是对象）：客户端直接显示它。
    Check(error != nullptr && error->is_string() && error->as_string() == "no-such-session",
          "error 就是 \"no-such-session\" 这个字符串");
  }

  // ------------------------------------------------ 2. 填 bridge 设置
  std::printf("\n[2] settings/update 填 bridge namespace\n");
  {
    dsh::JsonObject patch;
    patch.emplace_back("host", dsh::Json(host));
    patch.emplace_back("port", dsh::Json(port_text));
    patch.emplace_back("device_id", dsh::Json(std::string("phone-probe")));
    patch.emplace_back("ticket", dsh::Json(ticket));
    patch.emplace_back("ca_file", dsh::Json(ca_file));
    // 证书 SAN 是 DNS:localhost（+ 127.0.0.1）。按 IP 连时 BoringSSL 的
    // SSL_set1_host 只做 DNS 匹配，必须显式给主机名校验名。
    patch.emplace_back("server_name", dsh::Json(std::string("localhost")));
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    const dsh::Json v = value_of(rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "bridge", "settings/update 命中 bridge namespace");
    const dsh::Json* value = v.find("value");
    Check(value != nullptr && value->get_string("host") == host, "设置里读回 host");
    Check(value != nullptr && value->get_string("ticket") == ticket, "设置里读回 ticket");
  }

  // ------------------------------------------------ C. 真会话导入
  std::printf("\n[C] 真实会话 -> 电脑侧 /bridge/import\n");
  {
    const dsh::Json v = do_import(import_args(session_id));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", false) == true, "导入成功 ok=true");
    Check(v.get_string("sessionId") == "imported-1", "sessionId 是电脑侧回的那个 id");
    const std::int64_t got = v.get_int64("eventCount", -1);
    std::printf("    eventCount=%lld（探针算的是 %d）\n", static_cast<long long>(got),
                expected_event_count);
    Check(got == expected_event_count,
          "eventCount 与桌面侧 phoneLogToV4Draft 的 events.length 一致");
    Check(v.get_int64("localEventCount", -1) == seeded_events,
          "localEventCount == 本地 9 条（发出去的 jsonl 一行不少）");
  }

  // ------------------------------------------------ C2. 指定目标 id 与 cwd
  std::printf("\n[C2] sessionIdOnDesktop + cwd 透传给电脑侧\n");
  {
    const dsh::Json v =
        do_import("{\"sessionId\":\"" + session_id + "\",\"cwd\":\"C:/probe-import-cwd\","
                  "\"sessionIdOnDesktop\":\"imported-by-probe\"}");
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", false) == true, "带目标 id 时也成功");
    Check(v.get_string("sessionId") == "imported-by-probe", "电脑侧用了指定的目标 id");
    Check(v.get_int64("eventCount", -1) == expected_event_count, "事件数仍然一致");
  }

  // ------------------------------------------------ D. 无 ticket
  std::printf("\n[D] 清掉 ticket -> 必须失败且看得出 401\n");
  {
    dsh::JsonObject patch;
    patch.emplace_back("ticket", dsh::Json(std::string("")));
    dsh::JsonObject args;
    args.emplace_back("ns", dsh::Json(std::string("bridge")));
    args.emplace_back("patch", dsh::Json(dsh::JsonObject(std::move(patch))));
    (void)rpc("settings/update", dsh::Json(dsh::JsonObject(std::move(args))).dump());

    const dsh::Json v = do_import(import_args(session_id));
    std::printf("    value: %s\n", v.dump().c_str());
    Check(v.get_bool("ok", true) == false, "无 ticket 时 ok=false");
    const std::string text = error_text(v);
    Check(text.find("unauthenticated") != std::string::npos ||
              text.find("401") != std::string::npos,
          "错误里能看出 401 / unauthenticated");
  }

  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
