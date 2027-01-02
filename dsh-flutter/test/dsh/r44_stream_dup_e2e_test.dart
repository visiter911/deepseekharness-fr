/// 1.9.43 实机「流式正文成对重复」的端到端复现。
///
/// 帧序取自实机抓到的形状（mock 网关 80ms/段）：60 段 reasoning-delta + 105 段
/// text-delta，全部在**同一个 attempt** 内。这里按 1.9.43 的接收规则（不接受
/// 水位去重、只按 revision+1 / index 稠密判重）喂给真实 DshClient，看
///   * rows（数据层）里正文行会不会出现两份；
///   * 真实 ChatPage 渲染出来的代码块每行会不会成对重复。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) =>
    SessionEvent(type: type, seq: seq, time: 1000 + seq, data: data, raw: data);

class _C extends DshClient {
  _C() : super(baseUrl: 'http://127.0.0.1:1');
  @override
  String? get sessionId => 's-e2e';
  void notifyForTest() => notifyListeners();
  void start() {
    foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    foldEventForTest(_ev('user/message', 2, <String, dynamic>{
      'role': 'user',
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': 'go'},
      ],
    }));
  }

  int rev = 0;
  int idx = 0;

  void startFrame(String attempt) {
    applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start',
      'attemptId': attempt,
      'revision': 0,
    });
  }

  void frame(String attempt, String kind, String text) {
    applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk',
      'attemptId': attempt,
      'revision': ++rev,
      'index': idx++,
      'chunk': <String, dynamic>{'type': kind, 'text': text},
    });
  }
}

Widget _host(DshClient c) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: ChatPage(baseUrl: 'http://127.0.0.1:1', token: 't', testClient: c),
    );

/// 整个渲染树里 needle 出现的总次数（Text.data 与 TextSpan 都算）。
int _count(WidgetTester tester, String needle) {
  int n = 0;
  for (final Text t in tester.widgetList<Text>(find.byType(Text))) {
    final String s = t.data ?? t.textSpan?.toPlainText() ?? '';
    int from = 0;
    while (true) {
      final int at = s.indexOf(needle, from);
      if (at < 0) break;
      n += 1;
      from = at + 1;
    }
  }
  return n;
}

void main() {
  testWidgets('60 段思考 + 105 段正文（单 attempt）：代码块每行只出现一次',
      (WidgetTester tester) async {
    final _C c = _C()..start();
    await tester.pumpWidget(_host(c));
    await tester.pump(const Duration(milliseconds: 16));
    c.startFrame('att-e2e');

    // 60 段思考。
    for (int i = 0; i < 60; i += 1) {
      c.frame('att-e2e', 'reasoning-delta', 'think $i ');
    }
    c.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));

    // 105 段正文：开头一段说明 + 一个 dart 代码围栏（17 行）。
    final List<String> body = <String>[];
    body.add('说明文字。' + String.fromCharCode(10) + String.fromCharCode(10));
    body.add('```dart' + String.fromCharCode(10));
    for (int i = 1; i <= 17; i += 1) {
      body.add('final LINE$i = "code $i";' + String.fromCharCode(10));
    }
    for (int i = 0; i < 87; i += 1) {
      body.add('尾部第 $i 行' + String.fromCharCode(10));
    }
    for (final String part in body) {
      c.frame('att-e2e', 'text-delta', part);
      c.notifyForTest();
      await tester.pump(const Duration(milliseconds: 16));
    }

    // 数据层：正文行只有一条，且每条 LINE 只出现一次。
    final List<ChatRow> asRows = c.rows
        .where((ChatRow r) => r.kind == ChatRowKind.assistant)
        .toList(growable: false);
    expect(asRows.length, 1, reason: '正文只能有一条流式行');
    for (int i = 1; i <= 17; i += 1) {
      final String needle = 'final LINE$i =';
      expect(asRows.single.text.split(needle).length - 1, 1,
          reason: '数据层：$needle 只能出现一次');
    }
    // 渲染层：代码块每行只出现一次（1.9.43 实机是两次）。
    for (int i = 1; i <= 17; i += 1) {
      final int occ = _count(tester, 'final LINE$i =');
      expect(occ, 1, reason: '渲染层：LINE$i 出现了 $occ 次（应为 1）');
    }
  });

  testWidgets('流中途再收到一帧 start（同 attempt）会不会重放已画内容',
      (WidgetTester tester) async {
    // 1.9.43 的接收规则：start 只重置循环计数、**不摘行**。若流中途再收到一次
    // start（重连 rebaseline / 宿主补帧），后续 chunk 会从 index 0 重新 append
    // 到同一行 —— 视觉上就是「已经画过的内容又出现一遍」。
    final _C c = _C()..start();
    await tester.pumpWidget(_host(c));
    await tester.pump(const Duration(milliseconds: 16));
    c.startFrame('att-x');
    for (int i = 1; i <= 5; i += 1) {
      c.frame('att-x', 'text-delta', 'final LINE$i = x;' + String.fromCharCode(10));
    }
    c.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
    c.startFrame('att-x');
    for (int i = 1; i <= 5; i += 1) {
      c.frame('att-x', 'text-delta', 'final LINE$i = x;' + String.fromCharCode(10));
    }
    c.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
    final ChatRow row =
        c.rows.firstWhere((ChatRow r) => r.kind == ChatRowKind.assistant);
    // 断言：重放后的行里每行只出现一次（修复前是 2 —— 就是「成对重复」）。
    for (int i = 1; i <= 5; i += 1) {
      final String needle = 'final LINE$i =';
      expect(row.text.split(needle).length - 1, 1,
          reason: '数据层：$needle 重放后只能出现一次');
      expect(_count(tester, needle), 1,
          reason: '渲染层：$needle 重放后只能出现一次');
    }
    // 重放重新画出来的内容仍然完整（不是被悄悄丢掉）。
    expect(row.text.split(String.fromCharCode(10)).where((String l) => l.isNotEmpty).length,
        5,
        reason: '重放后 5 行内容必须还在');
  });
}