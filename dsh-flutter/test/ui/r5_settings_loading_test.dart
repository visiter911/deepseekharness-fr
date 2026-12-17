import 'dart:async';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/image_section.dart';
import 'package:dsh_flutter/ui/settings/models_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// R5：设置页首次进入时的加载反馈。
///
/// 旧行为：`SettingsData.loading` 期间整页只剩一个转圈，看不出点进了哪一页
/// （慢网时像点击没生效）。新行为只改**加载态的画法**：先画本页页头（标题 +
/// 说明），正文位置给一行「正在读取设置…」+ 小 spinner；加载完成后的完整表单
/// 与旧实现逐行一致（数据加载与逻辑一处未动）。
class _SlowClient extends DshClient {
  _SlowClient(this.responses, this.gate) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;

  /// describe 在它完成之前一直挂着：用来把界面停在 loading 态上断言。
  final Completer<void> gate;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    if (endpoint == 'settings/describe') await gate.future;
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }
}

Map<String, dynamic> _modelsDescribe() => <String, dynamic>{
  'writable': true,
  'namespaces': <Object?>[
    <String, dynamic>{
      'ns': 'models',
      'revision': 1,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{'default_provider': '', 'providers': <Object?>[]},
      'user': <String, dynamic>{},
      'secrets': const <Object?>[],
    },
  ],
};

Map<String, dynamic> _imageDescribe() => <String, dynamic>{
  'writable': true,
  'namespaces': <Object?>[
    <String, dynamic>{
      'ns': 'image',
      'revision': 1,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{'base_url': '', 'api_key': ''},
      'user': <String, dynamic>{},
      'secrets': const <Object?>[],
    },
  ],
};

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

Future<_SlowClient> _pump(
  WidgetTester tester,
  Widget Function(DshPalette pal, DshClient client) build,
  Map<String, dynamic> describe,
) async {
  final Completer<void> gate = Completer<void>();
  final _SlowClient fake = _SlowClient(<String, Map<String, dynamic>>{
    'settings/describe': describe,
  }, gate);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => build(DshPalette.of(ctx), fake),
      ),
    ),
  ));
  await tester.pump();
  return fake;
}

void main() {
  testWidgets('模型页加载中：先显示标题与简介 + 「正在读取设置…」', (WidgetTester tester) async {
    await _pump(
      tester,
      (DshPalette pal, DshClient client) => ModelsSection(pal: pal, client: client),
      _modelsDescribe(),
    );
    final String text = _texts(tester);
    // 页头文案照原版 locale（title「模型」/ intro 原文）。
    expect(text.contains('模型'), isTrue);
    expect(text.contains('填入各提供商的 API 密钥即可使用其模型。'), isTrue);
    // 加载反馈：一行文案 + 一个小 spinner。
    expect(text.contains('正在读取设置…'), isTrue);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('图像生成页加载中：先显示标题与简介 + 「正在读取设置…」', (WidgetTester tester) async {
    await _pump(
      tester,
      (DshPalette pal, DshClient client) => ImageSection(pal: pal, client: client),
      _imageDescribe(),
    );
    final String text = _texts(tester);
    expect(text.contains('图像生成'), isTrue);
    expect(text.contains('正在读取设置…'), isTrue);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('加载完成后恢复完整表单（加载文案与 spinner 消失）', (WidgetTester tester) async {
    final Completer<void> gate = Completer<void>();
    final _SlowClient fake = _SlowClient(<String, Map<String, dynamic>>{
      'settings/describe': _modelsDescribe(),
    }, gate);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => ModelsSection(pal: DshPalette.of(ctx), client: fake),
        ),
      ),
    ));
    await tester.pump();
    expect(_texts(tester).contains('正在读取设置…'), isTrue);
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(_texts(tester).contains('正在读取设置…'), isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    // 完整表单回来了：页头仍在、添加入口也在。
    expect(_texts(tester).contains('添加模型提供商'), isTrue);
  });
}
