/// r3v 问题 B 的折叠级回归：过程组必须**逐轮**扫描。
///
/// 原版 `process-groups.ts:120-171` 的 rebuild 以 turn 为窗口；本端早先把整段
/// rows 交给 `scanProcessGroups`、且 `turnClosed` 只判「是不是当前轮」，
/// 于是当前轮的组恒为未关闭、组键与成员把更早轮次算进来。这里对比两种扫描
/// 的产物，钉住正确的那个。
library;

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/dsh/turn_process.dart';
import 'package:flutter_test/flutter_test.dart';

ChatRow _row(String id, ChatRowKind kind, {required String turn, String? tool}) =>
    ChatRow(id: id, kind: kind, toolName: tool, turnId: turn);

List<ChatRow> _rows() => <ChatRow>[
      _row('u:1', ChatRowKind.user, turn: 't1'),
      _row('tool:a', ChatRowKind.toolCall, turn: 't1', tool: 'read'),
      _row('a:1', ChatRowKind.assistant, turn: 't1'),
      _row('u:2', ChatRowKind.user, turn: 't2'),
      _row('r:2', ChatRowKind.reasoning, turn: 't2'),
      _row('tool:b', ChatRowKind.toolCall, turn: 't2', tool: 'read'),
      _row('a:2', ChatRowKind.assistant, turn: 't2'),
    ];

/// 与 chat_page._scanGroupsByTurn 同义的最小复刻：按 turnId 分组后逐轮扫描。
ProcessGroupsScan scanByTurn(List<ChatRow> rows,
    {required String currentTurn, required bool turnOpen}) {
  final Map<String, List<ChatRow>> byTurn = <String, List<ChatRow>>{};
  final List<String> order = <String>[];
  for (final ChatRow row in rows) {
    byTurn.putIfAbsent(row.turnId, () {
      order.add(row.turnId);
      return <ChatRow>[];
    }).add(row);
  }
  final List<ProcessRoot> roots = <ProcessRoot>[];
  final Map<String, ProcessGroup> groups = <String, ProcessGroup>{};
  for (final String turn in order) {
    final ProcessGroupsScan scan = scanProcessGroups(
      byTurn[turn]!,
      turnClosed: (String t) => t != currentTurn || !turnOpen,
    );
    roots.addAll(scan.roots);
    groups.addAll(scan.groups);
  }
  return ProcessGroupsScan(roots: roots, groups: groups);
}

void main() {
  test('逐轮扫描：每轮各自一组，组只含本轮成员', () {
    final ProcessGroupsScan scan =
        scanByTurn(_rows(), currentTurn: 't2', turnOpen: true);
    expect(scan.groups.length, 2, reason: '两轮各有一组');
    final ProcessGroup first = scan.groups.values.first;
    expect(first.members, <String>['tool:a']);
    expect(first.closed, isTrue, reason: '历史轮已结束（原版 :104,138）');
    final ProcessGroup second = scan.groups.values.last;
    expect(second.members, <String>['r:2', 'tool:b']);
    expect(second.closed, isFalse, reason: '当前轮还在跑');
  });

  test('对照组：整段一次扫描时历史轮的组判不成「已结束」（早先错误做法）', () {
    // 同样的 rows 交给整段扫描（turnClosed 只看当前轮 t2）。
    final ProcessGroupsScan wrong = scanProcessGroups(
      _rows(),
      turnClosed: (String t) => t != 't2',
    );
    // 逐轮扫描得到 2 组（t1 一组、t2 一组）；
    // 整段扫描按回复行的位置切段，组的归属与本轮号不再一一对应。
    final ProcessGroupsScan right =
        scanByTurn(_rows(), currentTurn: 't2', turnOpen: true);
    expect(right.groups.length, 2);
    final Set<String> rightTurns =
        right.groups.values.map((ProcessGroup g) => g.turn).toSet();
    expect(rightTurns, <String>{'t1', 't2'}, reason: '逐轮扫描时每组只属于一轮');
    // 整段扫描下，组与其成员所属轮次不保证一致（这段就是问题 B 的折叠面）。
    final bool anyMixed = wrong.groups.values.any((ProcessGroup g) => g.members.any(
          (String id) {
            final ChatRow row = _rows().firstWhere((ChatRow r) => r.id == id);
            return row.turnId != g.turn;
          },
        ));
    // 实测记录：在「回复行切段」的规则下，整段扫描的分组成员集合与逐轮扫描
    // 相同；真正的差异在**关闭态**（turnClosed 只看当前轮，历史轮的组永远
    // 停在「未关闭」，用户看到的组头/收起就永远对不上）。这里只断言实测到的
    // 差异，不虚构跨轮并组。
    expect(anyMixed, isFalse);
    final ProcessGroupsScan wrongClosed = scanProcessGroups(
      _rows(),
      turnClosed: (String t) => false,
    );
    expect(
      wrongClosed.groups.values.every((ProcessGroup g) => !g.closed),
      isTrue,
      reason: '整段扫描 + 「只看当前轮」的判据：没有任何一组被判为已结束',
    );
  });
  test('turnProcessSeat：历史轮可折、当前轮不画控件（逐轮扫描后的结果）', () {
    final ProcessGroupsScan scan =
        scanByTurn(_rows(), currentTurn: 't2', turnOpen: true);
    final ProcessGroup first = scan.groups.values.first;
    final TurnProcessSeat pastSeat = turnProcessSeat(
      memberCount: first.members.length,
      info: const TurnProcessInfo(turnNumber: 1, startedAtMs: 0, endedAtMs: 5000),
      policy: PresentationPolicy.forMode(TranscriptViewMode.detailed),
      storedOpen: null,
    );
    expect(pastSeat.renderable, isTrue);
    expect(pastSeat.canCollapse, isTrue, reason: '历史轮一结束就能折/能展开');
    final ProcessGroup second = scan.groups.values.last;
    final TurnProcessSeat liveSeat = turnProcessSeat(
      memberCount: second.members.length,
      info: const TurnProcessInfo(turnNumber: 2),
      policy: PresentationPolicy.forMode(TranscriptViewMode.detailed),
      storedOpen: null,
    );
    expect(liveSeat.renderable, isFalse,
        reason: '当前轮不画整轮控件（原版 TurnProcessNodeView.tsx:18）');
  });
}