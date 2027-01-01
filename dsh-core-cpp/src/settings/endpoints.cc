// SPDX-License-Identifier: Apache-2.0
// src/settings/endpoints.cc —— settings/* 四个一元 RPC 端点 + 默认 namespace 注册。
//
// 形状逐条对齐 docs/SETTINGS-SCHEDULE-CONTRACT.md §1：
//   settings/describe -> {writable, hasDocument, namespaces:[SettingsNamespaceView]}
// 其余三个方法的 args 是**扁平**三字段（{ns, patch|section|ops, expectedRevision?}），
// 不是 {request:{...}} 包装 —— 这一点注册时由 lead 的 ArgsShape::kFlat 决定，
// 本文件只管业务，因此不能假设参数被剥过壳。
//
// 为什么端点层还要自己拼一遍 wire 对象：store 的 NamespaceView::ToJson() 输出的是
// 内部载体名（snake_case 字段 + hasUser），wire 需要 autoGenerate/applies 与 camelCase；
// 在这里补比让存储层同时懂两套形状更干净，也避免 secret 脱敏逻辑写两遍。
// 脱敏必须在这里重做一次：value/base/user 三份都要按 secrets 路径整段删掉。

#include "dsh/settings/endpoints.h"

#include "dsh/settings/store.h"

#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <string>
#include <utility>
#include <vector>

namespace dsh {
namespace settings {

namespace {

EndpointContext* Context(void* user) { return static_cast<EndpointContext*>(user); }

Status NoStore() {
  return Status::Error(ErrorCode::kGatewayInternal, "settings store is not configured");
}

/// 请求层就能判定的拒绝：code 落 details，message 带 wire 前缀，客户端两者都能匹配。
Status Rejected(const std::string& message) {
  return Status::Error(ErrorCode::kArgumentsInvalid, std::string(kSettingRejected) + ": " + message,
                       std::string("{\"code\":\"") + kSettingRejected + "\"}");
}

/// 缺省即无条件写；显式给非数字时 get_int64 会回落到 fallback，同样按无条件处理。
int ExpectedRevision(const Json& args) {
  return static_cast<int>(args.get_int64("expectedRevision", kAnyRevision));
}

// ---- 构造 schema 的小工具：schemastery 子集，够驱动 Flutter 表单即可 ----

Json Str(const char* text) { return Json(std::string(text)); }

Json ConstItem(const char* value) {
  JsonObject item;
  item.emplace_back("type", Str("const"));
  item.emplace_back("value", Str(value));
  return Json(std::move(item));
}

Json StringField(const char* description, const char* default_value) {
  JsonObject field;
  field.emplace_back("type", Str("string"));
  field.emplace_back("description", Str(description));
  if (default_value != nullptr) field.emplace_back("default", Str(default_value));
  return Json(std::move(field));
}

Json SecretField(const char* description) {
  JsonObject field;
  field.emplace_back("type", Str("string"));
  field.emplace_back("role", Str("secret"));
  field.emplace_back("description", Str(description));
  return Json(std::move(field));
}

Json UnionField(const char* description, const char* default_value,
                std::initializer_list<const char*> values) {
  JsonObject field;
  field.emplace_back("type", Str("union"));
  field.emplace_back("description", Str(description));
  field.emplace_back("default", Str(default_value));
  JsonArray list;
  list.reserve(values.size());
  for (const char* value : values) list.push_back(ConstItem(value));
  field.emplace_back("list", Json(std::move(list)));
  return Json(std::move(field));
}

Json NumberField(const char* description, double default_value) {
  JsonObject field;
  field.emplace_back("type", Str("number"));
  field.emplace_back("description", Str(description));
  field.emplace_back("default", Json(default_value));
  return Json(std::move(field));
}

Json BoolField(const char* description, bool default_value) {
  JsonObject field;
  field.emplace_back("type", Str("boolean"));
  field.emplace_back("description", Str(description));
  field.emplace_back("default", Json(default_value));
  return Json(std::move(field));
}

/// 顶层固定是 { type:'object', dict:{...} }：客户端只认这一种入口。
Json ObjectSchema(JsonObject dict) {
  JsonObject root;
  root.emplace_back("type", Str("object"));
  root.emplace_back("dict", Json(std::move(dict)));
  return Json(std::move(root));
}

/// 嵌套对象字段：{ type:'object', description, dict }。顶层入口仍走 ObjectSchema。
Json ObjectField(const char* description, JsonObject dict) {
  JsonObject field;
  field.emplace_back("type", Str("object"));
  field.emplace_back("description", Str(description));
  field.emplace_back("dict", Json(std::move(dict)));
  return Json(std::move(field));
}

/// 数组字段：{ type:'array', description, items }。items 是元素 schema。
Json ArrayField(const char* description, Json items) {
  JsonObject field;
  field.emplace_back("type", Str("array"));
  field.emplace_back("description", Str(description));
  field.emplace_back("items", std::move(items));
  return Json(std::move(field));
}

/// 从对象里按路径删一个键（secret 脱敏）；路径中途不是对象就什么也不做。
void ErasePath(Json* node, const std::vector<std::string>& path, std::size_t depth) {
  if (node == nullptr || !node->is_object() || depth >= path.size()) return;
  JsonObject& object = node->object();
  for (std::size_t i = 0; i < object.size(); ++i) {
    if (object[i].first != path[depth]) continue;
    if (depth + 1 == path.size()) {
      object.erase(object.begin() + static_cast<std::ptrdiff_t>(i));
    } else {
      ErasePath(&object[i].second, path, depth + 1);
    }
    return;
  }
}

/// NamespaceView -> wire 的 SettingsNamespaceView。
/// hasUser 不是 wire 字段：user 层只在存在时出现，正是契约里 user? 的含义。
Json NamespaceToWire(const NamespaceView& view) {
  Json value = view.value;
  Json base = view.base;
  Json user = view.user;
  for (const SecretSlot& secret : view.secrets) {
    ErasePath(&value, secret.path, 0);
    ErasePath(&base, secret.path, 0);
    ErasePath(&user, secret.path, 0);
  }

  JsonArray secrets;
  secrets.reserve(view.secrets.size());
  for (const SecretSlot& secret : view.secrets) secrets.push_back(secret.ToJson());

  JsonObject out;
  out.reserve(9);
  out.emplace_back("autoGenerate", Json(false));
  out.emplace_back("ns", Json(view.ns));
  out.emplace_back("schema", view.schema);
  out.emplace_back("value", std::move(value));
  out.emplace_back("base", std::move(base));
  if (view.has_user) out.emplace_back("user", std::move(user));
  out.emplace_back("applies", Str("live"));
  out.emplace_back("secrets", Json(std::move(secrets)));
  out.emplace_back("revision", Json(static_cast<std::int64_t>(view.revision)));
  return Json(std::move(out));
}

}  // namespace

// ------------------------------------------------------------------ 端点

Status SettingsDescribe(const Json& args, Json* value, void* user) {
  (void)args;  // describe 无参数，客户端送 {} 即可
  EndpointContext* ctx = Context(user);
  if (ctx == nullptr || ctx->store == nullptr) return NoStore();
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "settings/describe requires an output value");
  }
  JsonArray namespaces;
  const std::vector<NamespaceView> views = ctx->store->Describe();
  namespaces.reserve(views.size());
  for (const NamespaceView& view : views) namespaces.push_back(NamespaceToWire(view));

  JsonObject out;
  out.reserve(3);
  out.emplace_back("writable", Json(true));  // 本实现没有只读后端
  out.emplace_back("hasDocument", Json(ctx->store->HasDocument()));
  out.emplace_back("namespaces", Json(std::move(namespaces)));
  *value = Json(std::move(out));
  return Status();
}

Status SettingsUpdate(const Json& args, Json* value, void* user) {
  EndpointContext* ctx = Context(user);
  const Json* patch = args.find("patch");
  if (patch == nullptr || !patch->is_object()) return Rejected("'patch' must be an object");
  // 载荷校验放在拿 store 之前：参数错与实例缺失是两类错误，不该互相掩盖。
  if (ctx == nullptr || ctx->store == nullptr) return NoStore();
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "settings/update requires an output value");
  }
  // ns 一律交给 store 判定：未注册（含空串）必须是 kNotFound，不能在这里改成参数错。
  const std::string ns = args.get_string("ns");
  NamespaceView view;
  Status status = ctx->store->Update(ns, *patch, ExpectedRevision(args), &view);
  if (!status.ok()) return status;
  status = ctx->store->Save();
  if (!status.ok()) return status;
  *value = NamespaceToWire(view);
  return Status();
}

Status SettingsReplace(const Json& args, Json* value, void* user) {
  EndpointContext* ctx = Context(user);
  const Json* section = args.find("section");
  if (section == nullptr || !section->is_object()) {
    return Rejected("'section' must be an object");
  }
  if (ctx == nullptr || ctx->store == nullptr) return NoStore();
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "settings/replace requires an output value");
  }
  const std::string ns = args.get_string("ns");
  NamespaceView view;
  Status status = ctx->store->Replace(ns, *section, ExpectedRevision(args), &view);
  if (!status.ok()) return status;
  status = ctx->store->Save();
  if (!status.ok()) return status;
  *value = NamespaceToWire(view);
  return Status();
}

Status SettingsMutate(const Json& args, Json* value, void* user) {
  EndpointContext* ctx = Context(user);
  const Json* ops = args.find("ops");
  if (ops == nullptr || !ops->is_array()) return Rejected("'ops' must be an array");
  if (ctx == nullptr || ctx->store == nullptr) return NoStore();
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "settings/mutate requires an output value");
  }
  const std::string ns = args.get_string("ns");
  NamespaceView view;
  Status status = ctx->store->Mutate(ns, *ops, ExpectedRevision(args), &view);
  if (!status.ok()) return status;
  status = ctx->store->Save();
  if (!status.ok()) return status;
  *value = NamespaceToWire(view);
  return Status();
}

// ------------------------------------------------------- 默认 namespace 注册

void RegisterDefaultNamespaces(SettingsStore* store) {
  if (store == nullptr) return;

  // llm：OpenAI 兼容网关。api_key 是 secret，只上报「配过没有」。
  {
    JsonObject dict;
    // 默认值一律为空：出厂不应该假设任何具体网关。
    // 之前写死 http://127.0.0.1:18080 是开发机环境，装到别人手机上就是个死地址。
    dict.emplace_back("base_url", StringField("OpenAI 兼容网关地址", ""));
    dict.emplace_back("api_key", SecretField("API 密钥（可空）"));
    dict.emplace_back("model", StringField("模型 id", ""));
    dict.emplace_back(
        "thinking_format",
        UnionField("关闭思考的写法（deepseek 网关需要）", "", {"", "deepseek"}));
    JsonObject defaults;
    defaults.emplace_back("base_url", Str(""));
    defaults.emplace_back("model", Str(""));
    defaults.emplace_back("thinking_format", Str(""));
    store->Register("llm", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // general：外观 + 单轮步数上限。union 只为让客户端按 const 列表渲染下拉框。
  {
    JsonObject dict;
    dict.emplace_back("theme", UnionField("外观", "system", {"system", "light", "dark"}));
    // 单轮最大 step 数：与其它设置有同一口径（StringField，表单里是文本框），
    // 读取时在 engine 侧解析 int（空/非数字/越界回默认 32，见
    // core/engine.cc 的 ReadMaxSteps）。取值区间 1..1024 与 loop 的 clamp 一致。
    dict.emplace_back("max_steps", StringField("单轮最大 step 数（默认 32）", "32"));
    JsonObject defaults;
    defaults.emplace_back("theme", Str("system"));
    defaults.emplace_back("max_steps", Str("32"));
    store->Register("general", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // workspace：默认根目录。空串表示「跟随启动目录」。
  {
    JsonObject dict;
    dict.emplace_back("default_root", StringField("默认工作区根目录", ""));
    JsonObject defaults;
    defaults.emplace_back("default_root", Str(""));
    store->Register("workspace", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // permission：权限模式。默认 workspace-write，与内核沙箱的缺省一致。
  {
    JsonObject dict;
    dict.emplace_back("mode", UnionField("权限模式", "workspace-write",
                                         {"read-only", "workspace-write", "danger-full-access"}));
    JsonObject defaults;
    defaults.emplace_back("mode", Str("workspace-write"));
    store->Register("permission", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // language：原版 locale 插件。界面语言，union 供客户端渲染语言下拉框。
  {
    JsonObject dict;
    dict.emplace_back("locale", UnionField("界面语言", "zh",
                                           {"zh", "en", "ja", "es", "fr", "de", "ru", "pt"}));
    JsonObject defaults;
    defaults.emplace_back("locale", Str("zh"));
    store->Register("language", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // ui-theme：原版 ui-theme 插件。字号是 number，字体族空串表示「跟随默认」。
  {
    JsonObject dict;
    dict.emplace_back("text_size", NumberField("正文字号", 14));
    dict.emplace_back("text_family", StringField("正文字体", ""));
    dict.emplace_back("code_family", StringField("代码字体", ""));
    dict.emplace_back("code_size", NumberField("代码字号", 12));
    dict.emplace_back("terminal_family", StringField("终端字体", ""));
    dict.emplace_back("terminal_size", NumberField("终端字号", 12));
    JsonObject defaults;
    defaults.emplace_back("text_size", Json(14.0));
    defaults.emplace_back("text_family", Str(""));
    defaults.emplace_back("code_family", Str(""));
    defaults.emplace_back("code_size", Json(12.0));
    defaults.emplace_back("terminal_family", Str(""));
    defaults.emplace_back("terminal_size", Json(12.0));
    store->Register("ui-theme", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // ui-chat：原版 ui-chat 插件。工作步骤的展示/收起策略与链接打开方式。
  {
    JsonObject dict;
    dict.emplace_back("transcript_view",
                      UnionField("工作步骤展示", "compact", {"compact", "detailed"}));
    dict.emplace_back("transcript_collapse",
                      UnionField("工作步骤收起时机", "after-answer",
                                 {"after-answer", "on-next-message"}));
    dict.emplace_back("transcript_reply",
                      UnionField("收起后显示的回复", "all", {"all", "final-only"}));
    dict.emplace_back("performance_usage",
                      UnionField("性能与用量", "detailed", {"compact", "detailed"}));
    dict.emplace_back("link_opening",
                      UnionField("网页链接默认打开方式", "in-app", {"in-app", "browser"}));
    // 思考等级（推理等级）的**当前选择**。注意与 models.providers[*].models[*].reasoning
    // 分工：那个是模型的能力上限，这个是用户此刻要哪一档；每次请求现取现用，
    // 所以改完下一条消息立即生效，不需要进设置页。
    dict.emplace_back("reasoning_effort",
                      UnionField("思考等级（当前选择）", "none",
                                 {"none", "minimal", "low", "medium", "high", "xhigh", "max"}));
    JsonObject defaults;
    defaults.emplace_back("transcript_view", Str("compact"));
    defaults.emplace_back("transcript_collapse", Str("after-answer"));
    defaults.emplace_back("transcript_reply", Str("all"));
    defaults.emplace_back("performance_usage", Str("detailed"));
    defaults.emplace_back("link_opening", Str("in-app"));
    defaults.emplace_back("reasoning_effort", Str("none"));
    store->Register("ui-chat", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // ui-conversation：原版 ui-conversation 插件。繁忙时回车是排队还是插话。
  {
    JsonObject dict;
    dict.emplace_back("composer_enter",
                      UnionField("繁忙时的发送行为", "queue", {"queue", "steer"}));
    JsonObject defaults;
    defaults.emplace_back("composer_enter", Str("queue"));
    store->Register("ui-conversation", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // ui-settings：原版 ui-settings 插件。是否显示代码工作视图。
  {
    JsonObject dict;
    dict.emplace_back("enabled", BoolField("显示代码工作视图", false));
    JsonObject defaults;
    defaults.emplace_back("enabled", Json(false));
    store->Register("ui-settings", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // models：多 provider。default_provider 空串表示回落到 llm namespace 的单网关配置。
  // providers 是数组，api_key 只是普通 string —— secret 上报按 path 走，数组下标路径这里
  // 不依赖它，避免把密钥上报机制耦合进垃圾数组元素。
  //
  // models 从「字符串数组」升级为「对象数组」：每个模型自带能力字段，
  // 客户端据此渲染模型卡片/上下文预算；字段缺省值就是最保守的纯文本模型。
  {
    JsonObject item;
    item.emplace_back("id", StringField("提供商 id", ""));
    item.emplace_back("name", StringField("显示名称", ""));
    item.emplace_back("base_url", StringField("Base URL", ""));
    item.emplace_back("protocol", UnionField("API 协议", "openai", {"openai", "anthropic"}));
    // 关闭思考的写法。OpenAI 兼容网关挂 DeepSeek V4 这类模型时，「不传思考
    // 字段」等于「开着」，用户选「无」也照样思考 —— 桌面版用
    // compat.thinkingFormat:deepseek 解决，这里给同一个开关。
    item.emplace_back(
        "thinking_format",
        UnionField("关闭思考的写法（deepseek 网关需要）", "", {"", "deepseek"}));
    item.emplace_back("api_key", StringField("API 密钥", ""));
    // 自定义请求头：部分 OpenAI 兼容网关必须收到它自己的标识头才肯受理
    // （实测有的网关缺 x-opencode-session 就回 400 MissingSessionID）。
    // 值是多行文本，每行一个 "Name: Value"；内核自有头（Host/Content-Type/
    // Content-Length/Connection/User-Agent/Authorization/Accept）不会被覆盖。
    item.emplace_back(
        "headers", StringField("自定义请求头（多行，每行一个，格式 Name: Value，"
                               "空行与 # 开头的注释会被忽略）",
                               ""));
    // 单个模型的能力描述。数字字段沿用 NumberField，reasoning 用 union 让客户端
    // 按 const 列表渲染下拉框（与 language/permission 的写法一致）。
    JsonObject model_item;
    model_item.emplace_back("id", StringField("模型 id", ""));
    model_item.emplace_back("context_window", NumberField("上下文窗口（tokens）", 128000));
    model_item.emplace_back("max_output", NumberField("最大输出 tokens", 8192));
    {
      // input_types 是字符串数组：数组字段的 items 直接是 {type:"string"}。
      // ArrayField 不带 default 参数，这里补一个 ["text"]（缺省即纯文本模型）。
      JsonObject input_item;
      input_item.emplace_back("type", Str("string"));
      Json input_types = ArrayField("输入类型", Json(std::move(input_item)));
      JsonArray default_types;
      default_types.push_back(Str("text"));
      input_types.object().emplace_back("default", Json(std::move(default_types)));
      model_item.emplace_back("input_types", std::move(input_types));
    }
    model_item.emplace_back("reasoning",
                            UnionField("推理等级上限（旧字段；模型最高支持到哪一档）", "none",
                                       {"none", "minimal", "low", "medium", "high", "xhigh",
                                        "max"}));
    {
      // reasoning_levels：该模型**支持哪几档**（多选）。空数组 = 没配，沿用旧语义
      // （choices = none..reasoning 上限）。
      //
      // **"none" 在 enum 里**：UI 的 chips 是七档全有（含「无」），用户点亮「无」+
      // 「高」时写的是 ["none","high"]。早先把 none 排除在 enum 之外，结果是这个值
      // 存不进去（或被归一化丢掉），表现为「点『无』不生效」。
      //
      // UI 多选后把 reasoning 写成选中里最高那一档（空则 none）。
      JsonObject level_item;
      level_item.emplace_back("type", Str("string"));
      JsonArray enum_values;
      for (const char* v : {"none", "minimal", "low", "medium", "high", "xhigh", "max"}) {
        enum_values.push_back(Str(v));
      }
      level_item.emplace_back("enum", Json(std::move(enum_values)));
      Json levels = ArrayField("可选推理等级（模型支持哪几档，可多选，含 none）",
                               Json(JsonObject(std::move(level_item))));
      levels.object().emplace_back("default", Json(JsonArray{}));
      model_item.emplace_back("reasoning_levels", std::move(levels));
    }
    model_item.emplace_back("display_name", StringField("显示名称", ""));
    item.emplace_back("models",
                     ArrayField("模型列表", ObjectField("模型能力", std::move(model_item))));

    JsonObject dict;
    dict.emplace_back("default_provider", StringField("默认模型提供商 id", ""));
    dict.emplace_back("providers", ArrayField("模型提供商列表", Json(std::move(item))));
    JsonObject defaults;
    defaults.emplace_back("default_provider", Str(""));
    defaults.emplace_back("providers", Json(JsonArray{}));
    store->Register("models", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }
  // auxiliary-model：辅助模型（原版 @deepseek-ai/dsh-auxiliary-model 的 Config，
  // dsh-v0.4.0-alpha.1 packages/llm/auxiliary-model/src/index.ts:60-70）。
  // 字段名逐字照抄原版 camelCase：model / reasoningEffort / candidates。
  //
  // 形状取舍：SettingsStore 的 schema 不支持「可选对象」与 object-union，本内核
  // 既有做法是 StringField + 空串 = 未设置 / 特殊值。所以固定路由拆成
  // provider + model_id 两个字符串字段，candidates 用 "provider/model" 文本数组
  // （现成表单即可渲染，不引入新的 schema 能力）。
  {
    JsonObject dict;
    dict.emplace_back("model",
                      UnionField("辅助模型选择方式（automatic = 按候选顺序自动选；"
                                 "fixed = 用下面的 provider 与 model_id）",
                                 "automatic", {"automatic", "fixed"}));
    dict.emplace_back("provider",
                      StringField("固定辅助模型的 provider id（model=fixed 时使用）", ""));
    dict.emplace_back("model_id",
                      StringField("固定辅助模型的模型 id（model=fixed 时使用）", ""));
    {
      JsonObject item;
      item.emplace_back("type", Str("string"));
      dict.emplace_back("candidates",
                        ArrayField("自动选择时的候选，按顺序尝试（每项 'provider/model'）",
                                   Json(std::move(item))));
    }
    dict.emplace_back("reasoningEffort",
                      StringField("共用的推理等级（空 = 未指定；none/low/medium/high）", ""));
    JsonObject defaults;
    defaults.emplace_back("model", Str("automatic"));
    defaults.emplace_back("provider", Str(""));
    defaults.emplace_back("model_id", Str(""));
    {
      JsonArray list;
      list.push_back(Str("deepseek-account/deepseek-flash"));
      list.push_back(Str("deepseek-official/deepseek-flash"));
      defaults.emplace_back("candidates", Json(std::move(list)));
    }
    defaults.emplace_back("reasoningEffort", Str(""));
    store->Register("auxiliary-model", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // auxiliary-model-session-title：**唯一已消费**的任务偏好行（会话标题 LLM）。
  // 原版行 id 是 auxiliary-model-<task>（preference.ts 的 SLOT_PREFIX）。其余三个
  // 实验任务（translation / timeline-report / auto-review）本内核没有消费方，
  // **不注册**（注册空行就是空壳）。
  //
  // 语义（上游 slot.ts：缺省 'auxiliary' = 跟随共用；'primary' = 跟随主模型；
  // 固定路由 = {provider,model}）。同样拆成三字符串表达。
  {
    JsonObject dict;
    dict.emplace_back("model",
                      UnionField("本任务的模型来源（auxiliary = 跟随辅助模型；"
                                 "primary = 跟随当前主模型；fixed = 用下面的 provider 与 model_id）",
                                 "auxiliary", {"auxiliary", "primary", "fixed"}));
    dict.emplace_back("provider",
                      StringField("固定 provider id（model=fixed 时使用）", ""));
    dict.emplace_back("model_id",
                      StringField("固定模型 id（model=fixed 时使用）", ""));
    dict.emplace_back("reasoningEffort",
                      StringField("本任务推理等级（空 = 未指定，用模型支持的最低档；"
                                   "none/low/medium/high）", ""));
    JsonObject defaults;
    defaults.emplace_back("model", Str("auxiliary"));
    defaults.emplace_back("provider", Str(""));
    defaults.emplace_back("model_id", Str(""));
    defaults.emplace_back("reasoningEffort", Str(""));
    store->Register("auxiliary-model-session-title", ObjectSchema(std::move(dict)),
                    Json(std::move(defaults)));
  }

  // goal：目标自动续跑的安全阀。
  //
  // 原版把「一轮最多续跑几次」交给 goal-round-driver 的调度（每轮结束才决定下一轮
  // 要不要排），没有次数阀；本内核的续跑是同线程递归（engine.cc 的 RunPrompt），
  // 所以必须有一个显式的次数上限，否则一次配置错误的模型循环就能把 token 烧光。
  // 0/负数在读取侧按默认 3 处理，超过硬顶 32 会被裁到 32。
  {
    JsonObject dict;
    dict.emplace_back("maxAutoRounds",
                      NumberField("单条消息最多自动续跑轮次（0 表示用默认 3）", 3));
    JsonObject defaults;
    defaults.emplace_back("maxAutoRounds", Json(3.0));
    store->Register("goal", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // agent-preset：新任务的默认预设。
  {
    JsonObject dict;
    dict.emplace_back("default", UnionField("新任务默认预设", "standard",
                                            {"standard", "ptc", "minimal", "cordis"}));
    JsonObject defaults;
    defaults.emplace_back("default", Str("standard"));
    store->Register("agent-preset", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // compaction：上下文压缩策略。原版独立插件 dsh-compaction-basic 的 Config
  // （dsh-v0.4.0-alpha.1 packages/compaction/compaction-basic/src/index.ts:105-151
  // 的 policySchemas / BasicCompactionConfig = config.ts:44-77 的 POLICY_CONFIG_KEYS /
  // BASIC_COMPACT_CONFIG_KEYS）。**字段名逐字照抄原版 camelCase**，不按内核自创
  // namespace 的 snake_case 口径（task-81 决策 3：有原版对应物的必须跟原版）。
  //
  // 0.4.0-alpha.1：compactionRetries 已删除（旧值留在 user 层会被解析侧按 unknown key
  // 报错），新增 retainTail / quoteRatio / quoteTokens / quoteBeforeSummary /
  // includeFailedToolCalls / minSummaryTokens / maxSummaryOmissions /
  // summaryToolResultLimits / maxPressureFailures。
  //
  // 字段类型与「空 = 未设置」的口径（D5）：
  //   * thresholdRatio / headroomTokens / quoteRatio / quoteTokens / maxSummaryOmissions /
  //     maxPressureFailures / maxOverflowRetries / auto：原版有静态默认值，NumberField /
  //     BoolField。
  //   * retainTokens / maxTokens：原版语义是「未设置 = 继承」（config.ts:76/:291-298），
  //     而 SettingsStore 的 schema 没有「可选 number」；本内核既有做法是 StringField
  //     + 空串 = 未设置（bridge.port、image.timeout_ms、web-deepseek-api.count 同款）。
  //     所以这两个用 StringField，空串由解析侧当「未设置」。
  //   * retainRatio / minSummaryTokens：原版默认值依赖同组另一个字段或 maxTokens
  //     （config.ts:291-298 的 resolveRetention、config.ts:329-337 的 resolveMinSummaryTokens）。
  //     这两个**不进 defaults**：value 里缺席时解析侧回落到 0.16 / min(16384, maxTokens)。
  //     若进 defaults，value 里会永远带着 retainRatio=0.16，用户再设 retainTokens 会被
  //     互斥校验拒掉；minSummaryTokens=16384 也会在 maxTokens<16384 时误报超限。
  //     schema 字段仍带 default（0.16 / 16384）供 UI 显示默认值。
  //   * summarizationProvider / summarizationModel：原版是空串对（config.ts:102-103），
  //     空串即「回落到最新路由目标」，直接 StringField。
  //   * summaryToolResultLimits：嵌套对象（config.ts:121-125 的 thresholdChars /
  //     headChars / tailChars），三个子字段都是整数，默认 2048 / 1536 / 448；
  //     约束 headChars + 39 + tailChars <= thresholdChars 由解析侧校验。
  //
  // modelPolicies（按 provider/model 精确覆盖）**不暴露**：本内核只有一条路由，
  // 没有可对照的 target 集合；解析侧遇到该键会显式报错而不是静默忽略。
  {
    JsonObject dict;
    dict.emplace_back("thresholdRatio",
                      NumberField("请求压力阈值比例（窗口比例，默认 0.8）", 0.8));
    dict.emplace_back("headroomTokens",
                      NumberField("压力预算的安全余量 tokens（默认 65536）", 65536));
    dict.emplace_back(
        "retainTail",
        BoolField("保留原始尾部（默认关闭 = 引用态：不保留原始尾部，改在检查点里引用近期对话）",
                  false));
    dict.emplace_back(
        "retainRatio",
        NumberField("保留尾部的比例（默认 0.16；仅 retainTail=true 时生效，必须小于 thresholdRatio；与 retainTokens 互斥）",
                    0.16));
    dict.emplace_back(
        "retainTokens",
        StringField("保留尾部的固定 tokens（空 = 用 retainRatio；与 retainRatio 互斥；仅 retainTail=true 时生效）",
                    ""));
    dict.emplace_back("quoteRatio",
                      NumberField("检查点引用近期对话的窗口比例上限（默认 0.16）", 0.16));
    dict.emplace_back("quoteTokens",
                      NumberField("检查点引用近期对话的固定 tokens 上限（默认 32768）", 32768));
    dict.emplace_back(
        "quoteBeforeSummary",
        BoolField("引用块放在摘要之前（默认关闭 = 放在摘要之后）", false));
    dict.emplace_back(
        "includeFailedToolCalls",
        BoolField("引用块包含失败的工具调用（默认关闭）", false));
    dict.emplace_back("summarizationProvider",
                      StringField("摘要调用使用的 provider（空 = 最新路由目标；与 summarizationModel 同空或同非空）", ""));
    dict.emplace_back("summarizationModel",
                      StringField("摘要调用使用的模型（空 = 最新路由目标；与 summarizationProvider 同空或同非空）", ""));
    dict.emplace_back("maxTokens",
                      StringField("摘要调用的输出上限（空 = 跟随 headroomTokens，即 65536）",
                                  ""));
    dict.emplace_back(
        "minSummaryTokens",
        NumberField("摘要请求的输出下限（默认 min(16384, maxTokens)，即 16384；不得大于 maxTokens）",
                    16384));
    dict.emplace_back("maxSummaryOmissions",
                      NumberField("摘要放不下时最多省略多少条最旧消息（默认 3；0 = 从不省略，直接失败）", 3));
    {
      JsonObject limits;
      limits.emplace_back(
          "thresholdChars",
          NumberField("工具结果超过多少字符才裁剪（正整数，默认 2048）", 2048));
      limits.emplace_back(
          "headChars",
          NumberField("保留头部字符数（非负整数，默认 1536）", 1536));
      limits.emplace_back(
          "tailChars",
          NumberField("保留尾部字符数（非负整数，默认 448）", 448));
      dict.emplace_back(
          "summaryToolResultLimits",
          ObjectField("摘要工具结果裁剪限制（headChars + 39 + tailChars 必须 <= thresholdChars）",
                      std::move(limits)));
    }
    dict.emplace_back("maxPressureFailures",
                      NumberField("连续失败多少次后暂停压力摘要（默认 3）", 3));
    dict.emplace_back("maxOverflowRetries",
                      NumberField("上下文超窗后最多恢复几次（0 = 关闭，默认 1）", 1));
    dict.emplace_back("auto", BoolField("自动触发压缩（默认开启）", true));
    JsonObject defaults;
    defaults.emplace_back("thresholdRatio", Json(0.8));
    defaults.emplace_back("headroomTokens", Json(static_cast<std::int64_t>(65536)));
    defaults.emplace_back("retainTail", Json(false));
    // retainRatio 不进 defaults（见上：默认 0.16 由解析侧继承，写进 value 会挡住 retainTokens）。
    defaults.emplace_back("retainTokens", Str(""));
    defaults.emplace_back("quoteRatio", Json(0.16));
    defaults.emplace_back("quoteTokens", Json(static_cast<std::int64_t>(32768)));
    defaults.emplace_back("quoteBeforeSummary", Json(false));
    defaults.emplace_back("includeFailedToolCalls", Json(false));
    defaults.emplace_back("summarizationProvider", Str(""));
    defaults.emplace_back("summarizationModel", Str(""));
    defaults.emplace_back("maxTokens", Str(""));
    // minSummaryTokens 不进 defaults（默认 min(16384, maxTokens) 由解析侧算）。
    defaults.emplace_back("maxSummaryOmissions", Json(static_cast<std::int64_t>(3)));
    {
      JsonObject limits;
      limits.emplace_back("thresholdChars", Json(static_cast<std::int64_t>(2048)));
      limits.emplace_back("headChars", Json(static_cast<std::int64_t>(1536)));
      limits.emplace_back("tailChars", Json(static_cast<std::int64_t>(448)));
      defaults.emplace_back("summaryToolResultLimits", Json(std::move(limits)));
    }
    defaults.emplace_back("maxPressureFailures", Json(static_cast<std::int64_t>(3)));
    defaults.emplace_back("maxOverflowRetries", Json(static_cast<std::int64_t>(1)));
    defaults.emplace_back("auto", Json(true));
    store->Register("compaction", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // bridge：局域网桥接（手机内核主动外连电脑侧 LAN bridge）。
  //
  // 为什么用设置而不是加 FFI 结构体：这些字段是**用户可填**的运行时参数
  // （电脑的局域网 IP、端口、配对设备 id、auth 换来的 ticket、钉住的自签 CA），
  // 改一次不该重编译、更不该重启内核。走设置层后 UI 直接复用现有表单渲染，
  // FFI 一行不用动（bridge/status 与 bridge/probe 两个端点自己读这里）。
  //
  // 全部按 StringField 注册（含 port）：schemastery 表单把 number 输入框的数字
  // 往返最容易出精度/空串问题，而这里 port 需要能留空表示「还没配」。
  // 空串一律表示未配置；ticket 不设 role=secret，因为它 15 分钟就过期、
  // 且 status 端点需要能回报「配过没有」，与 api_key 那种长期密钥不同。
  {
    JsonObject dict;
    dict.emplace_back("host", StringField("电脑侧局域网 IP（如 192.168.1.114）", ""));
    dict.emplace_back("port", StringField("桥接端口（默认 53900）", ""));
    dict.emplace_back("device_id", StringField("配对设备 id（如 phone-<uuid>）", ""));
    dict.emplace_back("ticket", StringField("桥接 ticket（/bridge/auth 换得，15 分钟过期）", ""));
    dict.emplace_back("ca_file", StringField("钉住的自签 CA 文件（PEM 路径）", ""));
    // server_name：TLS SNI 与证书主机名校验名。空表示用 host。
    //
    // 为什么必须能填：桥接证书的 SAN 是 DNS 名（dsh-lan-bridge / localhost）加一个
    // IP。手机按 IP 连时，BoringSSL 的 SSL_set1_host 只做 DNS 匹配、不匹配 IP SAN，
    // 于是握手会以 verify=62（hostname mismatch）失败。填上证书里的 DNS 名
    // （如 localhost 或 dsh-lan-bridge）就能验过——证书仍然靠 ca_file 钉住。
    //
    // 描述文字必须把「什么时候必须填」直接写出来：这一条用户不可能自己猜到
    // （报错只说 hostname mismatch / verify=62，看不出该动哪个字段），而漏填的
    // 后果是「地址、ticket、CA 全对但就是连不上」这种最难排查的状态。
    dict.emplace_back(
        "server_name",
        StringField(
            "TLS 主机名校验名。**只要 host 填的是 IP 就必须填**（填证书里的 DNS 名，"
            "如 localhost / dsh-lan-bridge）；只有 host 本身就是证书里的域名时才能留空。"
            "留空且 host 是 IP 时握手必失败（实测 verify=62 hostname mismatch）",
            ""));
    JsonObject defaults;
    defaults.emplace_back("host", Str(""));
    defaults.emplace_back("port", Str(""));
    defaults.emplace_back("device_id", Str(""));
    defaults.emplace_back("ticket", Str(""));
    defaults.emplace_back("ca_file", Str(""));
    defaults.emplace_back("server_name", Str(""));
    store->Register("bridge", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // image：原生生图工具（generate_image）的端点配置。
  //
  // 为什么要有这个命名空间：桌面侧的生图能力是插件 dsh-image-gen 提供的，而它
  // inject:['tools'] 调 ctx.tools.register —— 手机插件宿主没有 tools 服务，且只
  // 提供 node:path/node:url 两个 shim、不支持 async handler，插件跑不起来。于是
  // 生图改由内核原生工具实现（src/tools/image_gen.cc），端点这类用户可改的运行时
  // 参数就落在设置层：改一次立即生效，不重编译、不重启内核，UI 直接复用现有表单。
  //
  // 全部按 StringField 注册（含 timeout_ms）：与 bridge 的 port 同理，schemastery
  // 表单里 number 输入框的空值往返最容易出精度/空串问题，而这些字段都要能留空
  // 表示「还没配」。空串一律表示未配置，读取侧给默认值。
  {
    JsonObject dict;
    // base_url 必须是「基址」而不是完整 URL：内核自己拼 /images/generations。
    // 描述里把「不要带尾斜杠」写死——带了会变成 //images/…，很多网关直接 404。
    dict.emplace_back(
        "base_url",
        StringField("生图端点基址，如 https://api.example.com/v1"
                    "（**不要带尾斜杠**，内核会自己拼 /images/generations）",
                    ""));
    dict.emplace_back("model", StringField("生图模型 id", "gpt-image-2.6-sunburst"));
    // api_key 可空：本地路由器通常不校验；留空时请求里不带 Authorization 头。
    dict.emplace_back("api_key", StringField("生图端点 API 密钥（可空，空则不发送 Authorization）", ""));
    dict.emplace_back("size", StringField("默认出图尺寸（如 1024x1024）", "1024x1024"));
    // out_dir 空 = <home>/dsh-images；与桌面插件同目录名，便于两端对照。
    dict.emplace_back("out_dir", StringField("图片落盘目录（空表示 <home>/dsh-images）", ""));
    dict.emplace_back("timeout_ms", StringField("单次生图超时毫秒（默认 180000，生图常要 20–40 秒）",
                                                "180000"));
    JsonObject defaults;
    defaults.emplace_back("base_url", Str(""));
    defaults.emplace_back("model", Str("gpt-image-2.6-sunburst"));
    defaults.emplace_back("api_key", Str(""));
    defaults.emplace_back("size", Str("1024x1024"));
    defaults.emplace_back("out_dir", Str(""));
    defaults.emplace_back("timeout_ms", Str("180000"));
    store->Register("image", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // pwsh：内置 PowerShell 7（App 自带，解压在 <home>/pwsh）的开关与超时。
  //
  // 为什么要有这个命名空间：pwsh 引擎由 dsh-flutter 首启时从 assets 解压到
  // <home>/pwsh，内核通过 fork + dlopen(libhostfxr) 起它（src/tools/pwsh_hosted.cc）。
  // 但「装没装」是运行时可变的（用户可能删了目录、或解压失败），所以开关必须
  // 可由用户关掉，回退到 /bin/sh。
  //
  // 全部按 StringField 注册（含 enabled / timeout_ms）：与 image、bridge 同一
  // 个口径 —— schemastery 表单里 bool/number 输入框的空值往返最容易出问题，
  // 而这三个字段都要能留空表示「用默认」。enabled 用 'true'/'false' 文本，
  // 读取侧只认这两个值（其它一律按默认 true）。
  {
    JsonObject dict;
    dict.emplace_back("enabled",
                      StringField("启用内置 PowerShell 7（'true' / 'false'；默认 'true'）",
                                  "true"));
    dict.emplace_back("timeout_ms",
                      StringField("单次 pwsh 命令超时毫秒（默认 120000，上限 600000）",
                                  "120000"));
    // script_dir 空 = 不固定工作目录（沿用会话 cwd）。非空时必须是绝对路径。
    dict.emplace_back("script_dir",
                      StringField("pwsh 的默认工作目录（空表示跟随会话 cwd）", ""));
    JsonObject defaults;
    defaults.emplace_back("enabled", Str("true"));
    defaults.emplace_back("timeout_ms", Str("120000"));
    defaults.emplace_back("script_dir", Str(""));
    store->Register("pwsh", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // web：原版 dsh-web 的 WebRuntime.Config（src/index.ts:110-113）——两个提供方选择。
  // 原版的配置没有默认值（volatile 的 string|undefined）；内核的设置层只有 string，
  // 空串表示「未设置」，语义与原版的 undefined 一致（选择侧按自动处理）。
  {
    JsonObject dict;
    dict.emplace_back("searchProvider", StringField("搜索提供方 id（空 = 自动）", ""));
    dict.emplace_back("fetchProvider", StringField("抓取提供方 id（空 = 自动）", ""));
    JsonObject defaults;
    defaults.emplace_back("searchProvider", Str(""));
    defaults.emplace_back("fetchProvider", Str(""));
    store->Register("web", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // web-deepseek-api：原版 dsh-web-deepseek-api 的 Config（src/index.ts:99-109）。
  // 字段名与默认值逐条照抄；searchBaseURL / searchApiKeyEnv / fetchBaseURL /
  // fetchApiKeyEnv 在原版是 YAML-only 的可选项（没有默认值），这里空串表示未设置。
  {
    JsonObject dict;
    // index.ts:100 count: z.number().step(1).min(1).max(50).default(10)。
    // 与 image/pwsh/bridge 同一口径用 StringField：表单里的 number 空值往返最容易出
    // 精度/空串问题，而本内核的读取侧本来就把「空串」当默认值。
    dict.emplace_back("count", StringField("Search API 每次搜索返回的结果数（1–50，默认 10）", "10"));
    dict.emplace_back(
        "searchRequestsPerSecond",
        StringField("一秒窗口内最多发出的 Search 请求数（默认 5，官方账号级 5 QPS）", "5"));
    dict.emplace_back("sendOriginalQuestion",
                      BoolField("把触发搜索的用户问题作为 ori_question 发送（默认 true）", true));
    // index.ts:103-104 searchBilling / fetchBilling：z.union(['auto','account','api-key'])。
    dict.emplace_back("searchBilling",
                      UnionField("Search 使用的 DeepSeek 凭据", "auto",
                                 {"auto", "account", "api-key"}));
    dict.emplace_back("fetchBilling", UnionField("Fetch 使用的 DeepSeek 凭据", "auto",
                                                {"auto", "account", "api-key"}));
    // index.ts:105-108：自己的一端点/凭据引用；空 = 用官方基址与模型路由的 key。
    dict.emplace_back("searchBaseURL",
                      StringField("Search API 基址（含 /v1/tools 前缀；空 = 官方基址）", ""));
    dict.emplace_back("searchApiKeyEnv",
                      StringField("Search API 凭据引用（环境变量名；空 = 用模型路由的 key）", ""));
    dict.emplace_back("fetchBaseURL",
                      StringField("Fetch API 基址（含 /v1/tools 前缀；空 = 官方基址）", ""));
    dict.emplace_back("fetchApiKeyEnv",
                      StringField("Fetch API 凭据引用（环境变量名；空 = 用模型路由的 key）", ""));
    JsonObject defaults;
    defaults.emplace_back("count", Str("10"));
    defaults.emplace_back("searchRequestsPerSecond", Str("5"));
    defaults.emplace_back("sendOriginalQuestion", Json(true));
    defaults.emplace_back("searchBilling", Str("auto"));
    defaults.emplace_back("fetchBilling", Str("auto"));
    defaults.emplace_back("searchBaseURL", Str(""));
    defaults.emplace_back("searchApiKeyEnv", Str(""));
    defaults.emplace_back("fetchBaseURL", Str(""));
    defaults.emplace_back("fetchApiKeyEnv", Str(""));
    store->Register("web-deepseek-api", ObjectSchema(std::move(dict)),
                    Json(std::move(defaults)));
  }

  // web-search-deepseek：原版 dsh-web-search-deepseek 的 Config（src/index.ts:71-82）。
  // 旧版 Anthropic Messages 侧的服务端搜索；apiKey 是 secret（字面量密钥）。
  {
    JsonObject dict;
    dict.emplace_back("apiKey", SecretField("DeepSeek API Key（字面量；优先于 apiKeyEnv）"));
    dict.emplace_back("apiKeyEnv",
                      StringField("凭据引用（环境变量名）", "DEEPSEEK_API_KEY"));
    dict.emplace_back("baseURL",
                      StringField("Anthropic 兼容端点基址（含 /v1；内核自己拼 /messages）",
                                  ""));
    dict.emplace_back("model", StringField("Anthropic 格式模型名", "deepseek-v4-flash"));
    dict.emplace_back("apiVersion", StringField("anthropic-version 头", "2023-06-01"));
    dict.emplace_back("maxTokens", StringField("Messages 请求的 max_tokens（默认 4096）", "4096"));
    dict.emplace_back("maxUses", StringField("每次请求的 web_search 服务端工具次数（默认 5）", "5"));
    JsonObject defaults;
    defaults.emplace_back("apiKeyEnv", Str("DEEPSEEK_API_KEY"));
    defaults.emplace_back("baseURL", Str(""));
    defaults.emplace_back("model", Str("deepseek-v4-flash"));
    defaults.emplace_back("apiVersion", Str("2023-06-01"));
    defaults.emplace_back("maxTokens", Str("4096"));
    defaults.emplace_back("maxUses", Str("5"));
    store->Register("web-search-deepseek", ObjectSchema(std::move(dict)),
                    Json(std::move(defaults)));
  }

  // plugin-market：原版 dsh-plugin-market 的 Config（src/index.ts:111-124）。
  //
  // **为什么这个 namespace 必须新增**（任务要求先确认 endpoints.cc 里没有同类）：
  //   全文件搜 indexes / marketplace / recommend 零命中，plugin-market 是本项目
  //   第一次出现的命名空间。它承载的是「用户自己填的市场索引 URL 列表」——
  //   原版 Config.indexes 就是 volatile string[]、默认 []（index.ts:112），
  //   代码里没有任何预置官方索引。所以这里也**一个 URL 都不预置**。
  //
  // 字段名逐字照抄原版 Config 的 camelCase（indexes / fetchTimeoutMs /
  // maxBytes / cacheTtlMs / detailMaxBytes），与 compaction 那块同一决策
  // （有原版对应物的必须跟原版字段名）。
  //
  // indexes 用 StringField（一行一个 URL）而不是数组表单：本内核的设置 schema
  // 是 schemastery 子集，数组表单（ArrayField）只用于 models.providers 这种
  // 「对象数组」，而 Flutter 设置页没有「多行文本 -> 迭代器」的渲染器。
  // 多行文本是能被现有表单渲染的等价形状，读取侧（recommend/plugin_market.cc
  // 的 ReadSettings）按行拆开，语义与原版数组一致。
  {
    JsonObject dict;
    dict.emplace_back(
        "indexes",
        StringField("插件市场索引 URL，一行一个（例：http://192.168.1.114:8080/index.json）。"
                    "留空 = 不配置任何索引源（原版默认也是空）。"
                    "**本内核不预置任何官方索引地址**",
                    ""));
    dict.emplace_back("fetchTimeoutMs",
                      StringField("抓取一个索引文档的超时毫秒（原版默认 15000）", "15000"));
    dict.emplace_back("maxBytes",
                      StringField("一个索引文档的字节上限（原版默认 134217728 = 128 MiB，"
                                  "内核实际收口到 8 MiB）",
                                  "134217728"));
    dict.emplace_back("cacheTtlMs",
                      StringField("索引文档的缓存寿命毫秒（原版默认 600000；"
                                  "内核每次 search 现抓，本字段仅保留形状）",
                                  "600000"));
    dict.emplace_back("detailMaxBytes",
                      StringField("详情文档的字节上限（原版默认 1048576；"
                                  "内核不支持读详情，本字段仅保留形状）",
                                  "1048576"));
    JsonObject defaults;
    defaults.emplace_back("indexes", Str(""));
    defaults.emplace_back("fetchTimeoutMs", Str("15000"));
    defaults.emplace_back("maxBytes", Str("134217728"));
    defaults.emplace_back("cacheTtlMs", Str("600000"));
    defaults.emplace_back("detailMaxBytes", Str("1048576"));
    store->Register("plugin-market", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }

  // tool-web：原版 dsh-tool-web 的 Config（src/index.ts:58-67）。
  //
  // 为什么这一层也要暴露：原版这 8 个值决定模型可见契约（searchMaxQueries 直接写进
  // schema 描述，searchMaxResults 决定输出上限），部署方按原版可以调；内核不许新造
  // 字段名，所以照抄原版字段名与默认值。
  // search / fetch 两个布尔（原版 index.ts:42-43）本内核不暴露：原版用它决定「注册哪个
  // 工具」，而内核的工具表是编译期固定的原生分支，运行时关掉一个工具就得改模型可见
  // 工具表而不是「注册/注销」——那会引入原版没有的、声明与执行可能不一致的状态。
  {
    JsonObject dict;
    dict.emplace_back("searchMaxResults",
                      StringField("一次 web_search 返回的来源上限（默认 10）", "10"));
    dict.emplace_back("searchMaxQueries",
                      StringField("一次 web_search 接受的查询数上限（默认 10）", "10"));
    dict.emplace_back("searchSummaryMaxChars",
                      StringField("每个来源摘要的字符上限（默认 800）", "800"));
    dict.emplace_back("fetchTimeoutMs", StringField("web_fetch 超时预算毫秒（默认 30000）",
                                                    "30000"));
    dict.emplace_back("searchTimeoutMs", StringField("web_search 超时预算毫秒（默认 30000）",
                                                     "30000"));
    dict.emplace_back("fetchMaxOutputChars",
                      StringField("web_fetch 完整输出字符上限（默认 200000）", "200000"));
    JsonObject defaults;
    defaults.emplace_back("searchMaxResults", Str("10"));
    defaults.emplace_back("searchMaxQueries", Str("10"));
    defaults.emplace_back("searchSummaryMaxChars", Str("800"));
    defaults.emplace_back("fetchTimeoutMs", Str("30000"));
    defaults.emplace_back("searchTimeoutMs", Str("30000"));
    defaults.emplace_back("fetchMaxOutputChars", Str("200000"));
    store->Register("tool-web", ObjectSchema(std::move(dict)), Json(std::move(defaults)));
  }
}

}  // namespace settings
}  // namespace dsh