// SPDX-License-Identifier: Apache-2.0
// src/core/subagent_ops.cc —— subagent 工具的声明面与文案（S1-a）。
//
// 只放**纯数据**（工具名、文案、声明形状）：需要 Engine 私有成员的派发/结算
// 部分展开在 engine.cc 的成员函数体里（`call_tool` 分支），因为引擎的装配层
// 用宏把 Engine 的私有 store_/mu_/AppendEvent 透给工具实现（见 src/team/
// team_engine.h 的同一条先例与理由）。本文件因此可以单编、也便于单测对拍。
#include "subagent_ops.h"

#include <string>

namespace dsh {
namespace subagent {

// 原版 tool-subagent/src/index.ts:88 的 `toolName: z.string().default('subagent')`。
const char* const kToolName = "subagent";
// 原版 tool-subagent-control/src/list-agents.ts:46 的工具名。
const char* const kListAgentsName = "list_agents";
// 原版 ROOT_AGENT_NAME（packages/subagent/subagent/src/names.ts:13）。
const char* const kRootAgentName = "lead";

// 原版 SubagentResult['stopReason']。三个取值与内核 AgentLoop 实际写的
// turn/end.reason.kind 一一对应（agent_loop.cc:906 "error" / :920 "cancelled" /
// :1970 "completed"）。
const char* const kStopCompleted = "completed";
const char* const kStopError = "error";
const char* const kStopCancelled = "cancelled";

bool IsSubagentTool(const std::string& name) { return name == kToolName; }

bool IsListAgentsTool(const std::string& name) { return name == kListAgentsName; }

SubagentOrdinal AllocateSubagentOrdinal(int* seq_counter, int* active_counter) {
  SubagentOrdinal out;
  if (seq_counter == nullptr || active_counter == nullptr) return out;
  // 序号**只增不减**（#13）。活跃数独立推进，只用于满额判定。
  out.seq = ++*seq_counter;
  out.active_after = ++*active_counter;
  return out;
}

void AppendListAgentsToolDeclaration(std::vector<Json>* tools) {
  if (tools == nullptr) return;
  // description 逐字照 rc2 list-agents.ts:48-57。
  const std::string description =
      "List your entire subagent tree: the root agent and all reachable continuable "
      "descendants, including yourself. Shared capacity reports running/limit; do not spawn "
      "more agents when capacity is limited. Rows carry names, descriptions, and status. A "
      "descendant's name is its path from the root, such as reviewer/checker. You can message "
      "any other agent in the subagent tree. running means it is working; inactive means no "
      "turn is executing; it does not indicate task completion, success, or failure. corrupt, "
      "unsupported, or unavailable means this row's own descendants could not be read; the "
      "row itself is still a member you can message. While you remain active, you will be "
      "notified when a direct child finishes; there is no need to keep checking its status. "
      "Use send_message to continue the conversation.";
  // parameters 是**空对象**（原版 list-agents.ts:58 `parameters: {}`）：无入参。
  JsonObject schema;
  schema.emplace_back("type", Json(std::string("object")));
  schema.emplace_back("properties", Json(JsonObject{}));
  JsonObject fn;
  fn.emplace_back("name", Json(std::string(kListAgentsName)));
  fn.emplace_back("description", Json(description));
  fn.emplace_back("parameters", Json(JsonObject(std::move(schema))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  tools->push_back(Json(JsonObject(std::move(entry))));
}

namespace {

// `field()` 的等价物：与 engine.cc:7703-7708 的局部工厂同形。
Json Field(const char* type, const char* description) {
  JsonObject o;
  o.emplace_back("type", Json(std::string(type)));
  o.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(o)));
}

}  // namespace

void AppendSubagentToolDeclaration(std::vector<Json>* tools) {
  if (tools == nullptr) return;
  // 文案逐字照原版 tool-subagent/src/index.ts 的 providerWording(inheritsConversation:
  // false)（:130-141）与 :227-231 的固定后缀。本切片是 spawn 语义（零父上下文），
  // 所以取 `inheritsConversation === false` 那一支。
  //
  // 后缀里原版还有两段条件追加（:231-234 的 continuable / modelSelection）：
  //   * `subagentProvider.continuable === true` 才说「可用 send_message 继续」——
  //     本切片不做 send_message，故**不写**这句（照原版「后端不可继续」时的措辞）；
  //   * modelSelectionEnabled 才提「换路由可能影响前缀复用」——本内核无该面，省略。
  const std::string description =
      "Delegate a self-contained task to a subagent (a separate agent that works in its own "
      "context) to offload focused, independent work \xE2\x80\x94 research, a scoped "
      "implementation, an analysis \xE2\x80\x94 so it does not consume this conversation's "
      "context. The subagent returns its result, not its intermediate steps."
      " This tool starts an independently managed subagent and immediately returns its name."
      " If you are still online when it finishes, the runtime automatically delivers its"
      " completion notice. The notice includes the final answer unless the child sent you a"
      " message just before finishing."
      " This backend does not accept follow-up messages.";
  const std::string prompt_description =
      "The complete, self-contained task for the subagent. It does not share this "
      "conversation's context, so include everything it needs.";

  JsonObject properties;
  properties.emplace_back("description",
      Field("string",
            "A short (3-5 word) description of the delegated task, for display. "
            "Use the language of the user's current request."));
  properties.emplace_back("name",
      Field("string",
            "Optional short name for the subagent, unique among the subagents you create: "
            "lower-case letters, digits, and hyphens, starting with a letter, at most 32 "
            "characters; lead is reserved for the root agent. Omitted names default to "
            "agent-1, agent-2, and so on."));
  properties.emplace_back("prompt", Field("string", prompt_description.c_str()));

  JsonArray required;
  required.emplace_back(Json(std::string("description")));
  required.emplace_back(Json(std::string("prompt")));

  JsonObject schema;
  schema.emplace_back("type", Json(std::string("object")));
  schema.emplace_back("properties", Json(JsonObject(std::move(properties))));
  schema.emplace_back("required", Json(JsonArray(std::move(required))));

  JsonObject fn;
  fn.emplace_back("name", Json(std::string(kToolName)));
  fn.emplace_back("description", Json(description));
  fn.emplace_back("parameters", Json(JsonObject(std::move(schema))));

  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  tools->push_back(Json(JsonObject(std::move(entry))));
}

}  // namespace subagent
}  // namespace dsh
