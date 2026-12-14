/// 工作流运行展示（workflow-run）的真实行为测试。
///
/// 原版依据：
///   * packages/client/ui-workflow-run/src/client/WorkflowRunPanel.tsx（渲染 + 折叠状态机）
///   * packages/client/ui-workflow-run/src/client/WorkflowRunPanel.module.css（尺寸/配色）
///   * packages/client/ui-workflow-run/src/client/workflow-definition.ts（事件折叠与投影）
///   * packages/client/ui-workflow-run/src/client/locales.ts（中文文案）
///   * packages/client/ui-primitives/src/DisclosureRow.tsx / StateDot.tsx（共享行与状态点）
///
/// 覆盖：阶段 key 身份 / 投影（分组、判活、结算）/ 状态串组合 /
///       折叠状态机四个分支 / 事件折叠 / 组件渲染与点击。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/workflow_run_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 组件宿主：320 宽的聊天列 + 出厂字号（原版手机端可比口径）。
Widget _host(Widget child, {double width = 320}) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: ChatMetricsScope(
          metrics: ChatMetrics.forWidth(width),
          child: Center(child: SizedBox(width: width, child: child)),
        ),
      ),
    );

/// 造一个成员。
WorkflowRunMemberData _member(
  int seq,
  WorkflowRunStatus status, {
  String label = '成员',
  String childId = 'child',
}) =>
    WorkflowRunMemberData(
      seq: seq,
      label: label,
      childId: childId,
      status: status,
    );

/// 造一个阶段。
WorkflowRunPhaseData _phase(
  String? phase,
  List<WorkflowRunMemberData> members,
) =>
    WorkflowRunPhaseData(
      key: workflowPhaseKey(phase),
      phase: phase,
      members: members,
    );

/// 造一份节点数据。
WorkflowRunChatData _run(
  WorkflowRunStatus status,
  List<WorkflowRunPhaseData> phases, {
  String name = '审计',
}) =>
    WorkflowRunChatData(name: name, status: status, phases: phases);

void main() {
  // ------------------------------------------------------------ 阶段 key 身份
  group('workflowPhaseKey（workflow-definition.ts:59-61）', () {
    test('缺失（null）与空串是两种身份，key 不同', () {
      expect(workflowPhaseKey(null), 'missing');
      expect(workflowPhaseKey(''), 'value:0:');
      expect(workflowPhaseKey(null) == workflowPhaseKey(''), isFalse);
    });

    test('带长度前缀，所以「a」与「x:a」不会撞 key', () {
      expect(workflowPhaseKey('a'), 'value:1:a');
      expect(workflowPhaseKey('x:a'), 'value:3:x:a');
      expect(workflowPhaseKey('a') == workflowPhaseKey('x:a'), isFalse);
    });
  });

  // ---------------------------------------------------------------- 投影
  group('projectWorkflow（workflow-definition.ts:95-132）', () {
    test('没有 stopReason 且 Turn 未被弃置 → 运行中，成员也运行中', () {
      final WorkflowState state = const WorkflowState(
        name: '审计',
        members: <WorkflowMemberState>[
          WorkflowMemberState(seq: 1, label: 'A', childId: 'c1'),
        ],
      );
      final WorkflowRunChatData data = projectWorkflow(
        state,
        locationKind: WorkflowLocationKind.step,
      );
      expect(data.status, WorkflowRunStatus.running);
      expect(data.phases.single.members.single.status,
          WorkflowRunStatus.running);
    });

    test('Turn 因 interrupted/forked 关闭且没有 run-end → 全部判中断', () {
      final WorkflowState state = const WorkflowState(
        name: '审计',
        members: <WorkflowMemberState>[
          WorkflowMemberState(seq: 1, label: 'A', childId: 'c1'),
          WorkflowMemberState(
            seq: 2,
            label: 'B',
            childId: 'c2',
            outcome: WorkflowAgentOutcome.completed,
          ),
        ],
      );
      final WorkflowRunChatData data = projectWorkflow(
        state,
        locationKind: WorkflowLocationKind.step,
        turnEndReasonKind: 'interrupted',
      );
      expect(data.status, WorkflowRunStatus.interrupted);
      // 已结算的成员保持自己的结论，不跟着被改成 interrupted。
      expect(data.phases.single.members[0].status,
          WorkflowRunStatus.interrupted);
      expect(data.phases.single.members[1].status, WorkflowRunStatus.completed);
    });

    test('Turn 因普通结束关闭不算弃置（前台运行本来就先写 run-end）', () {
      final WorkflowState state = const WorkflowState(
        name: '审计',
        members: <WorkflowMemberState>[
          WorkflowMemberState(seq: 1, label: 'A', childId: 'c1'),
        ],
      );
      final WorkflowRunChatData data = projectWorkflow(
        state,
        locationKind: WorkflowLocationKind.turn,
        turnEndReasonKind: 'completed',
      );
      expect(data.status, WorkflowRunStatus.running);
    });

    test('session 层落位不参与弃置判定', () {
      expect(
        workflowTurnAbandoned(WorkflowLocationKind.session, 'interrupted'),
        isFalse,
      );
      expect(
        workflowTurnAbandoned(WorkflowLocationKind.unresolved, 'forked'),
        isFalse,
      );
    });

    test('按阶段分组，插入顺序 = 首次出现顺序；null 在前、空串随后', () {
      final WorkflowState state = const WorkflowState(
        name: '审计',
        members: <WorkflowMemberState>[
          WorkflowMemberState(seq: 1, label: '无阶段', childId: 'c1'),
          WorkflowMemberState(seq: 2, label: '空串', childId: 'c2', phase: ''),
          WorkflowMemberState(seq: 3, label: 'P1-a', childId: 'c3', phase: 'P1'),
          WorkflowMemberState(seq: 4, label: 'P1-b', childId: 'c4', phase: 'P1'),
        ],
      );
      final WorkflowRunChatData data = projectWorkflow(
        state,
        locationKind: WorkflowLocationKind.step,
      );
      expect(data.phases.length, 3);
      expect(data.phases[0].phase, isNull);
      expect(data.phases[1].phase, '');
      expect(data.phases[2].phase, 'P1');
      expect(data.phases[2].members.length, 2);
      // seq 原样保留（成员行的 key 用 seq）。
      expect(data.phases[2].members.map((WorkflowRunMemberData m) => m.seq),
          <int>[3, 4]);
    });

    test('stopReason 三档映射：completed / cancelled / error→failed', () {
      for (final (WorkflowStopReason reason, WorkflowRunStatus expected) in
          <(WorkflowStopReason, WorkflowRunStatus)>[
        (WorkflowStopReason.completed, WorkflowRunStatus.completed),
        (WorkflowStopReason.cancelled, WorkflowRunStatus.cancelled),
        (WorkflowStopReason.error, WorkflowRunStatus.failed),
      ]) {
        final WorkflowState state =
            WorkflowState(name: 'r', stopReason: reason);
        expect(
          projectWorkflow(state, locationKind: WorkflowLocationKind.step).status,
          expected,
        );
      }
    });

    test('没有成员 → phases 为空列表（面板画「没有启动成员」）', () {
      final WorkflowRunChatData data = projectWorkflow(
        const WorkflowState(name: 'r'),
        locationKind: WorkflowLocationKind.step,
      );
      expect(data.phases, isEmpty);
    });
  });

  // ------------------------------------------------------------ 文案组合
  group('文案组合（WorkflowRunPanel.tsx:51-181）', () {
    const WorkflowRunStrings t = WorkflowRunStrings();

    test('readablePhase：null → 未分阶段；空串 → 空阶段名；有值原样', () {
      expect(workflowReadablePhase(null, t), '未分阶段');
      expect(workflowReadablePhase('', t), '空阶段名');
      expect(workflowReadablePhase('准备', t), '准备');
    });

    test('readableMember：空标签 → 空成员名', () {
      expect(workflowReadableMember('', t), '空成员名');
      expect(workflowReadableMember('审计 A 股', t), '审计 A 股');
    });

    test('五个状态的中文文案逐字对照 locales.ts:21-25', () {
      expect(workflowStatusLabel(WorkflowRunStatus.running, t), '运行中');
      expect(workflowStatusLabel(WorkflowRunStatus.completed, t), '已完成');
      expect(workflowStatusLabel(WorkflowRunStatus.failed, t), '失败');
      expect(workflowStatusLabel(WorkflowRunStatus.cancelled, t), '已取消');
      expect(workflowStatusLabel(WorkflowRunStatus.interrupted, t), '已中断');
    });

    test('成员数：1 与 N 两条键（中文同形但键不同）', () {
      expect(t.memberCount(1), '1 个成员');
      expect(t.memberCount(3), '3 个成员');
    });

    test('阶段状态串：全是 completed → 只有「已完成 N」', () {
      final List<WorkflowRunMemberData> members = <WorkflowRunMemberData>[
        _member(1, WorkflowRunStatus.completed),
        _member(2, WorkflowRunStatus.completed),
      ];
      expect(workflowPhaseStatusSummary(members, t), '已完成 2');
    });

    test('阶段状态串：多重活跃档按 running/failed/cancelled/interrupted 顺序用 · 连接',
        () {
      final List<WorkflowRunMemberData> members = <WorkflowRunMemberData>[
        _member(1, WorkflowRunStatus.interrupted),
        _member(2, WorkflowRunStatus.cancelled),
        _member(3, WorkflowRunStatus.failed),
        _member(4, WorkflowRunStatus.running),
        _member(5, WorkflowRunStatus.running),
      ];
      expect(
        workflowPhaseStatusSummary(members, t),
        '运行中 2 \u00b7 失败 1 \u00b7 已取消 1 \u00b7 已中断 1',
      );
    });

    test('阶段状态串特例：有 interrupted 且有 completed → 已完成提到最前', () {
      final List<WorkflowRunMemberData> members = <WorkflowRunMemberData>[
        _member(1, WorkflowRunStatus.interrupted),
        _member(2, WorkflowRunStatus.completed),
        _member(3, WorkflowRunStatus.completed),
      ];
      expect(
        workflowPhaseStatusSummary(members, t),
        '已完成 2 \u00b7 已中断 1',
      );
    });

    test('阶段状态串：只有 interrupted + completed 时不会漏掉 completed', () {
      // 这一条是原版 TSX:177-179 那个特例存在的原因：active 里没有 completed，
      // 不特判的话 completed 会被整段吞掉。
      final List<WorkflowRunMemberData> members = <WorkflowRunMemberData>[
        _member(1, WorkflowRunStatus.interrupted),
        _member(2, WorkflowRunStatus.completed),
      ];
      final String summary = workflowPhaseStatusSummary(members, t);
      expect(summary.contains('已完成 1'), isTrue);
      expect(summary.contains('已中断 1'), isTrue);
    });

    test('空成员列表的阶段状态串 = 「已完成 0」（原版 completed 计数缺省为 0）',
        () {
      expect(workflowPhaseStatusSummary(const <WorkflowRunMemberData>[], t),
          '已完成 0');
    });
  });

  // ------------------------------------------------------------ 折叠状态机
  group('折叠状态机（WorkflowRunPanel.tsx:99-151）', () {
    const WorkflowDisclosureFacts clean = WorkflowDisclosureFacts(
      mode: WorkflowDisclosureMode.clean,
      activityCount: 2,
    );
    const WorkflowDisclosureFacts running = WorkflowDisclosureFacts(
      mode: WorkflowDisclosureMode.running,
      activityCount: 2,
    );
    const WorkflowDisclosureFacts abnormal = WorkflowDisclosureFacts(
      mode: WorkflowDisclosureMode.abnormal,
      activityCount: 3,
    );

    test('initial：clean 从收起开始，running/abnormal 从展开开始（TSX:120）', () {
      expect(initialDisclosureState(clean).open, isFalse);
      expect(initialDisclosureState(running).open, isTrue);
      expect(initialDisclosureState(abnormal).open, isTrue);
      expect(initialDisclosureState(clean).pendingCleanCollapse, isFalse);
    });

    test('事实没变且没挂起 → 原样返回同一个对象（不无谓刷新）', () {
      final WorkflowDisclosureState current = initialDisclosureState(running);
      expect(
        identical(
          advanceDisclosureState(current, running, focusWithin: false),
          current,
        ),
        isTrue,
      );
    });

    test('挂起中且焦点已离开 → 落地收起（分支 1）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.clean,
        activityCount: 2,
        open: true,
        pendingCleanCollapse: true,
      );
      final WorkflowDisclosureState next =
          advanceDisclosureState(current, clean, focusWithin: false);
      expect(next.open, isFalse);
      expect(next.pendingCleanCollapse, isFalse);
    });

    test('挂起中但焦点还在里面 → 继续保持打开（分支 1 的守卫）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.clean,
        activityCount: 2,
        open: true,
        pendingCleanCollapse: true,
      );
      expect(advanceDisclosureState(current, clean, focusWithin: true), current);
    });

    test('转 clean 且焦点在里面 → 保持打开但挂起收起（分支 2 的 deferCollapse）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.running,
        activityCount: 2,
        open: true,
        pendingCleanCollapse: false,
      );
      final WorkflowDisclosureState next =
          advanceDisclosureState(current, clean, focusWithin: true);
      // 原版 deferCollapse = current.open && focusWithin：焦点还在里面时
      // 内容保持打开，只把「该收起」记成 pending，等 blur 再落地。
      expect(next.open, isTrue);
      expect(next.pendingCleanCollapse, isTrue);
      expect(next.mode, WorkflowDisclosureMode.clean);
      // 焦点离开后再走一遍：挂起态落地收起。
      expect(
        advanceDisclosureState(next, clean, focusWithin: false).open,
        isFalse,
      );
    });

    test('转 clean 且焦点在外 → 直接收起、不挂起（分支 2）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.running,
        activityCount: 2,
        open: true,
        pendingCleanCollapse: false,
      );
      final WorkflowDisclosureState next =
          advanceDisclosureState(current, clean, focusWithin: false);
      expect(next.open, isFalse);
      expect(next.pendingCleanCollapse, isFalse);
    });

    test('从 clean 起步 → 强制展开（分支 3）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.clean,
        activityCount: 2,
        open: false,
        pendingCleanCollapse: false,
      );
      expect(
        advanceDisclosureState(current, running, focusWithin: false).open,
        isTrue,
      );
    });

    test('刚转成 abnormal → 强制展开（分支 3 后半）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.running,
        activityCount: 2,
        open: false,
        pendingCleanCollapse: false,
      );
      expect(
        advanceDisclosureState(current, abnormal, focusWithin: false).open,
        isTrue,
      );
    });

    test('running 内部计数变化 → 保持用户的展开态（分支 4）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.running,
        activityCount: 2,
        open: false,
        pendingCleanCollapse: false,
      );
      const WorkflowDisclosureFacts more = WorkflowDisclosureFacts(
        mode: WorkflowDisclosureMode.running,
        activityCount: 5,
      );
      final WorkflowDisclosureState next =
          advanceDisclosureState(current, more, focusWithin: false);
      expect(next.open, isFalse, reason: '用户收起后不该被成员数变化顶开');
      expect(next.activityCount, 5);
      expect(next.pendingCleanCollapse, isFalse);
    });

    test('abnormal → abnormal 计数变化也保持展开态（分支 4）', () {
      const WorkflowDisclosureState current = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.abnormal,
        activityCount: 3,
        open: false,
        pendingCleanCollapse: false,
      );
      const WorkflowDisclosureFacts more = WorkflowDisclosureFacts(
        mode: WorkflowDisclosureMode.abnormal,
        activityCount: 4,
      );
      expect(
        advanceDisclosureState(current, more, focusWithin: false).open,
        isFalse,
      );
    });

    test('collapsePending：只有挂起态会被落地收起', () {
      const WorkflowDisclosureState pending = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.clean,
        activityCount: 1,
        open: true,
        pendingCleanCollapse: true,
      );
      final WorkflowDisclosureState collapsed =
          collapsePendingDisclosure(pending);
      expect(collapsed.open, isFalse);
      expect(collapsed.pendingCleanCollapse, isFalse);

      const WorkflowDisclosureState plain = WorkflowDisclosureState(
        mode: WorkflowDisclosureMode.running,
        activityCount: 1,
        open: true,
        pendingCleanCollapse: false,
      );
      expect(identical(collapsePendingDisclosure(plain), plain), isTrue);
    });
  });

  // ------------------------------------------------ 层事实与整套刷新
  group('层事实（TSX:99-117）与整套刷新（TSX:373-400）', () {
    test('阶段事实：任一异常 → abnormal 优先于 running', () {
      final WorkflowRunPhaseData phase = _phase('P1', <WorkflowRunMemberData>[
        _member(1, WorkflowRunStatus.running),
        _member(2, WorkflowRunStatus.failed),
      ]);
      final WorkflowDisclosureFacts facts = workflowPhaseDisclosureFacts(phase);
      expect(facts.mode, WorkflowDisclosureMode.abnormal);
      expect(facts.activityCount, 2);
    });

    test('阶段事实：只有 completed → clean', () {
      final WorkflowRunPhaseData phase = _phase('P1', <WorkflowRunMemberData>[
        _member(1, WorkflowRunStatus.completed),
      ]);
      expect(
        workflowPhaseDisclosureFacts(phase).mode,
        WorkflowDisclosureMode.clean,
      );
    });

    test('运行事实：任一阶段异常 → abnormal，即使运行状态是 running', () {
      final WorkflowDisclosureFacts facts = workflowRunDisclosureFacts(
        WorkflowRunStatus.running,
        <WorkflowDisclosureFacts>[
          const WorkflowDisclosureFacts(
            mode: WorkflowDisclosureMode.abnormal,
            activityCount: 1,
          ),
        ],
      );
      expect(facts.mode, WorkflowDisclosureMode.abnormal);
    });

    test('运行事实：activityCount = 全部阶段成员数之和', () {
      final WorkflowDisclosureFacts facts = workflowRunDisclosureFacts(
        WorkflowRunStatus.running,
        <WorkflowDisclosureFacts>[
          const WorkflowDisclosureFacts(
            mode: WorkflowDisclosureMode.running,
            activityCount: 2,
          ),
          const WorkflowDisclosureFacts(
            mode: WorkflowDisclosureMode.clean,
            activityCount: 3,
          ),
        ],
      );
      expect(facts.activityCount, 5);
    });

    test('首帧整套折叠：运行中 → 运行层与阶段层都展开', () {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running),
          ]),
        ],
      );
      final WorkflowDisclosureSet set = initialWorkflowDisclosures(data);
      expect(set.run.open, isTrue);
      expect(set.phases.values.single.open, isTrue);
    });

    test('全部完成 → 整块收起；成员数仍被记进 activityCount', () {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.completed,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.completed),
            _member(2, WorkflowRunStatus.completed),
          ]),
        ],
      );
      final WorkflowDisclosureSet set = initialWorkflowDisclosures(data);
      expect(set.run.open, isFalse);
      expect(set.run.activityCount, 2);
    });

    test('刷新：同一份数据不产生新状态（sameAs 为真）', () {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running),
          ]),
        ],
      );
      final WorkflowDisclosureSet first = initialWorkflowDisclosures(data);
      final WorkflowDisclosureSet next = advanceWorkflowDisclosures(
        first,
        data,
        runFocusWithin: false,
        phaseFocusWithin: (String key) => false,
      );
      expect(next.sameAs(first), isTrue);
    });

    test('刷新：某阶段从 clean 重新开始一轮 → 运行层被顶开（TSX:395-397）', () {
      final WorkflowRunChatData printed = _run(
        WorkflowRunStatus.completed,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.completed),
          ]),
        ],
      );
      final WorkflowDisclosureSet start = initialWorkflowDisclosures(printed);
      expect(start.run.open, isFalse);

      final WorkflowRunChatData restarted = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.completed),
            _member(2, WorkflowRunStatus.running),
          ]),
        ],
      );
      final WorkflowDisclosureSet next = advanceWorkflowDisclosures(
        start,
        restarted,
        runFocusWithin: false,
        phaseFocusWithin: (String key) => false,
      );
      expect(next.run.open, isTrue, reason: '新成员不能落在收起的容器里');
    });

    test('刷新：阶段被移除时它的折叠态也消失', () {
      final WorkflowRunChatData two = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running),
          ]),
          _phase('P2', <WorkflowRunMemberData>[
            _member(2, WorkflowRunStatus.running),
          ]),
        ],
      );
      final WorkflowDisclosureSet start = initialWorkflowDisclosures(two);
      expect(start.phases.length, 2);

      final WorkflowRunChatData one = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running),
          ]),
        ],
      );
      final WorkflowDisclosureSet next = advanceWorkflowDisclosures(
        start,
        one,
        runFocusWithin: false,
        phaseFocusWithin: (String key) => false,
      );
      expect(next.phases.length, 1);
      expect(next.phases.containsKey(workflowPhaseKey('P2')), isFalse);
    });
  });

  // ------------------------------------------------------------ 事件折叠
  group('WorkflowRunFold（workflow-definition.ts:154-198）', () {
    test('不相干事件返回 null（match 返回 null，节点不动）', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      expect(
        fold.apply(
          'tool/result',
          <String, dynamic>{'runId': 'r1'},
          locationKind: WorkflowLocationKind.step,
        ),
        isNull,
      );
      expect(fold.runIds, isEmpty);
    });

    test('没有 run-start 就直接 agent-start → 忽略（buildViewNode 的 null 分支）', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      final WorkflowRunChatData? data = fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{
          'runId': 'r1',
          'seq': 1,
          'label': 'A',
          'childId': 'c1',
        },
        locationKind: WorkflowLocationKind.step,
      );
      expect(data, isNull);
      expect(fold.runIds, isEmpty);
    });

    test('run-start 建状态：name 取自事件的 name，成员列表为空', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      final WorkflowRunChatData data = fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r1', 'name': '审计'},
        locationKind: WorkflowLocationKind.step,
      )!;
      expect(data.name, '审计');
      expect(data.status, WorkflowRunStatus.running);
      expect(data.phases, isEmpty);
      expect(fold.runIds, <String>['r1']);
    });

    test('agent-start 累加成员；agent-end 按 seq 结算，未配到的成员不动', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r1', 'name': '审计'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{
          'runId': 'r1',
          'seq': 1,
          'label': 'A',
          'childId': 'c1',
          'phase': 'P1',
        },
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{
          'runId': 'r1',
          'seq': 2,
          'label': 'B',
          'childId': 'c2',
          'phase': 'P1',
        },
        locationKind: WorkflowLocationKind.step,
      );
      final WorkflowRunChatData afterTwo = fold.apply(
        'tool-workflow/agent-end',
        <String, dynamic>{
          'runId': 'r1',
          'seq': 1,
          'outcome': 'completed',
        },
        locationKind: WorkflowLocationKind.step,
      )!;
      expect(afterTwo.phases.single.members.length, 2);
      expect(afterTwo.phases.single.members[0].status,
          WorkflowRunStatus.completed);
      expect(afterTwo.phases.single.members[1].status, WorkflowRunStatus.running);

      // 不存在的 seq：两个成员都还在跑，没有任何成员被误结算。
      final WorkflowRunChatData afterMiss = fold.apply(
        'tool-workflow/agent-end',
        <String, dynamic>{
          'runId': 'r1',
          'seq': 99,
          'outcome': 'failed',
        },
        locationKind: WorkflowLocationKind.step,
      )!;
      expect(
        afterMiss.phases.single.members
            .where((WorkflowRunMemberData m) => m.status == WorkflowRunStatus.failed)
            .length,
        0,
      );
    });

    test('phase 字段缺失 → 归到 null 阶段；空串 → 归到空串阶段（两种身份）', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r1', 'name': '审计'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{'runId': 'r1', 'seq': 1, 'label': 'A', 'childId': 'c1'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{
          'runId': 'r1',
          'seq': 2,
          'label': 'B',
          'childId': 'c2',
          'phase': '',
        },
        locationKind: WorkflowLocationKind.step,
      );
      final WorkflowRunChatData data = fold.apply(
        'tool-workflow/run-end',
        <String, dynamic>{'runId': 'r1', 'stopReason': 'completed'},
        locationKind: WorkflowLocationKind.step,
      )!;
      expect(data.phases.length, 2);
      expect(workflowReadablePhase(data.phases[0].phase, const WorkflowRunStrings()), '未分阶段');
      expect(workflowReadablePhase(data.phases[1].phase, const WorkflowRunStrings()), '空阶段名');
    });

    test('run-end 记 stopReason：completed → 已完成，且成员保持不动', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r1', 'name': '审计'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{'runId': 'r1', 'seq': 1, 'label': 'A', 'childId': 'c1'},
        locationKind: WorkflowLocationKind.step,
      );
      final WorkflowRunChatData data = fold.apply(
        'tool-workflow/run-end',
        <String, dynamic>{'runId': 'r1', 'stopReason': 'completed'},
        locationKind: WorkflowLocationKind.step,
      )!;
      expect(data.status, WorkflowRunStatus.completed);
      expect(data.phases.single.members.length, 1);
    });

    test('没有 run-end、Turn 被弃置 → 运行与未结算成员判中断', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r1', 'name': '审计'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{'runId': 'r1', 'seq': 1, 'label': 'A', 'childId': 'c1'},
        locationKind: WorkflowLocationKind.step,
      );
      // 同一份状态换成「Turn 被 fork 弃置」的落位再投影一次：没有 run-end，
      // 所以要判中断。
      expect(fold.stateOf('r1')!.stopReason, isNull);
      final WorkflowRunChatData abandoned = projectWorkflow(
        fold.stateOf('r1')!,
        locationKind: WorkflowLocationKind.step,
        turnEndReasonKind: 'forked',
      );
      expect(abandoned.status, WorkflowRunStatus.interrupted);
      expect(abandoned.phases.single.members.single.status,
          WorkflowRunStatus.interrupted);

      // 有 run-end 时以 stopReason 为准，弃置判定不覆盖。
      final WorkflowRunChatData again = fold.apply(
        'tool-workflow/run-end',
        <String, dynamic>{'runId': 'r1', 'stopReason': 'error'},
        locationKind: WorkflowLocationKind.step,
        turnEndReasonKind: 'interrupted',
      )!;
      expect(again.status, WorkflowRunStatus.failed);
    });

    test('两个 run 互不干扰（按 runId 分桶）', () {
      final WorkflowRunFold fold = WorkflowRunFold();
      fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r1', 'name': '甲'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/run-start',
        <String, dynamic>{'runId': 'r2', 'name': '乙'},
        locationKind: WorkflowLocationKind.step,
      );
      fold.apply(
        'tool-workflow/agent-start',
        <String, dynamic>{'runId': 'r1', 'seq': 1, 'label': 'A', 'childId': 'c1'},
        locationKind: WorkflowLocationKind.step,
      );
      expect(fold.stateOf('r1')!.members.length, 1);
      expect(fold.stateOf('r2')!.members, isEmpty);
      expect(fold.stateOf('r1')!.name, '甲');
      expect(fold.stateOf('r2')!.name, '乙');
    });
  });

  // ------------------------------------------------------------ 组件渲染
  group('WorkflowRunView 渲染（WorkflowRunPanel.tsx:350-489）', () {
    testWidgets('data 为 null → 整块不画（原版 buildViewNode 返回 null）',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(const WorkflowRunView(data: null)),
      );
      await tester.pump();
      expect(find.byType(WorkflowRunView), findsOneWidget);
      expect(find.text('审计'), findsNothing);
    });

    testWidgets('运行中 → 自动展开，画出阶段与成员（含状态文案）',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running, label: '审计 A 股'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(WorkflowRunView(data: data)));
      await tester.pump();

      expect(find.text('审计'), findsOneWidget);
      // 运行行与阶段行各一件（同一条键值，中文同形）。
      expect(find.text('1 个成员'), findsNWidgets(2));
      // 阶段行标题 + 阶段状态串。
      expect(find.text('P1'), findsOneWidget);
      expect(find.text('运行中 1'), findsOneWidget);
      // 成员行标签 + 成员状态。
      expect(find.text('审计 A 股'), findsOneWidget);
      expect(find.text('运行中'), findsWidgets);
    });

    testWidgets('全部完成 → 默认收起，阶段与成员都不在树里',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.completed,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.completed, label: '审计 A 股'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(WorkflowRunView(data: data)));
      await tester.pump();

      expect(find.text('审计'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('P1'), findsNothing, reason: '干净状态下应当收起');
      expect(find.text('审计 A 股'), findsNothing);
    });

    testWidgets('点运行行标题可以展开，再点折回（原版 expandOnRowClick）',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.completed,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.completed, label: '审计 A 股'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(WorkflowRunView(data: data)));
      await tester.pump();
      expect(find.text('P1'), findsNothing);

      await tester.tap(find.text('审计'));
      await tester.pump();
      expect(find.text('P1'), findsOneWidget);
      // 阶段默认收起（clean），所以成员还没出现。
      expect(find.text('审计 A 股'), findsNothing);

      await tester.tap(find.text('审计'));
      await tester.pump();
      expect(find.text('P1'), findsNothing);
    });

    testWidgets('点阶段行标题展开成员行（成员行不可点时不画按钮）',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running, label: '审计 A 股'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(WorkflowRunView(data: data)));
      await tester.pump();
      // 运行中：阶段也展开，成员已经在。
      expect(find.text('审计 A 股'), findsOneWidget);

      await tester.tap(find.text('P1'));
      await tester.pump();
      expect(find.text('审计 A 股'), findsNothing, reason: '阶段折叠后成员消失');

      await tester.tap(find.text('P1'));
      await tester.pump();
      expect(find.text('审计 A 股'), findsOneWidget);
    });

    testWidgets('没有阶段的运行 → 画「没有启动成员」',
        (WidgetTester tester) async {
      final WorkflowRunChatData data =
          _run(WorkflowRunStatus.running, const <WorkflowRunPhaseData>[]);
      await tester.pumpWidget(_host(WorkflowRunView(data: data)));
      await tester.pump();
      expect(find.text('没有启动成员'), findsOneWidget);
    });

    testWidgets('空成员名与空阶段名都换成文案而不是空白',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running, label: ''),
          ]),
          _phase(null, <WorkflowRunMemberData>[
            _member(2, WorkflowRunStatus.running, label: '正常'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(WorkflowRunView(data: data)));
      await tester.pump();
      expect(find.text('空阶段名'), findsOneWidget);
      expect(find.text('未分阶段'), findsOneWidget);
      expect(find.text('空成员名'), findsOneWidget);
    });

    testWidgets('可跳转成员：点它触发 onOpenMember，且带子智能体 mode',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running, label: '审计 A 股', childId: 'c1'),
          ]),
        ],
      );
      WorkflowRunMemberData? opened;
      String? openedMode;
      await tester.pumpWidget(_host(
        WorkflowRunView(
          data: data,
          parentSessionId: 'parent',
          childSessions: <String, WorkflowChildSession>{
            'c1': const WorkflowChildSession(
              parentId: 'parent',
              mode: 'continuable',
              running: true,
            ),
          },
          onOpenMember: (WorkflowRunMemberData member, String mode) {
            opened = member;
            openedMode = mode;
          },
        ),
      ));
      await tester.pump();

      await tester.tap(find.text('审计 A 股'));
      await tester.pump();
      expect(opened, isNotNull);
      expect(opened!.childId, 'c1');
      expect(openedMode, 'continuable');
    });

    testWidgets('不可跳转的三种情况都不触发回调（不在跑 / 非直系 / 无身份表）',
        (WidgetTester tester) async {
      var calls = 0;
      void onOpen(WorkflowRunMemberData member, String mode) {
        calls += 1;
      }

      // 情况 1：子会话不在跑。
      final WorkflowRunChatData runningData = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running, childId: 'c1'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(
        WorkflowRunView(
          data: runningData,
          parentSessionId: 'parent',
          childSessions: <String, WorkflowChildSession>{
            'c1': const WorkflowChildSession(
              parentId: 'parent',
              mode: 'continuable',
              running: false,
            ),
          },
          onOpenMember: onOpen,
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('成员'));
      await tester.pump();
      expect(calls, 0);

      // 情况 2：不是直系子会话（parentId 不匹配）。
      await tester.pumpWidget(_host(
        WorkflowRunView(
          data: runningData,
          parentSessionId: 'parent',
          childSessions: <String, WorkflowChildSession>{
            'c1': const WorkflowChildSession(
              parentId: 'someone-else',
              mode: 'continuable',
              running: true,
            ),
          },
          onOpenMember: onOpen,
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('成员'));
      await tester.pump();
      expect(calls, 0);

      // 情况 3：成员已结算（原版只对 running 成员做可跳转判定）。
      // 运行层仍是 running 所以整块展开；但该阶段只有已完成成员 → clean，
      // 阶段从收起开始，需要先点开才看得到成员行。
      final WorkflowRunChatData doneData = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.completed, childId: 'c1'),
          ]),
        ],
      );
      await tester.pumpWidget(_host(
        WorkflowRunView(
          data: doneData,
          parentSessionId: 'parent',
          childSessions: <String, WorkflowChildSession>{
            'c1': const WorkflowChildSession(
              parentId: 'parent',
              mode: 'continuable',
              running: true,
            ),
          },
          onOpenMember: onOpen,
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('P1'));
      await tester.pump();
      await tester.tap(find.text('成员'));
      await tester.pump();
      expect(calls, 0);
    });

    testWidgets('宿主数据更新：running → completed 时自动收起',
        (WidgetTester tester) async {
      Widget build(WorkflowRunStatus status) => _host(
            WorkflowRunView(
              data: _run(
                status,
                <WorkflowRunPhaseData>[
                  _phase('P1', <WorkflowRunMemberData>[
                    _member(1, WorkflowRunStatus.running, label: '审计 A 股'),
                  ]),
                ],
              ),
            ),
          );

      await tester.pumpWidget(build(WorkflowRunStatus.running));
      await tester.pump();
      expect(find.text('审计 A 股'), findsOneWidget);

      // 成员结算成 completed 后整块变 clean → 收起。
      await tester.pumpWidget(_host(
        WorkflowRunView(
          data: _run(
            WorkflowRunStatus.completed,
            <WorkflowRunPhaseData>[
              _phase('P1', <WorkflowRunMemberData>[
                _member(1, WorkflowRunStatus.completed, label: '审计 A 股'),
              ]),
            ],
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('审计 A 股'), findsNothing);
      expect(find.text('已完成'), findsOneWidget);
    });

    testWidgets('成员行按字号轴伸缩：正文 20px 时行高仍是 24 + delta',
        (WidgetTester tester) async {
      final WorkflowRunChatData data = _run(
        WorkflowRunStatus.running,
        <WorkflowRunPhaseData>[
          _phase('P1', <WorkflowRunMemberData>[
            _member(1, WorkflowRunStatus.running, label: '审计 A 股'),
          ]),
        ],
      );
      // 正文 20px → delta 6；行高应为 30（原版 calc(24px + delta)）。
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDshTheme(Brightness.light),
          home: Scaffold(
            body: ChatMetricsScope(
              metrics: ChatMetrics.forWidth(
                320,
                fonts: const FontScale(textSize: 20),
              ),
              child: Center(
                child: SizedBox(
                  width: 320,
                  child: WorkflowRunView(data: data),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final Finder label = find.text('审计 A 股');
      expect(label, findsOneWidget);
      final double labelHeight = tester.getSize(label).height;
      // 成员标签的行高是 24+delta = 30。
      expect(labelHeight, greaterThanOrEqualTo(29));
    });
  });
}
