/// `chat_page._updateQueueItem` 必须接住 `updateQueue` 返回的错误串并提示用户。
///
/// 根因：早先 `await _client.updateQueue(...)` 的返回值被**直接丢弃**，
/// 内核拒绝（如 `session/steer-unavailable`）时界面毫无反应。
library;
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/inbox_queue.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/ui/queue_dock.dart';
import 'package:flutter_test/flutter_test.dart';

/// 让 `updateQueue` 失败的假 transport。
DshRpcTransport failingWith(String message) =>
    (String endpoint, Map<String, dynamic> args) async => throw StateError(message);

void main() {
  test('updateQueue 失败时返回错误串（供 chat_page 提示）', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    // 说明：steer 有**前置校验**（必须还在跑 + 条目是 queued），条件不满足时
    // 根本到不了 RPC；这里用 remove 走真实请求路径，专测「RPC 失败 -> 错误串」。
    c.setRpcTransportForTest(failingWith('session/queue-item-not-found: 已开始发送'));
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 0,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[
            <String, dynamic>{'id': 'i1', 'content': <dynamic>[]},
          ],
        },
      },
    });
    final InboxItem item = c.inbox.single;
    final String? err = await c.updateQueue(item, kind: InboxActionKind.remove);
    expect(err, isNotNull, reason: '失败必须把错误串交给调用方');
    expect(err, contains('queue-item-not-found'));
    expect(c.inbox.length, 1, reason: '失败不该改本地队列');
  });

  test('失败文案口径：QueueStrings 三个常量都存在且非空', () {
    expect(QueueStrings.editFailed, isNotEmpty);
    expect(QueueStrings.removeFailed, isNotEmpty);
    expect(QueueStrings.steerFailed, isNotEmpty);
  });

  test('_notifyQueue 走 noteNotice 上屏一条错误行（用户可见）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    // chat_page 的 _notifyQueue 实现就是 _client.noteNotice(text, error:)。
    c.noteNotice('${QueueStrings.steerFailed}（session/steer-unavailable）', error: true);
    expect(
      c.rows.any((r) =>
          r.kind == ChatRowKind.failure && r.text.contains(QueueStrings.steerFailed)),
      isTrue,
      reason: '错误提示必须以 failure 行出现在对话里',
    );
  });
}
