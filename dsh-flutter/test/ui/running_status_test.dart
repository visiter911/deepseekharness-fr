/// 运行状态行（「深度求索中，用时 N 秒」）的行为证据。
///
/// 对应桌面版 `RunningStatus.tsx`：发送后底部出现一行
/// 「鲸鱼尾巴 + 深度求索中，用时 N 秒 ···」。
/// 这里钉四件容易回归的事：
///   1) 有 startTime 时显示带时长的文案，且结尾是原版那三个点；
///   2) 没 startTime 时不编造时长；
///   3) holding 为真时整行不渲染；
///   4) 时长会随时间推进而增长（不是冻在首帧）。
library;

import 'package:dsh_flutter/ui/running_status.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('有 startTime 时显示「深度求索中，用时 N 秒 ···」', (tester) async {
    final start = DateTime.now().subtract(const Duration(seconds: 4));
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: RunningStatus(startTime: start))),
    );
    await tester.pump();

    expect(find.textContaining('深度求索中'), findsOneWidget);
    expect(find.textContaining('用时'), findsOneWidget);
    expect(find.textContaining('秒'), findsOneWidget);
    // 原版文案结尾就是这三个点（`chat.deepDivingFor`）。
    expect(find.textContaining('···'), findsOneWidget);
  });

  testWidgets('没有 startTime 时只显示基础文案（不带时长）', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: RunningStatus(startTime: null))),
    );
    await tester.pump();

    expect(find.textContaining('深度求索中'), findsOneWidget);
    expect(find.textContaining('用时'), findsNothing,
        reason: '没开始时间就不该编一个时长出来');
  });

  testWidgets('holding 为真时整行不渲染（不占高度）', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RunningStatus(startTime: DateTime.now(), holding: true),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('深度求索中'), findsNothing);
  });

  // 时长口径：纯函数直接钉，不依赖时钟。
  //
  // 为什么不在 widget 测试里推进时间：Flutter test 的 `pump(Duration)` 只推进
  // 测试时钟，`DateTime.now()` 仍是真实墙上时间，秒数不会跟着变 —— 那样写出来
  // 的断言只会永远相等，测不出任何东西。所以要钉的是**格式化口径**。
  test('时长口径：不足 1 秒按 1 秒，满 60 秒转分钟', () {
    // 原版 `Math.max(1000, ...)`：刚发出那一刻显示「1秒」而不是「0秒」。
    expect(formatRunDuration(Duration.zero), '1秒');
    expect(formatRunDuration(const Duration(milliseconds: 500)), '1秒');
    expect(formatRunDuration(const Duration(seconds: 1)), '1秒');
    expect(formatRunDuration(const Duration(seconds: 4)), '4秒');
    expect(formatRunDuration(const Duration(seconds: 59)), '59秒');
    expect(formatRunDuration(const Duration(seconds: 60)), '1分');
    expect(formatRunDuration(const Duration(seconds: 61)), '1分1秒');
    expect(formatRunDuration(const Duration(seconds: 125)), '2分5秒');
  });
}
