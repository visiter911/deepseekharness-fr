/// 队列条 UI 不刷新（edit/remove/steer 成功后界面不动）的回归。
///
/// 根因：本内核从不推 `type:'inbox'` 增量，队列只在 baseline 下发一次，
/// 而 `updateQueue` 成功后没有就地更新本地快照。
library;
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/inbox_queue.dart';
import 'package:flutter_test/flutter_test.dart';

InboxItem _item(String id, InboxPlacement p, String text) => InboxItem(
  id: id,
  placement: p,
  rpcId: 'r-$id',
  content: <Map<String, dynamic>>[
    <String, dynamic>{'type': 'text', 'text': text},
  ],
);

void main() {
  group('inboxApplyUpdate（纯 helper）', () {
    test('edit：替换 content 为提交的纯文本，保留 id/placement/rpcId', () {
      final List<InboxItem> items = <InboxItem>[
        _item('a', InboxPlacement.queued, '旧文本'),
        _item('b', InboxPlacement.queued, '第二条'),
      ];
      final List<InboxItem> next = inboxApplyUpdate(
        items,
        itemId: 'a',
        kind: InboxActionKind.edit,
        text: '新文本',
      );
      expect(next[0].text, '新文本');
      expect(next[0].id, 'a');
      expect(next[0].placement, InboxPlacement.queued);
      expect(next[0].rpcId, 'r-a');
      expect(next[1].text, '第二条', reason: '其它条目不受影响');
      expect(items[0].text, '旧文本', reason: '输入列表不被就地修改');
    });

    test('remove：删掉该条，其余顺序不变', () {
      final List<InboxItem> items = <InboxItem>[
        _item('a', InboxPlacement.queued, 'A'),
        _item('b', InboxPlacement.queued, 'B'),
        _item('c', InboxPlacement.queued, 'C'),
      ];
      final List<InboxItem> next =
          inboxApplyUpdate(items, itemId: 'b', kind: InboxActionKind.remove);
      expect(next.map((i) => i.id).toList(), <String>['a', 'c']);
    });

    test('steer：queued -> steering，并移到末尾（保留 id/content/rpcId）', () {
      final List<InboxItem> items = <InboxItem>[
        _item('a', InboxPlacement.queued, 'A'),
        _item('b', InboxPlacement.queued, 'B'),
      ];
      final List<InboxItem> next =
          inboxApplyUpdate(items, itemId: 'a', kind: InboxActionKind.steer);
      expect(next.map((i) => i.id).toList(), <String>['b', 'a'],
          reason: '内核 steer = 从 next-turn 删、插到 next-step 尾');
      expect(next.last.placement, InboxPlacement.steering);
      expect(next.last.text, 'A', reason: '内容不变');
      expect(next.last.rpcId, 'r-a');
    });

    test('条目不存在：原样返回同一个实例（不谎报改动）', () {
      final List<InboxItem> items = <InboxItem>[_item('a', InboxPlacement.queued, 'A')];
      expect(
        identical(inboxApplyUpdate(items, itemId: 'zz', kind: InboxActionKind.remove),
            items),
        isTrue,
      );
    });
  });

  group('DshClient.updateQueue 成功后 _inbox 立即反映', () {
    DshClient newClient({
      required List<Map<String, dynamic>> nextTurn,
    }) {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      c.setSessionIdForTest('s1');
      // updateQueue 走 `rpc` -> `rpcResult` -> `_http!`。测试里没有真连接，
      // 用 transport 替身接管（它在 `rpc` 的第一道分支里就被命中，不会真发包）。
      c.setRpcTransportForTest(
        (String endpoint, Map<String, dynamic> args) async => <String, dynamic>{},
      );
      c.applySnapshotForTest(<String, dynamic>{
        'cursor': 0,
        'records': const <Map<String, dynamic>>[],
        'projections': <String, dynamic>{
          'inbox': <String, dynamic>{'next-turn': nextTurn},
        },
      });
      return c;
    }

    test('edit 成功后队列条内容更新且触发 notify', () async {
      final DshClient c = newClient(nextTurn: <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'i1',
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': '旧' },
          ],
        },
      ]);
      addTearDown(c.dispose);
      int notified = 0;
      c.addListener(() => notified++);
      final InboxItem item = c.inbox.single;
      final String? err =
          await c.updateQueue(item, kind: InboxActionKind.edit, text: '新');
      expect(err, isNull);
      expect(c.inbox.single.text, '新', reason: '成功后本地队列必须更新');
      expect(notified, greaterThan(0), reason: '必须 notifyListeners 让 UI 重绘');
    });

    test('remove 成功后条目消失', () async {
      final DshClient c = newClient(nextTurn: <Map<String, dynamic>>[
        <String, dynamic>{'id': 'i1', 'content': <dynamic>[]},
        <String, dynamic>{'id': 'i2', 'content': <dynamic>[]},
      ]);
      addTearDown(c.dispose);
      final InboxItem item = c.inbox.first;
      expect(await c.updateQueue(item, kind: InboxActionKind.remove), isNull);
      expect(c.inbox.map((i) => i.id).toList(), <String>['i2']);
    });

    test('steer 成功后条目变为 steering 并移到最后', () async {
      final DshClient c = newClient(nextTurn: <Map<String, dynamic>>[
        <String, dynamic>{'id': 'i1', 'content': <dynamic>[]},
        <String, dynamic>{'id': 'i2', 'content': <dynamic>[]},
      ]);
      addTearDown(c.dispose);
      // steer 要求「还在跑」：先开一个 attempt。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'start',
        'attemptId': 'att-1',
        'revision': 0,
      });
      final InboxItem item = c.inbox.firstWhere((i) => i.id == 'i1');
      final String? err =
          await c.updateQueue(item, kind: InboxActionKind.steer);
      expect(err, isNull);
      expect(c.inbox.last.id, 'i1');
      expect(c.inbox.last.placement, InboxPlacement.steering);
    });

    test('会话在 RPC 在途期间切走：不把结果落到新会话队列', () async {
      final DshClient c = newClient(nextTurn: <Map<String, dynamic>>[
        <String, dynamic>{'id': 'i1', 'content': <dynamic>[]},
      ]);
      addTearDown(c.dispose);
      final InboxItem item = c.inbox.single;
      // 在 rpc 飞行中切会话：用 transport 里同步改 sessionId 模拟。
      c.setRpcTransportForTest((String endpoint, Map<String, dynamic> args) async {
        c.setSessionIdForTest('s2');
        return <String, dynamic>{};
      });
      expect(await c.updateQueue(item, kind: InboxActionKind.remove), isNull);
      expect(c.inbox.length, 1, reason: '换了会话就不该动本地队列');
    });
  });
}
