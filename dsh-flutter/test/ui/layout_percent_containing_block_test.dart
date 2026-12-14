/// 百分比尺寸必须相对**包含块**求解，不能相对视口。
///
/// 背景（真机实测）：TODO 面板与目标条都写
///   width: calc(100% - var(--dsh-composer-side-clearance) - ...)
///   max-width: calc(var(--dsh-composer-card-max-width) - ...)
/// 而这条渲染路径曾一律用 view.viewportWidth 当 percentBase。视口宽 320 时
/// `100%` 被提前算成 320px，于是 `calc(100% - 64px)` = 256px；可卡片真正
/// 所在的那一列只有 ~148px —— 卡片按 256px 排版后被父容器裁掉一截，
/// 屏幕上是「任务  2 已完成 · 1 进…」只露出半行。
///
/// 这组测试钉住两层：
///   1) 嵌套容器的 100% 随父内容宽度变化，而不是钉在视口；
///   2) 扣减量（padding/border）在 border-box 下正确参与包含块计算。
library;

import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter_test/flutter_test.dart';

PluginFrameSource frameOf(String cssText, Map<String, dynamic> tree) {
  return PluginFrameSource(
    element: ReactElement.fromJson(tree),
    sheet: CssParser(cssText).parse(),
  );
}

Map<String, dynamic> el(
  String className, [
  List<Map<String, dynamic>> children = const <Map<String, dynamic>>[],
]) =>
    <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': className},
      'children': children,
    };

/// 取某个 id 的 w= / maxW= 数值。
double? widthOf(PluginFrameSource source, int id, {double viewport = 320}) {
  final List<String> lines = debugDescribeLayoutStyles(
    source,
    viewportWidth: viewport,
    viewportHeight: 620,
  );
  final String line = lines.firstWhere((String l) => l.startsWith('#$id '));
  final RegExpMatch? m = RegExp(r' w=([0-9.]+|null)').firstMatch(line);
  final String? raw = m?.group(1);
  return raw == null || raw == 'null' ? null : double.parse(raw);
}

void main() {
  test('嵌套容器的 100% 跟随父内容宽度，而不是视口宽度', () {
    // 外层窄列 148px，内层 width:100% - 0 —— 内层必须是 148，不是 320。
    const String css = '''
.col {
  width: 148px;
  padding: 6px 8px;
  box-sizing: border-box;
}
.card {
  width: 100%;
}
''';
    final PluginFrameSource source = frameOf(
      css,
      el('col', <Map<String, dynamic>>[el('card')]),
    );
    // #0 是外层列（148），#1 是内层卡片 —— 内容盒 = 148 - 8 - 8 = 132。
    expect(widthOf(source, 0), 148.0);
    expect(
      widthOf(source, 1),
      132.0,
      reason: 'width:100% 应相对父级内容盒 132px，而不是视口 320px',
    );
  });

  test('calc(100% - Npx) 在真实窄列里算出的就是列宽', () {
    const String css = '''
.lXshSW_root {
  box-sizing: border-box;
  width: calc(100% - 16px - 16px - 8px - 8px - 8px - 8px);
  max-width: calc(780px - 8px - 8px - 8px - 8px);
}
''';
    // 外层不设宽度，宽度由根视口决定：320。
    final PluginFrameSource source = frameOf(
      css,
      el('outer', <Map<String, dynamic>>[el('lXshSW_root')]),
    );
    expect(
      widthOf(source, 1),
      256.0,
      reason: '320 - 64 = 256；根层仍应按视口（初始包含块）求值',
    );
  });

  test('百分比在 border-box 下先扣 padding/border 再作子级基座', () {
    const String css = '''
.box {
  box-sizing: border-box;
  width: 200px;
  padding: 10px;
  border: 2px solid #888;
}
.inner { width: 50%; }
''';
    final PluginFrameSource source = frameOf(
      css,
      el('box', <Map<String, dynamic>>[el('inner')]),
    );
    // 内容盒 = 200 - (10+10+2+2) = 176；子级 50% = 88。
    expect(widthOf(source, 1), 88.0);
  });

  test('没有包含块时根节点按视口求解（与 Web 初始包含块一致）', () {
    const String css = '.root { width: 50%; }';
    final PluginFrameSource source = frameOf(css, el('root'));
    expect(widthOf(source, 0, viewport: 320), 160.0);
    expect(widthOf(source, 0, viewport: 400), 200.0);
  });
}
