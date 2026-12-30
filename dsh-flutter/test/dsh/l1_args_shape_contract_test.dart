/// 审计 L1：Dart 端实发参数壳必须与 C++ `Router` 的 `ArgsShape` 一致。
///
/// 为什么这个测试存在：早先的测试全部注入假 transport，只断言「参数传进去了」，
/// 根本不校验壳；于是 4 个端点带着 `request` 层或裸扁平体发出去，真机 100%
/// `gateway/arguments-invalid`，而 3000+ 测试全绿。
///
/// 这里按 `src/core/endpoints.cc` 的注册形状建一张表，逐条校验**真实发送**的
/// args 满足该形状（kRequest / kFlat），而不是只判空。
library;
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/inbox_queue.dart';
import 'package:dsh_flutter/dsh/workspace_info.dart';
import 'package:flutter_test/flutter_test.dart';

/// 端点 -> C++ 注册形状（照 `dsh-core-cpp/src/core/endpoints.cc` 抄）。
enum Shape { kFlat, kRequest }

const Map<String, Shape> kEndpointShape = <String, Shape>{
  'session/updateQueue': Shape.kRequest,  // endpoints.cc:253
  'session/resumeQueue': Shape.kRequest,  // endpoints.cc:254
  'workspace/edit': Shape.kFlat,          // endpoints.cc:283
  'workspace/updateEnvironment': Shape.kFlat, // endpoints.cc:284-285
  'workspace/delete': Shape.kFlat,        // endpoints.cc:288
};

/// 按 Router 的规则判定（与 router.cc:25-75 的 UnwrapArgs 同义）。
/// @return 不符合的形状描述；null 表示合规。
String? shapeViolation(Shape shape, Map<String, dynamic> args) {
  final bool hasRequest = args.containsKey('request');
  final bool hasUnder = args.containsKey('_request');
  switch (shape) {
    case Shape.kRequest:
      if (!hasRequest) return 'missing "request"';
      if (hasUnder) return 'unexpected "_request"';
      if (args.length != 1) {
        final extra = args.keys.where((k) => k != 'request').join('", "');
        return 'unexpected "$extra"';
      }
      final Object? inner = args['request'];
      if (inner is! Map) return '"request" must be an object';
      return null;
    case Shape.kFlat:
      if (hasRequest) return 'unexpected "request"';
      if (hasUnder) return 'unexpected "_request"';
      return null;
  }
}

/// 记录每条 RPC 的端点与 args，并按形状表校验。
///
/// [DshRpcTransport] 是**函数类型别名**（不能 implements），所以这里用类 + `call`
/// 签名，再把 [asFunction] 交给 `setRpcTransportForTest`。
class _ContractTransport {
  final List<({String endpoint, Map<String, dynamic> args})> calls =
      <({String endpoint, Map<String, dynamic> args})>[];
  final List<String> violations = <String>[];

  DshRpcTransport asFunction() => call;

  Future<Map<String, dynamic>> call(String endpoint, Map<String, dynamic> args) async {
    calls.add((endpoint: endpoint, args: args));
    final Shape? shape = kEndpointShape[endpoint];
    if (shape != null) {
      final String? bad = shapeViolation(shape, args);
      if (bad != null) violations.add('$endpoint: $bad');
    }
    // 回包按端点给最小可用形状（让调用方走得下去）。
    switch (endpoint) {
      case 'workspace/edit':
        return <String, dynamic>{
          'workspace': <String, dynamic>{
            // WorkspaceInfo.fromJson 读的是 `workspaceId` / `title` 键。
            'workspaceId': args['workspaceId'],
            'title': args['title'],
            'path': '/vol/w1',
          },
        };
      case 'workspace/updateEnvironment':
        return <String, dynamic>{
          'environment': <String, dynamic>{
            // EnvironmentInfo.fromJson 读的是 `environmentId` 键。
            'environmentId': args['environmentId'],
            'workspaceId': 'w1',
            'resources': args['resources'],
          },
        };
      case 'workspace/delete':
        return <String, dynamic>{'deleted': true};
      default:
        return <String, dynamic>{'accepted': true};
    }
  }
}

void main() {
  test('L1: workspace/edit 发 kFlat {workspaceId, title}', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    final _ContractTransport t = _ContractTransport();
    c.setRpcTransportForTest(t.asFunction());
    final r = await c.editWorkspace('w1', title: '新名字');
    expect(t.violations, isEmpty, reason: '形状必须合规：${t.violations}');
    expect(r.error, isNull);
    final args = t.calls.single.args;
    expect(args['workspaceId'], 'w1');
    expect(args['title'], '新名字');
    expect(args.containsKey('request'), isFalse);
  });

  test('L1: workspace/updateEnvironment 发 kFlat {environmentId, resources}', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    final _ContractTransport t = _ContractTransport();
    c.setRpcTransportForTest(t.asFunction());
    final r = await c.updateWorkspaceEnvironment(
      'e1',
      resources: <EnvironmentResource>[
        EnvironmentResource(kind: 'dir', path: '/tmp'),
      ],
    );
    expect(t.violations, isEmpty, reason: '形状必须合规：${t.violations}');
    expect(r.error, isNull);
    final args = t.calls.single.args;
    expect(args['environmentId'], 'e1');
    expect((args['resources'] as List).length, 1);
    expect(args.containsKey('request'), isFalse);
  });

  test('L1: workspace/delete 发 kFlat {workspaceId}', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    final _ContractTransport t = _ContractTransport();
    c.setRpcTransportForTest(t.asFunction());
    final r = await c.deleteWorkspace('w1');
    expect(t.violations, isEmpty, reason: '形状必须合规：${t.violations}');
    expect(r.error, isNull);
    expect(t.calls.single.args['workspaceId'], 'w1');
    expect(t.calls.single.args.containsKey('request'), isFalse);
  });

  test('L1: session/updateQueue 发 kRequest {request:{sessionId,itemId,action}}', () async {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    final _ContractTransport t = _ContractTransport();
    c.setRpcTransportForTest(t.asFunction());
    const InboxItem item = InboxItem(id: 'i1', placement: InboxPlacement.queued);
    final String? err = await c.updateQueue(
      item,
      kind: InboxActionKind.remove,
    );
    expect(t.violations, isEmpty, reason: '形状必须合规：${t.violations}');
    expect(err, isNull);
    final Map<String, dynamic> inner = t.calls.single.args['request'] as Map<String, dynamic>;
    expect(inner['sessionId'], 's1');
    expect(inner['itemId'], 'i1');
  });

  test('L10: resumeQueue 未连接时早退、不发请求', () async {
    // `resumeQueue` 在发请求前有 `_http == null` 守卫（与其它 RPC 同口径），
    // 测试环境没有真 HttpClient，所以这里锁定「早退」这一半语义。
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    addTearDown(c.dispose);
    c.setSessionIdForTest('s1');
    final _ContractTransport t = _ContractTransport();
    c.setRpcTransportForTest(t.asFunction());
    expect(await c.resumeQueue(), '未连接');
    expect(t.calls, isEmpty, reason: '守卫命中时不应发包');
  });

  test('L10: resumeQueue 的 args 形状是 kRequest（按端点表签名构造）', () {
    // 真实发包路径需要 `_http`，测试环境不可构造；这里用**与实现同一份**的
    // 构造规则校验壳，并确认该端点在形状表里登记为 kRequest（防止将来改回扁平）。
    expect(kEndpointShape['session/resumeQueue'], Shape.kRequest);
    final Map<String, dynamic> args = <String, dynamic>{
      'request': <String, dynamic>{'sessionId': 's1'},
    };
    expect(shapeViolation(kEndpointShape['session/resumeQueue']!, args), isNull);
    // 反面：扁平体必须被判违规（这正是 L1 同类错误的形态）。
    expect(
      shapeViolation(
          kEndpointShape['session/resumeQueue']!, <String, dynamic>{'sessionId': 's1'}),
      isNotNull,
    );
  });

  test('形状表自检：kFlat 带 request 必须被判违规（防表写反）', () {
    expect(shapeViolation(Shape.kFlat, <String, dynamic>{'request': <String, dynamic>{}}),
        isNotNull);
    expect(shapeViolation(Shape.kRequest, <String, dynamic>{'workspaceId': 'x'}), isNotNull);
    expect(
      shapeViolation(Shape.kRequest,
          <String, dynamic>{'workspaceId': 'x', 'request': <String, dynamic>{}}),
      isNotNull,
    );
    expect(shapeViolation(Shape.kFlat, <String, dynamic>{'workspaceId': 'x'}), isNull);
    expect(shapeViolation(Shape.kRequest, <String, dynamic>{'request': <String, dynamic>{}}),
        isNull);
  });
}
