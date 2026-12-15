import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import '../dsh/trajectory.dart';
import 'chat_metrics.dart';
import 'markdown_math.dart';
import 'trajectory_extra.dart';
import 'trajectory_timeline.dart';
import 'trajectory_toolbar.dart';

/// 选中行底色：原版 --dsw-alias-interactive-bg-active
/// （design-platform.css:238 亮 rgba(38,49,72,0.1)、:390 暗 rgba(255,255,255,0.14)）。
const Color _rowSelectedBg = Color(0x1A263148);
const Color _rowSelectedBgDark = Color(0x24FFFFFF);

/// 轨迹视图，对齐原版 dsh-client-ui-trajectory 的 TrajectoryView + TrajectoryTable。
///
/// 结构（原版 TrajectoryView.tsx:544-615）：
///   toolbar（32 高，TrajectoryToolbar）
///   -> timeline（50 高，TrajectoryTimeline）
///   -> ledger（TrajectoryTable：两列账本 + 本地检查器）。
///
/// 账本几何（TrajectoryTable.module.css）：
///   - 事件列 122px，:lang(zh) 84px（:117-127），窄容器（container
///     max-width 620px）50px（:523-526）；
///   - 行高 30px、下边框 0.5px border-l1（:153-161）；
///   - 事件列左侧 padding 36px（:401-405）；窄容器 28px（:528-531）；
///   - kind 胶囊高 19、padding 0 5、圆角 4、10/16 w650 字距 .035em（:482-496）；
///   - kindSlot 76px、:lang(zh) 44px（:458-468），窄容器 19px（:537-539）；
///   - 内容列 padding-left 4（:477-480）；subtool 再加 26（:841-843）；
///   - 轮次标（:407-425）贴左上：字 8/10 等宽、padding 1px 5、圆角 0 0 2px、
///     底色 bg-module-platform；轮次 rail 2px（:344-358）、选中 rail 3px（:364-369）；
///   - 折叠摘要行高 20（:753-757），内容是「… + 摘要」（:775-797）；
///   - 检查器：标题行 42 高（:920-929）+ tab 条 34 高（:986-1002）+ 内容区；
///     概览是 94px + 1fr 的栅格、行高 22（:1148-1154）。
///
/// 未做（缺宿主数据 / 触屏无对应手势，见报告）：
///   - 虚拟化（原版 tanstack virtual，本实现按可见行全量构建）；
///   - 历史分页 loadOlder（内核没有分页桩，只有已加载窗口）；
///   - 请求边界圆点（需要 requests 视图，本数据层没有）；
///   - 检查器拖拽改宽、JSON 树、图片槽位、run_code 代码面板。
class TrajectoryView extends StatefulWidget {
  const TrajectoryView({
    super.key,
    required this.rows,
    required this.pal,
    required this.metrics,
    this.actualDuration = false,
    this.onActualDurationChange,
  });

  final List<TrajRow> rows;
  final DshPalette pal;

  /// 宽度轴。本视图的账本几何只依赖容器宽度（原版是 @container 查询），
  /// 所以不读它；保留这个参数是为了与现有接线（chat_page.dart:927-929
  /// 已经在传 metrics）保持一致。
  final ChatMetrics metrics;

  /// 时长投影开关的初值。
  ///
  /// 默认 false（= 序号投影）与原版一致：持久化源是
  /// createSnapshotStore(false, ...)（duration-store.ts:10）。
  /// 本客户端没有持久化层，运行期由工具栏切换。
  final bool actualDuration;
  final ValueChanged<bool>? onActualDurationChange;

  @override
  State<TrajectoryView> createState() => _TrajectoryViewState();
}

class _TrajectoryViewState extends State<TrajectoryView> {
  /// 原版四个独立状态：选中记录、选区、搜索词、三种折叠集合
  /// （TrajectoryView.tsx:141-149）。
  TrajTimeRange? _range;
  int? _selectedIndex;
  String _query = '';

  late bool _actualDuration = widget.actualDuration;

  final Set<int> _collapsedTurns = <int>{};
  final Set<String> _collapsedAssistants = <String>{};
  final Set<String> _collapsedTools = <String>{};

  /// 原版 TrajectoryView.tsx:351-353 的 mode 推导。
  /// 实际时间开关（原版 hidden）恒为 false。
  TrajTimelineMode get _mode =>
      trajTimelineModeOf(actualDuration: _actualDuration, actualTime: false);

  late TrajSearchIndex _index = TrajSearchIndex(widget.rows);
  late Map<String, int> _indexes = trajRowIndexMap(widget.rows);

  @override
  void didUpdateWidget(TrajectoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.rows, widget.rows)) {
      _index = TrajSearchIndex(widget.rows);
      _indexes = trajRowIndexMap(widget.rows);
    }
  }

  /// 当前搜索命中集合（null = 无查询），原版 searchMatchRecordIds
  /// （TrajectoryView.tsx:389-392）。
  Set<String>? get _searchMatches => _index.search(_query);

  /// 搜索命中的 1 基序号集合（原版 searchMatchIndexes，TrajectoryView.tsx:393-406）。
  Set<int>? get _searchMatchIndexes {
    final matches = _searchMatches;
    if (matches == null) return null;
    return <int>{
      for (final id in matches)
        if (_indexes[id] != null) _indexes[id]!,
    };
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final ledger = trajProjectRows(
      rows,
      searchMatches: _searchMatches,
      collapsedTurns: _collapsedTurns,
      collapsedAssistants: _collapsedAssistants,
      collapsedTools: _collapsedTools,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // 原版 @container trajectory-table (max-width: 620px) 的窄容器分支。
        final narrow = constraints.maxWidth <= 620;
        // 本应用界面是中文，事件列取 :lang(zh) 的 84（窄容器 50）。
        final eventColumnWidth = narrow ? 50.0 : 84.0;
        final kindSlotWidth = narrow ? 19.0 : 44.0;
        final eventPaddingLeft = narrow ? 28.0 : 36.0;
        return Column(
          children: [
            TrajectoryToolbar(
              pal: widget.pal,
              actualDuration: _actualDuration,
              onActualDurationChange: (value) {
                setState(() {
                  _actualDuration = value;
                  // 原版切换时长投影时清空选区（TrajectoryView.tsx:548-551）。
                  _range = null;
                });
                widget.onActualDurationChange?.call(value);
              },
              allTurnsCollapsed: _allCollapsed(_collapsibleTurns, _collapsedTurns),
              onToggleAllTurns: () => setState(() => _toggleAll(
                    _collapsibleTurns,
                    _collapsedTurns,
                    (ids) {
                      _collapsedTurns
                        ..clear()
                        ..addAll(ids.cast<int>());
                    },
                  )),
              allAssistantsCollapsed:
                  _allCollapsed(_collapsibleAssistants, _collapsedAssistants),
              onToggleAllAssistants: () => setState(() => _toggleAll(
                    _collapsibleAssistants,
                    _collapsedAssistants,
                    (ids) {
                      _collapsedAssistants
                        ..clear()
                        ..addAll(ids.cast<String>());
                    },
                  )),
              allSubCallsCollapsed:
                  _allCollapsed(_collapsibleTools, _collapsedTools),
              onToggleAllSubCalls: () => setState(() => _toggleAll(
                    _collapsibleTools,
                    _collapsedTools,
                    (ids) {
                      _collapsedTools
                        ..clear()
                        ..addAll(ids.cast<String>());
                    },
                  )),
              searchQuery: _query,
              onSearchQueryChange: (value) => setState(() => _query = value),
            ),
            TrajectoryTimeline(
              rows: rows,
              pal: widget.pal,
              mode: _mode,
              range: _range,
              selectedIndex: _selectedIndex,
              searchMatchIndexes: _searchMatchIndexes,
              onRangeChange: (range) => setState(() => _range = range),
              onRecordSelect: _selectByIndex,
              onRecordFocus: _selectByIndex,
            ),
            Expanded(
              // 原版账本为空时表格区域什么都不画（只有时间线的「无计时数据」），
              // 这里同样不编造空态文案。
              child: ledger.isEmpty
                  ? const SizedBox.shrink()
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 16),
                      itemCount: ledger.length,
                      itemBuilder: (context, i) {
                        final entry = ledger[i];
                        final previous = i == 0 ? null : ledger[i - 1];
                        final turn = trajTurnOrNull(entry.row.turn);
                        final firstOfTurn = !entry.isSummary &&
                            (previous == null ||
                                previous.isSummary ||
                                trajTurnOrNull(previous.row.turn) != turn);
                        final focusIndexes = _focusIndexes;
                        return _LedgerRowView(
                          entry: entry,
                          pal: widget.pal,
                          narrow: narrow,
                          eventColumnWidth: eventColumnWidth,
                          kindSlotWidth: kindSlotWidth,
                          eventPaddingLeft: eventPaddingLeft,
                          firstOfTurn: firstOfTurn,
                          selected: !entry.isSummary &&
                              _selectedIndex != null &&
                              _selectedIndex == _indexes[entry.row.id],
                          focused: _range == null ||
                              entry.isSummary ||
                              focusIndexes.contains(_indexes[entry.row.id]),
                          onTap: () {
                            if (entry.isSummary) {
                              _expandSummary(entry);
                              return;
                            }
                            _select(entry.row);
                          },
                          onDoubleTap: () {
                            if (entry.isSummary) {
                              _expandSummary(entry);
                              return;
                            }
                            _toggleFromDoubleTap(entry.row);
                          },
                          onLongPress: () => _focus(entry.row),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  // ---- 折叠集合（原版 TrajectoryView.tsx:433-473）----

  Set<int> get _collapsibleTurns => trajCollapsibleTurnIds(widget.rows);

  Set<String> get _collapsibleAssistants =>
      trajCollapsibleAssistantIds(widget.rows);

  Set<String> get _collapsibleTools => trajCollapsibleToolIds(widget.rows);

  bool _allCollapsed<T>(Set<T> collapsible, Set<T> collapsed) =>
      collapsible.isNotEmpty && collapsible.every(collapsed.contains);

  /// 原版 toggleAll 的语义（TrajectoryView.tsx:484-494）：全收起时全部展开，
  /// 否则全部收起。
  void _toggleAll<T>(
    Set<T> collapsible,
    Set<T> collapsed,
    void Function(Set<T>) apply,
  ) {
    final allCollapsed =
        collapsible.isNotEmpty && collapsible.every(collapsed.contains);
    apply(allCollapsed ? <T>{} : collapsible);
  }

  // ---- 选区与选中（原版 TrajectoryView.tsx:408-432）----

  Set<int> get _focusIndexes {
    final range = _range;
    if (range == null) return const <int>{};
    final model = deriveTrajectoryTimeline(widget.rows, _mode);
    return trajTimelineFocusIndexes(model, range);
  }

  void _select(TrajRow row) {
    _focus(row);
    _openInspector(row);
  }

  void _focus(TrajRow row) {
    setState(() {
      _selectedIndex = _indexes[row.id];
    });
  }

  void _selectByIndex(int index) {
    for (final row in widget.rows) {
      if (_indexes[row.id] == index) {
        _focus(row);
        return;
      }
    }
  }

  void _expandSummary(TrajLedgerRow entry) {
    setState(() {
      switch (entry.collapsedSummaryKind) {
        case TrajCollapsedKind.turn:
          final turn = trajTurnOrNull(entry.row.turn);
          if (turn != null) _collapsedTurns.remove(turn);
        case TrajCollapsedKind.assistant:
          _collapsedAssistants.remove(entry.row.id);
        case TrajCollapsedKind.tool:
          _collapsedTools.remove(entry.row.id);
        case null:
          break;
      }
    });
  }

  /// 行双击的折叠切换（原版 TrajectoryTable.tsx:2814-2837）：
  /// 该轮已收起 -> 展开；否则先看 assistant 有没有工具调用；
  /// 再看是否轮首且该轮内容行多于 1。
  void _toggleFromDoubleTap(TrajRow row) {
    final turn = trajTurnOrNull(row.turn);
    if (turn != null && _collapsedTurns.contains(turn)) {
      setState(() => _collapsedTurns.remove(turn));
      return;
    }
    if (_collapsibleAssistants.contains(row.id)) {
      setState(() => _collapsedAssistants.add(row.id));
      return;
    }
    if (turn == null) return;
    if (!trajTurnCollapsible(widget.rows, turn)) return;
    setState(() => _collapsedTurns.add(turn));
  }

  /// 打开检查器（原版是右侧面板；手机上沿用底部 sheet）。
  ///
  /// 尺寸仍按原版：标题行 42、tab 条 34；原版 details 在 max-width 760px 时
  /// 变成 92% / 420px 的浮层（TrajectoryTable.module.css:2069-2081）。
  void _openInspector(TrajRow row) {
    final turn = trajTurnOrNull(row.turn);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => FractionallySizedBox(
        heightFactor: 0.88,
        child: _TrajectoryInspector(
          row: row,
          pal: widget.pal,
          turnLabel: turn == null ? TrajText.betweenTurns : TrajText.turnLabel(turn),
        ),
      ),
    );
  }
}

/// 账本一行（原版 table tbody 的 tr + 两个 td）。
class _LedgerRowView extends StatelessWidget {
  const _LedgerRowView({
    required this.entry,
    required this.pal,
    required this.narrow,
    required this.eventColumnWidth,
    required this.kindSlotWidth,
    required this.eventPaddingLeft,
    required this.firstOfTurn,
    required this.selected,
    required this.focused,
    required this.onTap,
    required this.onDoubleTap,
    required this.onLongPress,
  });

  final TrajLedgerRow entry;
  final DshPalette pal;
  final bool narrow;
  final double eventColumnWidth;
  final double kindSlotWidth;
  final double eventPaddingLeft;
  final bool firstOfTurn;
  final bool selected;
  final bool focused;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final VoidCallback onLongPress;

  TrajRow get _row => entry.row;

  @override
  Widget build(BuildContext context) {
    final isSummary = entry.isSummary;
    final isError = !isSummary && _row.isError;
    final turn = trajTurnOrNull(_row.turn);
    return Opacity(
      // 原版 data-timeline-focus=outside 时整行 0.24
      // （TrajectoryTable.module.css:181-183）。
      opacity: focused ? 1 : 0.24,
      child: GestureDetector(
        onTap: onTap,
        onDoubleTap: onDoubleTap,
        onLongPress: onLongPress,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: entry.height,
          decoration: BoxDecoration(
            color: selected ? (pal.dark ? _rowSelectedBgDark : _rowSelectedBg) : null,
            border: Border(
              bottom: BorderSide(
                color: pal.borderL1,
                width: isSummary ? 0 : 0.5,
              ),
              // 轮首的上分隔：原版用 td::before 画 2px 线
              // （TrajectoryTable.module.css:388-399）。
              top: firstOfTurn && !isSummary
                  ? BorderSide(color: pal.borderL1, width: 1)
                  : BorderSide.none,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: eventColumnWidth,
                child: Stack(
                  children: [
                    if (!isSummary && turn != null) _rail(pal, isError),
                    if (selected && !isSummary)
                      Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: 3,
                        child: ColoredBox(
                          color: isError
                              ? TrajColors.errorPrimary(pal)
                              : TrajColors.brandPrimary(pal),
                        ),
                      ),
                    if (firstOfTurn && !isSummary)
                      Positioned(
                        left: 0,
                        top: 0,
                        child: _TurnLabel(pal: pal, turn: turn, narrow: narrow),
                      ),
                    Padding(
                      padding: EdgeInsets.only(
                        left: eventPaddingLeft,
                        right: narrow ? 3 : 4,
                      ),
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: SizedBox(
                          width: kindSlotWidth,
                          child: isSummary
                              ? const SizedBox.shrink()
                              : Align(
                                  alignment: Alignment.centerRight,
                                  child: _KindChip(
                                    pal: pal,
                                    kind: _row.kind,
                                    iconOnly: narrow,
                                  ),
                                ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(
                    left: _row.kind == TrajKind.subtool ? 26 : 4,
                    right: 8,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: isSummary
                        ? _CollapsedSummary(entry: entry, pal: pal)
                        : _RowContent(row: _row, pal: pal, narrow: narrow),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 轮次 rail：2px，颜色 color-mix(accent 22%, bg-layer-1)
  /// （TrajectoryTable.module.css:102-106 / :352-377）。
  Widget _rail(DshPalette pal, bool isError) => Positioned(
        left: 0,
        top: 0,
        bottom: 0,
        width: 2,
        child: ColoredBox(
          color: isError
              ? TrajColors.mix(TrajColors.errorPrimary(pal), pal.bgBase, 0.22)
              : TrajColors.mix(TrajColors.trajectoryAccent, pal.bgBase, 0.22),
        ),
      );
}

/// 轮次标（TrajectoryTable.module.css:407-448 + tsx:2879-2901）：
/// 字 8/10 等宽、padding 1px 5、圆角 0 0 2、底色 bg-module-platform；
/// 窄容器显示 #N，宽容器显示「第 N 轮」（tsx:2892-2899）。
class _TurnLabel extends StatelessWidget {
  const _TurnLabel({
    required this.pal,
    required this.turn,
    required this.narrow,
  });

  final DshPalette pal;
  final int? turn;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final label = turn == null ? TrajText.betweenTurns : TrajText.turnLabel(turn!);
    final compact = turn == null ? label : '#$turn';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: TrajColors.modulePlatform(pal),
        borderRadius: const BorderRadius.only(bottomRight: Radius.circular(2)),
      ),
      child: Text(
        narrow ? compact : label,
        style: TextStyle(
          fontFamily: DshFonts.code,
          fontSize: 8,
          height: 10 / 8,
          color: pal.labelTertiary,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// kind 胶囊（TrajectoryTable.module.css:482-516 + tsx:2903-2937）。
///
/// 高 19、padding 0 5、圆角 4、字 10/16 w650 字距 .035em；
/// 窄容器只留 13px 图标、容器宽 19（module.css:549-558）。
class _KindChip extends StatelessWidget {
  const _KindChip({
    required this.pal,
    required this.kind,
    required this.iconOnly,
  });

  final DshPalette pal;
  final TrajKind kind;
  final bool iconOnly;

  @override
  Widget build(BuildContext context) {
    final foreground = TrajColors.chipForeground(kind, pal);
    final background = TrajColors.chipBackground(kind, pal);
    final label = trajKindLabel(kind);
    if (iconOnly) {
      return Tooltip(
        message: label,
        child: Container(
          width: 19,
          height: 19,
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Center(child: _KindIcon(kind: kind, color: foreground)),
        ),
      );
    }
    return Container(
      height: 19,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Center(
        child: Tooltip(
          message: label,
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10,
              height: 16 / 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.35,
              color: foreground,
            ),
          ),
        ),
      ),
    );
  }
}

/// kind 图标（原版 TrajectoryTable.tsx:65-134 的七个内联 SVG，都是 13px）。
class _KindIcon extends StatelessWidget {
  const _KindIcon({required this.kind, required this.color});

  final TrajKind kind;
  final Color color;

  /// user-outline（原版 primitives 图标，viewBox 0 0 16 16）。
  static final Path _user = Path()
    ..addOval(Rect.fromCircle(center: const Offset(8, 5.5), radius: 2.75))
    ..moveTo(2.5, 14.5)
    ..cubicTo(2.5, 11.5, 5.25, 10.25, 8, 10.25)
    ..cubicTo(10.75, 10.25, 13.5, 11.5, 13.5, 14.5);

  /// info（原版 tsx:84-102 的内联图标）。
  static final Path _info = Path()
    ..addOval(Rect.fromCircle(center: const Offset(8, 8), radius: 6.7))
    ..addOval(Rect.fromCircle(center: const Offset(8, 5.5), radius: 0.85))
    ..moveTo(8, 7.75)
    ..lineTo(8, 11.15);

  /// compacted（原版 tsx:104-124 的四向箭头）。
  static final Path _compacted = Path()
    ..moveTo(2.5, 2.5)
    ..lineTo(6.25, 6.25)
    ..moveTo(3, 6.25)
    ..lineTo(6.25, 6.25)
    ..lineTo(6.25, 3)
    ..moveTo(13.5, 2.5)
    ..lineTo(9.75, 6.25)
    ..moveTo(13, 6.25)
    ..lineTo(9.75, 6.25)
    ..lineTo(9.75, 3)
    ..moveTo(2.5, 13.5)
    ..lineTo(6.25, 9.75)
    ..moveTo(3, 9.75)
    ..lineTo(6.25, 9.75)
    ..lineTo(6.25, 13)
    ..moveTo(13.5, 13.5)
    ..lineTo(9.75, 9.75)
    ..moveTo(13, 9.75)
    ..lineTo(9.75, 9.75)
    ..lineTo(9.75, 13);

  /// sparkle（原版 IconSparkleRegular 的四角星 + 小星）。
  static final Path _sparkle = Path()
    ..moveTo(8, 1.4)
    ..cubicTo(8.55, 4.2, 9.8, 5.45, 12.6, 6)
    ..cubicTo(9.8, 6.55, 8.55, 7.8, 8, 10.6)
    ..cubicTo(7.45, 7.8, 6.2, 6.55, 3.4, 6)
    ..cubicTo(6.2, 5.45, 7.45, 4.2, 8, 1.4)
    ..close()
    ..moveTo(12.3, 10.6)
    ..cubicTo(12.55, 11.9, 13.1, 12.45, 14.4, 12.7)
    ..cubicTo(13.1, 12.95, 12.55, 13.5, 12.3, 14.8)
    ..cubicTo(12.05, 13.5, 11.5, 12.95, 10.2, 12.7)
    ..cubicTo(11.5, 12.45, 12.05, 11.9, 12.3, 10.6)
    ..close();

  /// 扳手（原版 tsx:79 的路径）。
  static final Path _wrench = Path()
    ..moveTo(14, 3.3)
    ..cubicTo(14, 5.9, 11.9, 8, 9.3, 8)
    ..lineTo(4.2, 13.1)
    ..cubicTo(3.6, 13.7, 2.6, 13.7, 2, 13.1)
    ..cubicTo(1.4, 12.5, 1.4, 11.5, 2, 10.9)
    ..lineTo(7.1, 5.8)
    ..cubicTo(7.1, 3.2, 9.2, 1.1, 11.8, 1.1)
    ..lineTo(9.5, 3.4)
    ..lineTo(11.7, 5.6)
    ..lineTo(14, 3.3)
    ..close();

  /// settings-outline（system 行，原版 IconSettingsOutlineRegular）。
  static final Path _settings = Path()
    ..addOval(Rect.fromCircle(center: const Offset(8, 8), radius: 1.75))
    ..addOval(Rect.fromCircle(center: const Offset(8, 8), radius: 6.1));

  Path get _path {
    switch (kind) {
      case TrajKind.system:
        return _settings;
      case TrajKind.user:
        return _user;
      case TrajKind.context:
        return _info;
      case TrajKind.compacted:
        return _compacted;
      case TrajKind.message:
        return _sparkle;
      case TrajKind.tool:
      case TrajKind.subtool:
        return _wrench;
    }
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 13,
        height: 13,
        child: CustomPaint(
          painter: _StrokeIconPainter(path: _path, color: color),
        ),
      );
}

/// 13px 描边图标（原版描边宽 1.5，圆角端点）。
class _StrokeIconPainter extends CustomPainter {
  const _StrokeIconPainter({required this.path, required this.color});

  final Path path;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 16, size.height / 16);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_StrokeIconPainter old) =>
      old.path != path || old.color != color;
}

/// 行内容列（TrajectoryTable.tsx:2941-2979）：正文 + 可选「→ 结果」。
class _RowContent extends StatelessWidget {
  const _RowContent({
    required this.row,
    required this.pal,
    required this.narrow,
  });

  final TrajRow row;
  final DshPalette pal;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final result = row.result;
    final isTool = row.kind == TrajKind.tool || row.kind == TrajKind.subtool;
    final onlyToolCall = trajIsToolCallOnly(row);
    final display = trajListDisplayText(row);
    // 原版工具行内容强制等宽（TrajectoryTable.module.css:833-839）。
    final textStyle = TextStyle(
      fontSize: 12,
      height: 18 / 12,
      fontFamily: isTool ? DshFonts.code : null,
      color: row.isError
          ? TrajColors.errorPrimary(pal)
          : (onlyToolCall ? pal.labelTertiary : pal.labelPrimary),
    );
    final body = Row(
      children: [
        Flexible(
          flex: 3,
          child: Text(
            display,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: textStyle,
          ),
        ),
        if (result != null && !narrow) ...<Widget>[
          const SizedBox(width: 8),
          Text(
            // 原版箭头（TrajectoryTable.tsx:2968-2969），label-caption 色。
            '→',
            style: TextStyle(fontSize: 12, color: pal.labelCaption),
          ),
          const SizedBox(width: 8),
          Flexible(
            flex: 4,
            child: Text(
              result,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: row.isError
                    ? TrajColors.errorPrimary(pal)
                    : (result == TrajText.recordNoOutput
                        ? pal.labelCaption
                        : pal.labelSecondary),
              ),
            ),
          ),
        ],
      ],
    );
    // 运行中的工具行追加「执行中…」（原版状态来自 outputDetail 缺失，
    // 文案是 locales.ts:129 的 code.running）。
    if (row.running && isTool) {
      return Row(
        children: [
          Expanded(child: body),
          Text(
            TrajText.codeRunning,
            style: TextStyle(fontSize: 12, color: pal.labelCaption),
          ),
        ],
      );
    }
    return body;
  }
}

/// 折叠摘要行（TrajectoryTable.tsx:2945-2950 + module.css:775-797）：
/// 「…」label-tertiary w600，后面跟摘要文本 label-secondary 12/16。
class _CollapsedSummary extends StatelessWidget {
  const _CollapsedSummary({required this.entry, required this.pal});

  final TrajLedgerRow entry;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: entry.summaryAria,
      child: Row(
        children: [
          Text(
            '…',
            style: TextStyle(
              fontSize: 12,
              height: 16 / 12,
              fontWeight: FontWeight.w600,
              color: pal.labelTertiary,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              entry.collapsedSummary ?? '',
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 16 / 12,
                color: pal.labelSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 本地检查器（原版 TrajectoryTable.tsx 的 aside.details）。
///
/// 几何：.detailsHeader 42 高、左 12 右 8（module.css:920-929）；
/// .detailTabs 34 高、左右 8、gap 1、下边框 0.5（:986-1002）；
/// .detailTab 左右 9、选中底部 2px business 条（:1008-1039）；
/// .overview 是 94px + 1fr 栅格、行高 22、padding 0 14（:1148-1154）；
/// .noPayload 文案 padding 18px 14（:2062-2067）。
class _TrajectoryInspector extends StatefulWidget {
  const _TrajectoryInspector({
    required this.row,
    required this.pal,
    required this.turnLabel,
  });

  final TrajRow row;
  final DshPalette pal;
  final String turnLabel;

  @override
  State<_TrajectoryInspector> createState() => _TrajectoryInspectorState();
}

class _TrajectoryInspectorState extends State<_TrajectoryInspector> {
  late final List<TrajDetailTab> _tabs = trajDetailTabs(widget.row);
  late String _activeTab = _tabs.first.id;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Container(
      decoration: BoxDecoration(
        color: pal.bgBase,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(DshRadius.lg),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            _header(pal),
            _tabBar(pal),
            Expanded(child: _body(pal)),
          ],
        ),
      ),
    );
  }

  /// 标题行（TrajectoryTable.tsx:3105-3138 + module.css:920-977）：
  /// 左侧 kind 胶囊 + 位置，右侧 28x28 关闭按钮。
  Widget _header(DshPalette pal) {
    final row = widget.row;
    return Container(
      height: 42,
      padding: const EdgeInsets.only(left: 12, right: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: Row(
        children: [
          Flexible(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  height: 19,
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  decoration: BoxDecoration(
                    color: TrajColors.chipBackground(row.kind, pal),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Center(
                    child: Text(
                      trajKindLabel(row.kind),
                      style: TextStyle(
                        fontSize: 10,
                        height: 16 / 10,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.35,
                        color: TrajColors.chipForeground(row.kind, pal),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    // 原版 compacted 只显示轮次，其余是「轮次 · 分组」
                    // （TrajectoryTable.tsx:3123-3127）；本数据层没有 group，
                    // 只显示轮次。
                    widget.turnLabel,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: DshFonts.code,
                      fontSize: 11,
                      height: 16 / 11,
                      color: pal.labelTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          GestureDetector(
            onTap: () => Navigator.of(context).pop(),
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              width: 28,
              height: 28,
              child: Center(
                child: Text(
                  '×',
                  style: TextStyle(
                    fontSize: 18,
                    height: 1,
                    color: pal.labelSecondary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// tab 条（module.css:986-1039）。
  Widget _tabBar(DshPalette pal) {
    return Container(
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        itemCount: _tabs.length,
        itemBuilder: (context, i) {
          final tab = _tabs[i];
          final active = tab.id == _activeTab;
          return GestureDetector(
            onTap: () => setState(() => _activeTab = tab.id),
            behavior: HitTestBehavior.opaque,
            child: Stack(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  child: Align(
                    alignment: Alignment.center,
                    child: Text(
                      tab.label,
                      style: TextStyle(
                        fontSize: 13,
                        height: 20 / 13,
                        color: active ? pal.businessPrimary : pal.labelTertiary,
                      ),
                    ),
                  ),
                ),
                if (active)
                  Positioned(
                    left: 9,
                    right: 9,
                    bottom: 0,
                    height: 2,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: pal.businessPrimary,
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(1),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _body(DshPalette pal) {
    final row = widget.row;
    switch (_activeTab) {
      case TrajDetailTabId.overview:
        return _overview(pal, row);
      case TrajDetailTabId.rendered:
        return _markdown(pal, row.text);
      case TrajDetailTabId.raw:
        return _raw(pal, _rawText(row));
      case TrajDetailTabId.input:
        return _raw(pal, row.rawArgs ?? TrajText.recordNoPayload);
      case TrajDetailTabId.output:
        return _raw(pal, row.rawResult ?? TrajText.recordNoResult);
      case TrajDetailTabId.schema:
        return _noPayload(pal, TrajText.recordSchemaUnavailable);
      case TrajDetailTabId.timing:
        return _timing(pal, row);
      case TrajDetailTabId.systemPrompt:
        return _markdown(pal, row.text);
      default:
        return _noPayload(pal, TrajText.recordNoContent);
    }
  }

  /// 概览页（TrajectoryTable.tsx:3330-3535）。
  Widget _overview(DshPalette pal, TrajRow row) {
    final state = trajStateOf(row);
    final durationSeconds =
        row.durationMs == null ? null : row.durationMs! / 1000;
    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (row.kind == TrajKind.compacted) ...<Widget>[
            _kv(pal, TrajText.detailsStatus, trajStatusLabel(state)),
            _kv(pal, TrajText.timingDuration,
                trajFormatElapsedSeconds(durationSeconds)),
            _kv(pal, TrajText.usageTokens, '—'),
          ] else ...<Widget>[
            _kv(pal, TrajText.detailsStatus, trajStatusLabel(state)),
            if (row.kind == TrajKind.message)
              _kv(pal, TrajText.usageTokens, '—'),
            if (row.kind == TrajKind.user || row.kind == TrajKind.context)
              _kv(pal, TrajText.timingDuration,
                  trajFormatElapsedSeconds(durationSeconds)),
          ],
          if (row.kind == TrajKind.user ||
              row.kind == TrajKind.context ||
              row.kind == TrajKind.message)
            _section(
              pal,
              label: TrajText.tabPreview,
              child: _markdownPreview(pal, row.text),
            ),
          if (row.kind == TrajKind.tool ||
              row.kind == TrajKind.subtool) ...<Widget>[
            if (row.rawArgs != null)
              _section(
                pal,
                label: TrajText.tabPayload,
                child: _code(pal, row.rawArgs!),
              ),
            if (row.rawResult != null)
              _section(
                pal,
                label: TrajText.tabResult,
                child: _code(pal, row.rawResult!),
              ),
            _section(
              pal,
              label: TrajText.tabTiming,
              child: _timingPanel(pal, row, preview: true),
            ),
          ],
        ],
      ),
    );
  }

  /// 概览里的 kv 行（module.css:1148-1191）：94px + 1fr、行高 22、padding 0 14。
  Widget _kv(DshPalette pal, String label, String value) {
    return Container(
      constraints: const BoxConstraints(minHeight: 22),
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          SizedBox(
            width: 94,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelTertiary,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 概览分区（module.css:1215-1241 + :1271-1306）：24 高标题 + 预览区。
  Widget _section(
    DshPalette pal, {
    required String label,
    required Widget child,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 24,
          padding: const EdgeInsets.only(left: 14, bottom: 3),
          alignment: Alignment.bottomLeft,
          color: pal.bgBase,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              fontWeight: FontWeight.w600,
              color: pal.labelSecondary,
            ),
          ),
        ),
        child,
      ],
    );
  }

  Widget _timing(DshPalette pal, TrajRow row) {
    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 12),
      child: _timingPanel(pal, row, preview: false),
    );
  }

  /// 计时面板（原版 RecordTiming，TrajectoryTable.tsx:1661-1677）。
  ///
  /// message 走原版 AssistantTimingPanel（tsx:382-395）。本数据层没有
  /// assistantMetrics（缺 timing 快照，见报告「阻塞」），所以按原版
  /// timingRecorded=false 的分支渲染。
  Widget _timingPanel(DshPalette pal, TrajRow row, {required bool preview}) {
    if (row.kind == TrajKind.message) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _kv(pal, TrajText.timingStarted, TrajText.timingNotAvailable),
          _kv(pal, TrajText.timingTotalDuration, TrajText.timingNotRecorded),
          _kv(pal, TrajText.timingTtft, TrajText.timingNotRecorded),
          _kv(pal, TrajText.timingGeneration,
              TrajText.timingFirstTokenUnavailable),
          _kv(pal, TrajText.timingThroughputLabel, TrajText.usageNotReported),
        ],
      );
    }
    final durationSeconds =
        row.durationMs == null ? null : row.durationMs! / 1000;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _kv(pal, TrajText.timingStarted, trajFormatStartedAt(row.time)),
        _kv(pal, TrajText.timingDuration, trajFormatElapsedSeconds(durationSeconds)),
        if (!preview)
          _kv(
            pal,
            TrajText.timingSource,
            durationSeconds == null
                ? TrajText.timingNotAvailable
                : TrajText.timingSessionTimestamps,
          ),
      ],
    );
  }

  /// 原始内容页：原版 Raw 也是 Markdown 原文（rendered=false）
  /// （TrajectoryTable.tsx:3548-3559）。
  String _rawText(TrajRow row) {
    final buffer = StringBuffer(row.text);
    if (row.rawArgs != null) buffer.write('\n\n${row.rawArgs}');
    if (row.rawResult != null) buffer.write('\n\n${row.rawResult}');
    return buffer.toString();
  }

  /// 等宽原文（原版 .payload：padding 14、等宽 12/19、
  /// 底色 markdown-code-block，module.css:1690-1701）。
  Widget _raw(DshPalette pal, String text) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(14),
      child: SelectableText(
        text.isEmpty ? TrajText.recordNoContent : text,
        style: TextStyle(
          fontFamily: DshFonts.code,
          fontSize: 12,
          height: 19 / 12,
          color: pal.labelPrimary,
        ),
      ),
    );
  }

  /// JSON/参数页也走等宽文本（原版用 JsonTree，本客户端没有 JSON 树，
  /// 见报告「阻塞」）。
  Widget _code(DshPalette pal, String text) => _raw(pal, text);

  /// 预览页（原版 .markdownPreview：padding 2px 14px 8px，
  /// `ui-trajectory/src/client/TrajectoryTable.module.css:1627-1629`；
  /// 原引用写 `module.css`，检索关键词：markdownPreview）。
  Widget _markdown(DshPalette pal, String text) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
      child: _markdownBody(pal, text),
    );
  }

  Widget _markdownPreview(DshPalette pal, String text) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
      constraints: const BoxConstraints(maxHeight: 220),
      child: SingleChildScrollView(child: _markdownBody(pal, text)),
    );
  }

  Widget _markdownBody(DshPalette pal, String text) {
    final body = TextStyle(
      fontSize: 13,
      height: 20 / 13,
      color: pal.labelPrimary,
    );
    return MarkdownBody(
      data: text.isEmpty ? TrajText.recordNoContent : text,
      selectable: true,
      // rc2 数学公式：轨迹详情里的正文同样按原版语法识别与排版。
      inlineSyntaxes: const MarkdownMathSyntax().inlineSyntaxes,
      blockSyntaxes: const MarkdownMathSyntax().blockSyntaxes,
      builders: mathBuilders(
        DshMathTheme(color: pal.labelPrimary, inlineFontSize: 13, displayFontSize: 15),
      ),
      styleSheet: MarkdownStyleSheet(
        p: body,
        pPadding: EdgeInsets.zero,
        blockSpacing: 8,
        h1: body.copyWith(
          fontWeight: FontWeight.w600,
          fontSize: 16,
          height: 22 / 16,
        ),
        h2: body.copyWith(
          fontWeight: FontWeight.w600,
          fontSize: 15,
          height: 22 / 15,
        ),
        h3: body.copyWith(
          fontWeight: FontWeight.w600,
          fontSize: 14,
          height: 20 / 14,
        ),
        em: body.copyWith(fontStyle: FontStyle.italic),
        strong: body.copyWith(fontWeight: FontWeight.w600),
        code: TextStyle(
          fontFamily: DshFonts.code,
          fontSize: 12,
          height: 18 / 12,
        ),
        codeblockDecoration: BoxDecoration(
          color: TrajColors.codeBlock(pal),
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        codeblockPadding: const EdgeInsets.all(10),
        blockquoteDecoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: TrajColors.markdownCitation(pal), width: 2),
          ),
        ),
        blockquotePadding: const EdgeInsets.only(left: 6),
        listBullet: body.copyWith(color: pal.labelSecondary),
        a: body.copyWith(color: pal.businessPrimary),
        horizontalRuleDecoration: BoxDecoration(
          border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
        ),
      ),
    );
  }

  /// 无数据文案（原版 .noPayload：padding 18px 14、label-tertiary 13，
  /// module.css:2062-2067）。
  Widget _noPayload(DshPalette pal, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 18, 14, 18),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          height: 20 / 13,
          color: pal.labelTertiary,
        ),
      ),
    );
  }
}
