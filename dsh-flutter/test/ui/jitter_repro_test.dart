/// 复现「模型输出时画面跳动」：逐帧记录 scroll offset 与 maxScrollExtent。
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
  String? get sessionId => 's-test';

  void notifyForTest() => notifyListeners();

  int _chunk = 0;

  void startTurn() {
    foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    // 必须先有一条 user 行，对话区才会渲染出来（空会话显示空态，不是 ListView）。
    foldEventForTest(_ev('user/message', 2, <String, dynamic>{
      'role': 'user',
      'source': <String, dynamic>{'kind': 'user'},
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '请开始'  },
      ],
    }));
  }

  /// 追加一段正文（每段一行，模拟流式增长到多行）。
  void pushChunk(String text) {
    _chunk++;
    foldEventForTest(_ev('assistant/message', 10 + _chunk, <String, dynamic>{
      'turn': 1,
      'message': <String, dynamic>{
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': text},
        ],
      },
    }));
  }
}

Widget _host(DshClient client) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: ChatPage(baseUrl: 'http://127.0.0.1:1', token: 't', testClient: client),
    );

/// 逐帧采样：返回每帧的 (pixels, maxScrollExtent)。
class _Sampler {
  _Sampler(this.tester);
  final WidgetTester tester;
  final List<(double, double)> frames = <(double, double)>[];

  int skipped = 0;

  /// 每次现场取：控制器实例可能在 rebuild 中变化，缓存它会指向旧状态。
  void sample() {
    final Iterable<Element> els = find.byType(Scrollable).evaluate();
    for (final Element el in els) {
      final Scrollable w = el.widget as Scrollable;
      if (w.axisDirection != AxisDirection.down) continue;
      final ScrollController? c = w.controller;
      if (c == null || !c.hasClients) continue;
      final ScrollPosition p = c.position;
      frames.add((p.pixels, p.maxScrollExtent));
      return;
    }
    skipped += 1;
  }

  /// 每一帧里「离底部的距离」，是抖动最直观的度量。
  List<double> get gaps => <double>[
        for (final (double px, double max) in frames) max - px,
      ];
}

void main() {
  /// 建一个已有一轮起点 + 一屏正文的整页，返回 (client, sampler)。
  Future<(_SeedClient, _Sampler)> boot(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    // 行必须在 pumpWidget **之前**注入（否则首帧是空态 hero，列表建不出来）。
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    for (int i = 0; i < 6; i += 1) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    return (client, _Sampler(tester));
  }


/// 以 16ms 帧推进若干次，让匀速追赶把差距吃掉（1.9.44 起的跟随语义）。
Future<void> settleFollow(WidgetTester tester, int frames) async {
  for (int i = 0; i < frames; i += 1) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

  /// 灌一行并只推**一帧**（这一帧里 setState + layout + post-frame 全走完）。
  Future<void> pushOne(WidgetTester tester, _SeedClient c, _Sampler s, int i) async {
    c.pushChunk('第 $i 行文本内容，用来把高度堆起来。\n');
    c.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
    s.sample();
  }

  testWidgets('FIX: 内容增长不再瞬跳 —— 按 72px/s 匀速逐帧追赶并在若干帧后收敛',
      (WidgetTester tester) async {
    final (_SeedClient client, _Sampler s) = await boot(tester);

    // 先灌够内容产生可滚动范围（此时可能还在追赶，先让它贴底）。
    for (int i = 0; i < 20; i += 1) {
      await pushOne(tester, client, s, i);
    }
    await settleFollow(tester, 60);

    final ScrollController ctrl = _liveController(tester);
    final double before = ctrl.position.pixels;
    // 一帧内塞进一大段内容（暴涨）。
    for (int i = 20; i < 26; i += 1) {
      client.pushChunk('第 $i 行文本内容，用来把高度堆起来。\n');
    }
    client.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
    final double extent = ctrl.position.maxScrollExtent;
    final double afterOne = ctrl.position.pixels;
    // 1.9.44+：跟随速度**自适应**内容增长速度（min 72 / max 360 px/s），
    // 所以单帧位移的上限是「极限速度 × dt」，而不是固定 72px/s 的步长。
    final double stepMax = ChatPage.kFollowMaxPxPerSec * 0.016;
    final double stepMin = ChatPage.kFollowMinPxPerSec * 0.016;
    // 关键：暴涨后**不瞬跳**，一帧最多走一个极限步长（容许 1px 取整误差）。
    expect(extent - afterOne, greaterThan(1.0),
        reason: '内容暴涨后必须留下差距，而不是同帧贴底');
    expect(afterOne - before, lessThanOrEqualTo(stepMax + 1.0),
        reason: '单帧位移不得超过极限速度的一帧步长（否则又变成瞬跳）');
    expect(afterOne - before, greaterThanOrEqualTo(stepMin - 1.0),
        reason: '即便慢，也要有下限速度的位移');
    // 继续以 16ms 帧推进：每帧都在靠近，最终收敛到底部。
    int frames = 0;
    double last = afterOne;
    // 帧预算按**最慢**（min 速度）算：帧数 = gap / stepMin + 余量。
    final int budget = (extent - afterOne) ~/ stepMin.toInt() + 200;
    // 收敛判据：**每帧位移 ≤ 极限步长** + 最终贴底。不判「一帧恰好某步长」：
    // 这一帧里还会因为 Markdown 异步排版而增加内容，距离不保证单调，
    // 「速度有上限」才是要钉住的不变量。
    while (frames < budget) {
      await tester.pump(const Duration(milliseconds: 16));
      final double now = ctrl.position.pixels;
      expect(now - last, lessThanOrEqualTo(stepMax + 1.0),
          reason: '追赶期间单帧位移必须 ≤ 极限速度步长');
      last = now;
      frames += 1;
      if (ctrl.position.maxScrollExtent - now < 1.0) break;
    }

    expect(ctrl.position.maxScrollExtent - ctrl.position.pixels,
        lessThan(stepMax + 1.0),
        reason: '若干帧后必须收敛到底部（至少追到一帧步长之内）');
    // 再给几帧：完全贴底。
    await settleFollow(tester, 12);
    expect(ctrl.position.maxScrollExtent - ctrl.position.pixels,
        lessThan(stepMax + 1.0));
  });

  testWidgets('上翻后内容增长不再跟随（offset 不变）', (WidgetTester tester) async {
    final (_SeedClient client, _Sampler s) = await boot(tester);
    // 先灌够内容产生可滚动范围。
    for (int i = 0; i < 30; i += 1) {
      await pushOne(tester, client, s, i);
    }
    final ScrollController ctrl = _liveController(tester);
    expect(ctrl.position.maxScrollExtent, greaterThan(0));
    // 模拟用户上翻：直接跳到底部上方 200px，并让 _onScroll 更新 _awayFromBottom。
    ctrl.jumpTo(ctrl.position.maxScrollExtent - 200);
    await tester.pump();
    final double before = ctrl.position.pixels;
    // 继续流式增长：offset 必须**保持不动**（不被拉回底部）。
    for (int i = 30; i < 60; i += 1) {
      await pushOne(tester, client, s, i);
    }
    expect(ctrl.position.pixels, closeTo(before, 0.5),
        reason: '用户上翻后内容增长不该改变 offset');
  });

  testWidgets('回到底部后可恢复跟随', (WidgetTester tester) async {
    final (_SeedClient client, _Sampler s) = await boot(tester);
    for (int i = 0; i < 30; i += 1) {
      await pushOne(tester, client, s, i);
    }
    final ScrollController ctrl = _liveController(tester);
    ctrl.jumpTo(ctrl.position.maxScrollExtent - 200);
    await tester.pump();
    // 回到底部（模拟用户点「回到底部」按钮的行为）。
    ctrl.jumpTo(ctrl.position.maxScrollExtent);
    await tester.pump();
    for (int i = 30; i < 50; i += 1) {
      await pushOne(tester, client, s, i);
    }
    // 1.9.44：回到底部后是「自适应速度追赶」而不是瞬跳 —— 给足帧数让它收敛。
    // 逐帧记录追赶轨迹：证明「每帧位移受极限速度约束、若干帧后收敛」。
    final List<double> trace = <double>[];
    (tester.state<State<ChatPage>>(find.byType(ChatPage)) as dynamic)
        .traceFollowForTest((double px) => trace.add(px));
    // 帧预算按当前差距 + **最慢**速度（下限）算，保证一定够收敛。
    final double stepMin = ChatPage.kFollowMinPxPerSec * 0.016;
    final double stepMax = ChatPage.kFollowMaxPxPerSec * 0.016;
    final double gapNow = ctrl.position.maxScrollExtent - ctrl.position.pixels;
    await settleFollow(tester, (gapNow / stepMin).ceil() + 60);
    final ScrollPosition p = ctrl.position;
    if (trace.length > 2) {
      for (int k = 1; k < trace.length; k += 1) {
        expect(trace[k] - trace[k - 1], lessThanOrEqualTo(stepMax + 1.0),
            reason: '追赶快照逐帧位移必须 ≤ 极限速度步长');
      }
    }
    expect(p.maxScrollExtent - p.pixels, lessThan(1.0),
        reason: '回到底部后应恢复跟随并（匀速）收敛到贴底');
  });

  testWidgets('切「轨迹/统计」再切回：滚动位置恢复（不回归）', (WidgetTester tester) async {
    final (_SeedClient client, _Sampler s) = await boot(tester);
    for (int i = 0; i < 30; i += 1) {
      await pushOne(tester, client, s, i);
    }
    final ScrollController ctrl = _liveController(tester);
    ctrl.jumpTo(ctrl.position.maxScrollExtent - 150);
    await tester.pump();
    final double before = ctrl.position.pixels;
    // 切到「统计」再切回「对话」（view tab 通过 ChatPage 的公开方法或点击）。
    final State<ChatPage> st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    (st as dynamic).selectViewTabForTest(2);
    await tester.pump(const Duration(milliseconds: 50));
    (st as dynamic).selectViewTabForTest(0);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    final ScrollController after = _liveController(tester);
    expect(after.position.pixels, closeTo(before, 2.0),
        reason: '切视图回来应恢复原滚动位置，不能跳到顶部或底部');
  });

  testWidgets('短会话不贴底（仍顶部对齐）', (WidgetTester tester) async {
    final (_SeedClient client, _Sampler s) = await boot(tester);
    // 只灌一点，高度不足一屏。
    for (int i = 0; i < 2; i += 1) {
      await pushOne(tester, client, s, i);
    }
    final ScrollController ctrl = _liveController(tester);
    expect(ctrl.position.maxScrollExtent, 0.0,
        reason: '内容不足一屏时没有可滚范围，保持顶部对齐');
    expect(ctrl.position.pixels, 0.0);
  });
}

/// 现场取对话列表的控制器（实例可能随 rebuild 变化，别缓存）。
ScrollController _liveController(WidgetTester tester) {
  for (final Element el in find.byType(Scrollable).evaluate()) {
    final Scrollable w = el.widget as Scrollable;
    if (w.axisDirection != AxisDirection.down) continue;
    final ScrollController? c = w.controller;
    if (c != null && c.hasClients) return c;
  }
  throw StateError('没有找到对话列表的 ScrollController');
}