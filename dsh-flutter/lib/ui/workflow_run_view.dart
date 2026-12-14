/// 工作流运行展示（workflow-run）渲染层，逐条照抄桌面版
/// @deepseek-ai/dsh-client-ui-workflow-run（5 文件 847 行）的 TSX 与 module.css。
///
/// 原版这个包只做一件事：把会话里四条 durable 事件
/// （tool-workflow/run-start / agent-start / agent-end / run-end）
/// 折成一个 keyed Chat 节点，再用「运行 → 阶段 → 成员」三层可折叠行画出来：
///   * 运行行 32px 高、胶囊底色，标题 + 成员数 + 状态尾（WorkflowRunPanel.module.css:6-70）；
///   * 阶段行同样 32px 高、无底色（:72-134）；
///   * 成员行「状态点 + 任务标签 + 右对齐状态」（:165-258）。
/// 状态驱动折叠：运行中/异常自动展开，全部完成后自动收起（WorkflowRunPanel.tsx:99-151）。
/// 本文件严格照这个形状实现，没有自创任何列/按钮/进度条。
///
/// 数据源：原版 useProjection('workflow-run') 的 keyed node data
/// （workflow-definition.ts:30-42 的 WorkflowRunChatData）。本机内核没有工作流工具
/// （dsh-core-cpp/src 下 grep -i workflow 一条都没有），所以这里做成完全由外部
/// 传入节点数据的纯展示组件：没有数据就整块不画（原版 buildViewNode 在
/// context.start 缺失时返回 null，也是整块不画）。
///
/// 折叠状态机（advanceDisclosureState 等）是原版 TSX 的函数级移植：
/// 纯函数、可单测，不依赖任何 widget。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'agent_team_view.dart' show TeamStateDot, TeamStateDotState;
import 'chat_metrics.dart';

// =============================================================================
// 文案（逐字取自原版 locale，中文键源在
// dsh-client-ui-workflow-run/src/client/locales.ts:7-26）
// =============================================================================

/// 工作流运行节点的文案表（中文）。
///
/// 原版把文案放进 locale namespace workflowRun（locales.ts:4 的 NS），组件只经
/// t(key, vars) 取；这里照同样的做法收成一张表，默认值就是 locales.ts:7-26 的
/// zh 字典原文，一个字都没改。（locale/zh.json 只有 meta.title / meta.description
/// 两条插件说明，不参与渲染。）
@immutable
class WorkflowRunStrings {
  const WorkflowRunStrings();

  /// run.title（locales.ts:8）。
  String get runTitleTemplate => '{name}';

  /// run.members.one（locales.ts:9）。中文单复数同形，但原版键是两条。
  String get runMembersOneTemplate => '{count} 个成员';

  /// run.members.other（locales.ts:10）。
  String get runMembersOtherTemplate => '{count} 个成员';

  /// run.empty（locales.ts:11）。
  String get runEmpty => '没有启动成员';

  /// phase.unassigned（locales.ts:12）：阶段字段缺失（null）。
  String get phaseUnassigned => '未分阶段';

  /// phase.empty（locales.ts:13）：空字符串阶段名（与 null 是两种身份）。
  String get phaseEmpty => '空阶段名';

  /// statusCount.running（locales.ts:14）。
  String get statusCountRunningTemplate => '运行中 {count}';

  /// statusCount.completed（locales.ts:15）。
  String get statusCountCompletedTemplate => '已完成 {count}';

  /// statusCount.failed（locales.ts:16）。
  String get statusCountFailedTemplate => '失败 {count}';

  /// statusCount.cancelled（locales.ts:17）。
  String get statusCountCancelledTemplate => '已取消 {count}';

  /// statusCount.interrupted（locales.ts:18）。
  String get statusCountInterruptedTemplate => '已中断 {count}';

  /// member.empty（locales.ts:19）：空成员名。
  String get memberEmpty => '空成员名';

  /// member.open（locales.ts:20）：可跳转成员的无障碍名。
  String get memberOpenTemplate => '打开 {name}';

  /// status.running（locales.ts:21）。
  String get statusRunning => '运行中';

  /// status.completed（locales.ts:22）。
  String get statusCompleted => '已完成';

  /// status.failed（locales.ts:23）。
  String get statusFailed => '失败';

  /// status.cancelled（locales.ts:24）。
  String get statusCancelled => '已取消';

  /// status.interrupted（locales.ts:25）。
  String get statusInterrupted => '已中断';

  /// 把 {name} 占位符换成值（原版的插值口径：单遍替换）。
  static String format(String template, String name, Object value) =>
      template.replaceAll('{$name}', value.toString());

  /// t('run.title', { name })。
  String runTitle(String name) => format(runTitleTemplate, 'name', name);

  /// t(count === 1 ? 'run.members.one' : 'run.members.other', { count })
  /// （WorkflowRunPanel.tsx:68-70）。
  String memberCount(int count) => format(
        count == 1 ? runMembersOneTemplate : runMembersOtherTemplate,
        'count',
        count,
      );

  /// t('statusCount.' + status, { count })（WorkflowRunPanel.tsx:60-66）。
  String statusCount(String template, int count) =>
      format(template, 'count', count);

  /// t('member.open', { name })（WorkflowRunPanel.tsx:273）。
  String memberOpen(String name) => format(memberOpenTemplate, 'name', name);
}

// =============================================================================
// 数据模型（照 dsh-workflow/src/types.ts 与 dsh-tool-workflow/src/types.ts
// 的工作流事件形状）
// =============================================================================

/// 运行/阶段/成员三处共用的状态（workflow-definition.ts:12 的 WorkflowRunStatus）。
enum WorkflowRunStatus { running, completed, failed, cancelled, interrupted }

/// 一个 agent() 调用的结算方式（dsh-workflow/src/types.ts:110 的
/// WorkflowAgentOutcome）。
enum WorkflowAgentOutcome {
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const WorkflowAgentOutcome(this.wire);

  /// 线值（原版字符串枚举）。
  final String wire;

  /// 从线值解析；未知值返回 null（原版由类型层保证，这里只做解析）。
  static WorkflowAgentOutcome? fromWire(Object? value) {
    for (final WorkflowAgentOutcome outcome in WorkflowAgentOutcome.values) {
      if (outcome.wire == value) return outcome;
    }
    return null;
  }
}

/// 一次运行为什么结束（types.ts:63 的 WorkflowStopReason，闭集）。
enum WorkflowStopReason {
  completed('completed'),
  cancelled('cancelled'),
  error('error');

  const WorkflowStopReason(this.wire);

  /// 线值。
  final String wire;

  /// 从线值解析；未知值返回 null。
  static WorkflowStopReason? fromWire(Object? value) {
    for (final WorkflowStopReason reason in WorkflowStopReason.values) {
      if (reason.wire == value) return reason;
    }
    return null;
  }
}

/// 一个已启动成员的最终渲染数据（workflow-definition.ts:15-20）。
@immutable
class WorkflowRunMemberData {
  const WorkflowRunMemberData({
    required this.seq,
    required this.label,
    required this.childId,
    required this.status,
  });

  /// 该 agent() 在本次运行内的 1-based 序号（types.ts:100）。
  final int seq;

  /// 显示标签（label 选项或提示词片段，types.ts:102）。
  final String label;

  /// 子智能体的会话 id（types.ts:106 的 childId）。
  final String childId;

  final WorkflowRunStatus status;
}

/// 一个精确阶段身份的渲染数据（workflow-definition.ts:23-28）。
@immutable
class WorkflowRunPhaseData {
  const WorkflowRunPhaseData({
    required this.key,
    required this.phase,
    required this.members,
  });

  /// 稳定渲染 key（[workflowPhaseKey] 的结果）。
  final String key;

  /// null 表示字段缺失；空字符串是另一种身份（workflow-definition.ts:25）。
  final String? phase;

  final List<WorkflowRunMemberData> members;
}

/// 一次运行的最终 keyed Chat 载荷（workflow-definition.ts:31-35）。
@immutable
class WorkflowRunChatData {
  const WorkflowRunChatData({
    required this.name,
    required this.status,
    required this.phases,
  });

  /// 运行名（tool-workflow/run-start 的 name，即 meta.name）。
  final String name;

  final WorkflowRunStatus status;

  /// 按阶段身份分好组的成员；没有成员时为空列表。
  final List<WorkflowRunPhaseData> phases;
}

/// 折叠期的一个成员：agent-start 的字段 + 可选结算结果
/// （workflow-definition.ts:44-46 的 WorkflowMemberState）。
@immutable
class WorkflowMemberState {
  const WorkflowMemberState({
    required this.seq,
    required this.label,
    required this.childId,
    this.phase,
    this.outcome,
  });

  final int seq;
  final String label;
  final String childId;

  /// null 表示阶段字段缺失（与空字符串不同）。
  final String? phase;

  /// 未结算时为 null（对应原版的 undefined）。
  final WorkflowAgentOutcome? outcome;

  WorkflowMemberState withOutcome(WorkflowAgentOutcome value) =>
      WorkflowMemberState(
        seq: seq,
        label: label,
        childId: childId,
        phase: phase,
        outcome: value,
      );
}

/// 折叠期的一次运行（workflow-definition.ts:48-52 的 WorkflowState）。
@immutable
class WorkflowState {
  const WorkflowState({
    required this.name,
    this.stopReason,
    this.members = const <WorkflowMemberState>[],
  });

  final String name;

  /// 未结束时为 null（对应原版的 undefined）。
  final WorkflowStopReason? stopReason;

  final List<WorkflowMemberState> members;

  WorkflowState copyWith({
    WorkflowStopReason? stopReason,
    List<WorkflowMemberState>? members,
  }) =>
      WorkflowState(
        name: name,
        stopReason: stopReason ?? this.stopReason,
        members: members ?? this.members,
      );
}

/// 事件归属：命中的 runId 与角色（workflow-definition.ts:8-21 的
/// ConversationMatchResult）。
@immutable
class WorkflowMatch {
  const WorkflowMatch({required this.id, required this.role});

  /// 业务 id：原版 String(event.data.runId)（definition.ts:158、:162）。
  final String id;

  final WorkflowMatchRole role;
}

/// 原版 ConversationMatchResult.role 的两档。
enum WorkflowMatchRole { start, update }

/// 事件在会话层级里的落位（原版 ConversationLocation 的四个分支，
/// ui-conversation/src/client/contract/conversation.ts:116-120）。
enum WorkflowLocationKind { session, turn, step, unresolved }

/// 原版 workflowPhaseKey（workflow-definition.ts:59-61）：
/// 保留「缺失」与「空串」两种身份，且不会撞 key。
String workflowPhaseKey(String? phase) {
  if (phase == null) return 'missing';
  return 'value:${phase.length}:$phase';
}

/// 原版 statusFromStopReason（workflow-definition.ts:63-71）。
WorkflowRunStatus workflowStatusFromStopReason(WorkflowStopReason reason) {
  switch (reason) {
    case WorkflowStopReason.completed:
      return WorkflowRunStatus.completed;
    case WorkflowStopReason.cancelled:
      return WorkflowRunStatus.cancelled;
    case WorkflowStopReason.error:
      return WorkflowRunStatus.failed;
  }
}

/// 原版 statusFromOutcome（workflow-definition.ts:73-81）。
WorkflowRunStatus workflowStatusFromOutcome(WorkflowAgentOutcome outcome) {
  switch (outcome) {
    case WorkflowAgentOutcome.completed:
      return WorkflowRunStatus.completed;
    case WorkflowAgentOutcome.cancelled:
      return WorkflowRunStatus.cancelled;
    case WorkflowAgentOutcome.failed:
      return WorkflowRunStatus.failed;
  }
}

/// 原版 turnAbandoned（workflow-definition.ts:83-93）：
///
/// 前台运行在 Tool Step 结束前就写完 run-end，后台运行能活过那个 Step，所以
/// 「Step/Turn 关了」本身不说明运行死没死。只有崩溃或 fork 造成的 Turn 关闭，
/// 才证明「没有 run-end 的运行已经停了」。
bool workflowTurnAbandoned(
  WorkflowLocationKind locationKind,
  String? turnEndReasonKind,
) {
  if (locationKind != WorkflowLocationKind.step &&
      locationKind != WorkflowLocationKind.turn) {
    return false;
  }
  return turnEndReasonKind == 'interrupted' || turnEndReasonKind == 'forked';
}

/// 分组累加用的可变壳（只活在 [projectWorkflow] 内部）。
class _MutablePhase {
  _MutablePhase(this.phase);

  final String? phase;
  final List<WorkflowRunMemberData> members = <WorkflowRunMemberData>[];
}

/// 原版 projectWorkflow（workflow-definition.ts:95-132）。
///
/// 三件事：判活（stopReason 缺省 + Turn 被弃置 → interrupted）、按阶段身份分组
/// （Map 插入顺序即首次出现顺序）、成员结算。
WorkflowRunChatData projectWorkflow(
  WorkflowState state, {
  required WorkflowLocationKind locationKind,
  String? turnEndReasonKind,
}) {
  final bool interrupted = state.stopReason == null &&
      workflowTurnAbandoned(locationKind, turnEndReasonKind);

  // 原版用 Map 累加（definition.ts:102-119）：插入顺序保留，阶段按首次出现排。
  final Map<String, _MutablePhase> phases = <String, _MutablePhase>{};
  for (final WorkflowMemberState member in state.members) {
    final String? phase = member.phase;
    final String key = workflowPhaseKey(phase);
    final _MutablePhase group =
        phases.putIfAbsent(key, () => _MutablePhase(phase));
    final WorkflowRunStatus status;
    if (member.outcome != null) {
      status = workflowStatusFromOutcome(member.outcome!);
    } else {
      status = interrupted
          ? WorkflowRunStatus.interrupted
          : WorkflowRunStatus.running;
    }
    group.members.add(
      WorkflowRunMemberData(
        seq: member.seq,
        label: member.label,
        childId: member.childId,
        status: status,
      ),
    );
  }

  final WorkflowRunStatus runStatus;
  if (state.stopReason != null) {
    runStatus = workflowStatusFromStopReason(state.stopReason!);
  } else {
    runStatus = interrupted
        ? WorkflowRunStatus.interrupted
        : WorkflowRunStatus.running;
  }

  return WorkflowRunChatData(
    name: state.name,
    status: runStatus,
    phases: <WorkflowRunPhaseData>[
      for (final MapEntry<String, _MutablePhase> entry in phases.entries)
        WorkflowRunPhaseData(
          key: entry.key,
          phase: entry.value.phase,
          members: <WorkflowRunMemberData>[
            for (final WorkflowRunMemberData member in entry.value.members)
              member,
          ],
        ),
    ],
  );
}

/// 原版 match（workflow-definition.ts:157-165）：只认四条事件。
WorkflowMatch? matchWorkflowEvent(String type, Map<String, dynamic> data) {
  final Object? runId = data['runId'];
  if (runId == null) return null;
  final String id = runId is String ? runId : runId.toString();
  if (type == 'tool-workflow/run-start') {
    return WorkflowMatch(id: id, role: WorkflowMatchRole.start);
  }
  if (type == 'tool-workflow/agent-start' ||
      type == 'tool-workflow/agent-end' ||
      type == 'tool-workflow/run-end') {
    return WorkflowMatch(id: id, role: WorkflowMatchRole.update);
  }
  return null;
}

/// 把四条 durable 事件折成 keyed 节点数据的折叠器。
///
/// 对应原版 start / update / buildViewNode 三支（workflow-definition.ts:166-197），
/// 合成一个按 runId 分桶的对象：
///   * run-start 建 State（原版 start；缺 start 时 buildViewNode 返回 null，
///     这里等价地返回 null）；
///   * agent-start / agent-end / run-end 改 State（原版 update）；
///   * 不相干事件返回 null（原版 match 返回 null，节点不动）。
///
/// 原版 start 在非 run-start 事件上抛错（definition.ts:166-169）由引擎保证；
/// 这里把「未 start 的 runId」一律忽略，等价于 buildViewNode 的 null 分支。
class WorkflowRunFold {
  /// runId → 当前折叠态。
  final Map<String, WorkflowState> _states = <String, WorkflowState>{};

  /// 当前所有已 start 的 runId（按首次 start 顺序）。
  List<String> get runIds => _states.keys.toList(growable: false);

  /// 已知 run 的折叠态；未 start 返回 null。
  WorkflowState? stateOf(String runId) => _states[runId];

  /// 喂一条事件，返回它命中的 run 的最新渲染数据（不相干/未 start 返回 null）。
  ///
  /// [locationKind] 与 [turnEndReasonKind] 就是原版传给 projectWorkflow 的
  /// context.start.location（definition.ts:186），用来判「没有 run-end 的运行
  /// 是否已被弃置」。
  WorkflowRunChatData? apply(
    String type,
    Map<String, dynamic> data, {
    required WorkflowLocationKind locationKind,
    String? turnEndReasonKind,
  }) {
    final WorkflowMatch? match = matchWorkflowEvent(type, data);
    if (match == null) return null;
    final String id = match.id;

    if (type == 'tool-workflow/run-start') {
      // 原版 definition.ts:166-171 的 start。
      final Object? name = data['name'];
      final WorkflowState started =
          WorkflowState(name: name is String ? name : '');
      _states[id] = started;
      return projectWorkflow(
        started,
        locationKind: locationKind,
        turnEndReasonKind: turnEndReasonKind,
      );
    }

    final WorkflowState? state = _states[id];
    if (state == null) return null;

    if (type == 'tool-workflow/agent-start') {
      // 原版 definition.ts:134-142 的 updateAgentStart。
      final Object? seq = data['seq'];
      final Object? label = data['label'];
      final Object? childId = data['childId'];
      final Object? phase = data['phase'];
      _states[id] = state.copyWith(
        members: <WorkflowMemberState>[
          ...state.members,
          WorkflowMemberState(
            seq: seq is num ? seq.toInt() : 0,
            label: label is String ? label : '',
            childId: childId is String ? childId : '',
            // 原版 ...data.phase === undefined ? {} : { phase: data.phase }
            // （definition.ts:138）：字段缺失就真的不写这个键。
            phase: phase is String ? phase : null,
          ),
        ],
      );
    } else if (type == 'tool-workflow/agent-end') {
      // 原版 definition.ts:144-151 的 updateAgentEnd：按 seq 配对，
      // 未配到的成员原样保留。
      final Object? seq = data['seq'];
      final WorkflowAgentOutcome? outcome =
          WorkflowAgentOutcome.fromWire(data['outcome']);
      final int targetSeq = seq is num ? seq.toInt() : -1;
      if (outcome != null) {
        _states[id] = state.copyWith(
          members: <WorkflowMemberState>[
            for (final WorkflowMemberState member in state.members)
              if (member.seq == targetSeq)
                member.withOutcome(outcome)
              else
                member,
          ],
        );
      }
    } else if (type == 'tool-workflow/run-end') {
      // 原版 definition.ts:179-181：只记 stopReason，成员列表保持不动。
      final WorkflowStopReason? reason =
          WorkflowStopReason.fromWire(data['stopReason']);
      if (reason != null) {
        _states[id] = state.copyWith(stopReason: reason);
      }
    }

    final WorkflowState? latest = _states[id];
    if (latest == null) return null;
    return projectWorkflow(
      latest,
      locationKind: locationKind,
      turnEndReasonKind: turnEndReasonKind,
    );
  }
}

// =============================================================================
// 状态点（原版 ui-primitives 的 StateDot：StateDot.tsx:44-77 +
// StateDot.module.css:1-95。本仓库已有同一份移植，见 agent_team_view.dart:349
// 的 TeamStateDot，这里直接复用，不重写第二份）
// =============================================================================

/// 原版 dotState（WorkflowRunPanel.tsx:39-49）。
///
/// running 转圈、completed 绿点、failed 红点、cancelled/interrupted 琥珀点。
TeamStateDotState workflowDotState(WorkflowRunStatus status) {
  switch (status) {
    case WorkflowRunStatus.running:
      return TeamStateDotState.ongoing;
    case WorkflowRunStatus.completed:
      return TeamStateDotState.done;
    case WorkflowRunStatus.failed:
      return TeamStateDotState.error;
    case WorkflowRunStatus.cancelled:
    case WorkflowRunStatus.interrupted:
      return TeamStateDotState.warning;
  }
}

// =============================================================================
// 文案组合（WorkflowRunPanel.tsx:51-181）
// =============================================================================

/// 原版 readablePhase（TSX:51-54）：缺失 → 未分阶段；空串 → 空阶段名；否则原样。
String workflowReadablePhase(String? phase, WorkflowRunStrings t) {
  if (phase == null) return t.phaseUnassigned;
  return phase.isEmpty ? t.phaseEmpty : phase;
}

/// 原版 readableMember（TSX:56-58）。
String workflowReadableMember(String label, WorkflowRunStrings t) =>
    label.isEmpty ? t.memberEmpty : label;

/// 原版 STATUS_KEYS（TSX:31-37）+ t(STATUS_KEYS[status])。
String workflowStatusLabel(WorkflowRunStatus status, WorkflowRunStrings t) {
  switch (status) {
    case WorkflowRunStatus.running:
      return t.statusRunning;
    case WorkflowRunStatus.completed:
      return t.statusCompleted;
    case WorkflowRunStatus.failed:
      return t.statusFailed;
    case WorkflowRunStatus.cancelled:
      return t.statusCancelled;
    case WorkflowRunStatus.interrupted:
      return t.statusInterrupted;
  }
}

/// 原版 statusCount（TSX:60-66）：按状态取 statusCount.`<status>` 键。
String workflowStatusCount(
  WorkflowRunStatus status,
  int count,
  WorkflowRunStrings t,
) {
  switch (status) {
    case WorkflowRunStatus.running:
      return t.statusCount(t.statusCountRunningTemplate, count);
    case WorkflowRunStatus.completed:
      return t.statusCount(t.statusCountCompletedTemplate, count);
    case WorkflowRunStatus.failed:
      return t.statusCount(t.statusCountFailedTemplate, count);
    case WorkflowRunStatus.cancelled:
      return t.statusCount(t.statusCountCancelledTemplate, count);
    case WorkflowRunStatus.interrupted:
      return t.statusCount(t.statusCountInterruptedTemplate, count);
  }
}

/// 原版 phaseStatusSummary（TSX:170-181），逐条照抄：
///   * 只有 completed 时，整段就是「已完成 N」；
///   * 否则只列非零的活跃档，顺序固定 running / failed / cancelled / interrupted；
///   * 特例：出现 interrupted 且有 completed 时，把 completed 提到最前面一起列；
///   * 多段用 join(' · ') 连接（空格 U+00B7 空格，TSX:180）。
String workflowPhaseStatusSummary(
  List<WorkflowRunMemberData> members,
  WorkflowRunStrings t,
) {
  final Map<WorkflowRunStatus, int> counts = <WorkflowRunStatus, int>{};
  for (final WorkflowRunMemberData member in members) {
    counts[member.status] = (counts[member.status] ?? 0) + 1;
  }
  int count(WorkflowRunStatus status) => counts[status] ?? 0;

  const List<WorkflowRunStatus> activeOrder = <WorkflowRunStatus>[
    WorkflowRunStatus.running,
    WorkflowRunStatus.failed,
    WorkflowRunStatus.cancelled,
    WorkflowRunStatus.interrupted,
  ];
  final List<WorkflowRunStatus> active = <WorkflowRunStatus>[
    for (final WorkflowRunStatus status in activeOrder)
      if (count(status) > 0) status,
  ];
  if (active.isEmpty) {
    return workflowStatusCount(
      WorkflowRunStatus.completed,
      count(WorkflowRunStatus.completed),
      t,
    );
  }
  final List<WorkflowRunStatus> visible =
      active.contains(WorkflowRunStatus.interrupted) &&
              count(WorkflowRunStatus.completed) > 0
          ? <WorkflowRunStatus>[WorkflowRunStatus.completed, ...active]
          : active;
  const String separator = ' · ';
  return visible
      .map((WorkflowRunStatus status) =>
          workflowStatusCount(status, count(status), t))
      .join(separator);
}

// =============================================================================
// 折叠状态机（WorkflowRunPanel.tsx:72-181 的函数级移植，纯函数、可单测）
// =============================================================================

/// 原版 DisclosureMode（TSX:72）。
enum WorkflowDisclosureMode { clean, running, abnormal }

/// 原版 DisclosureFacts（TSX:74-77）。
@immutable
class WorkflowDisclosureFacts {
  const WorkflowDisclosureFacts({
    required this.mode,
    required this.activityCount,
  });

  final WorkflowDisclosureMode mode;

  /// 该层「活动」条数：运行层是全部成员数，阶段层是该阶段成员数。
  final int activityCount;
}

/// 原版 DisclosureState（TSX:79-82）。
@immutable
class WorkflowDisclosureState {
  const WorkflowDisclosureState({
    required this.mode,
    required this.activityCount,
    required this.open,
    required this.pendingCleanCollapse,
  });

  final WorkflowDisclosureMode mode;
  final int activityCount;
  final bool open;

  /// 已该收起、但在等焦点离开（原版 pendingCleanCollapse）。
  final bool pendingCleanCollapse;

  WorkflowDisclosureState copyWith({
    WorkflowDisclosureMode? mode,
    int? activityCount,
    bool? open,
    bool? pendingCleanCollapse,
  }) =>
      WorkflowDisclosureState(
        mode: mode ?? this.mode,
        activityCount: activityCount ?? this.activityCount,
        open: open ?? this.open,
        pendingCleanCollapse: pendingCleanCollapse ?? this.pendingCleanCollapse,
      );

  @override
  bool operator ==(Object other) =>
      other is WorkflowDisclosureState &&
      other.mode == mode &&
      other.activityCount == activityCount &&
      other.open == open &&
      other.pendingCleanCollapse == pendingCleanCollapse;

  @override
  int get hashCode =>
      Object.hash(mode, activityCount, open, pendingCleanCollapse);
}

/// 原版 WorkflowDisclosureState（TSX:84-87）：运行层 + 各阶段层。
@immutable
class WorkflowDisclosureSet {
  const WorkflowDisclosureSet({required this.run, required this.phases});

  final WorkflowDisclosureState run;

  /// 阶段 key → 该阶段的折叠态。
  final Map<String, WorkflowDisclosureState> phases;

  /// 全套等价判定：原版 useLayoutEffect 只在真的变了才 setState（TSX:398），
  /// 这里用逐项比较表达同一件事。
  bool sameAs(WorkflowDisclosureSet other) {
    if (run != other.run) return false;
    if (phases.length != other.phases.length) return false;
    for (final MapEntry<String, WorkflowDisclosureState> entry
        in phases.entries) {
      if (other.phases[entry.key] != entry.value) return false;
    }
    return true;
  }
}

/// 原版 abnormal（TSX:95-97）：失败/取消/中断都算异常。
bool workflowStatusAbnormal(WorkflowRunStatus status) =>
    status == WorkflowRunStatus.failed ||
    status == WorkflowRunStatus.cancelled ||
    status == WorkflowRunStatus.interrupted;

/// 原版 phaseDisclosureFacts（TSX:99-104）。
WorkflowDisclosureFacts workflowPhaseDisclosureFacts(
  WorkflowRunPhaseData phase,
) {
  final bool abnormal = phase.members.any(
    (WorkflowRunMemberData member) => workflowStatusAbnormal(member.status),
  );
  final bool running = phase.members.any(
    (WorkflowRunMemberData member) => member.status == WorkflowRunStatus.running,
  );
  final WorkflowDisclosureMode mode = abnormal
      ? WorkflowDisclosureMode.abnormal
      : running
          ? WorkflowDisclosureMode.running
          : WorkflowDisclosureMode.clean;
  return WorkflowDisclosureFacts(
    mode: mode,
    activityCount: phase.members.length,
  );
}

/// 原版 runDisclosureFacts（TSX:106-117）。
WorkflowDisclosureFacts workflowRunDisclosureFacts(
  WorkflowRunStatus status,
  List<WorkflowDisclosureFacts> phaseFacts,
) {
  final bool abnormalRun = workflowStatusAbnormal(status);
  final bool anyPhaseAbnormal = phaseFacts.any(
    (WorkflowDisclosureFacts facts) =>
        facts.mode == WorkflowDisclosureMode.abnormal,
  );
  final bool anyPhaseRunning = phaseFacts.any(
    (WorkflowDisclosureFacts facts) =>
        facts.mode == WorkflowDisclosureMode.running,
  );
  final WorkflowDisclosureMode mode;
  if (abnormalRun || anyPhaseAbnormal) {
    mode = WorkflowDisclosureMode.abnormal;
  } else if (status == WorkflowRunStatus.running || anyPhaseRunning) {
    mode = WorkflowDisclosureMode.running;
  } else {
    mode = WorkflowDisclosureMode.clean;
  }
  int activityCount = 0;
  for (final WorkflowDisclosureFacts facts in phaseFacts) {
    activityCount += facts.activityCount;
  }
  return WorkflowDisclosureFacts(mode: mode, activityCount: activityCount);
}

/// 原版 initialDisclosureState（TSX:119-121）：
/// 非 clean 一律从展开开始 —— 这就是「运行中自己打开」的来源。
WorkflowDisclosureState initialDisclosureState(
  WorkflowDisclosureFacts facts,
) =>
    WorkflowDisclosureState(
      mode: facts.mode,
      activityCount: facts.activityCount,
      open: facts.mode != WorkflowDisclosureMode.clean,
      pendingCleanCollapse: false,
    );

/// 原版 advanceDisclosureState（TSX:123-141），逐分支照抄：
///   1. 事实没变 → 若在等收起且焦点已离开，就收起；
///   2. 变干净了 → 收起，但焦点还在里面时挂起（deferCollapse）；
///   3. 之前 clean 或刚转异常 → 强制展开；
///   4. 其余 → 保持用户当前的展开态。
WorkflowDisclosureState advanceDisclosureState(
  WorkflowDisclosureState current,
  WorkflowDisclosureFacts facts, {
  required bool focusWithin,
}) {
  final bool sameFacts =
      current.mode == facts.mode && current.activityCount == facts.activityCount;
  if (sameFacts) {
    if (!current.pendingCleanCollapse || focusWithin) return current;
    return current.copyWith(open: false, pendingCleanCollapse: false);
  }
  if (facts.mode == WorkflowDisclosureMode.clean) {
    final bool deferCollapse = current.open && focusWithin;
    return WorkflowDisclosureState(
      mode: facts.mode,
      activityCount: facts.activityCount,
      open: deferCollapse,
      pendingCleanCollapse: deferCollapse,
    );
  }
  if (current.mode == WorkflowDisclosureMode.clean ||
      (facts.mode == WorkflowDisclosureMode.abnormal &&
          current.mode != WorkflowDisclosureMode.abnormal)) {
    return WorkflowDisclosureState(
      mode: facts.mode,
      activityCount: facts.activityCount,
      open: true,
      pendingCleanCollapse: false,
    );
  }
  return WorkflowDisclosureState(
    mode: facts.mode,
    activityCount: facts.activityCount,
    open: current.open,
    pendingCleanCollapse: false,
  );
}

/// 原版 collapsePending（TSX:148-151）：焦点真的离开时把挂起的收起落地。
WorkflowDisclosureState collapsePendingDisclosure(
  WorkflowDisclosureState state,
) {
  if (!state.pendingCleanCollapse) return state;
  return state.copyWith(open: false, pendingCleanCollapse: false);
}

/// 首帧的整套折叠态（原版 useState 初值，TSX:360-363）。
WorkflowDisclosureSet initialWorkflowDisclosures(
  WorkflowRunChatData data,
) {
  final List<WorkflowDisclosureFacts> phaseFacts = <WorkflowDisclosureFacts>[
    for (final WorkflowRunPhaseData phase in data.phases)
      workflowPhaseDisclosureFacts(phase),
  ];
  final WorkflowDisclosureFacts runFacts =
      workflowRunDisclosureFacts(data.status, phaseFacts);
  return WorkflowDisclosureSet(
    run: initialDisclosureState(runFacts),
    phases: <String, WorkflowDisclosureState>{
      for (int i = 0; i < data.phases.length; i += 1)
        data.phases[i].key: initialDisclosureState(phaseFacts[i]),
    },
  );
}

/// 原版 useLayoutEffect 里那条「阶段重新开始一轮就顶开运行层」的补丁
/// （TSX:395-397）：新启动的成员不能落在收起的容器里。
WorkflowDisclosureSet _withPhaseCycleGuard(
  WorkflowDisclosureSet next,
  WorkflowDisclosureState run,
  bool phaseStartedCycle,
  WorkflowDisclosureFacts runFacts,
) {
  if (!phaseStartedCycle || runFacts.mode == WorkflowDisclosureMode.clean) {
    return next;
  }
  if (run.open) return next;
  return WorkflowDisclosureSet(
    run: run.copyWith(open: true, pendingCleanCollapse: false),
    phases: next.phases,
  );
}

/// 一次事实刷新后的整套折叠态（原版 useLayoutEffect，TSX:373-400）。
WorkflowDisclosureSet advanceWorkflowDisclosures(
  WorkflowDisclosureSet current,
  WorkflowRunChatData data, {
  required bool runFocusWithin,
  required bool Function(String phaseKey) phaseFocusWithin,
}) {
  final List<WorkflowDisclosureFacts> phaseFacts = <WorkflowDisclosureFacts>[
    for (final WorkflowRunPhaseData phase in data.phases)
      workflowPhaseDisclosureFacts(phase),
  ];
  final WorkflowDisclosureFacts runFacts =
      workflowRunDisclosureFacts(data.status, phaseFacts);

  final Map<String, WorkflowDisclosureState> phases =
      <String, WorkflowDisclosureState>{};
  bool phasesChanged = current.phases.length != data.phases.length;
  bool phaseStartedCycle = false;
  for (int i = 0; i < data.phases.length; i += 1) {
    final String key = data.phases[i].key;
    final WorkflowDisclosureFacts facts = phaseFacts[i];
    final WorkflowDisclosureState? previous = current.phases[key];
    final WorkflowDisclosureState next = previous == null
        ? initialDisclosureState(facts)
        : advanceDisclosureState(
            previous,
            facts,
            focusWithin: phaseFocusWithin(key),
          );
    phases[key] = next;
    if (previous == null || next != previous) phasesChanged = true;
    if (previous != null &&
        previous.mode == WorkflowDisclosureMode.clean &&
        (facts.mode != WorkflowDisclosureMode.clean ||
            facts.activityCount != previous.activityCount)) {
      phaseStartedCycle = true;
    }
  }

  final WorkflowDisclosureState advancedRun = advanceDisclosureState(
    current.run,
    runFacts,
    focusWithin: runFocusWithin,
  );
  final WorkflowDisclosureSet next = _withPhaseCycleGuard(
    WorkflowDisclosureSet(run: advancedRun, phases: phases),
    advancedRun,
    phaseStartedCycle,
    runFacts,
  );
  if (next.run == current.run && !phasesChanged) return current;
  return next;
}

// =============================================================================
// 宿主数据：成员可跳转性（原版 navigableMembers，WorkflowRunPanel.tsx:183-204）
// =============================================================================

/// 宿主侧一个子会话在渲染层需要的三个事实。
///
/// 原版从 sessions.byId[childId]、
/// projectionsBySession[childId].values.subagent 与 useSessionStatus 快照里取
/// （TSX:190-204）。本机内核没有工作流，这张表通常是空的 —— 空表就是原版
/// 「子会话找不到 / 不是直系子会话 / 不在跑」的那一支：成员行渲染成
/// 不可点的普通行（TSX:264-266）。
@immutable
class WorkflowChildSession {
  const WorkflowChildSession({
    required this.parentId,
    required this.mode,
    required this.running,
  });

  /// 该子会话的父会话 id（原版 child?.parentId）。
  final String parentId;

  /// 子智能体地址的 mode（one-shot / continuable / unknown）。
  /// 存在即代表「有子智能体身份」（原版 identity !== undefined）。
  final String mode;

  /// 原版 statuses.get(child.id)?.running ?? child.running 的合成结果。
  final bool running;
}

// =============================================================================
// 视图（原版 WorkflowRunPanel.tsx:350-489）
// =============================================================================

/// 一个工作流运行节点的渲染组件。
///
/// [data] 为 null 时整块不画（原版 buildViewNode 返回 null → 根本没有这个节点）。
class WorkflowRunView extends StatefulWidget {
  const WorkflowRunView({
    super.key,
    required this.data,
    this.parentSessionId = '',
    this.childSessions = const <String, WorkflowChildSession>{},
    this.onOpenMember,
    this.strings = const WorkflowRunStrings(),
    this.pal,
  });

  /// keyed Chat 节点数据（workflow-definition.ts:31-35）。
  final WorkflowRunChatData? data;

  /// 当前会话 id（原版 parentSessionId，TSX:480）。判直系子会话要用它。
  final String parentSessionId;

  /// 子会话事实表；没有宿主能力时留空。
  final Map<String, WorkflowChildSession> childSessions;

  /// 打开成员子会话（原版 openSession(target)，TSX:277-285）。
  /// 为 null 时成员行一律不可点。
  final void Function(WorkflowRunMemberData member, String mode)? onOpenMember;

  final WorkflowRunStrings strings;

  /// 配色；不传则从 [DshPalette.of] 取。
  final DshPalette? pal;

  @override
  State<WorkflowRunView> createState() => _WorkflowRunViewState();
}

class _WorkflowRunViewState extends State<WorkflowRunView> {
  late WorkflowDisclosureSet _disclosures;

  /// 运行内容的焦点节点（原版 runContentRef + focusIsWithin，TSX:364、:393）。
  final FocusNode _runContentFocus =
      FocusNode(debugLabel: 'workflow-run-content');

  /// 各阶段内容的焦点节点（原版 phaseContentRefs，TSX:365、:382）。
  final Map<String, FocusNode> _phaseFocus = <String, FocusNode>{};

  static const WorkflowDisclosureState _emptyRun = WorkflowDisclosureState(
    mode: WorkflowDisclosureMode.clean,
    activityCount: 0,
    open: false,
    pendingCleanCollapse: false,
  );

  @override
  void initState() {
    super.initState();
    final WorkflowRunChatData? data = widget.data;
    _disclosures = data == null
        ? const WorkflowDisclosureSet(
            run: _emptyRun,
            phases: <String, WorkflowDisclosureState>{},
          )
        : initialWorkflowDisclosures(data);
    _runContentFocus.addListener(_syncDisclosures);
  }

  @override
  void didUpdateWidget(covariant WorkflowRunView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 原版 useLayoutEffect 的等价触发点：facts / 运行层 open 一变就重算。
    _syncDisclosures();
  }

  @override
  void dispose() {
    _runContentFocus.removeListener(_syncDisclosures);
    _runContentFocus.dispose();
    for (final FocusNode node in _phaseFocus.values) {
      node.removeListener(_syncDisclosures);
      node.dispose();
    }
    super.dispose();
  }

  FocusNode _phaseFocusNode(String key) => _phaseFocus.putIfAbsent(key, () {
        final FocusNode node = FocusNode(debugLabel: 'workflow-phase-$key');
        node.addListener(_syncDisclosures);
        return node;
      });

  /// 事实一变就重算折叠态（原版 useLayoutEffect，TSX:373-400）。
  void _syncDisclosures() {
    final WorkflowRunChatData? data = widget.data;
    if (data == null) return;

    // 阶段被整体移除时释放它的焦点节点（原版 ref map 同样会 delete，TSX:470-471）。
    final Set<String> live = <String>{
      for (final WorkflowRunPhaseData phase in data.phases) phase.key,
    };
    for (final String key in _phaseFocus.keys.toList()) {
      if (live.contains(key)) continue;
      final FocusNode node = _phaseFocus.remove(key)!;
      node.removeListener(_syncDisclosures);
      node.dispose();
    }

    final WorkflowDisclosureSet next = advanceWorkflowDisclosures(
      _disclosures,
      data,
      runFocusWithin: _runContentFocus.hasFocus,
      phaseFocusWithin: (String key) => _phaseFocus[key]?.hasFocus ?? false,
    );
    if (next.sameAs(_disclosures)) return;
    setState(() => _disclosures = next);
  }

  /// 原版 toggleRun（TSX:402-411）。
  void _toggleRun() {
    setState(() {
      _disclosures = WorkflowDisclosureSet(
        run: _disclosures.run.copyWith(
          open: !_disclosures.run.open,
          pendingCleanCollapse: false,
        ),
        phases: _disclosures.phases,
      );
    });
  }

  /// 原版 togglePhase（TSX:412-423）。
  void _togglePhase(String key) {
    setState(() {
      final Map<String, WorkflowDisclosureState> phases =
          Map<String, WorkflowDisclosureState>.from(_disclosures.phases);
      final WorkflowDisclosureState? phase = phases[key];
      if (phase == null) return;
      phases[key] = phase.copyWith(
        open: !phase.open,
        pendingCleanCollapse: false,
      );
      _disclosures =
          WorkflowDisclosureSet(run: _disclosures.run, phases: phases);
    });
  }

  /// 原版 settleRunBlur（TSX:424-430）。
  void _settleRunBlur() {
    setState(() {
      final WorkflowDisclosureState run =
          collapsePendingDisclosure(_disclosures.run);
      if (run == _disclosures.run) return;
      _disclosures =
          WorkflowDisclosureSet(run: run, phases: _disclosures.phases);
    });
  }

  /// 原版 settlePhaseBlur（TSX:431-441）。
  void _settlePhaseBlur(String key) {
    setState(() {
      final WorkflowDisclosureState? phase = _disclosures.phases[key];
      if (phase == null) return;
      final WorkflowDisclosureState next = collapsePendingDisclosure(phase);
      if (next == phase) return;
      final Map<String, WorkflowDisclosureState> phases =
          Map<String, WorkflowDisclosureState>.from(_disclosures.phases);
      phases[key] = next;
      _disclosures =
          WorkflowDisclosureSet(run: _disclosures.run, phases: phases);
    });
  }

  /// 原版 navigableMembers（TSX:183-204）的判定，逐条照抄。
  Map<String, String> _navigableMembers() {
    final Map<String, String> result = <String, String>{};
    final WorkflowRunChatData? data = widget.data;
    if (data == null) return result;
    for (final WorkflowRunPhaseData phase in data.phases) {
      for (final WorkflowRunMemberData member in phase.members) {
        final WorkflowChildSession? child = widget.childSessions[member.childId];
        if (child == null) continue;
        if (member.status == WorkflowRunStatus.running &&
            child.parentId == widget.parentSessionId &&
            child.running) {
          result[member.childId] = child.mode;
        }
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final WorkflowRunChatData? data = widget.data;
    if (data == null) return const SizedBox.shrink();

    final DshPalette pal = widget.pal ?? DshPalette.of(context);
    final WorkflowRunStrings t = widget.strings;
    final ChatMetrics m = ChatMetricsScope.of(context);
    // 原版 @media (max-width: 560px) 把 phaseList / members 的 padding-left
    // 从 16 降到 12（WorkflowRunPanel.module.css:267-272）。媒体查询看视口宽，
    // 这里照同样口径取视口宽。
    final double viewport = MediaQuery.maybeOf(context)?.size.width ?? 0;
    final double indent = viewport > 0 && viewport <= 560 ? 12 : 16;

    final Map<String, String> navigable = _navigableMembers();

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : (viewport > 0 ? viewport : 320);
        // .runTitle / .phaseTitle 的 max-width: 42%（CSS:38、:103）。
        // 运行行有 0 8px 内边距，所以它的 42% 是内容盒宽的 42%。
        final double runTitleMax = (width - 16) * 0.42;
        final double phaseTitleMax = width * 0.42;

        return _Root(
          data: data,
          pal: pal,
          t: t,
          m: m,
          indent: indent,
          runTitleMax: runTitleMax,
          phaseTitleMax: phaseTitleMax,
          disclosures: _disclosures,
          runContentFocus: _runContentFocus,
          phaseFocusNode: _phaseFocusNode,
          navigable: navigable,
          parentSessionId: widget.parentSessionId,
          onOpenMember: widget.onOpenMember,
          onToggleRun: _toggleRun,
          onTogglePhase: _togglePhase,
          onSettleRunBlur: _settleRunBlur,
          onSettlePhaseBlur: _settlePhaseBlur,
        );
      },
    );
  }
}

/// 运行面板的三层结构本体（原版 WorkflowRunPanel 的 section，TSX:443-488）。
///
/// 拆成无状态组件，是为了让展开/收起只是数据：状态仍由 [WorkflowRunView] 持有。
class _Root extends StatelessWidget {
  const _Root({
    required this.data,
    required this.pal,
    required this.t,
    required this.m,
    required this.indent,
    required this.runTitleMax,
    required this.phaseTitleMax,
    required this.disclosures,
    required this.runContentFocus,
    required this.phaseFocusNode,
    required this.navigable,
    required this.parentSessionId,
    required this.onOpenMember,
    required this.onToggleRun,
    required this.onTogglePhase,
    required this.onSettleRunBlur,
    required this.onSettlePhaseBlur,
  });

  final WorkflowRunChatData data;
  final DshPalette pal;
  final WorkflowRunStrings t;
  final ChatMetrics m;
  final double indent;
  final double runTitleMax;
  final double phaseTitleMax;
  final WorkflowDisclosureSet disclosures;
  final FocusNode runContentFocus;
  final FocusNode Function(String phaseKey) phaseFocusNode;
  final Map<String, String> navigable;
  final String parentSessionId;
  final void Function(WorkflowRunMemberData member, String mode)? onOpenMember;
  final VoidCallback onToggleRun;
  final void Function(String phaseKey) onTogglePhase;
  final VoidCallback onSettleRunBlur;
  final void Function(String phaseKey) onSettlePhaseBlur;

  @override
  Widget build(BuildContext context) {
    final int totalMembers = disclosures.run.activityCount;
    final List<Widget> phaseWidgets = <Widget>[];
    if (data.phases.isEmpty) {
      // 原版 TSX:461-462：没有阶段时画一行「没有启动成员」。
      // .empty { color: label-tertiary; 13/20; padding: 0 }（CSS:260-265）。
      phaseWidgets.add(
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            t.runEmpty,
            style: _textStyle(
              size: m.secondarySize(13),
              line: m.secondaryLine(20),
              color: pal.labelTertiary,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    } else {
      for (final WorkflowRunPhaseData phase in data.phases) {
        final WorkflowDisclosureFacts facts =
            workflowPhaseDisclosureFacts(phase);
        final WorkflowDisclosureState disclosure =
            disclosures.phases[phase.key] ?? initialDisclosureState(facts);
        phaseWidgets.add(
          _PhaseSection(
            key: ValueKey<String>(phase.key),
            phase: phase,
            pal: pal,
            t: t,
            m: m,
            indent: indent,
            titleMax: phaseTitleMax,
            disclosure: disclosure,
            focusNode: phaseFocusNode(phase.key),
            navigable: navigable,
            onOpenMember: onOpenMember,
            onToggle: () => onTogglePhase(phase.key),
            onSettleBlur: () => onSettlePhaseBlur(phase.key),
          ),
        );
      }
    }

    return SizedBox(
      // .root { width: 100%; min-width: 0 }（CSS:1-4）。
      width: double.infinity,
      child: _Disclosure(
        pal: pal,
        m: m,
        open: disclosures.run.open,
        onToggle: onToggleRun,
        height: 32, // .runHeader { height: 32px }（CSS:13）
        horizontalPadding: 8, // padding: 0 8px（CSS:14）
        background: pal.modulePlatform, // bg-module-platform（CSS:16）
        titleMaxWidth: runTitleMax,
        title: t.runTitle(data.name),
        titleStyle: _textStyle(
          size: m.secondarySize(13),
          line: m.line(24),
          // CSS font-weight: 510（CSS:41）；Flutter 只有百位档 → w500
          // （本仓库同口径：lib/render/text_style.dart:5 的「按最近的百位吸附」）。
          weight: FontWeight.w500,
        ),
        // 原版 collapsedContent（TSX:229-238）：分隔点 + 成员数 + 状态尾。
        collapsed: <Widget>[
          _SeparatorDot(color: pal.labelTertiary),
          Expanded(
            child: Text(
              t.memberCount(totalMembers),
              style: _textStyle(
                size: m.secondarySize(13),
                line: m.secondaryLine(18),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          _StatusTail(status: data.status, t: t, pal: pal),
        ],
        // 展开体：.phaseList { gap 4; padding: 4px 0 0 16px }（CSS:145-151）。
        content: Focus(
          focusNode: runContentFocus,
          onFocusChange: (bool hasFocus) {
            if (!hasFocus) onSettleRunBlur();
          },
          child: Padding(
            padding: EdgeInsets.only(top: 4, left: indent),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (int i = 0; i < phaseWidgets.length; i += 1) ...<Widget>[
                  if (i > 0) const SizedBox(height: 4),
                  phaseWidgets[i],
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 一个阶段（原版 PhaseSection，WorkflowRunPanel.tsx:292-348）。
class _PhaseSection extends StatelessWidget {
  const _PhaseSection({
    super.key,
    required this.phase,
    required this.pal,
    required this.t,
    required this.m,
    required this.indent,
    required this.titleMax,
    required this.disclosure,
    required this.focusNode,
    required this.navigable,
    required this.onOpenMember,
    required this.onToggle,
    required this.onSettleBlur,
  });

  final WorkflowRunPhaseData phase;
  final DshPalette pal;
  final WorkflowRunStrings t;
  final ChatMetrics m;
  final double indent;
  final double titleMax;
  final WorkflowDisclosureState disclosure;
  final FocusNode focusNode;
  final Map<String, String> navigable;
  final void Function(WorkflowRunMemberData member, String mode)? onOpenMember;
  final VoidCallback onToggle;
  final VoidCallback onSettleBlur;

  @override
  Widget build(BuildContext context) {
    return _Disclosure(
      pal: pal,
      m: m,
      open: disclosure.open,
      onToggle: onToggle,
      // .phaseHeader { height: 32px；无底色、无内边距 }（CSS:72-80）。
      height: 32,
      horizontalPadding: 0,
      background: null,
      titleMaxWidth: titleMax,
      title: workflowReadablePhase(phase.phase, t),
      titleStyle: _textStyle(
        size: m.secondarySize(13),
        line: m.line(24),
        // .phaseTitle 没有 font-weight（CSS:99-109），继承 .row 的默认 400。
        weight: FontWeight.w400,
      ),
      // 原版 collapsedContent（TSX:325-331）：分隔点 + 成员数 + 右对齐状态串。
      collapsed: <Widget>[
        _SeparatorDot(color: pal.labelTertiary),
        Expanded(
          child: Text(
            t.memberCount(phase.members.length),
            style: _textStyle(
              size: m.secondarySize(13),
              line: m.secondaryLine(20),
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        SizedBox(
          // .phaseStatus { width: calc(132px + secondaryDelta * 10) }（CSS:122-134）。
          width: 132 + m.fonts.secondaryDelta * 10,
          child: Text(
            workflowPhaseStatusSummary(phase.members, t),
            style: _textStyle(
              size: m.secondarySize(13),
              line: m.secondaryLine(20),
            ),
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
      // 展开体：.members { gap 2; padding-left 16 }（CSS:157-163）。
      content: Focus(
        focusNode: focusNode,
        onFocusChange: (bool hasFocus) {
          if (!hasFocus) onSettleBlur();
        },
        child: Padding(
          padding: EdgeInsets.only(left: indent),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (int i = 0; i < phase.members.length; i += 1) ...<Widget>[
                if (i > 0) const SizedBox(height: 2),
                _MemberRow(
                  key: ValueKey<int>(phase.members[i].seq),
                  member: phase.members[i],
                  mode: navigable[phase.members[i].childId],
                  pal: pal,
                  t: t,
                  m: m,
                  onOpenMember: onOpenMember,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 一个成员行（原版 MemberRow，WorkflowRunPanel.tsx:245-290）。
class _MemberRow extends StatelessWidget {
  const _MemberRow({
    super.key,
    required this.member,
    required this.mode,
    required this.pal,
    required this.t,
    required this.m,
    required this.onOpenMember,
  });

  final WorkflowRunMemberData member;

  /// 可跳转时是子智能体 mode（原版 mode: ChildMode | undefined）。
  final String? mode;

  final DshPalette pal;
  final WorkflowRunStrings t;
  final ChatMetrics m;
  final void Function(WorkflowRunMemberData member, String mode)? onOpenMember;

  @override
  Widget build(BuildContext context) {
    final bool navigable = mode != null;
    final String name = workflowReadableMember(member.label, t);

    // 行的内容（TSX:257-263）：点槽 + 标签 + 状态。
    final Widget content = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        SizedBox(
          // .dotSlot { width: 16px; height: 24px + delta }（CSS:204-212）。
          width: 16,
          height: m.line(24),
          child: Center(
            child: TeamStateDot(
              state: workflowDotState(member.status),
              pal: pal,
            ),
          ),
        ),
        // .memberRow { gap: 12px }（CSS:169）。
        const SizedBox(width: 12),
        Expanded(
          child: Container(
            // .memberLabelWrap { padding: 0 2px; radius sm }（CSS:223-232）。
            padding: const EdgeInsets.symmetric(horizontal: 2),
            alignment: Alignment.centerLeft,
            child: Text(
              name,
              style: _textStyle(
                // .memberLabel 走正文档 14px（CSS:242），不是 secondary：
                // 成员标签是面板的内容，上下那些标题/计数/状态才是小一档的 chrome。
                size: m.size(14),
                line: m.line(24),
                // .memberButton .memberLabel { color: link; weight 500 }（CSS:186-190），
                // --dsw-alias-link = deepseek-500 / 400 = palette 的 businessPrimary
                // （design-platform.css:264、:416）。
                color: navigable ? pal.businessPrimary : pal.labelSecondary,
                weight: navigable ? FontWeight.w500 : FontWeight.w400,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        const SizedBox(width: 12),
        SizedBox(
          // .memberStatus { width: 64px; 右对齐 }（CSS:248-258）。
          width: 64,
          child: Text(
            workflowStatusLabel(member.status, t),
            style: _textStyle(
              size: m.secondarySize(13),
              line: m.secondaryLine(20),
              color: pal.labelSecondary,
            ),
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );

    if (!navigable) {
      // 不可跳转时是普通行（原版 TSX:264-266 的 div 分支）。
      return SizedBox(
        height: m.line(24), // min-height: 24px + delta（CSS:172）
        child: content,
      );
    }

    // 可跳转时整行是按钮（原版 TSX:267-289）：点击打开成员子会话。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onOpenMember == null ? null : () => onOpenMember!(member, mode!),
      child: Semantics(
        button: true,
        label: t.memberOpen(name), // aria-label = t('member.open', { name })
        child: SizedBox(
          height: m.line(24),
          child: content,
        ),
      ),
    );
  }
}

/// 运行行尾部的「状态点 + 状态文案」（原版 .statusTail，CSS:58-70）。
class _StatusTail extends StatelessWidget {
  const _StatusTail({
    required this.status,
    required this.t,
    required this.pal,
  });

  final WorkflowRunStatus status;
  final WorkflowRunStrings t;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      // height: 20px; gap: 4px（CSS:61-63）。
      height: 20,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          TeamStateDot(state: workflowDotState(status), pal: pal),
          const SizedBox(width: 4),
          Text(
            workflowStatusLabel(status, t),
            style: const TextStyle(
              // font-size: 11px; font-weight: 510; line-height: 16px（CSS:65-67）。
              // 11px 是固定值，不骑字号轴（原版这条没有 var()）。
              fontSize: 11,
              height: 16 / 11,
              fontWeight: FontWeight.w500,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

/// 行内分隔点（原版 .separator，CSS:136-143）：2x2 圆点，label-tertiary。
class _SeparatorDot extends StatelessWidget {
  const _SeparatorDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: 2,
        height: 2,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}

/// 共享展开行：DisclosureRow 的 Flutter 版，尺寸对齐
/// ui-primitives/src/DisclosureRow.tsx:86-124 与 DisclosureRow.module.css:9-115。
///
/// 只实现本文件用到的形态：expandOnRowClick / keepContentWhenOpen /
/// previewChevron=false（WorkflowRunPanel.tsx:216-241 的 StatusDisclosure 就这么传）。
class _Disclosure extends StatelessWidget {
  const _Disclosure({
    required this.pal,
    required this.m,
    required this.open,
    required this.onToggle,
    required this.height,
    required this.horizontalPadding,
    required this.background,
    required this.titleMaxWidth,
    required this.title,
    required this.titleStyle,
    required this.collapsed,
    required this.content,
  });

  final DshPalette pal;
  final ChatMetrics m;
  final bool open;
  final VoidCallback onToggle;

  /// 行高：两个调用点都是 32px（CSS:13、:79）。
  final double height;

  /// 水平内边距：运行行 8（CSS:14），阶段行 0。
  final double horizontalPadding;

  /// 底色：运行行 bg-module-platform（CSS:16），阶段行透明。
  final Color? background;

  final double titleMaxWidth;
  final String title;
  final TextStyle titleStyle;

  /// 折叠时（以及 keepContentWhenOpen 打开时）右侧的内容。
  final List<Widget> collapsed;

  /// 展开体；open 为 false 时不构造（原版 {open && children}，TSX:121）。
  final Widget content;

  @override
  Widget build(BuildContext context) {
    final double leadingBox = m.size(16); // calc(16px + delta)（CSS:55-56）
    final double glyph = m.size(14); // calc(14px + delta)（CSS:72-73）
    // 展开时换成上箭头（DisclosureRow.tsx:82-84）；折叠时是右箭头
    // （WorkflowRunPanel 传 IconChevronRightOutlineRegular，TSX:217、:313）。
    final Widget leadingGlyph = open
        ? DshIcon(
            path: DshIcons.chevronUp,
            viewBox: DshIcons.chevronUpVb,
            size: glyph,
            // .row 的 color 是 label-tertiary（CSS:38）。
            color: pal.labelTertiary,
          )
        : DshIcon(
            path: _chevronRight,
            viewBox: _chevronRightVb,
            size: glyph,
            color: pal.labelTertiary,
          );

    final List<Widget> headerChildren = <Widget>[
      // .leading { margin-right: 6px }（CSS:60），再叠行的 gap 6（CSS:11）。
      Padding(
        padding: const EdgeInsets.only(right: 6),
        child: SizedBox(
          width: leadingBox,
          height: leadingBox,
          child: Center(child: leadingGlyph),
        ),
      ),
      const SizedBox(width: 6),
      // TextShimmer 的 content：display:flex + headerContentLayout 的 gap 6
      // （TextShimmer.module.css:11-15 与 WorkflowRunPanel.module.css:278-280）。
      Expanded(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: titleMaxWidth),
              child: Text(
                title,
                style: titleStyle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            for (int i = 0; i < collapsed.length; i += 1) ...<Widget>[
              const SizedBox(width: 6),
              collapsed[i],
            ],
          ],
        ),
      ),
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onToggle,
          child: Container(
            height: height,
            padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
            decoration: background == null
                ? null
                : BoxDecoration(
                    color: background,
                    // border-radius: var(--dsw-radius-md) = 12（CSS:15）。
                    borderRadius: BorderRadius.circular(DshRadius.md),
                  ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: headerChildren,
            ),
          ),
        ),
        if (open) content,
      ],
    );
  }
}


/// chevron-right-outline 的几何（ui-primitives/src/icons/artwork.ts:40 原文）：
/// viewBox "1 1 14 14"，d = "M6 12L9.29289 8.70711C9.68342 8.31658
/// 9.68342 7.68342 9.29289 7.29289L6 4"。
///
/// 为什么要在这里定义：lib/dsh/icons.dart 目前只搬了 chevron-down / chevron-up，
/// 而原版这个面板折叠态用的是**右**箭头（WorkflowRunPanel.tsx:217、:313 传
/// IconChevronRightOutlineRegular）。icons.dart 不归本作业独占，不能改它，
/// 所以几何就地照原版 artwork.ts 抄一份；后续可提升进 icons.dart。
final Path _chevronRight = Path()
  ..moveTo(6, 12)
  ..lineTo(9.29289, 8.70711)
  ..cubicTo(9.68342, 8.31658, 9.68342, 7.68342, 9.29289, 7.29289)
  ..lineTo(6, 4);

/// chevron-right-outline 的 viewBox（artwork.ts:40）。
const List<double> _chevronRightVb = <double>[1, 1, 14, 14];

/// 按原版 CSS 的 font-size / line-height 造一条样式（都是算好的 px）。
TextStyle _textStyle({
  required double size,
  required double line,
  Color? color,
  FontWeight weight = FontWeight.w400,
}) =>
    TextStyle(
      fontSize: size,
      height: line / size,
      fontWeight: weight,
      color: color,
    );
