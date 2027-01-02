/// 1.9.46 回归：暗色模式下「浅底配白字 / 固定亮底配浅字」的不可读文字。
///
/// 根因：移植版 DshPalette 缺少原版 `label-primary-foreground` /
/// `label-primary-inverted` / `switch-thumb` 三个语义色，控件在反转底色上仍用
/// 恒白的 `labelOnColor`，或把底色写死成亮色阶（nb00 / nb100）。
/// 对照原版：design-platform.css:257/409、258/410、298/450、181/333。
library;

import 'dart:math' as math;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/composer_attachments.dart';
import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/question.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/dsh_switch.dart';
import 'package:dsh_flutter/ui/file_preview_page.dart';
import 'package:dsh_flutter/ui/question_panel.dart';
import 'package:dsh_flutter/ui/state_dot.dart';
import 'package:dsh_flutter/ui/w4_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final DshPalette _dark = DshPalette.byBrightness(Brightness.dark);
final DshPalette _light = DshPalette.byBrightness(Brightness.light);

double _contrast(Color a, Color b) {
  final double la = a.computeLuminance();
  final double lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

Widget _host(Widget child, {Brightness brightness = Brightness.dark}) => MaterialApp(
      theme: buildDshTheme(brightness),
      home: Scaffold(body: Center(child: SizedBox(width: 360, child: child))),
    );

PendingQuestion _pending({bool multiSelect = false}) => PendingQuestion(
      eventId: 'e1',
      agentId: 'a1',
      callId: 'c1',
      questions: <QuestionItem>[
        QuestionItem(
          id: 'q1',
          question: '选哪个？',
          multiSelect: multiSelect,
          options: const <QuestionOption>[
            QuestionOption(label: '甲'),
            QuestionOption(label: '乙'),
          ],
        ),
      ],
    );

class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  Future<FileContent?> readFile(String path, {int? maxBytes}) async =>
      const FileContent(content: 'alpha\nbeta\ngamma\n', size: 17);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DshPalette 补齐原版语义色（design-platform.css）', () {
    test('labelPrimaryForeground：亮色 nb00 / 暗色 nb1000', () {
      expect(_light.labelPrimaryForeground, DshColors.nb00);
      expect(_dark.labelPrimaryForeground, DshColors.nb1000);
    });

    test('labelPrimaryInverted：亮色 nb00 / 暗色 nb800', () {
      expect(_light.labelPrimaryInverted, DshColors.nb00);
      expect(_dark.labelPrimaryInverted, DshColors.nb800);
    });

    test('switchThumb：亮色 nb00 / 暗色 nb400', () {
      expect(_light.switchThumb, DshColors.nb00);
      expect(_dark.switchThumb, DshColors.nb400);
    });

    test('暗色下新语义色与其底色的对比度 ≥ 4.5', () {
      expect(_contrast(_dark.labelPrimaryForeground, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
      expect(_contrast(_dark.labelPrimaryInverted, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
      expect(_contrast(_dark.labelSecondary, _dark.modulePlatform),
          greaterThanOrEqualTo(4.5));
      expect(_contrast(_dark.labelPrimary, DshColors.nb875),
          greaterThanOrEqualTo(4.5));
      // 修前用的 labelOnColor 恒白：在暗色近白底上几乎不可见。
      expect(_contrast(_dark.labelOnColor, _dark.labelPrimary), lessThan(1.2));
    });
  });

  group('DshSwitch 暗色 thumb', () {
    Color thumbColor(WidgetTester tester) {
      final Container thumb = tester.widget<Container>(find.descendant(
        of: find.byType(AnimatedAlign),
        matching: find.byType(Container),
      ));
      return (thumb.decoration! as BoxDecoration).color!;
    }

    testWidgets('开态 thumb 用 labelPrimaryForeground（暗色为深字），不再白压白',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(DshSwitch(value: true, onChanged: (_) {})));
      expect(thumbColor(tester), _dark.labelPrimaryForeground);
      expect(_contrast(thumbColor(tester), _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
    });

    testWidgets('关态 thumb 用 switchThumb（暗色 nb400）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(DshSwitch(value: false, onChanged: (_) {})));
      expect(thumbColor(tester), _dark.switchThumb);
    });
  });

  group('侧栏构建版本角标（原版 SidebarRoot.module.css:416-430）', () {
    testWidgets('暗色：labelPrimary 底上的字用 labelPrimaryInverted，不用恒白 onColor',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(W4BrandRow(
        pal: _dark,
        version: '1.9.45',
        onCopyVersion: (_) {},
      )));
      final Text version = tester.widget<Text>(find.text('1.9.45'));
      expect(version.style!.color, _dark.labelPrimaryInverted);
      expect(version.style!.color, isNot(_dark.labelOnColor));
      expect(_contrast(version.style!.color!, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
    });
  });

  group('附件移除圆钮（原版 ComposerAttachments.module.css:84-102）', () {
    testWidgets('暗色：labelPrimary 圆底上的 X 用 labelPrimaryInverted', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ComposerAttachmentsRail(
        attachments: const <ComposerAttachment>[
          ComposerAttachment(
            id: 'f1',
            kind: ComposerAttachmentKind.file,
            name: 'report.txt',
            bytes: 10,
          ),
        ],
        remove: (_) {},
      )));
      await tester.pump();
      final DshIcon close = tester.widget<DshIcon>(find.byWidgetPredicate(
        (Widget w) => w is DshIcon && identical(w.path, DshIcons.close),
      ));
      expect(close.color, _dark.labelPrimaryInverted);
      expect(close.color, isNot(_dark.labelOnColor));
      expect(_contrast(close.color!, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
    });
  });

  group('QuestionPanel 暗色选择态（原版 QuestionComposer.module.css:290-343）', () {
    Container badgeAround(WidgetTester tester, Finder finder, Color expected) {
      return tester
          .widgetList<Container>(find.ancestor(of: finder, matching: find.byType(Container)))
          .firstWhere((Container c) {
        final Decoration? d = c.decoration;
        return d is BoxDecoration && d.color == expected;
      });
    }

    testWidgets('未选序号块：底色 bg-module-platform，浅字在暗色下仍可读', (WidgetTester tester) async {
      await tester.pumpWidget(_host(QuestionPanel(pending: _pending(), pal: _dark)));
      await tester.pump();
      final Text number = tester.widget<Text>(find.text('1'));
      expect(number.style!.color, _dark.labelSecondary);
      final Container badge = badgeAround(tester, find.text('1'), _dark.modulePlatform);
      expect((badge.decoration! as BoxDecoration).color, _dark.modulePlatform);
      expect(_contrast(number.style!.color!, _dark.modulePlatform),
          greaterThanOrEqualTo(4.5));
    });

    testWidgets('单选选中序号块：labelPrimary 底 + labelPrimaryForeground 字',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(QuestionPanel(pending: _pending(), pal: _dark)));
      await tester.pump();
      await tester.tap(find.text('甲'));
      await tester.pump();
      final Text number = tester.widget<Text>(find.text('1'));
      expect(number.style!.color, _dark.labelPrimaryForeground);
      expect(number.style!.color, isNot(_dark.labelOnColor));
      badgeAround(tester, find.text('1'), _dark.labelPrimary);
      expect(_contrast(number.style!.color!, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
    });

    testWidgets('自定义答案有输入时：铅笔块底 labelPrimary，图标用 labelPrimaryForeground',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(QuestionPanel(pending: _pending(), pal: _dark)));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '自己写');
      await tester.pump();
      final Icon pencil = tester.widget<Icon>(find.byIcon(Icons.edit_outlined));
      expect(pencil.color, _dark.labelPrimaryForeground);
      expect(pencil.color, isNot(_dark.labelOnColor));
      expect(_contrast(pencil.color!, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
    });

    testWidgets('多选勾选态：labelPrimary 底上的勾用 labelPrimaryForeground',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        QuestionPanel(pending: _pending(multiSelect: true), pal: _dark),
      ));
      await tester.pump();
      await tester.tap(find.text('甲'));
      await tester.pump();
      final Icon check = tester.widget<Icon>(find.byIcon(Icons.check));
      expect(check.color, _dark.labelPrimaryForeground);
      expect(check.color, isNot(_dark.labelOnColor));
      expect(_contrast(check.color!, _dark.labelPrimary),
          greaterThanOrEqualTo(4.5));
    });
  });

  group('StateDot step 对勾（原版 StateDot.module.css:97）', () {
    testWidgets('暗色 done 对勾用 labelPrimaryForeground', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const DshStateDot(
        state: DshStateDotState.done,
        appearance: DshStateDotAppearance.step,
      )));
      final DshIcon check = tester.widget<DshIcon>(find.byType(DshIcon));
      expect(check.color, _dark.labelPrimaryForeground);
    });
  });

  group('文件预览查找浮层（原版 bg-layer-1：亮 nb00 / 暗 nb875）', () {
    testWidgets('暗色：浮层底色不再是固定白，输入文字保持浅色且可读', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: buildDshTheme(Brightness.dark),
        home: FilePreviewPage(
          pal: _dark,
          client: _FakeClient(),
          path: '/tmp/a.txt',
          name: 'a.txt',
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('在文件中查找'));
      await tester.pumpAndSettle();
      final Finder field = find.byType(TextField);
      expect(field, findsOneWidget);
      final Container panel = tester
          .widgetList<Container>(find.ancestor(of: field, matching: find.byType(Container)))
          .firstWhere((Container c) {
        final Decoration? d = c.decoration;
        return d is BoxDecoration && d.color != null;
      });
      final Color panelColor = (panel.decoration! as BoxDecoration).color!;
      expect(panelColor, DshColors.nb875);
      expect(panelColor, isNot(DshColors.nb00));
      final TextField input = tester.widget<TextField>(field);
      expect(input.style!.color, _dark.labelPrimary);
      expect(_contrast(input.style!.color!, panelColor),
          greaterThanOrEqualTo(4.5));
    });
  });
}
