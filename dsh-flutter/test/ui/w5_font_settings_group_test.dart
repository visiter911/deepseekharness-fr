import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/font_settings_group.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// W5 批次：字体设置组（代码字号 / 终端字号 / 三种字体族）的行为测试。

class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;
  final List<(String, Map<String, dynamic>)> calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    calls.add((endpoint, args));
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  Map<String, dynamic>? lastArgs(String endpoint) {
    for (final (String, Map<String, dynamic>) c in calls.reversed) {
      if (c.$1 == endpoint) return c.$2;
    }
    return null;
  }
}

Map<String, dynamic> _describe({
  int textSize = 14,
  int codeSize = 12,
  int terminalSize = 12,
  String codeFamily = '',
  bool includeTheme = true,
}) {
  return <String, dynamic>{
    'writable': true,
    'namespaces': <Object?>[
      if (includeTheme)
        <String, dynamic>{
          'ns': 'ui-theme',
          'revision': 3,
          'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
          'value': <String, dynamic>{
            'text_size': textSize,
            'text_family': '',
            'code_family': codeFamily,
            'code_size': codeSize,
            'terminal_family': '',
            'terminal_size': terminalSize,
          },
          'base': <String, dynamic>{
            'text_size': 14,
            'text_family': '',
            'code_family': '',
            'code_size': 12,
            'terminal_family': '',
            'terminal_size': 12,
          },
          'user': <String, dynamic>{},
        },
    ],
  };
}

Map<String, dynamic> _updated(Map<String, dynamic> value) => <String, dynamic>{
      'ns': 'ui-theme',
      'revision': 4,
      'value': value,
      'base': <String, dynamic>{},
      'user': <String, dynamic>{},
    };

String _texts(WidgetTester tester) {
  return <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ].join('\n');
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  Map<String, dynamic>? describe,
  Map<String, Map<String, dynamic>> extra = const <String, Map<String, dynamic>>{},
  bool writable = true,
}) async {
  tester.view.physicalSize = const Size(420, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': describe ?? _describe(),
    ...extra,
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => SingleChildScrollView(
            child: FontSettingsGroup(pal: DshPalette.of(ctx), client: fake, writable: writable),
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
  group('normalizeFontFamily（theme-settings.ts:163-169）', () {
    test('非通用名加双引号、通用名不加', () {
      expect(normalizeFontFamily('Segoe UI'), '"Segoe UI"');
      expect(normalizeFontFamily('monospace'), 'monospace');
      // 原版只对通用族判大小写、但保留原文（theme-settings.ts:167 的 name.toLowerCase() 仅用于判断）。
      expect(normalizeFontFamily('MONOSPACE'), 'MONOSPACE');
      expect(normalizeFontFamily('Sarasa Mono SC, monospace'), '"Sarasa Mono SC", monospace');
    });

    test('空串与全空条目回空串（= 用内置字体栈）', () {
      expect(normalizeFontFamily(''), '');
      expect(normalizeFontFamily('  , ,'), '');
    });

    test('删掉引号、反斜杠、尖括号与控制字符', () {
      expect(normalizeFontFamily('a"b<d>e'), '"abde"');
      expect(normalizeFontFamily('x\u0007 y'), '"x y"');
    });

    test('连续空白压成一个空格并 trim', () {
      expect(normalizeFontFamily('  JetBrains   Mono  '), '"JetBrains Mono"');
    });

    test('归一化是幂等的', () {
      final String once = normalizeFontFamily('A,B');
      expect(normalizeFontFamily(once), once);
    });
  });

  group('字号取值区间（theme-settings.ts:24-27 / 57-61）', () {
    test('正文 10..22', () {
      expect(isFontSize('text', 9), isFalse);
      expect(isFontSize('text', 10), isTrue);
      expect(isFontSize('text', 22), isTrue);
      expect(isFontSize('text', 23), isFalse);
    });

    test('代码 10..16、终端 10..20', () {
      expect(isFontSize('code', 16), isTrue);
      expect(isFontSize('code', 17), isFalse);
      expect(isFontSize('terminal', 20), isTrue);
      expect(isFontSize('terminal', 21), isFalse);
    });
  });

  group('widget', () {
    testWidgets('默认收起：只有正文一行；文案逐字取自 locales.ts:9-10、21', (WidgetTester tester) async {
      await _pump(tester);
      final String text = _texts(tester);
      expect(text.contains('字号大小'), isTrue);
      expect(text.contains('仅影响会话内容的字号'), isTrue);
      expect(text.contains('px'), isTrue);
      expect(find.byType(TextField), findsNothing);
      expect(text.contains('代码字号'), isFalse);
      expect(text.contains('终端字号'), isFalse);
      expect(text.contains('正文字体'), isFalse);
    });

    testWidgets('点展开按钮后严格按原版顺序出现五行 + 三个字体族输入框', (WidgetTester tester) async {
      await _pump(tester);
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      final String text = _texts(tester);

      final List<int> order = <String>[
        '正文字体',
        '代码字体',
        '代码字号',
        '终端字体',
        '终端字号',
      ].map(text.indexOf).toList();
      for (final int i in order) {
        expect(i, greaterThanOrEqualTo(0), reason: text);
      }
      for (int i = 1; i < order.length; i++) {
        expect(order[i], greaterThan(order[i - 1]), reason: '展开区行顺序照 FontSettingsGroup.tsx:46-53');
      }
      expect(find.byType(TextField), findsNWidgets(3));
      expect(text.contains('用于代码块、行内代码与工具输出'), isTrue);
      expect(text.contains('用于侧栏终端'), isTrue);
    });

    testWidgets('再点一次展开按钮收起', (WidgetTester tester) async {
      await _pump(tester);
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('字号值来自内核视图；点下箭头写 settings/update 并带 revision', (WidgetTester tester) async {
      final _FakeClient fake = await _pump(
        tester,
        describe: _describe(textSize: 16),
        extra: <String, Map<String, dynamic>>{
          'settings/update': _updated(<String, dynamic>{'text_size': 15}),
        },
      );
      await tester.tap(find.bySemanticsLabel(FontRowCopy.decrease['text']!));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final Map<String, dynamic> args = fake.lastArgs('settings/update')!;
      expect(args['ns'], 'ui-theme');
      expect(args['expectedRevision'], 3);
      expect((args['patch'] as Map<String, dynamic>)['text_size'], 15);
    });

    testWidgets('上界 22 时上箭头禁用，不会写请求', (WidgetTester tester) async {
      final _FakeClient fake = await _pump(tester, describe: _describe(textSize: 22));
      await tester.tap(find.bySemanticsLabel(FontRowCopy.increase['text']!));
      await tester.pump();
      expect(fake.calls.where((c) => c.$1 == 'settings/update'), isEmpty);
    });

    testWidgets('展开后代码字号显示内核值 12（不是原版的 11）', (WidgetTester tester) async {
      await _pump(tester, describe: _describe(codeSize: 12, terminalSize: 12));
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      expect(_texts(tester).contains('12'), isTrue);
    });

    testWidgets('字体族输入框回车提交归一化后的串', (WidgetTester tester) async {
      final _FakeClient fake = await _pump(
        tester,
        extra: <String, Map<String, dynamic>>{
          'settings/update': _updated(<String, dynamic>{'code_family': '"Sarasa Mono SC", monospace'}),
        },
      );
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      await tester.enterText(find.byType(TextField).at(1), 'Sarasa Mono SC, monospace');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final Map<String, dynamic> args = fake.lastArgs('settings/update')!;
      expect((args['patch'] as Map<String, dynamic>)['code_family'], '"Sarasa Mono SC", monospace');
      // 保存后的（归一化）值同步进输入框。
      final TextEditingController ctl =
          tester.widget<TextField>(find.byType(TextField).at(1)).controller!;
      expect(ctl.text, '"Sarasa Mono SC", monospace');
    });

    testWidgets('留空字体族 = 写空串（回内置字体栈）', (WidgetTester tester) async {
      final _FakeClient fake = await _pump(
        tester,
        describe: _describe(codeFamily: '"JetBrains Mono"'),
        extra: <String, Map<String, dynamic>>{
          'settings/update': _updated(<String, dynamic>{'code_family': ''}),
        },
      );
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      await tester.enterText(find.byType(TextField).at(1), '   ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final Map<String, dynamic> args = fake.lastArgs('settings/update')!;
      expect((args['patch'] as Map<String, dynamic>)['code_family'], '');
    });

    testWidgets('审计 #28：字体族 controller 跨重建复用（文本/光标/焦点保留，不新建）', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      final TextEditingController before =
          tester.widget<TextField>(find.byType(TextField).at(1)).controller!;
      // 输入尚未提交的文本，并把光标放到中间。
      await tester.enterText(find.byType(TextField).at(1), 'JetBrains Mono');
      await tester.pump();
      before.selection = const TextSelection.collapsed(offset: 3);
      await tester.pump();
      expect(before.text, 'JetBrains Mono');
      // 触发组内 build 重跑（MediaQuery 变化 → _rowFrame 依赖宽度 → rebuild），不点别的控件、
      // 不改变任何服务端值。旧实现每次 build 都新建 controller（输入会被服务端值顶掉）。
      tester.view.physicalSize = const Size(420, 1300);
      await tester.pump();
      final TextEditingController after =
          tester.widget<TextField>(find.byType(TextField).at(1)).controller!;
      expect(identical(after, before), isTrue, reason: '重建不得新建 controller');
      expect(after.text, 'JetBrains Mono', reason: '未提交的输入不能被重建抹掉');
      expect(after.selection.baseOffset, 3, reason: '光标位置保留');
      // 同一个 TextField 元素/焦点保持：主焦点仍在该输入框上。
      final BuildContext fieldContext =
          tester.element(find.byType(TextField).at(1));
      expect(Focus.of(fieldContext).hasFocus, isTrue, reason: '重建后焦点保留');
      // 三个 role 各自一个 controller（互不复用）。
      final TextEditingController textCtl =
          tester.widget<TextField>(find.byType(TextField).at(0)).controller!;
      final TextEditingController terminalCtl =
          tester.widget<TextField>(find.byType(TextField).at(2)).controller!;
      expect(identical(textCtl, before), isFalse);
      expect(identical(terminalCtl, before), isFalse);
      expect(identical(textCtl, terminalCtl), isFalse);
    });

    testWidgets('只读部署：点箭头不发写请求，输入框 readOnly', (WidgetTester tester) async {
      final _FakeClient fake = await _pump(tester, writable: false);
      await tester.tap(find.bySemanticsLabel(FontRowCopy.increase['text']!));
      await tester.pump();
      expect(fake.calls.where((c) => c.$1 == 'settings/update'), isEmpty);
      await tester.tap(find.bySemanticsLabel(FontRowCopy.more));
      await tester.pump();
      final EditableText field = tester.widgetList<EditableText>(find.byType(EditableText)).first;
      expect(field.readOnly, isTrue);
    });

    testWidgets('namespace 未服务时整组不画（原版 whileServed）', (WidgetTester tester) async {
      await _pump(tester, describe: _describe(includeTheme: false));
      expect(find.byType(Text), findsNothing);
    });
  });
}
