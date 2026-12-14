import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:dsh_flutter/ui/plugin_slot_host.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show ByteData, FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 截图：PluginSlotHost（走 mock 内核）把原版 ui-goal 的 GoalBar 画进
/// 「输入框底部 dock」，导出 PNG 到 proofs/。
///
/// 数据来源：
///  * plugin/slots 的 JSON —— 照抄 Engine::PluginSlots 的输出形状，
///    内容取自模拟器上 ui-goal 的真实注册（name=conversation.input.dock,
///    id=goal, order=10）；
///  * plugin/render 的 element —— assets/plugin/ui_goal_tree.json，
///    由内核探针 e2e_goal_probe 从真插件渲染产物导出（一字未改）。
///
/// 为什么不是真机截图：dock 只在「当前会话有进行中的目标」时才有内容
/// （GoalBar 对 loading/null/complete 一律渲染空），构造这个前提要跑通
/// /goal 命令和模型流。所以本图是 mock 驱动的逐像素证据，真机截图另行附上。
void main() {
  late String treeJson;

  // 测试环境没有 asset bundle，且 testWidgets 的 FakeAsync 里真 IO 等不到：
  // 资源内容预读进内存，readPluginAsset 直接命中。
  final Map<String, String> assets = <String, String>{};
  setUpAll(() async {
    treeJson = File('assets/plugin/ui_goal_tree.json').readAsStringSync();
    assets['assets/plugin/ui_goal_tree.json'] = treeJson;
    // 与 loadPluginFrame 的默认级联顺序一致：令牌 → 控件 → 两个 module.css。
    for (final String path in defaultCssFiles) {
      assets[path] = File(path).readAsStringSync();
    }
    assets[defaultIconsPath] = File(defaultIconsPath).readAsStringSync();
    readPluginAsset = (String path) async =>
        assets[path] ?? (throw StateError('测试里没有预读 $path'));
    await _loadCjkFont();
  });

  testWidgets('导出 PluginSlotHost dock 截图', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final _FakeKernel client = _FakeKernel(treeJson);
    final GlobalKey boundaryKey = GlobalKey();

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: DefaultTextStyle(
          style: const TextStyle(fontFamily: _cjkFamily, fontSize: 14),
          child: RepaintBoundary(
            key: boundaryKey,
            child: ColoredBox(
              color: const Color(0xFFFFFFFF),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 40, 16, 16),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFFFF),
                      borderRadius: BorderRadius.circular(28),
                      border: Border.all(color: const Color(0x1A000000), width: 0.5),
                    ),
                    padding: const EdgeInsets.only(top: 8, bottom: 8),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        // 输入框的占位（截图的重点在它下方那条 dock）。
                        Container(
                          margin: const EdgeInsets.fromLTRB(14, 4, 8, 0),
                          alignment: Alignment.centerLeft,
                          height: 36,
                          child: const Text(
                            '发消息或创建任务, / 调用指令',
                            style: TextStyle(color: Color(0xFFADB2B8), fontSize: 14),
                          ),
                        ),
                        PluginSlotHost(
                          slotName: 'conversation.input.dock',
                          client: client,
                          context: const <String, dynamic>{'sessionId': 'sid-shot'},
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // 三帧：清单 → 渲染 → 布局稳定。
    await tester.pump();
    await tester.pump();
    await tester.pump();

    // 文本由 lib/render 用 RichText/CustomPaint 画，不是 Text widget，
    // 所以断言「插件宿主已挂上 + 没有错误条」。
    expect(find.byType(PluginHostView), findsOneWidget);
    expect(find.byType(PluginSlotErrorBar), findsNothing);

    final RenderRepaintBoundary boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final ByteData? bytes = await tester.runAsync<ByteData?>(() async {
      final ui.Image image = await boundary.toImage(pixelRatio: 2.0);
      final ByteData? raw = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return raw;
    });
    final Directory dir = Directory('proofs');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    File('proofs/plugin-slot-dock.png')
        .writeAsBytesSync(bytes!.buffer.asUint8List());
    expect(bytes.lengthInBytes, greaterThan(2000));
  }, timeout: const Timeout(Duration(seconds: 30)));

  /// 对照实验：同一棵元素树（类名 nLMEza_*，与设备上装的 ui-goal 0.0.1-rc.1
  /// 一致），只换样式表来源，导出「无样式 / 有样式」两张图。
  ///
  /// 为什么要这张对照：旧实现在 assets 里冻结的是 0.2.2-rc.5 的 wAZXaW_*，
  /// 与设备的 nLMEza_* 对不上，级联一条都命中不了 —— 画出来就是散落的纯文本。
  testWidgets('导出「类名对不上 vs 从内核取」对照截图', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(720, 300);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final String deviceCss =
        File('test/ui/fixtures/device-scoped-goal-css.json').readAsStringSync();
    final Map<String, dynamic> parsed =
        jsonDecode(deviceCss) as Map<String, dynamic>;
    final List<dynamic> deviceSheets = parsed['stylesheets'] as List<dynamic>;
    final String deviceSheetText =
        (deviceSheets.first as Map<String, dynamic>)['text'] as String;

    // 同一棵树：把探针导出的 wAZXaW_* 换成设备 bundle 的 nLMEza_*。
    final String deviceTree =
        treeJson.replaceAll('wAZXaW_', 'nLMEza_');
    final String frozenCss =
        File('assets/css/GoalBar.module.css').readAsStringSync();

    for (final (String name, String css) in <(String, String)>[
      ('proofs/x1-style-before.png', frozenCss),
      ('proofs/x1-style-after.png', deviceSheetText),
    ]) {
      final GlobalKey key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: DefaultTextStyle(
            style: const TextStyle(fontFamily: _cjkFamily, fontSize: 14),
            child: RepaintBoundary(
              key: key,
              child: ColoredBox(
                color: const Color(0xFFFFFFFF),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 16, 8, 8),
                  child: SizedBox(
                    width: 344,
                    child: PluginSlotHost(
                      slotName: 'conversation.input.dock',
                      client: _FakeKernel(deviceTree, cssText: css),
                      context: const <String, dynamic>{'sessionId': 'sid-x1'},
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final RenderRepaintBoundary boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final ByteData? bytes = await tester.runAsync<ByteData?>(() async {
        final ui.Image image = await boundary.toImage(pixelRatio: 2.0);
        final ByteData? raw =
            await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        return raw;
      });
      File(name).writeAsBytesSync(bytes!.buffer.asUint8List());
      expect(bytes.lengthInBytes, greaterThan(2000));
    }
  }, timeout: const Timeout(Duration(seconds: 30)));
}

/// 只回两个端点的假内核：plugin/slots 给 ui-goal 的注册项，
/// plugin/render 给探针导出的真实元素树。
class _FakeKernel extends DshClient {
  _FakeKernel(this.treeJson, {this.cssText})
      : super(baseUrl: 'http://127.0.0.1:1');

  final String treeJson;

  /// 内核 plugin/slots 里该插件发布的样式表原文；null 表示走 assets 兜底。
  final String? cssText;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    switch (endpoint) {
      case 'plugin/slots':
        return <String, dynamic>{
          'plugins': <Object?>[
            <String, dynamic>{
              'id': 'ui-goal',
              'slots': <Object?>[
                <String, dynamic>{
                  'name': 'conversation.input.dock',
                  'id': 'goal',
                  'order': 10,
                  'locale': 'ui-goal',
                  'hasComponent': true,
                },
              ],
              // 内核透出的插件样式表（Engine::PluginSlots 的 stylesheets）：
              // 主路径就是这些；cssText 为空时不给，让宿主走 assets 兜底。
              // 同步读盘：本用例跑在 FakeAsync 里，异步 IO 等不到回调。
              if (cssText == null)
                'stylesheets': <Object?>[
                  for (final String css in <String>[
                    'assets/css/GoalBar.module.css',
                    'assets/css/GoalCommandInputView.module.css',
                  ])
                    <String, dynamic>{
                      'path': css,
                      'text': File(css).readAsStringSync(),
                    },
                ]
              else
                'stylesheets': <Object?>[
                  <String, dynamic>{
                    'path': 'src/client/GoalBar.module.css',
                    'text': cssText,
                  },
                ],
            },
          ],
        };
      case 'plugin/render':
        return <String, dynamic>{
          'element': treeJsonDecode(treeJson),
          'hookCalls': <Object?>[],
          'effects': <Object?>[],
          'pluginId': 'ui-goal',
          'componentPath': '__dshSlots.goal',
          'hookCount': 0,
        };
      default:
        throw StateError('截图用假内核没有 \$endpoint');
    }
  }
}

Object? treeJsonDecode(String text) => _json.decode(text);

const _json = JsonCodec();

const String _cjkFamily = 'DshCjk';

Future<void> _loadCjkFont() async {
  const List<String> candidates = <String>[
    r'C:\Windows\Fonts\simhei.ttf',
    r'C:\Windows\Fonts\Deng.ttf',
    r'C:\Windows\Fonts\NotoSansSC-VF.ttf',
  ];
  for (final String path in candidates) {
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
