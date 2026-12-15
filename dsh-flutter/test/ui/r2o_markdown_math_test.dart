import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/markdown_math.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_math_fork/flutter_math.dart' as texmath;
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

// 块级用例必须拼字面定界符（`$` 在非 raw 字面量里会被当成插值），
// 所以这些行刻意用字符串拼接而不是相邻字面量。
// ignore_for_file: prefer_adjacent_string_concatenation -- 见上。

/// 递归收集某 tag 的 Element（inlineMath 在 <p> 内部，不能在顶层找）。
List<md.Element> elementsOf(List<md.Node> nodes, String tag) {
  final List<md.Element> out = <md.Element>[];
  for (final md.Node n in nodes) {
    if (n is md.Element) {
      if (n.tag == tag) out.add(n);
      final List<md.Node>? kids = n.children;
      if (kids != null) out.addAll(elementsOf(kids, tag));
    }
  }
  return out;
}

/// 与生产接线相同的语法表。
List<md.Node> parseWithMath(String source) => md.Document(
      extensionSet: md.ExtensionSet.gitHubFlavored,
      inlineSyntaxes: const MarkdownMathSyntax().inlineSyntaxes,
      blockSyntaxes: const MarkdownMathSyntax().blockSyntaxes,
    ).parse(source);

/// AST 里所有文本串接起来（含 inlineMath 内容），用于断言「原文完整保留」。
String plainText(List<md.Node> nodes) {
  final StringBuffer out = StringBuffer();
  for (final md.Node n in nodes) {
    if (n is md.Text) {
      out.write(n.text);
    } else if (n is md.Element) {
      final List<md.Node>? kids = n.children;
      if (kids != null) out.write(plainText(kids));
    }
  }
  return out.toString();
}

Widget host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(body: SingleChildScrollView(child: child)),
    );

void main() {
  group('行内公式（math.ts tokenizeDollarText / tokenizeParenthesisText）', () {
    test(r'$x+1$ 识别为 inlineMath', () {
      final List<md.Element> math = elementsOf(parseWithMath(r'面积是 $x+1$ 平方'), 'inlineMath');
      expect(math, hasLength(1));
      expect(math.single.textContent, 'x+1');
    });

    test(r'金额 $5 不成公式（开 $ 前是数字），且原文完整保留', () {
      const String src = r'价格是 $5 元';
      final List<md.Node> ast = parseWithMath(src);
      expect(elementsOf(ast, 'inlineMath'), isEmpty);
      // 放行路径不得丢字（旧实现 addNode + consume 与 tryMatch 的 consume 双重推进）。
      expect(plainText(ast), src);
    });

    test(r'costs $5 and $6 today 不成公式且原文完整', () {
      const String src = r'costs $5 and $6 today';
      final List<md.Node> ast = parseWithMath(src);
      expect(elementsOf(ast, 'inlineMath'), isEmpty);
      expect(plainText(ast), src);
    });

    test(r'$5 or 10$. 仍按 rc2 歧义成公式', () {
      // 原版已知歧义（math.ts 的金额判据只拦「紧邻字母数字」）：收尾 `$` 后是 `.`，
      // 不在 barsSingleDollar 之列，所以确实成公式，与原版行为一致，不是缺失。
      final List<md.Element> math = elementsOf(parseWithMath(r'$5 or 10$.'), 'inlineMath');
      expect(math, hasLength(1));
      expect(math.single.textContent, '5 or 10');
    });

    test(r'(x+1) 是行内公式', () {
      final List<md.Element> math = elementsOf(parseWithMath(r'a \(x+1\) b'), 'inlineMath');
      expect(math, hasLength(1));
      expect(math.single.textContent, 'x+1');
    });

    test(r'$$$foo$$$ 不抛异常、不成公式、原文保留', () {
      // 三个及以上 `$` 不开公式（math.ts afterOpen）。放行路径此前会双重推进把
      // pos 推过串尾而抛 RangeError；现在 _passThrough 只 addNode，由 tryMatch
      // 自己 consume，不再越界。
      const String src = r'$$$foo$$$';
      final List<md.Node> ast = parseWithMath(src);
      expect(elementsOf(ast, 'inlineMath'), isEmpty);
      expect(plainText(ast), src);
      // 两端各两个美元的写法不受影响（段内按行内公式）。
      expect(elementsOf(parseWithMath(r'$$a$$ 与 $$b$$'), 'inlineMath'), hasLength(2));
    });

    test(r'$$…$$ 段内是按行内公式', () {
      final List<md.Element> math = elementsOf(parseWithMath(r'前 $$x^2$$ 后'), 'inlineMath');
      expect(math, hasLength(1));
      expect(math.single.textContent, 'x^2');
    });

    test(r'$$ x $$ 独占一行成块级 math，内容为 x', () {
      // rc2 `sameLineDollarMathFlow`：`$$` 起行、收尾 `$$` 独占其后整行，
      // `$$ x $$` 一行就是空开头定界符 + 正文 x + 收尾定界符，故成块级 math
      // （flow 优先级高于 text；对照 micromark-extension-math 的 `sequenceOpen`）。
      const String src = r'$$ x $$';
      final List<md.Element> blocks = elementsOf(parseWithMath(src), 'math');
      expect(blocks, hasLength(1));
      expect(blocks.single.textContent.trim(), 'x');
      expect(elementsOf(parseWithMath(src), 'inlineMath'), isEmpty);
    });

    test('公式里必须有非空白字符', () {
      expect(elementsOf(parseWithMath(r'空 \(  \) 公式'), 'inlineMath'), isEmpty);
    });

    test('解析失败时不成为公式（回退原文）', () {
      // \frac 缺第二个参数：texParses 判失败 -> 原文（实测 flutter_math_fork
      // parse() 在缺参时抛错，与原版 KaTeX __parse 同判据）。
      expect(texParses(r'\frac{1}', display: false), isFalse);
      expect(texParses(r'\frac{1}{2}', display: false), isTrue);
      expect(texParses(r'x^2', display: false), isTrue);
      // 未闭合环境同样是失败。
      expect(texParses(r'\begin{matrix}', display: true), isFalse);
      // 全空白的正文在语法层就被「必须有非空白字符」拦掉，这里再兜一层。
      expect(texParses('   ', display: false), isFalse);
      expect(elementsOf(parseWithMath(r'坏的 $\frac{1}$ 公式'), 'inlineMath'), isEmpty);
    });

    test(r'未收尾的 \( 不成公式，放行文本是 (', () {
      // 放行节点按 Markdown 转义语义写：`\(` → `(`。
      final List<md.Node> ast = parseWithMath(r'前 \( 后');
      expect(elementsOf(ast, 'inlineMath'), isEmpty);
      expect(plainText(ast), '前 ( 后');
    });

    test(r'行内 \[…\] 只是 Markdown 转义，不是数学', () {
      final List<md.Node> ast = parseWithMath(r'行内 \[x\] 不是块');
      expect(elementsOf(ast, 'math'), isEmpty);
      expect(elementsOf(ast, 'inlineMath'), isEmpty);
      // 行内 `\[` / `\]` 各是一对 Markdown 转义，文本得 `[x]`。
      expect(plainText(ast), '行内 [x] 不是块');
    });

    test(r'其它反斜杠转义不被公式语法截走', () {
      // pattern 收窄为 `$` / `\(` / `\[` 后，`\*` 仍走 markdown 的 EscapeSyntax。
      final List<md.Node> ast = parseWithMath(r'乘 \* 号');
      expect(elementsOf(ast, 'inlineMath'), isEmpty);
      expect(plainText(ast), '乘 * 号');
    });
  });

  group('块级公式（math.ts displayMath）', () {
    test(r'$$ 单独成行成块', () {
      final List<md.Element> blocks =
          elementsOf(parseWithMath('前\n\n${r'$$'}\nx^2\n${r'$$'}\n\n后'), 'math');
      expect(blocks, hasLength(1));
      expect(blocks.single.textContent.trim(), 'x^2');
    });

    test(r'\[ … \] 块级', () {
      // 用变量拼，避免 lint 的相邻字面量规则。
      final String lineSep = '\n\n';
      final String inSep = '\nx\n';
      // ignore: prefer_interpolation_to_compose_strings -- 含字面反斜杠，拼接比插值清楚。
      final String bracketBlock = '先' + lineSep + r'\[' + inSep + r'\]' + lineSep + '后';
      final List<md.Element> blocks =
          elementsOf(parseWithMath(bracketBlock), 'math');
      expect(blocks, hasLength(1));
      expect(blocks.single.textContent.trim(), 'x');
    });

    test('没有收尾定界符时回落为普通文本', () {
      expect(elementsOf(parseWithMath(r'$$ open only'), 'math'), isEmpty);
      // 整块原文必须完整保留（放行路径不得吞行，见 _MathBlockSyntax.parse）。
      expect(plainText(parseWithMath(r'$$ open only')), r'$$ open only');
    });

    // M1（C6-AUDIT）：rc2 math.ts:459-463 先按「段内」（遇空行即放弃）找收尾，
    // 找不到再按「块级」找一遍（允许跨空行）。三条分别对应 rc2 spec:35 / :62 / :61。
    test(r'$$ 块级允许中间空行（rc2 spec:35）', () {
      const String src = r'$$' + '\n' + 'A' + '\n' + '\n' + '\n' + 'B' + '\n' + r'$$';
      final List<md.Element> blocks = elementsOf(parseWithMath(src), 'math');
      expect(blocks, hasLength(1));
      expect(blocks.single.textContent, 'A\n\n\nB');
      // 跨空行的块级公式吃掉收尾行，不留定界符残段。
      expect(elementsOf(parseWithMath(src), 'inlineMath'), isEmpty);
    });

    test(r'收尾行带尾巴（$$A…B$$ tail）不成块（rc2 spec:62）', () {
      const String src = r'$$A' + '\n' + '\n' + r'B$$ tail';
      expect(elementsOf(parseWithMath(src), 'math'), isEmpty);
      expect(plainText(parseWithMath(src)).replaceAll('\n', ''), r'$$AB$$ tail');
    });

    test(r'硬换行（行尾两空格）+ 收尾带尾巴（$$A…B$$ tail）不成块（rc2 spec:61）', () {
      const String src = r'$$A  ' + '\n' + r'B$$ tail';
      expect(elementsOf(parseWithMath(src), 'math'), isEmpty);
      // 硬换行在段落里变成 <br>；去掉换行后原文完整（行尾两空格被 Markdown 吃掉）。
      expect(plainText(parseWithMath(src)).replaceAll('\n', ''), r'$$AB$$ tail');
    });

    test(r'\[ … \] 收尾被 \\ 转义时不成公式（对照，见 _closingIndex 已知差异）', () {
      // `\]` 前多一个反斜杠：按「前一字符是反斜杠即转义」的判据不算收尾。
      final String src = r'\[' + '\n' + 'x' + '\n' + r'\\\]';
      expect(elementsOf(parseWithMath(src), 'math'), isEmpty);
      // 不成公式时原文不得被吞（块级解析失败必须原样回落）。
      expect(plainText(parseWithMath(src)), contains('x'));
    });

    test(r'\[ … \] 块级也允许中间空行', () {
      final String src = r'\[' + '\n' + 'A' + '\n' + '\n' + '\n' + 'B' + '\n' + r'\]';
      final List<md.Element> blocks = elementsOf(parseWithMath(src), 'math');
      expect(blocks, hasLength(1));
      expect(blocks.single.textContent, 'A\n\n\nB');
    });
  });

  group('渲染（flutter_math_fork，原版 katex.tsx）', () {
    // flutter_math_fork 的 Math.build 读
    // DefaultTextStyle.of(context).style.fontSize!.，而测试根没有字体样式，
    // 裸 pumpWidget 会撞空断言；业务路径上它总被 MarkdownBody 的样式包着，
    // 这里显式给一个非空字号。
    Widget buildMd(String source) => DefaultTextStyle(
          style: const TextStyle(fontSize: 14, color: Color(0xFF000000)),
          child: MarkdownBody(
            data: source,
            inlineSyntaxes: const MarkdownMathSyntax().inlineSyntaxes,
            blockSyntaxes: const MarkdownMathSyntax().blockSyntaxes,
            builders: mathBuilders(
              const DshMathTheme(color: Colors.black, inlineFontSize: 14, displayFontSize: 16),
            ),
          ),
        );

    testWidgets('行内公式排版成 Math widget（不再显示定界符原文）', (WidgetTester tester) async {
      await tester.pumpWidget(host(buildMd(r'面积 $x^2$ 平方')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(texmath.Math), findsOneWidget);
      expect(find.textContaining(r'$x^2$'), findsNothing);
    });

    testWidgets('金额文本保持原文（不被排版成公式）', (WidgetTester tester) async {
      await tester.pumpWidget(host(buildMd(r'价格是 $5 元')));
      await tester.pumpAndSettle();
      // MarkdownBody 把段落渲染成 RichText，find.text 匹配不到片段，这里扫文本件。
      final String all = tester
          .widgetList<RichText>(find.byType(RichText))
          .map((RichText t) => t.text.toPlainText())
          .join('|');
      // 放行路径不再丢字：整段摘要里 `$5` 必须完整出现，且没有被排成公式。
      expect(all, contains(r'价格是 $5 元'));
      expect(find.byType(texmath.Math), findsNothing);
      expect(find.byType(MarkdownBody), findsOneWidget);
    });

    testWidgets('块级公式可渲染且不溢出（窄屏横向滚动）', (WidgetTester tester) async {
      await tester.pumpWidget(host(buildMd('${r'$$'}\n\\frac{a}{b} + x^2 + y^3\n${r'$$'}')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(texmath.Math), findsOneWidget);
    });
  });
}
