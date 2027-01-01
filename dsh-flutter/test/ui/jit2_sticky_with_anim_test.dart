/// 第 4 点：真实 ChatPage 上，思考块展开并流式增长期间，贴底是否被反复拽动。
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
    foldEventForTest(_ev('user/message', 2, <String, dynamic>{
      'role': 'user',
      'source': <String, dynamic>{'kind': 'user'},
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': '请开始'},
      ],
    }));
  }
  /// 推一条带思考块 + 正文的 assistant 消息（模拟流式增长）。
  void pushChunk(String reasoning, String text) {
    _chunk++;
    foldEventForTest(_ev('assistant/message', 10 + _chunk, <String, dynamic>{
      'turn': 1,
      'message': <String, dynamic>{
        'content': <Map<String, dynamic>>[
          if (reasoning.isNotEmpty)
            <String, dynamic>{'type': 'reasoning', 'text': reasoning},
          <String, dynamic>{'type': 'text', 'text': text},
        ],
      },
    }));
  }
}

Widget _host(DshClient c) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: ChatPage(baseUrl: 'http://127.0.0.1:1', token: 't', testClient: c),
    );

ScrollController _live(WidgetTester tester) {
  for (final Element el in find.byType(Scrollable).evaluate()) {
    final Scrollable w = el.widget as Scrollable;
    if (w.axisDirection != AxisDirection.down) continue;
    final ScrollController? c = w.controller;
    if (c != null && c.hasClients) return c;
  }
  throw StateError('no controller');
}

void main() {
  testWidgets('MEASURE: 思考块展开+流式增长期间贴底是否反复拽动', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    for (int i = 0; i < 6; i += 1) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    final ScrollController ctrl = _live(tester);
    // 先灌一些正文把列表撑到可滚动。
    for (int i = 0; i < 20; i += 1) {
      client.pushChunk('', '正文第 $i 行\n');
      client.notifyForTest();
      await tester.pump(const Duration(milliseconds: 16));
    }

    // 展开思考块：点「思考」行。
    final Finder think = find.textContaining('思考');
    if (think.evaluate().isNotEmpty) {
      await tester.tap(think.first);
      await tester.pump(const Duration(milliseconds: 16));
    }

    final List<double> px = <double>[];
    final List<double> maxes = <double>[];
    for (int i = 0; i < 30; i += 1) {
      client.pushChunk('思考第 $i 行内容，会长高。\n', '正文第 ${20 + i} 行\n');
      client.notifyForTest();
      await tester.pump(const Duration(milliseconds: 16));
      if (ctrl.hasClients) {
        px.add(ctrl.position.pixels);
        maxes.add(ctrl.position.maxScrollExtent);
      }
    }
    int reversals = 0;
    for (int i = 1; i < px.length; i += 1) {
      if (px[i] < px[i - 1] - 0.5) reversals += 1;
    }
    // ignore: avoid_print
    print('PIX_SAMPLE=${px.take(12).map((d) => d.toStringAsFixed(1)).join(",")}');
    // ignore: avoid_print
    print('MAX_SAMPLE=${maxes.take(12).map((d) => d.toStringAsFixed(1)).join(",")}');
    // ignore: avoid_print
    print('REVERSALS=$reversals / ${px.length}');

    // **断言**（不是纯观察）：思考块展开并持续长高期间，贴底不得反复拽动。
    expect(px, isNotEmpty, reason: '必须真的采到样本');
    expect(reversals, 0,
        reason: '贴底过程中位移出现 $reversals 次回退（应对 AnimatedSize 追高误触）');
    // 且确实贴底：末尾 pixels 与 maxScrollExtent 相等。
    expect(px.last, closeTo(maxes.last, 1.0), reason: '帧末应贴底');
    // 内容确实在长高（否则「0 次回退」没有意义）。
    expect(maxes.last, greaterThan(maxes.first + 100),
        reason: 'maxScrollExtent 只涨了 ${maxes.last - maxes.first}px，样本不足');
    // 逐帧都贴底：每个采样点 pixels 与 maxScrollExtent 相差不超过 1px。
    for (int i = 0; i < px.length; i += 1) {
      expect(px[i], closeTo(maxes[i], 1.0), reason: '第 $i 帧未贴底');
    }
  });
}
