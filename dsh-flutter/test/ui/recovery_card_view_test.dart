/// 会话恢复卡渲染单测（RecoveryCard.tsx / module.css 的行为）。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/recovery_card.dart';
import 'package:dsh_flutter/ui/recovery_card_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child, {double width = 360}) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: width,
          height: 640,
          child: Stack(children: <Widget>[child]),
        ),
      ),
    );

AutoResumeView _view({
  String previousRun = 'settled',
  int selectionLimit = 10,
  List<AutoResumeItem> items = const <AutoResumeItem>[],
  List<AutoResumeEarlierRun> runs = const <AutoResumeEarlierRun>[],
}) => AutoResumeView(
      previousRun: previousRun,
      selectionLimit: selectionLimit,
      items: items,
      earlierRuns: runs,
    );

RecoveryCard _card(
  AutoResumeView? view, {
  Future<bool> Function(AutoResumeDecision)? onDecide,
}) =>
    RecoveryCard(
      view: view,
      onDecide: onDecide ?? (AutoResumeDecision d) async => true,
    );

void main() {
  testWidgets('没有内容时整卡不显示（RecoveryCard.tsx:277）', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_card(_view())));
    await tester.pump();
    expect(find.text('会话恢复'), findsNothing);
    expect(find.textContaining('继续'), findsNothing);
  });

  testWidgets('一个待决定会话：标题 + hint + 复选框 + 两个动作', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_card(_view(items: const <AutoResumeItem>[
      AutoResumeItem(sessionId: 's1', status: AutoResumeStatus.awaitingDecision, title: '会话一'),
    ]))));
    await tester.pump();
    expect(find.text('1 个会话因重启中断'), findsOneWidget);
    expect(find.text('继续时会告知模型发生过重启'), findsOneWidget);
    expect(find.text('会话一'), findsOneWidget);
    expect(find.text('继续所选（1）'), findsOneWidget);
    expect(find.text('全部不继续'), findsOneWidget);
    // 只有一个会话时不显示「全选」（RecoveryCard.tsx:167）。
    expect(find.text('全选'), findsNothing);
  });

  testWidgets('两个会话：显示全选；取消一个后标题计数变 1', (WidgetTester tester) async {
    final List<AutoResumeDecision> sent = <AutoResumeDecision>[];
    await tester.pumpWidget(_host(_card(
      _view(items: const <AutoResumeItem>[
        AutoResumeItem(sessionId: 's1', status: AutoResumeStatus.awaitingDecision, title: '甲'),
        AutoResumeItem(sessionId: 's2', status: AutoResumeStatus.awaitingDecision, title: '乙'),
      ]),
      onDecide: (AutoResumeDecision d) async {
        sent.add(d);
        return true;
      },
    )));
    await tester.pump();
    expect(find.text('2 个会话因重启中断'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('继续所选（2）'), findsOneWidget);
    await tester.tap(find.text('乙'));
    await tester.pump();
    expect(find.text('继续所选（1）'), findsOneWidget);
    await tester.tap(find.text('继续所选（1）'));
    await tester.pump();
    expect(sent.single.resume, <String>['s1']);
    expect(sent.single.dismiss, isEmpty);
  });

  testWidgets('超过 selectionLimit 时只能全部/全部不继续', (WidgetTester tester) async {
    final List<AutoResumeItem> many = List<AutoResumeItem>.generate(
      11,
      (int i) => AutoResumeItem(
        sessionId: 's$i',
        status: AutoResumeStatus.awaitingDecision,
        title: '会话$i',
      ),
    );
    await tester.pumpWidget(_host(_card(_view(items: many))));
    await tester.pump();
    expect(find.text('会话较多，只能全部继续或全部不继续'), findsOneWidget);
    expect(find.text('全部继续'), findsOneWidget);
    expect(find.text('全选'), findsNothing);
    expect(find.textContaining('继续所选'), findsNothing);
  });

  testWidgets('进度：失败行显示本地化原因，结束且有失败时显示「关闭」', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_card(_view(items: const <AutoResumeItem>[
      AutoResumeItem(sessionId: 's1', status: AutoResumeStatus.resumed, title: '甲'),
      AutoResumeItem(
        sessionId: 's2',
        status: AutoResumeStatus.failed,
        title: '乙',
        errorCode: 'session/writer-held',
      ),
    ]))));
    await tester.pump();
    expect(find.text('已继续 1/2 个会话，1 个失败'), findsOneWidget);
    expect(find.text('另一个应用实例正在使用此会话'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
  });

  testWidgets('较早运行报告：标题带时间，关闭发 acknowledge', (WidgetTester tester) async {
    final List<AutoResumeDecision> sent = <AutoResumeDecision>[];
    await tester.pumpWidget(_host(_card(
      _view(runs: <AutoResumeEarlierRun>[
        AutoResumeEarlierRun(
          runId: 'r1',
          startedAt: DateTime(2026, 12, 15, 7, 8).millisecondsSinceEpoch,
          items: const <AutoResumeReportItem>[
            AutoResumeReportItem(sessionId: 's9', status: AutoResumeStatus.resumed),
          ],
        ),
      ]),
      onDecide: (AutoResumeDecision d) async {
        sent.add(d);
        return true;
      },
    )));
    await tester.pump();
    expect(find.text('2026年12月15日 07:08 重启后的恢复'), findsOneWidget);
    expect(find.text('已继续 1 个会话'), findsOneWidget, reason: '报告摘要');
    expect(find.text('未命名会话'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pump();
    expect(sent.single.acknowledge, <String>['r1']);
    expect(sent.single.resume, isEmpty);
  });

  testWidgets('决定失败（返回 false）后控件恢复可用', (WidgetTester tester) async {
    var calls = 0;
    await tester.pumpWidget(_host(_card(
      _view(items: const <AutoResumeItem>[
        AutoResumeItem(sessionId: 's1', status: AutoResumeStatus.awaitingDecision, title: '甲'),
      ]),
      onDecide: (AutoResumeDecision d) async {
        calls += 1;
        return false;
      },
    )));
    await tester.pump();
    await tester.tap(find.text('全部不继续'));
    await tester.pump();
    // 仍可再次点（没被永久禁用）。
    await tester.tap(find.text('全部不继续'));
    await tester.pump();
    expect(calls, 2);
  });

  testWidgets('窄屏（<480）卡片横跨窗口：控件宽度接近 360', (WidgetTester tester) async {
    await tester.pumpWidget(_host(
      _card(_view(items: const <AutoResumeItem>[
        AutoResumeItem(sessionId: 's1', status: AutoResumeStatus.awaitingDecision, title: '甲'),
      ])),
      width: 360,
    ));
    await tester.pump();
    // 窄屏时卡片左右各 12（RecoveryCard.module.css:224-230），所以容器宽接近 360。
    final Rect panel = tester.getRect(find.byType(RecoveryCard));
    expect(panel.width, greaterThan(320), reason: '窄屏横跨窗口（left/right 12）');
    expect(panel.left, closeTo(0, 1));
  });
}
