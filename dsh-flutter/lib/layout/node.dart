/// Yoga 风格 flexbox 布局引擎的输入模型（纯 Dart，不依赖 Flutter）。
///
/// 本文件只放数据结构和取值辅助，刻意不依赖 lib/css/ 的 ComputedStyle：
/// 解析层把计算后的 CSS 值适配成 [LayoutStyle] 再建树即可。
///
/// 求解器见 flex.dart，intrinsic（第一趟）测量见 measure.dart。
library;

/// 网格轨道定义（布局层视角，与 lib/css 的 GridTrack 解耦，长度已换算成 px）。
///
/// [kind] 取值：fixed | percent | fraction | auto | minContent | maxContent |
/// minmax | repeat | subgrid。lib/layout/grid.dart 负责解释这些轨道。
class GridTrack {
  const GridTrack({
    required this.kind,
    this.size = 0,
    this.percent = 0,
    this.fr = 0,
    this.min,
    this.max,
    this.repeatCount = 0,
    this.tracks = const <GridTrack>[],
  });

  /// auto 轨道。
  static const GridTrack autoTrack = GridTrack(kind: 'auto');

  /// 轨道类型。
  final String kind;

  /// fixed 轨道的 px 长度。
  final double size;

  /// percent 轨道的百分数（50 表示 50%）。
  final double percent;

  /// fraction 轨道的 fr 权重。
  final double fr;

  /// minmax 的下界。
  final GridTrack? min;

  /// minmax 的上界。
  final GridTrack? max;

  /// repeat 次数：> 0 固定次数，-1 表示 auto-fit，-2 表示 auto-fill。
  final int repeatCount;

  /// repeat 内部被重复的轨道。
  final List<GridTrack> tracks;

  /// 是否按内容尺寸求解。
  bool get isContentSized =>
      kind == 'auto' ||
      kind == 'minContent' ||
      kind == 'maxContent' ||
      kind == 'subgrid';

  @override
  String toString() => 'GridTrack($kind)';
}

/// grid-column / grid-row 的放置信息（行号为 CSS 的 1 基行号，负数从末端倒数）。
class GridPlacement {
  const GridPlacement({this.start, this.end, this.span = 1});

  /// 自动放置。
  static const GridPlacement auto = GridPlacement();

  /// 起始行号。
  final int? start;

  /// 结束行号。
  final int? end;

  /// 跨越的轨道数。
  final int span;

  @override
  String toString() => 'GridPlacement(start: $start, end: $end, span: $span)';
}

/// 内容内在尺寸，单位是内容盒尺寸（不含 padding / border / margin）。
class IntrinsicSize {
  const IntrinsicSize(this.width, this.height);

  /// 宽度（内容盒）。
  final double width;

  /// 高度（内容盒）。
  final double height;

  @override
  String toString() => 'IntrinsicSize($width, $height)';
}

/// 内容测量回调：给定可用内容宽度，返回内容占用的尺寸（内容盒尺寸）。
///
/// 纯文本节点一般返回 (min(maxWidth, 文本宽), 文本高)：
/// 传入 [double.infinity] 时即得到 max-content 宽度。
/// 回调必须允许 maxWidth 为 [double.infinity]。
typedef ContentMeasure = IntrinsicSize Function(double maxWidth);

/// 最小样式输入。
///
/// 语义约定（与 flex.dart 顶部说明一致）：
/// - width/height 按 [boxSizingBorderBox] 解释；
/// - min/max 一律按 border-box 解释（Yoga 语义；CSS content-box 下略有差异）；
/// - margin 不参与自身尺寸，只由父容器在外侧分配空间。
class LayoutStyle {
  LayoutStyle({
    this.width,
    this.height,
    this.minWidth,
    this.minHeight,
    this.maxWidth,
    this.maxHeight,
    this.aspectRatio,
    this.paddingLeft = 0,
    this.paddingTop = 0,
    this.paddingRight = 0,
    this.paddingBottom = 0,
    this.marginLeft = 0,
    this.marginTop = 0,
    this.marginRight = 0,
    this.marginBottom = 0,
    this.marginLeftAuto = false,
    this.marginTopAuto = false,
    this.marginRightAuto = false,
    this.marginBottomAuto = false,
    this.borderLeft = 0,
    this.borderTop = 0,
    this.borderRight = 0,
    this.borderBottom = 0,
    this.display = 'flex',
    this.flexDirection = 'column',
    this.flexWrap = 'nowrap',
    // CSS 初始值是 normal；grid 容器里等价于 stretch，flex 容器里等价于
    // flex-start（见 flex.dart 的 switch 与 grid.dart 的 _alignTracks）。
    this.justifyContent = 'normal',
    this.alignItems = 'stretch',
    this.alignSelf = 'auto',
    this.alignContent = 'normal',
    this.flexGrow = 0,
    this.flexShrink = 1,
    this.flexBasis,
    this.rowGap,
    this.columnGap,
    this.gridTemplateColumns = const <GridTrack>[],
    this.gridTemplateRows = const <GridTrack>[],
    this.gridColumn = GridPlacement.auto,
    this.gridRow = GridPlacement.auto,
    this.gridAutoFlow = 'row',
    this.justifyItems = 'stretch',
    this.justifySelf = 'auto',
    this.position = 'relative',
    this.zIndex,
    this.zIndexApplies = false,
    this.blocksZIndexPropagation = false,
    this.boxSizingBorderBox = true,
  });

  /// CSS width；null 表示 auto。
  double? width;

  /// CSS height；null 表示 auto。
  double? height;

  /// CSS min-width。
  double? minWidth;

  /// CSS min-height。
  double? minHeight;

  /// CSS max-width。
  double? maxWidth;

  /// CSS max-height。
  double? maxHeight;

  /// CSS aspect-ratio（宽 / 高）；null 表示未设置。
  double? aspectRatio;

  /// 左内边距。
  double paddingLeft;

  /// 上内边距。
  double paddingTop;

  /// 右内边距。
  double paddingRight;

  /// 下内边距。
  double paddingBottom;

  /// 左外边距。
  double marginLeft;

  /// 上外边距。
  double marginTop;

  /// 右外边距。
  double marginRight;

  /// 下外边距。
  double marginBottom;

  /// 外边距是否为 CSS 的 \`auto\`。
  ///
  /// 为什么不像别的属性那样折算成 0：auto 外边距的含义是「吃掉剩余空间」，
  /// 不是「占 0 像素」。它决定的是**位置**，不是尺寸 —— 插件 CSS 里
  /// \`margin: 0 auto\` 到处都是（GoalBar 的卡、TodoPanel 的根、ChatView 的列），
  /// 灰成 0 的话所有居中元素都会贴左（实测目标条左边界 89、TODO 卡 77，
  /// 都贴着输入卡左沿而不是居中）。
  bool marginLeftAuto = false;

  /// 上外边距是否为 auto。
  bool marginTopAuto = false;

  /// 右外边距是否为 auto。
  bool marginRightAuto = false;

  /// 下外边距是否为 auto。
  bool marginBottomAuto = false;

  /// 左边框宽。
  double borderLeft;

  /// 上边框宽。
  double borderTop;

  /// 右边框宽。
  double borderRight;

  /// 下边框宽。
  double borderBottom;

  /// CSS display：'flex' | 'none'。
  String display;

  /// 主轴方向：row | row-reverse | column | column-reverse。
  String flexDirection;

  /// 换行：nowrap | wrap | wrap-reverse。
  String flexWrap;

  /// 主轴对齐：flex-start | flex-end | center | space-between | space-around |
  /// space-evenly。未声明时为 CSS 初始值 `normal`：flex 容器等价 flex-start，
  /// grid 容器里 auto 轨道等价 stretch（见 grid.dart 的 _alignTracks）。
  String justifyContent;

  /// 交叉轴对齐：flex-start | flex-end | center | stretch。
  String alignItems;

  /// 单项交叉轴对齐覆盖；'auto' 表示继承父容器的 [alignItems]。
  String alignSelf;

  /// 多行交叉轴分布：flex-start | flex-end | center | space-between | space-around |
  /// space-evenly | stretch。未声明时同样是 `normal`（见 [justifyContent]）。
  String alignContent;

  /// 放大比例。
  double flexGrow;

  /// 收缩比例。
  double flexShrink;

  /// flex-basis；null 表示 auto（取 width/height 或内容尺寸）。
  double? flexBasis;

  /// 行间距（交叉轴方向的行与行之间）。
  double? rowGap;

  /// 列间距（主轴方向 row 的项与项之间）。
  double? columnGap;

  /// grid-template-columns 的轨道（已展开到 px / fr / auto 语义）。
  List<GridTrack> gridTemplateColumns;

  /// grid-template-rows 的轨道。
  List<GridTrack> gridTemplateRows;

  /// grid-column 放置信息。
  GridPlacement gridColumn;

  /// grid-row 放置信息。
  GridPlacement gridRow;

  /// grid-auto-flow：row | column | row dense | column dense。
  String gridAutoFlow;

  /// justify-items：网格项的水平对齐。
  String justifyItems;

  /// justify-self：单个网格项的水平对齐覆盖；'auto' 表示继承 justify-items。
  String justifySelf;

  /// CSS position：'relative' | 'absolute'。
  String position;

  /// CSS z-index；null 表示 auto / 未声明。
  ///
  /// 只有作用于定位元素的 z-index 才有效，所以本值不一定参与绘制排序：
  /// 调用方（lib/layout/flex.dart、grid.dart 与 ui/plugin_host_view.dart）
  /// 一律通过 [paintZIndex] 取「有效 z-index」。
  int? zIndex;

  /// 该节点的 z-index 是否参与排序（即 z-index 是否「生效」）。
  ///
  /// CSS 只认**定位元素**上的 z-index；本模型把 static 也写成 'relative'
  /// （几何等价），所以由样式适配层（ui/plugin_host_view.dart 的 _layoutStyleOf）
  /// 按**原始** position 判定后写入这个开关。
  bool zIndexApplies = false;

  /// 该节点是否**阻断**后代的 z-index 向外传播（即它自己建立层叠上下文）。
  ///
  /// CSS 里 z-index 属于最近的层叠上下文：自己建了上下文的节点，后代的 z-index
  /// 只在它内部比较；没建上下文的节点（例如 `position: relative` 但
  /// z-index: auto 的包裹层）会把后代的 z-index 泄漏给祖先的上下文 ——
  /// 真实插件里 `.noticeRow { position: relative; height: 0 }` 包着
  /// `.notice { position: absolute; z-index: 1 }` 就是这种结构，
  /// 浮层的 z-index 必须冒到 noticeRow 的兄弟层去比，否则会被后面的列表盖住。
  bool blocksZIndexPropagation = false;

  /// 参与绘制排序的有效 z-index；null 表示按 DOM 顺序（不参与 z-index 分层）。
  ///
  /// 规则（简化版 CSS 层叠）：
  /// - position: absolute / fixed：脱离文档流的定位元素，z-index 恒生效；
  /// - [zIndexApplies] 为 true：适配层认定原始 position 是定位元素（含 relative）；
  /// - 其余（普通流里的 static / 无 z-index 元素）：即使写了 z-index 也按 DOM 顺序，
  ///   与浏览器忽略「非定位元素的 z-index」的行为一致。
  ///
  /// 注意本模型的 [position] 把 static 也归到 'relative'（几何等价），
  /// 所以只看 position 分不出 static 与 relative，必须靠 [zIndexApplies]
  /// 这个由适配层按原始计算样式写下的开关。
  int? get paintZIndex {
    if (position == 'absolute' || position == 'fixed') {
      return zIndex;
    }
    if (zIndexApplies) {
      return zIndex;
    }
    return null;
  }

  /// true 表示 width/height 含 padding + border（border-box），false 表示 content-box。
  bool boxSizingBorderBox;

  /// 水平方向 padding + border 总和。
  double get horizontalInsets =>
      paddingLeft + paddingRight + borderLeft + borderRight;

  /// 垂直方向 padding + border 总和。
  double get verticalInsets =>
      paddingTop + paddingBottom + borderTop + borderBottom;

  /// 主轴是否为水平方向。
  bool get isRowDirection =>
      flexDirection == 'row' || flexDirection == 'row-reverse';

  /// 主轴是否反向（row-reverse / column-reverse）。
  bool get isMainReverse =>
      flexDirection == 'row-reverse' || flexDirection == 'column-reverse';

  /// 交叉轴是否反向（wrap-reverse）。
  bool get isWrapReverse => flexWrap == 'wrap-reverse';

  /// 是否多行容器（wrap / wrap-reverse）。
  bool get isMultiline => flexWrap != 'nowrap';

  /// 是否网格容器（display: grid / inline-grid）。
  bool get isGrid => display == 'grid' || display == 'inline-grid';

  @override
  String toString() => 'LayoutStyle(' 
      'w: $width, h: $height, direction: $flexDirection, '
      'grow: $flexGrow, shrink: $flexShrink)';
}

/// 布局节点树。
class LayoutNode {
  LayoutNode({
    this.id = 0,
    LayoutStyle? style,
    this.measure,
    List<LayoutNode>? children,
  })  : style = style ?? LayoutStyle(),
        children = children ?? const <LayoutNode>[];

  /// 稳定标识，布局结果的 children 以它为 key。
  final int id;

  /// 样式输入。
  final LayoutStyle style;

  /// 叶子内容测量回调（仅在无子节点时使用）。
  final ContentMeasure? measure;

  /// 子节点（文档顺序）。
  final List<LayoutNode> children;

  /// 参与流式布局的子节点（排除 display:none 与 position:absolute）。
  List<LayoutNode> get flowChildren => [
        for (final child in children)
          if (isInFlow(child)) child,
      ];

  @override
  String toString() => 'LayoutNode(#$id)';
}

/// 布局结果：坐标相对父容器的 border box 左上角。
class LayoutResult {
  const LayoutResult({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.children = const <int, LayoutResult>{},
    this.paintOrder = 0,
  });

  /// 相对父容器 border box 的 X。
  final double x;

  /// 相对父容器 border box 的 Y。
  final double y;

  /// border-box 宽。
  final double width;

  /// border-box 高。
  final double height;

  /// 子节点结果，按子节点 id 索引。
  final Map<int, LayoutResult> children;

  /// 本节点**相对其兄弟**的绘制序号：0 起，越小越先画。
  ///
  /// 由求解器用 [siblingPaintOrders] 算出（有效 z-index 升序，同值按 DOM 顺序），
  /// 上层（lib/render/widget_builder.dart）在同一父节点的子节点之间按它排序，
  /// 从而让 z-index 真正影响绘制顺序 —— 不只是绝对定位分支。
  /// 注意它是「兄弟间的名次」而非全局序号：跨父节点比较无意义。
  final int paintOrder;

  /// 取某个子节点的结果；不存在返回 null。
  LayoutResult? operator [](int childId) => children[childId];

  @override
  String toString() => 'LayoutResult(x: $x, y: $y, w: $width, h: $height, '
      'children: ${children.length})';
}

/// 把值夹在 [lower, upper] 之间（NaN 视为 lower）。
double clampToRange(double value, double lower, double upper) {
  if (value.isNaN) return lower;
  if (value < lower) return lower;
  if (value > upper) return upper;
  return value;
}

/// width 属性换算出的 border-box 宽；未设置返回 null。
double? styleBorderBoxWidth(LayoutStyle style) {
  final width = style.width;
  if (width == null) return null;
  return style.boxSizingBorderBox ? width : width + style.horizontalInsets;
}

/// height 属性换算出的 border-box 高；未设置返回 null。
double? styleBorderBoxHeight(LayoutStyle style) {
  final height = style.height;
  if (height == null) return null;
  return style.boxSizingBorderBox ? height : height + style.verticalInsets;
}

/// 按 min/maxWidth 夹取宽度。
double clampWidth(LayoutStyle style, double value) =>
    clampToRange(value, style.minWidth ?? 0, style.maxWidth ?? double.infinity);

/// 按 min/maxHeight 夹取高度。
double clampHeight(LayoutStyle style, double value) => clampToRange(
    value, style.minHeight ?? 0, style.maxHeight ?? double.infinity);

/// 该节点**在父节点的层叠上下文里**参与排序的 z-index。
///
/// CSS 的关键规则：z-index 属于「最近的层叠上下文」，没有被自己新建上下文的
/// 后代会把 z-index 泄漏到祖先的上下文里。典型例子是真实插件里的
/// `.noticeRow { position: relative; height: 0 }` 包着
/// `.notice { position: absolute; z-index: 1 }`：noticeRow 自己不建上下文，
/// 于是 notice 的 z-index: 1 要拿它和 noticeRow 的**兄弟**（后面的列表）比，
/// 而不是只在 noticeRow 内部比。
///
/// 实现上递归收集「自身有效 z-index」与「未建上下文的子孙泄漏上来的 z-index」，
/// 再按**符号分桶**取极值：正值取最大、负值取最小（更负）。本渲染器的绘制用
/// Flutter 的嵌套 Stack，子节点无法真的画到父节点之外，所以只能把父节点整体
/// 提前或推后 —— 泄漏出来的 z-index 一旦有正有负，父节点同时需要「比某些兄弟
/// 早」和「比另一些晚」，单个名次表达不了。
///
/// 取哪个桶（确定性，不依赖遍历顺序）：
/// - 有正值 → 取最大正值。父节点是别人的「上方表面」，把浮层提到正常层之上
///   最符合 `.noticeRow > .notice { z-index: 1 }` 这类意图；
/// - 只有负值 → 取最小负值（最负），让父节点整组沉到正常内容之下；
/// - 全是 0 → 0。
int paintOrderZ(LayoutNode node) => _paintZExtremes(node).dominant;

/// 一棵子树泄漏出来的 z-index 极值（含自身与未建上下文的子孙）。
class _PaintZExtremes {
  const _PaintZExtremes({
    required this.maxPositive,
    required this.minNegative,
  });

  /// 最大的正值；没有正值时为 null。
  final int? maxPositive;

  /// 最负的值；没有负值时为 null。
  final int? minNegative;

  /// 父节点在兄弟层使用的名次（见 [paintOrderZ] 的规则）。
  int get dominant => maxPositive ?? minNegative ?? 0;
}

_PaintZExtremes _paintZExtremes(LayoutNode node) {
  final int own = node.style.paintZIndex ?? 0;
  if (node.style.blocksZIndexPropagation) {
    // 自己就是层叠上下文：子孙的 z-index 只在本节点内部比较，不外泄。
    return _PaintZExtremes(
      maxPositive: own > 0 ? own : null,
      minNegative: own < 0 ? own : null,
    );
  }
  int? maxPositive = own > 0 ? own : null;
  int? minNegative = own < 0 ? own : null;
  for (final LayoutNode child in node.children) {
    final _PaintZExtremes childZ = _paintZExtremes(child);
    final int? childPositive = childZ.maxPositive;
    if (childPositive != null &&
        (maxPositive == null || childPositive > maxPositive)) {
      maxPositive = childPositive;
    }
    final int? childNegative = childZ.minNegative;
    if (childNegative != null &&
        (minNegative == null || childNegative < minNegative)) {
      minNegative = childNegative;
    }
  }
  return _PaintZExtremes(
    maxPositive: maxPositive,
    minNegative: minNegative,
  );
}

/// 同一父节点下各子节点的绘制名次：有效 z-index 升序，同值按 DOM 顺序。
///
/// 为什么要在这里统一算：CSS 的层叠顺序是「负 z-index → 普通流内容（DOM 顺序）
/// → z-index: 0 / auto 的定位元素 → 正 z-index 升序」，把「无效 z-index」
/// （非定位元素写的 z-index）按 0 处理、再以 DOM 下标做稳定排序，恰好得到同一
/// 结果。flex.dart / grid.dart 用它给 [LayoutResult.paintOrder] 赋值，
/// ui/plugin_host_view.dart 用它给渲染树排序（那条路径还要覆盖绝对定位节点）。
///
/// 返回 id → 名次（0 起）。名次覆盖 [children] 里的每个节点（含脱离流的
/// absolute 子节点），流式求解器只为实际产出结果的子节点取用。
Map<int, int> siblingPaintOrders(List<LayoutNode> children) {
  final List<int> indices = List<int>.generate(children.length, (int i) => i);
  indices.sort((int a, int b) {
    final int za = paintOrderZ(children[a]);
    final int zb = paintOrderZ(children[b]);
    if (za != zb) {
      return za.compareTo(zb);
    }
    return a.compareTo(b);
  });
  final Map<int, int> orders = <int, int>{};
  for (int rank = 0; rank < indices.length; rank++) {
    orders[children[indices[rank]].id] = rank;
  }
  return orders;
}

/// 节点是否参与父容器的流式布局。
bool isInFlow(LayoutNode node) {
  final style = node.style;
  return style.display != 'none' && style.position != 'absolute';
}
