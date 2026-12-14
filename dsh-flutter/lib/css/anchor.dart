/// CSS 锚点定位（CSS Anchor Positioning）求值。
///
/// 支持：
///  - position-anchor：浮层通过属性里的锚点名关联到一个锚点盒；auto 或省略时
///    使用调用方给的隐式锚点（例如 popover 的触发元素）。
///  - anchor()：inset 属性（top/right/bottom/left）里的 anchor(bottom)、
///    anchor(--name left)、anchor(center)、anchor(50%)、calc(anchor(bottom) + 4px)、
///    max(12px, anchor(bottom))。anchor() 求出的就是锚点边在包含块坐标里的位置，
///    因此 top: anchor(bottom) 得到的 top 值就是浮层上边相对包含块上边的距离。
///  - position-area（旧名 inset-area）：3x3 位置区域网格。bottom、bottom span-right、
///    top span-all、center、block-start inline-end 等都能落到具体矩形，
///    再按 align-self / justify-self 在区域内对齐（默认对齐按规范：区域在 start 侧则
///    end 对齐，中心格则 anchor-center）。
///  - position-try-fallbacks：flip-block / flip-inline / flip-start 的镜像翻转、
///    直接写 position-area 值的候选，以及 @position-try 定义的命名候选（--name）。
///    命名候选把块内声明覆盖到浮层样式的副本上重新求值，候选按顺序尝试，
///    第一个完全不超出包含块者生效；全部溢出时退回初始位置并标记
///    [AnchorPlacement.allFallbacksFailed]。
///  - anchor-size()：width / height / min-width / min-height 上的
///    anchor-size(width)、anchor-size(--x height)，见 [resolveAnchorSizing]。
///
/// 不依赖 Flutter（dart:ui 在 dart test 下不可用），因此矩形 / 尺寸用本层的
/// [AnchorRect] / [AnchorSize]；布局层把 PositionedBox 适配过来即可。
///
/// 不支持：
///  - position-try-order（优先尝试哪类候选）与 position-visibility。
///  - anchor-scope、anchor-center 的 margin 调整。
///  - 逻辑属性（inset-inline-*）与 writing-mode：一律按水平书写 top/left/right/bottom。
///  - 滚动容器的可见锚点区域（overflow 裁切）与 anchor 的 transform 后矩形。
library;

import 'cascade.dart' show expandDeclaration, resolveVars;
import 'parser.dart' show CssPositionTryRule;
import 'style.dart';
import 'value.dart';

export 'value.dart' show AnchorRect;

/// 浮层相对锚点的方位。
enum AnchorSide {
  /// 浮层在锚点上方。
  top,

  /// 浮层在锚点右侧。
  right,

  /// 浮层在锚点下方。
  bottom,

  /// 浮层在锚点左侧。
  left,
}

/// 一个尺寸（宽高），避免依赖 dart:ui 的 Size。
class AnchorSize {
  const AnchorSize(this.width, this.height);

  /// 宽。
  final double width;

  /// 高。
  final double height;

  @override
  String toString() => 'AnchorSize($width x $height)';
}

/// 该样式是否用到了锚点定位（position-anchor / position-area / anchor() / anchor-size()）。
///
/// 布局层用它决定是否跳过普通的 top/left 绝对定位计算。
bool isAnchorPositioned(ComputedStyle style) {
  if (style.positionAnchor != null || style.positionArea != null) {
    return true;
  }
  bool anchorFn(CssDimension? dimension) => dimension?.calc?.hasAnchor ?? false;
  return anchorFn(style.top) ||
      anchorFn(style.right) ||
      anchorFn(style.bottom) ||
      anchorFn(style.left) ||
      anchorFn(style.width) ||
      anchorFn(style.height) ||
      anchorFn(style.minWidth) ||
      anchorFn(style.minHeight);
}

/// 把样式里的 width / height 解析成 px（含 anchor-size()）；缺省时回退 [fallback]。
AnchorSize anchoredSize(
  ComputedStyle style,
  AnchorSize fallback, {
  required Map<String, AnchorRect> anchors,
  AnchorRect? defaultAnchor,
}) {
  final AnchorContext ctx = AnchorContext(
    anchor: defaultAnchor,
    anchors: anchors,
  );
  final double? w = style.width?.pxOrNull(style.context, percentBase: 0, anchors: ctx);
  final double? h = style.height?.pxOrNull(style.context, percentBase: 0, anchors: ctx);
  final double? minW = style.minWidth?.pxOrNull(style.context, percentBase: 0, anchors: ctx);
  final double? maxW = style.maxWidth?.pxOrNull(style.context, percentBase: 0, anchors: ctx);
  final double? minH = style.minHeight?.pxOrNull(style.context, percentBase: 0, anchors: ctx);
  final double? maxH = style.maxHeight?.pxOrNull(style.context, percentBase: 0, anchors: ctx);
  double clamp(double value, double? min, double? max) {
    double out = value;
    if (min != null && out < min) {
      out = min;
    }
    if (max != null && out > max) {
      out = max;
    }
    return out;
  }

  // min-width: min(anchor-size(width), calc(100vw - 24px)) 这类写法依赖
  // anchor-size()，这里一并求值并夹住最终尺寸。
  return AnchorSize(
    clamp(w ?? fallback.width, minW, maxW),
    clamp(h ?? fallback.height, minH, maxH),
  );
}
/// 一个可被引用的锚点：名字（anchor-name）+ 它相对根 / 包含块的矩形。
class AnchorTarget {
  const AnchorTarget({required this.name, required this.rect});

  /// 锚点名，形如 --dsh-menu-anchor。
  final String name;

  /// 锚点盒的矩形（border box）。
  final AnchorRect rect;

  @override
  String toString() => 'AnchorTarget($name: $rect)';
}

/// 求值结果：浮层相对包含块的定位。
///
/// 与 CSS inset 语义一致：left/top/right/bottom 是浮层对应边到包含块对应边的距离，
/// 由布局层换算成绝对坐标。缺省（null）表示该边没有被定位。
class AnchorPlacement {
  const AnchorPlacement({
    this.left,
    this.top,
    this.right,
    this.bottom,
    this.side,
    this.flipped = false,
    this.fallbackName,
    this.allFallbacksFailed = false,
  });

  /// 左边到包含块左边的距离。
  final double? left;

  /// 上边到包含块上边的距离。
  final double? top;

  /// 右边到包含块右边的距离。
  final double? right;

  /// 下边到包含块下边的距离。
  final double? bottom;

  /// 浮层最终落在锚点的哪一侧；与锚点重叠时为 null。
  final AnchorSide? side;

  /// 是否因为溢出而用了 position-try-fallbacks 的候选位置。
  final bool flipped;

  /// 命中的候选名（flip-block / flip-inline / flip-start / position-area 文本，
  /// 命名候选为 @position-try 的名字）。
  final String? fallbackName;

  /// position-try-fallbacks 里的候选全部溢出、最终退回初始位置时为 true。
  final bool allFallbacksFailed;

  @override
  String toString() =>
      'AnchorPlacement(l: $left, t: $top, r: $right, b: $bottom, '
      'side: ${side?.name}, flipped: $flipped)';
}

/// 求值：把浮层按锚点定位，返回相对包含块的四条 inset。
///
/// [style] 是浮层自己的计算样式（读 position-anchor / position-area /
/// position-try-fallbacks / top / right / bottom / left / align-self / justify-self）。
/// [floaterSize] 是浮层布局后的尺寸。[viewportSize] 用于判断溢出。
/// [anchors] 是 anchor-name -> 矩形（由调用方从已经布局完的兄弟节点收集）。
/// [defaultAnchor] 是隐式锚点（position-anchor 为 auto 或缺失时使用）。
/// [containingBlock] 是浮层的包含块；缺省为 (0,0,viewport)（position: fixed 的常见情形）。
/// [positionTryRules] 是 @position-try 定义的命名候选（sheet.positionTryRules）；
/// 缺省时用 [style] 自带的 positionTryRules，两者都没有则命名候选按「没有声明」处理。
///
/// 返回 null 表示这个元素不是锚点定位浮层（既没有 position-anchor，
/// 也没有位置区域 / 锚点函数），调用方应走普通绝对定位。
AnchorPlacement? resolveAnchor({
  required ComputedStyle style,
  required AnchorSize floaterSize,
  required AnchorSize viewportSize,
  required Map<String, AnchorRect> anchors,
  AnchorRect? defaultAnchor,
  AnchorRect? containingBlock,
  List<CssPositionTryRule>? positionTryRules,
}) {
  final List<CssPositionTryRule> tryRules =
      positionTryRules ?? style.positionTryRules;
  final AnchorRect cb = containingBlock ??
      AnchorRect(left: 0, top: 0, width: viewportSize.width, height: viewportSize.height);
  final AnchorRect? anchor = _pickAnchor(style, anchors, defaultAnchor);
  final bool hasArea = style.positionArea != null;
  final bool hasAnchorFn = _usesAnchorFunction(style);
  // 没有显式关联（position-anchor / position-area / anchor()）就不是锚点浮层，
  // 即使调用方给了一张只有一个条目的锚点表也不擅自接管。
  if (!hasArea && !hasAnchorFn && style.positionAnchor == null) {
    return null;
  }
  if (anchor == null) {
    // 锚点找不到：anchor() 全部按 fallback 求值，等于退回普通 inset 定位。
    return _fromInsets(style, floaterSize, cb, null, anchors);
  }

  final AnchorPlacement base = hasArea
      ? _fromPositionArea(style, style.positionArea!, anchor, floaterSize, cb)
      : _fromInsets(style, floaterSize, cb, anchor, anchors);

  if (_fits(base, floaterSize, cb, 0)) {
    return _withSide(base, anchor, floaterSize, flipped: false);
  }

  for (final CssTryFallback option in style.positionTryFallbacks ?? const <CssTryFallback>[]) {
    final AnchorPlacement? candidate = _applyFallback(
      option: option,
      style: _styleForCandidate(option, style, tryRules),
      base: base,
      anchor: anchor,
      floaterSize: floaterSize,
      cb: cb,
      anchors: anchors,
      positionTryRules: tryRules,
    );
    if (candidate == null) {
      continue;
    }
    if (_fits(candidate, floaterSize, cb, 0)) {
      return _withSide(candidate, anchor, floaterSize, flipped: true);
    }
  }
  // 全都溢出：退回初始位置（规范行为）。
  final AnchorPlacement initial = _withSide(base, anchor, floaterSize, flipped: false);
  if (style.positionTryFallbacks == null || style.positionTryFallbacks!.isEmpty) {
    return initial;
  }
  return AnchorPlacement(
    left: initial.left,
    top: initial.top,
    right: initial.right,
    bottom: initial.bottom,
    side: initial.side,
    flipped: false,
    allFallbacksFailed: true,
  );
}

/// 把命名候选（@position-try --name）的声明覆盖到浮层样式的副本上。
///
/// 非命名候选（flip-* / position-area）原样返回 [style]。命名候选先做 var() 替换
/// （用浮层自己的自定义属性），再按长属性覆盖到副本的 declarations 上，
/// 重新构造 ComputedStyle——不是整体重建：只有候选里写到的属性会被换掉。
ComputedStyle _styleForCandidate(
  CssTryFallback option,
  ComputedStyle style,
  List<CssPositionTryRule> positionTryRules,
) {
  if (option.kind != 'name') {
    return style;
  }
  final String? name = option.name;
  final CssPositionTryRule? rule = _candidateRule(name, positionTryRules);
  if (rule == null) {
    return style;
  }
  final Map<String, String> declarations = Map<String, String>.of(style.declarations);
  rule.declarations.forEach((String property, String rawValue) {
    final String? resolved = resolveVars(rawValue, style.customProperties);
    if (resolved == null) {
      return;
    }
    final Map<String, String> expanded = <String, String>{};
    if (expandDeclaration(property, resolved, expanded)) {
      declarations.addAll(expanded);
    } else {
      declarations[property] = resolved;
    }
  });
  return ComputedStyle.fromDeclarations(declarations, context: style.context)
      .copyWith(customProperties: style.customProperties);
}

/// 用 style 自己解析 width / height（含 anchor-size()）。
///
/// [intrinsicSize] 用于 width / height 为 auto 的场合。返回 null 表示两者都没有
/// 可用的显式值（调用方继续用 intrinsic 尺寸）。
AnchorSize? resolveAnchorSizing({
  required ComputedStyle style,
  required AnchorSize intrinsicSize,
  required Map<String, AnchorRect> anchors,
  AnchorRect? defaultAnchor,
}) {
  final AnchorContext ctx = AnchorContext(
    anchor: defaultAnchor ?? _pickAnchor(style, anchors, null),
    anchors: anchors,
  );
  final bool touches =
      _hasAnchorFn(style.width) || _hasAnchorFn(style.height) ||
      _hasAnchorFn(style.minWidth) || _hasAnchorFn(style.minHeight);
  if (!touches) {
    return null;
  }
  return anchoredSize(
    style,
    intrinsicSize,
    anchors: anchors,
    defaultAnchor: ctx.anchor,
  );
}

bool _hasAnchorFn(CssDimension? dimension) => dimension?.calc?.hasAnchor ?? false;

AnchorRect? _pickAnchor(
  ComputedStyle style,
  Map<String, AnchorRect> anchors,
  AnchorRect? defaultAnchor,
) {
  final String? name = style.positionAnchor;
  if (name != null && name != 'auto') {
    return anchors[name] ?? defaultAnchor;
  }
  if (defaultAnchor != null) {
    return defaultAnchor;
  }
  // 没有显式关联：只有一个具名锚点时才敢隐式关联（与 anchor() 的默认锚点一致）。
  if (anchors.length == 1) {
    return anchors.values.first;
  }
  return null;
}

bool _usesAnchorFunction(ComputedStyle style) {
  bool anchorFn(CssDimension? dimension) => dimension?.calc?.hasAnchor ?? false;
  return anchorFn(style.top) ||
      anchorFn(style.right) ||
      anchorFn(style.bottom) ||
      anchorFn(style.left);
}

AnchorPlacement _fromInsets(
  ComputedStyle style,
  AnchorSize floaterSize,
  AnchorRect cb,
  AnchorRect? anchor,
  Map<String, AnchorRect> anchors,
) {
  final AnchorContext? ctx =
      anchor == null ? null : AnchorContext(anchor: anchor, anchors: anchors);
  final double? top =
      style.top?.pxOrNull(style.context, percentBase: cb.height, anchors: ctx?.forSide('top'));
  final double? right =
      style.right?.pxOrNull(style.context, percentBase: cb.width, anchors: ctx?.forSide('right'));
  final double? bottom =
      style.bottom?.pxOrNull(style.context, percentBase: cb.height, anchors: ctx?.forSide('bottom'));
  final double? left =
      style.left?.pxOrNull(style.context, percentBase: cb.width, anchors: ctx?.forSide('left'));

  final ({double? position, double? end, double? size}) horizontal =
      _resolveAxis(start: left, end: right, size: floaterSize.width, cb: cb.width);
  final ({double? position, double? end, double? size}) vertical =
      _resolveAxis(start: top, end: bottom, size: floaterSize.height, cb: cb.height);

  return AnchorPlacement(
    left: horizontal.position,
    right: horizontal.end,
    top: vertical.position,
    bottom: vertical.end,
  );
}

/// 解一条轴：返回相对包含块的起始 / 末端 inset。
({double? position, double? end, double? size}) _resolveAxis({
  required double? start,
  required double? end,
  required double size,
  required double cb,
}) {
  if (start != null && end != null) {
    final double stretched = cb - start - end;
    return (position: start, end: end, size: stretched < 0 ? 0 : stretched);
  }
  if (start != null) {
    return (position: start, end: null, size: size);
  }
  if (end != null) {
    return (position: null, end: end, size: size);
  }
  return (position: null, end: null, size: size);
}

/// 按 position-area 把浮层放进 3x3 位置区域网格。
AnchorPlacement _fromPositionArea(
  ComputedStyle style,
  CssPositionArea area,
  AnchorRect anchor,
  AnchorSize floaterSize,
  AnchorRect cb,
) {
  // 网格边界：0/1/2/3 -> 包含块左、锚点左、锚点右、包含块右（垂直同理）。
  final List<double> xs = <double>[cb.left, anchor.left, anchor.right, cb.right];
  final List<double> ys = <double>[cb.top, anchor.top, anchor.bottom, cb.bottom];

  final double x0 = xs[area.inlineStart.clamp(0, 2)];
  final double x1 = xs[(area.inlineEnd + 1).clamp(1, 3)];
  final double y0 = ys[area.blockStart.clamp(0, 2)];
  final double y1 = ys[(area.blockEnd + 1).clamp(1, 3)];

  final double left = _alignAxis(
    align: _normalizeAlign(style.justifySelf),
    start: x0,
    end: x1,
    size: floaterSize.width,
    center: anchor.centerX,
    regionStart: area.inlineStart,
    regionEnd: area.inlineEnd,
  );
  final double top = _alignAxis(
    align: _normalizeAlign(style.alignSelf),
    start: y0,
    end: y1,
    size: floaterSize.height,
    center: anchor.centerY,
    regionStart: area.blockStart,
    regionEnd: area.blockEnd,
  );

  return AnchorPlacement(
    left: left - cb.left,
    top: top - cb.top,
    right: cb.right - (left + floaterSize.width),
    bottom: cb.bottom - (top + floaterSize.height),
  );
}

/// 去掉 safe / unsafe 前缀，返回 start / end / center / stretch / null。
String? _normalizeAlign(String? raw) {
  if (raw == null) {
    return null;
  }
  String text = raw.trim().toLowerCase();
  if (text.startsWith('safe ')) {
    text = text.substring(5).trim();
  } else if (text.startsWith('unsafe ')) {
    text = text.substring(7).trim();
  }
  switch (text) {
    case 'start':
    case 'flex-start':
    case 'left':
    case 'top':
      return 'start';
    case 'end':
    case 'flex-end':
    case 'right':
    case 'bottom':
      return 'end';
    case 'center':
    case 'anchor-center':
      return 'center';
    case 'stretch':
    case 'normal':
      return 'stretch';
  }
  return null;
}

double _alignAxis({
  required String? align,
  required double start,
  required double end,
  required double size,
  required double center,
  required int regionStart,
  required int regionEnd,
}) {
  final String mode = align ?? _defaultAlign(regionStart, regionEnd);
  switch (mode) {
    case 'start':
      return start;
    case 'end':
      return end - size;
    case 'center':
      return center - size / 2;
    case 'stretch':
      return start;
  }
  return start;
}

/// 规范默认值：中心格 -> anchor-center；start 侧 -> end；end 侧 -> start。
String _defaultAlign(int regionStart, int regionEnd) {
  if (regionStart == 1 && regionEnd == 1) {
    return 'center';
  }
  if (regionStart == 0) {
    return 'end';
  }
  if (regionEnd == 2) {
    return 'start';
  }
  if (regionStart == 1) {
    return 'start';
  }
  return 'end';
}

AnchorPlacement? _applyFallback({
  required CssTryFallback option,
  required ComputedStyle style,
  required AnchorPlacement base,
  required AnchorRect anchor,
  required AnchorSize floaterSize,
  required AnchorRect cb,
  required Map<String, AnchorRect> anchors,
  required List<CssPositionTryRule> positionTryRules,
}) {
  switch (option.kind) {
    case 'flip-block':
      return _mirror(base, anchor, floaterSize, cb,
          block: true, inline: false, name: option.kind);
    case 'flip-inline':
      return _mirror(base, anchor, floaterSize, cb,
          block: false, inline: true, name: option.kind);
    case 'flip-start':
      return _mirror(base, anchor, floaterSize, cb,
          block: true, inline: true, name: option.kind);
    case 'area':
      final CssPositionArea? area = option.area;
      if (area == null) {
        return null;
      }
      return _fromPositionArea(style, area, anchor, floaterSize, cb);
    case 'name':
      // 幂等：命名候选已经把块内声明覆盖到 [style] 上，这里按新样式重算一次。
      final CssPositionTryRule? rule = _candidateRule(option.name, positionTryRules);
      if (rule == null || rule.declarations.isEmpty) {
        return null;
      }
      final AnchorPlacement placement = style.positionArea == null
          ? _fromInsets(style, floaterSize, cb, anchor, anchors)
          : _fromPositionArea(style, style.positionArea!, anchor, floaterSize, cb);
      return AnchorPlacement(
        left: placement.left,
        top: placement.top,
        right: placement.right,
        bottom: placement.bottom,
        flipped: true,
        fallbackName: option.name,
      );
  }
  return null;
}

/// 按名字找 @position-try 候选；同名时后者覆盖前者。
CssPositionTryRule? _candidateRule(
  String? name,
  List<CssPositionTryRule> positionTryRules,
) {
  if (name == null) {
    return null;
  }
  for (var i = positionTryRules.length - 1; i >= 0; i--) {
    if (positionTryRules[i].name == name) {
      return positionTryRules[i];
    }
  }
  return null;
}

/// 以锚点中心为轴镜像（规范里 flip-block 就是「沿 block 轴翻转」）。
AnchorPlacement _mirror(
  AnchorPlacement base,
  AnchorRect anchor,
  AnchorSize floaterSize,
  AnchorRect cb, {
  required bool block,
  required bool inline,
  required String name,
}) {
  final ({double left, double top}) pos =
      placementPosition(base, floaterSize, containingBlock: cb);
  double x = pos.left;
  double y = pos.top;
  if (inline) {
    x = anchor.left + anchor.right - x - floaterSize.width;
  }
  if (block) {
    y = anchor.top + anchor.bottom - y - floaterSize.height;
  }
  return AnchorPlacement(
    left: x - cb.left,
    top: y - cb.top,
    right: cb.right - (x + floaterSize.width),
    bottom: cb.bottom - (y + floaterSize.height),
    side: base.side,
    flipped: true,
    fallbackName: name,
  );
}

/// 由 inset 回推浮层在包含块里的绝对左上角（相对包含块）。
///
/// [containingBlock] 缺省时按视口解析（只给 right/bottom 时用不到）。
({double left, double top}) placementPosition(
  AnchorPlacement placement,
  AnchorSize floaterSize, {
  AnchorRect? containingBlock,
}) {
  final double cbWidth = containingBlock?.width ?? 0;
  final double cbHeight = containingBlock?.height ?? 0;
  final double x = placement.left ?? (cbWidth - (placement.right ?? 0) - floaterSize.width);
  final double y = placement.top ?? (cbHeight - (placement.bottom ?? 0) - floaterSize.height);
  return (left: x, top: y);
}

bool _fits(AnchorPlacement placement, AnchorSize floaterSize, AnchorRect cb, double tolerance) {
  final ({double left, double top}) pos = placementPosition(
    placement,
    floaterSize,
    containingBlock: cb,
  );
  return pos.left >= -tolerance &&
      pos.top >= -tolerance &&
      pos.left + floaterSize.width <= cb.width + tolerance &&
      pos.top + floaterSize.height <= cb.height + tolerance;
}

AnchorPlacement _withSide(
  AnchorPlacement placement,
  AnchorRect anchor,
  AnchorSize floaterSize, {
  required bool flipped,
}) {
  final ({double left, double top}) pos = placementPosition(placement, floaterSize);
  final double top = pos.top;
  final double bottom = top + floaterSize.height;
  final double left = pos.left;
  final double right = left + floaterSize.width;
  AnchorSide? side;
  if (bottom <= anchor.top + 0.01) {
    side = AnchorSide.top;
  } else if (top >= anchor.bottom - 0.01) {
    side = AnchorSide.bottom;
  } else if (right <= anchor.left + 0.01) {
    side = AnchorSide.left;
  } else if (left >= anchor.right - 0.01) {
    side = AnchorSide.right;
  }
  return AnchorPlacement(
    left: placement.left,
    top: placement.top,
    right: placement.right,
    bottom: placement.bottom,
    side: side,
    flipped: flipped,
    fallbackName: placement.fallbackName,
  );
}
