// tools/blank_goal_probe.cc —— 真机探针：空白会话上的目标能否跨重启存活（task-94）。
//
// 复现的正是用户可见 bug：
//   新建会话 -> 设目标 -> 一条消息都不发 -> 进程重启 -> 目标还在吗？
//
// 改动前的本内核：AppendEvent 对「还没有任何对话内容」的会话只把事件暂存进
// memory 的 pending_wire_events，所以 goal/change 不落盘 -> 重启后目标消失。
// 改动后：只有 session/title、session/archive 这两种纯装饰事件可以暂存，
// 其余事件（含 goal/change）一律触发物化（先写 header 行、再补 pending、再写自己）。
//
// 覆盖：
//   A) 空白会话上 goals/create 成功，且**日志文件真的出现了**（延迟实体化被触发）；
//   B) 该日志首行是 header 行，后面有且仅有 goal/change（没有对话内容事件）；
//   C) 同一个 Engine 里 goals/get 读得回目标（内存路径本来就没问题）；
//   D) 重启后（新 Engine）goals/get 仍读得回目标 —— 这就是 bug 的修复点；
//   E) 重启后该会话仍在 session/list 里（task-107 之前它被 blank 过滤挡住、看不见，
//      那正是用户报的「目标看不见」；现在服务端照原版返回 blank 行）；
//   F) 对照：纯 session/title 的空白会话仍然不落盘（不推翻「不产生一堆空会话」）。
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <thread>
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

}  // namespace

int main() {
  using namespace dsh;
  const std::string home = "/data/local/tmp/blank_goal_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  auto make_config = [&]() {
    EngineConfig cfg;
    cfg.home_dir = home;
    cfg.cwd = home;
    cfg.bind_host = "127.0.0.1";
    cfg.launch_token = "probe-token-blank-goal";
    cfg.default_workspace_root = home + "/workspace";
    // 故意不给模型网关：本探针一条消息都不发，只测目标事件。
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
  auto login = [](Engine* engine) {
    std::string cookie;
    std::string resp;
    (void)engine->HandleHttp("GET", "/?token=probe-token-blank-goal", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
    return cookie;
  };

  std::string sid;          // 设了目标的空白会话
  std::string title_only;   // 只设标题的空白会话（对照组 F）
  {
    Engine engine(make_config());
    const Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start 失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);
    Check(!cookie.empty(), "A0 凭据交换拿到 cookie");

    // ---- A：空白会话 + 设目标，一条消息都不发 ----
    const Json created = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"));
    sid = created.get_string("sessionId");
    Check(!sid.empty(), "A1 session/create 成功（" + sid + "）");

    // goals/create 是 ArgsShape::kRequest（endpoints.cc:357），参数要包在 request 里；
    // goals/get 是 kFlat（endpoints.cc:356），直接平铺。
    JsonObject create_req;
    create_req.emplace_back("sessionId", Json(sid));
    create_req.emplace_back("objective", Json(std::string("空白会话也要活过重启")));
    create_req.emplace_back("maxGoalRounds", Json(static_cast<std::int64_t>(10)));
    Json create_args(JsonObject{{
        "request", Json(JsonObject(std::move(create_req))),
    }});
    const Json create_resp = rpc(&engine, cookie, "goals/create", create_args.dump());
    Check(ok_of(create_resp), "A2 空白会话上 goals/create 成功");

    const Json got = value_of(rpc(&engine, cookie, "goals/get",
                                  Json(JsonObject{{"sessionId", Json(sid)}}).dump()));
    const Json* goal = got.find("goal");
    Check(goal != nullptr && goal->is_object(), "A3 同一进程内 goals/get 读得到目标");
    if (goal != nullptr && goal->is_object()) {
      std::printf("      goal=%s\n", goal->dump().c_str());
      Check(goal->get_string("objective") == "空白会话也要活过重启", "A3b objective 正确");
      Check(goal->get_string("phase") == "active", "A3c 新建目标 phase == active");
    }

    // ---- B：日志真的出现了，首行是 header，事件里只有 goal/change ----
    const std::string path = FindSessionFile(home, sid);
    Check(!path.empty(), "B1 空白会话的日志已落盘（延迟实体化被 goal/change 触发）");
    if (!path.empty()) {
      bool read_ok = false;
      const std::string text = ReadFileText(path, &read_ok);
      Check(read_ok && !text.empty(), "B2 日志可读且非空");
      // 逐行解析，第一行必须是 header（type == session）。
      std::vector<Json> lines;
      std::size_t begin = 0;
      while (begin < text.size()) {
        std::size_t nl = text.find('\n', begin);
        if (nl == std::string::npos) nl = text.size();
        const std::string line = text.substr(begin, nl - begin);
        begin = nl + 1;
        if (line.empty()) continue;
        Json parsed;
        if (Json::Parse(line, &parsed).ok()) lines.push_back(std::move(parsed));
      }
      Check(!lines.empty(), "B3 日志至少有一行可解析 JSON");
      if (!lines.empty()) {
        Check(lines[0].get_string("type") == "session", "B4 首行是 header 行（type == session）");
        Check(lines[0].get_string("id") == sid, "B4b header id == sessionId");
        std::size_t goal_changes = 0;
        std::size_t content_events = 0;
        for (std::size_t i = 1; i < lines.size(); ++i) {
          const std::string t = lines[i].get_string("type");
          if (t == "goal/change") ++goal_changes;
          if (t == "user/message" || t == "assistant/message" || t == "turn/start" ||
              t == "system/message" || t == "tool/result") {
            ++content_events;
          }
        }
        std::printf("      事件行数=%zu goal/change=%zu 内容事件=%zu\n",
                    lines.size() - 1, goal_changes, content_events);
        Check(goal_changes >= 1, "B5 日志里有 goal/change 事件");
        Check(content_events == 0, "B6 会话仍然没有任何对话内容事件（真的是空白会话）");
      }
    }

    // ---- G：先标题、后目标 —— pending 必须按原顺序补写在 goal/change 之前 ----
    //
    // 这是本次改动最容易写错的地方：title 进 pending（暂存），随后 goal/change
    // 触发物化时，必须先 flush header、再把 pending 里的 title 按序补写、最后写
    // goal/change 自己。若顺序反了，磁盘上的 seq 就与内存折叠器不一致，
    // 重启后带 goal 的会话会读出一条比 title 更早的 goal/change，
    // 而 seq 单调（events.cc:130 的 if (event.seq <= cursor_) return）会让后面的
    // 事件被当成重放丢掉。
    {
      const Json created3 = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"));
      const std::string mixed = created3.get_string("sessionId");
      Check(!mixed.empty(), "G1 session/create 第三个空白会话");
      if (!mixed.empty()) {
        // 1) 先设标题（装饰事件，应进 pending）
        JsonObject rename_req;
        rename_req.emplace_back("sessionId", Json(mixed));
        rename_req.emplace_back("title", Json(std::string("先标题后目标")));
        Json rename_args(JsonObject{{
            "request", Json(JsonObject(std::move(rename_req))),
        }});
        Check(ok_of(rpc(&engine, cookie, "session/rename", rename_args.dump())),
              "G2 先 session/rename 成功");
        Check(FindSessionFile(home, mixed).empty(),
              "G3 此刻还没落盘（title 只是装饰事件，进 pending）");
        // 2) 再设目标（durable 事件，必须触发物化并补写 pending）
        JsonObject g_req;
        g_req.emplace_back("sessionId", Json(mixed));
        g_req.emplace_back("objective", Json(std::string("先标题后目标，顺序不能反")));
        Json g_args(JsonObject{{
            "request", Json(JsonObject(std::move(g_req))),
        }});
        Check(ok_of(rpc(&engine, cookie, "goals/create", g_args.dump())),
              "G4 后 goals/create 成功");
        const std::string mixed_path = FindSessionFile(home, mixed);
        Check(!mixed_path.empty(), "G5 目标触发物化（日志出现）");
        if (!mixed_path.empty()) {
          bool read_ok = false;
          const std::string text = ReadFileText(mixed_path, &read_ok);
          std::vector<Json> lines;
          std::size_t begin = 0;
          while (begin < text.size()) {
            std::size_t nl = text.find('\n', begin);
            if (nl == std::string::npos) nl = text.size();
            const std::string line = text.substr(begin, nl - begin);
            begin = nl + 1;
            if (line.empty()) continue;
            Json parsed;
            if (Json::Parse(line, &parsed).ok()) lines.push_back(std::move(parsed));
          }
          int title_at = -1;
          int goal_at = -1;
          for (std::size_t i = 0; i < lines.size(); ++i) {
            const std::string t = lines[i].get_string("type");
            if (t == "session/title" && title_at < 0) title_at = static_cast<int>(i);
            if (t == "goal/change" && goal_at < 0) goal_at = static_cast<int>(i);
          }
          std::printf("      行序: header=0 title=%d goal/change=%d 共%zu行\n",
                      title_at, goal_at, lines.size());
          Check(!lines.empty() && lines[0].get_string("type") == "session",
                "G6 首行仍是 header 行");
          Check(title_at == 1, "G7 title 被补写在 header 之后的第一条（pending 按序 flush）");
          Check(goal_at > title_at, "G8 goal/change 在 title 之后（顺序没反）");
          // seq 必须严格递增，否则重启折叠会丢事件。header 行没有 seq，从第 3 行
          // （i == 2，即第一条事件之后）开始比较相邻事件。
          bool seq_ok = lines.size() < 3;
          if (lines.size() >= 3) {
            seq_ok = true;
            for (std::size_t i = 2; i < lines.size(); ++i) {
              if (lines[i].get_int64("seq", -1) != lines[i - 1].get_int64("seq", -2) + 1) {
                seq_ok = false;
                std::printf("      seq 断点: 行%zu seq=%lld 前一行 seq=%lld\n", i,
                            static_cast<long long>(lines[i].get_int64("seq", -1)),
                            static_cast<long long>(lines[i - 1].get_int64("seq", -2)));
              }
            }
          }
          Check(seq_ok, "G9 磁盘上事件的 seq 严格递增（header 行无 seq，不计）");
        }
      }
    }

    // ---- F 准备：另一个只设标题的空白会话，作为「装饰事件不落盘」的对照 ----
    const Json created2 = value_of(rpc(&engine, cookie, "session/create", "{\"request\":{}}"));
    title_only = created2.get_string("sessionId");
    Check(!title_only.empty(), "F0 session/create 第二个空白会话");
    if (!title_only.empty()) {
      // session/rename 也是 kRequest（endpoints.cc:258）。
      JsonObject rename_req;
      rename_req.emplace_back("sessionId", Json(title_only));
      rename_req.emplace_back("title", Json(std::string("只改个标题")));
      Json rename_args(JsonObject{{
          "request", Json(JsonObject(std::move(rename_req))),
      }});
      Check(ok_of(rpc(&engine, cookie, "session/rename", rename_args.dump())),
            "F1 session/rename 成功");
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
      Check(FindSessionFile(home, title_only).empty(),
            "F2 只设标题的空白会话仍然不落盘（不推翻「不产生空会话文件」）");
    }

    engine.Stop();
  }

  // ---- D：重启后目标还在吗（这就是 bug 的修复点） ----
  std::printf("\n[D] 重启后读目标\n");
  {
    Engine engine(make_config());
    const Status started = engine.Start();
    if (!started.ok()) {
      std::printf("  engine.Start（重启）失败: %s\n", started.message().c_str());
      return 1;
    }
    const std::string cookie = login(&engine);
    const Json got = value_of(rpc(&engine, cookie, "goals/get",
                                  Json(JsonObject{{"sessionId", Json(sid)}}).dump()));
    const Json* goal = got.find("goal");
    Check(goal != nullptr && goal->is_object(), "D1 重启后 goals/get 仍读得到目标（bug 修复点）");
    if (goal != nullptr && goal->is_object()) {
      std::printf("      goal=%s\n", goal->dump().c_str());
      Check(goal->get_string("objective") == "空白会话也要活过重启",
            "D2 重启后 objective 逐字一致");
      Check(goal->get_string("phase") == "active", "D3 重启后 phase 仍为 active");
    } else {
      std::printf("      value=%s\n", got.dump().c_str());
    }

    // ---- E：该会话在 session/list 里吗（如实记录实际行为） ----
    //
    // 结论是**不在**，而且这是预期的：goal/change 不清 blank。原版同样如此
    // （dsh-api-session-controller/src/list.ts:51：
    //   blank = state.blank && event.type !== 'turn/start'
    // 只有 turn/start 清 blank，连 user/message 都不清），本内核 events.cc:154-159
    // 的 EventFolder::Apply 逐字对齐。所以设过目标的空白会话重启后仍然是 blank，
    // 而本内核的 session/list 会过滤 blank（endpoints.cc:463-491）—— 原版是
    // list() 照常返回 blank 行、由客户端只显示当前那一个（tree.ts:229-248）。
    // 「服务端不该过滤 blank」是 A1 审计的 P1 第 8 条（另一个任务），不在本次范围。
    const Json list = value_of(rpc(&engine, cookie, "session/list", "{\"_request\":{}}"));
    const Json* items = list.find("items");
    bool present = false;
    if (items != nullptr && items->is_array()) {
      for (const Json& item : items->array()) {
        if (item.get_string("sessionId") == sid) present = true;
      }
    }
    std::printf("      session/list 里 %s：%s（blank 未清；task-107 起服务端不过滤）\n",
                sid.c_str(), present ? "有" : "没有");
    // task-107 起服务端不再过滤 blank（原版 list.ts:145-178 从来照返回），
    // 所以这里**有**才是对的；显隐由 Flutter 侧 visibleSessions 决定
    // （原版 tree.ts:229-248 的 sessionVisible）。
    Check(present,
          "E1 重启后该会话在 session/list 里（task-107：服务端不再过滤 blank，"
          "显隐交给客户端）");

    // 目标的 durable 性不依赖列表可见性：知道 id 就能读回（上面 D1 已证）。
    // 这里再确认一次：不是缓存、不是内存残留，而是重启后从磁盘折出来的。
    const Json again = value_of(rpc(&engine, cookie, "goals/get",
                                  Json(JsonObject{{"sessionId", Json(sid)}}).dump()));
    const Json* goal2 = again.find("goal");
    Check(goal2 != nullptr && goal2->is_object(), "E2 二次读取仍能折出目标（非一次性缓存）");

    // 对照组：只改过标题的会话重启后不该回来（它从没落过盘）。
    bool title_present = false;
    if (items != nullptr && items->is_array()) {
      for (const Json& item : items->array()) {
        if (item.get_string("sessionId") == title_only) title_present = true;
      }
    }
    Check(!title_present, "F3 只设标题的空白会话重启后不在列表里（没有产生空会话）");
    engine.Stop();
  }

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
