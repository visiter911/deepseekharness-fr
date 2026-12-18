/// r11 修复：403/401 的**含义**区分 —— 策略拒绝不刷票，只有真的票失效才刷。
///
/// 实测 bug：`plugin/slots` 被 lan-bridge 用 `403 forbidden` 硬拒（policy），
/// 旧实现把任何 401/403 都当票失效 → 刷票 → 再 403 → 抛 ticket-invalid，
/// 产生 auth 风暴且把业务错说成票据问题。
library;

import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/bridge_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'bridge_test_cert.dart';

/// 可按需要返回任意状态/JSON 的假 bridge。
Future<HttpServer> _serve(Future<void> Function(HttpRequest req) handler) async {
  // 证书与私钥由 helper 运行期生成（不再内嵌到源码）。
  final ctx = kTestSecurityContext();
  final server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, ctx);
  server.listen((HttpRequest req) async {
    await handler(req);
  });
  return server;
}

void main() {
  late HttpServer server;
  late String certPath;
  late List<String> seen;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('r11-403');
    certPath = '${dir.path}/cert.pem';
    File(certPath).writeAsStringSync(kTestCertPem);
    addTearDown(() => dir.deleteSync(recursive: true));
    seen = <String>[];
  });

  tearDown(() async {
    await server.close(force: true);
  });

  DshBridgeTransport transport(int refreshes, List<int> refreshCount) =>
      DshBridgeTransport(
        host: '127.0.0.1',
        port: server.port,
        serverName: 'dsh-lan-bridge',
        caFile: certPath,
        deviceId: 'phone-r11',
        ticket: 't',
        refreshTicket: () async {
          refreshCount[0] += 1;
          return <String, dynamic>{'ticket': 't2'};
        },
      );

  test('403 forbidden（策略硬拒）不刷票，原样抛出 forbidden', () async {
    server = await _serve((HttpRequest req) async {
      seen.add(req.uri.path);
      req.response.statusCode = 403;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(<String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{'code': 'forbidden', 'reason': 'policy' },
      }));
      await req.response.close();
    });
    final List<int> count = <int>[0];
    final t = transport(0, count);
    addTearDown(t.close);

    await expectLater(
      t.invoke('plugin/slots', <String, dynamic>{}),
      throwsA(isA<BridgeException>()
          .having((BridgeException e) => e.code, 'code', 'forbidden').having(
              (BridgeException e) => e.status, 'status', 403)),
    );
    expect(count[0], 0, reason: '策略拒绝绝不能触发刷票');
    expect(seen.length, 1, reason: '只发一次请求，不重试');
  });

  test('401 未认证：刷新一次并重试成功', () async {
    int calls = 0;
    server = await _serve((HttpRequest req) async {
      calls += 1;
      if (calls == 1) {
        req.response.statusCode = 401;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(<String, dynamic>{
          'ok': false,
          'error': <String, dynamic>{'code': 'unauthenticated'},
        }));
      } else {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(<String, dynamic>{
          'ok': true,
          'value': <String, dynamic>{'sessions': <Object?>[]},
        }));
      }
      await req.response.close();
    });
    final List<int> count = <int>[0];
    final t = transport(0, count);
    addTearDown(t.close);

    final v = await t.invoke('session/list', <String, dynamic>{});
    expect(v['sessions'], isA<List<Object?>>());
    expect(count[0], 1, reason: '票失效时刷新恰好一次');
    expect(calls, 2, reason: '原始请求 + 一次重试');
  });

  test('403 + error.code=unauthenticated：也按票失效刷新一次', () async {
    int calls = 0;
    server = await _serve((HttpRequest req) async {
      calls += 1;
      req.response.headers.contentType = ContentType.json;
      if (calls == 1) {
        req.response.statusCode = 403;
        req.response.write(jsonEncode(<String, dynamic>{
          'ok': false,
          'error': <String, dynamic>{'code': 'unauthenticated', 'message': 'ticket expired' },
        }));
      } else {
        req.response.write(jsonEncode(<String, dynamic>{'ok': true, 'value': <String, dynamic>{}}));
      }
      await req.response.close();
    });
    final List<int> count = <int>[0];
    final t = transport(0, count);
    addTearDown(t.close);

    await t.invoke('session/list', <String, dynamic>{});
    expect(count[0], 1);
  });

  test('业务错误（bridge-down / upstream-error）保留原 code 与 message，不刷票', () async {
    server = await _serve((HttpRequest req) async {
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(<String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{'code': 'upstream-error', 'message': 'gateway not ready'},
      }));
      await req.response.close();
    });
    final List<int> count = <int>[0];
    final t = transport(0, count);
    addTearDown(t.close);

    await expectLater(
      t.invoke('plugin/slots', <String, dynamic>{}),
      throwsA(isA<BridgeException>()
          .having((BridgeException e) => e.code, 'code', 'upstream-error')
          .having((BridgeException e) => e.message, 'message', 'gateway not ready')),
    );
    expect(count[0], 0);
  });

  test('刷新后仍 403 forbidden：报真实错误，不写成 ticket-invalid', () async {
    int calls = 0;
    server = await _serve((HttpRequest req) async {
      calls += 1;
      req.response.headers.contentType = ContentType.json;
      if (calls == 1) {
        req.response.statusCode = 401;
        req.response.write(jsonEncode(<String, dynamic>{
          'ok': false,
          'error': <String, dynamic>{'code': 'unauthenticated'},
        }));
      } else {
        req.response.statusCode = 403;
        req.response.write(jsonEncode(<String, dynamic>{
          'ok': false,
          'error': <String, dynamic>{'code': 'forbidden'},
        }));
      }
      await req.response.close();
    });
    final List<int> count = <int>[0];
    final t = transport(0, count);
    addTearDown(t.close);

    await expectLater(
      t.invoke('plugin/slots', <String, dynamic>{}),
      throwsA(isA<BridgeException>()
          .having((BridgeException e) => e.code, 'code', 'forbidden')),
    );
  });
}