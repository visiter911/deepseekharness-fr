/// Yoga 风格 flexbox 布局求解器（纯 Dart，不依赖 Flutter）。
///
/// 实现范围：
/// - flex-direction: row / row-reverse / column / column-reverse；
/// - flex-wrap: nowrap / wrap / wrap-reverse（按主轴 base size 断行，行内独立 justify）；
/// - justify-content: flex-start / flex-end / center / space-between / space-around / space-evenly；
/// - align-items / align-self: flex-start / flex-end / center / stretch（baseline 降级为 flex-start）；
/// - align-content: flex-start / flex-end / center / space-between / space-around / space-evenly / stretch；
/// - flex-grow / flex-shrink / flex-basis，按 W3C「Resolving Flexible Lengths」迭代求解：
///   * flex-shrink 的权重是 flexShrink * flexBaseSize（Yoga 语义，不是单纯按比例）；
///   * 触到 min/max 的项会被冻结，剩余自由空间在未冻结项之间重新分配；
/// - flex-basis 优先级：flexBasis > width/height > 内容 intrinsic > 0；
/// - min/max 对应轴约束先夹取 base size，再参与 grow/shrink 与交叉轴 stretch；
/// - aspect-ratio：只给一边时推导另一边（width/height 均未给时以内容宽为准推导高）；
/// - box-sizing：border-box 时 width/height 含 padding + border，content-box 时不含；
/// - gap：row-gap 用于行间（多行交叉轴），column-gap 用于列间（row 的主轴 / column 的交叉轴）；
/// - position: absolute、display: none 的子节点不参与流式布局，也不出现在结果 children 里，
///   由上层（absolute 定位解算）单独处理；
/// - 叶子内容的 intrinsic 尺寸由 [LayoutNode.measure] 回调注入（文本 / 图片等）。
///
/// 已知差异 / 不做的事：
/// - 不做 baseline 对齐（align-items / align-self: baseline 一律按 flex-start 处理）；
/// - 不做 writing-mode / direction: rtl 的完整语义（按 horizontal-tb + ltr 处理，reverse 只靠 flex-direction / wrap-reverse）；
/// - 不支持百分比 width/height/margin/padding、calc()、min-content / max-content 关键字；
/// - 不支持 align-content 的 baseline、space-* 在负自由空间下的 unsafe 溢出对齐（自由空间为负时一律按 flex-start）；
/// - 不支持 flex 简写、order（子节点顺序即 DOM 顺序）、grid、position: fixed、sticky；
/// - 不做 Yoga 的「measure 回调参与 flex 收缩」二次测量：收缩只按 flex base size 比例分配；
/// - aspect-ratio 与 stretch 同时作用时由 aspect-ratio 决定交叉轴尺寸（stretch 不生效），
///   Yoga 会回头改主轴尺寸的联动未实现；
/// - margin: auto 按 CSS Flexbox §8.1 实现：主轴 / 交叉轴上 auto 吃掉剩余空间，
///   且优先于 justify-content / align-self；auto 只影响位置，不参与尺寸计算；
/// - 结果坐标是相对父容器 border box 的左上角，与 CSS 的包含块语义一致。
library;

import 'dart:math' as math;

import 'grid.dart';
import 'measure.dart';
import 'node.dart';

/// 对一个节点树做 flexbox 布局。
///
/// 根节点的 border-box 尺寸取 style.width/height，未设置时用
/// [availableWidth] / [availableHeight]（并受 min/max 约束）。
/// 返回值坐标相对父容器；根节点自身的 x/y 恒为 0。
LayoutResult layoutTree(
  LayoutNode root,
  double availableWidth,
  double availableHeight,
) {
  final style = root.style;
  final explicitW = styleBorderBoxWidth(style);
  final explicitH = styleBorderBoxHeight(style);
  var width = explicitW ?? availableWidth;
  var height = explicitH ?? availableHeight;

  final ratio = style.aspectRatio;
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

  final laid = _layoutNode(root, width, height);
  return LayoutResult(
    x: 0,
    y: 0,
    width: laid.width,
    height: laid.height,
    children: laid.children,
  );
}

/// 流式布局中的一个 flex 项。
class _Item {
  _Item(this.node, this.isRow) : style = node.style;

  final LayoutNode node;
  final LayoutStyle style;

  /// 父容器的主轴是否水平（决定 min/max 取 width 还是 height）。
  final bool isRow;

  /// flex base size（border-box，已按 min/max 夹取）。
  double baseMain = 0;

  /// 最终主轴尺寸（border-box）。
  double mainSize = 0;

  /// 最终交叉轴尺寸（border-box）。
  double crossSize = 0;

  /// 交叉轴是否由显式尺寸 / aspect-ratio 决定（决定了能否 stretch）。
  double? explicitCross;

  /// 参与 stretch（交叉轴 auto 且没有 aspect-ratio 推导）。
  bool stretchable = false;

  /// 柔性长度求解时是否已冻结。
  bool frozen = false;

  /// 主轴方向起始 / 结束侧 margin。
  double mainMarginStart = 0;
  double mainMarginEnd = 0;

  /// 交叉轴方向起始 / 结束侧 margin。
  double crossMarginStart = 0;
  double crossMarginEnd = 0;

  /// 主轴 / 交叉轴两侧的 margin 是否为 auto（CSS 自动外边距）。
  ///
  /// auto 的语义是「把剩余空间全部吃掉」，它只影响位置不影响尺寸，
  /// 所以不能折算成 0（见 node.dart 的 marginLeftAuto 注释）。
  bool mainMarginStartAuto = false;
  bool mainMarginEndAuto = false;
  bool crossMarginStartAuto = false;
  bool crossMarginEndAuto = false;

  /// 主轴方向两侧 margin 之和。
  double get mainOuterMargins => mainMarginStart + mainMarginEnd;

  /// 交叉轴方向两侧 margin 之和。
  double get crossOuterMargins => crossMarginStart + crossMarginEnd;

  /// 主轴最小尺寸（border-box）。
  double get minMain => isRow ? (style.minWidth ?? 0) : (style.minHeight ?? 0);

  /// 主轴最大尺寸（border-box）。
  double get maxMain =>
      isRow ? (style.maxWidth ?? double.infinity) : (style.maxHeight ?? double.infinity);

  /// 交叉轴最小尺寸（border-box）。
  double get minCross => isRow ? (style.minHeight ?? 0) : (style.minWidth ?? 0);

  /// 交叉轴最大尺寸（border-box）。
  double get maxCross =>
      isRow ? (style.maxHeight ?? double.infinity) : (style.maxWidth ?? double.infinity);
}

/// 递归布局一个节点：给定它的 border-box 尺寸，算出它自身的内容布局。
///
/// 这是 flex.dart 内部递归用的入口；display: grid 的节点会分派到
/// [layoutGridBox]（见 grid.dart），其余仍走 flexbox 路径。
LayoutResult layoutNodeBox(LayoutNode node, double width, double height) =>
    _layoutNode(node, width, height);

/// 递归布局：给定节点最终的 border-box 尺寸，算出它自身的内容布局。
LayoutResult _layoutNode(LayoutNode node, double width, double height) {
  final style = node.style;
  final boxW = math.max(0.0, width);
  final boxH = math.max(0.0, height);
  // display: grid 的节点走网格布局，其余继续走 flexbox。
  if (style.isGrid) {
    return layoutGridBox(node, boxW, boxH);
  }
  final contentW = math.max(0.0, boxW - style.horizontalInsets);
  final contentH = math.max(0.0, boxH - style.verticalInsets);

  final flow = node.flowChildren;
  final children = <int, LayoutResult>{};
  if (flow.isEmpty) {
    return LayoutResult(x: 0, y: 0, width: boxW, height: boxH);
  }
  // 兄弟间的绘制名次（含脱离流的 absolute 子节点，它们的名次由渲染层用同一份
  // 规则计算；这里只为流式子节点取用）。见 node.dart 的 siblingPaintOrders。
  final Map<int, int> paintOrders = siblingPaintOrders(node.children);

  final isRow = style.isRowDirection;
  final contentMain = isRow ? contentW : contentH;
  final contentCross = isRow ? contentH : contentW;
  // CSS Flexbox 第 8 节（Gap）：row-gap 始终是行之间的间距（块轴），column-gap 是
  // 列之间的间距（行内轴），与主轴方向无关。于是 row 容器的主轴间距是 column-gap、
  // 交叉轴间距是 row-gap；column 容器正好相反。这里按实际方向取用。
  final mainGap = (isRow ? style.columnGap : style.rowGap) ?? 0.0;
  final crossGap = isRow ? (style.rowGap ?? 0.0) : (style.columnGap ?? 0.0);

  final items = <_Item>[];
  for (final child in flow) {
    final item = _Item(child, isRow);
    if (isRow) {
      item.mainMarginStart = child.style.marginLeft;
      item.mainMarginEnd = child.style.marginRight;
      item.crossMarginStart = child.style.marginTop;
      item.crossMarginEnd = child.style.marginBottom;
      item.mainMarginStartAuto = child.style.marginLeftAuto;
      item.mainMarginEndAuto = child.style.marginRightAuto;
      item.crossMarginStartAuto = child.style.marginTopAuto;
      item.crossMarginEndAuto = child.style.marginBottomAuto;
    } else {
      item.mainMarginStart = child.style.marginTop;
      item.mainMarginEnd = child.style.marginBottom;
      item.crossMarginStart = child.style.marginLeft;
      item.crossMarginEnd = child.style.marginRight;
      item.mainMarginStartAuto = child.style.marginTopAuto;
      item.mainMarginEndAuto = child.style.marginBottomAuto;
      item.crossMarginStartAuto = child.style.marginLeftAuto;
      item.crossMarginEndAuto = child.style.marginRightAuto;
    }
    item.baseMain = _flexBase(child, isRow, contentCross);
    item.baseMain = _clampMain(child.style, item.baseMain, isRow);
    item.mainSize = item.baseMain;
    items.add(item);
  }

  // 断行（nowrap 恒为一行）。
  final lines = _breakLines(items, contentMain, style, isRow, mainGap);

  // 每行独立求解柔性长度。
  for (final line in lines) {
    _resolveFlexibleLengths(line, contentMain, mainGap);
  }

  // 交叉轴：先算每行内各项的固有交叉尺寸，得到行高，再按 stretch 拉伸。
  final lineCross = <double>[];
  for (final line in lines) {
    for (final item in line) {
      item.explicitCross = _explicitCross(item.node, isRow, item.mainSize);
      item.stretchable = item.explicitCross == null;
      final hypothetical = item.explicitCross ??
          _intrinsicCross(item.node, isRow, item.mainSize, contentCross);
      item.crossSize = _clampCross(item.node.style, hypothetical, isRow);
    }
    var cross = 0.0;
    for (final item in line) {
      cross = math.max(cross, item.crossSize + item.crossOuterMargins);
    }
    lineCross.add(cross);
  }

  // 行与行之间按 align-content 分配交叉轴空间。
  final aligned = _alignLines(
    lineCross,
    contentCross,
    crossGap,
    style.alignContent,
    singleLine: !style.isMultiline,
  );

  for (var lineIndex = 0; lineIndex < lines.length; lineIndex++) {
    final line = lines[lineIndex];
    final effectiveCross = aligned.sizes[lineIndex];
    final lineOffset = aligned.offsets[lineIndex];

    // 行内 stretch。
    for (final item in line) {
      if (item.stretchable) {
        final align = _effectiveAlign(item.style.alignSelf, style.alignItems);
        if (align == 'stretch') {
          final target = effectiveCross - item.crossOuterMargins;
          item.crossSize = _clampCross(
            item.node.style,
            target < 0 ? 0 : target,
            isRow,
          );
        }
      }
    }

    final mainStarts =
        _justifyOffsets(line, contentMain, mainGap, style.justifyContent);

    for (var i = 0; i < line.length; i++) {
      final item = line[i];
      final align = _effectiveAlign(item.style.alignSelf, style.alignItems);

      var outerMain = mainStarts[i];
      var outerCross = lineOffset + _crossOffset(item, effectiveCross, align);

      // 反向主轴：从内容盒末端镜像整条项的外框。
      if (style.isMainReverse && contentMain.isFinite) {
        outerMain = contentMain -
            outerMain -
            (item.mainSize + item.mainOuterMargins);
      }
      // wrap-reverse：交叉轴从内容盒末端镜像。
      if (style.isWrapReverse && contentCross.isFinite) {
        outerCross = contentCross -
            outerCross -
            (item.crossSize + item.crossOuterMargins);
      }

      final childW = isRow ? item.mainSize : item.crossSize;
      final childH = isRow ? item.crossSize : item.mainSize;
      final borderX = isRow
          ? outerMain + item.mainMarginStart
          : outerCross + item.crossMarginStart;
      final borderY = isRow
          ? outerCross + item.crossMarginStart
          : outerMain + item.mainMarginStart;

      final laidChild = _layoutNode(item.node, childW, childH);
      children[item.node.id] = LayoutResult(
        x: style.borderLeft + style.paddingLeft + borderX,
        y: style.borderTop + style.paddingTop + borderY,
        width: childW,
        height: childH,
        children: laidChild.children,
        paintOrder: paintOrders[item.node.id] ?? 0,
      );
    }
  }

  return LayoutResult(
    x: 0,
    y: 0,
    width: boxW,
    height: boxH,
    children: children,
  );
}

/// flex base size（border-box，未夹取 min/max）。
double _flexBase(LayoutNode node, bool isRow, double contentCross) {
  final style = node.style;
  final basis = style.flexBasis;
  if (basis != null) {
    return _toBorderBox(style, basis, isRow);
  }
  final mainValue = isRow ? style.width : style.height;
  if (mainValue != null) {
    return _toBorderBox(style, mainValue, isRow);
  }
  final ratio = style.aspectRatio;
  final crossValue = isRow ? style.height : style.width;
  if (ratio != null && ratio > 0 && crossValue != null) {
    final crossBox = _toBorderBox(style, crossValue, !isRow);
    return isRow ? crossBox * ratio : crossBox / ratio;
  }

  final intrinsic = intrinsicBorderBox(
    node,
    maxWidth: isRow
        ? double.infinity
        : (contentCross.isFinite ? contentCross : double.infinity),
    maxHeight: isRow
        ? (contentCross.isFinite ? contentCross : double.infinity)
        : double.infinity,
  );
  final value = isRow ? intrinsic.width : intrinsic.height;
  return value.isFinite ? value : 0.0;
}

/// 交叉轴的显式尺寸；null 表示 auto。
double? _explicitCross(LayoutNode node, bool isRow, double mainSize) {
  final style = node.style;
  final crossValue = isRow ? style.height : style.width;
  if (crossValue != null) {
    return _toBorderBox(style, crossValue, !isRow);
  }
  final ratio = style.aspectRatio;
  if (ratio != null && ratio > 0) {
    return isRow ? mainSize / ratio : mainSize * ratio;
  }
  return null;
}

/// 交叉轴的固有尺寸（内容 / 子节点决定）。
double _intrinsicCross(
  LayoutNode node,
  bool isRow,
  double mainSize,
  double contentCross,
) {
  final intrinsic = intrinsicBorderBox(
    node,
    maxWidth: isRow
        ? mainSize
        : (contentCross.isFinite ? contentCross : double.infinity),
    maxHeight: isRow
        ? (contentCross.isFinite ? contentCross : double.infinity)
        : double.infinity,
  );
  final value = isRow ? intrinsic.height : intrinsic.width;
  return value.isFinite ? value : 0.0;
}

/// width/height/flex-basis 的 box-sizing 换算。
double _toBorderBox(LayoutStyle style, double value, bool horizontal) {
  if (style.boxSizingBorderBox) {
    return value;
  }
  return value + (horizontal ? style.horizontalInsets : style.verticalInsets);
}

/// 按主轴方向的 min/max 夹取。
double _clampMain(LayoutStyle style, double value, bool isRow) {
  final safe = value.isFinite ? value : 0.0;
  return isRow ? clampWidth(style, safe) : clampHeight(style, safe);
}

/// 按交叉轴方向的 min/max 夹取。
double _clampCross(LayoutStyle style, double value, bool isRow) {
  final safe = value.isFinite ? value : 0.0;
  return isRow ? clampHeight(style, safe) : clampWidth(style, safe);
}

/// align-self: auto 时回退到父容器 align-items。
String _effectiveAlign(String alignSelf, String alignItems) {
  if (alignSelf == 'auto' || alignSelf.isEmpty) {
    return alignItems;
  }
  return alignSelf;
}

/// 按主轴 base size 断行。
List<List<_Item>> _breakLines(
  List<_Item> items,
  double contentMain,
  LayoutStyle style,
  bool isRow,
  double mainGap,
) {
  if (items.isEmpty) {
    return <List<_Item>>[];
  }
  if (!style.isMultiline || !contentMain.isFinite) {
    return <List<_Item>>[items];
  }
  final lines = <List<_Item>>[];
  var current = <_Item>[];
  var used = 0.0;
  for (final item in items) {
    final outer = item.baseMain + item.mainOuterMargins;
    final next = current.isEmpty ? outer : used + mainGap + outer;
    if (current.isNotEmpty && next > contentMain + 0.0001) {
      lines.add(current);
      current = <_Item>[item];
      used = outer;
    } else {
      current.add(item);
      used = next;
    }
  }
  if (current.isNotEmpty) {
    lines.add(current);
  }
  return lines;
}

/// W3C「Resolving Flexible Lengths」：在单行内分配 grow / shrink。
void _resolveFlexibleLengths(
  List<_Item> line,
  double availableMain,
  double mainGap,
) {
  final count = line.length;
  if (count == 0) {
    return;
  }
  for (final item in line) {
    item.mainSize = item.baseMain;
    item.frozen = false;
  }
  if (!availableMain.isFinite) {
    return;
  }

  final gapTotal = mainGap * (count - 1);
  var baseSum = 0.0;
  var marginSum = 0.0;
  for (final item in line) {
    baseSum += item.baseMain;
    marginSum += item.mainOuterMargins;
  }
  final free = availableMain - gapTotal - marginSum - baseSum;
  final grow = free > 0.0001;
  final shrink = free < -0.0001;
  if (!grow && !shrink) {
    return;
  }

  double factorOf(_Item item) {
    if (grow) {
      return item.style.flexGrow > 0 ? item.style.flexGrow : 0.0;
    }
    if (item.style.flexShrink <= 0) {
      return 0.0;
    }
    // Yoga 语义：收缩权重 = flexShrink * flexBaseSize。
    return item.style.flexShrink * item.baseMain;
  }

  for (final item in line) {
    if (factorOf(item) <= 0) {
      item.frozen = true;
    }
  }

  for (var pass = 0; pass <= count; pass++) {
    var factorSum = 0.0;
    var frozenOuter = 0.0;
    var unfrozenMargins = 0.0;
    var unfrozenBase = 0.0;
    for (final item in line) {
      if (item.frozen) {
        frozenOuter += item.mainSize + item.mainOuterMargins;
      } else {
        factorSum += factorOf(item);
        unfrozenMargins += item.mainOuterMargins;
        unfrozenBase += item.baseMain;
      }
    }
    if (factorSum <= 0) {
      break;
    }

    final availableForUnfrozen =
        availableMain - gapTotal - frozenOuter - unfrozenMargins;
    final freeForUnfrozen = availableForUnfrozen - unfrozenBase;

    final clamped = <_Item>{};
    for (final item in line) {
      if (item.frozen) {
        continue;
      }
      final delta = freeForUnfrozen * (factorOf(item) / factorSum);
      var target = item.baseMain + delta;
      final minMain = item.minMain;
      final maxMain = item.maxMain;
      if (target < minMain - 1e-9) {
        target = minMain;
        clamped.add(item);
      } else if (target > maxMain + 1e-9) {
        target = maxMain;
        clamped.add(item);
      }
      if (target < 0) {
        target = 0;
      }
      item.mainSize = target;
    }
    if (clamped.isEmpty) {
      break;
    }
    for (final item in clamped) {
      item.frozen = true;
    }
  }
}

/// 行内主轴偏移（每项外框起点，相对内容盒主轴起点）。
List<double> _justifyOffsets(
  List<_Item> line,
  double availableMain,
  double mainGap,
  String justify,
) {
  final count = line.length;
  var used = mainGap * (count - 1);
  for (final item in line) {
    used += item.mainSize + item.mainOuterMargins;
  }
  final free = availableMain.isFinite ? availableMain - used : 0.0;
  // CSS Flexbox §8.2：自由空间为负时 space-* 退化为 flex-start；
  // flex-start / flex-end / center 仍按真实（可能为负的）自由空间对齐。
  final negative = free < 0;

  var leading = 0.0;
  var between = 0.0;
  switch (justify) {
    case 'flex-end':
    case 'end':
      leading = free;
    case 'center':
      leading = free / 2;
    case 'space-between':
      if (!negative && count > 1) {
        between = free / (count - 1);
      }
    case 'space-around':
      if (!negative) {
        leading = free / (2 * count);
        between = free / count;
      }
    case 'space-evenly':
      if (!negative) {
        leading = free / (count + 1);
        between = free / (count + 1);
      }
    default:
      break;
  }

  // CSS Flexbox §8.1「Auto margins」：主轴上任一项只要有一侧 auto，
  // justify-content 就不再生效（这里表现为 leading/between 归零），
  // 剩余空间在**所有** auto 外边距之间均分。
  //
  // 为什么必须实现：插件 CSS 里 `margin: 0 auto` 是最常见的居中写法
  // （GoalBar.module.css 的卡、TodoPanel.module.css 的根）。把它当成 0 会让
  // 这些卡片全部贴左 —— 实测目标条左边界 89、TODO 卡左边界 77，
  // 而输入卡白底是 73..302，本该居中而不是贴左。
  var autoCount = 0;
  for (final item in line) {
    if (item.mainMarginStartAuto) autoCount++;
    if (item.mainMarginEndAuto) autoCount++;
  }
  if (autoCount > 0) {
    final double autoShare = (!negative && free.isFinite) ? free / autoCount : 0.0;
    final offsetsWithAuto = <double>[];
    var autoCursor = 0.0;
    for (final item in line) {
      // 起始侧 auto 先吃一份，位置从吃掉之后算起。
      if (item.mainMarginStartAuto) autoCursor += autoShare;
      offsetsWithAuto.add(autoCursor);
      autoCursor += item.mainSize + mainGap;
      // 显式（非 auto）外边距照常占位；auto 的已在上面吃掉了。
      if (!item.mainMarginStartAuto) autoCursor += item.mainMarginStart;
      if (!item.mainMarginEndAuto) autoCursor += item.mainMarginEnd;
      if (item.mainMarginEndAuto) autoCursor += autoShare;
    }
    return offsetsWithAuto;
  }

  final offsets = <double>[];
  var cursor = leading;
  for (final item in line) {
    offsets.add(cursor);
    cursor += item.mainSize + item.mainOuterMargins + mainGap + between;
  }
  return offsets;
}

/// 单行内某项的交叉轴偏移（外框起点，相对行起点）。
double _crossOffset(_Item item, double lineCross, String align) {
  // CSS Flexbox §8.1：交叉轴上的 auto 外边距同样吃掉剩余空间，且优先于
  // align-self / align-items（两侧都 auto 时即居中）。
  //
  // 这条是 `margin: 0 auto` 在**单行 flex 容器**里的实际作用路径：
  // .host{display:flex;flex-direction:column} 的交叉轴是水平方向，
  // 子元素的 margin-left/right:auto 就落在这里而不是主轴。
  final bool startAuto = item.crossMarginStartAuto;
  final bool endAuto = item.crossMarginEndAuto;
  if (startAuto || endAuto) {
    final double freeCross = lineCross - (item.crossSize + item.crossOuterMargins);
    final double share = freeCross > 0 ? freeCross / ((startAuto ? 1 : 0) + (endAuto ? 1 : 0)) : 0.0;
    // auto 位置从吃掉的那一份之后算起；显式的起始外边距仍要占位。
    var offset = startAuto ? share : 0.0;
    if (!startAuto) offset += item.crossMarginStart;
    return offset;
  }
  switch (align) {
    case 'flex-end':
    case 'end':
      return lineCross - (item.crossSize + item.crossOuterMargins);
    case 'center':
      return (lineCross - (item.crossSize + item.crossOuterMargins)) / 2;
    case 'stretch':
    case 'flex-start':
    case 'start':
    default:
      return 0;
  }
}

/// 多行的交叉轴排布。
///
/// 返回每行的起点偏移与生效的交叉轴尺寸（align-content: stretch 会放大行高）。
({List<double> offsets, List<double> sizes}) _alignLines(
  List<double> lineCross,
  double contentCross,
  double crossGap,
  String alignContent, {
  bool singleLine = false,
}) {
  final count = lineCross.length;
  final sizes = <double>[...lineCross];
  final offsets = <double>[];
  if (count == 0) {
    return (offsets: offsets, sizes: sizes);
  }

  // CSS Flexbox §9.4：单行容器的行交叉轴尺寸就是容器内容盒的交叉轴尺寸，
  // align-content 对单行容器无效。
  if (singleLine && contentCross.isFinite) {
    sizes[0] = contentCross;
    offsets.add(0);
    return (offsets: offsets, sizes: sizes);
  }

  var total = crossGap * (count - 1);
  for (final value in sizes) {
    total += value;
  }
  final free = contentCross.isFinite ? contentCross - total : 0.0;
  final negative = free < 0;

  var leading = 0.0;
  var between = 0.0;
  switch (alignContent) {
    case 'flex-end':
    case 'end':
      leading = free;
    case 'center':
      leading = free / 2;
    case 'space-between':
      if (!negative && count > 1) {
        between = free / (count - 1);
      }
    case 'space-around':
      if (!negative) {
        leading = free / (2 * count);
        between = free / count;
      }
    case 'space-evenly':
      if (!negative) {
        leading = free / (count + 1);
        between = free / (count + 1);
      }
    case 'stretch':
      if (!negative) {
        final extra = free / count;
        for (var i = 0; i < count; i++) {
          sizes[i] += extra;
        }
      }
    default:
      break;
  }

  var cursor = leading;
  for (var i = 0; i < count; i++) {
    offsets.add(cursor);
    cursor += sizes[i] + crossGap + between;
  }
  return (offsets: offsets, sizes: sizes);
}
