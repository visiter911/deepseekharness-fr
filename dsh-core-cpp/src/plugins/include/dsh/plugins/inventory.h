// SPDX-License-Identifier: Apache-2.0
// src/plugins/include/dsh/plugins/inventory.h —— 插件清单（plugin-inventory/list）。
//
// 设计约束：
//   * 本实现没有动态加载，清单是一张静态能力表；「插件」在 wire 上的含义
//     变成「这组端点是否真的注册上了」，因此 enabled / fiberPhase 都由
//     端点探测推导，而不是配置文件读出来的；
//   * 端点名只用来判定就绪状态，绝不进 JSON：客户端看的是 enabled，
//     暴露内部路由名等于把装配细节变成协议；
//   * 形状照抄 docs/SETTINGS-SCHEDULE-CONTRACT.md §2，managementAvailable
//     恒 false（没有加载器可管理），也不提供 agentPresets 键。
#pragma once

#include <functional>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh::plugins {

/// 清单里的一条插件条目。字段与 wire 的 entry 一一对应。
struct Entry {
  std::string entry_id;    ///< wire: entryId，同时也是排序键
  std::string module_name; ///< wire: moduleName，如 '@deepseek-ai/dsh-schedule'
  std::string title;       ///< wire: meta.title
  std::string description; ///< wire: meta.description
  bool enabled = true;     ///< 全部端点都注册才算 true
  std::string fiber_phase; ///< wire: fiberPhase，active / pending / failed
  std::string diagnostic;  ///< wire: diagnostic（可选），缺失端点说明

  /// 序列化为 wire 形状的对象；diagnostic 为空时不输出该键。
  Json ToJson() const;
};

/// 判定「端点是否已注册」的探针。
/// 用回调而不是 Router 引用，是为了让清单模块不依赖装配层，可单独编译测试。
struct EndpointContext {
  std::function<bool(std::string_view)> has_endpoint;
  /// 可选：读 manifest 覆盖（plugins.json 里的 title/description/enabled）。
  /// 有了它，「插件页」改标题/描述无需重编译，热更新只需改文件 + 重启流。
  std::function<bool(std::string_view, Entry*)> read_override;
};

/// plugin-inventory/list 端点。
/// @param args 忽略（无参数）。
/// @param value 成功时写入 {managementAvailable:false, entries:[...]}。
/// @param user 必须指向 EndpointContext；为空则视作「一个端点都没注册」。
/// @returns 恒成功；本端点没有可失败的输入。
Status PluginInventoryList(const Json& args, Json* value, void* user);

/// 按静态能力表推导全部条目，结果按 entry_id 字典序升序。
std::vector<Entry> DescribeCapabilities(const EndpointContext& ctx);

}  // namespace dsh::plugins
