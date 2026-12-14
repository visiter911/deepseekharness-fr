/// 系统提示变更行 / 上下文注入行的行为证据。
///
/// 原版依据（`@deepseek-ai/dsh-client-ui-chat/src/client/`）：
///   * `chat/SystemPromptRow.tsx:26-36` —— 展开态是组件本地 state，初始折叠；
///     整行可点（`expandOnRowClick`），标题在 update 时换成「系统提示词更新」；
///   * `chat/SystemPromptRow.tsx:38-40` —— 展开体是 `OpaqueBody`（模型面对的原文）；
///   * `chat/ContextInjectionRow.tsx:37-57` —— 全块为工具变更块时标题/图标/摘要整块改写；
///     单块时标题点名该工具且**不可展开**（`:79-80`），多块时标题「工具已更新」+
///     摘要「新增 N 个，移除 M 个」（`:43-48`）；
///   * `chat/ContextInjectionRow.tsx:78` —— `keepContentWhenOpen`：展开后折叠内容仍在；
///   * `chat/ContextBody.tsx:551-592` —— 声明的 form 读不懂时退回 opaque，
///     `notice` 才带折叠摘要；
///   * `conversation-nodes/event-projection.ts:47-76` —— source → form / producer 投影；
///   * `contract/system-prompt.ts:58-67` —— system/message → {text, update}。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/system_prompt_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 单测宿主：不打开主题以外的全局副作用，字号轴走 ChatMetricsScope 的 320 兜底。
Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(body: SizedBox(width: 360, child: child)),
    );

/// 展开体里的所有文本（标题也在其中，所以断言只找正文特有的串）。
String _texts(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .join('|');

Map<String, dynamic> _block(String type, [String? toolName]) => <String, dynamic>{
      'type': type,
      'toolName': ?toolName,
    };

void main() {
  group('SystemPromptRow', () {
    testWidgets('初始折叠；点整行展开出完整提示；再点折回', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        const SystemPromptRow(text: '你是 DSH。\n第二行。'),
      ));
      await tester.pump();

      // 标题恒在（SystemPromptRow.tsx:32 的 message.systemPrompt）。
      expect(find.text('系统提示词'), findsOneWidget);
      expect(_texts(tester), isNot(contains('你是 DSH。')), reason: '初始应当折叠');

      await tester.tap(find.text('系统提示词'));
      await tester.pump();
      expect(_texts(tester), contains('你是 DSH。'), reason: '整行可点展开（expandOnRowClick）');

      await tester.tap(find.text('系统提示词'));
      await tester.pump();
      expect(_texts(tester), isNot(contains('你是 DSH。')), reason: '再点应当折回');
    });

    testWidgets('update=true 时标题是「系统提示词更新」', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        const SystemPromptRow(text: '新提示', update: true),
      ));
      await tester.pump();
      expect(find.text('系统提示词更新'), findsOneWidget);
      expect(find.text('系统提示词'), findsNothing);
    });

    testWidgets('超长提示按 20000 字符截断并追加 json.truncated 文案', (WidgetTester tester) async {
      final String longText = '甲' * 20050;
      await tester.pumpWidget(_host(SystemPromptRow(text: longText)));
      await tester.pump();
      await tester.tap(find.text('系统提示词'));
      await tester.pump();
      // ContextBody.tsx:62-66：超限时 = 前 MAX_CHARS 个字符 + '\n' + 截断说明。
      expect(_texts(tester), contains('… 已截断，共 20050 字符'));
      expect(_texts(tester), contains('甲' * 10));
    });

    testWidgets('空文本不画任何正文（原版空 content 不产生节点）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const SystemPromptRow(text: '')));
      await tester.pump();
      await tester.tap(find.text('系统提示词'));
      await tester.pump();
      // 展开后只有标题这一条 Text，没有空 `<pre>`。
      expect(tester.widgetList<Text>(find.byType(Text)).length, 1);
    });
  });

  group('projectSystemPrompt（原版 contract/system-prompt.ts:58-67）', () {
    test('只拼 text 块，忽略其它块', () {
      final p = projectSystemPrompt(
        <String, dynamic>{
          'turn': 1,
          'step': 1,
          'message': <String, dynamic>{
            'id': 'system-1',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': '甲'},
              <String, dynamic>{'type': 'reasoning', 'text': '不算'},
              <String, dynamic>{'type': 'text', 'text': '乙'},
            ],
          },
        },
        hasEarlierPromptText: false,
      );
      expect(p.text, '甲乙');
      expect(p.update, isFalse);
    });

    test('此前已有非空提示时 update 为真（inspectSystemPrompt:65）', () {
      final p = projectSystemPrompt(
        <String, dynamic>{
          'message': <String, dynamic>{
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'text', 'text': '新'},
            ],
          },
        },
        hasEarlierPromptText: true,
      );
      expect(p.text, '新');
      expect(p.update, isTrue);
    });

    test('空 content / 缺 message 时文本为空且 update 恒假', () {
      final empty = projectSystemPrompt(
        <String, dynamic>{
          'message': <String, dynamic>{'content': <Map<String, dynamic>>[]},
        },
        hasEarlierPromptText: true,
      );
      expect(empty.text, isEmpty);
      expect(empty.update, isFalse, reason: '空文本不构成一次提示更新');

      final missing = projectSystemPrompt(<String, dynamic>{}, hasEarlierPromptText: true);
      expect(missing.text, isEmpty);
      expect(missing.update, isFalse);
    });
  });

  group('source 投影（event-projection.ts:47-76）', () {
    test('contextFormOf 只认六种已知 form', () {
      expect(contextFormOf(<String, dynamic>{'kind': 'a', 'form': 'instructions'}),
          ContextForm.instructions);
      expect(contextFormOf(<String, dynamic>{'kind': 'a', 'form': 'recall'}), ContextForm.recall);
      expect(contextFormOf(<String, dynamic>{'kind': 'a', 'form': 'future-form'}), isNull);
      expect(contextFormOf(<String, dynamic>{'kind': 'a'}), isNull);
      expect(contextFormOf(null), isNull);
    });

    test('contextProducerOf：recall / 指令路径 / 技能名 / 未知 kind / 无 source', () {
      final recall = contextProducerOf(<String, dynamic>{
        'kind': 'session-reference',
        'references': <Map<String, dynamic>>[
          <String, dynamic>{'label': '会话甲'},
          <String, dynamic>{'label': '会话乙'},
          <String, dynamic>{'label': '会话甲'},
        ],
      });
      expect(recall.role, ContextRole.recall);
      expect(recall.label, '会话甲, 会话乙', reason: '去重并按首次出现顺序用 ", " 连接');

      final instructions = contextProducerOf(<String, dynamic>{
        'kind': 'agent-instructions',
        'changes': <Map<String, dynamic>>[
          <String, dynamic>{'path': 'AGENTS.md', 'action': 'set'},
          <String, dynamic>{'path': 'README.md', 'action': 'set'},
        ],
      });
      expect(instructions.role, ContextRole.inject);
      expect(instructions.label, 'AGENTS.md, README.md');

      final skill = contextProducerOf(<String, dynamic>{
        'kind': 'skill-invocation',
        'name': 'office',
      });
      expect(skill.role, ContextRole.inject);
      expect(skill.label, 'office');

      final unknown = contextProducerOf(<String, dynamic>{'kind': 'runtime-context'});
      expect(unknown.role, ContextRole.inject);
      expect(unknown.label, 'runtime-context', reason: '未知 kind 按它自己的名字显示');

      final none = contextProducerOf(null);
      expect(none.label, isNull, reason: '没有可读 kind 时 label 为 null（连圆点都不画）');
    });
  });

  group('contextBody（ContextBody.tsx:551-592）', () {
    const List<Map<String, dynamic>> content = <Map<String, dynamic>>[
      <String, dynamic>{'type': 'text', 'text': '正文'},
    ];

    test('声明的 form 字段读不懂时退回 opaque（rendered=null）', () {
      final instructions = contextBody(
        ContextForm.instructions,
        content,
        <String, dynamic>{'kind': 'agent-instructions'},
      );
      expect(instructions.rendered, isNull, reason: '没有 changes 就不是可读的指令列表');

      final catalogBad = contextBody(
        ContextForm.catalog,
        content,
        <String, dynamic>{'kind': 'skill-catalog', 'entries': 'not-a-list'},
      );
      expect(catalogBad.rendered, isNull);
    });

    test('catalog 的空表是合法目录（不退回 opaque）', () {
      final catalog = contextBody(
        ContextForm.catalog,
        content,
        <String, dynamic>{'kind': 'skill-catalog', 'entries': <Map<String, dynamic>>[]},
      );
      expect(catalog.rendered, ContextForm.catalog);
      expect(catalog.summary, isNull);
    });

    test('只有 notice 带折叠摘要；notice 缺 summary 时退回 opaque', () {
      final notice = contextBody(
        ContextForm.notice,
        content,
        <String, dynamic>{'kind': 'notice', 'summary': '一句摘要'},
      );
      expect(notice.rendered, ContextForm.notice);
      expect(notice.summary, '一句摘要');

      final noticeNoSummary = contextBody(
        ContextForm.notice,
        content,
        <String, dynamic>{'kind': 'notice'},
      );
      expect(noticeNoSummary.rendered, isNull);
    });

    test('recall 任一条缺 retained/omitted 就整块退回 opaque', () {
      final ok = contextBody(
        ContextForm.recall,
        content,
        <String, dynamic>{
          'kind': 'session-reference',
          'references': <Map<String, dynamic>>[
            <String, dynamic>{
              'label': '甲',
              'retainedMessages': 3,
              'omittedMessages': 1,
              'truncated': false,
            },
          ],
        },
      );
      expect(ok.rendered, ContextForm.recall);

      final missingCount = contextBody(
        ContextForm.recall,
        content,
        <String, dynamic>{
          'kind': 'session-reference',
          'references': <Map<String, dynamic>>[
            <String, dynamic>{'label': '甲', 'retainedMessages': 3, 'truncated': false},
          ],
        },
      );
      expect(missingCount.rendered, isNull, reason: '完整性说不清的召回不是可读卡片');
    });

    test('form 为 null 一律 opaque', () {
      expect(contextBody(null, content, <String, dynamic>{'kind': 'x'}).rendered, isNull);
    });
  });

  group('ContextInjectionRow', () {
    testWidgets('单块 tool-addition：标题点名工具且不可展开', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ContextInjectionRow(
        content: <Map<String, dynamic>>[_block('tool-addition', 'web_search')],
        producer: contextProducerOf(null),
        form: null,
      )));
      await tester.pump();
      // ContextInjectionRow.tsx:57 的 message.toolAdded。
      expect(find.text('已添加工具：web_search'), findsOneWidget);

      await tester.tap(find.text('已添加工具：web_search'), warnIfMissed: false);
      await tester.pump();
      // `:79-80` single 时 expandable=false，正文永远不出现。
      expect(_texts(tester), isNot(contains('新增：web_search')));
    });

    testWidgets('多块工具变更：标题「工具已更新」+ 摘要「新增 2 个，移除 1 个」，展开看名单', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ContextInjectionRow(
        content: <Map<String, dynamic>>[
          _block('tool-addition', 'a'),
          _block('tool-addition', 'b'),
          _block('tool-removal', 'c'),
        ],
        producer: contextProducerOf(null),
        form: null,
      )));
      await tester.pump();
      expect(find.text('工具已更新'), findsOneWidget);
      expect(find.text('新增 2 个，移除 1 个'), findsOneWidget);

      await tester.tap(find.text('工具已更新'));
      await tester.pump();
      // `:87-88` 的 message.toolsAdded / toolsRemoved。
      expect(_texts(tester), contains('新增：a, b'));
      expect(_texts(tester), contains('移除：c'));
      // `:78` keepContentWhenOpen：展开后摘要仍在。
      expect(find.text('新增 2 个，移除 1 个'), findsOneWidget);
    });

    testWidgets('单块 tool-removal：标题「已移除工具：x」，摘要不画', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ContextInjectionRow(
        content: <Map<String, dynamic>>[_block('tool-removal', 'pwsh')],
        producer: contextProducerOf(null),
        form: null,
      )));
      await tester.pump();
      expect(find.text('已移除工具：pwsh'), findsOneWidget);
      expect(find.text('移除 1 个'), findsNothing);
    });

    testWidgets('普通注入：标题「上下文注入」+ 生产者名；整行可展开', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ContextInjectionRow(
        content: <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': '指令正文'},
        ],
        producer: contextProducerOf(<String, dynamic>{
          'kind': 'agent-instructions',
          'form': 'instructions',
          'changes': <Map<String, dynamic>>[
            <String, dynamic>{'path': 'AGENTS.md', 'action': 'set'},
          ],
        }),
        form: contextFormOf(<String, dynamic>{
          'kind': 'agent-instructions',
          'form': 'instructions',
        }),
        source: <String, dynamic>{
          'kind': 'agent-instructions',
          'form': 'instructions',
          'changes': <Map<String, dynamic>>[
            <String, dynamic>{'path': 'AGENTS.md', 'action': 'set'},
          ],
        },
      )));
      await tester.pump();
      expect(find.text('上下文注入'), findsOneWidget);
      expect(find.text('AGENTS.md'), findsOneWidget, reason: '折叠行要报出生产者名');

      await tester.tap(find.text('上下文注入'));
      await tester.pump();
      // 展开后：文件表（路径 + 动作词）与模型可见正文都在。
      expect(_texts(tester), contains('已新增'), reason: '非 baseline 的 set = 已新增');
      expect(_texts(tester), contains('指令正文'));
    });

    testWidgets('召回角色：标题「跨会话召回」', (WidgetTester tester) async {
      final source = <String, dynamic>{
        'kind': 'session-reference',
        'form': 'recall',
        'references': <Map<String, dynamic>>[
          <String, dynamic>{
            'label': '旧会话',
            'retainedMessages': 5,
            'omittedMessages': 2,
            'truncated': true,
          },
        ],
      };
      await tester.pumpWidget(_host(ContextInjectionRow(
        content: <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': '召回正文'},
        ],
        producer: contextProducerOf(source),
        form: contextFormOf(source),
        source: source,
      )));
      await tester.pump();
      expect(find.text('跨会话召回'), findsOneWidget);
      expect(find.text('旧会话'), findsOneWidget);

      await tester.tap(find.text('跨会话召回'));
      await tester.pump();
      expect(_texts(tester), contains('保留 5 条 · 省略 2 条'));
      expect(_texts(tester), contains('已截断'));
    });

    testWidgets('没有可读 kind 的 source：不画生产者名也不画圆点', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ContextInjectionRow(
        content: <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': '裸正文'},
        ],
        producer: contextProducerOf(null),
        form: null,
        source: null,
      )));
      await tester.pump();
      expect(find.text('上下文注入'), findsOneWidget);
      // 只有标题这一条 Text（无 .sep / 无生产者名）。
      expect(tester.widgetList<Text>(find.byType(Text)).length, 1);

      await tester.tap(find.text('上下文注入'));
      await tester.pump();
      expect(_texts(tester), contains('裸正文'));
    });
  });
}
