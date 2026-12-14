// tools/goal_migration_probe.cc —— 真机探针：目标（goal）事件溯源迁移与端点。
//
// 覆盖：
//   A) 旧 goals.json 记录 -> 基线 goal/change 迁入日志，旧记录被删除；
//   B) goals/get 从日志折叠出目标（不是读 goals.json）；
//   C) goals/clear 写墓碑事件（operation=clear + cleared/clearedAt），之后 get 回 null；
//   D) clear 之后再 create 得到新 id（原版允许替换已完成/已清空的目标）；
//   E) 日志里出现的是原版事件形状（kind/version/operation/goal/roundsStarted...）。
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <thread>
#include <chrono>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"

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

std::string ReadFileText(const std::string& path, bool* ok) {
  std::ifstream stream(path, std::ios::binary);
  if (!stream) { *ok = false; return std::string(); }
  *ok = true;
  return std::string((std::istreambuf_iterator<char>(stream)),
                     std::istreambuf_iterator<char>());
}

void WriteFileText(const std::string& path, const std::string& text) {
  std::ofstream stream(path, std::ios::binary | std::ios::trunc);
  stream << text;
}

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

}  // namespace

int main() {
  using namespace dsh;
  const std::string home = "/data/local/tmp/goal_migration_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.launch_token = "probe-token-goal-migration";
  cfg.default_workspace_root = home + "/workspace";
  // 故意不给模型网关：本轮只测目标端点，不需要真的发请求。
  Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-goal-migration", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
    body += method;
    body += "\",\"payload\":{\"args\":";
    body += args;
    body += "}}";
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie, body, &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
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
  /// 错误响应：router 把错误放在 {result:{ok:false, error:{code,message,details?}}}
  /// （wire/router.cc:78-97 的 FillError），所以必须从 result 里取。
  auto error_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* error = result->find("error");
    return (error == nullptr) ? Json() : *error;
  };
  auto ok_of = [](const Json& resp) -> bool {
    const Json* result = resp.find("result");
    return result != nullptr && result->get_bool("ok", false);
  };

  // 造一个有对话内容的会话：先发一条 prompt（网关没配，会立刻失败并写 turn/end，
  // 但 user/message 已经落盘 —— 我们只需要「非空白会话」）。
  const Json created = value_of(rpc("session/create", "{\"request\":{}}"));
  const std::string sid = created.get_string("sessionId");
  Check(!sid.empty(), "session/create");
  {
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("hello"));
    content.push_back(std::move(block));
    Json req(JsonObject{});
    req["sessionId"] = Json(sid);
    req["content"] = Json(std::move(content));
    Json args(JsonObject{});
    args["request"] = std::move(req);
    (void)rpc("session/prompt", args.dump());
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
  }
  const std::string jsonl = FindSessionFile(home, sid);
  Check(!jsonl.empty(), "会话日志已落盘");
  std::printf("      log=%s\n", jsonl.c_str());

  // ---------------------------------------------------------------- A/B
  std::printf("\n[A] 旧 goals.json 记录迁移成 goal/change 事件\n");
  {
    JsonObject legacy;
    legacy.emplace_back("id", Json(std::string("goal-legacy-1")));
    legacy.emplace_back("revision", Json(static_cast<std::int64_t>(7)));
    legacy.emplace_back("objective", Json(std::string("旧目标：把迁移做完")));
    legacy.emplace_back("phase", Json(std::string("paused")));
    legacy.emplace_back("roundsStarted", Json(static_cast<std::int64_t>(3)));
    legacy.emplace_back("maxGoalRounds", Json(static_cast<std::int64_t>(20)));
    legacy.emplace_back("createdAt", Json(static_cast<std::int64_t>(1700000000000LL)));
    legacy.emplace_back("updatedAt", Json(static_cast<std::int64_t>(1700000005000LL)));
    JsonObject goals;
    goals.emplace_back(sid, Json(JsonObject(std::move(legacy))));
    JsonObject root;
    root.emplace_back("version", Json(static_cast<std::int64_t>(1)));
    root.emplace_back("goals", Json(JsonObject(std::move(goals))));
    WriteFileText(home + "/goals.json", Json(JsonObject(std::move(root))).dump());

    Json args(JsonObject{});
    args["sessionId"] = Json(sid);
    const Json value = value_of(rpc("goals/get", args.dump()));
    const Json* goal = value.find("goal");
    Check(goal != nullptr && goal->is_object(), "goals/get 读到目标（来自迁移）");
    if (goal == nullptr || !goal->is_object()) {
      std::printf("      value=%s\n", value.dump().c_str());
      std::printf("\n=== failures: %d ===\n", g_failures);
      return g_failures;
    }
    std::printf("      goal=%s\n", goal->dump().c_str());
    Check(goal->get_string("id") == "goal-legacy-1", "id 保留");
    Check(goal->get_int64("revision", 0) == 7, "revision 保留（旧内核每次写 +1）");
    Check(goal->get_int64("roundsStarted", -1) == 3, "roundsStarted 保留");
    Check(goal->get_string("phase") == "paused", "phase 保留");
    Check(goal->get_string("activation") == "disarmed", "paused -> disarmed");

    bool read_ok = false;
    const std::string log_text = ReadFileText(jsonl, &read_ok);
    Check(read_ok && log_text.find("\"type\":\"goal/change\"") != std::string::npos,
          "日志里出现 goal/change 事件");
    Check(log_text.find("\"operation\":\"create\"") != std::string::npos,
          "迁移写的是 operation=create（基线）");
    Check(log_text.find("\"kind\":\"goal/change\"") != std::string::npos,
          "载荷带 kind=goal/change（domain.ts:24-32）");
    Check(log_text.find("\"surfaceOp\"") == std::string::npos ||
              log_text.find("goal/change\",\"seq\"") != std::string::npos,
          "goal/change 事件不带 surfaceOp（它不是表面事件）");
    // 事件行本身不能带 surfaceOp
    const std::size_t gc = log_text.find("\"type\":\"goal/change\"");
    const std::size_t line_end = log_text.find('\n', gc);
    const std::string gc_line = log_text.substr(gc, line_end == std::string::npos
                                                       ? std::string::npos
                                                       : line_end - gc);
    Check(gc_line.find("surfaceOp") == std::string::npos,
          "goal/change 行内无 surfaceOp 键");

    bool goals_ok = false;
    const std::string goals_text = ReadFileText(home + "/goals.json", &goals_ok);
    Check(!goals_ok || goals_text.find("goal-legacy-1") == std::string::npos,
          "迁移成功后旧记录被删除（单一真相）");
  }

  // ---------------------------------------------------------------- B2
  std::printf("\n[B] 二次读取不重复迁移（幂等）\n");
  {
    Json args(JsonObject{});
    args["sessionId"] = Json(sid);
    (void)rpc("goals/get", args.dump());
    (void)rpc("goals/get", args.dump());
    bool ok = false;
    const std::string log_text = ReadFileText(jsonl, &ok);
    std::size_t count = 0;
    std::size_t at = log_text.find("\"type\":\"goal/change\"");
    while (at != std::string::npos) {
      ++count;
      at = log_text.find("\"type\":\"goal/change\"", at + 1);
    }
    std::printf("      goal/change 条数=%zu\n", count);
    Check(ok && count == 1, "只有一条基线 goal/change（重复读不会重复迁移）");
  }

  // ---------------------------------------------------------------- C
  std::printf("\n[C] goals/clear 写墓碑事件\n");
  {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}});
    const Json resp = rpc("goals/clear", args.dump());
    Check(ok_of(resp), "goals/clear 成功");
    bool ok = false;
    const std::string log_text = ReadFileText(jsonl, &ok);
    Check(ok && log_text.find("\"operation\":\"clear\"") != std::string::npos,
          "日志里有 operation=clear 的墓碑");
    Check(ok && log_text.find("\"clearedAt\"") != std::string::npos,
          "墓碑带 clearedAt（domain.ts:34-41）");
    Check(ok && log_text.find("\"cleared\"") != std::string::npos,
          "墓碑带 cleared{id,revision}");

    Json get_args(JsonObject{});
    get_args["sessionId"] = Json(sid);
    const Json value = value_of(rpc("goals/get", get_args.dump()));
    const Json* goal = value.find("goal");
    Check(goal != nullptr && goal->is_null(), "clear 之后 goals/get 给 null");
  }

  // ---------------------------------------------------------------- D
  std::printf("\n[D] clear 之后可以再 create（新 id）\n");
  {
    Json req(JsonObject{});
    req["sessionId"] = Json(sid);
    req["objective"] = Json(std::string("新目标"));
    req["maxGoalRounds"] = Json(static_cast<std::int64_t>(5));
    Json args(JsonObject{});
    args["request"] = std::move(req);
    const Json value = value_of(rpc("goals/create", args.dump()));
    const Json* goal = value.find("goal");
    Check(goal != nullptr && goal->is_object(), "clear 之后 create 成功");
    if (goal != nullptr && goal->is_object()) {
      Check(goal->get_string("id") != "goal-legacy-1", "新目标换了 id");
      Check(goal->get_int64("revision", 0) == 1, "新目标 revision=1（fold.ts:289-294）");
      Check(goal->get_string("activation") == "armed", "active + 未超轮次 -> armed");
    }
    // 已有 active 目标时再 create 必须拒（GOAL_ALREADY_EXISTS）
    Json req2(JsonObject{});
    req2["sessionId"] = Json(sid);
    req2["objective"] = Json(std::string("撞车目标"));
    Json args2(JsonObject{});
    args2["request"] = std::move(req2);
    const Json resp2 = rpc("goals/create", args2.dump());
    const Json err = error_of(resp2);
    Check(!err.is_null(), "已有 active 目标时 create 被拒");
    if (!err.is_null()) std::printf("      error=%s\n", err.dump().c_str());
  }

  // ---------------------------------------------------------------- E
  std::printf("\n[E] pause/resume/edit 写的是增量快照事件\n");
  {
    Json pause_args(JsonObject{});
    pause_args["request"] = Json(JsonObject{{"sessionId", Json(sid)}});
    const Json paused = value_of(rpc("goals/pause", pause_args.dump()));
    const Json* g1 = paused.find("goal");
    Check(g1 != nullptr && g1->get_string("phase") == "paused", "pause 生效");
    Check(g1 != nullptr && g1->get_int64("revision", 0) == 2, "pause 后 revision=2");
    const Json resumed = value_of(rpc("goals/resume", pause_args.dump()));
    const Json* g2 = resumed.find("goal");
    Check(g2 != nullptr && g2->get_string("phase") == "active", "resume 生效");
    Check(g2 != nullptr && g2->get_int64("revision", 0) == 3, "resume 后 revision=3");

    Json edit_args(JsonObject{});
    Json req(JsonObject{});
    req["sessionId"] = Json(sid);
    req["objective"] = Json(std::string("改过的目标"));
    edit_args["request"] = std::move(req);
    const Json edited = value_of(rpc("goals/edit", edit_args.dump()));
    const Json* g3 = edited.find("goal");
    Check(g3 != nullptr && g3->get_string("objective") == "改过的目标", "edit 生效");
    Check(g3 != nullptr && g3->get_int64("revision", 0) == 4, "edit 后 revision=4");

    bool ok = false;
    const std::string log_text = ReadFileText(jsonl, &ok);
    for (const char* op : {"pause", "resume", "edit"}) {
      const std::string needle = std::string("\"operation\":\"") + op + "\"";
      Check(ok && log_text.find(needle) != std::string::npos,
            std::string("日志里有 operation=") + op);
    }
  }

  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
