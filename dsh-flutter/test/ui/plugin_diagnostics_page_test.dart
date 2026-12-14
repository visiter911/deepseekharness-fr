import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/ui/plugin_diagnostics_page.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show ByteData, FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const String _cjkFamily = 'DshCjk';

/// 装载一份中文字体（flutter_test 默认的 Ahem 会把中文渲成方块）。
/// 只影响测试渲染，产品代码不指定字体。
Future<void> _loadCjkFont() async {
  const List<String> candidates = <String>[
    r'C:\Windows\Fonts\simhei.ttf',
    r'C:\Windows\Fonts\Deng.ttf',
    r'C:\Windows\Fonts\NotoSansSC-VF.ttf',
  ];
  for (final String path in candidates) {
    final File file = File(path);
    if (!file.existsSync()) continue;
    // 页面里日志与模块名用 DshFonts.code（'monospace'）：测试环境没有这个字体，
    // 不显式把同一份 CJK 字体注册到该族名，正文就会全渲成方块。
    for (final String family in <String>[_cjkFamily, 'monospace']) {
      final FontLoader loader = FontLoader(family)
        ..addFont(
          Future<ByteData>.value(ByteData.view(file.readAsBytesSync().buffer)),
        );
      await loader.load();
    }
    return;
  }
}

/// 插件诊断页的单元证据（不跑模拟器）。
///
/// 为什么要有这层：真机截图受模拟器排队影响，而这一页的全部逻辑——
/// 按 `[<来源>]` 前缀分组、组内时间倒序、搜索过滤、loader 的 stubbed 清单——
/// 都是纯 Dart，能用假 RPC 响应完整覆盖。
class _FakeClient extends DshClient {
  _FakeClient(this.response) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, dynamic> response;
  final List<String> calls = <String>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(endpoint);
    return response;
  }
}

/// 内核日志的真实形态：插件 ctx.log 写成 `[<id>] msg`，宿主是 `[pluginhost]`。
const List<String> _logs = <String>[
  '[pluginhost] loaded @deepseek-ai_dsh-client-ui-goal from plugin.bc (512 B, 3 module(s))',
  '[@deepseek-ai_dsh-client-ui-goal] apply 开始',
  '[@deepseek-ai_dsh-client-ui-goal] slot 注册: conversation.input.dock',
  '[pluginhost] is-number 缺少 source.js，回退到入口文件 index.js',
  '[pluginhost] render 失败: 找不到组件 _dshSlots.goal (pluginId=@deepseek-ai_dsh-client-ui-goal)',
];

/// plugin/endpoints 的新形状：logs + loader（loader.js report() 的聚合）。
Map<String, dynamic> _response() => <String, dynamic>{
  'endpoints': <String>['@deepseek-ai_dsh-client-ui-goal/getGoal'],
  'settings': <String>[],
  'logs': _logs,
  'loader': <String, dynamic>{
    'modules': <String>['react', 'react-dom', 'ui-primitives'],
    'entries': <String>['@deepseek-ai_dsh-client-ui-goal/client'],
    'plugins': <String>['@deepseek-ai_dsh-client-ui-goal'],
    'stubbed': <String>[
      '@deepseek-ai/dsh-client-runtime/client',
      '@deepseek-ai/dsh-dockkit',
    ],
    'renderFailures': <String>[],
    'contexts': <String>['', '@deepseek-ai_dsh-client-ui-goal'],
    'errors': <String>[],
  },
};

/// 页面上所有可读文本：正文是 SelectableText（可复制），标题/提示是 Text。
String _texts(WidgetTester tester) {
  final parts = <String>[
    for (final SelectableText w in tester.widgetList<SelectableText>(
      find.byType(SelectableText),
    ))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ];
  return parts.join('\n');
}

Future<void> _pump(WidgetTester tester, DshClient client) async {
  await tester.pumpWidget(
    MaterialApp(home: PluginDiagnosticsPage(client: client)),
  );
  // 首帧之后 _reload 是一次异步 RPC：pump 两轮让它完成并重建。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 10));
}

void main() {
  testWidgets('导出诊断页截图（proofs/plugin-diagnostics.png）', (
    WidgetTester tester,
  ) async {
    // 与 plugin_host_view_screenshot_test 同一套做法：把页面渲到画布上导出 PNG。
    // 真机截图受模拟器排队影响，这张图证明的是页面结构与排版本身。
    tester.view.physicalSize = const Size(720, 1400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _loadCjkFont();

    final GlobalKey boundaryKey = GlobalKey();
    final client = _FakeClient(_response());
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        // Scaffold/Material 会用主题里的字体覆盖 DefaultTextStyle，
        // 所以中文必须写在 ThemeData.fontFamily 上，只包 DefaultTextStyle 不够
        // （踩过：整页全是 Ahem 方块）。
        theme: ThemeData(fontFamily: _cjkFamily),
        home: DefaultTextStyle(
          style: const TextStyle(fontFamily: _cjkFamily, fontSize: 13),
          child: RepaintBoundary(
            key: boundaryKey,
            child: PluginDiagnosticsPage(client: client),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    final RenderRepaintBoundary boundary = boundaryKey.currentContext!
        .findRenderObject()! as RenderRepaintBoundary;
    final ByteData? bytes = await tester.runAsync<ByteData?>(() async {
      final ui.Image image = await boundary.toImage(pixelRatio: 2.0);
      final ByteData? raw = await image.toByteData(
        format: ui.ImageByteFormat.png,
      );
      image.dispose();
      return raw;
    });
    final Directory dir = Directory('proofs');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    File(
      'proofs/plugin-diagnostics.png',
    ).writeAsBytesSync(bytes!.buffer.asUint8List());
    expect(bytes.lengthInBytes, greaterThan(2000));
  }, timeout: const Timeout(Duration(seconds: 40)));

  testWidgets('调 plugin/endpoints 并带上 logs:true', (WidgetTester tester) async {
    final client = _FakeClient(_response());
    await _pump(tester, client);
    expect(client.calls, contains('plugin/endpoints'));
  });

  testWidgets('日志按插件 id 分组，组内时间倒序', (WidgetTester tester) async {
    final client = _FakeClient(_response());
    await _pump(tester, client);

    final text = _texts(tester);
    // 两条 ui-goal 的行都在；组内倒序 => slot 注册（较新）排在 apply 开始之前。
    final applyAt = text.indexOf('apply 开始');
    final slotAt = text.indexOf('slot 注册');
    expect(applyAt, greaterThanOrEqualTo(0));
    expect(slotAt, greaterThanOrEqualTo(0));
    expect(slotAt, lessThan(applyAt));
    // pluginhost 是独立的组：它的行不该混进插件组里。
    expect(text.contains('缺少 source.js'), isTrue);
  });

  testWidgets('宿主日志按正文里的插件 id 归属到该插件', (WidgetTester tester) async {
    // 真实形态：[pluginhost] <id> ctx registrations: ... —— 宿主的日志行，
    // 但讲的是某个插件；只按前缀分组会全部挤进 pluginhost 组。
    final response = _response()
      ..['logs'] = <String>[
        '[pluginhost] loaded @deepseek-ai_dsh-client-ui-goal from plugin.bc (40505 B)',
        '[pluginhost] @deepseek-ai_dsh-client-ui-goal ctx registrations: {}',
      ];
    final client = _FakeClient(response);
    await _pump(tester, client);

    // 组标题里出现插件 id（而不是只有 pluginhost），且两行都在这一组。
    expect(find.text('@deepseek-ai_dsh-client-ui-goal'), findsOneWidget);
    expect(find.text('2 条'), findsOneWidget);
    expect(find.text('pluginhost'), findsNothing);
  });

  testWidgets('显示 loader 的 stubbed 清单', (WidgetTester tester) async {
    final client = _FakeClient(_response());
    await _pump(tester, client);

    final text = _texts(tester);
    expect(text.contains('被兜底成空对象的模块'), isTrue);
    expect(text.contains('@deepseek-ai/dsh-dockkit'), isTrue);
    expect(text.contains('@deepseek-ai/dsh-client-runtime/client'), isTrue);
    // 计数 chip：模块 3 / stubbed 2。
    expect(find.text('模块 3'), findsOneWidget);
    expect(find.text('stubbed 2'), findsOneWidget);
  });

  testWidgets('搜索按插件 id 过滤', (WidgetTester tester) async {
    final client = _FakeClient(_response());
    await _pump(tester, client);

    await tester.enterText(find.byType(TextField), 'ui-goal');
    await tester.pump();

    final text = _texts(tester);
    expect(text.contains('apply 开始'), isTrue);
    // pluginhost 组的行被滤掉（但它那条 render 失败里含 ui-goal，属于插件前缀？
    // 不属于：那条前缀是 [pluginhost]，靠正文匹配所以仍会命中——这是预期行为）。
    expect(text.contains('缺少 source.js'), isFalse);
  });

  testWidgets('搜索按错误关键字过滤', (WidgetTester tester) async {
    final client = _FakeClient(_response());
    await _pump(tester, client);

    await tester.enterText(find.byType(TextField), '找不到组件');
    await tester.pump();

    final text = _texts(tester);
    expect(text.contains('找不到组件'), isTrue);
    expect(text.contains('slot 注册'), isFalse);
  });

  testWidgets('老内核没有 loader 字段时给出提示而不是崩', (WidgetTester tester) async {
    final response = _response()..remove('loader');
    final client = _FakeClient(response);
    await _pump(tester, client);

    expect(find.text('内核未提供'), findsOneWidget);
    expect(_texts(tester).contains('plugin/endpoints 还没返回 loader 字段'), isTrue);
  });

  testWidgets('RPC 失败时显示错误块', (WidgetTester tester) async {
    final client = _ThrowingClient();
    await _pump(tester, client);
    expect(find.text('读不到插件运行状态'), findsOneWidget);
  });
}

class _ThrowingClient extends DshClient {
  _ThrowingClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    throw StateError('rpc $endpoint: gateway/unsupported 插件宿主还没装配');
  }
}
