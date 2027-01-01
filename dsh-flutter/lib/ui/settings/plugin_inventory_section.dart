import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/icons.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import '../plugin_inventory_presets.dart';
import 'plugin_inventory_presets_view.dart';

/// 「内置插件列表」section，对应原版
/// @deepseek-ai/dsh-client-ui-settings-plugin-inventory。
///
/// 原版形状逐条照抄。注意：本段沿用的 `PluginInventorySettingsTab.tsx` 是**旧版文件名**，
/// × 原版未见此文件：`PluginInventorySettingsTab.tsx` 在 deepseek-harness/packages/** 全仓
/// 0 命中（检索关键词：PluginInventorySettingsTab），真名待查；对应实现现已并入
/// `ui-plugin-manager/src/client/PluginManagerPage.tsx`（该文件确实存在，192 行的 index.ts
/// 里也注册了 `'plugins.item'` 槽位，见 ui-plugin-manager/src/client/index.ts:149）；
/// 会话插件同步提示另见 `ui-plugin-manager/src/client/ClientSyncNotice.tsx`。
/// 下方 TSX:NNN / CSS:NNN 行号按旧文件名记录，**在查清真名前一律不可核对**，
/// 不要把它们当成 PluginManagerPage.tsx 的行号（已登记在 _audit/ref-audit/summary.md 第 2 节）：
///  * 页头是 settings 分区「内置插件」的标题与说明（原注写 PluginsSettingsSection.tsx:55-56；
///    × 该文件原名版 0 命中，真名待查）。
///  * 页体：搜索框（原注 TSX:464-474）→ 「会话插件」组（预设切换器在组标题右侧，
///    原注 TSX:478-548）→ 「全局插件」组（默认折叠，原注 TSX:550-575）。
///  * 每组内是两列卡片网格（原注 .cards，CSS:89-96；容器窄于 520px 时单列 CSS:501-505），
///    卡片可点开（原注 TSX:124-178），展开后是 dl 事实表（原注 TSX:181-204）。
///
/// 内核数据面（真数据）：plugin-inventory/list（dsh-core-cpp/src/plugins/inventory.cc:189-211）
/// 返回 {managementAvailable:false, entries:[{entryId,moduleName,meta:{title,description},
/// enabled,fiberPhase,diagnostic?}]}（ToJson，inventory.cc:121-137）。
/// 内核**不给 agentPresets**（inventory.cc:206 注释写明本实现不提供），也不给
/// per-preset rows：所以原版「会话插件」整组在这里不画
/// （原版 TSX:278-279 也是 presets 为空就不渲染该 section）。
///
/// 内核把启用与状态都由端点注册状态推导（inventory.cc:139-187）：
///  * enabled=true   -> fiberPhase 'active'（原版 enabledTag「已启用」，无状态点）；
///  * 部分端点缺失   -> 'pending' + diagnostic（原版 conditionalTag「条件启用」+ 灰点）。
///    内核这句 diagnostic 是英文机器串（inventory.cc:110-117），按原版「wire 数据
///    保持原文」的口径直接展示，位置在原版 metadataError 提示条处。
///  * 一个都没注册   -> 'failed'（原版 failedTag「启动失败」+ 红标签 + 红描边卡）。
///
/// **没有「保存」按钮**（用户反馈「配置页缺保存按钮」时特意确认过）：本页只读
/// 内核清单（`plugin-inventory/list`），唯一的交互是搜索框、组/卡展开与预设
/// 切换器；后者按原版 TSX:497-500 只改本页查看视角（`_chosenPreset`，内存态），
/// 不写任何存储，内核也没有对应的写端点。真正的插件启停写入在插件页的
/// `plugin-manager/setEnabled`（plugins_page.dart:192）。所以这里挂保存按钮
/// 只会是一个点了什么也不落的假控件。
class PluginInventorySection extends StatefulWidget {
  const PluginInventorySection({
    super.key,
    required this.pal,
    required this.client,
  });

  final DshPalette pal;
  final DshClient client;

  @override
  State<PluginInventorySection> createState() => _PluginInventorySectionState();
}

/// 清单里的一条（内核 PluginInventoryEntry，host-plugin-inventory/types.ts:17-28）。
class _Entry {
  const _Entry({
    required this.entryId,
    required this.moduleName,
    required this.title,
    required this.description,
    required this.enabled,
    required this.fiberPhase,
    required this.diagnostic,
  });

  final String entryId;
  final String moduleName;
  final String title;
  final String description;
  final bool enabled;

  /// 'pending' | 'loading' | 'active' | 'failed' | 'unloading' | ''（null）。
  final String fiberPhase;
  final String diagnostic;

  factory _Entry.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> meta = asMap(json['meta']);
    final String title = _localizedText(meta['title']);
    final String moduleName = json['moduleName'] as String? ?? '';
    final String entryId = json['entryId'] as String? ?? '';
    return _Entry(
      entryId: entryId,
      moduleName: moduleName,
      // 没有标题就退回模块短名（原版 pluginText，TSX:94-100：title 为对象时
      // 本地化，否则 moduleShortName(title ?? moduleName)）。
      title: title.isNotEmpty ? title : _moduleShortName(moduleName),
      description: _localizedText(meta['description']),
      enabled: json['enabled'] == true,
      fiberPhase: json['fiberPhase'] as String? ?? '',
      diagnostic: json['diagnostic'] as String? ?? '',
    );
  }

  /// 卡片上是否要显示 entryId（原版 idAddsToTitle，TSX:84-86）：
  /// 去掉 include: 前缀后仍与标题不同的才显示。
  bool get idAddsToTitle =>
      entryId.isNotEmpty && _entrySubtitle(entryId) != title;
}

/// LocalizedText：纯字符串或 {zh: ..., en: ...} 语言映射（按中文界面取）。
String _localizedText(Object? value) {
  if (value is String) return value;
  if (value is Map) {
    final Object? zh = value['zh'] ?? value['zh-cn'] ?? value['zh-CN'];
    if (zh is String && zh.isNotEmpty) return zh;
    final Object? en = value['en'];
    if (en is String) return en;
  }
  return '';
}

/// 原版 moduleShortName（TSX:70-76）：去掉 scope、cordis: 与 dsh-(host-|client-)? 前缀。
String _moduleShortName(String moduleName) {
  final String unscoped = moduleName.startsWith('@')
      ? moduleName.substring(moduleName.indexOf('/') + 1)
      : moduleName;
  return unscoped
      .replaceFirst(RegExp(r'^cordis:'), '')
      .replaceFirst(RegExp(r'^cordis-plugin-'), '')
      .replaceFirst(RegExp(r'^dsh-(?:host-|client-)?'), '');
}

/// 原版 entrySubtitle（TSX:79-81）：去掉 include: 组装标记。
String _entrySubtitle(String entryId) =>
    entryId.replaceFirst(RegExp(r'^include:'), '');

/// 原版 phaseLabel（× 原注 TSX:65-67 与 locales.ts:37-41 均无法按真名核对：
/// TSX 指旧名 PluginInventorySettingsTab.tsx，locales.ts 是裸名（全仓 80 处重名），
/// 真名待查；语义＝插件状态的四种文案）。
String _phaseLabel(String phase) {
  switch (phase) {
    case 'pending':
      return '等待依赖';
    case 'loading':
      return '加载中';
    case 'active':
      return '运行中';
    case 'failed':
      return '启动失败';
    case 'unloading':
      return '卸载中';
    default:
      return '未运行';
  }
}

/// 原版 showsPhaseDot（TSX:221-223）：只有 pending/loading/unloading 三个
/// 活着的相位带点，active/failed 不带（TSX:206-215 的注释即此）。
bool _showsPhaseDot(String phase) =>
    phase == 'pending' || phase == 'loading' || phase == 'unloading';

class _PluginInventorySectionState extends State<PluginInventorySection> {
  bool _loading = true;
  String? _error;
  List<_Entry> _entries = const <_Entry>[];

  final TextEditingController _search = TextEditingController();

  /// 展开的卡片 key（同时只开一张，原版 TSX:259、325-327）。
  String? _expanded;

  /// 全局组是否展开：原版默认折叠（TSX:317 的 globalOpen ?? false）。
  bool _globalOpen = false;

  /// 「会话插件」组（Agent 预设）的快照，来自 `plugin-inventory/list` 的
  /// `agentPresets` 键（`PluginInventorySnapshot.fromJson`）。
  ///
  /// 数据源现状：内核 `plugin-inventory/list` **不返回** agentPresets，
  /// 所以这里恒为空组 —— 原版同样的空组也不渲染（TSX:478 的
  /// `selected !== undefined` 判据），界面因此**不出现**「会话插件」那一行。
  /// 等内核补上 `agentPresets`，同一份接线会立刻把它画出来，无需再改界面。
  PluginInventorySnapshot _presets = const PluginInventorySnapshot();

  /// 用户在切换器里显式选过的预设 id；null = 走原版 fallbackPreset
  /// （默认预设，否则第一个，TSX:110-113）。
  String? _chosenPreset;

  /// 预设组是否展开：原版默认展开（TSX:316 的 `presetOpen ?? true`）。
  bool _presetOpen = true;

  @override
  void initState() {
    super.initState();
    _search.addListener(_onSearchChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    setState(() {
      // 搜索期间组一律展开（原版 TSX:316-317 的 searching || ...）。
      if (_search.text.trim().isNotEmpty) _globalOpen = true;
    });
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // args 是扁平空对象（inventory.cc:189-190：无参数，多给键由路由忽略）。
      final Map<String, dynamic> value = await widget.client
          .rpc('plugin-inventory/list', <String, dynamic>{});
      if (!mounted) return;
      final List<Object?> raw =
          value['entries'] as List<Object?>? ?? const <Object?>[];
      final List<_Entry> parsed = <_Entry>[];
      for (final Object? item in raw) {
        if (item is! Map) continue;
        parsed.add(_Entry.fromJson(Map<String, dynamic>.from(item)));
      }
      setState(() {
        _entries = parsed;
        // 会话插件组：回包带 `agentPresets` 才有东西可画
        // （× 原版未见 PluginInventorySettingsTab.tsx:18-20（检索关键词：
        //   PluginInventorySettingsTab），真名待查；语义＝会话插件组的三类别名）。
        // 内核 inventory.cc:204-208 目前不发这个键 → fromJson 给空组，
        // 该组按原版 TSX:478 不渲染。**不在这里造任何预设数据。**
        _presets = PluginInventorySnapshot.fromJson(value);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _describe(e);
      });
    }
  }

  static String _describe(Object error) {
    final String text = error.toString();
    const String prefix = 'Bad state: ';
    return text.startsWith(prefix) ? text.substring(prefix.length) : text;
  }

  String get _query => _search.text.trim().toLowerCase();
  bool get _searching => _query.isNotEmpty;

  /// 原版 matches（TSX:103-108）：模块名、entryId、标题、描述都参与匹配。
  bool _matches(_Entry entry) {
    if (_query.isEmpty) return true;
    return <String>[
      entry.moduleName,
      entry.entryId,
      entry.title,
      entry.description,
    ].any((String value) => value.toLowerCase().contains(_query));
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return ListView(
      padding: EdgeInsets.zero,
      children: <Widget>[
        _header(pal),
        const SizedBox(height: 12),
        if (_loading)
          _loadingSkeleton(pal)
        else if (_error != null)
          _failure(pal)
        else
          _catalog(pal),
      ],
    );
  }

  /// 页标题与说明（原版 ui-plugin-manager/src/client/PluginManagerPage.tsx:1737-1748，
  /// 文案密钥 title / intro，见 ui-plugin-manager/src/client/locales.ts:15-16）。
  /// × 原注 PluginsSettingsSection.tsx:55-56：packages/** 全仓 0 命中（检索关键词：
  /// PluginsSettingsSection），真名待查。
  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '内置插件',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '查看内置部署的插件列表',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
      ],
    );
  }

  /// 加载中的 4 张骨架卡（原版 SKELETON_CARDS，TSX:61-62 与 CSS:399-422）。
  Widget _loadingSkeleton(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '正在读取插件…',
          style:
              TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
        const SizedBox(height: 12),
        for (int i = 0; i < 4; i++) ...<Widget>[
          if (i > 0) const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 15),
            decoration: BoxDecoration(
              color: _cardFill(pal),
              borderRadius: BorderRadius.circular(DshRadius.xl),
              border: Border.all(color: _cardStroke(pal), width: 0.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _skeletonBar(pal, widthFactor: 0.4, height: 14),
                const SizedBox(height: 8),
                _skeletonBar(pal, widthFactor: 0.8, height: 12),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _skeletonBar(DshPalette pal,
      {required double widthFactor, required double height}) {
    return FractionallySizedBox(
      alignment: Alignment.centerLeft,
      widthFactor: widthFactor,
      child: Container(
        height: height,
        decoration: BoxDecoration(
          color: _skeletonFill(pal),
          borderRadius: BorderRadius.circular(DshRadius.xs),
        ),
      ),
    );
  }

  /// 读失败：红点 + 原因 + 重试（CSS:24-45 与 TSX:454-461）。
  Widget _failure(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            _dot(pal, _stateErrorPrimary(pal)),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '暂时无法读取插件。',
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: _stateErrorPrimary(pal),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        GestureDetector(
          onTap: () => unawaited(_load()),
          behavior: HitTestBehavior.opaque,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(DshRadius.sm),
              border: Border.all(color: pal.borderL3, width: 0.5),
            ),
            child: Text(
              '重试',
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelPrimary,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 搜索框 + 全局组（CSS:47-51 的 .catalog、53-87 的 .search）。
  Widget _catalog(DshPalette pal) {
    final List<_Entry> failed = <_Entry>[
      for (final _Entry e in _entries)
        if (e.fiberPhase == 'failed') e,
    ];
    final List<_Entry> regular = <_Entry>[
      for (final _Entry e in _entries)
        if (e.fiberPhase != 'failed') e,
    ];
    final List<_Entry> filteredFailed = failed.where(_matches).toList();
    final List<_Entry> filteredRegular = regular.where(_matches).toList();
    final int globalCount = filteredFailed.length + filteredRegular.length;
    // 会话插件组（原版 TSX:308-319 的三项投影；纯函数在 ui/plugin_inventory_presets.dart）。
    final List<AgentPresetGroup> presets = _presets.presets;
    // 选中的那一档：显式选择 → 找不到时回落 fallbackPreset（TSX:110-113）。
    AgentPresetGroup? selected;
    for (final AgentPresetGroup p in presets) {
      if (p.id == _chosenPreset) selected = p;
    }
    selected ??= fallbackPreset(presets);
    final int selectedRowCount =
        selectedRows(selected, _query).length;
    final List<AgentPresetGroup> otherMatches =
        otherPresetMatches(presets, selected, _query);
    final int otherMatchCountValue = otherMatchCount(otherMatches, _query);
    // 原版 TSX:316-318：搜索期间两组都展开；默认预设组展开、全局组折叠。
    final ({bool preset, bool global}) groupOpen = inventoryGroupOpen(
      presetOpen: _presetOpen,
      globalOpen: _globalOpen,
      searching: _searching,
    );
    final bool open = groupOpen.global;
    // 原版 TSX:318-319：搜索中、全局 0 条、选中预设 0 条、其它预设也没有才算「没有匹配」。
    final bool nothingMatches = inventoryNothingMatches(
      searching: _searching,
      globalCount: globalCount,
      selectedRowCount: selectedRowCount,
      otherMatches: otherMatchCountValue,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 搜索框：36 高、0.5px border-l4、r12、bg-layer-1；图标 left 12，
        // 文本左内缩 36、右内缩 34（CSS:67-78）。
        Container(
          height: 36,
          padding: const EdgeInsets.only(left: 12, right: 34),
          decoration: BoxDecoration(
            color: _bgLayer1(pal),
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: Border.all(color: pal.borderL4, width: 0.5),
          ),
          child: Row(
            children: <Widget>[
              DshIcon(
                path: DshIcons.search,
                viewBox: DshIcons.searchVb,
                size: 16,
                color: pal.labelTertiary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _search,
                  autocorrect: false,
                  enableSuggestions: false,
                  cursorColor: pal.businessPrimary,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelPrimary,
                  ),
                  decoration: InputDecoration.collapsed(
                    hintText: '搜索插件',
                    hintStyle: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelTertiary,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        // 原版 TSX:475：`entries.length === 0 && presets.length === 0` 才说「暂无插件」。
        if (_entries.isEmpty && presets.isEmpty) ...<Widget>[
          const SizedBox(height: 12),
          _statusText(pal, '暂无插件。'),
        ],
        if (nothingMatches) ...<Widget>[
          const SizedBox(height: 12),
          _statusText(pal, '没有匹配的插件。'),
        ],
        const SizedBox(height: 12),
        // ---- 会话插件组（原版 TSX:478-548）----
        //
        // 位置：搜索框之后、全局组之前（TSX:464-474 → :478-548 → :550-575）。
        // 只在 presets 非空时画（TSX:478 的 `selected !== undefined`）；
        // 组内布局、切换器、卡片与「其他预设中还有 N 个匹配」都交给
        // ui/plugin_inventory_presets_view.dart 的 InventoryPresetGroupView。
        //
        // 数据源现状：内核 inventory.cc:204-208 不返回 agentPresets，
        // 所以 _presets 恒为空、这一组在真机上**不出现**（可见性依赖内核补
        // agentPresets）。这里不伪造任何预设行。
        if (selected != null) ...<Widget>[
          InventoryPresetGroupView(
            pal: pal,
            presets: presets,
            selected: selected,
            expanded: groupOpen.preset,
            onToggle: () => setState(() => _presetOpen = !groupOpen.preset),
            onSelectPreset: (String id) => setState(() => _chosenPreset = id),
            query: _query,
            onJumpPreset: (String id) => setState(() => _chosenPreset = id),
          ),
          // 组与组之间 0.5px 分隔线 + 上内边距 14（CSS:260-263）。
          Container(
            margin: const EdgeInsets.only(top: 14),
            height: 0.5,
            color: pal.borderL1,
          ),
          const SizedBox(height: 14),
        ],
        // 全局组（原版 globalTitle / globalSubtitle；× 原注 locales.ts:21-22 与 65-66
        //   是裸名（全仓 80 处重名），真名待查；语义＝全局插件组的标题与说明）。
        _groupHeader(
          pal,
          title: '全局插件',
          expanded: open,
          onToggle: () {
            setState(() => _globalOpen = !open);
          },
        ),
        Padding(
          padding: const EdgeInsets.only(left: 20, top: 4),
          child: Text(
            '系统与所有会话共用',
            style:
                TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
          ),
        ),
        if (open && globalCount > 0) ...<Widget>[
          const SizedBox(height: 10),
          _CardGrid(
            cards: <Widget>[
              for (final _Entry e in filteredFailed) _card(pal, e),
              for (final _Entry e in filteredRegular) _card(pal, e),
            ],
          ),
        ],
      ],
    );
  }

  Widget _statusText(DshPalette pal, String text) => Text(
        text,
        style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
      );

  /// 组标题行：折叠 chevron + 标题（CSS:251-301）。
  Widget _groupHeader(
    DshPalette pal, {
    required String title,
    required bool expanded,
    required VoidCallback onToggle,
  }) {
    return GestureDetector(
      onTap: onToggle,
      behavior: HitTestBehavior.opaque,
      child: Container(
        constraints: const BoxConstraints(minHeight: 36),
        child: Row(
          children: <Widget>[
            Transform.rotate(
              // 收起时 chevron 旋转 -90（CSS:288-294）。
              angle: expanded ? 0 : -1.5707963267948966,
              child: DshIcon(
                path: DshIcons.chevronDown,
                viewBox: DshIcons.chevronDownVb,
                size: 12,
                color: pal.labelTertiary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              title,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                fontWeight: FontWeight.w400,
                color: pal.labelPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 一张插件卡（原版 PluginCard，TSX:124-178）。
  Widget _card(DshPalette pal, _Entry entry) {
    final String key = 'global:${entry.entryId}';
    final bool open = _expanded == key;
    final bool failed = entry.fiberPhase == 'failed';
    final String stateText = failed
        ? '启动失败'
        : entry.enabled
            ? '已启用'
            : '已停用';
    return Container(
      decoration: BoxDecoration(
        color: _cardFill(pal),
        borderRadius: BorderRadius.circular(DshRadius.xl),
        border: Border.all(
          color: failed
              ? _stateErrorPrimary(pal).withValues(alpha: 0.45)
              : open
                  ? pal.borderL3
                  : _cardStroke(pal),
          width: 0.5,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GestureDetector(
            onTap: () {
              setState(() => _expanded = open ? null : key);
            },
            behavior: HitTestBehavior.opaque,
            child: Container(
              constraints: const BoxConstraints(minHeight: 52),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              color: open ? pal.interactiveHover : Colors.transparent,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          entry.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            height: 20 / 14,
                            fontWeight: FontWeight.w500,
                            color: pal.labelPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      if (entry.enabled && _showsPhaseDot(entry.fiberPhase))
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: _phaseDot(pal, entry.fiberPhase),
                        ),
                      _stateTag(pal,
                          stateText, failure: failed, enabled: entry.enabled),
                      const SizedBox(width: 8),
                      Transform.rotate(
                        angle: open ? 3.141592653589793 : 0,
                        child: DshIcon(
                          path: DshIcons.chevronDown,
                          viewBox: DshIcons.chevronDownVb,
                          size: 12,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ],
                  ),
                  if (entry.description.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      entry.description,
                      maxLines: open ? null : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                  ],
                  if (entry.idAddsToTitle) ...<Widget>[
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: pal.modulePlatform,
                        borderRadius: BorderRadius.circular(DshRadius.xs),
                      ),
                      child: Text(
                        _entrySubtitle(entry.entryId),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: DshFonts.code,
                          fontSize: 12,
                          height: 18 / 12,
                          color: pal.labelSecondary,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          // 内核的 diagnostic 是英文机器串（inventory.cc:110-117）；原版这一位置
          // 放的是提示条（CSS:366-376 的 .brokenNote）。
          if (entry.diagnostic.isNotEmpty)
            Container(
              margin: const EdgeInsets.fromLTRB(14, 0, 14, 12),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: _stateErrorPrimary(pal).withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(DshRadius.lg),
              ),
              child: Text(
                entry.diagnostic,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: _stateErrorPrimary(pal),
                ),
              ),
            ),
          if (open)
            Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              decoration: BoxDecoration(
                color: pal.modulePlatform,
                border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
              ),
              child: _facts(pal, entry, stateText: stateText),
            ),
        ],
      ),
    );
  }

  /// 展开后的 dl 事实行（原版 CardFacts，TSX:181-204 与 CSS:437-473）。
  Widget _facts(DshPalette pal, _Entry entry, {required String stateText}) {
    final List<(String, String)> facts = <(String, String)>[
      // 原版 dt 顺序：moduleLabel、配置状态、（可选）运行状态、（可选）禁用条件
      // （TSX:190-201、364-369、413-421）。
      ('完整名称', entry.moduleName),
      ('配置状态', stateText),
      if (entry.fiberPhase.isNotEmpty) ('运行状态', _phaseLabel(entry.fiberPhase)),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          entry.entryId,
          style: TextStyle(
            fontFamily: DshFonts.code,
            fontSize: 12,
            height: 18 / 12,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 8),
        for (final (String, String) fact in facts)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 76,
                  child: Text(
                    fact.$1,
                    style: TextStyle(
                      fontSize: 11,
                      height: 17 / 11,
                      color: pal.labelTertiary,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    fact.$2,
                    style: TextStyle(
                      fontSize: 12,
                      height: 17 / 12,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 状态标签（原版 ui-primitives/src/Tag.tsx:34-42 的 Tag：tone 默认 outline，
  /// 样式在 ui-primitives/src/Tag.module.css；色调枚举 TagTone 见 Tag.tsx:9-25）：
  /// enabled 态原版不画标签。
  /// × 原注 StateTag / TAG_TONES / TSX:239-249：packages/** 全仓 0 命中
  /// （检索关键词：StateTag / TAG_TONES），真名待查。
  Widget _stateTag(DshPalette pal, String text,
      {required bool failure, required bool enabled}) {
    if (enabled && !failure) return const SizedBox.shrink();
    if (failure) {
      return _tag(
        text: text,
        background: _stateErrorPrimary(pal).withValues(alpha: 0.10),
        color: _stateErrorPrimary(pal),
      );
    }
    return _tag(
      text: text,
      background: pal.modulePlatform,
      color: pal.labelSecondary,
    );
  }

  Widget _tag(
      {required String text, required Color background, required Color color}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(DshRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          height: 17 / 11,
          fontWeight: FontWeight.w500,
          color: color,
        ),
      ),
    );
  }

  /// 活相位的状态点（原版 StateDot：pending=idle、loading/unloading=ongoing，
  /// TSX:211-215 与 StateDot.module.css）。实心 6px 核心 + idle 灰，见 CSS:2-32。
  Widget _phaseDot(DshPalette pal, String phase) {
    final Color color = phase == 'pending'
        ? _stateIdlePrimary(pal)
        : pal.labelTertiary;
    return _dot(pal, color);
  }

  Widget _dot(DshPalette pal, Color color) {
    return SizedBox(
      width: 10,
      height: 10,
      child: Center(
        child: Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
      ),
    );
  }

  /// --dsw-alias-state-idle-primary：亮色 neutral-300 rgb(212,212,212)、
  /// 暗色 neutral-600 rgb(84,85,87)（design-platform.css L290 与 L442）。
  Color _stateIdlePrimary(DshPalette pal) =>
      pal.dark ? const Color(0xFF545557) : const Color(0xFFD4D4D4);

  /// --dsw-alias-state-error-primary：亮色 red-600 rgb(236,19,19)、暗色 red-400
  /// rgb(242,90,90)（design-platform.css L288 与 L440）。
  Color _stateErrorPrimary(DshPalette pal) =>
      pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

  /// --dsw-alias-settings-card-fill / -stroke（base-tokens.css:32-33：
  /// fill = bg-layer-2、stroke = border-l4）。
  Color _cardFill(DshPalette pal) => pal.bgLayer2;
  Color _cardStroke(DshPalette pal) => pal.borderL4;

  /// --dsw-alias-bg-skeleton：亮色 rgba(0,0,0,0.04)、暗色 rgba(255,255,255,0.08)
  /// （design-platform.css L192 与 L344）。
  Color _skeletonFill(DshPalette pal) =>
      pal.dark ? const Color(0x14FFFFFF) : const Color(0x0A000000);

  /// --dsw-alias-bg-layer-1：亮色 bluish-00 白、暗色 bluish-875 rgb(35,35,36)
  /// （design-platform.css L181 与 L333）。
  Color _bgLayer1(DshPalette pal) =>
      pal.dark ? const Color(0xFF232324) : const Color(0xFFFFFFFF);
}

/// 卡片网格（原版 .cards，CSS:89-96）：容器宽 >= 520 时两列，
/// 否则单列（原版容器查询 CSS:501-505 的 max-width 520）。
class _CardGrid extends StatelessWidget {
  const _CardGrid({required this.cards});

  final List<Widget> cards;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        const double gap = 10;
        final bool twoColumns = constraints.maxWidth >= 520;
        final List<Widget> rows = <Widget>[];
        if (!twoColumns) {
          for (int i = 0; i < cards.length; i++) {
            if (i > 0) rows.add(const SizedBox(height: gap));
            rows.add(cards[i]);
          }
        } else {
          for (int i = 0; i < cards.length; i += 2) {
            if (i > 0) rows.add(const SizedBox(height: gap));
            rows.add(
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(child: cards[i]),
                  const SizedBox(width: gap),
                  Expanded(
                    child: i + 1 < cards.length
                        ? cards[i + 1]
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            );
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      },
    );
  }
}
