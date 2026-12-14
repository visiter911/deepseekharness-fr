/// 缓动函数单测：关键字 / cubic-bezier / steps / linear(...) 的端点与中点行为。
library;

import 'package:dsh_flutter/animation/easing.dart';
import 'package:test/test.dart';

void main() {
  group('关键字', () {
    test('linear 恒等', () {
      expect(linear.transform(0), 0);
      expect(linear.transform(0.25), 0.25);
      expect(linear.transform(1), 1);
    });

    test('ease 系列端点正确、中点单调', () {
      for (final CssEasing curve in <CssEasing>[ease, easeIn, easeOut, easeInOut]) {
        expect(curve.transform(0), closeTo(0, 1e-6));
        expect(curve.transform(1), closeTo(1, 1e-6));
        final double half = curve.transform(0.5);
        expect(half, greaterThan(0));
        expect(half, lessThan(1));
      }
    });

    test('ease-in 起步比 linear 慢，ease-out 起步比 linear 快', () {
      expect(easeIn.transform(0.25), lessThan(0.25));
      expect(easeOut.transform(0.25), greaterThan(0.25));
    });

    test('parseEasing 认关键字与别名', () {
      expect(parseEasing('linear'), isA<LinearEasing>());
      expect(parseEasing('ease-in-out'), same(easeInOut));
      expect(parseEasing('EASE-OUT '), same(easeOut));
      // 无效值按 CSS 回退到 ease。
      expect(parseEasing('wobble'), same(ease));
      expect(parseEasing(null), same(ease));
    });
  });

  group('cubic-bezier', () {
    test('解析四个控制点', () {
      final CssEasing curve = parseEasing('cubic-bezier(0.4, 0, 0.2, 1)');
      expect(curve, isA<CubicBezierEasing>());
      expect(curve.toCss(), 'cubic-bezier(0.4, 0, 0.2, 1)');
    });

    test('对称曲线在中点取 0.5', () {
      const curve = CubicBezierEasing(0.42, 0, 0.58, 1);
      expect(curve.transform(0.5), closeTo(0.5, 1e-3));
    });

    test('退化为 linear 的贝塞尔与线性一致', () {
      const curve = CubicBezierEasing(0.25, 0.25, 0.75, 0.75);
      expect(curve.transform(0.3), closeTo(0.3, 1e-6));
    });

    test('过冲曲线（y2 > 1）能在中段超过 1', () {
      const curve = CubicBezierEasing(0.2, 0.8, 0.2, 1.6);
      expect(curve.transform(0.8), greaterThan(1));
    });

    test('参数不足时回退 ease', () {
      expect(parseEasing('cubic-bezier(0.4, 0)'), same(ease));
    });
  });

  group('steps', () {
    test('step-end 只在整点跳变', () {
      final CssEasing steps = parseEasing('steps(4, end)');
      expect(steps.transform(0), 0);
      expect(steps.transform(0.1), 0);
      expect(steps.transform(0.25), 0.25);
      expect(steps.transform(0.9), 0.75);
      expect(steps.transform(1), 1);
    });

    test('step-start 在段首就跳', () {
      final CssEasing steps = parseEasing('steps(4, start)');
      expect(steps.transform(0), 0);
      expect(steps.transform(0.01), 0.25);
      expect(steps.transform(0.26), 0.5);
    });

    test('jump-none 两端都取到 0 与 1', () {
      final CssEasing steps = parseEasing('steps(3, jump-none)');
      expect(steps.transform(0), 0);
      expect(steps.transform(0.5), closeTo(0.5, 1e-9));
      expect(steps.transform(1), 1);
    });

    test('step-start / step-end 关键字', () {
      expect(parseEasing('step-end').transform(0.5), 0);
      expect(parseEasing('step-start').transform(0.5), 1);
    });
  });

  group('linear() 断点', () {
    test('三段折线按断点线性插值', () {
      final CssEasing curve = parseEasing('linear(0, 0.5 50%, 1)');
      expect(curve.transform(0), 0);
      expect(curve.transform(0.25), closeTo(0.25, 1e-6));
      expect(curve.transform(0.5), closeTo(0.5, 1e-6));
      expect(curve.transform(0.75), closeTo(0.75, 1e-6));
      expect(curve.transform(1), 1);
    });
  });
}
