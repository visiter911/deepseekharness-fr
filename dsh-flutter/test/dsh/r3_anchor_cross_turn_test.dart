/// 复核用：跨轮次时 `processGroupSignatureAt` 与 `buildProcessGroups` 是否同口径。
///
/// 本文件只做**取证**，不修改生产代码。
library;

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:flutter_test/flutter_test.dart';

ChatRow _user(String id, String turn) =>
    ChatRow(id: 'u:$id', kind: ChatRowKind.user, text: '问题', turnId: turn);

ChatRow _tool(String id, String turn) => ChatRow(
      id: 'tool:$id',
      kind: ChatRowKind.toolCall,
      toolName: 'read',
      toolArgs: '{}',
      turnId: turn,
    );

/// 各组的首成员 id（与 buildProcessGroups 的真实划分一致）。
List<String> _realFirstMembers(List<ChatRow> rows) {
  final scan = scanProcessGroups(rows, turnClosed: (String t) => true);
  return <String>[
    for (final ProcessRoot root in scan.roots)
      if (root is ProcessGroupRoot)
        scan.groups[root.groupKey]!.members.first,
  ];
}

void main() {
  test('跨轮：相邻两轮的第二轮过程行，签名是否误判为组首', () {
    // 真实顺序：每轮以 user 行开头（user 不是过程成员，天然切组）。
    final rows = <ChatRow>[
      _user('1', 't1'),
      _tool('c1', 't1'),
      _user('2', 't2'),
      _tool('c2', 't2'),
    ];

    expect(_realFirstMembers(rows), <String>['tool:c1', 'tool:c2']);

    // processGroupSignatureAt 只看 isProcessMember，不看 turnId。
    // 若与真实划分一致，tool:c2 应当是组首（签名非空）。
    expect(processGroupSignatureAt(rows, 'tool:c2'), isNotEmpty);
  });

  test('非人类来源轮（goal/schedule）：两轮都没有 user 行时是否误判', () {
    // client.dart:2873 只有 source.kind=='user' 才建 user 行；
    // goal 续跑 / schedule 唤醒 / 子代理通知 都不建。于是两轮之间可以没有切组行。
    final rows = <ChatRow>[
      _tool('c1', 't1'),
      _tool('c2', 't2'),
    ];
    expect(_realFirstMembers(rows), <String>['tool:c1', 'tool:c2']);
    expect(processGroupSignatureAt(rows, 'tool:c2'), isNotEmpty);
  });

  test('跨轮回归：两轮过程行相邻时，签名按轮次断开（tool:c2 必须是组首）', () {
    // 帧 N：t2 段还不存在（只有 t1 的工具），tool:c2 尚未出现。
    final before = <ChatRow>[
      _user('1', 't1'),
      _tool('c1', 't1'),
    ];
    // 帧 N+1：t2 段出现，且 t2 没有 user 行（goal 续跑 / schedule 唤醒）。
    final after = <ChatRow>[
      _user('1', 't1'),
      _tool('c1', 't1'),
      _tool('c2', 't2'),
    ];
    // 权威组划分：t1 一组、t2 一组，tool:c2 是 t2 自己的组首。
    expect(_realFirstMembers(after), <String>['tool:c1', 'tool:c2']);

    // 回归点：签名必须与权威划分同口径 —— 换轮也 flush。
    // 修之前这里返回空串（两轮过程行被并成一组，tool:c2 拿不到签名），
    // 缓存键因此无法区分「不是组首」与「是组首」，那段过程内容会整段消失。
    final String sigAfter = processGroupSignatureAt(after, 'tool:c2');
    expect(sigAfter, isNotEmpty,
        reason: 't2 是相邻的独立一组，它没有 user 行切开，只能靠 turnId 断开');

    // 可区分性：同一条 tool:c2 在「还不存在」与「已成组首」两帧下签名必须不同。
    final String sigBefore = processGroupSignatureAt(before, 'tool:c2');
    expect(sigBefore, isEmpty,
        reason: '帧 N 里根本没有这一行，自然没有组键');
    expect(sigAfter == sigBefore, isFalse,
        reason: '两帧签名必须不同，否则行缓存会把非组头 widget 复用成组头');

    // 且 t1 的组首签名不受影响（两轮各自独立，不能互相吞并）。
    expect(processGroupSignatureAt(after, 'tool:c1'), isNotEmpty);
  });

  test('跨轮回归：两轮各自成为独立组，签名互不相同', () {
    final rows = <ChatRow>[
      _tool('c1', 't1'),
      _tool('c2', 't2'),
    ];
    expect(_realFirstMembers(rows), <String>['tool:c1', 'tool:c2']);
    final String s1 = processGroupSignatureAt(rows, 'tool:c1');
    final String s2 = processGroupSignatureAt(rows, 'tool:c2');
    expect(s1, isNotEmpty);
    expect(s2, isNotEmpty);
    expect(s1 == s2, isFalse, reason: '两组首成员不同，组键必然不同');
  });
  test('跨轮 + 轮间有正文：基准对照', () {
    final rows = <ChatRow>[
      _tool('c1', 't1'),
      ChatRow(id: 'a:9', kind: ChatRowKind.assistant, text: '答', turnId: 't1'),
      _tool('c2', 't2'),
    ];
    expect(_realFirstMembers(rows), <String>['tool:c1', 'tool:c2']);
    expect(processGroupSignatureAt(rows, 'tool:c2'), isNotEmpty);
  });
}