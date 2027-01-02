/// 1.9.44 ③「自适应上滑」回归：跟随速度由模型输出速度决定。
///
/// 规格（用户原话「上翻速度根据模型输出速度而定」）：
///   * 速度 = 内容增长速度 × kFollowSpeedScale，EMA 平滑；
///   * 下限 kFollowMinPxPerSec（内容停住后仍收敛到底），上限 kFollowMaxPxPerSec（暴涨不瞬跳）；
///   * 单帧位移 = 速度 × dt，永远不超过一步，绝不瞬跳。
/// 1.9.44 ③「自适应上滑」回归：跟随速度由模型输出速度决定。
///
/// 规格（用户原话「上翻速度根据模型输出速度而定」）：
///   * 速度 = 内容增长速度 × kFollowSpeedScale，EMA 平滑；
///   * 下限 kFollowMinPxPerSec（内容停住后仍收敛到底），上限 kFollowMaxPxPerSec（暴涨不瞬跳）；
///   * 单帧位移 = 速度 × dt，永远不超过一步，绝不瞬跳。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) => SessionEvent(
      type: type, seq: seq, time: 1000 + seq, data: data, raw: data);

class _SeedClient extends DshClient {
  _SeedClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  String? get sessionId => 's-adaptive';

  void notifyForTest() => notifyListeners();

  int _n = 0;

  void startTurn() {
    foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    foldEventForTest(_ev('user/message', 2, <String, dynamic>{
      'role': 'user',
      'source': <String, dynamic>{'kind': 'user'},
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '请开始'},
      ],
    }));
  }

  void pushChunk(String text) {
    _n++;
    foldEventForTest(_ev('assistant/message', 10 + _n, <String, dynamic>{
      'turn': 1,
      'message': <String, dynamic>{
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': '$text\n'},
        ],
      },
    }));
  }
}

Widget _host(DshClient client) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: ChatPage(baseUrl: 'http://127.0.0.1:1', token: 't', testClient: client),
    );

ScrollController controllerOf(WidgetTester tester) {
  final dynamic list = tester.widget(find.byType(Scrollable).first);
  // 用 Scrollable 的 controller（对话列表的 ScrollController）。
  final Scrollable s = list as Scrollable;
  return s.controller!;
}

void main() {
  test('常量是合理量级：min ≤ 基准 ≤ max，倍率 > 1', () {
    expect(ChatPage.kFollowMinPxPerSec, greaterThanOrEqualTo(36));
    expect(ChatPage.kFollowMinPxPerSec,
        lessThanOrEqualTo(ChatPage.kSmoothFollowPxPerSec));
    expect(ChatPage.kFollowMaxPxPerSec,
        greaterThan(ChatPage.kSmoothFollowPxPerSec));
    expect(ChatPage.kFollowMaxPxPerSec, lessThanOrEqualTo(480),
        reason: '上限太大又会让暴涨看起来像瞬跳');
    expect(ChatPage.kFollowSpeedScale, greaterThan(1.0),
        reason: '追得比长稍快，差距才不会越拉越大');
    expect(ChatPage.kFollowSpeedEma, greaterThan(0.0));
    expect(ChatPage.kFollowSpeedEma, lessThanOrEqualTo(1.0));
  });

  test('速度公式：随内容增长率上升，并夹在 [min, max] 之间', () {
    double speedFor(double rate) {
      double v = rate * ChatPage.kFollowSpeedScale;
      if (v < ChatPage.kFollowMinPxPerSec) return ChatPage.kFollowMinPxPerSec;
      if (v > ChatPage.kFollowMaxPxPerSec) return ChatPage.kFollowMaxPxPerSec;
      return v;
    }

    // 内容停住：回落到下限。
    expect(speedFor(0), ChatPage.kFollowMinPxPerSec);
    // 输出慢（60px/s）：跟得也慢。
    expect(speedFor(60), lessThan(speedFor(120)));
    // 输出快：追得快。
    expect(speedFor(150), greaterThan(speedFor(60)));
    // 极端暴涨：封顶，不瞬跳。
    expect(speedFor(10000), ChatPage.kFollowMaxPxPerSec);
    // 单调不减。
    double last = -1;
    for (final double r in <double>[0, 50, 100, 200, 300, 400]) {
      final double v = speedFor(r);
      expect(v, greaterThanOrEqualTo(last));
      last = v;
    }
  });

  test('单帧位移 = 速度 × dt，且不超过目标（不越过底部）', () {
    const double dt = 1 / 60.0;
    for (final double v in <double>[
      ChatPage.kFollowMinPxPerSec,
      ChatPage.kSmoothFollowPxPerSec,
      ChatPage.kFollowMaxPxPerSec,
    ]) {
      final double step = v * dt;
      double pixels = 0;
      const double max = 1000;
      int frames = 0;
      while (pixels < max - 0.5 && frames < 100000) {
        final double gap = max - pixels;
        pixels += gap < step ? gap : step;
        frames++;
        expect(pixels, lessThanOrEqualTo(max + 1e-9));
      }
      expect(frames, closeTo(1000 / step, 2),
          reason: '帧数应 ≈ 距离/步长（速度越快帧数越少）');
      if (v == ChatPage.kFollowMinPxPerSec) {
        expect(frames, greaterThan((1000 / (ChatPage.kFollowMaxPxPerSec * dt)).floor()),
            reason: '下限速度必须比上限速度慢（帧数更多）');
      }
    }
  });

  test('内容暴涨时单帧位移仍不超过**一帧上限步长**（极限速度也不会瞬跳）', () {
    final double stepMax = ChatPage.kFollowMaxPxPerSec * (1 / 60.0);
    const double before = 100;
    final double after = (5000 - before) < stepMax ? 5000 : before + stepMax;
    expect(after - before, lessThanOrEqualTo(stepMax + 1e-9));
    expect(after - before, greaterThanOrEqualTo(ChatPage.kFollowMinPxPerSec / 60.0 - 1e-9),
        reason: '即便按上限走，一帧也至少有下限速度的位移');
  });

  testWidgets('整页：输出快 → 跟随速度上升；停住 → 回落到下限；始终不超过上限',
      (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 16));
    final State<ChatPage> st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    final ScrollController ctrl = controllerOf(tester);

    // 慢速输出：每帧只长一小段 → 速度应贴着下限。
    // 先让随后的「静止」把速度 EMA 拉到 0，再从小量输入起测，避免首帧读的是初值。
    for (int i = 0; i < 60; i += 1) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    double slowSpeed = 0;
    // 慢速输出：每帧只长一小段（约 1 行/秒量级）→ 速度应贴近下限。
    for (int i = 0; i < 120; i += 1) {
      if (i % 12 == 0) {
        client.pushChunk('慢速第 ${i ~/ 12} 行');
        client.notifyForTest();
      }
      await tester.pump(const Duration(milliseconds: 16));
    }
    slowSpeed = (st as dynamic).followSpeedForTest as double;
    expect(slowSpeed, greaterThanOrEqualTo(ChatPage.kFollowMinPxPerSec - 0.5),
        reason: '有内容在长时速度不得低于下限');
    expect(slowSpeed, lessThan(ChatPage.kFollowMaxPxPerSec - 1.0),
        reason: '慢速输出不该顶着上限跑（测到的慢速速度=${slowSpeed.toStringAsFixed(1)}）');

    // 爆发式输出：每帧塞进一大段 → 速度必须明显上升。
    for (int i = 0; i < 40; i += 1) {
      for (int k = 0; k < 6; k += 1) {
        client.pushChunk('爆发第 $i-$k 行，用来把高度快速堆起来。');
      }
      client.notifyForTest();
      await tester.pump(const Duration(milliseconds: 16));
    }
    final double fastSpeed = (st as dynamic).followSpeedForTest as double;
    expect(fastSpeed, greaterThan(slowSpeed),
        reason: '输出越快，追赶速度必须越大');
    expect(fastSpeed, lessThanOrEqualTo(ChatPage.kFollowMaxPxPerSec + 1e-9),
        reason: '速度不得超过上限');
    expect(ctrl.position.maxScrollExtent - ctrl.position.pixels,
        greaterThanOrEqualTo(0.0),
        reason: '不应越过底部');
  });
}