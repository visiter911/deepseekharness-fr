// SPDX-License-Identifier: Apache-2.0
// tools/r3x_forcekill_probe.cc —— 1.9.15 强杀回归复现探针。
//
// 场景（用户报告）：agent 跑回合时强杀应用 -> 下次启动后**所有会话发消息没反应、
// 点历史会话仍停首页**。怀疑与 1.9.13 的会话自动续跑有关：强杀时正在跑的会话会在
// session_auto_resume.json 留下 marker，StartAutoResume 立即 PumpAutoResume 起 worker。
//
// 本探针**先造现场**：手工写一份含「未结束 turn/step」的会话日志 + 对应的 running marker，
// 然后起真 Engine，立刻打 session/list 与 session/prompt，用超时判定是否卡死。
// 断言：
//   [1] session/list 在 5s 内返回（不卡）
//   [2] session/prompt 在 5s 内返回（不卡）
//   [3] 该会话的 turn/end 在 30s 内出现（新回合能跑起来）
//   [4] markers 被清理（续跑后 session_auto_resume.json 里不再留有该会话的 marker，或已标记 resumed）
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/session/store.h"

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

void WriteLine(std::ofstream* out, const Json& value) {
  *out << value.dump() << "\n";
}

/// 造一套「强杀现场」：home + workspace + 一个未结束回合的会话 + running marker。
///
/// @param settled 上次 Host 进程是否稳定跑满 settleMs。**这是两套场景的唯一差异**：
///        false -> unsettledPolicy 默认 ask（只列待决定、**不起** resume worker）；
///        true  -> policy 默认 resume（Start 末尾 pump 出 worker，真的走 RunPrompt）。
/// @param session_id 会话 id（两套场景各自独立，互不影响）。
void BuildForceKillScene(const std::string& home, const std::string& workspace,
                         const std::string& session_id, bool settled) {
  std::error_code ec;
  fs::create_directories(workspace, ec);
  {
    JsonObject header;
    header.emplace_back("type", Json(std::string("session")));
    header.emplace_back("version", Json(static_cast<std::int64_t>(1)));
    header.emplace_back("id", Json(session_id));
    header.emplace_back("createdAt", Json(static_cast<std::int64_t>(1000)));
    header.emplace_back("cwd", Json(workspace));
    header.emplace_back("isSeeded", Json(false));
    header.emplace_back("delegationDepth", Json(static_cast<std::int64_t>(0)));
    // **路径必须与 SessionStore 完全一致**：<home>/sessions/--<消毒 cwd>--/<id>.jsonl。
    // 早先探针写成 <home>/<id>.jsonl（平铺），引擎 List() 扫不到它 -> session/list 为空、
    // session/prompt 回 session/not-found。这里直接复用 SessionStore::SanitizeCwd（public
    // static），保证与产品同一套转义规则（\ / : 换 _，削尾部 _，空则 '_'）。
    const std::string session_dir =
        home + "/sessions/--" + dsh::SessionStore::SanitizeCwd(workspace) + "--";
    fs::create_directories(session_dir, ec);
    std::ofstream out((fs::path(session_dir) / (session_id + ".jsonl")).string(),
                      std::ios::trunc);
    WriteLine(&out, Json(JsonObject(std::move(header))));
    std::int64_t seq = 0;
    auto emit = [&](const char* type, JsonObject data) {
      JsonObject ev;
      ev.emplace_back("type", Json(std::string(type)));
      ev.emplace_back("seq", Json(++seq));
      ev.emplace_back("time", Json(static_cast<std::int64_t>(2000 + seq)));
      ev.emplace_back("data", Json(JsonObject(std::move(data))));
      WriteLine(&out, Json(JsonObject(std::move(ev))));
    };
    emit("session/title", JsonObject{{std::string("title"), Json(std::string("被强杀的会话"))}});
    emit("turn/start", JsonObject{{std::string("turn"), Json(static_cast<std::int64_t>(1))}});
    emit("step/start", JsonObject{{std::string("turn"), Json(static_cast<std::int64_t>(1))},
                                   {std::string("step"), Json(static_cast<std::int64_t>(1))}});
    // 到这里就没有 turn/end / step/end —— 正是强杀留下的未结束回合。
  }
  {
    JsonObject state;
    state.emplace_back("version", Json(static_cast<std::int64_t>(1)));
    state.emplace_back("global", Json(JsonObject{{std::string("settled"), Json(settled)}}));
    JsonArray running;
    running.push_back(Json(JsonObject{{std::string("sessionId"), Json(session_id)},
                                      {std::string("title"), Json(std::string("被强杀的会话"))}}));
    state.emplace_back("running", Json(std::move(running)));
    state.emplace_back("runs", Json(JsonArray{}));
    std::ofstream out((fs::path(home) / "session_auto_resume.json").string(), std::ios::trunc);
    WriteLine(&out, Json(JsonObject(std::move(state))));
  }
}

/// 跑一套场景并返回失败数。
///
/// @param settled 见 BuildForceKillScene：false=ask 路径，true=resume 路径（真起 worker）。
int RunScenario(const std::string& tag, bool settled);

int RunScenario(const std::string& tag, bool settled) {
  const int failures_before = g_failures;
  // 两套场景必须用**各自独立的 home**（session_auto_resume.json 与日志都按 home 存），
  // 否则第二次启动会读到第一次写下的状态，互相污染。
  const std::string home = "/data/local/tmp/r3x_forcekill_probe_home_" + tag;
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);
  const std::string session_id = "session-forcekill-" + tag;
  BuildForceKillScene(home, workspace, session_id, settled);
  std::printf("[%s] 造好强杀现场：%s + marker（settled=%s）\n", tag.c_str(),
              session_id.c_str(), settled ? "true" : "false");

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-r3x";
  cfg.default_workspace_root = workspace;
  // 网关故意指向一个不存在的端口：续跑会发起模型请求并失败，但**不得**因此卡住启动。
  cfg.llm_base_url = "http://127.0.0.1:1";
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "workspace-write";

  dsh::Engine engine(cfg);
  const auto t0 = std::chrono::steady_clock::now();
  const Status started = engine.Start();
  const auto start_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                            std::chrono::steady_clock::now() - t0).count();
  Check(started.ok(), "engine.Start 返回成功（" + std::to_string(start_ms) + "ms）");
  if (!started.ok()) return -1;

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-r3x", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) cookie = resp.substr(at, resp.find("\r\n", at) - at);
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return -1;

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie,
                                        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" +
                                            method + "\",\"payload\":{\"args\":" + args + "}}",
                                        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    (void)Json::Parse(response.substr(head + 4), &out);
    return out;
  };

  // ---- [1] session/list 必须立刻返回 ----
  {
    const auto a = std::chrono::steady_clock::now();
    // session/list 注册为 ArgsShape::kUnderscoreRequest（endpoints.cc:243）：
    // 实参必须是 {"_request":{}}，不能是裸 {} —— Router 会报 missing "_request"。
    const Json resp = rpc("session/list", "{\"_request\":{}}");
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now() - a).count();
    const Json* result = resp.find("result");
    const Json* value = (result != nullptr) ? result->find("value") : nullptr;
    const Json* items = (value != nullptr) ? value->find("items") : nullptr;
    // 种子会话必须真的被**加载**进列表：早先探针把日志写到 <home>/<id>.jsonl（平铺），
    // 引擎扫不到，items 为空、后续 session/prompt 回 session/not-found —— 这条断言就是
    // 防止那种「假通过」（只看 HTTP ok 却没真的碰到种子会话）。
    bool seed_listed = false;
    if (items != nullptr && items->is_array()) {
      for (const Json& item : items->array()) {
        if (item.get_string("sessionId") == session_id) seed_listed = true;
      }
    }
    const bool ok = result != nullptr && result->get_bool("ok", false);
    Check(ok && ms < 5000, "session/list 返回成功且未卡死（" + std::to_string(ms) + "ms）");
    Check(seed_listed,
          "session/list 的 items 含种子会话 " + session_id + "（日志路径与 SessionStore 一致）");
  }

  // ---- [1b] session/messages 必须能看到种子事件（not-found 也不能混过去） ----
  {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{std::string("sessionId"), Json(session_id)},
                                       {std::string("maxMessages"),
                                        Json(static_cast<std::int64_t>(0))}});
    const Json resp = rpc("session/messages", args.dump());
    const Json* result = resp.find("result");
    const Json* value = (result != nullptr) ? result->find("value") : nullptr;
    const Json* records = (value != nullptr) ? value->find("records") : nullptr;
    int turn_start = 0;
    if (records != nullptr && records->is_array()) {
      for (const Json& rec : records->array()) {
        const Json* ev = rec.find("event");
        if (ev != nullptr && ev->get_string("type") == "turn/start") ++turn_start;
      }
    }
    Check(turn_start >= 1, "session/messages 能看到种子会话的 turn/start（共 " +
                               std::to_string(turn_start) + " 条）");
  }

  // ---- [2] session/prompt 必须立刻返回 ----
  {
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("继续"));
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{std::string("sessionId"), Json(session_id)},
                                       {std::string("content"), Json(std::move(content))}});
    const auto a = std::chrono::steady_clock::now();
    const Json resp = rpc("session/prompt", args.dump());
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now() - a).count();
    const Json* result = resp.find("result");
    const bool ok = result != nullptr && result->get_bool("ok", false);
    Check(ok && ms < 5000, "session/prompt 返回成功且未卡死（" + std::to_string(ms) + "ms）");
  }

  // ---- [3] 新回合要能跑起来（失败网关也应落 turn/end，而不是永远挂着） ----
  //
  // **只认基线之后新增的 turn/end**：种子会话本身带着一条未结束的 turn/start；
  // resume 场景下还会先有自动续跑那一轮。按「计数比基线多」判定，才不会被它们混掉。
  std::size_t turn_end_baseline = 0;
  {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{std::string("sessionId"), Json(session_id)},
                                       {std::string("maxMessages"),
                                        Json(static_cast<std::int64_t>(0))}});
    const Json resp = rpc("session/messages", args.dump());
    const Json* result = resp.find("result");
    const Json* value = (result != nullptr) ? result->find("value") : nullptr;
    const Json* records = (value != nullptr) ? value->find("records") : nullptr;
    if (records != nullptr && records->is_array()) {
      for (const Json& rec : records->array()) {
        const Json* ev = rec.find("event");
        if (ev != nullptr && ev->get_string("type") == "turn/end") ++turn_end_baseline;
      }
    }
  }
  {
    bool ended = false;
    for (int waited = 0; waited < 30000; waited += 50) {
      Json args(JsonObject{});
      args["request"] = Json(JsonObject{{std::string("sessionId"), Json(session_id)},
                                         {std::string("maxMessages"), Json(static_cast<std::int64_t>(0))}});
      const Json resp = rpc("session/messages", args.dump());
      const Json* result = resp.find("result");
      const Json* value = (result != nullptr) ? result->find("value") : nullptr;
      const Json* records = (value != nullptr) ? value->find("records") : nullptr;
      std::size_t turn_end = 0;
      if (records != nullptr && records->is_array()) {
        for (const Json& rec : records->array()) {
          const Json* ev = rec.find("event");
          if (ev != nullptr && ev->get_string("type") == "turn/end") ++turn_end;
        }
      }
      // 严格大于基线：新增的 turn/end 才说明「我这一轮真的跑完并收尾了」。
      if (turn_end > turn_end_baseline) ended = true;
      if (ended) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    Check(ended, "新回合落下 turn/end（未永久挂起）");
  }

  // ---- [3b] 引擎仍可正常创建会话（resume worker 在跑时也不能把建会话卡住） ----
  {
    const auto a = std::chrono::steady_clock::now();
    const Json resp = rpc("session/create",
                          "{\"request\":{\"cwd\":" + Json(workspace).dump() + "}}");
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now() - a).count();
    const Json* result = resp.find("result");
    const Json* value = (result != nullptr) ? result->find("value") : nullptr;
    const std::string new_id = (value != nullptr) ? value->get_string("sessionId") : std::string();
    Check(result != nullptr && result->get_bool("ok", false) && !new_id.empty() && ms < 5000,
          "session/create 仍可用（" + std::to_string(ms) + "ms）");
  }

  // ---- [4] marker 已被处理（不残留 running） ----
  //
  // 续跑是异步的（Engine::Start 末尾才 pump），marker 的结算与落盘稍有延迟；
  // 这里给 5s 窗口轮询，避免把「还没结算完」误判成「残留」。
  {
    bool still_marked = true;
    for (int waited = 0; waited < 5000; waited += 50) {
      std::ifstream in((fs::path(home) / "session_auto_resume.json").string());
      Json state;
      std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
      (void)Json::Parse(text, &state);
      still_marked = false;
      const Json* running = state.find("running");
      if (running != nullptr && running->is_array()) {
        for (const Json& item : running->array()) {
          if (item.get_string("sessionId") == session_id) still_marked = true;
        }
      }
      if (!still_marked) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    // 两套场景的判据不同（都读最终状态文件，等 5s 让续跑结算）：
    //   settled=false -> unsettledPolicy 默认 **ask**：会话列为待决定、**不**下发续跑，
    //      marker 保留并带 awaitingDecision 才是正确结果（scheduler :271）。
    //   settled=true  -> policy 默认 **resume**：Start 末尾 pump 出 worker，真的往该会话
    //     注入续跑消息并跑一轮，marker 最终会被删（或落成 runs 里的报告条目）。
    //      这里断言「marker 不再残留为 running」—— 它证明 resume 路径真的走完了，
    //      而不是「扫描后什么都没发生」。
    std::ifstream final_in((fs::path(home) / "session_auto_resume.json").string());
    Json final_state;
    std::string final_text((std::istreambuf_iterator<char>(final_in)),
                           std::istreambuf_iterator<char>());
    const bool parsed = Json::Parse(final_text, &final_state).ok();
    Check(parsed, "session_auto_resume.json 可解析");
    bool in_running = false;
    bool awaiting = false;
    const Json* final_running = parsed ? final_state.find("running") : nullptr;
    if (final_running != nullptr && final_running->is_array()) {
      for (const Json& item : final_running->array()) {
        if (item.get_string("sessionId") != session_id) continue;
        in_running = true;
        const Json* flag = item.find("awaitingDecision");
        awaiting = flag != nullptr && flag->as_bool(false);
      }
    }
    if (!settled) {
      Check(in_running && awaiting,
            "[ask] marker 保留且标 awaitingDecision（扫描已分类，未自动续跑）");
    } else {
      // resume 路径：marker 应当已被结算掉（续跑投递成功后 Forget / 陈旧则 Forget）。
      Check(!in_running, "[resume] marker 已被结算（resume worker 真的跑过）");
    }
  }

  // ---- [6] 续跑消息确实被注入（仅 resume 场景有意义） ----
  //
  // 判据是会话日志里出现 source.kind == 'session-auto-resume' 的 user/message
  // （原版 index.ts:306-309 的 followup(createUserMessage({source:{kind:'session-auto-resume'}}))）。
  // 网关指向不存在的端口时这一轮注定失败，但**消息注入本身**是它已经跑过的证据。
  if (settled) {
    bool injected = false;
    for (int waited = 0; waited < 5000; waited += 50) {
      Json args(JsonObject{});
      args["request"] = Json(JsonObject{{std::string("sessionId"), Json(session_id)},
                                         {std::string("maxMessages"),
                                          Json(static_cast<std::int64_t>(0))}});
      const Json resp = rpc("session/messages", args.dump());
      const Json* result = resp.find("result");
      const Json* value = (result != nullptr) ? result->find("value") : nullptr;
      const Json* records = (value != nullptr) ? value->find("records") : nullptr;
      if (records != nullptr && records->is_array()) {
        for (const Json& rec : records->array()) {
          const Json* ev = rec.find("event");
          if (ev == nullptr || ev->get_string("type") != "user/message") continue;
          const Json* data = ev->find("data");
          const Json* source = (data != nullptr) ? data->find("source") : nullptr;
          if (source != nullptr &&
              source->get_string("kind") == "session-auto-resume") {
            injected = true;
          }
        }
      }
      if (injected) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    Check(injected, "[resume] 日志里出现 session-auto-resume 续跑消息");
  }

  engine.Stop();
  return g_failures - failures_before;
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  // 两套场景各跑一次：
  //   ask    —— settled=false，unsettledPolicy 默认 ask：只列待决定，**不起** resume worker。
  //   resume —— settled=true，policy 默认 resume：Start 末尾 pump 出 worker，真的走 RunPrompt。
  // 后者才是「修复前 Start 中途起 worker」那条路径的正面覆盖。
  std::printf("==== 场景 A：settled=false（ask）====\n");
  const int ask_failed = RunScenario("ask", false);
  if (ask_failed < 0) {
    std::printf("[ask] 启动/凭据阶段失败，中止\n");
    return 1;
  }
  std::printf("\n==== 场景 B：settled=true（resume，真正起 resume worker）====\n");
  const int resume_failed = RunScenario("resume", true);
  if (resume_failed < 0) {
    std::printf("[resume] 启动/凭据阶段失败，中止\n");
    return 1;
  }
  std::printf("\n%s (ask_failed=%d, resume_failed=%d)\n",
              g_failures == 0 ? "PASS" : "FAIL", ask_failed, resume_failed);
  return g_failures == 0 ? 0 : 1;
}