/// 思考块展开交互的行为证据：**流式期间也能点开、并且点开后不被重建/落盘重置**。
///
/// 原版依据（packages/client/ui-chat/src/client/chat/）：
///   * ReasoningRow.tsx:103-105 `expandable / expandOnRowClick / onToggle={toggle}`
///     —— 整行可点，且**没有任何 running 门控**，流式期间同样能展开；
///   * ReasoningRow.tsx:59 `const { expanded, toggle } = useDisclosure()`
///     + use-disclosure.ts:11-21 —— 展开态是**组件的本地状态**，只在
///     `version` 变化（换 Turn）时才重置；
///   * ReasoningRow.tsx:78-82 —— 展开后渲染完整 reasoning（不是摘要）。
///
/// 手机端的两个坑，各用一条用例钉住：
///   1) 流式每个 delta 都换一个新的 ChatRow 对象、重建 widget —— 展开态不能被冲掉；
///   2) 落盘时客户端把 `rs:<attemptId>` 行就地改名成 `r:<seq>`
///      （dsh/client.dart:1255-1266），Flutter 的 ValueKey 随之换 Element、
///      State 重建 —— 展开态必须跨这次改名交接过去。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 只渲染一个思考行（不进 ChatPage，避免把整页副作用带进单测）。
Widget _host(ChatRow row) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(width: 360, child: ChatRowView(row: row)),
      ),
    );

/// 展开体是 SelectableText；折叠态不存在，所以「有没有」就是展开/折叠。
String _expanded(WidgetTester tester) => tester
    .widgetList<SelectableText>(find.byType(SelectableText))
    .map((SelectableText t) => t.data ?? '')
    .join('|');

void main() {
  testWidgets('流式期间点整行可以展开，且后续 rebuild 不重置展开态', (WidgetTester tester) async {
    ChatRow row = ChatRow(
      id: 'rs:a1',
      kind: ChatRowKind.reasoning,
      reasoning: '甲段首行\n甲段正文\n\n乙段还在写',
      running: true,
      turnId: 't1',
    );
    await tester.pumpWidget(_host(row));
    await tester.pump();
    // 流式期间默认折叠（原版也是 initially collapsed，use-disclosure.ts:11 注释）。
    expect(_expanded(tester), isEmpty, reason: '初始应当折叠');

    // 点「思考」标题（整行可点，不只是标题文字）。
    await tester.tap(find.text('思考'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_expanded(tester), contains('乙段还在写'), reason: '流式中也必须能点开');

    // 模拟流式再推 5 个 delta：每帧都是新的 ChatRow 对象 + 全新 widget 实例。
    for (int i = 0; i < 5; i++) {
      row = ChatRow(
        id: row.id,
        kind: ChatRowKind.reasoning,
        reasoning: '${row.reasoning}字',
        running: true,
        turnId: 't1',
      );
      await tester.pumpWidget(_host(row));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(_expanded(tester), contains('乙段还在写字字字字字'),
        reason: '流式重建不能把用户的展开选择冲掉');
    // 再点一次应当能折回（流式中折叠同样要生效）。
    await tester.tap(find.text('思考'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_expanded(tester), isEmpty, reason: '流式中点第二次应当折回');
  });

  testWidgets('落盘改名 rs: -> r: 后展开态交接（不自己折回去）', (WidgetTester tester) async {
    await tester.pumpWidget(_host(ChatRow(
      id: 'rs:a2',
      kind: ChatRowKind.reasoning,
      reasoning: '甲段首行\n甲段正文\n\n乙段还在写',
      running: true,
      turnId: 't2',
    )));
    await tester.pump();
    await tester.tap(find.text('思考'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_expanded(tester), contains('乙段还在写'));

    // assistant/message 落盘：同下标换成持久 id 的行（dsh/client.dart:1255-1266）。
    await tester.pumpWidget(_host(ChatRow(
      id: 'r:42',
      kind: ChatRowKind.reasoning,
      reasoning: '甲段首行\n甲段正文\n\n乙段全部写完',
      running: false,
      turnId: 't2',
    )));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_expanded(tester), contains('乙段全部写完'),
        reason: '落盘换 id 不能把已展开的思考块自己折回去');
  });

  testWidgets('用户没点过时落盘后仍然折叠（交接不能凭空展开）', (WidgetTester tester) async {
    await tester.pumpWidget(_host(ChatRow(
      id: 'rs:a3',
      kind: ChatRowKind.reasoning,
      reasoning: '甲段首行\n甲段正文\n\n乙段还在写',
      running: true,
      turnId: 't3',
    )));
    await tester.pump();
    await tester.pumpWidget(_host(ChatRow(
      id: 'r:43',
      kind: ChatRowKind.reasoning,
      reasoning: '甲段首行\n甲段正文\n\n乙段全部写完',
      running: false,
      turnId: 't3',
    )));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_expanded(tester), isEmpty, reason: '没点过就应当保持折叠');
  });
}
