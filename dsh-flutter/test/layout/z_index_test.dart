import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/parser.dart' show CssParser;
import 'package:dsh_flutter/layout/flex.dart';
import 'package:dsh_flutter/layout/node.dart';
import 'package:dsh_flutter/layout/node.dart' as l;
import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show ByteData, FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// z-index / 绘制顺序（stacking order）测试。
///
/// 背景：LayoutStyle 以前根本没有 z-index 字段，RenderNode.paintOrder 恒为 0，
/// 绘制顺序完全退化成 DOM 顺序 —— 真实插件里的 `.notice { z-index: 1 }`、
/// `.submenu { z-index: 1101 }` 这类浮层因此会被后面的兄弟元素盖住。
///
/// 这里钉住三层的契约：
///  1. CSS → LayoutStyle：z-index 与「是否建层叠上下文」都搬进了布局层；
///  2. flex / grid 求解器：普通流子节点也带 paintOrder（不只是 absolute 分支）；
///  3. 端到端的绘制名次：正 z-index 排在后面、负的在最前、同值/无值按 DOM 顺序。

LayoutNode leafNode(int id, {LayoutStyle? style}) =>
    LayoutNode(id: id, style: style);

LayoutNode boxNode(
  int id, {
  LayoutStyle? style,
  List<LayoutNode> children = const <LayoutNode>[],
}) => LayoutNode(id: id, style: style, children: children);

LayoutStyle zStyle(int? z, {String position = 'relative'}) =>
    LayoutStyle(zIndex: z, position: position, zIndexApplies: true);

void main() {
  group('LayoutStyle.paintZIndex：层叠上下文的判定', () {
    test('absolute / fixed 的 z-index 恒生效', () {
      final LayoutStyle absolute = LayoutStyle(zIndex: 3, position: 'absolute');
      expect(absolute.paintZIndex, 3);
      final LayoutStyle fixed = LayoutStyle(zIndex: -2, position: 'fixed');
      expect(fixed.paintZIndex, -2);
    });

    test('普通流元素写了 z-index 但没建层叠上下文：按 DOM 顺序（paintZIndex 为 null）', () {
      final LayoutStyle plain = LayoutStyle(zIndex: 5);
      expect(plain.paintZIndex, isNull);
    });

    test('普通流元素建了层叠上下文（relative / opacity / transform）时 z-index 生效', () {
      final LayoutStyle relative = LayoutStyle(
        zIndex: 2,
        position: 'relative',
        zIndexApplies: true,
      );
      expect(relative.paintZIndex, 2);
    });

    test('未声明 z-index 时为 null', () {
      expect(LayoutStyle(position: 'absolute').paintZIndex, isNull);
    });
  });

  group('siblingPaintOrders：同父节点的绘制名次', () {
    test('z-index: 2 排在 z-index: 1 之后', () {
      final LayoutNode parent = boxNode(
        0,
        children: <LayoutNode>[
          leafNode(1, style: zStyle(2)),
          leafNode(2, style: zStyle(1)),
        ],
      );
      final Map<int, int> orders = siblingPaintOrders(parent.children);
      expect(orders[2]! < orders[1]!, isTrue, reason: 'z-index 1 的节点应先画（名次更小）');
      expect(orders, <int, int>{1: 1, 2: 0});
    });

    test('z-index: -1 在最前', () {
      final LayoutNode parent = boxNode(
        0,
        children: <LayoutNode>[
          leafNode(1, style: zStyle(0)),
          leafNode(2, style: zStyle(-1)),
          leafNode(3, style: zStyle(1)),
        ],
      );
      final Map<int, int> orders = siblingPaintOrders(parent.children);
      expect(orders[2], 0, reason: '负 z-index 最先画');
      expect(orders[1]! < orders[3]!, isTrue);
    });

    test('同 z-index 按 DOM 顺序', () {
      final LayoutNode parent = boxNode(
        0,
        children: <LayoutNode>[
          leafNode(1, style: zStyle(5)),
          leafNode(2, style: zStyle(5)),
          leafNode(3, style: zStyle(5)),
        ],
      );
      expect(siblingPaintOrders(parent.children), <int, int>{1: 0, 2: 1, 3: 2});
    });

    test('无 z-index / 无层叠上下文的元素按 DOM 顺序', () {
      final LayoutNode parent = boxNode(
        0,
        children: <LayoutNode>[
          leafNode(1, style: LayoutStyle(zIndex: 9)),
          leafNode(2, style: LayoutStyle()),
          leafNode(3, style: LayoutStyle(zIndex: -9)),
        ],
      );
      expect(siblingPaintOrders(parent.children), <int, int>{1: 0, 2: 1, 3: 2});
    });
  });

  group('flex 求解器把 paintOrder 带到结果里（普通流也带）', () {
    LayoutResult layout() => layoutTree(
      boxNode(
        0,
        style: LayoutStyle(flexDirection: 'column', alignItems: 'stretch'),
        children: <LayoutNode>[
          leafNode(
            1,
            style: LayoutStyle(height: 10, position: 'absolute', zIndex: 2),
          ),
          leafNode(2, style: LayoutStyle(height: 10)),
          leafNode(
            3,
            style: LayoutStyle(
              height: 10,
              position: 'relative',
              zIndex: 1,
              zIndexApplies: true,
            ),
          ),
        ],
      ),
      100,
      100,
    );

    test('z-index 决定名次，而不只是 DOM 顺序', () {
      final LayoutResult result = layout();
      // DOM 顺序是 2 → 3；但 3 带 z-index: 1（正值）应排在后面。
      expect(result[3]!.paintOrder > result[2]!.paintOrder, isTrue);
    });

    test('负 z-index 的名次最小', () {
      final LayoutResult result = layoutTree(
        boxNode(
          0,
          style: LayoutStyle(flexDirection: 'column'),
          children: <LayoutNode>[
            leafNode(1, style: LayoutStyle(height: 10)),
            leafNode(
              2,
              style: LayoutStyle(
                height: 10,
                position: 'relative',
                zIndex: -1,
                zIndexApplies: true,
              ),
            ),
          ],
        ),
        100,
        100,
      );
      expect(result[2]!.paintOrder, 0);
      expect(result[1]!.paintOrder, 1);
    });

    test('没有任何 z-index 时名次就是 DOM 顺序', () {
      final LayoutResult result = layoutTree(
        boxNode(
          0,
          style: LayoutStyle(flexDirection: 'row'),
          children: <LayoutNode>[
            leafNode(1, style: LayoutStyle(width: 10, height: 10)),
            leafNode(2, style: LayoutStyle(width: 10, height: 10)),
            leafNode(3, style: LayoutStyle(width: 10, height: 10)),
          ],
        ),
        100,
        100,
      );
      expect(
        <int>[for (int i = 1; i <= 3; i++) result[i]!.paintOrder],
        <int>[0, 1, 2],
      );
    });
  });

  group('grid 求解器同样带上 paintOrder', () {
    test('网格项按 z-index 排名次', () {
      final LayoutResult result = layoutTree(
        boxNode(
          0,
          style: LayoutStyle(
            display: 'grid',
            gridTemplateColumns: const <l.GridTrack>[
              l.GridTrack(kind: 'fixed', size: 50),
              l.GridTrack(kind: 'fixed', size: 50),
            ],
            gridTemplateRows: const <l.GridTrack>[
              l.GridTrack(kind: 'fixed', size: 10),
            ],
          ),
          children: <LayoutNode>[
            leafNode(1, style: LayoutStyle(height: 10)),
            leafNode(
              2,
              style: LayoutStyle(
                height: 10,
                position: 'relative',
                zIndex: 3,
                zIndexApplies: true,
              ),
            ),
          ],
        ),
        100,
        20,
      );
      expect(result[2]!.paintOrder > result[1]!.paintOrder, isTrue);
    });
  });

  group('cascade 不再丢 grid 字段（plugin_host_view 的回退永不触发）', () {
    test('computeStyle 把 grid-template-* / grid-* / justify-items 带出层叠', () {
      final CssStyleSheet sheet = CssParser('''
        .a { display: grid;
             grid-template-columns: repeat(2, 1fr);
             grid-template-rows: 40px auto;
             grid-template-areas: "x y";
             grid-auto-flow: column dense;
             justify-items: center; }
        .b { grid-column: 2 / -1; grid-row: span 2; }
      ''').parse();
      ComputedStyle computed(
        String cls, {
        ElementPath? parent,
        String? parentName,
      }) {
        final ElementPath path = ElementPath(
          tag: 'div',
          classes: <String>{cls},
          parent: parent,
        );
        return computeStyle(
          sheet: sheet,
          element: path,
          media: MediaContext.fromViewport(600, 400),
          parentStyle: parentName == null ? null : computed(parentName),
        );
      }

      final ComputedStyle a = computed('a');
      expect(a.gridTemplateColumns.length, 1, reason: 'repeat 保留为一条 repeat 轨道');
      expect(a.gridTemplateColumns.single.kind, 'repeat');
      expect(a.gridTemplateRows.length, 2);
      expect(a.gridTemplateAreas, contains('x'));
      expect(a.gridAutoFlow, 'column dense');
      expect(a.justifyItems, 'center');

      final ComputedStyle b = computed('b', parentName: 'a');
      expect(b.gridColumn, isNotNull);
      expect(b.gridColumn!.start, 2);
      expect(b.gridColumn!.end, -1);
      expect(b.gridRow!.span, 2);
    });

    test('cascade 出的 ComputedStyle 直接可当 grid 轨道用（非空即主路径）', () {
      final ComputedStyle style = computeStyle(
        sheet: CssParser(
          '.a { display: grid; grid-template-columns: 100px 1fr; }',
        ).parse(),
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: MediaContext.fromViewport(600, 400),
      );
      // _layoutStyleOf 的 _gridColumns() 先看 style.gridTemplateColumns，
      // 只有空表时才回退到 declarations 重新解析。非空即说明走主路径。
      expect(style.gridTemplateColumns, isNotEmpty);
      expect(style.gridTemplateColumns.first.kind, 'fixed');
      expect(style.gridTemplateColumns.last.kind, 'fraction');
    });
  });

  group('端到端：CSS z-index → RenderNode.paintOrder → 绘制顺序', () {
    PluginFrameSource sourceOf(String cssText, Map<String, dynamic> tree) =>
        PluginFrameSource(
          element: ReactElement.fromJson(tree),
          sheet: CssParser(cssText).parse(),
        );

    Map<String, dynamic> el(
      String className, [
      List<Map<String, dynamic>> children = const [],
    ]) => <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': className},
      'children': children,
    };

    /// 从 debugDescribeFrame 的行里取 "paint=" 值。
    int paintOf(List<String> lines, int id) {
      final String line = lines.firstWhere(
        (String l) => l.trim().startsWith('#$id '),
      );
      final RegExpMatch match = RegExp(r'paint=(-?\d+)').firstMatch(line)!;
      return int.parse(match.group(1)!);
    }

    test('后面的兄弟 z-index 更高时排在后面画；显式 z-index 覆盖 DOM 顺序', () {
      final PluginFrameSource source = sourceOf(
        '.root { position: relative; width: 200px; height: 120px; }'
        ' .a { position: absolute; left: 0; top: 0; width: 80px; height: 80px;'
        '      background-color: #ff0000; }'
        ' .b { position: absolute; left: 20px; top: 20px; width: 80px; height: 80px;'
        '      background-color: #00ff00; }'
        ' .notice { position: absolute; left: 10px; top: 10px; width: 60px;'
        '      height: 60px; background-color: #0000ff; z-index: 2; }',
        el('root', <Map<String, dynamic>>[el('a'), el('b'), el('notice')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 120,
      );
      // #3 notice 在 DOM 里最后、且 z-index: 2 —— 名次必须是最大（最后画）。
      expect(paintOf(lines, 3) > paintOf(lines, 1), isTrue);
      expect(paintOf(lines, 3) > paintOf(lines, 2), isTrue);
      // 无 z-index 的 #1 / #2 按 DOM 顺序。
      expect(paintOf(lines, 1) < paintOf(lines, 2), isTrue);
    });

    test('z-index 写在 DOM 前面的元素上：仍然后画（盖住后面的兄弟）', () {
      final PluginFrameSource source = sourceOf(
        '.root { position: relative; width: 200px; height: 120px; }'
        ' .menu { position: absolute; left: 0; top: 0; width: 100px; height: 100px;'
        '      background-color: #ff0000; z-index: 10; }'
        ' .content { position: absolute; left: 0; top: 0; width: 100px;'
        '      height: 100px; background-color: #00ff00; }',
        el('root', <Map<String, dynamic>>[el('menu'), el('content')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 120,
      );
      expect(
        paintOf(lines, 1) > paintOf(lines, 2),
        isTrue,
        reason: 'z-index: 10 的浮层必须盖住 DOM 在它之后的内容',
      );
    });

    test('普通流元素（非 absolute）的 z-index 也参与排序', () {
      final PluginFrameSource source = sourceOf(
        '.root { display: flex; flex-direction: column; width: 200px; height: 120px; }'
        ' .content { height: 40px; background-color: #00ff00; }'
        ' .float { position: relative; z-index: 5; height: 20px;'
        '      background-color: #ff0000; margin-top: -10px; }',
        el('root', <Map<String, dynamic>>[el('content'), el('float')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 120,
      );
      expect(
        paintOf(lines, 2) > paintOf(lines, 1),
        isTrue,
        reason: '普通流里的 relative + z-index 也要盖住前面的兄弟',
      );
    });

    test('父节点不建上下文时，后代 z-index 冒到兄弟层比较（真实 .noticeRow 结构）', () {
      final PluginFrameSource source = sourceOf(
        '.root { display: flex; flex-direction: column; width: 200px; height: 160px; }'
        ' .noticeRow { position: relative; height: 0; }'
        ' .notice { position: absolute; inset-inline: 0; bottom: 0; z-index: 1;'
        '      height: 20px; background-color: #d29922; }'
        ' .list { height: 80px; background-color: #3fb950; }',
        el('root', <Map<String, dynamic>>[
          el('noticeRow', <Map<String, dynamic>>[el('notice')]),
          el('list'),
        ]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 160,
      );
      // noticeRow 自己是 position: relative 且 z-index: auto —— 不建上下文，
      // 所以 notice 的 z-index: 1 要冒到 root 的子节点层，noticeRow 整体排在
      // list 之后，浮层才不会被列表盖住。
      expect(
        paintOf(lines, 1) > paintOf(lines, 3),
        isTrue,
        reason: '带 z-index 浮层的包裹节点必须排在后面的兄弟之后',
      );
    });

    test('父节点建了上下文（relative + 显式 z-index）时后代 z-index 不外泄', () {
      final PluginFrameSource source = sourceOf(
        '.root { display: flex; flex-direction: column; width: 200px; height: 160px; }'
        ' .wrap { position: relative; z-index: 0; height: 0; }'
        ' .notice { position: absolute; inset-inline: 0; bottom: 0; z-index: 9;'
        '      height: 20px; background-color: #d29922; }'
        ' .list { height: 80px; background-color: #3fb950; }',
        el('root', <Map<String, dynamic>>[
          el('wrap', <Map<String, dynamic>>[el('notice')]),
          el('list'),
        ]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 160,
      );
      // wrap 建了上下文（z-index: 0），它的后代 z-index: 9 只在自己内部比较：
      // wrap 在兄弟层仍是 0，与 list 同级 → 按 DOM 顺序，wrap 先画。
      expect(
        paintOf(lines, 1) < paintOf(lines, 3),
        isTrue,
        reason: '建立层叠上下文的父节点把后代 z-index 关在自己内部',
      );
    });

    test('z-index: -1 排在最前（在普通流内容之下）', () {
      final PluginFrameSource source = sourceOf(
        '.root { position: relative; width: 200px; height: 120px; }'
        ' .behind { position: absolute; left: 0; top: 0; width: 50px; height: 50px;'
        '      z-index: -1; background-color: #ff0000; }'
        ' .content { width: 100px; height: 40px; background-color: #00ff00; }',
        el('root', <Map<String, dynamic>>[el('content'), el('behind')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 120,
      );
      expect(paintOf(lines, 2), lessThan(paintOf(lines, 1)));
    });
  });

  _stackingProofs();
}

/// 截图证据：层叠顺序（z-index）改前 / 改后的对照。
///
/// 两张图用的是**同一份几何**：浮层在 DOM 里排在卡片之前、且与卡片重叠，
/// 只有 z-index 决定谁盖住谁。
///  - after：走当前实现（z-index: 10 → paintOrder 更大 → 浮层最后画）。
///  - before：同一份 CSS 去掉 z-index。旧实现里 LayoutStyle 根本没有 z-index
///    字段、paintOrder 恒为 0，绘制顺序纯按 DOM，所以「去掉 z-index」与旧代码
///    的像素结果等价。
void _stackingProofs() {
  testWidgets('写下 z-index 的对照截图', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(720, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _loadCjkFont();

    const String absoluteCss = '''
      .shell { position: relative; width: 300px; height: 180px;
               background-color: #eef2f7; }
      .card { position: absolute; left: 40px; top: 40px; width: 200px;
              height: 110px; background-color: #3fb950; border-radius: 12px;
              color: #ffffff; font-size: 16px; padding: 10px; }
      .popover { position: absolute; left: 20px; top: 20px; width: 140px;
                 height: 70px; background-color: #2f81f7; border-radius: 12px;
                 color: #ffffff; font-size: 16px; padding: 10px;
                 z-index: 10; }
    ''';
    const String flowCss = '''
      .stack { display: flex; flex-direction: column; width: 300px; height: 180px;
               background-color: #eef2f7; padding-top: 20px; }
      .row { height: 60px; background-color: #3fb950; color: #ffffff;
             font-size: 16px; padding: 6px; }
      .badge { position: relative; z-index: 5; height: 50px; width: 160px;
               margin-bottom: -30px; background-color: #d29922;
               color: #ffffff; font-size: 16px; padding: 6px; }
    ''';

    await _shot(
      tester,
      'zindex-after',
      _sourceOf(absoluteCss, _absoluteTree()),
    );
    await _shot(
      tester,
      'zindex-before',
      _sourceOf(_stripZIndex(absoluteCss), _absoluteTree()),
    );
    // 真实插件 CSS：SettingsRoot 的 .notice（position: absolute; z-index: 1）
    // 浮在侧栏列表之上。旧实现丢了 z-index，它会被后面的兄弟盖住。
    final String settingsCss = File(
      'test/fixtures/css/plugins/SettingsRoot.module.css',
    ).readAsStringSync();
    const String noticeListCss = '''
      .shell { display: flex; flex-direction: column; position: relative;
               width: 300px; height: 180px; background-color: #eef2f7;
               padding-top: 40px; }
      .list { height: 90px; background-color: #3fb950; color: #ffffff;
              font-size: 16px; padding: 6px; }
      .noticeRow { width: 100%; }
      /* 原版 .notice 是 position: absolute; inset-inline: 0; bottom: 0;
         z-index: 1，而 .noticeRow 高度为 0 —— 提示条浮在下面的列表之上。
         这里把它改成从 row 顶部往下铺 60px，与列表形成真实重叠。 */
      .notice { top: 0; bottom: auto; height: 60px; width: 220px;
                background-color: #d29922; color: #ffffff; font-size: 16px;
                padding: 6px; }
    ''';
    await _shot(
      tester,
      'zindex-real-notice-after',
      _sourceOf(settingsCss + noticeListCss, _noticeTree()),
    );
    await _shot(
      tester,
      'zindex-real-notice-before',
      _sourceOf(_stripZIndex(settingsCss) + noticeListCss, _noticeTree()),
    );
    await _shot(tester, 'zindex-flow-after', _sourceOf(flowCss, _flowTree()));
    await _shot(
      tester,
      'zindex-flow-before',
      _sourceOf(_stripZIndex(flowCss), _flowTree()),
    );
  }, timeout: const Timeout(Duration(seconds: 90)));
}

/// 去掉 CSS 里的 z-index 声明（模拟旧实现：布局层根本不认 z-index）。
String _stripZIndex(String cssText) =>
    cssText.replaceAll(RegExp(r'z-index:\s*-?\d+;'), '');

PluginFrameSource _sourceOf(String cssText, Map<String, dynamic> tree) =>
    PluginFrameSource(
      element: ReactElement.fromJson(tree),
      sheet: CssParser(cssText).parse(),
    );

/// 真实 SettingsRoot 结构：noticeRow 高度 0，.notice 绝对定位浮在下面的 list 上。
Map<String, dynamic> _noticeTree() => <String, dynamic>{
  'type': 'div',
  'props': <String, dynamic>{'className': 'shell'},
  'children': <Map<String, dynamic>>[
    <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': 'noticeRow'},
      'children': <Map<String, dynamic>>[_text('notice', '状态提示')],
    },
    _text('list', '后面的侧栏列表'),
  ],
};

/// 浮层在 DOM 里排在卡片之前、并与卡片重叠。
Map<String, dynamic> _absoluteTree() => <String, dynamic>{
  'type': 'div',
  'props': <String, dynamic>{'className': 'shell'},
  'children': <Map<String, dynamic>>[
    _text('popover', '浮层 z-index: 10'),
    _text('card', '后面的卡片'),
  ],
};

/// 普通流：列方向里 badge 用负 margin 压住下一行的 row。
Map<String, dynamic> _flowTree() => <String, dynamic>{
  'type': 'div',
  'props': <String, dynamic>{'className': 'stack'},
  'children': <Map<String, dynamic>>[
    _text('badge', '普通流 badge z-index: 5'),
    _text('row', '后面的 row'),
  ],
};

Map<String, dynamic> _text(String className, String text) => <String, dynamic>{
  'type': 'div',
  'props': <String, dynamic>{'className': className},
  'children': <Object?>[
    <String, dynamic>{
      'type': '#text',
      'props': <String, dynamic>{'value': text},
    },
  ],
};

/// 渲染一帧并写到 `proofs/<name>.png`。
Future<void> _shot(
  WidgetTester tester,
  String name,
  PluginFrameSource source,
) async {
  final GlobalKey boundaryKey = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      home: DefaultTextStyle(
        style: const TextStyle(fontFamily: _cjkFamily, fontSize: 16),
        child: RepaintBoundary(
          key: boundaryKey,
          child: PluginHostView(
            source: source,
            viewportWidth: 340,
            viewportHeight: 220,
            padding: const EdgeInsets.all(20),
            background: const Color(0xFFFFFFFF),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  final RenderRepaintBoundary boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final ByteData? bytes = await tester.runAsync<ByteData?>(() async {
    final ui.Image image = await boundary.toImage(pixelRatio: 1.0);
    final ByteData? raw = await image.toByteData(
      format: ui.ImageByteFormat.png,
    );
    image.dispose();
    return raw;
  });
  final Directory dir = Directory('proofs');
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  File('proofs/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  expect(bytes.lengthInBytes, greaterThan(2000));
}

const String _cjkFamily = 'DshCjk';

/// 装载一份中文字体（flutter_test 默认只有 Ahem，中文会渲染成方块）。
Future<void> _loadCjkFont() async {
  for (final String path in <String>[
    r'C:\Windows\Fonts\simhei.ttf',
    r'C:\Windows\Fonts\Deng.ttf',
  ]) {
    final File file = File(path);
    if (!file.existsSync()) {
      continue;
    }
    final ByteData data = ByteData.view(file.readAsBytesSync().buffer);
    final FontLoader loader = FontLoader(_cjkFamily)
      ..addFont(Future<ByteData>.value(data));
    await loader.load();
    return;
  }
}
