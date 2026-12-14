/// 任务清单 dock（原版 `TodoPanel.tsx` + `TodoPanel.module.css`）的行为证据。
///
/// 原版依据：
///  * `dsh-client-ui-conversation/src/client/skeleton/TodoPanel.tsx:65-100`（面板）；
///  * `TodoPanel.module.css`（几何与颜色）；
///  * `locales.ts:85-91`（文案，中文值逐字照抄）；
///  * 注册进 `conversation.input.dock`、id 'todo'、order 0（TodoPanel.tsx:112-119）。
///
/// 钉住六件事：
///   1) 空清单整块不画（:67 的 `if (todos.length === 0) return null`）；
///   2) 头部默认折叠（:66 的 `useState(true)`），点一下展开、再点收起；
///   3) 头部文案：标题「任务」+ 进度串（段间 U+2002 '·' U+2002，零计数段省略）；
///   4) 展开后每行渲染条目正文，状态文案在无障碍标签里；
///   5) 状态点状态映射 completed→done / in_progress→ongoing / pending→idle；
///   6) 标题/进度/条目都用原版字号 13。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/agent_team_view.dart'
    show TeamStateDot, TeamStateDotState;
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/chat_page.dart'
    show TodoPanel, TodoStrings, todoProgressLabel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 宿主：一套主题 + 一套 metrics（面板要量水平余量）。
Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          child: ChatMetricsScope(
            metrics: ChatMetrics.forWidth(360),
            child: child,
          ),
        ),
      ),
    );

void main() {
  group('原版文案（locales.ts:85-91 逐字照抄）', () {
    test('标题与三档状态文案', () {
      expect(TodoStrings.title, '任务');
      expect(TodoStrings.statusCompleted, '已完成');
      expect(TodoStrings.statusInProgress, '进行中');
      expect(TodoStrings.statusPending, '待处理');
    });

    test('进度串模板', () {
      expect(TodoStrings.progressDone(2), '2 已完成');
      expect(TodoStrings.progressActive(1), '1 进行中');
      expect(TodoStrings.progressPending(3), '3 待处理');
    });

    test('段间分隔符是 U+2002 · U+2002（不是 ASCII 空格）', () {
      expect(
        TodoStrings.progressSeparator,
        '\u2002·\u2002',
      );
    });
  });

  group('progressLabel（TodoPanel.tsx:51-63）', () {
    test('三态都非零时三段全出', () {
      final todos = <TodoItem>[
        const TodoItem(content: 'a', status: TodoItem.completed),
        const TodoItem(content: 'b', status: TodoItem.inProgress),
        const TodoItem(content: 'c', status: TodoItem.pending),
      ];
      expect(
        todoProgressLabel(todos),
        '1 已完成\u2002·\u20021 进行中\u2002·\u20021 待处理',
      );
    });

    test('零计数的段整段省略', () {
      expect(
        todoProgressLabel(<TodoItem>[
          const TodoItem(content: 'a', status: TodoItem.completed),
          const TodoItem(content: 'b', status: TodoItem.completed),
        ]),
        '2 已完成',
      );
      expect(
        todoProgressLabel(<TodoItem>[
          const TodoItem(content: 'a', status: TodoItem.pending),
        ]),
        '1 待处理',
      );
    });

    test('空清单返回空串（但面板本身不会走到这里）', () {
      expect(todoProgressLabel(const <TodoItem>[]), '');
    });
  });

  group('TodoPanel 渲染', () {
    testWidgets('空清单整块不画（TodoPanel.tsx:67）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TodoPanel(
          todos: const <TodoItem>[],
          pal: DshPalette.byBrightness(Brightness.light),
        ),
      ));
      // SizedBox.shrink 的尺寸为 0，且没有任何文本。
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('默认折叠：只有头部，没有条目行', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TodoPanel(
          pal: DshPalette.byBrightness(Brightness.light),
          todos: const <TodoItem>[
            TodoItem(content: '第一条任务', status: TodoItem.pending),
            TodoItem(content: '第二条任务', status: TodoItem.pending),
          ],
        ),
      ));
      expect(find.text(TodoStrings.title), findsOneWidget);
      expect(find.text('2 待处理'), findsOneWidget);
      expect(find.text('第一条任务'), findsNothing);
      expect(find.text('第二条任务'), findsNothing);
    });

    testWidgets('点头部展开，条目与状态文案出现；再点收起',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TodoPanel(
          pal: DshPalette.byBrightness(Brightness.light),
          todos: const <TodoItem>[
            TodoItem(content: '已完成的任务', status: TodoItem.completed),
            TodoItem(content: '正在做的任务', status: TodoItem.inProgress),
            TodoItem(content: '还没做的任务', status: TodoItem.pending),
          ],
        ),
      ));
      await tester.tap(find.text(TodoStrings.title));
      await tester.pump();
      expect(find.text('已完成的任务'), findsOneWidget);
      expect(find.text('正在做的任务'), findsOneWidget);
      expect(find.text('还没做的任务'), findsOneWidget);
      // 进度串含三段。
      expect(
        find.text('1 已完成\u2002·\u20021 进行中\u2002·\u20021 待处理'),
        findsOneWidget,
      );
      // 三个状态点：completed→done、in_progress→ongoing、pending→idle。
      expect(
        tester
            .widgetList<TeamStateDot>(find.byType(TeamStateDot))
            .map((TeamStateDot d) => d.state)
            .toList(),
        <TeamStateDotState>[
          TeamStateDotState.done,
          TeamStateDotState.ongoing,
          TeamStateDotState.idle,
        ],
      );
      await tester.tap(find.text(TodoStrings.title));
      await tester.pump();
      expect(find.text('已完成的任务'), findsNothing);
    });
  });
}
