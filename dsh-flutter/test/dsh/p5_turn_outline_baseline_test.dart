/// turnOutline：snapshot 的 baseline 投影必须盖住「重放尾部事件」的结果。
///
/// snapshot 只带尾部 maxMessages（约 60 条）事件，重放只能折出最近几轮；
/// baseline 的 `projections.turnOutline` 是整份投影。若顺序反了（先替换投影、
/// 再重放），长会话导航就只剩最后几轮。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/inbox_queue.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _event(String type, int seq, Map<String, dynamic> data) =>
    <String, dynamic>{
      'type': 'event',
      'event': <String, dynamic>{
        'type': type,
        'seq': seq,
        'time': 1000 + seq,
        'surfaceOp': 'append',
        'data': data,
      },
    };

/// 一轮的完整事件组（turn/start + 用户消息 + 助手回复 + turn/end）。
List<Map<String, dynamic>> _turnEvents(int turn, int baseSeq) =>
    <Map<String, dynamic>>[
      _event('turn/start', baseSeq, <String, dynamic>{'turn': turn, 'step': 0}),
      _event('user/message', baseSeq + 1, <String, dynamic>{
        'role': 'user',
        'source': <String, dynamic>{'kind': 'user'},
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': '第 $turn 轮问题'},
        ],
      }),
      _event('assistant/message', baseSeq + 2, <String, dynamic>{
        'turn': turn,
        'step': 0,
        'message': <String, dynamic>{
          'role': 'assistant',
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': '第 $turn 轮回答'},
          ],
        },
      }),
      _event('turn/end', baseSeq + 3, <String, dynamic>{
        'turn': turn,
        'reason': <String, dynamic>{'kind': 'completed'},
      }),
    ];

/// 一整份 turnOutline 投影（1..n 轮）。
List<Map<String, dynamic>> _fullOutline(int n) => <Map<String, dynamic>>[
  for (int t = 1; t <= n; t++)
    <String, dynamic>{
      'turn': t,
      'seq': (t - 1) * 4 + 1,
      'prompt': '第 $t 轮问题',
      'response': '第 $t 轮回答',
    },
];

void main() {
  test('长会话：尾部事件只覆盖最近几轮，baseline 全量投影保住早期轮', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);

    // 20 轮，但 snapshot 只带最后 3 轮的事件。
    final records = <Map<String, dynamic>>[
      for (int t = 18; t <= 20; t++) ..._turnEvents(t, (t - 1) * 4 + 1),
    ];
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 79,
      'records': records,
      'projections': <String, dynamic>{'turnOutline': _fullOutline(20)},
    });

    expect(c.turnOutline.map((e) => e.turn).toList(),
        List<int>.generate(20, (i) => i + 1),
        reason: '导航必须保留全部 20 轮，而不是只剩尾部重放折出的 3 轮');
    expect(c.turnOutline.first.prompt, '第 1 轮问题');
  });

  test('短会话无回归：投影与重放结果一致时仍是全部轮次', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 7,
      'records': <Map<String, dynamic>>[
        ..._turnEvents(1, 1),
        ..._turnEvents(2, 5),
      ],
      'projections': <String, dynamic>{'turnOutline': _fullOutline(2)},
    });
    expect(c.turnOutline.map((e) => e.turn).toList(), <int>[1, 2]);
    expect(c.turnOutline.last.response, '第 2 轮回答');
  });

  test('投影缺席时回落到重放折出的结果（不丢已有轮次）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 3,
      'records': <Map<String, dynamic>>[_event('turn/start', 1, <String, dynamic>{'turn': 1, 'step': 0})],
    });
    expect(c.turnOutline, isNotEmpty,
        reason: '没有投影时必须保留重放折出来的轮次');
  });

  test('snapshot 的 projections.inbox 读进 client.inbox（内核只在 baseline 下发）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 7,
      'records': <Map<String, dynamic>>[..._turnEvents(1, 1)],
      'projections': <String, dynamic>{
        'turnOutline': _fullOutline(1),
        // 内核形状（engine.cc:2469-2475 的 InboxWireView）。
        'inbox': <String, dynamic>{
          'next-turn': <Object?>[
            <String, dynamic>{
              'id': 'm1',
              'content': <Map<String, dynamic>>[
                <String, dynamic>{'type': 'text', 'text': '排队的一条'},
              ],
            },
          ],
          'next-step': <Object?>[],
        },
      },
    });
    expect(c.inbox, hasLength(1),
        reason: '内核从不推 type:inbox 增量，必须从 baseline 投影读到');
    expect(c.inbox.single.id, 'm1');
    expect(c.inbox.single.placement, InboxPlacement.queued);
    expect(c.inbox.single.text, '排队的一条');
  });

  test('updateQueue 打到 session/updateQueue（内核注册名）', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(() {
      c.setRpcTransportForTest(null);
      c.dispose();
    });
    final calls = <(String, Map<String, dynamic>)>[];
    c.setRpcTransportForTest((String endpoint, Map<String, dynamic> args) async {
      calls.add((endpoint, args));
      return <String, dynamic>{};
    });
    c.setSessionIdForTest('s1');
    const item = InboxItem(id: 'm1', placement: InboxPlacement.queued);
    final err = await c.updateQueue(item, kind: InboxActionKind.remove);
    expect(err, isNull);
    expect(calls, hasLength(1));
    expect(calls.single.$1, 'session/updateQueue',
        reason: '裸名 updateQueue 会 not-found（内核挂的是 session/ 前缀）');
    // 审计 L1：session/updateQueue 注册形状是 **kRequest**，args 必须包在
    // `request` 里；早先这里断言的是扁平体（正是那个真机必失败的形状）。
    final Map<String, dynamic> inner =
        calls.single.$2['request'] as Map<String, dynamic>;
    expect(inner['sessionId'], 's1');
    expect(inner['itemId'], 'm1');
    expect(calls.single.$2.containsKey('sessionId'), isFalse,
        reason: 'kRequest 下外层只能有 request 一个键');
  });
}