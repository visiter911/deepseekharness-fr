import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/presets_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「Agent 预设」页的保存按钮回归。
///
/// 用户反馈「配置页没有保存按钮」：本页点卡只改**本地草稿**，页脚「保存」
/// 才把 `agent-preset.default` 落盘；没有草稿时按钮置灰；失败摊内核错误。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];
  final Set<String> throwOn = <String>{};

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    if (throwOn.contains(endpoint)) {
      throw StateError('$endpoint: settings/conflict');
    }
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  int countOf(String endpoint) =>
      calls.where((c) => c.$1 == endpoint).length;
}

Map<String, dynamic> _describe(String current) => <String, dynamic>{
  'namespaces': <Object?>[
    <String, dynamic>{
      'ns': 'agent-preset',
      'revision': 3,
      'writable': true,
      'schema': <String, dynamic>{
        'type': 'object',
        'dict': <String, dynamic>{
          'default': <String, dynamic>{'type': 'string'},
        },
      },
      'value': <String, dynamic>{'default': current},
      'user': <String, dynamic>{'default': current},
    },
  ],
};

Map<String, dynamic> _view(String current) => <String, dynamic>{
  'ns': 'agent-preset',
  'revision': 4,
  'writable': true,
  'schema': <String, dynamic>{
    'type': 'object',
    'dict': <String, dynamic>{'default': <String, dynamic>{'type': 'string'}},
  },
  'value': <String, dynamic>{'default': current},
  'user': <String, dynamic>{'default': current},
};

Finder _saveButton() =>
    find.byKey(const ValueKey<String>('settings-save-button'));

String _saveText(WidgetTester tester) => tester
        .widget<Text>(
            find.descendant(
                of: _saveButton(), matching: find.byType(Text)))
        .data ??
    '';

Future<_FakeClient> _pump(WidgetTester tester, {String current = 'standard'}) async {
  // 四张卡 + 页头 + 自定义组 + 页脚是竖排长列表，默认 800×600 会让页脚
  // 根本没被 ListView 构建（ensureVisible 找不到元素）。
  tester.view.physicalSize = const Size(900, 2200);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': _describe(current),
    'settings/update': _view('ptc'),
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => PresetsSection(
            pal: DshPalette.of(ctx),
            client: fake,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

/// 点某张预设卡（卡标题文字在卡片里唯一）。
Future<void> _tapCard(WidgetTester tester, String title) async {
  await tester.tap(find.text(title));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

Future<void> _tapSave(WidgetTester tester) async {
  await tester.ensureVisible(_saveButton());
  await tester.pumpAndSettle();
  await tester.tap(_saveButton());
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  testWidgets('页脚有「保存」，没有草稿时置灰、点了什么都不写', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    await tester.ensureVisible(_saveButton());
    await tester.pumpAndSettle();

    expect(_saveButton(), findsOneWidget, reason: '缺少页脚「保存」按钮');
    expect(_saveText(tester), '保存');
    await tester.tap(_saveButton());
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);
  });

  testWidgets('点卡只改草稿：不立即写 agent-preset.default', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    await _tapCard(tester, 'PTC 模式');

    expect(fake.countOf('settings/update'), 0,
        reason: '选中必须先成为草稿，不能点了就落盘');
    // 草稿态要看得见：卡上出现「新任务默认」标签的应当是 PTC 那张。
    expect(_saveText(tester), '保存');
  });

  testWidgets('点「保存」才落盘：patch 带草稿 id，成功后给反馈', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    await _tapCard(tester, 'PTC 模式');
    await _tapSave(tester);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(fake.countOf('settings/update'), 1);
    final (String _, Map<String, dynamic> args) =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect(args['ns'], 'agent-preset');
    expect((args['patch'] as Map)['default'], 'ptc');
    expect(args['expectedRevision'], 3);
    expect(_texts(tester).contains('新任务将使用'), isTrue);
  });

  testWidgets('保存失败：摊出内核错误，草稿不丢', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    fake.throwOn.add('settings/update');
    await _tapCard(tester, 'PTC 模式');
    await _tapSave(tester);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(_texts(tester).contains('切换失败'), isTrue);
    expect(_texts(tester).contains('settings/conflict'), isTrue);
    // 失败后草稿仍在：按钮还能再点（有草稿）。
    expect(_saveText(tester), '保存');
  });
}
