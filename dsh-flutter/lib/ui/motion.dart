import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

/// 全局动效开关。
///
/// 两处来源，任一为真则所有动效时长归零、行为退回纯静态：
///   1. 系统「减少动态效果」无障碍设置（MediaQuery.disableAnimations）；
///   2. 编译期开关 --dart-define=DSH_REDUCE_MOTION=1，用于排查卡顿是否由动画引起。
///
/// 用 String.fromEnvironment 比对而不是 bool.fromEnvironment：
/// 后者只认 "true"/"false"，传 "1" 会静默返回 false（本项目已经踩过一次）。
const String _reduceMotionFlag = String.fromEnvironment('DSH_REDUCE_MOTION');
const bool _reduceMotionHard = _reduceMotionFlag == '1' || _reduceMotionFlag == 'true';

/// 当前是否应该跳过动效。
bool reduceMotionOf(BuildContext context) {
  if (_reduceMotionHard) return true;
  return MediaQuery.maybeOf(context)?.disableAnimations ?? false;
}

/// 按下反馈：按下时缩小 + 略微变淡，松开回弹。
///
/// 为什么用 Listener 而不是 GestureDetector：
/// 它只观察指针、不参与手势竞争，所以可以安全地包住任意已有交互组件
/// （IconButton / InkWell / GestureDetector），不会把点击吞掉。
///
/// 为什么用 AnimatedScale 而不是自建 AnimationController：
/// 缩放是 transform，只影响 paint、不触发布局；隐式动画在目标值不变时
/// 不会持续调度帧，静止时零开销。
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.child,
    this.scale = 0.92,
    this.duration = const Duration(milliseconds: 90),
    this.enableHaptic = true,
  });

  final Widget child;

  /// 按下时缩到的比例。1.0 表示只变淡不缩放。
  final double scale;

  /// 缩下去的时长；回弹用它的 1.6 倍，看起来更自然。
  final Duration duration;

  /// 是否给触觉反馈。真机上有"咔"的手感，模拟器上是空操作。
  final bool enableHaptic;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _down = false;

  void _set(bool v) {
    if (_down == v || !mounted) return;
    setState(() => _down = v);
    if (v && widget.enableHaptic) {
      // 忽略平台不支持的情况：部分模拟器/机型没有振动马达。
      HapticFeedback.selectionClick().catchError((Object _) {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final reduce = reduceMotionOf(context);
    final d = reduce ? Duration.zero : widget.duration;
    final back = reduce ? Duration.zero : widget.duration * 1.6;
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: _down && !reduce ? widget.scale : 1.0,
        duration: _down ? d : back,
        curve: _down ? Curves.easeOut : Curves.easeOutBack,
        child: AnimatedOpacity(
          opacity: _down ? 0.78 : 1.0,
          duration: _down ? d : back,
          curve: Curves.easeOut,
          child: widget.child,
        ),
      ),
    );
  }
}

/// 消息入场：首次出现时淡入并微微上移。
///
/// 关键约束：**只在第一次挂载时播一次**。
/// 流式期间同一个行 id 的 widget 每 50 ms 就会被重建一次
/// （行数据换了新对象，itemBuilder 造新 widget），
/// 如果用 TweenAnimationBuilder 包在 builder 里，
/// 每次重建都会从 begin 重新播一遍，正文就会不停闪。
/// 所以这里用 StatefulWidget + 只跑一次的 controller：
/// key 不变 → Element 复用 → initState 不会再调用 → 动画不重播。
class RowEntrance extends StatefulWidget {
  const RowEntrance({super.key, required this.child, this.offset = 8});

  final Widget child;

  /// 起始下移的距离（px），0 表示只淡入不位移。
  final double offset;

  @override
  State<RowEntrance> createState() => _RowEntranceState();
}

class _RowEntranceState extends State<RowEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );
  late final Animation<double> _fade =
      CurvedAnimation(parent: _c, curve: Curves.easeOut);
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: Offset(0, widget.offset),
    end: Offset.zero,
  ).animate(CurvedAnimation(parent: _c, curve: Curves.easeOutCubic));

  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 只播一次；reduce motion 下直接落到终态。
    if (_started) return;
    _started = true;
    if (reduceMotionOf(context)) {
      _c.value = 1;
    } else {
      _c.forward();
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
      builder: (context, child) {
        return Opacity(
          opacity: _fade.value,
          child: Transform.translate(offset: _slide.value, child: child),
        );
      },
      child: widget.child,
    );
  }
}
