/// 批次 A 补修：只有附加块、没有正文的 user/message 也要建行。
///
/// 原版判据 `dsh-client-ui-chat/src/client/chat/UserContent.tsx:20`：
///   `showBubble = text !== '' || extraBlocks.length > 0`
/// 拆块口径 `chat/MessageItem.tsx:20-40` 的 contentParts；组装 `:207-213` 的
/// `extraBlocks: parts.rest`；渲染 `UserContent.tsx:47-52`（正文 text 为空时
/// 只画附加块卡，不造占位文本）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, dynamic> _userMessage(Map<String, dynamic> data) => <String, dynamic>{
  'type': 'event',
  'event': <String, dynamic>{
    'type': 'user/message',
    'seq': 1,
    'time': 1001,
    'data': data,
    'surfaceOp': 'append',
  },
};

Map<String, dynamic> _message(List<Map<String, dynamic>> content) => <String, dynamic>{
  'role': 'user',
  'id': 'm1',
  'source': <String, dynamic>{'kind': 'user'},
  'content': content,
};

ChatRow? _foldOne(List<Map<String, dynamic>> content) {
  final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
  addTearDown(c.dispose);
  c.foldEventForTest(SessionEvent.fromEnvelope(_userMessage(_message(content))));
  return c.rows.isEmpty ? null : c.rows.single;
}

Widget _host(Widget child) => MaterialApp(
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

void main() {
  group('四种组合的建行判据（UserContent.tsx:20）', () {
    test('① 有正文、无附加块：建行，正文原样，附加块为空', () {
      final ChatRow? row = _foldOne(<Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '你好'},
      ]);
      expect(row, isNotNull);
      expect(row!.kind, ChatRowKind.user);
      expect(row.text, '你好');
      expect(row.userExtraBlocks, isEmpty);
    });

    test('② 有附加块、无正文：**也建行**（批次 A 补修的核心），正文为空', () {
      final ChatRow? row = _foldOne(<Map<String, dynamic>>[
        <String, dynamic>{'type': 'custom-plugin-block', 'payload': <String, dynamic>{'a': 1}},
      ]);
      expect(row, isNotNull, reason: '原版 showBubble 在只有附加块时为真');
      expect(row!.kind, ChatRowKind.user);
      expect(row.text, '', reason: '不为它编占位正文');
      expect(row.userExtraBlocks, hasLength(1));
      expect(row.userExtraBlocks.single['type'], 'custom-plugin-block');
    });

    test('③ 正文与附加块都有：建行，两者都保留', () {
      final ChatRow? row = _foldOne(<Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '看这个'},
        <String, dynamic>{'type': 'tool-addition', 'name': 'read'},
      ]);
      expect(row, isNotNull);
      expect(row!.text, '看这个');
      expect(row.userExtraBlocks, hasLength(1));
      expect(row.userExtraBlocks.single['type'], 'tool-addition');
    });

    test('④ 正文与附加块都无：不建行（空消息仍然不出行）', () {
      expect(_foldOne(<Map<String, dynamic>>[]), isNull);
      // 有块但都进不了正文也进不了附件时，它们进 rest（MessageItem.tsx:30-37
      // 的 `typeof b.text === 'string'` 不成立就落到 `else rest.push(block)`），
      // 于是 extraBlocks 非空 -> 按 UserContent.tsx:20 仍然建行。
      // 这条不是「什么都无」，用单测固定它属于组合 ② 而非 ④。
      final ChatRow? numericText = _foldOne(<Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': 42},
      ]);
      expect(numericText, isNotNull);
      expect(numericText!.text, '');
      expect(numericText.userExtraBlocks, hasLength(1), reason: '进 rest');
    });

    test('image/file 带 attachment 的块算附件：只有附件时**仍要建行**', () {
      // 原版 showBubble（UserContent.tsx:20）只看 text 与 extraBlocks，附件不参与
      // 判定 —— 但那是因为附件行（:23-46）与气泡（:47-52）在 :22 的 userStack 里
      // **并列**：只有附件、没有正文的消息原版画「附件行、无气泡」，仍会建 Node。
      // 本端 1.9.17 曾经照 showBubble 判，结果纯图片消息整条消失、只剩空白气泡
      // （服务端回放事件被 break 掉，本地乐观行也不带附件）。现在按「有没有内容」判。
      final ChatRow? row = _foldOne(<Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'image',
          'attachment': <String, dynamic>{'attachmentId': 'a1'},
        },
      ]);
      expect(row, isNotNull, reason: '纯图片消息必须建行');
      expect(row!.text, '');
      expect(row.userAttachments, hasLength(1));
    });

    test('运行时上下文注入（source.kind 非 user）即使带附加块也仍不出行', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(<String, dynamic>{
        'type': 'event',
        'event': <String, dynamic>{
          'type': 'user/message',
          'seq': 2,
          'time': 1002,
          'surfaceOp': 'append',
          'data': <String, dynamic>{
            'role': 'user',
            'source': <String, dynamic>{'kind': 'runtime-context'},
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'custom-plugin-block'},
            ],
          },
        },
      }));
      expect(c.rows, isEmpty, reason: '注入上下文不是用户说的话（既有判据不变）');
    });
  });

  group('渲染路径（UserContent.tsx:47-52）', () {
    testWidgets('只有附加块的消息：气泡里只有「附加内容块」卡，没有占位正文', (WidgetTester tester) async {
      final ChatRow row = ChatRow(
        id: 'u:1',
        kind: ChatRowKind.user,
        userExtraBlocks: <Map<String, dynamic>>[
          <String, dynamic>{'type': 'custom-plugin-block', 'a': 1},
        ],
      );
      await tester.pumpWidget(_host(ChatRowView(row: row)));
      expect(find.textContaining('附加内容块'), findsWidgets);
      // 正文段整段不画：空文本不该产生任何可见文本组件
      expect(find.text(''), findsNothing, reason: '不造占位正文');
      expect(tester.takeException(), isNull);
    });

    testWidgets('正文与附加块都有：正文与附加卡同时出现', (WidgetTester tester) async {
      final ChatRow row = ChatRow(
        id: 'u:2',
        kind: ChatRowKind.user,
        text: '看这个',
        userExtraBlocks: <Map<String, dynamic>>[
          <String, dynamic>{'type': 'tool-addition', 'name': 'read'},
        ],
      );
      await tester.pumpWidget(_host(ChatRowView(row: row)));
      expect(find.text('看这个'), findsOneWidget);
      expect(find.textContaining('附加内容块'), findsWidgets);
    });
  });
}
