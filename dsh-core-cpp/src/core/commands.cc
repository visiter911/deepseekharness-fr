// SPDX-License-Identifier: Apache-2.0
// src/core/commands.cc —— 斜杠命令的目录与执行。
//
// 原版是 `remote.commands.list(sessionId)` / `execute(sessionId, line, attachments)`，
// 由 interaction/commands 提供，命令本体分散在 command-goal / plan-mode /
// command-compact / permission-presets / session-log-export 等插件里。
// 本实现把这些能力收在一处，按原版的 descriptor 形状输出，
// 名字用原版的中英双语拼写（见 builtin.ts 的 builtinCommandTokens）。
#include <string>
#include <vector>

#include "dsh/core/engine.h"
// /权限 是真实写路径：读当前值要经 EffectiveSandboxMode，写要经 settings 层。
#include "dsh/core/permission.h"
#include "dsh/settings/store.h"

namespace dsh {
namespace {

/// 一条命令的描述符（原版 CommandDescriptor 的子集）。
struct CommandSpec {
  const char* name;       // 英文拼写（不带斜杠）
  const char* alias;      // 中文拼写（原版中英双语）
  const char* title;      // 菜单显示名
  const char* description;
  bool takes_argument;
};

// 与 packages/interaction/commands/src/builtin.ts 的 builtinCommandTokens 对齐。
constexpr CommandSpec kCommands[] = {
    {"goal", "目标", "目标", "为本次会话设置或查看长期目标", true},
    {"plan", "计划", "计划", "切换到计划模式：先出方案再动手", false},
    {"compact", "压缩", "压缩", "压缩上下文以腾出窗口", false},
    {"permission", "权限", "权限", "切换权限预设（只读 / 只读+编辑 / 完全访问）", true},
    {"feedback", "反馈", "反馈", "对本次回答给出反馈", false},
    {"export", "导出", "导出", "导出当前会话日志", false},
};

Json DescriptorJson(const CommandSpec& spec) {
  Json item(JsonObject{});
  item["name"] = Json(std::string(spec.name));
  // aliases 是客户端做输入过滤用的别名表（原版把中文拼写也放进候选）。
  JsonArray aliases;
  aliases.push_back(Json(std::string(spec.alias)));
  item["aliases"] = Json(std::move(aliases));
  item["title"] = Json(std::string(spec.title));
  item["description"] = Json(std::string(spec.description));
  item["takesArgument"] = Json(spec.takes_argument);
  return item;
}

}  // namespace

// `commands/list` 的 args 是扁平 `{sessionId?}`：原版签名 list(agent)，
// agent 由会话上下文给出，wire 上摊平成 sessionId。
Status Engine::CommandsList(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  JsonArray items;
  for (const auto& spec : kCommands) items.push_back(DescriptorJson(spec));
  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  *value = std::move(out);
  return Status();
}

// `commands/execute` 的 args 是扁平 `{sessionId, line, attachments?}`，
// line 是完整输入行（含前导斜杠）。
Status Engine::CommandsExecute(const Json& args, Json* value, void* user) {
  Engine* e = static_cast<Engine*>(user);
  const std::string session_id = args.get_string("sessionId");
  std::string line = args.get_string("line");
  if (line.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "line is required");
  }
  // 去掉前导斜杠与多余空白，得到 `name rest`。
  if (!line.empty() && line.front() == '/') line.erase(0, 1);
  const std::size_t sp = line.find(' ');
  const std::string name = sp == std::string::npos ? line : line.substr(0, sp);
  const std::string rest = sp == std::string::npos ? std::string() : line.substr(sp + 1);

  SessionRuntime* session = nullptr;
  {
    std::lock_guard<std::mutex> lock(e->mu_);
    session = e->FindSession(session_id);
  }
  if (session == nullptr) {
    return Status::Error(ErrorCode::kSessionNotFound, "no such session: " + session_id);
  }

  Json out(JsonObject{});
  // 命令执行结果：`{handled:bool, message?:string, prompt?:string}`
  // prompt 非空表示客户端应把它当作用户输入发给模型（如 /goal 带参数）。
  if (name == "goal" || name == "目标") {
    // 目标的唯一事实来源是 `goals.json`（`agent_ops.cc` 的 goals/* 端点）。
    // 命令层不复制存储，而是把「要设置的目标」回给客户端，由它调 goals/create。
    // 这样 `/目标 x` 与 UI 的目标条走同一条写入路径，不会两份状态打架。
    out["handled"] = Json(true);
    if (rest.empty()) {
      out["message"] = Json(
          std::string("用法：/目标 <要达成的事>。设置后会显示在输入卡上方。"));
    } else {
      out["goal"] = Json(rest);
    }
    *value = std::move(out);
    return Status();
  }
  if (name == "plan" || name == "计划") {
    out["handled"] = Json(true);
    out["prompt"] = Json(std::string("请先给出一个分步计划，不要直接改代码。"));
    *value = std::move(out);
    return Status();
  }
  if (name == "compact" || name == "压缩") {
    // 原版 /compact 是 ctx.compaction.compactNow(agent, signal, commandId)
    // （dsh-command-compact/src/index.ts:66-73），成功文案
    // 「Compacted {N} history items (~{M} tokens).」、无内容「No compactable history yet.」、
    // 六类失败各一句固定文案（:24-56）。这里走同一个 session/compact 端点实现，
    // 不在命令层复制压缩逻辑 —— 与 /权限 的「命令层只做参数解析 + 调端点」同口径。
    out["handled"] = Json(true);
    // 原版第一步就是「带参数 -> 回 USAGE，不压缩」
    // （dsh-command-compact/src/index.ts:63-65：if (invocation.rawInput.trim().length
    // > 0) return { kind:'error', text: USAGE }，USAGE = 'Usage: /compact (no
    // arguments)'，:14 逐字）。这条不能省：/compact 不接参数，静默忽略会让用户
    // 以为「/compact 保留 5 轮」这类写法生效了，实际行为与输入无关。
    if (!rest.empty()) {
      out["message"] = Json(std::string("Usage: /compact (no arguments)"));
      *value = std::move(out);
      return Status();
    }
    Json compact_args(JsonObject{});
    compact_args["sessionId"] = Json(session_id);
    compact_args["sourceCommandId"] = Json(std::string("command-compact"));
    Json compact_value;
    const Status compact_status =
        Engine::SessionCompact(compact_args, &compact_value, e);
    if (!compact_status.ok()) {
      out["message"] = Json(compact_status.message());
      *value = std::move(out);
      return Status();
    }
    const bool compacted = compact_value.get_bool("compacted", false);
    const std::string message = compact_value.get_string("message");
    out["message"] = Json(!compacted && message.empty()
                              ? std::string("No compactable history yet.")
                              : message);
    if (compacted) out["sourceEventSeq"] = compact_value["summarySeq"];
    *value = std::move(out);
    return Status();
  }
  if (name == "permission" || name == "权限") {
    // 原版 /permission 是一条**真实写路径**：校验名字 -> apply -> 分别写
    // sandbox/mode 与 approval/policy 事件 -> 回成功文案
    // （dsh-permission-presets/src/index.ts:254-275 的 handler、:398-418 的 apply）。
    // 早先这里只把参数原样回成「权限已切换为：X」，一个字节的状态都不写：
    // 用户以为收紧了权限，实际一点没变（A6 P4 判 P0 的原因）。
    //
    // 本内核把「写」落进设置层 permission.mode 的 user 层 —— 判定侧
    // （core/permission.cc 的 EffectiveSandboxMode）只认 user 层，所以这里写进去
    // 就是真的生效，没有第二份状态。
    out["handled"] = Json(true);
    const std::string preset = permission::ResolvePresetName(rest);
    if (preset.empty()) {
      // 无参数 = 查询当前值（原版 :266 的 "current preset ... (available: ...)"）。
      if (rest.empty()) {
        const std::string current =
            permission::UserModeText(e->settings_.get());
        const std::string effective = permission::SandboxModeName(
            permission::EffectiveSandboxMode(e->settings_.get(),
                                              e->config().permission_mode));
        std::string text = "当前权限预设：" + effective;
        if (!current.empty() && current != effective) {
          text += "（用户层设置：" + current + "，但生效值以校验后的为准）";
        }
        text += "；可选：" + permission::PresetNames();
        out["message"] = Json(text);
        out["mode"] = Json(effective);
        *value = std::move(out);
        return Status();
      }
      // 未知名字：报错并列出候选（原版 :268-270 的 unknown preset 分支）。
      out["message"] = Json("未知的权限预设 \"" + rest + "\"（可选：" +
                            permission::PresetNames() + "）");
      *value = std::move(out);
      return Status();
    }
    if (e->settings_ == nullptr) {
      out["message"] = Json(std::string("设置层未装配，无法切换权限"));
      *value = std::move(out);
      return Status();
    }
    // 走设置层写 user 层并立即落盘：与设置页下拉框写的是同一个字段，
    // 所以「设置页改」与「命令改」不可能出现两份互相打架的状态。
    settings::NamespaceView view;
    const Status st = e->settings_->Update(
        "permission", Json(JsonObject{{"mode", Json(preset)}}),
        settings::kAnyRevision, &view);
    if (!st.ok()) {
      out["message"] = Json("权限切换失败：" + st.message());
      *value = std::move(out);
      return Status();
    }
    (void)e->settings_->Save();
    out["message"] = Json("权限预设：" + preset);
    out["mode"] = Json(preset);
    *value = std::move(out);
    return Status();
  }
  if (name == "feedback" || name == "反馈") {
    out["handled"] = Json(true);
    out["message"] = Json(std::string("反馈通道尚未接入"));
    *value = std::move(out);
    return Status();
  }
  if (name == "export" || name == "导出") {
    out["handled"] = Json(true);
    out["message"] = Json(std::string("会话导出尚未接入"));
    *value = std::move(out);
    return Status();
  }

  // 未知命令：交给模型当普通输入（原版也是这个行为）。
  out["handled"] = Json(false);
  *value = std::move(out);
  return Status();
}

}  // namespace dsh
