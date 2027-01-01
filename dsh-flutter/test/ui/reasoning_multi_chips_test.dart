/// 1.9.44 模型能力页「推理等级」多选点亮的 widget 回归。
///
/// **为什么断言走「保存」而不是直接读传入的 models**：本页把 `widget.models`
/// **深拷贝**成自己的草稿 `_models`（model_capabilities_page.dart:85-87），改的是
/// 拷贝 —— 直接读调用方那份 map 永远是旧的（我第一版就这么写，4 条全红）。
/// 真正对外的出口是 `onSave(models)`：本页把草稿**拷贝**交出去。所以这里走
/// 「点 chip → 点保存 → 断言 onSave 收到的草稿」，顺带把任务约定 4（多选改动走
/// 页面已有的保存草稿机制）也一起验了。
library;
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/model_capabilities_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 保存回传捕手：每次点「保存」把 onSave 收到的草稿记下来。
class _SaveSpy {
  List<Map<String, dynamic>>? saved;

  Future<void> call(List<Map<String, dynamic>> models) async {
    saved = models;
  }
}

Widget _host(List<Map<String, dynamic>> models, _SaveSpy spy) {
  return MaterialApp(
    theme: buildDshTheme(Brightness.light),
    home: Builder(
      builder: (BuildContext ctx) => ModelCapabilitiesPage(
        pal: DshPalette.of(ctx),
        models: models,
        onSave: spy.call,
      ),
    ),
  );
}

/// 点 chip → 保存 → 返回草稿里该模型的 map。
Future<Map<String, dynamic>> _tapAndSave(
  WidgetTester tester,
  List<Map<String, dynamic>> models,
  _SaveSpy spy,
  List<String> tapLabels,
) async {
  for (final String label in tapLabels) {
    await tester.tap(find.text(label).first);
    await tester.pump();
  }
  await tester.tap(find.text('保存'));
  await tester.pumpAndSettle();
  expect(spy.saved, isNotNull, reason: '点保存后 onSave 应被调用');
  return spy.saved!.first;
}

void main() {
  testWidgets('多选点亮：点「高」再点「最高」，两档同时存在', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final List<Map<String, dynamic>> models = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'm1', 'reasoning': 'none', 'reasoning_levels': <Object?>[]},
    ];
    final _SaveSpy spy = _SaveSpy();
    await tester.pumpWidget(_host(models, spy));
    await tester.pump();

    final Map<String, dynamic> m =
        await _tapAndSave(tester, models, spy, <String>['高', '最高']);

    // 老数据 reasoning=none 推导出 {none}，再点 高 + 最高 = 三档并存。
    final List<dynamic> levels = m['reasoning_levels'] as List<dynamic>;
    expect(levels, contains('high'), reason: '点「高」应点亮 high');
    expect(levels, contains('max'), reason: '点「最高」应点亮 max');
    // 升序归一。
    final List<String> ordered = levels.cast<String>();
    for (int i = 1; i < ordered.length; i += 1) {
      expect(reasoningRankOf(ordered[i]), greaterThan(reasoningRankOf(ordered[i - 1])));
    }
    // 旧字段 = 选中集合里的最高档。
    expect(m['reasoning'], 'max');
  });

  testWidgets('再点一次同一档 -> 取消点亮', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final List<Map<String, dynamic>> models = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'm1', 'reasoning': 'high'},
    ];
    final _SaveSpy spy = _SaveSpy();
    await tester.pumpWidget(_host(models, spy));
    await tester.pump();

    // 老数据（reasoning=high）推导出的点亮集合是 none..high，『高』本来就亮。
    final Map<String, dynamic> m =
        await _tapAndSave(tester, models, spy, <String>['高']);

    final List<dynamic> levels = m['reasoning_levels'] as List<dynamic>;
    expect(levels, isNot(contains('high')), reason: '再点一次应取消该档');
    // 剩下最高档是 medium（none/minimal/low/medium 仍亮）。
    expect(m['reasoning'], 'medium');
  });

  testWidgets('全部取消 -> 落盘 [none]（只有无），reasoning=none', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final List<Map<String, dynamic>> models = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'm1',
        'reasoning': 'low',
        'reasoning_levels': <Object?>['low'],
      },
    ];
    final _SaveSpy spy = _SaveSpy();
    await tester.pumpWidget(_host(models, spy));
    await tester.pump();
    final Map<String, dynamic> m =
        await _tapAndSave(tester, models, spy, <String>['低']);
    // **全取消 = 「只有无」**（v1 复审 H3），写入 `['none']` 而非 `[]`：
    // 内核把 `[]` 当「未配置 → 旧语义（全档可选）」，而本页会把 `[]` 推导回
    // `['none']` —— 界面照样显示「无」点亮，与内核语义自相矛盾。
    expect(m['reasoning_levels'] as List<dynamic>, <String>['none']);
    expect(m['reasoning'], 'none');
  });

  testWidgets('全取消写入 [none] 后重新挂页：仍只点亮「无」（不回退成空/全档）',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final List<Map<String, dynamic>> models = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'm1',
        'reasoning': 'none',
        'reasoning_levels': <Object?>['none'],
      },
    ];
    final _SaveSpy spy = _SaveSpy();
    await tester.pumpWidget(_host(models, spy));
    await tester.pump();
    // 直接点「无」取消它：剩下的集合为空 -> 应回落成 ['none'] 而不是 []。
    final Map<String, dynamic> m =
        await _tapAndSave(tester, models, spy, <String>['无']);
    expect(m['reasoning_levels'] as List<dynamic>, <String>['none'],
        reason: '取消「无」后也必须停在 [none]，不能写空数组');
    expect(m['reasoning'], 'none');
  });

  testWidgets('七档 chip 都在页面上（含 最低/很高/最高）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(<Map<String, dynamic>>[
      <String, dynamic>{'id': 'm1'},
    ], _SaveSpy()));
    await tester.pump();
    for (final String label in <String>['无', '最低', '低', '中', '高', '很高', '最高']) {
      expect(find.text(label), findsWidgets, reason: '缺档位 chip：$label');
    }
    expect(kAllReasoningLevels.length, 7);
  });
}