/// 过程组与整轮过程控件的**实数**（批次 W1Chat）。
///
/// 本文件只补 [process_groups.dart] / [turn_process.dart] 里已有的纯数据之外、
/// 渲染层真正要用的那几件：展示策略、组的已结束摘要开关、整轮控件的开合判据。
///
/// 原版依据（逐条照抄）：
///   * `dsh-client-ui-chat/src/client/chat/TurnProcessNodeView.tsx:14,18-19,45-50`
///     —— 整轮控件 `open = !turnProcess.foldable || turnProcess.open`、
///     `turn?.status !== 'closed'` 整行不画、`disabled={!canCollapse}`；
///   * `TurnProcessNodeView.tsx:19` ——
///     `canCollapse = turnProcess.foldable && turnProcess.hasContent && !turnProcessAlwaysOpen(node)`；
///   * `dsh-client-ui-chat/src/client/chat/ChatNodeSeat.tsx:63-66,99-108` ——
///     整轮开合默认值、`foldable`、`hasContent`；
///   * `dsh-client-ui-chat/src/client/presentation-policy.ts:25-54` —— 四档展示模式的
///     `foldCompletedTurns` / `stepGrouping` / `liveProcessDetail`；
///   * `dsh-client-ui-chat/src/client/chat/ChatGroupSeat.tsx:110-114` —— 组关闭后
///     标题换成完成摘要、且不再带详情。
library;

import 'models.dart' show ChatRow;
import 'process_groups.dart';
import 'turn_process.dart';

/// 工作步骤展示档位（原版 `TranscriptViewMode`，`chat-settings.ts:36`）。
///
/// 内核设置字段是 `ui-chat.transcriptView`（原版 `TRANSCRIPT_VIEW_FIELD`，
/// `chat-settings.ts:9`）；未保存时原版默认 `detailed`（`chat-settings.ts:56`）。
enum TranscriptViewMode {
  compact,
  standard,
  detailed,
  verbose;

  /// 原版 `chat-settings.ts:45,48` 的两个旧值（`normal` / `expanded`）
  /// 一律按 `detailed` 读，且**不回写**（`:42-49`「never offered as a choice
  /// and never written back」）。
  static TranscriptViewMode fromSetting(Object? value) {
    switch (value) {
      case 'compact':
        return TranscriptViewMode.compact;
      case 'standard':
        return TranscriptViewMode.standard;
      case 'verbose':
        return TranscriptViewMode.verbose;
      default:
        return TranscriptViewMode.detailed;
    }
  }
}

/// 收起时机（原版 `CollapseTiming`，`chat-settings.ts:14-21`）。
enum CollapseTiming {
  /// 回答结束后（默认值 `DEFAULT_COLLAPSE_TIMING`，`chat-settings.ts:21`）。
  completion,

  /// 下次有新消息时（`chat-settings.ts:15` 的 `'next-input'`）。
  nextInput;

  static CollapseTiming fromSetting(Object? value) =>
      value == 'next-input' ? CollapseTiming.nextInput : CollapseTiming.completion;
}

/// 收起后显示的回复（原版 `FoldedReplies`，`chat-settings.ts:23-33`）。
enum FoldedReplies {
  /// 全部回复（默认值 `DEFAULT_FOLDED_REPLIES`，`chat-settings.ts:33`）。
  all,

  /// 仅最终回答。
  finalAnswer;

  static FoldedReplies fromSetting(Object? value) =>
      value == 'final' ? FoldedReplies.finalAnswer : FoldedReplies.all;
}

/// 一档展示模式的固定能力（原版 `presentation-policy.ts:25-54` 的四张表）。
class PresentationPolicy {
  const PresentationPolicy({
    required this.mode,
    required this.foldCompletedTurns,
    required this.stepGrouping,
    required this.liveProcessDetail,
    required this.settledReasoningPreview,
    this.collapseTiming = CollapseTiming.completion,
    this.foldedReplies = FoldedReplies.all,
  });

  final TranscriptViewMode mode;

  /// 正常完成的轮次是否把过程行折进整轮控件（`:16`）。
  final bool foldCompletedTurns;

  /// `collapsed`（所有轮）/ `history`（只历史轮）/ `none`（不分档）。
  final String stepGrouping;

  /// 组标题里是否带运行中详情（`:20`）。
  final bool liveProcessDetail;

  /// 落定的思考行是否在标题旁预览首行（`:22`）。
  final bool settledReasoningPreview;

  final CollapseTiming collapseTiming;

  final FoldedReplies foldedReplies;

  PresentationPolicy copyWith({
    CollapseTiming? collapseTiming,
    FoldedReplies? foldedReplies,
  }) => PresentationPolicy(
    mode: mode,
    foldCompletedTurns: foldCompletedTurns,
    stepGrouping: stepGrouping,
    liveProcessDetail: liveProcessDetail,
    settledReasoningPreview: settledReasoningPreview,
    collapseTiming: collapseTiming ?? this.collapseTiming,
    foldedReplies: foldedReplies ?? this.foldedReplies,
  );

  /// 原版 `presentation-policy.ts:56-71,80-86` 的解析结果。
  static PresentationPolicy forMode(
    TranscriptViewMode mode, {
    CollapseTiming collapseTiming = CollapseTiming.completion,
    FoldedReplies foldedReplies = FoldedReplies.all,
  }) {
    final bool fold;
    final String grouping;
    final bool live;
    final bool preview;
    switch (mode) {
      case TranscriptViewMode.compact:
        fold = true;
        grouping = 'collapsed';
        live = false;
        preview = false;
      case TranscriptViewMode.standard:
        fold = true;
        grouping = 'collapsed';
        live = true;
        preview = true;
      case TranscriptViewMode.detailed:
        fold = true;
        grouping = 'history';
        live = true;
        preview = true;
      case TranscriptViewMode.verbose:
        fold = false;
        grouping = 'none';
        live = false;
        preview = true;
    }
    return PresentationPolicy(
      mode: mode,
      foldCompletedTurns: fold,
      stepGrouping: grouping,
      liveProcessDetail: live,
      settledReasoningPreview: preview,
      collapseTiming: collapseTiming,
      foldedReplies: foldedReplies,
    );
  }
}

/// 与 [buildProcessGroups] 同名单的产物：根引用 + 组快照（批次 W1Chat）。
///
/// [buildProcessGroups] 只回根引用（`ProcessRoot`），组快照（`summary` / `closed` /
/// `members`）被留在它内部的 `groups` 表里，调用方拿不到 —— 而组头文案
/// （`processGroupTitle`）恰恰只吃快照。原版这边是同一份东西：
/// `process-groups.ts:94-96` 的 `snapshots()` 与 `:120-143` 的 `rebuild` 产出
/// `RenderEntry` + `GroupSnapshot` 两路。本函数按完全相同的规则重建两路，
/// 不改 `process_groups.dart`（该文件已有既存调用方）。
///
/// 规则逐条照抄 `process-groups.ts:120-171`：
///   1. 行在 `process` 或更外层（[isProcessMember] 为假）→ flush 组并输出独立根；
///   2. 其余行进当前组；组键 `['process', first.key, first.groupPart ?? null]`（`:133`）；
///   3. 只有存在成员才建组（README.zh.md:219「仅含元数据的轮次不会产生空组」）；
///   4. 组的 `closed` = 该轮已结束（`:104,138`）；closed 组清空
///      `running` / `runningDetail` / `preparing`（`:71`）。
ProcessGroupsScan scanProcessGroups(
  List<ChatRow> rows, {
  required bool Function(String turnId) turnClosed,
}) {
  final List<ProcessRoot> roots = <ProcessRoot>[];
  final Map<String, ProcessGroup> groups = <String, ProcessGroup>{};
  List<ChatRow> pending = <ChatRow>[];
  String pendingTurn = '';

  void flush() {
    if (pending.isEmpty) return;
    final String key = _groupKeyOf(pending.first);
    final bool closed = turnClosed(pendingTurn);
    final ProcessActivitySummary raw = summarizeProcess(pending);
    final ProcessActivitySummary summary = ProcessActivitySummary(
      counts: raw.counts,
      running: closed ? null : raw.running,
      runningDetail: closed ? '' : raw.runningDetail,
      preparing: closed ? false : raw.preparing,
    );
    groups[key] = ProcessGroup(
      key: key,
      turn: pendingTurn,
      members: pending.map((ChatRow r) => r.id).toList(growable: false),
      summary: summary,
      closed: closed,
    );
    roots.add(ProcessGroupRoot(key));
    pending = <ChatRow>[];
  }

  for (final ChatRow row in rows) {
    if (pending.isNotEmpty && row.turnId != pendingTurn) flush();
    if (pending.isEmpty) pendingTurn = row.turnId;
    if (!isProcessMember(row.kind)) {
      flush();
      roots.add(ProcessNodeRoot(row.id));
      continue;
    }
    pending.add(row);
  }
  flush();
  return ProcessGroupsScan(roots: roots, groups: groups);
}

/// [scanProcessGroups] 的两路结果（原版 `rebuild` 的 `upserts` + `roots`）。
class ProcessGroupsScan {
  const ProcessGroupsScan({required this.roots, required this.groups});

  /// 渲染根：组或独立行（原版 `RenderEntry[]`）。
  final List<ProcessRoot> roots;

  /// 组快照表，键是组键（原版 `GroupSnapshot<ProcessGroupData>`）。
  final Map<String, ProcessGroup> groups;
}

/// 组键：`JSON.stringify(['process', first.key, first.groupPart ?? null])`
/// （`process-groups.ts:133`；手机端 groupPart 恒为 null，见 `process_groups.dart:698-704`）。
String _groupKeyOf(ChatRow first) {
  final String escaped = first.id.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
  return '["process","$escaped",null]';
}

/// 组的标题（原版 `ChatGroupSeat.tsx:110-114`）。
///
/// 原版是一个三元：`data.closed ? processTitle(...) : live.preparing ? prepare.* : stepProcess.*`；
/// 详情只在「未关闭且 detailed」时追加（`:103` 的 `data?.closed === false && policy.liveProcessDetail`）。
/// 手机的等价判据是 [ProcessGroup.closed]（由 `buildProcessGroups` 按轮次是否
/// 结束给出，对应 `process-groups.ts:104,138`）。
String processGroupTitle({
  required ProcessActivitySummary summary,
  required bool closed,
  bool includeDetail = false,
}) {
  if (closed) return processTitle(summary);
  final label = processLiveLabel(summary);
  if (!includeDetail) return label;
  final detail = summary.runningDetail;
  return detail.isEmpty ? label : label + kTurnProcessSeparator + detail;
}

/// 整轮控件的开合事实（原版 `ChatNodeSeat.tsx:63-66` + `TurnProcessNodeView.tsx:14,18-19`）。
class TurnProcessSeat {
  const TurnProcessSeat({
    required this.foldable,
    required this.hasContent,
    required this.open,
    required this.renderable,
    required this.canCollapse,
    required this.effectiveOpen,
  });

  final bool foldable;
  final bool hasContent;

  /// 读者选择 / 默认值算出的开合（原版 `processOpen`，`ChatNodeSeat.tsx:66`）。
  final bool open;

  /// 行是否绘制（`TurnProcessNodeView.tsx:18`：轮未结束则整行 null）。
  final bool renderable;

  /// 是否可点（`:19` 的 canCollapse；`:45` 的 `disabled={!canCollapse}`）。
  final bool canCollapse;

  /// 实际展开态（`:14` 的 `open = !turnProcess.foldable || turnProcess.open`）。
  final bool effectiveOpen;
}

/// 由「本轮是否已结束 + 过程行数 + 读者选择 + 展示策略」算出整轮控件。
TurnProcessSeat turnProcessSeat({
  required int memberCount,
  required TurnProcessInfo info,
  required PresentationPolicy policy,
  required bool? storedOpen,
}) {
  final closed = !info.open;
  final foldable = closed && memberCount > 0;
  // 原版 `ChatNodeSeat.tsx:106-108` 的 hasContent 在两种 foldedReplies 下分别看
  // hasNonReplyProcess / hasExternalProcess；本端 assistant 回复行被
  // `isProcessMember` 排除在组外，只要组里有成员就成立。
  final hasContent = foldable;
  // `ChatNodeSeat.tsx:63-65`：alwaysOpen = liveProcess || interleavedInput || turnProcessAlwaysOpen。
  final alwaysOpen = info.open || turnProcessAlwaysOpen(info);
  // `stores.ts:36-44`：没有已存选择时用 defaultOpen。手机端两种收起时机都从
  // 「收起」开始（详见 _defaultTurnProcessOpen）。
  final open = alwaysOpen || (storedOpen ?? _defaultTurnProcessOpen());
  final canCollapse = foldable && hasContent && !turnProcessAlwaysOpen(info);
  return TurnProcessSeat(
    foldable: foldable,
    hasContent: hasContent,
    open: open,
    renderable: closed,
    canCollapse: canCollapse,
    effectiveOpen: !foldable || open,
  );
}

/// 未保存读者选择时的默认开合（原版 `stores.ts:36-44` 的 `defaultOpen`）。
///
/// 原版把 `deferCollapse`（`ChatGroupSeat.tsx:141,166`：`collapseTiming === 'next-input'`
/// 且该行是底部轮）传给 `turnProcessOpen(state, spec, deferCollapse)`。手机端
/// 读不到「是不是底部轮」的滚动事实，也不引入原版那套滚动跟随，所以两种
/// 收起时机都按「收起」起步；开合仍可由读者点标题翻转（`stores.ts:54-59`）。
bool _defaultTurnProcessOpen() => false;

/// 过程组渲染用的行（批次 W1Chat）。
///
/// 原版 `ChatGroupSeat.tsx:199-205` 的 `data-step-process-body` 里是组成员行；
/// 组的闭合状态由 `buildProcessGroups` 给出。手机端的一次渲染只需要
/// 「组头 + 组体」两段，所以把两者放进同一个值对象里。
class ProcessGroupRendered {
  const ProcessGroupRendered({
    required this.group,
    required this.rows,
  });

  final ProcessGroup group;

  /// 组成员行（按 `group.members` 的顺序计数，不重排）。
  final List<ChatRow> rows;
}
