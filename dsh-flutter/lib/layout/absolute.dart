/// CSS position: absolute / fixed 定位解算。
///
/// 实现范围：
/// - top / left / right / bottom 的任意组合（含 auto 缺省），按 CSS 2.1 §10.3.7 / §10.6.4 的规则求解：
///   * left + right（width auto）       -> 水平拉伸
///   * top + bottom（height auto）      -> 垂直拉伸
///   * left + width / right + width     -> 固定尺寸，另一侧由 left 或 right 推导
///   * 四边都给（width/height 也有）     -> 过约束：ltr 下 left + width 优先，right / bottom 被忽略
///   * left/right 都不给                -> 使用 static position（流式布局本来分配给它的位置）
/// - 包含块（containing block）：向上找最近的 position: relative | absolute | fixed 祖先，
///   找不到则用根（root）的盒子。fixed 一律以根（视口）为包含块。
/// - 绘制顺序（paint order）：同一容器内按 CSS 层叠顺序 —— 负 z-index 在父背景之上、普通内容之下；
///   然后按 DOM 顺序绘制普通子节点；再绘制 z-index == 0 的定位子节点（DOM 顺序）；
///   最后按 z-index 升序绘制正值，相同 z-index 按 DOM 顺序。
///
/// 已知差异 / 不做的事：
/// - 不处理百分比定位、不实现 auto 的 shrink-to-fit（由 measure 层给出 intrinsic 尺寸）。
/// - 不区分 border / padding：包含块与子节点坐标都按 border box 处理。
/// - 不实现 grid/flex 内绝对定位的静态位置推导（staticX/staticY 由上层流式布局给出）。
/// - 不实现完整层叠上下文（transform / opacity / isolation 新建的 stacking context），
///   这里只做 z-index + DOM 顺序的近似：只有**定位节点**的 z-index 参与排序，
///   非定位节点即使写了 z-index 也按 DOM 顺序（浏览器同样忽略这种 z-index）。
///   普通流节点的层叠排序不在本文件，见 node.dart 的 siblingPaintOrders。
/// - 不实现 inset 简写、position: sticky。
///
/// 锚点定位（CSS Anchor Positioning）：
/// - 节点带 [LayoutNode.css] 且样式里有 position-anchor / position-area /
///   anchor() / anchor-size() 时，改走 lib/css/anchor.dart 的 [resolveAnchor]，
///   不再用上面的 top/left 规则。
/// - 锚点矩形由两层提供：调用方通过 [resolveAbsolute] 的 anchors 参数预置，
///   以及本函数在 DOM 顺序遍历时把带 anchor-name 的节点自动登记进表。
/// - 矩形类型是 css 层的 [AnchorRect]（不用 dart:ui 的 Rect，便于 dart test）。
library;

import '../css/anchor.dart';
import '../css/style.dart' show ComputedStyle;

/// CSS position 取值（子集）。static 是 Dart 保留字，故写作 staticPos。
enum CssPosition {
  /// position: static（默认，不参与绝对定位，也不是包含块）。
  staticPos,

  /// position: relative：仍在流内，但可作为子孙的包含块，并可用 top/left 做视觉偏移。
  relative,

  /// position: absolute：脱离流，包含块为最近定位祖先。
  absolute,

  /// position: fixed：脱离流，包含块为根（视口）。
  fixed,
}

/// 供 absolute 解算使用的最小布局节点模型。
///
/// 这是本文件自带的接口：若仓库里另有 lib/layout/node.dart（由其他模块维护），
/// 只需把它的字段适配成这里的 [LayoutNode] 再传入即可，本文件不反向依赖 node.dart，
/// 从而保证算法可脱离 Flutter 单测。
class LayoutNode {
  LayoutNode({
    required this.id,
    this.position = CssPosition.staticPos,
    this.top,
    this.left,
    this.right,
    this.bottom,
    this.width,
    this.height,
    this.intrinsicWidth = 0,
    this.intrinsicHeight = 0,
    this.zIndex = 0,
    this.staticX = 0,
    this.staticY = 0,
    this.css,
    this.children = const <LayoutNode>[],
  });

  /// 稳定标识（与文档节点 id 对应），用于回填结果。
  final int id;

  /// CSS position。
  final CssPosition position;

  /// CSS top；null 表示 auto。
  final double? top;

  /// CSS left；null 表示 auto。
  final double? left;

  /// CSS right；null 表示 auto。
  final double? right;

  /// CSS bottom；null 表示 auto。
  final double? bottom;

  /// CSS width；null 表示 auto（使用 [intrinsicWidth] 或由对边拉伸）。
  final double? width;

  /// CSS height；null 表示 auto（使用 [intrinsicHeight] 或由对边拉伸）。
  final double? height;

  /// width: auto 时的收缩尺寸（由 measure 层量得）。
  final double intrinsicWidth;

  /// height: auto 时的收缩尺寸（由 measure 层量得）。
  final double intrinsicHeight;

  /// CSS z-index（仅定位元素生效）。
  final int zIndex;

  /// 静态位置：父容器内容盒坐标系里，流式布局本来会给它的左上角 X。
  final double staticX;

  /// 静态位置：父容器内容盒坐标系里，流式布局本来会给它的左上角 Y。
  final double staticY;

  /// 计算后的 CSS 样式（可选）。
  ///
  /// 只有需要锚点定位（position-anchor / position-area / anchor() / anchor-size()）
  /// 或 anchor-name 登记时才需要传：本文件其余算法仍然只用上面的数值字段。
  final ComputedStyle? css;

  /// 子节点（DOM 顺序）。
  final List<LayoutNode> children;
}

/// 解算结果：相对根（视口）的绝对盒子。
class PositionedBox {
  const PositionedBox({
    required this.nodeId,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.paintOrder,
    this.anchored = false,
    this.anchorFallback,
  });

  /// 对应的 [LayoutNode.id]。
  final int nodeId;

  /// 相对根的绝对 X。
  final double x;

  /// 相对根的绝对 Y。
  final double y;

  /// 盒子宽度。
  final double width;

  /// 盒子高度。
  final double height;

  /// 全局绘制序号（越小越先绘制）；[resolveAbsolute] 返回的列表已按它升序排列。
  final int paintOrder;

  /// 该盒子是否由锚点定位解出（position-anchor / position-area / anchor()）。
  final bool anchored;

  /// 锚点定位命中的候选位置（flip-block 等）；未翻转时为 null。
  final String? anchorFallback;

  @override
  String toString() =>
      'PositionedBox(#$nodeId, x: $x, y: $y, w: $width, h: $height, paint: $paintOrder'
      '${anchored ? ', anchored${anchorFallback == null ? '' : ':$anchorFallback'}' : ''})';
}

typedef _Rect = ({double x, double y, double width, double height});

/// 解算整棵树的绝对坐标。
///
/// [rootWidth] / [rootHeight] 可覆盖根节点的量测尺寸（例如视口尺寸）。
/// 返回值已按 [PositionedBox.paintOrder] 升序排列，直接按顺序绘制即可。
List<PositionedBox> resolveAbsolute(
  LayoutNode root, {
  double? rootWidth,
  double? rootHeight,
  Map<String, AnchorRect>? anchors,
}) {
  // 锚点表：调用方预置（已布局的兄弟节点） + 遍历时自动登记的 anchor-name。
  final Map<String, AnchorRect> anchorTable = <String, AnchorRect>{};
  if (anchors != null) {
    anchorTable.addAll(anchors);
  }
  // 翻转状态表：**以 floater 节点 id 为键**而不是锚点名 —— 多个浮层可以共享同一个
  // position-anchor（图标提示、相邻卡片都常见），按锚点名做键会让后算的浮层覆盖
  // 先算的，回查时拿到别人的翻转状态；只用 anchor() 没写 position-anchor 的浮层
  // 更是写进空串键，永远查不回来。
  final Map<int, AnchorPlacement> placements = <int, AnchorPlacement>{};
  final rootRect = (
    x: 0.0,
    y: 0.0,
    width: rootWidth ?? root.width ?? root.intrinsicWidth,
    height: rootHeight ?? root.height ?? root.intrinsicHeight,
  );

  final rects = <int, _Rect>{};
  final domIndex = <int, int>{};
  final order = <LayoutNode>[];

  void walk(LayoutNode node, _Rect rect, _Rect? nearestPositioned) {
    rects[node.id] = rect;
    final ComputedStyle? css = node.css;
    if (css != null) {
      // 自己可能是别人的锚点：登记 anchor-name（同一名字以 DOM 顺序后者为准）。
      for (final String name in css.anchorName ?? const <String>[]) {
        anchorTable[name] = AnchorRect(
          left: rect.x,
          top: rect.y,
          width: rect.width,
          height: rect.height,
        );
      }
    }
    final positioned = node.position != CssPosition.staticPos;
    final childContainingBlock = positioned ? rect : nearestPositioned;
    for (var i = 0; i < node.children.length; i++) {
      final child = node.children[i];
      domIndex[child.id] = i;
      final childRect = _computeRect(
        child,
        parentContent: rect,
        containingBlock: childContainingBlock,
        rootRect: rootRect,
        anchors: anchorTable,
        placements: placements,
      );
      walk(child, childRect, childContainingBlock);
    }
  }

  walk(root, rootRect, null);
  _collectNodes(root, order);

  var seq = 0;
  final paintSeqs = <int, int>{};

  // 参与排序的 z-index：定位元素用 zIndex 字段本身；非定位元素即使写了
  // z-index 也不参与层叠（浏览器同样忽略），统一按 0 处理，再以 DOM 顺序稳定排序。
  int zOf(LayoutNode node) =>
      node.position == CssPosition.staticPos ? 0 : node.zIndex;

  int byZThenDom(LayoutNode a, LayoutNode b) {
    final byZ = zOf(a).compareTo(zOf(b));
    if (byZ != 0) return byZ;
    return (domIndex[a.id] ?? 0).compareTo(domIndex[b.id] ?? 0);
  }

  void assignPaint(LayoutNode node) {
    paintSeqs[node.id] = seq++;
    final positionedChildren = <LayoutNode>[];
    final normalChildren = <LayoutNode>[];
    for (final child in node.children) {
      if (child.position == CssPosition.staticPos) {
        normalChildren.add(child);
      } else {
        positionedChildren.add(child);
      }
    }

    final negative = positionedChildren.where((c) => zOf(c) < 0).toList()
      ..sort(byZThenDom);
    final zero = positionedChildren.where((c) => zOf(c) == 0).toList()
      ..sort(byZThenDom);
    final positive = positionedChildren.where((c) => zOf(c) > 0).toList()
      ..sort(byZThenDom);

    // 负 z-index：在父背景（父节点自身）之上、普通内容之下。
    for (final child in negative) {
      assignPaint(child);
    }
    // 普通流内容按 DOM 顺序。
    for (final child in normalChildren) {
      assignPaint(child);
    }
    // z-index: auto/0 的定位元素，DOM 顺序。
    for (final child in zero) {
      assignPaint(child);
    }
    // 正 z-index 升序。
    for (final child in positive) {
      assignPaint(child);
    }
  }

  assignPaint(root);

  final boxes = <PositionedBox>[];
  for (final node in order) {
    final rect = rects[node.id];
    if (rect == null) continue;
    boxes.add(
      PositionedBox(
        nodeId: node.id,
        x: rect.x,
        y: rect.y,
        width: rect.width,
        height: rect.height,
        paintOrder: paintSeqs[node.id] ?? 0,
        anchored: node.css != null && isAnchorPositioned(node.css!),
        anchorFallback: nodeAnchorFallback(node, placements),
      ),
    );
  }
  boxes.sort((a, b) => a.paintOrder.compareTo(b.paintOrder));
  return boxes;
}

/// 取某节点命中的锚点候选名（未翻转时为 null）。
///
/// 按**节点 id**回查该浮层自己的 placement（见 [resolveAbsolute] 里 placements
/// 的键说明），与它用 position-anchor 还是只用 anchor() 无关。
String? nodeAnchorFallback(
  LayoutNode node,
  Map<int, AnchorPlacement> placements,
) {
  final AnchorPlacement? placement = placements[node.id];
  if (placement == null || !placement.flipped) {
    return null;
  }
  return placement.fallbackName;
}
void _collectNodes(LayoutNode node, List<LayoutNode> out) {
  out.add(node);
  for (final child in node.children) {
    _collectNodes(child, out);
  }
}

_Rect _computeRect(
  LayoutNode node, {
  required _Rect parentContent,
  required _Rect? containingBlock,
  required _Rect rootRect,
  Map<String, AnchorRect>? anchors,
  Map<int, AnchorPlacement>? placements,
}) {
  final staticAbsX = parentContent.x + node.staticX;
  final staticAbsY = parentContent.y + node.staticY;

  if (node.position != CssPosition.absolute && node.position != CssPosition.fixed) {
    var x = staticAbsX;
    var y = staticAbsY;
    if (node.position == CssPosition.relative) {
      // relative：top/left 做视觉偏移，right/bottom 反向；都不影响兄弟节点的流。
      //
      // CSS 2.1 §9.4.3：同一条轴同时给了两侧时只有一侧生效 —— 本渲染器只处理
      // ltr / horizontal-tb，left、top 优先，right、bottom 被忽略。两者相加会得到
      // `left - right` 的位移，比规范更"远"。
      if (node.left != null) {
        x += node.left!;
      } else if (node.right != null) {
        x -= node.right!;
      }
      if (node.top != null) {
        y += node.top!;
      } else if (node.bottom != null) {
        y -= node.bottom!;
      }
    }
    return (
      x: x,
      y: y,
      width: node.width ?? node.intrinsicWidth,
      height: node.height ?? node.intrinsicHeight,
    );
  }

  final cb =
      node.position == CssPosition.fixed ? rootRect : (containingBlock ?? rootRect);

  // 锚点定位：带 position-anchor / position-area / anchor() 的浮层不走普通 inset 计算。
  final ComputedStyle? css = node.css;
  if (css != null && isAnchorPositioned(css)) {
    final AnchorRect cbRect = AnchorRect(
      left: cb.x,
      top: cb.y,
      width: cb.width,
      height: cb.height,
    );
    final AnchorSize floaterSize = anchoredSize(
      css,
      AnchorSize(node.width ?? node.intrinsicWidth, node.height ?? node.intrinsicHeight),
      anchors: anchors ?? const <String, AnchorRect>{},
      defaultAnchor: css.positionAnchor == null || css.positionAnchor == 'auto'
          ? null
          : anchors?[css.positionAnchor!],
    );
    final AnchorPlacement? placement = resolveAnchor(
      style: css,
      floaterSize: floaterSize,
      viewportSize: AnchorSize(rootRect.width, rootRect.height),
      anchors: anchors ?? const <String, AnchorRect>{},
      defaultAnchor: node.css?.positionAnchor == null || css.positionAnchor == 'auto'
          ? null
          : anchors?[css.positionAnchor!],
      containingBlock: cbRect,
    );
    if (placement != null) {
      placements?[node.id] = placement;
      final pos = placementPosition(placement, floaterSize, containingBlock: cbRect);
      return (
        x: cb.x + pos.left,
        y: cb.y + pos.top,
        width: floaterSize.width,
        height: floaterSize.height,
      );
    }
  }

  final horizontal = _resolveAxis(
    start: node.left,
    end: node.right,
    size: node.width,
    cbStart: cb.x,
    cbSize: cb.width,
    staticStart: staticAbsX,
    autoSize: node.intrinsicWidth,
  );
  final vertical = _resolveAxis(
    start: node.top,
    end: node.bottom,
    size: node.height,
    cbStart: cb.y,
    cbSize: cb.height,
    staticStart: staticAbsY,
    autoSize: node.intrinsicHeight,
  );

  return (
    x: horizontal.position,
    y: vertical.position,
    width: horizontal.size,
    height: vertical.size,
  );
}

({double position, double size}) _resolveAxis({
  required double? start,
  required double? end,
  required double? size,
  required double cbStart,
  required double cbSize,
  required double staticStart,
  required double autoSize,
}) {
  // 1. start + size：最明确的组合。
  if (start != null && size != null) {
    return (position: cbStart + start, size: size);
  }
  // 2. start + end -> 拉伸。
  if (start != null && end != null) {
    final stretched = cbSize - start - end;
    return (position: cbStart + start, size: stretched < 0 ? 0 : stretched);
  }
  // 3. 只有 start：另一端 auto，尺寸取收缩尺寸。
  if (start != null) {
    return (position: cbStart + start, size: autoSize);
  }
  // 4. end + size。
  if (end != null && size != null) {
    return (position: cbStart + cbSize - end - size, size: size);
  }
  // 5. 只有 end。
  if (end != null) {
    return (position: cbStart + cbSize - end - autoSize, size: autoSize);
  }
  // 6. start/end 都是 auto：用 static position；尺寸取显式值或收缩尺寸。
  return (position: staticStart, size: size ?? autoSize);
}
