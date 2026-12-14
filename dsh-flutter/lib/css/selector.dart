/// CSS 选择器解析、specificity 计算与元素匹配。
///
/// 职责：
/// - 解析选择器文本为 CssSelector：类型选择器 div、button；通用选择器 *；
///   类 .a、.a.b；id #x；后代 .a .b；子 .a > .b；相邻 +、兄弟 ~；
///   属性 [data-x]、[data-x="y"]、[data-x~="y"]、[a|=b]、[a^=b]、[a$=b]、[a*=b] 与 i 标志；
///   伪类 :hover/:focus/:active/:disabled/:enabled/:checked/:first-child/:last-child/
///   :only-child/:root/:not(...)/:is(...)/:where(...)；伪元素 ::before/::after 以及其它双冒号伪元素；
///   CSS Modules 的 :global(...)/:local(...)（直接展开）。
/// - 计算 specificity 三元组 (idCount, classCount, typeCount)；:not/:is 取参数中最大值，:where 记 0。
/// - 给定元素链（自己 + 祖先）与状态，返回所有匹配的规则（按 specificity 升序，同分保持源码顺序）。
///
/// 本层不支持 / 不处理：
/// - 不做级联、继承、媒体查询求值（@media / @container 由调用方先过滤，match 不感知）。
/// - float 丢弃：本层与层叠层都不产出布局，float / clear 只作为原始字符串保留。
/// - 不支持 @keyframes 的动画求值（parser 只解析存储）。
/// - 不支持 :has(...)、命名空间前缀 svg|rect、选择器中的 &（& 由 parser 展开）。
/// - 不感知浏览器供应商私有伪类语义，未知伪类只是「状态集合中是否含该名字」。
library;

import 'tokenizer.dart';
import 'parser.dart';

export 'parser.dart'
    show CssAtRule, CssRule, CssKeyframes, CssKeyframeFrame, CssPositionTryRule, CssStyleSheet;

/// specificity 三元组 (id 数量, 类/属性/伪类数量, 类型/伪元素数量)。
class Specificity implements Comparable<Specificity> {
  const Specificity(this.idCount, this.classCount, this.typeCount);

  /// 零 specificity。
  static const Specificity zero = Specificity(0, 0, 0);

  /// id 选择器数量。
  final int idCount;

  /// 类选择器、属性选择器、伪类数量。
  final int classCount;

  /// 类型选择器、伪元素数量。
  final int typeCount;

  /// 便于比较的压缩整数（id 权重最高）。
  int get value => idCount * 1000000 + classCount * 1000 + typeCount;

  /// 三元组相加。
  Specificity operator +(Specificity other) => Specificity(
        idCount + other.idCount,
        classCount + other.classCount,
        typeCount + other.typeCount,
      );

  @override
  int compareTo(Specificity other) {
    if (idCount != other.idCount) {
      return idCount.compareTo(other.idCount);
    }
    if (classCount != other.classCount) {
      return classCount.compareTo(other.classCount);
    }
    return typeCount.compareTo(other.typeCount);
  }

  @override
  bool operator ==(Object other) =>
      other is Specificity &&
      other.idCount == idCount &&
      other.classCount == classCount &&
      other.typeCount == typeCount;

  @override
  int get hashCode => Object.hash(idCount, classCount, typeCount);

  @override
  String toString() => '($idCount, $classCount, $typeCount)';
}

/// 元素链上的一个节点：自己 + 祖先。
///
/// parent 为祖先（根元素为 null）；previousSibling 用于 + 与 ~ 组合器；
/// index / siblingCount 用于 :first-child / :last-child。
class ElementPath {
  ElementPath({
    required this.tag,
    this.id,
    Set<String> classes = const <String>{},
    Map<String, String> attributes = const <String, String>{},
    this.parent,
    this.previousSibling,
    this.index = 0,
    this.siblingCount = 1,
  })  : classes = Set<String>.unmodifiable(classes),
        attributes = Map<String, String>.unmodifiable(attributes);

  /// 标签名（比较时忽略大小写）。
  final String tag;

  /// id（attributes 里的 id 由调用方保持一致）。
  final String? id;

  /// class 集合。
  final Set<String> classes;

  /// 其它属性。
  final Map<String, String> attributes;

  /// 父元素。
  final ElementPath? parent;

  /// 前一个兄弟元素。
  final ElementPath? previousSibling;

  /// 在兄弟中的 0 基下标。
  final int index;

  /// 兄弟总数。
  final int siblingCount;

  /// 是否为第一个子元素。
  bool get isFirstChild => index == 0;

  /// 是否为最后一个子元素。
  bool get isLastChild => index == siblingCount - 1;

  /// 是否为唯一子元素。
  bool get isOnlyChild => siblingCount == 1;

  /// 是否为根元素。
  bool get isRoot => parent == null;

  @override
  String toString() => 'ElementPath($tag)';
}

/// 属性选择器的比较运算符。
enum AttributeOperator {
  /// [data-x]
  exists,

  /// [data-x="y"]
  equals,

  /// [data-x~="y"]
  includes,

  /// [data-x|="y"]
  dashMatch,

  /// [data-x^="y"]
  prefix,

  /// [data-x$="y"]
  suffix,

  /// [data-x*="y"]
  substring,
}

/// 一个属性选择器。
class CssAttributeSelector {
  const CssAttributeSelector({
    required this.name,
    this.operator = AttributeOperator.exists,
    this.value,
    this.ignoreCase = false,
  });

  /// 属性名（小写比较）。
  final String name;

  /// 比较运算符。
  final AttributeOperator operator;

  /// 期望值（exists 时为 null）。
  final String? value;

  /// 是否带 i 标志（大小写不敏感）。
  final bool ignoreCase;

  @override
  String toString() => value == null ? '[$name]' : '[$name=$value]';
}

/// 伪类的匹配种类。
enum PseudoClassKind {
  /// 交互 / 表单状态，例如 :hover、:disabled。
  state,

  /// :first-child。
  firstChild,

  /// :last-child。
  lastChild,

  /// :only-child。
  onlyChild,

  /// :root。
  root,

  /// :not(...)。
  not,

  /// :is(...) / :where(...)。
  any,
}

/// 一个伪类。
class CssPseudoClass {
  const CssPseudoClass.state(this.name)
      : kind = PseudoClassKind.state,
        selectors = const <CssSelector>[],
        contributesSpecificity = true;

  const CssPseudoClass._(this.name, this.kind, this.selectors, this.contributesSpecificity);

  /// 伪类名（小写、不含冒号）。
  final String name;

  /// 匹配种类。
  final PseudoClassKind kind;

  /// :not / :is / :where 的参数选择器。
  final List<CssSelector> selectors;

  /// 是否计入 specificity（:where 为 false）。
  final bool contributesSpecificity;

  /// :first-child。
  static const CssPseudoClass firstChild =
      CssPseudoClass._('first-child', PseudoClassKind.firstChild, <CssSelector>[], true);

  /// :last-child。
  static const CssPseudoClass lastChild =
      CssPseudoClass._('last-child', PseudoClassKind.lastChild, <CssSelector>[], true);

  /// :only-child。
  static const CssPseudoClass onlyChild =
      CssPseudoClass._('only-child', PseudoClassKind.onlyChild, <CssSelector>[], true);

  /// :root。
  static const CssPseudoClass root =
      CssPseudoClass._('root', PseudoClassKind.root, <CssSelector>[], true);

  /// :not(...)。
  factory CssPseudoClass.not(List<CssSelector> inner) =>
      CssPseudoClass._('not', PseudoClassKind.not, inner, true);

  /// :is(...) / :where(...)。
  factory CssPseudoClass.any(String name, List<CssSelector> inner) =>
      CssPseudoClass._(name, PseudoClassKind.any, inner, name != 'where');

  @override
  String toString() => ':$name';
}

/// 一个复合选择器（不含组合器）：div.a#b[x]:hover::before。
class CompoundSelector {
  CompoundSelector({
    this.tag,
    this.id,
    List<String> classes = const <String>[],
    List<CssAttributeSelector> attributes = const <CssAttributeSelector>[],
    List<CssPseudoClass> pseudoClasses = const <CssPseudoClass>[],
    this.pseudoElement,
    this.isUniversal = false,
  })  : classes = List<String>.unmodifiable(classes),
        attributes = List<CssAttributeSelector>.unmodifiable(attributes),
        pseudoClasses = List<CssPseudoClass>.unmodifiable(pseudoClasses);

  /// 类型选择器；null 表示没有类型约束。
  final String? tag;

  /// id 约束。
  final String? id;

  /// 类约束（必须全部满足）。
  final List<String> classes;

  /// 属性约束。
  final List<CssAttributeSelector> attributes;

  /// 伪类约束。
  final List<CssPseudoClass> pseudoClasses;

  /// 伪元素名（不含冒号），例如 before / after；null 表示普通元素。
  final String? pseudoElement;

  /// 是否为 * 通用选择器。
  final bool isUniversal;

  /// 该复合选择器的 specificity。
  Specificity get specificity {
    var ids = id == null ? 0 : 1;
    var classCount = classes.length + attributes.length;
    var typeCount = tag == null ? 0 : 1;
    if (pseudoElement != null) {
      typeCount += 1;
    }
    for (final pseudo in pseudoClasses) {
      switch (pseudo.kind) {
        case PseudoClassKind.state:
        case PseudoClassKind.firstChild:
        case PseudoClassKind.lastChild:
        case PseudoClassKind.onlyChild:
        case PseudoClassKind.root:
          classCount += 1;
        case PseudoClassKind.not:
        case PseudoClassKind.any:
          if (!pseudo.contributesSpecificity) {
            break;
          }
          var best = Specificity.zero;
          for (final inner in pseudo.selectors) {
            if (inner.specificity.compareTo(best) > 0) {
              best = inner.specificity;
            }
          }
          ids += best.idCount;
          classCount += best.classCount;
          typeCount += best.typeCount;
      }
    }
    return Specificity(ids, classCount, typeCount);
  }

  @override
  String toString() {
    final buffer = StringBuffer();
    if (isUniversal) {
      buffer.write('*');
    }
    if (tag != null) {
      buffer.write(tag);
    }
    if (id != null) {
      buffer.write('#');
      buffer.write(id);
    }
    for (final item in classes) {
      buffer.write('.');
      buffer.write(item);
    }
    for (final attribute in attributes) {
      buffer.write(attribute);
    }
    for (final pseudo in pseudoClasses) {
      buffer.write(pseudo);
    }
    if (pseudoElement != null) {
      buffer.write('::');
      buffer.write(pseudoElement);
    }
    return buffer.toString();
  }
}

/// 组合器。
enum CssCombinator {
  /// 后代（空格）。
  descendant,

  /// 子（>）。
  child,

  /// 相邻兄弟（+）。
  adjacent,

  /// 一般兄弟（~）。
  sibling,
}

/// 复合选择器在整条选择器中的一段：组合器 + 复合选择器。
class SelectorStep {
  const SelectorStep(this.combinator, this.compound);

  /// 与左侧元素的关系；第一段为 null。
  final CssCombinator? combinator;

  /// 本段复合选择器。
  final CompoundSelector compound;

  @override
  String toString() => combinator == null ? '$compound' : ' ${combinator!.name} $compound';
}

/// 一条完整选择器（逗号分隔列表中的一项）。
class CssSelector {
  CssSelector(List<SelectorStep> steps, {String? text})
      : steps = List<SelectorStep>.unmodifiable(steps),
        text = text ?? steps.map((step) => step.compound.toString()).join(' ');

  /// 由选择器文本解析；解析失败返回 null。
  static CssSelector? parse(String source) => CssSelectorParser().parse(source);

  /// 逗号分隔的多个选择器；无法解析的项被丢弃。
  static List<CssSelector> parseList(String source) =>
      CssSelectorParser().parseSelectorList(source);

  /// 从左到右的复合选择器链。
  final List<SelectorStep> steps;

  /// 原始文本（用于调试与测试断言）。
  final String text;

  /// 伪元素名（取最右一段），null 表示普通元素。
  String? get pseudoElement => steps.isEmpty ? null : steps.last.compound.pseudoElement;

  /// specificity 三元组。
  Specificity get specificity {
    var total = Specificity.zero;
    for (final step in steps) {
      total = total + step.compound.specificity;
    }
    return total;
  }

  /// 选择器链中最右侧的复合选择器。
  CompoundSelector get subject => steps.last.compound;

  /// 该选择器是否匹配给定元素（伪元素按 pseudo 精确比对）。
  bool matches(
    ElementPath element, {
    Set<String> states = const <String>{},
    String? pseudo,
  }) {
    if (pseudoElement != pseudo) {
      return false;
    }
    return _matchesStep(steps.length - 1, element, states, pseudo);
  }

  bool _matchesStep(int index, ElementPath element, Set<String> states, String? pseudo) {
    if (index < 0) {
      return true;
    }
    final step = steps[index];
    final isSubject = index == steps.length - 1;
    if (!_matchesCompound(step.compound, element, states, isSubject ? pseudo : null)) {
      return false;
    }
    if (index == 0) {
      return true;
    }
    switch (step.combinator!) {
      case CssCombinator.child:
        final parent = element.parent;
        return parent != null && _matchesStep(index - 1, parent, states, null);
      case CssCombinator.descendant:
        var ancestor = element.parent;
        while (ancestor != null) {
          if (_matchesStep(index - 1, ancestor, states, null)) {
            return true;
          }
          ancestor = ancestor.parent;
        }
        return false;
      case CssCombinator.adjacent:
        final sibling = element.previousSibling;
        return sibling != null && _matchesStep(index - 1, sibling, states, null);
      case CssCombinator.sibling:
        var sibling = element.previousSibling;
        while (sibling != null) {
          if (_matchesStep(index - 1, sibling, states, null)) {
            return true;
          }
          sibling = sibling.previousSibling;
        }
        return false;
    }
  }

  bool _matchesCompound(
    CompoundSelector compound,
    ElementPath element,
    Set<String> states,
    String? pseudo,
  ) {
    if (compound.pseudoElement != pseudo) {
      return false;
    }
    if (compound.tag != null && compound.tag!.toLowerCase() != element.tag.toLowerCase()) {
      return false;
    }
    if (compound.id != null) {
      final id = element.id ?? element.attributes['id'];
      if (id != compound.id) {
        return false;
      }
    }
    for (final cls in compound.classes) {
      if (!element.classes.contains(cls)) {
        return false;
      }
    }
    for (final attribute in compound.attributes) {
      if (!_matchesAttribute(attribute, element)) {
        return false;
      }
    }
    for (final pseudoClass in compound.pseudoClasses) {
      if (!_matchesPseudoClass(pseudoClass, element, states)) {
        return false;
      }
    }
    return true;
  }

  static bool _matchesAttribute(CssAttributeSelector attribute, ElementPath element) {
    final actual = element.attributes[attribute.name];
    if (attribute.operator == AttributeOperator.exists) {
      return actual != null;
    }
    if (actual == null) {
      return false;
    }
    final expected = attribute.value ?? '';
    final left = attribute.ignoreCase ? actual.toLowerCase() : actual;
    final right = attribute.ignoreCase ? expected.toLowerCase() : expected;
    switch (attribute.operator) {
      case AttributeOperator.equals:
        return left == right;
      case AttributeOperator.includes:
        return left.split(RegExp(r'\s+')).contains(right);
      case AttributeOperator.dashMatch:
        return left == right || left.startsWith('$right-');
      case AttributeOperator.prefix:
        return right.isNotEmpty && left.startsWith(right);
      case AttributeOperator.suffix:
        return right.isNotEmpty && left.endsWith(right);
      case AttributeOperator.substring:
        return right.isNotEmpty && left.contains(right);
      case AttributeOperator.exists:
        return true;
    }
  }

  static bool _matchesPseudoClass(
    CssPseudoClass pseudoClass,
    ElementPath element,
    Set<String> states,
  ) {
    switch (pseudoClass.kind) {
      case PseudoClassKind.firstChild:
        return element.isFirstChild;
      case PseudoClassKind.lastChild:
        return element.isLastChild;
      case PseudoClassKind.onlyChild:
        return element.isOnlyChild;
      case PseudoClassKind.root:
        return element.isRoot;
      case PseudoClassKind.not:
        for (final inner in pseudoClass.selectors) {
          if (inner.matches(element, states: states, pseudo: null)) {
            return false;
          }
        }
        return true;
      case PseudoClassKind.any:
        for (final inner in pseudoClass.selectors) {
          if (inner.matches(element, states: states, pseudo: null)) {
            return true;
          }
        }
        return false;
      case PseudoClassKind.state:
        if (states.contains(pseudoClass.name)) {
          return true;
        }
        return pseudoClass.name == 'disabled' && element.attributes.containsKey('disabled');
    }
  }

  @override
  String toString() => text;
}

/// 选择器文本解析器。
///
/// 对外主要用 CssSelector.parse / CssSelector.parseList；直接构造仅在需要复用
/// 分词逻辑时使用。
class CssSelectorParser {
  /// 解析单条选择器；失败返回 null。
  CssSelector? parse(String source) {
    final trimmed = source.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final tokens = CssTokenizer(trimmed).tokenize().where((token) => !token.isEof).toList();
    if (tokens.isEmpty) {
      return null;
    }
    final steps = _SelectorBuilder(trimmed, tokens).build();
    if (steps == null || steps.isEmpty) {
      return null;
    }
    return CssSelector(steps, text: trimmed);
  }

  /// 解析逗号分隔的选择器列表；无法解析的项被丢弃。
  List<CssSelector> parseSelectorList(String source) {
    final result = <CssSelector>[];
    for (final piece in splitTopLevel(source)) {
      final parsed = parse(piece);
      if (parsed != null) {
        result.add(parsed);
      }
    }
    return result;
  }

  /// 按顶层逗号切分（忽略括号/方括号内的逗号与字符串内的逗号）。
  List<String> splitTopLevel(String source) {
    final tokens = CssTokenizer(source).tokenize().where((token) => !token.isEof).toList();
    final pieces = <String>[];
    var start = 0;
    var parenDepth = 0;
    for (final token in tokens) {
      // 函数名 token 已经吞掉自己的左括号，这里补计一层。
      if (token.type == CssTokenType.function) {
        parenDepth++;
        continue;
      }
      if (token.type == CssTokenType.punctuation) {
        if (token.text == '(' || token.text == '[') {
          parenDepth++;
        } else if (token.text == ')' || token.text == ']') {
          if (parenDepth > 0) {
            parenDepth--;
          }
        } else if (token.text == ',' && parenDepth == 0) {
          pieces.add(source.substring(start, token.start));
          start = token.end;
        }
      }
    }
    pieces.add(source.substring(start));
    return pieces.map((piece) => piece.trim()).where((piece) => piece.isNotEmpty).toList();
  }
}

class _SelectorBuilder {
  _SelectorBuilder(this.source, this.tokens);

  final String source;
  final List<CssToken> tokens;

  int _index = 0;
  int _lastEnd = 0;
  final List<SelectorStep> _steps = <SelectorStep>[];

  CssCombinator? _pendingCombinator;
  String? _tag;
  String? _id;
  String? _pseudoElement;
  bool _universal = false;
  bool _hasAny = false;
  final List<String> _classes = <String>[];
  final List<CssAttributeSelector> _attributes = <CssAttributeSelector>[];
  final List<CssPseudoClass> _pseudoClasses = <CssPseudoClass>[];

  List<SelectorStep>? build() {
    while (_index < tokens.length) {
      final token = tokens[_index];
      final sawSpace = token.start - _lastEnd > 0;
      if (token.type == CssTokenType.punctuation) {
        if (token.text == ',') {
          break;
        }
        if (token.text == '>') {
          if (!_flushCompound()) {
            return null;
          }
          _pendingCombinator = CssCombinator.child;
          _index++;
          _lastEnd = _previousEnd();
          continue;
        }
        if (token.text == '+') {
          if (!_flushCompound()) {
            return null;
          }
          _pendingCombinator = CssCombinator.adjacent;
          _index++;
          _lastEnd = _previousEnd();
          continue;
        }
        if (token.text == '~') {
          if (!_flushCompound()) {
            return null;
          }
          _pendingCombinator = CssCombinator.sibling;
          _index++;
          _lastEnd = _previousEnd();
          continue;
        }
        if (sawSpace) {
          _flushCompound();
        }
        switch (token.text) {
          case '.':
            _index++;
            final name = _takeName();
            if (name == null) {
              return null;
            }
            _classes.add(name);
            _hasAny = true;
          case '#':
            _index++;
            final name = _takeName();
            if (name == null) {
              return null;
            }
            _id ??= name;
            _hasAny = true;
          case '*':
            _index++;
            _universal = true;
            _hasAny = true;
          case '[':
            _index++;
            final attribute = _parseAttribute();
            if (attribute == null) {
              return null;
            }
            _attributes.add(attribute);
            _hasAny = true;
          case ':':
            _index++;
            if (!_parsePseudo()) {
              return null;
            }
          default:
            return null;
        }
        _lastEnd = _previousEnd();
        continue;
      }
      if (token.type == CssTokenType.ident) {
        if (sawSpace) {
          _flushCompound();
        }
        _tag ??= token.text;
        _hasAny = true;
        _index++;
        _lastEnd = _previousEnd();
        continue;
      }
      // tokenizer 会把 #x / #fff 整体识别成 hash / color，这里还原成 id 选择器。
      if (token.type == CssTokenType.hash || token.type == CssTokenType.color) {
        if (sawSpace) {
          _flushCompound();
        }
        _id ??= token.text.substring(1);
        _hasAny = true;
        _index++;
        _lastEnd = _previousEnd();
        continue;
      }
      return null;
    }
    if (!_flushCompound()) {
      return null;
    }
    if (_pendingCombinator != null) {
      return null;
    }
    return _steps.isEmpty ? null : List<SelectorStep>.of(_steps);
  }

  bool _flushCompound() {
    if (!_hasAny) {
      return _pendingCombinator == null;
    }
    final combinator = _steps.isEmpty ? null : (_pendingCombinator ?? CssCombinator.descendant);
    _steps.add(
      SelectorStep(
        combinator,
        CompoundSelector(
          tag: _tag,
          id: _id,
          classes: _classes,
          attributes: _attributes,
          pseudoClasses: _pseudoClasses,
          pseudoElement: _pseudoElement,
          isUniversal: _universal,
        ),
      ),
    );
    _pendingCombinator = null;
    _tag = null;
    _id = null;
    _pseudoElement = null;
    _universal = false;
    _hasAny = false;
    _classes.clear();
    _attributes.clear();
    _pseudoClasses.clear();
    return true;
  }

  int _previousEnd() => tokens[_index - 1].end;

  String? _takeName() {
    if (_index >= tokens.length) {
      return null;
    }
    final token = tokens[_index];
    if (token.type != CssTokenType.ident && token.type != CssTokenType.number) {
      return null;
    }
    _index++;
    return token.text;
  }

  bool _parsePseudo() {
    var doubleColon = false;
    if (_index < tokens.length && tokens[_index].isPunctuation(':')) {
      doubleColon = true;
      _index++;
    }
    if (_index >= tokens.length) {
      return false;
    }
    final nameToken = tokens[_index];
    if (nameToken.type == CssTokenType.function) {
      final name = nameToken.text.toLowerCase();
      _index++;
      final argument = _takeParenthesized();
      if (argument == null) {
        return false;
      }
      if (name == 'global' || name == 'local') {
        final inner = CssSelectorParser().parse(argument);
        if (inner == null) {
          return false;
        }
        _mergeInner(inner);
        return true;
      }
      if (name == 'not') {
        final inner = CssSelectorParser().parseSelectorList(argument);
        if (inner.isEmpty) {
          return false;
        }
        _pseudoClasses.add(CssPseudoClass.not(inner));
        _hasAny = true;
        return true;
      }
      if (name == 'is' || name == 'where') {
        final inner = CssSelectorParser().parseSelectorList(argument);
        if (inner.isEmpty) {
          return false;
        }
        _pseudoClasses.add(CssPseudoClass.any(name, inner));
        _hasAny = true;
        return true;
      }
      _pseudoClasses.add(CssPseudoClass.state(name));
      _hasAny = true;
      return true;
    }
    if (nameToken.type != CssTokenType.ident) {
      return false;
    }
    final name = nameToken.text.toLowerCase();
    _index++;
    _hasAny = true;
    if (doubleColon) {
      _pseudoElement = name;
      return true;
    }
    switch (name) {
      case 'before':
      case 'after':
      case 'first-line':
      case 'first-letter':
      case 'placeholder':
      case 'selection':
        _pseudoElement = name;
      case 'first-child':
        _pseudoClasses.add(CssPseudoClass.firstChild);
      case 'last-child':
        _pseudoClasses.add(CssPseudoClass.lastChild);
      case 'only-child':
        _pseudoClasses.add(CssPseudoClass.onlyChild);
      case 'root':
        _pseudoClasses.add(CssPseudoClass.root);
      default:
        _pseudoClasses.add(CssPseudoClass.state(name));
    }
    return true;
  }

  String? _takeParenthesized() {
    var depth = 1;
    final start = _index;
    while (_index < tokens.length) {
      final token = tokens[_index];
      // 函数名 token 已经吞掉了自己的左括号，这里补计一层嵌套。
      if (token.type == CssTokenType.function) {
        depth++;
        _index++;
        continue;
      }
      if (token.type == CssTokenType.punctuation) {
        if (token.text == '(') {
          depth++;
        } else if (token.text == ')') {
          depth--;
          if (depth == 0) {
            final text = source.substring(tokens[start].start, token.start).trim();
            _index++;
            return text;
          }
        }
      }
      _index++;
    }
    return null;
  }

  void _mergeInner(CssSelector inner) {
    for (var i = 0; i < inner.steps.length; i++) {
      final step = inner.steps[i];
      final compound = step.compound;
      if (i > 0) {
        _flushCompound();
        _pendingCombinator = step.combinator ?? CssCombinator.descendant;
      }
      _tag ??= compound.tag;
      _id ??= compound.id;
      _classes.addAll(compound.classes);
      _attributes.addAll(compound.attributes);
      _pseudoClasses.addAll(compound.pseudoClasses);
      if (compound.pseudoElement != null) {
        _pseudoElement = compound.pseudoElement;
      }
      if (compound.isUniversal) {
        _universal = true;
      }
      _hasAny = true;
    }
  }

  CssAttributeSelector? _parseAttribute() {
    if (_index >= tokens.length || tokens[_index].type != CssTokenType.ident) {
      return null;
    }
    var name = tokens[_index].text.toLowerCase();
    _index++;
    if (_index < tokens.length &&
        tokens[_index].isPunctuation('|') &&
        _index + 1 < tokens.length &&
        tokens[_index + 1].type == CssTokenType.ident) {
      name = tokens[_index + 1].text.toLowerCase();
      _index += 2;
    }
    if (_index >= tokens.length) {
      return null;
    }
    if (tokens[_index].isPunctuation(']')) {
      _index++;
      return CssAttributeSelector(name: name);
    }
    final operatorText = StringBuffer();
    while (_index < tokens.length &&
        tokens[_index].type == CssTokenType.punctuation &&
        !tokens[_index].isPunctuation(']')) {
      operatorText.write(tokens[_index].text);
      _index++;
      if (operatorText.toString().endsWith('=')) {
        break;
      }
    }
    final text = operatorText.toString();
    if (!text.endsWith('=')) {
      return null;
    }
    final operator = _operatorFromText(text.substring(0, text.length - 1));
    if (operator == null || _index >= tokens.length) {
      return null;
    }
    final valueToken = tokens[_index];
    String value;
    if (valueToken.type == CssTokenType.string ||
        valueToken.type == CssTokenType.ident ||
        valueToken.type == CssTokenType.number) {
      value = valueToken.text;
      _index++;
    } else {
      return null;
    }
    var ignoreCase = false;
    if (_index < tokens.length && tokens[_index].type == CssTokenType.ident) {
      final flag = tokens[_index].text.toLowerCase();
      if (flag == 'i') {
        ignoreCase = true;
        _index++;
      } else if (flag == 's') {
        _index++;
      }
    }
    if (_index >= tokens.length || !tokens[_index].isPunctuation(']')) {
      return null;
    }
    _index++;
    return CssAttributeSelector(
      name: name,
      operator: operator,
      value: value,
      ignoreCase: ignoreCase,
    );
  }

  static AttributeOperator? _operatorFromText(String text) {
    if (text.isEmpty) {
      return AttributeOperator.equals;
    }
    if (text == '~') {
      return AttributeOperator.includes;
    }
    if (text == '|') {
      return AttributeOperator.dashMatch;
    }
    if (text == '^') {
      return AttributeOperator.prefix;
    }
    if (text == _dollarSign) {
      return AttributeOperator.suffix;
    }
    if (text == '*') {
      return AttributeOperator.substring;
    }
    return null;
  }

  // U+0024，用于 [a$=b]；写成常量避免字符串插值把它当成变量起点。
  static final String _dollarSign = String.fromCharCode(0x24);
}

/// 一条匹配到的声明块。
class MatchedDeclaration {
  const MatchedDeclaration({
    required this.rule,
    required this.declarations,
    required this.specificity,
    required this.sourceIndex,
  });

  /// 命中的规则。
  final CssRule rule;

  /// 该规则的声明（属性名 -> 原始值字符串）。
  final Map<String, String> declarations;

  /// 规则选择器的 specificity。
  final Specificity specificity;

  /// 规则在样式表中的出现顺序。
  final int sourceIndex;

  /// 外包的 at-rule（@media / @container），没有则为 null。
  CssAtRule? get atRule => rule.atRule;

  /// 压缩后的 specificity 整数，方便比较。
  int get specificityValue => specificity.value;

  @override
  String toString() => 'MatchedDeclaration(${rule.selector!.text}, $specificity)';
}

/// 给定元素链与状态，返回所有匹配的规则（按 specificity 升序、同分保持源码顺序）。
///
/// states 例如 {'hover'}；pseudo 为 'before' / 'after' / 其它伪元素名，null 表示元素本体。
/// 本函数不做 @media / @container 求值，调用方应先用媒体上下文过滤 sheet.rules。
List<MatchedDeclaration> match(
  CssStyleSheet sheet,
  ElementPath element, {
  Set<String> states = const <String>{},
  String? pseudo,
}) {
  final matched = <MatchedDeclaration>[];
  for (var index = 0; index < sheet.rules.length; index++) {
    final rule = sheet.rules[index];
    for (final selector in rule.selectors) {
      if (!selector.matches(element, states: states, pseudo: pseudo)) {
        continue;
      }
      matched.add(
        MatchedDeclaration(
          rule: rule,
          declarations: rule.declarations,
          specificity: selector.specificity,
          sourceIndex: index,
        ),
      );
    }
  }
  matched.sort((a, b) {
    final bySpecificity = a.specificity.compareTo(b.specificity);
    if (bySpecificity != 0) {
      return bySpecificity;
    }
    return a.sourceIndex.compareTo(b.sourceIndex);
  });
  return matched;
}
