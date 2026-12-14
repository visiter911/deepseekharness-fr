// tasks/task-107 —— 真机探针：session/list 不再过滤 blank + session/create 复用空白会话。
//
// 复现的两个用户可见问题（A1 审计 P1 第 8 条，task-94 报告第五节遗留）：
//   P1「新建会话 -> 设目标 -> 一条消息都不发 -> 重启」之后目标看不见：goal/change
//      不清 blank（原版同样，list.ts:51），而本内核 session/list 用
//      folder.has_content() 把 blank 会话整行过滤掉了 —— 服务端把客户端该做的
//      显隐规则错放到自己身上。
//   P2 每点一次「新建」就多一个永远不可见的空会话：原版 session/create 接受
//      sessionId?（复用空白会话，agent.ts:332-380 的 claim），本内核以前忽略它。
//
// 原版口径（三件事分开做）：
//   1. 每条事件照写盘（dsh-session-persistence-jsonl/src/storage.ts:549-553 enqueueLive）；
//   2. 列表照返回 blank 行（dsh-api-session-controller/src/list.ts:145-178 的 list()，
//      blank 位在 list.ts:51 = state.blank && event.type !== 'turn/start'）；
//   3. 显隐交给客户端（dsh-client-ui-workspace/src/client/tree.ts:229-248 的
//      sessionVisible：session.blank && session.id !== current -> 隐藏）。
//
// 覆盖：
//   [A] 全新空白会话：session/list 里**出现**且 blank:true（以前这里必然为空）
//   [B] 空白会话设目标后仍在列表里、blank 仍为 true（用户可见目标的真正前提）
//   [C] 发过消息的会话（真走一轮假网关）：列表行 blank:false、字段集不变（回归底线）
//   [D] 归档仍然从列表里消失（不是「什么都不过滤了」）
//   [E] session/create 带 sessionId 复用同一个空白会话（连点新建不多出空会话）
//   [F] session/create 带 sessionId 但会话已开过轮次 -> 不复用，回新 id
//   [G] session/create 带 sessionId 但该 id 不存在 -> 用这个 id 新建（原版
//       createAgent(sessionId) 分支）
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"

namespace {

namespace fs = std::filesystem;

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 在 <home>/sessions/ 下按文件名找某个会话的日志（目录名是消毒后的 cwd，不可反推）。
std::string FindSessionFile(const std::string& home, const std::string& session_id) {
  const fs::path root = fs::path(home) / "sessions";
  std::error_code ec;
  for (fs::directory_iterator it(root, ec), end; !ec && it != end; it.increment(ec)) {
    std::error_code inner;
    if (!it->is_directory(inner)) continue;
    const fs::path candidate = it->path() / (session_id + ".jsonl");
    if (fs::exists(candidate, inner)) return candidate.string();
  }
  return std::string();
}

/// 最小 OpenAI 兼容网关：只回一句正文就收尾（形状照 tools/session_header_probe.cc
/// 的同名夹具）。C 组需要一条**真的发过消息**的会话（turn/start 出现、blank 变假），
/// 这是本次改动的回归底线：非空白会话的行为必须一个字节都不变。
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
  using namespace dsh;
  const std::string home = "/data/local/tmp/task107_blank_list_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;

  auto make_config = [&]() {
    EngineConfig cfg;
    cfg.home_dir = home;
    cfg.cwd = home;
    cfg.bind_host = "127.0.0.1";
    cfg.launch_token = "probe-token-task107";
    cfg.default_workspace_root = home + "/workspace";
    cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
    cfg.llm_api_key = "probe-key";
    cfg.llm_model = "probe-model";
    cfg.llm_provider = "probe";
    return cfg;
  };

  auto rpc = [](Engine* engine, const std::string& cookie, const std::string& method,
                const std::string& args) -> Json {
    std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
    body += method;
    body += "\",\"payload\":{\"args\":";
    body += args;
    body += "}}";
    std::string response;
    const Status st = engine->HandleHttp("POST", "/api/" + method, cookie, body, &response);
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
  auto row_of = [](const Json& list, const std::string& sid) -> Json {
    const Json* items = list.find("items");
    if (items == nullptr || !items->is_array()) return Json();
    for (const Json& item : items->array()) {
      if (item.get_string("sessionId") == sid) return item;
    }
    return Json();
  };
  auto login = [](Engine* engine) {
    std::string cookie;
    std::string resp;
    (void)engine->HandleHttp("GET", "/?token=probe-token-task107", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
    return cookie;
  };

  std::string blank_sid;        // A/B：空白会话（设目标后仍 blank）
  std::string content_sid;      // C：发过消息的会话
  std::string archived_sid;     // D：归档的空白会话
  std::string reused_sid;       // E：复用目标
  std::string started_sid;      // F：开过轮次的会话
  std::string fresh_named_sid;  // G：不存在的 id

  {
    Engine engine(make_config());
    const Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start 失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);
    Check(!cookie.empty(), "0 凭据交换拿到 cookie");

    // ---------------- A：全新空白会话必须出现在 session/list 里 ----------------
    blank_sid = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"))
                    .get_string("sessionId");
    Check(!blank_sid.empty(), "A1 session/create 成功（" + blank_sid + "）");
    {
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      const Json row = row_of(list, blank_sid);
      Check(!row.is_null(), "A2 全新空白会话出现在 session/list 里（旧行为是过滤掉）");
      if (!row.is_null()) {
        std::printf("      列表行: %s\n", row.dump().c_str());
        Check(row.get_bool("blank", false), "A3 该行 blank == true");
        Check(row.find("projections") != nullptr, "A4 该行仍带 projections（形状不变）");
        Check(row.find("updatedAt") != nullptr, "A5 该行仍带 updatedAt");
        Check(row.find("running") != nullptr, "A6 该行仍带 running");
      }
    }

    // ---------------- B：空白会话设目标后仍在列表里，blank 仍为 true ----------------
    {
      JsonObject req;
      req.emplace_back("sessionId", Json(blank_sid));
      req.emplace_back("objective", Json(std::string("空白会话的目标要能看见")));
      req.emplace_back("maxGoalRounds", Json(static_cast<std::int64_t>(10)));
      const Json create_args(JsonObject{{"request", Json(JsonObject(std::move(req)))}});
      Check(ok_of(rpc(&engine, cookie, "goals/create", create_args.dump())),
            "B1 空白会话上 goals/create 成功");
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      const Json row = row_of(list, blank_sid);
      Check(!row.is_null(), "B2 设过目标的空白会话仍在 session/list 里（用户能看到目标条的前提）");
      if (!row.is_null()) {
        Check(row.get_bool("blank", false), "B3 该行 blank 仍为 true（goal/change 不清 blank，原版同）");
        const Json* projections = row.find("projections");
        const Json* values = projections == nullptr ? nullptr : projections->find("values");
        const Json* projection = values == nullptr ? nullptr : values->find("goal");
        // 投影形状照 GoalProjection（dsh-goal/src/types.ts:107-116，实读）：
        //   {goal:{id,revision,objective,phase,maxGoalRounds?}, roundsStarted,
        //    createdAt, updatedAt}
        // 所以 objective 在 projection.goal.objective，不在 projection.objective。
        Check(projection != nullptr && projection->is_object(),
              "B4 该行的 projections.values.goal 是对象");
        if (projection != nullptr && projection->is_object()) {
          const Json* snapshot = projection->find("goal");
          Check(snapshot != nullptr && snapshot->is_object(),
                "B4b projection.goal 是 GoalSnapshot 对象");
          if (snapshot != nullptr && snapshot->is_object()) {
            Check(snapshot->get_string("objective") == "空白会话的目标要能看见",
                  "B5 目标 objective 逐字一致（projection.goal.objective）");
            Check(snapshot->get_string("phase") == "active", "B5b phase == active");
          }
          Check(projection->find("roundsStarted") != nullptr, "B5c 投影带 roundsStarted");
          Check(projection->find("createdAt") != nullptr, "B5d 投影带 createdAt");
        }
      }
      // 日志确实落盘（task-94 的修复不能被本次改动弄坏）。
      Check(!FindSessionFile(home, blank_sid).empty(),
            "B6 该会话日志已落盘（task-94 的延迟实体化仍然生效）");
    }

    // ---------------- C：发过消息的会话 —— 回归底线 ----------------
    //
    // 这条会话真的走一轮（假网关回一句正文），turn/start 落盘后 blank 变假。
    // 断言它此后的列表行：blank == false、字段集与改动前一致、出现且只有一行。
    content_sid = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"))
                      .get_string("sessionId");
    {
      const int before = gateway.requests();
      (void)rpc(&engine, cookie, "session/prompt",
                "{\"request\":{\"sessionId\":\"" + content_sid +
                    "\",\"content\":[{\"type\":\"text\",\"text\":\"你好\"}]}}");
      for (int i = 0; i < 3000 && gateway.requests() <= before; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
      Check(gateway.requests() > before, "C0 模型收到请求（会话已产生内容）");
      // 等 turn/start 落盘：轮询 session/messages 直到出现 turn/start。
      bool saw_turn_start = false;
      for (int i = 0; i < 300 && !saw_turn_start; ++i) {
        const Json got = value_of(rpc(&engine, cookie, "session/messages",
                                      "{\"request\":{\"sessionId\":\"" + content_sid +
                                          "\",\"maxMessages\":0}}"));
        const Json* records = got.find("records");
        if (records != nullptr && records->is_array()) {
          for (const Json& env : records->array()) {
            const Json* event = env.find("event");
            if (event != nullptr && event->get_string("type") == "turn/start") {
              saw_turn_start = true;
            }
          }
        }
        if (!saw_turn_start) std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
      Check(saw_turn_start, "C1 turn/start 已落盘（会话不再 blank）");
    }
    {
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      const Json row = row_of(list, content_sid);
      Check(!row.is_null(), "C2 非空白会话仍在 session/list 里（回归底线）");
      if (!row.is_null()) {
        std::printf("      非空白行: %s\n", row.dump().c_str());
        Check(!row.get_bool("blank", true), "C3 该行 blank == false");
        Check(row.find("projections") != nullptr, "C4 该行仍带 projections");
        Check(row.find("updatedAt") != nullptr && row.get_int64("updatedAt", 0) > 0,
              "C5 该行仍带正数 updatedAt");
        Check(row.find("cwd") != nullptr, "C6 该行仍带 cwd");
        Check(row.find("delegationDepth") != nullptr, "C7 该行仍带 delegationDepth");
      }
      // 列表行数 == 未归档会话数（本次改动没有改变非空白会话的数量语义）。
      const Json* items = list.find("items");
      const int n = (items != nullptr && items->is_array())
                        ? static_cast<int>(items->array().size())
                        : -1;
      Check(n == 2, "C8 列表行数 == 当前未归档会话数 2（blank_sid + content_sid），实测 " +
                        std::to_string(n));
    }

    // ---------------- D：归档仍然从列表里消失 ----------------
    archived_sid = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"))
                       .get_string("sessionId");
    {
      const Json list0 = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      Check(!row_of(list0, archived_sid).is_null(), "D1 归档前它在列表里");
      const Json arch_args(JsonObject{
          {"request", Json(JsonObject{{"sessionId", Json(archived_sid)}})}});
      Check(ok_of(rpc(&engine, cookie, "session/archive", arch_args.dump())), "D2 归档成功");
      const Json list1 = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      Check(row_of(list1, archived_sid).is_null(), "D3 归档后它从列表里消失（归档过滤仍在）");
    }

    // ---------------- E：session/create 带 sessionId 复用空白会话 ----------------
    reused_sid = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"))
                     .get_string("sessionId");
    {
      const Json again = value_of(rpc(
          &engine, cookie, "session/create",
          "{\"request\":{\"sessionId\":\"" + reused_sid + "\"}}"));
      const std::string got = again.get_string("sessionId");
      Check(got == reused_sid, "E1 带 sessionId 复用同一个空白会话（回 " + got + "）");
      // 复用后列表里只该有**一个**同 id 的行。
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      int count = 0;
      const Json* items = list.find("items");
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          if (item.get_string("sessionId") == reused_sid) ++count;
        }
      }
      Check(count == 1, "E2 列表里该 id 只有一行（没有重复行），实测 " + std::to_string(count));
      // 连按三次「新建」：都带同一个空白 id 时不应产生新会话。
      for (int i = 0; i < 3; ++i) {
        const Json r = value_of(rpc(&engine, cookie, "session/create",
                                    "{\"request\":{\"sessionId\":\"" + reused_sid + "\"}}"));
        if (r.get_string("sessionId") != reused_sid) {
          Check(false, "E3 第 " + std::to_string(i + 1) + " 次复用回了别的 id");
        }
      }
      Check(true, "E3 连按三次新建都复用了同一个会话（不产生额外空会话）");
    }

    // ---------------- F：开过轮次的会话不能被复用 ----------------
    //
    // 原版 claim 的可复用判据是 request.reusable(sessionId) && 日志里没有 turn/start
    // （dsh-api-session-controller/src/agent.ts:361），即**开过轮次就不能复用**，
    // 必须走 createMinted 换新 id。C 组的 content_sid 正好开过轮次。
    {
      const Json r = value_of(rpc(&engine, cookie, "session/create",
                                  "{\"request\":{\"sessionId\":\"" + content_sid + "\"}}"));
      const std::string got = r.get_string("sessionId");
      Check(!got.empty() && got != content_sid,
            "F1 已开过轮次的会话不被复用（回新 id " + got + "）");
      // 反向对照：blank 未清的会话**可以**复用（B 组那个设过目标的）。
      const Json r2 = value_of(rpc(&engine, cookie, "session/create",
                                   "{\"request\":{\"sessionId\":\"" + blank_sid + "\"}}"));
      Check(r2.get_string("sessionId") == blank_sid,
            "F2 设过目标的空白会话仍可被复用（blank 未清 = 原版口径）");
    }

    // ---------------- G：带一个不存在的 sessionId -> 用这个 id 新建 ----------------
    {
      const std::string want = "session-1070aaaa-bbbb-4ccc-8ddd-eeeeffff0000";
      const Json r = value_of(rpc(&engine, cookie, "session/create",
                                  "{\"request\":{\"sessionId\":\"" + want + "\"}}"));
      fresh_named_sid = r.get_string("sessionId");
      Check(fresh_named_sid == want,
            "G1 指定一个不存在的 sessionId 时用它新建（原版 createAgent 分支），回 " +
                fresh_named_sid);
      const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
      Check(!row_of(list, want).is_null(), "G2 新会话在列表里");
    }

    engine.Stop();
  }

  // ---------------- H：重启后空白会话仍在列表里（这才是用户看到目标的路径）----------------
  {
    Engine engine2(make_config());
    const Status started2 = engine2.Start();
    if (!started2.ok()) {
      std::printf("  engine2.Start 失败: %s\n", started2.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine2);
    const Json list = value_of(rpc(&engine2, cookie, "session/list", "{\"_request\":{}}"));
    const Json blank_row = row_of(list, blank_sid);
    Check(!blank_row.is_null(),
          "H1 重启后设过目标的空白会话仍在 session/list 里（修复前这里必然不在）");
    if (!blank_row.is_null()) {
      Check(blank_row.get_bool("blank", false), "H2 重启后 blank 仍为 true");
      const Json* projections = blank_row.find("projections");
      const Json* values = projections == nullptr ? nullptr : projections->find("values");
      const Json* goal = values == nullptr ? nullptr : values->find("goal");
      Check(goal != nullptr && goal->is_object(), "H3 重启后列表行仍带 goal 投影");
    }
    // 归档的会话重启后同样不出现（延迟实体化 + 归档过滤）。
    Check(row_of(list, archived_sid).is_null(), "H4 归档会话重启后仍不在列表里");
    // E 组复用的那个会话也在（它没落过盘，重启后自然消失 —— 记录实际行为）。
    const Json reused_row = row_of(list, reused_sid);
    std::printf("      （记录）只复用、无内容事件的会话 %s 重启后：%s\n",
                reused_sid.c_str(), reused_row.is_null() ? "不在列表（未落盘）" : "在列表");
    engine2.Stop();
  }

  gateway.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
