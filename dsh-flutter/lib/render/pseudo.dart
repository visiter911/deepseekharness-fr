/// 伪元素 ::before / ::after 的渲染。
///
/// CSS 里伪元素是宿主元素的**子盒子**，默认 position: static，但绝对定位后
/// 可以落在宿主盒子外（例如徽标、下划线、遮罩）。本层把它们当成宿主 Stack 的
/// 额外子层：
/// - ::before 排在文本/子节点**之前**（在下）；
/// - ::after 排在最后（在上）。
///
/// 坐标与 RenderNode 一致，使用相对根的绝对坐标；挂进宿主 Stack 时
/// 会自动减去宿主原点换算成相对偏移。
///
/// 不支持：
/// - 伪元素的 content 文本生成（本层只渲染盒子，文本由 css 层塞进
///   PseudoBox.box 的 text 字段）；
/// - ::marker、::first-line、::first-letter、::selection 等其它伪元素；
/// - 伪元素自身的 z-index 层级（只按 before → 内容 → after 的固定顺序绘制）。
library;

import 'package:material_ui/material_ui.dart';

import 'widget_builder.dart';

/// 伪元素落在宿主的哪一侧。
enum PseudoSide {
  /// ::before：内容之下。
  before,

  /// ::after：内容之上。
  after,
}

/// 一个伪元素盒子。
///
/// [box] 是一个完整的 [RenderNode]：它自带绝对坐标、尺寸与样式，
/// RenderNode.id 必须与真实节点不重复（否则 Widget key 会撞车）。
class PseudoBox {
  /// 创建一个伪元素盒子。
  const PseudoBox({required this.side, required this.box});

  /// 属于 before 还是 after。
  final PseudoSide side;

  /// 伪元素自己的盒子（绝对坐标）。
  final RenderNode box;
}

/// 伪元素层：交给宿主的 Stack 使用。
///
/// [buildBox] 由 widget_builder.dart 传入，用于递归构建伪元素的盒子 Widget
/// （伪元素自己也可以有背景、边框、文本）。返回的两个列表已经换算成
/// **相对宿主左上角**的 Positioned，直接按 before → 内容 → after 的顺序拼接即可。
({List<Widget> before, List<Widget> after}) buildPseudoLayers(
  RenderNode host,
  Widget Function(RenderNode box) buildBox,
) {
  final before = <PseudoBox>[];
  final after = <PseudoBox>[];
  for (final pseudo in host.pseudo) {
    switch (pseudo.side) {
      case PseudoSide.before:
        before.add(pseudo);
      case PseudoSide.after:
        after.add(pseudo);
    }
  }
  // 同一侧多个伪元素按 box 的 paintOrder 升序，保持与普通子节点一致的语义。
  int byPaintOrder(PseudoBox a, PseudoBox b) =>
      a.box.paintOrder.compareTo(b.box.paintOrder);
  before.sort(byPaintOrder);
  after.sort(byPaintOrder);

  Widget layer(PseudoBox pseudo) {
    final box = pseudo.box;
    return Positioned(
      left: box.x - host.x,
      top: box.y - host.y,
      width: box.width,
      height: box.height,
      child: buildBox(box),
    );
  }

  return (
    before: <Widget>[for (final pseudo in before) layer(pseudo)],
    after: <Widget>[for (final pseudo in after) layer(pseudo)],
  );
}
