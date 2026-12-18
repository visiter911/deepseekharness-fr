/// W1Chat 批次：收起时机 / 收起后显示的回复 / 展示策略 / 组标题。
///
/// 全部测**真实行为**：折叠窗口的成员归属、两种收起时机的差异、
/// 四档展示模式的能力表、组关闭前后的标题切换。
library;

import 'package:dsh_flutter/dsh/chat_folding.dart';
import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/dsh/turn_process.dart';
import 'package:dsh_flutter/ui/step_process_row.dart' show StepActivity;
import 'package:flutter_test/flutter_test.dart';

ChatRow _row(String id, ChatRowKind kind, {required String turn, String text = '', String? toolName}) {
  return ChatRow(
    id: id,
    kind: kind,
    text: text,
    toolName: toolName,
    turnId: turn,
    running: false,
  );
}

void main() {

  group('TurnProcessChoices（stores.ts:36-59）', () {
    test('读者点开记为该轮该答案步的开；换答案步后回落到默认', () {
      final TurnProcessChoices choices = TurnProcessChoices();
      expect(choices.storedOpen(7, 0), isNull);
      choices.set(7, 0, open: true);
      expect(choices.storedOpen(7, 0), isTrue);
      expect(choices.storedOpen(7, 1), isNull, reason: '答案步变了，旧选择不再适用（stores.ts:42）');
      choices.set(7, 1, open: false);
      expect(choices.storedOpen(7, 1), isFalse);
      expect(choices.storedOpen(8, 0), isNull);
      expect(choices.length, 1, reason: '按轮覆盖存储');
    });
  });

  group('scanProcessGroups（process-groups.ts:94-96,120-171）', () {
    final List<ChatRow> rows = <ChatRow>[
      _row('u:1', ChatRowKind.user, turn: 't1', text: '问题'),
      _row('tool:a', ChatRowKind.toolCall, turn: 't1', toolName: 'read'),
      _row('tool:b', ChatRowKind.toolCall, turn: 't1', toolName: 'grep'),
      _row('a:1', ChatRowKind.assistant, turn: 't1', text: '回答'),
      _row('tool:c', ChatRowKind.toolCall, turn: 't1', toolName: 'edit'),
    ];

    test('回复行切组：两组之间的成员、按键可查、组摘要按成员算', () {
      final ProcessGroupsScan scan = scanProcessGroups(rows, turnClosed: (String t) => true);
      final List<ProcessGroupRoot> groups =
          scan.roots.whereType<ProcessGroupRoot>().toList();
      expect(groups.length, 2, reason: '回复行把过程切成两段（:156-165）');
      final ProcessGroup first = scan.groups[groups[0].groupKey]!;
      expect(first.members, <String>['tool:a', 'tool:b']);
      final ProcessGroup second = scan.groups[groups[1].groupKey]!;
      expect(second.members, <String>['tool:c']);
      expect(groups[0].groupKey, '["process","tool:a",null]');
      expect(groups[1].groupKey, '["process","tool:c",null]');
    });

    test('组关闭时清空 running / runningDetail（process-groups.ts:71）', () {
      final ProcessGroupsScan open = scanProcessGroups(rows, turnClosed: (String t) => false);
      final ProcessGroup g = open.groups.values.first;
      expect(g.closed, isFalse);
      expect(g.summary.running, isNull, reason: '本组没有运行中的工具行（running=false）');
      final ProcessGroupsScan closed = scanProcessGroups(rows, turnClosed: (String t) => true);
      expect(closed.groups.values.first.closed, isTrue);
      expect(closed.groups.values.first.summary.runningDetail, '');
    });

    test('只有元数据的轮次不产生空组（README.zh.md:219）', () {
      final ProcessGroupsScan scan = scanProcessGroups(
        <ChatRow>[_row('u:1', ChatRowKind.user, turn: 't1', text: 'hi')],
        turnClosed: (String t) => true,
      );
      expect(scan.groups, isEmpty);
      expect(scan.roots.whereType<ProcessGroupRoot>(), isEmpty);
      expect(scan.roots.whereType<ProcessNodeRoot>().length, 1);
    });
  });
  group('turnFoldWindow（ChatNodeSeat.tsx:72-91）', () {
    final List<ChatRow> rows = <ChatRow>[
      _row('u:1', ChatRowKind.user, turn: 't1', text: '问题'),
      _row('tool:a', ChatRowKind.toolCall, turn: 't1', toolName: 'read'),
      _row('tool:b', ChatRowKind.toolCall, turn: 't1', toolName: 'grep'),
      _row('a:1', ChatRowKind.assistant, turn: 't1', text: '中间回答'),
      _row('a:2', ChatRowKind.assistant, turn: 't1', text: '最终回答'),
    ];

    test('全部回复档：两组 assistant 回复都留在窗口外，只有工具行进窗口', () {
      final TurnFoldWindow w = turnFoldWindow(
        rows,
        foldedReplies: FoldedReplies.all,
        processStartIndex: 1,
      );
      // 原版 replyRow（ChatNodeSeat.tsx:81-88）：keepReplies 时所有有正文的
      // assistant 行都不是 processMember。
      expect(w.processMemberIds, <String>{'tool:a', 'tool:b'});
      expect(w.keptReplyIds, <String>{'a:1', 'a:2'});
      expect(w.hides('a:2'), isFalse, reason: '最终回答不能被藏');
      expect(w.hides('a:1'), isFalse, reason: '全部回复档中间回答也留');
      expect(w.hides('tool:a'), isTrue);
      expect(w.hides('u:1'), isFalse, reason: '输入行不在窗口内');
    });

    test('仅最终回答档：中间回答随过程一起收起，最终回答仍显式在窗口里', () {
      final TurnFoldWindow w = turnFoldWindow(
        rows,
        foldedReplies: FoldedReplies.finalAnswer,
        processStartIndex: 1,
      );
      expect(w.keptReplyIds, isEmpty, reason: '仅最终回答档没有 replyRow');
      expect(w.hides('a:1'), isTrue, reason: '中间回答随过程收起（README.zh.md:151）');
      // 最终回答是 processAnswer（ChatNodeSeat.tsx:92-97），属于窗口成员。
      expect(w.processMemberIds, contains('a:2'));
    });

    test('过程起点之前的行不进窗口（processStartSeq 边界）', () {
      final TurnFoldWindow w = turnFoldWindow(
        rows,
        foldedReplies: FoldedReplies.all,
        processStartIndex: 3,
      );
      expect(w.processMemberIds, isEmpty, reason: '工具行在起点之前；回复行是 replyRow');
      expect(w.keptReplyIds, <String>{'a:1', 'a:2'});
      final TurnFoldWindow later = turnFoldWindow(
        rows,
        foldedReplies: FoldedReplies.all,
        processStartIndex: 0,
      );
      expect(later.processMemberIds, <String>{'tool:a', 'tool:b'});
    });

    test('空行列表与全非过程轮次：窗口为空', () {
      final TurnFoldWindow w = turnFoldWindow(
        <ChatRow>[_row('u:1', ChatRowKind.user, turn: 't1', text: 'hi')],
        foldedReplies: FoldedReplies.all,
        processStartIndex: 0,
      );
      expect(w.processMemberIds, isEmpty);
      expect(w.keptReplyIds, isEmpty);
    });
  });

  group('foldNow（ChatGroupSeat.tsx:141,166）', () {
    test('completion：本轮一结束就收起（含最新一轮）', () {
      expect(foldNow(collapseTiming: CollapseTiming.completion, isLatestTurn: true), isTrue);
      expect(foldNow(collapseTiming: CollapseTiming.completion, isLatestTurn: false), isTrue);
    });

    test('next-input：最新一轮保持展开，历史轮才收起', () {
      expect(foldNow(collapseTiming: CollapseTiming.nextInput, isLatestTurn: true), isFalse);
      expect(foldNow(collapseTiming: CollapseTiming.nextInput, isLatestTurn: false), isTrue);
    });
  });

  group('PresentationPolicy（presentation-policy.ts:25-54）', () {
    test('四档能力表逐档核对', () {
      final PresentationPolicy compact = PresentationPolicy.forMode(TranscriptViewMode.compact);
      expect(compact.foldCompletedTurns, isTrue);
      expect(compact.stepGrouping, 'collapsed');
      expect(compact.liveProcessDetail, isFalse);
      expect(compact.settledReasoningPreview, isFalse);

      final PresentationPolicy standard =
          PresentationPolicy.forMode(TranscriptViewMode.standard);
      expect(standard.stepGrouping, 'collapsed');
      expect(standard.liveProcessDetail, isTrue);
      expect(standard.settledReasoningPreview, isTrue);

      final PresentationPolicy detailed =
          PresentationPolicy.forMode(TranscriptViewMode.detailed);
      expect(detailed.stepGrouping, 'history', reason: '详细档只折历史轮');
      expect(detailed.foldCompletedTurns, isTrue);

      final PresentationPolicy verbose =
          PresentationPolicy.forMode(TranscriptViewMode.verbose);
      expect(verbose.foldCompletedTurns, isFalse, reason: '完全展开从不折叠');
      expect(verbose.stepGrouping, 'none');
      expect(verbose.liveProcessDetail, isFalse);
    });

    test('设置值解析：旧值 normal/expanded 读作 detailed，未知值也 detailed', () {
      expect(TranscriptViewMode.fromSetting('compact'), TranscriptViewMode.compact);
      expect(TranscriptViewMode.fromSetting('standard'), TranscriptViewMode.standard);
      expect(TranscriptViewMode.fromSetting('verbose'), TranscriptViewMode.verbose);
      expect(TranscriptViewMode.fromSetting('normal'), TranscriptViewMode.detailed);
      expect(TranscriptViewMode.fromSetting('expanded'), TranscriptViewMode.detailed);
      expect(TranscriptViewMode.fromSetting(null), TranscriptViewMode.detailed);
      expect(TranscriptViewMode.fromSetting(42), TranscriptViewMode.detailed);
      expect(
        TranscriptViewMode.fromSetting('detailed'),
        TranscriptViewMode.detailed,
        reason: 'chat-settings.ts:56 的默认值',
      );
    });

    test('收起时机与回复档的解析缺省值', () {
      expect(CollapseTiming.fromSetting('next-input'), CollapseTiming.nextInput);
      expect(CollapseTiming.fromSetting(null), CollapseTiming.completion);
      expect(CollapseTiming.fromSetting('completion'), CollapseTiming.completion);
      expect(FoldedReplies.fromSetting('final'), FoldedReplies.finalAnswer);
      expect(FoldedReplies.fromSetting(null), FoldedReplies.all);
    });

    test('copyWith 只改订阅项，不动模式能力', () {
      final PresentationPolicy base = PresentationPolicy.forMode(TranscriptViewMode.standard);
      final PresentationPolicy next = base.copyWith(
        collapseTiming: CollapseTiming.nextInput,
        foldedReplies: FoldedReplies.finalAnswer,
      );
      expect(next.mode, TranscriptViewMode.standard);
      expect(next.stepGrouping, 'collapsed');
      expect(next.foldCompletedTurns, isTrue);
      expect(next.collapseTiming, CollapseTiming.nextInput);
      expect(next.foldedReplies, FoldedReplies.finalAnswer);
    });
  });

  group('组标题（ChatGroupSeat.tsx:110-114 / step-process.ts:11-28）', () {
    // 运行中的摘要：counts 是**已派发的 distinct 调用**（process-activity.ts:147-158，
    // 运行中的 tool/call 也会计数），running 是当前在跑的那一个。
    final ProcessActivitySummary running = ProcessActivitySummary(
      counts: const <ProcessActivityCount>[ProcessActivityCount(StepActivity.read, 1)],
      running: StepActivity.read,
      runningDetail: 'src/main.dart',
    );

    test('未关闭：运行态标题，关闭后换成完成摘要', () {
      expect(
        processGroupTitle(summary: running, closed: false),
        '正在读取文件',
        reason: 'processLiveLabel 的 stepProcess.read 文案（locale.ts:9）',
      );
      expect(
        processGroupTitle(summary: running, closed: true),
        '已读取文件',
        reason: '关闭后走 processTitle（locale.ts:36）',
      );
    });

    test('运行中详情只在要求时追加，且用 turnProcess.separator', () {
      expect(
        processGroupTitle(summary: running, closed: false, includeDetail: true),
        '正在读取文件 · src/main.dart',
      );
      expect(
        processGroupTitle(summary: running, closed: true, includeDetail: true),
        '已读取文件',
        reason: 'ChatGroupSeat.tsx:103 的 detailed && !data.closed',
      );
    });

    test('空摘要：运行中回落「正在分析请求」，关闭后「已完成分析」', () {
      const ProcessActivitySummary empty = ProcessActivitySummary();
      expect(processGroupTitle(summary: empty, closed: false), '正在分析请求');
      expect(processGroupTitle(summary: empty, closed: true), '已完成分析');
    });

    test('前三类组合：两个共用「已」前缀时省掉第二个的前缀', () {
      const ProcessActivitySummary two = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 3),
          ProcessActivityCount(StepActivity.search, 1),
        ],
      );
      expect(processTitle(two), '已读取文件并搜索代码');
      const ProcessActivitySummary mixed = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 3),
          ProcessActivityCount(StepActivity.edit, 1),
        ],
      );
      expect(processTitle(mixed), '已读取文件并修改了文件');
      const ProcessActivitySummary four = ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.read, 4),
          ProcessActivityCount(StepActivity.search, 3),
          ProcessActivityCount(StepActivity.commands, 2),
          ProcessActivityCount(StepActivity.tools, 1),
        ],
      );
      expect(processTitle(four), '已读取文件，已搜索代码，执行了命令等');
    });
  });

  group('turnProcessSeat（ChatNodeSeat.tsx:63-66 + TurnProcessNodeView.tsx:14-19）', () {
    test('未结束的轮：整行不绘制', () {
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 3,
        info: const TurnProcessInfo(turnNumber: 1),
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      expect(seat.renderable, isFalse, reason: 'TurnProcessNodeView.tsx:18');
      expect(seat.canCollapse, isFalse);
    });

    test('已结束 + 有过程行：可折；读者未选时默认收起', () {
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 3,
        info: const TurnProcessInfo(turnNumber: 1, startedAtMs: 0, endedAtMs: 5000),
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      expect(seat.renderable, isTrue);
      expect(seat.foldable, isTrue);
      expect(seat.hasContent, isTrue);
      expect(seat.open, isFalse);
      expect(seat.canCollapse, isTrue);
      expect(seat.effectiveOpen, isFalse);
    });

    test('读者点开：storedOpen=true 立刻生效', () {
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 3,
        info: const TurnProcessInfo(turnNumber: 1, startedAtMs: 0, endedAtMs: 5000),
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: true,
      );
      expect(seat.effectiveOpen, isTrue);
    });

    test('被中止 / 出错的轮：不能折（turnProcessAlwaysOpen）', () {
      // 1.9.32：引擎点停止后发的是 turn/end {"kind":"cancelled"}，也要算「被中止」。
      for (final String reason
          in <String>['aborted', 'interrupted', 'cancelled', 'error']) {
        final TurnProcessSeat seat = turnProcessSeat(
          memberCount: 2,
          info: TurnProcessInfo(
            turnNumber: 1,
            startedAtMs: 0,
            endedAtMs: 900,
            endReasonKind: reason,
          ),
          policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
          storedOpen: null,
        );
        expect(seat.canCollapse, isFalse, reason: reason);
        expect(seat.open, isTrue, reason: 'alwaysOpen 分支（$reason）');
      }
    });

    test('没有过程行的轮：整行不画（foldable=false）', () {
      final TurnProcessSeat seat = turnProcessSeat(
        memberCount: 0,
        info: const TurnProcessInfo(turnNumber: 1, startedAtMs: 0, endedAtMs: 1000),
        policy: PresentationPolicy.forMode(TranscriptViewMode.standard),
        storedOpen: null,
      );
      expect(seat.renderable, isTrue);
      expect(seat.foldable, isFalse);
      expect(seat.canCollapse, isFalse);
      expect(seat.effectiveOpen, isTrue, reason: 'TurnProcessNodeView.tsx:14 的 !foldable');
    });
  });

  group('轮末摘要文案（1.9.32 cancelled 也认「已停止」）', () {
    test('cancelled / aborted / interrupted 都显示「已停止」', () {
      for (final String reason in <String>['cancelled', 'aborted', 'interrupted']) {
        final TurnProcessInfo info = TurnProcessInfo(
          turnNumber: 1,
          startedAtMs: 0,
          endedAtMs: 67000,
          endReasonKind: reason,
        );
        expect(info.stopped, isTrue, reason: reason);
        expect(turnProcessLabel(info), kTurnProcessStopped, reason: reason);
      }
    });

    test('正常完成仍显示「已完成，用时 …」；error 仍显示失败', () {
      final TurnProcessInfo done = TurnProcessInfo(
        turnNumber: 1,
        startedAtMs: 0,
        endedAtMs: 67000,
      );
      expect(done.stopped, isFalse);
      expect(turnProcessLabel(done), startsWith(kTurnProcessTook));

      final TurnProcessInfo failed = TurnProcessInfo(
        turnNumber: 1,
        startedAtMs: 0,
        endedAtMs: 5000,
        endReasonKind: 'error',
      );
      expect(failed.stopped, isFalse);
      expect(turnProcessLabel(failed), kTurnProcessFailed);
    });
  });
}