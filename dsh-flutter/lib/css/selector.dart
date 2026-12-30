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
    Set<String> states = const <String>{},
  })  : classes = Set<String>.unmodifiable(classes),
        attributes = Map<String, String>.unmodifiable(attributes),
        states = Set<String>.unmodifiable(states);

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

  /// 该元素**自身**持有的交互状态（`hover` / `focus` / `active` …），审计 #102。
  ///
  /// 为什么节点要自带：`:focus` / `:hover` 这类不冒泡的状态对**主体元素**成立，
  /// 对本选择器向左匹配到的祖先/兄弟不成立。旧实现把调用方给的同一个 flat 集合
  /// 沿祖先链原样传下去，于是 `.panel:focus .input` 在 `.input` 获得焦点时
  /// 被误判为命中（`:focus` 本该检查 `.panel`，却检查了 `.input` 的状态）。
  ///
  /// **缺省为空集**，含义是「本节点没有自己的状态声明」——此时匹配退回调用方传入
  /// 的 states（原口径）：调用方的 states 描述的是**这次计算所用的交互链**
  /// （例如测试传 `{'active'}` 表示 `.warningTrigger:active` 成立）。
  ///
  /// 只有节点**显式**提供了 states 时，才用它覆盖调用方值 —— 那是「这个祖先确实
  /// 没有该状态」的声明。审计 #102 的原意靠这条区分实现：主体层用调用方 states，
  /// 祖先层若未声明就沿用同一链，若声明了就按自己来。
  final Set<String> states;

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

  /// :nth-child(an+b) / :nth-last-child(an+b) / :nth-of-type / :nth-last-of-type（审计 #101）。
  nth,
}

/// 一个伪类。
class CssPseudoClass {
  const CssPseudoClass.state(this.name)
      : kind = PseudoClassKind.state,
        selectors = const <CssSelector>[],
        contributesSpecificity = true,
        nthA = 0,
        nthB = 0,
        nthFromEnd = false,
        nthOfType = false;

  const CssPseudoClass._(this.name, this.kind, this.selectors, this.contributesSpecificity)
      : nthA = 0,
        nthB = 0,
        nthFromEnd = false,
        nthOfType = false;

  /// :nth-child / :nth-last-child / :nth-of-type / :nth-last-of-type 的参数（an+b）。
  const CssPseudoClass.nth(
    this.name,
    this.nthA,
    this.nthB, {
    bool fromEnd = false,
    bool ofType = false,
  })  : kind = PseudoClassKind.nth,
        selectors = const <CssSelector>[],
        contributesSpecificity = true,
        nthFromEnd = fromEnd,
        nthOfType = ofType;

  /// 伪类名（小写、不含冒号）。
  final String name;

  /// 匹配种类。
  final PseudoClassKind kind;

  /// :not / :is / :where 的参数选择器。
  final List<CssSelector> selectors;

  /// 是否计入 specificity（:where 为 false）。
  final bool contributesSpecificity;

  /// :nth-* 的 `a`（步长，`odd` = 2、`even` = 2、纯整数 = 0）。
  final int nthA;

  /// :nth-* 的 `b`（偏移）。
  final int nthB;

  /// 是否从末尾数（:nth-last-*）。
  final bool nthFromEnd;

  /// 是否只数同标签的兄弟（:nth-of-type 系列）。
  final bool nthOfType;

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
        case PseudoClassKind.nth:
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
    // 审计 #102：祖先/兄弟层的 states 取该节点自己的**声明**；节点没有声明
    // （`states` 为空集）时退回调用方传入的链状态 —— 严格区分「这个节点没有该状态」
    // 与「没有为这个节点提供状态信息」两种情况。
    // 这条回落是必须的：`.warningTrigger:active .warningTag` 的 :active 属于祖先，
    // 而祖先节点本身不带 states 字段，只有调用方知道整条链处于 active。
    Set<String> statesFor(ElementPath node) =>
        node.states.isEmpty ? states : node.states;
    switch (step.combinator!) {
      case CssCombinator.child:
        final parent = element.parent;
        return parent != null &&
            _matchesStep(index - 1, parent, statesFor(parent), null);
      case CssCombinator.descendant:
        var ancestor = element.parent;
        while (ancestor != null) {
          if (_matchesStep(index - 1, ancestor, statesFor(ancestor), null)) {
            return true;
          }
          ancestor = ancestor.parent;
        }
        return false;
      case CssCombinator.adjacent:
        final sibling = element.previousSibling;
        return sibling != null &&
            _matchesStep(index - 1, sibling, statesFor(sibling), null);
      case CssCombinator.sibling:
        var sibling = element.previousSibling;
        while (sibling != null) {
          if (_matchesStep(index - 1, sibling, statesFor(sibling), null)) {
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
        // 审计 #103：空期望值不可能匹配任何词（Selectors 4：`~=""` 恒不匹配）。
        // 旧实现 `''.split(/\s+/)` 得到 `['']`，于是 `[attr~=""]` 命中空属性。
        // 同理期望值本身含空白时也不可能作为单个「词」出现。
        if (right.isEmpty || RegExp(r'\s').hasMatch(right)) return false;
        return left.split(RegExp(r'\s+')).where((String s) => s.isNotEmpty).contains(right);
      case AttributeOperator.dashMatch:
        // 审计 #103：`|=""` 同样恒不匹配（空前缀 + '-' 不是合法的语言子码形式）。
        if (right.isEmpty) return false;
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

  /// :nth-child(an+b) / :nth-last-child(an+b)（审计 #101）。
  ///
  /// 1 基位置 pos 满足 `pos = a*n + b`（n >= 0）即命中：`a==0` 时只判断 `pos == b`，
  /// 否则要求 `(pos - b) % a == 0 && (pos - b) / a >= 0`。
  ///
  /// `:nth-of-type` / `:nth-last-of-type` 需要「同标签兄弟序号」，而 [ElementPath]
  /// 只带全部兄弟的 index/siblingCount，没有按标签分组的信息 —— 这里**明确返回
  /// 不匹配**，而不是用全部兄弟序号假装支持（那会把 `li:nth-of-type(2)` 应用到
  /// 任意第二个子元素）。
  static bool _matchesNth(CssPseudoClass pseudoClass, ElementPath element) {
    if (pseudoClass.nthOfType) {
      return false;
    }
    // 1 基位置；从末尾数时用 siblingCount - index。
    final int pos = pseudoClass.nthFromEnd
        ? element.siblingCount - element.index
        : element.index + 1;
    final int a = pseudoClass.nthA;
    final int b = pseudoClass.nthB;
    if (a == 0) {
      return pos == b;
    }
    final int diff = pos - b;
    if (diff % a != 0) {
      return false;
    }
    return diff ~/ a >= 0;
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
      case PseudoClassKind.nth:
        return _matchesNth(pseudoClass, element);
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

  /// 解析 `:nth-child(...)` / `:nth-last-child(...)` / `:nth-of-type(...)` /
  /// `:nth-last-of-type(...)` 的 an+b 参数（审计 #101）。
  ///
  /// 支持的写法：整数（`3`）、`odd`（2n+1）、`even`（2n）、`an+b` / `an-b`（`2n+1`、
  /// `2n-1`、`-n+3`）、纯 `an`（`3n`）。解析失败返回 null，调用方退回 state 伪类
  /// （保持旧行为，不把不认识的参数误当匹配）。
  static CssPseudoClass? _nthPseudoClass(String name, String rawArgument) {
    final String lowered = name.toLowerCase();
    bool fromEnd;
    bool ofType;
    if (lowered == 'nth-child') {
      fromEnd = false;
      ofType = false;
    } else if (lowered == 'nth-last-child') {
      fromEnd = true;
      ofType = false;
    } else if (lowered == 'nth-of-type') {
      fromEnd = false;
      ofType = true;
    } else if (lowered == 'nth-last-of-type') {
      fromEnd = true;
      ofType = true;
    } else {
      return null;
    }
    final String arg = rawArgument.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
    if (arg.isEmpty) {
      return null;
    }
    if (arg == 'odd') {
      return CssPseudoClass.nth(name, 2, 1, fromEnd: fromEnd, ofType: ofType);
    }
    if (arg == 'even') {
      return CssPseudoClass.nth(name, 2, 0, fromEnd: fromEnd, ofType: ofType);
    }
    // 纯整数。
    final int? plain = int.tryParse(arg);
    if (plain != null) {
      return CssPseudoClass.nth(name, 0, plain, fromEnd: fromEnd, ofType: ofType);
    }
    // an+b / an-b / an / -n+b：先按 'n' 拆成两段。
    final int nIndex = arg.indexOf('n');
    if (nIndex < 0) {
      return null;
    }
    final String aPart = arg.substring(0, nIndex);
    int a;
    if (aPart.isEmpty || aPart == '+') {
      a = 1;
    } else if (aPart == '-') {
      a = -1;
    } else {
      final int? parsed = int.tryParse(aPart);
      if (parsed == null) {
        return null;
      }
      a = parsed;
    }
    final String bPart = arg.substring(nIndex + 1);
    int b = 0;
    if (bPart.isNotEmpty) {
      final int? parsed = int.tryParse(bPart);
      if (parsed == null) {
        return null;
      }
      b = parsed;
    }
    return CssPseudoClass.nth(name, a, b, fromEnd: fromEnd, ofType: ofType);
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
      // 审计 #101：`:nth-child(2n+1)` 这类函数伪类的**参数**必须进选择器模型，
      // 否则 `:nth-child(2)` 与 `:nth-child(odd)` 解析成完全相同的选择器。
      final CssPseudoClass? nth = _nthPseudoClass(name, argument);
      if (nth != null) {
        _pseudoClasses.add(nth);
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
    this.layerRank = 1 << 30,
    this.layered = false,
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

  /// 层叠层序号（审计 #99）：数字越大优先级越高；未分层用极大值。
  final int layerRank;

  /// 是否来自分层（`@layer`）规则。未分层的 normal 规则赢过所有分层 normal 规则。
  final bool layered;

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
  // 审计 #99：层叠层序表。规范（CSS Cascade 5）：`@layer a, b;` 或按出现顺序
  // 首次建立的层，**后声明者优先级更高**；未分层（unlayered）normal 规则赢过
  // 所有分层 normal 规则；important 的层序**整体反转**。
  //
  // 这里按「层名首次出现的顺序」编号（从样式表自身的 @layer 序言与规则顺序推出），
  // 数字越大越靠后；未分层用 null（单独处理）。
  final Map<String, int> layerOrder = <String, int>{};
  void noteLayer(String path) {
    if (path.isEmpty) return;
    layerOrder.putIfAbsent(path, () => layerOrder.length);
  }
  for (final CssAtRule atRule in sheet.atRules) {
    if (atRule.name != 'layer') continue;
    // `@layer a, b;` 的 prelude 是逗号分隔的层名列表。
    for (final String piece in atRule.prelude.split(',')) {
      final String name = piece.trim();
      if (name.isNotEmpty) noteLayer(name);
    }
  }
  for (final CssRule rule in sheet.rules) {
    for (int i = 1; i <= rule.layerPath.length; i++) {
      noteLayer(rule.layerPath.sublist(0, i).join('.'));
    }
  }

  final matched = <MatchedDeclaration>[];
  for (var index = 0; index < sheet.rules.length; index++) {
    final rule = sheet.rules[index];
    // 审计 #100：**每条规则只产出一条** MatchedDeclaration。
    //
    // 旧实现每命中一个分支就 push 一条，于是 `.a, .a.b { ... }` 这种列表里
    // 两个分支同时命中时，同一份声明在层叠顺序里出现两次；另一条 specificity
    // 夹在两者之间的规则排序后会被夹在 R 的两份副本中间，R 的声明被覆盖两遍，
    // 最终值与浏览器不同。
    //
    // 规范（Selectors 4 / CSS Cascade 5）：一条规则的 specificity 取**命中分支里的
    // 最大值**（Chrome 亦如此）；列表内其它未命中分支不参与。
    Specificity? bestSpecificity;
    for (final selector in rule.selectors) {
      if (!selector.matches(element, states: states, pseudo: pseudo)) {
        continue;
      }
      if (bestSpecificity == null ||
          selector.specificity.compareTo(bestSpecificity) > 0) {
        bestSpecificity = selector.specificity;
      }
    }
    if (bestSpecificity == null) {
      continue;
    }
    matched.add(
      MatchedDeclaration(
        rule: rule,
        declarations: rule.declarations,
        specificity: bestSpecificity,
        sourceIndex: index,
        layerRank: rule.layerPath.isEmpty
            ? 1 << 30
            : (layerOrder[rule.layerPath.join('.')] ?? 0),
        layered: rule.layerPath.isNotEmpty,
      ),
    );
  }
  // 排序键：specificity 升序 -> 源码顺序。**层序不在这里排** —— 层序优先于
  // specificity（见 cascade.dart 的层叠循环，那里按 normal/important 分别处理）。
  matched.sort((a, b) {
    final bySpecificity = a.specificity.compareTo(b.specificity);
    if (bySpecificity != 0) {
      return bySpecificity;
    }
    return a.sourceIndex.compareTo(b.sourceIndex);
  });
  return matched;
}
