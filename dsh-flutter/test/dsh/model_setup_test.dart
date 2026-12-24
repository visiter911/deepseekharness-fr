/// 模型配置检测：旧命名空间与当前 host（llm-pi-ai / llm-deepseek / agent-default-model）。
library;

import 'package:dsh_flutter/dsh/model_setup.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> describeOf(List<Map<String, dynamic>> namespaces) =>
    <String, dynamic>{'namespaces': namespaces};

Map<String, dynamic> ns(String id, Map<String, dynamic> value) =>
    <String, dynamic>{'ns': id, 'value': value};

void main() {
  test('全空 → 需要引导', () {
    final Map<String, dynamic> d = describeOf(<Map<String, dynamic>>[
      ns('llm', <String, dynamic>{'base_url': ''}),
      ns('models', <String, dynamic>{'providers': <Object?>[]}),
    ]);
    expect(checkModelSetup(d).configured, isFalse);
    expect(needsModelSetup(d), isTrue);
  });

  test('旧版 llm.base_url 有值 → 不引导（旧 host 兼容）', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('llm', <String, dynamic>{'base_url': 'http://x:1'}),
    ]));
    expect(r.configured, isTrue);
    expect(r.source, 'llm');
  });

  test('旧版 models.providers 非空 → 不引导', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('models', <String, dynamic>{
        'providers': <Object?>[
          <String, dynamic>{'id': 'p1'},
        ],
      }),
    ]));
    expect(r.configured, isTrue);
    expect(r.source, 'models');
  });

  test('当前 host：llm-pi-ai 有 providers → 不引导', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('llm-pi-ai', <String, dynamic>{
        'providers': <Object?>[
          <String, dynamic>{'id': 'p1'},
        ],
      }),
    ]));
    expect(r.configured, isTrue);
    expect(r.source, 'llm-pi-ai');
  });

  test('当前 host：llm-deepseek 有 model → 不引导', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('llm-deepseek', <String, dynamic>{'model': 'deepseek-v4'}),
    ]));
    expect(r.configured, isTrue);
    expect(r.source, 'llm-deepseek');
  });

  test('当前 host：agent-default-model 有值 → 不引导', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('agent-default-model', <String, dynamic>{'value': 'x'}),
    ]));
    expect(r.configured, isTrue);
    expect(r.source, 'agent-default-model');
  });

  test('当前 host 实测：llm-deepseek 的 camelCase baseURL → 不引导', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('llm-deepseek', <String, dynamic>{'baseURL': 'http://127.0.0.1:18080'},
      ),
    ]));
    expect(r.configured, isTrue);
    expect(r.source, 'llm-deepseek');
  });

  test('llm-deepseek 的 base_url（snake_case）仍然认', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('llm-deepseek', <String, dynamic>{'base_url': 'http://x:1'}),
    ]));
    expect(r.configured, isTrue);
  });
  test('全空但存在当前 host 命名空间 → 仍需要引导', () {
    final ModelSetupStatus r = checkModelSetup(describeOf(<Map<String, dynamic>>[
      ns('llm-pi-ai', <String, dynamic>{'providers': <Object?>[]}),
      ns('llm-deepseek', <String, dynamic>{'model': ''}),
      ns('agent-default-model', <String, dynamic>{'value': ''}),
    ]));
    expect(r.configured, isFalse);
  });

  test('坏数据 / 缺 namespaces 不抛异常', () {
    expect(checkModelSetup(<String, dynamic>{}).configured, isFalse);
    expect(
      checkModelSetup(<String, dynamic>{'namespaces': <Object?>[1, 'x', null]})
          .configured,
      isFalse,
    );
  });
}