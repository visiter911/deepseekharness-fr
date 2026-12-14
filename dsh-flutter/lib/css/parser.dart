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
    this.line = 0,
    Set<String> importantProperties = const <String>{},
  })  : selectors = List<CssSelector>.unmodifiable(selectors),
        declarations = Map<String, String>.unmodifiable(declarations),
        importantProperties = Set<String>.unmodifiable(importantProperties);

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
    final declarations = <String, String>{};
    final important = <String>{};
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
          _readDeclaration(start, scan.index, declarations, important);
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
            _readDeclaration(start, scan.index, declarations, important);
          }
          _index = scan.index + 1;
          done = true;
        case _Terminator.eof:
          _index = _tokens.length;
          done = true;
      }
    }
    _emitRule(selectorTexts, declarations, important, atRules, line);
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
    Map<String, String> declarations,
    Set<String> important,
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
    var isImportant = false;
    final lowered = value.toLowerCase();
    final importantIndex = lowered.lastIndexOf('!important');
    if (importantIndex >= 0) {
      isImportant = true;
      value = value.substring(0, importantIndex).trim();
    }
    if (value.isEmpty) {
      return;
    }
    final property = name.toLowerCase();
    declarations[property] = value;
    if (isImportant) {
      important.add(property);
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
    Map<String, String> declarations,
    Set<String> important,
    List<CssAtRule> atRules,
    int line,
  ) {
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
        line: line,
        importantProperties: important,
      ),
    );
  }

  void _collectVariables(List<String> selectorTexts, Map<String, String> declarations) {
    var rootish = false;
    for (final text in selectorTexts) {
      final lowered = text.toLowerCase();
      if (lowered.contains(':root') ||
          lowered.startsWith('html') ||
          lowered.startsWith('body') ||
          lowered.contains(':host')) {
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
    final declarations = <String, String>{};
    final important = <String>{};
    while (!_atEnd) {
      final start = _index;
      final scan = _scan(_index);
      switch (scan.terminator) {
        case _Terminator.semicolon:
          _readDeclaration(start, scan.index, declarations, important);
          _index = scan.index + 1;
        case _Terminator.block:
          _index = scan.index + 1;
          _skipBlock();
        case _Terminator.blockEnd:
          if (scan.index > start) {
            _readDeclaration(start, scan.index, declarations, important);
          }
          _index = scan.index + 1;
          return declarations;
        case _Terminator.eof:
          _index = _tokens.length;
          return declarations;
      }
    }
    return declarations;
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
      final declarations = <String, String>{};
      final important = <String>{};
      while (!_atEnd) {
        final frameStart = _index;
        final frameScan = _scan(_index);
        if (frameScan.terminator == _Terminator.semicolon) {
          _readDeclaration(frameStart, frameScan.index, declarations, important);
          _index = frameScan.index + 1;
          continue;
        }
        if (frameScan.terminator == _Terminator.blockEnd) {
          if (frameScan.index > frameStart) {
            _readDeclaration(frameStart, frameScan.index, declarations, important);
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
      frames.add(CssKeyframeFrame(selector: selectorText, declarations: declarations));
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