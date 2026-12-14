/// 会话头部「自动化任务目录」入口（原版 dsh-client-ui-schedule 的
/// ScheduleCatalogAction.tsx 与 ScheduleCatalogAction.module.css）。
///
/// 逐条照抄原版：
///   * `ui-schedule/src/client/ScheduleCatalogAction.tsx:40-42` —— 没有 schedule/list
///     权限就整件不挂（本端由调用方传 access）；
///   * `ui-schedule/src/client/ScheduleCatalogAction.tsx:75` —— 会话不是 open 状态就不挂
///     （visible）；
///   * `ui-schedule/src/client/ScheduleCatalogAction.tsx:75-79` —— 清单为空且读成功时
///     不挂，否则头部会闪一枚随后消失的胶囊（`:75` 的 visible 与 `:79` 的空表判据）；
///     读失败仍要挂着，好让入口给出「重试」；
///   * `ui-schedule/src/client/ScheduleCatalogAction.tsx:86-89` —— 图标入口的
///     无障碍名是唯一承载条数的地方：trigger.label / trigger.one / trigger.other
///     （`ui-schedule/src/client/locales.ts:12`、`:20-21`）；
///   * `ui-schedule/src/client/ScheduleCatalogAction.tsx:90-99` —— 只有一条且读已落定时，
///     入口直接打开详情，不出浮层；
///   * `ui-schedule/src/client/ScheduleCatalogAction.tsx:131-197` —— 浮层是一张 336 宽
///     清单：加载行、错误行 + 重试、逐条任务行（逾期行琥珀底）与删除按钮；
///   * CSS:1-36 —— 根节点左外边距 4；入口 28×28、圆角 28、label-tertiary，
///     hover/focus 换成 label-secondary + interactive-bg-hover，展开时保持 hover 底；
///   * CSS:41-72 —— 清单 padding 3、gap 1、圆角 16、specific-menu 底、阴影 prominent；
///   * CSS:74-192 —— 行 min-height 48、padding 10 12、圆角 10、竖排 gap 3；
///     标题 13/18；频率与下次运行 10/15 tertiary，逾期转 amber-600；
///     「下次运行」带绝对戳 + 括号里的相对距离
///     （`ui-schedule/src/client/ScheduleCatalogAction.tsx:172-180`）；
///     删除钮 20×20、圆角 6、label-secondary。
/// 文案：`ui-schedule/src/client/locales.ts:11-29` 的 zh 字典。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'motion.dart';
import 'schedule_format.dart';

// ------------------------------------------------------------------ 文案

/// `ui-schedule/src/client/locales.ts:11-29` 的 zh 字典（逐字照抄）。
class ScheduleCatalogCopy {
  ScheduleCatalogCopy._();

  static const String triggerLabel = '自动化任务';
  static const String listLoading = '正在加载自动化任务…';
  static const String listError = '无法加载自动化任务。';
  static const String listRetry = '重试';
  static const String deleteAction = '删除';
  static const String deletePending = '正在删除…';
  static const String listAria = '已开启的自动化任务';
  static const String nextRun = '下次运行';
}

/// 入口的无障碍名（原版 `ui-schedule/src/client/ScheduleCatalogAction.tsx:86-89`
/// + `ui-schedule/src/client/locales.ts:20-21`）。
String scheduleTriggerAria(int known) => known == 0
    ? ScheduleCatalogCopy.triggerLabel
    : '$known 个自动化任务';

/// 删除钮的无障碍名（`ui-schedule/src/client/locales.ts:18`）。
String scheduleDeleteAria(String title) => '删除自动化任务：$title';

/// 打开某一行的无障碍名（`ui-schedule/src/client/locales.ts:19`）。
String scheduleOpenAria(String title) => '打开自动化任务详情：$title';

// ------------------------------------------------------------------ 门控

/// 目录读的落定状态（原版 CatalogSnapshot.status，
/// `ui-schedule/src/client/ScheduleCatalogAction.tsx:49`）。
enum ScheduleCatalogStatus { loading, ready, error }

/// 入口显不显、直开还是展开（原版 `ui-schedule/src/client/ScheduleCatalogAction.tsx`
/// :40-41 / :75 / :75-79 / :94-99）。
enum ScheduleCatalogMode { hidden, openSole, expandable }

/// 当前会话的 active 任务条数（原版 selectSessionScheduleFacts(...).records.length，
/// `ui-schedule/src/client/ScheduleCatalogAction.tsx:50` / :86）。
int scheduleCatalogKnown(
  List<ScheduleRecordView> records,
  String? sessionId,
  ScheduleCatalogStatus status,
) {
  if (sessionId == null || sessionId.isEmpty) return 0;
  return scheduleSessionFacts(
    records,
    sessionId,
    // 读没落定时一律回答没有 active 任务（session-schedule-state.ts:50）。
    settled: status == ScheduleCatalogStatus.ready,
  ).records.length;
}

/// 计算入口模式。
///
/// [known] 是当前会话的 active 任务条数（原版 records.length，TSX:86）。
ScheduleCatalogMode scheduleCatalogMode({
  required bool access,
  required bool visible,
  required ScheduleCatalogStatus status,
  required int known,
}) {
  if (!access) return ScheduleCatalogMode.hidden;
  if (!visible) return ScheduleCatalogMode.hidden;
  if (known == 0 && status != ScheduleCatalogStatus.error) {
    return ScheduleCatalogMode.hidden;
  }
  if (status == ScheduleCatalogStatus.ready && known == 1) {
    return ScheduleCatalogMode.openSole;
  }
  return ScheduleCatalogMode.expandable;
}
// ------------------------------------------------------------------ 配色

/// --dsw-alias-state-warn-tertiary：亮是 amber-100 rgb(254,245,231)，
/// 暗是 amber-900 rgb(39,36,31)（design-platform.css:297 / :449）。
/// DshPalette 没有这一档，按 token 字面值写。
Color scheduleOverdueFill(DshPalette pal) =>
    pal.dark ? const Color(0xFF27241F) : const Color(0xFFFEF5E7);

/// --dsw-alias-state-warn-label：两套主题都是 amber-600 rgb(221,134,41)（:294 / :446）。
Color scheduleOverdueInk() => const Color(0xFFDD8629);

// ------------------------------------------------------------------ 部件

/// 会话头部的目录入口 + 就地展开的清单（原版 ScheduleCatalogAction.tsx:199-204）。
///
/// 展开态由调用方持有（原版 useState(open)，TSX:52；会话关掉时收起，TSX:68-71）。
class ScheduleCatalogAction extends StatefulWidget {
  const ScheduleCatalogAction({
    super.key,
    required this.pal,
    required this.mode,
    required this.records,
    required this.sessionId,
    required this.settled,
    required this.deleting,
    required this.onDelete,
    required this.onOpenTask,
    required this.onRetry,
    this.open = false,
    this.onOpenChanged,
    this.nowMs,
  });

  final DshPalette pal;

  /// 显不显、直开还是展开（[scheduleCatalogMode]）。
  final ScheduleCatalogMode mode;

  /// 全量目录（按会话再过滤，见 [sessionId] / [settled]）。
  final List<ScheduleRecordView> records;
  final String sessionId;

  /// 读有没有落定（原版 snapshot.settled，
/// `ui-schedule/src/client/session-schedule-state.ts:45` 的 `if (!snapshot.settled)`）。
  final bool settled;

  /// 正在删除的任务 id（原版 deleting，
  /// `ui-schedule/src/client/ScheduleCatalogAction.tsx:49` / :187）。
  final Set<String> deleting;

  final ValueChanged<String> onDelete;
  final ValueChanged<String> onOpenTask;
  final VoidCallback onRetry;

  /// 展开态（原版 useState(open)，TSX:52）。
  final bool open;
  final ValueChanged<bool>? onOpenChanged;

  /// 测试可注入的「现在」；缺省取 DateTime.now（原版 Date.now，TSX:61-66）。
  final int? nowMs;

  @override
  State<ScheduleCatalogAction> createState() => _ScheduleCatalogActionState();
}

class _ScheduleCatalogActionState extends State<ScheduleCatalogAction> {
  /// 展开时每秒刷新的「现在」：只让括号里的距离走字（原版 TSX:61-66）。
  int _nowMs = DateTime.now().millisecondsSinceEpoch;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _nowMs = widget.nowMs ?? _nowMs;
    if (widget.open) _startTick();
  }

  @override
  void didUpdateWidget(covariant ScheduleCatalogAction oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.open && !oldWidget.open) {
      _nowMs = widget.nowMs ?? DateTime.now().millisecondsSinceEpoch;
      _startTick();
    } else if (!widget.open && oldWidget.open) {
      _stopTick();
    }
  }

  @override
  void dispose() {
    _stopTick();
    super.dispose();
  }

  void _startTick() {
    _stopTick();
    _tick = Timer.periodic(const Duration(seconds: 1), (Timer t) {
      if (!mounted) return;
      setState(() => _nowMs = DateTime.now().millisecondsSinceEpoch);
    });
  }

  void _stopTick() {
    _tick?.cancel();
    _tick = null;
  }

  void _setOpen(bool open) {
    if (open) _nowMs = widget.nowMs ?? DateTime.now().millisecondsSinceEpoch;
    widget.onOpenChanged?.call(open);
  }

  /// 当前会话的 active 任务（原版 selectSessionScheduleFacts，TSX:50）。
  List<ScheduleRecordView> get _facts => scheduleSessionFacts(
        widget.records,
        widget.sessionId,
        settled: widget.settled,
      ).records;

  @override
  Widget build(BuildContext context) {
    if (widget.mode == ScheduleCatalogMode.hidden) return const SizedBox.shrink();
    final DshPalette pal = widget.pal;
    final List<ScheduleRecordView> facts = _facts;
    final List<ScheduleRecordView> rows = scheduleOrderRecords(facts, _nowMs);
    final int known = rows.length;
    final bool expandable =
        widget.mode == ScheduleCatalogMode.expandable || widget.open;
    // CSS:1-6：根节点 relative，左外边距 4（与左边的工具钮拉开一点）。
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          _trigger(pal, expandable: expandable, known: known),
          if (widget.open) _catalog(pal, rows),
        ],
      ),
    );
  }

  /// 28×28 的圆形图标入口（CSS:8-39：圆角 28、label-tertiary、图标 16）。
  Widget _trigger(DshPalette pal, {required bool expandable, required int known}) {
    final bool open = widget.open;
    return Semantics(
      button: true,
      label: scheduleTriggerAria(known),
      child: Pressable(
        scale: 0.94,
        enableHaptic: false,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            // TSX:119-126：可展开就切展开；不可展开且只有一条时直开详情。
            if (expandable) {
              _setOpen(!open);
              return;
            }
            final List<ScheduleRecordView> facts = _facts;
            if (facts.length == 1) widget.onOpenTask(facts.first.id);
          },
          child: Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              // CSS:25-28 / :212-214：hover 与展开都给 interactive-bg-hover。
              color: open ? pal.interactiveHover : Colors.transparent,
              borderRadius: BorderRadius.circular(28),
            ),
            child: Icon(
              Icons.schedule,
              size: 16,
              color: open ? pal.labelSecondary : pal.labelTertiary,
            ),
          ),
        ),
      ),
    );
  }

  /// 清单（CSS:41-72：336 宽、padding 3、圆角 16、阴影 prominent）。
  ///
  /// 原版是锚在入口下方 5px 的浮层（CSS:45）；手机上没有浮窗锚点，
  /// 这里就地接在入口下方展开。
  Widget _catalog(DshPalette pal, List<ScheduleRecordView> rows) {
    final double vw = MediaQuery.sizeOf(context).width;
    final double maxWidth = vw > 32 ? vw - 32 : vw;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 420),
      child: Container(
        width: maxWidth < 336 ? maxWidth : 336,
        padding: const EdgeInsets.all(3),
        margin: const EdgeInsets.only(top: 5),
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
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              // TSX:140-144：读的状态行只在这张清单本来就没有任务时出现。
              if (rows.isEmpty && widget.mode == ScheduleCatalogMode.expandable &&
                  !widget.settled)
                _noticeRow(pal, ScheduleCatalogCopy.listLoading),
              if (rows.isEmpty && widget.mode == ScheduleCatalogMode.expandable &&
                  widget.settled)
                _noticeRow(pal, ScheduleCatalogCopy.listError, onRetry: widget.onRetry),
              for (final ScheduleRecordView task in rows) _taskRow(pal, task),
            ],
          ),
        ),
      ),
    );
  }

  /// 状态 / 错误行（CSS:74-85 的行几何；读失败时带「重试」，TSX:141-144）。
  Widget _noticeRow(DshPalette pal, String text, {VoidCallback? onRetry}) {
    final VoidCallback? retry = onRetry;
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      alignment: Alignment.centerLeft,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 13,
                height: 18 / 13,
                color: pal.labelSecondary,
              ),
            ),
          ),
          if (retry != null)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: retry,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Text(
                  ScheduleCatalogCopy.listRetry,
                  style: TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    fontWeight: FontWeight.w500,
                    color: pal.businessPrimary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 一条任务（CSS:74-192）：min-height 48、padding 10 12、圆角 10、
  /// 逾期行琥珀底（CSS:99-107）；标题 13/18，频率与下次运行 10/15。
  Widget _taskRow(DshPalette pal, ScheduleRecordView task) {
    final bool overdue = _overdue(task);
    final Color metaInk = overdue ? scheduleOverdueInk() : pal.labelTertiary;
    final ({String absolute, String relative}) next =
        scheduleNextRunParts(scheduleTaskNextRunAt(task), _nowMs);
    final bool deleting = widget.deleting.contains(task.id);
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      margin: const EdgeInsets.only(top: 1),
      decoration: BoxDecoration(
        color: overdue ? scheduleOverdueFill(pal) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // TSX:155-181：整行的开者是标题（原版 ::after 铺满整行），
          // 这里用整块的 InkWell 承担同一语义。
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => widget.onOpenTask(task.id),
              child: Semantics(
                button: true,
                label: scheduleOpenAria(scheduleTaskName(task)),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        scheduleTaskName(task),
                        style: TextStyle(
                          fontSize: 13,
                          height: 18 / 13,
                          color: pal.labelPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        scheduleFrequencyLabel(task),
                        style: TextStyle(
                          fontSize: 10,
                          height: 15 / 10,
                          color: metaInk,
                        ),
                      ),
                      const SizedBox(height: 3),
                      // TSX:172-180：「下次运行 绝对戳 括号距离」。
                      Text(
                        '${ScheduleCatalogCopy.nextRun} '
                        '${next.absolute} ${next.relative}',
                        style: TextStyle(
                          fontSize: 10,
                          height: 15 / 10,
                          color: metaInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // 删除钮（CSS:179-209：20×20、圆角 6、label-secondary；删除中禁用，
          // title 换成 delete.pending，TSX:182-191）。
          Padding(
            padding: const EdgeInsets.only(top: 10, right: 4),
            child: Tooltip(
              message: deleting
                  ? ScheduleCatalogCopy.deletePending
                  : ScheduleCatalogCopy.deleteAction,
              child: Semantics(
                button: true,
                label: scheduleDeleteAria(scheduleTaskName(task)),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: deleting ? null : () => widget.onDelete(task.id),
                  child: Container(
                    width: 20,
                    height: 20,
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.delete_outline,
                      size: 14,
                      color: deleting ? pal.labelCaption : pal.labelSecondary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 逾期判定（原版 TSX:147：Date.parse(nextRunAt) <= now）。
  bool _overdue(ScheduleRecordView task) {
    final DateTime? at = DateTime.tryParse(scheduleTaskNextRunAt(task));
    if (at == null) return false;
    return at.millisecondsSinceEpoch <= _nowMs;
  }
}
