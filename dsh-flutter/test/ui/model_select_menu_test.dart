/// 模型菜单的三个原版行为：**搜索**、**无匹配提示**、**失败重试条**、**badge**。
///
/// 每条都对照原版 `dsh-client-ui-model-selection/src/client/ModelSelect.tsx`：
///   * 搜索框只在 >4 条时出现（:115 `showSearch = choices.length > 4`）；
///   * 有查询才出现清除按钮，aria-label = `search.clear`「清除搜索」（:32）；
///   * 过滤走 `rankByName`（:116-118）：大小写不敏感的有序子序列；
///   * 无匹配 = `search.empty`「没有匹配的模型。」（:33），
///     目录空 = `empty.models`「暂无可用模型」（:34）（:613-615 三态）；
///   * 加载失败 = `error.action`「模型操作失败：{message}」+ `retry`「重试」（:550-554）；
///   * badge 由 `renderModelLabel` 用 Tag 画（:408-425）。
///
/// 触屏字号 16 的 CSS 分支（`ModelSelect.module.css:231-235`）说明原版本就
/// 把搜索框当触屏控件，所以本条不是「桌面专属」。
library;

import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 造一个模型目录；[count] > 4 时搜索框才会出现（原版 :115）。
List<ModelOption> _catalog({
  required int count,
  String prefix = 'model',
  ModelBadge? badge,
}) {
  return <ModelOption>[
    for (int i = 0; i < count; i++)
      ModelOption(
        id: '$prefix-$i',
        name: '$prefix-$i',
        provider: 'deepseek-official',
        providerName: 'DeepSeek',
        badge: i == 0 ? badge : null,
      ),
  ];
}

Widget _host({
  required List<ModelOption> models,
  String? selected,
  String? failureText,
  List<String> groupFailures = const <String>[],
  VoidCallback? onRetry,
  ValueChanged<ModelOption>? onChanged,
  double width = 420,
}) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: ComposerControls(
                pal: pal,
                models: models,
                selectedModel: selected,
                canSend: true,
                sending: false,
                modelCompact: false,
                reasoning: 'none',
                reasoningChoices: const <String>['none'],
                running: false,
                modelsFailure: failureText,
                groupFailures: groupFailures,
                onReloadModels: onRetry,
                onSelectModel: onChanged,
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// 打开模型菜单：点触发器的数据图标。
Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(
    find.byWidgetPredicate(
      (Widget w) => w is DshIcon && w.path == DshIcons.dataIcon,
    ).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  group('搜索框只在 >4 条时出现（ModelSelect.tsx:115）', () {
    testWidgets('4 条及以下：没有搜索框', (WidgetTester tester) async {
      await tester.pumpWidget(_host(models: _catalog(count: 4)));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      expect(find.text('搜索模型…'), findsNothing);
    });

    testWidgets('5 条：出现搜索框，占位文案逐字照原版',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(models: _catalog(count: 5)));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      expect(find.text('搜索模型…'), findsOneWidget);
    });
  });

  group('搜索过滤 = rankByName（有序子序列、大小写不敏感）', () {
    testWidgets('输入前缀缩小列表；清除按钮恢复整个列表',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(models: _catalog(count: 6)));
      await tester.pumpAndSettle();
      await _openMenu(tester);

      final Finder field = find.byType(TextField);
      expect(field, findsOneWidget);
      await tester.enterText(field, 'model-5');
      await tester.pumpAndSettle();

      // 只剩 model-5（原版按名字筛出候选再选）。
      expect(find.text('model-5'), findsWidgets);
      expect(find.text('model-1'), findsNothing);

      // 有查询才出现清除按钮，aria-label 是 search.clear「清除搜索」（:32）。
      expect(
        find.bySemanticsLabel('清除搜索'),
        findsOneWidget,
        reason: '查询非空时必须有清除按钮（ModelSelect.tsx:532-545）',
      );

      await tester.tap(find.bySemanticsLabel('清除搜索'));
      await tester.pumpAndSettle();
      // 清空后整列回来（:538-541 的 changeQuery('')）。
      expect(find.text('model-1'), findsWidgets);
      expect(find.text('清除搜索').hitTestable(), findsNothing);
    });

    testWidgets('大小写不敏感 + 子序列命中', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        models: <ModelOption>[
          for (final String name in <String>[
            'DeepSeek-V4-Pro',
            'DeepSeek-V3',
            'gpt-4o',
            'claude-sonnet',
            'qwen-max',
          ])
            ModelOption(id: name, name: name),
        ],
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);

      await tester.enterText(find.byType(TextField), 'dv4');
      await tester.pumpAndSettle();
      // 'd' 'v' '4' 是 'deepseek-v4-pro' 的有序子序列。
      expect(find.text('DeepSeek-V4-Pro'), findsOneWidget);
      expect(find.text('gpt-4o'), findsNothing);
    });
  });

  group('无匹配提示两句不可混用（ModelSelect.tsx:613-615）', () {
    testWidgets('目录有货但筛没了 -> 「没有匹配的模型。」',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(models: _catalog(count: 6)));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      await tester.enterText(find.byType(TextField), 'zzzz');
      await tester.pumpAndSettle();

      expect(find.text('没有匹配的模型。'), findsOneWidget);
      expect(find.text('暂无可用模型'), findsNothing);
    });

    testWidgets('目录本身是空 -> 「暂无可用模型」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        models: const <ModelOption>[],
        failureText: null,
      ));
      await tester.pumpAndSettle();
      // 目录空且没有失败信息时触发器不渲染（点开也没有内容可给）；
      // 这里直接构造菜单本体来验证空态文案。
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => ModelSelectMenu(
            pal: DshPalette.of(context),
            models: const <ModelOption>[],
            value: null,
            currentLabel: '',
            compact: false,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      expect(find.text('暂无可用模型'), findsOneWidget);
    });
  });

  group('逐分组失败条（ModelSelect.tsx:624-629）', () {
    testWidgets('分组失败自带一行一重试；目录整体可用时列表照常', (WidgetTester tester) async {
      int retries = 0;
      await tester.pumpWidget(_host(
        models: _catalog(count: 2),
        groupFailures: <String>[
          modelGroupLoadFailureText(name: 'Broken', message: 'boom'),
          modelGroupLoadFailureText(name: 'DeepSeek 账号', message: 'no models'),
        ],
        onRetry: () => retries++,
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      expect(find.text('Broken 加载失败：boom'), findsOneWidget);
      expect(find.text('DeepSeek 账号 加载失败：no models'), findsOneWidget);
      // 每条失败行都带自己的「重试」（原版 :627 在 map 里每行一个按钮）。
      expect(find.text('重试'), findsNWidgets(2));
      await tester.tap(find.text('重试').first);
      await tester.pumpAndSettle();
      expect(retries, 1);
    });

    testWidgets('只有分组失败、模型为空时触发器仍在', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        models: const <ModelOption>[],
        groupFailures: <String>[
          modelGroupLoadFailureText(name: 'p', message: 'x'),
        ],
      ));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (Widget w) => w is DshIcon && w.path == DshIcons.dataIcon,
        ),
        findsWidgets,
        reason: '有分组失败时不能整块消失（原版只在 records 为空且不是 error 时不挂）',
      );
    });
  });

  group('目录加载失败的重试条（ModelSelect.tsx:550-561）', () {
    testWidgets('目录为空但加载失败：触发器还在，菜单给出「模型操作失败」+「重试」',
        (WidgetTester tester) async {
      int retries = 0;
      await tester.pumpWidget(_host(
        models: const <ModelOption>[],
        failureText: modelOperationFailureText('session/modelCatalog 不可用'),
        onRetry: () => retries++,
      ));
      await tester.pumpAndSettle();

      // 缺陷修复点：以前 models.isEmpty 时整块消失，坏了也不知道，也没有重试。
      await _openMenu(tester);
      expect(
        find.text('模型操作失败：session/modelCatalog 不可用'),
        findsOneWidget,
        reason: '整次加载失败要说 error.action（locales.ts:27）',
      );
      expect(find.text('重试'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(retries, 1, reason: '「重试」必须真的重跑一次目录加载');
    });

    testWidgets('目录为空且没有失败：触发器仍是原来的「整块消失」',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(models: const <ModelOption>[]));
      await tester.pumpAndSettle();
      // 没有失败信息时 chip 不渲染（与改造前一致，避免画一个点不动的东西）。
      expect(
        find.byWidgetPredicate(
          (Widget w) => w is DshIcon && w.path == DshIcons.dataIcon,
        ),
        findsNothing,
      );
    });

    testWidgets('错误带文案工厂逐字照原版两条', (WidgetTester tester) async {
      expect(modelOperationFailureText('boom'), '模型操作失败：boom');
      expect(
        modelGroupLoadFailureText(name: 'OpenAI', message: 'boom'),
        'OpenAI 加载失败：boom',
      );
      expect(modelRetryLabel, '重试');
      expect(modelTriggerFallbackLabel, '请选择模型');
      expect(modelSearchPlaceholder, '搜索模型…');
      expect(modelSearchClearLabel, '清除搜索');
      expect(modelSearchEmptyLabel, '没有匹配的模型。');
      expect(modelCatalogEmptyLabel, '暂无可用模型');
    });
  });

  group('模型 badge（ModelSelect.tsx:408-425 的 renderModelLabel）', () {
    testWidgets('有 badge 的模型在菜单里画出 Tag 文案', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        models: _catalog(
          count: 3,
          badge: const ModelBadge(
            text: 'NEW',
            tone: 'success',
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      // badge 文案来自 client_metadata 的声明，原样显示，
      // 位置在名字之后（option placement，ModelSelect.tsx:420）。
      expect(find.text('NEW'), findsWidgets);
    });

    testWidgets('窄屏 + 长名字 + badge：触发器不溢出（Flexible 必须给到 badge 行）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        models: <ModelOption>[
          const ModelOption(
            id: 'deepseek-v4.1-flash-eco',
            name: 'deepseek-v4.1-flash-eco',
            provider: 'deepseek-official',
            providerName: 'DeepSeek',
            badge: ModelBadge(text: 'NEW', tone: 'success'),
          ),
        ],
        selected: 'deepseek-v4.1-flash-eco',
        width: 320,
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: '长名字 + badge 在 320 宽上不该有 RenderFlex/约束异常');
      // 320 宽放不下「名字 + badge」时控件行会退成纯图标态（原版
      // data-model-compact 的同一行为），那时文字不渲染是正确的；
      // 所以这里只在文字态下校验 badge 位置。
      final Finder tagText = find.text('NEW');
      final Finder nameText = find.text('deepseek-v4.1-flash-eco');
      if (tagText.evaluate().isEmpty) {
        expect(nameText, findsNothing,
            reason: '文字整体退成图标时不该只剩名字');
        return;
      }
      expect(nameText, findsOneWidget);
      expect(
        tester.getTopLeft(tagText).dx,
        lessThan(tester.getTopLeft(nameText).dx),
        reason: 'trigger 位的 badge 必须在名字前（ModelSelect.tsx:418）',
      );
    });

    testWidgets('没有 badge 的模型不画 Tag', (WidgetTester tester) async {
      await tester.pumpWidget(_host(models: _catalog(count: 3)));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      expect(find.text('NEW'), findsNothing);
    });

    testWidgets('本地化 badge 按当前语言取译文', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        models: _catalog(
          count: 3,
          badge: const ModelBadge(
            text: <String, String>{'en': 'New', 'zh': '新'},
            tone: 'info',
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      // 缺省语言 zh（内核 language.locale 默认 zh，endpoints.cc:313-317）；
      // 原版 resolveText 取的是 App 内语言，不是设备语言，
      // 所以这里由宿主传 badgeLocale（空串即 zh）。
      expect(find.text('新'), findsWidgets);
      expect(find.text('New'), findsNothing);
    });
  });

  // ---------------------------------------------------------------- 审计 #27
  group('审计 #27：手填模型 id 的临时 controller 在对话框关闭后释放', () {
    testWidgets('输入并切换：回调收到模型 id，对话框关闭且退出动画期间无异常', (
      WidgetTester tester,
    ) async {
      ModelOption? picked;
      await tester.pumpWidget(_host(
        models: _catalog(count: 2),
        onChanged: (ModelOption m) => picked = m,
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      await tester.tap(find.text('输入模型 id…'));
      await tester.pumpAndSettle();
      expect(find.text('输入模型 id'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, 'deepseek-v4.1-flash');
      await tester.pump();
      await tester.tap(find.text('切换'));
      await tester.pumpAndSettle();
      expect(find.text('输入模型 id'), findsNothing);
      expect(picked?.id, 'deepseek-v4.1-flash');
      expect(tester.takeException(), isNull,
          reason: 'controller.dispose() 在关闭动画期间不能触发 used-after-disposed');
    });

    testWidgets('取消：回调不触发，对话框关闭且无异常', (WidgetTester tester) async {
      int picks = 0;
      await tester.pumpWidget(_host(
        models: _catalog(count: 2),
        onChanged: (ModelOption _) => picks++,
      ));
      await tester.pumpAndSettle();
      await _openMenu(tester);
      await tester.tap(find.text('输入模型 id…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('输入模型 id'), findsNothing);
      expect(picks, 0);
      expect(tester.takeException(), isNull);
    });
  });
}
