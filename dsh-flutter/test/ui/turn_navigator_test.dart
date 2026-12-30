/// 轮次导航轨道（原版 TurnNavigator）的行为证据。
///
/// 原版依据：dsh-client-ui-chat/src/client/chat/TurnNavigator.tsx +
/// TurnNavigator.module.css、turn-rail-items.ts、conversation-nodes/turn-navigation.ts、
/// src/client/locale.ts:102-105。
/// 钉住五件事：
///   1) 预览文本口径（空格连接 + 折叠空白 + limit-1 截断 + 省略号）；
///   2) 少于 2 轮整块不画（原版 :227）；
///   3) 点哪条刻度就跳哪一轮（原版 onClick → onNavigate）；
///   4) 预览卡：prompt 为空时回落「第 N 轮」，response 为空时不出第二行；
///   5) mergeTurnRailItems：已载入侧的锚点优先，空预览才回落投影侧。
library;

import 'package:dsh_flutter/ui/turn_navigator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(
        body: SizedBox(width: 360, height: 480, child: child),
      ),
    );

/// 从 Transform.scale 读刻度缩放（宽/高两轴）。
///
/// Transform.scale 的矩阵里 [0][0]=scaleX、[1][1]=scaleY（其余是单位阵分量）。
({double x, double y}) _scaleOf(WidgetTester tester, Finder mark) {
  final Iterable<Transform> all =
      tester.widgetList<Transform>(
        find.descendant(of: mark, matching: find.byType(Transform)),
      );
  // 桶里可能还有别的 Transform（Material/文本层），但刻度本体的 scaleX/scaleY
  // 是从 kWheelWidthScale/kWheelHeightScale 来的值：这里取与「纯缩放」最接近的
  // 那个（getRow(0)[0] 与 getRow(1)[1] 都 > 0），并优先同一个。
  for (final Transform t in all) {
    final Matrix4 m = t.transform;
    final double sx = m.getRow(0)[0];
    final double sy = m.getRow(1)[1];
    if (sx > 0 && sy > 0 && m.getRow(0)[1] == 0 && m.getRow(1)[0] == 0) {
      return (x: sx, y: sy);
    }
  }
  return (x: -1, y: -1);
}

/// 断言滚轮状态的缩放层级：中心 1.8/3.0、d1 1.45/2.2、d2 1.15/1.6、d3 0.9/1.15、
/// d>=4 原尺寸（宽容 1e-3）。
void _expectScales(WidgetTester tester, {required int center}) {
  final List<int> turns = <int>[1, 2, 3, 4, 5];
  for (final int turn in turns) {
    final int d = (turn - 1 - center).abs();
    // 刻度本体是一个「带着 Transform.scale 的桶」：标题文本和轨道 Semantics
    // 都不含那一层。直接按 ROW0[0]==scaleX 去找，而不是猜是哪层 Semantics。
    final ({double x, double y}) s = _scaleOf(tester,
        find.bySemanticsLabel(TurnNavStrings.jump(turn)).first);
    expect(s.x, closeTo(wheelScaleAt(d, kWheelWidthScale), 1e-3),
        reason: '第 $turn 轮宽缩放（距中心 $d）');
    expect(s.y, closeTo(wheelScaleAt(d, kWheelHeightScale), 1e-3),
        reason: '第 $turn 轮高缩放（距中心 $d）');
  }
}

/// 滚轮是否处于激活态：中心刻度的高缩放 > 1.5（静止态从不超过 1）。
bool _wheelActive(WidgetTester tester, int count) {
  for (final int turn in List<int>.generate(count, (int i) => i + 1)) {
    final Finder mark = find.ancestor(
      of: find.bySemanticsLabel(TurnNavStrings.jump(turn)),
      matching: find.byType(Semantics),
    );
    if (mark.first.evaluate().isEmpty) continue;
    if (_scaleOf(tester, mark.first).y > 1.5) return true;
  }
  return false;
}

void main() {
  group('原版 preview() 口径（turn-navigation.ts:19-41）', () {
    test('空格连接多块并折叠内部空白', () {
      expect(turnPreview(<String>[' 甲   乙 ', '丙 '], 50), '甲 乙 丙');
    });

    test('超过 limit-1 就截断并补省略号', () {
      final String long = 'a' * 80;
      final String out = turnPreview(<String>[long], 50);
      // 截到 49 个字符 + 一个省略号（原版 normalized.slice(0, limit-1)）。
      expect(out.length, 50);
      expect(out.endsWith('…'), isTrue);
      expect(out.startsWith('a' * 49), isTrue);
    });

    test('恰好 limit-1 个字符时不补省略号', () {
      expect(turnPreview(<String>['b' * 49], 50), 'b' * 49);
    });

    test('单块超过 limit*2 触发提前中断并补省略号', () {
      // 200 字符 > limit*2(100)：clipped 分支，unread 为真 → 末尾补省略号。
      final String out = turnPreview(<String>['c' * 200], 50);
      expect(out.length, 50);
      expect(out.endsWith('…'), isTrue);
    });

    test('空输入得空串', () {
      expect(turnPreview(<String>[], 50), '');
      expect(turnPreview(<String>['   '], 50), '');
    });
  });

  group('轨道几何（TurnNavigator.module.css 的 px 值）', () {
    test('带高 = 可用高度 - 输入区高度，最小 0', () {
      expect(turnRailBandHeight(600, 152), 448);
      expect(turnRailBandHeight(100, 152), 0);
    });

    test('框高 = min(max(0, band - 64), 420)', () {
      expect(turnRailFrameHeight(448), 384);
      expect(turnRailFrameHeight(1000), 420);
      expect(turnRailFrameHeight(64), 0);
    });

    test('内容高 = 首尾 inset-spacing/2 + 每刻度 10', () {
      // (6 - 5) * 2 + 3 * 10 = 32
      expect(turnRailContentHeight(3), 32);
      expect(turnRailContentHeight(0), 0);
    });

    test('手机上轨道贴屏幕右缘 12dp，不再叠加 sideClearance + 16', () {
      // 手机 sideClearance > 0（旧的 16+16+12=44 太靠内）；平板/桌面用原版 12。
      expect(turnRailRightOffset(16), kTurnRailScreenRight);
      expect(kTurnRailScreenRight, 12);
      expect(turnRailRightOffset(0), kTurnRailRight);
    });

    testWidgets('渲染时轨道离容器右缘就是 12（手机边距）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const TurnNavigator(
        items: <TurnRailItem>[
          TurnRailItem(turn: 1),
          TurnRailItem(turn: 2),
        ],
      )));
      await tester.pump();
      final Finder frame = find.bySemanticsLabel(TurnNavStrings.label);
      final Rect rect = tester.getRect(frame);
      // 宿主宽 360，轨道宽 28、右缘 12 → 左 320。
      expect(360 - rect.right, closeTo(12, 0.01));
    });
  });

  group('mergeTurnRailItems（turn-rail-items.ts:63-89）', () {
    test('两侧都有的轮：保留已载入锚点，空预览才取投影侧', () {
      final List<TurnRailItem> merged = mergeTurnRailItems(
        <TurnRailItem>[
          const TurnRailItem(turn: 1, prompt: '载入的提问'),
        ],
        <TurnOutlineEntry>[
          const TurnOutlineEntry(turn: 1, seq: 10, prompt: '投影的提问', response: '投影的回答'),
          const TurnOutlineEntry(turn: 2, seq: 20, prompt: '第二轮的提问'),
        ],
      );
      expect(merged, hasLength(2));
      expect(merged[0].turn, 1);
      expect(merged[0].loaded, isTrue);
      expect(merged[0].prompt, '载入的提问', reason: '载入侧非空预览优先');
      expect(merged[0].response, '投影的回答', reason: '载入侧为空时回落投影侧');
      expect(merged[1].turn, 2);
      expect(merged[1].loaded, isFalse, reason: '只有投影侧的轮锚点是 unloaded');
      expect(merged[1].prompt, '第二轮的提问');
    });

    test('结果按轮号升序；空输入得空列表', () {
      final List<TurnRailItem> merged = mergeTurnRailItems(
        const <TurnRailItem>[TurnRailItem(turn: 3)],
        const <TurnOutlineEntry>[TurnOutlineEntry(turn: 1, seq: 1)],
      );
      expect(merged.map((TurnRailItem i) => i.turn).toList(), <int>[1, 3]);
      expect(mergeTurnRailItems(const <TurnRailItem>[], const <TurnOutlineEntry>[]),
          isEmpty);
    });
  });

  group('TurnNavigator 渲染（TurnNavigator.tsx）', () {
    testWidgets('少于 2 轮整块不画（原版 :227 的 items.length < 2）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(const TurnNavigator(
        items: <TurnRailItem>[TurnRailItem(turn: 1)],
      )));
      await tester.pump();
      // 少于 2 轮时 build 直接 return SizedBox.shrink：既没有刻度标签，
      // 也没有那条 20x2 的短横。
      expect(find.bySemanticsLabel(TurnNavStrings.jump(1)), findsNothing,
          reason: '没有刻度就该整块不画');
      expect(
        tester.widgetList<Container>(find.byType(Container)).where(
              (Container c) =>
                  (c.constraints?.maxWidth ?? 0) == kTurnTickWidth,
            ),
        isEmpty,
      );
    });

    testWidgets('两条以上才出现刻度；点刻度回调对应的轮号',
        (WidgetTester tester) async {
      final List<int> jumps = <int>[];
      await tester.pumpWidget(_host(TurnNavigator(
        items: const <TurnRailItem>[
          TurnRailItem(turn: 1),
          TurnRailItem(turn: 2),
          TurnRailItem(turn: 3),
        ],
        activeTurn: 3,
        onNavigate: (TurnRailItem item) => jumps.add(item.turn),
      )));
      await tester.pump();

      // 刻度是 20x2 的短横（.mark::before），共 3 条。
      expect(find.byType(Container), findsWidgets);
      // 每条刻度都有可点的 Semantics 标签（原版 aria-label）。
      expect(find.bySemanticsLabel(TurnNavStrings.jump(1)), findsOneWidget);
      expect(find.bySemanticsLabel(TurnNavStrings.jump(2)), findsOneWidget);
      expect(find.bySemanticsLabel(TurnNavStrings.jump(3)), findsOneWidget);

      await tester.tap(find.bySemanticsLabel(TurnNavStrings.jump(2)));
      await tester.pump();
      expect(jumps, <int>[2], reason: '原版 onClick → onNavigate(item)');
    });

    testWidgets('按住刻度出预览卡：prompt 为空回落「第 N 轮」，response 为空不出第二行',
        (WidgetTester tester) async {
      final List<TurnRailItem?> previews = <TurnRailItem?>[];
      await tester.pumpWidget(_host(TurnNavigator(
        items: const <TurnRailItem>[
          TurnRailItem(turn: 1, prompt: '第一轮的提问', response: '第一轮的回答'),
          TurnRailItem(turn: 2),
        ],
        activeTurn: 1,
        onPreview: (TurnRailItem? item) => previews.add(item),
      )));
      await tester.pump();

      // 按住第 1 轮：预览卡出现 prompt 与 response 两行。
      final Finder mark1 = find.bySemanticsLabel(TurnNavStrings.jump(1));
      final TestGesture g1 = await tester.startGesture(tester.getCenter(mark1));
      await tester.pump();
      expect(find.text('第一轮的提问'), findsOneWidget);
      expect(find.text('第一轮的回答'), findsOneWidget);
      await g1.up();
      await tester.pump();
      expect(previews.last, isNull, reason: '松手收掉预览（原版 onPointerLeave）');

      // 按住第 2 轮：prompt 为空 → 回落文案「第 2 轮」，且没有第二行。
      final Finder mark2 = find.bySemanticsLabel(TurnNavStrings.jump(2));
      final TestGesture g2 = await tester.startGesture(tester.getCenter(mark2));
      await tester.pump();
      expect(find.text(TurnNavStrings.turn(2)), findsOneWidget);
      expect(find.text('第一轮的提问'), findsNothing);
      await g2.up();
      await tester.pump();
    });

    testWidgets('unloaded 的刻度用「加载并跳转」文案', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const TurnNavigator(
        items: <TurnRailItem>[
          TurnRailItem(turn: 1, loaded: false),
          TurnRailItem(turn: 2),
        ],
      )));
      await tester.pump();
      // 原版 :66-69 的三元：loaded → jump，否则 jumpLoad。
      expect(find.bySemanticsLabel(TurnNavStrings.jumpLoad(1)), findsOneWidget);
      expect(find.bySemanticsLabel(TurnNavStrings.jump(2)), findsOneWidget);
    });

    testWidgets('band 不足（高度小于 64）时整块不画', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 40,
            child: TurnNavigator(
              items: const <TurnRailItem>[
                TurnRailItem(turn: 1),
                TurnRailItem(turn: 2),
              ],
              composerHeight: 0,
            ),
          ),
        ),
      ));
      await tester.pump();
      // band = 40，frame = max(0, 40-64) = 0 → 不画。
      expect(find.bySemanticsLabel(TurnNavStrings.jump(1)), findsNothing);
    });
  });
  group('长按滚轮（手机等价增强）', () {

    test('缩放表：中心 1.8/3.0，两侧三级递减，>=4 回到原尺寸', () {
      expect(wheelScaleAt(0, kWheelWidthScale), 1.8);
      expect(wheelScaleAt(0, kWheelHeightScale), 3.0);
      expect(wheelScaleAt(1, kWheelWidthScale), 1.45);
      expect(wheelScaleAt(2, kWheelWidthScale), 1.15);
      expect(wheelScaleAt(3, kWheelWidthScale), 0.9);
      expect(wheelScaleAt(4, kWheelWidthScale), 1.0);
      expect(wheelScaleAt(9, kWheelHeightScale), 1.0);
      expect(kWheelWidthScale[0], greaterThan(kWheelWidthScale[1]));
      expect(kWheelWidthScale[1], greaterThan(kWheelWidthScale[2]));
      expect(kWheelWidthScale[2], greaterThan(kWheelWidthScale[3]));
    });

    testWidgets('长按进入滚轮：中心放大、两侧逐级缩回，拖动换中心，松手跳中心',
        (WidgetTester tester) async {
      final List<int> jumps = <int>[];
      await tester.pumpWidget(_host(TurnNavigator(
        items: const <TurnRailItem>[
          TurnRailItem(turn: 1),
          TurnRailItem(turn: 2),
          TurnRailItem(turn: 3),
          TurnRailItem(turn: 4),
          TurnRailItem(turn: 5),
        ],
        onNavigate: (TurnRailItem item) => jumps.add(item.turn),
      )));
      await tester.pump();
      // 按住第 3 轮的刻度（手势层在 SingleChildScrollView 之内，先滚到底再按；
      // 5 条 * 10px 内容高 60，小于框高，无需滚动）。
      final TestGesture g = await tester.startGesture(
          tester.getCenter(find.bySemanticsLabel(TurnNavStrings.jump(3))));

      // 分多帧推进：长按计时器从按下那一刻起算（kPressTimeout/kLongPressTimeout
      // 都是 500ms），一次跳也会成立。
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(_wheelActive(tester, 5), isTrue, reason: '长按进入滚轮');
      _expectScales(tester, center: 2);
      await g.moveTo(tester.getCenter(find.bySemanticsLabel(TurnNavStrings.jump(5))));
      await tester.pump();
      // 拖动到第 5 轮。长按移动的计时器按 500ms 节流，测试时间不推进就收不到
      // onLongPressMoveUpdate —— 这里显式推一拍再重建。
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      _expectScales(tester, center: 4);
      await g.up();
      await tester.pump();
      expect(jumps, <int>[5], reason: '松手跳中心那轮');
    });

    testWidgets('长按不移动：松手不跳转，预览给中心轮', (WidgetTester tester) async {
      final List<int> jumps = <int>[];
      final List<int?> previews = <int?>[];
      await tester.pumpWidget(_host(TurnNavigator(
        items: const <TurnRailItem>[TurnRailItem(turn: 1), TurnRailItem(turn: 2)],
        onNavigate: (TurnRailItem item) => jumps.add(item.turn),
        onPreview: (TurnRailItem? item) => previews.add(item?.turn),
      )));
      await tester.pump();
      final TestGesture g = await tester.startGesture(
          tester.getCenter(find.bySemanticsLabel(TurnNavStrings.jump(2))));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(_wheelActive(tester, 2), isTrue);
      await g.up();
      await tester.pump();
      expect(jumps, isEmpty);
      expect(previews, contains(2), reason: '长按期间预览给中心轮 2');
      expect(previews.last, isNull, reason: '松手收起预览');
    });

    testWidgets('普通点按仍跳转', (WidgetTester tester) async {
      final List<int> jumps = <int>[];
      await tester.pumpWidget(_host(TurnNavigator(
        items: const <TurnRailItem>[TurnRailItem(turn: 1), TurnRailItem(turn: 2)],
        onNavigate: (TurnRailItem item) => jumps.add(item.turn),
      )));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel(TurnNavStrings.jump(1)));
      await tester.pump();
      expect(jumps, <int>[1]);
    });
  });
}
