/// turnOutline 投影的客户端折叠（原版 `session-turn-outline/src/projection.ts`）
/// 与轨道合并（`ui-chat/src/client/chat/turn-rail-items.ts:63-89`）的证据。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/turn_outline.dart';
import 'package:dsh_flutter/ui/turn_navigator.dart';
import 'package:flutter_test/flutter_test.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) =>
    SessionEvent(
      type: type,
      seq: seq,
      time: 1000 + seq,
      data: data,
      raw: data,
      surfaceOp: const {'user/message', 'assistant/message'}.contains(type)
          ? 'append'
          : null,
    );

Map<String, dynamic> _text(String text) => <String, dynamic>{
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': text},
      ],
    };

Map<String, dynamic> _assistant(String text) => <String, dynamic>{
      'message': <String, dynamic>{
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': text},
        ],
      },
    };

void main() {
  group('turnOutline 折叠（projection.ts apply）', () {
    test('turn/start 建条目，user/message 补 prompt，turn/end 提交 response', () {
      final TurnOutlineFolder f = TurnOutlineFolder();
      f.apply(_ev('turn/start', 10, <String, dynamic>{'turn': 1}));
      expect(f.turns.single.turn, 1);
      expect(f.turns.single.seq, 10, reason: '锚点是 turn/start 的 seq');
      expect(f.turns.single.prompt, '');
      f.apply(_ev('user/message', 11,
          <String, dynamic>{..._text('看看这个'), 'source': <String, dynamic>{'kind': 'user'}}));
      expect(f.turns.single.prompt, '看看这个');
      f.apply(_ev('assistant/message', 12, _assistant('这是一个很长的回复')));
      expect(f.turns.single.response, '', reason: 'draft 在 turn/end 前不提交');
      expect(f.draft, '这是一个很长的回复');
      f.apply(_ev('turn/end', 13, <String, dynamic>{'turn': 1}));
      expect(f.turns.single.response, '这是一个很长的回复');
      expect(f.draft, '');
    });

    test('轮号不前进的 turn/start 被忽略（保持严格升序）', () {
      final TurnOutlineFolder f = TurnOutlineFolder();
      f.apply(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
      expect(f.apply(_ev('turn/start', 2, <String, dynamic>{'turn': 1})), isFalse);
      f.apply(_ev('turn/start', 3, <String, dynamic>{'turn': 2}));
      expect(f.turns.map((TurnOutlineEntry e) => e.turn), <int>[1, 2]);
    });

    test('同轮后来的 user/message（steering）不覆盖首条 prompt', () {
      final TurnOutlineFolder f = TurnOutlineFolder();
      f.apply(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
      f.apply(_ev('user/message', 2,
          <String, dynamic>{..._text('第一条'), 'source': <String, dynamic>{'kind': 'user'}}));
      f.apply(_ev('user/message', 3,
          <String, dynamic>{..._text('补充'), 'source': <String, dynamic>{'kind': 'user'}}));
      expect(f.turns.single.prompt, '第一条');
    });

    test('运行时上下文注入（source.kind 非 user）不进 prompt', () {
      final TurnOutlineFolder f = TurnOutlineFolder();
      f.apply(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
      f.apply(_ev('user/message', 2,
          <String, dynamic>{..._text('<system-reminder>…'), 'source': <String, dynamic>{'kind': 'runtime-context'}}));
      expect(f.turns.single.prompt, '');
    });

    test('预览预算：prompt 50 / response 120，超长带省略号', () {
      final String long = '字' * 200;
      expect(turnOutlinePreview(<String>[long], kTurnOutlinePromptLimit).length,
          kTurnOutlinePromptLimit);
      expect(turnOutlinePreview(<String>[long], kTurnOutlineResponseLimit).length,
          kTurnOutlineResponseLimit);
      expect(turnOutlinePreview(<String>[long], 50).endsWith('…'), isTrue);
      expect(turnOutlinePreview(<String>['a  b', 'c'], 50), 'a b c');
    });

    test('wire 值整体替换；坏条目丢弃、预览坏降级为空', () {
      final TurnOutlineFolder f = TurnOutlineFolder();
      final bool changed = f.replaceFromWire(<Object?>[
        <String, dynamic>{'turn': 2, 'seq': 9, 'prompt': 'b', 'response': 'B'},
        <String, dynamic>{'turn': 1, 'seq': 4, 'prompt': 7, 'response': 'A'},
        <String, dynamic>{'seq': 5},
      ]);
      expect(changed, isTrue);
      expect(f.turns.map((TurnOutlineEntry e) => e.turn), <int>[1, 2], reason: '按轮升序');
      expect(f.turns.first.prompt, '', reason: '非法预览降级为空，轮仍可导航');
      expect(f.turns.first.seq, 4);
    });

    test('mergeTurnRailItems：两侧合并，已载入的保留锚点并优先用自己预览', () {
      final List<TurnRailItem> merged = mergeTurnRailItems(
        <TurnRailItem>[
          const TurnRailItem(turn: 2, prompt: '窗口提示', response: ''),
        ],
        <TurnOutlineEntry>[
          const TurnOutlineEntry(turn: 1, seq: 5, prompt: '甲', response: '答复一'),
          const TurnOutlineEntry(turn: 2, seq: 8, prompt: '投影提示', response: '答复二'),
        ],
      );
      expect(merged.length, 2);
      expect(merged.first.turn, 1);
      expect(merged.first.loaded, isFalse, reason: '未载入的轮靠 seq 分页');
      expect(merged.first.prompt, '甲');
      expect(merged.last.loaded, isTrue);
      expect(merged.last.prompt, '窗口提示', reason: '窗口预览优先');
      expect(merged.last.response, '答复二', reason: '窗口空时取投影预览');
    });
  });

  group('客户端接线', () {
    test('事件流喂进折叠器：client.turnOutline / turnRailItems 跟着更新', () async {
      final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
      client.foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
      client.foldEventForTest(_ev('user/message', 2,
          <String, dynamic>{..._text('第一问'), 'source': <String, dynamic>{'kind': 'user'}}));
      client.foldEventForTest(_ev('turn/end', 3, <String, dynamic>{'turn': 1}));
      client.foldEventForTest(_ev('turn/start', 4, <String, dynamic>{'turn': 2}));
      expect(client.turnOutline.length, 2);
      expect(client.turnOutline.first.prompt, '第一问');
      expect(client.turnRailItems.length, 2);
      // 折叠事件不建聊天行（`foldEventForTest` 只走折叠器），所以这里只有
      // 投影侧条目（未载入锚点）—— 正是原版 `anchor.kind = 'unloaded'` 那种形态。
      expect(client.turnRailItems.first.prompt, '第一问');
    });

    test('Host 推来投影值时整体替换（applyTurnOutlineProjection）', () {
      final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
      client.applyTurnOutlineProjection(<Object?>[
        <String, dynamic>{'turn': 1, 'seq': 3, 'prompt': '甲', 'response': '答'},
      ]);
      expect(client.turnOutline.single.turn, 1);
      expect(client.turnOutline.single.response, '答');
    });
  });
}