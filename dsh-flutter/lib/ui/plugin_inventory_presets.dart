/// 「会话插件」组的纯数据与投影：由 Agent 预设按会话组成的插件行。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 快照形状：PluginInventorySnapshot 带 agentPresets?: AgentPresetGroup[]，
///     每组 { id, isDefault, broken?, rows: AgentPresetRow[] }，行带
///     { moduleName, entryId, enabled, fiberPhase, condition?, meta? } ——
///     dsh-client-ui-settings-plugin-inventory/src/client/PluginInventorySettingsTab.tsx:18-20
///     （由 PluginInventorySnapshot 取出的三类别名）。
///   * 组头切换器没有显式选择时选「默认预设，否则第一个」—— 同文件 :110-113（fallbackPreset）。
///   * 切换器里一项怎么读：加载失败加「（加载失败）」、默认加「（默认）」—— :115-121（presetLabel）
///     配 locales.ts:19-20（presetOptionDefault / presetOptionBroken）。
///   * 按模块名建「预设 → 该模块被哪几档预设启用」的映射 —— :281-293（enabledIn）。
///   * 其它预设里的匹配数与跳转 —— :309-313、:530-544（matchesInOtherPresets）。
///   * 默认折叠状态：预设组默认展开、全局组默认折叠，搜索期间两边都展开 —— :315-317。
///   * 「没有任何匹配」：搜索中、全局 0 条、选中的预设 0 条、其它预设也没有 —— :318-319。
///
/// 数据面状态：内核 plugin-inventory/list 的回包**只有** {managementAvailable, entries}，
/// 没有 agentPresets —— dsh-core-cpp/src/plugins/inventory.cc:204-208（:206 注释「不给 agentPresets」）。
/// 所以本文件只能把「内核真给了 agentPresets 时」的投影做好；没有数据时
/// [PluginInventorySnapshot.presets] 为空，整组不渲染（与原版 presets 为空即不渲染同口径，TSX:278-279）。
library;

import 'package:material_ui/material_ui.dart';

/// LocalizedText：纯字符串或 {zh, en, ...} 语言映射。
String pluginInventoryLocalizedText(Object? value) {
  if (value is String) return value;
  if (value is Map) {
    final Object? zh = value['zh'] ?? value['zh-cn'] ?? value['zh-CN'];
    if (zh is String && zh.isNotEmpty) return zh;
    final Object? en = value['en'];
    if (en is String) return en;
  }
  return '';
}

/// 设置页里的短技术名（TSX:70-76 的 moduleShortName）：去 scope、cordis:、dsh-(host-|client-)? 前缀。
String pluginInventoryShortName(String moduleName) {
  final String unscoped = moduleName.startsWith('@')
      ? moduleName.substring(moduleName.indexOf('/') + 1)
      : moduleName;
  return unscoped
      .replaceFirst(RegExp(r'^cordis:'), '')
      .replaceFirst(RegExp(r'^cordis-plugin-'), '')
      .replaceFirst(RegExp(r'^dsh-(?:host-|client-)?'), '');
}

/// 一条会话插件行（AgentPresetRow）。
@immutable
class AgentPresetRow {
  const AgentPresetRow({
    this.entryId,
    required this.moduleName,
    this.title,
    this.description,
    required this.enabled,
    this.fiberPhase,
    this.condition,
    this.metadataError,
  });

  /// Loader 条目 id；该预设没给它就不存在（原版 entryId 可空）。
  final String? entryId;
  final String moduleName;
  final Object? title;
  final Object? description;

  /// 未运行的行是 null（原版 enabled 三态：true / false / null）。
  final bool? enabled;

  /// pending / loading / active / failed / unloading / null。
  final String? fiberPhase;

  /// 禁用条件原文。
  final String? condition;

  /// 包元信息错误的原文（meta.error）。
  final String? metadataError;

  factory AgentPresetRow.fromJson(Map<String, dynamic> m) {
    final Map<String, dynamic> meta =
        m['meta'] is Map ? Map<String, dynamic>.from(m['meta'] as Map) : <String, dynamic>{};
    final Object? error = meta['error'];
    return AgentPresetRow(
      entryId: m['entryId'] as String?,
      moduleName: m['moduleName'] as String? ?? '',
      title: meta['title'],
      description: meta['description'],
      enabled: m['enabled'] is bool ? m['enabled'] as bool : null,
      fiberPhase: m['fiberPhase'] as String?,
      condition: m['condition'] as String?,
      metadataError: error is String && error.isNotEmpty ? error : null,
    );
  }

  /// 这一行的标题（TSX:94-100 的 pluginText）。
  String get displayTitle {
    final Object? t = title;
    if (t is Map || t is String) {
      final String resolved = pluginInventoryLocalizedText(t);
      if (resolved.isNotEmpty) return resolved;
    }
    return pluginInventoryShortName(moduleName);
  }

  /// 这一行的描述；空串按「没有描述」处理（原版 `|| undefined`）。
  String? get displayDescription {
    final Object? d = description;
    if (d == null) return null;
    final String resolved = pluginInventoryLocalizedText(d);
    return resolved.isEmpty ? null : resolved;
  }

  /// 卡片脚上是否要显示 entryId（TSX:83-86 的 idAddsToTitle）。
  bool get idAddsToTitle {
    final String? id = entryId;
    if (id == null) return false;
    return id.replaceFirst(RegExp(r'^include:'), '') != displayTitle;
  }
}

/// 一档 Agent 预设（AgentPresetGroup）。
@immutable
class AgentPresetGroup {
  const AgentPresetGroup({
    required this.id,
    required this.isDefault,
    this.broken,
    this.displayName,
    required this.rows,
  });

  final String id;
  final bool isDefault;

  /// 加载失败时的原文（TSX:522-524 的 brokenNote）。
  final String? broken;

  /// 显示名：内置预设由调用方按 id 取名（原版 presetDisplayText），
  /// 自定义预设保留自己的元数据；这里允许直接给名字。
  final String? displayName;

  final List<AgentPresetRow> rows;

  factory AgentPresetGroup.fromJson(Map<String, dynamic> m) {
    final List<Object?> raw = m['rows'] as List<Object?>? ?? const <Object?>[];
    return AgentPresetGroup(
      id: m['id'] as String? ?? '',
      isDefault: m['isDefault'] == true,
      broken: m['broken'] as String?,
      displayName: m['name'] as String?,
      rows: raw
          .whereType<Map>()
          .map((Map<dynamic, dynamic> e) => AgentPresetRow.fromJson(Map<String, dynamic>.from(e)))
          .toList(growable: false),
    );
  }
}

/// 插件清单快照：entries + agentPresets（TSX:18-20 的三类别名）。
@immutable
class PluginInventorySnapshot {
  const PluginInventorySnapshot({
    this.presets = const <AgentPresetGroup>[],
  });

  final List<AgentPresetGroup> presets;

  /// 回包有没有 agentPresets 键（内核 inventory.cc:204-208 没有）。
  factory PluginInventorySnapshot.fromJson(Map<String, dynamic> m) {
    final Object? raw = m['agentPresets'];
    if (raw is! List) return const PluginInventorySnapshot();
    return PluginInventorySnapshot(
      presets: raw
          .whereType<Map>()
          .map((Map<dynamic, dynamic> e) => AgentPresetGroup.fromJson(Map<String, dynamic>.from(e)))
          .where((AgentPresetGroup g) => g.id.isNotEmpty)
          .toList(growable: false),
    );
  }
}

// ---------------------------------------------------------------------------
// 文案（locales.ts:16-25 的 zh，逐字照抄）
// ---------------------------------------------------------------------------

/// 「会话插件」组用到的中文文案。
class InventoryPresetCopy {
  InventoryPresetCopy._();

  static const String presetTitle = '会话插件';
  static const String presetSubtitle = '由 Agent 预设按会话组成';
  static const String switcherLabel = '选择要查看的 Agent 预设';
  static const String presetOptionDefault = '（默认）';
  static const String presetOptionBroken = '（加载失败）';
  static const String fromPreset = '来自';
  static const String enabledIn = '启用于';
  static const String presetProvidedDetail = '全局已停用，由 Agent 预设按会话提供';
  static const String presetEnabledTag = '预设中启用';
  static const String matchesInOtherPresets = '其他预设中还有 {count} 个匹配：';
}

// ---------------------------------------------------------------------------
// 投影（全部纯函数）
// ---------------------------------------------------------------------------

/// 没有显式选择时选哪一档（TSX:110-113）。
AgentPresetGroup? fallbackPreset(List<AgentPresetGroup> presets) {
  for (final AgentPresetGroup p in presets) {
    if (p.isDefault) return p;
  }
  return presets.isEmpty ? null : presets.first;
}

/// 切换器里一项的显示文本（TSX:115-121）。
String presetLabel(AgentPresetGroup preset) {
  final String name = preset.displayName ?? preset.id;
  if (preset.broken != null) return name + InventoryPresetCopy.presetOptionBroken;
  if (preset.isDefault) return name + InventoryPresetCopy.presetOptionDefault;
  return name;
}

/// 按模块名建「被哪几档预设启用」的映射（TSX:281-293）。
///
/// 只收 enabled === true 的行；同一档预设不会在同一个模块上出现两次。
Map<String, List<AgentPresetGroup>> presetProviders(List<AgentPresetGroup> presets) {
  final Map<String, List<AgentPresetGroup>> found = <String, List<AgentPresetGroup>>{};
  for (final AgentPresetGroup preset in presets) {
    for (final AgentPresetRow row in preset.rows) {
      if (row.enabled != true) continue;
      final List<AgentPresetGroup> groups =
          found.putIfAbsent(row.moduleName, () => <AgentPresetGroup>[]);
      if (!groups.any((AgentPresetGroup g) => g.id == preset.id)) groups.add(preset);
    }
  }
  return found;
}

/// 搜索匹配（TSX:103-108 的 matches）：模块名、entryId、标题、描述，大小写不敏感。
bool agentPresetRowMatches(AgentPresetRow row, String normalizedQuery) {
  if (normalizedQuery.isEmpty) return true;
  return <String?>[
    row.moduleName,
    row.entryId,
    row.displayTitle,
    row.displayDescription,
  ].any((String? v) => v != null && v.toLowerCase().contains(normalizedQuery));
}

/// 选中的预设里过滤后的行（TSX:308）。
List<AgentPresetRow> selectedRows(AgentPresetGroup? selected, String normalizedQuery) {
  if (selected == null) return const <AgentPresetRow>[];
  return selected.rows
      .where((AgentPresetRow r) => agentPresetRowMatches(r, normalizedQuery))
      .toList(growable: false);
}

/// 其它预设里也有匹配的那些预设（TSX:309-311）。
List<AgentPresetGroup> otherPresetMatches(
  List<AgentPresetGroup> presets,
  AgentPresetGroup? selected,
  String normalizedQuery,
) {
  if (normalizedQuery.isEmpty) return const <AgentPresetGroup>[];
  return presets
      .where((AgentPresetGroup p) =>
          p.id != selected?.id &&
          p.rows.any((AgentPresetRow r) => agentPresetRowMatches(r, normalizedQuery)))
      .toList(growable: false);
}

/// 其它预设里的匹配总数（TSX:312-313）。
int otherMatchCount(List<AgentPresetGroup> matches, String normalizedQuery) {
  var total = 0;
  for (final AgentPresetGroup p in matches) {
    total += p.rows.where((AgentPresetRow r) => agentPresetRowMatches(r, normalizedQuery)).length;
  }
  return total;
}

/// 「其他预设中还有 N 个匹配：」这一行（TSX:530-532，{count} 替换）。
String matchesInOtherPresetsText(int count) =>
    InventoryPresetCopy.matchesInOtherPresets.replaceAll('{count}', count.toString());

/// 两组各自的展开状态（TSX:315-317）。
({bool preset, bool global}) inventoryGroupOpen({
  required bool presetOpen,
  required bool globalOpen,
  required bool searching,
}) {
  if (searching) return (preset: true, global: true);
  return (preset: presetOpen, global: globalOpen);
}

/// 搜索中是否「什么都没有」（TSX:318-319）。
bool inventoryNothingMatches({
  required bool searching,
  required int globalCount,
  required int selectedRowCount,
  required int otherMatches,
}) {
  if (!searching) return false;
  return globalCount == 0 && selectedRowCount == 0 && otherMatches == 0;
}