/// 审计第二轮 #64 / #67 / #68 / #69（plugin_host_view 的 CSS → LayoutStyle 适配）。
///
/// 前两条用几何断言（debugDescribeFrame 的盒子行），后两条直接断言布局层拿到的值
/// （debugDescribeLayoutStyles 的行），因为百分比换算发生在适配层而不在求解器里。
library;

import 'dart:io';

import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter_test/flutter_test.dart';

PluginFrameSource frameOf(String cssText, Map<String, dynamic> tree) =>
    PluginFrameSource(
      element: ReactElement.fromJson(tree),
      sheet: CssParser(cssText).parse(),
    );

Map<String, dynamic> el(String className,
        [List<Map<String, dynamic>> children = const <Map<String, dynamic>>[]]) =>
    <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': className},
      'children': children,
    };

/// 盒子行的形状：'#id x,y wxh ...'。
List<double> boxOf(String frameLine) {
  final RegExpMatch? m =
      RegExp(r'#\d+ (-?[0-9.]+),(-?[0-9.]+) ([0-9.]+)x([0-9.]+)')
          .firstMatch(frameLine);
  expect(m, isNotNull, reason: '盒子行格式变了: $frameLine');
  return <double>[
    for (int i = 1; i <= 4; i++) double.parse(m!.group(i) ?? '0'),
  ];
}

String frameLineOf(PluginFrameSource source, int id,
        {double w = 360, double h = 240}) =>
    // 只看**子行**（有缩进）：容器行也有 #0，按 trim 匹配会命中容器自己。
    debugDescribeFrame(source, viewportWidth: w, viewportHeight: h)
        .firstWhere(
          (String l) => l.startsWith(' ') && l.trim().startsWith('#$id '),
          orElse: () => '',
        );

String styleLineOf(PluginFrameSource source, int id,
        {double w = 360, double h = 240}) =>
    debugDescribeLayoutStyles(source, viewportWidth: w, viewportHeight: h)
        .firstWhere((String l) => l.startsWith('#$id '), orElse: () => '');

void main() {
  setUp(() {
    readPluginAsset = (String path) async => File(path).readAsString();
  });

  group('#64 grid 的缺省 justify-content 是 normal（auto 轨道吃满容器）', () {
    test('未声明 justify-content 时 auto 列分摊余量', () {
      final PluginFrameSource source = frameOf(
        'div { display: grid; grid-template-columns: auto auto; width: 300px; }'
        ' .a { width: 40px; height: 10px; } .b { width: 60px; height: 10px; }',
        el('grid', <Map<String, dynamic>>[el('a'), el('b')]),
      );
      // 轨道吃满：两列是 140 / 160（内容 40/60 再各分 100）。子项自己写了 width，
      // 按 Grid 规范不随轨道拉伸，所以看的是第二列的**起点**。曾经整组贴左（40）。
      final List<double> b = boxOf(frameLineOf(source, 2));
      expect(b[0], closeTo(140, 0.6),
          reason: '缺省 normal 等价 stretch：auto 轨道必须吃满容器');
    });

    test('显式 justify-content: start 仍然压成内容宽（不回归）', () {
      final PluginFrameSource source = frameOf(
        'div { display: grid; grid-template-columns: auto auto; width: 300px;'
        ' justify-content: start; } .a { width: 40px; height: 10px; }'
        ' .b { width: 60px; height: 10px; }',
        el('grid', <Map<String, dynamic>>[el('a'), el('b')]),
      );
      final List<double> b = boxOf(frameLineOf(source, 2));
      expect(b[0], closeTo(40, 0.6), reason: '显式 start：轨道压成内容宽，第二列从 40 起');
    });
  });

  group('#67 子元素百分比高度按父内容盒', () {
    test('height: 120px 卡片里的 height: 100% 子元素是 120，不是视口高', () {
      final PluginFrameSource source = frameOf(
        '.card { width: 200px; height: 120px; } .inner { width: 100px; height: 100%; }',
        el('card', <Map<String, dynamic>>[el('inner')]),
      );
      final List<double> inner = boxOf(frameLineOf(source, 1, h: 600));
      expect(inner[3], closeTo(120, 0.6),
          reason: '百分比高度相对父内容盒（曾经按视口 600 求解）');
    });

    test('border-box + padding 时先扣减再作子级基数', () {
      final PluginFrameSource source = frameOf(
        '.card { width: 200px; height: 120px; padding: 10px; border: 5px solid #000;'
        ' box-sizing: border-box; } .inner { width: 50px; height: 100%; }',
        el('card', <Map<String, dynamic>>[el('inner')]),
      );
      final List<double> inner = boxOf(frameLineOf(source, 1, h: 600));
      expect(inner[3], closeTo(90, 0.6), reason: '120 - (10+5)*2 = 90');
    });

    test('显式 px 高度的子元素不受影响（不回归）', () {
      final PluginFrameSource source = frameOf(
        '.card { width: 200px; height: 120px; } .inner { width: 50px; height: 40px; }',
        el('card', <Map<String, dynamic>>[el('inner')]),
      );
      final List<double> inner = boxOf(frameLineOf(source, 1, h: 600));
      expect(inner[3], closeTo(40, 0.6));
    });
  });

  group('#68 flex-basis 百分比按容器主轴', () {
    test('column 容器 flex-basis: 50% 用高度（主轴）基数', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: column; width: 300px; height: 200px; }'
        ' .a { flex-basis: 50%; }',
        el('card', <Map<String, dynamic>>[el('a')]),
      );
      // flex-basis 是主轴尺寸，写进盒高；但交叉轴上的 stretch 会把宽度铺满。
      final List<double> a = boxOf(frameLineOf(source, 1));
      expect(a[3], closeTo(100, 0.6), reason: 'column 主轴 = 高度：50% × 200 = 100');
    });

    test('column-reverse 同样是高度主轴', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: column-reverse; width: 300px; height: 200px; }'
        ' .a { flex-basis: 25%; }',
        el('card', <Map<String, dynamic>>[el('a')]),
      );
      final List<double> a = boxOf(frameLineOf(source, 1));
      expect(a[3], closeTo(50, 0.6), reason: '25% × 200 = 50');
    });

    test('row 容器 flex-basis: 50% 用宽度（主轴）基数', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: row; width: 300px; height: 200px; }'
        ' .a { flex-basis: 50%; }',
        el('card', <Map<String, dynamic>>[el('a')]),
      );
      final List<double> a = boxOf(frameLineOf(source, 1));
      // 主轴是宽度：50% × 300 = 150；交叉轴（高）由 stretch 铺满 200。
      expect(a[2], closeTo(150, 0.6), reason: 'row 主轴 = 宽度：50% × 300 = 150');
      expect(a[3], closeTo(200, 0.6));
    });

    test('未声明 flex-direction 时按 CSS 初始值 row（宽度基数）', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; width: 300px; height: 200px; } .a { flex-basis: 50%; }',
        el('card', <Map<String, dynamic>>[el('a')]),
      );
      final List<double> a = boxOf(frameLineOf(source, 1));
      expect(a[2], closeTo(150, 0.6));
    });
  });

  group('#69 百分比 gap 按对应轴换算（row-gap=块轴/column-gap=行内轴）', () {
    test('column 容器：row-gap 50% 按高度（块轴）', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: column; width: 200px; height: 300px;'
        ' row-gap: 50%; } .a { height: 10px; } .b { height: 10px; }',
        el('card', <Map<String, dynamic>>[el('a'), el('b')]),
      );
      final List<double> b = boxOf(frameLineOf(source, 2));
      // row-gap = 50% × 300 = 150；column 容器里 row-gap 就是主轴间距 → y = 10 + 150。
      expect(b[1], closeTo(160, 0.6),
          reason: 'column 方向的 row-gap 按块轴 150，第二项 y = 10 + 150');
    });

    test('column 容器：column-gap 50% 按宽度（行内轴），不动主轴', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: column; width: 200px; height: 300px;'
        ' column-gap: 50%; } .a { height: 10px; } .b { height: 10px; }',
        el('card', <Map<String, dynamic>>[el('a'), el('b')]),
      );
      final List<double> b = boxOf(frameLineOf(source, 2));
      // column 容器里 column-gap 是交叉轴间距：主轴 y 不受影响（仍是 10）。
      expect(b[1], closeTo(10, 0.6),
          reason: 'column 方向的 column-gap 属交叉轴，不能挤动主轴');
    });

    test('row 容器：column-gap 50% 按宽度（行内轴），是主轴间距', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: row; width: 200px; height: 300px;'
        ' column-gap: 50%; } .a { width: 10px; height: 10px; } .b { width: 10px; height: 10px; }',
        el('card', <Map<String, dynamic>>[el('a'), el('b')]),
      );
      final List<double> b = boxOf(frameLineOf(source, 2));
      // column-gap = 50% × 200 = 100；row 容器里它就是主轴间距 → x = 10 + 100。
      expect(b[0], closeTo(110, 0.6),
          reason: 'row 方向的 column-gap 按行内轴 100，第二项 x = 10 + 100');
    });

    test('row 容器：row-gap 50% 按高度（块轴），不动主轴', () {
      final PluginFrameSource source = frameOf(
        '.card { display: flex; flex-direction: row; width: 200px; height: 300px;'
        ' row-gap: 50%; } .a { width: 10px; height: 10px; } .b { width: 10px; height: 10px; }',
        el('card', <Map<String, dynamic>>[el('a'), el('b')]),
      );
      final List<double> b = boxOf(frameLineOf(source, 2));
      // row 容器里 row-gap 是交叉轴间距：主轴 x 不受影响（仍是 10）。
      expect(b[0], closeTo(10, 0.6),
          reason: 'row 方向的 row-gap 属交叉轴，不能挤动主轴');
    });
  });
}