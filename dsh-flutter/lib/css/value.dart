/// CSS 属性值解析器：把声明里的原始文本解析成结构化值。
///
/// 支持：
///  - 长度 px / em / rem / % / vw / vh / vmin / vmax / pt / pc / cm / mm / in / q / ch / ex，
///    以及视口变体 dvh/dvw/svh/svw/lvh/lvw、视口轴 vi/vb、容器单位 cqw/cqh/cqi/cqb/cqmin/cqmax、
///    行高单位 lh/rlh，无单位 0；CssLength.toPx 带基准换算（字号、行高、视口、容器、百分比基数）。
///  - 颜色 #rgb / #rgba / #rrggbb / #rrggbbaa、rgb()/rgba()（数字或百分比、逗号或空格语法、
///    "/ alpha"）、hsl()/hsla()（deg/turn/rad/grad）、148 个 CSS 命名色、transparent，
///    以及 color-mix(in srgb, A p%, B)（预乘 alpha 混合）。
///  - 数值：纯数字与百分比。
///  - 关键字：任意标识符（flex-start / center / space-between / nowrap / hidden / ellipsis）。
///  - 函数：calc() 四则运算 + 嵌套括号 + 混合单位，min() / max() / clamp()；
///    anchor() / anchor-size()（含锚点名、center / inside / outside / 百分比与 fallback）；
///    其他函数保留名字与原始参数。
///  - 锚点定位属性：anchor-name / position-anchor / position-area（旧名 inset-area，
///    含 span-* 与 span-all 的三块网格）/ position-try-fallbacks（flip-* 与位置区域候选）。
///  - 列表：按顶层空白切分（括号内不切），"0 12px" / "1px solid #ccc" / "0 0 0 0.5px rgba(...)"。
///
/// 不支持：
///  - lab()/lch()/oklab()/oklch()、device-cmyk()、rgb(none ...)，color-mix 的
///    oklab/oklch/hsl 等色彩空间（按 srgb 近似）。
///  - calc() 内的 var()：层叠阶段已做文本替换，这里只认字面量。
///  - ch / ex 需要真实字体度量，按 fontSize * 0.5 近似。
///  - calc() 里出现纯数值与长度相加时，数值按 px 处理。
library;

import 'dart:math' as math;

/// 长度单位。
///
/// vw/vh 系列按视口换算；d*/s*/l* 变体在移动端没有动态工具栏，统一按视口；
/// 容器单位 cq* 在不知道容器尺寸时回退到视口（CSS 的 small-viewport 回退）。
enum LengthUnit {
  px,
  em,
  rem,
  percent,
  vw,
  vh,
  vmin,
  vmax,
  pt,
  pc,
  cm,
  mm,
  inch,
  q,
  ch,
  ex,
  dvw,
  dvh,
  svw,
  svh,
  lvw,
  lvh,
  vi,
  vb,
  cqw,
  cqh,
  cqi,
  cqb,
  cqmin,
  cqmax,
  lh,
  rlh,
}

/// 单位后缀文本。
String unitSuffix(LengthUnit unit) {
  switch (unit) {
    case LengthUnit.percent:
      return '%';
    case LengthUnit.px:
      return 'px';
    case LengthUnit.em:
      return 'em';
    case LengthUnit.rem:
      return 'rem';
    case LengthUnit.vw:
      return 'vw';
    case LengthUnit.vh:
      return 'vh';
    case LengthUnit.vmin:
      return 'vmin';
    case LengthUnit.vmax:
      return 'vmax';
    case LengthUnit.pt:
      return 'pt';
    case LengthUnit.pc:
      return 'pc';
    case LengthUnit.cm:
      return 'cm';
    case LengthUnit.mm:
      return 'mm';
    case LengthUnit.inch:
      return 'in';
    case LengthUnit.q:
      return 'q';
    case LengthUnit.ch:
      return 'ch';
    case LengthUnit.ex:
      return 'ex';
    case LengthUnit.dvw:
      return 'dvw';
    case LengthUnit.dvh:
      return 'dvh';
    case LengthUnit.svw:
      return 'svw';
    case LengthUnit.svh:
      return 'svh';
    case LengthUnit.lvw:
      return 'lvw';
    case LengthUnit.lvh:
      return 'lvh';
    case LengthUnit.vi:
      return 'vi';
    case LengthUnit.vb:
      return 'vb';
    case LengthUnit.cqw:
      return 'cqw';
    case LengthUnit.cqh:
      return 'cqh';
    case LengthUnit.cqi:
      return 'cqi';
    case LengthUnit.cqb:
      return 'cqb';
    case LengthUnit.cqmin:
      return 'cqmin';
    case LengthUnit.cqmax:
      return 'cqmax';
    case LengthUnit.lh:
      return 'lh';
    case LengthUnit.rlh:
      return 'rlh';
  }
}

/// 数字的紧凑文本（整数不带 .0）。
String numberText(double value) => value == value.roundToDouble() ? '${value.toInt()}' : '$value';

/// 换算基准：字号、根字号、行高、视口尺寸、容器尺寸。
///
/// 容器尺寸未知时容器单位（cq*）按视口换算，与 CSS 在容器查询语境之外
/// 的 small-viewport 回退一致；行高未知时 lh/rlh 按 1.2 × 字号近似。
class ValueContext {
  const ValueContext({
    this.fontSize = 16,
    this.rootFontSize = 16,
    this.viewportWidth = 1280,
    this.viewportHeight = 800,
    this.containerWidth,
    this.containerHeight,
    this.lineHeight,
    this.rootLineHeight,
  });

  final double fontSize;
  final double rootFontSize;
  final double viewportWidth;
  final double viewportHeight;

  /// 容器查询容器的内容宽度（cqw/cqi 用）；null 表示回退视口。
  final double? containerWidth;

  /// 容器查询容器的内容高度（cqh/cqb 用）；null 表示回退视口。
  final double? containerHeight;

  /// 当前元素的行高（lh 用）；null 时按 1.2 × fontSize。
  final double? lineHeight;

  /// 根元素的行高（rlh 用）；null 时按 1.2 × rootFontSize。
  final double? rootLineHeight;

  /// 容器宽度（未给时回退视口宽度）。
  double get containerWidthOrViewport => containerWidth ?? viewportWidth;

  /// 容器高度（未给时回退视口高度）。
  double get containerHeightOrViewport => containerHeight ?? viewportHeight;

  /// 当前行高（未给时按 1.2 倍字号）。
  double get lineHeightOrNormal => lineHeight ?? fontSize * 1.2;

  /// 根行高（未给时按 1.2 倍根字号）。
  double get rootLineHeightOrNormal => rootLineHeight ?? rootFontSize * 1.2;

  ValueContext copyWith({
    double? fontSize,
    double? rootFontSize,
    double? viewportWidth,
    double? viewportHeight,
    double? containerWidth,
    double? containerHeight,
    double? lineHeight,
    double? rootLineHeight,
  }) {
    return ValueContext(
      fontSize: fontSize ?? this.fontSize,
      rootFontSize: rootFontSize ?? this.rootFontSize,
      viewportWidth: viewportWidth ?? this.viewportWidth,
      viewportHeight: viewportHeight ?? this.viewportHeight,
      containerWidth: containerWidth ?? this.containerWidth,
      containerHeight: containerHeight ?? this.containerHeight,
      lineHeight: lineHeight ?? this.lineHeight,
      rootLineHeight: rootLineHeight ?? this.rootLineHeight,
    );
  }

  @override
  String toString() =>
      'ValueContext($fontSize' 'px, root $rootFontSize' 'px, $viewportWidth' 'x$viewportHeight)';
}

/// 所有解析结果值的公共父类型。
abstract class CssValue {
  const CssValue();

  /// 归一化回 CSS 文本，便于调试与断言。
  String toCss();
}

/// 单单位长度。
class CssLength extends CssValue {
  const CssLength(this.value, this.unit);

  const CssLength.px(this.value) : unit = LengthUnit.px;

  static const CssLength zero = CssLength(0, LengthUnit.px);

  final double value;
  final LengthUnit unit;

  bool get isZero => value == 0;

  bool get isPercent => unit == LengthUnit.percent;

  /// 换算成 px。百分比需要 percentBase（padding 的百分比基数是包含块宽度）。
  double toPx(ValueContext ctx, {double percentBase = 0}) {
    switch (unit) {
      case LengthUnit.px:
        return value;
      case LengthUnit.em:
        return value * ctx.fontSize;
      case LengthUnit.rem:
        return value * ctx.rootFontSize;
      case LengthUnit.percent:
        return value / 100.0 * percentBase;
      case LengthUnit.vw:
        return value / 100.0 * ctx.viewportWidth;
      case LengthUnit.vh:
        return value / 100.0 * ctx.viewportHeight;
      case LengthUnit.vmin:
        return value / 100.0 * math.min(ctx.viewportWidth, ctx.viewportHeight);
      case LengthUnit.vmax:
        return value / 100.0 * math.max(ctx.viewportWidth, ctx.viewportHeight);
      case LengthUnit.pt:
        return value * 96.0 / 72.0;
      case LengthUnit.pc:
        return value * 16.0;
      case LengthUnit.cm:
        return value * 96.0 / 2.54;
      case LengthUnit.mm:
        return value * 96.0 / 25.4;
      case LengthUnit.inch:
        return value * 96.0;
      case LengthUnit.q:
        return value * 96.0 / 25.4 / 4.0;
      case LengthUnit.ch:
        return value * ctx.fontSize * 0.5;
      case LengthUnit.ex:
        return value * ctx.fontSize * 0.5;
      case LengthUnit.dvw:
      case LengthUnit.svw:
      case LengthUnit.lvw:
        return value / 100.0 * ctx.viewportWidth;
      case LengthUnit.dvh:
      case LengthUnit.svh:
      case LengthUnit.lvh:
        return value / 100.0 * ctx.viewportHeight;
      // vi/vb 跟随书写方向；本仓库只做水平书写，vi 即宽度、vb 即高度。
      case LengthUnit.vi:
        return value / 100.0 * ctx.viewportWidth;
      case LengthUnit.vb:
        return value / 100.0 * ctx.viewportHeight;
      case LengthUnit.cqw:
      case LengthUnit.cqi:
        return value / 100.0 * ctx.containerWidthOrViewport;
      case LengthUnit.cqh:
      case LengthUnit.cqb:
        return value / 100.0 * ctx.containerHeightOrViewport;
      case LengthUnit.cqmin:
        return value / 100.0 * math.min(ctx.containerWidthOrViewport, ctx.containerHeightOrViewport);
      case LengthUnit.cqmax:
        return value / 100.0 * math.max(ctx.containerWidthOrViewport, ctx.containerHeightOrViewport);
      case LengthUnit.lh:
        return value * ctx.lineHeightOrNormal;
      case LengthUnit.rlh:
        return value * ctx.rootLineHeightOrNormal;
    }
  }

  @override
  String toCss() => numberText(value) + unitSuffix(unit);

  @override
  bool operator ==(Object other) =>
      other is CssLength && other.value == value && other.unit == unit;

  @override
  int get hashCode => Object.hash(value, unit);

  @override
  String toString() => 'CssLength(${toCss()})';
}

/// 纯数字或百分比（opacity / flex-grow / line-height 等非长度上下文）。
class CssNumber extends CssValue {
  const CssNumber(this.value, {this.isPercent = false});

  final double value;
  final bool isPercent;

  @override
  String toCss() => isPercent ? '${numberText(value)}%' : numberText(value);

  @override
  bool operator ==(Object other) =>
      other is CssNumber && other.value == value && other.isPercent == isPercent;

  @override
  int get hashCode => Object.hash(value, isPercent);

  @override
  String toString() => 'CssNumber(${toCss()})';
}

/// 关键字（标识符），统一小写保存。
class CssKeyword extends CssValue {
  const CssKeyword(this.name);

  final String name;

  bool isOneOf(Set<String> names) => names.contains(name);

  @override
  String toCss() => name;

  @override
  bool operator ==(Object other) => other is CssKeyword && other.name == name;

  @override
  int get hashCode => name.hashCode;

  @override
  String toString() => 'CssKeyword($name)';
}

/// 结构化颜色，alpha 在 [0, 1]。
class CssColor extends CssValue {
  const CssColor(this.r, this.g, this.b, [this.a = 1.0]);

  static const CssColor transparent = CssColor(0, 0, 0, 0);
  static const CssColor black = CssColor(0, 0, 0);
  static const CssColor white = CssColor(255, 255, 255);

  /// 0xRRGGBB 或 0xAARRGGBB。
  factory CssColor.fromInt(int value) {
    if (value <= 0xFFFFFF) {
      return CssColor((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF);
    }
    return CssColor(
      (value >> 16) & 0xFF,
      (value >> 8) & 0xFF,
      value & 0xFF,
      ((value >> 24) & 0xFF) / 255.0,
    );
  }

  final int r;
  final int g;
  final int b;
  final double a;

  bool get isTransparent => a == 0;

  /// 0xAARRGGBB，方便上层直接喂给 Flutter 的 Color。
  int get argb {
    final int alpha = (a.clamp(0.0, 1.0) * 255).round();
    return (alpha << 24) | (r.clamp(0, 255) << 16) | (g.clamp(0, 255) << 8) | b.clamp(0, 255);
  }

  CssColor withAlpha(double alpha) => CssColor(r, g, b, alpha.clamp(0.0, 1.0));

  /// 与另一颜色线性混合，t 为 [0,1]。
  ///
  /// 按 CSS Color 4 §12 的 **预乘 alpha** 插值：先乘各自的 alpha 再插值，最后
  /// 反预乘。直接对分量插值会让 `transparent`（0,0,0,0）参与混合时把颜色往
  /// 黑/灰方向脏过去 —— `white -> transparent` 的中点是半透明白，不是半透明灰。
  CssColor mix(CssColor other, double t) {
    double lerp(num x, num y) => x + (y - x) * t;
    final double alpha = lerp(a, other.a);
    // 两端都全透明时没有可反预乘的颜色，分量保持 0。
    if (alpha <= 0) {
      return CssColor(0, 0, 0, 0);
    }
    // 预乘 r/g/b 再插值，最后除以结果 alpha 还原成直通 alpha 的分量。
    final double pr = lerp(r * a, other.r * other.a) / alpha;
    final double pg = lerp(g * a, other.g * other.a) / alpha;
    final double pb = lerp(b * a, other.b * other.a) / alpha;
    return CssColor(
      pr.round().clamp(0, 255),
      pg.round().clamp(0, 255),
      pb.round().clamp(0, 255),
      alpha.clamp(0.0, 1.0),
    );
  }

  @override
  String toCss() {
    if (a >= 1.0) {
      return '#${_hex(r)}${_hex(g)}${_hex(b)}';
    }
    return 'rgba($r, $g, $b, ${a.toStringAsFixed(3)})';
  }

  @override
  bool operator ==(Object other) =>
      other is CssColor && other.r == r && other.g == g && other.b == b && other.a == a;

  @override
  int get hashCode => Object.hash(r, g, b, a);

  @override
  String toString() => 'CssColor(${toCss()})';
}

String _hex(int value) => value.toRadixString(16).padLeft(2, '0').toUpperCase();

/// 一个矩形（相对根 / 视口的坐标与尺寸）。
///
/// 本层不依赖 Flutter，所以自带一个最小矩形类型：anchor() 需要按边取值，
/// 布局层把已布局节点的矩形适配成它即可。
class AnchorRect {
  const AnchorRect({required this.left, required this.top, required this.width, required this.height});

  /// 由左/上/右/下四条边构造。
  factory AnchorRect.fromLTRB(double left, double top, double right, double bottom) =>
      AnchorRect(left: left, top: top, width: right - left, height: bottom - top);

  /// 左边缘 X。
  final double left;

  /// 上边缘 Y。
  final double top;

  /// 宽。
  final double width;

  /// 高。
  final double height;

  /// 右边缘 X。
  double get right => left + width;

  /// 下边缘 Y。
  double get bottom => top + height;

  /// 水平中心 X。
  double get centerX => left + width / 2;

  /// 垂直中心 Y。
  double get centerY => top + height / 2;

  /// 按边的名字取坐标；center 返回该排列方向的中点（top/bottom 轴取 centerY）。
  double edge(String side) {
    switch (side.toLowerCase()) {
      case 'top':
      case 'block-start':
      case 'y-start':
      case 'y-self-start':
        return top;
      case 'bottom':
      case 'block-end':
      case 'y-end':
      case 'y-self-end':
        return bottom;
      case 'left':
      case 'inline-start':
      case 'x-start':
      case 'x-self-start':
        return left;
      case 'right':
      case 'inline-end':
      case 'x-end':
      case 'x-self-end':
        return right;
      default:
        return left;
    }
  }

  @override
  String toString() =>
      'AnchorRect($left, $top, $width x $height)';
}

/// anchor() / anchor-size() 的求值上下文。
///
/// [anchor] 是浮层默认关联的锚点（position-anchor 命中或 auto 隐式锚点）相对根的矩形；
/// [anchors] 是按 anchor-name 索引的全部锚点，供 `anchor(--name bottom)` 与
/// `anchor-size(--name width)` 显式引用；两者都为空时表达式回退到 fallback。
class AnchorContext {
  const AnchorContext({
    this.anchor,
    this.anchors = const <String, AnchorRect>{},
    this.axis = 'y',
    this.side = 'top',
  });

  /// 默认锚点矩形（相对根 / 视口原点）。
  final AnchorRect? anchor;

  /// 具名锚点表：anchor-name -> 矩形。
  final Map<String, AnchorRect> anchors;

  /// 当前 inset 属性所在的轴：x（left/right）或 y（top/bottom）。
  final String axis;

  /// 当前 inset 属性名（top/right/bottom/left），用于 inside / outside 与百分比起点。
  final String side;

  /// 同一锚点、换成另一条 inset 属性的上下文。
  AnchorContext forSide(String side) => AnchorContext(
        anchor: anchor,
        anchors: anchors,
        axis: (side == 'left' || side == 'right') ? 'x' : 'y',
        side: side,
      );

  /// 按名字找锚点；[name] 为 null/auto 时用默认锚点。
  ///
  /// 显式写了名字却在表里找不到时返回 null（按规范走 anchor() 的 fallback），
  /// 不会退回到默认锚点。
  AnchorRect? pick(String? name) {
    if (name == null || name.isEmpty || name == 'auto') {
      return anchor ?? (anchors.length == 1 ? anchors.values.first : null);
    }
    return anchors[name];
  }

  @override
  String toString() => 'AnchorContext(default: ' '$anchor, named: ' '${anchors.length})';
}

/// anchor() 里的边：物理 top/right/bottom/left + center、逻辑 start/end 与 percentage。
class CssAnchorSide {
  const CssAnchorSide(this.keyword, [this.percentage]);

  /// top / right / bottom / left / center / start / end / inside / outside / self-start / self-end。
  final String keyword;

  /// anchor(50%) 的百分比位置（沿 inset 属性的轴，从锚点起始边算起）；未写时为 null。
  final double? percentage;

  @override
  String toString() => 'CssAnchorSide(' '$keyword' '${percentage == null ? '' : ' @$percentage%'})';
}

/// 数学表达式节点，resolve 统一换算成 px（百分比按 percentBase）。
abstract class CalcNode {
  const CalcNode();

  /// 求值。[anchors] 提供 anchor() / anchor-size() 的求值基准（不含锚点的表达式可为 null）。
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors);

  String toCss();
}

class _CalcLiteral extends CalcNode {
  const _CalcLiteral(this.value, {this.isPercent = false});

  final double value;
  final bool isPercent;

  @override
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors) =>
      isPercent ? value / 100.0 * percentBase : value;

  @override
  String toCss() => isPercent ? '${numberText(value)}%' : numberText(value);
}

class _CalcLengthNode extends CalcNode {
  const _CalcLengthNode(this.length);

  final CssLength length;

  @override
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors) =>
      length.toPx(ctx, percentBase: percentBase);

  @override
  String toCss() => length.toCss();
}

class _CalcBinary extends CalcNode {
  const _CalcBinary(this.op, this.left, this.right);

  final String op;
  final CalcNode left;
  final CalcNode right;

  @override
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors) {
    final double l = left.resolve(ctx, percentBase, anchors);
    final double r = right.resolve(ctx, percentBase, anchors);
    switch (op) {
      case '+':
        return l + r;
      case '-':
        return l - r;
      case '*':
        return l * r;
      case '/':
        return r == 0 ? 0 : l / r;
    }
    return 0;
  }

  @override
  String toCss() => '(${left.toCss()} $op ${right.toCss()})';
}

/// `anchor([<name>? <side>][, <fallback>])`：inset 属性相对锚点某条边的距离。
///
/// CSS 语义：inset 的值是「浮层对应边到包含块对应边的距离」。因此
/// top: anchor(bottom) 表示 top 的数值等于锚点 bottom 到包含块上边的距离，
/// 也就是浮层上边落在锚点下边。锚点不存在时用 fallback（无 fallback 按 0）。
class _CalcAnchor extends CalcNode {
  const _CalcAnchor({this.name, this.side = 'bottom', this.percentage, this.fallback});

  /// 显式锚点名（anchor(--x bottom)）；null 表示用默认锚点。
  final String? name;

  /// top / right / bottom / left / center / start / end / inside / outside。
  final String side;

  /// anchor(50%) 的百分比位置。
  final double? percentage;

  /// 锚点缺失时的回退值。
  final CalcNode? fallback;

  @override
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors) {
    final AnchorRect? rect = anchors?.pick(name);
    if (rect == null) {
      return fallback?.resolve(ctx, percentBase, anchors) ?? 0;
    }
    if (percentage != null) {
      final bool vertical = (anchors?.axis ?? 'y') == 'y';
      final double start = vertical ? rect.top : rect.left;
      final double size = vertical ? rect.height : rect.width;
      return start + size * percentage! / 100.0;
    }
    return _edgeOf(rect, side, anchors);
  }

  /// anchor() 是否沿垂直轴（top/bottom 合法）。
  bool get isVertical {
    final String key = side.toLowerCase();
    return key == 'top' ||
        key == 'bottom' ||
        key == 'center' ||
        key == 'start' ||
        key == 'end' ||
        key == 'inside' ||
        key == 'outside';
  }

  @override
  String toCss() => 'anchor(' '${name == null ? '' : '$name '}' '$side)';
}

/// 按轴把 anchor() 的边名解析成锚点上的实际坐标。
double _edgeOf(AnchorRect rect, String rawSide, AnchorContext? anchors) {
  final String key = rawSide.toLowerCase();
  final bool vertical = (anchors?.axis ?? 'y') == 'y';
  switch (key) {
    case 'center':
      return vertical ? rect.centerY : rect.centerX;
    case 'start':
    case 'self-start':
      return vertical ? rect.top : rect.left;
    case 'end':
    case 'self-end':
      return vertical ? rect.bottom : rect.right;
    case 'inside':
      final String side = anchors?.side ?? (vertical ? 'top' : 'left');
      return (vertical ? (side == 'top' ? rect.top : rect.bottom)
              : (side == 'left' ? rect.left : rect.right));
    case 'outside':
      final String side = anchors?.side ?? (vertical ? 'top' : 'left');
      return (vertical ? (side == 'top' ? rect.bottom : rect.top)
              : (side == 'left' ? rect.right : rect.left));
    case 'top':
      return rect.top;
    case 'bottom':
      return rect.bottom;
    case 'left':
      return rect.left;
    case 'right':
      return rect.right;
    case 'x-start':
    case 'inline-start':
      return rect.left;
    case 'x-end':
    case 'inline-end':
      return rect.right;
    case 'y-start':
    case 'block-start':
      return rect.top;
    case 'y-end':
    case 'block-end':
      return rect.bottom;
    default:
      return vertical ? rect.bottom : rect.right;
  }
}

/// `anchor-size([<name>? <dimension>][, <fallback>])`：取锚点的尺寸。
class _CalcAnchorSize extends CalcNode {
  const _CalcAnchorSize({this.name, this.dimension = 'width', this.fallback});

  /// 显式锚点名；null 表示用默认锚点。
  final String? name;

  /// width / height / inline / block / self-inline / self-block。
  final String dimension;

  /// 锚点缺失时的回退值。
  final CalcNode? fallback;

  @override
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors) {
    final AnchorRect? rect = anchors?.pick(name);
    if (rect == null) {
      return fallback?.resolve(ctx, percentBase, anchors) ?? 0;
    }
    switch (dimension.toLowerCase()) {
      case 'height':
      case 'block':
      case 'self-block':
        return rect.height;
      default:
        return rect.width;
    }
  }

  @override
  String toCss() => 'anchor-size(' '${name == null ? '' : '$name '}' '$dimension)';
}

class _CalcFunction extends CalcNode {
  const _CalcFunction(this.name, this.args);

  final String name;
  final List<CalcNode> args;

  @override
  double resolve(ValueContext ctx, double percentBase, AnchorContext? anchors) {
    final List<double> values = <double>[];
    for (final CalcNode arg in args) {
      values.add(arg.resolve(ctx, percentBase, anchors));
    }
    if (values.isEmpty) {
      return 0;
    }
    switch (name) {
      case 'min':
        return values.reduce(math.min);
      case 'max':
        return values.reduce(math.max);
      case 'clamp':
        // CSS Values 4：clamp(MIN, VAL, MAX) 严格等于 max(MIN, min(VAL, MAX))，
        // 且 MIN 优先 —— 上下限写反时取 MIN，而不是塌成 MAX（审计 #114）。
        return values.length == 3 ? math.max(values[0], math.min(values[1], values[2])) : 0;
      case 'calc':
        return values.first;
    }
    return 0;
  }

  @override
  String toCss() {
    final List<String> parts = <String>[];
    for (final CalcNode arg in args) {
      parts.add(arg.toCss());
    }
    return '$name(${parts.join(', ')})';
  }
}

/// calc() / min() / max() / clamp() 的解析结果；resolve 时才需要百分比基数与字号。
class CssCalc extends CssValue {
  const CssCalc(this.root, this.source);

  final CalcNode root;
  final String source;

  double resolve(ValueContext ctx, {double percentBase = 0, AnchorContext? anchors}) =>
      root.resolve(ctx, percentBase, anchors);

  /// 表达式里是否含 anchor() / anchor-size()（这类值要等布局后才有数值）。
  bool get hasAnchor {
    bool walk(CalcNode node) {
      if (node is _CalcAnchor || node is _CalcAnchorSize) {
        return true;
      }
      if (node is _CalcBinary) {
        return walk(node.left) || walk(node.right);
      }
      if (node is _CalcFunction) {
        for (final CalcNode arg in node.args) {
          if (walk(arg)) {
            return true;
          }
        }
      }
      return false;
    }

    return walk(root);
  }

  /// 表达式只含绝对值（无 % / em / vw 等）时可直接取 px，否则为 null。
  ///
  /// 含 anchor() / anchor-size() 时一律返回 null：那类值要等布局后才有数值。
  double? get absolutePx =>
      (_hasRelative || hasAnchor) ? null : root.resolve(const ValueContext(), 0, null);

  /// 表达式是否含百分比（百分比需要外部提供基数）。
  bool get hasPercent {
    bool walk(CalcNode node) {
      if (node is _CalcLiteral) {
        return node.isPercent;
      }
      if (node is _CalcLengthNode) {
        return node.length.unit == LengthUnit.percent;
      }
      if (node is _CalcBinary) {
        return walk(node.left) || walk(node.right);
      }
      if (node is _CalcFunction) {
        for (final CalcNode arg in node.args) {
          if (walk(arg)) {
            return true;
          }
        }
        return false;
      }
      return false;
    }

    return walk(root);
  }

  bool get _hasRelative {
    bool walk(CalcNode node) {
      if (node is _CalcLiteral) {
        return node.isPercent;
      }
      if (node is _CalcLengthNode) {
        const Set<LengthUnit> absolute = <LengthUnit>{
          LengthUnit.px,
          LengthUnit.pt,
          LengthUnit.pc,
          LengthUnit.cm,
          LengthUnit.mm,
          LengthUnit.inch,
          LengthUnit.q,
        };
        return !absolute.contains(node.length.unit);
      }
      if (node is _CalcBinary) {
        return walk(node.left) || walk(node.right);
      }
      if (node is _CalcFunction) {
        for (final CalcNode arg in node.args) {
          if (walk(arg)) {
            return true;
          }
        }
        return false;
      }
      return false;
    }

    return walk(root);
  }

  @override
  String toCss() => source;

  @override
  String toString() => 'CssCalc($source)';
}

/// 未建模的函数，保留名字与原始参数文本。
class CssFunction extends CssValue {
  const CssFunction(this.name, this.rawArgs, [this.args = const <CssValue>[]]);

  final String name;
  final String rawArgs;
  final List<CssValue> args;

  @override
  String toCss() => '$name($rawArgs)';

  @override
  bool operator ==(Object other) =>
      other is CssFunction && other.name == name && other.rawArgs == rawArgs;

  @override
  int get hashCode => Object.hash(name, rawArgs);

  @override
  String toString() => 'CssFunction(${toCss()})';
}

/// 空白分隔的值列表。
class CssValueList extends CssValue {
  const CssValueList(this.values);

  final List<CssValue> values;

  @override
  String toCss() {
    final List<String> parts = <String>[];
    for (final CssValue value in values) {
      parts.add(value.toCss());
    }
    return parts.join(' ');
  }

  @override
  String toString() => 'CssValueList(${toCss()})';
}

/// 148 个 CSS 命名色（含 gray/grey 等别名）。
const Map<String, int> namedColors = <String, int>{
  'aliceblue': 0xF0F8FF,
  'antiquewhite': 0xFAEBD7,
  'aqua': 0x00FFFF,
  'aquamarine': 0x7FFFD4,
  'azure': 0xF0FFFF,
  'beige': 0xF5F5DC,
  'bisque': 0xFFE4C4,
  'black': 0x000000,
  'blanchedalmond': 0xFFEBCD,
  'blue': 0x0000FF,
  'blueviolet': 0x8A2BE2,
  'brown': 0xA52A2A,
  'burlywood': 0xDEB887,
  'cadetblue': 0x5F9EA0,
  'chartreuse': 0x7FFF00,
  'chocolate': 0xD2691E,
  'coral': 0xFF7F50,
  'cornflowerblue': 0x6495ED,
  'cornsilk': 0xFFF8DC,
  'crimson': 0xDC143C,
  'cyan': 0x00FFFF,
  'darkblue': 0x00008B,
  'darkcyan': 0x008B8B,
  'darkgoldenrod': 0xB8860B,
  'darkgray': 0xA9A9A9,
  'darkgreen': 0x006400,
  'darkgrey': 0xA9A9A9,
  'darkkhaki': 0xBDB76B,
  'darkmagenta': 0x8B008B,
  'darkolivegreen': 0x556B2F,
  'darkorange': 0xFF8C00,
  'darkorchid': 0x9932CC,
  'darkred': 0x8B0000,
  'darksalmon': 0xE9967A,
  'darkseagreen': 0x8FBC8F,
  'darkslateblue': 0x483D8B,
  'darkslategray': 0x2F4F4F,
  'darkslategrey': 0x2F4F4F,
  'darkturquoise': 0x00CED1,
  'darkviolet': 0x9400D3,
  'deeppink': 0xFF1493,
  'deepskyblue': 0x00BFFF,
  'dimgray': 0x696969,
  'dimgrey': 0x696969,
  'dodgerblue': 0x1E90FF,
  'firebrick': 0xB22222,
  'floralwhite': 0xFFFAF0,
  'forestgreen': 0x228B22,
  'fuchsia': 0xFF00FF,
  'gainsboro': 0xDCDCDC,
  'ghostwhite': 0xF8F8FF,
  'gold': 0xFFD700,
  'goldenrod': 0xDAA520,
  'gray': 0x808080,
  'green': 0x008000,
  'greenyellow': 0xADFF2F,
  'grey': 0x808080,
  'honeydew': 0xF0FFF0,
  'hotpink': 0xFF69B4,
  'indianred': 0xCD5C5C,
  'indigo': 0x4B0082,
  'ivory': 0xFFFFF0,
  'khaki': 0xF0E68C,
  'lavender': 0xE6E6FA,
  'lavenderblush': 0xFFF0F5,
  'lawngreen': 0x7CFC00,
  'lemonchiffon': 0xFFFACD,
  'lightblue': 0xADD8E6,
  'lightcoral': 0xF08080,
  'lightcyan': 0xE0FFFF,
  'lightgoldenrodyellow': 0xFAFAD2,
  'lightgray': 0xD3D3D3,
  'lightgreen': 0x90EE90,
  'lightgrey': 0xD3D3D3,
  'lightpink': 0xFFB6C1,
  'lightsalmon': 0xFFA07A,
  'lightseagreen': 0x20B2AA,
  'lightskyblue': 0x87CEFA,
  'lightslategray': 0x778899,
  'lightslategrey': 0x778899,
  'lightsteelblue': 0xB0C4DE,
  'lightyellow': 0xFFFFE0,
  'lime': 0x00FF00,
  'limegreen': 0x32CD32,
  'linen': 0xFAF0E6,
  'magenta': 0xFF00FF,
  'maroon': 0x800000,
  'mediumaquamarine': 0x66CDAA,
  'mediumblue': 0x0000CD,
  'mediumorchid': 0xBA55D3,
  'mediumpurple': 0x9370DB,
  'mediumseagreen': 0x3CB371,
  'mediumslateblue': 0x7B68EE,
  'mediumspringgreen': 0x00FA9A,
  'mediumturquoise': 0x48D1CC,
  'mediumvioletred': 0xC71585,
  'midnightblue': 0x191970,
  'mintcream': 0xF5FFFA,
  'mistyrose': 0xFFE4E1,
  'moccasin': 0xFFE4B5,
  'navajowhite': 0xFFDEAD,
  'navy': 0x000080,
  'oldlace': 0xFDF5E6,
  'olive': 0x808000,
  'olivedrab': 0x6B8E23,
  'orange': 0xFFA500,
  'orangered': 0xFF4500,
  'orchid': 0xDA70D6,
  'palegoldenrod': 0xEEE8AA,
  'palegreen': 0x98FB98,
  'paleturquoise': 0xAFEEEE,
  'palevioletred': 0xDB7093,
  'papayawhip': 0xFFEFD5,
  'peachpuff': 0xFFDAB9,
  'peru': 0xCD853F,
  'pink': 0xFFC0CB,
  'plum': 0xDDA0DD,
  'powderblue': 0xB0E0E6,
  'purple': 0x800080,
  'rebeccapurple': 0x663399,
  'red': 0xFF0000,
  'rosybrown': 0xBC8F8F,
  'royalblue': 0x4169E1,
  'saddlebrown': 0x8B4513,
  'salmon': 0xFA8072,
  'sandybrown': 0xF4A460,
  'seagreen': 0x2E8B57,
  'seashell': 0xFFF5EE,
  'sienna': 0xA0522D,
  'silver': 0xC0C0C0,
  'skyblue': 0x87CEEB,
  'slateblue': 0x6A5ACD,
  'slategray': 0x708090,
  'slategrey': 0x708090,
  'snow': 0xFFFAFA,
  'springgreen': 0x00FF7F,
  'steelblue': 0x4682B4,
  'tan': 0xD2B48C,
  'teal': 0x008080,
  'thistle': 0xD8BFD8,
  'tomato': 0xFF6347,
  'turquoise': 0x40E0D0,
  'violet': 0xEE82EE,
  'wheat': 0xF5DEB3,
  'white': 0xFFFFFF,
  'whitesmoke': 0xF5F5F5,
  'yellow': 0xFFFF00,
  'yellowgreen': 0x9ACD32,
};

final RegExp _numberRe = RegExp(r'^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$');
final RegExp _lengthRe = RegExp(
  r'^([+-]?(?:\d+\.?\d*|\.\d+))(px|em|rem|%|vw|vh|vmin|vmax|pt|pc|cm|mm|in|q|ch|ex'
  r'|dvw|dvh|svw|svh|lvw|lvh|vi|vb|cqw|cqh|cqi|cqb|cqmin|cqmax|lh|rlh)$',
  caseSensitive: false,
);
final RegExp _keywordRe = RegExp(r'^-?[a-zA-Z][a-zA-Z0-9_-]*$');
final RegExp _wsRe = RegExp(r'\s');
final RegExp _identStartRe = RegExp(r'[a-zA-Z-]');

const Map<String, LengthUnit> _units = <String, LengthUnit>{
  'px': LengthUnit.px,
  'em': LengthUnit.em,
  'rem': LengthUnit.rem,
  '%': LengthUnit.percent,
  'vw': LengthUnit.vw,
  'vh': LengthUnit.vh,
  'vmin': LengthUnit.vmin,
  'vmax': LengthUnit.vmax,
  'pt': LengthUnit.pt,
  'pc': LengthUnit.pc,
  'cm': LengthUnit.cm,
  'mm': LengthUnit.mm,
  'in': LengthUnit.inch,
  'q': LengthUnit.q,
  'ch': LengthUnit.ch,
  'ex': LengthUnit.ex,
  'dvw': LengthUnit.dvw,
  'dvh': LengthUnit.dvh,
  'svw': LengthUnit.svw,
  'svh': LengthUnit.svh,
  'lvw': LengthUnit.lvw,
  'lvh': LengthUnit.lvh,
  'vi': LengthUnit.vi,
  'vb': LengthUnit.vb,
  'cqw': LengthUnit.cqw,
  'cqh': LengthUnit.cqh,
  'cqi': LengthUnit.cqi,
  'cqb': LengthUnit.cqb,
  'cqmin': LengthUnit.cqmin,
  'cqmax': LengthUnit.cqmax,
  'lh': LengthUnit.lh,
  'rlh': LengthUnit.rlh,
};

/// 解析单个长度；无单位 0 视为 0px。失败返回 null。
CssLength? tryParseLength(String input) {
  final String s = input.trim().toLowerCase();
  if (s.isEmpty) {
    return null;
  }
  if (s == '0') {
    return CssLength.zero;
  }
  final RegExpMatch? m = _lengthRe.firstMatch(s);
  if (m == null) {
    return null;
  }
  return CssLength(double.parse(m.group(1)!), _units[m.group(2)!]!);
}

/// 解析纯数字或百分比。失败返回 null。
CssNumber? tryParseNumber(String input) {
  final String s = input.trim();
  if (s.isEmpty) {
    return null;
  }
  if (s.endsWith('%')) {
    final String body = s.substring(0, s.length - 1).trim();
    if (!_numberRe.hasMatch(body)) {
      return null;
    }
    return CssNumber(double.parse(body), isPercent: true);
  }
  if (!_numberRe.hasMatch(s)) {
    return null;
  }
  return CssNumber(double.parse(s));
}

/// 解析 CSS 时间（`100ms` / `0.2s` / `1s`），返回**毫秒**；无法解析返回 null。
///
/// 时间不参与单位换算（CSS 时间的两种单位是固定的），所以这里直接给数值，
/// 由调用方（transition / animation 解析）包成 Duration。
double? tryParseTimeMs(String input) {
  final String s = input.trim().toLowerCase();
  if (s.isEmpty) {
    return null;
  }
  final RegExpMatch? match = RegExp(r'^([+-]?(?:\d+(?:\.\d+)?|\.\d+))(ms|s)$').firstMatch(s);
  if (match == null) {
    return null;
  }
  final double value = double.parse(match.group(1)!);
  return match.group(2) == 's' ? value * 1000 : value;
}

/// 解析关键字（标识符）；不是标识符返回 null。
CssKeyword? tryParseKeyword(String input) {
  final String s = input.trim().toLowerCase();
  if (!_keywordRe.hasMatch(s)) {
    return null;
  }
  return CssKeyword(s);
}

/// 解析颜色；失败返回 null。
CssColor? tryParseColor(String input) {
  final String s = input.trim().toLowerCase();
  if (s.isEmpty) {
    return null;
  }
  if (s == 'transparent') {
    return CssColor.transparent;
  }
  final int? named = namedColors[s];
  if (named != null) {
    return CssColor.fromInt(named);
  }
  if (s.startsWith('#')) {
    return _parseHexColor(s.substring(1));
  }
  // 函数名允许连字符：color-mix() / color(display-p3 ...) / -webkit-xxx()。
  final RegExpMatch? fn = RegExp(r'^([a-z][a-z0-9-]*)\((.*)\)$', dotAll: true).firstMatch(s);
  if (fn == null) {
    return null;
  }
  final String name = fn.group(1)!;
  final String body = fn.group(2)!;
  if (name == 'rgb' || name == 'rgba') {
    return _parseRgb(body);
  }
  if (name == 'hsl' || name == 'hsla') {
    return _parseHsl(body);
  }
  if (name == 'color-mix') {
    return tryParseColorMix(body);
  }
  return null;
}

/// 解析 color-mix()；只认 srgb 色彩空间（其它空间按 srgb 近似）。
///
/// 语法：`color-mix(in srgb, <color> [<percentage>], <color> [<percentage>])`。
/// 两端都给百分比时按给定权重、并以它们之和归一化；只给一端时另一端 = 100% - 该端
/// （CSS Color 5「缺失百分比由另一个补足」）；两端都缺省时 50/50。
/// 两端权重之和不足 100% 时，颜色分量仍按归一化权重混合，但最终 alpha 按
/// min(1, total/100) 缩放（审计 #112）；一端是 transparent 时透明度由透明端
/// 占的权重直接决定（「色 18% + transparent」= 0.18）。
CssColor? tryParseColorMix(String body) {
  final _ColorMix? mix = _parseColorMixChannels(body);
  if (mix == null || mix.weight <= 0) {
    return null;
  }
  final double alpha = mix.weight.clamp(0.0, 1.0);
  if (mix.mixedAlpha <= 0) {
    return CssColor.transparent;
  }
  double channel(int av, int bv) =>
      ((av * mix.alphaA * mix.weightA) + (bv * mix.alphaB * mix.weightB)) /
          mix.mixedAlpha;
  return CssColor(
    channel(mix.a.r, mix.b.r).round().clamp(0, 255),
    channel(mix.a.g, mix.b.g).round().clamp(0, 255),
    channel(mix.a.b, mix.b.b).round().clamp(0, 255),
    alpha,
  );
}

/// color-mix 的混合结果：归一化权重混出的 rgb + 两端 alpha 的加权值，
/// 以及最终权重 [weight]（= min(1, total/100)）。
///
/// 拆成「权重」和「通道」两部分，是因为 CSS Color 5 对 p1+p2<100% 的处理是：
/// 颜色分量按**归一化**权重混合，但最终 alpha 只按 total 缩放 —— 两者分母不同，
/// 一个函数返回不了（需要调用方自己组合、又会各自算出不同实现）。
class _ColorMix {
  const _ColorMix({
    required this.a,
    required this.b,
    required this.alphaA,
    required this.alphaB,
    required this.weightA,
    required this.weightB,
    required this.mixedAlpha,
    required this.weight,
  });

  final CssColor a;
  final CssColor b;
  final double alphaA;
  final double alphaB;
  final double weightA;
  final double weightB;

  /// 两端 alpha 的归一化加权和（预乘通道混合的分母）。
  final double mixedAlpha;

  /// 最终 alpha 缩放：min(1, total/100)。
  final double weight;
}

/// color-mix 的每一段（按顶层逗号切，括号内逗号不算），以及该段里第一个
/// 已能解析成颜色的 token 的起点 —— `var(--x) 18%` 里的 `var(--x)` 已展开成
/// 颜色，百分比必须接在它后面，不能自己单独成段（审计 #112 回归的根因）。
class _MixSegment {
  const _MixSegment(this.text, this.colorStart);

  final String text;

  /// 该段中第一个可解析为颜色的 token 的字符偏移；没有时为 -1。
  final int colorStart;
}

List<_MixSegment> _splitMix(String body) {
  final List<String> parts = <String>[];
  final List<int> starts = <int>[];
  final StringBuffer buf = StringBuffer();
  int segStart = 0;
  int depth = 0;
  for (int i = 0; i < body.length; i++) {
    final String ch = body[i];
    if (ch == '(' || ch == '[') {
      depth++;
    } else if (ch == ')' || ch == ']') {
      depth = math.max(0, depth - 1);
    } else if (depth == 0 && ch == ',') {
      final String pending = buf.toString();
      if (pending.trim().isNotEmpty) {
        parts.add(pending.trim());
        starts.add(segStart);
      }
      buf.clear();
      segStart = i + 1;
      continue;
    }
    buf.write(ch);
  }
  final String tail = buf.toString();
  if (tail.trim().isNotEmpty) {
    parts.add(tail.trim());
    starts.add(segStart);
  }
  final List<_MixSegment> out = <_MixSegment>[];
  for (int k = 0; k < parts.length; k++) {
    out.add(_MixSegment(parts[k], _colorTokenStart(parts[k])));
  }
  return out;
}

/// 去掉函数括号**内部**的空白（`rgb(245, 158, 11)` → `rgb(245,158,11)`）。
///
/// 只动括号内的空白：颜色函数里的逗号/斜杠语义无关空白，去掉后段内就只剩
/// 「颜色 + 百分比」两截，切分不会再被函数内部的空格误导。
String _squeezeFunctionSpaces(String text) {
  final StringBuffer out = StringBuffer();
  int depth = 0;
  for (int i = 0; i < text.length; i++) {
    final String ch = text[i];
    if (ch == '(') {
      depth++;
    } else if (ch == ')') {
      depth = math.max(0, depth - 1);
    }
    if (depth > 0 && _wsRe.hasMatch(ch)) {
      continue;
    }
    out.write(ch);
  }
  return out.toString();
}

/// 从 [start] 起那个颜色 token 的长度（函数色按括号配对算，单 token 色到空白/逗号止）。
int _colorTokenLength(String text, int start) {
  int j = start;
  while (j < text.length && !_wsRe.hasMatch(text[j]) && text[j] != '(') {
    j++;
  }
  if (j < text.length && text[j] == '(') {
    int d = 0;
    for (; j < text.length; j++) {
      if (text[j] == '(') {
        d++;
      } else if (text[j] == ')') {
        d--;
        if (d == 0) {
          return j + 1 - start;
        }
      }
    }
    return text.length - start;
  }
  while (j < text.length && !_wsRe.hasMatch(text[j]) && text[j] != ',') {
    j++;
  }
  return j - start;
}

/// 段里第一个「颜色」的起点；没有时可解析的候选时返回 -1。
///
/// 颜色可能是**带空格的函数形式**（`rgb(245, 158, 11)`），所以不能按空白切词后
/// 逐个 tryParse —— 那样会切出 `rgb(245,` 这种半截 token。这里按字符扫：
///   * `#` / 命名色 / `transparent`：整段单 token 颜色，直接认；
///   * 函数色（`rgb(...)`/`hsl(...)`/`color(...)`/`color-mix(...)` 等）：从名字
///     起括号配对吞到匹配的 `)`，整体再试解析。
int _colorTokenStart(String text) {
  for (int i = 0; i < text.length; i++) {
    if (i > 0 && _wsRe.hasMatch(text[i - 1]) == false && text[i] != '(') {
      // 只在「词首」试：前一个字符是空白/开头，或者这里是 '('。
      continue;
    }
    if (_wsRe.hasMatch(text[i])) {
      continue;
    }
    if (text[i] == '(' || text[i] == ',' || text[i] == ')') {
      continue;
    }
    // 函数色：识别到 'name(' 就吞到匹配的 ')'。
    int j = i;
    while (j < text.length && !_wsRe.hasMatch(text[j]) && text[j] != '(') {
      j++;
    }
    if (j < text.length && text[j] == '(') {
      int d = 0;
      int k = j;
      for (; k < text.length; k++) {
        if (text[k] == '(') {
          d++;
        } else if (text[k] == ')') {
          d--;
          if (d == 0) {
            k++;
            break;
          }
        }
      }
      if (tryParseColor(text.substring(i, k)) != null) {
        return i;
      }
      continue;
    }
    // 单 token 颜色：取到下一个空白/逗号为止。
    int end = j;
    final String token = text.substring(i, end);
    if (tryParseColor(token) != null) {
      return i;
    }
  }
  return -1;
}

_ColorMix? _parseColorMixChannels(String body) =>
    _parseMixTuple(_splitMix(body));

_ColorMix? _parseMixTuple(List<_MixSegment> parts) {
  if (parts.isEmpty || !parts.first.text.toLowerCase().startsWith('in ')) {
    return null;
  }
  final List<_MixSegment> colorParts = parts.sublist(1);
  if (colorParts.length != 2) {
    return null;
  }
  final List<CssColor> colors = <CssColor>[];
  final List<double?> percentages = <double?>[];
  for (final _MixSegment segment in colorParts) {
    // 段内颜色函数里的空白不影响语义，但会干扰「颜色后面跟百分比」的切分
    // （`rgb(245, 158, 11) 22%` 去掉函数内空白后就是 `rgb(245,158,11) 22%`）。
    final String text = _squeezeFunctionSpaces(segment.text);
    // 颜色可能是函数色，按括号配对整段取；
    // 锚点之前的杂字（如展开后的 var 名）直接跳过，锚点之后剩下的只有百分比。
    final int start = _colorTokenStart(text);
    if (start < 0) {
      return null;
    }
    final int length = _colorTokenLength(text, start);
    final CssColor? parsedColor =
        tryParseColor(text.substring(start, start + length));
    if (parsedColor == null) {
      // var(--x) 没展开成颜色：这一路只能认「本来就是颜色」的锚点，交给调用方
      return null;
    }
    double? percentage;
    for (final String token
        in splitTopLevel(text.substring(start + length), whitespace: true)) {
      final CssNumber? number = tryParseNumber(token);
      if (number != null && number.isPercent) {
        percentage = number.value.clamp(0.0, 100.0);
      }
    }
    colors.add(parsedColor);
    percentages.add(percentage);
  }
  double first = percentages[0] ?? (percentages[1] == null ? 50 : 100 - percentages[1]!);
  double second = percentages[1] ?? (100 - first);
  if (percentages[0] != null && percentages[1] == null) {
    // 只给一端百分比时，另一端 = 100% - 这一端（CSS Color 5 §color-mix）。
    second = 100 - first;
  }
  if (percentages[0] == null && percentages[1] == null) {
    first = 50;
    second = 50;
  } else if (first + second == 0) {
    first = 50;
    second = 50;
  }
  final double total = first + second;
  if (total <= 0) {
    return null;
  }
  final CssColor a = colors[0];
  final CssColor b = colors[1];
  // CSS Color 5：两端权重之和不足 100% 时，颜色分量按归一化权重混合，
  // 但最终 alpha 还要再乘 min(1, total / 100)（total < 100 才缩小），
  // 否则 color-mix(in srgb, red 20%, blue 20%) 会输出一块不透明的紫（审计 #112）。
  final double weightA = first / total;
  final double weightB = second / total;
  final double mixedAlpha = a.a * weightA + b.a * weightB;
  // 最终 alpha（审计 #112）= 两端 alpha 的归一化加权和 × min(1, total/100)：
  //  * 「色 18% + transparent」：加权和被透明端压到 0.18 → 0.18；
  //  * 「red 20% + blue 20%」：加权和 1、total 40 → 0.40；
  //  * 「rgba(255,0,0,.5) 25% + blue 25%」：加权和 0.75、total 50 → 0.375。
  final double weight =
      (mixedAlpha * math.min(1.0, total / 100.0)).clamp(0.0, 1.0);

  return _ColorMix(
    a: a,
    b: b,
    alphaA: a.a,
    alphaB: b.a,
    weightA: weightA,
    weightB: weightB,
    mixedAlpha: mixedAlpha,
    weight: weight,
  );
}

CssColor? _parseHexColor(String hex) {
  if (hex.length != 3 && hex.length != 4 && hex.length != 6 && hex.length != 8) {
    return null;
  }
  if (!RegExp(r'^[0-9a-f]+$').hasMatch(hex)) {
    return null;
  }
  final int? h0 = int.tryParse(hex.substring(0, 1), radix: 16);
  final int? h1 = int.tryParse(hex.substring(1, 2), radix: 16);
  final int? h2 = int.tryParse(hex.substring(2, 3), radix: 16);
  if (h0 == null || h1 == null || h2 == null) {
    return null;
  }
  if (hex.length == 3 || hex.length == 4) {
    final int? h3 = hex.length == 4 ? int.tryParse(hex.substring(3, 4), radix: 16) : null;
    return CssColor(h0 * 17, h1 * 17, h2 * 17, h3 == null ? 1.0 : h3 * 17 / 255.0);
  }
  final int? b0 = int.tryParse(hex.substring(0, 2), radix: 16);
  final int? b1 = int.tryParse(hex.substring(2, 4), radix: 16);
  final int? b2 = int.tryParse(hex.substring(4, 6), radix: 16);
  final int? b3 = hex.length == 8 ? int.tryParse(hex.substring(6, 8), radix: 16) : null;
  if (b0 == null || b1 == null || b2 == null) {
    return null;
  }
  return CssColor(b0, b1, b2, b3 == null ? 1.0 : b3 / 255.0);
}

List<String> _functionTokens(String body) {
  final List<String> raw = <String>[];
  // 斜杠是 alpha 分隔符：CSS Color 4 允许它紧贴前一通道或逗号（rgb(0 0 0/50%)）。
  // 但切分只能用顶层空白：颜色分量里可能有带逗号的函数（rgb(0, 0, 0)、hsl(...)），
  // 用 [,\s]+ 会把它切碎、导致整色解析失败（审计 #113 回归）。
  // 斜杠两侧补空格（修 #113 的紧贴写法），之后仍按**逗号/空白**切 ——
  // 本函数的调用方传进来的永远是「函数参数内部」，逗号在参数里同样是分隔符；
  // 颜色分量里再嵌套逗号的函数（rgb(0, 0, 0) 只出现在整色 token 里，不经这里）
  // 由 splitTopLevel 的括号深度保护。
  final String normalized = body.replaceAll('/', ' / ');
  for (final String t in _splitArgs(normalized)) {
    if (t.isNotEmpty) {
      raw.add(t);
    }
  }
  final List<String> out = <String>[];
  bool alphaNext = false;
  for (final String t in raw) {
    if (t == '/') {
      alphaNext = true;
      continue;
    }
    if (alphaNext) {
      alphaNext = false;
      out.add('alpha:$t');
      continue;
    }
    out.add(t);
  }
  return out;
}

double? _channelValue(String token) {
  if (token.endsWith('%')) {
    final double? p = double.tryParse(token.substring(0, token.length - 1));
    // 百分比分支原先漏了夹取：rgb(120% 0 0) 会得到 306、负百分比会得到负数，
    // 越界分量再交给 Flutter Color / CSS 输出都是非法值（审计 #113）。
    return p == null ? null : (p / 100.0 * 255).roundToDouble().clamp(0.0, 255.0);
  }
  return double.tryParse(token)?.clamp(0.0, 255.0);
}

double? _alphaValue(String token) {
  if (token.endsWith('%')) {
    final double? p = double.tryParse(token.substring(0, token.length - 1));
    return p == null ? null : (p / 100.0).clamp(0.0, 1.0);
  }
  return double.tryParse(token)?.clamp(0.0, 1.0);
}

/// 把函数参数按「顶层逗号/空白」切成 token，括号内的逗号与空白保留。
List<String> _splitArgs(String input) {
  final List<String> out = <String>[];
  final StringBuffer buf = StringBuffer();
  int depth = 0;
  void flush() {
    final String t = buf.toString().trim();
    if (t.isNotEmpty) {
      out.add(t);
    }
    buf.clear();
  }

  for (int i = 0; i < input.length; i++) {
    final String ch = input[i];
    if (ch == '(' || ch == '[') {
      depth++;
    } else if (ch == ')' || ch == ']') {
      depth = math.max(0, depth - 1);
    } else if (depth == 0 && (ch == ',' || ch == ' ' || ch == '\t' || ch == '\n')) {
      flush();
      continue;
    }
    buf.write(ch);
  }
  flush();
  return out;
}

String _stripAlphaPrefix(String t) => t.startsWith('alpha:') ? t.substring(6) : t;

CssColor? _parseRgb(String body) {
  final List<String> tokens = _functionTokens(body);
  if (tokens.length != 3 && tokens.length != 4) {
    return null;
  }
  final double? r = _channelValue(_stripAlphaPrefix(tokens[0]));
  final double? g = _channelValue(_stripAlphaPrefix(tokens[1]));
  final double? b = _channelValue(_stripAlphaPrefix(tokens[2]));
  if (r == null || g == null || b == null) {
    return null;
  }
  double alpha = 1.0;
  if (tokens.length == 4) {
    final double? parsed = _alphaValue(_stripAlphaPrefix(tokens[3]));
    if (parsed == null) {
      return null;
    }
    alpha = parsed;
  }
  return CssColor(r.round(), g.round(), b.round(), alpha);
}

double? _hueValue(String token) {
  final String t = token.toLowerCase();
  if (t.endsWith('deg')) {
    return double.tryParse(t.substring(0, t.length - 3));
  }
  if (t.endsWith('turn')) {
    final double? v = double.tryParse(t.substring(0, t.length - 4));
    return v == null ? null : v * 360;
  }
  if (t.endsWith('grad')) {
    final double? v = double.tryParse(t.substring(0, t.length - 4));
    return v == null ? null : v * 0.9;
  }
  if (t.endsWith('rad')) {
    final double? v = double.tryParse(t.substring(0, t.length - 3));
    return v == null ? null : v * 180 / math.pi;
  }
  return double.tryParse(t);
}

double? _percentValue(String token) {
  final String t = token.trim();
  if (!t.endsWith('%')) {
    return null;
  }
  final double? v = double.tryParse(t.substring(0, t.length - 1));
  return v == null ? null : v / 100.0;
}

CssColor? _parseHsl(String body) {
  final List<String> tokens = _functionTokens(body);
  if (tokens.length != 3 && tokens.length != 4) {
    return null;
  }
  final double? hue = _hueValue(_stripAlphaPrefix(tokens[0]));
  final double? sat = _percentValue(_stripAlphaPrefix(tokens[1]));
  final double? light = _percentValue(_stripAlphaPrefix(tokens[2]));
  if (hue == null || sat == null || light == null) {
    return null;
  }
  double alpha = 1.0;
  if (tokens.length == 4) {
    final double? parsed = _alphaValue(_stripAlphaPrefix(tokens[3]));
    if (parsed == null) {
      return null;
    }
    alpha = parsed;
  }
  final List<int> rgb = _hslToRgb(hue % 360, sat.clamp(0.0, 1.0), light.clamp(0.0, 1.0));
  return CssColor(rgb[0], rgb[1], rgb[2], alpha);
}

List<int> _hslToRgb(double h, double s, double l) {
  double hue2rgb(double p, double q, double t) {
    double tt = t;
    if (tt < 0) {
      tt += 1;
    }
    if (tt > 1) {
      tt -= 1;
    }
    if (tt < 1 / 6) {
      return p + (q - p) * 6 * tt;
    }
    if (tt < 1 / 2) {
      return q;
    }
    if (tt < 2 / 3) {
      return p + (q - p) * (2 / 3 - tt) * 6;
    }
    return p;
  }

  if (s == 0) {
    final int v = (l * 255).round().clamp(0, 255);
    return <int>[v, v, v];
  }
  final double q = l < 0.5 ? l * (1 + s) : l + s - l * s;
  final double p = 2 * l - q;
  final double hk = h / 360.0;
  return <int>[
    (hue2rgb(p, q, hk + 1 / 3) * 255).round().clamp(0, 255),
    (hue2rgb(p, q, hk) * 255).round().clamp(0, 255),
    (hue2rgb(p, q, hk - 1 / 3) * 255).round().clamp(0, 255),
  ];
}

/// 顶层切分：括号与引号内部的字符不参与切分。
List<String> splitTopLevel(
  String input, {
  bool whitespace = false,
  bool comma = false,
  bool slash = false,
}) {
  final List<String> out = <String>[];
  final StringBuffer buf = StringBuffer();
  int depth = 0;
  String quote = '';
  void flush() {
    final String t = buf.toString().trim();
    if (t.isNotEmpty) {
      out.add(t);
    }
    buf.clear();
  }

  for (int i = 0; i < input.length; i++) {
    final String ch = input[i];
    if (quote.isNotEmpty) {
      buf.write(ch);
      if (ch == quote) {
        quote = '';
      }
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      buf.write(ch);
      continue;
    }
    if (ch == '(' || ch == '[') {
      depth++;
      buf.write(ch);
      continue;
    }
    if (ch == ')' || ch == ']') {
      depth = math.max(0, depth - 1);
      buf.write(ch);
      continue;
    }
    if (depth == 0) {
      if (whitespace && _wsRe.hasMatch(ch)) {
        flush();
        continue;
      }
      if (comma && ch == ',') {
        flush();
        continue;
      }
      if (slash && ch == '/') {
        flush();
        continue;
      }
    }
    buf.write(ch);
  }
  flush();
  return out;
}

/// 逗号分隔的顶层片段（rgb()、transform 参数用）。
List<String> splitCommas(String input) => splitTopLevel(input, comma: true);

/// calc()/min()/max()/clamp() 表达式；不是这些函数时返回 null。
CssCalc? tryParseCalc(String input) {
  final String s = input.trim();
  if (s.isEmpty) {
    return null;
  }
  final _CalcParser parser = _CalcParser(s);
  final CalcNode? node = parser.parseFunctionExpression(_CalcParser.functionNames);
  if (node == null || !parser.atEnd) {
    return null;
  }
  return CssCalc(node, s);
}

class _CalcParser {
  _CalcParser(this.src);

  static const Set<String> functionNames = <String>{
    'calc',
    'min',
    'max',
    'clamp',
    'anchor',
    'anchor-size',
  };

  final String src;
  int pos = 0;

  bool get atEnd {
    _skipWs();
    return pos >= src.length;
  }

  void _skipWs() {
    while (pos < src.length && _wsRe.hasMatch(src[pos])) {
      pos++;
    }
  }

  CalcNode? parseFunctionExpression(Set<String> allowed) {
    _skipWs();
    final int start = pos;
    while (pos < src.length && _identStartRe.hasMatch(src[pos])) {
      pos++;
    }
    if (pos == start) {
      return null;
    }
    final String name = src.substring(start, pos).toLowerCase();
    _skipWs();
    if (pos >= src.length || src[pos] != '(' || !allowed.contains(name)) {
      pos = start;
      return null;
    }
    pos++;
    final int argsStart = pos;
    int depth = 1;
    while (pos < src.length) {
      if (src[pos] == '(') {
        depth++;
      }
      if (src[pos] == ')') {
        depth--;
        if (depth == 0) {
          break;
        }
      }
      pos++;
    }
    if (pos >= src.length) {
      return null;
    }
    final String args = src.substring(argsStart, pos);
    pos++;
    if (name == 'anchor') {
      return _parseAnchorArgs(args);
    }
    if (name == 'anchor-size') {
      return _parseAnchorSizeArgs(args);
    }
    final List<CalcNode> nodes = <CalcNode>[];
    for (final String part in splitCommas(args)) {
      final _CalcParser sub = _CalcParser(part);
      final CalcNode? node = sub.parseExpression();
      if (node == null || !sub.atEnd) {
        return null;
      }
      nodes.add(node);
    }
    if (name == 'calc') {
      return nodes.length == 1 ? _CalcFunction('calc', nodes) : null;
    }
    return _CalcFunction(name, nodes);
  }

  /// `anchor([<name>? <side>][, <fallback>])` 的参数解析。
  CalcNode? _parseAnchorArgs(String args) {
    final List<String> parts = splitCommas(args);
    if (parts.isEmpty) {
      return null;
    }
    final List<String> words = splitTopLevel(parts.first, whitespace: true);
    String? name;
    String side = 'bottom';
    double? percentage;
    for (final String word in words) {
      if (word.startsWith('--')) {
        name = word;
        continue;
      }
      final CssNumber? number = tryParseNumber(word);
      if (number != null && number.isPercent) {
        percentage = number.value;
        continue;
      }
      side = word.toLowerCase();
    }
    CalcNode? fallback;
    if (parts.length > 1) {
      final _CalcParser sub = _CalcParser(parts.sublist(1).join(','));
      fallback = sub.parseExpression();
      if (fallback == null || !sub.atEnd) {
        return null;
      }
    }
    return _CalcAnchor(name: name, side: side, percentage: percentage, fallback: fallback);
  }

  /// `anchor-size([<name>? <dimension>][, <fallback>])` 的参数解析。
  CalcNode? _parseAnchorSizeArgs(String args) {
    final List<String> parts = splitCommas(args);
    if (parts.isEmpty) {
      return null;
    }
    final List<String> words = splitTopLevel(parts.first, whitespace: true);
    String? name;
    String dimension = 'width';
    for (final String word in words) {
      if (word.startsWith('--')) {
        name = word;
        continue;
      }
      dimension = word.toLowerCase();
    }
    CalcNode? fallback;
    if (parts.length > 1) {
      final _CalcParser sub = _CalcParser(parts.sublist(1).join(','));
      fallback = sub.parseExpression();
      if (fallback == null || !sub.atEnd) {
        return null;
      }
    }
    return _CalcAnchorSize(name: name, dimension: dimension, fallback: fallback);
  }

  CalcNode? parseExpression() {
    final CalcNode? first = _parseProduct();
    if (first == null) {
      return null;
    }
    CalcNode left = first;
    while (true) {
      _skipWs();
      if (pos >= src.length) {
        return left;
      }
      final String ch = src[pos];
      if (ch != '+' && ch != '-') {
        return left;
      }
      pos++;
      final CalcNode? right = _parseProduct();
      if (right == null) {
        return null;
      }
      left = _CalcBinary(ch, left, right);
    }
  }

  CalcNode? _parseProduct() {
    final CalcNode? first = _parseFactor();
    if (first == null) {
      return null;
    }
    CalcNode left = first;
    while (true) {
      _skipWs();
      if (pos >= src.length) {
        return left;
      }
      final String ch = src[pos];
      if (ch != '*' && ch != '/') {
        return left;
      }
      pos++;
      final CalcNode? right = _parseFactor();
      if (right == null) {
        return null;
      }
      left = _CalcBinary(ch, left, right);
    }
  }

  CalcNode? _parseFactor() {
    _skipWs();
    if (pos >= src.length) {
      return null;
    }
    final int start = pos;
    // 负数/正数前缀也是合法因子：calc(-1 * 10px) 里的 -1 不能被当成函数名。
    if (_startsNumber(src, pos)) {
      return _parseNumericLiteral();
    }
    if (_identStartRe.hasMatch(src[pos])) {
      if (!functionNames.contains(_peekWord().toLowerCase())) {
        pos = start;
        return null;
      }
      final CalcNode? node = parseFunctionExpression(functionNames);
      if (node == null) {
        pos = start;
      }
      return node;
    }
    if (src[pos] == '(') {
      pos++;
      final CalcNode? inner = parseExpression();
      _skipWs();
      if (inner == null || pos >= src.length || src[pos] != ')') {
        return null;
      }
      pos++;
      return inner;
    }
    pos = start;
    return null;
  }

  /// 当前位置是否是一个数字因子（可带 +/- 前缀）。
  static bool _startsNumber(String s, int i) {
    final String ch = s[i];
    if (ch == '-' || ch == '+') {
      if (i + 1 >= s.length) {
        return false;
      }
      final String next = s[i + 1];
      return RegExp(r'[0-9.]').hasMatch(next);
    }
    return RegExp(r'[0-9.]').hasMatch(ch);
  }

  CalcNode? _parseNumericLiteral() {
    final int start = pos;
    while (pos < src.length && !_wsRe.hasMatch(src[pos]) && src[pos] != ')' && src[pos] != '(') {
      pos++;
    }
    final String raw = src.substring(start, pos).trim();
    if (raw.isEmpty) {
      pos = start;
      return null;
    }
    final CssLength? length = tryParseLength(raw);
    if (length != null) {
      if (length.unit == LengthUnit.percent) {
        return _CalcLiteral(length.value, isPercent: true);
      }
      return _CalcLengthNode(length);
    }
    final double? num = double.tryParse(raw);
    if (num != null) {
      return _CalcLiteral(num);
    }
    pos = start;
    return null;
  }

  String _peekWord() {
    final int start = pos;
    while (pos < src.length && _identStartRe.hasMatch(src[pos])) {
      pos++;
    }
    final String word = src.substring(start, pos);
    pos = start;
    return word;
  }
}

/// position-area 的取值：3x3 位置区域网格上的行 / 列片段。
///
/// 网格以锚点盒为中心格，外边界是浮层的包含块；每轴用 0/1/2 三块表示
/// （0 = 锚点之前，1 = 与锚点重叠的中心格，2 = 锚点之后），跨度用 [start, end] 表示。
class CssPositionArea {
  const CssPositionArea({
    required this.blockStart,
    required this.blockEnd,
    required this.inlineStart,
    required this.inlineEnd,
    this.source = '',
  });

  /// 块轴（垂直）起始格，0..2。
  final int blockStart;

  /// 块轴结束格（含），0..2。
  final int blockEnd;

  /// 行内轴（水平）起始格，0..2。
  final int inlineStart;

  /// 行内轴结束格（含），0..2。
  final int inlineEnd;

  /// 原始文本，便于调试。
  final String source;

  /// 是否只覆盖中心格方阵（浮层会压在锚点上）。
  bool get coversCenter =>
      blockStart <= 1 && blockEnd >= 1 && inlineStart <= 1 && inlineEnd >= 1;

  @override
  String toString() => 'CssPositionArea(block: '
      '$blockStart..$blockEnd, inline: $inlineStart..$inlineEnd)';
}

/// position-try-fallbacks 的一项。
class CssTryFallback {
  const CssTryFallback(this.kind, {this.name, this.area, this.source = ''});

  /// flip-block / flip-inline / flip-start / area / name。
  final String kind;

  /// kind == name 时的 @position-try 名字（本层解析不到块内容，只记录）。
  final String? name;

  /// kind == area 时的位置区域。
  final CssPositionArea? area;

  /// 原始文本。
  final String source;

  @override
  String toString() => 'CssTryFallback($kind${name == null ? '' : ' $name'})';
}

/// 把 position-area 的一个关键字映射成轴与格区间；不认识的词返回 null。
({String axis, int start, int end})? _areaWord(String word) {
  switch (word) {
    case 'left':
    case 'inline-start':
    case 'x-start':
    case 'self-x-start':
    case 'self-inline-start':
      return (axis: 'x', start: 0, end: 0);
    case 'span-left':
    case 'span-inline-start':
    case 'span-x-start':
      return (axis: 'x', start: 0, end: 1);
    case 'span-right':
    case 'span-inline-end':
    case 'span-x-end':
      return (axis: 'x', start: 1, end: 2);
    case 'right':
    case 'inline-end':
    case 'x-end':
    case 'self-x-end':
    case 'self-inline-end':
      return (axis: 'x', start: 2, end: 2);
    case 'top':
    case 'block-start':
    case 'y-start':
    case 'self-y-start':
    case 'self-block-start':
      return (axis: 'y', start: 0, end: 0);
    case 'span-top':
    case 'span-block-start':
    case 'span-y-start':
      return (axis: 'y', start: 0, end: 1);
    case 'span-bottom':
    case 'span-block-end':
    case 'span-y-end':
      return (axis: 'y', start: 1, end: 2);
    case 'bottom':
    case 'block-end':
    case 'y-end':
    case 'self-y-end':
    case 'self-block-end':
      return (axis: 'y', start: 2, end: 2);
    case 'center':
      return (axis: '', start: 1, end: 1);
    case 'span-all':
      return (axis: '', start: 0, end: 2);
    case 'start':
    case 'self-start':
      return (axis: '', start: 0, end: 0);
    case 'span-start':
      return (axis: '', start: 0, end: 1);
    case 'span-end':
      return (axis: '', start: 1, end: 2);
    case 'end':
    case 'self-end':
      return (axis: '', start: 2, end: 2);
  }
  return null;
}

/// 解析 position-area / inset-area；none 或非法值返回 null。
CssPositionArea? tryParsePositionArea(String input) {
  final String text = input.trim();
  if (text.isEmpty) {
    return null;
  }
  final String lowered = text.toLowerCase();
  if (lowered == 'none' || lowered == 'auto') {
    return null;
  }
  ({String axis, int start, int end})? block;
  ({String axis, int start, int end})? inline;
  for (final String word in splitTopLevel(lowered, whitespace: true)) {
    final ({String axis, int start, int end})? parsed = _areaWord(word);
    if (parsed == null) {
      return null;
    }
    if (parsed.axis == 'y') {
      if (block != null) {
        return null;
      }
      block = parsed;
    } else if (parsed.axis == 'x') {
      if (inline != null) {
        return null;
      }
      inline = parsed;
    } else if (block == null) {
      // 无轴的词（center / span-all / start / end）先填块轴，再填行内轴。
      block = parsed;
    } else if (inline == null) {
      inline = parsed;
    } else {
      return null;
    }
  }
  final ({String axis, int start, int end}) resolvedBlock =
      block ?? (axis: '', start: 1, end: 1);
  final ({String axis, int start, int end}) resolvedInline =
      inline ?? (axis: '', start: 1, end: 1);
  return CssPositionArea(
    blockStart: resolvedBlock.start,
    blockEnd: resolvedBlock.end,
    inlineStart: resolvedInline.start,
    inlineEnd: resolvedInline.end,
    source: text,
  );
}

/// 解析 position-try-fallbacks / position-try-options。
///
/// 自定义 @position-try 名字在这里只记录名字；块内声明由 parser 存进
/// CssStyleSheet.positionTryRules，由 css/anchor.dart 求值时按名字取用。
List<CssTryFallback>? tryParseTryFallbacks(String input) {
  final String text = input.trim();
  if (text.isEmpty) {
    return null;
  }
  final String lowered = text.toLowerCase();
  if (lowered == 'none' || lowered == 'normal') {
    return null;
  }
  final List<CssTryFallback> out = <CssTryFallback>[];
  for (final String rawOption in splitCommas(text)) {
    final String option = rawOption.trim();
    if (option.isEmpty) {
      continue;
    }
    if (option.startsWith('--')) {
      out.add(CssTryFallback('name', name: option, source: option));
      continue;
    }
    final String word = option.toLowerCase();
    if (word == 'flip-block' || word == 'flip-inline' || word == 'flip-start') {
      out.add(CssTryFallback(word, source: option));
      continue;
    }
    final CssPositionArea? area = tryParsePositionArea(word);
    if (area != null) {
      out.add(CssTryFallback('area', area: area, source: option));
    }
  }
  return out.isEmpty ? null : out;
}

/// 解析 anchor-name；none 返回 null。
List<String>? tryParseAnchorNames(String input) {
  final String text = input.trim();
  if (text.isEmpty || text.toLowerCase() == 'none') {
    return null;
  }
  final List<String> out = <String>[];
  for (final String raw in splitCommas(text)) {
    final String name = raw.trim();
    if (name.startsWith('--')) {
      out.add(name);
    }
  }
  return out.isEmpty ? null : out;
}

/// 解析 position-anchor；none / auto 统一按 null（auto 由布局层用隐式锚点兜底）。
String? tryParsePositionAnchor(String input) {
  final String text = input.trim();
  if (text.isEmpty) {
    return null;
  }
  final String lowered = text.toLowerCase();
  if (lowered == 'none') {
    return null;
  }
  if (lowered == 'auto') {
    return 'auto';
  }
  return text.startsWith('--') ? text : null;
}

/// 解析任意单值：颜色优先（命名色本身也是合法关键字），再长度、calc 族、函数、数值、关键字。
CssValue? parseValue(String input) {
  final String s = input.trim();
  if (s.isEmpty) {
    return null;
  }
  if (!s.contains('(')) {
    final CssColor? bare = tryParseColor(s);
    if (bare != null) {
      return bare;
    }
  }
  final CssLength? length = tryParseLength(s);
  if (length != null) {
    return length;
  }
  final CssCalc? calc = tryParseCalc(s);
  if (calc != null) {
    return calc;
  }
  final RegExpMatch? fn = RegExp(r'^([a-zA-Z-]+)\((.*)\)$', dotAll: true).firstMatch(s);
  if (fn != null) {
    final String name = fn.group(1)!.toLowerCase();
    final String rawArgs = fn.group(2)!;
    final CssColor? color = tryParseColor(s);
    if (color != null) {
      return color;
    }
    final List<CssValue> args = <CssValue>[];
    for (final String part in splitCommasOrSpace(rawArgs)) {
      final CssValue? parsed = parseValue(part);
      if (parsed != null) {
        args.add(parsed);
      }
    }
    return CssFunction(name, rawArgs, args);
  }
  final CssNumber? number = tryParseNumber(s);
  if (number != null) {
    return number;
  }
  return tryParseKeyword(s);
}

/// 函数参数切分：有逗号按逗号，否则按空白（rgb(0 0 0 / 50%) 这类）。
List<String> splitCommasOrSpace(String input) {
  final List<String> byComma = splitCommas(input);
  return byComma.length > 1 ? byComma : splitTopLevel(input, whitespace: true);
}

/// 空白分隔的组件值列表。
List<CssValue> parseValueList(String input) {
  final List<CssValue> out = <CssValue>[];
  for (final String part in splitTopLevel(input, whitespace: true)) {
    final CssValue? value = parseValue(part);
    if (value != null) {
      out.add(value);
    }
  }
  return out;
}
