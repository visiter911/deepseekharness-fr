/// 上下文用量环的行为证据（对应桌面版 ContextMeter）。
///
/// 钉住的全是原版口径，不是「看起来对」：
///   1. 百分比 = min(100, round(used / window * 100))，取整与封顶
///      （context-occupancy.ts:21）；
///   2. used 优先取 projectedTokens，缺失才退回 pressureTokens（:18）；
///   3. 分子或分母任一缺失 -> ContextOccupancy 为 null -> 组件整块不渲染
///      （ContextMeter.tsx:82 的 if (context === null) return null）；
///   4. 紧凑 token 文案 517 / 12.2K / 517K / 1.2M，整数值不补 .0
///      （ContextMeter.tsx:41-48）；
///   5. 面板按下标照原版：headline 前段 / 百分比 / 后段 / ~已用 / 窗口，
///      以及 breakdown 缺失时整块图例不画（:155）。
library;

import 'package:dsh_flutter/dsh/token_format.dart';
import 'package:dsh_flutter/ui/context_meter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(body: Center(child: child)),
    );

void main() {
  group('ContextOccupancy（百分比口径）', () {
    test('0%：分子为 0 时百分比是 0', () {
      final o = ContextOccupancy.resolve(
        const ContextPressure(pressureTokens: 0, contextWindow: 128000),
      );
      expect(o, isNotNull);
      expect(o!.percent, 0);
      expect(o.usedTokens, 0);
      expect(o.contextWindow, 128000);
    });

    test('恰满：窗口等于已用时是 100%', () {
      final o = ContextOccupancy.resolve(
        const ContextPressure(pressureTokens: 128000, contextWindow: 128000),
      );
      expect(o!.percent, 100);
    });

    test('超窗：超过容量封顶 100%，但已用 token 数照实显示', () {
      final o = ContextOccupancy.resolve(
        const ContextPressure(pressureTokens: 200000, contextWindow: 128000),
      );
      expect(o!.percent, 100, reason: 'Math.min(100, ...) 封顶');
      expect(o.usedTokens, 200000, reason: '分子不跟着封顶，面板要显示真实用量');
    });

    test('取整：0.5% 进位到 1（JS Math.round 半整数向上）', () {
      final o = ContextOccupancy.resolve(
        const ContextPressure(pressureTokens: 1, contextWindow: 200),
      );
      expect(o!.percent, 1);
    });

    test('取整：33.33% 舍成 33、66.67% 进成 67', () {
      expect(
        ContextOccupancy.resolve(
          const ContextPressure(pressureTokens: 1, contextWindow: 3),
        )!.percent,
        33,
      );
      expect(
        ContextOccupancy.resolve(
          const ContextPressure(pressureTokens: 2, contextWindow: 3),
        )!.percent,
        67,
      );
    });

    test('used 优先 projectedTokens，缺失才退回 pressureTokens', () {
      final projected = ContextOccupancy.resolve(
        const ContextPressure(
          pressureTokens: 1000,
          projectedTokens: 5000,
          contextWindow: 10000,
        ),
      );
      expect(projected!.usedTokens, 5000, reason: 'projectedTokens 优先（:18）');
      expect(projected.percent, 50);

      final fallback = ContextOccupancy.resolve(
        const ContextPressure(pressureTokens: 1000, contextWindow: 10000),
      );
      expect(fallback!.usedTokens, 1000);
      expect(fallback.percent, 10);
    });

    test('字段缺失：缺分子 / 缺分母 / 分母为 0 都返回 null（不画假环）', () {
      expect(ContextOccupancy.resolve(null), isNull);
      expect(
        ContextOccupancy.resolve(
          const ContextPressure(contextWindow: 128000),
        ),
        isNull,
        reason: '没有 pressureTokens 也没有 projectedTokens',
      );
      expect(
        ContextOccupancy.resolve(
          const ContextPressure(pressureTokens: 5000),
        ),
        isNull,
        reason: '没有 contextWindow',
      );
      expect(
        ContextOccupancy.resolve(
          const ContextPressure(pressureTokens: 5000, contextWindow: 0),
        ),
        isNull,
        reason: '原版 schema 要求 contextWindow 是正整数（usage-projection.ts:70）',
      );
    });
  });

  group('ContextPressure wire 解析', () {
    test('原版 wire 的三个可选整数字段', () {
      final p = ContextPressure.fromWire(<String, dynamic>{
        'pressureTokens': 1200,
        'projectedTokens': 1800,
        'contextWindow': 128000,
      });
      expect(p.pressureTokens, 1200);
      expect(p.projectedTokens, 1800);
      expect(p.contextWindow, 128000);
      expect(p.hasAny, isTrue);
    });

    test('非整数 / 负数 / 非映射一律当缺失', () {
      final p = ContextPressure.fromWire(<String, dynamic>{
        'pressureTokens': -1,
        'projectedTokens': 1.5,
        'contextWindow': '128000',
      });
      expect(p.pressureTokens, isNull);
      expect(p.projectedTokens, isNull);
      expect(p.contextWindow, isNull);
      expect(ContextPressure.fromWire(null).hasAny, isFalse);
    });

    test('projectedTokens 按原版 wire 公式推导（含 max(0, ...)）', () {
      final grown = ContextPressure.fromPressureState(
        pressureTokens: 1000,
        contextWindow: 10000,
        surfaceTokens: 400,
        sampledSurfaceTokens: 100,
      );
      expect(grown.projectedTokens, 1300);

      // surface 缩了（compaction 遮蔽）：仍锚在 provider 采样上，但不为负。
      final shrunk = ContextPressure.fromPressureState(
        pressureTokens: 1000,
        contextWindow: 10000,
        surfaceTokens: 0,
        sampledSurfaceTokens: 5000,
      );
      expect(shrunk.projectedTokens, 0, reason: 'max(0, ...)（usage-projection.ts:209）');

      // 没采过样就没有 projectedTokens（同 :207-208 的判据）。
      final unsampled = ContextPressure.fromPressureState(
        pressureTokens: 1000,
        contextWindow: 10000,
      );
      expect(unsampled.projectedTokens, isNull);
    });
  });

  group('ContextBreakdown', () {
    test('三价与总和', () {
      const b = ContextBreakdown(
        systemTokens: 1200,
        toolsTokens: 800,
        messageTokens: 5000,
      );
      expect(b.total, 7000);
    });

    test('缺失与全 0 要能区分（面板两分支的依据）', () {
      expect(ContextBreakdown.nullableFromWire(null), isNull);
      final zero = ContextBreakdown.nullableFromWire(<String, dynamic>{});
      expect(zero, isNotNull);
      expect(zero!.total, 0);
    });

    test('缺字段按 0，负数按 0', () {
      final b = ContextBreakdown.fromWire(<String, dynamic>{
        'systemTokens': 100,
        'messageTokens': -5,
      });
      expect(b.systemTokens, 100);
      expect(b.toolsTokens, 0);
      expect(b.messageTokens, 0);
    });
  });

  group('formatContextTokens（紧凑 token 文案）', () {
    test('小于 1000 原样输出', () {
      expect(formatContextTokens(0), '0');
      expect(formatContextTokens(517), '517');
      expect(formatContextTokens(999), '999');
    });

    test('千位：12.2K / 100K / 517K', () {
      expect(formatContextTokens(12200), '12.2K');
      expect(formatContextTokens(100000), '100K');
      expect(formatContextTokens(517000), '517K');
      // 1.0K 的整数部分不补 .0（JS String(1) -> "1"，ContextMeter.tsx:42-44）。
      expect(formatContextTokens(1000), '1K');
    });

    test('百万位：1.2M / 1M，且整数值不补 .0', () {
      expect(formatContextTokens(1200000), '1.2M');
      expect(formatContextTokens(1000000), '1M');
    });

    test('与仓里共用的 formatTokens 口径一致（不抄第二份数字规则）', () {
      // 原版 ContextMeter.tsx:41-48 与 token-format.ts:9-15 是同一份实现，
      // 本移植版的数字规则只有 dsh/token_format.dart 一处。
      for (final int v in <int>[0, 517, 999, 1000, 12200, 100000, 517000, 1200000]) {
        expect(formatContextTokens(v), formatTokens(v));
      }
    });
  });

  group('面板文案切分（context.aria 的占位符）', () {
    test('中文前置词：headline 只有前段「上下文已用」，后段为空', () {
      const texts = ContextMeterTexts.zh;
      expect(texts.ariaFor('45%'), '上下文已用 45%');
      final (before, after) = texts.headlineFor('45%');
      expect(before, '上下文已用');
      expect(after, '', reason: '中文词序是「上下文已用 45%」，读数后面没有词');
    });

    test('英文后置词：headline 只有后段「of context used」，前段为空', () {
      const texts = ContextMeterTexts.en;
      expect(texts.ariaFor('45%'), '45% of context used');
      final (before, after) = texts.headlineFor('45%');
      expect(before, '', reason: '英文词序是「45% of context used」，读数前面没有词');
      expect(after, 'of context used');
    });
  });


  group('contextSegments（组成条分段）', () {
    test('breakdown 缺失 -> 单段 total，颜色退回 label-tertiary', () {
      const Color fallback = Color(0xFF123456);
      final segs = contextSegments(
        percent: 50,
        breakdown: null,
        fallbackColor: fallback,
      );
      expect(segs.length, 1);
      expect(segs.first.$1, 'total');
      expect(segs.first.$2, fallback);
      expect(segs.first.$3, 50.0, reason: '整体长度 = provider 给的 exact percent');
    });

    test('breakdown 全 0 也走单段分支（breakdownTotal === 0，ContextMeter.tsx:96）', () {
      final segs = contextSegments(
        percent: 30,
        breakdown: const ContextBreakdown(),
        fallbackColor: const Color(0xFF123456),
      );
      expect(segs.length, 1);
      expect(segs.first.$1, 'total');
    });

    test('三项按比例切分，且总长仍等于 percent', () {
      final segs = contextSegments(
        percent: 45,
        breakdown: const ContextBreakdown(
          systemTokens: 1200,
          toolsTokens: 800,
          messageTokens: 5000,
        ),
        fallbackColor: const Color(0xFF123456),
      );
      expect(segs.length, 3);
      expect(segs[0].$1, 'systemTokens');
      expect(segs[0].$2, ContextMeterColors.system);
      expect(segs[1].$1, 'toolsTokens');
      expect(segs[2].$1, 'messageTokens');
      // 45% 分成 1200/800/5000（总 7000）：6.0 / 3.6 / 32.1。
      expect(segs[0].$3, closeTo(45 * 1200 / 7000, 1e-9));
      expect(segs[1].$3, closeTo(45 * 800 / 7000, 1e-9));
      expect(segs[2].$3, closeTo(45 * 5000 / 7000, 1e-9));
      expect(
        segs[0].$3 + segs[1].$3 + segs[2].$3,
        closeTo(45, 1e-9),
        reason: '各段宽度是 percent 的比例切分，加起来仍等于 percent',
      );
    });

    test('0% 时不画任何分段（否则会被 .segment 的 min-width 画成实心）', () {
      expect(
        contextSegments(
          percent: 0,
          breakdown: const ContextBreakdown(
            systemTokens: 1200,
            toolsTokens: 800,
            messageTokens: 5000,
          ),
          fallbackColor: const Color(0xFF123456),
        ),
        isEmpty,
      );
      expect(
        contextSegments(
          percent: 0,
          breakdown: null,
          fallbackColor: const Color(0xFF123456),
        ),
        isEmpty,
      );
    });

    test('某一项为 0 时该段被丢掉，其余仍在', () {
      final segs = contextSegments(
        percent: 40,
        breakdown: const ContextBreakdown(
          systemTokens: 1000,
          toolsTokens: 0,
          messageTokens: 3000,
        ),
        fallbackColor: const Color(0xFF123456),
      );
      expect(segs.length, 2);
      expect(segs[0].$1, 'systemTokens');
      expect(segs[1].$1, 'messageTokens');
    });
  });

  group('组件渲染', () {
    testWidgets('字段缺失时整块不渲染（不画假环）', (tester) async {
      await tester.pumpWidget(_host(const ContextMeter()));
      await tester.pump();
      expect(find.byKey(ContextMeter.triggerKey), findsNothing);
      expect(find.byType(CustomPaint), findsWidgets);
      expect(find.textContaining('%'), findsNothing);
    });

    testWidgets('只有压力没有容量时不渲染', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(pressureTokens: 5000),
        )),
      );
      await tester.pump();
      expect(find.byKey(ContextMeter.triggerKey), findsNothing);
    });

    testWidgets('0% 时环在、文案是 0%，且没有零宽分段', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(pressureTokens: 0, contextWindow: 128000),
          breakdown: ContextBreakdown(systemTokens: 0, toolsTokens: 0, messageTokens: 0),
        )),
      );
      await tester.pump();
      expect(find.byKey(ContextMeter.triggerKey), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
      // 触发器高度 = 上下各 1px 内边距 + 20px 行高（原版 .trigger 的
      // padding: 1px 8px 与 line-height: calc(20px + delta-secondary)，
      // ContextMeter.module.css:14、22）。环是 14×14，被行高包住。
      final Size box = tester.getSize(find.byKey(ContextMeter.triggerKey));
      expect(box.height, 22, reason: '1 + 20 + 1');
      expect(ContextMeter.ringSize, 14, reason: '原版 viewBox 14（:112）');

      // 0% 时面板打开也不画任何分段：原版 zero-width part 被丢弃，
      // 否则 .segment 的 min-width:2px 会在空上下文上画出一截实心条。
      await tester.tap(find.byKey(ContextMeter.triggerKey));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('context-meter-segment-total')),
          findsNothing);
      for (final String key in <String>[
        'systemTokens',
        'toolsTokens',
        'messageTokens',
      ]) {
        expect(
          find.byKey(ValueKey<String>('context-meter-segment-$key')),
          findsNothing,
          reason: '0% 时 $key 段是零宽，必须丢弃',
        );
      }
      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);
    });

    testWidgets('恰满时显示 100%', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(pressureTokens: 128000, contextWindow: 128000),
        )),
      );
      await tester.pump();
      expect(find.text('100%'), findsOneWidget);
    });

    testWidgets('点触发器开面板：头部三段 + 三段图例，再点关闭', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(
            pressureTokens: 9000,
            projectedTokens: 57600,
            contextWindow: 128000,
          ),
          breakdown: ContextBreakdown(
            systemTokens: 1200,
            toolsTokens: 800,
            messageTokens: 5000,
          ),
        )),
      );
      await tester.pump();

      expect(find.byKey(ContextMeter.panelKey), findsNothing);
      await tester.tap(find.byKey(ContextMeter.triggerKey));
      await tester.pumpAndSettle();

      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);
      // 头部：45% 的比例（57600 / 128000 = 45%）。
      expect(find.text('45%'), findsWidgets);
      // 「~已用 / 窗口」：57600 -> 57.6K，128000 -> 128K。
      expect(find.text('~57.6K / 128K'), findsOneWidget);
      // 中文 headline 前置词只在读数左侧出现一次。
      expect(find.text('上下文已用'), findsOneWidget);
      // 三段图例，颜色/文案照 ROWS（ContextMeter.tsx:29-33）。
      expect(find.text('系统提示词'), findsOneWidget);
      expect(find.text('工具定义'), findsOneWidget);
      expect(find.text('对话消息'), findsOneWidget);
      // 每行前面带 ~（组成是启发式估价，不能当总数，:163）。
      expect(find.text('~1.2K'), findsOneWidget);
      expect(find.text('~800'), findsOneWidget);
      expect(find.text('~5K'), findsOneWidget);
      // 分段条：三项都非零 -> 三个分段（外加 total 分支不生效）。
      expect(
        find.byKey(const ValueKey<String>('context-meter-segment-systemTokens')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('context-meter-segment-toolsTokens')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('context-meter-segment-messageTokens')),
        findsOneWidget,
      );

      // 面板开着时，触发器处在整屏遮罩之下（原版也是这样：面板是 body 上的
      // 独立节点）。点在触发器上按原版 rootRef 的同一判据分流成 toggle，
      // 所以这里直接用 warnIfMissed: false 点它。
      await tester.tap(find.byKey(ContextMeter.triggerKey), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.panelKey), findsNothing);
    });

    testWidgets('点面板内部不关闭（面板在遮罩之上，与原版 body 节点同语义）', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(projectedTokens: 64000, contextWindow: 128000),
          breakdown: ContextBreakdown(
            systemTokens: 1200,
            toolsTokens: 800,
            messageTokens: 5000,
          ),
        )),
      );
      await tester.pump();
      await tester.tap(find.byKey(ContextMeter.triggerKey));
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);

      // 点图例行（面板内部）不应关闭。
      await tester.tap(find.text('系统提示词'));
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);
    });

    testWidgets('breakdown 缺失：面板仍出，但图例整块不画（:155）', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(projectedTokens: 64000, contextWindow: 128000),
        )),
      );
      await tester.pump();
      await tester.tap(find.byKey(ContextMeter.triggerKey));
      await tester.pumpAndSettle();

      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);
      expect(find.text('50%'), findsWidgets);
      expect(find.text('~64K / 128K'), findsOneWidget);
      expect(find.text('系统提示词'), findsNothing);
      expect(find.text('工具定义'), findsNothing);
      expect(find.text('对话消息'), findsNothing);
      // 组成条退回「单段 = 总百分比」（ContextMeter.tsx:96-98）。
      expect(
        find.byKey(const ValueKey<String>('context-meter-segment-total')),
        findsOneWidget,
      );
    });

    testWidgets('点面板外关闭（useDismissOnOutsidePointer）', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(projectedTokens: 64000, contextWindow: 128000),
        )),
      );
      await tester.pump();
      await tester.tap(find.byKey(ContextMeter.triggerKey));
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);

      // 点面板以外的位置（屏幕左上角）。
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.panelKey), findsNothing);
    });

    testWidgets('投影中途失效时已打开的面板自动关闭（:69-71）', (tester) async {
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(projectedTokens: 64000, contextWindow: 128000),
        )),
      );
      await tester.pump();
      await tester.tap(find.byKey(ContextMeter.triggerKey));
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.panelKey), findsOneWidget);

      // 切模型：压力还在、容量没了 -> 组件整块消失，面板不许留着。
      await tester.pumpWidget(
        _host(const ContextMeter(
          pressure: ContextPressure(projectedTokens: 64000),
        )),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(ContextMeter.triggerKey), findsNothing);
      expect(find.byKey(ContextMeter.panelKey), findsNothing);
    });
  });
}
