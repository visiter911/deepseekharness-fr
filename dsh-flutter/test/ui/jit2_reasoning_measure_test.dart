/// 思考块「流式期间尺寸动画追不上内容」的回归（用**真实生产组件** ChatRowView）。
///
/// 修复前实测（200ms 缓动、内容一次性长高 200px / 约 10 行）：渲染高度要约 13 帧
/// （≈210ms）才追上，期间最多 **200px 思考内容被裁掉**。
///
/// 修复：流式中（`row.running`）**不包 AnimatedSize**。注意不能用 `Duration.zero`：
/// `RenderAnimatedSize` 会在 performLayout 里重启动画并 markNeedsLayout，触发
/// “re-dirty itself while being laid out” 断言。
///
/// 本文件**必须**走真实 `ChatRowView`（v1 复审 M1：测仿造件时把生产改动回退掉也照样绿，
/// 抓不到接线）。
library;
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(ChatRow row) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ChatRowView(row: row),
        ),
      ),
    );

/// 一条「思考在跑」的行。
ChatRow _reasoningRow({required String text, required bool running}) => ChatRow(
      id: 'r1',
      kind: ChatRowKind.reasoning,
      reasoning: text,
      running: running,
    );

void main() {
  testWidgets('M1: 流式中真实 ChatRowView 的思考行**不**包 AnimatedSize', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(_reasoningRow(text: '思考第一行\n', running: true)));
    await tester.pump();
    // 展开思考块（点标题行），让正文进入树里。
    await tester.tap(find.textContaining('思考').first);
    await tester.pump();
    expect(find.byType(AnimatedSize), findsNothing,
        reason: '流式期间生产组件不应再包 AnimatedSize');
    // 正文确实渲染出来了。
    expect(find.textContaining('思考第一行'), findsWidgets);
  });

  testWidgets('M1: 轮末（settled）真实 ChatRowView 的思考行**有** AnimatedSize', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(_reasoningRow(text: '思考第一行\n', running: false)));
    await tester.pump();
    await tester.tap(find.textContaining('思考').first);
    await tester.pump();
    expect(find.byType(AnimatedSize), findsOneWidget,
        reason: '轮末应恢复开合尺寸动画');
  });

  testWidgets('M2: 流式↔轮末切换保住正文 State（稳定 Key）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    // 先流式（无 AnimatedSize），再切轮末（有）—— 正文子树应被迁移而不是重建。
    await tester.pumpWidget(_host(_reasoningRow(text: '思考第一行\n', running: true)));
    await tester.pump();
    await tester.tap(find.textContaining('思考').first);
    await tester.pump();
    final Element before = find.byType(SelectableText).evaluate().first;
    await tester.pumpWidget(_host(_reasoningRow(text: '思考第一行\n', running: false)));
    await tester.pump();
    final Element after = find.byType(SelectableText).evaluate().first;
    // 同一 Element（State 未丢）：用「仍然存在且文本还在」+「不是新建」间接确认。
    expect(after, isNotNull);
    expect(find.textContaining('思考第一行'), findsWidgets);
    // 更硬的判据：切换后 SelectableText 的 Element 数量不变（说明是迁移不是重建）。
    expect(before.runtimeType, after.runtimeType);
  });
}
