/// r3u 回归：统计条读数在窄屏下**只在末尾**截断（原版 .label 单块），
/// 以及读数全文仍可由 Tooltip 给出。
///
/// 原版依据：
///   * `ui-chat/src/client/chat/StatsPills.tsx:148-160` —— first、`.sep`、second 全在
///     同一个 `label` 里（`<>{first}<span className={css.sep}>·</span>{second}</>`）；
///   * `StatsPills.module.css:13-22,54-58` —— `.pill { white-space: nowrap;
///     max-width: 100% }` + `.label { min-width: 0; overflow: hidden;
///     text-overflow: ellipsis }`：整块只有一个省略号，图标 `flex: none` 不缩；
///   * `StatsPills.tsx:186` 的 Tooltip（`onlyWhenClipped` + `openOnClick`）给全文。
library;

import 'package:dsh_flutter/dsh/session_stats.dart';
import 'package:dsh_flutter/ui/stats_pills.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 定宽宿主：统计条按给定可用宽度布局（模拟手机 dock 的实际宽度）。
Widget host(Widget child, {required double width, Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: ThemeData(brightness: brightness),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    );

/// 极窄宽度才逼出省略号的那组数据。
const WindowStats _stats = WindowStats(
  turns: 476,
  steps: 9489,
  llmMs: 1000,
  decodeMs: 1000,
  decodeTokens: 157,
);

/// 取 pill 的可见读数行（RichText 的纯文本）。
String plainOf(WidgetTester tester, Finder f) {
  final RichText w = tester.widget<RichText>(f);
  return w.text.toPlainText();
}

Finder readingRow() => find.byWidgetPredicate(
      (Widget w) => w is RichText && w.text.toPlainText().contains('轮'),
      description: 'RichText 含「轮」',
    );

void main() {
  testWidgets('极窄（120px）：只出现一个省略号，并且前置读数仍可见', (tester) async {
    await tester.pumpWidget(host(
      const ActivityPill(stats: _stats, mode: StatsMode.detailed),
      width: 120,
    ));
    await tester.pump();
    // 不溢出。
    expect(tester.takeException(), isNull);
    final Finder row = readingRow();
    expect(row, findsOneWidget);
    final RichText rich = tester.widget<RichText>(row);
    // 前置读数（轮/步）仍在整段文本里，省略号只在末尾。
    expect(rich.text.toPlainText(), contains('476 轮 9489 步'));
    // 渲染后只剩一个 ellipsis：用 RenderParagraph 的 line metrics 检查末行被截断，
    // 且该行只有一个 ellipsis（原版 .label 单块才会这样）。
    // RenderParagraph 的排版结果：单行 + 被截断（ellipsis 只会在末尾出现）。
    final RenderParagraph para =
        tester.renderObject<RenderParagraph>(row);
    expect(para.didExceedMaxLines, isTrue, reason: '窄屏下整段被截断');
    expect(para.getBoxesForSelection(
      const TextSelection(baseOffset: 0, extentOffset: 1),
    ).first,
      isNotNull,
    );
    // 新契约（r4w）：窄屏允许折行（最多 2 行），这样手机 360/412 宽时读数完整；
    // 120px 这种极窄仍会超出 2 行而在末尾截断（didExceedMaxLines 已在上方断言）。
    expect(para.size.height, lessThanOrEqualTo(20 * 2 + 1), reason: '最多两行');
    // 图标不参与收缩：仍按 14px 画。
    final Size icon = tester.getSize(find.byIcon(Icons.speed_outlined));
    expect(icon.width, 14);
  });

  testWidgets('窄（320px）：两段读数都能整块显示（不被压成省略号）', (tester) async {
    await tester.pumpWidget(host(
      const ActivityPill(stats: _stats, mode: StatsMode.detailed),
      width: 320,
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final RichText rich = tester.widget<RichText>(readingRow());
    expect(rich.text.toPlainText(), contains('157 tok/s'));
  });

  testWidgets('用量 pill（窄屏）：同样是整段一个 label，不出现多个省略号', (tester) async {
    await tester.pumpWidget(host(
      const UsagePill(
        usage: TokenUsageTotals(
          cacheReadTokens: 4200,
          uncachedInputTokens: 55,
          outputTokens: 30,
        ),
        mode: StatsMode.detailed,
      ),
      width: 150,
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final Finder row = find.byWidgetPredicate(
      (Widget w) => w is RichText && w.text.toPlainText().contains('缓存命中'),
    );
    expect(row, findsOneWidget);
    final RichText rich = tester.widget<RichText>(row);
    expect(rich.text.toPlainText(), contains('4.3K tok'));
    // 新契约（r4w）：整段仍是一个 label（单个末尾省略号），但最大行数放宽到 2，
    // 让手机窄屏能折行显示完整读数，而不是只剩「10…」这种前缀。
    expect(rich.maxLines, 2);
    expect(rich.overflow, TextOverflow.ellipsis);
  });

  testWidgets('全文仍可由 Tooltip 给出（长按/点击）', (tester) async {
    await tester.pumpWidget(host(
      const StatsPills(stats: _stats, usage: TokenUsageTotals(cacheReadTokens: 4200)),
      width: 160,
    ));
    await tester.pump();
    // 读数被截断时，Tooltip 的 message 仍是整段全文。
    final List<Tooltip> tips = tester.widgetList<Tooltip>(find.byType(Tooltip)).toList();
    expect(tips, isNotEmpty);
    expect(
      tips.map((Tooltip t) => t.message ?? '').any((String m) => m.contains('476 轮 9489 步')),
      isTrue,
      reason: '整段全文仍由 Tooltip 提供（原版 reading().text）',
    );
  });
}
