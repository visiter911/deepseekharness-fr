import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/image_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「图像生成」section 的 widget 证据。
///
/// 为什么用假 DshClient：image namespace 是内核设置层的一部分，widget test 里
/// 没有真内核。这里按 src/settings/endpoints.cc 里 store->Register("image", ...)
/// 的形状造 describe JSON，覆盖「schema 有 description」与「schema 缺 description
/// 回落兜底」两条分支。
///
/// 关键语义（必须在界面上看得见）：
/// - 六个字段全部渲染，键序与内核 dict 一致；
/// - api_key 是密钥，输入框必须 obscureText=true（桥接的 ticket 刻意不遮挡，
///   两者不能混为一谈）；
/// - 写回只在回车/失焦发生，且值没变就不发 settings/update（CAS revision
///   不该被推高）；
/// - 状态行只看 base_url 非空与否，不发任何网络请求。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  /// endpoint -> 返回的 result.value。
  final Map<String, Map<String, dynamic>> responses;

  /// 调用记录：断言端点与 patch 用。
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
    // 约定：{'throw': msg} 表示该端点在内核侧失败（DshClient 会抛、fetchModels 吞成 null）。
    if (v['throw'] is String) throw StateError(v['throw'] as String);
    return v;
  }

  /// 某个端点被调用了几次。
  int countOf(String endpoint) =>
      calls.where((c) => c.$1 == endpoint).length;
}

/// image namespace 的 describe 视图。
///
/// base_url 由调用方给；其余字段留内核默认值。schema 里只给 base_url 与
/// timeout_ms 描述——另外四个字段必须回落到本 section 的兜底文案，这样
/// 「读不到 description 会空白」这个退化被测试挡住。
Map<String, dynamic> _describe({String baseUrl = ''}) => <String, dynamic>{
  'namespaces': <Object?>[
    <String, dynamic>{
      'ns': 'image',
      'revision': 3,
      'writable': true,
      'schema': <String, dynamic>{
        'type': 'object',
        'dict': <String, dynamic>{
          'base_url': <String, dynamic>{
            'type': 'string',
            'description': '生图端点基址（schema 文案）',
          },
          'timeout_ms': <String, dynamic>{
            'type': 'string',
            'description': '单次生图超时毫秒（schema 文案）',
          },
        },
      },
      'value': <String, dynamic>{
        'base_url': baseUrl,
        'model': 'gpt-image-2.6-sunburst',
        'api_key': '',
        'size': '1024x1024',
        'out_dir': '',
        'timeout_ms': '180000',
      },
      'user': <String, dynamic>{},
    },
  ],
};

/// settings/update 成功后的命名空间视图（SettingsData 会拿它替换本地视图）。
/// revision 从 3 涨到 4，正好证明「写回真的带 expectedRevision」。
Map<String, dynamic> _updated(String key, String value) => <String, dynamic>{
  'ns': 'image',
  'revision': 4,
  'writable': true,
  'schema': <String, dynamic>{
    'type': 'object',
    'dict': <String, dynamic>{
      'base_url': <String, dynamic>{'type': 'string'},
    },
  },
  'value': <String, dynamic>{
    'base_url': key == 'base_url' ? value : '',
    'model': key == 'model' ? value : 'gpt-image-2.6-sunburst',
    'api_key': '',
    'size': '1024x1024',
    'out_dir': '',
    'timeout_ms': '180000',
  },
  'user': <String, dynamic>{key: value},
};

/// 第 index 个输入框的当前内容（字段顺序与 _fields 一致：
/// 0 base_url / 1 model / 2 api_key / 3 size / 4 out_dir / 5 timeout_ms）。
String _fieldValue(WidgetTester tester, int index) {
  final EditableText w = tester.widgetList<EditableText>(
    find.byType(EditableText),
  ).elementAt(index);
  return w.controller.text;
}

/// 第 index 个输入框的遮挡开关。
bool _fieldObscure(WidgetTester tester, int index) {
  final EditableText w = tester.widgetList<EditableText>(
    find.byType(EditableText),
  ).elementAt(index);
  return w.obscureText;
}

/// 页面上可读文本（Text + 输入框里已有的内容）。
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

/// 点选弹层里的候选。
///
/// 不用 `tester.tap` 的真实点击：固定尺寸的测试视口里，弹层贴着底边铺开，
/// 列表项的命中点会落在视口底边之外（真机上是正常的）。这里直接驱动
/// ListTile 的 onTap，等价于用户点中该行。
Future<void> _tapModelRow(WidgetTester tester, String id) async {
  final Finder row = find.byKey(ValueKey<String>('image-model-$id'));
  expect(row, findsOneWidget);
  tester.widget<ListTile>(row).onTap!();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  Map<String, Map<String, dynamic>> responses = const
      <String, Map<String, dynamic>>{},
  String baseUrl = '',
  // 底部弹层贴着视口底边：用高视口时弹层会画到 2400 以外、点击落空。
  // 需要点弹层的用例传真实手机尺寸（900×2400 只用于「六行都要渲染」的断言）。
  Size viewSize = const Size(900, 2400),
}) async {
  // 六行输入 + 状态行是竖排长列表；默认 800×600 会让底部的行不被 ListView
  // 构建，断言就找不到它们。
  tester.view.physicalSize = viewSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': _describe(baseUrl: baseUrl),
    ...responses,
  });
  // Scaffold 提供 Material 祖先：SettingsTextField 里是真 TextField，
  // 没有 Material 会直接断言失败（真机上由 App 的 Scaffold 承担）。
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => ImageSection(
            pal: DshPalette.of(ctx),
            client: fake,
          ),
        ),
      ),
    ),
  );
  // initState 里只有 settings/describe 一条异步。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

void main() {
  testWidgets('六个生图字段都渲染（标题 + schema 描述/兜底描述）', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    expect(find.byType(TextField), findsNWidgets(6));

    final String text = _texts(tester);
    for (final String title in <String>[
      '端点基址',
      '模型',
      'API 密钥',
      '出图尺寸',
      '落盘目录',
      '超时（毫秒）',
    ]) {
      expect(text.contains(title), isTrue, reason: '缺少字段行：$title');
    }

    // schema 里有 description 的两行优先用 schema 文案。
    expect(text.contains('生图端点基址（schema 文案）'), isTrue);
    expect(text.contains('单次生图超时毫秒（schema 文案）'), isTrue);
    // schema 里没给的四行回落到兜底文案（不是空白，也不是原样 key）。
    expect(text.contains('空则请求里不带 Authorization 头'), isTrue);
    expect(text.contains('默认出图尺寸（如 1024x1024）'), isTrue);
    expect(text.contains('空表示默认 <home>/dsh-images'), isTrue);
    expect(text.contains('留空时内核用默认 gpt-image-2.6-sunburst'), isTrue);

    // 默认值来自 settings/describe 的 value。
    expect(_fieldValue(tester, 1), 'gpt-image-2.6-sunburst');
    expect(_fieldValue(tester, 3), '1024x1024');
    expect(_fieldValue(tester, 5), '180000');
  });

  testWidgets('api_key 输入框遮挡显示，其余五个不遮挡', (WidgetTester tester) async {
    await _pump(tester);

    // 关键断言：api_key（索引 2）必须 obscureText=true。
    expect(_fieldObscure(tester, 2), isTrue, reason: 'api_key 必须遮挡');
    // 其余字段明文可见（要能核对端点、模型、尺寸、目录）。
    for (final int i in <int>[0, 1, 3, 4, 5]) {
      expect(_fieldObscure(tester, i), isFalse, reason: '字段 $i 不该遮挡');
    }

    // 输入密钥后，字段仍然是遮挡的，但 controller 里确实是明文（供写回用）。
    await tester.enterText(find.byType(TextField).at(2), 'sk-secret-123');
    await tester.pump();
    final EditableText apiKey = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .elementAt(2);
    expect(apiKey.obscureText, isTrue);
    expect(apiKey.controller.text, 'sk-secret-123');
  });

  testWidgets('编辑只留在本地草稿：失焦不发 RPC，点「保存」才落盘（带 expectedRevision）', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updated('base_url', 'http://10.0.0.9:18950/v1'),
      },
    );

    // 每敲一个字都不该触发 CAS 写。
    await tester.enterText(
      find.byType(TextField).first,
      'http://10.0.0.9:18950/v1',
    );
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);

    // 失焦（把焦点移到第二个输入框）也不写：草稿只在本地。
    await tester.tap(find.byType(TextField).at(1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 0, reason: '失焦不再落盘');

    // 点页脚「保存」才落盘。
    await tester.tap(find.byKey(const ValueKey<String>('image-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(fake.countOf('settings/update'), 1);
    final (String endpoint, Map<String, dynamic> args) =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect(endpoint, 'settings/update');
    expect(args['ns'], 'image');
    expect((args['patch'] as Map)['base_url'], 'http://10.0.0.9:18950/v1');
    expect(args['expectedRevision'], 3);
    expect(_texts(tester).contains('已保存'), isTrue, reason: '保存成功给已保存反馈');
  });

  testWidgets('回车不写回；未修改时点保存不发 RPC；保存后不再重复写', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'settings/update': _updated('model', 'gpt-image-3'),
      },
    );

    // 未修改：点保存无 RPC（只给已保存反馈）。
    await tester.tap(find.byKey(const ValueKey<String>('image-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 0);

    await tester.enterText(find.byType(TextField).at(1), 'gpt-image-3');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 0, reason: '回车只收输入，不落盘');

    await tester.tap(find.byKey(const ValueKey<String>('image-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 1);
    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect((save.$2['patch'] as Map)['model'], 'gpt-image-3');

    // 再点一次保存：值没变，不该再写一次 CAS。
    await tester.tap(find.byKey(const ValueKey<String>('image-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 1);
  });

  testWidgets('保存失败：SnackBar 展示内核错误，输入保留', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'settings/update': <String, dynamic>{'throw': 'gateway/internal: disk full'},
      },
    );
    await tester.enterText(find.byType(TextField).at(1), 'gpt-image-x');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('image-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 1);
    expect(_texts(tester).contains('保存失败'), isTrue);
    expect(_fieldValue(tester, 1), 'gpt-image-x', reason: '失败时保留用户的输入');
  });

  testWidgets('base_url 为空：状态行显示「未配置」', (WidgetTester tester) async {
    await _pump(tester);

    final String text = _texts(tester);
    expect(text.contains('状态'), isTrue);
    expect(text.contains('未配置（点上面填端点）'), isTrue);
    expect(text.contains('已配置'), isFalse);
  });

  testWidgets('base_url 非空：状态行显示「已配置」', (WidgetTester tester) async {
    await _pump(
      tester,
      baseUrl: 'http://192.168.1.114:18950/out/quna-image/v1',
    );

    final String text = _texts(tester);
    expect(text.contains('已配置'), isTrue);
    expect(text.contains('未配置（点上面填端点）'), isFalse);
    // 状态行是纯展示：说明里写明这里不发请求。
    expect(text.contains('端点是否已填写（只读；这里不发任何请求）'), isTrue);
  });

  // ---- 获取可用模型（r8：用输入框当前值问上游，appendV1:false）----

  group('fetch available models', () {
    testWidgets('base_url empty: no models/fetch call, snackbar asks to fill', (
      WidgetTester tester,
    ) async {
      final _FakeClient fake = await _pump(tester, responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{
          'models': <Object?>[
            <String, dynamic>{'id': 'img-a'},
          ],
        },
      });

      await tester.tap(find.byKey(const ValueKey<String>('image-fetch-models-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      expect(fake.countOf('models/fetch'), 0);
      expect(_texts(tester).contains('请先填写端点基址'), isTrue);
    });

    testWidgets('uses the CURRENT base_url/api_key (not the saved ones), appendV1:false', (
      WidgetTester tester,
    ) async {
      final _FakeClient fake = await _pump(tester, responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{
          'models': <Object?>[
            <String, dynamic>{'id': 'img-a'},
            <String, dynamic>{'id': 'img-b'},
          ],
        },
        'settings/update': _updated('model', 'img-b'),
      });

      // 只在输入框里打字，不失焦（= 没保存）。
      await tester.enterText(find.byType(TextField).at(0), 'https://gw.example.com/quna-image/v1');
      await tester.enterText(find.byType(TextField).at(2), 'sk-live');
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey<String>('image-fetch-models-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      final (String, Map<String, dynamic>) call =
          fake.calls.firstWhere((c) => c.$1 == 'models/fetch');
      expect(call.$2['baseUrl'], 'https://gw.example.com/quna-image/v1');
      expect(call.$2['apiKey'], 'sk-live');
      expect(call.$2['appendV1'], isFalse);
      // 没有「只因为点了按钮」而发生的保存：settings/update 只可能来自 touch 后的失焦，
      // 这里只要求按钮本身没有为了拿值去保存（下面选中后才会有一次 model 写回）。
      expect(fake.calls.where((c) => c.$1 == 'settings/update').where(
            (c) => ((c.$2['patch'] as Map)['model'] ?? '').isNotEmpty,
          ),
          isEmpty);
      // 列表弹层出现，两个候选都在。
      expect(find.text('可用生图模型（2）'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('image-model-img-a')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('image-model-img-b')), findsOneWidget);
    });

    testWidgets('selecting a model fills the field as a draft; 保存 writes it', (
      WidgetTester tester,
    ) async {
      final _FakeClient fake = await _pump(tester, baseUrl: 'https://gw.example.com/v1', responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{
          'models': <Object?>[
            <String, dynamic>{'id': 'img-a'},
            <String, dynamic>{'id': 'img-b'},
          ],
        },
        'settings/update': _updated('model', 'img-a'),
      }, viewSize: const Size(900, 1200));

      await tester.tap(find.byKey(const ValueKey<String>('image-fetch-models-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      await _tapModelRow(tester, 'img-a');

      expect(_fieldValue(tester, 1), 'img-a');
      expect(fake.countOf('settings/update'), 0, reason: '选模型只填草稿，点保存才落盘');
      expect(_texts(tester).contains('img-a'), isTrue);

      await tester.tap(find.byKey(const ValueKey<String>('image-save-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final (String, Map<String, dynamic>) save =
          fake.calls.firstWhere((c) => c.$1 == 'settings/update');
      expect((save.$2['patch'] as Map)['model'], 'img-a');
    });

    testWidgets('single model: still asks for a tap and says only one was listed', (
      WidgetTester tester,
    ) async {
      await _pump(tester, baseUrl: 'https://gw.example.com/v1', responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{
          'models': <Object?>[
            <String, dynamic>{'id': 'only-one'},
          ],
        },
        'settings/update': _updated('model', 'only-one'),
      }, viewSize: const Size(900, 1400));

      await tester.tap(find.byKey(const ValueKey<String>('image-fetch-models-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('可用生图模型（1）'), findsOneWidget);
      await _tapModelRow(tester, 'only-one');
      expect(_texts(tester).contains('端点只列出 1 个模型'), isTrue);
    });

    testWidgets('empty list: snackbar, no sheet, model untouched', (
      WidgetTester tester,
    ) async {
      await _pump(tester, baseUrl: 'https://gw.example.com/v1', responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{'models': const <Object?>[]},
      });

      await tester.tap(find.byKey(const ValueKey<String>('image-fetch-models-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      expect(_texts(tester).contains('该端点没有列出任何模型'), isTrue);
      expect(find.text('可用生图模型（0）'), findsNothing);
    });

    testWidgets('network error: snackbar with the kernel error, no crash', (
      WidgetTester tester,
    ) async {
      await _pump(tester, baseUrl: 'https://gw.example.com/v1', responses: <String, Map<String, dynamic>>{
        'models/fetch': <String, dynamic>{'throw': 'dial tcp: connection refused'},
      });

      await tester.tap(find.byKey(const ValueKey<String>('image-fetch-models-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      expect(tester.takeException(), isNull);
      expect(_texts(tester).contains('获取模型列表失败') || _texts(tester).contains('refused'), isTrue);
      expect(find.text('可用生图模型（0）'), findsNothing);
    });
  });
}