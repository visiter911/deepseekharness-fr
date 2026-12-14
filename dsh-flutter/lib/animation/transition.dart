/// 两个计算样式之间的插值（CSS transition 的补间核心）。
///
/// 纯 Dart、不依赖 Flutter：输入输出都是 lib/css 的类型，便于单测。
///
/// 支持插值的属性（与 CSS 的可插值类型一一对应）：
///  - 颜色：color / background-color / border-*-color / outline-color /
///    fill / stroke / box-shadow 里的颜色分量；
///  - 长度与百分比：width / height / padding-* / margin-* / top / right /
///    bottom / left / border-*-width / border-radius / font-size /
///    letter-spacing / word-spacing（同单位线性插值，不同单位退化为离散切换）；
///  - 数值：opacity / z-index / flex-grow / flex-shrink / line-height（倍数）；
///  - transform：translate / scale / rotate 的函数列表逐项插值；
///  - box-shadow：两端层数一致时逐层插值（偏移、模糊、扩散、颜色）。
///
/// 不支持 / 退化为离散切换（t < 0.5 取 from，否则取 to）：
///  - 渐变、background-image、clip-path、filter、grid 轨道、
///    以及任何解析不出来的值。离散切换是 CSS 里不可插值属性动画时的官方行为。
library;

import '../css/style.dart';
import '../css/value.dart';

/// 可插值的颜色属性。
const Set<String> colorProperties = <String>{
  'color',
  'background-color',
  'border-top-color',
  'border-right-color',
  'border-bottom-color',
  'border-left-color',
  'outline-color',
  'caret-color',
  'fill',
  'stroke',
  'text-decoration-color',
};

/// 按长度插值的属性。
const Set<String> lengthProperties = <String>{
  'width',
  'height',
  'min-width',
  'min-height',
  'max-width',
  'max-height',
  'padding-top',
  'padding-right',
  'padding-bottom',
  'padding-left',
  'margin-top',
  'margin-right',
  'margin-bottom',
  'margin-left',
  'top',
  'right',
  'bottom',
  'left',
  'border-top-width',
  'border-right-width',
  'border-bottom-width',
  'border-left-width',
  'border-top-left-radius',
  'border-top-right-radius',
  'border-bottom-right-radius',
  'border-bottom-left-radius',
  'font-size',
  'letter-spacing',
  'word-spacing',
  'gap',
  'row-gap',
  'column-gap',
  'outline-width',
  'outline-offset',
  'flex-basis',
};

/// 按纯数值插值的属性。
const Set<String> numberProperties = <String>{
  'opacity',
  'z-index',
  'flex-grow',
  'flex-shrink',
  'line-height',
  'stroke-width',
  'aspect-ratio',
};

/// 该属性是否被本层认为可插值。
bool isInterpolableProperty(String property) =>
    colorProperties.contains(property) ||
    lengthProperties.contains(property) ||
    numberProperties.contains(property) ||
    property == 'transform' ||
    property == 'box-shadow';

/// 在 [from] 与 [to] 之间按 [t] 插值一个属性，返回 CSS 文本。
///
/// 解析失败或类型不可插值时退化为离散切换（CSS 的默认行为）。
String? lerpCssValue(String property, String? from, String? to, double t) {
  final double progress = t.clamp(0.0, 1.0);
  if (from == null) {
    return progress >= 1 ? to : null;
  }
  if (to == null) {
    return progress >= 1 ? null : from;
  }
  if (from.trim() == to.trim()) {
    return to;
  }
  if (colorProperties.contains(property)) {
    final CssColor? a = tryParseColor(from);
    final CssColor? b = tryParseColor(to);
    if (a != null && b != null) {
      return a.mix(b, progress).toCss();
    }
  }
  if (lengthProperties.contains(property)) {
    final CssDimension? a = CssDimension.parse(from);
    final CssDimension? b = CssDimension.parse(to);
    if (a != null && b != null) {
      final double? value = _lerpDimensionValue(a, b, progress);
      if (value != null) {
        return _dimensionText(a, b, value);
      }
    }
  }
  if (numberProperties.contains(property)) {
    final double? a = double.tryParse(from.trim());
    final double? b = double.tryParse(to.trim());
    if (a != null && b != null) {
      return numberText(a + (b - a) * progress);
    }
    // line-height 也可能是带单位的长度。
    final CssDimension? da = CssDimension.parse(from);
    final CssDimension? db = CssDimension.parse(to);
    if (da != null && db != null) {
      final double? value = _lerpDimensionValue(da, db, progress);
      if (value != null) {
        return _dimensionText(da, db, value);
      }
    }
  }
  if (property == 'transform') {
    final String? lerped = lerpTransform(from, to, progress, const ValueContext());
    if (lerped != null) {
      return lerped;
    }
  }
  if (property == 'box-shadow') {
    final String? lerped = lerpShadows(from, to, progress);
    if (lerped != null) {
      return lerped;
    }
  }
  return progress < 0.5 ? from : to;
}

/// 两个长度是否为同一单位（同单位才能线性插值）。
String? _unitKey(CssDimension dimension) {
  if (dimension.length != null) {
    return unitSuffix(dimension.length!.unit);
  }
  if (dimension.percent != null) {
    return '%';
  }
  if (dimension.number != null) {
    return '';
  }
  return null;
}

double? _lerpDimensionValue(CssDimension a, CssDimension b, double t) {
  final String? unitA = _unitKey(a);
  final String? unitB = _unitKey(b);
  if (unitA == null || unitA != unitB) {
    return null;
  }
  final double? valueA = _dimensionScalar(a);
  final double? valueB = _dimensionScalar(b);
  if (valueA == null || valueB == null) {
    return null;
  }
  return valueA + (valueB - valueA) * t;
}

double? _dimensionScalar(CssDimension d) =>
    d.length?.value ?? d.percent ?? d.number;

String _dimensionText(CssDimension a, CssDimension b, double value) {
  final String unit = _unitKey(a) ?? _unitKey(b) ?? '';
  if (unit.isEmpty) {
    return numberText(value);
  }
  if (unit == '%') {
    return '${numberText(value)}%';
  }
  return '${numberText(value)}$unit';
}

/// 插值两个 transform 函数列表；函数序列不一致时返回 null（退化为离散）。
String? lerpTransform(String from, String to, double t, ValueContext ctx) {
  final List<CssTransformOp>? a = parseTransform(from, ctx);
  final List<CssTransformOp>? b = parseTransform(to, ctx);
  if (a == null && b == null) {
    return 'none';
  }
  if (a == null || b == null || a.length != b.length) {
    return null;
  }
  final List<String> out = <String>[];
  for (int i = 0; i < a.length; i++) {
    if (a[i].name != b[i].name || a[i].values.length != b[i].values.length) {
      return null;
    }
    final List<double> values = <double>[
      for (int j = 0; j < a[i].values.length; j++)
        a[i].values[j] + (b[i].values[j] - a[i].values[j]) * t,
    ];
    out.add(_transformText(a[i].name, values));
  }
  return out.isEmpty ? 'none' : out.join(' ');
}

/// 规范函数名（parser 里统一小写，输出时还原 CSS 的驼峰写法）。
const Map<String, String> _canonicalTransformNames = <String, String>{
  'translate': 'translate',
  'translatex': 'translateX',
  'translatey': 'translateY',
  'scale': 'scale',
  'scalex': 'scaleX',
  'scaley': 'scaleY',
  'rotate': 'rotate',
};

String _transformText(String name, List<double> values) {
  final String canonical = _canonicalTransformNames[name] ?? name;
  switch (name) {
    case 'rotate':
      return 'rotate(${numberText(values.first)}deg)';
    case 'translate':
    case 'translatex':
    case 'translatey':
      return '$canonical(${values.map((double v) => '${numberText(v)}px').join(', ')})';
    default:
      return '$canonical(${values.map(numberText).join(', ')})';
  }
}

/// 插值 box-shadow 列表（层数不一致时返回 null）。
String? lerpShadows(String from, String to, double t) {
  final List<CssShadow>? a = parseShadows(from);
  final List<CssShadow>? b = parseShadows(to);
  if (a == null && b == null) {
    return 'none';
  }
  if (a == null || b == null || a.length != b.length) {
    return null;
  }
  final List<String> out = <String>[];
  for (int i = 0; i < a.length; i++) {
    final CssShadow x = a[i];
    final CssShadow y = b[i];
    if (x.inset != y.inset) {
      return null;
    }
    final double ox = _lerp(_shadowPx(x.offsetX), _shadowPx(y.offsetX), t);
    final double oy = _lerp(_shadowPx(x.offsetY), _shadowPx(y.offsetY), t);
    final double blur = _lerp(_shadowPx(x.blur), _shadowPx(y.blur), t);
    final double spread = _lerp(_shadowPx(x.spread), _shadowPx(y.spread), t);
    final CssColor color = x.color.mix(y.color, t);
    out.add(
      '${x.inset ? 'inset ' : ''}${numberText(ox)}px ${numberText(oy)}px '
      '${numberText(blur)}px ${numberText(spread)}px ${color.toCss()}',
    );
  }
  return out.isEmpty ? 'none' : out.join(', ');
}

double _shadowPx(CssDimension? d) =>
    d?.pxOrNull(const ValueContext(), percentBase: 0) ?? 0;

double _lerp(double from, double to, double t) => from + (to - from) * t;

/// 数值转 CSS 文本（整数去掉小数，其余最多 4 位小数且不留尾零）。
String numberText(double value) {
  if (value == value.roundToDouble()) {
    return value.toInt().toString();
  }
  return value
      .toStringAsFixed(4)
      .replaceFirst(RegExp(r'0+$'), '')
      .replaceFirst(RegExp(r'\.$'), '');
}

/// 把一组属性补丁应用到计算样式上，返回新样式。
///
/// 做法是「合并长属性表 → 重新计算」：CSS 的动画本质上也是逐帧重算计算值，
/// 这样所有属性（包括本层还没建模的）都能保持原值，不用给每个字段写一遍。
ComputedStyle applyDeclarationPatch(
  ComputedStyle base,
  Map<String, String> patch, {
  ValueContext? context,
}) {
  if (patch.isEmpty) {
    return base;
  }
  final Map<String, String> merged = <String, String>{...base.declarations};
  patch.forEach((String key, String value) {
    if (value.isEmpty) {
      merged.remove(key);
    } else {
      merged[key] = value;
    }
  });
  final ComputedStyle next = ComputedStyle.fromDeclarations(
    merged,
    context: context ?? base.context,
  );
  return next.copyWith(
    transitions: base.transitions,
    animations: base.animations,
    customProperties: base.customProperties,
  );
}

/// 在 [from] 与 [to] 之间插值出中间样式。
///
/// [progressByProperty] 给每个长属性单独的进度（缺省用统一的 [t]）；
/// [properties] 为 null 时取两边 declarations 并集里可插值的那些。
ComputedStyle lerpComputedStyle(
  ComputedStyle from,
  ComputedStyle to,
  double t, {
  Map<String, double>? progressByProperty,
  Set<String>? properties,
}) {
  final Set<String> names = properties ??
      <String>{
        ...from.declarations.keys,
        ...to.declarations.keys,
      }.where(isInterpolableProperty).toSet();
  final Map<String, String> patch = <String, String>{};
  for (final String property in names) {
    final double progress = progressByProperty?[property] ?? t;
    final String? value = lerpCssValue(
      property,
      from.declarations[property],
      to.declarations[property],
      progress,
    );
    if (value != null) {
      patch[property] = value;
    }
  }
  return applyDeclarationPatch(to, patch);
}

/// 逐属性插值进度：按 transition 的 duration / delay / easing 计算。
///
/// [elapsed] 是自过渡开始的时间；[transitions] 为空时返回空表（调用方按 1 处理）。
Map<String, double> transitionProgresses({
  required Iterable<CssTransition> transitions,
  required Duration elapsed,
  required double Function(double) Function(String timingFunction) easingFor,
}) {
  final Map<String, double> out = <String, double>{};
  for (final CssTransition transition in transitions) {
    final int activeMs = elapsed.inMilliseconds - transition.delay.inMilliseconds;
    final int durationMs = transition.duration.inMilliseconds;
    double progress;
    if (activeMs <= 0) {
      progress = 0;
    } else if (durationMs <= 0 || activeMs >= durationMs) {
      progress = 1;
    } else {
      progress = activeMs / durationMs;
    }
    final double Function(double) easing = easingFor(transition.timingFunction);
    out[transition.property] = easing(progress);
  }
  return out;
}

/// 两数线性插值（便于渲染层复用）。
double lerpDouble(num from, num to, double t) => from + (to - from) * t;

/// 两个整数之间插值（四舍五入）。
int lerpInt(int from, int to, double t) => (from + (to - from) * t).round();
