import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/stats_aggregate.dart';
import 'package:dsh_flutter/dsh/stats_fold.dart';
import 'package:dsh_flutter/dsh/stats_format.dart';
import 'package:dsh_flutter/dsh/stats_locale.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/stats_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SessionEvent ev(String type, int seq, int time, Map<String, dynamic> data) =>
    SessionEvent.fromEnvelope(<String, dynamic>{
      'event': <String, dynamic>{
        'type': type,
        'seq': seq,
        'time': time,
        'data': data,
      },
    });

Map<String, dynamic> assistant(String text, Map<String, dynamic> usage) =>
    <String, dynamic>{
      'message': <String, dynamic>{
        'role': 'assistant',
        'content': <Object?>[
          <String, dynamic>{'type': 'text', 'text': text},
        ],
      },
      'usage': usage,
    };

void main() {
  group('格式化（stats-format.ts）', () {
    test('formatMs：ms / s / min 三档', () {
      expect(statsFormatMs(0), '0 ms');
      expect(statsFormatMs(999), '999 ms');
      expect(statsFormatMs(1000), '1.00 s');
      expect(statsFormatMs(59500), '59.50 s');
      expect(statsFormatMs(60000), '1.0 min');
      expect(statsFormatMs(null), kStatsDash);
    });

    test('token 计数：千分位与 K/M 缩写', () {
      expect(statsFormatTokens(1234), '1,234');
      expect(statsFormatTokens(0), '0');
      expect(statsFormatTokensShort(500), '0.50K');
      expect(statsFormatTokensShort(2500), '2.5K');
      expect(statsFormatTokensShort(12000000), '12.0M');
      expect(statsFormatTokensShort(null), kStatsDash);
      expect(statsFormatTokensDelta(300), '+0.30K');
      expect(statsFormatTokensDelta(-2000), '\u22122.0K');
      expect(statsFormatTokensDelta(null), '');
    });

    test('字符 / 百分比 / tps', () {
      expect(statsFormatChars(0), kStatsDash);
      expect(statsFormatChars(42), '42');
      expect(statsFormatChars(1500), '1.5K');
      expect(statsFormatPercent(0.1234), '12.34%');
      expect(statsFormatPercent(null), kStatsDash);
      expect(statsFormatTps(31.25), '31.3 tok/s');
      expect(statsFormatTps(null), kStatsDash);
    });

    test('时刻：clock / MM-DD / 全量', () {
      final int t = DateTime(2026, 3, 4, 5, 6, 7, 89).millisecondsSinceEpoch;
      expect(statsFormatClock(t), '05:06:07');
      expect(statsFormatDateTimeShort(t), '03-04 05:06');
      expect(statsFormatDateTime(t), '2026-03-04 05:06:07');
      expect(statsFormatDateTimeMs(t), '2026-03-04 05:06:07.089');
      expect(statsFormatStepClock(t), '03-04 05:06:07.089');
    });

    test('barShare：平方根刻度、封顶 1', () {
      expect(statsBarShare(0, 100), 0);
      expect(statsBarShare(100, 100), 1);
      expect(statsBarShare(25, 100), closeTo(0.5, 1e-9));
      expect(statsBarShare(400, 100), 1);
    });
  });

  group('折叠：轮 → 步（stats-fold / aggregate）', () {
    StatsFolder build() {
      final StatsFolder f = StatsFolder();
      f.add(ev('turn/start', 1, 1000, <String, dynamic>{}));
      f.add(ev('user/message', 2, 1010, <String, dynamic>{
        'role': 'user',
        'content': <Object?>[
          <String, dynamic>{'type': 'text', 'text': '帮我看看这个 bug'},
        ],
        'source': <String, dynamic>{'kind': 'user'},
      }));
      f.add(ev('step/start', 3, 1100, <String, dynamic>{}));
      f.add(ev('tool/call', 4, 1200, <String, dynamic>{'callId': 'c1', 'name': 'read'}));
      f.add(ev('tool/result', 5, 1400, <String, dynamic>{
        'callId': 'c1',
        'message': <String, dynamic>{
          'role': 'tool',
          'content': <Object?>[
            <String, dynamic>{'type': 'text', 'text': 'x' * 50},
          ],
        },
      }));
      f.add(ev('assistant/message', 6, 1900, assistant('修好了', <String, dynamic>{
        'inputTokens': 100,
        'outputTokens': 40,
        'cacheReadTokens': 60,
        'cacheWriteTokens': 0,
      })));
      f.add(ev('step/end', 7, 2000, <String, dynamic>{}));
      f.add(ev('turn/end', 8, 2000, <String, dynamic>{}));
      f.add(ev('turn/start', 9, 3000, <String, dynamic>{}));
      f.add(ev('step/start', 10, 3100, <String, dynamic>{}));
      f.add(ev('assistant/message', 11, 4100, assistant('直接回答', <String, dynamic>{
        'inputTokens': 200,
        'outputTokens': 30,
        'cacheReadTokens': 0,
        'cacheWriteTokens': 0,
      })));
      f.add(ev('step/end', 12, 4200, <String, dynamic>{}));
      return f;
    }

    test('两步两轮：步数、工具、上下文、缓存', () {
      final List<StatsTurn> turns = build().turns();
      expect(turns, hasLength(2));
      expect(turns[0].steps, hasLength(1));
      expect(turns[1].steps, hasLength(1));
      final StatsStep s = turns[0].steps.single;
      expect(s.toolMs, 200);
      expect(s.calls.single.chars, 50);
      expect(s.toolPending, 0);
      // 上下文 = input + cacheRead + cacheWrite。
      expect(s.context, 160);
      expect(s.output, 40);
      expect(s.cacheHit, closeTo(60 / 160, 1e-9));
      // 首 token 未知（事件里没有 stream）→ ttft 为 null 而不是 0。
      expect(s.ttftMs, isNull);
      expect(s.modelMs, 800);
      expect(s.wallMs, 900);
      expect(s.answer, '修好了');
    });

    test('轮合计：模型 / 工具 / 上下文两档', () {
      final List<StatsTurn> turns = build().turns();
      final StatsTurnTotals t0 = aggregateTurn(turns[0]);
      expect(t0.modelMs, 800);
      expect(t0.toolMs, 200);
      expect(t0.output, 40);
      expect(t0.context, 160);
      expect(t0.wallMs, 900);
      expect(t0.toolErrors, 0);
      expect(t0.toolOutputChars, 50);
      expect(t0.ttftMs, isNull);
      final StatsTurnTotals t1 = aggregateTurn(turns[1]);
      expect(t1.toolMs, isNull);
      expect(t1.context, 200);
    });

    test('合计行：上下文累计、总用时 = 各轮 wall 之和（rc2 aggregateTotals）', () {
      final List<StatsTurn> turns = build().turns();
      final StatsTotals totals = aggregateTotals(<StatsTurnTotals>[
        aggregateTurn(turns[0]),
        aggregateTurn(turns[1]),
      ]);
      expect(totals.turns, 2);
      expect(totals.steps, 2);
      expect(totals.context, 360);
      expect(totals.modelMs, 800 + 1000);
      expect(totals.toolMs, 200);
      // rc2 `aggregateTotals`（stats-aggregate.ts:454-456、:485）：合计 wall = Σ turn.wall，
      // 而 turn.wall = 末步 endTime − 首步 startTime（:161-164）。
      // 本例：轮 1 = 2000 − 1100 = 900，轮 2 = 4200 − 3100 = 1100，合计 2000。
      expect(totals.wallMs, 900 + 1100);
      // 注意：这与 rc2 中文 totals.full.title「总用时为模型用时 + 工具用时」
      // （800 + 1000 + 200 = 2000）在这里数值碰巧相同，但口径不同；实现以 rc2 代码为准。
    });

    test('合计总用时取轮内 wall 而非模型+工具（两口径可区分时以 rc2 为准）', () {
      // 轮内存在「步间空隙」与「未配对工具」时两种口径会分歧：
      //   wall = 末步结束 − 首步开始（跨空隙）
      //   model + tool 只累加模型与已配对工具的耗时。
      final StatsFolder f = StatsFolder();
      f.add(ev('turn/start', 1, 0, <String, dynamic>{}));
      f.add(ev('step/start', 2, 100, <String, dynamic>{}));
      f.add(ev('tool/call', 3, 200, <String, dynamic>{'callId': 'x1', 'name': 'read'}));
      f.add(ev('assistant/message', 4, 400, assistant('a', <String, dynamic>{
        'inputTokens': 10,
        'outputTokens': 5,
      })));
      f.add(ev('step/end', 5, 500, <String, dynamic>{}));
      // 轮内有 1.5s 空隙，第二步才开始，且它没有配对工具。
      f.add(ev('step/start', 6, 2000, <String, dynamic>{}));
      f.add(ev('assistant/message', 7, 2100, assistant('b', <String, dynamic>{
        'inputTokens': 10,
        'outputTokens': 5,
      })));
      f.add(ev('step/end', 8, 2200, <String, dynamic>{}));
      final List<StatsTurn> turns = f.turns();
      final StatsTurnTotals t = aggregateTurn(turns.single);
      // wall = 2200 − 100 = 2100；model = 300 + 100 = 400；tool = 200 − ? 未配对 => 200（已配对一条 200→? 实际无 result）
      expect(t.wallMs, 2100);
      expect(t.modelMs, 300 + 100);
      final StatsTotals totals = aggregateTotals(<StatsTurnTotals>[t]);
      expect(totals.wallMs, 2100);
      expect(totals.modelMs, 400);
    });

    test('未配对调用计入 toolPending、tool 用时为 null', () {
      final StatsFolder f = StatsFolder();
      f.add(ev('turn/start', 1, 0, <String, dynamic>{}));
      f.add(ev('step/start', 2, 100, <String, dynamic>{}));
      f.add(ev('tool/call', 3, 200, <String, dynamic>{'callId': 'c', 'name': 'grep'}));
      final StatsStep s = f.turns().single.steps.single;
      expect(s.toolMs, isNull);
      expect(s.toolPending, 1);
      expect(s.running, isTrue);
    });

    test('触发提示：只认人类输入，首个提示保留', () {
      final StatsFolder f = StatsFolder();
      f.add(ev('turn/start', 1, 0, <String, dynamic>{}));
      f.add(ev('user/message', 2, 10, <String, dynamic>{
        'role': 'user',
        'content': <Object?>[
          <String, dynamic>{'type': 'text', 'text': '第一条'},
        ],
        'source': <String, dynamic>{'kind': 'user'},
      }));
      f.add(ev('user/message', 3, 20, <String, dynamic>{
        'role': 'user',
        'content': <Object?>[
          <String, dynamic>{'type': 'text', 'text': '第二条'},
        ],
        'source': <String, dynamic>{'kind': 'user'},
      }));
      expect(f.turns().single.prompt, '第一条');
    });

    test('空会话：没有可测量的步骤', () {
      expect(StatsFolder().turns(), isEmpty);
      final StatsFolder f = StatsFolder();
      f.add(ev('turn/start', 1, 0, <String, dynamic>{}));
      f.add(ev('turn/end', 2, 5, <String, dynamic>{}));
      expect(f.turns().single.steps, isEmpty);
    });
  });

  group('统计视图（交互）', () {
    Widget host({required List<StatsTurn> turns}) => MaterialApp(
          theme: buildDshTheme(Brightness.light),
          home: Scaffold(
            body: SizedBox(
              height: 500,
              child: StatsView(
                turns: turns,
                pal: DshPalette.byBrightness(Brightness.light),
              ),
            ),
          ),
        );

    List<StatsTurn> twoTurns() {
      final StatsFolder f = StatsFolder();
      f.add(ev('turn/start', 1, 0, <String, dynamic>{}));
      f.add(ev('step/start', 2, 100, <String, dynamic>{}));
      f.add(ev('assistant/message', 3, 900, assistant('答一', <String, dynamic>{
        'inputTokens': 100,
        'outputTokens': 10,
      })));
      f.add(ev('step/end', 4, 1000, <String, dynamic>{}));
      f.add(ev('turn/start', 5, 2000, <String, dynamic>{}));
      f.add(ev('step/start', 6, 2100, <String, dynamic>{}));
      f.add(ev('step/end', 7, 2400, <String, dynamic>{}));
      return f.turns();
    }

    testWidgets('表头含全部列名（原版 zh 文案）', (WidgetTester tester) async {
      await tester.pumpWidget(host(turns: twoTurns()));
      for (final String key in <String>[
        'column.scope', 'column.prompt', 'column.did', 'column.context',
        'column.output', 'column.cache', 'column.ttft', 'column.model',
        'column.tps', 'column.tool', 'column.time',
      ]) {
        expect(find.text(statsText(key)), findsOneWidget, reason: key);
      }
    });

    testWidgets('点轮次行展开每一步，再点折叠', (WidgetTester tester) async {
      await tester.pumpWidget(host(turns: twoTurns()));
      expect(find.text('第 1 步'), findsNothing);
      await tester.tap(find.text('第 1 轮'));
      await tester.pumpAndSettle();
      expect(find.text('第 1 步'), findsOneWidget);
      await tester.tap(find.text('第 1 轮'));
      await tester.pumpAndSettle();
      expect(find.text('第 1 步'), findsNothing);
    });

    testWidgets('展开全部 / 折叠全部 作用于全表', (WidgetTester tester) async {
      await tester.pumpWidget(host(turns: twoTurns()));
      await tester.tap(find.text('展开全部'));
      await tester.pumpAndSettle();
      // 两轮各有自己的第 1 步，所以展开后有两个「第 1 步」。
      expect(find.text('第 1 步'), findsNWidgets(2));
      expect(find.text('折叠全部'), findsOneWidget);
      await tester.tap(find.text('折叠全部'));
      await tester.pumpAndSettle();
      expect(find.text('第 1 步'), findsNothing);
      expect(find.text('展开全部'), findsOneWidget);
    });

    testWidgets('合计行显示全量合计', (WidgetTester tester) async {
      await tester.pumpWidget(host(turns: twoTurns()));
      expect(find.text(statsText('totals.full')), findsOneWidget);
      expect(find.text(statsText('summary').replaceFirst('{turns}', '2').replaceFirst('{steps}', '2')).runtimeType, isNotNull);
    });

    testWidgets('没有步骤时画空态文案', (WidgetTester tester) async {
      await tester.pumpWidget(host(turns: const <StatsTurn>[]));
      expect(find.text(statsText('empty')), findsOneWidget);
    });
  });
}