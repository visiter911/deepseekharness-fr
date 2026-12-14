/// margin:auto 的几何语义：吃掉剩余空间，不是占 0 像素。
///
/// 背景（真机实测）：目标条与 TODO 面板的 CSS 都写 \`margin: 0 auto\`，
/// 而布局层曾把它按 0 处理，于是所有这类卡片一律贴左：
/// 目标条左边界 89、TODO 卡左边界 77，而输入卡白底是 73..302 ——
/// 本该居中显示的卡片全都挤在左半边，右边空出一大块。
library;

import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter_test/flutter_test.dart';

PluginFrameSource _frame(String cssText, Map<String, dynamic> tree) => PluginFrameSource(
      element: ReactElement.fromJson(tree),
      sheet: CssParser(cssText).parse(),
    );

Map<String, dynamic> _el(String cls, [List<Map<String, dynamic>> kids = const []]) =>
    <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': cls},
      'children': kids,
    };

/// 从 debugDescribeFrame 的一行里取 x / width。
({double x, double w}) _box(PluginFrameSource source, int id,
    {double viewport = 320}) {
  final List<String> lines = debugDescribeFrame(
    source,
    viewportWidth: viewport,
    viewportHeight: 400,
  );
  final String line = lines.firstWhere((String l) => l.trimLeft().startsWith('#$id '));
  final RegExpMatch m = RegExp(r'#\d+ ([0-9.-]+),([0-9.-]+) ([0-9.-]+)x([0-9.-]+)')
      .firstMatch(line.trim())!;
  return (x: double.parse(m.group(1)!), w: double.parse(m.group(3)!));
}

void main() {
  test('column 容器里 margin:0 auto 让子元素水平居中', () {
    // 交叉轴是水平方向：margin-left/right:auto 吃掉剩余宽度。
    const String css = '''
.host { display: flex; flex-direction: column; width: 230px; }
.card { width: 158px; margin: 0 auto; }
''';
    final PluginFrameSource source = _frame(css, _el('host', <Map<String, dynamic>>[_el('card')]));
    final ({double x, double w}) card = _box(source, 1);
    // 230 - 158 = 72 → 两侧各 36。
    expect(card.w, 158.0);
    expect(card.x, 36.0, reason: 'margin:0 auto 应当把 72px 剩余空间均分，而不是贴左（x=0）');
  });

  test('row 容器里 margin:auto 也居中（主轴）', () {
    const String css = '''
.host { display: flex; flex-direction: row; width: 230px; }
.card { width: 100px; margin: 0 auto; }
''';
    final PluginFrameSource source = _frame(css, _el('host', <Map<String, dynamic>>[_el('card')]));
    final ({double x, double w}) card = _box(source, 1);
    // 230 - 100 = 130 → 两侧各 65。
    expect(card.x, 65.0);
  });

  test('只有一侧 auto 时吃掉全部剩余空间（推到另一端）', () {
    const String css = '''
.host { display: flex; flex-direction: column; width: 230px; }
.card { width: 100px; margin-left: auto; }
''';
    final PluginFrameSource source = _frame(css, _el('host', <Map<String, dynamic>>[_el('card')]));
    final ({double x, double w}) card = _box(source, 1);
    expect(card.x, 130.0, reason: 'margin-left:auto 独占全部 130px 剩余空间');
  });

  test('auto 与显式外边距混用：显式那侧照常占位', () {
    const String css = '''
.host { display: flex; flex-direction: column; width: 230px; }
.card { width: 100px; margin: 0 10px 0 auto; }
''';
    final PluginFrameSource source = _frame(css, _el('host', <Map<String, dynamic>>[_el('card')]));
    final ({double x, double w}) card = _box(source, 1);
    // 230 - 100 - 10(右显式) = 120 剩余，全部给左侧 auto → x = 120。
    expect(card.x, 120.0);
  });

  test('没有 auto 时 justify-content 仍然生效（不被 auto 分支吞掉）', () {
    const String css = '''
.host { display: flex; flex-direction: column; width: 230px; }
.card { width: 100px; }
''';
    final PluginFrameSource source = _frame(css, _el('host', <Map<String, dynamic>>[_el('card')]));
    final ({double x, double w}) card = _box(source, 1);
    expect(card.x, 0.0, reason: '默认 align-items:stretch 下不给 auto 的定宽元素贴左');
  });
}
