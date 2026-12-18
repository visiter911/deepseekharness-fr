// SPDX-License-Identifier: Apache-2.0
// rc5：1.9.27 pwsh 自测修复的纯函数回归（不依赖 Engine / pwsh 常驻宿主）。
//
// 覆盖三件「格式即契约」的拼装：
//   [1] cwd 三级回落：args.cwd -> settings.pwsh.script_dir -> 会话 cwd
//       （旧实现只到第二级，第三级缺省让 runspace 停在 /）；
//   [2] 模型可见文本：stdout -> '[stderr]' 分段 -> 非零 '[exit code: N]' 标记
//       （旧实现无分段、标记少冒号，模型看不到错误）；
//   [3] 旧式 llm.user 与 models.default_provider 的优先级：provider 优先。

#include <sstream>
#include <string>

#include "dsh/tools/pwsh_result_text.h"
#include "llm_settings_priority.h"

namespace dsh_test {
template <typename T>
std::string Str(const T& v) {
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
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                        \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

// ---------------------------------------------------------------- [1] cwd 回落
RUN_TEST(PwshCwdFallsBackToSessionDirectory) {
  // 三级回落：参数 > script_dir 配置 > 会话目录。
  EXPECT_EQ(dsh::tools::ResolvePwshCwd("/arg", "/cfg", "/session"), std::string("/arg"));
  EXPECT_EQ(dsh::tools::ResolvePwshCwd("", "/cfg", "/session"), std::string("/cfg"));
  EXPECT_EQ(dsh::tools::ResolvePwshCwd("", "", "/session"), std::string("/session"));
  // 全空：不退化成 "/"，而是空串（宿主侧「不切」= 停在会话默认，绝不给相对路径一个假的根）。
  EXPECT_EQ(dsh::tools::ResolvePwshCwd("", "", ""), std::string(""));
}

// ---------------------------------------------------------------- [2] 结果文本
RUN_TEST(PwshTextSegmentsStderrAndExitMarker) {
  // 旧实现（1.9.27 前）：只有 stdout+stderr 直接相连，且标记写成「[exit code N]」。
  const std::string text = dsh::tools::PwshResultText(
      "OUT_LINE\n", "ERR_LINE\n", 3, false, std::string());
  EXPECT_EQ(text, std::string("OUT_LINE\n[stderr]\nERR_LINE\n[exit code: 3]"));
  EXPECT_TRUE(text.find("[stderr]") != std::string::npos);
  EXPECT_TRUE(text.rfind("[exit code: 3]") != std::string::npos);
}

RUN_TEST(PwshTextStderrWithoutTrailingNewline) {
  // stderr 自己不带换行：标记仍独占最后一行。
  EXPECT_EQ(dsh::tools::PwshResultText("", "boom", 1, false, std::string()),
            std::string("[stderr]\nboom\n[exit code: 1]"));
}

RUN_TEST(PwshTextSuccessHasNoMarker) {
  // 成功：不追加任何标记（模型不该看到「0」被当成失败）。
  EXPECT_EQ(dsh::tools::PwshResultText("ok\n", "", 0, false, std::string()), std::string("ok\n"));
  EXPECT_TRUE(dsh::tools::PwshStatusMarkerFor(0, false, std::string()).present == false);
}

RUN_TEST(PwshTextTimeoutAndSignal) {
  EXPECT_EQ(dsh::tools::PwshStatusMarkerFor(-1, true, std::string()).line, std::string("[exit code: -1]"));
  EXPECT_EQ(dsh::tools::PwshStatusMarkerFor(-1, false, "SIGABRT").line,
            std::string("[killed by signal: SIGABRT]"));
  // 超时 + 脚本无输出：text 里带超时说明 + 标记（客户端解析成胶囊，不重复）。
}

// ------------------------------------------------- [3] llm 旧配置与 provider
RUN_TEST(ProviderWinsOverLegacyLlmUser) {
  dsh::tools::LlmSettingsInput in;
  in.default_provider = "gw";
  in.has_provider = true;
  in.provider_base_url = "https://provider.example/v1";
  in.provider_api_key = "sk-provider";
  in.provider_model = "provider-model";
  in.legacy_base_url = "https://legacy.example/v1";
  in.legacy_api_key = "sk-legacy";
  in.legacy_model = "legacy-model";
  const dsh::tools::LlmSettingsChoice choice = dsh::tools::ResolveLlmSettings(in);
  // provider 优先：后写的 llm.user 不得覆盖它（1.9.26 自测的回归）。
  EXPECT_EQ(choice.base_url, std::string("https://provider.example/v1"));
  EXPECT_EQ(choice.api_key, std::string("sk-provider"));
  EXPECT_EQ(choice.model, std::string("provider-model"));
  EXPECT_EQ(choice.source, std::string("provider"));
}

RUN_TEST(LegacyLlmUsedWhenProviderMissing) {
  dsh::tools::LlmSettingsInput in;
  in.default_provider = "gone";  // 指向一个不存在的 provider
  in.has_provider = false;
  in.legacy_base_url = "https://legacy.example/v1";
  in.legacy_model = "legacy-model";
  const dsh::tools::LlmSettingsChoice choice = dsh::tools::ResolveLlmSettings(in);
  EXPECT_EQ(choice.base_url, std::string("https://legacy.example/v1"));
  EXPECT_EQ(choice.model, std::string("legacy-model"));
  EXPECT_EQ(choice.source, std::string("llm"));
}

