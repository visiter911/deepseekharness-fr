import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/dsh_switch.dart';
import 'package:dsh_flutter/ui/settings/compaction_section.dart';
import 'package:dsh_flutter/ui/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「上下文压缩」section 的 widget 证据（0.4 字段 / 默认值 / 原版校验 / 写回路径）。
///
/// 假内核按 `src/settings/endpoints.cc` 的 compaction 注册形状造 describe JSON：
/// value = defaults + user。`retainRatio` / `minSummaryTokens` 故意不在 defaults 里
/// （内核就是这么注册的：缺席 = 继承 0.16 / min(16384, maxTokens)）。

Map<String, dynamic> _defaults() => <String, dynamic>{
      'thresholdRatio': 0.8,
      'headroomTokens': 65536,
      'retainTail': false,
      'retainTokens': '',
      'quoteRatio': 0.16,
      'quoteTokens': 32768,
      'quoteBeforeSummary': false,
      'includeFailedToolCalls': false,
      'summarizationProvider': '',
      'summarizationModel': '',
      'maxTokens': '',
      'maxSummaryOmissions': 3,
      'summaryToolResultLimits': <String, dynamic>{
        'thresholdChars': 2048,
        'headChars': 1536,
        'tailChars': 448,
      },
      'maxPressureFailures': 3,
      'maxOverflowRetries': 1,
      'auto': true,
    };

Map<String, dynamic> _schema() => <String, dynamic>{
      'type': 'object',
      'dict': <String, dynamic>{
        'thresholdRatio': <String, dynamic>{
          'type': 'number',
          'description': 'schema 文案：请求压力阈值比例',
          'default': 0.8,
        },
        'retainRatio': <String, dynamic>{
          'type': 'number',
          'description': 'schema 文案：尾部保留比例',
          'default': 0.16,
        },
        'minSummaryTokens': <String, dynamic>{
          'type': 'number',
          'description': 'schema 文案：摘要输出下限',
          'default': 16384,
        },
        'summaryToolResultLimits': <String, dynamic>{
          'type': 'object',
          'description': 'schema 文案：摘要工具结果裁剪限制',
          'dict': <String, dynamic>{
            'thresholdChars': <String, dynamic>{
              'type': 'number',
              'description': 'schema 文案：裁剪阈值',
              'default': 2048,
            },
          },
        },
      },
    };

class _FakeCompactionClient extends DshClient {
  _FakeCompactionClient({Map<String, dynamic>? user})
      : super(baseUrl: 'http://127.0.0.1:1') {
    _view = _buildView(user ?? <String, dynamic>{});
  }

  late Map<String, dynamic> _view;
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  /// 置 true 时 settings/mutate 抛错（测保存失败路径）。
  bool failMutate = false;

  Map<String, dynamic> _buildView(Map<String, dynamic> user) {
    final Map<String, dynamic> value = _defaults();
    for (final MapEntry<String, dynamic> e in user.entries) {
      value[e.key] = e.value;
    }
    return <String, dynamic>{
      'ns': 'compaction',
      'revision': 7,
      'autoGenerate': false,
      'applies': 'live',
      'secrets': <Object?>[],
      'schema': _schema(),
      'value': value,
      'base': _defaults(),
      'user': user,
    };
  }

  Map<String, dynamic> _commit(Map<String, dynamic> user) {
    final Map<String, dynamic> next = _buildView(user);
    next['revision'] = asInt(_view['revision']) + 1;
    _view = next;
    return next;
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{
        'writable': true,
        'hasDocument': false,
        'namespaces': <Object?>[_view],
      };
    }
    if (endpoint == 'settings/update') {
      expect(args['ns'], 'compaction');
      final Map<String, dynamic> user =
          Map<String, dynamic>.from(asMap(_view['user']));
      user.addAll(asMap(args['patch']));
      return _commit(user);
    }
    if (endpoint == 'settings/mutate') {
      expect(args['ns'], 'compaction');
      if (failMutate) throw StateError('gateway/internal: disk full');
      final Map<String, dynamic> user =
          Map<String, dynamic>.from(asMap(_view['user']));
      for (final Object? raw in (args['ops'] as List<Object?>)) {
        final Map<String, dynamic> op = asMap(raw);
        final String key = (op['path'] as List<Object?>).cast<String>().first;
        if (op['op'] == 'set') {
          user[key] = op['value'];
        } else {
          user.remove(key);
        }
      }
      return _commit(user);
    }
    throw StateError('mock 里没有安排 $endpoint');
  }

  List<Map<String, dynamic>> callsOf(String endpoint) => <Map<String, dynamic>>[
        for (final (String e, Map<String, dynamic> a) in calls)
          if (e == endpoint) a,
      ];
}

const Map<String, String> _expectedText = <String, String>{
  'thresholdRatio': '0.8',
  'headroomTokens': '65536',
  'retainRatio': '',
  'retainTokens': '',
  'quoteRatio': '0.16',
  'quoteTokens': '32768',
  'maxTokens': '',
  'minSummaryTokens': '',
  'maxSummaryOmissions': '3',
  'summaryToolResultLimits.thresholdChars': '2048',
  'summaryToolResultLimits.headChars': '1536',
  'summaryToolResultLimits.tailChars': '448',
  'maxPressureFailures': '3',
  'maxOverflowRetries': '1',
  'summarizationProvider': '',
  'summarizationModel': '',
};

Finder _field(String key) =>
    find.byKey(ValueKey<String>('compaction-field-$key'));

String _fieldText(WidgetTester tester, String key) {
  final Finder f = find.descendant(
    of: _field(key),
    matching: find.byType(EditableText),
  );
  return tester.widget<EditableText>(f).controller.text;
}

String? _fieldHint(WidgetTester tester, String key) {
  final TextField tf = tester.widget<TextField>(
    find.descendant(of: _field(key), matching: find.byType(TextField)),
  );
  return tf.decoration?.hintText;
}

Finder _switchHost(String key) =>
    find.byKey(ValueKey<String>('compaction-switch-$key'));

bool _switchValue(WidgetTester tester, String key) {
  final DshSwitch sw = tester.widget<DshSwitch>(
    find.descendant(of: _switchHost(key), matching: find.byType(DshSwitch)),
  );
  return sw.value;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  await tester.pump(const Duration(milliseconds: 16));
}

/// 只改草稿：输入文本并 pump，不发 RPC、不按回车。
Future<void> _type(WidgetTester tester, String key, String text) async {
  await tester.enterText(_field(key), text);
  await tester.pump();
}

/// 点页脚「保存」并等待异步写回/重拉完成。
Future<void> _save(WidgetTester tester) async {
  final Finder btn =
      find.byKey(const ValueKey<String>('compaction-save-button'));
  await tester.ensureVisible(btn);
  await tester.pump();
  await tester.tap(btn);
  await _settle(tester);
  await _settle(tester);
}

/// 等已经排队的 SnackBar 全部过期退出（默认 4s + 进出动画），
/// 这样下一次保存的 SnackBar 才会立刻显示。
Future<void> _dismissSnack(WidgetTester tester) async {
  for (int i = 0; i < 4; i++) {
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 400));
  }
}

Future<void> _toggle(WidgetTester tester, String key, bool next) async {
  final DshSwitch sw = tester.widget<DshSwitch>(
    find.descendant(of: _switchHost(key), matching: find.byType(DshSwitch)),
  );
  sw.onChanged!(next);
  await _settle(tester);
}

String _texts(WidgetTester tester) => <String>[
      for (final Text w in tester.widgetList<Text>(find.byType(Text)))
        w.data ?? w.textSpan?.toPlainText() ?? '',
    ].join('\n');

Future<_FakeCompactionClient> _pump(
  WidgetTester tester, {
  Map<String, dynamic>? user,
  Size size = const Size(900, 5600),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeCompactionClient fake = _FakeCompactionClient(user: user);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => CompactionSection(
          pal: DshPalette.of(ctx),
          client: fake,
        ),
      ),
    ),
  ));
  await _settle(tester);
  return fake;
}

void main() {
  testWidgets('0.4 全部字段渲染：默认值来自 value，依赖上下文的默认值来自 schema default', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    expect(find.byType(TextField), findsNWidgets(16));
    final String text = _texts(tester);
    for (final String title in <String>[
      '请求压力阈值比例',
      '压力安全余量（tokens）',
      '尾部保留比例',
      '尾部保留 tokens',
      '引用窗口比例上限',
      '引用 tokens 上限',
      '摘要输出上限（tokens）',
      '摘要输出下限（tokens）',
      '摘要最多省略条数',
      '裁剪阈值（字符）',
      '保留头部（字符）',
      '保留尾部（字符）',
      '连续失败暂停阈值',
      '超窗最多恢复次数',
      '摘要 provider',
      '摘要 model',
    ]) {
      expect(text.contains(title), isTrue, reason: '缺少字段行：$title');
    }
    for (final MapEntry<String, String> e in _expectedText.entries) {
      expect(_fieldText(tester, e.key), e.value, reason: '字段 ${e.key} 的默认显示');
    }
    // 留空 = 继承：提示里写着原版默认值。
    expect(_fieldHint(tester, 'retainRatio'), '默认 0.16（留空继承）');
    expect(_fieldHint(tester, 'minSummaryTokens'), '默认 min(16384, maxTokens)');
    // 开关默认值。
    expect(_switchValue(tester, 'auto'), isTrue);
    expect(_switchValue(tester, 'retainTail'), isFalse);
    expect(_switchValue(tester, 'quoteBeforeSummary'), isFalse);
    expect(_switchValue(tester, 'includeFailedToolCalls'), isFalse);
    // schema 有 description 时优先用它，读不到用兜底文案。
    expect(text.contains('schema 文案：请求压力阈值比例'), isTrue);
    expect(text.contains('压力预算的安全余量 tokens（默认 65536）'), isTrue);
    // 只读状态行：默认引用态。
    expect(text.contains('当前形态（已保存）'), isTrue);
    expect(text.contains('引用态：不保留原始尾部'), isTrue);
  });

  testWidgets('阈值只改草稿：回车/失焦都不写回；点「保存」才落盘一条 settings/mutate（带 expectedRevision）', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    await _type(tester, 'thresholdRatio', '0.5');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await _settle(tester);
    // 把焦点移到另一个输入框（失焦）也不该写。
    await tester.tap(_field('headroomTokens'));
    await tester.pump();
    await _settle(tester);
    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(fake.callsOf('settings/update'), isEmpty);
    expect(_fieldText(tester, 'thresholdRatio'), '0.5');

    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ns'], 'compaction');
    expect(mutates.first['expectedRevision'], 7);
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['thresholdRatio'], 'value': 0.5},
    ]);
    expect(fake.callsOf('settings/update'), isEmpty, reason: '整页只走既有的 settings/mutate');
    expect(_fieldText(tester, 'thresholdRatio'), '0.5');
  });

  testWidgets('非法比例：改草稿不写；点保存弹原版措辞的错误（must be a number in (0, 1]）且不落盘', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    await _type(tester, 'thresholdRatio', '1.5');
    expect(fake.callsOf('settings/mutate'), isEmpty);
    await _save(tester);

    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(
      find.textContaining('must be a number in (0, 1]'),
      findsOneWidget,
    );
    expect(_fieldText(tester, 'thresholdRatio'), '1.5', reason: '失败后草稿保留');
  });

  testWidgets('summaryToolResultLimits：head+39+tail <= threshold；合法时整对象写回', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    await _type(tester, 'summaryToolResultLimits.thresholdChars', '100');
    expect(fake.callsOf('settings/mutate'), isEmpty, reason: '改草稿不发 RPC');
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(
      find.textContaining('must be at most thresholdChars (100)'),
      findsOneWidget,
    );

    await _type(tester, 'summaryToolResultLimits.thresholdChars', '3000');
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{
        'op': 'set',
        'path': <String>['summaryToolResultLimits'],
        'value': <String, dynamic>{
          'thresholdChars': 3000,
          'headChars': 1536,
          'tailChars': 448,
        },
      },
    ]);
    expect(_fieldText(tester, 'summaryToolResultLimits.thresholdChars'), '3000');
  });

  testWidgets('minSummaryTokens 留空 = min(16384, maxTokens)：maxTokens=8192 可保存，显式超限保存被拒', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    await _type(tester, 'maxTokens', '8192');
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['maxTokens'], 'value': '8192'},
    ]);
    expect(_fieldText(tester, 'maxTokens'), '8192');
    await _dismissSnack(tester);

    await _type(tester, 'minSummaryTokens', '16384');
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), hasLength(1), reason: '超限不得写回');
    expect(find.textContaining('must not exceed maxTokens (8192)'), findsOneWidget);
    expect(_fieldText(tester, 'minSummaryTokens'), '16384', reason: '失败后草稿保留');
  });

  testWidgets('retainTail=true 时 retainRatio 必须小于 thresholdRatio：保存时校验，改小后连同开关一次写入', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(
      tester,
      user: <String, dynamic>{'thresholdRatio': 0.1, 'retainRatio': 0.2},
    );
    await _toggle(tester, 'retainTail', true);
    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(_switchValue(tester, 'retainTail'), isTrue, reason: '开关先改本地草稿');

    await _save(tester);
    expect(fake.callsOf('settings/mutate'), isEmpty, reason: '校验不过不写回');
    expect(_switchValue(tester, 'retainTail'), isTrue, reason: '失败后草稿保留');
    expect(
      find.textContaining('must be less than the resolved thresholdRatio (0.1)'),
      findsOneWidget,
    );

    await _type(tester, 'retainRatio', '0.05');
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['retainRatio'], 'value': 0.05},
      <String, dynamic>{'op': 'set', 'path': <String>['retainTail'], 'value': true},
    ]);
    expect(_switchValue(tester, 'retainTail'), isTrue);
    expect(_texts(tester).contains('保留态：按 retainRatio=0.05 保留原始尾部'), isTrue);
  });

  testWidgets('retainTokens 与 retainRatio 互斥：两个都填保存被拒；清空另一个后同一次 mutate 里 set+unset', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(
      tester,
      user: <String, dynamic>{'retainTail': true, 'retainRatio': 0.2},
    );
    // 界面初始：retainRatio=0.2（user 层），retainTokens 为空（defaults）。
    expect(_fieldText(tester, 'retainRatio'), '0.2');
    expect(_fieldText(tester, 'retainTokens'), '');

    // 直接填 retainTokens：两个都非空 -> 互斥，保存被拒且不写。
    await _type(tester, 'retainTokens', '4096');
    expect(fake.callsOf('settings/mutate'), isEmpty, reason: '改草稿不发 RPC');
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(find.textContaining('mutually exclusive'), findsOneWidget);

    // 清空 retainRatio 再保存：同一次 mutate 里 set retainTokens + unset retainRatio。
    await _type(tester, 'retainRatio', '');
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'unset', 'path': <String>['retainRatio']},
      <String, dynamic>{'op': 'set', 'path': <String>['retainTokens'], 'value': '4096'},
    ]);
    expect(_fieldText(tester, 'retainRatio'), '');
    expect(_fieldText(tester, 'retainTokens'), '4096');
    expect(_texts(tester).contains('保留态：按固定 retainTokens=4096 保留原始尾部'), isTrue);
    await _dismissSnack(tester);

    // 反向：现在 retainTokens 已落盘（4096），再填 retainRatio -> 两个都非空，被拒。
    await _type(tester, 'retainRatio', '0.2');
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), hasLength(1), reason: '互斥不得写回');
    expect(find.textContaining('mutually exclusive'), findsOneWidget);

    // 清空 retainTokens 再保存：set retainRatio + unset retainTokens。
    await _type(tester, 'retainTokens', '');
    await _save(tester);
    final List<Map<String, dynamic>> second = fake.callsOf('settings/mutate');
    expect(second, hasLength(2));
    expect(second[1]['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['retainRatio'], 'value': 0.2},
      <String, dynamic>{'op': 'unset', 'path': <String>['retainTokens']},
    ]);
    expect(_fieldText(tester, 'retainTokens'), '');
    expect(_fieldText(tester, 'retainRatio'), '0.2');
    expect(_texts(tester).contains('保留态：按 retainRatio=0.2 保留原始尾部'), isTrue);
  });

  testWidgets('摘要 provider / model 必须成对：只填一个保存被拒，成对时一次写两个', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    await _type(tester, 'summarizationProvider', 'provider-x');
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(find.textContaining('must be set together'), findsOneWidget);

    await _type(tester, 'summarizationModel', 'model-y');
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['summarizationProvider'], 'value': 'provider-x'},
      <String, dynamic>{'op': 'set', 'path': <String>['summarizationModel'], 'value': 'model-y'},
    ]);
    expect(_fieldText(tester, 'summarizationProvider'), 'provider-x');
    expect(_fieldText(tester, 'summarizationModel'), 'model-y');
  });

  testWidgets('旧 compactionRetries 留在 user 层：给出提示并可一键清除（settings/mutate unset）', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(
      tester,
      user: <String, dynamic>{'compactionRetries': 1},
    );
    expect(_texts(tester).contains('compactionRetries'), isTrue);
    expect(find.byKey(const ValueKey<String>('compaction-clear-legacy')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('compaction-clear-legacy')));
    await _settle(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'unset', 'path': <String>['compactionRetries']},
    ]);
    expect(_texts(tester).contains('compactionRetries'), isFalse);
  });

  testWidgets('设置页导航注册：点「上下文压缩」进 CompactionSection（真实接线）', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: SettingsPage(client: client),
    ));
    await tester.pumpAndSettle();
    expect(find.text('上下文压缩'), findsOneWidget, reason: '导航里应有「上下文压缩」');
    await tester.tap(find.text('上下文压缩').first);
    await tester.pumpAndSettle();
    expect(find.byType(CompactionSection), findsOneWidget);
    expect(find.text('请求压力阈值比例'), findsOneWidget);
  });

  testWidgets('未修改点「保存」：不发任何 RPC，SnackBar 显示「已保存」', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), isEmpty);
    expect(fake.callsOf('settings/update'), isEmpty);
    expect(find.text('已保存'), findsOneWidget);
  });

  testWidgets('可选字段留空再保存 = unset（回到继承默认），与其它改动同一次 mutate', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(
      tester,
      user: <String, dynamic>{
        'minSummaryTokens': 16384,
        'maxTokens': '32768',
        'retainRatio': 0.2,
      },
    );
    expect(_fieldText(tester, 'minSummaryTokens'), '16384');
    expect(_fieldText(tester, 'maxTokens'), '32768');
    expect(_fieldText(tester, 'retainRatio'), '0.2');

    await _type(tester, 'minSummaryTokens', '');
    await _type(tester, 'maxTokens', '');
    await _type(tester, 'retainRatio', '');
    expect(fake.callsOf('settings/mutate'), isEmpty, reason: '改草稿不发 RPC');
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(1));
    expect(mutates.first['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'unset', 'path': <String>['retainRatio']},
      <String, dynamic>{'op': 'unset', 'path': <String>['maxTokens']},
      <String, dynamic>{'op': 'unset', 'path': <String>['minSummaryTokens']},
    ]);
    expect(_fieldText(tester, 'minSummaryTokens'), '');
    expect(_fieldText(tester, 'maxTokens'), '');
    expect(_fieldText(tester, 'retainRatio'), '');
  });

  testWidgets('保存失败：SnackBar 展示内核错误，草稿保留；重试成功才清草稿', (
    WidgetTester tester,
  ) async {
    final _FakeCompactionClient fake = await _pump(tester);
    fake.failMutate = true;
    await _type(tester, 'thresholdRatio', '0.5');
    await _toggle(tester, 'auto', false);
    await _save(tester);
    expect(fake.callsOf('settings/mutate'), hasLength(1));
    expect(find.textContaining('保存失败：'), findsOneWidget);
    expect(find.textContaining('gateway/internal'), findsOneWidget);
    expect(_fieldText(tester, 'thresholdRatio'), '0.5', reason: '失败后草稿仍在');
    expect(_switchValue(tester, 'auto'), isFalse, reason: '失败后开关草稿仍在');

    fake.failMutate = false;
    await _save(tester);
    final List<Map<String, dynamic>> mutates = fake.callsOf('settings/mutate');
    expect(mutates, hasLength(2));
    expect(mutates[1]['ops'], <Map<String, dynamic>>[
      <String, dynamic>{'op': 'set', 'path': <String>['thresholdRatio'], 'value': 0.5},
      <String, dynamic>{'op': 'set', 'path': <String>['auto'], 'value': false},
    ]);
    expect(_fieldText(tester, 'thresholdRatio'), '0.5');
    expect(_switchValue(tester, 'auto'), isFalse);
    expect(asMap(fake._view['user'])['thresholdRatio'], 0.5);
  });
}