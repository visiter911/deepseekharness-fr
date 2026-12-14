/// 动画驱动：接收 elapsed（毫秒），输出该时刻应渲染的**声明补丁**。
///
/// 纯 Dart、不依赖 Flutter Widget：宿主（lib/ui/plugin_host_view.dart）用自己的
/// ticker 每帧调用 [StyleAnimationEngine.update]，把返回的声明补丁交给 lib/render
/// 转成 Flutter 样式。这样单测里可以「手动拨时间」，不需要 widget 测试环境。
///
/// 契约：
///  - [StyleAnimationEngine.update] 是**幂等**的：同一份目标声明重复调用不会重启
///    动画；目标声明变了才按 transition 的时长/延迟/曲线重新起一段过渡。
///  - 没有 transition 声明的属性立即跳变；有 animation 的元素逐帧重算。
///  - 动画优先级高于过渡（与 CSS 一致：animation 覆盖 transition 的同一属性）。
library;

import '../css/parser.dart';
import '../css/style.dart';
import '../css/value.dart';
import 'easing.dart';
import 'keyframe.dart';
import 'transition.dart';

/// 一段正在进行的过渡（某个长属性）。
class ActiveTransition {
  ActiveTransition({
    required this.property,
    required this.from,
    required this.to,
    required this.spec,
    required this.startedAt,
  });

  /// 长属性名。
  final String property;

  /// 起点值（过渡开始时该属性的声明值）；null 表示当时没有这个属性。
  final String? from;

  /// 终点值。
  final String? to;

  /// 过渡声明（时长/延迟/曲线）。
  final CssTransition spec;

  /// 起始时刻（引擎内部时钟）。
  final Duration startedAt;

  /// 在 [now] 时的归一化进度（0..1，已按缓动）。
  double progressAt(Duration now) {
    final int elapsedMs = (now - startedAt).inMilliseconds;
    final int delayMs = spec.delay.inMilliseconds;
    final int durationMs = spec.duration.inMilliseconds;
    if (elapsedMs < delayMs) {
      return 0;
    }
    if (durationMs <= 0) {
      return 1;
    }
    final double raw = (elapsedMs - delayMs) / durationMs;
    return parseEasing(spec.timingFunction).transform(raw.clamp(0.0, 1.0)).clamp(0.0, 1.0);
  }

  /// 是否已经结束（含延迟）。
  bool finishedAt(Duration now) {
    final int total = spec.delay.inMilliseconds + spec.duration.inMilliseconds;
    return (now - startedAt).inMilliseconds >= total;
  }

  /// 当前值（CSS 文本）；两端都空时返回 null。
  String? valueAt(Duration now) =>
      lerpCssValue(property, from, to, progressAt(now));
}

/// 一个关键帧动画的运行实例。
class RunningAnimation {
  RunningAnimation({
    required this.spec,
    required this.keyframes,
    required this.startedAt,
  });

  /// 动画声明。
  final CssAnimation spec;

  /// 关键帧求值器（样式表里找不到同名 @keyframes 时为 null）。
  final KeyframeAnimation? keyframes;

  /// 起始时刻（引擎内部时钟）。
  final Duration startedAt;

  /// 是否已经播完（无限循环永远 false）。
  bool finishedAt(Duration now) {
    if (spec.isInfinite) {
      return false;
    }
    final int total = spec.delay.inMilliseconds +
        (spec.duration.inMilliseconds * spec.iterationCount).round();
    return (now - startedAt).inMilliseconds >= total;
  }
}

/// 单个元素的动画状态机。
class ElementAnimationState {
  ElementAnimationState({required this.target});

  /// 目标声明（层叠层算出来的「静止」值）。
  Map<String, String> target;

  /// 正在进行的过渡。
  final List<ActiveTransition> transitions = <ActiveTransition>[];

  /// 正在播放的动画。
  final List<RunningAnimation> animations = <RunningAnimation>[];

  /// 该元素是否有未完成的工作（宿主据此决定是否继续 tick）。
  bool get isAnimating => transitions.isNotEmpty || animations.isNotEmpty;
}

/// 样式动画引擎：所有元素的过渡/关键帧动画都由它统一驱动。
class StyleAnimationEngine {
  StyleAnimationEngine({
    this.sheet,
    this.reducedMotion = false,
  });

  /// 样式表（用于按名字查 @keyframes）；为 null 时动画退化为不生效。
  CssStyleSheet? sheet;

  /// 用户是否要求减少动效（prefers-reduced-motion: reduce）：
  /// 为 true 时直接跳到终态，不产生任何中间帧。
  bool reducedMotion;

  /// 引擎内部时钟：从 0 开始，只随 [advance] 前进。
  Duration _now = Duration.zero;

  /// 当前时刻。
  Duration get now => _now;

  final Map<Object, ElementAnimationState> _states =
      <Object, ElementAnimationState>{};

  /// 引擎是否还有活要干（有未完成的过渡或动画）。
  bool get isAnimating => _states.values.any((s) => s.isAnimating);

  /// 还有多久能全部收敛；有无限循环动画时返回 null。
  Duration? get remaining {
    if (!isAnimating) {
      return Duration.zero;
    }
    Duration? longest = Duration.zero;
    for (final ElementAnimationState state in _states.values) {
      for (final ActiveTransition transition in state.transitions) {
        final Duration total = transition.spec.delay + transition.spec.duration;
        final Duration done = _now - transition.startedAt;
        final Duration left = total - done;
        if (left > (longest ?? Duration.zero)) {
          longest = left;
        }
      }
      for (final RunningAnimation animation in state.animations) {
        if (animation.spec.isInfinite) {
          return null;
        }
        final Duration total = animation.spec.delay +
            animation.spec.duration * animation.spec.iterationCount;
        final Duration left = total - (_now - animation.startedAt);
        if (left > (longest ?? Duration.zero)) {
          longest = left;
        }
      }
    }
    return longest;
  }

  /// 推进时钟。
  void advance(Duration delta) {
    if (delta <= Duration.zero) {
      return;
    }
    _now += delta;
    _prune();
  }

  /// 直接把时钟拨到某个时刻（测试用）。
  void setTime(Duration now) {
    _now = now;
    _prune();
  }

  /// 丢弃某个元素的状态。
  void forget(Object key) => _states.remove(key);

  /// 清空全部状态（换插件或重挂载时用）。
  void reset() => _states.clear();

  void _prune() {
    for (final ElementAnimationState state in _states.values) {
      state.transitions.removeWhere((t) => t.finishedAt(_now));
      state.animations.removeWhere((a) => a.finishedAt(_now));
    }
  }

  /// 取得（或初始化）某元素的状态。
  ElementAnimationState stateFor(Object key, Map<String, String> target) {
    final ElementAnimationState? existing = _states[key];
    if (existing != null) {
      return existing;
    }
    final ElementAnimationState created = ElementAnimationState(target: target);
    _states[key] = created;
    _startAnimations(created, target);
    return created;
  }

  /// 更新目标声明并返回该时刻的**渲染声明**（目标 + 过渡/动画补丁）。
  ///
  /// 这是宿主唯一需要调用的入口：每帧带上新的目标声明调用一次即可。
  Map<String, String> update(Object key, Map<String, String> target) {
    final ElementAnimationState state = stateFor(key, target);
    if (!_sameDeclarations(state.target, target)) {
      _retarget(state, target);
      state.target = target;
    }
    final Map<String, String> rendered = <String, String>{...target};
    for (final ActiveTransition transition in state.transitions) {
      final String? value = transition.valueAt(_now);
      if (value != null) {
        rendered[transition.property] = value;
      }
    }
    for (final RunningAnimation animation in state.animations) {
      final AnimationSample sample = sampleAnimation(
        animation: animation.spec,
        keyframes: animation.keyframes,
        elapsed: _now - animation.startedAt,
        context: const ValueContext(),
      );
      if (sample.active) {
        sample.patch.forEach((String property, String value) {
          rendered[property] = value;
        });
      } else if (sample.finished &&
          (animation.spec.fillMode == CssFillMode.forwards ||
              animation.spec.fillMode == CssFillMode.both)) {
        // 结束后由 fill-mode 保持末帧：sample 已给出 active=false，
        // 这里补一次末帧值（stop 在 active 判定之外）。
        final AnimationSample last = sampleAnimation(
          animation: animation.spec,
          keyframes: animation.keyframes,
          elapsed: animation.spec.delay + animation.spec.duration,
          context: const ValueContext(),
        );
        last.patch.forEach((String property, String value) {
          rendered[property] = value;
        });
      }
    }
    return rendered;
  }

  /// 便捷入口：直接对计算样式求值，返回插值后的计算样式。
  ComputedStyle updateStyle(Object key, ComputedStyle target) {
    final Map<String, String> rendered = update(key, target.declarations);
    return applyDeclarationPatch(
      target,
      <String, String>{
        for (final MapEntry<String, String> entry in rendered.entries)
          if (target.declarations[entry.key] != entry.value) entry.key: entry.value,
      },
    );
  }

  bool _sameDeclarations(Map<String, String> a, Map<String, String> b) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (final MapEntry<String, String> entry in a.entries) {
      if (b[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  /// 目标声明变了：有 transition 的属性起一段过渡，其余直接跳变。
  void _retarget(ElementAnimationState state, Map<String, String> target) {
    _restartAnimations(state, target);
    if (reducedMotion) {
      state.transitions.clear();
      return;
    }
    final Map<String, CssTransition> byProperty = <String, CssTransition>{};
    for (final CssTransition spec in parseTransitions(target['transition'])) {
      byProperty[spec.property] = spec;
    }
    final CssTransition? all = byProperty['all'];
    if (byProperty.isEmpty) {
      return;
    }
    final Map<String, ActiveTransition> latest = <String, ActiveTransition>{
      for (final ActiveTransition transition in state.transitions)
        transition.property: transition,
    };
    for (final MapEntry<String, String> entry in target.entries) {
      final String property = entry.key;
      if (property == 'transition' || property == 'animation') {
        continue;
      }
      final String? before = state.target[property];
      if (before == entry.value) {
        continue;
      }
      final CssTransition? spec = byProperty[property] ??
          (all == null
              ? null
              : CssTransition(
                  property: property,
                  duration: all.duration,
                  timingFunction: all.timingFunction,
                  delay: all.delay,
                ));
      if (spec == null || spec.duration <= Duration.zero || !isInterpolableProperty(property)) {
        continue;
      }
      latest[property] = ActiveTransition(
        property: property,
        from: before,
        to: entry.value,
        spec: spec,
        startedAt: _now,
      );
    }
    state.transitions
      ..clear()
      ..addAll(latest.values);
  }

  /// 动画集合变化时重建运行实例：name + duration + iteration 相同的沿用旧起点。
  void _startAnimations(ElementAnimationState state, Map<String, String> target) {
    final List<CssAnimation> specs = parseAnimations(target['animation']);
    final List<RunningAnimation> next = <RunningAnimation>[];
    for (final CssAnimation spec in specs) {
      RunningAnimation? existing;
      for (final RunningAnimation running in state.animations) {
        if (running.spec.name == spec.name &&
            running.spec.duration == spec.duration &&
            running.spec.iterationCount == spec.iterationCount) {
          existing = running;
          break;
        }
      }
      next.add(
        existing ??
            RunningAnimation(
              spec: spec,
              keyframes: sheet == null
                  ? null
                  : KeyframeAnimation.named(sheet!, spec.name),
              startedAt: _now,
            ),
      );
    }
    state.animations
      ..clear()
      ..addAll(reducedMotion ? const <RunningAnimation>[] : next);
  }

  void _restartAnimations(ElementAnimationState state, Map<String, String> target) {
    final String oldSpec = state.target['animation'] ?? '';
    final String newSpec = target['animation'] ?? '';
    if (oldSpec != newSpec) {
      _startAnimations(state, target);
    }
  }
}
