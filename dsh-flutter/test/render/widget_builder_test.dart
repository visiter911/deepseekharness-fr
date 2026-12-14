import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_flutter/render/decorations.dart';
import 'package:dsh_flutter/render/pseudo.dart';
import 'package:dsh_flutter/render/text_style.dart';
import 'package:dsh_flutter/render/widget_builder.dart';

/// 包一层 MaterialApp，给 Text 提供 Directionality / DefaultTextStyle。
Future<void> pumpTree(WidgetTester tester, RenderNode root) async {
  await tester.pumpWidget(
    MaterialApp(home: Center(child: buildTree(root))),
  );
}

RenderNode node({
  required int id,
  double x = 0,
  double y = 0,
  double w = 100,
  double h = 100,
  RenderStyle? style,
  String? text,
  List<RenderNode> children = const <RenderNode>[],
  int paintOrder = 0,
  List<PseudoBox> pseudo = const <PseudoBox>[],
}) {
  return RenderNode(
    id: id,
    x: x,
    y: y,
    width: w,
    height: h,
    style: style ?? const RenderStyle(),
    text: text,
    children: children,
    paintOrder: paintOrder,
    pseudo: pseudo,
  );
}

BoxDecoration decorationOf(WidgetTester tester, int id) {
  final container = tester.widget<Container>(
    find.byKey(ValueKey('render-node-$id')),
  );
  return container.decoration! as BoxDecoration;
}

void main() {
  testWidgets('100x100 红色方块：Container 尺寸与 decoration.color 正确', (tester) async {
    await pumpTree(
      tester,
      node(id: 1, style: const RenderStyle(backgroundColor: Color(0xFFFF0000))),
    );

    final container = tester.widget<Container>(
      find.byKey(const ValueKey('render-node-1')),
    );
    expect(container.decoration, isA<BoxDecoration>());
    final deco = container.decoration! as BoxDecoration;
    expect(deco.color, const Color(0xFFFF0000));

    // 根由外层 SizedBox 定尺寸，Container 不再写 width/height。
    final box = tester.getSize(find.byKey(const ValueKey('render-node-1')));
    expect(box, const Size(100, 100));

    final rootSizedBox = tester.widget<SizedBox>(find.byType(SizedBox).first);
    expect(rootSizedBox.width, 100);
    expect(rootSizedBox.height, 100);
  });

  testWidgets('三个绝对定位子项的 Positioned 坐标正确', (tester) async {
    final root = node(
      id: 1,
      w: 300,
      h: 200,
      children: <RenderNode>[
        node(id: 2, x: 10, y: 20, w: 30, h: 40),
        node(id: 3, x: 100, y: 50, w: 60, h: 70),
        node(id: 4, x: 250, y: 150, w: 50, h: 50),
      ],
    );
    await pumpTree(tester, root);

    final positions = tester
        .widgetList<Positioned>(find.byType(Positioned))
        .toList();
    expect(positions.length, 3);

    final lefts = positions.map((p) => p.left).toList();
    final tops = positions.map((p) => p.top).toList();
    final widths = positions.map((p) => p.width).toList();
    final heights = positions.map((p) => p.height).toList();
    // 子节点相对父节点（根在 0,0），所以绝对坐标即相对偏移。
    expect(lefts, <double>[10, 100, 250]);
    expect(tops, <double>[20, 50, 150]);
    expect(widths, <double>[30, 60, 50]);
    expect(heights, <double>[40, 70, 50]);

    // 实际渲染位置也要对：根在屏幕中居中，用相对位移比较。
    final rootTopLeft = tester.getTopLeft(find.byKey(const ValueKey('render-node-1')));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('render-node-3'))) - rootTopLeft,
      const Offset(100, 50),
    );
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('render-node-4'))) - rootTopLeft,
      const Offset(250, 150),
    );
  });

  testWidgets('嵌套子节点用绝对坐标换算成相对父节点的偏移', (tester) async {
    final root = node(
      id: 1,
      x: 0,
      y: 0,
      w: 200,
      h: 200,
      children: <RenderNode>[
        node(
          id: 2,
          x: 50,
          y: 60,
          w: 100,
          h: 100,
          children: <RenderNode>[node(id: 3, x: 70, y: 90, w: 20, h: 20)],
        ),
      ],
    );
    await pumpTree(tester, root);

    final inner = tester.widget<Positioned>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('render-node-3')),
            matching: find.byType(Positioned),
          )
          .first,
    );
    expect(inner.left, 20); // 70 - 50
    expect(inner.top, 30); // 90 - 60
    expect(inner.width, 20);
    expect(inner.height, 20);
  });

  testWidgets('paintOrder 决定 Stack 子节点顺序（负值在前）', (tester) async {
    final root = node(
      id: 1,
      w: 300,
      h: 300,
      children: <RenderNode>[
        node(id: 2, x: 0, y: 0, w: 50, h: 50, paintOrder: 5),
        node(id: 3, x: 10, y: 10, w: 50, h: 50, paintOrder: -1),
        node(id: 4, x: 20, y: 20, w: 50, h: 50, paintOrder: 0),
      ],
    );
    await pumpTree(tester, root);

    final stack = tester.widget<Stack>(
      find.byKey(const ValueKey('render-stack-1')),
    );
    final keys = stack.children
        .whereType<Positioned>()
        .map((p) => p.child is Container ? (p.child as Container).key : null)
        .toList();
    expect(keys, <Key>[
      const ValueKey('render-node-3'),
      const ValueKey('render-node-4'),
      const ValueKey('render-node-2'),
    ]);
  });

  testWidgets('文本节点：字号 / 颜色 / 行高 / 字重正确', (tester) async {
    await pumpTree(
      tester,
      node(
        id: 1,
        text: 'Hello',
        style: const RenderStyle(
          fontSize: 14,
          fontWeight: 500,
          lineHeight: 1.5,
          textColor: Color(0xFF112233),
        ),
      ),
    );

    final text = tester.widget<Text>(
      find.byKey(const ValueKey('render-text-1')),
    );
    expect(text.data, 'Hello');
    expect(text.style!.fontSize, 14);
    expect(text.style!.color, const Color(0xFF112233));
    expect(text.style!.height, 1.5);
    expect(text.style!.fontWeight, FontWeight.w500);
  });

  testWidgets('文本对齐 / 截断 / maxLines / nowrap 生效', (tester) async {
    await pumpTree(
      tester,
      node(
        id: 1,
        text: 'A very long line of text',
        style: const RenderStyle(
          textAlign: 'center',
          textOverflow: 'ellipsis',
          whiteSpace: 'nowrap',
          maxLines: 1,
          fontSize: 12,
        ),
      ),
    );

    final text = tester.widget<Text>(
      find.byKey(const ValueKey('render-text-1')),
    );
    expect(text.textAlign, TextAlign.center);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(text.softWrap, isFalse);
    expect(text.maxLines, 1);
  });

  testWidgets('圆角与等宽边框写进 BoxDecoration', (tester) async {
    await pumpTree(
      tester,
      node(
        id: 1,
        style: RenderStyle(
          backgroundColor: const Color(0xFF00FF00),
          borderRadius: BorderRadius.circular(12),
          borderLeft: 2,
          borderTop: 2,
          borderRight: 2,
          borderBottom: 2,
          borderColor: const Color(0xFF0000FF),
        ),
      ),
    );

    final deco = decorationOf(tester, 1);
    expect(deco.borderRadius, BorderRadius.circular(12));
    expect(deco.border, isA<Border>());
    final border = deco.border! as Border;
    expect(border.top.width, 2);
    expect(border.top.color, const Color(0xFF0000FF));
    expect(border.left.color, const Color(0xFF0000FF));
  });

  testWidgets('阴影存在且 inset 被丢弃', (tester) async {
    final shadows = boxShadowsFromCss(<CssBoxShadow>[
      (
        offset: const Offset(0, 2),
        blurRadius: 4,
        spreadRadius: 1,
        color: const Color(0x33000000),
        inset: false,
      ),
      (
        offset: Offset.zero,
        blurRadius: 8,
        spreadRadius: 0,
        color: const Color(0x55000000),
        inset: true,
      ),
    ]);
    expect(shadows.length, 1);
    expect(shadows.single.offset, const Offset(0, 2));
    expect(shadows.single.blurRadius, 4);
    expect(shadows.single.spreadRadius, 1);
    expect(boxShadowFromCss(inset: true), isNull);

    await pumpTree(
      tester,
      node(id: 1, style: RenderStyle(boxShadows: shadows)),
    );
    final deco = decorationOf(tester, 1);
    expect(deco.boxShadow, isNotNull);
    expect(deco.boxShadow!.length, 1);
  });

  testWidgets('不等宽边框走 CustomPaint 自绘层', (tester) async {
    await pumpTree(
      tester,
      node(
        id: 1,
        style: const RenderStyle(
          borderLeft: 4,
          borderTop: 1,
          borderRight: 1,
          borderBottom: 1,
          borderColor: Color(0xFF333333),
        ),
      ),
    );

    final deco = decorationOf(tester, 1);
    // 等宽边框由自绘层负责，BoxDecoration 不再重复画。
    expect(deco.border, isNull);

    final painted = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byKey(const ValueKey('render-node-1')),
        matching: find.byType(CustomPaint),
      ),
    );
    final painter = painted.painter;
    expect(painter, isA<SideBorderPainter>());
    final side = painter! as SideBorderPainter;
    expect(side.left, 4);
    expect(side.top, 1);
    expect(side.color, const Color(0xFF333333));
  });

  testWidgets('CSS 90deg 线性渐变换算成从左到右', (tester) async {
    final axis = cssGradientAxis(90, const Size(100, 100));
    expect(axis.begin.x, closeTo(-1, 1e-9));
    expect(axis.begin.y, closeTo(0, 1e-9));
    expect(axis.end.x, closeTo(1, 1e-9));
    expect(axis.end.y, closeTo(0, 1e-9));

    // 0deg 在 CSS 是「从下往上」，即 begin 在底部。
    final up = cssGradientAxis(0, const Size(100, 100));
    expect(up.begin.y, closeTo(1, 1e-9));
    expect(up.end.y, closeTo(-1, 1e-9));

    await pumpTree(
      tester,
      node(
        id: 1,
        style: RenderStyle(
          gradient: const LinearGradient(
            colors: <Color>[Color(0xFFFF0000), Color(0xFF0000FF)],
          ),
          gradientAngle: 90,
        ),
      ),
    );
    final deco = decorationOf(tester, 1);
    final gradient = deco.gradient! as LinearGradient;
    expect(gradient.colors, <Color>[const Color(0xFFFF0000), const Color(0xFF0000FF)]);
    expect((gradient.begin as Alignment).x, closeTo(-1, 1e-9));
    expect((gradient.end as Alignment).x, closeTo(1, 1e-9));
  });

  testWidgets('opacity 包一层 Opacity', (tester) async {
    await pumpTree(
      tester,
      node(id: 1, style: const RenderStyle(opacity: 0.5)),
    );
    await tester.pump();
    final opacity = tester.widget<Opacity>(find.byType(Opacity).first);
    expect(opacity.opacity, 0.5);
  });

  testWidgets('transform 的 translate 作用在盒子上', (tester) async {
    await pumpTree(
      tester,
      node(
        id: 1,
        x: 0,
        y: 0,
        w: 50,
        h: 50,
        style: const RenderStyle(translate: Offset(20, 10)),
      ),
    );
    final transform = tester.widget<Transform>(find.byType(Transform).first);
    expect(transform.alignment, Alignment.center);
    // 平移矩阵：第 12/13 项是 tx/ty。
    expect(transform.transform.storage[12], 20);
    expect(transform.transform.storage[13], 10);
  });

  testWidgets('::before 在内容之下、::after 在上层', (tester) async {
    final root = node(
      id: 1,
      w: 100,
      h: 100,
      style: const RenderStyle(backgroundColor: Color(0xFFFFFFFF)),
      text: 'content',
      pseudo: <PseudoBox>[
        PseudoBox(
          side: PseudoSide.before,
          box: node(id: 2, w: 100, h: 10, style: const RenderStyle(backgroundColor: Color(0xFF00FF00))),
        ),
        PseudoBox(
          side: PseudoSide.after,
          box: node(id: 3, x: 0, y: 90, w: 100, h: 10, style: const RenderStyle(backgroundColor: Color(0xFFFF0000))),
        ),
      ],
    );
    await pumpTree(tester, root);

    final stack = tester.widget<Stack>(
      find.byKey(const ValueKey('render-stack-1')),
    );
    final children = stack.children;
    final beforeIndex = children.indexWhere(
      (w) =>
          w is Positioned &&
          w.child is Container &&
          (w.child as Container).key == const ValueKey('render-node-2'),
    );
    final textIndex = children.indexWhere(
      (w) => w is Positioned && w.child is Text,
    );
    final afterIndex = children.indexWhere(
      (w) =>
          w is Positioned &&
          w.child is Container &&
          (w.child as Container).key == const ValueKey('render-node-3'),
    );
    expect(beforeIndex, greaterThanOrEqualTo(0));
    expect(textIndex, greaterThan(beforeIndex));
    expect(afterIndex, greaterThan(textIndex));

    // 伪元素坐标换算成相对宿主的偏移。
    final afterPositioned = children[afterIndex] as Positioned;
    expect(afterPositioned.top, 90);
  });

  testWidgets('clipContent 映射成 Clip.hardEdge', (tester) async {
    await pumpTree(
      tester,
      node(id: 1, style: const RenderStyle(clipContent: true)),
    );
    final container = tester.widget<Container>(
      find.byKey(const ValueKey('render-node-1')),
    );
    expect(container.clipBehavior, Clip.hardEdge);
    final stack = tester.widget<Stack>(
      find.byKey(const ValueKey('render-stack-1')),
    );
    // 内层 Stack 不裁剪，裁剪由外层 Container 负责（避免与圆角冲突）。
    expect(stack.clipBehavior, Clip.none);
  });

  test('fontWeightFromCss 按百位档位吸附', () {
    expect(fontWeightFromCss(100), FontWeight.w100);
    expect(fontWeightFromCss(500), FontWeight.w500);
    expect(fontWeightFromCss(350), FontWeight.w400);
    expect(fontWeightFromCss(550), FontWeight.w600);
    expect(fontWeightFromCss(1000), FontWeight.w900);
    expect(fontWeightFromCss(null), isNull);
  });

  test('fontFamilyFromCss 取栈首并处理泛型族', () {
    expect(fontFamilyFromCss('monospace'), 'monospace');
    expect(
      fontFamilyFromCss('"PingFang SC", sans-serif'),
      'PingFang SC',
    );
    expect(fontFamilyFromCss('sans-serif'), isNull);
    expect(fontFamilyFromCss('-apple-system, system-ui'), isNull);
    expect(fontFamilyFromCss(''), isNull);
    expect(fontFamilyFromCss(null), isNull);
  });

  test('text-align / text-overflow / white-space 映射', () {
    expect(textAlignFromCss('center'), TextAlign.center);
    expect(textAlignFromCss('justify'), TextAlign.justify);
    expect(textAlignFromCss('start'), TextAlign.start);
    expect(textAlignFromCss('nonsense'), isNull);

    expect(textOverflowFromCss('ellipsis'), TextOverflow.ellipsis);
    expect(textOverflowFromCss('clip'), TextOverflow.clip);
    expect(textOverflowFromCss(null), isNull);

    expect(softWrapFromCss('nowrap'), isFalse);
    expect(softWrapFromCss('pre'), isFalse);
    expect(softWrapFromCss('pre-wrap'), isTrue);
    expect(softWrapFromCss(null), isTrue);
  });

  test('fromCss 直通文本字段', () {
    final style = fromCss(
      const RenderStyle(
        fontSize: 16,
        fontWeight: 700,
        lineHeight: 1.25,
        letterSpacing: 0.5,
        wordSpacing: 2,
        textColor: Color(0xFFABCDEF),
      ),
    );
    expect(style.fontSize, 16);
    expect(style.fontWeight, FontWeight.w700);
    expect(style.height, 1.25);
    expect(style.letterSpacing, 0.5);
    expect(style.wordSpacing, 2);
    expect(style.color, const Color(0xFFABCDEF));
  });
}
