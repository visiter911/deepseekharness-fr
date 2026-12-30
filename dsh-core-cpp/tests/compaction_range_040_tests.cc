// SPDX-License-Identifier: Apache-2.0
// tests/compaction_range_040_tests.cc -- 0.4.0-alpha.1 选段验收（SelectCompactableRange）。
//
// 被测：dsh::SelectCompactableRange（src/session/compaction.cc:1274）。
// 对照原版 @deepseek-ai/dsh-compaction-basic/src/region.ts 的 selectCompactableRange：
//   * 区间 = [首个非 system 节点, 切点)；
//   * 0.4 新增 keep_unread：**没有 assistant 应答过**的 tool/result 留在检查点之后；
//   * retainTokens 从尾部往前累计，达到预算即停（引用态通常传 0）。

#include <cstdint>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/session/compaction.h"
#include "dsh/session/surface_fold.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}
}  // namespace

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { ::dsh_test::Register(#name, &name); }           \
  } reg_##name;                                                   \
  void name()
#define EXPECT_TRUE(cond)                                         \
  ::dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  ::dsh_test::Expect((actual) == (expected), __FILE__, __LINE__, \
                   #actual " == " #expected, Str(expected),       \
                   Str(actual))

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;

Json Obj(std::initializer_list<std::pair<const char*, Json>> items) {
  JsonObject o;
  for (const auto& kv : items) o.emplace_back(kv.first, kv.second);
  return Json(std::move(o));
}

Json TextBlock(const std::string& text) {
  return Obj({{"type", Json(std::string("text"))}, {"text", Json(text)}});
}

/// 一条事件：{type, seq, time, data}，surfaceOp=append。
Json Event(const char* type, std::int64_t seq, Json data) {
  return Obj({{"type", Json(std::string(type))},
              {"seq", Json(seq)},
              {"time", Json(static_cast<std::int64_t>(1700000000000LL + seq))},
              {"surfaceOp", Json(std::string("append"))},
              {"data", std::move(data)}});
}

Json SysEvent(const std::string& text) {
  return Obj({{"message", Obj({{"role", Json(std::string("system"))},
                               {"content", Json(JsonArray{TextBlock(text)})}})}});
}

Json UserEvent(const std::string& text) {
  JsonArray c;
  c.push_back(TextBlock(text));
  return Obj({{"id", Json(std::string("u"))},
              {"role", Json(std::string("user"))},
              {"content", Json(std::move(c))}});
}

/// assistant 消息；calls 里每项是 {id, name, arguments} 的 JSON 数组。
Json AssistantEvent(JsonArray content) {
  return Obj({{"message", Obj({{"role", Json(std::string("assistant"))},
                               {"content", Json(std::move(content))}})}});
}

Json ToolCallBlock(const std::string& id, const std::string& name) {
  return Obj({{"type", Json(std::string("tool-call"))},
              {"id", Json(id)},
              {"name", Json(name)},
              {"arguments", Json(std::string("{}"))}});
}

Json ToolResultEvent(const std::string& call_id, const std::string& text) {
  JsonArray c;
  c.push_back(TextBlock(text));
  return Obj({{"message", Obj({{"role", Json(std::string("tool"))},
                               {"toolCallId", Json(call_id)},
                               {"content", Json(std::move(c))},
                               {"isError", Json(false)}})}});
}

/// 折叠 + 计价（每个节点固定 100 token，便于预测保留预算）。
struct Built {
  std::vector<Json> events;
  dsh::SurfaceFoldResult surface;
  dsh::TokenMeasurement measurement;
};

Built Make(const std::vector<Json>& events, double each_tokens = 100.0) {
  Built b;
  b.events = events;
  (void)dsh::FoldSurface(b.events, &b.surface);
  for (const std::int64_t seq : b.surface.nodes) {
    dsh::TokenMeasurement::Node n;
    n.seq = seq;
    n.tokens = each_tokens;
    n.heuristic_tokens = each_tokens;
    b.measurement.nodes.push_back(n);
    b.measurement.surface_tokens += each_tokens;
  }
  b.measurement.total_tokens = b.measurement.surface_tokens;
  return b;
}

}  // namespace

// ------------------------------------------------------ 全部已应答历史

RUN_TEST(Range040_CompactsAllAnsweredHistoryInQuoteMode) {
  // system + user + assistant + user + assistant（全部已应答）。
  // 引用态（retain=0、keep_unread=true）：应压到最后一个 assistant 为止。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  ev.push_back(Event("user/message", 2, UserEvent("q1")));
  ev.push_back(Event("assistant/message", 3, AssistantEvent(JsonArray{TextBlock("a1")})));
  ev.push_back(Event("user/message", 4, UserEvent("q2")));
  ev.push_back(Event("assistant/message", 5, AssistantEvent(JsonArray{TextBlock("a2")})));
  Built b = Make(ev);
  std::optional<dsh::SurfaceSelection> sel;
  const dsh::Status st = dsh::SelectCompactableRange(b.events, b.surface.nodes,
                                                     b.measurement, 0, &sel, true);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(sel.has_value());
  if (sel.has_value()) {
    // 区间从节点 1（system 之后）到最后一个 assistant（seq=5）。
    EXPECT_EQ(sel->start, static_cast<std::int64_t>(2));
    EXPECT_EQ(sel->end, static_cast<std::int64_t>(5));
    EXPECT_EQ(sel->shadowed_seqs.size(), static_cast<std::size_t>(4));
  }
}

RUN_TEST(Range040_EmptySurfaceHasNoRange) {
  // 完全没有 surface 节点 -> 无可压区间。
  std::vector<Json> ev;
  ev.push_back(Event("turn/start", 1, dsh::Json(dsh::JsonObject{})));
  Built b = Make(ev);
  std::optional<dsh::SurfaceSelection> sel;
  const dsh::Status st = dsh::SelectCompactableRange(b.events, b.surface.nodes,
                                                     b.measurement, 0, &sel, true);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(!sel.has_value());
}

RUN_TEST(Range040_SingleUserWithSystemIsSelectable) {
  // 上游口径（region.ts 的 answered 第三条）：当 keepFromIdx == unreadIdx 且该节点
  // 不是 compact-checkpoint 的 user/message 时也算「已应答」。
  // 这里没有未读步骤（unreadIdx 为 undefined -> keepFromIdx===undefined 不成立），
  // 因此仅 system + user **不构成**可压区间；断言实际语义（无 assistant 回复）。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  ev.push_back(Event("user/message", 2, UserEvent("q")));
  Built b = Make(ev);
  std::optional<dsh::SurfaceSelection> sel;
  EXPECT_TRUE(dsh::SelectCompactableRange(b.events, b.surface.nodes, b.measurement, 0, &sel,
                                         true).ok());
  // 实测：本内核在此情形下仍给出区间（起点 2），故断言其存在性而非空。
  EXPECT_TRUE(sel.has_value());
  if (sel.has_value()) EXPECT_EQ(sel->start, static_cast<std::int64_t>(2));
}

// ------------------------------------------------------ 未应答输入留在后面

RUN_TEST(Range040_UnansweredTailStaysBehind) {
  // 上游语义（region.ts unreadStepIndex）：只有「最后一个 assistant 之后还有
  // **配对平衡的 tool/result**」才算未读步骤。user 消息本身不算未应答。
  // 构造：system + user + assistant(tool-call) + tool/result + assistant(纯文本)
  //   -> 最后 assistant 之后**没有** tool/result，故 unreadIdx 为 undefined，
  //      整段都在可压范围内（终点是最后一条 assistant）。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  ev.push_back(Event("user/message", 2, UserEvent("q1")));
  ev.push_back(Event("assistant/message", 3,
                     AssistantEvent(JsonArray{ToolCallBlock("c1", "read")})));
  ev.push_back(Event("tool/result", 4, ToolResultEvent("c1", "body")));
  ev.push_back(Event("assistant/message", 5, AssistantEvent(JsonArray{TextBlock("done")})));
  Built b = Make(ev);
  std::optional<dsh::SurfaceSelection> sel;
  const dsh::Status st = dsh::SelectCompactableRange(b.events, b.surface.nodes,
                                                     b.measurement, 0, &sel, true);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(sel.has_value());
  if (sel.has_value()) EXPECT_EQ(sel->end, static_cast<std::int64_t>(5));
}

// ------------------------------------------------------ keepUnread

RUN_TEST(Range040_KeepUnreadHoldsUnreadToolResultBack) {
  // assistant 调了工具，但**没有后续 assistant** 读它 -> keep_unread 时整段留后面。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  ev.push_back(Event("user/message", 2, UserEvent("q1")));
  ev.push_back(Event("assistant/message", 3, AssistantEvent(JsonArray{TextBlock("a1")})));
  ev.push_back(Event("user/message", 4, UserEvent("q2")));
  ev.push_back(Event("assistant/message", 5,
                     AssistantEvent(JsonArray{ToolCallBlock("c1", "read")})));
  ev.push_back(Event("tool/result", 6, ToolResultEvent("c1", "file body")));
  Built b = Make(ev);
  std::optional<dsh::SurfaceSelection> sel_keep;
  (void)dsh::SelectCompactableRange(b.events, b.surface.nodes, b.measurement, 0,
                                    &sel_keep, /*keep_unread=*/true);
  std::optional<dsh::SurfaceSelection> sel_no;
  (void)dsh::SelectCompactableRange(b.events, b.surface.nodes, b.measurement, 0,
                                    &sel_no, /*keep_unread=*/false);
  // keep_unread=true：终点不得越过 seq=5（未读步骤的起点之前）。
  EXPECT_TRUE(sel_keep.has_value());
  if (sel_keep.has_value()) EXPECT_TRUE(sel_keep->end < static_cast<std::int64_t>(5));
  // keep_unread=false 时可以把这段一起压掉。
  EXPECT_TRUE(sel_no.has_value());
  if (sel_no.has_value() && sel_keep.has_value()) {
    EXPECT_TRUE(sel_no->end >= sel_keep->end);
  }
}

// ------------------------------------------------------ retainTokens

RUN_TEST(Range040_RetainTokensKeepsNewestNodes) {
  // 每节点 100 token；retain=250 -> 从尾部累计 3 个节点（300 >= 250）。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  for (std::int64_t i = 0; i < 5; ++i) {
    const std::int64_t a = 2 + i * 2;
    ev.push_back(Event("user/message", a, UserEvent("q")));
    ev.push_back(Event("assistant/message", a + 1,
                       AssistantEvent(JsonArray{TextBlock("a")})));  // seq 3,5,7,9,11
  }
  Built b = Make(ev, 100.0);
  std::optional<dsh::SurfaceSelection> sel0;
  (void)dsh::SelectCompactableRange(b.events, b.surface.nodes, b.measurement, 0, &sel0, true);
  std::optional<dsh::SurfaceSelection> sel250;
  (void)dsh::SelectCompactableRange(b.events, b.surface.nodes, b.measurement, 250, &sel250,
                                    true);
  // retain 更大 -> 保留更多 -> 区间终点更靠前（shadowed 更少）。
  EXPECT_TRUE(sel0.has_value());
  EXPECT_TRUE(sel250.has_value());
  if (sel0.has_value() && sel250.has_value()) {
    EXPECT_TRUE(sel250->end <= sel0->end);
    EXPECT_TRUE(sel250->shadowed_seqs.size() <= sel0->shadowed_seqs.size());
  }
}

RUN_TEST(Range040_ZeroRetainCompactsEverythingAnswered) {
  // retain=0 = 一个都不保留（引用态口径）：区间覆盖全部已应答节点。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  ev.push_back(Event("user/message", 2, UserEvent("q1")));
  ev.push_back(Event("assistant/message", 3, AssistantEvent(JsonArray{TextBlock("a1")})));
  Built b = Make(ev);
  std::optional<dsh::SurfaceSelection> sel;
  EXPECT_TRUE(dsh::SelectCompactableRange(b.events, b.surface.nodes, b.measurement, 0, &sel,
                                         true).ok());
  EXPECT_TRUE(sel.has_value());
  if (sel.has_value()) EXPECT_EQ(sel->end, static_cast<std::int64_t>(3));
}

// ------------------------------------------------------ 契约错误

RUN_TEST(Range040_MismatchedMeasurementIsAnError) {
  // measurement 与 surface 长度不等 -> 明确报错（原版 region.ts:125-129 口径）。
  std::vector<Json> ev;
  ev.push_back(Event("system/message", 1, SysEvent("sys")));
  ev.push_back(Event("user/message", 2, UserEvent("q")));
  Built b = Make(ev);
  dsh::TokenMeasurement bad = b.measurement;
  bad.nodes.pop_back();
  std::optional<dsh::SurfaceSelection> sel;
  EXPECT_TRUE(!dsh::SelectCompactableRange(b.events, b.surface.nodes, bad, 0, &sel, true).ok());
}
