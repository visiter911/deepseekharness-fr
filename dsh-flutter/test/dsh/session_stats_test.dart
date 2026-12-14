/// 会话统计折叠的**逐分支**证据（task-136 / F2）。
///
/// 每条用例都对着原版的一段代码：
///   * dsh-session-stats/src/projection.ts:124-192（sessionStats.apply 七个 case）
///   * dsh-token-meter/src/usage-projection.ts:116-142（tokenUsage.apply）
///   * dsh-llm/src/assistant-stream.ts:250-341
///     （isTokenDelta / runFirstTokenTime / assistantStreamFirstTokenTime）
///   * dsh-client-ui-chat/src/client/contract/turn-metrics.ts:34-42
///     （assistantStepReading 的 null 口径）
///
/// 事件形状照本工程 dsh-flutter/lib/dsh/models.dart 的 SessionEvent
/// （type / seq / time / data / raw），data 内容照 dsh-session/src/types.ts
/// 的 SessionEventMap（:287-436）。
library;

import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/session_stats.dart';
import 'package:flutter_test/flutter_test.dart';

/// 造一条事件，形状与内核 wire 上的 SessionEvent 同构。
SessionEvent ev(String type, int seq, int time, Map<String, dynamic> data) =>
    SessionEvent(
      type: type,
      seq: seq,
      time: time,
      data: data,
      raw: <String, dynamic>{
        'type': type,
        'seq': seq,
        'time': time,
        'data': data,
      },
    );

/// 一份 usage 记录（dsh-llm/src/types.ts:182-196 的 TokenUsage）。
Map<String, dynamic> usageOf({
  int input = 0,
  int output = 0,
  int? cacheRead,
  int? cacheWrite,
}) =>
    <String, dynamic>{
      'inputTokens': input,
      'outputTokens': output,
      'cacheReadTokens': ?cacheRead,
      'cacheWriteTokens': ?cacheWrite,
    };

/// 一条 tool/result 事件（callId 在 message.source 里，见
/// dsh-llm/src/message.ts:299-306 的 createToolResultMessage）。
SessionEvent toolResult(int seq, int time, String callId,
        {required int turn, required int step}) =>
    ev('tool/result', seq, time, <String, dynamic>{
      'turn': turn,
      'step': step,
      'message': <String, dynamic>{
        'role': 'tool',
        'toolCallId': callId,
        'source': <String, dynamic>{'kind': 'tool', 'callId': callId},
        'content': <String, dynamic>{},
      },
    });

Map<String, dynamic> assistantMessage({
  required int turn,
  required int step,
  Map<String, dynamic>? usage,
  List<Object?>? stream,
}) =>
    <String, dynamic>{
      'turn': turn,
      'step': step,
      'message': <String, dynamic>{
        'role': 'assistant',
        'content': <Object?>[],
      },
      'usage': ?usage,
      'stream': ?stream,
    };

void main() {
  group('sessionStats：turns / steps（原版 projection.ts:176-183）', () {
    test('第一条 step/end 计入一轮一步', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 100, {'turn': 1, 'step': 1}));
      f.apply(ev('step/end', 2, 200, {'turn': 1, 'step': 1}));
      expect(f.stats.turns, 1);
      expect(f.stats.steps, 1);
    });

    test('同一轮内多个 step 只算一轮，步数照加', () {
      final f = SessionStatsFolder();
      for (final s in <int>[1, 2, 3]) {
        f.apply(ev('step/start', s * 2 - 1, s * 100, {'turn': 1, 'step': s}));
        f.apply(ev('step/end', s * 2, s * 100 + 50, {'turn': 1, 'step': s}));
      }
      expect(f.stats.turns, 1, reason: '三个 step 都在 turn 1');
      expect(f.stats.steps, 3);
    });

    test('换轮才加轮数（lastTurn 判据）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/end', 1, 100, {'turn': 1, 'step': 1}));
      f.apply(ev('step/end', 2, 200, {'turn': 1, 'step': 2}));
      f.apply(ev('step/end', 3, 300, {'turn': 2, 'step': 1}));
      expect(f.stats.turns, 2);
      expect(f.stats.steps, 3);
    });

    test('失败/取消的 step 也计数：step/end 是唯一判据', () {
      // projection.ts:6-13：step/end 在 finally 里追加，所以完成、失败、
      // 取消、max-tokens 的 step 都落一条。数 assistant/message 会错。
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 100, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 150, {'turn': 1, 'step': 1}));
      f.apply(ev('step/end', 3, 200, {'turn': 1, 'step': 1}));
      expect(f.stats.turns, 1);
      expect(f.stats.steps, 1);
    });
  });

  group('sessionStats：llmMs（原版 projection.ts:145-148）', () {
    test('= assistant/message 时刻 - step/start 时刻', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/message', 2, 3500,
          assistantMessage(turn: 1, step: 1)));
      expect(f.stats.llmMs, 2500);
    });

    test('没有对应 step/start 就不计（openStep 为空，projection.ts:139-141）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 3500,
          assistantMessage(turn: 1, step: 1)));
      expect(f.stats.llmMs, 0);
    });

    test('turn/step 不匹配也不计（边界必须同一步）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/message', 2, 3500,
          assistantMessage(turn: 2, step: 1)));
      expect(f.stats.llmMs, 0);
    });

    test('同一步的重复 assistant/message 不重复计入（关闭边界防重）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/message', 2, 2000,
          assistantMessage(turn: 1, step: 1)));
      f.apply(ev('assistant/message', 3, 2500,
          assistantMessage(turn: 1, step: 1)));
      expect(f.stats.llmMs, 1000, reason: '只算第一次');
    });

    test('时钟回跳被夹到 0（原版 Math.max(0, ...)）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 5000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/message', 2, 4000,
          assistantMessage(turn: 1, step: 1)));
      expect(f.stats.llmMs, 0);
    });
  });

  group('sessionStats：TTFT 与解码（原版 projection.ts:150-157）', () {
    test('首 token 来自 assistant/attempt 的内嵌流，空 delta 不算', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 1100, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          // 原版紧凑记录形状 {type:'chunk', time, chunk}
          <String, dynamic>{
            'type': 'chunk',
            'time': 1200,
            'chunk': <String, dynamic>{
              'type': 'text-delta',
              'index': 0,
              'text': '',
            },
          },
          <String, dynamic>{
            'type': 'chunk',
            'time': 1500,
            'chunk': <String, dynamic>{
              'type': 'text-delta',
              'index': 0,
              'text': '深',
            },
          },
        ],
      }));
      f.apply(ev('assistant/message', 3, 3000,
          assistantMessage(turn: 1, step: 1, usage: usageOf(output: 40))));
      expect(f.stats.ttftSteps, 1);
      expect(f.stats.ttftMs, 500, reason: '1500 - 1000');
      expect(f.stats.decodeMs, 1500, reason: '3000 - 1500');
      expect(f.stats.decodeTokens, 40);
    });

    test('首 token 也能从 assistant/message 自己的 stream 取（projection.ts:142）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/message', 2, 3000,
          assistantMessage(
        turn: 1,
        step: 1,
        usage: usageOf(output: 20),
        stream: <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 1200,
            'chunk': <String, dynamic>{
              'type': 'reasoning-delta',
              'index': 0,
              'text': 'X',
            },
          },
        ],
      )));
      expect(f.stats.ttftMs, 200);
      expect(f.stats.ttftSteps, 1);
      expect(f.stats.decodeMs, 1800);
      expect(f.stats.decodeTokens, 20);
    });

    test('没有 outputTokens 的步不计 decode（分母不能虚增）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 1100, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 1500,
            'chunk': <String, dynamic>{
              'type': 'reasoning-delta',
              'index': 0,
              'text': 'X',
            },
          },
        ],
      }));
      f.apply(ev('assistant/message', 3, 3000,
          assistantMessage(turn: 1, step: 1)));
      expect(f.stats.ttftSteps, 1, reason: 'reasoning delta 也是首 token');
      expect(f.stats.decodeMs, 0, reason: '没有 outputTokens 就不计解码');
      expect(f.stats.decodeTokens, 0);
    });

    test('attempt 已有的首 token 不被后续 attempt 覆盖（projection.ts:135）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 1100, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 1500,
            'chunk': <String, dynamic>{
              'type': 'text-delta',
              'index': 0,
              'text': 'a',
            },
          },
        ],
      }));
      // 重试的第二个 attempt 换了首 token 时刻（1800）；不得改写 1500
      f.apply(ev('assistant/attempt', 3, 1700, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 1800,
            'chunk': <String, dynamic>{
              'type': 'text-delta',
              'index': 0,
              'text': 'b',
            },
          },
        ],
      }));
      expect(f.stats.ttftSteps, 0, reason: 'step 还没收尾');
      f.apply(ev('assistant/message', 4, 3000,
          assistantMessage(turn: 1, step: 1, usage: usageOf(output: 10))));
      expect(f.stats.ttftMs, 500, reason: '仍是第一次的 1500 - 1000');
      expect(f.stats.decodeMs, 1500, reason: '3000 - 1500（不是 3000 - 1800）');
    });

    test('text-chunks 打包段按 time0 + dt 还原成员时刻（assistant-stream.ts:210-214）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 1100, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          <String, dynamic>{
            'type': 'text-chunks',
            'time0': 1200,
            'index': 0,
            'dt': <int>[300, 100],
            'texts': <String>['', '深', '度'],
          },
        ],
      }));
      f.apply(ev('assistant/message', 3, 2000,
          assistantMessage(turn: 1, step: 1, usage: usageOf(output: 5))));
      // 第 0 个成员空、第 1 个非空 -> 时刻 1200 + 300 = 1500
      expect(f.stats.ttftMs, 500);
      expect(f.stats.decodeMs, 500);
    });

    test('带 name 的 tool-call 打包段从第一个成员起算（assistant-stream.ts:313）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 1100, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          <String, dynamic>{
            'type': 'tool-call-chunks',
            'time0': 1300,
            'index': 0,
            'dt': <int>[200],
            'id': 'c1',
            'name': 'read',
            'args': <String>['{"path"', ':"a"}'],
          },
        ],
      }));
      f.apply(ev('assistant/message', 3, 2000,
          assistantMessage(turn: 1, step: 1, usage: usageOf(output: 3))));
      expect(f.stats.ttftMs, 300, reason: '带 name 时用 time0=1300');
    });

    test('tool-call-delta 只有 name 没有参数也算首 token（isTokenDelta :255-256）', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/attempt', 2, 1100, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'stream': <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 1400,
            'chunk': <String, dynamic>{
              'type': 'tool-call-delta',
              'index': 0,
              'id': 'c1',
              'name': 'read',
              'argumentsDelta': '',
            },
          },
        ],
      }));
      f.apply(ev('assistant/message', 3, 2000,
          assistantMessage(turn: 1, step: 1, usage: usageOf(output: 3))));
      expect(f.stats.ttftMs, 400);
    });

    test('block-start / block-end / usage / finish 都不是首 token（isTokenDelta :257-258）', () {
      expect(
        assistantStreamFirstTokenTime(<Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 100,
            'chunk': <String, dynamic>{'type': 'block-start', 'index': 0, 'blockType': 'text'},
          },
          <String, dynamic>{
            'type': 'chunk',
            'time': 200,
            'chunk': <String, dynamic>{'type': 'usage', 'usage': usageOf(output: 1)},
          },
          <String, dynamic>{
            'type': 'chunk',
            'time': 300,
            'chunk': <String, dynamic>{'type': 'finish'},
          },
        ]),
        isNull,
      );
    });

    test('本内核裸 chunk 形状也认（time 在外层）', () {
      // dsh-flutter/lib/dsh/models.dart 的 chunkText 吃这种形状，
      // client.dart:1345-1348 直接遍历 baseline 的 stream。
      expect(
        assistantStreamFirstTokenTime(<Object?>[
          <String, dynamic>{'type': 'block-start', 'index': 0, 'blockType': 'text', 'time': 100},
          <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'a', 'time': 900},
        ]),
        900,
      );
    });
  });

  group('sessionStats：工具配对（原版 projection.ts:163-175）', () {
    test('tool/call 与 tool/result 按 callId 配对出耗时', () {
      final f = SessionStatsFolder();
      f.apply(ev('tool/call', 1, 1000,
          <String, dynamic>{'turn': 1, 'step': 1, 'callId': 'c1', 'name': 'read', 'arguments': '{}'}));
      f.apply(toolResult(2, 1600, 'c1', turn: 1, step: 1));
      expect(f.stats.toolMs, 600);
    });

    test('没有对应 call 的 result 不计时', () {
      final f = SessionStatsFolder();
      f.apply(toolResult(1, 1600, 'c1', turn: 1, step: 1));
      expect(f.stats.toolMs, 0);
    });

    test('callId 是构造器名也不被原型链误命中（projection.ts:165-168 的自有键判据）', () {
      final f = SessionStatsFolder();
      // 没有派发过 constructor，所以必须读成未配对；Dart Map 天然只查自有键
      f.apply(toolResult(1, 1600, 'constructor', turn: 1, step: 1));
      f.apply(toolResult(2, 1700, 'toString', turn: 1, step: 1));
      expect(f.stats.toolMs, 0);
    });

    test('每条 result 只配对一次（配对后移除）', () {
      final f = SessionStatsFolder();
      f.apply(ev('tool/call', 1, 1000,
          <String, dynamic>{'turn': 1, 'step': 1, 'callId': 'c1', 'name': 'read', 'arguments': '{}'}));
      f.apply(toolResult(2, 1600, 'c1', turn: 1, step: 1));
      f.apply(toolResult(3, 2000, 'c1', turn: 1, step: 1));
      expect(f.stats.toolMs, 600, reason: '第二次不该再加 400');
    });

    test('turn/end 清空未落地的 pending（projection.ts:184-188）', () {
      final f = SessionStatsFolder();
      f.apply(ev('tool/call', 1, 1000,
          <String, dynamic>{'turn': 1, 'step': 1, 'callId': 'c1', 'name': 'read', 'arguments': '{}'}));
      f.apply(ev('turn/end', 2, 2000, <String, dynamic>{'turn': 1, 'reason': 'stop'}));
      // 下一轮同名 callId 的 result 不该命中上一轮的派发时刻
      f.apply(toolResult(3, 9000, 'c1', turn: 2, step: 1));
      expect(f.stats.toolMs, 0);
    });

    test('时钟回跳时工具耗时不倒扣（Math.max(0, ...)）', () {
      final f = SessionStatsFolder();
      f.apply(ev('tool/call', 1, 2000,
          <String, dynamic>{'turn': 1, 'step': 1, 'callId': 'c1', 'name': 'read', 'arguments': '{}'}));
      f.apply(toolResult(2, 1500, 'c1', turn: 1, step: 1));
      expect(f.stats.toolMs, 0);
    });
  });

  group('tokenUsage：四桶（原版 usage-projection.ts:21-26 / :116-142）', () {
    test('从 assistant/message 的 data.usage 累加四桶', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(
              turn: 1, step: 1,
              usage: usageOf(input: 120, output: 40, cacheRead: 4000))));
      expect(f.usage.uncachedInputTokens, 120);
      expect(f.usage.outputTokens, 40);
      expect(f.usage.cacheReadTokens, 4000);
      expect(f.usage.cacheWriteTokens, 0, reason: '未报的 cache 桶按 0 处理');
      expect(f.usage.billedInputTokens, 4120);
      expect(f.usage.totalTokens, 4160);
    });

    test('不同 step 累加', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.apply(ev('assistant/message', 2, 200,
          assistantMessage(turn: 1, step: 2, usage: usageOf(input: 200, output: 20))));
      expect(f.usage.uncachedInputTokens, 300);
      expect(f.usage.outputTokens, 30);
    });

    test('同 (turn, step) 重复上报是替换不是累加（addReplacing）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/attempt', 1, 100, <String, dynamic>{
        'turn': 1, 'step': 1, 'stream': <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 100,
            'chunk': <String, dynamic>{'type': 'usage', 'usage': usageOf(input: 100, output: 10)},
          },
        ],
      }));
      f.apply(ev('assistant/message', 2, 200,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 12))));
      expect(f.usage.uncachedInputTokens, 100, reason: '替换：不是 200');
      expect(f.usage.outputTokens, 12, reason: '替换：不是 22');
    });

    test('同 (turn, step) 桶完全相同则完全短路（:135-136）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.apply(ev('assistant/message', 2, 200,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      expect(f.usage.uncachedInputTokens, 100);
      expect(f.usage.outputTokens, 10);
    });

    test('同 (turn, step) 但桶变大：替换成新值（不是相加）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.apply(ev('assistant/message', 2, 200,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 150, output: 30))));
      expect(f.usage.uncachedInputTokens, 150);
      expect(f.usage.outputTokens, 30);
    });

    test('换 step 后不再替换（previous 只对同 turn/step 生效）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.apply(ev('assistant/message', 2, 200,
          assistantMessage(turn: 1, step: 2, usage: usageOf(input: 100, output: 10))));
      expect(f.usage.uncachedInputTokens, 200, reason: '不同 step 是累加');
      expect(f.usage.outputTokens, 20);
    });

    test('llm/retry-started 清槽：重试后的 attempt 重新累加（:117-121）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.apply(ev('llm/retry-started', 2, 200,
          <String, dynamic>{'retryId': 'r1', 'turn': 1, 'step': 1, 'retry': 1}));
      f.apply(ev('assistant/message', 3, 300,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 150, output: 15))));
      expect(f.usage.uncachedInputTokens, 250, reason: '100 + 150 都计费');
      expect(f.usage.outputTokens, 25);
    });

    test('llm/retry-started 对别的 turn/step 不清槽', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.apply(ev('llm/retry-started', 2, 200,
          <String, dynamic>{'retryId': 'r1', 'turn': 2, 'step': 5, 'retry': 1}));
      // 槽还在：同 (1,1) 的重复上报仍走替换
      f.apply(ev('assistant/message', 3, 300,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 150, output: 12))));
      expect(f.usage.uncachedInputTokens, 150, reason: '替换而不是 250');
    });

    test('usage 从内嵌流的最后一条 usage chunk 兜底（usageOf :83）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100, assistantMessage(
        turn: 1,
        step: 1,
        stream: <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 50,
            'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'x'},
          },
          <String, dynamic>{
            'type': 'chunk',
            'time': 60,
            'chunk': <String, dynamic>{
              'type': 'usage',
              'usage': usageOf(input: 80, output: 8, cacheRead: 900),
            },
          },
        ],
      )));
      expect(f.usage.uncachedInputTokens, 80);
      expect(f.usage.cacheReadTokens, 900);
    });

    test('data.usage 优先于内嵌流的 usage（:83）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100, assistantMessage(
        turn: 1,
        step: 1,
        usage: usageOf(input: 10, output: 1),
        stream: <Object?>[
          <String, dynamic>{
            'type': 'chunk',
            'time': 60,
            'chunk': <String, dynamic>{'type': 'usage', 'usage': usageOf(input: 80, output: 8)},
          },
        ],
      )));
      expect(f.usage.uncachedInputTokens, 10);
      expect(f.usage.outputTokens, 1);
    });

    test('没有 usage 的事件不改动用量（不伪造 0 样本）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100, assistantMessage(turn: 1, step: 1)));
      expect(f.usage.hasBilling, isFalse);
      expect(f.usage.totalTokens, 0);
    });

    test('形状非法的 usage 被整条忽略（缺 inputTokens/outputTokens）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100, assistantMessage(
          turn: 1, step: 1, usage: <String, dynamic>{'cacheReadTokens': 100})));
      expect(f.usage.cacheReadTokens, 0);
      expect(f.usage.hasBilling, isFalse);
    });

    test('cache 桶给了非法负值也整条忽略（zod nonnegative 口径）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100, assistantMessage(
          turn: 1, step: 1, usage: <String, dynamic>{
        'inputTokens': 10,
        'outputTokens': 2,
        'cacheReadTokens': -1,
      })));
      expect(f.usage.hasBilling, isFalse, reason: '非法样本作废，不当 0 兜底');
    });

    test('hasBilling 决定 UsagePill 画不画（原版 StatsPills.tsx:302）', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(output: 5))));
      expect(f.usage.hasBilling, isTrue);
    });
  });

  group('非原版路径：流式临时用量（accumulateUsage）', () {
    test('最后一条 usage chunk 覆盖，不累加（一条 usage 是一次请求的样本）', () {
      final f = SessionStatsFolder();
      f.accumulateUsage(<String, dynamic>{
        'type': 'usage',
        'usage': usageOf(input: 10, output: 1),
      });
      f.accumulateUsage(<String, dynamic>{
        'type': 'usage',
        'usage': usageOf(input: 20, output: 2),
      });
      expect(f.liveUsage?.uncachedInputTokens, 20);
      expect(f.liveUsage?.outputTokens, 2);
      expect(f.displayUsage.uncachedInputTokens, 20);
    });

    test('事件值到达后清空临时值（事件值覆盖流式值）', () {
      final f = SessionStatsFolder();
      f.accumulateUsage(<String, dynamic>{
        'type': 'usage',
        'usage': usageOf(input: 99, output: 9),
      });
      expect(f.liveUsage, isNotNull);
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 50, output: 5))));
      expect(f.liveUsage, isNull, reason: '事件值到了就清空临时值');
      expect(f.usage.uncachedInputTokens, 50);
      expect(f.displayUsage.uncachedInputTokens, 50, reason: '不再回落 99');
    });

    test('非 usage 类型的 chunk 被忽略', () {
      final f = SessionStatsFolder();
      f.accumulateUsage(<String, dynamic>{
        'type': 'text-delta',
        'text': 'a',
      });
      expect(f.liveUsage, isNull);
    });
  });

  group('reset：等价于原版 definition 的 init()', () {
    test('reset 后计数、用量、在飞边界全部归零', () {
      final f = SessionStatsFolder();
      f.apply(ev('step/start', 1, 1000, {'turn': 1, 'step': 1}));
      f.apply(ev('assistant/message', 2, 2000,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10, cacheRead: 500))));
      f.apply(ev('step/end', 3, 2100, {'turn': 1, 'step': 1}));
      f.apply(ev('tool/call', 4, 2200,
          <String, dynamic>{'turn': 1, 'step': 1, 'callId': 'pending', 'name': 'read', 'arguments': '{}'}));
      expect(f.stats.steps, 1);
      expect(f.usage.cacheReadTokens, 500);

      f.reset();

      expect(f.stats, const WindowStats());
      expect(f.usage, const TokenUsageTotals());
      expect(f.stats.steps, 0);
      expect(f.stats.turns, 0);
      expect(f.stats.llmMs, 0);
      expect(f.usage.totalTokens, 0);
      // 残留的 pending 不能让新会话第一次 tool/result 命中旧时刻
      f.apply(toolResult(5, 9000, 'pending', turn: 1, step: 1));
      expect(f.stats.toolMs, 0);
    });

    test('reset 后同 (turn,step) 的重放按新值累加，不被旧 last 槽误判为替换', () {
      final f = SessionStatsFolder();
      f.apply(ev('assistant/message', 1, 100,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 100, output: 10))));
      f.reset();
      f.apply(ev('assistant/message', 2, 200,
          assistantMessage(turn: 1, step: 1, usage: usageOf(input: 200, output: 20))));
      expect(f.usage.uncachedInputTokens, 200);
    });
  });

  group('未知事件与整段折叠入口', () {
    test('未知事件类型被忽略（插件会写自定义类型，projection.ts:189-191）', () {
      final f = SessionStatsFolder();
      f.apply(ev('plugin/custom-thing', 1, 100, <String, dynamic>{'x': 1}));
      f.apply(ev('step/end', 2, 200, {'turn': 1, 'step': 1}));
      expect(f.stats.steps, 1);
    });

    test('foldSessionStats 一次折叠出两个值', () {
      final events = <SessionEvent>[
        ev('step/start', 1, 1000, {'turn': 1, 'step': 1}),
        ev('assistant/attempt', 2, 1100, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'stream': <Object?>[
            <String, dynamic>{
              'type': 'chunk',
              'time': 1200,
              'chunk': <String, dynamic>{'type': 'text-delta', 'index': 0, 'text': 'a'},
            },
          ],
        }),
        ev('assistant/message', 3, 2200,
            assistantMessage(turn: 1, step: 1, usage: usageOf(input: 500, output: 50, cacheRead: 4500))),
        ev('step/end', 4, 2300, {'turn': 1, 'step': 1}),
      ];
      final (stats, usage) = foldSessionStats(events);
      expect(stats.turns, 1);
      expect(stats.steps, 1);
      expect(stats.llmMs, 1200);
      expect(stats.ttftMs, 200, reason: '1200 - 1000');
      expect(stats.ttftSteps, 1);
      expect(stats.decodeMs, 1000, reason: '2200 - 1200');
      expect(stats.decodeTokens, 50);
      expect(usage.billedInputTokens, 5000);
      expect(usage.totalTokens, 5050);
    });
  });

  group('assistantStepReading（原版 turn-metrics.ts:34-42）', () {
    test('三段都齐：ttft / decode / outputTokens 都有值', () {
      final r = assistantStepReading(
        completedTime: 3000,
        stepStartTime: 1000,
        firstTokenTime: 1500,
        usage: usageOf(output: 40),
      );
      expect(r.ttftMs, 500);
      expect(r.decodeMs, 1500);
      expect(r.outputTokens, 40);
    });

    test('没有 stepStartTime：ttft 为 null 但 decode 仍有值（原版只查 firstTokenTime）', () {
      final r = assistantStepReading(
        completedTime: 3000,
        firstTokenTime: 1500,
        usage: usageOf(output: 40),
      );
      expect(r.ttftMs, isNull);
      expect(r.decodeMs, 1500, reason: 'decode 只要 firstTokenTime');
      expect(r.outputTokens, 40);
    });

    test('没有 firstTokenTime：ttft 与 decode 都是 null', () {
      final r = assistantStepReading(
        completedTime: 3000,
        stepStartTime: 1000,
        usage: usageOf(output: 40),
      );
      expect(r.ttftMs, isNull);
      expect(r.decodeMs, isNull);
      expect(r.outputTokens, 40);
    });

    test('outputTokens 非法时为 null（不兜底成 0，projection.ts:97-104 口径）', () {
      expect(
        assistantStepReading(completedTime: 3000, usage: <String, dynamic>{'outputTokens': -1}).outputTokens,
        isNull,
      );
      expect(
        assistantStepReading(completedTime: 3000, usage: <String, dynamic>{'outputTokens': 'x'}).outputTokens,
        isNull,
      );
      expect(
        assistantStepReading(completedTime: 3000, usage: null).outputTokens,
        isNull,
      );
    });

    test('时钟回跳被夹到 0（两段都走 Math.max(0, ...)）', () {
      // 让两次相减都为负：firstTokenTime 早于 stepStartTime，
      // completedTime 又早于 firstTokenTime。
      final r = assistantStepReading(
        completedTime: 1000,
        stepStartTime: 2500,
        firstTokenTime: 2000,
      );
      expect(r.ttftMs, 0, reason: '2000 - 2500 = -500 -> 0');
      expect(r.decodeMs, 0, reason: '1000 - 2000 = -1000 -> 0');
    });
  });

  group('wire 视图读入（将来接宿主投影时用）', () {
    test('WindowStats.fromJson 读原版 viewSchema 的八个字段', () {
      final s = WindowStats.fromJson(<String, dynamic>{
        'turns': 476,
        'steps': 9489,
        'llmMs': 1234,
        'toolMs': 567,
        'ttftMs': 890,
        'ttftSteps': 12,
        'decodeMs': 4567,
        'decodeTokens': 15700,
      });
      expect(s.turns, 476);
      expect(s.steps, 9489);
      expect(s.decodeTokens, 15700);
    });

    test('TokenUsageTotals.fromJson 读四个桶', () {
      final u = TokenUsageTotals.fromJson(<String, dynamic>{
        'uncachedInputTokens': 120,
        'outputTokens': 40,
        'cacheReadTokens': 4000,
        'cacheWriteTokens': 7,
      });
      expect(u.billedInputTokens, 4127);
      expect(u.totalTokens, 4167);
    });

    test('缺失/非法字段按 0（客户端不能整条拒收）', () {
      expect(WindowStats.fromJson(<String, dynamic>{}), const WindowStats());
      expect(
        WindowStats.fromJson(<String, dynamic>{'turns': -5, 'steps': 'x'}),
        const WindowStats(),
      );
      expect(TokenUsageTotals.fromJson(<String, dynamic>{}), const TokenUsageTotals());
    });
  });
}
