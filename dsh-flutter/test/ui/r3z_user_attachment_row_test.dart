/// r3z：已发送用户消息里的附件展示（图片占位缩略图 / 文件名行）。
///
/// 原版依据 `ui-chat/src/client/chat/UserContent.tsx:20-46`：attachments 与气泡
/// 在 userStack 里并列；只有附件、没有正文的消息原版画「附件行、无气泡」。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: ChatMetricsScope(
          metrics: ChatMetrics.forWidth(360),
          child: Column(children: <Widget>[child]),
        ),
      ),
    );

ChatRow _user({String text = '', List<Map<String, dynamic>> attachments = const []}) =>
    ChatRow(
      id: 'u:1',
      kind: ChatRowKind.user,
      text: text,
      userAttachments: attachments,
    );

void main() {
  testWidgets('图片附件画占位缩略图（64x64）', (tester) async {
    await tester.pumpWidget(host(ChatRowView(
      row: _user(
        text: '看图',
        attachments: <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'image',
            'attachment': <String, dynamic>{
              'attachmentId': 'i-1',
              'mediaType': 'image/png',
              'bytes': 100,
            },
          },
        ],
      ),
    )));
    await tester.pump();
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    final Size s = tester.getSize(find.byKey(const ValueKey<String>('user-attachment-image')));
    expect(s.width, 64.0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件附件显示文件名与尺寸', (tester) async {
    await tester.pumpWidget(host(ChatRowView(
      row: _user(
        text: '看文件',
        attachments: <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'file',
            'attachment': <String, dynamic>{
              'attachmentId': 'f-1',
              'name': 'report.pdf',
              'bytes': 2048,
            },
          },
        ],
      ),
    )));
    await tester.pump();
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('2KB'), findsOneWidget);
  });

  testWidgets('只有附件没有正文：附件行照样画（不会整条不可见）', (tester) async {
    await tester.pumpWidget(host(ChatRowView(
      row: _user(
        attachments: <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'file',
            'attachment': <String, dynamic>{
              'attachmentId': 'f-1',
              'name': 'notes.txt',
              'bytes': 12,
            },
          },
        ],
      ),
    )));
    await tester.pump();
    expect(find.text('notes.txt'), findsOneWidget);
  });

  testWidgets('没有附件时与旧版一致（不画附件行）', (tester) async {
    await tester.pumpWidget(host(ChatRowView(row: _user(text: '普通消息'))));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('user-attachment-file')), findsNothing);
    expect(find.byKey(const ValueKey<String>('user-attachment-image')), findsNothing);
    expect(find.text('普通消息'), findsWidgets);
  });
}