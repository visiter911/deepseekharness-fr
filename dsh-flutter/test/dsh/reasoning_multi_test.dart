/// 1.9.44 推理等级多选点亮的回归。
library;
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('7 档标签与强弱', () {
    test('七档齐全且升序', () {
      expect(kAllReasoningLevels,
          <String>['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']);
    });

    test('每一档都有可读标签', () {
      expect(reasoningLabelOf('none'), '无');
      expect(reasoningLabelOf('minimal'), '最低');
      expect(reasoningLabelOf('low'), '低');
      expect(reasoningLabelOf('medium'), '中');
      expect(reasoningLabelOf('high'), '高');
      expect(reasoningLabelOf('xhigh'), '很高');
      expect(reasoningLabelOf('max'), '最高');
      // 未知值回落「无」。
      expect(reasoningLabelOf('bogus'), '无');
    });

    test('rank 严格随档位递增', () {
      final List<int> ranks = <int>[
        for (final String lv in kAllReasoningLevels) reasoningRankOf(lv),
      ];
      for (int i = 1; i < ranks.length; i += 1) {
        expect(ranks[i], greaterThan(ranks[i - 1]));
      }
      expect(reasoningRankOf('none'), 0);
      expect(reasoningRankOf('max'), 6);
    });
  });

  group('ModelOption.reasoningLevels 解析', () {
    test('读了就按升序归一（乱序/非法值被理顺/丢弃）', () {
      final ModelOption m = ModelOption.fromJson(<String, dynamic>{
        'id': 'm1',
        'reasoning': 'max',
        'reasoning_levels': <Object?>['max', 'high', 'bogus', 'minimal'],
      });
      expect(m.reasoningLevels, <String>['minimal', 'high', 'max']);
      expect(m.reasoning, 'max', reason: '旧字段原样保留');
    });

    test('缺字段 = 空集合（老内核）', () {
      final ModelOption m = ModelOption.fromJson(<String, dynamic>{'id': 'm2'});
      expect(m.reasoningLevels, isEmpty);
    });
  });

  group('DshClient.reasoningChoices', () {
    test('模型有 reasoning_levels（非空）-> 就用它（可跨档，如 高+最高）', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'deepseek-v4',
            'reasoning': 'max',
            'reasoning_levels': <Object?>['high', 'max'],
          },
        ],
        'default': <String, dynamic>{'model': 'deepseek-v4'},
      });
      expect(c.reasoningChoices, <String>['high', 'max'],
          reason: '手动点亮的集合应原样采用（含跨档）');
    });

    test('没有 reasoning_levels（老数据）-> 回落「none..上限」', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'deepseek-chat', 'reasoning': 'medium'},
        ],
        'default': <String, dynamic>{'model': 'deepseek-chat'},
      });
      expect(c.reasoningChoices, <String>['none', 'minimal', 'low', 'medium'],
          reason: '旧逻辑：none 到上限 medium 全列');
    });
  });
}