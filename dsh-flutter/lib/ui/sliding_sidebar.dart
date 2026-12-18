import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'motion.dart';

/// 可滑出 / 收起的侧栏容器：内容常驻，侧栏按需从左侧划出，内容同时虚化。
///
/// 为什么不用 Scaffold.drawer：
/// Scaffold 的抽屉只对外暴露「开/关」两个状态（onDrawerChanged 是 bool），
/// 拿不到拖动过程中的连续进度。而「虚化划出」要求模糊量跟着手指走 ——
/// 只有自己持有 AnimationController 才能做到。这里保留语义上的等价物：
///   * 左缘 24px 起手横滑可拉开（等价 drawerEnableOpenDragGesture）；
///   * 打开后右滑 / 点遮罩可收起；
///   * 系统返回键先收侧栏（用 LocalHistoryEntry，与 Scaffold 的做法一致）。
///
/// 尺寸沿用原侧栏的夹取规则：min(280, 视口宽 - 48)。
class SlidingSidebar extends StatefulWidget {
  const SlidingSidebar({
    super.key,
    required this.panel,
    required this.child,
    this.persistent = false,
    this.persistentWidth = 280,
  });

  /// 侧栏内容。构建时拿到的是侧栏自己的 BuildContext。
  final WidgetBuilder panel;

  /// 常驻内容（会话页）。
  final Widget child;

  /// 宽屏（平板）模式：侧栏常驻在左侧，而不是抽屉。
  ///
  /// 为 false 时行为与以前完全一致（虚化划出、左缘横滑、先收侧栏）。
  /// 为 true 时：面板固定占 [persistentWidth]，无遮罩、无模糊、无横滑，
  /// 不添加历史记录（侧栏不弹出，返回键直接退出页面）。
  final bool persistent;

  /// 常驻模式下面板占的宽度。
  final double persistentWidth;

  @override
  State<SlidingSidebar> createState() => SlidingSidebarState();
}

class SlidingSidebarState extends State<SlidingSidebar>
    with SingleTickerProviderStateMixin {
  /// 0 = 完全收起，1 = 完全展开。
  late final AnimationController _progress;

  /// 逻辑开合状态（与 [_progress] 的中间值无关）。
  bool _open = false;

  /// 打开时压进 Navigator 的一条历史记录：系统返回键先关侧栏而不是退页面。
  LocalHistoryEntry? _history;

  /// 本次手势的起点进度。
  double _dragBase = 0;

  /// 正在销毁：此时不能再查祖先（reduceMotionOf 要读 MediaQuery，
  /// 已停用的 Element 上查祖先会断言失败），也不能再启动动画。
  bool _disposing = false;

  /// 侧栏宽度（收起时不占内容宽度）。
  double _width = 280;

  @override
  void initState() {
    super.initState();
    // 时长与 Material 抽屉默认一致（246ms 进入 / 反向略快），手感不突兀。
    _progress = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      reverseDuration: const Duration(milliseconds: 210),
    );
  }

  @override
  void dispose() {
    _disposing = true;
    _removeHistory();
    _progress.dispose();
    super.dispose();
  }

  /// 侧栏当前是否打开。
  bool get isOpen => _open;

  /// 直接置位（跳过动画）。减少动效时用它，避免长动画。
  void _setImmediate(double value) {
    _progress.value = value.clamp(0.0, 1.0);
    _syncOpen(_progress.value > 0.5);
  }

  void _syncOpen(bool next) {
    if (_open == next) return;
    _open = next;
    if (next) {
      _pushHistory();
    } else {
      _removeHistory();
    }
    if (mounted) setState(() {});
  }

  void _pushHistory() {
    if (_history != null) return;
    final ModalRoute<dynamic>? route = ModalRoute.of(context);
    if (route == null) return;
    final LocalHistoryEntry entry = LocalHistoryEntry(
      onRemove: () {
        _history = null;
        // 侧栏还开着就说明是系统返回键触发的：把动画收回原位。
        // 销毁期不能走这条路径（祖先查找会断言失败）。
        if (_open && mounted && !_disposing) _animateTo(0);
      },
    );
    _history = entry;
    route.addLocalHistoryEntry(entry);
  }

  void _removeHistory() {
    final LocalHistoryEntry? entry = _history;
    if (entry == null) return;
    _history = null;
    entry.remove();
  }

  Future<void> _animateTo(double target) {
    if (_disposing) return Future<void>.value();
    if (reduceMotionOf(context)) {
      _setImmediate(target);
      return Future<void>.value();
    }
    if (target >= 1) {
      _syncOpen(true);
      return _progress.animateTo(1.0, curve: Curves.easeOutCubic);
    }
    _syncOpen(false);
    return _progress.animateTo(0.0, curve: Curves.easeInCubic);
  }

  /// 打开侧栏。
  void open() => _animateTo(1);

  /// 收起侧栏。
  void close() => _animateTo(0);

  /// 开合切换。
  void toggle() => _open ? close() : open();

  /// 常驻形态：Row[侧栏, 内容]。侧栏不参与手势、历史栈与遮罩。
  ///
  /// 为什么用 Row 而不是在 Stack 里定位：常驻时必须真的让出宽度给内容列，
  /// 否则内容列仍按整屏宽算 metrics，会被侧栏压在下面。
  Widget _buildPersistent() {
    final double width = widget.persistentWidth;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(width: width, child: widget.panel(context)),
        Expanded(child: widget.child),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.persistent) return _buildPersistent();
    final double viewportWidth = MediaQuery.sizeOf(context).width;
    _width = (viewportWidth - 48).clamp(0.0, 280.0);
    final DshPalette pal = DshPalette.of(context);
    final bool reduce = reduceMotionOf(context);

    return AnimatedBuilder(
      animation: _progress,
      builder: (BuildContext context, Widget? _) {
        final double v = Curves.easeOutCubic.transform(_progress.value);
        final bool visible = _progress.value > 0;
        return Stack(
          children: <Widget>[
            // 内容：始终占满，侧栏打开时叠加模糊与压暗（"虚化划出"）。
            Positioned.fill(child: widget.child),
            if (visible)
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: !_open,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: close,
                    child: Stack(
                      children: <Widget>[
                        // 模糊量跟进度走：0 → 6px。BackdropFilter 只影响其下方已绘制
                        // 的内容，所以必须叠在内容之上、侧栏之下。
                        Positioned.fill(
                          child: BackdropFilter(
                            filter: ImageFilter.blur(
                              sigmaX: 6 * v,
                              sigmaY: 6 * v,
                            ),
                            child: const ColoredBox(color: Color(0x00000000)),
                          ),
                        ),
                        // 压暗层：模糊之外再降一点亮度，侧栏文字才有对比。
                        Positioned.fill(
                          child: ColoredBox(
                            color: const Color(0xFF000000).withValues(alpha: 0.26 * v),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            // 关闭态：左缘热区，横滑拉开。
            if (!_open)
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: _kEdgeDragWidth,
                // 必须给一个撑满的子节点：GestureDetector 没有 child 时
                // 渲染对象尺寸为 0，命中测试永远打不中，横滑根本拉不开
                //（真机实测过：从 x=3 拖到 x=260 侧栏毫无反应）。
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onHorizontalDragStart: (DragStartDetails d) {
                    _dragBase = _progress.value;
                  },
                  onHorizontalDragUpdate: (DragUpdateDetails d) {
                    // 减少动效时不跟手，松手后再到位。
                    if (reduce) return;
                    _progress.value =
                        (_dragBase + d.primaryDelta! / _width).clamp(0.0, 1.0);
                    _syncOpen(_progress.value > 0.5);
                  },
                  onHorizontalDragEnd: (DragEndDetails d) {
                    final double vel = d.primaryVelocity ?? 0;
                    if (vel.abs() > 400) {
                      if (vel > 0) {
                        open();
                      } else {
                        close();
                      }
                    } else if (_progress.value > 0.45) {
                      open();
                    } else {
                      close();
                    }
                  },
                  child: const SizedBox.expand(),
                ),
              ),
            // 侧栏面板：整体左移出屏，随进度回位。
            if (visible)
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: _width,
                child: Transform.translate(
                  offset: Offset(-_width * (1 - v), 0),
                  child: GestureDetector(
                    onHorizontalDragStart: (DragStartDetails d) {
                      _dragBase = _progress.value;
                    },
                    onHorizontalDragUpdate: (DragUpdateDetails d) {
                      if (reduce) return;
                      _progress.value =
                          (_dragBase + d.primaryDelta! / _width).clamp(0.0, 1.0);
                      _syncOpen(_progress.value > 0.5);
                    },
                    onHorizontalDragEnd: (DragEndDetails d) {
                      final double vel = d.primaryVelocity ?? 0;
                      if (vel.abs() > 400) {
                        if (vel < 0) {
                          close();
                        } else {
                          open();
                        }
                      } else if (_progress.value > 0.45) {
                        open();
                      } else {
                        close();
                      }
                    },
                    // 侧栏内部也有自己的点击目标，这里不包 opaque，避免吃掉它们。
                    behavior: HitTestBehavior.translucent,
                    child: Material(
                      color: pal.bgBase,
                      child: SafeArea(
                        right: false,
                        child: Builder(builder: widget.panel),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 左缘起手热区宽度。太小不好滑，太大抢内容里的点击。
const double _kEdgeDragWidth = 24;

/// 取侧栏状态（供侧栏内部的按钮关掉自己用）。
///
/// 为什么需要它：侧栏不是一条 Navigator 路由（Scaffold 的抽屉靠
/// LocalHistoryEntry 让 Navigator.pop 恰好关掉抽屉），所以侧栏内部
/// 不能再用 Navigator.pop 来「关闭自己」—— 那会把整个页面弹掉。
SlidingSidebarState? slidingSidebarOf(BuildContext context) {
  return context.findAncestorStateOfType<SlidingSidebarState>();
}

/// 关闭当前侧栏；没有侧栏时什么都不做。
void closeSlidingSidebar(BuildContext context) {
  slidingSidebarOf(context)?.close();
}