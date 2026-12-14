/// 批次 G1（聊天页接线）的行为证据。
///
/// 只测本次接线新增的「判据 + 渲染」，不重复已有组件自身的测试。原版依据：
///   * `dsh-client-ui-chat/src/client/chat/TurnTailNodeView.tsx:64-78` —— 轮末动作行
///     与用量入口（`usageAction`，`:74-76`：detailed 且 tokenUsage 存在才给）；
///   * `dsh-client-ui-chat/src/client/chat/MessageIconActions.tsx:85-87` ——
///     用量排在内建动作之后、时间戳之前（`.endInfo`）；
///   * `dsh-client-ui-chat/src/client/chat/UserContent.tsx:17-57` —— 气泡正文与附加块；
///   * `dsh-message-quotes/src/client/quote-text.ts:23-29` —— 已提交消息里的引用块；
///   * `dsh-client-ui-tool/src/client/tool/toolviews/web-row.tsx:51-54` —— web 卡分流；
///   * `dsh-client-ui-skill/src/client/user-text-rules.ts:17-36` —— 气泡技能 chip；
///   * `dsh-client-ui-chat/src/client/chat/ChatGroupSeat.tsx:93-130` —— 过程组组头文案；
///   * `dsh-client-ui-chat/src/client/chat/TurnProcessNodeView.tsx:14-33` —— 整轮控件。
library;

import 'package:dsh_flutter/dsh/chat_process_seat.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/process_groups.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/turn_process.dart';
import 'package:dsh_flutter/dsh/turn_usage.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:dsh_flutter/ui/message_actions.dart';
import 'package:dsh_flutter/ui/process_group_view.dart';
import 'package:dsh_flutter/ui/turn_process_view.dart';
import 'package:dsh_flutter/ui/step_process_row.dart' show StepActivity;
import 'package:dsh_flutter/ui/turn_usage_card.dart';
import 'package:dsh_flutter/ui/web_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
  theme: buildDshTheme(Brightness.light),
  home: Scaffold(body: SizedBox(width: 360, child: child)),
);

ChatRow _assistant(String text, {String id = 'a:1'}) => ChatRow(
  id: id,
  kind: ChatRowKind.assistant,
  text: text,
  turnId: 't1',
  timeMs: 1000,
);

ChatRow _user(String text, {String id = 'u:1'}) => ChatRow(
  id: id,
  kind: ChatRowKind.user,
  text: text,
  turnId: 't1',
  timeMs: 1000,
);

const TurnTokenUsage _usage = TurnTokenUsage(
  uncachedInputTokens: 1200,
  outputTokens: 340,
  totalTokens: 1540,
  cacheReadTokens: 800,
);

/// 树里是否有一个「代码族 + 500 权重」的片段（chip 的样式特征）。
bool _hasChipSpan(Object? span) {
  if (span is! TextSpan) return false;
  if (span.text == '/kb' && span.style?.fontWeight == FontWeight.w500) return true;
  return (span.children ?? const <InlineSpan>[]).any(_hasChipSpan);
}

void main() {
  group('轮末用量（TurnTailNodeView.tsx:74-76）', () {
    testWidgets('usage 为 null 时整块不画', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(ChatRowView(row: _assistant('回答'), isTurnTail: true)),
      );
      await tester.pump();
      expect(find.byType(TurnUsagePanel), findsNothing);
    });

    testWidgets('usage 存在时画用量入口', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          ChatRowView(
            row: _assistant('回答'),
            isTurnTail: true,
            turnUsage: _usage,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(TurnUsagePanel), findsOneWidget);
    });

    testWidgets('非轮末行不挂用量', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          ChatRowView(
            row: _assistant('回答'),
            isTurnTail: false,
            turnUsage: _usage,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(TurnUsagePanel), findsNothing);
    });
  });

  group('消息动作行的 .endInfo 座位（MessageIconActions.tsx:85-87）', () {
    testWidgets('用量排在复制之后、时间之前', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) => MessageActions(
              pal: DshPalette.of(context),
              text: 'x',
              timeMs: 1000,
              isAssistant: true,
              usageAction: const TurnUsagePanel(usage: _usage),
            ),
          ),
        ),
      );
      await tester.pump();
      final copy = tester.getRect(find.bySemanticsLabel('复制'));
      final usage = tester.getRect(find.byType(TurnUsagePanel));
      expect(usage.left, greaterThanOrEqualTo(copy.right - 0.01));
    });

    testWidgets('没有用量时只剩时间戳', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) => MessageActions(
              pal: DshPalette.of(context),
              text: 'x',
              timeMs: 1000,
              isAssistant: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(TurnUsagePanel), findsNothing);
      expect(find.byType(Text), findsWidgets);
    });
  });

  group('气泡正文分段（UserContent / quote-text）', () {
    testWidgets('引用行按块引用切段，引用段去掉 > 标记', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(ChatRowView(row: _user('> 原句\n\n回答在上面'))),
      );
      await tester.pump();
      // 引用段走 QuotePreview（去掉了 `> ` 记号），正文段仍是普通气泡文字。
      expect(find.text('原句'), findsOneWidget);
      expect(find.textContaining('回答在上面'), findsOneWidget);
    });

    testWidgets('技能名单为空时气泡保持纯文本', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ChatRowView(row: _user('/kb 看看'))));
      await tester.pump();
      expect(find.text('/kb 看看'), findsOneWidget);
    });

    testWidgets('名单非空时技能 token 切成 chip（语义名是原文）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          ChatRowView(row: _user('/kb 看看'), skillNames: const <String>['kb']),
        ),
      );
      await tester.pump();
      // chip 的 label 是 `/kb`（SkillReference.tsx:24），正文段的「看看」仍在。
      final Finder rich = find.byType(RichText);
      expect(rich, findsWidgets);
      // chip 片段带自己的字体（代码族 + 500 + businessPrimary），
      // 说明 `/kb` 不是被当成普通正文画的。
      final List<Object?> spans = <Object?>[
        for (final Element e in rich.evaluate()) (e.widget as RichText).text,
      ];
      expect(spans.any(_hasChipSpan), isTrue);
    });
  });

  group('工具卡分流（web-row.tsx:51-54 等）', () {
    testWidgets('web_search 的 meta 齐备时画 WebCard', (WidgetTester tester) async {
      final row = ChatRow(
        id: 'tc:1',
        kind: ChatRowKind.toolCall,
        toolName: 'web_search',
        toolArgs: '{"queries":["dsh"]}',
        toolMeta: <String, dynamic>{
          'truncated': false,
          'sources': <Object?>[
            <String, Object?>{'url': 'https://example.com', 'title': '示例'},
          ],
        },
        running: false,
        turnId: 't1',
      );
      await tester.pumpWidget(_host(ChatRowView(row: row)));
      await tester.pump();
      expect(find.byType(WebCard), findsOneWidget);
      expect(find.text('示例'), findsOneWidget);
    });

    testWidgets('meta 不齐时退回通用工具行', (WidgetTester tester) async {
      final row = ChatRow(
        id: 'tc:2',
        kind: ChatRowKind.toolCall,
        toolName: 'web_search',
        toolArgs: '{"queries":["dsh"]}',
        running: false,
        turnId: 't1',
      );
      await tester.pumpWidget(_host(ChatRowView(row: row)));
      await tester.pump();
      expect(find.byType(WebCard), findsNothing);
    });
  });

  group('过程组组头（ChatGroupSeat.tsx:93-130）', () {
    ProcessGroup buildGroup({required bool closed}) => ProcessGroup(
      key: '["process","x",null]',
      turn: 't1',
      members: const <String>['x'],
      summary: const ProcessActivitySummary(
        counts: <ProcessActivityCount>[
          ProcessActivityCount(StepActivity.thinking, 2),
        ],
      ),
      closed: closed,
    );

    testWidgets('未关闭时标题是「正在…」', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          ProcessGroupHeader(
            group: buildGroup(closed: false),
            open: false,
            onToggle: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('正在'), findsOneWidget);
    });

    testWidgets('已关闭时标题是完成摘要，不再是「正在…」', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(
          ProcessGroupHeader(
            group: buildGroup(closed: true),
            open: false,
            onToggle: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('正在'), findsNothing);
      expect(find.byType(Text), findsWidgets);
    });
  });

  group('整轮控件（TurnProcessNodeView.tsx:14-33）', () {
    testWidgets('轮未结束时整行不画（:18）', (WidgetTester tester) async {
      const info = TurnProcessInfo(startedAtMs: 1000);
      final seat = turnProcessSeat(
        memberCount: 2,
        info: info,
        policy: PresentationPolicy.forMode(TranscriptViewMode.detailed),
        storedOpen: null,
      );
      await tester.pumpWidget(
        _host(TurnProcessView(seat: seat, info: info, onToggle: () {})),
      );
      await tester.pump();
      expect(find.text('已完成'), findsNothing);
      expect(find.text('已停止'), findsNothing);
    });

    testWidgets('已停止轮次文案是「已停止」且不出时长（:20-25）', (WidgetTester tester) async {
      const info = TurnProcessInfo(
        startedAtMs: 1000,
        endedAtMs: 5400,
        endReasonKind: 'aborted',
      );
      final seat = turnProcessSeat(
        memberCount: 2,
        info: info,
        policy: PresentationPolicy.forMode(TranscriptViewMode.detailed),
        storedOpen: null,
      );
      await tester.pumpWidget(
        _host(TurnProcessView(seat: seat, info: info, onToggle: () {})),
      );
      await tester.pump();
      // 标签在本行，另有一个 0 号字的 aria-live 公告（TurnProcessNodeView.tsx:36）。
      expect(find.text('已停止'), findsNWidgets(2));
      expect(find.textContaining('用时'), findsNothing);
    });
  });
}
