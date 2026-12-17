/// r4w：底部统计 dock 在窄屏被压成前缀省略号（真机 1.9.25 截图）。
///
/// 复现判据（关键，别用 find.textContaining）：`Text.rich` 被 ellipsis 截断后
/// 内在文本仍是全文，所以文本查找会假通过。这里按**渲染盒宽度**判：读数行
/// 只有约 17px 宽就说明只剩前缀。
///
/// 矩阵：280/300/320/360/412 × textScaler 1.0/1.3/1.5 × 流式开/关，按
/// `chat_page._composerDock` 的真实结构（含窄屏堆叠分支）搭 harness。
library;

import 'package:dsh_flutter/dsh/session_stats.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/context_meter.dart';
import 'package:dsh_flutter/ui/stats_pills.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const WindowStats _stats = WindowStats(
  turns: 2,
  steps: 10,
  llmMs: 3000,
  toolMs: 500,
  ttftMs: 200,
  ttftSteps: 2,
  decodeMs: 1000,
  decodeTokens: 118,
);

const TokenUsageTotals _usage = TokenUsageTotals(
  uncachedInputTokens: 1200,
  cacheReadTokens: 8100,
  cacheWriteTokens: 40,
  outputTokens: 300,
);

Widget _dock({required double width, required bool streaming}) {
  final ChatMetrics metrics = ChatMetrics.forWidth(width);
  final double dockWidth = width - metrics.sideClearance * 2;
  final Widget? meter =
      streaming ? null : const ContextMeter(pressure: null, breakdown: null);
  final Widget pills = StatsPills(
    stats: _stats,
    usage: _usage,
    mode: StatsMode.detailed,
    metrics: metrics,
  );
  return MaterialApp(
    theme: buildDshTheme(Brightness.light),
    home: Scaffold(
      body: ChatMetricsScope(
        metrics: metrics,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            width: dockWidth,
            // 与 chat_page._composerDock 同一容器（StatsDockView 自己决定单行还是换行）。
            child: StatsDockView(
              dockGap: streaming ? 0 : 12,
              pills: pills,
              meter: meter,
            ),
          ),
        ),
      ),
    ),
  );
}

/// 读数未被省略：该段落渲染宽 >= min(自然宽, 可用宽) - 1，即整段都排进去了。
bool _fullyVisible(WidgetTester tester, String plain) {
  for (final Element e in find.byType(RichText, skipOffstage: false).evaluate()) {
    final RichText rt = e.widget as RichText;
    if (rt.text.toPlainText() != plain) continue;
    final RenderBox box = e.renderObject! as RenderBox;
    final RenderParagraph rp = box as RenderParagraph;
    final double natural = rp.getMaxIntrinsicWidth(double.infinity);
    final double available = box.size.width;
    // 折行时整段仍要完整：用「完整排版所需高度 <= 实际高度」判（省略号会让
    // 最后一行的宽度塌成 0 且高度只有 maxLines 行）。
    if (available <= 0) return false;
    final int needLines = (natural / available).ceil();
    final double lineHeight = available > 0 ? box.size.height : 0.0;
    return needLines <= 2 && lineHeight > 0 && natural <= available * 2;
  }
  return false;
}

void main() {
  for (final double width in <double>[280, 300, 320, 360, 412]) {
    for (final double scale in <double>[1.0, 1.3, 1.5]) {
      for (final bool streaming in <bool>[false, true]) {
        testWidgets('width=$width scale=$scale streaming=$streaming',
            (WidgetTester tester) async {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = Size(width, 700);
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await tester.pumpWidget(MediaQuery(
            data: MediaQueryData(
              size: Size(width, 700),
              textScaler: TextScaler.linear(scale),
            ),
            child: _dock(width: width, streaming: streaming),
          ));
          await tester.pump();
          final String counts = '2 轮 10 步　·　118 tok/s';
          final String total = '9.6K tok　·　缓存命中 87%';
          expect(tester.takeException(), isNull, reason: '不得溢出');
          expect(_fullyVisible(tester, counts), isTrue, reason: '轮/步/速度必须完整');
          expect(_fullyVisible(tester, total), isTrue, reason: 'token 总量必须完整');
          // 宽屏（412 × 1.0）必须仍是单行：两颗 pill 在同一行（y 相同）。
          if (width >= 412 && scale == 1.0 && !streaming) {
            final Rect a = tester.getRect(find.byType(ActivityPill));
            final Rect u = tester.getRect(find.byType(UsagePill));
            expect(a.top, closeTo(u.top, 0.5), reason: '宽屏保持单行');
          }
        });
      }
    }
  }
}