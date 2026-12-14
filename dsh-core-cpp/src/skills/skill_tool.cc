// SPDX-License-Identifier: Apache-2.0
// src/skills/skill_tool.cc —— skills/list 端点 + 模型工具 skill + <skill_content> 渲染。
//
// 逐行对照（node_modules/@deepseek-ai）：
//   【skills/list 端点】dsh-api-session-controller/src/skill-catalog.ts:35-91
//       参数 request:{sessionId}                      :36-40
//       会话找不到 -> session/not-found                :51-55
//       cwd = projections.workingDirectory ?? header.cwd ?? defaultDirectory  :45-50
//       filter(isUserInvocable)                        :78
//       映射 {name, path?, description, whenToUse?, modelInvocable}  :80-86（字段序就是它）
//     types：同包 types.ts:222-244（SkillListRequest / SkillEntry / SkillListValue）
//     wire：dsh-api-remotes/lib/client.js 的 "skills/list" 条目（parameters 只有一个
//           name=wire=request、source=json -> 客户端发 {request:{sessionId}}）
//
//   【skill 工具】dsh-tool-skill/src/index.ts:84-164
//       name/description/parameters  :85-89
//       output.schema                :90-127
//       output.render                :128（[{type:'text', text: renderSkillContent(value)}]）
//       execute                      :130-160
//         name 文法校验 -> throw invalid skill name "<name>"               :131-133
//         列目录找 summary；找不到 -> skill "<name>" is unknown or no longer available  :138-141
//         非模型可调用 -> skill "<name>" is not available for model invocation           :142-144
//         载入；再查一次同样两条                                        :145-151
//         返回 {name, provider, resourceBase?, content}                 :152-159
//       presentCall                  :161-163（本内核没有 presentCall 面，不实现）
//
//   【渲染】dsh-skill/src/index.ts
//       renderSkillContent  :170-183（三种 resourceBase 提示 / 正文原样）
//       renderResourceHint  :185-214
//       escapeAttr          :216-218
//       escapeText          :226-228
//
//   【手势扫描】dsh-tool-skill/src/index.ts
//       SKILL_GESTURE       :429
//       invokedSkillNames   :438-451（只认 source.kind==='user' 的文本块，首见去重）
//
// 没有接线的两处（loop 不在本任务写入范围，见 skills.h 差距 1/2）：
//   * agent/pre-step 的 /name 注入（tool-skill :181-208）
//   * agent/pre-step 的 <available_skills> 目录消息（tool-skill :217-255）
// 两者的形状都在本文件里给全（BuildSkillInvocationMessage / SkillGestureNames），
// 只差 loop 开放一个「在 decision.messages 之后追加注入」的钩子。
#include "dsh/skills/skills.h"

#include <algorithm>
#include <cstddef>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace skills {
namespace {

namespace fs = std::filesystem;

// ---------------------------------------------------------------- 宿主回调登记

std::mutex g_host_mu;
const void* g_host_owner = nullptr;
HostCallbacks g_host;

/// 取一份回调快照（拷贝 std::function；调用方在锁外调用，避免在锁里跑装配层代码）。
HostCallbacks HostSnapshot() {
  const std::lock_guard<std::mutex> lock(g_host_mu);
  return g_host;
}

/// 从磁盘会话日志读取工作目录（原版 skill-catalog.ts:45-46 的
/// observation.projections.values.workingDirectory ?? observation.header.cwd 等价物）。
///
/// 为什么需要：原版的 skills/list 对冷会话（没有活 Agent）也成立，靠 sessionQuery
/// 的投影或 header.cwd 取 cwd；本内核的会话定位在装配层（Engine 的 sessions_），
/// 冷会话只存在于磁盘。所以这里按内核已有的会话目录布局
/// <home>/sessions/--<消毒 cwd>--/<id>.jsonl 扫一层（与 core/agent_ops.cc 的
/// FindSessionLogPath 同一口径），读首行 header 的 cwd 字段。
/// 找不到会话日志 / 首行不是 header / id 非法时返回 false（调用方按 session/not-found）。
bool ReadSessionHeaderCwd(const std::string& home_dir, const std::string& session_id,
                          std::string* cwd) {
  if (cwd == nullptr || home_dir.empty() || session_id.empty()) return false;
  // 文件名安全栅栏：session id 来自 wire，不能让它拼出 ../。
  if (session_id.find('/') != std::string::npos ||
      session_id.find('\\') != std::string::npos || session_id == "." ||
      session_id == "..") {
    return false;
  }
  std::error_code ec;
  const fs::path root_dir = fs::path(home_dir) / "sessions";
  if (!fs::is_directory(root_dir, ec)) return false;
  for (fs::directory_iterator it(root_dir, ec), end; !ec && it != end; it.increment(ec)) {
    std::error_code inner;
    if (!it->is_directory(inner)) continue;
    const fs::path candidate = it->path() / (session_id + ".jsonl");
    if (!fs::exists(candidate, inner)) continue;
    std::ifstream stream(candidate, std::ios::binary);
    if (!stream) return false;
    std::string line;
    if (!std::getline(stream, line)) return false;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    Json header;
    if (!Json::Parse(line, &header).ok() || !header.is_object()) return false;
    // 首行必须是 header 行（type:'session'），否则这是没有 header 的旧日志。
    if (header.get_string("type") != "session") return false;
    const std::string value = header.get_string("cwd");
    if (value.empty()) return false;
    *cwd = value;
    return true;
  }
  return false;
}

/// 解析一次发现用的 cwd / home（原版 workingDirectory.ensure + resolveDshHome）。
struct LookupContext {
  bool session_found = false;
  std::string cwd;
  std::string dsh_home;
};

LookupContext ResolveLookup(const std::string& session_id) {
  LookupContext out;
  const HostCallbacks host = HostSnapshot();
  if (host.session_cwd) {
    const SessionCwd found = host.session_cwd(session_id);
    out.session_found = found.found;
    out.cwd = found.cwd;
  }
  if (host.home_dir) out.dsh_home = host.home_dir();
  if (!out.session_found) {
    // 冷会话：从磁盘 header 取 cwd（原版 skill-catalog.ts:45-46 的口径）。
    std::string cwd;
    if (ReadSessionHeaderCwd(out.dsh_home, session_id, &cwd)) {
      out.session_found = true;
      out.cwd = cwd;
    }
  }
  if (out.cwd.empty() && host.default_cwd) out.cwd = host.default_cwd();
  return out;
}

/// 把 LookupContext 转成发现选项。
DiscoveryOptions OptionsOf(const LookupContext& lookup) {
  DiscoveryOptions options;
  options.cwd = lookup.cwd;
  options.dsh_home = lookup.dsh_home;
  return options;
}

/// ASCII 空白（原版正则里的 \s；见 SkillGestureNames 的说明）。
bool IsAsciiSpace(char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

// ---------------------------------------------------------------- 转义（原版逐字）

/// 原版 escapeAttr（dsh-skill/src/index.ts:216-218）：& -> &amp;、双引号 -> &quot;、< -> &lt;。
/// 顺序不能变：'&' 必须最先替换，否则会二次转义。
std::string EscapeAttr(std::string_view value) {
  std::string out;
  out.reserve(value.size());
  for (const char c : value) {
    switch (c) {
      case '&': out += "&amp;"; break;
      case '"': out += "&quot;"; break;
      case '<': out += "&lt;"; break;
      default: out.push_back(c);
    }
  }
  return out;
}

/// 原版 escapeText（:226-228）：& -> &amp;、< -> &lt;、> -> &gt;。
std::string EscapeText(std::string_view value) {
  std::string out;
  out.reserve(value.size());
  for (const char c : value) {
    switch (c) {
      case '&': out += "&amp;"; break;
      case '<': out += "&lt;"; break;
      case '>': out += "&gt;"; break;
      default: out.push_back(c);
    }
  }
  return out;
}

}  // namespace

void Attach(const void* owner, HostCallbacks callbacks) {
  const std::lock_guard<std::mutex> lock(g_host_mu);
  g_host_owner = owner;
  g_host = std::move(callbacks);
}

void Detach(const void* owner) {
  const std::lock_guard<std::mutex> lock(g_host_mu);
  if (g_host_owner != owner) return;  // 别的装配层已接管：不要撤销它的回调
  g_host_owner = nullptr;
  g_host = HostCallbacks();
}

std::string RenderSkillContent(const SkillCandidate& skill) {
  // 原版 renderResourceHint（:185-214）：resourceBase 缺席时按 provider 说明，
  // 否则按 kind 展开。本内核的 filesystem provider 恒给 directory，但三种分支
  // 都照抄（形状是原版公开契约的一部分）。
  std::vector<std::string> hint;
  if (skill.directory.empty()) {
    hint.push_back(std::string("Resources for this skill are managed by provider \"") +
                   EscapeText(skill.provider) + "\".");
    hint.push_back("Load referenced resources only as needed.");
  } else {
    hint.push_back("Base directory for this skill: " + EscapeText(skill.directory));
    hint.push_back(
        "Resolve relative paths mentioned by this skill against the base directory before "
        "using them. Load referenced resources only as needed.");
  }
  // 原版 :172-182 的数组字面量与 join(换行)，逐元素照抄。
  std::string out;
  out += "<skill_content name=\"" + EscapeAttr(skill.name) + "\">\n";
  out += "<skill_resources>\n";
  for (const std::string& line : hint) out += line + "\n";
  out += "</skill_resources>\n";
  out += "\n";
  out += "<skill_instructions>\n";
  out += skill.content;
  out += "\n";
  out += "</skill_instructions>\n";
  out += "</skill_content>";
  return out;
}

Status SkillsList(const Json& args, Json* value, void* user) {
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "skills/list output must not be null");
  }
  // 原版 strictCodec 是 additionalProperties:false 且只有 sessionId 一个键（
  // dsh-api-remotes/lib/client.js 的 "skills/list" 条目）。
  const std::string session_id = args.get_string("sessionId");
  if (session_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "skills/list requires a non-empty \"sessionId\"");
  }
  const LookupContext lookup = ResolveLookup(session_id);
  if (!lookup.session_found) {
    // 原版 :51-55 的 RemoteError('session/not-found', 'session "<id>" not found')。
    return Status::Error(ErrorCode::kSessionNotFound,
                         "session \"" + session_id + "\" not found");
  }
  CatalogSnapshot snapshot;
  const Status discover = DiscoverSkills(OptionsOf(lookup), &snapshot);
  if (!discover.ok()) {
    // 原版 :88-90 把列目录失败折成 gateway/internal + "skill listing failed: …"。
    return Status::Error(ErrorCode::kGatewayInternal,
                         "skill listing failed: " + discover.message());
  }
  JsonArray entries;
  for (const SkillCandidate& skill : snapshot.skills) {
    // 原版 :78 的 filter(isUserInvocable)：人类面只列用户可调用技能。
    if (!skill.invocation.user_invocable) continue;
    // 原版 :80-86 的键序：name, path?, description, whenToUse?, modelInvocable。
    JsonObject entry;
    entry.emplace_back("name", Json(skill.name));
    if (!skill.path.empty()) entry.emplace_back("path", Json(skill.path));
    entry.emplace_back("description", Json(skill.description));
    if (skill.has_when_to_use) entry.emplace_back("whenToUse", Json(skill.when_to_use));
    entry.emplace_back("modelInvocable", Json(skill.invocation.model_invocable));
    entries.push_back(Json(JsonObject(std::move(entry))));
  }
  JsonObject out;
  out.emplace_back("skills", Json(std::move(entries)));
  *value = Json(JsonObject(std::move(out)));
  return Status();
}

Json SkillToolDeclaration() {
  // 原版 tool-skill :86-89 的 name / description / parameters 逐字。
  JsonObject name_prop;
  name_prop.emplace_back("type", Json(std::string("string")));
  name_prop.emplace_back(
      "description", Json(std::string("The exact skill name from the available skills list.")));
  JsonObject properties;
  properties.emplace_back("name", Json(JsonObject(std::move(name_prop))));
  JsonArray required;
  required.emplace_back(Json(std::string("name")));
  JsonObject parameters;
  parameters.emplace_back("type", Json(std::string("object")));
  parameters.emplace_back("properties", Json(JsonObject(std::move(properties))));
  parameters.emplace_back("required", Json(std::move(required)));
  JsonObject fn;
  fn.emplace_back("name", Json(std::string("skill")));
  fn.emplace_back("description", Json(std::string(
      "Load the full instructions for a skill. Call it before acting on a task that names or "
      "clearly matches a skill in the session skill catalog.")));
  fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  return Json(JsonObject(std::move(entry)));
}

Status RunSkillTool(const std::string& session_id, const Json& args, Json* result) {
  if (result == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "skill tool output must not be null");
  }
  // 原版 pipeline.ts:719-726：工具错误一律渲染成 Error: <message>，同时 isError。
  auto fail = [result](ErrorCode code, const std::string& message) -> Status {
    Json body(JsonObject{});
    body["text"] = Json(std::string("Error: ") + message);
    body["ok"] = Json(false);
    Json meta(JsonObject{});
    meta["code"] = Json(std::string("skill"));
    body["meta"] = std::move(meta);
    *result = std::move(body);
    return Status::Error(code, "Error: " + message);
  };
  const std::string name = args.get_string("name");
  // 原版 :131-133：名字文法不过 -> throw invalid skill name "<name>"（不加别的解释）。
  if (!IsSkillName(name)) {
    return fail(ErrorCode::kArgumentsInvalid, "invalid skill name \"" + name + "\"");
  }
  const LookupContext lookup = ResolveLookup(session_id);
  DiscoveryOptions options = OptionsOf(lookup);
  CatalogSnapshot snapshot;
  const Status discover = DiscoverSkills(options, &snapshot);
  if (!discover.ok()) {
    return fail(ErrorCode::kGatewayInternal, discover.message());
  }
  // 原版 :138-144：先看目录里的 summary 是否存在、是否模型可调用。
  const SkillCandidate* summary = nullptr;
  for (const SkillCandidate& candidate : snapshot.skills) {
    if (candidate.name == name) {
      summary = &candidate;
      break;
    }
  }
  if (summary == nullptr) {
    return fail(ErrorCode::kNotFound,
                "skill \"" + name + "\" is unknown or no longer available");
  }
  if (!summary->invocation.model_invocable) {
    return fail(ErrorCode::kForbidden,
                "skill \"" + name + "\" is not available for model invocation");
  }
  // 原版 :145-151：再经 get() 载入，并对载入结果复核一次。
  SkillCandidate skill;
  if (!GetSkill(options, name, &skill)) {
    return fail(ErrorCode::kNotFound,
                "skill \"" + name + "\" is unknown or no longer available");
  }
  if (!skill.invocation.model_invocable) {
    return fail(ErrorCode::kForbidden,
                "skill \"" + name + "\" is not available for model invocation");
  }
  // 原版 output.render（:128）只取一行文本；本内核的模型面正文就是那句 render。
  Json body(JsonObject{});
  body["text"] = Json(RenderSkillContent(skill));
  body["ok"] = Json(true);
  // 客户端/探针需要的结构化部分：原版 output value 的字段集（:152-159），content 就是正文。
  JsonObject meta;
  meta.emplace_back("name", Json(skill.name));
  meta.emplace_back("provider", Json(skill.provider));
  JsonObject resource_base;
  resource_base.emplace_back("kind", Json(std::string("directory")));
  resource_base.emplace_back("path", Json(skill.directory));
  meta.emplace_back("resourceBase", Json(JsonObject(std::move(resource_base))));
  meta.emplace_back("content", Json(skill.content));
  body["meta"] = Json(JsonObject(std::move(meta)));
  *result = std::move(body);
  return Status();
}

std::vector<std::string> SkillGestureNames(const std::vector<Json>& messages) {
  // 原版 SKILL_GESTURE :429 / invokedSkillNames :438-451。
  // 正则 (^|空白)/([a-z0-9]+(?:-[a-z0-9]+)*)(?=空白|$) 的等价实现：按空白切词，
  // 词首是 '/'、其余部分是合法技能名的词即一次手势（lookahead 不吃空白，
  // 所以连续出现的两个手势都能命中，与 JS 的 lastIndex 推进一致）。
  std::vector<std::string> names;
  for (const Json& message : messages) {
    // 只扫直接用户输入的文本块：外部文本无法伪造手势（:441）。
    const Json* source = message.find("source");
    if (source == nullptr || !source->is_object()) continue;
    if (source->get_string("kind") != "user") continue;
    const Json* content = message.find("content");
    if (content == nullptr || !content->is_array()) continue;
    for (const Json& block : content->array()) {
      if (block.get_string("type") != "text") continue;
      const Json* text = block.find("text");
      if (text == nullptr || !text->is_string()) continue;
      const std::string& raw = text->as_string();
      std::size_t begin = 0;
      while (begin < raw.size()) {
        while (begin < raw.size() && IsAsciiSpace(raw[begin])) ++begin;
        std::size_t end = begin;
        while (end < raw.size() && !IsAsciiSpace(raw[end])) ++end;
        if (end <= begin) break;
        const std::string token = raw.substr(begin, end - begin);
        // 原版只认「整词形如 /<kebab>」：token 的第一个字符必须是 '/'，
        // 其余部分必须是合法技能名（其余字符一律不匹配）。
        if (token.size() >= 2 && token[0] == '/') {
          const std::string candidate = token.substr(1);
          if (IsSkillName(candidate) &&
              std::find(names.begin(), names.end(), candidate) == names.end()) {
            names.push_back(candidate);
          }
        }
        begin = end;
      }
    }
  }
  return names;
}

Json BuildSkillInvocationMessage(const SkillCandidate& skill, const std::string& invoked_name) {
  // 原版 tool-skill :200-204：
  //   source = { kind:'skill-invocation', name, form:'instructions' }（dsh-skill :146-152）
  //   content = [{ type:'text', text: renderSkillContent(skill) }]
  //   createUserMessage 生成随机 id（dsh-llm/src/message.ts:221-228）。
  // 本内核的 user 消息 id 前缀统一是 "user-"（engine.cc:246、agent_loop.cc:1292），
  // 与内核既有日志形状保持一致。
  Json message(JsonObject{});
  message["id"] = Json(std::string("user-") + RandomUuidV4());
  message["role"] = Json(std::string("user"));
  JsonArray content;
  JsonObject block;
  block.emplace_back("type", Json(std::string("text")));
  block.emplace_back("text", Json(RenderSkillContent(skill)));
  content.push_back(Json(JsonObject(std::move(block))));
  message["content"] = Json(std::move(content));
  JsonObject source;
  source.emplace_back("kind", Json(std::string("skill-invocation")));
  source.emplace_back("name", Json(invoked_name));
  source.emplace_back("form", Json(std::string("instructions")));
  message["source"] = Json(JsonObject(std::move(source)));
  return message;
}

}  // namespace skills
}  // namespace dsh
