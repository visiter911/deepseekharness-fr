/// 1.9.17 回归：发送后的用户气泡看不到图片缩略图（只剩空白气泡框）。
///
/// 根因：`client.dart` 的 user/message 分支拆出了 attachments，但建行判据
/// `text.isEmpty && extraBlocks.isEmpty` 没看它 → 纯图片消息（正文为空）的服务端
/// 回放事件被整条丢弃；本地乐观行又没带附件，于是只剩空白气泡。
///
/// 覆盖：纯图片块建行并带 userAttachments、纯文本无附件行为不变、带图带文不变、
/// echo 去重（纯附件消息按「最后一条正文为空的本地行」配对）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'dart:convert';

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 只暴露事件注入口的测试客户端（不复用真 RPC）。
///
/// 走生产同一条 `_foldEvent`（`foldEventForTest`），只跳过 seq 游标与通知。
class _TestClient extends DshClient {
  _TestClient() : super(baseUrl: 'http://127.0.0.1:1');

  // DshClient 已有一个 `sessions` 系列 getter；这里换个名字避免覆写告警。
  List<ChatRow> get chatRows => rowListForTest;

  void feed(Map<String, dynamic> event, {int seq = 1}) {
    foldEventForTest(SessionEvent(
      type: event['type'] as String,
      seq: seq,
      time: 1000,
      data: Map<String, dynamic>.from(event),
      raw: Map<String, dynamic>.from(event),
    ));
  }

  /// 本地乐观行（与 `send()` 里那条同形，用于验证 echo 去重）。
  void pushLocal(String text, {List<Map<String, dynamic>> attachments = const []}) {
    localRowForTest(ChatRow(
      id: 'local:1',
      kind: ChatRowKind.user,
      text: text,
      turnId: 't1',
      userAttachments: attachments,
    ));
  }
}

Map<String, dynamic> _userMessage({
  required List<Map<String, dynamic>> content,
  int seq = 1,
  String sourceKind = 'user',
}) => <String, dynamic>{
  'type': 'user/message',
  'seq': seq,
  'message': <String, dynamic>{
    'role': 'user',
    'content': content,
    'source': <String, dynamic>{'kind': sourceKind},
  },
};

Map<String, dynamic> _imageBlock(String id) => <String, dynamic>{
  'type': 'image',
  'attachment': <String, dynamic>{
    'attachmentId': id,
    'mediaType': 'image/png',
    'bytes': 1234,
  },
};

void main() {
  test('纯图片消息（正文为空）：建行且带 userAttachments', () {
    final _TestClient c = _TestClient();
    addTearDown(c.dispose);
    c.feed(_userMessage(content: <Map<String, dynamic>>[_imageBlock('att-1')]));
    expect(c.chatRows, hasLength(1), reason: '纯图片消息不能被丢弃');
    final ChatRow row = c.chatRows.single;
    expect(row.kind, ChatRowKind.user);
    expect(row.text, '');
    expect(row.userAttachments, hasLength(1));
    // splitUserContent 给的是 `{type, image:{attachment:…}}`（原版 UserContentAttachment）。
    final Map att = (row.userAttachments.single['image'] as Map)['attachment'] as Map;
    expect(att['attachmentId'], 'att-1');
  });

  test('纯文本消息（无附件）：行为不变', () {
    final _TestClient c = _TestClient();
    addTearDown(c.dispose);
    c.feed(_userMessage(content: <Map<String, dynamic>>[
      <String, dynamic>{'type': 'text', 'text': '你好'},
    ]));
    expect(c.chatRows.single.text, '你好');
    expect(c.chatRows.single.userAttachments, isEmpty);
  });

  test('空内容（无正文、无附加块、无附件）：仍不出行', () {
    final _TestClient c = _TestClient();
    addTearDown(c.dispose);
    c.feed(_userMessage(content: const <Map<String, dynamic>>[]));
    expect(c.chatRows, isEmpty);
  });

  test('带图带文：正文与附件都在', () {
    final _TestClient c = _TestClient();
    addTearDown(c.dispose);
    c.feed(_userMessage(content: <Map<String, dynamic>>[
      <String, dynamic>{'type': 'text', 'text': '看看这张'},
      _imageBlock('att-2'),
    ]));
    expect(c.chatRows.single.text, '看看这张');
    expect(c.chatRows.single.userAttachments, hasLength(1));
  });

  test('运行时上下文注入（无附件）仍被跳过', () {
    final _TestClient c = _TestClient();
    addTearDown(c.dispose);
    c.feed(_userMessage(
      content: <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '<system-reminder>x</system-reminder>'},
      ],
      sourceKind: 'runtime-context',
    ));
    expect(c.chatRows, isEmpty);
  });

  group('echo 去重', () {
    test('纯图片：本地乐观行被服务端事件就地替换（不重复）', () {
      final _TestClient c = _TestClient();
      addTearDown(c.dispose);
      c.pushLocal('', attachments: <Map<String, dynamic>>[_imageBlock('att-3')]);
      expect(c.chatRows, hasLength(1));
      c.feed(_userMessage(content: <Map<String, dynamic>>[_imageBlock('att-3')]));
      expect(c.chatRows, hasLength(1), reason: '不能出现两行');
      expect(c.chatRows.single.id, 'u:1', reason: '临时行换成持久 id（行 id 取自 event.seq）');
      expect(c.chatRows.single.userAttachments, hasLength(1));
    });

    test('带文：按文本配对（既有行为不变）', () {
      final _TestClient c = _TestClient();
      addTearDown(c.dispose);
      c.pushLocal('看看这张', attachments: <Map<String, dynamic>>[_imageBlock('att-4')]);
      c.feed(_userMessage(content: <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '看看这张'},
        _imageBlock('att-4'),
      ]));
      expect(c.chatRows, hasLength(1));
      expect(c.chatRows.single.id, 'u:1');
    });
  });

  testWidgets('纯图片行：气泡上方画出真实缩略图（服务端 image 形状）', (WidgetTester tester) async {
    final List<int> png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
    );
    final ChatRow row = ChatRow(
      id: 'u:1',
      kind: ChatRowKind.user,
      text: '',
      turnId: 't1',
      userAttachments: <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'image',
          'image': <String, dynamic>{
            'attachment': <String, dynamic>{'attachmentId': 'att-9', 'bytes': 12},
          },
        },
      ],
    );
    await tester.pumpWidget(MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          height: 400,
          // ChatRowView 的尺寸取自 ChatMetricsScope（测试里用默认 metrics）。
          child: ChatRowView(
            row: row,
            imageLoaderForTest: (String id) async => png,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('user-attachment-image')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('user-attachment-thumb')), findsOneWidget);
  });
}