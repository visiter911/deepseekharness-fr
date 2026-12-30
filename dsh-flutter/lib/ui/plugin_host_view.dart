/// 插件宿主视图：把 QuickJS 内核产出的「宿主元素树」渲染成 Flutter Widget。
///
/// 这是「原版插件不改一行代码跑在 Flutter 里」这条链路的最小闭环的最后一环：
///
///   ui-goal 编译产物 client.js（原版已编译产物，一字未改）。
///   原版出处：ui-goal/lib/client.js（原版构建产物，20493 字节）。
///     ↓ 内核 QuickJS 执行 apply() + 渲染 GoalBar
///   宿主元素树 JSON：{type, props{className,...}, children}
///     ↓ 本文件
///   className → lib/css 层叠算样式 → lib/layout flexbox 出绝对坐标 → lib/render 画 Widget
///
/// 数据来源（同一个渲染入口）：
///   1. 默认 fixture：`assets/plugin/ui_goal_tree.json`，由 tools/e2e_goal_probe.cc
///      在模拟器上跑出来的**真实**产物（见该探针的 [4] 段输出）；
///   2. 运行期渲染：内核装配好 RenderRuntime 后可走 plugin/render RPC
///      （[PluginHostView.fromBridge]）。fixture 是默认路径，链路验证不依赖服务。
///
/// CSS 来源：ui-goal 两个 .module.css（从插件 bundle 的 meta().stylesheets 导出，
/// 类名与原版构建产物一致）+ ui-primitives 的控件样式 + ui-theme 的设计令牌，
/// 全部落在 `assets/css/`，启动时一次读入并级联成一份样式表。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart'
    show ByteData, HardwareKeyboard, KeyDownEvent, KeyEvent, LogicalKeyboardKey, rootBundle;
import 'package:material_ui/material_ui.dart';

import '../css/cascade.dart' hide GridTrack;
import '../css/parser.dart';
// css 层与 layout 层各有一个 GridTrack（前者带 CssDimension，后者是 px/fr 语义），
// 这里用前缀引用 css 版本，未加前缀的 GridTrack 一律指布局层的。
import '../css/style.dart' as css;
import '../layout/absolute.dart' as abs;
import '../layout/flex.dart';
import '../layout/measure.dart' show intrinsicBorderBox;
import '../layout/node.dart';
import '../layout/text.dart';
import '../react/bridge.dart' show PluginCallback, PluginEventCallback;
import '../react/element.dart';
import '../render/decorations.dart';
import '../render/pseudo.dart';
import '../render/widget_builder.dart';

/// 一个盒子的宽高（这里只关心尺寸，坐标由布局解算负责）。
typedef _BoxRect = ({double width, double height});

/// 一次渲染所需的全部输入：元素树 + 样式表 + 图标几何。
class PluginFrameSource {
  const PluginFrameSource({
    required this.element,
    required this.sheet,
    this.icons = const <String, Object?>{},
  });

  /// 根元素（原版 GoalBar 返回的 div[data-goal-bar]）。
  final ReactElement element;

  /// 合并后的样式表（令牌 + ui-primitives + 插件自己的 module.css）。
  final CssStyleSheet sheet;

  /// assets/plugin/icons.json 里的图标几何（SVG path 逐条照抄原版
  /// ui-primitives/src/icons/artwork.ts:22-136（ICON_ARTWORK 表）。
  ///
  /// `assets/plugin/icons.json` 是本工作区自有资产（Dart 侧 asset 路径）；
  /// × 原版未见此文件（检索关键词: icons.json），真名待查
  /// （几何数据本身来自上面的 artwork.ts，该文件确实存在）。
  final Map<String, Object?> icons;
}

/// 宿主元素树 fixture（内核探针的真实产物）。
const String defaultTreePath = 'assets/plugin/ui_goal_tree.json';

/// 图标几何（从原版 ui-primitives/src/icons/artwork.ts:22-136（ICON_ARTWORK 表）抽取）。
const String defaultIconsPath = 'assets/plugin/icons.json';

/// 级联顺序：令牌 → 控件 → 插件 module.css。
const List<String> defaultCssFiles = <String>[
  'assets/css/goal_tokens.css',
  'assets/css/ui_primitives.css',
  'assets/css/GoalBar.module.css',
  'assets/css/GoalCommandInputView.module.css',
];

/// 资源读取钩子：默认先试文件系统（桌面/测试），再走 Flutter 的 asset 通道。
/// 测试可直接替换它注入固定内容。
Future<String> Function(String path) readPluginAsset = _readText;

Future<String> _readText(String path) async {
  final File file = File(path);
  if (await file.exists()) {
    return file.readAsString();
  }
  final ByteData data = await rootBundle.load(path);
  return utf8.decode(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
}

Future<bool> _exists(String path) async {
  if (await File(path).exists()) {
    return true;
  }
  try {
    await rootBundle.load(path);
    return true;
  } catch (_) {
    // 没有图标资产时按空表处理：仍然能渲染，只是不画 SVG。
    return false;
  }
}

/// 从资源目录装载一次渲染所需的输入。
///
/// [cssFiles] 的顺序就是级联的源码顺序：先令牌，再控件，最后插件自己的
/// 样式表（后写覆盖，与原版 web 注入样式表的顺序一致）。
/// 对应原版 ui-goal/src/client/GoalBar.module.css 与
/// ui-goal/src/client/GoalCommandInputView.module.css（包内同名 .module.css，
/// 类名一致）。
/// × 原版未见名为 `module.css` 的单文件（检索关键词: module.css），真名待查。
Future<PluginFrameSource> loadPluginFrame({
  String treePath = defaultTreePath,
  List<String> cssFiles = defaultCssFiles,
  String iconsPath = defaultIconsPath,
}) async {
  final Object? rawTree = jsonDecode(await readPluginAsset(treePath));
  final List<CssRule> rules = <CssRule>[];
  final List<CssKeyframes> keyframes = <CssKeyframes>[];
  Map<String, String> variables = const <String, String>{};
  for (final String file in cssFiles) {
    final CssStyleSheet sheet = CssParser(await readPluginAsset(file)).parse();
    rules.addAll(sheet.rules);
    // @keyframes 必须一起带上：只合并 rules 会把动画定义丢掉，
    // 渲染层就查不到 animation-name 对应的关键帧了。
    keyframes.addAll(sheet.keyframes);
    // 只取第一份（令牌表）的 :root 变量：后续文件里的 :root 只是小补丁。
    if (variables.isEmpty) {
      variables = sheet.variables;
    }
  }
  Map<String, Object?> icons = const <String, Object?>{};
  if (await _exists(iconsPath)) {
    final Object? raw = jsonDecode(await readPluginAsset(iconsPath));
    if (raw is Map<String, Object?>) {
      icons = raw;
    }
  }
  return PluginFrameSource(
    element: ReactElement.fromJson(rawTree),
    sheet: CssStyleSheet(
      rules: rules,
      variables: variables,
      keyframes: keyframes,
    ),
    icons: icons,
  );
}

/// 把一棵宿主元素树渲染成 Widget。
///
/// 关键点：
///  * 样式按元素的 DOM 路径级联（不只是 className）：原版 CSS 有
///    .wAZXaW_bar:before 这类伪元素规则，也有 color / font-* 的继承；
///  * 布局用 lib/layout 的 flexbox；文本叶子用 lib/layout/text 的 TextPainter
///    做真实测量；
///  * 绘制用 lib/render：绝对坐标差 + 已算好的 RenderStyle。
class PluginHostView extends StatelessWidget {
  const PluginHostView({
    super.key,
    required this.source,
    this.viewportWidth = 360,
    this.viewportHeight = 120,
    this.padding = const EdgeInsets.all(12),
    this.background = const Color(0xFFF7F8FA),
    this.onHit,
  });

  /// 装载好的输入（元素树 + 样式表 + 图标）。
  final PluginFrameSource source;

  /// 渲染视口宽度（CSS px）。原版这里取会话内容列宽，移动端取屏宽。
  final double viewportWidth;

  /// 渲染视口高度（GoalBar 自身高度由 CSS 决定：36px + 外边距）。
  final double viewportHeight;

  /// 外层留白。
  final EdgeInsets padding;

  /// 页面底色（原版是对话区背景）。
  final Color background;

  /// 事件派发：元素上的函数 prop（`onClick` / `onChange` / `onInput` /
  /// `onKeyDown` / `onFocus` / `onBlur` / `onMouseEnter` / `onMouseLeave`）
  /// 被命中时回调。
  ///
  /// 为 null 时整棵树不可交互（fixture 截图等静态用途）。
  ///
  /// 为什么在这里而不是 lib/render：render 层只认「盒子 + 样式」，
  /// 没有 props 的概念；而函数 prop 是**元素**级别的信息，只有本层
  /// 的 [_PaintTree] 见过它（见 [_PaintTree._collectTarget]）。
  final void Function(PluginHit hit)? onHit;

  @override
  Widget build(BuildContext context) {
    // 关键帧表交给渲染层：@keyframes 只存在于样式表里，而 lib/render 不认识
    // CssStyleSheet —— 按**这棵树的**样式表显式传下去（不是全局静态：同一屏上
    // 多个 PluginHostView 的 @keyframes 不能互相覆盖）。
    final MediaContext media = MediaContext.fromViewport(
      viewportWidth,
      viewportHeight,
      hoverHover: false,
      pointerCoarse: true,
    );
    final _PaintTree paint = _PaintTree(this, media);
    final RenderNode? root = paint.build();
    if (root == null) {
      return const Center(child: Text('插件没有产出可见元素'));
    }
    // 图标（<svg data-icon>）不在 lib/render 的表达范围内：它们由本层用
    // CustomPaint 按原版 ui-primitives/src/icons/artwork.ts:22-136 的 path 叠画在宿主树之上（透明背景，
    // 所以绘制顺序不影响外观）。
    final List<Widget> iconLayers = <Widget>[
      for (final IconLayer icon in paint.icons)
        Positioned(
          left: icon.x,
          top: icon.y,
          width: icon.size,
          height: icon.size,
          child: CustomPaint(painter: _PluginIconPainter(icon: icon, icons: source.icons)),
        ),
    ];
    // 交互层：按**元素**（不是按 handler）盖一张手势/输入层，层内再按事件名分派。
    //
    // 为什么按元素分组：同一个盒子上可能同时挂 onClick + onMouseEnter +
    // data-tooltip，拆成多张 Positioned 会互相遮挡（后加的吃掉前面的手势），
    // 输入框还会因为上面盖了一张 opaque 的点击层而输不进字。
    //
    // 顺序与绘制顺序一致（后收集的在 Stack 更上层，也先被命中测试到），
    // 所以子元素的小按钮会先于父容器接住事件 —— 与 DOM 冒泡同向。
    final void Function(PluginHit hit)? onHit = this.onHit;
    final List<Widget> hitLayers = <Widget>[
      if (onHit != null && paint.targets.isNotEmpty)
        Positioned.fill(
          child: _PluginInteractionLayer(
            targets: paint.targets,
            onHit: onHit,
          ),
        ),
    ];
    return ColoredBox(
      color: background,
      child: SingleChildScrollView(
        padding: padding,
        child: SizedBox(
          width: viewportWidth,
          height: root.height + 8,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              buildTree(root, keyframeSheet: source.sheet),
              ...iconLayers,
              ...hitLayers,
            ],
          ),
        ),
      ),
    );
  }
}

/// 一次渲染的构建状态：自增 id、计算样式、布局盒、元素路径。
///
/// 三样都缓存的原因：伪元素（::before / ::after）要在拿到盒子之后
/// 再算一次样式，依赖同一个元素路径；坐标要按父子累加，而布局结果本身
/// 是相对父级的。
class _PaintTree {
  _PaintTree(this.view, this.media);

  final PluginHostView view;
  final MediaContext media;

  int _nextId = 0;

  final Map<int, ComputedStyle> _styles = <int, ComputedStyle>{};
  final Map<int, ElementPath> _paths = <int, ElementPath>{};
  final Map<int, LayoutNode> _nodes = <int, LayoutNode>{};
  final Map<int, String?> _texts = <int, String?>{};
  final Map<int, LayoutResult> _boxes = <int, LayoutResult>{};
  final Map<int, (double, double)> _absolute = <int, (double, double)>{};

  /// 本次渲染的布局树根（诊断入口 [debugDescribeLayoutStyles] 用）。
  LayoutNode? rootLayout;

  /// 布局节点的父 id（绝对定位解算要判断「最近定位祖先」）。
  final Map<int, int?> _parents = <int, int?>{};

  /// 这棵树里有没有绝对 / 固定定位的节点（没有就跳过整趟解算）。
  bool _hasPositioned = false;

  /// 每个节点在本父节点下的绘制名次（含脱离流的绝对定位子节点）。
  ///
  /// 流式求解器（flex.dart / grid.dart）已经给 [LayoutResult] 带了名次，但那只覆盖
  /// 参与流的子节点；同一父节点下的绝对定位子节点不参与流式布局，根本不在
  /// [LayoutResult.children] 里。渲染树按节点 id 取这里的名次，保证两种子节点
  /// 共用一套排序规则（见 lib/layout/node.dart 的 siblingPaintOrders）。
  final Map<int, int> _paintOrders = <int, int>{};

  /// 节点 id → 百分比 inset / 尺寸要相对的包含块内容尺寸（见 [_containingBases]）。
  final Map<int, ({double w, double h})> _percentBases =
      <int, ({double w, double h})>{};

  /// 根节点：元素树 → 计算样式 + 布局树 → 绝对坐标 → 绘制树。
  RenderNode? build() {
    final ReactElement element = view.source.element;
    final ComputedStyle style = _compute(element, null, null, null);
    final LayoutNode layout = _layoutNode(element, style);
    rootLayout = layout;
    final LayoutResult result =
        layoutTree(layout, view.viewportWidth, view.viewportHeight);
    // 1) 流式布局（flex / grid）给出的坐标。position: absolute / fixed 的节点
    //    不参与流式布局，这一步拿不到它们的盒子。
    _collect(layout, result, 0, 0);
    // 2) 绝对定位解算：普通 inset 定位 + 锚点定位（anchor-name / position-anchor /
    //    position-area / anchor()）。锚点矩形取自上一步已经落位的节点。
    //    没有定位节点时整趟跳过（绝大多数插件界面都用不上，不做无谓的镜像树）。
    if (_hasPositioned) {
      // 百分比 inset / 尺寸的基数是**包含块的内容盒**，必须先把整棵树的包含块尺寸
      // 算出来（见 [_containingBases]），再进定位解算 —— 否则 top: 100% 会被当成 0。
      // 根节点的子节点按「父内容盒」取基数：根没有定位祖先，若根自身不是定位元素，
      // 普通流子节点相对根内容盒；但根自身若是绝对定位，它的包含块就是初始包含块
      // （视口），见 _assignBases 里按 position 的分支。
      _containingBases(layout, view.viewportWidth, view.viewportHeight);
      _resolvePositioned(layout, view.viewportWidth, result.height, 0, 0,
          topLevel: true);
    }
    final RenderNode? root = _renderNode(layout.id);
    if (root != null) {
      _sortTargetsByPaintOrder(root);
    }
    return root;
  }

  /// 把命中层按**绘制顺序**重排（后画的在上层，先被命中测试到）。
  ///
  /// 命中层是一张平铺的 Stack，顺序决定谁先接住事件。默认收集顺序是 DOM 顺序，
  /// 但 z-index 会改变绘制顺序：DOM 靠前、z-index 更大的浮层画在上面，命中测试
  /// 也必须排在后面，否则视觉在上、点击却落到下层元素上。
  ///
  /// 排序键用一次深度优先遍历（子节点按 paintOrder 升序）得到的全局序号 ——
  /// paintOrder 本身只是「兄弟间名次」，不能跨父节点比较。
  void _sortTargetsByPaintOrder(RenderNode root) {
    final Map<int, int> rank = <int, int>{};
    int next = 0;
    void walk(RenderNode node) {
      rank[node.id] = next++;
      final List<RenderNode> ordered = List<RenderNode>.of(node.children)
        ..sort((RenderNode a, RenderNode b) =>
            a.paintOrder.compareTo(b.paintOrder));
      for (final RenderNode child in ordered) {
        walk(child);
      }
    }

    walk(root);
    // 稳定排序：名次相同的（理论上不会出现）保持原收集顺序。
    final List<int> original = <int>[
      for (int i = 0; i < targets.length; i++) i,
    ];
    original.sort((int a, int b) {
      final int ra = rank[targets[a].id] ?? 0;
      final int rb = rank[targets[b].id] ?? 0;
      return ra != rb ? ra.compareTo(rb) : a.compareTo(b);
    });
    final List<PluginTarget> sorted = <PluginTarget>[
      for (final int i in original) targets[i],
    ];
    targets
      ..clear()
      ..addAll(sorted);
  }

  /// 解算 [root] 这棵子树里绝对定位 / 锚点定位的节点，并把它们的子树真正布局出来。
  ///
  /// 为什么需要这一步：flex / grid 求解器都会跳过 position: absolute 的子节点
  /// （它们不占流），所以在这之前**绝对定位的子树根本没有盒子** —— 既不会画出来，
  /// 也不能作为锚点。这里把它们交给 lib/layout/absolute.dart 的 [resolveAbsolute]：
  /// 普通 inset 定位按 CSS 2.1 规则求解，带 position-anchor / position-area /
  /// anchor() 的浮层改走锚点定位。
  ///
  /// [originX] / [originY] 是 [root] 左上角相对整个渲染根的坐标：lib/layout 的
  /// 解算结果以传进去的根为原点，递归处理嵌套定位节点时要自己换算回来。
  void _resolvePositioned(
    LayoutNode root,
    double rootWidth,
    double rootHeight,
    double originX,
    double originY, {
    // 顶层这一趟以视口为根：position: fixed 的包含块必须是最外面那一次，
    // 递归趟里 rootRect 是某个定位祖先的盒子，fixed 会被算错。
    bool topLevel = false,
  }) {
    final abs.LayoutNode mirror = _absoluteMirrorOf(root);
    final List<abs.PositionedBox> placed = abs.resolveAbsolute(
      mirror,
      rootWidth: rootWidth,
      rootHeight: rootHeight,
      anchors: _anchorsRelativeTo(originX, originY),
    );
    for (final abs.PositionedBox box in placed) {
      final LayoutNode? node = _nodes[box.nodeId];
      if (node == null || node.style.position != 'absolute') {
        continue;
      }
      // 已经解算过的（递归时根自身）跳过，避免把子树的坐标写坏。
      if (_absolute.containsKey(node.id)) {
        continue;
      }
      // 嵌套在定位祖先里的绝对定位节点留给递归那一趟：这一趟时祖先还没真正
      // 布局出来，包含块尺寸是估值，算出来的坐标会偏。position: fixed 的包含
      // 块恒为视口，与祖先无关，所以不受这条限制。
      final bool isFixed = _styles[node.id]?.position == 'fixed';
      if (!isFixed && _hasPositionedAncestor(node.id, root.id)) {
        continue;
      }
      // 递归趟的根不是视口，fixed 在这里算不准；它已经在顶层那一趟解过。
      if (isFixed && !topLevel) {
        continue;
      }
      final double x = originX + box.x;
      final double y = originY + box.y;
      final LayoutResult laid = layoutNodeBox(node, box.width, box.height);
      _boxes[node.id] = LayoutResult(
        x: 0,
        y: 0,
        width: box.width,
        height: box.height,
        children: laid.children,
      );
      _absolute[node.id] = (x, y);
      // 定位节点自己的流式子节点：坐标以它为原点累加。
      for (final LayoutNode child in node.children) {
        final LayoutResult? childBox = laid.children[child.id];
        if (childBox == null) {
          continue;
        }
        _collect(child, childBox, x, y);
      }
      // 子树里可能还有嵌套的定位节点：以本节点为根再解一次。
      // 本节点此时才真正有了盒子，先重算它的子节点包含块基数（百分比 top: 100%
      // 要按这个定位元素自己的尺寸与定位祖先来解），再递归。
      final bool thisPositioned = _styles[node.id]?.position == 'absolute' ||
          _styles[node.id]?.position == 'fixed';
      final _BoxRect? childPositionedBox = thisPositioned
          ? (width: box.width, height: box.height)
          : _nearestPositionedBox(node.id);
      _assignBases(node, math.max(0.0, box.width - node.style.horizontalInsets),
          math.max(0.0, box.height - node.style.verticalInsets), childPositionedBox);
      _resolvePositioned(node, box.width, box.height, x, y);
    }
  }

  /// 每个节点「百分比尺寸要相对的包含块内容尺寸」。CSS 2.1 §10.1：
  ///
  /// - 绝对 / 固定定位元素：相对最近一个**定位**祖先的 padding box；没有定位祖先时
  ///   相对初始包含块（视口）；`position: fixed` 一律用视口。
  /// - 普通流元素：相对父元素的**内容盒**（父元素是 flex / grid 容器时按规范仍是
  ///   其内容盒，行为一致）。
  ///
  /// 只对本趟定位解算的子树（[root] + 其未定位的后代）有意义，值写进 [_percentBases]。
  /// 尺寸无法确定（例如祖先还没布局出来）时记 null，调用方把对应的百分比判成 auto。
  void _containingBases(LayoutNode root, double rootWidth, double rootHeight) {

    final LayoutResult? rootBox = _boxes[root.id];
    // 根节点自己也可能是绝对 / 固定定位：此时它的包含块是初始包含块（视口）。
    final String? rootPosition = _styles[root.id]?.position;
    if (rootPosition == 'absolute' || rootPosition == 'fixed') {
      _percentBases[root.id] = (w: rootWidth, h: rootHeight);
      _assignBases(root, rootBox?.width ?? rootWidth, rootBox?.height ?? rootHeight,
          (width: rootWidth, height: rootHeight));
      return;
    }
    // 根节点自身是否为「最近定位祖先」由 position 决定：static 的根只是一个普通块，
    // 不能算作包含块（否则 absolute 子级的百分比会按父内容盒而不是初始包含块解析）。
    final bool rootIsPositioned = rootPosition == 'relative' ||
        rootPosition == 'absolute' ||
        rootPosition == 'fixed';
    _assignBases(root, rootBox?.width ?? rootWidth, rootBox?.height ?? rootHeight,
        rootIsPositioned ? _positionedContentBoxRect(rootBox) : null);
  }

  /// 递归给 [node] 的**子节点**登记包含块基数。
  ///
  /// [normalBaseW] / [normalBaseH] 是普通流子节点的基数（父内容盒）；
  /// [positionedBox] 是最近定位祖先的 padding box（没有则 null，表示用视口）。
  void _assignBases(
    LayoutNode node,
    double normalBaseW,
    double normalBaseH,
    _BoxRect? positionedBox,
  ) {
    for (final LayoutNode child in node.children) {
      final LayoutResult? childBox = _boxes[child.id];
      final String? position = _styles[child.id]?.position;
      if (position == 'absolute' || position == 'fixed') {
        final _BoxRect base =
            position == 'fixed' ? _viewportRect() : (positionedBox ?? _viewportRect());
        _percentBases[child.id] = (w: base.width, h: base.height);
      } else {
        _percentBases[child.id] = (w: normalBaseW, h: normalBaseH);
      }
      final double ownW = childBox?.width ?? 0;
      final double ownH = childBox?.height ?? 0;
      final LayoutStyle ownStyle = child.style;
      final double contentW = ownW - ownStyle.horizontalInsets;
      final double contentH = ownH - ownStyle.verticalInsets;
      // 只有定位元素才成为后代的「最近定位祖先」；static 子级继承上面的包含块。
      final bool childPositioned =
          position == 'absolute' || position == 'fixed' || position == 'relative';
      final _BoxRect? childPositionedRect = childPositioned
          ? _positionedContentBoxRect(childBox)
          : positionedBox;
      _assignBases(child, math.max(0.0, contentW), math.max(0.0, contentH),
          childPositionedRect);
    }
  }

  /// 从 [id] 往上找最近一个已落位的定位祖先的 padding box（找不到 → null，用视口）。
  _BoxRect? _nearestPositionedBox(int id) {
    int? current = _parents[id];
    while (current != null) {
      final String? position = _styles[current]?.position;
      if (position == 'absolute' || position == 'fixed' || position == 'relative') {
        final LayoutResult? box = _boxes[current];
        if (box != null) {
          return (width: box.width, height: box.height);
        }
        return null;
      }
      current = _parents[current];
    }
    return null;
  }

  /// 某个盒子的 padding box 尺寸（绝对定位元素的包含块就是它的 padding box；
  /// 插件 CSS 里 border 通常只用于描边，padding box 与 border box 差一个描边宽）。
  _BoxRect? _positionedContentBoxRect(LayoutResult? box) {
    if (box == null) {
      return null;
    }
    return (width: box.width, height: box.height);
  }

  /// 初始包含块（视口）。
  _BoxRect _viewportRect() =>
      (width: view.viewportWidth, height: view.viewportHeight);

  /// 把 LayoutNode 树适配成 lib/layout/absolute.dart 的节点模型。
  ///
  /// 两个模型的差异：absolute.dart 的 LayoutNode 自带 top/left/right/bottom /
  /// z-index / css 等字段（布局层只认数值），所以定位相关的值只能从
  /// [ComputedStyle] 取；staticX / staticY 用流式布局算出来的相对坐标。
  abs.LayoutNode _absoluteMirrorOf(LayoutNode node) {
    final ComputedStyle? css = _styles[node.id];
    final LayoutResult? box = _boxes[node.id];
    final ValueContext ctx = css?.context ?? const ValueContext();
    // 百分比 inset / 尺寸的基数来自 [_containingBases]：水平方向用包含块宽度、
    // 垂直方向用高度。以前写死 percentBase: 0，于是 top: 100% / left: 50% 全被算成
    // 0.0（不是 null，不触发 auto 兜底），下拉菜单直接盖在按钮上、居中浮层跑左上角。
    // 基数不确定时返回 null，让布局层按 auto 处理（CSS 里 auto 才是「未指定」。
    final ({double w, double h})? base = _percentBases[node.id];
    double? insetX(CssDimension? value) =>
        value?.pxOrNull(ctx, percentBase: base?.w);
    double? insetY(CssDimension? value) =>
        value?.pxOrNull(ctx, percentBase: base?.h);
    // 内容尺寸只在「还没布局过」的节点上需要（absolute 子树），别对整棵树都算：
    // intrinsicBorderBox 会递归子树，全算一遍是 O(n²)。
    final IntrinsicSize intrinsic =
        box == null ? intrinsicBorderBox(node) : IntrinsicSize(box.width, box.height);
    return abs.LayoutNode(
      id: node.id,
      position: _absPositionOf(css?.position),
      top: insetY(css?.top),
      left: insetX(css?.left),
      right: insetX(css?.right),
      bottom: insetY(css?.bottom),
      // 流式布局已经定尺寸的节点用实测值；定位子树尚未布局时退回显式尺寸 / 内容尺寸。
      width: box?.width ?? insetX(css?.width),
      height: box?.height ?? insetY(css?.height),
      intrinsicWidth: box?.width ?? intrinsic.width,
      intrinsicHeight: box?.height ?? intrinsic.height,
      zIndex: css?.zIndex ?? 0,
      staticX: box?.x ?? 0,
      staticY: box?.y ?? 0,
      css: css,
      children: <abs.LayoutNode>[
        for (final LayoutNode child in node.children) _absoluteMirrorOf(child),
      ],
    );
  }

  /// [id] 的祖先（不含 [stopAt] 及其之上）里有没有绝对 / 固定定位的节点。
  bool _hasPositionedAncestor(int id, int stopAt) {
    int? current = _parents[id];
    while (current != null && current != stopAt) {
      if (_nodes[current]?.style.position == 'absolute') {
        return true;
      }
      current = _parents[current];
    }
    return false;
  }

  /// CSS position → absolute.dart 的 CssPosition。
  abs.CssPosition _absPositionOf(String? position) {
    switch ((position ?? '').trim().toLowerCase()) {
      case 'absolute':
        return abs.CssPosition.absolute;
      case 'fixed':
        return abs.CssPosition.fixed;
      case 'relative':
        return abs.CssPosition.relative;
      default:
        return abs.CssPosition.staticPos;
    }
  }

  /// 锚点表：所有带 anchor-name 且已经落位的节点 → 它相对 [originX]/[originY] 的矩形。
  ///
  /// lib/layout/absolute.dart 在遍历时也会按 DOM 顺序自动登记 anchor-name，但那只
  /// 能覆盖「锚点排在浮层前面」的情况；原版插件里锚点常常在浮层之后渲染（例如
  /// 菜单触发按钮在 DOM 里靠前、浮层由 portal 挂到末尾），所以这里把已经布局好的
  /// 矩形整表传进去，浮层不管在 DOM 哪个位置都能找到锚点。
  Map<String, AnchorRect> _anchorsRelativeTo(double originX, double originY) {
    final Map<String, AnchorRect> out = <String, AnchorRect>{};
    _nodes.forEach((int id, LayoutNode node) {
      final List<String>? names = _styles[id]?.anchorName;
      if (names == null || names.isEmpty) {
        return;
      }
      final (double, double)? position = _absolute[id];
      final LayoutResult? box = _boxes[id];
      if (position == null || box == null) {
        return;
      }
      for (final String name in names) {
        out[name] = AnchorRect(
          left: position.$1 - originX,
          top: position.$2 - originY,
          width: box.width,
          height: box.height,
        );
      }
    });
    return out;
  }

  /// 求某个元素的最终样式。
  ComputedStyle _compute(
    ReactElement element,
    ComputedStyle? parentStyle,
    ElementPath? parentPath,
    ElementPath? previous,
  ) {
    final ElementPath path = ElementPath(
      tag: _tagOf(element),
      classes: _classesOf(element),
      attributes: _attributesOf(element),
      parent: parentPath,
      previousSibling: previous,
    );
    return computeStyle(
      sheet: view.source.sheet,
      element: path,
      media: media,
      parentStyle: parentStyle,
      containerWidth: view.viewportWidth,
      containerHeight: view.viewportHeight,
    );
  }

  /// 递归建布局树。
  LayoutNode _layoutNode(ReactElement element, ComputedStyle style) {
    return _layoutNodeUnder(element, style, null);
  }

  /// 递归建布局树（记录父节点 id：绝对定位解算要用它判断「最近定位祖先」）。
  LayoutNode _layoutNodeUnder(
    ReactElement element,
    ComputedStyle style,
    int? parentId, {
    double? containingWidth,
    double? containingHeight,
    /// 父容器的主轴是否为 row（决定本元素 flex-basis %} 的基数轴）。
    bool? parentMainAxisIsRow,
  }) {
    final int id = _nextId++;
    _parents[id] = parentId;
    _styles[id] = style;
    _paths[id] = _pathOf(element, null, null);
    // <svg> 的尺寸来自 props（原版图标组件写死 width/height），CSS 里没有规则。
    final String tag = _tagOf(element);
    final double? svgWidth = tag == 'svg' ? _propNumber(element, 'width') : null;
    final double? svgHeight = tag == 'svg' ? _propNumber(element, 'height') : null;
    final String? text = _textOf(element);
    _texts[id] = text;
    _props[id] = _attributesOf(element);
    // 事件派发要的是**原始** props：_attributesOf 会把函数值过滤掉
    //（字符串属性表用不着函数），而命中检测恰恰只认函数。
    _rawProps[id] = element.props;
    // 本元素的**内容盒宽高**：子元素的百分比尺寸相对它求解（CSS 的包含块
    // 语义）。padding/border 在 border-box 下要先扣掉。
    //
    // 高度与宽度对称收窄：以前只算 contentWidth、containingHeight 原样透传，
    // 于是 `height: 120px` 的卡片里 `height: 100%` / `50%` 的子元素会按外层
    //（最终是视口）高度求解，尺寸离谱。显式高度（含 SVG 的 props 尺寸）收窄
    // 到本节点的内容盒；没有显式高度时才沿用外层包含块。
    // 本元素是否 row 主轴（CSS 初始值 row）：子元素的 flex-basis 百分比按它解析。
    final bool ownMainAxisIsRow = !((style.flexDirection ?? '').trim().toLowerCase())
        .startsWith('column');
    final LayoutStyle ownStyle = _layoutStyleOf(
      style,
      containingWidth: containingWidth,
      containingHeight: containingHeight,
      flexMainAxisIsRow: parentMainAxisIsRow,
    );
    final double? declaredWidth = ownStyle.width;
    final double contentWidth = declaredWidth == null
        ? (containingWidth ?? view.viewportWidth)
        : (ownStyle.boxSizingBorderBox
            ? declaredWidth - ownStyle.horizontalInsets
            : declaredWidth);
    final double? declaredHeight = svgHeight ?? ownStyle.height;
    final double contentHeight = declaredHeight == null
        ? (containingHeight ?? view.viewportHeight)
        : (ownStyle.boxSizingBorderBox
            ? declaredHeight - ownStyle.verticalInsets
            : declaredHeight);
    final List<LayoutNode> children = <LayoutNode>[];
    ElementPath? previous;
    for (final ReactElement child in element.children) {
      if (child.isText) {
        // 直接文本子节点并进父节点的内容测量（GoalBar 的文本都挂在 span 下）。
        continue;
      }
      final ComputedStyle childStyle = _compute(
        child,
        style,
        _paths[id],
        previous,
      );
      previous = _pathOf(child, null, null);
      children.add(
        _layoutNodeUnder(
          child,
          childStyle,
          id,
          containingWidth: contentWidth.clamp(0.0, double.infinity),
          containingHeight: contentHeight.clamp(0.0, double.infinity),
          // 子元素的 flex-basis 百分比看**本元素**（它的父容器）的主轴。
          parentMainAxisIsRow: ownMainAxisIsRow,
        ),
      );
    }
    final LayoutStyle layoutStyle = _layoutStyleOf(
      style,
      containingWidth: containingWidth,
      containingHeight: containingHeight,
      flexMainAxisIsRow: parentMainAxisIsRow,
    );
    if (layoutStyle.position == 'absolute') {
      _hasPositioned = true;
    }
    if (svgWidth != null) {
      layoutStyle.width = svgWidth;
      layoutStyle.height = svgHeight ?? svgWidth;
    }
    final LayoutNode node = LayoutNode(
      id: id,
      style: layoutStyle,
      children: children,
      measure: text == null ? null : _measureFor(text, style),
    );
    _nodes[id] = node;
    // 本节点的子节点绘制名次（含 absolute 子节点，见 _paintOrders 的说明）。
    final Map<int, int> orders = siblingPaintOrders(children);
    orders.forEach((int childId, int rank) => _paintOrders[childId] = rank);
    return node;
  }

  /// 元素的自身文本：文本节点取 value；元素取直接文本子节点的拼接。
  String? _textOf(ReactElement element) {
    if (element.isText) {
      final String value = element.text;
      return value.isEmpty ? null : value;
    }
    final StringBuffer buffer = StringBuffer();
    for (final ReactElement child in element.children) {
      if (child.isText) {
        buffer.write(child.text);
      }
    }
    return buffer.isEmpty ? null : buffer.toString();
  }

  /// 叶子测量：按 CSS 文本排版量出内容尺寸。
  ContentMeasure? _measureFor(String text, ComputedStyle style) {
    final ValueContext ctx = style.context;
    return (double maxWidth) {
      final TextMetrics metrics = measureText(
        TextSpec(
          text: text,
          fontSize: style.fontSize?.pxOrNull(ctx) ?? 14,
          fontWeight: style.fontWeight ?? 400,
          fontFamily: style.fontFamily,
          lineHeight: _lineHeightFactor(style),
          letterSpacing: style.letterSpacing?.pxOrNull(ctx) ?? 0,
          wordSpacing: style.wordSpacing?.pxOrNull(ctx) ?? 0,
          whiteSpace: _whiteSpace(style.whiteSpace),
          overflow: _textOverflow(style.textOverflow),
          maxLines: _maxLines(style),
        ),
        maxWidth: maxWidth.isFinite ? maxWidth : null,
      );
      return IntrinsicSize(metrics.width, metrics.height);
    };
  }

  /// ComputedStyle → LayoutStyle（flexbox + grid 需要的字段）。
  ///
  /// 这里曾经写死 `display: 'flex'`：所有非 none 的元素都被当成 flex 容器，
  /// 于是 `display: grid` 的插件界面（SettingsRoot 的面板、SidebarRoot 的三栏）
  /// 一路按 flex 排，grid-template-columns 完全被忽略。现在按 CSS 原值分派：
  /// grid / inline-grid → 'grid'（layout/grid.dart 接管），
  /// flex / inline-flex → 'flex'，其余块级 / 行内级 → 'block'
  /// （布局层只区分 grid 与「非 grid」，block 仍由 flexbox 求解器近似）。
  ///
  /// [containingWidth] / [containingHeight] 是本元素的**包含块**尺寸，百分比
  /// 尺寸（width/height/margin/padding 的 %）都按它求解，而不是按视口。
  ///
  /// 为什么不能按视口：这条路径以前一律用 view.viewportWidth 当 percentBase。
  /// 视口宽 320 时 `width: calc(100% - 56px)` 被提前算成 264px，而元素真正
  /// 所在的那一列只有 ~148px —— 于是卡片按 264px 排版、被父容器裁掉一截
  ///（TODO 面板的标题与进度文字只剩半行、目标条右侧被吃掉）。
  /// CSS 的 % 语义从来都是「相对包含块」，不是相对视口。
  LayoutStyle _layoutStyleOf(
    ComputedStyle style, {
    double? containingWidth,
    double? containingHeight,
    bool? flexMainAxisIsRow,
  }) {
    final ValueContext ctx = style.context;
    // 没有包含块时（树的根）才回退到视口，与 Web 上根元素 % 相对初始包含块一致。
    final double pctW = containingWidth ?? view.viewportWidth;
    final double pctH = containingHeight ?? view.viewportHeight;
    double dim(CssDimension? value) =>
        value?.pxOrNull(ctx, percentBase: pctW) ?? 0;
    double? opt(CssDimension? value) => value?.pxOrNull(ctx, percentBase: pctW);
    double? optV(CssDimension? value) => value?.pxOrNull(ctx, percentBase: pctH);
    final CssDimension? gap = style.gap;
    final bool borderBox = style.boxSizing != 'content-box';
    final double insetsW = dim(style.paddingLeft) + dim(style.paddingRight) +
        dim(style.borderLeftWidth) + dim(style.borderRightWidth);
    final double insetsH = dim(style.paddingTop) + dim(style.paddingBottom) +
        dim(style.borderTopWidth) + dim(style.borderBottomWidth);
    final double? declaredW = opt(style.width);
    final double? declaredH = optV(style.height);
    // 本元素自身可用于百分比 gap 的尺寸：显式尺寸优先（border-box 扣内边距），
    // 没有就退回包含块尺寸。
    final double ownWidthForPercent =
        declaredW == null ? pctW : (borderBox ? declaredW - insetsW : declaredW);
    final double ownHeightForPercent =
        declaredH == null ? pctH : (borderBox ? declaredH - insetsH : declaredH);
    final bool isGridDisplay =
        (style.display ?? '').trim().toLowerCase().endsWith('grid');
    final LayoutStyle out = LayoutStyle(
      width: opt(style.width),
      height: optV(style.height),
      minWidth: opt(style.minWidth),
      minHeight: optV(style.minHeight),
      maxWidth: opt(style.maxWidth),
      maxHeight: optV(style.maxHeight),
      aspectRatio: style.aspectRatio,
      paddingLeft: dim(style.paddingLeft),
      paddingTop: dim(style.paddingTop),
      paddingRight: dim(style.paddingRight),
      paddingBottom: dim(style.paddingBottom),
      marginLeft: dim(style.marginLeft),
      marginTop: dim(style.marginTop),
      marginRight: dim(style.marginRight),
      marginBottom: dim(style.marginBottom),
      // auto 外边距：语义是「吃掉剩余空间」，不是 0 像素。插件 CSS 里
      // `margin: 0 auto` 到处都有（目标条、TODO 面板、ChatView 列），
      // 折算成 0 会让它们全部贴左。
      marginLeftAuto: style.marginLeftIsAuto,
      marginTopAuto: style.marginTopIsAuto,
      marginRightAuto: style.marginRightIsAuto,
      marginBottomAuto: style.marginBottomIsAuto,
      borderLeft: dim(style.borderLeftWidth),
      borderTop: dim(style.borderTopWidth),
      borderRight: dim(style.borderRightWidth),
      borderBottom: dim(style.borderBottomWidth),
      display: _displayOf(style.display),
      flexDirection: style.flexDirection ?? 'row',
      flexWrap: style.flexWrap ?? 'nowrap',
      // 未声明时的取值取决于 display：
      //   * flex 容器：CSS 初始值 normal 等价 flex-start（flex.dart 的 switch 落到
      //     default）；
      //   * grid 容器：normal 等价 stretch，auto 轨道吃满剩余空间
      //     （grid.dart 的 _alignTracks 认 normal）。
      // 不能一起写成 normal —— 布局层不区分容器类型，flex 容器会跟着变。
      justifyContent: style.justifyContent ??
          (isGridDisplay ? 'normal' : 'flex-start'),
      alignItems: style.alignItems ?? 'stretch',
      alignSelf: style.alignSelf ?? 'auto',
      alignContent: style.alignContent ?? (isGridDisplay ? 'normal' : 'flex-start'),
      flexGrow: style.flexGrow ?? 0,
      flexShrink: style.flexShrink ?? 1,
      // 百分比 flex-basis 相对**容器主轴的尺寸**（CSS Flexbox 第 7.2.3 节）。
      // 主轴由**父容器**的 flex-direction 决定（本元素的 flex-direction 描述的是
      // 它自己的子项怎么排），所以由调用方按父方向传 flexMainAxisIsRow；
      // 根节点 / 父容器不是 flex 时按 CSS 初始值 row 取宽度基数。
      flexBasis: (flexMainAxisIsRow ?? true)
          ? opt(style.flexBasis)
          : optV(style.flexBasis),

      // gap 的百分比按容器的**自身**尺寸算：row-gap（块轴）用本元素高度，column-gap
      // （行内轴）用本元素宽度 —— 既不是包含块，也不是视口。
      rowGap: _gapPx(style.rowGap ?? gap, ownHeightForPercent, ctx),
      columnGap: _gapPx(style.columnGap ?? gap, ownWidthForPercent, ctx),
      position: (style.position == 'absolute' || style.position == 'fixed')
          ? 'absolute'
          : 'relative',
      boxSizingBorderBox: style.boxSizing != 'content-box',
      // ---- grid：轨道 / 放置 / 对齐 ----
      gridTemplateColumns: _tracksOf(_gridColumns(style), ctx),
      gridTemplateRows: _tracksOf(_gridRows(style), ctx),
      gridColumn: _placementOf(_gridPlacement(style, 'grid-column')),
      gridRow: _placementOf(_gridPlacement(style, 'grid-row')),
      gridAutoFlow: _gridKeyword(style, 'grid-auto-flow') ?? 'row',
      justifyItems: _gridKeyword(style, 'justify-items') ?? 'stretch',
      justifySelf: style.justifySelf ?? 'auto',
      // ---- 层叠：z-index 与层叠上下文 ----
      // z-index 只有作用在定位元素上才生效（浏览器会忽略非定位元素的 z-index），
      // 且只在最近的层叠上下文里与兄弟比较。本渲染器不重建上下文树，用两个开关表达：
      //  - zIndexApplies：这颗节点的 z-index 参与排序（原始 position 是定位元素）；
      //  - blocksZIndexPropagation：它建立层叠上下文，后代的 z-index 不再外泄。
      zIndex: style.zIndex,
      zIndexApplies: _zIndexApplies(style),
      blocksZIndexPropagation: _createsStackingContext(style),
    );
    // CSS 初始值是 row：本层若没解析出 flex-direction 也不能留空传给布局层，
    // 否则 isRowDirection 判成 false 会把 row 容器当成 column（主轴错位）。
    out.flexDirection = style.flexDirection ?? 'row';
    return out;
  }

  /// gap 的百分比按容器自身对应轴换算；null 表示未声明。
  double? _gapPx(CssDimension? value, double base, ValueContext ctx) =>
      value == null ? null : value.pxOrNull(ctx, percentBase: base) ?? 0;

  /// 该样式的 z-index 是否生效（生效才参与兄弟排序）。
  ///
  /// CSS 只认定位元素上的 z-index：position 是 relative / absolute / fixed /
  /// sticky 时生效，static 时被忽略。注意布局层的 LayoutStyle.position 把 static
  /// 也写成 'relative'（几何等价），所以这里必须看**计算样式里的原始 position**。
  bool _zIndexApplies(ComputedStyle style) {
    final String position = (style.position ?? '').trim().toLowerCase();
    final bool positioned = position == 'relative' ||
        position == 'absolute' ||
        position == 'fixed' ||
        position == 'sticky';
    return positioned && style.zIndex != null;
  }

  /// 该样式是否建立层叠上下文（决定子节点的 z-index 会不会外泄到祖先）。
  ///
  /// 规则与 CSS 一致（简化到本渲染器支持的属性）：
  ///  - position: fixed / sticky —— 恒建上下文；
  ///  - position: relative / absolute **且显式给了 z-index**（不是 auto）——
  ///    建上下文。注意「定位元素 + z-index: auto」**不**建上下文：真实插件里的
  ///    `.noticeRow { position: relative; height: 0 }` 包着
  ///    `.notice { position: absolute; z-index: 1 }`，notice 的 z-index 必须
  ///    冒到 noticeRow 的兄弟层去比较，否则浮层还是会被后面的列表盖住；
  ///  - opacity < 1 / transform / isolation: isolate —— 建上下文。
  bool _createsStackingContext(ComputedStyle style) {
    final String position = (style.position ?? '').trim().toLowerCase();
    if (position == 'fixed' || position == 'sticky') {
      return true;
    }
    if ((position == 'relative' || position == 'absolute') &&
        style.zIndex != null) {
      return true;
    }
    final double? opacity = style.opacity;
    if (opacity != null && opacity < 1) {
      return true;
    }
    if ((style.transform ?? const <CssTransformOp>[]).isNotEmpty) {
      return true;
    }
    final String? isolation = style.declarations['isolation']?.trim().toLowerCase();
    return isolation == 'isolate';
  }

  // ------------------------------------------------------------------ grid 取值
  //
  // 历史：cascade.dart 的 computeStyle() 重建 ComputedStyle 时曾漏搬
  // grid-template-* / grid-column / grid-row / grid-auto-flow / justify-items，
  // 于是 style.gridTemplateColumns 恒为空表，grid 轨道在出层叠时被丢掉。缺口已在
  // cascade.dart 补齐（computeStyle 现在逐字段透传），主路径走 style.gridXxx。
  // 下面的回退**保留**作为防御：万一将来重新出现漏搬，也能从 style.declarations
  // （层叠后的长属性原文，已做过 var() 替换与简写展开）重新解析出同样的结果 ——
  // 用的仍是 css 层自己的 parseGridTracks / CssGridPlacement.parse，语义一致。
  // 顺序是「优先解析结果，为空才回退」，所以有主路径时回退永远不触发。

  List<css.GridTrack> _gridColumns(ComputedStyle style) =>
      style.gridTemplateColumns.isNotEmpty
          ? style.gridTemplateColumns
          : css.parseGridTracks(style.declarations['grid-template-columns']);

  List<css.GridTrack> _gridRows(ComputedStyle style) =>
      style.gridTemplateRows.isNotEmpty
          ? style.gridTemplateRows
          : css.parseGridTracks(style.declarations['grid-template-rows']);

  css.CssGridPlacement? _gridPlacement(ComputedStyle style, String property) {
    if (property == 'grid-column' && style.gridColumn != null) {
      return style.gridColumn;
    }
    if (property == 'grid-row' && style.gridRow != null) {
      return style.gridRow;
    }
    return css.CssGridPlacement.parse(style.declarations[property]);
  }

  String? _gridKeyword(ComputedStyle style, String property) {
    switch (property) {
      case 'grid-auto-flow':
        return style.gridAutoFlow ?? style.declarations[property];
      case 'justify-items':
        return style.justifyItems ?? style.declarations[property];
      default:
        return style.declarations[property];
    }
  }

  /// CSS display → 布局层的 display。
  ///
  /// 布局层只用三档：'grid' / 'inline-grid' 走网格，'none' 整棵子树不参与流式
  /// 布局，其余（flex / inline-flex / block / inline / contents …）都由 flexbox
  /// 求解器近似处理 —— 它们之间的差异（块级 vs 行内级）本渲染器没有第二套
  /// 排版模型，保留 'block' 只是让语义可读、便于将来接正常流。
  String _displayOf(String? display) {
    switch ((display ?? '').trim().toLowerCase()) {
      case 'none':
        return 'none';
      case 'grid':
        return 'grid';
      case 'inline-grid':
        return 'inline-grid';
      case 'block':
      case 'inline':
      case 'inline-block':
      case 'flow-root':
      case 'contents':
        return 'block';
      default:
        // flex / inline-flex / 未声明：浏览器里 div 默认块级，但本渲染器一直按
        // flex-start 的 flex 容器处理，保持这个既有行为不变。
        return 'flex';
    }
  }

  /// css 层 GridTrack → layout 层 GridTrack（把 CssDimension 压成 px）。
  ///
  /// 换算方式与 test/layout/grid_test.dart 的 trackOf() 一致：
  /// 固定轨道用 ComputedStyle 的 ValueContext 求 px；百分比轨道把百分数原样
  /// 传给布局层（由它按容器内容盒宽度折算），其余轨道类型一对一映射。
  List<GridTrack> _tracksOf(List<css.GridTrack> tracks, ValueContext ctx) {
    final List<GridTrack> out = <GridTrack>[];
    for (final css.GridTrack track in tracks) {
      final GridTrack? converted = _trackOf(track, ctx);
      if (converted != null) {
        out.add(converted);
      }
    }
    return out;
  }

  GridTrack? _trackOf(css.GridTrack track, ValueContext ctx) {
    switch (track.kind) {
      case 'fixed':
        return GridTrack(
          kind: 'fixed',
          // calc() 里带百分比时按 0 兜底（与 grid_test 的 toPxOrZero 同义）。
          size: track.size?.toPxOrZero(ctx) ?? 0,
        );
      case 'percent':
        return GridTrack(kind: 'percent', percent: track.value);
      case 'fraction':
        return GridTrack(kind: 'fraction', fr: track.fr);
      case 'auto':
        return GridTrack.autoTrack;
      case 'minmax':
        final GridTrack? min = track.min == null ? null : _trackOf(track.min!, ctx);
        final GridTrack? max = track.max == null ? null : _trackOf(track.max!, ctx);
        if (min == null || max == null) {
          return null;
        }
        return GridTrack(kind: 'minmax', min: min, max: max);
      case 'repeat':
        final List<GridTrack> inner = _tracksOf(track.repeatTracks, ctx);
        if (inner.isEmpty) {
          return null;
        }
        return GridTrack(
          kind: 'repeat',
          repeatCount: track.repeatCount,
          tracks: inner,
        );
      case 'minContent':
      case 'maxContent':
      case 'subgrid':
        return GridTrack(kind: track.kind);
      default:
        return null;
    }
  }

  /// css 层 CssGridPlacement → layout 层 GridPlacement（1 基行号原样传）。
  ///
  /// 注意 `isAuto` 只表示「没有写显式行号」，`grid-row: span 2` 也是 isAuto，
  /// 但它的 span 必须带过去，否则跨行跨列会退化成 1。
  GridPlacement _placementOf(css.CssGridPlacement? placement) {
    if (placement == null) {
      return GridPlacement.auto;
    }
    if (placement.start == null && placement.end == null && placement.span <= 1) {
      return GridPlacement.auto;
    }
    return GridPlacement(
      start: placement.start,
      end: placement.end,
      span: placement.span,
    );
  }

  /// 把布局结果按 id 拍平成绝对坐标（相对渲染根）。
  void _collect(LayoutNode node, LayoutResult box, double originX, double originY) {
    final double absX = originX + box.x;
    final double absY = originY + box.y;
    _boxes[node.id] = box;
    _absolute[node.id] = (absX, absY);
    for (final LayoutNode child in node.children) {
      final LayoutResult? childBox = box.children[child.id];
      if (childBox == null) {
        continue;
      }
      _collect(child, childBox, absX, absY);
    }
  }

  /// 图标层：svg[data-icon] 的绝对盒子 + 图标名 + 继承来的颜色。
  final List<IconLayer> icons = <IconLayer>[];

  /// 绘制节点（递归；坐标已相对根）。
  RenderNode? _renderNode(int id) {
    final ComputedStyle? style = _styles[id];
    final (double, double)? position = _absolute[id];
    final LayoutResult? box = _boxes[id];
    if (style == null || position == null || box == null) {
      return null;
    }
    // <svg data-icon>：记下盒子，由 PluginHostView 在 Widget 树上补画路径。
    final String? iconName = _iconNameOf(id);
    if (iconName != null) {
      icons.add(IconLayer(
        name: iconName,
        x: position.$1,
        y: position.$2,
        size: box.width,
        color: _iconColorOf(id, style),
      ));
    }
    _collectTarget(id, position.$1, position.$2, box.width, box.height);
    final List<RenderNode> children = <RenderNode>[];
    for (final LayoutNode child in _nodes[id]?.children ?? const <LayoutNode>[]) {
      final RenderNode? childNode = _renderNode(child.id);
      if (childNode != null) {
        children.add(childNode);
      }
    }
    return RenderNode(
      id: id,
      x: position.$1,
      y: position.$2,
      width: box.width,
      height: box.height,
      style: _renderStyleOf(style),
      text: _texts[id],
      children: children,
      // 子节点按 DOM 顺序塞进来，绘制顺序靠 paintOrder；同一父节点下混了绝对
      // 定位子节点，所以统一从 _paintOrders 取名次（见该字段的说明）。
      paintOrder: _paintOrders[id] ?? box.paintOrder,
      pseudo: _pseudoOf(id, position.$1, position.$2, box.width, box.height),
    );
  }

  /// 元素 props 里的数值属性（svg 的 width/height）。
  double? _propNumber(ReactElement element, String key) {
    final Object? raw = element.props[key];
    if (raw is num) {
      return raw.toDouble();
    }
    if (raw is String) {
      return double.tryParse(raw);
    }
    return null;
  }

  /// svg 节点上的图标名：props['data-icon'] = "dsw-icon-goal-outline-regular"。
  /// @returns 图标几何表里的键（"goal-outline"），取不到返回 null。
  String? _iconNameOf(int id) {
    final String? icon = _props[id]?['data-icon'];
    if (icon == null) {
      return null;
    }
    // dsw-icon-<glyph>-<weight>  ->  <glyph>（本页只用 regular 描边）。
    if (!icon.startsWith('dsw-icon-')) {
      return null;
    }
    return icon.substring('dsw-icon-'.length, icon.length - '-regular'.length);
  }

  /// 图标颜色：CSS 的 currentColor 会解析成宿主 <span> 的 color，这里向上找。
  Color? _iconColorOf(int id, ComputedStyle style) {
    final CssColor? own = style.color;
    if (own != null) {
      return _color(own);
    }
    return null;
  }

  /// 判断一个 prop 值是不是「事件处理器」。
  ///
  /// 三种形状都要认：
  ///   1) 真的函数（Dart 闭包，或测试里直接塞的回调）；
  ///   2) 反序列化后的回调镜像（PluginCallback —— 它**不是** Function，
  ///      只是带 call() 的普通对象；只认 Function 会让 plugin/render
  ///      产出的元素树全部不可点）；
  ///   3) 还没反序列化的标记对象 {"__fn": "fn:N"}（raw JSON 直接喂进来时）。
  static bool _isHandlerValue(Object? value) {
    if (value is Function) {
      return true;
    }
    if (value is Map) {
      return value['__fn'] is String;
    }
    // 其它非基本类型的对象：在本层只有回调镜像会落在 on* 上。
    return value != null && value is! String && value is! num && value is! bool;
  }

  /// 收集一个元素上的交互信息作为命中目标。
  ///
  /// 为什么按「元素」而不是「Widget」派发：lib/render 只画盒子，没有 props；
  /// 而原版插件把事件挂在元素上，命中矩形就是它的布局盒子。一个元素上可能
  /// 同时挂着 onClick / onMouseEnter / onChange，所以这里按元素聚合，由
  /// [_PluginInteractionLayer] 再按事件名分派。
  void _collectTarget(int id, double x, double y, double width, double height) {
    if (view.onHit == null || width <= 0 || height <= 0) {
      return;
    }
    final Map<String, dynamic> props = _rawProps[id] ?? const <String, dynamic>{};
    final Map<String, Object?> handlers = <String, Object?>{};
    props.forEach((String name, Object? value) {
      if (!name.startsWith('on') || !_isHandlerValue(value)) {
        return;
      }
      handlers[name] = value;
    });
    final Map<String, String>? attributes = _props[id];
    final String? tooltip = attributes?['data-tooltip'];
    // 没有任何可派发的东西（无回调、无提示）就不占命中层。
    if (handlers.isEmpty && tooltip == null) {
      return;
    }
    targets.add(PluginTarget(
      id: id,
      tag: _paths[id]?.tag ?? 'div',
      x: x,
      y: y,
      width: width,
      height: height,
      handlers: handlers,
      style: _styles[id],
      value: props['value']?.toString() ?? props['defaultValue']?.toString(),
      checked: props['checked'] == true,
      disabled: props['disabled'] == true,
      inputType: props['type']?.toString(),
      tooltip: tooltip,
    ));
  }

  /// 元素的 props 快照（图标名、data-* 用）。
  final Map<int, Map<String, String>> _props = <int, Map<String, String>>{};

  /// 元素的原始 props（含函数值）：命中检测与事件派发用。
  final Map<int, Map<String, dynamic>> _rawProps = <int, Map<String, dynamic>>{};

  /// 所有可交互盒子（按绘制顺序收集，后收集的在上层）。
  final List<PluginTarget> targets = <PluginTarget>[];

  /// ::before / ::after：原版靠 .wAZXaW_bar:before 画毛玻璃底。
  List<PseudoBox> _pseudoOf(int id, double x, double y, double width, double height) {
    final ComputedStyle? base = _styles[id];
    final ElementPath? path = _paths[id];
    if (base == null || path == null) {
      return const <PseudoBox>[];
    }
    final List<PseudoBox> out = <PseudoBox>[];
    for (final String pseudo in const <String>['before', 'after']) {
      final ComputedStyle style = computeStyle(
        sheet: view.source.sheet,
        element: path,
        media: media,
        parentStyle: base,
        pseudo: pseudo,
        containerWidth: view.viewportWidth,
        containerHeight: view.viewportHeight,
      );
      final bool hasBox = style.backgroundColor != null ||
          style.backgroundImage != null ||
          style.borderTopWidth != null;
      if (!hasBox) {
        continue;
      }
      out.add(
        PseudoBox(
          side: pseudo == 'before' ? PseudoSide.before : PseudoSide.after,
          box: RenderNode(
            id: 100000 + id * 2 + (pseudo == 'before' ? 0 : 1),
            x: x,
            y: y,
            width: width,
            height: height,
            // 伪元素常写 border-radius: inherit（原版 .wAZXaW_bar:before 就是这样）；
            // css 层把 inherit 当普通值保留，不参与继承，所以这里显式回落到宿主圆角。
            style: _withRadius(_renderStyleOf(style), _radiusOf(base, base.context)),
          ),
        ),
      );
    }
    return out;
  }

  /// ComputedStyle → RenderStyle（lib/render 的输入）。
  RenderStyle _renderStyleOf(ComputedStyle style) {
    final ValueContext ctx = style.context;
    double? px(CssDimension? value) => value?.pxOrNull(ctx);
    return RenderStyle(
      backgroundColor: _color(style.backgroundColor),
      borderLeft: px(style.borderLeftWidth) ?? 0,
      borderTop: px(style.borderTopWidth) ?? 0,
      borderRight: px(style.borderRightWidth) ?? 0,
      borderBottom: px(style.borderBottomWidth) ?? 0,
      borderColor: _color(style.borderTopColor),
      borderRadius: _radiusOf(style, ctx),
      boxShadows: _shadowsOf(style, ctx),
      opacity: style.opacity ?? 1,
      clipContent: style.overflow == 'hidden' || style.overflowX == 'hidden',
      fontSize: px(style.fontSize),
      fontWeight: style.fontWeight,
      fontFamily: style.fontFamily,
      lineHeight: _lineHeightFactor(style),
      letterSpacing: px(style.letterSpacing),
      wordSpacing: px(style.wordSpacing),
      textColor: _color(style.color),
      textAlign: style.textAlign,
      whiteSpace: style.whiteSpace,
      textOverflow: style.textOverflow,
      maxLines: _maxLines(style),
      // 动效：transition / animation 声明与长属性表一起下传，渲染层按它补间。
      transitions: style.transitions,
      animations: style.animations,
      animationsEnabled: !media.prefersReducedMotion,
      declarations: style.declarations,
      context: ctx,
    );
  }
}

/// CssColor → Flutter Color。
Color? _color(CssColor? color) {
  if (color == null) {
    return null;
  }
  return Color.fromARGB(
    (color.a * 255).round().clamp(0, 255),
    color.r.clamp(0, 255),
    color.g.clamp(0, 255),
    color.b.clamp(0, 255),
  );
}

/// 四个圆角 → Flutter BorderRadius（全 0 时返回 null）。
BorderRadius? _radiusOf(ComputedStyle style, ValueContext ctx) {
  double px(CssDimension? value) => value?.pxOrNull(ctx) ?? 0;
  final double tl = px(style.borderTopLeftRadius);
  final double tr = px(style.borderTopRightRadius);
  final double br = px(style.borderBottomRightRadius);
  final double bl = px(style.borderBottomLeftRadius);
  if (tl == 0 && tr == 0 && br == 0 && bl == 0) {
    return null;
  }
  return BorderRadius.only(
    topLeft: Radius.circular(tl),
    topRight: Radius.circular(tr),
    bottomRight: Radius.circular(br),
    bottomLeft: Radius.circular(bl),
  );
}

/// box-shadow 列表 → Flutter BoxShadow（inset 由 decorations 层丢弃）。
List<BoxShadow>? _shadowsOf(ComputedStyle style, ValueContext ctx) {
  final List<CssShadow>? shadows = style.boxShadow;
  if (shadows == null || shadows.isEmpty) {
    return null;
  }
  final List<CssBoxShadow> converted = <CssBoxShadow>[];
  for (final CssShadow shadow in shadows) {
    converted.add((
      offset: Offset(
        shadow.offsetX.pxOrNull(ctx) ?? 0,
        shadow.offsetY.pxOrNull(ctx) ?? 0,
      ),
      blurRadius: shadow.blur?.pxOrNull(ctx) ?? 0,
      spreadRadius: shadow.spread?.pxOrNull(ctx) ?? 0,
      color: _color(shadow.color) ?? const Color(0x00000000),
      inset: shadow.inset,
    ));
  }
  final List<BoxShadow> out = boxShadowsFromCss(converted);
  return out.isEmpty ? null : out;
}

/// CSS 行高 → TextStyle.height 所需的倍数。
///
/// CSS 的三种写法（CSS 2.1 §10.8）：
/// * 数字 `1.5`：倍数直接用；
/// * 长度 `24px`：相对元素自身 font-size 求倍数；
/// * 百分比 `150%`：**基数是元素自身的计算 font-size**，等价于 1.5 —— 之前没给
///   percentBase，`pxOrNull` 返回 null，于是静默回退到 1.2。
double _lineHeightFactor(ComputedStyle style) {
  final double? factor = style.lineHeightFactor;
  if (factor != null && factor > 0) {
    return factor;
  }
  final double fontSize = style.fontSize?.pxOrNull(style.context) ?? 14;
  final CssDimension? lineHeight = style.lineHeight;
  if (lineHeight != null) {
    // 百分比直接就是倍数（基数 = 自身 fontSize，乘完再除回来等于它自己）。
    final double? percent = lineHeight.percent;
    if (percent != null && percent > 0) {
      return percent / 100.0;
    }
    final double? px = lineHeight.pxOrNull(style.context, percentBase: fontSize);
    if (px != null && px > 0 && fontSize > 0) {
      return px / fontSize;
    }
  }
  return 1.2;
}

/// CSS white-space → 文本层枚举。
WhiteSpace _whiteSpace(String? value) {
  switch (value) {
    case 'nowrap':
      return WhiteSpace.nowrap;
    case 'pre':
      return WhiteSpace.pre;
    case 'pre-wrap':
      return WhiteSpace.preWrap;
    case 'pre-line':
      return WhiteSpace.preLine;
    default:
      return WhiteSpace.normal;
  }
}

/// CSS text-overflow → 文本层枚举。
TextOverflowCss _textOverflow(String? value) {
  switch (value) {
    case 'ellipsis':
      return TextOverflowCss.ellipsis;
    case 'hidden':
    case 'clip':
      return TextOverflowCss.hidden;
    default:
      return TextOverflowCss.visible;
  }
}

/// -webkit-line-clamp 或「ellipsis + nowrap」→ 可见行数。
int? _maxLines(ComputedStyle style) {
  final String? clamp = style.declarations['-webkit-line-clamp'];
  if (clamp != null) {
    final int? parsed = int.tryParse(clamp.trim());
    if (parsed != null) {
      return parsed;
    }
  }
  if (style.textOverflow == 'ellipsis' && style.whiteSpace == 'nowrap') {
    return 1;
  }
  return null;
}

/// 元素的标签名（React 的 type 一律是字符串：div / span / #text / #fragment）。
String _tagOf(ReactElement element) {
  if (element.isText) {
    return '#text';
  }
  final String type = element.type;
  if (type.isEmpty || type.startsWith('#') || type.startsWith('comp:')) {
    return 'div';
  }
  return type.toLowerCase();
}

/// className → class 集合（原版用 clsx 拼，可能有多段）。
Set<String> _classesOf(ReactElement element) {
  final Object? raw = element.props['className'];
  final String text = raw == null ? '' : '$raw';
  if (text.isEmpty) {
    return const <String>{};
  }
  return <String>{
    for (final String part in text.split(RegExp(r'\s+')))
      if (part.isNotEmpty) part,
  };
}

/// 属性选择器用的属性表：原版的 data-* 全部保留。
Map<String, String> _attributesOf(ReactElement element) {
  final Map<String, String> out = <String, String>{};
  element.props.forEach((String key, Object? value) {
    if (value == null || value is Function) {
      return;
    }
    if (key == 'children' || key == 'className' || key == 'style') {
      return;
    }
    out[key] = '$value';
  });
  return out;
}

ElementPath _pathOf(ReactElement element, ElementPath? parent, ElementPath? previous) {
  return ElementPath(
    tag: _tagOf(element),
    classes: _classesOf(element),
    attributes: _attributesOf(element),
    parent: parent,
    previousSibling: previous,
  );
}

/// 插件支持的交互事件（元素 props 上的 `on*` 名 → 宿主行为）。
///
/// 原版插件用到的全集（grep ui-primitives 的 .tsx 与 packages/client/*/src/client/*.tsx）：
/// onClick / onChange / onInput / onKeyDown / onFocus / onBlur /
/// onMouseEnter / onMouseLeave / onPointerDown。宿主按这里的语义把 Flutter
/// 手势翻译成 React 合成事件对象后再回调内核。
enum PluginEvent {
  click('onClick'),
  change('onChange'),
  input('onInput'),
  keyDown('onKeyDown'),
  focus('onFocus'),
  blur('onBlur'),
  mouseEnter('onMouseEnter'),
  mouseLeave('onMouseLeave'),
  pointerDown('onPointerDown');

  const PluginEvent(this.propName);

  /// 元素 props 上的名字（也是 plugin/invoke 事件的 type 名来源）。
  final String propName;

  /// React 合成事件的 type（click / change / input / keydown …）。
  String get eventType => propName.substring(2).toLowerCase();

  /// prop 名 → 事件；不认识返回 null（未知 on* 按 click 语义兜底派发）。
  static PluginEvent? of(String propName) {
    for (final PluginEvent event in PluginEvent.values) {
      if (event.propName == propName) {
        return event;
      }
    }
    return null;
  }
}

/// 一次事件派发：命中的事件名 + 它在 props 里的值 + 盒子矩形。
///
/// 这是 [PluginHostView.onHit] 的参数类型，也是 slot 宿主唯一认的派发形状
/// （它按 payload 是否可调用决定走 plugin/invoke，回调完再重渲染）。
class PluginHit {
  const PluginHit({
    required this.handler,
    required this.payload,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.event,
  });

  /// 事件名，例如 onClick / onChange / onKeyDown。
  final String handler;

  /// props 里的值（函数或 {"__fn":...} 标记）。
  ///
  /// 真机路径上它是 [PluginEventCallback]（已带本次事件数据）；
  /// fixture / mock 直接喂 JSON 时则还是 `{"__fn": "fn:N"}`。
  final Object? payload;

  /// 本次事件的事实（type / target.value / key …）；其余路径为 null。
  final Map<String, dynamic>? event;

  /// 相对渲染根的绝对 X。
  final double x;

  /// 相对渲染根的绝对 Y。
  final double y;

  final double width;
  final double height;

  @override
  String toString() => 'PluginHit($handler @$x,$y $width x $height)';
}

/// 一个可交互盒子：元素上的函数 prop + 它在视口里的绝对矩形。
///
/// [handlers] 是「事件名 → props 里的值本体」：plugin/render 走
/// [PluginRenderBridge] 时它已经被反序列化成可调用对象（PluginCallback）；
/// 直接用 JSON 喂（fixture / mock）时则还是 `{"__fn": "fn:N"}` 这种标记对象，
/// 由派发方决定怎么调用。
class PluginTarget {
  const PluginTarget({
    required this.id,
    required this.tag,
    required this.handlers,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.tooltip,
    this.style,
    this.value,
    this.checked = false,
    this.disabled = false,
    this.inputType,
  });

  /// 元素在本次渲染里的自增 id（同一帧内稳定，用于焦点/悬停记账）。
  final int id;

  /// 标签名（input / textarea / button …）：决定宿主给它哪种输入控件。
  final String tag;

  /// 事件名 -> 回调（onClick: PluginCallback / {"__fn":...}）。
  final Map<String, Object?> handlers;

  /// 相对渲染根的绝对 X。
  final double x;

  /// 相对渲染根的绝对 Y。
  final double y;

  final double width;
  final double height;

  /// data-tooltip 文本（ui-primitives 的 Tooltip 退化后写在锚点上）。
  final String? tooltip;

  /// 计算样式：输入控件的字号/颜色/对齐从这里取，避免另起一套样式。
  final ComputedStyle? style;

  /// 受控值（input / textarea 的 value）。
  final String? value;

  /// checkbox 的 checked。
  final bool checked;

  /// disabled：命中了也不派发（与原版 disabled 语义一致）。
  final bool disabled;

  /// input 的 type（checkbox / text …）。
  final String? inputType;

  /// 有没有这个事件的处理函数。
  bool handles(PluginEvent event) => handlers.containsKey(event.propName);

  /// 某事件的处理值（没有返回 null）。
  Object? handlerOf(PluginEvent event) => handlers[event.propName];

  /// 除了 tooltip 之外是否有可派发的事件。
  bool get interactive => handlers.isNotEmpty;

  @override
  String toString() =>
      'PluginTarget(#$id $tag @$x,$y $width x $height ${handlers.keys.join(",")})';
}

/// 交互层：把宿主树上的每个可交互盒子变成本地可操作控件。
///
/// 分工：
///   * 命中矩形来自布局（与元素盒子一一对应），所以点击位置与视觉一致；
///   * 事件语义由 [PluginEvent] 定义（click / change / input / keydown /
///     focus / blur / mouseenter / mouseleave / pointerdown）；
///   * 派发给内核时构造 React 合成事件的**最小子集**（type / target.value /
///     target.checked / key / shiftKey），ui-primitives 的 shim 只读这些字段。
class _PluginInteractionLayer extends StatelessWidget {
  const _PluginInteractionLayer({required this.targets, required this.onHit});

  /// 按绘制顺序排列的可交互盒子（后收集的在上层）。
  final List<PluginTarget> targets;

  /// 命中后的派发回调（slot 宿主接到后走 plugin/invoke）。
  final void Function(PluginHit hit) onHit;

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        for (final PluginTarget target in targets)
          Positioned(
            left: target.x,
            top: target.y,
            width: target.width,
            height: target.height,
            child: _PluginTargetBox(target: target, onHit: onHit),
          ),
      ],
    );
  }
}

/// 一个可交互盒子的控件：输入控件 / 可点击控件 / 只有提示的锚点。
class _PluginTargetBox extends StatefulWidget {
  const _PluginTargetBox({required this.target, required this.onHit});

  final PluginTarget target;
  final void Function(PluginHit hit) onHit;

  @override
  State<_PluginTargetBox> createState() => _PluginTargetBoxState();
}

class _PluginTargetBoxState extends State<_PluginTargetBox> {
  final FocusNode _focus = FocusNode(debugLabel: 'plugin-target');

  PluginTarget get _target => widget.target;

  /// 是不是文本输入控件（input[type=text] / textarea）。
  bool get _isTextEditor {
    if (_target.tag == 'textarea') {
      return true;
    }
    if (_target.tag != 'input') {
      return false;
    }
    final String type = (_target.inputType ?? 'text').toLowerCase();
    return type != 'checkbox' && type != 'radio' && type != 'button' &&
        type != 'submit';
  }

  bool get _isCheckbox => _target.tag == 'input' && _target.inputType == 'checkbox';

  /// 焦点是否在宿主控件上（Focus 的 onFocusChange 与 TextField 内部会各发一次，
  /// 用这个布尔值去重，保证 onFocus/onBlur 各只派发一次）。
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.onKeyEvent = _onKeyEvent;
    // 用监听而不是外层 Focus 包一层：文本编辑器自己就持有这个 FocusNode，
    // 外层再套 Focus 会触发「把 child 变成自己的 parent」断言。
    _focus.addListener(_onFocusNodeChanged);
  }

  void _onFocusNodeChanged() {
    if (_focus.hasFocus == _focused) {
      return;
    }
    _focused = _focus.hasFocus;
    _dispatch(_focused ? PluginEvent.focus : PluginEvent.blur);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusNodeChanged);
    _focus.dispose();
    super.dispose();
  }

  /// 键盘事件：Esc / Enter / Tab / 方向键原样翻译成 React 的 key 值。
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (!_target.handles(PluginEvent.keyDown)) {
      return KeyEventResult.ignored;
    }
    final String? key = _keyName(event.logicalKey);
    if (key == null) {
      return KeyEventResult.ignored;
    }
    final HardwareKeyboard keys = HardwareKeyboard.instance;
    _dispatch(
      PluginEvent.keyDown,
      key: key,
      shift: keys.isShiftPressed,
      ctrl: keys.isControlPressed,
      alt: keys.isAltPressed,
    );
    // Esc 被插件消费掉之后不应继续冒泡（否则会退出页面）。
    return key == 'Escape' ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  /// Flutter 逻辑键 → React 的 event.key。
  static String? _keyName(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.escape) return 'Escape';
    if (key == LogicalKeyboardKey.enter) return 'Enter';
    if (key == LogicalKeyboardKey.numpadEnter) return 'Enter';
    if (key == LogicalKeyboardKey.tab) return 'Tab';
    if (key == LogicalKeyboardKey.space) return ' ';
    if (key == LogicalKeyboardKey.backspace) return 'Backspace';
    if (key == LogicalKeyboardKey.delete) return 'Delete';
    if (key == LogicalKeyboardKey.arrowLeft) return 'ArrowLeft';
    if (key == LogicalKeyboardKey.arrowRight) return 'ArrowRight';
    if (key == LogicalKeyboardKey.arrowUp) return 'ArrowUp';
    if (key == LogicalKeyboardKey.arrowDown) return 'ArrowDown';
    if (key == LogicalKeyboardKey.home) return 'Home';
    if (key == LogicalKeyboardKey.end) return 'End';
    final String character = key.keyLabel;
    return character.isEmpty ? null : character;
  }

  /// 构造 React 合成事件的最小子集并派发。
  void _dispatch(
    PluginEvent event, {
    String? value,
    bool? checked,
    String? key,
    bool shift = false,
    bool ctrl = false,
    bool alt = false,
  }) {
    if (_target.disabled || !_target.handles(event)) {
      return;
    }
    final Map<String, dynamic> target = <String, dynamic>{
      'value': value ?? _target.value ?? '',
      'checked': checked ?? _target.checked,
      'type': _target.inputType ?? _target.tag,
      'tagName': _target.tag.toUpperCase(),
    };
    final Map<String, dynamic> extra = <String, dynamic>{
      'type': event.eventType,
      'handler': event.propName,
      'target': target,
      'currentTarget': target,
      'key': key,
      'shiftKey': shift,
      'ctrlKey': ctrl,
      'altKey': alt,
      'nativeEvent': <String, dynamic>{'isComposing': false, 'keyCode': 0},
    };
    Object? payload = _target.handlerOf(event);
    if (payload is PluginCallback) {
      payload = PluginEventCallback(payload, extra);
    }
    widget.onHit(PluginHit(
      handler: event.propName,
      payload: payload,
      event: extra,
      x: _target.x,
      y: _target.y,
      width: _target.width,
      height: _target.height,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (_target.disabled) {
      return const SizedBox.shrink();
    }
    Widget box;
    if (_isTextEditor) {
      box = _buildEditor();
    } else if (_isCheckbox) {
      box = _buildCheckbox();
    } else if (_target.interactive) {
      box = _buildClickTarget();
    } else {
      box = const SizedBox.expand();
    }
    // 提示：data-tooltip 是 ui-primitives 的 Tooltip 退化后写在锚点上的。
    final String? tooltip = _target.tooltip;
    if (tooltip != null && tooltip.isNotEmpty) {
      box = Tooltip(
        message: tooltip,
        waitDuration: const Duration(milliseconds: 400),
        triggerMode: TooltipTriggerMode.longPress,
        preferBelow: false,
        child: box,
      );
    }
    return MouseRegion(
      onEnter: (_) => _dispatch(PluginEvent.mouseEnter),
      onExit: (_) => _dispatch(PluginEvent.mouseLeave),
      // 文本编辑器自己就把 _focus 交给 TextField 了：再套 Focus 会把它变成
      // 自己的父子链，断言 'child != this'。非编辑器才在这里挂焦点。
      child: _isTextEditor
          ? box
          : Focus(focusNode: _focus, canRequestFocus: true, child: box),
    );
  }

  /// 普通可点击元素：pointerdown → click。
  Widget _buildClickTarget() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) {
        _focus.requestFocus();
        _dispatch(PluginEvent.pointerDown);
      },
      onTap: () => _dispatch(PluginEvent.click),
      child: const SizedBox.expand(),
    );
  }

  /// 原生 checkbox：点击等价于 onChange(target.checked = 取反)。
  Widget _buildCheckbox() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        _focus.requestFocus();
        _dispatch(PluginEvent.change, checked: !_target.checked);
      },
      child: const SizedBox.expand(),
    );
  }

  /// 文本编辑器：每次输入立即 onInput + onChange，按键走 onKeyDown。
  Widget _buildEditor() {
    final ComputedStyle? style = _target.style;
    final ValueContext ctx = style?.context ?? const ValueContext();
    final TextStyle textStyle = TextStyle(
      color: _color(style?.color),
      fontSize: style?.fontSize?.pxOrNull(ctx) ?? 14,
      fontWeight: _fontWeightOf(style?.fontWeight),
      height: style == null ? 1.2 : _lineHeightFactor(style),
    );
    return SizedBox.expand(
      child: _PluginTextEditor(
        key: ValueKey<String>('plugin-input-${_target.id}'),
        target: _target,
        focus: _focus,
        textStyle: textStyle,
        multiline: _target.tag == 'textarea',
        onChangedText: (String text) {
          _dispatch(PluginEvent.input, value: text);
          _dispatch(PluginEvent.change, value: text);
        },
        onKey: (String key, {bool shift = false}) => _dispatch(
          PluginEvent.keyDown,
          key: key,
          shift: shift,
        ),
      ),
    );
  }
}

/// 纯文本编辑器：受控值来自插件的 props，输入先本地回显再回灌内核。
///
/// 为什么需要本地 controller：iOS/Android 的输入法合成过程（尤其中文）在
/// 每次按键都往返一次 RPC 的前提下会被打断，所以先把文本留在本地，input
/// 事件照发；内核下一次渲染带回的值如果不同（插件拒绝/规范化了输入）再覆盖。
class _PluginTextEditor extends StatefulWidget {
  const _PluginTextEditor({
    super.key,
    required this.target,
    required this.focus,
    required this.textStyle,
    required this.multiline,
    required this.onChangedText,
    required this.onKey,
  });

  final PluginTarget target;
  final FocusNode focus;
  final TextStyle textStyle;
  final bool multiline;
  final void Function(String text) onChangedText;
  final void Function(String key, {bool shift}) onKey;

  @override
  State<_PluginTextEditor> createState() => _PluginTextEditorState();
}

class _PluginTextEditorState extends State<_PluginTextEditor> {
  late final TextEditingController _controller;

  /// 最近一次由用户输入产生的文本（避免内核回灌时把光标顶到末尾）。
  String _localText = '';

  @override
  void initState() {
    super.initState();
    _localText = widget.target.value ?? '';
    _controller = TextEditingController(text: _localText);
    widget.focus.onKeyEvent = _onKeyEvent;
  }

  @override
  void didUpdateWidget(_PluginTextEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final String next = widget.target.value ?? '';
    // 只在「内核的值」与本地值不一致时回灌：一致说明是我们的输入回声。
    if (next != _localText && next != _controller.text) {
      _localText = next;
      _controller.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final String? key = _PluginTargetBoxState._keyName(event.logicalKey);
    if (key == null) {
      return KeyEventResult.ignored;
    }
    widget.onKey(key, shift: HardwareKeyboard.instance.isShiftPressed);
    // Esc 交给插件（InlineEditor 的 onCancel），不再冒泡退出页面。
    return key == 'Escape' ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      focusNode: widget.focus,
      style: widget.textStyle,
      maxLines: widget.multiline ? null : 1,
      minLines: 1,
      cursorColor: widget.textStyle.color,
      keyboardType: widget.multiline ? TextInputType.multiline : TextInputType.text,
      textInputAction:
          widget.multiline ? TextInputAction.newline : TextInputAction.done,
      decoration: const InputDecoration.collapsed(hintText: ''),
      onChanged: (String text) {
        _localText = text;
        widget.onChangedText(text);
      },
    );
  }
}

/// CSS font-weight（数字）→ Flutter FontWeight。
FontWeight _fontWeightOf(int? weight) {
  switch (weight) {
    case 100:
      return FontWeight.w100;
    case 200:
      return FontWeight.w200;
    case 300:
      return FontWeight.w300;
    case 400:
      return FontWeight.w400;
    case 500:
      return FontWeight.w500;
    case 600:
      return FontWeight.w600;
    case 700:
      return FontWeight.w700;
    case 800:
      return FontWeight.w800;
    case 900:
      return FontWeight.w900;
    default:
      return FontWeight.w400;
  }
}
/// 一个待绘制的图标：位置 + 尺寸 + 颜色 + 图标几何键。
class IconLayer {
  const IconLayer({
    required this.name,
    required this.x,
    required this.y,
    required this.size,
    required this.color,
  });

  /// 图标几何键，例如 "goal-outline"（对应 assets/plugin/icons.json 的键）。
  final String name;

  /// 相对渲染根的绝对 X。
  final double x;

  /// 相对渲染根的绝对 Y。
  final double y;

  /// 边长（原版 size prop，默认 16；GoalBar 用 14）。
  final double size;

  /// currentColor 解析出来的颜色（CSS 的 color）。
  final Color? color;
}

/// 按原版 ui-primitives/src/icons/artwork.ts:22-136 的 SVG path 画图标。
///
/// 只实现这些图标实际用到的命令：M / m、L / l、H / h、V / v、C / c、Z / z。
/// viewBox 统一是 0 0 16 16（原版图标都是 16 格），描边宽度用 1（regular）。
/// 不支持：A（圆弧）、Q / S / T、fill-rule 之外的填充规则——出现这些命令的
/// 图标会退化成只画前半段（本页用到的 7 个图标都不含）。
class _PluginIconPainter extends CustomPainter {
  const _PluginIconPainter({required this.icon, required this.icons});

  /// 要画的图标。
  final IconLayer icon;

  /// 图标几何表（assets/plugin/icons.json）。
  final Map<String, Object?> icons;

  @override
  void paint(Canvas canvas, Size size) {
    final Object? raw = icons[icon.name];
    if (raw is! Map) {
      return;
    }
    final Object? paths = raw['paths'];
    if (paths is! List) {
      return;
    }
    final double? viewBoxWidth = _viewBoxMember(raw, 2);
    final double scale = size.width / (viewBoxWidth ?? 16);
    final Paint stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = icon.color ?? const Color(0xFF61666B);
    final Paint fill = Paint()
      ..style = PaintingStyle.fill
      ..color = icon.color ?? const Color(0xFF61666B);
    canvas.save();
    canvas.scale(scale);
    for (final Object? entry in paths) {
      if (entry is! Map) {
        continue;
      }
      final Object? d = entry['d'];
      if (d is! String) {
        continue;
      }
      final Path? path = parseSvgIconPath(d);
      if (path == null) {
        // 结构不合法的 path（参数不足 / 未实现命令）：跳过该条，不打断整帧。
        continue;
      }
      final bool filled = entry['fill'] == 'currentColor';
      canvas.drawPath(path, filled ? fill : stroke);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PluginIconPainter oldDelegate) =>
      oldDelegate.icon.x != icon.x ||
      oldDelegate.icon.y != icon.y ||
      oldDelegate.icon.size != icon.size ||
      oldDelegate.icon.color != icon.color;
}

/// viewBox 的某一维（"0 0 16 16" -> 第 index 个数字）。
double? _viewBoxMember(Map<Object?, Object?> raw, int index) {
  final Object? box = raw['viewBox'];
  if (box is! String) {
    return null;
  }
  final List<String> parts = box.split(RegExp(r'[\s,]+'));
  if (index >= parts.length) {
    return null;
  }
  return double.tryParse(parts[index]);
}

/// 一个够用的 SVG path 解析器（M/L/H/V/C/S/Q/T/A/Z，绝对与相对）。
///
/// 结构不合法（参数个数不足 / 该有数字的地方读到命令字母 / 未实现的命令）时
/// 返回 null：调用方跳过这条 path，而不是让 paint() 抛异常打断整帧。
/// 以前 `number()` 直接 `tokens[i++]`：`M0 0 L` 会 RangeError、`C 1 2` 会读到
/// 下一条命令字母抛 FormatException；S/Q/T/A 又走 default 被静默跳过，图标
/// 缺笔画却毫无提示。
Path? parseSvgIconPath(String d) {
  final Path path = Path();
  final List<String> tokens = <String>[
    for (final RegExpMatch m in RegExp(r'[a-zA-Z]|-?\d*\.?\d+(?:e[-+]?\d+)?')
        .allMatches(d))
      m.group(0)!,
  ];
  double cx = 0;
  double cy = 0;
  double sx = 0;
  double sy = 0;
  // 上一个控制点（C/S 与 Q/T 的平滑反射用）与上一条命令的大写字母。
  double ctrlX = 0;
  double ctrlY = 0;
  String prev = '';
  String command = '';
  int i = 0;
  bool bad = false;

  /// 读一个数：越界或不是数字 -> 标记 bad（解析到此为止，最终返回 null）。
  double number() {
    if (i >= tokens.length) {
      bad = true;
      return 0;
    }
    final double? value = double.tryParse(tokens[i]);
    if (value == null) {
      bad = true;
      return 0;
    }
    i++;
    return value;
  }

  while (i < tokens.length && !bad) {
    if (double.tryParse(tokens[i]) == null) {
      command = tokens[i++];
    }
    final bool relative = command.toLowerCase() == command;
    final String upper = command.toUpperCase();
    switch (upper) {
      case 'M':
        final double x = number();
        final double y = number();
        cx = relative ? cx + x : x;
        cy = relative ? cy + y : y;
        path.moveTo(cx, cy);
        sx = cx;
        sy = cy;
        // 后续隐式坐标按 L 处理（SVG 规范）。
        command = relative ? 'l' : 'L';
      case 'L':
        final double x = number();
        final double y = number();
        cx = relative ? cx + x : x;
        cy = relative ? cy + y : y;
        path.lineTo(cx, cy);
      case 'H':
        final double x = number();
        cx = relative ? cx + x : x;
        path.lineTo(cx, cy);
      case 'V':
        final double y = number();
        cy = relative ? cy + y : y;
        path.lineTo(cx, cy);
      case 'C':
        final double x1 = number();
        final double y1 = number();
        final double x2 = number();
        final double y2 = number();
        final double x = number();
        final double y = number();
        if (bad) break;
        final double c1x = relative ? cx + x1 : x1;
        final double c1y = relative ? cy + y1 : y1;
        final double c2x = relative ? cx + x2 : x2;
        final double c2y = relative ? cy + y2 : y2;
        final double ex = relative ? cx + x : x;
        final double ey = relative ? cy + y : y;
        path.cubicTo(c1x, c1y, c2x, c2y, ex, ey);
        ctrlX = c2x;
        ctrlY = c2y;
        cx = ex;
        cy = ey;
      case 'S':
        final double x2 = number();
        final double y2 = number();
        final double x = number();
        final double y = number();
        if (bad) break;
        // 上一段是 C/S 才反射控制点，否则第一控制点就是当前点。
        final bool smooth = prev == 'C' || prev == 'S';
        final double c1x = smooth ? 2 * cx - ctrlX : cx;
        final double c1y = smooth ? 2 * cy - ctrlY : cy;
        final double c2x = relative ? cx + x2 : x2;
        final double c2y = relative ? cy + y2 : y2;
        final double ex = relative ? cx + x : x;
        final double ey = relative ? cy + y : y;
        path.cubicTo(c1x, c1y, c2x, c2y, ex, ey);
        ctrlX = c2x;
        ctrlY = c2y;
        cx = ex;
        cy = ey;
      case 'Q':
        final double qx = number();
        final double qy = number();
        final double x = number();
        final double y = number();
        if (bad) break;
        final double c1x = relative ? cx + qx : qx;
        final double c1y = relative ? cy + qy : qy;
        final double ex = relative ? cx + x : x;
        final double ey = relative ? cy + y : y;
        path.quadraticBezierTo(c1x, c1y, ex, ey);
        ctrlX = c1x;
        ctrlY = c1y;
        cx = ex;
        cy = ey;
      case 'T':
        final double x = number();
        final double y = number();
        if (bad) break;
        final bool smooth = prev == 'Q' || prev == 'T';
        final double qx = smooth ? 2 * cx - ctrlX : cx;
        final double qy = smooth ? 2 * cy - ctrlY : cy;
        final double ex = relative ? cx + x : x;
        final double ey = relative ? cy + y : y;
        path.quadraticBezierTo(qx, qy, ex, ey);
        ctrlX = qx;
        ctrlY = qy;
        cx = ex;
        cy = ey;
      case 'A':
        final double rx = number().abs();
        final double ry = number().abs();
        final double rotation = number();
        final double largeArc = number();
        final double sweep = number();
        final double x = number();
        final double y = number();
        if (bad) break;
        final double ex = relative ? cx + x : x;
        final double ey = relative ? cy + y : y;
        if (ex != cx || ey != cy) {
          if (rx == 0 || ry == 0) {
            path.lineTo(ex, ey);
          } else {
            // Flutter 的 rotation 就是度、clockwise 对应 sweep=1；半径不足时
            // arcToPoint 自己按规范放大。
            path.arcToPoint(
              Offset(ex, ey),
              radius: Radius.elliptical(rx, ry),
              rotation: rotation,
              largeArc: largeArc != 0,
              clockwise: sweep != 0,
            );
          }
        }
        cx = ex;
        cy = ey;
      case 'Z':
        path.close();
        cx = sx;
        cy = sy;
      default:
        // 未实现的命令：整条 path 作废（调用方跳过该图标），不能静默缺笔画。
        bad = true;
    }
    if (!bad) prev = upper;
  }
  return bad ? null : path;
}

/// 诊断入口：把一次渲染里每个节点的 LayoutStyle 关键字段打成文本行。
///
/// 与 [debugDescribeFrame] 互补：那个看几何结果，这个看「CSS 到底被搬进了
/// 布局层什么值」—— grid 的 display / 轨道 / 放置、flex 的方向都在这里，
/// 用来断言 _layoutStyleOf 的接线本身（几何算错与接线没接是两回事）。
List<String> debugDescribeLayoutStyles(
  PluginFrameSource source, {
  double viewportWidth = 360,
  double viewportHeight = 120,
}) {
  final MediaContext media = MediaContext.fromViewport(
    viewportWidth,
    viewportHeight,
    hoverHover: false,
    pointerCoarse: true,
  );
  final PluginHostView view = PluginHostView(
    source: source,
    viewportWidth: viewportWidth,
    viewportHeight: viewportHeight,
  );
  final _PaintTree paint = _PaintTree(view, media);
  final RenderNode? root = paint.build();
  if (root == null || paint.rootLayout == null) {
    return const <String>['(empty)'];
  }
  final List<String> lines = <String>[];
  void walk(LayoutNode node) {
    final LayoutStyle style = node.style;
    final List<String> cols = <String>[
      for (final GridTrack track in style.gridTemplateColumns) _trackText(track),
    ];
    final List<String> rows = <String>[
      for (final GridTrack track in style.gridTemplateRows) _trackText(track),
    ];
    lines.add('#${node.id} display=${style.display}'
        ' w=${style.width} h=${style.height}'
        ' maxW=${style.maxWidth} maxH=${style.maxHeight}'
        ' cols=[${cols.join(", ")}] rows=[${rows.join(", ")}]'
        ' col=${style.gridColumn} row=${style.gridRow}'
        ' autoFlow=${style.gridAutoFlow}'
        ' justifyItems=${style.justifyItems} justifySelf=${style.justifySelf}');
    for (final LayoutNode child in node.children) {
      walk(child);
    }
  }

  walk(paint.rootLayout!);
  return lines;
}

/// 一条轨道的紧凑文本（fixed 带 px，fraction 带 fr，minmax / repeat 递归）。
String _trackText(GridTrack track) {
  switch (track.kind) {
    case 'fixed':
      return '${track.size}px';
    case 'percent':
      return '${track.percent}%';
    case 'fraction':
      return '${track.fr}fr';
    case 'minmax':
      return 'minmax(${track.min == null ? "auto" : _trackText(track.min!)}, '
          '${track.max == null ? "auto" : _trackText(track.max!)})';
    case 'repeat':
      return 'repeat(${track.repeatCount}, '
          '${track.tracks.map(_trackText).join(" ")})';
    default:
      return track.kind;
  }
}

/// 诊断入口：把一次渲染的节点盒子与关键样式打成文本行（不建 Widget）。
///
/// 用途：布局算错了要能一眼看出是哪个盒子、哪个属性；也给单测断言用。
List<String> debugDescribeFrame(
  PluginFrameSource source, {
  double viewportWidth = 360,
  double viewportHeight = 120,
}) {
  final MediaContext media = MediaContext.fromViewport(
    viewportWidth,
    viewportHeight,
    hoverHover: false,
    pointerCoarse: true,
  );
  final PluginHostView view = PluginHostView(
    source: source,
    viewportWidth: viewportWidth,
    viewportHeight: viewportHeight,
  );
  final _PaintTree paint = _PaintTree(view, media);
  final RenderNode? root = paint.build();
  if (root == null) {
    return const <String>['(empty)'];
  }
  final List<String> lines = <String>[];
  void walk(RenderNode node, int depth) {
    final String pad = '  ' * depth;
    final String text = node.text == null ? '' : ' text="${node.text}"';
    lines.add('$pad#${node.id} ${node.x.toStringAsFixed(1)},'
        '${node.y.toStringAsFixed(1)} ${node.width.toStringAsFixed(1)}x'
        '${node.height.toStringAsFixed(1)}'
        ' bg=${node.style.backgroundColor}'
        ' fs=${node.style.fontSize} color=${node.style.textColor}'
        ' paint=${node.paintOrder}$text');
    for (final RenderNode child in node.children) {
      walk(child, depth + 1);
    }
  }

  walk(root, 0);
  for (final IconLayer icon in paint.icons) {
    lines.add('icon ${icon.name} @${icon.x.toStringAsFixed(1)},'
        '${icon.y.toStringAsFixed(1)} size=${icon.size} color=${icon.color}');
  }
  return lines;
}

/// 给伪元素补上宿主圆角（CSS 的 border-radius: inherit 没有被 css 层展开）。
RenderStyle _withRadius(RenderStyle style, BorderRadius? radius) {
  if (style.borderRadius != null || radius == null) {
    return style;
  }
  return RenderStyle(
    backgroundColor: style.backgroundColor,
    gradient: style.gradient,
    gradientAngle: style.gradientAngle,
    gradientStops: style.gradientStops,
    borderLeft: style.borderLeft,
    borderTop: style.borderTop,
    borderRight: style.borderRight,
    borderBottom: style.borderBottom,
    borderColor: style.borderColor,
    borderRadius: radius,
    boxShadows: style.boxShadows,
    opacity: style.opacity,
    clipContent: style.clipContent,
    fontSize: style.fontSize,
    fontWeight: style.fontWeight,
    fontFamily: style.fontFamily,
    lineHeight: style.lineHeight,
    letterSpacing: style.letterSpacing,
    wordSpacing: style.wordSpacing,
    textColor: style.textColor,
    textAlign: style.textAlign,
    whiteSpace: style.whiteSpace,
    textOverflow: style.textOverflow,
    maxLines: style.maxLines,
    translate: style.translate,
    scale: style.scale,
    rotate: style.rotate,
    transitions: style.transitions,
    animations: style.animations,
    animationsEnabled: style.animationsEnabled,
    declarations: style.declarations,
    context: style.context,
  );
}


