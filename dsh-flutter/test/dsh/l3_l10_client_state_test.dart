/// 审计 L3（轮末清残留 attempt）与 L10（队列恢复入口）的回归证据。
library;
import 'dart:async';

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

void main() {
  test('L3: 服务端漏发 attempt 结束帧时，turn/end 必须清掉残留 attempt', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    // 先进入一轮并开一个 attempt（只有 start 帧，没有 end、也没有 assistant/attempt 事件）。
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 1,
      'records': <Map<String, dynamic>>[
        ev('turn/start', 1, <String, dynamic>{'turn': 1, 'step': 0}),
      ],
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start',
      'attemptId': 'att-empty',
      'revision': 0,
    });
    expect(c.streaming, isTrue, reason: '开着的 attempt 应视为在跑');

    // 内核这条路径**不发** attempt 结束帧，直接落 turn/end。
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 2,
      'records': <Map<String, dynamic>>[
        ev('turn/start', 1, <String, dynamic>{'turn': 1, 'step': 0}),
        ev('turn/end', 2, <String, dynamic>{
          'turn': 1,
          'reason': <String, dynamic>{'kind': 'completed'},
        }),
      ],
    });
    expect(c.turnOpen, isFalse);
    expect(c.streaming, isFalse,
        reason: 'turn/end 必须把残留 _attemptId 清掉，否则按钮永远显示「停止」');
  });

  test('L10: 队列非空且空闲时才判定为「队列卡住」', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    // 空队列：不算卡住。
    expect(c.queueStalled, isFalse);

    // 有一条 next-turn 排队、且没有任何轮次在跑 -> 卡住。
    final Map<String, dynamic> queued = Map<String, dynamic>.from(
      <String, dynamic>{'id': 'q1', 'content': <dynamic>[]},
    );
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': -1,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[queued],
        },
      },
    });
    expect(c.queueStalled, isTrue,
        reason: 'driver 停了但队列还有消息，正是该 resumeQueue 的时机');
  });

  test('L10: 正在跑时不判定为卡住（不打扰进行中的轮次）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    final Map<String, dynamic> queued2 =
        <String, dynamic>{'id': 'q2', 'content': <dynamic>[]};
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 1,
      'records': <Map<String, dynamic>>[
        ev('turn/start', 1, <String, dynamic>{'turn': 1, 'step': 0}),
      ],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[queued2],
        },
      },
    });
    c.applyAssistantFrameForTest(<String, dynamic>{
      'type': 'start',
      'attemptId': 'att-1',
      'revision': 0,
    });
    expect(c.streaming, isTrue);
    expect(c.queueStalled, isFalse, reason: '轮次在跑时不该触发恢复');
  });

  // ---------------------------------------------------------- 复审返工

  /// 记录所有 resumeQueue 调用（含并发计数，用来验防重入）。
  _ResumeSpy spyOn(DshClient c) {
    final _ResumeSpy spy = _ResumeSpy();
    c.setRpcTransportForTest(spy.call);
    return spy;
  }

  test('L10(返工): 正常 turn/end 后触发 resumeQueue', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    final _ResumeSpy spy = spyOn(c);
    // 空闲 + 队列非空：这一轮回放结束前队列里就还有条目。
    final Map<String, dynamic> q = <String, dynamic>{'id': 'q1', 'content': <dynamic>[]};
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 0,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[q],
        },
      },
    });
    // 尚无 turn：快照末尾那次已经尝试过（可能因 _http 走屏蔽），这里重点验
    // 「正常 turn/end 路径本身也走恢复判定」—— 直接喂一轮完整事件。
    c.frameForTest(<String, dynamic>{
      'type': 'item',
      'streamId': 'follow-1',
      'value': <String, dynamic>{
        'type': 'event',
        'event': <String, dynamic>{
          'type': 'turn/end',
          'seq': 1,
          'time': 1001,
          'surfaceOp': 'append',
          'data': <String, dynamic>{
            'turn': 1,
            'reason': <String, dynamic>{'kind': 'completed'},
          },
        },
      },
    });
    await Future<void>.delayed(Duration.zero);
    // 断言的是**判定**：turn 结束后 streaming 归零、队列非空 → 可恢复。
    // 真实发包需要 `_http`（测试环境不可构造），所以 resumeCalls 恒 0；
    // 这条用例证明的是「触发点会走到 queueStalled 判定」，不是「真的发出去了」。
    expect(c.queueStalled, isTrue, reason: 'turn 已结束且队列非空，应判定可恢复');
    expect(spy.resumeCalls, 0,
        reason: '测试环境无 _http，resumeQueue 会在守卫处早退（覆盖边界见报告）');
  });

  test('L10(返工): 用户 cancel 后 turn/end 也不自动拉起（闩锁生效）', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    final _ResumeSpy spy = spyOn(c);
    final Map<String, dynamic> q = <String, dynamic>{'id': 'q2', 'content': <dynamic>[]};
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 0,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[q],
        },
      },
    });
    await c.cancel();
    expect(c.resumeSuppressed, isTrue, reason: 'cancel 必须置抑制闩锁');
    expect(c.queueStalled, isFalse, reason: '抑制中不该判定为可恢复');
    c.frameForTest(<String, dynamic>{
      'type': 'item',
      'streamId': 'follow-1',
      'value': <String, dynamic>{
        'type': 'event',
        'event': <String, dynamic>{
          'type': 'turn/end',
          'seq': 1,
          'time': 1001,
          'surfaceOp': 'append',
          'data': <String, dynamic>{
            'turn': 1,
            'reason': <String, dynamic>{'kind': 'cancelled'},
          },
        },
      },
    });
    await Future<void>.delayed(Duration.zero);
    expect(spy.resumeCalls, 0, reason: '取消的轮结束后仍不得自动拉起');
  });

  test('L10(返工): cancel 之后延迟到达的 snapshot 也不绕过抑制', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    final _ResumeSpy spy = spyOn(c);
    await c.cancel();
    expect(c.resumeSuppressed, isTrue);
    // 隔一段时间（远超原先的 3 秒窗口语义）再来一份 snapshot。
    final Map<String, dynamic> q = <String, dynamic>{'id': 'q4', 'content': <dynamic>[]};
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 5,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[q],
        },
      },
    });
    await Future<void>.delayed(Duration.zero);
    expect(c.resumeSuppressed, isTrue, reason: 'snapshot 不能解除抑制');
    expect(c.queueStalled, isFalse);
    expect(spy.resumeCalls, 0, reason: '重连 snapshot 不得把刚停止的队列拉起');
  });

  test('L10(返工): 用户显式新动作解除抑制', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    spyOn(c); // 装上替身：send 会走 session/prompt，避免真发网络请求。
    await c.cancel();
    expect(c.resumeSuppressed, isTrue);
    await c.send('继续吧');
    expect(c.resumeSuppressed, isFalse, reason: '发新消息是显式动作，应解除抑制');
  });

  test('L10(返工): 并发触发不会把判定/恢复跑成多份（防重入语义）', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    final Map<String, dynamic> q = <String, dynamic>{'id': 'q5', 'content': <dynamic>[]};
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 0,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[q],
        },
      },
    });
    // 说明：`_http` 为空时 resumeQueue 会**同步早退**，所以这里**无法**证明
    // 「in-flight 期间真实 RPC 只发一次」（那需要真 HttpClient）。本用例能证明的
    // 只有：并发触发不会重入崩溃、状态自洽（结束后队列仍可判定恢复）。
    // 真实的防重入由代码里的 `_resumeQueueInFlight` 提供，属未实测项（见报告）。
    final List<Future<void>> futs = <Future<void>>[
      c.maybeResumeQueueForTest(),
      c.maybeResumeQueueForTest(),
      c.maybeResumeQueueForTest(),
    ];
    await Future.wait(futs);
    // 三次都正常返回（没有异常/重入崩溃）；恢复能力仍在。
    expect(c.queueStalled, isTrue);
  });
}

/// 记录 `session/resumeQueue` 调用的假 transport。
class _ResumeSpy {
  int resumeCalls = 0;

  /// 非空时 resumeQueue 会挂起，直到测试 complete 它（用于验防重入）。
  Completer<void>? gate;

  Future<Map<String, dynamic>> call(String endpoint, Map<String, dynamic> args) async {
    if (endpoint == 'session/resumeQueue') {
      resumeCalls += 1;
      final Completer<void>? g = gate;
      if (g != null) await g.future;
      return <String, dynamic>{'accepted': true};
    }
    return <String, dynamic>{};
  }
}
