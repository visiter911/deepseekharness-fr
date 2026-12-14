// SPDX-License-Identifier: Apache-2.0
// tools/session_header_probe.cc —— 真机探针：会话头（header 行）+ 血缘字段 + 列表三键（task-67）。
//
// 为什么要有这个探针：加 header 行改的是**会话日志的读路径**，而 task-57 刚刚证明过
// 这条路径上的任何一处想当然都会让用户的旧会话「历史消失」（surfaceOp 回归）。
// 所以这里既验证新格式（首行 header），也**同等重要地**验证旧格式（没有 header 的
// 纯事件行日志）读出来与改动前逐字节一致。
//
// 原版依据（全部实读）：
//   * 字段全集：dsh-session/src/types.ts:95-136 的 SessionHeader
//       version(:100) id(:102) createdAt(:104) cwd(:106) parentSession(:107-112)
//       isSeeded(:113-117) origin(:118-122) delegationDepth(:123-128) agentPreset(:129-135)
//   * 版本常量 4：同文件 :90
//   * 落盘形状 HeaderLine / required 键 :96 / optional 键 :97：
//       dsh-session-persistence-jsonl/src/format.ts:83-98
//   * 键序与「可选字段缺省即省略」：dsh-session-format-v1-to-v2/src/codec.ts:164-175
//     （v4 复用该形状、只换 version：dsh-session-format-v3-to-v4/src/codec.ts:42-45）
//   * 严格校验对照物 isHeaderLine：dsh-session-persistence-jsonl/src/format.ts:159-186
//   * 列表三键形状 listFields：dsh-api-session-controller/src/list.ts:372-382
//   * header 不是事件、不占 seq：format.ts:79-82 与 :313-324（eventLines 只序列化事件）
//
// 断言分组：
//   [A] header 编解码（形状/键序/省略/负例/未知键容忍）
//   [B] 存储层读写：新格式摘掉 header；**旧格式（无 header）事件一条不少且逐字节相同**
//   [C] EnsureHeader 只加不改：旧日志一个字节都不动；重复调用幂等
//   [D] 形状像 header 但字段坏的日志：不判损坏、事件不丢
//   [E] 端到端：新建会话 -> 首行 header -> 重启读回 cwd（不再用全局 cwd）
//   [F] 旧日志端到端：能列出、能读消息、继续对话后**没有**被补上 header
//
// 用法见 tools/build_session_header_probe.ps1（NDK 手工编，不跑全量 cmake）。
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/session/events.h"
#include "dsh/session/header.h"
#include "dsh/session/store.h"

namespace {

namespace fs = std::filesystem;

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string ReadWholeFile(const fs::path& path) {
  std::ifstream file(path, std::ios::in | std::ios::binary);
  if (!file) return std::string();
  return std::string(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
}

std::string FirstLine(const std::string& text) {
  const std::size_t nl = text.find('\n');
  return nl == std::string::npos ? text : text.substr(0, nl);
}

std::size_t CountLines(const std::string& text) {
  std::size_t n = 0;
  for (const char c : text) {
    if (c == '\n') ++n;
  }
  return n;
}

/// 升级前内核落盘的真实形状：**首行就是事件**，没有 header。
/// 8 条事件覆盖一次完整工具轮次（与 surface_compat_probe 的 fixture 同源，
/// 这样两份探针的「旧日志」定义一致）。
const char* kLegacyEvents = R"JSONL({"type":"turn/start","seq":0,"time":1000,"data":{"turn":1}}
{"type":"request/header","seq":1,"time":1000,"data":{"header":{"model":"probe-model"},"reason":"initial"}}
{"type":"step/start","seq":2,"time":1000,"data":{"turn":1,"step":1}}
{"type":"system/message","seq":3,"time":1001,"surfaceOp":"append","data":{"turn":1,"step":1,"message":{"role":"system","content":[{"type":"text","text":"你是旧内核写的系统提示"}]}}}
{"type":"user/message","seq":4,"time":1002,"surfaceOp":"append","data":{"message":{"role":"user","content":[{"type":"text","text":"帮我读一下 README"}]},"source":{"kind":"user"}}}
{"type":"tool/call","seq":5,"time":1003,"data":{"turn":1,"step":1,"callId":"call_1","name":"read","arguments":"{\"path\":\"README.md\"}"}}
{"type":"assistant/message","seq":6,"time":1004,"surfaceOp":"append","data":{"turn":1,"step":1,"message":{"role":"assistant","content":[{"type":"text","text":"我看一下。"}]}}}
{"type":"step/end","seq":8,"time":1006,"data":{"turn":1,"step":1}}
{"type":"turn/end","seq":9,"time":1007,"data":{"turn":1,"reason":{"kind":"stop"}}})JSONL";

std::vector<Json> ParseLines(const std::string& text) {
  std::vector<Json> out;
  std::size_t at = 0;
  while (at <= text.size()) {
    const std::size_t nl = text.find('\n', at);
    const std::string line =
        text.substr(at, nl == std::string::npos ? std::string::npos : nl - at);
    at = (nl == std::string::npos) ? text.size() + 1 : nl + 1;
    if (line.empty()) continue;
    Json v;
    if (dsh::Json::Parse(line, &v).ok()) out.push_back(std::move(v));
  }
  return out;
}

std::vector<std::string> DumpsOf(const std::vector<Json>& rows) {
  std::vector<std::string> out;
  for (const Json& r : rows) out.push_back(r.dump());
  return out;
}

// ------------------------------------------------------------------ 假模型网关
/// 最小 OpenAI 兼容网关：收请求、记 body、回一句正文后收尾（不搞工具）。
class FakeModelGateway final {
 public:
  bool Start() {
    dsh::Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) {
      std::printf("  Listen 失败: %s\n", st.message().c_str());
      return false;
    }
    port_ = listener_->Port();
    thread_ = std::thread([this] { Serve(); });
    return true;
  }
  void Stop() {
    stopping_ = true;
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }
  std::uint16_t port() const { return port_; }
  int requests() const { return requests_.load(); }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<dsh::Connection> conn;
      const dsh::Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }
  void Handle(std::unique_ptr<dsh::Connection> conn) {
    std::string request;
    char chunk[4096];
    std::size_t content_length = 0;
    bool have_head = false;
    for (;;) {
      std::size_t got = 0;
      if (!conn->ReadSome(chunk, sizeof(chunk), &got).ok() || got == 0) break;
      request.append(chunk, got);
      if (!have_head) {
        const std::size_t at = request.find("\r\n\r\n");
        if (at == std::string::npos) continue;
        have_head = true;
        const std::size_t cl = request.find("Content-Length: ");
        if (cl != std::string::npos && cl < at) {
          content_length = std::strtoul(request.c_str() + cl + 16, nullptr, 10);
        }
      }
      if (have_head && request.size() >= request.find("\r\n\r\n") + 4 + content_length) break;
    }
    ++requests_;
    std::string sse;
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"探针答复\"},"
           "\"finish_reason\":null}]}\n\n";
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    sse += "data: [DONE]\n\n";
    std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
    resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += sse;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
};

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("== 会话头 / 血缘字段 / 列表三键探针（task-67）==\n");

  const std::vector<Json> legacy_events = ParseLines(kLegacyEvents);
  std::printf("[0] fixture: 旧格式 %zu 条事件（首行是 turn/start，没有 header）\n",
              legacy_events.size());

  // ================================================================ A 编解码
  std::printf("\n[A] header 编解码（形状 / 键序 / 省略 / 负例）\n");
  dsh::SessionHeader sample;
  sample.version = dsh::kSessionFormatVersion;
  sample.id = "session-probe";
  sample.created_at = 1700000000123LL;
  sample.cwd = "/data/local/tmp/task67/proj";
  sample.is_seeded = false;
  sample.delegation_depth = 0;
  const Json header_json = dsh::SessionHeaderToJson(sample);
  std::printf("  序列化: %s\n", header_json.dump().c_str());

  {
    Check(header_json.get_string("type") == "session", "A1 type == \"session\"");
    Check(header_json.get_int64("version", -1) == 4, "A1b version == 4（实测 " +
              std::to_string(header_json.get_int64("version", -1)) + "）");
    Check(header_json.get_string("id") == "session-probe", "A1c id 原样");
    Check(header_json.get_int64("createdAt", -1) == 1700000000123LL, "A1d createdAt 原样");
    Check(header_json.get_string("cwd") == "/data/local/tmp/task67/proj", "A1e cwd 原样");
    Check(header_json.find("isSeeded") != nullptr && !header_json.get_bool("isSeeded", true),
          "A1f isSeeded == false");
    Check(header_json.get_int64("delegationDepth", -1) == 0, "A1g delegationDepth == 0");
    // 可选字段为空串时**整个键不写**（原版 `...(x === undefined ? {} : {x})`）。
    Check(header_json.find("parentSession") == nullptr, "A2 未设 parentSession 时不写该键");
    Check(header_json.find("origin") == nullptr, "A2b 未设 origin 时不写该键");
    Check(header_json.find("agentPreset") == nullptr, "A2c 未设 agentPreset 时不写该键");
    // 键序照 codec.ts:164-175。
    const char* expect_order[] = {"type", "version", "id", "createdAt", "cwd", "isSeeded",
                                  "delegationDepth"};
    bool order_ok = header_json.object().size() == 7;
    for (std::size_t i = 0; order_ok && i < 7; ++i) {
      order_ok = header_json.object()[i].first == expect_order[i];
    }
    Check(order_ok, "A3 键序 type/version/id/createdAt/cwd/isSeeded/delegationDepth");
  }

  {
    // 往返：ToJson -> Parse -> FromJson 必须逐字段相等。
    Json parsed;
    dsh::SessionHeader back;
    const bool ok = dsh::Json::Parse(header_json.dump(), &parsed).ok() &&
                    dsh::SessionHeaderFromJson(parsed, &back);
    Check(ok, "A4 header 序列化 -> 解析 -> FromJson 成功");
    Check(back.version == 4 && back.id == sample.id && back.created_at == sample.created_at &&
              back.cwd == sample.cwd && back.delegation_depth == 0 && !back.is_seeded &&
              back.parent_session.empty() && back.origin.empty() && back.agent_preset.empty(),
          "A4b 往返后 9 个字段全部相等");
  }

  {
    // 带全部可选字段。
    dsh::SessionHeader full = sample;
    full.parent_session = "session-parent";
    full.origin = "subagent";
    full.delegation_depth = 2;
    full.is_seeded = true;
    full.agent_preset = "ptc";
    const Json j = dsh::SessionHeaderToJson(full);
    Json parsed;
    dsh::SessionHeader back;
    const bool ok = dsh::Json::Parse(j.dump(), &parsed).ok() &&
                    dsh::SessionHeaderFromJson(parsed, &back);
    Check(ok && back.parent_session == "session-parent" && back.origin == "subagent" &&
              back.delegation_depth == 2 && back.is_seeded && back.agent_preset == "ptc",
          "A5 四项可选字段齐全时往返无损");
    // 键序：parentSession 在 isSeeded 之前、origin 在 isSeeded 之后、agentPreset 最后。
    const JsonObject& obj = j.object();
    bool order_ok = true;
    std::vector<std::string> keys;
    for (const auto& kv : obj) keys.push_back(kv.first);
    const std::vector<std::string> expect = {"type",  "version",     "id",        "createdAt",
                                             "cwd",   "parentSession", "isSeeded", "origin",
                                             "delegationDepth", "agentPreset"};
    order_ok = keys == expect;
    Check(order_ok, "A5b 全字段时键序照 codec.ts:164-175");
  }

  {
    // 负例：形状不合法必须拒绝（与原版 isHeaderLine 的判定对齐）。
    auto rejects = [](const std::string& line) {
      Json v;
      if (!dsh::Json::Parse(line, &v).ok()) return false;
      dsh::SessionHeader h;
      return !dsh::SessionHeaderFromJson(v, &h);
    };
    Check(rejects("{\"type\":\"event\",\"version\":4,\"id\":\"s\",\"createdAt\":1,"
                  "\"isSeeded\":false,\"delegationDepth\":0}"),
          "A6 负例：type 不是 session 被拒");
    Check(rejects("{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"createdAt\":1,"
                  "\"delegationDepth\":0}"),
          "A6b 负例：缺 isSeeded 被拒");
    Check(rejects("{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"createdAt\":-1,"
                  "\"isSeeded\":false,\"delegationDepth\":0}"),
          "A6c 负例：createdAt 为负被拒");
    Check(rejects("{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"createdAt\":1,"
                  "\"isSeeded\":false,\"delegationDepth\":0,\"origin\":\"fork\"}"),
          "A6d 负例：origin 不是 subagent 被拒（format.ts:181-182）");
    Check(rejects("{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"createdAt\":1,"
                  "\"isSeeded\":false,\"delegationDepth\":0,\"cwd\":5}"),
          "A6e 负例：cwd 不是字符串被拒");
    // 有意放宽：未知键不判非法（header.h 注释第 2 条）。
    Json extra;
    dsh::SessionHeader h;
    Check(dsh::Json::Parse("{\"type\":\"session\",\"version\":4,\"id\":\"s\","
                           "\"createdAt\":1,\"isSeeded\":false,\"delegationDepth\":0,"
                           "\"futureField\":\"x\"}",
                           &extra).ok() &&
              dsh::SessionHeaderFromJson(extra, &h),
          "A7 放宽：未知键 tolerated（不把整份日志判损坏）");
    Check(dsh::LooksLikeSessionHeader(extra), "A8 LooksLikeSessionHeader 认 header");
    Json event_line;
    dsh::Json::Parse("{\"type\":\"turn/start\",\"seq\":0,\"time\":1,\"data\":{}}",
                     &event_line);
    Check(!dsh::LooksLikeSessionHeader(event_line), "A8b 事件行不被当成 header");
  }

  // ================================================================ B 存储层
  std::printf("\n[B] 存储层：新格式摘掉 header / 旧格式一条不少\n");
  const std::string root = "/data/local/tmp/task67_home";
  std::error_code ec;
  fs::remove_all(root, ec);
  fs::create_directories(root, ec);

  const std::string new_sid = "session-new-header";
  const std::string legacy_sid = "session-legacy-noheader";
  {
    // 新格式：header + 事件。
    dsh::SessionStore store(root, root);
    const dsh::Status header_status = store.EnsureHeader(new_sid, sample);
    Check(header_status.ok(), "B0 EnsureHeader 成功（新会话）");
    for (const Json& ev : legacy_events) {
      (void)store.Append(new_sid, ev);
    }
    // 旧格式：只有事件，**没有** header。
    for (const Json& ev : legacy_events) {
      (void)store.Append(legacy_sid, ev);
    }
  }
  {
    dsh::SessionStore store(root, root);
    std::vector<Json> events;
    std::size_t bad = 0;
    dsh::SessionHeader header;
    bool has_header = false;
    const dsh::Status st = store.ReadLog(new_sid, &events, &bad, &header, &has_header);
    Check(st.ok() && has_header, "B1 新格式：读回 has_header=true");
    Check(events.size() == legacy_events.size(),
          "B1b 新格式：header 被摘掉，事件仍是 " + std::to_string(legacy_events.size()) +
              " 条（实测 " + std::to_string(events.size()) + " 条）");
    Check(header.cwd == sample.cwd && header.id == sample.id && header.version == 4,
          "B1c 新格式：header 字段读回正确");
    Check(bad == 0, "B1d 新格式：坏行 0 条");

    std::vector<Json> legacy_read;
    dsh::SessionHeader legacy_header;
    bool legacy_has_header = true;
    const dsh::Status st2 =
        store.ReadLog(legacy_sid, &legacy_read, &bad, &legacy_header, &legacy_has_header);
    Check(st2.ok() && !legacy_has_header, "B2 旧格式：has_header=false（不报错）");
    Check(legacy_read.size() == legacy_events.size(),
          "B2b 旧格式：事件仍是 " + std::to_string(legacy_events.size()) + " 条（实测 " +
              std::to_string(legacy_read.size()) + " 条）");
    // 硬指标：两份日志读出的事件**逐字节相同**。
    const std::vector<std::string> a = DumpsOf(events);
    const std::vector<std::string> b = DumpsOf(legacy_read);
    Check(a == b, "B2c 新格式与旧格式读出的事件逐字节相同（兼容性硬指标）");

    // ReadAll（不带 header 参数的那条旧 API）行为必须一致：旧日志条数不变。
    std::vector<Json> via_readall;
    Check(store.ReadAll(legacy_sid, &via_readall).ok() &&
              via_readall.size() == legacy_events.size(),
          "B2d ReadAll 读旧日志条数一致（实测 " + std::to_string(via_readall.size()) + " 条）");
    std::vector<Json> new_readall;
    Check(store.ReadAll(new_sid, &new_readall).ok() &&
              new_readall.size() == legacy_events.size(),
          "B2e ReadAll 读新日志自动跳过 header（实测 " +
              std::to_string(new_readall.size()) + " 条）");

    // ReadHeader：只读首行。
    dsh::SessionHeader only_header;
    bool only_has = false;
    Check(store.ReadHeader(new_sid, &only_header, &only_has).ok() && only_has &&
              only_header.id == sample.id,
          "B3 ReadHeader 新格式读到 header");
    dsh::SessionHeader none;
    bool none_has = true;
    Check(store.ReadHeader(legacy_sid, &none, &none_has).ok() && !none_has,
          "B3b ReadHeader 旧格式：has_header=false 且不是错误");
  }

  // ================================================================ C 只加不改
  std::printf("\n[C] EnsureHeader 只加不改（旧日志绝不被重写）\n");
  {
    dsh::SessionStore store(root, root);
    const fs::path legacy_path = fs::path(root) / "sessions" /
                                 ("--" + dsh::SessionStore::SanitizeCwd(root) + "--") /
                                 (legacy_sid + ".jsonl");
    const std::string before = ReadWholeFile(legacy_path);
    Check(!before.empty() && FirstLine(before).find("turn/start") != std::string::npos,
          "C0 旧日志首行确实是事件（实测: " + FirstLine(before).substr(0, 40) + "...）");
    // 对旧日志调 EnsureHeader：必须一个字节都不动。
    (void)store.EnsureHeader(legacy_sid, sample);
    const std::string after = ReadWholeFile(legacy_path);
    Check(before == after, "C1 对旧日志调用 EnsureHeader 后文件逐字节未变（实测 " +
                               std::to_string(before.size()) + " -> " +
                               std::to_string(after.size()) + " 字节）");
    Check(FirstLine(after).find("turn/start") != std::string::npos,
          "C1b 旧日志首行仍是事件，没有被插进 header");

    // 幂等：对新会话再调一次，不重复写。
    const fs::path new_path = fs::path(root) / "sessions" /
                              ("--" + dsh::SessionStore::SanitizeCwd(root) + "--") /
                              (new_sid + ".jsonl");
    const std::size_t size_before = fs::file_size(new_path, ec);
    (void)store.EnsureHeader(new_sid, sample);
    const std::size_t size_after = fs::file_size(new_path, ec);
    Check(size_before == size_after, "C2 EnsureHeader 幂等（重复调用不追加，实测 " +
                                        std::to_string(size_before) + " -> " +
                                        std::to_string(size_after) + " 字节）");
    // 新文件只有 1 行 header + 9 行事件。
    Check(CountLines(ReadWholeFile(new_path)) == legacy_events.size() + 1,
          "C2b 新日志共 " + std::to_string(legacy_events.size() + 1) +
              " 行（1 header + " + std::to_string(legacy_events.size()) + " 事件，实测 " +
              std::to_string(CountLines(ReadWholeFile(new_path))) + " 行）");
  }

  // ================================================================ D 坏 header
  std::printf("\n[D] 形状像 header 但字段坏的日志：不判损坏、事件不丢\n");
  {
    const std::string broken_sid = "session-broken-header";
    // 手工写：首行像 header（type=session 有 version）但缺 delegationDepth。
    std::string text =
        "{\"type\":\"session\",\"version\":4,\"id\":\"session-broken-header\","
        "\"createdAt\":1,\"isSeeded\":false}\n";
    for (const Json& ev : legacy_events) {
      text += ev.dump();
      text += '\n';
    }
    dsh::SessionStore store(root, root);
    std::FILE* file = std::fopen(
        (fs::path(root) / "sessions" / ("--" + dsh::SessionStore::SanitizeCwd(root) + "--") /
         (broken_sid + ".jsonl")).string().c_str(),
        "wb");
    if (file != nullptr) {
      std::fwrite(text.data(), 1, text.size(), file);
      std::fclose(file);
    }
    std::vector<Json> events;
    dsh::SessionHeader header;
    bool has_header = false;
    const dsh::Status st = store.ReadLog(broken_sid, &events, nullptr, &header, &has_header);
    Check(st.ok(), "D1 坏 header 的日志读取本身不报错");
    Check(has_header, "D1b 仍判定为「有 header 行」（不把它降级成事件）");
    Check(events.size() == legacy_events.size(),
          "D1c 事件一条不少（实测 " + std::to_string(events.size()) + " 条）");
    Check(header.cwd.empty() && header.delegation_depth == 0,
          "D1d 坏 header 退回默认值（cwd 空 -> 上层退回全局 cwd）");
  }

  // ================================================================ E 端到端
  std::printf("\n[E] 端到端：新建会话 -> 首行 header -> 重启读回 cwd\n");
  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;

  const std::string home = "/data/local/tmp/task67_engine_home";
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  auto make_config = [&](const std::string& cwd) {
    dsh::EngineConfig cfg;
    cfg.home_dir = home;
    cfg.cwd = cwd;
    cfg.bind_host = "127.0.0.1";
    cfg.bind_port = 0;
    cfg.launch_token = "probe-token-task67";
    cfg.default_workspace_root = home + "/workspace";
    cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
    cfg.llm_api_key = "probe-key";
    cfg.llm_model = "probe-model";
    cfg.llm_provider = "probe";
    return cfg;
  };

  const std::string engine_cwd = home;                      // 全局 cwd（目录归属）
  const std::string session_cwd = home + "/proj-other-cwd";  // 该会话自己的 cwd

  auto rpc = [](dsh::Engine* engine, const std::string& cookie, const std::string& method,
                const std::string& args) -> Json {
    std::string response;
    const dsh::Status st = engine->HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    if (!dsh::Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };
  auto login = [](dsh::Engine* engine) {
    std::string cookie;
    std::string resp;
    (void)engine->HandleHttp("GET", "/?token=probe-token-task67", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
    return cookie;
  };

  std::string created_sid;
  {
    dsh::Engine engine(make_config(engine_cwd));
    const dsh::Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start 失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);
    Check(!cookie.empty(), "E0 凭据交换拿到 cookie");

    const Json created = value_of(rpc(&engine, cookie, "session/create",
                                      "{\"request\":{\"cwd\":\"" + session_cwd + "\"}}"));
    created_sid = created.get_string("sessionId");
    Check(!created_sid.empty(), "E1 session/create 成功（" + created_sid + "）");

    // 空白会话**照常出现在列表里**（task-107 起，对齐原版 list.ts:145-178：
    // 服务端返回 blank 行、显隐交给客户端 tree.ts:229-248 的 sessionVisible），
    // 但仍然不产生文件（延迟实体化不变）。
    {
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      const Json* items = list.find("items");
      const Json* row = nullptr;
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          if (item.get_string("sessionId") == created_sid) row = &item;
        }
      }
      Check(row != nullptr, "E2 空白会话出现在 session/list 里（task-107：服务端不过滤 blank）");
      if (row != nullptr) {
        Check(row->get_bool("blank", false), "E2b 该行 blank == true（显隐由客户端决定）");
      }
      const fs::path blank_path = fs::path(home) / "sessions" /
                                  ("--" + dsh::SessionStore::SanitizeCwd(engine_cwd) + "--") /
                                  (created_sid + ".jsonl");
      Check(!fs::exists(blank_path), "E2c 空白会话仍然不落盘（延迟实体化不变）");
    }

    // 发一条消息让会话真正落盘。
    const int before = gateway.requests();
    (void)rpc(&engine, cookie, "session/prompt",
              "{\"request\":{\"sessionId\":\"" + created_sid +
                  "\",\"content\":[{\"type\":\"text\",\"text\":\"你好\"}]}}");
    for (int i = 0; i < 3000 && gateway.requests() <= before; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    Check(gateway.requests() > before, "E3 模型收到请求（会话已产生内容）");

    // 等落盘稳定：读文件直到首行出现。
    const fs::path path = fs::path(home) / "sessions" /
                          ("--" + dsh::SessionStore::SanitizeCwd(engine_cwd) + "--") /
                          (created_sid + ".jsonl");
    std::string text;
    for (int i = 0; i < 300 && text.empty(); ++i) {
      text = ReadWholeFile(path);
      if (text.empty()) std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    const std::string first = FirstLine(text);
    std::printf("  落盘首行: %s\n", first.substr(0, 220).c_str());
    Check(!first.empty(), "E4 会话日志已落盘");
    Json header_line;
    const bool parsed = dsh::Json::Parse(first, &header_line).ok();
    Check(parsed && header_line.get_string("type") == "session",
          "E5 首行是 header 行（type == session）");
    Check(header_line.get_int64("version", -1) == 4, "E5b header version == 4");
    Check(header_line.get_string("id") == created_sid, "E5c header id == sessionId");
    Check(header_line.get_string("cwd") == session_cwd,
          "E5d header cwd == 建会话时传的 cwd（实测 " + header_line.get_string("cwd") + "）");
    Check(header_line.find("isSeeded") != nullptr && !header_line.get_bool("isSeeded", true),
          "E5e header isSeeded == false（顶层会话）");
    Check(header_line.get_int64("delegationDepth", -1) == 0, "E5f header delegationDepth == 0");
    Check(header_line.find("parentSession") == nullptr && header_line.find("origin") == nullptr,
          "E5g 顶层会话不写 parentSession / origin（原版可选字段语义）");
    Check(header_line.get_int64("createdAt", 0) > 0, "E5h header createdAt 为正");

    // 列表三键。
    {
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      const Json* items = list.find("items");
      const Json* row = nullptr;
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          if (item.get_string("sessionId") == created_sid) row = &item;
        }
      }
      Check(row != nullptr, "E6 会话出现在 session/list 里");
      if (row != nullptr) {
        std::printf("  列表行: %s\n", row->dump().c_str());
        Check(row->find("delegationDepth") != nullptr &&
                  row->get_int64("delegationDepth", -1) == 0,
              "E6b 列表带 delegationDepth == 0（主会话）");
        Check(row->find("cwd") != nullptr && row->get_string("cwd") == session_cwd,
              "E6c 列表带 cwd == 会话自己的 cwd");
        Check(row->find("parentSessionId") == nullptr, "E6d 主会话没有 parentSessionId 键");
        Check(row->find("origin") == nullptr, "E6e 主会话没有 origin 键");
      }
    }
    engine.Stop();
  }

  // 重启：新 Engine，config.cwd 仍是 engine_cwd，但该会话的 cwd 必须从 header 读回。
  {
    dsh::Engine engine(make_config(engine_cwd));
    const dsh::Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start（重启）失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);
    const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
    const Json* items = list.find("items");
    const Json* row = nullptr;
    if (items != nullptr && items->is_array()) {
      for (const Json& item : items->array()) {
        if (item.get_string("sessionId") == created_sid) row = &item;
      }
    }
    Check(row != nullptr, "E7 重启后会话仍在列表里");
    if (row != nullptr) {
      Check(row->get_string("cwd") == session_cwd,
            "E7b 重启后 cwd 从 header 读回（不是全局 cwd；实测 " +
                row->get_string("cwd") + "）");
    }
    // 消息仍能读回（header 不污染事件流）。
    const Json messages = value_of(
        rpc(&engine, cookie, "session/messages",
            "{\"request\":{\"sessionId\":\"" + created_sid + "\"}}"));
    const Json* records = messages.find("records");
    const std::size_t n = (records != nullptr && records->is_array()) ? records->array().size() : 0;
    bool has_header_record = false;
    if (records != nullptr && records->is_array()) {
      for (const Json& rec : records->array()) {
        const Json* env = rec.find("event");
        if (env != nullptr && env->get_string("type") == "session") has_header_record = true;
      }
    }
    Check(n > 0, "E8 重启后 session/messages 读回 " + std::to_string(n) + " 条");
    Check(!has_header_record, "E8b records 里**没有** header 行（header 不是事件）");
    engine.Stop();
  }

  // ================================================================ F 旧日志端到端
  std::printf("\n[F] 旧日志端到端：能列出/能读消息/继续对话后仍不补 header\n");
  {
    // 在 Engine 启动**之前**把旧日志放到磁盘上（这正是「升级后第一次启动」的场景）。
    const std::string legacy_engine_sid = "session-legacy-e2e";
    {
      dsh::SessionStore store(home, engine_cwd);
      for (const Json& ev : legacy_events) {
        (void)store.Append(legacy_engine_sid, ev);
      }
    }
    const fs::path legacy_path = fs::path(home) / "sessions" /
                                 ("--" + dsh::SessionStore::SanitizeCwd(engine_cwd) + "--") /
                                 (legacy_engine_sid + ".jsonl");
    const std::string before = ReadWholeFile(legacy_path);
    Check(FirstLine(before).find("turn/start") != std::string::npos,
          "F0 旧日志首行是事件（无 header）");

    dsh::Engine engine(make_config(engine_cwd));
    const dsh::Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start（旧日志）失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);

    // 1) 旧会话必须出现在列表里（回归底线：升级后旧会话不能消失）。
    {
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      const Json* items = list.find("items");
      const Json* row = nullptr;
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          if (item.get_string("sessionId") == legacy_engine_sid) row = &item;
        }
      }
      Check(row != nullptr, "F1 旧会话出现在 session/list 里（升级后历史没消失）");
      if (row != nullptr) {
        // 旧日志没有 header，运行时 cwd 退回全局 cwd（与改动前逐字节一致）；
        // 列表行的 cwd 键也从这份内存 header 出，所以它等于全局 cwd。
        Check(row->get_string("cwd") == engine_cwd,
              "F1b 旧日志没有 header，cwd 退回全局 cwd（实测 " + row->get_string("cwd") + "）");
        Check(row->get_int64("delegationDepth", -1) == 0,
              "F1c 旧会话 delegationDepth == 0（默认值）");
      }
    }
    // 2) 消息读回条数不变。
    {
      const Json messages = value_of(
          rpc(&engine, cookie, "session/messages",
              "{\"request\":{\"sessionId\":\"" + legacy_engine_sid + "\"}}"));
      const Json* records = messages.find("records");
      const std::size_t n =
          (records != nullptr && records->is_array()) ? records->array().size() : 0;
      Check(n == legacy_events.size(),
          "F2 旧会话 session/messages 读回 " + std::to_string(n) + " 条（应 " +
              std::to_string(legacy_events.size()) + " 条）");
    }
    // 3) 继续对话：模型请求里必须带上旧历史（task-57 的同类回归）。
    {
      const int before_req = gateway.requests();
      (void)rpc(&engine, cookie, "session/prompt",
                "{\"request\":{\"sessionId\":\"" + legacy_engine_sid +
                    "\",\"content\":[{\"type\":\"text\",\"text\":\"继续\"}]}}");
      for (int i = 0; i < 3000 && gateway.requests() <= before_req; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
      Check(gateway.requests() > before_req, "F3 旧会话能继续跑（模型收到请求）");
      std::this_thread::sleep_for(std::chrono::milliseconds(200));
      const std::string after = ReadWholeFile(legacy_path);
      Check(FirstLine(after).find("turn/start") != std::string::npos,
            "F3b 继续对话后旧日志首行**仍**是事件（没有被插进 header）");
      Check(CountLines(after) > CountLines(before),
            "F3c 新事件正常追加（行数 " + std::to_string(CountLines(before)) + " -> " +
                std::to_string(CountLines(after)) + "）");
      // 再重启一次：仍然可读（旧格式 + 追加事件混排）。
      engine.Stop();
      dsh::Engine engine2(make_config(engine_cwd));
      const dsh::Status started2 = engine2.Start();
      Check(started2.ok(), "F4 旧格式日志 + 新追加事件后仍能启动");
      if (started2.ok()) {
        const std::string cookie2 = login(&engine2);
        const Json messages = value_of(
            rpc(&engine2, cookie2, "session/messages",
                "{\"request\":{\"sessionId\":\"" + legacy_engine_sid + "\"}}"));
        const Json* records = messages.find("records");
        const std::size_t m =
            (records != nullptr && records->is_array()) ? records->array().size() : 0;
        Check(m > legacy_events.size(),
            "F4b 重启后读到全部事件（" + std::to_string(m) + " 条 > 旧 " +
                std::to_string(legacy_events.size()) + " 条）");
        engine2.Stop();
      }
    }
  }

  // ================================================================ G fork
  std::printf("\n[G] session/fork：新会话也带 header（cwd 不丢）\n");
  {
    dsh::Engine engine(make_config(engine_cwd));
    const dsh::Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start（fork）失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);
    const Json forked = value_of(
        rpc(&engine, cookie, "session/fork",
            "{\"request\":{\"sessionId\":\"" + created_sid + "\"}}"));
    const std::string fork_sid = forked.get_string("sessionId");
    Check(!fork_sid.empty(), "G1 session/fork 成功（" + fork_sid + "）");
    const fs::path path = fs::path(home) / "sessions" /
                          ("--" + dsh::SessionStore::SanitizeCwd(engine_cwd) + "--") /
                          (fork_sid + ".jsonl");
    const std::string text = ReadWholeFile(path);
    Json header_line;
    const bool parsed = !text.empty() && dsh::Json::Parse(FirstLine(text), &header_line).ok();
    Check(parsed && header_line.get_string("type") == "session",
          "G2 fork 出来的会话首行是 header");
    const std::string fork_cwd = header_line.get_string("cwd");
    Check(fork_cwd == session_cwd,
          "G2b fork 的 header 继承源会话 cwd（实测 " + fork_cwd + "）");
    Check(header_line.find("parentSession") == nullptr && header_line.find("origin") == nullptr,
          "G2c fork 不写 parentSession/origin（普通 fork 不属于 subagent 树）");
    engine.Stop();
  }

  gateway.Stop();
  std::printf("\n== 失败数 %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}