import 'dart:io';

import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter_test/flutter_test.dart';

/// 插件宿主视图的单测：直接读内核探针产出的真实 fixture 与 CSS。
void main() {
  setUp(() {
    readPluginAsset = (String path) async => File(path).readAsString();
  });

  test('装载 fixture + 样式表', () async {
    final PluginFrameSource source = await loadPluginFrame();
    expect(source.element.type, 'div');
    expect(source.element.className, contains('wAZXaW_dock'));
    expect(source.sheet.rules, isNotEmpty);
    expect(source.sheet.variables.keys, contains('--dsw-radius-md'));
    expect(source.icons.keys, contains('goal-outline'));
  });

  test('元素树结构：dock > bar > (glyph/span/span/actions>button*3)', () async {
    final PluginFrameSource source = await loadPluginFrame();
    final ReactElement dock = source.element;
    expect(dock.children.length, 1);
    final ReactElement bar = dock.children.first;
    expect(bar.className, contains('wAZXaW_bar'));
    final List<String> tags = bar.children.map((ReactElement e) => e.type).toList();
    expect(tags, <String>['span', 'span', 'span', 'div']);
    final ReactElement actions = bar.children.last;
    expect(actions.children.length, 3);
    for (final ReactElement button in actions.children) {
      expect(button.type, 'button');
    }
  });
}
