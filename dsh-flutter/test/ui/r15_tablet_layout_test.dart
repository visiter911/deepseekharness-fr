/// r15：平板宽屏把会话侧栏做成**常驻左列**（窄屏仍是抽屉）。
///
/// 断点 [ChatMetrics.kTabletBreakpoint] = 900（整屏逻辑宽）：
///   320/360/600/840 → 抽屉（侧栏不占宽度、顶栏有侧栏按钮）
///   900/901/1024/1280 → 常驻（侧栏占 280、顶栏无侧栏按钮、内容列居中）
library;

import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/sliding_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 最小宿主：侧栏面板是一块有 key 的占位，内容列也有一块 key。
Widget _host({required bool persistent}) => MaterialApp(
  home: Scaffold(
    body: SlidingSidebar(
      persistent: persistent,
      panel: (_) => const ColoredBox(
        color: Color(0xFF224466),
        child: SizedBox.expand(key: ValueKey<String>('panel')),
      ),
      child: const ColoredBox(
        color: Color(0xFFEEEEEE),
        child: SizedBox.expand(key: ValueKey<String>('content')),
      ),
    ),
  ),
);

Future<void> _pump(WidgetTester tester, double width, {required bool persistent}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = Size(width, 800);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_host(persistent: persistent));
  await tester.pump();
}

void main() {
  group('常驻模式：侧栏真的让出宽度给内容列', () {
    for (final double width in <double>[900, 901, 1024, 1280]) {
      testWidgets('${width}px：侧栏 280 宽，内容列从 280 开始', (
        WidgetTester tester,
      ) async {
        await _pump(tester, width, persistent: true);
        final Rect panel = tester.getRect(find.byKey(const ValueKey<String>('panel')));
        final Rect content = tester.getRect(find.byKey(const ValueKey<String>('content')));
        expect(panel.width, ChatMetrics.kPersistentSidebarWidth);
        expect(panel.left, 0);
        // 关键：内容列**不与侧栏重叠**，且吃满剩余宽度。
        expect(content.left, ChatMetrics.kPersistentSidebarWidth);
        expect(content.width, width - ChatMetrics.kPersistentSidebarWidth);
        expect(tester.takeException(), isNull, reason: '不得溢出');
      });
    }
  });

  group('抽屉模式：行为与以前一致（侧栏不占宽）', () {
    for (final double width in <double>[320, 360, 600, 840]) {
      testWidgets('${width}px：内容列占满整屏、侧栏不可见', (
        WidgetTester tester,
      ) async {
        await _pump(tester, width, persistent: false);
        final Rect content = tester.getRect(find.byKey(const ValueKey<String>('content')));
        expect(content.left, 0);
        expect(content.width, width, reason: '抽屉模式下侧栏不占内容宽度');
        expect(find.byKey(const ValueKey<String>('panel')), findsNothing,
            reason: '未打开时侧栏不挂出');
        expect(tester.takeException(), isNull);
      });
    }
  });

  testWidgets('断点边界：899 / 900 的正负判定（kTabletBreakpoint=900）', (
    WidgetTester tester,
  ) async {
    expect(899 >= ChatMetrics.kTabletBreakpoint, isFalse);
    expect(900 >= ChatMetrics.kTabletBreakpoint, isTrue);
    // 900 屏上面的内容列宽度（metrics 公式不变：min(900-280,...) 走 width*0.64 夹取）。
    final ChatMetrics narrow = ChatMetrics.forWidth(900);
    final ChatMetrics content = ChatMetrics.forWidth(
      900 - ChatMetrics.kPersistentSidebarWidth,
    );
    expect(narrow.contentWidth, lessThanOrEqualTo(880));
    expect(content.contentWidth, lessThanOrEqualTo(880));
    expect(content.contentWidth, greaterThanOrEqualTo(320),
        reason: '900 屏常驻后内容列仍有可读宽度');
  });

  testWidgets('常驻模式下左缘横滑不再改变布局（没有抽屉可拉）', (
    WidgetTester tester,
  ) async {
    await _pump(tester, 1024, persistent: true);
    final Rect before = tester.getRect(find.byKey(const ValueKey<String>('content')));
    await tester.dragFrom(const Offset(2, 400), const Offset(300, 0));
    await tester.pump();
    final Rect after = tester.getRect(find.byKey(const ValueKey<String>('content')));
    expect(after, before, reason: '常驻模式下横滑不应改变内容列布局');
  });
}