/// 第二轮及之后对话页不流式更新的回归（STREAM 批次）。
///
/// 内核事实（dsh-core-cpp/src/core/engine.cc）：
///   * :5599-5608 每次 RunPrompt 都新建 `revision = 0` 与新的 attemptId，
///     start 帧的 revision 恒为 0 —— **revision 是 attempt 内计数，不是会话级**；
///   * :6027-6028 chunk 帧 revision = ++revision、index = revision-1；
///   * :2206-2210 session/follow 快照的 assistantStream 只有 `revision:0`，
///     从不下发 activeAttempt（全仓 grep 无此键）。
///
/// 客户端契约（原版 `@deepseek-ai/dsh-agent-loop` 的 assistant-stream 累积器，
/// 见 dsh-core-cpp/src/loop/agent_loop.cc:456 与 :6012-6022 的注释）：index 是
/// attempt 内稠密序号，revision 是同步用的游标 —— 换 attempt 时两者一起归零。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter_test/flutter_test.dart';

/// 取**指定 attempt** 的流式正文行文本（没有就返回 null）。
///
/// 按 attemptId 取而不是取第一条：同一会话里上一轮的 `as:` 行是历史，
/// 必须保留（原版一轮结束的流式行同样留在记录里）。
String? _streamingText(DshClient c, String attemptId) {
  for (final row in c.rows) {
    if (row.id == 'as:$attemptId') return row.text;
  }
  return null;
}

/// 第二轮及之后的真实帧序列（内核每次 RunPrompt 重开 revision 计数）。
/// 第一轮成功跑完后才来第二轮，所以客户端此时 _revision 停在上一轮的末值。
List<Map<String, dynamic>> secondTurnFrames(int priorRevision) => <Map<String, dynamic>>[
  <String, dynamic>{'type': 'start', 'attemptId': 'att-2', 'revision': 0},
  <String, dynamic>{
    'type': 'chunk', 'attemptId': 'att-2', 'revision': 1, 'index': 0,
    'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '第二'},
  },
  <String, dynamic>{
    'type': 'chunk', 'attemptId': 'att-2', 'revision': 2, 'index': 1,
    'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '轮'},
  },
  <String, dynamic>{
    'type': 'chunk', 'attemptId': 'att-2', 'revision': 3, 'index': 2,
    'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '回答'},
  },
  <String, dynamic>{'type': 'end', 'attemptId': 'att-2', 'revision': 4},
];

/// 把一轮「成功」的 attempt 喂完，让客户端的 revision 停在非零值。
void _playFirstTurn(DshClient c) {
  c.applyAssistantFrameForTest(<String, dynamic>{
    'type': 'start', 'attemptId': 'att-1', 'revision': 0,
  });
  c.applyAssistantFrameForTest(<String, dynamic>{
    'type': 'chunk', 'attemptId': 'att-1', 'revision': 1, 'index': 0,
    'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '第一轮' },
  });
  c.applyAssistantFrameForTest(<String, dynamic>{
    'type': 'end', 'attemptId': 'att-1', 'revision': 2,
  });
}

void main() {
  group('第二轮必须逐帧流式进 rows（不能被 revision 稠密检查整段丢弃）', () {
    test('第一轮之后的第二轮：每个 chunk 之后正文都立刻变长', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playFirstTurn(c);
      expect(c.streaming, isFalse, reason: '第一轮 end 之后不再流式');

      final List<Map<String, dynamic>> frames = secondTurnFrames(2);
      final List<String?> snapshots = <String?>[];
      for (final Map<String, dynamic> frame in frames) {
        c.applyAssistantFrameForTest(frame);
        if (frame['type'] == 'chunk') snapshots.add(_streamingText(c, 'att-2'));
      }
      expect(snapshots, <String?>['第二', '第二轮', '第二轮回答'],
          reason: '第二轮也要流式：每个 delta 之后 rows 里就有到目前的全文');
      expect(c.rows.where((r) => r.id == 'as:att-2'), isNotEmpty,
          reason: '流式行必须在 turn/end 之前就存在');
    });

    test('第二轮期间 streaming 标志为真（否则界面按空闲档合帧）', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playFirstTurn(c);
      c.applyAssistantFrameForTest(secondTurnFrames(2).first);
      expect(c.streaming, isTrue, reason: 'start 帧之后必须处于流式中');
    });

    test('第三轮同样流式（跨多轮 revision 每次归零）', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playFirstTurn(c);
      for (final Map<String, dynamic> frame in secondTurnFrames(2)) {
        c.applyAssistantFrameForTest(frame);
      }
      final List<Map<String, dynamic>> third = <Map<String, dynamic>>[
        <String, dynamic>{'type': 'start', 'attemptId': 'att-3', 'revision': 0},
        <String, dynamic>{
          'type': 'chunk', 'attemptId': 'att-3', 'revision': 1, 'index': 0,
          'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '第三'},
        },
      ];
      for (final Map<String, dynamic> frame in third) {
        c.applyAssistantFrameForTest(frame);
      }
      expect(_streamingText(c, 'att-3'), '第三');
    });
  });

  group('真正乱序/串话仍要被挡住（防护不能削）', () {
    test('同一 attempt 内 index 回退：该帧不追加（否则正文会重复）', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'start', 'attemptId': 'att-x', 'revision': 0,
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-x', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'AB'},
      });
      // 重放同一 index：必须被拒（不进正文）。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-x', 'revision': 2, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'AB'},
      });
      expect(_streamingText(c, 'att-x'), 'AB', reason: 'index 不进位 -> 重复帧被丢弃');
    });

    test('index 跳格（丢帧）：该帧被拒，不把错位内容拼进正文', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'start', 'attemptId': 'att-y', 'revision': 0,
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-y', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'A'},
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-y', 'revision': 2, 'index': 5,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '乱序'},
      });
      expect(_streamingText(c, 'att-y'), 'A');
    });

    test('没收到 start 的 chunk（未知 attempt）：不落到旧 attempt 的行上', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'start', 'attemptId': 'att-ok', 'revision': 0,
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-ok', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '正常'},
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-other', 'revision': 2, 'index': 1,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': '串话'},
      });
      expect(_streamingText(c, 'att-ok'), '正常', reason: '别的 attempt 的帧不能进这行');
    });

    test('同一 attempt 内 revision 重复：该帧按乱序丢弃，不重复拼正文', () {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'start', 'attemptId': 'att-r', 'revision': 0,
      });
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-r', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'X'},
      });
      // 同一 revision 的重放帧（网络层重发）：index 会撞，必须仍被拒。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-r', 'revision': 1, 'index': 0,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'X'},
      });
      expect(c.streaming, isTrue, reason: '重放帧不该把 attempt 打断');
      expect(_streamingText(c, 'att-r'), 'X');
      // 之后的正常帧仍能接上（序号继续）。
      c.applyAssistantFrameForTest(<String, dynamic>{
        'type': 'chunk', 'attemptId': 'att-r', 'revision': 2, 'index': 1,
        'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'Y'},
      });
      expect(_streamingText(c, 'att-r'), 'XY');
    });
  });
}
