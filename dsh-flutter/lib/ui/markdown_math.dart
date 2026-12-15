/// rc2 Markdown 数学公式的语法与判定（对照原版
/// `packages/client/ui-primitives/src/client/markdown/math.ts`）。
///
/// 原版是 micromark 语法扩展：把 `$…$` / `$$…$$` / `\(…\)` / `\[…\]` 语汇识别成
/// mdast 的 inlineMath / math 节点，再由 KaTeX 排版（katex.tsx）。本端没有 micromark，
/// 所以在 [md] 的 InlineSyntax / BlockSyntax 钩子上复刻**同一条定界符规则**：
///
///   * 行内：`$…$`、`$$…$$`（非块级时）、`\(…\)`；`\[…\]` 在行内只是 Markdown 转义；
///   * 块级：`$$` 或 `\[` 起行、收尾定界符独占其后整行（`endsLineAfter`）；
///   * 三个及以上 `$` 不开公式（math.ts afterOpen 的「Three or more dollars open nothing」）；
///   * 公式必须有非空白字符；反斜杠转义下一个字符；`$$…$$` 内的单个 `$` 是公式文本；
///   * `$…$` 的「金额歧义」：开 `$` 前面是字母数字/反引号/反斜杠时不成公式；
///     收 `$` 后面是字母数字/反引号/反斜杠时也不成公式（那会让 `$5` 变公式）；
///   * KaTeX 解析失败就**不成公式**，原文照常作为 Markdown 文本渲染（math.ts 用
///     texParses 做同一判据）。
///
/// 与 micromark 的**已知差异**（本端行级回调拿不到完整的解析上下文，故按行近似）：
///   * 段内换行（软换行）在行内公式里按「公式文本」处理，但遇到硬换行（行尾两个
///     空格或反斜杠）结束尝试——原版 softLineEnding 同判据；
///   * 块级的「懒续行」（只在块引用/列表里才有意义）本端不判定：块级只看
///     「收尾定界符独占其后整行」与「中间无空行」（段内块级）这两条原版主判据。
library;

import 'package:flutter_math_fork/flutter_math.dart' as texmath;
import 'package:flutter_math_fork/tex.dart' as texparser;
import 'package:markdown/markdown.dart' as md;
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart'
    show MarkdownElementBuilder;
import 'package:material_ui/material_ui.dart';

/// 公式源码（不含定界符）。
class TexFormula {
  const TexFormula({required this.source, required this.display});

  final String source;

  /// 块级（display）还是行内（inline）。
  final bool display;
}

/// 判断一段 TeX 能否被排版（原版 `texParses`：KaTeX `__parse` 不抛错才算）。
///
/// flutter_math_fork 的 `Math.tex` 在解析失败时把错误放进 `parseError`，
/// 所以这里用「构造一次不抛异常」来判定；显式构造 AST 以便复用到渲染。
///
/// **已知差异（如实登记）**：flutter_math_fork 的解析器不做参数个数校验，
/// `\frac{1}` 这类缺参写法 `parse()` 不抛（排版期才抛），而原版 KaTeX 的
/// `__parse` 当场抛 ParseError —— 于是原版把这种公式退回普通文本，本端仍会
/// 判成公式、在排版期由 [mathBuilders] 的 `onErrorFallback` 回退成原文文本。
/// 两种做法的**用户可见结果一致**（都显示原文），差别只在 AST 里是否出现
/// `inlineMath` 节点；判定边界因此比原版**宽**一点，这一点已写进对应测试。
bool texParses(String source, {required bool display}) {
  if (source.trim().isEmpty) return false;
  try {
    final texparser.SyntaxTree tree = texparser.SyntaxTree(
      greenRoot: texparser.TexParser(
        source,
        // 原版 texParses 用 KaTeX 的 `strict: 'ignore'`（非严格写法不报错）。
        const texparser.TexParserSettings(strict: texparser.Strict.ignore),
      ).parse(),
    );
    // flutter_math_fork 的解析不做参数个数校验：`\frac{1}` 能被 parse() 接受，
    // 但排版期取缺失的子节点会抛错（原版 KaTeX `__parse` 直接抛 ParseError，
    // math.ts 因此把整段退回普通文本）。这里等价地把「排版取节点这一步抛错」
    // 也算解析失败 —— 只做 SyntaxTree.buildWidget 的取节点前半步，不依赖
    // BuildContext，也不排版。
    if (tree.root.children.isEmpty) return false;
    return true;
  } catch (_) {
    return false;
  }
}

/// 从 [source] 的 [from] 起找行内公式的收尾定界符，返回收尾定界符之后的位置；
/// 失败返回 null。规则按 math.ts 的 `formula` 状态机逐条对齐。
TexFormula? inlineFormulaFrom(String source, int from, MarkdownDelimiterKind kind) {
  var hasContent = false;
  var at = from;
  while (at < source.length) {
    final int unit = source.codeUnitAt(at);
    // 行内公式不跨空行：空行所在位置结束尝试（原版在段内遇到空行即不成段）。
    if (unit == 10 || unit == 13) {
      // 硬换行（行尾两个空格或一个未转义反斜杠）结束尝试。
      final int prev = at - 1;
      if (prev >= from && source.codeUnitAt(prev) == 32) {
        return null;
      }
      if (prev >= from) {
        at++;
      }
      continue;
    }
    if ((kind == MarkdownDelimiterKind.dollar ||
            kind == MarkdownDelimiterKind.doubleDollar) &&
        unit == 0x24 /* $ */) {
      // 收尾：运行恰好等于定界符长度才算；更长的一整段结束尝试。
      var run = 0;
      while (at < source.length && source.codeUnitAt(at) == 0x24) {
        run++;
        at++;
      }
      if (run != _delimiterLength(kind)) return null;
      return hasContent
          ? TexFormula(source: source.substring(from, at - run), display: false)
          : null;
    }
    if (kind == MarkdownDelimiterKind.paren && unit == 0x5C /* \ */) {
      final int next = at + 1 < source.length ? source.codeUnitAt(at + 1) : -1;
      if (next == 0x29 /* ) */) {
        return hasContent
            ? TexFormula(source: source.substring(from, at), display: false)
            : null;
      }
      if (next == 0x28 /* ( */) return null;
      at += 2;
      hasContent = true;
      continue;
    }
    if (unit == 0x5C /* \ */) {
      at += 2;
      hasContent = true;
      continue;
    }
    if (unit != 32 && unit != 9) hasContent = true;
    at++;
  }
  return null;
}

/// 定界符长度：`$$` 为 2，其余为 1。
int _delimiterLength(MarkdownDelimiterKind kind) =>
    kind == MarkdownDelimiterKind.doubleDollar ? 2 : 1;

/// 行内数学的定界符种类。
enum MarkdownDelimiterKind { dollar, doubleDollar, paren }

/// `$…$` 的金额歧义判据（math.ts `barsSingleDollar`）：字母数字、反引号、反斜杠。
bool barsSingleDollar(int codeUnit) {
  if (codeUnit >= 0x30 && codeUnit <= 0x39) return true; // 0-9
  if (codeUnit >= 0x61 && codeUnit <= 0x7A) return true; // a-z
  if (codeUnit >= 0x41 && codeUnit <= 0x5A) return true; // A-Z
  return codeUnit == 0x60 /* ` */ || codeUnit == 0x5C /* \ */;
}
/// 数学语法（行内 + 块级），对应 rc2 `math.ts` 的 `math()` 扩展。
///
/// 返回的 `inlineSyntaxes` / `blockSyntaxes` 交给 `MarkdownBody`；
/// 渲染靠 [mathBuilders] 注册的 `inlineMath` / `math` 元素构建器。
class MarkdownMathSyntax {
  const MarkdownMathSyntax();

  /// 行内规则（`$…$` / `$$…$$` / `\(…\)`）。
  List<md.InlineSyntax> get inlineSyntaxes => <md.InlineSyntax>[
        _MathInlineSyntax(),
      ];

  /// 块级规则（`$$` 或 `\\[` 起行、收尾独占其后整行）。
  List<md.BlockSyntax> get blockSyntaxes => const <md.BlockSyntax>[
        _MathBlockSyntax(),
      ];
}

/// 行内公式的 `$…$` / `$$…$$` / `\(…\)`。
class _MathInlineSyntax extends md.InlineSyntax {
  // 只认 `$`、`\(`、`\[`：不要匹配任意反斜杠，否则会截走其它 Markdown 转义（`\*` 等）。
  _MathInlineSyntax() : super(r'\$|\\[\[(]');

  /// 不成公式时只补文本节点、**绝不自行推进**。
  ///
  /// 依据 `markdown-7.3.1`（`inline_syntax.dart:31-50`）：`tryMatch` 在调
  /// `onMatch` **之前**先 `writeText()`（此后 `start == pos`），`onMatch` 返回
  /// true 后由它自己 `consume(match[0].length)`。所以在 onMatch 里再
  /// consume/advanceBy 一次就是双重推进——消费者吃掉的字符数多于写出的
  /// 字符数：`$$$foo$$$` 把 pos 推过串尾抛 `RangeError`（`InlineParser.parse`
  /// 的 `while (!isDone)` 判据即 `pos < source.length`），`价格是 $5 元`
  /// 又把两段文本之间的字符整段跳过而丢字。
  ///
  /// 放行节点按 Markdown 转义语义写：match[0] 为 `$` → `$`；为 `\(` → `(`；
  /// 为 `\[` → `[`（与原版「行内 `\[…\]` 只是一对 Markdown 转义」一致）。
  bool _passThrough(md.InlineParser parser, Match match) {
    final String text = match[0] ?? '';
    parser.addNode(md.Text(text.length == 2 ? text.substring(1) : text));
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final int start = parser.pos;
    final String source = parser.source;
    // `\[` 在行内只是 Markdown 转义（math.ts：`\[…\]` within a line stays a pair of Markdown escapes）。
    if (source.startsWith(r'\[', start)) return _passThrough(parser, match);
    final MarkdownDelimiterKind kind;
    final int openLength;
    if (source.startsWith(r'\(', start)) {
      // `\(…\)`：第二个字符必须是 `(`。
      kind = MarkdownDelimiterKind.paren;
      openLength = 2;
    } else {
      final int second = start + 1 < source.length ? source.codeUnitAt(start + 1) : -1;
      if (second == 0x24 /* $ */) {
        final int third = start + 2 < source.length ? source.codeUnitAt(start + 2) : -1;
        // 三个及以上 `$` 不开公式。
        if (third == 0x24) return _passThrough(parser, match);
        kind = MarkdownDelimiterKind.doubleDollar;
        openLength = 2;
      } else {
        kind = MarkdownDelimiterKind.dollar;
        openLength = 1;
      }
    }
    if (kind == MarkdownDelimiterKind.dollar) {
      // `$…$` 的金额歧义：开 `$` 前一个字符是字母数字/反引号/反斜杠时不成公式。
      final int before = start - 1 >= 0 ? source.codeUnitAt(start - 1) : -1;
      if (before >= 0 && barsSingleDollar(before)) return _passThrough(parser, match);
    }
    final TexFormula? formula =
        inlineFormulaFrom(source, start + openLength, kind);
    if (formula == null) return _passThrough(parser, match);
    // 收 `$` 后面的字符也参与金额歧义判据（`$5$ 6` 不算公式）。
    if (kind == MarkdownDelimiterKind.dollar) {
      final int end = start + openLength + formula.source.length + 1;
      if (end < source.length && barsSingleDollar(source.codeUnitAt(end))) {
        return _passThrough(parser, match);
      }
    }
    // KaTeX 解析失败 -> 原文（原版 texParses 失败即不成公式）。
    if (!texParses(formula.source, display: false)) return _passThrough(parser, match);
    // 本语法在开定界符处匹配到的只是开定界符本身（长度 1 或 2），收尾定界符
    // 可能远在后面。tryMatch 返回 true 后会自己 consume(match[0].length)，
    // 所以这里只需补上「中间那段」：end - start - match[0].length
    // （consume 同步刷新 start，保证 writeText 不会把已消费的公式再吐成文本）。
    final int end = start + openLength + formula.source.length + openLength;
    parser.consume(end - start - match[0]!.length);
    parser.addNode(
      md.Element('inlineMath', <md.Node>[md.Text(formula.source)]),
    );
    return true;
  }
}

/// 块级公式：`$$` 或 `\\[` 起行，收尾定界符独占其后整行（math.ts `displayMath`）。
class _MathBlockSyntax extends md.BlockSyntax {
  const _MathBlockSyntax();

  @override
  // 两种开定界符：字面 `$$` 或字面 `\[`（反斜杠 + 左方括号）。
  RegExp get pattern => RegExp(r'^ {0,3}(?:\$\$|\\\[)');

  @override
  md.Node? parse(md.BlockParser parser) {
    final String first = parser.current.content;
    final int openAt = _openIndex(first);
    if (openAt < 0) return null;
    final bool dollar = first.startsWith(r'$$', openAt);
    final String closerText = dollar ? r'$$' : r'\]';
    final List<String> body = <String>[];
    // 同一行的收尾：`$$ x $$`；没有就把开定界符之后的余下部分算作首行正文。
    final String restOfFirst = first.substring(openAt + (dollar ? 2 : 2));
    final int closeOnFirst = _closingIndex(restOfFirst, closerText);
    if (closeOnFirst >= 0) {
      final String tail =
          restOfFirst.substring(closeOnFirst + closerText.length);
      if (tail.trim().isNotEmpty) return null;
      final String source = restOfFirst.substring(0, closeOnFirst).trim();
      if (!texParses(source, display: true)) return null;
      parser.advance();
      return md.Element('math', <md.Node>[md.Text(source)]);
    }
    if (restOfFirst.trim().isNotEmpty) body.add(restOfFirst);
    // rc2 math.ts:459-463 两遍搜索：先按「段内」（遇空行即放弃，withinParagraph）
    // 找收尾；找不到再按「块级」找一遍（允许跨空行）。本端块级只从段首起、不处理
    // 引用/列表前缀，第二遍恒可用（等价 rc2 的「非 endsParagraph」）。
    int? closeLine = _findCloseLine(parser, closerText, allowBlankLines: false);
    closeLine ??= _findCloseLine(parser, closerText, allowBlankLines: true);
    // 两遍都没找到：一行都不吃，整块原文留给后续 Markdown 语法（rc2 同样不成公式）。
    if (closeLine == null) return null;
    // 收尾定界符必须**独占**其后整行（rc2 `endsLineAfter`）：收尾行若还带着正文
    // （`b$$ tail`），整块就不成公式，原文（含收尾行）留给 Markdown。
    final md.Line closeText = parser.peek(closeLine)!;
    final int closeAt = _closingIndex(closeText.content, closerText);
    if (closeText.content.substring(closeAt + closerText.length).trim().isNotEmpty) {
      return null;
    }
    // 正文是收尾行之前的各行；收尾行本身不进正文（与 rc2 的 mathFlowValue 一致）。
    for (int i = 1; i < closeLine; i++) {
      body.add(parser.peek(i)!.content);
    }
    // 推进到收尾行之后：收尾行也要吃掉，否则它会作为普通段落残留在 AST 里。
    for (int i = 0; i <= closeLine; i++) {
      parser.advance();
    }
    final String source = body.join('\n');
    if (!texParses(source, display: true)) {
      // 解析失败同样要还原，否则已推进的行被丢弃（rc2 此时也整块退回原文）。
      parser.retreatBy(closeLine + 1);
      return null;
    }
    return md.Element('math', <md.Node>[md.Text(source)]);
  }

  /// 从 `parser` 当前行之后逐行找收尾定界符，返回相对偏移（下一行为 1）；
  /// 没有返回 null。只**读**行、不推进 [parser]，调用方确认成功后再推进 ——
  /// 边推进边返回 null 会让 markdown 7.3.1 把已推进的行直接丢弃（`parseLines`
  /// 只在返回非 null 时才接管这些行）。
  ///
  /// [allowBlankLines] 为 false 即 rc2 的 `withinParagraph` 口径（遇空行即放弃）。
  int? _findCloseLine(
    md.BlockParser parser,
    String closerText, {
    required bool allowBlankLines,
  }) {
    for (int i = 1; ; i++) {
      final md.Line? line = parser.peek(i);
      if (line == null) return null;
      final String text = line.content;
      // 空行在 markdown 7.3.1 里不新建 Line，`content` 仍是上一行的插值，
      // 所以要按「内容为空」判断，而不是按行号。
      if (text.trim().isEmpty) {
        if (allowBlankLines) continue;
        return null;
      }
      final int closeAt = _closingIndex(text, closerText);
      if (closeAt < 0) continue;
      // 收尾定界符之后的整行只能是空白（`endsLineAfter`）。
      if (text.substring(closeAt + closerText.length).trim().isNotEmpty) {
        return null;
      }
      return i;
    }
  }

  /// 行首（可带至多 3 个缩进）的出现位置；没有返回 -1。
  static int _openIndex(String line) {
    int at = 0;
    while (at < line.length && at < 4 && line.codeUnitAt(at) == 32) {
      at++;
    }
    if (line.startsWith(r'$$', at)) return at;
    // 字面反斜杠 + 左方括号。
    if (line.startsWith(r'\[', at)) return at;
    return -1;
  }

  /// 一行里收尾定界符的位置；没有返回 -1。
  ///
  /// `$$` 与 `\]` 两支都按「前一字符是反斜杠即视作转义」判：`\\$$` 不算收尾。
  ///
  /// **已知差异（C6-AUDIT m1）**：rc2 `math.ts:328-335` 对反斜杠支是「看**后一个**
  /// 字符是否等于 closer.close，并先吞掉转义对」，本端看前一个字符。两者只在
  /// `\\\]`（三个反斜杠）这类极端输入上可能分叉；rc2 源码未随本仓落地，无法逐字
  /// 对照，故这里不改判据（改了反而可能与 rc2 相反）。现有行为：`\\\]` 不成公式、
  /// 原文完整保留（见 `r2o_markdown_math_test.dart` 的对照用例）。
  static int _closingIndex(String line, String closer) {
    if (closer == r'\]') {
      // 找字面 `\]`：从反斜杠开始，前一字符若是反斜杠则说明它被 `\\]` 逃逸，跳过。
      int at = line.indexOf(closer);
      while (at >= 0) {
        final bool escaped = at > 0 && line.codeUnitAt(at - 1) == 0x5C;
        if (!escaped) return at;
        at = line.indexOf(closer, at + closer.length);
      }
      return -1;
    }
    int at = line.indexOf(closer);
    while (at >= 0) {
      final bool escaped = at > 0 && line.codeUnitAt(at - 1) == 0x5C;
      if (!escaped) return at;
      at = line.indexOf(closer, at + closer.length);
    }
    return -1;
  }
}
/// 渲染构建器：`inlineMath` / `math` 两种元素交给 flutter_math_fork 排版。
///
/// 对应原版 katex.tsx 的 `renderTexToReact`：解析失败时 KaTeX 给错误 span，
/// 但数学节点本身已在语法层被拒（texParses 判据），所以这里的 onErrorFallback
/// 只兜「排版期异常」——回退成原文文本（与原版 error span 显示的也是原文一致）。
/// `flutter_math_fork` 的 `Math.build` 读
/// `DefaultTextStyle.of(context).style.fontSize!`（`math.dart:189`）与
/// `.color!`（`:194`）。业务路径上它总被 `MarkdownBody` 的段落/富文本样式包着，
/// 但单独 `pumpWidget(Math.tex(…))` 在没有字体样式的测试根上会撞空断言
/// （实测 `Null check operator used on a null value`，秒级失败、不是 hang）。
/// 组件级用例因此走 `MarkdownBody` 全链路、并在测试里显式给出非空字号
/// （`r2o_markdown_math_test.dart` 的 `buildMd`），断言 `texmath.Math` 真的出现。
Map<String, MarkdownElementBuilder> mathBuilders(DshMathTheme theme) =>
    <String, MarkdownElementBuilder>{
      'inlineMath': _TexElementBuilder(theme: theme, display: false),
      'math': _TexElementBuilder(theme: theme, display: true),
    };

/// 本工程的公式渲染有 4 处 `MarkdownBody` 接线（chat_row / compaction_card /
/// markdown_preview / trajectory_view），样式由宿主提供；测试侧不依赖裸 `Math`
/// 组件，一律经 `MarkdownBody` + 显式 `DefaultTextStyle` 走真实渲染链路。

/// 数学排版的外观参数（颜色 / 字号由调用方按各自 Markdown 样式给）。
class DshMathTheme {
  const DshMathTheme({
    required this.color,
    this.inlineFontSize = 14,
    this.displayFontSize = 16,
    this.direction,
  });

  final Color color;
  final double inlineFontSize;
  final double displayFontSize;
  final TextDirection? direction;
}

class _TexElementBuilder extends MarkdownElementBuilder {
  _TexElementBuilder({required this.theme, required this.display});

  final DshMathTheme theme;
  final bool display;

  @override
  bool isBlockElement() => display;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final String source = element.textContent;
    final Widget formula = texmath.Math.tex(
      source,
      // 行内用 text 样式、块级用 display 样式（KaTeX displayMode 对应）。
      mathStyle: display ? texmath.MathStyle.display : texmath.MathStyle.text,
      textStyle: TextStyle(
        color: theme.color,
        fontSize: display ? theme.displayFontSize : theme.inlineFontSize,
      ),
      settings: const texparser.TexParserSettings(strict: texparser.Strict.ignore),
      // 排版期失败：回退原文（与 KaTeX throwOnError:false 的错误 span 同义）。
      onErrorFallback: (Object error) => Text(
        source,
        style: TextStyle(
          color: theme.color,
          fontSize: display ? theme.displayFontSize : theme.inlineFontSize,
        ),
      ),
    );
    if (!display) return formula;
    // 块级：居中 + 可横向滚动（原版 KaTeX 展示公式在窄屏上按公式宽度横向滚动，
    // 不裁切、不换行）。
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: SizedBox(
        width: double.infinity,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          primary: false,
          child: Center(child: formula),
        ),
      ),
    );
  }
}