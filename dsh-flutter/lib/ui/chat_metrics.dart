import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// 字号轴：原版 body 上的三个字号变量（正文 / 代码 / 终端）。
///
/// 原版把「用户设置的字号」投影成 body 上的 CSS 变量（`theme-presenter.ts:77-79`
/// 把 `snapshot.fontSizes[role]` 写成 `--dsh-content-font-size` / `--dsh-code-font-size` /
/// `--dsh-terminal-font-size`），再由 `gradient-shadow-text.css:56-63` 派生差量：
///
/// ```
/// --dsh-content-font-delta: calc(var(--dsh-content-font-size, 14px) - 14px)   // L57
/// --dsh-content-font-size-secondary: min(size - 1px, max(13px, size - 2px))   // L58
/// --dsh-content-font-delta-secondary: calc(secondary - 13px)                  // L59
/// --dsh-code-font-delta: calc(var(--dsh-code-font-size, 11px) - 11px)        // L63
/// ```
///
/// 也就是说 **delta 不是用户值本身，而是「用户值减基准」**，基准分别是
/// 正文 14px、代码 11px（`theme-settings.ts:30/59` 的 default），终端 13px（:60）。
/// 原版所有 `calc(24px + var(--dsh-content-font-delta))` 类的写法都是
/// 「基准 + 差量」，所以这里必须先求出差量，再让各处按自己的基准做加法 ——
/// 直接拿用户值当偏移会把 24px 的行高算成 24+用户值（20 号字 → 44px 行高），
/// 与原版的等比语义完全不同。
@immutable
class FontScale {
  const FontScale({
    this.textSize = kTextBase,
    this.codeSize = kCodeBase,
    this.terminalSize = kTerminalBase,
  });

  /// 正文字号基准（原版 `--dsh-content-font-size` 的 fallback，gradient-shadow-text.css:57）。
  static const double kTextBase = 14;

  /// 代码字号基准（gradient-shadow-text.css:63 的 fallback 11px）。
  static const double kCodeBase = 11;

  /// 终端字号基准（theme-settings.ts:60 的 default 13）。
  static const double kTerminalBase = 13;

  /// 正文字号允许区间（原版 `FONT_SIZE_MIN` / `FONT_SIZE_MAX`，theme-settings.ts:24-27）。
  static const double kTextMin = 10;
  static const double kTextMax = 22;

  /// 代码字号区间（theme-settings.ts:59）。
  static const double kCodeMin = 10;
  static const double kCodeMax = 16;

  /// 终端字号区间（theme-settings.ts:60）。
  static const double kTerminalMin = 10;
  static const double kTerminalMax = 20;

  /// 出厂值（= 原版 DEFAULT_FONT_SIZES，theme-settings.ts:67-69）。
  static const FontScale defaults = FontScale();

  /// 用户设置的正文字号（px）。
  final double textSize;

  /// 用户设置的代码字号（px）。
  final double codeSize;

  /// 用户设置的终端字号（px）。
  final double terminalSize;

  /// 正文差量：`--dsh-content-font-delta`（gradient-shadow-text.css:57）。
  double get textDelta => textSize - kTextBase;

  /// 次级正文的字号：`min(size - 1, max(13, size - 2))`
  /// （gradient-shadow-text.css:58；10→9、14→13、15→13、22→20）。
  double get secondarySize =>
      math.min(textSize - 1, math.max(13, textSize - 2));

  /// 次级正文差量：`--dsh-content-font-delta-secondary`（gradient-shadow-text.css:59）。
  double get secondaryDelta => secondarySize - 13;

  /// 代码差量：`--dsh-code-font-delta`（gradient-shadow-text.css:63）。
  double get codeDelta => codeSize - kCodeBase;

  /// 终端差量（原版终端字号只直接作用于 xterm，没有派生变量，
  /// 见 `theme-presenter.ts` 里的 FONT_SIZE_VARIABLES；保留同样的差量口径）。
  double get terminalDelta => terminalSize - kTerminalBase;

  /// 从 `settings/describe` 的返回体里取 `ui-theme` 的值。
  ///
  /// 找不到该 namespace（旧内核）时返回 [defaults]，与设置页
  /// `general_section.dart:150` 的 `hasNs('ui-theme')` 判定同口径。
  factory FontScale.fromDescribe(Object? describe) {
    final map = describe is Map ? describe : const <String, dynamic>{};
    final namespaces = map['namespaces'];
    if (namespaces is! List) return defaults;
    for (final item in namespaces) {
      if (item is! Map) continue;
      if (item['ns'] != 'ui-theme') continue;
      final value = item['value'];
      return FontScale.fromSettingsValue(value is Map ? value : const {});
    }
    return defaults;
  }

  /// 从 `ui-theme` 的 value 对象解析三个字号。
  ///
  /// 字段名取自本内核的注册表（`src/settings/endpoints.cc:323-328` 的
  /// `text_size` / `code_size` / `terminal_size`；原版 schema 名是
  /// `fontSize` / `codeFontSize` / `terminalFontSize`，见 theme-settings.ts:139-147，
  /// 本内核没沿用，属内核侧已知差异）。
  factory FontScale.fromSettingsValue(Map<Object?, Object?> value) {
    double read(String key, double fallback) {
      final v = value[key];
      return v is num ? v.toDouble() : fallback;
    }

    return FontScale(
      textSize: read('text_size', kTextBase)
          .clamp(kTextMin, kTextMax)
          .toDouble(),
      codeSize: read('code_size', kCodeBase)
          .clamp(kCodeMin, kCodeMax)
          .toDouble(),
      terminalSize: read('terminal_size', kTerminalBase)
          .clamp(kTerminalMin, kTerminalMax)
          .toDouble(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is FontScale &&
      other.textSize == textSize &&
      other.codeSize == codeSize &&
      other.terminalSize == terminalSize;

  @override
  int get hashCode => Object.hash(textSize, codeSize, terminalSize);

  @override
  String toString() =>
      'FontScale(text: $textSize, code: $codeSize, terminal: $terminalSize)';
}

/// 聊天宽度轴与字号轴，对应原版的 CSS 变量组。
///
/// 原版 `ConversationRoot.module.css` 的 `.body` 发布了一组变量：
/// ```
/// --dsh-chat-content-width: var(--dsh-chat-user-width, clamp(680px, 列宽 * 0.64, 880px))
/// --dsh-composer-card-max-width: calc(--dsh-chat-content-width + 32px)
/// --dsh-composer-side-clearance: 16px
/// --dsh-composer-dock-inset: 8px
/// ```
/// 消息列、输入卡、dock 都读同一组值，所以它们的左右边界永远对齐。
/// 这里把同样的推导做成一个不可变数据类，避免各处各算一遍导致错位。
///
/// 字号轴同理由 body 发布（见 [FontScale]），随宽度轴一起下发：
/// 原版它们本来就写在同一个 body 作用域里，分开传会让「改字号」需要额外
/// 一条数据通路。
@immutable
class ChatMetrics {
  const ChatMetrics({
    required this.contentWidth,
    required this.cardMaxWidth,
    required this.sideClearance,
    required this.dockInset,
    required this.fonts,
    required this.embedded,
  });

  /// 消息列的最大宽度（原版 `--dsh-chat-content-width`）。
  final double contentWidth;

  /// 输入卡最大宽度（= contentWidth + 32）。
  final double cardMaxWidth;

  /// 输入卡两侧余量（16；嵌入态 8）。
  final double sideClearance;

  /// dock 内缩（8）。
  final double dockInset;

  /// 字号轴（原版 body 上的 `--dsh-content-font-size` 一组）。
  final FontScale fonts;

  /// 嵌入态：内容宽改为 `min(宽度 - 32, 880)`，余量 8。
  final bool embedded;

  /// 宽屏（平板）断点：**整屏逻辑宽** ≥ 它时侧栏常驻成一列。
  ///
  /// 为什么按整屏宽而不是内容列宽判：常驻侧栏会吃掉 280px，内容列只剩
  /// `整屏 - 280`。900 屏 → 620 的内容列（原版 clamp 后是 680，会略窄但可读）；
  /// 840 屏 → 560，低于原版 contentWidth 下限，读起来会挤。所以取 900。
  static const double kTabletBreakpoint = 900;

  /// 常驻侧栏宽（与抽屉模式的上限 280 一致）。
  static const double kPersistentSidebarWidth = 280;

  /// 字号偏移，对应 `--dsh-content-font-delta`。默认 0（14px 正文档）。
  ///
  /// 保留这个名字是因为它已在仓库里被引用过；语义就是 [FontScale.textDelta]。
  double get fontDelta => fonts.textDelta;

  /// 从可用宽度推导。
  ///
  /// 原版 clamp 的下界 680 在窄屏上会超过实际宽度，此时由容器裁剪，
  /// 效果等同铺满，所以这里取 `min(宽度, clamp(...))` 一步到位。
  ///
  /// [fonts] 缺省是出厂字号：原版 `DEFAULT_FONT_SIZES`（theme-settings.ts:67-69），
  /// 也就是 delta 0，等价于改造前硬编码 0 的行为，单独预览组件时不会跳字号。
  factory ChatMetrics.forWidth(
    double width, {
    double? userWidth,
    bool embedded = false,
    FontScale fonts = FontScale.defaults,
  }) {
    if (embedded) {
      final content = (width - 32).clamp(0.0, 880.0);
      return ChatMetrics(
        contentWidth: content,
        cardMaxWidth: (width - 16).clamp(0.0, 912.0),
        sideClearance: 8,
        dockInset: 8,
        fonts: fonts,
        embedded: true,
      );
    }
    final clamped = (width * 0.64).clamp(680.0, 880.0);
    final content = userWidth ?? (clamped < width ? clamped : width);
    return ChatMetrics(
      contentWidth: content,
      cardMaxWidth: content + 32,
      sideClearance: 16,
      dockInset: 8,
      fonts: fonts,
      embedded: false,
    );
  }

  /// 消息列的水平内边距：原版 `.scroll` 是 `16px calc(clearance + 16px)`。
  double get listHorizontalPadding => sideClearance + 16;

  /// 用户气泡最大宽度：`min(contentWidth * 0.702, 82%)`。
  double userBubbleMaxWidth(double available) {
    final a = contentWidth * 0.702;
    final b = available * 0.82;
    return a < b ? a : b;
  }

  /// 正文字号：`基准 + textDelta`。基准传 14 时即用户设置的正文字号；
  /// 传其它基准（如原版 `.running` 的 `--dsh-content-font-size - 2px`）时
  /// 同样按差量平移，对应原版 `calc(Xpx + var(--dsh-content-font-delta))`。
  double size(double base) => base + fonts.textDelta;

  /// 行高：原版 `calc(Xpx + var(--dsh-content-font-delta))`。
  double line(double base) => base + fonts.textDelta;

  /// 次级字号（原版 secondary 轴）：`基准 + secondaryDelta`，基准传 13。
  double secondarySize(double base) => base + fonts.secondaryDelta;

  /// 次级行高：对应 `calc(Xpx + var(--dsh-content-font-delta-secondary))`。
  double secondaryLine(double base) => base + fonts.secondaryDelta;

  /// 代码字号：`基准 + codeDelta`（原版 code 轴；行内代码是 code+1）。
  double codeSize(double base) => base + fonts.codeDelta;

  @override
  bool operator ==(Object other) =>
      other is ChatMetrics &&
      other.contentWidth == contentWidth &&
      other.cardMaxWidth == cardMaxWidth &&
      other.sideClearance == sideClearance &&
      other.dockInset == dockInset &&
      other.fonts == fonts &&
      other.embedded == embedded;

  @override
  int get hashCode => Object.hash(
        contentWidth,
        cardMaxWidth,
        sideClearance,
        dockInset,
        fonts,
        embedded,
      );
}

/// 下发 [ChatMetrics]。
///
/// 用 InheritedWidget 而不是全局单例：原版这组变量由 `.body`（一个 DOM 盒子）发布，
/// 作用域就是那棵子树；换成全局会让同一屏里的嵌入聊天与主聊天互相污染。
class ChatMetricsScope extends InheritedWidget {
  const ChatMetricsScope({
    super.key,
    required this.metrics,
    required super.child,
  });

  final ChatMetrics metrics;

  static ChatMetrics of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<ChatMetricsScope>();
    // 兜底：没有 scope 时按 320 宽 + 出厂字号推导，保证单独预览某个组件也不崩。
    return scope?.metrics ?? ChatMetrics.forWidth(320);
  }

  @override
  bool updateShouldNotify(ChatMetricsScope old) => old.metrics != metrics;
}
