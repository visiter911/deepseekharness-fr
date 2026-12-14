// SPDX-License-Identifier: Apache-2.0
// src/skills/probe/skills_probe.cc —— skills/list 端点 + skill 工具的端到端探针。
//
// 断言清单（每条都对应作业验收点）：
//   [1] 两个 SKILL.md 样本（.dsh/skills 下一目录 + .agents/skills 下一散文件）被
//       DiscoverSkills 发现，字段逐项正确（name/description/whenToUse/invocation/source/path）。
//   [2] skills/list 端点返回它们，形状 {skills:[{path?,name,description,whenToUse?,modelInvocable}]}，
//       键序照原版；只列 userInvocable（human-only 那条带 modelInvocable:false 但仍在表里）。
//   [3] 同名遮蔽：.dsh/skills（rank 100）胜过 .agents/skills（rank 200）。
//   [4] 名字非法 / 缺 description / 旧调用键的 SKILL.md 一律被忽略并告警。
//   [5] skill 工具：RunSkillTool 读出正文并渲染 <skill_content>（首尾逐字节比对）；
//       未知名字 / 非法名字 / 非模型可调用技能分别给出原版文案。
//   [6] 会话解析：活会话走 Attach 回调；冷会话走磁盘 header 的 cwd；查不到 -> session/not-found。
//   [7] 空 sessionId -> arguments-invalid（原版 strictCodec required:true）。
//   [8] 手势：SkillGestureNames 从 source.kind='user' 的文本块取 /name（首见去重），
//       非 user 来源不生效，'/usr/bin' 与 '5/8' 与 'x/office-docx' 不误命中。
//   [9] 注入消息形状（source{kind:'skill-invocation',name,form:'instructions'}）。
//  [10] skill 工具声明逐字（tool-skill :86-89）。
//  [11] IsSkillName 抽样（原版 SKILL_NAME 正则）。
//
// 为什么要一个 C++ 探针而不是 Dart 测试：发现与端点形状都是内核实现，Dart 侧只消费
// JSON。探针直接调真实实现，不经过 socket、不依赖设备。
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/skills/skills.h"
// wire 形状断言用真实 Router（ArgsShape::kRequest == 原版 Gateway 的 exactKeys 语义）。
#include "dsh/wire/router.h"

namespace fs = std::filesystem;

namespace {

int g_failures = 0;
int g_checks = 0;

void Check(bool condition, const std::string& label) {
  ++g_checks;
  if (condition) {
    std::printf("[PASS] %s\n", label.c_str());
    return;
  }
  ++g_failures;
  std::printf("[FAIL] %s\n", label.c_str());
}

void WriteFile(const fs::path& path, const std::string& text) {
  fs::create_directories(path.parent_path());
  std::ofstream out(path, std::ios::binary);
  out << text;
}

std::string SkillMd(const std::string& name, const std::string& description,
                    const std::string& extra, const std::string& body) {
  std::string text = "---\n";
  text += "name: " + name + "\n";
  text += "description: " + description + "\n";
  text += extra;
  text += "---\n";
  text += body;
  return text;
}

}  // namespace

int main() {
  using dsh::skills::CatalogSnapshot;
  using dsh::skills::DiscoveryOptions;
  using dsh::skills::HostCallbacks;
  using dsh::skills::SessionCwd;
  using dsh::skills::SkillCandidate;

  // ---- 造样本目录（全部落在临时目录下，不污染真实 $DSH_HOME）----
  const fs::path temp = fs::temp_directory_path() / "dsh-skills-probe";
  fs::remove_all(temp);
  const fs::path project = temp / "project";
  const fs::path home = temp / "home";
  // .git 让 findProjectRoot 认为 project 就是项目根（原版 :959-969）。
  fs::create_directories(project / ".git");
  WriteFile(project / ".dsh" / "skills" / "office-docx" / "SKILL.md",
            SkillMd("office-docx", "Create and validate Word documents.",
                    "whenToUse: When the user asks for a .docx.\n",
                    "Body line one.\nBody line two.\n"));
  // 散文件形态（原版 :744-745）：root 下的 .md 直接就是技能。
  WriteFile(project / ".agents" / "skills" / "flat-skill.md",
            SkillMd("flat-skill", "A flat markdown skill.", "", "flat body\n"));
  // 同名遮蔽：低优先级根里的同名技能必须被丢弃。
  WriteFile(project / ".agents" / "skills" / "office-docx" / "SKILL.md",
            SkillMd("office-docx", "SHOULD BE SHADOWED", "", "shadow body\n"));
  // 仅用户可调用：原版 skills/list 过滤的是 isUserInvocable，所以它**能**出现在目录里，
  // modelInvocable 为 false（dsh-skill/src/index.ts:1014-1023 的映射）。
  WriteFile(project / ".dsh" / "skills" / "human-only" / "SKILL.md",
            SkillMd("human-only", "Only a human may invoke this.",
                    "user-invocable: true\ndisable-model-invocation: true\n", "h body\n"));
  // 名字非法（大写）-> 必须被忽略。
  WriteFile(project / ".dsh" / "skills" / "BadName" / "SKILL.md",
            SkillMd("BadName", "must be ignored", "", "never\n"));
  // 缺 description -> 必须被忽略。
  WriteFile(project / ".dsh" / "skills" / "no-desc" / "SKILL.md",
            "\n---\nname: no-desc\n---\nbody\n");
  // 旧键（必须报错并忽略）：disableModelInvocation。
  WriteFile(project / ".dsh" / "skills" / "legacy-key" / "SKILL.md",
            SkillMd("legacy-key", "legacy invocation key", "disableModelInvocation: true\n",
                    "legacy body\n"));
  // 用户根（rank 400）：验证 user-dsh 的 .system 跳过。
  WriteFile(home / "skills" / ".system" / "SKILL.md",
            SkillMd("system-skill", "must be skipped for user-dsh", "", "sys\n"));
  WriteFile(home / "skills" / "user-helper" / "SKILL.md",
            SkillMd("user-helper", "A user-level helper.", "", "user body\n"));

  // ---- [1]/[3]/[4] 发现 ----
  DiscoveryOptions options;
  options.cwd = project.string();
  options.dsh_home = home.string();
  CatalogSnapshot snapshot;
  const dsh::Status discovered = dsh::skills::DiscoverSkills(options, &snapshot);
  Check(discovered.ok(), "DiscoverSkills returns ok");
  std::printf("[info] discovered %d skills (complete=%d)\n",
              static_cast<int>(snapshot.skills.size()), snapshot.complete ? 1 : 0);
  const SkillCandidate* office = nullptr;
  const SkillCandidate* flat = nullptr;
  const SkillCandidate* human_only = nullptr;
  const SkillCandidate* user_helper = nullptr;
  bool saw_system = false;
  bool saw_bad = false;
  bool saw_no_desc = false;
  bool saw_legacy = false;
  for (const SkillCandidate& skill : snapshot.skills) {
    std::printf("[info]   %s  source=%s  model=%d user=%d\n", skill.name.c_str(),
                skill.source.c_str(), skill.invocation.model_invocable ? 1 : 0,
                skill.invocation.user_invocable ? 1 : 0);
    if (skill.name == "office-docx") office = &skill;
    if (skill.name == "flat-skill") flat = &skill;
    if (skill.name == "human-only") human_only = &skill;
    if (skill.name == "user-helper") user_helper = &skill;
    if (skill.name == "system-skill") saw_system = true;
    if (skill.name == "BadName") saw_bad = true;
    if (skill.name == "no-desc") saw_no_desc = true;
    if (skill.name == "legacy-key") saw_legacy = true;
  }
  Check(office != nullptr, "office-docx discovered");
  Check(flat != nullptr, "flat .md skill discovered");
  Check(human_only != nullptr, "human-only discovered");
  Check(user_helper != nullptr, "user-dsh skill discovered");
  Check(!saw_system, "user-dsh .system skipped");
  Check(!saw_bad, "invalid skill name ignored");
  Check(!saw_no_desc, "missing description ignored");
  Check(!saw_legacy, "legacy invocation key rejected");
  if (office != nullptr) {
    std::printf("[info] office-docx path = %s\n[info] office-docx dir = %s\n",
                office->path.c_str(), office->directory.c_str());
    Check(office->source == "project-dsh", "office-docx source is project-dsh (rank 100)");
    Check(office->description == "Create and validate Word documents.",
          "office-docx description parsed");
    Check(office->has_when_to_use && office->when_to_use == "When the user asks for a .docx.",
          "office-docx whenToUse parsed");
    Check(office->invocation.model_invocable && office->invocation.user_invocable,
          "office-docx invocation defaults to true/true");
    Check(office->content == "Body line one.\nBody line two.",
          "office-docx body trimmed exactly");
    Check(office->directory == (project / ".dsh" / "skills" / "office-docx").string(),
          "office-docx resourceBase directory");
    Check(office->path.find(".dsh") != std::string::npos,
          "project-dsh wins same-name shadowing");
    Check(office->description != "SHOULD BE SHADOWED", "lower-rank duplicate discarded");
  }
  if (flat != nullptr) {
    Check(flat->source == "project-agents", "flat skill source is project-agents");
    Check(flat->directory == (project / ".agents" / "skills").string(),
          "flat skill resourceBase is the root itself (原版 :744-745)");
  }
  if (human_only != nullptr) {
    Check(!human_only->invocation.model_invocable,
          "disable-model-invocation: true -> modelInvocable=false");
    Check(human_only->invocation.user_invocable, "userInvocable default true");
  }

  // ---- [5] GetSkill + 渲染 ----
  SkillCandidate loaded;
  Check(dsh::skills::GetSkill(options, "office-docx", &loaded), "GetSkill finds office-docx");
  Check(!dsh::skills::GetSkill(options, "BadName", &loaded),
        "GetSkill rejects an invalid (non-kebab) name");
  Check(!dsh::skills::GetSkill(options, "no-such-skill", &loaded), "GetSkill unknown -> false");
  const std::string rendered = dsh::skills::RenderSkillContent(loaded);
  std::printf("[info] rendered skill_content:\n%s\n", rendered.c_str());
  const std::string head = "<skill_content name=\"office-docx\">";
  Check(rendered.compare(0, head.size(), head) == 0,
        "render starts with <skill_content name=…>");
  Check(rendered.find("<skill_resources>\nBase directory for this skill: ") !=
            std::string::npos,
        "resource hint is the directory form (原版 :193-198)");
  Check(rendered.find("<skill_instructions>\nBody line one.\nBody line two.\n"
                      "</skill_instructions>") != std::string::npos,
        "instructions block wraps the trimmed body");
  Check(rendered.size() > 16 &&
            rendered.compare(rendered.size() - 16, 16, "</skill_content>") == 0,
        "render ends with </skill_content>");

  // ---- 宿主回调：活会话 ----
  dsh::skills::Attach(&g_checks, HostCallbacks{
      [project](const std::string& id) -> SessionCwd {
        SessionCwd out;
        if (id != "session-live") return out;
        out.found = true;
        out.live = true;
        out.cwd = project.string();
        return out;
      },
      [project]() -> std::string { return project.string(); },
      [home]() -> std::string { return home.string(); }});

  dsh::Json value;
  dsh::Json args(dsh::JsonObject{{"sessionId", dsh::Json(std::string("session-live"))}});
  const dsh::Status listed = dsh::skills::SkillsList(args, &value, nullptr);
  Check(listed.ok(), "skills/list ok for a live session");
  std::printf("[info] skills/list value = %s\n", value.dump().c_str());
  const dsh::Json* skills = value.find("skills");
  Check(skills != nullptr && skills->is_array(), "value has a skills array");
  int listed_count = 0;
  bool listed_human_model_invocable = true;
  bool listed_has_path = false;
  bool listed_has_when_to_use = false;
  bool field_order_ok = true;
  if (skills != nullptr && skills->is_array()) {
    for (const dsh::Json& entry : skills->array()) {
      ++listed_count;
      // 键序必须是 name, path?, description, whenToUse?, modelInvocable（原版 :80-86）。
      const dsh::JsonObject& object = entry.object();
      if (object.empty() || object[0].first != "name") field_order_ok = false;
      if (object.empty() || object.back().first != "modelInvocable") field_order_ok = false;
      if (entry.get_string("name") == "human-only") {
        listed_human_model_invocable = entry.get_bool("modelInvocable", false);
      }
      if (entry.find("path") != nullptr) listed_has_path = true;
      if (entry.find("whenToUse") != nullptr) listed_has_when_to_use = true;
    }
  }
  std::printf("[info] skills/list returned %d entries\n", listed_count);
  Check(listed_count == 4, "skills/list lists exactly the 4 user-invocable skills");
  Check(field_order_ok, "entry key order follows 原版 :80-86");
  Check(!listed_human_model_invocable,
        "human-only entry carries modelInvocable:false (原版 :85)");
  Check(listed_has_path, "entries carry path (filesystem provider)");
  Check(listed_has_when_to_use, "entries carry whenToUse when present");

  // 未知会话（既不在 Attach 回调里，也没有磁盘日志）-> session/not-found。
  dsh::Json unknown_args(dsh::JsonObject{{"sessionId", dsh::Json(std::string("session-absent"))}});
  dsh::Json unknown_value;
  const dsh::Status unknown = dsh::skills::SkillsList(unknown_args, &unknown_value, nullptr);
  Check(!unknown.ok() && unknown.code() == dsh::ErrorCode::kSessionNotFound,
        "unknown session -> session/not-found (原版 :51-55)");
  std::printf("[info] unknown-session error = %s: %s\n",
              dsh::ErrorCodeName(unknown.code()), unknown.message().c_str());

  // ---- [7] 空 sessionId ----
  dsh::Json empty_args(dsh::JsonObject{});
  dsh::Json empty_value;
  const dsh::Status empty = dsh::skills::SkillsList(empty_args, &empty_value, nullptr);
  Check(!empty.ok() && empty.code() == dsh::ErrorCode::kArgumentsInvalid,
        "missing sessionId -> arguments-invalid");

  // ---- skill 工具 ----
  dsh::Json tool_result;
  const dsh::Status tool_ok =
      dsh::skills::RunSkillTool(
          "session-live",
          dsh::Json(dsh::JsonObject{{"name", dsh::Json(std::string("office-docx"))}}),
          &tool_result);
  Check(tool_ok.ok(), "skill tool ok for office-docx");
  Check(tool_result.get_bool("ok", false), "skill tool result ok=true");
  Check(tool_result.get_string("text").find("<skill_content name=\"office-docx\">") == 0,
        "skill tool text is the rendered <skill_content>");
  const dsh::Json* meta = tool_result.find("meta");
  Check(meta != nullptr && meta->get_string("name") == "office-docx", "meta carries name");
  Check(meta != nullptr && meta->get_string("provider") == "filesystem",
        "meta carries provider");
  Check(meta != nullptr &&
            meta->get_string("content") == "Body line one.\nBody line two.",
        "meta carries the raw content (原版 output value :158)");
  std::printf("[info] skill tool meta = %s\n", meta != nullptr ? meta->dump().c_str() : "null");

  dsh::Json unknown_tool;
  const dsh::Status tool_unknown =
      dsh::skills::RunSkillTool(
          "session-live",
          dsh::Json(dsh::JsonObject{{"name", dsh::Json(std::string("ghost-skill"))}}),
          &unknown_tool);
  Check(!tool_unknown.ok(), "skill tool unknown -> error");
  Check(unknown_tool.get_string("text") ==
            "Error: skill \"ghost-skill\" is unknown or no longer available",
        "unknown skill message matches 原版 :139-141");
  std::printf("[info] unknown skill text = %s\n", unknown_tool.get_string("text").c_str());

  dsh::Json invalid_tool;
  const dsh::Status tool_invalid =
      dsh::skills::RunSkillTool(
          "session-live",
          dsh::Json(dsh::JsonObject{{"name", dsh::Json(std::string("Bad Name"))}}),
          &invalid_tool);
  Check(!tool_invalid.ok(), "skill tool invalid name -> error");
  Check(invalid_tool.get_string("text") == "Error: invalid skill name \"Bad Name\"",
        "invalid name message matches 原版 :132");

  dsh::Json human_tool;
  const dsh::Status tool_human =
      dsh::skills::RunSkillTool(
          "session-live",
          dsh::Json(dsh::JsonObject{{"name", dsh::Json(std::string("human-only"))}}),
          &human_tool);
  Check(!tool_human.ok(), "skill tool refuses a non-model-invocable skill");
  Check(human_tool.get_string("text") ==
            "Error: skill \"human-only\" is not available for model invocation",
        "model-invocation refusal matches 原版 :142-144");

  // ---- [6] 冷会话：靠磁盘 header 的 cwd ----
  dsh::skills::Detach(&g_checks);
  dsh::skills::Attach(&g_checks, HostCallbacks{
      [](const std::string&) -> SessionCwd { return SessionCwd(); },
      []() -> std::string { return std::string(); },
      [home]() -> std::string { return home.string(); }});
  {
    // 用 Json 造 header 行（避免手写转义）：形状照 dsh-session-persistence-jsonl/src/format.ts:96-97。
    dsh::JsonObject header_object;
    header_object.emplace_back("type", dsh::Json(std::string("session")));
    header_object.emplace_back("version", dsh::Json(static_cast<std::int64_t>(4)));
    header_object.emplace_back("id", dsh::Json(std::string("session-disk")));
    header_object.emplace_back("createdAt", dsh::Json(static_cast<std::int64_t>(1)));
    header_object.emplace_back("cwd", dsh::Json(project.string()));
    header_object.emplace_back("isSeeded", dsh::Json(false));
    header_object.emplace_back("delegationDepth", dsh::Json(static_cast<std::int64_t>(0)));
    const dsh::Json header( dsh::JsonObject(std::move(header_object)) );
    std::printf("[info] header text = %s\n", header.dump().c_str());
    WriteFile(home / "sessions" / "--probe--" / "session-disk.jsonl", header.dump() + "\n");
  }
  dsh::Json disk_value;
  const dsh::Status disk_listed =
      dsh::skills::SkillsList(
          dsh::Json(dsh::JsonObject{{"sessionId", dsh::Json(std::string("session-disk"))}}),
          &disk_value, nullptr);
  Check(disk_listed.ok(), "cold session resolved from on-disk header cwd");
  Check(disk_value.find("skills") != nullptr, "cold session listing carries skills");
  std::printf("[info] cold-session skills/list = %s\n", disk_value.dump().c_str());
  // 路径穿越的 sessionId 必须被拒（文件名栅栏）。
  dsh::Json escape_value;
  const dsh::Status escape = dsh::skills::SkillsList(
      dsh::Json(dsh::JsonObject{{"sessionId", dsh::Json(std::string("..\\..\\evil"))}}),
      &escape_value, nullptr);
  Check(!escape.ok() && escape.code() == dsh::ErrorCode::kSessionNotFound,
        "path-traversal sessionId is refused");

  // ---- [8] 手势 ----
  std::vector<dsh::Json> messages;
  {
    dsh::Json m(dsh::JsonObject{{"id", dsh::Json(std::string("user-1"))}});
    dsh::JsonArray content;
    dsh::Json b(dsh::JsonObject{{"type", dsh::Json(std::string("text"))},
                                {"text", dsh::Json(std::string("please /office-docx and /flat-skill"))}});
    content.push_back(b);
    m["content"] = dsh::Json(std::move(content));
    m["source"] = dsh::Json(dsh::JsonObject{{"kind", dsh::Json(std::string("user"))}});
    messages.push_back(m);
  }
  {
    dsh::Json m(dsh::JsonObject{{"id", dsh::Json(std::string("user-2"))}});
    dsh::JsonArray content;
    dsh::Json b(dsh::JsonObject{{"type", dsh::Json(std::string("text"))},
                                {"text", dsh::Json(std::string("/should-not-count"))}});
    content.push_back(b);
    m["content"] = dsh::Json(std::move(content));
    m["source"] = dsh::Json(dsh::JsonObject{{"kind", dsh::Json(std::string("goal"))}});
    messages.push_back(m);
  }
  const std::vector<std::string> gestures = dsh::skills::SkillGestureNames(messages);
  std::printf("[info] gestures:");
  for (const std::string& name : gestures) std::printf(" %s", name.c_str());
  std::printf("\n");
  Check(gestures.size() == 2, "two gestures from one user message");
  Check(gestures.size() == 2 && gestures[0] == "office-docx" && gestures[1] == "flat-skill",
        "gesture order is first-seen order");
  Check(std::find(gestures.begin(), gestures.end(), "should-not-count") == gestures.end(),
        "non-user source cannot forge a gesture");

  // /usr/bin、5/8、x/office-docx 不误命中（原版正则的边界语义）。
  {
    dsh::Json message(dsh::JsonObject{{"id", dsh::Json(std::string("user-3"))}});
    dsh::JsonArray content;
    dsh::Json block(dsh::JsonObject{{"type", dsh::Json(std::string("text"))},
                                    {"text", dsh::Json(std::string("/usr/bin/ls 5/8 x/office-docx"))}});
    content.push_back(block);
    message["content"] = dsh::Json(std::move(content));
    message["source"] = dsh::Json(dsh::JsonObject{{"kind", dsh::Json(std::string("user"))}});
    const std::vector<std::string> boundary = dsh::skills::SkillGestureNames({message});
    Check(boundary.empty(), "/usr/bin, 5/8 and x/office-docx are not gestures");
  }

  // ---- [9] 注入消息形状（未接线，只验形状）----
  const dsh::Json injection = dsh::skills::BuildSkillInvocationMessage(loaded, "office-docx");
  const dsh::Json* injection_source = injection.find("source");
  std::printf("[info] injection = %s\n", injection.dump().c_str());
  Check(injection.get_string("role") == "user", "injection message role is user");
  Check(injection_source != nullptr &&
            injection_source->get_string("kind") == "skill-invocation",
        "injection source.kind is skill-invocation");
  Check(injection_source != nullptr &&
            injection_source->get_string("name") == "office-docx",
        "injection source.name is the invoked name");
  Check(injection_source != nullptr &&
            injection_source->get_string("form") == "instructions",
        "injection source.form is instructions (原版 dsh-skill :150-151)");

  // ---- [10] 声明形状 ----
  const dsh::Json declaration = dsh::skills::SkillToolDeclaration();
  std::printf("[info] skill declaration = %s\n", declaration.dump().c_str());
  const dsh::Json* fn = declaration.find("function");
  Check(declaration.get_string("type") == "function", "declaration type is function");
  Check(fn != nullptr && fn->get_string("name") == "skill", "declaration name is skill");
  Check(fn != nullptr &&
            fn->get_string("description").find("Load the full instructions for a skill.") == 0,
        "declaration description matches 原版 :86 逐字");
  const dsh::Json* parameters = fn == nullptr ? nullptr : fn->find("parameters");
  Check(parameters != nullptr && parameters->get_string("type") == "object",
        "parameters is an object schema");
  const dsh::Json* required = parameters == nullptr ? nullptr : parameters->find("required");
  Check(required != nullptr && required->is_array() && required->array().size() == 1 &&
            required->array()[0].as_string() == "name",
        "only name is required");
  const dsh::Json* props = parameters == nullptr ? nullptr : parameters->find("properties");
  const dsh::Json* name_prop = props == nullptr ? nullptr : props->find("name");
  Check(name_prop != nullptr && name_prop->get_string("type") == "string",
        "name parameter is a string");
  Check(name_prop != nullptr &&
            name_prop->get_string("description") ==
                "The exact skill name from the available skills list.",
        "name description matches 原版 :88 逐字");

  // ---- [11] 名字文法抽样 ----
  Check(dsh::skills::IsSkillName("office-docx"), "kebab name accepted");
  Check(dsh::skills::IsSkillName("a1"), "single segment accepted");
  Check(!dsh::skills::IsSkillName("Office-docx"), "uppercase rejected");
  Check(!dsh::skills::IsSkillName("office_docx"), "underscore rejected");
  Check(!dsh::skills::IsSkillName("-leading"), "leading hyphen rejected");
  Check(!dsh::skills::IsSkillName("trailing-"), "trailing hyphen rejected");
  Check(!dsh::skills::IsSkillName("double--hyphen"), "double hyphen rejected");
  Check(!dsh::skills::IsSkillName(""), "empty rejected");


  {
    // 重新挂回活会话回调：上面的冷会话段把 Attach 换成了空回调，Router 分支需要真实会话。
    dsh::skills::Attach(&g_checks, dsh::skills::HostCallbacks{
        [project](const std::string& id) -> dsh::skills::SessionCwd {
          dsh::skills::SessionCwd out;
          if (id != "session-live") return out;
          out.found = true;
          out.live = true;
          out.cwd = project.string();
          return out;
        },
        [project]() -> std::string { return project.string(); },
        [home]() -> std::string { return home.string(); }});
  }

  // ---- [12] wire 形状：Router 上的 skills/list 必须是 {request:{sessionId}} 包装 ----
  // 原版描述符只有一个名为 request 的参数（dsh-api-remotes/lib/client.js 的 "skills/list"
  // 条目），所以 Gateway 的 exactKeys 只接受 request 这一个键；本内核的 Router 用
  // ArgsShape::kRequest 表达同一件事。这里直接跑真实 Router（src/wire/router.cc），
  // 断言「包装形状成功、扁平形状报 missing request」。
  {
    dsh::Router router;
    router.Register("skills/list", &dsh::skills::SkillsList, nullptr, dsh::ArgsShape::kRequest);
    // (a) 正确形状
    dsh::Json envelope(dsh::JsonObject{{"type", dsh::Json(std::string("client-request"))},
                                        {"rpcId", dsh::Json(std::string("r1"))},
                                        {"method", dsh::Json(std::string("skills/list"))},
                                        {"payload", dsh::Json(dsh::JsonObject{{"args", dsh::Json(dsh::JsonObject{
                                            {"request", dsh::Json(dsh::JsonObject{{"sessionId", dsh::Json(std::string("session-live"))}})}})}})}});
    dsh::Json response;
    const dsh::Status dispatched = router.Dispatch(envelope, &response);
    const dsh::Json* result = response.find("result");
    std::printf("[info] wire response = %s\n", response.dump().c_str());
    Check(dispatched.ok(), "router dispatches skills/list for {request:{sessionId}}");
    Check(result != nullptr && result->get_bool("ok", false), "wire result ok=true");
    const dsh::Json* wire_value = result == nullptr ? nullptr : result->find("value");
    Check(wire_value != nullptr && wire_value->find("skills") != nullptr,
          "wire value carries skills");
    // (b) 扁平形状（少包一层 request）必须报 arguments-invalid
    dsh::Json flat(dsh::JsonObject{{"type", dsh::Json(std::string("client-request"))},
                                    {"rpcId", dsh::Json(std::string("r2"))},
                                    {"method", dsh::Json(std::string("skills/list"))},
                                    {"payload", dsh::Json(dsh::JsonObject{{"args", dsh::Json(dsh::JsonObject{
                                        {"sessionId", dsh::Json(std::string("session-live"))}})}})}});
    dsh::Json flat_response;
    const dsh::Status flat_status = router.Dispatch(flat, &flat_response);
    const dsh::Json* flat_result = flat_response.find("result");
    const dsh::Json* flat_error = flat_result == nullptr ? nullptr : flat_result->find("error");
    std::printf("[info] flat-args response = %s\n", flat_response.dump().c_str());
    Check(!flat_status.ok() && flat_status.code() == dsh::ErrorCode::kArgumentsInvalid,
          "flat args (no request wrapper) -> arguments-invalid");
    Check(flat_error != nullptr && flat_error->get_string("code") == "gateway/arguments-invalid",
          "flat args error code is gateway/arguments-invalid");
  }

  std::printf("\n== %d checks, %d failures ==\n", g_checks, g_failures);
  fs::remove_all(temp);
  return g_failures == 0 ? 0 : 1;
}
