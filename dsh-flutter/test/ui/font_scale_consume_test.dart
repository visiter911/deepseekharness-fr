/// 字号轴**消费侧**的行为证据（task-96）。
///
/// 背景：task-64 把字号设置轴从「恒为 0」改成真正读设置，但实际生效面只有
/// 输入框 —— 正文、标题阶梯、表格、代码块、用户气泡、思考块、工具行、运行状态
/// 全部仍吃固定常量。本用例逐处钉住「消费侧确实读了 ChatMetrics」。
///
/// 原版依据（`ui-theme/src/styles/gradient-shadow-text.css`）：
///   * 正文 `:93` —— `--dsw-font-markdown-base: var(--dsh-content-font-size,14px)` /
///     `calc(24px + var(--dsh-content-font-delta))`；
///   * 标题阶梯 `:65-84` —— h1 21/30、h2 19/28、h3 18/26，全部 `+ delta`；
///   * 表格 `:121/:128` —— 走**次级轴**（`--dsh-content-font-size-secondary` /
///     `calc(22px + secondary-delta)`），不是正文轴；
///   * 代码块 `:170-174` —— `var(--dsh-code-font-size, 11px)` /
///     `calc(19px + var(--dsh-code-font-delta))`；行内代码 `:163` 是代码块 +1；
///   * 用户气泡 `UserMessageBubble` 的 .bubble（与 GoalCommandInputView 同口径）——
///     `var(--dsh-content-font-size)` / `calc(22px + delta)`；
///   * 工具行 `ui-tool/.../ToolRow.module.css:41-42/54-55/108-109/122-123` ——
///     字号 secondary、行高 `calc(24px + delta)`；
///   * 运行状态 `ui-chat/.../ChatView.module.css:226-227` ——
///     `calc(var(--dsh-content-font-size) - 2px)` / `calc(22px + delta)`。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:dsh_flutter/ui/running_status.dart';
import 'package:dsh_flutter/ui/tool_row.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 用给定字号挂一个子树，复刻 chat_page 的 `ChatMetricsScope` 下发方式。
Widget _host(FontScale fonts, Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: ChatMetricsScope(
          metrics: ChatMetrics.forWidth(1200, fonts: fonts),
          child: SizedBox(width: 720, child: child),
        ),
      ),
    );

const FontScale _factory = FontScale.defaults;
const FontScale _max = FontScale(textSize: 22);
const FontScale _min = FontScale(textSize: 10);

/// 取某个 Text 的 TextStyle（`find.text` 命中不到时抛错，正好当断言用）。
TextStyle _styleOf(WidgetTester tester, String text) =>
    tester.widget<Text>(find.text(text)).style!;

/// 取 Markdown 样式表里某一段的 TextStyle。
MarkdownStyleSheet _mdSheet(WidgetTester tester) =>
    tester.widget<MarkdownBody>(find.byType(MarkdownBody)).styleSheet!;

ChatRow _assistant(String text) => ChatRow(
      id: 'a:1',
      kind: ChatRowKind.assistant,
      text: text,
      turnId: 't1',
    );

void main() {
  group('正文与标题阶梯（gradient-shadow-text.css:65-93）', () {
    testWidgets('text_size 22：正文 14→22、行高 24→32', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: _assistant('正文'))));
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.p!.fontSize, 22, reason: '正文基准 14 + delta 8');
      expect(sheet.p!.height! * sheet.p!.fontSize!, 32,
          reason: '原版 calc(24px + delta) = 32');
    });

    testWidgets('text_size 22：标题阶梯全部 +8，且每档基准保持', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: _assistant('# 标题'))));
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.h1!.fontSize, 29, reason: 'h1 基准 21 + 8');
      expect(sheet.h1!.height! * 29, 38, reason: 'h1 行高 30 + 8');
      expect(sheet.h2!.fontSize, 27, reason: 'h2 基准 19 + 8');
      expect(sheet.h2!.height! * 27, 36, reason: 'h2 行高 28 + 8');
      expect(sheet.h3!.fontSize, 26, reason: 'h3 基准 18 + 8');
      expect(sheet.h3!.height! * 26, 34, reason: 'h3 行高 26 + 8');
      expect(sheet.h4!.fontSize, 22, reason: 'h4 字号就是正文设置值（:86）');
      expect(sheet.h5!.fontSize, 22, reason: 'h5 复用 base-strong（:100）');
      expect(sheet.h6!.fontSize, 22, reason: 'h6 复用 base-strong（:100）');
    });

    testWidgets('text_size 10：正文与标题同步缩小（差量不是 0 也不是负数错乱）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(_min, ChatRowView(row: _assistant('正文'))));
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.p!.fontSize, 10);
      expect(sheet.h1!.fontSize, 17, reason: 'h1 21 - 4');
      expect(sheet.p!.height! * sheet.p!.fontSize!, 20, reason: '24 - 4');
    });

    testWidgets('出厂字号下与原版默认值逐档一致（21/19/18/14、24 行高）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(_factory, ChatRowView(row: _assistant('正文'))));
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.p!.fontSize, 14);
      expect(sheet.h1!.fontSize, 21);
      expect(sheet.h2!.fontSize, 19);
      expect(sheet.h3!.fontSize, 18);
      expect(sheet.h4!.fontSize, 14);
    });
  });

  group('次级轴：表格与行内代码（:121/:128/:163）', () {
    // 原版 secondary = min(size-1, max(13, size-2))：14→13、22→20、10→9。
    testWidgets('text_size 22：表格走 secondary=20、行高 22+7=29', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: _assistant('|a|b|'))));
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.tableHead!.fontSize, 20, reason: 'secondary(22) = 20');
      expect(sheet.tableBody!.fontSize, 20);
      expect(sheet.tableHead!.height! * 20, closeTo(29, 1e-9),
          reason: '表格行高 calc(22px + secondary-delta) = 22 + 7');
      expect(sheet.tableBody!.height! * 20, closeTo(29, 1e-9));
    });

    testWidgets('text_size 22：行内代码走代码轴（代码 11 不变时仍 12/19）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: _assistant('正文'))));
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.code!.fontSize, 12, reason: '行内代码 = 代码块 11 + 1，与正文字号无关');
      expect(sheet.code!.height! * 12, closeTo(19, 1e-9));
    });

    testWidgets('text_size 22 且 code 16：行内代码 17/24（代码轴独立于正文轴）',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(const FontScale(textSize: 22, codeSize: 16),
            ChatRowView(row: _assistant('正文'))),
      );
      await tester.pump();
      final MarkdownStyleSheet sheet = _mdSheet(tester);
      expect(sheet.code!.fontSize, 17, reason: '代码块 16 + 1');
      expect(sheet.code!.height! * 17, closeTo(24, 1e-9),
          reason: '行高 calc(19px + code-delta 5) = 24');
    });
  });

  group('用户气泡（与 GoalCommandInputView 同口径：14/22 + delta）', () {
    ChatRow userRow() => ChatRow(
          id: 'u:1',
          kind: ChatRowKind.user,
          text: '用户消息',
          turnId: 't1',
        );

    testWidgets('text_size 22：气泡字号 22、行高 22+8=30', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: userRow())));
      await tester.pump();
      final SelectableText t = tester.widget<SelectableText>(find.byType(SelectableText));
      final TextStyle s = t.style!;
      expect(s.fontSize, 22);
      expect(s.height! * 22, closeTo(30, 1e-9), reason: '气泡行高基准 22（不是 24）+ 8');
    });

    testWidgets('出厂字号：气泡 14/22', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_factory, ChatRowView(row: userRow())));
      await tester.pump();
      final SelectableText t = tester.widget<SelectableText>(find.byType(SelectableText));
      expect(t.style!.fontSize, 14);
      expect(t.style!.height! * 14, closeTo(22, 1e-9));
    });
  });

  group('工具行（ToolRow.module.css:41-42/54-55/108-109/122-123）', () {
    Widget tool(FontScale f) => _host(
          f,
          ToolRowView(
            pal: DshPalette.byBrightness(Brightness.light),
            name: 'pwsh',
            args: '{"command":"ls"}',
          ),
        );

    testWidgets('text_size 22：标题与摘要字号 = secondary 20、行高 24+8=32',
        (WidgetTester tester) async {
      await tester.pumpWidget(tool(_max));
      await tester.pump();
      final TextStyle title = _styleOf(tester, '执行命令');
      expect(title.fontSize, 20, reason: '工具行标题走次级轴（ToolRow:1-7 注释）');
      expect(title.height! * 20, closeTo(32, 1e-9),
          reason: '行高 calc(24px + content-delta) = 32');
      // 摘要行同一档。
      final TextStyle summary = _styleOf(tester, '{"command":"ls"}');
      expect(summary.fontSize, 20);
      expect(summary.height! * 20, closeTo(32, 1e-9));
    });

    testWidgets('text_size 10：工具行字号 = secondary 9、行高 20', (WidgetTester tester) async {
      await tester.pumpWidget(tool(_min));
      await tester.pump();
      final TextStyle title = _styleOf(tester, '执行命令');
      expect(title.fontSize, 9, reason: 'secondary(10) = 9');
      expect(title.height! * 9, closeTo(20, 1e-9), reason: '24 - 4');
    });

    testWidgets('出厂字号：工具行 13/24（与改造前一致，不跳字号）',
        (WidgetTester tester) async {
      await tester.pumpWidget(tool(_factory));
      await tester.pump();
      final TextStyle title = _styleOf(tester, '执行命令');
      expect(title.fontSize, 13);
      expect(title.height! * 13, closeTo(24, 1e-9));
    });
  });

  group('运行状态行（ChatView.module.css:226-227）', () {
    Finder runningText() => find.textContaining('深度求索中');

    testWidgets('text_size 22：字号 = 22-2 = 20、行高 22+8=30', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        _max,
        RunningStatus(startTime: DateTime.now()),
      ));
      await tester.pump();
      final Text t = tester.widget<Text>(runningText());
      expect(t.style!.fontSize, 20, reason: '原版 calc(size - 2px)，size 是用户设置值');
      expect(t.style!.height! * 20, closeTo(30, 1e-9), reason: 'calc(22px + delta)');
    });

    testWidgets('出厂字号：12/22（与原版 size−2 的默认档一致）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        _factory,
        RunningStatus(startTime: DateTime.now()),
      ));
      await tester.pump();
      final Text t = tester.widget<Text>(runningText());
      expect(t.style!.fontSize, 12);
      expect(t.style!.height! * 12, closeTo(22, 1e-9));
    });

    testWidgets('text_size 10：字号 = 8、行高 18（区间下界也不塌）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(_min, RunningStatus(startTime: DateTime.now())));
      await tester.pump();
      final Text t = tester.widget<Text>(runningText());
      expect(t.style!.fontSize, 8);
      expect(t.style!.height! * 8, closeTo(18, 1e-9), reason: '22 - 4');
    });
  });

  group('chat_page 的 _rowCache 不得吞掉字号变化', () {
    // chat_page.dart:1392 的 _rowCache 在「同一个 ChatRow 引用 + 同一个 tail 标记」时
    // 直接复用上次构建的 widget 实例（`identical(cached.$1, row)`）。
    // 字号变化时 row 对象没变，所以这里必须靠 InheritedWidget 的依赖重建
    // 穿透缓存 —— 否则用户改字号后历史消息纹丝不动。
    testWidgets('父传同一个 widget 实例，metrics 变了字号仍要跟着变',
        (WidgetTester tester) async {
      final ValueNotifier<FontScale> fonts =
          ValueNotifier<FontScale>(FontScale.defaults);
      addTearDown(fonts.dispose);
      // 复刻缓存：真正只构造一次 ChatRowView，之后一直复用同一实例。
      final ChatRow row = _assistant('正文');
      final Widget cachedChild = ChatRowView(row: row);

      await tester.pumpWidget(
        ValueListenableBuilder<FontScale>(
          valueListenable: fonts,
          builder: (BuildContext context, FontScale value, Widget? _) => MaterialApp(
            theme: buildDshTheme(Brightness.light),
            home: Scaffold(
              body: ChatMetricsScope(
                metrics: ChatMetrics.forWidth(1200, fonts: value),
                child: SizedBox(width: 720, child: cachedChild),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(_mdSheet(tester).p!.fontSize, 14);

      fonts.value = _max;
      await tester.pump();
      expect(_mdSheet(tester).p!.fontSize, 22,
          reason: '同一 widget 实例下，字号也必须穿透 _rowCache 生效');
    });
  });

  group('思考块（ReasoningRow:8/44-51/73-76 + compact Markdown 次级轴）', () {
    ChatRow reasoning() => ChatRow(
          id: 'r:1',
          kind: ChatRowKind.reasoning,
          reasoning: '第一段落首行\n正文\n\n第二段',
          turnId: 't1',
        );

    testWidgets('text_size 22：折叠摘要走次级轴 20/27', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: reasoning())));
      await tester.pump();
      // 折叠态右侧摘要取「已结束的块的第一行」（原版 firstLine），
      // 这里就是「第一段落首行」；标题「思考」也是 Text，所以按内容挑。
      final Text summary = tester
          .widgetList<Text>(find.byType(Text))
          .firstWhere((Text t) => t.data != null && t.data!.contains('第一段落首行'));
      expect(summary.style!.fontSize, 20, reason: 'secondary(22) = 20');
      expect(summary.style!.height! * 20, closeTo(27, 1e-9),
          reason: 'ReasoningRow:49 calc(20px + secondary-delta) = 20 + 7');
    });

    testWidgets('text_size 22：标题「思考」走 secondary 字号 + 正文 24 行高',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: reasoning())));
      await tester.pump();
      final TextStyle title = _styleOf(tester, '思考');
      expect(title.fontSize, 20, reason: 'DisclosureRow 的 .title 走次级轴');
      expect(title.height! * 20, closeTo(32, 1e-9),
          reason: '行高却是正文轴的 24 + 8（DisclosureRow .title 原文如此）');
    });

    testWidgets('展开后思考正文走次级轴 20/27，缩进 22+8=30', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_max, ChatRowView(row: reasoning())));
      await tester.pump();
      await tester.tap(find.text('思考'));
      await tester.pump(const Duration(milliseconds: 400));
      final SelectableText body = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .firstWhere((SelectableText t) => (t.data ?? '').contains('第一段落首行'));
      expect(body.style!.fontSize, 20);
      expect(body.style!.height! * 20, closeTo(27, 1e-9));
      // 缩进：thinkBody 的 calc(22px + delta)。找到包住它的 Padding。
      final Iterable<Padding> pads = tester.widgetList<Padding>(find.byType(Padding));
      expect(
        pads.any((Padding p) =>
            p.padding is EdgeInsets &&
            ((p.padding as EdgeInsets).left - 30).abs() < 1e-9),
        isTrue,
        reason: 'thinkBody 左缩进应为 calc(22px + content-delta) = 30',
      );
    });
  });
}
