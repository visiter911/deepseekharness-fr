/// 输入卡下方的上下文占用指示（对应桌面版 ContextMeter）。
///
/// 原版形态（逐条照抄，不自行增减）：
///   * 触发器是一枚 14px 环形（viewBox 14、半径 5.5、描边 2）+ 百分比文案，
///     字号走 secondary 轴（13px）、行高 20px + delta-secondary、
///     内边距 1px 8px、圆角 sm（ContextMeter.module.css:9-25；
///     环几何 ContextMeter.tsx:17-19）；
///   * 悬停 / 展开态换底色 interactive-bg-hover、字色 label-secondary
///     （ContextMeter.module.css:27-37）；
///   * 点击开一张悬浮面板：宽 min(264px, 100vw - 24px)、内边距 12、
///     圆角 lg（16）、底色 --dsw-specific-menu、elevation-prominent
///     （ContextMeter.module.css:52-85）；
///   * 面板头部 = 上下文已用 + 百分比 + ~已用 / 窗口，正文 12/20
///     （ContextMeter.tsx:134-145、ContextMeter.module.css:87-107）；
///   * 4px 高的分段条（gap 1、圆角 999、底色 interactive-bg-hover）
///     （ContextMeter.module.css:115-132）；
///   * 三行图例（系统提示词 / 工具定义 / 对话消息）带 8x8 色块
///     （ContextMeter.tsx:29-33、155-167、ContextMeter.module.css:134-176）；
///   * 拿不到投影就整块不渲染（ContextMeter.tsx:82 的 if (context === null) return null）。
///
/// 数据形状严格照 dsh-token-meter/src/projection.ts:32-50 的
/// ContextPressureProjection（pressureTokens / projectedTokens / contextWindow）
/// 与 :61-68 的 ContextBreakdownProjection（systemTokens / toolsTokens /
/// messageTokens）；百分比口径照 context-occupancy.ts:15-24。
///
/// 为什么本移植版当前大概率不渲染：内核还没有 contextPressure 投影帧，
/// 也丢掉了 usage（见 dsh-core-cpp/src/session/include/dsh/session/compaction.h:111-112
/// 「内核 loop 丢 usage（设计文档 K-10）」）。原版此时的行为就是不画 ——
/// 这里照原版，不画假环。接线需求写在交付报告里。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import '../dsh/token_format.dart';
import 'chat_metrics.dart';

// ---------------------------------------------------------------- 投影数据

/// 上下文压力投影值（原版 ContextPressureProjection，projection.ts:32-50）。
///
/// 三个字段不是同一次请求的原子观测：各自是「最后一次写入者胜出」的槽
/// （projection.ts:24-30）。所以这里也保持「键可缺」的三元组，不合成一个
/// 必填结构 —— 缺一个就当作「还不知道」，与 wire 的 .optional() 一致
/// （usage-projection.ts:67-75）。
@immutable
class ContextPressure {
  const ContextPressure({
    this.pressureTokens,
    this.projectedTokens,
    this.contextWindow,
  });

  /// 最近一次请求的提示侧 token 数 = inputTokens + cacheRead + cacheWrite
  /// （usage-projection.ts:77-79 的 pressureFrom）。没有 usage 时为 null。
  final int? pressureTokens;

  /// 下一次请求的提示侧估价 = pressureTokens + surface 自采样以来的净位移
  /// （usage-projection.ts:204-210 的 wire view）。没有 usage 时为 null。
  final int? projectedTokens;

  /// 最近一次记录的路由容量（request/context 的 contextWindow）。
  /// 适配器没有声明容量时为 null（projection.ts:48-49）。
  final int? contextWindow;

  /// 从 wire 值解析（原版投影的 wire 形状就是这三个可选整数字段）。
  ///
  /// 非整数 / 负数一律当缺失：原版 schema 只允许非负整数
  /// （usage-projection.ts:68-70 的 z.number().int().nonnegative()），
  /// 宿主给了别的形状说明它不是这份投影。
  factory ContextPressure.fromWire(Object? json) {
    if (json is! Map) return const ContextPressure();
    return ContextPressure(
      pressureTokens: _nonNegativeInt(json['pressureTokens']),
      projectedTokens: _nonNegativeInt(json['projectedTokens']),
      contextWindow: _positiveInt(json['contextWindow']),
    );
  }

  /// 按原版 wire view 的公式，从投影折叠态算出可下发的三元组。
  ///
  /// 逐字照 usage-projection.ts:203-210：
  ///   projectedTokens = max(0, pressureTokens + surfaceTokens - sampledSurfaceTokens)
  /// 只有当 pressureTokens 与 sampledSurfaceTokens 都在时才有 projectedTokens；
  /// contextWindow 存在才带上。给内核 / 接线方一个与原版同式的入口，
  /// 不另造一套推导。
  factory ContextPressure.fromPressureState({
    int? pressureTokens,
    int? contextWindow,
    int surfaceTokens = 0,
    int? sampledSurfaceTokens,
  }) {
    int? projected;
    if (pressureTokens != null && sampledSurfaceTokens != null) {
      projected = math.max(0, pressureTokens + surfaceTokens - sampledSurfaceTokens);
    }
    return ContextPressure(
      pressureTokens: pressureTokens,
      projectedTokens: projected,
      contextWindow: contextWindow,
    );
  }

  /// 是否有任何字段（全空等价于「投影还不存在」）。
  bool get hasAny =>
      pressureTokens != null || projectedTokens != null || contextWindow != null;

  static int? _nonNegativeInt(Object? value) {
    if (value is! num) return null;
    final int v = value.toInt();
    if (v < 0 || v != value) return null;
    return v;
  }

  static int? _positiveInt(Object? value) {
    if (value is! num) return null;
    final int v = value.toInt();
    if (v <= 0 || v != value) return null;
    return v;
  }

  @override
  String toString() =>
      'ContextPressure(pressure: ${pressureTokens ?? '-'}, '
      'projected: ${projectedTokens ?? '-'}, window: ${contextWindow ?? '-'})';
}

/// 上下文组成投影值（原版 ContextBreakdownProjection，projection.ts:61-68）。
///
/// 三个价都用计量器固定的密度估计，不会加起来等于 provider 锚定的
/// projectedTokens（projection.ts:52-59 明写），所以界面上只能当「组成近似」
/// 呈现，不能当总数 —— 原版就给每行前面加了 ~（ContextMeter.tsx:163）。
@immutable
class ContextBreakdown {
  const ContextBreakdown({
    this.systemTokens = 0,
    this.toolsTokens = 0,
    this.messageTokens = 0,
  });

  /// 表面顺序中最后一条非空、仍存活的系统提示词的启发式价；没有则为 0
  /// （projection.ts:62-63）。
  final int systemTokens;

  /// 最新一次请求信封里工具声明的价；还没发过请求时为 0（projection.ts:64-65）。
  final int toolsTokens;

  /// 其余所有可见表面节点（含被取代的系统提示词）的价（projection.ts:66-67）。
  final int messageTokens;

  /// 三项之和（原版 breakdownTotal，ContextMeter.tsx:93-95）。
  int get total => systemTokens + toolsTokens + messageTokens;

  /// 从 wire 值解析。
  ///
  /// 原版 schema 三个字段都是必填非负整数（breakdown-projection.ts:38-44
  /// 的 breakdownSchema），所以缺字段时这里按 0；但 [nullableFromWire] 会区分
  /// 「整份投影不存在」（返回 null）与「存在但为 0」。
  factory ContextBreakdown.fromWire(Object? json) {
    if (json is! Map) return const ContextBreakdown();
    int read(String key) {
      final Object? v = json[key];
      if (v is! num) return 0;
      final int i = v.toInt();
      return i < 0 ? 0 : i;
    }

    return ContextBreakdown(
      systemTokens: read('systemTokens'),
      toolsTokens: read('toolsTokens'),
      messageTokens: read('messageTokens'),
    );
  }

  /// 整份投影不存在时返回 null（原版 breakdown === undefined，
  /// ContextMeter.tsx:93、155 的两分支依据）。
  static ContextBreakdown? nullableFromWire(Object? json) =>
      json is Map ? ContextBreakdown.fromWire(json) : null;

  @override
  String toString() =>
      'ContextBreakdown(system: $systemTokens, tools: $toolsTokens, '
      'messages: $messageTokens)';
}

/// 界面要显示的有界占用值（原版 ContextOccupancy，context-occupancy.ts:4-8）。
@immutable
class ContextOccupancy {
  const ContextOccupancy({
    required this.percent,
    required this.usedTokens,
    required this.contextWindow,
  });

  /// 已钳到 0..100 的整数百分比（context-occupancy.ts:21 的
  /// Math.min(100, Math.round(used / window * 100))）。
  final int percent;

  /// 分子：优先 projectedTokens，退回 pressureTokens（:18）。
  final int usedTokens;

  /// 分母：路由容量（:19）。
  final int contextWindow;

  /// 从压力投影解出占用；分子或分母任一未知就返回 null。
  ///
  /// 逐字照 context-occupancy.ts:15-24：
  ///   usedTokens = pressure?.projectedTokens ?? pressure?.pressureTokens
  ///   if (usedTokens === undefined || pressure?.contextWindow === undefined) return null
  ///   percent = min(100, round(usedTokens / contextWindow * 100))
  ///
  /// 额外只拦一种原版 schema 不允许的输入：contextWindow <= 0
  /// （原版 z.number().int().positive()，usage-projection.ts:70）。
  /// 除以 0 会得到 Infinity / NaN，画出来的环没有意义；
  /// 当作「分母未知」不渲染，与拿不到投影同一条路。
  static ContextOccupancy? resolve(ContextPressure? pressure) {
    if (pressure == null) return null;
    final int? used = pressure.projectedTokens ?? pressure.pressureTokens;
    final int? window = pressure.contextWindow;
    if (used == null || window == null || window <= 0) return null;
    final int percent = math.min(100, (used / window * 100).round());
    return ContextOccupancy(
      percent: percent,
      usedTokens: used,
      contextWindow: window,
    );
  }

  @override
  String toString() => 'ContextOccupancy($percent%, $usedTokens/$contextWindow)';
}

// ---------------------------------------------------------------- 文案

/// 上下文环用到的文案（原版 dsh-client-ui-conversation/src/client/locales.ts
/// 的 context.*，中文见 :70-74，英文见 :469-473）。
///
/// 原版把「读数是独立语气、词序由各语言自己决定」这件事交给一个占位符：
/// context.aria 里放一个 U+0000 标记，组件按它切成前后两段，
/// 分别摆在小字与大数字两侧（ContextMeter.tsx:26、85-87）。
/// 这里保持同样的切分语义，只是把不可见标记写成可读的 {percent} ——
/// 切分点相同，空段同样不占空隙（ContextMeter.module.css:109-113 的 .headline:empty）。
@immutable
class ContextMeterTexts {
  const ContextMeterTexts({
    required this.aria,
    required this.used,
    required this.system,
    required this.tools,
    required this.messages,
  });

  /// context.aria：'上下文已用 {percent}'。切分点就是 {percent}。
  final String aria;

  /// context.used：面板的无障碍名（原版 role=dialog 的 aria-label）。
  final String used;

  /// context.system：系统提示词。
  final String system;

  /// context.tools：工具定义。
  final String tools;

  /// context.messages：对话消息。
  final String messages;

  /// 中文文案（逐字照 locales.ts:70-74 与 zh.ts:42-43）。
  static const ContextMeterTexts zh = ContextMeterTexts(
    aria: '上下文已用 {percent}',
    used: '上下文已用',
    system: '系统提示词',
    tools: '工具定义',
    messages: '对话消息',
  );

  /// 英文文案（逐字照 locales.ts:469-473，en.ts:44 的数字模板）。
  static const ContextMeterTexts en = ContextMeterTexts(
    aria: '{percent} of context used',
    used: 'of context used',
    system: 'System prompt',
    tools: 'Tool definitions',
    messages: 'Messages',
  );

  /// 把 {percent} 换成读数（= 原版 t('context.aria', {percent: reading})）。
  String ariaFor(String reading) => aria.replaceFirst('{percent}', reading);

  /// 按占位符把 context.aria 切成（前段, 后段），各自 trim。
  ///
  /// 对应 ContextMeter.tsx:85-87 的
  /// t('context.aria', {percent: READING_SLOT}).split(READING_SLOT).map(part => part.trim())。
  (String, String) headlineFor(String reading) {
    final int at = aria.indexOf('{percent}');
    if (at < 0) return (aria.trim(), '');
    const String slot = '{percent}';
    return (
      aria.substring(0, at).trim(),
      aria.substring(at + slot.length).trim(),
    );
  }
}

// ---------------------------------------------------------------- 数字格式

/// 紧凑 token 数：517 / 12.2K / 517K / 1.2M。
///
/// 口径就是原版 ContextMeter.tsx:41-48 的 formatTokens —— 与
/// dsh-client-ui-chat/src/client/chat/token-format.ts:9-15 是同一份实现。
/// 仓里已有一份逐行照抄的移植（dsh/token_format.dart 的 formatTokens），
/// 这里直接复用，不再抄第二份数字规则（两份迟早会漂）。
/// 面板上每处读数前面都带 ~，因为 usedTokens 优先取 projectedTokens，
/// 它是「provider 采样 + surface 位移的启发式重定价」（ContextMeter.tsx:140-143）。
String formatContextTokens(int value) => formatTokens(value);

// ---------------------------------------------------------------- 色板

/// 组成条的三档色（原版 --dsw-alias-chart-*，亮 / 暗同值）：
///   * system   <- --dsw-static-neutral-bluish-400 = rgb(173,178,184)
///     （design-platform.css:224，暗色同 :376），= [DshColors.nb400]
///   * tools    <- --dsw-static-violet-400 = rgb(167,139,250)（:225 / :377）
///   * messages <- --dsw-static-blue-450 = rgb(77,147,248)（:223 / :375）
/// 后两个 DshPalette 里没有对应语义名，按 CSS 的十六进制写常量（brief 第 4 条）。
class ContextMeterColors {
  const ContextMeterColors._();

  static const Color system = DshColors.nb400;
  static const Color tools = Color(0xFFA78BFA);
  static const Color messages = Color(0xFF4D93F8);
}

/// 面板的柔光投影（原版 --dsw-elevation-prominent =
/// 0 0 0 0.5px stroke, 0 3px 8px 0 rgba(0,0,0,.04), 0 0 20px 0 rgba(0,0,0,.05)，
/// gradient-shadow-text.css:36-37）。面板把 --dsw-elevation-stroke-color
/// 重绑成 --dsw-alias-border-l1（ContextMeter.module.css:62），
/// 描边那一层用 spreadRadius: 0.5 单画，颜色取调色板的 borderL1。
const List<BoxShadow> _kPanelShadow = <BoxShadow>[
  BoxShadow(color: Color(0x0A000000), blurRadius: 8, offset: Offset(0, 3)),
  BoxShadow(color: Color(0x0D000000), blurRadius: 20),
];

// ---------------------------------------------------------------- 组件

/// 输入卡下方的上下文环 + 点击展开的面板。
///
/// 拿不到完整的压力 / 容量就整块不渲染（原版 ContextMeter.tsx:82 的
/// `if (context === null) return null`），不是画一个 0% 的假环。
class ContextMeter extends StatefulWidget {
  const ContextMeter({
    super.key,
    this.pressure,
    this.breakdown,
    this.texts = ContextMeterTexts.zh,
    this.overlayTopInset = 12,
  });

  /// contextPressure 投影；null = 宿主还没有这份投影。
  final ContextPressure? pressure;

  /// contextBreakdown 投影；null = 宿主还没有这份投影（面板不画三条图例）。
  /// 注意：组成条本身照原版退回「单段 = 总百分比」（ContextMeter.tsx:96-98），
  /// 而图例行整块不画（:155 的 `breakdown !== undefined &&`）。
  final ContextBreakdown? breakdown;

  /// 文案席位（原版由外层 InputBar 把小字典作为 prop 传下来，
  /// ContextMeter.tsx:50-54）。
  final ContextMeterTexts texts;

  /// 原版 --dsh-frame-overlay-top 的 fallback 12px
  /// （ContextMeter.module.css:69、75）。
  final double overlayTopInset;

  /// 环 viewBox 边长（ContextMeter.tsx:112 的 viewBox="0 0 14 14"）。
  static const double ringSize = 14;

  /// 环半径（ContextMeter.tsx:18 的 RADIUS = 5.5）。
  static const double ringRadius = 5.5;

  /// 环描边（ContextMeter.module.css:42、48 的 stroke-width: 2）。
  static const double ringStroke = 2;

  /// 触发器 key（测试与接线用；原版是一颗普通 button）。
  static const Key triggerKey = Key('context-meter-trigger');

  /// 面板 key。
  static const Key panelKey = Key('context-meter-panel');

  @override
  State<ContextMeter> createState() => _ContextMeterState();
}

class _ContextMeterState extends State<ContextMeter> {
  final OverlayPortalController _overlay = OverlayPortalController();
  final GlobalKey _triggerKey = GlobalKey();
  bool _open = false;
  bool _hover = false;

  /// 当前是否应该开着面板（= 原版 open 状态 且 投影仍可用）。
  bool get _wantsOpen =>
      _open && ContextOccupancy.resolve(widget.pressure) != null;

  void _close() {
    if (!_open) return;
    // 注意：OverlayPortalController.show/hide 内部有
    // SchedulerPhase != persistentCallbacks 断言，不能在 build 期调用，
    // 所以这里只改状态，实际的 show/hide 统一在 [_syncOverlay] 里对齐 ——
    // 与 React「渲染是状态的函数」同构：原版面板就是由 open 且 available
    // 这一条表达式决定挂不挂的（ContextMeter.tsx:66-67、126）。
    setState(() => _open = false);
  }

  void _toggle() {
    setState(() {
      if (_open) {
        _open = false;
      } else if (ContextOccupancy.resolve(widget.pressure) != null) {
        _open = true;
      }
    });
  }

  /// 把 OverlayPortal 的显示状态对齐到 [_wantsOpen]。
  ///
  /// 原版没有这一层：它用 createPortal 直接把面板挂到 body。Flutter 的
  /// OverlayPortal 需要一个显式 controller，这里按同一语义（渲染结果决定显隐）
  /// 做同步；只在帧后回调里动 controller，避开 build 期的断言。
  void _syncOverlay() {
    if (!mounted) return;
    if (_overlay.isShowing == _wantsOpen) return;
    if (_wantsOpen) {
      _overlay.show();
    } else {
      _overlay.hide();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ContextOccupancy? occupancy = ContextOccupancy.resolve(widget.pressure);
    // 原版：`if (context === null) return null`（ContextMeter.tsx:82）。
    if (occupancy == null) return const SizedBox.shrink();

    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final DshPalette pal = DshPalette.of(context);
    final String reading = '${occupancy.percent}%';
    final String aria = widget.texts.ariaFor(reading);
    // `.trigger { font-size: var(--dsh-content-font-size-secondary, 13px);
    //   line-height: calc(20px + var(--dsh-content-font-delta-secondary, 0px)) }`
    // （ContextMeter.module.css:20-22）。
    final double fontSize = metrics.secondarySize(13);
    final double lineHeight = metrics.secondaryLine(20);

    final Widget trigger = Container(
      key: ContextMeter.triggerKey,
      // `.trigger { padding: 1px 8px; border-radius: var(--dsw-radius-sm) }`
      // （ContextMeter.module.css:14-16）。
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        // [aria-expanded='true'] 与 :hover 的底色（ContextMeter.module.css:27-37）。
        color: (_open || _hover) ? pal.interactiveHover : Colors.transparent,
        borderRadius: BorderRadius.circular(DshRadius.sm),
      ),
      child: Row(
        // `.trigger { display: inline-flex; align-items: center; gap: 6px }`
        // （ContextMeter.module.css:10-12）。
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          CustomPaint(
            size: const Size(ContextMeter.ringSize, ContextMeter.ringSize),
            painter: _ContextRingPainter(
              percent: occupancy.percent,
              // `.track { stroke: var(--dsw-alias-border-l3) }`
              // `.fill  { stroke: var(--dsw-alias-label-tertiary); stroke-linecap: round }`
              // （ContextMeter.module.css:39-50）。
              track: pal.borderL3,
              fill: pal.labelTertiary,
            ),
          ),
          const SizedBox(width: 6),
          // 原版 `.reading` 与统计条 `.label` 同一条截断规则（min-width:0 +
          // ellipsis）；这里让文字可收缩并在**末尾**只出一个省略号（与
          // stats_pills.dart 的 _PillBody 同一修法，避免窄屏被整行裁掉）。
          Flexible(
            child: Text(
            reading,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: fontSize,
              height: lineHeight / fontSize,
              // 展开 / 悬停时换成 label-secondary（ContextMeter.module.css:29、35）。
              color: (_open || _hover) ? pal.labelSecondary : pal.labelTertiary,
              // `font-variant-numeric: tabular-nums`（:21）。
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
            ),
          ),
        ],
      ),
    );

    // 原版 `<Tooltip label={t('context.aria', {percent: reading})} side="top"
    // delayMs={200} disabled={open} portal>`（ContextMeter.tsx:103）。
    // Flutter 的 Tooltip 在触屏上就是「长按出提示」：同一枚 label、同一方位、
    // 同一 200ms 延迟；展开时按原版一样不挂提示。
    final Widget labeled = _open
        ? trigger
        : Tooltip(
            message: aria,
            preferBelow: false,
            waitDuration: const Duration(milliseconds: 200),
            child: trigger,
          );

    // OverlayPortal 的显隐必须与「渲染结果」同源：这里把 controller 对齐到
    // [_wantsOpen]（放在帧后，避开 build 期的断言）。原版没有这层，
    // 因为它按 open && available 直接条件挂载面板。
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncOverlay());

    return OverlayPortal(
      controller: _overlay,
      overlayChildBuilder: _buildPanel,
      child: Semantics(
        button: true,
        label: aria,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            // 原版是 button onClick，键盘不可达性与鼠标一致：点一次开、再点一次关
            // （ContextMeter.tsx:110）。
            onTap: _toggle,
            behavior: HitTestBehavior.opaque,
            child: KeyedSubtree(key: _triggerKey, child: labeled),
          ),
        ),
      ),
    );
  }

  /// 面板（原版 createPortal(...) 到 body，ContextMeter.tsx:126-170）。
  Widget _buildPanel(BuildContext overlayContext) {
    final ContextOccupancy? occupancy = ContextOccupancy.resolve(widget.pressure);
    if (occupancy == null) return const SizedBox.shrink();
    final DshPalette pal = DshPalette.of(overlayContext);
    final ContextMeterTexts texts = widget.texts;
    final String reading = '${occupancy.percent}%';

    final MediaQueryData media = MediaQuery.maybeOf(overlayContext) ??
        const MediaQueryData(size: Size(360, 640));
    final Size viewport = media.size;
    final Rect anchor = _triggerRect();
    final double overlayTop = math.max(12, widget.overlayTopInset);

    // `.panel { width: min(264px, calc(100vw - 24px)); left: max(12px, anchor(left)); }`
    // （ContextMeter.module.css:56、77）。CSS 同时给 left 与 right，定格宽度时
    // right 被忽略（超约束规则），所以实际左边 = max(12, 触发器左沿)，
    // 再夹住保证右边至少留 12。
    final double width = math.min(264, math.max(0, viewport.width - 24));
    final double left = math.min(
      math.max(12, anchor.left),
      math.max(12, viewport.width - 12 - width),
    );

    // `.panel { bottom: max(12px, calc(anchor(top) + 8px)) }`（:76）：
    // 面板底边贴触发器顶边上方 8px。
    final double bottomGap = math.max(12, anchor.top + 8);
    final double spaceAbove = anchor.top - 8 - overlayTop;

    // `@position-try --dsh-context-opposite { top: max(12px, anchor(bottom)+8px);
    //   bottom: 12px; align-self: start }`（:189-193）：首选位放不下时翻到
    // 触发器下方反向展开。原版由浏览器按面板实际高度自动挑；Flutter 侧没有
    // 这层布局引擎，这里退化成「上方连一行 header 加内边距都放不下就反向」。
    final bool flipBelow = spaceAbove < 44;

    final Widget panel = _panelBody(
      overlayContext,
      pal: pal,
      texts: texts,
      occupancy: occupancy,
      reading: reading,
    );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double vh = constraints.maxHeight.isFinite
            ? constraints.maxHeight
            : viewport.height;
        return Stack(
          children: <Widget>[
            // useDismissOnOutsidePointer（ContextMeter.tsx:65）：点面板外关闭。
            //
            // 原版把 rootRef（触发器所在的那颗 span）也算在「里面」：点触发器
            // 不走外部关闭，而是由按钮自己的 onClick 收起（ContextMeter.tsx:65、110）。
            // Flutter 这边遮罩盖在整屏上、连触发器一起盖住，所以在遮罩上按同一
            // 判据分流：落在触发器矩形内 -> 走 toggle；否则 -> 关闭。
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (TapDownDetails details) {
                  final Rect rect = _triggerRect();
                  if (rect.width > 0 && rect.contains(details.globalPosition)) {
                    _toggle();
                  } else {
                    _close();
                  }
                },
                child: const SizedBox.expand(),
              ),
            ),
            if (flipBelow)
              Positioned(
                left: left,
                width: width,
                top: anchor.bottom + 8,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: math.max(0, vh - 12 - (anchor.bottom + 8)),
                  ),
                  child: SingleChildScrollView(child: panel),
                ),
              )
            else
              Positioned(
                left: left,
                width: width,
                bottom: math.max(0, vh - bottomGap),
                child: ConstrainedBox(
                  // `max-height: calc(100dvh - 12px - max(12px, overlay-top))`
                  // 与 top 一起把面板夹在触发器上方（:68-76）。
                  constraints: BoxConstraints(maxHeight: math.max(0, spaceAbove)),
                  child: SingleChildScrollView(child: panel),
                ),
              ),
          ],
        );
      },
    );
  }

  Rect _triggerRect() {
    final BuildContext? anchorContext = _triggerKey.currentContext;
    if (anchorContext == null) return Rect.zero;
    final RenderObject? object = anchorContext.findRenderObject();
    if (object is RenderBox && object.hasSize) {
      final Offset origin = object.localToGlobal(Offset.zero);
      return origin & object.size;
    }
    return Rect.zero;
  }

  Widget _panelBody(
    BuildContext context, {
    required DshPalette pal,
    required ContextMeterTexts texts,
    required ContextOccupancy occupancy,
    required String reading,
  }) {
    final ContextBreakdown? breakdown = widget.breakdown;
    final (String before, String after) = texts.headlineFor(reading);

    // 组成分段的口径在 contextSegments 里（原版 ContextMeter.tsx:93-99 的两段
    // 逻辑：缺班底时退成单段，否则按三项比例切分，并丢掉零宽段）。
    final List<(String, Color, double)> segments = contextSegments(
      percent: occupancy.percent,
      breakdown: breakdown,
      fallbackColor: pal.labelTertiary,
    );

    // `.header { display: flex; align-items: center; gap: 6px }`（ContextMeter.module.css:87-91）。
    final List<Widget> header = <Widget>[
      // `.headline:empty { display: none }`（:109-113）：语言不需要前 / 后置词时
      // 该段整个不参与 flex，不占 gap。
      if (before.isNotEmpty) _headline(before, pal),
      if (before.isNotEmpty) const SizedBox(width: 6),
      Text(
        reading,
        // `.percent { font-weight: 500; color: label-primary }`（:100-103）。
        style: TextStyle(
          fontSize: 12,
          height: 20 / 12,
          fontWeight: FontWeight.w500,
          color: pal.labelPrimary,
        ),
      ),
      if (after.isNotEmpty) const SizedBox(width: 6),
      if (after.isNotEmpty) _headline(after, pal),
      const SizedBox(width: 6),
      // `.figures { margin-left: auto; font-weight: 500; tabular-nums;
      //   color: label-primary }`（:93-98）。
      Expanded(
        child: Text(
          // 原版是模板串 `~${formatTokens(used)} / ${formatTokens(window)}`
          // （ContextMeter.tsx:143）；波浪号表示 usedTokens 优先取 projectedTokens
          // 那份「启发式重估价」。
          '~${formatContextTokens(occupancy.usedTokens)}'
          ' / ${formatContextTokens(occupancy.contextWindow)}',
          textAlign: TextAlign.right,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            height: 20 / 12,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      ),
    ];

    final List<Widget> rows = <Widget>[];
    if (breakdown != null) {
      // ROWS 的顺序就是分段顺序（ContextMeter.tsx:29-33）。
      final List<(String, String, Color, int)> items =
          <(String, String, Color, int)>[
        ('systemTokens', texts.system, ContextMeterColors.system,
            breakdown.systemTokens),
        ('toolsTokens', texts.tools, ContextMeterColors.tools,
            breakdown.toolsTokens),
        ('messageTokens', texts.messages, ContextMeterColors.messages,
            breakdown.messageTokens),
      ];
      for (final (String key, String label, Color color, int tokens)
          in items) {
        rows.add(
          Padding(
            key: ValueKey<String>('context-meter-row-$key'),
            // `.row { padding: 2px 0 }`（ContextMeter.module.css:165）。
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Row(
                    children: <Widget>[
                      // `.swatch { margin-right: 6px; width/height 8;
                      //   border-radius: 2 }`（:134-142）。
                      Container(
                        width: 8,
                        height: 8,
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                          color: color,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          // `.row dt { color: label-secondary }`（:168-170）。
                          style: TextStyle(
                            fontSize: 12,
                            height: 20 / 12,
                            color: pal.labelSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // `.row { gap: 12px; justify-content: space-between }`（:160-166）。
                const SizedBox(width: 12),
                Text(
                  '~${formatContextTokens(tokens)}',
                  // `.row dd { font-variant-numeric: tabular-nums;
                  //   color: label-primary }`（:172-176）。
                  style: TextStyle(
                    fontSize: 12,
                    height: 20 / 12,
                    color: pal.labelPrimary,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        );
      }
    }

    return PopScope(
      // 原版 Esc 关闭（ContextMeter.tsx:73-80）；触屏上是返回键。
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop) _close();
      },
      child: Semantics(
        // 原版 role="dialog" aria-label={t('context.used')}（ContextMeter.tsx:131-132）。
        container: true,
        scopesRoute: true,
        explicitChildNodes: true,
        namesRoute: true,
        label: texts.used,
        child: Container(
          key: ContextMeter.panelKey,
          // `.panel { padding: 12px; border: 0; border-radius: var(--dsw-radius-lg);
          //   background: var(--dsw-specific-menu); box-shadow: elevation-prominent;
          //   font-size: 12px; line-height: 20px; color: label-secondary }`
          // （ContextMeter.module.css:52-67）。
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: pal.menuSurface,
            borderRadius: BorderRadius.circular(DshRadius.lg),
            // 描边层 = 0 0 0 0.5px var(--dsw-elevation-stroke-color)，
            // 面板把它重绑成 --dsw-alias-border-l1（:62）。
            boxShadow: <BoxShadow>[
              BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
              ..._kPanelShadow,
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(children: header),
              Padding(
                // `.bar { margin: 10px 0 12px }`（:118）。
                padding: const EdgeInsets.only(top: 10, bottom: 12),
                child: _bar(pal, segments),
              ),
              // `.rows { margin: 6px 0 0 }`（:157），且只有 breakdown 存在时才画
              // （ContextMeter.tsx:155 的 `breakdown !== undefined &&`）。
              if (breakdown != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: rows,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// `.headline { color: var(--dsw-alias-label-tertiary) }`（ContextMeter.module.css:105-107）。
  Widget _headline(String text, DshPalette pal) => Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 12,
          height: 20 / 12,
          color: pal.labelTertiary,
        ),
      );

  /// 4px 分段条（ContextMeter.module.css:115-132）。
  Widget _bar(DshPalette pal, List<(String, Color, double)> segments) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double barWidth = constraints.maxWidth;
        return ClipRRect(
          // `height: 4px; border-radius: 999px; corner-shape: round`（:119-121）。
          borderRadius: BorderRadius.circular(DshRadius.pill),
          child: Container(
            height: 4,
            // `background: var(--dsw-alias-interactive-bg-hover)`（:122）。
            color: pal.interactiveHover,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (int i = 0; i < segments.length; i++) ...<Widget>[
                  // `.bar { gap: 1px }`（:117）。
                  if (i > 0) const SizedBox(width: 1),
                  Container(
                    key: ValueKey<String>(
                        'context-meter-segment-${segments[i].$1}'),
                    // `width: X%`；`.segment { min-width: 2px }`（:126-131）。
                    width: math.max(2, barWidth * segments[i].$3 / 100),
                    height: 4,
                    decoration: BoxDecoration(
                      color: segments[i].$2,
                      // `border-radius: 1px`（:130）。
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 计算组成分段（原版 ContextMeter.tsx:93-99 的 parts / segments 两段逻辑）。
///
/// 单独抽成纯函数是为了能被单测直接钉住：分段数与每段颜色都是「原版会不会
/// 画出一条填满的空条」的关键判据（ContextMeter.tsx:89-99 的注释）。
///   * breakdown 缺失或总价为 0 -> 单段「total」，颜色退回 label-tertiary；
///   * 否则按 system / tools / messages 三项的比例切分；
///   * 宽度 <= 0 的段丢弃（否则 0% 会被 .segment 的 min-width 画成实心）。
List<(String, Color, double)> contextSegments({
  required int percent,
  required ContextBreakdown? breakdown,
  required Color fallbackColor,
}) {
  final int breakdownTotal = breakdown?.total ?? 0;
  final List<(String, Color, double)> parts;
  if (breakdown == null || breakdownTotal == 0) {
    parts = <(String, Color, double)>[
      ('total', fallbackColor, percent.toDouble()),
    ];
  } else {
    parts = <(String, Color, double)>[
      ('systemTokens', ContextMeterColors.system,
          percent * breakdown.systemTokens / breakdownTotal),
      ('toolsTokens', ContextMeterColors.tools,
          percent * breakdown.toolsTokens / breakdownTotal),
      ('messageTokens', ContextMeterColors.messages,
          percent * breakdown.messageTokens / breakdownTotal),
    ];
  }
  return parts.where(((String, Color, double) p) => p.$3 > 0).toList();
}


/// 环形进度（原版 SVG 是 viewBox="0 0 14 14"、宽高 14 的两条 circle，
/// ContextMeter.tsx:112-121）。
///
/// 原版的弧是 `strokeDasharray = [C * percent/100, C]` 加 `rotate(-90 7 7)`：
/// 一圈里只画「已用」那一段，其余是空档，圆头端点。Flutter 的等价画法就是
/// 从 12 点方向起画一段 2*pi*percent/100 的弧。
class _ContextRingPainter extends CustomPainter {
  const _ContextRingPainter({
    required this.percent,
    required this.track,
    required this.fill,
  });

  final int percent;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = Offset(size.width / 2, size.height / 2);
    final Paint trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = ContextMeter.ringStroke
      ..color = track;
    canvas.drawCircle(center, ContextMeter.ringRadius, trackPaint);

    if (percent <= 0) return;
    final Paint fillPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = ContextMeter.ringStroke
      ..strokeCap = StrokeCap.round
      ..color = fill;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: ContextMeter.ringRadius),
      -math.pi / 2,
      2 * math.pi * (percent / 100),
      false,
      fillPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ContextRingPainter old) =>
      old.percent != percent || old.track != track || old.fill != fill;
}
