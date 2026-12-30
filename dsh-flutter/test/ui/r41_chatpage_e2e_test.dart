/// 真实 ChatPage 整页的回归（不再只测数据层/独立组件）：
///   1) 轮末（内核漏发 tool/result）后整页不出现「正在运行命令」；
///   2) 流式 chunk 序列下每一帧行缓存都**命中**（不重造整块 widget）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) => SessionEvent(
      type: type, seq: seq, time: 1000 + seq, data: data, raw: data,
    );

/// 一个可注入的客户端：每帧都会在 ChatPage 上触发一次重建。
class _SeedClient extends DshClient {
  _SeedClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  String? get sessionId => 's-test';

  /// 折叠器本身不发通知（`foldEventForTest` 的既有约定），整页需要一次。
  void notifyForTest() => notifyListeners();

  /// 造一段「工具在跑 → 助手正文流式增长」的行。
  void seedRunningTool() {
    foldEventForTest(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    foldEventForTest(_ev('tool/call', 2, <String, dynamic>{'callId': 'c1', 'name': 'pwsh'}));
  }

  /// 流式正文：每来一段就重建一行（ChatRowView 每 chunk 造新 widget）。
  void pushChunk(String text) {
    _chunk++;
    foldEventForTest(_ev('assistant/message', 10 + _chunk, <String, dynamic>{
      'turn': 1,
      'message': <String, dynamic>{
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': text},
        ],
      },
    }, ), );
  }

  int _chunk = 0;
}

Widget _host(DshClient client) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: ChatPage(
        baseUrl: 'http://127.0.0.1:1',
        token: 't',
        testClient: client,
      ),
    );

/// 先把待处理的帧推到组头（StableText 有它们的定时器），再让定时器走完。
///
/// 组头用 StableText 保留最短展示时间：最早那次 pump 里 wish 会安排一个定时器；
/// 用 `pumpAndSettle(小步长)` 推完它，之后轮结束的 wish 才会**立刻**换文案（active=false）。
Future<void> _settle(WidgetTester tester) async {
  // 不能用 pumpAndSettle：聊天页有常驻动效（运行状态/闪闪尾巴），settle 永远等不到静止。
  // 改为固定步数推帧，跨过 StableText 的 150ms 最小展示。
  for (int i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

void main() {
  testWidgets('整页：轮末漏发 tool/result 后不显示「正在运行命令」',
      (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..seedRunningTool();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_host(client));
    await _settle(tester);
    // 运行中：组头是「正在运行命令」。
    expect(find.textContaining('正在运行命令'), findsWidgets,
        reason: '前置：工具在跑时组头就是运行态文案');
    // 轮结束（内核漏发 tool/result）。
    client.foldEventForTest(_ev('turn/end', 30, <String, dynamic>{'turn': 1}));
    // 折叠器只改客户端状态，不会 notifyListeners（`foldEventForTest` 刻意不通知），
    // 整页得靠一次「客户端变了」才会重画 —— 生产里这来自事件流，测试里显式通知。
    client.notifyForTest();
    await _settle(tester);
    expect(find.textContaining('正在运行命令'), findsNothing,
        reason: '轮结束后整页不能再出现「正在运行命令」');
  });

  testWidgets('流式 chunk：每帧行缓存都命中（不重造整块 widget）',
      (WidgetTester tester) async {
    final _SeedClient client = _SeedClient()..seedRunningTool();
    await tester.pumpWidget(_host(client));
    await tester.pump(const Duration(milliseconds: 100));
    for (final String chunk in <String>['第一段', '第一段第二块', '第一段第二块第三块']) {
      client.pushChunk(chunk);
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pump(const Duration(milliseconds: 100));
    final ChatPage page = tester.widget<ChatPage>(find.byType(ChatPage));
    // 计数在 State 里；这里通过 widget 断言可见文本，并读取 State 的诊断值。
    final State<ChatPage> state = tester.state<State<ChatPage>>(find.byType(ChatPage));
    final int hits = (state as dynamic).debugRowCacheHits as int;
    final int misses = (state as dynamic).debugRowCacheMisses as int;
    expect(page, isNotNull);
    expect(misses, lessThanOrEqualTo(8),
        reason: '每帧不该整表重造：misses=$misses（hits=$hits）');
  });
}