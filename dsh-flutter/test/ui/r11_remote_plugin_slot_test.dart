/// r11：远控模式下插件槽位**静默降级**。
///
/// 远端 client（`bridgeTransport != null`）的 RPC 走 lan-bridge，而 lan-bridge
/// 的 policy 硬拒 `plugin/*`：照常去调只会换来一张「加载失败 403 forbidden」红卡。
/// 这里断言：不发 `plugin/slots`、不出现错误条、显示 fallback。
library;

import 'package:dsh_flutter/dsh/bridge_transport.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/ui/plugin_slot_host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _RecordingClient extends DshClient {
  _RecordingClient({DshBridgeTransport? bridge})
      : super(baseUrl: 'http://127.0.0.1:1', bridgeTransport: bridge);

  final List<String> calls = <String>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(endpoint);
    throw StateError('远控模式下不该调用 $endpoint');
  }
}

/// 只要实例存在（不会被真正调用）——本用例只关心“有没有发起请求”。
DshBridgeTransport _stubTransport() => DshBridgeTransport(
      host: '127.0.0.1',
      port: 1,
      serverName: 'dsh-lan-bridge',
      caFile: '',
      deviceId: 'phone-test',
      ticket: 't',
      refreshTicket: () async => <String, dynamic>{},
    );

Widget _host(DshClient client) =>
    MaterialApp(home: Scaffold(body: PluginSlotHost(
      slotName: 'conversation.input.dock',
      client: client,
      context: const <String, dynamic>{'sessionId': 's1'},
      fallback: const Text('fallback-shown'),
    )));

void main() {
  testWidgets('远控 client：不发 plugin/slots、无错误条、显示 fallback', (
    WidgetTester tester,
  ) async {
    final DshBridgeTransport bridge = _stubTransport();
    addTearDown(bridge.close);
    final _RecordingClient client = _RecordingClient(bridge: bridge);

    await tester.pumpWidget(_host(client));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(client.calls, isEmpty, reason: '远控下不得请求 plugin/*');
    expect(tester.takeException(), isNull);
    // 没有错误条（错误条文案含 slot 名与「加载失败」）。
    expect(find.textContaining('加载失败'), findsNothing);
    expect(find.byType(PluginSlotErrorBar), findsNothing);
    // 走 fallback。
    expect(find.text('fallback-shown'), findsOneWidget);

    // 远控下也不能进入“空清单退避重试”：再等 1.2 秒仍无请求。
    await tester.pump(const Duration(milliseconds: 1200));
    expect(client.calls, isEmpty);
  });

  testWidgets('本地 client（无 bridge）：照常请求 plugin/slots', (
    WidgetTester tester,
  ) async {
    final _RecordingClient client = _RecordingClient();
    await tester.pumpWidget(_host(client));
    await tester.pump();

    expect(client.calls, <String>['plugin/slots']);
  });
}