/// 1.9.44 回归：
///   ① 「已完成，用时 N」必须锚在该轮**第一行之前**（纯正文轮次也要有）；
///   ③ 流式跟随改为**匀速**上滑（单帧位移 ≤ kSmoothFollowPxPerSec × dt）。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('① 整轮控件锚点（computeTurnProcessAnchors）', () {
    test('纯正文轮次：锚点取该轮第一行（user 行），不再因为无过程成员而缺席', () {
      final ChatRow user = ChatRow(id: 'u:1', kind: ChatRowKind.user, text: '问题', turnId: 't1');
      final ChatRow answer =
          ChatRow(id: 'a:2', kind: ChatRowKind.assistant, text: '回答', turnId: 't1');
      final Map<String, String> anchors =
          computeTurnProcessAnchors(<ChatRow>[user, answer]);
      expect(anchors['t1'], 'u:1', reason: '锚在该轮第一条行');
    });

    test('末段过程行在正文之后：锚点仍是该轮第首行，不会落到正文后面', () {
      final ChatRow user = ChatRow(id: 'u:1', kind: ChatRowKind.user, text: '问题', turnId: 't1');
      final ChatRow answer =
          ChatRow(id: 'a:2', kind: ChatRowKind.assistant, text: '一段正文', turnId: 't1');
      final ChatRow tool = ChatRow(
        id: 'tool:c1',
        kind: ChatRowKind.toolCall,
        toolName: 'pwsh',
        turnId: 't1',
        timeMs: 1,
      );
      final Map<String, String> anchors =
          computeTurnProcessAnchors(<ChatRow>[user, answer, tool]);
      expect(anchors['t1'], 'u:1', reason: '原版锚在该轮首个证据之前，与正文位置无关');
      expect(anchors['t1'], isNot('tool:c1'));
    });

    test('多轮：每轮各自锚在自己的第一行', () {
      final List<ChatRow> rows = <ChatRow>[
        ChatRow(id: 'u:1', kind: ChatRowKind.user, turnId: 't1'),
        ChatRow(id: 'r:2', kind: ChatRowKind.reasoning, turnId: 't1'),
        ChatRow(id: 'u:3', kind: ChatRowKind.user, turnId: 't2'),
        ChatRow(id: 'tool:4', kind: ChatRowKind.toolCall, toolName: 'read', turnId: 't2'),
      ];
      final Map<String, String> anchors = computeTurnProcessAnchors(rows);
      expect(anchors['t1'], 'u:1');
      expect(anchors['t2'], 'u:3');
    });
  });
}