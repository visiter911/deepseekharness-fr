// SPDX-License-Identifier: Apache-2.0
// tests/llm_settings_priority.h —— CurrentLlm 的 provider 优先规则（抽取成纯函数）。
//
// 背景（1.9.26 自测）：engine.cc 的 CurrentLlm 注释写「models.default_provider 覆盖
// 旧式 llm 配置」，实现却让后写的 llm.user.base_url/model 把 provider 盖回去。
// 规则定成：命中的 provider **优先**，llm.user 只填 provider 没给的部分；
// provider 不存在（或没配 default_provider）时才整段回落到 llm。
//
// 这里把这条规则做成与 Engine 无关的纯函数，engine.cc 的 CurrentLlm 与单测共用同一份
// 判定（避免注释与实现再次分叉）。
#pragma once

#include <string>

namespace dsh {
namespace tools {

/// CurrentLlm 需要判定优先级的字段（从两处设置投影出来）。
struct LlmSettingsInput {
  /// models.default_provider（或运行期显式选的 provider）；空表示没选。
  std::string default_provider;
  /// default_provider 是否真的在 models.providers 里找到（false = 字段存在但已删）。
  bool has_provider = false;
  std::string provider_base_url;
  std::string provider_api_key;
  std::string provider_model;
  /// 旧式 llm.user（ipc/llm 单组配置）。
  std::string legacy_base_url;
  std::string legacy_api_key;
  std::string legacy_model;
};

/// 解析结果 + 来源（诊断用）。
struct LlmSettingsChoice {
  std::string base_url;
  std::string api_key;
  std::string model;
  /// "provider" / "llm" / "none"。
  std::string source;
};

/// provider 优先：命中就只用 provider 的值（provider 没给的才用旧配置兜底）。
inline LlmSettingsChoice ResolveLlmSettings(const LlmSettingsInput& in) {
  LlmSettingsChoice out;
  const bool provider = in.has_provider && !in.default_provider.empty();
  auto pick = [provider](const std::string& from_provider, const std::string& legacy) {
    if (provider && !from_provider.empty()) return from_provider;
    return legacy;
  };
  out.base_url = pick(in.provider_base_url, in.legacy_base_url);
  out.api_key = pick(in.provider_api_key, in.legacy_api_key);
  out.model = pick(in.provider_model, in.legacy_model);
  out.source = provider ? "provider" : (out.base_url.empty() ? "none" : "llm");
  return out;
}

/// 本次**生效的 provider id**（用量/请求上下文/压缩目标键的归属都用它）。
///
/// 优先级与 base_url/api_key 完全同一条：
///   运行期显式选择 > models.default_provider > 编译期默认 config_.llm_provider。
///
/// 为什么单独抽出来：调用方过去各自读 `config_.llm_provider`（编译期默认，
/// 默认 "deepseek-official"），于是用户选了别家时用量面板仍记成 deepseek-official。
/// CurrentLlm 与这里共用同一份判定，避免再次分叉。
///
/// @param selected_provider 运行期显式选的 provider（selected_provider_），可空。
/// @param default_provider  models.default_provider，可空。
/// @param compiled_default  config_.llm_provider（最后一档兜底）。
/// @param provider_exists   default_provider 是否真的存在于 models.providers
///                          （字段存在但已被删掉时不算生效，回落下一档）。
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
