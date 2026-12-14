import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'trajectory_extra.dart';

/// 轨迹页工具栏，逐条对照原版 TrajectoryToolbar。
///
/// 原版依据：
/// - ui-trajectory/src/client/TrajectoryToolbar.tsx:57-58：role=toolbar、aria-label=toolbar.aria
///   （「轨迹工具栏」）；
/// - ui-trajectory/src/client/TrajectoryToolbar.module.css:1-11：sticky 顶栏、min-height 32
///   （ui-trajectory/src/client/views.module.css:6 的 --dsh-trajectory-toolbar-height）、
///   下边框 0.5px border-l2、底色 bg-layer-1；
/// - ui-trajectory/src/client/TrajectoryToolbar.module.css:13-22：内层 padding 4px 6px、
///   gap: 4px 8px、flex-wrap: wrap；
/// - ui-trajectory/src/client/TrajectoryToolbar.module.css:24-31：动作组 gap 2px；
/// - ui-trajectory/src/client/TrajectoryToolbar.tsx:61-79：只有一颗「时长」toggle（20 高、
///   padding 0 7px、gap 4、圆角 radius-sm、字号 12、12px 时钟图标），
///   aria-pressed=actualDuration，title 在「使用实际时长」与「使用等宽操作」
///   之间翻转，文案恒为「时长」——原版没有「等宽」这颗独立按钮；
/// - ui-trajectory/src/client/TrajectoryToolbar.tsx:80-92：实际时间开关 role=switch 但 hidden
///   （.control[hidden] display:none，ui-trajectory/src/client/TrajectoryToolbar.module.css:93-95），界面不可见，
///   所以本实现不渲染它；
/// - ui-trajectory/src/client/TrajectoryToolbar.tsx:93-131：三个「全部收起」按钮（20 高、padding 0 5px、
///   圆角 radius-sm、14/14 等宽字形 + 12 号文案）；
/// - ui-trajectory/src/client/TrajectoryToolbar.module.css:181-230：搜索框 flex 0 1 164px / min 84、
///   高 22、padding 0 6、gap 4、0.5px border-l4、圆角 radius-sm、
///   底色 bg-layer-2、11px 搜索图标、输入 12/16。
class TrajectoryToolbar extends StatefulWidget {
  const TrajectoryToolbar({
    super.key,
    required this.pal,
    required this.actualDuration,
    required this.onActualDurationChange,
    required this.allTurnsCollapsed,
    required this.onToggleAllTurns,
    required this.allAssistantsCollapsed,
    required this.onToggleAllAssistants,
    required this.allSubCallsCollapsed,
    required this.onToggleAllSubCalls,
    required this.searchQuery,
    required this.onSearchQueryChange,
  });

  final DshPalette pal;

  /// 时长投影是否为「实际时长」（原版 actualDuration）。
  final bool actualDuration;
  final ValueChanged<bool> onActualDurationChange;

  final bool allTurnsCollapsed;
  final VoidCallback onToggleAllTurns;
  final bool allAssistantsCollapsed;
  final VoidCallback onToggleAllAssistants;
  final bool allSubCallsCollapsed;
  final VoidCallback onToggleAllSubCalls;

  final String searchQuery;
  final ValueChanged<String> onSearchQueryChange;

  @override
  State<TrajectoryToolbar> createState() => _TrajectoryToolbarState();
}

class _TrajectoryToolbarState extends State<TrajectoryToolbar> {
  late final TextEditingController _search =
      TextEditingController(text: widget.searchQuery);

  @override
  void didUpdateWidget(TrajectoryToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部清空/回填搜索词时同步输入框（原版是受控 input）。
    if (widget.searchQuery != _search.text) {
      _search.text = widget.searchQuery;
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Container(
      // 原版 .root：sticky、min-height 32（不是固定高度，折行会长高）。
      constraints: const BoxConstraints(minHeight: 32),
      decoration: BoxDecoration(
        color: pal.bgBase,
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      // 原版 .inner 的 padding: 4px 6px。
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      child: LayoutBuilder(
        builder: (context, c) {
          // 原版 .search 是 flex: 0 1 164px + min-width: 84px：
          // 够宽取 164，不够就压到 84（剩下给左侧动作组）。
          final searchWidth = _searchWidth(c.maxWidth);
          // gap: 4px 8px（列 8、行 4）由 Wrap 的 spacing/runSpacing 表达。
          return Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _actions(pal),
              _SearchBox(
                pal: pal,
                width: searchWidth,
                controller: _search,
                onChanged: widget.onSearchQueryChange,
              ),
            ],
          );
        },
      ),
    );
  }

  /// 搜索框宽度。原版 flex-basis 164（:183）/ min-width 84（:185）
  /// （ui-trajectory/src/client/TrajectoryToolbar.module.css:181-185）。
  double _searchWidth(double available) {
    final actions = _measureActionsWidth(context);
    final remaining = available - actions - 8;
    if (remaining >= 164) return 164;
    if (remaining <= 84) return 84;
    return remaining;
  }

  /// 动作组的总宽度（按钮宽 + 2px 间隔），按原版尺寸算出。
  double _measureActionsWidth(BuildContext context) {
    const gap = 2.0;
    // .toggle：padding 0 7px + 图标 12 + gap 4 + 文案（ui-trajectory/src/client/TrajectoryToolbar.module.css:33-46）。
    final toggle = 7.0 * 2 + 12 + 4 + _textWidth(context, TrajText.toolbarDuration);
    final widths = <double>[
      toggle,
      for (final label in <String>[
        TrajText.toolbarTurns,
        TrajText.toolbarCalls,
        TrajText.toolbarSubCalls,
      ])
        // .action：padding 0 5px + 图标 14 + gap 4 + 文案（ui-trajectory/src/client/TrajectoryToolbar.module.css:149-162）。
        5.0 * 2 + 14 + 4 + _textWidth(context, label),
    ];
    return widths.reduce((a, b) => a + b) + gap * (widths.length - 1);
  }

  /// 12px 文案在正文系统字体下的宽度（.toggle/.action 都是 12 号）。
  double _textWidth(BuildContext context, String text) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: 12,
          height: 16 / 12,
          color: widget.pal.labelTertiary,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    return painter.width;
  }

  Widget _actions(DshPalette pal) {
    return Wrap(
      // 原版 .actions gap: 2px（ui-trajectory/src/client/TrajectoryToolbar.module.css:30）。
      spacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _Toggle(
          pal: pal,
          // 原版文案恒为 toolbar.duration（ui-trajectory/src/client/locales.ts:10）；
          // 两种语义只在 title 与 aria-pressed 上区分（tsx:64-78）。
          label: TrajText.toolbarDuration,
          active: widget.actualDuration,
          tooltip: widget.actualDuration
              ? TrajText.toolbarUseEqualWidth
              : TrajText.toolbarUseActualDuration,
          onTap: () => widget.onActualDurationChange(!widget.actualDuration),
        ),
        _Action(
          pal: pal,
          label: TrajText.toolbarTurns,
          collapsed: widget.allTurnsCollapsed,
          tooltip: widget.allTurnsCollapsed
              ? TrajText.toolbarExpandTurns
              : TrajText.toolbarCollapseTurns,
          onTap: widget.onToggleAllTurns,
        ),
        _Action(
          pal: pal,
          label: TrajText.toolbarCalls,
          collapsed: widget.allAssistantsCollapsed,
          tooltip: widget.allAssistantsCollapsed
              ? TrajText.toolbarExpandCalls
              : TrajText.toolbarCollapseCalls,
          onTap: widget.onToggleAllAssistants,
        ),
        _Action(
          pal: pal,
          label: TrajText.toolbarSubCalls,
          collapsed: widget.allSubCallsCollapsed,
          tooltip: widget.allSubCallsCollapsed
              ? TrajText.toolbarExpandSubCalls
              : TrajText.toolbarCollapseSubCalls,
          onTap: widget.onToggleAllSubCalls,
        ),
      ],
    );
  }
}

/// 时长 toggle：原版 .toggle（ui-trajectory/src/client/TrajectoryToolbar.module.css:33-58）+ tsx:61-79。
///
/// 高 20、padding 0 7px、gap 4、圆角 radius-sm、字 12；选中时
/// 底色 interactive-bg-hover、字色 label-primary，未选中 label-tertiary。
class _Toggle extends StatelessWidget {
  const _Toggle({
    required this.pal,
    required this.label,
    required this.active,
    required this.tooltip,
    required this.onTap,
  });

  final DshPalette pal;
  final String label;
  final bool active;
  final String tooltip;
  final VoidCallback onTap;

  /// 原版时钟图标（tsx:69-77）：viewBox 0 0 16 16 的圆 + 指针，
  /// stroke-width 1.25（ui-trajectory/src/client/TrajectoryToolbar.module.css:65-73）。
  static final Path _clock = Path()
    ..addOval(Rect.fromCircle(center: const Offset(8, 8), radius: 5.25))
    ..moveTo(8, 4.75)
    ..lineTo(8, 8)
    ..lineTo(10.25, 9.5);

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      toggled: active,
      child: Tooltip(
        message: tooltip,
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: 20,
            padding: const EdgeInsets.symmetric(horizontal: 7),
            decoration: BoxDecoration(
              color: active ? pal.interactiveHover : Colors.transparent,
              borderRadius: BorderRadius.circular(DshRadius.sm),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                DshIcon(
                  path: _clock,
                  viewBox: const [0, 0, 16, 16],
                  size: 12,
                  strokeWidth: 1.25,
                  color: active ? pal.labelPrimary : pal.labelTertiary,
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: active ? pal.labelPrimary : pal.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「全部收起」按钮：原版 .action（ui-trajectory/src/client/TrajectoryToolbar.module.css:149-179）
/// + tsx:93-131。
///
/// 高 20、padding 0 5px、圆角 radius-sm、字 12；图标是 14/14 等宽字形
/// （.actionIcon，ui-trajectory/src/client/TrajectoryToolbar.module.css:176-179，颜色 label-tertiary）。
class _Action extends StatelessWidget {
  const _Action({
    required this.pal,
    required this.label,
    required this.collapsed,
    required this.tooltip,
    required this.onTap,
  });

  final DshPalette pal;
  final String label;
  final bool collapsed;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      toggled: collapsed,
      child: Tooltip(
        message: tooltip,
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: 20,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  // 原版 tsx:102/115/128：收起态是 ⊞（意思是可展开），否则 ⊟。
                  collapsed ? '⊞' : '⊟',
                  style: TextStyle(
                    fontFamily: DshFonts.code,
                    fontSize: 14,
                    height: 14 / 14,
                    color: pal.labelTertiary,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 搜索框：原版 .search + .searchInput
/// （ui-trajectory/src/client/TrajectoryToolbar.module.css:181-230）。
///
/// 容器高 22、padding 0 6、gap 4、0.5px border-l4、圆角 radius-sm、
/// 底色 bg-layer-2；输入 12/16 label-primary、占位 label-caption；
/// 前置 11px 搜索图标。
class _SearchBox extends StatelessWidget {
  const _SearchBox({
    required this.pal,
    required this.width,
    required this.controller,
    required this.onChanged,
  });

  final DshPalette pal;
  final double width;
  final TextEditingController controller;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: 22,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: pal.bgLayer2,
          borderRadius: BorderRadius.circular(DshRadius.sm),
          border: Border.all(color: pal.borderL4, width: 0.5),
        ),
        child: Row(
          children: [
            DshIcon(
              path: DshIcons.search,
              viewBox: DshIcons.searchVb,
              size: 11,
              color: pal.labelCaption,
            ),
            const SizedBox(width: 4),
            Expanded(
              child: TextField(
                controller: controller,
                onChanged: onChanged,
                cursorColor: pal.businessPrimary,
                style: TextStyle(
                  fontSize: 12,
                  height: 16 / 12,
                  color: pal.labelPrimary,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  isCollapsed: true,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: EdgeInsets.zero,
                  hintText: TrajText.toolbarSearchPlaceholder,
                  hintStyle: TextStyle(
                    fontSize: 12,
                    height: 16 / 12,
                    color: pal.labelCaption,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}