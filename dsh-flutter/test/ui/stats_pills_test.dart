/// StatsPills（输入卡 dock 统计条）的行为回归。
///
/// 每条用例都钉在原版明文判定上，行号指
/// dsh-client-ui-chat/src/client/chat/StatsPills.tsx：
///   * compact 只留一个读数、读数为空则整颗不画（:256 / :306-308）
///   * detailed 且 steps 为 0 不画（:257）
///   * 没有计时行时降级 PlainPill、点了不弹（:262）
///   * 弹窗行按「该值大于 0」逐个出现（:267-290 / :326-344）
///   * 弹窗打开时 tooltip 失效（:210）
///   * 外点关闭 / Escape 关闭 / 同时只开一个（stat-dialog.ts:33-52）
///   * 面板贴在触发器上方 8px、12px 内缩、300-440 宽度钳制、max-content 量宽
///     （stat-dialog.module.css:10-12、:31-32）
library;

import 'package:dsh_flutter/dsh/session_stats.dart';
import 'package:dsh_flutter/ui/stats_pills.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 最小宿主：一整屏可点的背景（外点关闭的落点）+ 居中的统计条。
Widget host(Widget child) => MaterialApp(
      home: Scaffold(
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {},
          child: Center(child: child),
        ),
      ),
    );

/// 把统计条摆到屏幕顶端：用于验证「上方放不下时面板翻到下方」。
Widget topHost(Widget child) => MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: child,
          ),
        ),
      ),
    );

/// 固定视口（MediaQuery 与真实布局约束保持一致，否则 300/440 钳制会按
/// 两个不同宽度算）。
void useViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// 面板外框：Overlay 里唯一的那层 BackdropFilter。
Finder panel() => find.byType(BackdropFilter);

/// 触发器上的图标（面板打开后，面板标题行也有同一枚图标，
/// 所以必须排除面板子树）。
Finder pillIcon(IconData icon) => find.byIcon(icon).first;

/// pill 的读数现在是**一个** `Text.rich`（原版 `.label` 单块，r3u 起从
/// 「每段各自 Flexible」改回单块），`find.text` 匹配不到中间那段，
/// 所以按 RichText 的纯文本找整行。
Finder pillPlainText(WidgetTester tester, String text) => find.byWidgetPredicate(
      (Widget w) => w is RichText && _plain(w).contains(text),
      description: 'RichText 含 "$text"',
    );

/// RichText 的纯文本，把分隔点两侧的全角空格折成一个普通空格，
/// 于是 `476 轮 9489 步 · 157 tok/s` 里两段都能按子串找到。
String _plain(RichText w) => w.text.toPlainText().replaceAll('\u3000·\u3000', ' · ');

/// 面板内的文字（排除 pill 上的同名读数，比如计数弹窗标题右值与 pill 读数同文）。
Finder inPanel(String text) => find.descendant(
      of: panel(),
      matching: find.text(text),
    );

/// pill 本体（= 原版的 .pill 盒子，也是弹窗的 anchor）。
///
/// TooltipVisibility 就是那颗 pill 的根（它下面只有 Tooltip 与 pill 本体，
/// 两者尺寸相同），所以它的矩形等于 anchor 矩形。
Finder pillBox() => find.byType(TooltipVisibility);

void main() {
  group('ActivityPill 分支（原版 StatsPills.tsx:251-294）', () {
    testWidgets('detailed：轮/步 + 速度，两段读数用分隔点连接', (tester) async {
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(
            turns: 476,
            steps: 9489,
            llmMs: 1000,
            decodeMs: 1000,
            decodeTokens: 157,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      // 文案模板逐字来自 locale.ts:84 与 :192。
      // r3u 起 pill 的读数是一个整段 `Text.rich`（原版 .label 单块），
      // 分隔点与两段读数是同一个富文本里的相邻 span，所以要按纯文本取整行。
      expect(pillPlainText(tester, '476 轮 9489 步'), findsOneWidget);
      expect(pillPlainText(tester, '157 tok/s'), findsOneWidget);
    });

    testWidgets('detailed 且 steps 为 0：整颗不画（原版 :257）', (tester) async {
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 0, steps: 0, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      // steps 为 0 时，连「有计时数据」也不该救活它。
      expect(find.byIcon(Icons.speed_outlined), findsNothing);
      expect(find.textContaining('轮'), findsNothing);
    });

    testWidgets('compact：只留速度，不出现轮/步（原版 :256）', (tester) async {
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(
            turns: 3,
            steps: 9,
            llmMs: 500,
            decodeMs: 1000,
            decodeTokens: 50,
          ),
          mode: StatsMode.compact,
        ),
      ));
      expect(find.text('50 tok/s'), findsOneWidget);
      expect(find.textContaining('轮'), findsNothing);
      expect(find.text('·'), findsNothing);
    });

    testWidgets('compact 且 decodeMs 为 0：整颗不画（原版 :256）', (tester) async {
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, decodeMs: 0),
          mode: StatsMode.compact,
        ),
      ));
      expect(find.byIcon(Icons.speed_outlined), findsNothing);
    });

    testWidgets('detailed 但没有任何计时数据：降级静态读数，点了不弹（原版 :262）',
        (tester) async {
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1),
          mode: StatsMode.detailed,
        ),
      ));
      expect(find.text('1 轮 1 步'), findsOneWidget);
      await tester.tap(find.text('1 轮 1 步'));
      await tester.pumpAndSettle();
      // 静态读数不插 Overlay 条目，弹窗永远不出现。
      expect(find.text('会话统计'), findsNothing);
    });

    testWidgets('只有 toolMs 时也有弹窗（toolMs 大于 0 即算有行）', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, toolMs: 600),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      expect(find.text('工具调用用时'), findsOneWidget);
      // llmMs 为 0，没有这一行。
      expect(find.text('模型用时'), findsNothing);
    });

    testWidgets('有计时数据时四行按大于 0 的条件出现', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(
            turns: 1,
            steps: 1,
            llmMs: 1200,
            toolMs: 600,
            ttftMs: 400,
            ttftSteps: 2,
            decodeMs: 1000,
            decodeTokens: 100,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      expect(find.text('模型用时'), findsOneWidget);
      expect(find.text('工具调用用时'), findsOneWidget);
      expect(find.text('首 token 平均（TTFT）'), findsOneWidget);
      expect(find.text('输出速度（TPS）'), findsOneWidget);
      // 弹窗标题右值是计数（原版 :265），与 pill 上那一段同时存在。
      expect(pillPlainText(tester, '1 轮 1 步'), findsNWidgets(2));
    });

    testWidgets('TTFT 是平均值（ttftMs / ttftSteps），不是总和', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(
            turns: 1,
            steps: 2,
            llmMs: 800,
            ttftMs: 800,
            ttftSteps: 2,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      // 800/2 = 400ms，duration.compactSeconds 给 0.4秒（locale.ts:81）。
      // llmMs 800 另有一行 0.8秒（模型用时），所以这里按行的 dy 定位，
      // 只断言 TTFT 那一行的值与它不相等。
      final double ttftY = tester.getTopLeft(find.text('首 token 平均（TTFT）')).dy;
      final double valueY = tester.getTopLeft(find.text('0.4秒')).dy;
      expect((valueY - ttftY).abs(), lessThan(1.0));
      expect(find.text('0.8秒'), findsOneWidget);
    });
  });

  group('UsagePill 分支（原版 StatsPills.tsx:297-347）', () {
    testWidgets('detailed：总量用紧凑格式 + 缓存命中', (tester) async {
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(
            uncachedInputTokens: 120,
            outputTokens: 40,
            cacheReadTokens: 4000,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      // 总量 120 + 4000 + 40 = 4160，走 formatTokens 得 4.2K，
      // 再套 message.turnUsage.count（locale.ts:202）。
      expect(pillPlainText(tester, '4.2K tok'), findsOneWidget);
      // 缓存命中分母是计费输入 120 + 4000 = 4120，4000/4120 = 97.09% -> 97。
      expect(pillPlainText(tester, '缓存命中 97%'), findsOneWidget);
    });

    testWidgets('完全没有计费活动：整颗不画（原版 :302）', (tester) async {
      await tester.pumpWidget(host(
        const UsagePill(usage: TokenUsageTotals(), mode: StatsMode.detailed),
      ));
      expect(find.byIcon(Icons.storage_outlined), findsNothing);
    });

    testWidgets('没有计费活动时 compact 也不画（gate 在档位判断之前）', (tester) async {
      await tester.pumpWidget(host(
        const UsagePill(usage: TokenUsageTotals(), mode: StatsMode.compact),
      ));
      expect(find.byIcon(Icons.storage_outlined), findsNothing);
    });

    testWidgets('compact：只留缓存命中，不出现总量（原版 :306）', (tester) async {
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(cacheReadTokens: 999, uncachedInputTokens: 1),
          mode: StatsMode.compact,
        ),
      ));
      expect(pillPlainText(tester, '缓存命中 99.9%'), findsOneWidget);
      expect(find.textContaining('tok'), findsNothing);
    });

    testWidgets('弹窗：cacheWrite 为 0 时少一行（原版 :336-341）', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(
            uncachedInputTokens: 120,
            outputTokens: 40,
            cacheReadTokens: 4000,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.storage_outlined));
      await tester.pumpAndSettle();
      expect(find.text('Token 用量'), findsOneWidget);
      expect(find.text('缓存命中'), findsOneWidget);
      expect(find.text('未缓存输入'), findsOneWidget);
      expect(find.text('缓存读取'), findsOneWidget);
      expect(find.text('输出'), findsOneWidget);
      expect(find.text('缓存写入'), findsNothing);
    });

    testWidgets('弹窗：cacheWrite 非 0 时该行出现且排在输出之前', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(cacheWriteTokens: 50, outputTokens: 10),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.storage_outlined));
      await tester.pumpAndSettle();
      expect(find.text('缓存写入'), findsOneWidget);
      final double writeY = tester.getTopLeft(find.text('缓存写入')).dy;
      final double outputY = tester.getTopLeft(find.text('输出')).dy;
      expect(writeY, lessThan(outputY));
    });

    testWidgets('弹窗明细用精确千分位并带 tok 单位（原版 exactCount）',
        (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(
            uncachedInputTokens: 12345,
            outputTokens: 678,
            cacheReadTokens: 987654,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.storage_outlined));
      await tester.pumpAndSettle();
      // number.groupSeparator 是 ','（locale.ts:80）。
      expect(find.text('12,345 tok'), findsOneWidget);
      expect(find.text('987,654 tok'), findsOneWidget);
      expect(find.text('678 tok'), findsOneWidget);
      // 标题右值也是精确总数的带千分位形态（原版 :318）。
      expect(find.text('1,000,677 tok'), findsOneWidget);
    });

    testWidgets('96.7% 只按整数四舍五入成 97%，绝不显示 100%', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(
            cacheReadTokens: 9670,
            uncachedInputTokens: 330,
          ),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.storage_outlined));
      await tester.pumpAndSettle();
      expect(find.text('97%'), findsOneWidget);
      expect(find.text('100%'), findsNothing);
    });

    testWidgets('部分命中不会被圆成 100%：4999/5000 显示 99.98%', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const UsagePill(
          usage: TokenUsageTotals(cacheReadTokens: 4999, uncachedInputTokens: 1),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.storage_outlined));
      await tester.pumpAndSettle();
      expect(find.text('99.98%'), findsOneWidget);
      expect(find.text('100%'), findsNothing);
      // 读数条同样诚实（原版 :304 用同一个 cacheHit 值）。
      expect(pillPlainText(tester, '缓存命中 99.98%'), findsOneWidget);
    });
  });

  group('弹窗开合语义（原版 stat-dialog.ts:21-55）', () {
    testWidgets('再次点击同一颗 pill 关闭弹窗（setOpen(!open)）', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsNothing);
    });

    testWidgets('外点关闭（原版 useDismissOnOutsidePointer）', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      // 点面板之外的可交互背景。
      await tester.tapAt(const Offset(20, 40));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsNothing);
    });

    testWidgets('Escape 关闭（原版 stat-dialog.ts:36-38）', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsNothing);
    });

    testWidgets('弹窗打开时 tooltip 失效（原版 :210 的 disabled={open}）',
        (tester) async {
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      // 原文一直在（原版 label 不变），变的是「能不能弹」。
      expect(find.byType(TooltipVisibility), findsOneWidget);
      expect(tester.widget<TooltipVisibility>(find.byType(TooltipVisibility)).visible,
          isTrue);
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(tester.widget<TooltipVisibility>(find.byType(TooltipVisibility)).visible,
          isFalse);
    });

    testWidgets('同时只开一个：开第二颗时第一颗自动关掉', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const StatsPills(
          stats: WindowStats(turns: 2, steps: 3, llmMs: 900),
          usage: TokenUsageTotals(
            uncachedInputTokens: 10,
            cacheReadTokens: 900,
            outputTokens: 5,
          ),
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      expect(find.text('Token 用量'), findsNothing);

      await tester.tap(pillIcon(Icons.storage_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsNothing);
      expect(find.text('Token 用量'), findsOneWidget);
    });

    testWidgets('面板本身算内部：点面板不关闭（原版 panelRef 在内部，:41-42）',
        (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
      await tester.tap(find.text('会话统计'));
      await tester.pumpAndSettle();
      expect(find.text('会话统计'), findsOneWidget);
    });
  });

  group('面板落位与尺寸（原版 stat-dialog.module.css:10-12、:31-32）', () {
    testWidgets('面板贴在触发器上方，垂直间隙 8px', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      final Rect pill = tester.getRect(pillBox());
      final Rect box = tester.getRect(panel());
      // bottom: max(12px, anchor(top) + 8px)，anchor 就是 pill 本体。
      expect(box.bottom, closeTo(pill.top - 8, 0.01));
      expect(pill.top, greaterThan(12));
      expect(box.top, greaterThanOrEqualTo(12 - 0.01));
    });

    testWidgets('上方放不下时翻到触发器下方 8px（--dsh-stat-opposite）',
        (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(topHost(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      final Rect pill = tester.getRect(pillBox());
      final Rect box = tester.getRect(panel());
      // --dsh-stat-opposite：top: max(12px, anchor(bottom) + 8px)。
      expect(box.top, closeTo(pill.bottom + 8, 0.01));
    });

    testWidgets('宽视口下 max-content 不把面板拉到 max-width 440', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      final Size box = tester.getSize(panel());
      // 内容很窄（仅一行「模型用时 / 0.9秒」），max-content 宁可用
      // min-width: min(300px, 100vw-24px) 兜底，也不许被拉到 max-width 440。
      expect(box.width, closeTo(300, 0.01));
      expect(box.width, lessThanOrEqualTo(440 + 0.01));
    });

    testWidgets('窄视口（320）下面板宽 = 100vw-24，且不越出屏幕', (tester) async {
      useViewport(tester, const Size(320, 640));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      final Rect box = tester.getRect(panel());
      // min(300, 320-24) = 296，min(440, 296) = 296。
      expect(box.width, closeTo(296, 0.5));
      expect(box.left, greaterThanOrEqualTo(12 - 0.01));
      expect(box.right, lessThanOrEqualTo(320 - 12 + 0.01));
    });

    testWidgets('标题细线是 0.5px 的 hairline（.titleRule）', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const ActivityPill(
          stats: WindowStats(turns: 1, steps: 1, llmMs: 900),
          mode: StatsMode.detailed,
        ),
      ));
      await tester.tap(pillIcon(Icons.speed_outlined));
      await tester.pumpAndSettle();
      // 面板里只有一个 0.5 高、整宽、实心色的 Container。
      final Iterable<Size> sizes = tester
          .widgetList<Container>(find.descendant(
            of: panel(),
            matching: find.byType(Container),
          ))
          .map((Container c) => tester.getSize(find.byWidget(c)))
          .toList();
      expect(
        sizes.any((Size s) => (s.height - 0.5).abs() < 0.01),
        isTrue,
        reason: '面板必须画出 .titleRule 的 0.5px 细线，实测高度集合 $sizes',
      );
    });
  });

  group('组合条 StatsPills', () {
    testWidgets('两颗都有内容时按 dock 的 12px gap 并排', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const StatsPills(
          stats: WindowStats(
            turns: 476,
            steps: 9489,
            llmMs: 1000,
            decodeMs: 1000,
            decodeTokens: 157,
          ),
          usage: TokenUsageTotals(
            cacheReadTokens: 4200,
            uncachedInputTokens: 55,
            outputTokens: 30,
          ),
        ),
      ));
      expect(pillPlainText(tester, '476 轮 9489 步'), findsOneWidget);
      expect(pillPlainText(tester, '157 tok/s'), findsOneWidget);
      expect(find.textContaining('缓存命中'), findsOneWidget);
      final Rect left = tester.getRect(pillIcon(Icons.speed_outlined));
      final Rect right = tester.getRect(pillIcon(Icons.storage_outlined));
      expect(right.left, greaterThan(left.right));
    });

    testWidgets('两颗都空时整条不占高度', (tester) async {
      await tester.pumpWidget(host(
        const StatsPills(stats: WindowStats(), usage: TokenUsageTotals()),
      ));
      expect(find.byIcon(Icons.speed_outlined), findsNothing);
      expect(find.byIcon(Icons.storage_outlined), findsNothing);
      expect(tester.getSize(find.byType(StatsPills)), const Size(0, 0));
    });

    testWidgets('只有用量有数据时只画 UsagePill', (tester) async {
      await tester.pumpWidget(host(
        const StatsPills(
          stats: WindowStats(turns: 0, steps: 0),
          usage: TokenUsageTotals(cacheReadTokens: 100, outputTokens: 10),
        ),
      ));
      expect(find.byIcon(Icons.storage_outlined), findsOneWidget);
      expect(find.byIcon(Icons.speed_outlined), findsNothing);
    });

    testWidgets('compact 档两颗都只留一个读数', (tester) async {
      useViewport(tester, const Size(800, 600));
      await tester.pumpWidget(host(
        const StatsPills(
          stats: WindowStats(
            turns: 2,
            steps: 3,
            llmMs: 900,
            decodeMs: 1000,
            decodeTokens: 40,
          ),
          usage: TokenUsageTotals(cacheReadTokens: 500, outputTokens: 10),
          mode: StatsMode.compact,
        ),
      ));
      expect(find.text('40 tok/s'), findsOneWidget);
      // 分母是**计费输入**（500），不含输出 10，所以 500/500 = 100%
      // （原版 billedInputTokens 只加三个 prompt 侧桶，StatsPills.tsx:118-120）。
      expect(find.text('缓存命中 100%'), findsOneWidget);
      expect(find.textContaining('轮'), findsNothing);
    });
  });

  group('dock 里的实际约束（chat_page.dart:1945-1979 的宿主形状）', () {
    // 原版 InputBar 的 .dock 是 flex 行 + max-width:100%（InputBar.module.css:13-20），
    // 非 hero 态还有 min-height（:27-29）。chat_page 用 ConstrainedBox + Center
    // 复刻同一套；这里按同样的盒子摆一遍，验证窄屏下两颗粒子不会溢出。
    Widget dockHost(Widget child, double width) => MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const SizedBox(height: 40),
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 22),
                      child: Center(child: child),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

    testWidgets('320 窄屏 + 长读数：不 RenderFlex 溢出，两颗粒都在', (tester) async {
      useViewport(tester, const Size(320, 640));
      await tester.pumpWidget(dockHost(
        const StatsPills(
          stats: WindowStats(
            turns: 476,
            steps: 9489,
            llmMs: 1000,
            decodeMs: 1000,
            decodeTokens: 157,
          ),
          usage: TokenUsageTotals(
            cacheReadTokens: 4200,
            uncachedInputTokens: 55,
            outputTokens: 30,
          ),
        ),
        320,
      ));
      // pumpWidget 期间若发生 overflow，tester.takeException() 会拿到 FlutterError。
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.speed_outlined), findsOneWidget);
      expect(find.byIcon(Icons.storage_outlined), findsOneWidget);
      // 两颗粒的右沿都不许越出 320（原版 .label 的 ellipsis 会收缩，不溢出）。
      final Rect right = tester.getRect(pillIcon(Icons.storage_outlined));
      expect(right.right, lessThanOrEqualTo(320 + 0.01));
    });

    testWidgets('dock 空态不占高度，也不溢出', (tester) async {
      useViewport(tester, const Size(320, 640));
      await tester.pumpWidget(dockHost(
        const StatsPills(stats: WindowStats(), usage: TokenUsageTotals()),
        320,
      ));
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(StatsPills)), const Size(0, 0));
    });
  });

  group('StatsMode 解析内核设置值', () {
    test('两档取值；未知值回落 detailed（= 内核 endpoints.cc:362 的默认）', () {
      expect(StatsMode.fromSetting('compact'), StatsMode.compact);
      expect(StatsMode.fromSetting('detailed'), StatsMode.detailed);
      expect(StatsMode.fromSetting(null), StatsMode.detailed);
      expect(StatsMode.fromSetting('weird'), StatsMode.detailed);
    });
  });
}
