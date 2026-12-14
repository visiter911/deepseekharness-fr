/// 门控与段落：会话行时钟标记、hover 卡任务段。
///
/// 逐条照抄原版 dsh-client-ui-schedule/src/client：
///   * SessionScheduleMark.tsx:43-57 —— 有 active 任务才挂；16px 图标；
///     点了不激活会话（stopPropagation）；无障碍名带条数。
///   * SessionScheduleMark.module.css:3-11, 27-77 —— 16×20 槽、12px 图标段、
///     两行任务文本、剩余条数行。
///   * SessionScheduleHover.tsx:48-77 —— 最多两条，逾期优先；
///     「另有 N 个任务」。
///   * locales.ts:27-28 —— mark.aria / hover.more 文案。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'schedule_format.dart';

/// 会话行时钟标记的无障碍名（原版 mark.aria，locales.ts:27）。
String scheduleMarkAria(int count) => '$count 个自动化任务';

/// hover 卡的「另有 N 个任务」（原版 hover.more，locales.ts:28）。
String scheduleHoverMore(int count) => '另有 $count 个任务';

/// hover 卡该显示哪几条：先排序，再截到 SESSION_HOVER_TASK_LIMIT，
/// 并给出被省略的条数（原版 SessionScheduleHover.tsx:51-53）。
({List<ScheduleRecordView> shown, int omitted}) scheduleHoverSlice(
  List<ScheduleRecordView> records,
  int nowMs,
) {
  final List<ScheduleRecordView> ordered = scheduleOrderRecords(records, nowMs);
  final int shownCount =
      ordered.length > kSessionHoverTaskLimit
          ? kSessionHoverTaskLimit
          : ordered.length;
  return (
    shown: ordered.sublist(0, shownCount),
    omitted: ordered.length - shownCount,
  );
}

/// 会话行首应当画什么（原版 SessionScheduleMark.tsx:44-45 与行自身的状态槽，
/// 见 session_drawer.dart:760 的 _StatusSlot）。
///
/// 原版只在行自身状态为 idle 时才把 16px 槽让给时钟标记，审批、新消息、
/// 运行中都要先占同一个槽（SessionScheduleMark.tsx 文件头 5-9 行）。
enum SessionLeadingSlot { none, clock, running }

/// 计算行首槽的占用者。
///
/// [settled]、[sessionId]、[catalog] 给出这一行的 active 任务事实；
/// [running] 是行自身的运行状态；[busy] 是该行的审批/未读等更高优先级状态。
SessionLeadingSlot scheduleLeadingSlot({
  required bool settled,
  required List<ScheduleRecordView> catalog,
  required String sessionId,
  required bool running,
  required bool busy,
}) {
  if (busy || running) return SessionLeadingSlot.running;
  final ({bool hasActive, List<ScheduleRecordView> records}) facts =
      scheduleSessionFacts(catalog, sessionId, settled: settled);
  if (!facts.hasActive) return SessionLeadingSlot.none;
  return SessionLeadingSlot.clock;
}

/// 会话行首的 16×20 时钟槽（原版 SessionScheduleMark.tsx:45-58 + CSS:3-11）。
class SessionScheduleMark extends StatelessWidget {
  const SessionScheduleMark({
    super.key,
    required this.pal,
    required this.count,
  });

  final DshPalette pal;

  /// 该会话的 active 任务条数（原版 facts.records.length）。
  final int count;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: scheduleMarkAria(count),
      child: SizedBox(
        width: 16,
        height: 20,
        child: Center(
          child: Icon(Icons.schedule, size: 14, color: pal.labelTertiary),
        ),
      ),
    );
  }
}

/// hover 卡的任务段（原版 SessionScheduleHover.tsx:54-77 + CSS:14-66）。
class SessionScheduleHoverSection extends StatelessWidget {
  const SessionScheduleHoverSection({
    super.key,
    required this.pal,
    required this.records,
    required this.nowMs,
  });

  final DshPalette pal;
  final List<ScheduleRecordView> records;

  /// hover 卡打开那一刻的时刻（原版 useState(() => Date.now())，同 :49）。
  final int nowMs;

  @override
  Widget build(BuildContext context) {
    if (records.isEmpty) return const SizedBox.shrink();
    final ({List<ScheduleRecordView> shown, int omitted}) slice =
        scheduleHoverSlice(records, nowMs);
    final List<Widget> rows = <Widget>[
      for (final ScheduleRecordView task in slice.shown)
        _taskRow(task, nowMs),
    ];
    if (slice.omitted > 0) {
      rows.add(
        Text(
          scheduleHoverMore(slice.omitted),
          style: TextStyle(
            fontSize: 12,
            height: 16,
            color: _tertiary(pal),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final Widget row in rows)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: row),
      ],
    );
  }

  Widget _taskRow(ScheduleRecordView task, int nowMs) {
    final ({String absolute, String relative}) next =
        scheduleNextRunParts(scheduleTaskNextRunAt(task), nowMs);
    final String timing =
        '${scheduleFrequencyLabel(task)} · ${next.absolute} ${next.relative}';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: SizedBox(
            height: 16,
            child: Icon(Icons.schedule, size: 12, color: _secondary(pal)),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                scheduleTaskName(task),
                style: TextStyle(
                  fontSize: 12,
                  height: 16,
                  color: _primary(pal),
                ),
              ),
              Text(
                timing,
                style: TextStyle(
                  fontSize: 12,
                  height: 16,
                  color: _secondary(pal),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// hover 卡的三档墨色取自 --dsw-alias-hovercard-label-*（design-platform.css:227-229）：
// primary = neutral-bluish-00、secondary = bluish-300、tertiary = bluish-400。
// DshPalette 没有这三档，按 token 字面值写。
Color _primary(DshPalette pal) =>
    pal.dark ? DshColors.nb00 : DshColors.nb00;

Color _secondary(DshPalette pal) => const Color(0xFFCFD3D6);

Color _tertiary(DshPalette pal) => const Color(0xFFADB2B8);