import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/shell_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「命令执行（终端）」section 的 widget 证据。
///
/// 数据面按 dsh-core-cpp/src/settings/endpoints.cc:621-637 里
/// store->Register("pwsh", ...) 的真实形状造：只有 enabled / timeout_ms /
/// script_dir 三个 StringField。这正好挡住两类回归：
/// - 原版 ShellCard 的 maxOutputBytes 在内核没有字段，界面**不该**凭空多出第二格；
/// - 「已覆盖 / 恢复默认 / 保存」这套原版桩（SettingsForm、SettingsValueField）
///   必须真的按 user 层的存在性与 revision 工作。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  /// endpoint -> 返回的 result.value。
  final Map<String, Map<String, dynamic>> responses;

  /// 调用记录：断言端点与参数用。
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

  Map<String, dynamic>? lastArgs(String endpoint) {
    for (final (String, Map<String, dynamic>) call in calls.reversed) {
      if (call.$1 == endpoint) return call.$2;
    }
    return null;
  }
}

/// pwsh namespace 的 describe 视图（字段顺序与内核 dict 一致）。
///
/// [user] 非空表示用户层覆盖过 timeout_ms（「已覆盖」标签的依据）。
Map<String, dynamic> _describe({
  String timeoutMs = '120000',
  Map<String, dynamic>? user,
  bool includePwsh = true,
}) {
  return <String, dynamic>{
    'writable': true,
    'hasDocument': true,
    'namespaces': <Object?>[
      if (includePwsh)
        <String, dynamic>{
          'ns': 'pwsh',
          'revision': 7,
          'autoGenerate': false,
          'applies': 'live',
          'secrets': <Object?>[],
          'schema': <String, dynamic>{
            'type': 'object',
            'dict': <String, dynamic>{
              'enabled': <String, dynamic>{'type': 'string', 'default': 'true'},
              'timeout_ms': <String, dynamic>{
                'type': 'string',
                'default': '120000',
                'description': '单次 pwsh 命令超时毫秒（schema 文案）',
              },
              'script_dir': <String, dynamic>{'type': 'string', 'default': ''},
            },
          },
          'value': <String, dynamic>{
            'enabled': 'true',
            'timeout_ms': timeoutMs,
            'script_dir': '',
          },
          'base': <String, dynamic>{
            'enabled': 'true',
            'timeout_ms': '120000',
            'script_dir': '',
          },
          'user': ?user,
        },
    ],
  };
}

/// settings/mutate 成功后的 pwsh 视图（SettingsData.load 会用新 describe 替换）。
Map<String, dynamic> _describeAfter(String timeoutMs, {String? user}) =>
    _describe(timeoutMs: timeoutMs, user: <String, dynamic>{'timeout_ms': user ?? timeoutMs});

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

Future<_FakeClient> _pump(
  WidgetTester tester, {
  String timeoutMs = '120000',
  Map<String, dynamic>? user,
  bool includePwsh = true,
  bool writable = true,
  Map<String, Map<String, dynamic>> extra = const <String, Map<String, dynamic>>{},
}) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': _describe(
      timeoutMs: timeoutMs,
      user: user,
      includePwsh: includePwsh,
    ),
    ...extra,
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => ShellSection(
            pal: DshPalette.of(ctx),
            client: fake,
            writable: writable,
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
  testWidgets('页标题/说明与唯一一格字段都渲染，且不出现内核没有的 maxOutputBytes 格', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    final String text = _texts(tester);
    // 标题与一句话说明：原版 locales.ts:32-33 的 title / description。
    expect(text.contains('终端'), isTrue);
    expect(text.contains('限制每条命令最多能跑多久、最多输出多少内容。'), isTrue);
    // 唯一真实存在的字段：命令超时（原版 locales.ts:34）。
    expect(text.contains('命令超时（毫秒）'), isTrue);
    expect(find.byType(TextField), findsNWidgets(1));
    // 原版第二格 maxOutputBytes 在内核没有对应设置字段，界面不许凭空多画。
    expect(text.contains('单流输出上限'), isFalse);
    expect(text.contains('输出上限'), isFalse);
    // 提示文案取原版 timeoutMsHint（locales.ts:35）。
    expect(text.contains('单条命令允许运行多久，超时即终止。'), isTrue);
  });

  testWidgets('值来自 describe 的 value；没有 user 层时不显示「已覆盖」', (
    WidgetTester tester,
  ) async {
    await _pump(tester, timeoutMs: '90000');

    final EditableText field =
        tester.widgetList<EditableText>(find.byType(EditableText)).single;
    expect(field.controller.text, '90000');
    expect(_texts(tester).contains('已覆盖'), isFalse);
    expect(_texts(tester).contains('恢复默认'), isFalse);
  });

  testWidgets('user 层有 timeout_ms 时显示「已覆盖」与「恢复默认」', (
    WidgetTester tester,
  ) async {
    await _pump(tester, user: <String, dynamic>{'timeout_ms': '42000'}, timeoutMs: '42000');

    final String text = _texts(tester);
    expect(text.contains('已覆盖'), isTrue);
    expect(text.contains('恢复默认'), isTrue);
  });

  testWidgets('改值后保存：一次 settings/mutate，带 set op 与暂存起点的 revision', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      extra: <String, Map<String, dynamic>>{
        'settings/mutate': _describeAfter('65000'),
      },
    );

    await tester.enterText(find.byType(TextField), '65000');
    await tester.pump();

    // 未点保存前不发任何写请求（原版：只有 save 才写，SettingsForm.tsx:56）。
    expect(fake.countOf('settings/mutate'), 0);

    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(fake.countOf('settings/mutate'), 1);
    final Map<String, dynamic> args = fake.lastArgs('settings/mutate')!;
    expect(args['ns'], 'pwsh');
    expect(args['expectedRevision'], 7);
    final List<Object?> ops = args['ops'] as List<Object?>;
    expect(ops.length, 1);
    final Map<String, dynamic> op = Map<String, dynamic>.from(ops.single as Map);
    expect(op['op'], 'set');
    expect((op['path'] as List<Object?>).single, 'timeout_ms');
    expect(op['value'], '65000');
  });

  testWidgets('非法文本挡住保存，并显示原版 invalidNumber 文案', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      extra: <String, Map<String, dynamic>>{
        'settings/mutate': _describeAfter('120000'),
      },
    );

    await tester.enterText(find.byType(TextField), '12秒');
    await tester.pump();

    expect(_texts(tester).contains('请填数字；留空表示使用默认值。'), isTrue);
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(fake.countOf('settings/mutate'), 0);
  });

  testWidgets('留空保存 = 用 unset 清除覆盖（原版 clear 的等价物）', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      user: <String, dynamic>{'timeout_ms': '42000'},
      timeoutMs: '42000',
      extra: <String, Map<String, dynamic>>{
        'settings/mutate': _describeAfter('120000'),
      },
    );

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(fake.countOf('settings/mutate'), 1);
    final List<Object?> ops =
        (fake.lastArgs('settings/mutate')!['ops'] as List<Object?>);
    final Map<String, dynamic> op = Map<String, dynamic>.from(ops.single as Map);
    expect(op['op'], 'unset');
    expect((op['path'] as List<Object?>).single, 'timeout_ms');
  });

  testWidgets('「恢复默认」把输入框回到合成层值，并可保存为 unset', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      user: <String, dynamic>{'timeout_ms': '30000'},
      timeoutMs: '30000',
      extra: <String, Map<String, dynamic>>{
        'settings/mutate': _describeAfter('120000'),
      },
    );

    await tester.tap(find.text('恢复默认'));
    await tester.pump();

    final EditableText field =
        tester.widgetList<EditableText>(find.byType(EditableText)).single;
    // 合成层（base）的 timeout_ms 是 120000。
    expect(field.controller.text, '120000');

    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final List<Object?> ops =
        (fake.lastArgs('settings/mutate')!['ops'] as List<Object?>);
    expect(
      Map<String, dynamic>.from(ops.single as Map)['op'],
      'unset',
    );
  });

  testWidgets('保存失败时保留草稿并显示原版 saveFailed 文案', (
    WidgetTester tester,
  ) async {
    // 没有安排 settings/mutate -> 抛错，等价于宿主拒绝。
    final _FakeClient fake = await _pump(tester);

    await tester.enterText(find.byType(TextField), '65000');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(_texts(tester).contains('本部署没有接受这些值，已保留供你修改。'), isTrue);
    // 草稿仍在（用户能改，不用重打）。
    final EditableText field =
        tester.widgetList<EditableText>(find.byType(EditableText)).single;
    expect(field.controller.text, '65000');
    expect(fake.countOf('settings/mutate'), 1);
  });

  testWidgets('namespace 未被服务时整块换原文案，不画表单', (
    WidgetTester tester,
  ) async {
    await _pump(tester, includePwsh: false);

    final String text = _texts(tester);
    expect(text.contains('该插件当前未加载，暂时无法配置。'), isTrue);
    expect(find.byType(TextField), findsNothing);
    // 标题仍在（原版页头由外层画，与本页可用性无关）。
    expect(text.contains('终端'), isTrue);
  });

  testWidgets('writable=false 时显示只读提示并把控件禁用', (WidgetTester tester) async {
    await _pump(tester, writable: false);

    expect(_texts(tester).contains('本部署的设置为只读。'), isTrue);
    final EditableText field =
        tester.widgetList<EditableText>(find.byType(EditableText)).single;
    expect(field.readOnly, isTrue);
  });
}
