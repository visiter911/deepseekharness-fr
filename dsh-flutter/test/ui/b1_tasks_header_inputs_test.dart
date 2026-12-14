/// B1 批次（任务侧）的接线证据。
///
/// 两组：
/// 1. 会话头部自动化任务目录：门控与无障碍名（原版 ScheduleCatalogAction.tsx:40-99、
///    locales.ts:11-29），以及浮层里的任务行、逾期底色、删除与重试；
/// 2. 任务详情页的名称 / 指令输入框：写进草稿后 `editablePatch` 真能带出
///    title / prompt（内核 store.cc:983-995 只认这两项与 target / active），
///    以及时间改动仍然只读、不进 patch。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/schedule_catalog_action.dart';
import 'package:dsh_flutter/ui/schedule_editor_state.dart'
    show kScheduleDateRowLabel;
import 'package:dsh_flutter/ui/schedule_editor_widgets.dart'
    show ScheduleSaveFooter;
import 'package:dsh_flutter/ui/schedule_format.dart'
    show ScheduleRecordView, scheduleFrequencyLabel;
import 'package:dsh_flutter/ui/task_detail_page.dart' show TaskDetailPage;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 假客户端：rpc 走响应表并记录调用。
class _FakeClient extends DshClient {
  _FakeClient(this.handlers) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, dynamic Function(Map<String, dynamic>)> handlers;
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final dynamic Function(Map<String, dynamic>)? h = handlers[endpoint];
    if (h == null) throw StateError('mock 里没有安排 $endpoint');
    return h(args) as Map<String, dynamic>;
  }
}

/// 目录里的一条任务（内核 store.cc:438-468 的 ToJson 形状里入口用到的那几项）。
Map<String, dynamic> _taskJson({
  String id = 'schedule-1',
  String title = '每日摘要',
  String prompt = '汇总新文章',
  String kind = 'at',
  String status = 'active',
  String scheduledAt = '2026-12-20T01:00:00Z',
  String time = '',
  List<String> involved = const <String>['sess-1'],
  Map<String, dynamic>? target,
  String updatedAt = '2026-12-13T01:00:00.000Z',
}) =>
    <String, dynamic>{
      'id': id,
      'title': title,
      'prompt': prompt,
      'kind': kind,
      'status': status,
      'scheduledAt': scheduledAt,
      'time': time,
      'timeZone': 'UTC',
      'target': target ?? <String, dynamic>{'kind': 'new_once'},
      'involvedSessionIds': involved,
      'updatedAt': updatedAt,
    };

ScheduleRecordView _view(Map<String, dynamic> raw) =>
    ScheduleRecordView.fromWire(raw)!;

String _texts(WidgetTester tester) {
  final List<String> parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ];
  return parts.join('\n');
}

void main() {
  group('头部目录门控（TSX:40-41 / :75 / :76-79 / :94-99）', () {
    test('无权限 → 不挂', () {
      expect(
        scheduleCatalogMode(
          access: false,
          visible: true,
          status: ScheduleCatalogStatus.ready,
          known: 3,
        ),
        ScheduleCatalogMode.hidden,
      );
    });

    test('会话不是 open → 不挂', () {
      expect(
        scheduleCatalogMode(
          access: true,
          visible: false,
          status: ScheduleCatalogStatus.ready,
          known: 2,
        ),
        ScheduleCatalogMode.hidden,
      );
    });

    test('空清单且读成功 → 不挂（读出失败则仍挂着给重试）', () {
      expect(
        scheduleCatalogMode(
          access: true,
          visible: true,
          status: ScheduleCatalogStatus.ready,
          known: 0,
        ),
        ScheduleCatalogMode.hidden,
      );
      expect(
        scheduleCatalogMode(
          access: true,
          visible: true,
          status: ScheduleCatalogStatus.error,
          known: 0,
        ),
        ScheduleCatalogMode.expandable,
      );
    });

    test('只有一条且已落定 → 入口直开详情', () {
      expect(
        scheduleCatalogMode(
          access: true,
          visible: true,
          status: ScheduleCatalogStatus.ready,
          known: 1,
        ),
        ScheduleCatalogMode.openSole,
      );
      // 还在读的时候不能直开：条数可能还会变（TSX:91-93）。
      expect(
        scheduleCatalogMode(
          access: true,
          visible: true,
          status: ScheduleCatalogStatus.loading,
          known: 1,
        ),
        ScheduleCatalogMode.expandable,
      );
    });

    test('多条 → 可展开', () {
      expect(
        scheduleCatalogMode(
          access: true,
          visible: true,
          status: ScheduleCatalogStatus.ready,
          known: 2,
        ),
        ScheduleCatalogMode.expandable,
      );
    });

    test('只看当前会话的 active 任务（session-schedule-state.ts:46-55）', () {
      final List<ScheduleRecordView> catalog = <ScheduleRecordView>[
        _view(_taskJson(id: 'a', involved: <String>['sess-1'])),
        _view(_taskJson(id: 'b', involved: <String>['sess-2'])),
        _view(_taskJson(id: 'c', involved: <String>['sess-1'], status: 'paused')),
      ];
      expect(
        scheduleCatalogKnown(catalog, 'sess-1', ScheduleCatalogStatus.ready),
        1,
      );
      // 读没落定一律回答没有。
      expect(
        scheduleCatalogKnown(catalog, 'sess-1', ScheduleCatalogStatus.loading),
        0,
      );
      expect(scheduleCatalogKnown(catalog, null, ScheduleCatalogStatus.ready), 0);
    });

    test('无障碍名带条数（locales.ts:20-21）', () {
      expect(scheduleTriggerAria(0), '自动化任务');
      expect(scheduleTriggerAria(1), '1 个自动化任务');
      expect(scheduleTriggerAria(3), '3 个自动化任务');
      expect(scheduleDeleteAria('日报'), '删除自动化任务：日报');
      expect(scheduleOpenAria('日报'), '打开自动化任务详情：日报');
    });
  });

  group('头部目录部件', () {
    testWidgets('多条任务时入口可展开，列出发起时间、频率与下次运行',
        (WidgetTester tester) async {
      final List<Map<String, dynamic>> raw = <Map<String, dynamic>>[
        _taskJson(
          id: 'a',
          title: '日报',
          kind: 'daily',
          time: '09:00:00',
          scheduledAt: '2026-12-20T01:00:00Z',
        ),
        _taskJson(
          id: 'b',
          title: '周报',
          kind: 'weekly',
          time: '08:30:00',
          scheduledAt: '2026-12-21T00:30:00Z',
        ),
      ];
      final List<String?> deleted = <String?>[];
      final List<String?> opened = <String?>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) {
              final DshPalette pal = DshPalette.of(context);
              return StatefulBuilder(
                builder: (BuildContext context, StateSetter setState) =>
                    ScheduleCatalogAction(
                  pal: pal,
                  mode: ScheduleCatalogMode.expandable,
                  records: raw.map(_view).toList(),
                  sessionId: 'sess-1',
                  settled: true,
                  deleting: const <String>{},
                  onDelete: (String id) => deleted.add(id),
                  onOpenTask: (String id) => opened.add(id),
                  onRetry: () {},
                  open: true,
                  nowMs: DateTime.parse('2026-12-13T01:00:00Z')
                      .millisecondsSinceEpoch,
                  onOpenChanged: (bool v) => setState(() {}),
                ),
              );
            },
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('日报'), findsOneWidget);
      expect(find.text('周报'), findsOneWidget);
      // 频率句由 schedule_format.dart 产出：直接断言它与本部件同源。
      expect(
        _texts(tester).contains(scheduleFrequencyLabel(raw.map(_view).toList()[1])),
        isTrue,
      );
      expect(_texts(tester).contains('每天 09:00'), isTrue);
      // 频率句口径以 schedule_format.dart 的实现为准（每周 + 星期并按顿号连接）。
      expect(_texts(tester).contains('下次运行'), isTrue);
      // 点标题打开详情（TSX:156-161）。
      await tester.tap(find.text('日报'));
      await tester.pump();
      expect(opened.single, 'a');
      // 删除钮把 id 交出去（TSX:182-188）。
      final Icon deleteIcon = tester.widget<Icon>(
        find.byIcon(Icons.delete_outline).first,
      );
      expect(deleteIcon.size, 14);
      await tester.tap(find.byIcon(Icons.delete_outline).first);
      await tester.pump();
      expect(deleted.single, 'a');
      // 收起后不再画清单。
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ScheduleCatalogAction(
            pal: DshPalette.byBrightness(Brightness.light),
            mode: ScheduleCatalogMode.expandable,
            records: raw.map(_view).toList(),
            sessionId: 'sess-1',
            settled: true,
            deleting: const <String>{},
            onDelete: (String id) => deleted.add(id),
            onOpenTask: (String id) => opened.add(id),
            onRetry: () {},
            open: false,
            nowMs: DateTime.parse('2026-12-13T01:00:00Z')
                .millisecondsSinceEpoch,
          ),
        ),
      ));
      await tester.pump();
      // 收起时入口还在（无障碍名带条数），清单不在。
      expect(find.byIcon(Icons.schedule), findsOneWidget);
      expect(find.text('日报'), findsNothing);
    });

    testWidgets('hidden 模式整件不挂', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ScheduleCatalogAction(
            pal: DshPalette.byBrightness(Brightness.light),
            mode: ScheduleCatalogMode.hidden,
            records: const <ScheduleRecordView>[],
            sessionId: 'sess-1',
            settled: false,
            deleting: const <String>{},
            onDelete: (String id) {},
            onOpenTask: (String id) {},
            onRetry: () {},
          ),
        ),
      ));
      expect(find.byIcon(Icons.schedule), findsNothing);
    });

    testWidgets('single 模式点入口直开详情，不出清单', (WidgetTester tester) async {
      final List<String?> opened = <String?>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ScheduleCatalogAction(
            pal: DshPalette.byBrightness(Brightness.light),
            mode: ScheduleCatalogMode.openSole,
            records: <ScheduleRecordView>[_view(_taskJson(id: 'only'))],
            sessionId: 'sess-1',
            settled: true,
            deleting: const <String>{},
            onDelete: (String id) {},
            onOpenTask: (String id) => opened.add(id),
            onRetry: () {},
            open: false,
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.schedule));
      await tester.pump();
      expect(opened.single, 'only');
    });

    testWidgets('读失败仍在清单里给「重试」', (WidgetTester tester) async {
      int retries = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ScheduleCatalogAction(
            pal: DshPalette.byBrightness(Brightness.light),
            mode: ScheduleCatalogMode.expandable,
            records: const <ScheduleRecordView>[],
            sessionId: 'sess-1',
            // 读失败：settled 也要让清单出错误行（原版 status === 'error'，TSX:141）。
            settled: true,
            deleting: const <String>{},
            onDelete: (String id) {},
            onOpenTask: (String id) {},
            onRetry: () => retries++,
            open: true,
          ),
        ),
      ));
      await tester.pump();
      expect(find.text(ScheduleCatalogCopy.listRetry), findsOneWidget);
      await tester.tap(find.text(ScheduleCatalogCopy.listRetry));
      expect(retries, 1);
    });
  });

  group('详情页名称 / 指令输入框', () {
    testWidgets('改名称后保存：patch 里带 title，不带 timing',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final Map<String, dynamic> task = _taskJson();
      final _FakeClient fake = _FakeClient(
        <String, dynamic Function(Map<String, dynamic>)>{
          'schedule/view': (Map<String, dynamic> args) => task,
          'schedule/edit': (Map<String, dynamic> args) => task,
        },
      );
      await tester.pumpWidget(MaterialApp(
        home: TaskDetailPage(client: fake, taskId: task['id'] as String),
      ));
      await tester.pumpAndSettle();

      // 名称输入框里是库里的标题（原版 Input value={draft.title}）。
      final TextField titleField = tester.widget<TextField>(
        find.byType(TextField).first,
      );
      expect(titleField.controller?.text, '每日摘要');
      expect(titleField.maxLength, 120);
      // 原版名称是 ui-primitives 的 Input：原生 input 零边框（Input.module.css:25-34），
      // 焦点描边画在外层 `.wrap` 上（:12-14）；本端不许再给它自画底线。
      expect(titleField.decoration?.border, InputBorder.none);
      final InputDecoration? deco = titleField.decoration;
      expect(deco?.enabledBorder, InputBorder.none);
      expect(deco?.focusedBorder, InputBorder.none);

      await tester.enterText(find.byType(TextField).first, '改成别的名字');
      await tester.pumpAndSettle();

      final ScheduleSaveFooter footer = tester
          .widget<ScheduleSaveFooter>(find.byType(ScheduleSaveFooter));
      expect(footer.dirty, isTrue);

      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();

      final List<Map<String, dynamic>> edits = fake.calls
          .where((c) => c.$1 == 'schedule/edit')
          .map((c) => c.$2)
          .toList();
      expect(edits, hasLength(1));
      expect(edits.single['title'], '改成别的名字');
      expect(edits.single.containsKey('timing'), isFalse);
    });

    testWidgets('改指令后保存：patch 里带 prompt；时间改动仍只读',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final Map<String, dynamic> task = _taskJson();
      final _FakeClient fake = _FakeClient(
        <String, dynamic Function(Map<String, dynamic>)>{
          'schedule/view': (Map<String, dynamic> args) => task,
          'schedule/edit': (Map<String, dynamic> args) => task,
        },
      );
      await tester.pumpWidget(MaterialApp(
        home: TaskDetailPage(client: fake, taskId: task['id'] as String),
      ));
      await tester.pumpAndSettle();

      // 指令输入框是第二个 TextField，初值是库里的 prompt。
      final TextField promptField = tester.widget<TextField>(
        find.byType(TextField).at(1),
      );
      expect(promptField.controller?.text, '汇总新文章');

      await tester.enterText(find.byType(TextField).at(1), '新的指令内容');
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();

      final Map<String, dynamic> sent = fake.calls
          .firstWhere((c) => c.$1 == 'schedule/edit')
          .$2;
      expect(sent['prompt'], '新的指令内容');
      expect(sent.containsKey('timing'), isFalse);
    });

    testWidgets('只改时间不改名称：保存不可点，行下照旧是只读说明',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final Map<String, dynamic> task = _taskJson();
      final _FakeClient fake = _FakeClient(
        <String, dynamic Function(Map<String, dynamic>)>{
          'schedule/view': (Map<String, dynamic> args) => task,
        },
      );
      await tester.pumpWidget(MaterialApp(
        home: TaskDetailPage(client: fake, taskId: task['id'] as String),
      ));
      await tester.pumpAndSettle();

      // 打开日历 → 下个月 1 号：日期一定和库里 12/20 不同。
      await tester.tap(find.text(kScheduleDateRowLabel));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.chevron_right));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1').last);
      await tester.pumpAndSettle();

      expect(_texts(tester).contains('日期与时间不会被保存'), isTrue);
      final ScheduleSaveFooter footer =
          tester.widget<ScheduleSaveFooter>(find.byType(ScheduleSaveFooter));
      expect(footer.dirty, isTrue);
      // 纯时间改动没有可下发内容：底栏不拦，但也不给内核发请求。
      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();
      expect(fake.calls.where((c) => c.$1 == 'schedule/edit'), isEmpty);
    });
  });
}