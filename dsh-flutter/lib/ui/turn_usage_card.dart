/// 本轮 token 用量入口（原版 `TurnUsagePanel`，`TurnUsagePanel.tsx:31-110`）。
///
/// 原版行为逐条：
///   * 触发按钮（`:41-51`）：数据库图标 + `t('message.turnUsage.consumed', {total})`
///     即「用量 {total}」，其中 total 是紧凑计数（`formatCompactCount`，`:18-20`）；
///   * 尺寸（`TurnUsagePanel.module.css:17-47`）：高 `calc(28px + delta)`、
///     `padding: 6px 8px`、`radius-sm`、`color: label-tertiary`、
///     字号 `calc(--dsh-content-font-size-secondary - 1px)`（13-1=12px）、行高 24、
///     `gap: 4px`、图标 15×15；
///   * 窄屏（`:65-79`，`max-width: 480px`）：按钮变成 28px 圆圈、只留图标，标签隐藏；
///     手机整屏都在 480 以下，所以本组件默认走该分支；
///   * 面板（`TurnUsagePanel.tsx:52-107` + `stat-dialog.module.css:3-104`）：
///     `padding: 16px`、`radius-lg`、`specific-menu` 底色、`font-size: 12px`、
///     `line-height: 18px`、标题行（左标题 + 右精确总量）、0.5px 分隔线、
///     两列 `minmax(76px, auto) / minmax(0, 1fr)`、行距 `6px 16px` 的明细表；
///   * 明细行顺序（`:69-104`）：提供方/模型 → 缓存命中 → 未缓存输入 →
///     缓存读取（有才画）→ 缓存写入（有才画）→ 输出（含推理注脚）；
///   * 文案（`locale.ts:193-202`）：「本轮用量」「提供方 / 模型」「缓存命中」
///     「未缓存输入」「缓存读取」「缓存写入」「输出」「（其中推理 {tokens}）」「{count} tok」。
///
/// 触发条件（原版 `TurnTailNodeView.tsx:74-76`）：
/// `detailed && data.tokenUsage !== undefined` —— 也就是只有「性能与用量 = 详细」
/// 且本轮用量**可证明**时才出现这颗按钮。
library;

import 'dart:math' show min;

import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import '../dsh/turn_usage.dart';

/// `message.turnUsage.title`（`locale.ts:193`）。
const String kTurnUsageTitle = '本轮用量';


/// `message.turnUsage.consumed`（`locale.ts:194`）。
const String kTurnUsageConsumed = '用量 {total}';

/// `message.turnUsage.model` / `cacheHit` / `input` / `cacheRead` / `cacheWrite` / `output`。
const String kTurnUsageModel = '提供方 / 模型';
const String kTurnUsageCacheHit = '缓存命中';
const String kTurnUsageInput = '未缓存输入';
const String kTurnUsageCacheRead = '缓存读取';
const String kTurnUsageCacheWrite = '缓存写入';
const String kTurnUsageOutput = '输出';

/// `message.turnUsage.reasoning`（`locale.ts:201`，注意前导空格）。
const String kTurnUsageReasoning = '（其中推理 {tokens}）';

/// `message.turnUsage.count`（`locale.ts:202`）。
const String kTurnUsageCount = '{count} tok';

/// 触发按钮的紧凑标签（原版 `formatCompactCount` ⇒ `t('message.turnUsage.count', {count: formatTokens(...)})`）。
String turnUsageConsumedLabel(TurnTokenUsage usage) =>
    kTurnUsageConsumed.replaceAll('{total}', formatTokens(usage.totalTokens));

/// 精确计数（原版 `formatExactCount`）。
String turnUsageExactCount(int value) =>
    kTurnUsageCount.replaceAll('{count}', formatExactTokens(value));

/// 一行明细（原版 `<dt>/<dd>`）。
class TurnUsageDetail {
  const TurnUsageDetail(this.label, this.value);

  final String label;
  final String value;
}

/// 面板的明细行（原版 `TurnUsagePanel.tsx:68-104` 的顺序逐条照抄）。
List<TurnUsageDetail> turnUsageDetails(TurnTokenUsage usage) {
  final List<TurnUsageDetail> rows = <TurnUsageDetail>[];
  final List<TurnTokenUsageRoute>? routes = usage.routes;
  if (routes != null && routes.isNotEmpty) {
    rows.add(
      TurnUsageDetail(
        kTurnUsageModel,
        routes.map((TurnTokenUsageRoute r) => '${r.provider}/${r.model}').join(', '),
      ),
    );
  }
  final int? cacheRead = usage.cacheReadTokens;
  if (cacheRead != null) {
    final String? hit = formatCacheHitPercent(
      cacheRead,
      usage.totalTokens - usage.outputTokens,
    );
    if (hit != null) rows.add(TurnUsageDetail(kTurnUsageCacheHit, '$hit%'));
  }
  rows.add(TurnUsageDetail(kTurnUsageInput, turnUsageExactCount(usage.uncachedInputTokens)));
  if (cacheRead != null) {
    rows.add(TurnUsageDetail(kTurnUsageCacheRead, turnUsageExactCount(cacheRead)));
  }
  final int? cacheWrite = usage.cacheWriteTokens;
  if (cacheWrite != null) {
    rows.add(TurnUsageDetail(kTurnUsageCacheWrite, turnUsageExactCount(cacheWrite)));
  }
  rows.add(TurnUsageDetail(
    kTurnUsageOutput,
    turnUsageExactCount(usage.outputTokens),
  ));
  return rows;
}

/// 面板里输出行的推理注脚（原版 `TurnUsagePanel.tsx:98-102`），没有则为 null。
String? turnUsageReasoningNote(TurnTokenUsage usage) {
  final int? reasoning = usage.reasoningTokens;
  if (reasoning == null) return null;
  return kTurnUsageReasoning.replaceAll('{tokens}', turnUsageExactCount(reasoning));
}

/// 触发按钮（原版 `TurnUsagePanel.tsx:41-51` 的 `<button>`）。
///
/// 手机端整屏宽度都 < 480px，按原版 `TurnUsagePanel.module.css:65-79` 的窄屏形态
/// 画：28px 见方、padding 6、居中图标、标签隐藏；点开弹出明细面板。
class TurnUsagePanel extends StatefulWidget {
  const TurnUsagePanel({super.key, required this.usage});

  final TurnTokenUsage usage;

  @override
  State<TurnUsagePanel> createState() => _TurnUsagePanelState();
}

class _TurnUsagePanelState extends State<TurnUsagePanel> {
  /// 浮层层：面板画在**屏幕级 Overlay** 里，而不是触发器自己的 Stack 里。
  ///
  /// 修 bug（用户真机 1.9.16）：旧实现把 320 宽的 `TurnUsageDialog` 以
  /// `right: 0` 锚在触发器右缘，而触发器常在消息动作行靠左处 ——
  /// 320 > 触发器左侧余量，面板左缘被推出屏幕，窄屏直接被裁。
  ///
  /// 现在用 `OverlayPortal` + `CompositedTransformTarget/Follower`：浮层与
  /// 触发器在同一个屏幕坐标系里，左右夹紧按**整个视口**算，不受父级
  /// `Stack`/`Positioned`/`clipBehavior` 影响。
  late final OverlayPortalController _portal = OverlayPortalController();

  /// 触发器的屏幕矩形（含尺寸）。每帧在 build 前现量，视口/滚动/流式重建变形
  /// 都会在下一帧反映到面板位置上。
  Rect? _anchor;

  /// 已排了一次“渲染后跟随锚点”的回调，避免同一帧排多次。
  bool _followScheduled = false;

  /// 正在监听的滚动位置（对话列表），以及它的监听回调。
  ScrollPosition? _followedPosition;

  bool _open = false;

  /// 量触发器的屏幕矩形。返回是否与上次不同（据此决定要不要重建）。
  ///
  /// 在 `build` 里调用：父级在这一帧已经把触发器摆好，`getTransformTo(null)`
  /// 读到的是本帧最终位置。只在 `_open` 时量，关闭态省一次布局查询。
  bool _syncAnchor() {
    final RenderBox? box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return false;
    final Rect? next = _globalRectOf(box);
    if (next == null || _anchor == next) return false;
    _anchor = next;
    return true;
  }

  /// 打开期间跟随触发器：滚动 / 键盘顶起 / 旋转都会让触发器在屏幕上移动。
  ///
  /// 旧实现只在打开那一刻量一次，之后面板停在旧位置。这里在每一帧的
  /// 渲染后回调里比对锚点，**变化时才** `setState`（避免每帧重建抖动的开销），
  /// 面板与触发器一起移动。回调只在 `_open` 且已挂出浮层时排队。
  void _scheduleAnchorFollow() {
    if (!_open || _followScheduled) return;
    _followScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followScheduled = false;
      if (!mounted || !_open) return;
      if (_syncAnchor()) setState(() {});
    });
  }

  /// 挂一个「滚动位置变化」监听：面板只在自己重建时才重算锚点，而滚动、
  /// 键盘顶起、旋转都不会重建它。滚到哪一帧就跟到哪一帧。
  ///
  /// `Scrollable.of(context)` 是最近的滚动祖先（对话列表）；找不到就退化成
  /// 在 `didChangeDependencies` 里一次性的 post-frame 重测。
  void _attachScrollFollow() {
    final ScrollableState? scrollable = Scrollable.maybeOf(context);
    final ScrollPosition? pos = scrollable?.position;
    if (identical(pos, _followedPosition)) return;
    _followedPosition?.removeListener(_onScroll);
    _followedPosition = pos;
    pos?.addListener(_onScroll);
  }

  void _onScroll() {
    if (!mounted || !_open) return;
    // 监听器可能在布局**之前**被通知（`jumpTo` 会在同一次通知里改 offset），
    // 那时触发器的全局矩形还是旧值。所以先立刻试一次，再在渲染后排一次兜底。
    if (_syncAnchor()) setState(() {});
    _scheduleAnchorFollow();
  }

  /// 打开/关闭：打开时 **先量锚点再挂浮层**，浮层第一帧就有正确落位。
  void _setOpen(bool open) {
    if (open) _syncAnchor();
    setState(() => _open = open);
    if (open) {
      _portal.show();
    } else {
      _portal.hide();
    }
  }

  void _close() => _setOpen(false);

  @override
  void dispose() {
    _followedPosition?.removeListener(_onScroll);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final String label = turnUsageConsumedLabel(widget.usage);
    // 打开后才量锚点；量到变化就重建浮层（见 [_scheduleAnchorFollow]）。
    if (_open) {
      _attachScrollFollow();
      _scheduleAnchorFollow();
    }
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: (BuildContext overlayContext) {
        // 安全区只影响这一个浮层：Overlay 的坐标系从屏幕左上角开始（含状态栏），
        // 所以用「整屏 - 安全区」做落位视口，面板不会压到状态栏/导航栏。
        final MediaQueryData mq = MediaQuery.of(overlayContext);
        final EdgeInsets safe = mq.padding;
        final Size viewport = Size(
          mq.size.width - safe.horizontal,
          mq.size.height - safe.vertical,
        );
        final Offset viewportOrigin = safe.topLeft;
        // 宽度上限：手机 320（原手机端上限），平板（宽视口）440（原版
        // `stat-dialog.module.css:12` 的 `min(440px, 100vw - 24px)`），
        // 两者都会被「视口宽 - 24」再夹一次。
        final double cap = viewport.width >= kTurnUsageTabletBreakpoint
            ? kTurnUsagePanelWidthWide
            : kTurnUsagePanelWidth;
        final double maxWidth = min(cap, viewport.width - kTurnUsageViewportInset * 2);
        return _UsagePanelAnchor(
          anchor: _anchor,
          viewport: viewport,
          viewportOrigin: viewportOrigin,
          panelMaxWidth: maxWidth,
          onDismiss: _close,
          child: TurnUsageDialog(
            usage: widget.usage,
            onClose: _close,
            maxWidth: maxWidth,
          ),
        );
      },
      child: Semantics(
        button: true,
        label: label,
        hint: kTurnUsageTitle,
        // 原版按钮是 `aria-expanded` 的切换按钮：点一下开、再点一下关。
        expanded: _open,
        child: GestureDetector(
          onTap: () => _setOpen(!_open),
          behavior: HitTestBehavior.opaque,
          child: Container(
            // `.trigger`：date 图标 + 30px 行高、padding 6、radius-sm、label-tertiary。
            height: 30,
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: _open ? pal.interactiveHover : null,
              borderRadius: BorderRadius.circular(DshRadius.sm),
            ),
            child: DshUsageGlyph(color: pal.labelTertiary, size: 16),
          ),
        ),
      ),
    );
  }
}

/// 浮层面板在屏幕坐标系里的落位计算（纯函数，便于单测钉边界）。
///
/// 原版面板是 CSS anchored popover：默认贴着触发器上方（`anchor(top) + 8px`），
/// 并受视口约束。手机端照同一顺序做三步：
///   1. **竖直**：默认放在触发器上方的 `gap` 处；上方放不下就翻到下方；
///      上下都放不下时夹进视口（面板超高时由外面那层滚动兜住）；
///   2. **水平**：面板右缘对齐触发器右缘（原版 anchor 的默认对齐），
///      再被 `[inset, viewport.width - inset]` 夹紧 —— 这就是「靠左时自动
///      右移、靠右时自动左移」的夹紧；
///   3. 返回面板左上角（屏幕坐标，含视口原点偏移）。
///
/// 400 宽面板在 320 屏上：先按视口收窄到 `320 - 2×12 = 296`，再做上面三步，
/// 所以 `left` 恒 >= inset、`right` 恒 <= 视口宽 - inset。
Rect turnUsagePanelRect({
  required Rect anchor,
  required Size panelSize,
  required Size viewport,
  Offset viewportOrigin = Offset.zero,
  double gap = kTurnUsageAnchorGap,
  double inset = kTurnUsageViewportInset,
}) {
  final double safeWidth = viewport.width - inset * 2;
  double maxLeft = viewport.width - inset - panelSize.width;
  if (maxLeft < inset) maxLeft = inset;

  // 竖直：优先上方，放不下翻到下方，都不行就夹进视口。
  double top = anchor.top - gap - panelSize.height;
  if (top < inset) {
    final double below = anchor.bottom + gap;
    final double fitsBelow = viewport.height - inset - panelSize.height;
    top = fitsBelow >= below ? below : (below <= inset ? inset : fitsBelow);
  }
  final double maxTop = viewport.height - inset - panelSize.height;
  if (maxTop >= inset) {
    top = top.clamp(inset, maxTop);
  } else {
    top = inset;
  }

  // 水平：**左缘**对齐触发器左缘（原版 `left: max(12px, anchor(left))`，
  // stat-dialog.module.css:32），再被右缘夹紧；左侧放不下时退化为右缘对齐。
  final double left = min(anchor.left, maxLeft).clamp(inset, maxLeft);
  // safeWidth 只用来提醒：调用方负责把面板宽度收进 [safeWidth]。
  assert(panelSize.width <= safeWidth || viewport.width <= 0);
  return Rect.fromLTWH(
    viewportOrigin.dx + left,
    viewportOrigin.dy + top,
    panelSize.width,
    panelSize.height,
  );
}

/// 面板浮层的外壳：跟随触发器、量面板尺寸、按 [turnUsagePanelRect] 落位。
///
/// 为什么需要它：面板宽度是「内容自然宽被 320 夹住」的结果，锚点又不一定是
/// 触发器的左上角 —— 两者要一起才能算落在哪。尺寸在 `LayoutBuilder` 里拿到
/// 后只重算矩形（不重建子树），锚点变化同样只改位置。
///
/// 纵向超高（面板高于视口）时外面套一层可滚动区，保证**竖直方向也不出屏**。
class _UsagePanelAnchor extends StatefulWidget {
  const _UsagePanelAnchor({
    required this.anchor,
    required this.viewport,
    required this.onDismiss,
    required this.child,
    required this.viewportOrigin,
    required this.panelMaxWidth,
  });

  /// 安全区偏移（视口原点在屏幕坐标里的位置）。
  final Offset viewportOrigin;

  /// 面板宽度上限（手机 320 / 平板 440，均再被视口夹）。
  final double panelMaxWidth;

  /// 触发器的屏幕矩形（宿主每帧现量，见 `_syncAnchor`）。
  final Rect? anchor;
  final Size viewport;
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<_UsagePanelAnchor> createState() => _UsagePanelAnchorState();
}

class _UsagePanelAnchorState extends State<_UsagePanelAnchor> {
  /// 面板实测尺寸；null = 还没量到（浮层挂上的第一帧）。
  Size? _panelSize;

  @override
  Widget build(BuildContext context) {
    final Rect? anchor = widget.anchor;
    final Size? size = _panelSize;
    // 锚点或尺寸还没量到（浮层刚挂上的那一帧）：只量尺寸，**不显示**。
    //
    // 旧实现在这一帧把面板画在视口顶端（`top: 12`）并且用整行宽，用户会看到
    // 面板“先糊一块贴在顶上再跳到位”。这里用 `Offstage` 让子树照常布局
    // （量得到真实尺寸）但不绘制、不参与命中测试，所以没有任何可见的中间帧。
    if (anchor == null || size == null) {
      return Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: <Widget>[
          Positioned(
            left: widget.viewportOrigin.dx + kTurnUsageViewportInset,
            top: widget.viewportOrigin.dy + kTurnUsageViewportInset,
            width: widget.panelMaxWidth > 0
                ? widget.panelMaxWidth
                : widget.viewport.width,
            child: Offstage(
              child: _MeasureChild(
                onChange: (Size measured) {
                  if (measured == _panelSize) return;
                  setState(() => _panelSize = measured);
                },
                child: widget.child,
              ),
            ),
          ),
          // 遮罩先不挂：这一帧面板还不可见，点一下应当只是关闭。
        ],
      );
    }

    final Rect rect = turnUsagePanelRect(
      anchor: anchor,
      panelSize: size,
      viewport: widget.viewport,
      viewportOrigin: widget.viewportOrigin,
    );
    // 面板高于视口时，在「视口 - 2×12」的可滚动区里滚 —— 竖直方向同样不出屏。
    final bool overflows =
        size.height > widget.viewport.height - kTurnUsageViewportInset * 2;
    final Widget panel = overflows
        ? ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: widget.viewport.height - kTurnUsageViewportInset * 2,
            ),
            child: SingleChildScrollView(child: widget.child),
          )
        : widget.child;
    return Stack(
      // 位置用的是屏幕坐标，浮层必须钉在视口左上角（Stack 默认按子项尺寸收缩）。
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: <Widget>[
        Positioned(
          left: rect.left,
          top: rect.top,
          width: rect.width,
          child: panel,
        ),
        // 点外关闭：透明遮罩铺满视口，排在面板**之后**，所以命中测试里
        // 面板先赢（点面板不会关）。触发器在遮罩**之外**的主渲染树里，
        // 点触发器是关闭而不是先关再开 —— 「再点按钮关闭」仍然成立。
        Positioned.fill(
          child: _UsagePanelDismissBarrier(onDismiss: widget.onDismiss),
        ),
      ],
    );
  }

}

/// 读子树的**实际**渲染尺寸（不是约束）。
///
/// 为什么不用 `LayoutBuilder` 的 `constraints.biggest`：外层 `Positioned` 把
/// 可用宽给到整行（视口 - 24），面板就被量成 336/1000 这种“满屏宽”，落位跟着
/// 撑满。这里用 RenderObject 在布局完成后读 `child.size`，也就是 TurnUsageDialog
/// 自己夹过之后真正的宽高。
class _MeasureChild extends SingleChildRenderObjectWidget {
  const _MeasureChild({required this.onChange, required Widget super.child});

  final ValueChanged<Size> onChange;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMeasure(onChange: onChange);

  @override
  void updateRenderObject(BuildContext context, _RenderMeasure renderObject) {
    renderObject.onChange = onChange;
  }
}

class _RenderMeasure extends RenderProxyBox {
  _RenderMeasure({required this.onChange});

  ValueChanged<Size> onChange;
  Size? _last;

  @override
  void performLayout() {
    super.performLayout();
    final Size now = size;
    if (_last == now) return;
    _last = now;
    WidgetsBinding.instance.addPostFrameCallback((_) => onChange(now));
  }
}
/// 点外关闭的透明遮罩。
class _UsagePanelDismissBarrier extends StatelessWidget {
  const _UsagePanelDismissBarrier({required this.onDismiss});

  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onDismiss,
      child: const SizedBox.expand(),
    );
  }
}


/// 明细面板（原版 `TurnUsagePanel.tsx:60-105`）。
class TurnUsageDialog extends StatelessWidget {
  const TurnUsageDialog({
    super.key,
    required this.usage,
    this.onClose,
    this.maxWidth = kTurnUsagePanelWidth,
  });

  final TurnTokenUsage usage;
  final VoidCallback? onClose;

  /// 面板宽度的上限（默认原版 320）。
  ///
  /// 由宿主按视口给：`min(320, 视口宽 - 2×12)`。原版
  /// `stat-dialog.module.css:3-40` 的宽度本来就是 `min(440px, 100vw - 24px)`，
  /// 手机端只是把 440 换成 320 —— 这里补回「视口窄就收窄」的那一半，
  /// 免得 320 屏上即使夹紧也还有 320 > 可用宽的极端情形。
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Semantics(
      container: true,
      label: kTurnUsageTitle,
      child: Container(
        // `stat-dialog.module.css:3-40`：padding 16、radius-lg、specific-menu 底色、
        // 12/18 正文、label-secondary 字色；宽度 `min(440px, 100vw-24px)`。
        constraints: BoxConstraints(maxWidth: maxWidth),
        width: 320,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: pal.menuSurface,
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL1, width: 0.5),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            GestureDetector(
              onTap: onClose,
              behavior: HitTestBehavior.opaque,
              child: Row(
                children: <Widget>[
                  DshUsageGlyph(color: pal.labelPrimary, size: 14),
                  const SizedBox(width: 6),
                  Text(kTurnUsageTitle, style: TextStyle(color: pal.labelPrimary, fontSize: 12, fontWeight: FontWeight.w500)),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      turnUsageExactCount(usage.totalTokens),
                      textAlign: TextAlign.end,
                      style: TextStyle(color: pal.labelPrimary, fontSize: 12, fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]),
                    ),
                  ),
                ],
              ),
            ),
            // `.titleRule { margin-bottom: 10px; border-top: 0.5px solid border-l2 }`
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Divider(height: 0.5, thickness: 0.5, color: pal.borderL2, indent: 0, endIndent: 0),
            ),
            const SizedBox(height: 10),
            for (final TurnUsageDetail row in turnUsageDetails(usage))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 76),
                      child: Text(row.label, style: TextStyle(color: pal.labelTertiary, fontSize: 12, height: 18 / 12)),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Text(
                        row.value,
                        textAlign: TextAlign.end,
                        style: TextStyle(color: pal.labelSecondary, fontSize: 12, height: 18 / 12, fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]),
                      ),
                    ),
                  ],
                ),
              ),
            if (turnUsageReasoningNote(usage) != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Text(
                    turnUsageReasoningNote(usage)!,
                    style: TextStyle(color: pal.labelTertiary, fontSize: 12, height: 18 / 12),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 明细面板的宽度上限（原版 `stat-dialog.module.css:3-40`：`min(440px, 100vw-24px)`，
/// 手机端沿用 320 的绝对值；视口更窄时由 [kTurnUsageViewportInset] 再收窄）。
const double kTurnUsagePanelWidth = 320;

/// 宽视口（平板）时的宽度上限：原版 `max-width: min(440px, 100vw - 24px)`
/// （stat-dialog.module.css:12）。手机用 [kTurnUsagePanelWidth]，超宽屏用这个。
const double kTurnUsagePanelWidthWide = 440;

/// 视口宽超过它（逻辑像素）就按「平板」放开到 [kTurnUsagePanelWidthWide]。
/// 600 是 Material 的 tablet 断点。
const double kTurnUsageTabletBreakpoint = 600;

/// 面板与屏幕左右边缘之间至少留的安全边距（原版 `100vw - 24px` 里的那 12）。
const double kTurnUsageViewportInset = 12;

/// 触发器与面板之间的间隙（原版 `stat-dialog.module.css:31` 的 `anchor(top) + 8px`）。
const double kTurnUsageAnchorGap = 8;

/// 取某个渲染盒在屏幕坐标系里的矩形；拿不到（未挂载/未布局/坐标非有限）返回 null。
///
/// 为什么不用 `localToGlobal`：它要求目标坐标「在本渲染树内」，会断言失败；
/// 这里要的是**屏幕坐标**，所以逐层 `getTransformTo(null)` 乘到根，
/// 再夹掉非有限值（混合平台视图时可能返回 NaN/Infinity）。
Rect? _globalRectOf(RenderBox box) {
  final Matrix4 m = box.getTransformTo(null);
  final Offset tl = MatrixUtils.transformPoint(m, Offset.zero);
  final Offset br = MatrixUtils.transformPoint(m, Offset(box.size.width, box.size.height));
  if (!tl.isFinite || !br.isFinite) return null;
  return Rect.fromLTRB(
    tl.dx < br.dx ? tl.dx : br.dx,
    tl.dy < br.dy ? tl.dy : br.dy,
    tl.dx < br.dx ? br.dx : tl.dx,
    tl.dy < br.dy ? br.dy : tl.dy,
  );
}
/// 数据库图标（原版 `IconDatabaseOutlineRegular`）。
///
/// `DshIcons` 里没有 data 图标的数据库形状时用 `dataIcon`（同一 ui-primitives
/// 图标家族），几何差别只在细节笔画上，不影响识别。
class DshUsageGlyph extends StatelessWidget {
  const DshUsageGlyph({super.key, required this.color, this.size = 16});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => DatabaseGlyph(color: color, size: size);
}

/// 16×16 的数据库描边图标（`IconDatabaseOutlineRegular` 的几何）。
class DatabaseGlyph extends StatelessWidget {
  const DatabaseGlyph({super.key, required this.color, this.size = 16});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _DatabasePainter(color)),
    );
  }
}

class _DatabasePainter extends CustomPainter {
  const _DatabasePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    final Paint stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.25
      ..strokeCap = StrokeCap.round;
    // 圆柱：上椭圆 + 两侧竖线 + 底部椭圆弧（viewBox 16×16 的常规数据库图标几何）。
    final Rect top = Rect.fromLTWH(2, 2, w - 4, 3.2);
    canvas.drawOval(top, stroke);
    final Path sides = Path()
      ..moveTo(2, 3.6)
      ..lineTo(2, h - 3.6)
      ..moveTo(w - 2, 3.6)
      ..lineTo(w - 2, h - 3.6);
    canvas.drawPath(sides, stroke);
    final Path bottom = Path()
      ..moveTo(2, h - 3.6)
      ..arcTo(Rect.fromLTWH(2, h - 5.2, w - 4, 3.2), 3.141592653589793, 3.141592653589793, false)
      ..moveTo(2, h * 0.46)
      ..arcTo(Rect.fromLTWH(2, h * 0.46 - 1.6, w - 4, 3.2), 3.141592653589793, 3.141592653589793, false);
    canvas.drawPath(bottom, stroke);
  }

  @override
  bool shouldRepaint(covariant _DatabasePainter old) => old.color != color;
}