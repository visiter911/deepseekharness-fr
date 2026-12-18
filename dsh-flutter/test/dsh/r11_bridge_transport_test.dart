/// r11：DshClient 的「远控电脑」分支 —— 用假传输验证 RPC 与流都改走桥接，
/// 且本地（bridgeTransport == null）路径一行都没被改到。
library;

import 'dart:io';

import 'package:dsh_flutter/dsh/bridge_transport.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter_test/flutter_test.dart';

/// 记录调用的假传输（不碰网络；connectMux 返回一个永不产帧的假 socket 由测试关心）。
class _FakeBridge implements DshBridgeTransport {
  final List<String> invoked = <String>[];
  final List<Map<String, dynamic>> invokedArgs = <Map<String, dynamic>>[];
  bool ensureReadyCalled = false;
  bool muxOpened = false;
  String? throwOn;
  Map<String, dynamic> result = <String, dynamic>{'sessionId': 'remote-1'};

  @override
  String get host => '10.0.0.5';
  @override
  int get port => 53900;
  @override
  String get serverName => 'dsh-lan-bridge';
  @override
  String get caFile => '';
  @override
  String get deviceId => 'phone-test';
  @override
  int get ticketLength => 42;
  @override
  String get authority => '10.0.0.5:53900';
  @override
  Future<Map<String, dynamic>> Function() get refreshTicket =>
      () async => <String, dynamic>{'ticket': 'renewed'};

  @override
  @override
  Future<void> ensureReady() async {
    ensureReadyCalled = true;
  }

  @override
  Future<Map<String, dynamic>> invoke(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    invoked.add(endpoint);
    invokedArgs.add(args);
    if (throwOn == endpoint) {
      throw BridgeException('上游拒绝', code: 'forbidden', status: 403);
    }
    return result;
  }

  @override
  Future<WebSocket> connectMux({int? retries}) async {
    muxOpened = true;
    throw BridgeException('mux 未在假传输里实现）', code: 'fake-mux');
  }

  @override
  void close() {}
}

void main() {
  test('bridge 模式：connect 不做 cookie 交换，模型/会话 RPC 走 transport', () async {
    final bridge = _FakeBridge()
      // loadModels 之后 createSession：两次都走 invoke。
      ;
    final client = DshClient(baseUrl: 'http://127.0.0.1:1', bridgeTransport: bridge);
    // HTTP 客户端在 bridge 分支里不会被创建；这里只关心分支选择。
    final err = await client.connect('token-should-not-be-used');
    expect(bridge.ensureReadyCalled, isTrue, reason: '先 ensureReady 再发请求');
    expect(bridge.invoked, isNotEmpty, reason: '模型目录/建会话都应走桥接');
    expect(err, isNotNull, reason: '假 mux 打不开，connect 应报错而不是假装成功');
  });

  test('bridge 模式：rpc 失败保留 code/details 语义（DshRpcError）', () async {
    final bridge = _FakeBridge()
      ..throwOn = 'session/list';
    final client = DshClient(baseUrl: 'http://127.0.0.1:1', bridgeTransport: bridge);
    Object? caught;
    try {
      await client.rpc('session/list', <String, dynamic>{});
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<DshRpcError>());
    expect((caught! as DshRpcError).code, 'forbidden');
    expect(bridge.invoked, contains('session/list'));
  });

  test('本地模式：没有 bridgeTransport 时不会碰到桥接', () async {
    final bridge = _FakeBridge();
    final client = DshClient(baseUrl: 'http://127.0.0.1:1');
    // 本地没有内核在跑，rpc 会抛；只关心「没碰到桥接」。
    await client.rpc('session/list', <String, dynamic>{}).catchError(
          (Object _) => <String, dynamic>{},
        );
    expect(bridge.invoked, isEmpty);
    expect(client.bridgeTransport, isNull);
  });
}