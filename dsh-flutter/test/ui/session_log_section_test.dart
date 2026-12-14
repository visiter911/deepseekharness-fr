import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/session_log_section.dart';
import 'package:dsh_flutter/ui/dsh_switch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「会话日志上传」开关行的 widget 证据。
///
/// 行为对照原版 @deepseek-ai/dsh-client-ui-settings-session-log：
/// - 它编译在「本部署有没有服务 session-log-deepseek」上
///   （client/index.ts:36 的 configForms.whileServed）：没服务就整行不画。
///   本内核（dsh-core-cpp/src）**没有**该端点/namespace，所以这条分支是
///   真实存在的日常路径，必须有测试守住「不画假开关」。
/// - 标题 14/20、描述 12/18 用 label-secondary（UploadRow.module.css:1-21）。
/// - 开关改动即写（upload-preference.ts:30-44），结局经 notice 抛出
///   「设置已保存」/「无法保存设置」（locales.ts:5-7）。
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

  Map<String, dynamic>? lastArgs(String endpoint) {
    for (final (String, Map<String, dynamic>) call in calls.reversed) {
      if (call.$1 == endpoint) return call.$2;
    }
    return null;
  }
}

/// session-log-deepseek namespace 的 describe 视图（原版 UploadSettings 只有
/// 一个 enabled 布尔，upload-preference.ts:5-8）。
Map<String, dynamic> _describe({required bool served, bool enabled = false}) =>
    <String, dynamic>{
  'writable': true,
  'hasDocument': true,
  'namespaces': <Object?>[
    if (served)
      <String, dynamic>{
        'ns': kSessionLogNamespace,
        'revision': 2,
        'autoGenerate': false,
        'applies': 'live',
        'secrets': <Object?>[],
        'schema': <String, dynamic>{
          'type': 'object',
          'dict': <String, dynamic>{
            'enabled': <String, dynamic>{'type': 'boolean', 'default': false},
          },
        },
        'value': <String, dynamic>{'enabled': enabled},
        'base': <String, dynamic>{'enabled': false},
      },
  ],
};

String _texts(WidgetTester tester) {
  return <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ].join('\n');
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  bool served = true,
  bool enabled = false,
  Map<String, Map<String, dynamic>> extra = const <String, Map<String, dynamic>>{},
  ValueChanged<SessionLogNotice>? onNotice,
}) async {
  tester.view.physicalSize = const Size(900, 1200);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': _describe(served: served, enabled: enabled),
    ...extra,
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => SessionLogSection(
            pal: DshPalette.of(ctx),
            client: fake,
            onNotice: onNotice,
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
  testWidgets('namespace 已服务：渲染标题与描述，且描述用 label-secondary', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    final String text = _texts(tester);
    // 原版中文文案（locales.ts:10-15）。
    expect(text.contains('在使用官方模型 API 时上传 Session Log'), isTrue);
    expect(text.contains('帮助改进 DeepSeek 模型与产品'), isTrue);

    // 描述那一行的颜色必须是 labelSecondary（UploadRow.module.css:15-20 的
    // .description），不是别的层；标题用 labelPrimary。
    final DshPalette pal = DshPalette.of(
      tester.element(find.byType(SessionLogSection)),
    );
    final Text description = tester
        .widgetList<Text>(find.byType(Text))
        .firstWhere((Text t) => (t.data ?? '') == '帮助改进 DeepSeek 模型与产品');
    expect(description.style?.color, pal.labelSecondary);
    expect(description.style?.fontSize, 12);

    final Text title = tester
        .widgetList<Text>(find.byType(Text))
        .firstWhere((Text t) => (t.data ?? '') == '在使用官方模型 API 时上传 Session Log');
    expect(title.style?.color, pal.labelPrimary);
    expect(title.style?.fontSize, 14);
  });

  testWidgets('namespace 未被服务：整行不画（原版 whileServed 未触发）', (
    WidgetTester tester,
  ) async {
    await _pump(tester, served: false);

    final String text = _texts(tester);
    expect(text.contains('在使用官方模型 API 时上传 Session Log'), isFalse);
    expect(text.contains('帮助改进 DeepSeek 模型与产品'), isFalse);
    expect(find.byType(DshSwitch), findsNothing);
  });

  testWidgets('开关初值 false 来自 describe 的 value.enabled', (
    WidgetTester tester,
  ) async {
    await _pump(tester, enabled: false);
    expect(tester.widget<DshSwitch>(find.byType(DshSwitch)).value, isFalse);
  });

  testWidgets('开关初值 true 来自 describe 的 value.enabled', (
    WidgetTester tester,
  ) async {
    await _pump(tester, enabled: true);
    expect(tester.widget<DshSwitch>(find.byType(DshSwitch)).value, isTrue);
  });

  testWidgets('打开开关：一次 settings/mutate，带 set op 与 revision，并抛 saved', (
    WidgetTester tester,
  ) async {
    final List<SessionLogNotice> notices = <SessionLogNotice>[];
    final _FakeClient fake = await _pump(
      tester,
      onNotice: notices.add,
      extra: <String, Map<String, dynamic>>{
        // 只安排写回；成功后 SettingsData.load 会重拉 base describe。
        'settings/mutate': <String, dynamic>{},
      },
    );

    await tester.tap(find.byType(DshSwitch));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(fake.countOf('settings/mutate'), 1);
    final Map<String, dynamic> args = fake.lastArgs('settings/mutate')!;
    expect(args['ns'], kSessionLogNamespace);
    expect(args['expectedRevision'], 2);
    final List<Object?> ops = args['ops'] as List<Object?>;
    final Map<String, dynamic> op = Map<String, dynamic>.from(ops.single as Map);
    expect(op['op'], 'set');
    expect((op['path'] as List<Object?>).single, 'enabled');
    expect(op['value'], isTrue);

    // 原版成功后弹「设置已保存」（locales.ts:13）。
    expect(notices, <SessionLogNotice>[SessionLogNotice.saved]);
    expect(sessionLogNoticeText(SessionLogNotice.saved), '设置已保存');
  });

  testWidgets('宿主拒绝写入：抛 failed，且提示文案是「无法保存设置」', (
    WidgetTester tester,
  ) async {
    final List<SessionLogNotice> notices = <SessionLogNotice>[];
    // 没安排 settings/mutate -> rpc 抛错，等价与宿主拒绝。
    await _pump(tester, onNotice: notices.add);

    await tester.tap(find.byType(DshSwitch));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(notices, <SessionLogNotice>[SessionLogNotice.failed]);
    expect(sessionLogNoticeText(SessionLogNotice.failed), '无法保存设置');
  });

  testWidgets('close 语义：从 false 切到 true 传的是取反后的值', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      enabled: true,
      extra: <String, Map<String, dynamic>>{
        'settings/mutate': <String, dynamic>{},
      },
    );

    await tester.tap(find.byType(DshSwitch));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    final List<Object?> ops =
        (fake.lastArgs('settings/mutate')!['ops'] as List<Object?>);
    expect(Map<String, dynamic>.from(ops.single as Map)['value'], isFalse);
  });

  testWidgets('last=true 时不画分线，last=false 时画 0.5px 分线', (WidgetTester tester) async {
    Future<void> pumpWithLast(bool last) async {
      final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
        'settings/describe': _describe(served: true),
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext ctx) => SessionLogSection(
                pal: DshPalette.of(ctx),
                client: fake,
                last: last,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
    }

    // 行分隔线是 0.5 高的无子 Container（SettingsRows.dart 同款手法）。
    int dividerCount() => tester
        .widgetList<Container>(
          find.descendant(
            of: find.byType(SessionLogSection),
            matching: find.byType(Container),
          ),
        )
        .where((Container c) => c.constraints?.maxHeight == 0.5)
        .length;

    await pumpWithLast(false);
    expect(dividerCount(), 1);

    await pumpWithLast(true);
    expect(dividerCount(), 0);
  });
}
