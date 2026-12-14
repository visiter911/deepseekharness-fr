// SPDX-License-Identifier: Apache-2.0
// src/workflow/tool.cc —— 模型侧 workflow 工具（schema / 参数校验 / 前台信封 / 渲染）。
//
// 逐行对照：（路径相对 node_modules/@deepseek-ai/dsh-tool-workflow/src/index.ts）
//   DESCRIPTION        :158-166（逐字，含 agent/pipeline/parallel 三条钩子说明）
//   parameters         :334-377（script/meta/args/run_in_background 四键与全部子键）
//   output.schema      :378-401（oneOf 两支；不进声明面 —— OpenAI 形状没有 output 键）
//   output.render      :402-407（前台 renderResult / 后台一句话）
//   execute            :409-483
//     :410-416  exec.agent 缺失就 throw（不猜调用方）
//     :417-431  run_in_background 分支（:418-420 的 disabled 拒绝、:426 startBackgroundRun）
//     :433-442  engine.start 同步校验（失败即 isError）
//     :443-445  recordsRun 判定 + recorder.start（必须在引擎发布成员事件之前）
//     :453-467  前台路径：await result -> stopReasonError -> 前台信封
//     :468-482  finally：dispose -> recorder.finish -> recorder.abandon
//   stopReasonError    :197-210
//   renderResult       :239-246
//   presentWorkflowCall:181-187 / presentWorkflowResult :190-194
//   startBackgroundRun :263-316
//
// 参数校验的错误文案逐字照 dsh-tools/src/schema.ts:461-471（ToolArgsError）与
// dsh-tools/src/json-schema.ts 的违规措辞（:564 missing required property、
// :556 must be an object、:607 must be a string、:590 must be an array、
// :624 must be a boolean）；路径规则见 :417-424（根路径的诊断名是 arguments，
// 属性路径在根上不加前导点）。
#include "dsh/workflow/tool.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <string>
#include <mutex>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/workflow/events.h"
#include "dsh/workflow/meta.h"

namespace dsh::workflow {
namespace {

// ---------------------------------------------------------------- 原版 DESCRIPTION
//
// 逐字照 index.ts:158-166（含破折号与反引号）。原版是模板字面量；这里用 C++ 原始
// 字符串字面量承载，两者内容字节一致（探针里有断言）。
const char* const kDescription = R"WF(Run a JavaScript workflow script that orchestrates subagents at scale. Use this for work that fans out across many independent pieces — an audit over many files, a migration, multi-angle research, adversarial verification of findings — where you write the orchestration as a script instead of delegating turn by turn.

Script-body hooks:
- `agent(prompt, opts?): Promise<any>` — run one subagent to completion. Without `opts.schema` it resolves to the child's final text; with `opts.schema` (an object-rooted JSON Schema using ONLY type/properties/required/additionalProperties/items/enum/const/oneOf) it resolves to the validated object. Resolves `null` when the child fails (filter with `.filter(Boolean)`). Other opts: `label` (display), `phase` (progress group), and independent `provider`/`model` LLM target overrides.
- `pipeline(items, ...stages): Promise<any[]>` — run each item through the stages independently with NO barrier between stages (prefer this for multi-stage work). Each stage receives `(prev, item, index)`. A stage throw drops that ITEM to `null` and skips its remaining stages.
- `parallel(thunks): Promise<any[]>` — run zero-argument functions concurrently and await ALL of them (a barrier; use only when a stage genuinely needs every prior result together). A throwing thunk resolves to `null`.
- `phase(title)` — start a progress phase; `log(message)` — narrate progress; `args` — the tool call's `args` input, verbatim.

Misused hooks (bad arguments, unknown options, unsupported schemas, tripped caps) end the whole script instead of producing `null`. The script has no filesystem, network, timer, or Node.js APIs; the agents do the work.)WF";

// ---------------------------------------------------------------- 参数校验
//
// 逐条复刻 dsh-tools 的隐式参数 schema 校验（schema.ts:479-481 ->
// json-schema.ts 的 validateJsonSchemaValue）。只覆盖本工具声明里出现的节点类型
// （object/array/string/boolean）；其它类型在本 schema 里不存在，多写就是自创。

/// 原版 propertyPath（json-schema.ts:422-424）：根（空路径）上加子键不加点。
std::string PropertyPath(const std::string& path, const std::string& key) {
  return path.empty() ? key : path + "." + key;
}

/// 原版 diagnosticPath（json-schema.ts:417-419）：根路径的诊断名是 arguments。
std::string DiagnosticPath(const std::string& path) {
  return path.empty() ? "arguments" : path;
}

// 原版 json-schema.ts:564 的必填缺失文案。
std::string MissingRequired(const std::string& path, const std::string& key) {
  return "missing required property \"" + PropertyPath(path, key) + "\"";
}

// 原版 json-schema.ts:556 的对象文案。
std::string MustBeObject(const std::string& path) {
  return "\"" + DiagnosticPath(path) + "\" must be an object";
}

// 原版 json-schema.ts:607 的字符串文案。
std::string MustBeString(const std::string& path) {
  return "\"" + DiagnosticPath(path) + "\" must be a string";
}

// 原版 json-schema.ts:590 的数组文案。
std::string MustBeArray(const std::string& path) {
  return "\"" + DiagnosticPath(path) + "\" must be an array";
}

// 原版 json-schema.ts:624 的布尔文案。
std::string MustBeBoolean(const std::string& path) {
  return "\"" + DiagnosticPath(path) + "\" must be a boolean";
}

/// 校验 meta 对象（原版 parameters.meta：index.ts:341-365）。
/// additionalProperties 是 true，所以未知键在这里**不**报错（交给 ValidateMeta 报
/// META_INVALID，与原版两层校验同序：先 schema.ts 的 ToolArgsError，后 meta.ts 的
/// WorkflowError）。
void ValidateMetaArgs(const Json& meta, const std::string& path,
                      std::vector<std::string>* violations) {
  if (!meta.is_object()) {
    violations->push_back(MustBeObject(path));
    return;
  }
  // 原版 json-schema.ts:561-566：required 先于子节点收集（顺序即违规清单顺序）。
  if (meta.find("name") == nullptr) violations->push_back(MissingRequired(path, "name"));
  if (meta.find("description") == nullptr) {
    violations->push_back(MissingRequired(path, "description"));
  }
  // 原版 :567-571：子节点按 properties 声明顺序求值。
  const Json* name = meta.find("name");
  if (name != nullptr && !name->is_string()) {
    violations->push_back(MustBeString(PropertyPath(path, "name")));
  }
  const Json* description = meta.find("description");
  if (description != nullptr && !description->is_string()) {
    violations->push_back(MustBeString(PropertyPath(path, "description")));
  }
  const Json* when_to_use = meta.find("whenToUse");
  if (when_to_use != nullptr && !when_to_use->is_string()) {
    violations->push_back(MustBeString(PropertyPath(path, "whenToUse")));
  }
  const Json* phases = meta.find("phases");
  if (phases == nullptr) return;
  const std::string phases_path = PropertyPath(path, "phases");
  if (!phases->is_array()) {
    violations->push_back(MustBeArray(phases_path));
    return;
  }
  // 原版 :588-603：数组的 items 逐项求值，路径形如 meta.phases[0]。
  const JsonArray& entries = phases->array();
  for (std::size_t index = 0; index < entries.size(); ++index) {
    const std::string item_path = phases_path + "[" + std::to_string(index) + "]";
    const Json& phase = entries[index];
    if (!phase.is_object()) {
      violations->push_back(MustBeObject(item_path));
      continue;
    }
    // 原版 :350-363：phases.items 的 properties 是 title/detail/provider/model，title 必填。
    if (phase.find("title") == nullptr) {
      violations->push_back(MissingRequired(item_path, "title"));
    }
    const Json* title = phase.find("title");
    if (title != nullptr && !title->is_string()) {
      violations->push_back(MustBeString(PropertyPath(item_path, "title")));
    }
    const Json* detail = phase.find("detail");
    if (detail != nullptr && !detail->is_string()) {
      violations->push_back(MustBeString(PropertyPath(item_path, "detail")));
    }
    const Json* provider = phase.find("provider");
    if (provider != nullptr && !provider->is_string()) {
      violations->push_back(MustBeString(PropertyPath(item_path, "provider")));
    }
    const Json* model = phase.find("model");
    if (model != nullptr && !model->is_string()) {
      violations->push_back(MustBeString(PropertyPath(item_path, "model")));
    }
  }
}

/// 校验一次工具调用的 args（原版 defineTool 的隐式参数对象）。
/// @returns 违规清单；空表示合法。
std::vector<std::string> ValidateArgs(const Json& args) {
  std::vector<std::string> violations;
  // 原版隐式根是 object 且**开放**（parameterSchemaSpecToJsonSchema 不写
  // additionalProperties，见 schema.ts:450-459），所以多余的顶层键不报错。
  if (!args.is_object()) {
    violations.push_back(MustBeObject(std::string()));
    return violations;
  }
  // 原版 :561-566：script / meta 两个必填。
  if (args.find("script") == nullptr) {
    violations.push_back(MissingRequired(std::string(), "script"));
  }
  if (args.find("meta") == nullptr) {
    violations.push_back(MissingRequired(std::string(), "meta"));
  }
  // 原版 :567-571：子节点按声明顺序（script / meta / args / run_in_background）。
  const Json* script = args.find("script");
  if (script != nullptr && !script->is_string()) {
    violations.push_back(MustBeString("script"));
  }
  const Json* meta = args.find("meta");
  if (meta != nullptr) ValidateMetaArgs(*meta, "meta", &violations);
  // args 参数：type object + additionalProperties true（:366-370）。
  const Json* tool_args = args.find("args");
  if (tool_args != nullptr && !tool_args->is_object()) {
    violations.push_back(MustBeObject("args"));
  }
  // run_in_background：type boolean（:371-376；本内核 enableRunInBackground 恒 true）。
  const Json* background = args.find("run_in_background");
  if (background != nullptr && !background->is_bool()) {
    violations.push_back(MustBeBoolean("run_in_background"));
  }
  return violations;
}
// ---------------------------------------------------------------- JSON.stringify(v, null, 2)
//
// 原版 renderResult（index.ts:241）用 JSON.stringify(value, null, 2) 渲染返回值。
// 内核的 Json::dump() 是紧凑输出（foundation/json.cc:145-172），所以这里实现一份
// 两空格缩进的等价渲染器。规则与 JSON.stringify 一致：
//   * 空对象 -> {}，空数组 -> []（单行）；
//   * 非空容器按行展开，逗号 + 换行；
//   * 字符串转义沿用内核的 JSON 转义口径（json.cc:108-130）。
void PrettyDump(const Json& value, int depth, std::string* out) {
  switch (value.type()) {
    case Json::Type::kNull:
      *out += "null";
      return;
    case Json::Type::kBool:
      *out += value.as_bool() ? "true" : "false";
      return;
    case Json::Type::kNumber:
    case Json::Type::kString:
      *out += value.dump();  // 紧凑文本与缩进无关
      return;
    case Json::Type::kArray: {
      const JsonArray& entries = value.array();
      if (entries.empty()) {
        *out += "[]";
        return;
      }
      *out += "[\n";
      for (std::size_t i = 0; i < entries.size(); ++i) {
        out->append(static_cast<std::size_t>(depth + 1) * 2, ' ');
        PrettyDump(entries[i], depth + 1, out);
        if (i + 1 != entries.size()) *out += ",";
        *out += "\n";
      }
      out->append(static_cast<std::size_t>(depth) * 2, ' ');
      *out += "]";
      return;
    }
    case Json::Type::kObject: {
      const JsonObject& entries = value.object();
      if (entries.empty()) {
        *out += "{}";
        return;
      }
      *out += "{\n";
      for (std::size_t i = 0; i < entries.size(); ++i) {
        out->append(static_cast<std::size_t>(depth + 1) * 2, ' ');
        *out += Json(entries[i].first).dump();  // 键名按同一套转义
        *out += ": ";
        PrettyDump(entries[i].second, depth + 1, out);
        if (i + 1 != entries.size()) *out += ",";
        *out += "\n";
      }
      out->append(static_cast<std::size_t>(depth) * 2, ' ');
      *out += "}";
      return;
    }
  }
}

std::string PrettyJson(const Json& value) {
  std::string out;
  PrettyDump(value, 0, &out);
  return out;
}

// ---------------------------------------------------------------- 声明构造辅助

Json Field(const char* type, const char* description) {
  JsonObject o;
  o.emplace_back("type", Json(std::string(type)));
  o.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(o)));
}

/// 原版 object 节点的编译产物（schema.ts:366-382 的装配顺序）：
/// type -> [description] -> additionalProperties -> properties -> required。
/// 键序不是猜的：node.type 在 :371 先赋值、copyAnnotations :372、additionalProperties
/// :373、properties 由后置 property-map 任务 :374-381 装上、required 由
/// property-map-tail（:284-289）最后装上。
Json ObjectSchema(JsonObject properties, std::vector<std::string> required,
                  const char* description = nullptr) {
  JsonObject node;
  node.emplace_back("type", Json(std::string("object")));
  if (description != nullptr) {
    node.emplace_back("description", Json(std::string(description)));
  }
  // meta / phases.item / args 三处都是 additionalProperties: true（index.ts:343/355/368）。
  node.emplace_back("additionalProperties", Json(true));
  node.emplace_back("properties", Json(JsonObject(std::move(properties))));
  if (!required.empty()) {
    JsonArray req;
    for (const std::string& key : required) req.emplace_back(Json(key));
    node.emplace_back("required", Json(std::move(req)));
  }
  return Json(JsonObject(std::move(node)));
}

}  // namespace

// ---------------------------------------------------------------- 工具声明

Json WorkflowTool::Declaration() {
  // ---- meta.phases.items（index.ts:350-363）：title 必填，detail/provider/model 可选----
  JsonObject phase_props;
  phase_props.emplace_back("title", Field("string",
      "The phase title phase() calls match by exact string."));
  phase_props.emplace_back("detail", Field("string",
      "Optional one-line description of the phase."));
  phase_props.emplace_back("provider", Field("string",
      "Optional provider override this phase is expected to use."));
  phase_props.emplace_back("model", Field("string",
      "Optional model override this phase is expected to use."));
  Json phases_items = ObjectSchema(std::move(phase_props), {"title"});

  // ---- meta.phases（index.ts:350-363）：type array + description + items ---- 
  // 键序 type -> description -> items（schema.ts:383-395：type 先、copyAnnotations 次、
  // items 由后置任务装上）。
  JsonObject phases_field;
  phases_field.emplace_back("type", Json(std::string("array")));
  phases_field.emplace_back("description",
      Json(std::string("Optional phase declarations matched by phase() calls.")));
  phases_field.emplace_back("items", std::move(phases_items));

  // ---- meta（index.ts:341-365）----
  JsonObject meta_props;
  meta_props.emplace_back("name", Field("string", "Short kebab-case workflow name."));
  meta_props.emplace_back("description", Field("string",
      "One-line description of what the workflow does."));
  meta_props.emplace_back("whenToUse", Field("string",
      "Optional guidance on when this workflow applies."));
  meta_props.emplace_back("phases", Json(JsonObject(std::move(phases_field))));
  const char* const meta_description = "The workflow identity as plain JSON, not code.";
  Json meta_schema = ObjectSchema(std::move(meta_props), {"name", "description"},
                                  meta_description);

  // ---- args（index.ts:366-370）：type object + additionalProperties true + description ---- 
  // 原版没有 properties（:366-370 只写三行），所以只有三个键。
  JsonObject args_field;
  args_field.emplace_back("type", Json(std::string("object")));
  args_field.emplace_back("description", Json(std::string(
      "Optional JSON input exposed to the script as the `args` global "
      "(wrap a bare list as a field, e.g. {\"files\": [...]}).")));
  args_field.emplace_back("additionalProperties", Json(true));

  // ---- script（index.ts:335-340）----
  // 说明由两段字符串拼接（:338-339）；原版 :339 的 this tool\'s 最终文本是 this tool's。
  const char* const script_description =
      "The plain JavaScript body, not TypeScript and without an `export const meta` "
      "statement; top-level await is allowed. End with `return <value>`; the "
      "JSON-serializable value is this tool's result.";

  // ---- run_in_background（index.ts:371-376）----
  JsonObject background_field;
  background_field.emplace_back("type", Json(std::string("boolean")));
  background_field.emplace_back("description", Json(std::string(
      "Run as a background job: return a job id immediately instead of waiting; "
      "the return value arrives with the completion notice.")));

  // ---- parameters 根（index.ts:334-377）----
  // 原版隐式根**不写** additionalProperties（schema.ts:450-459 只装
  // type/properties/required），键序 type -> properties -> required。
  JsonObject properties;
  properties.emplace_back("script", Field("string", script_description));
  properties.emplace_back("meta", std::move(meta_schema));
  properties.emplace_back("args", Json(JsonObject(std::move(args_field))));
  properties.emplace_back("run_in_background", Json(JsonObject(std::move(background_field))));
  JsonObject parameters;
  parameters.emplace_back("type", Json(std::string("object")));
  parameters.emplace_back("properties", Json(JsonObject(std::move(properties))));
  {
    JsonArray req;
    req.emplace_back(Json(std::string("script")));
    req.emplace_back(Json(std::string("meta")));
    parameters.emplace_back("required", Json(std::move(req)));
  }

  JsonObject fn;
  fn.emplace_back("name", Json(std::string(kDefaultWorkflowToolName)));
  fn.emplace_back("description", Json(std::string(kDescription)));
  fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  return Json(JsonObject(std::move(entry)));
}
// ---------------------------------------------------------------- 构造/析构

WorkflowTool::WorkflowTool(Deps deps) : deps_(std::move(deps)) {}
WorkflowTool::~WorkflowTool() = default;

// ---------------------------------------------------------------- 渲染

std::string WorkflowTool::RenderResult(const std::string& name,
                                       std::int64_t agents_started,
                                       const Json& value,
                                       std::int64_t max_result_chars) {
  // 原版 index.ts:239-246 逐字。
  const std::string rendered = PrettyJson(value);
  const std::size_t cap =
      max_result_chars <= 0 ? 0 : static_cast<std::size_t>(max_result_chars);
  std::string clipped;
  if (rendered.size() > cap) {
    // :242-244：`${rendered.slice(0, maxChars)}\n… [truncated: N more characters]`
    clipped = rendered.substr(0, cap) + "\n… [truncated: " +
              std::to_string(rendered.size() - cap) + " more characters]";
  } else {
    clipped = rendered;
  }
  // :245：`workflow "${name}" completed (${n} agent${n === 1 ? '' : 's'}).\nReturn value:\n${clipped}`
  return "workflow \"" + name + "\" completed (" + std::to_string(agents_started) +
         " agent" + (agents_started == 1 ? "" : "s") + ").\nReturn value:\n" + clipped;
}

std::string WorkflowTool::RenderBackgroundStart(const std::string& meta_name,
                                                const std::string& job_id) {
  // 原版 index.ts:405 逐字。
  return "workflow \"" + meta_name + "\" started in the background as job " + job_id +
         ". Its return value arrives with the completion notice; check on it with "
         "job_output, stop it with job_kill.";
}

std::string WorkflowTool::RenderCallTitle(const std::string& meta_name) {
  // 原版 index.ts:184：`workflow: ${args.meta.name}`。
  return "workflow: " + meta_name;
}

std::string WorkflowTool::StopReasonError(const WorkflowResult& result) {
  // 原版 index.ts:197-210 逐字。
  switch (result.stop_reason) {
    case WorkflowStopReason::kCompleted:
      return std::string();
    case WorkflowStopReason::kCancelled:
      return "workflow run was cancelled" +
             (result.has_error ? " (" + result.error + ")" : std::string());
    case WorkflowStopReason::kError:
      return "workflow run failed: " +
             (result.has_error ? result.error : std::string("unknown error"));
  }
  // 原版 :206-207 的 default 分支（闭集穷举不到，防御性）。
  return "workflow run ended abnormally (" +
         WorkflowStopReasonWire(result.stop_reason) + ")";
}

// ---------------------------------------------------------------- execute

tools::ToolResult WorkflowTool::Run(const std::string& session_id, const Json& args) {
  tools::ToolResult out;
  out.meta = Json(JsonObject{});

  // 原版 defineTool 的包装（schema.ts:598-601）：参数违规先于 execute 主体。
  {
    const std::vector<std::string> violations = ValidateArgs(args);
    if (!violations.empty()) {
      std::string joined;
      for (std::size_t i = 0; i < violations.size(); ++i) {
        if (i != 0) joined += "; ";
        joined += violations[i];
      }
      // ToolArgsError 的 message（schema.ts:467）-> pipeline.ts:719-726 的 Error: <message>。
      out.ok = false;
      out.text = "Error: invalid arguments: " + joined;
      out.meta["code"] = Json(std::string("invalid-arguments"));
      return out;
    }
  }

  // 原版 index.ts:410-416：没有调用方 Agent 就 throw，绝不猜。
  // 本内核的等价物是空 session_id（call_tool 一定带会话）。
  if (session_id.empty()) {
    out.ok = false;
    out.text = "Error: workflow tool requires a calling agent (exec.agent was undefined)";
    out.meta["code"] = Json(std::string("missing-caller"));
    return out;
  }

  const std::string script = args.get_string("script");
  const Json* meta_value = args.find("meta");
  const Json meta_json = meta_value != nullptr ? *meta_value : Json(JsonObject{});

  // ---- run_in_background 分支（index.ts:417-431）----
  //
  // **顺序关键**：原版 :417 的这段在 :436 的 engine.start **之前**，所以
  // 「配置禁用 / 没有 jobs 服务」这两条会先于 meta 校验报出来。照抄这个顺序：
  // 反过来的话，模型给了一个坏 meta 又要求后台跑，看到的错误就会和原版不同。
  const bool background = args.get_bool("run_in_background", false);
  if (background) {
    // :418-420：配置关了就直接拒（文案逐字）。
    if (!kDefaultEnableRunInBackground) {
      out.ok = false;
      out.text = "Error: run_in_background is disabled for this tool";
      out.meta["code"] = Json(std::string("BACKGROUND_DISABLED"));
      return out;
    }
    // :271-274：没有 jobs 服务就 throw，文案逐字。
    if (deps_.jobs == nullptr) {
      out.ok = false;
      out.text = "Error: background jobs unavailable: load @deepseek-ai/dsh-jobs and "
                 "@deepseek-ai/dsh-tool-jobs";
      out.meta["code"] = Json(std::string("BACKGROUND_UNAVAILABLE"));
      return out;
    }
  }

  // ---- 原版 workflow-ptc/src/meta.ts:76-82 validateMeta ----
  // 纯数据校验，不依赖 JS 运行时，所以内核自己做（与原版同序：engine.start 的
  // 第一件事，index.ts:135）。
  WorkflowMeta meta;
  {
    std::string error;
    if (!ValidateMeta(meta_json, &meta, &error)) {
      out.ok = false;
      out.text = "Error: " + error;  // WorkflowError message -> Error: <message>
      out.meta["code"] = Json(std::string("META_INVALID"));
      return out;
    }
  }

  // ---- 原版 workflow-ptc/src/index.ts:49 + :55-58 的 meta 语句检查 ----
  // 纯正则检查（不需要 JS 运行时），所以内核照做；文案逐字（:57）。
  {
    // 原版 META_STATEMENT = /^\s*export\s+const\s+meta\b/
    std::size_t at = 0;
    while (at < script.size() && (script[at] == ' ' || script[at] == '\t' ||
                                  script[at] == '\n' || script[at] == '\r' ||
                                  script[at] == '\f' || script[at] == '\v')) {
      ++at;
    }
    auto word_at = [&](std::size_t pos, const char* word) -> bool {
      const std::string_view w(word);
      if (script.compare(pos, w.size(), w) != 0) return false;
      // 原版 \b：词尾不能紧跟标识符字符。
      const std::size_t end = pos + w.size();
      if (end >= script.size()) return true;
      const char c = script[end];
      const bool ident = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                         (c >= '0' && c <= '9') || c == '_' || c == '$';
      return !ident;
    };
    auto skip_space = [&](std::size_t* pos) {
      while (*pos < script.size() &&
             (script[*pos] == ' ' || script[*pos] == '\t' || script[*pos] == '\n' ||
              script[*pos] == '\r' || script[*pos] == '\f' || script[*pos] == '\v')) {
        ++*pos;
      }
    };
    bool has_meta_statement = false;
    if (word_at(at, "export")) {
      std::size_t next = at + 6;
      skip_space(&next);
      if (word_at(next, "const")) {
        next += 5;
        skip_space(&next);
        if (word_at(next, "meta")) has_meta_statement = true;
      }
    }
    if (has_meta_statement) {
      out.ok = false;
      // 原版 :57 的文案逐字（含反引号）。
      out.text = "Error: workflow meta rides the `meta` request field, not the "
                 "script: remove the `export const meta = {...}` statement from the body";
      out.meta["code"] = Json(std::string("SCRIPT_PARSE"));
      return out;
    }
  }

  // ---- 原版 index.ts:436-445：engine.start 的同步校验 + 发布 ----
  //
  // 本内核没有执行引擎（见 tool.h 的差距清单），走到这里只有两种结局：
  //   * 没有引擎端口：如实回「引擎不可用」；
  //   * 有端口但 Start 失败：用它给的原版形状错误文案。
  // 不论哪种都**不写任何事件** —— 与原版同语义：engine.start 同步抛错时
  // recorder.start 还没被调用（:445 在 :436 之后），一条 durable 记录都不会有。
  if (deps_.engine == nullptr) {
    out.ok = false;
    // 文案的**句式**照原版自己的「缺件」提示（index.ts:273 的
    // 'background jobs unavailable: load @deepseek-ai/dsh-jobs and
    // @deepseek-ai/dsh-tool-jobs'）：这是原版对「组合里少装了某个服务」的既有措辞，
    // 不是新造协议（本内核确实既没有 dsh-workflow 也没有 dsh-workflow-ptc 的等价物）。
    out.text = "Error: workflow engine unavailable: load @deepseek-ai/dsh-workflow and "
               "@deepseek-ai/dsh-workflow-ptc";
    out.meta["code"] = Json(std::string("ENGINE_UNAVAILABLE"));
    return out;
  }
  {
    std::string error;
    if (!deps_.engine->Validate(meta_json, script, &error)) {
      out.ok = false;
      out.text = "Error: " + (error.empty() ? std::string("workflow script does not parse") : error);
      out.meta["code"] = Json(std::string("SCRIPT_PARSE"));
      return out;
    }
  }
  std::string run_id;
  {
    std::string error;
    if (!deps_.engine->Start(meta_json, &run_id, &error)) {
      out.ok = false;
      out.text = "Error: " +
                 (error.empty() ? std::string("workflow engine unavailable") : error);
      out.meta["code"] = Json(std::string("ENGINE_UNAVAILABLE"));
      return out;
    }
  }

  // ---- 原版 index.ts:443-445：先写 run-start，再让引擎发布成员事件 ----
  //
  // 走到这里说明引擎已发布了一个活 run；成员事件由引擎适配层按记录器的
  // OnAgentStart/OnAgentEnd 喂进来，结算后这里写 run-end（:477）再 abandon（:480）。
  if (deps_.recorder != nullptr) deps_.recorder->Start(run_id, meta.name);

  // 原版后台分支：注册成作业并立刻回 jobId（:263-316）。
  if (background) {
    std::string job_id;
    const Status started = deps_.jobs->Start(session_id, meta.name, &job_id);
    if (!started.ok()) {
      // 原版 :273 的 throw 与这里等价：作业注册失败 -> isError 工具结果。
      if (deps_.recorder != nullptr) deps_.recorder->Abandon(run_id);
      out.ok = false;
      out.text = "Error: " + started.message();
      out.meta["code"] = Json(std::string("BACKGROUND_UNAVAILABLE"));
      return out;
    }
    out.ok = true;
    out.text = RenderBackgroundStart(meta.name, job_id);
    // 原版后台分支的 value（index.ts:270、:315）：{kind:'background', jobId, runId}。
    out.meta["kind"] = Json(std::string("background"));
    out.meta["jobId"] = Json(job_id);
    out.meta["runId"] = Json(run_id);
    return out;
  }

  // 原版前台分支（:453-467）：await run.result -> stopReasonError -> 前台信封。
  // 本内核没有同步等待结果的面，所以不能生成前台信封；按原版 finally（:474-481）
  // 的顺序把记录器收尾（先 write run-end 再 abandon），但 stopReason 不能编 ——
  // 只能是 kError：这条路径确实没有完成。
  if (deps_.recorder != nullptr) {
    deps_.recorder->Finish(run_id, WorkflowStopReason::kError);
    deps_.recorder->Abandon(run_id);
  }
  out.ok = false;
  out.text = "Error: workflow run failed: synchronous result collection is unavailable "
             "in this kernel (no async tool execution surface)";
  out.meta["code"] = Json(std::string("RESULT_UNAVAILABLE"));
  out.meta["runId"] = Json(run_id);
  return out;
}

// ---------------------------------------------------------------- 内核装配层入口

namespace {

// 默认实例：所有端口都是 nullptr（本内核没有执行引擎、没有 jobs 的 workflow kind，
// 也没有 subagent seam —— 见 tool.h 文件头的差距清单）。故意做成进程级单例而不是
// Engine 成员：Engine 的成员表由别的改动方持有（notes/PARALLEL-RULES.md），
// 本模块不碰 engine.h。
std::mutex& ToolMutex() {
  static std::mutex mu;
  return mu;
}

WorkflowTool*& InstalledTool() {
  static WorkflowTool* tool = nullptr;
  return tool;
}

}  // namespace

WorkflowTool* InstallWorkflowTool(WorkflowTool* tool) {
  const std::lock_guard<std::mutex> lock(ToolMutex());
  WorkflowTool* previous = InstalledTool();
  InstalledTool() = tool;
  return previous;
}

Status RunWorkflowToolDefault(const std::string& session_id, const Json& args,
                              Json* result) {
  // 局部实例（默认依赖）：工具本身无状态（依赖全在端口里），每调用新建一次比
  // 争一把锁再复用更省心，也避免「上一个会话的端口泄漏到下一个会话」。
  WorkflowTool tool(WorkflowTool::Deps{});
  WorkflowTool* installed = nullptr;
  {
    const std::lock_guard<std::mutex> lock(ToolMutex());
    installed = InstalledTool();
  }
  tools::ToolResult r;
  if (installed != nullptr) {
    r = installed->Run(session_id, args);
  } else {
    r = tool.Run(session_id, args);
  }
  // 信封与文件/作业工具一致（text/ok/meta）：AgentLoop 取 text 给模型，客户端取 meta。
  Json body(JsonObject{});
  body["text"] = Json(r.text);
  body["ok"] = Json(r.ok);
  body["meta"] = r.meta.is_object() ? r.meta : Json(JsonObject{});
  *result = std::move(body);
  // 失败要把 text 原样交给模型：AgentLoop 拿到非 ok Status 时用 status.message()
  // 当工具结果正文，所以让 message 等于 text（与 jobs 分支 engine.cc 同口径）。
  if (!r.ok) return Status::Error(WorkflowToolErrorCode(r), r.text);
  return Status();
}

ErrorCode WorkflowToolErrorCode(const tools::ToolResult& result) {
  const std::string code =
      result.meta.is_object() ? result.meta.get_string("code") : std::string();
  if (code == "invalid-arguments") return ErrorCode::kArgumentsInvalid;
  // 原版 WorkflowError 的 META_INVALID / SCRIPT_PARSE 都是「模型可以改正的输入问题」，
  // 内核的错误码表里最贴近的是 kArgumentsInvalid（不是内部故障）。
  if (code == "META_INVALID" || code == "SCRIPT_PARSE") return ErrorCode::kArgumentsInvalid;
  // 缺件（引擎/作业/结果面）是**本实现未实现**，不是协议错误：用 kUnsupported，
  // 让上层日志一眼能区分「模型给错了」与「内核还没这个能力」。
  if (code == "ENGINE_UNAVAILABLE" || code == "BACKGROUND_UNAVAILABLE" ||
      code == "RESULT_UNAVAILABLE" || code == "BACKGROUND_DISABLED") {
    return ErrorCode::kUnsupported;
  }
  if (code == "missing-caller") return ErrorCode::kGatewayInternal;
  return ErrorCode::kGatewayInternal;
}

}  // namespace dsh::workflow