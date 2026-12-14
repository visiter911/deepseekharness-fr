// SPDX-License-Identifier: Apache-2.0
// src/core/permission.cc —— 权限判定（沙箱模式）实现。设计说明与全部原版出处
// 见同目录的 include/dsh/core/permission.h 顶部注释；这里只写实现。
#include "dsh/core/permission.h"

#include <algorithm>
#include <cctype>
#include <filesystem>
#include <system_error>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/settings/store.h"

namespace dsh {
namespace permission {
namespace {

namespace fs = std::filesystem;

/// 拒绝正文的第一行：原版模型可见的否认标记，逐字节照抄
/// （dsh-sandbox/src/escalation.ts:108-110）。
///
/// 为什么必须逐字一致：原版两种强制族（bash / fs）共用这一句，模型就是靠它
/// 认出「这是策略拒绝，不是命令失败」再决定下一步（dsh-tool-bash/README.zh.md:70）。
std::string DenialMarker(SandboxMode mode) {
  return std::string("[sandbox: file access denied under ") + SandboxModeName(mode) + " mode]";
}

/// 工具名归一化：小写 + 去掉 `_` 与 `-`，让 read_file / read-file / read 同判。
///
/// 原版每个工具的 execute 自己 stamp 策略，不存在名字表；本内核按名字分发，
/// 而模型会按历史记忆发 read_file 这类别名（dispatcher 里同时认 read/read_file），
/// 所以判定必须同样宽容，否则改个下划线就能绕过权限。
std::string NormalizeName(const std::string& name) {
  std::string out;
  out.reserve(name.size());
  for (const char c : name) {
    if (c == '_' || c == '-') continue;
    out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
  }
  return out;
}

/// 路径是否落在 root 之内（含 root 本身）。
///
/// 语义对齐原版文件围栏：workspace-write 只允许写 workspaceRoot 及显式额外目录
/// （dsh-sandbox/src/roots.ts:87-91 的 workspaceWritableRoots）。本内核没有额外的
/// 目录授权通道，所以只有 root 一个可写根。
///
/// 三个刻意的选择：
///   * 相对路径按 root 解析 —— 与 FsTools 的路径语义一致（fs_tools.h:31），
///     否则判定用一套基准、真正写用另一套基准，等于没判；
///   * 用 weakly_canonical 而不是字符串前缀比较：`ws/../etc/passwd` 与
///     `ws/link-to-outside` 都必须被识破；
///   * 解析失败一律当作「不在里面」（fail-closed），而不是放行。
bool PathWithinRoot(const std::string& path, const std::string& root) {
  if (root.empty()) return true;  // 没有工作区边界：交给工具自身校验
  std::error_code ec;
  const fs::path root_path = fs::weakly_canonical(fs::path(root), ec);
  if (ec) return false;
  fs::path target(path);
  if (target.is_relative()) target = root_path / target;
  const fs::path canonical = fs::weakly_canonical(target, ec);
  if (ec) return false;
  auto pit = canonical.begin();
  for (auto rit = root_path.begin(); rit != root_path.end(); ++rit, ++pit) {
    if (pit == canonical.end()) return false;
    if (*pit != *rit) return false;
  }
  return true;
}

/// 拼接拒绝正文：marker 在第一行（模型靠它识别），后面是本内核的说明。
/// marker 之后的内容不替换 marker、也不翻译 marker —— 词汇表归原版。
std::string Deny(SandboxMode mode, const std::vector<std::string>& lines) {
  std::string message = DenialMarker(mode);
  for (const std::string& line : lines) {
    message += "\n";
    message += line;
  }
  return message;
}

}  // namespace

const char* SandboxModeName(SandboxMode mode) noexcept {
  switch (mode) {
    case SandboxMode::kReadOnly:
      return "read-only";
    case SandboxMode::kWorkspaceWrite:
      return "workspace-write";
    case SandboxMode::kDangerFullAccess:
    default:
      return "danger-full-access";
  }
}

SandboxMode ParseSandboxMode(std::string_view text, SandboxMode fallback) noexcept {
  if (text == "read-only") return SandboxMode::kReadOnly;
  if (text == "workspace-write") return SandboxMode::kWorkspaceWrite;
  if (text == "danger-full-access") return SandboxMode::kDangerFullAccess;
  return fallback;
}

bool IsWriteTool(const std::string& name) {
  const std::string n = NormalizeName(name);
  // 写类：会改文件系统（或会以子进程身份改，见头文件里关于 shell 的说明）。
  // 与 engine.cc dispatcher 的分支逐条对应：
  //   write  -> engine.cc 的 write/write_file 分支
  //   edit   -> 原版 dsh-tool-fs/src/edit.ts:85-97（本内核由 task-51 落地）
  //   shell / pwsh / shellbackground -> engine.cc 的三个命令分支
  //   generateimage -> engine.cc 的 generate_image 分支（真的落盘写图片）
  // 这张表里一律写**归一化后**的拼写（小写、无 _ 与 -）。所以：
  //   write / write_file / write-file -> writefile
  //   shell_background                -> shellbackground
  //   generate_image                  -> generateimage
  static const char* kWriteTools[] = {
      "write", "writefile", "edit", "shell", "pwsh", "shellbackground", "generateimage",
  };
  for (const char* tool : kWriteTools) {
    if (n == tool) return true;
  }
  return false;
}

Decision Evaluate(SandboxMode mode, const std::string& tool_name,
                  const std::string& path, const std::string& workspace_root) {
  Decision decision;
  const std::string n = NormalizeName(tool_name);
  const bool write_tool = IsWriteTool(tool_name);

  // danger-full-access：不限制（原版 renderPolicyContext 的原文就是
  // 「The DSH file sandbox does not restrict file modifications」，index.ts:72-73）。
  if (mode == SandboxMode::kDangerFullAccess) return decision;

  // read-only：任何写类调用在**派发前**就拒绝。
  //
  // 为什么 shell/pwsh/shell_background 也整条拒绝，而不是「放行但事后检查」：
  // 原版 read-only 由系统调用层强制（Seatbelt/Landlock），命令照跑、只有写操作
  // 失败；本内核没有那层强制，放行 shell 等于「只读模式零保护」——正是审计
  // A6 P6 判 P0 的那条。拒绝的时机取原版 never 策略的做法（dispatch 之前，
  // dsh-user-approval/src/index.ts:296-301）。这条与原版的差异已在头文件列明。
  if (mode == SandboxMode::kReadOnly) {
    if (!write_tool) return decision;
    if (n == "shell" || n == "pwsh" || n == "shellbackground") {
      decision.allowed = false;
      decision.message = Deny(mode, {
          "当前会话是 read-only 模式：命令会在派发前被拒绝，一条都不会执行。",
          "本内核没有操作系统级沙箱，放行命令就无法保证只读；需要执行命令请把权限切到 workspace-write。",
      });
      return decision;
    }
    decision.allowed = false;
    decision.message = Deny(mode, {
        "当前会话是 read-only 模式：该调用会修改文件，已在派发前拒绝，磁盘未发生任何改动。",
        "需要写入请把权限切到 workspace-write（同一句话里写明目标在工作区内）。",
    });
    return decision;
  }

  // workspace-write：写类放行，但带显式路径的文件写入必须落在会话工作区内。
  // 原版边界 = 会话 cwd（dsh-sandbox-policy/src/index.ts:222-230）。
  if (mode == SandboxMode::kWorkspaceWrite) {
    if (!write_tool) return decision;
    if (n == "write" || n == "edit") {
      if (!path.empty() && !PathWithinRoot(path, workspace_root)) {
        decision.allowed = false;
        decision.message = Deny(mode, {
            "目标路径不在会话工作区内：" + path,
            "workspace-write 只允许写工作区根（" + workspace_root + "）下的文件。",
        });
        return decision;
      }
    }
    // shell / pwsh / shell_background / generate_image：放行。
    // 残余风险（如实记录，不假装已解决）：命令内部写了什么本内核无法判定；
    // 原版在同一模式下由系统调用层拦住工作区外的写入。见头文件「已知差距」。
    return decision;
  }

  // 枚举之外的值不可能出现（SandboxMode 是封闭 union），保守拒绝。
  decision.allowed = false;
  decision.message = Deny(mode, {"权限模式无法识别，已按 fail-closed 拒绝。"});
  return decision;
}

SandboxMode EffectiveSandboxMode(const settings::SettingsStore* store,
                                 const std::string& deployment_default) {
  const SandboxMode fallback =
      ParseSandboxMode(deployment_default, SandboxMode::kReadOnly);
  if (store == nullptr) return fallback;
  const settings::NamespaceView* view = store->Find("permission");
  if (view == nullptr || !view->has_user) return fallback;
  const Json* node = view->user.find("mode");
  if (node == nullptr || !node->is_string()) return fallback;
  // 用户层写了无法识别的值：read-only（fail-closed），不回落到放宽的方向。
  return ParseSandboxMode(node->as_string(), SandboxMode::kReadOnly);
}

std::string UserModeText(const settings::SettingsStore* store) {
  if (store == nullptr) return std::string();
  const settings::NamespaceView* view = store->Find("permission");
  if (view == nullptr || !view->has_user) return std::string();
  const Json* node = view->user.find("mode");
  if (node == nullptr || !node->is_string()) return std::string();
  return node->as_string();
}

std::string ResolvePresetName(std::string_view raw) {
  // 先 trim（命令行的 rest 可能带尾随空格）。
  std::size_t begin = 0;
  std::size_t end = raw.size();
  while (begin < end && std::isspace(static_cast<unsigned char>(raw[begin]))) ++begin;
  while (end > begin && std::isspace(static_cast<unsigned char>(raw[end - 1]))) --end;
  const std::string name(raw.substr(begin, end - begin));
  if (name.empty()) return std::string();
  if (name == kPresetReadOnly || name == "只读") return kPresetReadOnly;
  if (name == kPresetWorkspaceWrite || name == "只读 + 编辑" || name == "只读+编辑" ||
      name == "只读 +编辑" || name == "只读+ 编辑") {
    return kPresetWorkspaceWrite;
  }
  if (name == kPresetDangerFullAccess || name == "完全访问") return kPresetDangerFullAccess;
  return std::string();
}

std::string PresetNames() {
  return std::string(kPresetReadOnly) + ", " + kPresetWorkspaceWrite + ", " +
         kPresetDangerFullAccess;
}

}  // namespace permission
}  // namespace dsh
