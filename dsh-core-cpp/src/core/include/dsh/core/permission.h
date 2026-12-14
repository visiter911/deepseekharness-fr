// SPDX-License-Identifier: Apache-2.0
// src/core/include/dsh/core/permission.h —— 权限判定（沙箱模式）的唯一实现。
//
// 本文件解决审计 A6（notes/audit/A6-capabilities.md）里 P4/P5/P6 三条 P0：
//   * settings.permission.mode 是死配置（没有任何代码读它）；
//   * /权限 命令只回一句「权限已切换为：X」，不改任何状态；
//   * read-only 模式零保护（fs/shell 工具直通）。
//
// ---- 原版依据（逐条抄，不自创）----
// 1) 模式的封闭取值与意义：
//    node_modules/@deepseek-ai/dsh-sandbox-policy/src/session-mode.ts:42
//      SANDBOX_MODES = ['read-only', 'workspace-write', 'danger-full-access']
//    dsh-sandbox-policy/src/index.ts:61-80（renderPolicyContext：read-only 不可改文件；
//      workspace-write 只能改 workspaceRoot；danger-full-access 不限制）
//    dsh-sandbox-policy/src/index.ts:95-97、137-143（部署缺省，fail-safe 是 read-only）
// 2) 每次能力调用现算策略，优先级 request.mode > 会话覆盖 > 部署缺省：
//    dsh-sandbox-policy/src/index.ts:208-220（resolve）
// 3) 拒绝发生在**派发之前**，不是执行完之后再报错：
//    dsh-user-approval/src/index.ts:296-301（'never' 在 decide() 里、dispatch 之前
//      直接 return 'rejected'，注释专门解释为什么必须在服务自身路径里判）
//    dsh-tool-fs/src/sandbox.ts:89-114（resolvePolicy 先算策略再交给 mutation）
// 4) 拒绝文案（模型可见）必须是这个标记，两种强制族共用同一套词汇：
//    dsh-sandbox/src/escalation.ts:108-110
//      `[sandbox: file access denied under <mode> mode]`
//    dsh-tool-fs/src/sandbox.ts:139-143（FS_SANDBOX_DENIED 映射成 marker + 升权提示）
//    dsh-tool-bash/README.zh.md:70（bash 被拒时也是同一句 marker）
// 5) workspace-write 的边界就是会话 cwd（workspaceRoot）：
//    dsh-sandbox-policy/src/index.ts:222-230（sessionWorkspaceRoot = session.header.cwd）
//    dsh-sandbox/src/roots.ts:87-91（workspaceWritableRoots = 工作区根 + 显式额外目录）
//
// ---- 与原版的已知差距（不在本任务范围，报告里单列，绝不假装已经等价）----
//   * 原版的 workspace-write 额外允许 `/tmp` 与 os.tmpdir()（roots.ts:103-105）；
//     本实现只认工作区根（更严格，属 fail-closed 方向）。
//   * 原版靠系统调用层强制（Seatbelt / Landlock / bwrap），本内核没有该层。
//     所以 shell/pwsh 命令**执行后**写了哪些文件无法事后判定：
//       - read-only：整条命令直接拒绝（宁可少做，也不给「以为收紧了其实没有」的假象）；
//       - workspace-write：放行（原版也放行，只是原版有内核级约束），残余风险如实记录。
//   * 原版沙箱拒绝后可带 sandbox_permissions + justification 升权重试（escalation.ts:88-98、
//     tool-fs/sandbox.ts:60-73）。本内核没有升权通道，也就**不声明**这两个参数
//     （原版只在挂载了 confining 后端时才声明，见 tool-fs/sandbox.ts:39-51）。
//   * 原版的 approval 策略（ask/never）与 permission/preset 事件（permission-presets/
//     src/index.ts:53、:402-418）本实现未接：本文件只接 sandbox 模式这一个 knob。
#pragma once

#include <string>
#include <string_view>

namespace dsh {

namespace settings {
class SettingsStore;
struct NamespaceView;
}  // namespace settings

namespace permission {

/// 文件/命令能力的沙箱模式。取值与原版 SANDBOX_MODES 逐字一致
/// （dsh-sandbox-policy/src/session-mode.ts:42）。
enum class SandboxMode {
  kReadOnly = 0,        ///< wire: "read-only"
  kWorkspaceWrite,      ///< wire: "workspace-write"
  kDangerFullAccess,    ///< wire: "danger-full-access"
};

/// @returns 模式的 wire 名（与设置层、Flutter 下拉框的取值同一套字符串）。
const char* SandboxModeName(SandboxMode mode) noexcept;

/// 解析 wire 字符串。未知值回落到 fallback（调用方决定 fail-safe 方向）；
/// 原版对未知模式是 zod 校验直接抛错，本实现取 fail-closed 的 read-only。
SandboxMode ParseSandboxMode(std::string_view text, SandboxMode fallback) noexcept;

/// 该工具名是否属于「会改动文件系统」的一类。
///
/// 原版由各工具的 execute 自己 stamp 策略（tool-fs 的 write/edit、tool-bash 的 bash），
/// 没有统一的名字清单；本内核是在 dispatcher 里按名字分发，所以清单放在这里，
/// 并与 dispatcher 的分支逐字对应（read/glob/grep/ask_question/todo_write 是读类）。
///
/// @param name 模型发来的工具名（可能是别名）。
/// @returns true 表示写类，需要过权限判定。
bool IsWriteTool(const std::string& name);

/// 一次工具调用的判定结果。
struct Decision {
  bool allowed = true;
  /// 模型可见的拒绝正文（仅在 !allowed 时有意义）。第一行是原版 marker，
  /// 后续行是本内核补的中文说明（说明为什么整条命令被拒，不替换 marker）。
  std::string message;
};

/// 判定一次工具调用。
///
/// 这是**纯函数**（不读设置、不碰磁盘之外的东西），所以可以被探针直接驱动：
/// 拒绝必须在任何副作用之前发生，判定本身也必须是可单测的。
///
/// @param mode 本次调用要遵守的沙箱模式（由 EffectiveSandboxMode 现算）。
/// @param tool_name 模型发来的工具名。
/// @param path 工具参数里的路径（write/edit 才有意义；其它传空串）。
/// @param workspace_root 会话 cwd，即 workspace-write 的写入边界
///        （dsh-sandbox-policy/src/index.ts:222-230）。
/// @returns allow/deny + 模型可见文案。
Decision Evaluate(SandboxMode mode, const std::string& tool_name,
                  const std::string& path, const std::string& workspace_root);

/// 读出这一轮真正生效的沙箱模式。
///
/// 语义严格按原版 resolve() 的优先级（dsh-sandbox-policy/src/index.ts:208-220）：
///   显式 request.mode（本内核无升权通道，暂无）
///   > 会话覆盖（本内核即设置层 permission.mode 的**用户层**）
///   > 部署缺省（EngineConfig.permission_mode）
///
/// 为什么只认 user 层而不是合并后的 value：settings 的 schema 默认值只服务于
/// 设置页渲染，原版语义里它并不存在——缺省值来自部署配置。合并层会让
/// EngineConfig.permission_mode 重新变成死配置。
///
/// @param store 设置存储；null 表示没有设置层（只有部署缺省）。
/// @param deployment_default EngineConfig.permission_mode。
/// @returns 生效模式；用户层写了无法识别的值时取 read-only（fail-closed）。
SandboxMode EffectiveSandboxMode(const settings::SettingsStore* store,
                                 const std::string& deployment_default);

/// 设置层里当前写着的用户层模式文本（空串表示用户没设过）。仅供 /权限 命令回话。
std::string UserModeText(const settings::SettingsStore* store);

/// 已注册的预设名（/权限 命令的候选表）。
///
/// 原版预设表默认只有两个（workspace-write / danger-full-access，
/// dsh-permission-presets/src/index.ts:182-191）；本内核的 Flutter 权限 chip
/// 另有一档「只读」（composer_controls.dart:495 的三档），所以这里注册三个名字，
/// 每个名字映射到**同一个** sandbox knob。名字是 wire 值本身，可直接被
/// settings/update 复用。
constexpr const char* kPresetReadOnly = "read-only";
constexpr const char* kPresetWorkspaceWrite = "workspace-write";
constexpr const char* kPresetDangerFullAccess = "danger-full-access";

/// 把 /权限 的入参解析成预设名（认英文 key，也认 Flutter chip 的中文标签）。
/// @returns 规范预设名；不认识返回空串。
std::string ResolvePresetName(std::string_view raw);

/// @returns 所有候选预设名，逗号分隔（/权限 回话的 available 列表）。
std::string PresetNames();

}  // namespace permission
}  // namespace dsh
