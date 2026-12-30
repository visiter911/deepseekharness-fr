/// 审计第二轮 #63–#72（布局 / 渲染 / 样式）的回归测试。
///
/// 每条对应报告里的一个条目，断言尽量写「错时怎样、对时怎样」而不是只写现值，
/// 免得日后改规则时测试也跟着改。
library;

import 'package:dsh_flutter/css/value.dart';
import 'package:dsh_flutter/layout/absolute.dart' as abs;
import 'package:dsh_flutter/layout/node.dart';
import 'package:dsh_flutter/layout/flex.dart';
import 'package:flutter_test/flutter_test.dart';

const double _tol = 0.01;

LayoutNode leaf(int id, LayoutStyle? style, {ContentMeasure? measure}) =>
    LayoutNode(id: id, style: style, measure: measure);

GridTrack px(double v) => GridTrack(kind: 'fixed', size: v);
GridTrack fr(double v) => GridTrack(kind: 'fraction', fr: v);
GridTrack pct(double v) => GridTrack(kind: 'percent', percent: v);
GridTrack minmax(GridTrack a, GridTrack b) =>
    GridTrack(kind: 'minmax', min: a, max: b);
GridTrack repeat(int n, List<GridTrack> inner) =>
    GridTrack(kind: 'repeat', repeatCount: n, tracks: inner);

/// 一个只认固定宽度的文本叶子：超宽时返回两倍高，用来暴露「可用宽度算错」。
ContentMeasure _wrapAt(double width) => (double maxWidth) {
  if (!maxWidth.isFinite || maxWidth >= width) {
    return IntrinsicSize(width, 10);
  }
  return IntrinsicSize(width, 20);
};

void main() {
  group('#63 跨列项的可用宽度含列间距', () {
    // 两列各 100，column-gap 40：跨两列的区域宽 = 100 + 40 + 100 = 240。
    // 错的时候 _rowContributions 传 0，只看到 200，把 210 宽的文本判成换行。
    test('colSpan 2 的项按 240 测高，而不是 200', () {
      final LayoutStyle container = LayoutStyle(
        display: 'grid',
        gridTemplateColumns: <GridTrack>[px(100), px(100)],
        columnGap: 40,
        justifyContent: 'flex-start',
        alignContent: 'flex-start',
      );
      final LayoutNode root = LayoutNode(
        id: 0,
        style: container,
        children: <LayoutNode>[
          leaf(1, LayoutStyle(gridColumn: const GridPlacement(start: 1, span: 2)),
              measure: _wrapAt(210)),
        ],
      );
      final LayoutResult out = layoutTree(root, 240, 400);
      final LayoutResult? item = out.children[1];
      expect(item, isNotNull);
      expect(item!.height, closeTo(10, _tol),
          reason: '210 宽的文本在 240 的跨列区域里只有一行；曾经按 200 算成两行');
      expect(item.width, closeTo(240, _tol));
    });

    test('对照：columnGap 为 0 时仍然是各列之和', () {
      final LayoutStyle container = LayoutStyle(
        display: 'grid',
        gridTemplateColumns: <GridTrack>[px(100), px(100)],
        justifyContent: 'flex-start',
        alignContent: 'flex-start',
      );
      final LayoutNode root = LayoutNode(
        id: 0,
        style: container,
        children: <LayoutNode>[
          leaf(1, LayoutStyle(gridColumn: const GridPlacement(start: 1, span: 2)),
              measure: _wrapAt(210)),
        ],
      );
      final LayoutResult out = layoutTree(root, 200, 400);
      expect(out.children[1]!.width, closeTo(200, _tol));
    });
  });

  group('#64 grid 的缺省 content 分布是 normal（等价 stretch）', () {
    test('LayoutStyle 的初始值就是 normal，不是 flex-start', () {
      final LayoutStyle s = LayoutStyle(display: 'grid');
      expect(s.justifyContent, 'normal');
      expect(s.alignContent, 'normal');
    });

    test('auto 列在缺省 justify-content 下铺满容器', () {
      // 两列 auto，内容只有 40 + 60；容器 300。normal 把余量平均分给 auto 轨道
      // （140 / 160）。子项自己写了 width，按 Grid 规范不随轨道拉伸，
      // 所以断言看第二列的起点。
      final LayoutStyle container = LayoutStyle(
        display: 'grid',
        gridTemplateColumns: <GridTrack>[GridTrack.autoTrack, GridTrack.autoTrack],
      );
      final LayoutNode root = LayoutNode(
        id: 0,
        style: container,
        children: <LayoutNode>[
          leaf(1, LayoutStyle(width: 40, height: 10)),
          leaf(2, LayoutStyle(width: 60, height: 10)),
        ],
      );
      final LayoutResult out = layoutTree(root, 300, 100);
      expect(out.children[2]!.x, closeTo(140, _tol),
          reason: 'auto 轨道吃满容器；曾经压成 40，第二列贴在 40');
    });
    test('显式 justify-content: flex-start 仍然把 auto 轨道压成内容宽', () {
      final LayoutStyle container = LayoutStyle(
        display: 'grid',
        gridTemplateColumns: <GridTrack>[GridTrack.autoTrack, GridTrack.autoTrack],
        justifyContent: 'flex-start',
      );
      final LayoutNode root = LayoutNode(
        id: 0,
        style: container,
        children: <LayoutNode>[
          leaf(1, LayoutStyle(width: 40, height: 10)),
          leaf(2, LayoutStyle(width: 60, height: 10)),
        ],
      );
      final LayoutResult out = layoutTree(root, 300, 100);
      expect(out.children[1]!.width, closeTo(40, _tol));
      expect(out.children[2]!.x, closeTo(40, _tol));
    });
  });

  group('#65 repeat(auto-fit/auto-fill, minmax(50%, 1fr)) 的重复次数', () {
    test('百分比下限按容器主轴换算：300 宽下 50% 的轨道能放 2 条', () {
      final LayoutStyle container = LayoutStyle(
        display: 'grid',
        gridTemplateColumns: <GridTrack>[
          repeat(-1, <GridTrack>[minmax(pct(50), fr(1))]),
        ],
      );
      final LayoutNode root = LayoutNode(
        id: 0,
        style: container,
        children: <LayoutNode>[
          leaf(1, LayoutStyle(height: 10)),
          leaf(2, LayoutStyle(height: 10)),
        ],
      );
      final LayoutResult out = layoutTree(root, 300, 100);
      // 曾经把百分比下限当 0、unit<=0 直接返回 1 次重复 → 两个项叠在同一列。
      expect(out.children[2]!.x, closeTo(150, _tol),
          reason: '第二条必须落在第二列（150 起），而不是和第一条重叠');
      expect(out.children[1]!.width, closeTo(150, _tol));
    });

    test('auto-fill 的固定下限不受百分比改动影响', () {
      final LayoutStyle container = LayoutStyle(
        display: 'grid',
        gridTemplateColumns: <GridTrack>[
          repeat(-2, <GridTrack>[minmax(px(100), fr(1))]),
        ],
      );
      final LayoutNode root = LayoutNode(
        id: 0,
        style: container,
        children: <LayoutNode>[leaf(1, LayoutStyle(height: 10))],
      );
      final LayoutResult out = layoutTree(root, 350, 100);
      expect(out.children[1]!.width, closeTo(116.666, 0.05));
    });
  });

  group('#66 position: relative 同时给 left+right / top+bottom', () {
    /// 造一个 absolute.dart 的节点（它有自己的 LayoutNode 模型，字段在构造器上）。
    abs.LayoutNode absNode(int id, {
      abs.CssPosition position = abs.CssPosition.staticPos,
      double? left,
      double? right,
      double? top,
      double? bottom,
      double width = 0,
      double height = 0,
      double staticX = 0,
      double staticY = 0,
      List<abs.LayoutNode> children = const <abs.LayoutNode>[],
    }) =>
        abs.LayoutNode(
          id: id,
          position: position,
          left: left,
          right: right,
          top: top,
          bottom: bottom,
          width: width,
          height: height,
          staticX: staticX,
          staticY: staticY,
          children: children,
        );

    test('ltr 下 left/top 优先，right/bottom 被忽略', () {
      final abs.LayoutNode root = absNode(0, width: 300, height: 300, children: <abs.LayoutNode>[
        absNode(1,
          position: abs.CssPosition.relative,
          left: 12,
          right: 30,
          top: 7,
          bottom: 40,
          staticX: 50,
          staticY: 50,
          width: 40,
          height: 40,
        ),
      ]);
      final List<abs.PositionedBox> boxes = abs.resolveAbsolute(root);
      final abs.PositionedBox b =
          boxes.firstWhere((abs.PositionedBox x) => x.nodeId == 1);
      // 曾经是 left - right = -18、top - bottom = -33。
      expect(b.x, closeTo(62, _tol));
      expect(b.y, closeTo(57, _tol));
    });

    test('只给 right / bottom 时仍然反向偏移（不回归）', () {
      final abs.LayoutNode root = absNode(0, width: 300, height: 300, children: <abs.LayoutNode>[
        absNode(1,
          position: abs.CssPosition.relative,
          right: 30,
          bottom: 40,
          staticX: 50,
          staticY: 50,
          width: 40,
          height: 40,
        ),
      ]);
      final List<abs.PositionedBox> boxes = abs.resolveAbsolute(root);
      final abs.PositionedBox b =
          boxes.firstWhere((abs.PositionedBox x) => x.nodeId == 1);
      expect(b.x, closeTo(20, _tol));
      expect(b.y, closeTo(10, _tol));
    });
  });
  group('#70 CssColor.mix 预乘 alpha', () {
    test('black / white 全不透明时与直接插值一致', () {
      expect(CssColor.black.mix(CssColor.white, 0.5), const CssColor(128, 128, 128));
    });

    test('white 与 transparent 的中点仍是白色（不脏成灰）', () {
      final CssColor mid = CssColor.white.mix(const CssColor(0, 0, 0, 0), 0.5);
      // 预乘插值：r=255、alpha=0.5。直接插值会得到 r=128 的半透明灰。
      expect(mid.r, 255);
      expect(mid.g, 255);
      expect(mid.b, 255);
      expect(mid.a, closeTo(0.5, 1e-9));
    });

    test('半透明红与不透明蓝的中点：红色分量主导', () {
      const CssColor redHalf = CssColor(255, 0, 0, 0.5);
      const CssColor blue = CssColor(0, 0, 255, 1);
      final CssColor mid = redHalf.mix(blue, 0.5);
      // 预乘后插值：alpha = 0.5*0.5 + 0.5*1 = 0.75；
      // r = (0.5*255*0.5 + 0.5*0*1) / 0.75 = 85；b = (0.5*0*0.5 + 0.5*255*1) / 0.75 = 170。
      expect(mid.a, closeTo(0.75, 1e-9));
      expect(mid.r, closeTo(85, 2));
      expect(mid.b, closeTo(170, 2));
    });

    test('两端都全透明时结果是透明黑，不产生 NaN', () {
      final CssColor t = const CssColor(0, 0, 0, 0).mix(const CssColor(0, 0, 0, 0), 0.5);
      expect(t.a, 0.0);
      expect(t.r, 0);
    });
  });

  group('#71 paintOrderZ 正负冲突时结果确定', () {
    LayoutNode wrap(List<LayoutNode> kids) => LayoutNode(
          id: 1,
          style: LayoutStyle(position: 'relative'),
          children: kids,
        );
    LayoutStyle positioned(int z) => LayoutStyle(
          position: 'absolute',
          zIndex: z,
          zIndexApplies: true,
        );

    test('先负后正：父节点取最大正值', () {
      final LayoutNode w = wrap(<LayoutNode>[
        LayoutNode(id: 2, style: positioned(-1), children: const <LayoutNode>[]),
        LayoutNode(id: 3, style: positioned(5), children: const <LayoutNode>[]),
      ]);
      expect(paintOrderZ(w), 5);
    });

    test('先正后负：结果与顺序无关，仍然是 5', () {
      final LayoutNode w = wrap(<LayoutNode>[
        LayoutNode(id: 2, style: positioned(5), children: const <LayoutNode>[]),
        LayoutNode(id: 3, style: positioned(-1), children: const <LayoutNode>[]),
      ]);
      // 旧实现是 z.abs()>best.abs()：先负后正得 5，先正后负得 -1（顺序相关）。
      expect(paintOrderZ(w), 5);
    });

    test('只有负值时取最负的那个', () {
      final LayoutNode w = wrap(<LayoutNode>[
        LayoutNode(id: 2, style: positioned(-1), children: const <LayoutNode>[]),
        LayoutNode(id: 3, style: positioned(-4), children: const <LayoutNode>[]),
      ]);
      expect(paintOrderZ(w), -4);
    });

    test('建了层叠上下文的父节点不外泄子孙 z-index', () {
      final LayoutNode w = LayoutNode(
        id: 1,
        style: LayoutStyle(
          position: 'relative',
          zIndex: 0,
          zIndexApplies: true,
          blocksZIndexPropagation: true,
        ),
        children: <LayoutNode>[
          LayoutNode(id: 2, style: positioned(9), children: const <LayoutNode>[]),
        ],
      );
      expect(paintOrderZ(w), 0);
    });

    test('兄弟排序：正负都冒出来时父节点排在正值一侧', () {
      final LayoutNode root = LayoutNode(
        id: 0,
        style: LayoutStyle(),
        children: <LayoutNode>[
          wrap(<LayoutNode>[
            LayoutNode(id: 2, style: positioned(-1), children: const <LayoutNode>[]),
            LayoutNode(id: 3, style: positioned(5), children: const <LayoutNode>[]),
          ]),
          LayoutNode(
            id: 4,
            style: LayoutStyle(position: 'relative', zIndex: 2, zIndexApplies: true),
            children: const <LayoutNode>[],
          ),
        ],
      );
      final Map<int, int> orders = siblingPaintOrders(root.children);
      expect(orders[4]! < orders[1]!, isTrue,
          reason: 'z=2 的兄弟在 z=5 的浮层宿主之下（宿主不能被负值拖到 0 层）');
    });
  });
}