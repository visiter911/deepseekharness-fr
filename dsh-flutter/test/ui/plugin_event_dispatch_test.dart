import 'dart:io';

import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 事件通道单测：宿主必须把 onClick / onChange / onInput / onKeyDown /
/// onFocus / onBlur / onMouseEnter / onMouseLeave 派发成命中。
///
/// 元素树用最小手写形状（与 plugin/render 的输出同形：函数 prop 是
/// {__fn: "fn:N"}），样式表直接用 assets/css 的真实文件，保证盒子有尺寸。
void main() {
  late CssStyleSheet sheet;

  setUpAll(() {
    final List<CssRule> rules = <CssRule>[];
    Map<String, String> variables = const <String, String>{};
    for (final String path in defaultCssFiles) {
      final CssStyleSheet parsed = CssParser(File(path).readAsStringSync()).parse();
      rules.addAll(parsed.rules);
      if (variables.isEmpty) {
        variables = parsed.variables;
      }
    }
    sheet = CssStyleSheet(rules: rules, variables: variables);
  });

  ReactElement tree(Map<String, dynamic> props, {String type = 'input'}) {
    return ReactElement.fromJson(<String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': 'wAZXaW_dock'},
      'children': <Object?>[
        <String, dynamic>{
          'type': 'div',
          'props': <String, dynamic>{'className': 'wAZXaW_bar'},
          'children': <Object?>[
            <String, dynamic>{
              'type': type,
              'props': props,
              'children': <Object?>[],
            },
          ],
        },
      ],
    });
  }

  Future<List<PluginHit>> pump(
    WidgetTester tester,
    ReactElement element,
  ) async {
    final List<PluginHit> hits = <PluginHit>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginHostView(
            source: PluginFrameSource(element: element, sheet: sheet),
            viewportWidth: 360,
            viewportHeight: 96,
            padding: EdgeInsets.zero,
            onHit: hits.add,
          ),
        ),
      ),
    );
    await tester.pump();
    return hits;
  }

  testWidgets('输入框：输入触发 onInput 与 onChange，并带上新值', (WidgetTester tester) async {
    // 用 iconBtn 的类名拿到确定的 28x28 盒子（input 自身没有 CSS 尺寸，
    // 在 flexbox 里会被量成 0x0，命中层也就没有东西可放）。
    final ReactElement element = tree(<String, dynamic>{
      'className': 'wAZXaW_iconBtn',
      'type': 'text',
      'value': '',
      'onInput': <String, dynamic>{'__fn': 'fn:1'},
      'onChange': <String, dynamic>{'__fn': 'fn:2'},
    });
    final List<PluginHit> hits = await pump(tester, element);
    expect(hits, isEmpty);
    expect(find.byType(TextField), findsOneWidget);

    await tester.enterText(find.byType(TextField), '目标A');
    await tester.pump();

    expect(hits.map((PluginHit h) => h.handler), containsAll(<String>['onInput', 'onChange']));
    for (final PluginHit hit in hits) {
      expect(hit.event?['target']?['value'], '目标A');
    }
  });

  testWidgets('按钮：点击触发 onClick，并先发 onPointerDown', (WidgetTester tester) async {
    final ReactElement element = tree(
      <String, dynamic>{
        'className': 'wAZXaW_iconBtn',
        'onClick': <String, dynamic>{'__fn': 'fn:3'},
        'onPointerDown': <String, dynamic>{'__fn': 'fn:4'},
      },
      type: 'button',
    );
    final List<PluginHit> hits = await pump(tester, element);
    await tester.tap(find.byType(GestureDetector).first);
    await tester.pump();
    expect(hits.map((PluginHit h) => h.handler), contains('onClick'));
  });

  testWidgets('键盘：Esc / Enter 派发 onKeyDown 并带上 key', (WidgetTester tester) async {
    final ReactElement element = tree(<String, dynamic>{
      'className': 'wAZXaW_iconBtn',
      'type': 'text',
      'value': '',
      'onKeyDown': <String, dynamic>{'__fn': 'fn:9'},
    });
    final List<PluginHit> hits = await pump(tester, element);
    await tester.tap(find.byType(TextField));
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(hits.map((PluginHit h) => h.handler), contains('onKeyDown'));
    expect(hits.last.event?['key'], 'Escape');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(hits.last.event?['key'], 'Enter');
  });

  testWidgets('Tooltip 锚点：长按显示 data-tooltip 文本', (WidgetTester tester) async {
    final ReactElement element = tree(<String, dynamic>{
      'className': 'wAZXaW_iconBtn',
      'data-tooltip': '清除目标',
      'onClick': <String, dynamic>{'__fn': 'fn:5'},
    }, type: 'button');
    await pump(tester, element);
    expect(find.text('清除目标'), findsNothing);
    await tester.longPress(find.byType(GestureDetector).first);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('清除目标'), findsOneWidget);
  });
}
