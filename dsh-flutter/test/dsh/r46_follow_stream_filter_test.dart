/// 1.9.46 回归（home-think）：`_onFrame` 的 follow streamId 过滤范围过宽。
///
/// 72975e0（v1.9.41 快照）为了防旧 follow 流的 snapshot/event 重放进新会话，
/// 写成「带 streamId 且 != follow 的 item 帧一律丢」。同一个 socket 上还有
/// `events`（waterfall 审批/提问、emit、kernel/dataChanged、plugin/needsRender）
/// 与 `workspaces`（baseline/upsert）两条流，它们的 streamId 本来就不等于
/// follow —— 于是全被丢掉：审批/提问弹窗永远不出现（模型侧卡在等待）、
/// 工作区清单与增量全部失效。这里钉住「只拦 follow 内容帧」的判据。
library;

import 'dart:convert';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DshClient connected() {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    // 连接成功后 follow 流一定非空（connect → _openFollowStream 设 'follow'，
    // switchSession 设 'follow-<micros>'）。
    c.setFollowStreamIdForTest('follow-1');
    return c;
  }

  test('follow 打开时 workspace/follow 的 baseline 仍然生效', () {
    final DshClient c = connected();
    c.feedFrameForTest(jsonEncode(<String, dynamic>{
      'type': 'item',
      'streamId': 'workspaces',
      'value': <String, dynamic>{
        'type': 'baseline',
        'items': <Object?>[
          <String, dynamic>{
            'workspaceId': 'w1',
            'path': '/a',
            'title': 'a',
            'defaultEnvironmentId': 'e1',
          },
        ],
        'environments': <Object?>[
          <String, dynamic>{
            'environmentId': 'e1',
            'resources': <Object?>[
              <String, dynamic>{'kind': 'dir', 'path': '/a'},
            ],
          },
        ],
      },
    }));
    expect(c.workspaces.length, 1,
        reason: '已连接时 workspace baseline 不能被 follow 过滤器吞掉');
    expect(c.workspaces.single.id, 'w1');
  });

  test('follow 打开时 events 流的 waterfall 审批帧仍然生效', () {
    final DshClient c = connected();
    c.feedFrameForTest(jsonEncode(<String, dynamic>{
      'type': 'item',
      'streamId': 'events',
      'value': <String, dynamic>{
        'type': 'waterfall',
        'event': 'approval/request',
        'eventId': 'evt-1',
        'agentId': 'agent-1',
        'request': <String, dynamic>{
          'toolName': 'pwsh',
          'callId': 'call-1',
          'reason': 'danger',
        },
      },
    }));
    expect(c.pendingApproval, isNotNull,
        reason: '审批帧在 events 流上，不能因为 streamId != follow 被丢');
    expect(c.pendingApproval!.toolName, 'pwsh');
    expect(c.pendingApproval!.callId, 'call-1');
  });

  test('旧 follow 流的迟到 snapshot 仍被丢弃（审计 #3 的防护不破）', () {
    final DshClient c = connected();
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 1,
      'records': <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'event',
          'event': <String, dynamic>{
            'type': 'user/message',
            'seq': 1,
            'time': 1,
            'data': <String, dynamic>{
              'role': 'user',
              'source': <String, dynamic>{'kind': 'user'},
              'content': <Map<String, dynamic>>[
                <String, dynamic>{'type': 'text', 'text': 'new-session'},
              ],
            },
          },
        },
      ],
    });
    final int before = c.rows.length;
    c.feedFrameForTest(jsonEncode(<String, dynamic>{
      'type': 'item',
      'streamId': 'follow-old',
      'value': <String, dynamic>{
        'type': 'snapshot',
        'cursor': 99,
        'records': <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'event',
            'event': <String, dynamic>{
              'type': 'user/message',
              'seq': 2,
              'time': 2,
              'data': <String, dynamic>{
                'role': 'user',
                'source': <String, dynamic>{'kind': 'user'},
                'content': <Map<String, dynamic>>[
                  <String, dynamic>{'type': 'text', 'text': 'old-session'},
                ],
              },
            },
          },
        ],
      },
    }));
    expect(c.rows.length, before, reason: '旧 follow 快照不能重放进当前会话');
    expect(c.rows.any((r) => r.text.contains('old-session')), isFalse);
  });

  test('当前 follow 流的 snapshot 仍然正常折叠', () {
    final DshClient c = connected();
    c.feedFrameForTest(jsonEncode(<String, dynamic>{
      'type': 'item',
      'streamId': 'follow-1',
      'value': <String, dynamic>{
        'type': 'snapshot',
        'cursor': 1,
        'records': <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'event',
            'event': <String, dynamic>{
              'type': 'user/message',
              'seq': 1,
              'time': 1,
              'data': <String, dynamic>{
                'role': 'user',
                'source': <String, dynamic>{'kind': 'user'},
                'content': <Map<String, dynamic>>[
                  <String, dynamic>{'type': 'text', 'text': 'current'},
                ],
              },
            },
          },
        ],
      },
    }));
    expect(c.rows.any((r) => r.text.contains('current')), isTrue);
  });

  test('baseline 铺平后水位推进：重放 index<=nextIndex-1 的 chunk 不重复追加', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 1,
      'records': <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'event',
          'event': <String, dynamic>{
            'type': 'turn/start',
            'seq': 1,
            'time': 1,
            'data': <String, dynamic>{'turn': 1, 'step': 0},
          },
        },
      ],
      'assistantStream': <String, dynamic>{
        'revision': 3,
        'activeAttempt': <String, dynamic>{
          'attemptId': 'a1',
          'nextIndex': 2,
          'stream': <Map<String, dynamic>>[
            <String, dynamic>{
              'chunk': <String, dynamic>{'type': 'text', 'text': 'AB'},
            },
          ],
        },
      },
    });
    // baseline 已画出 AB；index 1 是已应用的旧块，重放不能再追加。
    c.assistantChunkForTest(attemptId: 'a1', revision: 4, index: 1, text: 'B');
    c.assistantChunkForTest(attemptId: 'a1', revision: 5, index: 2, text: 'C');
    final String text =
        c.rows.where((r) => r.kind == ChatRowKind.assistant).map((r) => r.text).join();
    expect(text, 'ABC');
  });
}