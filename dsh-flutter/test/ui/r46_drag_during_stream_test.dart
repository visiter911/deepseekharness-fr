/// 1.9.45 / 1.9.46：**流式输出期间无法上翻**。
///
/// 现象：模型在输出时手指上拖，列表拖不动 / 一松手又被拽回底部。
/// 根因（Flutter SDK）：跟随抖动每帧调 `ScrollPosition.jumpTo`，而
/// `ScrollPositionWithSingleContext.jumpTo` 会先 `goIdle()` →
/// `beginActivity(IdleScrollActivity)` → `_currentDrag?.dispose();
/// `_currentDrag = null`。Scrollable 的 drag 被置空后，同一次拖拽后续的
/// `_handleDragUpdate` 全是 no-op —— 用户的拖拽在累计越过 24px 脱离阈值之前
/// 就被下一帧追平位移掐死了。
///
/// 修复：手指一按下就停跟随（不等 24px 阈值），按压/拖拽期间一个 `jumpTo`
/// 都不发（`_followJump` 直接返回）。本文件钉住这两条。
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
  String? get sessionId => 's-drag';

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

ScrollController _controller(WidgetTester tester) {
  final Scrollable s =
      tester.widget<Scrollable>(find.byType(Scrollable).first);
  return s.controller!;
}

/// 灌够内容并推到可滚动状态。
Future<void> _seed(WidgetTester tester, _SeedClient client, int lines) async {
  for (int i = 0; i < lines; i += 1) {
    client.pushChunk('第 $i 行文本内容，用来把列表撑到可滚动。');
    client.notifyForTest();
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  testWidgets('流式输出时上拖：列表真的滚起来了，并脱离跟随', (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 16));
    await _seed(tester, client, 30);

    final ScrollController ctrl = _controller(tester);
    expect(ctrl.position.maxScrollExtent, greaterThan(200),
        reason: '前提：列表必须已经可滚动（否则拖动没有意义）');

    final double before = ctrl.position.pixels;
    // 手指按住 → 同一帧内**边拖边流式增长**：这正是 1.9.45 的场景。
    final TestGesture g = await tester.startGesture(
      tester.getCenter(find.byType(Scrollable).first),
    );
    for (int step = 0; step < 10; step += 1) {
      await g.moveBy(const Offset(0, 40)); // 上拖 40px/步
      client.pushChunk('拖动期间新来的第 $step 行内容，模拟流式增长。');
      client.notifyForTest();
      await tester.pump(const Duration(milliseconds: 16));
    }
    final double duringDrag = ctrl.position.pixels;
    await g.up();
    await tester.pump(const Duration(milliseconds: 16));
    final double afterUp = ctrl.position.pixels;

    // 1) 拖动真的生效：offset 至少上移了几百 px（旧实现是 0 或个位数）。
    expect(before - duringDrag, greaterThan(100),
        reason: '拖拽必须真正滚动（拖动期间位移 ${before - duringDrag}px；'
            '旧实现被每帧 jumpTo 掐死 → 接近 0）');
    // 2) 抬手后不被拽回底部：仍在离底足够远的位置。
    expect(ctrl.position.maxScrollExtent - afterUp, greaterThan(50),
        reason: '抬手后必须保持在上翻位置（不能被跟随拽回底部）');
    expect(afterUp, lessThanOrEqualTo(duringDrag + 1.0),
        reason: '抬手后不应再自动往下滚（跟随已解除）');
  });

  testWidgets('按下即停跟随（不等 24px 阈值）', (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..startTurn();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 16));
    await _seed(tester, client, 20);

    final ScrollController ctrl = _controller(tester);
    final State<ChatPage> st = tester.state<State<ChatPage>>(find.byType(ChatPage));
    final dynamic dyn = st;

    final double before = ctrl.position.pixels;
    final TestGesture g = await tester.startGesture(
      tester.getCenter(find.byType(Scrollable).first),
    );
    // 只按下、不拖动：跟随必须已经停下（旧实现在这里仍在每帧追平）。
    await tester.pump(const Duration(milliseconds: 16));
    expect(dyn.followFrameActiveForTest as bool, isFalse,
        reason: '手指按下后跟随驱动必须立刻停（不等 24px 阈值）');

    // 按住的同时**小幅上拖**（小于旧的 24px 脱离阈值）：多少都要算数。
    // 注意这里不再增长内容 —— 按住期间内容继续变高的话，用户相当于「停在原地
    // 被内容甩开」（离底本就超过 24px），抬手后继续保持上翻位置才是对的（见第一条）。
    await g.moveBy(const Offset(0, 12));
    await tester.pump(const Duration(milliseconds: 16));
    expect(ctrl.position.pixels, lessThan(before - 6.0),
        reason: '只拖 12px（< 24px 阈值）也必须真的动，且不被拽回');

    await g.up();
    await tester.pump(const Duration(milliseconds: 16));
    // 抬手后：只要已离底就**保持上翻、不被拽回**（本用例的前提就是拖动前
    // 画面还在追赶、离底数百 px）。
    expect(ctrl.position.maxScrollExtent - ctrl.position.pixels, greaterThan(50),
        reason: '抬手后应保持在用户的位置（不被跟随拽回底部）');

    // 反向确认「回到底部就恢复」：用户自己滑回底部后，跟随态解除。
    // （驱动此刻可能停表，因为已经贴底 —— 由下一次内容增长拉起，见下一条断言。）
    ctrl.jumpTo(ctrl.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(dyn.awayFromBottomForTest as bool, isFalse,
        reason: '回到底部后应解除上翻态（恢复跟随）');
    // 真·恢复跟随：再来内容时能被追上，而不是停在原地。
    // 帧预算按「当前差距 + 新增内容」算（速度自适应，上限 360px/s）；
    // 这里一次性灌入较多内容，给足帧再断言收敛。
    for (int i = 0; i < 30; i += 1) {
      client.pushChunk('回到底部后新来的第 $i 行内容。');
      client.notifyForTest();
      await tester.pump(const Duration(milliseconds: 16));
    }
    final double stepMin = ChatPage.kFollowMinPxPerSec * 0.016;
    final double gapAfterSeed = ctrl.position.maxScrollExtent - ctrl.position.pixels;
    final int guard = (gapAfterSeed / stepMin).ceil() + 300;
    for (int i = 0; i < guard; i += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      if (ctrl.position.maxScrollExtent - ctrl.position.pixels < 1.0) break;
    }
    expect(ctrl.position.maxScrollExtent - ctrl.position.pixels, lessThan(2.0),
        reason: '回到底部并解除上翻后，跟随必须真的追到贴底');
  });
}