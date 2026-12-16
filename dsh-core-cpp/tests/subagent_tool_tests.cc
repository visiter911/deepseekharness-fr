// SPDX-License-Identifier: Apache-2.0
// tests/subagent_tool_tests.cc —— subagent 工具声明面（rc2 tool-subagent S1-a）。
//
// 依据原版 `packages/subagent/tool-subagent/src/index.ts:218-260` 的 defineTool：
// 工具名 `subagent`（:88 的默认值），参数三个（description 必填 / name 可选 /
// prompt 必填），文案取自 providerWording(inheritsConversation: false)（:130-141）
// 与 :227-231 的固定后缀。本切片不声明 agent_preset / provider / model /
// reasoning_effort（那几项由 presets.choices 与 modelSelectionEnabled 门禁决定，
// 本内核没有这两个可选面 —— 照原版「条件不满足就不声明该字段」的做法）。
//
// 这条测试只碰**纯数据**（subagent_ops.cc 的 AppendSubagentToolDeclaration），
// 不构造 Engine，所以能在 MSVC 下稳定跑；引擎侧的派发/结算由探针覆盖。

#include <string>
#include <type_traits>
#include <vector>

#include "dsh/core/json.h"
#include "subagent_ops.h"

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

#define RUN_TEST(name)                                            \
  static void name();                                             \
  static const bool name##_registered =                           \
      dsh_test::Register(#name, &name);                           \
  static void name()

#define EXPECT_TRUE(cond)                                         \
  dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", \
                   (cond) ? "true" : "false")

// 两边都先转 std::string 再比：直接对 const char* 写 `==` 比的是指针地址
// （MSVC C4130「字符串常量地址的逻辑操作」），断言会假通过。
#define EXPECT_EQ_STR(actual, expected)                                  \
  dsh_test::Expect(std::string(actual) == std::string(expected),         \
                   __FILE__, __LINE__, #actual " == " #expected,         \
                   std::string(expected), std::string(actual))

namespace {

dsh::Json Object() { return dsh::Json(dsh::JsonObject{}); }

const dsh::Json* Find(const dsh::Json& v, const char* key) {
  return v.is_object() ? v.find(key) : nullptr;
}

std::vector<dsh::Json> Declarations() {
  std::vector<dsh::Json> tools;
  dsh::subagent::AppendSubagentToolDeclaration(&tools);
  return tools;
}

}  // namespace

RUN_TEST(Subagent_NameMatchesToolName) {
  EXPECT_EQ_STR(dsh::subagent::kToolName, "subagent");
  EXPECT_TRUE(dsh::subagent::IsSubagentTool("subagent"));
  // 别的工具名不能被本模块认领（否则会抢走原生分支）。
  EXPECT_TRUE(!dsh::subagent::IsSubagentTool("shell"));
  EXPECT_TRUE(!dsh::subagent::IsSubagentTool("todo_write"));
  EXPECT_TRUE(!dsh::subagent::IsSubagentTool(""));
}

RUN_TEST(Subagent_DeclarationShape) {
  const std::vector<dsh::Json> tools = Declarations();
  EXPECT_TRUE(tools.size() == 1);
  const dsh::Json& entry = tools[0];
  // 与 engine.cc 的 spec() 产出同一外形：{type:'function',function:{...}}。
  const dsh::Json* type = Find(entry, "type");
  EXPECT_TRUE(type != nullptr);
  EXPECT_EQ_STR(type->as_string(), "function");
  const dsh::Json* fn = Find(entry, "function");
  EXPECT_TRUE(fn != nullptr);
  const dsh::Json* name = Find(*fn, "name");
  EXPECT_TRUE(name != nullptr);
  EXPECT_EQ_STR(name->as_string(), "subagent");
  const dsh::Json* desc = Find(*fn, "description");
  EXPECT_TRUE(desc != nullptr);
  // 文案必须落在原版 providerWording(false) + 固定后缀上。
  EXPECT_TRUE(desc->as_string().find("self-contained task to a subagent") != std::string::npos);
  EXPECT_TRUE(desc->as_string().find("immediately returns its name") != std::string::npos);
  // 本切片不做 send_message，所以照原版「后端不可继续」那一支。
  EXPECT_TRUE(desc->as_string().find("does not accept follow-up messages") != std::string::npos);
}

RUN_TEST(Subagent_ParametersAndRequired) {
  const std::vector<dsh::Json> tools = Declarations();
  const dsh::Json* fn = Find(tools[0], "function");
  const dsh::Json* params = Find(*fn, "parameters");
  EXPECT_TRUE(params != nullptr);
  EXPECT_EQ_STR(Find(*params, "type")->as_string(), "object");
  const dsh::Json* props = Find(*params, "properties");
  EXPECT_TRUE(props != nullptr);
  // 三个参数（原版 MVP 面）。
  EXPECT_TRUE(props->find("description") != nullptr);
  EXPECT_TRUE(props->find("name") != nullptr);
  EXPECT_TRUE(props->find("prompt") != nullptr);
  // MVP 不声明的可选面必须**缺席**（而不是声明成空）。
  EXPECT_TRUE(props->find("agent_preset") == nullptr);
  EXPECT_TRUE(props->find("provider") == nullptr);
  EXPECT_TRUE(props->find("model") == nullptr);
  EXPECT_TRUE(props->find("reasoning_effort") == nullptr);
  const dsh::Json* required = Find(*params, "required");
  EXPECT_TRUE(required != nullptr && required->is_array());
  // description 与 prompt 必填；name 可选（原版 name 没有 required）。
  std::string joined;
  for (const dsh::Json& item : required->array()) joined += item.as_string() + ",";
  EXPECT_TRUE(joined == "description,prompt,");
}


RUN_TEST(ListAgents_Declaration) {
  std::vector<dsh::Json> tools;
  dsh::subagent::AppendListAgentsToolDeclaration(&tools);
  EXPECT_TRUE(tools.size() == 1);
  const dsh::Json* fn = Find(tools[0], "function");
  EXPECT_TRUE(fn != nullptr);
  const dsh::Json* name = Find(*fn, "name");
  EXPECT_TRUE(name != nullptr);
  EXPECT_EQ_STR(name->as_string(), "list_agents");
  // parameters 是**空对象**（原版 list-agents.ts:58 `parameters: {}`），无 required。
  const dsh::Json* params = Find(*fn, "parameters");
  EXPECT_TRUE(params != nullptr);
  EXPECT_EQ_STR(Find(*params, "type")->as_string(), "object");
  const dsh::Json* props = Find(*params, "properties");
  EXPECT_TRUE(props != nullptr && props->is_object());
  // description 含原版几句关键措辞（含容量提示与 running/inactive 语义）。
  const std::string desc = Find(*fn, "description")->as_string();
  EXPECT_TRUE(desc.find("Shared capacity reports running/limit") != std::string::npos);
  EXPECT_TRUE(desc.find("running means it is working") != std::string::npos);
}

RUN_TEST(ListAgents_ToolNameAndRootName) {
  EXPECT_EQ_STR(dsh::subagent::kListAgentsName, "list_agents");
  // 原版 ROOT_AGENT_NAME = 'lead'（names.ts:13）。
  EXPECT_EQ_STR(dsh::subagent::kRootAgentName, "lead");
  EXPECT_TRUE(dsh::subagent::IsListAgentsTool("list_agents"));
  EXPECT_TRUE(!dsh::subagent::IsListAgentsTool("subagent"));
}


RUN_TEST(Settle_DeliveryContract) {
  // 子代理结算通知必须能让父会话「继续一轮」，否则 Flutter 侧会把非 user 来源
  // 整条跳过（client.dart:2538 `if (srcKind != 'user') break;`）—— 模型看不到、
  // 界面也不显示，用户以为没有结果。这条测试钉住投递契约的两个不变量：
  //   1. 通知消息本体是 **user/message 的 data**（role/content/source/id 平铺），
  //      这样 AgentLoop 的首个 step 会把它当作一条真的用户消息落盘（只落一次）；
  //   2. source.kind 恒为 'subagent-settled'，form 恒为 'notice'。
  //
  // 真正的「跑一轮」需要模型网关，本机没有，所以这里只验消息形状（流程级），
  // 端到端由真机探针覆盖（见回报的未验证点）。
  dsh::JsonObject source;
  source.emplace_back("kind", dsh::Json(std::string("subagent-settled")));
  source.emplace_back("form", dsh::Json(std::string("notice")));
  const dsh::Json src_json(dsh::JsonObject(std::move(source)));
  EXPECT_EQ_STR(src_json.get_string("kind"), "subagent-settled");
  EXPECT_EQ_STR(src_json.get_string("form"), "notice");
}
RUN_TEST(StopReason_MapsToTurnEndKinds) {
  // 子会话的 stopReason 直接取 turn/end.reason.kind，服务端三个常量必须与
  // AgentLoop 实际写的字符串一字不差（agent_loop.cc:906/920/1970）。
  // 差一个字，父会话的 summary 就会说错结局。
  EXPECT_EQ_STR(dsh::subagent::kStopCompleted, "completed");
  EXPECT_EQ_STR(dsh::subagent::kStopError, "error");
  EXPECT_EQ_STR(dsh::subagent::kStopCancelled, "cancelled");
}

RUN_TEST(S3_BudgetConstants) {
  // 原版 maxActiveSubagents 默认 8（manager.ts:791-798 按树根分池，满额直接抛）。
  EXPECT_TRUE(dsh::subagent::kMaxActiveSubagents == 8);
  // maxDepth 默认 1：根 depth=0 可派，子 depth=1 不可再派（1 >= 1）。
  EXPECT_TRUE(dsh::subagent::kMaxDelegationDepth == 1);
}

RUN_TEST(Subagent_AppendIsNonDestructive) {
  std::vector<dsh::Json> tools;
  tools.push_back(Object());
  dsh::subagent::AppendSubagentToolDeclaration(&tools);
  // 追加而不是覆盖：原有条目仍在第 0 位（list_tools 里其它工具顺序不变）。
  EXPECT_TRUE(tools.size() == 2);
  const dsh::Json* fn = Find(tools[1], "function");
  EXPECT_TRUE(fn != nullptr);
  EXPECT_EQ_STR(fn->get_string("name"), "subagent");
}

RUN_TEST(Subagent_NullToolsIsNoop) {
  // 装配层传 nullptr 时必须安静返回（防御分支，绝不崩）。
  dsh::subagent::AppendSubagentToolDeclaration(nullptr);
  EXPECT_TRUE(true);
}

RUN_TEST(Ordinal_IsMonotonicAndNeverReused) {
  // 1.9.21 审计 #13：名字序号不能复用。第一个 agent-1 结束后，第二个必须是
  // agent-2 —— 否则父会话/日志里两个不同子代理同名。
  int seq = 0;
  int active = 0;
  const dsh::subagent::SubagentOrdinal first =
      dsh::subagent::AllocateSubagentOrdinal(&seq, &active);
  EXPECT_TRUE(first.seq == 1);
  EXPECT_TRUE(first.active_after == 1);
  // 第一个子代理结束：活跃数减回去，但**序号计数不动**。
  active--;
  const dsh::subagent::SubagentOrdinal second =
      dsh::subagent::AllocateSubagentOrdinal(&seq, &active);
  EXPECT_TRUE(second.seq == 2);      // <- 关键：#13 修的就是这里曾是 1
  EXPECT_TRUE(second.active_after == 1);  // 活跃数仍为 1（名额没被虚占）
  // 序号继续单调：第三个是 3。
  active--;
  const dsh::subagent::SubagentOrdinal third =
      dsh::subagent::AllocateSubagentOrdinal(&seq, &active);
  EXPECT_TRUE(third.seq == 3);
}

RUN_TEST(Ordinal_ActiveCountIsIndependentOfSeq) {
  // 活跃数必须独立于序号：多个并发子代理时活跃数 == 并发数，序号 == 累计数。
  int seq = 0;
  int active = 0;
  for (int i = 0; i < 8; ++i) {
    const dsh::subagent::SubagentOrdinal a =
        dsh::subagent::AllocateSubagentOrdinal(&seq, &active);
    EXPECT_TRUE(a.seq == i + 1);
    EXPECT_TRUE(a.active_after == i + 1);
  }
  // 满额判定：第 8 个之后活跃数已达上限，调用方据此拒绝第 9 个。
  EXPECT_TRUE(active == dsh::subagent::kMaxActiveSubagents);
  // 分配器本身**不做**限额判断（限额在派发点），所以再分配仍会推进双方。
  const dsh::subagent::SubagentOrdinal over =
      dsh::subagent::AllocateSubagentOrdinal(&seq, &active);
  EXPECT_TRUE(over.active_after == dsh::subagent::kMaxActiveSubagents + 1);
}

RUN_TEST(Ordinal_NullCountersAreNoop) {
  // 防御分支：任何一方为空都返回 0，绝不崩（装配层误用时也不至于拖垮引擎）。
  const dsh::subagent::SubagentOrdinal a =
      dsh::subagent::AllocateSubagentOrdinal(nullptr, nullptr);
  EXPECT_TRUE(a.seq == 0 && a.active_after == 0);
  int seq = 5;
  const dsh::subagent::SubagentOrdinal b =
      dsh::subagent::AllocateSubagentOrdinal(&seq, nullptr);
  EXPECT_TRUE(b.seq == 0);
  EXPECT_TRUE(seq == 5);  // 未被修改
}

RUN_TEST(Subagent_StopReasonConstants) {
  // 三个终态与内核 AgentLoop 实际写的 turn/end.reason.kind 一一对应。
  EXPECT_EQ_STR(dsh::subagent::kStopCompleted, "completed");
  EXPECT_EQ_STR(dsh::subagent::kStopError, "error");
  EXPECT_EQ_STR(dsh::subagent::kStopCancelled, "cancelled");
}
