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

  ScheduleEditorDraft copyWith({
    String? title,
    String? prompt,
    ScheduleTarget? target,
    String? sessionId,
    String? start,
    String? dailyTime,
  }) {
    return ScheduleEditorDraft(
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      target: target ?? this.target,
      sessionId: sessionId ?? this.sessionId,
      start: start ?? this.start,
      dailyTime: dailyTime ?? this.dailyTime,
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
  if (draft.start != seed.start || draft.dailyTime != seed.dailyTime) {
    patch['timing'] = scheduleTimingOf(draft);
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
///   * 名称不超过 120 字（:70）。
String? scheduleDraftIssue(ScheduleEditorDraft draft) {
  if (draft.title.trim().isEmpty ||
      draft.prompt.trim().isEmpty ||
      (draft.target == ScheduleTarget.session && draft.sessionId.isEmpty)) {
    return 'incomplete';
  }
  if (scheduleTitleTooLong(draft.title)) return 'invalidTitle';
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
Map<String, Object?> scheduleTimingOf(ScheduleEditorDraft draft) {
  if (draft.dailyTime.isNotEmpty) {
    return <String, Object?>{'kind': 'daily', 'time': draft.dailyTime};
  }
  // 一次性：把 start 换算成 RFC3339 UTC（内核 store.cc:851-860 只吃 at.at）。
  final DateTime? at = DateTime.tryParse(draft.start);
  if (at == null) {
    return <String, Object?>{'kind': 'after', 'after_seconds': 0};
  }
  return <String, Object?>{'kind': 'at', 'at': at.toUtc().toIso8601String()};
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
String scheduleTimeRowText({
  required String start,
  required String dailyTime,
}) {
  if (dailyTime.isNotEmpty) return '$dailyTime:00';
  return start.length >= 11 ? start.substring(11) : '';
}

/// 时间行是否给秒列（原版 TaskEditorFields.tsx:232：seconds 只在非每日规则时为真）。
bool scheduleTimeRowShowsSeconds({required String dailyTime}) =>
    dailyTime.isEmpty;

/// 日期行选定后写回 start（原版 TaskEditorFields.tsx:222：date + T + clock）。
String scheduleStartAfterDatePick(
  String start,
  String date, {
  required String dailyTime,
}) {
  final String clock = scheduleTimeRowText(start: start, dailyTime: dailyTime);
  return '${date}T$clock';
}

/// 时间行选定后写回（原版 TaskEditorFields.tsx:233-234：每日规则只留前 5 位，
/// 其余把整段时钟接到 start 的日期后面）。
ScheduleEditorDraft scheduleAfterTimePick(
  ScheduleEditorDraft draft,
  String time,
) {
  if (draft.dailyTime.isNotEmpty) {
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
