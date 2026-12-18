/// 整轮过程控件（原版 `turn-process` 节点）的**纯数据**与文案口径。
///
/// 原版依据（逐条照抄，不自创）：
///   * `dsh-client-ui-chat/src/client/conversation-nodes/turn-process.ts:318-341`
///     —— 控制节点锚在 `controlAnchorSeq + CHAT_SYNTHETIC_SEQ_OFFSETS.processControl`
///     （`ui-chat/src/client/common.ts:18` 的 `processControl = -0.1`，即紧贴该轮**首个过程证据之前**），
///     `groupTree: 'turn'`（`:339`）；
///   * `dsh-client-ui-chat/src/client/chat/TurnProcessNodeView.tsx:19-33`
///     —— 收起资格 `canCollapse = foldable && hasContent && !turnProcessAlwaysOpen(node)`；
///     `turn?.status !== 'closed'` 时整行**返回 null**（`:18`），所以运行中的轮次
///     根本不显示这一行；
///   * `dsh-client-ui-chat/src/client/contract/turn-process.ts:53-58`
///     —— `turnProcessAlwaysOpen`：`status === 'open'` 或 end.reason.kind 属于
///     `aborted / interrupted / error` 时一律不可折；
///   * `ui-chat/src/client/TurnProcessNodeView.tsx:20-30` —— 文案选择与时长口径；
///   * `dsh-client-ui-chat/src/client/chat/message-chrome.ts:47-64`
///     —— `formatRunDuration`（数字 + duration 单位）；
///   * `dsh-client-ui-chat/src/client/locale.ts:71-73,171,172,203-205`
///     —— 中文文案与单位逐字照抄。
///
/// 时长口径（原版 `:22-25`）：`Math.max(1000, end.time - start.time)`；
/// stopped（`aborted` / `interrupted`）与 `error` 一律**不显示时长**
/// （`:24` 的 `: duration` 三元），只留状态文案。
library;

/// 一轮的过程事实（原版 `TurnProcessSpec`，`contract/turn-process.ts:4-18`）。
///
/// 只保留手机端能确定的字段：手机内核不发 `assistant/live-chunk` 的
/// `block-start/end`（原版 `answerAnchorSeq` / `inlineReasoning` 依赖它），
/// 所以答案边界由 UI 侧按行判断（见 `chat_page.dart` 的收尾行判据），这里不重复存。
class TurnProcessInfo {
  const TurnProcessInfo({
    this.turnNumber,
    this.startedAtMs,
    this.endedAtMs,
    this.endReasonKind = '',
    this.messageCount = 0,
    this.toolCallCount = 0,
    this.subagentCount = 0,
  });

  /// 内核日志里的轮号（`turn/start` 的 `data.turn`）。
  final int? turnNumber;

  /// `turn/start` 事件的 `time`（epoch ms）。原版取 `turn.start.time`
  /// （`ui-chat/src/client/TurnProcessNodeView.tsx:22-23`）。
  final int? startedAtMs;

  /// `turn/end` 事件的 `time`（epoch ms）；null 表示本轮还没结束。
  final int? endedAtMs;

  /// `turn/end` 的 `data.reason.kind`（`completed` / `aborted` /
  /// `interrupted` / `error` / `max-tokens` / …）。
  final String endReasonKind;

  /// 本轮「带回复内容的已落定 assistant 消息」条数
  /// （原版 `messageCount`，`ui-chat/src/client/turn-process.ts:212-218`：只看 append 来源且
  /// `hasAssistantReplyContent` 的消息）。
  final int messageCount;

  /// 本轮非子智能体派发的工具调用数（`ui-chat/src/client/turn-process.ts:219-226`）。
  final int toolCallCount;

  /// 本轮派发子智能体的工具调用数（`isSubagentDelegationTool`，
  /// `contract/turn-process.ts:44-46`）。
  final int subagentCount;

  /// 本轮是否还没结束（原版 `turn.status === 'open'`）。
  bool get open => endedAtMs == null;

  /// 是否被中止（用户取消 / 父级取消 / 进程中断）。
  ///
  /// 1.9.32：引擎在「点停止」后发的 `turn/end` 是 `{"kind":"cancelled"}`
  /// （AgentLoop 的 EndTurnCancelled，与 `turn_failure.dart` 认的同一套原因），
  /// 早先这里漏了 `cancelled`，于是轮末摘要仍显示「已完成，用时 N」而不是「已停止」。
  bool get stopped =>
      endReasonKind == 'aborted' ||
      endReasonKind == 'interrupted' ||
      endReasonKind == 'cancelled';

  /// 是否以错误收尾。
  bool get failed => endReasonKind == 'error';

  /// 本轮耗时（原版 `Math.max(1000, end.time - start.time)`）；缺任一端为 null。
  int? get elapsedMs {
    final start = startedAtMs;
    final end = endedAtMs;
    if (start == null || end == null) return null;
    final delta = end - start;
    return delta < 1000 ? 1000 : delta;
  }

  TurnProcessInfo copyWith({
    int? turnNumber,
    int? startedAtMs,
    int? endedAtMs,
    String? endReasonKind,
    int? messageCount,
    int? toolCallCount,
    int? subagentCount,
  }) {
    return TurnProcessInfo(
      turnNumber: turnNumber ?? this.turnNumber,
      startedAtMs: startedAtMs ?? this.startedAtMs,
      endedAtMs: endedAtMs ?? this.endedAtMs,
      endReasonKind: endReasonKind ?? this.endReasonKind,
      messageCount: messageCount ?? this.messageCount,
      toolCallCount: toolCallCount ?? this.toolCallCount,
      subagentCount: subagentCount ?? this.subagentCount,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is TurnProcessInfo &&
      other.turnNumber == turnNumber &&
      other.startedAtMs == startedAtMs &&
      other.endedAtMs == endedAtMs &&
      other.endReasonKind == endReasonKind &&
      other.messageCount == messageCount &&
      other.toolCallCount == toolCallCount &&
      other.subagentCount == subagentCount;

  @override
  int get hashCode => Object.hash(
        turnNumber,
        startedAtMs,
        endedAtMs,
        endReasonKind,
        messageCount,
        toolCallCount,
        subagentCount,
      );
}

/// 子智能体派发工具名判据（原版 `isSubagentDelegationTool`，
/// `contract/turn-process.ts:44-46`：`name === 'subagent' || name.startsWith('subagent_')`）。
bool isSubagentDelegationTool(String name) =>
    name == 'subagent' || name.startsWith('subagent_');

/// 整轮控件是否一律不可折（原版 `turnProcessAlwaysOpen`，`contract/turn-process.ts:53-58`）。
///
/// 原版判据是 `location.turn.status === 'open' || reason 属于 aborted/interrupted/error`；
/// 手机端 `status` 等价于 [TurnProcessInfo.open]，reason 取自 `endReasonKind`。
bool turnProcessAlwaysOpen(TurnProcessInfo info) =>
    info.open || info.stopped || info.failed;

/// 整轮控件的文案（原版 `ui-chat/src/client/TurnProcessNodeView.tsx:26-33`）。
///
/// 选择顺序与原版严格一致：
///   1. stopped（`aborted` / `interrupted`）→ `message.stopped`「已停止」；
///   2. `error` → `message.turnProcess.failed`「处理失败」；
///   3. 缺时长 → `message.turnProcess.worked`「已完成」；
///   4. 否则 `message.turnProcess.took`「已完成，用时 」+ 时长。
///
/// 注意「已完成，用时 」本身**带尾随空格**（locale.ts:72 逐字），时长由
/// [formatRunDurationMs] 拼在后面（与 `RunningStatus` 的 `chat.deepDivingFor`
/// 同一口径：`formatRunDuration(...).map(part => part.text).join('')`）。
String turnProcessLabel(TurnProcessInfo info) {
  if (info.stopped) return kTurnProcessStopped;
  if (info.failed) return kTurnProcessFailed;
  final elapsed = info.elapsedMs;
  if (elapsed == null) return kTurnProcessWorked;
  return '$kTurnProcessTook${formatRunDurationMs(elapsed)}';
}

/// `message.turnProcess.worked`（locale.ts:71，中文值逐字照抄）。
const String kTurnProcessWorked = '已完成';

/// `message.turnProcess.took`（locale.ts:72，中文值逐字照抄，**含尾随空格**）。
const String kTurnProcessTook = '已完成，用时 ';

/// `message.turnProcess.failed`（locale.ts:73，中文值逐字照抄）。
const String kTurnProcessFailed = '处理失败';

/// `message.stopped`（locale.ts:172，中文值逐字照抄）。
const String kTurnProcessStopped = '已停止';

/// `duration.secondUnit` / `minuteUnit` / `hourUnit`（locale.ts:203-205，逐字照抄）。
const String kDurationSecondUnit = '秒';
const String kDurationMinuteUnit = '分';
const String kDurationHourUnit = '小时';

/// 时长文本，逐字照搬原版 `formatRunDuration`
/// （ui-chat/src/client/chat/message-chrome.ts:54-64）。
///
/// 与原版 ui-chat/src/client/chat/RunningStatus.tsx:33-35 的拼法一致：把每个 part 的 text 直接
/// `join('')`，不插额外分隔。
///   * 负数先夹到 0，小数部分向下取整
///     （原版 `message-chrome.ts:55` 的 `Math.max(0, Math.floor(ms / 1000))`）；
///   * 满 60 分钟才出现「时」，此时**分钟位照样输出**（可能是 0 分，
///     原版 `message-chrome.ts:61` 对 `total >= 60` 无条件 push）；
///   * 秒位永远输出（原版 `message-chrome.ts:62`）。
String formatRunDurationMs(int ms) {
  final total = ms < 0 ? 0 : ms ~/ 1000;
  final hours = total ~/ 3600;
  final minutes = (total ~/ 60) % 60;
  final seconds = total % 60;
  final out = StringBuffer();
  if (hours > 0) out.write('$hours$kDurationHourUnit');
  if (total >= 60) out.write('$minutes$kDurationMinuteUnit');
  out.write('$seconds$kDurationSecondUnit');
  return out.toString();
}