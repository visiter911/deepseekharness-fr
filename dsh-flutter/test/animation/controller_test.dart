/// 动画控制器（tick 驱动）与渲染层消费的单测。
///
/// 引擎是纯 Dart 的，所以这里直接「拨时钟」验证进度；渲染层用 widget 测试
/// 验证 Ticker 真的在走、且终态与静态渲染一致。
library;

import 'package:dsh_flutter/animation/controller.dart';
import 'package:dsh_flutter/animation/easing.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/render/widget_builder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

CssStyleSheet _sheet(String css) => CssParser(css).parse();

void main() {
  group('过渡状态机', () {
    test('目标值变化后按 duration 逐步插值', () {
      final CssStyleSheet styleSheet = _sheet('');
      final engine = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> from = <String, String>{
        'opacity': '0',
        'transition': 'opacity 100ms linear',
      };
      final Map<String, String> first = engine.update('n1', from);
      expect(first['opacity'], '0');

      const Map<String, String> to = <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear',
      };
      engine.update('n1', to);
      engine.advance(const Duration(milliseconds: 50));
      final Map<String, String> mid = engine.update('n1', to);
      expect(double.parse(mid['opacity']!), closeTo(0.5, 1e-3));
      engine.advance(const Duration(milliseconds: 60));
      final Map<String, String> done = engine.update('n1', to);
      expect(done['opacity'], '1');
      expect(engine.isAnimating, isFalse);
    });

    test('没有 transition 声明时立即跳变', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''));
      engine.update('n', const <String, String>{'opacity': '0'});
      final Map<String, String> next =
          engine.update('n', const <String, String>{'opacity': '1'});
      expect(next['opacity'], '1');
      expect(engine.isAnimating, isFalse);
    });

    test('delay 期间保持旧值', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''));
      engine.update('n', const <String, String>{
        'opacity': '0',
        'transition': 'opacity 100ms linear 50ms',
      });
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear 50ms',
      };
      engine.update('n', target);
      engine.advance(const Duration(milliseconds: 20));
      expect(engine.update('n', target)['opacity'], '0');
      engine.advance(const Duration(milliseconds: 40));
      final double value = double.parse(engine.update('n', target)['opacity']!);
      expect(value, greaterThan(0));
      expect(value, lessThan(1));
    });

    test('缓动生效：ease-in 中段落后于线性', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''));
      engine.update('n', const <String, String>{
        'opacity': '0',
        'transition': 'opacity 100ms ease-in',
      });
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms ease-in',
      };
      engine.update('n', target);
      engine.advance(const Duration(milliseconds: 50));
      final double eased = double.parse(engine.update('n', target)['opacity']!);
      expect(eased, lessThan(0.5));
      expect(eased, greaterThan(0));
    });

    test('prefers-reduced-motion 直接落到终态', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''), reducedMotion: true);
      engine.update('n', const <String, String>{
        'opacity': '0',
        'transition': 'opacity 200ms linear',
      });
      final Map<String, String> next = engine.update('n', const <String, String>{
        'opacity': '1',
        'transition': 'opacity 200ms linear',
      });
      expect(next['opacity'], '1');
      expect(engine.isAnimating, isFalse);
    });
  });

  group('关键帧动画驱动', () {
    final CssStyleSheet styleSheet = _sheet('''
      @keyframes pulse { from { opacity: 0.2 } to { opacity: 1 } }
    ''');

    test('无 transition 时按关键帧逐帧取值', () {
      final engine = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'animation': 'pulse 100ms linear 1',
      };
      engine.update('n', target);
      engine.advance(const Duration(milliseconds: 50));
      expect(double.parse(engine.update('n', target)['opacity']!),
          closeTo(0.6, 1e-3));
      engine.advance(const Duration(milliseconds: 100));
      final Map<String, String> done = engine.update('n', target);
      // fill-mode: none → 结束后回到元素自身的 opacity。
      expect(done['opacity'], '1');
      expect(engine.isAnimating, isFalse);
    });

    test('infinite 动画一直在跑，remaining 为 null', () {
      final engine = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'animation': 'pulse 100ms linear infinite',
      };
      engine.update('n', target);
      engine.advance(const Duration(seconds: 5));
      expect(engine.isAnimating, isTrue);
      expect(engine.remaining, isNull);
    });

    test('after 收敛后 remaining 归零', () {
      final engine = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'animation': 'pulse 100ms linear 1',
      };
      engine.update('n', target);
      expect(engine.remaining, isNotNull);
      engine.advance(const Duration(milliseconds: 150));
      expect(engine.isAnimating, isFalse);
    });
  });

  group('渲染层消费', () {
    testWidgets('有 transition 的节点用 Ticker 逐帧重绘并最终收敛', (WidgetTester tester) async {
      AnimationRuntime.staticOnly = false;
      AnimationRuntime.keyframeSheet = null;
      addTearDown(() {
        AnimationRuntime.staticOnly = false;
        AnimationRuntime.keyframeSheet = null;
      });

      RenderStyle style(String opacity) => RenderStyle(
            backgroundColor: const Color(0xFFFF0000),
            opacity: double.parse(opacity),
            declarations: <String, String>{
              'opacity': opacity,
              'background-color': '#ff0000',
              'transition': 'opacity 100ms linear',
            },
          );

      Widget tree(RenderStyle s) => MaterialApp(
            home: Center(
              child: buildTree(
                RenderNode(
                  id: 1,
                  x: 0,
                  y: 0,
                  width: 100,
                  height: 100,
                  style: s,
                ),
              ),
            ),
          );

      await tester.pumpWidget(tree(style('1')));
      await tester.pump();
      await tester.pumpWidget(tree(style('0')));
      await tester.pump(const Duration(milliseconds: 50));

      final Finder animated = find.byKey(const ValueKey<String>('render-anim-1'));
      expect(animated, findsOneWidget);

      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpWidget(tree(style('0')));
      await tester.pump();

      // 终态：不透明度为 0，与静态渲染一致。
      expect(find.byKey(const ValueKey('render-node-1')), findsOneWidget);
      final Opacity opacity =
          tester.widget<Opacity>(find.byType(Opacity).first);
      expect(opacity.opacity, closeTo(0, 1e-6));
    });

    testWidgets('@keyframes 动画按 tick 改变不透明度', (WidgetTester tester) async {
      AnimationRuntime.staticOnly = false;
      AnimationRuntime.keyframeSheet = _sheet('''
        @keyframes fade-in { from { opacity: 0 } to { opacity: 1 } }
      ''');
      addTearDown(() {
        AnimationRuntime.staticOnly = false;
        AnimationRuntime.keyframeSheet = null;
      });

      final RenderStyle style = RenderStyle(
        backgroundColor: const Color(0xFF00FF00),
        opacity: 1,
        declarations: <String, String>{
          'opacity': '1',
          'background-color': '#00ff00',
          'animation': 'fade-in 1000ms linear 1',
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: buildTree(
              RenderNode(id: 2, x: 0, y: 0, width: 50, height: 50, style: style),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('render-anim-2')), findsOneWidget);

      // opacity == 1 时渲染层不会套 Opacity 包装（省一次合成），按 1 处理。
      double opacityNow() {
        final Finder wrappers = find.byType(Opacity);
        if (wrappers.evaluate().isEmpty) {
          return 1;
        }
        return tester.widget<Opacity>(wrappers.first).opacity;
      }

      final double atStart = opacityNow();
      await tester.pump(const Duration(milliseconds: 500));
      final double atHalf = opacityNow();
      await tester.pump(const Duration(milliseconds: 900));
      final double atEnd = opacityNow();

      // from{opacity:0} → to{opacity:1}：逐帧上升，终态为 1。
      expect(atStart, lessThan(0.5));
      expect(atHalf, greaterThan(atStart));
      expect(atEnd, closeTo(1, 1e-6));
    });

    testWidgets('staticOnly 时不包动画层，直接静态渲染', (WidgetTester tester) async {
      AnimationRuntime.staticOnly = true;
      addTearDown(() => AnimationRuntime.staticOnly = false);
      final RenderStyle style = RenderStyle(
        backgroundColor: const Color(0xFF0000FF),
        declarations: <String, String>{
          'opacity': '1',
          'transition': 'opacity 100ms linear',
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: buildTree(
              RenderNode(id: 3, x: 0, y: 0, width: 20, height: 20, style: style),
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey<String>('render-anim-3')), findsNothing);
      expect(find.byKey(const ValueKey('render-node-3')), findsOneWidget);
    });
  });

  group('缓动映射', () {
    test('timingFunction 文本能映射成函数', () {
      expect(parseEasing('linear').transform(0.5), 0.5);
      expect(parseEasing('ease-in-out').transform(0), 0);
    });
  });
}
