/// 动画控制器（tick 驱动）与渲染层消费的单测。
///
/// 引擎是纯 Dart 的，所以这里直接「拨时钟」验证进度；渲染层用 widget 测试
/// 验证 Ticker 真的在走、且终态与静态渲染一致。
library;

import 'package:dsh_flutter/animation/controller.dart';
import 'package:dsh_flutter/animation/easing.dart';
import 'package:dsh_flutter/animation/keyframe.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/css/value.dart';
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

  group('审计 #59：animation-fill-mode forwards / both 的末帧', () {
    final CssStyleSheet styleSheet = _sheet('''
      @keyframes fade-out { from { opacity: 1 } to { opacity: 0 } }
    ''');

    test('forwards 播完后保留末帧，不会在下一次 tick 被摘掉', () {
      final engine = StyleAnimationEngine(sheet: styleSheet);
      // 元素自身的 opacity 是 1；动画把它带到 0 并保持。
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'animation': 'fade-out 100ms linear 1 forwards',
      };
      engine.update('a', target);
      engine.advance(const Duration(milliseconds: 50));
      expect(double.parse(engine.update('a', target)['opacity']!), closeTo(0.5, 1e-3));
      // 越过 duration：这一 tick 内 advance() 先 prune。
      engine.advance(const Duration(milliseconds: 60));
      expect(engine.update('a', target)['opacity'], '0');
      // 再推几帧：held 末帧必须仍在（审计 #59 的核心回归）。
      engine.advance(const Duration(milliseconds: 100));
      expect(engine.update('a', target)['opacity'], '0');
      engine.advance(const Duration(milliseconds: 500));
      expect(engine.update('a', target)['opacity'], '0');
      // 已经收敛：不再需要 tick 驱动。
      expect(engine.isAnimating, isFalse);
      expect(engine.remaining, Duration.zero);
    });

    test('both 同样保留末帧（fill-mode: none 则回到基础样式）', () {
      final both = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> withBoth = <String, String>{
        'opacity': '1',
        'animation': 'fade-out 100ms linear 1 both',
      };
      both.update('b', withBoth);
      both.advance(const Duration(milliseconds: 200));
      expect(both.update('b', withBoth)['opacity'], '0');
      both.advance(const Duration(milliseconds: 100));
      expect(both.update('b', withBoth)['opacity'], '0');

      final none = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> withNone = <String, String>{
        'opacity': '1',
        'animation': 'fade-out 100ms linear 1',
      };
      none.update('c', withNone);
      none.advance(const Duration(milliseconds: 200));
      expect(none.update('c', withNone)['opacity'], '1', reason: 'fill-mode: none 播完回基础值');
    });

    test('目标声明里的 animation 变了：held 末帧让位给新动画', () {
      final engine = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> first = <String, String>{
        'opacity': '1',
        'animation': 'fade-out 100ms linear 1 forwards',
      };
      engine.update('d', first);
      engine.advance(const Duration(milliseconds: 200));
      expect(engine.update('d', first)['opacity'], '0');
      // 换一个动画（同名同参数以外的变化会重建运行实例）。
      const Map<String, String> second = <String, String>{
        'opacity': '1',
        'animation': 'fade-out 300ms linear 1 forwards',
      };
      final Map<String, String> switched = engine.update('d', second);
      expect(double.parse(switched['opacity']!), greaterThan(0),
          reason: '新动画从第一帧开始，不再沿用旧 held 末帧');
      expect(engine.isAnimating, isTrue);
    });

    test('短时长为 0 的 forwards 动画也保留末帧', () {
      final engine = StyleAnimationEngine(sheet: styleSheet);
      const Map<String, String> target = <String, String>{
        'opacity': '1',
        'animation': 'fade-out 0ms linear 1 forwards',
      };
      engine.update('e', target);
      expect(engine.update('e', target)['opacity'], '0');
      engine.advance(const Duration(milliseconds: 10));
      expect(engine.update('e', target)['opacity'], '0');
    });
  });

  group('审计 #60：过渡中途改目标从当前插值起算', () {
    test('hover 半程取消：从当前值回退，而不是从未到达的终点起算', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''));
      const Map<String, String> base = <String, String>{
        'opacity': '0',
        'transition': 'opacity 100ms linear',
      };
      const Map<String, String> hover = <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear',
      };
      engine.update('n', base);
      engine.update('n', hover);
      engine.advance(const Duration(milliseconds: 50));
      final double mid = double.parse(engine.update('n', hover)['opacity']!);
      expect(mid, closeTo(0.5, 1e-3));

      // 半程改回基础值：这一刻不能跳到 1（上一次的目标值），而是从 0.5 往下走。
      final Map<String, String> back = engine.update('n', base);
      expect(double.parse(back['opacity']!), closeTo(0.5, 1e-3),
          reason: '改目标的瞬间仍停在当前插值处（连续）');
      // 新过渡的起点在上一次 update 那一刻就定死了（0.5），此后 advance 只推进
      // 时间、不重新起算；25ms/100ms 走完 1/4 → 0.5 - (0.5 - 0) * 0.25 = 0.375。
      engine.advance(const Duration(milliseconds: 25));
      final double quarter = double.parse(engine.update('n', base)['opacity']!);
      expect(quarter, closeTo(0.375, 1e-3), reason: '起点 0.5（current）→ 终点 0');
      engine.advance(const Duration(milliseconds: 90));
      expect(double.parse(engine.update('n', base)['opacity']!), closeTo(0, 1e-3));
    });

    test('中途改到第三个值：起点是当前插值', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''));
      const Map<String, String> t0 = <String, String>{
        'opacity': '0',
        'transition': 'opacity 100ms linear',
      };
      engine.update('m', t0);
      engine.update('m', const <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear',
      });
      engine.advance(const Duration(milliseconds: 30));
      final double at30 = double.parse(engine.update('m', const <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear',
      })['opacity']!);
      expect(at30, closeTo(0.3, 1e-3));
      // 改到 0.2：从 0.3 起算。
      const Map<String, String> third = <String, String>{
        'opacity': '0.2',
        'transition': 'opacity 100ms linear',
      };
      final Map<String, String> now = engine.update('m', third);
      expect(double.parse(now['opacity']!), closeTo(0.3, 1e-3));
      engine.advance(const Duration(milliseconds: 100));
      expect(double.parse(engine.update('m', third)['opacity']!), closeTo(0.2, 1e-6));
    });

    test('上一段过渡已结束（目标未再变）时，新过渡仍从目标值起算', () {
      final engine = StyleAnimationEngine(sheet: _sheet(''));
      const Map<String, String> a = <String, String>{
        'opacity': '0',
        'transition': 'opacity 100ms linear',
      };
      engine.update('k', a);
      engine.update('k', const <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear',
      });
      engine.advance(const Duration(milliseconds: 200));
      expect(engine.update('k', const <String, String>{
        'opacity': '1',
        'transition': 'opacity 100ms linear',
      })['opacity'], '1');
      // 现在再改到 0.5：之前已经走到 1，从 1 起算。
      const Map<String, String> half = <String, String>{
        'opacity': '0.5',
        'transition': 'opacity 100ms linear',
      };
      expect(engine.update('k', half)['opacity'], '1');
      engine.advance(const Duration(milliseconds: 100));
      expect(double.parse(engine.update('k', half)['opacity']!), closeTo(0.5, 1e-6));
    });
  });

  group('审计 #61：关键帧逐帧 timing-function 作用于该帧到下一帧', () {
    final CssStyleSheet sheet2 = _sheet('''
      @keyframes kf { 0% { opacity: 0; animation-timing-function: linear }
                      50% { opacity: 1; animation-timing-function: ease-in }
                      100% { opacity: 0 } }
    ''');

    test('第一段用起始帧（0%）的 linear，而不是终点帧（50%）的 ease-in', () {
      final KeyframeAnimation kf = KeyframeAnimation.named(sheet2, 'kf')!;
      // 进度 0.25：0%→50% 这一段走到一半。linear 应给 0.5。
      final Map<String, String> patch = kf.patchAt(0.25, const ValueContext());
      expect(patch['opacity'], isNotNull);
      expect(double.parse(patch['opacity']!), closeTo(0.5, 1e-6),
          reason: '若取终点帧的 ease-in，这里会小于 0.5');
    });

    test('第二段用 50% 帧自己的 ease-in', () {
      final KeyframeAnimation kf = KeyframeAnimation.named(sheet2, 'kf')!;
      final String mid = kf.patchAt(0.75, const ValueContext())['opacity']!;
      final double v = double.parse(mid);
      // 50%→100% 的 ease-in 在 local=0.5 时约 0.315，插值 1→0 得约 0.685；
      // linear 会得到 0.5。
      expect(v, greaterThan(0.55));
      expect(v, lessThan(0.8));
    });

    test('未声明 timing 的结束帧不会被当成该段缓动', () {
      final CssStyleSheet s = _sheet('''
        @keyframes k2 { from { opacity: 0 } 50% { opacity: 1; animation-timing-function: steps(1, end) }
                        100% { opacity: 0 } }
      ''');
      final KeyframeAnimation kf = KeyframeAnimation.named(s, 'k2')!;
      // 0%→50%：起始帧没有 timing → 线性，0.25 处是 0.5。
      expect(double.parse(kf.patchAt(0.25, const ValueContext())['opacity']!), closeTo(0.5, 1e-6));
      // 50%→100%：起始帧是 steps(1, end) → 整段停在 1，直到终点才跳。
      expect(double.parse(kf.patchAt(0.9, const ValueContext())['opacity']!), closeTo(1, 1e-6));
    });
  });

  group('渲染层消费', () {
    testWidgets('有 transition 的节点用 Ticker 逐帧重绘并最终收敛', (WidgetTester tester) async {
      AnimationRuntime.staticOnly = false;
      addTearDown(() {
        AnimationRuntime.staticOnly = false;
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
      final CssStyleSheet sheet = _sheet('''
        @keyframes fade-in { from { opacity: 0 } to { opacity: 1 } }
      ''');
      addTearDown(() {
        AnimationRuntime.staticOnly = false;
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
              keyframeSheet: sheet,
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

    testWidgets('两棵树各自的 @keyframes 表互不覆盖（不再用全局静态）',
        (WidgetTester tester) async {
      AnimationRuntime.staticOnly = false;
      addTearDown(() => AnimationRuntime.staticOnly = false);
      // 同名 fade，方向相反：谁用了谁的表，第一帧的 opacity 就能看出来。
      final CssStyleSheet sheetA = _sheet('''
        @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
      ''');
      final CssStyleSheet sheetB = _sheet('''
        @keyframes fade { from { opacity: 1 } to { opacity: 0 } }
      ''');
      RenderStyle animated(int id) => RenderStyle(
            backgroundColor: const Color(0xFF00FF00),
            opacity: 1,
            declarations: <String, String>{
              'opacity': '1',
              'background-color': '#00ff00',
              'animation': 'fade 1000ms linear 1',
            },
          );
      Widget host() => MaterialApp(
            home: Row(
              children: <Widget>[
                KeyedSubtree(
                  key: const ValueKey<String>('tree-a'),
                  child: buildTree(
                    RenderNode(id: 21, x: 0, y: 0, width: 40, height: 40, style: animated(21)),
                    keyframeSheet: sheetA,
                  ),
                ),
                KeyedSubtree(
                  key: const ValueKey<String>('tree-b'),
                  child: buildTree(
                    RenderNode(id: 22, x: 0, y: 0, width: 40, height: 40, style: animated(22)),
                    keyframeSheet: sheetB,
                  ),
                ),
              ],
            ),
          );

      await tester.pumpWidget(host());
      await tester.pump();

      double opacityIn(String key) {
        final Finder wrappers = find.descendant(
          of: find.byKey(ValueKey<String>(key)),
          matching: find.byType(Opacity),
        );
        if (wrappers.evaluate().isEmpty) {
          return 1;
        }
        return tester.widget<Opacity>(wrappers.first).opacity;
      }

      // 起始帧：A 的 fade 从 0 起（有 Opacity 包装），B 从 1 起（不包）。
      // 全局静态被后 build 的 B 覆盖时，A 也会从 1 起 —— 这条就红。
      expect(opacityIn('tree-a'), lessThan(0.5), reason: 'A 应使用自己的 fade-in 表');
      expect(opacityIn('tree-b'), greaterThan(0.5), reason: 'B 应使用自己的 fade-out 表');

      await tester.pump(const Duration(milliseconds: 250));
      // A 向上（~0.25），B 向下（~0.75）—— 两张表各算各的。
      expect(opacityIn('tree-a'), closeTo(0.25, 0.15));
      expect(opacityIn('tree-b'), closeTo(0.75, 0.15));

      await tester.pump(const Duration(milliseconds: 700));
      expect(opacityIn('tree-a'), greaterThan(0.8));
      expect(opacityIn('tree-b'), lessThan(0.2));

      // 再跑完：fill-mode 默认 none，动画结束后回到目标值 1。
      await tester.pump(const Duration(milliseconds: 300));
      expect(opacityIn('tree-a'), closeTo(1, 1e-6));
      expect(opacityIn('tree-b'), closeTo(1, 1e-6));
    });


    testWidgets('动画节点的子树仍拿到同一张 keyframeSheet', (WidgetTester tester) async {
      AnimationRuntime.staticOnly = false;
      addTearDown(() => AnimationRuntime.staticOnly = false);
      final CssStyleSheet sheet = _sheet('''
        @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
      ''');
      // 根节点自己有 transition（会进 _AnimatedNodeBox 的 build 重建路径），
      // 子节点带 animation：重建子树时若漏传表，子节点的 fade 就查不到关键帧。
      final RenderStyle rootStyle = RenderStyle(
        backgroundColor: const Color(0xFF000000),
        opacity: 1,
        declarations: <String, String>{
          'opacity': '1',
          'background-color': '#000000',
          'transition': 'opacity 100ms linear',
        },
      );
      final RenderStyle childStyle = RenderStyle(
        backgroundColor: const Color(0xFF00FF00),
        opacity: 1,
        declarations: <String, String>{
          'opacity': '1',
          'background-color': '#00ff00',
          'animation': 'fade 1000ms linear 1',
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: buildTree(
              RenderNode(
                id: 30,
                x: 0,
                y: 0,
                width: 40,
                height: 40,
                style: rootStyle,
                children: <RenderNode>[
                  RenderNode(id: 31, x: 0, y: 0, width: 20, height: 20, style: childStyle),
                ],
              ),
              keyframeSheet: sheet,
            ),
          ),
        ),
      );
      await tester.pump();
      final Finder childOpacity = find.descendant(
        of: find.byKey(const ValueKey<String>('render-anim-31')),
        matching: find.byType(Opacity),
      );
      expect(childOpacity, findsWidgets, reason: '子节点的 fade 应生效（从 0 起）');
      expect(tester.widget<Opacity>(childOpacity.first).opacity, lessThan(0.5));
    });

    testWidgets('不传 keyframeSheet 时 animation 声明不生效（不再有全局兜底）',
        (WidgetTester tester) async {
      AnimationRuntime.staticOnly = false;
      addTearDown(() => AnimationRuntime.staticOnly = false);
      final RenderStyle style = RenderStyle(
        backgroundColor: const Color(0xFF00FF00),
        opacity: 1,
        declarations: <String, String>{
          'opacity': '1',
          'background-color': '#00ff00',
          'animation': 'fade 1000ms linear 1',
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: buildTree(
              RenderNode(id: 23, x: 0, y: 0, width: 40, height: 40, style: style),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      // 没有表 -> 找不到关键帧，停在目标值（opacity 1，不包 Opacity）。
      expect(find.descendant(
        of: find.byKey(const ValueKey<String>('render-anim-23')),
        matching: find.byType(Opacity),
      ), findsNothing);
    });
  });

  group('缓动映射', () {
    test('timingFunction 文本能映射成函数', () {
      expect(parseEasing('linear').transform(0.5), 0.5);
      expect(parseEasing('ease-in-out').transform(0), 0);
    });
  });
}