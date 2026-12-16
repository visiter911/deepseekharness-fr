/// 设置 → 插件管理 →「打开插件页」：点击必须真的跳到插件页。
///
/// 1.9.23 真机：点卡片无反应。根因是 `settings_page.dart` 构造 PluginsSection
/// 时没传 `onOpenPlugins`（null），于是 onTap 走到「请从侧边栏打开插件页」
/// 的 SnackBar 分支 —— 但那个 SnackBar 在不带 ScaffoldMessenger 的上下文里
/// 静默失败（`maybeOf` 返回 null），用户什么也看不到。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/plugins_section.dart';
import 'package:dsh_flutter/ui/plugins_page.dart';
import 'package:dsh_flutter/ui/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 原版调色板从主题里取（`DshPalette.of(context)`），测试同样走这条。
Widget _host({required Widget Function(DshPalette pal) build}) => MaterialApp(
  theme: buildDshTheme(Brightness.light),
  home: Builder(
    builder: (BuildContext context) {
      final DshPalette pal = DshPalette.of(context);
      return Scaffold(body: SizedBox(width: 360, child: build(pal)));
    },
  ),
);

void main() {
  testWidgets('注入 onOpenPlugins：点卡片即回调（不再走兜底提示）', (WidgetTester tester) async {
    int opened = 0;
    await tester.pumpWidget(_host(
      build: (DshPalette pal) => PluginsSection(
        pal: pal,
        client: DshClient(baseUrl: 'http://127.0.0.1:1'),
        onOpenPlugins: () => opened++,
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('打开插件页'), findsOneWidget);
    await tester.tap(find.text('打开插件页'));
    await tester.pumpAndSettle();
    expect(opened, 1, reason: '点击必须触发跳转回调');
  });

  testWidgets('未注入回调：给出可见反馈（不能点了毫无反应）', (WidgetTester tester) async {
    await tester.pumpWidget(_host(
      build: (DshPalette pal) => PluginsSection(
        pal: pal,
        client: DshClient(baseUrl: 'http://127.0.0.1:1'),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开插件页'));
    await tester.pumpAndSettle();
    expect(find.text('请从侧边栏打开插件页'), findsOneWidget);
  });

  testWidgets('设置页真实接线：点「打开插件页」→ 设置关闭并进插件页', (WidgetTester tester) async {
    final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: SettingsPage(client: client),
    ));
    await tester.pumpAndSettle();
    // 左侧导航选「插件管理」→ 内容区出现跳转卡。
    await tester.tap(find.text('插件管理').first);
    await tester.pumpAndSettle();
    expect(find.text('打开插件页'), findsOneWidget);
    await tester.tap(find.text('打开插件页'));
    await tester.pumpAndSettle();
    // 原版是 close() + openPlugins()：设置页退出，插件页成为当前页。
    expect(find.byType(SettingsPage), findsNothing, reason: '设置页应已关闭');
    expect(find.byType(PluginsPage), findsOneWidget, reason: '应已进入插件页');
    expect(find.text('请从侧边栏打开插件页', skipOffstage: false), findsNothing);
  });
}