import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 右栏页签条：可压缩的 chip 盒 + 两端 24px 滚动渐隐 + 标题不被省略号截断。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * `ui-dockkit/src/client/components/dockkit.module.css` 的 `.stripTabs`：
///     `flex: 0 1 auto; overflow-x: auto; scrollbar-width: none;
///      scroll-padding-inline: max(0px, min(24px, calc(50% - 50.5px)));
///      mask-image: linear-gradient(...起始边 0→24px 加深、结束边 24→0 放松...)`
///     （注释见该文件 :252-258、:291-312、:322-331）；
///   * `.tab`：`min-width: 80px; max-width: 170px; height: 28px; padding: 0 10px;
///      border-radius: var(--dsw-radius-sm)`；
///   * `.tabTitle`：`overflow: hidden` + 只遮末尾 16px 的线性渐变——
///     **标题永不加省略号**（同一文件 :426-436）；活动 chip 时遮罩扩展到最后 14px，
///     给叠在标题上的关闭按钮让位（:440-447）；关闭按钮宽 14px、不在流内（:398-402）。
///
/// 与原版的差别：原版的渐隐是 scroll-driven animation 读滚动位置算出来的，
/// 这里用 [LayoutBuilder] + [ScrollController] 的偏移在 build 时算同样的两个长度；
/// 视觉（起止 24px 的线性遮罩）与「停在两端时该边恒为满」一致。
class W6TabStrip extends StatefulWidget {
  const W6TabStrip({
    super.key,
    required this.pal,
    required this.labels,
    required this.selected,
    required this.onSelect,
    this.minChipWidth = 80,
    this.maxChipWidth = 170,
  });

  final DshPalette pal;
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelect;

  /// `.tab` 的 `min-width: 80px`。
  final double minChipWidth;

  /// `.tab` 的 `max-width: 170px`。
  final double maxChipWidth;

  @override
  State<W6TabStrip> createState() => _W6TabStripState();
}

/// `.stripTabs` 的渐隐带宽（`--dsh-dockkit-strip-fade: 24px`）。
const double kW6StripFade = 24;

/// `.tab` 的左右内边距（`padding: 0 10px`）。
const double _kChipPadding = 10;

/// `.tabTitle` 的末尾渐隐宽度（`mask-image: ... calc(100% - 16px)`）。
const double _kTitleFade = 16;

/// 活动 chip 时标题让给关闭按钮的宽度（`:440-447` 的 `calc(100% - 30px)` → `-14px`）。
const double _kTitleFadeWithClose = 14;

class _W6TabStripState extends State<W6TabStrip> {
  final ScrollController _scroll = ScrollController();

  /// 每个 chip 的 BuildContext，用来把选中的那颗滚进视野（`.scrollIntoView`）。
  final List<GlobalKey> _chipKeys = <GlobalKey>[];

  @override
  void initState() {
    super.initState();
    _syncKeys();
  }

  @override
  void didUpdateWidget(covariant W6TabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncKeys();
    if (oldWidget.selected != widget.selected) {
      // 选中项变了：等这一帧布局完成再滚（活动 chip 用 nearest 对齐，
      // 并用 scroll-padding 让它停在渐隐带内侧，`scroll-padding-inline`）。
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
    }
  }

  void _syncKeys() {
    while (_chipKeys.length < widget.labels.length) {
      _chipKeys.add(GlobalKey());
    }
    while (_chipKeys.length > widget.labels.length) {
      _chipKeys.removeLast();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// 把选中的 chip 滚到可见处，同时**不**让它落在两端 24px 的渐隐带里。
  ///
  /// 原版用 `scroll-padding-inline: max(0px, min(24px, calc(50% - 50.5px)))`：
  /// 盒子够宽时留满 24px；窄到放不下「一颗 chip + 两侧留白」时按 `50% - 50.5` 收窄，
  /// 保证 chip 本身仍完整可见（CSS 注释 `:305-311`）。
  void _revealSelected() {
    if (!mounted || !_scroll.hasClients) return;
    final int index = widget.selected;
    if (index < 0 || index >= _chipKeys.length) return;
    final BuildContext? chip = _chipKeys[index].currentContext;
    if (chip == null) return;
    final RenderObject? box = chip.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final RenderObject? parent = _scroll.position.context.storageContext.findRenderObject();
    final double viewport = parent is RenderBox && parent.hasSize
        ? parent.size.width
        : _scroll.position.viewportDimension;
    final double padding = math.max(0, math.min(kW6StripFade, viewport / 2 - 50.5));
    final double current = _scroll.position.pixels;
    // chip 在滚动内容里的左/右边缘；ScrollController 只服务水平条（本地只有一个）。
    final double left = _offsetOf(box);
    final double right = left + box.size.width;
    double target = current;
    if (left - padding < current) {
      target = left - padding;
    } else if (right + padding > current + viewport) {
      target = right + padding - viewport;
    }
    final double max = _scroll.position.maxScrollExtent;
    target = math.max(0, math.min(max, target));
    if (target == current) return;
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
    );
  }

  /// chip 在滚动内容坐标系里的左边缘（沿父链累加 RenderBox 的 offset）。
  double _offsetOf(RenderBox child) {
    double offset = 0;
    RenderObject? node = child;
    while (node is RenderBox && node.parent is RenderObject) {
      // ignore: avoid_dynamic_calls
      final RenderObject parent = node.parent!;
      if (parent is RenderBox) {
        // ignore: deprecated_member_use
        offset += node.localToGlobal(Offset.zero, ancestor: parent).dx + 0;
        node = parent;
      } else {
        break;
      }
    }
    return offset;
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return Expanded(
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double width = constraints.maxWidth;
          return NotificationListener<ScrollNotification>(
            // 滚动位置一变就要重算两端渐隐（原版是 scroll-driven animation，
            // 这里等价地在 build 里读 offset）。
            onNotification: (ScrollNotification n) {
              if (mounted) setState(() {});
              return false;
            },
            child: SingleChildScrollView(
              controller: _scroll,
              scrollDirection: Axis.horizontal,
              physics: const ClampingScrollPhysics(),
              child: ShaderMask(
                // 只在有被藏起来的 chip 的那一侧渐隐：起始边从 0 加深到 24px、
                // 结束边从 24px 放松到 0（CSS `@property` + animation-range）。
                shaderCallback: (Rect bounds) {
                  final double start = _fadeStart(bounds.width);
                  final double end = _fadeEnd(bounds.width);
                  return LinearGradient(
                    colors: const <Color>[Color(0x00000000), Color(0xFF000000), Color(0xFF000000), Color(0x00000000)],
                    stops: <double>[0, start / bounds.width, 1 - end / bounds.width, 1],
                  ).createShader(bounds);
                },
                blendMode: BlendMode.dstIn,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (int i = 0; i < widget.labels.length; i++)
                      _chip(pal, i, width),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 起始边当前应遮多深：滚动偏移在前 24px 内从 0 线性加深到 24。
  double _fadeStart(double width) {
    if (!_scroll.hasClients) return 0;
    final double offset = _scroll.position.pixels;
    return math.min(kW6StripFade, math.max(0, offset));
  }

  /// 结束边当前应遮多深：离到底还有 d 时，遮 24→0（最后 24px 内线性放松）。
  double _fadeEnd(double width) {
    if (!_scroll.hasClients) return 0;
    final double remaining = _scroll.position.maxScrollExtent - _scroll.position.pixels;
    return math.min(kW6StripFade, math.max(0, remaining));
  }

  /// 一颗 chip：`min-width 80 / max-width 170 / height 28 / padding 0 10 / r-sm`（`.tab`）。
  Widget _chip(DshPalette pal, int index, double stripWidth) {
    final bool active = index == widget.selected;
    return GestureDetector(
      key: _chipKeys[index],
      onTap: () => widget.onSelect(index),
      behavior: HitTestBehavior.opaque,
      child: Container(
        // chip 会先压缩到 80px 再让整条滚动（`.stripTabs { flex: 0 1 auto }`）。
        constraints: BoxConstraints(minWidth: widget.minChipWidth, maxWidth: widget.maxChipWidth),
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: _kChipPadding),
        alignment: Alignment.centerLeft,
        margin: const EdgeInsets.only(right: 2),
        decoration: BoxDecoration(
          color: active ? pal.bgLayer2 : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: ShaderMask(
          // 标题只遮末尾 16px、**不加省略号**（`.tabTitle` 的 mask-image）；
          // 活动 chip 时收窄到 14px，把最后那段让给叠在上面的关闭位。
          shaderCallback: (Rect bounds) {
            final double fade = active ? _kTitleFadeWithClose : _kTitleFade;
            return LinearGradient(
              colors: const <Color>[Color(0xFF000000), Color(0xFF000000), Color(0x00000000)],
              stops: <double>[0, 1 - fade / bounds.width, 1],
            ).createShader(bounds);
          },
          blendMode: BlendMode.dstIn,
          child: Text(
            widget.labels[index],
            maxLines: 1,
            softWrap: false,
            // 不设 overflow: ellipsis —— 原版标题永不被省略号截断。
            overflow: TextOverflow.clip,
            style: TextStyle(
              fontSize: 13,
              height: 18 / 13,
              fontWeight: FontWeight.w500,
              color: active ? pal.businessPrimary : pal.labelSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
