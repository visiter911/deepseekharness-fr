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

  /// 灌一行并只推**一帧**（这一帧里 setState + layout + post-frame 全走完）。
  Future<void> pushOne(WidgetTester tester, _SeedClient c, _Sampler s, int i) async {
    c.pushChunk('第 $i 行文本内容，用来把高度堆起来。\n');
    c.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
    s.sample();
  }

  testWidgets('FIX: 关掉 post-frame 兜底后，内容增长仍同帧贴底', (WidgetTester tester) async {
    final (_SeedClient client, _Sampler s) = await boot(tester);
    // **关键**：禁用 post-frame 的 jumpTo 兜底 —— 若还能贴底，就证明是物理层
    // 在布局阶段（同一帧）校正的，而不是下一帧补位。
    final State<ChatPage> st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    (st as dynamic).disableFollowBottomFallbackForTest();

    int jumps = 0;
    double lastPixels = s.frames.isEmpty ? 0 : s.frames.last.$1;
    for (int i = 0; i < 40; i++) {
      await pushOne(tester, client, s, i);
      final (double px, double max) = s.frames.last;
      if ((px - lastPixels).abs() > 0.5) jumps += 1;
      lastPixels = px;
      // 每一帧末都必须贴底（gap 0），且此时**没有任何**额外的 pump。
      expect(max - px, lessThan(1.0),
          reason: '第 $i 段后必须当帧贴底（禁用 post-frame 兜底也不能有 gap）');
    }
    // ignore: avoid_print
    print('FIXED_JUMPS=$jumps (无兜底时仍贴底 -> 物理层同帧校正)');
    expect(jumps, greaterThan(0), reason: '内容确实在增长（贴底位置随之上移）');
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
    final ScrollPosition p = ctrl.position;
    expect(p.maxScrollExtent - p.pixels, lessThan(1.0),
        reason: '回到底部后应恢复跟随，继续贴底');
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