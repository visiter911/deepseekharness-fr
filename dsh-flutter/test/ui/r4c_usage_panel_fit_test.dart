/// 本轮用量面板的**视口夹紧**回归（真机 1.9.16 bug）。
///
/// bug：旧实现把 320 宽的面板以 `right: 0` 锚在触发器右缘，而触发器常在
/// 消息动作行靠左处 —— 面板左缘被推出屏幕，窄屏直接裁掉。
///
/// 这里断言「打开后始终完整在屏幕内」：左缘 >= 12、右缘 <= 视口宽 - 12，
/// 且不出 RenderFlex / 溢出。同时钉住原行为：再点按钮关闭、点标题关闭。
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

/// 把触发器放在指定位置：`left` / `right` 决定它靠在屏幕哪一侧。
///
/// 用 `tester.view.physicalSize` 把**真实视口**钉成 320/360 逻辑宽（设备像素比
/// 为 1），否则 Overlay 量到的是测试默认 800 宽视口，夹紧断言就失去意义。
Widget _host({required bool atLeft}) => MaterialApp(
  theme: buildDshTheme(Brightness.light),
  home: Scaffold(
    body: Align(
      alignment: atLeft ? Alignment.topLeft : Alignment.topRight,
      child: const Padding(
        padding: EdgeInsets.all(4),
        child: SizedBox(width: 28, child: TurnUsagePanel(usage: _usage)),
      ),
    ),
  ),
);

/// 打开面板并返回它的屏幕矩形。
Future<Rect> _openPanel(
  WidgetTester tester, {
  required double width,
  required bool atLeft,
  double height = 640,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = Size(width, height);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_host(atLeft: atLeft));
  await tester.pump();
  await tester.tap(find.byType(TurnUsagePanel));
  // 第一帧量尺寸，第二帧落位。
  await tester.pump();
  await tester.pump();
  return tester.getRect(find.byType(TurnUsageDialog));
}

void main() {
  group('面板落位纯函数 turnUsagePanelRect', () {
  const Size viewport320 = Size(320, 640);

  test('触发器在左缘：面板右移，左缘 >= 12', () {
    final Rect r = turnUsagePanelRect(
      anchor: const Rect.fromLTWH(4, 600, 28, 30),
      panelSize: const Size(296, 180),
      viewport: viewport320,
    );
    expect(r.left, greaterThanOrEqualTo(12));
    expect(r.right, lessThanOrEqualTo(320 - 12));
  });

  test('触发器在右缘：面板左移，右缘 <= 308', () {
    final Rect r = turnUsagePanelRect(
      anchor: const Rect.fromLTWH(288, 600, 28, 30),
      panelSize: const Size(296, 180),
      viewport: viewport320,
    );
    expect(r.left, greaterThanOrEqualTo(12));
    expect(r.right, lessThanOrEqualTo(308));
  });

  test('上方放不下时翻到触发器下方', () {
    final Rect r = turnUsagePanelRect(
      anchor: const Rect.fromLTWH(20, 20, 28, 30),
      panelSize: const Size(296, 180),
      viewport: viewport320,
    );
    expect(r.top, greaterThan(20 + 30), reason: '翻到下方');
    expect(r.bottom, lessThanOrEqualTo(640 - 12));
  });

  test('面板高于视口时顶边夹到 12（竖直不出屏）', () {
    final Rect r = turnUsagePanelRect(
      anchor: const Rect.fromLTWH(20, 500, 28, 30),
      panelSize: const Size(296, 700),
      viewport: viewport320,
    );
    expect(r.top, 12);
  });
});

group('打开后完整在屏幕内', () {
  for (final double width in <double>[320, 360]) {
    for (final bool atLeft in <bool>[true, false]) {
      testWidgets('宽 ${width.toInt()}、触发器在${atLeft ? '左' : '右'}侧', (WidgetTester tester) async {
        final Rect panel = await _openPanel(tester, width: width, atLeft: atLeft);
        expect(panel.left, greaterThanOrEqualTo(kTurnUsageViewportInset - 0.01));
        expect(panel.right, lessThanOrEqualTo(width - kTurnUsageViewportInset + 0.01));
        expect(panel.top, greaterThanOrEqualTo(0));
        expect(panel.bottom, lessThanOrEqualTo(640));
        expect(tester.takeException(), isNull, reason: '不溢出/不抛');
        // 明细内容仍在（不改内容）。
        expect(find.text('本轮用量'), findsOneWidget);
        expect(find.text('未缓存输入'), findsOneWidget);
      });
    }
  }
});

group('开关行为不变', () {
  testWidgets('再点按钮关闭', (WidgetTester tester) async {
    await _openPanel(tester, width: 320, atLeft: true);
    expect(find.byType(TurnUsageDialog), findsOneWidget);
    await tester.tap(find.byType(TurnUsagePanel));
    await tester.pump();
    expect(find.byType(TurnUsageDialog), findsNothing);
  });

  testWidgets('点标题关闭', (WidgetTester tester) async {
    await _openPanel(tester, width: 320, atLeft: true);
    await tester.tap(find.text('本轮用量'));
    await tester.pump();
    expect(find.byType(TurnUsageDialog), findsNothing);
  });

  testWidgets('点面板外关闭（新增）', (WidgetTester tester) async {
    await _openPanel(tester, width: 320, atLeft: true);
    // 触发器在左上角（4..32），面板在它下方；点面板之外的下半屏。
    await tester.tapAt(const Offset(160, 560));
    await tester.pump();
    expect(find.byType(TurnUsageDialog), findsNothing);
  });
});
}