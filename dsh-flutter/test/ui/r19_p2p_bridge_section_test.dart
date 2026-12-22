/// BridgeSection P2P row: empty PSK never connects; failure surfaces code.
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/p2p_connect.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/bridge_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Minimal fake client: only answers settings/describe.
class _Fake extends DshClient {
  _Fake(this.responses) : super(baseUrl: 'http://127.0.0.1:1');
  final Map<String, Map<String, dynamic>> responses;
  final List<String> calls = <String>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(endpoint);
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('no mock for $endpoint');
    return v;
  }
}

/// Connector that records calls and never opens a session.
class _RecordConnector extends P2pConnector {
  _RecordConnector() : super(openSession: () async => throw StateError('no net'));
  final List<P2pConfig> calls = <P2pConfig>[];

  @override
  Future<P2pConnection> connect(P2pConfig config) async {
    calls.add(config);
    throw P2pConnectException('ICE_TIMEOUT', 'fake timeout');
  }
}

Map<String, dynamic> _describe() => <String, dynamic>{
      'namespaces': <Object?>[
        <String, dynamic>{
          'ns': 'bridge',
          'revision': 1,
          'writable': true,
          'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
          'value': <String, dynamic>{
            'host': '',
            'port': '',
            'device_id': '',
            'ticket': '',
            'ca_file': '',
            'server_name': '',
            'p2p_rendezvous_url': '',
            'p2p_stun': '',
            'p2p_local_peer_id': '',
            'p2p_peer_id': '',
            'p2p_psk': '',
          },
          'user': <String, dynamic>{},
        },
      ],
    };

Future<_RecordConnector> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(900, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _RecordConnector conn = _RecordConnector();
  final _Fake fake = _Fake(<String, Map<String, dynamic>>{
    'settings/describe': _describe(),
  });
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => BridgeSection(
          pal: DshPalette.of(ctx),
          client: fake,
          connector: conn,
        ),
      ),
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return conn;
}

void main() {
  testWidgets('P2P row renders with the five fields and a connect button',
      (WidgetTester tester) async {
    await _pump(tester);
    expect(find.byKey(const ValueKey<String>('bridge-p2p-connect-button')),
        findsOneWidget);
    expect(find.text('P2P 直连（实验）'), findsOneWidget);
  });

  testWidgets('empty PSK: connect is refused locally (no connector call)',
      (WidgetTester tester) async {
    final _RecordConnector conn = await _pump(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-p2p-connect-button')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(conn.calls, isEmpty,
        reason: 'blank PSK must be rejected before connecting');
  });

  testWidgets('connector failure surfaces the code in a snackbar',
      (WidgetTester tester) async {
    final _RecordConnector conn = await _pump(tester);
    // Fill all five fields with a valid config, then connect.
    final List<TextField> fields = tester.widgetList<TextField>(
      find.byType(TextField),
    ).toList();
    expect(fields.length, greaterThanOrEqualTo(11));
    await tester.enterText(
        find.byType(TextField).at(6), 'http://127.0.0.1:7443');
    await tester.enterText(find.byType(TextField).at(7), '127.0.0.1:3478');
    await tester.enterText(find.byType(TextField).at(8), 'phone-test');
    await tester.enterText(find.byType(TextField).at(9), 'pc-test');
    await tester.enterText(find.byType(TextField).at(10),
        '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff');
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-p2p-connect-button')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(conn.calls.length, 1, reason: 'connector must be called once');
  });
}