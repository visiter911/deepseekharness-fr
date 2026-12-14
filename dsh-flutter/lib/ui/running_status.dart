/// 「深度求索中，用时 N 秒 ···」运行状态行（对应桌面版 RunningStatus）。
///
/// 桌面版的形态（`RunningStatus.tsx` + `RunningWhaleTail.tsx`）：
///   * 左边一枚鲸鱼尾巴（APNG 动画；不支持 mask 时退回静态 SVG path）；
///   * 右边一行文字「深度求索中，用时 D ···」；
///   * 文字是 **shimmer** 效果（`TextShimmer`）：一道亮带从左往右扫过；
///   * 颜色是 deep-diving 专用蓝，与普通正文/次要文字都不同。
///
/// 这里按同样形态实现，但用 Flutter 的方式：
///   * 图标用 `CustomPainter` 画那条 **完全一致** 的 SVG path（path 数据照抄
///     `RunningWhaleTail.tsx` 的 REST_PATH，不自己重画形状）；
///   * shimmer 用 `ShaderMask` + 横向滑动的 `LinearGradient`；
///   * 时长每秒刷新一次（桌面版 `LIVE_RUN_CLOCK_INTERVAL_MS`）。
///
/// 为什么要有这一行：手机端此前只在助手行里放了三个跳动的点，没有任何
/// 「正在思考/已用时多久」的反馈。用户明确要求「发送后弹出鲸鱼尾巴图标和
/// 深度思考中」，这行就是那个反馈。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';

/// 桌面版 `RunningWhaleTail.tsx` 里那条静止态的 path（viewBox 0 0 16 16）。
///
/// 直接照抄而不是重画：形状要与桌面版逐像素一致，凭眼睛重画必然会有偏差。
const String _whaleTailPath =
    'M8.844 13.742C8.967 12.328 8.45 10.4 8.45 9.65C8.45 8.94 8.88 8.43 9.6 8.43'
    'C11.285 8.43 12.106 8.281 12.685 8.104C13.71 7.791 14.585 6.768 15.055 5.945'
    'C15.137 5.803 14.99 5.641 14.829 5.671C13.829 5.86 12.828 5.376 11.827 4.978'
    'C10.659 4.514 9.491 4.707 8.935 4.876C8.805 4.915 8.658 4.819 8.636 4.686'
    'C8.468 3.643 7.405 2.615 5.498 2.238C4.54 2.048 3.748 1.574 3.347 1.202'
    'C3.252 1.113 3.088 1.125 3.03 1.242C2.628 2.059 2.168 3.82 5.248 6.115'
    'C5.82 6.494 6.31 6.785 6.574 7.637C6.72 8.104 6.157 9.168 6.061 9.368'
    'C5.157 11.27 5.089 12.19 4.926 13.742';

/// deep-diving 主色 / shimmer 色（桌面版 `--dsw-alias-label-deep-diving`）。
///
/// 桌面用 `color-mix()`，这里把混合结果**算成常量**，免得运行时再解析：
///   * 亮色主色 = deepseek-500(65,118,230) 70% + blue-950(23,37,84) 30%
///     -> rgb(52,94,186)
///   * 亮色 shimmer = 同两色 30/70 -> rgb(36,61,128)
///   * 暗色主色 = deepseek-450(86,134,254) 55% + neutral-bluish-400(173,178,184) 45%
///     -> rgb(125,154,223)
///   * 暗色 shimmer = blue-300(147,197,253) 65% + deepseek-400(122,170,255) 35%
///     -> rgb(138,188,254)
///
/// 全部与桌面 `design-platform.css:251-252 / 403-404` 的混合口径一致。
const Color _deepDivingLight = Color(0xFF345EBA);
const Color _deepDivingLightShimmer = Color(0xFF243D80);
const Color _deepDivingDark = Color(0xFF7D9ADF);
const Color _deepDivingDarkShimmer = Color(0xFF8ABCFE);

/// 时钟刷新间隔。桌面版是 400ms；这里 1 秒足够（文字只显示到「秒」）。
const Duration _tick = Duration(milliseconds: 400);

/// 时长文本：与原版 `formatRunDuration` 同口径 ——
///
/// 不足 1 秒按 1 秒（原版是 `Math.max(1000, now - startTime)`，
/// 所以刚发出那一刻也不会显示「0秒」）；
/// 满 60 秒转「M分S秒」，整除时省略「0秒」。
///
/// 抽成顶层函数是为了可被单测直接钉住口径 —— 它纯输入输出，不依赖时钟。
String formatRunDuration(Duration d) {
  final secs = d.inSeconds < 1 ? 1 : d.inSeconds;
  if (secs < 60) return '$secs秒';
  final m = secs ~/ 60;
  final s = secs % 60;
  return s == 0 ? '$m分' : '$m分$s秒';
}

/// 「深度求索中」运行状态行。
class RunningStatus extends StatefulWidget {
  const RunningStatus({
    super.key,
    required this.startTime,
    this.paused = false,
    this.holding = false,
  });

  /// 本轮开始时间；`null` 表示还没拿到（这时只显示「深度求索中」不带时长）。
  final DateTime? startTime;

  /// Client 暂时观察不到会话时冻结时长（对应桌面版 `paused`）。
  final bool paused;

  /// 占位但不显示（会话在本轮关闭前就停了时用）。
  final bool holding;

  @override
  State<RunningStatus> createState() => _RunningStatusState();
}

class _RunningStatusState extends State<RunningStatus> {
  Timer? _timer;
  late DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _restartTimer();
  }

  @override
  void didUpdateWidget(covariant RunningStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.startTime != widget.startTime ||
        oldWidget.paused != widget.paused ||
        oldWidget.holding != widget.holding) {
      _restartTimer();
    }
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = null;
    if (widget.startTime == null || widget.paused || widget.holding) return;
    _now = DateTime.now();
    _timer = Timer.periodic(_tick, (_) {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }



  @override
  Widget build(BuildContext context) {
    if (widget.holding) return const SizedBox.shrink();
    final pal = DshPalette.of(context);
    final dark = pal.dark;
    final main = dark ? _deepDivingDark : _deepDivingLight;
    final shimmer = dark ? _deepDivingDarkShimmer : _deepDivingLightShimmer;
    final reduce = reduceMotionOf(context);

    final start = widget.startTime;
    final label = (start == null || widget.paused)
        ? '深度求索中 ···'
        : '深度求索中，用时 ${formatRunDuration(_now.difference(start))} ···';

    // 原版 `.running`（ChatView.module.css:218-228）骑正文轴：
    //   字号 `calc(var(--dsh-content-font-size, 14px) - 2px)`
    //   行高 `calc(22px + var(--dsh-content-font-delta, 0px))`
    // 鲸鱼尾巴的固定框也按 `calc(14px + delta)` 缩放（:281-290 的 .runningIcon）。
    // 注意「size − 2」里的 size 是**用户设置值**，所以这里必须先取 size(14)，
    // 再减 2；写成固定 12 会让这一行永远不吃字号设置。
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double textSize = metrics.size(14) - 2;
    final double tailSize = metrics.size(14);

    return Padding(
      // 与原版 tail slot 的 16px 偏移 + 28px 行高一档；这里上下各留 4px，
      // 由外层 flow gap 负责与相邻行的间距。
      padding: const EdgeInsets.only(top: 4, bottom: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _WhaleTail(color: main, size: tailSize),
          const SizedBox(width: 6),
          Flexible(
            child: _ShimmerText(
              text: label,
              color: main,
              shimmerColor: shimmer,
              active: !reduce,
              fontSize: textSize,
              lineHeight: metrics.line(22),
            ),
          ),
        ],
      ),
    );
  }
}

/// 鲸鱼尾巴图标：用 `CustomPainter` 描那条 path（描边宽 1，与桌面 SVG 一致）。
class _WhaleTail extends StatelessWidget {
  const _WhaleTail({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _WhaleTailPainter(color: color),
        isComplex: false,
      ),
    );
  }
}

class _WhaleTailPainter extends CustomPainter {
  const _WhaleTailPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // 原版 viewBox 是 0 0 16 16；把路径按 size/16 缩放铺满。
    final scale = size.width / 16.0;
    canvas.save();
    canvas.scale(scale, scale);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color;
    canvas.drawPath(_parseSvgPath(_whaleTailPath), paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _WhaleTailPainter old) => old.color != color;
}

/// 极简 SVG path 解析：只支持这条 path 用到的 M/C/L 与绝对坐标。
///
/// 不引第三方库：整份数据只有一条 path，为它加依赖不值得。解析失败时返回空
/// path（画出来就是没有图标），不会崩。
Path _parseSvgPath(String d) {
  final path = Path();
  final tokens = <double>[];
  final commands = <String>[];
  final re = RegExp(r'([MCLZ])([^MCLZ]*)');
  for (final m in re.allMatches(d)) {
    commands.add(m.group(1)!);
    final nums = m.group(2)!;
    final numRe = RegExp(r'-?\d+\.?\d*');
    for (final n in numRe.allMatches(nums)) {
      tokens.add(double.parse(n.group(0)!));
    }
  }
  var i = 0;
  for (final cmd in commands) {
    switch (cmd) {
      case 'M':
        if (i + 1 >= tokens.length) return path;
        path.moveTo(tokens[i], tokens[i + 1]);
        i += 2;
        break;
      case 'C':
        if (i + 5 >= tokens.length) return path;
        path.cubicTo(
          tokens[i], tokens[i + 1],
          tokens[i + 2], tokens[i + 3],
          tokens[i + 4], tokens[i + 5],
        );
        i += 6;
        break;
      case 'L':
        if (i + 1 >= tokens.length) return path;
        path.lineTo(tokens[i], tokens[i + 1]);
        i += 2;
        break;
      case 'Z':
        path.close();
        break;
    }
  }
  return path;
}

/// shimmer 文字：一道亮带从左往右反复扫过。
///
/// 桌面版是 CSS `background-clip:text` + `background-position` 动画；
/// Flutter 侧用 `ShaderMask` 把渐变裁到文字上，再让渐变横向平移。
class _ShimmerText extends StatefulWidget {
  const _ShimmerText({
    required this.text,
    required this.color,
    required this.shimmerColor,
    required this.active,
    required this.fontSize,
    required this.lineHeight,
  });

  final String text;
  final Color color;
  final Color shimmerColor;
  final bool active;

  /// 字号：原版 `calc(--dsh-content-font-size - 2px)`，随设置轴平移。
  final double fontSize;

  /// 行高：原版 `calc(22px + content-delta)`。
  final double lineHeight;

  @override
  State<_ShimmerText> createState() => _ShimmerTextState();
}

class _ShimmerTextState extends State<_ShimmerText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _c.repeat();
  }

  @override
  void didUpdateWidget(covariant _ShimmerText old) {
    super.didUpdateWidget(old);
    if (widget.active && !_c.isAnimating) {
      _c.repeat();
    } else if (!widget.active && _c.isAnimating) {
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
    final style = DshText.secondary.copyWith(
      color: widget.color,
      // 原版 `.running`：字号 = 用户设置值 − 2、行高 = 22 + content-delta（:226-227）。
      fontSize: widget.fontSize,
      height: widget.lineHeight / widget.fontSize,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    if (!widget.active) {
      return Text(widget.text, style: style, maxLines: 1,
          overflow: TextOverflow.ellipsis);
    }
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) {
        // 亮带位置：-1 -> 2 扫过整行。用 3 倍宽度保证首尾都在画布外。
        final t = _c.value;
        return ShaderMask(
          blendMode: BlendMode.srcIn,
          shaderCallback: (Rect bounds) {
            return LinearGradient(
              begin: Alignment(-1.0 + 3.0 * t, 0),
              end: Alignment(0.0 + 3.0 * t, 0),
              colors: <Color>[
                widget.color,
                widget.shimmerColor,
                widget.color,
              ],
              stops: const <double>[0.0, 0.5, 1.0],
            ).createShader(bounds);
          },
          child: child,
        );
      },
      child: Text(widget.text, style: style, maxLines: 1,
          overflow: TextOverflow.ellipsis),
    );
  }
}
