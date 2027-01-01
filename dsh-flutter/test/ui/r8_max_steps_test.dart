import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/general_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// R8：单轮步数上限设置行（内核 `general.max_steps`）。
///
/// 用户报「单轮步数限制怎么还是不能改」——根因是内核侧从未接线（编译期常量
/// 32 无设置入口）。这一批：内核 `LoopCallbacks::max_steps` + `general.max_steps`
/// 字段 + 这一行输入，三层一起才是「能改」。
class _FakeClient extends DshClient {
  _FakeClient(this.maxSteps) : super(baseUrl: 'http://127.0.0.1:1');

  String maxSteps;
  final List<(String, Map<String, dynamic>)> calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    calls.add((endpoint, args));
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{
        'writable': true,
        'namespaces': <Object?>[
          <String, dynamic>{
            'ns': 'general',
            'revision': 3,
            'writable': true,
            'schema': <String, dynamic>{
              'type': 'object',
              'dict': <String, dynamic>{
                'max_steps': <String, dynamic>{
                  'type': 'string',
                  'description': '单轮最大 step 数（默认 32）',
                },
              },
            },
            'value': <String, dynamic>{'theme': 'system', 'max_steps': maxSteps},
            'user': <String, dynamic>{},
          },
        ],
      };
    }
    if (endpoint == 'settings/update') {
      final Map<String, dynamic> patch = Map<String, dynamic>.from(args['patch'] as Map);
      if (patch['max_steps'] is String) maxSteps = patch['max_steps'] as String;
      return <String, dynamic>{
        'ns': 'general',
        'revision': 4,
        'value': <String, dynamic>{'theme': 'system', 'max_steps': maxSteps},
        'user': <String, dynamic>{'max_steps': maxSteps},
      };
    }
    throw StateError('mock 里没有安排 $endpoint');
  }

  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;
}

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

Future<_FakeClient> _pump(WidgetTester tester, String maxSteps) async {
  tester.view.physicalSize = const Size(420, 2600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeClient fake = _FakeClient(maxSteps);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => GeneralSection(
          pal: DshPalette.of(ctx),
          client: fake,
          versionLoader: () async => null,
        ),
      ),
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

void main() {
  group('解析口径（与内核 core/engine.cc 的 MaxStepsFromText 一致）', () {
    test('1..1024 的纯整数通过', () {
      expect(GeneralSection.parseMaxStepsForTest('1'), 1);
      expect(GeneralSection.parseMaxStepsForTest('32'), 32);
      expect(GeneralSection.parseMaxStepsForTest('1024'), 1024);
    });

    test('空 / 0 / 负数 / 非数字 / 越界一律 null（不写回）', () {
      expect(GeneralSection.parseMaxStepsForTest(''), isNull);
      expect(GeneralSection.parseMaxStepsForTest('0'), isNull);
      expect(GeneralSection.parseMaxStepsForTest('-3'), isNull);
      expect(GeneralSection.parseMaxStepsForTest('abc'), isNull);
      expect(GeneralSection.parseMaxStepsForTest('12a'), isNull);
      expect(GeneralSection.parseMaxStepsForTest('1025'), isNull);
    });
  });

  testWidgets('行文案与初始值来自 describe', (WidgetTester tester) async {
    await _pump(tester, '32');
    final String text = _texts(tester);
    expect(text.contains('单轮步数上限'), isTrue);
    expect(text.contains('单轮最多跑多少步（1–1024，默认 32）；改完下一轮生效'), isTrue);
    final EditableText field = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .firstWhere((EditableText e) => e.controller.text == '32');
    expect(field.controller.text, '32');
  });

  testWidgets('改成 8 回车不写；点「保存」才写回 general.max_steps=8', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(tester, '32');
    final Finder field = find.byWidgetPredicate(
      (Widget w) => w is TextField && w.controller?.text == '32',
    );
    await tester.enterText(field, '8');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 0, reason: '回车/失焦不再即存，先留草稿');

    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('general-save-button')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('general-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 1);
    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect(save.$2['ns'], 'general');
    expect((save.$2['patch'] as Map)['max_steps'], '8');
    expect(save.$2['expectedRevision'], 3);
    expect(_texts(tester).contains('已保存'), isTrue);
  });

  testWidgets('非法值：点保存就地报错，一次写都不发；未修改时保存也不发 RPC', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(tester, '32');
    final Finder saveBtn =
        find.byKey(const ValueKey<String>('general-save-button'));
    await tester.ensureVisible(saveBtn);
    await tester.pump();
    // 未修改：点保存无 RPC。
    await tester.tap(saveBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 0);

    final Finder field = find.byWidgetPredicate(
      (Widget w) => w is TextField && w.controller?.text == '32',
    );
    await tester.enterText(field, '0');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);
    await tester.ensureVisible(saveBtn);
    await tester.pump();
    await tester.tap(saveBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('settings/update'), 0);
    expect(_texts(tester).contains('请输入 1–1024 的整数（默认 32）'), isTrue);
  });
}
