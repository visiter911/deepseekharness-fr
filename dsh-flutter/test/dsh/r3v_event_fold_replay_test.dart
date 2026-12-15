/// r3v 问题 B 的事件折叠回归：reasoning / tool-call / tool-result 三行在**重放**
/// 路径上都要建出来（实时流路径见 client_streaming_test.dart）。
///
/// 原版依据：`MessageItem.tsx:20-40` 的 contentParts、`AssistantNodeView` 的块分流、
/// `conversation-nodes/tool.ts` 的 tool/call→tool/result 配对。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data, {Object? surfaceOp}) =>
    SessionEvent(
      type: type,
      seq: seq,
      time: 1000 + seq,
      data: data,
      surfaceOp: surfaceOp,
      raw: data,
    );

/// 重放一段「思考 + 工具调用 + 回答 + 工具结果」的事件序列，返回折叠出的行。
///
/// 走 `foldEventForTest`（同一套 `_foldEvent`），不校验快照游标。
Future<List<ChatRow>> replay(List<SessionEvent> events) async {
  final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
  for (final SessionEvent e in events) {
    client.foldEventForTest(e);
  }
  return client.rows;
}

void main() {
  test('重放：reasoning 块与 tool-call 块各自成行，tool/result 回填工具行', () async {
    final List<SessionEvent> events = <SessionEvent>[
      _ev('turn/start', 0, <String, dynamic>{'turn': 1}),
      _ev('assistant/message', 1, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'message': <String, dynamic>{
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'reasoning', 'text': '先算一下' },
            <String, dynamic>{'type': 'text', 'text': '我来运行命令' },
            <String, dynamic>{'type': 'tool-call', 'id': 'c1', 'name': 'pwsh'},
          ],
          'source': <String, dynamic>{'kind': 'assistant'},
        },
      }, surfaceOp: 'append'),
      _ev('tool/call', 2, <String, dynamic>{
        'callId': 'c1',
        'name': 'pwsh',
        'arguments': '{"command":"2+3"}',
      }),
      _ev('tool/result', 3, <String, dynamic>{
        'message': <String, dynamic>{'toolCallId': 'c1'},
        'result': <String, dynamic>{'text': '5', 'ok': true},
      }),
      _ev('turn/end', 4, <String, dynamic>{'turn': 1, 'reason': <String, dynamic>{'kind': 'completed'}}),
    ];
    final List<ChatRow> rows = await replay(events);
    expect(rows.any((ChatRow r) => r.kind == ChatRowKind.reasoning && r.reasoning == '先算一下'), isTrue,
        reason: '思考行必须在重放里建出来（用户报「思考不可见」的折叠面）');
    expect(rows.any((ChatRow r) => r.kind == ChatRowKind.assistant && r.text == '我来运行命令'), isTrue);
    final ChatRow tool = rows.firstWhere((ChatRow r) => r.kind == ChatRowKind.toolCall);
    expect(tool.toolName, 'pwsh');
    expect(tool.running, isFalse, reason: 'tool/result 之后工具行必须落定');
    expect(tool.toolResult, contains('5'));
  });
}