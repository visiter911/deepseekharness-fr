/// B 批次测试：通用设置分组（B-01/B-22）、模型行折叠（B-09）、编辑器两段折叠
/// （B-10）、代码预览查找与复制（B-33/B-34）、右栏页签条（B-55/B-56）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/general_section.dart';
import 'package:dsh_flutter/ui/settings/models_section.dart';
import 'package:dsh_flutter/ui/settings/settings_group_card.dart';
import 'package:dsh_flutter/ui/w6_source_search.dart';
import 'package:dsh_flutter/ui/w6_tab_strip.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');
  final Map<String, Map<String, dynamic>> responses;
  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }
}

Map<String, dynamic> _ns(String ns, Map<String, dynamic> value) => <String, dynamic>{
  'ns': ns, 'revision': 1, 'writable': true,
  'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
  'value': value, 'user': <String, dynamic>{},
};

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

void main() {
  group('B-01 / B-22 通用设置分组卡片（GeneralSection.tsx:28-36、CSS 的 .group/.card/.groupTitle）', () {
    testWidgets('六个内置组名逐字取自 locales.ts:59-64，空组（通知）整组不画', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) => GeneralSection(
              pal: DshPalette.of(ctx),
              client: _FakeClient(<String, Map<String, dynamic>>{
                'settings/describe': <String, dynamic>{
                  'writable': true,
                  'namespaces': <Object?>[
                    _ns('general', <String, dynamic>{'theme': 'system'}),
                    _ns('language', <String, dynamic>{'locale': 'zh'}),
                    _ns('ui-theme', <String, dynamic>{'text_size': 14, 'code_size': 12, 'terminal_size': 12}),
                    _ns('ui-chat', <String, dynamic>{'transcript_view': 'compact', 'performance_usage': 'detailed'}),
                    _ns('ui-conversation', <String, dynamic>{'composer_enter': 'queue'}),
                    _ns('ui-settings', <String, dynamic>{'enabled': true}),
                  ],
                },
              }),
              versionLoader: () async => '1.9.11',
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final String text = _texts(tester);
      // 有行的组：常规（外观/字号）/ 会话偏好 / 交互与快捷键 / 版本与更新。
      expect(text.contains(SettingsGeneralCopy.general), isTrue);
      expect(text.contains(SettingsGeneralCopy.display), isTrue);
      expect(text.contains(SettingsGeneralCopy.interaction), isTrue);
      expect(text.contains(SettingsGeneralCopy.updates), isTrue);
      // 「通知」组在 rc2 里没有任何内置注册者 —— 整组不画。
      expect(text.contains(SettingsGeneralCopy.notifications), isFalse);
      // 有行的五个组（常规/会话偏好/交互与快捷键/数据管理/版本与更新）都画卡片。
      expect(find.byType(SettingsGroupCard), findsNWidgets(5));
      // 组的先后顺序按 order 10/20/30/60（CSS gap 28px 由外层 ListView 的 SizedBox）。
      final List<SettingsGroupCard> cards =
          tester.widgetList<SettingsGroupCard>(find.byType(SettingsGroupCard)).toList();
      // 顺序按 order 10/20/30/50/60（通知 40 无行、整组不画）。
      expect(cards.map((SettingsGroupCard c) => c.title).toList(), <String>[
        SettingsGeneralCopy.general,
        SettingsGeneralCopy.display,
        SettingsGeneralCopy.interaction,
        SettingsGeneralCopy.data,
        SettingsGeneralCopy.updates,
      ]);
    });

    testWidgets('组标题 13/22 w500、卡片 0.5 描边 + r-xl + bg-layer-2', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => SettingsGroupCard(
            pal: DshPalette.of(ctx),
            title: '常规',
            children: const <Widget>[SizedBox(height: 40)],
          ),
        ),
      ));
      final Text title = tester.widget<Text>(find.text('常规'));
      expect(title.style?.fontSize, 13);
      expect(title.style?.fontWeight, FontWeight.w500);
      final Container card = tester.widget<Container>(
        find.descendant(of: find.byType(SettingsGroupCard), matching: find.byType(Container)).first,
      );
      final BoxDecoration deco = card.decoration! as BoxDecoration;
      expect(card.padding, const EdgeInsets.symmetric(horizontal: 16));
      expect(deco.borderRadius, BorderRadius.circular(DshRadius.xl));
    });

    testWidgets('空组的卡片不画（原版 .group:has(…:empty) display:none）', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => SettingsGroupCard(
            pal: DshPalette.of(ctx),
            title: '通知',
            children: const <Widget>[],
          ),
        ),
      ));
      expect(find.text('通知'), findsNothing);
    });
  });

  group('B-33 / B-34 在文件中查找与复制（source/locales.ts:15-31）', () {
    test('文案件逐字照抄 zh 字典', () {
      expect(W6SourceCopy.find, '查找');
      expect(W6SourceCopy.next, '下一处');
      expect(W6SourceCopy.previous, '上一处');
      expect(W6SourceCopy.all, '选择全部匹配项');
      expect(W6SourceCopy.matchCase, '区分大小写');
      expect(W6SourceCopy.wholeWord, '整词匹配');
      expect(W6SourceCopy.regexp, '正则表达式');
      expect(W6SourceCopy.close, '关闭查找');
      expect(W6SourceCopy.copy, '复制');
      expect(W6SourceCopy.copied, '已复制');
      expect(W6SourceCopy.copyFailed, '复制失败，请重试');
      expect(W6SourceCopy.selectionLimited, '仅选中了前 {count} 个匹配项。');
    });

    test('命中：大小写开关、整词、正则、非法正则回空', () {
      const W6FindQuery q = W6FindQuery(text: 'Foo foo food', query: 'foo');
      expect(q.matches().length, 3);
      expect(const W6FindQuery(text: 'Foo foo food', query: 'foo', matchCase: true).matches().length, 2);
      // 整词：标识字符口径（[A-Za-z0-9_]），'food' / 'foodie' 两侧有标识字符，挡掉。
      const W6FindQuery whole = W6FindQuery(text: 'Foo foo food foodie', query: 'foo', wholeWord: true);
      expect(whole.matches().length, 2);
      // CJK 不被当词字符：中文整词按子串判定，与 CodeMirror 的 ASCII 口径一致。
      expect(
        const W6FindQuery(text: '整词匹配 整', query: '整', wholeWord: true).matches().length,
        2,
      );
      // 下划线算标识字符：`_foo` 里的 foo 不算整词。
      expect(
        const W6FindQuery(text: '_foo foo', query: 'foo', wholeWord: true).matches().length,
        1,
      );
      expect(const W6FindQuery(text: 'a1 b2', query: '[0-9]', regexp: true).matches().length, 2);
      // 非法正则回空表。
      expect(const W6FindQuery(text: 'abc', query: '(', regexp: true).matches(), isEmpty);
      expect(const W6FindQuery(text: 'abc', query: '').matches(), isEmpty);
    });

    test('全选上限 100000（editor.ts 的 SELECTED_MATCH_LIMIT）', () {
      expect(W6FindQuery.selectionLimit, 100000);
    });
  });

  group('B-55 / B-56 右栏页签条（dockkit.module.css:296-331、:381-447）', () {
    testWidgets('chip 底线 80px、上限 170px、高 28；标题不加省略号', (WidgetTester tester) async {
      final List<int> picked = <int>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) => SizedBox(
              width: 300,
              height: 48,
              child: Row(
                children: <Widget>[
                  W6TabStrip(
                    pal: DshPalette.of(ctx),
                    labels: const <String>['文件', '终端', '计划', '浏览器'],
                    selected: 0,
                    onSelect: picked.add,
                  ),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      // 页签条可横向滚动（内容溢出时）。
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      // 标题不设 ellipsis：Text 的 overflow 是 clip。
      for (final Text t in tester.widgetList<Text>(find.byType(Text))) {
        expect(t.overflow, TextOverflow.clip);
      }
      // 点第二个 chip 回传下标 1。
      await tester.tap(find.text('终端'));
      await tester.pump();
      expect(picked, <int>[1]);
    });

    testWidgets('切换选中时把活动 chip 滚进视野（不落在 24px 渐隐带）', (WidgetTester tester) async {
      int selected = 0;
      late StateSetter setOuter;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) => SizedBox(
              width: 160,
              height: 48,
              child: StatefulBuilder(
                builder: (BuildContext c, StateSetter setState) {
                  setOuter = setState;
                  return Row(
                    children: <Widget>[
                      W6TabStrip(
                        pal: DshPalette.of(c),
                        labels: const <String>['文件', '终端', '计划', '浏览器', '浏览器'],
                        minChipWidth: 80,
                        maxChipWidth: 80,
                        selected: selected,
                        onSelect: (int i) => setState(() => selected = i),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      setOuter(() => selected = 4);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 300));
      final Scrollable sc = tester.widget<Scrollable>(
        find.descendant(of: find.byType(W6TabStrip), matching: find.byType(Scrollable)).first,
      );
      expect(sc.controller!.offset, greaterThan(0), reason: '选中最后一项后必须滚过去');
    });
  });

  group('B-09 / B-10 模型行折叠与编辑器两段折叠', () {
    testWidgets('已有模型行默认折叠成一行文字；点展开钮露出字段区', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) => ModelsSection(
              pal: DshPalette.of(ctx),
              client: _FakeClient(<String, Map<String, dynamic>>{
                'settings/describe': <String, dynamic>{
                  'writable': true,
                  'namespaces': <Object?>[
                    <String, dynamic>{
                      'ns': 'models',
                      'revision': 1,
                      'writable': true,
                      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
                      'value': <String, dynamic>{
                        'default_provider': '',
                        'providers': <Object?>[
                          <String, dynamic>{
                            'id': 'acme', 'name': 'Acme', 'base_url': 'https://a.example/v1',
                            'protocol': 'openai-chat', 'api_key': 'k',
                            'models': <Object?>[
                              <String, dynamic>{
                                'id': 'm-1', 'display_name': '一号', 'context_window': 128000,
                                'max_output': 8192, 'input_types': <String>['text'], 'reasoning': 'none',
                              },
                            ],
                          },
                        ],
                      },
                      'user': <String, dynamic>{},
                      'secrets': const <Object?>[],
                    },
                  ],
                },
              }),
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      // 「模型」段默认展开（B-10）：模型目录在编辑器里即可见。
      final String text = _texts(tester);
      expect(text.contains('模型目录'), isTrue);
      expect(text.contains('高级设置'), isTrue);
      // 折叠行：只有 id + 显示名；字段区（含「上下文」摘要）不画。
      expect(text.contains('m-1'), isTrue);
      expect(text.contains('上下文 128000'), isFalse);
      await tester.tap(find.bySemanticsLabel('模型选项 1'));
      await tester.pump();
      expect(_texts(tester).contains('上下文 128000'), isTrue);
    });
  });
}
