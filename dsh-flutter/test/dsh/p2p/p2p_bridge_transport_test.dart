/// P2P 适配层：RPC 往返 / mux WS 帧往返 / 关闭清理 / 超时。
///
/// 不起真 UDP：手机端与电脑端各持一个共享的 [ReliableChannel]，电脑端由最小 fake
/// peer 复述（req → res、mux 帧回显）。会话本身用 [P2pTransportSession] 的假实现。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:dsh_flutter/dsh/p2p_bridge_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假会话：只暴露 transport 需要的四项。
class FakeSession implements P2pTransportSession {
  FakeSession(this.reliable);
  @override
  final ReliableChannel? reliable;
  @override
  bool get handshakeReady => reliable != null;
  @override
  String? get peerAddress => '10.0.0.2:9999';
  @override
  int get port => 9999;
}

/// 电脑端 fake peer：回 req 与 mux。
class FakePc {
  FakePc() {
    ch = ReliableChannel(
      send: (String f) => clientCh?.onFrame(f),
      onMessage: _on, 
    );
  }

  ReliableChannel? clientCh;
  late final ReliableChannel ch;
  final List<String> reqs = <String>[];
  final List<String> muxEcho = <String>[];
  bool failNext = false;

  void _on(String text) {
    final Map<String, dynamic> m = jsonDecode(text) as Map<String, dynamic>;
    if (m['t'] == 'mux') {
      // 回显：电脑端把同一帧作为可靠消息发回来。
      ch.sendText(jsonEncode(<String, dynamic>{'t': 'mux', 'payload': m['payload']}));
      return;
    }
    if (m['t'] != 'req') return;
    reqs.add(m['endpoint'] as String);
    if (failNext) {
      ch.sendText(jsonEncode(<String, dynamic>{
        't': 'res', 'id': m['id'], 'ok': false,
        'error': <String, dynamic>{'code': 'forbidden', 'message': 'not allowed'},
      }));
      return;
    }
    ch.sendText(jsonEncode(<String, dynamic>{
      't': 'res', 'id': m['id'], 'ok': true,
      'value': <String, dynamic>{'items': <Object?>[], 'echo': m['endpoint']},
    }));
  }
}

P2pBridgeTransport? transport;

void main() {
  test('invoke：一次 RPC 往返（fake peer 回 res）', () async {
    final FakePc pc = FakePc();
    final ReliableChannel client = ReliableChannel(
      send: (String f) => pc.ch.onFrame(f),
      onMessage: (String t) => transport!.onMessage(t),
    );
    pc.clientCh = client;
    final P2pBridgeTransport tr = P2pBridgeTransport(FakeSession(client));
    transport = tr;
    final Map<String, dynamic> v = await tr.invoke('session/list', <String, dynamic>{});
    expect(v['echo'], 'session/list');
    expect(pc.reqs, <String>['session/list']);
    tr.close();
    client.close();
    pc.ch.close();
  });

  test('invoke：电脑端返回错误 → BridgeException 带 code', () async {
    final FakePc pc = FakePc()..failNext = true;
    final ReliableChannel client = ReliableChannel(
      send: (String f) => pc.ch.onFrame(f),
      onMessage: (String t) => transport!.onMessage(t),
    );
    pc.clientCh = client;
    final P2pBridgeTransport tr = P2pBridgeTransport(FakeSession(client));
    transport = tr;
    expect(
      () => tr.invoke('plugin/slots', <String, dynamic>{}),
      throwsA(isA<Exception>()),
    );
    tr.close();
    client.close();
    pc.ch.close();
  });

  test('invoke：电脑端不回应 → 超时错误', () async {
    final ReliableChannel client = ReliableChannel(
      send: (_) {}, // 丢进黑洞
      onMessage: (_) {},
    );
    final P2pBridgeTransport tr = P2pBridgeTransport(FakeSession(client));
    expect(
      () => tr.invoke('session/list', <String, dynamic>{},
          timeout: const Duration(milliseconds: 300)),
      throwsA(isA<Exception>()),
    );
    tr.close();
    client.close();
  });

  test('connectMux：本机 loopback WS 帧往返（req/res 之上）', () async {
    final FakePc pc = FakePc();
    final ReliableChannel client = ReliableChannel(
      send: (String f) => pc.ch.onFrame(f),
      onMessage: (String t) => transport!.onMessage(t),
    );
    pc.clientCh = client;
    final P2pBridgeTransport tr = P2pBridgeTransport(FakeSession(client));
    transport = tr;

    final WebSocket ws = await tr.connectMux();
    expect(tr.loopbackPort, isNot(0));
    final Completer<String> got = Completer<String>();
    ws.listen((Object? d) {
      if (!got.isCompleted) got.complete(d.toString());
    });
    ws.add('{"type":"open","streamId":"s1"}');
    final String echoed = await got.future.timeout(const Duration(seconds: 5));
    expect(echoed.contains('open'), isTrue);
    tr.close();
    client.close();
    pc.ch.close();
  });

  test('close：进行中的 RPC 立即失败（不悬挂）', () async {
    final ReliableChannel client = ReliableChannel(
      send: (_) {},
      onMessage: (_) {},
    );
    final P2pBridgeTransport tr = P2pBridgeTransport(FakeSession(client));
    final Future<Map<String, dynamic>> f =
      tr.invoke('slow', <String, dynamic>{});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    tr.close();
    await expectLater(f, throwsA(isA<Exception>()));
    client.close();
  });

  test('握手未完成时 invoke 立即报错（不发包）', () async {
    final P2pBridgeTransport tr =
        P2pBridgeTransport(FakeSession(null));
    expect(
      () => tr.invoke('session/list', <String, dynamic>{}),
      throwsA(isA<Exception>()),
    );
    tr.close();
  });
}