/// 长会话的轮次导航轨道（原版 TurnNavigator 的 Flutter 版）。
///
/// 原版依据（逐字对照；只读 src/ 与 locale，不读 lib/）：
///  * dsh-client-ui-chat/src/client/chat/TurnNavigator.tsx
///  * dsh-client-ui-chat/src/client/chat/TurnNavigator.module.css
///  * dsh-client-ui-chat/src/client/chat/turn-rail-items.ts（数据 + 预览合并）
///  * dsh-client-ui-chat/src/client/conversation-nodes/turn-navigation.ts
///    （预览文本口径：PROMPT_PREVIEW_LIMIT=50 / RESPONSE_PREVIEW_LIMIT=120）
///  * dsh-client-ui-chat/src/client/locale.ts:102-105（文案）
///  * dsh-session-turn-outline/src/projection.ts（turnOutline 投影形状）
///
/// 手机端的取舍（作业说明允许、且只能这样）：
///  * 原版靠鼠标 hover / 键盘焦点出预览卡，手机上都没有 → 改成**按住**某条
///    刻度时出预览卡（原版 onPointerMove 就是「指针在刻度上就出预览」，
///    按下等价），松手 / 移开即隐藏。
///  * 原版每条刻度本身就是可点按钮（TurnNavigator.tsx:61-77 的 <button>，
///    onClick → onNavigate），**没有**「上一轮 / 下一轮」独立按钮形态。
///    所以这里照它 rail 的样子做：点哪条刻度就跳到哪一轮，不新造按钮。
///  * 「跳到底」在原版是 ChatView 的 toBottom 浮动按钮（ChatView.module.css:388-405），
///    不属于本组件，见报告「接线需求」。
library;

import 'dart:math' as math;

import 'package:flutter/services.dart' show HapticFeedback;
import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
// turnOutline 投影条目的唯一类型定义在数据层（原版 `session-turn-outline`
// 的 `types.ts`），这里只借用，不在 UI 层另造一个同名类。
export '../dsh/turn_outline.dart' show TurnOutlineEntry;
import '../dsh/turn_outline.dart' show TurnOutlineEntry;
import 'chat_metrics.dart';
import 'motion.dart';

/// 原版文案（locale.ts:102-105，逐字照抄）。
abstract final class TurnNavStrings {
  /// chat.turnNavigation.label（:102）。
  static const String label = '轮次导航';

  /// chat.turnNavigation.jump（:103）。
  static String jump(int turn) => '跳转到第 $turn 轮';

  /// chat.turnNavigation.jumpLoad（:104）。
  static String jumpLoad(int turn) => '加载并跳转到第 $turn 轮';

  /// chat.turnNavigation.turn（:105）。
  static String turn(int turn) => '第 $turn 轮';
}

/// 固定节距：相邻刻度间距（TurnNavigator.tsx:29 的 TURN_SPACING_PX）。
const double kTurnSpacing = 10;

/// 轨道首尾各留的内边距（:31 的 RAIL_INSET_PX）。
const double kTurnRailInset = 6;

/// 可滚动端被遮罩吃掉的一段（:33 的 FADE_PX）。
const double kTurnFade = 24;

/// 轨道宽度（.frame width: 28px，TurnNavigator.module.css:34）。
const double kTurnRailWidth = 28;

/// 轨道离滚动区右缘的距离（.frame right: 12px，:34）。
const double kTurnRailRight = 12;

/// 手机上轨道离**屏幕**右缘的距离（逻辑 px）。
///
/// 早先用的是「原版网页口径」`sideClearance + 16 + kTurnRailRight`
/// （手机 16+16+12 = 44），在手机上离手够不着、也浪费横向空间。用户要求贴近
/// 屏幕边缘：12dp。由于滚轮交互需要手指按住轨道（见 [TurnNavigator] 的
/// 长按滚轮），12dp 也顺带让触控目标更靠边、更不容易盖住正文。
const double kTurnRailScreenRight = 12;

/// 轨道右缘距离：手机直接用屏幕边距，**不再叠加** sideClearance + 16。
double turnRailRightOffset(double sideClearance) =>
    sideClearance > 0 ? kTurnRailScreenRight : kTurnRailRight;

/// 轨道最大高度（.frame max-height: min(max(0, band - 64px), 420px)，:38-41）。
const double kTurnRailMaxHeight = 420;

/// 轨道相对可用带高减去的一档（同上的 64px）。
const double kTurnBandReserve = 64;

/// 刻度高（.mark height: 10px，:89）。
const double kTurnMarkHeight = 10;

/// 刻度里那条短横的尺寸（.mark::before width 20 / height 2，:97-109）。
const double kTurnTickWidth = 20;
const double kTurnTickHeight = 2;

/// 预览卡高度上限（--turn-preview-height: 100px，:29）。
const double kTurnPreviewHeight = 100;

/// 预览卡宽度上限（width: min(300px, calc(100cqw - 120px))，:163）。
const double kTurnPreviewMaxWidth = 300;

/// 预览文本口径（turn-navigation.ts:12-13 的两个预算）。
const int kPromptPreviewLimit = 50;
const int kResponsePreviewLimit = 120;

/// 原版 preview() 的逐行移植（turn-navigation.ts:19-41 与
/// projection.ts:36-59 是同一口径）：用空格连接各文本块 → 折叠全部空白 →
/// 截到 limit-1 再补省略号；中途因长度上限提前中断时也补省略号。
String turnPreview(Iterable<String> parts, int limit) {
  String text = '';
  bool unread = false;
  for (final String part in parts) {
    if (text.length >= limit * 2) {
      unread = true;
      break;
    }
    // 单块上限：这条跑在每次结构性更新上，一块超长文本不能被整块拼进来。
    final bool clipped = part.length > limit * 2;
    final String chunk = clipped ? part.substring(0, limit * 2) : part;
    text = text.isEmpty ? chunk : '$text $chunk';
    if (clipped) {
      unread = true;
      break;
    }
  }
  final String normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.length > limit - 1) {
    return '${normalized.substring(0, limit - 1).trimRight()}…';
  }
  return unread ? '$normalized…' : normalized;
}

/// 长按多久进入滚轮模式（到点即进入，仍可当作「按住预览」的延长）。
const Duration kWheelHoldDelay = Duration(milliseconds: 350);

/// 滚轮模式下中心刻度相对原尺寸的缩放（宽/高），以及两侧逐级缩回。
///
/// 三级缩放在视觉上构成「滚轮」，中心 1.8 × 3.0 明显大于相邻两档。
const List<double> kWheelWidthScale = <double>[1.8, 1.45, 1.15, 0.9];
const List<double> kWheelHeightScale = <double>[3.0, 2.2, 1.6, 1.15];

/// 距中心 >= 4 的刻度回落到原尺寸（与静止态默认 scaleX 0.6 / scaleY 1 的比例不同：
/// 这里统一回到「未缩放的原始 20×2」，避免滚轮结束后视觉跳动）。
double wheelScaleAt(int distance, List<double> table) =>
    distance >= 0 && distance < table.length ? table[distance] : 1.0;

/// 一轮在轨道上的刻度。
///
/// 字段照 turn-rail-items.ts:14-24 的 TurnRailItem：轮号、两段有界预览，
/// 以及 anchor.kind 的 loaded / unloaded —— 已载入的刻度直接滚到那一行，
/// 未载入的要先按 seq 分页历史（本客户端没有分页窗口，实际恒为 true，
/// 但两种形态的配色与文案都要在，否则将来接上分页会少一个状态）。
@immutable
class TurnRailItem {
  const TurnRailItem({
    required this.turn,
    this.prompt = '',
    this.response = '',
    this.loaded = true,
  });

  final int turn;
  final String prompt;
  final String response;
  final bool loaded;

  @override
  bool operator ==(Object other) =>
      other is TurnRailItem &&
      other.turn == turn &&
      other.prompt == prompt &&
      other.response == response &&
      other.loaded == loaded;

  @override
  int get hashCode => Object.hash(turn, prompt, response, loaded);
}

/// 原版 mergeTurnRailItems 的逐行移植（turn-rail-items.ts:63-89）。
///
/// 两侧都有的轮保留**已载入**的锚点，只在该窗口自身预览为空时才取投影侧
/// 的预览；只有一侧有的轮原样通过。结果按轮号升序。
List<TurnRailItem> mergeTurnRailItems(
  List<TurnRailItem> loaded,
  List<TurnOutlineEntry> outline,
) {
  final Map<int, TurnRailItem> byTurn = <int, TurnRailItem>{};
  for (final TurnOutlineEntry e in outline) {
    byTurn[e.turn] = TurnRailItem(
      turn: e.turn,
      prompt: e.prompt,
      response: e.response,
      loaded: false,
    );
  }
  for (final TurnRailItem item in loaded) {
    final TurnRailItem preview = byTurn[item.turn] ?? const TurnRailItem(turn: -1);
    byTurn[item.turn] = TurnRailItem(
      turn: item.turn,
      prompt: item.prompt.isNotEmpty ? item.prompt : preview.prompt,
      response: item.response.isNotEmpty ? item.response : preview.response,
      loaded: true,
    );
  }
  if (byTurn.isEmpty) return const <TurnRailItem>[];
  final List<TurnRailItem> out = byTurn.values.toList(growable: false);
  out.sort((TurnRailItem a, TurnRailItem b) => a.turn.compareTo(b.turn));
  return out;
}

/// 原版 .slot 的可用带高（--turn-rail-band =
/// --dsh-conversation-viewport-height - --dsh-composer-height，:26-28）。
///
/// 原版这两个量由 ConversationRoot 的 seat observer 发布到滚动区上；
/// 本客户端没有那条观察链，所以由调用方把「聊天列可用高度」与「输入区高度」
/// 直接传进来，这里只做减法与 clamp，不去猜。
double turnRailBandHeight(double availableHeight, double composerHeight) =>
    math.max(0, availableHeight - composerHeight);

/// 轨道框高度：min(max(0, band - 64), 420)（:38-41）。
double turnRailFrameHeight(double band) =>
    math.min(math.max(0, band - kTurnBandReserve), kTurnRailMaxHeight);

/// 轨道内容高度：首尾各留 inset - spacing/2（:161-162 的
/// paddingStart / paddingEnd），再加每个刻度一个节距。
double turnRailContentHeight(int count) => count <= 0
    ? 0
    : (kTurnRailInset - kTurnSpacing / 2) * 2 + count * kTurnSpacing;

/// 轮次导航轨道。
///
/// 渲染契约完全照原版 TurnNavigator.tsx：
///  * 少于 2 轮整块不画（:227 的 if (items.length < 2) return null）；
///  * 刻度是固定节距的短横，右端对齐、按状态改变长度与颜色
///    （.mark::before + markUnloaded / markPreview / markBusy / markActive）；
///  * 轨道超出可用高度时**在框内滚动**并给可滚动端加渐变淡出（:230-244）；
///  * 当前轮只在「指针不在轨道上」时才自动居中（:212-225）。
class TurnNavigator extends StatefulWidget {
  const TurnNavigator({
    super.key,
    required this.items,
    this.activeTurn,
    this.busyTurn,
    this.composerHeight = 0,
    this.onNavigate,
    this.onPreview,
  });

  final List<TurnRailItem> items;

  /// 当前正在阅读的轮号（null 表示不在任何一轮）。
  final int? activeTurn;

  /// 正在分页历史、跳转未落地的轮号（它的刻度会脉冲）。
  final int? busyTurn;

  /// 输入区占掉的高度；原版从 --dsh-composer-height 读（:27）。
  final double composerHeight;

  /// 刻度被点中时回调（原版 onClick → onNavigate）。
  final void Function(TurnRailItem item)? onNavigate;

  /// 预览出现 / 消失（原版 setPreviewTurn；这里额外给外部观察用）。
  final void Function(TurnRailItem? item)? onPreview;

  @override
  State<TurnNavigator> createState() => _TurnNavigatorState();
}

class _TurnNavigatorState extends State<TurnNavigator>
    with SingleTickerProviderStateMixin {
  final ScrollController _scroll = ScrollController();
  int? _previewTurn;
  int? _focusedTurn;

  /// 长按滚轮交互的中心刻度下标；null = 不在滚轮模式。
  ///
  /// 手指按住轨道不动 [kWheelHoldDelay] 后进入：中心刻度放大，两侧按距离
  /// 逐级缩回；上下拖动切换中心，松手跳到中心那轮
  /// （原版只有 hover 出预览 + 单击跳转，滚轮是手机端的等价增强）。
  int? _wheelIndex;

  /// 长按开始时的中心下标（未变化时松手不跳转，避免「按住看一眼也跳」）。
  int? _wheelStartIndex;

  /// 进入滚轮前是否已按住预览：滚轮期间预览一直给中心轮（由 _setPreview 维护）。

  /// 指针在轨道上：跟随时不能把它从手指底下挪走（原版 pointerInsideRef，:95）。
  bool _pointerInside = false;

  late final AnimationController _busy = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  );

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _busy.addListener(_onBusyTick);
  }

  void _onScroll() {
    if (mounted) setState(() {});
  }

  void _onBusyTick() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncBusy();
  }

  @override
  void didUpdateWidget(covariant TurnNavigator old) {
    super.didUpdateWidget(old);
    _syncBusy();
    final int? preview = _previewTurn;
    if (preview != null &&
        !widget.items.any((TurnRailItem i) => i.turn == preview)) {
      _previewTurn = null;
      widget.onPreview?.call(null);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _followActive();
    });
  }

  /// 原版 .markBusy 脉冲：1s 循环，opacity 1 → 0.35 → 1（:122-124、:201-205）。
  void _syncBusy() {
    final bool animate = widget.busyTurn != null && !reduceMotionOf(context);
    if (animate && !_busy.isAnimating) {
      _busy.repeat();
    } else if (!animate && _busy.isAnimating) {
      _busy.stop();
      _busy.value = 0;
    }
  }

  @override
  void dispose() {
    _busy.removeListener(_onBusyTick);
    _busy.dispose();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  /// 当前轮居中：原版 scrollToIndex(activeIndex, 'if-needed', ...)（:212-225）。
  ///
  /// 「if-needed」的口径在 :190-193：只有刻度中心落在
  /// [scrollPaddingStart, height - scrollPaddingEnd] 之外才滚动 —— 也就是
  /// 选中刻度进了两端各 24px 的淡出带才动手。
  void _followActive() {
    final int? active = widget.activeTurn;
    if (active == null || _pointerInside || !_scroll.hasClients) return;
    final int index =
        widget.items.indexWhere((TurnRailItem i) => i.turn == active);
    if (index < 0) return;
    final double content = turnRailContentHeight(widget.items.length);
    final double viewport = _scroll.position.viewportDimension;
    if (viewport <= 0 || content <= viewport) return;
    final double center = (kTurnRailInset - kTurnSpacing / 2) +
        index * kTurnSpacing +
        kTurnSpacing / 2;
    final double current = _scroll.position.pixels;
    if (center >= current + kTurnFade &&
        center <= current + viewport - kTurnFade) {
      return;
    }
    final double target = center - viewport / 2;
    final double max = math.max(0, content - viewport);
    _scroll.jumpTo(math.max(0, math.min(max, target)));
  }

  void _setPreview(int? turn) {
    if (_previewTurn == turn) return;
    setState(() => _previewTurn = turn);
    if (turn == null) {
      widget.onPreview?.call(null);
      return;
    }
    for (final TurnRailItem item in widget.items) {
      if (item.turn == turn) {
        widget.onPreview?.call(item);
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // 原版 :227 —— 少于 2 轮整块不画。
    if (widget.items.length < 2) return const SizedBox.shrink();

    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics metrics = ChatMetricsScope.of(context);

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double band = turnRailBandHeight(
          constraints.maxHeight,
          widget.composerHeight,
        );
        final double frameHeight = turnRailFrameHeight(band);
        if (frameHeight <= 0) return const SizedBox.shrink();
        final double content = turnRailContentHeight(widget.items.length);
        // 原版 .slot 的 padding-inline: calc(sideClearance + 16px)（:12）
        // 是相对**滚动区**再缩进；.frame 的 right: 12px（:34）在缩进之后。
        final double railRight = turnRailRightOffset(metrics.sideClearance);
        // .frame 的 top: calc(band / 2)（:32）+ transform: translateY(-50%)（:45）。
        final double frameTop = band / 2 - frameHeight / 2;

        final double scrollTop =
            _scroll.hasClients ? _scroll.position.pixels : 0;
        final bool scrollable = content > frameHeight;
        final bool fadeTop = scrollable && scrollTop > 1;
        final bool fadeBottom =
            scrollable && scrollTop < content - frameHeight - 1;

        return Stack(
          children: <Widget>[
            Positioned(
              top: frameTop,
              right: railRight,
              width: kTurnRailWidth,
              height: frameHeight,
              child: Semantics(
                container: true,
                label: TurnNavStrings.label,
                child: Listener(
                  onPointerDown: (_) => _pointerInside = true,
                  onPointerUp: (_) {
                    _pointerInside = false;
                    _setPreview(null);
                    _followActive();
                  },
                  onPointerCancel: (_) {
                    _pointerInside = false;
                    _setPreview(null);
                    _followActive();
                  },
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      // .scroller（:50-56）：纵向滚动、无滚动条、
                      // max-height 继承框高，两端渐变遮罩。
                      Positioned.fill(
                        child: ShaderMask(
                          blendMode: BlendMode.dstIn,
                          shaderCallback: (Rect bounds) => _fadeShader(
                            fadeTop: fadeTop,
                            fadeBottom: fadeBottom,
                            height: frameHeight,
                          ).createShader(bounds),
                          child: SingleChildScrollView(
                            controller: _scroll,
                            physics: const ClampingScrollPhysics(),
                            child: SizedBox(
                              height: content,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                // 长按滚轮（手机等价增强）：按住不动 350ms 进入，
                                // 中心刻度放大、两侧逐级缩回；上下拖动换中心，
                                // 松手跳中心（移动过才跳）。普通点按仍走刻度的
                                // onTap，短按（未达长按时限）照旧只出预览。
                                onLongPressStart: _wheelStart,
                                onLongPressMoveUpdate: _wheelMove,
                                onLongPressEnd: _wheelEnd,
                                onLongPressCancel: _wheelCancel,
                                child: _marks(pal),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (_previewTurn != null)
                        _preview(pal, frameHeight, scrollTop),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }


  /// 长按开始：进入滚轮并锚定手指下的刻度。
  void _wheelStart(LongPressStartDetails details) {
    final int? index = _indexAtLocalY(details.localPosition.dy);
    if (index == null) return;
    HapticFeedback.selectionClick();
    setState(() {
      _wheelIndex = index;
      _wheelStartIndex = index;
    });
    _setPreview(widget.items[index].turn);
  }

  /// 拖动：按手指的局部 y 换中心（contentY = localY + scrollOffset）。
  void _wheelMove(LongPressMoveUpdateDetails details) {
    if (_wheelIndex == null) return;
    final int? index = _indexAtLocalY(details.localPosition.dy);
    if (index == null || index == _wheelIndex) return;
    HapticFeedback.selectionClick();
    setState(() => _wheelIndex = index);
    _setPreview(widget.items[index].turn);
  }

  /// 松手：中心轮移动过才跳转（只按住看预览不算跳转）。
  void _wheelEnd(LongPressEndDetails details) {
    final int? index = _wheelIndex;
    final int? start = _wheelStartIndex;
    setState(() {
      _wheelIndex = null;
      _wheelStartIndex = null;
    });
    _setPreview(null);
    if (index == null) return;
    if (index != start && index >= 0 && index < widget.items.length) {
      widget.onNavigate?.call(widget.items[index]);
    }
  }

  /// 取消（指针被系统抢走）：不跳转，恢复静止态。
  void _wheelCancel() {
    if (_wheelIndex == null) return;
    setState(() {
      _wheelIndex = null;
      _wheelStartIndex = null;
    });
    _setPreview(null);
  }

  /// 轨道局部 y → 刻度下标（取最近中心并夹到 [0, count-1]）。
  ///
  /// 刻度 i 的中心在 content 坐标 `pad + i * kTurnSpacing + kTurnSpacing/2`
  /// （pad = kTurnRailInset - kTurnSpacing/2，见 [_marks]）。
  int? _indexAtLocalY(double localY) {
    final int count = widget.items.length;
    if (count == 0) return null;
    final double scrollOffset =
        _scroll.hasClients ? _scroll.position.pixels : 0;
    final double pad = kTurnRailInset - kTurnSpacing / 2;
    final double contentY = localY + scrollOffset;
    // ignore: avoid_print

    final int index =
        ((contentY - pad - kTurnSpacing / 2) / kTurnSpacing).round();
    return index < 0 ? 0 : (index >= count ? count - 1 : index);
  }

  /// 原版三种 mask-image（.fadeTop / .fadeBottom / .fadeTop.fadeBottom，:62-78）：
  /// 每端 24px 从透明过渡到不透明，中间实心。
  LinearGradient _fadeShader({
    required bool fadeTop,
    required bool fadeBottom,
    required double height,
  }) {
    const Color opaque = Color(0xFF000000);
    const Color clear = Color(0x00000000);
    final double fade = height <= 0
        ? 0
        : math.min(1, kTurnFade / height);
    if (fadeTop && fadeBottom) {
      return LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const <Color>[clear, opaque, opaque, clear],
        stops: <double>[0, fade, 1 - fade, 1],
      );
    }
    if (fadeTop) {
      return LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const <Color>[clear, opaque],
        stops: <double>[0, fade],
      );
    }
    if (fadeBottom) {
      return LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const <Color>[opaque, clear],
        stops: <double>[1 - fade, 1],
      );
    }
    return const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: <Color>[opaque, opaque],
    );
  }

  /// 刻度列（TurnNavigator.tsx:246-264 的 virtualItems.map）。
  Widget _marks(DshPalette pal) {
    final double pad = kTurnRailInset - kTurnSpacing / 2;
    final List<Widget> marks = <Widget>[SizedBox(height: pad)];
    for (final TurnRailItem item in widget.items) {
      marks.add(_mark(pal, item));
    }
    marks.add(SizedBox(height: pad));
    // 固定宽度到轨道宽：命中区域因此覆盖整条竖带（长按进入滚轮时手指落在
    // 刻度左右的空白也算在轨道上）。渲染不变 —— Column 本来就吃满宽度。
    return SizedBox(
      width: kTurnRailWidth,
      child: Column(children: marks),
    );
  }

  /// 一条刻度（TurnNavigator.tsx:52-79 的 TurnMark + .mark 规则 :84-152）。
  ///
  /// 状态优先级照原版 CSS 的书写顺序：基础 scaleX(0.6) →
  /// markUnloaded 0.4 / opacity .6 → markPreview 0.9 / tertiary →
  /// markBusy 脉冲（只改 opacity）→ markActive 1 / primary →
  /// focus-visible 1 / 品牌色（:134-137「键盘焦点压过两种静止态」）。
  Widget _mark(DshPalette pal, TurnRailItem item) {
    final bool active = item.turn == widget.activeTurn;
    final bool previewed = item.turn == _previewTurn;
    final bool busy = item.turn == widget.busyTurn;
    final bool focused = item.turn == _focusedTurn;

    double scaleX = 0.6;
    double scaleY = 1;
    double opacity = 1;
    Color color = pal.borderL4;
    // 滚轮模式：中心刻度明显放大、两侧各三级逐级缩回（见 [kWheelWidthScale]）。
    // 静态缩放（原版 .mark 的 scaleX 规则）在这里被滚轮缩放覆盖，但颜色优先级
    // 仍按原版书写顺序，中心额外压到 labelPrimary 以便一眼认出。
    int wheelDistance = -1;
    if (_wheelIndex != null) {
      wheelDistance = (widget.items.indexOf(item) - _wheelIndex!).abs();
      scaleX = wheelScaleAt(wheelDistance, kWheelWidthScale);
      scaleY = wheelScaleAt(wheelDistance, kWheelHeightScale);
    }
    // 滚轮期间**缩放**完全由 wheelDistance 决定（中心 1.8/3.0、两侧三级递减），
    // 静态的 scaleX 规则只接管颜色，否则 active/previewed 的 scaleX=1/0.9 会把
    // 滚轮的宽度层级抹平。
    final bool wheel = _wheelIndex != null;
    if (focused) {
      if (!wheel) scaleX = 1;
      color = pal.businessPrimary;
    } else if (active) {
      if (!wheel) scaleX = 1;
      color = pal.labelPrimary;
    } else if (previewed) {
      // 滚轮期间中心轮单独走 labelPrimary；非中心仍按原版预览态 0.9。
      if (!wheel) scaleX = 0.9;
      color = pal.labelTertiary;
    } else if (!item.loaded) {
      if (!wheel) scaleX = 0.4;
      opacity = 0.6;
    }
    if (wheelDistance == 0) {
      // 中心刻度永远是滚轮的「当前项」：最亮、最粗。
      color = pal.labelPrimary;
    }
    if (busy) {
      final double t = _busy.isAnimating ? _busy.value : 0;
      // 关键帧 0%/100% opacity 1、50% 0.35（:201-205）。
      opacity = opacity * (1 - 0.65 * (1 - math.cos(2 * math.pi * t)) / 2);
    }

    return SizedBox(
      height: kTurnSpacing,
      child: Semantics(
        button: true,
        // 原版 aria-label（:66-69）：已载入 → jump；未载入 → jumpLoad。
        label: item.loaded
            ? TurnNavStrings.jump(item.turn)
            : TurnNavStrings.jumpLoad(item.turn),
        child: Listener(
          // 原版 onPointerMove → onPreview（:73）：指针落在刻度上就出预览。
          // 触屏没有 hover，按住即等价：按下出预览、松开/取消收回。
          // 用 Listener 而不是 TapGestureRecognizer 的 onTapDown，是为了
          // 不被手势竞技场的 kPressTimeout 推迟（预览要立刻跟手）。
          onPointerDown: (_) {
            _setPreview(item.turn);
            setState(() => _focusedTurn = item.turn);
          },
          onPointerUp: (_) {
            _setPreview(null);
            setState(() => _focusedTurn = null);
          },
          onPointerCancel: (_) {
            _setPreview(null);
            setState(() => _focusedTurn = null);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            // 原版 onClick → onNavigate(item)（:74）。
            onTap: () => widget.onNavigate?.call(item),
            child: Align(
              alignment: Alignment.centerRight,
              child: Opacity(
                opacity: opacity,
                child: Transform.scale(
                  scaleX: scaleX,
                  scaleY: scaleY,
                  // .mark::before 的 transform-origin: right center（:107）。
                  alignment: Alignment.centerRight,
                  child: Container(
                    width: kTurnTickWidth,
                    height: kTurnTickHeight,
                    decoration: BoxDecoration(
                      color: color,
                      // .mark::before 的 border-radius: 2px（:103）。
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 预览卡（TurnNavigator.tsx:267-281 / .preview :154-199）。
  Widget _preview(DshPalette pal, double frameHeight, double scrollTop) {
    final int index =
        widget.items.indexWhere((TurnRailItem i) => i.turn == _previewTurn);
    if (index < 0) return const SizedBox.shrink();
    final TurnRailItem item = widget.items[index];
    final double center = (kTurnRailInset - kTurnSpacing / 2) +
        index * kTurnSpacing +
        kTurnSpacing / 2 -
        scrollTop;
    // top: clamp(0px, calc(center - height/2), 100% - height)（:156-160）。
    final double top = math.max(
      0,
      math.min(
        frameHeight - kTurnPreviewHeight,
        center - kTurnPreviewHeight / 2,
      ),
    );
    final bool dark = pal.dark;
    return Positioned(
      // right: calc(100% + 10px)（:161）：挂到轨道左边 10px 外。
      right: kTurnRailWidth + 10,
      top: top,
      child: IgnorePointer(
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: kTurnPreviewMaxWidth,
            maxHeight: kTurnPreviewHeight,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: turnPreviewSurface(dark),
              borderRadius: BorderRadius.circular(DshRadius.lg),
              boxShadow: <BoxShadow>[
                // --dsw-elevation-panel（gradient-shadow-text.css:33-35）：
                // 0 0 0 0.5px stroke + 0 3px 8px rgba(0,0,0,.03) +
                // 0 0 16px rgba(0,0,0,.02)。
                BoxShadow(color: pal.borderL4, spreadRadius: 0.5),
                const BoxShadow(
                  color: Color(0x08000000),
                  blurRadius: 8,
                  offset: Offset(0, 3),
                ),
                const BoxShadow(color: Color(0x05000000), blurRadius: 16),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  // 原版 :277：preview.prompt || t('chat.turnNavigation.turn')。
                  item.prompt.isEmpty
                      ? TurnNavStrings.turn(item.turn)
                      : item.prompt,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    // .previewPrompt：font-xs-strong-13 = 500 13/20（:184-187）。
                    fontSize: 13,
                    height: 20 / 13,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
                // 原版 :279：response !== '' 才画第二行。
                if (item.response.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      item.response,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        // .previewResponse：margin-top 4、font-xxs-12 = 12/18、
                        // label-caption、line-clamp 3（:189-194）。
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelCaption,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 预览卡底色：--dsw-alias-bg-layer-1（design-platform.css:181 / :333）。
///
/// 亮色 = neutral-bluish-00（纯白）；暗色 = neutral-bluish-875（rgb(35,35,36)）。
/// DshPalette 没有 bg-layer-1 这一档，所以按原版 CSS 的取值写常量。
Color turnPreviewSurface(bool dark) =>
    dark ? const Color(0xFF232324) : const Color(0xFFFFFFFF);
