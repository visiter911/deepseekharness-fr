/// CSS 缓动函数：linear / ease 系列 / cubic-bezier() / steps() / step-start / step-end。
///
/// 纯 Dart，不依赖 Flutter：这里自己解三次贝塞尔，与浏览器（及 Flutter 的
/// Cubic）用同一套定义 —— 曲线通过 (0,0) 与 (1,1)，横轴是时间、纵轴是进度，
/// 给定时间 t 先反解参数 x，再取曲线上的 y 作为进度。
///
/// 支持：
///  - 关键字：linear / ease / ease-in / ease-out / ease-in-out；
///  - cubic-bezier(x1, y1, x2, y2)，x 允许超出 [0,1]（CSS 允许）、y 任意；
///  - steps(n) / steps(n, jump-start|jump-end|jump-none|jump-both|start|end)，
///    step-start / step-end；
///  - linear(0, 0.5 50%, 1) 这类线性折线断点（CSS Easing 2）：按断点分段线性，
///    与 cubic-bezier 输出同量纲。
///
/// 不支持：linear() 里的百分比之外的语法变体、animation-timing-function 的
/// 多值列表（只取第一个，与主流浏览器对动画一致）。
library;

import 'dart:math' as math;

/// 缓动函数的公共接口。
abstract class CssEasing {
  const CssEasing();

  /// 把线性时间进度 [t]（0..1）映射成进度；输出允许略微超出 [0,1]
  /// （cubic-bezier 的 y 控制点可以产生过冲），调用方按需 clamp。
  double transform(double t);

  /// 归一化回 CSS 文本，便于调试与断言。
  String toCss();
}

/// linear：进度等于时间。
class LinearEasing extends CssEasing {
  const LinearEasing();

  @override
  double transform(double t) => t;

  @override
  String toCss() => 'linear';
}

/// 三次贝塞尔缓动。
class CubicBezierEasing extends CssEasing {
  const CubicBezierEasing(this.x1, this.y1, this.x2, this.y2);

  final double x1;
  final double y1;
  final double x2;
  final double y2;

  /// 求值：与浏览器 WebKit 的实现一致（牛顿迭代 + 二分兜底）。
  @override
  double transform(double t) {
    if (t <= 0) {
      return 0;
    }
    if (t >= 1) {
      return 1;
    }
    // 线性曲线直接返回，省掉迭代。
    if (_close(x1, y1) && _close(x2, y2)) {
      return t;
    }
    return _sampleYForX(t);
  }

  static bool _close(double a, double b) => (a - b).abs() < 1e-7;

  static const int _newtonIterations = 8;
  static const double _newtonEpsilon = 1e-7;
  static const int _bisectIterations = 32;

  double _sampleCurveX(double t) {
    // B(t) = 3(1-t)^2 t x1 + 3(1-t) t^2 x2 + t^3
    final double inv = 1 - t;
    return 3 * inv * inv * t * x1 + 3 * inv * t * t * x2 + t * t * t;
  }

  double _sampleCurveY(double t) {
    final double inv = 1 - t;
    return 3 * inv * inv * t * y1 + 3 * inv * t * t * y2 + t * t * t;
  }

  double _sampleCurveDerivativeX(double t) {
    final double inv = 1 - t;
    return 3 * inv * inv * x1 + 6 * inv * t * (x2 - x1) + 3 * t * t * (1 - x2);
  }

  double _sampleYForX(double x) {
    // 牛顿迭代反解参数 t。
    double t = x;
    for (int i = 0; i < _newtonIterations; i++) {
      final double x2t = _sampleCurveX(t) - x;
      if (x2t.abs() < _newtonEpsilon) {
        return _sampleCurveY(t);
      }
      final double d = _sampleCurveDerivativeX(t);
      if (d.abs() < 1e-6) {
        break;
      }
      t -= x2t / d;
    }
    // 二分兜底：曲线在 x 方向单调，收敛稳定。
    double lo = 0;
    double hi = 1;
    t = x;
    for (int i = 0; i < _bisectIterations; i++) {
      final double value = _sampleCurveX(t);
      if ((value - x).abs() < _newtonEpsilon) {
        break;
      }
      if (value < x) {
        lo = t;
      } else {
        hi = t;
      }
      t = (lo + hi) / 2;
    }
    return _sampleCurveY(t);
  }

  @override
  String toCss() =>
      'cubic-bezier(${_num(x1)}, ${_num(y1)}, ${_num(x2)}, ${_num(y2)})';
}

/// steps() 的跳跃点。
enum StepsJump {
  /// jump-start / start：第一帧就跳到 1/n。
  start,

  /// jump-end / end：最后一帧才跳到 1（CSS 默认）。
  end,

  /// jump-none：n 段但不跳变，两端都取到 0 与 1。
  none,

  /// jump-both：两端各多一次跳变。
  both,
}

/// 阶梯缓动。
class StepsEasing extends CssEasing {
  const StepsEasing(this.count, [this.jump = StepsJump.end]);

  /// 阶梯数（至少 1）。
  final int count;

  /// 跳跃点。
  final StepsJump jump;

  @override
  double transform(double t) {
    if (count <= 0) {
      return t;
    }
    final double clamped = t.clamp(0.0, 1.0);
    switch (jump) {
      case StepsJump.start:
        // jump-start：t=0 时立刻跳到第一档 1/n（不是 0）。与 CSS 的
        // 「current step = floor(t*n) + 1，钳到 n」同一口径。
        return ((clamped * count).floor() + 1).clamp(1, count) / count;
      case StepsJump.end:
        return (clamped * count).floor() / count;
      case StepsJump.none:
        if (count == 1) {
          return clamped;
        }
        // jump-none 有 n 段但只有 n-1 个跳点：末段要钳在 1（否则 t=1 会算出 n/(n-1)）。
        final int step = (clamped * count).floor().clamp(0, count - 1);
        return step / (count - 1);
      case StepsJump.both:
        return ((clamped * count).floor() + 1) / (count + 1);
    }
  }

  @override
  String toCss() {
    final String suffix = switch (jump) {
      StepsJump.start => 'start',
      StepsJump.end => 'end',
      StepsJump.none => 'jump-none',
      StepsJump.both => 'jump-both',
    };
    return 'steps($count, $suffix)';
  }
}

/// 折线缓动：linear(0, 0.5 50%, 1) 的断点形式。
class LinearStopsEasing extends CssEasing {
  const LinearStopsEasing(this.stops);

  /// 断点 (进度, 位置)，按位置升序、首尾为 0 与 1。
  final List<(double, double)> stops;

  @override
  double transform(double t) {
    if (stops.isEmpty) {
      return t;
    }
    if (t <= stops.first.$2) {
      return stops.first.$1;
    }
    if (t >= stops.last.$2) {
      return stops.last.$1;
    }
    for (int i = 1; i < stops.length; i++) {
      final (double v1, double p1) = stops[i];
      if (t > p1) {
        continue;
      }
      final (double v0, double p0) = stops[i - 1];
      final double span = p1 - p0;
      if (span <= 0) {
        return v1;
      }
      return v0 + (v1 - v0) * (t - p0) / span;
    }
    return stops.last.$1;
  }

  @override
  String toCss() {
    final List<String> parts = <String>[
      for (final (double value, double position) in stops)
        '${_num(value)} ${_num(position * 100)}%',
    ];
    return 'linear(${parts.join(', ')})';
  }
}

/// 常用关键字。
const CssEasing ease = CubicBezierEasing(0.25, 0.1, 0.25, 1);
const CssEasing easeIn = CubicBezierEasing(0.42, 0, 1, 1);
const CssEasing easeOut = CubicBezierEasing(0, 0, 0.58, 1);
const CssEasing easeInOut = CubicBezierEasing(0.42, 0, 0.58, 1);
const CssEasing linear = LinearEasing();

/// 解析缓动函数；无法识别的返回 [ease]（CSS 的无效值回退语义）。
CssEasing parseEasing(String? raw) {
  final String text = (raw ?? '').trim().toLowerCase();
  if (text.isEmpty) {
    return ease;
  }
  switch (text) {
    case 'linear':
      return linear;
    case 'ease':
      return ease;
    case 'ease-in':
      return easeIn;
    case 'ease-out':
      return easeOut;
    case 'ease-in-out':
      return easeInOut;
    case 'step-start':
      return const StepsEasing(1, StepsJump.start);
    case 'step-end':
      return const StepsEasing(1, StepsJump.end);
  }
  final RegExpMatch? bezier =
      RegExp(r'^cubic-bezier\(([^)]*)\)$').firstMatch(text);
  if (bezier != null) {
    final List<double> values = _numbers(bezier.group(1)!);
    if (values.length == 4) {
      return CubicBezierEasing(values[0], values[1], values[2], values[3]);
    }
    return ease;
  }
  final RegExpMatch? steps = RegExp(r'^steps\(([^)]*)\)$').firstMatch(text);
  if (steps != null) {
    final List<String> parts =
        steps.group(1)!.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    final int count = parts.isEmpty ? 1 : (int.tryParse(parts.first) ?? 1);
    StepsJump jump = StepsJump.end;
    if (parts.length > 1) {
      switch (parts[1]) {
        case 'start':
        case 'jump-start':
          jump = StepsJump.start;
        case 'end':
        case 'jump-end':
          jump = StepsJump.end;
        case 'jump-none':
          jump = StepsJump.none;
        case 'jump-both':
          jump = StepsJump.both;
      }
    }
    return StepsEasing(count < 1 ? 1 : count, jump);
  }
  final RegExpMatch? linearStops =
      RegExp(r'^linear\(([^)]*)\)$').firstMatch(text);
  if (linearStops != null) {
    final List<(double, double)> stops = <(double, double)>[];
    final List<String> parts = linearStops.group(1)!.split(',');
    for (int i = 0; i < parts.length; i++) {
      final List<String> tokens =
          parts[i].trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
      if (tokens.isEmpty) {
        continue;
      }
      final double? value = double.tryParse(tokens[0]);
      if (value == null) {
        continue;
      }
      double position = parts.isEmpty ? 0 : i / math.max(1, parts.length - 1);
      if (tokens.length > 1) {
        final String positionText = tokens[1];
        if (positionText.endsWith('%')) {
          position = (double.tryParse(positionText.substring(0, positionText.length - 1)) ?? 0) / 100;
        } else {
          position = double.tryParse(positionText) ?? position;
        }
      }
      stops.add((value, position.clamp(0.0, 1.0)));
    }
    if (stops.isEmpty) {
      return linear;
    }
    stops.sort((a, b) => a.$2.compareTo(b.$2));
    return LinearStopsEasing(stops);
  }
  return ease;
}

/// 解析一串数字（cubic-bezier 的参数）。
List<double> _numbers(String text) => <double>[
      for (final String part in text.split(','))
        if (double.tryParse(part.trim()) != null) double.parse(part.trim()),
    ];

/// 数值转 CSS 文本（去掉多余的小数位）。
String _num(double value) {
  if (value == value.roundToDouble()) {
    return value.toInt().toString();
  }
  return value.toStringAsFixed(4).replaceFirst(RegExp(r'0+$'), '');
}
