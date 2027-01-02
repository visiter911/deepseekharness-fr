/// 1.9.46 回归（freeze-think）：匀速跟随 Ticker 贴底后必须停表。
///
/// 1.9.44 起 `_smoothFollowTick` 在 gap<=0.5 时只 return 不 stop，Ticker 永远
/// active（自己每帧 scheduleFrame）→ 只要发生过一次流式，整个 app 永远 60fps
/// 空转（工具执行/空闲期间 hasScheduledFrame 恒真、耗电发热掉帧）。
/// 同时钉住停表后的两条恢复路径：
///   * 新内容到来（客户端通知）→ 重新拉起 Ticker 并追到底；
///   * 程序性 jumpTo 留下的越界回弹（BallisticScrollActivity）不能被 _onScroll
///     当成「用户上翻」，否则贴底停表后再也不会跟随。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) =>
    SessionEvent(type: type, seq: seq, time: 1000 + seq, data: data, raw: data);

class _SeedClient extends DshClient {
  _SeedClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  String? get sessionId => 's-follow-idle';

  void notifyForTest() => notifyListeners();

  int _n = 0;

  void startTurn() {
    foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
  }

  void endTurn() {
    foldEventForTest(_ev('turn/end', 2, <String, dynamic>{
      'turn': 1,
      'reason': <String, dynamic>{'kind': 'completed'},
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

ScrollController _controller(WidgetTester tester) {
  final Scrollable s = tester.widget<Scrollable>(find.byType(Scrollable).first);
  return s.controller!;
}

Future<void> _pushLines(WidgetTester tester, _SeedClient client, int from, int count) async {
  for (int i = 0; i < count; i++) {
    client.pushChunk('第 ${from + i} 行内容，用来把列表撑到可滚动并制造追赶差距。');
    client.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// 一直 pump 到贴底（或超帧预算）。
Future<bool> _pumpUntilBottom(WidgetTester tester, ScrollController ctrl,
    {int maxFrames = 1200}) async {
  for (int i = 0; i < maxFrames; i++) {
    if (ctrl.position.maxScrollExtent - ctrl.position.pixels <= 0.5) return true;
    await tester.pump(const Duration(milliseconds: 16));
  }
  return ctrl.position.maxScrollExtent - ctrl.position.pixels <= 0.5;
}

void main() {
  testWidgets('贴底后 Ticker 停表；空闲时不再排帧', (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 16));
    await _pushLines(tester, client, 0, 12);
    final ScrollController ctrl = _controller(tester);
    expect(ctrl.position.maxScrollExtent, greaterThan(100),
        reason: '前提：列表已经可滚动');
    expect(await _pumpUntilBottom(tester, ctrl), isTrue,
        reason: '流式后匀速追赶必须能追到底');
    // 再 pump 两帧让贴底那一帧的停表生效。
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    final dynamic st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    expect(st.followFrameActiveForTest as bool, isFalse,
        reason: '贴底后跟随 Ticker 必须停表（旧实现只 return 不 stop，永远 active）');
    // 收尾轮次 → 运行状态行/思考动画都消失，再给入场动画足够时间结束。
    client.endTurn();
    client.notifyForTest();
    for (int i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(st.followFrameActiveForTest as bool, isFalse,
        reason: '停表后不能被别的通知重新拉起成常驻 Ticker');
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '内容静止且贴底时不应再有帧在排队（旧实现 Ticker 每帧 scheduleFrame）');
    expect(tester.binding.transientCallbackCount, 0,
        reason: '没有常驻动画/Ticker 在跑');
  });

  testWidgets('贴底停表后新内容能重新拉起 Ticker 并追到底', (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 16));
    await _pushLines(tester, client, 0, 12);
    final ScrollController ctrl = _controller(tester);
    expect(await _pumpUntilBottom(tester, ctrl), isTrue);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    final dynamic st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    expect(st.followFrameActiveForTest as bool, isFalse, reason: '前提：已贴底停表');

    // 再来一段内容：通知 → 重新拉起 → 追到底。
    await _pushLines(tester, client, 100, 8);
    await tester.pump(const Duration(milliseconds: 32));
    expect(st.followFrameActiveForTest as bool, isTrue,
        reason: '新内容到来后跟随必须重新拉起');
    expect(await _pumpUntilBottom(tester, ctrl), isTrue,
        reason: '停表后重新拉起也必须能追到底');
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(st.followFrameActiveForTest as bool, isFalse, reason: '再次贴底后再次停表');
    expect(ctrl.position.maxScrollExtent - ctrl.position.pixels, lessThan(1.0));
  });

  testWidgets('程序性 jumpTo 的越界回弹不被当成用户上翻（停表后仍能跟随）',
      (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 16));
    await _pushLines(tester, client, 0, 12);
    final ScrollController ctrl = _controller(tester);
    expect(await _pumpUntilBottom(tester, ctrl), isTrue);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    final dynamic st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    expect(st.followFrameActiveForTest as bool, isFalse, reason: '前提：已贴底停表');

    // 模拟「回到底部按钮 / 切视图恢复」的程序性 jumpTo：会起一个回弹仿真。
    ctrl.jumpTo(ctrl.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(st.awayFromBottomForTest as bool, isFalse);
    // 继续增长：旧实现在这里被回弹仿真的 setPixels 把 gap>24 判成「用户上翻」。
    await _pushLines(tester, client, 200, 10);
    await tester.pump(const Duration(milliseconds: 32));
    expect(st.awayFromBottomForTest as bool, isFalse,
        reason: '程序性跳转后的回弹不是用户上翻，不能把跟随永久关掉');
    expect(await _pumpUntilBottom(tester, ctrl), isTrue,
        reason: '停表 + 程序性 jumpTo 之后，新内容仍必须被追到底');
  });
}
