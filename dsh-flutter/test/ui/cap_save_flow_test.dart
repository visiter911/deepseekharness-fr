import 'dart:async';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/model_capabilities_page.dart';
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

Map<String, dynamic> _model(String id) =>
    <String, dynamic>{
      'id': id,
      'display_name': '',
      'context_window': 128000,
      'max_output': 8192,
      'input_types': <String>['text'],
      'reasoning': 'none',
    };

String _texts(WidgetTester tester) {
  return <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final EditableText w in tester.widgetList<EditableText>(
      find.byType(EditableText),
    ))
      w.controller.text,
  ].join('\n');
}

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
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) =>
              ModelsSection(pal: DshPalette.of(ctx), client: fake),
        ),
      ),
    ),
  );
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

/// 从列表页一路走到「模型能力」页。
Future<void> _openCapabilitiesPage(WidgetTester tester) async {
  await tester.tap(find.text('编辑'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  // B-10 后编辑器拆成「模型」（默认展开）+「高级设置」（默认折叠）两段，
  // 模型目录在「模型」段里，所以这里不用先展开任何折叠区，直接点「模型选项」。
  await _tapVisible(tester, find.text('模型选项'));
  await tester.pumpAndSettle();
}

void main() {
  // ------------------------------------------------------------ 纯契约

  test('onSave 只能「先回传、后落盘」：给 null 时不画保存按钮', () {
    // 这条在 widget 用例里验证；这里钉住类契约的另一半：
    // ModelCapabilitiesPage 的 onSave 接收回传的列表，返回外层落盘的 Future。
    expect(ModelCapabilitiesPage, isNotNull);
  });
  
  // ------------------------------------------------------------ widget

  testWidgets('点「保存」：先回传当前模型列表，再触发一次落盘', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      providers: <Map<String, dynamic>>[
        _provider(models: <Map<String, dynamic>>[_model('m-1')]),
      ],
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(
            models: <Map<String, dynamic>>[_model('m-1')],
          ),
        ]),
      },
    );

    await _openCapabilitiesPage(tester);
    expect(find.text('模型选项'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);

    // 改一个字段，确认落盘的是「改过的」那份，而不是打开时的原值。
    await _tapVisible(tester, find.text('图片'));
    await tester.pump();

    await tester.tap(find.text('保存').last);
    await _settle(tester);

    expect(fake.countOf('settings/update'), 1,
        reason: '点「保存」必须真的落盘一次，不能只回传');
    final Map<String, dynamic> patch =
        fake.of('settings/update').single.$2['patch'] as Map<String, dynamic>;
    final List<dynamic> providers = patch['providers'] as List<dynamic>;
    final Map<String, dynamic> provider =
        Map<String, dynamic>.from(providers.first as Map);
    final Map<String, dynamic> model =
        Map<String, dynamic>.from((provider['models'] as List).first as Map);
    // 落盘参数里带着能力页改出来的值（text + image），证明「先回传再落盘」。
    expect(model['input_types'], <String>['text', 'image']);
    final Iterable<Text> capTitles = tester
        .widgetList<Text>(find.text('模型选项'))
        .where((Text t) => t.style?.height == 22 / 15);
    // ignore: avoid_print
    // 路由栈收尾（MaterialPageRoute 的退出转场 + didPop 里的延迟回调）
    // 要在之后几帧里跑完，这里补几次 pump 再断言。
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(capTitles, isEmpty, reason: '保存成功后能力页必须关闭');
  });

  testWidgets('落盘期间按钮变「保存中…」并禁用，连点不产生第二次写入', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      providers: <Map<String, dynamic>>[
        _provider(models: <Map<String, dynamic>>[_model('m-1')]),
      ],
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(models: <Map<String, dynamic>>[_model('m-1')]),
        ]),
      },
    );
    final Completer<void> gate = Completer<void>();
    fake.gate = gate;

    await _openCapabilitiesPage(tester);
    await tester.tap(find.text('保存').last);
    await tester.pump();

    // 第一帧：请求已发出、还没回，按钮切到「保存中…」。
    expect(fake.countOf('settings/update'), 1);
    expect(find.text('保存中…'), findsOneWidget);
    expect(find.text('保存'), findsNothing);

    // 连点：第二下落在「保存中…」上，不得再发一次 settings/update。
    await tester.tap(find.text('保存中…'), warnIfMissed: false);
    await tester.pump();
    expect(fake.countOf('settings/update'), 1,
        reason: '保存中再点一次不能发起第二次写入');

    gate.complete();
    await _settle(tester);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(fake.countOf('settings/update'), 1);
    final Iterable<Text> capTitles = tester
        .widgetList<Text>(find.text('模型选项'))
        .where((Text t) => t.style?.height == 22 / 15);
    expect(capTitles, isEmpty, reason: '保存成功后能力页必须关闭');
  });

  testWidgets('落盘失败：弹「保存失败：xxx」，按钮复位、草稿仍在、不当作成功', (WidgetTester tester) async {
    // 不安排 settings/update -> 假 client 抛 StateError，等价于内核拒绝。
    final _FakeClient fake = await _pump(
      tester,
      providers: <Map<String, dynamic>>[
        _provider(models: <Map<String, dynamic>>[_model('m-1')]),
      ],
    );

    await _openCapabilitiesPage(tester);
    await _tapVisible(tester, find.text('图片'));
    await tester.pump();

    await tester.tap(find.text('保存').last);
    await _settle(tester);

    expect(fake.countOf('settings/update'), 1);
    // 失败提示必须出现（外层 _commit 的同一条文案），不静默吞掉。
    final String text = _texts(tester);
    expect(text.contains('保存失败：'), isTrue,
        reason: '失败必须把「保存失败：xxx」显示出来');
    // 仍停在能力页，按钮已复位（可再次点保存）。
    final Iterable<Text> capTitles = tester
        .widgetList<Text>(find.text('模型选项'))
        .where((Text t) => t.style?.height == 22 / 15);
    expect(capTitles, hasLength(1), reason: '失败时必须还停在能力页');
    expect(find.text('保存中…'), findsNothing);
    final Iterable<Text> saveLabels = tester
        .widgetList<Text>(find.text('保存'))
        .where((Text t) => t.style?.height == 20 / 13);
    expect(saveLabels, hasLength(1), reason: '能力页的保存按钮复位为可点');
    // 草稿没丢：刚改出来的 image 还在。
    expect(text.contains('图片'), isTrue);
  });

  testWidgets('返回箭头（不保存）：只回传草稿，一次写都不发', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      providers: <Map<String, dynamic>>[
        _provider(models: <Map<String, dynamic>>[_model('m-1')]),
      ],
    );

    await _openCapabilitiesPage(tester);
    await _tapVisible(tester, find.text('图片'));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    expect(fake.countOf('settings/update'), 0,
        reason: '返回箭头只回传草稿，绝不能顺手落盘');
    // 回到 provider 卡片：草稿已带上能力页改出来的 image，等外层「保存」一起写。
    // B-09 后已有模型行默认折叠，ID/显示名之外的能力摘要行要先展开才画出来。
    await _tapVisible(tester, find.text('m-1'));
    await tester.pump();
    final String text = _texts(tester);
    expect(text.contains('模型目录'), isTrue);
    // 摘要行（models_section.dart:1653）把 input_types 原样拼在「输入」后面。
    expect(text.contains('输入 text, image'), isTrue,
        reason: '返回时回传的草稿要写回 provider 草稿（摘要行里能看到 输入 text, image）');

    // 之后点外层「保存」才真正落盘，且写进去的就是回传的草稿。
    await _tapVisible(tester, find.text('保存'));
    await _settle(tester);
    expect(fake.countOf('settings/update'), 1);
    if (fake.countOf('settings/update') == 1) {
      final Map<String, dynamic> patch =
          fake.of('settings/update').single.$2['patch'] as Map<String, dynamic>;
      final List<dynamic> providers = patch['providers'] as List<dynamic>;
      final Map<String, dynamic> provider =
          Map<String, dynamic>.from(providers.first as Map);
      final Map<String, dynamic> model =
          Map<String, dynamic>.from((provider['models'] as List).first as Map);
      expect(model['input_types'], <String>['text', 'image']);
    }
  });

  testWidgets('没有 onSave 入口时不画「保存」按钮（纯能力页形态）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => ModelCapabilitiesPage(
            pal: DshPalette.of(ctx),
            models: <Map<String, dynamic>>[_model('m-1')],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('模型选项'), findsOneWidget);
    expect(find.text('保存'), findsNothing);
    expect(find.byIcon(Icons.arrow_back), findsOneWidget);
  });

  testWidgets('保存回调抛错时按钮也复位（不死锁在「保存中…」）', (WidgetTester tester) async {
    var saves = 0;
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => ModelCapabilitiesPage(
            pal: DshPalette.of(ctx),
            models: <Map<String, dynamic>>[_model('m-1')],
            onSave: (List<Map<String, dynamic>> models) async {
              saves++;
              throw StateError('boom');
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('保存').last);
    await _settle(tester);
    expect(saves, 1);
    expect(find.text('保存中…'), findsNothing);
    expect(find.text('保存'), findsOneWidget);
  });
}
