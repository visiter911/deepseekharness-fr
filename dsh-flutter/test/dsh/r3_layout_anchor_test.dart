/// 「正在思考」错位：过程组的切分与整轮控件的锚点。
///
/// 用户反馈「正在思考这个位置有时候不太对」可归纳成两条真实缺陷：
///   1. **整轮控件跟着「首个组」走**：一轮里只要出现「正文 → 工具 → 正文 →
///      工具」，过程行就被正文切成多个组（`buildProcessGroups` 遇非过程行即
///      flush），而 `TurnProcessView`（「…，正在思考下一步 / 已完成，用时 N」）
///      早先画在首个组的组头位 —— 于是它被夹在第一段正文与第二批工具之间，
///      看起来和上下文无关。原版它锚在 `controlAnchorSeq + processControl(-0.1)`，
///      即该轮首个过程证据之前，整轮只有一个。
///   2. **行缓存键漏了组键**：同一行可能先不是组锚点、后因新到的过程行变成
///      组首成员；缓存只按 (行对象, 是否轮末) 判定时，旧的非组头 widget 被
///      原样复用，该行不画组头、而组体仍走 `SizedBox.shrink` 分支，整段消失。
library;


import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:flutter_test/flutter_test.dart';

ChatRow _user(String id, String turn) =>
    ChatRow(id: 'u:$id', kind: ChatRowKind.user, text: '问题', turnId: turn);

ChatRow _reply(String id, String turn) =>
    ChatRow(id: 'a:$id', kind: ChatRowKind.assistant, text: '回答', turnId: turn);

ChatRow _tool(String id, String turn) => ChatRow(
      id: 'tool:$id',
      kind: ChatRowKind.toolCall,
      toolName: 'read',
      toolArgs: '{"file_path":"a.dart"}',
      turnId: turn,
    );

/// 过程组首成员的行 id（按组在轮内的出现顺序）。
List<String> _firstMembers(List<ChatRow> rows, {bool closed = false}) {
  final scan = scanProcessGroups(rows, turnClosed: (String t) => closed);
  return <String>[
    for (final ProcessRoot root in scan.roots)
      if (root is ProcessGroupRoot)
        scan.groups[root.groupKey]!.members.first,
  ];
}

void main() {
  group('过程组切分：一轮可以有多个组', () {
    test('纯工具轮：只有一个组，首成员是第一件工具', () {
      final rows = <ChatRow>[_user('1', 't1'), _tool('c1', 't1'), _tool('c2', 't1')];
      expect(_firstMembers(rows), <String>['tool:c1']);
    });

    test('正文 → 工具 → 正文 → 工具：切成两个组（不是一组）', () {
      final rows = <ChatRow>[
        _user('1', 't1'),
        _reply('2', 't1'),
        _tool('c1', 't1'),
        _reply('3', 't1'),
        _tool('c2', 't1'),
      ];
      expect(_firstMembers(rows), <String>['tool:c1', 'tool:c2'],
          reason: '正文把过程行切成多段；这就是「组头出现在中间」的结构来源');
    });

    test('组未闭合时标题带运行中文案（「…，正在思考下一步」）', () {
      final rows = <ChatRow>[_user('1', 't1'), _tool('c1', 't1')];
      final scan = scanProcessGroups(rows, turnClosed: (String t) => false);
      final group = scan.groups.values.single;
      expect(group.closed, isFalse);
      // 已结束组的标题才是完成摘要；运行中的组走 processLiveLabel。
      expect(processLiveLabel(group.summary), contains('正在思考下一步'));
    });
  });

  group('整轮控件锚点：整轮只有一个，且在该轮**第一行**上（不论 kind）', () {
    test('锚点取本轮第一行的 id（不是首个过程成员）', () {
      final rows = <ChatRow>[
        _user('1', 't1'),
        _reply('2', 't1'),
        _tool('c1', 't1'),
        _reply('3', 't1'),
        _tool('c2', 't1'),
      ];
      final anchors = computeTurnProcessAnchors(rows);
      expect(anchors, <String, String>{'t1': 'u:1'}, reason: '「…，正在思考下一步 / 已完成，用时 N」属于整轮：它要画在本轮第一行之前，而不是夹在「正文 → 工具 → 正文」的第一段过程内容里');
    });

    test('锚点与「首个组的首成员」不再一致：首组前还有正文时取更早的第一行', () {
      final rows = <ChatRow>[
        _user('1', 't1'),
        _reply('2', 't1'),
        _tool('c1', 't1'),
        _reply('3', 't1'),
        _tool('c2', 't1'),
      ];
      final anchors = computeTurnProcessAnchors(rows);
      expect(anchors['t1'], 'u:1');
      expect(_firstMembers(rows).first, 'tool:c1',
          reason: '组切分口径没变：组首成员仍是第一件工具，变的只是整轮控件的锚点');
      expect(anchors['t1'], isNot(_firstMembers(rows).first));
    });

    test('多轮：每轮各自一个锚点，互不干扰', () {
      final rows = <ChatRow>[
        _user('1', 't1'),
        _tool('c1', 't1'),
        _user('2', 't2'),
        _tool('c2', 't2'),
      ];
      expect(computeTurnProcessAnchors(rows),
          <String, String>{'t1': 'u:1', 't2': 'u:2'});
    });

    test('纯回复轮（没有过程成员）也有锚点：照样画「已完成，用时 N」', () {
      final rows = <ChatRow>[_user('1', 't1'), _reply('2', 't1')];
      expect(computeTurnProcessAnchors(rows), <String, String>{'t1': 'u:1'},
          reason: '轮末状态行每轮都有；只有过程组才要求「有过程成员」');
      expect(_firstMembers(rows), isEmpty);
    });
  });

  group('行缓存键：同一行可以是「先非锚点、后锚点」', () {
    test('思考行：先单独成组，后并入更早的组（组键随之改变）', () {
      // 场景：思考行先到（自成一组），随后前面又插入工具行 -> 该工具行成为
      // 首成员，思考行不再是首成员，签名必须随之变化，否则缓存会复用旧组头。
      final onlyReasoning = <ChatRow>[
        _user('1', 't1'),
        ChatRow(id: 'r:2', kind: ChatRowKind.reasoning, reasoning: '想', turnId: 't1'),
      ];
      expect(processGroupSignatureAt(onlyReasoning, 'r:2'), isNotEmpty);
      final withToolBefore = <ChatRow>[
        _user('1', 't1'),
        _tool('c1', 't1'),
        ChatRow(id: 'r:2', kind: ChatRowKind.reasoning, reasoning: '想', turnId: 't1'),
      ];
      expect(processGroupSignatureAt(withToolBefore, 'r:2'), isEmpty,
          reason: '工具行插进来后，思考行不再是组首成员');
      expect(processGroupSignatureAt(withToolBefore, 'tool:c1'), isNotEmpty);
    });
    test('正文行在组出现前后，组键从空变为某组键', () {
      // 模拟 _list 的组键表口径：只给每组首成员登记组键。
      final before = <ChatRow>[_user('1', 't1'), _reply('2', 't1')];
      final after = <ChatRow>[
        _user('1', 't1'),
        _reply('2', 't1'),
        _tool('c1', 't1'),
      ];
      expect(_firstMembers(before), isEmpty);
      expect(_firstMembers(after), <String>['tool:c1'],
          reason: '新到的工具行形成过程组，首成员是它自己');
      // 组键签名只对**组首成员**非空：组出现前后，「回答」行都不是首成员，
      // 因此它的缓存键不变（正确）；真正变化的是工具行 —— 它在出现时就带着组键。
      expect(processGroupSignatureAt(after, 'a:2'), isEmpty);
      expect(processGroupSignatureAt(before, 'a:2'), isEmpty);
      expect(processGroupSignatureAt(after, 'tool:c1'), isNotEmpty);
      expect(processGroupSignatureAt(before, 'tool:c1'), isEmpty,
          reason: '工具行还没出现时不存在这个组');
    });
  });
}