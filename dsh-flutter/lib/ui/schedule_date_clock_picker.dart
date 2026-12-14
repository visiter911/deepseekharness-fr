/// 运行时间的两列弹出选择器：日历（年/月/日）与时/分/秒三列。
///
/// 逐条照抄原版 dsh-client-ui-schedule/src/client/DatePicker.tsx 与
/// ClockPicker.tsx（面板内容、键盘行为）以及它们的 module.css 尺寸：
///   * DatePicker.tsx:52-95 —— viewOf / daysIn / shiftMonth / isoOf 四个纯函数；
///   * DatePicker.tsx:120-228 —— 月份标题、周几表头、7 列网格、今天细环、选中填充；
///   * DatePicker.tsx:154-165 —— Enter/空格选定、方向键在月内移动一格；
///   * DatePicker.module.css:2-7, 16-37, 56-110 —— 面板 232 宽、内边距 8、间距 4/2，
///     导航键 26×26 圆角 8，表头 22 高 11px，日格 28 高圆角 8 13px；
///   * ClockPicker.tsx:19-63 —— padded / 三列(24,60,60) / clockBase / columnIndex；
///   * ClockPicker.tsx:142-185 —— 选定一格、左右换列、Home/End、上下走一格；
///   * ClockPicker.module.css:2-59 —— 面板横排、间距 2、内边距 3，列宽 52、
///     选项最小高 32 圆角 10 13px、选中用 ghost-active 填充。
///
/// 原版的触发按钮（只读值 + 右侧图标）由 TaskEditorFields.tsx:214-235 渲染，
/// 本端在 schedule_editor_fields.dart 里。
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import '../dsh/theme.dart';
import 'schedule_format.dart' show kScheduleWeekdayNames;

// ------------------------------------------------------------------ 日历纯函数

/// 面板打开时的年月日（原版 DatePicker.tsx:38-59 的 MonthView / viewOf）。
///
/// 不是合法 ISO 日期就落在今天（同 :54-57）。month 是零基。
({int year, int month, int day}) scheduleDateView(String date, DateTime today) {
  final RegExpMatch? m = RegExp(r'(\d{4})-(\d{2})-(\d{2})').firstMatch(date);
  if (m == null) {
    return (year: today.year, month: today.month - 1, day: today.day);
  }
  return (
    year: int.tryParse(m.group(1) ?? '') ?? today.year,
    month: (int.tryParse(m.group(2) ?? '') ?? 1) - 1,
    day: int.tryParse(m.group(3) ?? '') ?? 1,
  );
}

/// 某月的天数（原版 DatePicker.tsx:71-73 的 daysIn：下月第 0 天）。
///
/// 原版用 `new Date(Date.UTC(y, m + 1, 0)).getUTCDate()`；Dart 的同形调用实测
/// 会落到当月最后一天（不是上月末），所以这里按公历直接算长度，结果与原版一致。
int scheduleDaysInMonth(int year, int month) {
  bool leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
  const List<int> lengths = <int>[31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  final int month0 = ((month % 12) + 12) % 12;
  if (month0 == 1 && leap) return 29;
  return lengths[month0];
}

/// 同一天换到另一个月，日期夹到该月长度（原版 DatePicker.tsx:81-85 的 shiftMonth）。
({int year, int month, int day}) scheduleShiftMonth(
  ({int year, int month, int day}) view,
  int step,
) {
  final int months = view.year * 12 + view.month + step;
  final int year = (months / 12).floor();
  final int month = months - year * 12;
  final int last = scheduleDaysInMonth(year, month);
  return (year: year, month: month, day: view.day > last ? last : view.day);
}

/// 某年某月某日的 ISO 文本，month 零基（原版 DatePicker.tsx:93-95 的 isoOf）。
String scheduleIsoOf(int year, int month, int day) =>
    '${_pad(year, 4)}-${_pad(month + 1, 2)}-${_pad(day, 2)}';

String _pad(int value, int width) {
  String text = value.toString();
  while (text.length < width) {
    text = '0$text';
  }
  return text;
}

/// 某月的网格：首格前的空格数、当月天数、总格数（原版 DatePicker.tsx:167-171）。
///
/// 周一在最左（`(getUTCDay() + 6) % 7`，同 :168），所以周日落在第 7 列；
/// 总格数补到整周（同 :170）。
({int offset, int days, int cellCount}) scheduleMonthGrid(int year, int month) {
  final int first = DateTime.utc(year, month + 1, 1).weekday;
  final int offset = first - 1;
  final int days = scheduleDaysInMonth(year, month);
  final int cellCount = ((offset + days + 6) ~/ 7) * 7;
  return (offset: offset, days: days, cellCount: cellCount);
}

/// 方向键在月内移动的天数（原版 DatePicker.tsx:33-35 的 STEP_BY_KEY）。
int scheduleDateStep(Set<LogicalKeyboardKey> keys) {
  if (keys.contains(LogicalKeyboardKey.arrowLeft)) return -1;
  if (keys.contains(LogicalKeyboardKey.arrowRight)) return 1;
  if (keys.contains(LogicalKeyboardKey.arrowUp)) return -7;
  if (keys.contains(LogicalKeyboardKey.arrowDown)) return 7;
  return 0;
}

// ---------------------------------------------------------------- 时钟纯函数

/// 补零到两位的选项表（原版 ClockPicker.tsx:19-21 的 padded）。
List<String> schedulePadded(int count) => <String>[
  for (int i = 0; i < count; i++) i < 10 ? '0$i' : '$i',
];

/// 三列：时(24)、分(60)、秒(60)（原版 ClockPicker.tsx:24-28 的 COLUMNS；
/// 列名取 task-manager-locales.ts:273-275 的 timing.hour/minute/second）。
final List<({String label, List<String> options})> kScheduleClockColumns =
    <({String label, List<String> options})>[
      (label: '时', options: schedulePadded(24)),
      (label: '分', options: schedulePadded(60)),
      (label: '秒', options: schedulePadded(60)),
];

/// 选定值叠上去的 HH:MM:SS 底子（原版 ClockPicker.tsx:42-45 的 clockBase）：
/// 没有秒补 :00，整段没有时钟就从 00:00:00 起算。
String scheduleClockBase(String value) {
  final RegExpMatch? m = RegExp(r'(\d{2}):(\d{2})(?::(\d{2}))?').firstMatch(value);
  if (m == null) return '00:00:00';
  final String seconds = m.group(3) ?? '00';
  return '${m.group(1)}:${m.group(2)}:$seconds';
}

/// 某列当前值在选项表里的下标（原版 ClockPicker.tsx:59-63 的 columnIndex）。
int scheduleClockColumnIndex(String clock, int column) {
  final List<String> options = kScheduleClockColumns[column].options;
  final int start = column == 0 ? 0 : column * 3;
  final String slice = clock.length >= start + 2 ? clock.substring(start, start + 2) : '';
  final int index = options.indexOf(slice);
  return index < 0 ? 0 : index;
}

/// 点一格后得到的完整时钟（原版 ClockPicker.tsx:142-147 的 pick）：只换该列。
String scheduleClockPick(String value, int column, String option) {
  final String base = scheduleClockBase(value);
  final List<String> parts = <String>[
    base.substring(0, 2),
    base.substring(3, 5),
    base.substring(6, 8),
  ];
  parts[column] = option;
  return parts.join(':');
}

/// 上下走一格（原版 ClockPicker.tsx:176-185）：夹在 [0, count-1]。
int scheduleClockMove(int index, int step, int count) {
  final int next = index + step;
  if (next < 0) return 0;
  if (next > count - 1) return count - 1;
  return next;
}

/// 左右换列（原版 ClockPicker.tsx:166-175）：列宽不同，行号夹进目标列。
({int column, int index})? scheduleClockCrossColumn(
  int column,
  int index,
  int step,
  int visibleColumns,
) {
  final int target = column + step;
  if (target < 0 || target >= visibleColumns) return null;
  final int count = kScheduleClockColumns[target].options.length;
  return (column: target, index: index > count - 1 ? count - 1 : index);
}

// ------------------------------------------------------------------ 面板壳

/// 一个选定结果：日期写回 YYYY-MM-DD，时钟写回 HH:MM:SS。
typedef SchedulePickerCallback = void Function(String value);

/// 面板外壳（原版 PickerPopover.module.css:3-33）：圆角 16、
/// `--dsw-specific-menu` 底面、0.5px border-l1 描边、最宽 100vw-24px。
///
/// 锚定与「点外面关闭」由调用方（schedule_picker_shell.dart）负责。
class SchedulePickerPanel extends StatelessWidget {
  const SchedulePickerPanel({
    super.key,
    required this.pal,
    required this.label,
    required this.child,
    this.width,
  });

  final DshPalette pal;

  /// 面板的无障碍名（原版 aria-label：日期用 timing.date，时钟用 timing.time）。
  final String label;
  final Widget child;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final double vw = MediaQuery.sizeOf(context).width;
    final double vh = MediaQuery.sizeOf(context).height;
    return Container(
      width: width,
      constraints: BoxConstraints(
        maxWidth: vw > 24 ? vw - 24 : vw,
        maxHeight: vh > 24 ? vh - 24 : vh,
      ),
      decoration: BoxDecoration(
        color: pal.menuSurface,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        boxShadow: <BoxShadow>[
          BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
          const BoxShadow(
            color: Color(0x0A000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
          const BoxShadow(color: Color(0x0D000000), blurRadius: 20),
        ],
      ),
      child: Semantics(label: label, container: true, child: child),
    );
  }
}

/// 选定日的格子样式：选中用 ghost-active 填充 + 1px 内描边，今天用 0.5px 细环
/// （原版 DatePicker.module.css:99-107）。
BoxDecoration scheduleDayCellDecoration(DshPalette pal, {
  required bool today,
  required bool selected,
}) {
  return BoxDecoration(
    color: selected ? ghostActiveFill(pal) : Colors.transparent,
    borderRadius: BorderRadius.circular(8),
    boxShadow: <BoxShadow>[
      if (selected) BoxShadow(color: ghostActiveBorder(pal), spreadRadius: 1),
      if (!selected && today) BoxShadow(color: pal.borderL3, spreadRadius: 0.5),
    ],
  );
}

/// --dsw-alias-button-ghost-active-fill：亮 neutral-bluish-100、暗 neutral-bluish-750
/// （design-platform.css:210 / :362）。DshPalette 没有这一档，按 token 字面值写
/// （rgb(67,69,74)，theme.dart 里没有 nb750 常量）。
Color ghostActiveFill(DshPalette pal) =>
    pal.dark ? const Color(0xFF43454A) : DshColors.nb100;

/// --dsw-alias-button-ghost-active-border：亮 neutral-bluish-500、暗 neutral-bluish-600
/// （design-platform.css:209 / :361）。
Color ghostActiveBorder(DshPalette pal) =>
    pal.dark ? DshColors.nb600 : DshColors.nb500;

// ------------------------------------------------------------------ 日历面板

/// 月历面板（原版 DatePicker.tsx:120-228）。
class ScheduleDatePicker extends StatefulWidget {
  const ScheduleDatePicker({
    super.key,
    required this.pal,
    required this.value,
    required this.onPick,
    this.today,
  });

  final DshPalette pal;

  /// 暂存的 ISO 日期（YYYY-MM-DD）。
  final String value;

  /// 选中某天：只回 ISO 文本，不做确认（原版 onPick）。
  final SchedulePickerCallback onPick;

  /// 今天（测试可注入；原版取 `new Date()`）。
  final DateTime? today;

  @override
  State<ScheduleDatePicker> createState() => _ScheduleDatePickerState();
}

class _ScheduleDatePickerState extends State<ScheduleDatePicker> {
  late ({int year, int month, int day}) _view;

  @override
  void initState() {
    super.initState();
    _view = scheduleDateView(widget.value, widget.today ?? DateTime.now());
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final DateTime today = widget.today ?? DateTime.now();
    final String todayIso =
        scheduleIsoOf(today.year, today.month - 1, today.day);
    final String monthTitle = '${_view.year}年${_view.month + 1}月';
    final ({int offset, int days, int cellCount}) grid =
        scheduleMonthGrid(_view.year, _view.month);
    final int weeks = grid.cellCount ~/ 7;
    return SizedBox(
      width: 232,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _head(pal, monthTitle),
            const SizedBox(height: 4),
            Row(
              children: <Widget>[
                for (final String name in kScheduleWeekdayNames)
                  Expanded(
                    child: SizedBox(
                      height: 22,
                      child: Center(
                        child: Text(
                          name,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.6,
                            color: pal.labelTertiary,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 2),
            for (int week = 0; week < weeks; week++)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Row(
                  children: <Widget>[
                    for (int column = 0; column < 7; column++)
                      Expanded(
                        child: _cell(
                          week * 7 + column - grid.offset + 1,
                          grid.days,
                          todayIso,
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 标题行：26×26 的两个导航键 + 居中的年月（原版 DatePicker.module.css:9-37）。
  Widget _head(DshPalette pal, String title) {
    return Row(
      children: <Widget>[
        _nav(pal, Icons.chevron_left, -1),
        Expanded(
          child: Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, height: 1.6, color: pal.labelPrimary),
          ),
        ),
        _nav(pal, Icons.chevron_right, 1),
      ],
    );
  }

  Widget _nav(DshPalette pal, IconData icon, int step) {
    return SizedBox(
      width: 26,
      height: 26,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => setState(() => _view = scheduleShiftMonth(_view, step)),
        child: Icon(icon, size: 14, color: pal.labelSecondary),
      ),
    );
  }

  /// 一格：本月之外是 28 高的空占位（原版 DatePicker.module.css:109-111）。
  Widget _cell(int day, int days, String todayIso) {
    if (day < 1 || day > days) return const SizedBox(height: 28);
    final DshPalette pal = widget.pal;
    final String iso = scheduleIsoOf(_view.year, _view.month, day);
    return SizedBox(
      height: 28,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => _pick(day),
        child: Container(
          alignment: Alignment.center,
          decoration: scheduleDayCellDecoration(
            pal,
            today: iso == todayIso,
            selected: iso == widget.value,
          ),
          child: Text(
            day.toString(),
            style: TextStyle(
              fontSize: 13,
              height: 1.6,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              color: pal.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }

  /// 选定：把视图停在这一天，并回写 ISO（原版 DatePicker.tsx:144-147）。
  void _pick(int day) {
    setState(() => _view = (year: _view.year, month: _view.month, day: day));
    widget.onPick(scheduleIsoOf(_view.year, _view.month, day));
  }
}

// ------------------------------------------------------------------ 时钟面板

/// 三列时钟面板（原版 ClockPicker.tsx:102-217）。
///
/// seconds 为 false 时只给时、分两列（原版 :88-92：每日规则只写时分，
/// 秒列隐藏，但已选的秒仍保留在写回值里）。
class ScheduleClockPicker extends StatefulWidget {
  const ScheduleClockPicker({
    super.key,
    required this.pal,
    required this.value,
    required this.onPick,
    this.seconds = true,
  });

  final DshPalette pal;
  final String value;
  final SchedulePickerCallback onPick;
  final bool seconds;

  @override
  State<ScheduleClockPicker> createState() => _ScheduleClockPickerState();
}

class _ScheduleClockPickerState extends State<ScheduleClockPicker> {
  int _column = 0;
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _index = scheduleClockColumnIndex(scheduleClockBase(widget.value), 0);
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final int visible = widget.seconds ? 3 : 2;
    return Padding(
      padding: const EdgeInsets.all(3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (int column = 0; column < visible; column++)
            Padding(
              padding: EdgeInsets.only(left: column == 0 ? 0 : 2),
              child: SizedBox(
                width: 52,
                child: ConstrainedBox(
                  // 原版 max-height: min(216px, calc(100dvh - 30px))。
                  constraints: BoxConstraints(maxHeight: _columnMaxHeight(context)),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        for (int index = 0;
                            index < kScheduleClockColumns[column].options.length;
                            index++)
                          _ClockOption(
                            key: ValueKey<String>('$column:$index'),
                            pal: pal,
                            text: kScheduleClockColumns[column].options[index],
                            selected: scheduleClockSelected(
                              widget.value,
                              column,
                              kScheduleClockColumns[column].options[index],
                            ),
                            focused: column == _column && index == _index,
                            onTap: () => _pick(
                              column,
                              index,
                              kScheduleClockColumns[column].options[index],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  double _columnMaxHeight(BuildContext context) {
    final double vh = MediaQuery.sizeOf(context).height;
    final double byViewport = vh - 30;
    if (byViewport < 0) return 0;
    return byViewport < 216 ? byViewport : 216;
  }

  /// 选定：回写完整时钟并把光标移过去（原版 ClockPicker.tsx:142-147）。
  void _pick(int column, int index, String option) {
    setState(() {
      _column = column;
      _index = index;
    });
    widget.onPick(scheduleClockPick(widget.value, column, option));
  }
}

/// 某一列的这一格是否就是当前值（原版 ClockPicker.tsx:108, 206-208）。
bool scheduleClockSelected(String value, int column, String option) {
  final String base = scheduleClockBase(value);
  final int start = column == 0 ? 0 : column * 3;
  return base.length >= start + 2 && base.substring(start, start + 2) == option;
}

/// 一格时钟值（原版 ClockPicker.module.css:21-34、54-59）。
class _ClockOption extends StatelessWidget {
  const _ClockOption({
    super.key,
    required this.pal,
    required this.text,
    required this.selected,
    required this.focused,
    required this.onTap,
  });

  final DshPalette pal;
  final String text;
  final bool selected;
  final bool focused;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? ghostActiveFill(pal) : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          boxShadow: <BoxShadow>[
            if (selected) BoxShadow(color: ghostActiveBorder(pal), spreadRadius: 1),
          ],
        ),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            height: 1.6,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            color: pal.labelPrimary,
            fontWeight: focused ? FontWeight.w500 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}