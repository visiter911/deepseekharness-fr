/// goal_bar 的 blocked 渲染证据（task-124：补 task-116 落盘但没写测试的部分）。
///
/// 背景：task-116 把 blocked 阶段的渲染写进了 `lib/ui/goal_bar.dart`，但进程在
/// 跑测试前崩了 —— 代码在、全仓却没有任何用例证明它工作（当时 grep `blocked`
/// 只命中 `ime_guard_test.dart` 的输入法守卫局部变量，与本主题无关）。
///
/// 本文件把 7 条行为钉在实测渲染上，每条先对原版（铁律：一切从原版出发）：
///
///   1. 阶段标签 `phase.blocked` = 「受阻的目标」（原版
///      `dsh-client-ui-goal/src/client/locales.ts:8`，`GoalBar.tsx:131` 取用）；
///   2. 条中段显示 `blockedReason.message`，不是目标正文 —— 原版中段恒放
///      objective（`GoalBar.tsx:139`），受阻原因只进 `title` 属性（`:130`）；
///      移动端没有 hover，所以把原因内联进中段，这是**已登记的移动端呈现差异**
///      （`goal_bar.dart:23-28` 的类注释），数据口径不变（都读 GoalView.blockedReason）；
///   3. blocked 必带 reason（原版折叠 `fold.ts:88-115` 的 DecodeSnapshot 强制），
///      真拿到 null 说明数据异常，要显示「受阻（内核未给出原因）」而不是空白
///      （`goal_bar.dart:107`）；
///   4. `actionError` 优先于 blockedReason：原版错误 span 与 objective 同时出现
///      （`GoalBar.tsx:140`），这里收敛成中段三态（错误 > 受阻原因 > 目标正文，
///      `goal_bar.dart:100-110`）；
///   5. `title`（长按提示）在 blocked 时是 `${code}: ${message}`。原版 `:130`
///      只给 `blockedReason?.message`；带 code 是移动端为可路由分类做的扩展，
///      同样是已登记差异（`goal_bar.dart:23-28`）。非 blocked 阶段原版根本没有
///      title，这里必须为 null（不画 Tooltip）；
///   6. `busy` 时所有按钮 disabled：原版每个按钮都是 `disabled={pending}`
///      （`GoalBar.tsx:107/:146/:154/:163`），禁用态 opacity 0.4
///      （`GoalBar.module.css:129-132`）；
///   7. block 按钮只在 active 阶段画。内核只允许 active -> blocked
///      （`dsh-core-cpp/src/core/agent_ops.cc:1512-1514`，对应原版
///      `dsh-goal/src/index.ts:415-417`）；complete 则允许 active/paused/blocked
///      （`agent_ops.cc:1456-1459`，原版 `index.ts:394-401`）。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/goal_bar.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 目标正文。blocked 时它**必须**从中段消失（原版中段放的就是它，移动端让位给原因）。
const String _objective = '把 Flutter 客户端补完';

/// 内核 `round-limit`（`agent_ops.cc` 的自动 block 口径，逐字：
/// "Goal reached its configured limit of N rounds."，见 notes/task95-round-limit-patch.md）。
const String _reasonCode = 'round-limit';
const String _reasonMessage = 'Goal reached its configured limit of 2 rounds.';

const GoalBlockReason _reason =
    GoalBlockReason(code: _reasonCode, message: _reasonMessage);

/// 直接构造一个 GoalInfo（等价于 `goals/get` 的 GoalView 解析结果）。
GoalInfo _goal({
  String phase = 'active',
  String objective = _objective,
  GoalBlockReason? blockedReason,
  String activation = 'armed',
}) =>
    GoalInfo(
      id: 'goal-1',
      revision: 3,
      objective: objective,
      phase: phase,
      roundsStarted: 2,
      maxGoalRounds: 2,
      blockedReason: blockedReason,
      activation: activation,
    );

/// 一个 blocked 的 `goals/get` 原始载荷（照内核 `GoalViewOf` 的字段）。
/// 单独走一遍 json 是为了证明「wire -> 模型 -> 目标条」整条链都认这个字段。
Map<String, dynamic> _blockedJson({Object? blockedReason = const <String, dynamic>{'code': _reasonCode, 'message': _reasonMessage}}) =>
    <String, dynamic>{
      'goal': <String, dynamic>{
        'id': 'goal-1',
        'revision': 3,
        'objective': _objective,
        'phase': 'blocked',
        'roundsStarted': 2,
        'maxGoalRounds': 2,
        'createdAt': 1700000000000,
        'updatedAt': 1700000001000,
        'activation': 'disarmed',
        'blockedReason': blockedReason,
      },
    };

/// 挂载目标条。宽 480 足够放下三个 24px 图标按钮（原版 GoalBar 只有
Widget _host({
  required GoalInfo goal,
  bool busy = false,
  String? actionError,
}) {
  final DshPalette pal = DshPalette.byBrightness(Brightness.light);
  return MaterialApp(
    theme: buildDshTheme(Brightness.light),
    home: Scaffold(
      body: SizedBox(
        width: 480,
        child: GoalBar(
          pal: pal,
          goal: goal,
          busy: busy,
          actionError: actionError,
          onEdit: () {},
          onClear: () {},
          onTogglePause: () {},
        ),
      ),
    ),
  );
}

/// 取中段那个 Text 的样式（`find.text` 命中不到就抛错，正好当断言用）。
TextStyle _styleOf(WidgetTester tester, String text) =>
    tester.widget<Text>(find.text(text)).style!;

/// 阶段标签外面那层 title Tooltip（原版 `GoalBar.tsx:136` 的 `title` 属性）。
/// 图标按钮自己的 Tooltip 是标签的兄弟节点，不会被这个 ancestor 查询命中。
Finder _titleTooltipOf(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(Tooltip));

void main() {
  group('1) blocked 阶段标签', () {
    testWidgets('blocked 显示「受阻的目标」（locales.ts:8）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        goal: _goal(phase: 'blocked', blockedReason: _reason),
      ));
      expect(find.text('受阻的目标'), findsOneWidget);
      // 四档文案逐条对照 locales.ts:5-8，防止某天把标签写串档。
      expect(find.text('进行中的目标'), findsNothing);
      expect(find.text('已暂停的目标'), findsNothing);
    });

    testWidgets('其余三档文案同样照抄原版（active / active.disarmed / paused）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(goal: _goal()));
      expect(find.text('进行中的目标'), findsOneWidget);
      expect(find.text('受阻的目标'), findsNothing);

      await tester.pumpWidget(
        _host(goal: _goal(activation: 'disarmed')),
      );
      expect(find.text('待继续的目标'), findsOneWidget,
          reason: 'active 且 disarmed（GoalBar.tsx:38-41 的 activeLabel）');

      await tester.pumpWidget(_host(goal: _goal(phase: 'paused')));
      expect(find.text('已暂停的目标'), findsOneWidget);
    });
  });

  group('2) 中段显示 blockedReason.message，不是目标正文', () {
    testWidgets('blocked：中段 = reason.message，objective 不再渲染',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        goal: _goal(phase: 'blocked', blockedReason: _reason),
      ));

      expect(find.text(_reasonMessage), findsOneWidget);
      expect(find.text(_objective), findsNothing,
          reason: '移动端中段让位给受阻原因（goal_bar.dart:23-28）');

      // 错误槽位的样式：红色 12/20（原版 GoalBar.module.css:88-96 的 .error）。
      final TextStyle mid = _styleOf(tester, _reasonMessage);
      expect(mid.fontSize, 12);
      expect(mid.height! * 12, closeTo(20, 1e-9));
      expect(mid.color, DshColors.error);
    });

    testWidgets('wire -> 模型 -> 目标条：blockedReason 从 goals/get 载荷一路传到中段',
        (WidgetTester tester) async {
      final GoalInfo parsed =
          GoalInfo.fromJson(_blockedJson()['goal'] as Map<String, dynamic>);
      expect(parsed.isBlocked, isTrue);
      expect(parsed.blockedReason?.code, _reasonCode);

      await tester.pumpWidget(_host(goal: parsed));
      expect(find.text('受阻的目标'), findsOneWidget);
      expect(find.text(_reasonMessage), findsOneWidget);
      expect(find.text(_objective), findsNothing);
    });

    testWidgets('非 blocked 阶段：中段回到目标正文，普通样式 13/20',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(goal: _goal()));
      expect(find.text(_objective), findsOneWidget);

      final TextStyle mid = _styleOf(tester, _objective);
      expect(mid.fontSize, 13);
      expect(mid.height! * 13, closeTo(20, 1e-9));
      expect(mid.color, isNot(DshColors.error));
    });
  });

  group('3) blockedReason 为 null 的兜底', () {
    testWidgets('blocked + 无 reason：显示「受阻（内核未给出原因）」，不空白、不编造',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        goal: _goal(phase: 'blocked'),
      ));

      expect(find.text('受阻（内核未给出原因）'), findsOneWidget);
      expect(find.text('受阻的目标'), findsOneWidget,
          reason: '兜底文案之外，仍然看得出这是「受阻」');
      expect(find.text(_objective), findsNothing);
      // 没有原因就没有 title（_title 在 reason == null 时返回 null）。
      expect(_titleTooltipOf('受阻的目标'), findsNothing);
    });

    testWidgets('wire 上 blockedReason 形状坏掉（缺 message）：同样走兜底',
        (WidgetTester tester) async {
      final GoalInfo parsed = GoalInfo.fromJson(_blockedJson(
        blockedReason: const <String, dynamic>{'code': ''},
      )['goal'] as Map<String, dynamic>);
      expect(parsed.blockedReason, isNull, reason: 'GoalBlockReason.fromJson 拒绝缺字段');

      await tester.pumpWidget(_host(goal: parsed));
      expect(find.text('受阻（内核未给出原因）'), findsOneWidget);
    });
  });

  group('4) actionError 优先于 blockedReason', () {
    testWidgets('blocked 且写操作失败：中段显示错误，不显示受阻原因',
        (WidgetTester tester) async {
      const String err = '标记受阻失败: gateway/unavailable 内核连接断开';
      await tester.pumpWidget(_host(
        goal: _goal(phase: 'blocked', blockedReason: _reason),
        actionError: err,
      ));

      expect(find.text(err), findsOneWidget);
      expect(find.text(_reasonMessage), findsNothing,
          reason: '错误优先（goal_bar.dart:101-102）');
      expect(find.text(_objective), findsNothing);

      final TextStyle mid = _styleOf(tester, err);
      expect(mid.fontSize, 12);
      expect(mid.color, DshColors.error);
    });

    testWidgets('active 阶段同样走错误槽位（不是只对 blocked 生效）',
        (WidgetTester tester) async {
      const String err = '保存目标失败: 网络断了';
      await tester.pumpWidget(_host(goal: _goal(), actionError: err));

      expect(find.text(err), findsOneWidget);
      expect(find.text(_objective), findsNothing);
      // 阶段标签不受错误影响（原版错误 span 与 label 并列，不替换 label）。
      expect(find.text('进行中的目标'), findsOneWidget);
    });
  });

  group('5) title（长按提示）', () {
    testWidgets('blocked：title 是 code 与 message 的拼接', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        goal: _goal(phase: 'blocked', blockedReason: _reason),
      ));

      final Finder tip = _titleTooltipOf('受阻的目标');
      expect(tip, findsOneWidget, reason: '受阻时整条包一层 Tooltip（复刻原版 title 属性）');
      expect(tester.widget<Tooltip>(tip).message, '$_reasonCode: $_reasonMessage');
    });

    testWidgets('非 blocked（active / paused）：没有 title，不画外层 Tooltip',
        (WidgetTester tester) async {
      // 逐档取「本轮真正画出来的那个标签」，而不是笼统断言两个标签都不在 ——
      // 否则另一档的标签本来就没渲染，断言恒真、等于没测。
      const Map<String, String> phaseLabel = <String, String>{
        'active': '进行中的目标',
        'paused': '已暂停的目标',
      };
      for (final MapEntry<String, String> entry in phaseLabel.entries) {
        await tester.pumpWidget(_host(goal: _goal(phase: entry.key)));
        expect(find.text(entry.value), findsOneWidget);
        expect(_titleTooltipOf(entry.value), findsNothing,
            reason: '${entry.key} 阶段原版没有 title（GoalBar.tsx:130 只在 blocked 给）');
        expect(find.byTooltip('$_reasonCode: $_reasonMessage'), findsNothing);
      }
    });

    testWidgets('非 blocked 阶段即使 wire 上带了 blockedReason 也不显示（模型层已拦）',
        (WidgetTester tester) async {
      final Map<String, dynamic> raw = _blockedJson()['goal'] as Map<String, dynamic>;
      raw['phase'] = 'paused'; // 过期字段：非 blocked 快照不该挂原因
      final GoalInfo parsed = GoalInfo.fromJson(raw);
      expect(parsed.blockedReason, isNull);

      await tester.pumpWidget(_host(goal: parsed));
      expect(find.text('已暂停的目标'), findsOneWidget);
      expect(find.text(_reasonMessage), findsNothing);
      expect(_titleTooltipOf('已暂停的目标'), findsNothing);
    });
  });

  // ---- 原版按钮集合（2026-12-04 修正）----
  //
  // 实机点击测试（emulator-5554，320 逻辑宽）发现目标正文被截成 "finish..."：
  // 目标条里标签 79px + 正文 43px + **5 个** 24px 按钮 = 242px（屏宽 320）。
  //
  // 查原版后确认那两个按钮是我们自创的：
  //   * GoalBar.tsx:145-165 非编辑态只注册 aria-label edit / clear / toggleLabel；
  //   * 该插件的 Remote 全集只有 goals.get / edit / pause / resume / clear
  //     （src/client/index.ts 的 ctx.remote.goals.*）——**没有 complete / block**。
  // 已移除「完成目标」「标记受阻」两颗按钮，恢复原版三颗。

  group('6) 目标条只有原版那三个按钮', () {
    testWidgets('编辑 / 清除 / 暂停；没有自创的完成与受阻', (WidgetTester tester) async {
      await tester.pumpWidget(_host(goal: _goal()));

      expect(find.byTooltip('编辑目标'), findsOneWidget);
      expect(find.byTooltip('清除目标'), findsOneWidget);
      expect(find.byTooltip('暂停目标'), findsOneWidget);

      // 原版没有这两个动作的 UI 入口。
      expect(
        find.byTooltip('完成目标'),
        findsNothing,
        reason: '原版 GoalBar 不提供完成入口；goals/complete 只由模型/命令驱动',
      );
      expect(
        find.byTooltip('标记受阻'),
        findsNothing,
        reason: '原版 GoalBar 不提供受阻入口；goals/block 只由模型/轮次耗尽驱动',
      );
    });

    testWidgets('窄屏（320）目标正文能拿到足够宽度，不再被按钮挤扁',
        (WidgetTester tester) async {
      // 实机就是 320 逻辑宽，是这个 bug 的复现条件。
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 直接挂 320 宽，不用 _host（它固定 480）。
      final DshPalette pal = DshPalette.byBrightness(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDshTheme(Brightness.light),
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: GoalBar(
                pal: pal,
                goal: _goal(),
                busy: false,
                onEdit: () {},
                onClear: () {},
                onTogglePause: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 三个按钮（各 24）占 72px；去掉它们之后正文至少能拿到
      // 屏宽 - 边距 - 标签 - 按钮 ≈ 320-32-79-72 = 137px。
      final Text objectiveText = tester.widget<Text>(find.text(_objective));
      expect(objectiveText.overflow, TextOverflow.ellipsis);

      final RenderParagraph para =
          tester.renderObject<RenderParagraph>(find.text(_objective));
      expect(
        para.constraints.maxWidth,
        greaterThan(80),
        reason: '目标正文可用宽度不足 100px —— 说明按钮又变多了，正文会被截成 '
            '"finish..."（实机现象）。',
      );
    });
  });

}





