/// 批次 2 · r2i 验收修复（B2-FLUTTER-AUDIT 的 M1/M2/M3）。
///
/// 期望来自 rc2：
///   * models.ts:112-114（构造函数里的 namespace:'models'）、:121-122（@Remote
///     initializeDefaultModel）、:143-146（@Remote catalog）；
///   * models.ts:68（routableProviders = 分组 id）、:70（failures）；
///   * types.ts:72-77（ModelCatalogFailure）、:87-92（ModelCatalog）；
///   * 调用点 ui-settings-account/src/client/index.ts:147-160（登录成功后调一次）；
///   * 端点不存在 = 内核 `gateway/not-found`（foundation/status.cc:11）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一个可控的 RPC 替身：按端点名返回/抛出。
DshRpcTransport _rpc({
  Map<String, dynamic>? catalog,
  Object? catalogError,
  Map<String, dynamic>? alias,
  Object? aliasError,
  List<String>? calls,
}) {
  return (String endpoint, Map<String, dynamic> args) async {
    calls?.add(endpoint);
    if (endpoint == 'models/catalog') {
      if (catalogError != null) throw catalogError;
      return catalog!;
    }
    if (endpoint == 'session/modelCatalog') {
      if (aliasError != null) throw aliasError;
      return alias!;
    }
    throw StateError('没有安排 $endpoint');
  };
}

DshRpcError _err(String endpoint, String code) =>
    DshRpcError('rpc $endpoint: $code x', endpoint: endpoint, code: code);

void main() {
  group('M3：_loadModels 主名 / 回退路径', () {
    test('主名可用：只打一次 models/catalog，不碰旧别名', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final List<String> calls = <String>[];
      await c.loadModelsWithTransportForTest(_rpc(
        calls: calls,
        catalog: <String, dynamic>{
          'default': <String, dynamic>{'provider': 'p', 'model': 'm'},
          'groups': <Object?>[
            <String, dynamic>{
              'id': 'p',
              'models': <Object?>[<String, dynamic>{'id': 'm'}],
            },
          ],
        },
        alias: <String, dynamic>{'groups': <Object?>[]},
      ));
      expect(calls, <String>['models/catalog']);
      expect(c.modelOptions.single.id, 'm', reason: '目录解析照旧');
      expect(c.modelCatalogFailure, isNull);
    });

    test('端点不存在（gateway/not-found）：退回 session/modelCatalog', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final List<String> calls = <String>[];
      await c.loadModelsWithTransportForTest(_rpc(
        calls: calls,
        catalogError: _err('models/catalog', 'gateway/not-found'),
        alias: <String, dynamic>{
          'groups': <Object?>[
            <String, dynamic>{
              'id': 'legacy',
              'models': <Object?>[<String, dynamic>{'id': 'old-model'}],
            },
          ],
        },
      ));
      expect(calls, <String>['models/catalog', 'session/modelCatalog']);
      expect(c.modelOptions.single.id, 'old-model');
      expect(c.modelOptions.single.provider, 'legacy');
      expect(c.modelCatalogFailure, isNull);
    });

    test('端点存在但报别的错：不退回，整次记失败（不吞真实错误）', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final List<String> calls = <String>[];
      await c.loadModelsWithTransportForTest(_rpc(
        calls: calls,
        catalogError: _err('models/catalog', 'gateway/internal'),
        alias: <String, dynamic>{'groups': <Object?>[]},
      ));
      expect(calls, <String>['models/catalog'], reason: '真实错误不许被别名掩掉');
      expect(c.modelCatalogFailure, contains('gateway/internal'));
      expect(c.modelOptions, isEmpty);
    });

    test('gateway/unsupported 也算「端点不存在」', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final List<String> calls = <String>[];
      await c.loadModelsWithTransportForTest(_rpc(
        calls: calls,
        catalogError: _err('models/catalog', 'gateway/unsupported'),
        alias: <String, dynamic>{'groups': <Object?>[]},
      ));
      expect(calls, hasLength(2));
    });
  });

  group('M2：routableProviders 进面', () {
    test('解析成 provider id 列表；非字符串/空串丢弃', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'routableProviders': <Object?>['demo', '', 42, 'second'],
        'groups': <Object?>[
          <String, dynamic>{
            'id': 'demo',
            'models': <Object?>[
              <String, dynamic>{'id': 'm1'},
            ],
          },
        ],
      });
      expect(c.routableProviders, <String>['demo', 'second']);
    });

    test('缺键（老内核）：空表，不伪造', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'groups': <Object?>[
          <String, dynamic>{
            'id': 'g',
            'models': <Object?>[<String, dynamic>{'id': 'x'}],
          },
        ],
      });
      expect(c.routableProviders, isEmpty);
    });

    test('重复加载不累积', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'routableProviders': <Object?>['a'],
      });
      expect(c.routableProviders, <String>['a']);
      await c.applyModelCatalogForTest(<String, dynamic>{
        'routableProviders': <Object?>['b'],
      });
      expect(c.routableProviders, <String>['b']);
    });
  });

  group('M1：initializeDefaultModel 薄封装', () {
    test('成功：返回 null，只打一次新端点', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final List<String> calls = <String>[];
      final String? err = await c.initializeDefaultModelWithTransportForTest(
        (String endpoint, Map<String, dynamic> args) async {
          calls.add(endpoint);
          return <String, dynamic>{'changed': true};
        },
      );
      expect(calls, <String>['models/initializeDefaultModel']);
      expect(err, isNull);
    });

    test('两个稳定子码原样带出', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      for (final String code in <String>[
        'models/provider-credentials-unavailable',
        'models/provider-models-unavailable',
      ]) {
        final String? err = await c.initializeDefaultModelWithTransportForTest(
          (String endpoint, Map<String, dynamic> args) async {
            throw DshRpcError(
              'rpc $endpoint: gateway/internal $code: x',
              endpoint: endpoint,
              code: 'gateway/internal',
              details: <String, dynamic>{'subcode': code},
            );
          },
        );
        expect(err, code);
      }
    });

    test('旧内核没有这个端点：当作不用初始化（null），不报错', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final String? err = await c.initializeDefaultModelWithTransportForTest(
        (String endpoint, Map<String, dynamic> args) async =>
            throw _err(endpoint, 'gateway/not-found'),
      );
      expect(err, isNull);
    });

    test('其它错误：把 message 交出去', () async {
      final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      final String? err = await c.initializeDefaultModelWithTransportForTest(
        (String endpoint, Map<String, dynamic> args) async =>
            throw _err(endpoint, 'gateway/internal'),
      );
      expect(err, contains('gateway/internal'));
    });
  });

  group('origin 列表语义（rc2 list.ts:181-183 / tree.ts:249-256）', () {
    _ListClient client(List<SessionInfo> rows) => _ListClient(rows);

    test('side 与 subagent 不进侧栏；rewind 与普通会话照常可见', () {
      final _ListClient c = client(<SessionInfo>[
        const SessionInfo(id: 'a', updatedAt: 0, running: false, blank: false),
        const SessionInfo(
            id: 'b', updatedAt: 0, running: false, blank: false, origin: 'side'),
        const SessionInfo(
            id: 'c', updatedAt: 0, running: false, blank: false, origin: 'subagent'),
        const SessionInfo(
            id: 'd', updatedAt: 0, running: false, blank: false, origin: 'rewind'),
      ]);
      expect(c.visibleSessions.map((SessionInfo s) => s.id).toList(),
          <String>['a', 'd']);
    });

    test('side 即便 blank 且是当前会话也不可见（side 不是侧栏行）', () {
      final _ListClient c = client(<SessionInfo>[
        const SessionInfo(
            id: 'cur', updatedAt: 0, running: false, blank: true, origin: 'side'),
      ]);
      expect(c.visibleSessions, isEmpty);
    });

    test('空白会话的既有规则仍生效（只有当前那一个）', () {
      final _ListClient c = client(<SessionInfo>[
        const SessionInfo(id: 'one', updatedAt: 0, running: false, blank: true),
        const SessionInfo(id: 'two', updatedAt: 0, running: false, blank: true),
      ]);
      expect(c.visibleSessions, isEmpty);
    });
  });
}

/// 只覆写 `sessions` 的假客户端：visibleSessions 从它派生（规则照常生效）。
class _ListClient extends DshClient {
  _ListClient(this._rows) : super(baseUrl: 'http://127.0.0.1:1');

  final List<SessionInfo> _rows;

  @override
  List<SessionInfo> get sessions => _rows;
}
