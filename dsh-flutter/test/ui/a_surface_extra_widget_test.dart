/// 批次 A 的渲染接线：ChatRowView 能把 unknownSurface 行画成 JSON 卡、
/// 把用户行的附加块画进气泡。
///
/// 原版依据：`chat/MessageItem.tsx:398-410`（UnknownNodeView）、
/// `conversation-nodes/fallback.ts:16-33`、`chat/UserContent.tsx:47-52`。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/unknown_surface.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

void main() {
  testWidgets('unknownSurface 行画成「未知 surface 事件：{type}」的 JSON 卡', (
    WidgetTester tester,
  ) async {
    const UnknownSurface node = UnknownSurface(
      seq: 5,
      time: 1234,
      type: 'developer/message',
      data: <String, dynamic>{'k': 'v'},
    );
    final ChatRow row = ChatRow(
      id: 'u:unknown:5',
      kind: ChatRowKind.unknownSurface,
      unknownSurface: node,
      timeMs: 1234,
    );
    await tester.pumpWidget(_host(ChatRowView(row: row)));
    expect(
      find.textContaining('未知 surface 事件：developer/message'),
      findsWidgets,
      reason: 'MessageItem.tsx:404 + locale.ts:162',
    );
  });

  testWidgets('unknownSurface 行缺载荷时不画（fallback.ts:30-32 的 state 缺席）', (
    WidgetTester tester,
  ) async {
    final ChatRow row = ChatRow(
      id: 'u:unknown:6',
      kind: ChatRowKind.unknownSurface,
    );
    await tester.pumpWidget(_host(ChatRowView(row: row)));
    expect(find.textContaining('未知 surface 事件'), findsNothing);
  });

  testWidgets('用户行把附加块画进气泡（UserContent.tsx:49-51 的「附加内容块」）', (
    WidgetTester tester,
  ) async {
    final ChatRow row = ChatRow(
      id: 'u:7',
      kind: ChatRowKind.user,
      text: '看这个',
      userExtraBlocks: <Map<String, dynamic>>[
        <String, dynamic>{'type': 'custom-plugin-block', 'a': 1},
      ],
    );
    await tester.pumpWidget(_host(ChatRowView(row: row)));
    expect(find.text('看这个'), findsOneWidget);
    expect(
      find.textContaining('附加内容块'),
      findsWidgets,
      reason: 'locale.ts:130 + UserContent.tsx:50',
    );
  });

  testWidgets('用户行没有附加块时不画附加卡（extraBlocks 空表）', (WidgetTester tester) async {
    final ChatRow row = ChatRow(
      id: 'u:8',
      kind: ChatRowKind.user,
      text: '只有正文',
    );
    await tester.pumpWidget(_host(ChatRowView(row: row)));
    expect(find.text('只有正文'), findsOneWidget);
    expect(find.textContaining('附加内容块'), findsNothing);
  });
}
