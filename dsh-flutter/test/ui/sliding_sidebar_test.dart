/// 侧栏「按钮 / 横滑划出 + 内容虚化」的交互测试。
///
/// 背景：原先左侧是一条 56px 常驻 rail + Scaffold.drawer。用户要求撤掉常驻
/// rail，改成点按钮（或左缘右滑）才让侧栏划出，且划出时会话页虚化。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/sliding_sidebar.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// 把测试视口设成手机尺寸（320×640）。侧栏宽度按 MediaQuery 视口算，
/// 不设的话默认 800×600 会让 min(280, 视口-48) 一直取到上限 280。
void _phoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 造一个可测的宿主：侧栏内容是块可点区域，正文是另一块。
Widget _host({
  required GlobalKey<SlidingSidebarState> key,
  VoidCallback? onPanelTap,
}) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(
          body: SizedBox(
            width: 320,
            height: 640,
            child: SlidingSidebar(
              key: key,
              panel: (_) => GestureDetector(
                key: const ValueKey('panel-body'),
                onTap: onPanelTap,
                behavior: HitTestBehavior.opaque,
                child: Container(
                  key: const ValueKey('panel-fill'),
                  color: pal.bgBase,
                  alignment: Alignment.center,
                  child: const Text('侧栏内容'),
                ),
              ),
              child: Container(
                key: const ValueKey('content'),
                color: const Color(0xFFEEEEEE),
                alignment: Alignment.center,
                child: const Text('会话页'),
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// 设好手机视口再挂载宿主。
Future<void> _pumpHost(
  WidgetTester tester,
  GlobalKey<SlidingSidebarState> key,
) async {
  _phoneViewport(tester);
  await tester.pumpWidget(_host(key: key));
}

void main() {
  testWidgets('初始状态：侧栏不可见，内容占满宽度', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    await _pumpHost(tester, key);

    expect(key.currentState!.isOpen, isFalse);
    expect(find.text('侧栏内容'), findsNothing);
    expect(find.text('会话页'), findsOne);
    // 内容占满整宽（侧栏不再常驻，不占 56px 也不占 280px）。
    final Size content = tester.getSize(find.byKey(const ValueKey('content')));
    expect(content.width, 320);
  });

  testWidgets('点按钮：侧栏划出，虚化层盖住内容', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    await _pumpHost(tester, key);

    key.currentState!.open();
    await tester.pumpAndSettle();

    expect(key.currentState!.isOpen, isTrue);
    expect(find.text('侧栏内容'), findsOne);
    // 虚化靠 BackdropFilter 实现；打开后必须存在于树上。
    expect(find.byType(BackdropFilter), findsWidgets);

    final Size panel = tester.getSize(find.byKey(const ValueKey('panel-fill')));
    // 320 - 48 = 272，小于 280 的夹取上限。
    expect(panel.width, 272);
  });

  testWidgets('点遮罩：侧栏收起，虚化层消失', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    await _pumpHost(tester, key);

    key.currentState!.open();
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsWidgets);

    // 点面板右侧的内容区域（遮罩层）收起侧栏。
    await tester.tapAt(const Offset(310, 320));
    await tester.pumpAndSettle();

    expect(key.currentState!.isOpen, isFalse);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.text('侧栏内容'), findsNothing);
  });

  testWidgets('toggle 两次回到关闭态', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    await _pumpHost(tester, key);

    key.currentState!.toggle();
    await tester.pumpAndSettle();
    expect(key.currentState!.isOpen, isTrue);

    key.currentState!.toggle();
    await tester.pumpAndSettle();
    expect(key.currentState!.isOpen, isFalse);
  });

  testWidgets('左缘横滑：从小到大拖动，松手后判定开合', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    await _pumpHost(tester, key);

    // 从最左缘往右拖 200px（超过一半宽度）。
    await tester.dragFrom(const Offset(2, 320), const Offset(200, 0));
    await tester.pumpAndSettle();

    expect(key.currentState!.isOpen, isTrue);
    expect(find.text('侧栏内容'), findsOne);
  });

  testWidgets('打开状态下右滑收起', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    await _pumpHost(tester, key);

    key.currentState!.open();
    await tester.pumpAndSettle();

    await tester.dragFrom(const Offset(200, 320), const Offset(-200, 0));
    await tester.pumpAndSettle();

    expect(key.currentState!.isOpen, isFalse);
  });

  testWidgets('减少动效时不做长动画，直接到位', (WidgetTester tester) async {
    final GlobalKey<SlidingSidebarState> key = GlobalKey<SlidingSidebarState>();
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

    await _pumpHost(tester, key);
    key.currentState!.open();
    await tester.pump();

    // 一帧就到最终位置：不依赖 260ms 的缓动。
    expect(key.currentState!.isOpen, isTrue);
  });
}

