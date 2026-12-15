/// 压缩卡片的行为证据：三种形态 + 字段缺失时不画。
///
/// 原版依据（`packages/client/ui-chat/src/client/chat/`）：
///  * `CompactionItem.tsx:39-47` —— 可展开性只看 `summary !== null`；
///    摘要行优先用计数模板，否则结算文案，否则 expand/unavailable 两句；
///  * `CompactionItem.tsx:37` —— 默认折叠，点击切换；
///  * `CompactionCommandCard.tsx:13-26` —— 有 checkpoint 走标记、
///    已结算无 checkpoint 走通用卡、未结算走通用卡 + runningSummary；
///  * `GenericCommandCard.tsx:32-40` —— 摘要三支（running / text / done|failed），
///    只有含换行的文案才可展开；
///  * `conversation-nodes/compaction.ts:51-56` 与 `command.ts:204-206` ——
///    buildViewNode 无 checkpoint 时返回 null，即整块不画。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/compaction_card.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(body: SizedBox(width: 360, child: child)),
    );

SessionEvent _event(String type, int seq, Map<String, dynamic> data,
        {Object? surfaceOp}) =>
    SessionEvent(
      type: type,
      seq: seq,
      time: 1700000000000 + seq,
      data: data,
      surfaceOp: surfaceOp,
      raw: <String, dynamic>{},
    );

/// 一条结构化压缩：start + summary + checkpoint(replace user/message) + end。
List<SessionEvent> _compaction({
  required int seq,
  required int items,
  required int tokens,
  String summary = '## Primary Request\n- 造一个压缩卡',
  String? sourceCommandId,
}) {
  final Map<String, dynamic> source = <String, dynamic>{
    'kind': 'compact-checkpoint',
    'compactionId': 'c1',
    'sourceCommandId': ?sourceCommandId,
  };
  return <SessionEvent>[
    _event('compaction/start', seq, <String, dynamic>{
      'compactionId': 'c1',
      'sourceCommandId': ?sourceCommandId,
      'turn': null,
    }),
    _event('compaction/summary', seq + 1, <String, dynamic>{
      'compactionId': 'c1',
      'sourceCommandId': ?sourceCommandId,
      'summary': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': summary}
      ],
      'shadowedRange': <String, dynamic>{'start': 2, 'end': 9},
      'shadowedSeqs': List<int>.generate(items, (int i) => i + 2),
      'shadowedTokenCount': tokens,
      'provider': 'deepseek',
      'model': 'deepseek-chat',
    }),
    _event(
      'user/message',
      seq + 2,
      <String, dynamic>{
        'id': 'msg-checkpoint',
        'role': 'user',
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': '<compacted-summary/>'}
        ],
        'source': source,
      },
      surfaceOp: <String, dynamic>{'op': 'replace', 'startSeq': 2, 'endSeq': 9},
    ),
    _event('compaction/end', seq + 3, <String, dynamic>{
      'compactionId': 'c1',
      'sourceCommandId': ?sourceCommandId,
      'turn': null,
    }),
  ];
}

void main() {
  group('自动压缩卡', () {
    test('折叠逻辑：从事件折出标记，计数走 completed 模板，缺 checkpoint 不产卡片', () {
      final List<SessionEvent> events = _compaction(seq: 10, items: 8, tokens: 1234);
      final List<CompactionCardData> cards = foldCompactionCards(events);
      expect(cards, hasLength(1), reason: '一条 checkpoint 一张卡');
      final CompactionCardData card = cards.single;
      expect(card.command, isNull, reason: '自动压缩没有 sourceCommandId');
      final CompactionSummary summary = card.compaction!;
      expect(summary.seq, 12, reason: '锚点是 checkpoint 的 seq');
      expect(summary.shadowedItemCount, 8);
      expect(summary.shadowedTokenCount, 1234);
      expect(summary.summaryEventSeq, 11);
      expect(summary.expandable, isTrue);
      expect(
        summary.summaryLabel(),
        '已压缩 8 条历史记录（约 1234 tokens）',
        reason: 'message.compaction.completed 逐字',
      );
    });

    // rc2 改判（A3）：没有 checkpoint 的压缩组**不再**「不产卡片」，
    // 而是按 compaction/start|end 与轮次是否关闭画一条进度行
    // （原版 compaction.ts:59-80 的 compaction-progress）。
    test('没有 checkpoint 但有 compaction/end：产一条 ended 进度行', () {
      final List<SessionEvent> events = <SessionEvent>[
        _event('compaction/start', 1, <String, dynamic>{'compactionId': 'c9', 'turn': null}),
        _event('compaction/end', 2, <String, dynamic>{'compactionId': 'c9', 'turn': null}),
      ];
      final List<CompactionCardData> cards = foldCompactionCards(events);
      expect(cards.length, 1);
      final CompactionProgress progress = cards.single.progress!;
      expect(progress.status, CompactionProgressStatus.ended);
      expect(progress.error, isNull);
      expect(progress.anchorSeq, 1, reason: '锚点是 compaction/start 的 seq（compaction.ts:80）');
    });

    test('没有 checkpoint 也没有 end：窗口里没有 turn/end → running', () {
      final List<SessionEvent> events = <SessionEvent>[
        _event('compaction/start', 1, <String, dynamic>{'compactionId': 'c9', 'turn': null}),
      ];
      expect(foldCompactionCards(events).single.progress!.status,
          CompactionProgressStatus.running);
    });

    test('没有 checkpoint、没有 end、但窗口里已出现 turn/end → interrupted', () {
      final List<SessionEvent> events = <SessionEvent>[
        _event('compaction/start', 1, <String, dynamic>{'compactionId': 'c9', 'turn': null}),
        _event('turn/end', 2, <String, dynamic>{'turn': 1}),
      ];
      expect(foldCompactionCards(events).single.progress!.status,
          CompactionProgressStatus.interrupted);
    });

    test('compaction/end 带 error → ended(error)', () {
      final List<SessionEvent> events = <SessionEvent>[
        _event('compaction/start', 1, <String, dynamic>{'compactionId': 'c9', 'turn': null}),
        _event('compaction/end', 2, <String, dynamic>{
          'compactionId': 'c9',
          'turn': null,
          'error': '摘要生成失败',
        }),
      ];
      expect(foldCompactionCards(events).single.progress!.error, '摘要生成失败');
    });

    test('compactionId 非字符串或空串时不产卡片（compaction.ts:43-44）', () {
      expect(
        foldCompactionCards(<SessionEvent>[
          _event('compaction/start', 1, <String, dynamic>{'compactionId': 7, 'turn': null}),
        ]),
        isEmpty,
      );
      expect(
        foldCompactionCards(<SessionEvent>[
          _event('compaction/start', 1, <String, dynamic>{'compactionId': '', 'turn': null}),
        ]),
        isEmpty,
      );
    });

    test('追加来源的 user/message 不是 checkpoint', () {
      final List<SessionEvent> events = <SessionEvent>[
        _compaction(seq: 1, items: 2, tokens: 10).first,
        _event(
          'user/message',
          2,
          <String, dynamic>{
            'id': 'm',
            'role': 'user',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': 'hi'}
            ],
            'source': <String, dynamic>{'kind': 'compact-checkpoint', 'compactionId': 'c1'},
          },
          surfaceOp: 'append',
        ),
      ];
      // 追加来源的 user/message 不是 checkpoint；但该组的 compaction/start 仍在，
      // 所以 rc2 下它落成一条「进行中」进度行（A3），没有 checkpoint 的标记卡。
      final List<CompactionCardData> cards = foldCompactionCards(events);
      expect(cards.length, 1);
      expect(cards.single.progress, isNotNull);
      expect(cards.single.compaction, isNull);
    });

    testWidgets('渲染：24px 行、标题「上下文已压缩」+ 圆点 + 计数摘要；默认折叠', (WidgetTester tester) async {
      final List<CompactionCardData> cards =
          foldCompactionCards(_compaction(seq: 1, items: 8, tokens: 1234));
      await tester.pumpWidget(_host(CompactionCardView(data: cards.single)));
      await tester.pump();
      expect(find.text('上下文已压缩'), findsOneWidget);
      expect(find.text('已压缩 8 条历史记录（约 1234 tokens）'), findsOneWidget);
      expect(find.byType(MarkdownBody), findsNothing, reason: '默认折叠（CompactionItem.tsx:37）');
      final SizedBox box = tester.widget<SizedBox>(
        find.ancestor(of: find.text('上下文已压缩'), matching: find.byType(SizedBox)).first,
      );
      expect(box.height, 24, reason: 'calc(24px + delta)，delta=0 时是 24');
    });

    testWidgets('有摘要时点击整行展开 Markdown 正文', (WidgetTester tester) async {
      final List<CompactionCardData> cards =
          foldCompactionCards(_compaction(seq: 1, items: 8, tokens: 1234));
      await tester.pumpWidget(_host(CompactionCardView(data: cards.single)));
      await tester.pump();
      await tester.tap(find.text('上下文已压缩'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(find.textContaining('Primary Request'), findsOneWidget);
    });

    testWidgets('摘要为 null 时不可展开：点击不产生正文，摘要文案退到 unavailable', (WidgetTester tester) async {
      // 只有 checkpoint、没有 compaction/summary：窗口把摘要甩在外面。
      final List<SessionEvent> events = <SessionEvent>[
        _event(
          'user/message',
          5,
          <String, dynamic>{
            'id': 'm',
            'role': 'user',
            'content': const <Map<String, dynamic>>[],
            'source': <String, dynamic>{'kind': 'compact-checkpoint', 'compactionId': 'c2'},
          },
          surfaceOp: <String, dynamic>{'op': 'replace', 'startSeq': 1, 'endSeq': 4},
        ),
      ];
      final List<CompactionCardData> cards = foldCompactionCards(events);
      expect(cards, hasLength(1), reason: '有 checkpoint 就有标记（只是不可展开）');
      final CompactionSummary summary = cards.single.compaction!;
      expect(summary.summary, isNull);
      expect(summary.expandable, isFalse);
      expect(summary.shadowedItemCount, isNull);
      expect(summary.shadowedTokenCount, isNull);
      expect(summary.summaryLabel(), '压缩摘要不可用');

      await tester.pumpWidget(_host(CompactionCardView(data: cards.single)));
      await tester.pump();
      expect(find.text('压缩摘要不可用'), findsOneWidget);
      await tester.tap(find.text('上下文已压缩'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownBody), findsNothing, reason: 'disabled 的按钮点了也不展开');
    });
  });

  group('手动 /compact 成功卡', () {
    test('有 checkpoint 时折成带标题与结算文案的标记', () {
      final List<SessionEvent> events = _compaction(
        seq: 1,
        items: 3,
        tokens: 456,
        sourceCommandId: 'command-compact',
      );
      final List<CompactionCardData> cards = foldCompactionCards(events);
      expect(cards, hasLength(1));
      final CompactionCardData card = cards.single;
      expect(card.command!.name, 'compact', reason: 'fallbackCommand 的 name（command.ts:146）');
      expect(card.command!.commandId, 'command-compact');
      expect(card.compaction!.summaryLabel(), '已压缩 3 条历史记录（约 456 tokens）');
    });

    testWidgets('渲染：标题「compact」+ 计数摘要', (WidgetTester tester) async {
      final List<CompactionCardData> cards = foldCompactionCards(_compaction(
        seq: 1,
        items: 3,
        tokens: 456,
        sourceCommandId: 'command-compact',
      ));
      await tester.pumpWidget(_host(CompactionCardView(data: cards.single)));
      await tester.pump();
      expect(find.text('compact'), findsOneWidget, reason: 'message.compaction.commandTitle');
      expect(find.text('已压缩 3 条历史记录（约 456 tokens）'), findsOneWidget);
    });

    test('command/run + command/done 走原版路径，结算文案进 outcome', () {
      final List<SessionEvent> events = <SessionEvent>[
        _event('command/run', 1, <String, dynamic>{
          'commandId': 'cmd-1',
          'name': 'compact',
          'args': '',
        }),
        _event('command/done', 2, <String, dynamic>{
          'commandId': 'cmd-1',
          'kind': 'success',
          'text': 'Compacted 3 history items (~456 tokens).',
          'sourceEventSeq': 7,
        }),
      ];
      final List<CompactionCardData> cards = foldCompactionCards(events);
      expect(cards, hasLength(1), reason: '/compact 无 checkpoint 仍出节点（command.ts:204-215）');
      final CompactionCommand command = cards.single.command!;
      expect(command.name, 'compact');
      expect(command.outcome!.kind, 'success');
      expect(command.outcome!.text, 'Compacted 3 history items (~456 tokens).');
      expect(command.outcome!.sourceEventSeq, 7);
    });

    test('非 compact 的命令不产压缩卡片', () {
      final List<SessionEvent> events = <SessionEvent>[
        _event('command/run', 1, <String, dynamic>{
          'commandId': 'cmd-2',
          'name': 'goal',
          'args': 'x',
        }),
      ];
      expect(foldCompactionCards(events), isEmpty);
    });
  });

  group('手动 /compact 失败卡', () {
    testWidgets('无 checkpoint + error 结算：走通用命令卡，摘要「指令失败」', (WidgetTester tester) async {
      final List<CompactionCardData> cards = foldCompactionCards(
        const <SessionEvent>[],
        commandOutcomes: <String, CompactionCommandOutcome>{
          'command-compact': CompactionCommandOutcome(
            kind: 'error',
            text: 'Compaction is unavailable because this process has an active compaction, '
                'or the agent is not idle.',
          ),
        },
      );
      // 没有 command/run，也就没有命令节点 —— 原版同样不产节点。
      expect(cards, isEmpty, reason: '没有 command 事件时 buildViewNode 返回 null');

      // 手动造一条已结算的命令节点，验证 CompactionCommandCard 的第 ② 支。
      final Widget card = CompactionCommandCard(
        command: const CompactionCommand(
          seq: 1,
          time: 0,
          commandId: 'command-compact',
          name: 'compact',
        ).withOutcome(const CompactionCommandOutcome(
          kind: 'error',
          text: 'Compaction is unavailable because this process has an active compaction, '
              'or the agent is not idle.',
        )),
      );
      await tester.pumpWidget(_host(card));
      await tester.pump();
      expect(find.text('compact'), findsOneWidget);
      expect(
        find.text(
          'Compaction is unavailable because this process has an active compaction, '
          'or the agent is not idle.',
        ),
        findsOneWidget,
        reason: '结算文案优先于 command.failed（GenericCommandCard.tsx:32-34）',
      );
    });

    testWidgets('error 且无文本时摘要用「指令失败」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(CompactionCommandCard(
        command: const CompactionCommand(
          seq: 1,
          time: 0,
          commandId: 'command-compact',
          name: 'compact',
        ).withOutcome(const CompactionCommandOutcome(kind: 'error')),
      )));
      await tester.pump();
      expect(find.text('指令失败'), findsOneWidget);
    });

    testWidgets('success 且无文本时摘要用「已完成」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(CompactionCommandCard(
        command: const CompactionCommand(
          seq: 1,
          time: 0,
          commandId: 'command-compact',
          name: 'compact',
        ).withOutcome(const CompactionCommandOutcome(kind: 'success')),
      )));
      await tester.pump();
      expect(find.text('已完成'), findsOneWidget);
    });

    testWidgets('未结算（outcome 为 null）摘要用「正在压缩…」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(CompactionCommandCard(
        command: const CompactionCommand(
          seq: 1,
          time: 0,
          commandId: 'command-compact',
          name: 'compact',
        ),
      )));
      await tester.pump();
      expect(find.text('正在压缩…'), findsOneWidget);
    });

    testWidgets('多行结算文案才可展开，展开体是等宽 pre', (WidgetTester tester) async {
      const String multiline = '第一行\n第二行\n第三行';
      await tester.pumpWidget(_host(CompactionCommandCard(
        command: const CompactionCommand(
          seq: 1,
          time: 0,
          commandId: 'command-compact',
          name: 'compact',
        ).withOutcome(const CompactionCommandOutcome(kind: 'error', text: multiline)),
      )));
      await tester.pump();
      expect(find.byType(SelectableText), findsNothing, reason: '折叠态只有一行摘要');
      await tester.tap(find.text('compact'));
      await tester.pumpAndSettle();
      expect(find.byType(SelectableText), findsOneWidget);
      final SelectableText pre = tester.widget<SelectableText>(find.byType(SelectableText));
      expect(pre.data, multiline);
      expect(pre.style?.fontFamily, 'monospace', reason: 'GenericCommandCard.module.css:47 的 font');
    });
  });

  group('字段缺失时不画', () {
    testWidgets('data 为 null 时整块不渲染', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const CompactionCardView(data: null)));
      await tester.pump();
      expect(find.byType(CompactionItem), findsNothing);
      expect(find.byType(GenericCommandCard), findsNothing);
      expect(find.byType(MarkdownBody), findsNothing);
    });

    test('空事件列表折不出任何卡片', () {
      expect(foldCompactionCards(const <SessionEvent>[]), isEmpty);
    });
  });
}
