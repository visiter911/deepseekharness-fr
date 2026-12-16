import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/model_capabilities_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 模型能力页「输入后直接点保存」的回归：修复前只有键盘提交才会回写 _models。

Map<String, dynamic> _model() => <String, dynamic>{
      'id': 'm-1',
      'display_name': 'old-name',
      'context_window': 128000,
      'max_output': 8192,
      'input_types': <String>['text'],
      'reasoning': 'none',
    };

void main() {
  testWidgets('改三个字段后不按回车直接点保存：onSave 收到新值', (WidgetTester tester) async {
    List<Map<String, dynamic>>? saved;
    tester.view.physicalSize = const Size(900, 2200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (BuildContext ctx) => ModelCapabilitiesPage(
          pal: DshPalette.of(ctx),
          models: <Map<String, dynamic>>[_model()],
          onSave: (List<Map<String, dynamic>> models) async {
            saved = models.map((Map<String, dynamic> e) => Map<String, dynamic>.from(e)).toList();
          },
        ),
      ),
    ));
    await tester.pump();

    // 显示名称、上下文窗口、最大输出三个输入框按 _field 顺序排列。
    final List<TextField> fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields.length, 3, reason: '显示名称 + 上下文窗口 + 最大输出');
    await tester.enterText(find.byType(TextField).at(0), 'new-name');
    await tester.enterText(find.byType(TextField).at(1), '64K');
    await tester.enterText(find.byType(TextField).at(2), '1000');
    await tester.pump();

    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(saved, isNotNull, reason: '点保存必须调用 onSave');
    expect(saved!.single['display_name'], 'new-name');
    expect(saved!.single['context_window'], 64000);
    expect(saved!.single['max_output'], 1000);
  });

  testWidgets('键盘提交路径仍生效（onSubmitted 属于旧入口）', (WidgetTester tester) async {
    List<Map<String, dynamic>>? saved;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (BuildContext ctx) => ModelCapabilitiesPage(
          pal: DshPalette.of(ctx),
          models: <Map<String, dynamic>>[_model()],
          onSave: (List<Map<String, dynamic>> models) async {
            saved = models.map((Map<String, dynamic> e) => Map<String, dynamic>.from(e)).toList();
          },
        ),
      ),
    ));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(0), 'submitted-name');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(saved!.single['display_name'], 'submitted-name');
  });

  testWidgets('空值：容量输入清空 = 移除字段（继承默认）；显示名称清空 = 空串', (WidgetTester tester) async {
    List<Map<String, dynamic>>? saved;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (BuildContext ctx) => ModelCapabilitiesPage(
          pal: DshPalette.of(ctx),
          models: <Map<String, dynamic>>[_model()],
          onSave: (List<Map<String, dynamic>> models) async {
            saved = models.map((Map<String, dynamic> e) => Map<String, dynamic>.from(e)).toList();
          },
        ),
      ),
    ));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(0), '');
    await tester.enterText(find.byType(TextField).at(1), '');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(saved!.single['display_name'], '');
    expect(saved!.single.containsKey('context_window'), isFalse, reason: '空 = 继承默认，字段移除');
    expect(saved!.single['max_output'], 8192, reason: '没动的字段保持原值');
  });

  testWidgets('非法容量输入：屏上文本保留，保存不会静默改值', (WidgetTester tester) async {
    List<Map<String, dynamic>>? saved;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (BuildContext ctx) => ModelCapabilitiesPage(
          pal: DshPalette.of(ctx),
          models: <Map<String, dynamic>>[_model()],
          onSave: (List<Map<String, dynamic>> models) async {
            saved = models.map((Map<String, dynamic> e) => Map<String, dynamic>.from(e)).toList();
          },
        ),
      ),
    ));
    await tester.pump();
    await tester.enterText(find.byType(TextField).at(1), 'not-a-number');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    final TextField ctxField = tester.widgetList<TextField>(find.byType(TextField)).elementAt(1);
    expect(ctxField.controller?.text, 'not-a-number', reason: '读不懂的文本留在屏上');
    expect(saved!.single['context_window'], 128000, reason: '读不懂时保留原值');
  });
}
