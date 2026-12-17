// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/pwsh_result_text.h —— pwsh 工具结果 → 模型可见文本。
//
// 为什么单独成头/源：工具结果文本里有几处「格式即契约」的拼装（stderr 分段、
// 退出码标记、超时/信号标记），既要在 engine.cc 里用，又要有不依赖 Engine
// （也不依赖 pwsh 常驻宿主）的纯函数单测。抽成不链接任何东西的 inline 函数，
// tests/ 直接 include 就能测。
//
// 形状逐条对齐原版 0.3.0-rc.3 的 renderResult（dsh-tool-pwsh/src/render.ts）：
//   * 正文先给 stdout，非空才给；
//   * stderr 非空时**分段**：'[stderr]\n' + stderr，与 stdout 之间保证一个换行；
//   * 只有「非零退出 / 超时 / 信号」才在末尾给一行状态标记；成功且无对方输出时
//     什么都没发生就不给标记（避免模型把 0 当成失败）。
//   * 标记逐字取 dsh-shell/src/render.ts:59-65 的字面：`[exit code: N]`、
//     `[killed by signal: X]`；超时用本内核既有的 `[pwsh: timed out after N ms;
//     resident host killed]`（与之同形，独占一行）。
#pragma once

#include <string>

namespace dsh {
namespace tools {

/// cwd 三级回落（1.9.26 自测：参数与 settings.pwsh.script_dir 都空时请求不带 cwd，
/// 托管宿主的 runspace 停在初始位置，实测落到 "/"，相对路径全错）。
///   1) 参数给的 cwd；
///   2) settings.pwsh.script_dir（用户配置的固定目录，行为保持不变）；
///   3) 会话目录（session->cwd）。
/// 三者都空时返回空串（宿主侧「不切」），**不回退成 "/"**：不工作目录比一个假的根目录
/// 更诚实地暴露「没配 cwd」。
/// @returns 要传给宿主 Run() 的 cwd（可能为空）。
inline std::string ResolvePwshCwd(const std::string& arg_cwd,
                                 const std::string& script_dir,
                                 const std::string& session_cwd) {
  if (!arg_cwd.empty()) return arg_cwd;
  if (!script_dir.empty()) return script_dir;
  return session_cwd;
}

/// 结果里的状态标记（与 shell 工具同一契约：独占最后一行，客户端解析成退出码胶囊）。
struct PwshStatusMarker {
  bool present = false;       ///< 是否要给标记
  std::string line;           ///< 标记正文（不含换行）
};

/// 退出码 → 状态标记行。
///
/// @param exit_code  托管宿主给的退出码（0 成功 / 1 脚本有错误 / 2 宿主失败；-1 没跑起来）
/// @param timed_out  是否超时被杀
/// @param signal     被信号终止时的名字（如 SIGABRT）；空表示正常退出
/// @returns 要追加的标记；成功且未超时、未被信号杀时 present=false。
inline PwshStatusMarker PwshStatusMarkerFor(int exit_code, bool timed_out,
                                           const std::string& signal) {
  PwshStatusMarker out;
  if (!signal.empty()) {
    out.present = true;
    out.line = "[killed by signal: " + signal + "]";
    return out;
  }
  // 超时：宿主已被 SIGKILL，退出码不可信，只报超时本身。
  // （超时文案由调用方拼进 stderr，见 engine 侧；这里只给一个可解析的兜底标记。）
  if (timed_out) {
    out.present = true;
    out.line = "[exit code: -1]";
    return out;
  }
  if (exit_code != 0) {
    out.present = true;
    out.line = "[exit code: " + std::to_string(exit_code) + "]";
    return out;
  }
  return out;
}

/// 把一次 pwsh 执行拼成模型可见文本（渲染层与契约的唯一出口）。
///
/// 规则（逐条对应原版 renderResult）：
///   1. stdout 原样在前（空则不占行）；
///   2. stderr 非空时先补一个换行，再写 '[stderr]\n'，再写 stderr（自己已有的换行保留）；
///   3. 状态标记独占最后一行（先保证前一段以换行结尾再追加）。
///
/// @param stdout_text 标准输出
/// @param stderr_text 标准错误（含宿主侧附加的说明，例如超时行）
/// @param exit_code   退出码
/// @param timed_out   是否超时
/// @param signal      信号名（正常退出为空）
/// @returns 模型看到的 text。
inline std::string PwshResultText(const std::string& stdout_text,
                                  const std::string& stderr_text, int exit_code,
                                  bool timed_out, const std::string& signal) {
  std::string text;
  auto ensure_newline = [&text]() {
    if (!text.empty() && text.back() != '\n') text.push_back('\n');
  };
  if (!stdout_text.empty()) {
    text = stdout_text;
  }
  if (!stderr_text.empty()) {
    ensure_newline();
    text += "[stderr]\n";
    text += stderr_text;
  }
  const PwshStatusMarker marker = PwshStatusMarkerFor(exit_code, timed_out, signal);
  if (marker.present) {
    ensure_newline();
    text += marker.line;
  } else {
    // 成功且没有输出：给一句人话，避免模型看到空串。
    if (text.empty()) text = "[pwsh: 命令已完成，无输出]";
  }
  return text;
}

}  // namespace tools
}  // namespace dsh
