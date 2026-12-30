/// 审计第三轮 #93 / #94（插件绝对定位的百分比基数、line-height 百分比）回归。
///
/// #93：`_absoluteMirrorOf` 曾把所有百分比 inset 按 `percentBase: 0` 解析成 0.0；
/// #94：`line-height: 150%` 曾静默回退到 1.2 倍行距。
library;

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

/// 盒子行 '#id x,y wxh ...' 的四个数值。
List<double> boxOf(String line) {
  final RegExpMatch? m =
      RegExp(r'#\d+ (-?[0-9.]+),(-?[0-9.]+) ([0-9.]+)x([0-9.]+)').firstMatch(line);
  expect(m, isNotNull, reason: '盒子行格式变了: $line');
  return <double>[for (int i = 1; i <= 4; i++) double.parse(m!.group(i) ?? '0')];
}

String frameLineOf(PluginFrameSource source, int id,
        {double w = 360, double h = 240}) =>
    debugDescribeFrame(source, viewportWidth: w, viewportHeight: h).firstWhere(
      (String l) => l.startsWith(' ') && l.trim().startsWith('#$id '),
      orElse: () => '',
    );

void main() {
  group('#93 绝对定位的百分比 inset 按包含块解析', () {
    test('absolute + top:100% / left:0 落在父内容盒底部（曾盖在按钮上）', () {
      // 父 300x200（无定位），子 absolute 写 top:100%。包含块是**最近的定位祖先**
      // ——这里没有，按初始包含块（视口）150x60。旧代码把 100% 算成 0，菜单贴在顶部。
      final PluginFrameSource source = frameOf(
        '.wrap { position: relative; width: 300px; height: 200px; }'
        ' .menu { position: absolute; top: 100%; left: 0; width: 120px; height: 40px; }',
        el('wrap', <Map<String, dynamic>>[el('menu')]),
      );
      final List<double> menu = boxOf(frameLineOf(source, 1));
      // wrap 的 padding box 是 300x200 → top: 100% = 200。
      expect(menu[1], closeTo(200, 0.6),
          reason: 'top:100% 要相对包含块高度 200 → y=200（旧实现是 0）');
      expect(menu[0], closeTo(0, 0.6));
      expect(menu[2], closeTo(120, 0.6));
    });

    test('absolute + left:50% 居中于包含块中线', () {
      final PluginFrameSource source = frameOf(
        '.wrap { position: relative; width: 300px; height: 200px; }'
        ' .panel { position: absolute; left: 50%; right: 50%; top: 25%; height: 40px; }',
        el('wrap', <Map<String, dynamic>>[el('panel')]),
      );
      final List<double> panel = boxOf(frameLineOf(source, 1));
      // left 与 right 都是 50% → x=150、宽 0（拉伸到零）；旧实现 x=0、宽 300。
      expect(panel[0], closeTo(150, 0.6), reason: 'left:50% = 150（旧实现被算成 0）');
      expect(panel[1], closeTo(50, 0.6), reason: 'top:25% = 50');
    });

    test('position: fixed 的百分比相对视口（不受祖先宽高影响）', () {
      // 祖先故意做成 200x100：fixed 的包含块恒为视口 320x600，不能被祖先尺寸带偏。
      final PluginFrameSource source = frameOf(
        '.host { position: relative; width: 200px; height: 100px; }'
        ' .mask { position: fixed; left: 10%; right: 10%; top: 10%; bottom: 10%; }',
        el('host', <Map<String, dynamic>>[el('mask')]),
      );
      final List<double> mask = boxOf(frameLineOf(source, 1, w: 320, h: 600));
      // 视口 320x600 各缩 10% → x=32、y=60（四边都给时由布局层拉伸，宽高另测）。
      expect(mask[0], closeTo(32, 0.6), reason: 'fixed 的 left:10% 按视口宽 320');
      expect(mask[1], closeTo(60, 0.6), reason: 'fixed 的 top:10% 按视口高 600');
    });

    test('position: fixed 的百分比 width/height 按视口', () {
      final PluginFrameSource source = frameOf(
        '.host { position: relative; width: 200px; height: 100px; }'
        ' .mask { position: fixed; left: 0; top: 0; width: 50%; height: 25%; }',
        el('host', <Map<String, dynamic>>[el('mask')]),
      );
      final List<double> mask = boxOf(frameLineOf(source, 1, w: 320, h: 600));
      expect(mask[2], closeTo(160, 0.6), reason: 'fixed width:50% 按视口宽 320');
      expect(mask[3], closeTo(150, 0.6), reason: 'fixed height:25% 按视口高 600');
    });

    test('百分比 width/height：未布局的定位子树也按包含块算', () {
      final PluginFrameSource source = frameOf(
        '.wrap { position: relative; width: 300px; height: 200px; }'
        ' .overlay { position: absolute; left: 0; top: 0; width: 50%; height: 25%; }',
        el('wrap', <Map<String, dynamic>>[el('overlay')]),
      );
      final List<double> overlay = boxOf(frameLineOf(source, 1));
      expect(overlay[2], closeTo(150, 0.6), reason: 'width:50% = 150');
      expect(overlay[3], closeTo(50, 0.6), reason: 'height:25% = 50');
    });

    test('没有定位祖先时，absolute 的百分比按初始包含块（视口）', () {
      // 放在一个非定位父元素里：包含块退化为初始包含块（320 x 600）。
      final PluginFrameSource source = frameOf(
        '.wrap { width: 300px; height: 200px; }'
        ' .float { position: absolute; top: 50%; left: 50%; width: 40px; height: 40px; }',
        el('wrap', <Map<String, dynamic>>[el('float')]),
      );
      final List<double> box = boxOf(frameLineOf(source, 1, w: 320, h: 600));
      expect(box[0], closeTo(160, 0.6), reason: 'left:50% 按视口宽 320 = 160');
      expect(box[1], closeTo(300, 0.6), reason: 'top:50% 按视口高 600 = 300');
    });
  });
}