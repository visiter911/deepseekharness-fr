/// 批次 A：unknown-surface 兜底行 + 用户消息附加内容块（数据层接线）。
///
/// 期望值全部来自原版源码：
///   * 兜底节点的建行条件与载荷：`dsh-client-ui-chat/src/client/conversation-nodes/fallback.ts:16-33`；
///   * 兜底节点渲染成 JSON 卡：`chat/MessageItem.tsx:398-410`；
///   * `UnknownSurfaceNode` 字段：`dsh-client-ui-conversation/src/client/contract/records.ts:216-223`；
///   * append-surface 判据：`dsh-session/src/surface.ts:50-56,89-93`；
///   * system/message 被 system-message 定义认领：`conversation-nodes/request-prompt.ts:64-88`；
///   * 用户附加块拆法：`chat/MessageItem.tsx:20-40` 的 `contentParts` +
///     `:207-213` 的 `extraBlocks: parts.rest`；渲染 `chat/UserContent.tsx:47-52`。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/unknown_surface.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _env(
  String type,
  int seq,
  Map<String, dynamic> data, {
  int? time,
  Object? surfaceOp = 'append',
}) => <String, dynamic>{
  'type': 'event',
  'event': <String, dynamic>{
    'type': type,
    'seq': seq,
    'time': time ?? 1000 + seq,
    'data': data,
    'surfaceOp': ?surfaceOp,
  },
};

DshClient _client() => DshClient(baseUrl: 'http://127.0.0.1:1');

void main() {
  group('未知 surface 事件兜底（fallback.ts:16-33）', () {
    test('没人认领的 append-surface 事件会建一条 unknownSurface 行，载荷四件齐全', () {
      final DshClient c = _client();
      addTearDown(c.dispose);
      c.foldEventForTest(
        SessionEvent.fromEnvelope(
          _env('developer/message', 7, <String, dynamic>{
            'turn': 1,
            'step': 1,
            'message': <String, dynamic>{
              'role': 'developer',
              'content': <Map<String, dynamic>>[
                <String, dynamic>{'type': 'text', 'text': '插件注入的提示'},
              ],
            },
          }, time: 4321),
        ),
      );

      final ChatRow row = c.rows.single;
      expect(row.kind, ChatRowKind.unknownSurface);
      expect(row.timeMs, 4321, reason: 'records.ts:219-220 的 time 来自事件');
      final Object? payload = row.unknownSurface;
      expect(payload is UnknownSurface, isTrue);
      final UnknownSurface node = payload! as UnknownSurface;
      expect(node.seq, 7);
      expect(node.time, 4321);
      expect(node.type, 'developer/message');
      expect(node.data, isA<Map<String, dynamic>>());
      expect(node.kind, 'unknown', reason: 'fallback.ts:23 的 kind');
      expect(
        node.label,
        '未知 surface 事件：developer/message',
        reason: 'MessageItem.tsx:404 + locale.ts:162',
      );
    });

    test('替换副本（surfaceOp 非 append）不是未知 surface（surface.ts:89-93）', () {
      final DshClient c = _client();
      addTearDown(c.dispose);
      c.foldEventForTest(
        SessionEvent.fromEnvelope(
          _env(
            'system/message',
            8,
            <String, dynamic>{'turn': 1, 'step': 1},
            surfaceOp: <String, dynamic>{
              'op': 'replace',
              'startSeq': 1,
              'endSeq': 2,
            },
          ),
        ),
      );
      expect(c.rows, isEmpty);
    });

    test(
      'system/message 被原版 system-message 定义认领，不落到兜底（request-prompt.ts:64-88）',
      () {
        final DshClient c = _client();
        addTearDown(c.dispose);
        c.foldEventForTest(
          SessionEvent.fromEnvelope(
            _env('system/message', 9, <String, dynamic>{
              'turn': 1,
              'step': 1,
              'message': <String, dynamic>{
                'role': 'system',
                'content': <Map<String, dynamic>>[
                  <String, dynamic>{'type': 'text', 'text': '你是助手'},
                ],
              },
            }),
          ),
        );
        expect(
          c.rows.where((ChatRow r) => r.kind == ChatRowKind.unknownSurface),
          isEmpty,
          reason: '原版明写 unknown-surface 兜底不得把系统提示词画成对话行',
        );
      },
    );

    test('不是 surface 类型的事件（如插件自定义事件）不会被兜底认领', () {
      final DshClient c = _client();
      addTearDown(c.dispose);
      c.foldEventForTest(
        SessionEvent.fromEnvelope(
          _env('plugin/whatever', 10, <String, dynamic>{'anything': 1}),
        ),
      );
      expect(c.rows, isEmpty);
    });

    test('多个未知事件按 seq 各自成行，id 不撞', () {
      final DshClient c = _client();
      addTearDown(c.dispose);
      for (int seq = 1; seq <= 3; seq++) {
        c.foldEventForTest(
          SessionEvent.fromEnvelope(
            _env('developer/message', seq, <String, dynamic>{
              'turn': 1,
              'step': 1,
              'seqNo': seq,
            }),
          ),
        );
      }
      expect(c.rows.length, 3);
      expect(c.rows.map((ChatRow r) => r.id).toSet().length, 3);
      expect(
        c.rows.every((ChatRow r) => r.kind == ChatRowKind.unknownSurface),
        isTrue,
      );
    });

    test('缺 surfaceOp 的旧内核事件按 append 处理（仍进兜底）', () {
      final DshClient c = _client();
      addTearDown(c.dispose);
      c.foldEventForTest(
        SessionEvent.fromEnvelope(
          _env('developer/message', 11, <String, dynamic>{
            'turn': 1,
            'step': 1,
          }, surfaceOp: null),
        ),
      );
      expect(c.rows.single.kind, ChatRowKind.unknownSurface);
    });

    test('isUnknownSurfaceEvent 的认领判据与本端 case 表一致（不改既有语义）', () {
      expect(
        isUnknownSurfaceEvent('tool/result', 'append', claimedByClient: false),
        isTrue,
      );
      expect(
        isUnknownSurfaceEvent('plugin/x', 'append', claimedByClient: false),
        isFalse,
      );
      expect(
        isUnknownSurfaceEvent('tool/result', 'append', claimedByClient: true),
        isFalse,
      );
    });
  });

  group('用户消息附加内容块（MessageItem.tsx:20-40 / :207-213）', () {
    test('建用户行时把非 text 块带上（正文仍走 messageText，不受影响）', () {
      final DshClient c = _client();
      addTearDown(c.dispose);
      c.foldEventForTest(
        SessionEvent.fromEnvelope(
          _env('user/message', 1, <String, dynamic>{
            'role': 'user',
            'id': 'm1',
            'source': <String, dynamic>{'kind': 'user'},
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': '看这个'},
              <String, dynamic>{
                'type': 'custom-plugin-block',
                'payload': <String, dynamic>{'a': 1},
              },
            ],
          }),
        ),
      );
      final ChatRow row = c.rows.single;
      expect(row.kind, ChatRowKind.user);
      expect(row.text, '看这个', reason: '正文定义不变（只认 text 块）');
      expect(row.userExtraBlocks, hasLength(1));
      expect(row.userExtraBlocks.single['type'], 'custom-plugin-block');
    });

    test('只有附加块、没有正文：行不建（既有语义不变），但拆块函数照样给块', () {
      // client 的 user/message 分支有既定的 text.isEmpty -> break（不是本批改的
      // 语义）；这里只证明拆块函数本身按原版口径给出 rest。
      final Map<String, dynamic> message = <String, dynamic>{
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'reasoning', 'text': '内部推理'},
        ],
      };
      expect(messageText(message), '');
      expect(userExtraBlocksOf(message), hasLength(1));
    });

    test('image/file 块带 attachment 的进附件、不算附加块（:31-36）', () {
      final List<Map<String, dynamic>> rest = userExtraBlocksOf(
        <String, dynamic>{
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': '图'},
            <String, dynamic>{
              'type': 'image',
              'attachment': <String, dynamic>{'attachmentId': 'a1'},
            },
            <String, dynamic>{
              'type': 'file',
              'attachment': <String, dynamic>{'name': 'x.txt', 'bytes': 3},
            },
            <String, dynamic>{'type': 'tool-addition', 'name': 'read'},
          ],
        },
      );
      expect(rest, hasLength(1));
      expect(rest.single['type'], 'tool-addition');
    });

    test('缺 attachment 的 image/file、text 不是字符串的块都进 rest', () {
      final List<Map<String, dynamic>> rest = userExtraBlocksOf(
        <String, dynamic>{
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'image'},
            <String, dynamic>{'type': 'file'},
            <String, dynamic>{'type': 'text', 'text': 42},
          ],
        },
      );
      expect(rest, hasLength(3));
    });

    test('旧形状：content 是字符串 -> 没有块结构，返回空表（不猜）', () {
      expect(userExtraBlocksOf(<String, dynamic>{'content': '纯文本'}), isEmpty);
      expect(userExtraBlocksOf(<String, dynamic>{}), isEmpty);
      expect(userExtraBlocksOf(null), isEmpty);
    });

    test('非对象块按原版 rest.push(block) 原样收下（包成 data 键）', () {
      final List<Map<String, dynamic>> rest = userExtraBlocksOf(
        <String, dynamic>{
          'content': <Object?>['裸字符串'],
        },
      );
      expect(rest.single['data'], '裸字符串');
    });

    test('copyWith 透传 userExtraBlocks 与 unknownSurface', () {
      const UnknownSurface node = UnknownSurface(
        seq: 3,
        time: 100,
        type: 'developer/message',
        data: <String, dynamic>{'k': 'v'},
      );
      final ChatRow row = ChatRow(
        id: 'u:3',
        kind: ChatRowKind.unknownSurface,
        userExtraBlocks: <Map<String, dynamic>>[
          <String, dynamic>{'type': 'x'},
        ],
        unknownSurface: node,
      );
      final ChatRow updated = row.copyWith(running: false, failed: true);
      expect(updated.userExtraBlocks, same(row.userExtraBlocks));
      expect(updated.unknownSurface, same(node));
      expect(updated.kind, ChatRowKind.unknownSurface);
    });
  });
}
