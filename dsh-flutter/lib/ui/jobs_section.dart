import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'motion.dart';

/// 会话面板里的「作业」段：本会话的后台命令。
///
/// 原版 ui-jobs 的 JobsSection（`JobsSection.tsx:336-507`、
/// `JobsSection.module.css:1-4,79-232`、`index.ts:39-58`）：
///   * 段标题 12/18 w500，右侧一个 6px 运行点（`.runningIndicator`，CSS L1-4）；
///   * 行高 28：16×20 状态槽 + 13px 单行命令文本 + 右侧停止按钮
///     （`.rowLine` L88-97、`.glyph` L139-145、`.label` L147-151、`.stop` L181-198）；
///   * 运行中 10px 品牌蓝点（StateDot 的 ongoing，TSX L100-110）；
///     完成绿点、被杀/失败红点（同上）；
///   * 一条作业都没有时整段不渲染（TSX L430 的 `return null`）。
///
/// 与内核的接口（扁平 args，不套 request）：
///   * `job/list {sessionId}` -> `{items:[{id,command,status,startedAt,finishedAt?,exitCode?,output?}]}`
///     （[DshClient.loadJobs]）；
///   * `job/kill {id}`（[DshClient.killJob]）。
/// 内核的 shell.cc 还没接上后台任务枚举表，所以当前恒为空表；
/// 空表时这里整段不渲染，接上后自动出现。
class JobsSection extends StatefulWidget {
  const JobsSection({super.key, required this.pal, required this.client});

  /// 语义配色（由宿主页面传入，避免每行重建主题查找）。
  final DshPalette pal;

  /// 会话客户端：job/list 与 job/kill 都走它。
  final DshClient client;

  @override
  JobsSectionState createState() => JobsSectionState();
}

/// [JobsSection] 的状态：持有作业清单、轮询定时器，并对外暴露 [refresh]。
///
/// 宿主页面用 `GlobalKey<JobsSectionState>` 取到它，在切会话 / 轮末调用
/// refresh()（原版靠 jobs 客户端的 roster 流自动推送，这里没有那条流）。
class JobsSectionState extends State<JobsSection> {
  /// 当前作业清单；空表时整段不渲染。
  List<JobInfo> _items = const [];

  /// 3 秒轮询；只有 [_items] 非空时才转（原版是常驻 roster 流）。
  Timer? _poll;

  /// 防重入：轮询与手动 refresh 撞车时只跑一次。
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    // 挂载即拉一次（原版 useEffect(() => watchRows(sessionId))，TSX L370）。
    unawaited(refresh());
  }

  @override
  void didUpdateWidget(covariant JobsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换会话时宿主通常换 key 重建；直接复用同一实例时也要重拉一次。
    if (oldWidget.client != widget.client) unawaited(refresh());
  }

  @override
  void dispose() {
    _stopPolling();
    super.dispose();
  }

  /// 重新拉一次 job/list。
  ///
  /// 供外部（宿主页面）在切会话、轮末等时机主动调用；
  /// 刷新后按清单是否为空启停轮询。
  Future<void> refresh() async {
    if (_loading || !mounted) return;
    _loading = true;
    try {
      final list = await widget.client.loadJobs();
      if (!mounted) return;
      setState(() => _items = list);
      _syncPolling();
    } finally {
      _loading = false;
    }
  }

  /// 有作业才轮询；空了立刻停（规格 4）。
  void _syncPolling() {
    if (_items.isEmpty) {
      _stopPolling();
      return;
    }
    _poll ??= Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(refresh());
    });
  }

  void _stopPolling() {
    _poll?.cancel();
    _poll = null;
  }

  /// 停止一个作业：job/kill {id}，随后立刻重拉（原版两段式 kill 的
  /// 简化版，TSX L411-428；行状态最终由轮询收敛）。
  Future<void> _kill(JobInfo job) async {
    await widget.client.killJob(job.id);
    if (!mounted) return;
    await refresh();
  }

  @override
  Widget build(BuildContext context) {
    // 原版：没有任何作业时返回 null，段标题随之消失（TSX L430）。
    if (_items.isEmpty) return const SizedBox.shrink();

    final pal = widget.pal;
    final rows = _ordered(_items);
    final hasRunning = rows.any((j) => j.isRunning);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 段头：高 24，标题 12/18 w500；右侧运行点 6px。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: SizedBox(
            height: 24,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '作业',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      fontWeight: FontWeight.w500,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
                if (hasRunning)
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      // 原版 .runningIndicator 取 state-business-primary（CSS L1-4）。
                      color: pal.businessPrimary,
                      shape: BoxShape.circle,
                    ),
                  ),
              ],
            ),
          ),
        ),
        for (final job in rows)
          _JobRow(
            key: ValueKey(job.id),
            pal: pal,
            job: job,
            onKill: () => _kill(job),
          ),
      ],
    );
  }
}

/// 行序：运行中在前（新到旧），已结束在后（新到旧）。
///
/// 照抄原版 ordered()（TSX L174-182）：同一毫秒结束的按开始时间兜底，
/// 不依赖服务端返回顺序。
List<JobInfo> _ordered(List<JobInfo> jobs) {
  final out = [...jobs];
  out.sort((a, b) {
    final liveA = a.isRunning;
    final liveB = b.isRunning;
    if (liveA != liveB) return liveA ? -1 : 1;
    if (liveA) return b.startedAt.compareTo(a.startedAt);
    final d = (b.finishedAt ?? b.startedAt).compareTo(
      a.finishedAt ?? a.startedAt,
    );
    return d != 0 ? d : a.startedAt.compareTo(b.startedAt);
  });
  return out;
}

/// 一条作业行：状态槽 + 命令文本 + （仅 running/stopping 时）停止按钮。
class _JobRow extends StatelessWidget {
  const _JobRow({
    super.key,
    required this.pal,
    required this.job,
    required this.onKill,
  });

  final DshPalette pal;
  final JobInfo job;
  final VoidCallback onKill;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      // 原版 .rowLine 的 min-height: 28（CSS L88-97）。
      height: 28,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          children: [
            // 状态槽固定 16×20，保证各行文字起点对齐（CSS L139-145）。
            SizedBox(
              width: 16,
              height: 20,
              child: Center(child: _StatusDot(status: job.status)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                job.command,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 24 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            if (job.isRunning)
              // 停止按钮：14px 三级文字色，点击即 job/kill（规格 2）。
              GestureDetector(
                onTap: onKill,
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Icon(
                    Icons.stop_circle_outlined,
                    size: 14,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 状态槽：运行中 10px 品牌蓝呼吸点；结束态 6px 实心点。
///
/// 颜色映射（原版 dotState()，TSX L100-110 的语义色档）：
///   * running -> ongoing（品牌蓝，10px 呼吸点）；
///   * stopping -> warning（琥珀，工作是被要求结束的）；
///   * completed -> done（绿，DshColors.success）；
///   * killed / failed -> error（红，DshColors.error）。
class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.status});

  final String status;

  @override
  Widget build(BuildContext context) {
    switch (status) {
      case 'running':
        // 运行中：10px 品牌蓝，1.2s 呼吸（原版 StateDot 的 ongoing）。
        return const _BreathingDot();
      case 'stopping':
        return const _SolidDot(size: 6, color: DshColors.warn);
      case 'completed':
        // 原版 exitCode 非 0 归 warning（TSX L104）；这里按规格统一走成功绿，
        // 失败信息由行文本本身承载。
        return const _SolidDot(size: 6, color: DshColors.success);
      case 'killed':
        return const _SolidDot(size: 6, color: DshColors.error);
      case 'failed':
        return const _SolidDot(size: 6, color: DshColors.error);
      default:
        // 未知状态（内核将来新增）退回中灰小点。
        return const _SolidDot(size: 6, color: DshColors.nb400);
    }
  }
}

/// 6px 实心圆点。
class _SolidDot extends StatelessWidget {
  const _SolidDot({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

/// 10px 品牌蓝呼吸点（1.2s，与 chat_row 的流式点同一节奏）。
class _BreathingDot extends StatefulWidget {
  const _BreathingDot();

  @override
  State<_BreathingDot> createState() => _BreathingDotState();
}

class _BreathingDotState extends State<_BreathingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    // 减少动效时保持常亮，不持续调度帧。
    if (reduceMotionOf(context)) {
      _c.value = 1;
    } else {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        // 0.35 -> 1.0 的不透明度呼吸。
        final t = Curves.easeInOut.transform(_c.value);
        return Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: pal.businessPrimary.withValues(alpha: 0.35 + 0.65 * t),
            shape: BoxShape.circle,
          ),
        );
      },
    );
  }
}
