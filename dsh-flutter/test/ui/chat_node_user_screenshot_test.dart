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

/// 截图与断言：conversation.chat.node 的 user 渲染器。
///
/// 数据全部是**真机产物**，没有 mock：
///  * fixtures/chat-node-user-tree.json —— emulator-5554 上对
///    session-a19e320f-d707-4698-896b-1b270f123c98 调
///    plugin/render { componentPath: '__dshSlots.user' } 得到的内核元素树原文；
///  * fixtures/chat-node-user-slots.json —— 同一次运行里 plugin/slots 给
///    ui-chat 的注册项（只保留 key=user 那一条）与它的 16 份样式表原文。
///
/// 这棵树是内核 ctx-data.js 的 foldChatNodes() 从 session/messages 折叠出的
/// ChatNode（{kind:'user', data:{seq,time,content,source}}）经原版
/// UserMessageNodeView 渲染的结果，所以「用户名/正文/时间」都来自真实事件流。
void main() {
  late String treeJson;
  late String slotsJson;

  final Map<String, String> assets = <String, String>{};
  setUpAll(() async {
    treeJson = File('test/ui/fixtures/chat-node-user-tree.json').readAsStringSync();
    slotsJson = File('test/ui/fixtures/chat-node-user-slots.json').readAsStringSync();
    for (final String path in defaultCssFiles) {
      assets[path] = File(path).readAsStringSync();
    }
    assets[defaultIconsPath] = File(defaultIconsPath).readAsStringSync();
    readPluginAsset = (String path) async =>
        assets[path] ?? (throw StateError('测试里没有预读 $path'));
    await _loadCjkFont();
  });

  testWidgets('元素树来自真实事件流：正文与时间是会话日志里的值', (WidgetTester tester) async {
    final Map<String, dynamic> tree =
        jsonDecode(treeJson) as Map<String, dynamic>;
    final List<String> texts = <String>[];
    void walk(Object? node) {
      if (node is! Map) return;
      if (node['type'] == '#text') {
        final Object? props = node['props'];
        if (props is Map && props['value'] is String) {
          texts.add(props['value'] as String);
        }
      }
      final Object? children = node['children'];
      if (children is List) {
        for (final Object? child in children) {
          walk(child);
        }
      }
    }

    walk(tree);
    // 「列一下文件」是会话 session-a19e320f 的真实首条用户消息
    // （session/messages 的 seq=0，time=1795430698474）。
    expect(texts, contains('列一下文件'));
    // 时间标签由 time=1795430698474 经原版 formatMessageClock 渲染。
    expect(texts.any((String t) => t.contains('11月23日')), isTrue,
        reason: '时间标签必须来自真实事件的 time 字段：$texts');
  });

  testWidgets('导出 conversation.chat.node/user 截图', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(760, 520);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final _FakeKernel client = _FakeKernel(treeJson, slotsJson);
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
                padding: const EdgeInsets.fromLTRB(16, 24, 16, 16),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    width: 344,
                    child: PluginSlotHost(
                      slotName: 'conversation.chat.node',
                      client: client,
                      context: const <String, dynamic>{
                        'sessionId': 'session-a19e320f-d707-4698-896b-1b270f123c98',
                      },
                      padding: const EdgeInsets.fromLTRB(0, 4, 0, 4),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // 样式装载是异步的（readPluginAsset + 令牌表求值）。三帧只够画到「清单
    // 已到、样式还没合完」的中间态，导出的会是一张空白图（实测过：3 帧 =
    // 全白，12 帧 × 50ms = 17 种颜色）。这里给足帧数。
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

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
    File('proofs/chat-node-user.png').writeAsBytesSync(bytes!.buffer.asUint8List());
    expect(bytes.lengthInBytes, greaterThan(2000));
  }, timeout: const Timeout(Duration(seconds: 30)));
}

/// 只回两个端点的假内核：plugin/slots 与 plugin/render 都给真机抓下来的原文。
class _FakeKernel extends DshClient {
  _FakeKernel(this.treeJson, this.slotsJson)
      : super(baseUrl: 'http://127.0.0.1:1');

  final String treeJson;
  final String slotsJson;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    switch (endpoint) {
      case 'plugin/slots':
        return jsonDecode(slotsJson) as Map<String, dynamic>;
      case 'plugin/render':
        return <String, dynamic>{
          'element': jsonDecode(treeJson),
          'hookCalls': <Object?>[],
          'effects': <Object?>[],
          'pluginId': '@deepseek-ai_dsh-client-ui-chat',
          'componentPath': '__dshSlots.user',
          'hookCount': 0,
          'hookOwner': 'fiber',
        };
      default:
        throw StateError('截图用假内核没有 $endpoint');
    }
  }
}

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

