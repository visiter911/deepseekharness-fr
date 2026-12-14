/// 模型供应商的协议规则：标识、显示名、每种协议的额外约束。
///
/// 对齐原版（桌面 DSH 源码）：
/// - 标识集合与显示名：`dsh-client-ui-settings-models/src/client/protocol-label.ts:10-15`
///   （`openai-completions` / `openai-responses` / `anthropic-messages` /
///   `google-generative-ai`）。
/// - 协议对「必须填密钥」与「推理等级只认哪几档」的约束：
///   同目录 `protocol-rules.ts:20-22`（Gemini 必须密钥）、`protocol-rules.ts:10-11,41-44`
///   （Gemini 只接受 minimal/low/medium/high，且值等于档位名）。
/// - 端点的示例地址：同目录 `CustomProviderCard.tsx:62-65`
///   （`BASE_URL_PLACEHOLDERS`，Anthropic 不带 /v1、Gemini 带 /v1beta）。
///
/// 本内核能真正发出去的协议只有三种（`dsh-core-cpp/src/core/include/dsh/core/engine.h:97-101`
/// 的 `enum class LlmProtocol`：kOpenAiChat / kOpenAiResponses / kAnthropicMessages），
/// 解析口径见 `src/core/engine.cc:1321-1332`（`ParseLlmProtocol`，旧值 openai/anthropic
/// 归一化）。所以这里**不提供** `google-generative-ai`：选它内核会静默按 openai-chat
/// 发出去（engine.cc:1329-1331 的兜底），那等于欺骗用户。
library;

/// 一个协议选项：wire 标识（存进设置）+ 中文显示名（原版 protocol-label.ts 的文案）。
class ModelProtocol {
  const ModelProtocol(this.id, this.label);

  /// 存进 `models.providers[].protocol` 的值。
  final String id;

  /// 菜单/描述里显示的名字，取原版 locale/zh.json 的
  /// `protocolOpenAiCompletions` / `protocolOpenAiResponses` /`protocolAnthropicMessages`。
  final String label;
}

/// 内核支持的协议，顺序即菜单顺序（与原版 protocol-label.ts:10-15 一致：
/// OpenAI Chat Completions 在前，它是自定义网关最常说的协议）。
///
/// 原版还有第 4 个 `google-generative-ai`（protocol-label.ts:14），内核没有对应
/// 客户端实现，按「找不到原版依据就停下」的规矩不提供，已在报告里单列。
const List<ModelProtocol> kModelProtocols = <ModelProtocol>[
  ModelProtocol('openai-chat', 'OpenAI Chat Completions'),
  ModelProtocol('openai-responses', 'OpenAI Responses'),
  ModelProtocol('anthropic-messages', 'Anthropic Messages'),
];

/// 协议显示名。
///
/// 原版 `protocol-label.ts:25-28`：认识的协议给产品名，不认识的**原样显示标识**
/// （那是 settings.yaml 里真正要写的东西）。这里同一口径：内核认的三种给中文/产品名，
/// 旧值 `openai`/`anthropic`（engine.cc:1325-1328 仍接受）也翻成等价的新名。
String modelProtocolLabel(String protocol) {
  switch (protocol) {
    case 'openai-chat':
    case 'openai':
      return 'OpenAI Chat Completions';
    case 'openai-responses':
      return 'OpenAI Responses';
    case 'anthropic-messages':
    case 'anthropic':
      return 'Anthropic Messages';
    case 'google-generative-ai':
      return 'Gemini API';
    default:
      return protocol;
  }
}

/// 该协议是否**必须**填 API 密钥（原版 `protocol-rules.ts:20-22`：只有 Gemini 必须，
/// 因为 pi-ai 的 Gemini 实现拒绝无密钥请求，且没有可替代的头部/环境凭据）。
///
/// 内核没有 Gemini 客户端，所以本函数目前恒为 false；保留它是为了让「协议规则」这一层
/// 与原版一一对应，将来内核补 Gemini 时不必再翻一遍原版。
bool protocolNeedsKey(String protocol) => protocol == 'google-generative-ai';

/// 某协议允许模型声明的推理等级，以及「值是否只允许等于档位名」。
///
/// 原版 `protocol-rules.ts:24-44`：返回 `{levels, levelsOnly}`；Gemini 收窄到
/// `['minimal','low','medium','high']` 且 `levelsOnly=true`（每档都按档位名发），
/// 其它协议原样返回、`levelsOnly=false`。
class ProtocolReasoningLevels {
  const ProtocolReasoningLevels(this.levels, this.levelsOnly);

  final List<String> levels;
  final bool levelsOnly;
}

/// Gemini 唯一认的四档（protocol-rules.ts:10-11）。
const List<String> _geminiLevels = <String>['minimal', 'low', 'medium', 'high'];

/// 把「内核 schema 接受的档位」按协议收窄（protocol-rules.ts:41-44 的同名逻辑）。
ProtocolReasoningLevels protocolReasoningLevels(
  String protocol,
  List<String> levels,
) {
  if (protocol != 'google-generative-ai') {
    return ProtocolReasoningLevels(levels, false);
  }
  return ProtocolReasoningLevels(
    levels.where(_geminiLevels.contains).toList(growable: false),
    true,
  );
}

/// 协议对应的端点示例（原版 `CustomProviderCard.tsx:62-65` + locale 的
/// `customBaseUrlPlaceholder` / `customAnthropicBaseUrlPlaceholder`）。
///
/// 为什么 Anthropic 不带 /v1：原版注释（CustomProviderCard.tsx:57-61）说明
/// Anthropic SDK 自己会拼 /v1/messages，基址带 /v1 会变成 /v1/v1/messages。
String protocolBaseUrlPlaceholder(String protocol) {
  switch (protocol) {
    case 'anthropic-messages':
    case 'anthropic':
      return 'https://gateway.example';
    case 'google-generative-ai':
      return 'https://gateway.example/v1beta';
    default:
      return 'https://gateway.example/v1';
  }
}
