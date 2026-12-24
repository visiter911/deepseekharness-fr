// SPDX-License-Identifier: Apache-2.0
// tests/pwsh_output_spill_tests.cc —— pwsh 输出上限与 shell 对齐的纯逻辑回归。
//
// 背景：pwsh_hosted.cc 早先只有 1 MiB 的 CapTail（无 spill），与 shell.cc 的
// 64,000 B 尾部上限 + 64 MiB 完整输出落盘不一致。已抽成纯逻辑
// （include/dsh/tools/pwsh_output_spill.h），这里把 cap / 提示形状 / 短输出不建文件 /
// spill 上限逐条钉死。落盘相关用例在 Windows（MSVC）上只验证「降级到 (unavailable)」
// 与「短输出不建文件」，真正写文件的用例只在 POSIX 跑。
#include <cstdio>
#include <string>

#include "dsh/tools/pwsh_hosted.h"
#include "dsh/tools/pwsh_output_spill.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

using dsh::tools::CollapsePwshOutput;
using dsh::tools::kPwshMaxSpillBytes;
using dsh::tools::kPwshOutputCap;
using dsh::tools::PwshSpillOutcome;
using dsh::tools::PwshTailBuffer;
using dsh::tools::PwshTruncationNote;
using dsh::tools::ResolvePwshSpillDir;

namespace {
std::string Repeat(const std::string& unit, std::size_t times) {
  std::string out;
  out.reserve(unit.size() * times);
  for (std::size_t i = 0; i < times; ++i) out += unit;
  return out;
}
}  // namespace

RUN_TEST(CapMatchesShellSixtyFourKB) {
  // 与 shell.cc 的 kOutputCap / kMaxSpillBytes 同值（口径对齐的锚点）。
  EXPECT_TRUE(kPwshOutputCap == 64000u);
  EXPECT_TRUE(kPwshMaxSpillBytes == 64u * 1024u * 1024u);
}

RUN_TEST(ShortOutputPassesThroughUntouched) {
  // 短输出：一个字节都不改，且**不产生 spill 文件**（spill_dir 为空也能跑，说明没落盘）。
  const std::string short_text = "hello\n";
  const PwshSpillOutcome out = CollapsePwshOutput(short_text, std::string(), "pwsh-test");
  EXPECT_TRUE(out.text == short_text);
  EXPECT_TRUE(out.spill_path.empty());
  EXPECT_TRUE(!out.truncated);
}

RUN_TEST(ExactlyAtCapIsNotTruncated) {
  // 恰好等于上限：不截断、不补提示（判据是「有没有丢过」而不是「长度是否等于上限」）。
  const std::string exact = Repeat("x", kPwshOutputCap);
  const PwshSpillOutcome out = CollapsePwshOutput(exact, std::string(), "pwsh-test");
  EXPECT_TRUE(out.text.size() == kPwshOutputCap);
  EXPECT_TRUE(!out.truncated);
  EXPECT_TRUE(out.spill_path.empty());
}

RUN_TEST(OverCapKeepsTailAndNotesUnavailableWhenNoDir) {
  // 超过上限：保留尾部 + 提示追加在**末尾**（与 shell 的 ApplyTruncationNote 同序）。
  const std::string full = Repeat("a", kPwshOutputCap) + "TAILER";
  const PwshSpillOutcome out = CollapsePwshOutput(full, std::string(), "pwsh-test");
  const std::string note = PwshTruncationNote(std::string());
  EXPECT_TRUE(out.truncated);
  EXPECT_TRUE(out.spill_path.empty());
  EXPECT_TRUE(out.text.size() <= kPwshOutputCap);
  // 1) 最后 note.size() 个字节就是提示。
  EXPECT_TRUE(out.text.size() >= note.size());
  EXPECT_TRUE(out.text.substr(out.text.size() - note.size()) == note);
  // 2) 提示之前是原始尾部的最后 keep 字节；keep = cap - note.size()。
  const std::size_t keep = kPwshOutputCap - note.size();
  EXPECT_TRUE(out.text.substr(0, keep) ==
              full.substr(full.size() - keep));
}

RUN_TEST(TruncationNoteShapeMatchesShell) {
  EXPECT_TRUE(PwshTruncationNote("/tmp/x.log") ==
              "\n[output truncated; full output: /tmp/x.log]");
  EXPECT_TRUE(PwshTruncationNote(std::string()) ==
              "\n[output truncated; full output: (unavailable)]");
}

RUN_TEST(TailBufferKeepsLastBytesAndCountsDropped) {
  PwshTailBuffer buf;
  buf.Append(Repeat("b", kPwshOutputCap + 100));
  EXPECT_TRUE(buf.truncated());
  EXPECT_TRUE(buf.dropped() == 100u);
  EXPECT_TRUE(buf.bytes().size() == kPwshOutputCap);
  const std::string text = buf.Finish(std::string());
  const std::string note = PwshTruncationNote(std::string());
  EXPECT_TRUE(text.size() <= kPwshOutputCap);
  // 提示在末尾，且之前是保留正文的最后 keep 字节（与 shell 同序）。
  EXPECT_TRUE(text.size() >= note.size());
  EXPECT_TRUE(text.substr(text.size() - note.size()) == note);
}

RUN_TEST(TailBufferSingleHugeChunkKeepsItsOwnTail) {
  PwshTailBuffer buf;
  buf.Append(Repeat("c", kPwshOutputCap) + "XYZ");
  EXPECT_TRUE(buf.bytes().size() == kPwshOutputCap);
  EXPECT_TRUE(buf.bytes().substr(buf.bytes().size() - 3) == "XYZ");
  EXPECT_TRUE(buf.dropped() == 3u);
}

RUN_TEST(SpillDirFollowsShellPrecedence) {
  // 显式优先；否则 <DSH_HOME>/pwsh-spill；再否则 $TMPDIR/pwsh-spill。
  const std::string explicit_dir = ResolvePwshSpillDir("/custom/spill");
  EXPECT_TRUE(explicit_dir == "/custom/spill");
  const std::string fallback = ResolvePwshSpillDir(std::string());
  EXPECT_TRUE(!fallback.empty());
  // 默认路径一定以 /pwsh-spill 结尾（与 shell 的 <dir>/shell-spill 同形）。
  EXPECT_TRUE(fallback.size() >= 11 &&
              fallback.substr(fallback.size() - 11) == "/pwsh-spill");
}

#if !defined(_WIN32)
RUN_TEST(SmallOverflowWritesSpillFileWithFullOutput) {
  // 真正落盘：完整输出写进文件（超出内存上限的部分没有被丢）。
  const std::string dir = "/tmp/pwsh-spill-test";
  const std::string full = Repeat("d", kPwshOutputCap + 5000);
  const PwshSpillOutcome out = CollapsePwshOutput(full, dir, "pwsh-test-small");
  EXPECT_TRUE(out.truncated);
  EXPECT_TRUE(!out.spill_path.empty());
  EXPECT_TRUE(out.text.find(out.spill_path) != std::string::npos);
  std::FILE* f = std::fopen(out.spill_path.c_str(), "rb");
  EXPECT_TRUE(f != nullptr);
  if (f != nullptr) {
    std::string got;
    char buf[4096];
    std::size_t n = 0;
    while ((n = std::fread(buf, 1, sizeof(buf), f)) > 0) got.append(buf, n);
    std::fclose(f);
    EXPECT_TRUE(got == full);
  }
}

RUN_TEST(HugeOutputSpillKeepsTailOnly) {
  // 超过 64 MiB：spill 文件里只保留尾部 64 MiB（与 shell 的滚动窗口同语义）。
  const std::string dir = "/tmp/pwsh-spill-test";
  const std::string full = Repeat("e", kPwshMaxSpillBytes + 4096) + "ENDMARK";
  const PwshSpillOutcome out = CollapsePwshOutput(full, dir, "pwsh-test-huge");
  EXPECT_TRUE(!out.spill_path.empty());
  std::FILE* f = std::fopen(out.spill_path.c_str(), "rb");
  EXPECT_TRUE(f != nullptr);
  if (f != nullptr) {
    std::string got;
    char buf[65536];
    std::size_t n = 0;
    while ((n = std::fread(buf, 1, sizeof(buf), f)) > 0) got.append(buf, n);
    std::fclose(f);
    EXPECT_TRUE(got.size() == kPwshMaxSpillBytes);
    EXPECT_TRUE(got.substr(got.size() - 7) == "ENDMARK");
  }
}
#endif

// 链接完备性（复核 1.9.40 r1）：`PwshHosted::SpillDir()` 在头文件里是公共静态成员，
// 但早先只有 Android（DSH_PWSH_HOSTED_ENABLED==1）分支给了定义，桌面空壳分支没有 ——
// MSVC 上不调用就一直过，属于「测试覆盖不到缺符号」的盲区。
// 这里**真的调用**它：链接 dsh_tools 时若该符号缺失，本测试会直接链接失败。
RUN_TEST(PwshHostedSpillDirIsDefinedOnEveryPlatform) {
  const std::string dir = dsh::tools::PwshHosted::SpillDir();
  // 桌面与 Android 都走同一套优先级，默认一定非空且以 /pwsh-spill 结尾。
  EXPECT_TRUE(!dir.empty());
  EXPECT_TRUE(dir.size() >= 11 &&
              dir.substr(dir.size() - 11) == "/pwsh-spill");
  // 与 ResolvePwshSpillDir 的默认链一致（同一个纯函数）。
  EXPECT_TRUE(dir == ResolvePwshSpillDir(std::string()));
}

// 对拍：pwsh 的截断结果必须与 shell 的 ApplyTruncationNote **同一规则**。
//
// shell 侧（src/tools/shell.cc:678-688）现在是：
//   keep = kOutputCap - note_len;  text->erase(0, size - keep);  text += note
// 即「保留最新 keep 字节 + 提示在末尾」。这里用同一组输入模拟该规则，
// 断言两边的**尾部字节**逐字一致（忽略各自不同的 spill 路径前缀）。
RUN_TEST(TruncatedTailBytesMatchShellRule) {
  const std::string full = Repeat("0123456789", 9000) + "ZYGENDMARK";  // 90,013 字节 > cap
  const PwshSpillOutcome out = CollapsePwshOutput(full, std::string(), "pwsh-test");
  const std::string pwn_note = PwshTruncationNote(std::string());
  // 用 shell 的规则算出期望（同一 cap 常量与同一提示长度）。
  const std::size_t keep = kPwshOutputCap - pwn_note.size();
  const std::string shell_rule_text = full.substr(full.size() - keep) + "[shell-note]";
  // 1) 尾部字节一致：把各自的提示去掉后逐字相同。
  EXPECT_TRUE(out.text.size() >= pwn_note.size());
  const std::string pwsh_tail = out.text.substr(0, out.text.size() - pwn_note.size());
  EXPECT_TRUE(pwsh_tail == shell_rule_text.substr(0, shell_rule_text.size() - 12));
  // 2) 尾部确实带着最新标记。
  EXPECT_TRUE(pwsh_tail.substr(pwsh_tail.size() - 10) == "ZYGENDMARK");
  // 3) 总长约束一致。
  EXPECT_TRUE(out.text.size() <= kPwshOutputCap);
}
