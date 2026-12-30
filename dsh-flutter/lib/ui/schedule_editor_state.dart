/// 任务编辑表单的纯逻辑：草稿、差异、保存态机、行文案。
///
/// 逐条照抄原版 dsh-client-ui-schedule/src/client/TaskEditorFields.tsx 与
/// TaskDetail.tsx：
///   * TaskEditorFields.tsx:24-31 —— TaskEditorDraft 的字段集（title/prompt/target/
///     sessionId/cwd + TimingDraft）；本端只保留手机端需要的那几项。
///   * TaskEditorFields.tsx:69-85 —— taskDraftIssue 的必填判定（名称/指令非空、
///     session 档必须有会话 id、名称不超过 120 字）。
///   * TaskEditorFields.tsx:88-98 —— taskDraftPatch：只有真正改动的字段进 patch，
///     未动的时间规则永不重写。
///   * TaskEditorFields.tsx:114-122 —— draftTarget：session 档只带 kind + sessionId，
///     另两档只带 kind（原版 new/new_once 的 create 由调用方决定）。
///   * TaskEditorFields.tsx:147 —— 时间行文案：每日规则写 `dailyTime + :00`，
///     其余取 `start.slice(11)`；:219 日期行写 `start.slice(0, 10)` 并把连字符换成斜杠。
///   * TaskEditorFields.tsx:222 / :233-234 —— 选定日期拼回 `date + T + clock`；
///     每日规则只留 `time.slice(0, 5)`。
///   * TaskEditorFields.tsx:177-190 —— 执行位置菜单项与切档后的 sessionId 清空。
///   * TaskDetail.tsx:204-206 —— storedDirty；:415-419 —— 放弃/保存的可点条件与文案。
/// 文案取值：task-manager-locales.ts:182-188, 202-204, 266, 271-272, 287-289, 291, 298。
library;

import 'package:material_ui/material_ui.dart';

// ------------------------------------------------------------------ 文案

/// 执行位置的三档（原版 TaskEditorDraft.target，TaskEditorFields.tsx:28）。
enum ScheduleTarget { session, newOnce, newSession }

/// 时间规则的形状（审计 round3 #91）：**显式**记录，不再靠 `dailyTime.isNotEmpty` 猜。
///
/// 原版 TimingDraft 本身就带 `frequency` 字段（TaskEditorFields.tsx:25-31 的 TimingDraft），
/// 本端早先把这一维省掉了，于是「是不是每日规则」只能从 `dailyTime` 是否为空反推：
/// 一旦 daily 任务的 `time` 缺失（内核序列化差异 / 旧数据缺字段），草稿就退化成一次性，
/// 保存后把每日循环**静默改写**成某个具体日期的单次任务。显式 kind 彻底断掉这条路。
///
/// 只区分本端表单支持的两种形状：每日（daily）与一次性（once，可带日期时间）。
enum ScheduleTimingKind {
  /// 每日规则：只关心 `dailyTime`（HH:MM）。
  daily,

  /// 一次性：关心 `start`（YYYY-MM-DDTHH:MM:SS）。
  once,
}

/// 执行位置的 wire 取值（内核 store.h:37-44 的 target_kind）。
String scheduleTargetWire(ScheduleTarget target) => switch (target) {
      ScheduleTarget.session => 'session',
      ScheduleTarget.newOnce => 'new_once',
      ScheduleTarget.newSession => 'new',
    };

/// 位置名（原版 host.currentConversation / host.targetNewOnce / host.targetNew，
/// task-manager-locales.ts:182-184）。
String scheduleTargetLabel(ScheduleTarget target) => switch (target) {
      ScheduleTarget.session => '当前关联会话',
      ScheduleTarget.newOnce => '新建会话并复用',
      ScheduleTarget.newSession => '每次新建会话',
    };

/// 两档新会话的说明行（原版 host.targetNewOnceHelp / host.targetNewHelp，
/// task-manager-locales.ts:187-188）。
String scheduleTargetHelp(ScheduleTarget target) => switch (target) {
      ScheduleTarget.session => '',
      ScheduleTarget.newOnce => '首次运行时创建，之后沿用这个会话',
      ScheduleTarget.newSession => '每次运行都创建独立会话',
    };

const String kScheduleUnsavedText = '有未保存的修改'; // rule.unsaved（:287）
const String kScheduleCancelText = '放弃'; // rule.cancel（:298）
const String kScheduleSaveText = '保存修改'; // rule.save（:288）
const String kScheduleSavingText = '保存中…'; // rule.saving（:289）
const String kScheduleSaveFailedText = '无法保存，已保留修改，请重试'; // host.saveError（:202）
const String kScheduleConflictText =
    '任务已在其他位置更新。可保留修改并复核最新值，或放弃更改。'; // host.conflict（:203）
const String kScheduleReapplyText = '保留修改并复核'; // host.reapply（:204）
const String kScheduleMissingText = '任务已不可用，可能已被删除'; // detail.missing（:266）
const String kScheduleInvalidTitleText = '请输入1至120个字符的任务名称'; // rule.invalidTitle（:291）
const String kScheduleTargetRowLabel = '执行位置'; // host.target（:182）
const String kScheduleDateRowLabel = '日期'; // timing.date（:271）
const String kScheduleTimeRowLabel = '时间'; // timing.time（:272）

// ------------------------------------------------------------------ 草稿

/// 表单值（原版 TaskEditorFields.tsx:25-31 的 TaskEditorDraft 的手机端子集）。
@immutable
class ScheduleEditorDraft {
  const ScheduleEditorDraft({
    this.title = '',
    this.prompt = '',
    this.target = ScheduleTarget.newOnce,
    this.sessionId = '',
    this.start = '',
    this.dailyTime = '',
    this.kind = ScheduleTimingKind.once,
  });

  final String title;
  final String prompt;
  final ScheduleTarget target;

  /// 仅 session 档使用；new/new_once 恒空（原版 :186 切档时清空）。
  final String sessionId;

  /// 暂存的日期时间，形如 YYYY-MM-DDTHH:MM:SS（原版 draft.start）。
  final String start;

  /// 每日规则的 HH:MM（原版 draft.dailyTime）。
  final String dailyTime;

  /// 规则形状（审计 round3 #91）。**分支一律看它**，不看 `dailyTime` 空不空。
  final ScheduleTimingKind kind;

  ScheduleEditorDraft copyWith({
    String? title,
    String? prompt,
    ScheduleTarget? target,
    String? sessionId,
    String? start,
    String? dailyTime,
    ScheduleTimingKind? kind,
  }) {
    return ScheduleEditorDraft(
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      target: target ?? this.target,
      sessionId: sessionId ?? this.sessionId,
      start: start ?? this.start,
      dailyTime: dailyTime ?? this.dailyTime,
      kind: kind ?? this.kind,
    );
  }
}

// ------------------------------------------------------------------ 判定

/// 与已保存基线相比改了哪些字段（原版 taskDraftPatch，TaskEditorFields.tsx:88-98）。
///
/// 只有真正改动的字段进 patch —— 未动的时间规则永不重写（同文件 :87 的注释）；
/// 时间没改就不带 timing（同 :90-95：timingChanged 才带）。
Map<String, Object?> scheduleDraftPatch(
  ScheduleEditorDraft draft,
  ScheduleEditorDraft seed,
) {
  final Map<String, Object?> patch = <String, Object?>{};
  final String title = draft.title.trim();
  final String prompt = draft.prompt.trim();
  if (title != seed.title.trim()) patch['title'] = title;
  if (prompt != seed.prompt.trim()) patch['prompt'] = prompt;
  if (draft.start != seed.start ||
      draft.dailyTime != seed.dailyTime ||
      draft.kind != seed.kind) {
    // timing 不成形时**不下发**（scheduleDraftIssue 已让保存按钮不可点；这里再挡一次，
    // 免得有别的调用方把 null 写进 patch 变成「timing: null」）。
    final Map<String, Object?>? timing = scheduleTimingOf(draft);
    if (timing != null) patch['timing'] = timing;
  }
  if (draft.target != seed.target || draft.sessionId != seed.sessionId) {
    patch['target'] = scheduleTargetRequest(draft);
  }
  return patch;
}

/// 是否还有未保存的改动（原版 TaskDetail.tsx:204-206 的 storedDirty）。
bool scheduleDraftDirty(ScheduleEditorDraft draft, ScheduleEditorDraft seed) =>
    scheduleDraftPatch(draft, seed).isNotEmpty;

/// 保存按钮是否可点（原版 TaskDetail.tsx:417-418：busy / !dirty / !valid / 冲突
/// / executionActive / !authoritative 任一成立就不可点）。
bool scheduleCanSave({
  required bool dirty,
  required bool valid,
  required bool busy,
  required bool conflict,
  required bool executionActive,
  required bool authoritative,
}) =>
    dirty && valid && !busy && !conflict && !executionActive && authoritative;

/// 放弃是否可点（原版 TaskDetail.tsx:415-416：nativeHold，或已保存且无失败）。
bool scheduleCanDiscard({
  required bool dirty,
  required bool busy,
  required bool hasFailure,
}) => !busy && (dirty || hasFailure);

/// 保存按钮上的字（原版 TaskDetail.tsx:419）。
String scheduleSaveButtonText({required bool saving}) =>
    saving ? kScheduleSavingText : kScheduleSaveText;

/// 底栏左端的提示（原版 TaskDetail.tsx:414：dirty ? rule.unsaved : 空）。
String scheduleSaveNotice({required bool dirty}) =>
    dirty ? kScheduleUnsavedText : '';

/// 任务名长度是否合规（原版 taskDraftIssue，TaskEditorFields.tsx:70：trim 后 > 120）。
bool scheduleTitleTooLong(String title) => title.trim().length > 120;

/// 表单是否可以整体保存（原版 taskDraftIssue:69-85 里手机端能判的部分）：
///   * 名称、指令 trim 后不能为空；session 档必须有会话 id（:69）；
///   * 名称不超过 120 字（:70）；
///   * **时间必须成形**（审计 round3 #90 / #91）：每日档要 `HH:MM`，一次性档要能
///     解析成真实时刻。
///
/// 最后一条是本端新增的：原版 timing 由 TimingDraft 的类型系统保证成形，本端早先
/// 用字符串暂存又完全不校验，于是「日期被清空/写坏」的表单看起来可保存，保存后
/// 却被 `scheduleTimingOf` 兜底成 `after_seconds: 0`（立刻执行）。这里把同一份
/// 判定前置到「能不能点保存」，见 [scheduleTimingOf] 的 null 语义。
String? scheduleDraftIssue(ScheduleEditorDraft draft) {
  if (draft.title.trim().isEmpty ||
      draft.prompt.trim().isEmpty ||
      (draft.target == ScheduleTarget.session && draft.sessionId.isEmpty)) {
    return 'incomplete';
  }
  if (scheduleTitleTooLong(draft.title)) return 'invalidTitle';
  // 时间不成形 -> 与「必填没填」同一档：不允许保存。
  if (scheduleTimingOf(draft) == null) {
    return draft.kind == ScheduleTimingKind.daily ? 'invalidTime' : 'invalidStart';
  }
  return null;
}

/// session 档的 wire target（原版 draftTarget，TaskEditorFields.tsx:114-122）。
Map<String, Object?> scheduleTargetRequest(ScheduleEditorDraft draft) {
  if (draft.target == ScheduleTarget.session) {
    return <String, Object?>{'kind': 'session', 'sessionId': draft.sessionId};
  }
  return <String, Object?>{'kind': scheduleTargetWire(draft.target)};
}

/// 表单的 timing（只取内核 store.h:30-36 支持的五种之一：这里只处理 once/daily）。
///
/// **分支看显式的 [ScheduleEditorDraft.kind]，不看 `dailyTime` 空不空**（审计 #91）。
///
/// @returns 成形的 timing；输入不成形时返回 **null**。
///   * 一次性档 `start` 解析不出真实时刻 -> null（审计 #90）。早先这里兜底成
///     `{'kind': 'after', 'after_seconds': 0}`，等于把「日期坏了」静默改写成「立刻
///     执行」—— 一个不该现在跑的任务会当场触发。宁可让调用方看到 null。
///   * 每日档 `dailyTime` 不是 `HH:MM` -> null（审计 #91）。早先这里按
///     `dailyTime.isNotEmpty` 判分支，daily 任务的 time 一空就落入一次性分支，把每日
///     循环改写成单次任务；现在 daily 永远走 daily 分支，缺时间就是 null。
Map<String, Object?>? scheduleTimingOf(ScheduleEditorDraft draft) {
  if (draft.kind == ScheduleTimingKind.daily) {
    final String? clock = scheduleDailyClock(draft.dailyTime);
    if (clock == null) return null;
    return <String, Object?>{'kind': 'daily', 'time': clock};
  }
  // 一次性：把 start 换算成 RFC3339 UTC（内核 store.cc:851-860 只吃 at.at）。
  final DateTime? at = DateTime.tryParse(draft.start);
  if (at == null) return null;
  return <String, Object?>{'kind': 'at', 'at': at.toUtc().toIso8601String()};
}

/// `HH:MM` 是否成形；成形时归一成 `HH:MM`（去掉可能带的 `:SS`），否则 null。
///
/// 约束与内核 store.cc 的每日规则解析一致：两位小时 00-23、两位分钟 00-59。
String? scheduleDailyClock(String dailyTime) {
  final RegExpMatch? m = RegExp(r'^(\d{2}):(\d{2})(?::\d{2})?$').firstMatch(dailyTime);
  if (m == null) return null;
  final int hour = int.parse(m.group(1)!);
  final int minute = int.parse(m.group(2)!);
  if (hour > 23 || minute > 59) return null;
  return '${m.group(1)}:${m.group(2)}';
}

/// 从库里的一条任务还原成表单（原版 timingFromRecord + taskDraft，
/// TaskEditorFields.tsx:113-181 的手机端子集）。
ScheduleEditorDraft scheduleDraftFromRecord(ScheduleRecordLike task) {
  final DateTime? at = DateTime.tryParse(task.scheduledAt);
  final String start = at == null ? '' : _localIso(at.toLocal());
  final ScheduleTarget target = switch (task.targetKind) {
    'session' => ScheduleTarget.session,
    'new' => ScheduleTarget.newSession,
    _ => ScheduleTarget.newOnce,
  };
  return ScheduleEditorDraft(
    title: task.title,
    prompt: task.prompt,
    target: target,
    sessionId: target == ScheduleTarget.session ? task.targetSessionId : '',
    start: start,
    dailyTime: task.kind == 'daily' ? (task.time ?? '') : '',
    // 审计 #91：**按记录的 kind 显式定形**，而不是等下游看 dailyTime 是否为空。
    // 这样即使 task.time 缺失，草稿仍自认是 daily，保存时不会退化成一次性任务。
    kind: task.kind == 'daily' ? ScheduleTimingKind.daily : ScheduleTimingKind.once,
  );
}

/// 还原草稿需要的最小记录形状（不反向依赖 schedule_format.dart，避免循环导入）。
@immutable
class ScheduleRecordLike {
  const ScheduleRecordLike({
    required this.kind,
    required this.title,
    required this.prompt,
    required this.scheduledAt,
    required this.targetKind,
    required this.targetSessionId,
    this.time,
  });

  final String kind;
  final String title;
  final String prompt;
  final String scheduledAt;
  final String targetKind;
  final String targetSessionId;
  final String? time;
}

String _localIso(DateTime v) =>
    '${v.year}-${_p2(v.month)}-${_p2(v.day)}'
    'T${_p2(v.hour)}:${_p2(v.minute)}:${_p2(v.second)}';

String _p2(int v) => v < 10 ? '0$v' : '$v';

/// 日期行显示的文（原版 TaskEditorFields.tsx:219：start 前 10 位，连字符换斜杠，
/// 即 YYYY/MM/DD）。
String scheduleDateRowText(String start) => start.length >= 10
    ? start.substring(0, 10).replaceAll('-', '/')
    : '';

/// 时间行显示的文（原版 TaskEditorFields.tsx:147：每日规则 dailyTime + :00，
/// 否则取 start 第 11 位起）。
///
/// 分支看 [kind]（审计 #91）：daily 即使 `dailyTime` 为空也走每日分支（显示空串，
/// 而不是偷偷换成 start 的时钟）。[kind] 缺省为 once，保持既有调用方的行为。
String scheduleTimeRowText({
  required String start,
  required String dailyTime,
  ScheduleTimingKind kind = ScheduleTimingKind.once,
}) {
  if (kind == ScheduleTimingKind.daily) {
    return dailyTime.isEmpty ? '' : '$dailyTime:00';
  }
  return start.length >= 11 ? start.substring(11) : '';
}

/// 时间行是否给秒列（原版 TaskEditorFields.tsx:232：seconds 只在非每日规则时为真）。
bool scheduleTimeRowShowsSeconds({
  required String dailyTime,
  ScheduleTimingKind kind = ScheduleTimingKind.once,
}) =>
    kind == ScheduleTimingKind.once && dailyTime.isEmpty;

/// 日期行选定后写回 start（原版 TaskEditorFields.tsx:222：date + T + clock）。
String scheduleStartAfterDatePick(
  String start,
  String date, {
  required String dailyTime,
  ScheduleTimingKind kind = ScheduleTimingKind.once,
}) {
  final String clock =
      scheduleTimeRowText(start: start, dailyTime: dailyTime, kind: kind);
  return '${date}T$clock';
}

/// 时间行选定后写回（原版 TaskEditorFields.tsx:233-234：每日规则只留前 5 位，
/// 其余把整段时钟接到 start 的日期后面）。
ScheduleEditorDraft scheduleAfterTimePick(
  ScheduleEditorDraft draft,
  String time,
) {
  // 分支看显式 kind（审计 #91）：daily 缺 time 时选完时钟仍然落在 dailyTime 上，
  // 不会因为 `dailyTime` 为空就把时钟写进 start、把规则变成一次性。
  if (draft.kind == ScheduleTimingKind.daily) {
    return draft.copyWith(
      dailyTime: time.length >= 5 ? time.substring(0, 5) : time,
    );
  }
  final String date =
      draft.start.length >= 10 ? draft.start.substring(0, 10) : '';
  return draft.copyWith(start: '${date}T$time');
}

/// 执行位置菜单项（原版 TaskEditorFields.tsx:177-190）：
/// 当前任务是会话绑定（有 currentSessionId）才列「当前关联会话」，其余两档恒列。
List<ScheduleTarget> scheduleTargetItems(String currentSessionId) =>
    <ScheduleTarget>[
      if (currentSessionId.isNotEmpty) ScheduleTarget.session,
      ScheduleTarget.newOnce,
      ScheduleTarget.newSession,
    ];

/// 切档后的草稿（原版 TaskEditorFields.tsx:184-186）：
/// 换成 session 时带上当前会话 id，换成新会话时把 sessionId 清空。
ScheduleEditorDraft scheduleAfterTargetPick(
  ScheduleEditorDraft draft,
  ScheduleTarget next, {
  required String currentSessionId,
}) {
  return draft.copyWith(
    target: next,
    sessionId: next == ScheduleTarget.session ? currentSessionId : '',
  );
}

// ------------------------------------------------------------------ 版式常量

/// 规则行高 48、上下 0.5px 分割线（原版 TaskManagerPage.module.css:824-840）。
const double kScheduleRuleRowHeight = 48;

/// 保存底栏：外内边距 20、按钮高 32（同 CSS:1292-1307）。
const double kScheduleSaveFooterPadding = 20;
const double kScheduleSaveButtonHeight = 32;

/// 提示行 12px（同 CSS:1309-1317 saveNotice / :1331-1339 detailNotice）。
const double kScheduleNoticeFontSize = 12;
