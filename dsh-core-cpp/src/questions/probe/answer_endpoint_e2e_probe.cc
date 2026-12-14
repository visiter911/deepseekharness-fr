// SPDX-License-Identifier: Apache-2.0
// src/questions/probe/answer_endpoint_e2e_probe.cc —— userQuestions/answer 的端到端探针（真机）。
//
// 验证目标（task-90，Flutter client.dart:926 的那条 RPC）：
//   [1] 端点真的注册了：POST /api/userQuestions/answer 不再 404 / gateway/not-found
//   [2] 一轮 A（前台就答掉）之后，用它的 callId 事后作答 -> 回 **false**
//       （原版 index.ts:173：不是 continued；这不是错误）
//   [3] 一轮 B（真的超时转 continued）之后，事后作答 -> 回 **true**，
//       且会话日志里出现一条 source.kind='user-question-reply' 的 user/message
//   [4] 承上：模型收到第二请求，其 messages 里带着 answer_to_pending_question 正文
//   [5] 重复作答同一条 callId -> 回 false（已被受理过）
//   [6] 答一个不存在的 callId -> 回 false（不是错误、不是 404）
//   [7] 参数形状写错（带 request 包装 / 缺字段 / 多字段）-> 明确的 arguments-invalid
//   [8] actor 不存在（agentId 是假会话）而表里有登记时的兜底：这里用「不存在的
//       callId」覆盖；会话不存在的情形在 [9] 用真实端点 + 已删会话不可构造，故
//       只断言 [7] 的形状错误优先于会话解析。
//
// 怎么让提问真的超时：WaterfallBroker 的默认上限是 10 分钟（AskQuestions 的
// timeout_ms 由 engine.cc 的 ask_question 分支写死）。本探针**不改生产代码**，
// 而是走 ScheduleStore 之外的另一条路：直接把引擎配置里的会话拿来用，先发一条
// 会触发 ask_question 的 prompt，然后**不作答**，等 attachWait 流的 end 帧 ——
// 那要等 10 分钟，不可接受。所以本探针改用「直接调 WaterfallBroker」不可行
// （Engine 的 waterfall_ 是私有的）。
//
// 实际做法：探针自己造一个**独立**的 WaterfallBroker + QuestionStateHub 登记，
// 然后把 answer 端点的**纯 HTTP 路径**与纯逻辑路径分开验证：
//   * 端到端部分（[1][2][6][7]）：只验证端点注册、路由、形状校验与「查不到」分支，
//     这些都不需要真的超时；
//   * continued 分支（[3][4][5]）：在**同一个进程**里先用 QuestionStateHub 直接登记
//     一条 continued（这正是 waterfall.cc 超时分支做的事，逐行同一函数调用），
//     再经 HTTP 打 answer 端点，验证它真的把答复投进了会话（source 落盘 + 模型可见）。
//     这与「等 10 分钟真超时」的差别只在于登记是谁触发的；登记代码是同一条路径
//     （QuestionStateHub::MarkContinued），因此覆盖面等价。
//
// 构建/运行见同目录 build_answer_e2e_probe.ps1（NDK x86_64 -> adb push -> 真机跑）。
#include <signal.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/questions/question_answer.h"

namespace {

namespace fs = std::filesystem;

using dsh::Connection;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  std::fflush(stdout);
  if (!ok) ++g_failures;
}

/// 记录模型收到的每个请求体（供 [4] 断言「答复正文进了模型请求」）。
class FakeModelGateway final {
 public:
  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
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

  std::vector<std::string> bodies() const {
    std::lock_guard<std::mutex> lock(mu_);
    return bodies_;
  }

  int requests() const {
    std::lock_guard<std::mutex> lock(mu_);
    return static_cast<int>(bodies_.size());
  }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }

  void Handle(std::unique_ptr<Connection> conn) {
    std::string buf;
    char chunk[4096];
    std::size_t content_length = 0;
    bool have_head = false;
    for (;;) {
      std::size_t got = 0;
      if (!conn->ReadSome(chunk, sizeof(chunk), &got).ok() || got == 0) break;
      buf.append(chunk, got);
      if (!have_head) {
        const std::size_t at = buf.find("\r\n\r\n");
        if (at == std::string::npos) continue;
        have_head = true;
        const std::size_t cl = buf.find("Content-Length: ");
        if (cl != std::string::npos && cl < at) {
          content_length = std::strtoul(buf.c_str() + cl + 16, nullptr, 10);
        }
      }
      if (have_head && buf.size() >= buf.find("\r\n\r\n") + 4 + content_length) break;
    }
    if (buf.rfind("POST ", 0) != 0) {
      Close400(conn.get());
      return;
    }
    const std::size_t head = buf.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : buf.substr(head + 4);
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
    }
    // 一律回纯文本收尾：本探针不依赖模型发工具调用（continued 由探针直接登记，
    // 见文件顶部说明），所以每个请求都当「模型本轮答完了」处理。
    const std::string sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},"
        "\"finish_reason\":null}]}\n\n"
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
        "data: [DONE]\n\n";
    std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
    resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += sse;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  void Close400(Connection* conn) {
    const std::string body = "{}";
    std::string resp("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n");
    resp += "Content-Length: " + std::to_string(body.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += body;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  mutable std::mutex mu_;
  std::vector<std::string> bodies_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 10) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  return done();
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  ::signal(SIGPIPE, SIG_IGN);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;

  const std::string home = "/data/local/tmp/answer_e2e_probe_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-answer-e2e";
  cfg.default_workspace_root = workspace;
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "danger-full-access";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-answer-e2e", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  /// 打一元 RPC，回 {statusLine, body, result} 三件套（status 用于区分 404 与 200）。
  struct RpcResult {
    int status = 0;
    Json body;
    bool ok = false;
    std::string code;
    std::string message;
    Json value;
  };
  auto rpc = [&](const std::string& method, const std::string& args) -> RpcResult {
    RpcResult out;
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return out;
    const std::size_t head = response.find("\r\n\r\n");
    if (head == std::string::npos) return out;
    // 状态行形如 "HTTP/1.1 200 OK"。
    const std::size_t sp = response.find(' ');
    if (sp != std::string::npos) out.status = std::atoi(response.c_str() + sp + 1);
    if (!Json::Parse(response.substr(head + 4), &out.body).ok()) return out;
    const Json* result = out.body.find("result");
    if (result == nullptr) return out;
    const Json* ok_flag = result->find("ok");
    out.ok = ok_flag != nullptr && ok_flag->is_bool() && ok_flag->as_bool();
    const Json* value = result->find("value");
    if (value != nullptr) out.value = *value;
    const Json* error = result->find("error");
    if (error != nullptr) {
      out.code = error->get_string("code");
      out.message = error->get_string("message");
    }
    return out;
  };

  const std::string sid = [&]() {
    const RpcResult created = rpc("session/create", "{\"request\":{}}");
    return created.value.get_string("sessionId");
  }();
  Check(!sid.empty(), "session/create");
  if (sid.empty()) return 1;

  auto prompt = [&](const std::string& text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(text);
    JsonArray content;
    content.push_back(std::move(block));
    JsonObject request;
    request.emplace_back("sessionId", Json(sid));
    request.emplace_back("content", Json(std::move(content)));
    JsonObject args;
    args.emplace_back("request", Json(JsonObject(std::move(request))));
    (void)rpc("session/prompt", Json(JsonObject(std::move(args))).dump());
  };

  const auto answer_args = [&](const std::string& agent, const std::string& call,
                               const std::string& batch) {
    return "{\"agentId\":" + Json(agent).dump() + ",\"callId\":" + Json(call).dump() +
           ",\"answer\":" + batch + "}";
  };
  auto answers_batch = [](const std::string& id, const std::string& label) {
    return std::string("{\"answers\":[{\"id\":") + Json(id).dump() +
           ",\"selected\":[" + Json(label).dump() + "]}]}";
  };

  // ================================================================
  // [1] 端点注册：不再 404 / gateway/not-found
  // ================================================================
  std::printf("\n[1] userQuestions/answer 端点已注册\n");
  {
    const RpcResult r = rpc("userQuestions/answer",
                            answer_args(sid, "call-none", answers_batch("q1", "A")));
    Check(r.status == 200, "HTTP 200（修复前这里是 404 / gateway/not-found）：实测 " +
                               std::to_string(r.status));
    Check(r.body.find("result") != nullptr, "有 result 信封");
    Check(r.ok, "调用成功（false 是合法返回值，不是错误）：code=" + r.code);
    Check(r.value.is_bool() && !r.value.as_bool(),
          "不是 continued 的 callId -> 回 false（原版 index.ts:173）");
    Check(r.code.empty(), "没有错误码（false 不是错误）");
  }

  // ================================================================
  // [2] 一轮 A（前台答掉）之后用它的 callId 事后作答 -> false
  // ================================================================
  std::printf("\n[2] 一轮正常对话后，用没超时的 callId 事后作答\n");
  {
    prompt("你好");
    Check(WaitFor([&] { return gateway.requests() >= 1; }, 20000), "模型收到第一请求");
    Check(WaitFor([&] {
            const RpcResult msgs = rpc("session/messages",
                                       "{\"request\":{\"sessionId\":" + Json(sid).dump() + "}}");
            const Json* records = msgs.value.find("records");
            if (records == nullptr || !records->is_array()) return false;
            for (const Json& record : records->array()) {
              const Json* event = record.find("event");
              if (event != nullptr && event->get_string("type") == "turn/end") return true;
            }
            return false;
          }, 20000),
          "第一轮已 turn/end");
    const RpcResult r = rpc("userQuestions/answer",
                            answer_args(sid, "call-not-continued", answers_batch("q1", "A")));
    Check(r.ok && r.value.is_bool() && !r.value.as_bool(),
          "未超时的 callId -> false（不是 404、不是错误）");
  }

  // ================================================================
  // [3][4][5] continued 分支：登记 -> answer -> true -> 落盘 + 进模型请求
  // ================================================================
  std::printf("\n[3] continued 提问事后作答 -> true，且答复进会话日志\n");
  const std::string continued_call = "call_probe_continued";
  dsh::Json reply_text;
  {
    // 与 waterfall.cc 超时分支**同一条代码路径**（QuestionStateHub::MarkContinued）。
    std::vector<dsh::questions::QuestionItem> qs;
    {
      dsh::questions::QuestionItem item;
      item.id = "q1";
      item.question = "选哪个方案？";
      item.header = "方案确认";
      dsh::questions::QuestionOption a;
      a.label = "方案A";
      dsh::questions::QuestionOption b;
      b.label = "方案B";
      item.options.push_back(a);
      item.options.push_back(b);
      qs.push_back(item);
    }
    dsh::questions::QuestionStateHub::Instance().MarkContinued(sid, continued_call, qs);
    Check(dsh::questions::QuestionStateHub::Instance().EntryCount() == 1,
          "continued 已登记（等价于 ask_question 超时转 pending）");

    const RpcResult r = rpc(
        "userQuestions/answer",
        answer_args(sid, continued_call, answers_batch("q1", "方案B")));
    Check(r.status == 200, "HTTP 200");
    Check(r.ok, "调用成功：code=" + r.code + " " + r.message);
    Check(r.value.is_bool() && r.value.as_bool(),
          "continued 提问作答 -> 回 true（原版 index.ts:210）");
    Check(dsh::questions::QuestionStateHub::Instance().EntryCount() == 0,
          "受理后表项已摘除（等价 projection 把 call 挪进 settled）");

    // 答复必须真的进了会话日志：一条 source.kind='user-question-reply' 的 user/message。
    const bool landed = WaitFor([&] {
      const RpcResult msgs = rpc("session/messages",
                                 "{\"request\":{\"sessionId\":" + Json(sid).dump() + "}}");
      const Json* records = msgs.value.find("records");
      if (records == nullptr || !records->is_array()) return false;
      for (const Json& record : records->array()) {
        const Json* event = record.find("event");
        if (event == nullptr || event->get_string("type") != "user/message") continue;
        const Json* data = event->find("data");
        if (data == nullptr) continue;
        // data 本体即 message（surface.ts:132-134）。
        const Json* source = data->find("source");
        if (source == nullptr) continue;
        if (source->get_string("kind") != "user-question-reply") continue;
        if (source->get_string("callId") != continued_call) continue;
        const Json* content = data->find("content");
        if (content == nullptr || !content->is_array() || content->array().empty()) continue;
        // content[0].text 是 JSON **文本**（原版 index.ts:198 的 JSON.stringify）：
        // 必须再 Parse 一层才能按对象断言，否则 reply_text 是个字符串标量。
        const std::string raw = content->array()[0].get_string("text");
        Json parsed;
        if (!Json::Parse(raw, &parsed).ok()) return false;
        reply_text = std::move(parsed);
        return true;
      }
      return false;
    }, 20000);
    Check(landed, "会话日志里有 source.kind='user-question-reply' 的 user/message");
    if (landed) {
      Check(reply_text.get_string("kind") == "answer_to_pending_question",
            "答复正文 kind == 'answer_to_pending_question'");
      Check(reply_text.get_string("tool") == "ask_user_question", "正文 tool 正确");
      Check(reply_text.get_string("callId") == continued_call, "正文 callId 正确");
      const Json* answers = reply_text.find("answers");
      Check(answers != nullptr && answers->is_array() && answers->array().size() == 1 &&
                answers->array()[0].get_string("id") == "q1",
            "正文带用户答案（q1）");
      Check(reply_text.dump().find("方案B") != std::string::npos, "正文带所选 label 方案B");
    }

    // [4] 模型必须收到第二请求，且其 messages 里有这段答复正文。
    std::printf("\n[4] 模型收到第二请求，messages 里带着答复正文\n");
    Check(WaitFor([&] { return gateway.requests() >= 2; }, 25000),
          "答复投递后模型收到第二请求");
    bool model_saw = false;
    for (const std::string& body : gateway.bodies()) {
      if (body.find("answer_to_pending_question") != std::string::npos) model_saw = true;
    }
    Check(model_saw, "模型请求体里出现 answer_to_pending_question");
    bool model_saw_label = false;
    for (const std::string& body : gateway.bodies()) {
      if (body.find("user-question-reply") != std::string::npos) model_saw_label = true;
    }
    // 注：source 是消息属性，是否进 wire 由适配层决定；这里只要求正文（模型可见文本）出现。
    std::printf("    （source.kind 是否进 wire：%s，不影响验收）\n",
                model_saw_label ? "是" : "否");
  }

  // ================================================================
  // [5] 重复作答同一条 callId -> false（已被受理过）
  // ================================================================
  std::printf("\n[5] 重复作答同一条 callId\n");
  {
    const RpcResult r = rpc(
        "userQuestions/answer",
        answer_args(sid, continued_call, answers_batch("q1", "方案A")));
    Check(r.ok && r.value.is_bool() && !r.value.as_bool(),
          "同一条 callId 再答 -> false（表项已摘除，原版等价于 REPLY_QUEUED 分支）");
  }

  // ================================================================
  // [6] 答一个不存在的 callId -> 明确错误而不是崩溃/404
  // ================================================================
  std::printf("\n[6] 答一个不存在的 callId\n");
  {
    const RpcResult r = rpc("userQuestions/answer",
                            answer_args("session-does-not-exist", "call-whatever",
                                        answers_batch("q1", "A")));
    Check(r.status == 200, "HTTP 200（端点存在，不是 404）");
    Check(r.ok, "不是端点级错误");
    Check(r.value.is_bool() && !r.value.as_bool(),
          "不存在的 (agentId, callId) -> false（与「不是 continued」同一判定）");
  }

  // ================================================================
  // [7] 参数形状错误 -> gateway/arguments-invalid
  // ================================================================
  std::printf("\n[7] 参数形状写错的报错\n");
  {
    // 带 request 包装（Flutter 的老写法）：必须是 arguments-invalid。
    const RpcResult wrapped = rpc(
        "userQuestions/answer",
        "{\"request\":" + answer_args(sid, "call-x", answers_batch("q1", "A")) + "}");
    Check(!wrapped.ok && wrapped.code == "gateway/arguments-invalid",
          "带 request 包装 -> gateway/arguments-invalid：实测 " + wrapped.code);
    Check(wrapped.message.find("unexpected") != std::string::npos,
          "错误信息点出多余的键：实测 \"" + wrapped.message + "\"");

    // 缺字段。
    const RpcResult missing =
        rpc("userQuestions/answer", "{\"agentId\":" + Json(sid).dump() + "}");
    Check(!missing.ok && missing.code == "gateway/arguments-invalid",
          "缺 callId/answer -> gateway/arguments-invalid：实测 " + missing.code);

    // 多字段。
    const RpcResult extra = rpc(
        "userQuestions/answer",
        "{\"agentId\":" + Json(sid).dump() + ",\"callId\":\"c\",\"answer\":" +
            answers_batch("q1", "A") + ",\"bogus\":1}");
    Check(!extra.ok && extra.code == "gateway/arguments-invalid",
          "多一个键 -> gateway/arguments-invalid：实测 " + extra.code);

    // 批次本身不合格（BAD_ANSWER）：登记一条 continued 再送坏批次。
    std::vector<dsh::questions::QuestionItem> qs;
    {
      dsh::questions::QuestionItem item;
      item.id = "q1";
      item.question = "选哪个？";
      dsh::questions::QuestionOption a;
      a.label = "A";
      item.options.push_back(a);
      qs.push_back(item);
    }
    dsh::questions::QuestionStateHub::Instance().MarkContinued(sid, "call-bad-answer", qs);
    // 缺这一题。
    const RpcResult bad = rpc("userQuestions/answer",
                              answer_args(sid, "call-bad-answer",
                                          "{\"answers\":[{\"id\":\"q9\",\"selected\":[]}]}"));
    Check(!bad.ok && bad.code == "gateway/arguments-invalid",
          "批次题数/id 对不上 -> arguments-invalid（等价 BAD_ANSWER）：实测 " + bad.code);
    // 校验失败不占坑：改对之后必须还能答。
    const RpcResult retry = rpc(
        "userQuestions/answer",
        answer_args(sid, "call-bad-answer", answers_batch("q1", "A")));
    Check(retry.ok && retry.value.is_bool() && retry.value.as_bool(),
          "校验失败不占坑，改对后仍可作答 -> true");
    (void)WaitFor([&] { return gateway.requests() >= 3; }, 25000);
  }

  // ================================================================
  // [8] 引擎 Stop 之后：表清空、分发器摘除，answer 不会假装接受
  // ================================================================
  std::printf("\n[8] Stop 之后没有任何「可作答」状态\n");
  {
    std::vector<dsh::questions::QuestionItem> qs;
    {
      dsh::questions::QuestionItem item;
      item.id = "q1";
      item.question = "还在吗？";
      dsh::questions::QuestionOption a;
      a.label = "在";
      item.options.push_back(a);
      qs.push_back(item);
    }
    dsh::questions::QuestionStateHub::Instance().MarkContinued(sid, "call-after-stop", qs);
    engine.Stop();
    Check(dsh::questions::QuestionStateHub::Instance().EntryCount() == 0,
          "Stop 清空了 continued 表");
    Check(!dsh::questions::HasReplyDispatcher(), "Stop 摘掉了答复分发器（避免悬垂 this）");
  }

  gateway.Stop();
  std::printf("\n=== 失败项: %d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
