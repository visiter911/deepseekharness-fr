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
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final String label = turnUsageConsumedLabel(widget.usage);
    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        Semantics(
          button: true,
          label: label,
          hint: kTurnUsageTitle,
          child: GestureDetector(
            onTap: () => setState(() => _open = !_open),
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
        if (_open)
          Positioned(
            // 面板锚在触发器上方（原版 CSS anchor 的 `bottom: anchor(top) + 8px`，
            // stat-dialog.module.css:31 的 `anchor(top) + 8px`）。
            right: 0,
            bottom: 34,
            child: TurnUsageDialog(usage: widget.usage, onClose: () => setState(() => _open = false)),
          ),
      ],
    );
  }
}

/// 明细面板（原版 `TurnUsagePanel.tsx:60-105`）。
class TurnUsageDialog extends StatelessWidget {
  const TurnUsageDialog({super.key, required this.usage, this.onClose});

  final TurnTokenUsage usage;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Semantics(
      container: true,
      label: kTurnUsageTitle,
      child: Container(
        // `stat-dialog.module.css:3-40`：padding 16、radius-lg、specific-menu 底色、
        // 12/18 正文、label-secondary 字色；宽度 `min(440px, 100vw-24px)`。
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
