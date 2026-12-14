import 'package:dsh_flutter/layout/absolute.dart';
import 'package:flutter_test/flutter_test.dart';

/// 便于从解算结果里按 nodeId 取盒子的测试工具。
PositionedBox boxOf(List<PositionedBox> boxes, int id) =>
    boxes.firstWhere((b) => b.nodeId == id);

LayoutNode node(
  int id, {
  CssPosition position = CssPosition.staticPos,
  double? top,
  double? left,
  double? right,
  double? bottom,
  double? width,
  double? height,
  double intrinsicWidth = 0,
  double intrinsicHeight = 0,
  int zIndex = 0,
  double staticX = 0,
  double staticY = 0,
  List<LayoutNode> children = const [],
}) =>
    LayoutNode(
      id: id,
      position: position,
      top: top,
      left: left,
      right: right,
      bottom: bottom,
      width: width,
      height: height,
      intrinsicWidth: intrinsicWidth,
      intrinsicHeight: intrinsicHeight,
      zIndex: zIndex,
      staticX: staticX,
      staticY: staticY,
      children: children,
    );

void main() {
  group('absolute 四边组合', () {
    test('left + top + width/height 固定定位', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, left: 12, top: 34, width: 50, height: 60),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 12);
      expect(b.y, 34);
      expect(b.width, 50);
      expect(b.height, 60);
    });

    test('left + right 水平拉伸', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, left: 10, right: 30, top: 0, height: 20),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 10);
      expect(b.width, 360);
    });

    test('top + bottom 垂直拉伸', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, top: 20, bottom: 50, left: 0, width: 100),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.y, 20);
      expect(b.height, 230);
    });

    test('right + width 从左推导 x', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, right: 20, width: 100, top: 0, height: 10),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 280);
      expect(b.width, 100);
    });

    test('只有 right 时用收缩尺寸', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, right: 20, intrinsicWidth: 60, top: 0, intrinsicHeight: 15),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 320);
      expect(b.width, 60);
      expect(b.height, 15);
    });

    test('四边都给且带 width/height：left/top + 尺寸优先', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, left: 10, right: 10, top: 5, bottom: 5, width: 100, height: 50),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 10);
      expect(b.y, 5);
      expect(b.width, 100);
      expect(b.height, 50);
    });

    test('四边都给无尺寸：拉伸到包含块减去四边', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, left: 10, right: 10, top: 5, bottom: 5),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 10);
      expect(b.y, 5);
      expect(b.width, 380);
      expect(b.height, 290);
    });

    test('四边都不给：回退到 static position', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, staticX: 37, staticY: 42, intrinsicWidth: 25, intrinsicHeight: 16),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.x, 37);
      expect(b.y, 42);
      expect(b.width, 25);
      expect(b.height, 16);
    });

    test('拉伸为负数时钳制为 0', () {
      final root = node(0, width: 100, height: 100, children: [
        node(1, position: CssPosition.absolute, left: 80, right: 40, top: 0, bottom: 0),
      ]);
      final b = boxOf(resolveAbsolute(root), 1);
      expect(b.width, 0);
      expect(b.height, 100);
    });
  });

  group('包含块', () {
    test('最近定位祖先作为包含块', () {
      final root = node(0, width: 1000, height: 800, children: [
        node(1, position: CssPosition.relative, staticX: 10, staticY: 20, width: 300, height: 200, children: [
          node(2, position: CssPosition.absolute, left: 5, top: 7, width: 40, height: 30),
        ]),
      ]);
      final b = boxOf(resolveAbsolute(root), 2);
      expect(b.x, 15);
      expect(b.y, 27);
    });

    test('没有定位祖先时以根为包含块', () {
      final root = node(0, width: 1000, height: 800, children: [
        node(1, staticX: 10, staticY: 20, width: 300, height: 200, children: [
          node(2, position: CssPosition.absolute, left: 5, top: 7, width: 40, height: 30),
        ]),
      ]);
      final b = boxOf(resolveAbsolute(root), 2);
      expect(b.x, 5);
      expect(b.y, 7);
    });

    test('absolute 祖先自身也是包含块', () {
      final root = node(0, width: 1000, height: 800, children: [
        node(1, position: CssPosition.absolute, left: 100, top: 200, width: 400, height: 300, children: [
          node(2, position: CssPosition.absolute, left: 10, top: 20, width: 30, height: 40),
        ]),
      ]);
      final b = boxOf(resolveAbsolute(root), 2);
      expect(b.x, 110);
      expect(b.y, 220);
    });

    test('fixed 始终以根为包含块，忽略定位祖先', () {
      final root = node(0, width: 1000, height: 800, children: [
        node(1, position: CssPosition.relative, staticX: 50, staticY: 60, width: 200, height: 100, children: [
          node(2, position: CssPosition.fixed, left: 0, top: 0, width: 100, height: 50),
        ]),
      ]);
      final b = boxOf(resolveAbsolute(root), 2);
      expect(b.x, 0);
      expect(b.y, 0);
    });

    test('rootWidth/rootHeight 覆盖根尺寸', () {
      final root = node(0, children: [
        node(1, position: CssPosition.absolute, left: 0, right: 0, top: 0, bottom: 0),
      ]);
      final b = boxOf(resolveAbsolute(root, rootWidth: 640, rootHeight: 480), 1);
      expect(b.width, 640);
      expect(b.height, 480);
    });
  });

  group('relative 偏移', () {
    test('left/top 视觉偏移，子节点跟随', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.relative, left: 15, top: -5, staticX: 40, staticY: 40, width: 100, height: 100, children: [
          node(2, staticX: 5, staticY: 5, width: 10, height: 10),
        ]),
      ]);
      final boxes = resolveAbsolute(root);
      expect(boxOf(boxes, 1).x, 55);
      expect(boxOf(boxes, 1).y, 35);
      expect(boxOf(boxes, 2).x, 60);
      expect(boxOf(boxes, 2).y, 40);
    });
  });

  group('paint order / z-index', () {
    test('负 z-index 在普通内容之下，正的在上', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, zIndex: 1, width: 10, height: 10),
        node(2, position: CssPosition.absolute, zIndex: -1, width: 10, height: 10),
        node(3, staticX: 0, staticY: 0, width: 10, height: 10),
        node(4, position: CssPosition.absolute, zIndex: 0, width: 10, height: 10),
      ]);
      final boxes = resolveAbsolute(root);
      expect(boxes.map((b) => b.nodeId).toList(), [0, 2, 3, 4, 1]);
      expect(boxes.map((b) => b.paintOrder).toList(), [0, 1, 2, 3, 4]);
    });

    test('相同 z-index 按 DOM 顺序', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, zIndex: 5, width: 10, height: 10),
        node(2, position: CssPosition.absolute, zIndex: 5, width: 10, height: 10),
        node(3, position: CssPosition.absolute, zIndex: 5, width: 10, height: 10),
      ]);
      final order = resolveAbsolute(root).map((b) => b.nodeId).toList();
      expect(order, [0, 1, 2, 3]);
    });

    test('正 z-index 按数值升序，忽略 DOM 顺序', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, zIndex: 30, width: 10, height: 10),
        node(2, position: CssPosition.absolute, zIndex: 10, width: 10, height: 10),
        node(3, position: CssPosition.absolute, zIndex: 20, width: 10, height: 10),
      ]);
      final order = resolveAbsolute(root).map((b) => b.nodeId).toList();
      expect(order, [0, 2, 3, 1]);
    });

    test('嵌套子节点在父节点之后绘制', () {
      final root = node(0, width: 400, height: 300, children: [
        node(1, position: CssPosition.absolute, left: 0, top: 0, width: 100, height: 100, children: [
          node(2, position: CssPosition.absolute, left: 0, top: 0, width: 10, height: 10),
        ]),
        node(3, position: CssPosition.absolute, left: 0, top: 0, width: 10, height: 10, zIndex: 1),
      ]);
      final order = resolveAbsolute(root).map((b) => b.nodeId).toList();
      expect(order, [0, 1, 2, 3]);
    });
  });
}
