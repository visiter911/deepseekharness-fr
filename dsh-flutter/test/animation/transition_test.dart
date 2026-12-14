/// transition 插值与动画值求值的单测（纯 Dart，不依赖 Flutter）。
library;

import 'package:dsh_flutter/animation/keyframe.dart';
import 'package:dsh_flutter/animation/transition.dart';
import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:test/test.dart';

CssStyleSheet sheet(String css) => CssParser(css).parse();

void main() {
  group('transition 解析', () {
    test('单条：属性 + 时长 + 曲线 + 延迟', () {
      final CssStyleSheet s = sheet('.a { transition: opacity 200ms ease-in 50ms; }');
      final style = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      expect(style.transitions.length, 1);
      final CssTransition t = style.transitions.single;
      expect(t.property, 'opacity');
      expect(t.duration, const Duration(milliseconds: 200));
      expect(t.delay, const Duration(milliseconds: 50));
      expect(t.timingFunction, 'ease-in');
    });

    test('多属性逗号列表', () {
      final CssStyleSheet s = sheet(
        '.a { transition: background-color 120ms ease, border-color 120ms ease; }',
      );
      final style = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      expect(style.transitions.map((t) => t.property).toList(),
          <String>['background-color', 'border-color']);
    });

    test('省略属性名时为 all；transition: none 为空', () {
      final CssStyleSheet s = sheet('.a { transition: 100ms linear; } .b { transition: none; }');
      final a = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      expect(a.transitions.single.property, 'all');
      expect(a.transitions.single.isAll, isTrue);
      final b = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'b'}),
        media: MediaContext.fromViewport(800, 600),
      );
      expect(b.transitions, isEmpty);
    });

    test('var() 里的时长/曲线能展开', () {
      final CssStyleSheet s = sheet(
        ':root { --ds-ease-in-out: cubic-bezier(0.4, 0, 0.2, 1); --d: 0.2s; }'
        '.a { transition: transform var(--d) var(--ds-ease-in-out); }',
      );
      final style = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      expect(style.transitions.single.duration, const Duration(milliseconds: 200));
      expect(style.transitions.single.timingFunction, 'cubic-bezier(0.4, 0, 0.2, 1)');
    });
  });

  group('animation 解析', () {
    test('名字 + 时长 + 曲线 + infinite', () {
      final CssStyleSheet s = sheet('.a { animation: spin 1s linear infinite; }');
      final style = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      final CssAnimation a = style.animations.single;
      expect(a.name, 'spin');
      expect(a.duration, const Duration(seconds: 1));
      expect(a.timingFunction, 'linear');
      expect(a.iterationCount.isInfinite, isTrue);
    });

    test('direction + fill-mode + 多轮', () {
      final CssStyleSheet s = sheet(
        '.a { animation: file-card-progress 1.2s ease-in-out infinite alternate both; }',
      );
      final style = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      final CssAnimation a = style.animations.single;
      expect(a.direction, CssAnimationDirection.alternate);
      expect(a.fillMode, CssFillMode.both);
    });

    test('animation: none 为空', () {
      final CssStyleSheet s = sheet('.a { animation: none; }');
      final style = computeStyle(
        sheet: s,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(800, 600),
      );
      expect(style.animations, isEmpty);
    });
  });

  group('关键帧取值', () {
    final CssStyleSheet s = sheet('''
      @keyframes fade {
        from { opacity: 0; }
        to { opacity: 1; }
      }
      @keyframes slide {
        0% { transform: translateX(0px); }
        50% { transform: translateX(10px); }
        100% { transform: translateX(20px); }
      }
      @keyframes blink {
        0%, 50% { visibility: visible; }
        80%, 100% { visibility: hidden; }
      }
    ''');

    test('from/to 的百分比偏移', () {
      final frame = s.keyframesNamed('fade')!.frames.first;
      expect(frame.offsets, <double>[0]);
      expect(s.keyframesNamed('fade')!.frames.last.offsets, <double>[1]);
    });

    test('逗号列表解析成多个偏移', () {
      final step = KeyframeStep.expand(s.keyframesNamed('blink')!.frames);
      expect(step.map((KeyframeStep e) => e.offset).toList(),
          <double>[0, 0.5, 0.8, 1]);
    });

    test('按进度在关键帧之间插值', () {
      final KeyframeAnimation animation =
          KeyframeAnimation.named(s, 'slide')!;
      expect(animation.patchAt(0.25, const ValueContext())['transform'],
          'translateX(5px)');
      expect(animation.patchAt(0.75, const ValueContext())['transform'],
          'translateX(15px)');
    });

    test('属性只用自己出现过的帧做插值', () {
      final CssStyleSheet local = sheet('''
        @keyframes both {
          0% { opacity: 0; }
          50% { transform: translateX(4px); }
          100% { opacity: 1; }
        }
      ''');
      final KeyframeAnimation animation = KeyframeAnimation.named(local, 'both')!;
      // opacity 只有 0% 与 100%：50% 处应为 0.5（而不是被 50% 帧切断）。
      expect(animation.patchAt(0.5, const ValueContext())['opacity'], '0.5');
    });

    test('找不到同名 @keyframes 时返回 null', () {
      expect(KeyframeAnimation.named(s, 'nope'), isNull);
    });
  });

  group('时间参数求值', () {
    final CssStyleSheet s = sheet('''
      @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
    ''');
    final KeyframeAnimation kf = KeyframeAnimation.named(s, 'fade')!;

    CssAnimation animation({
      CssAnimationDirection direction = CssAnimationDirection.normal,
      CssFillMode fill = CssFillMode.none,
      double iterations = 1,
      Duration delay = Duration.zero,
    }) =>
        CssAnimation(
          name: 'fade',
          duration: const Duration(milliseconds: 100),
          timingFunction: 'linear',
          direction: direction,
          fillMode: fill,
          iterationCount: iterations,
          delay: delay,
        );

    test('中途按线性插值', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 50),
      );
      expect(sample.active, isTrue);
      expect(sample.progress, closeTo(0.5, 1e-9));
      expect(sample.patch['opacity'], '0.5');
    });

    test('delay 期间 fill-mode: none 不产出补丁', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(delay: const Duration(milliseconds: 50)),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 10),
      );
      expect(sample.active, isFalse);
      expect(sample.patch, isEmpty);
    });

    test('delay 期间 fill-mode: backwards 用第一帧', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(
          delay: const Duration(milliseconds: 50),
          fill: CssFillMode.backwards,
        ),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 10),
      );
      expect(sample.active, isTrue);
      expect(sample.patch['opacity'], '0');
    });

    test('结束后 fill-mode: forwards 保持末帧', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(fill: CssFillMode.forwards),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 200),
      );
      expect(sample.finished, isTrue);
      expect(sample.active, isTrue);
      expect(sample.patch['opacity'], '1');
    });

    test('结束后 fill-mode: none 不再产出补丁', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 200),
      );
      expect(sample.finished, isTrue);
      expect(sample.patch, isEmpty);
    });

    test('direction: reverse 从 100% 往 0% 走', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(direction: CssAnimationDirection.reverse),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 25),
      );
      expect(sample.progress, closeTo(0.75, 1e-9));
    });

    test('direction: alternate 第二轮反向', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(
          direction: CssAnimationDirection.alternate,
          iterations: 2,
        ),
        keyframes: kf,
        elapsed: const Duration(milliseconds: 125), // 第 2 轮 25ms
      );
      expect(sample.progress, closeTo(0.75, 1e-9));
    });

    test('无限循环永远不 finished', () {
      final AnimationSample sample = sampleAnimation(
        animation: animation(iterations: double.infinity),
        keyframes: kf,
        elapsed: const Duration(seconds: 30),
      );
      expect(sample.finished, isFalse);
      expect(sample.active, isTrue);
    });
  });

  group('插值工具', () {
    test('颜色按 ARGB 线性插值', () {
      expect(lerpCssValue('background-color', '#000000', '#ffffff', 0.5),
          '#808080');
    });

    test('长度同单位插值', () {
      expect(lerpCssValue('padding-top', '0px', '10px', 0.25), '2.5px');
    });

    test('opacity 数值插值', () {
      expect(lerpCssValue('opacity', '0', '1', 0.4), '0.4');
    });

    test('transform 逐函数插值', () {
      expect(
        lerpCssValue('transform', 'scale(0.5)', 'scale(1)', 0.5),
        'scale(0.75)',
      );
    });

    test('不可插值属性离散切换', () {
      expect(lerpCssValue('background-image', 'url(a)', 'url(b)', 0.25), 'url(a)');
      expect(lerpCssValue('background-image', 'url(a)', 'url(b)', 0.75), 'url(b)');
    });
  });
}
