/// 把「绝对坐标 + 计算样式」的节点树渲染成 Flutter Widget 树。
///
/// 数据来源约定：每个节点自带**相对根（视口）的绝对** x/y/w/h，外加一份已经算好的
/// 计算样式（背景、边框、圆角、阴影、字体、transform…）。本层不读 CSS 字符串、
/// 不做布局解算，只负责「把盒子画到正确的位置和正确的顺序」。
///
/// ## 支持的 CSS 子集
/// - 绝对坐标：Stack + Positioned 逐层还原；子节点相对父节点的偏移 =
///   子绝对坐标 − 父绝对坐标，因此整棵树嵌套后仍然与绝对坐标一致。
/// - 绘制顺序：同一父节点下按 [RenderNode.paintOrder] 升序挂进 Stack，
///   负 z-index 自然排在最前（layout 层约定 paintOrder 已含 z-index 与 DOM 顺序）。
/// - 背景色 / 线性渐变 / 各边独立的边框 / 圆角 / 外阴影：见 decorations.dart。
/// - 文本：见 text_style.dart（字号、字重、行高、字距、对齐、截断、maxLines）。
/// - 伪元素 ::before / ::after：见 pseudo.dart（before 在内容之下、after 在最上层）。
/// - transform：translate / scale / rotate 组合，绕盒子中心
///   （CSS transform-origin 默认 50% 50%，与 Flutter 的 Alignment.center 一致）。
/// - opacity：整棵子树一起做透明度合成（Opacity）。
/// - overflow: hidden：Container(clipBehavior: Clip.hardEdge)，
///   带圆角时按圆角形状裁剪（与 CSS 的 overflow + border-radius 一致）。
///
/// ## 不实现 / 已知差异（明确列出）
/// - 百分比 / vw / vh / calc()：输入接口只有 double，换算由 css/layout 层负责。
/// - flex / grid / 正常流布局：本层只做绝对定位，不做流式排版。
/// - box-shadow 的 **inset（内阴影）**：Flutter 的 BoxShadow 没有内阴影概念，
///   直接丢弃（decorations.dart 里有转换函数与说明）。
/// - filter（blur/brightness…）、backdrop-filter、mask、mix-blend-mode：不实现。
/// - transform 的 matrix()/skew()/3D/perspective 与自定义 transform-origin：不实现。
/// - z-index 的层叠上下文（transform/opacity 新建 stacking context）：不重建上下文树，
///   只用 layout 层给出的 paintOrder。是否建立上下文由 ui 层适配时判定
///   （LayoutStyle.zIndexApplies / blocksZIndexPropagation），本层只按名次画。
/// - 文本的 CSS 空白折叠（white-space: normal 下连续空格合并）：不实现。
/// - 百分比圆角（border-radius: 50%）需要上层换算成具体像素。
///
/// 输入接口是**最小自洽**版本：等 lib/css + lib/layout 两条线稳定后，
/// 把 [RenderNode] / [RenderStyle] 换成它们的真实类型（字段一一对应即可），
/// 本文件其余部分不用改。
library;

import 'dart:math' as math;

import 'package:flutter/scheduler.dart' show Ticker;
import 'package:material_ui/material_ui.dart';

import '../animation/controller.dart';
import '../css/parser.dart' show CssStyleSheet;
import '../css/style.dart'
    show
        CssAnimation,
        CssDimension,
        CssShadow,
        CssTransformOp,
        CssTransition,
        parseShadows,
        parseTransform;
import '../css/value.dart' show CssColor, ValueContext, tryParseColor;
import 'decorations.dart';
import 'pseudo.dart';
import 'text_style.dart';

/// 渲染树节点。
///
/// 坐标是**相对根视口的绝对坐标**（左上角 + 尺寸），与 lib/layout 的
/// PositionedBox 一致；[children] 的顺序是 DOM 顺序，实际绘制顺序看 [paintOrder]。
///
/// TODO(css/layout): 等 lib/layout 的节点类型就绪后，把本类替换为
/// layout/absolute.dart 的 LayoutNode + PositionedBox 的组合视图，
/// 或提供一个 RenderNode.fromLayout(...) 适配器，避免两套坐标模型并存。
class RenderNode {
  const RenderNode({
    required this.id,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.style,
    this.text,
    this.children = const <RenderNode>[],
    this.paintOrder = 0,
    this.pseudo = const <PseudoBox>[],
  });

  /// 稳定标识，同时用作 Widget 的 `ValueKey('render-node-<id>')`，方便单测定位。
  final int id;

  /// 相对根视口的绝对 X。
  final double x;

  /// 相对根视口的绝对 Y。
  final double y;

  /// 盒子宽度（border box）。
  final double width;

  /// 盒子高度（border box）。
  final double height;

  /// 已算好的计算样式。
  final RenderStyle style;

  /// 文本内容；非 null 时该节点除了背景还会画一段文本。
  final String? text;

  /// 子节点（DOM 顺序）。
  final List<RenderNode> children;

  /// 同一父节点内的绘制序号，越小越先画（负 z-index 会是最小值）。
  final int paintOrder;

  /// ::before / ::after 伪元素盒子，见 pseudo.dart。
  final List<PseudoBox> pseudo;

  @override
  String toString() =>
      'RenderNode(#$id, $x,$y ${width}x$height)';
}

/// 计算样式的**最小**子集。
///
/// TODO(css/layout): 等 lib/css 层的 ComputedStyle 稳定后，用真实类型替换本类；
/// 字段保持同名同义，替换时本文件只需改 import 与几处默认值。
class RenderStyle {
  const RenderStyle({
    this.backgroundColor,
    this.gradient,
    this.gradientAngle,
    this.gradientStops,
    this.borderLeft = 0,
    this.borderTop = 0,
    this.borderRight = 0,
    this.borderBottom = 0,
    this.borderColor,
    this.borderRadius,
    this.boxShadows,
    this.opacity = 1,
    this.clipContent = false,
    this.fontSize,
    this.fontWeight,
    this.fontFamily,
    this.lineHeight,
    this.letterSpacing,
    this.wordSpacing,
    this.textColor,
    this.textAlign,
    this.whiteSpace,
    this.textOverflow,
    this.maxLines,
    this.translate,
    this.scale,
    this.rotate,
    this.transitions = const <CssTransition>[],
    this.animations = const <CssAnimation>[],
    this.animationsEnabled = true,
    this.declarations = const <String, String>{},
    this.context = const ValueContext(),
  });

  /// background-color。
  final Color? backgroundColor;

  /// background-image: linear-gradient(...)；其它 Gradient 类型原样透传。
  final Gradient? gradient;

  /// 渐变角度（CSS deg，0deg 指向正上、90deg 指向正右）。
  ///
  /// 给定它时 [gradient] 里的 begin/end 会被忽略，改由角度 + 盒子尺寸重新推导
  /// （见 decorations.dart 的 cssGradientAxis），否则非正方形盒子的渐变角度会失真。
  final double? gradientAngle;

  /// linear-gradient 的色标位置；null 表示均匀分布。
  final List<double>? gradientStops;

  /// 左边框宽度（border box 向内的宽度）。
  final double borderLeft;

  /// 上边框宽度。
  final double borderTop;

  /// 右边框宽度。
  final double borderRight;

  /// 下边框宽度。
  final double borderBottom;

  /// 四边共用颜色（CSS 的 border-color 简写）。
  final Color? borderColor;

  /// border-radius。
  final BorderRadius? borderRadius;

  /// box-shadow 的外阴影列表（spread 由 BoxShadow.spreadRadius 表达）。
  final List<BoxShadow>? boxShadows;

  /// opacity（0..1）。
  final double opacity;

  /// overflow: hidden。
  final bool clipContent;

  // ---------------------------------------------------------------- 文本相关

  /// font-size。
  final double? fontSize;

  /// font-weight 的数值形式（100..900，CSS 关键字由 css 层换算）。
  final int? fontWeight;

  /// font-family，可以是 CSS 字体栈字符串（只取第一段，见 text_style.dart）。
  final String? fontFamily;

  /// line-height 的**倍数**形式（1.5 = 1.5 × fontSize），对应 Flutter 的 TextStyle.height。
  final double? lineHeight;

  /// letter-spacing（px）。
  final double? letterSpacing;

  /// word-spacing（px）。
  final double? wordSpacing;

  /// color。
  final Color? textColor;

  /// text-align：left / right / center / justify / start / end。
  final String? textAlign;

  /// white-space：normal / nowrap / pre / pre-wrap / pre-line。
  final String? whiteSpace;

  /// text-overflow：ellipsis / clip / fade。
  final String? textOverflow;

  /// -webkit-line-clamp / max-lines。
  final int? maxLines;

  // ---------------------------------------------------------------- 变换

  /// transform: translate(...)。
  final Offset? translate;

  /// transform: scale(...)（统一缩放；非等比缩放由上层拆成两次）。
  final double? scale;

  /// transform: rotate(...)，**弧度**。CSS 的 deg 用 [radiansFromDegrees] 换算。
  final double? rotate;

  // ---------------------------------------------------------------- 动效

  /// transition 声明：属性名变化时用 Flutter 的隐式动画补间（见
  /// [buildTree] 里的 AnimatedContainer / AnimatedOpacity / TweenAnimationBuilder）。
  final List<CssTransition> transitions;

  /// animation 声明：交给 [_KeyframeAnimatedBox] 每帧重算（见 _applyKeyframePatch）。
  ///
  /// 关键帧本体从 [buildTree] 传入的 `keyframeSheet` 按名字查。
  final List<CssAnimation> animations;

  /// 是否允许播放动画（系统设置了 prefers-reduced-motion: reduce 时为 false，
  /// 元素直接落在终态）。
  final bool animationsEnabled;

  /// 该节点参与动画的长属性表（来自 ComputedStyle.declarations）。
  ///
  /// 动效引擎按这张表做插值，再把补丁映射回本类的可绘制字段，所以「哪些属性
  /// 能动」与 css 层的建模范围保持一致，不需要在渲染层另抄一份属性清单。
  final Map<String, String> declarations;

  /// 该元素的计算基准（字号 / 视口），把补丁里的长度换算成 px。
  final ValueContext context;
}

/// 角度转弧度：CSS rotate(30deg) 即 radiansFromDegrees(30)。
double radiansFromDegrees(double degrees) => degrees * math.pi / 180;

/// 把一棵绝对坐标节点树渲染成 Widget；根的尺寸由 [RenderNode.width] /
/// [RenderNode.height] 固定（即 CSS 视口大小）。
/// [keyframeSheet] 是这棵树**自己的**样式表：`@keyframes` 只存在于样式表里，
/// 而 lib/render 不认识 CssStyleSheet，所以由调用方（插件宿主）显式传入，
/// 再沿节点树传到每个动画节点。**不能用全局静态**：页面上同时有多个宿主视图
/// （多个 slot / 多个插件）时，后 build 的会把前一个的动画表覆盖掉，
/// 已经起跑的节点读到的表与它的来源也不一致。
Widget buildTree(RenderNode root, {CssStyleSheet? keyframeSheet}) {
  return SizedBox(
    width: root.width,
    height: root.height,
    child: _buildNode(root, isRoot: true, keyframeSheet: keyframeSheet),
  );
}

/// 套上 transform → opacity → 盒子本身。
///
/// 有 transition / animation 的节点在这里分叉：静态节点直接构建，动效节点包一层
/// [_AnimatedNodeBox]（用宿主自己的 Ticker 逐帧重算样式），见文件末尾的动效小节。
Widget _buildNode(
  RenderNode node, {
  bool isRoot = false,
  CssStyleSheet? keyframeSheet,
}) {
  final RenderStyle style = node.style;
  // 动效判定以声明表为准（引擎按 transition / animation 长属性求值），
  // 解析后的 transitions / animations 只作为辅助（直接构造 RenderStyle 的测试用）。
  final bool hasMotion = style.animationsEnabled &&
      (style.transitions.isNotEmpty ||
          style.animations.isNotEmpty ||
          _declaresMotion(style.declarations));
  if (!hasMotion || AnimationRuntime.staticOnly) {
    return _buildNodeBox(node, style, isRoot: isRoot, keyframeSheet: keyframeSheet);
  }
  return _AnimatedNodeBox(
    key: ValueKey<String>('render-anim-${node.id}'),
    node: node,
    isRoot: isRoot,
    style: style,
    keyframeSheet: keyframeSheet,
  );
}

/// 声明表里是否有真正生效的 transition / animation（`none` 不算）。
bool _declaresMotion(Map<String, String> declarations) {
  bool active(String name) {
    final String? raw = declarations[name]?.trim().toLowerCase();
    return raw != null && raw.isNotEmpty && raw != 'none';
  }

  return active('transition') || active('animation');
}

/// 用给定样式构建一个节点的盒子（背景/边框/文本/子树 + transform/opacity）。
///
/// [style] 一般就是 [RenderNode.style]；动效节点传的是逐帧算出来的插值样式。
Widget _buildNodeBox(
  RenderNode node,
  RenderStyle style, {
  bool isRoot = false,
  CssStyleSheet? keyframeSheet,
}) {
  final size = Size(node.width, node.height);

  // 绘制顺序：paintOrder 升序。paintOrder 已由 layout 层把 z-index 与 DOM 顺序合成好，
  // 负值（负 z-index / 背景层）自然排在最前。
  final orderedChildren = List<RenderNode>.of(node.children)
    ..sort((a, b) => a.paintOrder.compareTo(b.paintOrder));

  final pseudoLayers = buildPseudoLayers(
    node,
    (RenderNode box) => _buildNode(box, keyframeSheet: keyframeSheet),
  );

  final layers = <Widget>[
    // 各边宽度不同的边框没法用 BoxDecoration 的 Border 表达，用自绘层补在背景之上。
    if (hasAsymmetricBorder(style))
      Positioned.fill(child: buildSideBorderOverlay(style, size: size)!),
    // ::before 在内容之下。
    ...pseudoLayers.before,
    if (node.text != null)
      Positioned.fill(child: buildText(node, style: style)),
    for (final child in orderedChildren)
      Positioned(
        left: child.x - node.x,
        top: child.y - node.y,
        width: child.width,
        height: child.height,
        child: _buildNode(child, keyframeSheet: keyframeSheet),
      ),
    // ::after 在内容之上。
    ...pseudoLayers.after,
  ];

  Widget box = Container(
    key: ValueKey('render-node-${node.id}'),
    // 根节点由外层 SizedBox 给死约束，这里不再重复写尺寸。
    width: isRoot ? null : node.width,
    height: isRoot ? null : node.height,
    clipBehavior: style.clipContent ? Clip.hardEdge : Clip.none,
    decoration: fromStyle(style, size: size),
    child: Stack(
      key: ValueKey('render-stack-${node.id}'),
      clipBehavior: Clip.none,
      children: layers,
    ),
  );

  final matrix = _transformMatrix(style);
  if (matrix != null) {
    // CSS 的 transform-origin 默认在盒子中心；这里显式对齐到中心。
    box = Transform(
      transform: matrix,
      alignment: Alignment.center,
      child: box,
    );
  }
  if (style.opacity < 1) {
    box = Opacity(opacity: style.opacity.clamp(0.0, 1.0), child: box);
  }
  return box;
}

/// 组合 translate / rotate / scale。
///
/// CSS 的 transform: translate(t) rotate(r) scale(s) 在矩阵上等价于
/// T · R · S（右侧先作用于点），这里按同样的顺序右乘。
Matrix4? _transformMatrix(RenderStyle style) {
  final translate = style.translate;
  final rotate = style.rotate;
  final scale = style.scale;
  if (translate == null && rotate == null && scale == null) return null;

  final matrix = Matrix4.identity();
  if (translate != null) {
    matrix.translateByDouble(translate.dx, translate.dy, 0, 1);
  }
  if (rotate != null) matrix.rotateZ(rotate);
  if (scale != null) {
    matrix.multiply(Matrix4.diagonal3Values(scale, scale, 1));
  }
  return matrix;
}

// ---------------------------------------------------------------------------
// 动效（CSS transition / @keyframes animation）
// ---------------------------------------------------------------------------
//
// 分工：
//   * lib/animation 是纯 Dart 的引擎：给定「目标声明」与引擎时钟，算出一帧的
//     声明补丁（过渡插值 + 关键帧求值），不依赖 Flutter，可单测。
//   * 本层只做两件事：把补丁映射回 [RenderStyle] 能表达的字段（颜色、透明度、
//     transform、阴影、字号），以及用 Flutter 的 Ticker 驱动时钟逐帧重绘。
//
// 为什么用 Ticker 而不是 AnimatedContainer：一个元素上可能同时有 transition 与
// @keyframes animation，两者的进度来源不同（过渡按属性、动画按关键帧），交给
// 同一个纯 Dart 引擎算才不会互相覆盖；Ticker 只是「时间源」。

/// 渲染层的动画降级开关。
///
/// @keyframes 表**不在这里**：它随 `buildTree(keyframeSheet: …)` 按节点树传入，
/// 每个动画节点只认自己那棵树的表（多个插件视图同时渲染互不覆盖）。
/// [staticOnly] 是给截图/回归测试用的总开关：置 true 后所有节点都不播放动画，
/// 直接渲染终态，避免截出中间帧。
class AnimationRuntime {
  AnimationRuntime._();

  /// true = 完全不播放动画（测试与 prefers-reduced-motion 的兜底）。
  static bool staticOnly = false;
}

/// 带过渡/动画的节点：用 Ticker 每帧向 [StyleAnimationEngine] 要一份声明补丁，
/// 再按补丁重建盒子。
class _AnimatedNodeBox extends StatefulWidget {
  const _AnimatedNodeBox({
    super.key,
    required this.node,
    required this.isRoot,
    required this.style,
    required this.keyframeSheet,
  });

  /// 渲染节点（提供 id 与几何）。
  final RenderNode node;

  /// 是否根节点。
  final bool isRoot;

  /// 目标样式。
  final RenderStyle style;

  /// 本节点所属插件视图的样式表（只用来查 @keyframes）。
  final CssStyleSheet? keyframeSheet;

  @override
  State<_AnimatedNodeBox> createState() => _AnimatedNodeBoxState();
}

class _AnimatedNodeBoxState extends State<_AnimatedNodeBox>
    with SingleTickerProviderStateMixin {
  late final StyleAnimationEngine _engine;
  late final Ticker _ticker;

  /// Ticker 给的是「本 ticker 启动以来的时间」，这里换算成引擎时钟增量。
  Duration _lastTick = Duration.zero;

  @override
  void initState() {
    super.initState();
    _engine = StyleAnimationEngine(sheet: widget.keyframeSheet);
    _ticker = createTicker(_onTick);
    if (widget.style.animationsEnabled) {
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final Duration delta = elapsed - _lastTick;
    _lastTick = elapsed;
    if (delta <= Duration.zero) {
      return;
    }
    _engine.advance(delta);
    if (!_engine.isAnimating) {
      _ticker.stop();
      _lastTick = Duration.zero;
    }
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(_AnimatedNodeBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换样式表（同 id 的节点跨重建存活）：引擎的 @keyframes 来源跟着换。
    if (!identical(oldWidget.keyframeSheet, widget.keyframeSheet)) {
      _engine.sheet = widget.keyframeSheet;
    }
    // 新的目标样式可能重新带来动画/过渡：确保 ticker 在跑。
    if (widget.style.animationsEnabled && !_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _engine.forget(widget.node.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final RenderStyle style = widget.style;
    final Map<String, String> rendered =
        _engine.update(widget.node.id, style.declarations);
    final RenderStyle effective = _applyMotion(style, rendered, style.context);
    // 有动画在跑时每帧都会走到这里；没有动画时 ticker 已经停了，
    // 这里的取值与静态路径完全一致（补丁为空）。
    if (_engine.isAnimating &&
        widget.style.animationsEnabled &&
        !_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
    return _buildNodeBox(
      widget.node,
      effective,
      isRoot: widget.isRoot,
      keyframeSheet: widget.keyframeSheet,
    );
  }
}

/// 把引擎产出的声明补丁映射回 [RenderStyle]。
///
/// 只覆盖本层能画出来的字段：颜色、透明度、transform、阴影、字号。
/// 布局尺寸（width/height）由 layout 层决定，逐帧重排代价太大，这里不跟随过渡
/// （CSS 里 width/height 的过渡因此表现为瞬时跳变，已在文档的「已知差异」里写明）。
RenderStyle _applyMotion(
  RenderStyle base,
  Map<String, String> declarations,
  ValueContext ctx,
) {
  double? number(String name) => double.tryParse(declarations[name]?.trim() ?? '');

  double? lengthPx(String name) {
    final String? raw = declarations[name];
    if (raw == null) {
      return null;
    }
    return CssDimension.parse(raw)?.pxOrNull(ctx, percentBase: 0);
  }

  final double? opacity = number('opacity');
  final double? fontSize = lengthPx('font-size');
  final CssColor? background = _colorOrNull(declarations['background-color']);
  final CssColor? border = _colorOrNull(declarations['border-top-color']);
  final CssColor? text = _colorOrNull(declarations['color']);

  // transform：逐函数映射回 translate / rotate / scale 三个字段。
  double? scale;
  double? rotate;
  Offset? translate;
  final List<CssTransformOp>? ops = parseTransform(declarations['transform'], ctx);
  if (ops != null) {
    for (final CssTransformOp op in ops) {
      switch (op.name) {
        case 'translate':
          translate = Offset(
            op.values.isNotEmpty ? op.values[0] : 0,
            op.values.length > 1 ? op.values[1] : 0,
          );
        case 'translatex':
          translate = Offset(op.values.first, translate?.dy ?? 0);
        case 'translatey':
          translate = Offset(translate?.dx ?? 0, op.values.first);
        case 'scale':
        case 'scalex':
        case 'scaley':
          scale = op.values.first;
        case 'rotate':
          rotate = radiansFromDegrees(op.values.first);
      }
    }
  }

  final List<CssShadow>? shadows = parseShadows(declarations['box-shadow']);
  final List<BoxShadow>? boxShadows = shadows == null
      ? base.boxShadows
      : <BoxShadow>[
          for (final CssShadow shadow in shadows)
            if (!shadow.inset)
              BoxShadow(
                offset: Offset(
                  shadow.offsetX.pxOrNull(ctx, percentBase: 0) ?? 0,
                  shadow.offsetY.pxOrNull(ctx, percentBase: 0) ?? 0,
                ),
                blurRadius: shadow.blur?.pxOrNull(ctx, percentBase: 0) ?? 0,
                spreadRadius: shadow.spread?.pxOrNull(ctx, percentBase: 0) ?? 0,
                color: _colorOf(shadow.color),
              ),
        ];

  return RenderStyle(
    backgroundColor: background == null ? base.backgroundColor : _colorOf(background),
    gradient: base.gradient,
    gradientAngle: base.gradientAngle,
    gradientStops: base.gradientStops,
    borderLeft: lengthPx('border-left-width') ?? base.borderLeft,
    borderTop: lengthPx('border-top-width') ?? base.borderTop,
    borderRight: lengthPx('border-right-width') ?? base.borderRight,
    borderBottom: lengthPx('border-bottom-width') ?? base.borderBottom,
    borderColor: border == null ? base.borderColor : _colorOf(border),
    borderRadius: base.borderRadius,
    boxShadows: boxShadows,
    opacity: opacity ?? base.opacity,
    clipContent: base.clipContent,
    fontSize: fontSize ?? base.fontSize,
    fontWeight: base.fontWeight,
    fontFamily: base.fontFamily,
    lineHeight: base.lineHeight,
    letterSpacing: base.letterSpacing,
    wordSpacing: base.wordSpacing,
    textColor: text == null ? base.textColor : _colorOf(text),
    textAlign: base.textAlign,
    whiteSpace: base.whiteSpace,
    textOverflow: base.textOverflow,
    maxLines: base.maxLines,
    translate: translate ?? base.translate,
    scale: scale ?? base.scale,
    rotate: rotate ?? base.rotate,
    transitions: base.transitions,
    animations: base.animations,
    animationsEnabled: base.animationsEnabled,
  );
}

CssColor? _colorOrNull(String? raw) => raw == null ? null : tryParseColor(raw);

/// CssColor → Flutter Color（与 host_view 的同名转换一致）。
Color _colorOf(CssColor color) => Color.fromARGB(
      (color.a * 255).round().clamp(0, 255),
      color.r.clamp(0, 255),
      color.g.clamp(0, 255),
      color.b.clamp(0, 255),
    );

