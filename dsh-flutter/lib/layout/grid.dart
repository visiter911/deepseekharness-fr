/// CSS grid 布局求解器（纯 Dart，不依赖 Flutter）。
///
/// 入口：
///  - [layoutGrid]：布局一个 grid 容器，返回 [GridResult]（含轨道尺寸）；
///  - [layoutGridBox]：只返回 [LayoutResult]，供 flex.dart 的分派调用。
///
/// 实现范围：
/// - grid-template-columns / grid-template-rows：固定 px / % / fr / auto /
///   min-content / max-content / minmax(a, b) / repeat(n, ...) / repeat(auto-fit|auto-fill, ...)；
/// - grid-column / grid-row（含 start / end、负数行号、span N、1 / -1）；
/// - row-gap / column-gap（含 gap 简写展开后的两个长属性）；
/// - justify-items / align-items / justify-self（LayoutStyle 没有 justify-self，
///   按 justify-items 处理）/ align-self；
/// - justify-content / align-content（start / end / center / space-between /
///   space-around / space-evenly / stretch），默认按 start；
/// - grid-auto-flow：row / column，dense 也会被识别（重置游标）；
/// - 子项跨行跨列：auto 轨道按跨度的内容尺寸折算；
/// - 隐式轨道：超出显式轨道的项自动补 auto 轨道；
/// - display: grid 容器的 padding / border / margin 参与盒模型。
///
/// 已知差异 / 不做的事：
/// - grid-template-areas 的命名区域不做（只把原始文本保留在 ComputedStyle 里）；
/// - subgrid 按普通 auto 轨道处理；
/// - 负自由空间时不收缩 auto / max-content 轨道（宁可溢出，与浏览器的
///   min-content 收缩策略不同），且不实现 min-content 与 max-content 的区分，
///   两者都按 max-content 处理；
/// - auto-fit / auto-fill 的重复次数按「可用空间能放下几个最小轨道」估算，
///   auto-fit 的空轨道折叠只做了「不超过子项数量」的近似；
/// - 不做 grid-auto-rows / grid-auto-columns 的显式尺寸（隐式轨道一律 auto）；
/// - 不做 repeat() 的 auto-fit 空轨道完全折叠、行内 baseline 对齐；
/// - 不做 masonry、grid-template 简写的命名线；
/// - 百分比轨道以容器内容盒为基数，容器主轴尺寸无界时按 0 处理。
library;

import 'dart:math' as math;

import 'flex.dart';
import 'measure.dart';
import 'node.dart';

/// grid 容器的一次布局结果。
class GridResult {
  const GridResult({
    required this.layout,
    this.columnSizes = const <double>[],
    this.rowSizes = const <double>[],
  });

  /// 容器自身的布局结果（children 按子节点 id 索引）。
  final LayoutResult layout;

  /// 解析后的列宽（内容盒坐标）。
  final List<double> columnSizes;

  /// 解析后的行高。
  final List<double> rowSizes;

  /// 容器宽。
  double get width => layout.width;

  /// 容器高。
  double get height => layout.height;

  /// 取某个子节点的结果。
  LayoutResult? operator [](int childId) => layout.children[childId];

  /// 子节点结果表。
  Map<int, LayoutResult> get children => layout.children;

  @override
  String toString() => 'GridResult(cols: $columnSizes, rows: $rowSizes)';
}

/// 内部布局输出。
class _GridOutput {
  _GridOutput(this.layout, this.columns, this.rows);

  final LayoutResult layout;
  final List<double> columns;
  final List<double> rows;
}

/// 对一个 grid 容器做布局。
///
/// 根节点的 border-box 尺寸取 style.width/height，未设置时用
/// [availableWidth] / [availableHeight]（并受 min/max 约束）。
/// 返回的坐标相对父容器 border box；根节点自身的 x/y 恒为 0。
GridResult layoutGrid(
  LayoutNode root,
  double availableWidth,
  double availableHeight,
) {
  final LayoutStyle style = root.style;
  final double? explicitW = styleBorderBoxWidth(style);
  final double? explicitH = styleBorderBoxHeight(style);
  double width = explicitW ?? availableWidth;
  double height = explicitH ?? availableHeight;

  final double? ratio = style.aspectRatio;
  if (ratio != null && ratio > 0) {
    if (explicitW == null && explicitH != null) {
      width = explicitH * ratio;
    } else if (explicitH == null && explicitW != null) {
      height = explicitW / ratio;
    }
  }
  if (!width.isFinite) {
    width = 0;
  }
  if (!height.isFinite) {
    height = 0;
  }
  width = clampWidth(style, width);
  height = clampHeight(style, height);

  final _GridOutput out = _layoutGridContainer(root, width, height);
  return GridResult(
    layout: out.layout,
    columnSizes: out.columns,
    rowSizes: out.rows,
  );
}

/// 只返回布局结果，供 flex.dart 的 display: grid 分派使用。
LayoutResult layoutGridBox(LayoutNode node, double width, double height) =>
    _layoutGridContainer(node, width, height).layout;

/// 网格里的一个子项及其放置信息。
class _GridItem {
  _GridItem(this.node)
      : style = node.style,
        gridColumn = node.style.gridColumn,
        gridRow = node.style.gridRow;

  final LayoutNode node;
  final LayoutStyle style;
  final GridPlacement gridColumn;
  final GridPlacement gridRow;

  /// 0 基列起点。
  int colStart = 0;

  /// 跨列数。
  int colSpan = 1;

  /// 0 基行起点。
  int rowStart = 0;

  /// 跨行数。
  int rowSpan = 1;

  /// 列位置是否显式给出。
  bool colExplicit = false;

  /// 行位置是否显式给出。
  bool rowExplicit = false;

  /// 布局时使用的 border-box 宽高。
  double width = 0;
  double height = 0;
}

/// 一个方向（列 / 行）的轨道求解结果。
class _AxisResult {
  _AxisResult(this.sizes, this.offsets);

  final List<double> sizes;
  final List<double> offsets;
}

_GridOutput _layoutGridContainer(
  LayoutNode node,
  double width,
  double height,
) {
  final LayoutStyle style = node.style;
  final double boxW = math.max(0.0, width);
  final double boxH = math.max(0.0, height);
  final double contentW = math.max(0.0, boxW - style.horizontalInsets);
  final double contentH = math.max(0.0, boxH - style.verticalInsets);
  final double columnGap = style.columnGap ?? 0.0;
  final double rowGap = style.rowGap ?? 0.0;

  final List<LayoutNode> flow = node.flowChildren;
  if (flow.isEmpty) {
    // 空容器：只解析显式轨道（fr 仍按剩余空间分配），不做放置。
    final List<GridTrack> emptyColTracks = _expandTracks(
      style.gridTemplateColumns,
      contentW,
      columnGap,
      0,
    );
    final List<GridTrack> emptyRowTracks = _expandTracks(
      style.gridTemplateRows,
      contentH,
      rowGap,
      0,
    );
    final _AxisResult emptyCols = _sizeAxis(
      tracks: emptyColTracks,
      contributions: List<double>.filled(emptyColTracks.length, 0),
      available: contentW,
      gap: columnGap,
      justify: style.justifyContent,
    );
    final _AxisResult emptyRows = _sizeAxis(
      tracks: emptyRowTracks,
      contributions: List<double>.filled(emptyRowTracks.length, 0),
      available: contentH,
      gap: rowGap,
      justify: style.alignContent,
    );
    return _GridOutput(
      LayoutResult(x: 0, y: 0, width: boxW, height: boxH),
      emptyCols.sizes,
      emptyRows.sizes,
    );
  }

  final List<_GridItem> items =
      flow.map((LayoutNode child) => _GridItem(child)).toList();

  // 显式轨道（repeat 已展开）。
  final List<GridTrack> columnTracks = _expandTracks(
    style.gridTemplateColumns,
    contentW,
    columnGap,
    items.length,
  );
  final List<GridTrack> rowTracks = _expandTracks(
    style.gridTemplateRows,
    contentH,
    rowGap,
    items.length,
  );

  final int explicitCols = columnTracks.isEmpty ? 1 : columnTracks.length;
  final int explicitRows = rowTracks.isEmpty ? 1 : rowTracks.length;

  // 解析显式放置（负行号按显式轨道数换算）。
  for (final _GridItem item in items) {
    final _Line col = _resolvePlacement(item.gridColumn, explicitCols);
    final _Line row = _resolvePlacement(item.gridRow, explicitRows);
    item.colStart = col.start;
    item.colSpan = col.span;
    item.colExplicit = col.explicit;
    item.rowStart = row.start;
    item.rowSpan = row.span;
    item.rowExplicit = row.explicit;
  }

  final String autoFlow = style.gridAutoFlow.toLowerCase();
  final bool rowFlow = !autoFlow.contains('column');
  final bool dense = autoFlow.contains('dense');

  final _GridShapeP shape = _placeItems(
    items,
    explicitCols,
    explicitRows,
    rowFlow: rowFlow,
    dense: dense,
  );

  // 补齐隐式轨道。
  final List<GridTrack> cols = <GridTrack>[
    ...columnTracks,
    for (int i = columnTracks.length; i < shape.columns; i++) GridTrack.autoTrack,
  ];
  final List<GridTrack> rows = <GridTrack>[
    ...rowTracks,
    for (int i = rowTracks.length; i < shape.rows; i++) GridTrack.autoTrack,
  ];

  // 列：先按 max-content 汇总内容贡献，再按 fr / auto 求解。
  final List<double> colContrib = _columnContributions(items, cols.length);
  final _AxisResult columns = _sizeAxis(
    tracks: cols,
    contributions: colContrib,
    available: contentW,
    gap: columnGap,
    justify: style.justifyContent,
  );

  // 列宽确定后，逐项算可用宽度与内容高度，再汇总行贡献。
  final List<double> rowContrib = _rowContributions(
    items,
    columns,
    rows.length,
    columnGap,
    rowGap,
  );
  final _AxisResult rowAxis = _sizeAxis(
    tracks: rows,
    contributions: rowContrib,
    available: contentH,
    gap: rowGap,
    justify: style.alignContent,
  );

  final Map<int, LayoutResult> children = <int, LayoutResult>{};
  // 兄弟间的绘制名次：网格项同样要带 z-index，否则 grid 容器里的浮层会被
  // 后面的兄弟盖住（见 node.dart 的 siblingPaintOrders）。
  final Map<int, int> paintOrders = siblingPaintOrders(node.children);
  final double originX = style.borderLeft + style.paddingLeft;
  final double originY = style.borderTop + style.paddingTop;

  for (final _GridItem item in items) {
    final LayoutStyle childStyle = item.style;
    final double areaW = _spanSize(columns.sizes, item.colStart, item.colSpan, columnGap);
    final double areaH = _spanSize(rowAxis.sizes, item.rowStart, item.rowSpan, rowGap);
    final double areaX = item.colStart < columns.offsets.length
        ? columns.offsets[item.colStart]
        : _offsetFallback(columns, item.colStart, columnGap);
    final double areaY = item.rowStart < rowAxis.offsets.length
        ? rowAxis.offsets[item.rowStart]
        : _offsetFallback(rowAxis, item.rowStart, rowGap);

    final double marginW = childStyle.marginLeft + childStyle.marginRight;
    final double marginH = childStyle.marginTop + childStyle.marginBottom;

    final String justify = _effectiveJustify(
      childStyle.justifySelf,
      style.justifyItems,
    );
    final String align = _effectiveAlign(
      childStyle.alignSelf,
      style.alignItems,
    );

    final double usableW = math.max(0.0, areaW - marginW);
    final double usableH = math.max(0.0, areaH - marginH);

    final IntrinsicSize intrinsic = intrinsicBorderBox(
      item.node,
      maxWidth: usableW.isFinite ? usableW : double.infinity,
      maxHeight: usableH.isFinite ? usableH : double.infinity,
    );

    // ignore: avoid_print
    final double itemW = _resolveItemSize(
    explicit: styleBorderBoxWidth(childStyle),
      intrinsic: intrinsic.width,
      usable: usableW,
      align: justify,
      clamp: (double value) => clampWidth(childStyle, value),
    );
    final double itemH = _resolveItemSize(
      explicit: styleBorderBoxHeight(childStyle),
      intrinsic: intrinsic.height,
      usable: usableH,
      align: align,
      clamp: (double value) => clampHeight(childStyle, value),
    );

    final double offX = _alignOffset(usableW, itemW, justify);
    final double offY = _alignOffset(usableH, itemH, align);

    item.width = itemW;
    item.height = itemH;

    final LayoutResult laidChild = layoutNodeBox(item.node, itemW, itemH);
    children[item.node.id] = LayoutResult(
      x: originX + areaX + childStyle.marginLeft + offX,
      y: originY + areaY + childStyle.marginTop + offY,
      width: itemW,
      height: itemH,
      children: laidChild.children,
      paintOrder: paintOrders[item.node.id] ?? 0,
    );
  }

  return _GridOutput(
    LayoutResult(x: 0, y: 0, width: boxW, height: boxH, children: children),
    columns.sizes,
    rowAxis.sizes,
  );
}

/// 解析后的一条网格线（0 基起点 + 跨度 + 是否显式）。
class _Line {
  const _Line(this.start, this.span, this.explicit);

  final int start;
  final int span;
  final bool explicit;
}

/// 网格形状：实际列数 / 行数。
class _GridShapeP {
  const _GridShapeP(this.columns, this.rows);

  final int columns;
  final int rows;
}

/// 把 grid-column / grid-row 换算成 0 基起点与跨度。
///
/// [trackCount] 是显式轨道数（用于负数行号与 -1 的换算）。
_Line _resolvePlacement(GridPlacement placement, int trackCount) {
  final int? startLine = placement.start;
  final int? endLine = placement.end;
  if (startLine == null && endLine == null) {
    return const _Line(0, 1, false);
  }
  // CSS 里共有 trackCount + 1 条线：正数 1 基，-1 是最后一条线。
  int lineToIndex(int line) {
    if (line > 0) {
      return line - 1;
    }
    return trackCount + 1 + line;
  }

  if (startLine != null && endLine != null) {
    final int startIdx = math.max(0, lineToIndex(startLine));
    final int endIdx = lineToIndex(endLine);
    var span = endIdx - startIdx;
    if (span < 1) {
      span = 1;
    }
    return _Line(startIdx, span, true);
  }
  if (startLine != null) {
    return _Line(math.max(0, lineToIndex(startLine)), math.max(1, placement.span), true);
  }
  final int endIdx = lineToIndex(endLine!);
  final int span = math.max(1, placement.span);
  return _Line(math.max(0, endIdx - span), span, true);
}

/// 自动放置：返回补齐后的列数 / 行数。
_GridShapeP _placeItems(
  List<_GridItem> items,
  int explicitCols,
  int explicitRows, {
  required bool rowFlow,
  required bool dense,
}) {
  int columns = math.max(1, explicitCols);
  int rows = math.max(1, explicitRows);
  final Set<int> occupied = <int>{};

  bool isFree(int col, int row, int spanC, int spanR) {
    for (int dr = 0; dr < spanR; dr++) {
      for (int dc = 0; dc < spanC; dc++) {
        if (occupied.contains(_key(col + dc, row + dr))) {
          return false;
        }
      }
    }
    return true;
  }

  void occupy(_GridItem item) {
    for (int dr = 0; dr < item.rowSpan; dr++) {
      for (int dc = 0; dc < item.colSpan; dc++) {
        occupied.add(_key(item.colStart + dc, item.rowStart + dr));
      }
    }
    columns = math.max(columns, item.colStart + item.colSpan);
    rows = math.max(rows, item.rowStart + item.rowSpan);
  }

  // 第一轮：行列都显式的（按文档顺序）。
  for (final _GridItem item in items) {
    if (item.colExplicit && item.rowExplicit) {
      occupy(item);
    }
  }

  // 主轴（row flow 时是列）上的游标。
  int cursorMajor = 0;
  int cursorMinor = 0;

  _GridItem? findAutoInRow(int row, _GridItem item, int majorCount) {
    for (int col = 0; col + item.colSpan <= majorCount; col++) {
      if (isFree(col, row, item.colSpan, item.rowSpan)) {
        item.colStart = col;
        item.rowStart = row;
        return item;
      }
    }
    return null;
  }

  _GridItem? findAutoInColumn(int col, _GridItem item, int minorCount) {
    for (int row = 0; row + item.rowSpan <= minorCount; row++) {
      if (isFree(col, row, item.colSpan, item.rowSpan)) {
        item.colStart = col;
        item.rowStart = row;
        return item;
      }
    }
    return null;
  }

  if (rowFlow) {
    // 第二轮：列显式、行自动。
    for (final _GridItem item in items) {
      if (!item.colExplicit || item.rowExplicit) {
        continue;
      }
      if (item.colStart + item.colSpan > columns) {
        columns = item.colStart + item.colSpan;
      }
      int row = 0;
      while (!isFree(item.colStart, row, item.colSpan, item.rowSpan)) {
        row++;
        if (row > 4096) {
          break;
        }
      }
      item.rowStart = row;
      occupy(item);
    }
    // 第三轮：行显式、列自动。
    for (final _GridItem item in items) {
      if (item.colExplicit || !item.rowExplicit) {
        continue;
      }
      final _GridItem? placed = findAutoInRow(item.rowStart, item, columns);
      if (placed == null) {
        item.colStart = columns;
        columns += item.colSpan;
      }
      occupy(item);
    }
    // 第四轮：完全自动。
    if (dense) {
      cursorMajor = 0;
      cursorMinor = 0;
    }
    for (final _GridItem item in items) {
      if (item.colExplicit || item.rowExplicit) {
        continue;
      }
      if (dense) {
        cursorMajor = 0;
        cursorMinor = 0;
      }
      bool placed = false;
      for (int guard = 0; guard < 4096 && !placed; guard++) {
        if (cursorMinor + item.colSpan > columns) {
          cursorMajor++;
          cursorMinor = 0;
          continue;
        }
        if (isFree(cursorMinor, cursorMajor, item.colSpan, item.rowSpan)) {
          item.colStart = cursorMinor;
          item.rowStart = cursorMajor;
          occupy(item);
          cursorMinor += item.colSpan;
          if (cursorMinor >= columns) {
            cursorMajor++;
            cursorMinor = 0;
          }
          placed = true;
        } else {
          cursorMinor++;
        }
      }
      if (!placed) {
        item.colStart = 0;
        item.rowStart = rows;
        occupy(item);
      }
    }
  } else {
    // column flow：转置同一套逻辑。
    for (final _GridItem item in items) {
      if (item.colExplicit || !item.rowExplicit) {
        continue;
      }
      if (item.rowStart + item.rowSpan > rows) {
        rows = item.rowStart + item.rowSpan;
      }
      int col = 0;
      while (!isFree(col, item.rowStart, item.colSpan, item.rowSpan)) {
        col++;
        if (col > 4096) {
          break;
        }
      }
      item.colStart = col;
      occupy(item);
    }
    for (final _GridItem item in items) {
      if (!item.colExplicit || item.rowExplicit) {
        continue;
      }
      final _GridItem? placed = findAutoInColumn(item.colStart, item, rows);
      if (placed == null) {
        item.rowStart = rows;
        rows += item.rowSpan;
      }
      occupy(item);
    }
    if (dense) {
      cursorMajor = 0;
      cursorMinor = 0;
    }
    for (final _GridItem item in items) {
      if (item.colExplicit || item.rowExplicit) {
        continue;
      }
      if (dense) {
        cursorMajor = 0;
        cursorMinor = 0;
      }
      bool placed = false;
      for (int guard = 0; guard < 4096 && !placed; guard++) {
        if (cursorMinor + item.rowSpan > rows) {
          cursorMajor++;
          cursorMinor = 0;
          continue;
        }
        if (isFree(cursorMajor, cursorMinor, item.colSpan, item.rowSpan)) {
          item.colStart = cursorMajor;
          item.rowStart = cursorMinor;
          occupy(item);
          cursorMinor += item.rowSpan;
          if (cursorMinor >= rows) {
            cursorMajor++;
            cursorMinor = 0;
          }
          placed = true;
        } else {
          cursorMinor++;
        }
      }
      if (!placed) {
        item.rowStart = 0;
        item.colStart = columns;
        occupy(item);
      }
    }
  }

  return _GridShapeP(columns, rows);
}

int _key(int col, int row) => row * 100000 + col;

/// repeat() 展开（含 auto-fit / auto-fill 的估算次数）。
List<GridTrack> _expandTracks(
  List<GridTrack> declared,
  double available,
  double gap,
  int itemCount,
) {
  final List<GridTrack> out = <GridTrack>[];
  void emit(GridTrack track) {
    if (out.length >= 1000) {
      return;
    }
    if (track.kind == 'repeat') {
      final List<GridTrack> inner = track.tracks;
      int count = track.repeatCount;
      if (count <= 0) {
        final bool autoFit = count == -1;
        count = _autoRepeatCount(inner, available, gap);
        if (autoFit && itemCount > 0) {
          count = math.min(count, math.max(1, itemCount));
        }
      }
      for (int i = 0; i < count; i++) {
        for (final GridTrack child in inner) {
          emit(child);
        }
      }
      return;
    }
    out.add(track);
  }

  for (final GridTrack track in declared) {
    emit(track);
  }
  return out;
}

int _autoRepeatCount(List<GridTrack> inner, double available, double gap) {
  // 百分比轨道的下限要靠容器主轴尺寸换算，所以 available 必须传下去：
  // repeat(auto-fit, minmax(50%, 1fr)) 传 0 会得到 unit<=0 而被判成 1 次重复。
  var minTrack = 0.0;
  for (final GridTrack track in inner) {
    minTrack += _trackMinContentPx(track, available);
  }
  if (!available.isFinite || available <= 0) {
    return 1;
  }
  final double unit = minTrack + gap;
  if (unit <= 0) {
    return 1;
  }
  final int count = ((available + gap) / unit).floor();
  return count < 1 ? 1 : math.min(count, 1000);
}

/// 轨道在给定可用空间下的下限（用于 auto-fit / auto-fill 估算）。
double _trackMinContentPx(GridTrack track, double available) {
  switch (track.kind) {
    case 'fixed':
      return track.size;
    case 'percent':
      return available.isFinite ? track.percent / 100.0 * available : 0;
    case 'minmax':
      return track.min == null ? 0 : _trackMinContentPx(track.min!, available);
    default:
      return 0;
  }
}

/// 单条轨道在没有内容贡献时的基准尺寸。
double _trackBase(GridTrack track, double available, double contribution) {
  switch (track.kind) {
    case 'fixed':
      return math.max(0.0, track.size);
    case 'percent':
      return available.isFinite ? math.max(0.0, track.percent / 100.0 * available) : 0.0;
    case 'minmax':
      final GridTrack? min = track.min;
      final GridTrack? max = track.max;
      final double minBase = min == null ? 0.0 : _trackBase(min, available, contribution);
      if (max == null) {
        return minBase;
      }
      if (max.kind == 'fraction') {
        return minBase;
      }
      if (max.isContentSized) {
        return math.max(minBase, contribution);
      }
      final double limit = _trackBase(max, available, contribution);
      return math.max(minBase, math.min(contribution, limit));
    case 'fraction':
      // fr 轨道的基准是 0（剩余空间按 fr 权重分配）；
      // 容器尺寸无界时退化为内容尺寸。
      return available.isFinite && available > 0 ? 0.0 : contribution;
    default:
      return contribution;
  }
}

/// fr 权重（非 fr 轨道返回 0）。
double _trackFr(GridTrack track) {
  switch (track.kind) {
    case 'fraction':
      return track.fr;
    case 'minmax':
      return track.max == null ? 0 : _trackFr(track.max!);
    default:
      return 0;
  }
}

/// 轨道是否可被 justify-content: stretch 拉伸。
bool _trackGrowable(GridTrack track) {
  switch (track.kind) {
    case 'auto':
    case 'minContent':
    case 'maxContent':
    case 'subgrid':
      return true;
    case 'minmax':
      return track.max != null && track.max!.isContentSized;
    default:
      return false;
  }
}

/// 列方向的 max-content 内容贡献（每个轨道一条）。
List<double> _columnContributions(List<_GridItem> items, int columnCount) {
  final List<double> contrib = List<double>.filled(columnCount, 0);
  for (final _GridItem item in items) {
    final LayoutStyle style = item.style;
    final double explicit = styleBorderBoxWidth(style) ?? -1;
    final double intrinsic = explicit >= 0
        ? explicit
        : intrinsicBorderBox(item.node, maxWidth: double.infinity).width;
    final double outer =
        intrinsic + style.marginLeft + style.marginRight;
    if (item.colSpan <= 1) {
      if (item.colStart < columnCount) {
        contrib[item.colStart] = math.max(contrib[item.colStart], outer);
      }
    } else {
      final int last =
          math.min(columnCount - 1, item.colStart + item.colSpan - 1);
      contrib[last] = math.max(contrib[last], outer);
    }
  }
  return contrib;
}

/// 行方向的 max-content 内容贡献（列宽已确定后计算）。
List<double> _rowContributions(
  List<_GridItem> items,
  _AxisResult columns,
  int rowCount,
  double columnGap,
  double rowGap,
) {
  final List<double> contrib = List<double>.filled(rowCount, 0);
  for (final _GridItem item in items) {
    final LayoutStyle style = item.style;
    // 跨列项的可用宽度必须含内部列间距，否则 colSpan>1 的条会少算
    // (colSpan-1)*columnGap，被误判换行（行高偏大）。
    final double areaW =
        _spanSize(columns.sizes, item.colStart, item.colSpan, columnGap);
    final double marginW = style.marginLeft + style.marginRight;
    final double intrinsicH = styleBorderBoxHeight(style) ??
        intrinsicBorderBox(
          item.node,
          maxWidth: math.max(0.0, areaW - marginW),
        ).height;
    final double outer = intrinsicH + style.marginTop + style.marginBottom;
    if (item.rowSpan <= 1) {
      if (item.rowStart < rowCount) {
        contrib[item.rowStart] = math.max(contrib[item.rowStart], outer);
      }
    } else {
      final int last = math.min(rowCount - 1, item.rowStart + item.rowSpan - 1);
      contrib[last] = math.max(contrib[last], outer);
    }
  }
  return contrib;
}

/// 求解一个方向的轨道尺寸与偏移（含 justify-content / align-content）。
_AxisResult _sizeAxis({
  required List<GridTrack> tracks,
  required List<double> contributions,
  required double available,
  required double gap,
  required String? justify,
}) {
  final int count = tracks.length;
  final List<double> sizes = List<double>.filled(count, 0);
  final List<double> frs = List<double>.filled(count, 0);
  final List<bool> growable = List<bool>.filled(count, false);
  final bool availableFinite = available.isFinite;

  for (int i = 0; i < count; i++) {
    final GridTrack track = tracks[i];
    final double contribution = i < contributions.length ? contributions[i] : 0.0;
    sizes[i] = _trackBase(track, available, contribution);
    frs[i] = availableFinite ? _trackFr(track) : 0.0;
    growable[i] = _trackGrowable(track);
  }

  var fixedTotal = gap * math.max(0, count - 1);
  for (final double size in sizes) {
    fixedTotal += size;
  }
  final double free = availableFinite ? available - fixedTotal : 0.0;

  var frSum = 0.0;
  for (final double fr in frs) {
    frSum += fr;
  }
  if (free > 0.0001 && frSum > 0) {
    for (int i = 0; i < count; i++) {
      if (frs[i] > 0) {
        sizes[i] += free * frs[i] / frSum;
      }
    }
  }

  final _Aligned aligned = _alignTracks(
    sizes: sizes,
    growable: growable,
    gap: gap,
    available: available,
    justify: justify ?? 'normal',
  );

  return _AxisResult(aligned.sizes, aligned.offsets);
}

/// 轨道对齐结果。
class _Aligned {
  const _Aligned(this.sizes, this.offsets);

  final List<double> sizes;
  final List<double> offsets;
}

/// 按 justify-content / align-content 分配轨道之外的剩余空间。
///
/// 缺省值按 CSS Grid 的初始值 `normal` 解释：对 grid 容器等价于 `stretch`，
/// 即 auto 轨道吃掉剩余空间（插件里 `grid-template-columns: auto auto` 与
/// 纯隐式列的容器都依赖这条）。`flex-start` 会把这些轨道压成内容宽。
_Aligned _alignTracks({
  required List<double> sizes,
  required List<bool> growable,
  required double gap,
  required double available,
  required String justify,
}) {
  final int count = sizes.length;
  final List<double> outSizes = <double>[...sizes];
  final List<double> offsets = <double>[];
  if (count == 0) {
    return _Aligned(outSizes, offsets);
  }
  var used = gap * (count - 1);
  for (final double size in outSizes) {
    used += size;
  }
  final double free = available.isFinite ? available - used : 0.0;

  var leading = 0.0;
  var between = 0.0;
  if (free > 0.0001) {
    switch (justify) {
      case 'normal':
      case 'stretch':
        var growCount = 0;
        for (final bool can in growable) {
          if (can) {
            growCount++;
          }
        }
        if (growCount > 0) {
          final double each = free / growCount;
          for (int i = 0; i < count; i++) {
            if (growable[i]) {
              outSizes[i] += each;
            }
          }
        }
      case 'flex-end':
      case 'end':
      case 'right':
        leading = free;
      case 'center':
        leading = free / 2;
      case 'space-between':
        if (count > 1) {
          between = free / (count - 1);
        }
      case 'space-around':
        leading = free / (2 * count);
        between = free / count;
      case 'space-evenly':
        leading = free / (count + 1);
        between = free / (count + 1);
      default:
        break;
    }
  }

  var cursor = leading;
  for (int i = 0; i < count; i++) {
    offsets.add(cursor);
    cursor += outSizes[i] + gap + between;
  }
  return _Aligned(outSizes, offsets);
}

/// 跨 start..start+span-1 的轨道总尺寸（含内部间距）。
double _spanSize(List<double> sizes, int start, int span, double gap) {
  var total = 0.0;
  for (int i = start; i < start + span; i++) {
    if (i >= 0 && i < sizes.length) {
      total += sizes[i];
    }
  }
  if (span > 1) {
    total += gap * (span - 1);
  }
  return total;
}

/// join 轨道起点（轨道数不足时按 gap 顺延，用于极端越界情况）。
double _offsetFallback(_AxisResult axis, int index, double gap) {
  if (axis.offsets.isEmpty) {
    return 0;
  }
  final double lastOffset = axis.offsets.last;
  final double lastSize = axis.sizes.isEmpty ? 0 : axis.sizes.last;
  final int missing = index - (axis.offsets.length - 1);
  return lastOffset + lastSize + gap * missing;
}

/// 子项在网格区域内的尺寸。
double _resolveItemSize({
  required double? explicit,
  required double intrinsic,
  required double usable,
  required String align,
  required double Function(double) clamp,
}) {
  if (explicit != null) {
    return math.max(0.0, clamp(explicit));
  }
  if (align == 'stretch') {
    return math.max(0.0, clamp(usable));
  }
  final double value = intrinsic.isFinite ? intrinsic : 0.0;
  return math.max(0.0, clamp(math.min(value, usable)));
}

/// justify-items / justify-self 的生效值（auto 时回退到 justify-items）。
String _effectiveJustify(String? justifySelf, String? justifyItems) {
  final String self = (justifySelf ?? 'auto').trim().toLowerCase();
  if (self != 'auto' && self.isNotEmpty) {
    return self;
  }
  final String items = (justifyItems ?? 'stretch').trim().toLowerCase();
  return items.isEmpty ? 'stretch' : items;
}

/// align-self: auto 时回退到父容器 align-items。
String _effectiveAlign(String? alignSelf, String? alignItems) {
  final String self = (alignSelf ?? 'auto').trim().toLowerCase();
  if (self != 'auto' && self.isNotEmpty) {
    return self;
  }
  final String items = (alignItems ?? 'stretch').trim().toLowerCase();
  return items.isEmpty ? 'stretch' : items;
}

/// 子项在区域内的起点偏移。
double _alignOffset(double usable, double size, String align) {
  final double free = usable - size;
  if (free <= 0) {
    return 0;
  }
  switch (align) {
    case 'flex-end':
    case 'end':
    case 'self-end':
    case 'right':
    case 'bottom':
      return free;
    case 'center':
      return free / 2;
    case 'stretch':
    case 'start':
    case 'flex-start':
    case 'self-start':
    case 'left':
    case 'top':
    default:
      return 0;
  }
}
