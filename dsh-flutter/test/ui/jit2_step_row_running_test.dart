/// H1：`StepProcessRow` 的尺寸动画应由**真正的执行态**（`running`）门控，
/// 而不是 `preparing`（后者只是「还没到 tool/call」的文案阶段）。
library;
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/step_process_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(body: SingleChildScrollView(child: child)),
    );

void main() {
  testWidgets('running=true 时不包 AnimatedSize（执行中内容会增长）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(const StepProcessRow(
      activity: StepActivity.thinking,
      running: true,
      body: Text('成员行 A'),
    )));
    await tester.pump();
    await tester.tap(find.textContaining('正在分析请求').first);
    await tester.pump();
    expect(find.byType(AnimatedSize), findsNothing);
  });

  testWidgets('running=false 时保留 AnimatedSize（开合动画）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(const StepProcessRow(
      activity: StepActivity.thinking,
      running: false,
      body: Text('成员行 A'),
    )));
    await tester.pump();
    await tester.tap(find.textContaining('正在分析请求').first);
    await tester.pump();
    expect(find.byType(AnimatedSize), findsOneWidget);
  });

  testWidgets('preparing 只管文案：preparing=true 且 running=false 仍有动画', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(const StepProcessRow(
      activity: StepActivity.thinking,
      preparing: true,
      running: false,
      body: Text('成员行 A'),
    )));
    await tester.pump();
    await tester.tap(find.textContaining('正在分析请求').first);
    await tester.pump();
    expect(find.byType(AnimatedSize), findsOneWidget,
        reason: 'preparing 不该再门控动画（它只影响文案）');
  });
}
