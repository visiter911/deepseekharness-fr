/// CSS 语法分析器（parser）。
///
/// 职责：
/// - 把 tokenizer 产出的 token 流解析成 AST：CssStyleSheet、CssRule、CssAtRule、CssKeyframes。
/// - 支持普通规则、逗号选择器列表（.a, .b { }）。
/// - 支持 @media / @container / @supports / @layer 包裹（记录为 CssAtRule，内部规则展开为
///   顶层 CssRule，每条规则带最近的 at-rule 包裹条件）。
/// - 支持 @keyframes：解析出名字、每一帧的选择器（含 from/to/百分比/逗号列表）
///   与声明块，存进 sheet.keyframes 供查询；逐帧求值在 lib/animation/keyframe.dart。
/// - 支持 @position-try：解析出候选名与块内声明，存进 sheet.positionTryRules，
///   由 css/anchor.dart 在 position-try-fallbacks 命中该名字时应用（不做层的求值）。
/// - 支持 CSS Nesting：.a { &:hover { } } 展开为 .a:hover，.a { .b { } } 展开为 .a .b，
///   嵌套 @media 也按父选择器展开。
/// - 收集 :root / html / body 上的自定义属性（--x）到 sheet.variables。
/// - 声明值保留源码原文（去掉首尾空白、去掉 !important 并单独标记），不做数值解析。
///
/// 本层不支持 / 不处理：
/// - float 丢弃：float / clear 等布局属性只作为字符串保留，本仓库不实现浮动布局。
/// - @keyframes 只解析不实现：本层不做补间、不产出动画状态（这类工作在
///   lib/animation），@keyframes 里的 CSS 变量也不在解析期展开。
/// - 不做媒体查询求值（留给媒体层），不做级联与继承（留给层叠层）。
/// - 不支持 @import 的加载语义（只记录地址）、@charset、@namespace。
/// - 不支持 @font-face / @page 等声明型 at-rule 的属性存储（只记录名字与前缀）。
/// - 不支持 layer 排序（@layer 只当作普通包裹记录）。
library;

import 'tokenizer.dart';
import 'selector.dart';

/// 一个 at-rule 的名字与前缀文本（不含块）。
class CssAtRule {
  const CssAtRule({required this.name, this.prelude = ''});

  /// 小写名字，不含 @，例如 media / container / keyframes。
  final String name;

  /// @ 名与块之间的原文，例如 (max-width: 767px) 或 model-row (max-width: 440px)。
  final String prelude;

  /// 是否为媒体查询包裹。
  bool get isMedia => name == 'media';

  /// 是否为容器查询包裹。
  bool get isContainer => name == 'container';

  @override
  String toString() => prelude.isEmpty ? '@$name' : '@$name $prelude';
}

/// @keyframes 中的一帧。
class CssKeyframeFrame {
  CssKeyframeFrame({required this.selector, required Map<String, String> declarations})
      : declarations = Map<String, String>.unmodifiable(declarations),
        offsets = parseKeyframeOffsets(selector);

  /// 帧选择器原文，例如 from / to / 50% / `80%, 100%`。
  final String selector;

  /// 该帧的声明（属性名 → CSS 文本，已去掉 !important）。
  final Map<String, String> declarations;

  /// 帧在时间轴上的位置集合（0..1，升序）。
  ///
  /// `from` = 0、`to` = 1、`50%` = 0.5；逗号列表（`80%, 100%`）会给出多个偏移，
  /// 本层只做解析，逐帧求值在 lib/animation/keyframe.dart。
  final List<double> offsets;

  @override
  String toString() => '$selector: $declarations';
}

/// 把关键帧选择器文本拆成 0..1 的偏移列表。
///
/// 支持 `from` / `to` / 百分比与逗号列表；无法解析的片段被跳过。
List<double> parseKeyframeOffsets(String selector) {
  final List<double> out = <double>[];
  for (final String raw in selector.split(',')) {
    final String text = raw.trim().toLowerCase();
    if (text.isEmpty) {
      continue;
    }
    if (text == 'from') {
      out.add(0);
      continue;
    }
    if (text == 'to') {
      out.add(1);
      continue;
    }
    if (text.endsWith('%')) {
      final double? value = double.tryParse(text.substring(0, text.length - 1));
      if (value != null) {
        out.add((value / 100).clamp(0.0, 1.0));
      }
    }
  }
  out.sort();
  return List<double>.unmodifiable(out);
}

/// 一个 @position-try 块：命名候选里会被覆盖到浮层样式上的声明。
///
/// 块内的声明与普通规则一样解析（属性名小写、值保留源码原文、去掉 !important），
/// 由 css/anchor.dart 在 position-try-fallbacks 命中该名字时应用。
class CssPositionTryRule {
  CssPositionTryRule({
    required this.name,
    required Map<String, String> declarations,
    this.line = 0,
  }) : declarations = Map<String, String>.unmodifiable(declarations);

  /// 候选名，形如 --dsh-menu-flip-block。
  final String name;

  /// 候选里声明的属性：属性名（小写）-> 原始值字符串。
  final Map<String, String> declarations;

  /// @position-try 所在行号（1 基）。
  final int line;

  @override
  String toString() => '@position-try $name (${declarations.length} decls)';
}

/// 一个 @keyframes 块；只存储，不实现动画（求值见 lib/animation/keyframe.dart）。
class CssKeyframes {
  CssKeyframes({required this.name, required List<CssKeyframeFrame> frames})
      : frames = List<CssKeyframeFrame>.unmodifiable(frames);

  /// 动画名。
  final String name;

  /// 关键帧序列。
  final List<CssKeyframeFrame> frames;

  @override
  String toString() => '@keyframes $name (${frames.length} frames)';
}

/// 一条样式规则。
class CssRule {
  CssRule({
    required List<CssSelector> selectors,
    required Map<String, String> declarations,
    this.atRule,
    List<CssAtRule>? atRules,
    List<String> layerPath = const <String>[],
    this.line = 0,
    Set<String> importantProperties = const <String>{},
  })  : selectors = List<CssSelector>.unmodifiable(selectors),
        declarations = Map<String, String>.unmodifiable(declarations),
        importantProperties = Set<String>.unmodifiable(importantProperties),
        atRules = List<CssAtRule>.unmodifiable(
          atRules ?? (atRule == null ? const <CssAtRule>[] : <CssAtRule>[atRule]),
        ),
        layerPath = List<String>.unmodifiable(layerPath);

  /// 逗号列表中解析出的全部选择器。
  final List<CssSelector> selectors;

  /// 声明：属性名（小写）-> 原始值字符串（已去掉 !important）。
  final Map<String, String> declarations;

  /// 最近的包裹 at-rule（@media / @container / @supports / @layer），没有则为 null。
  final CssAtRule? atRule;

  /// 规则的选择器起始行号（1 基；at-rule 内规则取 @ 行）。
  final int line;

  /// 带 !important 的属性名集合。
  final Set<String> importantProperties;

  /// 该规则所属的**层叠层路径**（`@layer` 的名字，从外到内），审计 #99。
  ///
  /// 空列表 = **未分层**（unlayered）。CSS Cascade 5：未分层的 normal 规则
  /// 赢过所有分层 normal 规则；important 的层序整体反转。
  final List<String> layerPath;

  /// 从外到内的**完整** at-rule 链（审计 #95）。
  ///
  /// 嵌套分组规则（`@media { @supports { ... } }`）里的规则必须同时满足每一层条件；
  /// 旧实现只存 `atRule`（最内层），外层 `@media` 条件被静默丢弃。
  final List<CssAtRule> atRules;

  /// 首选选择器（列表第一项）；列表为空时为 null。
  CssSelector? get selector => selectors.isEmpty ? null : selectors.first;

  @override
  String toString() =>
      "${atRule == null ? '' : '${atRule!} { '}"
      "${selectors.map((selector) => selector.text).join(', ')}"
      ' -> ${declarations.length} decls';
}

/// 进程内 @keyframes 登记表：任何一次 CssParser.parse() 都会把解析到的
/// @keyframes 登记进来（同名后写覆盖）。
///
/// 为什么需要它：宿主可以只把多份样式表的 rules 合并成一张 CssStyleSheet
/// （assets/css 的拼接路径就是这样），这时 keyframes 会在拼接时被丢掉。
/// 有了登记表，动画名依然能解析到关键帧，不需要每个宿主都记得带上 keyframes。
///
/// 注意：这是**兜底**，优先级低于 CssStyleSheet 自己的 keyframes；
/// 测试里可以调用 [clear] 避免用例之间互相污染。
class CssKeyframesRegistry {
  CssKeyframesRegistry._();

  static final Map<String, CssKeyframes> _byName = <String, CssKeyframes>{};

  /// 登记一批定义（同名覆盖）。
  static void register(Iterable<CssKeyframes> keyframes) {
    for (final CssKeyframes item in keyframes) {
      _byName[item.name] = item;
    }
  }

  /// 按名字查；没有返回 null。
  static CssKeyframes? lookup(String name) => _byName[name];

  /// 已登记的名字（便于诊断）。
  static Set<String> get names => _byName.keys.toSet();

  /// 清空（测试用）。
  static void clear() => _byName.clear();
}

/// 解析后的样式表。
class CssStyleSheet {
  CssStyleSheet({
    List<CssRule> rules = const <CssRule>[],
    Map<String, String> variables = const <String, String>{},
    List<CssKeyframes> keyframes = const <CssKeyframes>[],
    List<CssAtRule> atRules = const <CssAtRule>[],
    List<String> imports = const <String>[],
    List<CssPositionTryRule> positionTryRules = const <CssPositionTryRule>[],
  })  : rules = List<CssRule>.unmodifiable(rules),
        variables = Map<String, String>.unmodifiable(variables),
        keyframes = List<CssKeyframes>.unmodifiable(keyframes),
        atRules = List<CssAtRule>.unmodifiable(atRules),
        imports = List<String>.unmodifiable(imports),
        positionTryRules = List<CssPositionTryRule>.unmodifiable(positionTryRules);

  /// 展开嵌套后的全部规则（逗号列表保持为一条规则，内部 selectors 多值）。
  final List<CssRule> rules;

  /// 根选择器（:root / html / body）上声明的自定义属性。
  final Map<String, String> variables;

  /// @keyframes 定义；本层只解析，逐帧求值在 lib/animation/keyframe.dart。
  final List<CssKeyframes> keyframes;

  /// 尚未消费的 at-rule（@import、未知 at-rule 等）。
  final List<CssAtRule> atRules;

  /// @import 的目标地址。
  final List<String> imports;

  /// @position-try 定义的命名候选（同名后者覆盖前者，见 [positionTryNamed]）。
  final List<CssPositionTryRule> positionTryRules;

  /// 按名字查 @position-try 候选；名字按 CSS 规则区分大小写。
  CssPositionTryRule? positionTryNamed(String name) {
    for (var i = positionTryRules.length - 1; i >= 0; i--) {
      if (positionTryRules[i].name == name) {
        return positionTryRules[i];
      }
    }
    return null;
  }

  /// 按名字查 @keyframes。
  ///
  /// 先查本表；查不到时回退到 [CssKeyframesRegistry]（进程内所有解析过的
  /// @keyframes）。回退是为了兼容「只合并 rules、不合并 keyframes」的宿主：
  /// 它们拼出来的 CssStyleSheet 里没有关键帧定义，但解析期已经登记过，
  /// 动画依然能按名字取到。本表有同名定义时永远以本表为准。
  CssKeyframes? keyframesNamed(String name) {
    for (final keyframe in keyframes) {
      if (keyframe.name == name) {
        return keyframe;
      }
    }
    return CssKeyframesRegistry.lookup(name);
  }

  @override
  String toString() => 'CssStyleSheet(${rules.length} rules)';
}
/// 解析 CSS 文本。
///
/// 用法：CssParser(source).parse() 返回 CssStyleSheet。

/// 解析 CSS 文本。
///
/// 用法：CssParser(source).parse() 返回 CssStyleSheet。
class CssParser {
  CssParser(this.source);

  /// 源文本。
  final String source;

  final List<CssToken> _tokens = <CssToken>[];
  final List<CssRule> _rules = <CssRule>[];
  final Map<String, String> _variables = <String, String>{};
  final List<CssKeyframes> _keyframes = <CssKeyframes>[];
  final List<CssAtRule> _atRules = <CssAtRule>[];
  final List<String> _imports = <String>[];
  final List<CssPositionTryRule> _positionTryRules = <CssPositionTryRule>[];
  int _index = 0;

  /// 解析整份样式表；无法识别的位置会被跳过而不是抛出异常。
  CssStyleSheet parse() {
    _tokens
      ..clear()
      ..addAll(CssTokenizer(source).tokenize());
    _index = 0;
    while (!_atEnd) {
      final before = _index;
      _parseTopLevel();
      if (_index == before) {
        _index++;
      }
    }
    // 登记进进程级兜底表：宿主只合并 rules 时，动画名仍然能查到关键帧。
    CssKeyframesRegistry.register(_keyframes);
    return CssStyleSheet(
      rules: _rules,
      variables: _variables,
      keyframes: _keyframes,
      atRules: _atRules,
      imports: _imports,
      positionTryRules: _positionTryRules,
    );
  }

  bool get _atEnd => _index >= _tokens.length || _tokens[_index].isEof;

  bool _isPunct(String value) =>
      _index < _tokens.length && _tokens[_index].isPunctuation(value);

  bool _isAtKeyword() =>
      _index < _tokens.length && _tokens[_index].type == CssTokenType.atKeyword;

  void _parseTopLevel() {
    if (_isAtKeyword()) {
      _parseAtRule(const <CssAtRule>[], null);
      return;
    }
    if (_isPunct(';') || _isPunct('}')) {
      _index++;
      return;
    }
    final start = _index;
    final scan = _scan(_index);
    if (scan.terminator != _Terminator.block) {
      _index = scan.terminator == _Terminator.eof ? _tokens.length : scan.index + 1;
      return;
    }
    final selectorText = source.substring(_tokens[start].start, _tokens[scan.index].start).trim();
    _index = scan.index + 1;
    if (selectorText.isEmpty) {
      _skipBlock();
      return;
    }
    _parseRuleBlock(_splitSelectorList(selectorText), const <CssAtRule>[], _tokens[start].line);
  }

  /// 从 from 开始扫描：跳过括号内容，报告第一个同层的分号 / 左花括号 / 右花括号。
  _Scan _scan(int from) {
    var depth = 0;
    for (var i = from; i < _tokens.length; i++) {
      final token = _tokens[i];
      if (token.isEof) {
        return _Scan(_Terminator.eof, i);
      }
      // 函数名 token 已经吞掉自己的左括号，这里补计一层。
      if (token.type == CssTokenType.function) {
        depth++;
        continue;
      }
      if (token.type != CssTokenType.punctuation) {
        continue;
      }
      switch (token.text) {
        case '(':
        case '[':
          depth++;
        case ')':
        case ']':
          if (depth > 0) {
            depth--;
          }
        case '{':
          if (depth == 0) {
            return _Scan(_Terminator.block, i);
          }
          depth++;
        case '}':
          if (depth == 0) {
            return _Scan(_Terminator.blockEnd, i);
          }
          depth--;
        case ';':
          if (depth == 0) {
            return _Scan(_Terminator.semicolon, i);
          }
      }
    }
    return _Scan(_Terminator.eof, _tokens.length);
  }

  /// 跳过一段花括号块（当前下标位于块内第一个 token）。
  ///
  /// 只数花括号：函数名 token 已经吞掉自己的左括号，若把它也算一层深度，
  /// 与之配对的右括号是独立标点、不会递减，深度就永远回不到 0，
  /// 会把文件剩下的部分整段吞掉（@position-try / @property 的声明块尤其常见）。
  void _skipBlock() {
    var depth = 1;
    while (!_atEnd) {
      final token = _tokens[_index];
      _index++;
      if (token.isPunctuation('{')) {
        depth++;
      } else if (token.isPunctuation('}')) {
        depth--;
        if (depth <= 0) {
          return;
        }
      }
    }
  }

  List<String> _splitSelectorList(String text) {
    final pieces = <String>[];
    var depth = 0;
    var start = 0;
    var inString = false;
    var quote = 0;
    for (var i = 0; i < text.length; i++) {
      final code = text.codeUnitAt(i);
      if (inString) {
        if (code == 0x5C) {
          i++;
        } else if (code == quote) {
          inString = false;
        }
        continue;
      }
      if (code == 0x22 || code == 0x27) {
        inString = true;
        quote = code;
        continue;
      }
      if (code == 0x28 || code == 0x5B) {
        depth++;
      } else if (code == 0x29 || code == 0x5D) {
        if (depth > 0) {
          depth--;
        }
      } else if (code == 0x2C && depth == 0) {
        pieces.add(text.substring(start, i).trim());
        start = i + 1;
      }
    }
    pieces.add(text.substring(start).trim());
    return pieces.where((piece) => piece.isNotEmpty).toList();
  }

  void _parseRuleBlock(List<String> selectorTexts, List<CssAtRule> atRules, int line) {
    final normalDeclarations = <String, String>{};
    final importantDeclarations = <String, String>{};
    final nested = <_NestedBlock>[];
    var done = false;
    while (!_atEnd && !done) {
      if (_isAtKeyword()) {
        _parseAtRule(atRules, selectorTexts);
        continue;
      }
      final start = _index;
      final scan = _scan(_index);
      switch (scan.terminator) {
        case _Terminator.semicolon:
          _readDeclaration(start, scan.index, normalDeclarations, importantDeclarations);
          _index = scan.index + 1;
        case _Terminator.block:
          final childText = source
              .substring(_tokens[start].start, _tokens[scan.index].start)
              .trim();
          final childLine = _tokens[start].line;
          _index = scan.index + 1;
          if (childText.isEmpty) {
            _skipBlock();
            continue;
          }
          final bodyStart = _index;
          _skipBlock();
          nested.add(
            _NestedBlock(
              selectors: _combineSelectors(selectorTexts, _splitSelectorList(childText)),
              atRules: atRules,
              line: childLine,
              bodyStart: bodyStart,
            ),
          );
        case _Terminator.blockEnd:
          if (scan.index > start) {
            _readDeclaration(start, scan.index, normalDeclarations, importantDeclarations);
          }
          _index = scan.index + 1;
          done = true;
        case _Terminator.eof:
          _index = _tokens.length;
          done = true;
      }
    }
    _emitRule(selectorTexts, normalDeclarations, importantDeclarations, atRules, line);
    for (final block in nested) {
      _parseRuleBlockAt(block.selectors, block.atRules, block.line, block.bodyStart);
    }
  }

  /// 从 token 下标 bodyStart 处解析一个规则块（嵌套块在父块解析完后回填）。
  void _parseRuleBlockAt(
    List<String> selectorTexts,
    List<CssAtRule> atRules,
    int line,
    int bodyStart,
  ) {
    final saved = _index;
    _index = bodyStart;
    _parseRuleBlock(selectorTexts, atRules, line);
    _index = saved;
  }

  /// 读取 start..end 区间内的「属性: 值」，值保留源码原文。
  void _readDeclaration(
    int start,
    int end,
    Map<String, String> normalDeclarations,
    Map<String, String> importantDeclarations,
  ) {
    if (end <= start) {
      return;
    }
    var depth = 0;
    var colonIndex = -1;
    for (var i = start; i < end; i++) {
      final token = _tokens[i];
      if (token.type == CssTokenType.function) {
        depth++;
        continue;
      }
      if (token.type != CssTokenType.punctuation) {
        continue;
      }
      if (token.text == '(' || token.text == '[') {
        depth++;
      } else if (token.text == ')' || token.text == ']') {
        if (depth > 0) {
          depth--;
        }
      } else if (token.text == ':' && depth == 0) {
        colonIndex = i;
        break;
      }
    }
    if (colonIndex < 0) {
      return;
    }
    final name = source.substring(_tokens[start].start, _tokens[colonIndex].start).trim();
    final valueStart = _tokens[colonIndex].end;
    final valueEnd = _tokens[end - 1].end;
    if (name.isEmpty || valueEnd <= valueStart) {
      return;
    }
    var value = _stripComments(source.substring(valueStart, valueEnd)).trim();
    if (value.isEmpty) {
      return;
    }
    // 审计 #110：CSS 允许 `!` 与 `important` 之间有空白或注释（`red ! important`）。
    // 旧实现只认紧凑写法 `!important`，带空白的被当成普通值原样存下（失去优先级）。
    // 注释已在上面 _stripComments 去掉，所以这里只需允许空白。
    var isImportant = false;
    final RegExpMatch? importantMatch =
        RegExp(r'!\s*important\s*$', caseSensitive: false).firstMatch(value);
    if (importantMatch != null) {
      isImportant = true;
      value = value.substring(0, importantMatch.start).trim();
    }
    if (value.isEmpty) {
      return;
    }
    // 审计 #96：`declarations` 是 Map（后写覆盖），`important` 是 Set（只加不减）。
    // 两者分开维护会让「先 !important 后普通」和「先普通后 !important」都得到
    // 带印章的普通值 —— 规范里 !important 在独立层，普通声明根本覆盖不掉它。
    // 这里按出现顺序分别维护 normal 胜者与 important 胜者，emit 时以 important 为先。
    final property = name.toLowerCase();
    normalDeclarations[property] = value;
    if (isImportant) {
      importantDeclarations[property] = value;
    } else {
      // 同一属性后来出现普通声明：它只覆盖 normal 槽，important 槽保持先前胜者。
    }
  }

  static String _stripComments(String value) {
    var result = value;
    while (true) {
      final start = result.indexOf('/*');
      if (start < 0) {
        return result;
      }
      final end = result.indexOf('*/', start + 2);
      if (end < 0) {
        return result.substring(0, start);
      }
      result = result.substring(0, start) + result.substring(end + 2);
    }
  }

  List<String> _combineSelectors(List<String> parents, List<String> children) {
    final combined = <String>[];
    for (final child in children) {
      if (child.contains('&')) {
        for (final parent in parents) {
          combined.add(child.replaceAll('&', parent));
        }
      } else {
        for (final parent in parents) {
          combined.add('$parent $child');
        }
      }
    }
    return combined;
  }

  void _emitRule(
    List<String> selectorTexts,
    Map<String, String> normalDeclarations,
    Map<String, String> importantDeclarations,
    List<CssAtRule> atRules,
    int line,
  ) {
    // 审计 #96：最终值与 important 印章**同源** —— 印章只标在「确实由 important
    // 胜者提供的属性」上，普通槽里被覆盖的值不会拿到印章。
    final Map<String, String> declarations =
        _mergedDeclarations(normalDeclarations, importantDeclarations);
    if (declarations.isEmpty) {
      return;
    }
    final selectors = <CssSelector>[];
    for (final text in selectorTexts) {
      final parsed = CssSelector.parse(text);
      if (parsed != null) {
        selectors.add(parsed);
      }
    }
    if (selectors.isEmpty) {
      return;
    }
    _collectVariables(selectorTexts, declarations);
    _rules.add(
      CssRule(
        selectors: selectors,
        declarations: declarations,
        atRule: atRules.isEmpty ? null : atRules.last,
        // 完整链（审计 #95）：外层条件不能丢，见 _ruleActive。
        atRules: atRules,
        // 层叠层路径（审计 #99）：从 at-rule 链里抽出所有 @layer 的 prelude。
        layerPath: _layerPathOf(atRules),
        line: line,
        importantProperties: importantDeclarations.keys.toSet(),
      ),
    );
  }

  /// 审计 #104：只认**精确指向根元素本身**的选择器。
  ///
  /// 旧实现用子串 `contains(':root')` / `startsWith('html')`，于是
  /// `:root .dark-panel { --bg: #000 }`、`:not(:root)`、`html .btn` 这类
  /// **非根**规则的局部变量也被塞进全局 `variables` 表，污染整张表的初值。
  ///
  /// 判据：选择器文本去掉尾部的伪元素 / `[attr]` / `:pseudo` 之后，主体只剩
  /// 单个根标签（`:root` / `html` / `body` / `:host`）才算根。
  void _collectVariables(List<String> selectorTexts, Map<String, String> declarations) {
    var rootish = false;
    for (final text in selectorTexts) {
      if (_isBareRootSelector(text)) {
        rootish = true;
        break;
      }
      // 审计 #104 的必须保留项：`html[data-platform='darwin'] body` /
      // `body[data-ds-dark-theme]` 这类**主体仍是 html/body 本身**的规则，在令牌表里
      // 承担「平台 / 主题变量覆盖」，必须继续收进根变量表。
      if (_isRootScopedOverride(text)) {
        rootish = true;
        break;
      }
    }
    if (!rootish) {
      return;
    }
    declarations.forEach((key, value) {
      if (key.startsWith('--')) {
        _variables[key] = value;
      }
    });
  }

  /// 从 at-rule 链里抽出 `@layer` 的层名路径（审计 #99）。
  ///
  /// 匿名层（`@layer { ... }`，prelude 为空）用一个稳定但可区分的占位名 ——
  /// 每个匿名层在规范里是**独立**的一层，且按出现顺序编号。
  /// 嵌套层用 `.` 分隔（`@layer a { @layer b { ... } }` -> `['a','b']`）。
  static List<String> _layerPathOf(List<CssAtRule> atRules) {
    final List<String> path = <String>[];
    int anonymousIndex = 0;
    for (final CssAtRule atRule in atRules) {
      if (atRule.name != 'layer') continue;
      final String prelude = atRule.prelude.trim();
      if (prelude.isEmpty) {
        path.add('\u0000anonymous${anonymousIndex++}');
        continue;
      }
      path.add(prelude);
    }
    return path;
  }

  /// 选择器是否**只**指向根元素本身（审计 #104 的判据，见 _collectVariables）。
  ///
  /// 允许的形态：`:root`、`html`、`body`、`:host` 单独出现，或紧跟
  /// 伪类/伪元素/属性选择器（`:root[data-theme="dark"]`、`html:has(...)` 这类
  /// 仍然作用于根元素本身，属于「根」）。
  ///
  /// 拒绝：含后代/子代/兄弟组合符（` `、`>`、`+`、`~`）的选择器 —— 它们的主体
  /// 是右侧那个元素，不是根；以及 `:not(:root)`、`:root .x` 这种。
  /// 审计 #104：`html[...] body[...]` / `body[...]` 这类**主体仍是 root/body 本身**的
  /// 覆盖规则，在令牌表里用于平台/主题变量覆盖，必须继续收进根变量表。
  ///
  /// 判据（比 [_isBareRootSelector] 宽松一档，但仍比旧的子串匹配严格）：
  ///   * 选择器取最后一个顶层组合符右侧的**主体**，必须以 `html` / `body` / `:root` 开头，
  ///     且其后只能是 `:` / `[` / 结尾；
  ///   * 允许 `:not(` 出现在主体之外的任何位置 —— 比如 `html[data-x] body` 完全是根覆盖；
  ///     但主体里含 `:not(` 时视为「非根」。
  static bool _isRootScopedOverride(String text) {
    final String t = text.trim().toLowerCase();
    if (t.isEmpty || t.contains(',') || t.contains(':not(:root)')) return false;
    if (!t.startsWith('html') && !t.startsWith(':root') && !t.startsWith('body')) {
      return false;
    }
    // 取最后一个顶层空白/`>` 之后的部分作为主体（跳过括号/引号内的）。
    int depth = 0;
    bool inString = false;
    int quote = 0;
    int lastCombinator = -1;
    for (int i = 0; i < t.length; i++) {
      final int c = t.codeUnitAt(i);
      if (inString) {
        if (c == 0x5C) {
          i++;
        } else if (c == quote) {
          inString = false;
        }
        continue;
      }
      if (c == 0x22 || c == 0x27) {
        inString = true;
        quote = c;
        continue;
      }
      if (c == 0x28 || c == 0x5B) {
        depth++;
      } else if (c == 0x29 || c == 0x5D) {
        if (depth > 0) depth--;
      } else if (depth == 0 && (c == 0x20 || c == 0x09 || c == 0x3E || c == 0x2B || c == 0x7E)) {
        lastCombinator = i;
      }
    }
    final String subject = lastCombinator < 0 ? t : t.substring(lastCombinator + 1);
    if (subject.isEmpty) return false;
    const List<String> heads = <String>['body', 'html', ':root'];
    for (final String head in heads) {
      if (!subject.startsWith(head)) continue;
      final String rest = subject.substring(head.length);
      if (rest.isEmpty) return true;
      final int c0 = rest.codeUnitAt(0);
      return c0 == 0x3A || c0 == 0x5B;
    }
    return false;
  }
  static bool _isBareRootSelector(String text) {
    final String t = text.trim();
    if (t.isEmpty) return false;
    final String lowered = t.toLowerCase();
    // 组合符一旦出现在顶层（不在引号/括号里）就说明主体不是根。
    int depth = 0;
    bool inString = false;
    int quote = 0;
    for (int i = 0; i < t.length; i++) {
      final int c = t.codeUnitAt(i);
      if (inString) {
        if (c == 0x5C) {
          i++;
        } else if (c == quote) {
          inString = false;
        }
        continue;
      }
      if (c == 0x22 || c == 0x27) {
        inString = true;
        quote = c;
        continue;
      }
      if (c == 0x28 || c == 0x5B) {
        depth++;
      } else if (c == 0x29 || c == 0x5D) {
        if (depth > 0) depth--;
      } else if (depth == 0) {
        // 空白、>、+、~ 都是组合符：出现即说明有右侧主体。
        if (c == 0x20 || c == 0x09 || c == 0x3E || c == 0x2B || c == 0x7E) return false;
        if (c == 0x2C) return false;
      }
    }
    // 主体必须是四种根形态之一开头，且其后只能跟伪类/伪元素/属性选择器。
    for (final String head in <String>[':root', 'html', 'body', ':host']) {
      if (!lowered.startsWith(head)) continue;
      final String rest = lowered.substring(head.length);
      if (rest.isEmpty) return true;
      // 紧跟的必须是 : / :: / [ （伪类、伪元素、属性选择器）；
      // 若紧跟的是字母（`htmlbody`、`:hostcontext`）则不是根。
      final int c = rest.codeUnitAt(0);
      if (c == 0x3A || c == 0x5B) return true;
      return false;
    }
    return false;
  }

  void _parseAtRule(List<CssAtRule> atRules, List<String>? parentSelectors) {
    final nameToken = _tokens[_index];
    final name = nameToken.text.toLowerCase();
    final line = nameToken.line;
    final start = _index + 1;
    final scan = _scan(start);
    final preludeEnd = scan.terminator == _Terminator.eof ? source.length : _tokens[scan.index].start;
    final prelude =
        nameToken.end >= preludeEnd ? '' : source.substring(nameToken.end, preludeEnd).trim();
    final atRule = CssAtRule(name: name, prelude: prelude);

    if (name == 'keyframes' || name == '-webkit-keyframes' || name == '-moz-keyframes') {
      if (scan.terminator != _Terminator.block) {
        _index = scan.terminator == _Terminator.eof ? _tokens.length : scan.index + 1;
        return;
      }
      _index = scan.index + 1;
      _keyframes.add(CssKeyframes(name: _stripQuotes(prelude), frames: _parseKeyframeFrames()));
      return;
    }

    if (scan.terminator != _Terminator.block) {
      if (name == 'import') {
        _imports.add(_stripQuotes(prelude));
      }
      _atRules.add(atRule);
      _index = scan.terminator == _Terminator.eof ? _tokens.length : scan.index + 1;
      return;
    }

    if (name == 'position-try') {
      // 和以前一样把 at-rule 记下来，同时把块内声明解析成命名候选。
      _atRules.add(atRule);
      _index = scan.index + 1;
      _positionTryRules.add(
        CssPositionTryRule(
          name: _stripQuotes(prelude),
          declarations: _parseDeclarationBlock(),
          line: line,
        ),
      );
      return;
    }

    final isGrouping = name == 'media' ||
        name == 'container' ||
        name == 'supports' ||
        name == 'layer' ||
        name == 'scope' ||
        name == 'document' ||
        name == '-moz-document';
    if (!isGrouping) {
      _atRules.add(atRule);
      _index = scan.index + 1;
      _skipBlock();
      return;
    }
    _index = scan.index + 1;
    final chain = List<CssAtRule>.of(atRules)..add(atRule);
    if (parentSelectors != null) {
      _parseRuleBlock(parentSelectors, chain, line);
      return;
    }
    while (!_atEnd) {
      if (_isAtKeyword()) {
        _parseAtRule(chain, null);
        continue;
      }
      if (_isPunct(';')) {
        _index++;
        continue;
      }
      final ruleStart = _index;
      final ruleScan = _scan(_index);
      if (ruleScan.terminator == _Terminator.blockEnd) {
        _index = ruleScan.index + 1;
        break;
      }
      if (ruleScan.terminator != _Terminator.block) {
        _index = ruleScan.terminator == _Terminator.eof ? _tokens.length : ruleScan.index + 1;
        continue;
      }
      final selectorText = source
          .substring(_tokens[ruleStart].start, _tokens[ruleScan.index].start)
          .trim();
      final selectorLine = _tokens[ruleStart].line;
      _index = ruleScan.index + 1;
      if (selectorText.isEmpty) {
        _skipBlock();
        continue;
      }
      _parseRuleBlock(_splitSelectorList(selectorText), chain, selectorLine);
    }
  }

  static String _stripQuotes(String text) {
    final trimmed = text.trim();
    if (trimmed.length >= 2) {
      final first = trimmed.codeUnitAt(0);
      final last = trimmed.codeUnitAt(trimmed.length - 1);
      if ((first == 0x22 && last == 0x22) || (first == 0x27 && last == 0x27)) {
        return trimmed.substring(1, trimmed.length - 1);
      }
    }
    return trimmed;
  }

  /// 读取一个纯声明块（当前下标位于块内第一个 token，读到配对的 } 为止）。
  ///
  /// @position-try 的块与普通规则块不同：里面只有声明，没有选择器与嵌套块。
  /// 嵌套块（值里出现 { 的非法写法）整块跳过，保证后续声明还能读到。
  Map<String, String> _parseDeclarationBlock() {
    final normalDeclarations = <String, String>{};
    final importantDeclarations = <String, String>{};
    while (!_atEnd) {
      final start = _index;
      final scan = _scan(_index);
      switch (scan.terminator) {
        case _Terminator.semicolon:
          _readDeclaration(start, scan.index, normalDeclarations, importantDeclarations);
          _index = scan.index + 1;
        case _Terminator.block:
          _index = scan.index + 1;
          _skipBlock();
        case _Terminator.blockEnd:
          if (scan.index > start) {
            _readDeclaration(start, scan.index, normalDeclarations, importantDeclarations);
          }
          _index = scan.index + 1;
          return _mergedDeclarations(normalDeclarations, importantDeclarations);
        case _Terminator.eof:
          _index = _tokens.length;
          return _mergedDeclarations(normalDeclarations, importantDeclarations);
      }
    }
    return _mergedDeclarations(normalDeclarations, importantDeclarations);
  }

  /// 合并 normal 与 important 两槽（审计 #96）：important 胜者一律压过 normal。
  ///
  /// 规范里 !important 与普通声明属于不同的层叠层，普通声明永远覆盖不掉
  /// important 声明 —— 哪怕它出现在后面。所以只要某属性出现过一次 important，
  /// 最终值就是**最后一条 important 声明**的值。
  static Map<String, String> _mergedDeclarations(
      Map<String, String> normalDeclarations, Map<String, String> importantDeclarations) {
    final Map<String, String> out = <String, String>{};
    out.addAll(normalDeclarations);
    out.addAll(importantDeclarations);
    return out;
  }

  List<CssKeyframeFrame> _parseKeyframeFrames() {
    final frames = <CssKeyframeFrame>[];
    while (!_atEnd) {
      if (_isPunct(';')) {
        _index++;
        continue;
      }
      final start = _index;
      final scan = _scan(_index);
      if (scan.terminator == _Terminator.blockEnd) {
        _index = scan.index + 1;
        break;
      }
      if (scan.terminator != _Terminator.block) {
        _index = scan.terminator == _Terminator.eof ? _tokens.length : scan.index + 1;
        continue;
      }
      final selectorText =
          source.substring(_tokens[start].start, _tokens[scan.index].start).trim();
      _index = scan.index + 1;
      final normalDeclarations = <String, String>{};
      final importantDeclarations = <String, String>{};
      while (!_atEnd) {
        final frameStart = _index;
        final frameScan = _scan(_index);
        if (frameScan.terminator == _Terminator.semicolon) {
          _readDeclaration(frameStart, frameScan.index, normalDeclarations, importantDeclarations);
          _index = frameScan.index + 1;
          continue;
        }
        if (frameScan.terminator == _Terminator.blockEnd) {
          if (frameScan.index > frameStart) {
            _readDeclaration(frameStart, frameScan.index, normalDeclarations, importantDeclarations);
          }
          _index = frameScan.index + 1;
          break;
        }
        if (frameScan.terminator == _Terminator.block) {
          _index = frameScan.index + 1;
          _skipBlock();
          continue;
        }
        _index = _tokens.length;
        break;
      }
      frames.add(CssKeyframeFrame(
          selector: selectorText,
          declarations: _mergedDeclarations(normalDeclarations, importantDeclarations)));
    }
    return frames;
  }
}

enum _Terminator { semicolon, block, blockEnd, eof }

class _Scan {
  const _Scan(this.terminator, this.index);

  final _Terminator terminator;
  final int index;
}

class _NestedBlock {
  const _NestedBlock({
    required this.selectors,
    required this.atRules,
    required this.line,
    required this.bodyStart,
  });

  final List<String> selectors;
  final List<CssAtRule> atRules;
  final int line;

  /// 嵌套块内容在 token 流中的起始下标。
  final int bodyStart;
}
