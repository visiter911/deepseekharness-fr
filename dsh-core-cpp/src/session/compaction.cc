// SPDX-License-Identifier: Apache-2.0
// src/session/compaction.cc —— compaction（上下文压缩）：计价 / 阈值 / 选段 / 事务。
//
// 逐段对照（K = <DSH 安装目录>/node_modules/@deepseek-ai）：
//   Estimate*             <- dsh-token-meter/src/estimate.ts:29-102
//   ProjectEventMessage   <- dsh-session/src/surface.ts:120-152 deriveEventMessage
//   MeasureSurface        <- dsh-token-meter/src/index.ts:151-196 measure（D1：单轨）
//   ResolveCompactPolicy  <- dsh-compaction-basic/src/config.ts:68-110,277-362
//   ResolveCompactSpec    <- dsh-compaction-basic/src/config.ts:153-217
//   BuildToolPairingCuts  <- dsh-compaction/src/tool-pairing.ts:29-102
//   ValidateSurfaceRegion <- dsh-compaction-basic/src/region.ts:336-358
//   SelectCompactableRange<- dsh-compaction-basic/src/region.ts:117-155
//   InspectCompaction...  <- dsh-compaction-basic/src/region.ts:565-600
//   FrameSummary 等       <- dsh-compaction-basic/src/summarizer.ts:22-71,188-211
//   Build*Data            <- dsh-compaction/src/types.ts:17-120、region.ts:470-522
//   RunCompactionTransaction <- dsh-compaction-basic/src/region.ts:173-276
//
// 错误文本：原版用异常，本模块用 Status，但 message **逐字照抄**原版
// （config.ts 的 TargetPressureConfigError 文本、region.ts 的 compactRegion 文本、
// tool-pairing.ts 的 "tool-pairing balance: ..." 文本）。
#include "dsh/session/compaction.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <map>
#include <random>
#include <string>
#include <utility>

#include "dsh/core/bytes.h"

namespace dsh {
namespace {

/// JS Number 的整数判定（config.ts:346-355 assertPositiveInteger 的上游）。
bool IsJsInteger(const Json* value) {
  if (value == nullptr || !value->is_number()) return false;
  const double v = value->as_double(0);
  return std::isfinite(v) && v == std::floor(v);
}

/// 取对象的 content 成员；缺失返回 nullptr。
const Json* ContentOf(const Json& message) { return message.find("content"); }

/// JSON 值的「JSON.stringify 后长度」（UTF-16 码元）。
///
/// 原版 estimate.ts 的 default 分支与 estimateToolsTokens 都直接用
/// JSON.stringify(x).length。本内核的 Json::dump() 输出紧凑 JSON，
/// 与原版 JSON.stringify 的**键序无关性**在这里不构成问题：长度只依赖
/// 「键名长度 + 值编码 + 分隔符」，两者一致。
std::size_t JsonTextLength(const Json& value) { return Utf16Length(value.dump()); }

/// content 为字符串时原版的行为：JSON.stringify 会带两个引号，但 estimate.ts
/// 的 text 分支用的是 block.text.length，而字符串 content 不是 content block。
/// 本内核的读侧兼容允许 content 为字符串（旧日志/插件），此时按
/// estimateContent 的 default 分支处理（结构价），与原版一致。
double EstimateStructuralValue(const Json& value) {
  return static_cast<double>(kBlockOverhead) +
         std::ceil(static_cast<double>(JsonTextLength(value)) /
                   static_cast<double>(kCharsPerToken));
}

/// 按 seq 取日志事件：优先直接下探（本内核 seq 与下标一致），否则线性查。
///
/// 为什么需要兜底：replace 之后 surface 上的节点 seq 仍与日志下标一致（日志只追加、
/// 不重排），但导入的桌面端日志可能带 header 行或跳号，所以不能假设下标 == seq。
const Json* EventBySeq(const std::vector<Json>& events, std::int64_t seq) {
  if (seq < 0) return nullptr;
  const std::size_t index = static_cast<std::size_t>(seq);
  if (index < events.size() && events[index].get_int64("seq", -1) == seq) return &events[index];
  for (const Json& event : events) {
    if (event.get_int64("seq", -1) == seq) return &event;
  }
  return nullptr;
}

/// 把 double 价转成整数字段时的口径：原版是 JS number，落盘仍是 number。
/// 本模块对外给 int64 的地方（shadowedTokenCount）用四舍五入后的整数，
/// 因为阴影价协议要求一个整数价（types.ts:88 "Heuristic price ... "）。
std::int64_t RoundToInt64(double value) {
  if (!(value > 0)) return 0;
  return static_cast<std::int64_t>(std::llround(value));
}

}  // namespace

// ---------------------------------------------------------------- 计价

std::size_t Utf16Length(std::string_view utf8) {
  // 逐字节解 UTF-8：1/2/3 字节序列算 1 个码元，4 字节序列（补充平面）算 2 个。
  // 非法字节按 1 个码元计（不丢长度、不越界），因为日志里可能有坏行残留。
  std::size_t units = 0;
  std::size_t i = 0;
  while (i < utf8.size()) {
    const unsigned char b = static_cast<unsigned char>(utf8[i]);
    if (b < 0x80) {
      ++units;
      i += 1;
    } else if ((b & 0xE0) == 0xC0) {
      ++units;
      i += 2;
    } else if ((b & 0xF0) == 0xE0) {
      ++units;
      i += 3;
    } else if ((b & 0xF8) == 0xF0) {
      units += 2;  // 代理对：两个 UTF-16 码元
      i += 4;
    } else {
      ++units;
      i += 1;
    }
    if (i > utf8.size()) i = utf8.size();
  }
  return units;
}

double EstimateBlockTokens(const Json& block) {
  const std::string type = block.get_string("type");
  if (type == "text" || type == "reasoning") {
    // estimate.ts:48：Math.ceil(block.text.length / 4) + 4
    // 原版对 reasoning 块同样按 text 字段计价（ContentBlockMap 的 reasoning
    // 块就是 text 字段）。
    return static_cast<double>(kBlockOverhead) +
           std::ceil(static_cast<double>(Utf16Length(block.get_string("text"))) /
                     static_cast<double>(kCharsPerToken));
  }
  if (type == "tool-call") {
    // estimate.ts:51-53：名字与参数的字符密度 + 块开销。
    return static_cast<double>(kBlockOverhead) +
           std::ceil(static_cast<double>(Utf16Length(block.get_string("name"))) /
                     static_cast<double>(kCharsPerToken)) +
           std::ceil(static_cast<double>(Utf16Length(block.get_string("arguments"))) /
                     static_cast<double>(kCharsPerToken));
  }
  // estimate.ts:55-60 default：结构 JSON 价（图片等路由价块也走这里）。
  return EstimateStructuralValue(block);
}

double EstimateContentTokens(const JsonArray& blocks) {
  // estimate.ts:42-63：逐块累加；字符串 content 是旧格式，按结构价处理。
  double tokens = 0;
  for (const Json& block : blocks) {
    if (!block.is_object()) {
      tokens += EstimateStructuralValue(block);
      continue;
    }
    tokens += EstimateBlockTokens(block);
  }
  return tokens;
}

double EstimateSystemMessageTokens(const Json& message) {
  // estimate.ts:73-80：字符数按 text 块的 text 长度、其它块按 JSON 文本长度，
  // 密度价 + ROLE_OVERHEAD，**没有**逐块开销。
  const Json* content = ContentOf(message);
  if (content == nullptr) return 0;
  std::size_t characters = 0;
  if (content->is_string()) {
    characters = Utf16Length(content->as_string());
  } else if (content->is_array()) {
    if (content->array().empty()) return 0;
    for (const Json& block : content->array()) {
      if (block.is_object() && block.get_string("type") == "text") {
        characters += Utf16Length(block.get_string("text"));
      } else {
        characters += JsonTextLength(block);
      }
    }
  } else {
    characters = JsonTextLength(*content);
  }
  return static_cast<double>(kRoleOverhead) +
         std::ceil(static_cast<double>(characters) / static_cast<double>(kCharsPerToken));
}

double EstimateMessageTokens(const Json& message) {
  if (!message.is_object()) return 0;
  if (message.get_string("role") == "system") return EstimateSystemMessageTokens(message);
  const Json* content = ContentOf(message);
  JsonArray blocks;
  if (content == nullptr) {
    // 无 content：原版 estimateContent([]) = 0，仍加角色开销。
  } else if (content->is_array()) {
    blocks = content->array();
  } else if (content->is_string()) {
    // 旧格式：字符串 content 视作一个 text 块（密度 + 块开销），
    // 与 wire 投影后的口径一致（投影把 content 压成字符串）。
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = *content;
    blocks.push_back(std::move(block));
  }
  return static_cast<double>(kRoleOverhead) + EstimateContentTokens(blocks);
}

double EstimateToolsTokens(const Json* tools) {
  // estimate.ts:99-102：整段 tools JSON 的密度价 + 一个块开销。
  if (tools == nullptr || !tools->is_array() || tools->array().empty()) return 0;
  return static_cast<double>(kBlockOverhead) +
         std::ceil(static_cast<double>(JsonTextLength(*tools)) /
                   static_cast<double>(kCharsPerToken));
}

bool ProjectEventMessage(const Json& event, Json* out) {
  if (out == nullptr || !event.is_object()) return false;
  const std::string type = event.get_string("type");
  const Json* data = event.find("data");
  if (data == nullptr || !data->is_object()) return false;

  // surface.ts:132-134：user/message 的 data **本体**就是 message。
  if (type == "user/message") {
    *out = *data;
    return true;
  }
  // surface.ts:138-143：system/developer/assistant 取 data.message，content 空 -> null。
  if (type == "system/message" || type == "developer/message" || type == "assistant/message") {
    const Json* message = data->find("message");
    if (message == nullptr || !message->is_object()) return false;
    const Json* content = ContentOf(*message);
    if (content == nullptr) return false;
    if (content->is_array() && content->array().empty()) return false;
    if (content->is_string() && content->as_string().empty()) return false;
    *out = *message;
    return true;
  }
  // surface.ts:144-146：tool/result 取 data.message（不挑字段、不看 content 空）。
  if (type == "tool/result") {
    const Json* message = data->find("message");
    if (message == nullptr || !message->is_object()) return false;
    *out = *message;
    return true;
  }
  // surface.ts:147-151 default：非表面事件投影 null。
  return false;
}
// ------------------------------------------------------- surface 计价（measure）

Status MeasureSurface(const std::vector<Json>& events, const SurfaceFoldResult& surface,
                      const Json* tools, TokenMeasurement* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  if (surface.nodes.size() != surface.node_indices.size()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "compaction: surface nodes and node indices disagree");
  }
  TokenMeasurement result;
  result.nodes.reserve(surface.nodes.size());
  for (std::size_t i = 0; i < surface.nodes.size(); ++i) {
    const std::size_t index = surface.node_indices[i];
    TokenMeasurement::Node node;
    node.seq = surface.nodes[i];
    if (index < events.size()) {
      Json message;
      if (ProjectEventMessage(events[index], &message)) {
        const double price = EstimateMessageTokens(message);
        node.tokens = price;
        node.heuristic_tokens = price;  // D1：无图片输入，两轨恒等。
      }
    }
    result.surface_tokens += node.tokens;
    result.nodes.push_back(node);
  }
  // 请求压力：原版 measure() 的 estimated 基线 = tools 价 + surface 价，
  // totalTokens = max(0, baseline + surfaceDeltaTokens)。本内核没有 usage 基线，
  // 每次全量重算，surfaceDeltaTokens 恒 0（D1 的必然后果，写进 COMPACTION.md）。
  result.total_tokens = EstimateToolsTokens(tools) + result.surface_tokens;
  *out = std::move(result);
  return Status();
}

// ---------------------------------------------------------------- 配置解析

namespace {

/// config.ts:20/:23/:75/:105/:106 的默认值字面量。
constexpr double kDefaultThresholdRatio = 0.8;
constexpr double kDefaultRetainRatio = 0.16;
constexpr std::int64_t kDefaultHeadroomTokens = 65536;
constexpr std::int64_t kDefaultCompactionRetries = 1;
constexpr std::int64_t kDefaultMaxOverflowRetries = 1;

/// config.ts:26-36 POLICY_CONFIG_KEYS。
bool IsPolicyKey(const std::string& key) {
  return key == "thresholdRatio" || key == "headroomTokens" || key == "retainRatio" ||
         key == "retainTokens" || key == "summarizationProvider" ||
         key == "summarizationModel" || key == "maxTokens" || key == "compactionRetries" ||
         key == "maxOverflowRetries";
}

/// config.ts:39-43：顶层还额外允许 modelPolicies 与 auto。
bool IsTopLevelKey(const std::string& key) {
  return IsPolicyKey(key) || key == "modelPolicies" || key == "auto";
}

/// config.ts:358-362 assertRatio：必须有限且落在 (0, 1]。
Status AssertRatio(const std::string& name, const Json& value, double* out) {
  const double v = value.is_number() ? value.as_double(0) : 0;
  if (!value.is_number() || !std::isfinite(v) || v <= 0 || v > 1) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         name + " (" + value.dump() + ") must be a number in (0, 1]");
  }
  *out = v;
  return Status();
}

/// config.ts:346-350 assertPositiveInteger。
Status AssertPositiveInteger(const std::string& name, const Json& value, std::int64_t* out) {
  if (!IsJsInteger(&value) || value.as_double(0) <= 0) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         name + " (" + value.dump() + ") must be a positive integer");
  }
  *out = value.as_int64(0);
  return Status();
}

/// config.ts:352-356 assertNonNegativeInteger。
Status AssertNonNegativeInteger(const std::string& name, const Json& value, std::int64_t* out) {
  if (!IsJsInteger(&value) || value.as_double(0) < 0) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         name + " (" + value.dump() + ") must be a non-negative integer");
  }
  *out = value.as_int64(0);
  return Status();
}

/// 读一个「可空」的整数字段（设置层 wire 兼容，见 D5）。
///
/// 为什么设置层会有字符串形态：SettingsStore 的 schema 只有 number/string/boolean/
/// union 四种字段，没有「可选 number」；而 retainTokens / maxTokens 的原版语义是
/// **未设置 = 继承**（config.ts:76/:195-197）。本内核既有做法是 StringField + 空串
/// = 未设置（bridge.port、image.timeout_ms、web-deepseek-api.count 同一口径）。
/// 所以这里同时接受：缺键、null、空串（都算未设置）、数字、数字字符串。
/// @param value 字段值；nullptr 表示键不存在。
/// @param name  字段全名（错误文本用原版格式）。
/// @param out   设置为已解析值；未设置时不改动。
Status ParseOptionalInteger(const Json* value, const std::string& name,
                            std::optional<std::int64_t>* out) {
  if (value == nullptr || value->is_null()) return Status();
  if (value->is_string()) {
    const std::string text = value->as_string();
    if (text.empty()) return Status();  // 空串 = 未设置（wire 口径）
    // 严格十进制整数：不认 "1.5" / " 1" / "1abc"（设置层写坏值时明确报错）。
    std::size_t consumed = 0;
    long long parsed = 0;
    try {
      parsed = std::stoll(text, &consumed, 10);
    } catch (const std::exception&) {
      consumed = 0;
    }
    if (consumed != text.size() || text.empty()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           name + " (" + text + ") must be a non-negative integer");
    }
    if (parsed < 0) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           name + " (" + text + ") must be a non-negative integer");
    }
    *out = static_cast<std::int64_t>(parsed);
    return Status();
  }
  std::int64_t parsed = 0;
  if (name.find("maxTokens") != std::string::npos) {
    const Status status = AssertPositiveInteger(name, *value, &parsed);
    if (!status.ok()) return status;
  } else {
    const Status status = AssertNonNegativeInteger(name, *value, &parsed);
    if (!status.ok()) return status;
  }
  *out = parsed;
  return Status();
}

/// config.ts:307-327 validateSummarizationPair：两个字段同空或同非空。
Status ValidateSummarizationPair(const Json& config, const std::string& name,
                                 std::string* provider, std::string* model) {
  const Json* p = config.find("summarizationProvider");
  const Json* m = config.find("summarizationModel");
  if (p != nullptr && !p->is_string()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         name + ".summarizationProvider must be a string");
  }
  if (m != nullptr && !m->is_string()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         name + ".summarizationModel must be a string");
  }
  if (p == nullptr && m == nullptr) return Status();
  if (p == nullptr || m == nullptr || (p->as_string().empty() != m->as_string().empty())) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        name + ": summarizationProvider and summarizationModel must be set together "
               "as an empty or non-empty pair");
  }
  if (provider != nullptr) *provider = p->as_string();
  if (model != nullptr) *model = m->as_string();
  return Status();
}

/// config.ts:26-36 的一段策略字段（顶层或 modelPolicy 项共用）。
struct PolicyFields {
  std::optional<double> threshold_ratio;
  std::optional<std::int64_t> headroom_tokens;
  std::optional<double> retain_ratio;
  std::optional<std::int64_t> retain_tokens;
  std::optional<std::int64_t> max_tokens;
  std::optional<std::int64_t> compaction_retries;
  std::optional<std::int64_t> max_overflow_retries;
  std::optional<std::string> summarization_provider;
  std::optional<std::string> summarization_model;
};

/// config.ts:277-304 validatePolicy：逐字段校验并收集。
Status CollectPolicyFields(const Json& config, const std::string& name, PolicyFields* out) {
  if (const Json* v = config.find("thresholdRatio"); v != nullptr) {
    double parsed = 0;
    const Status status = AssertRatio(name + ".thresholdRatio", *v, &parsed);
    if (!status.ok()) return status;
    out->threshold_ratio = parsed;
  }
  if (const Json* v = config.find("headroomTokens"); v != nullptr) {
    std::int64_t parsed = 0;
    const Status status = AssertNonNegativeInteger(name + ".headroomTokens", *v, &parsed);
    if (!status.ok()) return status;
    out->headroom_tokens = parsed;
  }
  if (const Json* v = config.find("retainRatio"); v != nullptr) {
    double parsed = 0;
    const Status status = AssertRatio(name + ".retainRatio", *v, &parsed);
    if (!status.ok()) return status;
    out->retain_ratio = parsed;
  }
  {
    // 设置层 wire 兼容（D5）：空串 = 未设置。
    std::optional<std::int64_t> parsed;
    const Status status =
        ParseOptionalInteger(config.find("retainTokens"), name + ".retainTokens", &parsed);
    if (!status.ok()) return status;
    out->retain_tokens = parsed;
  }
  // config.ts:292-294：两个 retention 写法互斥（设置层空串 = 未设置，不算写了）。
  if (out->retain_ratio.has_value() && out->retain_tokens.has_value()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         name + ": retainRatio and retainTokens are mutually exclusive");
  }
  {
    std::optional<std::int64_t> parsed;
    const Status status =
        ParseOptionalInteger(config.find("maxTokens"), name + ".maxTokens", &parsed);
    if (!status.ok()) return status;
    out->max_tokens = parsed;
  }
  if (const Json* v = config.find("compactionRetries"); v != nullptr) {
    std::int64_t parsed = 0;
    const Status status = AssertNonNegativeInteger(name + ".compactionRetries", *v, &parsed);
    if (!status.ok()) return status;
    out->compaction_retries = parsed;
  }
  if (const Json* v = config.find("maxOverflowRetries"); v != nullptr) {
    std::int64_t parsed = 0;
    const Status status = AssertNonNegativeInteger(name + ".maxOverflowRetries", *v, &parsed);
    if (!status.ok()) return status;
    out->max_overflow_retries = parsed;
  }
  std::string provider;
  std::string model;
  const Status pair = ValidateSummarizationPair(config, name, &provider, &model);
  if (!pair.ok()) return pair;
  if (config.find("summarizationProvider") != nullptr) out->summarization_provider = provider;
  if (config.find("summarizationModel") != nullptr) out->summarization_model = model;
  return Status();
}

}  // namespace

Status ResolveCompactPolicy(const Json& config, CompactPolicy* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  const Json empty(JsonObject{});
  if (!config.is_object() && !config.is_null()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "BasicCompactionConfig must be an object");
  }
  const Json& cfg = config.is_object() ? config : empty;

  // config.ts:69-73 validateKeys：顶层未知键报错。
  for (const auto& kv : cfg.object()) {
    if (!IsTopLevelKey(kv.first)) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "BasicCompactionConfig: unknown key \"" + kv.first + "\"");
    }
  }
  // D4：原版 modelPolicies 是「按 provider/model 精确覆盖策略」的表；本内核
  // 只有一条路由（CurrentLlm 现算），没有可对照的 target 集合。**显式拒绝**而不是
  // 静默忽略 —— 用户写在 settings.json 里的 override 若被悄悄丢掉，压缩阈值就会
  // 与他的配置不符，这是最难排查的那类问题。
  if (cfg.find("modelPolicies") != nullptr) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "BasicCompactionConfig: modelPolicies is not supported by this kernel "
        "(single routed model); remove the key");
  }

  PolicyFields fields;
  {
    const Status status = CollectPolicyFields(cfg, "BasicCompactionConfig", &fields);
    if (!status.ok()) return status;
  }
  const Json* auto_value = cfg.find("auto");
  if (auto_value != nullptr && !auto_value->is_bool()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "BasicCompactionConfig: auto must be a boolean");
  }

  CompactPolicy policy;
  // config.ts:75-80：headroom 与 maxTokens 的缺省链（maxTokens 缺省 = headroom）。
  policy.headroom_tokens = fields.headroom_tokens.value_or(kDefaultHeadroomTokens);
  policy.max_tokens = fields.max_tokens.value_or(policy.headroom_tokens);
  {
    // config.ts:77：maxTokens 必须是正整数（缺省值也要过这一关）。
    const Json probe(static_cast<std::int64_t>(policy.max_tokens));
    std::int64_t parsed = 0;
    const Status status = AssertPositiveInteger(
        "BasicCompactionConfig.maxTokens (explicit or from headroomTokens)", probe, &parsed);
    if (!status.ok()) return status;
  }
  policy.threshold_ratio = fields.threshold_ratio.value_or(kDefaultThresholdRatio);
  // config.ts:79 + 220-227 resolveRetention：显式 retainTokens 优先，否则 retainRatio，
  // 否则继承默认 0.16。
  if (fields.retain_tokens.has_value()) {
    policy.retain_tokens = fields.retain_tokens;
    policy.retain_ratio.reset();
  } else {
    policy.retain_ratio = fields.retain_ratio.value_or(kDefaultRetainRatio);
    policy.retain_tokens.reset();
  }
  // config.ts:230-241 validateRatioRetention：retainRatio 必须小于 thresholdRatio。
  if (policy.retain_ratio.has_value() && *policy.retain_ratio >= policy.threshold_ratio) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "BasicCompactionConfig: retainRatio (" + Json(*policy.retain_ratio).dump() +
            ") must be less than the resolved thresholdRatio (" +
            Json(policy.threshold_ratio).dump() + ")");
  }
  policy.compaction_retries = fields.compaction_retries.value_or(kDefaultCompactionRetries);
  policy.max_overflow_retries = fields.max_overflow_retries.value_or(kDefaultMaxOverflowRetries);
  policy.summarization_provider = fields.summarization_provider.value_or(std::string());
  policy.summarization_model = fields.summarization_model.value_or(std::string());
  policy.auto_compaction = auto_value == nullptr ? true : auto_value->as_bool(true);
  *out = std::move(policy);
  return Status();
}

Status ResolveCompactSpec(const CompactPolicy& policy, std::int64_t context_window,
                          std::int64_t reserved_completion_tokens,
                          const std::string& target_key, CompactSpec* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  // config.ts:159-164
  if (context_window <= 0) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "BasicCompactionConfig: contextWindow (" + std::to_string(context_window) +
            ") must be a positive integer");
  }
  // config.ts:165-171
  if (reserved_completion_tokens < 0) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "BasicCompactionConfig: reservedCompletionTokens (" +
            std::to_string(reserved_completion_tokens) + ") must be a non-negative integer");
  }
  // config.ts:172-180
  const std::int64_t message_budget = context_window - reserved_completion_tokens;
  if (message_budget <= 0) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "compaction-basic: " + target_key + " reserves " +
            std::to_string(reserved_completion_tokens) + " completion tokens of its " +
            std::to_string(context_window) +
            "-token context window, leaving no message budget; configure the adapter "
            "model's contextWindow above the effective request maxTokens");
  }
  // config.ts:181-190
  const std::int64_t pressure_budget = message_budget - policy.headroom_tokens;
  if (pressure_budget <= 0) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "compaction-basic: " + target_key + " reserves " +
            std::to_string(reserved_completion_tokens) + " completion tokens and " +
            std::to_string(policy.headroom_tokens) + " headroom tokens of its " +
            std::to_string(context_window) +
            "-token context window, leaving no pressure budget; reduce the effective "
            "request maxTokens or compaction headroomTokens, or configure a larger "
            "adapter model contextWindow");
  }
  // config.ts:191-194
  const double fraction = static_cast<double>(context_window) * policy.threshold_ratio;
  const std::int64_t threshold = static_cast<std::int64_t>(
      std::floor(std::min(fraction, static_cast<double>(pressure_budget))));
  // config.ts:195-197
  const std::int64_t retain =
      policy.retain_tokens.has_value()
          ? *policy.retain_tokens
          : static_cast<std::int64_t>(std::floor(static_cast<double>(message_budget) *
                                                 *policy.retain_ratio));
  // config.ts:198-204
  if (retain >= threshold) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "BasicCompactionConfig: " + target_key + " retainTokens (" + std::to_string(retain) +
            ") must be less than threshold tokens " + std::to_string(threshold));
  }
  CompactSpec spec;
  spec.context_window = context_window;
  spec.threshold_ratio = policy.threshold_ratio;
  spec.threshold_tokens = threshold;
  spec.retain_tokens = retain;
  spec.max_tokens = policy.max_tokens;
  spec.compaction_retries = policy.compaction_retries;
  spec.max_overflow_retries = policy.max_overflow_retries;
  spec.summarization_provider = policy.summarization_provider;
  spec.summarization_model = policy.summarization_model;
  *out = std::move(spec);
  return Status();
}
// ---------------------------------------------------------- 工具配对（tool-pairing.ts）

Status BuildToolPairingCuts(const std::vector<Json>& events,
                            const std::vector<std::int64_t>& nodes, std::vector<bool>* cuts) {
  if (cuts == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "cuts is null");
  // 原版：N 个节点有 N+1 个切点，cuts[0] 恒平衡（空表面的唯一切点，tool-pairing.ts:80-86）。
  std::vector<bool> out;
  out.reserve(nodes.size() + 1);
  out.push_back(true);
  std::int64_t in_progress = 0;
  for (const std::int64_t seq : nodes) {
    // 原版 eventAt(seq)：surface 节点必须能定位到日志事件，否则是坏表面。
    const Json* event = EventBySeq(events, seq);
    if (event == nullptr) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "tool-pairing balance: surface seq " + std::to_string(seq) +
                               " has no matching session event (corrupt surface)");
    }
    const std::string type = event->get_string("type");
    if (type == "assistant/message") {
      // tool-pairing.ts:31-37 eventDelta：tool-call 块数。
      const Json* data = event->find("data");
      const Json* message = (data != nullptr && data->is_object()) ? data->find("message") : nullptr;
      const Json* content = (message != nullptr && message->is_object()) ? message->find("content")
                                                                        : nullptr;
      if (content != nullptr && content->is_array()) {
        for (const Json& block : content->array()) {
          if (block.is_object() && block.get_string("type") == "tool-call") ++in_progress;
        }
      }
    } else if (type == "tool/result") {
      --in_progress;
    }
    if (in_progress < 0) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "tool-pairing balance: tool/result at surface seq " +
                               std::to_string(seq) +
                               " has no matching tool-call (corrupt surface)");
    }
    out.push_back(in_progress == 0);
  }
  *cuts = std::move(out);
  return Status();
}

// ------------------------------------------------------- 自动压缩判定（pre-step）

Status DecidePressure(const CompactPolicy& policy, std::int64_t context_window,
                      std::int64_t reserved_completion_tokens,
                      const std::string& target_key,
                      const TokenMeasurement& measurement, PressureDecision* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "DecidePressure: out is null");
  }
  *out = PressureDecision();
  CompactSpec spec;
  // 预算展开复用 ResolveCompactSpec，错误文本与约束（含 retain < threshold）全在那一份里。
  const Status resolved = ResolveCompactSpec(policy, context_window, reserved_completion_tokens,
                                            target_key, &spec);
  if (!resolved) return resolved;
  out->spec = spec;
  out->measured_tokens = measurement.total_tokens;
  // 原版 index.ts:374 `if (measurement.totalTokens < spec.thresholdTokens) return null`：
  // **严格小于**才跳过；等于阈值就算越过（避免恰好卡在阈值上永远不压）。
  out->should_compact = !(measurement.total_tokens < static_cast<double>(spec.threshold_tokens));
  return Status();
}

Status ShouldCompact(const CompactPolicy& policy, std::int64_t context_window,
                     std::int64_t reserved_completion_tokens,
                     const std::string& target_key,
                     const TokenMeasurement& measurement, bool* should_compact) {
  if (should_compact == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ShouldCompact: should_compact is null");
  }
  PressureDecision decision;
  const Status st = DecidePressure(policy, context_window, reserved_completion_tokens,
                                   target_key, measurement, &decision);
  if (!st) return st;
  *should_compact = decision.should_compact;
  return Status();
}
namespace {

/// 在 nodes 里定位 seq；找不到返回 nodes.size()。
std::size_t IndexOfSeq(const std::vector<std::int64_t>& nodes, std::int64_t seq) {
  for (std::size_t i = 0; i < nodes.size(); ++i) {
    if (nodes[i] == seq) return i;
  }
  return nodes.size();
}

}  // namespace

Status ValidateSurfaceRegion(const std::vector<Json>& events,
                             const std::vector<std::int64_t>& nodes, std::int64_t start,
                             std::int64_t end, SurfaceSelection* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  const std::size_t start_idx = IndexOfSeq(nodes, start);
  const std::size_t end_idx = IndexOfSeq(nodes, end);
  // region.ts:341-342：两端都必须仍在当前 surface 上。
  if (start_idx == nodes.size()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "compactRegion: start seq " + std::to_string(start) +
                             " not found in surface");
  }
  if (end_idx == nodes.size()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "compactRegion: end seq " + std::to_string(end) + " not found in surface");
  }
  // region.ts:343-347：位置顺序。
  if (start_idx > end_idx) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "compactRegion: start seq " + std::to_string(start) + " (position " +
                             std::to_string(start_idx) + ") is after end seq " +
                             std::to_string(end) + " (position " + std::to_string(end_idx) +
                             ") on the surface");
  }
  std::vector<bool> cuts;
  const Status paired = BuildToolPairingCuts(events, nodes, &cuts);
  if (!paired.ok()) return paired;
  // region.ts:349-351：起点切点必须平衡（不能切在一次 step 的 tool-call/result 中间）。
  if (!cuts[start_idx]) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "compactRegion: start seq " + std::to_string(start) +
                             " is not a balanced boundary (would split a step's "
                             "tool-call/result pair)");
  }
  // region.ts:353-355：终点切点必须平衡（不能切在一次 step 中间，或该 step 还开着）。
  if (!cuts[end_idx + 1]) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "compactRegion: end seq " + std::to_string(end) +
                             " is not a balanced boundary (would split a step, or the step "
                             "is still open)");
  }
  SurfaceSelection selection;
  selection.start = start;
  selection.end = end;
  selection.start_idx = start_idx;
  selection.end_idx = end_idx;
  selection.shadowed_seqs.assign(nodes.begin() + static_cast<std::ptrdiff_t>(start_idx),
                                 nodes.begin() + static_cast<std::ptrdiff_t>(end_idx) + 1);
  *out = std::move(selection);
  return Status();
}

Status SelectCompactableRange(const std::vector<Json>& events,
                              const std::vector<std::int64_t>& nodes,
                              const TokenMeasurement& measurement,
                              std::int64_t retain_tokens,
                              std::optional<SurfaceSelection>* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  *out = std::nullopt;
  if (measurement.nodes.empty()) return Status();
  // region.ts:125-129：计价节点表必须与当前 surface 逐个 seq 相等。
  if (measurement.nodes.size() != nodes.size()) {
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "compaction: token-meter surface does not match the current session surface");
  }
  for (std::size_t i = 0; i < nodes.size(); ++i) {
    if (measurement.nodes[i].seq != nodes[i]) {
      return Status::Error(
          ErrorCode::kArgumentsInvalid,
          "compaction: token-meter surface does not match the current session surface");
    }
  }
  // region.ts:131：节点 0 是 system/message 时 firstIdx=1（系统提示永远不进压缩区间）。
  std::size_t first_idx = 0;
  if (!nodes.empty()) {
    const Json* head = EventBySeq(events, nodes[0]);
    if (head != nullptr && head->get_string("type") == "system/message") first_idx = 1;
  }
  // region.ts:133-140：从尾往前累加到 retainTokens。
  double accumulated = 0;
  std::size_t keep_from = measurement.nodes.size();
  for (std::size_t index = measurement.nodes.size(); index-- > 0;) {
    accumulated += measurement.nodes[index].tokens;
    keep_from = index;
    if (accumulated >= static_cast<double>(retain_tokens)) break;
  }
  // region.ts:141：连保留尾都装不下 -> 无可压区间。
  if (keep_from <= first_idx) return Status();
  // region.ts:143-148：回退到工具配对平衡的切点。
  std::vector<bool> cuts;
  const Status paired = BuildToolPairingCuts(events, nodes, &cuts);
  if (!paired.ok()) return paired;
  while (keep_from > first_idx) {
    if (cuts[keep_from]) break;
    --keep_from;
  }
  if (keep_from <= first_idx) return Status();

  SurfaceSelection selection;
  selection.start = nodes[first_idx];
  selection.end = nodes[keep_from - 1];
  selection.start_idx = first_idx;
  selection.end_idx = keep_from - 1;
  selection.shadowed_seqs.assign(nodes.begin() + static_cast<std::ptrdiff_t>(first_idx),
                                 nodes.begin() + static_cast<std::ptrdiff_t>(keep_from));
  *out = std::move(selection);
  return Status();
}

// ------------------------------------------------------ 事务入口状态（region.ts:565）

Status InspectCompactionEntryState(const std::vector<Json>& events,
                                   CompactionEntryState* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  CompactionEntryState state;
  bool open_turn_known = false;
  bool compaction_known = false;
  // region.ts:572-598：从尾部倒扫，三个状态各自独立地「第一次命中即锁定」。
  for (std::size_t i = events.size(); i-- > 0;) {
    const Json& event = events[i];
    const std::string type = event.get_string("type");
    if (state.latest_end_seed_seq < 0 && type == "session/end-seed") {
      state.latest_end_seed_seq = event.get_int64("seq", static_cast<std::int64_t>(i));
    }
    if (!compaction_known) {
      if (type == "compaction/start") {
        state.unmatched_start_seq = event.get_int64("seq", static_cast<std::int64_t>(i));
        const Json* data = event.find("data");
        if (data != nullptr && data->is_object()) {
          state.unmatched_compaction_id = data->get_string("compactionId");
        }
        compaction_known = true;
      } else if (type == "compaction/end") {
        compaction_known = true;
      }
    }
    if (!open_turn_known) {
      if (type == "turn/start") {
        const Json* data = event.find("data");
        const Json* turn = (data != nullptr && data->is_object()) ? data->find("turn") : nullptr;
        if (turn != nullptr && turn->is_number()) {
          state.open_turn = static_cast<int>(turn->as_int64(0));
        } else {
          state.open_turn = 0;
        }
        open_turn_known = true;
      } else if (type == "turn/end") {
        open_turn_known = true;
      }
    }
    // region.ts:595-597：三项都已知即提前退出。
    if (open_turn_known && compaction_known && state.latest_end_seed_seq >= 0) break;
  }
  *out = std::move(state);
  return Status();
}

Status AssertNoActiveCompaction(const CompactionEntryState& state, const std::string& stage) {
  // region.ts:313-315：没有未闭合 start，或它早于最新的 end-seed（上一生命周期）-> 放行。
  if (state.unmatched_start_seq < 0 ||
      (state.latest_end_seed_seq >= 0 && state.latest_end_seed_seq > state.unmatched_start_seq)) {
    return Status();
  }
  // region.ts:316-319：错误文本逐字照抄（ManualCompactionError('busy', ...)）。
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       stage + ": compaction already in progress; the session compaction "
                                "lock is already active");
}
// ---------------------------------------------------------- 摘要框架（summarizer.ts）

const char* const kSummaryOpenTag = "<compacted-summary>";
const char* const kSummaryCloseTag = "</compacted-summary>";

// summarizer.ts:70-71 CHECKPOINT_PREAMBLE，逐字。
const char* const kCheckpointPreamble =
    "This is an automatically generated checkpoint condensing an earlier span of the "
    "conversation to free up context. Treat the captured context as established background "
    "and build on it without restating it. Continue the task directly from the messages that "
    "follow, without acknowledging this checkpoint.";

// summarizer.ts:32-67 COMPACTION_INSTRUCTION，逐字（含每一行的标点与缩进）。
const char* const kCompactionInstruction =
    "You are now acting as a compaction engine for this AI coding assistant. Condense the "
    "conversation ABOVE into a structured checkpoint that lets another model resume the work "
    "with no loss of essential context.\n"
    "\n"
    "Output EXACTLY the Markdown structure below: keep every section, in order. Use terse "
    "bullets, not prose paragraphs. Write \"(none)\" for an empty section — never drop a "
    "section.\n"
    "\n"
    "## Primary Request and Intent\n"
    "- [the user's original and evolving goals; quote verbatim where the exact wording "
    "matters]\n"
    "\n"
    "## Key Technical Concepts\n"
    "- [technologies, frameworks, patterns, and conventions in play]\n"
    "\n"
    "## Files and Code\n"
    "- [exact path: why it matters, key changes or snippets]\n"
    "\n"
    "## Errors and Fixes\n"
    "- [error: how it was resolved, plus any related user feedback]\n"
    "\n"
    "## Pending Jobs\n"
    "- [explicitly requested work not yet completed]\n"
    "\n"
    "## Current Work\n"
    "- [precisely what was in progress at this checkpoint]\n"
    "\n"
    "## Next Step\n"
    "- [the single next action, directly in line with the most recent request, or "
    "\"(none)\"]\n"
    "\n"
    "## Critical Context\n"
    "- [decisions and their rationale, constraints, user preferences, open questions, data "
    "needed to continue]\n"
    "\n"
    "Rules:\n"
    "- Write concise English engineering prose. Preserve exact file paths, commands, error "
    "strings, identifiers, numeric values, function signatures, and syntax fragments.\n"
    "- Capture user feedback and explicit instructions faithfully, especially corrections.\n"
    "- Do NOT mention this summarization request or that the context was compacted.\n"
    "- Output only the checkpoint text: do not call any tool or take any other action.\n"
    "- If the conversation already contains a <compacted-summary> block, it is a PRIOR "
    "checkpoint. Do not copy it forward verbatim: preserve still-true facts, drop stale ones, "
    "and merge newer information into a single consolidated summary under the same structure.";

JsonArray FrameSummary(const JsonArray& summary) {
  // summarizer.ts:188-194：前言 + 开标签（同一块）、摘要块原样、闭标签。
  JsonArray framed;
  framed.reserve(summary.size() + 2);
  {
    JsonObject head;
    head.emplace_back("type", Json(std::string("text")));
    head.emplace_back("text",
                      Json(std::string(kCheckpointPreamble) + "\n\n" + kSummaryOpenTag));
    framed.push_back(Json(std::move(head)));
  }
  for (const Json& block : summary) framed.push_back(block);
  {
    JsonObject tail;
    tail.emplace_back("type", Json(std::string("text")));
    tail.emplace_back("text", Json(std::string(kSummaryCloseTag)));
    framed.push_back(Json(std::move(tail)));
  }
  return framed;
}

namespace {

/// 取日志里**最新**一条 request/header 的 tools 数组（region.ts:548 的
/// session.requestHeader()?.tools）。
///
/// 为什么用最新而不是与区间对齐的那条：原版 buildSummarizationInput 读的是
/// session.requestHeader()（最近一次路由信封），摘要调用要与「最近一次真请求」
/// 共享工具声明前缀才可能命中 KV cache。找不到时返回 nullptr（不带 tools）。
const Json* LatestRequestHeaderTools(const std::vector<Json>& events) {
  for (std::size_t i = events.size(); i-- > 0;) {
    const Json& event = events[i];
    if (event.get_string("type") != "request/header") continue;
    const Json* data = event.find("data");
    const Json* header = (data != nullptr && data->is_object()) ? data->find("header") : nullptr;
    const Json* tools = (header != nullptr && header->is_object()) ? header->find("tools") : nullptr;
    if (tools != nullptr && tools->is_array() && !tools->array().empty()) return tools;
    return nullptr;
  }
  return nullptr;
}

}  // namespace

Status BuildSummarizationMessages(const std::vector<Json>& events,
                                  const std::vector<std::int64_t>& nodes,
                                  const std::vector<std::int64_t>& shadowed_seqs,
                                  JsonArray* messages_out) {
  if (messages_out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "messages_out is null");
  }
  // region.ts:549-552：只有节点 0 是 system/message 时才带 system 前缀。
  JsonArray messages;
  if (!nodes.empty()) {
    const Json* head = EventBySeq(events, nodes[0]);
    if (head != nullptr && head->get_string("type") == "system/message") {
      Json projected;
      if (ProjectEventMessage(*head, &projected)) messages.push_back(std::move(projected));
    }
  }
  // region.ts:553-558：被遮蔽区间按表面顺序逐条投影，投影为 null 的跳过。
  for (const std::int64_t seq : shadowed_seqs) {
    const Json* event = EventBySeq(events, seq);
    if (event == nullptr) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "compaction: shadowed seq " + std::to_string(seq) +
                               " has no matching session event");
    }
    Json projected;
    if (ProjectEventMessage(*event, &projected)) messages.push_back(std::move(projected));
  }
  *messages_out = std::move(messages);
  return Status();
}

// ------------------------------------------------------ 事件构造（types.ts / region.ts）

Json BuildCompactionStartData(const std::string& compaction_id,
                              const std::string& source_command_id,
                              std::optional<int> owner_turn) {
  // types.ts:24：{compactionId, sourceCommandId?, turn}
  JsonObject data;
  data.emplace_back("compactionId", Json(compaction_id));
  if (!source_command_id.empty()) {
    data.emplace_back("sourceCommandId", Json(source_command_id));
  }
  data.emplace_back("turn", owner_turn.has_value() ? Json(static_cast<std::int64_t>(*owner_turn))
                                                  : Json());
  return Json(std::move(data));
}

Json BuildCompactionEndData(const std::string& compaction_id,
                            const std::string& source_command_id,
                            std::optional<int> owner_turn, const std::string& error) {
  // types.ts:72：{compactionId, sourceCommandId?, turn, error?}
  JsonObject data;
  data.emplace_back("compactionId", Json(compaction_id));
  if (!source_command_id.empty()) {
    data.emplace_back("sourceCommandId", Json(source_command_id));
  }
  data.emplace_back("turn", owner_turn.has_value() ? Json(static_cast<std::int64_t>(*owner_turn))
                                                  : Json());
  if (!error.empty()) data.emplace_back("error", Json(error));
  return Json(std::move(data));
}

Json BuildCompactionSummaryData(const std::string& compaction_id,
                                const std::string& source_command_id,
                                const SummaryRecord& record,
                                const SurfaceSelection& selection,
                                std::int64_t shadowed_token_count) {
  // types.ts:34-67 + region.ts:491-505：键集与顺序照抄原版。
  JsonObject data;
  data.emplace_back("compactionId", Json(compaction_id));
  if (!source_command_id.empty()) data.emplace_back("sourceCommandId", Json(source_command_id));
  data.emplace_back("summary", Json(record.summary));
  // region.ts:488-490：llmStreamCall 为真时一定带 rawOutput；未标记时 rawOutput 可省。
  if (record.llm_stream_call) {
    data.emplace_back("rawOutput", Json(record.raw_output));
    data.emplace_back("llmStreamCall", Json(true));
  } else if (!record.raw_output.empty()) {
    data.emplace_back("rawOutput", Json(record.raw_output));
  }
  {
    // shadowedRange 是**位置端点**（可能 start > end）；键名与顺序照抄原版。
    JsonObject range;
    range.emplace_back("start", Json(selection.start));
    range.emplace_back("end", Json(selection.end));
    data.emplace_back("shadowedRange", Json(std::move(range)));
  }
  {
    JsonArray seqs;
    seqs.reserve(selection.shadowed_seqs.size());
    for (const std::int64_t seq : selection.shadowed_seqs) seqs.push_back(Json(seq));
    data.emplace_back("shadowedSeqs", Json(std::move(seqs)));
  }
  data.emplace_back("shadowedTokenCount", Json(shadowed_token_count));
  data.emplace_back("provider", Json(record.provider));
  data.emplace_back("model", Json(record.model));
  if (record.max_tokens > 0) data.emplace_back("maxTokens", Json(record.max_tokens));
  if (!record.usage.is_null()) data.emplace_back("usage", record.usage);
  return Json(std::move(data));
}

Json BuildCheckpointMessageData(const JsonArray& framed_summary,
                                const std::string& compaction_id,
                                const std::string& source_command_id) {
  // types.ts:369-381：data 本体就是 message（surface.ts:132-134）。
  JsonObject message;
  message.emplace_back("id", Json(std::string("msg-") + RandomUuidV4()));
  message.emplace_back("role", Json(std::string("user")));
  message.emplace_back("content", Json(framed_summary));
  {
    // checkpoint source（dsh-compaction/src/checkpoint.ts:33-42）。
    JsonObject source;
    source.emplace_back("kind", Json(std::string("compact-checkpoint")));
    source.emplace_back("compactionId", Json(compaction_id));
    if (!source_command_id.empty()) {
      source.emplace_back("sourceCommandId", Json(source_command_id));
    }
    message.emplace_back("source", Json(std::move(source)));
  }
  return Json(std::move(message));
}

PendingSessionEvent BuildCompactionReplaceEvent(const Json& checkpoint_message_data,
                                                std::int64_t start_seq,
                                                std::int64_t end_seq,
                                                std::int64_t start_event_seq,
                                                std::int64_t summary_event_seq,
                                                const std::vector<std::int64_t>& shadowed_seqs) {
  PendingSessionEvent event;
  event.type = "user/message";
  event.data = checkpoint_message_data;
  {
    // region.ts:507：surfaceOp 是**位置区间**，不是数值区间。
    JsonObject op;
    op.emplace_back("op", Json(std::string("replace")));
    op.emplace_back("startSeq", Json(start_seq));
    op.emplace_back("endSeq", Json(end_seq));
    event.surface_op = Json(std::move(op));
  }
  {
    // region.ts:508：start 事件 seq + summary 事件 seq + 全部被遮蔽节点，按此顺序。
    JsonArray cites;
    cites.reserve(shadowed_seqs.size() + 2);
    cites.push_back(Json(start_event_seq));
    cites.push_back(Json(summary_event_seq));
    for (const std::int64_t seq : shadowed_seqs) cites.push_back(Json(seq));
    event.source_event_seqs = Json(std::move(cites));
  }
  return event;
}

Status AssertSummarySmaller(const JsonArray& framed_summary, double shadowed_route_tokens) {
  // region.ts:410-417：checkpoint 是纯文本，它的固定启发式价**就是**它的请求价；
  // 与区间的请求价比较才回答「替换是否真的降低下一次请求的压力」。
  Json message(JsonObject{});
  message["role"] = Json(std::string("user"));
  message["content"] = Json(framed_summary);
  const double framed_tokens = EstimateMessageTokens(message);
  if (framed_tokens >= shadowed_route_tokens) {
    // region.ts:419-421，错误文本逐字照抄。
    return Status::Error(
        ErrorCode::kArgumentsInvalid,
        "summary is not smaller than the shadowed content (" +
            Json(framed_tokens).dump() + " estimated framed tokens >= " +
            Json(shadowed_route_tokens).dump() + ")");
  }
  return Status();
}
// ------------------------------------------------- 摘要终止原因（summarizer.ts:196-211）

namespace {

/// 判定一次摘要调用是否被 token 上限截断。
///
/// 原版 summarizer.ts:196-211 finishError 的 max-tokens 分支（逐字）：
/// ```
///   case 'max-tokens': {
///     const error = new Error('summarization truncated at the token cap (incomplete checkpoint)')
///     error.code = 'MAX_TOKENS'
///     return error
///   }
/// ```
/// 也就是：**被截断的摘要是硬失败**，不进摘要标准化流程、不落盘。
/// 与「蠁马但非空的摘要」形成对照（同文件 :169-171 拒空文本）：两者都是
/// 「摘要不完整」，必须一样拒掉 —— 偏偏前者在本内核改动前不可检测。
///
/// 什么算「被截断」（取值从 dsh/llm/openai.h 的 LlmFinishReason）：
///   * "max-tokens"           -> 就是它，硬失败；
///   * 空串 / "unknown"      -> 不知道为何停下，不能当正常结束；
///                              原版在这种情况下根本拿不到流（pi-ai
///                              openai-completions.js:491-493 会推 error 终态：
///                              "Stream ended without finish_reason"），所以「没信号」
///                              不能被当成「正常」。
///   * "stop" / "tool-calls"  -> 可用（tool-calls 已由上游拒掉，见接线层）。
/// @returns 空 Status 表示可以继续；否则就是要上报的硬失败。
Status AssertSummaryNotTruncated(const std::string& finish_reason) {
  // 错误码选择的口径（为什么不是原版那个 MAX_TOKENS）：
  //   * 原版 summarizer.ts:204-206 造的是**裸 Error**，只挂了一个自定义
  //     `code = 'MAX_TOKENS'`；那个码不在 LLM_FAILURE_CODES
  //     （dsh-llm/src/error.ts:17-71）里，也从来没有任何消费者读它
  //     —— 它只是为了让错误可辨识，不参与重试决策。
  //   * 因此比照的是「不进重试选项」这一点：选 kLlmInvalidResponse
  //     （INVALID_RESPONSE，无 retryChoice），而不选 MALFORMED_RESPONSE
  //     （error.ts:48 带 retryChoice:true，会被重试策略当成可选重试）。
  //     重试已由上层 CompactionDeps::recover 瀑布负责（region.ts:405），
  //     不能在这里另外开一条隐式重试。
  if (finish_reason.empty() || finish_reason == "unknown") {
    // 原版从来不会在「没有结束原因」的流上继续（pi-ai
    // openai-completions.js:491-493 推 error 终态）。摘要场景对此特别
    // 敏感：一个不知道怎么结束的输出可能就是截断。
    return Status::Error(
        ErrorCode::kLlmInvalidResponse,
        "summarization ended without a finish reason (cannot prove the checkpoint is complete)");
  }
  if (finish_reason == "max-tokens") {
    // summarizer.ts:204 的文本逐字（含括号内的解释）。
    return Status::Error(
        ErrorCode::kLlmInvalidResponse,
        "summarization truncated at the token cap (incomplete checkpoint)");
  }
  return Status();
}

}  // namespace

// ---------------------------------------------------------- 事务驱动（region.ts:173）

namespace {

/// 事务失败：原版用异常把失败带到 catch 块，这里用返回值 + 出参。
struct TransactionFailure {
  Status status;
  /// 失败发生时处于哪个阶段（原版 TransactionFailure.stage）。
  bool at_commit = false;
  bool cancelled = false;
  bool changed = false;
};

/// 原版 SurfaceChangedError 的等价标记（region.ts:77）。
Status ChangedError(const std::string& message) {
  return Status::Error(ErrorCode::kArgumentsInvalid, message);
}

/// 手动路径的失败分类（region.ts:279-299 throwManualFailure），文本逐字照抄。
Status ClassifyManualFailure(const TransactionFailure& failure, CompactFailure* out) {
  if (failure.cancelled) {
    if (out != nullptr) *out = CompactFailure::kCancelled;
    return Status::Error(ErrorCode::kArgumentsInvalid, "manual compaction was cancelled");
  }
  if (failure.at_commit) {
    if (out != nullptr) *out = CompactFailure::kCommit;
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "manual compaction did not commit cleanly");
  }
  if (failure.changed) {
    if (out != nullptr) *out = CompactFailure::kChanged;
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "the compacted history changed during manual compaction");
  }
  if (out != nullptr) *out = CompactFailure::kSummary;
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "manual compaction could not produce a smaller summary");
}

/// 读日志并折叠 surface + 计价（prepareCompaction 的前半，region.ts:360-384）。
struct PreparedSnapshot {
  std::vector<Json> events;
  SurfaceFoldResult surface;
  TokenMeasurement measurement;
};

Status PrepareSnapshot(const CompactionDeps& deps, PreparedSnapshot* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  PreparedSnapshot snapshot;
  const Status read = deps.read_events(&snapshot.events);
  if (!read.ok()) return read;
  // 严格折叠：压缩是**写**路径，一条非法 replace 就该拒绝压缩（读侧才降级）。
  const Status folded =
      FoldSurface(snapshot.events, SurfaceFoldOptions{false, false}, &snapshot.surface);
  if (!folded.ok()) return folded;
  const Status measured =
      MeasureSurface(snapshot.events, snapshot.surface, nullptr, &snapshot.measurement);
  if (!measured.ok()) return measured;
  *out = std::move(snapshot);
  return Status();
}

/// 选中区间在当前快照里的计价快照（prepareCompaction，region.ts:360-384）。
struct PreparedCompaction {
  SurfaceSelection selection;
  /// 被遮蔽区间的启发式价之和（原版 shadowedTokenCount，阴影价协议用这一轨）。
  double shadowed_token_count = 0;
  /// 被遮蔽区间的请求价之和（原版 shadowedRouteTokenCount，收缩校验用这一轨）。
  double shadowed_route_token_count = 0;
  /// span 内逐节点请求价（按表面顺序）。**只给 kSelectedSpan 口径用**
  /// （region.ts:464-467 比的是 selectedNodes 的切片），不要拿它当整表。
  std::vector<double> node_tokens;
  /// 快照时的**整张**计价节点表（原版 prepared.measurement.nodes，region.ts:43）。
  /// kWholeSurface 口径要比的正是它：整表长度 + 逐节点 {seq, tokens, heuristicTokens}
  /// 深等（region.ts:437 isDeepStrictEqual(current.nodes, prepared.measurement.nodes)）。
  /// 必须单独存整表：span 内的 node_tokens 既说不出「表有多长」，
  /// 也说不出「保留尾有没有变」，用它去跟整表长度比就是本次修的缺陷。
  std::vector<TokenMeasurement::Node> surface_nodes;
  JsonArray messages;
  /// 最新 request/header 的 tools 声明（可能为空；摘要调用复用它是为了前缀缓存）。
  Json tools;
  bool has_tools = false;
};

/// 从快照里摘下选中区间的计价与回放输入。
Status PrepareCompaction(const CompactionDeps& deps, const SurfaceSelection& selection,
                         PreparedCompaction* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  PreparedSnapshot snapshot;
  const Status prepared = PrepareSnapshot(deps, &snapshot);
  if (!prepared.ok()) return prepared;
  PreparedCompaction result;
  result.selection = selection;
  // 整表原样留底：整表面口径的深等比较对象（原版 measurement.nodes）。
  result.surface_nodes = snapshot.measurement.nodes;
  if (selection.end_idx >= snapshot.measurement.nodes.size()) {
    return ChangedError("compaction: selected surface changed before summarization began");
  }
  // region.ts:367-371：选中区间的计价节点必须与 shadowedSeqs 逐个对齐。
  for (std::size_t i = 0; i < selection.shadowed_seqs.size(); ++i) {
    const std::size_t index = selection.start_idx + i;
    if (index >= snapshot.measurement.nodes.size() ||
        snapshot.measurement.nodes[index].seq != selection.shadowed_seqs[i]) {
      return ChangedError("compaction: selected surface changed before summarization began");
    }
    result.shadowed_token_count += snapshot.measurement.nodes[index].heuristic_tokens;
    result.shadowed_route_token_count += snapshot.measurement.nodes[index].tokens;
    result.node_tokens.push_back(snapshot.measurement.nodes[index].tokens);
  }
  // region.ts:548-560：工具声明取最新 request/header（摘要调用是上次请求的真前缀）。
  if (const Json* tools = LatestRequestHeaderTools(snapshot.events); tools != nullptr) {
    result.tools = *tools;
    result.has_tools = true;
  }
  // region.ts:382 + 532-563：回放输入 = 系统头 + 被遮蔽区间消息。
  const Status input = BuildSummarizationMessages(snapshot.events, snapshot.surface.nodes,
                                                  selection.shadowed_seqs, &result.messages);
  if (!input.ok()) return input;
  *out = std::move(result);
  return Status();
}

/// 稳定性复核（region.ts:430-468）。
///
/// 两种口径（见 CompactionStability）：
///   * kWholeSurface：整张节点表与快照深等（自动路径，region.ts:431-440）；
///   * kSelectedSpan：只要求选中 span 仍是同一个、连续、等价价格的替换目标
///     （手动路径，region.ts:442-468）。
/// @param changed 失败是否由「surface 变了」引起（与摘要自身失败区分）。
Status AssertStable(const CompactionDeps& deps, CompactionStability stability,
                    const PreparedCompaction& prepared, bool* changed) {
  if (changed != nullptr) *changed = false;
  PreparedSnapshot snapshot;
  const Status reread = PrepareSnapshot(deps, &snapshot);
  if (!reread.ok()) return reread;
  if (stability == CompactionStability::kWholeSurface) {
    // ---- 口径 A（自动路径，region.ts:430-440 assertWholeSurfaceUnchanged）----
    //
    // 原版判据只有一句（region.ts:436-439）：
    //   const current = dependencies.meter.measure(session)
    //   if (!isDeepStrictEqual(current.nodes, prepared.measurement.nodes)) throw
    // 即「**整张**计价节点表与快照时的那张表逐项深等」：
    //   ① 长度相同 —— 两侧都是**整表**长度，不是 span 长度，也不是 span 末端下标；
    //   ② 每个位置的 TokenSurfaceNode 深等 —— {seq, tokens, heuristicTokens} 全等。
    // 压缩期间只追加 compaction/* 事件（非表面事件，不进 surface），正常情况下
    // 长度与逐项都不变；变了一定是 surface 真的被改了。
    //
    // 以前错在哪：旧代码拿「start_idx + node_tokens.size()」（= span 末端下标）
    // 去和「nodes.size()」（= 整表长度）比。选中区间只要没吃到表尾，
    // 左侧就恒小于右侧，于是**每次**都判 session surface changed，
    // 把真实失败原因（如摘要被截断）盖成一句伪并发修改。
    // 实测：startIdx=1 endIdx=799 nodes=801 -> 1+799=800 != 801 -> 必失败。
    //
    // 与口径 B 的区别：这里**不**重校验区间、不比 shadowedSeqs、不只看 span ——
    // 整张表任何位置（含保留尾）变了都必须拒绝。
    const std::vector<TokenMeasurement::Node>& current = snapshot.measurement.nodes;
    if (current.size() != prepared.surface_nodes.size()) {
      if (changed != nullptr) *changed = true;
      return ChangedError("compaction: session surface changed during summarization");
    }
    for (std::size_t i = 0; i < current.size(); ++i) {
      const TokenMeasurement::Node& before = prepared.surface_nodes[i];
      // isDeepStrictEqual 的等价物：三个字段全等才算同一个节点。
      if (current[i].seq != before.seq || current[i].tokens != before.tokens ||
          current[i].heuristic_tokens != before.heuristic_tokens) {
        if (changed != nullptr) *changed = true;
        return ChangedError("compaction: session surface changed during summarization");
      }
    }
    return Status();
  }
  // ---- 口径 B（手动路径，region.ts:442-468 assertSelectedSpanStable）----
  //
  // 判据是三条，全部只围绕**选中 span**：
  //   ① 区间仍是合法替换目标：validateSurfaceRegion(start, end) 不抛（仍是同一个、
  //      连续、等价的平衡切点）—— 原版文案
  //      "the selected span is no longer a valid replacement target"；
  //   ② 遮蔽 seq 列表逐项相同 —— "the selected span changed during summarization"；
  //   ③ 该区间的计价切片与快照时的 selectedNodes 深等 ——
  //      "the selected span was rewritten during summarization"。
  // 区间外新增的节点**不影响**手动路径（原版注释：Nodes added outside it remain
  // visible and do not invalidate the summary）。
  SurfaceSelection current;
  const Status valid = ValidateSurfaceRegion(snapshot.events, snapshot.surface.nodes,
                                             prepared.selection.start, prepared.selection.end,
                                             &current);
  if (!valid.ok()) {
    if (changed != nullptr) *changed = true;
    return ChangedError("compaction: the selected span is no longer a valid replacement target");
  }
  if (current.shadowed_seqs != prepared.selection.shadowed_seqs) {
    if (changed != nullptr) *changed = true;
    return ChangedError("compaction: the selected span changed during summarization");
  }
  // region.ts:464-467：span 内逐节点价格必须未变。
  for (std::size_t i = 0; i < prepared.node_tokens.size(); ++i) {
    const std::size_t index = current.start_idx + i;
    if (index >= snapshot.measurement.nodes.size() ||
        snapshot.measurement.nodes[index].tokens != prepared.node_tokens[i]) {
      if (changed != nullptr) *changed = true;
      return ChangedError("compaction: the selected span was rewritten during summarization");
    }
  }
  return Status();
}

/// 手动路径把事务失败分类成六类失败码（region.ts:279-299）；自动路径原样返回。
Status ClassifyIfManual(const TransactionFailure& failure, bool manual, CompactFailure* out) {
  if (!manual) {
    if (out != nullptr) *out = CompactFailure::kNone;
    return failure.status;
  }
  return ClassifyManualFailure(failure, out);
}

}  // namespace

Status RunCompactionTransaction(const CompactionDeps& deps, const CompactionRequest& request,
                                CompactionResult* out, CompactFailure* failure) {
  if (failure != nullptr) *failure = CompactFailure::kNone;
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  // 依赖必须齐全：缺 read/append/summarize 是接线 bug，不是「尽量做」。
  if (!deps.read_events || !deps.append || !deps.summarize) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "compaction: read_events / append / summarize must be provided");
  }
  const auto cancelled = [&deps]() { return deps.is_cancelled && deps.is_cancelled(); };
  const bool manual = request.owner == CompactionOwner::kManual;

  // ---- region.ts:182：手动路径在异步之前先查一次取消 ----
  if (manual && cancelled()) {
    if (failure != nullptr) *failure = CompactFailure::kCancelled;
    return Status::Error(ErrorCode::kArgumentsInvalid, "manual compaction was cancelled");
  }

  // ---- region.ts:183-202：校验区间 + 锁 + owner，全部在异步之前同步完成 ----
  SurfaceSelection selection;
  std::optional<int> owner_turn;
  {
    std::vector<Json> events;
    const Status read = deps.read_events(&events);
    if (!read.ok()) return read;
    SurfaceFoldResult surface;
    // 压缩是**写**路径：严格折叠（一条非法 replace 就拒绝压缩）；读侧才降级。
    const Status folded = FoldSurface(events, SurfaceFoldOptions{false, false}, &surface);
    if (!folded.ok()) return folded;
    const Status valid =
        ValidateSurfaceRegion(events, surface.nodes, request.start, request.end, &selection);
    if (!valid.ok()) return valid;

    // region.ts:184-189：锁检查（未闭合 start 且晚于最新 end-seed = live = busy）。
    CompactionEntryState entry;
    const Status inspected = InspectCompactionEntryState(events, &entry);
    if (!inspected.ok()) return inspected;
    const Status inactive = AssertNoActiveCompaction(entry, "compaction");
    if (!inactive.ok()) {
      if (failure != nullptr) *failure = CompactFailure::kBusy;
      return inactive;
    }
    // region.ts:191-202：自动路径必须嵌在一个开着的 turn 里；手动路径要求 turn 已关。
    if (manual) {
      if (entry.open_turn.has_value()) {
        if (failure != nullptr) *failure = CompactFailure::kBusy;
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "manual compaction: the session already has an open turn");
      }
      owner_turn = std::nullopt;
    } else {
      if (!entry.open_turn.has_value()) {
        return Status::Error(
            ErrorCode::kArgumentsInvalid,
            "compactRegion: no open turn — automatic compaction events must be enclosed in a turn");
      }
      owner_turn = entry.open_turn;
    }
  }

  const std::string compaction_id = RandomUuidV4();
  std::int64_t start_event_seq = 0;
  std::int64_t summary_event_seq = 0;
  CompactionResult result;
  result.compaction_id = compaction_id;
  result.source_command_id = request.source_command_id;
  result.shadow_start = selection.start;
  result.shadow_end = selection.end;
  result.shadowed_seqs = selection.shadowed_seqs;

  // ---- region.ts:210 开锁：这是压缩锁；之后任何 yield 都不能再写别的 ----
  {
    PendingSessionEvent start;
    start.type = "compaction/start";
    start.data = BuildCompactionStartData(compaction_id, request.source_command_id, owner_turn);
    const Status appended = deps.append(start, &start_event_seq);
    if (!appended.ok()) {
      // start 都没落下去：没有锁要释放，直接失败。
      if (failure != nullptr) *failure = CompactFailure::kCommit;
      return appended;
    }
    result.start_seq = start_event_seq;
  }

  // 失败必须**恰好一次** compaction/end；end 写失败则故意留孤儿 start（可检测）。
  bool closing = false;
  TransactionFailure txn_failure;
  const auto close_with_error = [&](const Status& cause) {
    if (closing) return;
    closing = true;
    txn_failure.status = cause;
    PendingSessionEvent end;
    end.type = "compaction/end";
    end.data =
        BuildCompactionEndData(compaction_id, request.source_command_id, owner_turn, cause.message());
    std::int64_t end_seq = 0;
    if (!deps.append(end, &end_seq).ok()) {
      // 原版 region.ts:240-251：close 失败时**故意**留孤儿 start，不能假装收尾成功。
      txn_failure.at_commit = true;
      txn_failure.status = Status::Error(
          ErrorCode::kGatewayInternal,
          "compaction: failed to close the compaction bracket; the compaction lock remains "
          "active (orphan compaction/start at seq " +
              std::to_string(start_event_seq) + ")");
      return;
    }
    result.end_seq = end_seq;
  };

  // ---- region.ts:222：计价 + 摘要（异步） ----
  PreparedCompaction prepared;
  {
    const Status prepared_status = PrepareCompaction(deps, selection, &prepared);
    if (!prepared_status.ok()) {
      txn_failure.changed = true;
      close_with_error(prepared_status);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
    result.shadowed_token_count = RoundToInt64(prepared.shadowed_token_count);
  }

  SummaryRecord summary;
  for (;;) {
    if (cancelled()) {
      txn_failure.cancelled = true;
      close_with_error(Status::Error(ErrorCode::kArgumentsInvalid, "compaction was cancelled"));
      return ClassifyIfManual(txn_failure, manual, failure);
    }
    Status status =
        deps.summarize(prepared.messages, prepared.has_tools ? &prepared.tools : nullptr,
                       deps.summary_max_tokens, &summary);
    // 被 token 上限截断的摘要是**硬失败**（summarizer.ts:196-211），当成一次失败
    // 处理：不进「标准化 + 落盘」那一段，而是和「摘要调用失败」走完全相同的一条路。
    //
    // 为什么放在这里而不是接线层：原版的位置就在这里 ——
    // summarizer.ts:163-165 把流吃完、:164 立即算 finishError(assembler.finish)、
    // :165 抛出；抛出点在 summarizeWithLlm 函数内部，而调用它的
    // region.ts:397-408 的 catch 把它当成一次摘要失败处理（稳定性复核 →
    // recover 瀑布 → 上报）。两者必须同路：否则一个可重试的截断会把整次压缩
    // 直接定死，而原版是先重试的。
    if (status.ok()) status = AssertSummaryNotTruncated(summary.finish_reason);
    if (status.ok()) break;
    // 原版 region.ts:402-408：摘要失败先做稳定性复核，再走 recover 瀑布；
    // 没有 recover（S2 口径）或 recover 返回 false -> 如实上报。
    bool changed = false;
    const Status stable = AssertStable(deps, request.stability, prepared, &changed);
    if (!stable.ok()) {
      txn_failure.changed = changed;
      close_with_error(stable);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
    if (!deps.recover || !deps.recover(status.message(), prepared.selection.shadowed_seqs)) {
      close_with_error(status);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
    // recover 声称已落一条持久决定：重新取段计价再试（原版 region.ts:406-408）。
    const Status reprepared = PrepareCompaction(deps, selection, &prepared);
    if (!reprepared.ok()) {
      txn_failure.changed = true;
      close_with_error(reprepared);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
  }

  // ---- region.ts:232：手动路径在异步之后再查一次取消 ----
  if (manual && cancelled()) {
    txn_failure.cancelled = true;
    close_with_error(Status::Error(ErrorCode::kArgumentsInvalid, "manual compaction was cancelled"));
    return ClassifyIfManual(txn_failure, manual, failure);
  }

  // ---- region.ts:233 稳定性复核（摘要回来后、落盘之前）----
  {
    bool changed = false;
    const Status stable = AssertStable(deps, request.stability, prepared, &changed);
    if (!stable.ok()) {
      txn_failure.changed = changed;
      close_with_error(stable);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
  }

  // ---- region.ts:410-422 收缩校验 ----
  const JsonArray framed = FrameSummary(summary.summary);
  {
    const Status smaller = AssertSummarySmaller(framed, prepared.shadowed_route_token_count);
    if (!smaller.ok()) {
      close_with_error(smaller);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
  }

  // ---- region.ts:471-522：summary 与 replace 之间不让出 ----
  {
    PendingSessionEvent summary_event;
    summary_event.type = "compaction/summary";
    summary_event.data = BuildCompactionSummaryData(
        compaction_id, request.source_command_id, summary, prepared.selection,
        result.shadowed_token_count);
    const Status appended = deps.append(summary_event, &summary_event_seq);
    if (!appended.ok()) {
      txn_failure.at_commit = true;
      close_with_error(appended);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
    result.summary_seq = summary_event_seq;
  }
  {
    const Json checkpoint =
        BuildCheckpointMessageData(framed, compaction_id, request.source_command_id);
    PendingSessionEvent replace = BuildCompactionReplaceEvent(
        checkpoint, selection.start, selection.end, start_event_seq, summary_event_seq,
        selection.shadowed_seqs);
    std::int64_t replace_seq = 0;
    const Status appended = deps.append(replace, &replace_seq);
    if (!appended.ok()) {
      txn_failure.at_commit = true;
      close_with_error(appended);
      return ClassifyIfManual(txn_failure, manual, failure);
    }
  }

  // ---- region.ts:236-239 关锁：恰好一次 ----
  {
    PendingSessionEvent end;
    end.type = "compaction/end";
    end.data =
        BuildCompactionEndData(compaction_id, request.source_command_id, owner_turn, std::string());
    std::int64_t end_seq = 0;
    const Status appended = deps.append(end, &end_seq);
    if (!appended.ok()) {
      // 与 close_with_error 同一口径：end 写不下去 -> 故意留孤儿 start。
      if (failure != nullptr) *failure = manual ? CompactFailure::kCommit : CompactFailure::kNone;
      return Status::Error(
          ErrorCode::kGatewayInternal,
          "compaction: failed to close the compaction bracket; the compaction lock remains "
          "active (orphan compaction/start at seq " +
              std::to_string(start_event_seq) + ")");
    }
    result.end_seq = end_seq;
  }

  // ---- region.ts:253-272 手动路径的持久化点 ----
  if (manual && deps.flush) {
    const Status flushed = deps.flush();
    if (!flushed.ok()) {
      if (failure != nullptr) *failure = CompactFailure::kPersistence;
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "manual compaction durability checkpoint failed");
    }
  }

  result.summary = summary.summary;
  *out = std::move(result);
  return Status();
}

}  // namespace dsh
