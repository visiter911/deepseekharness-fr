/// 批次 2 协议对齐：`models` 命名空间（models/catalog + models/initializeDefaultModel）。
///
/// 期望全部来自 rc2 原版（行号逐条用 `git show dsh-v0.3.0-rc.2:` 核过）：
///   * api/settings-controller/src/models.ts:112-114（构造函数 `super(ctx,
///     'modelController', { namespace: 'models' })`）、:121-122（@Remote
///     initializeDefaultModel）、:143-146（@Remote catalog）；
///   * 同文件 :68（routableProviders 由非空分组生成）、:70（failures）；
///   * api/settings-controller/src/types.ts:30-33（两个错误码）、
///     :42-92（ModelCatalog 及其 ModelCatalogFailure :72-77）；
///   * api/session-controller/src/types.ts：目录类型自 session-controller 迁出。
///
/// 这里验的是**客户端解析**：rc2 的 failures/routableProviders 进位面，
/// 以及老内核（只给 session/modelCatalog 的旧形状）照样能解析。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('models/catalog 的 rc2 字段', () {
    test('failures 单独列出读不到的 provider，不影响其它分组', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'default': <String, dynamic>{'provider': 'demo', 'model': 'm1'},
        'routableProviders': <Object?>['demo'],
        'groups': <Object?>[
          <String, dynamic>{
            'id': 'demo',
            'name': 'Demo',
            'models': <Object?>[
              <String, dynamic>{'id': 'm1', 'name': 'M1'},
            ],
          },
        ],
        // rc2 ModelCatalog.failures（types.ts:72-77）。
        'failures': <Object?>[
          <String, dynamic>{'id': 'broken', 'name': 'Broken', 'message': 'boom'},
          // 没有 id 的条目不算一个 provider 失败项（不伪造）。
          <String, dynamic>{'name': 'NoId'},
        ],
      });
      expect(c.modelOptions, hasLength(1));
      expect(c.selectedModel, 'm1');
      expect(c.modelCatalogFailures, hasLength(1),
          reason: '只收有 id 的失败项');
      expect(c.modelCatalogFailures.single.id, 'broken');
      expect(c.modelCatalogFailures.single.name, 'Broken');
      expect(c.modelCatalogFailures.single.message, 'boom');
      expect(c.modelCatalogFailure, isNull, reason: '有失败项不等于整份目录失败');
    });

    test('没有 failures 键（老内核）：空表，不伪造失败项', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'groups': <Object?>[
          <String, dynamic>{
            'id': 'deepseek',
            'models': <Object?>[
              <String, dynamic>{'id': 'deepseek-v4'},
            ],
          },
        ],
      });
      expect(c.modelCatalogFailures, isEmpty);
      expect(c.modelOptions.single.provider, 'deepseek');
    });

    test('重复加载会先清掉旧的 failures（不累积）', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'failures': <Object?>[
          <String, dynamic>{'id': 'a', 'name': 'A', 'message': 'x'},
        ],
      });
      expect(c.modelCatalogFailures, hasLength(1));
      await c.applyModelCatalogForTest(<String, dynamic>{
        'groups': <Object?>[
          <String, dynamic>{'id': 'g', 'models': <Object?>[]},
        ],
      });
      expect(c.modelCatalogFailures, isEmpty);
    });
  });

  group('ModelCatalogProviderFailure', () {
    test('fromJson 缺 name 时回落到 id', () {
      final ModelCatalogProviderFailure f =
          ModelCatalogProviderFailure.fromJson(<String, dynamic>{'id': 'p1'});
      expect(f.id, 'p1');
      expect(f.name, 'p1');
      expect(f.message, '');
    });
  });
}