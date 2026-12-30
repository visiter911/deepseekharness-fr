import 'package:dsh_flutter/dsh/models.dart' show ChatRow, ChatRowKind;
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _row(String text, {required bool running}) => MaterialApp(
      home: Scaffold(
        body: ChatRowView(
          row: ChatRow(
            id: 'a:1',
            kind: ChatRowKind.assistant,
            text: text,
            running: running,
          ),
        ),
      ),
    );

void main() {
  testWidgets('流式（running）时正文 MarkdownBody 关闭选区层', (WidgetTester tester) async {
    await tester.pumpWidget(_row('正在输出', running: true));
    await tester.pump(const Duration(milliseconds: 50));
    final MarkdownBody body = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    expect(body.selectable, isFalse, reason: '流式期间不建 SelectableText 子树');
    expect(body.contextMenuBuilder, isNull, reason: '不可选时不给引用菜单');
  });

  testWidgets('轮末（settled）正文恢复选区层与引用菜单', (WidgetTester tester) async {
    await tester.pumpWidget(_row('已完成', running: false));
    await tester.pump(const Duration(milliseconds: 50));
    final MarkdownBody body = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    expect(body.selectable, isTrue, reason: 'settled 后可选中/复制');
  });

  testWidgets('running → settled 的切换也生效（同一行对象更新）', (WidgetTester tester) async {
    await tester.pumpWidget(_row('流式', running: true));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.widget<MarkdownBody>(find.byType(MarkdownBody)).selectable, isFalse);
    await tester.pumpWidget(_row('流式完成', running: false));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.widget<MarkdownBody>(find.byType(MarkdownBody)).selectable, isTrue);
  });

  testWidgets('60 个 chunk：流式期间树上只有一份 MarkdownBody、且每次都不可选',
      (WidgetTester tester) async {
    await tester.pumpWidget(_row('a', running: true));
    await tester.pump(const Duration(milliseconds: 200));
    for (int i = 1; i <= 60; i++) {
      await tester.pumpWidget(_row('a' * (i + 1), running: true));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(tester.widget<MarkdownBody>(find.byType(MarkdownBody)).selectable, isFalse);
    }
  });

  test('引用菜单纯函数回归：选中非空出两条（复制为 Markdown + 引用文本）', () {
    final List<ContextMenuButtonItem> items = ChatRowView.quoteMenuButtons(
      selected: 'hello',
      markdown: '**hello**',
      baseItems: const <ContextMenuButtonItem>[],
      onQuote: (_) {},
    );
    expect(items.length, 2);
    expect(items.first.label, isNotNull);
    expect(items.last.label, isNotNull);
    // 空白选区不追加任何按钮。
    final List<ContextMenuButtonItem> empty = ChatRowView.quoteMenuButtons(
      selected: '   ',
      markdown: '',
      baseItems: const <ContextMenuButtonItem>[],
      onQuote: (_) {},
    );
    expect(empty, isEmpty);
  });
}