import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';

/// 进行中 loader 的共享时钟（原版 `OngoingLoaderClock`）：
/// 所有可见 loader 共用同一条 1.5s 时间轴，使后出现的 loader 与先出现的同相位。
///
/// 原版依据 `packages/client/ui-primitives/src/client/ongoingLoaderClock.ts`：
///   * `LOADER_PERIOD_MS = 1500`（:2）；
///   * 相位写成负 `animation-delay`（:106-107 的 `-(timelineMs % LOADER_PERIOD_MS)`）；
///   * `useOngoingLoaderClock`（useOngoingLoaderClock.ts:11-19）只在挂载时对齐一次。
/// Flutter 侧用一条从首帧起算的单调时钟代替 `requestAnimationFrame`：
/// 同一个 [Clock] 的每个 loader 都按「现在 − 起点」取相位，后挂载者与先挂载者同相位。
class OngoingLoaderClock {
  OngoingLoaderClock._() : _start = DateTime.now();

  static final OngoingLoaderClock instance = OngoingLoaderClock._();

  /// 原版 `LOADER_PERIOD_MS`。
  static const Duration period = Duration(milliseconds: 1500);

  final DateTime _start;

  /// 当前相位（原版 `-(timelineMs % 1500)` 的绝对值，0..1499ms）。
  Duration get phase {
    final int elapsedMs = DateTime.now().difference(_start).inMicroseconds ~/ 1000;
    final int periodMs = period.inMilliseconds;
    return Duration(milliseconds: elapsedMs % periodMs);
  }

  /// 供测试覆盖起点（原版没有该接口，这里只为单测可注入）。
  @visibleForTesting
  static OngoingLoaderClock at(DateTime start) => OngoingLoaderClock._at(start);

  OngoingLoaderClock._at(DateTime start) : _start = start;

  /// 从现在起算的相位：挂载时的相位 = 距今毫秒数 % 周期。
  Duration phaseAt(DateTime now) {
    final int elapsedMs = now.difference(_start).inMicroseconds ~/ 1000;
    final int periodMs = period.inMilliseconds;
    return Duration(milliseconds: elapsedMs % periodMs);
  }

  /// 一条 0..1 的进度（原版旋转 360°）。
  static double turns(Duration phase) =>
      phase.inMicroseconds / (period.inMicroseconds * 1.0);

  /// 单个 loader 的呼吸弧度：原版两个半环各转 ±(99°→62.5°)，
  /// 视觉上整环在 72°～145° 之间呼吸（StateDot.module.css 的
  /// `dsh-state-dot-breathe-left/right` 关键帧）。
  static double breathDegrees(double t) {
    // 0% / 100%：99°；50%：62.5°（ease-in-out 近似用余弦插值）。
    final double ease = 0.5 - 0.5 * math.cos(2 * math.pi * t);
    return 62.5 + (99.0 - 62.5) * (1 - ease);
  }
}

/// 状态点：原版 `StateDot.tsx` 与 `StateDot.module.css`。
///
///  * 实心档（dot）：10px 槽内画 6px 同色核心（CSS `.dot::after { inset: 20% }`）；
///  * step 档（appearance='step'）：1.5px 描边圆，done 实心并对勾
///    （TSX:75-78 的 `appearance === 'step' && state === 'done'` 与 CSS `.step[data-state='done']`）；
///  * ongoing：14px 转圈环，共享 [OngoingLoaderClock] 的相位（TSX:20-54）。
///
/// 颜色：done=success、warning=warn、error=error、idle=labelCaption
/// （CSS `.dot[data-state=...]` 的 `--dsw-alias-state-*-primary`）。
enum DshStateDotState { done, warning, ongoing, error, idle }

/// 状态点的外观：dot 实心点（默认）/ step 步骤圆点。
enum DshStateDotAppearance { dot, step }

/// 状态点的外观。
///
/// 公开 API 与旧版完全一致（state / size），新增的 [appearance] 与 [clock] 都有默认值。
/// 旧版 `plugin_market_page.dart` 里的声明已删除，并改为重新导出本库的符号。
class DshStateDot extends StatefulWidget {
  const DshStateDot(
    {super.key,
    required this.state,
    this.size,
    this.appearance = DshStateDotAppearance.dot,
    this.clock,
  });

  final DshStateDotState state;
  final double? size;
  final DshStateDotAppearance appearance;

  /// 进行中 loader 用的时钟；缺省用 [OngoingLoaderClock.instance]。
  final OngoingLoaderClock? clock;

  @override
  State<DshStateDot> createState() => _DshStateDotState();
}

class _DshStateDotState extends State<DshStateDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    // 原版 1.5s 一圈（CSS `animation: dsh-state-dot-rotate 1.5s linear infinite`）。
    duration: OngoingLoaderClock.period,
  );

  @override
  void initState() {
    super.initState();
    if (widget.state == DshStateDotState.ongoing) {
      _syncPhase();
      _controller.repeat();
    }
  }

  @override
  void didUpdateWidget(DshStateDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state == DshStateDotState.ongoing && oldWidget.state != DshStateDotState.ongoing) {
      _syncPhase();
      _controller.repeat();
    } else if (widget.state != DshStateDotState.ongoing && oldWidget.state == DshStateDotState.ongoing) {
      _controller.stop();
    }
  }

  /// 把控制器拨到共享时钟的相位：这就是原版 `animation-delay` 的等价物。
  void _syncPhase() {
    final OngoingLoaderClock clock = widget.clock ?? OngoingLoaderClock.instance;
    final Duration phase = clock.phaseAt(DateTime.now());
    _controller.value = OngoingLoaderClock.turns(phase);
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final bool step = widget.appearance == DshStateDotAppearance.step;
    final double edge = widget.size ?? (widget.state == DshStateDotState.ongoing ? 14 : 10);
    if (widget.state == DshStateDotState.ongoing) {
      return _loader(pal, edge);
    }
    if (step) return _stepDot(pal, edge);
    // 实心档：10px 槽内 6px 核心（inset 20%）。
    return SizedBox(
      width: edge,
      height: edge,
      child: Center(
        child: Container(
          width: edge * 0.6,
          height: edge * 0.6,
          decoration: BoxDecoration(color: _color(pal), shape: BoxShape.circle),
        ),
      ),
    );
  }

  /// step 档：1.5px 描边圆；done 实心 + 对勾，error 实心，warning 只换描边色。
  Widget _stepDot(DshPalette pal, double edge) {
    final Color color = _color(pal);
    final Color? fill = switch (widget.state) {
      DshStateDotState.done => color,
      DshStateDotState.error => color,
      _ => null,
    };
    final Color border = color;
    return SizedBox(
      width: edge,
      height: edge,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: fill,
          shape: BoxShape.circle,
          border: Border.all(color: border, width: 1.5),
        ),
        child: widget.state == DshStateDotState.done
            ? Center(
                child: DshIcon(
                  path: DshIcons.check,
                  viewBox: DshIcons.checkVb,
                  // TSX:77：`IconCheckOutlineRegular size={edge - 2}`。
                  size: edge - 2,
                  // CSS：step 档的对勾用 `--dsw-alias-label-primary-foreground`。
                  color: pal.labelPrimaryForeground,
                ),
              )
            : null,
      ),
    );
  }

  /// 进行中：静态浅环（opacity .25）+ 内缩 1/16 的旋转弧，弧随 breating 收放。
  Widget _loader(DshPalette pal, double edge) {
    final double stroke = edge / 12; // TSX:35 的 `--dsh-state-dot-stroke`
    final double inset = edge / 16; // TSX:36 的 `--dsh-state-dot-inset`
    return SizedBox(
      width: edge,
      height: edge,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (BuildContext context, Widget? child) {
          final double t = _controller.value;
          final double rotation = t * 2 * math.pi;
          final double halfSpan =
              OngoingLoaderClock.breathDegrees(t) / 2 * (math.pi / 180);
          return CustomPaint(
            painter: _LoaderPainter(
              color: pal.labelTertiary,
              stroke: stroke,
              inset: inset,
              rotation: rotation,
              halfSpan: halfSpan,
            ),
          );
        },
      ),
    );
  }

  Color _color(DshPalette pal) => switch (widget.state) {
        DshStateDotState.done => DshColors.success,
        DshStateDotState.warning => DshColors.warn,
        DshStateDotState.error => DshColors.error,
        DshStateDotState.idle || DshStateDotState.ongoing => pal.labelCaption,
      };

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}

/// 转圈环的画笔：浅环 + 一段弧（原版 spinnerTrack + spinnerArc）。
///
/// 浅环 = 整个圆，opacity 0.25；弧 = 从 [rotation] 起、跨度 2×[halfSpan] 的描边弧。
class _LoaderPainter extends CustomPainter {
  const _LoaderPainter({
    required this.color,
    required this.stroke,
    required this.inset,
    required this.rotation,
    required this.halfSpan,
  });

  final Color color;
  final double stroke;
  final double inset;
  final double rotation;

  /// 半跨角（弧度）。
  final double halfSpan;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect track = Rect.fromLTWH(
      inset + stroke / 2,
      inset + stroke / 2,
      size.width - 2 * inset - stroke,
      size.height - 2 * inset - stroke,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(track, Radius.circular(track.width / 2)),
      Paint()..color = color.withValues(alpha: 0.25),
    );
    // 弧：CSS 两个半环各画 ~135° 并相对转动；这里用一个连续弧表达同一呼吸区间。
    final double sweep = math.max(0.05, halfSpan * 2 + math.pi / 2);
    canvas.drawArc(
      track,
      rotation,
      sweep,
      false,
      Paint()
        ..color = color
        ..strokeWidth = stroke
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_LoaderPainter old) =>
      old.color != color ||
      old.stroke != stroke ||
      old.inset != inset ||
      old.rotation != rotation ||
      old.halfSpan != halfSpan;
}
