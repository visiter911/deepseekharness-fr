/// 输入卡 dock 的性能与用量统计条 —— 逐行移植原版
/// ui-chat/src/client/chat/StatsPills.tsx（348 行）。
///
/// 形态（用户截图里的那条）：
///   「476 轮 9489 步 · 157 tok/s」「|」「4285M tok · 缓存命中 99%」
///
/// 每个 pill 在原版里是一个独立的 dock 注册项（conversation.composer.dock，
/// 见 ui-chat/src/client/apply.ts:343-350 的 activity(0) / usage(1)），
/// slot 声明是 {kind:'list', scope:'session'}（ui-conversation/src/client/apply.ts:477），
/// 所以插件可以按 id 单独替换/追加一颗；这里用两个独立 widget 保持同样的粒度。
///
/// 三处**必须照抄**的判定（不是风格偏好，是原版明写的 return null）：
///  1. compact 档只留一个读数：ActivityPill 只留速度
///     （ui-chat/src/client/chat/StatsPills.tsx:256）、UsagePill 只留缓存命中
///     （同文件 :306-308）；该读数为空时**整颗 pill 不画**。
///  2. steps === 0 时 ActivityPill 不画（同文件 :257）——空会话不该出现「0 轮 0 步」。
///  3. 有弹窗行的 pill 才做成按钮（同文件 :263-292）；没有任何计时数据时降级成不可点的静态
///     读数（同文件 :262 的 PlainPill），点了也不该弹一个空面板。
///
/// 文案逐字取自原版中文词典 ui-chat/src/client/locale.ts（zh 块，文件内行号）：
///   :80  number.groupSeparator ','      :81  duration.compactSeconds '{seconds}秒'
///   :82  duration.compactMinutes '{minutes}分{seconds}秒'
///   :84  stats.counts '{turns} 轮 {steps} 步'
///   :85  stats.cacheHit '缓存命中 {percent}%'
///   :86  stats.dialog.title '会话统计'     :87 stats.dialog.usageTitle 'Token 用量'
///   :88  stats.dialog.llmTime '模型用时'   :89 stats.dialog.toolTime '工具调用用时'
///   :90  stats.dialog.ttft '首 token 平均（TTFT）'
///   :91  stats.dialog.speed '输出速度（TPS）'
///   :192 message.tokensPerSecond '{tps} tok/s'   :196 message.turnUsage.cacheHit '缓存命中'
///   :197 message.turnUsage.input '未缓存输入'    :198 message.turnUsage.cacheRead '缓存读取'
///   :199 message.turnUsage.cacheWrite '缓存写入' :200 message.turnUsage.output '输出'
///   :202 message.turnUsage.count '{count} tok'
/// 千分位/紧凑数单位取自 dsh-client-locale/src/locales/zh.ts:42-43
/// （number.thousand '{value}K'、number.million '{value}M'），实现已在
/// lib/dsh/token_format.dart。
library;

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart' show PointerEnterEvent, PointerExitEvent;
import 'package:flutter/services.dart'
    show HardwareKeyboard, KeyDownEvent, KeyEvent, LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../dsh/session_stats.dart';
import '../dsh/theme.dart';
import '../dsh/token_format.dart';
import 'chat_metrics.dart';

// ============================ 原版文案常量 ============================
//
// 全部逐字照 ui-chat/src/client/locale.ts（行号见文件头）。做成常量而不是内联，是为了
// 「文案来自词典」这件事可被 grep 校验（原版的 t('stats.counts') 也是键，不是字面量）。

/// stats.counts（ui-chat/src/client/locale.ts:84）。
const String kTplStatsCounts = '{turns} 轮 {steps} 步';

/// stats.cacheHit（ui-chat/src/client/locale.ts:85）。
const String kTplStatsCacheHit = '缓存命中 {percent}%';

/// stats.dialog.title（ui-chat/src/client/locale.ts:86）。
const String kTplDialogTitle = '会话统计';

/// stats.dialog.usageTitle（ui-chat/src/client/locale.ts:87）。
const String kTplDialogUsageTitle = 'Token 用量';

/// stats.dialog.llmTime（ui-chat/src/client/locale.ts:88）。
const String kTplDialogLlmTime = '模型用时';

/// stats.dialog.toolTime（ui-chat/src/client/locale.ts:89）。
const String kTplDialogToolTime = '工具调用用时';

/// stats.dialog.ttft（ui-chat/src/client/locale.ts:90）。
const String kTplDialogTtft = '首 token 平均（TTFT）';

/// stats.dialog.speed（ui-chat/src/client/locale.ts:91）。
const String kTplDialogSpeed = '输出速度（TPS）';

/// message.turnUsage.count（ui-chat/src/client/locale.ts:202）。
const String kTplTurnUsageCount = '{count} tok';

/// message.turnUsage.cacheHit（ui-chat/src/client/locale.ts:196）。
const String kRowCacheHit = '缓存命中';

/// message.turnUsage.input（ui-chat/src/client/locale.ts:197）。
const String kRowInput = '未缓存输入';

/// message.turnUsage.cacheRead（ui-chat/src/client/locale.ts:198）。
const String kRowCacheRead = '缓存读取';

/// message.turnUsage.cacheWrite（ui-chat/src/client/locale.ts:199）。
const String kRowCacheWrite = '缓存写入';

/// message.turnUsage.output（ui-chat/src/client/locale.ts:200）。
const String kRowOutput = '输出';

/// 统计展示详细程度（原版 PerformanceUsageMode，ui-chat/src/chat-settings.ts:59-65）。
///
/// 值来自内核设置 ui-chat.performance_usage
/// （dsh-core-cpp/src/settings/endpoints.cc:349-350 注册的 union 只有这两个取值，
/// 默认 detailed，见 endpoints.cc:362），与原版
/// DEFAULT_PERFORMANCE_USAGE = 'detailed'（ui-chat/src/chat-settings.ts:65）一致。
enum StatsMode {
  /// 只显示一个读数（速度 / 缓存命中）：原版 ui-chat/src/client/chat/StatsPills.tsx:256、:306。
  compact,

  /// 加上计数与总量，并可点开明细弹窗：原版 :258-292、:310-346。
  detailed;

  /// 从内核设置值解析；未知值按原版默认 detailed。
  static StatsMode fromSetting(Object? value) =>
      value == 'compact' ? StatsMode.compact : StatsMode.detailed;
}

/// 底部 dock 的整条容器（原始统计条 + 上下文环），按**真实可用宽**决定单行或堆叠。
///
/// 为什么要这一层：原版 `.dock` 是单行 flex，窄屏由 pill 内 `ellipsis` 硬截；
/// 手机 360/412 宽时两个 `Flexible` 会把每颗 pill 压到一半宽以下（412 屏实测
/// 每颗只剩 50px），界面只剩「2 轮…」「10…」（真机 1.9.25 截图）。
///
/// 判据只认**约束**（LayoutBuilder 的 maxWidth / 子树的固有宽），不写死屏幕阈值：
/// 放得下就保持原版单行（gap 12），放不下就纵向堆叠，两段各占整行。
class StatsDockView extends StatelessWidget {
  const StatsDockView({
    super.key,
    required this.pills,
    required this.meter,
    this.dockGap = 12,
  });

  /// 统计条（[StatsPills]）。
  final Widget pills;

  /// 上下文环；null = 不画（原版 dock 有几项画几项）。
  final Widget? meter;

  /// 单行时两项之间的间距（原版 `.dock` 的 `gap: 12px`）。
  final double dockGap;

  @override
  Widget build(BuildContext context) {
    final Widget? ring = meter;
    // 用 `Wrap` 表达原版 `.dock` 的「单行 flex」，**但允许换行**：
    //
    //   * 宽度够（宽屏）→ 一行，间距 dockGap，与原来完全一致；
    //   * 宽度不够（窄屏）→ Wrap 自然把第二项换到下一行，每项各占一行、不再被
    //     `Flexible` 压成一半宽（真机 1.9.25「2 轮…」「10…」的根因就是那半宽）。
    //
    // 为什么不用测量 + 阈值：`Widget` 没有固有宽 API，而 `Row(min) + Flexible`
    // 拿到的约束是无界宽，猜任何阈值都会在某一档宽度上猜错（412 屏实测每颗只剩
    // 50px）。Wrap 由框架自己按真实对齐宽度决定换行，不需要任何数字。
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: dockGap / 2,
      spacing: dockGap,
      children: <Widget>[
        pills,
        ?ring,
      ],
    );
  }
}/// display:flex; align-items:center; justify-content:center; gap:12px; max-width:100%。
/// 两个 slot 条目就是这个 flex 行里的两个子项，gap 12，**不折行** ——
/// 宽度不够时由 pill 内 .label 的 ellipsis 收缩（ui-chat/src/client/chat/StatsPills.module.css:54-58），
/// 所以这里也用 Row（不用 Wrap：原版从不换行）。
class StatsPills extends StatelessWidget {
  const StatsPills({
    super.key,
    required this.stats,
    required this.usage,
    this.mode = StatsMode.detailed,
    this.metrics,
  });

  /// 会话级计数与墙钟时间（来自 SessionStatsFolder.stats）。
  final WindowStats stats;

  /// 会话级 token 四桶（来自 SessionStatsFolder.usage）。
  final TokenUsageTotals usage;

  /// 展示档位。
  final StatsMode mode;

  /// 宽度/字号轴；为 null 时从 [ChatMetricsScope] 取（单独预览组件时不崩）。
  final ChatMetrics? metrics;

  /// 两颗 pill 并排的最小可用宽（原版 `.dock` 单行）。低于它就上下分行。
  ///
  /// 依据（实测，见 r4w 报告）：1x 字号下 activity「2 轮 10 步 · 118 tok/s」
  /// 与 usage「9.6K tok · 缓存命中 87%」各自自然宽约 150-170px，加 gap 12，
  /// 单行至少要 12 + 150 + 170 ≈ 340px；这时两颗都不会被省略。
  /// 360 屏减去 dock 的 2×sideClearance(16) 只剩 328 —— 恰好在门槛之下，
  /// 所以 360 真机上两个 pill 各分到一半、只剩「2 轮…」「10…」（1.9.25 截图）。
  static const double kSingleLineMinWidth = 340;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics resolved = metrics ?? ChatMetricsScope.of(context);
    final ActivityPill activity =
        ActivityPill(stats: stats, mode: mode, metrics: resolved);
    final UsagePill usagePill =
        UsagePill(usage: usage, mode: mode, metrics: resolved);
    // 两颗都可能「不画」（原版 return null）：都不画时整条 dock 不占高度
    // （原版 ui-conversation/src/client/skeleton/InputBar.module.css:31-33 的 .hero .dock:empty { display:none }）。
    if (activity.isEmpty && usagePill.isEmpty) return const SizedBox.shrink();
    // 单颗时不折行（原版 Dock 只有一颗时不会挤）。
    if (activity.isEmpty || usagePill.isEmpty) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (!activity.isEmpty) Flexible(child: activity),
          if (!usagePill.isEmpty) Flexible(child: usagePill),
        ],
      );
    }
    // 窄屏：两颗**各占一行**。原版 CSS 的 `.dock` 不折行，窄屏由 pill 内
    // `text-overflow: ellipsis` 硬截；360 手机上那等于「关键读数只剩前缀」
    // （1.9.25 截图），用户已经反馈过两次。这里按「可用宽 < kSingleLineMinWidth
    // 就分行」保住可读性：宽度足够的设备布局与文案逐字不变。
    //
    // 为什么用 MediaQuery 宽而不是 LayoutBuilder：dock 外面是
    // `Row(mainAxisSize: min)` + `Flexible`，StatsPills 拿到的约束是**无界宽**
    // （这正是它被压成一半的机制），LayoutBuilder 读到的 maxWidth 恒为无穷。
    // MediaQuery 的宽是屏宽，扣掉 dock 的左右 sideClearance 就是真实可用宽。
    final MediaQueryData mq = MediaQuery.of(context);
    final double railWidth = mq.size.width - resolved.sideClearance * 2;
    // 系统字号放大（textScaler > 1）时单行自然宽按比例增长：1.3x 下两条读数
    // 合计已超过 412 屏的可用宽，所以判断里把缩放也乘进去（等价于「逻辑可用宽」
    // 换算到 1x 基准）。
    final double textScale = mq.textScaler.scale(14) / 14;
    final double scaledRailWidth = railWidth / (textScale <= 0 ? 1.0 : textScale);
    return Builder(
      builder: (BuildContext context) {
        final bool narrow = scaledRailWidth < kSingleLineMinWidth;
        if (!narrow) {
          return Row(
            mainAxisSize: MainAxisSize.min,
            // 原版 dock 的 gap: 12px（ui-conversation/src/client/skeleton/InputBar.module.css:17）。
            spacing: 12,
            children: <Widget>[
              Flexible(child: activity),
              Flexible(child: usagePill),
            ],
          );
        }
        // 分行：每颗独占整行、居中，pill 有整条 dock 宽可用，读数不再被省略。
        // `crossAxisAlignment: stretch` 让 pill 拿到满宽（内层 Text 的 ellipsis
        // 只在真的超过整行时才出现）。
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Align(alignment: Alignment.center, child: activity),
            const SizedBox(height: 2),
            Align(alignment: Alignment.center, child: usagePill),
          ],
        );
      },
    );
  }
}

/// 输出速度读数，原版 decodeSpeed（ui-chat/src/client/chat/StatsPills.tsx:172-176）：
/// t('message.tokensPerSecond', {tps: formatTokensPerSecond(decodeTokens / (decodeMs/1000))})。
///
/// 只有 decodeMs > 0 时才有速度可言（:254 的三元）。
String? _decodeSpeed(WindowStats stats) {
  if (stats.decodeMs <= 0) return null;
  return TokenFormats.zh.tokensPerSecond(
    formatTokensPerSecond(stats.decodeTokens / (stats.decodeMs / 1000)),
  );
}

/// 轮/步计数文案，原版 stats.counts（ui-chat/src/client/locale.ts:84 / ui-chat/src/client/chat/StatsPills.tsx:258）。
String _countsText(WindowStats stats) => kTplStatsCounts
    .replaceAll('{turns}', '${stats.turns}')
    .replaceAll('{steps}', '${stats.steps}');

/// message.turnUsage.count（ui-chat/src/client/locale.ts:202 / ui-chat/src/client/chat/StatsPills.tsx:143-145 的 exactCount）。
String _clientCount(String formatted) =>
    kTplTurnUsageCount.replaceAll('{count}', formatted);

/// stats.cacheHit（ui-chat/src/client/locale.ts:85 / ui-chat/src/client/chat/StatsPills.tsx:304）。
String _cacheHitText(String percent) =>
    kTplStatsCacheHit.replaceAll('{percent}', percent);

/// 缓存命中占比的**纯数字部分**（原版 cacheHitPercent，ui-chat/src/client/chat/StatsPills.tsx:108-111）。
///
/// 只回百分比数字，不含「缓存命中」前缀 —— 原版有两个消费点：
///   * pill 读数走 t('stats.cacheHit', {percent}) 模板拼前缀（:304）；
///   * 弹窗行 dd 只放数字加百分号（:329）。
/// 把前缀放进这里会让弹窗那行变成「缓存命中 缓存命中 99%」。
///
/// 分母是**计费输入**三桶之和（:118-120 的 billedInputTokens），不是 uncached 单项。
/// 算法本身在 formatCacheHitPercent，那里保证「部分命中不会显示成 100%」
/// （token-format.ts:76-97）。
String? _cacheHitPercent(TokenUsageTotals usage) =>
    formatCacheHitPercent(usage.cacheReadTokens, usage.billedInputTokens);

/// 一到两段读数的组装，原版 reading()（ui-chat/src/client/chat/StatsPills.tsx:148-160）。
///
/// parts 是视觉两段（中间插 ·），text 是纯文本（first 空格 · 空格 second），
/// 后者同时是 tooltip 与可访问名（原版 :139-140 的 PillContent.text 注释）。
class _Reading {
  const _Reading(this.parts, this.text);

  final List<String> parts;
  final String text;

  factory _Reading.of(String first, [String? second]) => second == null
      ? _Reading(<String>[first], first)
      : _Reading(<String>[first, second], '$first · $second');
}

// ============================ pill 本体 ============================

/// pill 内的字号轴，原版 .anchor（ui-chat/src/client/chat/StatsPills.module.css:6-11）：
///   * font-size: calc(var(--dsh-content-font-size-secondary, 13px) - 1px)，
///     默认 12px；
///   * line-height: calc(20px + var(--dsh-content-font-delta-secondary, 0px))，
///     默认 20px。
///
/// ChatMetrics.secondarySize 传 13 得 secondary，再减 1 正好是原式，
/// secondary 的定义见 chat_metrics.dart:70-71（= gradient-shadow-text.css:58）。
TextStyle _pillTextStyle(ChatMetrics metrics, Color color) {
  final double fontSize = metrics.secondarySize(13) - 1;
  return TextStyle(
    fontSize: fontSize,
    height: metrics.secondaryLine(20) / fontSize,
    fontWeight: FontWeight.w400,
    color: color,
    // 原版 .pill { font-variant-numeric: tabular-nums }（:25）：
    // 数字等宽，读数刷新时不左右跳动。
    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
  );
}

/// pill 的本体（静态态与按钮态共用），原版 .pill（ui-chat/src/client/chat/StatsPills.module.css:13-34）：
///   * display:inline-flex; align-items:center; gap:6px（:14-16）
///   * padding: 1px 8px（:19）
///   * border-radius: var(--dsw-radius-sm) = 8px（:21、ui-theme/src/styles/base.css:19）
///   * background: transparent; border: none（:20-22）—— 静止态**没有底色**
///   * 图标 14x14（:30-34），flex:none
///   * .label { min-width:0; overflow:hidden; text-overflow:ellipsis }（:54-58）
class _PillBody extends StatelessWidget {
  const _PillBody({
    super.key,
    required this.icon,
    required this.reading,
    required this.metrics,
    required this.color,
    this.background = Colors.transparent,
  });

  final IconData icon;
  final _Reading reading;
  final ChatMetrics metrics;

  /// 原版 .pill 的 color：静止 label-tertiary，
  /// hover / aria-expanded 为 true 时 label-secondary（:23、:42-45）。
  final Color color;

  /// 只有按钮展开态与 hover 才有底色 interactive-bg-hover（:43、:49）。
  final Color background;

  @override
  Widget build(BuildContext context) {
    final TextStyle style = _pillTextStyle(metrics, color);
    // 原版结构（StatsPills.tsx:148-160,189）：first、分隔点、second 全在**同一个**
    // `.label` 内联块里（`.label { min-width: 0; overflow: hidden;
    // text-overflow: ellipsis }`，StatsPills.module.css:54-58），整块只会在**末尾**
    // 出现一个省略号；图标是 `.pill svg { flex: none }`，从不参与收缩。
    //
    // 早先把每一段各自包成 `Flexible(child: Text(...ellipsis))`：窄屏上每个
    // Flexible 都按 1/各自 均分收缩，于是「图标 + … · …」全体变省略号
    // （用户实机反馈「大部分数据不点开显示是…」）。这里改回原版的单块结构。
    return Container(
      // `.pill { max-width: 100%; white-space: nowrap }`（:13-22）。
      constraints: const BoxConstraints(maxWidth: double.infinity),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(DshRadius.sm),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        // 原版 gap: 6px（:16）只作用在「图标 → 标签」这一处；标签内部的分隔点
        // 间距来自 .sep 自己的 `margin: 0 6px`（:60-63）。
        spacing: 6,
        children: <Widget>[
          SizedBox(
            width: 14,
            height: 14,
            child: Icon(icon, size: 14, color: color),
          ),
          Flexible(
            child: Text.rich(
              _pillLabelSpan(reading, style),
              // 窄屏允许折行：360 手机上单条读数（「2 轮 10 步 · 118 tok/s」约
              // 245px）比整行可用宽还宽，只保留单行 + ellipsis 会让最后一段
              // 「118 tok/s」被吃掉（用户反馈两次）。折行后读数完整、点开面板与
              // 文案一字不变；宽屏上宽度足够，折行从不发生，观感与原版一致。
              maxLines: 2,
              softWrap: true,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  /// `[first] · [second]` 的单段 span（原版 `reading()` 的 label，
  /// StatsPills.tsx:148-160）：`·` 是 `aria-hidden` 的装饰性分隔点。
  TextSpan _pillLabelSpan(_Reading reading, TextStyle style) {
    if (reading.parts.length == 1) {
      return TextSpan(text: reading.parts.first, style: style);
    }
    return TextSpan(
      style: style,
      children: <InlineSpan>[
        TextSpan(text: reading.parts.first),
        // `.sep { margin: 0 6px; color: inherit }`：TextSpan 没有 margin，
        // 用两个全角空格（约 6px）代替左右外边距，分隔点本身仍是文字，
        // 这样整段仍能被同一个 ellipsis 截断（WidgetSpan 会把排版拆开，
        // 破坏「只在末尾出现一个省略号」）。
        TextSpan(text: '\u3000·\u3000'),
        TextSpan(text: reading.parts[1]),
      ],
    );
  }
}

/// 两段读数之间的分隔点，原版 .sep（ui-chat/src/client/chat/StatsPills.module.css:60-63）：
/// margin: 0 6px; color: var(--dsw-alias-separator-primary)。
/// 本版由 `_pillLabelSpan` 里的 TextSpan（「全角空格 · 全角空格」）表达，
/// 不再单独成 Widget —— 只有整段共用一个 ellipsis 才符合原版 `.label` 的截断形态。
///
/// **诚实记录一处原版缺陷**：--dsw-alias-separator-primary 这个 token
/// 在本机的原版产物里**没有任何定义**（全仓 grep 只命中这一处引用，
/// ui-theme/src/styles/*.css 与 web-frontend/dist 里都没有它的声明）。
/// CSS 的 var() 解析失败会让该声明在计算值阶段作废、属性回落为 unset；
/// color 是继承属性，于是分隔点实际继承 .pill 的 color（静止 label-tertiary /
/// 展开 label-secondary）。所以这里**不另取颜色**，直接复用 pill 的字号样式 ——
/// 与原版实际渲染一致，不是近似取值。
// `.sep` 现在由 _pillLabelSpan 里的 TextSpan（全角空格 · 全角空格）表达；
// 上面那条「--dsw-alias-separator-primary 未定义 → 分隔点继承 pill 颜色」的记录
// 仍然成立：TextSpan 不设 color，照旧继承 _pillTextStyle 的颜色。

/// 一颗 **静态读数** pill —— 原版 PlainPill（ui-chat/src/client/chat/StatsPills.tsx:182-194）。
///
/// 原版把它包在 Tooltip（label 为全文、side top、delayMs 200、
/// onlyWhenClipped、openOnClick，:186；配置常量见 :179）：没有弹窗可开，
/// 所以**点击就钉出全文**。这里按 TooltipTriggerMode.tap 复刻 openOnClick；
/// onlyWhenClipped（只在被 ellipsis 截断时才弹）Flutter 没有对应开关，
/// 姑且总是可弹（见报告「未做到」）。
class _PlainPill extends StatelessWidget {
  const _PlainPill({
    required this.icon,
    required this.reading,
    required this.metrics,
  });

  final IconData icon;
  final _Reading reading;
  final ChatMetrics metrics;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Tooltip(
      message: reading.text,
      waitDuration: const Duration(milliseconds: 200),
      preferBelow: false,
      triggerMode: TooltipTriggerMode.tap,
      child: Semantics(
        label: reading.text,
        child: _PillBody(
          icon: icon,
          reading: reading,
          metrics: metrics,
          color: pal.labelTertiary,
        ),
      ),
    );
  }
}

// ============================ 弹窗座位 ============================

/// 一颗**可点开弹窗**的 pill —— 原版 DialogPill（ui-chat/src/client/chat/StatsPills.tsx:201-245）。
///
/// 弹窗语义逐条照 ui-chat/src/client/chat/stat-dialog.ts（useStatDialog()，:21-55）：
///   * 每颗 pill 自持 open 状态（ui-chat/src/client/chat/stat-dialog.ts:22）；
///   * 面板**不是模态**：原版 createPortal 到 document.body
///     （ui-chat/src/client/chat/StatsPills.tsx:223-241）
///     把面板挂到 body，输入卡与整页仍然可交互 —— 这里同样插进 Overlay，
///     不用 showDialog；
///   * 外点关闭：原版经 ui-chat/src/client/chat/stat-dialog.ts:33 的 useDismissOnOutsidePointer
///     （该符号来自 ui-primitives，由同文件 :6 引入，不是本文定义的）
///     + 捕获阶段的外部 click 监听（ui-chat/src/client/chat/stat-dialog.ts:39-45）
///     ——「键盘激活兄弟触发器只发 click 不发 pointerdown」，
///     所以两者都要。这里用 TapRegion.onTapOutside（pointerdown 阶段，与前者
///     同时机）并按 groupId 把「触发器 + 面板」合成一个区域；再补
///     HardwareKeyboard 全局 Escape 监听（原版是 document.addEventListener
///     keydown，:46）。于是**同时只开一个**：点另一颗 pill 时，pointerdown
///     先命中对方区域之外的本面板，本面板关，随后对方的 tap 开它自己。
///   * 面板打开时 tooltip 失效（:210 的 disabled 换成 Flutter 的
///     TooltipVisibility.visible=false；tooltip 控件本身仍在，与原版
///     label 不变、只翻 disabled 一支对齐）。
class _DialogPill extends StatefulWidget {
  const _DialogPill({
    required this.icon,
    required this.reading,
    required this.metrics,
    required this.dialogTitle,
    required this.dialogTitleValue,
    required this.rows,
  });

  final IconData icon;
  final _Reading reading;
  final ChatMetrics metrics;
  final String dialogTitle;
  final String dialogTitleValue;
  final List<(String, String)> rows;

  @override
  State<_DialogPill> createState() => _DialogPillState();
}

class _DialogPillState extends State<_DialogPill> {
  final GlobalKey _triggerKey = GlobalKey();
  final Object _groupId = Object();
  OverlayEntry? _entry;
  bool _hovering = false;

  /// 打开瞬间记下的触发器屏幕矩形（CSS anchor 在布局时解析，这里在打开时
  /// 解析一次并在每次布局前尝试刷新，见 [_anchor]）。
  Rect? _anchorRect;

  bool get _open => _entry != null;

  @override
  void dispose() {
    _detachEscapeHandler();
    _entry?.remove();
    _entry = null;
    super.dispose();
  }

  /// 返回触发器全局矩形。
  ///
  /// 只在**手势回调里**量（此时整棵树已完成布局，读 size/变换安全）；
  /// 面板自己的 performLayout 期间绝对不能回头量触发器 —— 那会撞上
  /// RenderBox 的 sizeAccessAllowed 断言（父级布局未完成时读别人的 size）。
  /// 量到的矩形缓存在 [_anchorRect]，由 [_StatPanelLayout] 直接用。
  Rect? _measureAnchor() {
    final BuildContext? ctx = _triggerKey.currentContext;
    if (ctx == null || !ctx.mounted) return _anchorRect;
    final RenderObject? ro = ctx.findRenderObject();
    if (ro is RenderBox && ro.hasSize && ro.attached) {
      _anchorRect = ro.localToGlobal(Offset.zero) & ro.size;
    }
    return _anchorRect;
  }

/// 原版只在 open 期间挂 keydown 监听（ui-chat/src/client/chat/stat-dialog.ts:34-35 的提前返回），
/// 所以这里也只在打开时挂。Escape 关闭是原版明文行为
/// （ui-chat/src/client/chat/stat-dialog.ts:36-38）。
  bool _onKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _close();
      return true;
    }
    return false;
  }

  void _attachEscapeHandler() {
    HardwareKeyboard.instance.addHandler(_onKeyEvent);
  }

  void _detachEscapeHandler() {
    HardwareKeyboard.instance.removeHandler(_onKeyEvent);
  }

  void _toggle() {
    if (_open) {
      _close();
    } else {
      _show();
    }
  }

  void _show() {
    // 插入之前先量好位置：此时触发器一定在树里、且已布局完成，可换算出
    // 全局矩形。面板后续布局只读这个缓存值。
    _measureAnchor();
    final OverlayState overlay = Overlay.of(context, rootOverlay: true);
    _entry = OverlayEntry(builder: _buildPanel);
    overlay.insert(_entry!);
    _attachEscapeHandler();
    setState(() {});
  }

  void _close() {
    if (!_open) return;
    _detachEscapeHandler();
    _entry!.remove();
    _entry = null;
    if (mounted) setState(() {});
  }

  Widget _buildPanel(BuildContext overlayContext) {
    return _StatPanelOverlay(
      anchor: () => _anchorRect,
      groupId: _groupId,
      onDismiss: _close,
      title: widget.dialogTitle,
      titleValue: widget.dialogTitleValue,
      icon: widget.icon,
      rows: widget.rows,
    );
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final Color color =
        _open || _hovering ? pal.labelSecondary : pal.labelTertiary;
    return TapRegion(
      groupId: _groupId,
      onTapOutside: _open ? (PointerDownEvent _) => _close() : null,
      child: MouseRegion(
        onEnter: (PointerEnterEvent _) => setState(() => _hovering = true),
        onExit: (PointerExitEvent _) => setState(() => _hovering = false),
        child: TooltipVisibility(
          // :210 —— 弹窗打开时 tooltip 失效，否则会盖在面板上。
          visible: !_open,
          child: Tooltip(
            message: widget.reading.text,
            waitDuration: const Duration(milliseconds: 200),
            preferBelow: false,
            triggerMode: TooltipTriggerMode.longPress,
            child: Semantics(
              button: true,
              label: widget.reading.text,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggle,
                child: _PillBody(
                  key: _triggerKey,
                  icon: widget.icon,
                  reading: widget.reading,
                  metrics: widget.metrics,
                  color: color,
                  background: _open || _hovering
                      ? pal.interactiveHover
                      : Colors.transparent,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 面板在 Overlay 里的落位，对应 CSS anchor 定位（ui-chat/src/client/chat/stat-dialog.module.css:24-40）。
///
/// 原版是 CSS anchor 定位：面板贴在触发器**上方** 8px
/// （bottom: max(12px, anchor(top) + 8px)）、左沿对齐触发器
/// （left: max(12px, anchor(left))）、右侧留 12px、窗口顶部与底部各留 12px
/// 与 --dsh-frame-overlay-top；放不下时按 position-try-fallbacks
/// （--dsh-stat-opposite 放触发器下方，再退 --dsh-stat-viewport 夹回视口）
/// 逐级退让（:34、:117-149）。
///
/// Flutter 没有 anchor，所以把这个落位算法显式重算一遍（同一套
/// 「上方优先 + 逐级退让」）：
///  1. 首选：底边 = 触发器顶边 - 8；
///  2. 放不下（顶边越过了 12px 内缩）：退到触发器下方 8（--dsh-stat-opposite）；
///  3. 仍放不下：夹回视口（--dsh-stat-viewport）。
class _StatPanelLayout extends SingleChildLayoutDelegate {
  const _StatPanelLayout({required this.anchor});

  /// 触发器全局矩形的读取口。返回**已经量好的缓存值**（见
  /// _DialogPillState._measureAnchor）：布局期间不能再回头量触发器。
  final Rect? Function() anchor;

  /// 原版 --dsh-frame-overlay-top 在本机无名值，CSS 的 fallback 是 12px
  /// （:24、:30）。
  static const double _inset = 12;

  /// 面板与触发器之间的 8px（:31 的 anchor(top) + 8px）。
  static const double _gap = 8;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    // width: max-content + min-width: min(300px, 100vw-24px)
    // + max-width: min(440px, 100vw-24px)（:10-12）。
    final double maxWidth = math.min(440.0, constraints.maxWidth - 2 * _inset);
    final double minWidth = math.min(300.0, constraints.maxWidth - 2 * _inset);
    return BoxConstraints(
      minWidth: math.min(minWidth, maxWidth),
      maxWidth: maxWidth,
      minHeight: 0,
      // max-height: calc(100dvh - 12px - max(12px, overlay-top))（:24）。
      maxHeight: math.max(0, constraints.maxHeight - 2 * _inset),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final Rect? trigger = anchor();
    final double triggerTop = trigger?.top ?? size.height;
    final double triggerBottom = trigger?.bottom ?? size.height;
    final double triggerLeft = trigger?.left ?? _inset;

    // 1) 上方优先（:31）。
    double top = triggerTop - _gap - childSize.height;
    // 2) 上方放不下，退到下方（--dsh-stat-opposite，:117-121）。
    if (top < _inset) top = triggerBottom + _gap;
    // 3) 仍放不下，夹回视口（--dsh-stat-viewport，:143-149）。
    if (top + childSize.height > size.height - _inset) {
      top = size.height - _inset - childSize.height;
    }
    if (top < _inset) top = _inset;

    // 左沿对齐触发器，但不越出 12px 内缩（:31-32 的 left / right）。
    double left = math.max(_inset, triggerLeft);
    if (left + childSize.width > size.width - _inset) {
      left = size.width - _inset - childSize.width;
    }
    if (left < _inset) left = _inset;
    return Offset(left, top);
  }

  @override
  bool shouldRelayout(_StatPanelLayout oldDelegate) => false;
}

/// 弹窗的 Overlay 包装：定位 + 外点关闭（原版 DialogPill 的 portal 分支，
/// ui-chat/src/client/chat/StatsPills.tsx:223-242）。
class _StatPanelOverlay extends StatelessWidget {
  const _StatPanelOverlay({
    required this.anchor,
    required this.groupId,
    required this.onDismiss,
    required this.title,
    required this.titleValue,
    required this.icon,
    required this.rows,
  });

  final Rect? Function() anchor;
  final Object groupId;
  final VoidCallback onDismiss;
  final String title;
  final String titleValue;
  final IconData icon;
  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) {
    return CustomSingleChildLayout(
      delegate: _StatPanelLayout(anchor: anchor),
      child: TapRegion(
        groupId: groupId,
        onTapOutside: (PointerDownEvent _) => onDismiss(),
        child: _StatPanel(
          title: title,
          titleValue: titleValue,
          icon: icon,
          rows: rows,
        ),
      ),
    );
  }
}

/// 面板皮肤，逐条照 ui-chat/src/client/chat/stat-dialog.module.css 的
/// .panel / .title / .titleRule /
/// .details：
///   * padding: 16px（:13）、border-radius: var(--dsw-radius-lg) = 16px
///     （:14、base.css:21）
///   * background: var(--dsw-specific-menu)（:16）+ backdrop-filter
///     var(--dsw-menu-backdrop-filter) = blur(40px) saturate(150%)
///     （gradient-shadow-text.css:20）
///   * box-shadow: var(--dsw-elevation-prominent)（:19、gradient-shadow-text.css:36-37）
///   * font-size: 12px; line-height: 18px（:20-21）、字色 label-secondary（:22）
///   * width: max-content（:10）—— 面板宽按内容算，不拉伸到视口；
///     所以这里的列宽是显式算出来的（见 [_StatPanel._measure]）
///   * 标题行 space-between; gap:16px; margin-bottom:8px; font-weight:500;
///     color: label-primary（:44-51）
///   * 标题细线 border-top: 0.5px solid var(--dsw-alias-border-l2);
///     margin-bottom:10px（:54-57）
///   * 明细 grid-template-columns: minmax(76px,auto) minmax(0,1fr);
///     gap: 6px 16px（:77-95），dt 用 tertiary、dd 用 secondary 右对齐 +
///     tabular-nums
class _StatPanel extends StatelessWidget {
  const _StatPanel({
    required this.title,
    required this.titleValue,
    required this.icon,
    required this.rows,
  });

  final String title;
  final String titleValue;
  final IconData icon;
  final List<(String, String)> rows;

  /// 片段宽度：与 CSS max-content 同口径的文本量宽（用真实字体量，不用估算）。
  static double _measure(String text, TextStyle style, TextScaler scaler) {
    final TextPainter painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      textScaler: scaler,
    )..layout();
    final double width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final TextScaler scaler = MediaQuery.textScalerOf(context);
    final double vw = MediaQuery.sizeOf(context).width;

    // min-width: min(300px, 100vw-24px)；max-width: min(440px, 100vw-24px)（:11-12）。
    final double panelMin = math.min(300, vw - 24);
    final double panelMax = math.min(440, vw - 24);

    final TextStyle caption =
        DshText.caption.copyWith(color: pal.labelSecondary);
    final TextStyle titleStyle = caption.copyWith(
      color: pal.labelPrimary,
      fontWeight: FontWeight.w500,
    );

    // max-content：标题行（14 图标 + 6 gap + 标题 + 16 gap + 标题值）与明细
    // （标签列 + 16 列距 + 值列）里较宽的那个，再加左右 16 padding。
    final double titleRowWidth = 14 +
        6 +
        _measure(title, titleStyle, scaler) +
        16 +
        _measure(titleValue, titleStyle, scaler);

    // 标签列 = minmax(76px, auto)：至少 76，随最宽标签增长（全表共用一列）。
    double labelColumn = 76;
    for (final (String label, String _) in rows) {
      labelColumn = math.max(labelColumn, _measure(label, caption, scaler));
    }
    double valueColumn = 0;
    for (final (String _, String value) in rows) {
      valueColumn = math.max(valueColumn, _measure(value, caption, scaler));
    }
    final double detailsWidth = labelColumn + 16 + valueColumn;

    final double panelWidth = math.min(
      panelMax,
      math.max(panelMin, math.max(titleRowWidth, detailsWidth) + 32),
    );
    // 面板内容宽（去掉左右 padding）。
    final double contentWidth = math.max(0, panelWidth - 32);
    final double labelWidth = math.min(labelColumn, math.max(0, contentWidth - 16));
    final double valueWidth = math.max(0, contentWidth - labelWidth - 16);

    return SizedBox(
      width: panelWidth,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(DshRadius.lg),
        child: BackdropFilter(
          // 原版 backdrop-filter 的 blur(40px)：Flutter 的 sigma 与 CSS 半径
          // 近似为 2:1，取 20 复刻同样的模糊幅度（saturate(150%) 无对应
          // 实现，见报告「未做到」）。
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: pal.menuSurface,
              borderRadius: BorderRadius.circular(DshRadius.lg),
              boxShadow: <BoxShadow>[
                // --dsw-elevation-stroke: 0 0 0 0.5px（:18 重绑成 border-l1）
                // + 0 3px 8px rgba(0,0,0,0.04) + 0 0 20px rgba(0,0,0,0.05)。
                BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
                const BoxShadow(
                  color: Color(0x0A000000),
                  blurRadius: 8,
                  offset: Offset(0, 3),
                ),
                const BoxShadow(color: Color(0x0D000000), blurRadius: 20),
              ],
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                // 面板内框高度上限 = 视口 - 上下各 12（内缩）- 上下内边距各 16。
                maxHeight:
                    math.max(0, MediaQuery.sizeOf(context).height - 24 - 32),
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // .title：左标题（含 14px 图标 + 6px gap），右标题值，
                    // space-between 撑满面板内容宽。
                    SizedBox(
                      width: contentWidth,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          children: <Widget>[
                            Icon(icon, size: 14, color: pal.labelPrimary),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                              ),
                            ),
                            const SizedBox(width: 16),
                            Text(
                              titleValue,
                              style: titleStyle.copyWith(
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // .titleRule：0.5px hairline，规则下方再留 10（:54-57）。
                    SizedBox(
                      width: contentWidth,
                      child: Container(height: 0.5, color: pal.borderL2),
                    ),
                    const SizedBox(height: 10),
                    // .details：两列网格，**所有行共用同一对列宽**
                    // （grid 的 minmax(76px,auto) 是全表列轨道，不是逐行各自算），
                    // 行距 6（gap: 6px 16px 的行距那一半）用每行上内边距表达。
                    for (int i = 0; i < rows.length; i += 1)
                      Padding(
                        padding: EdgeInsets.only(top: i == 0 ? 0 : 6),
                        child: SizedBox(
                          width: contentWidth,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              SizedBox(
                                width: labelWidth,
                                child: Text(
                                  rows[i].$1,
                                  style:
                                      caption.copyWith(color: pal.labelTertiary),
                                ),
                              ),
                              const SizedBox(width: 16),
                              SizedBox(
                                width: valueWidth,
                                child: Text(
                                  rows[i].$2,
                                  textAlign: TextAlign.right,
                                  style: caption.copyWith(
                                    color: pal.labelSecondary,
                                    fontFeatures: const <FontFeature>[
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ============================ 两颗 pill ============================

/// 轮/步 + 速度，可点开「会话统计」弹窗 —— 原版 ActivityPill
/// （ui-chat/src/client/chat/StatsPills.tsx:251-294）。
///
/// 分支顺序照原版，不合并：
///   1. compact，只有速度；速度为空则整颗不画
///      （ui-chat/src/client/chat/StatsPills.tsx:256）；
///   2. steps == 0 不画（ui-chat/src/client/chat/StatsPills.tsx:257）；
///   3. 没有任何计时行（llmMs/toolMs/ttftSteps 全非正 且 速度为空），
///      降级为静态读数（ui-chat/src/client/chat/StatsPills.tsx:262）；
///   4. 否则做成按钮，弹窗里按「该值大于 0 才显示」逐行给出
///      （ui-chat/src/client/chat/StatsPills.tsx:267-290）。
class ActivityPill extends StatelessWidget {
  const ActivityPill({
    super.key,
    required this.stats,
    required this.mode,
    this.metrics,
  });

  final WindowStats stats;
  final StatsMode mode;

  /// 宽度/字号轴；为 null 时从 [ChatMetricsScope] 取。
  final ChatMetrics? metrics;

  /// 原版在 compact 且无速度、或 detailed 且 steps 为 0 时返回 null
  /// （ui-chat/src/client/chat/StatsPills.tsx:256-257）。这里表达成「空 widget」，
  /// 由 [StatsPills] 决定是否占位。
  bool get isEmpty {
    if (mode == StatsMode.compact) return _decodeSpeed(stats) == null;
    return stats.steps == 0;
  }

  @override
  Widget build(BuildContext context) {
    if (isEmpty) return const SizedBox.shrink();
    final ChatMetrics m = metrics ?? ChatMetricsScope.of(context);
    // 原版图标 IconGaugeOutlineRegular
    // （ui-chat/src/client/chat/StatsPills.tsx:255）；语义 = 仪表盘
    // （gauge-outline，ui-primitives/src/icons/artwork.ts:93）。
    const IconData icon = Icons.speed_outlined;
    final String? speed = _decodeSpeed(stats);

    if (mode == StatsMode.compact) {
      // 原版 reading(speed, null)（ui-chat/src/client/chat/StatsPills.tsx:256）：一段读数。
      return _PlainPill(icon: icon, reading: _Reading.of(speed!), metrics: m);
    }

    final String counts = _countsText(stats);
    // 一个计时行都没有，弹窗会是空的，于是不弹（:260-262）。
    final bool hasRows = stats.llmMs > 0 ||
        stats.toolMs > 0 ||
        stats.ttftSteps > 0 ||
        speed != null;
    if (!hasRows) {
      return _PlainPill(icon: icon, reading: _Reading.of(counts), metrics: m);
    }

    // 原版行顺序与出现条件（ui-chat/src/client/chat/StatsPills.tsx:266-290）：
    //   llmMs 大于 0，模型用时；toolMs 大于 0，工具调用用时；
    //   ttftSteps 大于 0，首 token **平均**（ttftMs / ttftSteps，
    //   ui-chat/src/client/chat/StatsPills.tsx:282）；
    //   速度为 null 则没有这一行。
    final List<(String, String)> rows = <(String, String)>[
      if (stats.llmMs > 0) (kTplDialogLlmTime, formatDuration(stats.llmMs)),
      if (stats.toolMs > 0) (kTplDialogToolTime, formatDuration(stats.toolMs)),
      if (stats.ttftSteps > 0)
        (
          kTplDialogTtft,
          // 原版是浮点除法（ttftMs / ttftSteps），不能写成整数除。
          formatDuration(stats.ttftMs / stats.ttftSteps),
        ),
      if (speed != null) (kTplDialogSpeed, speed),
    ];
    return _DialogPill(
      icon: icon,
      reading: _Reading.of(counts, speed),
      metrics: m,
      // :265 —— 标题右值是计数（弹窗一开，被截断的读数就完整了）。
      dialogTitle: kTplDialogTitle,
      dialogTitleValue: counts,
      rows: rows,
    );
  }
}

/// 会话总 token + 缓存命中，可点开「Token 用量」弹窗 —— 原版 UsagePill
/// （ui-chat/src/client/chat/StatsPills.tsx:297-347）。
///
/// 分支顺序照原版：
///   1. 完全没有计费活动，不画
///      （ui-chat/src/client/chat/StatsPills.tsx:302，**连 compact 档也不画**）；
///   2. compact，只有缓存命中；命中占比为 null（没有 prompt 输入）则不画
///      （ui-chat/src/client/chat/StatsPills.tsx:306-308）；
///   3. detailed，总量 + 缓存命中，弹窗行见
///      ui-chat/src/client/chat/StatsPills.tsx:326-344（cacheWrite 为 0 时
///      **少一行**，同文件 :336-341）。
class UsagePill extends StatelessWidget {
  const UsagePill({
    super.key,
    required this.usage,
    required this.mode,
    this.metrics,
  });

  final TokenUsageTotals usage;
  final StatsMode mode;

  /// 宽度/字号轴；为 null 时从 [ChatMetricsScope] 取。
  final ChatMetrics? metrics;

  /// 原版 ui-chat/src/client/chat/StatsPills.tsx:302 与 :306-308 的两个 return null。
  bool get isEmpty {
    if (!usage.hasBilling) return true;
    if (mode == StatsMode.compact) return _cacheHitPercent(usage) == null;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (isEmpty) return const SizedBox.shrink();
    final ChatMetrics m = metrics ?? ChatMetricsScope.of(context);
    // 原版图标 IconDatabaseOutlineRegular
    // （ui-chat/src/client/chat/StatsPills.tsx:305）；语义 = 数据库
    // （database-outline，ui-primitives/src/icons/artwork.ts:91）。
    // Material 没有 database 这个图标（本机 material_ui 1.11.1 的 icons.dart
    // 里 0 命中），storage 是它的同义字形（叠层数据库），故取 storage_outlined。
    const IconData icon = Icons.storage_outlined;
    final String? cacheHit = _cacheHitPercent(usage);

    if (mode == StatsMode.compact) {
      return _PlainPill(
        icon: icon,
        reading: _Reading.of(_cacheHitText(cacheHit!)),
        metrics: m,
      );
    }

    // 原版 ui-chat/src/client/chat/StatsPills.tsx:310-311 —— 总量 = 计费输入 + 输出，
    // 读数用紧凑格式；formatTokens 定义在 ui-chat/src/client/chat/token-format.ts:9，
    // 由 ui-chat/src/client/chat/StatsPills.tsx:19 引入。
    final int total = usage.totalTokens;
    final String totalText = _clientCount(formatTokens(total));

    // 原版行顺序与出现条件
    // （ui-chat/src/client/chat/StatsPills.tsx:326-344）：
    //   缓存命中（cacheHit 非 null 才有），未缓存输入，缓存读取，
    //   [缓存写入，仅在不为 0 时]，输出。前三行**总是**在（:332-335）。
    final List<(String, String)> rows = <(String, String)>[
      if (cacheHit != null) (kRowCacheHit, '$cacheHit%'),
      (kRowInput, _clientCount(formatExactTokens(usage.uncachedInputTokens))),
      (kRowCacheRead, _clientCount(formatExactTokens(usage.cacheReadTokens))),
      if (usage.cacheWriteTokens != 0)
        (kRowCacheWrite, _clientCount(formatExactTokens(usage.cacheWriteTokens))),
      (kRowOutput, _clientCount(formatExactTokens(usage.outputTokens))),
    ];
    return _DialogPill(
      icon: icon,
      reading: _Reading.of(
        totalText,
        cacheHit == null ? null : _cacheHitText(cacheHit),
      ),
      metrics: m,
      // :317-318 —— 标题右值是精确总数的带千分位形态。
      dialogTitle: kTplDialogUsageTitle,
      dialogTitleValue: _clientCount(formatExactTokens(total)),
      rows: rows,
    );
  }
}