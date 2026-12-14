import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/model_catalog_editor.dart';
import 'package:dsh_flutter/ui/settings/model_protocols.dart';
import 'package:dsh_flutter/ui/settings/provider_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// W5 批次：模型目录（已自定义提示 / 恢复默认模型 / 行排序）与
/// 第三方模型提供商内置目录的行为测试。
void main() {
  group('moveModelRow（原版 useModelRows.ts:60-67 的 move）', () {
    test('下移一格把第 1 项挪到第 2 位，其余保持相对顺序', () {
      expect(moveModelRow(<String>['a', 'b', 'c'], 0, 1), <String>['b', 'a', 'c']);
    });

    test('上移一格', () {
      expect(moveModelRow(<String>['a', 'b', 'c'], 2, -1), <String>['a', 'c', 'b']);
    });

    test('首项上移 / 末项下移不动（返回同一实例）', () {
      final List<String> items = <String>['a', 'b', 'c'];
      expect(identical(moveModelRow(items, 0, -1), items), isTrue);
      expect(identical(moveModelRow(items, 2, 1), items), isTrue);
    });

    test('越界下标不动', () {
      final List<String> items = <String>['a'];
      expect(identical(moveModelRow(items, 5, 1), items), isTrue);
      expect(identical(moveModelRow(items, -1, 1), items), isTrue);
    });

    test('单元素列表上移下移都不动', () {
      final List<String> items = <String>['only'];
      expect(identical(moveModelRow(items, 0, 1), items), isTrue);
      expect(identical(moveModelRow(items, 0, -1), items), isTrue);
    });

    test('一次上移再下移回到原顺序', () {
      final List<String> a = <String>['x', 'y', 'z'];
      final List<String> b = moveModelRow(a, 1, -1);
      final List<String> c = moveModelRow(b, 0, 1);
      expect(c, <String>['x', 'y', 'z']);
    });
  });

  group('modelsCatalogOverridden', () {
    test('用户层存在 models 键即已自定义（空数组也算）', () {
      expect(modelsCatalogOverridden(<String, dynamic>{'models': <Object?>[]}), isTrue);
    });

    test('用户层没有 models 键 = 未自定义', () {
      expect(modelsCatalogOverridden(<String, dynamic>{'api_key': 'x'}), isFalse);
    });

    test('没有用户层 = 未自定义', () {
      expect(modelsCatalogOverridden(null), isFalse);
    });
  });

  group('目录文案与 addableCatalog（locales.ts:198-206）', () {
    test('四个关键文案逐字取自原版 zh 字典', () {
      expect(ModelCatalogCopy.title, '模型目录');
      expect(ModelCatalogCopy.inherited, '正在使用适配器默认模型');
      expect(ModelCatalogCopy.customized, '已自定义模型目录');
      expect(ModelCatalogCopy.resetModels, '恢复默认模型');
      expect(ModelCatalogCopy.reorderModel, '调整模型顺序');
      expect(ModelCatalogCopy.reorderModelHelp, '拖动排序，或使用上下方向键调整顺序。');
    });

    test('添加卡片的文案', () {
      expect(ProviderCatalogCopy.addCatalog, '第三方模型提供商');
      expect(ProviderCatalogCopy.addCustom, '自定义模型 API');
      expect(ProviderCatalogCopy.addCatalogHint, '从内置目录中选择 OpenAI、Anthropic、Kimi 等提供商，填入其 API 密钥即可使用。');
      expect(ProviderCatalogCopy.addCatalogExhausted, '目录中的提供商都已添加。');
      expect(ProviderCatalogCopy.provider, '提供商');
    });

    test('目录项的协议都在 kModelProtocols 里（不会写出内核不认的协议）', () {
      final Set<String> allowed = kModelProtocols.map((p) => p.id).toSet();
      for (final ProviderCatalog c in kProviderCatalog) {
        expect(allowed.contains(c.protocol), isTrue, reason: '${c.id} -> ${c.protocol}');
      }
    });

    test('已添加的目录项不再出现在可添加列表里', () {
      expect(addableCatalog(<String>[]).length, kProviderCatalog.length);
      expect(addableCatalog(<String>['openai']).any((c) => c.id == 'openai'), isFalse);
      expect(addableCatalog(kProviderCatalog.map((c) => c.id).toList()), isEmpty);
    });
  });

  group('resolveAddMode（原版 ModelsSection.tsx:386-391）', () {
    test('两种都能用时听用户的', () {
      expect(resolveAddMode(catalogOffered: true, customOffered: true, chosen: AddProviderMode.custom), AddProviderMode.custom);
      expect(resolveAddMode(catalogOffered: true, customOffered: true, chosen: AddProviderMode.catalog), AddProviderMode.catalog);
    });

    test('只剩自定义时强制 custom', () {
      expect(resolveAddMode(catalogOffered: false, customOffered: true, chosen: AddProviderMode.catalog), AddProviderMode.custom);
    });

    test('只剩目录时强制 catalog', () {
      expect(resolveAddMode(catalogOffered: true, customOffered: false, chosen: AddProviderMode.custom), AddProviderMode.catalog);
    });
  });

  group('widget', () {
    testWidgets('未自定义：显示「正在使用适配器默认模型」，不画「恢复默认模型」', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => ModelCatalogHeader(
            pal: DshPalette.of(ctx),
            overridden: false,
            onReset: () {},
          ),
        ),
      ));
      expect(find.text(ModelCatalogCopy.title), findsOneWidget);
      expect(find.text(ModelCatalogCopy.inherited), findsOneWidget);
      expect(find.text(ModelCatalogCopy.customized), findsNothing);
      expect(find.text(ModelCatalogCopy.resetModels), findsNothing);
    });

    testWidgets('已自定义：显示 meta 与恢复默认模型，点击触发回调', (WidgetTester tester) async {
      int taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => ModelCatalogHeader(
            pal: DshPalette.of(ctx),
            overridden: true,
            onReset: () => taps++,
          ),
        ),
      ));
      expect(find.text(ModelCatalogCopy.customized), findsOneWidget);
      await tester.tap(find.text(ModelCatalogCopy.resetModels));
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('禁用时点「恢复默认模型」不触发', (WidgetTester tester) async {
      int taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => ModelCatalogHeader(
            pal: DshPalette.of(ctx),
            overridden: true,
            enabled: false,
            onReset: () => taps++,
          ),
        ),
      ));
      await tester.tap(find.text(ModelCatalogCopy.resetModels));
      await tester.pump();
      expect(taps, 0);
    });

    testWidgets('行排序控件：首行的上移禁用、末行的下移禁用，可用方向回传正确的 offset', (WidgetTester tester) async {
      final List<int> moves = <int>[];
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ModelRowMoveControl(
                pal: DshPalette.of(ctx),
                position: 1,
                total: 3,
                onMove: moves.add,
              ),
              ModelRowMoveControl(
                pal: DshPalette.of(ctx),
                position: 3,
                total: 3,
                onMove: moves.add,
              ),
            ],
          ),
        ),
      ));
      await tester.tap(find.bySemanticsLabel('${ModelCatalogCopy.reorderModel} 1 上移'));
      await tester.pump();
      expect(moves, isEmpty, reason: '首行上移必须是禁用（原版 move(0,-1) 不动作）');

      await tester.tap(find.bySemanticsLabel('${ModelCatalogCopy.reorderModel} 1 下移'));
      await tester.pump();
      expect(moves, <int>[1]);

      await tester.tap(find.bySemanticsLabel('${ModelCatalogCopy.reorderModel} 3 下移'));
      await tester.pump();
      expect(moves, <int>[1], reason: '末行下移必须是禁用');

      await tester.tap(find.bySemanticsLabel('${ModelCatalogCopy.reorderModel} 3 上移'));
      await tester.pump();
      expect(moves, <int>[1, -1]);
    });

    testWidgets('目录下拉：标签与触发器各一处「提供商」；空表时只剩「都已添加」文案', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => SizedBox(
            width: 320,
            child: CatalogProviderSelect(
              pal: DshPalette.of(ctx),
              items: addableCatalog(<String>[]),
              selectedId: '',
              onSelect: (_) {},
            ),
          ),
        ),
      ));
      expect(find.text(ProviderCatalogCopy.provider), findsNWidgets(2));
    });

    testWidgets('目录下拉空表时显示「目录中的提供商都已添加。」', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => CatalogProviderSelect(
            pal: DshPalette.of(ctx),
            items: const <ProviderCatalog>[],
            selectedId: '',
            onSelect: (_) {},
          ),
        ),
      ));
      expect(find.text(ProviderCatalogCopy.addCatalogExhausted), findsOneWidget);
    });

    testWidgets('添加方式切换：选中段可点、未选段点后回传该模式', (WidgetTester tester) async {
      final List<AddProviderMode> changes = <AddProviderMode>[];
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => AddModeSwitch(
            pal: DshPalette.of(ctx),
            value: AddProviderMode.catalog,
            onChanged: changes.add,
          ),
        ),
      ));
      expect(find.text(ProviderCatalogCopy.addCatalog), findsOneWidget);
      expect(find.text(ProviderCatalogCopy.addCustom), findsOneWidget);
      await tester.tap(find.text(ProviderCatalogCopy.addCustom));
      await tester.pump();
      expect(changes.single, AddProviderMode.custom);
    });
  });
}
