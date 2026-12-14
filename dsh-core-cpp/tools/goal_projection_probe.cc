// SPDX-License-Identifier: Apache-2.0
// tools/goal_projection_probe.cc —— 真机探针：goal 投影进 session/list（task-93）。
//
// 为什么要这个探针：task-60 把目标改成了事件溯源（goal/change + 折叠），但
// EventFolder::summary() 只装了 title，goal 投影没进 session/list。本探针验证修复后
// **列表快照**里的 projections.values.goal 存在、形状正确、且**不含 activation**。
//
// 原版依据（全部实读本机 node_modules，路径前缀
// %USERPROFILE%\<DSH_INSTALL>\resources\app\dsh\node_modules\@deepseek-ai）：
//   * SessionProjectionMap 的 'goal' 键（值域 GoalProjection | null）
//       dsh-goal/src/types.ts:128-138
//   * GoalProjection 形状（goal/roundsStarted/createdAt/updatedAt，无 activation）
//       dsh-goal/src/types.ts:107-116；"activation ... deliberately absent" :101-106
//   * activation 是进程内状态、永不落盘
//       dsh-goal/src/types.ts:71-72、:97-99
//   * 投影定义（stateVersion 6）
//       dsh-goal/src/index.ts:158-165
//   * 投影 wire 值 schema（union[GoalProjection, null]）
//       dsh-goal/src/index.ts:61-77
//   * 列表读的是 projections.values（summaryKeys → snapshot）
//       dsh-api-session-controller/src/list.ts:304-323、:340-348
//   * 投影折叠失败的处理：停在最后一个合法值 + 记 failure
//       dsh-goal/src/index.ts:142-155（applyGoalProjection）
//
// 断言分组：
//   [A] 纯折叠器：EventFolder 维护 goal 投影（无目标 null / create / 轮次账本 /
//       clear / 严格拒绝时保留上一个合法值 / 不含 activation）
//   [B] 端到端：经 /api 建会话 -> goals/create -> session/list 的
//       projections.values.goal 形状；goals/get 与列表投影一致（去掉 activation）
//   [C] 重启：从磁盘日志重放后列表投影仍在（折叠不是内存态）
//   [D] 无目标会话：goal 键存在、值为 null
//
// 用法见 tools/build_goal_projection_probe.ps1（NDK 手工编，不跑全量 cmake）。
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/session/events.h"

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

Json Obj(std::initializer_list<std::pair<const char*, Json>> items) {
  JsonObject o;
  for (const auto& kv : items) o.emplace_back(kv.first, kv.second);
  return Json(JsonObject(std::move(o)));
}

/// 造一条 wire 形状的会话事件（与 SessionEventFromJson 的入参同形状）。
Json Event(const char* type, std::int64_t seq, std::int64_t time, Json data) {
  JsonObject e;
  e.emplace_back("type", Json(std::string(type)));
  e.emplace_back("seq", Json(seq));
  e.emplace_back("time", Json(time));
  e.emplace_back("data", std::move(data));
  return Json(JsonObject(std::move(e)));
}

Json Snapshot(const char* id, std::int64_t revision, const char* objective,
              const char* phase, std::int64_t max_rounds) {
  return Obj({{"id", Json(std::string(id))},
              {"revision", Json(revision)},
              {"objective", Json(std::string(objective))},
              {"phase", Json(std::string(phase))},
              {"maxGoalRounds", Json(max_rounds)}});
}

Json Change(const char* op, Json snapshot, std::int64_t rounds, std::int64_t created,
            std::int64_t updated) {
  return Obj({{"kind", Json(std::string("goal/change"))},
              {"version", Json(static_cast<std::int64_t>(1))},
              {"operation", Json(std::string(op))},
              {"goal", std::move(snapshot)},
              {"roundsStarted", Json(rounds)},
              {"createdAt", Json(created)},
              {"updatedAt", Json(updated)}});
}

Json ClearChange(const char* id, std::int64_t revision, std::int64_t cleared_at) {
  JsonObject tombstone;
  tombstone.emplace_back("id", Json(std::string(id)));
  tombstone.emplace_back("revision", Json(revision));
  return Obj({{"kind", Json(std::string("goal/change"))},
              {"version", Json(static_cast<std::int64_t>(1))},
              {"operation", Json(std::string("clear"))},
              {"cleared", Json(JsonObject(std::move(tombstone)))},
              {"clearedAt", Json(cleared_at)}});
}

/// goal 来源的 user/message（轮次账本），形状见 dsh-goal/src/domain.ts:45-53。
Json GoalRound(const char* goal_id, std::int64_t revision, std::int64_t round,
               std::int64_t seq, std::int64_t time) {
  JsonArray content;
  Json block(JsonObject{});
  block["type"] = Json(std::string("text"));
  block["text"] = Json(std::string("继续第 ") + std::to_string(round) + " 轮");
  content.push_back(std::move(block));
  JsonObject message;
  message.emplace_back("id", Json(std::string("user-goal-") + std::to_string(round)));
  message.emplace_back("role", Json(std::string("user")));
  message.emplace_back("content", Json(std::move(content)));
  JsonObject source;
  source.emplace_back("kind", Json(std::string("goal")));
  source.emplace_back("goalId", Json(std::string(goal_id)));
  source.emplace_back("revision", Json(revision));
  source.emplace_back("round", Json(round));
  message.emplace_back("source", Json(JsonObject(std::move(source))));
  return Event("user/message", seq, time, Json(JsonObject(std::move(message))));
}

/// 把一组 wire 事件喂给折叠器（走 SessionEventFromJson，与生产读路径同构）。
void Feed(dsh::EventFolder* folder, const std::vector<Json>& events) {
  for (const Json& raw : events) {
    dsh::SessionEvent ev;
    if (!dsh::SessionEventFromJson(raw, &ev)) continue;
    folder->Apply(ev);
  }
}

/// 从摘要里取 projections.values.goal；键不存在时 ok=false。
bool GoalProjectionOf(const Json& summary, Json* out) {
  const Json* projections = summary.find("projections");
  if (projections == nullptr || !projections->is_object()) return false;
  const Json* values = projections->find("values");
  if (values == nullptr || !values->is_object()) return false;
  const Json* goal = values->find("goal");
  if (goal == nullptr) return false;
  *out = *goal;
  return true;
}

/// 一组固定键的有序列表，用于「恰好这些字符串键」的严格比对。
std::vector<std::string> KeysOf(const Json& object) {
  std::vector<std::string> keys;
  if (!object.is_object()) return keys;
  for (const auto& kv : object.object()) keys.push_back(kv.first);
  return keys;
}

std::string JoinKeys(const std::vector<std::string>& keys) {
  std::string out;
  for (std::size_t i = 0; i < keys.size(); ++i) {
    if (i != 0) out.push_back(',');
    out += keys[i];
  }
  return out;
}

std::string ReadWholeFile(const fs::path& path) {
  std::ifstream file(path, std::ios::in | std::ios::binary);
  if (!file) return std::string();
  return std::string(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("== goal 投影进 session/list 探针（task-93）==\n");

  // ============================================================ A 纯折叠器
  std::printf("\n[A] 纯折叠器：EventFolder 维护 goal 投影\n");
  {
    const std::int64_t t0 = 1700000000000LL;

    // A1 无任何事件：goal 键必须在、值为 null。
    {
      dsh::EventFolder folder("session-probe", t0);
      const Json summary = folder.summary();
      Json goal;
      const bool present = GoalProjectionOf(summary, &goal);
      Check(present, "A1 无目标时 projections.values 里**有** goal 键（不是省略）");
      Check(goal.is_null(), "A1b 无目标时 goal 投影值是 JSON null");
      const std::vector<std::string> values_keys =
          KeysOf(*summary.find("projections")->find("values"));
      Check(JoinKeys(values_keys) == "goal",
            "A1c 无标题时 values 只有 goal 一个键（实测 " + JoinKeys(values_keys) + "）");
    }

    // A2 create：四个字段齐全，恰好是 goal/roundsStarted/createdAt/updatedAt。
    {
      dsh::EventFolder folder("session-probe", t0);
      Feed(&folder, {Event("goal/change", 0, t0,
                           Change("create", Snapshot("goal-a", 1, "把投影做完", "active", 10),
                                  0, t0, t0))});
      const Json summary = folder.summary();
      Json goal;
      Check(GoalProjectionOf(summary, &goal), "A2 create 后 values 里有 goal 键");
      if (goal.is_object()) {
        std::printf("      投影: %s\n", goal.dump().c_str());
        const std::vector<std::string> keys = KeysOf(goal);
        Check(JoinKeys(keys) == "goal,roundsStarted,createdAt,updatedAt",
              "A2b 投影恰好四字段 goal/roundsStarted/createdAt/updatedAt（实测 " +
                  JoinKeys(keys) + "）");
        const Json* snap = goal.find("goal");
        Check(snap != nullptr && snap->is_object(), "A2c 投影.goal 是对象");
        if (snap != nullptr && snap->is_object()) {
          Check(snap->get_string("id") == "goal-a" &&
                    snap->get_int64("revision", 0) == 1 &&
                    snap->get_string("objective") == "把投影做完" &&
                    snap->get_string("phase") == "active" &&
                    snap->get_int64("maxGoalRounds", 0) == 10,
                "A2d 投影.goal 五个字段与写入值一致");
          const std::vector<std::string> snap_keys = KeysOf(*snap);
          Check(JoinKeys(snap_keys) == "id,revision,objective,phase,maxGoalRounds",
                "A2e 非 blocked 快照恰好五字段（实测 " + JoinKeys(snap_keys) + "）");
        }
        Check(goal.get_int64("roundsStarted", -1) == 0, "A2f roundsStarted == 0");
        Check(goal.get_int64("createdAt", -1) == t0, "A2g createdAt == 写入值");
        Check(goal.get_int64("updatedAt", -1) == t0, "A2h updatedAt == 写入值");
        // 硬指标：activation 绝不出现在投影里。
        Check(goal.find("activation") == nullptr,
              "A2i 投影**不含** activation（进程内状态永不落盘，types.ts:104-105）");
        if (goal.find("goal") != nullptr) {
          Check(goal.find("goal")->find("activation") == nullptr,
                "A2j 内层快照也不含 activation");
        }
      }
    }

    // A3 轮次账本：goal 来源的 user/message 推进 roundsStarted。
    {
      dsh::EventFolder folder("session-probe", t0);
      Feed(&folder, {
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-b", 1, "跑三轮", "active", 10), 0, t0, t0)),
          GoalRound("goal-b", 1, 1, 1, t0 + 10),
          GoalRound("goal-b", 1, 2, 2, t0 + 20),
      });
      Json goal;
      Check(GoalProjectionOf(folder.summary(), &goal), "A3 有 goal 键");
      Check(goal.is_object() && goal.get_int64("roundsStarted", -1) == 2,
            "A3b 两轮 goal 消息后 roundsStarted == 2（实测 " +
                std::to_string(goal.get_int64("roundsStarted", -1)) + "）");
      Check(goal.get_int64("updatedAt", -1) == t0,
            "A3c updatedAt 仍是最新 mutation 的 updatedAt（轮次不改它）");
    }

    // A3d 旧内核的 data.message 包裹形态也必须被识别（MessageOf 与 goal_fold.cc
    // 的 UserMessageOf 判定同构，两处任一处漏掉都会让轮次账本少一格）。
    {
      dsh::EventFolder folder("session-probe", t0);
      Json round = GoalRound("goal-h", 1, 1, 1, t0 + 10);
      Json wrapped(JsonObject{});
      wrapped["message"] = *round.find("data");
      Feed(&folder, {
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-h", 1, "包裹形态", "active", 10), 0, t0, t0)),
          Event("user/message", 1, t0 + 10, std::move(wrapped)),
      });
      Json goal;
      Check(GoalProjectionOf(folder.summary(), &goal), "A3d 有 goal 键");
      Check(goal.is_object() && goal.get_int64("roundsStarted", -1) == 1,
            "A3e data.message 包裹形态的 goal 轮次也被计入（roundsStarted == 1）");
    }

    // A4 普通 human user/message 不推进轮次（不能把人类提问算成 goal 轮次）。
    {
      dsh::EventFolder folder("session-probe", t0);
      Json human(JsonObject{});
      human["role"] = Json(std::string("user"));
      JsonArray content;
      Json block(JsonObject{});
      block["type"] = Json(std::string("text"));
      block["text"] = Json(std::string("普通提问"));
      content.push_back(std::move(block));
      human["content"] = Json(std::move(content));
      human["source"] = Obj({{"kind", Json(std::string("user"))}});
      Feed(&folder, {
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-c", 1, "验收", "active", 10), 0, t0, t0)),
          Event("user/message", 1, t0 + 5, Json(human)),
      });
      Json goal;
      Check(GoalProjectionOf(folder.summary(), &goal), "A4 有 goal 键");
      Check(goal.is_object() && goal.get_int64("roundsStarted", -1) == 0,
            "A4b 人类 user/message 不推进 roundsStarted");
    }

    // A5 clear：投影回到 null（墓碑是「没有目标」，不是「目标还在但已清空」）。
    {
      dsh::EventFolder folder("session-probe", t0);
      Feed(&folder, {
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-d", 1, "会被清掉", "active", 10), 0, t0, t0)),
          Event("goal/change", 1, t0 + 100, ClearChange("goal-d", 2, t0 + 100)),
      });
      Json goal;
      Check(GoalProjectionOf(folder.summary(), &goal), "A5 clear 后 goal 键仍在");
      Check(goal.is_null(), "A5b clear 后投影值是 null（原版墓碑语义）");
      Check(!folder.goal_fold().has_goal && folder.goal_fold().saw_change,
            "A5c goal_fold() 反映同一次折叠：has_goal=false 但 saw_change=true");
    }

    // A6 严格拒绝：折叠失败时**保留上一个合法值**（原版 applyGoalProjection 同样
    // 停在最后一个合法值、把原因记进 failure，不把当前目标清空）。
    {
      dsh::EventFolder folder("session-probe", t0);
      Feed(&folder, {
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-e", 1, "严格校验", "active", 10), 0, t0, t0)),
          // 非法：pause 把 objective 改了（fold.ts:186-190 拒绝）。
          Event("goal/change", 1, t0 + 10,
                Change("pause", Snapshot("goal-e", 2, "偷偷改掉的目标", "paused", 10), 0, t0,
                       t0 + 10)),
      });
      const Json summary = folder.summary();
      Json goal;
      Check(GoalProjectionOf(summary, &goal), "A6 折叠失败后 goal 键仍在（不整行失败）");
      Check(goal.is_object() && goal.find("goal") != nullptr &&
                goal.find("goal")->is_object() &&
                goal.find("goal")->get_string("objective") == "严格校验" &&
                goal.find("goal")->get_int64("revision", 0) == 1,
            "A6b 投影停在**上一个合法值**（objective 未被污染的 revision-1 值）");
      Check(goal.find("goal")->get_string("phase") == "active",
            "A6c phase 仍是 active（非法 pause 没生效）");
      Check(!folder.goal_failure().empty(), "A6d 折叠器记录了首个失败原因（诊断用）");
      if (!folder.goal_failure().empty()) {
        std::printf("      失败原因: %s\n", folder.goal_failure().c_str());
      }
    }

    // A6e 冻结语义：首个失败之后，后续**合法**事件也不再前进
    // （原版 applyGoalProjection 第一句 state.failure !== null 就直接 return state）。
    {
      dsh::EventFolder folder("session-probe", t0);
      Feed(&folder, {
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-g", 1, "冻结", "active", 10), 0, t0, t0)),
          // 失败：revision 跳号。
          Event("goal/change", 1, t0 + 10,
                Change("pause", Snapshot("goal-g", 5, "冻结", "paused", 10), 0, t0, t0 + 10)),
          // 之后一条**合法**的 pause（revision 2）也不该生效。
          Event("goal/change", 2, t0 + 20,
                Change("pause", Snapshot("goal-g", 2, "冻结", "paused", 10), 0, t0, t0 + 20)),
      });
      Json goal;
      Check(GoalProjectionOf(folder.summary(), &goal), "A6e 有 goal 键");
      Check(goal.is_object() && goal.find("goal") != nullptr &&
                goal.find("goal")->get_string("phase") == "active" &&
                goal.find("goal")->get_int64("revision", 0) == 1,
            "A6f 首个失败后永久冻结：后续合法 pause 不生效（仍是 active/revision 1）");
    }

    // A7 goal/change 不带 surfaceOp（非表面事件），且不影响折叠器其他项。
    {
      dsh::EventFolder folder("session-probe", t0);
      dsh::SessionEvent ev;
      dsh::SessionEventFromJson(
          Event("goal/change", 0, t0,
                Change("create", Snapshot("goal-f", 1, "共存", "active", 10), 0, t0, t0)),
          &ev);
      folder.Apply(ev);
      Json title;
      Check(dsh::Json::Parse("{\"title\":\"标题\"}", &title).ok(), "A7 fixture 可解析");
      dsh::SessionEvent title_ev;
      dsh::SessionEventFromJson(
          Event("session/title", 1, t0 + 1, Json(title)), &title_ev);
      folder.Apply(title_ev);
      const Json summary = folder.summary();
      const std::vector<std::string> keys =
          KeysOf(*summary.find("projections")->find("values"));
      Check(JoinKeys(keys) == "title,goal",
            "A7b 有标题时 values 是 title,goal 两键（实测 " + JoinKeys(keys) + "）");
      Json goal;
      Check(GoalProjectionOf(summary, &goal) && goal.is_object(),
            "A7c 标题事件不影响 goal 投影");
      Check(summary.get_int64("updatedAt", -1) == t0,
            "A7d updatedAt 仍是 createdAt（goal 事件不刷新列表活跃时间）");
    }
  }

  // ============================================================ 端到端
  std::printf("\n[B] 端到端：goals/create -> session/list 的 projections.values.goal\n");
  const std::string home = "/data/local/tmp/task93_goal_projection_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.launch_token = "probe-token-task93";
  cfg.default_workspace_root = home + "/workspace";
  // 不给模型网关：本探针只测目标投影，不需要真的发请求。
  dsh::Engine engine(cfg);
  const dsh::Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-task93", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "B0 凭据交换拿到 cookie");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
    body += method;
    body += "\",\"payload\":{\"args\":";
    body += args;
    body += "}}";
    std::string response;
    const dsh::Status st = engine.HandleHttp("POST", "/api/" + method, cookie, body, &response);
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
  auto ok_of = [](const Json& resp) -> bool {
    const Json* result = resp.find("result");
    return result != nullptr && result->get_bool("ok", false);
  };
  auto list_row = [&](const std::string& sid) -> Json {
    const Json list = value_of(rpc("session/list", "{\"_request\":{}}"));
    const Json* items = list.find("items");
    if (items == nullptr || !items->is_array()) return Json();
    for (const Json& item : items->array()) {
      if (item.get_string("sessionId") == sid) return item;
    }
    return Json();
  };

  const Json created = value_of(rpc("session/create", "{\"request\":{}}"));
  const std::string sid = created.get_string("sessionId");
  Check(!sid.empty(), "B1 session/create 成功（" + sid + "）");

  // 造非空白会话：发一条 prompt（网关没配，会立刻失败并写 turn/end，
  // 但 user/message 已落盘 —— 列表只需要「非空白」）。
  {
    JsonArray content;
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("hello"));
    content.push_back(std::move(block));
    JsonObject req;
    req.emplace_back("sessionId", Json(sid));
    req.emplace_back("content", Json(std::move(content)));
    JsonObject args;
    args.emplace_back("request", Json(JsonObject(std::move(req))));
    (void)rpc("session/prompt", Json(JsonObject(std::move(args))).dump());
    std::this_thread::sleep_for(std::chrono::milliseconds(400));
  }
  {
    const Json row = list_row(sid);
    Check(!row.is_null(), "B2 会话出现在 session/list 里");
    Json goal;
    const bool present = GoalProjectionOf(row, &goal);
    Check(present, "B2b 列表行 projections.values 里有 goal 键（修复前没有）");
    Check(goal.is_null(), "B2c 还没设目标时值是 null");
  }

  // goals/create -> 列表投影必须跟着变。
  {
    JsonObject req;
    req.emplace_back("sessionId", Json(sid));
    req.emplace_back("objective", Json(std::string("让 goal 投影出现在列表里")));
    req.emplace_back("maxGoalRounds", Json(std::int64_t{7}));
    JsonObject args;
    args.emplace_back("request", Json(JsonObject(std::move(req))));
    const Json resp = rpc("goals/create", Json(JsonObject(std::move(args))).dump());
    Check(ok_of(resp), "B3 goals/create 成功");
    const Json view = value_of(resp);
    const Json* created_goal = view.find("goal");
    Check(created_goal != nullptr && created_goal->is_object(), "B3b goals/create 回 GoalView");
    if (created_goal == nullptr || !created_goal->is_object()) {
      std::printf("      value=%s\n", view.dump().c_str());
    }
  }

  const Json row = list_row(sid);
  Check(!row.is_null(), "B4 列表行仍在");
  {
    std::printf("      列表行: %s\n", row.dump().c_str());
    Json goal;
    Check(GoalProjectionOf(row, &goal), "B4b 列表行有 goal 投影");
    if (goal.is_object()) {
      const std::vector<std::string> keys = KeysOf(goal);
      Check(JoinKeys(keys) == "goal,roundsStarted,createdAt,updatedAt",
            "B4c 投影恰好四字段（实测 " + JoinKeys(keys) + "）");
      Check(goal.find("activation") == nullptr, "B4d 投影不含 activation");
      const Json* snap = goal.find("goal");
      Check(snap != nullptr && snap->is_object(), "B4e 投影.goal 是对象");
      if (snap != nullptr && snap->is_object()) {
        Check(snap->get_string("objective") == "让 goal 投影出现在列表里",
              "B4f objective 与 create 时一致");
        Check(snap->get_int64("maxGoalRounds", 0) == 7, "B4g maxGoalRounds == 7");
        Check(snap->get_string("phase") == "active", "B4h phase == active");
        Check(snap->get_int64("revision", 0) == 1, "B4i revision == 1");
        Check(!snap->get_string("id").empty(), "B4j goal.id 非空");
        Check(snap->find("blockedReason") == nullptr,
              "B4k active 目标不带 blockedReason（原版可选字段缺省即省略）");
      }
      Check(goal.get_int64("roundsStarted", -1) == 0, "B4l roundsStarted == 0");
      Check(goal.get_int64("createdAt", 0) > 0, "B4m createdAt 为正");
      Check(goal.get_int64("updatedAt", 0) >= goal.get_int64("createdAt", 0),
            "B4n updatedAt >= createdAt（原版 GoalProjectionState 的校验）");
    }

    // B5 goals/get 的 GoalView 与列表投影必须一致（去掉 activation 后逐字段相同）。
    JsonObject get_args;
    get_args.emplace_back("sessionId", Json(sid));
    const Json view_resp = rpc("goals/get", Json(JsonObject(std::move(get_args))).dump());
    const Json view = value_of(view_resp);
    const Json* view_goal = view.find("goal");
    Check(view_goal != nullptr && view_goal->is_object(), "B5 goals/get 回 GoalView");
    if (view_goal != nullptr && view_goal->is_object()) {
      Check(view_goal->find("activation") != nullptr,
            "B5b GoalView 带 activation（端点视图，与投影不同）");
      for (const char* field : {"id", "revision", "objective", "phase", "maxGoalRounds"}) {
        const Json* a = goal.find("goal") == nullptr ? nullptr : goal.find("goal")->find(field);
        const Json* b = view_goal->find(field);
        Check(a != nullptr && b != nullptr && a->dump() == b->dump(),
              std::string("B5c GoalView.") + field + " 与投影.goal." + field + " 逐字相同");
      }
      Check(goal.get_int64("roundsStarted", -1) ==
                view_goal->get_int64("roundsStarted", -2),
            "B5d roundsStarted 与 GoalView 一致");
      Check(goal.get_int64("createdAt", -1) == view_goal->get_int64("createdAt", -2) &&
                goal.get_int64("updatedAt", -1) == view_goal->get_int64("updatedAt", -2),
            "B5e createdAt/updatedAt 与 GoalView 一致");
    }
  }

  // B6 pause 后列表投影跟着变（折叠是逐条维护的，不是只在 create 时算一次）。
  {
    JsonObject req;
    req.emplace_back("sessionId", Json(sid));
    JsonObject args;
    args.emplace_back("request", Json(JsonObject(std::move(req))));
    const Json resp = rpc("goals/pause", Json(JsonObject(std::move(args))).dump());
    Check(ok_of(resp), "B6 goals/pause 成功");
    const Json paused_row = list_row(sid);
    Json goal;
    Check(GoalProjectionOf(paused_row, &goal) && goal.is_object(), "B6b 列表仍有 goal 投影");
    if (goal.is_object() && goal.find("goal") != nullptr) {
      Check(goal.find("goal")->get_string("phase") == "paused", "B6c phase == paused");
      Check(goal.find("goal")->get_int64("revision", 0) == 2, "B6d revision == 2");
    }
  }

  // B7 clear 后列表投影回 null。
  {
    JsonObject req;
    req.emplace_back("sessionId", Json(sid));
    JsonObject args;
    args.emplace_back("request", Json(JsonObject(std::move(req))));
    const Json resp = rpc("goals/clear", Json(JsonObject(std::move(args))).dump());
    Check(ok_of(resp), "B7 goals/clear 成功");
    const Json cleared_row = list_row(sid);
    Json goal;
    Check(GoalProjectionOf(cleared_row, &goal), "B7b clear 后列表仍有 goal 键");
    Check(goal.is_null(), "B7c clear 后列表投影值是 null");
  }

  // 再 create 一次，留给 [C] 重启验证。
  {
    JsonObject req;
    req.emplace_back("sessionId", Json(sid));
    req.emplace_back("objective", Json(std::string("重启后仍能看到")));
    req.emplace_back("maxGoalRounds", Json(std::int64_t{3}));
    JsonObject args;
    args.emplace_back("request", Json(JsonObject(std::move(req))));
    Check(ok_of(rpc("goals/create", Json(JsonObject(std::move(args))).dump())),
          "B8 clear 后再 create 成功");
  }

  // 确认目标事件真的落盘了（[C] 重启的前提）。
  {
    std::string path;
    const fs::path root = fs::path(home) / "sessions";
    for (fs::directory_iterator it(root, ec), end; !ec && it != end; it.increment(ec)) {
      std::error_code inner;
      if (!it->is_directory(inner)) continue;
      const fs::path candidate = it->path() / (sid + ".jsonl");
      if (fs::exists(candidate, inner)) path = candidate.string();
    }
    Check(!path.empty(), "B9 会话日志已落盘");
    const std::string text = ReadWholeFile(path);
    Check(text.find("\"goal/change\"") != std::string::npos,
          "B9b 日志里确有 goal/change 事件（" + std::to_string(text.size()) + " 字节）");
    Check(text.find("\"activation\"") == std::string::npos,
          "B9c 日志里**没有** activation（永不落盘，types.ts:97-99）");
  }

  engine.Stop();

  // ============================================================ C 重启
  std::printf("\n[C] 重启：从磁盘日志重放后列表投影仍在\n");
  {
    dsh::Engine engine2(cfg);
    const dsh::Status started2 = engine2.Start();
    Check(started2.ok(), "C0 重启成功");
    if (started2.ok()) {
      std::string cookie2;
      {
        std::string resp;
        (void)engine2.HandleHttp("GET", "/?token=probe-token-task93", "", "", &resp);
        const std::size_t at = resp.find("dsh-auth-");
        if (at != std::string::npos) {
          const std::size_t end = resp.find("\r\n", at);
          cookie2 = resp.substr(at, end - at);
        }
      }
      auto rpc2 = [&](const std::string& method, const std::string& args) -> Json {
        std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
        body += method;
        body += "\",\"payload\":{\"args\":";
        body += args;
        body += "}}";
        std::string response;
        const dsh::Status st =
            engine2.HandleHttp("POST", "/api/" + method, cookie2, body, &response);
        if (!st.ok()) return Json();
        const std::size_t head = response.find("\r\n\r\n");
        Json out;
        if (head == std::string::npos) return out;
        if (!dsh::Json::Parse(response.substr(head + 4), &out).ok()) return out;
        return out;
      };
      const Json list = value_of(rpc2("session/list", "{\"_request\":{}}"));
      const Json* items = list.find("items");
      Json row2;
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          if (item.get_string("sessionId") == sid) row2 = item;
        }
      }
      Check(!row2.is_null(), "C1 重启后会话仍在列表里");
      Json goal;
      Check(GoalProjectionOf(row2, &goal), "C1b 重启后列表行仍有 goal 投影");
      if (goal.is_object() && goal.find("goal") != nullptr) {
        Check(goal.find("goal")->get_string("objective") == "重启后仍能看到",
              "C1c 目标是重启前那一条（objective 一致）");
        Check(goal.find("goal")->get_int64("revision", 0) == 1,
              "C1d 新目标的 revision == 1（clear 后重新 create）");
        Check(goal.find("activation") == nullptr, "C1e 投影仍不含 activation");
        Check(goal.find("goal")->get_int64("maxGoalRounds", 0) == 3,
              "C1f maxGoalRounds 从日志读回 == 3");
      } else {
        Check(false, "C1c/C1d/C1e/C1f 重启后应能从日志折出目标（实测 goal=" +
                         goal.dump() + "）");
      }
      // 折叠失败不应发生：走 goals/get 确认没有严格重放错误。
      JsonObject get_args;
      get_args.emplace_back("sessionId", Json(sid));
      const Json get_resp = rpc2("goals/get", Json(JsonObject(std::move(get_args))).dump());
      Check(ok_of(get_resp), "C2 重启后 goals/get 成功（严格折叠无失败）");
      engine2.Stop();
    }
  }

  // ============================================================ D 旧日志兼容
  std::printf("\n[D] 旧日志（goal 事件上线之前）：列表照常出、goal 为 null\n");
  {
    const std::string legacy_sid = "session-legacy-nogoal";
    const fs::path dir = fs::path(home) / "sessions" / ("--" + dsh::SessionStore::SanitizeCwd(home) + "--");
    fs::create_directories(dir, ec);
    std::string text;
    text += "{\"type\":\"turn/start\",\"seq\":0,\"time\":1000,\"data\":{\"turn\":1}}\n";
    text += "{\"type\":\"user/message\",\"seq\":1,\"time\":1002,\"surfaceOp\":\"append\","
            "\"data\":{\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\","
            "\"text\":\"旧会话\"}]},\"source\":{\"kind\":\"user\"}}}\n";
    text += "{\"type\":\"turn/end\",\"seq\":2,\"time\":1007,\"data\":{\"turn\":1,"
            "\"reason\":{\"kind\":\"stop\"}}}\n";
    std::ofstream out((dir / (legacy_sid + ".jsonl")), std::ios::binary | std::ios::trunc);
    out << text;
    out.close();

    dsh::Engine engine3(cfg);
    const dsh::Status started3 = engine3.Start();
    Check(started3.ok(), "D0 含旧日志的引擎启动成功");
    if (started3.ok()) {
      std::string cookie3;
      {
        std::string resp;
        (void)engine3.HandleHttp("GET", "/?token=probe-token-task93", "", "", &resp);
        const std::size_t at = resp.find("dsh-auth-");
        if (at != std::string::npos) {
          const std::size_t end = resp.find("\r\n", at);
          cookie3 = resp.substr(at, end - at);
        }
      }
      std::string response;
      (void)engine3.HandleHttp(
          "POST", "/api/session/list", cookie3,
          "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"session/list\","
          "\"payload\":{\"args\":{\"_request\":{}}}}",
          &response);
      const std::size_t head = response.find("\r\n\r\n");
      Json out_resp;
      if (head != std::string::npos) (void)dsh::Json::Parse(response.substr(head + 4), &out_resp);
      const Json* result = out_resp.find("result");
      const Json* value = (result == nullptr) ? nullptr : result->find("value");
      const Json* items = (value == nullptr) ? nullptr : value->find("items");
      Json row3;
      if (items != nullptr && items->is_array()) {
        for (const Json& item : items->array()) {
          if (item.get_string("sessionId") == legacy_sid) row3 = item;
        }
      }
      Check(!row3.is_null(), "D1 旧会话仍出现在列表里（兼容性底线）");
      Json goal;
      Check(GoalProjectionOf(row3, &goal), "D1b 旧会话也有 goal 键（不是省略）");
      Check(goal.is_null(), "D1c 旧会话 goal 投影是 null");
      engine3.Stop();
    }
  }

  // ============================================================ E 开销
  // EventFolder::Apply 在 LoadSessions 里对**全部会话的全部历史**重放一遍，
  // 所以新增的 goal 投影折叠必须是「无目标会话近似零成本」，否则 App 启动会变慢。
  // 这里实测两种负载的单事件耗时（真机 x86_64，-O2）。
  std::printf("\n[E] 开销实测：goal 投影折叠对无目标会话的增量\n");
  {
    using Clock = std::chrono::steady_clock;
    constexpr int kEvents = 20000;
    const std::int64_t t0 = 1700000000000LL;  // [A] 的 t0 是块内局部变量，这里另取一个
    // E1 典型无目标会话：user/assistant 事件各半，source.kind 全是 user。
    std::vector<Json> plain;
    plain.reserve(kEvents);
    for (int i = 0; i < kEvents; ++i) {
      if (i % 2 == 0) {
        JsonObject message;
        message.emplace_back("role", Json(std::string("user")));
        message.emplace_back("source", Obj({{"kind", Json(std::string("user"))}}));
        plain.push_back(Event("user/message", i, t0 + i, Json(JsonObject(std::move(message)))));
      } else {
        plain.push_back(Event("assistant/message", i, t0 + i, Json(JsonObject{})));
      }
    }
    const auto t_begin = Clock::now();
    dsh::EventFolder folder("session-perf", t0);
    Feed(&folder, plain);
    const auto t_end = Clock::now();
    const double ns =
        std::chrono::duration<double, std::nano>(t_end - t_begin).count() / kEvents;
    std::printf("      E1 无目标会话 %d 条事件：%.0f ns/事件（EventFolder::Apply 全量成本），"
                "cursor=%lld，goal=%s\n", kEvents, ns,
                static_cast<long long>(folder.cursor()),
                folder.summary().find("projections")->find("values")->find("goal")->dump().c_str());
    Check(ns < 5000.0, "E1b 无目标会话单事件折叠 < 5us（实测 " +
                           std::to_string(static_cast<long long>(ns)) + " ns）");
    Check(folder.summary().find("projections")->find("values")->find("goal")->is_null(),
          "E1c 无目标会话折叠完 goal 仍是 null");

    // E3 增量测量：把同一批 user/message 的 source.kind 从 user 改成 goal。
    // 这样事件形状完全相同、只多走「构造 wire Json + 调用 ApplyGoalEventToFold」
    // 那条快路径（日志里没有 goal/change，goal_fold 的偏差 D2 会忽略它）。
    // E3 - E1 就是**这条快路径的真实开销**，也就是本项目在启动重放时多付的钱。
    std::vector<Json> goal_kind_only;
    goal_kind_only.reserve(kEvents);
    for (int i = 0; i < kEvents; ++i) {
      if (i % 2 == 0) {
        JsonObject message;
        message.emplace_back("role", Json(std::string("user")));
        message.emplace_back("source", Obj({{"kind", Json(std::string("goal"))}}));
        goal_kind_only.push_back(
            Event("user/message", i, t0 + i, Json(JsonObject(std::move(message)))));
      } else {
        goal_kind_only.push_back(Event("assistant/message", i, t0 + i, Json(JsonObject{})));
      }
    }
    const auto f_begin = Clock::now();
    dsh::EventFolder kfolder("session-perf", t0);
    Feed(&kfolder, goal_kind_only);
    const auto f_end = Clock::now();
    const double fns =
        std::chrono::duration<double, std::nano>(f_end - f_begin).count() / kEvents;
    std::printf("      E3 同形状但 source.kind=goal（走 goal 快路径）：%.0f ns/事件，"
                "增量 %+.0f ns/事件\n", fns, fns - ns);
    Check(fns < 5000.0, "E3b source.kind=goal 的单事件折叠仍 < 5us（实测 " +
                            std::to_string(static_cast<long long>(fns)) + " ns）");
    Check(kfolder.goal_fold().saw_change == false &&
              kfolder.summary().find("projections")->find("values")->find("goal")->is_null(),
          "E3c 没有 goal/change 时 goal 仍是 null（偏差 D2 的忽略路径）");

    // E2 goal 来源的轮次消息（最贵路径：要构造 wire Json 再走严格校验）。
    std::vector<Json> goal_events;
    goal_events.push_back(Event("goal/change", 0, t0,
                                Change("create", Snapshot("goal-perf", 1, "性能", "active",
                                             kEvents + 1),
                                       0, t0, t0)));
    for (int i = 1; i <= kEvents; ++i) {
      goal_events.push_back(GoalRound("goal-perf", 1, i, i, t0 + i));
    }
    const auto g_begin = Clock::now();
    dsh::EventFolder gfolder("session-perf", t0);
    Feed(&gfolder, goal_events);
    const auto g_end = Clock::now();
    const double gns =
        std::chrono::duration<double, std::nano>(g_end - g_begin).count() / kEvents;
    std::printf("      E2 goal 轮次会话 %d 条事件：%.0f ns/事件，roundsStarted=%lld\n", kEvents,
                gns, static_cast<long long>(gfolder.goal_fold().rounds_started));
    Check(gfolder.goal_fold().rounds_started == kEvents,
          "E2b " + std::to_string(kEvents) + " 轮全部计入（严格校验逐条通过）");
    Check(gfolder.goal_failure().empty(), "E2c 无折叠失败");
    Check(gns < 100000.0, "E2d goal 轮次单事件折叠 < 100us（实测 " +
                              std::to_string(static_cast<long long>(gns)) + " ns）");
  }

  std::printf("\n== 失败数 %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
