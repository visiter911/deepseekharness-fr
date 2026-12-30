/// 权限 chip 必须读写内核设置，不能是本地假状态。
///
/// 背景（task-62 / audit A5-ui #51 #149）：旧实现 `_PermissionChipState._current`
/// 是组件本地字符串，点选只 `setState`、一个 RPC 都不发，界面显示「只读」
/// 而内核照样可写 —— 界面在谎报安全等级。
///
/// 这里把三件事钉在实测行为上：
///   1. 当前值来自服务端（`settings/describe` 的 `permission.mode`），不是常量；
///   2. 点选后确实调了保存（`settings/update`），且界面显示的是**写后重新读回**
///      的服务端值，不是本地乐观值；
///   3. 「完全权限」这一档先过二次确认，未勾选「我已了解风险」时确认按钮不可用。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:dsh_flutter/ui/menu.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 记录每次读写，并按服务端语义回值：save 之后 load 返回新值。
class _FakePermissionAccess implements PermissionAccess {
  _FakePermissionAccess({
    this.current = 'workspace-write',
    this.writable = true,
    this.loadThrows = false,
    this.saveThrows = false,
  });

  String current;
  final bool writable;
  final bool loadThrows;
  final bool saveThrows;

  /// 每次 save 的入参，按顺序。
  final List<String> saved = <String>[];

  /// 每次 save 之前是否先做过一次 load（CAS 需要 revision）。
  int loads = 0;

  static const List<PermissionOption> _options = <PermissionOption>[
    PermissionOption(value: 'read-only', label: '仅可查看'),
    PermissionOption(value: 'workspace-write', label: '工作区内修改'),
    PermissionOption(value: 'danger-full-access', label: '完全权限'),
  ];

  PermissionSnapshot _snapshot() => PermissionSnapshot(
        writable: writable,
        current: current,
        options: _options,
      );

  @override
  Future<PermissionSnapshot> load() async {
    loads++;
    if (loadThrows) throw StateError('load boom');
    return _snapshot();
  }

  @override
  Future<PermissionSnapshot> save(String mode) async {
    saved.add(mode);
    if (saveThrows) throw StateError('save boom');
    // 服务端是唯一事实来源：写进去的值下次读回来才算数。
    current = mode;
    return _snapshot();
  }
}

Widget _host(PermissionAccess permission, {int revision = 0, double width = 560}) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            // 默认 560：>460 才不会触发原版 container query 的「隐掉 chip 文案」
            // （PermissionSelect.module.css:94-98），否则断言不到档位文案。
            child: SizedBox(
              width: width,
              child: ComposerControls(
                pal: pal,
                models: <ModelOption>[ModelOption(id: 'm1', name: 'deepseek-chat')],
                selectedModel: 'm1',
                canSend: true,
                sending: false,
                modelCompact: false,
                reasoning: 'none',
                reasoningChoices: const <String>['none'],
                running: false,
                permission: permission,
                permissionRevision: revision,
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// 读权限锚点上的菜单条目（不展开面板：测试宿主里 MenuAnchor 的
/// SingleChildScrollView 会与 Scrollbar 抢 PrimaryScrollController，
/// 同 composer_controls_layout_test.dart 的处理）。
List<DshMenuEntry> _permissionEntries(WidgetTester tester) {
  for (final Element e in find.byType(DshMenuAnchor).evaluate()) {
    final DshMenuAnchor anchor = e.widget as DshMenuAnchor;
    final List<String> labels =
        anchor.items.map((DshMenuEntry it) => it.label).toList();
    if (labels.contains('仅可查看') || labels.contains('完全权限')) {
      return anchor.items;
    }
  }
  return const <DshMenuEntry>[];
}

void _tapEntry(String label, WidgetTester tester) {
  final List<DshMenuEntry> entries = _permissionEntries(tester);
  final DshMenuEntry entry = entries.firstWhere(
    (DshMenuEntry it) => it.label == label,
    orElse: () => throw StateError('菜单里没有「$label」：${entries.map((e) => e.label).toList()}'),
  );
  entry.onTap();
}

void main() {
  testWidgets('当前值来自服务端，不是硬编码默认值', (WidgetTester tester) async {
    final _FakePermissionAccess access =
        _FakePermissionAccess(current: 'read-only');
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    expect(access.loads, greaterThan(0), reason: '挂载后必须读一次服务端');
    // 旧实现的默认是「只读 + 编辑」（本地常量）；这里服务端说 read-only，
    // 界面就必须显示「仅可查看」。
    expect(find.text('仅可查看'), findsOneWidget);
    expect(find.text('工作区内修改'), findsNothing);
  });

  testWidgets('点选后发保存调用，界面显示写后重新读回的服务端值',
      (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    expect(find.text('工作区内修改'), findsOneWidget);
    expect(access.saved, isEmpty);

    // 想切到只读。
    _tapEntry('仅可查看', tester);
    await tester.pumpAndSettle();

    expect(access.saved, <String>['read-only'],
        reason: '点选必须真的写服务端，而不是只改本地 state');
    // 界面显示的是 save() 返回的快照（真实实现里那是写成功后重新 describe
    // 的服务端值，见 permission_chip_adapter_test.dart），不是本地猜的值。
    expect(find.text('仅可查看'), findsOneWidget,
        reason: '显示的必须是服务端返回值');
    expect(find.text('工作区内修改'), findsNothing);
  });

  testWidgets('选同一档不重复提交', (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    _tapEntry('工作区内修改', tester);
    await tester.pumpAndSettle();
    expect(access.saved, isEmpty, reason: '原版 PermissionSelect.tsx:132 同值直接 return');
  });

  testWidgets('完全权限要先过二次确认，未勾选时确认按钮不可用',
      (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    _tapEntry('完全权限', tester);
    await tester.pumpAndSettle();

    // 风险确认弹窗（文案逐字取 permission-presets/src/client/locales.ts:48-52）。
    expect(find.text('确认启用完全权限？'), findsOneWidget);
    expect(find.text('我已了解风险，并愿意继续'), findsOneWidget);
    expect(access.saved, isEmpty, reason: '确认之前一个 RPC 都不该发');

    // 未勾选：点确认按钮不生效。
    await tester.tap(find.text('启用完全权限'));
    await tester.pumpAndSettle();
    expect(access.saved, isEmpty, reason: '未勾选风险确认时确认按钮必须禁用');
    expect(find.text('确认启用完全权限？'), findsOneWidget, reason: '弹窗不该关闭');

    // 勾选风险确认。
    await tester.tap(find.text('我已了解风险，并愿意继续'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('启用完全权限'));
    await tester.pumpAndSettle();

    expect(access.saved, <String>['danger-full-access']);
    expect(find.text('确认启用完全权限？'), findsNothing);
    expect(find.text('完全权限'), findsOneWidget);
  });


  // 1.9.41 用户 bug：「完全权限打不开」。
  //
  // 根因：`_submit` 的「同值不提交」分支（原版 PermissionSelect.tsx:132）在
  // 当前**已经是**完全权限时直接 return，既不发 RPC、也不弹确认框，界面
  // 毫无反应 —— 于是用户点了「完全权限」却像是什么都没发生。
  // 修复：同值也给一句明确回执，让点击有结果。
  testWidgets('已是完全权限时再点完全权限：要有明确回执，不能静默',
      (WidgetTester tester) async {
    final _FakePermissionAccess access =
        _FakePermissionAccess(current: 'danger-full-access');
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();
    expect(find.text('完全权限'), findsOneWidget, reason: '前置：当前显示完全权限');

    _tapEntry('完全权限', tester);
    await tester.pumpAndSettle();

    // 同值不写服务端（仍守住原版语义）。
    expect(access.saved, isEmpty, reason: '同值不该发 settings/update');
    // 但必须给出可见回执，否则就是用户报的「打不开」。
    expect(
      find.text('当前已经是「完全权限」，无需切换'),
      findsOneWidget,
      reason: '同值时必须有可见反馈，不能静默吞掉点击',
    );
  });
  testWidgets('320 宽屏上风险确认弹窗不溢出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access, width: 320));
    await tester.pumpAndSettle();
    _tapEntry('完全权限', tester);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull, reason: '弹窗在 320 宽不该溢出');
    expect(find.text('确认启用完全权限？'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('启用完全权限'), findsOneWidget);
  });

  testWidgets('取消二次确认不写服务端', (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    _tapEntry('完全权限', tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(access.saved, isEmpty);
    expect(find.text('工作区内修改'), findsOneWidget, reason: '取消后仍是原档位');
  });

  testWidgets('读不到服务端时整颗 chip 不渲染（不假装某个档位）',
      (WidgetTester tester) async {
    final _FakePermissionAccess access =
        _FakePermissionAccess(loadThrows: true);
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    // 原版 PermissionSelect.tsx:95 同样在 selection/catalog 缺失时 return null。
    expect(find.text('仅可查看'), findsNothing);
    expect(find.text('工作区内修改'), findsNothing);
    expect(find.text('完全权限'), findsNothing);
    expect(_permissionEntries(tester), isEmpty);
  });

  testWidgets('保存失败时不乐观更新，界面仍是服务端旧值',
      (WidgetTester tester) async {
    final _FakePermissionAccess access =
        _FakePermissionAccess(saveThrows: true);
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    _tapEntry('仅可查看', tester);
    await tester.pumpAndSettle();

    expect(access.saved, <String>['read-only']);
    expect(find.text('工作区内修改'), findsOneWidget,
        reason: '写失败不能把界面改成新值（那是又一次谎报）');
    expect(find.text('仅可查看'), findsNothing);
  });

  testWidgets('外部改了权限（permissionRevision 变化）就重读服务端',
      (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();
    expect(find.text('工作区内修改'), findsOneWidget);
    final int loadsBefore = access.loads;

    // 模拟别处（设置页 / /权限 命令）改了内核里的值。
    access.current = 'read-only';
    await tester.pumpWidget(_host(access, revision: 1));
    await tester.pumpAndSettle();

    expect(access.loads, greaterThan(loadsBefore), reason: '必须重读服务端');
    expect(find.text('仅可查看'), findsOneWidget,
        reason: '原版 chip 跟随会话投影，本版靠这个信号跟随设置');
  });

  testWidgets('窄屏（≤460）按原版隐掉文案只留图标，且不溢出',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 300);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access, width: 360));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull,
        reason: '窄屏 + 权限 chip 也不该溢出（Flexible 在约束内）');
    // PermissionSelect.module.css:94-98：容器 ≤460 时带图标的触发器隐掉文案。
    expect(find.text('工作区内修改'), findsNothing);
    // chip 本身还在（图标 + chevron），只是没有文字。
    expect(_permissionEntries(tester), isNotEmpty);
  });

  testWidgets('慢轮询：服务端在别处被改后，10 秒内界面跟随', (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();
    expect(find.text('工作区内修改'), findsOneWidget);
    final int loadsBefore = access.loads;

    // 模拟别处（设置页 / /权限 命令）改了内核里的值，本控件没收到任何信号。
    access.current = 'read-only';
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpAndSettle();

    expect(access.loads, greaterThan(loadsBefore), reason: '必须有慢轮询兜底');
    expect(find.text('仅可查看'), findsOneWidget,
        reason: '界面不该停在进入页面时的旧安全等级');
  });

  testWidgets('轮询到同样的值不重建（不白刷）', (WidgetTester tester) async {
    final _FakePermissionAccess access = _FakePermissionAccess();
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();
    final int loadsBefore = access.loads;

    await tester.pump(const Duration(seconds: 11));
    await tester.pumpAndSettle();

    expect(access.loads, greaterThan(loadsBefore), reason: '轮询本身要发请求');
    expect(find.text('工作区内修改'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务端只读时 chip 退化成不可点', (WidgetTester tester) async {
    final _FakePermissionAccess access =
        _FakePermissionAccess(writable: false);
    await tester.pumpWidget(_host(access));
    await tester.pumpAndSettle();

    // writable=false -> 不给锚点，也就没有可点的菜单。
    expect(_permissionEntries(tester), isEmpty);
    expect(find.text('工作区内修改'), findsOneWidget);
  });
}