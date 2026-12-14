/// React 元素树（从 JS 侧反序列化得到的纯数据结构）。
///
/// 结构来源：QuickJS 里执行的插件把 React 元素树序列化成 JSON，走 RPC 到 Dart；
/// 本文件负责把它规整成好用的 Dart 树，供 hooks / reconciler / CSS / 布局层消费。
///
/// 支持：
/// - type 为内置标签（'div' / 'span' …）或组件引用（'comp:123'）
/// - props.className（空格分隔的多个类，也兼容 props.class）与 props.style（Map）
/// - props.children 与顶层 children，都会被拍平
/// - 文本子节点：'#text' 元素，或裸 String / num 自动包装成 '#text'
/// - null / false / true 子节点跳过（React 语义）
/// - 数组子节点拍平（任意嵌套）
/// - Fragment（'#fragment' / 'Fragment' / 'React.Fragment'）
/// - Context Provider（'#provider'，props 里放 context + value）
///
/// 不支持：
/// - Suspense / Lazy / Memo / ForwardRef / Portal 等「type 是对象」的元素：
///   遇到非字符串 type 会抛 [FormatException]（不会静默吞掉）
/// - 函数子节点（render props 形式的 children）——遇到 Function 抛 [FormatException]
/// - Symbol / $$typeof 这类无法 JSON 序列化的标记（缺省即可）
/// - 元素级别的 ref（useRef 请走 hooks）
library;

import 'hooks.dart';

/// 元素类型常量。
class ReactElementTypes {
  ReactElementTypes._();

  /// 文本节点。
  static const String text = '#text';

  /// Fragment：不产生节点，children 摊平到父级。
  static const String fragment = '#fragment';

  /// Context Provider。
  static const String provider = '#provider';
}

/// React 元素节点（不可变）。
///
/// [props] 不含 children / key（它们被拆成独立字段）；
/// [children] 已经拍平并过滤掉 null / bool。
class ReactElement {
  ReactElement({
    required this.type,
    Map<String, dynamic>? props,
    String? key,
    List<ReactElement>? children,
  })  : key = key ?? normalizeKey(props?['key']),
        props = Map<String, dynamic>.unmodifiable(cleanProps(props)),
        children = List<ReactElement>.unmodifiable(
          children ?? parseMany(props?['children']),
        );

  /// 从任意 JSON 形状构造元素。
  ///
  /// 接受：Map（标准元素）、String / num（文本）、List（Fragment）、
  /// bool（空 Fragment）、已有的 [ReactElement]。
  factory ReactElement.fromJson(dynamic json) {
    if (json is ReactElement) {
      return json;
    }
    if (json is String || json is num) {
      return ReactElement.text('${json}');
    }
    if (json is bool) {
      return ReactElement.fragment();
    }
    if (json is List) {
      return ReactElement.fragment(children: parseMany(json));
    }
    if (json is! Map) {
      throw FormatException('不支持的 React 元素 JSON 类型：${json.runtimeType}');
    }

    final Map<String, dynamic> map = <String, dynamic>{};
    for (final MapEntry<dynamic, dynamic> entry in json.entries) {
      map['${entry.key}'] = entry.value;
    }

    Object? rawType = map['type'];
    if (rawType == null && map.containsKey('children')) {
      rawType = ReactElementTypes.fragment;
    }
    final String type = _coerceType(rawType);

    final Map<String, dynamic> rawProps = <String, dynamic>{};
    final Object? propsValue = map['props'];
    if (propsValue is Map) {
      for (final MapEntry<dynamic, dynamic> entry in propsValue.entries) {
        rawProps['${entry.key}'] = entry.value;
      }
    }

    final String? key = normalizeKey(map['key'] ?? rawProps['key']);

    if (type == ReactElementTypes.text) {
      final Object? value =
          rawProps['value'] ?? rawProps['children'] ?? map['value'];
      return ReactElement(
        type: ReactElementTypes.text,
        props: <String, dynamic>{'value': value == null ? '' : '${value}'},
        key: key,
      );
    }

    final Object? childrenJson =
        map.containsKey('children') ? map['children'] : rawProps['children'];

    return ReactElement(
      type: type,
      props: rawProps,
      key: key,
      children: parseMany(childrenJson),
    );
  }

  /// 文本节点。
  factory ReactElement.text(String text, {String? key}) {
    return ReactElement(
      type: ReactElementTypes.text,
      props: <String, dynamic>{'value': text},
      key: key,
    );
  }

  /// Fragment：不产生节点，只把 children 摊平到父级。
  factory ReactElement.fragment({
    List<ReactElement> children = const <ReactElement>[],
    String? key,
  }) {
    return ReactElement(
      type: ReactElementTypes.fragment,
      key: key,
      children: children,
    );
  }

  /// Context Provider 节点。
  ///
  /// [context] 可以是 ReactContext（推荐），也可以是 context 的字符串 id
  /// （JS 序列化时只有 id 的场景）。
  factory ReactElement.provider({
    required Object context,
    required Object? value,
    List<ReactElement> children = const <ReactElement>[],
    String? key,
  }) {
    return ReactElement(
      type: ReactElementTypes.provider,
      props: <String, dynamic>{'context': context, 'value': value},
      key: key,
      children: children,
    );
  }

  /// 元素类型：内置标签名或 'comp:xxx'。
  final String type;

  /// props（不含 children / key）。
  final Map<String, dynamic> props;

  /// React key；未提供时为 null。
  final String? key;

  /// 已拍平的子元素。
  final List<ReactElement> children;

  /// 是否是文本节点。
  bool get isText => type == ReactElementTypes.text;

  /// 是否是 Fragment。
  bool get isFragment =>
      type == ReactElementTypes.fragment ||
      type == 'Fragment' ||
      type == 'React.Fragment';

  /// 是否是 Context Provider。
  bool get isProvider => type == ReactElementTypes.provider;

  /// 是否是组件引用（约定 'comp:xxx'）。
  bool get isComponentRef => type.startsWith('comp:');

  /// 文本内容（非文本节点返回空串）。
  String get text {
    final Object? value = props['value'];
    return value == null ? '' : '${value}';
  }

  /// className 拆出来的类列表（同时兼容 className / class）。
  List<String> get classNames => splitClassNames(props['className'] ?? props['class']);

  /// 规整后的 className 字符串。
  String get className => classNames.join(' ');

  /// 内联样式（不是 Map 时返回空 Map）。
  Map<String, dynamic> get style => readStyle(props['style']);

  /// Provider 的 context 标识（ReactContext.id 或字符串本身）。
  String? get contextId {
    final Object? raw = props['context'];
    if (raw is ReactContext) {
      return raw.id;
    }
    return raw?.toString();
  }

  /// 取一个 prop。
  Object? operator [](String name) => props[name];

  /// 取事件处理器（onClick 等），非函数返回 null。
  Function? handler(String name) {
    final Object? value = props[name];
    return value is Function ? value : null;
  }

  /// 浅拷贝（children 默认沿用）。
  ReactElement copyWith({
    String? type,
    Map<String, dynamic>? props,
    String? key,
    List<ReactElement>? children,
  }) {
    return ReactElement(
      type: type ?? this.type,
      props: props ?? this.props,
      key: key ?? this.key,
      children: children ?? this.children,
    );
  }

  /// 结构比较（props 浅比较 + children 递归比较）。
  bool equalsDeep(ReactElement other) {
    if (identical(this, other)) {
      return true;
    }
    if (type != other.type || key != other.key) {
      return false;
    }
    if (props.length != other.props.length) {
      return false;
    }
    for (final String propKey in props.keys) {
      if (!other.props.containsKey(propKey) ||
          !valuesEqual(props[propKey], other.props[propKey])) {
        return false;
      }
    }
    if (children.length != other.children.length) {
      return false;
    }
    for (var i = 0; i < children.length; i++) {
      if (!children[i].equalsDeep(other.children[i])) {
        return false;
      }
    }
    return true;
  }

  @override
  String toString() {
    if (isText) {
      return 'ReactElement(#text: $text)';
    }
    final String keyPart = key == null ? '' : ' key=$key';
    return 'ReactElement($type$keyPart, ${children.length} children)';
  }

  /// 把任意 JSON 子节点树拍平成元素列表。
  static List<ReactElement> parseMany(dynamic json) {
    final List<ReactElement> result = <ReactElement>[];
    _collectChildren(json, result);
    return List<ReactElement>.unmodifiable(result);
  }
}

/// 把 type 归一成字符串；不支持的类型直接抛。
String _coerceType(Object? raw) {
  if (raw is String) {
    return raw;
  }
  if (raw is Map) {
    // 部分宿主会把 type 序列化成 {name: 'div'} / {ref: 'comp:1'}。
    for (final String field in const <String>['name', 'ref', 'id', 'type']) {
      final Object? value = raw[field];
      if (value is String) {
        return value;
      }
    }
  }
  throw FormatException(
    'React 元素的 type 必须是字符串（不支持 Suspense/Memo/ForwardRef 等特殊 type），'
    '实际是 ${raw.runtimeType}',
  );
}

void _collectChildren(dynamic raw, List<ReactElement> out) {
  if (raw == null) {
    return;
  }
  if (raw is bool) {
    // React：true / false 不渲染任何东西。
    return;
  }
  if (raw is ReactElement) {
    out.add(raw);
    return;
  }
  if (raw is Iterable) {
    for (final Object? item in raw) {
      _collectChildren(item, out);
    }
    return;
  }
  if (raw is Map) {
    out.add(ReactElement.fromJson(raw));
    return;
  }
  if (raw is String || raw is num) {
    out.add(ReactElement.text('$raw'));
    return;
  }
  if (raw is Function) {
    throw FormatException('不支持函数子节点（render props / 函数式 children）');
  }
  throw FormatException('不支持的子节点类型：${raw.runtimeType}');
}

/// 去掉 children / key 的 props 副本。
Map<String, dynamic> cleanProps(Map<String, dynamic>? props) {
  final Map<String, dynamic> clean = <String, dynamic>{};
  if (props == null) {
    return clean;
  }
  props.forEach((String name, dynamic value) {
    if (name == 'children' || name == 'key') {
      return;
    }
    clean[name] = value;
  });
  return clean;
}

/// key 归一成字符串（数字 key 也能用）。
String? normalizeKey(Object? value) {
  if (value == null) {
    return null;
  }
  return '$value';
}

/// className 拆类：字符串按空白拆分，Iterable 递归展开。
List<String> splitClassNames(Object? raw) {
  if (raw == null) {
    return const <String>[];
  }
  if (raw is String) {
    return raw
        .split(RegExp(r'\s+'))
        .where((String name) => name.isNotEmpty)
        .toList(growable: false);
  }
  if (raw is Iterable) {
    final List<String> result = <String>[];
    for (final Object? item in raw) {
      result.addAll(splitClassNames(item));
    }
    return result;
  }
  return const <String>[];
}

/// 读内联样式（不是 Map 时返回空 Map）。
Map<String, dynamic> readStyle(Object? raw) {
  if (raw is! Map) {
    return const <String, dynamic>{};
  }
  final Map<String, dynamic> style = <String, dynamic>{};
  raw.forEach((Object? key, Object? value) {
    style['$key'] = value;
  });
  return Map<String, dynamic>.unmodifiable(style);
}

/// 值比较：List / Map 递归，其它用 ==。
bool valuesEqual(Object? a, Object? b) {
  if (identical(a, b)) {
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!valuesEqual(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) {
      return false;
    }
    for (final Object? key in a.keys) {
      if (!b.containsKey(key) || !valuesEqual(a[key], b[key])) {
        return false;
      }
    }
    return true;
  }
  return a == b;
}
