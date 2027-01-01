import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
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
  _FakeClient(this.describe, this.responses)
      : super(baseUrl: 'http://127.0.0.1:1') {
    for (final Object? raw in (describe['namespaces'] as List<Object?>)) {
      final Map<String, dynamic> view = asMap(raw);
      final Map<String, dynamic> copy = Map<String, dynamic>.from(view);
      copy['value'] = Map<String, dynamic>.from(asMap(view['value']));
      copy['user'] = Map<String, dynamic>.from(asMap(view['user']));
      _ns.add(copy);
    }
  }

  /// 初始 describe（测试断言/构造用）。
  final Map<String, dynamic> describe;

  /// 其它端点（web/listProviders、credentials/* 等）的静态返回；没安排的一律抛。
  final Map<String, Map<String, dynamic>> responses;

  /// 可变的命名空间视图：settings/mutate 会真的改 user 层并推高 revision。
  final List<Map<String, dynamic>> _ns = <Map<String, dynamic>>[];

  /// 调用记录：断言端点与 patch/ops 用。
  final List<(String, Map<String, dynamic>)> calls = [];

  /// 置 true 时 settings/mutate 抛错（测保存失败路径）。
  bool failMutate = false;

  Map<String, dynamic> _viewOf(String ns) =>
      _ns.firstWhere((Map<String, dynamic> v) => v['ns'] == ns);

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{
        'namespaces': <Object?>[
          for (final Map<String, dynamic> v in _ns)
            <String, dynamic>{
              ...v,
              'value': Map<String, dynamic>.from(asMap(v['value'])),
              'user': Map<String, dynamic>.from(asMap(v['user'])),
            },
        ],
      };
    }
    if (endpoint == 'settings/mutate') {
      if (failMutate) throw StateError('gateway/internal: disk full');
      final String ns = args['ns'] as String;
      final Map<String, dynamic> view = _viewOf(ns);
      expect(args['expectedRevision'], view['revision']);
      final Map<String, dynamic> user =
          Map<String, dynamic>.from(asMap(view['user']));
      final Map<String, dynamic> value =
          Map<String, dynamic>.from(asMap(view['value']));
      for (final Object? raw in (args['ops'] as List<Object?>)) {
        final Map<String, dynamic> op = asMap(raw);
        final String key = (op['path'] as List<Object?>).cast<String>().first;
        if (op['op'] == 'set') {
          user[key] = op['value'];
          value[key] = op['value'];
        } else {
          user.remove(key);
          value.remove(key);
        }
      }
      view['user'] = user;
      view['value'] = value;
      view['revision'] = asInt(view['revision']) + 1;
      return <String, dynamic>{
        'ns': ns,
        'revision': view['revision'],
        'writable': true,
        'schema': view['schema'],
        'value': value,
        'user': user,
      };
    }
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
  bool secretField = false,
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
        'schema': <String, dynamic>{
          'type': 'object',
          'dict': secretField
              ? <String, dynamic>{
                  'apiKey': <String, dynamic>{
                    'type': 'string',
                    'role': 'secret',
                    'description': '旧版搜索 API Key',
                  },
                }
              : <String, dynamic>{},
        },
        'secrets': secretField
            ? <Object?>[
                <String, dynamic>{
                  'path': <Object?>['apiKey'],
                  'set': false,
                },
              ]
            : <Object?>[],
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

/// 同 [_menuWith]，但有多个菜单都含该文案时取**最后一个**（Fetch 面板在 Search 之后）。
List<DshMenuEntry> _lastMenuWith(WidgetTester tester, String contains) {
  List<DshMenuEntry> found = const <DshMenuEntry>[];
  for (final Element e in find.byType(DshMenuAnchor).evaluate()) {
    final DshMenuAnchor anchor = e.widget as DshMenuAnchor;
    if (anchor.items.any((DshMenuEntry it) => it.label.contains(contains))) {
      found = anchor.items;
    }
  }
  return found;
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

  final fake = _FakeClient(describe ?? _describe(), responses);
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

List<Map<String, dynamic>> _callsOf(_FakeClient fake, String endpoint) => <Map<String, dynamic>>[
      for (final (String e, Map<String, dynamic> a) in fake.calls)
        if (e == endpoint) a,
    ];

/// 点页脚「保存」并等待异步写回/重拉完成。
Future<void> _tapSave(WidgetTester tester) async {
  final Finder btn =
      find.byKey(const ValueKey<String>('web-search-save-button'));
  await tester.ensureVisible(btn);
  await tester.pump();
  await tester.tap(btn);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  await tester.pump(const Duration(milliseconds: 16));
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
  testWidgets('count 只改草稿：回车/失焦不写；点「保存」才落盘 settings/mutate（带 expectedRevision）', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-search-api', count: 10),
    );

    // 服务端值灌进输入框（controller:463）。
    final Finder countField = find.byType(TextField).first;
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '10',
    );

    // 每敲一个字都不该触发 CAS 写。
    await tester.enterText(countField, '20');
    await tester.pump();
    expect(fake.countOf('settings/mutate'), 0);
    expect(fake.countOf('settings/update'), 0);

    // 回车不写回。
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/mutate'), 0, reason: '回车不再写回');
    // 失焦也不写。
    await tester.tap(find.text('网页搜索与获取'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/mutate'), 0, reason: '失焦不再写回');
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '20',
    );

    await _tapSave(tester);
    final List<Map<String, dynamic>> mutates = _callsOf(fake, 'settings/mutate');
    expect(mutates, hasLength(1));
    // namespace 与字段名照 web-search-card-controller.ts:46/293。
    expect(mutates.first['ns'], 'web-deepseek-api');
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['count'], 'value': 20},
    ]);
    // revision 来自 describe 的 web-deepseek-api 视图（上面造的 5）。
    expect(mutates.first['expectedRevision'], 5);
    expect(fake.countOf('settings/update'), 0);
    // 保存成功后输入框显示已落盘的值。
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '20',
    );
  });

  testWidgets('count 超出 1–50：输入即显示 invalidCount 文案，点保存也不落盘', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-search-api', count: 10),
    );

    await tester.enterText(find.byType(TextField).first, '60');
    await tester.pump();
    // 校验规则照 controller:292-303（1–50 的整数）：草稿非法就地显示，不写。
    expect(fake.countOf('settings/mutate'), 0);
    expect(_texts(tester).contains('请填 1–50 的整数；留空表示使用默认值。'), isTrue);

    await _tapSave(tester);
    expect(fake.countOf('settings/mutate'), 0, reason: '非法输入不得写回');
    expect(_texts(tester).contains('请填 1–50 的整数；留空表示使用默认值。'), isTrue);
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '60',
      reason: '失败后草稿保留',
    );
  });

  testWidgets('未修改点「保存」：不发任何 RPC，SnackBar 显示「已保存」', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    await _tapSave(tester);
    expect(fake.countOf('settings/mutate'), 0);
    expect(fake.countOf('settings/update'), 0);
    expect(_texts(tester).contains('已保存'), isTrue);
  });

  testWidgets('provider / 计费只改草稿；点保存按 namespace 合成 settings/mutate，成功后清草稿', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    // 自动选择时没有 deepseek 面板。
    expect(_texts(tester).contains('每次搜索结果数'), isFalse);

    // 选 Search = DeepSeek Search API（只改草稿）。
    _menuWith(tester, 'DeepSeek Search API')
        .firstWhere((DshMenuEntry e) => e.label == 'DeepSeek Search API')
        .onTap();
    await tester.pump();
    expect(_texts(tester).contains('每次搜索结果数'), isTrue, reason: '面板立刻跟随草稿 provider');
    expect(fake.countOf('settings/mutate'), 0, reason: '选 provider 不写');
    expect(fake.countOf('settings/update'), 0);

    // 选 Search 计费 = DeepSeek API Key。
    _menuWith(tester, '已登录的 DeepSeek 账号')
        .firstWhere((DshMenuEntry e) => e.label == 'DeepSeek API Key')
        .onTap();
    await tester.pump();
    // 选 Fetch = DeepSeek Fetch API；随后出现 Fetch 计费并选「已登录的 DeepSeek 账号」。
    _menuWith(tester, 'DeepSeek Fetch API')
        .firstWhere((DshMenuEntry e) => e.label == 'DeepSeek Fetch API')
        .onTap();
    await tester.pump();
    expect(_texts(tester).contains('无法访问内网和本机。'), isTrue);
    _lastMenuWith(tester, '已登录的 DeepSeek 账号')
        .firstWhere((DshMenuEntry e) => e.label == '已登录的 DeepSeek 账号')
        .onTap();
    await tester.pump();
    // 数字也改草稿。
    await tester.enterText(find.byType(TextField).first, '20');
    await tester.pump();
    expect(fake.countOf('settings/mutate'), 0);

    await _tapSave(tester);
    final List<Map<String, dynamic>> mutates = _callsOf(fake, 'settings/mutate');
    expect(mutates, hasLength(2), reason: 'web 与 web-deepseek-api 各一条');
    expect(mutates[0]['ns'], 'web');
    expect(mutates[0]['expectedRevision'], 2);
    expect(mutates[0]['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['searchProvider'], 'value': 'deepseek-search-api'},
      <String, dynamic>{'op': 'set', 'path': <String>['fetchProvider'], 'value': 'deepseek-fetch-api'},
    ]);
    expect(mutates[1]['ns'], 'web-deepseek-api');
    expect(mutates[1]['expectedRevision'], 5);
    expect(mutates[1]['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['count'], 'value': 20},
      <String, dynamic>{'op': 'set', 'path': <String>['searchBilling'], 'value': 'api-key'},
      <String, dynamic>{'op': 'set', 'path': <String>['fetchBilling'], 'value': 'account'},
    ]);
    expect(fake.countOf('settings/update'), 0);

    // 保存成功后草稿清空：界面仍是已落盘的选择，再点保存不会重复写。
    expect(_texts(tester).contains('每次搜索结果数'), isTrue);
    expect(_texts(tester).contains('无法访问内网和本机。'), isTrue);
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '20',
    );
    final List<DshMenuEntry> searchBilling = _menuWith(tester, '已登录的 DeepSeek 账号');
    expect(
      searchBilling.where((DshMenuEntry e) => e.selected).map((DshMenuEntry e) => e.label).toList(),
      contains('DeepSeek API Key'),
    );
    await _tapSave(tester);
    expect(fake.countOf('settings/mutate'), 2, reason: '草稿已清空，未修改再保存不发 RPC');
  });

  testWidgets('旧版面板：密钥 / Base URL / 次数上限只改草稿，保存时一次 mutate 写 web-search-deepseek', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-official', secretField: true),
    );
    final List<EditableText> fields = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .toList();
    expect(fields.length, 3, reason: '密钥 / Base URL / 次数上限三个输入框');
    expect(fields[0].readOnly, isFalse, reason: 'schema 声明 role=secret 时密钥控件可写');
    expect(fields[2].controller.text, '5');

    await tester.enterText(find.byType(TextField).at(0), 'sk-test-123');
    await tester.enterText(find.byType(TextField).at(1), 'https://proxy.example/anthropic/v1');
    await tester.enterText(find.byType(TextField).at(2), '8');
    await tester.pump();
    // 回车/失焦都不写。
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.tap(find.text('网页搜索与获取'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/mutate'), 0);
    expect(fake.countOf('settings/update'), 0);

    await _tapSave(tester);
    final List<Map<String, dynamic>> mutates = _callsOf(fake, 'settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ns'], 'web-search-deepseek');
    expect(mutates.first['expectedRevision'], 3);
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['maxUses'], 'value': 8},
      <String, dynamic>{'op': 'set', 'path': <String>['baseURL'], 'value': 'https://proxy.example/anthropic/v1'},
      <String, dynamic>{'op': 'set', 'path': <String>['apiKey'], 'value': 'sk-test-123'},
    ]);
    // 成功后密钥输入框清空，不再显示明文；其它两个回显已保存值。
    final List<EditableText> after = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .toList();
    expect(after[0].controller.text, '');
    expect(after[1].controller.text, 'https://proxy.example/anthropic/v1');
    expect(after[2].controller.text, '8');
    expect(_texts(tester).contains('sk-test-123'), isFalse);
  });

  testWidgets('保存失败：SnackBar 展示内核错误，草稿保留；重试成功才清草稿', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(
      tester,
      describe: _describe(searchProvider: 'deepseek-search-api', count: 10),
    );
    fake.failMutate = true;
    await tester.enterText(find.byType(TextField).first, '20');
    await tester.pump();
    await _tapSave(tester);
    expect(fake.countOf('settings/mutate'), 1);
    expect(_texts(tester).contains('保存失败：'), isTrue);
    expect(_texts(tester).contains('gateway/internal'), isTrue);
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '20',
      reason: '失败后草稿保留',
    );

    fake.failMutate = false;
    await _tapSave(tester);
    expect(fake.countOf('settings/mutate'), 2);
    expect(
      tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
      '20',
    );
    expect(_callsOf(fake, 'settings/mutate')[1]['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['count'], 'value': 20},
    ]);
  });
}
