// SPDX-License-Identifier: Apache-2.0
// tests/compaction_pause_gate_040_tests.cc —— 0.4 摘要失败暂停策略的**真实实现**测试。
//
// 被测：dsh::CompactionPauseGate（engine 的 note_failure / note_success / is_paused 三个钩子
// 直接委托它，见 engine.cc 的 BuildCompactionDeps）。原版依据：
//   @deepseek-ai/dsh-compaction-basic/src/index.ts 的 maxPressureFailures：
//   * 连续失败达阈值 -> 暂停压力摘要；
//   * 一次「放不下」（SummaryTooLargeError）-> **立即**暂停；
//   * 成功 -> 清零恢复；
//   * 模型路由变化 -> 清零恢复。
#include <cstdint>
#include <sstream>
#include <string>

#include "dsh/session/compaction.h"

namespace dsh_test {
template <typename T>
inline std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
inline std::string Str(bool v) { return v ? "true" : "false"; }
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

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,          \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                         \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

RUN_TEST(PauseGate_PausesAfterConsecutiveFailures) {
  // 默认 maxPressureFailures=3：连败 3 次才暂停，前两次不暂停。
  dsh::CompactionPauseGate gate(3);
  EXPECT_TRUE(!gate.IsPaused("m1"));
  gate.NoteFailure("m1");
  EXPECT_TRUE(!gate.IsPaused("m1"));
  gate.NoteFailure("m1");
  EXPECT_TRUE(!gate.IsPaused("m1"));
  gate.NoteFailure("m1");
  EXPECT_TRUE(gate.IsPaused("m1"));
  EXPECT_EQ(gate.failure_count(), static_cast<std::int64_t>(3));
}

RUN_TEST(PauseGate_SingleBudgetFailurePausesImmediately) {
  // 「一次放不下」立即暂停，不等阈值（原版 SummaryTooLargeError 分支）。
  dsh::CompactionPauseGate gate(3);
  gate.NoteBudgetFailure("m1");
  EXPECT_TRUE(gate.IsPaused("m1"));
  EXPECT_EQ(gate.failure_count(), static_cast<std::int64_t>(1));
}

RUN_TEST(PauseGate_SuccessClearsAndResumes) {
  dsh::CompactionPauseGate gate(2);
  gate.NoteFailure("m1");
  gate.NoteFailure("m1");
  EXPECT_TRUE(gate.IsPaused("m1"));
  gate.NoteSuccess();
  EXPECT_TRUE(!gate.IsPaused("m1"));
  EXPECT_EQ(gate.failure_count(), static_cast<std::int64_t>(0));
}

RUN_TEST(PauseGate_RouteChangeResumes) {
  // 换模型路由（原版 noteSuccess 等价）：清零并恢复。
  dsh::CompactionPauseGate gate(2);
  gate.NoteFailure("m1");
  gate.NoteFailure("m1");
  EXPECT_TRUE(gate.IsPaused("m1"));
  EXPECT_TRUE(!gate.IsPaused("m2"));
  EXPECT_EQ(gate.failure_count(), static_cast<std::int64_t>(0));
  // 换回原路由：已清零，需要重新累计。
  gate.NoteFailure("m1");
  EXPECT_TRUE(!gate.IsPaused("m1"));
}

RUN_TEST(PauseGate_DisabledWhenMaxNotPositive) {
  // max_failures<=0 = 不启用：永不暂停（不改变压力摘要的默认可用性）。
  dsh::CompactionPauseGate gate(0);
  gate.NoteFailure("m1");
  gate.NoteFailure("m1");
  EXPECT_TRUE(!gate.IsPaused("m1"));
  gate.NoteBudgetFailure("m1");
  EXPECT_TRUE(!gate.IsPaused("m1"));
}
