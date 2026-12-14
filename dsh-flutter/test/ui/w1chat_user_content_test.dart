/// W1Chat 批次：用户消息附加内容块与引用会话摘要（原版 MessageItem.tsx:20-40 /
/// UserContent.tsx:17,20,49-57）。
///
/// 测真实行为：text/image/file/其余四路分流、只有附加块时仍要画气泡、
/// 引用摘要的顿号与「引用会话 · {labels}」文案、空 labels 不渲染。
library;

import 'package:dsh_flutter/dsh/user_content.dart';
import 'package:dsh_flutter/ui/user_extra_block.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: Center(child: child)));

void main() {
  group('splitUserContent（MessageItem.tsx:20-40）', () {
    test('text 块直接相连、image/file 进附件、其余进 extraBlocks', () {
      final UserContentParts parts = splitUserContent(<Object?>[
        <String, dynamic>{'type': 'text', 'text': '第一段'},
        <String, dynamic>{'type': 'image', 'attachment': <String, dynamic>{'id': 'img1'}},
        <String, dynamic>{'type': 'text', 'text': '第二段'},
        <String, dynamic>{'type': 'file', 'attachment': <String, dynamic>{'name': 'a.txt', 'bytes': 12}},
        <String, dynamic>{'type': 'thinking', 'text': '协议块'},
        <String, dynamic>{'type': 'custom-plugin-block', 'payload': 42},
      ]);
      expect(parts.text, '第一段第二段', reason: '原版 texts.join("") 无分隔符');
      expect(parts.attachments.length, 2);
      expect(parts.attachments.first['type'], 'image');
      expect(parts.attachments.last['type'], 'file');
      expect(parts.extraBlocks.length, 2);
      expect(parts.extraBlocks.first['type'], 'thinking');
      expect(parts.extraBlocks.last['type'], 'custom-plugin-block');
      expect(parts.showBubble, isTrue);
    });

    test('只有附加块（无正文、无附件）时气泡仍要画（UserContent.tsx:20）', () {
      final UserContentParts parts = splitUserContent(<Object?>[
        <String, dynamic>{'type': 'unknown', 'x': 1},
      ]);
      expect(parts.text, '');
      expect(parts.extraBlocks.length, 1);
      expect(parts.showBubble, isTrue, reason: 'text !== "" || extraBlocks.length > 0');
    });

    test('纯空消息：不画气泡', () {
      final UserContentParts parts = splitUserContent(const <Object?>[]);
      expect(parts.text, '');
      expect(parts.extraBlocks, isEmpty);
      expect(parts.showBubble, isFalse);
    });

    test('text 块但 text 不是字符串 → 进 rest（:30 的 typeof 判据）', () {
      final UserContentParts parts = splitUserContent(<Object?>[
        <String, dynamic>{'type': 'text', 'text': 42},
      ]);
      expect(parts.text, '');
      expect(parts.extraBlocks.length, 1);
    });

    test('image/file 但缺 attachment → 进 rest（:31/:34 的 attachment !== undefined）', () {
      final UserContentParts parts = splitUserContent(<Object?>[
        <String, dynamic>{'type': 'image'},
        <String, dynamic>{'type': 'file'},
      ]);
      expect(parts.attachments, isEmpty);
      expect(parts.extraBlocks.length, 2);
    });
  });

  group('引用摘要（UserContent.tsx:53-57 / locale.ts:143-144）', () {
    test('多个 label 用顿号连接，前缀是「引用会话 · 」', () {
      expect(referenceSummaryText(<String>['会话甲', '会话乙']), '引用会话 · 会话甲、会话乙');
      expect(referenceSummaryText(<String>['会话甲']), '引用会话 · 会话甲');
    });

    test('空 labels 不渲染（返回 null）', () {
      expect(referenceSummaryText(const <String>[]), isNull);
    });

    testWidgets('引用摘要组件在空 labels 时不占位', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const UserReferenceSummary(labels: <String>[])));
      await tester.pump();
      expect(find.textContaining('引用会话'), findsNothing);
    });

    testWidgets('引用摘要组件有 labels 时按文案画出一行', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const UserReferenceSummary(labels: <String>['A', 'B'])));
      await tester.pump();
      expect(find.text('引用会话 · A、B'), findsOneWidget);
    });
  });

  group('附加内容块卡（UserContent.tsx:49-51 / locale.ts:130）', () {
    testWidgets('标题是「附加内容块」，默认收起，点开后出现 JSON', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const UserExtraBlockView(
        block: <String, dynamic>{'type': 'thinking', 'text': '被折叠的块'},
      )));
      await tester.pump();
      expect(find.text('▸ 附加内容块'), findsOneWidget);
      expect(find.textContaining('被折叠的块'), findsNothing);
      await tester.tap(find.text('▸ 附加内容块'));
      await tester.pump();
      expect(find.textContaining('被折叠的块'), findsOneWidget);
    });

    test('文案常量逐字', () {
      expect(kMessageExtraBlock, '附加内容块');
      expect(kMessageReferenceSummary, '引用会话 · {labels}');
      expect(kMessageReferenceSeparator, '、');
    });
  });
}
