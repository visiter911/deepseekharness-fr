// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/pwsh_output_spill.h —— pwsh 输出的截断 / 落盘（spill）纯逻辑。
//
// 与 shell 工具（src/tools/shell.cc）对齐的口径：
//   * 内存里每根流最多保留 kOutputCap = 64,000 B，**丢最旧、留尾部**；
//   * 真的发生过丢弃才补提示，**短输出一个字节都不改**；
//   * 提示形状与 shell 相同：`\n[output truncated; full output: <path>]`
//     （落盘不可用时写 `(unavailable)`），提示本身也算进 kOutputCap；
//   * 完整输出落盘（spill）单流上限 kMaxSpillBytes = 64 MiB，超过同样保留尾部；
//   * **按需建文件**：短输出不产生任何文件。
//
// 为什么单独成头：这一段是可纯逻辑测的（不依赖 pwsh 常驻宿主、也不依赖 POSIX
// 系统调用），MSVC 上就能跑；产品路径只在 pwsh_hosted.cc 的 POSIX 分支落地写文件。
#pragma once

#include <cstddef>
#include <string>

namespace dsh {
namespace tools {

/// 内存里每根流保留的字节数上限（与 shell 的 kOutputCap 同值）。
inline constexpr std::size_t kPwshOutputCap = 64000u;
/// 单流完整输出落盘的字节上限（与 shell 的 kMaxSpillBytes 同值）。
inline constexpr std::size_t kPwshMaxSpillBytes = 64u * 1024u * 1024u;

/// 截断提示（与 shell 的 BuildTruncationNote 逐字同形）。
/// @param spill_path 完整输出文件路径；空串表示落盘不可用。
inline std::string PwshTruncationNote(const std::string& spill_path) {
  return "\n[output truncated; full output: " +
         (spill_path.empty() ? std::string("(unavailable)") : spill_path) + "]";
}

/// 单根流的「保留尾部」内存缓冲。
///
/// 语义与 shell 的 PipeSink::Append + Finish 完全一致：超过 cap 就丢最旧；
/// 收口时只有真的丢过字节才补提示，并把提示长度从正文里让出来，
/// 保证返回文本长度 ≤ cap。
class PwshTailBuffer final {
 public:
  /// 追加一段输出：超过上限就丢最旧，只留尾部。
  void Append(const std::string& chunk);
  /// 收口成本文（可能含截断提示）。
  /// @param spill_path 完整输出路径；空串 = 落盘不可用（提示写 (unavailable)）。
  std::string Finish(const std::string& spill_path) const;

  const std::string& bytes() const { return bytes_; }
  std::size_t dropped() const { return dropped_; }
  bool truncated() const { return dropped_ > 0; }

  /// 提示的固定部分长度（测试用来验证 cap 约束）。
  static std::size_t NoteLength(const std::string& spill_path);

 private:
  std::string bytes_;
  std::size_t dropped_ = 0;
};

/// 一遍收口所需的信息：由调用方在**真正发生过截断**时才落盘文件。
struct PwshSpillOutcome {
  /// 收口后的正文（含提示，长度 ≤ kPwshOutputCap）。
  std::string text;
  /// 完整输出文件路径；空 = 没有落盘（短输出 / 落盘失败）。
  std::string spill_path;
  /// 是否发生了内存侧截断。
  bool truncated = false;
};

/// 把整段输出（比如托管宿主一次性给的完整 stdout）收口成「尾部 + 提示」。
///
/// 这是 pwsh 的主路径：宿主给的是完整字符串，不是逐块管道。
/// 语义：超过 cap 保留尾部；**真的丢过**才落盘完整输出并补提示；
/// 短输出原样返回、不建文件。
/// @param full 完整输出（UTF-8）。
/// @param spill_dir 完整输出落盘目录；空串表示不落盘（提示写 (unavailable)）。
///        **目录只在需要时创建**。
/// @param spill_stem 文件名前缀（如 "pwsh-<pid>-stdout"）。
PwshSpillOutcome CollapsePwshOutput(const std::string& full,
                                    const std::string& spill_dir,
                                    const std::string& spill_stem);

/// spawn 子进程前的常量：按 shell 的口径给 pwsh 用。
///   优先级：显式 spill_dir > <DSH_HOME>/pwsh-spill > $TMPDIR/pwsh-spill。
/// @param explicit_dir 显式指定（空 = 走默认）。
/// @returns 落盘目录；都可能为空时返回空串（不落盘）。
std::string ResolvePwshSpillDir(const std::string& explicit_dir);

}  // namespace tools
}  // namespace dsh
