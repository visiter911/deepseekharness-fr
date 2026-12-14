/// W7 条 3「模型徽标 badge」与条 4「目录/分组加载失败的重试条」的行为测试。
///
/// 期望值全部来自原版源码：
///   * 徽标解析与 tone 回落：`dsh-llm-deepseek/src/listing.ts:150-170`、
///     `dsh-llm/src/types.ts:354-366`；
///   * 徽标位置（trigger 在名字前、menu/option 在名字后）：`ModelSelect.tsx:416-421`；
///   * 文案 `error.action` / `warning.groupLoad` / `provider.account`：
///     `dsh-client-ui-model-selection/src/client/locales.ts:13,27,30`；
///   * 逐分组失败形状 `{id,name,message}` 与 `provider.account` 替换：
///     `dsh-api-session-controller/src/types.ts:127-132`、`ModelSelect.tsx:556-561`；
///   * 失败条尺寸 `padding 6px 7px`、`margin-bottom 3px`、圆角 md、11/16
///     与右侧 `font-weight 600` 的「重试」：`ModelSelect.module.css:140-169`。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:dsh_flutter/ui/model_badge_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 用主题里的 palette 包一层（不在测试里再造 DshPalette）。
Widget _withPal(Widget Function(DshPalette pal) build) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(body: SizedBox(width: 360, child: build(pal)));
      },
    ),
  );
}

void main() {
  group('ModelBadgeView（徽标胶囊）', () {
    testWidgets('字面串徽标原样显示', (tester) async {
      await tester.pumpWidget(_withPal(
        (DshPalette pal) => ModelBadgeView(
          badge: const ModelBadge(text: 'NEW', tone: 'info'),
        ),
      ));
      await tester.pump();
      expect(find.text('NEW'), findsOneWidget);
    });

    testWidgets('解析不出文案的徽标不画', (tester) async {
      await tester.pumpWidget(_withPal(
        (DshPalette pal) => ModelBadgeView(badge: const ModelBadge(text: '')),
      ));
      await tester.pump();
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('字典徽标按语言取，缺语言回落到 en', (tester) async {
      const ModelBadge badge = ModelBadge(
        text: <String, String>{'en': 'Beta', 'zh': '内测'},
      );
      await tester.pumpWidget(_withPal(
        (DshPalette pal) => ModelBadgeView(badge: badge, locale: 'zh'),
      ));
      await tester.pump();
      expect(find.text('内测'), findsOneWidget);

      await tester.pumpWidget(_withPal(
        (DshPalette pal) => ModelBadgeView(badge: badge, locale: 'fr'),
      ));
      await tester.pump();
      expect(find.text('Beta'), findsOneWidget);
    });
  });

  group('徽标位置（ModelSelect.tsx:418 / :420）', () {
    test('只有 trigger 位把徽标放在名字之前', () {
      expect(modelBadgePrecedesName(ModelLabelPlacement.trigger), isTrue);
      expect(modelBadgePrecedesName(ModelLabelPlacement.menu), isFalse);
      expect(modelBadgePrecedesName(ModelLabelPlacement.option), isFalse);
    });
  });

  group('modelBadgeOf（目录条目 -> 徽标）', () {
    test('条目带合法 badge 就解析出来', () {
      final ModelBadge? badge = modelBadgeOf(<String, dynamic>{
        'id': 'm',
        'badge': <String, dynamic>{'text': 'NEW', 'tone': 'success'},
      });
      expect(badge?.tone, 'success');
      expect(badge?.resolveText(), 'NEW');
    });

    test('没有 badge 键 -> null（无徽标不画）', () {
      expect(modelBadgeOf(<String, dynamic>{'id': 'm'}), isNull);
    });

    test('非法 badge（缺 en 的字典 / 非对象）-> null', () {
      expect(
        modelBadgeOf(<String, dynamic>{
          'badge': <String, dynamic>{
            'text': <String, dynamic>{'zh': '内测'},
          },
        }),
        isNull,
      );
      expect(modelBadgeOf(<String, dynamic>{'badge': 'NEW'}), isNull);
    });
  });

  group('ModelCatalogFailureLocale（字典逐字）', () {
    test('error.action 是「模型操作失败：{message}」', () {
      expect(ModelCatalogFailureLocale.action('boom'), '模型操作失败：boom');
    });

    test('warning.groupLoad 是「{name} 加载失败：{message}」', () {
      expect(
        ModelCatalogFailureLocale.groupLoad(name: 'DeepSeek', message: 'boom'),
        'DeepSeek 加载失败：boom');
    });

    test('provider.account 是「DeepSeek 账号」', () {
      expect(ModelGroupFailure.providerAccountName, 'DeepSeek 账号');
    });
  });

  group('ModelGroupFailure（逐分组失败）', () {
    test('deepseek-account 的显示名换成 provider.account', () {
      const ModelGroupFailure failure = ModelGroupFailure(
        id: 'deepseek-account',
        name: 'ignored',
        message: 'timeout',
      );
      expect(failure.displayName(), 'DeepSeek 账号');
      expect(failure.warningText(), 'DeepSeek 账号 加载失败：timeout');
    });

    test('其它 provider 用 catalog 给的名字', () {
      const ModelGroupFailure failure = ModelGroupFailure(
        id: 'openai',
        name: 'OpenAI',
        message: 'timeout',
      );
      expect(failure.displayName(), 'OpenAI');
      expect(failure.warningText(), 'OpenAI 加载失败：timeout');
    });

    test('线形解析：三个字段缺一不可', () {
      expect(
        ModelGroupFailure.fromJson(<String, dynamic>{
          'id': 'p',
          'name': 'P',
          'message': 'm',
        })?.id,
        'p',
      );
      expect(
        ModelGroupFailure.fromJson(<String, dynamic>{'name': 'P', 'message': 'm'}),
        isNull,
      );
      expect(
        ModelGroupFailure.fromJson(<String, dynamic>{
          'id': '',
          'name': 'P',
          'message': 'm',
        }),
        isNull,
      );
      expect(
        ModelGroupFailure.fromJson(<String, dynamic>{
          'id': 'p',
          'name': 1,
          'message': 'm',
        }),
        isNull,
      );
    });

    test('回包里没有 failures 键 -> 空表（本内核现状，不编数据）', () {
      expect(
        modelGroupFailuresOf(<String, dynamic>{'groups': <Object?>[]}),
        isEmpty);
      expect(modelGroupFailuresOf(null), isEmpty);
    });

    test('回包带 failures 时逐条解出，脏条目跳过', () {
      final List<ModelGroupFailure> got = modelGroupFailuresOf(<String, dynamic>{
        'failures': <Object?>[
          <String, dynamic>{'id': 'a', 'name': 'A', 'message': 'm1'},
          <String, dynamic>{'id': 'b'},
          <String, dynamic>{'id': 'c', 'name': 'C', 'message': 'm3'},
        ],
      });
      expect(got.map((ModelGroupFailure f) => f.id).toList(),
          <String>['a', 'c']);
    });
  });

  group('ModelFailureStrip 渲染', () {
    testWidgets('error 档：文案 + 右侧「重试」点得动', (tester) async {
      int retried = 0;
      await tester.pumpWidget(_withPal(
        (DshPalette pal) => ModelFailureStrip(
          pal: pal,
          text: ModelCatalogFailureLocale.action('boom'),
          onRetry: () => retried++,
        ),
      ));
      await tester.pump();
      expect(find.text('模型操作失败：boom'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      await tester.tap(find.text('重试'));
      expect(retried, 1);
    });

    testWidgets('没有 onRetry 就不画按钮', (tester) async {
      await tester.pumpWidget(_withPal(
        (DshPalette pal) => ModelFailureStrip(pal: pal, text: '只有文案'),
      ));
      await tester.pump();
      expect(find.text('只有文案'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    });

    testWidgets('warning 档与 error 档用不同底色', (tester) async {
      await tester.pumpWidget(_withPal(
        (DshPalette pal) => Column(
          children: <Widget>[
            ModelFailureStrip(pal: pal, text: 'a'),
            ModelFailureStrip(pal: pal, text: 'b', tone: ModelFailureTone.warning),
          ],
        ),
      ));
      await tester.pump();
      final DshPalette pal =
          DshPalette.of(tester.element(find.byType(ModelFailureStrip).first));
      final Container a = tester.widget<Container>(
        find.ancestor(of: find.text('a'), matching: find.byType(Container)).first,
      );
      final Container b = tester.widget<Container>(
        find.ancestor(of: find.text('b'), matching: find.byType(Container)).first,
      );
      expect((b.decoration as BoxDecoration).color, pal.modulePlatform);
      expect(
        (a.decoration as BoxDecoration).color,
        isNot(pal.modulePlatform),
        reason: 'error 档用危险底，不是平台模块底',
      );
      // 条的外观尺寸逐条对照 ModelSelect.module.css:140-153。
      expect(a.margin, const EdgeInsets.only(bottom: 3));
      expect(a.padding, const EdgeInsets.symmetric(horizontal: 7, vertical: 6));
      final BoxDecoration deco = a.decoration as BoxDecoration;
      expect(deco.borderRadius, BorderRadius.circular(DshRadius.md));
    });
  });
}
