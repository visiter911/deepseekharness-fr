/// 1.9.41 前端审计 #2/#3/#5/#6/#7/#8/#11/#13 的回归证据（client.dart 状态机）。
///
/// 只测**能确定复现的**行为；#9/#10/#12 需要真 HttpClient / 假 WS，
/// 见文件末尾的说明——那几条由代码路径保证，不在本文件假称「已测」。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> ev(String type, int seq, Map<String, dynamic> data) =>
    <String, dynamic>{
      'type': 'event',
      'event': <String, dynamic>{
        'type': type,
        'seq': seq,
        'time': 1000 + seq,
        'surfaceOp': 'append',
        'data': data,
      },
    };

Map<String, dynamic> turnStart(int turn, int seq) =>
    ev('turn/start', seq, <String, dynamic>{'turn': turn, 'step': 0});

Map<String, dynamic> turnEnd(int turn, int seq) => ev('turn/end', seq,
    <String, dynamic>{'turn': turn, 'reason': <String, dynamic>{'kind': 'completed'}});

Map<String, dynamic> userMsg(int seq, String text) => ev('user/message', seq,
    <String, dynamic>{
      'role': 'user',
      'source': <String, dynamic>{'kind': 'user'},
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': text},
      ],
    });

void main() {
  // ---------------------------------------------------------------- #7
  test('#7 snapshot 统一复位 attempt/turnOpen（无 activeAttempt 时也不残留）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    // 先进一个未结束的轮：真实事件路径下 turnOpen 会被置真。
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 2,
      'records': <Map<String, dynamic>>[
        turnStart(1, 1),
        userMsg(2, 'hi'),
      ],
    });
    expect(c.turnOpen, isTrue, reason: '重放到未结束的 turn/start 后应为 true');

    // 再来一份**没有**未结束轮、也没有 activeAttempt 的快照（模拟 reconnect）。
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 6,
      'records': <Map<String, dynamic>>[
        turnStart(1, 1),
        userMsg(2, 'hi'),
        turnEnd(1, 6),
      ],
    });
    expect(c.turnOpen, isFalse, reason: '新快照里该轮已结束，不能残留上一份的 true');
    expect(c.streaming, isFalse, reason: '没有 activeAttempt 时不应再显示「停止」');
  });

  test('#7 snapshot 有 activeAttempt 时仍正常恢复流式', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 2,
      'records': <Map<String, dynamic>>[turnStart(1, 1), userMsg(2, 'hi')],
      'assistantStream': <String, dynamic>{
        'revision': 5,
        'activeAttempt': <String, dynamic>{
          'attemptId': 'a1',
          'nextIndex': 3,
          'stream': <Map<String, dynamic>>[
            <String, dynamic>{
              'chunk': <String, dynamic>{'type': 'text', 'text': '半截' },
            },
          ],
        },
      },
    });
    expect(c.streaming, isTrue, reason: 'activeAttempt 存在时仍算在跑');
  });

  // ---------------------------------------------------------------- #6
  test('#6 chunk 丢一帧后仍能继续接上（不再永久停住）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 1,
      'records': <Map<String, dynamic>>[turnStart(1, 1)],
      'assistantStream': <String, dynamic>{
        'revision': 0,
        'activeAttempt': <String, dynamic>{'attemptId': 'a1', 'nextIndex': 0},
      },
    });

    // 正常帧 index=0 -> 1 -> 2
    c.assistantChunkForTest(attemptId: 'a1', revision: 1, index: 0, text: 'A');
    c.assistantChunkForTest(attemptId: 'a1', revision: 1, index: 2, text: 'C');
    // index=1 丢了；index=2 仍必须接上（旧实现在这里永久 return）。
    c.assistantChunkForTest(attemptId: 'a1', revision: 1, index: 3, text: 'D');
    expect(c.rows.any((r) => r.text.contains('A')), isTrue);
    expect(c.rows.any((r) => r.text.contains('C')), isTrue,
        reason: '跳号帧不能被丢');
    expect(c.rows.any((r) => r.text.contains('D')), isTrue,
        reason: '丢帧之后的帧必须仍能接上');
  });

  test('#6 重复/倒退的 chunk 仍被丢弃（幂等不破）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 1,
      'records': <Map<String, dynamic>>[turnStart(1, 1)],
      'assistantStream': <String, dynamic>{
        'revision': 0,
        'activeAttempt': <String, dynamic>{'attemptId': 'a1', 'nextIndex': 0},
      },
    });
    c.assistantChunkForTest(attemptId: 'a1', revision: 1, index: 0, text: 'X');
    c.assistantChunkForTest(attemptId: 'a1', revision: 1, index: 0, text: 'X');
    expect('X'.allMatches(c.rows.map((r) => r.text).join()).length, 1,
        reason: '同一 index 重放不能重复追加');
  });

  // ---------------------------------------------------------------- #5
  test('#5 dispose 后不再 notifyListeners（定时器已取消）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    // 故意不 addTearDown(c.dispose)：下面手动 dispose 后再验证不再有回调。
    int notified = 0;
    c.addListener(() => notified++);
    c.applySnapshotForTest(<String, dynamic>{'cursor': -1, 'records': const []});
    final int before = notified;
    c.dispose();
    // dispose 之后任何迟到帧都不得触发监听（#8 的同一道闸）。
    c.frameForTest(<String, dynamic>{'type': 'item', 'value': const <String, dynamic>{}});
    expect(notified, before, reason: 'dispose 之后不能继续 notifyListeners');
  });

  // ---------------------------------------------------------------- #8
  test('#8 dispose 后的迟到帧被丢弃（不写已关的 controller）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    c.dispose();
    // 不抛异常即通过：旧实现在这里会对已 close 的 controller add。
    expect(() => c.frameForTest(<String, dynamic>{
      'type': 'item',
      'value': <String, dynamic>{'type': 'needs-render'},
    }), returnsNormally);
  });

  // ---------------------------------------------------------------- #11
  test('#11 发送失败后乐观行被移除（不与已发送消息混淆）', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    // 没有 _http：send 会走「会话未就绪」早退分支，先注入会话与失败路径。
    // 这里直接用测试钩子：让 rpc 必然失败（未连接时 _http == null）。
    c.setSessionIdForTest('s1');
    final String? err = await c.send('hello');
    expect(err, isNotNull, reason: '未连接时发送必须失败');
    expect(c.rows.where((r) => r.id.startsWith('local:')), isEmpty,
        reason: '失败的乐观行必须被摘掉，不能留在列表里像是发出去了');
  });

  // ---------------------------------------------------------------- #13
  test('#13 follow 流 end 会清掉 switching（不再永远载入中）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setFollowStreamIdForTest('follow-1');
    c.setSwitchingForTest(true);
    c.frameForTest(<String, dynamic>{'type': 'end', 'streamId': 'follow-1'});
    expect(c.switching, isFalse, reason: 'follow 正常 end 必须收尾');
  });

  test('#13 旧 follow 流的迟到 end 不影响当前会话', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setFollowStreamIdForTest('follow-2');
    c.setSwitchingForTest(true);
    c.frameForTest(<String, dynamic>{'type': 'end', 'streamId': 'follow-1'});
    expect(c.switching, isTrue, reason: '不是当前 follow 流的 end 不该动状态');
  });

  // ---------------------------------------------------------------- #3
  test('#3 旧 follow 流的 item 帧被丢弃（不重放进新会话）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setFollowStreamIdForTest('follow-new');
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 2,
      'records': <Map<String, dynamic>>[turnStart(1, 1), userMsg(2, 'new-session')],
    });
    final int rowsBefore = c.rows.length;
    // 旧流在途的 snapshot 帧：streamId 是 follow-old。
    c.frameForTest(<String, dynamic>{
      'type': 'item',
      'streamId': 'follow-old',
      'value': <String, dynamic>{
        'type': 'snapshot',
        'cursor': 99,
        'records': <Map<String, dynamic>>[
          turnStart(1, 1),
          userMsg(2, 'old-session'),
        ],
      },
    });
    expect(c.rows.length, rowsBefore,
        reason: '旧会话的快照不能重放进新会话（行数不该被重建）');
    expect(c.rows.any((r) => r.text.contains('old-session')), isFalse,
        reason: '旧会话内容不能出现在新会话里');
  });

  test('#3 当前 follow 流的 item 帧仍然正常折叠', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setFollowStreamIdForTest('follow-new');
    c.frameForTest(<String, dynamic>{
      'type': 'item',
      'streamId': 'follow-new',
      'value': <String, dynamic>{
        'type': 'snapshot',
        'cursor': 2,
        'records': <Map<String, dynamic>>[turnStart(1, 1), userMsg(2, 'current')],
      },
    });
    expect(c.rows.any((r) => r.text.contains('current')), isTrue,
        reason: '当前流的帧必须正常生效（防过滤过严）');
  });
}
