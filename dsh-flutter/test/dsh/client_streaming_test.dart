/// 流式渲染的客户端侧证据：assistant-stream 帧必须**逐块**进 rows。
///
/// 背景：内核确实在边生成边推（实测 23 个 chunk 跨 6 秒到达，间隔 ~300ms），
/// 用户问的是「界面上能不能看到流式」。这条链路由两部分组成：
///   1) DshClient._onAssistantStream 把 text-delta 追加到 `as:<attemptId>` 行；
///   2) ChatPage 收到 notifyListeners 后 50ms 内 setState 重画。
/// 这里钉第 1 部分：每来一个 delta，rows 里的正文就必须立刻变长。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一条 assistant/message 提交（正文）。
SessionEvent _assistantMessage(int seq, String text) =>
    SessionEvent.fromEnvelope(<String, dynamic>{
      'type': 'event',
      'event': <String, dynamic>{
        'type': 'assistant/message', 'seq': seq, 'time': 1000 + seq,
        'surfaceOp': 'append',
        'data': <String, dynamic>{
          'turn': 1, 'step': 1,
          'message': <String, dynamic>{
            'role': 'assistant',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': text},
            ],
          },
        },
      },
    });

/// 取当前正文行的文本（没有就返回 null）。
String? _assistantText(DshClient c) {
  for (final row in c.rows) {
    if (row.id.startsWith('as:') || row.id.startsWith('a:')) {
      if (row.text.isNotEmpty) return row.text;
    }
  }
  return null;
}

void main() {
  test('start + 多个 text-delta：正文随每个 delta 增长', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);

    // 内核真实帧形状（见 _delta_check.js 的输出）。
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start',
      'attemptId': 'att-1',
      'revision': 0,
    });

    const List<String> pieces = <String>['式', '测', '试', '：', '第', '1 '];
    int revision = 1;
    int index = 0;
    final List<String> snapshots = <String>[];

    void feed(String text) {
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk',
        'attemptId': 'att-1',
        'revision': revision++,
        'index': index++,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': text},
      });
    }

    feed(''); // block-start 不携带文本（内核真实存在的空 delta）
    for (final String piece in pieces) {
      feed(piece);
      final String? now = _assistantText(c);
      snapshots.add(now ?? '<null>');
    }

    // 每次追加后都必须能看到「到目前为止的全部文本」，而不是等最后一次性出现。
    expect(snapshots[0], '式');
    expect(snapshots[1], '式测');
    expect(snapshots[2], '式测试');
    expect(snapshots[5], '式测试：第1 ');
    // 单调增长：长度严格递增，说明是增量而非整段替换。
    int prev = 0;
    for (final String s in snapshots) {
      expect(s.length, greaterThan(prev), reason: '每一帧都应比上一帧更长');
      prev = s.length;
    }
  });

  // 0.4 起 end 按 outcome 收尾：**未提交**的流式行要摘掉（重试后不能留
  // 「半截 + 重来」），已提交的 assistant/message 改成 a:<seq> 之后保留。
  test('end（无 outcome / 未提交）：半截流式行被摘掉', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);

    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start', 'attemptId': 'att-2', 'revision': 0,
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': 'att-2', 'revision': 1, 'index': 0,
      'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '你好'},
    });
    expect(_assistantText(c), '你好');

    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'end', 'attemptId': 'att-2', 'revision': 2,
    });
    expect(_assistantText(c), isNull, reason: '未提交的半截正文不该留在对话里');
    expect(c.streaming, isFalse);
  });

  test('end(committed assistant/message) 之后已提交的正文保留', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);

    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start', 'attemptId': 'att-2b', 'revision': 0,
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': 'att-2b', 'revision': 1, 'index': 0,
      'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '你好'},
    });
    c.foldEventForTest(_assistantMessage(6, '你好'));
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'end', 'attemptId': 'att-2b', 'revision': 2,
      'outcome': <String, dynamic>{
        'kind': 'committed', 'eventType': 'assistant/message', 'seq': 6,
      },
    });
    expect(_assistantText(c), '你好', reason: '已提交的持久行不能被 end 摘掉');
    expect(c.streaming, isFalse);
  });

  test('reasoning-delta 走独立行，不混进正文', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);

    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start', 'attemptId': 'att-3', 'revision': 0,
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': 'att-3', 'revision': 1, 'index': 0,
      'chunk': <String, dynamic>{'type': 'reasoning-delta', 'index': 1, 'text': '想一想'},
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': 'att-3', 'revision': 2, 'index': 1,
      'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '答案'},
    });

    final List<String> reasoning = <String>[
      for (final row in c.rows)
        if (row.id.startsWith('rs:')) row.reasoning,
    ];
    expect(reasoning.join(), '想一想', reason: '思考增量要落到 rs: 行');
    expect(_assistantText(c), '答案', reason: '正文行不能被思考内容污染');
  });

  // 回归：收尾后流式行不能再是 running。
  //
  // 旧实现只把 _reasoningRowId 置空，行上的 running 永远是 true。除了
  // 「三个跳动的点」不消失，思考块的自动展开（chat_row.dart 的 _autoOpen）
  // 也依赖 running —— 于是流结束后思考块永远展开、再也折不上。
  // 0.4 起未提交的流式行直接整行摘掉；已提交的换成持久行，本就不带 running。
  test('收尾之后流式行不再 running', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);

    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start', 'attemptId': 'att-4', 'revision': 0,
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': 'att-4', 'revision': 1, 'index': 0,
      'chunk': <String, dynamic>{'type': 'reasoning-delta', 'index': 1, 'text': '思'},
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': 'att-4', 'revision': 2, 'index': 1,
      'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '答'},
    });

    // 流式进行中：两行都应当是 running=true（思考块据此自动展开）。
    for (final row in c.rows) {
      if (row.id.startsWith('rs:') || row.id.startsWith('as:')) {
        expect(row.running, isTrue, reason: '流式中 ${row.id} 应当 running');
      }
    }

    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'end', 'attemptId': 'att-4', 'revision': 3,
      'outcome': <String, dynamic>{'kind': 'abandoned'},
    });

    for (final row in c.rows) {
      if (row.id.startsWith('rs:') || row.id.startsWith('as:')) {
        expect(row.running, isFalse, reason: 'end 之后 ${row.id} 不能还 running');
      }
    }
    expect(c.streaming, isFalse);
  });
}
