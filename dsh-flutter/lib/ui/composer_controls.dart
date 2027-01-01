import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/icons.dart';
import '../dsh/models.dart'
    show ModelOption, ModelBadge, asInt, asMap, reasoningLabelOf, kAllReasoningLevels;
import '../dsh/theme.dart';
import 'menu.dart';
import 'motion.dart';
// Tag 只在一处定义（`plugin_market_page.dart:1500-1555`，度量照原版
// `Tag.module.css:4-56`）。模型 badge 用的就是同一个 Tag 组件，
// 不另造一个（原版 `ModelSelect.tsx:418` 也是复用 ui-primitives 的 Tag）。
import 'plugin_market_page.dart' show DshTag, DshTagTone;

/// 输入卡控件行的固定尺寸。原版全部是显式 px，没有平台自适应，
/// 所以这里也写死，不跟随 `visualDensity` / `MaterialTapTargetSize`。
class _C {
  _C._();

  /// `+` 与发送按钮共用直径（原版注释明确要求同径同高）。
  ///
  /// 34 是原版实测值：InputBar.module.css 的 `.primary { width:34px; height:34px }`。
  /// 早先写成 32 是照旧稿，比原版小 2px，右组的自然宽也随之算小 2，
  /// 降级判定与真实排版差一格。
  static const button = 34.0;

  /// 三个 chip（权限 / Plan / 模型）统一高度。
  static const chipHeight = 28.0;

  static const chipRadius = 8.0;
  static const pillRadius = 999.0;

  static const iconPlus = 14.0;
  static const iconChevron = 14.0;
  static const iconModel = 16.0;
  static const iconSend = 16.0;

  static const gap = 12.0;
  static const gapCompact = 8.0;

  /// 控件行内边距：上 4 / 左右 8 / 下 8。
  ///
  /// 原版 `packages/client/ui-conversation/src/client/skeleton/InputBar.module.css:279`
  /// 的 `.row { padding: 4px 8px 8px }`（CSS 简写的三值是「上 / 左右 / 下」）。
  ///
  /// 早先这里写成 `(8, 2, 8, 6)`、注释里还把它记成「原版 `padding: 2px 8px 6px`」
  /// ——注释与取值一起错，上下各少 2。用户能看出的症状是「内部元素还可以
  /// 再往下来一点，和左右等间距」：下边距本该与左右同为 8。
  static const rowPadding = EdgeInsets.fromLTRB(8, 4, 8, 8);

  /// 发送圆按钮的纵向偏移，原版 `.primary { transform: translateY(-2px) }`。
  /// 原因写在 CSS 注释里：控件行整体下沉 2px 后，圆形发送键要保持原来的座位。
  static const sendLift = -2.0;

  static const chipFont = 13.0;
  static const chipLine = 20.0;

  /// 思考 / 模型触发器的固定占位宽：左 8 + 右 4 内边距、16 图标、
  /// 文案两侧各 4、14 chevron（文案宽度另行相加）。
  static const triggerChrome = 50.0;

  /// 模型 / 思考触发器退成纯图标时的固定占位宽（无文案、无文案前那 4 的间距）。
  static const triggerChromeIconOnly = 46.0;

  /// 权限 chip 的固定占位宽：左 12 + 右 4 内边距、16 图标、两处 4、14 chevron。
  static const permissionChrome = 54.0;

  /// Plan chip 的固定占位宽：左右各 8 内边距、图标 14、间距 4。
  static const planChrome = 34.0;

  /// 模型触发器容器的 max-width（原版 360）。
  static const modelMaxWidth = 360.0;

}

/// 完全权限档的机器值。
///
/// **逐字照原版** `dsh-client-ui-permission-presets/src/client/presentation.ts:3-4`：
/// `export const FULL_ACCESS_PRESET = 'danger-full-access'`。原版把这一档当
/// 「必须过一次风险确认」的唯一判据（PermissionSelect.tsx:133-137、
/// PermissionRow.tsx:81-85 都直接比这个常量），不是比较中文文案。
const String _fullAccessMode = 'danger-full-access';

/// 三档权限的用户可读文案。
///
/// **逐字照原版 current-session 选择器字典**
/// `dsh-client-ui-permission-presets/src/client/locales.ts:42-59` 的 `accessZh`
/// （PermissionSelect 用的是 `permission.access` 命名空间，不是设置行那套
/// `settings.permission`；两套的差异只在确认文案的「智能体/新会话」措辞）。
const Map<String, String> _permissionModeLabels = <String, String>{
  'read-only': '仅可查看',
  'workspace-write': '工作区内修改',
  'danger-full-access': '完全权限',
};

/// 权限档位的一个可选项（机器值 + 用户可读文案）。
class PermissionOption {
  const PermissionOption({required this.value, required this.label});

  /// 机器值，直接写进 `settings.permission.mode`。
  final String value;

  /// 展示文案；来自内核 schema 的档位在本版有中文文案，未知档位原样显示。
  final String label;
}

/// 一次权限读取的服务端快照。
class PermissionSnapshot {
  const PermissionSnapshot({
    required this.writable,
    required this.current,
    required this.options,
  });

  /// 服务端是否允许写（`settings/describe` 顶层的 writable）。
  final bool writable;

  /// 当前生效档位的机器值（`permission.mode` 的实际值）。
  final String current;

  /// 服务端公布的档位列表；chip 只列这里给出的项，不自造第四档。
  final List<PermissionOption> options;
}

/// 权限 chip 的读写口。
///
/// 为什么做成注入的端口而不是 chip 自己发 HTTP：连接句柄 `DshClient`（持有
/// cookie 与 baseUrl）由 `chat_page.dart:150` 创建，控件行没有它的引用；
/// 由调用方把 [DshClientPermissionAccess] 经 [ComposerControls.permission]
/// 传进来。
abstract interface class PermissionAccess {
  /// 读服务端当前值。失败抛异常。
  Future<PermissionSnapshot> load();

  /// 写一个档位，**并重新读回**服务端结果；不做乐观更新。
  Future<PermissionSnapshot> save(String mode);
}

/// [PermissionAccess] 在本内核上的实现：读写 `settings.permission.mode`。
///
/// 内核侧命名空间注册见 `dsh-core-cpp/src/settings/endpoints.cc:300-308`：
/// 只有 `mode` 一个字段，union 三档 `read-only` / `workspace-write` /
/// `danger-full-access`，默认 `workspace-write`。原版那套
/// `permission-presets` 目录 RPC + 会话级 `permissions` 投影在本内核没有，
/// 所以「选项」取 schema 里的 union 列表、「当前值」取 value.mode —— 两者是
/// 同一个事实的两面，不引入第二份状态。
class DshClientPermissionAccess implements PermissionAccess {
  /// 用内核客户端构造（应用里的唯一入口：`DshClient` 持有 cookie 与 baseUrl）。
  DshClientPermissionAccess(DshClient client)
      : _client = client,
        _rpc = client.rpc;

  /// 用一条一元 RPC 函数构造。
  ///
  /// 测试用：`DshClient.rpc` 要求先 `connect()`（它用的是连接期建好的
  /// `HttpClient`），单测不必为此跑完整个握手，所以这里允许直接注入 RPC。
  DshClientPermissionAccess.withRpc(this._rpc) : _client = null;

  /// 连接句柄；`withRpc` 构造时为 null。
  final DshClient? _client;

  /// 一元 RPC：`(endpoint, args) -> result.value`，失败抛异常。
  final Future<Map<String, dynamic>> Function(
    String endpoint,
    Map<String, dynamic> args,
  ) _rpc;

  /// 同一个连接句柄视为同一个读写口。
  ///
  /// 这条很重要：宿主每次 build 都 new 一个读写口传给控件行时（`chat_page`
  /// 的常见写法），如果按对象身份判断就会**每次重建都重读一次服务端**，
  /// 流式期间每帧一次 RPC。按连接句柄判等才不会这样。
  @override
  bool operator ==(Object other) {
    if (other is! DshClientPermissionAccess) return false;
    final DshClient? mine = _client;
    if (mine != null) return identical(mine, other._client);
    return identical(_rpc, other._rpc);
  }

  @override
  int get hashCode => identityHashCode(_client ?? _rpc);

  /// 设置命名空间名（endpoints.cc:307 `store->Register("permission", ...)`）。
  static const String namespace = 'permission';

  /// 字段名（endpoints.cc:303 `dict.emplace_back("mode", ...)`）。
  static const String modeKey = 'mode';

  @override
  Future<PermissionSnapshot> load() async {
    final Map<String, dynamic> view =
        await _rpc('settings/describe', const <String, dynamic>{});
    return _snapshotOf(view);
  }

  @override
  Future<PermissionSnapshot> save(String mode) async {
    // 先读一次拿 revision：内核 `settings/update` 是 CAS
    // （endpoints.cc:200-218，`ExpectedRevision(args)`）。
    final Map<String, dynamic> before =
        await _rpc('settings/describe', const <String, dynamic>{});
    final Map<String, dynamic> ns = _namespaceOf(before);
    if (ns.isEmpty) {
      throw StateError('settings/describe 没有 $namespace 命名空间');
    }
    await _rpc('settings/update', <String, dynamic>{
      'ns': namespace,
      'patch': <String, dynamic>{modeKey: mode},
      'expectedRevision': asInt(ns['revision']),
    });
    // 原版点选后也不乐观更新：`PermissionSelect.tsx:123-128` 只 setPick 等
    // 待，显示值仍取投影 (`useProjection('permissions')`)。本内核没有权限
    // 投影帧，等价做法是写成功后重新 describe，界面只认服务端这次返回的值。
    final Map<String, dynamic> after =
        await _rpc('settings/describe', const <String, dynamic>{});
    return _snapshotOf(after);
  }

  Map<String, dynamic> _namespaceOf(Map<String, dynamic> view) {
    final List<Object?> namespaces =
        view['namespaces'] as List<Object?>? ?? const <Object?>[];
    for (final Object? item in namespaces) {
      final Map<String, dynamic> ns = asMap(item);
      if (ns['ns'] == namespace) return ns;
    }
    return const <String, dynamic>{};
  }

  PermissionSnapshot _snapshotOf(Map<String, dynamic> view) {
    final Map<String, dynamic> ns = _namespaceOf(view);
    if (ns.isEmpty) {
      throw StateError('settings/describe 没有 $namespace 命名空间');
    }
    final Map<String, dynamic> value = asMap(ns['value']);
    // 档位来源就是内核 schema 的 union 列表（endpoints.cc:303-304），
    // 与「内核实际支持几档」是同一个声明，不另写一份常量。
    final Map<String, dynamic> dict = asMap(asMap(ns['schema'])['dict']);
    final List<Object?> list =
        asMap(dict[modeKey])['list'] as List<Object?>? ?? const <Object?>[];
    final List<PermissionOption> options = <PermissionOption>[];
    for (final Object? item in list) {
      final String optionValue = asMap(item)['value'] as String? ?? '';
      if (optionValue.isEmpty) continue;
      options.add(PermissionOption(
        value: optionValue,
        label: _permissionModeLabels[optionValue] ?? optionValue,
      ));
    }
    return PermissionSnapshot(
      writable: view['writable'] == true,
      current: value[modeKey] as String? ?? '',
      options: options,
    );
  }
}

/// 内核支持的**全部**思考等级（`session/setReasoning` 的取值域，升序）。
///
/// 1.9.44 起从四档扩到七档；顺序与标签的唯一权威在 `models.dart` 的
/// [kAllReasoningLevels] / [reasoningLabelOf]，这里只做别名，不再写死一份。
const List<String> _allReasoningChoices = kAllReasoningLevels;

/// 量一段 chip 文案的**自然宽度**。
///
/// 控件行要回答「放得下吗」，就得先知道每个控件的自然宽度。这里用
/// [TextPainter] 按与真实 [Text] 相同的样式与 textScaler 预量：
/// Text 默认继承 DefaultTextStyle（字体族、inherit），所以这里也先 merge，
/// 量出来的就是实际排版宽度（实测 deepseek-chat = 172.3，与控件行内实测一致）。
double _chipTextWidth(BuildContext context, String text, FontWeight weight) {
  final base = DefaultTextStyle.of(context).style;
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: base.merge(
        TextStyle(
          fontSize: _C.chipFont,
          height: _C.chipLine / _C.chipFont,
          fontWeight: weight,
        ),
      ),
    ),
    textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final double width = painter.width;
  painter.dispose();
  return width;
}

/// 权限 chip 里最宽的一条文案。
///
/// 档位文案来自服务端 settings（[PermissionSnapshot.options]），控件行在
/// **首帧**还没有快照，所以这里按本版已知的三档文案取最宽值保守估宽：
/// 实测「工作区内修改」最宽。未知档位即使更宽也只会被 chip 自身的
/// `maxWidth: 220` 截断（原版 PermissionSelect.module.css:6 同值），
/// 不会把发送按钮挤出屏幕。
double _permissionLabelWidth(BuildContext context) {
  var widest = 0.0;
  for (final String label in _permissionModeLabels.values) {
    final double w = _chipTextWidth(context, label, FontWeight.w500);
    if (w > widest) widest = w;
  }
  return widest;
}

/// 模型触发器当前显示的文案（与 [_ModelTrigger.build] 里的取值规则一致）。
String _modelLabelOf(List<ModelOption> models, String? value) {
  if (models.isEmpty) return '';
  final String current = value ?? models.first.id;
  for (final ModelOption m in models) {
    if (m.id == current) return m.label;
  }
  return current;
}

/// 当前选中的目录条目；不在目录里（手输的模型 id）返回 null。
///
/// 与 [_ModelTrigger] 的 `_current` 同一取值规则：value 为空时取第一条。
ModelOption? _modelOptionOf(List<ModelOption> models, String? value) {
  if (models.isEmpty) return null;
  final String current = value ?? models.first.id;
  for (final ModelOption m in models) {
    if (m.id == current) return m;
  }
  return null;
}

/// 输入卡的控件行，对应原版 `InputBar` 的 `.row`。
///
/// 原版结构（`InputBar.module.css` + `InputBar.tsx`）：
/// - `.row`：`padding: 4px 8px 8px`、`gap: 12px`、`flex-wrap: wrap`、
///   `justify-content: space-between`、`container-type: inline-size`；
/// - `.tools`（左）：gap 12，`+` 按钮 + `.modes`（权限 chip、Plan chip）；
/// - `.trailing`（右）：`margin-left: auto`、gap 12，模型触发器 + 发送按钮；
/// - `@container (max-width: 560px)` **只**把 `.tools` / `.modes` / `.trailing`
///   的 gap 从 12 降到 8，`.row` 自身 padding 与 gap 不变。
///
/// 三档禁用语义必须分开（原版三处不同）：
/// - `+` / 发送 = opacity 0.5 / 0.4；
/// - Plan chip = opacity 0.6；
/// - 权限 chip 与模型触发器**只换字色**，不降透明度。
///
/// 控件行的三段几何锚点（原版对应 `.row` / `.tools` / `.trailing`：
/// `InputBar.module.css:273-286`、`:312-321`）。
///
/// 为什么要显式持有：布局回归测试要 `tester.getRect` 取实际几何，而量宽
/// 又需要 GlobalKey（ValueKey 没有 currentContext）。两者合成一份，
/// 由测试构造并注入 ComposerControls.rowKeys；缺省由控件行自建。
class ComposerRowKeys {
  ComposerRowKeys([String prefix = 'composer'])
      : row = GlobalKey(debugLabel: '$prefix-row'),
        tools = GlobalKey(debugLabel: '$prefix-tools'),
        trailing = GlobalKey(debugLabel: '$prefix-trailing'),
        model = GlobalKey(debugLabel: '$prefix-model'),
        reasoning = GlobalKey(debugLabel: '$prefix-reasoning');

  /// `.row` 本体。
  final GlobalKey row;

  /// 左组 `.tools`。
  final GlobalKey tools;

  /// 右组 `.trailing`。
  final GlobalKey trailing;

  /// 右组里的模型触发器（量自然宽用）。
  final GlobalKey model;

  /// 右组里的思考触发器（量自然宽用）。
  final GlobalKey reasoning;
}


class ComposerControls extends StatelessWidget {
  ComposerControls({
    super.key,
    required this.pal,
    required this.models,
    required this.selectedModel,
    required this.canSend,
    required this.sending,
    required this.modelCompact,
    this.reasoning = 'none',
    this.reasoningChoices = const <String>['none'],
    this.planActive = false,
    this.running = false,
    this.inert = false,
    this.permission,
    this.permissionRevision = 0,
    this.rowKeys,
    this.modelsFailure,
    this.groupFailures = const <String>[],
    this.onReloadModels,
    this.badgeLocale = '',
    this.onAdd,
    this.onSend,
    this.onStop,
    this.onSelectModel,
    this.onSelectReasoning,
    this.keepInputFocus = true,
  });

  final DshPalette pal;

  /// 全部可选模型（内核 `session/modelCatalog` 的 items，可能来自多个 provider）。
  final List<ModelOption> models;
  final String? selectedModel;

  /// 当前生效的思考等级（none/low/medium/high，已按模型能力裁剪）。
  final String reasoning;

  /// 当前模型支持的档位（比如模型只支持到 low 就是 [none, low]）。
  /// 长度为 1 时不渲染思考 chip —— 没得选的东西不该占位置。
  final List<String> reasoningChoices;
  final bool canSend;
  final bool sending;

  /// plan 模式是否开启；关闭时 Plan chip 不渲染（原版行为）。
  final bool planActive;

  /// 会话是否正在生成回答；为真且草稿为空时发送按钮变「停止」。
  final bool running;

  /// 模型触发器是否**优先**退化为纯图标。
  ///
  /// 原版不是断点，而是 `observeControlRow` 用 ResizeObserver 量出
  /// 「所有子元素宽度和 + 列间距 > 可用宽度」时给 `.row` 加
  /// `data-model-compact`。
  ///
  /// 本移植版把这个判定**移进控件行内部**（只有这里知道真实可用宽）：
  /// 按各控件自然宽度之和逐档降级。外层传 true 只是「先按图标态起步」的
  /// 偏好，传 false 时仍会因放不下而自动退图标。
  final bool modelCompact;

  /// 未选工作区的占位态。
  ///
  /// 原版此时 `.tools[hidden]` / `.standardControls[hidden]` 生效：
  /// 权限 chip、Plan chip、模型触发器全部不渲染，只剩 `+` 与发送。
  /// 参考截图里虚线卡内确实只有这两个控件。
  final bool inert;

  /// 权限 chip 的读写口；null 表示调用方没接内核（此时 chip 不渲染）。
  ///
  /// 原版权限 chip 的当前值与提交都来自内核（`PermissionSelect.tsx:80`
  /// 的 `useProjection('permissions')`、`:123-128` 的 `select(preset)`）。
  /// 这里没有 `permissions` 投影帧，等价物是 `settings.permission.mode`；
  /// 传 null 表示「本宿主没有这个能力」，**不渲染 chip** 好过渲染一个
  /// 永远停在假值的控件（旧版就是本地 `_current` 字符串，界面在谎报安全等级）。
  ///
  /// 接线一行（宿主侧，本任务范围外）：
  /// ```dart
  /// permission: DshClientPermissionAccess(_client),
  /// ```
  /// `DshClientPermissionAccess` 按连接句柄判等，宿主每次 build 新建一个也不会
  /// 触发重复读取。
  final PermissionAccess? permission;


  /// 量宽用的 GlobalKey 集合（可选）：控件行用 RenderBox 取两组的真实
  /// 自然宽，GlobalKey 必须每条行各自一份（static 会被同屏两条行抢用）。
  /// 缺省时控件行自己建一份；widget 测试可显式传入同一份再从 key 取几何。
  final ComposerRowKeys? rowKeys;

  /// 本次构建实际使用的键（调用方没给就自建一份）。
  ComposerRowKeys get _keys => rowKeys ?? _fallbackKeys;

  /// 缺省键：懒建一次，跟随本实例。（[GlobalKey] 不能是 const，故构造器
  /// 不再是 const——全仓构造点都不使用 const 构造，已核。)
  final ComposerRowKeys _fallbackKeys = ComposerRowKeys();


  /// 外部改动权限后的刷新信号：值一变，chip 就重读一次服务端。
  ///
  /// 原版权限 chip 是**每会话投影**（`permission-presets/src/client/index.ts:177-184`
  /// 按 sessionId 注入），别处（`/permission` 命令、设置页）改了当前值，
  /// 投影帧一到 chip 自己就变。本内核没有这条投影帧，等价做法是由宿主在
  /// 已知「权限可能变了」时自增这个计数——否则 chip 会停在进入页面时的旧值，
  /// 又是一次谎报。
  final int permissionRevision;

  /// 模型目录加载失败的文案；null = 没有失败。
  ///
  /// 原版把这次失败作为**菜单里的一条错误带**呈现（`ModelSelect.tsx:550-561`）：
  /// 整次加载失败给 `error.action`「模型操作失败：{message}」，某个 provider
  /// 分组失败给 `warning.groupLoad`「{name} 加载失败：{message}」。宿主负责把
  /// `session/modelCatalog` 的失败翻成这两句之一（本仓取数在
  /// `client.dart:939-1010` 的 `_loadModels`），控件行只画与重试。
  ///
  /// 传 null 与「没有失败」等价：菜单不画错误带。
  final String? modelsFailure;

  /// 逐 provider 的分组失败文案（原版 `warning.groupLoad`，`ModelSelect.tsx:624-629`）。
  ///
  /// 数据来自内核 rc2 目录的 `failures[]`（`DshClient.modelCatalogFailures`），
  /// 一行一条，画在整次失败带之后、分组列表之前；空表 = 没有分组失败。
  final List<String> groupFailures;

  /// 重新拉取模型目录；null 表示本宿主没有该入口（此时不画「重试」按钮）。
  ///
  /// 原版重试就是重跑 `load()`（`ModelSelect.tsx:97-99` 的 error strip 注释与 `reload`）。
  final VoidCallback? onReloadModels;

  /// badge 译文的 App 内语言（`language.locale`）；空串 = 缺省 zh。
  ///
  /// 原版 `resolveText` 取的是 Host 的活动 locale，那来自这个设置项，
  /// **不是**设备语言 —— 所以这里由宿主传入读到的值，控件行不自作主张。
  final String badgeLocale;

  final VoidCallback? onAdd;
  final VoidCallback? onSend;

  /// 停止当前轮次（原版运行中主按钮的行为）。
  final VoidCallback? onStop;

  /// 选模型：回调带 provider（多网关时内核要一起知道往哪家发）。
  final ValueChanged<ModelOption>? onSelectModel;

  /// 选思考等级；热生效（内核写 ui-chat.reasoning_effort，下一条消息即用）。
  final ValueChanged<String>? onSelectReasoning;

  /// 点控件是否保持输入框焦点（原版 InputBar 所有按钮的 `onMouseDown={keepFocus}`）。

  /// 为真（缺省）时，控件里的交互会包进 `ExcludeFocus`：
  ///
  ///   * `MenuAnchor` 打开后会下一帧给**触发按钮自己的 FocusNode** 发 `requestFocus()`
  ///     （`material/menu_anchor.dart:2274-2283` 的 `_handleOpen`）；流式 / 键盘打开时
  ///     那一下会把焦点从 TextField 挪走 → 软键盘收起，面板/insets 变化又把菜单关掉。
  ///     包 `ExcludeFocus` 后 ButtonStyleButton 拿不到焦点（`Focus(skipTraversal`
  ///     门内的焦点节点被跳过），焦点留在输入框，菜单照常打开。
  ///   * `+` 菜单（chat_page 的斜杠菜单）也靠这一项保持输入框焦点。
  ///
  /// 宿主（chat_page）会把它设为真；仅有需要极度精确的旧行为测试才传假。
  final bool keepInputFocus;

  @override
  Widget build(BuildContext context) {
    // 整行控件都属于「输入框的一部分」（原版 InputBar 的 keepFocus 语义，
    // `InputBar.tsx:512` 等按钮的 `onMouseDown={keepFocus}`：点控件的 pointerdown
    // 不让编辑器失焦）。
    //
    // 为什么必须包：控件里的 chip 是 `MenuAnchor`（思考 / 模型 / 权限），
    // 打开菜单时它会把焦点挪到自己的子节点上 —— 输入框失焦 → 软键盘收起。
    // 套进 `TextFieldTapRegion` 后，整行点击对 TextField 而言都是「区域内」的：
    // `EditableText` 的 onTapOutside 不触发，焦点留在输入框，菜单照常打开。
    // TextFieldTapRegion 默认 groupId 与 TextField 相同（`_EditableTextState`
    // 用的是同一个缺省 groupId，见 editable_text.dart:1560-1571、:5909-5913）。
    // 它只解决「onTapOutside 失焦」这一半；MenuAnchor 自己抢焦点的另一半由
    // 每个触发器上的 `keepInputFocus`（ExcludeFocus）补。
    return TextFieldTapRegion(
      child: LayoutBuilder(
      builder: (context, c) {
        final gap = c.maxWidth <= 560 ? _C.gapCompact : _C.gap;
        // 控件行真正可用的宽度：LayoutBuilder 给的是整行宽（含行内边距 8 + 8），
        // 内容能用的只有扣掉这两段之后的部分。
        //
        // 只取 `horizontal`：`_C.rowPadding` 上下各改了 2（原版 `:279` 的
        // `padding: 4px 8px 8px`），左右仍是 8+8，所以可用宽**不受影响**。
        final double available = math.max(
          0.0,
          c.maxWidth - _C.rowPadding.horizontal,
        );
        // 原版 `@container (max-width: 460px)` 让权限 chip 在有图标时隐掉文字。
        // 容器指的是**按钮行**，不是 chip 自己——早先用 chip 内的 LayoutBuilder
        // 取 maxWidth，在 Row 里是无穷大，判定永远不成立。
        final hideChipLabels = c.maxWidth <= 460;

        // 思考等级的可选档位：目录真的给出 >1 档时照搬；否则（能力上限没配置，
        // `models[*].reasoning` 恒为 none）仍给全部四档，由内核
        // `session/setReasoning` 按上限裁剪。否则用户在对话里连改档位的入口都没有，
        // 只能进设置改「能力上限」——那不是当前档位。
        final List<String> choices = reasoningChoices.length > 1
            ? reasoningChoices
            : _allReasoningChoices;
        final bool capUnset = reasoningChoices.length <= 1;

        // ---- 放得下吗：按各控件的**自然宽度**判定，放不下就逐档降级 ----
        //
        // 根因（实测）：外层曾用 `MediaQuery.sizeOf(context).width <= 420` 判
        // compact，那是**整屏宽**、不是控件行的可用宽，阈值也与控件行真正需要的
        // 宽度无关。360 宽时右组自然宽 373.3 > 可用 344，模型触发器本该退成图标
        // 却没退，于是 `RenderFlex overflowed by 29 pixels`，发送按钮被挤到
        // x=357.3..373.3（屏幕只有 360）。
        //
        // 这里按原版 `observeControlRow` 的判据做实：
        // 「所有子元素自然宽度和 + 间距 > 可用宽度」时降级。降级顺序：
        //   1) 原样（文案齐全）；
        //   2) 模型触发器退纯图标（原版 `data-model-compact`）；
        //   3) 思考触发器也退纯图标（只留 think + chevron）。
        // 触发器「不渲染」的判据必须与 [_ModelTrigger.build] 完全一致：
        // 目录空**但有失败信息**时触发器仍然渲染（失败条与重试在菜单里，
        // 原版 `ModelSelect.tsx:547-561`）。否则宽度预算会按 0 算、
        // 实际却画了一个 chip，导致溢出。
        final bool modelsEmpty = models.isEmpty && modelsFailure == null;
        // 没接内核就没有权限 chip（见 [_ModeChips]），此时宽度记 0：
        // 否则窄屏会白让出 54+ 的预算，把模型触发器提前压成纯图标。
        //
        // 但「接了读写口」不等于「现在画得出 chip」：chip 在拿到服务端快照
        // 之前是 SizedBox.shrink()（_PermissionChip.build 里 snapshot == null
        // 分支，原版 PermissionSelect.tsx:95 同判据）。判宽一律按「chip 在位」
        // 的上限估——宁可把「快照未到」当成有 chip（多折一行），也不能当 0
        // 后单行硬塞：544 档那 6.8px 就是这么溢出来的。
        final double permissionWidth = permission == null
            ? 0.0
            : (hideChipLabels
                ? _C.permissionChrome
                : _C.permissionChrome + _permissionLabelWidth(context));
        final double planWidth = planActive
            ? gap +
                  _C.planChrome +
                  _chipTextWidth(context, 'Plan', FontWeight.w500)
            : 0.0;
        final double leftWidth = _C.button + gap + permissionWidth + planWidth;
        final double reasoningFull =
            _C.triggerChrome +
            _chipTextWidth(
              context,
              '思考 ${reasoningLabelOf(reasoning)}',
              FontWeight.w400,
            );
        // 下面这些都是**预算**（量文字宽 + 常量小计），与真实排版并不相等：
        // 触发器文案在真实排版里是 `Flexible`（`_triggerBody` 的 `ModelLabel`
        // 名字），按剩余空间收放，实测可相差上百 px。所以预算只当「下限」，
        // 真正判宽见下面的 `safeWidth`。
        //
        // 模型触发器容器有 max-width 360，超了会被 Ellipsis 截断，按 360 计。
        //
        // 文案宽按 [ModelLabel] 的实际组成算：名字，加 badge 时再加
        // 「4px 间距 + Tag（padding 1×8 + 11px 字）」。原版 `.badgedName`
        // 也是 `inline-flex; gap: 4px`（ModelSelect.module.css:308-315），
        // 所以 badge 会实打实增加占位，不能按纯名字估宽。
        final ModelOption? modelCurrent = models.isEmpty
            ? null
            : _modelOptionOf(models, selectedModel);
        final String badgeText =
            modelCurrent?.badge?.resolveText(locale: badgeLocale) ?? '';
        const double badgeChrome = 4 + 16; // gap 4 + Tag 左右 padding 各 8
        final double badgeWidth = badgeText.isEmpty
            ? 0.0
            : badgeChrome + _chipTextWidth(context, badgeText, FontWeight.w500);
        final double modelFull = modelsEmpty
            ? 0.0
            : math.min(
                _C.modelMaxWidth,
                _C.triggerChrome +
                    _chipTextWidth(
                      context,
                      _modelLabelOf(models, selectedModel),
                      FontWeight.w400,
                    ) +
                    badgeWidth,
              );
        // ---- 折叠判定：全部用「量出来的真实自然宽」----
        //
        // 上一版用常量小计（_C.button / triggerChrome / … + 量出的文字宽）再叠一个
        // 固定余量补偏差。两处都不可靠：
        //   1. 常量小计与真实排版相差可达 163（模型触发器的名字是 Flexible，按
        //      剩余空间收放），固定余量补得住一档就补不住另一档（544 档溢出 6.8px）；
        //   2. 左组只要接了权限读写口就按「有 chip」计宽，而 chip 首帧无快照时是
        // 两组在「思考/模型各取哪一档」时的**安全宽**：
        //   实测（RenderBox 已量到）与预算（常量小计 + 量出的文字宽）取较大者。
        // 两条理由：
        //   1. 预算可能低于真实（Flexible 文案按剩余空间收放，实测可差上百 px）；
        //   2. 实测可能拿不到（build 早于子树布局，currentContext 为空或尺寸未定），
        //      此时绝不能当 0——把未知当「放得下」，正是 544 档溢出 6.8px 的成因。
        // 于是「安全宽说放得下」<=>「真实一定排得下」，判定与几何同源。
        double renderedWidth(GlobalKey key) {
          final RenderObject? box = key.currentContext?.findRenderObject();
          if (box is! RenderBox || !box.hasSize) return 0.0;
          return box.size.width;
        }

        // 左组：预算 leftWidth（含权限 chip / Plan chip）与已渲染宽的较大者。
        final double leftSafe = math.max(leftWidth, renderedWidth(_keys.tools));

        // 右组尾巴（发送）是固定项；右组已渲染宽 = 尾巴 + 思考 + 两个间距 + 模型，
        // 所以尾巴 = 已渲染宽 - 两项已渲染宽 - 它们各自前面的间距。量不到就按
        // 常量 _C.button 估。
        final double trailingRendered = renderedWidth(_keys.trailing);
        final double modelRendered = renderedWidth(_keys.model);
        final double reasoningRendered = renderedWidth(_keys.reasoning);
        final double trailingFixedSafe = trailingRendered > 0
            ? math.max(
                0.0,
                trailingRendered -
                    modelRendered -
                    reasoningRendered -
                    (modelRendered > 0 ? gap : 0) -
                    (reasoningRendered > 0 ? gap : 0),
              )
            : _C.button;

        double trailingSafe({
          required double reasoningWidth,
          required double modelWidth,
        }) {
          var w = trailingFixedSafe;
          if (modelWidth > 0) w += modelWidth + gap;
          if (reasoningWidth > 0) w += reasoningWidth + gap;
          return w;
        }

        // 一行放得下：左组安全宽 + 行内间距 + 右组安全宽 <= 可用宽。
        // 右组「不参与收缩」是原版 `.trailing { flex:none }` 的语义
        // （InputBar.module.css:313），所以整组按自然宽判定，放不下就退档。
        bool fits(double modelWidth, double reasoningWidth) =>
            leftSafe +
                gap +
                trailingSafe(
                  reasoningWidth: reasoningWidth,
                  modelWidth: modelWidth,
                ) <=
            available;

        // 退档三档：0 = 原貌；1 = 模型退纯图标（原版 `data-model-compact`，
        // InputBar.module.css:288-291）；2 = 思考也退纯图标；3 = 两个图标都
        // 放不下 -> 放弃思考 chip，优先保住发送按钮。
        var modelIconMode = modelCompact;
        var reasoningIconMode = false;
        // 思考 chip 是否渲染只取决于**可用宽**（原版窄到放不下才退档），
        // 不取决于档位数量：`_ReasoningTrigger` 自己按 choices.length<=1 隐藏，
        // 这里只按宽度决定要不要保留它。
        var showReasoning = true;

        // 各档的安全宽：模型/思考取「预算」与「已渲染」的较大者。
        final double modelFullSafe = math.max(modelFull, modelRendered);
        final double reasoningFullSafe = math.max(reasoningFull, reasoningRendered);
        // 退成纯图标时：图标 16 + 两处 4 + chevron 14 = 46（triggerChromeIconOnly）。
        final double modelIconSafe = modelsEmpty ? 0.0 : _C.triggerChromeIconOnly;
        const double reasoningIconSafe = _C.triggerChromeIconOnly;

        if (!fits(
          modelIconMode ? modelIconSafe : modelFullSafe,
          reasoningFullSafe,
        )) {
          // 退档 1：模型触发器只留图标。
          modelIconMode = true;
          if (!fits(modelIconSafe, reasoningFullSafe)) {
            // 退档 2：思考触发器也只留图标。
            reasoningIconMode = true;
            if (!fits(modelIconSafe, reasoningIconSafe)) {
              // 退档 3：两个图标都放不下，放弃思考 chip。
              showReasoning = false;
            }
          }
        }

        // 兜底：最后一档仍放不下就折行（见下面的 folded 分支）。判据与上面
        // 完全同源，只是把已选档位固定下来再问一次。
        final bool folded = !fits(
          modelIconMode ? modelIconSafe : modelFullSafe,
          showReasoning
              ? (reasoningIconMode ? reasoningIconSafe : reasoningFullSafe)
              : 0.0,
        );
        if (inert) {
          // 占位态只有两个控件：原版 `.tools` 只剩 `+`、`.standardControls`
          // 被 `hidden`、`.trailing` 里只剩发送按钮（InputBar.tsx:505-545）。
          // 与 `lock` 的渲染分支）。
          //
          // 与常规态用**同一个**结构：左组贴行首、右组贴行尾、中间 Spacer 吸收，
          // 不再走「两边各塞一个 SizedBox」的老写法——那只是把两组钉在两端，
          // 但没有任何逻辑上的左右组概念，后续想加控件就又回到摊平排布。
          return Padding(
            key: _keys.row,
            padding: _C.rowPadding,
            child: Row(
              children: <Widget>[
                Row(
                  key: _keys.tools,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[_AddButton(pal: pal, onTap: onAdd)],
                ),
                const Spacer(),
                Row(
                  key: _keys.trailing,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    _SendButton(
                      pal: pal,
                      canSend: canSend,
                      sending: sending,
                      onTap: onSend,
                    ),
                  ],
                ),
              ],
            ),
          );
        }
        // 左组（原版 `.tools`，InputBar.module.css:304-306）：`+` 与两个 mode chip，
        // 组内 gap 12（容器查询 ≤560 时降为 8，同文件 :324-330）。
        final Widget toolsGroup = Row(
          key: _keys.tools,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _AddButton(pal: pal, onTap: onAdd),
            if (!inert) ...[
              SizedBox(width: gap),
              _ModeChips(
                pal: pal,
                gap: gap,
                hideLabels: hideChipLabels,
                planActive: planActive,
                permission: permission,
                permissionRevision: permissionRevision,
                keepInputFocus: keepInputFocus,
              ),
            ],
          ],
        );

        // 右组（原版 `.trailing`，同文件 :312-321）：思考等级 + 模型触发器 + 发送，
        // 越靠右越重要。
        final Widget trailingGroup = Row(
          key: _keys.trailing,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (!inert) ...[
              if (showReasoning) ...[
                KeyedSubtree(
                  key: _keys.reasoning,
                  child: _ReasoningTrigger(
                    pal: pal,
                    keepInputFocus: keepInputFocus,
                    value: reasoning,
                    choices: choices,
                    iconOnly: reasoningIconMode,
                    capUnset: capUnset,
                    onChanged: onSelectReasoning,
                  ),
                ),
                SizedBox(width: gap),
              ],
              KeyedSubtree(
                key: _keys.model,
                child: _ModelTrigger(
                  pal: pal,
                  keepInputFocus: keepInputFocus,
                  models: models,
                  value: selectedModel,
                  compact: modelIconMode,
                  onChanged: onSelectModel,
                  modelsFailure: modelsFailure,
                  groupFailures: groupFailures,
                  onReloadModels: onReloadModels,
                  badgeLocale: badgeLocale,
                ),
              ),
              SizedBox(width: gap),
            ],
            _SendButton(
              pal: pal,
              canSend: canSend,
              sending: sending,
              running: running,
              onTap: onSend,
              onStop: onStop,
            ),
          ],
        );

        // 左右两组各自锚定，不共用一套两端对齐（原版依据）：
        //
        // - 原版 `.row` 是 `display:flex; flex-wrap:wrap;
        //   align-items:center; justify-content:space-between; gap:12px;
        //   padding:4px 8px 8px; container-type:inline-size`
        //   （packages/client/ui-conversation/src/client/skeleton/InputBar.module.css:273-286）；
        // - 原版 `.tools`（左：+ 与 `.modes`）与 `.trailing`（右：模型 + 发送）
        //   都是 `display:flex; align-items:center; min-width:0`，各自 gap 12
        //   （同文件 :293-310、`:312-321`）；
        // - 右组靠 `margin-left:auto` 贴右（同文件 :312-319 的注释：「on a single
        //   line space-between already pins it right」），而 `flex:none`（:313）
        //   让右组**不参与收缩**——空间不足时它整组折到下一行，而不是被压扁。
        //
        // 本仓早先用 `Wrap(alignment: spaceBetween)` 复现「两端对齐」，问题是
        // Wrap 的 run 会按子项**自然宽**算，再叠加一套 `fits()` 预算退档；
        // 预算与真实排版对不上时（实测少算 163），两组都停在各自自然宽、
        // 右边留一大片空地（1080 宽实测 x=85..745，右侧剩 335）。
        //
        // 改成 Row + Spacer 后：左组贴行首、右组贴行尾，中间剩余由 Spacer
        // 吸收，**不依赖任何估算**。右组仍按原版 `flex:none` 的语义
        // 不参与收缩（Expanded 会被 Text 的 Flexible 吃掉，所以右组只给
        // `mainAxisSize.min`，由降级判定保证它放得下）。
        //
        // 折行（原版 `.row` 是 `flex-wrap: wrap`，InputBar.module.css:273-275）：
        // 本仓不用 CSS 的自动折行，改用上面 `fits()` 的同一套判定预先降级
        // （模型退图标 → 思考退图标 → 最后才放弃思考 chip）。判定通过的那一档
        // 一定排得下，于是 Row 永远单行、右组永远贴右；判定与几何用的是同一份
        // 左组/右组宽度，不再另有一套折行分支，避免两种排版各算一套。
        //
        // 若日后要用自动折行（右组整体掉到第二行），必须同时给第二行补
        // `margin-left:auto` 的等价物（原版 :314-318），否则第二行会靠左。
        // 折行（原版 `.row` 是 `flex-wrap: wrap`，InputBar.module.css:273-275；
        // 空间不足时右组整组折到第二行，再靠 `.trailing` 的 `margin-left:auto`
        // 贴右，同文件 :314-318）。窄屏到最后一档仍放不下时走这里：第一行
        // 只有左组（贴左），第二行只有右组（`Align(centerRight)` 就是
        // margin-left:auto 的等价物）。
        if (folded) {
          return Padding(
            key: _keys.row,
            padding: _C.rowPadding,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Align(alignment: Alignment.centerLeft, child: toolsGroup),
                SizedBox(height: gap),
                Align(alignment: Alignment.centerRight, child: trailingGroup),
              ],
            ),
          );
        }
        return Padding(
          key: _keys.row,
          padding: _C.rowPadding,
          child: Row(
            children: <Widget>[
              // 左组：`+` 与 mode chip，贴行首（原版 `.tools`）。
              toolsGroup,
              // 中间剩余空间由 Spacer 吸收：不估算、不两端对齐。
              const Spacer(),
              // 右组：思考等级 + 模型触发器 + 发送，贴行尾（原版 `.trailing`
              // 的 `margin-left:auto`）。
              trailingGroup,
            ],
          ),
        );
      },
      ),
    );
  }
}

/// `+`：32×32 胶囊，底色 selector，图标 14（medium 档，1.3px 描边）。
///
/// 禁用态 opacity 0.5（原版 `.add:disabled`）。
class _AddButton extends StatelessWidget {
  const _AddButton({required this.pal, this.onTap});

  final DshPalette pal;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      scale: 0.9,
      enableHaptic: false,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: _C.button,
          height: _C.button,
          decoration: BoxDecoration(
            color: pal.selector,
            // 原版 `border-radius: 999px` + `corner-shape: round`。
            borderRadius: BorderRadius.circular(_C.pillRadius),
          ),
          child: Center(
            child: DshIcon(
              path: DshIcons.plus,
              viewBox: DshIcons.plusVb,
              size: _C.iconPlus,
              color: pal.labelPrimary,
              // 原版用 medium 档：笔画 1.3 而非 1.25。
              strokeWidth: 1.3,
            ),
          ),
        ),
      ),
    );
  }
}

/// `.modes`：权限 chip（Read-only）+ Plan chip。
///
/// 两者**不是同一变体**：
/// - 权限 chip：透明底、secondary 字、hover 才有底色、w500、左 12 右 4；
/// - Plan chip：常驻 tertiary 底色 + business 主色字、hover 是 6% 叠色、w500、左右 8。
class _ModeChips extends StatelessWidget {
  const _ModeChips({
    required this.pal,
    required this.gap,
    required this.hideLabels,
    required this.planActive,
    this.permission,
    this.permissionRevision = 0,
    this.keepInputFocus = true,
  });

  final DshPalette pal;
  final double gap;

  /// 按钮行 ≤460 时，带图标的 chip 只留图标（原版 container query）。
  final bool hideLabels;

  /// plan 模式是否开启；关闭时 Plan chip 不渲染（原版行为）。
  final bool planActive;

  /// 权限读写口；null 时不渲染权限 chip。
  final PermissionAccess? permission;

  /// 权限快照是否已经到位（chip 此刻是否真的会画出来）。
  ///
  /// 权限刷新信号（见 [ComposerControls.permissionRevision]）。
  final int permissionRevision;

  /// 点 chip 是否保持输入框焦点（见 [ComposerControls.keepInputFocus]）。
  final bool keepInputFocus;

  @override
  Widget build(BuildContext context) {
    final PermissionAccess? access = permission;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 没有读写口就不画 chip：原版 `PermissionSelect.tsx:95`
        // （`if (selection === undefined || catalog === null) return null`）
        // 同样在「读不到内核当前值」时整颗 chip 不渲染，而不是画一个默认值。
        if (access != null)
          _PermissionChip(
            pal: pal,
            hideLabel: hideLabels,
            access: access,
            revision: permissionRevision,
            keepInputFocus: keepInputFocus,
          ),
        // Plan chip **仅当 plan 生效时渲染**（原版 `PlanModeControl.tsx:32-34`），
        // 不是常驻控件。参考截图里 + 右边只有权限与模型两个 chip，没有 Plan。
        if (planActive) ...[SizedBox(width: gap), _PlanChip(pal: pal)],
      ],
    );
  }
}

/// 权限 chip：max-width 220、高 28、`padding: 0 4px 0 12px`、gap 4。
///
/// 图标 16、chevron 14。窄容器（≤460）时有图标则隐藏文字
/// （`PermissionSelect.module.css:1-7,94-98`）。
///
/// 读数与写入都走 [PermissionAccess]（服务端 settings），不再持有本地
/// `_current` 字符串：旧版点选只 `setState` 不发 RPC，界面显示「只读」而
/// 内核照样可写 —— 界面在谎报安全等级。
class _PermissionChip extends StatefulWidget {
  const _PermissionChip({
    required this.pal,
    required this.hideLabel,
    required this.access,
    required this.revision,
    this.keepInputFocus = true,
  });

  final DshPalette pal;

  /// 由外层按钮行宽度决定（原版 container query）。
  final bool hideLabel;

  /// 服务端读写口（`settings.permission.mode`）。
  final PermissionAccess access;

  /// 外部刷新信号：变化时重读服务端。
  final int revision;

  /// 点 chip 是否保持输入框焦点（见 [ComposerControls.keepInputFocus]）。
  final bool keepInputFocus;

  @override
  State<_PermissionChip> createState() => _PermissionChipState();
}

class _PermissionChipState extends State<_PermissionChip>
    with WidgetsBindingObserver {
  /// 服务端快照；null 表示还没读到（此时照原版
  /// `PermissionSelect.tsx:95` 整颗 chip 不渲染）。
  PermissionSnapshot? _snapshot;

  /// 慢轮询周期。
  ///
  /// 原版当前值来自会话投影，别处改了会主动推帧（`permission-presets/src/client/
  /// index.ts:177-184` 按 sessionId 注入），所以它不需要轮询。本内核没有这条
  /// 推送，宿主也可能没在改权限时通知控件行（改设置的入口分散在设置页与
  /// `/权限` 命令两处），退而求其次在这里慢轮询：代价是每 10 秒一次
  /// `settings/describe`（读一个本地很小的设置对象），收益是界面显示的
  /// 安全等级最多旧 10 秒，而不会一直停在进入页面时的旧值上。
  static const Duration _pollInterval = Duration(seconds: 10);

  /// 轮询定时器；[dispose] 里取消。
  Timer? _poll;

  /// 一次读取是否在途（单飞，避免轮询与点击叠加出并发 describe）。
  bool _loading = false;

  /// 读在途期间又来了新的读取请求（换读写口 / 轮询 / 点按）：等这次结束再补一次。
  ///
  /// 没有它，`didUpdateWidget` 里清空快照后发起的读取会被在途的旧读取吞掉，
  /// chip 就一直停在「没有快照」＝不渲染的状态，直到下一次轮询。
  bool _reloadQueued = false;

  /// 一次保存是否在途（原版 `busy = pick !== null || confirmation !== null`，
  /// 期间触发器 disabled，见 `PermissionSelect.tsx:103,180`）。
  bool _saving = false;

  /// 在读/在写时的错误文本；null 表示无错误。
  String? _error;

  DshPalette get pal => widget.pal;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
    _poll = Timer.periodic(_pollInterval, (_) {
      // 后台不轮询：省电，且回前台时下面 didChangeAppLifecycleState 会补一次。
      if (!mounted) return;
      final AppLifecycleState? state = WidgetsBinding.instance.lifecycleState;
      if (state != null && state != AppLifecycleState.resumed) return;
      unawaited(_load());
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回前台立刻重读一次：用户可能在后台期间（或别的 App 里）改过设置。
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  @override
  void didUpdateWidget(_PermissionChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换了读写口（换会话/重连）或调用方显式要求刷新（revision 变化）就重读一次：
    // 原版当前值来自会话投影，换会话必然重订阅（PermissionSelect.tsx:87-93 同理）。
    //
    // r8：这里**不再清空 `_snapshot`**。旧写法先置 null 再读，读一次要一个 RPC
    // 往返；期间 chip 按原版 `PermissionSelect.tsx:95` 不渲染 —— 流式输出期间
    // 控件行每帧重建，只要判等失效就会表现为「权限按钮闪烁」。现在保留旧快照
    // 直到新值到达（`_load` 成功时原地替换），界面不再有空窗期。
    if (oldWidget.access != widget.access ||
        oldWidget.revision != widget.revision) {
      _error = null;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    if (_loading) {
      _reloadQueued = true;
      return;
    }
    _loading = true;
    try {
      final PermissionSnapshot snapshot = await widget.access.load();
      if (!mounted) return;
      // 值没变就不 setState：轮询 10 秒一次、每次都重建整颗 chip 是白费。
      final PermissionSnapshot? old = _snapshot;
      if (old != null &&
          old.current == snapshot.current &&
          old.writable == snapshot.writable &&
          _error == null) {
        return;
      }
      setState(() {
        _snapshot = snapshot;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      // 读不到就保持「没有快照」：不画 chip，不假装某个档位。
      setState(() => _error = '$e');
    } finally {
      _loading = false;
      if (_reloadQueued) {
        _reloadQueued = false;
        if (mounted) unawaited(_load());
      }
    }
  }

  /// 提交一个档位。写成功后**重新读回**，界面只认服务端返回值。
  Future<void> _submit(String mode, {bool confirmed = false}) async {
    if (_saving) return;
    final PermissionSnapshot? before = _snapshot;
    if (before == null) return;
    // 同值不提交（原版 `PermissionSelect.tsx:132` `if (id === selection.currentValue) return`）。
    //
    // 但**不能静默吞掉**：用户点「完全权限」而当前已经是这一档时，原实现直接
    // return，界面上什么都不发生 —— 用户看到的就是「完全权限打不开」
    // （1.9.41 复现：saved=[] 且不弹确认框）。同值也给一句明确回执。
    if (mode == before.current) {
      final String label = _labelOf(before, mode) ?? mode;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('当前已经是「$label」，无需切换')),
      );
      return;
    }
    // 高危档位先过风险确认（原版 `:133-137`：FULL_ACCESS / AUTO_REVIEW 才进
    // `RiskConfirmation`，其余直接 submit）。本内核没有 auto 档，只有 full access。
    if (mode == _fullAccessMode && !confirmed) {
      final bool acknowledged = await _confirmFullAccess();
      if (!acknowledged || !mounted) return;
    }
    setState(() => _saving = true);
    try {
      final PermissionSnapshot after = await widget.access.save(mode);
      if (!mounted) return;
      setState(() {
        _snapshot = after;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
      // 失败不回滚显示值：界面继续显示服务端上一次的真实值（即 before），
      // 并提示错误 —— 原版失败也是 `setPick(null)` 后回到投影值。
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('切换权限失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 完全权限的二次确认（原版 `RiskConfirmation`，见
  /// `ui-primitives/src/RiskConfirmation.tsx:43-78`：勾选「我已了解风险」后
  /// 主按钮才可用）。文案逐字取 `permission-presets/src/client/locales.ts:48-52`
  /// 的 `accessZh`（当前会话选择器那一套）。
  Future<bool> _confirmFullAccess() async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => _RiskConfirmationDialog(
        pal: pal,
        title: '确认启用完全权限？',
        description: '启用完全权限后，智能体将减少确认步骤，并且可以直接执行更多操作，'
            '包括敏感操作、文件修改或外部命令。仅建议在你信任当前任务时使用。',
        acknowledgeLabel: '我已了解风险，并愿意继续',
        cancelLabel: '取消',
        confirmLabel: '启用完全权限',
      ),
    );
    return ok == true;
  }

  @override
  Widget build(BuildContext context) {
    final PermissionSnapshot? snapshot = _snapshot;
    // 原版 `PermissionSelect.tsx:95`：读不到就整颗不渲染。
    if (snapshot == null) return const SizedBox.shrink();
    final String currentLabel =
        _labelOf(snapshot, snapshot.current) ?? snapshot.current;
    final bool enabled = snapshot.writable && !_saving;
    final Widget chip = Semantics(
      button: true,
      // 原版触发器带 `aria-label = mode({name})`（PermissionSelect.tsx:178）。
      label: '访问模式，当前：$currentLabel',
      // 按下就顺手重读一次：原版芯片跟着会话投影实时变，本版没有那条帧，
      // 至少保证「展开菜单之前」看到的是服务端当前值。
      // Listener 不参与手势竞争，MenuAnchor 的点击照常生效。
      child: Listener(
        onPointerDown: (_) => unawaited(_load()),
        child: Opacity(
          // 原版禁用只换字色（`.trigger:disabled { color: label-dimmed }`），
          // 这里用 0.5 透明度做等价降权。
          opacity: enabled ? 1 : 0.5,
          child: _chipBody(widget.hideLabel, currentLabel),
        ),
      ),
    );
    // 禁用（只读后端 / 保存中）时不给锚点：原版触发器此时 `disabled`，
    // 点开菜单也没意义（菜单里每一项都会是 no-op）。
    if (!enabled) return chip;
    // 原版 PermissionSelect.tsx:166-192 的 <Menu> 不带宽度属性，用 Menu 默认
    // （144 ~ 360、限高按视口）；这里同样不覆写，交给 [DshMenuAnchor] 的默认值。
    return DshMenuAnchor(
      pal: pal,
      // 打开菜单时不要让触发按钮抢焦点（见 [ComposerControls.keepInputFocus]）。
      keepTriggerFocus: widget.keepInputFocus,
      items: <DshMenuEntry>[
        for (final PermissionOption option in snapshot.options)
          DshMenuEntry(
            label: option.label,
            // 选中态按机器值比较，不按文案（原版 `selectedId={currentValue}`，
            // `PermissionSelect.tsx:169`）。
            selected: option.value == snapshot.current,
            onTap: () => _submit(option.value),
          ),
      ],
      child: chip,
    );
  }

  static String? _labelOf(PermissionSnapshot snapshot, String value) {
    for (final PermissionOption option in snapshot.options) {
      if (option.value == value) return option.label;
    }
    return null;
  }

  /// 胶囊本体：图标 16 + 标签 + chevron 14，尺寸见外层约束。
  Widget _chipBody(bool hideLabel, String label) {
    return Container(
      height: _C.chipHeight,
      constraints: const BoxConstraints(maxWidth: 220),
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DshIcon(
            // 原版这个位置是「只读」图标，几何用 check 近似；
            // 严格起见用 check（勾）而不是自造图形。
            path: DshIcons.check,
            viewBox: DshIcons.checkVb,
            size: 16,
            color: _error == null ? pal.labelSecondary : DshColors.error,
          ),
          const SizedBox(width: 4),
          if (!hideLabel)
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: _C.chipFont,
                  height: _C.chipLine / _C.chipFont,
                  fontWeight: FontWeight.w500,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          const SizedBox(width: 4),
          DshIcon(
            path: DshIcons.chevronDown,
            viewBox: DshIcons.chevronDownVb,
            size: _C.iconChevron,
            color: pal.labelCaption,
          ),
        ],
      ),
    );
  }
}

/// 风险确认对话框：勾选「我已了解风险」之前，主按钮不可用。
///
/// 逐条照原版 `ui-primitives/src/RiskConfirmation.tsx:43-78` 的组成与
/// `RiskConfirmation.module.css` 的度量：
/// - 卡片宽 `min(440px, 100%)`（css:1-5）、圆角 `--dsw-radius-panel`（Modal.module.css:44）；
/// - 标题 16/24 w500（Modal.module.css:78-84），头部内边距 `22px 24px 12px`（:70-76）；
/// - 描述 14/22、secondary 字色（RiskConfirmation.module.css:19-24）；
/// - 勾选框 `margin-top: 16px`、14×14、与文案 gap 6、文案 14/20 secondary
///   （RiskConfirmation.module.css:26-44）；
/// - 底部两个按钮右对齐、gap 8（Modal.module.css:145-151）；取消 `min-width: 72px`
///   （outline），确认 `min-width: 136px`（primary）（RiskConfirmation.module.css:46-53），
///   高度 36 / 圆角 `--dsw-radius-md` / 字号 14（Button.module.css:9-15,23-25）。
///
/// 原版确认按钮的禁用条件是 `disabled || !acknowledged`（RiskConfirmation.tsx:60），
/// 即不勾选就点不动 —— 这里用同样的判据。
class _RiskConfirmationDialog extends StatefulWidget {
  const _RiskConfirmationDialog({
    required this.pal,
    required this.title,
    required this.description,
    required this.acknowledgeLabel,
    required this.cancelLabel,
    required this.confirmLabel,
  });

  final DshPalette pal;
  final String title;
  final String description;
  final String acknowledgeLabel;
  final String cancelLabel;
  final String confirmLabel;

  @override
  State<_RiskConfirmationDialog> createState() => _RiskConfirmationDialogState();
}

class _RiskConfirmationDialogState extends State<_RiskConfirmationDialog> {
  /// 原版由调用方持有 `acknowledged`（PermissionSelect.tsx:85），这里同理。
  bool _acknowledged = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return Dialog(
      backgroundColor: pal.bgLayer2,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.panel),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 头部：标题 16/24 w500。
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 12),
              child: Text(
                widget.title,
                style: TextStyle(
                  fontSize: 16,
                  height: 24 / 16,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            // 描述 14/22 secondary。
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                widget.description,
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelSecondary,
                ),
              ),
            ),
            // 勾选行：14×14 勾选框 + 文案，margin-top 16。
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
              child: GestureDetector(
                onTap: () => setState(() => _acknowledged = !_acknowledged),
                behavior: HitTestBehavior.opaque,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      // 原版 `.acknowledgement > :first-child { margin-top: 3px }`。
                      padding: const EdgeInsets.only(top: 3),
                      child: Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          color: _acknowledged
                              ? pal.buttonInfoFill
                              : pal.bgLayer2,
                          border: Border.all(
                            color: _acknowledged
                                ? pal.buttonInfoFill
                                : pal.borderL4,
                            width: 0.5,
                          ),
                          borderRadius: BorderRadius.circular(DshRadius.xs),
                        ),
                        child: _acknowledged
                            ? DshIcon(
                                path: DshIcons.check,
                                viewBox: DshIcons.checkVb,
                                size: 12,
                                color: pal.labelOnColor,
                              )
                            : null,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        widget.acknowledgeLabel,
                        style: TextStyle(
                          fontSize: 14,
                          height: 20 / 14,
                          fontWeight: FontWeight.w400,
                          color: pal.labelSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            // 底部：取消（outline）+ 确认（primary，未勾选时禁用）。
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  _DialogButton(
                    pal: pal,
                    label: widget.cancelLabel,
                    minWidth: 72,
                    filled: false,
                    onTap: () => Navigator.of(context).pop(false),
                  ),
                  const SizedBox(width: 8),
                  _DialogButton(
                    pal: pal,
                    label: widget.confirmLabel,
                    minWidth: 136,
                    filled: true,
                    // `disabled || !acknowledged`（RiskConfirmation.tsx:60）。
                    onTap: _acknowledged
                        ? () => Navigator.of(context).pop(true)
                        : null,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// 对话框里的一个按钮：高 36、圆角 12、字号 14（Button.module.css:9-15,23-25）。
class _DialogButton extends StatelessWidget {
  const _DialogButton({
    required this.pal,
    required this.label,
    required this.minWidth,
    required this.filled,
    this.onTap,
  });

  final DshPalette pal;
  final String label;
  final double minWidth;

  /// true = primary（实底 + on-color 字）；false = outline（透明底 + 描边）。
  final bool filled;

  /// null 表示禁用（原版 `:disabled { opacity: .4; cursor: not-allowed }`）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 36,
          constraints: BoxConstraints(minWidth: minWidth),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: filled ? pal.buttonInfoFill : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
            // outline 变体：`box-shadow: inset 0 0 0 .5px border-l3`。
            border: filled
                ? null
                : Border.all(color: pal.borderL3, width: 0.5),
          ),
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: filled ? pal.labelOnColor : pal.labelPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Plan chip：高 28、`padding: 0 8px`、gap 4、min-width 34；
/// 常驻 tertiary 底色 + business 主色字，图标 14。
class _PlanChip extends StatelessWidget {
  const _PlanChip({required this.pal});

  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: _C.chipHeight,
      constraints: const BoxConstraints(minWidth: 34),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        // `.chip`：常驻 business-tertiary 底色。
        color: pal.businessTertiary,
        borderRadius: BorderRadius.circular(_C.chipRadius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DshIcon(
            // 原版 Plan chip 用 `IconPlanOutlineRegular`，14px。
            path: DshIcons.planIcon,
            viewBox: DshIcons.planIconVb,
            size: 14,
            color: pal.businessPrimary,
          ),
          // 注意：Plan chip **没有** 460px 的隐藏规则（原版 PlanModeControl.module.css
          // 里不存在 @container），文字始终显示。只有权限 chip 会隐。
          const SizedBox(width: 4),
          Text(
            'Plan',
            style: TextStyle(
              fontSize: _C.chipFont,
              height: _C.chipLine / _C.chipFont,
              fontWeight: FontWeight.w500,
              color: pal.businessPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

/// badge 译文的语言代码。
///
/// 原版 `resolveText` 用的是 **Host 侧界面语言**（`ctx.locale` 的活动
/// locale），而那个语言的来源是设置项 `language.locale`
/// （内核 `settings/endpoints.cc:310-318` 的 union zh/en/ja/es/fr/de/ru/pt，
/// 默认 zh），**不是**运行平台的操作系统语言。
///
/// 所以这里不能拿 `Localizations.maybeLocaleOf(context)`：那读的是设备语言，
/// 与 App 内选择的语言是两件事（设置页「语言」改的是前者）。
///
/// 本仓界面文案目前是中文写死的，与 `language.locale` 的缺省 zh 一致；
/// 宿主若把已读到的 `language.locale` 传进 [ModelSelectMenu.locale]，
/// badge 就会跟着 App 内语言走（与原版一致）。空串 = 用缺省 zh。
String _badgeLocale(String configured) =>
    configured.isEmpty ? 'zh' : configured;

/// 菜单面板外壳（外观同 menu.dart 的 DshMenuPanel，**不含滚动视图**）。
///
/// 为什么不用 [DshMenuPanel]：它内含 SingleChildScrollView，
/// MenuAnchor 自带一个 SingleChildScrollView + Scrollbar 且会挂到
/// PrimaryScrollController，两者叠加时真机断言「多于一个 ScrollPosition」
/// （同 creation_recommendations.dart:1216-1222、plugin_market_page.dart:3239-3243 的结论）。
/// 模型菜单要**滚动的是列表部分**（搜索框与失败条必须常驻），
/// 所以滚动由菜单内容自己管。
class _ModelMenuPanel extends StatelessWidget {
  const _ModelMenuPanel({required this.pal, required this.child});

  final DshPalette pal;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final double vw = MediaQuery.sizeOf(context).width;
    final double vh = MediaQuery.sizeOf(context).height;
    // 原版 `min(420px, calc(100vw - 24px))` / `min(240px, calc(100vw - 24px))`
    // / `max-height: min(360px, calc(100dvh - 96px))`（ModelSelect.module.css:112-114）。
    final double maxWidth = 420 < vw - 24 ? 420 : vw - 24;
    final double minWidth = 240 < vw - 24 ? 240 : vw - 24;
    final double maxHeight = math.min(360, vh - 96);
    return Container(
      constraints: BoxConstraints(
        minWidth: minWidth,
        maxWidth: maxWidth,
        maxHeight: maxHeight < 80 ? 80 : maxHeight,
      ),
      padding: DshMenuStyle.panelPadding,
      decoration: BoxDecoration(
        color: pal.menuSurface,
        borderRadius: BorderRadius.circular(DshMenuStyle.radius),
        boxShadow: <BoxShadow>[
          BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
          const BoxShadow(
            color: Color(0x0A000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
          const BoxShadow(color: Color(0x0D000000), blurRadius: 20),
        ],
      ),
      // 只有内容超长才滚：`maxHeight` 已经把面板卡在原版的 360 以内。
      //
      // `primary: false` 是**必须**的：MenuAnchor 自带一个 SingleChildScrollView
      // 且挂在 PrimaryScrollController 上（menu_anchor.dart:3712-3727），
      // 这里若也默认 primary:true 就会「PrimaryScrollController is attached
      // to more than one ScrollPosition」，真机直接断言失败（实测已复现）。
      child: SingleChildScrollView(primary: false, child: child),
    );
  }
}

/// 悬浮行：hover 时加 interactive-bg-hover（原版 `.option:focus-visible,
/// .optionActive:not(:disabled)` 与 `.cell:hover`，`ModelSelect.module.css:265-268`、`:364-368`）。
class _ModelHoverRow extends StatefulWidget {
  const _ModelHoverRow({
    required this.pal,
    required this.child,
    required this.onTap,
  });

  final DshPalette pal;
  final Widget child;
  final VoidCallback onTap;

  @override
  State<_ModelHoverRow> createState() => _ModelHoverRowState();
}

class _ModelHoverRowState extends State<_ModelHoverRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          constraints: const BoxConstraints(minHeight: DshMenuStyle.rowMinHeight),
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          decoration: BoxDecoration(
            color: _hover ? widget.pal.interactiveHover : Colors.transparent,
            borderRadius: BorderRadius.circular(DshMenuStyle.rowRadius),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 原版 `error.action`：「模型操作失败：{message}」（`locales.ts:27`）。
///
/// 供宿主把 `session/modelCatalog` 整次加载失败翻成原版那一句。
/// 文案逐字取自原版 zh 字典，不做改写。
String modelOperationFailureText(String message) => '模型操作失败：$message';

/// 原版 `warning.groupLoad`：「{name} 加载失败：{message}」（`ui-model-selection/src/client/locales.ts:30`）。
///
/// 供宿主把「某个 provider 分组加载失败」翻成原版那一句（整次失败用
/// [modelOperationFailureText]）。
String modelGroupLoadFailureText({
  required String name,
  required String message,
}) =>
    '$name 加载失败：$message';

/// 原版 `retry`：「重试」（`dsh-client-locale/src/locales/zh.ts:18`）。
const String modelRetryLabel = '重试';

/// 原版 `trigger.fallback`：「请选择模型」（`ui-model-selection/src/client/locales.ts:17`）。
const String modelTriggerFallbackLabel = '请选择模型';

/// 原版 `search.placeholder`：「搜索模型…」（`locales.ts:31`）。
const String modelSearchPlaceholder = '搜索模型…';

/// 原版 `search.clear`：「清除搜索」（`locales.ts:32`）。
const String modelSearchClearLabel = '清除搜索';

/// 原版 `search.empty`：「没有匹配的模型。」（`locales.ts:33`）。
const String modelSearchEmptyLabel = '没有匹配的模型。';

/// 原版 `empty.models`：「暂无可用模型」（`locales.ts:34`）。
const String modelCatalogEmptyLabel = '暂无可用模型';

/// 模型行的显示文案（原版 `renderModelLabel`，`ModelSelect.tsx:470-482`）。
///
/// 原版三种 placement 的差异只在 badge 的**位置**：
/// - `trigger`：badge 在前、名字在后（`:418`）；
/// - `menu` / `option`：名字在前、badge 在后（`:420`）。
/// 无 badge 时全都退化成纯名字（`:416` 的 `model.badge === undefined ? model.name : …`）。
///
/// badge 用 `Tag` 画（原版 `:418` / `:420` 的 `<Tag tone={model.badge.tone}>`），
/// 度量逐条取本仓已有的 `DshTag`（`plugin_market_page.dart:1500-1555`，
/// 圆角 999 / padding 1×8 / 字号 11 / 行高 17 / w500）。
class ModelLabel extends StatelessWidget {
  const ModelLabel({
    super.key,
    required this.pal,
    required this.model,
    this.placement = ModelLabelPlacement.option,
    this.locale = 'zh',
  });

  final DshPalette pal;
  final ModelOption model;
  final ModelLabelPlacement placement;

  /// 当前界面语言（原版 `resolveText` 按它取字典译文）。
  final String locale;

  @override
  Widget build(BuildContext context) {
    final ModelBadge? badge = model.badge;
    // 有 badge 但解析不出文案（词条缺 en / 空串）：按原版「不显示 badge」处理，
    // 而不是画一个空胶囊。
    final String badgeText = badge?.resolveText(locale: locale) ?? '';
    final Widget name = Flexible(
      child: Text(
        model.name,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: _C.chipFont,
          height: _C.chipLine / _C.chipFont,
          fontWeight: FontWeight.w400,
          color: pal.labelSecondary,
        ),
      ),
    );
    if (badge == null || badgeText.isEmpty) return name;
    final Widget tag = DshTag(label: badgeText, tone: dshTagToneOf(badge.tone));
    // `badgedName`：inline-flex + gap 4 + 整体不换行（`ModelSelect.module.css:308-321`）。
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: placement == ModelLabelPlacement.trigger
          ? <Widget>[tag, const SizedBox(width: 4), name]
          : <Widget>[name, const SizedBox(width: 4), tag],
    );
  }
}

/// badge 的三种放置位（原版 `ModelLabelOwner['placement']`，`slots.ts:14-15`）。
enum ModelLabelPlacement { trigger, menu, option }

/// 原版 `LlmModelBadgeTone` → 本仓 `DshTagTone`（`plugin_market_page.dart:1496`）。
///
/// 四个 tone 一一对应，不加也不减：`types.ts:354-358` 只定义了这四个。
DshTagTone dshTagToneOf(String tone) {
  switch (tone) {
    case 'info':
      return DshTagTone.info;
    case 'success':
      return DshTagTone.success;
    case 'warning':
      return DshTagTone.warning;
    default:
      // `neutral` 与任何未知值都取中性（`listing.ts:167-168`）。
      return DshTagTone.neutral;
  }
}

/// 模型下拉菜单：逐条照原版 `ModelSelect.tsx` 的模型面板。
///
/// 与原版对齐的部分（每条都指到源码）：
/// - **搜索框只在 >4 条时出现**（`cmp1` = `ModelSelect.tsx:135`
///   `showSearch = choices.length > 4`），占位文案 `search.placeholder`
///   = 「搜索模型…」（`locales.ts:31`）；有查询时右侧出现清除按钮，
///   aria-label = `search.clear` = 「清除搜索」（`:32`）；
/// - **过滤 = 大小写不敏感的有序子序列匹配 + 排序**（`:116-118` 的
///   `rankByName`）：先按「是不是前缀命中」、再按对齐分数、最后按目录顺序；
/// - **无匹配提示**：有目录但筛没了说的是 `search.empty`「没有匹配的模型。」
///   （`:33`），目录本身就是空的说 `empty.models`「暂无可用模型」（`:34`）
///   —— 两者不可互换（原版就是 `choices.length === 0 ? … : …`）；
/// - **清除查询恢复整个列表**（`ModelSelect.tsx:204-208` 的 `showSearch` 同步）。
///
/// 手机上为什么必需（原版自己的证据）：`ModelSelect.module.css:231-235`
/// 给搜索输入框单独写了 `@media (pointer: coarse) { font-size: 16px }`，
/// 即原版把搜索框当成触屏也要用的控件。
///
/// 未搬过来的部分（本仓没有对应能力，写在报告里）：原版 root 级的两行
/// 「模型 / 推理等级」单元格与 effort 二级列表（`:489-514`、`:619-654`）——
/// 推理等级在本仓是输入卡上**独立的** chip（`_ReasoningTrigger`），
/// 不是模型菜单的子页，所以模型面板直接给模型列表。
class ModelSelectMenu extends StatefulWidget {
  const ModelSelectMenu({
    super.key,
    required this.pal,
    this.keepTriggerFocus = true,
    required this.models,
    required this.value,
    required this.currentLabel,
    required this.compact,
    this.onChanged,
    this.failureText,
    this.groupFailures = const <String>[],
    this.onRetry,
    this.locale = '',
  });

  final DshPalette pal;

  /// 打开菜单时不给触发按钮发 requestFocus（见 [DshMenuAnchor.keepTriggerFocus]）。
  final bool keepTriggerFocus;
  final List<ModelOption> models;
  final String? value;

  /// 目录加载失败时的错误条文案；null = 没有失败。
  ///
  /// 逐字对应原版两条（`ModelSelect.tsx:618-622` 与 `:624-629`）：
  /// - 整次加载失败：`error.action`「模型操作失败：{message}」（`locales.ts:27`）
  /// - 某个 provider 分组失败：`warning.groupLoad`「{name} 加载失败：{message}」
  ///   （`:30`），右侧按钮文案 `retry`「重试」（`:18` / `dsh-client-locale/src/locales/zh.ts:18`）。
  final String? failureText;

  /// 逐 provider 的分组失败文案，一行一条（原版 `ModelSelect.tsx:624-629`）。
  ///
  /// 画在整次失败带之后、分组列表之前，每行右端同样给「重试」；行容器取原版
  /// `.warning` 的底色 `bg-module-platform` 与墨色 `state-warn-label`
  /// （`ModelSelect.module.css:144-158` 的 `.error, .warning` 与 `:159-162` 的 `.warning`）。
  final List<String> groupFailures;

  /// 「重试」回调；null 表示本宿主没有重拉目录的入口（此时不画重试按钮）。
  final VoidCallback? onRetry;

  /// App 内界面语言（`language.locale`，内核 `settings/endpoints.cc:310-318`）。
  ///
  /// 只用于 badge 译文（原版 `resolveText` 的语言来源就是它，不是设备语言）。
  /// 空串 = 缺省 zh（内核同一字段的默认值）。
  final String locale;

  /// 触发器上的文案（无 badge 的老路径直接给字符串，带 badge 时由
  /// [ModelLabel] 重画）。
  final String currentLabel;
  final bool compact;
  final ValueChanged<ModelOption>? onChanged;

  @override
  State<ModelSelectMenu> createState() => _ModelSelectMenuState();
}

class _ModelSelectMenuState extends State<ModelSelectMenu> {
  final MenuController _controller = MenuController();
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  /// 原版 showSearch（ModelSelect.tsx:135）：choices.length > 4。
  bool get _showSearch => widget.models.length > 4;

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// 原版 rankByName（ModelSelect.tsx:136-141 在 groups 上按
  /// showSearch ? query.trim() : '' 过滤）：大小写不敏感的**有序子序列**匹配，
  /// 排序三段 —— 前缀命中优先 → 对齐分数高优先 → 目录顺序稳定。
  /// 空查询 / 不显示搜索时原样返回整个列表。
  List<ModelOption> get _filtered {
    final String raw = _search.text.trim();
    if (raw.isEmpty || !_showSearch) return widget.models;
    final String query = raw.toLowerCase();
    final List<(ModelOption, bool, int, int)> ranked = <(ModelOption, bool, int, int)>[];
    for (int i = 0; i < widget.models.length; i++) {
      final ModelOption m = widget.models[i];
      // 原版对**每一项的 name 与 label 都试着匹配**，取最高分
      // （`rankByName`：`const l = n.label === undefined ? [n.name] : [n.name, n.label]`，
      // 然后 `d = max(d, v)`）；前缀判据是「任一候选以查询开头」。
      final String modelName = m.name.toLowerCase();
      final String modelLabel = m.label.toLowerCase();
      final List<String> candidates = <String>[modelName];
      if (modelLabel != modelName) candidates.add(modelLabel);
      int? best;
      bool prefix = false;
      for (final String candidate in candidates) {
        final int? score = _subsequenceScore(candidate, query);
        if (score == null) continue;
        if (candidate.startsWith(query)) prefix = true;
        if (best == null || score > best) best = score;
      }
      if (best == null) continue;
      ranked.add((m, prefix, best, i));
    }
    ranked.sort((a, b) {
      if (a.$2 != b.$2) return a.$2 ? -1 : 1;
      if (a.$3 != b.$3) return b.$3 - a.$3;
      return a.$4 - b.$4;
    });
    return <ModelOption>[for (final r in ranked) r.$1];
  }

  /// 有序子序列打分；匹配不上返回 null。
  ///
  /// **逐条复刻原版** `rankByName` 的打分核（ui-primitives，由
  /// `ModelSelect.tsx:136-141` 的 `rankByName(group.models, query)` 消费；
  /// 该核的实现在本机前端产物
  /// `@deepseek-ai/dsh-web-frontend/dist/assets/index-*.js` 里的
  /// `dB(e,t)` + `E7(e,t)`，是压缩后的同一份代码）：
  ///
  /// - 词边界加分 `E7`：`t===0 || text[t-1]=='-' || text[t-1]=='_' ? 8 : 0`；
  /// - 首字符命中：`1 + E7 - index`（越靠前越好，减掉下标）；
  /// - 相邻命中：`prev + 1 + E7 + 4`（连续 +4）；
  /// - 跳位命中：`max(prevPrev + 1 + E7 + 1 - index, ...)`（跳得越远扣得越多）；
  /// - 中间那项 `max(jump + index - 2)` 是「隔一个也要扣分」的项。
  ///
  /// 用 `-inf` 表示不可达（原版用 `Number.NEGATIVE_INFINITY`）。
  static int? _subsequenceScore(String text, String query) {
    // 原版：query 比 text 长直接不可匹配。
    if (query.length > text.length) return null;
    const int negInf = -(1 << 30);
    List<int> row = List<int>.filled(text.length, negInf);
    for (int i = 0; i < text.length; i++) {
      if (text[i] == query[0]) row[i] = 1 + _boundaryBonus(text, i) - i;
    }
    for (int qi = 1; qi < query.length; qi++) {
      final List<int> next = List<int>.filled(text.length, negInf);
      int twoBack = negInf;
      int oneBack = negInf;
      int bestJump = negInf;
      for (int i = 0; i < row.length; i++) {
        final int value = row[i];
        if (oneBack != negInf) {
          final int jump = oneBack + i - 2;
          if (jump > bestJump) bestJump = jump;
        }
        if (text[i] == query[qi]) {
          final int gain = 1 + _boundaryBonus(text, i);
          int score = negInf;
          if (twoBack != negInf) score = twoBack + gain + 4;
          if (bestJump != negInf) {
            final int candidate = bestJump + gain + 1 - i;
            if (candidate > score) score = candidate;
          }
          next[i] = score;
        }
        twoBack = oneBack;
        oneBack = value;
      }
      row = next;
    }
    int best = negInf;
    for (final int value in row) {
      if (value > best) best = value;
    }
    return best == negInf ? null : best;
  }

  /// 原版 `E7(e,t)`：前一个字符是 `-` 或 `_`（或位于开头）时加 8。
  static int _boundaryBonus(String text, int index) {
    if (index == 0) return 8;
    final String previous = text[index - 1];
    return (previous == '-' || previous == '_') ? 8 : 0;
  }

  void _select(ModelOption model) {
    _controller.close();
    widget.onChanged?.call(model);
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final List<ModelOption> filtered = _filtered;
    final ModelOption? current = () {
      for (final ModelOption m in widget.models) {
        if (m.id == widget.value) return m;
      }
      return null;
    }();
    final String locale = _badgeLocale(widget.locale);
    final Widget anchor = MenuAnchor(
      controller: _controller,
      // 面板样式与 menu.dart:228-240 同一套；尺寸按原版模型面板
      // （ModelSelect.module.css:112-114：min 240 / max 420 / 限高 360）。
      style: MenuStyle(
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStatePropertyAll(pal.menuSurface),
        elevation: const WidgetStatePropertyAll(0),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshMenuStyle.radius),
          ),
        ),
      ),
      menuChildren: <Widget>[
        // 面板自己带滚动：**不能**套 DshMenuPanel（它内含
        // SingleChildScrollView，会与 MenuAnchor 自带的 Scrollbar +
        // SingleChildScrollView 抢 PrimaryScrollController，真机断言
        // 「多于一个 ScrollPosition」）。同 creation_recommendations.dart:1216-1222。
        _ModelMenuPanel(
          pal: pal,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_showSearch) _searchRow(pal),
              if (widget.failureText != null) _failureRow(pal),
              // 逐分组失败：原版把 `state.failures` 一行一条画在这里（:624-629）。
              for (final String message in widget.groupFailures)
                _groupFailureRow(pal, message),
              // 原版「无匹配」只在 status === 'ready' 时画（ModelSelect.tsx:681）；
              // 失败态由上面那条错误带独占，不再叠一句「暂无可用模型」。
              if (filtered.isEmpty && widget.failureText == null) _emptyRow(pal),
              ..._groupedRows(pal, filtered, current, locale),
              _customModelRow(pal),
            ],
          ),
        ),
      ],
      builder: (BuildContext context, MenuController controller, Widget? _) {
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            // 原版触发器再点一次是收起。
            if (controller.isOpen) {
              controller.close();
            } else {
              controller.open();
            }
          },
          child: _triggerBody(pal, current, locale),
        );
      },
    );
    // 打开菜单时 MenuAnchor 会下一帧给触发按钮的 FocusNode 发 requestFocus
    // （`material/menu_anchor.dart:2274-2283`）；ExcludeFocus 让那个请求落空，
    // 输入框焦点因此保留（原版 keepFocus 语义）。
    //
    // **只对没有搜索框的菜单这样做**：面板里那个搜索 TextField 的焦点属于同
    // 一个焦点域，ExcludeFocus 会把它一起排除掉（菜单一开就没法打字筛模型）。
    // 有搜索框时保留原行为（原版此时也是把焦点移进菜单的搜索框，见
    // `ModelSelect.tsx` 的 search 座位）。
    return widget.keepTriggerFocus && !_showSearch
        ? ExcludeFocus(child: anchor)
        : anchor;
  }

  /// 触发器本体：16px 数据图标 + 名字（带 badge 时用 ModelLabel 重画）
  /// + 14 chevron；高 28、padding 0 4px 0 8px、max-width 360。
  Widget _triggerBody(
    DshPalette pal,
    ModelOption? current,
    String locale,
  ) {
    final Widget text = current == null
        // 原版无当前项时是 trigger.fallback「请选择模型」（locales.ts:17）。
        ? Text(
            widget.currentLabel.isEmpty
                ? modelTriggerFallbackLabel
                : widget.currentLabel,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: _C.chipFont,
              height: _C.chipLine / _C.chipFont,
              fontWeight: FontWeight.w400,
              color: pal.labelSecondary,
            ),
          )
        : ModelLabel(
            pal: pal,
            model: current,
            placement: ModelLabelPlacement.trigger,
            locale: locale,
          );
    return Container(
      height: _C.chipHeight,
      constraints: const BoxConstraints(maxWidth: _C.modelMaxWidth),
      padding: const EdgeInsets.only(left: 8, right: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 原版模型触发器用 IconDataOutlineRegular（数据库柱形），16px。
          DshIcon(
            path: DshIcons.dataIcon,
            viewBox: DshIcons.dataIconVb,
            size: _C.iconModel,
            color: pal.labelSecondary,
          ),
          if (!widget.compact) ...<Widget>[
            const SizedBox(width: 4),
            text,
          ],
          const SizedBox(width: 4),
          DshIcon(
            path: DshIcons.chevronDown,
            viewBox: DshIcons.chevronDownVb,
            size: _C.iconChevron,
            color: pal.labelCaption,
          ),
        ],
      ),
    );
  }

  /// 搜索行：输入框 + 有查询时的清除按钮（ModelSelect.tsx:586-616）。
  ///
  /// 触屏字号 16（ModelSelect.module.css:231-235 的 pointer: coarse 分支），
  /// 桌面 12（:225-229）。这里按本机是否触屏选同两档。
  Widget _searchRow(DshPalette pal) {
    // 原版用 `@media (pointer: coarse)` 区分触屏（ModelSelect.module.css:231-235）。
    // Flutter 侧的等价判据是设备有没有触屏：安卓手机/平板为真，
    // 桌面宿主为假 —— 与原版同一件事（指针是粗粒度还是精确）。
    final bool coarse = switch (Theme.of(context).platform) {
      TargetPlatform.android ||
      TargetPlatform.iOS ||
      TargetPlatform.fuchsia =>
        true,
      _ => false,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 2, 2, 3),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
              decoration: BoxDecoration(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(DshRadius.md),
              ),
              child: TextField(
                controller: _search,
                focusNode: _searchFocus,
                style: TextStyle(
                  fontSize: coarse ? 16 : 12,
                  height: coarse ? 24 / 16 : 18 / 12,
                  color: pal.labelPrimary,
                ),
                cursorColor: pal.businessPrimary,
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.zero,
                  // search.placeholder（locales.ts:31）。
                  hintText: modelSearchPlaceholder,
                  hintStyle: TextStyle(
                    fontSize: coarse ? 16 : 12,
                    height: coarse ? 24 / 16 : 18 / 12,
                    color: pal.labelCaption,
                  ),
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
          ),
          if (_search.text.isNotEmpty)
            // 清除按钮：24×24 圆形，aria-label search.clear「清除搜索」
            // （locales.ts:32），点完**恢复整个列表并把焦点还给搜索框**
            // （ModelSelect.tsx:204-208 的 showSearch 收尾）。
            Semantics(
              button: true,
              label: modelSearchClearLabel,
              child: GestureDetector(
                onTap: () {
                  setState(_search.clear);
                  _searchFocus.requestFocus();
                },
                behavior: HitTestBehavior.opaque,
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: Center(
                    child: DshIcon(
                      path: DshIcons.close,
                      viewBox: DshIcons.closeVb,
                      size: 14,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 目录加载失败的重试条（原版 ModelSelect.tsx:618-622）。
  ///
  /// 原版两条形状不同，本仓只区分「有失败信息」这一件事：
  /// - .error：整次加载失败，底 interactive-bg-hover-danger、字
  ///   state-error-primary，文案 error.action「模型操作失败：{message}」；
  /// - .warning：逐 provider 失败，底 bg-module-platform、字
  ///   state-warn-label，文案 warning.groupLoad「{name} 加载失败：{message}」。
  /// 两者右侧都是同一个 retry「重试」按钮，点了重跑一次目录加载
  /// （原版 reload() -> load()，:153-156）。
  ///
  /// 为什么必须有它：失败被吞掉时菜单要么整块消失、要么停在旧列表，
  /// 用户既不知道失败了也没有可点的重试（原版注释 :25-26 明写
  /// 「the in-menu strip with Retry remains the catalog-load surface」）。
  Widget _failureRow(DshPalette pal) {
    // --dsw-alias-interactive-bg-hover-danger：亮色 rgba(236,19,19,.05)、
    // 暗色 rgba(242,90,90,.15)（design-platform.css:240 / :392），
    // 与 image_preview.dart:487-490 的同一组取值。
    final Color fill =
        pal.dark ? const Color(0x26F25A5A) : const Color(0x0DEC1313);
    final Color tone =
        pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);
    return Container(
      margin: const EdgeInsets.only(bottom: 3),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              widget.failureText!,
              style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                color: tone,
              ),
            ),
          ),
          if (widget.onRetry != null) ...<Widget>[
            const SizedBox(width: 6),
            // retry 按钮：font: inherit; font-weight: 600（`.retry`，
            // ModelSelect.module.css:164-171）。
            Semantics(
              button: true,
              label: modelRetryLabel,
              child: GestureDetector(
                onTap: widget.onRetry,
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Text(
                    modelRetryLabel,
                    style: TextStyle(
                      fontSize: 11,
                      height: 16 / 11,
                      fontWeight: FontWeight.w600,
                      color: tone,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 一条「某个 provider 分组加载失败」（原版 `ModelSelect.tsx:624-629`）。
  ///
  /// 容器几何与 [_failureRow] 同一组（`.error, .warning` 共享那条规则：
  /// margin-bottom 3、padding 6 7、圆角 `--dsw-radius-md`），只有配色不同：
  /// `.warning` 用 `bg-module-platform` 底 + `state-warn-label` 墨
  /// （`ModelSelect.module.css:159-162` 的 `.warning`；几何取同文件 `:144-158`）。
  Widget _groupFailureRow(DshPalette pal, String text) {
    return Container(
      margin: const EdgeInsets.only(bottom: 3),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      decoration: BoxDecoration(
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                // --dsw-alias-state-warn-label：amber-600（design-platform.css:294 / :446）。
                color: DshColors.warn,
              ),
            ),
          ),
          if (widget.onRetry != null) ...<Widget>[
            const SizedBox(width: 6),
            Semantics(
              button: true,
              label: modelRetryLabel,
              child: GestureDetector(
                onTap: widget.onRetry,
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Text(
                    modelRetryLabel,
                    style: TextStyle(
                      fontSize: 11,
                      height: 16 / 11,
                      fontWeight: FontWeight.w600,
                      color: DshColors.warn,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 无匹配时的提示（ModelSelect.tsx:613-615）。
  ///
  /// 两句不可混用：**目录有东西但筛没了** = search.empty
  /// 「没有匹配的模型。」；**目录本身就是空** = empty.models「暂无可用模型」。
  Widget _emptyRow(DshPalette pal) {
    final bool searching = _showSearch && _search.text.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Text(
        searching ? modelSearchEmptyLabel : modelCatalogEmptyLabel,
        style: TextStyle(
          fontSize: 12,
          height: 18 / 12,
          color: pal.labelTertiary,
        ),
      ),
    );
  }

  /// 模型行，按 provider 分组（分组标题只在多 provider 时出现）。
  List<Widget> _groupedRows(
    DshPalette pal,
    List<ModelOption> filtered,
    ModelOption? current,
    String locale,
  ) {
    final int providerCount =
        widget.models.map((ModelOption m) => m.provider).toSet().length;
    final List<Widget> rows = <Widget>[];
    String? lastProvider;
    for (final ModelOption m in filtered) {
      final bool header = providerCount > 1 && m.provider != lastProvider;
      lastProvider = m.provider;
      if (header) {
        if (rows.isNotEmpty) {
          rows.add(
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Container(height: 0.5, color: pal.borderL1),
            ),
          );
        }
        rows.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
            child: Text(
              m.providerName.isEmpty ? m.provider : m.providerName,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                fontWeight: FontWeight.w500,
                color: pal.labelTertiary,
              ),
            ),
          ),
        );
      }
      rows.add(_modelRow(pal, m, m.id == widget.value, locale));
    }
    return rows;
  }

  /// 一行模型：名字（+ badge）+ 尾部选中对勾（ModelSelect.tsx:573-608）。
  Widget _modelRow(
    DshPalette pal,
    ModelOption model,
    bool selected,
    String locale,
  ) {
    return _ModelHoverRow(
      pal: pal,
      onTap: () => _select(model),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ModelLabel(
                  pal: pal,
                  model: model,
                  placement: ModelLabelPlacement.option,
                  locale: locale,
                ),
              ],
            ),
          ),
          if (selected) ...<Widget>[
            const SizedBox(width: 6),
            // 选中标记是尾部 14px 对勾（不是填充底色）。
            DshIcon(
              path: DshIcons.check,
              viewBox: DshIcons.checkVb,
              size: 14,
              color: pal.labelPrimary,
            ),
          ],
        ],
      ),
    );
  }

  /// 「输入模型 id…」动作行（本仓特有入口：不改内核也能热切到目录外的模型 id）。
  ///
  /// 原版没有这一项（原版只列目录里的模型）；这是本仓已有能力，
  /// 保留在菜单末尾并加分隔线，与原来的行为一致。
  Widget _customModelRow(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Container(height: 0.5, color: pal.borderL1),
        ),
        _ModelHoverRow(
          pal: pal,
          onTap: () => unawaited(_promptCustomModel(context)),
          child: Row(
            children: <Widget>[
              DshIcon(
                path: DshIcons.dataIcon,
                viewBox: DshIcons.dataIconVb,
                size: 14,
                color: pal.labelSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                '输入模型 id…',
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 弹输入框让用户手填模型 id。
  ///
  /// 内核是热切换（session/selectModel 只改一个字符串，下一次请求立即用新值），
  /// 所以这里不需要重建任何东西，填完直接回调即可。
  Future<void> _promptCustomModel(BuildContext context) async {
    // 审计 #27：controller 交给 [_CustomModelDialog] 的 State 持有，在路由自己的
    // dispose() 释放（退出动画结束后）。不能在 showDialog 返回后立刻 dispose ——
    // 对话框的退出动画仍会监听 controller，会触发 used-after-disposed。
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => _CustomModelDialog(initialValue: widget.value ?? ''),
    );
    if (result == null || result.isEmpty) return;
    // 手输模型没有 provider：沿用当前 provider（空 provider 让内核自己决定）。
    _select(ModelOption(id: result, name: result));
  }
}

/// 「输入模型 id」对话框：State 持有 TextEditingController 并在 dispose() 释放
/// （审计 #27：此前 `_promptCustomModel` 每次弹窗 new 一个 controller 且从不释放）。
class _CustomModelDialog extends StatefulWidget {
  const _CustomModelDialog({required this.initialValue});

  final String initialValue;

  @override
  State<_CustomModelDialog> createState() => _CustomModelDialogState();
}

class _CustomModelDialogState extends State<_CustomModelDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('输入模型 id'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '例如 deepseek-v4.1-flash'),
        onSubmitted: (String v) => Navigator.of(context).pop(v.trim()),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('切换'),
        ),
      ],
    );
  }
}

/// 模型触发器：高 28、`padding: 0 4px 0 8px`、gap 4、max-width 360；
/// 字号 13 / 行高 20 / **字重 400**（比两个 chip 轻一档，原版如此）；chevron 14。
///
/// [compact] 为真时隐掉文字只留图标，对应原版 `data-model-compact`。
///
/// 菜单本体是本文件里的 [ModelSelectMenu]，逐条照原版 `ModelSelect.tsx`：
/// 两级（root 行 → 模型列表）、>4 条才出搜索框、失败条 + 重试、
/// 尾部对勾、provider 分组标题。窄屏只是让菜单更宽（原版面板上限
/// `min(420px, 100vw - 24px)`，`ModelSelect.module.css:113`）。
class _ModelTrigger extends StatelessWidget {
  const _ModelTrigger({
    required this.pal,
    this.keepInputFocus = true,
    required this.models,
    required this.value,
    required this.compact,
    this.onChanged,
    this.modelsFailure,
    this.groupFailures = const <String>[],
    this.onReloadModels,
    this.badgeLocale = '',
  });

  final DshPalette pal;

  /// 点 chip 是否保持输入框焦点（见 [ComposerControls.keepInputFocus]）。
  final bool keepInputFocus;

  /// 全部模型（多 provider 时按 provider 分段展示）。
  final List<ModelOption> models;
  final String? value;
  final bool compact;

  /// 回调带 provider：内核要同时知道往哪家网关发请求。
  final ValueChanged<ModelOption>? onChanged;

  /// 模型目录加载失败的文案；null = 没有失败（见 [ModelSelectMenu.failureText]）。
  final String? modelsFailure;

  /// 逐 provider 分组失败文案（见 [ModelSelectMenu.groupFailures]）。
  final List<String> groupFailures;

  /// 重拉模型目录（见 [ModelSelectMenu.onRetry]）。
  final VoidCallback? onReloadModels;

  /// badge 译文语言（见 [ModelSelectMenu.locale]）。空串 = 缺省 zh。
  final String badgeLocale;

  /// 当前条目的显示文案（原版 `renderModelLabel`：没有 badge 时就是名字，
  /// 有 badge 时是「名字 + 标签」，由 [ModelLabel] 画）。
  ModelOption? get _current {
    final String? current = value;
    if (current == null) return models.isEmpty ? null : models.first;
    for (final ModelOption m in models) {
      if (m.id == current) return m;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    // 原版「读不到当前目录」时仍渲染触发器（`trigger.fallback` = 请选择模型），
    // 菜单里再给出失败条与重试（`ModelSelect.tsx:395-407`、`:547-561`）。
    // 只有真的**没有可用模型且没有失败信息**时才退化成一颗不可点的 chip ——
    // 那时点开也没有任何内容可给。
    // 目录空且没有失败信息：维持原状（画一个点开也没内容的 chip 没意义）。
    // 目录空但**有失败**：触发器必须还在——原版此时 `available` 为真，
    // 触发器照常渲染，失败条与「重试」就在菜单里（ModelSelect.tsx:547-561），
    // 否则「坏了用户不知道」正是本条缺陷。
    // 分组失败也要让触发器在：原版此时目录整体可用、只是某个 provider 读不到
    // （`ModelSelect.tsx:76-79` 只在 records 为空且不是 error 时才不挂）。
    if (models.isEmpty &&
        modelsFailure == null &&
        groupFailures.isEmpty) {
      return const SizedBox.shrink();
    }
    final ModelOption? current = _current;
    final String label = current?.label ?? (models.isEmpty ? '' : (value ?? ''));
    return ModelSelectMenu(
      pal: pal,
      keepTriggerFocus: keepInputFocus,
      models: models,
      value: value,
      currentLabel: label,
      onChanged: onChanged,
      failureText: modelsFailure,
      groupFailures: groupFailures,
      onRetry: onReloadModels,
      locale: badgeLocale,
      // 原版触发器：16px 图标 + 名字（+ 可选 badge）+ chevron 14；
      // `max-width: min(360px, ...)`。compact 时只留图标 + chevron。
      compact: compact,
    );
  }
}

/// 思考等级触发器：与模型 chip 同高（28）、同字号（13）、同圆角，
/// 放在模型 chip **左边**（越靠右越重要：发送 > 模型 > 思考等级）。
///
/// 档位来自两处：
/// - 目录给出 >1 档（`models[*].reasoning` 有真实能力上限）时只列到上限为止；
/// - 目录没给（能力上限没配置）时列全部四档 —— 否则对话里根本没有调档入口，
///   用户只能进设置改「能力上限」，而那改的不是当前档位。超上限的值由内核
///   `session/setReasoning` 裁掉。
class _ReasoningTrigger extends StatelessWidget {
  const _ReasoningTrigger({
    required this.pal,
    required this.value,
    required this.choices,
    this.iconOnly = false,
    this.capUnset = false,
    this.onChanged,
    this.keepInputFocus = true,
  });

  final DshPalette pal;

  /// 当前生效档位：none / low / medium / high。
  final String value;

  /// 可选档位（有序，含 none）。
  final List<String> choices;

  /// 放不下时退成纯图标（只留 think + chevron），由控件行按实测宽度决定。
  final bool iconOnly;

  /// 模型目录没给出能力上限（`models[*].reasoning` 恒为 none）。
  /// 此时 [choices] 是全部四档，靠内核按上限裁剪，chip 上加提示。
  final bool capUnset;

  final ValueChanged<String>? onChanged;

  /// 点 chip 是否保持输入框焦点（见 [ComposerControls.keepInputFocus]）。
  final bool keepInputFocus;

  @override
  Widget build(BuildContext context) {
    if (choices.length <= 1) return const SizedBox.shrink();
    final label = reasoningLabelOf(value);
    final chip = Container(
      height: _C.chipHeight,
      padding: const EdgeInsets.only(left: 8, right: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 思考图标（原版 think-outline），与模型 chip 的 16px 对齐。
          DshIcon(
            path: DshIcons.think,
            viewBox: DshIcons.thinkVb,
            size: _C.iconModel,
            color: pal.labelSecondary,
          ),
          if (!iconOnly) ...[
            const SizedBox(width: 4),
            Text(
              '思考 $label',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: _C.chipFont,
                height: _C.chipLine / _C.chipFont,
                fontWeight: FontWeight.w400,
                color: pal.labelSecondary,
              ),
            ),
          ],
          const SizedBox(width: 4),
          DshIcon(
            path: DshIcons.chevronDown,
            viewBox: DshIcons.chevronDownVb,
            size: _C.iconChevron,
            color: pal.labelCaption,
          ),
        ],
      ),
    );
    // 能力上限没配置时把原因写进 tooltip，免得用户以为点了「高」
    // 内核就真的会深思——它可能直接裁成 none。
    final DshMenuAnchor anchored = DshMenuAnchor(
      pal: pal,
      // 打开菜单时不要让触发按钮抢焦点（见 ComposerControls.keepInputFocus）。
      keepTriggerFocus: keepInputFocus,
      // 只有四行短文案，面板比模型面板窄。
      minWidth: 120,
      maxWidth: 200,
      items: [
        for (final c in choices)
          DshMenuEntry(
            label: reasoningLabelOf(c),
            description: _hintOf(c),
            selected: c == value,
            onTap: () => onChanged?.call(c),
          ),
      ],
      child: chip,
    );
    if (!capUnset) return anchored;
    return Tooltip(message: '模型能力未配置：四档都可选，超出上限的值由内核裁剪', child: anchored);
  }

  static String? _hintOf(String effort) {
    switch (effort) {
      case 'low':
        return '少量思考，响应更快';
      case 'medium':
        return '平衡速度与深度';
      case 'high':
        return '最多思考，适合难题';
      default:
        return '不发起思考（默认）';
    }
  }
}

/// 发送按钮：32×32 胶囊，背景 `button-info-fill`、前景 `label-on-color`；
/// 禁用 opacity 0.4；发送中 opacity 1 + 转圈（原版 `[data-sending]`）。
class _SendButton extends StatefulWidget {
  const _SendButton({
    required this.pal,
    required this.canSend,
    required this.sending,
    this.running = false,
    this.onTap,
    this.onStop,
  });

  final DshPalette pal;
  final bool canSend;
  final bool sending;

  /// 会话正在跑（有空回答在流）。原版此时空草稿的主按钮变「停止」。
  final bool running;
  final VoidCallback? onTap;

  /// 停止当前轮次。
  final VoidCallback? onStop;

  @override
  State<_SendButton> createState() => _SendButtonState();
}

class _SendButtonState extends State<_SendButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final sending = widget.sending;
    final running = widget.running;
    // 原版：运行中且草稿为空 -> 主按钮变「停止」，此时它始终可用。
    // 否则按 canSend 决定是否可点。早期版本没有这一支，
    // 模型跑飞时用户只能等或杀进程。
    // 有草稿时优先「发送」；空草稿 + 运行中时才显示「停止」（原版行为）。
    final canStop = running && widget.onStop != null && !widget.canSend;
    final canSend = widget.canSend;
    final enabled = canSend || canStop;
    final reduce = reduceMotionOf(context);
    final d = reduce ? Duration.zero : const Duration(milliseconds: 100);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Transform.translate(
        offset: const Offset(0, _C.sendLift),
        child: Pressable(
          scale: 0.88,
          enableHaptic: enabled,
          child: GestureDetector(
            onTap: enabled ? (canStop ? widget.onStop : widget.onTap) : null,
            child: AnimatedOpacity(
              // `.primary:disabled { opacity: 0.4 }`；发送中恢复 1。
              opacity: enabled || sending ? 1 : 0.4,
              duration: d,
              child: AnimatedContainer(
                duration: d,
                width: _C.button,
                height: _C.button,
                decoration: BoxDecoration(
                  // 原版 hover 会换成 button-info-hover（亮色变亮、暗色变暗）。
                  color: _hover && enabled
                      ? pal.buttonInfoHover
                      : pal.buttonInfoFill,
                  borderRadius: BorderRadius.circular(_C.pillRadius),
                ),
                child: Center(
                  child: sending
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            // 原版 spinner：strokeWidth 2、r=6、80% 弧。
                            strokeWidth: 2,
                            color: pal.labelOnColor,
                          ),
                        )
                      : canStop
                      // 原版停止图标：10×10 圆角 3 的实心方块。
                      ? Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: pal.labelOnColor,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        )
                      : DshIcon(
                          // 原版是填充的「箭头上」路径，不是描边。
                          path: DshIcons.arrowUp,
                          viewBox: DshIcons.arrowUpVb,
                          size: _C.iconSend,
                          color: pal.labelOnColor,
                          filled: true,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
