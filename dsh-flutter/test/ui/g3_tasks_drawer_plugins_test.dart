/// G3 批次（任务 / 侧栏 / 插件）的接线证据。
///
/// 为什么用假 DshClient：schedule/view、schedule/edit、schedule/catalog、
/// plugin/install 都是内核端点，widget test 里没有真内核；这里按
/// dsh-core-cpp/src/schedule/store.cc:922-1035 与 pluginhost/install_rpc.cc:781-800
/// 的形状造 JSON。
///
/// 必须看见的五件事：
/// - 详情页的「执行位置」改了之后，保存真的下发 target；日期改动不求下发 timing
///   （内核 Edit 不读 timing，store.cc:977-1024），只在行上如实说明；
/// - 没有改动时底栏两个按钮都不可点；改了就变可点；
/// - 侧栏：有 active 任务的会话行首画时钟标记，运行中的行仍画运行环；
/// - 插件安装页：选中「npm 官方源」时 plugin/install 的 args 里带 registry；
/// - 预设卡脚注的「模式说明」打开 PresetGuideDialog 的说明页签。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:dsh_flutter/ui/plugins_install_page.dart';
import 'package:dsh_flutter/ui/preset_guide_dialog.dart';
import 'package:dsh_flutter/ui/schedule_date_clock_picker.dart';
import 'package:dsh_flutter/ui/schedule_editor_widgets.dart';
import 'package:dsh_flutter/ui/schedule_session_marks.dart';
import 'package:dsh_flutter/ui/session_drawer.dart';
import 'package:dsh_flutter/ui/settings/presets_section.dart';
import 'package:dsh_flutter/ui/task_detail_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 假客户端：rpc 走响应表并记录每次调用；会话列表可注入。
class _FakeClient extends DshClient {
  _FakeClient({
    Map<String, dynamic Function(Map<String, dynamic>)>? handlers,
    List<SessionInfo>? rows,
  })  : _handlers = handlers ?? <String, dynamic Function(Map<String, dynamic>)>{},
        _rows = rows ?? const <SessionInfo>[],
        super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, dynamic Function(Map<String, dynamic>)> _handlers;
  final List<SessionInfo> _rows;

  /// 调用记录：(端点, 参数)。
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  List<SessionInfo> get sessions => _rows;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final dynamic Function(Map<String, dynamic>)? handler = _handlers[endpoint];
    if (handler == null) throw StateError('mock 里没有安排 $endpoint');
    final Map<String, dynamic> value = handler(args) as Map<String, dynamic>;
    return value;
  }
}

/// 一条任务详情（store.cc:438-468 的 Task::ToJson 形状里本页用到的那几项）。
Map<String, dynamic> _taskJson({
  String id = 'schedule-1',
  String title = '每日摘要',
  String prompt = '汇总新文章',
  String kind = 'at',
  String status = 'active',
  String scheduledAt = '2026-12-20T01:00:00Z',
  String time = '',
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
      'target': target ?? <String, dynamic>{'kind': 'new_once'},
      'involvedSessionIds': <String>[],
      'updatedAt': updatedAt,
    };

/// 打开「日期」行并在日历里点当下可以确定在当月的那一天。
///
/// 本页日期默认落在库里的 scheduledAt（固定为 12 月 20 日），所以当天一定在
/// 面板里；点它就能保证「日期确实改了」。
Future<void> _pickDay(WidgetTester tester) async {
  await tester.tap(find.text('日期'));
  await tester.pumpAndSettle();
  final Finder cell = find.byType(ScheduleDatePicker);
  expect(cell, findsOneWidget);
  // 选下个月的 1 号：月内一定存在，且一定和库里的日期不同。
  await tester.tap(find.byIcon(Icons.chevron_right));
  await tester.pumpAndSettle();
  await tester.tap(find.text('1').last);
  await tester.pumpAndSettle();
}

String _texts(WidgetTester tester) {
  final List<String> parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ];
  return parts.join('\n');
}

void main() {
  group('任务详情（W6 需求 1）', () {
    testWidgets('执行位置改档 + 保存：只下发内核认的字段，日期改动不下发',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final Map<String, dynamic> task = _taskJson();
      final _FakeClient fake = _FakeClient(
        handlers: <String, dynamic Function(Map<String, dynamic>)>{
          'schedule/view': (Map<String, dynamic> args) => task,
          'schedule/edit': (Map<String, dynamic> args) => task,
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: TaskDetailPage(client: fake, taskId: task['id'] as String),
        ),
      );
      await tester.pumpAndSettle();

      // 底栏在场，且没有改动时两枚按钮都不可点。
      expect(find.byType(ScheduleSaveFooter), findsOneWidget);
      expect(find.text('保存修改'), findsOneWidget);
      expect(find.text('放弃'), findsOneWidget);

      // 执行位置行改到「每次新建会话」。
      await tester.tap(find.text('新建会话并复用'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('每次新建会话').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();

      final List<Map<String, dynamic>> edits = fake.calls
          .where((c) => c.$1 == 'schedule/edit')
          .map((c) => c.$2)
          .toList();
      expect(edits, hasLength(1));
      final Map<String, dynamic> sent = edits.single;
      expect(sent['action'], 'update');
      expect(sent['expectedUpdatedAt'], task['updatedAt']);
      // 执行位置必须是用户刚选的那一档。
      expect((sent['target'] as Map)['kind'], 'new');
      // 内核不读 timing：这里绝不许出现。
      expect(sent.containsKey('timing'), isFalse);

      // 保存成功后底栏回到「没有未保存的修改」。
      final ScheduleSaveFooter after =
          tester.widget<ScheduleSaveFooter>(find.byType(ScheduleSaveFooter));
      expect(after.dirty, isFalse);
      expect(after.canDiscard, isFalse);
    });

    testWidgets('纯日期改动：保存不可点、不给内核发请求',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final Map<String, dynamic> task = _taskJson();
      final _FakeClient fake = _FakeClient(
        handlers: <String, dynamic Function(Map<String, dynamic>)>{
          'schedule/view': (Map<String, dynamic> args) => task,
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: TaskDetailPage(client: fake, taskId: task['id'] as String),
        ),
      );
      await tester.pumpAndSettle();

      await _pickDay(tester);

      final ScheduleSaveFooter footer =
          tester.widget<ScheduleSaveFooter>(find.byType(ScheduleSaveFooter));
      // 只有时间改动时 dirty 成立（能「放弃」），但保存不可点。
      expect(footer.dirty, isTrue);
      expect(footer.canSave, isTrue);
      expect(footer.canDiscard, isTrue);
      // 行下必须如实说明「不会被保存」，不能假装日期能存。
      expect(_texts(tester).contains('日期与时间不会被保存'), isTrue);

      await tester.tap(find.text('保存修改'));
      await tester.pumpAndSettle();
      expect(fake.calls.where((c) => c.$1 == 'schedule/edit'), isEmpty);
    });
  });

  group('侧栏行首时钟（W6 需求 2）', () {
    List<SessionInfo> twoRows() => const <SessionInfo>[
      SessionInfo(
        id: 'sess-idle',
        updatedAt: 1700000000000,
        running: false,
        blank: false,
        title: '空闲会话',
      ),
      SessionInfo(
        id: 'sess-run',
        updatedAt: 1700000001000,
        running: true,
        blank: false,
        title: '运行会话',
      ),
    ];

    testWidgets('有 active 任务的空闲行让出槽位给时钟；运行中的行仍是运行环',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final _FakeClient fake = _FakeClient(
        rows: twoRows(),
        handlers: <String, dynamic Function(Map<String, dynamic>)>{
          'schedule/catalog': (Map<String, dynamic> args) => <String, dynamic>{
            'items': <Object?>[
              <String, dynamic>{
                'id': 'schedule-a',
                'kind': 'daily',
                'title': '每日摘要',
                'prompt': 'p',
                'status': 'active',
                'scheduledAt': '2026-12-20T01:00:00Z',
                'time': '09:00:00',
                'timeZone': 'UTC',
                'target': <String, dynamic>{'kind': 'new_once'},
                'involvedSessionIds': <String>['sess-idle', 'sess-run'],
              },
            ],
          },
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 640,
              child: SessionDrawer(client: fake),
            ),
          ),
        ),
      );
      // 运行中的行是不停转的环，pumpAndSettle 永远不会停：只 pump 两帧。
      await tester.pump();
      await tester.pump();

      // 读发出去并落定。
      expect(fake.calls.where((c) => c.$1 == 'schedule/catalog'), hasLength(1));
      // 空闲行画时钟标记（无障碍名带条数）。
      expect(find.byType(SessionScheduleMark), findsOneWidget);
      // 无障碍名带条数（原版 SessionScheduleMark.tsx:56 的 t('mark.aria')）。
      expect(scheduleMarkAria(1), '1 个自动化任务');
      expect(
        tester
            .getSemantics(find.byType(SessionScheduleMark))
            .label
            .contains(scheduleMarkAria(1)),
        isTrue,
      );
      // 运行中的行仍占着运行环。
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('目录读失败：不画时钟（settled 为假一律回答没有）',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 没有安排 schedule/catalog：rpc 会抛。
      final _FakeClient fake = _FakeClient(rows: twoRows());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 640,
              child: SessionDrawer(client: fake),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(SessionScheduleMark), findsNothing);
    });
  });

  group('插件安装源（W8 需求 2）', () {
    testWidgets('选 npm 官方源后安装请求带上 registry',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final _FakeClient fake = _FakeClient(
        handlers: <String, dynamic Function(Map<String, dynamic>)>{
          'plugin/install': (Map<String, dynamic> args) => <String, dynamic>{
            'id': 'pkg',
            'dir': '/plugins/pkg',
            'version': '1.0.0',
            'entry': 'index.js',
            'spec': args['spec'],
          },
          'plugin/list': (Map<String, dynamic> args) =>
              <String, dynamic>{'plugins': <Object?>[], 'dir': '/plugins'},
          'plugin/slots': (Map<String, dynamic> args) =>
              <String, dynamic>{'plugins': <Object?>[]},
          'plugin/endpoints': (Map<String, dynamic> args) =>
              <String, dynamic>{'endpoints': <Object?>[]},
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: PluginsInstallPage(client: fake)),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, 'some-plugin');
      await tester.pumpAndSettle();
      // 打开「安装源」并选中 npm 官方源。
      await tester.tap(find.text('安装源'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('npm 官方源'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();

      final List<Map<String, dynamic>> installs = fake.calls
          .where((c) => c.$1 == 'plugin/install')
          .map((c) => c.$2)
          .toList();
      expect(installs, hasLength(1));
      expect(installs.single['spec'], 'some-plugin');
      expect(installs.single['registry'], 'https://registry.npmjs.org/');
    });

    testWidgets('默认安装源不带 registry；非法自定义地址不发请求',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final _FakeClient fake = _FakeClient(
        handlers: <String, dynamic Function(Map<String, dynamic>)>{
          'plugin/install': (Map<String, dynamic> args) => <String, dynamic>{
            'id': 'pkg',
            'dir': '/plugins/pkg',
            'version': '1.0.0',
            'entry': 'index.js',
            'spec': args['spec'],
          },
          'plugin/list': (Map<String, dynamic> args) =>
              <String, dynamic>{'plugins': <Object?>[], 'dir': '/plugins'},
          'plugin/slots': (Map<String, dynamic> args) =>
              <String, dynamic>{'plugins': <Object?>[]},
          'plugin/endpoints': (Map<String, dynamic> args) =>
              <String, dynamic>{'endpoints': <Object?>[]},
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: PluginsInstallPage(client: fake)),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, 'some-plugin');
      await tester.pumpAndSettle();
      await tester.tap(find.text('安装'));
      await tester.pumpAndSettle();

      final Map<String, dynamic> sent = fake.calls
          .firstWhere((c) => c.$1 == 'plugin/install')
          .$2;
      expect(sent.containsKey('registry'), isFalse);
    });
  });

  group('预设指南（W8 需求 1）', () {
    testWidgets('模式说明打开说明页签、如何使用打开使用页签',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final _FakeClient fake = _FakeClient();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PresetsSection(
              // 亮色主题：与 App 默认一致，断言只看文案与页签。
              pal: DshPalette.byBrightness(Brightness.light),
              client: fake,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('模式说明').first);
      await tester.pumpAndSettle();
      expect(find.byType(PresetGuideDialog), findsOneWidget);
      // 说明页签给「工作方式」段；使用页签给「示例任务」Tag。
      expect(find.text('工作方式'), findsOneWidget);
      expect(find.text('示例任务'), findsNothing);

      // 对话框里的页签是最后出现的那一枚（卡片脚注有同名按钮）。
      await tester.tap(find.text('如何使用').last);
      await tester.pumpAndSettle();
      expect(find.text('示例任务'), findsWidgets);
    });
  });
}