// SPDX-License-Identifier: Apache-2.0
// tests/openai_stream_tool_call_tests.cc —— 审查 #11：OpenAI 流式 tool call
// 的累积与交付。
//
// 被测对象是 src/llm/include/dsh/llm/openai.h 的 StreamToolAccumulator，以及
// openai.cc 里的累积/拼接实现。它是纯数据（Json -> LlmToolCall），不碰网络，
// 所以能在 dsh_tests 里直接断言。
//
// 覆盖的四个缺陷（报告 #11）：
//   ① 只在 finish_reason 才交付 -> [DONE]/缺 finish_reason 丢调用；
//   ② 每片覆盖 name -> 分片到达时名字被截；
//   ③ finish_reason 与 delta 同 chunk -> delta 被丢；
//   ④ 非 JSON 的 data 行直接终止整条流。
//
// ①③④ 的「何时交付 / 如何并行」在 Stream() 的事件循环里（要网络才能跑到），
// 这里用**同一套判定**的纯函数侧钉住：交付由 FlushInto 决定且幂等，拼接由
// Absorb 决定；接线点（[DONE] / 循环退出 / finish_reason）见 openai.cc。

#include <cstdio>
#include <initializer_list>
#include <sstream>
#include <string>
#include <string_view>
#include <type_traits>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/llm/openai.h"

// 与 main.cc / foundation_tests.cc 逐字一致：**同一个模板**才会跨 TU 合并；
// 换成普通函数会在不带 foundation_tests.cc 的链接（本地单跑）时解析失败。
namespace {  // 本 TU 私有的打印 helper（见下方注释）

/// 把断言里的值转成可读文本；bool 单独处理，避免打印成 1/0。
///
/// **必须是本 TU 的匿名命名空间成员**（1.9.24 回归）：各测试 TU 都自带一份 `Str`，
/// 若放进 `namespace dsh_test`，链接器会把同名模板当同一个 COMDAT **随机保留其一**，
/// 断言于是跑到别人的实现上 —— 实测 `ListAgents_Declaration` 直接访问冲突。
/// `dsh_test` 里只留 `Register`/`Expect` 的**声明**（定义只在 main.cc）。
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    // 枚举没有 operator<<，退化成底层整数，至少能看出对不上哪个值。
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}

}  // namespace

namespace dsh_test {

bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);

}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       Str(dsh_expected_),                        \
                       Str(dsh_actual_));                         \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::LlmDelta;
using dsh::SseLineParser;
using dsh::StreamToolAccumulator;

/// 造一个分片：index + id + name + arguments（空串字段不写，模拟真实网关）。
///
/// 参数按**值**传：`Json` 持有真实 std::string，用视图再构造会留下引用；
/// 全程用 `operator[]` 与 move，不经过 `Json` 的拷贝构造（拷贝会让两个对象
/// 指向同一块内部存储，短命局部量析构后就是悬空读 —— 本地已踩到崩溃）。
Json Piece(std::int64_t index, std::string id, std::string name,
           std::string arguments) {
  Json tc(JsonObject{});
  tc["index"] = Json(index);
  if (!id.empty()) tc["id"] = Json(std::move(id));
  if (!name.empty() || !arguments.empty()) {
    Json fn(JsonObject{});
    if (!name.empty()) fn["name"] = Json(std::move(name));
    if (!arguments.empty()) fn["arguments"] = Json(std::move(arguments));
    tc["function"] = std::move(fn);
  }
  return tc;
}

/// 把分片塞进 `delta.tool_calls` 数组（只 move，不拷贝）。
Json ToolCalls(std::vector<Json> pieces) {
  JsonArray arr;
  arr.reserve(pieces.size());
  for (Json& p : pieces) arr.push_back(std::move(p));
  return Json(std::move(arr));
}

/// 取交付后的第一个调用（没有则返回空）。
std::string FirstName(const LlmDelta& d) {
  return d.tool_calls.empty() ? std::string() : d.tool_calls.front().name;
}

}  // namespace

// ---- ① 没有 finish_reason、只有 [DONE]：仍然交付 ----
//
// 关键语义：交付时机与 finish_reason 解耦。Accumulator 只负责「攒着」，
// 调用方（openai.cc 的 [DONE] 分支 / 循环退出）负责 flush；这里断言
// 「攒着的调用在 flush 时一定交得出来」，且 flush 是幂等的。
RUN_TEST(acc_flush_without_finish_reason_delivers_once) {
  StreamToolAccumulator acc;
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "call_1", "get_weather", "")}));
  EXPECT_TRUE(acc.empty() == false);

  dsh::LlmDelta d1;
  EXPECT_TRUE(acc.FlushInto(&d1));
  EXPECT_EQ(d1.tool_calls.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(FirstName(d1), std::string("get_weather"));
  EXPECT_EQ(d1.tool_calls.front().id, std::string("call_1"));
  // 已交付，累积态清空。
  EXPECT_TRUE(acc.empty());

  // 幂等：第二条出口再调一次不会重复交付。
  dsh::LlmDelta d2;
  EXPECT_TRUE(!acc.FlushInto(&d2));
  EXPECT_EQ(d2.tool_calls.size(), static_cast<std::size_t>(0));
}

// ---- ② 分片 name 拼接（不能截名） ----

RUN_TEST(acc_name_split_pieces_are_concatenated) {
  StreamToolAccumulator acc;
  // 网关把 `get_weather` 拆成 `get_` + `weather` 两片到。
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "call_9", "get_", "")}));
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", "weather", "{}")}));
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(FirstName(d), std::string("get_weather"));
  EXPECT_EQ(d.tool_calls.front().arguments, std::string("{}"));
}

RUN_TEST(acc_name_split_many_pieces_are_concatenated) {
  StreamToolAccumulator acc;
  for (const char* p : {"get", "_", "wea", "ther", "_v2"}) {
    acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", p, "")}));
  }
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(FirstName(d), std::string("get_weather_v2"));
}

RUN_TEST(acc_name_prefix_completion_replaces_not_duplicates) {
  StreamToolAccumulator acc;
  // 另一种网关行为：先给 `get_`，再给全名 `get_weather`（增量补全）。
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", "get_", "")}));
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", "get_weather", "")}));
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(FirstName(d), std::string("get_weather"));
}

RUN_TEST(acc_name_repeated_full_each_piece_is_stable) {
  StreamToolAccumulator acc;
  // 每片都重发全名：不能拼成 get_weatherget_weatherget_weather。
  for (int i = 0; i < 3; ++i) {
    acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "call_2", "get_weather", "")}));
  }
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(FirstName(d), std::string("get_weather"));
}

RUN_TEST(acc_name_shorter_repeat_is_ignored) {
  StreamToolAccumulator acc;
  // 先给全名，再来一个它的前缀（重复片段）：保留更长的那个。
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", "get_weather", "")}));
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", "get_", "")}));
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(FirstName(d), std::string("get_weather"));
}

// ---- ② 补充：arguments 必须累加（原行为，防回归） ----
RUN_TEST(acc_arguments_accumulate_and_ids_merge) {
  StreamToolAccumulator acc;
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "call_3", "f", "{\"a\":")}));
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "", "", "1}")}));
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(d.tool_calls.front().arguments, std::string("{\"a\":1}"));
  EXPECT_EQ(d.tool_calls.front().id, std::string("call_3"));
}

// ---- 多 index：按 index 升序交付 ----
RUN_TEST(acc_multiple_indices_flush_in_order) {
  StreamToolAccumulator acc;
  // 先到 index 1，再到 index 0：交付时仍须 0 在前。
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(1, "c_b", "second", "")}));
  acc.Absorb(ToolCalls(std::vector<Json>{Piece(0, "c_a", "first", "")}));
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(d.tool_calls.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(d.tool_calls[0].name, std::string("first"));
  EXPECT_EQ(d.tool_calls[1].name, std::string("second"));
}

// ---- 空 / 非数组 / 空 flush 不得改变状态 ----
RUN_TEST(acc_absorb_non_array_is_noop_and_flush_empty_is_false) {
  StreamToolAccumulator acc;
  Json not_array(JsonObject{});
  acc.Absorb(not_array);
  dsh::LlmDelta d;
  EXPECT_TRUE(!acc.FlushInto(&d));
  EXPECT_EQ(d.tool_calls.size(), static_cast<std::size_t>(0));

  // 空数组同样什么都不产生。
  Json empty(JsonArray{});
  acc.Absorb(empty);
  EXPECT_TRUE(acc.empty());
}

// ---- ③ finish_reason 与 delta 同 chunk：两者都要留下 ----
//
// 事件循环里已改为「先处理 delta 再处理 finish_reason」（openai.cc 的
// handle_event 第 1/2 步）。这里用同样的数据形状钉住数据侧：一个 chunk 里
// 同时有 tool_calls 分片与 finish_reason 时，分片必须先被 Absorb 再 flush，
// 否则最后一截参数会丢。
RUN_TEST(tool_calls_in_same_chunk_as_finish_reason_are_kept) {
  // 模拟 handle_event 的顺序：先 Absorb(delta.tool_calls)，再 flush。
  // 必须写成一整行：raw string 换行会保留缩进空格，拼进 JSON 就成了非法文本
  // （解析失败后下面逐级 find 拿到 null，再解引用即崩溃——本地踩到过）。
  std::string payload = R"({"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_4","function":{"name":"calc","arguments":"{}"}}]},"finish_reason":"tool_calls"}]})";
  Json chunk;
  // 解析失败时必须立刻停：下面逐级 `find`/`at` 拿到的是 nullptr，
  // 再解引用就是崩溃而不是一条失败断言。
  EXPECT_TRUE(Json::Parse(payload, &chunk).ok());
  if (!chunk.is_object()) return;
  const Json* choices = chunk.find("choices");
  EXPECT_TRUE(choices != nullptr && choices->is_array());
  const Json* first = choices->at(0);
  EXPECT_TRUE(first != nullptr && first->is_object());

  StreamToolAccumulator acc;
  // 第 1 步：delta（必须先于 finish_reason 处理）。
  const Json* delta = first->find("delta");
  EXPECT_TRUE(delta != nullptr && delta->is_object());
  const Json* tcs = delta->find("tool_calls");
  EXPECT_TRUE(tcs != nullptr);
  acc.Absorb(*tcs);
  // 第 2 步：交付（finish_reason 分支里调 flush）。
  dsh::LlmDelta d;
  EXPECT_TRUE(acc.FlushInto(&d));
  EXPECT_EQ(d.tool_calls.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(d.tool_calls.front().name, std::string("calc"));

  // 同一个 chunk 确实带了 finish_reason（证明这不是「只 delta」的假用例）。
  const Json* fr = first->find("finish_reason");
  EXPECT_TRUE(fr != nullptr && fr->is_string());
}

// ---- ④ 非 JSON 的 data 行只跳过、不致命 ----
//
// 解析侧的宽容在 handle_event（openai.cc）；这里钉住「什么算明确解析失败」
// 这条判据本身：心跳行 / 注释行解析失败返回 false，合法帧返回 true。
RUN_TEST(non_json_heartbeat_is_parse_failure_not_fatal) {
  const char* kBad[] = {"ping", ": keep-alive", "{\"choices\":"};
  for (const char* p : kBad) {
    Json j;
    const auto st = Json::Parse(p, &j);
    // 明确解析失败：调用方据此「记一笔并跳过」。
    EXPECT_TRUE(!st.ok());
  }
  // 合法 JSON 仍然正常解析（宽容不能宽到把真帧也吞了）。
  Json ok;
  EXPECT_TRUE(Json::Parse(R"({"choices":[]})", &ok).ok());
}

// ---- [DONE] 分帧与「无 finish_reason」的交付出口 ----
//
// Stream() 的三条出口（finish_reason / 传输层收尾 / 循环退出）里，前两条之外
// 都要依靠 SSE 分帧能正确派发 [DONE]。这里用真实的 SseLineParser 钉住分帧：
//   * [DONE] 必须作为独立载荷派发（调用方据此补交工具调用）；
//   * 多行 data 合并成一个载荷（不会被拆成半个 JSON）；
//   * 最后一行没有换行时 Finish() 补派发。
RUN_TEST(sse_parser_dispatches_done_and_multiline_data) {
  std::vector<std::string> got;
  bool stop = false;
  SseLineParser parser(
      [&](std::string_view payload) -> dsh::Status {
        got.emplace_back(payload);
        return dsh::Status();
      },
      &stop);

  const std::string body =
      "data: {\"a\":1}\n\n"
      "data: line1\n"
      "data: line2\n\n"
      ": heartbeat\n\n"
      "data: [DONE]\n\n";
  EXPECT_TRUE(parser.Feed(body.data(), body.size()).ok());
  EXPECT_EQ(got.size(), static_cast<std::size_t>(3));
  EXPECT_EQ(got[0], std::string(R"({"a":1})"));
  // 多行 data 以 '\n' 连接（SSE 规范），不能被拆成两帧。
  EXPECT_EQ(got[1], std::string("line1\nline2"));
  EXPECT_EQ(got[2], std::string("[DONE]"));
  // 注释/心跳行不产生载荷（上面的 got.size()==3 已经证明它没混进来）。
}

RUN_TEST(sse_parser_finish_dispatches_trailing_line_without_newline) {
  std::vector<std::string> got;
  bool stop = false;
  SseLineParser parser(
      [&](std::string_view payload) -> dsh::Status {
        got.emplace_back(payload);
        return dsh::Status();
      },
      &stop);
  // 网关在最后一行 [DONE] 之后直接关连接，没有结尾空行。
  const std::string body = "data: [DONE]";
  EXPECT_TRUE(parser.Feed(body.data(), body.size()).ok());
  EXPECT_EQ(got.size(), static_cast<std::size_t>(0));  // 还没遇到空行
  EXPECT_TRUE(parser.Finish().ok());
  EXPECT_EQ(got.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(got[0], std::string("[DONE]"));
}

RUN_TEST(sse_parser_stops_after_done_flag) {
  std::vector<std::string> got;
  bool stop = false;
  SseLineParser parser(
      [&](std::string_view payload) -> dsh::Status {
        got.emplace_back(payload);
        stop = (payload == "[DONE]");
        return dsh::Status();
      },
      &stop);
  const std::string body = "data: [DONE]\n\ndata: ignored\n\n";
  EXPECT_TRUE(parser.Feed(body.data(), body.size()).ok());
  EXPECT_EQ(got.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(got[0], std::string("[DONE]"));
}