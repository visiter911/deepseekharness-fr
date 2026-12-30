/// 1.9.41 round3 审计 #84/#85/#88/#89/#115 的回归证据。
library;
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/stats_fold.dart';
import 'package:dsh_flutter/dsh/token_format.dart' as tf;
import 'package:dsh_flutter/dsh/turn_usage.dart' as tu;
import 'package:flutter_test/flutter_test.dart';

SessionEvent _ev(String type, int seq, Map<String, dynamic> data) {
  final Map<String, dynamic> raw = <String, dynamic>{
    'type': type,
    'seq': seq,
    'time': 1000 + seq,
    'data': data,
    'surfaceOp': 'append',
  };
  return SessionEvent(
    type: type,
    seq: seq,
    time: 1000 + seq,
    data: data,
    surfaceOp: 'append',
    raw: raw,
  );
}

// totalTokens 是 aggregateAttempts 的必填桶（缺了整轮判不可用），测试样本要给全。
Map<String, dynamic> _usage({int input = 10, int output = 5}) =>
    <String, dynamic>{
      'inputTokens': input,
      'outputTokens': output,
      'totalTokens': input + output,
    };

Map<String, dynamic> _streamUsage({int input = 10, int output = 5}) =>
    <String, dynamic>{
      'type': 'chunk',
      'chunk': <String, dynamic>{'type': 'usage', 'usage': _usage(input: input, output: output)},
    };

void main() {
  test('#84 tool/result 从 message.toolCallId 取 id，工具计量不再失效', () {
    final StatsFolder f = StatsFolder();
    f.add(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    f.add(_ev('step/start', 2, <String, dynamic>{'turn': 1, 'step': 0}));
    f.add(_ev('tool/call', 3, <String, dynamic>{'callId': 'c1', 'name': 'read'}));
    f.add(_ev('tool/result', 4, <String, dynamic>{
      'turn': 1,
      'step': 0,
      'message': <String, dynamic>{
        'toolCallId': 'c1',
        'isError': true,
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': 'abcde'},
        ],
        'source': <String, dynamic>{'callId': 'c1'},
      },
    }));
    f.add(_ev('step/end', 5, <String, dynamic>{'turn': 1, 'step': 0}));
    final StatsStep s = f.turns().single.steps.single;
    expect(s.toolPending, 0, reason: '结果必须配上调用（旧实现恒 pending）');
    expect(s.toolMs, isNotNull, reason: '配对后必须有耗时');
    expect(s.toolErrors, 1, reason: 'isError 在 message 里也要读到');
    expect(s.toolOutputChars, 5);
  });

  test('#84 兼容：顶层 callId 仍然可用', () {
    final StatsFolder f = StatsFolder();
    f.add(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    f.add(_ev('step/start', 2, <String, dynamic>{'turn': 1, 'step': 0}));
    f.add(_ev('tool/call', 3, <String, dynamic>{'callId': 'c1', 'name': 'read'}));
    f.add(_ev('tool/result', 4, <String, dynamic>{'callId': 'c1', 'isError': false}));
    f.add(_ev('step/end', 5, <String, dynamic>{'turn': 1, 'step': 0}));
    expect(f.turns().single.steps.single.toolPending, 0);
  });

  test('#115 跨步迟到的 tool/result 补回上一步（不丢、不写错步）', () {
    final StatsFolder f = StatsFolder();
    f.add(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    f.add(_ev('step/start', 2, <String, dynamic>{'turn': 1, 'step': 0}));
    f.add(_ev('tool/call', 3, <String, dynamic>{'callId': 'c1', 'name': 'bg'}));
    f.add(_ev('step/end', 4, <String, dynamic>{'turn': 1, 'step': 0}));
    f.add(_ev('step/start', 5, <String, dynamic>{'turn': 1, 'step': 1}));
    f.add(_ev('tool/result', 6, <String, dynamic>{
      'turn': 1,
      'step': 0,
      'message': <String, dynamic>{
        'toolCallId': 'c1',
        'isError': false,
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': 'done'},
        ],
      },
    }));
    f.add(_ev('step/end', 7, <String, dynamic>{'turn': 1, 'step': 1}));
    final List<StatsStep> steps = f.turns().single.steps;
    expect(steps.length, 2);
    expect(steps[0].toolPending, 0, reason: '迟到结果要补回发起它的那一步');
    expect(steps[0].toolOutputChars, 4);
    expect(steps[1].calls, isEmpty, reason: '不能写进下一步');
  });

  test('#115 step/end 之后到达的 retry 不再污染已结束步', () {
    final StatsFolder f = StatsFolder();
    f.add(_ev('turn/start', 1, <String, dynamic>{'turn': 1}));
    f.add(_ev('step/start', 2, <String, dynamic>{'turn': 1, 'step': 0}));
    f.add(_ev('step/end', 3, <String, dynamic>{'turn': 1, 'step': 0}));
    f.add(_ev('llm/retry', 4, <String, dynamic>{'turn': 1, 'step': 0}));
    final List<StatsStep> steps = f.turns().single.steps;
    expect(steps.length, 1);
    expect(steps[0].retries, 0, reason: '已结束的步不该被后续 retry 改写');
  });

  test('#85 重试轮：attempt 内嵌 stream usage + llm/retry 不再恒 invalid', () {
    final List<tu.TurnUsageEvent> events = <tu.TurnUsageEvent>[
      tu.TurnUsageEvent(type: 'turn/start', data: <String, dynamic>{'turn': 1}),
      tu.TurnUsageEvent(type: 'step/start', data: <String, dynamic>{'turn': 1, 'step': 1}),
      tu.TurnUsageEvent(
        type: 'assistant/attempt',
        data: <String, dynamic>{
          'turn': 1,
          'step': 1,
          'stream': <Map<String, dynamic>>[_streamUsage(input: 100, output: 0)],
        },
      ),
      tu.TurnUsageEvent(type: 'llm/retry', data: <String, dynamic>{'turn': 1, 'step': 1}),
      tu.TurnUsageEvent(type: 'llm/retry-started', data: <String, dynamic>{'turn': 1, 'step': 1}),
      tu.TurnUsageEvent(
        type: 'assistant/message',
        data: <String, dynamic>{
          'turn': 1,
          'step': 1,
          'usage': _usage(input: 100, output: 50),
          'message': <String, dynamic>{
            'source': <String, dynamic>{'provider': 'deepseek', 'model': 'deepseek-v4'},
          },
        },
      ),
      tu.TurnUsageEvent(type: 'step/end', data: <String, dynamic>{'turn': 1, 'step': 1}),
      tu.TurnUsageEvent(
        type: 'turn/end',
        data: <String, dynamic>{'turn': 1, 'reason': <String, dynamic>{'kind': 'completed'}},
      ),
    ];
    final tu.TurnTokenUsage? u = tu.deriveTurnTokenUsage(events);
    expect(u, isNotNull, reason: '带重试的轮不该恒判 invalid');
    expect(u!.outputTokens, 50);
  });

  test('#88 负数千分位不再输出 -,123', () {
    expect(tf.formatExactTokens(-123), '-123');
    expect(tf.formatExactTokens(-1234567), '-1,234,567');
    expect(tf.formatExactTokens(1234567), '1,234,567');
    expect(tu.formatExactTokens(-123), tf.formatExactTokens(-123));
  });

  test('#89 同名格式化函数已去重：算法同一份（显式传同一精度后必须逐字相等）', () {
    for (final int v in <int>[0, 7, 999, 1000, 123456, 1000000, 1234567]) {
      expect(tf.formatTokens(v), tu.formatTokens(v), reason: 'formatTokens 同值 ($v)');
      expect(tf.formatExactTokens(v), tu.formatExactTokens(v),
          reason: 'formatExactTokens 同值 ($v)');
    }
    // #89 的核心是「只有一份算法」。两个库的**默认精度**各自保持历史口径
    // （token_format 0 位 / turn_usage 1 位），所以这里显式传同一精度来证明
    // 它们确实是同一份实现，而不是各留一套循环。
    for (final List<int> p in <List<int>>[
      <int>[85, 100],
      <int>[853, 1000],
      <int>[999, 1000],
    ]) {
      for (final int places in <int>[0, 1]) {
        expect(
          tf.formatCacheHitPercent(p[0], p[1], places),
          tu.formatCacheHitPercent(p[0], p[1], decimalPlaces: places),
          reason: '同精度 $places 位必须逐字相等 (${p[0]}/${p[1]})',
        );
      }
    }
  });
}
