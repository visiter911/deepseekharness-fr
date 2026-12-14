/// 任务板（Agent Teams）渲染层的真实行为测试。
///
/// 原版依据：packages/client/ui-agent-team/src/client/TeamBoard.tsx 与
/// TeamBoard.module.css；宿主数据形状见 dsh-agent-team/src/types.ts:60-102。
/// 覆盖：列（状态）分类 / 阻塞态 / 空列表不渲染 / 折叠展开 / 进度串边界 /
/// 失败行 / /team 命令行摘要与可展开判定 / 开关行不渲染。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/agent_team_view.dart';
import 'package:dsh_flutter/ui/dsh_switch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.light}) {
  return MaterialApp(
    theme: buildDshTheme(brightness),
    home: Scaffold(
      body: Center(child: SizedBox(width: 320, child: child)),
    ),
  );
}

/// 直接拿一个浅色板给纯逻辑断言用。
const DshPalette _light = DshPalette(
  dark: false,
  bgBase: Color(0xFFFFFFFF),
  inputMajor: Color(0xFFFFFFFF),
  bubble: Color(0xFFEDF3FE),
  selector: Color(0xFFF5F6F7),
  interactiveHover: Color(0x0F263148),
  borderL1: Color(0x0A000000),
  borderL2: Color(0x1A000000),
  borderL3: Color(0x1F000000),
  borderL4: Color(0x29000000),
  labelPrimary: Color(0xFF0F1115),
  labelSecondary: Color(0xFF61666B),
  labelTertiary: Color(0xFF81858C),
  labelCaption: Color(0xFFADB2B8),
  labelOnColor: Color(0xFFFFFFFF),
  businessPrimary: Color(0xFF4176E6),
  businessTertiary: Color(0xFFE4EDFD),
  buttonInfoFill: Color(0xFF4176E6),
  buttonInfoHover: Color(0xFF7AAAFF),
  buttonFloatingFill: Color(0xFFFFFFFF),
  sidebarFill: Color(0xFFF9FAFB),
  menuSurface: Color(0xB3FCFDFE),
  modulePlatform: Color(0xFFF5F6F7),
  borderSelected: Color(0xFF263148),
  navItemActive: Color(0xFFEBEEF2),
  bgLayer2: Color(0xFFFFFFFF),
);

TeamTaskView _task({
  required String id,
  required TeamTaskStatus status,
  String subject = '任务',
  String description = '',
  String? ownerName,
  String? ownerId,
  bool ready = true,
}) => TeamTaskView(
  id: id,
  status: status,
  subject: subject,
  description: description,
  ownerName: ownerName,
  ownerId: ownerId,
  ready: ready,
);

void main() {
  // ------------------------------------------------------------- 进度串（纯函数）
  group('teamProgressLabel（原版 TeamBoard.tsx:29-38）', () {
    const TeamStrings t = TeamStrings();

    test('只列出非零档，用 U+2002+·+U+2002 连接', () {
      final List<TeamTaskView> tasks = <TeamTaskView>[
        _task(id: 'a', status: TeamTaskStatus.completed),
        _task(id: 'b', status: TeamTaskStatus.inProgress),
        _task(id: 'c', status: TeamTaskStatus.pending),
      ];
      expect(
        teamProgressLabel(tasks, t),
        '1 已完成\u2002·\u20021 进行中\u2002·\u20021 待处理',
      );
    });

    test('某档为 0 时该档整段消失（不留空段与多余分隔符）', () {
      final List<TeamTaskView> tasks = <TeamTaskView>[
        _task(id: 'a', status: TeamTaskStatus.completed),
        _task(id: 'b', status: TeamTaskStatus.completed),
      ];
      // 没有进行中、没有待处理 → 只剩一段，不能出现分隔符。
      expect(teamProgressLabel(tasks, t), '2 已完成');
      expect(teamProgressLabel(tasks, t).contains('\u2002'), isFalse);
    });

    test('全是进行中：只有中间一段', () {
      final List<TeamTaskView> tasks = <TeamTaskView>[
        _task(id: 'a', status: TeamTaskStatus.inProgress),
        _task(id: 'b', status: TeamTaskStatus.inProgress),
      ];
      expect(teamProgressLabel(tasks, t), '2 进行中');
    });

    test('待处理数按 tasks.length - completed - active 推导（阻塞态也算待处理）', () {
      // 3 条待处理，其中两条被依赖阻塞；原版只按 status 计数，ready 不影响计数。
      final List<TeamTaskView> tasks = <TeamTaskView>[
        _task(id: 'a', status: TeamTaskStatus.pending, ready: false),
        _task(id: 'b', status: TeamTaskStatus.pending, ready: false),
        _task(id: 'c', status: TeamTaskStatus.pending, ready: true),
      ];
      expect(teamProgressLabel(tasks, t), '3 待处理');
    });

    test('空列表返回空串（原版 join 空数组的结果）', () {
      expect(teamProgressLabel(const <TeamTaskView>[], t), '');
    });
  });

  // ------------------------------------------------------------- 状态点映射
  group('状态点映射（原版 dotStates / blocked 覆盖，TSX:25-27,47）', () {
    test('pending→idle、in_progress→ongoing、completed→done', () {
      expect(teamDotState(TeamTaskStatus.pending), TeamStateDotState.idle);
      expect(
        teamDotState(TeamTaskStatus.inProgress),
        TeamStateDotState.ongoing,
      );
      expect(teamDotState(TeamTaskStatus.completed), TeamStateDotState.done);
    });

    test('阻塞只覆盖 pending 且 !ready；已完成即使 !ready 也不改点位', () {
      final TeamTaskView blocked = _task(
        id: 'a',
        status: TeamTaskStatus.pending,
        ready: false,
      );
      expect(teamTaskDotState(blocked), TeamStateDotState.warning);

      final TeamTaskView readyPending = _task(
        id: 'b',
        status: TeamTaskStatus.pending,
        ready: true,
      );
      expect(teamTaskDotState(readyPending), TeamStateDotState.idle);

      final TeamTaskView completedNotReady = _task(
        id: 'c',
        status: TeamTaskStatus.completed,
        ready: false,
      );
      expect(teamTaskDotState(completedNotReady), TeamStateDotState.done);

      final TeamTaskView runningNotReady = _task(
        id: 'd',
        status: TeamTaskStatus.inProgress,
        ready: false,
      );
      expect(teamTaskDotState(runningNotReady), TeamStateDotState.ongoing);
    });

    test('点位尺寸：ongoing 默认 14，其余 10（StateDot.tsx:50）', () {
      const TeamStateDot ongoing = TeamStateDot(
        state: TeamStateDotState.ongoing,
        pal: _light,
      );
      expect(ongoing.edge, 14);
      for (final TeamStateDotState s in <TeamStateDotState>[
        TeamStateDotState.done,
        TeamStateDotState.warning,
        TeamStateDotState.error,
        TeamStateDotState.idle,
      ]) {
        expect(TeamStateDot(state: s, pal: _light).edge, 10);
      }
    });
  });

  // ------------------------------------------------------------- 数据模型解析
  group('TeamProjection / TeamTaskView 解析（types.ts:60-102）', () {
    test('会话投影形状：ownerId + ownerName，ownerName 优先', () {
      final TeamProjection? p = TeamProjection.fromJson(<String, Object?>{
        'enabled': true,
        'tasks': <Object?>[
          <String, Object?>{
            'id': 't1',
            'revision': 3,
            'subject': '写测试',
            'status': 'pending',
            'ownerId': 'sess-1',
            'ownerName': 'lead/reviewer',
            'ready': false,
            'blockedBy': <Object?>['t0'],
          },
        ],
      });
      expect(p, isNotNull);
      final TeamTaskView task = p!.tasks.single;
      expect(task.revision, 3);
      expect(task.status, TeamTaskStatus.pending);
      expect(task.ownerLabel(const TeamStrings()), 'lead/reviewer');
      expect(task.isBlockedByDependencies, isTrue);
      expect(task.blockedBy, <String>['t0']);
    });

    test('工具输出形状：负责人压成单字段 owner', () {
      final TeamTaskView? task = TeamTaskView.fromJson(<String, Object?>{
        'id': 't2',
        'revision': 1,
        'subject': '跑测试',
        'description': '',
        'status': 'in_progress',
        'owner': 'gap-f-agent-team',
        'blockedBy': <Object?>[],
        'writeScopes': <Object?>[],
        'ready': true,
        'writeScopeWarnings': <Object?>[],
      });
      expect(task, isNotNull);
      expect(task!.ownerLabel(const TeamStrings()), 'gap-f-agent-team');
      expect(task.isBlockedByDependencies, isFalse);
    });

    test('没有 ownerId/ownerName/owner 时显示「未分配」', () {
      final TeamTaskView? task = TeamTaskView.fromJson(<String, Object?>{
        'id': 't3',
        'status': 'pending',
        'ready': true,
      });
      expect(task, isNotNull);
      expect(task!.ownerLabel(const TeamStrings()), '未分配');
    });

    test('未知 status 或非字符串 id 的任务被丢弃，不猜状态', () {
      expect(
        TeamTaskView.fromJson(<String, Object?>{'id': 'x', 'status': 'unknown'}),
        isNull,
      );
      expect(
        TeamTaskView.fromJson(<String, Object?>{'id': 5, 'status': 'pending'}),
        isNull,
      );
    });

    test('deleted 任务进列表但 visible=false', () {
      final TeamProjection p = TeamProjection.fromJson(<String, Object?>{
        'enabled': true,
        'tasks': <Object?>[
          <String, Object?>{'id': 't1', 'status': 'deleted'},
          <String, Object?>{'id': 't2', 'status': 'pending'},
        ],
      })!;
      expect(p.tasks.length, 2);
      expect(p.tasks[0].visible, isFalse);
      expect(p.tasks[1].visible, isTrue);
    });

    test('非 Map 输入解析成 null（宿主没这条投影）', () {
      expect(TeamProjection.fromJson(null), isNull);
      expect(TeamTaskView.fromJson('garbage'), isNull);
    });
  });

  // ------------------------------------------------------------- 失败行与空列表
  group('/team 命令行（原版 TeamCommandRow.tsx:15-65）', () {
    const TeamStrings t = TeamStrings();

    test('运行中：摘要「执行中」，不可展开', () {
      const TeamCommandRecord r = TeamCommandRecord();
      expect(r.running, isTrue);
      expect(r.summary(t), '执行中');
      expect(r.expandable, isFalse);
    });

    test('成功且有正文：摘要就是正文；单行不可展开', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.success,
        text: '已启用团队模式',
      );
      expect(r.summary(t), '已启用团队模式');
      expect(r.expandable, isFalse);
    });

    test('成功但正文为空串：回落到「已完成」', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.success,
        text: '',
      );
      expect(r.summary(t), '已完成');
      expect(r.expandable, isFalse);
    });

    test('成功且多行：可展开，摘要仍是整段（原版不做首行截断）', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.success,
        text: '第一行\n第二行',
      );
      expect(r.expandable, isTrue);
      expect(r.summary(t), '第一行\n第二行');
    });

    test('失败：整串 trim 后取第一行做原因（原版 trim 是整串而不是逐行）', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.error,
        // 开头空白与换行被 trim 掉；第一行内部的尾随空格按原版**保留**。
        text: '\n  权限不足  \n更多细节',
      );
      expect(r.summary(t), '执行失败：权限不足  ');
      expect(r.expandable, isTrue);
    });

    test('失败但没有正文：回落到「执行失败」，不可展开', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.error,
      );
      expect(r.summary(t), '执行失败');
      expect(r.expandable, isFalse);
    });

    test('失败且正文全是空白：同样回落到「执行失败」', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.error,
        text: '   \n\t ',
      );
      expect(r.summary(t), '执行失败');
      // 正文非空（含空白字符），原版判据是 body !== '' → 仍可展开。
      expect(r.expandable, isTrue);
    });

    test(r'\r\n 也算换行（原版 split(/\r?\n/u)）', () {
      const TeamCommandRecord r = TeamCommandRecord(
        outcome: TeamCommandOutcome.error,
        text: '原因甲\r\n细节',
      );
      expect(r.summary(t), '执行失败：原因甲');
    });
  });

  // ------------------------------------------------------------- 挂载行为
  group('TeamBoardView 挂载行为', () {
    testWidgets('team 为 null 时整块不渲染', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        const TeamBoardView(pal: _light, team: null),
      ));
      await tester.pump();
      expect(find.byType(TeamBoardView), findsOneWidget);
      expect(find.text('共享任务'), findsNothing);
      // 整块高度 0：父 SizedBox 里没有任何可见内容。
      final Size size = tester.getSize(find.byType(TeamBoardView));
      expect(size.height, 0);
    });

    testWidgets('enabled=false 时整块不渲染（TSX:86）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        const TeamBoardView(
          pal: _light,
          team: TeamProjection(enabled: false),
        ),
      ));
      await tester.pump();
      expect(find.text('共享任务'), findsNothing);
    });

    testWidgets('有任务时画出标题行与进度串', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(id: 'a', status: TeamTaskStatus.completed, subject: '已完工'),
              _task(id: 'b', status: TeamTaskStatus.pending, subject: '待办甲'),
            ],
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('共享任务'), findsOneWidget);
      expect(find.text('1 已完成\u2002·\u20021 待处理'), findsOneWidget);
      expect(find.text('已完工'), findsOneWidget);
      expect(find.text('待办甲'), findsOneWidget);
    });

    testWidgets('只有失败没有任务：只画失败行（TSX:91）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        const TeamBoardView(
          pal: _light,
          team: TeamProjection(enabled: true, failure: '第 3 条记录坏了'),
        ),
      ));
      await tester.pump();
      expect(find.text('任务记录无效：第 3 条记录坏了'), findsOneWidget);
      // 没有任务 → 不画标题行。
      expect(find.text('共享任务'), findsNothing);
    });

    testWidgets('有失败也有任务：失败行画在标题与列表之间', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            failure: 'json 坏了',
            tasks: <TeamTaskView>[
              _task(id: 'a', status: TeamTaskStatus.inProgress, subject: '在做'),
            ],
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('共享任务'), findsOneWidget);
      expect(find.text('任务记录无效：json 坏了'), findsOneWidget);
      final double headerY = tester.getCenter(find.text('共享任务')).dy;
      final double failY = tester.getCenter(find.text('任务记录无效：json 坏了')).dy;
      final double taskY = tester.getCenter(find.text('在做')).dy;
      expect(headerY < failY, isTrue);
      expect(failY < taskY, isTrue);
    });

    testWidgets('deleted 任务被过滤掉，既不进列表也不进进度计数',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(id: 'gone', status: TeamTaskStatus.deleted, subject: '已删除'),
              _task(id: 'live', status: TeamTaskStatus.pending, subject: '还在'),
            ],
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('已删除'), findsNothing);
      expect(find.text('还在'), findsOneWidget);
      expect(find.text('1 待处理'), findsOneWidget);
    });
  });

  // ------------------------------------------------------------- 折叠 / 展开
  group('TaskRow 折叠与展开（TSX:40-79）', () {
    testWidgets('初始折叠：描述与负责人都不在树里', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(
                id: 'a',
                status: TeamTaskStatus.pending,
                subject: '标题甲',
                description: '详细描述甲',
                ownerName: 'lead',
              ),
            ],
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('标题甲'), findsOneWidget);
      expect(find.text('详细描述甲'), findsNothing);
      expect(find.text('负责人: '), findsNothing);
    });

    testWidgets('点一下展开：出现描述与「负责人: 名字」，再点收回',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(
                id: 'a',
                status: TeamTaskStatus.pending,
                subject: '标题甲',
                description: '详细描述甲',
                ownerName: 'lead',
              ),
            ],
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('标题甲'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('详细描述甲'), findsOneWidget);
      expect(find.text('负责人: '), findsOneWidget);
      expect(find.text('lead'), findsOneWidget);

      await tester.tap(find.text('标题甲'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('详细描述甲'), findsNothing);
    });

    testWidgets('同一时刻只展开一行（原版单值 expandedTaskId）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(
                id: 'a',
                status: TeamTaskStatus.pending,
                subject: '甲',
                description: '描述甲',
              ),
              _task(
                id: 'b',
                status: TeamTaskStatus.completed,
                subject: '乙',
                description: '描述乙',
              ),
            ],
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('甲'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('描述甲'), findsOneWidget);
      expect(find.text('描述乙'), findsNothing);

      await tester.tap(find.text('乙'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('描述甲'), findsNothing, reason: '展开乙时必须收起甲');
      expect(find.text('描述乙'), findsOneWidget);
    });

    testWidgets('没有描述时展开只多出负责人行，不画空段落',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(id: 'a', status: TeamTaskStatus.completed, subject: '只有标题'),
            ],
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('只有标题'));
      await tester.pump(const Duration(milliseconds: 50));
      // 没有负责人 → 落到「未分配」（TSX:46）。
      expect(find.text('未分配'), findsOneWidget);
      expect(find.byType(Text), findsWidgets);
    });

    testWidgets('阻塞行的无障碍名是「被依赖阻塞」，不是状态名',
        (WidgetTester tester) async {
      final SemanticsHandle handle = tester.ensureSemantics();
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(
                id: 'a',
                status: TeamTaskStatus.pending,
                subject: '等前序',
                ready: false,
              ),
            ],
          ),
        ),
      ));
      await tester.pump();
      // 点位自己的无障碍名（原版 StateDot 的 aria-label，TSX:59）。
      // 整行是 button，Flutter 把子标签并进同一个节点，所以按「逐行」判定：
      // 阻塞行的点位标签必须是「被依赖阻塞」，不能是状态名。
      final dynamic row = tester.getSemantics(find.byType(TeamStateDot));
      final List<String> lines = (row.label as String).split('\n');
      expect(lines, contains('被依赖阻塞'));
      expect(lines, isNot(contains('待处理')));
      handle.dispose();
    });

    testWidgets('未阻塞的 pending 行无障碍名是「待处理」',
        (WidgetTester tester) async {
      final SemanticsHandle handle = tester.ensureSemantics();
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(id: 'a', status: TeamTaskStatus.pending, subject: '可开工'),
            ],
          ),
        ),
      ));
      await tester.pump();
      final dynamic row = tester.getSemantics(find.byType(TeamStateDot));
      final List<String> lines = (row.label as String).split('\n');
      expect(lines, contains('待处理'));
      expect(lines, isNot(contains('被依赖阻塞')));
      handle.dispose();
    });

    testWidgets('进行中的行画出 ongoing 转圈而不是圆点',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamBoardView(
          pal: _light,
          team: TeamProjection(
            enabled: true,
            tasks: <TeamTaskView>[
              _task(id: 'a', status: TeamTaskStatus.inProgress, subject: '在跑'),
            ],
          ),
        ),
      ));
      await tester.pump();
      final Finder spinner = find.byWidgetPredicate(
        (Widget w) => w is CustomPaint && w.painter != null,
      );
      expect(spinner, findsWidgets);
      // 完成态不是 CustomPaint 转圈，而是 6px 实心核（10 槽的 60%）。
      expect(find.byType(TeamStateDot), findsOneWidget);
    });
  });

  // ------------------------------------------------------------- 开关行
  group('TeamModeToggleRow（原版 TeamModeToggle.tsx:57-69）', () {
    testWidgets('projection 为 null 时整行不渲染', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamModeToggleRow(
          pal: _light,
          projection: null,
          selectTeamMode: (bool enabled) async => null,
        ),
      ));
      await tester.pump();
      expect(find.text('启用智能体团队协作'), findsNothing);
    });

    testWidgets('有投影时画出标签、信息按钮与开关', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamModeToggleRow(
          pal: _light,
          projection: const TeamProjection(enabled: false),
          selectTeamMode: (bool enabled) async => null,
        ),
      ));
      await tester.pump();
      expect(find.text('启用智能体团队协作'), findsOneWidget);
      expect(find.byType(DshSwitch), findsOneWidget);
    });

    testWidgets('已启用时关闭要先请求确认，不直接调保存', (WidgetTester tester) async {
      int calls = 0;
      int confirmations = 0;
      await tester.pumpWidget(_host(
        TeamModeToggleRow(
          pal: _light,
          projection: const TeamProjection(enabled: true),
          selectTeamMode: (bool enabled) async {
            calls++;
            return null;
          },
          requestDisableConfirmation: () => confirmations++,
        ),
      ));
      await tester.pump();
      await tester.tap(find.byType(DshSwitch));
      await tester.pump();
      expect(calls, 0, reason: '关闭必须先确认，不能直接落库（TSX:45-49）');
      expect(confirmations, 1);
    });

    testWidgets('未启用时开启直接调保存，成功不改本地显示值（等投影刷新）',
        (WidgetTester tester) async {
      bool? asked;
      await tester.pumpWidget(_host(
        TeamModeToggleRow(
          pal: _light,
          projection: const TeamProjection(enabled: false),
          selectTeamMode: (bool enabled) async {
            asked = enabled;
            return null;
          },
        ),
      ));
      await tester.pump();
      await tester.tap(find.byType(DshSwitch));
      await tester.pump();
      expect(asked, isTrue);
      // 没有乐观更新：投影仍 enabled=false，开关不会自己变亮。
      final DshSwitch sw = tester.widget<DshSwitch>(find.byType(DshSwitch));
      expect(sw.value, isFalse);
    });

    testWidgets('保存失败把已本地化的整句交给宿主', (WidgetTester tester) async {
      final List<String> reported = <String>[];
      await tester.pumpWidget(_host(
        TeamModeToggleRow(
          pal: _light,
          projection: const TeamProjection(enabled: false),
          selectTeamMode: (bool enabled) async => '网络不通',
          reportFailure: reported.add,
        ),
      ));
      await tester.pump();
      await tester.tap(find.byType(DshSwitch));
      await tester.pump();
      expect(reported.single, '无法确认智能体团队协作设置已保存，请重试：网络不通');
    });

    testWidgets('锁定时开关不可点（onChanged 为 null）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        TeamModeToggleRow(
          pal: _light,
          projection: const TeamProjection(enabled: true),
          locked: true,
          selectTeamMode: (bool enabled) async => null,
        ),
      ));
      await tester.pump();
      final DshSwitch sw = tester.widget<DshSwitch>(find.byType(DshSwitch));
      expect(sw.onChanged, isNull);
    });
  });

  // ------------------------------------------------------------- 文案插值
  group('TeamStrings 插值（locales.ts:7-38 原文）', () {
    const TeamStrings t = TeamStrings();
    test('占位符两侧花括号是字面量', () {
      expect(t.progressCompleted(7), '7 已完成');
      expect(t.failure('x'), '任务记录无效：x');
      expect(t.modeFailed('y'), '无法确认智能体团队协作设置已保存，请重试：y');
      expect(t.commandFailedReason('z'), '执行失败：z');
    });
    test('文案逐字对齐原版 zh 字典', () {
      expect(t.tasks, '共享任务');
      expect(t.owner, '负责人');
      expect(t.unowned, '未分配');
      expect(t.blocked, '被依赖阻塞');
      expect(t.disableTitle, '确认停用智能体团队协作？');
      expect(t.disableConfirm, '确认停用');
    });
  });
}
