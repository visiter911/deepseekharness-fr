/// W1Chat 批次：本轮 token 用量（原版 `dsh-token-meter/src/turn-usage.ts` 与
/// `ui-chat/src/client/chat/token-format.ts`）。
///
/// 测真实行为：状态机（缺边界/矛盾总量/缺样本 → 整段不可用）、多个尝试的聚合
/// （可选桶「每次都报才存在」、routes 去重）、紧凑/精确格式化、缓存命中不四舍五入成 100%。
library;

import 'package:dsh_flutter/dsh/turn_usage.dart';
import 'package:dsh_flutter/ui/turn_usage_card.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _usage({
  int input = 10,
  int output = 5,
  int? cacheRead,
  int? cacheWrite,
  int? reasoning,
  int? total,
}) => <String, dynamic>{
  'inputTokens': input,
  'outputTokens': output,
  'cacheReadTokens': ?cacheRead,
  'cacheWriteTokens': ?cacheWrite,
  'reasoningTokens': ?reasoning,
  'totalTokens': ?total,
};

TurnUsageEvent _ev(String type, Map<String, dynamic> data) =>
    TurnUsageEvent(type: type, data: data);

/// 一条正常的单尝试轮次：turn/start → step/start → assistant/message → step/end → turn/end。
List<TurnUsageEvent> _singleAttempt({
  String provider = 'deepseek',
  String model = 'deepseek-v4',
  Map<String, dynamic>? usage,
}) => <TurnUsageEvent>[
  _ev('turn/start', <String, dynamic>{'turn': 1}),
  _ev('step/start', <String, dynamic>{'turn': 1, 'step': 1}),
  _ev('assistant/message', <String, dynamic>{
    'turn': 1,
    'step': 1,
    'usage': usage ?? _usage(),
    'message': <String, dynamic>{
      'source': <String, dynamic>{'provider': provider, 'model': model},
    },
  }),
  _ev('step/end', <String, dynamic>{'turn': 1, 'step': 1}),
  _ev('turn/end', <String, dynamic>{'turn': 1, 'reason': <String, dynamic>{'kind': 'completed'}}),
];

void main() {
  group('deriveTurnTokenUsage（turn-usage.ts:178-274）', () {
    test('单尝试：总量与三桶正确', () {
      final TurnTokenUsage? u = deriveTurnTokenUsage(
        _singleAttempt(usage: _usage(input: 120, output: 80, total: 200)),
      );
      expect(u, isNotNull);
      expect(u!.uncachedInputTokens, 120);
      expect(u.outputTokens, 80);
      expect(u.totalTokens, 200);
      expect(u.cacheReadTokens, isNull, reason: '没报的桶不造');
      expect(u.routes, <TurnTokenUsageRoute>[
        const TurnTokenUsageRoute(provider: 'deepseek', model: 'deepseek-v4'),
      ]);
    });

    test('缓存桶 + 推理都报：聚合成整轮值', () {
      final TurnTokenUsage? u = deriveTurnTokenUsage(
        _singleAttempt(
          usage: _usage(input: 1000, output: 200, cacheRead: 8000, cacheWrite: 100, reasoning: 50, total: 9300),
        ),
      );
      expect(u!.cacheReadTokens, 8000);
      expect(u.cacheWriteTokens, 100);
      expect(u.reasoningTokens, 50);
    });

    test('缺 turn/end：整段不可用（不推断）', () {
      final List<TurnUsageEvent> events = _singleAttempt()..removeLast();
      expect(deriveTurnTokenUsage(events), isNull);
    });

    test('缺 step/end：状态机停在 open，整段不可用', () {
      final List<TurnUsageEvent> events = _singleAttempt();
      events.removeWhere((TurnUsageEvent e) => e.type == 'step/end');
      expect(deriveTurnTokenUsage(events), isNull);
    });

    test('没有 usage 样本：整段不可用', () {
      final List<TurnUsageEvent> events = _singleAttempt();
      final int idx = events.indexWhere((TurnUsageEvent e) => e.type == 'assistant/message');
      events[idx] = _ev('assistant/message', <String, dynamic>{
        'turn': 1,
        'step': 1,
        'message': <String, dynamic>{'source': <String, dynamic>{'provider': 'p', 'model': 'm'}},
      });
      expect(deriveTurnTokenUsage(events), isNull);
    });

    test('精确总量与三桶矛盾：整段不可用（turn-usage.ts:104-106）', () {
      final TurnTokenUsage? u = deriveTurnTokenUsage(
        _singleAttempt(usage: _usage(input: 100, output: 10, cacheRead: 50, cacheWrite: 50, total: 150)),
      );
      expect(u, isNull, reason: 'exactPrompt=140 ≠ knownPrompt=200');
    });

    test('推理大于输出：整段不可用（:88-90）', () {
      expect(
        deriveTurnTokenUsage(_singleAttempt(usage: _usage(output: 5, reasoning: 9, total: 15))),
        isNull,
      );
    });

    test('同一步的重试：落到 settled 后作废，整段不可用（turn-usage.ts:252-261）', () {
      // 内核在退避前就落 llm/retry（engine.cc:7592），此时该步已由 message 结算，
      // 原版把这种「settled 之后又来 retry」判为矛盾 —— 不推断用量。
      final TurnTokenUsage? u = deriveTurnTokenUsage(<TurnUsageEvent>[
        _ev('turn/start', <String, dynamic>{'turn': 2}),
        _ev('step/start', <String, dynamic>{'turn': 2, 'step': 1}),
        _ev('assistant/message', <String, dynamic>{
          'turn': 2, 'step': 1, 'usage': _usage(input: 10, output: 5, total: 15),
          'message': <String, dynamic>{'source': <String, dynamic>{'provider': 'p1', 'model': 'm1'}},
        }),
        _ev('llm/retry', <String, dynamic>{'turn': 2, 'step': 1}),
        _ev('llm/retry-started', <String, dynamic>{'turn': 2, 'step': 1}),
        _ev('step/end', <String, dynamic>{'turn': 2, 'step': 1}),
        _ev('turn/end', <String, dynamic>{'turn': 2, 'reason': <String, dynamic>{'kind': 'completed'}}),
      ]);
      expect(u, isNull);
    });

    test('只发了 assistant/attempt 的那次尝试也计入（`turn-usage.ts:226-238`）', () {
      final TurnTokenUsage? u = deriveTurnTokenUsage(<TurnUsageEvent>[
        _ev('turn/start', <String, dynamic>{'turn': 3}),
        _ev('step/start', <String, dynamic>{'turn': 3, 'step': 1}),
        _ev('assistant/attempt', <String, dynamic>{'turn': 3, 'step': 1, 'usage': _usage(input: 10, output: 5, total: 15)}),
        _ev('assistant/attempt', <String, dynamic>{'turn': 3, 'step': 1, 'usage': _usage(input: 20, output: 6, total: 26)}),
        _ev('assistant/message', <String, dynamic>{'turn': 3, 'step': 1, 'usage': _usage(input: 30, output: 7, total: 37)}),
        _ev('step/end', <String, dynamic>{'turn': 3, 'step': 1}),
        _ev('turn/end', <String, dynamic>{'turn': 3, 'reason': <String, dynamic>{'kind': 'completed'}}),
      ]);
      expect(u, isNotNull);
      expect(u!.totalTokens, 78);
      // 两次尝试都没带 provider/model 归属 → 没有「每一次都归属」，routes 缺席
      expect(u.routes, isNull);
    });

    test('可选桶：同一步里一次没报 → 整段缺席（every 判据）', () {
      final TurnTokenUsage? u = deriveTurnTokenUsage(<TurnUsageEvent>[
        _ev('turn/start', <String, dynamic>{'turn': 4}),
        _ev('step/start', <String, dynamic>{'turn': 4, 'step': 1}),
        _ev('assistant/attempt', <String, dynamic>{'turn': 4, 'step': 1, 'usage': _usage(input: 10, output: 5, cacheRead: 100, cacheWrite: 100, total: 215)}),
        _ev('assistant/attempt', <String, dynamic>{'turn': 4, 'step': 1, 'usage': _usage(input: 7, output: 3, total: 10)}),
        _ev('assistant/message', <String, dynamic>{'turn': 4, 'step': 1, 'usage': _usage(input: 20, output: 4, total: 24)}),
        _ev('step/end', <String, dynamic>{'turn': 4, 'step': 1}),
        _ev('turn/end', <String, dynamic>{'turn': 4, 'reason': <String, dynamic>{'kind': 'completed'}}),
      ]);
      expect(u, isNotNull);
      // 最后一次 message 的尝试没报缓存桶 → 可选桶整段缺席（turn-usage.ts:136-138 的 every 判据）
      expect(u!.cacheReadTokens, isNull);
      expect(u.cacheWriteTokens, isNull);
      expect(u.totalTokens, 215 + 10 + 24);
    });

    test('无总量但有读写两桶：按 knownPrompt+output 推总量（:108-113）', () {
      final TurnTokenUsage? u = deriveTurnTokenUsage(
        _singleAttempt(usage: _usage(input: 10, output: 5, cacheRead: 20, cacheWrite: 30)),
      );
      expect(u!.totalTokens, 65);
    });
  });

  group('格式化（token-format.ts:9-30）', () {
    test('formatTokens：千以下原样、K/M 一位小数、百以上取整', () {
      expect(formatTokens(517), '517');
      expect(formatTokens(999), '999');
      expect(formatTokens(1000), '1K');
      expect(formatTokens(12200), '12.2K');
      expect(formatTokens(517000), '517K');
      expect(formatTokens(1200000), '1.2M');
      expect(formatTokens(2500), '2.5K');
    });

    test('formatExactTokens：按三位分组', () {
      expect(formatExactTokens(7), '7');
      expect(formatExactTokens(999), '999');
      expect(formatExactTokens(1000), '1,000');
      expect(formatExactTokens(1234567), '1,234,567');
    });

    test('盘信息：turnUsageExactCount / turnUsageConsumedLabel 用同一批文案', () {
      expect(turnUsageExactCount(1234), '1,234 tok');
      const TurnTokenUsage usage = TurnTokenUsage(
        uncachedInputTokens: 1000,
        outputTokens: 5200,
        totalTokens: 6200,
      );
      expect(turnUsageConsumedLabel(usage), '用量 6.2K');
      expect(turnUsageExactCount(usage.totalTokens), '6,200 tok');
    });
  });

  group('formatCacheHitPercent（token-format.ts:67-98）', () {
    test('整数命中与全命中', () {
      // token-format.ts:52-57：小数位为 0 时不补尾零，所以 0% 就是 "0"。
      expect(formatCacheHitPercent(0, 1000), '0');
      // displayPercentUnits（token-format.ts:52-57）：整十分位不补 ".0"。
      expect(formatCacheHitPercent(500, 1000), '50');
      expect(formatCacheHitPercent(505, 1000), '50.5');
      expect(formatCacheHitPercent(999, 1000), '99.9');
      expect(formatCacheHitPercent(1000, 1000), '100');
    });

    test('没有提示输入时不可算（返回 null）', () {
      expect(formatCacheHitPercent(0, 0), isNull);
    });

    test('半命中不会被四舍五入成 100%', () {
      final String? hit = formatCacheHitPercent(1999, 2000);
      expect(hit, isNotNull);
      expect(hit, isNot('100'));
      expect(double.parse(hit!), lessThan(100));
    });
  });

  group('明细行（TurnUsagePanel.tsx:69-104）', () {
    test('顺序：模型 → 缓存命中 → 未缓存输入 → 缓存读取 → 缓存写入 → 输出', () {
      const TurnTokenUsage usage = TurnTokenUsage(
        uncachedInputTokens: 1000,
        outputTokens: 200,
        totalTokens: 9200,
        cacheReadTokens: 8000,
        cacheWriteTokens: 100,
        routes: <TurnTokenUsageRoute>[
          TurnTokenUsageRoute(provider: 'deepseek', model: 'v4'),
        ],
      );
      final List<TurnUsageDetail> rows = turnUsageDetails(usage);
      expect(rows.map((TurnUsageDetail r) => r.label).toList(), <String>[
        '提供方 / 模型',
        '缓存命中',
        '未缓存输入',
        '缓存读取',
        '缓存写入',
        '输出',
      ]);
      expect(rows.first.value, 'deepseek/v4');
    });

    test('没有缓存桶时不画那两行（可选存在性）', () {
      const TurnTokenUsage usage = TurnTokenUsage(
        uncachedInputTokens: 30,
        outputTokens: 10,
        totalTokens: 40,
      );
      final List<TurnUsageDetail> rows = turnUsageDetails(usage);
      expect(rows.map((TurnUsageDetail r) => r.label).toList(), <String>['未缓存输入', '输出']);
      expect(rows.last.value, '10 tok');
    });

    test('推理注脚', () {
      const TurnTokenUsage usage = TurnTokenUsage(
        uncachedInputTokens: 1,
        outputTokens: 50,
        totalTokens: 51,
        reasoningTokens: 12,
      );
      expect(turnUsageReasoningNote(usage), '（其中推理 12 tok）');
      expect(turnUsageReasoningNote(const TurnTokenUsage(
        uncachedInputTokens: 1, outputTokens: 50, totalTokens: 51,
      )), isNull);
    });
  });
}
