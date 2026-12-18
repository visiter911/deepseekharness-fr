/// r10：强杀后冷启 + auto-resume 的会话，主按钮必须是「停止」。
///
/// 复现（1.9.32 模拟器）：前台 `sleep 600` 运行中 `am force-stop` → 冷启；
/// auto-resume 在服务端又起了一轮 turn（日志里缺的 tool/result 已被 repair 补上），
/// 客户端 `session/follow` 的 baseline 里**没有** assistantStream.activeAttempt，
/// 只有 baseline 记录里的 `turn/start` → `_turnOpen == true`、`_attemptId == ''`。
/// 旧 `streaming => _attemptId.isNotEmpty` 于是判成「没在跑」：主按钮还是发送箭头，
/// UI 里也没有 stop 可点，用户没法取消那个 `sleep 600`。
///
/// 这里用折叠入口（`foldEventForTest`，与 baseline 记录走同一条 `_foldEvent`）
/// 喂 turn/start 与 turn/end，断言 `streaming` 跟着 `_turnOpen` 走。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

SessionEvent _event(String type, int seq, [Map<String, dynamic> data = const <String, dynamic>{}]) =>
    SessionEvent(type: type, seq: seq, time: 1000 + seq, data: data, raw: data);

void main() {
  test('follow baseline 只有 turn/start（无 activeAttempt）：streaming 为真，主按钮变停止', () {
    final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
    expect(client.streaming, isFalse, reason: '还没开始');
    expect(client.turnOpen, isFalse);

    // baseline 记录里的 turn/start（与 _openSession 折叠同一条路径）。
    client.foldEventForTest(_event('turn/start', 1));
    expect(client.turnOpen, isTrue);
    // 关键断言：没有 assistant-stream attempt，也必须算「在跑」。
    expect(client.streaming, isTrue,
        reason: '有未结束的 turn 就要能停（auto-resume 场景）');
  });

  test('turn/end（含 cancelled）之后回到可发送', () {
    final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
    client.foldEventForTest(_event('turn/start', 1));
    expect(client.streaming, isTrue);
    client.foldEventForTest(_event('turn/end', 2, <String, dynamic>{
      'reason': <String, dynamic>{'kind': 'cancelled'},
    }));
    expect(client.turnOpen, isFalse);
    expect(client.streaming, isFalse, reason: '轮结束后主按钮回到发送');
  });

  test('正常完成（completed）同样恢复发送', () {
    final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
    client.foldEventForTest(_event('turn/start', 1));
    client.foldEventForTest(_event('turn/end', 2, <String, dynamic>{
      'reason': <String, dynamic>{'kind': 'completed'},
    }));
    expect(client.streaming, isFalse);
  });
}
