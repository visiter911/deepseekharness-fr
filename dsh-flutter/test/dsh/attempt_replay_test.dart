/// 0.4 attempt 级重放的客户端证据：新 attempt 开始前、失败锚点、end outcome 三条路径
/// 都必须把**未提交**的流式行摘掉，不能留下「半截 + 重来」。
///
/// 上游语义（`packages/api/session-controller/src/client/sessions/assistant-stream.ts`）：
///   * `:131-142` start —— 已有活动 attempt 时必须重建基准；
///   * `:170-195` end —— `abandoned` 丢弃，`committed(assistant/attempt)` 落到
///     settlement（没有可见正文），只有 `committed(assistant/message)` 且未
///     interrupted 的才 `retainedAttempt`；
///   * `:224-228` `assistant/attempt` 与 `assistant/message` 同为 settlement 事件。
///
/// 本文件直接喂 assistant-stream 帧 + 持久事件，不依赖内核。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 流式行 id（未提交）：`as:<attemptId>` / `rs:<attemptId>`。
List<ChatRow> _streamRows(DshClient c) => <ChatRow>[
  for (final row in c.rows)
    if (row.id.startsWith('as:') || row.id.startsWith('rs:')) row,
];

/// 持久行 id（已提交）：`a:<seq>` / `r:<seq>`。
List<ChatRow> _durableRows(DshClient c) => <ChatRow>[
  for (final row in c.rows)
    if (row.id.startsWith('a:') || row.id.startsWith('r:')) row,
];

/// 正文流式行文本（没有就 null）。
String? _liveText(DshClient c) {
  for (final row in c.rows) {
    if (row.id.startsWith('as:') || row.id.startsWith('a:')) {
      if (row.text.isNotEmpty) return row.text;
    }
  }
  return null;
}

void _start(DshClient c, String attemptId) {
  c.applyAssistantFrameForTest(<String, dynamic>{
    'type': 'start', 'attemptId': attemptId, 'revision': 0,
  });
}

/// 依次喂若干 text-delta（revision/index 从 1/0 起稠密递增）。
void _feed(DshClient c, String attemptId, List<String> pieces) {
  var revision = 1;
  var index = 0;
  for (final piece in pieces) {
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'chunk', 'attemptId': attemptId,
      'revision': revision++, 'index': index++,
      'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': piece},
    });
  }
}

/// end 帧（内核形状：带 outcome）。
void _end(
  DshClient c,
  String attemptId, {
  required String kind,
  String? eventType,
  int? seq,
}) {
  final outcome = <String, dynamic>{'kind': kind};
  if (eventType != null) outcome['eventType'] = eventType;
  if (seq != null) outcome['seq'] = seq;
  c.applyAssistantFrameForTest(<String, dynamic>{
    'type': 'end', 'attemptId': attemptId,
    'revision': 99, 'index': 99, 'outcome': outcome,
  });
}

/// 一条持久事件（走 `_foldEvent`）。
void _event(DshClient c, Map<String, dynamic> event) {
  c.foldEventForTest(SessionEvent.fromEnvelope(<String, dynamic>{
    'type': 'event', 'event': event,
  }));
}

/// `assistant/attempt` 锚点（失败/重试前内核落的那条）。
void _attemptAnchor(DshClient c, {int seq = 5}) {
  _event(c, <String, dynamic>{
    'type': 'assistant/attempt', 'seq': seq, 'time': 1000 + seq,
    'surfaceOp': 'append',
    'data': <String, dynamic>{'turn': 1, 'step': 1},
  });
}

/// `assistant/message` 提交（正文 + 可选思考）。
void _assistantMessage(
  DshClient c,
  String text, {
  String reasoning = '',
  int seq = 6,
  bool interrupted = false,
}) {
  _event(c, <String, dynamic>{
    'type': 'assistant/message', 'seq': seq, 'time': 1000 + seq,
    'surfaceOp': 'append',
    'data': <String, dynamic>{
      'turn': 1, 'step': 1,
      if (interrupted) 'interrupted': true,
      'message': <String, dynamic>{
        'role': 'assistant',
        'content': <Map<String, dynamic>>[
          if (reasoning.isNotEmpty)
            <String, dynamic>{
              'type': 'reasoning',
              'text': reasoning,
            },
          if (text.isNotEmpty)
            <String, dynamic>{'type': 'text', 'text': text},
        ],
      },
    },
  });
}
void main() {
  group('未提交的半截行必须被摘掉', () {
    test('start + chunk + 失败锚点 + end committed(assistant/attempt)：半截行消失', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-A');
      _feed(c, 'att-A', <String>['我要说', '一半']);
      expect(_liveText(c), '我要说一半');
      expect(_streamRows(c), hasLength(1));

      // 内核在结束旧 attempt 之前先落锚点。
      _attemptAnchor(c);
      expect(_streamRows(c), isEmpty,
          reason: '锚点到达后未提交的流式行必须整行摘掉，不能只摘 running');
      expect(_liveText(c), isNull, reason: '半截正文不该留在对话里');

      _end(c, 'att-A', kind: 'committed', eventType: 'assistant/attempt', seq: 5);
      expect(_streamRows(c), isEmpty);
      expect(c.streaming, isFalse);
    });

    test('end outcome=abandoned：半截行消失（不依赖锚点）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-B');
      _feed(c, 'att-B', <String>['扔掉']);
      expect(_liveText(c), '扔掉');

      _end(c, 'att-B', kind: 'abandoned');
      expect(_streamRows(c), isEmpty,
          reason: 'abandoned 对应上游 `abandonment`：整段 transient 丢弃');
      expect(_liveText(c), isNull);
      expect(c.streaming, isFalse);
    });

    test('思考行同样摘掉：rs:<attemptId> 不留残骸', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-C');
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-C', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{
          'type': 'reasoning-delta', 'index': 1, 'text': '想想想',
        },
      });
      expect(_streamRows(c), hasLength(1));
      expect(_streamRows(c).single.id, 'rs:att-C');

      _end(c, 'att-C', kind: 'abandoned', seq: null);
      expect(_streamRows(c), isEmpty);
    });

    test('新 start 到来前：旧 attempt 的未提交行先清理干净', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-old');
      _feed(c, 'att-old', <String>['旧', '半截']);
      expect(_liveText(c), '旧半截');

      // 旧 attempt 既没收到 end、也没收到锚点，新 attempt 直接开始。
      _start(c, 'att-new');
      expect(_streamRows(c), isEmpty,
          reason: '新 start 必须先把旧 attempt 的流式行摘掉（上游 rebaseline 语义）');
      expect(_liveText(c), isNull);

      _feed(c, 'att-new', <String>['新']);
      expect(_liveText(c), '新', reason: '同一 attempt 内不能串话');
      expect(_streamRows(c).single.id, 'as:att-new');
    });
  });

  group('已提交的内容必须保留', () {
    test('assistant/message + end committed(assistant/message)：持久行保留', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-D');
      _feed(c, 'att-D', <String>['最终', '答案']);
      expect(_liveText(c), '最终答案');

      // 提交：流式行就地改名为 a:<seq>。
      _assistantMessage(c, '最终答案', reasoning: '先想想', seq: 6);
      expect(_durableRows(c).length, 2);
      expect(_streamRows(c), isEmpty, reason: '提交后不再有流式行');
      expect(_liveText(c), '最终答案');

      _end(c, 'att-D',
          kind: 'committed', eventType: 'assistant/message', seq: 6);
      expect(_liveText(c), '最终答案', reason: '已提交的持久行不能被 end 摘掉');
      expect(_durableRows(c).length, 2);
      expect(_durableRows(c).map((r) => r.id).toList()..sort(),
          <String>['a:6', 'r:6']);
      expect(_streamRows(c), isEmpty);
      expect(c.streaming, isFalse);
    });

    test('提交后又继续流式的下一 step：新流式行不覆盖已提交行', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-E');
      _feed(c, 'att-E', <String>['第一段']);
      _assistantMessage(c, '第一段', seq: 6);
      expect(_liveText(c), '第一段');

      // 同一 attempt 的下一个 step 继续流式（内核 revision/index 跨 step 连续）。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-E', 'revision': 2, 'index': 1,
        'chunk': <String, dynamic>{
          'type': 'text-delta', 'index': 0, 'text': '第二段',
        },
      });
      expect(_durableRows(c).length, 1, reason: '已提交的 a:6 不能被顶掉');
      expect(_streamRows(c), hasLength(1));
      expect(_streamRows(c).single.text, '第二段');
    });
  });

  group('两个 attempt 互不串话', () {
    test('旧 attempt 迟到的 chunk 不落到新 attempt 的行上', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-1');
      _feed(c, 'att-1', <String>['一号']);
      _end(c, 'att-1', kind: 'abandoned');

      _start(c, 'att-2');
      _feed(c, 'att-2', <String>['二号']);
      // 旧 attempt 的迟到帧（乱序/重放）。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-1', 'revision': 2, 'index': 1,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '串'},
      });
      expect(_liveText(c), '二号', reason: '旧帧必须被丢弃');
    });

    test('旧 attempt 迟到的 end 不会收掉新 attempt', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-1');
      _end(c, 'att-1', kind: 'abandoned');
      _start(c, 'att-2');
      _feed(c, 'att-2', <String>['正在写']);

      _end(c, 'att-1', kind: 'abandoned');
      expect(_liveText(c), '正在写', reason: '新 attempt 不能被旧 end 收掉');
      expect(c.streaming, isTrue);
    });

    test('失败后重试成功：先半截后完整，最终只剩完整那段', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      // 第一次尝试：说到一半失败。
      _start(c, 'att-fail');
      _feed(c, 'att-fail', <String>['我要说']);
      _attemptAnchor(c, seq: 5);
      _end(c, 'att-fail',
          kind: 'committed', eventType: 'assistant/attempt', seq: 5);
      expect(_streamRows(c), isEmpty);

      // 重试：新 attempt 成功提交。
      _start(c, 'att-ok');
      _feed(c, 'att-ok', <String>['我要说不']);
      _assistantMessage(c, '我要说不', seq: 8);
      _end(c, 'att-ok',
          kind: 'committed', eventType: 'assistant/message', seq: 8);

      expect(_liveText(c), '我要说不');
      expect(_streamRows(c), isEmpty);
      expect(c.rows.where((r) => r.kind == ChatRowKind.assistant), hasLength(1),
          reason: '界面上只能有一段正文，不能「半截 + 重来」');
    });
  });

  group('assistant/attempt 持久事件的边界情形', () {
    test('没有活动 attempt 时到达：幂等，不建正文行', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _attemptAnchor(c, seq: 3);
      expect(c.rows, isEmpty, reason: 'assistant/attempt 没有正文，不该建行');
      // 再来一次也不炸。
      _attemptAnchor(c, seq: 4);
      expect(c.rows, isEmpty);
    });

    test('attempt 已由 end 收尾后锚点才到：幂等', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-X');
      _feed(c, 'att-X', <String>['半截']);
      _end(c, 'att-X', kind: 'abandoned');
      expect(_streamRows(c), isEmpty);

      _attemptAnchor(c, seq: 9);
      expect(c.rows, isEmpty, reason: '幂等：此时没有可清的身份，也不建行');
    });

    test('锚点之后已提交的持久行不受影响', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-Y');
      _feed(c, 'att-Y', <String>['第一段']);
      _assistantMessage(c, '第一段', seq: 4);
      expect(_durableRows(c), hasLength(1));

      // 第二段失败：锚点只摘第二段的流式行，不能动 a:4。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-Y', 'revision': 2, 'index': 1,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '第二段' },
      });
      _attemptAnchor(c, seq: 5);
      expect(_streamRows(c), isEmpty);
      expect(_durableRows(c), hasLength(1), reason: '已提交的第一段必须留着');
      expect(_durableRows(c).single.text, '第一段');
    });
  });

  group('interrupted 取消不回归', () {
    test('取消后 assistant/message 带 interrupted，行标记保留', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);

      _start(c, 'att-Z');
      _feed(c, 'att-Z', <String>['说到一半']);
      _assistantMessage(c, '说到一半', seq: 7, interrupted: true);
      expect(_durableRows(c).single.interrupted, isTrue);

      _end(c, 'att-Z',
          kind: 'committed', eventType: 'assistant/message', seq: 7);
      expect(_liveText(c), '说到一半', reason: '取消的半截回复仍然是已提交的持久行');
      expect(_durableRows(c).single.interrupted, isTrue);
      expect(c.streaming, isFalse);
    });
  });
}