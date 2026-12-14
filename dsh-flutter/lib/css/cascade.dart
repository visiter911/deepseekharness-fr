/// 层叠（cascade）、继承与 CSS 变量解析。
///
/// 支持：
///  - 层叠顺序：match() 给出的规则按 specificity 升序、同 specificity 按源码顺序覆盖，
///    然后 !important 声明整体压过普通声明（含同属性内的 specificity 比较）。
///  - 简写展开：padding / margin / border / border-width|style|color / border-top|right|bottom|left /
///    border-inline|block / border-radius / flex / gap / overflow / inset /
///    inset-inline|block / background / font。展开发生在层叠过程中，所以低优先级简写
///    不会覆盖高优先级长属性。
///  - 继承：color / font-* / line-height / text-align / white-space / letter-spacing /
///    word-spacing / visibility / text-decoration / cursor 从父样式的最终值继承；
///    字号写成已解析的 px，避免 em 二次折算。
///  - CSS 变量：var(--x) 与 var(--x, fallback)，支持自定义属性之间的链式引用、
///    循环检测，以及元素自身覆盖祖先作用域。
///  - 作用域根（scope root）：宿主渲染的是一棵脱离浏览器的元素树，根元素没有
///    真实祖先。设计令牌却声明在 `body` / `body[data-ds-dark-theme]` / `:root`
///    这一类文档级选择器上，光靠「根元素 parent 为 null」匹配不到暗色覆盖。
///    [computeScopeRootStyle] 用一个合成的文档根元素（带当前主题的属性）先求一遍
///    样式，把解析好的自定义属性交给调用方，再作为整棵树继承的基座。
///  - @media / @container：先按 MediaContext / 容器尺寸过滤规则，再交给 match()。
///
/// 不支持：
///  - @supports / @layer 的顺序语义（parser 只记录最近的 at-rule，嵌套时只保留最内层条件）。
///  - var() 出现在属性名、选择器或简写拆不开的位置（例如只替换值文本，不重算语法）。
///  - !important 的动画 / 用户样式表（UA / user origin）分层。
///  - inherit / initial / unset / revert 关键字（按普通值保留，不做特殊求值）。
///  - grid 轨道、float、table 布局相关属性（归入 unsupported 集合，不影响其它属性）。
library;

import 'media.dart';
import 'selector.dart';
import 'style.dart';
import 'value.dart';

export 'media.dart';
export 'selector.dart'
    show
        CssAtRule,
        CssRule,
        CssPositionTryRule,
        CssStyleSheet,
        ElementPath,
        MatchedDeclaration,
        match;
export 'style.dart';
export 'value.dart';

/// 一次层叠的中间结果。
class CascadeResult {
  const CascadeResult({
    required this.declarations,
    required this.customProperties,
    required this.unsupported,
    required this.matched,
  });

  /// 展开简写、解析变量后参与计算的长属性表。
  final Map<String, String> declarations;

  /// 该元素作用域内解析完成的自定义属性（含祖先继承部分）。
  final Map<String, String> customProperties;

  /// 本层认识名字但不建模的属性（grid-*、transition、filter 等）。
  final Set<String> unsupported;

  /// 命中的规则（已按 specificity 升序、含媒体过滤结果）。
  final List<MatchedDeclaration> matched;
}

/// 计算一个元素的最终样式。
///
/// [containerWidth] / [containerHeight] 供 @container 求值；缺失时容器查询按 false 处理。
ComputedStyle computeStyle({
  required CssStyleSheet sheet,
  required ElementPath element,
  required MediaContext media,
  ComputedStyle? parentStyle,
  Set<String> states = const <String>{},
  String? pseudo,
  double? containerWidth,
  double? containerHeight,
}) {
  final CascadeResult cascade = cascadeDeclarations(
    sheet: sheet,
    element: element,
    media: media,
    parentStyle: parentStyle,
    states: states,
    pseudo: pseudo,
    containerWidth: containerWidth,
    containerHeight: containerHeight,
  );
  // 容器单位（cqw/cqh）需要容器尺寸；没有传容器尺寸时 ValueContext 回退到视口。
  final ValueContext rootContext = ValueContext(
    viewportWidth: media.viewportWidth,
    viewportHeight: media.viewportHeight,
    containerWidth: containerWidth,
    containerHeight: containerHeight,
  );
  final ComputedStyle style = ComputedStyle.fromDeclarations(
    cascade.declarations,
    parent: parentStyle,
    context: rootContext,
  );
  return ComputedStyle(
    width: style.width,
    height: style.height,
    minWidth: style.minWidth,
    minHeight: style.minHeight,
    maxWidth: style.maxWidth,
    maxHeight: style.maxHeight,
    aspectRatio: style.aspectRatio,
    paddingTop: style.paddingTop,
    paddingRight: style.paddingRight,
    paddingBottom: style.paddingBottom,
    paddingLeft: style.paddingLeft,
    marginTop: style.marginTop,
    marginRight: style.marginRight,
    marginBottom: style.marginBottom,
    marginLeft: style.marginLeft,
    borderTopWidth: style.borderTopWidth,
    borderRightWidth: style.borderRightWidth,
    borderBottomWidth: style.borderBottomWidth,
    borderLeftWidth: style.borderLeftWidth,
    borderTopColor: style.borderTopColor,
    borderRightColor: style.borderRightColor,
    borderBottomColor: style.borderBottomColor,
    borderLeftColor: style.borderLeftColor,
    borderTopStyle: style.borderTopStyle,
    borderRightStyle: style.borderRightStyle,
    borderBottomStyle: style.borderBottomStyle,
    borderLeftStyle: style.borderLeftStyle,
    borderTopLeftRadius: style.borderTopLeftRadius,
    borderTopRightRadius: style.borderTopRightRadius,
    borderBottomRightRadius: style.borderBottomRightRadius,
    borderBottomLeftRadius: style.borderBottomLeftRadius,
    boxSizing: style.boxSizing,
    display: style.display,
    flexDirection: style.flexDirection,
    flexWrap: style.flexWrap,
    justifyContent: style.justifyContent,
    alignItems: style.alignItems,
    alignSelf: style.alignSelf,
    justifySelf: style.justifySelf,
    justifyItems: style.justifyItems,
    gridTemplateColumns: style.gridTemplateColumns,
    gridTemplateRows: style.gridTemplateRows,
    gridTemplateAreas: style.gridTemplateAreas,
    gridAutoFlow: style.gridAutoFlow,
    gridColumn: style.gridColumn,
    gridRow: style.gridRow,
    alignContent: style.alignContent,
    flexGrow: style.flexGrow,
    flexShrink: style.flexShrink,
    flexBasis: style.flexBasis,
    gap: style.gap,
    rowGap: style.rowGap,
    columnGap: style.columnGap,
    position: style.position,
    top: style.top,
    right: style.right,
    bottom: style.bottom,
    left: style.left,
    zIndex: style.zIndex,
    overflow: style.overflow,
    overflowX: style.overflowX,
    overflowY: style.overflowY,
    backgroundColor: style.backgroundColor,
    backgroundImage: style.backgroundImage,
    gradient: style.gradient,
    boxShadow: style.boxShadow,
    opacity: style.opacity,
    transform: style.transform,
    transformOrigin: style.transformOrigin,
    fontSize: style.fontSize,
    fontWeight: style.fontWeight,
    fontFamily: style.fontFamily,
    lineHeight: style.lineHeight,
    lineHeightFactor: style.lineHeightFactor,
    letterSpacing: style.letterSpacing,
    wordSpacing: style.wordSpacing,
    textAlign: style.textAlign,
    whiteSpace: style.whiteSpace,
    textOverflow: style.textOverflow,
    color: style.color,
    textDecoration: style.textDecoration,
    visibility: style.visibility,
    cursor: style.cursor,
    backdropFilter: style.backdropFilter,
    containerType: style.containerType,
    containerName: style.containerName,
    lineClamp: style.lineClamp,
    anchorName: style.anchorName,
    positionAnchor: style.positionAnchor,
    positionArea: style.positionArea,
    positionTryFallbacks: style.positionTryFallbacks,
    positionTryRules: sheet.positionTryRules,
    transitions: style.transitions,
    animations: style.animations,
    context: style.context,
    customProperties: cascade.customProperties,
    declarations: cascade.declarations,
    unsupported: cascade.unsupported,
  );
}

/// 合成文档根的元素链：`html` → `body`（暗色时 body 带 data-ds-dark-theme）。
///
/// 暴露出来是给「需要再往下求一个后代」的调用方用（例如取 `body *` 上的
/// 自定义属性），保证它们和 [computeScopeRootStyle] 看到的是同一条链。
/// @param dark 是否暗色主题。
/// @returns body 元素的路径（parent 是 html）。
ElementPath scopeRootBody({bool dark = false}) {
  // 空串值即可满足 [data-ds-dark-theme] 的「存在」语义；属性选择器的
  // 等值形态（[data-ds-dark-theme="true"]）不在 ui-theme 里使用。
  return ElementPath(
    tag: 'body',
    attributes: dark
        ? const <String, String>{'data-ds-dark-theme': ''}
        : const <String, String>{},
    parent: ElementPath(tag: 'html'),
  );
}

/// 文档级作用域根：一棵脱离浏览器的元素树没有真实的 `html` / `body` 祖先，
/// 而设计令牌正是声明在这两个选择器上（含 `body[data-ds-dark-theme]`）。
///
/// 求值顺序照 CSS 的继承方向：先算 `html`（`:root` 命中的东西，例如
/// base.css 的 `--dsw-font-family`），再拿它当父样式算 `body`（浅色令牌与
/// `body[data-ds-dark-theme]` 的暗色覆盖都在这里），得到的 [ComputedStyle]
/// 直接作为整棵树根元素的父样式。
///
/// @param sheet 合成后的样式表（令牌表在前，插件样式在后）。
/// @param media 媒体上下文（`colorScheme` 应与 [dark] 一致）。
/// @param dark 是否暗色；true 时 `body` 带 `data-ds-dark-theme` 属性，
///        与 ui-layout 的 ThemePresenter 在真实文档上写的是同一个属性。
/// @returns `body` 元素的计算样式；调用方把它传给根元素的 [computeStyle]。
ComputedStyle computeScopeRootStyle({
  required CssStyleSheet sheet,
  required MediaContext media,
  bool dark = false,
  double? containerWidth,
  double? containerHeight,
}) {
  final ElementPath html = ElementPath(tag: 'html');
  final ComputedStyle htmlStyle = computeStyle(
    sheet: sheet,
    element: html,
    media: media,
    containerWidth: containerWidth,
    containerHeight: containerHeight,
  );
  final ElementPath body = scopeRootBody(dark: dark);
  return computeStyle(
    sheet: sheet,
    element: ElementPath(
      tag: 'body',
      attributes: body.attributes,
      parent: html,
    ),
    media: media,
    parentStyle: htmlStyle,
    containerWidth: containerWidth,
    containerHeight: containerHeight,
  );
}

/// 只做层叠与变量解析，返回长属性表与自定义属性（便于单测断言）。
CascadeResult cascadeDeclarations({
  required CssStyleSheet sheet,
  required ElementPath element,
  required MediaContext media,
  ComputedStyle? parentStyle,
  Set<String> states = const <String>{},
  String? pseudo,
  double? containerWidth,
  double? containerHeight,
}) {
  final List<CssRule> activeRules = <CssRule>[];
  for (final CssRule rule in sheet.rules) {
    if (_ruleActive(rule, media, containerWidth, containerHeight)) {
      activeRules.add(rule);
    }
  }
  final CssStyleSheet filtered = CssStyleSheet(
    rules: activeRules,
    variables: sheet.variables,
    positionTryRules: sheet.positionTryRules,
  );
  final List<MatchedDeclaration> matched =
      match(filtered, element, states: states, pseudo: pseudo);

  final Map<String, String> custom = <String, String>{};
  if (parentStyle != null) {
    custom.addAll(parentStyle.customProperties);
  } else {
    custom.addAll(sheet.variables);
  }

  // 第一遍：只收集自定义属性，供第二遍解析 var()。
  for (final MatchedDeclaration entry in matched) {
    entry.declarations.forEach((String name, String value) {
      if (name.startsWith('--')) {
        custom[name] = value;
      }
    });
  }
  final Map<String, String> resolvedCustom = _resolveCustomProperties(custom);

  // 第二遍：普通属性按层叠顺序展开简写并做变量替换。
  final Map<String, String> normal = <String, String>{};
  final Map<String, String> important = <String, String>{};
  final Set<String> unsupported = <String>{};

  for (final MatchedDeclaration entry in matched) {
    final bool isImportantRule = entry.rule.importantProperties.isNotEmpty;
    entry.declarations.forEach((String name, String rawValue) {
      if (name.startsWith('--')) {
        return;
      }
      final bool importantFlag = isImportantRule && entry.rule.importantProperties.contains(name);
      final String? resolved = resolveVars(rawValue, resolvedCustom);
      if (resolved == null) {
        return;
      }
      final Map<String, String> expanded = <String, String>{};
      final bool ok = expandDeclaration(name, resolved, expanded);
      if (!ok) {
        if (!_handledProperty(name)) {
          unsupported.add(name);
        }
        // 本层不建模的属性仍然原样留在长属性表里：grid-* / pointer-events /
        // -webkit-line-clamp 这些值对上层（布局与渲染）有参考价值，
        // 丢掉反而让调用方无从判断。
        if (importantFlag) {
          important[name] = resolved;
        } else {
          normal[name] = resolved;
        }
        return;
      }
      expanded.forEach((String longhand, String value) {
        if (importantFlag) {
          important[longhand] = value;
        } else {
          normal[longhand] = value;
        }
      });
    });
  }

  final Map<String, String> declarations = <String, String>{};
  declarations.addAll(normal);
  declarations.addAll(important);

  // CSS 全局关键字 inherit：取父元素的同名长属性（父元素没有则视为未设置）。
  final List<String> inheritedNames = <String>[
    for (final MapEntry<String, String> entry in declarations.entries)
      if (entry.value.trim().toLowerCase() == 'inherit') entry.key,
  ];
  for (final String name in inheritedNames) {
    final String? inheritedLonghand = parentStyle?.declarations[name];
    if (inheritedLonghand == null) {
      declarations.remove(name);
    } else {
      declarations[name] = inheritedLonghand;
    }
  }

  // 继承：可继承属性缺失时从父样式取最终值。
  for (final String name in inheritableProperties) {
    if (declarations.containsKey(name)) {
      continue;
    }
    final String? inherited = _inheritedValue(name, parentStyle);
    if (inherited != null) {
      declarations[name] = inherited;
    }
  }

  return CascadeResult(
    declarations: Map<String, String>.unmodifiable(declarations),
    customProperties: Map<String, String>.unmodifiable(resolvedCustom),
    unsupported: Set<String>.unmodifiable(unsupported),
    matched: matched,
  );
}

bool _ruleActive(CssRule rule, MediaContext media, double? containerWidth, double? containerHeight) {
  final CssAtRule? atRule = rule.atRule;
  if (atRule == null) {
    return true;
  }
  switch (atRule.name) {
    case 'media':
      return evaluateMedia(atRule.prelude, media);
    case 'container':
      return evaluateContainer(
        atRule.prelude,
        containerWidth: containerWidth,
        containerHeight: containerHeight,
      );
    case 'supports':
      // @supports 按本仓库已建模的属性表判断；未列出的属性视为不支持。
      return evaluateSupports(atRule.prelude, supportedProperties: knownLonghands);
    case 'layer':
    case 'scope':
      return true;
    default:
      return true;
  }
}

String? _inheritedValue(String name, ComputedStyle? parent) {
  if (parent == null) {
    return null;
  }
  if (name == 'font-size') {
    final double? px = parent.fontSize?.pxOrNull(parent.context);
    return px == null ? null : '${px}px';
  }
  return parent.declarations[name];
}

/// 把一整串自定义属性（可能是 var() 链）解析成最终文本。
Map<String, String> _resolveCustomProperties(Map<String, String> raw) {
  final Map<String, String> out = <String, String>{};
  for (final String key in raw.keys) {
    final String? resolved = _resolveCustom(key, raw, out, <String>{});
    if (resolved != null) {
      out[key] = resolved;
    }
  }
  return out;
}

String? _resolveCustom(
  String key,
  Map<String, String> raw,
  Map<String, String> memo,
  Set<String> stack,
) {
  if (memo.containsKey(key)) {
    return memo[key];
  }
  if (stack.contains(key)) {
    return null;
  }
  final String? value = raw[key];
  if (value == null) {
    return null;
  }
  stack.add(key);
  final String? resolved = _resolveVarsWith(
    value,
    (String name) => _resolveCustom(name, raw, memo, stack),
    (String name) => raw.containsKey(name),
  );
  stack.remove(key);
  return resolved;
}

/// 属性值里的 var() 替换；解不开时返回 null（等价于 computed-value time 失效）。
String? resolveVars(String value, Map<String, String> customProperties) {
  return _resolveVarsWith(
    value,
    (String name) => customProperties[name],
    customProperties.containsKey,
  );
}

String? _resolveVarsWith(
  String value,
  String? Function(String name) lookup,
  bool Function(String name) exists,
) {
  String rest = value;
  int guard = 0;
  while (true) {
    final int start = _indexOfVar(rest);
    if (start < 0) {
      return rest;
    }
    guard++;
    if (guard > 64) {
      return null;
    }
    final int openParen = rest.indexOf('(', start);
    int depth = 0;
    int close = -1;
    for (int i = openParen; i < rest.length; i++) {
      if (rest[i] == '(') {
        depth++;
      } else if (rest[i] == ')') {
        depth--;
        if (depth == 0) {
          close = i;
          break;
        }
      }
    }
    if (close < 0) {
      return null;
    }
    final String inner = rest.substring(openParen + 1, close);
    final List<String> parts = splitTopLevel(inner, comma: true);
    final String name = parts.isEmpty ? '' : parts.first.trim();
    final String? fallback = parts.length > 1 ? parts.sublist(1).join(',').trim() : null;
    String? replacement;
    if (name.isNotEmpty && exists(name)) {
      replacement = lookup(name);
    }
    if (replacement == null) {
      if (fallback == null) {
        return null;
      }
      final String? fallbackResolved = _resolveVarsWith(fallback, lookup, exists);
      if (fallbackResolved == null) {
        return null;
      }
      replacement = fallbackResolved;
    }
    rest = rest.substring(0, start) + replacement + rest.substring(close + 1);
  }
}

int _indexOfVar(String value) {
  final String lowered = value.toLowerCase();
  int index = lowered.indexOf('var(');
  while (index > 0) {
    final String prev = lowered[index - 1];
    if (RegExp(r'[a-zA-Z0-9_-]').hasMatch(prev)) {
      index = lowered.indexOf('var(', index + 4);
      continue;
    }
    break;
  }
  return index;
}

/// 已知的长属性名（不含简写）。
const Set<String> knownLonghands = <String>{
  'width',
  'height',
  'min-width',
  'min-height',
  'max-width',
  'max-height',
  'aspect-ratio',
  'padding-top',
  'padding-right',
  'padding-bottom',
  'padding-left',
  'margin-top',
  'margin-right',
  'margin-bottom',
  'margin-left',
  'border-top-width',
  'border-right-width',
  'border-bottom-width',
  'border-left-width',
  'border-top-color',
  'border-right-color',
  'border-bottom-color',
  'border-left-color',
  'border-top-style',
  'border-right-style',
  'border-bottom-style',
  'border-left-style',
  'border-top-left-radius',
  'border-top-right-radius',
  'border-bottom-right-radius',
  'border-bottom-left-radius',
  'box-sizing',
  'display',
  'flex-direction',
  'flex-wrap',
  'justify-content',
  'align-items',
  'align-self',
  'justify-self',
  'align-content',
  'flex-grow',
  'flex-shrink',
  'flex-basis',
  'row-gap',
  'column-gap',
  'position',
  'top',
  'right',
  'bottom',
  'left',
  'z-index',
  'overflow-x',
  'overflow-y',
  'background-color',
  'background-image',
  'box-shadow',
  'opacity',
  'transform',
  'transform-origin',
  'font-size',
  'font-weight',
  'font-family',
  'line-height',
  'letter-spacing',
  'word-spacing',
  'text-align',
  'white-space',
  'text-overflow',
  'color',
  'text-decoration',
  'visibility',
  'cursor',
  'backdrop-filter',
  '-webkit-backdrop-filter',
  'container-type',
  'container-name',
  'line-clamp',
  '-webkit-line-clamp',
  'anchor-name',
  'position-anchor',
  'position-area',
  'inset-area',
  'position-try-fallbacks',
  'position-try-options',
  'position-try',
  'position-visibility',
  'position-try-order',
  'outline-color',
  'outline-style',
  'outline-width',
  'outline-offset',
  'vertical-align',
  'pointer-events',
  'user-select',
  '-webkit-user-select',
  'touch-action',
  'isolation',
};

/// 本层会展开的简写属性集合。
const Set<String> knownShorthands = <String>{
  'padding',
  'margin',
  'border',
  'border-top',
  'border-right',
  'border-bottom',
  'border-left',
  'border-width',
  'border-style',
  'border-color',
  'border-inline',
  'border-block',
  'border-radius',
  'flex',
  'gap',
  'overflow',
  'inset',
  'inset-inline',
  'inset-block',
  'background',
  'font',
  'outline',
  'padding-inline',
  'padding-block',
  'margin-inline',
  'margin-block',
  'container',
};

bool _handledProperty(String name) =>
    knownLonghands.contains(name) || knownShorthands.contains(name);

/// 把一条声明展开成长属性；写入 [out]。返回 false 表示该属性本层不处理。
bool expandDeclaration(String name, String value, Map<String, String> out) {
  final String property = name.trim().toLowerCase();
  final String text = value.trim();
  if (text.isEmpty) {
    return false;
  }
  if (knownLonghands.contains(property)) {
    out[property] = text;
    return true;
  }
  final List<String> parts = splitTopLevel(text, whitespace: true);
  switch (property) {
    case 'padding':
    case 'margin':
      _expandFour('$property-', parts, out, const <String>['top', 'right', 'bottom', 'left']);
      return true;
    case 'inset':
      _expandFour('', parts, out, const <String>['top', 'right', 'bottom', 'left']);
      return true;
    case 'inset-inline':
      _expandFour('', parts, out, const <String>['left', 'right']);
      return true;
    case 'inset-block':
      _expandFour('', parts, out, const <String>['top', 'bottom']);
      return true;
    case 'border-radius':
      _expandRadius(parts, out);
      return true;
    case 'border-width':
    case 'border-style':
    case 'border-color':
      _expandBorderSide(property, parts, out);
      return true;
    case 'border':
      _expandBorderShorthand(parts, const <String>['top', 'right', 'bottom', 'left'], out);
      return true;
    case 'border-inline':
      _expandBorderShorthand(parts, const <String>['left', 'right'], out);
      return true;
    case 'border-block':
      _expandBorderShorthand(parts, const <String>['top', 'bottom'], out);
      return true;
    case 'border-top':
    case 'border-right':
    case 'border-bottom':
    case 'border-left':
      _expandBorderShorthand(parts, <String>[property.substring(7)], out);
      return true;
    case 'flex':
      _expandFlex(parts, out);
      return true;
    case 'gap':
      out['row-gap'] = parts[0];
      out['column-gap'] = parts.length > 1 ? parts[1] : parts[0];
      out['gap'] = parts.length > 1 ? '${parts[0]} ${parts[1]}' : parts[0];
      return true;
    case 'overflow':
      out['overflow'] = text;
      out['overflow-x'] = parts[0];
      out['overflow-y'] = parts.length > 1 ? parts[1] : parts[0];
      return true;
    case 'padding-inline':
      _expandFour('padding-', parts, out, const <String>['left', 'right']);
      return true;
    case 'padding-block':
      _expandFour('padding-', parts, out, const <String>['top', 'bottom']);
      return true;
    case 'margin-inline':
      _expandFour('margin-', parts, out, const <String>['left', 'right']);
      return true;
    case 'margin-block':
      _expandFour('margin-', parts, out, const <String>['top', 'bottom']);
      return true;
    case 'outline':
      // outline 不参与盒模型，只记宽度/样式/颜色三个长属性。
      _expandOutline(parts, out);
      return true;
    case 'container':
      // 简写：container: 名字 / 类型，两段都可省略。
      _expandContainer(parts, out);
      return true;
    case 'background':
      _expandBackground(parts, out);
      return true;
    case 'font':
      _expandFont(parts, out);
      return true;
    default:
      return false;
  }
}

void _expandFour(
  String prefix,
  List<String> parts,
  Map<String, String> out,
  List<String> sides,
) {
  if (parts.isEmpty) {
    return;
  }
  final String top = parts[0];
  final String right = parts.length > 1 ? parts[1] : top;
  final String bottom = parts.length > 2 ? parts[2] : top;
  final String left = parts.length > 3 ? parts[3] : right;
  final Map<String, String> bySide = <String, String>{
    'top': top,
    'right': right,
    'bottom': bottom,
    'left': left,
  };
  for (final String side in sides) {
    final String? value = bySide[side];
    if (value != null) {
      out[prefix + side] = value;
    }
  }
}

void _expandRadius(List<String> parts, Map<String, String> out) {
  if (parts.isEmpty) {
    return;
  }
  final List<String> horizontal = <String>[];
  for (final String part in parts) {
    if (part == '/') {
      break;
    }
    if (part.contains('/')) {
      horizontal.addAll(part.split('/'));
      break;
    }
    horizontal.add(part);
  }
  if (horizontal.isEmpty) {
    return;
  }
  final String tl = horizontal[0];
  final String tr = horizontal.length > 1 ? horizontal[1] : tl;
  final String br = horizontal.length > 2 ? horizontal[2] : tl;
  final String bl = horizontal.length > 3 ? horizontal[3] : tr;
  out['border-top-left-radius'] = tl;
  out['border-top-right-radius'] = tr;
  out['border-bottom-right-radius'] = br;
  out['border-bottom-left-radius'] = bl;
}

void _expandBorderSide(String property, List<String> parts, Map<String, String> out) {
  if (parts.isEmpty) {
    return;
  }
  final String suffix = property.substring('border-'.length);
  const List<String> sides = <String>['top', 'right', 'bottom', 'left'];
  final String top = parts[0];
  final String right = parts.length > 1 ? parts[1] : top;
  final String bottom = parts.length > 2 ? parts[2] : top;
  final String left = parts.length > 3 ? parts[3] : right;
  final Map<String, String> bySide = <String, String>{
    'top': top,
    'right': right,
    'bottom': bottom,
    'left': left,
  };
  for (final String side in sides) {
    out['border-$side-$suffix'] = bySide[side]!;
  }
}

const Set<String> _borderStyles = <String>{
  'none',
  'hidden',
  'dotted',
  'dashed',
  'solid',
  'double',
  'groove',
  'ridge',
  'inset',
  'outset',
};

void _expandBorderShorthand(
  List<String> parts,
  List<String> sides,
  Map<String, String> out,
) {
  String? width;
  String? style;
  String? color;
  for (final String part in parts) {
    final String lowered = part.toLowerCase();
    if (lowered == 'thin' || lowered == 'medium' || lowered == 'thick') {
      width = lowered;
      continue;
    }
    if (_borderStyles.contains(lowered)) {
      style = lowered;
      continue;
    }
    if (lowered == 'currentcolor') {
      color = lowered;
      continue;
    }
    final CssColor? parsedColor = tryParseColor(part);
    if (parsedColor != null) {
      color = part;
      continue;
    }
    if (tryParseLength(part) != null) {
      width = part;
      continue;
    }
    if (tryParseCalc(part) != null) {
      width = part;
      continue;
    }
  }
  for (final String side in sides) {
    if (width != null) {
      out['border-$side-width'] = width;
    }
    if (style != null) {
      out['border-$side-style'] = style;
    }
    if (color != null) {
      out['border-$side-color'] = color;
    }
  }
}

/// 展开 container 简写：container: 名字 / 类型。
void _expandContainer(List<String> parts, Map<String, String> out) {
  String? name;
  String? type;
  for (final String part in parts) {
    if (part == '/') {
      continue;
    }
    final String lowered = part.toLowerCase();
    if (lowered == 'inline-size' ||
        lowered == 'size' ||
        lowered == 'scroll-state' ||
        lowered == 'normal') {
      type = lowered;
      continue;
    }
    name ??= part;
  }
  if (name != null) {
    out['container-name'] = name;
  }
  if (type != null) {
    out['container-type'] = type;
  }
}

/// 展开 outline 简写；outline 不影响布局，只记录三个长属性。
void _expandOutline(List<String> parts, Map<String, String> out) {
  for (final String part in parts) {
    final String lowered = part.toLowerCase();
    if (lowered == 'none' || _borderStyles.contains(lowered)) {
      out['outline-style'] = lowered;
      continue;
    }
    if (lowered == 'thin' || lowered == 'medium' || lowered == 'thick') {
      out['outline-width'] = lowered;
      continue;
    }
    if (lowered == 'currentcolor' || tryParseColor(part) != null) {
      out['outline-color'] = part;
      continue;
    }
    if (tryParseLength(part) != null || tryParseCalc(part) != null) {
      out['outline-width'] = part;
    }
  }
}

void _expandFlex(List<String> parts, Map<String, String> out) {
  if (parts.isEmpty) {
    return;
  }
  final String text = parts.join(' ').toLowerCase();
  if (text == 'none') {
    out['flex-grow'] = '0';
    out['flex-shrink'] = '0';
    out['flex-basis'] = 'auto';
    return;
  }
  if (text == 'auto') {
    out['flex-grow'] = '1';
    out['flex-shrink'] = '1';
    out['flex-basis'] = 'auto';
    return;
  }
  if (text == 'initial') {
    out['flex-grow'] = '0';
    out['flex-shrink'] = '1';
    out['flex-basis'] = 'auto';
    return;
  }
  if (parts.length == 1) {
    final CssNumber? number = tryParseNumber(parts[0]);
    if (number != null && !number.isPercent) {
      out['flex-grow'] = parts[0];
      out['flex-shrink'] = '1';
      out['flex-basis'] = '0%';
      return;
    }
    out['flex-grow'] = '1';
    out['flex-shrink'] = '1';
    out['flex-basis'] = parts[0];
    return;
  }
  if (parts.length == 2) {
    final CssNumber? first = tryParseNumber(parts[0]);
    if (first != null && !first.isPercent) {
      out['flex-grow'] = parts[0];
      out['flex-shrink'] = parts[1];
      out['flex-basis'] = '0%';
      return;
    }
    out['flex-grow'] = parts[0];
    out['flex-shrink'] = '1';
    out['flex-basis'] = parts[1];
    return;
  }
  out['flex-grow'] = parts[0];
  out['flex-shrink'] = parts[1];
  out['flex-basis'] = parts[2];
}

void _expandBackground(List<String> parts, Map<String, String> out) {
  for (final String part in parts) {
    final String lowered = part.toLowerCase();
    if (lowered.contains('gradient(')) {
      out['background-image'] = part;
      continue;
    }
    if (lowered.startsWith('url(') || lowered.startsWith('image-set(')) {
      out['background-image'] = part;
      continue;
    }
    if (lowered == 'none') {
      out['background-image'] = 'none';
      continue;
    }
    if (tryParseColor(part) != null) {
      out['background-color'] = part;
    }
  }
}

void _expandFont(List<String> parts, Map<String, String> out) {
  String? family;
  int familyStart = -1;
  String? size;
  String? lineHeight;
  for (int i = 0; i < parts.length; i++) {
    final String part = parts[i];
    final int slash = part.indexOf('/');
    if (slash > 0) {
      final String sizePart = part.substring(0, slash);
      if (CssDimension.parse(sizePart) != null) {
        size = sizePart;
        lineHeight = part.substring(slash + 1);
        familyStart = i + 1;
        break;
      }
    }
    if (CssDimension.parse(part) != null && tryParseNumber(part) == null) {
      size = part;
      familyStart = i + 1;
      break;
    }
  }
  if (size == null) {
    return;
  }
  if (familyStart >= 0 && familyStart < parts.length) {
    family = parts.sublist(familyStart).join(' ');
  }
  for (int i = 0; i < parts.length && i < familyStart; i++) {
    final String part = parts[i];
    final String lowered = part.toLowerCase();
    if (lowered == 'normal' || lowered == 'italic' || lowered == 'oblique') {
      continue;
    }
    if (lowered == 'bold' || lowered == 'bolder' || lowered == 'lighter') {
      out['font-weight'] = lowered;
      continue;
    }
    final int? weight = int.tryParse(part);
    if (weight != null) {
      out['font-weight'] = part;
    }
  }
  out['font-size'] = size;
  if (lineHeight != null) {
    out['line-height'] = lineHeight;
  }
  if (family != null && family.isNotEmpty) {
    out['font-family'] = family;
  }
}
