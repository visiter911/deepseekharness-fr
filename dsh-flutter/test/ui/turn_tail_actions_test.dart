/// 轮末动作行的行为证据：**一轮多条 assistant 行时，只有收尾那条挂动作行**。
///
/// 原版依据（packages/client/ui-chat/src/client/chat/）：
///   * `AssistantMarkdown.tsx` 全文**从不使用** `css.actions`
///     （只用 css.root:149 / css.body:150 / css.stopped:154）—— 助手正文组件
///     自身没有动作行；
///   * 唯一挂载点是轮末 `TurnTailNodeView.tsx:64-78` 的 MessageIconActions，
///     `closing` 由 `conversation-nodes/turn-tail.ts:70-76` 取
///     `finalized.findLast(hasText)`，即本轮最后一条有正文的助手消息；
///   * `ChatView.module.css:95-98` 给「response 的下一行」12px，加上
///     `TurnTailNodeView.module.css:7-12` 的 margin-top 4 = **16**，
///     这才是正文到动作行的真实距离；
///   * `MessageIconActions.module.css:1-3` 明写偏移归父模块（组件自身无 margin），
///     所以调用方与组件不能各加一遍（早先就这样，实测成了 32）。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(ChatRow row, {bool tail = false}) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(width: 360, child: ChatRowView(row: row, isTurnTail: tail)),
      ),
    );

ChatRow _assistant(String text) => ChatRow(
      id: 'a:1',
      kind: ChatRowKind.assistant,
      text: text,
      turnId: 't1',
      timeMs: 1000,
    );

void main() {
  testWidgets('非轮末行不挂动作行（一轮多 step 时前面的行没有）', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_assistant('第一步')));
    await tester.pump();
    expect(find.bySemanticsLabel('复制'), findsNothing);
    expect(find.bySemanticsLabel('已复制'), findsNothing);
  });

  testWidgets('轮末行挂动作行', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_assistant('最终回答'), tail: true));
    await tester.pump();
    expect(find.bySemanticsLabel('复制'), findsOneWidget);
  });

  testWidgets('正文到动作行 16（原版 12 gap + 4 actions margin），且不重复叠加', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(_host(_assistant('正文'), tail: true));
    await tester.pump();
    final body = tester.getRect(find.byType(MarkdownBody));
    final action = tester.getRect(find.bySemanticsLabel('复制'));
    // 早先调用方(top:16)与组件自身(top:16)各加一遍，实测 32；原版是 12+4=16。
    expect(action.top - body.bottom, closeTo(16, 0.01));
  });
}
