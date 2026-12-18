/// W1Chat 批次：过程组组头 / 稳定文本 / 整轮控件 / 本轮用量入口 / 未知 surface 卡。
///
/// 全部测真实行为：组关闭前后标题切换、150ms 最短保留只留最新、整轮控件未结束不画、
/// 用量入口在详细档才出现、未知事件卡的标题文案。
library;

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/turn_process.dart';
import 'package:dsh_flutter/dsh/turn_usage.dart';
import 'package:dsh_flutter/dsh/unknown_surface.dart';
import 'package:dsh_flutter/ui/process_group_view.dart';
import 'package:dsh_flutter/ui/stable_text.dart';
import 'package:dsh_flutter/ui/step_process_row.dart' show StepActivity;
import 'package:dsh_flutter/ui/turn_process_view.dart';
import 'package:dsh_flutter/ui/turn_usage_card.dart';
import 'package:dsh_flutter/ui/unknown_surface_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(body: Center(child: child)),
    );

ProcessGroup _group(ProcessActivitySummary summary, {bool closed = false}) => ProcessGroup(
      key: '["process","tool:a",null]',
      turn: 't1',
      members: const <String>['tool:a'],
      summary: summary,
      closed: closed,
    );

void main() {
  group('ProcessTitleStabilizer（ChatGroupSeat.tsx:60-83）', () {
    test('首次提交立刻生效，短于此值不会异步改名', () {
      final DateTime base = DateTime(2026, 1, 1);
      var now = base;
      final StableText stable = StableText(
        minimumMs: 150,
        clock: () => now,
        onCommit: () {},
      );
      stable.wish('正在读取文件');
      expect(stable.displayed, '正在读取文件');
      expect(stable.pending, isFalse);
      now = base.add(const Duration(milliseconds: 10));
      stable.wish('正在搜索代码');
      expect(stable.displayed, '正在读取文件', reason: '150ms 内不换');
      expect(stable.pending, isTrue);
    });

    test('到点后只提交最新 wished，中间被吞掉', () {
      final DateTime base = DateTime(2026, 1, 1);
      var now = base;
      final StableText stable = StableText(
        minimumMs: 150,
        clock: () => now,
        onCommit: () {},
      );
      stable.wish('A');
      now = base.add(const Duration(milliseconds: 10));
      stable.wish('B');
      now = base.add(const Duration(milliseconds: 20));
      stable.wish('C');
      expect(stable.displayed, 'A');
      // 走到 150ms 之后
      now = base.add(const Duration(milliseconds: 200));
      stable.wish('C');
      expect(stable.displayed, 'C', reason: '到点只提交最新的 C（B 被吞）');
    });

    test('active=false（组已关闭）时不走稳定器，立刻显示', () {
      final StableText stable = StableText(minimumMs: 150, onCommit: () {});
      stable.wish('正在读取文件');
      stable.wish('已读取文件', active: false);
      expect(stable.displayed, '已读取文件');
      expect(stable.pending, isFalse);
    });
  });

  group('ProcessGroupHeader（ChatGroupSeat.tsx:93-130）', () {
    testWidgets('未关闭显示「正在读取文件」，组关闭后换成「已读取文件」', (WidgetTester tester) async {
      const ProcessActivitySummary running = ProcessActivitySummary(
        counts: <ProcessActivityCount>[ProcessActivityCount(StepActivity.read, 1)],
        running: StepActivity.read,
      );
      await tester.pumpWidget(_host(
        ProcessGroupHeader(
          group: _group(running),
          open: false,
          onToggle: () {},
        ),
      ));
      await tester.pump();
      expect(find.text('正在读取文件'), findsOneWidget);

      await tester.pumpWidget(_host(
        ProcessGroupHeader(
          group: _group(running, closed: true),
          open: false,
          onToggle: () {},
        ),
      ));
      await tester.pump();
      expect(find.text('已读取文件'), findsOneWidget, reason: 'closed 后走 processTitle');
      expect(find.text('正在读取文件'), findsNothing);
    });

    testWidgets('点组头触发 onToggle（ChatGroupSeat.tsx:117-118）', (WidgetTester tester) async {
      int taps = 0;
      const ProcessActivitySummary summary = ProcessActivitySummary(
        counts: <ProcessActivityCount>[ProcessActivityCount(StepActivity.read, 1)],
        running: StepActivity.read,
      );
      await tester.pumpWidget(_host(
        ProcessGroupHeader(
          group: _group(summary),
          open: false,
          onToggle: () => taps += 1,
        ),
      ));
      await tester.tap(find.byType(ProcessGroupHeader));
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('组体：展开时画成员、收起时不画（ChatGroupSeat.tsx:176-179）', (WidgetTester tester) async {
      const ProcessActivitySummary summary = ProcessActivitySummary(
        counts: <ProcessActivityCount>[ProcessActivityCount(StepActivity.read, 1)],
        running: StepActivity.read,
      );
      await tester.pumpWidget(_host(
        ProcessGroupView(
          group: _group(summary, closed: true),
          members: <Widget>[const Text('成员一'), const Text('成员二')],
          initiallyOpen: false,
        ),
      ));
      await tester.pump();
      expect(find.text('成员一'), findsNothing);
      expect(find.text('已读取文件'), findsOneWidget);
    });
  });

  group('TurnProcessView（TurnProcessNodeView.tsx:10-62）', () {
    testWidgets('未结束的轮不画（:18 返回 null）', (WidgetTester tester) async {
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 1,
        info: const TurnProcessInfo(turnNumber: 1),
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      await tester.pumpWidget(_host(TurnProcessView(
        seat: seat,
        info: const TurnProcessInfo(turnNumber: 1),
        onToggle: () {},
      )));
      await tester.pump();
      expect(find.text('已完成'), findsNothing);
    });

    testWidgets('已结束：显示「已完成，用时 3秒」，点标题回传 onToggle', (WidgetTester tester) async {
      const TurnProcessInfo info = TurnProcessInfo(
        turnNumber: 1,
        startedAtMs: 1000,
        endedAtMs: 4000,
      );
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 2,
        info: info,
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      int taps = 0;
      await tester.pumpWidget(_host(TurnProcessView(
        seat: seat,
        info: info,
        onToggle: () => taps += 1,
      )));
      await tester.pump();
      expect(find.text('已完成，用时 3秒'), findsOneWidget, reason: 'locale.ts:72 的「已完成，用时 」+ formatRunDuration');
      await tester.tap(find.text('已完成，用时 3秒'));
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('被中止：显示「已停止」，且不可点（:19/:45 disabled）', (WidgetTester tester) async {
      const TurnProcessInfo info = TurnProcessInfo(
        turnNumber: 2,
        startedAtMs: 1000,
        endedAtMs: 9000,
        endReasonKind: 'aborted',
      );
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 2,
        info: info,
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      int taps = 0;
      await tester.pumpWidget(_host(TurnProcessView(
        seat: seat,
        info: info,
        onToggle: () => taps += 1,
      )));
      await tester.pump();
      // 无障碍公告（TurnProcessNodeView.tsx:36 的 aria-live）与可见标签同文案，取可见的那个。
      expect(find.text('已停止'), findsNWidgets(2));
      await tester.tap(find.text('已停止').last, warnIfMissed: false);
      await tester.pump();
      expect(taps, 0, reason: 'canCollapse=false 时不绑点击');
    });

    testWidgets('出错：显示「处理失败」', (WidgetTester tester) async {
      const TurnProcessInfo info = TurnProcessInfo(
        turnNumber: 3,
        startedAtMs: 1000,
        endedAtMs: 9000,
        endReasonKind: 'error',
      );
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 2,
        info: info,
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      await tester.pumpWidget(_host(TurnProcessView(seat: seat, info: info, onToggle: () {})));
      await tester.pump();
      expect(find.text('处理失败'), findsNWidgets(2), reason: '可见标签 + 无障碍公告');
    });
  });

  group('TurnUsagePanel（TurnUsagePanel.tsx:31-110）', () {
    const TurnTokenUsage usage = TurnTokenUsage(
      uncachedInputTokens: 1200,
      outputTokens: 300,
      totalTokens: 1500,
    );

    testWidgets('触发按钮用「用量 {total}」紧凑文案，点开显示「本轮用量」明细', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const TurnUsagePanel(usage: usage)));
      await tester.pump();
      expect(find.bySemanticsLabel('用量 1.5K'), findsOneWidget);
      expect(find.text('本轮用量'), findsNothing);
      await tester.tap(find.byType(TurnUsagePanel).first);
      // 浮层第一帧只量尺寸、**不可见**（避免面板先闪到视口顶端，见 r12），
      // 第二帧才落位显示。所以这里要多等一帧。
      await tester.pump();
      await tester.pump();
      expect(find.text('本轮用量'), findsOneWidget);
      expect(find.text('未缓存输入'), findsOneWidget);
      expect(find.text('1,200 tok'), findsOneWidget);
      expect(find.text('1,500 tok'), findsOneWidget, reason: '标题行的精确总量');
    });
  });

  group('UnknownSurfaceCard（MessageItem.tsx:399-410）', () {
    testWidgets('标题是「未知 surface 事件：{type}」，默认收起，点开后出现 JSON', (WidgetTester tester) async {
      const UnknownSurface node = UnknownSurface(
        seq: 12,
        time: 1000,
        type: 'plugin/custom-thing',
        data: <String, dynamic>{'hello': 'world'},
      );
      await tester.pumpWidget(_host(const UnknownSurfaceCard(node: node)));
      await tester.pump();
      expect(find.text('▸ 未知 surface 事件：plugin/custom-thing'), findsOneWidget);
      expect(find.textContaining('hello'), findsNothing);
      await tester.tap(find.text('▸ 未知 surface 事件：plugin/custom-thing'));
      await tester.pump();
      expect(find.textContaining('"hello"'), findsOneWidget);
    });
  });

  group('unknown surface 判据（fallback.ts:19 + surface.ts:89-93）', () {
    test('只有 append surface 才进兜底，已被认领的类型不进', () {
      expect(isUnknownSurfaceEvent('tool/result', 'append', claimedByClient: false), isTrue);
      expect(isUnknownSurfaceEvent('tool/result', 'append', claimedByClient: true), isFalse);
      expect(isUnknownSurfaceEvent('tool/call', 'append', claimedByClient: false), isFalse,
          reason: 'tool/call 不是 surface 类型');
      expect(
        isUnknownSurfaceEvent('user/message', <String, dynamic>{'op': 'replace', 'startSeq': 1, 'endSeq': 2},
            claimedByClient: false),
        isFalse,
        reason: '替换副本不进兜底',
      );
      expect(isUnknownSurfaceEvent('system/message', null, claimedByClient: false), isTrue,
          reason: '旧内核不写 surfaceOp，缺省按 append（models.dart 的 isAppendOrigin 同口径）');
    });

    test('文案 locale.ts:162 逐字', () {
      expect(unknownSurfaceLabel('custom/x'), '未知 surface 事件：custom/x');
    });
  });

}
