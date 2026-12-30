/// 插件 slot 宿主：把一个 slot 名称下所有插件注册的组件渲染出来。
///
/// 原版（Web 客户端）的 UI 扩展点是 slot 体系：插件在 apply(ctx) 里调
/// `ctx.slots.register({ name: 'conversation.input.dock', order }, Component)`，
/// 由**拥有该渲染位置**的组件（这里是 Flutter 侧的输入卡）在对应位置
/// 调 renderSlot(name)。本文件就是 Flutter 侧的「渲染位置 + 插件编排器」：
///
///   plugin/slots（内核，扁平空参数）
///     { plugins: [ { id, slots: [ {name,key,id,order,locale,hasComponent} ] } ] }
///       ↓ 筛出 name == slotName 且 hasComponent 的项，按 order 升序
///   plugin/render（每项一次，参数形状见 lib/react/bridge.dart 的 PluginRenderBridge）
///     { pluginId, componentPath, props, hookValues, hookDeps, hookReady, hookCount }
///       ↓ 内核 QuickJS 执行原版组件，回 React 元素树
///   PluginHostView（lib/ui/plugin_host_view.dart）
///       CSS 级联 → flexbox 布局 → lib/render 画 Widget
///
/// 点击语义：元素 props 里的函数（`${"__fn":"fn:N"}`，PluginRenderBridge
/// 会把它反序列化成 PluginCallback）在命中时回调 plugin/invoke ——
/// 原版插件的按钮一行代码都不用改。
///
/// 错误可见：清单拉不到、某个插件渲染失败、组件产出空树，都会在面上画一条
/// 带插件 id 的错误条，绝不静默吞掉。
///
/// 样式表来源（顺序即级联顺序，后写覆盖）：
///   1) assets/css/goal_tokens.css + ui_primitives.css —— 设计令牌与控件样式，
///      与插件版本无关，任何插件渲染都要用；
///   2) **内核** plugin/slots 里每个插件自己的 stylesheets —— 插件 bundle 在
///      meta().stylesheets（新版本）或 document.head 的 <style>（0.0.1-rc.x）里
///      发布的 CSS 原文。
///
/// 为什么插件样式必须从内核取：CSS Module 的类名哈希（wAZXaW_bar / nLMEza_bar）
/// 是打包器在**构建期**固定的，同一个包换版本哈希就变。宿主侧硬编码或预先落盘
/// 的副本在设备装上另一个版本后必然对不上——真机实测过：APK 里冻结的是
/// 0.2.2-rc.5 的 wAZXaW_*，设备装的是 0.0.1-rc.1 的 nLMEza_*，于是界面上
/// 只剩散落的纯文本（无卡片、无圆角、无间距）。
/// assets/css 里那两个 module.css 现在只作**兜底**（内核一份样式都没给时）。
///
/// 已知边界（与内核当前能力对齐）：
///  * 令牌表 assets/css/goal_tokens.css 是手工摘录的，覆盖不到少数语义别名
///    （--dsw-specific-tip 等）；这些在 [_kTokenFallbacks] 里补默认值，见那里的说明。
///  * componentPath：plugin/slots 现在**直接回**每条注册项的真实组件路径
///    `__dshSlots.<slug>`（install_rpc.cc 从 ctx-compat 的登记项透传）。
///    register 与 registerFactory 两条注册路径都经过 ctx-data.js 的包装，
///    所以工厂定义也有包装组件。旧的「按 id ?? key ?? name 推导」只作为
///    内核版本过旧时的兜底保留（规则与 ctx-compat.js 的 slotSlug 一致）。
library;

import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../css/cascade.dart'
    show
        ComputedStyle,
        ElementPath,
        MediaContext,
        computeScopeRootStyle,
        computeStyle,
        scopeRootBody;
import '../css/parser.dart';
import '../dsh/client.dart';
import '../dsh/theme.dart';
import '../react/bridge.dart';
import '../react/element.dart';
import 'plugin_host_view.dart';

/// 一个 slot 注册项（内核 plugin/slots 的一条）。
///
/// 字段名逐条对齐内核（C++ Engine::PluginSlots 的 CopyMember）与 JS 侧
/// ctx-compat 的登记记录；缺失的就是 null，不做默认值捏造。
class PluginSlotEntry {
  const PluginSlotEntry({
    required this.pluginId,
    required this.name,
    this.key,
    this.id,
    this.order,
    this.priority,
    this.locale,
    this.componentPath,
    this.hasComponent = true,
  });

  /// 注册它的插件 id（plugin/render 的 pluginId）。
  final String pluginId;

  /// slot 名称，例如 conversation.input.dock。
  final String name;

  /// 同名前缀下的 key（keyed slot 用；普通 list slot 多为 null）。
  final String? key;

  /// 注册项自己的 id（原版 inject 语义里的稳定标识）。
  final String? id;

  /// 排序权重：越小越靠前（原版 list slot 的 order 语义）。
  final num? order;

  /// 冲突时的优先级（原版 priority；本宿主只排序，不做互斥裁决）。
  final num? priority;

  /// 本地化命名空间（原版注册项可声明 locale，拿 t 做文案）。
  final String? locale;

  /// 内核给出的真实组件路径（`__dshSlots.<slug>`）；只有旧内核才为 null。
  final String? componentPath;

  /// 内核只回真有组件的条目，这里保留字段以便将来过滤更细。
  final bool hasComponent;

  /// 渲染用的组件路径。
  ///
  /// 优先用内核给的 componentPath —— 同一条 key 在 ui-chat 与 ui-conversation
  /// 下重名（conversation.chat.node 的 user / steering / assistant-step…），
  /// 只有 pluginId + componentPath 这一对能唯一定位组件；自己推导时一旦两侧
  /// 的 slug 规则漂移就会渲染成空白。
  ///
  /// 兜底推导只在旧内核（不回 componentPath）时用：规则与 ctx-compat.js 的
  /// slotSlug 完全一致 —— id 优先，其次 key，最后 name；非 [A-Za-z0-9_]
  /// 一律换成下划线。
  String get resolvedComponentPath {
    final String? explicit = componentPath;
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    final String raw = _firstNonEmpty(<String?>[id, key, name]) ?? 'slot';
    return '__dshSlots.${raw.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_')}';
  }

  /// 语义同 ctx-compat.js 的 `spec.id || spec.key || spec.name`：
  /// 第一个非空字符串胜出（空串不参与，否则会算成 `__dshSlots.`）。
  static String? _firstNonEmpty(List<String?> values) {
    for (final String? value in values) {
      if (value != null && value.isNotEmpty) {
        return value;
      }
    }
    return null;
  }

  factory PluginSlotEntry.fromJson(String pluginId, Map<String, dynamic> json) {
    final Object? rawOrder = json['order'];
    // componentPath 是内核直接给的字段；老内核没有它时留 null 走兜底推导。
    // （历史上还叫过 component，两个都认，避免版本错配时凭空丢掉路径。）
    final Object? rawPath = json['componentPath'] ?? json['component'];
    return PluginSlotEntry(
      pluginId: pluginId,
      name: '${json['name'] ?? ''}',
      key: json['key'] == null ? null : '${json['key']}',
      id: json['id'] == null ? null : '${json['id']}',
      order: rawOrder is num ? rawOrder : num.tryParse('${rawOrder ?? ''}'),
      priority: json['priority'] is num ? json['priority'] as num : null,
      locale: json['locale'] == null ? null : '${json['locale']}',
      componentPath: rawPath == null || '$rawPath'.isEmpty ? null : '$rawPath',
      hasComponent: json['hasComponent'] != false,
    );
  }

  @override
  String toString() =>
      'PluginSlotEntry($pluginId: $name, key=$key, order=$order)';
}

/// 从一个 slot 名称筛出注册项（纯函数，便于单测与 mock）。
///
/// 过滤条件：name 完全相等且 hasComponent。排序：order 升序（null 排最后），
/// 同 order 按插件 id、再按注册项 id/name 稳定排序 —— 不稳定的顺序会让
/// 每帧重建整个 dock，视觉上是闪烁。
List<PluginSlotEntry> selectSlotEntries(
  Map<String, dynamic> response,
  String slotName,
) {
  final List<PluginSlotEntry> out = <PluginSlotEntry>[];
  final Object? rawPlugins = response['plugins'];
  if (rawPlugins is! List) {
    return out;
  }
  for (final Object? rawPlugin in rawPlugins) {
    if (rawPlugin is! Map) {
      continue;
    }
    final String pluginId = '${rawPlugin['id'] ?? ''}';
    final Object? rawSlots = rawPlugin['slots'];
    if (rawSlots is! List) {
      continue;
    }
    for (final Object? rawSlot in rawSlots) {
      if (rawSlot is! Map) {
        continue;
      }
      final PluginSlotEntry entry = PluginSlotEntry.fromJson(
        pluginId,
        Map<String, dynamic>.from(rawSlot),
      );
      if (entry.name != slotName || !entry.hasComponent) {
        continue;
      }
      out.add(entry);
    }
  }
  out.sort((PluginSlotEntry a, PluginSlotEntry b) {
    final double ao = a.order?.toDouble() ?? double.infinity;
    final double bo = b.order?.toDouble() ?? double.infinity;
    final int byOrder = ao.compareTo(bo);
    if (byOrder != 0) {
      return byOrder;
    }
    final int byPlugin = a.pluginId.compareTo(b.pluginId);
    if (byPlugin != 0) {
      return byPlugin;
    }
    return (a.id ?? a.key ?? a.name).compareTo(b.id ?? b.key ?? b.name);
  });
  return out;
}

/// 一个插件发布的样式表原文（plugin/slots 的 stylesheets 一条）。
///
/// path 是**插件 bundle 里**的相对路径（如 src/client/GoalBar.module.css，
/// 老版本 bundle 则是 <包名>/GoalBar.module.css），只用于诊断；
/// 真正参与级联的是 text。
class PluginStylesheet {
  const PluginStylesheet({
    required this.pluginId,
    required this.path,
    required this.text,
  });

  final String pluginId;
  final String path;
  final String text;

  factory PluginStylesheet.fromJson(String pluginId, Map<String, dynamic> json) {
    return PluginStylesheet(
      pluginId: pluginId,
      path: "${json['path'] ?? ''}",
      text: "${json['text'] ?? ''}",
    );
  }
}

/// 一次拉取的结果：本 slot 的注册项 + 这些插件**自己发布**的样式表。
///
/// 两样东西在同一个 plugin/slots 响应里，分两次拉没有意义。
class PluginSlotCatalog {
  const PluginSlotCatalog({
    required this.entries,
    required this.stylesheets,
    this.hasThemePlugin = false,
  });

  final List<PluginSlotEntry> entries;

  /// 按响应里的插件顺序、插件内按 bundle 声明顺序（即级联顺序）。
  final List<PluginStylesheet> stylesheets;

  /// plugin/slots 里有没有 ui-theme。
  ///
  /// 只用于诊断措辞：装了 ui-theme 却一份令牌都没给，说明内核版本太老
  /// （没透出 lib/styles），要报出来；没装 ui-theme 则是完全正常的组合，
  /// 静默走内置兜底即可 —— 否则每条 dock 上方都会多出一条红色错误条。
  final bool hasThemePlugin;
}

/// plugin/slots 响应里有没有承载令牌的插件（见 [_kThemePluginIds]）。
bool hasThemePlugin(Map<String, dynamic> response) {
  final Object? rawPlugins = response['plugins'];
  if (rawPlugins is! List) {
    return false;
  }
  for (final Object? rawPlugin in rawPlugins) {
    if (rawPlugin is! Map) {
      continue;
    }
    if (_kThemePluginIds.contains("${rawPlugin['id'] ?? ''}")) {
      return true;
    }
  }
  return false;
}

/// 承载设计令牌的插件 id（不随 slot 变化）。
///
/// 内核把插件 id 规范化成「包名里 / 换成 _」这一种写法（见 store.cc 的
/// PluginDir），但这里两种都认，免得换个内核版本就悄悄失效。
const Set<String> _kThemePluginIds = <String>{
  '@deepseek-ai_dsh-client-ui-theme',
  '@deepseek-ai/dsh-client-ui-theme',
};

/// 从 plugin/slots 响应里挑出要参与级联的样式表（纯函数，便于单测）。
///
/// 两类来源，顺序**即级联顺序**：
///   1. [themePluginIds]（ui-theme）发布的样式表 —— 全量 `--dsw-*` 令牌表，
///      含 `body[data-ds-dark-theme]` 的暗色覆盖。它们在前：令牌必须先于
///      组件样式声明，__dsw-__ 的 var() 才解析得到。
///   2. 本 slot 的插件自己的 module.css。
///
/// 为什么 ui-theme 必须单独挑：它不在任何 slot 的注册列表里（它只往设置页塞
/// 一行外观设置），按 slot 筛插件永远筛不到它 —— 这就是以前只能手工摘录
/// 令牌表、暗色主题下目标条一直是浅色的根因。
///
/// 别的插件仍然排除：它们的 CSS 与这里的元素树无关，混进来只会增加类名撞车。
List<PluginStylesheet> selectPluginStylesheets(
  Map<String, dynamic> response,
  Set<String> pluginIds, {
  Set<String> themePluginIds = _kThemePluginIds,
}) {
  final List<PluginStylesheet> tokens = <PluginStylesheet>[];
  final List<PluginStylesheet> component = <PluginStylesheet>[];
  final Object? rawPlugins = response['plugins'];
  if (rawPlugins is! List) {
    return tokens..addAll(component);
  }
  for (final Object? rawPlugin in rawPlugins) {
    if (rawPlugin is! Map) {
      continue;
    }
    final String pluginId = "${rawPlugin['id'] ?? ''}";
    final bool isTheme = themePluginIds.contains(pluginId);
    if (!isTheme && !pluginIds.contains(pluginId)) {
      continue;
    }
    final Object? rawSheets = rawPlugin['stylesheets'];
    if (rawSheets is! List) {
      continue;
    }
    for (final Object? rawSheet in rawSheets) {
      if (rawSheet is! Map) {
        continue;
      }
      final PluginStylesheet sheet = PluginStylesheet.fromJson(
        pluginId,
        Map<String, dynamic>.from(rawSheet),
      );
      if (sheet.text.trim().isEmpty) {
        continue;
      }
      (isTheme ? tokens : component).add(sheet);
    }
  }
  return tokens..addAll(component);
}

Future<PluginSlotCatalog> loadPluginSlotCatalog(
  DshClient client,
  String slotName,
) async {
  final Map<String, dynamic> response =
      await client.rpc('plugin/slots', const <String, dynamic>{});
  final List<PluginSlotEntry> entries = selectSlotEntries(response, slotName);
  final Set<String> pluginIds = <String>{
    for (final PluginSlotEntry entry in entries) entry.pluginId,
  };
  return PluginSlotCatalog(
    entries: entries,
    stylesheets: selectPluginStylesheets(response, pluginIds),
    hasThemePlugin: hasThemePlugin(response),
  );
}

/// 与插件版本无关的基础样式：设计令牌 + ui-primitives 的控件样式。
const List<String> _baseCssFiles = <String>[
  'assets/css/goal_tokens.css',
  'assets/css/ui_primitives.css',
];

/// 兜底：内核一份插件样式都没给时，才用这两份**预先落盘**的 module.css。
///
/// 它们带着某一次构建的类名哈希（仓库内是 wAZXaW_*），换插件版本就对不上
/// ——这正是必须走内核 stylesheets 的原因。保留它只是让「内核太旧、不认识
/// stylesheets」的组合仍能看出个大概形状，而不是纯文本。
const List<String> _fallbackPluginCssFiles = <String>[
  'assets/css/GoalBar.module.css',
  'assets/css/GoalCommandInputView.module.css',
];

/// 内核一份 ui-theme 令牌表都没给时的兜底（旧内核 / 没装 ui-theme）。
///
/// 为什么必须补：级联里只要一个 var() 解不开，整条声明就被丢弃
/// （见 lib/css/cascade.dart 的 resolveVars 返回 null 分支）。GoalBar 的
/// `.bar{background:var(--dsw-specific-menu)}` 一旦丢掉 background，卡片就完全
/// 透明——看起来和「没样式」一样。
///
/// 这里只兜 GoalBar / InlineEditor / Tooltip 实际引用、且内核完全没给的那些；
/// 正常路径（装了 ui-theme）走的是内核透出的全量令牌，这份表根本不参与。
/// 亮 / 暗成对写：只写一套会让另一套主题出现「浅色底 + 白字」这种读不出来的
/// 组合，这正是本任务要修的那个问题。
const Map<bool, Map<String, String>> _kTokenFallbacks = <bool, Map<String, String>>{
  false: <String, String>{
    '--dsw-alias-bg-base': 'rgb(255, 255, 255)',
    '--dsw-alias-border-l1': 'rgba(0, 0, 0, 0.04)',
    '--dsw-alias-border-l2': 'rgba(0, 0, 0, 0.1)',
    '--dsw-alias-border-l4': 'rgba(0, 0, 0, 0.16)',
    '--dsw-alias-label-caption': 'rgb(173, 178, 184)',
    '--dsw-alias-state-business-primary': 'rgb(65, 118, 230)',
    '--dsw-alias-tooltip-label': 'rgb(255, 255, 255)',
    '--dsw-specific-tip': 'rgb(249, 250, 251)',
    '--dsw-specific-menu': 'rgba(248, 249, 250, 0.94)',
    '--dsw-menu-backdrop-filter': 'blur(40px) saturate(150%)',
    '--dsw-elevation-stroke-color': 'rgba(0, 0, 0, 0.04)',
    '--dsw-elevation-stroke': '0 0 0 0.5px rgba(0, 0, 0, 0.04)',
    '--dsw-elevation-panel':
        '0 0 0 0.5px rgba(0, 0, 0, 0.04), 0 3px 8px 0 rgba(0, 0, 0, 0.03), 0 0 16px 0 rgba(0, 0, 0, 0.02)',
    '--dsw-font-xs-13': '400 13px/20px var(--dsw-font-family)',
  },
  true: <String, String>{
    '--dsw-alias-bg-base': 'rgb(21, 21, 23)',
    '--dsw-alias-border-l1': 'rgba(255, 255, 255, 0.06)',
    '--dsw-alias-border-l2': 'rgba(255, 255, 255, 0.12)',
    '--dsw-alias-border-l4': 'rgba(255, 255, 255, 0.2)',
    '--dsw-alias-label-caption': 'rgb(129, 133, 140)',
    '--dsw-alias-state-business-primary': 'rgb(96, 165, 250)',
    '--dsw-alias-tooltip-label': 'rgb(255, 255, 255)',
    '--dsw-specific-tip': 'rgb(53, 54, 56)',
    '--dsw-specific-menu': 'rgba(48, 49, 54, 0.94)',
    '--dsw-menu-backdrop-filter': 'blur(40px) saturate(150%)',
    '--dsw-elevation-stroke-color': 'rgba(255, 255, 255, 0.2)',
    '--dsw-elevation-stroke': '0 0 0 0.5px rgba(255, 255, 255, 0.2)',
    '--dsw-elevation-panel':
        '0 0 0 0.5px rgba(255, 255, 255, 0.2), 0 3px 8px 0 rgba(0, 0, 0, 0.03), 0 0 16px 0 rgba(0, 0, 0, 0.02)',
    '--dsw-font-xs-13': '400 13px/20px var(--dsw-font-family)',
  },
};

/// 一次装载的结果：合成规则 + 两套主题下的令牌 + 装载过程中的问题。
///
/// 令牌不是「取某一份表的 :root」，而是用 [computeScopeRootStyle] 在真正的
/// 文档根（`html` → `body`）上求一遍值——ui-theme 的暗色覆盖写在
/// `body[data-ds-dark-theme]` 上，只有这样才能取到它。
class PluginStyleLoad {
  const PluginStyleLoad({
    required this.rules,
    required this.keyframes,
    required this.schemes,
    required this.issues,
  });

  final List<CssRule> rules;
  final List<CssKeyframes> keyframes;

  /// 亮 / 暗两套解析完成的自定义属性（key 是「是否暗色」）。
  final Map<bool, Map<String, String>> schemes;

  /// 可以照实展示的问题（缺资产、内核没给样式表、CSS 解析失败）。
  /// 空列表表示样式链路完整。
  final List<String> issues;

  /// 取某一套主题的样式表。
  ///
  /// 只换 [CssStyleSheet.variables]：规则本身两套主题共用（暗色覆盖是普通
  /// 规则，已经在 [schemes] 的求值里算过了），每次切主题不用重新解析 CSS。
  CssStyleSheet sheetFor(bool dark) => CssStyleSheet(
        rules: rules,
        keyframes: keyframes,
        variables: schemes[dark] ?? const <String, String>{},
      );
}

/// 在合成规则上求出亮 / 暗两套自定义属性。
///
/// @param rules 已合并的规则（令牌表在前、插件样式在后）。
/// @param containerWidth 求值容器宽（只影响容器单位）。
/// @param containerHeight 求值容器高。
/// @returns `{false: 亮色令牌, true: 暗色令牌}`。
Map<bool, Map<String, String>> _resolveSchemes(
  List<CssRule> rules, {
  double? containerWidth,
  double? containerHeight,
}) {
  final CssStyleSheet shell = CssStyleSheet(rules: rules);
  // 令牌求值只需要一个稳定的视口尺寸：`--dsw-*` 全是绝对色值/长度，唯一的
  // 尺寸敏感项是容器单位（cqw/cqh），令牌表里没用到。
  final double width = containerWidth ?? 1280;
  final double height = containerHeight ?? 800;
  final Map<bool, Map<String, String>> out = <bool, Map<String, String>>{};
  for (final bool dark in <bool>[false, true]) {
    final MediaContext media = MediaContext.fromViewport(
      width,
      height,
      colorScheme: dark ? 'dark' : 'light',
    );
    final ComputedStyle root = computeScopeRootStyle(
      sheet: shell,
      media: media,
      dark: dark,
      containerWidth: containerWidth,
      containerHeight: containerHeight,
    );
    // ui-theme 把派生 elevation（--dsw-elevation-*）声明在 `body *` 上而不是
    // body 上，理由是「逐元素声明才能让组件重绑 --dsw-elevation-stroke-color」。
    // 宿主树里每个元素的祖先链是真实元素 + 合成 body，这里再用一个无类名的
    // 合成子元素求一遍，把 `body *` 作用域的自定义属性也收进来；否则 GoalBar 的
    // `box-shadow: var(--dsw-elevation-panel)` 会因为 var() 解不开被整条丢弃。
    final ComputedStyle descendant = computeStyle(
      sheet: shell,
      element: ElementPath(tag: 'div', parent: scopeRootBody(dark: dark)),
      media: media,
      parentStyle: root,
      containerWidth: containerWidth,
      containerHeight: containerHeight,
    );
    out[dark] = Map<String, String>.unmodifiable(<String, String>{
      ...root.customProperties,
      ...descendant.customProperties,
    });
  }
  return out;
}

/// 判定「内核到底给没给令牌表」的锚点变量。
///
/// 取这个变量而不是随便一个：ui-theme 的 design-platform.css 在浅色 `body`
/// 上一定声明它，GoalBar 的每一行文案都要用它。
const String _kTokenProbe = '--dsw-alias-label-primary';

/// 装载一次渲染的样式表：内置兜底 → 控件 → **内核给的插件样式表**。
///
/// 顺序即级联顺序，后写覆盖。内核给的样式表里已经包含 ui-theme 的全量令牌
/// （`lib/styles/*.css` 由内核 plugin/slots 一并透出，见 install_rpc.cc 的
/// ReadStyleFiles），它排在插件组件样式之前，与 Web 端注入顺序一致。
Future<PluginStyleLoad> _loadStyles(
  List<PluginStylesheet> pluginSheets, {
  bool themePluginInstalled = false,
  double? containerWidth,
  double? containerHeight,
}) async {
  final List<CssRule> rules = <CssRule>[];
  final List<CssKeyframes> keyframes = <CssKeyframes>[];
  final List<String> issues = <String>[];

  Future<void> loadFile(String path) async {
    try {
      final CssStyleSheet sheet = CssParser(await readPluginAsset(path)).parse();
      rules.addAll(sheet.rules);
      keyframes.addAll(sheet.keyframes);
    } catch (error) {
      debugPrint('[plugin-slot] 样式表读取失败 $path: $error');
      issues.add('样式表 $path 读取失败：$error');
    }
  }

  for (final String path in _baseCssFiles) {
    await loadFile(path);
  }

  if (pluginSheets.isEmpty) {
    // 内核没给任何插件样式：退回预先落盘的那两份（类名哈希可能过时）。
    for (final String path in _fallbackPluginCssFiles) {
      await loadFile(path);
    }
    issues.add(
      '内核没有返回插件样式表（plugin/slots 的 stylesheets 为空），'
      '已退回内置副本；类名哈希可能与本机插件版本不一致，界面会退化成无样式。',
    );
  } else {
    for (final PluginStylesheet pluginSheet in pluginSheets) {
      try {
        final CssStyleSheet sheet = CssParser(pluginSheet.text).parse();
        rules.addAll(sheet.rules);
        keyframes.addAll(sheet.keyframes);
      } catch (error) {
        debugPrint('[plugin-slot] 插件样式表解析失败 ${pluginSheet.path}: $error');
        issues.add(
          '插件 ${pluginSheet.pluginId} 的样式表 ${pluginSheet.path} 解析失败：$error',
        );
      }
    }
  }

  // 令牌求值：在合成规则上按 `html` → `body`（暗色时带 data-ds-dark-theme）求
  // 两遍，拿到亮 / 暗两套解析完成的自定义属性。不能用 sheet.variables：
  // 那只是「第一份表的 :root」，取不到 body 上的语义别名，更取不到暗色覆盖。
  final Map<bool, Map<String, String>> schemes = _resolveSchemes(
    rules,
    containerWidth: containerWidth,
    containerHeight: containerHeight,
  );

  // 内核没给令牌表（旧内核 / 没装 ui-theme）时才用内置兜底填缺，不覆盖已有值。
  // 只在「装了 ui-theme 却拿不到令牌」时报错条：这说明内核版本太老，
  // 没把 lib/styles 透出来；没装 ui-theme 的组合是正常的，静默走兜底。
  bool tokensFromKernel = true;
  for (final bool dark in <bool>[false, true]) {
    final Map<String, String> merged = <String, String>{
      ...?_kTokenFallbacks[dark],
      ...schemes[dark] ?? const <String, String>{},
    };
    schemes[dark] = Map<String, String>.unmodifiable(merged);
    if (!merged.containsKey(_kTokenProbe)) {
      tokensFromKernel = false;
    }
  }
  if (!tokensFromKernel && themePluginInstalled) {
    issues.add(
      '插件里有 ui-theme，但内核没有透出它的令牌表（plugin/slots 的 stylesheets 里'
      '找不到 $_kTokenProbe）。这通常意味着内置内核版本较老；已退回内置兜底令牌，'
      '颜色与真机主题可能有偏差。',
    );
  }

  return PluginStyleLoad(
    rules: rules,
    keyframes: keyframes,
    schemes: schemes,
    issues: issues,
  );
}

/// 图标几何表；读不到就是空表（仍然渲染，只是不画 svg）。
Future<Map<String, Object?>> _loadIcons() async {
  try {
    final Object? raw = jsonDecode(await readPluginAsset(defaultIconsPath));
    if (raw is Map) {
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> e in raw.entries)
          '${e.key}': e.value,
      };
    }
  } catch (error) {
    debugPrint('[plugin-slot] 图标表读取失败: $error');
  }
  return const <String, Object?>{};
}

/// 把一个 slot 名称下所有插件注册的组件渲染出来。
///
/// 语义与 Web 端的 list slot 一致：按 order 升序，逐个渲染；没有注册项时
/// 显示 [fallback]（不占位、不画空盒子）。
class PluginSlotHost extends StatefulWidget {
  const PluginSlotHost({
    super.key,
    required this.slotName,
    required this.client,
    required this.context,
    this.fallback,
    this.maxHeight = 240,
    this.padding = const EdgeInsets.fromLTRB(4, 0, 4, 0),
    this.viewportHeight = 96,
  });

  /// slot 名称，例如 conversation.input.dock。
  final String slotName;

  /// 内核 RPC 客户端（plugin/slots、plugin/render、plugin/invoke）。
  final DshClient client;

  /// 传给插件的 props（sessionId 等）；对应原版 renderSlot 的 owner props。
  final Map<String, dynamic> context;

  /// 没有插件注册时显示什么（默认什么都不占）。
  final Widget? fallback;

  /// 单个插件组件的最大高度（超出内部滚动，不撑破输入卡）。
  final double maxHeight;

  /// 每个组件的外边距（左右留白与输入卡内边距对齐）。
  final EdgeInsets padding;

  /// 渲染视口高度（只用于 @media/@container 求值，不决定组件布局高度）。
  final double viewportHeight;

  @override
  State<PluginSlotHost> createState() => _PluginSlotHostState();
}

class _PluginSlotHostState extends State<PluginSlotHost> {
  /// 清单加载完之前是 null；空列表表示「确实没有插件」。
  List<PluginSlotEntry>? _entries;

  /// 空清单的退避重试（见 _load 里的说明）。
  int _catalogRetries = 0;
  static const int _kMaxCatalogRetries = 60;

  /// 挂起的重试定时器。用可取消的 Timer 而不是裸 Future.delayed：
  /// widget 卸载后还挂着一个 timer，flutter_test 会直接判失败
  /// （"A Timer is still pending even after the widget tree was disposed"）。
  Timer? _catalogTimer;

  /// 清单级错误（plugin/slots 本身失败）。
  Object? _error;

  /// 合成样式（规则 + 亮/暗两套令牌）；null 表示还没装载完。
  ///
  /// 为什么两套都留着：切主题时只换 [PluginStyleLoad.sheetFor] 的结果，
  /// 不用重新拉 plugin/slots、也不用重新解析几百条 CSS —— 真机上那是可见的卡顿。
  PluginStyleLoad? _styles;

  Map<String, Object?> _icons = const <String, Object?>{};

  /// 样式链路上的问题（缺资产 / 内核没给样式表 / 解析失败）。
  ///
  /// 必须画在界面上：以前这些只进 debugPrint，真机上「插件 UI 没有样式」
  /// 是完全静默的，只能连 logcat 才看得到。
  List<String> _styleIssues = const <String>[];

  /// 代数：旧请求回来时直接丢弃，避免慢响应覆盖新状态。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PluginSlotHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换 slot 或换内核客户端必须重新拉清单；只换 props（sessionId）时
    // 清单不变，交给子组件的 didUpdateWidget 触发一次重渲染。
    if (oldWidget.slotName != widget.slotName ||
        !identical(oldWidget.client, widget.client)) {
      // 旧 slot 的清单/样式/错误不能带到新 slot 上：新结果回来之前会继续拿
      // 旧 entries 渲染，甚至按旧条目继续空清单退避重试。一并清掉，并把
      // 重试预算还给新 slot；挂起的旧重试定时器也取消（否则它会按新 slot 再
      // 拉一次）。
      _catalogTimer?.cancel();
      _catalogTimer = null;
      setState(() {
        _entries = null;
        _styles = null;
        _error = null;
        _styleIssues = const <String>[];
        _icons = const <String, Object?>{};
        _catalogRetries = 0;
      });
      // 先作废旧代数的在途响应（_load 自己的 ++ 只在非远控分支里）：
      // 换到远控 client 时那条分支不递增代数，旧响应回来仍会 setState。
      _generation++;
      _load();
    }
  }

  /// 远控电脑模式：插件槽位**静默降级**。
  ///
  /// 远端 client 的 RPC 走 lan-bridge，而 lan-bridge 的 policy 硬拒 `plugin/*`
  /// （插件 = 电脑本地 JS 宿主，手机侧根本没有它们的组件树）。照常去调只会
  /// 换来一张「插件槽位 xx 加载失败 403 forbidden」的红卡 —— 对用户是无意义噪音，
  /// 也没有任何可操作项。
  ///
  /// 所以这里**不发起请求**，直接按「清单为空」走 fallback：既不报错，也
  /// **不**进入 [_scheduleCatalogRetry] 的空清单退避重试（那是给本机内核
  /// 后台载入插件用的，远控下永远等不到）。
  bool get _remoteHost => widget.client.bridgeTransport != null;

  Future<void> _load() async {
    if (_remoteHost) {
      // 只更新一次状态：entries 置空、错误置空，build 落到 fallback 分支
      // （见 build 里 `entries.isEmpty -> widget.fallback`）。
      if (mounted) {
        setState(() {
          _entries = const <PluginSlotEntry>[];
          _styles = null;
          _error = null;
        });
      }
      return;
    }
    final int generation = ++_generation;
    try {
      final PluginSlotCatalog catalog =
          await loadPluginSlotCatalog(widget.client, widget.slotName);
      final PluginStyleLoad styled = await _loadStyles(
        catalog.stylesheets,
        themePluginInstalled: catalog.hasThemePlugin,
      );
      final Map<String, Object?> icons = await _loadIcons();
      if (!mounted || generation != _generation) {
        return;
      }
      setState(() {
        _entries = catalog.entries;
        _styles = styled;
        _styleIssues = styled.issues;
        _icons = icons;
        _error = null;
      });
      // 清单为空也要退避重试：内核的插件是**后台线程**载入的（Engine::Start
      // 末尾 detach），客户端起来的那一刻 plugin/slots 就是空的。以前这里
      // 收下空表就再不回来，于是 dock 永远空白 —— 真机实测「插件明明装好了
      // 却什么都不显示」的主要成因。有注册项就停下重试（不再空转）。
      if (catalog.entries.isEmpty) _scheduleCatalogRetry();
    } catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      // 拉清单失败必须可见：插件面板空白最常见的根因就是这里。
      setState(() {
        _error = error;
        _entries = null;
      });
    }
  }

  /// 空清单的退避重试：1s 起，每次翻倍，封顶 5s，最多 60 次（约 4.5 分钟）。
  void _scheduleCatalogRetry() {
    if (_catalogRetries >= _kMaxCatalogRetries) return;
    _catalogRetries++;
    final int shift = _catalogRetries > 3 ? 3 : _catalogRetries - 1;
    final int backoff = 1000 * (1 << shift);
    final int delayMs = backoff > 5000 ? 5000 : backoff;
    _catalogTimer?.cancel();
    _catalogTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted) return;
      _load();
    });
  }

  @override
  void dispose() {
    _catalogTimer?.cancel();
    _catalogTimer = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final Object? error = _error;
    if (error != null) {
      return Padding(
        padding: widget.padding,
        child: PluginSlotErrorBar(
          pal: pal,
          title: '插件槽位 ${widget.slotName} 加载失败',
          detail: '$error',
        ),
      );
    }
    final List<PluginSlotEntry>? entries = _entries;
    final PluginStyleLoad? styles = _styles;
    if (entries == null || styles == null) {
      // 首帧：还没有清单。给 fallback 而不是空白闪一下。
      return widget.fallback ?? const SizedBox.shrink();
    }
    if (entries.isEmpty) {
      return widget.fallback ?? const SizedBox.shrink();
    }
    // 会话还没建好（sessionId 为空）时先不渲染：ctx-data.js 的包装组件在
    // 空 sessionId 下会回空 #fragment，画出来就是一条误导性的错误条。
    final Object? sessionId = widget.context['sessionId'];
    if (sessionId is String && sessionId.isEmpty) {
      return widget.fallback ?? const SizedBox.shrink();
    }
    // 主题跟随 Flutter 侧当前亮度：DshApp 已经把 dshThemeMode + 系统偏好解析成
    // Theme.brightness，这里不再看 dshThemeMode（那还要再判一次 system）。
    final bool dark = pal.dark;
    final CssStyleSheet sheet = styles.sheetFor(dark);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        // 宽度扣掉左右外边距，插件拿到的是内容列宽（与原版 dock 的 % 宽度一致）。
        final double innerWidth =
            (width - widget.padding.left - widget.padding.right)
                .clamp(0.0, double.infinity);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 样式链路的问题画在最上面：缺样式条目前是静默的，只能连 logcat。
            if (_styleIssues.isNotEmpty)
              Padding(
                padding: widget.padding,
                child: PluginSlotErrorBar(
                  pal: pal,
                  title: '插件样式未完全生效',
                  detail: _styleIssues.join('\n'),
                ),
              ),
            for (final PluginSlotEntry entry in entries)
              Padding(
                padding: widget.padding,
                child: ConstrainedBox(
                  // 必须给上界：PluginHostView 内部是竖向 SingleChildScrollView，
                  // 无界高度会直接断言失败。
                  constraints: BoxConstraints(maxHeight: widget.maxHeight),
                  child: _PluginSlotComponent(
                    key: ValueKey<String>(
                      'slot:${entry.pluginId}:'
                      '${entry.id ?? entry.key ?? entry.name}',
                    ),
                    entry: entry,
                    client: widget.client,
                    props: widget.context,
                    sheet: sheet,
                    icons: _icons,
                    pal: pal,
                    viewportWidth: innerWidth,
                    viewportHeight: widget.viewportHeight,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 一个插件组件：持有自己的 PluginRenderBridge（hook 槽跟着组件走）。
class _PluginSlotComponent extends StatefulWidget {
  const _PluginSlotComponent({
    super.key,
    required this.entry,
    required this.client,
    required this.props,
    required this.sheet,
    required this.icons,
    required this.pal,
    required this.viewportWidth,
    required this.viewportHeight,
  });

  final PluginSlotEntry entry;
  final DshClient client;
  final Map<String, dynamic> props;
  final CssStyleSheet sheet;
  final Map<String, Object?> icons;
  final DshPalette pal;
  final double viewportWidth;
  final double viewportHeight;

  @override
  State<_PluginSlotComponent> createState() => _PluginSlotComponentState();
}

class _PluginSlotComponentState extends State<_PluginSlotComponent> {
  PluginRenderBridge? _bridge;
  RenderResponse? _response;
  Object? _error;
  int _generation = 0;

  /// 内核「这个插件脏了」的推送订阅。
  StreamSubscription<PluginNeedsRender>? _needsRenderSub;

  /// 内核「数据变了」（kernel/dataChanged）的推送订阅。
  ///
  /// 与 _needsRenderSub 分开：needsRender 是插件自己的 state 变了，
  /// 这条是内核持久数据（goals.json / 会话事件流）变了 —— 插件只是只读
  /// 服务端数据时，没有它界面永远停在旧值上。
  StreamSubscription<KernelDataChanged>? _dataChangedSub;

  /// 是否有一次 plugin/render 在途。
  ///
  /// QuickJS 是单线程的，同一插件并发发两个 plugin/render 会串（内核侧
  /// plugin_mu_ 会把它们排成一队，但回调顺序与状态提交顺序不一致，界面会
  /// 回退到旧帧）。所以这里单飞：在途时只记「还要再来一次」，
  /// 回来后再补一次（单飞 + 排队合并）。
  bool _rendering = false;

  /// 在途期间又收到通知：合并成一个「pending」，结束后只补渲染一次。
  bool _renderQueued = false;

  /// 首帧失败后的重试次数（已用掉的）。
  ///
  /// 为什么需要：内核的插件是 **后台线程** 载入的（Engine::Start 末尾 detach），
  /// 客户端起来后第一轮 plugin/render 很可能赶在 LoadAll 之前 —— 那时组件还
  /// 没注册，结果就是一张「找不到组件」/「没有产出」的错误条，而且**不会自愈**
  /// （错误卡片不是响应式的）。真机实测：首帧报错，手动重载插件后才正常。
  /// 这里做有限次退避重试，把这段启动竞态吃掉；真失败（插件确实没注册）
  /// 依旧留错误条，不掩盖问题。
  ///
  /// 预算按**实测**定：模拟器上内核从 listening 到宿主把插件全部 apply 完
  /// 约 35 秒（每插件一个 JSContext + 读字节码 + 跑 apply，15+ 个原版插件），
  /// 而客户端在 2 秒内就发出了第一条 plugin/render。所以退避上限固定在
  /// 5 秒、总预算约 2 分钟（0.6 / 1.2 / 2.4 / 4.8 之后每 5 秒一次，共 24 次）。
  /// 超过预算还在失败 = 插件确实没注册（或 inject 失败），照实画错误条。
  int _retries = 0;

  static const int _kMaxRetries = 40;

  /// 单次退避上限：再长用户就以为界面死了。
  static const int _kMaxRetryDelayMs = 5000;

  bool get _retryable => _retries < _kMaxRetries;

  @override
  void initState() {
    super.initState();
    _bridge = PluginRenderBridge(
      client: widget.client,
      pluginId: widget.entry.pluginId,
    );
    _subscribeNeedsRender();
    _subscribeKernelData();
    _render();
  }

  /// 订阅内核的重绘通知，只认本 slot 这个插件（+ 组件路径 + 会话）。
  void _subscribeNeedsRender() {
    _needsRenderSub?.cancel();
    _needsRenderSub = widget.client.pluginNeedsRender.listen(
      (PluginNeedsRender notice) {
        if (!mounted) return;
        if (!_matches(notice)) return;
        _requestRender();
      },
      // 流关闭（客户端 dispose）不是错误：卸载路径自己会取消订阅。
      onError: (Object error) {
        debugPrint('[plugin-slot] needsRender 订阅出错: $error');
      },
    );
  }

  /// 订阅内核的「数据变了」通知（kernel/dataChanged）。
  ///
  /// 只认**本 slot 这个会话**的通知；再按类别收窄，避免把每一条会话事件
  /// 都变成一次 plugin/render（QuickJS 单线程，重渲染是有成本的）：
  ///   * goal：目标条/目标摘要变了，必须重画（这正是 c2 报的那个缺口）；
  ///   * session：只有轮次起止会改变插件看到的状态（running / 轮次计数），
  ///     标题/归档/消息体由其它位置自己处理。
  void _subscribeKernelData() {
    _dataChangedSub?.cancel();
    _dataChangedSub = widget.client.kernelDataChanged.listen(
      (KernelDataChanged notice) {
        if (!mounted) return;
        if (!_matchesKernelData(notice)) return;
        debugPrint('[plugin-slot] kernel/dataChanged -> 重渲染 '
            '${widget.entry.pluginId}');
        _requestRender();
      },
      onError: (Object error) {
        debugPrint('[plugin-slot] kernelDataChanged 订阅出错: $error');
      },
    );
  }

  /// 数据变化是否该让本 slot 重渲染。
  bool _matchesKernelData(KernelDataChanged notice) {
    final Object? sessionId = widget.props['sessionId'];
    if (!notice.matchesSession(sessionId is String ? sessionId : null)) {
      return false;
    }
    if (notice.kind == 'goal') return true;
    if (notice.kind == 'session') {
      final String? type = notice.eventType;
      return type == 'turn/start' || type == 'turn/end';
    }
    return false;
  }

  /// 通知是否命中本 slot。
  bool _matches(PluginNeedsRender notice) {
    final Object? sessionId = widget.props['sessionId'];
    return notice.matches(
      pluginId: widget.entry.pluginId,
      componentPath: widget.entry.resolvedComponentPath,
      sessionId: sessionId is String ? sessionId : null,
    );
  }

  /// 收到重绘请求：在途就排队（合并成一次），空闲就直接渲染。
  void _requestRender() {
    if (_rendering) {
      _renderQueued = true;
      return;
    }
    _render();
  }

  @override
  void didUpdateWidget(_PluginSlotComponent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client ||
        oldWidget.entry.pluginId != widget.entry.pluginId) {
      _needsRenderSub?.cancel();
      _bridge?.dispose();
      _bridge = PluginRenderBridge(
        client: widget.client,
        pluginId: widget.entry.pluginId,
      );
      _subscribeNeedsRender();
      _subscribeKernelData();
      _response = null;
      _error = null;
      _render();
      return;
    }
    // props 变了（例如切会话）就重渲染；props 相同不重复请求内核。
    if (!_sameProps(oldWidget.props, widget.props) ||
        oldWidget.entry.resolvedComponentPath !=
            widget.entry.resolvedComponentPath) {
      _render();
    }
  }

  @override
  void dispose() {
    // 卸载语义：Dart 侧先跑挂起的 cleanup，内核那边的槽位随下次请求自然消失。
    _retryTimer?.cancel();
    _retryTimer = null;
    _needsRenderSub?.cancel();
    _needsRenderSub = null;
    _dataChangedSub?.cancel();
    _dataChangedSub = null;
    _bridge?.dispose();
    _bridge = null;
    super.dispose();
  }

  static bool _sameProps(Map<String, dynamic> a, Map<String, dynamic> b) {
    if (a.length != b.length) {
      return false;
    }
    for (final MapEntry<String, dynamic> e in a.entries) {
      if (b[e.key] != e.value) {
        return false;
      }
    }
    return true;
  }

  /// 请内核渲染一次，把结果（或错误）落到状态里。
  ///
  /// 注意：开始时不 setState —— 重渲染保留上一帧内容，避免闪烁；
  /// 只有结果回来才更新。
  Future<void> _render() async {
    final PluginRenderBridge? bridge = _bridge;
    if (bridge == null) {
      return;
    }
    // 单飞：在上途时把请求折叠成「结束再来一次」，绝不并发发第二个
    // plugin/render（见 _rendering 的说明）。
    if (_rendering) {
      _renderQueued = true;
      return;
    }
    _rendering = true;
    final int generation = ++_generation;
    try {
      final RenderResponse response = await bridge.render(
        componentPath: widget.entry.resolvedComponentPath,
        props: widget.props,
      );
      if (!mounted || generation != _generation) {
        return;
      }
      // 「渲染成功但产出空树」也算启动竞态：__dshSlots.* 包装组件在
      // ctx-data.js 没接上数据桥时不会发布，内核会回一个空 #fragment。
      // 这种也退避重试，而不是永远挂着一张错误条。
      //
      // 注意 _retries 只在**真画出东西**时清零：空树若也清零，重试预算
      // 永远不会耗尽，就是一个每 5 秒一次的无限轮询。
      final bool empty = _isEmpty(response.element);
      setState(() {
        _response = response;
        _error = null;
        if (!empty) _retries = 0;
      });
      if (empty && _retryable) _scheduleRetry();
    } catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      // 渲染失败必须画出来：插件 id + 内核原文（含「找不到组件」
      // 「组件抛异常」这类能直接定位的原因）。
      setState(() {
        _error = error;
        _response = null;
      });
      if (_retryable) _scheduleRetry();
    } finally {
      _rendering = false;
      // 在途期间攒下的通知：合并成一次补渲染（旧帧丢弃，只留最新状态）。
      if (_renderQueued) {
        _renderQueued = false;
        if (mounted) _render();
      }
    }
  }

  /// 挂起的重试定时器（可取消：卸载后还挂着 timer 会让 flutter_test 判失败）。
  Timer? _retryTimer;

  /// 安排一次退避重试（0.6s → 1.2s → 2.4s → 4.8s → 5s…）。
  void _scheduleRetry() {
    _retries++;
    final int backoff = 600 * (1 << (_retries - 1));
    final int delayMs =
        backoff > _kMaxRetryDelayMs ? _kMaxRetryDelayMs : backoff;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted) return;
      _render();
    });
  }

  /// 命中回调：元素上的函数 prop（PluginCallback / 闭包）。
  void _handleHit(PluginHit hit) {
    final PluginRenderBridge? bridge = _bridge;
    if (bridge == null) {
      return;
    }
    final Object? payload = hit.payload;
    // 原版大多数处理器是 (event) => ...，给一个最小事件对象。
    final Map<String, dynamic> event = <String, dynamic>{
      'type': 'click',
      'handler': hit.handler,
      'pluginId': widget.entry.pluginId,
      'sessionId': widget.props['sessionId'],
    };
    Future<dynamic>? pending;
    if (payload is PluginCallback) {
      pending = payload.callWith(event);
    } else if (payload is Map && payload['__fn'] is String) {
      pending = bridge.invokeCallback('${payload['__fn']}', <Object?>[event]);
    } else if (payload is Function) {
      final Object? result = payload();
      pending = result is Future ? result : Future<Object?>.value(result);
    }
    if (pending == null) {
      return;
    }
    pending.then<void>((_) {
      // 回调里插件可能改了 state（dispatch / setState）。
      // 本宿主的 hook 值由 Dart 侧持有，必须再渲染一次才看得见新状态。
      if (mounted) {
        _render();
      }
    }).catchError((Object error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final Object? error = _error;
    if (error != null) {
      // 错误照实画出来（不因为「后台还在重试」而静默）：能自愈的那次重试
      // 成功后会自然消失，真失败就留着。_scheduleRetry 在后台做退避。
      return PluginSlotErrorBar(
        pal: widget.pal,
        title: '插件 ${widget.entry.pluginId} 渲染失败',
        detail: '$error',
      );
    }
    final RenderResponse? response = _response;
    if (response == null) {
      // 首次渲染在途：不占位（dock 不会因为一次 RPC 而抖一下高度）。
      return const SizedBox.shrink();
    }
    if (_isEmpty(response.element)) {
      // ctx-data.js 在 inject 抛错时会回一个空 #fragment：
      // 这等于「组件没画出来」，必须说明，而不是留一块空白。
      return PluginSlotErrorBar(
        pal: widget.pal,
        title: '插件 ${widget.entry.pluginId} 没有产出可见元素',
        detail: '组件 ${widget.entry.resolvedComponentPath} 返回了空树；'
            '原版语义下通常是 inject(sessionId) 失败，或该会话不满足插件前提。',
      );
    }
    return PluginHostView(
      source: PluginFrameSource(
        element: response.element,
        sheet: widget.sheet,
        icons: widget.icons,
      ),
      viewportWidth: widget.viewportWidth,
      viewportHeight: widget.viewportHeight,
      // dock 嵌在输入卡里：不要宿主自己的灰底与 12px 留白，由外层控制。
      padding: EdgeInsets.zero,
      background: const Color(0x00000000),
      onHit: _handleHit,
    );
  }

  /// 空树判定：内核在 inject 失败 / 组件返回 null 时给的是空 #fragment。
  static bool _isEmpty(ReactElement element) {
    return element.type == '#fragment' && element.children.isEmpty;
  }
}

/// 可读的错误条：插件 id + 错误原文。
///
/// 设计上刻意用「文本条」而不是 SnackBar：插件错误会一直存在（例如某会话
/// 不满足 inject 前提），弹一下就消失等于没报。
class PluginSlotErrorBar extends StatelessWidget {
  const PluginSlotErrorBar({
    super.key,
    required this.pal,
    required this.title,
    required this.detail,
  });

  final DshPalette pal;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: pal.dark ? const Color(0x332B1416) : const Color(0x1AD93036),
        borderRadius: BorderRadius.circular(DshRadius.sm),
        border: Border.all(color: const Color(0x33D93036), width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(Icons.error_outline, size: 14, color: DshColors.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: DshText.secondary.copyWith(
                    color: DshColors.error,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            detail,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: DshText.caption.copyWith(color: pal.labelSecondary),
          ),
        ],
      ),
    );
  }
}
