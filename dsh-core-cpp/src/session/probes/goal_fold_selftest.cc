// goal_fold 自测（真机 NDK x86_64 跑，验证折叠语义与 wire 形状）。
#include <cstdio>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/session/goal_fold.h"

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;
using dsh::GoalFoldState;

namespace {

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

Json Event(const char* type, std::int64_t seq, Json data) {
  JsonObject e;
  e.emplace_back("type", Json(std::string(type)));
  e.emplace_back("seq", Json(seq));
  e.emplace_back("time", Json(static_cast<std::int64_t>(1700000000000LL + seq)));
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

Json GoalMessage(std::int64_t seq, const char* goal_id, std::int64_t revision,
                 std::int64_t round) {
  JsonObject source;
  source.emplace_back("kind", Json(std::string("goal")));
  source.emplace_back("goalId", Json(std::string(goal_id)));
  source.emplace_back("revision", Json(revision));
  source.emplace_back("round", Json(round));
  JsonArray content;
  JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(std::string("continue")));
  content.push_back(Json(JsonObject(std::move(block))));
  JsonObject message;
  message.emplace_back("id", Json(std::string("user-goal-") + std::to_string(round)));
  message.emplace_back("role", Json(std::string("user")));
  message.emplace_back("content", Json(std::move(content)));
  message.emplace_back("source", Json(JsonObject(std::move(source))));
  return Event("user/message", seq, Json(JsonObject(std::move(message))));
}

}  // namespace

int main() {
  const std::int64_t T0 = 1700000000000LL;

  // ---------------------------------------------------------------- 场景 1
  std::printf("\n[1] 完整生命周期：create -> edit -> pause -> resume -> complete -> clear\n");
  {
    std::vector<Json> events;
    events.push_back(Event("goal/change", 0,
        Change("create", Snapshot("goal-a", 1, "ship it", "active", 5), 0, T0, T0)));
    // objective 未 trim 的情况不该被 create 放行（模拟坏载荷）
    std::vector<Json> bad_create = {Event("goal/change", 0,
        Change("create", Snapshot("goal-b", 1, "ship it", "active", 5), 0, T0, T0))};
    (void)bad_create;
    events.push_back(Event("goal/change", 1,
        Change("edit", Snapshot("goal-a", 2, "ship it well", "active", 7), 0, T0, T0 + 10)));
    events.push_back(Event("goal/change", 2,
        Change("pause", Snapshot("goal-a", 3, "ship it well", "paused", 7), 0, T0, T0 + 20)));
    events.push_back(Event("goal/change", 3,
        Change("resume", Snapshot("goal-a", 4, "ship it well", "active", 7), 0, T0, T0 + 30)));
    events.push_back(GoalMessage(4, "goal-a", 4, 1));
    events.push_back(Event("turn/start", 5, Obj({{"turn", Json(static_cast<std::int64_t>(1))}})));
    events.push_back(Event("goal/change", 6,
        Change("complete", Snapshot("goal-a", 5, "ship it well", "complete", 7), 1, T0, T0 + 40)));

    GoalFoldState state;
    const Status st = dsh::FoldGoalEvents(events, &state);
    Check(st.ok(), "严格折叠成功（create/edit/pause/resume/complete + 1 轮）");
    if (!st.ok()) std::printf("      err=%s\n", st.message().c_str());
    Check(state.has_goal, "折叠出当前目标");
    Check(state.rounds_started == 1, "roundsStarted == 1（只有 goal 来源 user/message 推进）");
    Check(state.goal.get_int64("revision", 0) == 5, "revision 走到 5");
    Check(state.goal.get_string("phase") == "complete", "phase == complete");

    const Json view = dsh::GoalViewOf(state, dsh::GoalActivationOf(state));
    Check(view.get_string("id") == "goal-a", "视图 id");
    Check(view.get_int64("maxGoalRounds", 0) == 7, "视图 maxGoalRounds=7（edit 改过）");
    Check(view.get_string("activation") == "disarmed", "complete 后 activation=disarmed");
    Check(view.get_int64("createdAt", -1) == T0, "视图 createdAt 保留");

    // clear 墓碑
    events.push_back(Event("goal/change", 7, ClearChange("goal-a", 6, T0 + 50)));
    GoalFoldState cleared;
    const Status st2 = dsh::FoldGoalEvents(events, &cleared);
    Check(st2.ok(), "clear 墓碑折叠成功");
    Check(!cleared.has_goal, "clear 之后没有当前目标");
    Check(cleared.rounds_started == 0, "clear 把轮次账本清零（fold.ts:283-285）");
    Check(cleared.has_last_ref, "clear 记住 lastRef");
    const Json projection = dsh::GoalProjectionOf(cleared);
    Check(projection.is_null(), "投影值是 null（不是 undefined）");
  }

  // ---------------------------------------------------------------- 场景 2
  std::printf("\n[2] 严格拒绝：坏载荷 / 跳 revision / 改 objective 的 pause\n");
  {
    struct Case {
      const char* what;
      Json change;
    };
    std::vector<Json> base = {
        Event("goal/change", 0,
              Change("create", Snapshot("goal-c", 1, "obj", "active", 4), 0, T0, T0))};
    GoalFoldState s0;
    Check(dsh::FoldGoalEvents(base, &s0).ok(), "基线 create 合法");

    // 2a：revision 跳号（2 -> 4）
    std::vector<Json> a = base;
    a.push_back(Event("goal/change", 1,
        Change("pause", Snapshot("goal-c", 4, "obj", "paused", 4), 0, T0, T0 + 5)));
    GoalFoldState sa;
    const Status ra = dsh::FoldGoalEvents(a, &sa);
    Check(!ra.ok(), "revision 跳号被拒");
    std::printf("      msg=%s\n", ra.message().c_str());

    // 2b：pause 时改了 objective
    std::vector<Json> b = base;
    b.push_back(Event("goal/change", 1,
        Change("pause", Snapshot("goal-c", 2, "obj-changed", "paused", 4), 0, T0, T0 + 5)));
    GoalFoldState sb;
    Check(!dsh::FoldGoalEvents(b, &sb).ok(), "pause 改 objective 被拒");

    // 2c：create 时 objective 带首尾空格
    std::vector<Json> c = {Event("goal/change", 0,
        Change("create", Snapshot("goal-d", 1, " obj ", "active", 4), 0, T0, T0))};
    GoalFoldState sc;
    Check(!dsh::FoldGoalEvents(c, &sc).ok(), "未 trim 的 objective 被拒");

    // 2d：payload 多一个字段
    Json dirty = Change("create", Snapshot("goal-e", 1, "obj", "active", 4), 0, T0, T0);
    dirty["extra"] = Json(static_cast<std::int64_t>(1));
    std::vector<Json> d = {Event("goal/change", 0, dirty)};
    GoalFoldState sd;
    Check(!dsh::FoldGoalEvents(d, &sd).ok(), "多余字段被拒（恰好这些键才是合法载荷）");

    // 2e：未知 version
    Json v2 = Change("create", Snapshot("goal-f", 1, "obj", "active", 4), 0, T0, T0);
    v2["version"] = Json(static_cast<std::int64_t>(2));
    std::vector<Json> e = {Event("goal/change", 0, v2)};
    GoalFoldState se;
    Check(!dsh::FoldGoalEvents(e, &se).ok(), "v2 载荷被拒");
  }

  // ---------------------------------------------------------------- 场景 3
  std::printf("\n[3] 迁移兼容：基线 create（revision>1 / roundsStarted>0）\n");
  {
    std::vector<Json> events = {Event("goal/change", 0,
        Change("create", Snapshot("goal-legacy", 4, "legacy objective", "paused", 256), 12,
               T0, T0 + 99))};
    GoalFoldState state;
    const Status st = dsh::FoldGoalEvents(events, &state);
    Check(st.ok(), "旧 goals.json 基线（revision=4, rounds=12）可作为 create 迁入");
    Check(state.rounds_started == 12, "roundsStarted 保留 12");
    const Json view = dsh::GoalViewOf(state, dsh::GoalActivationOf(state));
    Check(view.get_string("phase") == "paused", "paused 保留");
    Check(view.get_string("activation") == "disarmed", "paused -> disarmed");
  }

  // ---------------------------------------------------------------- 场景 4
  std::printf("\n[4] 旧日志兼容：goal/change 之前的 goal 续跑消息被忽略\n");
  {
    std::vector<Json> events;
    events.push_back(GoalMessage(0, "goal-old", 1, 1));  // 旧内核写的，无 change
    events.push_back(GoalMessage(1, "goal-old", 1, 2));
    GoalFoldState state;
    const Status st = dsh::FoldGoalEvents(events, &state);
    Check(st.ok(), "无变更记录的旧续跑消息不污染折叠");
    Check(!state.has_goal && state.rounds_started == 0, "折叠结果仍是「没有目标」");
  }

  // ---------------------------------------------------------------- 场景 5
  std::printf("\n[5] 轮次账本严格性：跳号 / 超上限 / revision 不匹配\n");
  {
    std::vector<Json> base = {Event("goal/change", 0,
        Change("create", Snapshot("goal-r", 1, "obj", "active", 2), 0, T0, T0))};

    std::vector<Json> a = base;
    a.push_back(GoalMessage(1, "goal-r", 1, 2));  // 应该先跑 round 1
    GoalFoldState sa;
    Check(!dsh::FoldGoalEvents(a, &sa).ok(), "跳号 round（1 -> 2）被拒");

    std::vector<Json> b = base;
    b.push_back(GoalMessage(1, "goal-r", 2, 1));  // revision 不匹配
    GoalFoldState sb;
    Check(!dsh::FoldGoalEvents(b, &sb).ok(), "revision 不匹配被拒");

    std::vector<Json> c = base;
    c.push_back(GoalMessage(1, "goal-r", 1, 1));
    c.push_back(GoalMessage(2, "goal-r", 1, 2));
    c.push_back(GoalMessage(3, "goal-r", 1, 3));  // 超 maxGoalRounds=2
    GoalFoldState sc;
    const Status rc = dsh::FoldGoalEvents(c, &sc);
    Check(!rc.ok(), "超过 maxGoalRounds 的轮次被拒");
    std::printf("      msg=%s\n", rc.message().c_str());

    std::vector<Json> d = base;
    d.push_back(GoalMessage(1, "goal-r", 1, 1));
    d.push_back(GoalMessage(2, "goal-r", 1, 2));
    GoalFoldState sd;
    const Status rd = dsh::FoldGoalEvents(d, &sd);
    Check(rd.ok() && sd.rounds_started == 2, "恰好跑满 2 轮合法");
  }

  // ---------------------------------------------------------------- 场景 6
  std::printf("\n[6] 非目标事件被忽略（turn/step/tool 等）\n");
  {
    std::vector<Json> events = {
        Event("turn/start", 0, Obj({{"turn", Json(static_cast<std::int64_t>(1))}})),
        Event("goal/change", 1,
              Change("create", Snapshot("goal-x", 1, "obj", "active", 3), 0, T0, T0)),
        Event("tool/call", 2, Obj({{"callId", Json(std::string("c1"))}})),
        Event("turn/end", 3, Obj({{"reason", Obj({{"kind", Json(std::string("stop"))}})}})),
    };
    GoalFoldState state;
    Check(dsh::FoldGoalEvents(events, &state).ok(), "混合事件流折叠成功");
    Check(state.has_goal, "目标仍在");
    Check(state.rounds_started == 0, "非目标事件不推进轮次");
  }

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
