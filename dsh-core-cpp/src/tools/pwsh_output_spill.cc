// SPDX-License-Identifier: Apache-2.0
// src/tools/pwsh_output_spill.cc —— 截断 / 落盘的实现。
//
// 纯逻辑（PwshTailBuffer / CollapsePwshOutput 的截断部分）与落盘（文件写入）分开：
// 前者任何平台都能编、能测；后者只在 POSIX 上真正写文件，Windows（MSVC）上
// 落盘不可用 -> 提示写 (unavailable)，但截断后的内存尾部照旧返回。
#include "dsh/tools/pwsh_output_spill.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <string>

#if !defined(_WIN32)
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#endif

namespace dsh {
namespace tools {
namespace {

/// 把 @p text 收敛到 @p cap：超过就丢最旧、留尾部。
void TrimToCap(std::string* text) {
  if (text->size() <= kPwshOutputCap) return;
  text->erase(0, text->size() - kPwshOutputCap);
}

/// 递归建目录（只用 POSIX 的 mkdir；Windows 上落盘不可用，这里返回 false）。
bool EnsureDir(const std::string& dir) {
#if !defined(_WIN32)
  if (dir.empty()) return false;
  for (std::size_t i = 1; i <= dir.size(); ++i) {
    if (i != dir.size() && dir[i] != '/') continue;
    (void)::mkdir(dir.substr(0, i).c_str(), 0700);
  }
  struct stat st {};
  return ::stat(dir.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
#else
  (void)dir;
  return false;
#endif
}

/// 把完整输出写进 @p path（最多 kPwshMaxSpillBytes，超出保留尾部）。
/// @returns 写入成功返回 true；平台不支持 / 目录不可写 / 写失败返回 false。
bool WriteSpillFile(const std::string& path, const std::string& full) {
#if !defined(_WIN32)
  const std::string data = full.size() <= kPwshMaxSpillBytes
    ? full
    : full.substr(full.size() - kPwshMaxSpillBytes);
  // 先写 .tmp 再 rename：读的一方要么看到旧文件、要么看到完整新文件。
  const std::string tmp = path + ".tmp";
  std::FILE* f = std::fopen(tmp.c_str(), "wb");
  if (f == nullptr) return false;
  bool ok = true;
  if (!data.empty()) {
    ok = std::fwrite(data.data(), 1, data.size(), f) == data.size();
  }
  std::fclose(f);
  if (!ok) {
    (void)::unlink(tmp.c_str());
    return false;
  }
  if (std::rename(tmp.c_str(), path.c_str()) != 0) {
    (void)::unlink(tmp.c_str());
    return false;
  }
  return true;
#else
  (void)path;
  (void)full;
  return false;
#endif
}

}  // namespace

// ---------------- PwshTailBuffer ----------------

void PwshTailBuffer::Append(const std::string& chunk) {
  if (chunk.empty()) return;
  // 一块就超过整个窗口：只留它自己的尾部，之前的全部算丢掉。
  if (chunk.size() >= kPwshOutputCap) {
    dropped_ += bytes_.size() + (chunk.size() - kPwshOutputCap);
    bytes_.assign(chunk, chunk.size() - kPwshOutputCap, kPwshOutputCap);
    return;
  }
  bytes_.append(chunk);
  if (bytes_.size() > kPwshOutputCap) {
    const std::size_t excess = bytes_.size() - kPwshOutputCap;
    dropped_ += excess;
    bytes_.erase(0, excess);
  }
}

std::size_t PwshTailBuffer::NoteLength(const std::string& spill_path) {
  return PwshTruncationNote(spill_path).size();
}

std::string PwshTailBuffer::Finish(const std::string& spill_path) const {
  if (dropped_ == 0) return bytes_;
  // 顺序与 shell.cc 的 ApplyTruncationNote 一致：**先缩正文，再在尾部追加提示**。
  // （早先写成「提示 + 正文」，顺序与 shell 相反，属语义 bug。）
  const std::string note = PwshTruncationNote(spill_path);
  const std::size_t keep = kPwshOutputCap > note.size() ? kPwshOutputCap - note.size() : 0;
  std::string keep_text = bytes_;
  if (keep_text.size() > keep) keep_text.resize(keep);
  return keep_text + note;
}

// ---------------- CollapsePwshOutput ----------------

std::string ResolvePwshSpillDir(const std::string& explicit_dir) {
  if (!explicit_dir.empty()) return explicit_dir;
  const char* home = std::getenv("DSH_HOME");
  if (home != nullptr && home[0] != '\0') return std::string(home) + "/pwsh-spill";
  const char* tmp = std::getenv("TMPDIR");
  return std::string(tmp != nullptr && tmp[0] != '\0' ? tmp : "/tmp") + "/pwsh-spill";
}

PwshSpillOutcome CollapsePwshOutput(const std::string& full,
                                    const std::string& spill_dir,
                                    const std::string& spill_stem) {
  PwshSpillOutcome out;
  // 短输出：一个字节都不改，**不建文件**（与 shell 的短输出语义一致）。
  if (full.size() <= kPwshOutputCap) {
    out.text = full;
    return out;
  }
  out.truncated = true;
  // 只保留尾部（不再另存一份 cap 长度的中间副本：下面按最终 keep 直接从 full 取）。
  // 完整输出只在这里落盘（真的截断了才需要）。
  if (!spill_dir.empty() && EnsureDir(spill_dir)) {
    const std::string path = spill_dir + "/" + spill_stem + "-spill.log";
    if (WriteSpillFile(path, full)) out.spill_path = path;
  }
  // 顺序与 shell.cc 的 ApplyTruncationNote 一致：保留的**最新尾部**在前，提示追加在末尾。
  // 注意 keep 用的是「原文最后 keep 字节」，不是「cap 窗口再 resize」——后者会在
  // 提示占位后留下窗口里较旧的那一截，尾字节就错了。
  const std::string note = PwshTruncationNote(out.spill_path);
  const std::size_t keep = kPwshOutputCap > note.size() ? kPwshOutputCap - note.size() : 0;
  out.text = full.substr(full.size() - keep) + note;
  return out;
}

}  // namespace tools
}  // namespace dsh
