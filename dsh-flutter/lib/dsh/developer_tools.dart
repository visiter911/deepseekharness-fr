/// 原版「开发者工具偏好」与 agent-preset 的过滤判据。
///
/// 逐条照抄两处原版源码（本文件不引入任何本仓自创概念）：
///
/// 1. 偏好本身：`dsh-client-ui-settings/src/developer-tools-settings.ts`
///    - :5  `DEVELOPER_TOOLS_NAMESPACE = 'ui-settings'`
///    - :8-11 `DeveloperToolsSettings { enabled: boolean }`
///    - :14-16 `enabled: z.boolean().default(true)` —— **新装/缺值都是 true**
///      （注释原文：「New installations and missing values enable the full interface.」）
///
/// 2. 过滤判据：`dsh-client-ui-agent-preset/src/client/settings-store.ts:53-55`
///    `requiresCodingTools(preset) = isBuiltInPreset(preset) && (id === 'ptc' || id === 'minimal')`
///    其中 `isBuiltInPreset`（`dsh-agent-preset-registry/src/display.ts:53-55`）=
///    「**没有发布 name** 且 id 在本插件认识的四个内置 id 里」。发布了自己的
///    name 的自定义预设一律不算内置，因而永远需要（即永远不被隐藏）——
///    这正是原版 :54 那条 `preset.name === undefined` 的作用。
///
/// 3. 消费点（两处，判据相同）：
///    - 新任务胶囊 `ui-agent-preset/src/client/AgentPresetSeat.tsx:105-108`
///      `state.options.filter(option => developerTools || !requiresCodingTools(option))`
///    - 设置页卡片列表 `ui-agent-preset/src/client/AgentPresetSection.tsx:106-107`
///      `state.rows.filter(row => isBuiltInPreset(row) === builtIn && (developerTools || !requiresCodingTools(row)))`
///
/// 原版还把「偏好一变就收起已打开的菜单」写进了 effect
/// （`ui-agent-preset/src/client/AgentPresetSeat.tsx:110-112`），本仓菜单没有常驻打开态，无需等价物。
library;

/// 偏好所在的设置命名空间（`ui-agent-preset/src/client/developer-tools-settings.ts:5`）。
const String developerToolsNamespace = 'ui-settings';

/// 偏好字段名（`ui-agent-preset/src/client/developer-tools-settings.ts:10`）。
const String developerToolsEnabledKey = 'enabled';

/// 缺省值：**true**（`ui-agent-preset/src/client/developer-tools-settings.ts:14-16` 的 schema 默认）。
///
/// 注意本内核把同一字段的默认值写成了 `false`
/// （`dsh-core-cpp/src/settings/endpoints.cc:381-384`），比原版更「该隐藏」。
/// 但那是**服务端已落库的默认值**，客户端读到的就是一个真实的 `false`；
/// 客户端这份常量只用于「字段/命名空间根本读不到」时回落到原版 schema 默认，
/// 两者不冲突：读得到就用读到的值。
const bool developerToolsDefaultEnabled = true;

/// 原版认识的四个内置预设 id（`display.ts:40-45` 的 `BUILT_IN_PRESET_KEYS`）。
const Set<String> builtInAgentPresetIds = <String>{
  'standard',
  'ptc',
  'minimal',
  'cordis',
};

/// 原版 `isBuiltInPreset`（preset/agent-preset-registry/src/display.ts:30-32）。
///
/// @param id 预设 id
/// @param hasPublishedName 该预设是否自己发布了 name；发布了的就不是内置
/// @returns 仅当「无发布 name 且 id 属内置四档」时为 true
bool isBuiltInPresetId(String id, {bool hasPublishedName = false}) =>
    !hasPublishedName && builtInAgentPresetIds.contains(id);

/// 原版 `requiresCodingTools`（`settings-store.ts:53-55`）。
///
/// @param id 预设 id
/// @param hasPublishedName 该预设是否自己发布了 name
/// @returns 仅内置 `ptc` 与 `minimal` 需要「开发者工具」偏好
bool requiresCodingTools(String id, {bool hasPublishedName = false}) =>
    isBuiltInPresetId(id, hasPublishedName: hasPublishedName) &&
    (id == 'ptc' || id == 'minimal');

/// 原版两处消费点共用的过滤：偏好关闭时隐藏需要 Coding Tools 的预设。
///
/// @param ids 候选预设 id（保持原顺序）
/// @param developerTools `ui-settings.enabled` 的当前值
/// @returns 允许出现在菜单/卡片列表里的 id
List<String> visibleAgentPresetIds(
  List<String> ids, {
  required bool developerTools,
}) =>
    ids
        .where((String id) => developerTools || !requiresCodingTools(id))
        .toList(growable: false);