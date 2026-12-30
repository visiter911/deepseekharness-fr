// SPDX-License-Identifier: Apache-2.0
// src/plugins/inventory.cc —— 静态能力表 + 端点探测推导清单。
//
// 关键取舍：没有动态加载形插件，所以「安装/启用/停用」这套 management 语义
// 无法成立（managementAvailable 恒 false）。能如实告诉客户端的只有一件事：
// 这张能力表里的端点是否都装配上了。于是 enabled 与 fiberPhase 全部由
// 实际注册状态推导，避免出现「清单说支持、调用却 404」的假象。

#include "dsh/plugins/inventory.h"

#include <algorithm>
#include <string>
#include <utility>
#include <vector>

namespace dsh::plugins {
namespace {

// 一行静态能力：entry 的元数据 + 它负责的端点。
// 端点顺序即诊断里的报告顺序（按客户端使用频率排，便于读）。
struct CatalogRow {
  std::string_view entry_id;
  std::string_view module_name;
  std::string_view title;
  std::string_view description;
  std::vector<std::string_view> endpoints;
};

// 函数内静态：避免跨编译单元的静态初始化顺序问题，也保证只建一次。
const std::vector<CatalogRow>& Catalog() {
  static const std::vector<CatalogRow> rows = {
      {"session-controller",
       "@deepseek-ai/dsh-api-session-controller",
       "会话控制",
       "会话的创建、消息读取、发送与取消",
       {"session/list", "session/create", "session/messages", "session/prompt",
        "session/cancel", "session/updateQueue", "session/resumeQueue"}},
      {"session-model",
       "@deepseek-ai/dsh-client-ui-model-selection",
       "模型选择",
       "模型目录与当前模型切换",
       {"models/catalog", "models/initializeDefaultModel", "session/modelCatalog",
        "session/selectModel", "models/fetch"}},  // rc2：目录移到 models 命名空间，旧名保留
      {"workspace-controller",
       "@deepseek-ai/dsh-api-workspace-controller",
       "工作区",
       "工作区的创建、列表、置顶与归档",
       {"workspace/create", "workspace/list", "workspace/pinSession",
        "workspace/unpinSession", "workspace/archiveSession",
        "workspace/unarchiveSession"}},
      {"directory-picker",
       "@deepseek-ai/dsh-host-directory-picker-browse",
       "目录浏览",
       "服务端目录浏览（选择工作区目录）",
       {"directoryPicker/list"}},
      {"remote-events",
       "@deepseek-ai/dsh-api-remotes",
       "交互事件（问答与审批）",
       "问答与审批的回执投递",
       {"$events/result", "userQuestions/answer"}},
      {"settings-controller",
       "@deepseek-ai/dsh-api-settings-controller",
       "设置",
       "设置描述与写回",
       {"settings/describe", "settings/update", "settings/replace",
        "settings/mutate"}},
      {"schedule",
       "@deepseek-ai/dsh-schedule",
       "自动化任务",
       "定时任务的分页查询、创建与编辑",
       {"schedule/deliveryLimits", "schedule/create", "schedule/list",
        "schedule/catalog", "schedule/view", "schedule/edit"}},
      {"goal",
       "@deepseek-ai/dsh-goal",
       "目标",
       "会话长期目标的查看、创建、编辑、暂停、恢复与清除",
       {"goals/get", "goals/create", "goals/edit", "goals/pause",
        "goals/resume", "goals/clear"}},
      {"jobs",
       "@deepseek-ai/dsh-api-job-controller",
       "后台作业",
       "后台作业清单与人工终止",
       {"job/list", "job/kill"}},
      {"message-feedback",
       "@deepseek-ai/dsh-message-feedback",
       "消息反馈",
       "对模型回答的点赞/点踩与原因采集",
       {"messageFeedback/list", "messageFeedback/put",
        "messageFeedback/delete"}},
      {"session-ops",
       "@deepseek-ai/dsh-api-session-ops",
       "会话操作",
       "会话的重命名、归档、搜索与分支",
       {"session/rename", "session/archive", "session/unarchive",
        "session/search", "session/fork"}},
      {"commands",
       "@deepseek-ai/dsh-interaction-commands",
       "斜杠命令",
       "输入框 / 触发的命令目录与执行",
       {"commands/list", "commands/execute"}},
      {"plugin-inventory",
       "@deepseek-ai/dsh-host-plugin-inventory",
       "插件清单",
       "当前可用的宿主能力清单",
       {"plugin-inventory/list", "plugin-manager/setEnabled",
        "plugin-manager/reload", "plugin-manager/setMeta"}},
  };
  return rows;
}

// 拼接缺失端点，形如 "missing endpoints: a, b"。
// 只给英文短句：diagnostic 会进 wire，跨语言客户端不该依赖本地化文案。
std::string BuildDiagnostic(const std::vector<std::string_view>& missing) {
  std::string text = "missing endpoints: ";
  for (std::size_t i = 0; i < missing.size(); ++i) {
    if (i != 0) text += ", ";
    text += missing[i];
  }
  return text;
}

}  // namespace

Json Entry::ToJson() const {
  JsonObject meta;
  meta.reserve(2);
  meta.emplace_back("title", Json(title));
  meta.emplace_back("description", Json(description));

  JsonObject object;
  object.reserve(6);
  object.emplace_back("entryId", Json(entry_id));
  object.emplace_back("moduleName", Json(module_name));
  object.emplace_back("meta", Json(std::move(meta)));
  object.emplace_back("enabled", Json(enabled));
  object.emplace_back("fiberPhase", Json(fiber_phase));
  // 空 diagnostic 直接不写键：契约里它是可选字段，空串会让客户端画出空提示。
  if (!diagnostic.empty()) object.emplace_back("diagnostic", Json(diagnostic));
  return Json(std::move(object));
}

std::vector<Entry> DescribeCapabilities(const EndpointContext& ctx) {
  std::vector<Entry> entries;
  entries.reserve(Catalog().size());

  for (const CatalogRow& row : Catalog()) {
    std::size_t present = 0;
    std::vector<std::string_view> missing;
    for (const std::string_view endpoint : row.endpoints) {
      // 探针缺失时按「未注册」处理：宁可报未就绪，也不要谎报可用。
      const bool registered = ctx.has_endpoint ? ctx.has_endpoint(endpoint) : false;
      if (registered) {
        ++present;
      } else {
        missing.push_back(endpoint);
      }
    }

    Entry entry;
    entry.entry_id = std::string(row.entry_id);
    entry.module_name = std::string(row.module_name);
    entry.title = std::string(row.title);
    entry.description = std::string(row.description);
    entry.enabled = missing.empty();
    if (entry.enabled) {
      entry.fiber_phase = "active";
    } else if (present == 0) {
      // 一个都没注册：整条插件起不来，与「部分就绪」在客户端是两种展示。
      entry.fiber_phase = "failed";
    } else {
      entry.fiber_phase = "pending";
      entry.diagnostic = BuildDiagnostic(missing);
    }
    // manifest 覆盖：让「插件页」能改标题/描述/默认启用态而不必重编译。
    // 这是热更新的一部分——编译期静态表只是兜底默认值。
    if (ctx.read_override) {
      Entry patch = entry;
      if (ctx.read_override(row.entry_id, &patch)) {
        if (!patch.title.empty()) entry.title = patch.title;
        if (!patch.description.empty()) entry.description = patch.description;
      }
    }
    entries.push_back(std::move(entry));
  }

  std::sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
    return a.entry_id < b.entry_id;
  });
  return entries;
}

Status PluginInventoryList(const Json& args, Json* value, void* user) {
  (void)args;  // 无参数，多给的键由路由层忽略
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin-inventory/list needs an output slot");
  }
  const EndpointContext empty_ctx{};
  const EndpointContext& ctx =
      user != nullptr ? *static_cast<const EndpointContext*>(user) : empty_ctx;

  JsonArray items;
  for (Entry& entry : DescribeCapabilities(ctx)) {
    items.push_back(entry.ToJson());
  }

  JsonObject out;
  out.reserve(2);
  // 没有加载器/安装器可管理，这个键恒 false；不给 agentPresets（本实现不提供）。
  out.emplace_back("managementAvailable", Json(false));
  out.emplace_back("entries", Json(std::move(items)));
  *value = Json(std::move(out));
  return Status();
}

}  // namespace dsh::plugins
