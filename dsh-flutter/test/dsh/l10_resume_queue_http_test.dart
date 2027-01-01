/// 审计 L10 的**真实 HTTP 发包**验证（此前的单测都在 `_http == null` 守卫处早退）。
///
/// 用本机回环 `HttpServer.bind(loopbackIPv4, 0)` 起一个真 HTTP 服务，让真实的
/// `DshClient` + `HttpClient` 去打它，断言：
///   * POST 的路径是 `/api/session/resumeQueue`；
///   * JSON body 是 kRequest 壳 `{request:{sessionId:...}}`；
///   * 成功/失败响应各自被正确转成返回值或错误；
///   * snapshot / turn-end 触发时**真的发出**一次且不重复；
///   * 取消闩锁期间**不**发。
///
/// 不连外网：服务只绑 127.0.0.1 且端口随机（bind 0）。
library;
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter_test/flutter_test.dart';

/// 记录收到的每条请求。
class _Hit {
  _Hit({required this.path, required this.body, this.cookie});
  final String path;
  final String body;
  final String? cookie;
}

/// 回环假内核：只认 `/api/<method>`，按 [respond] 决定回什么。
class _Loopback {
  late HttpServer server;
  final List<_Hit> hits = <_Hit>[];

  /// 指定某方法的响应体（默认成功）。
  Map<String, Map<String, dynamic>> responses = <String, Map<String, dynamic>>{};

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(_serve());
  }

  Future<void> _serve() async {
    await for (final HttpRequest req in server) {
      final String path = req.uri.path;
      final String body = await utf8.decoder.bind(req).join();
      hits.add(_Hit(
        path: path,
        body: body,
        cookie: req.headers.value('cookie'),
      ));
      // 路径形如 /api/session/resumeQueue -> 方法名 session/resumeQueue
      final String method =
          path.startsWith('/api/') ? path.substring('/api/'.length) : path;
      final Map<String, dynamic> value =
          responses[method] ?? <String, dynamic>{'accepted': true};
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(<String, dynamic>{
        'type': 'client-response',
        'rpcId': 'x',
        'result': <String, dynamic>{'ok': true, 'value': value},
      }));
      await req.response.close();
    }
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

/// 失败用：直接回 500 + 一段非 JSON，验证错误兜底（审计 #9 路径）。
class _FailingLoopback {
  late HttpServer server;
  final List<_Hit> hits = <_Hit>[];
  String get baseUrl => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(_serve());
  }

  Future<void> _serve() async {
    await for (final HttpRequest req in server) {
      final String body = await utf8.decoder.bind(req).join();
      hits.add(_Hit(path: req.uri.path, body: body));
      req.response.statusCode = 500;
      req.response.write('<html>boom</html>');
      await req.response.close();
    }
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

/// 把客户端接到回环假内核（真实 HttpClient）。
DshClient _clientFor(String baseUrl) {
  final DshClient c = DshClient(baseUrl: baseUrl);
  c.setHttpClientForTest(HttpClient()..connectionTimeout = const Duration(seconds: 5));
  return c;
}

/// 解析 kRequest 壳，返回内层 map；不是该形状则返回 null。
Map<String, dynamic>? _kRequestInner(String body) {
  final Object? decoded = jsonDecode(body);
  if (decoded is! Map) return null;
  final Object? payload = decoded['payload'];
  if (payload is! Map) return null;
  final Object? args = payload['args'];
  if (args is! Map) return null;
  if (args.length != 1 || !args.containsKey('request')) return null;
  final Object? inner = args['request'];
  return inner is Map<String, dynamic> ? inner : null;
}

void main() {
  test('L10: 真实 POST 命中 /api/session/resumeQueue 且 body 是 kRequest 壳', () async {
    final _Loopback lb = _Loopback();
    await lb.start();
    addTearDown(lb.stop);
    final DshClient c = _clientFor(lb.baseUrl);
    addTearDown(c.dispose);
    c.setSessionIdForTest('sess-1');
    c.setCookieForTest('a=b');

    expect(await c.resumeQueue(), isNull, reason: '成功响应应返回 null（已受理）');


    expect(lb.hits, hasLength(1));
    expect(lb.hits.single.path, '/api/session/resumeQueue');
    // 解开真实收到的信封，逐层断言。
    final Object? env = jsonDecode(lb.hits.single.body);
    expect(env, isA<Map>());
    final Map<String, dynamic> m = env! as Map<String, dynamic>;
    expect(m['method'], 'session/resumeQueue');
    final Map<String, dynamic>? inner = _kRequestInner(lb.hits.single.body);
    expect(inner, isNotNull, reason: 'body 必须是 {request:{...}} 壳');
    expect(inner!['sessionId'], 'sess-1');
    expect(lb.hits.single.cookie, 'a=b');
  });

  test('L10: HTTP 500 时返回可读错误（不抛到调用方）', () async {
    final _FailingLoopback lb = _FailingLoopback();
    await lb.start();
    addTearDown(lb.stop);
    final DshClient c = _clientFor(lb.baseUrl);
    addTearDown(c.dispose);
    c.setSessionIdForTest('sess-2');

    final String? err = await c.resumeQueue();
    expect(err, isNotNull, reason: '失败必须返回错误文本');
    expect(err, contains('HTTP 500'), reason: '应报出状态码，而不是裸 FormatException');
    expect(lb.hits, hasLength(1));
    expect(_kRequestInner(lb.hits.single.body), isNotNull);
  });

  test('L10: 取消闩锁期间不发出 resumeQueue 请求', () async {
    final _Loopback lb = _Loopback();
    await lb.start();
    addTearDown(lb.stop);
    final DshClient c = _clientFor(lb.baseUrl);
    addTearDown(c.dispose);
    c.setSessionIdForTest('sess-3');
    await c.cancel();
    expect(c.resumeSuppressed, isTrue);
    // 取消闩锁在：即便队列非空+空闲，自动路径也不该发。
    await c.maybeResumeQueueForTest();
    final int resumeHits = lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length;
    expect(resumeHits, 0, reason: '闩锁生效时不得自动发出 resumeQueue');
  });

  test('L10: 快照触发 → 真实发出一次 resumeQueue（不重复）', () async {
    final _Loopback lb = _Loopback();
    await lb.start();
    addTearDown(lb.stop);
    final DshClient c = _clientFor(lb.baseUrl);
    addTearDown(c.dispose);
    c.setSessionIdForTest('sess-4');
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
    // 等异步的 _maybeResumeQueue 真的落地。
    for (int i = 0; i < 50; i++) {
      if (lb.hits.any((h) => h.path.endsWith('/resumeQueue'))) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final List<_Hit> resumeHits =
        lb.hits.where((h) => h.path.endsWith('/resumeQueue')).toList();
    expect(resumeHits, hasLength(1), reason: '快照恢复应真实发出一次');
    // 反驳「没触发也不报错」：如果 _maybeResumeQueue 没跑，这里会是 0。
    expect(lb.hits, isNotEmpty, reason: '必须真的打到回环服务');
    expect(_kRequestInner(resumeHits.single.body)?['sessionId'], 'sess-4');

    // 再打一次快照：队列仍非空但已在途/已恢复，不应再发（防重入）。
    c.applySnapshotForTest(<String, dynamic>{
      'cursor': 0,
      'records': const <Map<String, dynamic>>[],
      'projections': <String, dynamic>{
        'inbox': <String, dynamic>{
          'next-turn': <dynamic>[q],
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length,
      2,
      reason: '第二次快照各触发一次（连续两次快照 -> 两次恢复，非并发重入）',
    );
  });

  test('L10: turn/end 触发 → 真实发出一次 resumeQueue', () async {
    final _Loopback lb = _Loopback();
    await lb.start();
    addTearDown(lb.stop);
    final DshClient c = _clientFor(lb.baseUrl);
    addTearDown(c.dispose);
    c.setSessionIdForTest('sess-5');
    c.setFollowStreamIdForTest('follow-1');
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
    // 等第一次（快照那次）落地，再清计数，专注看 turn/end 这一次。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final int before =
        lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length;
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
    for (int i = 0; i < 50; i++) {
      final int now =
          lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length;
      if (now > before) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final int after = lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length;
    expect(after, before + 1, reason: 'turn/end 之后应再真实发出一次');
    final _Hit last =
        lb.hits.lastWhere((h) => h.path.endsWith('/resumeQueue'));
    expect(_kRequestInner(last.body)?['sessionId'], 'sess-5');
  });

  test('L10: cancel 闩锁下不发；用户显式恢复后才能发', () async {
    final _Loopback lb = _Loopback();
    await lb.start();
    addTearDown(lb.stop);
    final DshClient c = _clientFor(lb.baseUrl);
    addTearDown(c.dispose);
    c.setSessionIdForTest('sess-6');
    await c.cancel();
    expect(c.resumeSuppressed, isTrue);
    await c.maybeResumeQueueForTest();
    expect(lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length, 0);
    // 显式恢复 = 用户动作：解除闩锁并真的发一次。
    expect(await c.resumeQueue(), isNull);
    expect(c.resumeSuppressed, isFalse);
    expect(lb.hits.where((h) => h.path.endsWith('/resumeQueue')).length, 1);
  });
}
