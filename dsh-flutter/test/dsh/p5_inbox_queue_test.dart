/// inbox / next-step 队列：投影解析与 updateQueue 契约（上游 rc.1）。
///
/// 契约：`state/controller.ts:210-221` 的 SessionQueuedItem 形状、
/// `commands.ts:449-521` 的三道校验与三种 action。纯函数级钉住，不依赖内核。
library;

import 'package:dsh_flutter/dsh/inbox_queue.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _item(
  String id, {
  String placement = 'queued',
  List<Map<String, dynamic>>? content,
  String? rpcId,
}) => <String, dynamic>{
  'id': id,
  'placement': placement,
  'rpcId': ?rpcId,
  'content': content ??
      <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '排队的内容'},
      ],
};

void main() {
  group('inbox 投影解析', () {
    test('next-turn 与 next-step 分别归类，顺序按投影顺序', () {
      final items = inboxFromValue(<String, dynamic>{
        'next-turn': <Object?>[_item('m1'), _item('m2')],
        'next-step': <Object?>[
          _item('s1', placement: 'steering'),
          _item('s2', placement: 'context'),
        ],
      });
      expect(items.map((i) => i.id).toList(), <String>['m1', 'm2', 's1', 's2']);
      expect(items.map((i) => i.placement).toList(), <InboxPlacement>[
        InboxPlacement.queued,
        InboxPlacement.queued,
        InboxPlacement.steering,
        InboxPlacement.context,
      ]);
    });

    test('next-turn 的条目一律是 queued（放置位置由所属数组决定）', () {
      final items = inboxFromValue(<String, dynamic>{
        'next-turn': <Object?>[_item('m1', placement: 'context')],
      });
      expect(items.single.placement, InboxPlacement.queued,
          reason: '与上游 queueItems（controller.ts:217-219）一致');
    });

    test('正文：只拼 text 块；非文本块单独计数', () {
      final items = inboxFromValue(<String, dynamic>{
        'next-turn': <Object?>[
          _item('m1', content: <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': '前半'},
            <String, dynamic>{
              'type': 'image',
              'attachment': <String, dynamic>{'attachmentId': 'a1'},
            },
            <String, dynamic>{'type': 'text', 'text': '后半'},
          ]),
        ],
      });
      expect(items.single.text, '前半后半');
      expect(items.single.nonTextBlocks, 1);
      expect(inboxEditableText(items.single), isNull,
          reason: '含非文本块时不可编辑（原版 textOf() 的 null 分支）');
    });

    test('纯文本条目可编辑；rpcId 原样保留', () {
      final items = inboxFromValue(<String, dynamic>{
        'next-turn': <Object?>[_item('m1', rpcId: 'rpc-9')],
      });
      expect(items.single.rpcId, 'rpc-9');
      expect(inboxEditableText(items.single), '排队的内容');
    });

    test('形状不对一律当空队列，绝不抛', () {
      expect(inboxFromValue(null), isEmpty);
      expect(inboxFromValue('x'), isEmpty);
      expect(inboxFromValue(<String, dynamic>{}), isEmpty);
      expect(inboxFromValue(<String, dynamic>{'next-turn': 'x'}), isEmpty);
      expect(
        inboxFromValue(<String, dynamic>{
          'next-turn': <Object?>[
            <String, dynamic>{'content': <Object>[]}, // 缺 id
            'not-a-map',
          ],
        }),
        isEmpty,
      );
    });

    test('条目数组形状：按自带 placement 分类', () {
      final items = inboxFromValue(<Object?>[
        _item('a'),
        _item('b', placement: 'steering'),
      ]);
      expect(items.map((i) => i.placement).toList(),
          <InboxPlacement>[InboxPlacement.queued, InboxPlacement.steering]);
    });
  });

  group('updateQueue 请求体（commands.ts:449-521）', () {
    test('三种 action 的 wire 形状', () {
      expect(inboxActionBody(InboxActionKind.remove),
          <String, dynamic>{'kind': 'remove'});
      expect(inboxActionBody(InboxActionKind.steer),
          <String, dynamic>{'kind': 'steer'});
      final edit = inboxActionBody(InboxActionKind.edit, text: '新内容');
      expect(edit['kind'], 'edit');
      expect(edit['content'], <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '新内容'},
      ]);
    });

    test('完整请求体字段：sessionId / itemId / action', () {
      final body = inboxUpdateQueueRequest(
        sessionId: 's1',
        itemId: 'm1',
        kind: InboxActionKind.remove,
      );
      expect(body.keys.toList()..sort(), <String>['action', 'itemId', 'sessionId']);
      expect(body['sessionId'], 's1');
      expect(body['itemId'], 'm1');
    });

    test('edit 前置校验：空白内容不发（内核对 non-whitespace 有硬校验）', () {
      expect(inboxEditAllowed('新内容'), isTrue);
      expect(inboxEditAllowed('   '), isFalse);
      expect(inboxEditAllowed('\n\t'), isFalse);
    });

    test('steer 可用性：必须正在跑且属 next-turn', () {
      expect(
        inboxSteerAllowed(placement: InboxPlacement.queued, running: true),
        isTrue,
      );
      expect(
        inboxSteerAllowed(placement: InboxPlacement.queued, running: false),
        isFalse,
        reason: '不跑了就不能引导（session/steer-unavailable）');
      expect(
        inboxSteerAllowed(placement: InboxPlacement.steering, running: true),
        isFalse,
        reason: 'next-step 条目不可 steer');
      expect(
        inboxSteerAllowed(placement: InboxPlacement.context, running: true),
        isFalse,
      );
    });
  });
}