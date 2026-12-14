/// 设置页「内置插件」里的「会话插件」组 + 组头右侧的预设切换器。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 布局位置：搜索框之后、全局组之前 ——
///     dsh-client-ui-settings-plugin-inventory/src/client/PluginInventorySettingsTab.tsx:478-548。
///   * 组标题行 min-height 36 + gap 8，右侧 margin-left:auto 放切换器 ——
///     PluginInventorySettingsTab.module.css:251-267；组与组之间 0.5px 分隔线 + 上内边距 14（:260-263）。
///   * 副标题 margin -6 0 0 20、12/18 tertiary —— CSS:303-312。
///   * 切换器：高 36、r-md、padding 0 14、bg-module-platform、14/22、gap 12 —— CSS:314-356。
///   * 卡片本体与全局组共用（[PluginCard] 的几何）：title 14/20 500、desc 12/18 tertiary、
///     entry id chip 12/18 code、chevron 12 —— CSS:101-236、428-447。
///   * 行状态标签：失败→danger「启动失败」/ 已启用→无标签 / 已停用→neutral「已停用」/
///     未运行→warning「条件启用」—— TSX:239-249、334-337。
///   * 行事实表 dl：moduleLabel→完整名称、fromPreset→来自、configuration→配置状态、
///     runtime→运行状态、condition→禁用条件；列宽 76 + gap 6 10 —— TSX:360-370、CSS:449-473。
///   * 相位点只给 pending/loading/unloading（active/failed 不带）—— TSX:206-231。
///   * 「其他预设中还有 N 个匹配：」+ 蓝色跳转链接 —— TSX:530-544、CSS:378-397。
library;

import 'package:material_ui/material_ui.dart';

import '../../dsh/icons.dart';
import '../../dsh/theme.dart';
import '../menu.dart';
import '../plugin_inventory_presets.dart';

/// 一档预设的组：组头（折叠 chevron + 「会话插件」+ 切换器）+ 副标题 + 卡片网格。
class InventoryPresetGroupView extends StatelessWidget {
  const InventoryPresetGroupView({
    super.key,
    required this.pal,
    required this.presets,
    required this.selected,
    required this.expanded,
    required this.onToggle,
    required this.onSelectPreset,
    required this.query,
    required this.onJumpPreset,
  });

  final DshPalette pal;
  final List<AgentPresetGroup> presets;
  final AgentPresetGroup selected;
  final bool expanded;
  final VoidCallback onToggle;
  final ValueChanged<String> onSelectPreset;

  /// 已归一化（trim + 小写）的搜索词。
  final String query;
  final ValueChanged<String> onJumpPreset;

  @override
  Widget build(BuildContext context) {
    final List<AgentPresetRow> rows = selectedRows(selected, query);
    final List<AgentPresetGroup> others = otherPresetMatches(presets, selected, query);
    final int otherCount = otherMatchCount(others, query);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          // CSS:253-258：min-height 36、gap 8。
          children: <Widget>[
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onToggle,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Transform.rotate(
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
                    InventoryPresetCopy.presetTitle,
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
            const Spacer(),
            PresetSwitcher(
              pal: pal,
              presets: presets,
              selected: selected,
              onSelect: onSelectPreset,
            ),
          ],
        ),
        Padding(
          // CSS:303-312：margin -6 0 0 20。
          padding: const EdgeInsets.only(left: 20, top: 4),
          child: Text(
            InventoryPresetCopy.presetSubtitle,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
        ),
        if (expanded) ...<Widget>[
          if (selected.broken != null) ...<Widget>[
            const SizedBox(height: 10),
            _brokenNote(pal, selected.broken!),
          ],
          if (rows.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            _PresetCards(pal: pal, preset: selected, rows: rows),
          ],
          if (otherCount > 0) ...<Widget>[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Text(
                  matchesInOtherPresetsText(otherCount),
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
                for (final AgentPresetGroup other in others)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onJumpPreset(other.id),
                    child: Text(
                      other.displayName ?? other.id,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.businessPrimary,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ],
    );
  }

  /// 预设加载失败的提示条（CSS:366-376：r-lg、错误底 8%、12/18、可换行）。
  Widget _brokenNote(DshPalette pal, String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: DshColors.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
      ),
    );
  }
}

/// 预设切换器（CSS:314-356）：高 36 的胶囊 + 下拉菜单。
///
/// 用已移植的 [showDshMenu]（原版是 ui-primitives 的 Menu，portal 到 body）。
class PresetSwitcher extends StatelessWidget {
  const PresetSwitcher({
    super.key,
    required this.pal,
    required this.presets,
    required this.selected,
    required this.onSelect,
  });

  final DshPalette pal;
  final List<AgentPresetGroup> presets;
  final AgentPresetGroup selected;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: InventoryPresetCopy.switcherLabel,
      child: Tooltip(
        message: InventoryPresetCopy.switcherLabel,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _openMenu(context),
          child: Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: pal.modulePlatform,
              borderRadius: BorderRadius.circular(DshRadius.md),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ConstrainedBox(
                  // CSS:352-356：标签最长 240px 后省略。
                  constraints: const BoxConstraints(maxWidth: 240),
                  child: Text(
                    presetLabel(selected),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: pal.labelPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                DshIcon(
                  path: DshIcons.chevronDown,
                  viewBox: DshIcons.chevronDownVb,
                  size: 12,
                  color: pal.labelTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 打开选择菜单：原版是锚点旁的 portal Menu（TSX:492-516，点外部关闭）。
  /// 这里用「底部弹层」，菜单项与选中标记复用 [DshMenuItem]。
  void _openMenu(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: pal.bgLayer2,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshRadius.xl)),
      ),
      builder: (BuildContext ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(
                  InventoryPresetCopy.switcherLabel,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
              for (final AgentPresetGroup preset in presets)
                DshMenuItem(
                  pal: pal,
                  label: presetLabel(preset),
                  selected: preset.id == selected.id,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    onSelect(preset.id);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}
/// 选中预设里的行：两列网格（窄于 520 一列），卡片带状态标签 / 相位点 / 展开事实。
class _PresetCards extends StatefulWidget {
  const _PresetCards({
    required this.pal,
    required this.preset,
    required this.rows,
  });

  final DshPalette pal;
  final AgentPresetGroup preset;
  final List<AgentPresetRow> rows;

  @override
  State<_PresetCards> createState() => _PresetCardsState();
}

class _PresetCardsState extends State<_PresetCards> {
  /// 同时只展开一张（TSX:259、325-327）。
  MapEntry<String, int>? _expanded;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final List<Widget> cards = <Widget>[
      for (var i = 0; i < widget.rows.length; i++)
        _card(pal, widget.rows[i], i),
    ];
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        const double gap = 10;
        final bool twoColumns = constraints.maxWidth >= 520;
        if (!twoColumns) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (var i = 0; i < cards.length; i++) ...<Widget>[
                if (i > 0) const SizedBox(height: gap),
                cards[i],
              ],
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (var i = 0; i < cards.length; i += 2) ...<Widget>[
              if (i > 0) const SizedBox(height: gap),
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
            ],
          ],
        );
      },
    );
  }

  /// 一张行卡（PluginCard 的几何，TSX:124-178 / CSS:101-236）。
  Widget _card(DshPalette pal, AgentPresetRow row, int index) {
    final String key = 'preset:${widget.preset.id}:$index';
    final bool failed = row.fiberPhase == 'failed';
    final bool open = _expanded?.key == key;
    final (String kind, String stateText) = failed
        ? ('failed', '启动失败')
        : row.enabled == true
            ? ('enabled', '已启用')
            : row.enabled == false
                ? ('disabled', '已停用')
                : ('conditional', '条件启用');
    final List<(String, String)> facts = <(String, String)>[
      ('完整名称', row.moduleName),
      (InventoryPresetCopy.fromPreset, widget.preset.displayName ?? widget.preset.id),
      ('配置状态', stateText),
      if (row.fiberPhase != null) ('运行状态', _phaseLabel(row.fiberPhase!)),
      if (row.condition != null) ('禁用条件', row.condition!),
    ];
    return Container(
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.xl),
        border: Border.all(
          color: failed
              ? DshColors.error.withValues(alpha: 0.45)
              : open
                  ? pal.borderL3
                  : pal.borderL4,
          width: 0.5,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _expanded = open ? null : MapEntry<String, int>(key, index)),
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
                          row.displayTitle,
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
                      if (row.enabled == true && showsPhaseDot(row.fiberPhase))
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: _phaseDot(pal, row.fiberPhase!),
                        ),
                      if (kind != 'enabled')
                        _stateTag(pal, kind, stateText),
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
                  if (row.displayDescription != null) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      row.displayDescription!,
                      maxLines: open ? null : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                  ],
                  if (row.idAddsToTitle) ...<Widget>[
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: pal.modulePlatform,
                        borderRadius: BorderRadius.circular(DshRadius.xs),
                      ),
                      child: Text(
                        row.entryId!.replaceFirst(RegExp(r'^include:'), ''),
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
          if (row.metadataError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: Text(
                '包元信息错误：${row.metadataError}',
                style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
              ),
            ),
          if (open)
            Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              decoration: BoxDecoration(
                color: pal.modulePlatform,
                border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    row.moduleName,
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
              ),
            ),
        ],
      ),
    );
  }

  /// 状态标签色调（TSX:239-249 的 TAG_TONES）。
  Widget _stateTag(DshPalette pal, String kind, String text) {
    final Color background;
    final Color foreground;
    switch (kind) {
      case 'failed':
        background = DshColors.error.withValues(alpha: 0.10);
        foreground = DshColors.error;
      case 'conditional':
        background = DshColors.warn.withValues(alpha: 0.12);
        foreground = DshColors.warn;
      default:
        background = pal.modulePlatform;
        foreground = pal.labelSecondary;
    }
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
          color: foreground,
        ),
      ),
    );
  }

  /// 相位点（TSX:206-231）：pending=idle 灰，loading/unloading=进行中蓝。
  Widget _phaseDot(DshPalette pal, String phase) {
    final Color color = phase == 'pending'
        ? (pal.dark ? const Color(0xFF545557) : const Color(0xFFD4D4D4))
        : pal.businessPrimary;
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

  /// 相位名（locales.ts:37-41）。
  static String _phaseLabel(String phase) {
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

  /// 只有 pending/loading/unloading 带点（TSX:221-223）。
  static bool showsPhaseDot(String? phase) =>
      phase == 'pending' || phase == 'loading' || phase == 'unloading';
}