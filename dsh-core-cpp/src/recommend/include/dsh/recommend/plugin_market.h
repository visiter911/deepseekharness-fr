// SPDX-License-Identifier: Apache-2.0
// src/recommend/include/dsh/recommend/plugin_market.h —— 插件市场索引服务 + 推荐空态。
//
// 原版服务面（逐条对照，端点名逐字照抄）：
//   * @deepseek-ai/dsh-plugin-market/src/index.ts:108-520 的 pluginMarket 服务，
//     四个 @Remote 方法（见 lib/typert.host.js:196-393 的方法表）：
//       pluginMarket/listIndexes       (index.ts:179-190)
//       pluginMarket/setIndexes        (index.ts:200-215)
//       pluginMarket/search            (index.ts:228-252)
//       pluginMarket/readEntryDetail   (index.ts:285-314)
//     **entry()（index.ts:263-266）不是 @Remote**，它是进程内方法（只被
//     plugin_market 工具的 list_versions 用），所以本内核不开对应端点。
//   * @deepseek-ai/dsh-plugin-recommendations/src/index.ts:87-98 的
//     pluginRecommendations/describe（唯一的 @Remote）：
//       describe(agent, callId) -> RecommendationDetails
//
// **本任务最关键的一条判断**：
//   这两个服务都不是「DeepSeek 公司云服务客户端」。原版 pluginMarket 的索引来源
//   就是用户自己在设置里填的 URL —— Config.indexes 是 volatile 字符串数组，
//   默认 []（index.ts:112），代码里**没有任何**预置官方索引；recommendations
//   更是纯本地的（读本机 pluginManager 的 bundle 清单 + 会话里的 actionCards
//   卡片记录）。所以本内核的正确做法不是「造一个替代云服务」，而是：
//     * 索引来源完全来自设置层 plugin-market.indexes（用户自己填）；
//     * 不配置 => listIndexes 回空数组、search 对非配置 URL 回 unknown-index。
//   这正是原版行为，内核里**没有硬编码任何 URL**。
//
// creation-recommendations（创作页卡片）原版**一个 @Remote 都没有**
// （src 里 @Remote 命中 0，见报告）。它的数据全靠 actionCards 的卡片记录 +
// subagent + pluginManager 三者，本内核三者都没有。按「原版没有的东西绝不
// 加」的硬约束，本模块**不**为它开端点；理由写在报告里。
#pragma once

#include <functional>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace settings {
class SettingsStore;
}  // namespace settings
}  // namespace dsh

namespace dsh::recommend {

/// 原版 plugin-market 的 wire 错误码（dsh-plugin-market/src/types.ts:11-30）。
/// 逐字照抄；实际落点是 error.details.code（ErrorCode 是公共头，不能加新值）。
inline constexpr char kPluginMarketInvalidIndexUrl[] = "plugin-market/invalid-index-url";
inline constexpr char kPluginMarketUnknownIndex[] = "plugin-market/unknown-index";
inline constexpr char kPluginMarketFetchFailed[] = "plugin-market/fetch-failed";
inline constexpr char kPluginMarketInvalidIndex[] = "plugin-market/invalid-index";
inline constexpr char kPluginMarketInvalidQuery[] = "plugin-market/invalid-query";
inline constexpr char kPluginMarketSettingsUnavailable[] =
    "plugin-market/settings-unavailable";
inline constexpr char kPluginMarketDetailUnavailable[] =
    "plugin-market/detail-unavailable";

/// 一条「本机已装插件」投影。
///
/// 原版对应物是 pluginManager.listBundles() 的 BundleInfo（
/// dsh-plugin-manager/src/types.ts:73+），字段远不止这些；本内核只取
/// market 视图真正用到的 name/version 两个（其余如 official / optional /
/// availability / readOnlyReason / error 在内核里没有对应概念，见 README
/// 的偏离清单）。
struct InstalledBundle {
  std::string name;     ///< package.json name（= bundle.name）
  std::string version;  ///< 已安装版本；空表示清单里没记版本
  bool installed = true;///< 是否已安装（内核恒 true，预留给 provided 语义）
};

/// 端点上下文（与 plugins::EndpointContext / settings::EndpointContext 同形）。
///
/// 为什么用回调而不是直接拿 Engine*：market 服务只需要「设置 + 已装清单」
/// 两样东西，用回调让它不依赖装配层，可以被探针单独驱动。
struct EndpointContext {
  /// 设置存储（可为 nullptr：此时索引来源恒空，listIndexes 仍回 []）。
  const settings::SettingsStore* store = nullptr;
  /// 本机已装插件清单（原版 pluginManager.listBundles 的等价物）。
  /// 为空回调表示「一个都没有」，installation 恒 not-installed。
  ///
  /// 为什么是回调而不是直接 include pluginhost：recommend 模块要能被探针单编，
  /// 不带 QuickJS / 插件宿主那条重依赖链。装配层（core/endpoints.cc）注入。
  std::function<void(std::vector<InstalledBundle>*)> list_installed;
};

/// 原版 pluginMarket/listIndexes（index.ts:179-190）。
/// args：无参数（扁平 {}）。value：[{url, title?, description?, error?}]。
Status PluginMarketListIndexes(const Json& args, Json* value, void* user);

/// 原版 pluginMarket/setIndexes（index.ts:200-215）。
/// args：扁平 {urls: string[]}。value：void（本内核回 {}）。
Status PluginMarketSetIndexes(const Json& args, Json* value, void* user);

/// 原版 pluginMarket/search（index.ts:228-252）。
/// args：扁平 {url, query: MarketQuery}。value：MarketSearchResult。
Status PluginMarketSearch(const Json& args, Json* value, void* user);

/// 原版 pluginMarket/readEntryDetail（index.ts:285-314）。
/// 本内核不支持：详情文档要从 npm CDN 或 Git 部分克隆里读，手机内核两者都没有。
/// 如实回 details.reason = "git-unavailable"（原版 DetailFailureReason 的取值）。
Status PluginMarketReadEntryDetail(const Json& args, Json* value, void* user);

/// 原版 pluginRecommendations/describe（plugin-recommendations/src/index.ts:87-98）。
/// args：扁平 {agentId, callId}（agent 是 scope lookup，wire 名 agentId）。
/// value：RecommendationDetails —— available{title,description,enabled} 或
///        refused{reason}。
Status PluginRecommendationDescribe(const Json& args, Json* value, void* user);

}  // namespace dsh::recommend
