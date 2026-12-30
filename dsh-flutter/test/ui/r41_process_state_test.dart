/// 1.9.41 三个实测 bug 的回归：
///   1) 轮次结束仍显示「正在运行命令」；
///   2) 流式正文闪屏（入场动画在重建时重播）；
///   3) 点执行过程收不起来（组体开合事实与组头不同步）。
library;

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/dsh/turn_process.dart';
import 'package:dsh_flutter/ui/motion.dart';
import 'package:dsh_flutter/ui/process_group_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) => SessionEvent(
      type: type, seq: seq, time: 1000 + seq, data: data, raw: data,
    );

/// 由「本轮是否已结束 + 成员数 + 读者选择」算出整轮 seat（与 chat_page 同参数）。
TurnProcessSeat _seat({required bool turnClosed, required int members, bool? stored}) =>
    turnProcessSeat(
      memberCount: members,
      info: turnClosed
          ? const TurnProcessInfo(turnNumber: 1, startedAtMs: 0, endedAtMs: 5000)
          : const TurnProcessInfo(turnNumber: 1),
      policy: PresentationPolicy.forMode(TranscriptViewMode.detailed),
      storedOpen: stored,
    );

Widget _group({required TurnProcessSeat seat, required List<Widget> members}) {
  final ProcessGroup g = ProcessGroup(
    key: 'g',
    turn: 't1',
    members: const <String>['a', 'b'],
    summary: const ProcessActivitySummary(counts: <ProcessActivityCount>[]),
    closed: seat.canCollapse,
  );
  return MaterialApp(
    home: Scaffold(
      body: ProcessGroupView(
        group: g,
        members: members,
        initiallyOpen: seat.effectiveOpen,
        header: ProcessGroupHeader(
          group: g,
          open: seat.effectiveOpen && seat.canCollapse,
          onToggle: () {},
        ),
      ),
    ),
  );
}

void main() {
  group('bug 1：轮次结束仍显示「正在运行命令」', () {
    test('turn/end 后仍标 running 的工具行被摘掉，组头不再是运行态文案', () {
      final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
      client.foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
      client.foldEventForTest(_ev('tool/call', 2, <String, dynamic>{'callId': 'c1', 'name': 'pwsh'}));
      expect(client.rows.single.running, isTrue, reason: '前置：工具行在跑');
      // 内核漏发 tool/result，直接收尾。
      client.foldEventForTest(_ev('turn/end', 3, <String, dynamic>{'turn': 1}));
      expect(client.turnOpen, isFalse, reason: 'turn/end 必须把本轮关掉');
      expect(client.rows.single.running, isFalse,
          reason: '轮末兜底：漏发 tool/result 时不能让界面停在运行态');
      final ProcessGroupsScan scan = scanProcessGroups(
        client.rows,
        turnClosed: (String t) => t != client.turnKey || !client.turnOpen,
      );
      final ProcessGroup group = scan.groups.values.single;
      expect(group.closed, isTrue);
      expect(group.summary.running, isNull);
      expect(
        processGroupTitle(summary: group.summary, closed: group.closed, includeDetail: true),
        isNot(contains('正在运行命令')),
      );
    });

    test('对照组：未结束 + running 工具行 → 标题就是「正在运行命令」', () {
      final ChatRow running = ChatRow(
        id: 'tool:c9',
        kind: ChatRowKind.toolCall,
        toolName: 'pwsh',
        running: true,
        turnId: 't1',
        timeMs: 1,
      );
      final ProcessGroupsScan scan =
          scanProcessGroups(<ChatRow>[running], turnClosed: (String t) => false);
      final ProcessGroup group = scan.groups.values.single;
      expect(group.closed, isFalse);
      expect(
        processGroupTitle(summary: group.summary, closed: false),
        contains('正在运行命令'),
      );
    });
  });

  group('bug 3：点执行过程收不起来', () {
    testWidgets('live 轮的组默认展开（body 可见性事实是 seat.effectiveOpen）',
        (WidgetTester tester) async {
      final TurnProcessSeat live = _seat(turnClosed: false, members: 2);
      expect(live.foldable, isFalse);
      expect(live.canCollapse, isFalse);
      expect(live.effectiveOpen, isTrue, reason: 'live 轮 foldable=false → 恒展开');
      await tester.pumpWidget(_group(seat: live, members: <Widget>[
        const Text('m1'),
        const Text('m2'),
      ]));
      await tester.pump();
      expect(find.text('m1'), findsOneWidget, reason: 'live 组体必须默认可见');
      expect(find.text('m2'), findsOneWidget);
    });

    testWidgets('轮结束后默认收起；点开真的显示、再点真的隐藏',
        (WidgetTester tester) async {
      // 宿主持有开合事实（与 chat_page 的 _turnProcessChoices 同一套）。
      bool stored = false;
      late StateSetter setOuter;
      await tester.pumpWidget(StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) {
          setOuter = setState;
          final TurnProcessSeat seat =
              _seat(turnClosed: true, members: 2, stored: stored);
          expect(seat.canCollapse, isTrue);
          return _statefulGroup(seat, stored, (bool v) {
            stored = v;
            setOuter(() {});
          });
        },
      ));
      await tester.pump();
      // 轮刚结束：默认收起（body 不可见）。
      expect(find.text('m1'), findsNothing, reason: '轮结束后默认收起');
      // 点组头 → 宿主翻转 storedOpen → seat.effectiveOpen=true → body 显示。
      await tester.tap(find.byType(ProcessGroupHeader));
      await tester.pump();
      expect(find.text('m1'), findsOneWidget, reason: '点开后必须真的显示成员');
      expect(find.text('m2'), findsOneWidget);
      // 再点 → 收起；内容必须真的消失（早先只改行距）。
      await tester.tap(find.byType(ProcessGroupHeader));
      await tester.pump();
      expect(find.text('m1'), findsNothing, reason: '收起后内容必须消失');
      expect(find.text('m2'), findsNothing);
      // 再来一轮：显示 → 隐藏，证明不是一次性巧合。
      await tester.tap(find.byType(ProcessGroupHeader));
      await tester.pump();
      expect(find.text('m1'), findsOneWidget);
    });
  });

  group('bug 2：流式正文闪屏', () {
    testWidgets('同一行 id 重建（换了 widget 实例）不会重播入场动画',
        (WidgetTester tester) async {
      ValueKey<String> key(String id) => ValueKey<String>('entrance-$id');
      // 第 1 帧：行已挂载，等动画播完（opacity 到 1）。
      await tester.pumpWidget(_entrance(key('a')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(_opacityOf(tester), 1.0);
      // 第 2 帧：模拟流式 chunk —— 新 ChatRowView 实例、**同一稳定 key**。
      await tester.pumpWidget(_entrance(key('a')));
      // 若重播，此刻 opacity 会回到 0 附近。
      await tester.pump(const Duration(milliseconds: 1));
      expect(_opacityOf(tester), 1.0, reason: '重建不该重播淡入');
      // 换一个行 id（真正的新行）才播动画。
      await tester.pumpWidget(_entrance(key('b')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(_opacityOf(tester), lessThan(1.0), reason: '新行才播入场');
    });
  });
}

Widget _statefulGroup(TurnProcessSeat seat, bool stored, void Function(bool) onToggle) {
  final ProcessGroup g = ProcessGroup(
    key: 'g',
    turn: 't1',
    members: const <String>['a', 'b'],
    summary: const ProcessActivitySummary(counts: <ProcessActivityCount>[]),
    closed: seat.canCollapse,
  );
  return MaterialApp(
    home: Scaffold(
      body: ProcessGroupView(
        group: g,
        members: const <Widget>[Text('m1'), Text('m2')],
        initiallyOpen: seat.effectiveOpen,
        header: ProcessGroupHeader(
          group: g,
          open: seat.effectiveOpen && seat.canCollapse,
          onToggle: () => onToggle(!stored),
        ),
      ),
    ),
  );
}

Widget _entrance(ValueKey<String> key) => MaterialApp(
      home: Scaffold(
        body: RowEntrance(key: key, child: const Text('正文流式')),
      ),
    );

/// 从 Opacity 读到当前入场动画的透明度。
double _opacityOf(WidgetTester tester) {
  final Opacity o = tester.widget<Opacity>(
    find.descendant(of: find.byType(RowEntrance), matching: find.byType(Opacity)).first,
  );
  return o.opacity;
}