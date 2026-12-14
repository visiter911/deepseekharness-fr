import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/model_capacity.dart';
import 'package:dsh_flutter/ui/settings/model_protocols.dart';
import 'package:dsh_flutter/ui/settings/models_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「模型」section 的 widget 证据（task-37）。
///
/// 为什么用假 DshClient：models namespace 是内核设置层的一部分
/// （dsh-core-cpp/src/settings/endpoints.cc:393-444），widget test 里没有真内核。
/// 这里按那份 schema 的 dict 形状造 describe JSON。
///
/// 每条断言都对着原版的一个 file:line：
/// - 标题/简介文案：ModelsSection.tsx:414-417 + locale/zh.json title/intro；
/// - 凭据圆点：ModelsSection.tsx:483-501（已配置 success / 缺失 error）；
/// - 删除确认文案：ModelsSection.tsx:721-754 + locale/zh.json:193-197；
/// - 路由 id 校验：CustomProviderCard.tsx:55 的 ROUTE_PATTERN；
/// - 留空密钥 = 保持已存的那把：locale/zh.json:224 keySaved；
/// - 输入类型至少留一个：ModelInputTypes.tsx:44；
/// - 容量 K/M 解析：DeepSeekModelsEditor.tsx:23-61。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;

  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;
}

/// models namespace 的 describe 视图。
Map<String, dynamic> _describe({
  List<Map<String, dynamic>> providers = const <Map<String, dynamic>>[],
  String defaultProvider = '',
  bool keySet = false,
}) =>
    <String, dynamic>{
      'namespaces': <Object?>[
        <String, dynamic>{
          'ns': 'models',
          'revision': 5,
          'writable': true,
          'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
          'value': <String, dynamic>{
            'default_provider': defaultProvider,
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

/// settings/update 成功后的视图（revision 5 -> 6）。
Map<String, dynamic> _updatedModels(
  List<Map<String, dynamic>> providers, {
  String defaultProvider = '',
}) =>
    <String, dynamic>{
      'ns': 'models',
      'revision': 6,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{
        'default_provider': defaultProvider,
        'providers': providers,
      },
      'user': <String, dynamic>{'providers': providers},
      'secrets': const <Object?>[],
    };

Map<String, dynamic> _provider({
  String id = 'acme',
  String name = 'Acme',
  String baseUrl = 'https://gateway.example/v1',
  String protocol = 'openai-chat',
  bool key = true,
  List<Map<String, dynamic>> models = const <Map<String, dynamic>>[],
}) =>
    <String, dynamic>{
      'id': id,
      'name': name,
      'base_url': baseUrl,
      'protocol': protocol,
      if (key) 'api_key': 'sk-secret',
      'models': models,
    };

Map<String, dynamic> _model(String id, {String reasoning = 'none'}) =>
    <String, dynamic>{
      'id': id,
      'display_name': '',
      'context_window': 128000,
      'max_output': 8192,
      'input_types': <String>['text'],
      'reasoning': reasoning,
    };

String _texts(WidgetTester tester) {
  final parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final EditableText w in tester.widgetList<EditableText>(
      find.byType(EditableText),
    ))
      w.controller.text,
  ];
  return parts.join('\n');
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  required Map<String, dynamic> describe,
  Map<String, Map<String, dynamic>> responses =
      const <String, Map<String, dynamic>>{},
}) async {
  // 编辑器展开后是一长列字段（密钥/自定义设置折叠区/模型目录…），
  // 默认 800×600 会让底部行不被 ListView 构建，断言就找不到它们。
  tester.view.physicalSize = const Size(900, 2600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': describe,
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

/// 表单可能滚出视口：先 ensureVisible 再点，否则 tap 会落到别的控件上。
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  // ---------------------------------------------------------------- 纯规则

  test('协议显示名照原版 protocol-label.ts:25-28（认识给产品名，不认识原样）', () {
    expect(modelProtocolLabel('openai-chat'), 'OpenAI Chat Completions');
    expect(modelProtocolLabel('openai-responses'), 'OpenAI Responses');
    expect(modelProtocolLabel('anthropic-messages'), 'Anthropic Messages');
    // engine.cc:1325-1328 仍接受旧值 openai/anthropic，翻译成等价新名。
    expect(modelProtocolLabel('openai'), 'OpenAI Chat Completions');
    expect(modelProtocolLabel('anthropic'), 'Anthropic Messages');
    // 不认识的协议原样显示标识（settings.yaml 里真正要写的东西）。
    expect(modelProtocolLabel('weird-proto'), 'weird-proto');
  });

  test('内核存在的三种协议都有菜单项（顺序与原版 protocol-label.ts:10-15 一致）', () {
    expect(kModelProtocols.map((ModelProtocol p) => p.id).toList(), <String>[
      'openai-chat',
      'openai-responses',
      'anthropic-messages',
    ]);
    // Gemini 内核没有实现：engine.h:97-101 的枚举只有三种，
    // 提供它等于让用户配一个发不出去的协议。
    expect(
      kModelProtocols.any((ModelProtocol p) => p.id == 'google-generative-ai'),
      isFalse,
    );
    expect(protocolNeedsKey('anthropic-messages'), isFalse);
  });

  test('协议收窄推理等级：非 Gemini 原样返回（protocol-rules.ts:41-44）', () {
    final ProtocolReasoningLevels r =
        protocolReasoningLevels('openai-chat', <String>['none', 'low', 'high']);
    expect(r.levels, <String>['none', 'low', 'high']);
    expect(r.levelsOnly, isFalse);
  });

  test('端点示例照 CustomProviderCard.tsx:62-65（Anthropic 不带 /v1）', () {
    expect(protocolBaseUrlPlaceholder('anthropic-messages'), 'https://gateway.example');
    expect(protocolBaseUrlPlaceholder('openai-chat'), 'https://gateway.example/v1');
  });

  test('容量 K/M 解析照 DeepSeekModelsEditor.tsx:23-61（1M=1000K）', () {
    expect(parseCapacity('131072'), 131072);
    expect(parseCapacity('256K'), 256000);
    expect(parseCapacity('1M'), 1000000);
    expect(parseCapacity('1.5k'), 1500);
    expect(parseCapacity(''), isNull);
    expect(parseCapacity('0x10'), -1);
    expect(formatCapacity(128000), '128K');
    expect(formatCapacity(1000000), '1M');
    expect(formatCapacity(131072), '131072');
  });

  // ---------------------------------------------------------------- 列表

  testWidgets('区块头文案取原版 locale（标题「模型」+ intro 原文）', (
    WidgetTester tester,
  ) async {
    await _pump(tester, describe: _describe());
    final String text = _texts(tester);
    expect(text.contains('模型'), isTrue);
    expect(text.contains('填入各提供商的 API 密钥即可使用其模型。'), isTrue);
    // 空列表时仍有添加入口。
    expect(find.text('添加模型提供商'), findsOneWidget);
  });

  testWidgets('provider 卡显示名称、元信息与凭据状态', (WidgetTester tester) async {
    await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[
          _provider(
            id: 'acme',
            name: 'Acme 网关',
            models: <Map<String, dynamic>>[_model('m-1'), _model('m-2')],
          ),
        ],
        keySet: true,
      ),
    );
    final String text = _texts(tester);
    expect(text.contains('Acme 网关'), isTrue);
    // 元信息行：route · base_url · 协议产品名 · 模型数。
    expect(text.contains('acme'), isTrue);
    expect(text.contains('https://gateway.example/v1'), isTrue);
    expect(text.contains('OpenAI Chat Completions'), isTrue);
    expect(text.contains('2 个模型'), isTrue);
    // 已配置 -> 绿点（ModelsSection.tsx:483-491）。
    final Iterable<Container> dots = tester
        .widgetList<Container>(find.byType(Container))
        .where((Container c) {
      final BoxDecoration? d = c.decoration as BoxDecoration?;
      return d != null && d.shape == BoxShape.circle;
    });
    expect(dots, isNotEmpty);
    expect(
      (dots.first.decoration! as BoxDecoration).color,
      DshColors.success,
    );
    // 还没有默认 provider：每张卡都有「设为默认」（原版没有这个交互，
    // 默认由 models.default_provider 表达，见 models_section.dart 头注释）。
    expect(find.text('设为默认'), findsOneWidget);
  });

  testWidgets('默认 provider 显示「默认」徽标且没有「设为默认」', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[
          _provider(id: 'acme', name: 'Acme'),
          _provider(id: 'beta', name: 'Beta'),
        ],
        defaultProvider: 'beta',
        keySet: true,
      ),
    );
    final String text = _texts(tester);
    expect(text.contains('默认'), isTrue);
    // 只有非默认的那张卡有「设为默认」。
    expect(find.text('设为默认'), findsOneWidget);
  });

  // ---------------------------------------------------------------- 编辑

  testWidgets('编辑：密钥遮挡、字段来自服务端、保存带 CAS revision', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[
          _provider(id: 'acme', name: 'Acme', key: false),
        ],
      ),
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(id: 'acme', name: 'Acme'),
        ]),
      },
    );

    await tester.tap(find.text('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    // 密钥输入必须遮挡（长期密钥不能摊在屏幕上）。
    final EditableText key = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .first;
    expect(key.obscureText, isTrue);
    // 编辑已有 provider 时 route 只读展示在卡头，不在输入框里。
    final String text = _texts(tester);
    expect(text.contains('API 密钥'), isTrue);
    expect(text.contains('自定义设置'), isTrue);

    // 填一把密钥再保存。
    await tester.enterText(find.byType(TextField).first, 'sk-new-key');
    await tester.pump();
    await _tapVisible(tester, find.text('保存'));
    await _settle(tester);

    expect(fake.countOf('settings/update'), 1);
    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect(save.$2['ns'], 'models');
    expect(save.$2['expectedRevision'], 5);
    final List<dynamic> providers =
        (save.$2['patch'] as Map)['providers'] as List<dynamic>;
    final Map<String, dynamic> provider =
        Map<String, dynamic>.from(providers.first as Map);
    expect(provider['id'], 'acme');
    expect(provider['api_key'], 'sk-new-key');
    expect((provider['models'] as List).length, 0);
  });

  testWidgets('新增：路由 id 不合规时不发 settings/update（CustomProviderCard.tsx:55）', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(),
    );

    await tester.tap(find.text('添加模型提供商'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    // 展开自定义设置才能填 Provider ID。
    await _tapVisible(tester, find.text('自定义设置'));
    await tester.pump(const Duration(milliseconds: 16));

    final String text = _texts(tester);
    expect(text.contains('Provider ID'), isTrue);
    expect(text.contains('以小写字母开头的标识'), isTrue);

    await tester.tap(find.text('保存'));
    await _settle(tester);
    // route 为空 -> 直接拒绝，一次写都不发。
    expect(fake.countOf('settings/update'), 0);
  });

  testWidgets('新增：合法填写后写入 providers（含 protocol/models）', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(),
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(id: 'acme-gw', name: 'Acme'),
        ]),
      },
    );

    await tester.tap(find.text('添加模型提供商'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('自定义设置'));
    await tester.pump(const Duration(milliseconds: 16));

    final List<EditableText> fields = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .toList();
    // 顺序：Provider ID / 显示名称 / API 地址 / 自定义请求头
    // （API 密钥在最前，索引 0）。
    expect(fields.length >= 4, isTrue);
    await tester.enterText(find.byType(TextField).at(0), 'sk-new');
    await tester.enterText(find.byType(TextField).at(1), 'acme-gw');
    await tester.enterText(find.byType(TextField).at(2), 'Acme');
    await tester.enterText(find.byType(TextField).at(3), 'https://a.example/v1');
    await tester.pump();

    await _tapVisible(tester, find.text('添加模型'));
    await tester.pump();
    // 模型行有两个框（模型 ID / 显示名称），排在最后两位。
    final int fieldCount =
        tester.widgetList<EditableText>(find.byType(EditableText)).length;
    final Finder modelIdField = find.byType(TextField).at(fieldCount - 2);
    await tester.ensureVisible(modelIdField);
    await tester.pump();
    await tester.enterText(modelIdField, 'acme-model');
    // onSubmitted 才写回模型行的 id（原版 ModelRow.tsx:74-78 的 onChange 是
    // 逐字写，手机这边用 SettingsTextField 的提交时机）。
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    await _tapVisible(tester, find.text('保存'));
    await _settle(tester);

    expect(fake.countOf('settings/update'), 1);
    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    final List<dynamic> providers =
        (save.$2['patch'] as Map)['providers'] as List<dynamic>;
    final Map<String, dynamic> provider =
        Map<String, dynamic>.from(providers.first as Map);
    expect(provider['id'], 'acme-gw');
    expect(provider['name'], 'Acme');
    expect(provider['base_url'], 'https://a.example/v1');
    expect(provider['protocol'], 'openai-chat');
    expect((provider['models'] as List).length, 1);
    expect(
      ((provider['models'] as List).first as Map)['id'],
      'acme-model',
    );
  });

  // ---------------------------------------------------------------- 删除

  testWidgets('删除先弹确认框；取消时一次写都不发', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[_provider(id: 'acme', name: 'Acme')],
      ),
    );

    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(AlertDialog), findsOneWidget);
    final String dialog = _texts(tester);
    // 原版 deleteTitle / deleteDescription（locale/zh.json:193-194）。
    expect(dialog.contains('删除 Acme？'), isTrue);
    expect(dialog.contains('会移除其配置'), isTrue);
    expect(dialog.contains('将会保留'), isTrue);

    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(fake.countOf('settings/update'), 0);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('删除确认后写入新数组，并清空同 id 的 default_provider', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[_provider(id: 'acme', name: 'Acme')],
        defaultProvider: 'acme',
        keySet: true,
      ),
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(const <Map<String, dynamic>>[]),
      },
    );

    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('删除 Acme'));
    await _settle(tester);

    // 两次写：providers（空数组）+ default_provider（''）。
    expect(fake.countOf('settings/update'), 2);
    final List<(String, Map<String, dynamic>)> saves =
        fake.calls.where((c) => c.$1 == 'settings/update').toList();
    expect(((saves[0].$2['patch'] as Map)['providers'] as List).isEmpty, isTrue);
    expect((saves[1].$2['patch'] as Map)['default_provider'], '');
  });

  // ---------------------------------------------------------------- 拉取

  testWidgets('获取可用模型：拉到的 id 并入模型目录，已存在的保留能力字段', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[
          _provider(
            id: 'acme',
            name: 'Acme',
            models: <Map<String, dynamic>>[_model('keep-me', reasoning: 'high')],
          ),
        ],
        keySet: true,
      ),
      responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{
          'models': <Object?>[
            <String, dynamic>{'id': 'keep-me'},
            <String, dynamic>{'id': 'new-one'},
          ],
          'baseUrl': 'https://gateway.example/v1',
        },
      },
    );

    await tester.tap(find.text('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('自定义设置'));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.tap(find.text('获取可用模型'));
    await _settle(tester);

    expect(fake.countOf('models/fetch'), 1);
    final String text = _texts(tester);
    expect(text.contains('拉到 2 个模型，新增 1 个'), isTrue);
    // 已存在的那条保留 high 上限（原版 ModelListEditor.tsx:262-267 同一口径）。
    expect(text.contains('推理 高'), isTrue);
  });

  // ---------------------------------------------------------------- 能力页
  //
  // 能力页是 push 出来的一页，编辑落在页面内的副本上，只有返回时 pop 出来的
  // 那份列表会流回 provider 草稿（models_section.dart 的 _openCapabilities）。
  // 所以这里走整条真实链路：编辑 → 模型选项 → 改 → 返回 → 保存 → 看写回载荷。

  testWidgets('模型选项：输入类型至少留一个，且顺序固定 text, image', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[
          _provider(
            id: 'acme',
            name: 'Acme',
            models: <Map<String, dynamic>>[_model('m-1')],
          ),
        ],
        keySet: true,
      ),
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(id: 'acme', name: 'Acme'),
        ]),
      },
    );

    await tester.tap(find.text('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('自定义设置'));
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('模型选项'));
    await tester.pumpAndSettle();

    // 能力页五组字段都在（ModelRow.tsx:153-186 的展开区）。
    final String text = _texts(tester);
    expect(text.contains('上下文窗口'), isTrue);
    expect(text.contains('最大输出 token 数'), isTrue);
    expect(text.contains('输入类型'), isTrue);
    expect(text.contains('推理等级'), isTrue);

    // 初始只有 text：点「文本」想取消 -> 被挡下（ModelInputTypes.tsx:44）。
    await _tapVisible(tester, find.text('文本'));
    // 点「图片」-> 两个都在。
    await _tapVisible(tester, find.text('图片'));
    // 再点「文本」-> 只剩 image。
    await _tapVisible(tester, find.text('文本'));

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('保存'));
    await _settle(tester);

    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    final List<dynamic> providers =
        (save.$2['patch'] as Map)['providers'] as List<dynamic>;
    final Map<String, dynamic> provider =
        Map<String, dynamic>.from(providers.first as Map);
    final Map<String, dynamic> model =
        Map<String, dynamic>.from((provider['models'] as List).first as Map);
    // 取消 text 被拒一次、再加 image 后再取消 text：结果是只剩 image。
    expect(model['input_types'], <String>['image']);
  });

  testWidgets('模型选项：推理等级写回能力上限 reasoning，容量按 K/M 回写', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      describe: _describe(
        providers: <Map<String, dynamic>>[
          _provider(
            id: 'acme',
            name: 'Acme',
            models: <Map<String, dynamic>>[_model('m-1')],
          ),
        ],
        keySet: true,
      ),
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updatedModels(<Map<String, dynamic>>[
          _provider(id: 'acme', name: 'Acme'),
        ]),
      },
    );

    await tester.tap(find.text('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('自定义设置'));
    await tester.pump(const Duration(milliseconds: 16));
    await _tapVisible(tester, find.text('模型选项'));
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('高'));

    // 上下文窗口按 `256K` 写法提交（DeepSeekModelsEditor.tsx:35-47）。
    final Finder ctxField = find.byType(TextField).at(1);
    await tester.ensureVisible(ctxField);
    await tester.pump();
    await tester.enterText(ctxField, '256K');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('保存'));
    await _settle(tester);

    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    final List<dynamic> providers =
        (save.$2['patch'] as Map)['providers'] as List<dynamic>;
    final Map<String, dynamic> provider =
        Map<String, dynamic>.from(providers.first as Map);
    final Map<String, dynamic> model =
        Map<String, dynamic>.from((provider['models'] as List).first as Map);
    expect(model['reasoning'], 'high');
    expect(model['context_window'], 256000);
  });
  // ------------------------------------------------- 缺字段的模型行要补默认能力

  // 实机复现（emulator-5554，1.9.8）：设置 → 模型 → 编辑 provider →
  // 点「获取可用模型」→ 点保存，弹出
  //   模型 1：上下文窗口必须是正数，例如 131072。
  // 模型卡同时显示「上下文 0 · 输出 0」。
  //
  // 根因：provider 里已有的模型行只带 id（旧配置 / 上游只回 id），
  // 「获取可用模型」合并时对已存在的行原样复用，没补 context_window /
  // max_output；而 _validate 要求两者都是正整数，于是保存永远失败。
  testWidgets('已有模型行缺能力字段时，获取可用模型后能保存成功', (
    WidgetTester tester,
  ) async {
    final fake = _FakeClient(<String, Map<String, dynamic>>{
      'settings/describe': _describe(
        providers: <Map<String, dynamic>>[
          // 关键：这条模型只有 id，没有 context_window / max_output。
          _provider(
            id: 'deepseek',
            name: 'DeepSeek',
            models: <Map<String, dynamic>>[
              <String, dynamic>{'id': 'deepseek-chat'},
            ],
          ),
        ],
        defaultProvider: 'deepseek',
        keySet: true,
      ),
      'models/fetch': <String, dynamic>{
        'models': <String>['deepseek-chat'],
      },
      'settings/update': <String, dynamic>{'ok': true},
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

    await _tapVisible(tester, find.text('编辑'));
    await _settle(tester);
    await _tapVisible(tester, find.text('自定义设置'));
    await _settle(tester);
    await _tapVisible(tester, find.text('获取可用模型'));
    await _settle(tester);
    await _tapVisible(tester, find.text('保存'));
    await _settle(tester);

    debugPrint("UPDATES=" + fake.countOf('settings/update').toString());
    debugPrint("CALLS=" + fake.calls.map((c) => c.$1).join(","));
    expect(
      fake.countOf('settings/update'),
      greaterThan(0),
      reason: '保存没发出 settings/update —— 校验被「上下文窗口必须是正数」挡住：'
          '已存在的模型行只带 id，合并时没补齐 context_window/max_output。',
    );
    final (String, Map<String, dynamic>) call = fake.calls.lastWhere(
      ((String, Map<String, dynamic>) c) => c.$1 == 'settings/update',
    );
    final List<dynamic> providers =
        (call.$2['patch'] as Map)['providers'] as List<dynamic>;
    final List<dynamic> models =
        (providers.first as Map)['models'] as List<dynamic>;
    final Map<dynamic, dynamic> first = models.first as Map<dynamic, dynamic>;
    expect(first['context_window'] as int, greaterThan(0),
        reason: '写回的模型必须带正的 context_window');
    expect(first['max_output'] as int, greaterThan(0),
        reason: '写回的模型必须带正的 max_output');
  });
}


