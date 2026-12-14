// SPDX-License-Identifier: Apache-2.0
// tools/surface_compat_probe.cc —— 真机探针：surfaceOp 读侧兼容（task-57 P0 回归）
//                                  + surface 折叠 / replace 遮蔽（task-75 P0）。
//
// 背景（回归现象，A1-session-storage.md 末尾「修复期间新增的风险」）：
//   task-26 把 RebuildHistoryFromEvents 改成「事件没有 surfaceOp 就 continue」
//   （engine.cc:3800-3801 的旧代码）。但升级前落盘的所有会话日志里，五种表面
//   事件都没有 surfaceOp 字段。于是升级后打开任何旧会话：session/messages 与
//   session/follow 的 records 照常返回，但**派生历史为空**，客户端折叠后一行
//   都没有 —— 用户的全部历史对话看起来消失了。
//
// 修复（engine.cc:3770-3801 IsSurfaceEligibleType / ParticipatesInHistory）：
//   判定顺序反一下：先按 type 判断是不是五种表面事件，是就投影；surfaceOp
//   缺失视同 append（与 dsh-flutter/lib/dsh/models.dart:60-66 的 isAppendOrigin
//   逐条一致），只有非表面事件类型才跳过。
//
// 本探针验证（全部实测，不许只看代码）：
//   [A1] 旧格式（无 surfaceOp）派生 4 条消息（system/user/assistant/tool）
//   [A2] 顺序与角色正确，tool 消息带 tool_call_id
//   [A3] 新格式（surfaceOp:"append"）同样派生 4 条
//   [A4] 两份派生结果**逐字节相同**（兼容性硬指标）
//   [A5] surfaceOp 是 replace 对象时不被丢弃（遮蔽语义留待折叠器）
//   [A6] 非表面事件（turn/start、step/start、tool/call、request/header）不投影
//   [A7] SessionEventFromJson -> SessionEventToJson 无损透传
//        sourceEventSeqs / ignorable（events.h:39-58、events.cc:61-96）
//
// task-75（surface 折叠 / replace 遮蔽）新增：
//   [C1] [S,A,B,C,D] + replace{3,4} -> 派生里 B/C 消失，R 与新节点在位
//   [C2] FoldSurface 的 nodes 序列 = 压缩后的表面序（核对 seq 列表）
//   [C3] 被 replace 遮蔽的节点**不再**是合法 replace 目标（第二次 replace 命中
//        已消失的 seq -> 原版语义：start seq not found in surface）
//   [C4] 严格模式（原版口径）：区间不存在 -> Status 错误，文本照抄原版
//   [C5] 严格模式：endSeq<startSeq -> "is after end seq"
//   [C6] 严格模式：startSeq 不小于自身 seq -> "must reference earlier events"
//   [C7] 兼容模式：非法 replace 降级为 append（不丢节点，degraded 有记录）
//   [C8] 严格模式：sourceEventSeqs 漏掉被遮蔽节点 -> 抛错（surface.ts:361-364）
//   [D1]-[D4] 端到端：磁盘日志含 replace -> session/prompt 的请求体里被遮蔽的
//        文本不出现、摘要文本出现（这才是「压缩真的让上下文变小」的实测）
//   [B1] 真旧日志写到磁盘 -> Engine 启动 -> session/messages 能读回 records
//   [B2] 真旧日志 -> session/prompt -> 模型请求里**带上了旧历史**
//        （这才是用户可见的症状：升级后「历史消失」）
//
// 用法（NDK 手工编，与 tools/build_history_probe.ps1 同款；见
// tools/build_surface_compat_probe.ps1）：
//   adb push surface_compat_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/surface_compat_probe
//   adb shell /data/local/tmp/surface_compat_probe
#include <algorithm>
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
#include "dsh/session/store.h"
// surface 折叠（task-75）：nodes + replace 遮蔽。探针要分别验证
// 兼容模式（本内核读侧口径）与严格模式（原版口径：非法替换抛错）。
#include "dsh/session/surface_fold.h"

/// 被探针调用的内核内部函数（定义在 src/core/engine.cc:3842 的 dsh 命名空间，
/// 是外部链接的普通函数但未在任何头文件里声明）。这里前置声明它，
/// 这样探针能直接验证派生逻辑，且**不改被测源码**。
namespace dsh {
JsonArray RebuildHistoryFromEvents(const std::vector<Json>& events);
}  // namespace dsh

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


// ------------------------------------------------------------------ 旧格式日志
//
// 升级前内核落盘的真实形状：信封只有 type/seq/time/data，**没有** surfaceOp。
// 事件序列覆盖一次完整工具轮次（含非表面事件，用来验证它们不投影）。
const char* kLegacyLog = R"JSONL({"type":"turn/start","seq":0,"time":1000,"data":{"turn":1}})
{"type":"request/header","seq":1,"time":1000,"data":{"header":{"model":"probe-model"},"reason":"initial"}}
{"type":"step/start","seq":2,"time":1000,"data":{"turn":1,"step":1}}
{"type":"system/message","seq":3,"time":1001,"data":{"turn":1,"step":1,"message":{"role":"system","content":[{"type":"text","text":"你是旧内核写的系统提示"}]}}}
{"type":"user/message","seq":4,"time":1002,"data":{"message":{"role":"user","content":[{"type":"text","text":"帮我读一下 README"}]},"source":{"kind":"user"}}}
{"type":"tool/call","seq":5,"time":1003,"data":{"turn":1,"step":1,"callId":"call_legacy_1","name":"read","arguments":"{\"path\":\"README.md\"}"}}
{"type":"assistant/message","seq":6,"time":1004,"data":{"turn":1,"step":1,"message":{"role":"assistant","content":[{"type":"text","text":"我看一下。"},{"type":"tool-call","id":"call_legacy_1","name":"read","arguments":"{\"path\":\"README.md\"}"}]}}}
{"type":"tool/result","seq":7,"time":1005,"data":{"turn":1,"step":1,"message":{"role":"tool","toolCallId":"call_legacy_1","content":[{"type":"text","text":"# README 旧内核结果"}]}}}
{"type":"step/end","seq":8,"time":1006,"data":{"turn":1,"step":1}}
{"type":"turn/end","seq":9,"time":1007,"data":{"turn":1,"reason":{"kind":"stop"}}})JSONL";

const char* kAllSurfaceTypes[] = {"system/message", "developer/message", "user/message",
                                  "assistant/message", "tool/result"};

bool IsSurfaceType(const std::string& type) {
  for (const char* t : kAllSurfaceTypes) {
    if (type == t) return true;
  }
  return false;
}

/// 把一份 jsonl 文本解析成事件数组（空行跳过）。
std::vector<Json> ParseLog(const std::string& text) {
  std::vector<Json> out;
  std::size_t at = 0;
  while (at <= text.size()) {
    const std::size_t nl = text.find('\n', at);
    const std::string line = text.substr(at, nl == std::string::npos ? std::string::npos : nl - at);
    at = (nl == std::string::npos) ? text.size() + 1 : nl + 1;
    if (line.empty()) continue;
    Json v;
    if (dsh::Json::Parse(line, &v).ok()) out.push_back(std::move(v));
  }
  return out;
}

/// 把旧格式事件逐条改写成新格式：**唯一差别**是给五种表面事件加
/// surfaceOp:"append"，其余字段与顺序原样保留（这样「派生结果逐字节相同」
/// 才是对兼容性的真检验，而不是两份不同 fixture 的巧合）。
std::vector<Json> ToNewFormat(const std::vector<Json>& legacy) {
  std::vector<Json> out;
  out.reserve(legacy.size());
  for (const Json& env : legacy) {
    const std::string type = env.get_string("type");
    JsonObject obj;
    obj.emplace_back("type", Json(type));
    obj.emplace_back("seq", Json(env.get_int64("seq")));
    obj.emplace_back("time", Json(env.get_int64("time")));
    if (IsSurfaceType(type)) obj.emplace_back("surfaceOp", Json(std::string("append")));
    const Json* data = env.find("data");
    obj.emplace_back("data", data == nullptr ? Json(JsonObject{}) : *data);
    out.push_back(Json(std::move(obj)));
  }
  return out;
}

/// 派生结果压成「逐条 dump」以便逐字节比较。
std::vector<std::string> DumpsOf(const JsonArray& arr) {
  std::vector<std::string> rows;
  for (const Json& m : arr) rows.push_back(m.dump());
  return rows;
}

void DumpMessages(const char* label, const JsonArray& arr) {
  std::printf("  %s 派生 %zu 条:\n", label, arr.size());
  for (const Json& m : arr) {
    std::printf("    %s\n", m.dump().substr(0, 160).c_str());
  }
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
  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }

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
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
    }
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
  std::mutex mu_;
  std::vector<std::string> bodies_;
};

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("== surfaceOp 读侧兼容探针（task-57）==\n");

  const std::vector<Json> legacy = ParseLog(kLegacyLog);
  const std::vector<Json> current = ToNewFormat(legacy);
  std::printf("[0] fixture: 旧格式 %zu 条事件，新格式 %zu 条（差别只有 surfaceOp）\n",
              legacy.size(), current.size());

  // ---- A1/A2：旧格式必须派生 4 条 ----
  std::printf("\n[A] 纯函数派生（RebuildHistoryFromEvents）\n");
  const JsonArray old_derived = dsh::RebuildHistoryFromEvents(legacy);
  DumpMessages("旧格式（无 surfaceOp）", old_derived);
  Check(old_derived.size() == 4,
        "A1 旧格式派生 4 条消息（实测 " + std::to_string(old_derived.size()) + " 条）");
  const std::vector<std::string> old_rows = DumpsOf(old_derived);
  const char* expect_roles[] = {"system", "user", "assistant", "tool"};
  bool roles_ok = old_derived.size() == 4;
  for (std::size_t i = 0; roles_ok && i < 4; ++i) {
    if (old_derived[i].get_string("role") != expect_roles[i]) roles_ok = false;
  }
  Check(roles_ok, "A2 旧格式派生角色顺序 = system/user/assistant/tool");
  bool tool_ok = false;
  if (old_derived.size() == 4) {
    const Json& tool = old_derived[3];
    tool_ok = tool.get_string("tool_call_id") == "call_legacy_1";
  }
  Check(tool_ok, "A2b tool 消息带 tool_call_id=call_legacy_1");
  bool assistant_calls_ok = false;
  if (old_derived.size() == 4) {
    const Json* calls = old_derived[2].find("tool_calls");
    assistant_calls_ok = calls != nullptr && calls->is_array() && calls->array().size() == 1;
  }
  Check(assistant_calls_ok, "A2c assistant 消息带 1 条 tool_calls");

  // ---- A3/A4：新格式派生必须与旧格式逐字节相同 ----
  const JsonArray new_derived = dsh::RebuildHistoryFromEvents(current);
  DumpMessages("新格式（surfaceOp:append）", new_derived);
  Check(new_derived.size() == 4,
        "A3 新格式派生 4 条消息（实测 " + std::to_string(new_derived.size()) + " 条）");
  const std::vector<std::string> new_rows = DumpsOf(new_derived);
  bool byte_same = old_rows.size() == new_rows.size();
  if (byte_same) {
    for (std::size_t i = 0; i < old_rows.size(); ++i) {
      if (old_rows[i] != new_rows[i]) {
        byte_same = false;
        std::printf("  首次差异 @%zu:\n    旧: %s\n    新: %s\n", i,
                    old_rows[i].c_str(), new_rows[i].c_str());
        break;
      }
    }
  }
  Check(byte_same, "A4 旧格式与新格式派生结果**逐字节相同**");

  // ---- A5：surfaceOp 为 replace 对象 —— task-57 断言「仍投影不丢历史」，
  //           task-75 起改为「投影但遮蔽被替换区间」：替换节点本身仍在历史里，
  //           被它遮蔽的节点消失。两者共同保证「不丢 replace 节点」这一底线。
  {
    std::vector<Json> replaced;
    for (const Json& env : current) {
      if (env.get_string("type") == "assistant/message") {
        JsonObject obj;
        obj.emplace_back("type", Json(std::string("assistant/message")));
        obj.emplace_back("seq", Json(env.get_int64("seq")));
        obj.emplace_back("time", Json(env.get_int64("time")));
        JsonObject op;
        op.emplace_back("op", Json(std::string("replace")));
        op.emplace_back("startSeq", Json(static_cast<std::int64_t>(4)));
        op.emplace_back("endSeq", Json(static_cast<std::int64_t>(4)));
        obj.emplace_back("surfaceOp", Json(JsonObject(std::move(op))));
        JsonArray sources;
        sources.push_back(Json(static_cast<std::int64_t>(4)));
        obj.emplace_back("sourceEventSeqs", Json(std::move(sources)));
        obj.emplace_back("data", *env.find("data"));
        replaced.push_back(Json(std::move(obj)));
      } else {
        replaced.push_back(env);
      }
    }
    const JsonArray r = dsh::RebuildHistoryFromEvents(replaced);
    // seq 4 是那条 user/message（「帮我读一下 README」），被 seq 6 的 assistant 遮蔽。
    std::string joined;
    for (const Json& m : r) joined += m.get_string("content") + "\n";
    Check(r.size() == 3, "A5 replace 节点本身仍投影、被遮蔽的 user 消失（实测 " +
                             std::to_string(r.size()) + " 条）");
    Check(joined.find("帮我读一下 README") == std::string::npos,
          "A5a 被 replace{4,4} 遮蔽的 user 消息已不在派生历史里");
    Check(joined.find("我看一下。") != std::string::npos,
          "A5b 替换节点（assistant）自己的内容仍在，不丢历史");
  }

  // ---- A6：非表面事件不投影 ----
  {
    std::vector<Json> only_non_surface;
    for (const Json& env : legacy) {
      if (!IsSurfaceType(env.get_string("type"))) only_non_surface.push_back(env);
    }
    const JsonArray r = dsh::RebuildHistoryFromEvents(only_non_surface);
    Check(r.empty(), "A6 非表面事件（turn/step/tool-call/header）一条都不投影（实测 " +
                         std::to_string(r.size()) + " 条）");
  }

  // ---- A7：sourceEventSeqs / ignorable 读写无损 ----
  {
    const char* line =
        "{\"type\":\"tool/result\",\"seq\":7,\"time\":9,\"surfaceOp\":\"append\","
        "\"sourceEventSeqs\":[3,4],\"ignorable\":true,"
        "\"data\":{\"message\":{\"role\":\"tool\",\"toolCallId\":\"c1\",\"content\":[]}}}";
    Json parsed;
    Check(dsh::Json::Parse(line, &parsed).ok(), "A7 样本 JSON 可解析");
    dsh::SessionEvent ev;
    const bool ok = dsh::SessionEventFromJson(parsed, &ev);
    Check(ok, "A7 SessionEventFromJson 成功");
    const Json back = dsh::SessionEventToJson(ev);
    const Json* sources = back.find("sourceEventSeqs");
    const Json* ign = back.find("ignorable");
    Check(sources != nullptr && sources->is_array() && sources->array().size() == 2,
          "A7a sourceEventSeqs 读进来再写回不丢（实测 "
              + (sources == nullptr ? std::string("缺") : std::to_string(sources->array().size()))
              + " 个）");
    Check(ign != nullptr && ign->is_bool() && ign->as_bool(false),
          "A7b ignorable:true 读进来再写回不丢");
    std::printf("    写回: %s\n", back.dump().c_str());
    // 反例：ignorable 缺失时不得凭空出现。
    Json plain;
    dsh::Json::Parse("{\"type\":\"turn/start\",\"seq\":0,\"time\":1,\"data\":{}}", &plain);
    dsh::SessionEvent ev2;
    (void)dsh::SessionEventFromJson(plain, &ev2);
    const Json back2 = dsh::SessionEventToJson(ev2);
    Check(back2.find("ignorable") == nullptr && back2.find("sourceEventSeqs") == nullptr &&
              back2.find("surfaceOp") == nullptr,
          "A7c 三个可选字段都没写时不凭空输出");
  }

  // ---- C：surface 折叠 / replace 遮蔽（task-75）----
  //
  // fixture 形状（seq 连续；只有表面事件，方便核对 nodes 列表）：
  //   0 system/message  append   S
  //   1 user/message    append   A
  //   2 assistant/msg   append   B
  //   3 tool/result     append   C
  //   4 user/message    append   D
  //   5 user/message    replace{2,3}  R（遮蔽 B、C）
  std::printf("\n[C] surface 折叠：replace 遮蔽（task-75）\n");
  auto make_surface_event = [](const char* type, std::int64_t seq, const char* text,
                               const Json* op) -> Json {
    Json envelope(JsonObject{});
    envelope["type"] = Json(std::string(type));
    envelope["seq"] = Json(seq);
    envelope["time"] = Json(1000 + seq);
    if (op != nullptr) envelope["surfaceOp"] = *op;
    Json data(JsonObject{});
    Json message(JsonObject{});
    message["role"] = Json(std::string(type) == "tool/result" ? "tool" : "user");
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    content.push_back(std::move(block));
    message["content"] = Json(std::move(content));
    if (std::string(type) == "tool/result") {
      message["toolCallId"] = Json(std::string("call_c"));
      data["message"] = std::move(message);
    } else if (std::string(type) == "user/message") {
      data = std::move(message);  // user/message 的 data 本体即 message
    } else {
      data["message"] = std::move(message);
    }
    envelope["data"] = std::move(data);
    return envelope;
  };
  const Json append_op(std::string("append"));
  auto replace_op = [](std::int64_t start, std::int64_t end) -> Json {
    JsonObject op;
    op.emplace_back("op", Json(std::string("replace")));
    op.emplace_back("startSeq", Json(start));
    op.emplace_back("endSeq", Json(end));
    return Json(JsonObject(std::move(op)));
  };

  std::vector<Json> folded_case;
  folded_case.push_back(make_surface_event("system/message", 0, "S-系统提示", &append_op));
  folded_case.push_back(make_surface_event("user/message", 1, "A-第一条", &append_op));
  {
    // seq2 assistant 需要带 tool-call 才算逻辑上完整；这里只验证遮蔽，正文够用。
    Json ev = make_surface_event("assistant/message", 2, "B-被压缩的回复", &append_op);
    folded_case.push_back(ev);
  }
  folded_case.push_back(make_surface_event("tool/result", 3, "C-被压缩的工具结果", &append_op));
  folded_case.push_back(make_surface_event("user/message", 4, "D-最后一条", &append_op));
  {
    const Json op = replace_op(2, 3);
    Json ev = make_surface_event("user/message", 5, "R-压缩摘要", &op);
    // 原版要求 replace 的 sourceEventSeqs 覆盖全部被遮蔽节点（surface.ts:361-364）。
    JsonArray sources;
    sources.push_back(Json(static_cast<std::int64_t>(2)));
    sources.push_back(Json(static_cast<std::int64_t>(3)));
    ev["sourceEventSeqs"] = Json(std::move(sources));
    folded_case.push_back(std::move(ev));
  }

  {
    const JsonArray derived = dsh::RebuildHistoryFromEvents(folded_case);
    DumpMessages("含 replace 的日志", derived);
    // S、A、R、D 四条：B/C 被遮蔽，不再进历史。
    Check(derived.size() == 4,
          "C1 [S,A,B,C,D]+replace{2,3} 派生 4 条（实测 " + std::to_string(derived.size()) + " 条）");
    auto join_of = [](const JsonArray& arr) {
      std::string all;
      for (const Json& m : arr) all += m.get_string("content") + "\n";
      return all;
    };
    const std::string joined = join_of(derived);
    const bool has_b = joined.find("B-被压缩的回复") != std::string::npos;
    const bool has_c = joined.find("C-被压缩的工具结果") != std::string::npos;
    const bool has_r = joined.find("R-压缩摘要") != std::string::npos;
    const bool has_a = joined.find("A-第一条") != std::string::npos;
    const bool has_d = joined.find("D-最后一条") != std::string::npos;
    Check(!has_b, "C1a 被遮蔽的 B 不在派生历史里（遮蔽生效）");
    Check(!has_c, "C1b 被遮蔽的 C 不在派生历史里（遮蔽生效）");
    Check(has_r && has_a && has_d, "C1c 替换节点 R 与未被遮蔽的 A/D 都在");
  }
  {
    dsh::SurfaceFoldResult surface;
    const dsh::Status st = dsh::FoldSurface(folded_case, &surface);
    Check(st.ok(), "C2 FoldSurface 成功（兼容模式）");
    std::string nodes;
    for (const std::int64_t seq : surface.nodes) {
      if (!nodes.empty()) nodes += ",";
      nodes += std::to_string(seq);
    }
    std::printf("    nodes = [%s]\n", nodes.c_str());
    Check(nodes == "0,1,5,4", "C2a nodes 序列 = 0,1,5,4（B=2/C=3 已从表面移除；实测 [" + nodes + "]）");
    Check(surface.replacements.size() == 1, "C2b 记录 1 次 replace（实测 " +
                                                std::to_string(surface.replacements.size()) + "）");
    const bool shadowed_ok = surface.replacements.size() == 1 &&
                             surface.replacements[0].shadowed_seqs.size() == 2 &&
                             surface.replacements[0].shadowed_seqs[0] == 2 &&
                             surface.replacements[0].shadowed_seqs[1] == 3;
    Check(shadowed_ok, "C2c shadowedSeqs = [2,3]");
    Check(surface.degraded.empty(), "C2d 合规 replace 不产生 degraded 记录（实测 " +
                                        std::to_string(surface.degraded.size()) + "）");
  }
  {
    // C3：已被遮蔽的节点不能再作为 replace 目标（原版 replacementRange 找不到就抛）。
    std::vector<Json> twice = folded_case;
    {
      const Json op = replace_op(2, 3);  // 2/3 已不在表面
      Json ev = make_surface_event("user/message", 6, "R2-再压一次", &op);
      JsonArray sources;
      sources.push_back(Json(static_cast<std::int64_t>(2)));
      sources.push_back(Json(static_cast<std::int64_t>(3)));
      ev["sourceEventSeqs"] = Json(std::move(sources));
      twice.push_back(std::move(ev));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult strict_result;
    const dsh::Status st = dsh::FoldSurface(twice, strict, &strict_result);
    Check(!st.ok(), "C3 严格模式：对已遮蔽区间再 replace -> 报错");
    std::printf("    错误文本: %s\n", st.message().c_str());
    Check(st.message().find("start seq 2 not found in surface") != std::string::npos,
          "C3a 错误文本照抄原版（surface replace: start seq 2 not found in surface）");
    dsh::SurfaceFoldResult compat_result;
    const dsh::Status cst = dsh::FoldSurface(twice, &compat_result);
    Check(cst.ok(), "C3b 兼容模式：同一条非法 replace 不炸，折叠继续");
    Check(!compat_result.degraded.empty(), "C3c 兼容模式记进 degraded（实测 " +
                                               std::to_string(compat_result.degraded.size()) +
                                               " 条）");
    Check(compat_result.nodes.size() == 5,
          "C3d 兼容模式把该节点按 append 收下（nodes 5 条；实测 " +
              std::to_string(compat_result.nodes.size()) + "）");
  }
  {
    // C4：区间在表面上"对不齐"—— startSeq 在表面上、endSeq 是日志里存在但
    //     **不在表面上**的 seq。原版 replacementRange 先查 startSeq、再查 endSeq，
    //     所以错误文本是 "end seq 6 not found in surface"（surface.ts:422-425）。
    std::vector<Json> bad = folded_case;
    {
      // seq 6：非表面事件（turn/start），进日志但不进 surface。
      Json non_surface(JsonObject{});
      non_surface["type"] = Json(std::string("turn/start"));
      non_surface["seq"] = Json(static_cast<std::int64_t>(6));
      non_surface["time"] = Json(static_cast<std::int64_t>(1006));
      non_surface["data"] = Json(JsonObject{{"turn", Json(static_cast<std::int64_t>(1))}});
      bad.push_back(std::move(non_surface));
      const Json op = replace_op(1, 6);
      bad.push_back(make_surface_event("user/message", 7, "R-非法区间", &op));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(bad, strict, &r);
    Check(!st.ok() && st.message().find("end seq 6 not found in surface") != std::string::npos,
          "C4 严格模式：endSeq 不在表面上 -> \"end seq 6 not found in surface\"（实测: " +
              st.message() + "）");
  }
  {
    // C5：endSeq < startSeq（在表面上的下标次序反了）。
    std::vector<Json> bad = folded_case;
    {
      const Json op = replace_op(4, 1);  // 4 在 1 之后
      bad.push_back(make_surface_event("user/message", 6, "R-反向区间", &op));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(bad, strict, &r);
    Check(!st.ok() && st.message().find("is after end seq") != std::string::npos,
          "C5 严格模式：endSeq<startSeq -> \"is after end seq\"（实测: " + st.message() + "）");
  }
  {
    // C6：startSeq 不小于自身 seq（原版要求两者都引用更早事件）。
    std::vector<Json> bad;
    bad.push_back(make_surface_event("user/message", 0, "只有一条", &append_op));
    {
      // seq=1 的 replace 却引用 2（自身之后）——原版 surface.ts:403-408 抛错。
      const Json op = replace_op(2, 2);
      bad.push_back(make_surface_event("user/message", 1, "R-引用未来", &op));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(bad, strict, &r);
    Check(!st.ok() && st.message().find("must reference earlier events") != std::string::npos,
          "C6 严格模式：区间引用自己/未来 -> \"must reference earlier events\"（实测: " +
              st.message() + "）");
  }
  {
    // C7：兼容模式下降级——非法 replace 变成 append，节点不丢。
    std::vector<Json> compat;
    compat.push_back(make_surface_event("user/message", 0, "A", &append_op));
    {
      const Json op = replace_op(7, 8);  // 都不在表面
      compat.push_back(make_surface_event("user/message", 1, "R-非法", &op));
    }
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(compat, &r);
    Check(st.ok(), "C7 兼容模式：非法 replace 不炸");
    Check(r.nodes.size() == 2, "C7a 兼容模式 nodes 保留 2 条（节点不丢；实测 " +
                                   std::to_string(r.nodes.size()) + "）");
    Check(r.degraded.size() == 1 && !r.degraded[0].shadow_applied,
          "C7b degraded 记 1 条且 shadow_applied=false");
    const JsonArray derived = dsh::RebuildHistoryFromEvents(compat);
    Check(derived.size() == 2, "C7c 派生历史 2 条（降级为 append）");
  }
  {
    // C8：sourceEventSeqs 漏掉被遮蔽节点 -> 原版抛错（surface.ts:361-364）。
    // 注意**不能**复用 folded_case：那里 2/3 已经被第一次 replace 从表面移除，
    // 再拿它们当区间会先撞 "not found in surface"，测不到引用校验。
    std::vector<Json> bad;
    bad.push_back(make_surface_event("system/message", 0, "S-系统提示", &append_op));
    bad.push_back(make_surface_event("user/message", 1, "A-第一条", &append_op));
    bad.push_back(make_surface_event("assistant/message", 2, "B-被压缩的回复", &append_op));
    bad.push_back(make_surface_event("tool/result", 3, "C-被压缩的工具结果", &append_op));
    bad.push_back(make_surface_event("user/message", 4, "D-最后一条", &append_op));
    {
      const Json op = replace_op(2, 3);
      Json ev = make_surface_event("user/message", 5, "R-引用不全", &op);
      JsonArray sources;
      sources.push_back(Json(static_cast<std::int64_t>(2)));  // 漏了 3
      ev["sourceEventSeqs"] = Json(std::move(sources));
      bad.push_back(std::move(ev));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(bad, strict, &r);
    Check(!st.ok() &&
              st.message().find("sourceEventSeqs must include every shadowed surface node") !=
                  std::string::npos,
          "C8 严格模式：引用清单漏项 -> 抛错（实测: " + st.message() + "）");
    // 兼容模式：遮蔽照做（区间已确定），只记一条 shadow_applied=true 的告警。
    dsh::SurfaceFoldResult cr;
    const dsh::Status cst = dsh::FoldSurface(bad, &cr);
    Check(cst.ok(), "C8a 兼容模式：引用漏项不阻止遮蔽");
    Check(cr.nodes.size() == 4, "C8b 兼容模式 nodes 仍为 4 条（实测 " +
                                    std::to_string(cr.nodes.size()) + "）");
    bool warned = false;
    for (const auto& d : cr.degraded) warned = warned || d.shadow_applied;
    Check(warned, "C8c 兼容模式记一条 shadow_applied=true 的告警（遮蔽生效、引用清单不全）");
  }
  {
    // C9：旧格式（完全没有 surfaceOp）仍是 append —— task-57 的底线，不回退。
    std::vector<Json> legacy_only = folded_case;
    for (Json& env : legacy_only) env.object().erase(
        std::remove_if(env.object().begin(), env.object().end(),
                       [](const std::pair<std::string, Json>& kv) {
                         return kv.first == "surfaceOp" || kv.first == "sourceEventSeqs";
                       }),
        env.object().end());
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(legacy_only, &r);
    Check(st.ok(), "C9 旧格式（无 surfaceOp）折叠成功");
    Check(r.nodes.size() == 6, "C9a 旧格式 6 条表面事件全部按 append（实测 " +
                                   std::to_string(r.nodes.size()) + "）");
    const JsonArray derived = dsh::RebuildHistoryFromEvents(legacy_only);
    Check(derived.size() == 6, "C9b 旧格式派生 6 条（原本是 replace 的那条也按 append；实测 " +
                                   std::to_string(derived.size()) + " 条）");
  }

  {
    // C10：系统头保护（surface.ts:485-504）—— 节点 0 是 system/message 时，
    // 只允许被「恰好覆盖该节点的 system/message」重写。用 user/message 覆盖它 -> 抛错。
    std::vector<Json> bad;
    bad.push_back(make_surface_event("system/message", 0, "S-系统提示", &append_op));
    bad.push_back(make_surface_event("user/message", 1, "A-第一条", &append_op));
    {
      const Json op = replace_op(0, 1);
      Json ev = make_surface_event("user/message", 2, "R-想吞掉系统提示", &op);
      JsonArray sources;
      sources.push_back(Json(static_cast<std::int64_t>(0)));
      sources.push_back(Json(static_cast<std::int64_t>(1)));
      ev["sourceEventSeqs"] = Json(std::move(sources));
      bad.push_back(std::move(ev));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(bad, strict, &r);
    Check(!st.ok() && st.message().find("node 0 holds the system prompt") != std::string::npos,
          "C10 严格模式：user/message 覆盖系统提示节点 -> 抛错（实测: " + st.message() + "）");
    dsh::SurfaceFoldResult cr;
    const dsh::Status cst = dsh::FoldSurface(bad, &cr);
    Check(cst.ok(), "C10a 兼容模式：系统头被违规替换时不炸");
    bool kept_head = cr.nodes.size() == 3 && cr.nodes[0] == 0;
    Check(kept_head, "C10b 兼容模式：系统提示节点 0 仍在表面上（不被吞掉）");
  }
  {
    // C11：tool/result 的替换只能改写**恰好一个**当前节点（surface.ts:461-463）。
    // 用一条 tool/result 覆盖两个表面节点 -> 抛错。
    std::vector<Json> bad;
    bad.push_back(make_surface_event("user/message", 0, "A", &append_op));
    bad.push_back(make_surface_event("tool/result", 1, "T-工具结果", &append_op));
    bad.push_back(make_surface_event("user/message", 2, "B", &append_op));
    {
      const Json op = replace_op(1, 2);
      Json ev = make_surface_event("tool/result", 3, "T2-违反单节点", &op);
      JsonArray sources;
      sources.push_back(Json(static_cast<std::int64_t>(1)));
      sources.push_back(Json(static_cast<std::int64_t>(2)));
      ev["sourceEventSeqs"] = Json(std::move(sources));
      bad.push_back(std::move(ev));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(bad, strict, &r);
    Check(!st.ok() &&
              st.message().find("tool/result surface replacement must rewrite exactly one current node") !=
                  std::string::npos,
          "C11 严格模式：tool/result 覆盖两个节点 -> 抛错（实测: " + st.message() + "）");
  }
  {
    // C11b（读源码得到的**非直觉事实**，写进报告）：原版 assertToolResultRewrite
    // 在 event.type !== 'tool/result' 时**直接 return**（surface.ts:460），
    // 所以「用 user/message 覆盖一个 tool/result 节点」在原版是**允许的**——
    // 只有系统头（节点 0）被特殊保护。这里按源码行为断言，不按直觉。
    std::vector<Json> allow;
    allow.push_back(make_surface_event("user/message", 0, "A", &append_op));
    allow.push_back(make_surface_event("tool/result", 1, "T-工具结果", &append_op));
    {
      const Json op = replace_op(1, 1);
      Json ev = make_surface_event("user/message", 2, "R-用文本覆盖工具结果", &op);
      JsonArray sources;
      sources.push_back(Json(static_cast<std::int64_t>(1)));
      ev["sourceEventSeqs"] = Json(std::move(sources));
      allow.push_back(std::move(ev));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(allow, strict, &r);
    Check(st.ok() && r.nodes.size() == 2 && r.nodes[1] == 2,
          "C11b 严格模式：user/message 覆盖 tool/result **允许**（原版 :460 对非 tool/result "
          "提前 return；实测 ok=" + std::string(st.ok() ? "1" : "0") + " nodes=" +
              std::to_string(r.nodes.size()) + "）");
  }

  {
    // C12：**原版比的是 nodes 里的下标，不是 seq 数值**。
    // 任务书写的是「endSeq >= startSeq」，实测原版不是这样：
    //   replacementRange 先 indexOf(startSeq)/indexOf(endSeq)，再判
    //   startIdx > endIdx（surface.ts:418-428），错误文本是 "is after end seq"。
    // 这在本用例里可观测：folded_case 的 nodes = [0,1,5,4]，5 排在 4 前面，
    // 所以 replace{startSeq:5, endSeq:4}（数值上 5 > 4）**是合法的**。
    std::vector<Json> ok_case = folded_case;
    {
      const Json op = replace_op(5, 4);
      Json ev = make_surface_event("user/message", 6, "R-数值倒序但下标正序", &op);
      JsonArray sources;
      sources.push_back(Json(static_cast<std::int64_t>(5)));
      sources.push_back(Json(static_cast<std::int64_t>(4)));
      ev["sourceEventSeqs"] = Json(std::move(sources));
      ok_case.push_back(std::move(ev));
    }
    dsh::SurfaceFoldOptions strict;
    strict.allow_missing_surface_op = false;
    strict.degrade_invalid_replace = false;
    dsh::SurfaceFoldResult r;
    const dsh::Status st = dsh::FoldSurface(ok_case, strict, &r);
    std::string nodes;
    for (const std::int64_t seq : r.nodes) {
      if (!nodes.empty()) nodes += ",";
      nodes += std::to_string(seq);
    }
    Check(st.ok() && nodes == "0,1,6",
          "C12 严格模式：replace{5,4}（数值倒序、下标正序）合法 -> nodes=[0,1,6]（实测 ok=" +
              std::string(st.ok() ? "1" : "0") + " nodes=[" + nodes + "]）");
  }

  // ---- B：真实旧日志落到磁盘，走 Engine 的读路径 ----
  std::printf("\n[B] 端到端：磁盘上的旧日志 -> Engine -> session/messages / session/prompt\n");
  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  const std::string home = "/data/local/tmp/surface_compat_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  const std::string legacy_sid = "session-legacy-surfaceop";
  {
    dsh::SessionStore store(home, home);
    for (const Json& env : legacy) {
      const dsh::Status st = store.Append(legacy_sid, env);
      if (!st.ok()) {
        std::printf("  写日志失败: %s\n", st.message().c_str());
        return 1;
      }
    }
    std::vector<Json> readback;
    const dsh::Status st = store.ReadAll(legacy_sid, &readback);
    Check(st.ok() && readback.size() == legacy.size(),
          "B0 旧格式日志落盘再读回条数一致（实测 " + std::to_string(readback.size()) + "/" +
              std::to_string(legacy.size()) + "）");
    bool no_surfaceop = true;
    for (const Json& env : readback) {
      if (env.find("surfaceOp") != nullptr) no_surfaceop = false;
    }
    Check(no_surfaceop, "B0b 磁盘上这份日志确实一条 surfaceOp 都没有（旧格式模拟）");
  }

  // ---- D 的 fixture：Engine 启动前就把「含 replace 的日志」写到磁盘 ----
  //
  // 形状与 compaction 落盘同构（dsh-compaction-basic/src/region.ts:506-509）：
  //   append:  system / user(OLD) / assistant(OLD) / user(KEEP) / assistant(KEEP)
  //   replace: user("摘要") surfaceOp={op:replace,startSeq:1,endSeq:2}
  //            sourceEventSeqs=[1,2]（原版要求覆盖全部被遮蔽节点）
  const std::string compacted_sid = "session-surface-replace-e2e";
  {
    auto append_event = [&](Json envelope) {
      const dsh::Status st = dsh::SessionStore(home, home).Append(compacted_sid, envelope);
      if (!st.ok()) std::printf("  D fixture 写日志失败: %s\n", st.message().c_str());
    };
    auto surface_event = [](std::int64_t seq, const char* type, const char* role,
                            const char* text, const Json* op,
                            const Json* sources) -> Json {
      Json envelope(JsonObject{});
      envelope["type"] = Json(std::string(type));
      envelope["seq"] = Json(seq);
      envelope["time"] = Json(static_cast<std::int64_t>(2000) + seq);
      if (op != nullptr) envelope["surfaceOp"] = *op;
      if (sources != nullptr) envelope["sourceEventSeqs"] = *sources;
      Json message(JsonObject{});
      message["role"] = Json(std::string(role));
      JsonArray content;
      Json block(JsonObject{});
      block["type"] = Json(std::string("text"));
      block["text"] = Json(std::string(text));
      content.push_back(std::move(block));
      message["content"] = Json(std::move(content));
      Json data(JsonObject{});
      if (std::string(type) == "user/message") {
        data = std::move(message);
        data["source"] = Json(JsonObject{{"kind", Json(std::string("user"))}});
      } else {
        data["message"] = std::move(message);
      }
      envelope["data"] = std::move(data);
      return envelope;
    };
    const Json append_mark(std::string("append"));
    append_event(surface_event(0, "system/message", "system", "D-系统提示", &append_mark, nullptr));
    append_event(surface_event(1, "user/message", "user", "OLD-被压缩的用户提问", &append_mark, nullptr));
    append_event(surface_event(2, "assistant/message", "assistant", "OLD-被压缩的回复", &append_mark, nullptr));
    append_event(surface_event(3, "user/message", "user", "KEEP-保留的提问", &append_mark, nullptr));
    append_event(surface_event(4, "assistant/message", "assistant", "KEEP-保留的回复", &append_mark, nullptr));
    {
      JsonObject op_obj;
      op_obj.emplace_back("op", Json(std::string("replace")));
      op_obj.emplace_back("startSeq", Json(static_cast<std::int64_t>(1)));
      op_obj.emplace_back("endSeq", Json(static_cast<std::int64_t>(2)));
      const Json op(JsonObject(std::move(op_obj)));
      JsonArray source_list;
      source_list.push_back(Json(static_cast<std::int64_t>(1)));
      source_list.push_back(Json(static_cast<std::int64_t>(2)));
      const Json sources(JsonArray(std::move(source_list)));
      append_event(surface_event(5, "user/message", "user", "SUMMARY-压缩摘要", &op, &sources));
    }
    std::vector<Json> written;
    (void)dsh::SessionStore(home, home).ReadAll(compacted_sid, &written);
    std::printf("\n[D fixture] 落盘 %zu 条事件（%s）\n", written.size(), compacted_sid.c_str());
  }

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-surface-compat";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  dsh::Engine engine(cfg);
  const dsh::Status started = engine.Start();
  if (!started.ok()) {
    std::printf("  engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-surface-compat", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "B1 凭据交换拿到 cookie");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const dsh::Status st = engine.HandleHttp(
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

  {
    const Json v = value_of(rpc("session/messages", "{\"request\":{\"sessionId\":\"" +
                                                         legacy_sid + "\"}}"));
    const Json* records = v.find("records");
    const std::size_t n = (records != nullptr && records->is_array()) ? records->array().size() : 0;
    Check(n == legacy.size(),
          "B1b session/messages 读回 " + std::to_string(n) + " 条 records（应 " +
              std::to_string(legacy.size()) + " 条）");
  }

  // B2：发一条新消息，看模型请求里有没有旧历史。
  {
    Json args(JsonObject{});
    Json request(JsonObject{});
    request["sessionId"] = Json(legacy_sid);
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("这是一条新消息"));
    content.push_back(std::move(block));
    request["content"] = Json(std::move(content));
    args["request"] = std::move(request);
    const int before = gateway.requests();
    (void)rpc("session/prompt", args.dump());
    for (int i = 0; i < 3000 && gateway.requests() <= before; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    Check(gateway.requests() > before, "B2 模型收到了请求");
    const std::string body = gateway.body_at(static_cast<std::size_t>(before));
    const bool has_old_user = body.find("帮我读一下 README") != std::string::npos;
    const bool has_old_assistant = body.find("我看一下。") != std::string::npos;
    const bool has_old_tool = body.find("README 旧内核结果") != std::string::npos;
    const bool has_old_system = body.find("你是旧内核写的系统提示") != std::string::npos;
    Check(has_old_user, "B2a 升序请求里带上了旧日志的 user 消息（历史没丢）");
    Check(has_old_assistant, "B2b 带上了旧日志的 assistant 消息");
    Check(has_old_tool, "B2c 带上了旧日志的 tool 结果");
    Check(has_old_system, "B2d 带上了旧日志的 system 消息");
    // 请求体里 messages 条数：旧 4 条 + 本轮新 user（system 可能再补一条）。
    Json parsed;
    if (dsh::Json::Parse(body, &parsed).ok()) {
      const Json* msgs = parsed.find("messages");
      const std::size_t n = (msgs != nullptr && msgs->is_array()) ? msgs->array().size() : 0;
      std::printf("  请求 messages %zu 条:\n", n);
      if (msgs != nullptr && msgs->is_array()) {
        for (const Json& m : msgs->array()) {
          std::printf("    %s: %s\n", m.get_string("role").c_str(),
                      m.get_string("content").substr(0, 60).c_str());
        }
      }
      Check(n >= 5, "B2d 请求里 messages >= 5 条（旧 4 条 + 本轮 1 条；实测 " +
                        std::to_string(n) + " 条）");
    }
  }

  // ---- D：端到端「压缩真的让上下文变小」——磁盘日志含 replace ----
  //
  // 这是 task-75 的验收核心：不只是纯函数折叠对，而是**发出去的请求体**里
  // 被遮蔽的旧文本真的不见了。这正是「压缩等于没做」的判定点。
  //
  // fixture 在 Engine 启动**之前**就写到磁盘（与 B 的旧日志同批写入）：
  //   0 system/message    "D-系统提示"
  //   1 user/message      "OLD-被压缩的用户提问"
  //   2 assistant/message "OLD-被压缩的回复"
  //   3 user/message      "KEEP-保留的提问"
  //   4 assistant/message "KEEP-保留的回复"
  //   5 user/message      "SUMMARY-压缩摘要"  surfaceOp={replace,1,2}
  // 与 compaction 的落盘形状同构（dsh-compaction-basic/src/region.ts:506-509）。
  std::printf("\n[D] 端到端：磁盘日志含 replace -> 模型请求体\n");
  {
    // D0：纯函数层先对一次（磁盘日志读回来的原样形状）。
    std::vector<Json> events;
    {
      dsh::SessionStore store(home, home);
      (void)store.ReadAll(compacted_sid, &events);
    }
    Check(events.size() == 6, "D0 磁盘读回 6 条事件（实测 " + std::to_string(events.size()) + "）");
    const JsonArray derived = dsh::RebuildHistoryFromEvents(events);
    std::string joined;
    for (const Json& m : derived) joined += m.get_string("content") + "\n";
    Check(derived.size() == 4, "D0a 派生 4 条（S/KEEP问答/SUMMARY；实测 " +
                                   std::to_string(derived.size()) + "）");
    Check(joined.find("OLD-被压缩") == std::string::npos,
          "D0b 磁盘日志里的 replace 已在派生层遮蔽 OLD 两条");
    Check(joined.find("SUMMARY-压缩摘要") != std::string::npos &&
              joined.find("KEEP-保留的提问") != std::string::npos,
          "D0c 摘要与未被遮蔽的 KEEP 问答都在");
    // 客户端 transcript 不受影响：session/messages 仍应返回全部 6 条 records。
    const Json v = value_of(rpc("session/messages", "{\"request\":{\"sessionId\":\"" +
                                                         compacted_sid + "\"}}"));
    const Json* records = v.find("records");
    const std::size_t n = (records != nullptr && records->is_array()) ? records->array().size() : 0;
    Check(n == 6, "D0d session/messages 仍返回全部 6 条 records（遮蔽只影响模型可见面；实测 " +
                      std::to_string(n) + "）");
  }
  {
    // D1-D3：真的发一轮，看请求体。
    Json args(JsonObject{});
    Json request(JsonObject{});
    request["sessionId"] = Json(compacted_sid);
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("D-本轮新问题"));
    content.push_back(std::move(block));
    request["content"] = Json(std::move(content));
    args["request"] = std::move(request);
    const int before = gateway.requests();
    (void)rpc("session/prompt", args.dump());
    for (int i = 0; i < 3000 && gateway.requests() <= before; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    Check(gateway.requests() > before, "D1 模型收到了请求");
    const std::string body = gateway.body_at(static_cast<std::size_t>(before));
    Check(body.find("OLD-被压缩的用户提问") == std::string::npos,
          "D2a 请求体里**没有**被 replace 遮蔽的用户提问（压缩真的省了上下文）");
    Check(body.find("OLD-被压缩的回复") == std::string::npos,
          "D2b 请求体里**没有**被 replace 遮蔽的助手回复");
    Check(body.find("SUMMARY-压缩摘要") != std::string::npos, "D2c 请求体里有压缩摘要");
    Check(body.find("KEEP-保留的提问") != std::string::npos, "D2d 请求体里有未被遮蔽的 KEEP 提问");
    Check(body.find("D-本轮新问题") != std::string::npos, "D2e 请求体里有本轮新问题");
    Json parsed;
    if (dsh::Json::Parse(body, &parsed).ok()) {
      const Json* msgs = parsed.find("messages");
      const std::size_t n = (msgs != nullptr && msgs->is_array()) ? msgs->array().size() : 0;
      std::printf("  请求 messages %zu 条:\n", n);
      if (msgs != nullptr && msgs->is_array()) {
        for (const Json& m : msgs->array()) {
          std::printf("    %s: %s\n", m.get_string("role").c_str(),
                      m.get_string("content").substr(0, 60).c_str());
        }
      }
      // S + KEEP 提问 + KEEP 回复 + SUMMARY + 本轮新问题 = 5。
      // task-77 接上 runtime-context 注入后，每个 step 的请求前会多一条
      // user/message（source.kind == "runtime-context"，位置在 system 之后、
      // 本轮 user 之前）—— 所以上界从 6 抬到 7，并如实打印多出来的那条属于哪个来源。
      // 注意：请求体是**wire 形状**（engine.cc 的 lreq.messages 只带
      // role/content/tool_calls，不转发 source），所以不能按 source.kind 判
      // runtime-context —— 按正文特征识别（它的正文以 <system-reminder> 开头，
      // 见 runtime_context.cc 的 ProjectMessage）。
      std::size_t runtime_context_count = 0;
      if (msgs != nullptr && msgs->is_array()) {
        for (const Json& m : msgs->array()) {
          if (m.get_string("role") != "user") continue;
          if (m.get_string("content").rfind("<system-reminder>", 0) == 0) {
            ++runtime_context_count;
          }
        }
      }
      std::printf("  其中 runtime-context 注入 %zu 条（task-77）\n", runtime_context_count);
      Check(n >= 5 && n <= 7, "D3 请求 messages 5~7 条（遮蔽后 4 条历史 + 本轮 + 至多 1 条运行时上下文；实测 " +
                                  std::to_string(n) + " 条）");
    }
  }

  engine.Stop();
  gateway.Stop();

  std::printf("\n== 失败数 %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}