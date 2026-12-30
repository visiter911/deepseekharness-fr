// 辅助模型 + 会话标题 LLM 的纯逻辑层：见 include/dsh/core/auxiliary_title.h 的口径。

#include "dsh/auxiliary/auxiliary_title.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "dsh/session/title.h"

namespace dsh {
namespace auxiliary {
namespace {

// 推理等级的排序（none < low < medium < high）。
int EffortRank(const std::string& value) {
  if (value == "low") return 1;
  if (value == "medium") return 2;
  if (value == "high") return 3;
  return 0;  // none / 空串 / 未配置
}

std::string RankEffort(int rank) {
  switch (rank) {
    case 1: return "low";
    case 2: return "medium";
    case 3: return "high";
    default: return "none";
  }
}

/// 从 {provider, model} 对象读精确路由；不是合法对象时返回 false。
bool ReadExact(const Json& node, Route* out) {
  if (!node.is_object()) return false;
  const std::string provider = node.get_string("provider");
  const std::string model = node.get_string("model");
  if (provider.empty() || model.empty()) return false;
  out->provider = provider;
  out->model = model;
  return true;
}

}  // namespace

Status ReadCommonConfig(const Json& value, CommonConfig* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  CommonConfig result;
  result.candidates.push_back(Route{kDefaultCandidateProvider0, kDefaultCandidateModel0});
  result.candidates.push_back(Route{kDefaultCandidateProvider1, kDefaultCandidateModel1});
  if (!value.is_object()) {
    *out = std::move(result);
    return Status();
  }
  // model：'automatic' 或精确路由；缺省 automatic。
  if (const Json* model = value.find("model"); model != nullptr) {
    if (model->is_string()) {
      // 合法字符串：'automatic'（上游 z.union(['automatic', exact])）与 'fixed'。
      // 'fixed' 是本内核设置层的形状（settings schema 用 UnionField，固定路由拆到
      // provider / model_id 两个字符串字段，见 settings/endpoints.cc 的 auxiliary-model），
      // 这里折算回精确路由，保证「设置写的」与「逻辑吃的」是同一套语义。
      const std::string text = model->as_string();
      if (text == "fixed") {
        Route fixed;
        fixed.provider = value.get_string("provider");
        fixed.model = value.get_string("model_id");
        if (fixed.provider.empty() || fixed.model.empty()) {
          return Status::Error(ErrorCode::kLlmInvalidConfig,
                               "auxiliary-model.model=fixed needs provider and model_id");
        }
        result.automatic = false;
        result.fixed = std::move(fixed);
      } else if (text == "automatic") {
        result.automatic = true;
      } else {
        return Status::Error(ErrorCode::kLlmInvalidConfig,
                             "auxiliary-model.model must be 'automatic', 'fixed' "
                             "or {provider,model}");
      }
    } else {
      Route fixed;
      if (!ReadExact(*model, &fixed)) {
        return Status::Error(ErrorCode::kLlmInvalidConfig,
                             "auxiliary-model.model must be 'automatic' or {provider,model}");
      }
      result.automatic = false;
      result.fixed = std::move(fixed);
    }
  }
  // candidates：有序精确路由；缺席 = 上游默认两条；显式空数组 = 没有候选。
  if (const Json* candidates = value.find("candidates"); candidates != nullptr) {
    if (!candidates->is_array()) {
      return Status::Error(ErrorCode::kLlmInvalidConfig,
                           "auxiliary-model.candidates must be an array of {provider,model}");
    }
    result.candidates.clear();
    for (const Json& item : candidates->array()) {
      Route route;
      // 同一个列表要能被两种写入形状喂进来：
      //   * 对象 {provider,model} —— 上游 Cordis 配置的原生形状；
      //   * 字符串 "provider/model" —— 本内核设置层用的形状（settings schema 的数组
      //     元素是 string，表单才好渲染；见 settings/endpoints.cc 的 auxiliary-model 段）。
      bool ok = false;
      if (item.is_object()) {
        ok = ReadExact(item, &route);
      } else if (item.is_string()) {
        const std::string text = item.as_string();
        const std::size_t slash = text.find('/');
        if (slash != std::string::npos && slash > 0 && slash + 1 < text.size()) {
          route.provider = text.substr(0, slash);
          route.model = text.substr(slash + 1);
          ok = true;
        }
      }
      if (!ok) {
        return Status::Error(ErrorCode::kLlmInvalidConfig,
                             "auxiliary-model.candidates entries need {provider,model} "
                             "or a \"provider/model\" string");
      }
      result.candidates.push_back(std::move(route));
    }
  }
  result.reasoning_effort = value.get_string("reasoningEffort");
  *out = std::move(result);
  return Status();
}

Status ReadTaskConfig(const Json& value, TaskConfig* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  TaskConfig result;
  if (value.is_object()) {
    if (const Json* model = value.find("model"); model != nullptr) {
      if (model->is_string()) {
        const std::string kind = model->as_string();
        // 上游 slot.ts 的 z.union(['auxiliary','primary', exact])，外加本内核设置层的
        // 'fixed'（固定路由拆成 provider / model_id 两个字段）。
        if (kind == "fixed") {
          Route fixed;
          fixed.provider = value.get_string("provider");
          fixed.model = value.get_string("model_id");
          if (fixed.provider.empty() || fixed.model.empty()) {
            return Status::Error(ErrorCode::kLlmInvalidConfig,
                                 "auxiliary-model-session-title.model=fixed needs provider "
                                 "and model_id");
          }
          result.model_kind = "fixed";
          result.fixed = std::move(fixed);
        } else if (kind == "auxiliary" || kind == "primary") {
          result.model_kind = kind;
        } else {
          return Status::Error(ErrorCode::kLlmInvalidConfig,
                               "auxiliary-model-session-title.model must be 'auxiliary', "
                               "'primary', 'fixed' or {provider,model}");
        }
      } else {
        Route fixed;
        if (!ReadExact(*model, &fixed)) {
          return Status::Error(ErrorCode::kLlmInvalidConfig,
                               "auxiliary-model-session-title.model must be 'auxiliary', 'primary' "
                               "or {provider,model}");
        }
        result.model_kind = "fixed";
        result.fixed = std::move(fixed);
      }
    }
    result.reasoning_effort = value.get_string("reasoningEffort");
  }
  *out = std::move(result);
  return Status();
}

Status ResolveRoute(const CommonConfig& common, const TaskConfig& task,
                    const ResolveEnv& env, Resolved* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  // 任务固定路由：直接用（不经共用，也不看主模型）。
  if (task.model_kind == "fixed") {
    if (task.fixed.empty()) {
      return Status::Error(ErrorCode::kLlmInvalidConfig,
                           "auxiliary-model-session-title.model pins an empty route");
    }
    out->route = task.fixed;
    out->source = "fixed";
    return Status();
  }
  // 任务 primary：跟随当前主模型。
  if (task.model_kind == "primary") {
    if (env.primary.empty()) {
      return Status::Error(ErrorCode::kLlmModelUnsupported,
                           "Select a primary model or set an auxiliary model.");
    }
    out->route = env.primary;
    out->source = "primary";
    return Status();
  }
  // 任务 auxiliary（缺省）：跟随共用。
  if (!common.automatic) {
    if (common.fixed.empty()) {
      return Status::Error(ErrorCode::kLlmInvalidConfig,
                           "auxiliary-model.model pins an empty route");
    }
    out->route = common.fixed;
    out->source = "auxiliary";
    return Status();
  }
  // automatic：按 candidates 顺序，只有 provider 不存在/未列出该 model 才继续。
  for (const Route& candidate : common.candidates) {
    if (candidate.empty()) continue;
    if (env.has_model == nullptr || !env.has_model(candidate.provider, candidate.model)) continue;
    out->route = candidate;
    out->source = "automatic";
    return Status();
  }
  // 全部未命中 -> 回落主模型；没有主模型才是 AUXILIARY_MODEL_UNAVAILABLE。
  if (env.primary.empty()) {
    return Status::Error(ErrorCode::kLlmModelUnsupported,
                         "Select a primary model or set an auxiliary model.");
  }
  out->route = env.primary;
  out->source = "automatic";
  out->detail = "no auxiliary candidate is available; followed the primary model";
  return Status();
}

Status ResolveEffort(const TaskConfig& task, const std::string& cap,
                     const std::string& model_label, std::string* effort_out,
                     std::string* warning_out) {
  if (effort_out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "effort_out is null");
  }
  if (warning_out != nullptr) warning_out->clear();
  // ---- 任务显式等级：适用于任何来源 ----
  if (!task.reasoning_effort.empty()) {
    const int want = EffortRank(task.reasoning_effort);
    // 本内核的等级表 none(0) < low(1) < medium(2) < high(3)。
    // **none 是有效的最低档**（上游 efforts[0] 就是 'off'，对应这里的 none）：
    // 任何模型都「支持不用思考」，所以显式 none 恒被接受 —— 早先写成
    // `want >= 1` 会把显式 none 判成不支持，是错的（BUG-1）。
    const bool known = task.reasoning_effort == "none" || want > 0;
    const int limit = EffortRank(cap);
    // cap=none 表示模型不支持思考：只接受 none 本身；cap>none 支持到该档（含更低档）。
    const bool supported = known && want <= limit;
    if (supported) {
      *effort_out = task.reasoning_effort;
      return Status();
    }
    // 上游：只有「继承共用等级」的任务才容忍回落到最低；session-title 的
    // defaultEffort 是 'lowest'，不是 inherit，所以**发送前失败**。
    return Status::Error(ErrorCode::kLlmUnsupportedReasoningEffort,
                         std::string(kSessionTitleTaskId) + ": " + model_label +
                             " does not support reasoning effort \"" + task.reasoning_effort + "\"");
  }
  // ---- 未指定：用模型支持的**最低**等级（忽略共用等级）----
  // 最低档**恒为 none**：它不依赖模型能力上限（上游 lowest = efforts[0] = 'off'）。
  // 早先按 cap 判断「支持思考就发 low」是错的（BUG-1）：那等于给标题请求默认开思考，
  // 与上游「用最低档」相反。cap 只影响**显式档位**是否被接受，不影响这个默认值。
  (void)cap;
  *effort_out = std::string(RankEffort(0));  // "none"
  return Status();
}

std::string TitleSystemPrompt(std::size_t target_words, std::size_t target_cjk_chars) {
  // 逐句照抄上游 systemPrompt（session-title-first-prompt-llm/src/index.ts）。
  std::string out;
  out += "Create a concise title for an AI coding-assistant session from the supplied messages.";
  out += "\nReturn only the title on one line, **in plain text of natural language**, with no ";
  out += "quotes, prefix, explanation, Markdown, XML, or terminal control codes. No code is allowed.";
  out += "\nUse the language of the messages.";
  out += "\nAim for about " + std::to_string(target_words) +
         " words in non-CJK languages or " + std::to_string(target_cjk_chars) +
         " CJK characters.";
  out += "\nIf the messages give little to name, still return a short best-effort title, ";
  out += "such as Greeting, instead of explaining.";
  return out;
}

std::string FrameTitleMessages(
    const std::vector<std::pair<std::int64_t, std::string>>& messages) {
  // 上游 frameMessages：JSON 数组，用户文本不会破坏结构分隔符。
  JsonArray array;
  for (const auto& message : messages) {
    JsonObject item;
    item.emplace_back("seq", Json(static_cast<double>(message.first)));
    item.emplace_back("text", Json(message.second));
    array.push_back(Json(std::move(item)));
  }
  return std::string("Generate the session title from this JSON array of messages:\n") +
         Json(std::move(array)).dump();
}

std::string TitleFromOutput(const std::string& text) {
  // 首个非空行（上游 split(/\r?\n/).map(trim).find(len>0)）。
  std::string line;
  std::size_t start = 0;
  while (start <= text.size()) {
    std::size_t end = text.find('\n', start);
    if (end == std::string::npos) end = text.size();
    std::string candidate = text.substr(start, end - start);
    if (!candidate.empty() && candidate.back() == '\r') candidate.pop_back();
    // trim（JS 的 trim 覆盖空白集；这里足够：空格/制表/换页）。
    auto is_space = [](char c) {
      return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v';
    };
    std::size_t begin = 0;
    while (begin < candidate.size() && is_space(candidate[begin])) ++begin;
    std::size_t last = candidate.size();
    while (last > begin && is_space(candidate[last - 1])) --last;
    candidate = candidate.substr(begin, last - begin);
    if (!candidate.empty()) {
      line = std::move(candidate);
      break;
    }
    if (end >= text.size()) break;
    start = end + 1;
  }
  if (line.empty()) return std::string();
  // 去整行星号强调：`**Title**` / `*Title*` / `***Title***`。
  // 上游 EMPHASIS_WRAPPER = /^(?<marker>\*{1,3})(?<inner>\S(?:.*\S)?)\k<marker>$/u
  // 且 inner 里再含 marker 时不算（防止把 `*a*b` 当强调剥掉）。
  std::size_t stars = 0;
  while (stars < line.size() && line[stars] == '*') ++stars;
  if (stars >= 1 && stars <= 3 && line.size() > 2 * stars &&
      line.compare(line.size() - stars, stars, std::string(stars, '*')) == 0) {
    const std::string inner = line.substr(stars, line.size() - 2 * stars);
    const std::string marker(stars, '*');
    // inner 必须以非空白开头且结尾（上游 \S ... \S）。
    if (!inner.empty() && inner.front() != ' ' && inner.front() != '\t' &&
        inner.back() != ' ' && inner.back() != '\t' &&
        inner.find(marker) == std::string::npos) {
      return inner;
    }
  }
  return line;
}

Json TitleLlmRequestData(const std::string& title_provider,
                         const std::vector<std::int64_t>& message_seqs,
                         const std::string& provider, const std::string& model,
                         const std::string& system, const std::string& frame,
                         std::int64_t max_tokens, const std::string& reasoning_effort) {
  // 键序照上游对象字面量（JSON 语义与键序无关，但持久化目录与探针按这个顺序对拍）：
  //   titleProvider, messageSeqs, route, system, messages, maxTokens, [reasoningEffort]
  JsonObject data;
  data.emplace_back("titleProvider", Json(title_provider));
  {
    JsonArray seqs;
    seqs.reserve(message_seqs.size());
    for (std::int64_t seq : message_seqs) seqs.push_back(Json(seq));
    data.emplace_back("messageSeqs", Json(std::move(seqs)));
  }
  {
    JsonObject route;
    route.emplace_back("provider", Json(provider));
    route.emplace_back("model", Json(model));
    data.emplace_back("route", Json(std::move(route)));
  }
  data.emplace_back("system", Json(system));
  {
    // messages: Message[] —— 只有一条用户消息（上游 createUserMessage）。
    JsonObject block;
    block.emplace_back("type", Json(std::string("text")));
    block.emplace_back("text", Json(frame));
    JsonArray content;
    content.push_back(Json(std::move(block)));
    JsonObject source;
    source.emplace_back("kind", Json(std::string("dsh-session-title-llm")));
    JsonObject message;
    message.emplace_back("content", Json(std::move(content)));
    message.emplace_back("source", Json(std::move(source)));
    JsonArray messages;
    messages.push_back(Json(std::move(message)));
    data.emplace_back("messages", Json(std::move(messages)));
  }
  data.emplace_back("maxTokens", Json(max_tokens));
  // 条件展开：上游 `...reasoningEffort === undefined ? {} : {reasoningEffort}`，
  // 未指定时**整个键缺席**（不写空串、不写 null）。
  if (!reasoning_effort.empty()) {
    data.emplace_back("reasoningEffort", Json(reasoning_effort));
  }
  return Json(JsonObject(std::move(data)));
}
Status TitleFromResponse(const std::string& text, bool saw_tool_call,
                         TitleFinish finish, std::size_t max_bytes,
                         std::string* title_out) {
  if (title_out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "title_out is null");
  switch (finish) {
    case TitleFinish::kStop:
      break;
    case TitleFinish::kToolCalls:
      return Status::Error(ErrorCode::kLlmUnsupportedContent,
                           "session-title-llm: title output must contain text only");
    case TitleFinish::kMaxTokens:
      return Status::Error(ErrorCode::kLlmUnsupportedContent,
                           "session-title-llm: title output reached maxOutputTokens");
    case TitleFinish::kAborted:
      return Status::Error(ErrorCode::kLlmAborted, "session-title-llm: title request aborted");
    case TitleFinish::kError:
    case TitleFinish::kUnknown:
    default:
      return Status::Error(ErrorCode::kGatewayInternal,
                           "session-title-llm: title request ended without a usable finish reason");
  }
  if (saw_tool_call) {
    return Status::Error(ErrorCode::kLlmUnsupportedContent,
                         "session-title-llm: title output must contain text only");
  }
  const std::string title = NormalizeSessionTitle(TitleFromOutput(text), max_bytes);
  if (title.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "session-title-llm: title model produced no text");
  }
  *title_out = title;
  return Status();
}

}  // namespace auxiliary
}  // namespace dsh