import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/menu.dart';
import 'package:dsh_flutter/ui/settings/web_search_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「网页搜索与获取」section 的 widget 证据。
///
/// 为什么用假 DshClient：三个 namespace 都是内核设置层的一部分，widget test 里
/// 没有真内核。这里按原版 web-search-card-controller.ts:44-48 的字段形状造
/// describe JSON，覆盖「自动选择 / 三个官方 provider 分支 / 计费联动 /
/// 端点字段覆盖计费 / 非法数字拒绝写回」几条真实分支。
///
/// 关键语义（必须在界面上看得见）：
/// - 文案逐字取自原版 locales.ts:69-114 的 zh 字典，不是自己写的中文；
/// - 官方 provider 菜单顺序照 web-search-card-controller.ts:62-65；
/// - 自动选择项只在部署未组成 provider 时出现（controller:455/459）；
/// - 选中 deepseek-search-api 才出现 count + 计费；选中 deepseek-fetch-api 才出现
///   Fetch 计费；选中 deepseek-official 才出现密钥/端点/次数上限
///   （controller:380-394 的 kind）；
/// - 密钥输入框必须 obscureText=true，且内核没有 credentials 域时禁用而不是假装
///   可写（内核端点清单见 dsh-core-cpp/src/core/endpoints.cc:57-222，无
///   credentials/*）。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  /// endpoint -> 返回的 result.value；没有安排的一律抛（模拟内核没有该端点）。
  final Map<String, Map<String, dynamic>> responses;

  /// 调用记录：断言端点与 patch 用。
  final List<(String, Map<String, dynamic>)> calls = [];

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

  /// 某个端点被调用了几次。
  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;
}

/// 默认值：三个 namespace 都在，provider 都未选（自动选择）。
Map<String, dynamic> _describe({
  String searchProvider = '',
  String fetchProvider = '',
  String searchBilling = '',
  String fetchBilling = '',
  String searchBaseURL = '',
  int? count,
  Map<String, dynamic> user = const <String, dynamic>{},
}) {
  final apiValue = <String, dynamic>{
    'searchBilling': searchBilling,
    'fetchBilling': fetchBilling,
    'searchBaseURL': searchBaseURL,
    'fetchApiKeyEnv': '',
    'searchApiKeyEnv': '',
    'fetchBaseURL': '',
  };
  if (count != null) apiValue['count'] = count;
  return <String, dynamic>{
    'namespaces': <Object?>[
      <String, dynamic>{
        'ns': 'web',
        'revision': 2,
        'writable': true,
        'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
        'value': <String, dynamic>{
          'searchProvider': searchProvider,
          'fetchProvider': fetchProvider,
        },
        'user': user,
      },
      <String, dynamic>{
        'ns': 'web-deepseek-api',
        'revision': 5,
        'writable': true,
        'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
        'value': apiValue,
        'user': user,
      },
      <String, dynamic>{
        'ns': 'web-search-deepseek',
        'revision': 3,
        'writable': true,
        'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
        'value': <String, dynamic>{
          'apiKeyEnv': 'DEEPSEEK_API_KEY',
          'baseURL': '',
          'maxUses': 5,
        },
        'user': user,
      },
    ],
  };
}

/// settings/update 成功后的命名空间视图（SettingsData 会拿它替换本地视图）。
Map<String, dynamic> _updated(String ns, String key, Object? value) {
  return <String, dynamic>{
    'ns': ns,
    'revision': 9,
    'writable': true,
    'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
    'value': <String, dynamic>{key: value},
    'user': <String, dynamic>{key: value},
  };
}

/// 页面上可读文本（Text + 输入框里的内容）。
String _texts(WidgetTester tester) {
  final parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final EditableText w in tester.widgetList<EditableText>(
      find.byType(EditableText),
    ))
      w.controller.text,
  ];
  return parts.join('|');
}

/// 找到条目里含 contains 的那个菜单锚点，返回它的条目。
List<DshMenuEntry> _menuWith(WidgetTester tester, String contains) {
  for (final Element e in find.byType(DshMenuAnchor).evaluate()) {
    final DshMenuAnchor anchor = e.widget as DshMenuAnchor;
    final labels = anchor.items.map((DshMenuEntry it) => it.label).toList();
    if (labels.any((l) => l.contains(contains))) return anchor.items;
  }
  return const <DshMenuEntry>[];
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  Map<String, dynamic>? describe,
  Map<String, Map<String, dynamic>> responses = const {},
}) async {
  // 页面是竖排长列表；默认 800x600 会让底部的 Fetch 区块不被 ListView 构建。
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': describe ?? _describe(),
    ...responses,
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => WebSearchSection(
            pal: DshPalette.of(ctx),
            client: fake,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

void main() {
  testWidgets('标题/简介/两个区块标题用原版 zh 文案', (WidgetTester tester) async {
    await _pump(tester);

    final String text = _texts(tester);
    // 标题与简介：该包 locale/zh.json 的 meta.title/description。
    expect(text.contains('网页搜索与获取'), isTrue);
    expect(text.contains('选择网页搜索与网页获取使用的提供方。'), isTrue);
    // 两个区块标题：locales.ts:72-73。
    expect(text.contains('网页搜索提供方'), isTrue);
    expect(text.contains('网页获取提供方'), isTrue);
  });

  testWidgets('两个 provider 菜单都渲染，条目是原版四个官方 id', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    // 两个菜单：Search 与 Fetch（WebSearchCard.tsx:74/120）。
    final anchors = find.byType(DshMenuAnchor);
    expect(anchors, findsNWidgets(2));

    final searchMenu = _menuWith(tester, 'DeepSeek Search API');
    expect(searchMenu.map((e) => e.label).toList(), <String>[
      // 自动选择项在最前（WebSearchCard.tsx:283），因为部署未组成 provider。
      '自动选择',
      // 官方顺序：apiSearch 先，legacySearch 后（controller:62-65）。
      'DeepSeek Search API',
      'DeepSeek 服务端搜索',
    ]);

    final fetchMenu = _menuWith(tester, 'DeepSeek Fetch API');
    expect(fetchMenu.map((e) => e.label).toList(), <String>[
      '自动选择',
      // 官方顺序：localFetch 先，apiFetch 后（controller:62-65）。
      '本机直接获取',
      'DeepSeek Fetch API',
    ]);
  });

  testWidgets('自动选择时显示 searchAutoHint 与指南链接', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    final String text = _texts(tester);
    // locales.ts:84。
    expect(
      text.contains(
        '跟随当前会话的模型：DeepSeek 模型使用 DeepSeek 服务端搜索，搜索不按次收费；其他模型使用 DeepSeek Search API。',
      ),
      isTrue,
    );
    // 指南链接文案与地址：locales.ts:92-93（WebSearchCard.tsx:79）。
    expect(text.contains('网页搜索与获取指南'), isTrue);
    expect(
      text.contains('https://api-docs.deepseek.com/zh-cn/guides/search'),
      isTrue,
    );
  });

  testWidgets('provider 列表读失败：显示 providersFailed + 重试，仍可选中官方项', (
    WidgetTester tester,
  ) async {
    // 不安排 web/listProviders：假 rpc 抛，走原版 providersFailed 分支。
    final fake = await _pump(tester);

    expect(fake.countOf('web/listProviders'), 1);
    // 文案：locales.ts:85 / :86。
    expect(_texts(tester).contains('无法读取提供方列表，此菜单可能不完整'), isTrue);
    expect(_texts(tester).contains('重试'), isTrue);
    // 回退到四个官方 id 后，菜单仍列得出来。
    final searchMenu = _menuWith(tester, 'DeepSeek Search API');
    expect(searchMenu.length, 3);
  });

  testWidgets('选中 deepseek-search-api：出现 count 与 Search 计费', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-search-api'),
      responses: const {},
    );

    final String text = _texts(tester);
    // count 标签与说明：locales.ts:95-96。
    expect(text.contains('每次搜索结果数'), isTrue);
    expect(text.contains('每次搜索返回的结果条数，1–50，默认 10。'), isTrue);
    // 计费标签：locales.ts:106。
    expect(text.contains('计费方式'), isTrue);
    // 计费菜单默认「自动」并给出 auto 的说明：locales.ts:107-108。
    expect(text.contains('已登录的 DeepSeek 账号'), isFalse, reason: '默认只显示当前项');

    final billingMenu = _menuWith(tester, '已登录的 DeepSeek 账号');
    expect(billingMenu.map((e) => e.label).toList(), <String>[
      '自动',
      '已登录的 DeepSeek 账号',
      'DeepSeek API Key',
    ]);
    // 当前选中项是「自动」（controller:478 的 fallback）。
    expect(billingMenu.where((e) => e.selected).map((e) => e.label).toList(), <String>['自动']);
  });

  testWidgets('选中 deepseek-fetch-api：出现 Fetch 计费；Search 侧不留 deepseek 面板', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      describe: _describe(fetchProvider: 'deepseek-fetch-api'),
    );

    final String text = _texts(tester);
    expect(text.contains('计费方式'), isTrue);
    // Fetch 的 provider 简介（dsh-web-deepseek-api/src/fetch.ts:33）。
    expect(text.contains('无法访问内网和本机。'), isTrue);
    // Search 侧没选 deepseek-search-api，所以不该有 count 行。
    expect(text.contains('每次搜索结果数'), isFalse);
  });

  testWidgets('选中 http：不出现计费面板，显示本机直接获取的简介', (
    WidgetTester tester,
  ) async {
    await _pump(tester, describe: _describe(fetchProvider: 'http'));

    final String text = _texts(tester);
    // dsh-web-fetch-http/src/provider.ts:38。
    expect(text.contains('免费，可访问内网和本机。'), isTrue);
    expect(text.contains('计费方式'), isFalse);
  });

  testWidgets('选中 deepseek-official：出现密钥/Base URL/次数上限，密钥遮挡且禁用', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-official'),
    );

    final String text = _texts(tester);
    // locales.ts:88-90、77-78。
    expect(text.contains('API Key'), isTrue);
    expect(text.contains('Base URL'), isTrue);
    expect(text.contains('单次请求最多搜索次数'), isTrue);
    expect(
      text.contains('每次 Messages 请求允许的服务端搜索次数上限，须为正整数，默认 5'),
      isTrue,
    );
    // hint 里的凭据引用被替换成 apiKeyEnv 的值（WebSearchCard.tsx:96）。
    expect(text.contains('DEEPSEEK_API_KEY'), isTrue);
    // 内核既没有 credentials 域、schema 里也没有 role=secret 字段：
    // 「配过没有」无从得知，所以两条状态文案都不显示（不谎报），控件禁用。
    expect(text.contains('未配置密钥。'), isFalse);
    expect(text.contains('已配置密钥。'), isFalse);

    final fields = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .toList();
    expect(fields.length, 3, reason: '密钥 / Base URL / 次数上限三个输入框');
    // 密钥必须遮挡（models_section.dart:564-569 同一口径）。
    expect(fields[0].obscureText, isTrue);
    expect(fields[1].obscureText, isFalse);
    expect(fields[2].obscureText, isFalse);
    // 内核没有 credentials 域时禁用而不是假装可写。
    expect(fields[0].readOnly, isTrue);
  });

  testWidgets('端点字段非空：计费菜单被锁并标出被谁覆盖', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      describe: _describe(
        searchProvider: 'deepseek-search-api',
        searchBaseURL: 'https://proxy.example/v1/tools',
      ),
    );

    final String text = _texts(tester);
    // billingAdvancedOverride：locales.ts:113，中文分隔符「、」。
    expect(text.contains('已被 searchBaseURL 覆盖'), isTrue);
    // 只读展示端点字段值（任务要求「端点字段只读展示」）。
    expect(text.contains('searchBaseURL = https://proxy.example/v1/tools'), isTrue);

    // 计费菜单仍渲染，但锚点被 disabled（WebSearchCard.tsx:234）：
    // 这里的 disabled 体现为不挂 DshMenuAnchor，而是半透明 pill。
    final billingMenu = _menuWith(tester, '已登录的 DeepSeek 账号');
    expect(billingMenu, isEmpty, reason: '被覆盖时计费菜单应锁住');
  });
  testWidgets('count 写回 settings/update，且带 expectedRevision 与 1–50 校验', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-search-api', count: 10),
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updated('web-deepseek-api', 'count', 20),
      },
    );

    // 服务端值灌进输入框（controller:463）。
    final countField = find.byType(TextField).first;
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '10',
    );

    // 每敲一个字都不该触发 CAS 写。
    await tester.enterText(countField, '20');
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);

    // 回车才写回（image_section.dart:204-215 同一时机）。
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(fake.countOf('settings/update'), 1);
    final (String endpoint, Map<String, dynamic> args) = fake.calls
        .firstWhere((c) => c.$1 == 'settings/update');
    expect(endpoint, 'settings/update');
    // namespace 与字段名照 web-search-card-controller.ts:46/293。
    expect(args['ns'], 'web-deepseek-api');
    expect((args['patch'] as Map)['count'], 20);
    // revision 来自 describe 的 web-deepseek-api 视图（上面造的 5）。
    expect(args['expectedRevision'], 5);
  });

  testWidgets('count 超出 1–50：不写回，显示 invalidCount 文案', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-search-api', count: 10),
    );

    await tester.enterText(find.byType(TextField).first, '60');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    // 校验规则照 controller:292-303（1–50 的整数）。
    expect(fake.countOf('settings/update'), 0);
    expect(_texts(tester).contains('请填 1–50 的整数；留空表示使用默认值。'), isTrue);
  });
}
