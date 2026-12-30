/// W6Sched 批次的行为测试：展示口径、选择器纯函数、编辑表单态机、
/// 会话头部目录的入口判定、会话行时钟门控、创建卡模型。
library;


import 'package:dsh_flutter/ui/schedule_date_clock_picker.dart';
import 'package:dsh_flutter/ui/schedule_editor_state.dart';
import 'package:dsh_flutter/ui/schedule_format.dart';
import 'package:dsh_flutter/ui/schedule_session_marks.dart';
import 'package:dsh_flutter/ui/schedule_create_card.dart';
import 'package:dsh_flutter/ui/schedule_turn_card_model.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

ScheduleRecordView task({
  String id = 'schedule-1',
  String kind = 'at',
  String title = '每日摘要',
  String prompt = '汇总今天的新文章',
  String status = 'active',
  String scheduledAt = '2026-09-19T07:51:00Z',
  List<String> involved = const <String>[],
  String targetKind = 'new_once',
  String targetSessionId = '',
  String? lastDeliveryTargetSessionId,
  String? time,
  String? timeZone,
  List<int> weekdays = const <int>[],
  int? everySeconds,
  String? afterSeconds,
}) =>
    ScheduleRecordView(
      id: id,
      kind: kind,
      title: title,
      prompt: prompt,
      status: status,
      scheduledAt: scheduledAt,
      involvedSessionIds: involved,
      targetKind: targetKind,
      targetSessionId: targetSessionId,
      lastDeliveryTargetSessionId: lastDeliveryTargetSessionId,
      time: time,
      timeZone: timeZone,
      weekdays: weekdays,
      everySeconds: everySeconds,
    );

void main() {
  group('频率句（原版 formatScheduleFrequency）', () {
    test('仅一次：at 与 after', () {
      expect(scheduleFrequencyLabel(task()), '仅一次');
      expect(scheduleFrequencyLabel(task(kind: 'after')), '仅一次');
    });

    test('每日：规则时区等于设备时区时不写时区', () {
      final ScheduleRecordView daily = task(
        kind: 'daily',
        time: '09:00:00',
        timeZone: 'Asia/Shanghai',
      );
      expect(scheduleFrequencyLabel(daily, systemZone: 'Asia/Shanghai'), '每天 09:00');
    });

    test('每日：别的时区要括号注明偏移', () {
      final ScheduleRecordView daily = task(
        kind: 'daily',
        time: '09:00:00',
        timeZone: 'UTC+09:00',
      );
      final String text = scheduleFrequencyLabel(daily, systemZone: 'Asia/Shanghai');
      expect(text, '每天 09:00（UTC+09:00）');
    });

    test('每周：星期按顿号连接，整秒收盘', () {
      final ScheduleRecordView weekly = task(
        kind: 'weekly',
        time: '08:30:00',
        weekdays: <int>[1, 3, 5],
        timeZone: 'UTC',
      );
      expect(scheduleFrequencyLabel(weekly, systemZone: 'UTC'), '每周一、三、五 08:30');
    });

    test('每 N：取最大整除单位', () {
      expect(scheduleFrequencyLabel(task(kind: 'every', everySeconds: 120)), '每 2 分钟');
      expect(scheduleFrequencyLabel(task(kind: 'every', everySeconds: 3600)), '每 1 小时');
      expect(scheduleFrequencyLabel(task(kind: 'every', everySeconds: 90)), '每 90 秒');
      expect(scheduleFrequencyLabel(task(kind: 'every', everySeconds: 45)), '每 45 秒');
    });

    test('rrule 与无时区的 cron 一律自定义', () {
      expect(scheduleFrequencyLabel(task(kind: 'rrule')), '自定义');
      expect(scheduleFrequencyLabel(task(kind: 'cron')), '自定义');
    });
  });

  group('规则时区（原版 recordTimeZone）', () {
    test('at、after、every 没有规则时区', () {
      expect(scheduleRecordTimeZone(task(kind: 'at', timeZone: 'UTC')), isNull);
      expect(scheduleRecordTimeZone(task(kind: 'every', timeZone: 'UTC')), isNull);
    });
    test('daily 取 timeZone', () {
      expect(scheduleRecordTimeZone(task(kind: 'daily', timeZone: 'Asia/Tokyo')), 'Asia/Tokyo');
    });
  });

  // 审计 #81：`DateTime.timeZoneName` 是缩写（CST / GMT+08:00），不是 IANA id。
  // 判定必须以可信来源（本机真实偏移）为准，否则 `Asia/Shanghai` 认不出、
  // `zone == system` 恒假。
  group('时区偏移与系统时区（审计 #81）', () {
    test('内核同口径的 IANA 名给出标准偏移', () {
      // Asia/Shanghai 是默认表单值（schedule_page.dart:658），也是内核默认时区。
      expect(scheduleZoneOffsetMinutes('Asia/Shanghai'), 480);
      expect(scheduleZoneOffsetMinutes('Asia/Tokyo'), 540);
      expect(scheduleZoneOffsetMinutes('Asia/Kolkata'), 330);
      expect(scheduleZoneOffsetMinutes('America/New_York'), -300);
      expect(scheduleZoneOffsetMinutes('Europe/London'), 0);
      expect(scheduleZoneOffsetMinutes('UTC'), 0);
    });

    test('Asia/Shanghai 的标签是 UTC+08:00，不再是原始 id', () {
      expect(scheduleZoneLabel('Asia/Shanghai'), 'UTC+08:00');
      expect(scheduleZoneLabel('America/New_York'), 'UTC-05:00');
      expect(scheduleZoneLabel('Asia/Kathmandu'), 'UTC+05:45');
      expect(scheduleZoneLabel('UTC'), 'UTC+00:00');
    });

    test('固定偏移写法与内核同语法', () {
      expect(scheduleZoneOffsetMinutes('UTC+09:00'), 540);
      expect(scheduleZoneOffsetMinutes('UTC+8'), 480);
      expect(scheduleZoneOffsetMinutes('GMT-05:00'), -300);
      expect(scheduleZoneOffsetMinutes('+08:00'), 480);
      expect(scheduleZoneOffsetMinutes('-0530'), -330);
      // 超界与畸形写法一律不认（与内核 IsIanaZone 的边界一致）。
      expect(scheduleZoneOffsetMinutes('UTC+15:00'), isNull);
      expect(scheduleZoneOffsetMinutes('UTC+08:99'), isNull);
      expect(scheduleZoneOffsetMinutes('Asia/Nowhere'), isNull);
      expect(scheduleZoneOffsetMinutes(''), isNull);
    });

    test('认不出的时区退回原始 id（与 scheduleUtcOffsetText 的 catch 分支同形）', () {
      expect(scheduleUtcOffsetText('Asia/Nowhere'), 'Asia/Nowhere');
    });

    test('缩写的设备名不再被当成 IANA：CST 既不是上海也不被认出', () {
      // 关键回归：修复前 `CST` 只因等于 timeZoneName 就被当成「设备时区」，
      // 而内核的 Asia/Shanghai 反而不被认出。现在两者都不走缩写这条捷径。
      expect(scheduleZoneOffsetMinutes('CST'), isNull);
      expect(scheduleZoneOffsetMinutes('GMT+08:00'), 480);
    });

    test('系统时区由真实偏移推断，且与 Asia/Shanghai 相等判定成立', () {
      final String system = scheduleResolvedSystemTimeZone;
      // 必须是规范写法：要么是表里的 IANA 名，要么是 UTC±HH:MM 兜底。
      expect(
        scheduleZoneOffsetMinutes(system) != null ||
            RegExp(r'^UTC(\+|-)\d{2}:\d{2}$').hasMatch(system),
        isTrue,
        reason: '系统时区必须可解析，实际为 $system',
      );
      // 修复的核心断言：默认规则时区 Asia/Shanghai 与系统时区的相等判定不再恒假。
      // 本机（CI）若恰好在 +08:00，就必须相等；否则不等，但两边都可解析。
      final bool sameOffset = scheduleZoneOffsetMinutes(system) == 480;
      expect(
        sameOffset ? system == 'Asia/Shanghai' : system != 'Asia/Shanghai',
        isTrue,
        reason: '系统时区 $system 与 +08:00 的一致判定不自洽',
      );
    });

    test('resolveSystemTimeZone 可注入时刻，且总是可解析', () {
      final String resolved = resolveSystemTimeZone(DateTime.now());
      expect(
        scheduleZoneOffsetMinutes(resolved) != null ||
            RegExp(r'^UTC(\+|-)\d{2}:\d{2}$').hasMatch(resolved),
        isTrue,
      );
    });

    test('formatZoneOffset 产出内核也认的规范写法', () {
      expect(formatZoneOffset(0), 'UTC');
      expect(formatZoneOffset(480), 'UTC+08:00');
      expect(formatZoneOffset(-300), 'UTC-05:00');
      expect(formatZoneOffset(345), 'UTC+05:45');
      // 写出来的串必须能被自己解析回去（自洽）。
      for (final int minutes in <int>[0, 480, -300, 345, -570, 840, -720]) {
        expect(scheduleZoneOffsetMinutes(formatZoneOffset(minutes)), minutes);
      }
    });

    test('频率句：系统时区取推断值，默认 Asia/Shanghai 不再被误标', () {
      final ScheduleRecordView daily = task(
        kind: 'daily',
        time: '09:00:00',
        timeZone: 'Asia/Shanghai',
      );
      // 用 UTC 当系统时区时，Asia/Shanghai 必须被括号注明（而不是被当成系统）。
      expect(
        scheduleFrequencyLabel(daily, systemZone: 'UTC'),
        '每天 09:00（UTC+08:00）',
      );
      // 用 Asia/Shanghai 当系统时区时不写后缀。
      expect(
        scheduleFrequencyLabel(daily, systemZone: 'Asia/Shanghai'),
        '每天 09:00',
      );
    });

    test('时区名后缀：相等时加（系统），不等时不加', () {
      expect(
        scheduleZoneName('Asia/Shanghai', 'Asia/Shanghai'),
        'UTC+08:00$scheduleSystemSuffix',
      );
      expect(
        scheduleZoneName('Asia/Tokyo', 'Asia/Shanghai'),
        'UTC+09:00',
      );
    });
  });

  group('下次运行文案', () {
    test('中文绝对戳不写年份且含月日', () {
      const String iso = '2026-09-19T07:51:00Z';
      final String text = scheduleFormatAbsolute(iso);
      expect(text, contains('月'));
      expect(text, contains('日'));
      expect(text, isNot(contains('2026')));
    });

    test('相对时长：未来向上取整、已过向下取整、最小 1', () {
      const String iso = '2026-09-19T07:51:00Z';
      final int at = DateTime.parse(iso).millisecondsSinceEpoch;
      expect(scheduleFormatRelative(iso, at), '现在到期');
      expect(scheduleFormatRelative(iso, at - 90 * 60 * 1000), '2 小时后');
      expect(scheduleFormatRelative(iso, at + 90 * 60 * 1000), '已逾期 1 小时');
      expect(scheduleFormatRelative(iso, at - 1), '1 秒后');
    });

    test('nextRunParts 的距离带括号', () {
      const String iso = '2026-09-19T07:51:00Z';
      final int at = DateTime.parse(iso).millisecondsSinceEpoch;
      final ({String absolute, String relative}) parts =
          scheduleNextRunParts(iso, at - 3600 * 1000);
      expect(parts.relative, '(1 小时后)');
      expect(
        scheduleNextRunLine(iso, at - 3600 * 1000),
        '${parts.absolute} (1 小时后)',
      );
    });

    test('排序：逾期优先，其余按时刻升序', () {
      final ScheduleRecordView a = task(
        id: 'a',
        scheduledAt: '2026-09-19T08:00:00Z',
      );
      final ScheduleRecordView b = task(
        id: 'b',
        scheduledAt: '2026-09-19T06:00:00Z',
      );
      final ScheduleRecordView c = task(
        id: 'c',
        scheduledAt: '2026-09-19T07:00:00Z',
      );
      final int now = DateTime.parse('2026-09-19T07:30:00Z').millisecondsSinceEpoch;
      final List<ScheduleRecordView> ordered =
          scheduleOrderRecords(<ScheduleRecordView>[a, b, c], now);
      expect(
        ordered.map((ScheduleRecordView r) => r.id).toList(),
        <String>['b', 'c', 'a'],
      );
    });
  });

  group('会话归属', () {
    test('involvedSessionIds 命中就算有关', () {
      expect(scheduleTaskInvolvesSession(task(involved: <String>['s1']), 's1'), isTrue);
      expect(scheduleTaskInvolvesSession(task(involved: <String>['s2']), 's1'), isFalse);
    });

    test('new 的目标会话取最近一次投递的会话', () {
      final ScheduleRecordView t = task(
        targetKind: 'new',
        lastDeliveryTargetSessionId: 's9',
      );
      expect(scheduleTaskSessionId(t), 's9');
      expect(scheduleTaskInvolvesSession(t, 's9'), isTrue);
    });

    test('读没落定不回答；落定后只算 active', () {
      final List<ScheduleRecordView> catalog = <ScheduleRecordView>[
        task(id: 'x', involved: <String>['s1']),
        task(id: 'y', involved: <String>['s1'], status: 'paused'),
      ];
      final failed = scheduleSessionFacts(catalog, 's1', settled: false);
      expect(failed.hasActive, isFalse);
      expect(failed.records, isEmpty);
      final ok = scheduleSessionFacts(catalog, 's1', settled: true);
      expect(ok.hasActive, isTrue);
      expect(ok.records.length, 1);
      expect(ok.records.single.id, 'x');
    });
  });

  group('日历选择器', () {
    test('月份天数与闰年', () {
      expect(scheduleDaysInMonth(2026, 1), 28);
      expect(scheduleDaysInMonth(2024, 1), 29);
      expect(scheduleDaysInMonth(2026, 0), 31);
    });

    test('换月时把日期夹到该月长度', () {
      final view = scheduleShiftMonth((year: 2026, month: 0, day: 31), 1);
      expect(view.month, 1);
      expect(view.day, 28);
      final next = scheduleShiftMonth((year: 2026, month: 11, day: 1), 1);
      expect(next.year, 2027);
      expect(next.month, 0);
    });

    test('网格：周一在最左，整周补齐', () {
      final grid = scheduleMonthGrid(2026, 8);
      expect(grid.offset, 1);
      expect(grid.days, 30);
      expect(grid.cellCount % 7, 0);
    });

    test('ISO 文本补零', () {
      expect(scheduleIsoOf(2026, 8, 5), '2026-09-05');
    });

    test('非 ISO 日期打开在今天', () {
      final view = scheduleDateView('abc', DateTime(2026, 9, 19));
      expect(view.year, 2026);
      expect(view.month, 8);
      expect(view.day, 19);
    });

    test('方向键步长', () {
      expect(
        scheduleDateStep(<LogicalKeyboardKey>{LogicalKeyboardKey.arrowLeft}),
        -1,
      );
      expect(
        scheduleDateStep(<LogicalKeyboardKey>{LogicalKeyboardKey.arrowDown}),
        7,
      );
      expect(scheduleDateStep(<LogicalKeyboardKey>{}), 0);
    });
  });

  group('时钟选择器', () {
    test('没有时钟从 00:00:00 起算；缺秒补 00', () {
      expect(scheduleClockBase(''), '00:00:00');
      expect(scheduleClockBase('09:30'), '09:30:00');
      expect(scheduleClockBase('09:30:15.5'), '09:30:15');
    });

    test('三列选项 24/60/60', () {
      expect(kScheduleClockColumns[0].options.length, 24);
      expect(kScheduleClockColumns[1].options.length, 60);
      expect(kScheduleClockColumns[2].options.length, 60);
      expect(schedulePadded(3), <String>['00', '01', '02']);
    });

    test('点一格只换该列', () {
      expect(scheduleClockPick('09:30:15', 0, '10'), '10:30:15');
      expect(scheduleClockPick('09:30:15', 2, '00'), '09:30:00');
      expect(scheduleClockPick('09:30', 1, '45'), '09:45:00');
    });

    test('列下标与上下夹取', () {
      expect(scheduleClockColumnIndex('09:30:15', 0), 9);
      expect(scheduleClockColumnIndex('09:30:15', 1), 30);
      expect(scheduleClockColumnIndex('09:30:15', 2), 15);
      expect(scheduleClockColumnIndex('99:99:99', 0), 0);
      expect(scheduleClockMove(0, -1, 24), 0);
      expect(scheduleClockMove(23, 1, 24), 23);
    });

    test('左右换列：行号夹进目标列', () {
      final moved = scheduleClockCrossColumn(0, 20, 1, 3);
      expect(moved, isNotNull);
      expect(moved!.column, 1);
      expect(moved.index, 20);
      expect(scheduleClockCrossColumn(2, 0, 1, 3), isNull);
      expect(scheduleClockCrossColumn(0, 0, -1, 3), isNull);
      final back = scheduleClockCrossColumn(1, 50, -1, 3);
      expect(back!.column, 0);
      expect(back.index, 23);
    });
  });

  group('编辑表单', () {
    const ScheduleEditorDraft seed = ScheduleEditorDraft(
      title: '任务',
      prompt: '内容',
      target: ScheduleTarget.newOnce,
      start: '2026-09-19T09:00:00',
    );

    test('没有改动就没有 patch', () {
      expect(scheduleDraftPatch(seed, seed), isEmpty);
      expect(scheduleDraftDirty(seed, seed), isFalse);
    });

    test('只改标题时其余字段不进 patch', () {
      final p = scheduleDraftPatch(seed.copyWith(title: '新任务'), seed);
      expect(p.keys.toList(), <String>['title']);
      expect(p['title'], '新任务');
    });

    test('切到新会话会清空 sessionId 并带上 target', () {
      final ScheduleEditorDraft next = scheduleAfterTargetPick(
        seed,
        ScheduleTarget.newSession,
        currentSessionId: 'session-1',
      );
      expect(next.sessionId, isEmpty);
      final Map<String, Object?> p = scheduleDraftPatch(next, seed);
      expect(p['target'], <String, Object?>{'kind': 'new'});
    });

    test('会话档必须有 sessionId 才算填完', () {
      final ScheduleEditorDraft session =
          seed.copyWith(target: ScheduleTarget.session);
      expect(scheduleDraftIssue(session), 'incomplete');
      final ScheduleEditorDraft ok =
          session.copyWith(sessionId: 'session-1');
      expect(scheduleDraftIssue(ok), isNull);
    });

    test('名称超过 120 字给 invalidTitle', () {
      final String long = 'a' * 121;
      expect(scheduleTitleTooLong(long), isTrue);
      expect(scheduleDraftIssue(seed.copyWith(title: long)), 'invalidTitle');
    });

    // ---- 审计 round3 #90：坏 start 不得兜底成「立刻执行」----
    test('一次性档 start 为空：timing 为 null，绝不兜底 after_seconds:0', () {
      final ScheduleEditorDraft broken = seed.copyWith(start: '');
      expect(scheduleTimingOf(broken), isNull);
      expect(scheduleDraftIssue(broken), 'invalidStart');
    });

    test('一次性档 start 格式损坏：同样是 null + 禁用保存', () {
      // 注意：Dart 的 DateTime.tryParse 对 '2026-13-45T99:99:99' 这类越界值会**宽松地**
      // 归一（13 月 -> 次年 1 月），所以只列真正解析不出时刻的写法。越界但能归一的
      // 输入仍会得到一个时刻，与内核 at.at 的 RFC3339 语义不冲突。
      // 注意：Dart 的 tryParse 比 RFC3339 宽松（'2026-09-19' 会被当成当天 00:00，
      // 越界数值也会被归一而不是失败）。这里只列**本页真的会产生**的坏形态：
      // 清空日期后行上拼接出来的 'YYYY-MM-DDT'（scheduleStartAfterDatePick 的产物），
      // 以及完全不合法的文本。
      for (final String bad in <String>[
        '',
        'not-a-date',
        'T09:00:00',
        '2026-09-19T',
        '  2026-09-19T09:00:00',
      ]) {
        final ScheduleEditorDraft broken = seed.copyWith(start: bad);
        expect(scheduleTimingOf(broken), isNull, reason: 'start=$bad');
        expect(scheduleDraftIssue(broken), 'invalidStart', reason: 'start=$bad');
      }
    });

    test('合法 start 仍产出 kind=at 的 UTC 时刻', () {
      final Map<String, Object?>? timing = scheduleTimingOf(seed);
      expect(timing, isNotNull);
      expect(timing!['kind'], 'at');
      expect(DateTime.parse(timing['at']! as String).toUtc(),
          DateTime.parse('2026-09-19T09:00:00').toUtc());
    });

    test('timing 不成形时不进 patch（不会写出 timing:null）', () {
      final ScheduleEditorDraft broken = seed.copyWith(start: '');
      final Map<String, Object?> patch = scheduleDraftPatch(broken, seed);
      expect(patch.containsKey('timing'), isFalse);
    });

    // ---- 审计 round3 #91：按显式 kind 分支，daily 缺 time 不得退化 ----
    test('daily 缺 time：仍是 daily 形状，不产生一次性 at', () {
      const ScheduleEditorDraft daily = ScheduleEditorDraft(
        title: '任务',
        prompt: '内容',
        kind: ScheduleTimingKind.daily,
      );
      final Map<String, Object?>? timing = scheduleTimingOf(daily);
      expect(timing, isNull);
      expect(scheduleDraftIssue(daily), 'invalidTime');
    });

    test('daily 有 time：产出 daily，且形状不受 start 影响', () {
      final ScheduleEditorDraft daily = ScheduleEditorDraft(
        title: '任务',
        prompt: '内容',
        kind: ScheduleTimingKind.daily,
        dailyTime: '09:30',
        // start 即使是合法时刻，daily 也必须走 daily 分支。
        start: '2026-09-19T09:00:00',
      );
      expect(scheduleTimingOf(daily), <String, Object?>{
        'kind': 'daily',
        'time': '09:30',
      });
      expect(scheduleDraftIssue(daily), isNull);
    });

    test('daily 时间校验：非 HH:MM 一律 invalidTime', () {
      for (final String bad in <String>['', '9:30', '25:00', '09:60', '0930', 'ab:cd']) {
        final ScheduleEditorDraft d = ScheduleEditorDraft(
          title: '任务',
          prompt: '内容',
          kind: ScheduleTimingKind.daily,
          dailyTime: bad,
        );
        expect(scheduleTimingOf(d), isNull, reason: 'dailyTime=$bad');
        expect(scheduleDraftIssue(d), 'invalidTime', reason: 'dailyTime=$bad');
      }
      expect(scheduleDailyClock('09:30'), '09:30');
      // 带秒的写法归一成 HH:MM（内核每日规则只吃 HH:MM）。
      expect(scheduleDailyClock('09:30:15'), '09:30');
    });

    test('daily 任务的记录缺 time：还原后仍是 daily，不变成一次性', () {
      final ScheduleEditorDraft draft = scheduleDraftFromRecord(
        const ScheduleRecordLike(
          kind: 'daily',
          title: '每日摘要',
          prompt: '汇总',
          scheduledAt: '2026-09-19T01:30:00Z',
          targetKind: 'new_once',
          targetSessionId: '',
        ),
      );
      expect(draft.kind, ScheduleTimingKind.daily);
      expect(draft.dailyTime, isEmpty);
      // 关键：修复前这里会返回 {'kind':'at', ...}，把每日循环改写成单次任务。
      expect(scheduleTimingOf(draft), isNull);
      expect(scheduleDraftIssue(draft), 'invalidTime');
    });

    test('scheduledAt 解析失败的记录：还原后不可保存（不再兜底成立刻执行）', () {
      // 报告 #90 的真实入口：scheduleDraftFromRecord 对坏 scheduledAt 产出 start: ''，
      // 而页面保存按钮只看 scheduleDraftIssue —— 修复前它会放行并写出 after_seconds:0。
      final ScheduleEditorDraft draft = scheduleDraftFromRecord(
        const ScheduleRecordLike(
          kind: 'at',
          title: '一次性',
          prompt: '跑一次',
          scheduledAt: '',
          targetKind: 'new_once',
          targetSessionId: '',
        ),
      );
      expect(draft.start, isEmpty);
      expect(draft.kind, ScheduleTimingKind.once);
      expect(scheduleTimingOf(draft), isNull);
      expect(scheduleDraftIssue(draft), 'invalidStart');
    });

    test('非 daily 记录还原成 once', () {
      final ScheduleEditorDraft draft = scheduleDraftFromRecord(
        const ScheduleRecordLike(
          kind: 'at',
          title: '一次性',
          prompt: '跑一次',
          scheduledAt: '2026-09-19T01:30:00Z',
          targetKind: 'new_once',
          targetSessionId: '',
        ),
      );
      expect(draft.kind, ScheduleTimingKind.once);
      expect(scheduleTimingOf(draft)?['kind'], 'at');
    });

    test('daily 缺 time 时选时钟仍落在 dailyTime（不写进 start）', () {
      final ScheduleEditorDraft draft = scheduleAfterTimePick(
        const ScheduleEditorDraft(
          title: '任务',
          prompt: '内容',
          kind: ScheduleTimingKind.daily,
        ),
        '14:20:00',
      );
      expect(draft.dailyTime, '14:20');
      expect(draft.start, isEmpty);
      expect(draft.kind, ScheduleTimingKind.daily);
    });

    test('时间行文案按 kind 分支：daily 缺 time 不偷用 start 的时钟', () {
      expect(
        scheduleTimeRowText(
          start: '2026-09-19T09:00:00',
          dailyTime: '',
          kind: ScheduleTimingKind.daily,
        ),
        '',
      );
      expect(
        scheduleTimeRowText(
          start: '2026-09-19T09:00:00',
          dailyTime: '09:30',
          kind: ScheduleTimingKind.daily,
        ),
        '09:30:00',
      );
      expect(
        scheduleTimeRowText(
          start: '2026-09-19T09:00:00',
          dailyTime: '',
        ),
        '09:00:00',
      );
      // daily 不给秒列。
      expect(scheduleTimeRowShowsSeconds(dailyTime: '', kind: ScheduleTimingKind.daily), isFalse);
      expect(scheduleTimeRowShowsSeconds(dailyTime: ''), isTrue);
    });

    test('保存按钮的可点条件', () {
      expect(
        scheduleCanSave(
          dirty: true,
          valid: true,
          busy: false,
          conflict: false,
          executionActive: false,
          authoritative: true,
        ),
        isTrue,
      );
      expect(
        scheduleCanSave(
          dirty: false,
          valid: true,
          busy: false,
          conflict: false,
          executionActive: false,
          authoritative: true,
        ),
        isFalse,
      );
      expect(
        scheduleCanSave(
          dirty: true,
          valid: true,
          busy: false,
          conflict: true,
          executionActive: false,
          authoritative: true,
        ),
        isFalse,
      );
      expect(
        scheduleCanSave(
          dirty: true,
          valid: true,
          busy: false,
          conflict: false,
          executionActive: false,
          authoritative: false,
        ),
        isFalse,
      );
    });

    test('放弃可点：忙时不可点；已保存且无失败时不可点', () {
      expect(
        scheduleCanDiscard(dirty: false, busy: false, hasFailure: false),
        isFalse,
      );
      expect(
        scheduleCanDiscard(dirty: false, busy: false, hasFailure: true),
        isTrue,
      );
      expect(
        scheduleCanDiscard(dirty: true, busy: true, hasFailure: true),
        isFalse,
      );
    });

    test('按钮与提示文案取原版字典', () {
      expect(scheduleSaveButtonText(saving: false), '保存修改');
      expect(scheduleSaveButtonText(saving: true), '保存中…');
      expect(scheduleSaveNotice(dirty: true), '有未保存的修改');
      expect(scheduleSaveNotice(dirty: false), isEmpty);
    });

    test('日期行与时间行文案', () {
      expect(scheduleDateRowText('2026-09-19T09:00:00'), '2026/09/19');
      expect(
        scheduleTimeRowText(start: '2026-09-19T09:00:05', dailyTime: ''),
        '09:00:05',
      );
      expect(
        scheduleTimeRowText(start: '2026-09-19T09:00:00', dailyTime: '09:00'),
        '09:00:00',
      );
      expect(scheduleTimeRowShowsSeconds(dailyTime: ''), isTrue);
      expect(scheduleTimeRowShowsSeconds(dailyTime: '09:00'), isFalse);
    });

    test('选定日期写回 start，保留已有秒', () {
      expect(
        scheduleStartAfterDatePick('2026-09-19T09:00:05', '2026-10-01', dailyTime: ''),
        '2026-10-01T09:00:05',
      );
    });

    test('选定时间：每日规则只留前 5 位，其余接在日期后面', () {
      // 审计 round3 #91：规则形状由显式 kind 决定，不再靠 dailyTime 是否为空。
      final ScheduleEditorDraft daily = seed.copyWith(
        dailyTime: '09:00',
        kind: ScheduleTimingKind.daily,
      );
      final a = scheduleAfterTimePick(daily, '10:30:00');
      expect(a.dailyTime, '10:30');
      final b = scheduleAfterTimePick(seed, '10:30:00');
      expect(b.start, '2026-09-19T10:30:00');
    });

    test('执行位置菜单项：没有当前会话时不列当前关联会话', () {
      expect(scheduleTargetItems(''), <ScheduleTarget>[
        ScheduleTarget.newOnce,
        ScheduleTarget.newSession,
      ]);
      expect(scheduleTargetItems('session-1').first, ScheduleTarget.session);
    });

    test('执行位置名与 wire 取值', () {
      expect(scheduleTargetLabel(ScheduleTarget.session), '当前关联会话');
      expect(scheduleTargetLabel(ScheduleTarget.newOnce), '新建会话并复用');
      expect(scheduleTargetLabel(ScheduleTarget.newSession), '每次新建会话');
      expect(scheduleTargetWire(ScheduleTarget.newOnce), 'new_once');
      expect(scheduleTargetWire(ScheduleTarget.newSession), 'new');
    });
  });

  group('会话行时钟门控', () {
    test('运行中优先占槽', () {
      expect(
        scheduleLeadingSlot(
          settled: true,
          catalog: <ScheduleRecordView>[task(involved: <String>['s1'])],
          sessionId: 's1',
          running: true,
          busy: false,
        ),
        SessionLeadingSlot.running,
      );
    });

    test('有 active 任务且行空闲时画时钟', () {
      expect(
        scheduleLeadingSlot(
          settled: true,
          catalog: <ScheduleRecordView>[task(involved: <String>['s1'])],
          sessionId: 's1',
          running: false,
          busy: false,
        ),
        SessionLeadingSlot.clock,
      );
    });

    test('没有任务或读没落定时不画', () {
      expect(
        scheduleLeadingSlot(
          settled: true,
          catalog: const <ScheduleRecordView>[],
          sessionId: 's1',
          running: false,
          busy: false,
        ),
        SessionLeadingSlot.none,
      );
      expect(
        scheduleLeadingSlot(
          settled: false,
          catalog: <ScheduleRecordView>[task(involved: <String>['s1'])],
          sessionId: 's1',
          running: false,
          busy: false,
        ),
        SessionLeadingSlot.none,
      );
    });
  });

  group('hover 卡任务段', () {
    test('最多两条，逾期优先，剩下载成另有 N 个任务', () {
      final List<ScheduleRecordView> records = <ScheduleRecordView>[
        task(id: 'a', scheduledAt: '2026-09-19T09:00:00Z'),
        task(id: 'b', scheduledAt: '2026-09-19T06:00:00Z'),
        task(id: 'c', scheduledAt: '2026-09-19T07:00:00Z'),
      ];
      final int now = DateTime.parse('2026-09-19T07:30:00Z').millisecondsSinceEpoch;
      final slice = scheduleHoverSlice(records, now);
      expect(slice.shown.length, 2);
      expect(slice.omitted, 1);
      expect(slice.shown.first.id, 'b');
      expect(scheduleHoverMore(1), '另有 1 个任务');
      expect(scheduleMarkAria(3), '3 个自动化任务');
    });
  });

  group('创建卡模型', () {
    test('完整 rrule 结果窄化成任务', () {
      final Map<String, dynamic> result = <String, dynamic>{
        'id': 'schedule-9',
        'kind': 'rrule',
        'title': '每日摘要',
        'prompt': '汇总新文章',
        'scheduledAt': '2026-09-19T00:00:00Z',
        'rrule': 'DTSTART:20260919T000000',
      };
      expect(scheduleNarrowRecord(result), isNotNull);
      expect(scheduleNarrowRecord(result)!['title'], '每日摘要');
    });

    test('缺字段或规则不全返回 null', () {
      expect(scheduleNarrowRecord(<String, dynamic>{'kind': 'at'}), isNull);
      expect(
        scheduleNarrowRecord(<String, dynamic>{
          'id': 'x',
          'kind': 'weekly',
          'prompt': 'p',
          'scheduledAt': '2026-09-19T00:00:00Z',
          'time': '09:00:00',
        }),
        isNull,
      );
    });

    test('落定时没有任务就退回 wire 工具名', () {
      final ScheduleCardModel model = scheduleCreateCardModel(
        settled: true,
        argsRaw: '{}',
        toolName: 'schedule_create',
      );
      expect(model.task, isNull);
      expect(model.title, 'schedule_create');
      expect(model.output, isNull);
    });

    test('副行：删除写已删除', () {
      final Map<String, dynamic> at = <String, dynamic>{'kind': 'at'};
      expect(scheduleCardSubtitle(null, deleted: false), isNull);
      expect(scheduleCardSubtitle(at, deleted: true), '已删除');
      expect(scheduleCardSubtitle(at, deleted: false), '仅一次');
    });

    test('可打开：有任务且未删除', () {
      final Map<String, dynamic> at = <String, dynamic>{'kind': 'at'};
      expect(scheduleCardOpenable(at, deleted: false), isTrue);
      expect(scheduleCardOpenable(at, deleted: true), isFalse);
      expect(scheduleCardOpenable(null, deleted: false), isFalse);
      expect(scheduleCardOpenLabel('日报'), '打开任务详情：日报');
    });
  });
}