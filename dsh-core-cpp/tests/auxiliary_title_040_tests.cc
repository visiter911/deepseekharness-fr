// SPDX-License-Identifier: Apache-2.0
// tests/auxiliary_title_040_tests.cc -- 0.4 辅助模型 + 会话标题 LLM 的纯逻辑验收。
//
// 被测：src/core/auxiliary_title.cc（dsh::auxiliary）。
// 上游对照（dsh-v0.4.0-alpha.1）：
//   packages/llm/auxiliary-model/src/index.ts       select/capture
//   packages/llm/auxiliary-model/src/preference.ts  SLOT_PREFIX
//   packages/session/session-title-first-prompt-llm/src/index.ts  提示词/输出解析
//   packages/bundle/base/cordis.patch.yml:60-90    生效默认值

#include <cstddef>
#include <cstdint>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

#include "dsh/auxiliary/auxiliary_title.h"
#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}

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

namespace aux = dsh::auxiliary;

/// 目录桩：只在给定集合里认为「provider 存在且列出了该 model」。
struct Catalog {
  std::vector<aux::Route> entries;
  bool has(const std::string& provider, const std::string& model) const {
    for (const auto& e : entries) {
      if (e.provider == provider && e.model == model) return true;
    }
    return false;
  }
};

/// 与设置解析口径一致的默认共用配置（候选来自上游默认值）。
aux::CommonConfig CommonDefault() {
  aux::CommonConfig common;
  common.candidates = {aux::Route{aux::kDefaultCandidateProvider0, aux::kDefaultCandidateModel0},
                      aux::Route{aux::kDefaultCandidateProvider1, aux::kDefaultCandidateModel1}};
  return common;
}

}  // namespace

// ---------------------------------------------------------------- 设置默认值

RUN_TEST(AuxTitle040_DefaultLimitsMatchBaseBundle) {
  // base bundle 覆盖值：5 词 / 10 个 CJK 字 / 4096 字节输入 / 4096 输出 token / 60s。
  EXPECT_EQ(aux::kTitleTargetWords, static_cast<std::size_t>(5));
  EXPECT_EQ(aux::kTitleTargetCjkCharacters, static_cast<std::size_t>(10));
  EXPECT_EQ(aux::kTitleMaxInputBytes, static_cast<std::size_t>(4096));
  EXPECT_EQ(aux::kTitleMaxOutputTokens, static_cast<std::int64_t>(4096));
  EXPECT_EQ(aux::kTitleTimeoutMs, static_cast<std::int64_t>(60000));
  EXPECT_EQ(aux::kTitleMaxBytes, static_cast<std::size_t>(80));
}

RUN_TEST(AuxTitle040_ReadCommonConfigDefaults) {
  // 键全缺 -> model=automatic + 上游默认 candidates 两条。
  aux::CommonConfig common;
  const dsh::Status st = aux::ReadCommonConfig(dsh::Json(dsh::JsonObject{}), &common);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(common.automatic);
  EXPECT_EQ(common.candidates.size(), static_cast<std::size_t>(2));
  EXPECT_EQ(common.candidates[0].provider, std::string("deepseek-account"));
  EXPECT_EQ(common.candidates[0].model, std::string("deepseek-flash"));
  EXPECT_EQ(common.candidates[1].provider, std::string("deepseek-official"));
  EXPECT_EQ(common.reasoning_effort, std::string());
}

RUN_TEST(AuxTitle040_ReadCommonConfigExplicit) {
  dsh::Json value = dsh::Json(dsh::JsonObject{});
  value["model"] = dsh::Json(std::string("automatic"));
  dsh::JsonArray candidates;
  candidates.push_back(dsh::Json(std::string("prov-a/m-a")));
  value["candidates"] = dsh::Json(std::move(candidates));
  value["reasoningEffort"] = dsh::Json(std::string("high"));
  aux::CommonConfig common;
  // 设置层用 "provider/model" 字符串数组（表单好渲染），读取侧必须能消化；
  // 对象形状 {provider,model}（上游 Cordis 原生形状）同样接受。
  EXPECT_TRUE(aux::ReadCommonConfig(value, &common).ok());
  EXPECT_TRUE(common.automatic);
  EXPECT_EQ(common.reasoning_effort, std::string("high"));
  EXPECT_EQ(common.candidates.size(), static_cast<std::size_t>(1));
  EXPECT_EQ(common.candidates[0].provider, std::string("prov-a"));
  EXPECT_EQ(common.candidates[0].model, std::string("m-a"));
  // 非法条目（没有 provider/model 也没有斜杠）仍然被拒。
  dsh::Json bad = dsh::Json(dsh::JsonObject{});
  dsh::JsonArray bad_list;
  bad_list.push_back(dsh::Json(std::string("no-slash-here")));
  bad["candidates"] = dsh::Json(std::move(bad_list));
  EXPECT_TRUE(!aux::ReadCommonConfig(bad, &common).ok());
}

RUN_TEST(AuxTitle040_ReadCommonConfigFixedRoute) {
  dsh::Json value = dsh::Json(dsh::JsonObject{});
  dsh::JsonObject fixed;
  fixed.emplace_back("provider", dsh::Json(std::string("prov-x")));
  fixed.emplace_back("model", dsh::Json(std::string("m-x")));
  value["model"] = dsh::Json(std::move(fixed));
  aux::CommonConfig common;
  EXPECT_TRUE(aux::ReadCommonConfig(value, &common).ok());
  EXPECT_TRUE(!common.automatic);
  EXPECT_EQ(common.fixed.provider, std::string("prov-x"));
  EXPECT_EQ(common.fixed.model, std::string("m-x"));
}

RUN_TEST(AuxTitle040_ReadTaskConfigDefaults) {
  aux::TaskConfig task;
  EXPECT_TRUE(aux::ReadTaskConfig(dsh::Json(dsh::JsonObject{}), &task).ok());
  // 缺省 = auxiliary（跟随共用）。
  EXPECT_EQ(task.model_kind, std::string("auxiliary"));
  EXPECT_EQ(task.reasoning_effort, std::string());
  // 非法字符串被拒。
  dsh::Json bad = dsh::Json(dsh::JsonObject{});
  bad["model"] = dsh::Json(std::string("automatic"));
  EXPECT_TRUE(!aux::ReadTaskConfig(bad, &task).ok());
}

// ---------------------------------------------------------------- 路线解析

RUN_TEST(AuxTitle040_AutomaticFirstCandidateWins) {
  aux::CommonConfig common = CommonDefault();
  aux::TaskConfig task;
  aux::ResolveEnv env;
  env.primary = aux::Route{"main-prov", "main-model"};
  Catalog catalog;
  catalog.entries = {aux::Route{"deepseek-official", "deepseek-flash"}};
  env.has_model = [&catalog](const std::string& p, const std::string& m) {
    return catalog.has(p, m);
  };
  aux::Resolved out;
  EXPECT_TRUE(aux::ResolveRoute(common, task, env, &out).ok());
  // 第一条候选不在目录里 -> 继续；第二条命中。
  EXPECT_EQ(out.route.provider, std::string("deepseek-official"));
  EXPECT_EQ(out.route.model, std::string("deepseek-flash"));
  EXPECT_EQ(out.source, std::string("automatic"));
}

RUN_TEST(AuxTitle040_AutomaticAllMissFallsBackToPrimary) {
  aux::CommonConfig common = CommonDefault();
  aux::TaskConfig task;
  aux::ResolveEnv env;
  env.primary = aux::Route{"main-prov", "main-model"};
  env.has_model = [](const std::string&, const std::string&) { return false; };
  aux::Resolved out;
  // 全部未命中 -> 回落主模型（不是失败）。
  EXPECT_TRUE(aux::ResolveRoute(common, task, env, &out).ok());
  EXPECT_EQ(out.route.provider, std::string("main-prov"));
  EXPECT_EQ(out.route.model, std::string("main-model"));
}

RUN_TEST(AuxTitle040_MissingPrimaryIsModelUnsupported) {
  aux::CommonConfig common = CommonDefault();
  aux::TaskConfig task;
  aux::ResolveEnv env;  // 没有主模型
  env.has_model = [](const std::string&, const std::string&) { return false; };
  aux::Resolved out;
  const dsh::Status st = aux::ResolveRoute(common, task, env, &out);
  // 上游 AUXILIARY_MODEL_UNAVAILABLE；本内核映射到 LLM 失败码 MODEL_UNSUPPORTED。
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kLlmModelUnsupported);
}

RUN_TEST(AuxTitle040_TaskPrimaryFollowsPrimaryModel) {
  aux::CommonConfig common = CommonDefault();
  aux::TaskConfig task;
  task.model_kind = "primary";
  aux::ResolveEnv env;
  env.primary = aux::Route{"main-prov", "main-model"};
  env.has_model = [](const std::string&, const std::string&) { return true; };
  aux::Resolved out;
  EXPECT_TRUE(aux::ResolveRoute(common, task, env, &out).ok());
  EXPECT_EQ(out.route.provider, std::string("main-prov"));
  EXPECT_EQ(out.source, std::string("primary"));
}

RUN_TEST(AuxTitle040_TaskAuxiliaryFollowsSharedFixed) {
  aux::CommonConfig common;
  common.automatic = false;
  common.fixed = aux::Route{"shared-prov", "shared-model"};
  aux::TaskConfig task;  // 缺省 auxiliary
  aux::ResolveEnv env;
  env.primary = aux::Route{"main-prov", "main-model"};
  env.has_model = [](const std::string&, const std::string&) { return true; };
  aux::Resolved out;
  EXPECT_TRUE(aux::ResolveRoute(common, task, env, &out).ok());
  EXPECT_EQ(out.route.provider, std::string("shared-prov"));
  EXPECT_EQ(out.route.model, std::string("shared-model"));
  EXPECT_EQ(out.source, std::string("auxiliary"));
}

RUN_TEST(AuxTitle040_TaskFixedRouteWins) {
  aux::CommonConfig common = CommonDefault();
  aux::TaskConfig task;
  task.model_kind = "fixed";
  task.fixed = aux::Route{"pin-prov", "pin-model"};
  aux::ResolveEnv env;
  env.primary = aux::Route{"main-prov", "main-model"};
  env.has_model = [](const std::string&, const std::string&) { return true; };
  aux::Resolved out;
  EXPECT_TRUE(aux::ResolveRoute(common, task, env, &out).ok());
  EXPECT_EQ(out.route.provider, std::string("pin-prov"));
  EXPECT_EQ(out.route.model, std::string("pin-model"));
  EXPECT_EQ(out.source, std::string("fixed"));
}

// ---------------------------------------------------------------- 推理等级

RUN_TEST(AuxTitle040_EffortUnsetUsesLowest) {
  aux::TaskConfig task;  // 未指定等级（shared 等级也不生效）
  std::string effort;
  std::string warning;
  // 未指定 = 模型支持的**最低档**。本内核等级表 none<low<medium<high，
  // 最低档就是 none（对应上游 efforts[0]='off'），且**与 cap 无关**（BUG-1）。
  EXPECT_TRUE(aux::ResolveEffort(task, "high", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("none"));
  EXPECT_TRUE(aux::ResolveEffort(task, "medium", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("none"));
  // cap=none（模型不支持思考）同样是 none，不是空串：none 就是要下发的档。
  EXPECT_TRUE(aux::ResolveEffort(task, "none", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("none"));
}

RUN_TEST(AuxTitle040_EffortExplicitSupported) {
  aux::TaskConfig task;
  task.reasoning_effort = "medium";
  std::string effort;
  std::string warning;
  // 显式等级适用于任何来源：cap=high 支持 medium。
  EXPECT_TRUE(aux::ResolveEffort(task, "high", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("medium"));
}

RUN_TEST(AuxTitle040_EffortExplicitUnsupportedFailsBeforeSend) {
  aux::TaskConfig task;
  task.reasoning_effort = "high";
  std::string effort;
  std::string warning;
  // 模型上限只有 low -> 发送前失败（上游 defaultEffort 不是 inherit，不容忍回落）。
  const dsh::Status st = aux::ResolveEffort(task, "low", "p/m", &effort, &warning);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kLlmUnsupportedReasoningEffort);
  // 完全不支持思考（cap=none）同样失败。
  const dsh::Status st2 = aux::ResolveEffort(task, "none", "p/m", &effort, &warning);
  EXPECT_TRUE(!st2.ok());
}

// ---------------------------------------------------------------- 提示词/帧

RUN_TEST(AuxTitle040_SystemPromptCarriesTargets) {
  const std::string prompt = aux::TitleSystemPrompt(5, 10);
  EXPECT_TRUE(prompt.find("Create a concise title") != std::string::npos);
  EXPECT_TRUE(prompt.find("about 5 words") != std::string::npos);
  EXPECT_TRUE(prompt.find("10 CJK characters") != std::string::npos);
  EXPECT_TRUE(prompt.find("Return only the title on one line") != std::string::npos);
}

RUN_TEST(AuxTitle040_FrameIsJsonArray) {
  const std::vector<std::pair<std::int64_t, std::string>> messages{{3, "帮我修 bug"}};
  const std::string frame = aux::FrameTitleMessages(messages);
  EXPECT_TRUE(frame.find("JSON array of messages") != std::string::npos);
  EXPECT_TRUE(frame.find("\"seq\":3") != std::string::npos);
  EXPECT_TRUE(frame.find("帮我修 bug") != std::string::npos);
}

// ---------------------------------------------------------------- 输出解析

RUN_TEST(AuxTitle040_OutputTakesFirstNonEmptyLine) {
  // 模型常常先给标题、再补一句解释：只取首个非空行。
  EXPECT_EQ(aux::TitleFromOutput(std::string("\n  \n修复登录超时\n这行是解释")),
            std::string("修复登录超时"));
  EXPECT_EQ(aux::TitleFromOutput(std::string("Single line")), std::string("Single line"));
  EXPECT_TRUE(aux::TitleFromOutput(std::string("  \n \n")).empty());
}

RUN_TEST(AuxTitle040_OutputStripsWholeLineEmphasis) {
  EXPECT_EQ(aux::TitleFromOutput(std::string("**Fix login**")), std::string("Fix login"));
  EXPECT_EQ(aux::TitleFromOutput(std::string("*Fix login*")), std::string("Fix login"));
  EXPECT_EQ(aux::TitleFromOutput(std::string("***Fix login***")), std::string("Fix login"));
  // 内部还有星号时不当强调剥（上游 inner 含 marker 即保留）。
  EXPECT_EQ(aux::TitleFromOutput(std::string("*a*b*")), std::string("*a*b*"));
  // 星号内层含空格边界（上游 \S 要求）也不剥。
  EXPECT_EQ(aux::TitleFromOutput(std::string("** Fix login **")), std::string("** Fix login **"));
}

RUN_TEST(AuxTitle040_ResponseRejectsToolCallsAndMaxTokens) {
  std::string title;
  // 正常 stop + 文本 -> 成功，规范到 80 字节以内。
  EXPECT_TRUE(aux::TitleFromResponse(std::string("  **修复登录** \n解释"), false,
                                     aux::TitleFinish::kStop, aux::kTitleMaxBytes, &title)
                  .ok());
  EXPECT_EQ(title, std::string("修复登录"));
  // 终止原因 tool-calls -> 失败。
  EXPECT_TRUE(!aux::TitleFromResponse(std::string("x"), false,
                                      aux::TitleFinish::kToolCalls, aux::kTitleMaxBytes,
                                      &title)
                   .ok());
  // 终止原因 max-tokens -> 失败。
  EXPECT_TRUE(!aux::TitleFromResponse(std::string("x"), false,
                                      aux::TitleFinish::kMaxTokens, aux::kTitleMaxBytes,
                                      &title)
                   .ok());
  // 正文里出现工具调用 -> 失败（即使 stop）。
  EXPECT_TRUE(!aux::TitleFromResponse(std::string("x"), true,
                                      aux::TitleFinish::kStop, aux::kTitleMaxBytes, &title)
                   .ok());
  // 空文本 -> 失败。
  EXPECT_TRUE(!aux::TitleFromResponse(std::string("  \n"), false,
                                      aux::TitleFinish::kStop, aux::kTitleMaxBytes, &title)
                   .ok());
  // 全控制字符 -> 规范化后为空 -> 失败。
  std::string controls;
  controls += "\x1B";
  controls += "[0m";
  EXPECT_TRUE(!aux::TitleFromResponse(controls, false, aux::TitleFinish::kStop,
                                      aux::kTitleMaxBytes, &title)
                   .ok());
}

RUN_TEST(AuxTitle040_ResponseTruncatesToEightyBytes) {
  // 超长标题按 maxTitleBytes=80 截断（不切码点）。
  const std::string long_title(200, 'a');
  std::string title;
  EXPECT_TRUE(aux::TitleFromResponse(long_title, false, aux::TitleFinish::kStop,
                                     aux::kTitleMaxBytes, &title)
                  .ok());
  EXPECT_EQ(title.size(), static_cast<std::size_t>(80));
}

// ---------------------------------------------------------------- 【BUG-1】lowest 应为 none 而非 low
//
// 上游证据（dsh-v0.4.0-alpha.1）：
//   packages/llm/auxiliary-model/src/index.ts:88
//     const lowest = task.defaultEffort === 'lowest' ? levels?.[0] : undefined
//   packages/llm/llm-deepseek/README.md:111
//     "Exact-model metadata lists `off`, `low`, `high`, and `max` in increasing
//      effort order" —— 即 **off 是最低档**
// 本内核对应：engine.h:141-154 ReasoningRank none<low<medium<high（none 是有效档位），
//   CurrentLlm 默认就是 none。所以 lowest <- none（对应上游 off）。

RUN_TEST(AuxTitle040_BUG1_EffortUnsetMustBeNone) {
  aux::TaskConfig task;  // 未指定
  std::string effort;
  std::string warning;
  // cap=high：模型支持 off/low/med/high -> 最低是 none（当前实现错误地给 low）。
  EXPECT_TRUE(aux::ResolveEffort(task, "high", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("none"));
  EXPECT_TRUE(aux::ResolveEffort(task, "medium", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("none"));
  EXPECT_TRUE(aux::ResolveEffort(task, "low", "p/m", &effort, &warning).ok());
  EXPECT_EQ(effort, std::string("none"));
}

RUN_TEST(AuxTitle040_BUG1_ExplicitNoneMustBeAccepted) {
  // 显式 reasoningEffort=none（= 上游 off）：任何 cap 都支持它，不能被拒。
  for (const char* cap : {"none", "low", "medium", "high"}) {
    aux::TaskConfig task;
    task.reasoning_effort = "none";
    std::string effort;
    std::string warning;
    const dsh::Status st = aux::ResolveEffort(task, cap, "p/m", &effort, &warning);
    EXPECT_TRUE(st.ok());
    EXPECT_EQ(effort, std::string("none"));
  }
}

RUN_TEST(AuxTitle040_BUG2_CandidatesParseProviderModelPair) {
  // 设置层把 candidates 存成 "provider/model" 字符串数组；解析必须按**第一个 /**
  // 分割（model id 里可能再含 '/'，如 openrouter 的 "x-ai/grok"）。
  aux::CommonConfig common;
  dsh::Json node(dsh::JsonObject{});
  dsh::JsonArray list;
  list.push_back(dsh::Json(std::string("openrouter/x-ai/grok")));
  node["candidates"] = dsh::Json(std::move(list));
  const dsh::Status st = aux::ReadCommonConfig(node, &common);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(common.candidates.size(), static_cast<std::size_t>(1));
  if (!common.candidates.empty()) {
    EXPECT_EQ(common.candidates[0].provider, std::string("openrouter"));
    EXPECT_EQ(common.candidates[0].model, std::string("x-ai/grok"));
  }
}
// ---------------------------------------------------------------- 预派发日志事件

RUN_TEST(AuxTitle040_TitleLlmRequestDataShape) {
  // 上游 session-title-llm/src/index.ts:247 的 append 载荷：
  //   { titleProvider, messageSeqs, route:{provider,model}, system, messages, maxTokens,
  //     ...reasoningEffort 存在时 }
  const std::vector<std::int64_t> seqs{7};
  const dsh::Json data = dsh::auxiliary::TitleLlmRequestData(
      std::string(dsh::auxiliary::kTitleProviderId), seqs, "prov-a", "model-x", "SYSTEM PROMPT",
      "{\"frame\":true}", 4096, "low");
  EXPECT_EQ(data.get_string("titleProvider"), std::string(dsh::auxiliary::kTitleProviderId));
  // messageSeqs 是被引用的 user/message 的 seq 数组。
  const dsh::Json* message_seqs = data.find("messageSeqs");
  EXPECT_TRUE(message_seqs != nullptr && message_seqs->is_array());
  if (message_seqs != nullptr && message_seqs->is_array()) {
    EXPECT_EQ(message_seqs->array().size(), static_cast<std::size_t>(1));
    // 数组元素是裸数字（不是带键的对象），所以用 as_double 取数值比较。
    EXPECT_EQ(message_seqs->array()[0].as_double(-1), double(7));
  }
  // route 是 {provider, model} 精确路由。
  const dsh::Json* route = data.find("route");
  EXPECT_TRUE(route != nullptr && route->is_object());
  if (route != nullptr && route->is_object()) {
    EXPECT_EQ(route->get_string("provider"), std::string("prov-a"));
    EXPECT_EQ(route->get_string("model"), std::string("model-x"));
  }
  EXPECT_EQ(data.get_string("system"), std::string("SYSTEM PROMPT"));
  EXPECT_EQ(data.get_int64("maxTokens", 0), std::int64_t(4096));
  EXPECT_EQ(data.get_string("reasoningEffort"), std::string("low"));
}

RUN_TEST(AuxTitle040_TitleLlmRequestDataMessagesShape) {
  // messages 只有一条用户消息：
  //   { content: [{type:'text', text:<帧>}], source:{kind:'dsh-session-title-llm'} }
  const std::vector<std::int64_t> seqs{3};
  const dsh::Json data = dsh::auxiliary::TitleLlmRequestData(
      std::string(dsh::auxiliary::kTitleProviderId), seqs, "p", "m", "sys", "FRAMED", 4096, "");
  const dsh::Json* messages = data.find("messages");
  EXPECT_TRUE(messages != nullptr && messages->is_array());
  if (messages == nullptr || !messages->is_array()) return;
  EXPECT_EQ(messages->array().size(), static_cast<std::size_t>(1));
  const dsh::Json& message = messages->array()[0];
  const dsh::Json* content = message.find("content");
  EXPECT_TRUE(content != nullptr && content->is_array());
  if (content != nullptr && content->is_array()) {
    EXPECT_EQ(content->array().size(), static_cast<std::size_t>(1));
    EXPECT_EQ(content->array()[0].get_string("type"), std::string("text"));
    EXPECT_EQ(content->array()[0].get_string("text"), std::string("FRAMED"));
  }
  const dsh::Json* source = message.find("source");
  EXPECT_TRUE(source != nullptr && source->is_object());
  if (source != nullptr && source->is_object()) {
    EXPECT_EQ(source->get_string("kind"), std::string("dsh-session-title-llm"));
  }
  // messages 里**不**含 system：system 是独立的顶层字段（与上游一致）。
  EXPECT_TRUE(message.find("role") == nullptr);
}

RUN_TEST(AuxTitle040_TitleLlmRequestDataOmitsAbsentEffort) {
  // 上游 `...reasoningEffort === undefined ? {} : {reasoningEffort}`：
  // 未指定时**整个键缺席**（不写空串、不写 null）。
  const std::vector<std::int64_t> seqs{1};
  const dsh::Json data = dsh::auxiliary::TitleLlmRequestData(
      std::string(dsh::auxiliary::kTitleProviderId), seqs, "p", "m", "sys", "frame", 4096, "");
  EXPECT_TRUE(data.find("reasoningEffort") == nullptr);
  // 显式给了就必须在。
  const dsh::Json with_effort = dsh::auxiliary::TitleLlmRequestData(
      std::string(dsh::auxiliary::kTitleProviderId), seqs, "p", "m", "sys", "frame", 4096, "none");
  EXPECT_TRUE(with_effort.find("reasoningEffort") != nullptr);
  EXPECT_EQ(with_effort.get_string("reasoningEffort"), std::string("none"));
}

RUN_TEST(AuxTitle040_TitleLlmRequestDataKeyOrder) {
  // 键序照上游对象字面量（持久化目录/探针按这个顺序对拍）。
  const std::vector<std::int64_t> seqs{2};
  const dsh::Json data = dsh::auxiliary::TitleLlmRequestData(
      std::string(dsh::auxiliary::kTitleProviderId), seqs, "p", "m", "sys", "frame", 4096, "high");
  const std::string dumped = data.dump();
  const std::size_t at_title_provider = dumped.find("\"titleProvider\"");
  const std::size_t at_message_seqs = dumped.find("\"messageSeqs\"");
  const std::size_t at_route = dumped.find("\"route\"");
  const std::size_t at_system = dumped.find("\"system\"");
  const std::size_t at_messages = dumped.find("\"messages\"");
  const std::size_t at_max_tokens = dumped.find("\"maxTokens\"");
  const std::size_t at_effort = dumped.find("\"reasoningEffort\"");
  EXPECT_TRUE(at_title_provider < at_message_seqs);
  EXPECT_TRUE(at_message_seqs < at_route);
  EXPECT_TRUE(at_route < at_system);
  EXPECT_TRUE(at_system < at_messages);
  EXPECT_TRUE(at_messages < at_max_tokens);
  EXPECT_TRUE(at_max_tokens < at_effort);
}