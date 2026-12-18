/// r11 修复：远控模式下 `_http` 未初始化 → `refreshSessions` 直接回「未连接」，
/// 手机抽屉永远「还没有会话」，mock 侧一条 `session/list` 都没收到。
///
/// 断言：bridge 模式的 connect 之后 `_http` 非空（Ready 标记），`refreshSessions`
/// 真的发 `session/list` 并收下 `{items:[...]}`；本地路径不受影响。
library;

import 'dart:io' show WebSocket;


import 'package:dsh_flutter/dsh/bridge_transport.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:flutter_test/flutter_test.dart';

/// 只回答远控需要的几条端点；其余抛错（用来证明“确实调到了”）。
class _Remote extends DshBridgeTransport {
  _Remote()
      : super(
          host: '127.0.0.1',
          port: 1,
          serverName: 'dsh-lan-bridge',
          caFile: '',
          deviceId: 'phone-test',
          ticket: 't',
          refreshTicket: () async => <String, dynamic>{'ticket': 't'},
        );

  final List<String> invoked = <String>[];

  @override
  Future<Map<String, dynamic>> invoke(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    invoked.add(endpoint);
    switch (endpoint) {
      case 'session/list':
        return <String, dynamic>{
          'items': <Object?>[
            <String, dynamic>{
              // 内核 session/list 的真实形状（见 SessionInfo.fromJson）。
              'sessionId': 'remote-a',
              'updatedAt': 2000,
              'projections': <String, dynamic>{
                'values': <String, dynamic>{'title': '电脑上的会话 A'},
              },
            },
            <String, dynamic>{
              'sessionId': 'remote-b',
              'updatedAt': 1000,
              'projections': <String, dynamic>{
                'values': <String, dynamic>{'title': '电脑上的会话 B'},
              },
            },
          ],
        };
      case 'session/create':
        return <String, dynamic>{'sessionId': 'remote-a'};
      default:
        return <String, dynamic>{};
    }
  }

  @override
  Future<WebSocket> connectMux({int? retries}) async {
    throw BridgeException('mux 未在假传输里实现', code: 'fake-mux');
  }
}

void main() {
  test('bridge 模式：connect 后 refreshSessions 真发 session/list 并更新列表', () async {
    final _Remote bridge = _Remote();
    addTearDown(bridge.close);
    final DshClient client = DshClient(
      baseUrl: 'http://127.0.0.1:1',
      bridgeTransport: bridge,
    );

    // connect 会在开 mux 时失败（假传输），但列表能力不依赖 mux。
    await client.connect('unused-token');

    final String? err = await client.refreshSessions();
    expect(err, isNull, reason: '远控下不能再被当成“未连接”');
    expect(bridge.invoked, contains('session/list'));

    final List<SessionInfo> sessions = client.sessions;
    expect(sessions.length, 2);
    // 按 updatedAt 倒序（与本地一致）。
    expect(sessions.first.id, 'remote-a');
    expect(sessions.first.title, '电脑上的会话 A');
    expect(sessions.last.id, 'remote-b');
  });

  test('本地模式（无 bridge）：未 connect 时 refreshSessions 仍回「未连接」', () async {
    final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
    expect(await client.refreshSessions(), '未连接');
    expect(client.bridgeTransport, isNull);
  });
}