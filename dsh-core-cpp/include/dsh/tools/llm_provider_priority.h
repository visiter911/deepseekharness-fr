// SPDX-License-Identifier: Apache-2.0
// include/dsh/tools/llm_provider_priority.h —— 「本次生效的 provider」的优先规则。
//
// 这里放的是**生产代码真正调用的**那份实现。为什么必须放在公共 include 下，
// 而不是像早先那样放在 tests/llm_settings_priority.h 里：
//
//   1.9.44 的 arm64 构建直接编译失败：
//     src/core/engine.cc: error: no member named 'ResolveActiveProvider'
//                            in namespace 'dsh::tools'
//   原因是这个函数当时**只**定义在 tests 头里（inline），engine.cc 调用了它却从没
//   include 那个头。MSVC 的 dsh_tests 不编译 engine.cc（core engine 在 MSVC 下
//   编不出来），所以这个错误在本地全绿的情况下完全没暴露，只在 Android/clang 上炸。
//
// 教训：**生产代码只能 include 生产头**。测试头里放实现、生产代码去调，等于
// 让 CI 里唯一编译该 TU 的编译器当第一个发现者。
//
// 放在 dsh/tools/ 下而不是 dsh/core/ 下：它只依赖 <string>，任何层都能用，
// 而 core/engine.h 会拽进 autoresume/plugins/schedule 等一大堆模块头，
// 测试与其它模块 include 不动它。
#pragma once

#include <string>

namespace dsh {
namespace tools {

/// 本次**生效的 provider id**（用量统计 / request-context / 压缩目标键的归属都用它）。
///
/// 优先级与 base_url / api_key 完全同一条（CurrentLlm 里算出来的是同一个 want）：
///   运行期显式选择 > models.default_provider > 编译期默认 config_.llm_provider。
///
/// 历史背景：调用方过去各自读 config_.llm_provider（编译期默认，默认
/// "deepseek-official"），于是用户选了别家时，用量面板里的提供方仍恒为
/// deepseek-official —— 归属错了，统计自然错。
///
/// @param selected_provider 运行期显式选的 provider（selected_provider_），可空。
/// @param default_provider  models.default_provider，可空。
/// @param compiled_default  config_.llm_provider（最后一档兜底）。
/// @param provider_exists   default_provider 是否真的存在于 models.providers
///                          （字段存在但那个 provider 已被删掉时不算生效，回落下一档）。
/// @returns 生效的 provider id；全空时返回 compiled_default。
inline std::string ResolveActiveProvider(const std::string& selected_provider,
                                         const std::string& default_provider,
                                         const std::string& compiled_default,
                                         bool provider_exists) {
  if (!selected_provider.empty()) return selected_provider;
  if (!default_provider.empty() && provider_exists) return default_provider;
  return compiled_default;
}

}  // namespace tools
}  // namespace dsh
