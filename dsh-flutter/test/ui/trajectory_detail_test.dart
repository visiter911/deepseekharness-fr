/// 轨迹视图细化（F20）的行为证据。
///
/// 原版依据全部落在 dsh-client-ui-trajectory/src/client：
///   * 时间投影：timeline.ts:75-205（sequence / duration / time / actual 四态）
///   * 搜索：trajectory-search-index.ts:124-132（空格分词 AND、大小写不敏感）
///   * 折叠：TrajectoryTable.tsx:618-744（轮次/助手/子调用三级）
///   * 行高：trajectory-virtual-rows.ts:6-10（内容 30 / 摘要 20）
///   * 格式化：trajectory-record.ts:127-136（千分位毫秒）+ TrajectoryTable.tsx:304-319
///   * 检查器 tab：TrajectoryTable.tsx:993-1028
///   * 文案：locales.ts:7-207（zh 字典逐字）
///
/// 这些是纯逻辑，直接钉口径；widget 侧只测「能按口径渲染出该有的控件」。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/trajectory.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/trajectory_extra.dart';
import 'package:dsh_flutter/ui/trajectory_timeline.dart';
import 'package:dsh_flutter/ui/trajectory_toolbar.dart';
import 'package:dsh_flutter/ui/trajectory_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

TrajRow _row(
  String id,
  TrajKind kind, {
  String text = 'x',
  String? result,
  int turn = 1,
  int time = 0,
  int? durationMs,
  bool isError = false,
  bool running = false,
  String? rawArgs,
  String? rawResult,
}) {
  return TrajRow(
    id: id,
    kind: kind,
    text: text,
    result: result,
    turn: turn,
    time: time,
    durationMs: durationMs,
    isError: isError,
    running: running,
    rawArgs: rawArgs,
    rawResult: rawResult,
  );
}

void main() {
  group('时间线投影（timeline.ts）', () {
    test('两个开关映射到四种投影（TrajectoryView.tsx:351-353）', () {
      expect(trajTimelineModeOf(actualDuration: true, actualTime: false),
          TrajTimelineMode.duration);
      expect(trajTimelineModeOf(actualDuration: true, actualTime: true),
          TrajTimelineMode.actual);
      expect(trajTimelineModeOf(actualDuration: false, actualTime: true),
          TrajTimelineMode.time);
      expect(trajTimelineModeOf(actualDuration: false, actualTime: false),
          TrajTimelineMode.sequence);
    });

    test('sequence 投影按记录占格，轮次边界打在首格', () {
      final rows = [
        _row('a', TrajKind.user, turn: 1, time: 100),
        _row('b', TrajKind.message, turn: 1, time: 200, durationMs: 50),
        _row('c', TrajKind.tool, turn: 2, time: 400, durationMs: 80),
      ];
      final model = deriveTrajectoryTimeline(rows, TrajTimelineMode.sequence)!;
      expect(model.spans.length, 3);
      expect(model.start, 0);
      expect(model.end, 3);
      expect(model.spans[1].start, 1);
      expect(model.spans[1].end, 2);
      // message 在 lane 1、tool 在 lane 2、user 在 lane 0（timeline.ts:51-55）。
      expect(model.spans[0].lane, 0);
      expect(model.spans[1].lane, 1);
      expect(model.spans[2].lane, 2);
      expect(model.turnBoundaries.length, 2);
      expect(model.turnBoundaries[1].turn, 2);
      expect(model.turnBoundaries[1].time, 2);
    });

    test('duration 投影按真实时长并压缩空转', () {
      // 两段操作：1000-1100ms、空转到 2000ms，再 2000-2100ms。
      final rows = [
        _row('a', TrajKind.tool, time: 1000, durationMs: 100),
        _row('b', TrajKind.tool, time: 2000, durationMs: 100, turn: 2),
      ];
      final compressed =
          deriveTrajectoryTimeline(rows, TrajTimelineMode.duration)!;
      // 空转 900ms 被扣掉：第二段起点从 2000 变成 1100。
      expect(compressed.spans[1].start, 1100);
      expect(compressed.end, 1200);
      final actual = deriveTrajectoryTimeline(rows, TrajTimelineMode.actual)!;
      // actual 保留空转：第二段仍然是 2000。
      expect(actual.spans[1].start, 2000);
      expect(actual.end, 2100);
    });

    test('time 投影是等宽（end 等于 start），供 8px 定宽绘制', () {
      final rows = [
        _row('a', TrajKind.tool, time: 1000, durationMs: 500),
        _row('b', TrajKind.tool, time: 1600, durationMs: 400, turn: 2),
      ];
      final model = deriveTrajectoryTimeline(rows, TrajTimelineMode.time)!;
      for (final span in model.spans) {
        expect(span.end, span.start);
      }
    });

    test('没有计时数据时返回 null（原版画「无计时数据」）', () {
      expect(
        deriveTrajectoryTimeline(
            [_row('a', TrajKind.user, time: 0)], TrajTimelineMode.duration),
        isNull,
      );
      // sequence 只要有行就有 span。
      expect(
        deriveTrajectoryTimeline(
            [_row('a', TrajKind.user)], TrajTimelineMode.sequence),
        isNotNull,
      );
    });

    test('选区交叠判定包含边界（timeline.ts:200-204）', () {
      final rows = [
        _row('a', TrajKind.tool, time: 1000, durationMs: 100),
        _row('b', TrajKind.tool, time: 1200, durationMs: 100, turn: 2),
      ];
      final model = deriveTrajectoryTimeline(rows, TrajTimelineMode.actual)!;
      expect(
        trajTimelineFocusIndexes(
            model, const TrajTimeRange(start: 1100, end: 1200)),
        <int>{1, 2},
      );
      expect(
        trajTimelineFocusIndexes(
            model, const TrajTimeRange(start: 1150, end: 1150)),
        <int>{},
      );
      expect(
        trajTimelineFocusIndexes(null, const TrajTimeRange(start: 0, end: 1)),
        isEmpty,
      );
    });
  });

  group('搜索（trajectory-search-index.ts）', () {
    test('空查询返回 null（不进入过滤分支）', () {
      final index = TrajSearchIndex([_row('a', TrajKind.user, text: 'hello')]);
      expect(index.search(''), isNull);
      expect(index.search('   '), isNull);
    });

    test('多词是 AND，大小写不敏感', () {
      final index = TrajSearchIndex([
        _row('a', TrajKind.user, text: 'Read File Alpha'),
        _row('b', TrajKind.user, text: 'Read File Beta'),
        _row('c', TrajKind.tool, text: 'grep', result: 'alpha'),
      ]);
      expect(index.search('read'), <String>{'a', 'b'});
      expect(index.search('read alpha'), <String>{'a'});
      // 结果字段也参与搜索（原版 recordSources 含 result）。
      expect(index.search('alpha'), <String>{'a', 'c'});
      expect(index.search('nonexistent'), isEmpty);
    });

    test('轮次与 kind 名也参与搜索', () {
      final index = TrajSearchIndex([
        _row('a', TrajKind.message, text: '正文', turn: 3),
      ]);
      // 原版 source 里写 turn 3 与 assistant（search-index.ts:49-52）。
      expect(index.search('turn 3'), <String>{'a'});
      expect(index.search('assistant'), <String>{'a'});
    });

    test('预览文本压缩空白并在超长时补省略号', () {
      expect(trajPreviewText('a  b\n\nc'), 'a b c');
      final long = 'x' * 600;
      final preview = trajPreviewText(long);
      expect(preview.endsWith('…'), isTrue);
      // 512 上限（trajectory-preview.ts:6）。
      expect(preview.length, 513);
    });
  });

  group('折叠（TrajectoryTable.tsx:618-744）', () {
    List<TrajRow> conversation() => [
          _row('u1', TrajKind.user, turn: 1, text: '问题'),
          _row('m1', TrajKind.message, turn: 1, text: '回答'),
          _row('t1', TrajKind.tool, turn: 1, text: 'bash · ls'),
          _row('s1', TrajKind.subtool, turn: 1, text: 'bash · git'),
          _row('m2', TrajKind.message, turn: 2, text: '第二轮'),
        ];

    test('轮次收起后每轮只剩首条内容行', () {
      final out = trajCollapseTurns(conversation(), {1});
      expect(out.length, 2);
      expect(out[0].row.id, 'u1');
      expect(out[1].row.id, 'm2');
      expect(out[0].height, kTrajContentRowHeight);
    });

    test('轮次收起不吞 system 行（原版 collapseTurnRecords:655-657）', () {
      final rows = [
        _row('s', TrajKind.system, turn: 1, text: '系统'),
        _row('u', TrajKind.user, turn: 1, text: '问题'),
        _row('m', TrajKind.message, turn: 1, text: '回答'),
      ];
      final out = trajCollapseTurns(rows, {1});
      expect(out.map((e) => e.row.id).toList(), ['s', 'u']);
    });

    test('助手折叠把后续 tool/subtool 合成 20 高摘要行', () {
      final projected = trajCollapseTurns(conversation(), <int>{});
      final out =
          trajCollapseCalls(projected, {'m1'}, TrajCollapsedKind.assistant);
      // 原版保留 assistant 行本身，再追加一条摘要行（tsx:731-741）。
      expect(out.length, 4);
      expect(out.map((e) => e.row.id).toList(), ['u1', 'm1', 'm1', 'm2']);
      expect(out[2].isSummary, isTrue);
      expect(out[2].height, kTrajCollapsedSummaryHeight);
      // 摘要格式：N 个工具调用 + 名字列表（TrajectoryTable.tsx:690-701）。
      expect(out[2].collapsedSummary, '2 个工具调用 · bash');
      expect(out[2].collapsedSummaryKind, TrajCollapsedKind.assistant);
      expect(out[2].summaryAria, '已收起的助手概述，2 个工具调用 · bash');
    });

    test('子调用折叠只吃 tool 后面的 subtool', () {
      final projected = trajCollapseTurns(conversation(), <int>{});
      final out = trajCollapseCalls(projected, {'t1'}, TrajCollapsedKind.tool);
      expect(out.map((e) => e.row.id).toList(), ['u1', 'm1', 't1', 't1', 'm2']);
      expect(out[3].isSummary, isTrue);
      expect(out[3].collapsedSummary, '1 个工具调用 · bash');
      expect(out[3].collapsedSummaryKind, TrajCollapsedKind.tool);
      expect(out[4].row.id, 'm2');
    });

    test('搜索优先于折叠：命中集非空时只保留命中的行', () {
      final out = trajProjectRows(
        conversation(),
        searchMatches: {'m2'},
        collapsedTurns: {1},
        collapsedAssistants: {'m1'},
      );
      expect(out.length, 1);
      expect(out.single.row.id, 'm2');
      expect(out.single.height, kTrajContentRowHeight);
    });

    test('可折叠集合只在「后面刚好跟调用」时成立', () {
      final rows = conversation();
      expect(trajCollapsibleAssistantIds(rows), <String>{'m1'});
      expect(trajCollapsibleToolIds(rows), <String>{'t1'});
      // turn 1 有 4 条内容行，turn 2 只有 1 条。
      expect(trajCollapsibleTurnIds(rows), <int>{1});
    });

    test('轮次摘要因缺 step 数据而不生成（不编造）', () {
      // 原版 summarizeTurn 需要 requestGroups 才能算步骤数。
      expect(trajSummarizeTurn(conversation()), isNull);
    });
  });

  group('格式化（trajectory-record.ts / TrajectoryTable.tsx）', () {
    test('毫秒标签带千分位与「毫秒」（trajectory-record.ts:127-136）', () {
      expect(trajFormatDurationMillis(null), '—');
      expect(trajFormatDurationMillis(0), '0 毫秒');
      expect(trajFormatDurationMillis(999), '999 毫秒');
      expect(trajFormatDurationMillis(1000), '1,000 毫秒');
      expect(trajFormatDurationMillis(1234567), '1,234,567 毫秒');
    });

    test('秒到毫秒复用同一口径（trajectory-record.ts:144-149）', () {
      expect(trajFormatElapsedSeconds(null), '—');
      expect(trajFormatElapsedSeconds(1.5), '1,500 毫秒');
    });

    test('检查器短时长：小于 1 秒用毫秒，小于 10 秒两位小数，否则一位', () {
      expect(trajFormatDurationMs(120), '120 毫秒');
      expect(trajFormatDurationMs(1500), '1.50 秒');
      expect(trajFormatDurationMs(12345), '12.3 秒');
    });

    test('开始时间按 YYYY-MM-DD HH:mm:ss.SSS，无值给「不可用」', () {
      final timestamp =
          DateTime(2026, 12, 4, 3, 5, 6, 7).millisecondsSinceEpoch;
      expect(trajFormatStartedAt(timestamp), '2026-12-04 03:05:06.007');
      expect(trajFormatStartedAt(null), '不可用');
      expect(trajFormatStartedAt(0), '不可用');
    });

    test('Unix 形态是秒 + 三位小数（TrajectoryTable.tsx:344）', () {
      expect(trajFormatStartedAtUnix(null), '不可用');
      expect(trajFormatStartedAtUnix(1500), '1.500');
    });
  });

  group('状态与文案（TrajectoryTable.tsx:746-761 / locales.ts）', () {
    test('状态优先级 error 高于 running 高于 complete', () {
      expect(trajStateOf(_row('a', TrajKind.tool, isError: true)),
          TrajRecordState.error);
      expect(trajStateOf(_row('a', TrajKind.tool, running: true)),
          TrajRecordState.running);
      expect(trajStateOf(_row('a', TrajKind.tool)), TrajRecordState.complete);
      expect(trajStatusLabel(TrajRecordState.error), '失败');
      expect(trajStatusLabel(TrajRecordState.running), '等待中');
      expect(trajStatusLabel(TrajRecordState.complete), '已完成');
    });

    test('kind 标签 message 是「助手」而不是「消息」', () {
      expect(trajKindLabel(TrajKind.message), '助手');
      expect(trajKindLabel(TrajKind.subtool), '子工具');
      expect(trajKindLabel(TrajKind.compacted), '已压缩');
    });

    test('列表文案：仅工具调用、工具行拆名字与参数、空文本给破折号', () {
      final toolOnly = _row('a', TrajKind.message, text: '仅工具调用');
      expect(trajIsToolCallOnly(toolOnly), isTrue);
      expect(trajListDisplayText(toolOnly), '（仅工具调用）');
      expect(trajToolCallTextParts('bash · ls -la'),
          (name: 'bash', args: 'ls -la'));
      expect(trajListDisplayText(_row('b', TrajKind.tool, text: 'bash · ls -la')),
          'bash ls -la');
      expect(trajListDisplayText(_row('c', TrajKind.user, text: 'hello')),
          'hello');
      expect(trajListDisplayText(_row('d', TrajKind.user, text: '')), '—');
      // 没有 ' · ' 分隔的工具行，整串就是名字。
      expect(trajToolCallTextParts('bash'), (name: 'bash', args: null));
    });
  });

  group('检查器 tab（TrajectoryTable.tsx:993-1028）', () {
    test('消息类三页：概述/预览/原始内容', () {
      expect(
        trajDetailTabs(_row('a', TrajKind.message)).map((t) => t.label).toList(),
        ['概述', '预览', '原始内容'],
      );
      expect(
        trajDetailTabs(_row('a', TrajKind.user)).map((t) => t.id).toList(),
        [
          TrajDetailTabId.overview,
          TrajDetailTabId.rendered,
          TrajDetailTabId.raw,
        ],
      );
    });

    test('工具行按可用字段增减参数/结果页', () {
      final full = _row('a', TrajKind.tool, rawArgs: '{}', rawResult: 'ok');
      expect(trajDetailTabs(full).map((t) => t.id).toList(), [
        TrajDetailTabId.overview,
        TrajDetailTabId.input,
        TrajDetailTabId.output,
        TrajDetailTabId.schema,
        TrajDetailTabId.timing,
      ]);
      final bare = _row('b', TrajKind.tool);
      expect(trajDetailTabs(bare).map((t) => t.id).toList(), [
        TrajDetailTabId.overview,
        TrajDetailTabId.schema,
        TrajDetailTabId.timing,
      ]);
    });

    test('压缩行两页；系统行只有系统提示词页', () {
      expect(
        trajDetailTabs(_row('a', TrajKind.compacted))
            .map((t) => t.label)
            .toList(),
        ['概述', '原始输出'],
      );
      expect(
        trajDetailTabs(_row('a', TrajKind.system))
            .map((t) => t.label)
            .toList(),
        ['系统提示词'],
      );
    });
  });

  group('颜色（design-platform.css 别名）', () {
    test('brand-primary-new 与 business-primary 不同源', () {
      final light = DshPalette.byBrightness(Brightness.light);
      final dark = DshPalette.byBrightness(Brightness.dark);
      expect(TrajColors.brandPrimary(light), const Color(0xFF4176E6));
      expect(TrajColors.brandPrimary(dark), const Color(0xFF5686FE));
      // 暗色 business-primary 是 deepseek-400，与 brand 不同值。
      expect(dark.businessPrimary, isNot(TrajColors.brandPrimary(dark)));
    });

    test('color-mix 按 CSS 语义混合', () {
      const red = Color(0xFFFF0000);
      const blue = Color(0xFF0000FF);
      expect(TrajColors.mix(red, blue, 1.0), red);
      expect(TrajColors.mix(red, blue, 0.0), blue);
      final half = TrajColors.mix(red, blue, 0.5);
      expect(half.r, closeTo(0.5, 0.02));
      expect(half.b, closeTo(0.5, 0.02));
    });
  });

  group('widget 渲染', () {
    testWidgets('工具栏：一颗「时长」toggle + 三个收起 + 搜索框', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      bool actualDuration = true;
      int turns = 0;
      int calls = 0;
      int subs = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(builder: (context, setState) {
            return TrajectoryToolbar(
              pal: pal,
              actualDuration: actualDuration,
              onActualDurationChange: (value) =>
                  setState(() => actualDuration = value),
              allTurnsCollapsed: false,
              onToggleAllTurns: () => setState(() => turns++),
              allAssistantsCollapsed: false,
              onToggleAllAssistants: () => setState(() => calls++),
              allSubCallsCollapsed: false,
              onToggleAllSubCalls: () => setState(() => subs++),
              searchQuery: '',
              onSearchQueryChange: (_) {},
            );
          }),
        ),
      ));
      await tester.pump();
      // 原版只有一颗「时长」按钮，没有「等宽」那颗（tsx:61-79）。
      expect(find.text('时长'), findsOneWidget);
      expect(find.text('等宽'), findsNothing);
      expect(find.text('轮次'), findsOneWidget);
      expect(find.text('调用'), findsOneWidget);
      expect(find.text('子调用'), findsOneWidget);
      // 三个收起按钮的图标都是 ⊟（未收起，tsx:102）。
      expect(find.text('⊟'), findsNWidgets(3));
      await tester.tap(find.text('轮次'));
      await tester.pump();
      expect(turns, 1);
      await tester.tap(find.text('调用'));
      await tester.pump();
      expect(calls, 1);
      await tester.tap(find.text('子调用'));
      await tester.pump();
      expect(subs, 1);
      await tester.tap(find.text('时长'));
      await tester.pump();
      expect(actualDuration, isFalse);
    });

    testWidgets('时间线：无计时数据时显示原版文案与三条泳道标签', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TrajectoryTimeline(
            rows: const [],
            pal: pal,
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('无计时数据'), findsOneWidget);
      // 泳道标签恒在（tsx:192-200）。
      expect(find.text('输入'), findsOneWidget);
      expect(find.text('模型'), findsOneWidget);
      expect(find.text('工具'), findsOneWidget);
    });

    testWidgets('时间线：点击 span 选中记录（tsx:539-546）', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      final rows = [
        _row('a', TrajKind.user, time: 0, turn: 1),
        _row('b', TrajKind.tool, time: 0, durationMs: 100, turn: 1),
      ];
      int? selected;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TrajectoryTimeline(
            rows: rows,
            pal: pal,
            mode: TrajTimelineMode.sequence,
            onRecordSelect: (index) => selected = index,
          ),
        ),
      ));
      await tester.pump();
      final track = find.byType(TrajectoryTimelineTrack);
      expect(track, findsOneWidget);
      final rect = tester.getRect(track);
      // 两个 span 各占一半：点左半区选中第 1 条。
      await tester.tapAt(Offset(rect.left + rect.width * 0.25, rect.center.dy));
      // 注册了 onDoubleTap 时，单击要等双击超时才提交（默认 300ms）。
      await tester.pump(const Duration(milliseconds: 400));
      expect(selected, 1);
    });
  });

  group('轨迹视图（TrajectoryView）', () {
    List<TrajRow> rows() => [
          _row('u1', TrajKind.user, turn: 1, text: '第一个问题', time: 1000),
          _row('m1', TrajKind.message, turn: 1, text: '回答正文', time: 1100, durationMs: 90),
          _row('t1', TrajKind.tool, turn: 1, text: 'bash · ls', result: 'a.txt', time: 1200, durationMs: 50),
          _row('m2', TrajKind.message, turn: 2, text: '第二轮回答', time: 1400, durationMs: 80),
        ];

    Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));

    testWidgets('三段结构：工具栏 + 时间线 + 账本行', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      await tester.pumpWidget(host(
        TrajectoryView(
          rows: rows(),
          pal: pal,
          metrics: ChatMetrics.forWidth(360),
        ),
      ));
      await tester.pump();
      // 工具栏
      expect(find.byType(TrajectoryToolbar), findsOneWidget);
      // 时间线（有计时数据所以是轨道而不是「无计时数据」）
      expect(find.byType(TrajectoryTimelineTrack), findsOneWidget);
      expect(find.text('无计时数据'), findsNothing);
      // 账本：四行正文都在
      expect(find.text('第一个问题'), findsOneWidget);
      expect(find.text('回答正文'), findsOneWidget);
      expect(find.text('bash ls'), findsOneWidget);
      expect(find.text('第二轮回答'), findsOneWidget);
      // kind 胶囊文案（原版 KIND_LABEL_KEY：message 是「助手」）
      expect(find.text('用户'), findsWidgets);
      expect(find.text('助手'), findsWidgets);
      expect(find.text('工具'), findsWidgets);
      // 轮次标（TrajectoryTable.module.css:407-425）
      expect(find.text('第 1 轮'), findsOneWidget);
      expect(find.text('第 2 轮'), findsOneWidget);
    });

    testWidgets('搜索过滤账本：只留命中的行，时间线 span 变暗', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      await tester.pumpWidget(host(
        TrajectoryView(
          rows: rows(),
          pal: pal,
          metrics: ChatMetrics.forWidth(360),
        ),
      ));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '第二轮');
      await tester.pump();
      expect(find.text('第一个问题'), findsNothing);
      expect(find.text('第二轮回答'), findsOneWidget);
      // 清空后恢复
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(find.text('第一个问题'), findsOneWidget);
    });

    testWidgets('工具栏「轮次」收起后每轮只剩首行', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      await tester.pumpWidget(host(
        TrajectoryView(
          rows: rows(),
          pal: pal,
          metrics: ChatMetrics.forWidth(360),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('轮次'));
      await tester.pump();
      expect(find.text('第一个问题'), findsOneWidget);
      expect(find.text('回答正文'), findsNothing);
      expect(find.text('bash ls'), findsNothing);
      expect(find.text('第二轮回答'), findsOneWidget);
      // 再点一次展开
      await tester.tap(find.text('轮次'));
      await tester.pump();
      expect(find.text('回答正文'), findsOneWidget);
    });

    testWidgets('点行打开检查器：标题 42 高、tab 条按行类型给页', (tester) async {
      final pal = DshPalette.byBrightness(Brightness.light);
      await tester.pumpWidget(host(
        TrajectoryView(
          rows: rows(),
          pal: pal,
          metrics: ChatMetrics.forWidth(360),
        ),
      ));
      await tester.pump();
      // 点工具行（工具有 rawArgs? 这里没有 → 只有 overview/schema/timing）
      await tester.tap(find.text('bash ls'));
      // 行上注册了 onDoubleTap，单击要等双击超时才派发。
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      // 底部 sheet 出现：tab 至少含「概述」「Schema」「计时」
      expect(find.text('概述'), findsOneWidget);
      expect(find.text('Schema'), findsOneWidget);
      // 「计时」在 tab 条与概览分区标题各出现一次（原版两处都有）。
      expect(find.text('计时'), findsNWidgets(2));
      expect(find.text('参数'), findsNothing);
      // 概览里的状态行
      expect(find.text('状态'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
    });
  });
}
