import 'dart:math' as math;

import 'package:dsh_flutter/layout/flex.dart';
import 'package:dsh_flutter/layout/node.dart';
import 'package:test/test.dart';

const double _tolerance = 0.01;

LayoutNode leaf(
  int id, {
  LayoutStyle? style,
  ContentMeasure? measure,
}) =>
    LayoutNode(id: id, style: style, measure: measure);

LayoutNode box(
  int id, {
  LayoutStyle? style,
  List<LayoutNode> children = const <LayoutNode>[],
}) =>
    LayoutNode(id: id, style: style, children: children);

void expectBox(
  LayoutResult? actual, {
  required double x,
  required double y,
  required double width,
  required double height,
}) {
  expect(actual, isNotNull);
  expect(actual!.x, closeTo(x, _tolerance), reason: 'x');
  expect(actual.y, closeTo(y, _tolerance), reason: 'y');
  expect(actual.width, closeTo(width, _tolerance), reason: 'width');
  expect(actual.height, closeTo(height, _tolerance), reason: 'height');
}

/// 递归查找某个节点的布局结果（结果树按父子层级嵌套）。
LayoutResult? findResult(LayoutResult root, int id) {
  final direct = root.children[id];
  if (direct != null) return direct;
  for (final child in root.children.values) {
    final hit = findResult(child, id);
    if (hit != null) return hit;
  }
  return null;
}

LayoutStyle rowStyle({
  String justify = 'flex-start',
  String alignItems = 'flex-start',
  String wrap = 'nowrap',
  String alignContent = 'flex-start',
  double? columnGap,
  double? rowGap,
  double padding = 0,
}) =>
    LayoutStyle(
      flexDirection: 'row',
      flexWrap: wrap,
      justifyContent: justify,
      alignItems: alignItems,
      alignContent: alignContent,
      columnGap: columnGap,
      rowGap: rowGap,
      paddingLeft: padding,
      paddingTop: padding,
      paddingRight: padding,
      paddingBottom: padding,
    );

LayoutStyle columnStyle({
  String justify = 'flex-start',
  String alignItems = 'flex-start',
  String wrap = 'nowrap',
  String alignContent = 'flex-start',
  double? rowGap,
  double? columnGap,
}) =>
    LayoutStyle(
      flexDirection: 'column',
      flexWrap: wrap,
      justifyContent: justify,
      alignItems: alignItems,
      alignContent: alignContent,
      rowGap: rowGap,
      columnGap: columnGap,
    );

void main() {
  group('主轴基本尺寸', () {
    test('row：三项固定宽度按主轴排列', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(1, style: LayoutStyle(width: 10, height: 10)),
          leaf(2, style: LayoutStyle(width: 20, height: 10)),
          leaf(3, style: LayoutStyle(width: 30, height: 10)),
        ],
      );
      final result = layoutTree(root, 100, 50);
      expectBox(result, x: 0, y: 0, width: 100, height: 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 10, height: 10);
      expectBox(findResult(result, 2), x: 10, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 30, y: 0, width: 30, height: 10);
    });

    test('column：两项固定高度按主轴排列', () {
      final root = box(
        0,
        style: columnStyle(),
        children: [
          leaf(1, style: LayoutStyle(width: 50, height: 10)),
          leaf(2, style: LayoutStyle(width: 50, height: 20)),
        ],
      );
      final result = layoutTree(root, 50, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 50, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 10, width: 50, height: 20);
    });

    test('column：width auto 在默认 stretch 下撑满内容宽', () {
      final root = box(
        0,
        style: columnStyle(alignItems: 'stretch'),
        children: [leaf(1, style: LayoutStyle(height: 20))],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 20);
    });

    test('row-reverse：主轴镜像', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'row-reverse',
          alignItems: 'flex-start',
        ),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 10)),
          leaf(2, style: LayoutStyle(width: 20, height: 10)),
        ],
      );
      final result = layoutTree(root, 100, 50);
      expectBox(findResult(result, 1), x: 80, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 60, y: 0, width: 20, height: 10);
    });

    test('column-reverse：主轴镜像', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'column-reverse',
          alignItems: 'flex-start',
        ),
        children: [
          leaf(1, style: LayoutStyle(width: 10, height: 10)),
          leaf(2, style: LayoutStyle(width: 10, height: 20)),
        ],
      );
      final result = layoutTree(root, 50, 100);
      expectBox(findResult(result, 1), x: 0, y: 90, width: 10, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 70, width: 10, height: 20);
    });

    test('main axis margin 参与主轴占位', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(
              width: 20,
              height: 20,
              marginRight: 10,
            ),
          ),
          leaf(
            2,
            style: LayoutStyle(width: 20, height: 20, marginLeft: 5),
          ),
        ],
      );
      final result = layoutTree(root, 200, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 20);
      expectBox(findResult(result, 2), x: 35, y: 0, width: 20, height: 20);
    });
  });

  group('flexGrow', () {
    test('1:1 平分剩余空间', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 10, height: 10, flexGrow: 1),
          ),
          leaf(
            2,
            style: LayoutStyle(width: 10, height: 10, flexGrow: 1),
          ),
        ],
      );
      final result = layoutTree(root, 100, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 50, height: 10);
      expectBox(findResult(result, 2), x: 50, y: 0, width: 50, height: 10);
    });

    test('1:2 按比例分配', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 10, height: 10, flexGrow: 1),
          ),
          leaf(
            2,
            style: LayoutStyle(width: 10, height: 10, flexGrow: 2),
          ),
        ],
      );
      final result = layoutTree(root, 100, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 36.6667, height: 10);
      expectBox(findResult(result, 2), x: 36.6667, y: 0, width: 63.3333, height: 10);
    });

    test('grow 后受 maxWidth 夹取并冻结', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(
              width: 10,
              height: 10,
              flexGrow: 1,
              maxWidth: 30,
            ),
          ),
        ],
      );
      final result = layoutTree(root, 100, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 30, height: 10);
    });

    test('grow 时扣除 gap', () {
      final root = box(
        0,
        style: rowStyle(columnGap: 10),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 10, height: 10, flexGrow: 1),
          ),
          leaf(
            2,
            style: LayoutStyle(width: 10, height: 10, flexGrow: 1),
          ),
        ],
      );
      final result = layoutTree(root, 100, 50);
      // 可用 100 - 10(gap) - 20(base) = 70，各 +35。
      expectBox(findResult(result, 1), x: 0, y: 0, width: 45, height: 10);
      expectBox(findResult(result, 2), x: 55, y: 0, width: 45, height: 10);
    });
  });

  group('flexShrink', () {
    test('等权收缩', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(1, style: LayoutStyle(width: 100, height: 10)),
          leaf(2, style: LayoutStyle(width: 100, height: 10)),
        ],
      );
      final result = layoutTree(root, 100, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 50, height: 10);
      expectBox(findResult(result, 2), x: 50, y: 0, width: 50, height: 10);
    });

    test('按 base size 加权收缩（Yoga 语义）', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(1, style: LayoutStyle(width: 100, height: 10)),
          leaf(2, style: LayoutStyle(width: 300, height: 10)),
        ],
      );
      final result = layoutTree(root, 200, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 50, height: 10);
      expectBox(findResult(result, 2), x: 50, y: 0, width: 150, height: 10);
    });

    test('flexShrink: 0 不收缩', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 100, height: 10, flexShrink: 0),
          ),
          leaf(2, style: LayoutStyle(width: 100, height: 10)),
        ],
      );
      final result = layoutTree(root, 150, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 10);
      expectBox(findResult(result, 2), x: 100, y: 0, width: 50, height: 10);
    });

    test('收缩受 minWidth 夹取', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 100, height: 10, minWidth: 80),
          ),
          leaf(2, style: LayoutStyle(width: 100, height: 10)),
        ],
      );
      final result = layoutTree(root, 120, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 80, height: 10);
      expectBox(findResult(result, 2), x: 80, y: 0, width: 40, height: 10);
    });
  });

  group('flexBasis', () {
    test('flexBasis 优先于 width 作为 base size', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(
              width: 10,
              height: 10,
              flexBasis: 40,
              flexGrow: 1,
            ),
          ),
          leaf(
            2,
            style: LayoutStyle(
              width: 10,
              height: 10,
              flexBasis: 20,
            ),
          ),
        ],
      );
      final result = layoutTree(root, 100, 50);
      // base 40 + 20 = 60，剩余 40 全给 grow=1 的第一项。
      expectBox(findResult(result, 1), x: 0, y: 0, width: 80, height: 10);
      expectBox(findResult(result, 2), x: 80, y: 0, width: 20, height: 10);
    });
  });

  group('justifyContent', () {
    LayoutResult threeItems(String justify) {
      final root = box(
        0,
        style: rowStyle(justify: justify),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 10)),
          leaf(2, style: LayoutStyle(width: 20, height: 10)),
          leaf(3, style: LayoutStyle(width: 20, height: 10)),
        ],
      );
      return layoutTree(root, 200, 50);
    }

    test('flex-start', () {
      final result = threeItems('flex-start');
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 20, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 40, y: 0, width: 20, height: 10);
    });

    test('flex-end', () {
      final result = threeItems('flex-end');
      expectBox(findResult(result, 1), x: 140, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 160, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 180, y: 0, width: 20, height: 10);
    });

    test('center', () {
      final result = threeItems('center');
      expectBox(findResult(result, 1), x: 70, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 90, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 110, y: 0, width: 20, height: 10);
    });

    test('space-between', () {
      final result = threeItems('space-between');
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 90, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 180, y: 0, width: 20, height: 10);
    });

    test('space-around', () {
      final result = threeItems('space-around');
      expectBox(findResult(result, 1), x: 23.3333, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 90, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 156.6667, y: 0, width: 20, height: 10);
    });

    test('space-evenly', () {
      final result = threeItems('space-evenly');
      expectBox(findResult(result, 1), x: 35, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 90, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 145, y: 0, width: 20, height: 10);
    });

    test('space-between 与 gap 组合', () {
      final root = box(
        0,
        style: rowStyle(justify: 'space-between', columnGap: 10),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 10)),
          leaf(2, style: LayoutStyle(width: 20, height: 10)),
          leaf(3, style: LayoutStyle(width: 20, height: 10)),
        ],
      );
      final result = layoutTree(root, 200, 50);
      // 占用 60 + 20 = 80，剩余 120 分给两个 between。
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 90, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 180, y: 0, width: 20, height: 10);
    });

    test('column + center 在垂直方向对齐', () {
      final root = box(
        0,
        style: columnStyle(justify: 'center'),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 20)),
          leaf(2, style: LayoutStyle(width: 20, height: 20)),
        ],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 30, width: 20, height: 20);
      expectBox(findResult(result, 2), x: 0, y: 50, width: 20, height: 20);
    });
  });

  group('alignItems / alignSelf', () {
    LayoutResult single(String alignItems, String alignSelf) {
      final root = box(
        0,
        style: rowStyle(alignItems: alignItems),
        children: [
          leaf(
            1,
            style: LayoutStyle(
              width: 20,
              height: 20,
              alignSelf: alignSelf,
            ),
          ),
        ],
      );
      return layoutTree(root, 100, 100);
    }

    test('flex-start', () {
      expectBox(single('flex-start', 'auto')[1],
          x: 0, y: 0, width: 20, height: 20);
    });

    test('flex-end', () {
      expectBox(single('flex-end', 'auto')[1],
          x: 0, y: 80, width: 20, height: 20);
    });

    test('center', () {
      expectBox(single('center', 'auto')[1],
          x: 0, y: 40, width: 20, height: 20);
    });

    test('stretch 撑满交叉轴', () {
      final root = box(
        0,
        style: rowStyle(alignItems: 'stretch'),
        children: [leaf(1, style: LayoutStyle(width: 20))],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 100);
    });

    test('alignSelf 覆盖父 align-items', () {
      expectBox(single('flex-start', 'center')[1],
          x: 0, y: 40, width: 20, height: 20);
    });

    test('stretch 扣除自身交叉轴 margin', () {
      final root = box(
        0,
        style: rowStyle(alignItems: 'stretch'),
        children: [
          leaf(
            1,
            style: LayoutStyle(
              width: 20,
              marginTop: 5,
              marginBottom: 5,
            ),
          ),
        ],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 5, width: 20, height: 90);
    });
  });

  group('flexWrap', () {
    LayoutNode wrapRoot({
      String wrap = 'wrap',
      String alignContent = 'flex-start',
    }) =>
        box(
          0,
          style: rowStyle(wrap: wrap, alignContent: alignContent),
          children: [
            leaf(1, style: LayoutStyle(width: 60, height: 10)),
            leaf(2, style: LayoutStyle(width: 60, height: 10)),
            leaf(3, style: LayoutStyle(width: 40, height: 10)),
          ],
        );

    test('wrap 断成两行', () {
      final result = layoutTree(wrapRoot(), 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 60, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 10, width: 60, height: 10);
      expectBox(findResult(result, 3), x: 60, y: 10, width: 40, height: 10);
    });

    test('alignContent: space-between 分布两行', () {
      final result = layoutTree(
        wrapRoot(alignContent: 'space-between'),
        100,
        100,
      );
      expectBox(findResult(result, 1), x: 0, y: 0, width: 60, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 90, width: 60, height: 10);
      expectBox(findResult(result, 3), x: 60, y: 90, width: 40, height: 10);
    });

    test('alignContent: stretch 放大行高并拉伸子项', () {
      final root = box(
        0,
        style: rowStyle(wrap: 'wrap', alignContent: 'stretch', alignItems: 'stretch'),
        children: [
          leaf(1, style: LayoutStyle(width: 60)),
          leaf(2, style: LayoutStyle(width: 60)),
          leaf(3, style: LayoutStyle(width: 40)),
        ],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 60, height: 50);
      expectBox(findResult(result, 2), x: 0, y: 50, width: 60, height: 50);
      expectBox(findResult(result, 3), x: 60, y: 50, width: 40, height: 50);
    });

    test('wrap-reverse 交叉轴镜像', () {
      final result = layoutTree(
        wrapRoot(wrap: 'wrap-reverse', alignContent: 'flex-start'),
        100,
        100,
      );
      expectBox(findResult(result, 1), x: 0, y: 90, width: 60, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 80, width: 60, height: 10);
      expectBox(findResult(result, 3), x: 60, y: 80, width: 40, height: 10);
    });

    test('每行独立 justify-content', () {
      final root = box(
        0,
        style: rowStyle(wrap: 'wrap', justify: 'flex-end'),
        children: [
          leaf(1, style: LayoutStyle(width: 60, height: 10)),
          leaf(2, style: LayoutStyle(width: 60, height: 10)),
          leaf(3, style: LayoutStyle(width: 40, height: 10)),
        ],
      );
      final result = layoutTree(root, 100, 100);
      // 第一行只有 60 宽 -> 右对齐到 40；第二行 60 + 40 撑满。
      expectBox(findResult(result, 1), x: 40, y: 0, width: 60, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 10, width: 60, height: 10);
      expectBox(findResult(result, 3), x: 60, y: 10, width: 40, height: 10);
    });
  });

  group('gap', () {
    test('columnGap 在 row 主轴生效', () {
      final root = box(
        0,
        style: rowStyle(columnGap: 10),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 10)),
          leaf(2, style: LayoutStyle(width: 20, height: 10)),
          leaf(3, style: LayoutStyle(width: 20, height: 10)),
        ],
      );
      final result = layoutTree(root, 200, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 30, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 3), x: 60, y: 0, width: 20, height: 10);
    });

    test('rowGap 在 column 主轴生效，columnGap 影响交叉轴', () {
      final root = box(
        0,
        style: columnStyle(rowGap: 10, columnGap: 6),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 10)),
          leaf(2, style: LayoutStyle(width: 30, height: 10)),
        ],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 2), x: 0, y: 20, width: 30, height: 10);
    });
  });

  group('padding / border / box-sizing', () {
    test('四边不同的 padding 与 border 决定内容区原点', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'column',
          alignItems: 'flex-start',
          paddingLeft: 5,
          paddingTop: 10,
          paddingRight: 15,
          paddingBottom: 20,
          borderLeft: 2,
          borderTop: 3,
          borderRight: 4,
          borderBottom: 5,
        ),
        children: [leaf(1, style: LayoutStyle(width: 20, height: 10))],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(result, x: 0, y: 0, width: 100, height: 100);
      expectBox(findResult(result, 1), x: 7, y: 13, width: 20, height: 10);
    });

    test('padding / border 缩小 row 主轴的可用空间', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'row',
          paddingLeft: 5,
          paddingTop: 10,
          paddingRight: 15,
          paddingBottom: 20,
          borderLeft: 2,
          borderTop: 3,
          borderRight: 4,
          borderBottom: 5,
        ),
        children: [
          leaf(1, style: LayoutStyle(flexGrow: 1)),
          leaf(2, style: LayoutStyle(flexGrow: 1)),
        ],
      );
      final result = layoutTree(root, 100, 100);
      // 内容宽 = 100 - (5+15+2+4) = 74。
      expectBox(findResult(result, 1), x: 7, y: 13, width: 37, height: 62);
      expectBox(findResult(result, 2), x: 44, y: 13, width: 37, height: 62);
    });

    test('content-box：width 不含 padding 与 border', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(
              width: 50,
              height: 10,
              paddingLeft: 10,
              paddingRight: 10,
              borderLeft: 5,
              borderRight: 5,
              boxSizingBorderBox: false,
            ),
          ),
        ],
      );
      final result = layoutTree(root, 200, 100);
      // border-box 宽 = 50 + 20 + 10 = 80。
      expectBox(findResult(result, 1), x: 0, y: 0, width: 80, height: 10);
    });
  });

  group('min / max 约束', () {
    test('minWidth 抬升 base size', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(1, style: LayoutStyle(width: 10, height: 10, minWidth: 40)),
          leaf(2, style: LayoutStyle(width: 10, height: 10)),
        ],
      );
      final result = layoutTree(root, 200, 50);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 40, height: 10);
      expectBox(findResult(result, 2), x: 40, y: 0, width: 10, height: 10);
    });

    test('maxHeight 限制 column 主轴并触发收缩', () {
      final root = box(
        0,
        style: columnStyle(alignItems: 'stretch'),
        children: [
          leaf(1, style: LayoutStyle(height: 100, maxHeight: 40)),
          leaf(2, style: LayoutStyle(height: 30)),
        ],
      );
      final result = layoutTree(root, 100, 200);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 40);
      expectBox(findResult(result, 2), x: 0, y: 40, width: 100, height: 30);
    });

    test('容器自身受 min/max 约束', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'row',
          minWidth: 120,
          maxWidth: 180,
          minHeight: 50,
        ),
        children: [leaf(1, style: LayoutStyle(width: 10, height: 10))],
      );
      final result = layoutTree(root, 100, 40);
      expectBox(result, x: 0, y: 0, width: 120, height: 50);
    });
  });

  group('aspectRatio', () {
    test('由 width 推导 height', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 100, aspectRatio: 2),
          ),
        ],
      );
      final result = layoutTree(root, 200, 200);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 50);
    });

    test('由 height 推导 width', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            style: LayoutStyle(height: 60, aspectRatio: 2),
          ),
        ],
      );
      final result = layoutTree(root, 200, 200);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 120, height: 60);
    });

    test('column 中由 width 推导 height（aspectRatio < 1）', () {
      final root = box(
        0,
        style: columnStyle(alignItems: 'flex-start'),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 100, aspectRatio: 0.5),
          ),
        ],
      );
      final result = layoutTree(root, 200, 200);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 200);
    });
  });

  group('嵌套', () {
    test('两层：row 内嵌 column', () {
      final root = box(
        0,
        style: rowStyle(alignItems: 'stretch'),
        children: [
          box(
            1,
            style: LayoutStyle(
              flexDirection: 'column',
              width: 100,
              rowGap: 5,
            ),
            children: [
              leaf(2, style: LayoutStyle(height: 10)),
              leaf(3, style: LayoutStyle(height: 20)),
            ],
          ),
          leaf(
            4,
            style: LayoutStyle(width: 50, height: 30, flexGrow: 1),
          ),
        ],
      );
      final result = layoutTree(root, 300, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 100);
      expectBox(findResult(result, 2), x: 0, y: 0, width: 100, height: 10);
      expectBox(findResult(result, 3), x: 0, y: 15, width: 100, height: 20);
      expectBox(findResult(result, 4), x: 100, y: 0, width: 200, height: 30);
    });

    test('三层：column > row > 叶子，坐标相对父容器', () {
      final root = box(
        0,
        style: LayoutStyle(flexDirection: 'column', alignItems: 'stretch'),
        children: [
          box(
            1,
            style: LayoutStyle(
              flexDirection: 'row',
              justifyContent: 'flex-end',
              height: 40,
              paddingLeft: 10,
              paddingRight: 10,
            ),
            children: [
              leaf(2, style: LayoutStyle(width: 30, height: 20)),
              leaf(3, style: LayoutStyle(width: 20, height: 20)),
            ],
          ),
        ],
      );
      final result = layoutTree(root, 200, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 200, height: 40);
      expectBox(findResult(result, 2), x: 140, y: 0, width: 30, height: 20);
      expectBox(findResult(result, 3), x: 170, y: 0, width: 20, height: 20);
    });

    test('嵌套层的 padding 影响孙节点坐标', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          box(
            1,
            style: LayoutStyle(
              flexDirection: 'column',
              width: 100,
              height: 60,
              paddingLeft: 10,
              paddingTop: 5,
            ),
            children: [leaf(2, style: LayoutStyle(height: 10))],
          ),
        ],
      );
      final result = layoutTree(root, 200, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 60);
      expectBox(findResult(result, 2), x: 10, y: 5, width: 90, height: 10);
    });
  });

  group('两趟测量', () {
    test('叶子 measure 回调给出 base size', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(
            1,
            measure: (double maxWidth) => IntrinsicSize(
              math.min(maxWidth, 120),
              30,
            ),
          ),
        ],
      );
      final result = layoutTree(root, 300, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 120, height: 30);
    });

    test('measure 收到容器内容宽作为上限（可换行）', () {
      final root = box(
        0,
        style: columnStyle(alignItems: 'stretch'),
        children: [
          leaf(
            1,
            measure: (double maxWidth) => maxWidth < 120
                ? const IntrinsicSize(0, 60)
                : const IntrinsicSize(120, 30),
          ),
        ],
      );
      final result = layoutTree(root, 100, 200);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 60);
    });

    test('measure 随 flexGrow 分配后的最终宽度不影响自身高度来源', () {
      final root = box(
        0,
        style: rowStyle(alignItems: 'flex-start'),
        children: [
          leaf(
            1,
            style: LayoutStyle(flexGrow: 1),
            measure: (double maxWidth) => const IntrinsicSize(20, 15),
          ),
        ],
      );
      final result = layoutTree(root, 100, 100);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 100, height: 15);
    });
  });

  group('脱离流的子节点', () {
    test('absolute 与 display:none 不出现在结果里，也不占位', () {
      final root = box(
        0,
        style: rowStyle(),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 10)),
          leaf(
            2,
            style: LayoutStyle(
              width: 50,
              height: 50,
              position: 'absolute',
            ),
          ),
          leaf(
            3,
            style: LayoutStyle(
              width: 50,
              height: 50,
              display: 'none',
            ),
          ),
          leaf(4, style: LayoutStyle(width: 20, height: 10)),
        ],
      );
      final result = layoutTree(root, 200, 100);
      expect(result.children.keys.toList()..sort(), <int>[1, 4]);
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 10);
      expectBox(findResult(result, 4), x: 20, y: 0, width: 20, height: 10);
    });
  });

  group('综合', () {
    test('row 中 grow + gap + padding + min 的组合', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'row',
          alignItems: 'stretch',
          columnGap: 10,
          paddingLeft: 20,
          paddingRight: 20,
        ),
        children: [
          leaf(
            1,
            style: LayoutStyle(width: 30, minWidth: 40, flexGrow: 1),
          ),
          leaf(2, style: LayoutStyle(flexGrow: 1)),
        ],
      );
      final result = layoutTree(root, 200, 60);
      // 内容宽 160；gap 10；item1 的 base 被 minWidth 抬到 40，item2 为 0；
      // 剩余 110 按 grow 1:1 各 55 -> 95 / 55。
      expectBox(findResult(result, 1), x: 20, y: 0, width: 95, height: 60);
      expectBox(findResult(result, 2), x: 125, y: 0, width: 55, height: 60);
    });

    test('column + wrap 两行', () {
      final root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'column',
          flexWrap: 'wrap',
          alignItems: 'flex-start',
          rowGap: 5,
        ),
        children: [
          leaf(1, style: LayoutStyle(width: 20, height: 60)),
          leaf(2, style: LayoutStyle(width: 20, height: 60)),
          leaf(3, style: LayoutStyle(width: 20, height: 60)),
        ],
      );
      final result = layoutTree(root, 100, 100);
      // column + wrap：每项高 60 且 rowGap 5，100 高只能放一项，断成三行；
      // 行沿交叉轴（水平）排列，x = 0 / 20 / 40。
      expectBox(findResult(result, 1), x: 0, y: 0, width: 20, height: 60);
      expectBox(findResult(result, 2), x: 20, y: 0, width: 20, height: 60);
      expectBox(findResult(result, 3), x: 40, y: 0, width: 20, height: 60);
    });
  });
}