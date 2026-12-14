import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/react/element.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show ByteData, FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// _layoutStyleOf 的接线测试：CSS 的 grid / anchor 属性必须真的搬进布局层。
///
/// 背景：这一层以前把 display 写死成 'flex'，grid-template-columns 根本没进
/// LayoutStyle，所以 lib/layout/grid.dart 写好了也没人调用。这组测试直接
/// 看「布局层拿到了什么」，与几何断言分开 —— 几何错和接线没接是两回事。

/// 用一段 CSS 与一棵元素树构造渲染输入。
PluginFrameSource frameOf(String cssText, Map<String, dynamic> tree) {
  return PluginFrameSource(
    element: ReactElement.fromJson(tree),
    sheet: CssParser(cssText).parse(),
  );
}

Map<String, dynamic> el(String className, [List<Map<String, dynamic>> children = const []]) =>
    <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': className},
      'children': children,
    };

/// 取某个 id 的布局样式诊断行。
String styleLine(PluginFrameSource source, int id, {double width = 360}) {
  final List<String> lines = debugDescribeLayoutStyles(
    source,
    viewportWidth: width,
    viewportHeight: 240,
  );
  return lines.firstWhere((String line) => line.startsWith('#$id '),
      orElse: () => '');
}

void main() {
  group('display 不再写死 flex', () {
    test('grid 容器进布局层时 display 是 grid', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid; grid-template-columns: 100px 1fr; }',
        el('a'),
      );
      final String line = styleLine(source, 0);
      expect(line, contains('display=grid'));
      expect(line, contains('cols=[100.0px, 1.0fr]'));
    });

    test('flex 容器仍然是 flex（既有行为不变）', () {
      final PluginFrameSource source = frameOf(
        '.a { display: flex; }',
        el('a'),
      );
      expect(styleLine(source, 0), contains('display=flex'));
    });

    test('display: none 仍然不参与流式布局', () {
      final PluginFrameSource source = frameOf(
        '.a { display: none; } .b { display: grid; }',
        el('a', <Map<String, dynamic>>[el('b')]),
      );
      final String root = styleLine(source, 0);
      expect(root, contains('display=none'));
      expect(styleLine(source, 1), contains('display=grid'));
    });

    test('inline-grid 也走网格（isGrid 认 inline-grid）', () {
      final PluginFrameSource source = frameOf(
        '.a { display: inline-grid; grid-template-columns: repeat(2, 1fr); }',
        el('a'),
      );
      final String line = styleLine(source, 0);
      expect(line, contains('display=inline-grid'));
      expect(line, contains('repeat(2, 1.0fr)'));
    });

    test('block（普通块级）不再被当成 grid，也不是 none', () {
      final PluginFrameSource source = frameOf(
        '.a { display: block; }',
        el('a'),
      );
      expect(styleLine(source, 0), contains('display=block'));
    });
  });

  group('grid-template-columns / rows 换算成 layout.GridTrack', () {
    test('固定 px + minmax(0, 1fr)', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid;'
        ' grid-template-columns: 188px minmax(0, 1fr);'
        ' grid-template-rows: auto minmax(0, 1fr); }',
        el('a'),
      );
      final String line = styleLine(source, 0);
      expect(line, contains('cols=[188.0px, minmax(0.0px, 1.0fr)]'));
      expect(line, contains('rows=[auto, minmax(0.0px, 1.0fr)]'));
    });

    test('repeat(3, 1fr) 保留 repeat 语义交给布局层展开', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid; grid-template-columns: repeat(3, 1fr); }',
        el('a'),
      );
      expect(styleLine(source, 0), contains('repeat(3, 1.0fr)'));
    });

    test('百分比与 em 轨道：百分比原样传，em 用 ValueContext 压成 px', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid; grid-template-columns: 50% 2em; font-size: 10px; }',
        el('a'),
      );
      expect(styleLine(source, 0), contains('cols=[50.0%, 20.0px]'));
    });

    test('repeat(auto-fill, minmax(150px, 1fr)) 的负次数原样传', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid;'
        ' grid-template-columns: repeat(auto-fill, minmax(150px, 1fr)); }',
        el('a'),
      );
      final String line = styleLine(source, 0);
      expect(line, contains('repeat(-2, minmax(150.0px, 1.0fr))'));
    });
  });

  group('grid-column / grid-row / auto-flow / justify-* 一并搬运', () {
    test('grid-column: 2 / -1、grid-row: span 2', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid; grid-template-columns: 1fr 1fr; }'
        ' .b { grid-column: 2 / -1; grid-row: span 2; }',
        el('a', <Map<String, dynamic>>[el('b')]),
      );
      final String line = styleLine(source, 1);
      expect(line, contains('col=GridPlacement(start: 2, end: -1, span: 1)'));
      expect(line, contains('row=GridPlacement(start: null, end: null, span: 2)'));
    });

    test('grid-auto-flow / justify-items / justify-self', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid; grid-auto-flow: column dense;'
        ' justify-items: center; }'
        ' .b { justify-self: end; }',
        el('a', <Map<String, dynamic>>[el('b')]),
      );
      final String root = styleLine(source, 0);
      expect(root, contains('autoFlow=column dense'));
      expect(root, contains('justifyItems=center'));
      expect(styleLine(source, 1), contains('justifySelf=end'));
    });
  });

  group('grid 真的参与几何布局', () {
    test('两列固定轨道：子项按列排而不是堆叠', () {
      final PluginFrameSource source = frameOf(
        '.a { display: grid; grid-template-columns: 50px 50px; width: 100px; }'
        ' .b { height: 10px; }',
        el('a', <Map<String, dynamic>>[el('b'), el('b')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 100,
        viewportHeight: 40,
      );
      // 诊断行格式：<缩进>#<id> x,y WxH ...
      expect(lines.length, greaterThanOrEqualTo(3));
      expect(lines[1].trim(), startsWith('#1 0.0,0.0 50.0x10.0'));
      expect(lines[2].trim(), startsWith('#2 50.0,0.0 50.0x10.0'));
    });
  });

  group('anchor 接进布局', () {
    test('anchor-name 的盒子作为锚点，position-area 浮层落到它下面', () {
      final PluginFrameSource source = frameOf(
        '.root { position: relative; width: 300px; height: 200px; }'
        ' .trigger { anchor-name: --btn; margin-left: 40px;'
        ' margin-top: 20px; width: 60px; height: 30px; }'
        ' .tip { position: absolute; position-anchor: --btn;'
        ' position-area: bottom; justify-self: start;'
        ' width: 80px; height: 20px; }',
        el('root', <Map<String, dynamic>>[
          el('trigger'),
          el('tip'),
        ]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 300,
        viewportHeight: 200,
      );
      // #1 = trigger @ (40,20) 60x30；#2 = 浮层，应落在锚点下方 (40,50)。
      expect(lines[1].trim(), startsWith('#1 40.0,20.0 60.0x30.0'));
      expect(lines[2].trim(), startsWith('#2 40.0,50.0 80.0x20.0'));
    });

    test('anchor() 函数定位：top: calc(anchor(bottom) + 4px) 生效', () {
      final PluginFrameSource source = frameOf(
        '.root { position: relative; width: 300px; height: 200px; }'
        ' .trigger { anchor-name: --t; margin-left: 30px; margin-top: 20px;'
        ' width: 50px; height: 24px; }'
        ' .pop { position: absolute; position-anchor: --t;'
        ' top: calc(anchor(bottom) + 4px); left: anchor(left);'
        ' width: 90px; height: 18px; }',
        el('root', <Map<String, dynamic>>[el('trigger'), el('pop')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 300,
        viewportHeight: 200,
      );
      // 锚点 (30,20) 50x24 → 浮层贴在它下面 4px：y = 20+24+4 = 48。
      expect(lines[2].trim(), startsWith('#2 30.0,48.0 90.0x18.0'));
    });

    test('普通 top/left 绝对定位仍然生效（不回归）', () {
      final PluginFrameSource source = frameOf(
        '.root { position: relative; width: 200px; height: 100px; }'
        ' .pop { position: absolute; top: 10px; left: 20px;'
        ' width: 30px; height: 15px; }',
        el('root', <Map<String, dynamic>>[el('pop')]),
      );
      final List<String> lines = debugDescribeFrame(
        source,
        viewportWidth: 200,
        viewportHeight: 100,
      );
      expect(lines[1].trim(), startsWith('#1 20.0,10.0 30.0x15.0'));
    });
  });

  group('真实插件 CSS：ui-settings 的 SettingsRoot 面板', () {
    late String settingsCss;
    late List<String> tokens;

    setUpAll(() {
      settingsCss =
          File('test/fixtures/css/plugins/SettingsRoot.module.css').readAsStringSync();
      tokens = <String>[
        for (final String path in <String>[
          'test/fixtures/css/design-platform.css',
          'test/fixtures/css/base-tokens.css',
          'test/fixtures/css/elevation-tokens.css',
        ])
          File(path).readAsStringSync(),
      ];
    });

    PluginFrameSource panelWith(String cssText) {
      final List<CssRule> rules = <CssRule>[];
      Map<String, String> variables = const <String, String>{};
      for (final String text in tokens) {
        final CssStyleSheet sheet = CssParser(text).parse();
        rules.addAll(sheet.rules);
        if (variables.isEmpty) {
          variables = sheet.variables;
        }
      }
      rules.addAll(CssParser(cssText).parse().rules);
      return PluginFrameSource(
        element: ReactElement.fromJson(<String, dynamic>{
          'type': 'div',
          'props': <String, dynamic>{'className': 'panel'},
          'children': <Map<String, dynamic>>[
            _tapLabel('navTitle', '设置'),
            _tapLabel('header', '模型'),
            _tapLabel('nav', '通用'),
            _tapLabel('options', '主题'),
          ],
        }),
        sheet: CssStyleSheet(rules: rules, variables: variables),
      );
    }

    test('grid 生效：四个 shell 座落进 188px + 1fr 的 2x2 网格', () {
      final List<String> lines = debugDescribeFrame(
        panelWith(settingsCss),
        viewportWidth: 1000,
        viewportHeight: 700,
      );
      // 188px 左列 + minmax(0, 1fr) 右列；首行 54px（header 的高度），其余给第二行。
      expect(lines[1].trim(), startsWith('#1 0.0,0.0 188.0x54.0'));
      expect(lines[2].trim(), startsWith('#2 188.0,0.0 612.0x54.0'));
      expect(lines[3].trim(), startsWith('#3 0.0,54.0 188.0x598.0'));
      expect(lines[4].trim(), startsWith('#4 188.0,54.0 612.0x598.0'));
    });

    test('对照：旧行为（display 写死 flex）会把四个座挤在一行', () {
      final List<String> lines = debugDescribeFrame(
        // 旧 _layoutStyleOf 就是无条件把非 none 的 display 覆盖成 flex。
        panelWith(settingsCss.replaceAll('display: grid;', 'display: flex;')),
        viewportWidth: 1000,
        viewportHeight: 700,
      );
      // 全在第一行（y=0），且没有一列是 188px：grid-template-columns 完全没生效。
      for (final int i in <int>[1, 2, 3, 4]) {
        expect(lines[i].trim(), contains(',0.0 '));
      }
      expect(lines[2].trim(), isNot(startsWith('#2 188.0')));
    });
  });

  _screenshotProofs();
}

Map<String, dynamic> _tapLabel(String className, String label) => <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': className},
      'children': <Object?>[
        <String, dynamic>{
          'type': '#text',
          'props': <String, dynamic>{'value': label},
        },
      ],
    };

/// 截图证据：把原版 SettingsRoot 的面板与锚点浮层真的画成 PNG，落到 proofs/。
///
/// 为什么截图也算「接线测试」：几何断言证明数字对，截图证明这些数字真的变成了
/// 像素。两个对照都框在同一份原版 CSS 上：after 走当前 _layoutStyleOf，
/// before 是旧行为的等价物（把 display: grid 覆盖成 flex，旧代码就是这么写的）。
void _screenshotProofs() {
  testWidgets('写下 grid / anchor 的对照截图', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _loadCjkFont();

    // 可视化叠加：只加底色、不加任何影响布局的属性，用来在截图里看清四个格子
    // 各自占哪块区域（原版这几个 class 是透明的，靠父面板底色透出来）。
    const String tint = '''
      .navTitle { background-color: #2f81f7; }
      .header { background-color: #3fb950; }
      .nav { background-color: #d29922; }
      .options { background-color: #a371f7; }
    ''';
    final String settingsCss =
        File('test/fixtures/css/plugins/SettingsRoot.module.css').readAsStringSync();

    await _shot(tester, 'c1-grid-settings-after', _panelSource(settingsCss + tint));
    await _shot(
      tester,
      'c1-grid-settings-before',
      _panelSource(settingsCss.replaceAll('display: grid;', 'display: flex;') + tint),
    );
    await _shot(tester, 'c1-anchor-popover', _anchorSource());
  }, timeout: const Timeout(Duration(seconds: 90)));
}

/// 原版 SettingsRoot 面板 + 令牌表。
PluginFrameSource _panelSource(String settingsCss) {
  final List<CssRule> rules = <CssRule>[];
  Map<String, String> variables = const <String, String>{};
  for (final String path in <String>[
    'test/fixtures/css/design-platform.css',
    'test/fixtures/css/base-tokens.css',
    'test/fixtures/css/elevation-tokens.css',
  ]) {
    final CssStyleSheet sheet = CssParser(File(path).readAsStringSync()).parse();
    rules.addAll(sheet.rules);
    if (variables.isEmpty) {
      variables = sheet.variables;
    }
  }
  rules.addAll(CssParser(settingsCss).parse().rules);
  return PluginFrameSource(
    element: ReactElement.fromJson(<String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': 'panel'},
      'children': <Map<String, dynamic>>[
        _tapLabel('navTitle', '设置'),
        _tapLabel('header', '模型'),
        _tapLabel('nav', '通用'),
        _tapLabel('options', '主题'),
      ],
    }),
    sheet: CssStyleSheet(rules: rules, variables: variables),
  );
}

/// 锚点浮层：两个触发按钮各带一个 anchor-name，两个浮层分别用 position-area
/// 与 anchor() 定位（原版 Menu / Tooltip 就是这样把浮层贴到锚点上的）。
PluginFrameSource _anchorSource() {
  const String css = '''
    .shell { position: relative; width: 360px; height: 220px; padding: 16px;
             color: #1f2329; }
    .trigger { anchor-name: --menu-trigger; margin-left: 24px; margin-top: 16px;
               width: 132px; height: 40px; background-color: #e8eefc;
               border-radius: 12px; font-size: 14px; }
    .trigger2 { anchor-name: --second-trigger; margin-left: 200px; margin-top: 12px;
                width: 96px; height: 40px; background-color: #e8eefc;
                border-radius: 12px; font-size: 14px; }
    .menu { position: absolute; position-anchor: --menu-trigger;
            position-area: bottom; justify-self: start;
            width: 180px; height: 84px; background-color: #ffffff;
            border: 1px solid #d0d4da; border-radius: 12px;
            box-shadow: 0 8px 24px rgba(0,0,0,0.18);
            padding: 10px; font-size: 14px; }
    .menu2 { position: absolute; position-anchor: --second-trigger;
             top: calc(anchor(bottom) + 6px); left: anchor(left);
             width: 120px; height: 60px; background-color: #ffffff;
             border: 1px solid #d0d4da; border-radius: 12px;
             box-shadow: 0 8px 24px rgba(0,0,0,0.18);
             padding: 10px; font-size: 14px; }
  ''';
  final CssStyleSheet sheet = CssParser(css).parse();
  return PluginFrameSource(
    element: ReactElement.fromJson(<String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': 'shell'},
      'children': <Map<String, dynamic>>[
        _tapLabel('trigger', '菜单触发按钮'),
        _tapLabel('trigger2', '第二个锚点'),
        _tapLabel('menu', '锚点浮层：position-area bottom'),
        _tapLabel('menu2', 'anchor(bottom) + 6px'),
      ],
    }),
    sheet: sheet,
  );
}

/// 渲染一帧并写到 proofs/<name>.png。
Future<void> _shot(WidgetTester tester, String name, PluginFrameSource source) async {
  final bool anchor = name.contains('anchor');
  final GlobalKey boundaryKey = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      home: DefaultTextStyle(
        style: const TextStyle(fontFamily: _cjkFamily, fontSize: 14),
        child: RepaintBoundary(
          key: boundaryKey,
          child: PluginHostView(
            source: source,
            viewportWidth: anchor ? 460 : 1000,
            viewportHeight: anchor ? 320 : 700,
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
    final ByteData? raw = await image.toByteData(format: ui.ImageByteFormat.png);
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
    final FontLoader loader = FontLoader(_cjkFamily)..addFont(Future<ByteData>.value(data));
    await loader.load();
    return;
  }
}

