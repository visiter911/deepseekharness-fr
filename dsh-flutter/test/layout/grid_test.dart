import 'package:dsh_flutter/css/parser.dart' show CssParser;
import 'package:dsh_flutter/css/style.dart' as css;
import 'package:dsh_flutter/css/value.dart' as cssv;
import 'package:dsh_flutter/layout/flex.dart';
import 'package:dsh_flutter/layout/grid.dart';
import 'package:dsh_flutter/layout/node.dart';
import 'package:test/test.dart';

const double _tolerance = 0.01;

/// 换算基准（与 ComputedStyle.empty.context 一致）。
const cssv.ValueContext styleContext = cssv.ValueContext();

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

/// 只给高度的叶子：宽度 auto，在 grid 里会被 stretch 撑满整个格子。
LayoutNode fillLeaf(int id, {double height = 10}) =>
    leaf(id, style: LayoutStyle(height: height));

/// 固定尺寸叶子。
LayoutNode fixedLeaf(int id, double width, double height) => leaf(
      id,
      style: LayoutStyle(width: width, height: height),
    );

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

/// 递归查找某个节点的布局结果。
LayoutResult? findResult(LayoutResult root, int id) {
  final LayoutResult? direct = root.children[id];
  if (direct != null) {
    return direct;
  }
  for (final LayoutResult child in root.children.values) {
    final LayoutResult? hit = findResult(child, id);
    if (hit != null) {
      return hit;
    }
  }
  return null;
}

/// 固定轨道（px）。
GridTrack px(double value) => GridTrack(kind: 'fixed', size: value);

/// fr 轨道。
GridTrack fr(double value) => GridTrack(kind: 'fraction', fr: value);

/// auto 轨道。
const GridTrack auto = GridTrack.autoTrack;

/// minmax(a, b)。
GridTrack minmax(GridTrack min, GridTrack max) =>
    GridTrack(kind: 'minmax', min: min, max: max);

/// 把一段 CSS 长度（含 calc / clamp / em）换算成布局层的固定轨道。
///
/// 与 plugin_host_view 里的 ComputedStyle → LayoutStyle 换算一致：
/// 用 ComputedStyle 的 ValueContext 把 CssDimension 压成 px。
GridTrack trackOf(String raw) => GridTrack(
      kind: 'fixed',
      size: css.CssDimension.parse(raw)!.toPxOrZero(styleContext),
    );

/// repeat(n, ...)。
GridTrack repeat(int count, List<GridTrack> tracks) =>
    GridTrack(kind: 'repeat', repeatCount: count, tracks: tracks);

/// 默认网格容器样式（justify/align-content 默认 flex-start，便于断言）。
LayoutStyle gridStyle({
  List<GridTrack> columns = const <GridTrack>[],
  List<GridTrack> rows = const <GridTrack>[],
  double? columnGap,
  double? rowGap,
  String justifyItems = 'stretch',
  String alignItems = 'stretch',
  String justifyContent = 'flex-start',
  String alignContent = 'flex-start',
  String autoFlow = 'row',
  double padding = 0,
  double border = 0,
}) =>
    LayoutStyle(
      display: 'grid',
      gridTemplateColumns: columns,
      gridTemplateRows: rows,
      columnGap: columnGap,
      rowGap: rowGap,
      justifyItems: justifyItems,
      alignItems: alignItems,
      justifyContent: justifyContent,
      alignContent: alignContent,
      gridAutoFlow: autoFlow,
      paddingLeft: padding,
      paddingTop: padding,
      paddingRight: padding,
      paddingBottom: padding,
      borderLeft: border,
      borderTop: border,
      borderRight: border,
      borderBottom: border,
    );

void main() {
  group('轨道解析', () {
    test('固定 px 列：两项各占一列，宽度 stretch 撑满', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(50), px(50)]),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 100, 100);
      expectBox(result[1], x: 0, y: 0, width: 50, height: 10);
      expectBox(result[2], x: 50, y: 0, width: 50, height: 10);
      expect(result.columnSizes.length, 2);
      expect(result.columnSizes[0], closeTo(50, _tolerance));
    });

    test('200px + 1fr 在 300 宽下得到 200/100', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(200), fr(1)]),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 300, 50);
      expectBox(result[1], x: 0, y: 0, width: 200, height: 10);
      expectBox(result[2], x: 200, y: 0, width: 100, height: 10);
      expect(result.columnSizes[1], closeTo(100, _tolerance));
    });

    test('repeat(3, 1fr) 三等分', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[repeat(3, <GridTrack>[fr(1)])],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2), fillLeaf(3)],
      );
      final GridResult result = layoutGrid(root, 300, 40);
      expectBox(result[1], x: 0, y: 0, width: 100, height: 10);
      expectBox(result[2], x: 100, y: 0, width: 100, height: 10);
      expectBox(result[3], x: 200, y: 0, width: 100, height: 10);
    });

    test('repeat(2, minmax(0, 1fr)) 两等分', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            repeat(2, <GridTrack>[minmax(px(0), fr(1))]),
          ],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 400, 20);
      expectBox(result[1], x: 0, y: 0, width: 200, height: 10);
      expectBox(result[2], x: 200, y: 0, width: 200, height: 10);
    });

    test('auto 轨道取内容宽，剩余空间由 fr 吃掉', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[auto, fr(1)]),
        children: <LayoutNode>[fixedLeaf(1, 40, 10), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 200, 30);
      expectBox(result[1], x: 0, y: 0, width: 40, height: 10);
      expectBox(result[2], x: 40, y: 0, width: 160, height: 10);
    });

    test('minmax(76px, auto) 不小于 76，minmax(0, 1fr) 吃剩余', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            minmax(px(76), auto),
            minmax(px(0), fr(1)),
          ],
        ),
        children: <LayoutNode>[fixedLeaf(1, 30, 10), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 200, 20);
      // 显式 width: 30 不受 justify-items: stretch 影响，但轨道本身按 minmax 下界取 76。
      expectBox(result[1], x: 0, y: 0, width: 30, height: 10);
      expectBox(result[2], x: 76, y: 0, width: 124, height: 10);
      expect(result.columnSizes[0], closeTo(76, _tolerance));
    });

    test('百分比轨道按容器内容宽换算', () {
      final LayoutNode root = box(
        0,
        style: LayoutStyle(
          display: 'grid',
          gridTemplateColumns: const <GridTrack>[
            GridTrack(kind: 'percent', percent: 25),
            GridTrack(kind: 'percent', percent: 75),
          ],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 400, 20);
      expectBox(result[1], x: 0, y: 0, width: 100, height: 10);
      expectBox(result[2], x: 100, y: 0, width: 300, height: 10);
    });
  });

  group('gap', () {
    test('column-gap 分摊到列之间', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[fr(1), fr(1)],
          columnGap: 20,
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 220, 10);
      expectBox(result[1], x: 0, y: 0, width: 100, height: 10);
      expectBox(result[2], x: 120, y: 0, width: 100, height: 10);
    });

    test('row-gap 与自动行一起生效', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[fr(1)], rowGap: 10),
        children: <LayoutNode>[
          fillLeaf(1, height: 20),
          fillLeaf(2, height: 20),
        ],
      );
      final GridResult result = layoutGrid(root, 100, 100);
      expectBox(result[1], x: 0, y: 0, width: 100, height: 20);
      expectBox(result[2], x: 0, y: 30, width: 100, height: 20);
    });

    test('跨列项的跨度尺寸包含内部 gap', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(40), px(40), px(40)],
          columnGap: 10,
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 1, end: 4),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 140, 20);
      expectBox(result[1], x: 0, y: 0, width: 140, height: 10);
    });
  });

  group('grid-column / grid-row 放置', () {
    test('显式列号：grid-column: 2', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(50), px(50), px(50)]),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 2),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 150, 30);
      expectBox(result[1], x: 50, y: 0, width: 50, height: 10);
    });

    test('grid-column: 1 / -1 跨满整行', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(40), px(40), px(40)]),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 1, end: -1),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 120, 25);
      expectBox(result[1], x: 0, y: 0, width: 120, height: 10);
    });

    test('span 2 从第 2 条线起跨两列', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[fr(1), fr(1), fr(1)]),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 2, span: 2),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 300, 20);
      expectBox(result[1], x: 100, y: 0, width: 200, height: 10);
    });

    test('grid-row: 1 / span 2 跨两行，后续项落到第 2 行', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[fr(1)],
          rows: <GridTrack>[px(30), px(40), px(50)],
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              gridRow: const GridPlacement(start: 1, span: 2),
            ),
          ),
          fillLeaf(2),
        ],
      );
      final GridResult result = layoutGrid(root, 100, 120);
      // 第 1、2 行被占用（60px），自动项只能落到第 3 行（y = 30 + 40 = 70）。
      expectBox(result[1], x: 0, y: 0, width: 100, height: 70);
      expectBox(result[2], x: 0, y: 70, width: 100, height: 10);
    });

    test('显式 grid-column: 2 与自动项混排', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(20), px(30), px(40)]),
        children: <LayoutNode>[
          fillLeaf(1),
          leaf(
            2,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 2),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 90, 10);
      expectBox(result[1], x: 0, y: 0, width: 20, height: 10);
      expectBox(result[2], x: 20, y: 0, width: 30, height: 10);
    });

    test('负数行号从末端倒数：-3 / -1 取第二列', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(10), px(10), px(10)]),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: -3, end: -1),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 30, 10);
      // 3 条轨道 4 条线：-3 是第 2 条线（index 1），-1 是最后一条线（index 3）。
      expectBox(result[1], x: 10, y: 0, width: 20, height: 10);
    });
  });

  group('对齐', () {
    test('justify-items: start 时子项保持显式宽', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(100)],
          justifyItems: 'start',
        ),
        children: <LayoutNode>[fixedLeaf(1, 30, 10)],
      );
      final GridResult result = layoutGrid(root, 100, 40);
      expectBox(result[1], x: 0, y: 0, width: 30, height: 10);
    });

    test('justify-items: center 时水平居中', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(100)],
          justifyItems: 'center',
        ),
        children: <LayoutNode>[fixedLeaf(1, 30, 10)],
      );
      final GridResult result = layoutGrid(root, 100, 40);
      expectBox(result[1], x: 35, y: 0, width: 30, height: 10);
    });

    test('justify-items: end 时右对齐', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(100)],
          justifyItems: 'end',
        ),
        children: <LayoutNode>[fixedLeaf(1, 30, 10)],
      );
      final GridResult result = layoutGrid(root, 100, 40);
      expectBox(result[1], x: 70, y: 0, width: 30, height: 10);
    });

    test('align-items: center 时垂直居中', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(100)],
          rows: <GridTrack>[px(60)],
          alignItems: 'center',
        ),
        children: <LayoutNode>[fixedLeaf(1, 30, 20)],
      );
      final GridResult result = layoutGrid(root, 100, 60);
      expectBox(result[1], x: 0, y: 20, width: 30, height: 20);
    });

    test('align-self 覆盖容器的 align-items', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(100)],
          rows: <GridTrack>[px(60)],
          alignItems: 'center',
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(width: 30, height: 20, alignSelf: 'end'),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 100, 60);
      expectBox(result[1], x: 0, y: 40, width: 30, height: 20);
    });

    test('justify-content: center 平移整组列', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(40), px(40)],
          justifyContent: 'center',
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 200, 20);
      expectBox(result[1], x: 60, y: 0, width: 40, height: 10);
      expectBox(result[2], x: 100, y: 0, width: 40, height: 10);
    });

    test('justify-content: space-between 把空隙放到列之间', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(40), px(40)],
          justifyContent: 'space-between',
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 200, 20);
      expectBox(result[1], x: 0, y: 0, width: 40, height: 10);
      expectBox(result[2], x: 160, y: 0, width: 40, height: 10);
    });

    test('align-content: center 居中整组行', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(50)],
          rows: <GridTrack>[px(20), px(20)],
          alignContent: 'center',
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 50, 100);
      expectBox(result[1], x: 0, y: 30, width: 50, height: 10);
      expectBox(result[2], x: 0, y: 50, width: 50, height: 10);
    });

    test('justify-content: stretch 拉伸 auto 轨道', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[auto, auto],
          justifyContent: 'stretch',
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 100, 20);
      expectBox(result[1], x: 0, y: 0, width: 50, height: 10);
      expectBox(result[2], x: 50, y: 0, width: 50, height: 10);
    });

    test('justify-content: space-around 两侧留空', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(40), px(40)],
          justifyContent: 'space-around',
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 200, 10);
      // free = 120，两侧各 30，列间 60
      expectBox(result[1], x: 30, y: 0, width: 40, height: 10);
      expectBox(result[2], x: 130, y: 0, width: 40, height: 10);
    });
  });

  group('grid-auto-flow', () {
    test('row：三列自动行优先填充', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[fr(1), fr(1), fr(1)]),
        children: <LayoutNode>[
          fillLeaf(1),
          fillLeaf(2),
          fillLeaf(3),
          fillLeaf(4),
        ],
      );
      final GridResult result = layoutGrid(root, 300, 100);
      expectBox(result[1], x: 0, y: 0, width: 100, height: 10);
      expectBox(result[2], x: 100, y: 0, width: 100, height: 10);
      expectBox(result[3], x: 200, y: 0, width: 100, height: 10);
      expectBox(result[4], x: 0, y: 10, width: 100, height: 10);
    });

    test('column：列优先填充', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[px(40), px(40)],
          rows: <GridTrack>[px(20), px(20)],
          autoFlow: 'column',
        ),
        children: <LayoutNode>[
          fillLeaf(1, height: 10),
          fillLeaf(2, height: 10),
          fillLeaf(3, height: 10),
        ],
      );
      final GridResult result = layoutGrid(root, 80, 40);
      expectBox(result[1], x: 0, y: 0, width: 40, height: 10);
      expectBox(result[2], x: 0, y: 20, width: 40, height: 10);
      expectBox(result[3], x: 40, y: 0, width: 40, height: 10);
    });

    test('dense 回填前面的空位', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[fr(1), fr(1), fr(1)],
          autoFlow: 'row dense',
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 3),
            ),
          ),
          fillLeaf(2),
          fillLeaf(3),
        ],
      );
      final GridResult result = layoutGrid(root, 300, 20);
      // 第一项固定在第 3 列；dense 让第 2、3 项回填第 1、2 列
      expectBox(result[1], x: 200, y: 0, width: 100, height: 10);
      expectBox(result[2], x: 0, y: 0, width: 100, height: 10);
      expectBox(result[3], x: 100, y: 0, width: 100, height: 10);
    });
  });

  group('隐式轨道与跨度', () {
    test('单列网格的第二个项落到隐式行', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(30)]),
        children: <LayoutNode>[fillLeaf(1), fixedLeaf(2, 20, 10)],
      );
      final GridResult result = layoutGrid(root, 100, 20);
      expectBox(result[1], x: 0, y: 0, width: 30, height: 10);
      expectBox(result[2], x: 0, y: 10, width: 20, height: 10);
    });

    test('显式 grid-column: 3 在单列轨道上补出隐式列', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(30)]),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              width: 20,
              height: 10,
              gridColumn: const GridPlacement(start: 3),
            ),
          ),
          fixedLeaf(2, 20, 10),
        ],
      );
      final GridResult result = layoutGrid(root, 100, 20);
      expectBox(result[1], x: 30, y: 0, width: 20, height: 10);
      expectBox(result[2], x: 0, y: 0, width: 20, height: 10);
    });

    test('跨两行的项高度是两行之和（含 row-gap）', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[fr(1)],
          rows: <GridTrack>[px(25), px(35)],
          rowGap: 5,
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(gridRow: const GridPlacement(start: 1, span: 2)),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 80, 70);
      expectBox(result[1], x: 0, y: 0, width: 80, height: 65);
    });

    test('grid-column: 2 / 4 跨两列并跳过第一列', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(20), px(20), px(20)]),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 2, end: 4),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 60, 15);
      expectBox(result[1], x: 20, y: 0, width: 40, height: 10);
    });

    test('空网格容器只有显式轨道尺寸', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[px(30), fr(1)]),
      );
      final GridResult result = layoutGrid(root, 100, 40);
      expect(result.columnSizes.length, 2);
      expect(result.columnSizes[0], closeTo(30, _tolerance));
      expect(result.columnSizes[1], closeTo(70, _tolerance));
      expect(result.children, isEmpty);
    });
  });

  group('真实插件形态', () {
    test('SettingsRoot .panel：188px + minmax(0, 1fr) 两栏', () {
      // 来自 SettingsRoot.module.css：grid-template-columns: 188px minmax(0, 1fr)
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            px(188),
            minmax(px(0), fr(1)),
          ],
          rows: <GridTrack>[auto, minmax(px(0), fr(1))],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 900, 600);
      expectBox(result[1], x: 0, y: 0, width: 188, height: 10);
      expectBox(result[2], x: 188, y: 0, width: 712, height: 10);
      // 第二行被 minmax(0, 1fr) 吃掉剩余的 590。
      expect(result.rowSizes[1], closeTo(590, _tolerance));
    });

    test('repeat(auto-fit, minmax(112px, 1fr))：500 宽放 4 列', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            repeat(-1, <GridTrack>[minmax(px(112), fr(1))]),
          ],
        ),
        children: <LayoutNode>[
          fillLeaf(1),
          fillLeaf(2),
          fillLeaf(3),
          fillLeaf(4),
        ],
      );
      final GridResult result = layoutGrid(root, 500, 40);
      expect(result.columnSizes.length, 4);
      expect(result.columnSizes[0], closeTo(125, _tolerance));
      expectBox(result[1], x: 0, y: 0, width: 125, height: 10);
      expectBox(result[4], x: 375, y: 0, width: 125, height: 10);
    });

    test('ModelsSection：grid-column: 2 / 4 占两列', () {
      // 来自 ModelsSection.module.css：grid-column: 2 / 4
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            minmax(px(0), fr(1)),
            minmax(px(0), fr(1)),
            minmax(px(0), fr(1)),
          ],
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 2, end: 4),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 300, 20);
      expectBox(result[1], x: 100, y: 0, width: 200, height: 10);
    });

    test('PluginManagerPage：grid-row: 1 / span 2 + grid-column: 2', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[fr(1), fr(1)],
          rows: <GridTrack>[px(30), px(30)],
        ),
        children: <LayoutNode>[
          leaf(
            1,
            style: LayoutStyle(
              height: 10,
              gridColumn: const GridPlacement(start: 2),
              gridRow: const GridPlacement(start: 1, span: 2),
            ),
          ),
        ],
      );
      final GridResult result = layoutGrid(root, 200, 60);
      expectBox(result[1], x: 100, y: 0, width: 100, height: 10);
    });

    test('calc() / clamp() 轨道按 px 求解', () {
      // 来自 TrajectoryTable：clamp(180px, ..., 480px) 与 calc(... - 2px)
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            trackOf('clamp(180px, 300px, 480px)'),
            trackOf('calc(100px - 2px)'),
            fr(1),
          ],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2), fillLeaf(3)],
      );
      final GridResult result = layoutGrid(root, 500, 20);
      expect(result.columnSizes[0], closeTo(300, _tolerance));
      expect(result.columnSizes[1], closeTo(98, _tolerance));
      expect(result.columnSizes[2], closeTo(102, _tolerance));
      expectBox(result[2], x: 300, y: 0, width: 98, height: 10);
    });

    test('max-content 列由内容撑开，1fr 吃剩余', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(
          columns: <GridTrack>[
            GridTrack(kind: 'maxContent'),
            minmax(px(0), fr(1)),
          ],
        ),
        children: <LayoutNode>[fixedLeaf(1, 60, 10), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 200, 20);
      expectBox(result[1], x: 0, y: 0, width: 60, height: 10);
      expectBox(result[2], x: 60, y: 0, width: 140, height: 10);
    });
  });

  group('CSS 解析：结构化 grid 属性', () {
    css.ComputedStyle styleFrom(String declarations) =>
        css.ComputedStyle.fromDeclarations(
          CssParser('.x { $declarations }')
              .parse()
              .rules
              .first
              .declarations,
        );

    test('grid-template-columns: repeat(3, 1fr) 展开成 3 条 fr 轨道', () {
      final css.ComputedStyle style =
          styleFrom('display: grid; grid-template-columns: repeat(3, 1fr);');
      expect(style.display, 'grid');
      expect(style.gridTemplateColumns.length, 1);
      final css.GridTrack repeat = style.gridTemplateColumns.first;
      expect(repeat.kind, 'repeat');
      expect(repeat.repeatCount, 3);
      expect(repeat.repeatTracks.single.kind, 'fraction');
      expect(repeat.repeatTracks.single.fr, closeTo(1, _tolerance));
    });

    test('200px 1fr auto 三种轨道类型', () {
      final css.ComputedStyle style =
          styleFrom('grid-template-columns: 200px 1fr auto;');
      expect(style.gridTemplateColumns.length, 3);
      expect(style.gridTemplateColumns[0].kind, 'fixed');
      expect(style.gridTemplateColumns[0].size?.pxOrNull(styleContext),
          closeTo(200, _tolerance));
      expect(style.gridTemplateColumns[1].kind, 'fraction');
      expect(style.gridTemplateColumns[2].kind, 'auto');
    });

    test('minmax(0, 1fr) 解析出上下界', () {
      final css.ComputedStyle style =
          styleFrom('grid-template-columns: minmax(0, 1fr);');
      final css.GridTrack track = style.gridTemplateColumns.single;
      expect(track.kind, 'minmax');
      expect(track.min?.kind, 'fixed');
      expect(track.max?.kind, 'fraction');
    });

    test('repeat(auto-fit, minmax(112px, 1fr)) 记录 auto-fit', () {
      final css.ComputedStyle style = styleFrom(
          'grid-template-columns: repeat(auto-fit, minmax(112px, 1fr));');
      final css.GridTrack track = style.gridTemplateColumns.single;
      expect(track.kind, 'repeat');
      expect(track.repeatCount, -1);
      expect(track.repeatTracks.single.kind, 'minmax');
    });

    test('grid-template-rows 与 grid-template-areas 一并结构化', () {
      final css.ComputedStyle style = styleFrom(
          'grid-template-rows: auto minmax(0, 1fr); '
          'grid-template-areas: "nav title" "nav body";');
      expect(style.gridTemplateRows.length, 2);
      expect(style.gridTemplateRows[0].kind, 'auto');
      expect(style.gridTemplateRows[1].kind, 'minmax');
      expect(style.gridTemplateAreas, contains('nav title'));
    });

    test('grid-column / grid-row 简写解析成放置信息', () {
      final css.ComputedStyle style =
          styleFrom('grid-column: 2 / 4; grid-row: 1 / span 2;');
      expect(style.gridColumn?.start, 2);
      expect(style.gridColumn?.end, 4);
      expect(style.gridRow?.start, 1);
      expect(style.gridRow?.span, 2);
    });

    test('grid-column: 1 / -1 的负行号', () {
      final css.ComputedStyle style = styleFrom('grid-column: 1 / -1;');
      expect(style.gridColumn?.start, 1);
      expect(style.gridColumn?.end, -1);
    });

    test('grid-auto-flow 与 justify-items 结构化', () {
      final css.ComputedStyle style =
          styleFrom('grid-auto-flow: column dense; justify-items: center;');
      expect(style.gridAutoFlow, 'column dense');
      expect(style.justifyItems, 'center');
    });

    test('column-gap / row-gap 仍然进入结构化 gap 字段', () {
      final css.ComputedStyle style =
          styleFrom('column-gap: 12px; row-gap: 8px;');
      expect(style.columnGap?.pxOrNull(styleContext), closeTo(12, _tolerance));
      expect(style.rowGap?.pxOrNull(styleContext), closeTo(8, _tolerance));
    });

    test('subgrid 只记录成 subgrid 轨道，不崩溃', () {
      final css.ComputedStyle style =
          styleFrom('grid-template-columns: subgrid;');
      expect(style.gridTemplateColumns.single.kind, 'subgrid');
    });
  });

  group('盒模型', () {
    test('padding 与 border 计入内容盒起点', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[fr(1)], padding: 10, border: 2),
        children: <LayoutNode>[leaf(1)],
      );
      final GridResult result = layoutGrid(root, 100, 100);
      expectBox(result[1], x: 12, y: 12, width: 76, height: 0);
    });

    test('容器显式 width/height 覆盖可用尺寸', () {
      final LayoutNode root = box(
        0,
        style: LayoutStyle(
          display: 'grid',
          width: 200,
          height: 50,
          gridTemplateColumns: const <GridTrack>[
            GridTrack(kind: 'fraction', fr: 1),
            GridTrack(kind: 'fraction', fr: 1),
          ],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final GridResult result = layoutGrid(root, 999, 999);
      expect(result.width, closeTo(200, _tolerance));
      expect(result.height, closeTo(50, _tolerance));
      expectBox(result[2], x: 100, y: 0, width: 100, height: 10);
    });
  });

  group('与 flex 的分派', () {
    test('layoutTree 遇到 display: grid 走网格布局', () {
      final LayoutNode root = box(
        0,
        style: LayoutStyle(
          flexDirection: 'row',
          display: 'grid',
          gridTemplateColumns: const <GridTrack>[
            GridTrack(kind: 'fraction', fr: 1),
            GridTrack(kind: 'fraction', fr: 1),
          ],
        ),
        children: <LayoutNode>[fillLeaf(1), fillLeaf(2)],
      );
      final LayoutResult result = layoutTree(root, 200, 40);
      expectBox(result[1], x: 0, y: 0, width: 100, height: 10);
      expectBox(result[2], x: 100, y: 0, width: 100, height: 10);
    });

    test('display: flex 的节点仍然走 flexbox', () {
      final LayoutNode root = box(
        0,
        style: LayoutStyle(
          display: 'flex',
          flexDirection: 'row',
          alignItems: 'flex-start',
        ),
        children: <LayoutNode>[fixedLeaf(1, 10, 10), fixedLeaf(2, 20, 10)],
      );
      final LayoutResult result = layoutTree(root, 100, 50);
      expectBox(result[1], x: 0, y: 0, width: 10, height: 10);
      expectBox(result[2], x: 10, y: 0, width: 20, height: 10);
    });

    test('grid 容器的子节点里还有 grid（嵌套）', () {
      final LayoutNode inner = box(
        2,
        style: LayoutStyle(
          display: 'grid',
          gridTemplateColumns: const <GridTrack>[
            GridTrack(kind: 'fraction', fr: 1),
            GridTrack(kind: 'fraction', fr: 1),
          ],
        ),
        children: <LayoutNode>[fillLeaf(3), fillLeaf(4)],
      );
      final LayoutNode root = box(
        0,
        style: LayoutStyle(
          display: 'grid',
          gridTemplateColumns: const <GridTrack>[
            GridTrack(kind: 'fraction', fr: 1),
          ],
          gridTemplateRows: const <GridTrack>[
            GridTrack(kind: 'fixed', size: 60),
          ],
        ),
        children: <LayoutNode>[inner],
      );
      final GridResult result = layoutGrid(root, 120, 60);
      final LayoutResult? innerBox = result[2];
      expectBox(innerBox, x: 0, y: 0, width: 120, height: 60);
      expectBox(innerBox![3], x: 0, y: 0, width: 60, height: 10);
      expectBox(innerBox[4], x: 60, y: 0, width: 60, height: 10);
    });

    test('display: none 的子节点不参与网格', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[fr(1), fr(1)]),
        children: <LayoutNode>[
          leaf(1, style: LayoutStyle(height: 10, display: 'none')),
          fillLeaf(2),
        ],
      );
      final GridResult result = layoutGrid(root, 100, 20);
      expect(result.children.containsKey(1), isFalse);
      expectBox(result[2], x: 0, y: 0, width: 50, height: 10);
    });

    test('position: absolute 的子节点不参与网格流', () {
      final LayoutNode root = box(
        0,
        style: gridStyle(columns: <GridTrack>[fr(1), fr(1)]),
        children: <LayoutNode>[
          leaf(1, style: LayoutStyle(height: 10, position: 'absolute')),
          fillLeaf(2),
        ],
      );
      final GridResult result = layoutGrid(root, 100, 20);
      expect(result.children.containsKey(1), isFalse);
      expectBox(result[2], x: 0, y: 0, width: 50, height: 10);
    });
  });
}
