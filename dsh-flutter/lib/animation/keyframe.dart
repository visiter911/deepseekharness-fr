/// 关键帧动画：按时间求某个属性（或整份样式）在当前帧的值。
///
/// 纯 Dart、不依赖 Flutter。
///
/// 覆盖的 CSS Animations 1 语义：
///  - 帧选择器：`from`（= 0%）、`to`（= 100%）、百分比；逗号列表（`80%, 100%`）
///    共享同一份声明；`-webkit-` 前缀的 @keyframes 由 parser 归一化掉前缀。
///  - 逐属性插值：每个属性只用**自己出现过的帧**做区间（与浏览器一致：
///    opacity 只在 0%/100% 有值时按 0%→100% 插值，不会被无关的 50% 帧切开）。
///  - 帧级 timing-function：关键帧声明里的 animation-timing-function 覆盖
///    该帧到下一帧这一段。
///  - 时间参数：duration / delay / iteration-count（含 infinite）/
///    direction（normal / reverse / alternate / alternate-reverse）/
///    fill-mode（none / forwards / backwards / both）/ play-state（paused）。
///  - 缺省端点的填充：只在中间帧出现的属性，按 CSS 的规则用 0%/100%
///    的「计算值」补齐 —— 这里没有元素基线样式，所以补的是 null（该帧
///    不改这个属性），由调用方决定是否回退到元素自身样式。
///
/// 不支持：
///  - animation-composition / 多动画同名叠加（按声明顺序取第一个匹配的关键帧集）；
///  - view transitions、scroll-driven 的 animation-timeline；
///  - @keyframes 里的 CSS 变量（由层叠层在 @keyframes 解析阶段已展开不了，
///    见 parser.dart 的说明）。
library;

import '../css/parser.dart';
import '../css/style.dart';
import '../css/value.dart';
import 'easing.dart';
import 'transition.dart';

/// 一个解析后的关键帧：偏移（0..1）+ 声明 + 帧级缓动。
class KeyframeStep {
  const KeyframeStep({
    required this.offset,
    required this.declarations,
    this.timingFunction,
  });

  /// 在时间轴上的位置（0..1）。
  final double offset;

  /// 该帧的声明（属性名 → CSS 文本）。
  final Map<String, String> declarations;

  /// animation-timing-function 原文；null 表示用动画自己的。
  final String? timingFunction;

  /// 把帧选择器文本拆成偏移列表（复用 parser 的实现，保证两层口径一致）。
  ///
  /// 支持 `from` / `to` / `50%` / `80%, 100%`；无法解析的片段被跳过。
  static List<double> parseOffsets(String selector) =>
      parseKeyframeOffsets(selector);

  /// 把 parser 产出的帧展开成带偏移的步骤（逗号列表会展开成多步）。
  static List<KeyframeStep> expand(List<CssKeyframeFrame> frames) {
    final List<KeyframeStep> out = <KeyframeStep>[];
    for (final CssKeyframeFrame frame in frames) {
      final String? timing = frame.declarations['animation-timing-function'];
      final Map<String, String> declarations = <String, String>{};
      frame.declarations.forEach((String key, String value) {
        if (key != 'animation-timing-function') {
          declarations[key] = value;
        }
      });
      for (final double offset in parseOffsets(frame.selector)) {
        out.add(KeyframeStep(
          offset: offset,
          declarations: declarations,
          timingFunction: timing,
        ));
      }
    }
    out.sort((KeyframeStep a, KeyframeStep b) => a.offset.compareTo(b.offset));
    return out;
  }
}

/// 一个属性的取值轨道：偏移升序的 (offset, 值, 该段缓动)。
class KeyframeTrack {
  KeyframeTrack(this.property, this.stops);

  /// 属性名。
  final String property;

  /// (偏移, 值, 该段起始帧的 timing-function)。
  final List<(double, String, String?)> stops;

  /// 在进度 [progress]（0..1，已按 direction 处理）处取值。
  ///
  /// 返回 null 表示该属性在这一段没有定义（调用方回退到元素自身样式）。
  double? valueAt(double progress, ValueContext ctx) {
    final String? css = cssAt(progress, ctx);
    if (css == null) {
      return null;
    }
    return double.tryParse(css.trim()) ??
        CssDimension.parse(css)?.pxOrNull(ctx, percentBase: 0);
  }

  /// 在进度 [progress] 处的 CSS 文本。
  String? cssAt(double progress, ValueContext ctx) {
    if (stops.isEmpty) {
      return null;
    }
    if (progress <= stops.first.$1) {
      return stops.first.$2;
    }
    if (progress >= stops.last.$1) {
      return stops.last.$2;
    }
    for (int i = 1; i < stops.length; i++) {
      final (double offset, String value, String? _) = stops[i];
      if (progress > offset) {
        continue;
      }
      // 帧级 animation-timing-function 作用于「从该帧到下一帧」，所以这一段的
      // 缓动取**起始帧**（stops[i-1]）上的声明，而不是结束帧的。
      final (double previousOffset, String previousValue, String? timing) =
          stops[i - 1];
      final double span = offset - previousOffset;
      if (span <= 0) {
        return value;
      }
      final double local = (progress - previousOffset) / span;
      final double eased = timing == null
          ? local
          : parseEasing(timing).transform(local).clamp(0.0, 1.0);
      return lerpCssValue(property, previousValue, value, eased);
    }
    return stops.last.$2;
  }
}

/// 一个 @keyframes 的求值器：按进度算整份属性补丁。
class KeyframeAnimation {
  KeyframeAnimation.fromFrames(List<CssKeyframeFrame> frames)
      : steps = KeyframeStep.expand(frames),
        _tracks = _buildTracks(KeyframeStep.expand(frames));

  /// 带偏移的步骤（按偏移升序）。
  final List<KeyframeStep> steps;

  /// 属性轨道。
  final Map<String, KeyframeTrack> _tracks;

  /// 按名字从样式表取；没有对应 @keyframes 时返回 null。
  static KeyframeAnimation? named(CssStyleSheet sheet, String name) {
    final CssKeyframes? keyframes = sheet.keyframesNamed(name);
    if (keyframes == null) {
      return null;
    }
    return KeyframeAnimation.fromFrames(keyframes.frames);
  }

  static Map<String, KeyframeTrack> _buildTracks(List<KeyframeStep> steps) {
    final Map<String, List<(double, String, String?)>> grouped =
        <String, List<(double, String, String?)>>{};
    for (final KeyframeStep step in steps) {
      step.declarations.forEach((String property, String value) {
        grouped.putIfAbsent(property, () => <(double, String, String?)>[])
            .add((step.offset, value, step.timingFunction));
      });
    }
    final Map<String, KeyframeTrack> tracks = <String, KeyframeTrack>{};
    grouped.forEach((String property, List<(double, String, String?)> stops) {
      stops.sort(((double, String, String?) a, (double, String, String?) b) =>
          a.$1.compareTo(b.$1));
      tracks[property] = KeyframeTrack(property, stops);
    });
    return tracks;
  }

  /// 该动画涉及的全部属性。
  Set<String> get properties => _tracks.keys.toSet();

  /// 在给定进度（0..1）处的属性补丁（值已按 CSS 规则插值）。
  Map<String, String> patchAt(double progress, ValueContext ctx) {
    final double clamped = progress.clamp(0.0, 1.0);
    final Map<String, String> patch = <String, String>{};
    _tracks.forEach((String property, KeyframeTrack track) {
      final String? value = track.cssAt(clamped, ctx);
      if (value != null) {
        patch[property] = value;
      }
    });
    return patch;
  }
}

/// 动画的一个时间点求值结果。
class AnimationSample {
  const AnimationSample({
    required this.progress,
    required this.active,
    required this.finished,
    required this.patch,
  });

  /// 归一化进度（已按 direction 处理，0..1）。
  final double progress;

  /// 当前是否处于「需要应用动画值」的区间（含 fill-mode 的影响）。
  final bool active;

  /// 是否已播完（含正向填充）。
  final bool finished;

  /// 该时刻的属性补丁；空表示不改样式。
  final Map<String, String> patch;

  @override
  String toString() =>
      'AnimationSample(progress: ${progress.toStringAsFixed(3)}, '
      'active: $active, finished: $finished, ${patch.length} props)';
}

/// 按 elapsed（自动画开始的时间）求值。
///
/// [easingFor] 把 timing-function 文本映射成缓动函数，缺省用 [parseEasing]。
AnimationSample sampleAnimation({
  required CssAnimation animation,
  required KeyframeAnimation? keyframes,
  required Duration elapsed,
  ValueContext context = const ValueContext(),
  CssEasing? easing,
}) {
  final CssEasing curve = easing ?? parseEasing(animation.timingFunction);
  final int delayMs = animation.delay.inMilliseconds;
  final int elapsedMs = elapsed.inMilliseconds;
  final int durationMs = animation.duration.inMilliseconds;

  Map<String, String> patchAtProgress(double progress) {
    if (keyframes == null) {
      return const <String, String>{};
    }
    return keyframes.patchAt(progress, context);
  }

  // 延迟期间：backwards / both 先用第一帧。
  if (elapsedMs < delayMs) {
    final bool hold = animation.fillMode == CssFillMode.backwards ||
        animation.fillMode == CssFillMode.both;
    return AnimationSample(
      progress: 0,
      active: hold,
      finished: false,
      patch: hold ? patchAtProgress(_directionProgress(0, animation)) : const <String, String>{},
    );
  }

  final int activeMs = elapsedMs - delayMs;
  final int totalMs = durationMs <= 0 ? 0 : durationMs;
  final double iteration = animation.iterationCount;

  if (totalMs <= 0) {
    // 时长为 0：直接落到最后一帧。
    final bool hold = animation.fillMode != CssFillMode.none;
    return AnimationSample(
      progress: 1,
      active: hold,
      finished: true,
      patch: hold ? patchAtProgress(_directionProgress(1, animation)) : const <String, String>{},
    );
  }

  final double rawIterations = activeMs / totalMs;
  final bool finished = iteration.isFinite && rawIterations >= iteration;

  if (finished && animation.fillMode != CssFillMode.forwards &&
      animation.fillMode != CssFillMode.both) {
    return const AnimationSample(
      progress: 1,
      active: false,
      finished: true,
      patch: <String, String>{},
    );
  }

  double iterationIndex;
  double local;
  if (finished) {
    // 填充：停在最后一轮的最后。
    iterationIndex = (iteration - 1).clamp(0, double.infinity);
    local = 1;
  } else {
    iterationIndex = rawIterations.floorToDouble();
    local = rawIterations - iterationIndex;
  }
  final double eased = curve.transform(local).clamp(0.0, 1.0);
  final double directed = _directionProgressFor(eased, animation, iterationIndex);
  return AnimationSample(
    progress: directed,
    active: true,
    finished: finished,
    patch: patchAtProgress(directed),
  );
}

double _directionProgress(double progress, CssAnimation animation) =>
    _directionProgressFor(progress, animation, 0);

/// 按 direction 把单轮内进度映射到「播放进度」。
double _directionProgressFor(
  double progress,
  CssAnimation animation,
  double iterationIndex,
) {
  final bool even = iterationIndex.round().isEven;
  switch (animation.direction) {
    case CssAnimationDirection.normal:
      return progress;
    case CssAnimationDirection.reverse:
      return 1 - progress;
    case CssAnimationDirection.alternate:
      return even ? progress : 1 - progress;
    case CssAnimationDirection.alternateReverse:
      return even ? 1 - progress : progress;
  }
}

/// 该动画是否应该被 tick 驱动（无限循环或还没结束）。
bool animationNeedsTicks(CssAnimation animation) =>
    !animation.isPaused && animation.duration > Duration.zero;

/// 一批动画里最长的时长（用于宿主决定 ticker 上限；infinite 时返回 null）。
Duration? longestFiniteDuration(Iterable<CssAnimation> animations) {
  Duration? longest;
  for (final CssAnimation animation in animations) {
    if (animation.isInfinite || animation.isPaused) {
      continue;
    }
    final Duration total = animation.delay + animation.duration;
    if (longest == null || total > longest) {
      longest = total;
    }
  }
  return longest;
}
