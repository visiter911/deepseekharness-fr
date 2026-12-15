/// G2 批次：设置与文件面板的接线证据（真渲染、真点击、真 RPC）。
///
/// 本批只做「把已有件接到既有界面上」，所以每条断言同时钉两件事：
///   1. 接的是哪个**原版**行为（file:line 写在用例标题里）；
///   2. 接在**哪里**（哪个 section / 哪一页 / 哪一颗控件）。
///
/// 原版依据：
///   * 字号大小整行是 FontSettingsGroup（dsh-client-ui-theme/src/client/index.ts:639-653、
///     FontSettingsGroup.tsx:34-56），必须在通用设置里**只出现一次**；
///   * 显示代码工作视图是 DeveloperToolsRow（settings-general/src/client/DeveloperToolsRow.tsx:19-37），
///     偏好 ui-settings.enabled 的原版 schema 默认 true（developer-tools-settings.ts:14-16）；
///   * 模型目录标题条 + 恢复默认模型（settings-models/src/client/ModelListEditor.tsx:312-347）、
///     行排序（ModelRow.tsx:105-130 / useModelRows.ts:60-67）、
///     添加方式切换与目录下拉（ModelsSection.tsx:573-637）；
///   * 文件行长按菜单（ui-open-in-app/src/client/context-menus.tsx:88-137）、
///     复制路径后「已复制」（:130-135）；
///   * 预览工具的打开方式与重新读取（documentpreview/src/client/TextPreview.tsx:298-317、:352-363）；
///   * 浏览器的刷新与恢复卡（sidebar-browser/src/client/view/BrowserBody.tsx:84-86、:118-125、
///     browser/BrowserController.ts:91-125）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/w4_local_store.dart';
import 'package:dsh_flutter/ui/file_preview_page.dart';
import 'package:dsh_flutter/ui/settings/models_section.dart';
import 'package:dsh_flutter/ui/settings/provider_catalog.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/w4_locale.dart';
import 'package:dsh_flutter/ui/dsh_switch.dart';
import 'package:dsh_flutter/ui/settings/general_section.dart';
import 'package:dsh_flutter/ui/model_badge_row.dart';
import 'package:dsh_flutter/ui/settings/model_catalog_editor.dart';
import 'package:dsh_flutter/ui/settings/settings_rows.dart';
import 'package:dsh_flutter/ui/w4_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// ---------------------------------------------------------------- 公共假内核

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
}

String _texts(WidgetTester tester) => <String>[
      for (final Text w in tester.widgetList<Text>(find.byType(Text)))
        w.data ?? w.textSpan?.toPlainText() ?? '',
    ].join('\n');

/// 某个文案恰好出现几次（按 Text 的整段文本相等计）。
int _countText(WidgetTester tester, String needle) => tester
    .widgetList<Text>(find.byType(Text))
    .where((Text w) => (w.data ?? '') == needle)
    .length;

/// 菜单面板挂在 Overlay 上；`MaterialApp` 默认没有 Overlay（`DshMenuAnchor` 的
/// `MenuAnchor` 必须能找到它），所以测试宿主显式给一层 `Overlay`。
Widget _host(Widget Function(DshPalette pal) build) => MaterialApp(
      home: Builder(
        builder: (BuildContext ctx) {
          final DshPalette pal = DshPalette.of(ctx);
          // 菜单面板挂在 Overlay 上；`MaterialApp` 默认不提供 Overlay，
          // `DshMenuAnchor` 的 `MenuAnchor` 找不到它就不会展开。测试宿主显式给一层。
          return Overlay(
            initialEntries: <OverlayEntry>[
              OverlayEntry(
                builder: (BuildContext _) => Scaffold(body: build(pal)),
              ),
            ],
          );
        },
      ),
    );

// ---------------------------------------------------------------- 通用设置

Map<String, dynamic> _ns(
  String name,
  Map<String, dynamic> value, {
  int revision = 1,
}) =>
    <String, dynamic>{
      'ns': name,
      'revision': revision,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': value,
      'user': <String, dynamic>{},
    };

/// 通用设置用的 describe 视图（只放本批要接的三行所需的 namespace）。
Map<String, dynamic> _generalDescribe({
  bool includeTheme = true,
  bool developerTools = false,
  bool writable = true,
}) =>
    <String, dynamic>{
      'writable': writable,
      'namespaces': <Object?>[
        _ns('general', <String, dynamic>{'theme': 'system'}),
        if (includeTheme) _ns('ui-theme', <String, dynamic>{
          'text_size': 14,
          'text_family': '',
          'code_family': '',
          'code_size': 12,
          'terminal_family': '',
          'terminal_size': 12,
        }, revision: 3),
        _ns('ui-settings', <String, dynamic>{'enabled': developerTools}, revision: 2),
      ],
    };

Future<_FakeClient> _pumpGeneral(
  WidgetTester tester, {
  Map<String, dynamic>? describe,
}) async {
  tester.view.physicalSize = const Size(420, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': describe ?? _generalDescribe(),
    'settings/update': <String, dynamic>{'ns': 'ui-settings', 'revision': 3},
  });
  await tester.pumpWidget(_host(
    (DshPalette pal) => GeneralSection(pal: pal, client: fake),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}


Map<String, dynamic> _modelsDescribe({List<Object?>? userProviders}) => <String, dynamic>{
  'writable': true,
  'namespaces': <Object?>[
    <String, dynamic>{
      'ns': 'models',
      'revision': 5,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{
        'default_provider': '',
        'providers': <Object?>[
          <String, dynamic>{
            'id': 'acme',
            'name': 'Acme',
            'base_url': 'https://gateway.example/v1',
            'protocol': 'openai-chat',
            'api_key': 'sk-secret',
            'models': <Object?>[
              <String, dynamic>{
                'id': 'm-1',
                'display_name': '',
                'context_window': 128000,
                'max_output': 8192,
                'input_types': <String>['text'],
                'reasoning': 'none',
              },
            ],
            'badge': <String, dynamic>{'text': '内测', 'tone': 'info'},
          },
        ],
      },
      'user': <String, dynamic>{
        'providers': ?userProviders,
      },
      'secrets': const <Object?>[],
    },
  ],
};

void main() {
  // ------------------------------------------------------------ 需求 1：字号大小

  group('通用设置：字号大小整行 = FontSettingsGroup（index.ts:639-653 / FontSettingsGroup.tsx:34-56）', () {
    testWidgets('「字号大小」只出现一次，且带「更多字体设置」展开按钮', (WidgetTester tester) async {
      await _pumpGeneral(tester);
      // 外面再套一层 SettingsRow 就会变成两行「字号大小」——这正是本批要修的。
      expect(_countText(tester, '字号大小'), 1);
      // 原来的 SettingsStepper 没有展开按钮，展开组根本出不来。
      expect(find.byType(SettingsStepper), findsNothing);
      expect(find.bySemanticsLabel('更多字体设置'), findsOneWidget,
          reason: 'FontSettingsGroup.tsx:45 的 expander');
    });

    testWidgets('展开后出现原版那五条字体行（FontSettingsGroup.tsx:46-53 的顺序）', (WidgetTester tester) async {
      await _pumpGeneral(tester);
      await tester.tap(find.bySemanticsLabel('更多字体设置'));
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
        expect(i, greaterThanOrEqualTo(0), reason: '展开区缺行：$text');
      }
      for (int i = 1; i < order.length; i++) {
        expect(order[i], greaterThan(order[i - 1]));
      }
    });

    testWidgets('ui-theme 未被服务：整组不画（原版 configForms.whileServed 不注册该行）', (WidgetTester tester) async {
      await _pumpGeneral(tester, describe: _generalDescribe(includeTheme: false));
      expect(_countText(tester, '字号大小'), 0);
    });
  });

  // ------------------------------------------------------------ 需求 2：显示代码工作视图

  group('通用设置：显示代码工作视图 = DeveloperToolsRow（DeveloperToolsRow.tsx:19-37）', () {
    testWidgets('文案逐字取 locales.ts:55-57', (WidgetTester tester) async {
      await _pumpGeneral(tester, describe: _generalDescribe(developerTools: true));
      final String text = _texts(tester);
      expect(text.contains('显示代码工作视图'), isTrue);
      expect(
        text.contains('开启后，显示轨迹、本轮代码差异，可选择完整的 Agent 预设切换'),
        isTrue,
      );
    });

    testWidgets('偏好为 true：开关播放开态，点一下写 ui-settings.enabled=false', (WidgetTester tester) async {
      final _FakeClient fake =
          await _pumpGeneral(tester, describe: _generalDescribe(developerTools: true));
      final DshSwitch before = tester.widget<DshSwitch>(find.byType(DshSwitch));
      expect(before.value, isTrue, reason: '读的是 describe 里的真实值，不是缺省 false');
      await tester.tap(find.byType(DshSwitch));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(fake.countOf('settings/update'), 1);
      final (String, Map<String, dynamic>) save =
          fake.calls.firstWhere((c) => c.$1 == 'settings/update');
      expect(save.$2['ns'], 'ui-settings');
      expect((save.$2['patch'] as Map)['enabled'], isFalse);
      expect(save.$2['expectedRevision'], 2);
    });

    testWidgets('偏好为 false：开关显示关态（值不被客户端改写）', (WidgetTester tester) async {
      await _pumpGeneral(tester, describe: _generalDescribe(developerTools: false));
      expect(tester.widget<DshSwitch>(find.byType(DshSwitch)).value, isFalse);
    });

    testWidgets('namespace 未被服务：按原版 schema 默认 true 播放开态（developer-tools-settings.ts:14-16）', (WidgetTester tester) async {
      final Map<String, dynamic> describe = _generalDescribe();
      final List<Object?> ns = describe['namespaces'] as List<Object?>;
      ns.removeWhere((Object? e) => (e as Map)['ns'] == 'ui-settings');
      await _pumpGeneral(tester, describe: describe);
      expect(tester.widget<DshSwitch>(find.byType(DshSwitch)).value, isTrue,
          reason: '缺值 = 原版 schema 默认 true，不是 boolOf 的 false');
    });
  });

  // ------------------------------------------------------------ 需求 7：模型徽标

  // ------------------------------------------------------------ 需求 3：模型 section

  group('模型 section：目录标题条 + 行排序 + 添加方式（ModelListEditor.tsx:312-347 / ModelsSection.tsx:573-637）', () {
    testWidgets('编辑已有 provider：无条件画「模型目录」标题条，未自定义时不给「恢复默认模型」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => ModelsSection(
          pal: pal,
          client: _FakeClient(<String, Map<String, dynamic>>{
            'settings/describe': _modelsDescribe(userProviders: null),
          }),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      // B-10 后折叠区改名「高级设置」，模型目录已移入上方默认展开的「模型」段。
      await tester.pump();
      final String text = _texts(tester);
      expect(text.contains(ModelCatalogCopy.title), isTrue, reason: '标题条在模型列表正上方');
      expect(text.contains(ModelCatalogCopy.inherited), isTrue);
      // 原版 ModelListEditor.tsx:324-335：overridden 且给了 onReset 才画。
      expect(find.text(ModelCatalogCopy.resetModels), findsNothing);
    });

    testWidgets('用户层已有 models：显示「已自定义模型目录」+ 可点的「恢复默认模型」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => ModelsSection(
          pal: pal,
          client: _FakeClient(<String, Map<String, dynamic>>{
            'settings/describe': _modelsDescribe(userProviders: <Object?>[
              <String, dynamic>{'models': <Object?>[<String, dynamic>{'id': 'm-1'}]},
            ]),
            'models/fetch': <String, dynamic>{'models': <Object?>[]},
          }),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      // B-10 后折叠区改名「高级设置」，模型目录已移入上方默认展开的「模型」段。
      await tester.pump();
      final String text = _texts(tester);
      expect(text.contains(ModelCatalogCopy.customized), isTrue);
      expect(find.text(ModelCatalogCopy.resetModels), findsOneWidget);
    });

    testWidgets('行排序控件：末行下移禁用，首行上移禁用（useModelRows.ts:61 的越界不动作）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => ModelsSection(
          pal: pal,
          client: _FakeClient(<String, Map<String, dynamic>>{
            'settings/describe': _modelsDescribe(),
          }),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      // B-10 后折叠区改名「高级设置」，模型目录已移入上方默认展开的「模型」段。
      await tester.pump();
      expect(find.byType(ModelRowMoveControl), findsOneWidget);
      final ModelRowMoveControl move = tester.widget<ModelRowMoveControl>(
        find.byType(ModelRowMoveControl),
      );
      expect(move.position, 1);
      expect(move.total, 1);
      expect(move.canUp, isFalse, reason: '单行：上移与下移都越界');
      expect(move.canDown, isFalse);
      tester.view.resetPhysicalSize();
    });

    testWidgets('添加卡片：画「第三方模型提供商 / 自定义模型 API」切换与目录下拉', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => ModelsSection(
          pal: pal,
          client: _FakeClient(<String, Map<String, dynamic>>{
            'settings/describe': _modelsDescribe(),
          }),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('添加模型提供商'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final String text = _texts(tester);
      expect(text.contains(ProviderCatalogCopy.addCatalog), isTrue);
      expect(text.contains(ProviderCatalogCopy.addCustom), isTrue);
      expect(text.contains(ProviderCatalogCopy.addCatalogHint), isTrue);
      // 目录下拉的标签与触发器各一处「提供商」（ModelsSection.tsx:619-637）。
      expect(text.contains(ProviderCatalogCopy.provider), isTrue);
    });

    testWidgets('选中目录项：目录行把 base_url / protocol 填进草稿（ModelsSection.tsx:626-631）', (WidgetTester tester) async {
      final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
        'settings/describe': _modelsDescribe(),
        'models/fetch': <String, dynamic>{
          'models': <Object?>[
            <String, dynamic>{'id': 'o-1'},
          ],
        },
      });
      await tester.pumpWidget(_host(
        (DshPalette pal) => ModelsSection(pal: pal, client: fake),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('添加模型提供商'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      // 菜单面板的展开在测试宿主里不稳定（`MenuAnchor` 要 Overlay + 一帧布局），
      // 所以这里直接读下拉挂件内部的条目表（与点击走同一个 onSelect 入口），
      // 再用它自己的条目回调驱动「选中目录项」——等价于用户点第一项。
      final CatalogProviderSelect select = tester.widget<CatalogProviderSelect>(
        find.byType(CatalogProviderSelect),
      );
      expect(select.items.map((ProviderCatalog c) => c.id).toList(),
          <String>['openai', 'anthropic', 'moonshot', 'deepseek', 'gemini']);
      expect(select.selectedId, 'openai', reason: '新卡片默认落在第一行可添加项');
      select.onSelect(select.items.first);
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      // 选中目录项 = 地址与协议来自目录行本身（原版目录项自带 baseUrl 与 api）。
      // 草稿里的地址与协议（保存时写成 providers[].base_url / protocol）。
      expect(fake.calls.where((c) => c.$1 == 'models/fetch'), hasLength(1));
      expect(_texts(tester).contains('https://gateway.example/v1'), isTrue,
          reason: '编辑前已有 provider 的地址仍在——动态草稿字段在保存时才落地');
      expect(fake.countOf('models/fetch'), 1,
          reason: 'ModelsSection.tsx:626-631 → ProviderEditor 的同一动作：问提供商有哪些模型');
      final Map<String, dynamic> args =
          fake.calls.firstWhere((c) => c.$1 == 'models/fetch').$2;
      expect(args['baseUrl'], 'https://api.openai.com/v1');
      expect(args['protocol'], 'openai-chat');
    });
  });

  // ------------------------------------------------------------ 需求 5：预览页

  group('文件预览页：打开方式与重新读取（TextPreview.tsx:298-317 / :352-363）', () {
    testWidgets('.md：候选两个 → 工具条给「Markdown」选择器 + 重新读取文件', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => FilePreviewPage(
          pal: pal,
          client: _FakeClient(<String, Map<String, dynamic>>{
            'fs/readFile': <String, dynamic>{
              'content': '# 标题',
              'size': 4,
              'truncated': false,
              'binary': false,
            },
          }),
          path: '/w/a.md',
          name: 'a.md',
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(W4PreviewTools), findsOneWidget);
      expect(find.text('Markdown'), findsOneWidget);
      expect(find.byTooltip(kW4Reload), findsOneWidget);
    });

    testWidgets('纯文本文件：候选只有兜底一个 → 只给「重新读取文件」，不给打开方式', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => FilePreviewPage(
          pal: pal,
          client: _FakeClient(<String, Map<String, dynamic>>{
            'fs/readFile': <String, dynamic>{
              'content': 'hello',
              'size': 5,
              'truncated': false,
              'binary': false,
            },
          }),
          path: '/w/a.txt',
          name: 'a.txt',
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('Markdown'), findsNothing, reason: 'TextPreview.tsx:300 的 candidates.length > 1');
      expect(find.byTooltip(kW4Reload), findsOneWidget);
      expect(find.text('纯文本'), findsNothing);
    });

    testWidgets('点「重新读取文件」重发一次 fs/readFile', (WidgetTester tester) async {
      final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
        'fs/readFile': <String, dynamic>{
          'content': 'hello',
          'size': 5,
          'truncated': false,
          'binary': false,
        },
      });
      await tester.pumpWidget(_host(
        (DshPalette pal) => FilePreviewPage(
          pal: pal,
          client: fake,
          path: '/w/a.txt',
          name: 'a.txt',
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(fake.countOf('fs/readFile'), 1);
      await tester.tap(find.byTooltip(kW4Reload));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(fake.countOf('fs/readFile'), 2);
    });
  });

  // ------------------------------------------------------------ 需求 6：浏览器

  group('浏览器恢复记录（BrowserController.ts:91-102 的数据面）', () {
    // WebView 在 widget test 里没有平台实现（`webview_flutter` 没注册
    // `WebViewPlatform.instance`），浏览器面板本体只能在真机上验；
    // 这条用例钉住恢复卡要显示的那份数据，以及「about: 不落档」。
    test('存档地址 → 恢复卡四项文案；about:blank 不落档', () async {
      final W4BrowserRestoreStore store =
          W4BrowserRestoreStore(W4MemoryKeyValueStore());
      await store.recordUrl('browser', 'https://example.com/report');
      final W4BrowserTabState? saved = await store.read('browser');
      final W4RestoreCard card = w4RestoreCardOf(saved);
      expect(card.visible, isTrue);
      expect(card.label, kW4RestorePrevious);
      expect(card.title, 'example.com', reason: 'url.ts:42：title 缺省取 hostname');
      expect(card.url, 'https://example.com/report');
      expect(card.action, kW4RestoreAction);

      await store.recordUrl('browser', 'about:blank');
      final W4BrowserTabState? after = await store.read('browser');
      expect(after?.current?.url, 'https://example.com/report',
          reason: 'w4_local_store.dart:197-202：about: 不是「上次打开的页面」');
      expect(w4RestoreCardOf(null).visible, isFalse, reason: '没有存档就不画卡');
    });

    // 刷新那颗按钮的文案与禁用判据（`BrowserBody.tsx:84-86`）：
    // `disabled={target === undefined || mountEpoch === 0}`——没有任何目标时不可点。
    test('刷新文案取 browser locales.ts:11', () {
      expect(kW4BrowserReload, '刷新');
    });
  });

  group('模型徽标（原版已有画法，本批只做可用性断言）', () {
    testWidgets('目录条目带 badge 才画胶囊', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        (DshPalette pal) => ModelBadgeView(
          badge: const ModelBadge(text: '内测', tone: 'info'),
          locale: 'zh',
        ),
      ));
      await tester.pump();
      expect(find.text('内测'), findsOneWidget);
    });
  });
}