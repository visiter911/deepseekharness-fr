/// 内核事件形状兼容的回归测试（task-31）。
///
/// 原版形状依据：
///   * `dsh-session/src/surface.ts:120-152`（deriveEventMessage：user/message 的
///     data 就是 message 本体；assistant/tool 取 data.message）
///   * `dsh-agent-loop/lib/index.js:954-968`（每 step 一条 assistant/message，
///     content 带 tool-call 块）
///   * `dsh-llm/src/types.ts:111-119`（tool-call 块没有 text 字段）
///   * `dsh-session/src/types.ts:383-393`（tool/result 失败态：message.isError
///     为权威判定，data.error={name,code} 是附带身份）
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/trajectory.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _env(
  String type,
  int seq,
  Map<String, dynamic> data, {
  Object? surfaceOp = 'append',
}) {
  return <String, dynamic>{
    'type': 'event',
    'event': <String, dynamic>{
      'type': type,
      'seq': seq,
      'time': 1000 + seq,
      'data': data,
      'surfaceOp': ?surfaceOp,
    },
  };
}

Map<String, dynamic> _msg(
  String role,
  List<Map<String, dynamic>> content, {
  String id = 'm1',
  Map<String, dynamic> source = const <String, dynamic>{'kind': 'user'},
}) =>
    <String, dynamic>{
      'id': id,
      'role': role,
      'content': content,
      'source': source,
    };

void main() {
  group('user/message 两种 data 形状', () {
    test('原版形状：data 本身是 message', () {
      final row = messageForType('user/message', _msg('user', [
        <String, dynamic>{'type': 'text', 'text': '你好'},
      ]));
      expect(messageText(row), '你好');
    });

    test('旧内核形状：data.message 包一层', () {
      final row = messageForType('user/message', <String, dynamic>{
        'message': _msg('user', [
          <String, dynamic>{'type': 'text', 'text': '旧形状'},
        ]),
        'source': <String, dynamic>{'kind': 'user'},
      });
      expect(messageText(row), '旧形状');
      // 旧形状的 source 在 data 根（dsh-core-cpp/src/core/endpoints.cc:407-417），
      // 必须补进 message，否则按 source.kind 分类的调用方拿不到 'user'。
      final src = row?['source'];
      expect(src is Map && src['kind'] == 'user', isTrue);
    });

    test('user/message 的 content 为空也返回本体（surface.ts 无此检查）', () {
      // surface.ts:132-134 对 user/message 不检查 content 长度；
      // 空 content 的 user 事件（如 retry 触发）仍投影成一条消息。
      final row = messageForType('user/message', <String, dynamic>{
        'id': 'm0',
        'role': 'user',
        'content': <Map<String, dynamic>>[],
        'source': <String, dynamic>{'kind': 'retry'},
      });
      expect(row, isNotNull);
      expect(row?['role'], 'user');
    });

    test('assistant/message 的 content 为空返回 null（surface.ts:141-142）', () {
      final row = messageForType('assistant/message', <String, dynamic>{
        'turn': 1,
        'step': 1,
        'message': _msg('assistant', const <Map<String, dynamic>>[],
            source: <String, dynamic>{'kind': 'model'}),
      });
      expect(row, isNull);
    });

    test('两种形状都折成一条用户行，不重复', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message', 1, _msg('user', [
          <String, dynamic>{'type': 'text', 'text': '原版'},
        ]),
      )));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message', 2, <String, dynamic>{
          'message': _msg('user', [
            <String, dynamic>{'type': 'text', 'text': '旧版'},
          ]),
        },
      )));
      final users = c.rows.where((r) => r.kind == ChatRowKind.user).toList();
      expect(users.length, 2);
      expect(users.map((r) => r.text).join('|'), '原版|旧版');
    });
  });

  group('assistant/message 一轮多条 + tool-call 块', () {
    test('tool-call 块不进正文，只留 text', () {
      final (rs, tx) = messageParts({
        'role': 'assistant',
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'reasoning', 'text': '先想一下'},
          <String, dynamic>{'type': 'text', 'text': '结果'},
          <String, dynamic>{
            'type': 'tool-call',
            'id': 'call-1',
            'name': 'read',
            'arguments': '{"path":"/a"}',
          },
        ],
      });
      expect(rs, '先想一下');
      expect(tx, '结果');
      expect(tx.contains('call-1'), isFalse);
    });

    test('纯 tool-call 的 step 不建行，也不当正文', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'assistant/message', 3, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': _msg('assistant', [
            <String, dynamic>{
              'type': 'tool-call',
              'id': 'call-9',
              'name': 'read',
              'arguments': '{}',
            },
          ], source: <String, dynamic>{'kind': 'model'}),
        },
      )));
      expect(c.rows.where((r) => r.kind == ChatRowKind.assistant), isEmpty);
      expect(c.rows.where((r) => r.kind == ChatRowKind.reasoning), isEmpty);
    });

    test('两个 step 各自成行，按 seq 顺序', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'assistant/message', 4, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': '第一步'},
            <String, dynamic>{
              'type': 'tool-call',
              'id': 'call-1',
              'name': 'read',
              'arguments': '{}',
            },
          ], source: <String, dynamic>{'kind': 'model'}),
        },
      )));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'assistant/message', 5, <String, dynamic>{
          'turn': 1,
          'step': 2,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': '第二步'},
          ], source: <String, dynamic>{'kind': 'model'}),
        },
      )));
      final texts = c.rows
          .where((r) => r.kind == ChatRowKind.assistant)
          .map((r) => r.text)
          .toList();
      expect(texts, <String>['第一步', '第二步']);
      expect(texts.join().contains('call-1'), isFalse);
    });

    test('流式行被持久行就地替换，不重复', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'start', 'attemptId': 'att-1', 'revision': 0,
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-1', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '流式'},
      });
      expect(c.rows.where((r) => r.id.startsWith('as:')).length, 1);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'assistant/message', 6, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': '流式'},
          ], source: <String, dynamic>{'kind': 'model'}),
        },
      )));
      final assistants = c.rows.where((r) => r.kind == ChatRowKind.assistant).toList();
      expect(assistants.length, 1, reason: '同一条消息只能有一行');
      expect(assistants.single.id, 'a:6');
      expect(assistants.single.text, '流式');
    });
  });

  group('surfaceOp 兼容', () {
    test('replace 副本不进对话（模型专用）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'assistant/message', 7, <String, dynamic>{
          'turn': 1,
          'step': 0,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': '压缩概括'},
          ], source: <String, dynamic>{'kind': 'model'}),
        },
        surfaceOp: <String, dynamic>{
          'op': 'replace', 'startSeq': 1, 'endSeq': 2,
        },
      )));
      expect(c.rows, isEmpty);
    });

    test('旧内核缺 surfaceOp 仍按 append 处理', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'assistant/message', 8, <String, dynamic>{
          'turn': 1,
          'step': 0,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': '老内核'},
          ], source: <String, dynamic>{'kind': 'model'}),
        },
        surfaceOp: null,
      )));
      expect(c.rows.single.text, '老内核');
    });
  });

  group('tool/result 失败态三种形状', () {
    Future<DshClient> withCall() async {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'tool/call', 10, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'callId': 'call-1',
          'name': 'read',
          'arguments': '{}',
        },
      )));
      return c;
    }

    for (final shape in <String>['message.isError', 'data.error', 'data.isError']) {
      test('失败态：$shape', () async {
        final c = await withCall();
        addTearDown(c.dispose);
        final data = <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': <String, dynamic>{
            'role': 'tool',
            'toolCallId': 'call-1',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': 'boom'},
            ],
            if (shape == 'message.isError') 'isError': true,
          },
          if (shape == 'data.error')
            // 形状照原版 dsh-tools/src/contracts.ts:270-276 + batch.ts:259：
            // data.error = error.info = {name: 错误类名, code: 稳定码}，没有 reason、
            // name 不是工具名（'read' 是工具名，旧夹具写错了）。用原版真实存在的一对
            // （ToolArgsError / INVALID_ARGS：schema.ts:461-471）。
            'error': <String, dynamic>{
              'name': 'ToolArgsError',
              'code': 'INVALID_ARGS'
            },
          if (shape == 'data.isError') 'isError': true,
        };
        c.foldEventForTest(SessionEvent.fromEnvelope(
            _env('tool/result', 11, data)));
        final tool = c.rows.firstWhere((r) => r.kind == ChatRowKind.toolCall);
        expect(tool.failed, isTrue, reason: shape);
        expect(tool.running, isFalse);
      });
    }

    test('无失败标记时不算失败', () async {
      final c = await withCall();
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'tool/result', 12, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': <String, dynamic>{
            'role': 'tool',
            'toolCallId': 'call-1',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': 'ok'},
            ],
          },
        },
      )));
      final tool = c.rows.firstWhere((r) => r.kind == ChatRowKind.toolCall);
      expect(tool.failed, isFalse);
    });
  });

  group('轨迹同步适配', () {
    test('一轮两条 assistant/message 各自成轨迹行', () {
      final fold = TrajectoryFold();
      fold.add(SessionEvent.fromEnvelope(_env(
        'turn/start', 20, <String, dynamic>{'turn': 1})));
      fold.add(SessionEvent.fromEnvelope(_env(
        'assistant/message', 21, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': 'A'},
            <String, dynamic>{
              'type': 'tool-call',
              'id': 'call-1',
              'name': 'read',
              'arguments': '{}',
            },
          ], source: <String, dynamic>{'kind': 'model'}),
        })));
      fold.add(SessionEvent.fromEnvelope(_env(
        'assistant/message', 22, <String, dynamic>{
          'turn': 1,
          'step': 2,
          'message': _msg('assistant', [
            <String, dynamic>{'type': 'text', 'text': 'B'},
          ], source: <String, dynamic>{'kind': 'model'}),
        })));
      final msgs = fold.rows.where((r) => r.kind == TrajKind.message).toList();
      expect(msgs.map((r) => r.text).toList(), <String>['A', 'B']);
    });

    test('旧形状 user/message 也能进轨迹', () {
      final fold = TrajectoryFold();
      fold.add(SessionEvent.fromEnvelope(_env(
        'user/message', 23, <String, dynamic>{
          'message': _msg('user', [
            <String, dynamic>{'type': 'text', 'text': '老用户消息'},
          ]),
          'source': <String, dynamic>{'kind': 'user'},
        })));
      final row = fold.rows.single;
      expect(row.kind, TrajKind.user);
      expect(row.text, '老用户消息');
    });

    test('纯 tool-call 的 step 出「仅工具调用」行，不把参数当正文', () {
      // 原版 layout.ts:806-814 的 summarizeAssistantActivity：没有 text/reasoning
      // 但存在 tool-call 块时，摘要写 t('layout.toolCallOnly')（=「仅工具调用」）。
      final fold = TrajectoryFold();
      fold.add(SessionEvent.fromEnvelope(_env(
        'assistant/message', 24, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': _msg('assistant', [
            <String, dynamic>{
              'type': 'tool-call',
              'id': 'call-2',
              'name': 'read',
              'arguments': '{"path":"/secret"}',
            },
          ], source: <String, dynamic>{'kind': 'model'}),
        })));
      final row = fold.rows.single;
      expect(row.kind, TrajKind.message);
      expect(row.text, '仅工具调用');
      expect(row.text.contains('/secret'), isFalse);
    });

    test('content 为空的 step 不出轨迹行', () {
      // surface.ts:141-142：空 content 投影成 null，只承载 usage。
      final fold = TrajectoryFold();
      fold.add(SessionEvent.fromEnvelope(_env(
        'assistant/message', 25, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': _msg('assistant', const <Map<String, dynamic>>[],
              source: <String, dynamic>{'kind': 'model'}),
        })));
      expect(fold.rows, isEmpty);
    });
  });
}