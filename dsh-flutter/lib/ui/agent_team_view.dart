/// 任务板（Agent Teams）渲染层，逐条照抄桌面版
/// `@deepseek-ai/dsh-client-ui-agent-team`（8 文件 654 行）的 TSX 与 module.css。
///
/// 原版这个包只做一件事：把 Lead 会话 `agentTeam` 投影里的共享任务**只读**列出。
/// 它**没有**看板列（没有按状态分列）、没有卡片、没有操作按钮 —— 整块是一个
/// 标题行 + 垂直列表，每行「状态点 + 标题 + chevron」，点开是「描述 + 负责人」。
/// 本文件严格按这个形状实现，不自创列/卡片/按钮（原版 TSX 里也没有）。
///
/// 数据源：原版 `useProjection('agentTeam')`，宿主投影类型见
/// `dsh-agent-team/src/types.ts:98-102` 的 `TeamProjection`。**本机内核没有
/// agent-team 工具**（`dsh-core-cpp/src` 里 grep 不到 team_task / agentTeam），
/// 所以这里做成完全由外部传入投影的纯展示组件：没有数据就是 null，整块不画。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'dsh_switch.dart';
import 'motion.dart';

// =============================================================================
// 文案（逐字取自原版 locale，中文键源在
// dsh-client-ui-agent-team/src/client/locales.ts:7-38）
// =============================================================================

/// 团队面板文案表（中文）。
///
/// 原版把文案放进 locale namespace `agent-team`（locales.ts:4 的 NS），
/// 组件只经 t(key, vars) 取；这里照同样的做法收成一张表，
/// 默认值就是 locales.ts:7-38 的 zh 字典原文，一个字都没改。
@immutable
class TeamStrings {
  const TeamStrings();

  // ---- 进度（locales.ts:8-10）----
  String get progressCompletedTemplate => '{count} 已完成';
  String get progressActiveTemplate => '{count} 进行中';
  String get progressPendingTemplate => '{count} 待处理';

  // ---- 面板（locales.ts:16,27-37）----
  /// 段标题的 aria-label（trigger，locales.ts:16：'任务板'）。
  String get trigger => '任务板';

  /// 段落标题（tasks，locales.ts:31：'共享任务'）。
  String get tasks => '共享任务';

  /// 负责人标签（owner，locales.ts:32）。
  String get owner => '负责人';

  /// 未分配（unowned，locales.ts:33）。
  String get unowned => '未分配';

  /// 阻塞态的无障碍名（blocked，locales.ts:34）。
  String get blocked => '被依赖阻塞';

  String get statusPending => '待处理'; // locales.ts:35
  String get statusInProgress => '进行中'; // locales.ts:36
  String get statusCompleted => '已完成'; // locales.ts:37

  /// 坏记录提示（failure，locales.ts:29）。全角冒号是原版原文。
  String get failureTemplate => '任务记录无效：{message}';

  // ---- /team 命令行（locales.ts:11-15）----
  String get commandTitle => '智能体团队协作';
  String get commandRunning => '执行中';
  String get commandDone => '已完成';
  String get commandFailed => '执行失败';
  String get commandFailedReasonTemplate => '执行失败：{reason}';

  // ---- 模式开关（locales.ts:17-20）----
  String get modeLabel => '启用智能体团队协作';
  String get modeInfoLabel => '关于智能体团队协作';
  String get modeDescription =>
      '通过共享任务板协调多个智能体的分工与进度，复杂任务表现更佳，token 开销也相应更高。';
  String get modeFailedTemplate => '无法确认智能体团队协作设置已保存，请重试：{message}';

  // ---- 停用确认（locales.ts:21-26）----
  String get disableTitle => '确认停用智能体团队协作？';
  String get disableDescription => '对话过程中停用智能体团队协作，将停止共享任务工具和团队协调指令。';
  String get disableWarning =>
      '停用后可能影响缓存复用、增加后续 token 用量与开销，并影响当前任务的协作效果。';
  String get disableCancel => '取消';
  String get disableConfirm => '确认停用';
  String get disableClose => '关闭';

  /// 把 {name} 占位符换成值（原版的插值口径）。
  static String format(String template, String name, Object value) =>
      // '$name' 是不带花括号的简单插值，两侧的 { } 是字面量 → '{count}'。
      template.replaceAll('{$name}', value.toString());

  /// 进度片段：t('progress.completed', { count })。
  String progressCompleted(int count) =>
      format(progressCompletedTemplate, 'count', count);
  String progressActive(int count) =>
      format(progressActiveTemplate, 'count', count);
  String progressPending(int count) =>
      format(progressPendingTemplate, 'count', count);

  /// 坏记录整句：t('failure', { message })。
  String failure(String message) => format(failureTemplate, 'message', message);

  /// 执行失败整句：t('command.failedReason', { reason })。
  String commandFailedReason(String reason) =>
      format(commandFailedReasonTemplate, 'reason', reason);

  /// 保存失败整句：t('mode.failed', { message })。
  String modeFailed(String message) =>
      format(modeFailedTemplate, 'message', message);
}

/// 状态 -> 文案（原版 statusKeys，ui-agent-team/src/client/TeamBoard.tsx:35-37）。
String teamStatusLabel(TeamTaskStatus status, TeamStrings t) {
  switch (status) {
    case TeamTaskStatus.pending:
      return t.statusPending;
    case TeamTaskStatus.inProgress:
      return t.statusInProgress;
    case TeamTaskStatus.completed:
      return t.statusCompleted;
    case TeamTaskStatus.deleted:
      // 原版 VisibleTask 把 deleted 排除在类型之外，永远到不了这里；
      // 为 Dart 枚举的穷尽性保留分支，不会被渲染到。
      return t.statusCompleted;
  }
}

// =============================================================================
// 数据模型（照 dsh-agent-team/src/types.ts:60-102 与 task-view.ts:35-56）
// =============================================================================

/// 任务生命周期（types.ts:61 的 TeamTaskStatus）。
enum TeamTaskStatus {
  pending('pending'),
  inProgress('in_progress'),
  completed('completed'),
  deleted('deleted');

  const TeamTaskStatus(this.wire);

  /// 线值（原版字符串枚举）。
  final String wire;

  /// 从线值解析；未知值返回 null（原版是类型层保证，这里只做解析）。
  static TeamTaskStatus? fromWire(Object? value) {
    for (final TeamTaskStatus s in TeamTaskStatus.values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// 一个共享任务（原版 TeamTaskView，types.ts:78-91）。
///
/// 字段顺序与原版一致；ready / writeScopeWarnings 由宿主推导后随视图下发，
/// 本组件**不重算**（原版推导在 task-view.ts:22-55，属宿主侧职责）。
@immutable
class TeamTaskView {
  const TeamTaskView({
    required this.id,
    this.revision = 0,
    this.subject = '',
    this.description = '',
    required this.status,
    this.blockedBy = const <String>[],
    this.writeScopes = const <String>[],
    this.ownerId,
    this.ownerName,
    this.ready = true,
    this.writeScopeWarnings = const <String>[],
  });

  /// 任务 id（TeamTaskId）。
  final String id;

  /// 每次变更递增的修订号（CAS 用，面板不显示）。
  final int revision;

  /// 标题。
  final String subject;

  /// 详情（展开后显示）。
  final String description;

  final TeamTaskStatus status;

  /// 必须先完成的任务 id。
  final List<String> blockedBy;

  /// 建议写域（面板不显示，原版面板也确实不显示）。
  final List<String> writeScopes;

  /// 负责人会话 id；无名历史负责人可能只有这个。
  final String? ownerId;

  /// 指派时捕获的智能体路径；优先于 [ownerId]（ui-agent-team/src/client/TeamBoard.tsx:80）。
  final String? ownerName;

  /// 宿主推导的就绪态（task-view.ts:53）。
  final bool ready;

  /// 写域重叠告警（宿主推导，面板不显示）。
  final List<String> writeScopeWarnings;

  /// 面板用的可见任务：status !== 'deleted'
  /// （ui-agent-team/src/client/TeamBoard.tsx:27、:44）。
  bool get visible => status != TeamTaskStatus.deleted;

  /// 负责人显示名：task.ownerName ?? task.ownerId ?? t('unowned')
  /// （ui-agent-team/src/client/TeamBoard.tsx:80）。
  String ownerLabel(TeamStrings t) => ownerName ?? ownerId ?? t.unowned;

  /// 被依赖阻塞：status === 'pending' && !ready
  /// （ui-agent-team/src/client/TeamBoard.tsx:81）。
  bool get isBlockedByDependencies =>
      status == TeamTaskStatus.pending && !ready;

  static List<String> _strings(Object? value) {
    if (value is! List) return const <String>[];
    return <String>[
      for (final Object? item in value)
        if (item is String) item,
    ];
  }

  /// 从投影 JSON 解析一个任务。
  ///
  /// 两种形状都真实存在，所以都能吃：
  ///   * 会话投影 TeamTaskView（types.ts:78-91）带 ownerId / ownerName；
  ///   * 工具输出（dsh-tool-agent-team/src/index.ts:36-51 的 TASK_VIEW_SCHEMA）
  ///     把负责人压成单字段 owner（字符串）。
  /// 只做字段搬运，不补默认值、不猜状态。
  static TeamTaskView? fromJson(Object? json) {
    if (json is! Map) return null;
    final TeamTaskStatus? status = TeamTaskStatus.fromWire(json['status']);
    if (status == null) return null;
    final Object? id = json['id'];
    if (id is! String) return null;
    final Object? owner = json['owner'];
    final Object? revision = json['revision'];
    final Object? subject = json['subject'];
    final Object? description = json['description'];
    final Object? ownerId = json['ownerId'];
    final Object? ownerName = json['ownerName'];
    final Object? ready = json['ready'];
    return TeamTaskView(
      id: id,
      revision: revision is num ? revision.toInt() : 0,
      subject: subject is String ? subject : '',
      description: description is String ? description : '',
      status: status,
      blockedBy: _strings(json['blockedBy']),
      writeScopes: _strings(json['writeScopes']),
      ownerId: ownerId is String ? ownerId : null,
      ownerName: ownerName is String
          ? ownerName
          : (owner is String ? owner : null),
      ready: ready is bool ? ready : true,
      writeScopeWarnings: _strings(json['writeScopeWarnings']),
    );
  }
}

/// 一个团队的共享任务板（原版 TeamProjection，types.ts:98-102）。
@immutable
class TeamProjection {
  const TeamProjection({
    required this.enabled,
    this.tasks = const <TeamTaskView>[],
    this.failure,
  });

  /// 团队模式是否开启；关掉时整块不渲染
  /// （ui-agent-team/src/client/TeamBoard.tsx:141）。
  final bool enabled;

  /// 全部任务（含已删除，面板负责过滤）。
  final List<TeamTaskView> tasks;

  /// 第一条被拒绝的持久记录；有值时在面板里画告警行（types.ts:96）。
  final String? failure;

  /// 从宿主投影 JSON 解析；null 表示「无数据」。
  static TeamProjection? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? rawTasks = json['tasks'];
    final List<TeamTaskView> tasks = <TeamTaskView>[];
    if (rawTasks is List) {
      for (final Object? item in rawTasks) {
        final TeamTaskView? task = TeamTaskView.fromJson(item);
        if (task != null) tasks.add(task);
      }
    }
    final Object? enabled = json['enabled'];
    final Object? failure = json['failure'];
    return TeamProjection(
      enabled: enabled is bool ? enabled : false,
      tasks: tasks,
      failure: failure is String ? failure : null,
    );
  }
}

// =============================================================================
// 状态点（原版 ui-primitives 的 StateDot，检出
// packages/client/ui-primitives/src/StateDot.tsx 与 StateDot.module.css）
// =============================================================================

/// 状态语义：done 绿 / warning 琥珀 / ongoing 转圈 / error 红 / idle 中性
/// （ui-primitives/src/StateDot.tsx:9）。
enum TeamStateDotState { done, warning, ongoing, error, idle }

/// 状态点取色，逐个对应 design-platform.css 的 --dsw-alias-state-*。
///
/// 本机 DshPalette 没有搬 state 色系（只搬了轨迹页用到的 success/warn/purple），
/// 所以按原版 CSS 的静态色阶十六进制写常量并注明出处。
class TeamStateColors {
  TeamStateColors._();

  /// --dsw-alias-state-success-primary: var(--dsw-static-green-500)
  /// = rgb(34,197,94)（design-platform.css:291 亮、:443 暗，同一值）。
  static const Color success = Color(0xFF22C55E);

  /// --dsw-alias-state-warn-primary: var(--dsw-static-amber-500)
  /// = rgb(245,158,11)（design-platform.css:295 亮、:447 暗，同一值）。
  static const Color warn = Color(0xFFF59E0B);

  /// --dsw-alias-state-error-primary：亮 = red-600 rgb(236,19,19)
  /// （design-platform.css:288），暗 = red-400 rgb(242,90,90)（:440）。
  static Color error(DshPalette pal) =>
      pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

  /// --dsw-alias-state-idle-primary：亮 = neutral-300 rgb(212,212,212)
  /// （design-platform.css:290），暗 = neutral-600 rgb(84,85,87)（:442）。
  static Color idle(DshPalette pal) =>
      pal.dark ? const Color(0xFF545557) : const Color(0xFFD4D4D4);
}

/// 状态点。
///
/// 原版 ui-primitives/src/StateDot.tsx:44-77：
///   * ongoing 是唯一的非圆点态 —— 24×24 viewBox 的 SVG，两道 r=9.5 描边 2 的圆
///     （StateDot.module.css:47-62）：底环不透明度 .25，弧 stroke-dasharray 12 150
///     在 1.5s 内收到 24 150 / stroke-dashoffset -6 再回来（:64-83），
///     整个 g 同时 1.5s 线性转一圈（:42-45）；
///   * 其余是 10px 布局槽 + inset 20% 的 60% 实心核（:2-15）；
///   * 尺寸默认 ongoing 14、其余 10（ui-primitives/src/StateDot.tsx:50）；
///   * appearance: 'step' 只有待办面板用，本包全部用默认 dot，故不实现。
class TeamStateDot extends StatelessWidget {
  const TeamStateDot({
    super.key,
    required this.state,
    required this.pal,
    this.size,
  });

  final TeamStateDotState state;
  final DshPalette pal;

  /// 外径；null 时 ongoing 取 14、其余取 10
  /// （ui-primitives/src/StateDot.tsx:50）。
  final double? size;

  /// 实际外径。
  double get edge => size ?? (state == TeamStateDotState.ongoing ? 14 : 10);

  /// 该状态对应的颜色（ongoing 走 label-tertiary，见 StateDot.module.css:37-40）。
  Color colorOf(DshPalette pal) {
    switch (state) {
      case TeamStateDotState.done:
        return TeamStateColors.success;
      case TeamStateDotState.warning:
        return TeamStateColors.warn;
      case TeamStateDotState.error:
        return TeamStateColors.error(pal);
      case TeamStateDotState.idle:
        return TeamStateColors.idle(pal);
      case TeamStateDotState.ongoing:
        return pal.labelTertiary;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (state == TeamStateDotState.ongoing) {
      return SizedBox(
        width: edge,
        height: edge,
        child: _TeamSpinner(
          color: pal.labelTertiary,
          reduceMotion: reduceMotionOf(context),
        ),
      );
    }
    // .dot::after { inset: 20%; } → 实际圆核直径 = 外径的 60%。
    final double core = edge * 0.6;
    return SizedBox(
      width: edge,
      height: edge,
      child: Center(
        child: Container(
          width: core,
          height: core,
          decoration: BoxDecoration(
            color: colorOf(pal),
            shape: BoxShape.circle,
          ),
        ),
      ),
    );
  }
}

/// ongoing 态的环形加载器（照 StateDot.module.css:37-95）。
///
/// 原版是 CSS 动画并用 getAnimations 对齐文档时间零点
/// （ui-primitives/src/StateDot.tsx:11-34）。
/// Flutter 侧没有「文档时间零点」，单实例内用同一个 controller 驱动旋转与弧长，
/// 效果等价：两者共用 1.5s 周期，弧长 12→24→12（ease-in-out）、
/// dashoffset 0→-6→0、整环线性转一圈。
class _TeamSpinner extends StatefulWidget {
  const _TeamSpinner({required this.color, required this.reduceMotion});

  final Color color;

  /// prefers-reduced-motion 分支（StateDot.module.css:85-95）：
  /// 停掉两支动画，弧长固定 18、offset -3。
  final bool reduceMotion;

  @override
  State<_TeamSpinner> createState() => _TeamSpinnerState();
}

class _TeamSpinnerState extends State<_TeamSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    // animation: dsh-state-dot-spin 1.5s linear infinite（:42-45）。
    duration: const Duration(milliseconds: 1500),
  );

  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (!widget.reduceMotion) _c.repeat();
  }

  @override
  void didUpdateWidget(covariant _TeamSpinner old) {
    super.didUpdateWidget(old);
    if (widget.reduceMotion && _c.isAnimating) {
      _c.stop();
      _c.value = 0;
    } else if (!widget.reduceMotion && !_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (BuildContext context, Widget? child) => CustomPaint(
        painter: _TeamSpinnerPainter(
          color: widget.color,
          phase: _c.value,
          animated: !widget.reduceMotion,
        ),
      ),
    );
  }
}

/// 环形加载器的绘制：r=9.5 / 描边 2 / viewBox 24（StateDot.module.css:47-62）。
class _TeamSpinnerPainter extends CustomPainter {
  const _TeamSpinnerPainter({
    required this.color,
    required this.phase,
    required this.animated,
  });

  final Color color;

  /// 0..1 的周期相位。
  final double phase;
  final bool animated;

  static const double _r = 9.5;
  static const double _view = 24;

  @override
  void paint(Canvas canvas, Size size) {
    final double s = size.width / _view;
    final Offset center = Offset(size.width / 2, size.height / 2);
    final double radius = _r * s;

    // 底环：opacity .25 的整圆（:55-57）。
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2 * s
        ..color = color.withValues(alpha: 0.25),
    );

    // 弧：dash 长度与偏移随相位在 12→24→12 / 0→-6→0 之间往返
    // （:59-62、:68-83）。周长为 2πr。
    final double circumference = 2 * math.pi * _r;
    double dashLength;
    double dashOffset;
    if (!animated) {
      dashLength = 18; // :91-94
      dashOffset = -3;
    } else if (phase < 0.5) {
      // 0% → 50%：ease-in-out 的上升段。
      final double u = Curves.easeInOut.transform(phase / 0.5);
      dashLength = 12 + 12 * u;
      dashOffset = -6 * u;
    } else {
      // 50% → 100%：同一缓动从 24 回到 12。
      final double u = Curves.easeInOut.transform((1 - phase) / 0.5);
      dashLength = 12 + 12 * u;
      dashOffset = -6 * u;
    }
    final double sweepFraction = dashLength / circumference;
    // dashoffset 为负表示把虚线图案沿路径前移，起点随之前移 |offset|。
    final double start =
        -math.pi / 2 - dashOffset / circumference * 2 * math.pi;

    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      start,
      sweepFraction * 2 * math.pi,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2 * s
        ..strokeCap = StrokeCap.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_TeamSpinnerPainter old) =>
      old.color != color || old.phase != phase || old.animated != animated;
}

/// 状态 -> 点位（原版 dotStates，ui-agent-team/src/client/TeamBoard.tsx:39-41）。
TeamStateDotState teamDotState(TeamTaskStatus status) {
  switch (status) {
    case TeamTaskStatus.pending:
      return TeamStateDotState.idle;
    case TeamTaskStatus.inProgress:
      return TeamStateDotState.ongoing;
    case TeamTaskStatus.completed:
      return TeamStateDotState.done;
    case TeamTaskStatus.deleted:
      // 已被过滤，不会渲染；保留分支以满足穷尽性。
      return TeamStateDotState.idle;
  }
}

/// 一行任务实际要显示的点位：被依赖阻塞时覆盖成 warning
/// （ui-agent-team/src/client/TeamBoard.tsx:81、:83 的
/// blocked ? 'warning' : dotStates[...]）。
TeamStateDotState teamTaskDotState(TeamTaskView task) {
  if (task.isBlockedByDependencies) return TeamStateDotState.warning;
  return teamDotState(task.status);
}

// =============================================================================
// 进度文案（原版 progressLabel，ui-agent-team/src/client/TeamBoard.tsx:63-72）
// =============================================================================

/// 进度串：只列非零档，用 U+2002 EN SPACE + '·' + U+2002 连接
/// （ui-agent-team/src/client/TeamBoard.tsx:71 的 join('\u2002·\u2002')）。
String teamProgressLabel(List<TeamTaskView> tasks, TeamStrings t) {
  int completed = 0;
  int active = 0;
  for (final TeamTaskView task in tasks) {
    if (task.status == TeamTaskStatus.completed) completed++;
    if (task.status == TeamTaskStatus.inProgress) active++;
  }
  // tasks.length - completed - active（ui-agent-team/src/client/TeamBoard.tsx:66）。
  final int pending = tasks.length - completed - active;
  return <String>[
    if (completed > 0) t.progressCompleted(completed),
    if (active > 0) t.progressActive(active),
    if (pending > 0) t.progressPending(pending),
  ].join('\u2002·\u2002');
}

// =============================================================================
// 任务板（原版 TeamBoard，ui-agent-team/src/client/TeamBoard.tsx:136-176
// + ui-agent-team/src/client/TeamBoard.module.css）
// =============================================================================

/// 任务板：标题行 + 只读任务列表。
///
/// 原版挂在 conversation.session.header.actions.subagent.footer（子智能体目录
/// 弹层底部，mount.ts:68-70），出参只有一句：读 Lead 会话的 agentTeam 投影。
/// 本机内核没有这条投影，所以由外部传入 [team]；为 null 或未启用时整块不画。
class TeamBoardView extends StatefulWidget {
  const TeamBoardView({
    super.key,
    required this.pal,
    required this.team,
    this.hasMembers = false,
    this.strings = const TeamStrings(),
  });

  final DshPalette pal;

  /// 宿主投影；null = 宿主没有这条数据（整块不渲染）。
  final TeamProjection? team;

  /// × 原版查无 hasMembers 与 .board[data-with-members] 这套判据：
  /// ui-agent-team/src/client/TeamBoard.tsx 全长 189 行里 0 命中，
  /// TeamBoard.module.css 里也没有 data-with-members（:3-5 的 .board 只有
  /// min-width: 0）。本字段对应的样式在原版无出处，登记为阻塞。
  final bool hasMembers;

  final TeamStrings strings;

  @override
  State<TeamBoardView> createState() => _TeamBoardViewState();
}

class _TeamBoardViewState extends State<TeamBoardView> {
  /// 同一时刻只展开一行；再点同一行收起
  /// （原版 expandedTaskId 单值 + current === task.id ? null : task.id，
  /// ui-agent-team/src/client/TeamBoard.tsx:160）。
  String? _expandedTaskId;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final TeamStrings t = widget.strings;
    final TeamProjection? team = widget.team;
    // if (!team?.enabled) return null（ui-agent-team/src/client/TeamBoard.tsx:141）。
    if (team == null || !team.enabled) return const SizedBox.shrink();

    // team.tasks.filter(task => task.status !== 'deleted')
    // （ui-agent-team/src/client/TeamBoard.tsx:43-45 的 visibleTasks）。
    final List<TeamTaskView> tasks = <TeamTaskView>[
      for (final TeamTaskView task in team.tasks)
        if (task.visible) task,
    ];

    final String? failureText = team.failure;
    final Widget? failure =
        failureText == null ? null : _failureRow(pal, t, failureText);

    // 空列表：没有任何失败时整块不画，只有失败时只画失败行
    // （ui-agent-team/src/client/TeamBoard.tsx:142）。
    if (tasks.isEmpty) {
      if (failure == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
        child: failure,
      );
    }

    // .board 只有 min-width: 0（ui-agent-team/src/client/TeamBoard.module.css:3-5）；
    // 有成员时再叠 4px 顶距属本工程呈现层取值，原版查无出处（见 hasMembers）。
    return Padding(
      padding: EdgeInsets.fromLTRB(7, widget.hasMembers ? 12 : 8, 7, 8),
      child: Semantics(
        container: true,
        label: t.trigger,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _header(pal, t, tasks),
            ?failure,
            // .tasks { display:flex; flex-direction:column }（CSS:46-52）。
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (final TeamTaskView task in tasks) _taskRow(pal, t, task),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ---- h3 标题行（ui-agent-team/src/client/TeamBoard.tsx:94-98，
  // ui-agent-team/src/client/TeamBoard.module.css:10-44）----

  Widget _header(DshPalette pal, TeamStrings t, List<TeamTaskView> tasks) {
    // .header { display:flex; align-items:center; flex-wrap:wrap; gap:4px 7px;
    //           margin: 0 0 4px }（CSS:10-17）。
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          return Wrap(
            spacing: 7,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              // .lead：14×17 槽里放 14px 图标，label-tertiary（CSS:19-26、:89-92）。
              SizedBox(
                width: 14,
                height: 17,
                child: Center(
                  child: DshIcon(
                    path: TeamIcons.checklist,
                    viewBox: TeamIcons.checklistVb,
                    size: 14,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
              // .title：13px / 行高 24 / w500 / label-primary（CSS:28-34）。
              Text(
                t.tasks,
                style: TextStyle(
                  fontSize: 13,
                  height: 24 / 13,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
              // .progress：margin-inline-start 4px、13px / 行高 20 / w400、
              // tabular-nums、overflow-wrap: anywhere（CSS:36-44）。
              // Wrap 给子项无界宽度，所以显式限宽到板宽，长串才能换行而不是溢出。
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: constraints.maxWidth),
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 4),
                  child: Text(
                    teamProgressLabel(tasks, t),
                    softWrap: true,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      fontWeight: FontWeight.w400,
                      color: pal.labelTertiary,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  // ---- 失败行（ui-agent-team/src/client/TeamBoard.tsx:149-151，
  // ui-agent-team/src/client/TeamBoard.module.css:156-165）----

  Widget _failureRow(DshPalette pal, TeamStrings t, String message) {
    // .error { display:flex; align-items:flex-start; gap:7px; padding:8px 0;
    //          color: state-error-primary; font-size:12; line-height:18 }。
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          TeamStateDot(state: TeamStateDotState.error, pal: pal),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              t.failure(message),
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: TeamStateColors.error(pal),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---- 一行任务（ui-agent-team/src/client/TeamBoard.tsx:74-124，
  // ui-agent-team/src/client/TeamBoard.module.css:54-154）----

  Widget _taskRow(DshPalette pal, TeamStrings t, TeamTaskView task) {
    final bool expanded = _expandedTaskId == task.id;
    final bool blocked = task.isBlockedByDependencies;
    final String dotLabel = blocked ? t.blocked : teamStatusLabel(task.status, t);

    // .taskRow { display:flex; align-items:center; gap:7px;
    //           width: calc(100% + 12px); margin: 0 -6px; padding: 7px 6px;
    //           border-radius: md }（CSS:58-76）。
    // 原版用 −6px 外边距 + 6px 内边距把热区蹭进板内边距里，同时让文字起点
    // 与标题行的 lead 图标对齐（板内边距 7 − 6 + 6 = 7）。触屏没有 hover，
    // 那 12px 外扩的底色不可见，所以这里只保留「内容从板内边距起算」的结果：
    // 去掉左右 6px，纵向仍是 7px。
    final Widget rowBody = Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment:
            expanded ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: <Widget>[
          // .glyph { width:14px; height:17px }（CSS:89-92）。
          SizedBox(
            width: 14,
            height: 17,
            child: Center(
              child: Semantics(
                label: dotLabel,
                child: TeamStateDot(state: teamTaskDotState(task), pal: pal),
              ),
            ),
          ),
          const SizedBox(width: 7),
          // .subject { flex:1; min-width:0; nowrap; ellipsis }（CSS:94-100）；
          // 展开态改 white-space: pre-wrap / overflow-wrap: anywhere
          // （data-expanded='true' 分支，CSS:106-110）。
          Flexible(
            child: _subjectText(pal, task.subject, expanded: expanded),
          ),
          const SizedBox(width: 7),
          // .chevron { width:28px; height:17px }，展开时 rotate(180deg)
          // （CSS:112-119、:116-118）。原版没有 transition，这里也不加。
          SizedBox(
            width: 28,
            height: 17,
            child: Center(
              child: Transform.rotate(
                angle: expanded ? math.pi : 0,
                child: DshIcon(
                  path: DshIcons.chevronDown,
                  viewBox: DshIcons.chevronDownVb,
                  size: 14,
                  color: pal.labelTertiary,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _HoverHighlight(
          pal: pal,
          onTap: () => setState(() {
            _expandedTaskId = expanded ? null : task.id;
          }),
          child: Semantics(button: true, child: rowBody),
        ),
        if (expanded) _details(pal, t, task),
      ],
    );
  }

  /// 标题文本。折叠态单行省略；展开态按原版 pre-wrap 显示全文。
  Widget _subjectText(DshPalette pal, String subject, {required bool expanded}) {
    // .taskRow 字号 13 / 行高 17（CSS:72-73）。
    final TextStyle style = TextStyle(
      fontSize: 13,
      height: 17 / 13,
      color: pal.labelPrimary,
    );
    if (expanded) {
      return Text(subject, style: style, softWrap: true, maxLines: null);
    }
    // 折叠态原版还挂了 Tooltip(label=subject, onlyWhenClipped, delayMs=500,
    // side=top)：全文被截断时用气泡看。Flutter 的 Tooltip 无法判断文本是否
    // 被截断（没有 clip 检测），这里退化为总是提供气泡（长按 500ms 出现）。
    return Tooltip(
      message: subject,
      waitDuration: const Duration(milliseconds: 500),
      preferBelow: false,
      child: Text(
        subject,
        style: style,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  /// 展开体（ui-agent-team/src/client/TeamBoard.tsx:96-104，
/// ui-agent-team/src/client/TeamBoard.module.css:121-154）。
  Widget _details(DshPalette pal, TeamStrings t, TeamTaskView task) {
    final String owner = task.ownerLabel(t);
    final String description = task.description;
    // .details { padding: 0 0 8px 21px; color: label-secondary;
    //            font-size:12; line-height:18; overflow-wrap:anywhere }。
    // 21px = 14px 点位 + 7px 间距，让详情与标题文字起点对齐。
    return Padding(
      padding: const EdgeInsets.only(left: 21, bottom: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // {task.description && <p class=description>}（TSX:68）；
          // .description { margin:0; white-space: pre-wrap }（CSS:129-132）。
          if (description.isNotEmpty)
            Text(
              description,
              softWrap: true,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelSecondary,
              ),
            ),
          if (description.isNotEmpty)
            // .description + .owner { margin-top: 6px }（CSS:142-144）。
            const SizedBox(height: 6),
          // .owner { display:flex; gap:4px; white-space:nowrap }（CSS:134-140）。
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // .ownerLabel { flex:none }；文本是 t('owner') + ': '（TSX:70），
              // 冒号是半角加一个空格。
              Text(
                '${t.owner}: ',
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelSecondary,
                ),
              ),
              // .ownerValue { min-width:0; overflow:hidden; ellipsis }，
              // 原版包了 Tooltip(label=owner, onlyWhenClipped)（TSX:71-73）。
              Flexible(
                child: Tooltip(
                  message: owner,
                  waitDuration: const Duration(milliseconds: 500),
                  preferBelow: false,
                  child: Text(
                    owner,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 按下/悬停高亮：原版 .taskRow:hover 与 :focus-visible 都是
/// --dsw-alias-interactive-bg-hover、圆角 --dsw-radius-md（CSS:78-87）。
/// 无 transition（原版没写），所以直接换色。
class _HoverHighlight extends StatefulWidget {
  const _HoverHighlight({
    required this.pal,
    required this.child,
    required this.onTap,
  });

  final DshPalette pal;
  final Widget child;
  final VoidCallback onTap;

  @override
  State<_HoverHighlight> createState() => _HoverHighlightState();
}

class _HoverHighlightState extends State<_HoverHighlight> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final bool active = _hover || _down;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTap: () {
          setState(() => _down = false);
          widget.onTap();
        },
        child: Container(
          decoration: BoxDecoration(
            color: active ? widget.pal.interactiveHover : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

// =============================================================================
// /team 命令行（原版 TeamCommandRow，
// ui-agent-team/src/client/TeamCommandRow.tsx:15-65 +
// TeamCommandRow.module.css）
// =============================================================================

/// 命令结局种类（ui-agent-team/src/client/TeamCommandRow.tsx:18-27 的 outcome.kind）。
enum TeamCommandOutcome { success, error }

/// 一条已记录的 /team 命令。
///
/// 原版读 CommandNode：outcome === null 表示还在跑；否则 kind 为
/// success/error，text 是输出正文（error 时用来取首行原因）。
@immutable
class TeamCommandRecord {
  const TeamCommandRecord({this.outcome, this.text});

  /// null = 还在执行（node.outcome === null，TSX:37）。
  final TeamCommandOutcome? outcome;

  /// 输出正文（node.outcome?.text，TSX:40）；无结局时为 null。
  final String? text;

  bool get running => outcome == null;
  bool get failed => outcome == TeamCommandOutcome.error;

  /// 折叠摘要（TSX:15-28）。
  String summary(TeamStrings t) {
    switch (outcome) {
      case null:
        return t.commandRunning;
      case TeamCommandOutcome.success:
        // outcome.text || t('command.done') —— 空串也落到「已完成」。
        final String text = this.text ?? '';
        return text.isEmpty ? t.commandDone : text;
      case TeamCommandOutcome.error:
        // outcome.text?.trim().split(/\r?\n/)[0]
        final String? firstLine = _firstLine(text);
        return firstLine == null
            ? t.commandFailed
            : t.commandFailedReason(firstLine);
    }
  }

  /// 可展开：有正文、非空，且（失败 或 含换行）
  /// （TSX:41 body !== undefined && body !== '' && (failed || body.includes('\n'))）。
  bool get expandable {
    final String body = text ?? '';
    return body.isNotEmpty && (failed || body.contains('\n'));
  }

  static String? _firstLine(String? text) {
    if (text == null) return null;
    final String trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    final List<String> lines = trimmed.split(RegExp(r'\r?\n'));
    final String line = lines.first;
    return line.isEmpty ? null : line;
  }
}

/// 历史 /team 命令行：图标 + 标题 + 圆点 + 摘要，失败或多行输出可展开。
class TeamCommandRowView extends StatefulWidget {
  const TeamCommandRowView({
    super.key,
    required this.pal,
    required this.record,
    this.strings = const TeamStrings(),
  });

  final DshPalette pal;
  final TeamCommandRecord record;
  final TeamStrings strings;

  @override
  State<TeamCommandRowView> createState() => _TeamCommandRowViewState();
}

class _TeamCommandRowViewState extends State<TeamCommandRowView> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final TeamCommandRecord record = widget.record;
    // open={expanded && expandable}（TSX:49）。
    final bool open = _expanded && record.expandable;
    final ChatMetrics metrics = ChatMetricsScope.of(context);

    // 共享 DisclosureRow 的度量（DisclosureRow.module.css:30-40,104-109）：
    // 行高 24+delta、leading 槽 16+delta（内放 14+delta 图标）、右间距 6、
    // 标题次级字号 13、行高 24+delta。
    final double rowLine = metrics.line(24);
    final double leading = metrics.size(16);
    final double glyph = metrics.size(14);
    final double titleSize = metrics.secondarySize(13);

    // .summary { font-size: secondary; line-height: calc(24px + delta) }。
    final TextStyle summaryStyle = TextStyle(
      fontSize: titleSize,
      height: rowLine / titleSize,
      color: record.failed ? TeamStateColors.error(pal) : pal.labelTertiary,
    );

    final Widget header = SizedBox(
      height: rowLine,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: leading,
            height: leading,
            child: Center(
              // 展开时 leading 换成 chevron-up（DisclosureRow.tsx:82-84）；
              // 折叠时是活动图标（TEAM_ICON = users-outline 14px，TSX:13）。
              child: open
                  ? DshIcon(
                      path: DshIcons.chevronUp,
                      viewBox: DshIcons.chevronUpVb,
                      size: glyph,
                      color: pal.labelTertiary,
                    )
                  : DshIcon(
                      path: TeamIcons.users,
                      viewBox: TeamIcons.usersVb,
                      size: glyph,
                      color: pal.labelTertiary,
                    ),
            ),
          ),
          const SizedBox(width: 6),
          // .title 13/(24+delta)，行内颜色 label-tertiary；titleClassName
          // 只把字重改成 400（TeamCommandRow.module.css:6）。
          Text(
            widget.strings.commandTitle,
            style: TextStyle(
              fontSize: titleSize,
              height: rowLine / titleSize,
              fontWeight: FontWeight.w400,
              color: pal.labelTertiary,
            ),
          ),
          // .separator { width:2px; height:2px; margin:0 8px;
          //             border-radius:1px; background: label-caption }
          // （TeamCommandRow.module.css:8-15）。
          const SizedBox(width: 8),
          Container(
            width: 2,
            height: 2,
            decoration: BoxDecoration(
              color: pal.labelCaption,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
          const SizedBox(width: 8),
          // .summary { min-width:0; overflow:hidden; flex:1 1 auto; ellipsis;
          //            nowrap }（CSS:17-25）。
          Expanded(
            child: _TeamShimmerText(
              text: record.summary(widget.strings),
              style: summaryStyle,
              active: record.running,
            ),
          ),
        ],
      ),
    );

    // .root { display:flex; flex-direction:column }（CSS:1-4）。
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          // expandOnRowClick：整行是展开目标（TSX:51）。
          onTap: record.expandable
              ? () => setState(() => _expanded = !_expanded)
              : null,
          child: header,
        ),
        if (open) _body(pal, metrics),
      ],
    );
  }

  /// 展开体：<pre class=body>（TeamCommandRow.module.css:32-44）。
  Widget _body(DshPalette pal, ChatMetrics metrics) {
    final String body = widget.record.text ?? '';
    return Padding(
      // margin: 4px 0 4px 4px。
      padding: const EdgeInsets.fromLTRB(4, 4, 0, 4),
      child: Container(
        width: double.infinity,
        // max-height: 260px; overflow: auto。
        constraints: const BoxConstraints(maxHeight: 260),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          // border: 0.5px solid border-l1; border-radius: lg。
          border: Border.all(color: pal.borderL1, width: 0.5),
          borderRadius: BorderRadius.circular(DshRadius.lg),
          // background: --dsw-alias-markdown-code-block：亮 nb50、暗 nb900
          // （design-platform.css:267 / :419）。
          color: pal.dark ? DshColors.nb900 : DshColors.nb50,
        ),
        child: SingleChildScrollView(
          child: SelectableText(
            body,
            // font: --dsw-font-markdown-code-block-small
            // = 11px / calc(16px + code-delta) / 等宽
            // （gradient-shadow-text.css:178-183）。
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: metrics.codeSize(11),
              height: metrics.codeSize(16) / metrics.codeSize(11),
              color: pal.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

/// shimmer 文本（原版 TextShimmer，ui-primitives/src/TextShimmer.tsx:37-58）。
///
/// 只有 active（该行还在执行）时叠一层 105° 渐变扫光，周期 1.5s、
/// 延时 0.3s（TextShimmer.module.css:61-77）。减少动效时整层隐藏（:79-83）。
class _TeamShimmerText extends StatefulWidget {
  const _TeamShimmerText({
    required this.text,
    required this.style,
    required this.active,
  });

  final String text;
  final TextStyle style;
  final bool active;

  @override
  State<_TeamShimmerText> createState() => _TeamShimmerTextState();
}

class _TeamShimmerTextState extends State<_TeamShimmerText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _TeamShimmerText old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    final bool run = widget.active && !reduceMotionOf(context);
    if (run && !_c.isAnimating) {
      _c.repeat();
    } else if (!run && _c.isAnimating) {
      _c.stop();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget text = Text(
      widget.text,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      style: widget.style,
    );
    if (!widget.active) return text;
    return AnimatedBuilder(
      animation: _c,
      builder: (BuildContext context, Widget? child) {
        // 扫光在 66.7% 就走完全程然后停住（TextShimmer.module.css:69-77）。
        final double p = (_c.value / 0.666667).clamp(0.0, 1.0);
        return ShaderMask(
          blendMode: BlendMode.srcIn,
          shaderCallback: (Rect bounds) => LinearGradient(
            begin: Alignment(-1.0 + 2.0 * p, 0),
            end: Alignment(1.0 + 2.0 * p, 0),
            colors: const <Color>[
              Color(0x00000000),
              Color(0xFFFFFFFF),
              Color(0x00000000),
            ],
            stops: const <double>[0.0, 0.5, 1.0],
          ).createShader(bounds),
          child: child,
        );
      },
      child: text,
    );
  }
}

// =============================================================================
// 模式开关行（原版 TeamModeToggle，ui-agent-team/src/client/TeamModeToggle.tsx:32-37 +
// TeamModeToggle.module.css）
// =============================================================================

/// 「启用智能体团队协作」开关行（模型菜单里的一项）。
///
/// 原版挂在 conversation.input.model.options；子会话不出现（addressedChild ||
/// listedChild → null，TSX:30-33）。本机内核没有这条投影，所以数据从外部注入：
/// [projection] 为 null 时整行不渲染（原版 if (mode === undefined) return null，TSX:43）。
class TeamModeToggleRow extends StatefulWidget {
  const TeamModeToggleRow({
    super.key,
    required this.pal,
    required this.projection,
    required this.selectTeamMode,
    this.strings = const TeamStrings(),
    this.locked = false,
    this.hasModelSelection = true,
    this.dismiss,
    this.requestDisableConfirmation,
    this.reportFailure,
  });

  final DshPalette pal;

  /// 宿主投影；null = 没数据（整行不渲染）。
  final TeamProjection? projection;

  /// 保存选择；返回 null 表示成功，否则是失败原因（TSX:15）。
  final Future<String?> Function(bool enabled) selectTeamMode;

  final TeamStrings strings;

  /// 外部锁定（如会话无权限）；禁用开关（TSX:67）。
  final bool locked;

  /// 原版 modelSelection !== undefined；模型选择未就绪时同样禁用（TSX:67）。
  final bool hasModelSelection;

  /// 关闭菜单（原版 dismiss，TSX:46）。
  final VoidCallback? dismiss;

  /// 请求停用确认（原版 requestDisableConfirmation，TSX:47）。
  final VoidCallback? requestDisableConfirmation;

  /// 把已本地化的失败整句交给宿主（原版 reportFailure，TSX:52）。
  final ValueChanged<String>? reportFailure;

  @override
  State<TeamModeToggleRow> createState() => _TeamModeToggleRowState();
}

class _TeamModeToggleRowState extends State<TeamModeToggleRow> {
  /// 原版 useState(pending)：保存期间禁用，且**不做乐观更新**
  /// （开关值始终读投影，TSX:44-56）。保存成功后也不改本地值，
  /// 等宿主投影刷新后自然变化。
  bool _pending = false;

  void _select(bool enabled) {
    // 已有模型选择时，关闭要先弹确认（TSX:45-49）。
    if (!enabled && widget.hasModelSelection) {
      widget.dismiss?.call();
      widget.requestDisableConfirmation?.call();
      return;
    }
    setState(() => _pending = true);
    widget.selectTeamMode(enabled).then((String? failure) {
      if (!mounted) return;
      setState(() => _pending = false);
      if (failure != null) {
        widget.reportFailure?.call(widget.strings.modeFailed(failure));
      }
    }, onError: (Object error) {
      if (!mounted) return;
      setState(() => _pending = false);
      widget.reportFailure?.call(widget.strings.modeFailed(error.toString()));
    });
  }

  @override
  Widget build(BuildContext context) {
    final TeamProjection? mode = widget.projection;
    // if (mode === undefined) return null（TSX:43）。
    if (mode == null) return const SizedBox.shrink();
    final DshPalette pal = widget.pal;
    final bool enabled =
        !(widget.locked || _pending || !widget.hasModelSelection);

    // .row { display:flex; align-items:center; justify-content:space-between;
    //        gap:16px; min-height:34px; padding:0 8px; border-radius:md;
    //        13px/20 }（TeamModeToggle.module.css:1-13）。
    return Container(
      constraints: const BoxConstraints(minHeight: 34),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: <Widget>[
          // .label { inline-flex; align-items:center; gap:4px }（CSS:15-20）。
          Expanded(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Flexible(
                  child: Text(
                    widget.strings.modeLabel,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                // .infoButton { width:20px; height:20px; color: label-caption }
                // （CSS:22-30）；图标 11px（TSX:63），气泡 click 打开
                // （TSX:61 openOnClick、delayMs 300、maxWidth 300）。
                Tooltip(
                  message: widget.strings.modeDescription,
                  triggerMode: TooltipTriggerMode.tap,
                  waitDuration: const Duration(milliseconds: 300),
                  preferBelow: false,
                  child: Semantics(
                    button: true,
                    label: widget.strings.modeInfoLabel,
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: Center(
                        child: DshIcon(
                          path: TeamIcons.info,
                          viewBox: TeamIcons.infoVb,
                          size: 11,
                          color: pal.labelCaption,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          // 原版 Switch（ui-primitives）：36×20；禁用时 .4 透明。
          DshSwitch(
            value: mode.enabled,
            onChanged: enabled ? _select : null,
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// 停用确认弹窗（原版 TeamDisableConfirmation，
// ui-agent-team/src/client/TeamDisableConfirmation.tsx:59-75
// + CSS；Modal 度量取自 ui-primitives/src/Modal.module.css）
// =============================================================================

/// 「确认停用智能体团队协作？」弹窗。
///
/// 原版挂在 shell.overlay（mount.ts:40-56），与打开它的模型菜单解耦：
/// 关菜单不会关弹窗。宿主用 showDialog 展示它即可（见 showTeamDisableDialog）。
class TeamDisableConfirmationDialog extends StatefulWidget {
  const TeamDisableConfirmationDialog({
    super.key,
    required this.pal,
    required this.disable,
    this.strings = const TeamStrings(),
  });

  final DshPalette pal;

  /// 执行停用；返回 null 表示成功，否则是失败原因（TSX:19）。
  final Future<String?> Function() disable;

  final TeamStrings strings;

  @override
  State<TeamDisableConfirmationDialog> createState() =>
      _TeamDisableConfirmationDialogState();
}

class _TeamDisableConfirmationDialogState
    extends State<TeamDisableConfirmationDialog> {
  /// kind 三态折叠成两个字段：saving + failure（null 即 ready）。
  bool _saving = false;
  String? _failure;

  void _cancel() {
    if (_saving) return;
    Navigator.of(context).maybePop();
  }

  void _confirm() {
    if (_saving) return;
    setState(() {
      _saving = true;
      _failure = null;
    });
    widget.disable().then((String? failure) {
      if (!mounted) return;
      if (failure == null) {
        // 成功即关闭（if (failure === null) cancelDisable(sessionId)，TSX:53）。
        Navigator.of(context).maybePop(true);
      } else {
        setState(() {
          _saving = false;
          _failure = failure;
        });
      }
    }, onError: (Object error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _failure = error.toString();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final TeamStrings t = widget.strings;
    // 卡片宽 min(440px, 100%)（TeamDisableConfirmation.module.css:1-5）、
    // 圆角 --dsw-radius-panel（Modal.module.css:44）。
    return Dialog(
      backgroundColor: pal.bgLayer2,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.panel),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 头部 padding: 22px 24px 12px（Modal.module.css:70-76）。
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // tone="warning"：18px 警示图标、琥珀色、margin-top 3px
                  // （Modal.tsx:78、Modal.module.css:92-96）。
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: DshIcon(
                      path: TeamIcons.warning,
                      viewBox: TeamIcons.warningVb,
                      size: 18,
                      color: TeamStateColors.warn,
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 标题 16/24 w500（Modal.module.css:78-84）。
                  Expanded(
                    child: Text(
                      t.disableTitle,
                      style: TextStyle(
                        fontSize: 16,
                        height: 24 / 16,
                        fontWeight: FontWeight.w500,
                        color: pal.labelPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 关闭按钮 28×28、圆角 sm（Modal.module.css:102-121）。
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _cancel,
                    child: Semantics(
                      button: true,
                      label: t.disableClose,
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: Center(
                          child: DshIcon(
                            path: TeamIcons.close,
                            viewBox: TeamIcons.closeVb,
                            size: 14,
                            color: pal.labelSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // 正文 .copy { 14/22; label-secondary; overflow-wrap:anywhere }，
            // 两段之间 12px（TeamDisableConfirmation.module.css:12-26）。
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    t.disableDescription,
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: pal.labelSecondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    t.disableWarning,
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: pal.labelSecondary,
                    ),
                  ),
                ],
              ),
            ),
            if (_failure != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                child: Text(
                  t.modeFailed(_failure!),
                  // role="alert" 的失败句（TSX:73 的 mode.failed）。
                  style: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    color: TeamStateColors.error(pal),
                  ),
                ),
              ),
            // 底部 .footer { justify-content:flex-end; gap:8px; padding:0 24px }
            // （Modal.module.css:145-151）；卡片自身 padding: 0 0 24px（:41）
            // 与 .dialog { gap: 20px }（:39）。
            const SizedBox(height: 20),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  _TeamDialogButton(
                    pal: pal,
                    label: t.disableCancel,
                    filled: false,
                    onTap: _saving ? null : _cancel,
                  ),
                  const SizedBox(width: 8),
                  _TeamDialogButton(
                    pal: pal,
                    label: t.disableConfirm,
                    filled: true,
                    onTap: _saving ? null : _confirm,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// 弹窗按钮：高 36、圆角 md、字号 14/22（Button.module.css:9-15,23-25）。
class _TeamDialogButton extends StatelessWidget {
  const _TeamDialogButton({
    required this.pal,
    required this.label,
    required this.filled,
    this.onTap,
  });

  final DshPalette pal;
  final String label;
  final bool filled;

  /// null 表示禁用（原版 :disabled { opacity: .4 }，Button.module.css:18-21）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: filled ? pal.businessPrimary : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: filled ? null : Border.all(color: pal.borderL3, width: 0.5),
          ),
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: filled ? pal.labelOnColor : pal.labelPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 展示停用确认弹窗；返回 true 表示已停用。
Future<bool> showTeamDisableDialog({
  required BuildContext context,
  required DshPalette pal,
  required Future<String?> Function() disable,
  TeamStrings strings = const TeamStrings(),
}) async {
  final bool? done = await showDialog<bool>(
    context: context,
    // --dsw-alias-bg-mask-1：rgba(0,0,0,0.24)（design-platform.css:184）。
    barrierColor: const Color(0x3D000000),
    builder: (BuildContext ctx) => TeamDisableConfirmationDialog(
      pal: pal,
      disable: disable,
      strings: strings,
    ),
  );
  return done ?? false;
}

// =============================================================================
// 图标几何：直接从原版 SVG 路径转写
// （packages/client/ui-primitives/src/icons/artwork.ts；这几个图标原版都在
//  ui-primitives 里，本移植版的 icons.dart 没有，且 icons.dart 不在本任务写域内，
//  所以在这里按同样的 path 数据重建，笔画/端点沿用 DshIcon 的规格）
// =============================================================================

/// 原版图标路径（artwork.ts 的 svg d 属性逐条转 Path）。
class TeamIcons {
  TeamIcons._();

  /// checklist-outline，viewBox 0 0 16 16（artwork.ts:96）。
  static final Path checklist = _build(<void Function(Path)>[
    (Path p) => p
      ..moveTo(3.75, 6.25)
      ..cubicTo(4.7165, 6.25, 5.5, 5.4665, 5.5, 4.5)
      ..cubicTo(5.5, 3.5335, 4.7165, 2.75, 3.75, 2.75)
      ..cubicTo(2.7835, 2.75, 2, 3.5335, 2, 4.5)
      ..cubicTo(2, 5.4665, 2.7835, 6.25, 3.75, 6.25)
      ..close(),
    (Path p) => p
      ..moveTo(7.5, 4.5)
      ..lineTo(13.5, 4.5),
    (Path p) => p
      ..moveTo(3.75, 13.25)
      ..cubicTo(4.7165, 13.25, 5.5, 12.4665, 5.5, 11.5)
      ..cubicTo(5.5, 10.5335, 4.7165, 9.75, 3.75, 9.75)
      ..cubicTo(2.7835, 9.75, 2, 10.5335, 2, 11.5)
      ..cubicTo(2, 12.4665, 2.7835, 13.25, 3.75, 13.25)
      ..close(),
    (Path p) => p
      ..moveTo(7.5, 11.5)
      ..lineTo(13.5, 11.5),
  ]);
  static const List<double> checklistVb = <double>[0, 0, 16, 16];

  /// users-outline，viewBox 0 0 16 16（artwork.ts:68）。
  static final Path users = _build(<void Function(Path)>[
    (Path p) => p
      ..moveTo(6.18, 8.2275)
      ..cubicTo(7.5620898, 8.2275, 8.6825, 7.1070898, 8.6825, 5.725)
      ..cubicTo(8.6825, 4.3429102, 7.5620898, 3.2225, 6.18, 3.2225)
      ..cubicTo(4.7979102, 3.2225, 3.6775, 4.3429102, 3.6775, 5.725)
      ..cubicTo(3.6775, 7.1070898, 4.7979102, 8.2275, 6.18, 8.2275)
      ..close(),
    (Path p) => p
      ..moveTo(1.63, 13.915)
      ..cubicTo(1.63, 11.185, 3.905, 10.0475, 6.18, 10.0475)
      ..cubicTo(8.455, 10.0475, 10.73, 11.185, 10.73, 13.915),
    (Path p) => p
      ..moveTo(10.275, 3.359)
      ..cubicTo(11.3215, 3.7685, 12.0495, 4.6785, 12.0495, 5.725)
      ..cubicTo(12.0495, 6.7715, 11.3215, 7.6815, 10.275, 8.091),
    (Path p) => p
      ..moveTo(12.004, 10.366)
      ..cubicTo(13.369, 11.003, 14.37, 12.186, 14.37, 13.915),
  ]);
  static const List<double> usersVb = <double>[0, 0, 16, 16];

  /// info-outline，viewBox 0 0 16 16（artwork.ts:104）：圆 r6.5 + 一竖一点。
  static final Path info = _build(<void Function(Path)>[
    (Path p) => p.addOval(Rect.fromCircle(center: const Offset(8, 8), radius: 6.5)),
    (Path p) => p
      ..moveTo(8, 7)
      ..lineTo(8, 11)
      ..moveTo(8, 4.5)
      ..lineTo(8, 5.5),
  ]);
  static const List<double> infoVb = <double>[0, 0, 16, 16];

  /// warning-outline，viewBox 0 0 16 16（artwork.ts:63）：圆 r6.5 + 感叹号。
  static final Path warning = _build(<void Function(Path)>[
    (Path p) => p.addOval(Rect.fromCircle(center: const Offset(8, 8), radius: 6.5)),
    (Path p) => p
      ..moveTo(8, 4.29199)
      ..lineTo(8, 9.79199)
      ..moveTo(8, 10.708)
      ..lineTo(8, 11.708),
  ]);
  static const List<double> warningVb = <double>[0, 0, 16, 16];

  /// close-outline，viewBox 0 0 16 16（artwork.ts:43）。
  static final Path close = _build(<void Function(Path)>[
    (Path p) => p
      ..moveTo(2.5, 2.5)
      ..lineTo(13.5, 13.5),
    (Path p) => p
      ..moveTo(13.5, 2.5)
      ..lineTo(2.5, 13.5),
  ]);
  static const List<double> closeVb = <double>[0, 0, 16, 16];

  static Path _build(List<void Function(Path)> parts) {
    final Path path = Path();
    for (final void Function(Path) part in parts) {
      part(path);
    }
    return path;
  }
}