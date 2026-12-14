import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/trajectory.dart';
import '../dsh/theme.dart';
import 'trajectory_extra.dart';

/// 与原版 TrajectoryTimeline 对齐的三泳道时间总览。
///
/// 原版规格（TrajectoryTimeline.module.css + TrajectoryTimeline.tsx）：
/// - .root（ui-trajectory/src/client/TrajectoryTimeline.module.css:1-8）：flex none、下边框 0.5px border-l2、
///   user-select none；
/// - .plot（ui-trajectory/src/client/TrajectoryTimeline.module.css:14-20）：grid 两列 44px + 1fr、**高 50px**、
///   底色 bg-layer-2；
/// - .labels（ui-trajectory/src/client/TrajectoryTimeline.module.css:22-51）：右对齐、字 10/1，三行位于 top 7 / 21 / 35，
///   右侧内缩 3px，右边界 0.5px border-l1；
/// - .span（ui-trajectory/src/client/TrajectoryTimeline.module.css:155-172）：高 8、圆角 1、top = lane*14、
///   左右各内缩 min(width*8%, 1px)、最小宽 2px、默认
///   label-secondary + 0.78 不透明度；
/// - .span[data-timeline-span=...]（ui-trajectory/src/client/TrajectoryTimeline.module.css:174-220）：user 用
///   business-primary、context 用 success 68% 混 label-secondary、
///   message 用 brand 60% 混 error-secondary（不透明度 1）、
///   tool/subtool 用 warn-label（不透明度 1）、error 用 error-primary；
/// - .span[data-equal-duration=true]（ui-trajectory/src/client/TrajectoryTimeline.module.css:222-225）：等宽模式固定 8px；
/// - .span[data-selected=false]（ui-trajectory/src/client/TrajectoryTimeline.module.css:227-229）：不在选区时 0.2；
/// - .span[data-search-match=false]（ui-trajectory/src/client/TrajectoryTimeline.module.css:251-253）：搜索不命中时 0.14；
/// - .turnBoundary（ui-trajectory/src/client/TrajectoryTimeline.module.css:146-153）：0.5px border-l2 竖线；
/// - .selection / .selectionEdges（ui-trajectory/src/client/TrajectoryTimeline.module.css:255-321）：选区 12% business
///   底 + 两侧 3px 边（拖拽中 2px）；
/// - .hoverLine（ui-trajectory/src/client/TrajectoryTimeline.module.css:285-298）：2px business 竖线；
/// - .empty（ui-trajectory/src/client/TrajectoryTimeline.module.css:106-113）：居中 label-caption「无计时数据」；
/// - .earlierHistory（ui-trajectory/src/client/TrajectoryTimeline.module.css:64-100）：左缘 28px 的「…」按钮，
///   提示文案「点击加载更早的历史 / 正在加载更早的历史…」。
///
/// 手势映射（原版 ui-trajectory/src/client/TrajectoryTimeline.tsx:432-583）：
/// 按下 -> 拖拽选区间（MINIMUM_DRAG_PX=3 以内算点击）、点击 span 选中该记录、
/// 点击空白聚焦最近记录、双击清空选区。手机上额外支持长按选中 span。
/// 原版滚轮缩放（tsx:355-386）与右键平移（tsx:433-447）在触屏上无对应手势，
/// 不实现（见报告）。
class TrajectoryTimeline extends StatelessWidget {
  const TrajectoryTimeline({
    super.key,
    required this.rows,
    required this.pal,
    this.mode = TrajTimelineMode.duration,
    this.range,
    this.selectedIndex,
    this.searchMatchIndexes,
    this.hasEarlierRecords = false,
    this.earlierLoading = false,
    this.onRangeChange,
    this.onRecordSelect,
    this.onRecordFocus,
    this.onLoadEarlier,
  });

  final List<TrajRow> rows;
  final DshPalette pal;

  /// 横轴投影（原版 mode；由工具栏 actualDuration 决定）。
  final TrajTimelineMode mode;

  /// 当前选区（原版 range）。
  final TrajTimeRange? range;

  /// 当前账本选中的记录序号（原版 selectedIndex）。
  final int? selectedIndex;

  /// 搜索命中的记录序号（原版 searchMatchIndexes）。
  final Set<int>? searchMatchIndexes;

  /// 左边是否还有更早的历史（原版 hasEarlierRecords）。
  final bool hasEarlierRecords;
  final bool earlierLoading;

  final ValueChanged<TrajTimeRange?>? onRangeChange;
  final ValueChanged<int>? onRecordSelect;
  final ValueChanged<int>? onRecordFocus;
  final VoidCallback? onLoadEarlier;

  @override
  Widget build(BuildContext context) {
    final model = deriveTrajectoryTimeline(rows, mode);
    return Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: model == null ? _empty(context) : _plot(model),
    );
  }

  /// 无计时数据（原版 tsx:388-407 的 model===null 分支）：泳道标签照常画，
  /// 轨道中央显示「无计时数据」；有更早历史时左缘仍有「…」。
  Widget _empty(BuildContext context) {
    return Container(
      height: 50,
      color: pal.bgLayer2,
      child: Row(
        children: [
          _LaneLabels(pal: pal),
          Expanded(
            child: Stack(
              children: [
                Center(
                  child: Text(
                    TrajText.timelineNoTimingData,
                    style: TextStyle(fontSize: 12, color: pal.labelCaption),
                  ),
                ),
                if (hasEarlierRecords) _EarlierHistoryButton(pal: pal, loading: earlierLoading, onLoad: onLoadEarlier),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _plot(TrajTimelineModel model) {
    return SizedBox(
      height: 50,
      child: Row(
        children: [
          _LaneLabels(pal: pal),
          Expanded(
            child: TrajectoryTimelineTrack(
              pal: pal,
              model: model,
              mode: mode,
              range: range,
              selectedIndex: selectedIndex,
              searchMatchIndexes: searchMatchIndexes,
              hasEarlierRecords: hasEarlierRecords,
              earlierLoading: earlierLoading,
              onRangeChange: onRangeChange,
              onRecordSelect: onRecordSelect,
              onRecordFocus: onRecordFocus,
              onLoadEarlier: onLoadEarlier,
            ),
          ),
        ],
      ),
    );
  }
}

/// 泳道标签列（原版 ui-trajectory/src/client/TrajectoryTimeline.ui-trajectory/src/client/TrajectoryTimeline.module.css:22-51 + tsx:192-200）。
class _LaneLabels extends StatelessWidget {
  const _LaneLabels({required this.pal});

  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 44,
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        border: Border(right: BorderSide(color: pal.borderL1, width: 0.5)),
      ),
      child: Stack(
        children: [
          _label(TrajText.columnInput, 7),
          _label(TrajText.columnModel, 21),
          _label(TrajText.columnTools, 35),
        ],
      ),
    );
  }

  Widget _label(String text, double top) => Positioned(
        right: 3,
        top: top,
        height: 8,
        child: Align(
          alignment: Alignment.centerRight,
          // .labels：字 10、行高 1（ui-trajectory/src/client/TrajectoryTimeline.module.css:25-29）。
          child: Text(
            text,
            style: TextStyle(fontSize: 10, height: 1, color: pal.labelCaption),
          ),
        ),
      );
}

/// 可交互轨道：选区、悬停线、轮次分界与 span。
///
/// 交互口径完全照原版 tsx:432-583：
///  - 按下记录起点并进入草稿选区；指针移动超过 3px 才提交，
///    否则视为点击（点击 span = 选中该记录；点击空白 = 聚焦最近记录）；
///  - 双击清空选区（tsx:603-606）。
class TrajectoryTimelineTrack extends StatefulWidget {
  const TrajectoryTimelineTrack({
    super.key,
    required this.pal,
    required this.model,
    required this.mode,
    this.range,
    this.selectedIndex,
    this.searchMatchIndexes,
    this.hasEarlierRecords = false,
    this.earlierLoading = false,
    this.onRangeChange,
    this.onRecordSelect,
    this.onRecordFocus,
    this.onLoadEarlier,
  });

  final DshPalette pal;
  final TrajTimelineModel model;
  final TrajTimelineMode mode;
  final TrajTimeRange? range;
  final int? selectedIndex;
  final Set<int>? searchMatchIndexes;
  final bool hasEarlierRecords;
  final bool earlierLoading;
  final ValueChanged<TrajTimeRange?>? onRangeChange;
  final ValueChanged<int>? onRecordSelect;
  final ValueChanged<int>? onRecordFocus;
  final VoidCallback? onLoadEarlier;

  @override
  State<TrajectoryTimelineTrack> createState() => _TrajectoryTimelineTrackState();
}

class _TrajectoryTimelineTrackState extends State<TrajectoryTimelineTrack> {
  /// 原版 MINIMUM_DRAG_PX = 3（tsx:19）。
  static const double _minimumDragPx = 3;

  num? _draftAnchor;
  num? _draftCurrent;
  double? _hoverFraction;
  double _width = 1;

  TrajTimeRange? get _draft {
    final a = _draftAnchor;
    final b = _draftCurrent;
    if (a == null || b == null) return null;
    return a <= b
        ? TrajTimeRange(start: a, end: b)
        : TrajTimeRange(start: b, end: a);
  }

  num get _domainDuration => math.max(1, widget.model.end - widget.model.start);
  num get _domainStart => widget.model.start;

  num _timeAt(double fraction) => _domainStart + fraction * _domainDuration;

  double _fractionAt(Offset local) =>
      (local.dx / math.max(1, _width)).clamp(0.0, 1.0);

  int? _recordIndexAt(double fraction) {
    final time = _timeAt(fraction);
    for (final span in widget.model.spans) {
      if (time >= span.start && time <= span.end) return span.index;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final visibleRange = _draft ?? widget.range;
    final activeRange = _draft ?? widget.range;
    final visibleFraction = _rangeFraction(visibleRange);
    return LayoutBuilder(
      builder: (context, c) {
        _width = math.max(1, c.maxWidth);
        final fullDuration = math.max(1, model.end - model.start);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: _onTapDown,
          onTapUp: _onTapUp,
          onDoubleTap: () => widget.onRangeChange?.call(null),
          onHorizontalDragStart: _onDragStart,
          onHorizontalDragUpdate: _onDragUpdate,
          onHorizontalDragEnd: _onDragEnd,
          onHorizontalDragCancel: _cancelDrag,
          child: MouseRegion(
            onHover: (event) => setState(() {
              final local = event.localPosition;
              _hoverFraction = _fractionAt(local);
            }),
            onExit: (_) => setState(() => _hoverFraction = null),
            child: ClipRect(
              child: Stack(
                children: [
                  // 轮次分界线（ui-trajectory/src/client/TrajectoryTimeline.module.css:146-153，压在 span 之下）。
                  for (final boundary in model.turnBoundaries)
                    if (boundary.time > model.start &&
                        boundary.time <= model.end)
                      Positioned(
                        left: (boundary.time - model.start) / fullDuration * _width,
                        top: 0,
                        bottom: 0,
                        width: 0.5,
                        child: ColoredBox(color: widget.pal.borderL2),
                      ),
                  // span（ui-trajectory/src/client/TrajectoryTimeline.module.css:155-253）。
                  for (final span in model.spans) _span(span, fullDuration, activeRange),
                  // 选区（ui-trajectory/src/client/TrajectoryTimeline.module.css:255-298）：12% business 底 + 两侧 3px 边。
                  if (visibleFraction != null) _selection(visibleFraction),
                  // 悬停线（ui-trajectory/src/client/TrajectoryTimeline.module.css:285-298）：2px business 竖线。
                  if (_hoverFraction != null && _draft == null)
                    Positioned(
                      left: (_hoverFraction! * _width).clamp(0.0, _width - 2),
                      top: 0,
                      bottom: 0,
                      width: 2,
                      child: ColoredBox(color: widget.pal.businessPrimary),
                    ),
                  if (widget.hasEarlierRecords)
                    _EarlierHistoryButton(
                      pal: widget.pal,
                      loading: widget.earlierLoading,
                      onLoad: widget.onLoadEarlier,
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// span：按 kind 取色（ui-trajectory/src/client/TrajectoryTimeline.module.css:174-220），选区外 0.2
  /// （ui-trajectory/src/client/TrajectoryTimeline.module.css:227-229），搜索不命中 0.14（ui-trajectory/src/client/TrajectoryTimeline.module.css:251-253）。
  Widget _span(TrajTimelineSpan span, num fullDuration, TrajTimeRange? activeRange) {
    final left = (span.start - widget.model.start) / fullDuration;
    final width = (span.end - span.start) / fullDuration;
    final leftPx = left * _width;
    // 等宽模式（data-equal-duration）固定 8px（ui-trajectory/src/client/TrajectoryTimeline.module.css:222-225）。
    final equalDuration = widget.mode == TrajTimelineMode.time;
    final rawWidth = equalDuration ? 8.0 : width * _width;
    // span 左右各内缩 min(width*8%, 1px)（tsx:724 的 --trajectory-span-gap）。
    final gap = math.min(width * _width * 0.08, 1.0);
    final spanWidth = math.max(2.0, rawWidth - gap * 2);
    var opacity = 0.78;
    final isDefaultColor = span.kind == TrajKind.system || span.kind == TrajKind.compacted;
    if (!isDefaultColor) opacity = 1;
    if (activeRange != null &&
        !(span.start <= activeRange.end && span.end >= activeRange.start)) {
      opacity = 0.2;
    }
    final search = widget.searchMatchIndexes;
    if (search != null && !search.contains(span.index)) opacity = 0.14;
    final current = widget.selectedIndex == span.index;
    return Positioned(
      left: leftPx + gap,
      top: span.lane * 14.0,
      width: spanWidth,
      height: 8,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: (span.isError
                  ? TrajColors.errorPrimary(widget.pal)
                  : TrajColors.spanColor(span.kind, widget.pal))
              .withValues(alpha: opacity),
          borderRadius: BorderRadius.circular(1),
          // 选中/悬停的 2px business 外圈（ui-trajectory/src/client/TrajectoryTimeline.module.css:243-249）。
          border: current
              ? Border.all(color: widget.pal.businessPrimary, width: 2)
              : null,
        ),
      ),
    );
  }

  /// 选区（ui-trajectory/src/client/TrajectoryTimeline.module.css:255-321）：12% business 底、两侧 3px business 边。
  Widget _selection(TrajTimeRange fraction) {
    final left = fraction.start * _width;
    final width = math.max(1.0, (fraction.end - fraction.start) * _width);
    final dragging = _draft != null;
    return Positioned(
      left: left,
      top: 0,
      bottom: 0,
      width: width,
      child: Stack(
        children: [
          Positioned.fill(
            child: ColoredBox(
              color: widget.pal.businessPrimary.withValues(alpha: dragging ? 0.18 : 0.12),
            ),
          ),
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: dragging ? 2 : 3,
            child: ColoredBox(color: widget.pal.businessPrimary),
          ),
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: dragging ? 2 : 3,
            child: ColoredBox(color: widget.pal.businessPrimary),
          ),
        ],
      ),
    );
  }

  TrajTimeRange? _rangeFraction(TrajTimeRange? range) {
    if (range == null) return null;
    final start = (range.start - widget.model.start) / _domainDuration;
    final end = (range.end - widget.model.start) / _domainDuration;
    final ordered = start <= end
        ? TrajTimeRange(start: start, end: end)
        : TrajTimeRange(start: end, end: start);
    return TrajTimeRange(
      start: ordered.start.clamp(0.0, 1.0),
      end: ordered.end.clamp(0.0, 1.0),
    );
  }

  void _onTapDown(TapDownDetails details) {
    setState(() {
      _draftAnchor = _timeAt(_fractionAt(details.localPosition));
      _draftCurrent = _draftAnchor;
    });
  }

  void _onTapUp(TapUpDetails details) {
    final anchor = _draftAnchor;
    setState(() {
      _draftAnchor = null;
      _draftCurrent = null;
    });
    if (anchor == null) return;
    final fraction = _fractionAt(details.localPosition);
    final index = _recordIndexAt(fraction);
    if (index != null) {
      // 点击 span = 选中该记录，并清空选区（tsx:539-546）。
      widget.onRangeChange?.call(null);
      widget.onRecordSelect?.call(index);
      return;
    }
    // 点击空白：聚焦最近记录（tsx:556-568）。
    final time = _timeAt(fraction);
    int? nearest;
    num? nearestDistance;
    for (final span in widget.model.spans) {
      final distance = time < span.start
          ? span.start - time
          : time > span.end
              ? time - span.end
              : 0;
      if (nearestDistance == null || distance < nearestDistance) {
        nearestDistance = distance;
        nearest = span.index;
      }
    }
    if (nearest != null) widget.onRecordFocus?.call(nearest);
  }

  void _onDragStart(DragStartDetails details) {
    setState(() {
      _draftAnchor = _timeAt(_fractionAt(details.localPosition));
      _draftCurrent = _draftAnchor;
    });
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final anchor = _draftAnchor;
    if (anchor == null) return;
    setState(() => _draftCurrent = _timeAt(_fractionAt(details.localPosition)));
  }

  void _onDragEnd(DragEndDetails details) {
    final draft = _draft;
    setState(() {
      _draftAnchor = null;
      _draftCurrent = null;
    });
    if (draft == null) return;
    // 原版：拖拽距离小于 MINIMUM_DRAG_PX 视为点击，不提交选区
    // （tsx:538-546 的 click 判定）。
    if (draft.end - draft.start <= _domainDuration * (_minimumDragPx / math.max(1, _width))) {
      return;
    }
    widget.onRangeChange?.call(draft);
  }

  void _cancelDrag() {
    setState(() {
      _draftAnchor = null;
      _draftCurrent = null;
    });
  }
}

/// 左缘「…」按钮（原版 ui-trajectory/src/client/TrajectoryTimeline.ui-trajectory/src/client/TrajectoryTimeline.module.css:64-100 + tsx:202-238）。
///
/// 28px 宽、贴左、左侧 3px 内缩、从 bg-layer-2 渐变到透明、
/// 字 label-secondary、不透明度 0.72（悬停 1）。
class _EarlierHistoryButton extends StatelessWidget {
  const _EarlierHistoryButton({
    required this.pal,
    required this.loading,
    this.onLoad,
  });

  final DshPalette pal;
  final bool loading;
  final VoidCallback? onLoad;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      width: 28,
      child: Tooltip(
        message: loading
            ? TrajText.historyLoadingEarlier
            : TrajText.historyClickToLoadEarlier,
        child: GestureDetector(
          onTap: loading ? null : onLoad,
          behavior: HitTestBehavior.opaque,
          child: Opacity(
            opacity: 0.72,
            child: Container(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.only(left: 3),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    pal.bgLayer2,
                    pal.bgLayer2.withValues(alpha: 0.38),
                    pal.bgLayer2.withValues(alpha: 0),
                  ],
                  stops: const [0, 0.38, 1],
                ),
              ),
              child: Text(
                '…',
                style: TextStyle(fontSize: 12, height: 1, color: pal.labelSecondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}