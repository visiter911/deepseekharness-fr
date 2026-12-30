/// 计算后的样式结构体：逐字段对应 CSS 属性，null 表示未设置。
///
/// 支持：
///  - 尺寸 / 盒模型长度统一用 [CssDimension] 表示（px、%、em、rem、vw、calc() 等，
///    带 ValueContext 基准换算），需要百分比基数时由调用方传入。
///  - 颜色用 [CssColor]（不依赖 Flutter），背景渐变只解析 linear-gradient 的 stop 列表
///    与角度 / to 方向；repeating-linear-gradient 按普通渐变存储。
///  - box-shadow 解析逗号分隔的多重阴影（offset-x offset-y blur spread color inset）。
///  - transform 只解析 translate / translateX / translateY / scale / scaleX / scaleY /
///    rotate 单函数，其余函数（matrix、skew、perspective、3D）保留为 unsupported 记录。
///  - 文本：font-size / font-weight / font-family / line-height / letter-spacing /
///    word-spacing / text-align / white-space / text-overflow / color / text-decoration。
///  - backdrop-filter：解析 blur() / saturate() / brightness() 等，blur 换算成 px 半径
///    （[backdropBlurRadius]），其余函数保留原文；渲染层用 decorations.dart 的
///    buildBackdropFilterLayer() 映射到 Flutter 的 BackdropFilter。
///  - container-type / container-name：只记录（inline-size / size / scroll-state），
///    供上层决定是否建立查询容器；本层不重建容器树。
///  - line-clamp / -webkit-line-clamp：换算成 [lineClamp]。
///  - currentColor：解析 border-*-color / outline-color 时取元素自己的 color。
///  - 锚点定位：anchor-name / position-anchor / position-area / position-try-fallbacks
///    解析成结构化字段（[CssPositionArea] / [CssTryFallback]），再加上样式表里的
///    @position-try 命名候选（[positionTryRules]），由 css/anchor.dart 求值；
///    top/left 等 inset 里的 anchor() / anchor-size() 保留为 [CssCalc]（hasAnchor 可判断）。
///  - 尺寸关键字：width / height 的 auto / fit-content / max-content / min-content 与
///    margin 的 auto 保留在 declarations 里，并提供 [widthIsIntrinsic] /
///    [marginLeftIsAuto] 之类的判断辅助。
///
/// 不支持：
///  - lab()/oklch() 等新色彩空间（color-mix 按 srgb 近似，见 value.dart）。
///  - grid 布局属性（display:grid 会被记录成字符串，但不产出轨道定义）。
///  - 百分比长度在缺少基数时不能换算成 px（此时 pxOrNull 返回 null）。
///  - 时间、角度（除渐变角度与 transform rotate）等其余维度类型。
library;

import 'parser.dart' show CssPositionTryRule;
import 'value.dart';

/// 计算样式里的长度：简单长度、calc() 表达式或无单位数值（0）。
class CssDimension {
  const CssDimension._(this.length, this.calc, this.number, this.percent);

  /// 由简单长度构造。
  factory CssDimension.fromLength(CssLength length) =>
      CssDimension._(length, null, null, length.unit == LengthUnit.percent ? length.value : null);

  /// 由 px 数值构造。
  factory CssDimension.px(double value) => CssDimension.fromLength(CssLength(value, LengthUnit.px));

  /// 由 calc()/min()/max()/clamp() 构造。
  factory CssDimension.fromCalc(CssCalc calc) => CssDimension._(null, calc, null, null);

  /// 解析一个长度或 calc 表达式；无法解析时返回 null。
  static CssDimension? parse(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) {
      return null;
    }
    final CssLength? length = tryParseLength(text);
    if (length != null) {
      return CssDimension.fromLength(length);
    }
    final CssCalc? calc = tryParseCalc(text);
    if (calc != null) {
      return CssDimension.fromCalc(calc);
    }
    final CssNumber? number = tryParseNumber(text);
    if (number != null && !number.isPercent) {
      return CssDimension._(null, null, number.value, null);
    }
    return null;
  }

  /// 简单长度（calc 时为 null）。
  final CssLength? length;

  /// calc() 表达式（简单长度时为 null）。
  final CssCalc? calc;

  /// 无单位数值（比如 0 或 flex 里的数字）。
  final double? number;

  /// 纯百分比数值（没有其它单位时非 null）。
  final double? percent;

  /// 是否为纯百分比。
  bool get isPercent => percent != null;

  /// 是否为绝对长度（px 或可静态换算的 calc）。
  bool get isAbsolute {
    if (length != null) {
      return length!.unit == LengthUnit.px ||
          length!.unit == LengthUnit.pt ||
          length!.unit == LengthUnit.pc ||
          length!.unit == LengthUnit.cm ||
          length!.unit == LengthUnit.mm ||
          length!.unit == LengthUnit.inch ||
          length!.unit == LengthUnit.q;
    }
    if (calc != null) {
      return calc!.absolutePx != null;
    }
    return number != null;
  }

  /// 换算成 px；百分比且未给 percentBase 时返回 null。
  ///
  /// 值里含 anchor() / anchor-size() 时必须给 [anchors]，否则这些函数按 fallback 求值。
  double? pxOrNull(ValueContext ctx, {double? percentBase, AnchorContext? anchors}) {
    if (length != null) {
      if (length!.unit == LengthUnit.percent) {
        return percentBase == null ? null : length!.value / 100.0 * percentBase;
      }
      return length!.toPx(ctx);
    }
    if (calc != null) {
      if (percentBase == null && calc!.hasPercent) {
        return null;
      }
      return calc!.resolve(ctx, percentBase: percentBase ?? 0, anchors: anchors);
    }
    return number;
  }

  /// 换算成 px，百分比按 0 兜底（用于不需要精确百分比的场合）。
  double toPxOrZero(ValueContext ctx) => pxOrNull(ctx, percentBase: 0) ?? 0;

  @override
  String toString() {
    if (length != null) {
      return length!.toCss();
    }
    if (calc != null) {
      return calc!.source;
    }
    return (number ?? percent ?? 0).toString();
  }
}

/// 渐变的一个色标。
class CssGradientStop {
  const CssGradientStop(this.color, [this.position]);

  /// 色标颜色。
  final CssColor color;

  /// 位置（长度或百分比），未写时为 null。
  final CssDimension? position;

  @override
  String toString() => 'CssGradientStop(${color.toCss()}${position == null ? '' : ' $position'})';
}

/// 线性渐变。
class CssGradient {
  const CssGradient({required this.type, this.angleDeg, required this.stops});

  /// 渐变类型：linear（支持）、repeating-linear、radial、conic。
  final String type;

  /// 角度，0 度指向上方（CSS 约定）；to 方向已换算成角度；未写时为 null。
  final double? angleDeg;

  /// 色标序列。
  final List<CssGradientStop> stops;

  @override
  String toString() =>
      'CssGradient($type${angleDeg == null ? '' : ' $angleDeg deg'}, $stops stops)';
}

/// 一条 box-shadow。
class CssShadow {
  const CssShadow({
    required this.offsetX,
    required this.offsetY,
    this.blur,
    this.spread,
    required this.color,
    this.inset = false,
  });

  /// 水平偏移。
  final CssDimension offsetX;

  /// 垂直偏移。
  final CssDimension offsetY;

  /// 模糊半径。
  final CssDimension? blur;

  /// 扩散半径。
  final CssDimension? spread;

  /// 阴影颜色。
  final CssColor color;

  /// 是否内阴影。
  final bool inset;

  @override
  String toString() => 'CssShadow($offsetX $offsetY)';
}

/// grid-template-columns / grid-template-rows 里的一条轨道。
///
/// [kind] 取值：
///  - `fixed`：绝对长度（px / em / rem / pt …），数值在 [size] 里；
///  - `percent`：百分比轨道，[value] 是百分数（50 表示 50%）；
///  - `fraction`：fr 轨道，[fr] 是权重；
///  - `auto`：由内容决定；
///  - `minContent` / `maxContent`：min-content / max-content 关键字；
///  - `minmax`：minmax(a, b)，[min] / [max] 是解析后的子轨道；
///  - `repeat`：repeat(n, ...)，[repeatCount] 是次数（auto-fit / auto-fill 用 -1 / -2），
///    [repeatTracks] 是被重复的轨道序列；
///  - `subgrid`：subgrid 关键字（记录但不建模）。
class GridTrack {
  const GridTrack({
    required this.kind,
    this.size,
    this.value = 0,
    this.fr = 0,
    this.min,
    this.max,
    this.repeatCount = 0,
    this.repeatTracks = const <GridTrack>[],
    this.raw = '',
  });

  /// auto 轨道常量。
  static const GridTrack auto = GridTrack(kind: 'auto', raw: 'auto');

  /// 轨道类型。
  final String kind;

  /// fixed 轨道的长度。
  final CssDimension? size;

  /// percent 轨道的百分数（50 表示 50%）。
  final double value;

  /// fraction 轨道的 fr 权重。
  final double fr;

  /// minmax 的下界。
  final GridTrack? min;

  /// minmax 的上界。
  final GridTrack? max;

  /// repeat 的次数：> 0 固定次数，-1 表示 auto-fit，-2 表示 auto-fill。
  final int repeatCount;

  /// repeat 内部被重复的轨道。
  final List<GridTrack> repeatTracks;

  /// 原始文本，便于调试。
  final String raw;

  /// 是否为 fr 轨道。
  bool get isFraction => kind == 'fraction';

  @override
  String toString() => 'GridTrack(${raw.isEmpty ? kind : raw})';
}

/// grid-column / grid-row 的解析结果。
///
/// 行号是 CSS 的 1 基行号，负数表示从网格末端倒数（-1 是最后一条线）。
/// `span N` 记在 [span] 里，与 [start] / [end] 二者之一配合使用。
class CssGridPlacement {
  const CssGridPlacement({
    this.start,
    this.end,
    this.span = 1,
    this.isAuto = true,
  });

  /// 起始行号；null 表示 auto。
  final int? start;

  /// 结束行号；null 表示 auto。
  final int? end;

  /// 跨越的轨道数（`span N`），默认 1。
  final int span;

  /// true 表示没有给出任何显式行号（完全自动放置）。
  final bool isAuto;

  /// 完全自动放置的占位值。
  static const CssGridPlacement auto = CssGridPlacement();

  /// 解析一条 grid-column / grid-row 的值；无法解析时返回 null（按 auto 处理）。
  static CssGridPlacement? parse(String? raw) {
    if (raw == null) {
      return null;
    }
    final String text = raw.trim().toLowerCase();
    if (text.isEmpty || text == 'auto' || text == 'auto / auto') {
      return null;
    }
    final List<String> parts = splitTopLevel(text, slash: true);
    if (parts.length > 2) {
      return null;
    }
    int? start;
    int? end;
    int span = 1;
    bool sawNumber = false;
    for (int i = 0; i < parts.length; i++) {
      final String part = parts[i].trim();
      if (part.isEmpty || part == 'auto') {
        continue;
      }
      if (part.startsWith('span')) {
        final String num = part.substring(4).trim();
        final int? n = int.tryParse(num);
        if (n == null || n <= 0) {
          // span <自定义标识> 不支持，整条按 auto 处理。
          return null;
        }
        span = n;
        continue;
      }
      final int? line = int.tryParse(part);
      if (line == null || line == 0) {
        // 命名的网格线 / 区域不支持。
        return null;
      }
      sawNumber = true;
      if (i == 0) {
        start = line;
      } else {
        end = line;
      }
    }
    return CssGridPlacement(
      start: start,
      end: end,
      span: span,
      isAuto: !sawNumber,
    );
  }

  @override
  String toString() =>
      'CssGridPlacement(start: $start, end: $end, span: $span, auto: $isAuto)';
}

/// 解析 grid-template-columns / grid-template-rows 的轨道列表。
///
/// 支持 `200px 1fr auto`、`repeat(3, 1fr)`、`repeat(auto-fit, minmax(112px, 1fr))`、
/// `minmax(0, 1fr)`、`min-content` / `max-content` / `fit-content(...)`（按 max-content 记）。
/// `subgrid` 记成一条 kind 为 subgrid 的轨道，布局层会忽略它。
List<GridTrack> parseGridTracks(String? raw) {
  if (raw == null) {
    return const <GridTrack>[];
  }
  final String text = raw.trim();
  if (text.isEmpty || text.toLowerCase() == 'none') {
    return const <GridTrack>[];
  }
  final List<GridTrack> tracks = <GridTrack>[];
  for (final String token in splitTopLevel(text, whitespace: true)) {
    final GridTrack? track = _parseGridTrack(token);
    if (track != null) {
      tracks.add(track);
    }
  }
  return tracks;
}

GridTrack? _parseGridTrack(String token) {
  final String text = token.trim();
  if (text.isEmpty) {
    return null;
  }
  final String lower = text.toLowerCase();
  if (lower == 'auto') {
    return GridTrack.auto;
  }
  if (lower == 'min-content') {
    return GridTrack(kind: 'minContent', raw: text);
  }
  if (lower == 'max-content') {
    return GridTrack(kind: 'maxContent', raw: text);
  }
  if (lower == 'subgrid') {
    return GridTrack(kind: 'subgrid', raw: text);
  }
  if (lower.startsWith('fit-content(')) {
    return GridTrack(kind: 'maxContent', raw: text);
  }
  if (lower.startsWith('repeat(') && lower.endsWith(')')) {
    final List<String> args = splitCommas(text.substring(7, text.length - 1));
    if (args.length < 2) {
      return null;
    }
    final String countRaw = args.first.trim().toLowerCase();
    int count;
    if (countRaw == 'auto-fit') {
      count = -1;
    } else if (countRaw == 'auto-fill') {
      count = -2;
    } else {
      count = int.tryParse(countRaw) ?? 0;
      if (count <= 0) {
        return null;
      }
    }
    final List<GridTrack> inner = parseGridTracks(args.sublist(1).join(', '));
    if (inner.isEmpty) {
      return null;
    }
    return GridTrack(
      kind: 'repeat',
      repeatCount: count,
      repeatTracks: inner,
      raw: text,
    );
  }
  if (lower.startsWith('minmax(') && lower.endsWith(')')) {
    final List<String> args = splitCommas(text.substring(7, text.length - 1));
    if (args.length != 2) {
      return null;
    }
    final GridTrack? min = _parseGridTrack(args[0]);
    final GridTrack? max = _parseGridTrack(args[1]);
    if (min == null || max == null) {
      return null;
    }
    return GridTrack(kind: 'minmax', min: min, max: max, raw: text);
  }
  if (lower.endsWith('fr')) {
    final double? fr = double.tryParse(lower.substring(0, lower.length - 2));
    if (fr == null) {
      return null;
    }
    return GridTrack(kind: 'fraction', fr: fr, raw: text);
  }
  final CssNumber? number = tryParseNumber(text);
  if (number != null && number.isPercent) {
    return GridTrack(kind: 'percent', value: number.value, raw: text);
  }
  final CssDimension? dimension = CssDimension.parse(text);
  if (dimension != null) {
    return GridTrack(kind: 'fixed', size: dimension, raw: text);
  }
  return null;
}

/// 一个 transform 函数调用；参数已解析成 px 或角度。
class CssTransformOp {
  const CssTransformOp(this.name, this.values, {this.raw = ''});

  /// 函数名（小写）。
  final String name;

  /// 数值参数：translate 为 px，rotate 为角度，scale 为倍数。
  final List<double> values;

  /// 原始参数文本，便于调试。
  final String raw;

  @override
  String toString() => '$name(${values.join(', ')})';
}

/// 一条 CSS transition（过度动画）：某个属性变化时用多长时间、按什么曲线插值。
///
/// 由 transition / transition-property / -duration / -timing-function / -delay
/// 解析而来，挂在 [ComputedStyle.transitions] 上；真正的补间由 lib/animation 做。
class CssTransition {
  const CssTransition({
    required this.property,
    required this.duration,
    this.timingFunction = 'ease',
    this.delay = Duration.zero,
  });

  /// 属性名（小写，长属性名，例如 opacity / background-color / transform）；
  /// `all` 表示任意属性。
  final String property;

  /// 时长。
  final Duration duration;

  /// timing-function 原文（ease / cubic-bezier(...) / steps(...)）。
  final String timingFunction;

  /// 延迟。
  final Duration delay;

  /// 是否对所有属性生效。
  bool get isAll => property == 'all';

  @override
  String toString() =>
      'CssTransition($property ${duration.inMilliseconds}ms '
      '$timingFunction${delay == Duration.zero ? '' : ' delay ${delay.inMilliseconds}ms'})';
}

/// animation-direction。
enum CssAnimationDirection {
  /// normal：每轮从头到尾。
  normal,

  /// reverse：每轮从尾到头。
  reverse,

  /// alternate：正反交替（第 1 轮正、第 2 轮反）。
  alternate,

  /// alternate-reverse：反正在前。
  alternateReverse;

  /// 解析关键字；不认识返回 normal。
  static CssAnimationDirection parse(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'reverse':
        return CssAnimationDirection.reverse;
      case 'alternate':
        return CssAnimationDirection.alternate;
      case 'alternate-reverse':
        return CssAnimationDirection.alternateReverse;
      default:
        return CssAnimationDirection.normal;
    }
  }
}

/// animation-fill-mode。
enum CssFillMode {
  /// none：动画前后都不保留关键帧样式。
  none,

  /// forwards：结束后保留最后一帧。
  forwards,

  /// backwards：延迟期间先用第一帧。
  backwards,

  /// both：两者都保留。
  both;

  /// 解析关键字；不认识返回 none。
  static CssFillMode parse(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'forwards':
        return CssFillMode.forwards;
      case 'backwards':
        return CssFillMode.backwards;
      case 'both':
        return CssFillMode.both;
      default:
        return CssFillMode.none;
    }
  }
}

/// 一条 CSS animation：动画名 + 时间参数 + 播放参数。
///
/// 关键帧本身在 [CssStyleSheet.keyframes] 里，按 [name] 查。
class CssAnimation {
  const CssAnimation({
    required this.name,
    required this.duration,
    this.timingFunction = 'ease',
    this.delay = Duration.zero,
    this.iterationCount = 1,
    this.direction = CssAnimationDirection.normal,
    this.fillMode = CssFillMode.none,
    this.playState = 'running',
  });

  /// @keyframes 的名字。
  final String name;

  /// 单轮时长。
  final Duration duration;

  /// timing-function 原文。
  final String timingFunction;

  /// 起始延迟。
  final Duration delay;

  /// 播放轮数；[double.infinity] 表示 infinite。
  final double iterationCount;

  /// 方向。
  final CssAnimationDirection direction;

  /// 填充模式。
  final CssFillMode fillMode;

  /// running / paused。
  final String playState;

  /// 是否无限循环。
  bool get isInfinite => iterationCount.isInfinite;

  /// 是否暂停。
  bool get isPaused => playState == 'paused';

  @override
  String toString() =>
      'CssAnimation($name ${duration.inMilliseconds}ms $timingFunction '
      '${isInfinite ? 'infinite' : '$iterationCount'} $direction $fillMode)';
}

/// 解析 transition 简写（可逗号分隔多条）。
///
/// 语义（CSS Transitions 1）：每条里属性名可选（省略时为 all），第一个时间
/// 是 duration、第二个是 delay；timing-function 可出现在任意位置。
List<CssTransition> parseTransitions(String? raw) {
  final String text = (raw ?? '').trim();
  if (text.isEmpty || text.toLowerCase() == 'none') {
    return const <CssTransition>[];
  }
  final List<CssTransition> out = <CssTransition>[];
  for (final String part in splitCommas(text)) {
    final CssTransition? transition = _parseTransition(part);
    if (transition != null) {
      out.add(transition);
    }
  }
  return out;
}

CssTransition? _parseTransition(String raw) {
  final List<String> tokens = splitTopLevel(raw, whitespace: true);
  if (tokens.isEmpty) {
    return null;
  }
  String property = 'all';
  Duration? duration;
  Duration delay = Duration.zero;
  String timing = 'ease';
  bool propertySeen = false;
  for (final String token in tokens) {
    final String lowered = token.trim().toLowerCase();
    final double? ms = tryParseTimeMs(lowered);
    if (ms != null) {
      final Duration value = Duration(microseconds: (ms * 1000).round());
      if (duration == null) {
        duration = value;
      } else {
        delay = value;
      }
      continue;
    }
    if (lowered == 'linear' ||
        lowered == 'ease' ||
        lowered == 'ease-in' ||
        lowered == 'ease-out' ||
        lowered == 'ease-in-out' ||
        lowered == 'step-start' ||
        lowered == 'step-end' ||
        lowered.startsWith('cubic-bezier(') ||
        lowered.startsWith('steps(') ||
        lowered.startsWith('linear(')) {
      timing = token.trim();
      continue;
    }
    if (!propertySeen) {
      property = lowered;
      propertySeen = true;
    }
  }
  if (duration == null) {
    return null;
  }
  return CssTransition(
    property: property,
    duration: duration,
    timingFunction: timing,
    delay: delay,
  );
}

/// 解析 animation 简写（可逗号分隔多条）。
///
/// 语义（CSS Animations 1）：属性名/关键字与时间可任意顺序，第一个时间是
/// duration、第二个是 delay；名字是第一个不是关键字的标识符。
List<CssAnimation> parseAnimations(String? raw) {
  final String text = (raw ?? '').trim();
  if (text.isEmpty || text.toLowerCase() == 'none') {
    return const <CssAnimation>[];
  }
  final List<CssAnimation> out = <CssAnimation>[];
  for (final String part in splitCommas(text)) {
    final CssAnimation? animation = _parseAnimation(part);
    if (animation != null) {
      out.add(animation);
    }
  }
  return out;
}

CssAnimation? _parseAnimation(String raw) {
  final List<String> tokens = splitTopLevel(raw, whitespace: true);
  if (tokens.isEmpty) {
    return null;
  }
  String? name;
  Duration? duration;
  Duration delay = Duration.zero;
  String timing = 'ease';
  double iteration = 1;
  CssAnimationDirection direction = CssAnimationDirection.normal;
  CssFillMode fill = CssFillMode.none;
  String playState = 'running';

  void applyKeyword(String lowered, String original) {
    switch (lowered) {
      case 'infinite':
        iteration = double.infinity;
      case 'normal':
      case 'reverse':
      case 'alternate':
      case 'alternate-reverse':
        direction = CssAnimationDirection.parse(lowered);
      case 'forwards':
      case 'backwards':
      case 'both':
      case 'none':
        fill = CssFillMode.parse(lowered);
      case 'running':
      case 'paused':
        playState = lowered;
      default:
        if (lowered.startsWith('cubic-bezier(') ||
            lowered.startsWith('steps(') ||
            lowered.startsWith('linear(') ||
            lowered == 'linear' ||
            lowered == 'ease' ||
            lowered == 'ease-in' ||
            lowered == 'ease-out' ||
            lowered == 'ease-in-out' ||
            lowered == 'step-start' ||
            lowered == 'step-end') {
          timing = original;
          return;
        }
        final double? count = double.tryParse(lowered);
        if (count != null) {
          iteration = count;
          return;
        }
        name ??= original;
    }
  }

  for (final String token in tokens) {
    final String original = token.trim();
    final String lowered = original.toLowerCase();
    final double? ms = tryParseTimeMs(lowered);
    if (ms != null) {
      final Duration value = Duration(microseconds: (ms * 1000).round());
      if (duration == null) {
        duration = value;
      } else {
        delay = value;
      }
      continue;
    }
    applyKeyword(lowered, original);
  }
  if (name == null || name!.isEmpty || name == 'none' || duration == null) {
    return null;
  }
  return CssAnimation(
    name: name!,
    duration: duration,
    timingFunction: timing,
    delay: delay,
    iterationCount: iteration,
    direction: direction,
    fillMode: fill,
    playState: playState,
  );
}

/// 计算后的样式。
class ComputedStyle {
  const ComputedStyle({
    this.width,
    this.height,
    this.minWidth,
    this.minHeight,
    this.maxWidth,
    this.maxHeight,
    this.aspectRatio,
    this.paddingTop,
    this.paddingRight,
    this.paddingBottom,
    this.paddingLeft,
    this.marginTop,
    this.marginRight,
    this.marginBottom,
    this.marginLeft,
    this.borderTopWidth,
    this.borderRightWidth,
    this.borderBottomWidth,
    this.borderLeftWidth,
    this.borderTopColor,
    this.borderRightColor,
    this.borderBottomColor,
    this.borderLeftColor,
    this.borderTopStyle,
    this.borderRightStyle,
    this.borderBottomStyle,
    this.borderLeftStyle,
    this.borderTopLeftRadius,
    this.borderTopRightRadius,
    this.borderBottomRightRadius,
    this.borderBottomLeftRadius,
    this.boxSizing,
    this.display,
    this.flexDirection,
    this.flexWrap,
    this.justifyContent,
    this.alignItems,
    this.alignSelf,
    this.justifySelf,
    this.alignContent,
    this.flexGrow,
    this.flexShrink,
    this.flexBasis,
    this.gap,
    this.rowGap,
    this.columnGap,
    this.gridTemplateColumns = const <GridTrack>[],
    this.gridTemplateRows = const <GridTrack>[],
    this.gridTemplateAreas,
    this.gridAutoFlow,
    this.gridColumn,
    this.gridRow,
    this.justifyItems,
    this.position,
    this.top,
    this.right,
    this.bottom,
    this.left,
    this.zIndex,
    this.overflow,
    this.overflowX,
    this.overflowY,
    this.backgroundColor,
    this.backgroundImage,
    this.gradient,
    this.boxShadow,
    this.opacity,
    this.transform,
    this.transformOrigin,
    this.fontSize,
    this.fontWeight,
    this.fontFamily,
    this.lineHeight,
    this.lineHeightFactor,
    this.letterSpacing,
    this.wordSpacing,
    this.textAlign,
    this.whiteSpace,
    this.textOverflow,
    this.color,
    this.textDecoration,
    this.visibility,
    this.cursor,
    this.backdropFilter,
    this.containerType,
    this.containerName,
    this.lineClamp,
    this.anchorName,
    this.positionAnchor,
    this.positionArea,
    this.positionTryFallbacks,
    this.positionTryRules = const <CssPositionTryRule>[],
    this.transitions = const <CssTransition>[],
    this.animations = const <CssAnimation>[],
    this.context = const ValueContext(),
    this.customProperties = const <String, String>{},
    this.declarations = const <String, String>{},
    this.unsupported = const <String>{},
  });

  /// 空样式（等价于全部未设置）。
  static const ComputedStyle empty = ComputedStyle();

  /// 宽。
  final CssDimension? width;

  /// 高。
  final CssDimension? height;

  /// 最小宽。
  final CssDimension? minWidth;

  /// 最小高。
  final CssDimension? minHeight;

  /// 最大宽。
  final CssDimension? maxWidth;

  /// 最大高。
  final CssDimension? maxHeight;

  /// 宽高比。
  final double? aspectRatio;

  /// 上内边距。
  final CssDimension? paddingTop;

  /// 右内边距。
  final CssDimension? paddingRight;

  /// 下内边距。
  final CssDimension? paddingBottom;

  /// 左内边距。
  final CssDimension? paddingLeft;

  /// 上外边距。
  final CssDimension? marginTop;

  /// 右外边距。
  final CssDimension? marginRight;

  /// 下外边距。
  final CssDimension? marginBottom;

  /// 左外边距。
  final CssDimension? marginLeft;

  /// 上边框宽度。
  final CssDimension? borderTopWidth;

  /// 右边框宽度。
  final CssDimension? borderRightWidth;

  /// 下边框宽度。
  final CssDimension? borderBottomWidth;

  /// 左边框宽度。
  final CssDimension? borderLeftWidth;

  /// 上边框颜色。
  final CssColor? borderTopColor;

  /// 右边框颜色。
  final CssColor? borderRightColor;

  /// 下边框颜色。
  final CssColor? borderBottomColor;

  /// 左边框颜色。
  final CssColor? borderLeftColor;

  /// 上边框样式。
  final String? borderTopStyle;

  /// 右边框样式。
  final String? borderRightStyle;

  /// 下边框样式。
  final String? borderBottomStyle;

  /// 左边框样式。
  final String? borderLeftStyle;

  /// 左上圆角。
  final CssDimension? borderTopLeftRadius;

  /// 右上圆角。
  final CssDimension? borderTopRightRadius;

  /// 右下圆角。
  final CssDimension? borderBottomRightRadius;

  /// 左下圆角。
  final CssDimension? borderBottomLeftRadius;

  /// content-box 或 border-box。
  final String? boxSizing;

  /// display。
  final String? display;

  /// flex-direction。
  final String? flexDirection;

  /// flex-wrap。
  final String? flexWrap;

  /// justify-content。
  final String? justifyContent;

  /// align-items。
  final String? alignItems;

  /// align-self。
  final String? alignSelf;

  /// justify-self（锚点定位里用于在 position-area 内水平对齐）。
  final String? justifySelf;

  /// align-content。
  final String? alignContent;

  /// flex-grow。
  final double? flexGrow;

  /// flex-shrink。
  final double? flexShrink;

  /// flex-basis。
  final CssDimension? flexBasis;

  /// 简写 gap 的原始值。
  final CssDimension? gap;

  /// 行间距。
  final CssDimension? rowGap;

  /// 列间距。
  final CssDimension? columnGap;

  /// grid-template-columns 的轨道定义（已展开 repeat 的次数语义）。
  final List<GridTrack> gridTemplateColumns;

  /// grid-template-rows 的轨道定义。
  final List<GridTrack> gridTemplateRows;

  /// grid-template-areas 原始文本（本层只记录，不做命名区域布局）。
  final String? gridTemplateAreas;

  /// grid-auto-flow：row | column | row dense | column dense。
  final String? gridAutoFlow;

  /// grid-column / grid-column-start + grid-column-end 的解析结果；null 表示自动放置。
  final CssGridPlacement? gridColumn;

  /// grid-row / grid-row-start + grid-row-end 的解析结果；null 表示自动放置。
  final CssGridPlacement? gridRow;

  /// justify-items：网格项的水平对齐（start / end / center / stretch）。
  final String? justifyItems;

  /// position。
  final String? position;

  /// top。
  final CssDimension? top;

  /// right。
  final CssDimension? right;

  /// bottom。
  final CssDimension? bottom;

  /// left。
  final CssDimension? left;

  /// z-index。
  final int? zIndex;

  /// overflow。
  final String? overflow;

  /// overflow-x。
  final String? overflowX;

  /// overflow-y。
  final String? overflowY;

  /// 背景色。
  final CssColor? backgroundColor;

  /// background-image 原文（url(...) 等未解析的场合）。
  final String? backgroundImage;

  /// 解析出的线性渐变。
  final CssGradient? gradient;

  /// 阴影列表。
  final List<CssShadow>? boxShadow;

  /// 不透明度。
  final double? opacity;

  /// transform 函数列表。
  final List<CssTransformOp>? transform;

  /// transform-origin 原文。
  final CssDimension? transformOrigin;

  /// 字号。
  final CssDimension? fontSize;

  /// 字重。
  final int? fontWeight;

  /// 字体族。
  final String? fontFamily;

  /// 行高（带单位或百分比）。
  final CssDimension? lineHeight;

  /// 行高倍数（无单位 line-height）。
  final double? lineHeightFactor;

  /// 字间距。
  final CssDimension? letterSpacing;

  /// 词间距。
  final CssDimension? wordSpacing;

  /// 文本对齐。
  final String? textAlign;

  /// white-space。
  final String? whiteSpace;

  /// text-overflow。
  final String? textOverflow;

  /// 文本颜色。
  final CssColor? color;

  /// text-decoration 原文（下划线等）。
  final String? textDecoration;

  /// visibility。
  final String? visibility;

  /// cursor。
  final String? cursor;

  /// backdrop-filter 原文（blur(40px) saturate(150%) 等）；null 表示未设置。
  final String? backdropFilter;

  /// container-type 原文（inline-size / size / scroll-state / normal）。
  final String? containerType;

  /// container-name 原文（命名容器）。
  final String? containerName;

  /// line-clamp / -webkit-line-clamp 的行数。
  final int? lineClamp;

  /// anchor-name：该元素可被引用的锚点名（`--x`）；null 表示不是锚点。
  final List<String>? anchorName;

  /// position-anchor：浮层关联的默认锚点名（`--x`）；`auto` 表示由隐式锚点决定。
  final String? positionAnchor;

  /// position-area（旧名 inset-area）：3x3 位置区域网格上的落点；null 表示未设置 / none。
  final CssPositionArea? positionArea;

  /// position-try-fallbacks：溢出时依次尝试的候选位置。
  final List<CssTryFallback>? positionTryFallbacks;

  /// 样式表里的 @position-try 命名候选；position-try-fallbacks 里的 --name 按名字查它。
  final List<CssPositionTryRule> positionTryRules;

  /// transition 声明（多属性时为多条）；空表示没有过渡。
  ///
  /// 本层只解析，补间由 lib/animation/transition.dart 完成。
  final List<CssTransition> transitions;

  /// animation 声明；空表示没有关键帧动画。
  ///
  /// 关键帧本身在样式表的 keyframes 里，按 [CssAnimation.name] 查。
  final List<CssAnimation> animations;

  /// 该元素的计算基准（字号 / 视口），用于把 CssDimension 换算成 px。
  final ValueContext context;

  /// 该元素作用域内的自定义属性（含祖先继承的部分）。
  final Map<String, String> customProperties;

  /// 参与计算的最终长属性表，便于调试。
  final Map<String, String> declarations;

  /// 本层认识但不支持解析的属性名集合（只记录，不报错）。
  final Set<String> unsupported;

  /// 宽（px）；百分比或缺少基数时为 null。
  double? get widthPx => width?.pxOrNull(context);

  /// 高（px）。
  double? get heightPx => height?.pxOrNull(context);

  /// 左内边距（px）。
  double? get paddingLeftPx => paddingLeft?.pxOrNull(context, percentBase: 0);

  /// 上内边距（px）。
  double? get paddingTopPx => paddingTop?.pxOrNull(context, percentBase: 0);

  /// 左上圆角（px）。
  double? get borderRadiusPx => borderTopLeftRadius?.pxOrNull(context, percentBase: 0);

  /// backdrop-filter 的模糊半径（px）；没有 blur() 时为 0，未设置时为 null。
  ///
  /// 渲染层只在它 > 0 时叠一层 Flutter 的 BackdropFilter。
  double? get backdropBlurRadius {
    final String? raw = backdropFilter;
    if (raw == null) {
      return null;
    }
    final RegExpMatch? match = RegExp(r'blur\(([^)]*)\)', caseSensitive: false).firstMatch(raw);
    if (match == null) {
      return null;
    }
    final CssDimension? dimension = CssDimension.parse(match.group(1)!.trim());
    return dimension?.pxOrNull(context, percentBase: 0);
  }

  /// width 是否为内在尺寸关键字（auto / fit-content / max-content / min-content）。
  bool get widthIsIntrinsic => _isIntrinsicSize(declarations['width']);

  /// height 是否为内在尺寸关键字。
  bool get heightIsIntrinsic => _isIntrinsicSize(declarations['height']);

  /// 左右外边距是否为 auto（块级水平居中）。
  bool get marginLeftIsAuto => declarations['margin-left']?.trim() == 'auto';

  /// 右外边距是否为 auto。
  bool get marginRightIsAuto => declarations['margin-right']?.trim() == 'auto';

  /// 上外边距是否为 auto（"吃掉剩余空间"，不是 0 像素）。
  bool get marginTopIsAuto => declarations['margin-top']?.trim() == 'auto';

  /// 下外边距是否为 auto。
  bool get marginBottomIsAuto => declarations['margin-bottom']?.trim() == 'auto';

  /// 该元素是否建立容器查询上下文（container-type 非 normal）。
  bool get isQueryContainer {
    final String? type = containerType?.trim().toLowerCase();
    return type != null && type != 'normal' && type.isNotEmpty;
  }

  /// 有效行数限制：line-clamp 与 -webkit-line-clamp 都认。
  int? get effectiveLineClamp =>
      lineClamp ?? int.tryParse(declarations['-webkit-line-clamp']?.trim() ?? '');

  /// 文本溢出时是否需要省略号（line-clamp 需要 Ellipsis 才能生效）。
  bool get usesEllipsis =>
      textOverflow == 'ellipsis' || effectiveLineClamp != null;

  /// 返回替换若干字段后的副本。
  ComputedStyle copyWith({
    CssDimension? width,
    CssDimension? height,
    CssColor? color,
    String? display,
    List<CssTransition>? transitions,
    List<CssAnimation>? animations,
    ValueContext? context,
    Map<String, String>? customProperties,
  }) {
    return ComputedStyle(
      width: width ?? this.width,
      height: height ?? this.height,
      minWidth: minWidth,
      minHeight: minHeight,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      aspectRatio: aspectRatio,
      paddingTop: paddingTop,
      paddingRight: paddingRight,
      paddingBottom: paddingBottom,
      paddingLeft: paddingLeft,
      marginTop: marginTop,
      marginRight: marginRight,
      marginBottom: marginBottom,
      marginLeft: marginLeft,
      borderTopWidth: borderTopWidth,
      borderRightWidth: borderRightWidth,
      borderBottomWidth: borderBottomWidth,
      borderLeftWidth: borderLeftWidth,
      borderTopColor: borderTopColor,
      borderRightColor: borderRightColor,
      borderBottomColor: borderBottomColor,
      borderLeftColor: borderLeftColor,
      borderTopStyle: borderTopStyle,
      borderRightStyle: borderRightStyle,
      borderBottomStyle: borderBottomStyle,
      borderLeftStyle: borderLeftStyle,
      borderTopLeftRadius: borderTopLeftRadius,
      borderTopRightRadius: borderTopRightRadius,
      borderBottomRightRadius: borderBottomRightRadius,
      borderBottomLeftRadius: borderBottomLeftRadius,
      boxSizing: boxSizing,
      display: display ?? this.display,
      flexDirection: flexDirection,
      flexWrap: flexWrap,
      justifyContent: justifyContent,
      alignItems: alignItems,
      alignSelf: alignSelf,
      justifySelf: justifySelf,
      alignContent: alignContent,
      flexGrow: flexGrow,
      flexShrink: flexShrink,
      flexBasis: flexBasis,
      gap: gap,
      rowGap: rowGap,
      columnGap: columnGap,
      gridTemplateColumns: gridTemplateColumns,
      gridTemplateRows: gridTemplateRows,
      gridTemplateAreas: gridTemplateAreas,
      gridAutoFlow: gridAutoFlow,
      gridColumn: gridColumn,
      gridRow: gridRow,
      justifyItems: justifyItems,
      position: position,
      top: top,
      right: right,
      bottom: bottom,
      left: left,
      zIndex: zIndex,
      overflow: overflow,
      overflowX: overflowX,
      overflowY: overflowY,
      backgroundColor: backgroundColor,
      backgroundImage: backgroundImage,
      gradient: gradient,
      boxShadow: boxShadow,
      opacity: opacity,
      transform: transform,
      transformOrigin: transformOrigin,
      fontSize: fontSize,
      fontWeight: fontWeight,
      fontFamily: fontFamily,
      lineHeight: lineHeight,
      lineHeightFactor: lineHeightFactor,
      letterSpacing: letterSpacing,
      wordSpacing: wordSpacing,
      textAlign: textAlign,
      whiteSpace: whiteSpace,
      textOverflow: textOverflow,
      color: color ?? this.color,
      textDecoration: textDecoration,
      visibility: visibility,
      cursor: cursor,
      backdropFilter: backdropFilter,
      containerType: containerType,
      containerName: containerName,
      lineClamp: lineClamp,
      anchorName: anchorName,
      positionAnchor: positionAnchor,
      positionArea: positionArea,
      positionTryFallbacks: positionTryFallbacks,
      positionTryRules: positionTryRules,
      transitions: transitions ?? this.transitions,
      animations: animations ?? this.animations,
      context: context ?? this.context,
      customProperties: customProperties ?? this.customProperties,
      declarations: declarations,
      unsupported: unsupported,
    );
  }

  /// 由长属性表构造；缺失的可继承属性从 [parent] 取。
  ///
  /// [context] 提供 rem 与视口基准；字号会先按父样式与 em 解析，再用于其余长度。
  factory ComputedStyle.fromDeclarations(
    Map<String, String> declarations, {
    ComputedStyle? parent,
    ValueContext context = const ValueContext(),
  }) {
    final ValueContext parentContext = parent?.context ?? context;
    final double parentFontSize = parent?.fontSize?.pxOrNull(parentContext) ?? context.fontSize;

    final String? fontSizeRaw = declarations['font-size'];
    CssDimension? fontSize;
    if (fontSizeRaw != null) {
      fontSize = CssDimension.parse(fontSizeRaw);
      if (fontSize?.length?.unit == LengthUnit.em) {
        fontSize = CssDimension.px(fontSize!.length!.value * parentFontSize);
      }
      // font-size 的百分比（以及 calc() 里的百分比）基数就是**父元素的
      // 计算字号**（CSS Fonts 4 §font-size）。原先漏传 percentBase，导致
      // pxOrNull 对 120% / calc(100% + 2px) 一律返回 null，字号被静默忽略（审计 #111）。
      final double? resolved = fontSize?.pxOrNull(
        parentContext.copyWith(fontSize: parentFontSize),
        percentBase: parentFontSize,
      );
      if (resolved != null && resolved > 0) {
        // 把解析后的最终 px 写回字段：下游（如 plugin_host_view.dart 里直接
        // style.fontSize.pxOrNull(ctx) 的调用点）拿到的是同一个值，不再二次解析、
        // 也不会因为拿不到 percentBase 而回退成硬编码字号。
        fontSize = CssDimension.px(resolved);
      }
    }
    final double resolvedFontSize = fontSize?.pxOrNull(parentContext) ?? parentFontSize;
    final ValueContext ctx = parentContext.copyWith(fontSize: resolvedFontSize);

    String? inherited(String name) => declarations[name] ?? parent?._rawValue(name);

    // currentColor 取元素自己的 color（CSS 里 currentColor 就是本元素的 color 属性）。
    final CssColor? currentColor = _colorOrNull(inherited('color'));

    CssDimension? dim(String name) => _dimOrNull(declarations[name]);
    CssDimension? dimInherited(String name) => _dimOrNull(inherited(name));

    final double? lineHeightFactor = _numberOrNull(inherited('line-height'));
    final CssDimension? lineHeight =
        lineHeightFactor == null ? dimInherited('line-height') : null;

    // box-shadow 常写成 var(--dsw-elevation-panel)，展开后可能是逗号分隔的多层；
    // 变量替换在层叠阶段已经完成，这里直接解析长属性。
    final String? backgroundImageRaw = declarations['background'];
    CssGradient? gradient;
    String? backgroundImage = declarations['background-image'];
    if (backgroundImage == null && backgroundImageRaw != null && backgroundImageRaw.contains('gradient(')) {
      gradient = parseGradient(backgroundImageRaw);
      if (gradient != null) {
        backgroundImage = backgroundImageRaw;
      }
    } else if (backgroundImage != null && backgroundImage.contains('gradient(')) {
      gradient = parseGradient(backgroundImage);
    }

    return ComputedStyle(
      width: dim('width'),
      height: dim('height'),
      minWidth: dim('min-width'),
      minHeight: dim('min-height'),
      maxWidth: dim('max-width'),
      maxHeight: dim('max-height'),
      aspectRatio: _numberOrNull(declarations['aspect-ratio']),
      paddingTop: dim('padding-top'),
      paddingRight: dim('padding-right'),
      paddingBottom: dim('padding-bottom'),
      paddingLeft: dim('padding-left'),
      marginTop: dim('margin-top'),
      marginRight: dim('margin-right'),
      marginBottom: dim('margin-bottom'),
      marginLeft: dim('margin-left'),
      borderTopWidth: dim('border-top-width'),
      borderRightWidth: dim('border-right-width'),
      borderBottomWidth: dim('border-bottom-width'),
      borderLeftWidth: dim('border-left-width'),
      borderTopColor: _colorOrCurrent(declarations['border-top-color'], currentColor),
      borderRightColor: _colorOrCurrent(declarations['border-right-color'], currentColor),
      borderBottomColor: _colorOrCurrent(declarations['border-bottom-color'], currentColor),
      borderLeftColor: _colorOrCurrent(declarations['border-left-color'], currentColor),
      borderTopStyle: declarations['border-top-style'],
      borderRightStyle: declarations['border-right-style'],
      borderBottomStyle: declarations['border-bottom-style'],
      borderLeftStyle: declarations['border-left-style'],
      borderTopLeftRadius: dim('border-top-left-radius'),
      borderTopRightRadius: dim('border-top-right-radius'),
      borderBottomRightRadius: dim('border-bottom-right-radius'),
      borderBottomLeftRadius: dim('border-bottom-left-radius'),
      boxSizing: declarations['box-sizing'],
      display: declarations['display'],
      flexDirection: declarations['flex-direction'],
      flexWrap: declarations['flex-wrap'],
      justifyContent: declarations['justify-content'],
      alignItems: declarations['align-items'],
      alignSelf: declarations['align-self'],
      justifySelf: declarations['justify-self'],
      alignContent: declarations['align-content'],
      flexGrow: _numberOrNull(declarations['flex-grow']),
      flexShrink: _numberOrNull(declarations['flex-shrink']),
      flexBasis: dim('flex-basis'),
      gap: dim('gap'),
      rowGap: dim('row-gap'),
      columnGap: dim('column-gap'),
      gridTemplateColumns: parseGridTracks(declarations['grid-template-columns']),
      gridTemplateRows: parseGridTracks(declarations['grid-template-rows']),
      gridTemplateAreas: _areasOrNull(declarations['grid-template-areas']),
      gridAutoFlow: declarations['grid-auto-flow'],
      gridColumn: _gridPlacement(declarations, 'grid-column'),
      gridRow: _gridPlacement(declarations, 'grid-row'),
      justifyItems: declarations['justify-items'],
      position: declarations['position'],
      top: dim('top'),
      right: dim('right'),
      bottom: dim('bottom'),
      left: dim('left'),
      zIndex: _intOrNull(declarations['z-index']),
      overflow: declarations['overflow'],
      overflowX: declarations['overflow-x'],
      overflowY: declarations['overflow-y'],
      backgroundColor: _colorOrNull(declarations['background-color']),
      backgroundImage: backgroundImage,
      gradient: gradient,
      boxShadow: parseShadows(declarations['box-shadow']),
      opacity: _numberOrNull(declarations['opacity']),
      transform: parseTransform(declarations['transform'], ctx),
      transformOrigin: dim('transform-origin'),
      fontSize: fontSize,
      fontWeight: int.tryParse(declarations['font-weight'] ?? '') ??
          _fontWeightKeyword(declarations['font-weight']) ??
          _fontWeightKeyword(inherited('font-weight')),
      fontFamily: declarations['font-family'] ?? parent?.fontFamily,
      lineHeight: lineHeight,
      lineHeightFactor: lineHeightFactor,
      letterSpacing: dimInherited('letter-spacing'),
      wordSpacing: dimInherited('word-spacing'),
      textAlign: declarations['text-align'] ?? parent?.textAlign,
      whiteSpace: declarations['white-space'] ?? parent?.whiteSpace,
      textOverflow: declarations['text-overflow'] ?? parent?.textOverflow,
      color: _colorOrNull(inherited('color')),
      textDecoration: declarations['text-decoration'] ?? parent?.textDecoration,
      visibility: declarations['visibility'] ?? parent?.visibility,
      cursor: declarations['cursor'] ?? parent?.cursor,
      backdropFilter: declarations['backdrop-filter'] ?? declarations['-webkit-backdrop-filter'],
      containerType: declarations['container-type'],
      containerName: declarations['container-name'],
      lineClamp: _intOrNull(declarations['line-clamp']) ??
          _intOrNull(declarations['-webkit-line-clamp']),
      anchorName: tryParseAnchorNames(declarations['anchor-name'] ?? ''),
      positionAnchor: tryParsePositionAnchor(declarations['position-anchor'] ?? ''),
      positionArea: tryParsePositionArea(
        declarations['position-area'] ?? declarations['inset-area'] ?? '',
      ),
      positionTryFallbacks: tryParseTryFallbacks(
        declarations['position-try-fallbacks'] ??
            declarations['position-try-options'] ??
            declarations['position-try'] ??
            '',
      ),
      transitions: parseTransitions(declarations['transition']),
      animations: parseAnimations(declarations['animation']),
      context: ctx,
      customProperties: const <String, String>{},
      declarations: Map<String, String>.unmodifiable(declarations),
      unsupported: const <String>{},
    );
  }

  /// 父样式里某个属性的原始值（继承用）。
  String? _rawValue(String name) => declarations[name];

  @override
  String toString() => 'ComputedStyle(width: $width, height: $height)';
}

/// 可继承属性集合。
const Set<String> inheritableProperties = <String>{
  'color',
  'font',
  'font-family',
  'font-size',
  'font-style',
  'font-variant',
  'font-weight',
  'line-height',
  'text-align',
  'white-space',
  'letter-spacing',
  'word-spacing',
  'visibility',
  'text-decoration',
  'cursor',
};

/// 尺寸关键字集合：这些值不是长度，pxOrNull 返回 null 是预期行为。
const Set<String> intrinsicSizeKeywords = <String>{
  'auto',
  'fit-content',
  'max-content',
  'min-content',
  'stretch',
  '-webkit-fill-available',
};

bool _isIntrinsicSize(String? raw) {
  if (raw == null) {
    return false;
  }
  final String text = raw.trim().toLowerCase();
  if (intrinsicSizeKeywords.contains(text)) {
    return true;
  }
  // fit-content(40%) / minmax(...) 之类也按内在尺寸处理。
  return text.startsWith('fit-content(');
}

CssDimension? _dimOrNull(String? raw) => raw == null ? null : CssDimension.parse(raw);

/// grid-template-areas：none / 空 视为未设置，其余保留原文。
String? _areasOrNull(String? raw) {
  if (raw == null) {
    return null;
  }
  final String text = raw.trim();
  if (text.isEmpty || text.toLowerCase() == 'none') {
    return null;
  }
  return text;
}

/// grid-column / grid-row：优先取简写，其次拼 start + end。
///
/// 只解析具体行号与 span，命名的网格线一律按 auto（返回 null）。
CssGridPlacement? _gridPlacement(Map<String, String> declarations, String name) {
  final String? shorthand = declarations[name];
  if (shorthand != null) {
    return CssGridPlacement.parse(shorthand);
  }
  final String? start = declarations['$name-start'];
  final String? end = declarations['$name-end'];
  if (start == null && end == null) {
    return null;
  }
  return CssGridPlacement.parse('${start ?? 'auto'} / ${end ?? 'auto'}');
}

CssColor? _colorOrNull(String? raw) => raw == null ? null : tryParseColor(raw);

/// 解析颜色；currentcolor 取元素自身的 color。
CssColor? _colorOrCurrent(String? raw, CssColor? currentColor) {
  if (raw == null) {
    return null;
  }
  if (raw.trim().toLowerCase() == 'currentcolor') {
    return currentColor;
  }
  return tryParseColor(raw);
}

double? _numberOrNull(String? raw) {
  if (raw == null) {
    return null;
  }
  return tryParseNumber(raw.replaceAll(' ', ''))?.value;
}

int? _intOrNull(String? raw) {
  if (raw == null) {
    return null;
  }
  return int.tryParse(raw.trim());
}

int? _fontWeightKeyword(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'normal':
      return 400;
    case 'bold':
      return 700;
    case 'bolder':
      return 700;
    case 'lighter':
      return 300;
    default:
      return null;
  }
}

/// 解析 linear-gradient(...) / repeating-linear-gradient(...)；其它渐变返回 null。
CssGradient? parseGradient(String raw) {
  final String text = raw.trim();
  final RegExpMatch? match =
      RegExp(r'^([a-zA-Z-]*gradient)\((.*)\)$', dotAll: true).firstMatch(text);
  if (match == null) {
    return null;
  }
  final String type = match.group(1)!.toLowerCase();
  if (type != 'linear-gradient' && type != 'repeating-linear-gradient') {
    return null;
  }
  final List<String> parts = splitCommas(match.group(2)!);
  double? angle;
  int start = 0;
  if (parts.isNotEmpty && !_looksLikeColor(parts.first)) {
    angle = _parseGradientAngle(parts.first);
    start = 1;
  }
  final List<CssGradientStop> stops = <CssGradientStop>[];
  for (int i = start; i < parts.length; i++) {
    final List<String> tokens = splitTopLevel(parts[i], whitespace: true);
    if (tokens.isEmpty) {
      continue;
    }
    final CssColor? color = tryParseColor(tokens.first);
    if (color == null) {
      continue;
    }
    CssDimension? position;
    if (tokens.length > 1) {
      position = CssDimension.parse(tokens[1]);
    }
    stops.add(CssGradientStop(color, position));
  }
  if (stops.isEmpty) {
    return null;
  }
  return CssGradient(type: type, angleDeg: angle, stops: stops);
}

bool _looksLikeColor(String text) {
  final String t = text.trim();
  return t.startsWith('#') || tryParseColor(t) != null;
}

double? _parseGradientAngle(String text) {
  final String t = text.trim().toLowerCase();
  switch (t) {
    case 'to top':
      return 0;
    case 'to top right':
    case 'to right top':
      return 45;
    case 'to right':
      return 90;
    case 'to bottom right':
    case 'to right bottom':
      return 135;
    case 'to bottom':
      return 180;
    case 'to bottom left':
    case 'to left bottom':
      return 225;
    case 'to left':
      return 270;
    case 'to top left':
    case 'to left top':
      return 315;
  }
  final CssNumber? number = tryParseNumber(t);
  if (number != null) {
    return number.value;
  }
  final RegExpMatch? m = RegExp(r'^([+-]?[\d.]+)(deg|turn|rad|grad)$').firstMatch(t);
  if (m == null) {
    return null;
  }
  final double value = double.parse(m.group(1)!);
  switch (m.group(2)) {
    case 'turn':
      return value * 360;
    case 'rad':
      return value * 180 / 3.141592653589793;
    case 'grad':
      return value * 0.9;
    default:
      return value;
  }
}

/// 解析逗号分隔的多条 box-shadow。
List<CssShadow>? parseShadows(String? raw) {
  if (raw == null || raw.trim().isEmpty || raw.trim() == 'none') {
    return null;
  }
  final List<CssShadow> shadows = <CssShadow>[];
  for (final String part in splitCommas(raw)) {
    final List<String> tokens = splitTopLevel(part, whitespace: true);
    final List<CssDimension> lengths = <CssDimension>[];
    CssColor? color;
    bool inset = false;
    for (final String token in tokens) {
      final String lowered = token.toLowerCase();
      if (lowered == 'inset') {
        inset = true;
        continue;
      }
      final CssColor? parsedColor = tryParseColor(token);
      if (parsedColor != null && !token.endsWith('px')) {
        color = parsedColor;
        continue;
      }
      final CssDimension? dimension = CssDimension.parse(token);
      if (dimension != null) {
        lengths.add(dimension);
      }
    }
    if (lengths.length < 2) {
      continue;
    }
    shadows.add(
      CssShadow(
        offsetX: lengths[0],
        offsetY: lengths[1],
        blur: lengths.length > 2 ? lengths[2] : null,
        spread: lengths.length > 3 ? lengths[3] : null,
        color: color ?? CssColor.black,
        inset: inset,
      ),
    );
  }
  return shadows.isEmpty ? null : shadows;
}

/// 解析 transform；只认 translate / translateX / translateY / scale / scaleX /
/// scaleY / rotate，其它函数被忽略（记录进 unsupported 由调用方处理）。
List<CssTransformOp>? parseTransform(String? raw, ValueContext ctx) {
  if (raw == null || raw.trim().isEmpty || raw.trim() == 'none') {
    return null;
  }
  final List<CssTransformOp> ops = <CssTransformOp>[];
  final RegExp fnRe = RegExp(r'([a-zA-Z0-9]+)\(([^()]*)\)');
  for (final RegExpMatch m in fnRe.allMatches(raw)) {
    final String name = m.group(1)!.toLowerCase();
    final String argsRaw = m.group(2)!;
    final List<double> values = <double>[];
    bool ok = true;
    for (final String arg in splitCommasOrSpace(argsRaw)) {
      final CssDimension? dimension = CssDimension.parse(arg);
      final CssNumber? number = tryParseNumber(arg);
      if (dimension != null) {
        values.add(dimension.toPxOrZero(ctx));
      } else if (number != null) {
        values.add(number.value);
      } else if (arg.toLowerCase().endsWith('deg')) {
        values.add(double.tryParse(arg.substring(0, arg.length - 3)) ?? 0);
      } else {
        ok = false;
      }
    }
    if (!ok || values.isEmpty) {
      continue;
    }
    if (name == 'translate' ||
        name == 'translatex' ||
        name == 'translatey' ||
        name == 'scale' ||
        name == 'scalex' ||
        name == 'scaley' ||
        name == 'rotate') {
      ops.add(CssTransformOp(name, values, raw: argsRaw));
    }
  }
  return ops.isEmpty ? null : ops;
}
