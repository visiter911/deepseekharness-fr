/// r12 回归：用量浮窗的**定位**（用户 1.9.35 反馈「位置有点问题」）。
///
/// 复现过的问题（修前实测数值）：
///   * 360 屏上面板被量成 336、1024 屏上量成 1000（`_MeasureSize` 读
///     `constraints.biggest`），面板被撑到整行宽；
///   * 打开后第一帧面板画在视口顶端 (12,12) 才跳到位；
///   * 打开后滚动，面板不跟随触发器；
///   * 触发器靠左时面板右缘对齐，看起来“飘在屏幕中间”。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/turn_usage.dart';
import 'package:dsh_flutter/ui/turn_usage_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const TurnTokenUsage _usage = TurnTokenUsage(
  uncachedInputTokens: 1200,
  outputTokens: 300,
  totalTokens: 1500,
);

Widget _host({required bool atLeft, ScrollController? ctl}) => MaterialApp(
  theme: buildDshTheme(Brightness.light),
  home: Scaffold(
    body: ListView(
      controller: ctl,
      children: <Widget>[
        const SizedBox(height: 900),
        Align(
          alignment: atLeft ? Alignment.centerLeft : Alignment.centerRight,
          child: const Padding(
            padding: EdgeInsets.all(4),
            child: SizedBox(width: 28, child: TurnUsagePanel(usage: _usage)),
          ),
        ),
        const SizedBox(height: 900),
      ],
    ),
  ),
);

ScrollController? gScroll;

Future<void> _pumpHost(
  WidgetTester tester, {
  bool atLeft = false,
  double width = 360,
  double height = 640,
}) async {
  gScroll = ScrollController();
  addTearDown(gScroll!.dispose);
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = Size(width, height);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_host(atLeft: atLeft, ctl: gScroll));
  await tester.pump();
}

/// 把触发器滚到屏幕**中下部**（正常的“消息末尾动作行”位置）。
///
/// 精确跳转而不是拖：触发器必须停在 y≈300（下半屏、上方放得下面板），
/// 否则“面板在上方还是下方”“滚动时跟不跟随”都没有区分力。列表顶部有
/// 900 高的占位，所以 offset 900 正好把触发器顶端推到 y≈300。
Future<void> _scrollTriggerIntoView(WidgetTester tester) async {
  gScroll!.jumpTo(900);
  await tester.pump();
  await tester.pump();
}
Future<Rect> _open(WidgetTester tester) async {
  await tester.tap(find.byType(TurnUsagePanel));
  // 一帧量尺寸（不可见），一帧落位。
  await tester.pump();
  await tester.pump();
  return tester.getRect(find.byType(TurnUsageDialog));
}

void main() {
  testWidgets('手机 360：面板宽度 <= 320（不再被撑成整行宽）', (
    WidgetTester tester,
  ) async {
    await _pumpHost(tester);
    await _scrollTriggerIntoView(tester);
    final Rect panel = await _open(tester);
    expect(panel.width, lessThanOrEqualTo(kTurnUsagePanelWidth + 0.5),
        reason: '修前实测 336；面板宽必须 <= 320');
    expect(panel.width, greaterThan(0));
    // 左右都在视口内。
    expect(panel.left, greaterThanOrEqualTo(12 - 0.5));
    expect(panel.right, lessThanOrEqualTo(360 - 12 + 0.5));
  });

  testWidgets('平板 1024：面板宽度 <= 440（不再被撑成满屏）', (
    WidgetTester tester,
  ) async {
    await _pumpHost(tester, width: 1024, height: 1366);
    await _scrollTriggerIntoView(tester);
    final Rect panel = await _open(tester);
    expect(panel.width, lessThanOrEqualTo(kTurnUsagePanelWidthWide + 0.5),
        reason: '修前实测 1000；面板宽必须 <= 440');
  });

  testWidgets('首帧：面板不会先出现在视口顶端 (12,12) 再跳', (
    WidgetTester tester,
  ) async {
    await _pumpHost(tester);
    await _scrollTriggerIntoView(tester);
    final Rect trigger = tester.getRect(find.byType(TurnUsagePanel));
    await tester.tap(find.byType(TurnUsagePanel));
    // 逐帧抓：任何已可见的面板帧都不允许贴视口顶部。
    final List<Rect> frames = <Rect>[];
    for (int i = 0; i < 6; i += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      final Finder panel = find.byType(TurnUsageDialog);
      if (panel.evaluate().isEmpty) continue;
      frames.add(tester.getRect(panel));
    }
    expect(frames, isNotEmpty);
    for (final Rect r in frames) {
      expect((r.top - 12).abs() < 0.5, isFalse,
          reason: '出现了贴视口顶部的面板帧（用户会看到“跳一下”）：$r');
    }
    // 触发器在下半屏 → 面板必须在它上方（空间够）。
    if (trigger.top > 320) {
      expect(frames.last.top, lessThan(trigger.top),
          reason: '面板应在触发器上方：panel=${frames.last} trigger=$trigger');
    }
  });

  testWidgets('打开后滚动：面板跟随触发器移动（锚点重测）', (
    WidgetTester tester,
  ) async {
    await _pumpHost(tester);
    await _scrollTriggerIntoView(tester);
    final Rect triggerBefore = tester.getRect(find.byType(TurnUsagePanel));
    final Rect panelBefore = await _open(tester);

    // 打开状态下列表滚动（触发器在屏幕上移动）。
    // 注意：浮层的“点外关闭”遮罩铺满视口，会吃掉 `drag` 手势 —— 直接驱动
    // controller，等价于用键盘/滚轮/惯性滚动改变位置。
    gScroll!.jumpTo(gScroll!.offset - 120);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump();

    final Rect triggerAfter = tester.getRect(find.byType(TurnUsagePanel));
    final Rect panelAfter = tester.getRect(find.byType(TurnUsageDialog));
    final double triggerMoved = triggerAfter.top - triggerBefore.top;
    expect(triggerMoved.abs(), greaterThan(20),
        reason: '前置条件：触发器确实在屏幕上移动了');
    expect((panelAfter.top - panelBefore.top), closeTo(triggerMoved, 1.0),
        reason: '面板必须跟随触发器：trigger 移动 $triggerMoved，'
            'panel 移动 ${panelAfter.top - panelBefore.top}');
  });

  testWidgets('触发器靠左（360）：面板左缘贴触发器左缘，不再居中漂浮', (
    WidgetTester tester,
  ) async {
    await _pumpHost(tester, atLeft: true);
    await _scrollTriggerIntoView(tester);
    final Rect trigger = tester.getRect(find.byType(TurnUsagePanel));
    final Rect panel = await _open(tester);
    // 原版 `left: max(12px, anchor(left))`：左缘对齐，但不越过视口内边距。
    final double expected = trigger.left < 12 ? 12.0 : trigger.left;
    expect(panel.left, closeTo(expected, 0.5),
        reason: 'panel.left=${panel.left} trigger.left=${trigger.left} '
            '（期望 max(12, trigger.left)=$expected）');
    // 关键：不再右缘对齐 —— 旧实现在这里会把面板推到 x≈12..348 的居中位置。
    expect(panel.right, isNot(closeTo(360 - 12, 0.5)),
        reason: '右缘贴视口右缘 = 又变回“居中漂浮”');
  });

  testWidgets('触发器靠右（360）：面板被右缘夹紧，不出屏', (
    WidgetTester tester,
  ) async {
    await _pumpHost(tester, atLeft: false);
    await _scrollTriggerIntoView(tester);
    final Rect panel = await _open(tester);
    expect(panel.right, lessThanOrEqualTo(360 - 12 + 0.5));
    expect(panel.left, greaterThanOrEqualTo(12 - 0.5));
  });
}