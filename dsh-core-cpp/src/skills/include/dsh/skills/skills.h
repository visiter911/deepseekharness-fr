// SPDX-License-Identifier: Apache-2.0
// src/skills/include/dsh/skills/skills.h —— 技能目录：发现 / 载入 / 渲染 / 两个对外面。
//
// 原版出处（全部实读本机 resources/app/dsh/node_modules/@deepseek-ai）：
//   * 技能名文法与目录合并规则：dsh-skill/src/index.ts
//       SKILL_NAME           :21   /^[a-z0-9]+(?:-[a-z0-9]+)*$/
//       isSkillName          :35-37
//       isModelInvocable     :126-128
//       isUserInvocable      :135-137
//       renderSkillContent   :170-183（<skill_content>/<skill_resources>/<skill_instructions>）
//       renderResourceHint   :185-214（directory / url / opaque 三种 resourceBase）
//       escapeAttr           :216-218（& " <）
//       escapeText           :226-228（& < >）
//       SkillSummary         :56-74（path? / name / description / whenToUse? / invocation / source / provider / resourceBase?）
//       BUNDLED_SKILL_RANK   :28（600）
//       get()                :500-517（名字文法校验 + 载入后 name 必须与候选一致）
//       compareIndexedCandidates :807-811（rank -> providerOrder -> localOrder）
//       compareSkillSummary  :797-805（最终按 name 的 code-unit 升序）
//   * 目录来源与解析：dsh-skill-filesystem/src/index.ts
//       优先级常量           :35-39  project-dsh 100 / project-agents 200 /
//                                   custom 300 / user-dsh 400 / user-agents 500
//       roots()              :251-271（项目两个根、custom、user 两个根、bundled）
//       discoverRoot()       :737-765（目录 -> <dir>/SKILL.md；散文件 -> *.md）
//       parseSkillFile()     :811-854（frontmatter 必需 name+description、name 文法、
//                                   invocation、body.trim()）
//       parseFrontmatter()   :931-943
//       findClosingFrontmatter :945-957
//       stringField          :1004-1007（非空字符串才算存在）
//       optionalString       :1009-1012
//       parseInvocationPolicy :1014-1024（disable-model-invocation / user-invocable）
//       rejectLegacyInvocationKey :1026-1030（三个旧键必须报错）
//       frontmatterBoolean   :1032-1051（bool / 1/0 / true|false|yes|no|on|off）
//       findProjectRoot      :959-969（向上找 .git，找不到退回 cwd）
//       collectLayer 去重    :567-582（同名保留 rank 最高者并告警）
//   * 人类可调用目录端点：dsh-api-session-controller/src/skill-catalog.ts:35-91
//       · list(request: {sessionId}, signal) -> {skills: SkillEntry[]}
//       · 只回 isUserInvocable（:78），映射字段见 :80-86
//     wire 形状（原版 TypertGateway 描述符）：dsh-api-remotes/lib/client.js 的
//       "skills/list" 条目 —— parameters 只有一个、name/wire 均为 `request`、source 为
//       json，所以客户端发的是 {request:{sessionId}}（与 session/create 同一种包装）。
//       result schema 逐字：{skills:[{path?,name,description,whenToUse?,modelInvocable}]}
//     types：dsh-api-session-controller/src/types.ts:222-244（SkillListRequest / SkillEntry /
//       SkillListValue）。strictCodec 是 additionalProperties:false —— 请求体只有 sessionId
//       一个键，**没有** cwd。
//   * 模型工具：dsh-tool-skill/src/index.ts
//       defineTool           :84-164（name `skill`、description、parameters{name}、
//                              output.schema / output.render / execute :130-160 / presentCall :161-163）
//       SKILL_GESTURE        :429   /(^|\s)\/([a-z0-9]+(?:-[a-z0-9]+)*)(?=\s|$)/g
//       invokedSkillNames    :438-451（只扫 source.kind==='user' 的文本块）
//       注入点 agent/pre-step :181-208（用户消息里出现 /name 时把 renderSkillContent
//                              作为 instructions 形态的 user 消息追加到该 step 末尾）
//
// 本内核的**能力差距**（不在这里偷偷补齐，报告里逐条写明）：
//   1) agent/pre-step 没有对应钩子：内核 step 循环只有一个 pending user/message 槽
//      （loop/agent_loop.h:181 SetPendingUserMessage），没有「在 decision.messages 之后
//      追加注入消息」的通道，而 src/loop 不在本任务写入范围内。所以 `/name` 手势注入
//      没有接线；BuildSkillInvocationMessage() 给出逐字对齐原版的消息形状，等 loop 开放
//      pre-step 钩子后一行接上。
//   2) 模型看不到 <available_skills> 目录：原版由 tool-skill 的第二个 agent/pre-step
//      监听器（:217-255）发一条 source.kind==='skill-catalog' 的 user 消息。同样缺
//      pre-step 钩子，故未实现。
//   3) YAML 只解析原版 SKILL.md 用到的扁平标量子集（见 discovery.cc 的注释）：内核
//      没有 yaml 依赖，不引第三方也不自造完整 YAML。
//   4) customSkillDirs（rank 300）在桌面是配置项，内核设置层没有这一项，故不扫。
//   5) 环境根：$DSH_AGENTS_HOME / $HOME/.agents（rank 500）、$DSH_BUNDLED_SKILL_DIR
//      （rank 600）按原版 resolveRoot 的取值顺序读；读不到就跳过（不编造路径）。
//   6) 插件宿主的 ctx.skills 仍是空 shim（src/pluginhost/shims/ctx-compat.js 的 makeRegistry
//      只有 register/entries），补 list/get 需要改 shim，不在本任务写入范围。
#pragma once

#include <functional>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace skills {

/// 技能名是否合法（原版 dsh-skill/src/index.ts:21 的 SKILL_NAME）。
bool IsSkillName(std::string_view name);

/// 调用策略（原版 SkillInvocationPolicy，同文件 :48-54）。
struct InvocationPolicy {
  /// 模型面（工具表、skill 工具）是否包含它（:126-128）。
  bool model_invocable = true;
  /// 人类面（skills/list、/name 手势）是否包含它（:135-137）。
  bool user_invocable = true;
};

/// 一条技能（原版 SkillSummary + SkillDefinition 的合并投影；本内核只需要这些字段）。
struct SkillCandidate {
  /// 绝对 SKILL.md 路径（原版 SkillSummary.path?，filesystem provider 恒有）。
  std::string path;
  /// kebab-case 标识（/name 引用它）。
  std::string name;
  /// 一行路由说明。
  std::string description;
  /// 额外路由指引（原版 whenToUse?；空 = 该键缺席）。
  bool has_when_to_use = false;
  std::string when_to_use;
  InvocationPolicy invocation;
  /// 发现来源（原版 SkillSource）：project-dsh / project-agents / user-dsh /
  /// user-agents / bundled。
  std::string source;
  /// provider 名（原版 filesystem provider 的 name，默认 "filesystem"）。
  std::string provider = "filesystem";
  /// 相对资源基准目录（原版 resourceBase:{kind:'directory',path}）。
  std::string directory;
  /// 正文（frontmatter 之后的部分，已 trim）。
  std::string content;
};

/// 一次发现用的上下文。
struct DiscoveryOptions {
  /// 会话工作目录；空 = 没有项目根（只扫用户根）。
  std::string cwd;
  /// $DSH_HOME（用户根 `<dsh_home>/skills`）。
  std::string dsh_home;
};

/// 一次目录快照（原版 SkillCatalogSnapshot，dsh-skill/src/index.ts:230-236）。
struct CatalogSnapshot {
  /// 按 name 升序的获胜条目。
  std::vector<SkillCandidate> skills;
  /// 是否所有根都完整枚举（某个根读失败 -> false）。
  bool complete = true;
};

/// 列目录：扫项目两个根 + 用户根 + （有环境变量时）共享/内置根，同名按 rank 合并。
Status DiscoverSkills(const DiscoveryOptions& options, CatalogSnapshot* out);

/// 按名字载入一条（等价 ctx.skills.get(name)：先校验文法，再重新读文件并复核 name）。
/// @returns 找到为 true。
bool GetSkill(const DiscoveryOptions& options, const std::string& name,
              SkillCandidate* out);

/// 渲染一条技能为模型可见的 <skill_content> 块（原版 renderSkillContent :170-183 逐字）。
std::string RenderSkillContent(const SkillCandidate& skill);

// ---------------------------------------------------------------- 宿主上下文
//
// 端点与工具都要「这个会话的工作目录」。内核里会话在 Engine 的私有 sessions_ 里，
// 而 src/skills 不依赖 core（否则 modules 之间互相依赖），所以让装配层在
// Engine::Start 里 Attach 一份回调；未 Attach（探针/单测）时就只靠磁盘 header。
struct SessionCwd {
  /// 找到会话为 true。
  bool found = false;
  /// 是「活会话」（Engine 内存里有它）为 true；false 表示只从磁盘 header 读到。
  bool live = false;
  /// 工作目录。
  std::string cwd;
};

struct HostCallbacks {
  /// 查会话工作目录（原版 workingDirectory.ensure(agent) 的等价物）。
  std::function<SessionCwd(const std::string& session_id)> session_cwd;
  /// 没有会话时的兜底目录（原版 workingDirectory.defaultDirectory）。
  std::function<std::string()> default_cwd;
  /// $DSH_HOME（用于扫描用户根与定位会话日志）。
  std::function<std::string()> home_dir;
};

/// 装配层登记回调（同一进程只允许一个 owner；见 skill_tool.cc 的说明）。
void Attach(const void* owner, HostCallbacks callbacks);

/// 装配层撤销登记（Engine 析构时调；owner 不符则什么都不做）。
void Detach(const void* owner);

// ---------------------------------------------------------------- 对外两面

/// skills/list 一元端点（ArgsShape::kRequest：args 是 {request:{sessionId}} 剥壳后的
/// {sessionId}）。成功写 {skills:[{path?,name,description,whenToUse?,modelInvocable}]}。
/// 会话找不到 -> session/not-found（原版 skill-catalog.ts:51-61 的 RemoteError）。
Status SkillsList(const Json& args, Json* value, void* user);

/// 模型工具 `skill` 的声明（OpenAI function 形状；schema 逐字照 tool-skill :86-89）。
/// engine.cc 的 list_tools 直接 push_back 它。
Json SkillToolDeclaration();

/// 执行 `skill` 工具：args {name}。成功写 {text, ok, meta}，meta 是原版 output
/// value（{name, provider, resourceBase?, content}）。失败按原版 pipeline 口径
/// 折成 text=Error: <message> 并回非 ok 的 Status。
Status RunSkillTool(const std::string& session_id, const Json& args, Json* result);

/// 从一轮 step 收到的用户消息里抽 /name 手势（原版 SKILL_GESTURE 正则 +
/// invokedSkillNames，dsh-tool-skill/src/index.ts:429、:438-451）：
/// 只扫 source.kind==='user' 的文本块，按首见顺序去重。
/// @param messages 该 step 的 messages 数组（UserMessage 形状的对象）。
/// @returns 候选技能名（未与目录对账）。
std::vector<std::string> SkillGestureNames(const std::vector<Json>& messages);

/// 一条注入消息（原版 createUserMessage + source{kind:'skill-invocation',
/// name, form:'instructions'}，dsh-skill/src/index.ts:146-152 与 tool-skill :200-204）。
/// 形状逐字对齐；当前**没有**接线点（见文件头差距 1），保留给 pre-step 钩子开放后使用。
Json BuildSkillInvocationMessage(const SkillCandidate& skill, const std::string& invoked_name);

}  // namespace skills
}  // namespace dsh
