/// 自动化任务的展示口径：频率句、下次运行、相对时长、会话归属。
///
/// 逐条照抄原版 ui-schedule 的展示层（只搬展示，不搬 rrule/cron 计算）：
///   * 原版 dsh-client-ui-schedule/src/client/schedule-format.ts:86-93
///     （taskName / clockLabel）；
///   * 同文件 :101-105（formatWeekdays，中文连接符来自 frequency-locales.ts:56）；
///   * 同文件 :232-242（recordTimeZone：只有 daily/weekly/cron/rrule 存规则时区）；
///   * 同文件 :256-334（formatScheduleFrequency 的各 kind 分支）；
///   * 同文件 :413-425（formatScheduleAbsolute，「9月19日 15:51」）；
///   * 同文件 :438-447（formatAvailableAt）；
///   * 同文件 :462-496（nextRunParts / formatScheduleRelative）；
///   * 同文件 :504-512（orderScheduleRecords，逾期优先，再按目标时刻升序）；
///   * 原版 task-record.ts:9-30（taskNextRunAt / taskSessionId / taskInvolvesSession）。
/// 文案取值来自原版 frequency-locales.ts:14-75 的 frequencyZh 与
/// task-manager-locales.ts:171-329 的 zh 字典。
///
/// 与内核的对应：dsh-core-cpp/src/schedule/store.cc:438-468 的 Task::ToJson 只
/// 产生 after/at/every/daily/weekly 五种 kind（并带 timeZone 字段，rrule 与 cron
/// 在本实现里不产生）。rrule 分支保留是因为原版 recordTimeZone 对它的判据
/// 是通用的，历史记录里可能出现。
library;

import 'package:material_ui/material_ui.dart';

/// 一条自动化任务（wire 的 ScheduleCatalogEntry 的只读投影）。
///
/// 字段名与内核 store.cc:441-468 的 ToJson 键一一对应；缺省值按原版
/// dsh-schedule/src/storage.ts:84-90 的规则（缺 target 视为 new_once）。
@immutable
class ScheduleRecordView {
  const ScheduleRecordView({
    required this.id,
    required this.kind,
    required this.title,
    required this.prompt,
    required this.status,
    required this.scheduledAt,
    this.involvedSessionIds = const <String>[],
    this.targetKind = 'new_once',
    this.targetSessionId = '',
    this.lastDeliveryTargetSessionId,
    this.time,
    this.timeZone,
    this.weekdays = const <int>[],
    this.afterSeconds,
    this.everySeconds,
    this.expression,
    this.rrule,
  });

  /// 从 wire 对象解析；没有 id 的行返回 null（原版窄化的最低要求，
  /// schedule-create-card.ts:79-86 对 id/prompt/scheduledAt 的要求同源）。
  static ScheduleRecordView? fromWire(Map<String, dynamic> raw) {
    final String id = _str(raw['id']);
    if (id.isEmpty) return null;
    final Object? target = raw['target'];
    final Map<String, dynamic> t = target is Map
        ? target.map((Object? k, Object? v) => MapEntry('$k', v))
        : const <String, dynamic>{};
    final List<String> involved = raw['involvedSessionIds'] is List
        ? (raw['involvedSessionIds'] as List)
            .map((Object? e) => '$e')
            .where((String e) => e.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    return ScheduleRecordView(
      id: id,
      kind: _str(raw['kind']),
      title: _str(raw['title']),
      prompt: _str(raw['prompt']),
      status: _str(raw['status']).isEmpty ? 'active' : _str(raw['status']),
      scheduledAt: _str(raw['scheduledAt']),
      involvedSessionIds: involved,
      // 内核 store.cc:340-345：缺 target 时 wire 兜底就是 new_once。
      targetKind: _str(t['kind']).isEmpty ? 'new_once' : _str(t['kind']),
      targetSessionId: _str(t['sessionId']),
      time: raw['time'] is String ? raw['time'] as String : null,
      timeZone: raw['timeZone'] is String ? raw['timeZone'] as String : null,
      weekdays: raw['weekdays'] is List
          ? (raw['weekdays'] as List).map((Object? e) => _int(e)).toList(growable: false)
          : const <int>[],
      afterSeconds: raw['afterSeconds'] is num
          ? (raw['afterSeconds'] as num).toInt()
          : null,
      everySeconds: raw['everySeconds'] is num
          ? (raw['everySeconds'] as num).toInt()
          : null,
      expression: raw['expression'] is String ? raw['expression'] as String : null,
      rrule: raw['rrule'] is String ? raw['rrule'] as String : null,
    );
  }

  final String id;

  /// after / at / every / daily / weekly（内核 store.h:27）。
  final String kind;
  final String title;
  final String prompt;

  /// active / paused / ended（内核 store.h:54）。
  final String status;

  /// ISO 8601 UTC 毫秒（wire 的 scheduledAt）。
  final String scheduledAt;

  /// wire 的 involvedSessionIds（内核 store.cc:447）。
  final List<String> involvedSessionIds;

  /// wire 的 target.kind：session / new_once / new（内核 store.h:37-53）。
  final String targetKind;
  final String targetSessionId;

  /// 原版 lastDelivery.targetSessionId 的投影。本内核 catalog 没有 delivery
  /// 记录（只有 involvedSessionIds），所以恒为 null；判断仍按原版
  /// taskSessionId（task-record.ts:19-21）走。
  final String? lastDeliveryTargetSessionId;

  final String? time;
  final String? timeZone;
  final List<int> weekdays;
  final int? afterSeconds;
  final int? everySeconds;
  final String? expression;
  final String? rrule;
}

String _str(Object? v) => v is String ? v : '';

int _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? 0;
  return 0;
}

// ------------------------------------------------------------------ 名称

/// 任务名：读存储的 title（原版 schedule-format.ts:86-88）。
String scheduleTaskName(ScheduleRecordView task) => task.title;

/// 时钟文案去掉小数秒与整秒（原版 schedule-format.ts:91-93 的 clockLabel）。
String scheduleClockLabel(String time) => time
    .replaceFirst(RegExp(r'(\.\d+)$'), '')
    .replaceFirst(RegExp(r'(:00)$'), '');

/// 星期名（原版 frequency-locales.ts:57-63 frequency.weekday.1..7）。
const List<String> kScheduleWeekdayNames = <String>[
  '一', '二', '三', '四', '五', '六', '日',
];

/// 星期集合按 locale 顺序拼接（原版 schedule-format.ts:101-105；
/// 中文连接符来自 frequency-locales.ts:56 的 frequency.weekday.join）。
String scheduleFormatWeekdays(List<int> weekdays) => weekdays
    .map((int day) => day >= 1 && day <= 7
        ? kScheduleWeekdayNames[day - 1]
        : kScheduleWeekdayNames[0])
    .join('、');

// ------------------------------------------------------------------ 规则时区

/// 规则自带的 IANA 时区（原版 schedule-format.ts:232-242）。
///
/// at/after/every 只存 UTC 瞬间，没有规则时区；daily/weekly/cron 存 timeZone；
/// rrule 从 DTSTART 行的 TZID 参数里取。
String? scheduleRecordTimeZone(ScheduleRecordView task) {
  if (task.kind == 'rrule') {
    final RegExpMatch? m = RegExp(r'(DTSTART;TZID=)([^:]+)(:)')
        .firstMatch(task.rrule ?? '');
    return m?.group(2);
  }
  switch (task.kind) {
    case 'after':
    case 'at':
    case 'every':
      return null;
    case 'daily':
    case 'weekly':
    case 'cron':
      return task.timeZone;
  }
  return null;
}

/// UTC 偏移文本（原版 schedule-format.ts:108-131 的 zoneOffsetLabel）。
///
/// 原版读 Intl 的 longOffset；本端取该时区在给定瞬间的偏移，形状同为
/// UTC+08:00。解析不了时区就原样回显 id（与原版 catch 分支同形）。
String scheduleUtcOffsetText(String zone, [DateTime? at]) {
  final DateTime now = (at ?? DateTime.now()).toUtc();
  final Duration? offset = _zoneOffset(zone, now);
  if (offset == null) return zone;
  final int minutes = offset.inMinutes;
  final int absolute = minutes.abs();
  final String hh = _two(absolute ~/ 60);
  final String mm = _two(absolute % 60);
  final String sign = minutes < 0 ? '-' : '+';
  return 'UTC$sign$hh:$mm';
}

String _two(int v) => v < 10 ? '0$v' : '$v';

Duration? _zoneOffset(String zone, DateTime utc) {
  if (zone == 'UTC' || zone == 'Etc/UTC') return Duration.zero;
  if (zone == DateTime.now().timeZoneName) {
    return utc.toLocal().difference(utc);
  }
  final RegExpMatch? m = RegExp(r'(UTC)([+-])(\d{1,2}):?(\d{2})').firstMatch(zone);
  if (m != null) {
    final int sign = m.group(2) == '-' ? -1 : 1;
    final int hours = int.tryParse(m.group(3) ?? '') ?? 0;
    final int minutes = int.tryParse(m.group(4) ?? '') ?? 0;
    return Duration(minutes: sign * (hours * 60 + minutes));
  }
  return null;
}

/// 设备时区名（原版 Intl.DateTimeFormat().resolvedOptions().timeZone）。
String get scheduleDeviceTimeZone => DateTime.now().timeZoneName;

/// 时区在界面上的名字（原版 zoneLabel，schedule-format.ts:142-153）。
///
/// 原版还会拼 ICU 的长名（如「中国标准时间」）；本端没有 ICU 访问入口，
/// 所以只给偏移，取不到就退回原始 IANA id。
String scheduleZoneLabel(String zone, [DateTime? at]) =>
    scheduleUtcOffsetText(zone, at);

/// rule.zone.system 的中文取值（task-manager-locales.ts:305）。
const String scheduleSystemSuffix = '（系统）';

/// 时区名加系统后缀（原版 zoneName，schedule-format.ts:163-171）。
String scheduleZoneName(String zone, String system, [DateTime? at]) {
  final String name = scheduleZoneLabel(zone, at);
  return zone == system ? name + scheduleSystemSuffix : name;
}

// ---------------------------------------------------------------- 频率句

/// 频率句（原版 formatScheduleFrequency，schedule-format.ts:256-334）。
///
/// systemZone 是设备时区：规则时区等于它时不写时区，否则括号注明
/// （原版 :273-274 的 withZone）。
String scheduleFrequencyLabel(ScheduleRecordView task, {String? systemZone}) {
  final String system = systemZone ?? scheduleDeviceTimeZone;

  switch (task.kind) {
    case 'rrule':
      // 本内核不产生 rrule（store.cc:467 恒空），按原版「读不懂就自定义」。
      return '自定义';
    case 'after':
    case 'at':
      // frequency.once（task-manager-locales.ts:268）。
      return '仅一次';
    case 'cron':
      final String zone = task.timeZone ?? '';
      if (zone.isEmpty) return '自定义';
      return zone == system ? '自定义' : '自定义（${scheduleZoneLabel(zone)}）';
    case 'daily':
      final String time = scheduleClockLabel(task.time ?? '');
      final String zone = task.timeZone ?? '';
      final String utc = scheduleZoneLabel('UTC');
      if (zone.isEmpty) return '每天 $time（$utc）';
      return zone == system ? '每天 $time' : '每天 $time（${scheduleZoneLabel(zone)}）';
    case 'weekly':
      final String time = scheduleClockLabel(task.time ?? '');
      final String days = scheduleFormatWeekdays(task.weekdays);
      final String text = '每周$days $time';
      final String zone = task.timeZone ?? '';
      final String utc = scheduleZoneLabel('UTC');
      if (zone.isEmpty) return '$text（$utc）';
      return zone == system ? text : '$text（${scheduleZoneLabel(zone)}）';
    case 'every':
      // 原版 :321-330：取最大的整除单位，值等于总秒数除以单位秒数。
      final int seconds = task.everySeconds ?? 0;
      for (final (String unit, int size) in kScheduleUnitSeconds) {
        if (seconds % size != 0) continue;
        return '每 ${seconds ~/ size} ${scheduleUnitLabel(unit)}';
      }
      return '每 $seconds 秒';
  }
  return task.kind.isEmpty ? '—' : task.kind;
}

/// 单位阶梯（原版 schedule-format.ts:60-65）。秒是兜底项。
const List<(String, int)> kScheduleUnitSeconds = <(String, int)>[
  ('day', 86400),
  ('hour', 3600),
  ('minute', 60),
  ('second', 1),
];

/// 单位的本地化词（原版 unit.*，frequency-locales.ts:64-71）。
String scheduleUnitLabel(String unit) => switch (unit) {
      'day' => '天',
      'hour' => '小时',
      'minute' => '分钟',
      _ => '秒',
    };

/// 状态词（原版 status.paused / status.ended，task-manager-locales.ts:209-210）。
String scheduleStatusLabel(String status) => switch (status) {
      'paused' => '已暂停',
      'ended' => '已结束',
      _ => '已开启',
    };

// ------------------------------------------------------------- 下次运行

/// 实际下次运行时刻：投递下限晚于计划时刻时取下限（原版 task-record.ts:9-13）。
///
/// 本内核 catalog 没有 deliveryFloorEndsAt 键（store.cc:441-468），因此恒等于
/// scheduledAt；判据仍按原版保留。
String scheduleTaskNextRunAt(ScheduleRecordView task) => task.scheduledAt;

/// 一个时刻的绝对文案（原版 formatScheduleAbsolute，schedule-format.ts:413-425）。
///
/// 中文不写年份（同文件 :378-393 的 NO_YEAR_LANGUAGES），字段顺序是
/// 「9月19日 15:51」，与 Intl 的 zh-CN short-month 输出同形。
String scheduleFormatAbsolute(String scheduledAt) {
  final DateTime? at = DateTime.tryParse(scheduledAt);
  if (at == null) return scheduledAt;
  final DateTime local = at.toLocal();
  final String hh = _two(local.hour);
  final String mm = _two(local.minute);
  return '${local.month}月${local.day}日 $hh:$mm';
}

/// 一个时刻的相对文案（原版 formatScheduleRelative，schedule-format.ts:481-496）。
///
/// 差为 0 时是 relative.now「现在到期」；未来向上取整到最大单位，已过向下取整；
/// 最小 1（不足一个单位也写 1）。
String scheduleFormatRelative(String scheduledAt, int nowMs) {
  final DateTime? at = DateTime.tryParse(scheduledAt);
  if (at == null) return '';
  final int difference = at.millisecondsSinceEpoch - nowMs;
  if (difference == 0) return '现在到期';
  final double absoluteSeconds = difference.abs() / 1000.0;
  String unit = 'second';
  int size = 1;
  for (final (String name, int seconds) in kScheduleUnitSeconds) {
    if (absoluteSeconds >= seconds) {
      unit = name;
      size = seconds;
      break;
    }
  }
  final int raw = difference > 0
      ? (absoluteSeconds / size).ceil()
      : (absoluteSeconds / size).floor();
  final int value = raw < 1 ? 1 : raw;
  final String text = '$value ${scheduleUnitLabel(unit)}';
  return difference > 0 ? '$text后' : '已逾期 $text';
}

/// 下次运行的两段文字（原版 nextRunParts，schedule-format.ts:462-472）：
/// 绝对戳在前，括号里的距离在后。
({String absolute, String relative}) scheduleNextRunParts(
  String scheduledAt,
  int nowMs,
) =>
    (
      absolute: scheduleFormatAbsolute(scheduledAt),
      relative: '(${scheduleFormatRelative(scheduledAt, nowMs)})',
    );

/// 单段拼接：列表行与 hover 卡用的「绝对戳 + 空格 + 距离」。
String scheduleNextRunLine(String scheduledAt, int nowMs) {
  final ({String absolute, String relative}) parts =
      scheduleNextRunParts(scheduledAt, nowMs);
  return '${parts.absolute} ${parts.relative}';
}

/// 受最小运行间隔约束的动作何时可用（原版 formatAvailableAt，:438-447）：
/// 同一天只写 HH:MM:SS，跨天补「10月20日」。
String scheduleFormatAvailableAt(int atMs, int nowMs) {
  final DateTime at = DateTime.fromMillisecondsSinceEpoch(atMs).toLocal();
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs).toLocal();
  final String hhmmss =
      '${_two(at.hour)}:${_two(at.minute)}:${_two(at.second)}';
  final bool today =
      at.year == now.year && at.month == now.month && at.day == now.day;
  if (today) return hhmmss;
  return '${at.month}月${at.day}日 $hhmmss';
}

/// 排序：逾期在前，其余按目标时刻升序，同刻保持输入顺序
/// （原版 orderScheduleRecords，schedule-format.ts:504-512）。
List<ScheduleRecordView> scheduleOrderRecords(
  List<ScheduleRecordView> records,
  int nowMs,
) {
  int timeOf(ScheduleRecordView r) =>
      DateTime.tryParse(scheduleTaskNextRunAt(r))?.millisecondsSinceEpoch ?? 0;
  final List<ScheduleRecordView> out = List<ScheduleRecordView>.of(records);
  final Map<String, int> firstIndex = <String, int>{};
  for (int i = 0; i < records.length; i++) {
    firstIndex.putIfAbsent(records[i].id, () => i);
  }
  out.sort((ScheduleRecordView a, ScheduleRecordView b) {
    final int leftTime = timeOf(a);
    final int rightTime = timeOf(b);
    final bool leftOverdue = leftTime <= nowMs;
    final bool rightOverdue = rightTime <= nowMs;
    if (leftOverdue != rightOverdue) return rightOverdue ? 1 : -1;
    final int byTime = leftTime - rightTime;
    if (byTime != 0) return byTime;
    return (firstIndex[a.id] ?? 0) - (firstIndex[b.id] ?? 0);
  });
  return out;
}

// ------------------------------------------------------------- 会话归属

/// 任务可复用的目标会话（原版 taskSessionId，task-record.ts:19-21）：
/// new 用最近一次投递的会话，其它用 target.sessionId。
String? scheduleTaskSessionId(ScheduleRecordView task) =>
    task.targetKind == 'new'
        ? task.lastDeliveryTargetSessionId
        : (task.targetSessionId.isEmpty ? null : task.targetSessionId);

/// 任务是否与某会话有关（原版 taskInvolvesSession，task-record.ts:28-30）：
/// involvedSessionIds 含它，或可复用目标会话就是它。
bool scheduleTaskInvolvesSession(ScheduleRecordView task, String sessionId) =>
    task.involvedSessionIds.contains(sessionId) ||
    scheduleTaskSessionId(task) == sessionId;

/// 一个会话的事实：settled 之后才回答，只算 active 的
/// （原版 selectSessionScheduleFacts，session-schedule-state.ts:46-55）。
///
/// 「read 没过就不显示」是原版明写的行为（:50）；刷新期间的 loading 不清空
/// 已有记录（原版 :38-41 的说明），所以 settled 为 true 时照常给出记录。
({bool hasActive, List<ScheduleRecordView> records}) scheduleSessionFacts(
  List<ScheduleRecordView> catalog,
  String sessionId, {
  required bool settled,
}) {
  if (!settled) {
    return (hasActive: false, records: const <ScheduleRecordView>[]);
  }
  final List<ScheduleRecordView> records = catalog
      .where((ScheduleRecordView r) =>
          scheduleTaskInvolvesSession(r, sessionId) && r.status == 'active')
      .toList(growable: false);
  return (hasActive: records.isNotEmpty, records: records);
}

/// hover 卡最多显示的条数（原版 SessionScheduleHover.tsx:23
/// SESSION_HOVER_TASK_LIMIT = 2）。
const int kSessionHoverTaskLimit = 2;
