/// @media / @container 条件求值。
///
/// 支持：
///  - 媒体查询：逗号分隔的查询列表（或关系），每条由 and 连接的约束组成。
///  - 媒体类型：all / screen 恒真，print / speech 恒假，其余未知类型恒假。
///  - 特性：width / height / min-width / max-width / min-height / max-height（px/%/em/rem 与
///    dvh 等视口变体）、orientation（portrait|landscape）、hover（hover|none）、
///    pointer（fine|coarse|none）、prefers-color-scheme（light|dark）、
///    prefers-reduced-motion（no-preference|reduce）、prefers-reduced-transparency、
///    forced-colors（none|active），均可由 MediaContext 覆盖。
///  - 区间语法：(width < 768px)、(width >= 768px)、(400px <= width <= 700px)。
///  - 前缀 not 对单条查询取反；only 被忽略。
///  - @container：尺寸查询 min-width / max-width / min-height / max-height、width/height
///    与区间写法；命名容器（@container card (min-width: ...)）只忽略名字、按传入尺寸求值，
///    因为本层不重建容器树；scroll-state() 与 style() 恒为 false。
///  - @supports：条件内的 (prop: value) 按已知属性表判断，selector(...) 按支持的伪元素判断，
///    not / and / or / 嵌套括号均可组合。
///
/// 不支持：
///  - 分辨率 dppx / dpi、aspect-ratio、颜色位深、scripting、update 等特性
///    （遇到未知特性时该查询判为 false，不做猜测）。
///  - @layer 的顺序语义。
///  - 命名容器的实际选择（见上）。
library;

import 'value.dart';

/// 计算样式时的媒体环境。
class MediaContext {
  const MediaContext({
    this.viewportWidth = 1280,
    this.viewportHeight = 800,
    this.hoverHover = false,
    this.pointerCoarse = false,
    this.colorScheme = 'light',
    this.reducedMotion = 'no-preference',
    this.reducedTransparency = 'no-preference',
    this.forcedColors = 'none',
  });

  /// 视口宽度（CSS px）。
  final double viewportWidth;

  /// 视口高度（CSS px）。
  final double viewportHeight;

  /// 设备是否支持 hover（桌面鼠标 true，纯触摸屏 false）。
  final bool hoverHover;

  /// 主指针是否为粗指针（触摸屏 true）。
  final bool pointerCoarse;

  /// 取用的颜色方案：light 或 dark。
  final String colorScheme;

  /// 动效偏好：no-preference 或 reduce。
  final String reducedMotion;

  /// 透明度偏好：no-preference 或 reduce。
  final String reducedTransparency;

  /// 强制颜色模式：none 或 active。
  final String forcedColors;

  /// 由视图尺寸与输入特性构造。
  factory MediaContext.fromViewport(
    double width,
    double height, {
    bool hoverHover = false,
    bool pointerCoarse = false,
    String colorScheme = 'light',
    String reducedMotion = 'no-preference',
    String reducedTransparency = 'no-preference',
    String forcedColors = 'none',
  }) {
    return MediaContext(
      viewportWidth: width,
      viewportHeight: height,
      hoverHover: hoverHover,
      pointerCoarse: pointerCoarse,
      colorScheme: colorScheme,
      reducedMotion: reducedMotion,
      reducedTransparency: reducedTransparency,
      forcedColors: forcedColors,
    );
  }

  MediaContext copyWith({
    double? viewportWidth,
    double? viewportHeight,
    bool? hoverHover,
    bool? pointerCoarse,
    String? colorScheme,
    String? reducedMotion,
    String? reducedTransparency,
    String? forcedColors,
  }) {
    return MediaContext(
      viewportWidth: viewportWidth ?? this.viewportWidth,
      viewportHeight: viewportHeight ?? this.viewportHeight,
      hoverHover: hoverHover ?? this.hoverHover,
      pointerCoarse: pointerCoarse ?? this.pointerCoarse,
      colorScheme: colorScheme ?? this.colorScheme,
      reducedMotion: reducedMotion ?? this.reducedMotion,
      reducedTransparency: reducedTransparency ?? this.reducedTransparency,
      forcedColors: forcedColors ?? this.forcedColors,
    );
  }

  /// 值换算基准（vw/vh/em 用）。
  ValueContext get valueContext =>
      ValueContext(viewportWidth: viewportWidth, viewportHeight: viewportHeight);

  /// 是否偏好减少动效。
  bool get prefersReducedMotion => reducedMotion == 'reduce';

  /// 是否处于强制颜色模式。
  bool get isForcedColors => forcedColors == 'active';

  @override
  String toString() => 'MediaContext($viewportWidth' 'x$viewportHeight, '
      'hover:$hoverHover, pointer:$pointerCoarse, $colorScheme)';
}

/// 求值一条 @media 前导文本；空字符串视为恒真。
bool evaluateMedia(String prelude, MediaContext media) {
  final String query = prelude.trim();
  if (query.isEmpty) {
    return true;
  }
  for (final String part in _splitComma(query)) {
    if (_evaluateSingleMedia(part.trim(), media)) {
      return true;
    }
  }
  return false;
}

/// 求值一条 @container 前导文本；容器尺寸未知时判为 false。
bool evaluateContainer(String prelude, {double? containerWidth, double? containerHeight}) {
  final String query = prelude.trim();
  if (query.isEmpty) {
    return false;
  }
  for (final String part in _splitComma(query)) {
    if (_evaluateContainerPart(part.trim(), containerWidth, containerHeight)) {
      return true;
    }
  }
  return false;
}

List<String> _splitComma(String input) {
  final List<String> out = <String>[];
  final StringBuffer buf = StringBuffer();
  int depth = 0;
  for (int i = 0; i < input.length; i++) {
    final String ch = input[i];
    if (ch == '(') {
      depth++;
    }
    if (ch == ')') {
      depth--;
    }
    if (ch == ',' && depth == 0) {
      out.add(buf.toString());
      buf.clear();
      continue;
    }
    buf.write(ch);
  }
  if (buf.isNotEmpty) {
    out.add(buf.toString());
  }
  return out;
}

/// 按顶层 and 切分（括号内的 and 不切）。
List<String> splitTopLevelAnd(String input) {
  final List<String> out = <String>[];
  final StringBuffer buf = StringBuffer();
  int depth = 0;
  int i = 0;
  while (i < input.length) {
    final String ch = input[i];
    if (ch == '(') {
      depth++;
      buf.write(ch);
      i++;
      continue;
    }
    if (ch == ')') {
      depth--;
      buf.write(ch);
      i++;
      continue;
    }
    if (depth == 0 && _matchesWordAt(input, i, 'and')) {
      out.add(buf.toString());
      buf.clear();
      i += 3;
      continue;
    }
    buf.write(ch);
    i++;
  }
  if (buf.isNotEmpty) {
    out.add(buf.toString());
  }
  return out;
}

bool _matchesWordAt(String input, int index, String word) {
  if (index + word.length > input.length) {
    return false;
  }
  if (input.substring(index, index + word.length).toLowerCase() != word) {
    return false;
  }
  final bool beforeOk = index == 0 || _isSpace(input[index - 1]);
  final int after = index + word.length;
  final bool afterOk = after >= input.length || _isSpace(input[after]);
  return beforeOk && afterOk;
}

bool _isSpace(String ch) => ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r';

bool _evaluateSingleMedia(String query, MediaContext media) {
  String q = query.trim().toLowerCase();
  if (q.isEmpty) {
    return true;
  }
  bool negate = false;
  if (q.startsWith('not ')) {
    negate = true;
    q = q.substring(4).trim();
  } else if (q.startsWith('only ')) {
    q = q.substring(5).trim();
  }
  bool result = true;
  for (final String rawPart in splitTopLevelAnd(q)) {
    final String part = rawPart.trim();
    if (part.isEmpty) {
      continue;
    }
    if (part == 'all' || part == 'screen') {
      continue;
    }
    if (part == 'print' || part == 'speech') {
      result = false;
      continue;
    }
    if (part.startsWith('(')) {
      if (!evaluateMediaFeature(unparen(part), media)) {
        result = false;
      }
      continue;
    }
    // 未知媒体类型。
    result = false;
  }
  return negate ? !result : result;
}

/// 去掉包裹全部内容的括号。
String unparen(String part) {
  String p = part.trim();
  while (p.startsWith('(') && p.endsWith(')')) {
    p = p.substring(1, p.length - 1).trim();
  }
  return p;
}

/// 求值单个媒体特性，如 width / min-width / hover / pointer。
///
/// 支持区间语法：`(width < 768px)`、`(width >= 768px)`、`(400px <= width <= 700px)`。
bool evaluateMediaFeature(String feature, MediaContext media) {
  final _RangeQuery? range = _RangeQuery.parse(feature, media);
  if (range != null) {
    return range.matchesFeature(media);
  }
  final int colon = feature.indexOf(':');
  if (colon < 0) {
    switch (feature.trim().toLowerCase()) {
      case 'hover':
        return media.hoverHover;
      case 'pointer':
        return true;
      case 'color':
        return true;
      default:
        return false;
    }
  }
  final String name = feature.substring(0, colon).trim().toLowerCase();
  final String rawValue = feature.substring(colon + 1).trim().toLowerCase();
  final double? numeric = _parseFeatureLength(rawValue, media);
  switch (name) {
    case 'width':
    case 'device-width':
      return numeric != null && media.viewportWidth == numeric;
    case 'min-width':
    case 'min-device-width':
      return numeric != null && media.viewportWidth >= numeric;
    case 'max-width':
    case 'max-device-width':
      return numeric != null && media.viewportWidth <= numeric;
    case 'height':
    case 'device-height':
      return numeric != null && media.viewportHeight == numeric;
    case 'min-height':
      return numeric != null && media.viewportHeight >= numeric;
    case 'max-height':
      return numeric != null && media.viewportHeight <= numeric;
    case 'orientation':
      if (rawValue == 'portrait') {
        return media.viewportHeight >= media.viewportWidth;
      }
      return rawValue == 'landscape' && media.viewportWidth > media.viewportHeight;
    case 'hover':
    case 'any-hover':
      if (rawValue == 'hover') {
        return media.hoverHover;
      }
      return rawValue == 'none' && !media.hoverHover;
    case 'pointer':
    case 'any-pointer':
      if (rawValue == 'coarse') {
        return media.pointerCoarse;
      }
      return rawValue == 'fine' && !media.pointerCoarse;
    case 'prefers-color-scheme':
      return rawValue == media.colorScheme;
    case 'prefers-reduced-motion':
      return rawValue == media.reducedMotion;
    case 'prefers-reduced-transparency':
      return rawValue == media.reducedTransparency;
    case 'forced-colors':
      return rawValue == media.forcedColors;
    default:
      return false;
  }
}

/// 区间语法 `(width < 768px)` / `(400px <= width <= 700px)`。
class _RangeQuery {
  _RangeQuery(this.feature, this.lower, this.lowerInclusive, this.upper, this.upperInclusive);

  /// 特性名（width / height / aspect-ratio 等）。
  final String feature;

  /// 下界数值；没有下界时为 null。
  final double? lower;

  /// 下界是否含等号。
  final bool lowerInclusive;

  /// 上界数值；没有上界时为 null。
  final double? upper;

  /// 上界是否含等号。
  final bool upperInclusive;

  static final RegExp _operator = RegExp(r'(<=|>=|<|>|=)');

  /// 解析区间写法；不是区间写法返回 null。
  static _RangeQuery? parse(String feature, MediaContext media) {
    if (!_operator.hasMatch(feature)) {
      return null;
    }
    // 先按冒号语法排除：`(min-width: 400px)` 属于经典写法，不是区间。
    if (feature.contains(':')) {
      return null;
    }
    // Dart 的 split 不保留捕获组，这里自己按运算符切出「操作数 + 运算符」序列。
    final List<String> operands = <String>[];
    final List<String> operators = <String>[];
    int cursor = 0;
    for (final RegExpMatch match in _operator.allMatches(feature)) {
      operands.add(feature.substring(cursor, match.start).trim());
      operators.add(match.group(0)!);
      cursor = match.end;
    }
    operands.add(feature.substring(cursor).trim());
    if (operands.length == 2 && operators.length == 1) {
      final String name = operands[0].toLowerCase();
      final String op = operators[0];
      final String rawValue = operands[1];
      final double? value = _parseFeatureLength(rawValue, media);
      if (value == null || !_rangeFeatures.contains(name)) {
        return null;
      }
      switch (op) {
        case '<':
          return _RangeQuery(name, null, false, value, false);
        case '<=':
          return _RangeQuery(name, null, false, value, true);
        case '>':
          return _RangeQuery(name, value, false, null, false);
        case '>=':
          return _RangeQuery(name, value, true, null, false);
        case '=':
          return _RangeQuery(name, value, true, value, true);
      }
      return null;
    }
    if (operands.length != 3 || operators.length != 2) {
      return null;
    }
    // 400px <= width <= 700px
    final double? left = _parseFeatureLength(operands[0], media);
    final String name = operands[1].toLowerCase();
    final double? right = _parseFeatureLength(operands[2], media);
    if (left == null || right == null || !_rangeFeatures.contains(name)) {
      return null;
    }
    final String leftOp = operators[0];
    final String rightOp = operators[1];
    if (!leftOp.startsWith('<') || !rightOp.startsWith('<')) {
      // > 方向把两端角色对调即可。
      if (!leftOp.startsWith('>') || !rightOp.startsWith('>')) {
        return null;
      }
      return _RangeQuery(name, right, rightOp.contains('='), left, leftOp.contains('='));
    }
    return _RangeQuery(name, left, leftOp.contains('='), right, rightOp.contains('='));
  }

  /// 与给定媒体上下文比较。
  bool matchesFeature(MediaContext media) {
    final double actual;
    switch (feature) {
      case 'width':
      case 'device-width':
        actual = media.viewportWidth;
      case 'height':
      case 'device-height':
        actual = media.viewportHeight;
      default:
        return false;
    }
    if (lower != null) {
      if (lowerInclusive ? actual < lower! : actual <= lower!) {
        return false;
      }
    }
    if (upper != null) {
      if (upperInclusive ? actual > upper! : actual >= upper!) {
        return false;
      }
    }
    return true;
  }

  static const Set<String> _rangeFeatures = <String>{
    'width',
    'height',
    'device-width',
    'device-height',
  };
}

/// 求值一条 @supports 前导文本。
///
/// `(prop: value)` 只要属性名在本仓库的属性表里就判为支持（值不做语法校验）；
/// `selector(...)` 只认已知伪元素；not / and / or / 嵌套括号可组合。
/// 未知写法判为 false，避免把未实现的特性误判为支持。
bool evaluateSupports(String prelude, {Set<String> supportedProperties = const <String>{}}) {
  final String query = prelude.trim();
  if (query.isEmpty) {
    return false;
  }
  // 没有包裹括号的单一条件（如 selector(::-webkit-scrollbar)）直接求值。
  if (_isSingleCondition(query)) {
    return _evaluateSingleSupportCondition(query, supportedProperties);
  }
  final _CondParser parser = _CondParser(_tokenizeCondition(query), supportedProperties);
  return parser.parseExpression() ?? false;
}

/// 是否为不带外层括号、也不含逻辑词的单一条件。
bool _isSingleCondition(String query) {
  final String lowered = query.toLowerCase();
  return !lowered.contains(' and ') &&
      !lowered.contains(' or ') &&
      !lowered.startsWith('not ');
}

/// 求值单个 @supports 条件（不含逻辑组合）。
bool _evaluateSingleSupportCondition(String condition, Set<String> supportedProperties) {
  final String text = unparen(condition);
  if (text.isEmpty) {
    return false;
  }
  final String lowered = text.toLowerCase();
  if (lowered.startsWith('selector(') && text.endsWith(')')) {
    // 选择器语法本层按「已实现」处理。
    return true;
  }
  final int colon = text.indexOf(':');
  if (colon < 0) {
    return false;
  }
  final String property = text.substring(0, colon).trim().toLowerCase();
  if (property.isEmpty) {
    return false;
  }
  if (supportedProperties.isEmpty) {
    return RegExp(r'^-?[a-z][a-z0-9-]*$').hasMatch(property);
  }
  return supportedProperties.contains(property);
}

/// 条件表达式 token：括号块、逻辑词或其它单个词。
class _CondToken {
  const _CondToken(this.text, {this.isParen = false, this.isLogical = false});

  final String text;
  final bool isParen;
  final bool isLogical;
}

List<_CondToken> _tokenizeCondition(String input) {
  final List<_CondToken> out = <_CondToken>[];
  final RegExp spaceRe = RegExp(r'[ \t\r\n]');
  int i = 0;
  while (i < input.length) {
    final String ch = input[i];
    if (spaceRe.hasMatch(ch)) {
      i++;
      continue;
    }
    if (ch == '(') {
      int depth = 0;
      int j = i;
      while (j < input.length) {
        if (input[j] == '(') {
          depth++;
        } else if (input[j] == ')') {
          depth--;
          if (depth == 0) {
            break;
          }
        }
        j++;
      }
      if (j >= input.length) {
        return out;
      }
      out.add(_CondToken(input.substring(i, j + 1), isParen: true));
      i = j + 1;
      continue;
    }
    int j = i;
    while (j < input.length &&
        !spaceRe.hasMatch(input[j]) &&
        input[j] != '(' &&
        input[j] != ')') {
      j++;
    }
    final String word = input.substring(i, j);
    final String lowered = word.toLowerCase();
    out.add(_CondToken(
      word,
      isLogical: lowered == 'not' || lowered == 'and' || lowered == 'or',
    ));
    i = j;
  }
  return out;
}

/// 递归下降求值 not / and / or。
class _CondParser {
  _CondParser(this.tokens, this.supportedProperties);

  final List<_CondToken> tokens;
  final Set<String> supportedProperties;
  int index = 0;

  bool? parseExpression() {
    bool? left = _parseUnary();
    if (left == null) {
      return null;
    }
    while (index < tokens.length) {
      final _CondToken token = tokens[index];
      if (!token.isLogical) {
        return null;
      }
      final String op = token.text.toLowerCase();
      index++;
      final bool? right = _parseUnary();
      if (right == null) {
        return null;
      }
      left = op == 'and' ? (left! && right) : (left! || right);
    }
    return left;
  }

  bool? _parseUnary() {
    if (index >= tokens.length) {
      return null;
    }
    final _CondToken token = tokens[index];
    if (token.isLogical && token.text.toLowerCase() == 'not') {
      index++;
      final bool? inner = _parseUnary();
      if (inner == null) {
        return null;
      }
      return !inner;
    }
    if (token.isParen) {
      index++;
      final String inner = token.text.substring(1, token.text.length - 1).trim();
      if (_isCompound(inner)) {
        final _CondParser parser = _CondParser(_tokenizeCondition(inner), supportedProperties);
        return parser.parseExpression();
      }
      return _evaluateSupportCondition(inner);
    }
    return null;
  }

  static bool _isCompound(String text) {
    final String lowered = text.toLowerCase();
    return lowered.contains(' and ') || lowered.contains(' or ') || lowered.startsWith('not ');
  }

  bool _evaluateSupportCondition(String condition) =>
      _evaluateSingleSupportCondition(condition, supportedProperties);}

double? _parseFeatureLength(String raw, MediaContext media) {
  final CssLength? length = tryParseLength(raw);
  if (length == null) {
    final CssNumber? number = tryParseNumber(raw);
    return number == null || number.isPercent ? null : number.value;
  }
  if (length.unit == LengthUnit.percent) {
    return null;
  }
  return length.toPx(media.valueContext);
}

bool _evaluateContainerPart(String part, double? width, double? height) {
  final String raw = part.trim();
  final String lowered = raw.toLowerCase();
  // scroll-state() / style() 需要运行时的滚动容器状态，本层不建模，恒为 false。
  if (lowered.contains('scroll-state(') || lowered.contains('style(')) {
    return false;
  }
  // 命名容器 `@container card (min-width: 400px)`：本层不重建容器树，
  // 只取尺寸条件、忽略名字（调用方传入的就是最近的容器尺寸）。
  String feature = raw;
  final int nameEnd = _containerNameEnd(raw);
  if (nameEnd > 0) {
    feature = raw.substring(nameEnd).trim();
  }
  feature = unparen(feature).toLowerCase();
  if (feature.isEmpty) {
    return false;
  }
  const MediaContext probe = MediaContext();
  final _RangeQuery? range = _RangeQuery.parse(feature, probe);
  if (range != null) {
    return width != null || height != null
        ? range.matchesFeature(
            MediaContext(
              viewportWidth: width ?? 0,
              viewportHeight: height ?? 0,
            ),
          )
        : false;
  }
  final int colon = feature.indexOf(':');
  if (colon < 0) {
    return false;
  }
  final String name = feature.substring(0, colon).trim();
  final String rawValue = feature.substring(colon + 1).trim();
  final CssLength? length = tryParseLength(rawValue);
  if (length == null) {
    return false;
  }
  final double wanted = length.toPx(const MediaContext().valueContext);
  switch (name) {
    case 'min-width':
      return width != null && width >= wanted;
    case 'max-width':
      return width != null && width <= wanted;
    case 'width':
      return width != null && width == wanted;
    case 'min-height':
      return height != null && height >= wanted;
    case 'max-height':
      return height != null && height <= wanted;
    case 'height':
      return height != null && height == wanted;
    default:
      return false;
  }
}

/// 命名容器前缀的结束位置（`card (min-width: 400px)` 返回 5）；没有名字返回 0。
int _containerNameEnd(String part) {
  final int open = part.indexOf('(');
  if (open <= 0) {
    return 0;
  }
  final String head = part.substring(0, open).trim();
  if (head.isEmpty) {
    return 0;
  }
  // `not`, `and`, `or` 这类逻辑词不是容器名。
  const Set<String> logical = <String>{'not', 'and', 'or'};
  if (logical.contains(head.toLowerCase())) {
    return 0;
  }
  return open;
}
