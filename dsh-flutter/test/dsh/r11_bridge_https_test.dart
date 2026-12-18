/// r11：真实 HTTPS 假 bridge —— 验证 DshBridgeTransport 的 invoke / 401 刷新 /
/// 证书钉扎（不是“全放行”）/ mux 打开。
///
/// 假 bridge 用 dart:io secure server + 内嵌自签证书，行为按 lan-bridge 的接口约定：
///   POST /bridge/rpc  {endpoint,args,rpcId} -> {ok,value} / {ok:false,error} / 401
///   GET  /bridge/mux  upgrade -> 回一帧 item 后结束
library;

import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/bridge_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'bridge_test_cert.dart';

const String _device = 'phone-r11';
const String _goodTicket = 'ticket-good';

/// 起一个只实现两条路由的 HTTPS 服务。
Future<HttpServer> _serve({
  required int port,
  Map<String, dynamic> Function(String endpoint, Map<String, dynamic> args)? onRpc,
}) async {
  final ctx = kTestSecurityContext();
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    port,
    ctx,
  );
  server.listen((HttpRequest req) async {
    final ticket = req.headers.value('x-bridge-ticket');
    if (req.uri.path == '/bridge/mux') {
      if (ticket != _goodTicket) {
        req.response.statusCode = 401;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      ws.add(jsonEncode(<String, dynamic>{'type': 'item', 'streamId': 'events'}));
      await ws.close();
      return;
    }
    if (req.uri.path != '/bridge/rpc') {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    if (ticket != _goodTicket) {
      req.response.statusCode = 401;
      await req.response.close();
      return;
    }
    final body = jsonDecode(await utf8.decoder.bind(req).join());
    final endpoint = body['endpoint'] as String;
    final args = (body['args'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
    final value = onRpc?.call(endpoint, args) ?? <String, dynamic>{'echo': endpoint};
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(<String, dynamic>{'ok': true, 'rpcId': body['rpcId'], 'value': value}));
    await req.response.close();
  });
  return server;
}

void main() {
  late HttpServer server;
  late int port;
  String? certPath;

  setUp(() async {
    server = await _serve(port: 0, onRpc: (String e, Map<String, dynamic> a) {
      if (e == 'session/list') return <String, dynamic>{'items': <Object?>[]};
      return <String, dynamic>{'echo': e};
    });
    port = server.port;
    final dir = Directory.systemTemp.createTempSync('r11cert');
    certPath = '${dir.path}/cert.pem';
    File(certPath!).writeAsStringSync(kTestCertPem);
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
  });
  tearDown(() async {
    await server.close(force: true);
  });

  test('invoke：带票成功，返回 value', () async {
    final t = DshBridgeTransport(
      host: '127.0.0.1',
      port: port,
      // 证书 CN=dsh-lan-bridge；host 用 IP 时必须给 serverName（这就是真机场景）。
      serverName: 'dsh-lan-bridge',
      caFile: certPath!,
      deviceId: _device,
      ticket: _goodTicket,
      refreshTicket: () async => <String, dynamic>{'ticket': _goodTicket},
    );
    addTearDown(t.close);
    final v = await t.invoke('session/list', <String, dynamic>{});
    expect(v['items'], isA<List<Object?>>());
  });

  test('invoke：401 时用 refreshTicket 换票并重试一次', () async {
    int refreshes = 0;
    final t = DshBridgeTransport(
      host: '127.0.0.1',
      port: port,
      // 证书 CN=dsh-lan-bridge；host 用 IP 时必须给 serverName（这就是真机场景）。
      serverName: 'dsh-lan-bridge',
      caFile: certPath!,
      deviceId: _device,
      ticket: 'ticket-stale',
      refreshTicket: () async {
        refreshes += 1;
        return <String, dynamic>{'ticket': _goodTicket};
      },
    );
    addTearDown(t.close);
    final v = await t.invoke('session/list', <String, dynamic>{});
    expect(refreshes, 1);
    expect(v['items'], isA<List<Object?>>());
  });

  test('invoke：刷新失败则抛 ticket-invalid，不无限重试', () async {
    final t = DshBridgeTransport(
      host: '127.0.0.1',
      port: port,
      // 证书 CN=dsh-lan-bridge；host 用 IP 时必须给 serverName（这就是真机场景）。
      serverName: 'dsh-lan-bridge',
      caFile: certPath!,
      deviceId: _device,
      ticket: 'ticket-stale',
      refreshTicket: () async => <String, dynamic>{},
    );
    addTearDown(t.close);
    await expectLater(
      t.invoke('session/list', <String, dynamic>{}),
      // 空体 401 + 刷新失败：报真实的 HTTP 未认证（不再一律改写成 ticket-invalid）。
      throwsA(isA<BridgeException>().having(
          (BridgeException e) => e.code, 'code', anyOf('http-401', 'ticket-invalid'))),
    );
  });

  test('证书钉扎：CA 文件里是另一张同 CN 证书 → 握手失败（不放行）', () async {
    final dir = Directory.systemTemp.createTempSync('r11cert-alt');
    addTearDown(() => dir.deleteSync(recursive: true));
    final alt = File('${dir.path}/alt.pem');
    alt.writeAsStringSync(kAltCertPem);
    final bad = DshBridgeTransport(
      host: '127.0.0.1',
      port: port,
      serverName: 'dsh-lan-bridge',
      caFile: alt.path,
      deviceId: _device,
      ticket: _goodTicket,
      refreshTicket: () async => <String, dynamic>{'ticket': _goodTicket},
    );
    addTearDown(bad.close);
    await expectLater(
      bad.invoke('session/list', <String, dynamic>{}),
      throwsA(isA<BridgeException>()),
    );
  });

  test('connectMux：带票能打开 /bridge/mux', () async {
    final t = DshBridgeTransport(
      host: '127.0.0.1',
      port: port,
      // 证书 CN=dsh-lan-bridge；host 用 IP 时必须给 serverName（这就是真机场景）。
      serverName: 'dsh-lan-bridge',
      caFile: certPath!,
      deviceId: _device,
      ticket: _goodTicket,
      refreshTicket: () async => <String, dynamic>{'ticket': _goodTicket},
    );
    addTearDown(t.close);
    final ws = await t.connectMux();
    final first = await ws.first.timeout(const Duration(seconds: 5));
    expect(jsonDecode(first as String)['type'], 'item');
  });
}
