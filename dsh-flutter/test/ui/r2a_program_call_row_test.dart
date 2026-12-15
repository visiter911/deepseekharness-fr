/// 批次 r2a 渲染层：A3（压缩进行中三态行）、A7（CommandStatusRow）、
/// A8/A9/A10/A34（程序调用头行、子调用限流、源码行、Verbose 强制展开）。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/compaction_card.dart';
import 'package:dsh_flutter/ui/r2a_program_call_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: ChatMetricsScope(
          metrics: ChatMetrics.forWidth(360),
          child: SizedBox(
            width: 360,
            child: Align(alignment: Alignment.topLeft, child: child),
          ),
        ),
      ),
    );

ChatRow _program({int subcalls = 0, bool failed = false, bool running = false}) {
  String args = '{"code":"print(1)"}';
  if (subcalls > 0) {
    // 让子调用共享一个活动（全 read），便于断言标题；数量按需补齐。
    final String body = List<String>.generate(subcalls, (int i) => '{"name":"read"}').join(',');
    args = '{"code":"print(1)","subCalls":[$body]}';
  }
  return ChatRow(
    id: 'tool:1',
    kind: ChatRowKind.toolCall,
    toolName: 'run_code',
    toolArgs: args,
    toolResult: '输出',
    running: running,
    failed: failed,
    turnId: 't1',
  );
}

void main() {
  group('A3 压缩进行中三态行（rc2 MessageItem.tsx:423-429）', () {
    CompactionCardData card(CompactionProgress progress) =>
        CompactionProgressCard(progress);

    testWidgets('running：标题 compact + 「正在压缩…」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(CompactionCardView(
        data: card(const CompactionProgress.running(anchorSeq: 5)),
      )));
      await tester.pump();
      expect(find.text('compact'), findsOneWidget, reason: 'message.compaction.commandTitle');
      expect(find.text(kCompactionRunning), findsOneWidget);
    });

    testWidgets('interrupted：「任务已停止」按错误态画', (WidgetTester tester) async {
      await tester.pumpWidget(_host(CompactionCardView(
        data: card(const CompactionProgress.interrupted(anchorSeq: 5)),
      )));
      await tester.pump();
      expect(find.text(kTaskStopped), findsOneWidget, reason: 'message.taskStopped = 任务已停止');
    });

    testWidgets('ended 无 error：摘要「已完成」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(CompactionCardView(
        data: card(const CompactionProgress.ended(anchorSeq: 5)),
      )));
      await tester.pump();
      expect(find.text(kCommandDone), findsOneWidget);
    });

    testWidgets('ended 带多行 error：可展开，展开体出现 error 全文', (WidgetTester tester) async {
      const String error = '第一行\n第二行';
      await tester.pumpWidget(_host(CompactionCardView(
        data: card(const CompactionProgress.ended(anchorSeq: 5, error: error)),
      )));
      await tester.pump();
      expect(find.text(error), findsOneWidget, reason: '摘要显示 error 首行整串');
      await tester.tap(find.text(error));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text(error), findsNWidgets(2), reason: '展开体里是同一段 error 全文');
    });
  });

  group('A8 程序调用头行（rc2 ProgramCallRow.tsx:73-137）', () {
    testWidgets('共享活动 → 标题「读取文件」+ ×N + 描述', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProgramCallRow(
        toolName: 'run_code',
        description: '列目录',
        phase: 'ok',
        subCallNames: const <String>['read', 'read'],
        body: const Text('正文'),
      )));
      await tester.pump();
      expect(find.text('读取文件'), findsOneWidget);
      expect(find.text('×2'), findsOneWidget);
      expect(find.text('列目录'), findsOneWidget);
      expect(find.text('正文'), findsNothing);
    });

    testWidgets('无子调用 → 描述当标题', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const ProgramCallRow(
        toolName: 'run_code',
        description: 'print(1)',
        phase: 'ok',
        subCallNames: <String>[],
      )));
      await tester.pump();
      expect(find.text('print(1)'), findsOneWidget);
    });

    testWidgets('失败：尾缀「失败」；中断：尾缀「已停止」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const ProgramCallRow(
        toolName: 'run_code',
        description: 'print(1)',
        phase: 'error',
        subCallNames: <String>[],
      )));
      await tester.pump();
      expect(find.text('失败'), findsOneWidget);

      await tester.pumpWidget(_host(const ProgramCallRow(
        toolName: 'run_code',
        description: 'print(1)',
        phase: 'stopped',
        subCallNames: <String>[],
      )));
      await tester.pump();
      expect(find.text('已停止'), findsOneWidget);
    });

    testWidgets('点标题展开正文（原版 expandOnRowClick）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const ProgramCallRow(
        toolName: 'run_code',
        description: 'print(1)',
        phase: 'ok',
        subCallNames: <String>[],
        body: Text('正文'),
      )));
      await tester.pump();
      await tester.tap(find.text('print(1)'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('正文'), findsOneWidget);
    });

    testWidgets('A34 Verbose：强制展开且不可折叠', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const ProgramCallRow(
        toolName: 'run_code',
        description: 'print(1)',
        phase: 'ok',
        subCallNames: <String>[],
        open: true,
        collapsible: false,
        body: Text('正文'),
      )));
      await tester.pump();
      expect(find.text('正文'), findsOneWidget);
      // 不可折叠：点标题不会收起正文。
      await tester.tap(find.text('print(1)'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('正文'), findsOneWidget);
    });
  });

  group('A9 子调用限流行（rc2 ToolCallTree.tsx:59-112）', () {
    testWidgets('超过 24 条：先列 20 条 + 「显示更多（已折叠 N 项）」，点一次翻倍', (
      WidgetTester tester,
    ) async {
      // 20 行 + 省略行超出 600 高的测试画布，套一层可滚容器（真实界面在列表里）。
      await tester.pumpWidget(_host(SingleChildScrollView(
        child: SubCallList(
          total: 25,
          builder: (int i) => Text('行$i'),
        ),
      )));
      await tester.pump();
      expect(find.text('行0'), findsOneWidget);
      expect(find.text('行19'), findsOneWidget);
      expect(find.text('行20'), findsNothing);
      expect(find.text('显示更多（已折叠 5 项）'), findsOneWidget);

      await tester.tap(find.text('显示更多（已折叠 5 项）'));
      await tester.pump();
      expect(find.text('行24'), findsOneWidget);
      expect(find.text('显示更多（已折叠 5 项）'), findsNothing,
          reason: '翻倍到 40 > 25，全部列出');
    });

    testWidgets('不超过 24 条：全列且没有省略行', (WidgetTester tester) async {
      await tester.pumpWidget(_host(SubCallList(
        total: 3,
        builder: (int i) => Text('行$i'),
      )));
      await tester.pump();
      expect(find.text('行2'), findsOneWidget);
      expect(find.textContaining('显示更多'), findsNothing);
    });
  });

  group('A8/A10/A34 ChatRowView 分流', () {
    testWidgets('run_code 走程序头行（有子调用时标题是活动名）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ChatRowView(row: _program(subcalls: 3))));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('读取文件'), findsOneWidget);
      expect(find.text('×3'), findsOneWidget);
    });

    testWidgets('A34 programCallsForcedOpen：正文已展开', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ChatRowView(
        row: _program(subcalls: 2),
        programCallsForcedOpen: true,
      )));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('读取文件'), findsOneWidget);
    });

    testWidgets('非程序工具仍走通用工具行（不出现程序头行）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ChatRowView(
        row: ChatRow(
          id: 'tool:2',
          kind: ChatRowKind.toolCall,
          toolName: 'pwsh',
          toolArgs: '{"command":"dir"}',
          toolResult: 'out',
          turnId: 't1',
        ),
      )));
      await tester.pump();
      expect(find.byType(ProgramCallRow), findsNothing);
    });
  });
}
