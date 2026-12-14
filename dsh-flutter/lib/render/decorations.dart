/// 计算样式 → Flutter 装饰（背景、渐变、边框、圆角、阴影）。
///
/// 与 CSS 的对应关系与已知差异：
/// - background-color → BoxDecoration.color。
/// - linear-gradient → LinearGradient。**角度约定不同**：CSS 的 0deg 指向正上
///   （即从下往上），角度顺时针增长（90deg 指向正右，从左往右）；Flutter 用
///   begin/end 两个 Alignment，没有角度。这里按 CSS Images 3 的渐变线定义换算：
///   方向向量 (sin θ, −cos θ)（屏幕坐标 y 向下），渐变线穿过盒子中心，
///   长度取 |w·sinθ| + |h·cosθ|（这样四个角上的 0%/100% 色标正好落在盒子角上）。
/// - border-width 四边不同 → BoxDecoration.border 只能整体等宽：等宽时走
///   Border.all（圆角正确）；不等宽时改用 [SideBorderPainter] 自绘四条边，
///   并仍按 BorderRadius 裁剪。
/// - box-shadow → BoxShadow。偏移/模糊/颜色直接对应；**spread（扩展半径）**
///   用 BoxShadow.spreadRadius 表达，是支持的；**inset（内阴影）Flutter 没有对应物，
///   直接丢弃**（[boxShadowFromCss] 对 inset 返回 null），这是本层明确的缺项。
/// - backdrop-filter → Flutter 的 BackdropFilter：blur() 直接映射成
///   ImageFilter.blur（[buildBackdropFilterLayer]）；saturate()/brightness() 等颜色
///   调整解析进 [CssBackdropFilter]，但 Flutter 的 BackdropFilter 只接受一个
///   ImageFilter，无法在背景层叠加 ColorFilter，因此**只应用模糊**。
/// - 不支持：多重背景（多层渐变/图片）、background-clip: text、border-style 的
///   dashed/dotted/double（一律画实线）、outline。
library;

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import 'widget_builder.dart';

/// 把计算样式转成 [BoxDecoration]。
///
/// [size] 只影响角度渐变的方向推导：Flutter 的 LinearGradient 是相对盒子的
/// 归一化对齐，同一个角度在正方形与非正方形上要得到同样的视觉方向，
/// 必须知道盒子的宽高比（见 [cssGradientAxis]）。
BoxDecoration fromStyle(RenderStyle style, {Size? size}) {
  final boxSize = size ?? const Size(100, 100);
  return BoxDecoration(
    color: style.backgroundColor,
    gradient: gradientFromStyle(style, boxSize),
    border: borderFromStyle(style),
    borderRadius: style.borderRadius,
    boxShadow: style.boxShadows,
  );
}

/// 四条边是否完全等宽（等宽才能用 Border.all 表达）。
bool hasUniformBorder(RenderStyle style) {
  final w = style.borderLeft;
  return style.borderTop == w &&
      style.borderRight == w &&
      style.borderBottom == w;
}

/// 是否存在非零且**不等宽**的边框（需要 [SideBorderPainter] 补画）。
bool hasAsymmetricBorder(RenderStyle style) {
  final any = style.borderLeft > 0 ||
      style.borderTop > 0 ||
      style.borderRight > 0 ||
      style.borderBottom > 0;
  return any && !hasUniformBorder(style);
}

/// 等宽边框 → Border.all；不等宽返回 null（交给 [buildSideBorderOverlay]）。
///
/// CSS 未指定 border-color 时取 currentColor，本层拿不到文本颜色，
/// 退化为不透明黑。
Border? borderFromStyle(RenderStyle style) {
  if (!hasUniformBorder(style) || style.borderLeft <= 0) return null;
  return Border.all(
    color: style.borderColor ?? const Color(0xFF000000),
    width: style.borderLeft,
  );
}

/// 渐变：给了 RenderStyle.gradientAngle 时按角度 + 盒子尺寸重算 begin/end；
/// 否则原样透传（便于直接塞 Flutter 侧的渐变对象）。
Gradient? gradientFromStyle(RenderStyle style, Size size) {
  final gradient = style.gradient;
  if (gradient == null) return null;
  final angle = style.gradientAngle;
  if (angle == null) return gradient;
  final colors = gradient.colors;
  if (colors.length < 2) return gradient;
  return cssLinearGradient(
    angleDeg: angle,
    colors: colors,
    stops: style.gradientStops ?? gradient.stops,
    size: size,
  );
}

/// CSS `linear-gradient(<angle>, ...)` → [LinearGradient]。
///
/// 角度按 CSS 约定：0deg 从下往上、90deg 从左往右、180deg 从上往下。
LinearGradient cssLinearGradient({
  required double angleDeg,
  required List<Color> colors,
  List<double>? stops,
  Size size = const Size(100, 100),
}) {
  final axis = cssGradientAxis(angleDeg, size);
  return LinearGradient(
    colors: colors,
    stops: stops,
    begin: axis.begin,
    end: axis.end,
  );
}

/// 把 CSS 角度换算成归一化对齐的两端。
///
/// 推导：CSS 的渐变线过盒子中心，方向 (sin θ, −cos θ)（θ=0 向上，y 轴向下），
/// 线长 L = |w·sinθ| + |h·cosθ|；两端点是中心 ± 方向 × L/2，
/// 再映射到 [-1, 1] 的 Alignment 坐标系。
({Alignment begin, Alignment end}) cssGradientAxis(
  double angleDeg,
  Size size,
) {
  final theta = radiansFromDegrees(angleDeg);
  final dx = math.sin(theta);
  final dy = -math.cos(theta);
  final w = size.width <= 0 ? 1.0 : size.width;
  final h = size.height <= 0 ? 1.0 : size.height;
  final length = (w * dx).abs() + (h * dy).abs();
  final halfX = dx * length / 2;
  final halfY = dy * length / 2;
  Alignment toAlignment(double px, double py) =>
      Alignment(2 * px / w - 1, 2 * py / h - 1);
  return (
    begin: toAlignment(w / 2 - halfX, h / 2 - halfY),
    end: toAlignment(w / 2 + halfX, h / 2 + halfY),
  );
}

/// CSS 的 box-shadow: offset-x offset-y blur [spread] color [inset] 的最小表达。
typedef CssBoxShadow = ({
  Offset offset,
  double blurRadius,
  double spreadRadius,
  Color color,
  bool inset,
});

/// 单条 CSS 阴影 → [BoxShadow]；inset 无对应物，返回 null。
///
/// 注意：CSS 的 blur 与 Flutter 的 blurRadius 语义接近，直接对应；
/// spread 为负时两端都会收缩盒子，但圆角 + 负 spread 的细节略有差异。
BoxShadow? boxShadowFromCss({
  Offset offset = Offset.zero,
  double blurRadius = 0,
  double spreadRadius = 0,
  Color color = const Color(0xFF000000),
  bool inset = false,
}) {
  if (inset) return null;
  return BoxShadow(
    color: color,
    offset: offset,
    blurRadius: blurRadius,
    spreadRadius: spreadRadius,
  );
}

/// 一组 CSS 阴影 → Flutter 阴影列表，inset 条目被丢弃。
List<BoxShadow> boxShadowsFromCss(Iterable<CssBoxShadow> shadows) {
  final out = <BoxShadow>[];
  for (final s in shadows) {
    final shadow = boxShadowFromCss(
      offset: s.offset,
      blurRadius: s.blurRadius,
      spreadRadius: s.spreadRadius,
      color: s.color,
      inset: s.inset,
    );
    if (shadow != null) out.add(shadow);
  }
  return out;
}

/// 解析后的 CSS backdrop-filter。
///
/// Flutter 的 BackdropFilter 只接受**一个** ImageFilter，而 CSS 允许一串函数；
/// [blurRadius] 是唯一的模糊半径，其余颜色调整只记录在 [saturate] / [brightness]
/// 里供上层按需近似（默认忽略）。
class CssBackdropFilter {
  /// 创建一份解析结果。
  const CssBackdropFilter({
    this.blurRadius = 0,
    this.saturate,
    this.brightness,
    this.contrast,
    this.grayscale,
    this.opacity,
    this.source = '',
  });

  /// 模糊半径（px）；0 表示不模糊。
  final double blurRadius;

  /// saturate() 的倍数；null 表示未设置。
  final double? saturate;

  /// brightness() 的倍数。
  final double? brightness;

  /// contrast() 的倍数。
  final double? contrast;

  /// grayscale() 的比例（0..1）。
  final double? grayscale;

  /// opacity() 的比例（0..1）。
  final double? opacity;

  /// 原始 CSS 文本。
  final String source;

  /// 是否真的需要一层 BackdropFilter。
  bool get needsLayer => blurRadius > 0;
}

final RegExp _backdropFnRe = RegExp(r'([a-zA-Z-]+)\(([^)]*)\)');
final RegExp _pxArgRe = RegExp(r'^([+-]?[0-9.]+)px$');
final RegExp _numArgRe = RegExp(r'^([+-]?[0-9.]+)(%?)$');

/// 解析 `backdrop-filter: blur(40px) saturate(150%)` 这类值；`none` 返回 null。
CssBackdropFilter? parseBackdropFilter(String? raw) {
  if (raw == null) return null;
  final String text = raw.trim();
  if (text.isEmpty || text.toLowerCase() == 'none') return null;
  double blurRadius = 0;
  double? saturate;
  double? brightness;
  double? contrast;
  double? grayscale;
  double? opacity;
  for (final RegExpMatch m in _backdropFnRe.allMatches(text)) {
    final String name = m.group(1)!.toLowerCase();
    final String arg = m.group(2)!.trim();
    final RegExpMatch? px = _pxArgRe.firstMatch(arg);
    final RegExpMatch? num = _numArgRe.firstMatch(arg);
    if (name == 'blur') {
      if (px != null) {
        blurRadius = double.parse(px.group(1)!);
      } else if (num != null) {
        blurRadius = double.parse(num.group(1)!);
      }
      continue;
    }
    final double? factor = num == null
        ? null
        : double.parse(num.group(1)!) * (num.group(2) == '%' ? 0.01 : 1);
    switch (name) {
      case 'saturate':
        saturate = factor;
      case 'brightness':
        brightness = factor;
      case 'contrast':
        contrast = factor;
      case 'grayscale':
        grayscale = factor;
      case 'opacity':
        opacity = factor;
      default:
        break;
    }
  }
  return CssBackdropFilter(
    blurRadius: blurRadius,
    saturate: saturate,
    brightness: brightness,
    contrast: contrast,
    grayscale: grayscale,
    opacity: opacity,
    source: text,
  );
}

/// 把 CSS backdrop-filter 映射成 Flutter 的 BackdropFilter 层；不需要模糊时返回 null。
///
/// CSS 里 backdrop-filter 只影响元素**背后**的像素，所以这一层必须垫在
/// 背景色/内容之下（调用方负责顺序）。
Widget? buildBackdropFilterLayer(String? css) {
  final CssBackdropFilter? parsed = parseBackdropFilter(css);
  if (parsed == null || !parsed.needsLayer) return null;
  return BackdropFilter(
    filter: ImageFilter.blur(
      sigmaX: parsed.blurRadius,
      sigmaY: parsed.blurRadius,
    ),
    child: const SizedBox.expand(),
  );
}

/// 不等宽边框的自绘层；等宽或无边时返回 null。
///
/// 放在节点的 Stack 最底层（背景之上、内容之下），并按
/// RenderStyle.borderRadius 裁剪，因此圆角 + 单边描边的组合也是对的。
Widget? buildSideBorderOverlay(RenderStyle style, {required Size size}) {
  if (!hasAsymmetricBorder(style)) return null;
  return CustomPaint(
    painter: SideBorderPainter(
      left: style.borderLeft,
      top: style.borderTop,
      right: style.borderRight,
      bottom: style.borderBottom,
      color: style.borderColor ?? const Color(0xFF000000),
      borderRadius: style.borderRadius,
    ),
  );
}

/// 各边独立边框的画笔：先按圆角裁出形状，再在四边各填一条矩形带。
///
/// 已知差异：CSS 在四角用斜接（miter）拼接不同颜色的边框；这里用
/// 「左/右整高、上/下夹在中间」的覆盖顺序近似，两条边相交处由先画的边占满，
/// 颜色过渡不呈 45° 斜面。对典型的 1~2px 细边框肉眼不可分辨。
class SideBorderPainter extends CustomPainter {
  /// 创建一个各边独立边框的画笔。
  const SideBorderPainter({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.color,
    this.borderRadius,
  });

  /// 左边框宽度。
  final double left;

  /// 上边框宽度。
  final double top;

  /// 右边框宽度。
  final double right;

  /// 下边框宽度。
  final double bottom;

  /// 四边共用颜色。
  final Color color;

  /// 按圆角裁剪。
  final BorderRadius? borderRadius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final paint = Paint()
      ..style = PaintingStyle.fill
      ..color = color;

    canvas.save();
    // resolve 用 ltr：边框本身不随 RTL 镜像。
    final radius = borderRadius;
    if (radius != null && radius != BorderRadius.zero) {
      canvas.clipRRect(
        radius.resolve(TextDirection.ltr).toRRect(Offset.zero & size),
      );
    }

    if (left > 0) {
      canvas.drawRect(Rect.fromLTWH(0, 0, left, size.height), paint);
    }
    if (right > 0) {
      canvas.drawRect(
        Rect.fromLTWH(size.width - right, 0, right, size.height),
        paint,
      );
    }
    if (top > 0) {
      canvas.drawRect(
        Rect.fromLTWH(left, 0, math.max(0, size.width - left - right), top),
        paint,
      );
    }
    if (bottom > 0) {
      canvas.drawRect(
        Rect.fromLTWH(
          left,
          size.height - bottom,
          math.max(0, size.width - left - right),
          bottom,
        ),
        paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(SideBorderPainter oldDelegate) {
    return oldDelegate.left != left ||
        oldDelegate.top != top ||
        oldDelegate.right != right ||
        oldDelegate.bottom != bottom ||
        oldDelegate.color != color ||
        oldDelegate.borderRadius != borderRadius;
  }
}
