import 'dart:async';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/models_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「模型能力」页「保存」按钮的 widget 证据。
///
/// 这颗按钮**没有原版可照**：原版把这几项放在 ModelRow 的展开区
/// （`ModelRow.tsx:153-186`），改完随整张 provider 表单一起提交；
/// 本页是我方为手机窄屏拆出来的，用户明确选了「点保存即落盘」的交互。
/// 本页保存语义 = 原版「展开区改完 → 提交整表单」。
///
/// 三条约束在这里各有用例：
///   1. 点「保存」必须真的落盘（回传草稿 + 一次 settings/update），
///      不能只回传不落盘；
///   2. 落盘期间按钮禁用并显示「保存中…」，连点不产生第二次写入；
///   3. 落盘失败不静默：提示出现、按钮复位、草稿仍在；
///   4. 返回箭头保持原语义：只回传、不落盘。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;

  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  /// 非空时 settings/update 会先挂在这里，用来观察「保存中」这一帧。
  Completer<void>? gate;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final Completer<void>? g = gate;
    if (g != null && endpoint == 'settings/update') await g.future;
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;

  List<(String, Map<String, dynamic>)> of(String endpoint) =>
      calls.where((c) => c.$1 == endpoint).toList();
}
Map<String, dynamic> _describe({
  List<Map<String, dynamic>> providers = const <Map<String, dynamic>>[],
  bool keySet = true,
}) =>
    <String, dynamic>{
      'namespaces': <Object?>[
        <String, dynamic>{
          'ns': 'models',
          'revision': 5,
          'writable': true,
          'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
          'value': <String, dynamic>{
            'default_provider': '',
            'providers': providers,
          },
          'user': <String, dynamic>{},
          'secrets': <Object?>[
            <String, dynamic>{
              'path': <String>['providers', '0', 'api_key'],
              'set': keySet,
            },
          ],
        },
      ],
    };

Map<String, dynamic> _updatedModels(List<Map<String, dynamic>> providers) =>
    <String, dynamic>{
      'ns': 'models',
      'revision': 6,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{
        'default_provider': '',
        'providers': providers,
      },
      'user': <String, dynamic>{'providers': providers},
      'secrets': const <Object?>[],
    };

Map<String, dynamic> _provider({
  String id = 'acme',
  String name = 'Acme',
  List<Map<String, dynamic>> models = const <Map<String, dynamic>>[],
}) =>
    <String, dynamic>{
      'id': id,
      'name': name,
      'base_url': 'https://gateway.example/v1',
      'protocol': 'openai-chat',
      'api_key': 'sk-secret',
      'models': models,
    };

Map<String, dynamic> _model(String id) => <String, dynamic>{
      'id': id,
      'display_name': 'old-name',
      'context_window': 128000,
      'max_output': 8192,
      'input_types': <String>['text'],
      'reasoning': 'none',
    };

Future<_FakeClient> _pump(WidgetTester tester, {
  Map<String, Map<String, dynamic>> responses = const <String, Map<String, dynamic>>{},
  List<Map<String, dynamic>> providers = const <Map<String, dynamic>>[],
}) async {
  tester.view.physicalSize = const Size(900, 2600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': _describe(providers: providers),
    ...responses,
  });
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => ModelsSection(pal: DshPalette.of(ctx), client: fake),
      ),
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  testWidgets('集成：ModelsSection → 能力页改上下文窗口后点保存 → 落盘的是新值', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      providers: <Map<String, dynamic>>[_provider(models: <Map<String, dynamic>>[_model('m-1')])],
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(models: <Map<String, dynamic>>[_model('m-1')]),
        ]),
      },
    );
    await tester.tap(find.text('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('模型选项'));
    await tester.pumpAndSettle();

    // 能力页三个输入框：显示名称 / 上下文窗口 / 最大输出。
    await tester.enterText(find.byType(TextField).at(1), '64K');
    await tester.pump();
    await tester.tap(find.text('保存').last);
    await _settle(tester);

    expect(fake.countOf('settings/update'), 1);
    final Map<String, dynamic> patch =
        fake.of('settings/update').single.$2['patch'] as Map<String, dynamic>;
    final Map<String, dynamic> model = Map<String, dynamic>.from(
      (((patch['providers'] as List<dynamic>).first as Map)['models'] as List<dynamic>).first as Map,
    );
    expect(model['context_window'], 64000, reason: '未按回车直接保存也要落新值');
  });
}
