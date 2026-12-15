// SPDX-License-Identifier: Apache-2.0
// src/loop/runtime_context.cc —— <system-reminder> 运行时上下文（增量投影）。
//
// 逐条对照原版 @deepseek-ai/dsh-agent-loop/src/runtime-context.ts:124-181。
// 每个函数的注释都写明「原版哪一行」，改这里之前先读那一行，不要凭印象补文案。
#include "dsh/loop/runtime_context.h"

#include <algorithm>
#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {
namespace {

/// 原版 runtime-context.ts:20 的 SOURCE 常量。
constexpr char kRuntimeContextKind[] = "runtime-context";

/// JS `\s` 的 ASCII 子集：\s 在 JS 里还含 \u00a0 等 Unicode 空格，
/// 差异已登记在报告里（只影响「转义闭合标签」这一处防御性改写）。
bool IsRegexSpace(char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

/// 取一条 user/message 的 message 本体。
///
/// 两种形状都认（本内核 endpoints.cc:407-417 写 {message, source}，
/// 原版 surface.ts:132-134 是 data 本体平铺），派生结果一致。
const Json* MessageOf(const Json& data, const Json** source_out) {
  if (source_out != nullptr) *source_out = data.find("source");
  const Json* message = data.find("message");
  if (message != nullptr && message->is_object()) {
    if (source_out != nullptr && *source_out == nullptr) *source_out = message->find("source");
    return message;
  }
  // data 本体形态：必须有 role 才算消息（否则是别的注入载荷）。
  if (data.find("role") != nullptr) return &data;
  return nullptr;
}

/// 把一份 source.sections 解析成 RuntimeContextSection；form 不是 snapshot 返回 false。
bool SectionsOfSource(const Json& source, std::vector<RuntimeContextSection>* out) {
  if (source.get_string("form") != "snapshot") return false;
  const Json* sections = source.find("sections");
  if (sections == nullptr || !sections->is_array()) return false;
  out->clear();
  for (const Json& item : sections->array()) {
    if (!item.is_object()) continue;
    RuntimeContextSection section;
    section.name = item.get_string("name");
    section.text = item.get_string("text");
    out->push_back(std::move(section));
  }
  return true;
}

/// JSON.stringify(string) 的等价物（原版用 JSON.stringify 渲染路径字面量）。
///
/// 本内核 Json 的序列化转义规则与 JSON.stringify 一致（json.cc:108-130：
/// \" \\ \b \f \n \r \t，其余 <0x20 用 \u00xx），所以直接借它，避免各写一份。
std::string Quoted(const std::string& text) { return Json(text).dump(); }

/// JSON.stringify(string[]) 的等价物（原版 additionalWritableRoots 是字符串数组）。
std::string QuotedArray(const std::vector<std::string>& values) {
  std::string out = "[";
  for (std::size_t i = 0; i < values.size(); ++i) {
    if (i != 0) out += ",";
    out += Quoted(values[i]);
  }
  out += "]";
  return out;
}

}  // namespace

const char kRuntimeContextCleared[] =
    "<system-reminder>\n"
    "Current runtime context: none. Earlier runtime-context snapshots no longer "
    "apply.\n"
    "</system-reminder>";

std::string EscapeRuntimeContextClosers(const std::string& text) {
  // 原版 runtime-context.ts:172：
  //   .replace(/<\/system-reminder\s*>/gi, tag => \<\${tag.slice(1)})
  // 即把 </system-reminder…> 改写成 <\/system-reminder…>（大小写不敏感），
  // 防止贡献方文本提前闭合外层提醒块。
  std::string out;
  out.reserve(text.size() + 8);
  std::size_t i = 0;
  while (i < text.size()) {
    // 找 "<" + "/" + "system-reminder"（忽略大小写）。
    if (text[i] == '<' && i + 1 < text.size() && text[i + 1] == '/') {
      static constexpr char kNeedle[] = "system-reminder";
      const std::size_t needle_len = sizeof(kNeedle) - 1;
      if (i + 2 + needle_len <= text.size()) {
        bool match = true;
        for (std::size_t k = 0; k < needle_len; ++k) {
          char c = text[i + 2 + k];
          if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
          if (c != kNeedle[k]) {
            match = false;
            break;
          }
        }
        if (match) {
          std::size_t j = i + 2 + needle_len;
          while (j < text.size() && IsRegexSpace(text[j])) ++j;
          if (j < text.size() && text[j] == '>') {
            // 命中：输出 "<\" + 原文从 tag.slice(1) 起的那段（含 '>'）。
            out.push_back('<');
            out.push_back('\\');
            out.append(text, i + 1, j - (i + 1) + 1);
            i = j + 1;
            continue;
          }
        }
      }
    }
    out.push_back(text[i]);
    ++i;
  }
  return out;
}

std::string RenderWorkingDirectorySection(const std::string& cwd) {
  // 原版 dsh-working-directory/src/index.ts:197-199 逐字：
  //   `Current working directory: \${JSON.stringify(this.get(session))}.`
  return "Current working directory: " + Quoted(cwd) + ".";
}

std::string RenderSandboxPolicySection(const std::string& mode,
                                       const std::string& workspace_root,
                                       const std::vector<std::string>* additional_writable_roots) {
  // 原版 dsh-sandbox-policy/src/index.ts:60-80 的 renderPolicyContext()。
  // 三句原文逐字照抄（含句号位置与末尾那句「Some platform temporary areas…」）。
  if (mode == "read-only") {
    return "Current DSH file policy: read-only. Any available operation enforced by "
           "the DSH file sandbox cannot modify files in the standing mode. Do not "
           "refuse a required modification from this policy alone: try an available "
           "tool normally and follow any denial and escalation guidance it returns.";
  }
  if (mode == "workspace-write") {
    std::string extra;
    if (additional_writable_roots != nullptr && !additional_writable_roots->empty()) {
      // 原版 :66-69：` Additional writable directories: \${JSON.stringify(additional)}.
      // On Windows, these additional grants apply to file tools only, not sandboxed
      // processes.`
      extra = " Additional writable directories: " +
              QuotedArray(*additional_writable_roots) +
              ". On Windows, these additional grants apply to file tools only, not "
              "sandboxed processes.";
    }
    return "Current DSH file policy: workspace-write. Any available operation enforced "
           "by the DSH file sandbox may modify files under the session workspace: " +
           Quoted(workspace_root) + "." + extra +
           " Some platform temporary areas may also be writable.";
  }
  if (mode == "danger-full-access") {
    return "Current DSH file policy: danger-full-access. The DSH file sandbox does not "
           "restrict file modifications by available operations.";
  }
  // 原版 :74-78 这里是 unreachable 抛错（SandboxMode 是封闭联合）。本内核
  // permission.mode 是设置层的字符串，可能有拼错的历史值；不声明比自创一句话安全。
  return std::string();
}

std::string RenderApprovalPolicySection(const std::string& policy) {
  // 原版 dsh-user-approval/src/index.ts:73-76 的两句原文。
  if (policy == "never") {
    return "Approval prompts are disabled in this session: actions that require "
           "approval are rejected automatically — do not request sandbox escalation "
           "(do not set `sandbox_permissions`).";
  }
  if (policy == "ask") {
    return "Approval prompts are enabled in this session: operations that require "
           "approval may ask through the configured answerers; without an available "
           "answerer, the request fails closed.";
  }
  return std::string();
}

std::vector<Json> BuildRuntimeContextSections(const RuntimeContextFacts& facts) {
  // 顺序 = 原版 rc2 CONTEXT_ORDERS（packages/core/system-prompt/src/index.ts:234-243）：
  //   WORKING_DIRECTORY 100 < SANDBOX_POLICY 110 < APPROVAL_POLICY 115
  // 空文本的贡献直接不产出（原版 renderContextSections 的 filter，:395-402）。
  //
  // **rc2 起工作目录不再出现在运行时快照里**：原版把它挪成 system prompt 的
  // required context 条目（packages/context/working-directory-context/src/index.ts:41-59），
  // 快照只剩 sandbox/approval。本内核同口径：这一段由 AgentLoop 组装 system 消息
  // 时直接并入系统提示文本（见 agent_loop.cc 的 system 段），此处不再产出。
  std::vector<Json> out;
  const auto push = [&out](const char* name, double order, std::string text) {
    if (text.empty()) return;
    JsonObject entry;
    entry.emplace_back("name", Json(std::string(name)));
    entry.emplace_back("order", Json(order));
    entry.emplace_back("text", Json(std::move(text)));
    out.push_back(Json(JsonObject(std::move(entry))));
  };

  // 工作目录（facts.cwd）在 rc2 里走 system prompt 的 required context，不在这里。
  //
  // workspace-write 的边界：原版 sessionWorkspaceRoot()（sandbox-policy:223-230）
  // 用会话 cwd，缺 cwd 才回落到部署根。这里同口径。
  const std::string& boundary =
      facts.sandbox_workspace_root.empty() ? facts.cwd : facts.sandbox_workspace_root;
  push("sandbox:policy", 110.0,
       RenderSandboxPolicySection(facts.sandbox_mode, boundary,
                                  facts.additional_writable_roots));
  push("approval:policy", 115.0, RenderApprovalPolicySection(facts.approval_policy));
  return out;
}

bool ParseRuntimeContextSections(const std::vector<Json>& items,
                                 std::vector<RuntimeContextSection>* out) {
  if (out == nullptr) return false;
  struct Ordered {
    double order = 0;
    RuntimeContextSection section;
  };
  std::vector<Ordered> ordered;
  for (const Json& item : items) {
    if (!item.is_object()) continue;
    Ordered entry;
    entry.order = item.find("order") != nullptr ? item.find("order")->as_double(0) : 0.0;
    entry.section.name = item.get_string("name");
    entry.section.text = item.get_string("text");
    // 原版 renderContextSections 只留 text 非空的贡献；name 用于 surface 归属，
    // 空 name 无法归属，按丢处理（原版靠注册表保证非空，这里防御）。
    if (entry.section.name.empty() || entry.section.text.empty()) continue;
    ordered.push_back(std::move(entry));
  }
  // 原版 assemble() :678-681：contexts.sort((a,b)=>a.order-b.order)，sort 稳定；
  // 同 order 时注册顺序（StringMap 插入序）决定先后。这里补 name 作次键，
  // 让「同一批贡献」在任何调用顺序下都渲染出同一串文本（增量语义的前提）。
  std::stable_sort(ordered.begin(), ordered.end(),
                   [](const Ordered& a, const Ordered& b) {
                     if (a.order != b.order) return a.order < b.order;
                     return a.section.name < b.section.name;
                   });
  out->clear();
  out->reserve(ordered.size());
  for (Ordered& entry : ordered) out->push_back(std::move(entry.section));
  return true;
}

void RuntimeContextProjection::Reset() {
  retained_exists_ = false;
  retained_sections_.reset();
  admitted_seq_ = -1;
}

void RuntimeContextProjection::RestoreFromEvents(const std::vector<Json>& events) {
  Reset();
  // 先收集被 replace 遮蔽过的 seq（原版 :135 的 `new Set(session.surface.nodes)`
  // 等价物：surface 上的节点才可能成为「当前保留的那一份」）。
  //
  // surfaceOp 的两种形态（dsh-session/src/types.ts:470-472，判定见
  // surface.ts:102-106 的 isReplacementSurfaceEvent = isSurfaceEvent &&
  // surfaceOp !== 'append'）：
  //   'append'              -> 进入 surface 尾部，不遮蔽任何节点；
  //   {op:'replace',startSeq,endSeq} -> 遮蔽这段既存节点。
  // ★ 关键：被遮蔽的 seq 列表是**信封级兄弟字段** `sourceEventSeqs`，不是
  // surfaceOp 的子字段。原版 Session.append 把两者摊平进同一个事件对象
  // （dsh-session/src/index.ts:527-536 的 snapshotAppend：
  //   surface = {...sourceEventSeqs === undefined ? {} : {sourceEventSeqs},
  //              ...surfaceOp === undefined ? {} : {surfaceOp}}），
  // 再由 :540-542 deepFreeze({type, seq, time, data, ...surface}) 平铺到顶层；
  // 类型上也是平级（types.ts:478-486 的 SurfaceIntent 是 {surfaceOp} 与
  // {sourceEventSeqs?} 的交叉类型）。本内核写侧同口径：events.cc:67/:95、
  // events.h:23 的信封文档、engine.cc:5514-5525 的 AppendEvent 全按信封级搬。
  // 所以这里必须从 event 读，读 op->find(...) 永远 nullptr，遮蔽判定会整体失效。
  // 外层 `!op->is_object() -> continue` 同时承担「只认 replace」的过滤：
  // 原版 surfaceOpOf（surface.ts:301-327）对字符串只认 'append'、对对象必须
  // 恰好 {op:'replace',startSeq,endSeq}（isReplaceOp，:290-299），所以对象形态
  // 即 replace；而 append 形态的 sourceEventSeqs 只是**溯源引用**（tool/result
  // 引用触发它的 assistant 节点等），不遮蔽任何节点，不能被当成 shadowed。
  // replace 缺该字段时无法定位被遮蔽节点，按「不遮蔽」处理（原版读日志会拒绝
  // 这种事件，见 surface.ts:329-365 的 assertSourceEventReferences；本内核读侧
  // 不因一条坏记录中断投影）。
  std::vector<std::int64_t> shadowed;
  for (const Json& event : events) {
    const Json* op = event.find("surfaceOp");
    if (op == nullptr || !op->is_object()) continue;
    const Json* sources = event.find("sourceEventSeqs");
    if (sources == nullptr || !sources->is_array()) continue;
    for (const Json& item : sources->array()) shadowed.push_back(item.as_int64(-1));
  }
  const auto is_shadowed = [&shadowed](std::int64_t seq) {
    return std::find(shadowed.begin(), shadowed.end(), seq) != shadowed.end();
  };

  // 原版 :136-143：eventsNewestFirst，命中第一条 owned 就 retained ??= null，
  // 若它仍在 surface 上则成为 retained 并 break。
  for (auto it = events.rbegin(); it != events.rend(); ++it) {
    const Json& event = *it;
    if (event.get_string("type") != "user/message") continue;
    const Json* data = event.find("data");
    if (data == nullptr || !data->is_object()) continue;
    const Json* source = nullptr;
    const Json* message = MessageOf(*data, &source);
    if (message == nullptr || source == nullptr || !source->is_object()) continue;
    if (source->get_string("kind") != kRuntimeContextKind) continue;
    retained_exists_ = true;  // retained ??= null
    const std::int64_t seq = event.get_int64("seq", -1);
    if (seq >= 0 && is_shadowed(seq)) continue;  // 已被遮蔽：不是 surface 节点
    admitted_seq_ = seq;
    retained_sections_.reset();
    std::vector<RuntimeContextSection> sections;
    if (SectionsOfSource(*source, &sections)) {
      retained_sections_ = std::move(sections);
    }
    return;  // 原版 break
  }
}

bool RuntimeContextProjection::NeedsCommit(
    const std::vector<RuntimeContextSection>& sections) const {
  // 原版 :166：从没有过快照 + 本次也没有贡献 -> 什么都不发。
  if (!retained_exists_ && sections.empty()) return false;
  // 原版 :167：previous !== undefined && deepEqualJson(previous, sections) -> 不发。
  // previous === undefined 有两种成因（retained 为 null，或旧快照没有结构化
  // sections），两者都必须重发 —— 无从比较就不敢假设相同。
  if (retained_sections_.has_value() && *retained_sections_ == sections) return false;
  return true;
}

bool RuntimeContextProjection::ProjectMessage(
    const std::vector<RuntimeContextSection>& sections, const std::string& message_id,
    Json* out) const {
  if (out == nullptr || !NeedsCommit(sections)) return false;

  // 原版 :168-170 的 intro 两句：首帧自报家门，替换帧声明作废旧快照
  // （包括被 compaction 摘要吞进去的那份）。
  const std::string intro =
      !retained_exists_
          ? "The following information describes your current session:"
          : "The following information describes your current session. It replaces "
            "earlier versions of this context, including any retained in conversation "
            "summaries.";

  // 原版 :171-172：body = sections.map(s => s.text).join('\n\n')，再统一转义闭合标签。
  std::string body;
  for (const RuntimeContextSection& section : sections) {
    if (!body.empty()) body += "\n\n";
    body += section.text;
  }
  body = EscapeRuntimeContextClosers(body);

  // 原版 :173-175：空贡献集合提交 CLEARED 固定文本，否则套 <system-reminder>。
  const std::string text = sections.empty()
                               ? std::string(kRuntimeContextCleared)
                               : "<system-reminder>\n" + intro + "\n\n" + body +
                                     "\n</system-reminder>";

  // 原版 :176-179 的 createUserMessage({content:[{type:'text',text}],
  // source:{kind:'runtime-context', form:'snapshot', sections}})。
  // id 是本内核加的（会话内唯一），原版由 createMessage 造随机 uuid。
  JsonArray content;
  Json block(JsonObject{});
  block["type"] = Json(std::string("text"));
  block["text"] = Json(text);
  content.push_back(std::move(block));

  JsonArray section_json;
  for (const RuntimeContextSection& section : sections) {
    JsonObject item;
    item.emplace_back("name", Json(section.name));
    item.emplace_back("text", Json(section.text));
    section_json.push_back(Json(JsonObject(std::move(item))));
  }

  JsonObject source;
  source.emplace_back("kind", Json(std::string(kRuntimeContextKind)));
  source.emplace_back("form", Json(std::string("snapshot")));
  source.emplace_back("sections", Json(std::move(section_json)));

  JsonObject message;
  message.emplace_back("id", Json(message_id));
  message.emplace_back("role", Json(std::string("user")));
  message.emplace_back("content", Json(std::move(content)));
  message.emplace_back("source", Json(JsonObject(std::move(source))));
  *out = Json(JsonObject(std::move(message)));
  return true;
}

void RuntimeContextProjection::Commit(const std::vector<RuntimeContextSection>& sections) {
  // 原版 :147-148 的 session/event 监听器：事件一落地就记住它的 sections。
  retained_exists_ = true;
  retained_sections_ = sections;
}

}  // namespace dsh
