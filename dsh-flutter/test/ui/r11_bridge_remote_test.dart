import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/bridge_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// R11：远控入口（设置 → 电脑连接 → 「连接电脑（远控）」）。
///
/// 钉住两条：① 未配对时**不出现**入口行；② 已配对但缺 ca_file / server_name /
/// ticket 时点按钮**不发任何请求**，只给一句能照着做的提示。
class _FakeClient extends DshClient {
  _FakeClient({
    required this.paired,
    this.settings = const <String, String>{},
  }) : super(baseUrl: 'http://127.0.0.1:1');

  final bool paired;
  final Map<String, String> settings;
  final List<(String, Map<String, dynamic>)> calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    calls.add((endpoint, args));
    if (endpoint == 'bridge/status') {
      return <String, dynamic>{
        'ok': true,
        'connected': paired,
        'paired': paired,
        'port': 53900,
        'deviceId': paired ? 'dev-1' : '',
        'lastError': '',
      };
    }
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{
        'writable': true,
        'namespaces': <Object?>[
          <String, dynamic>{
            'ns': 'bridge',
            'revision': 1,
            'writable': true,
            'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
            'value': <String, dynamic>{
              'host': settings['host'] ?? '',
              'port': settings['port'] ?? '',
              'device_id': settings['device_id'] ?? '',
              'ticket': settings['ticket'] ?? '',
              'ca_file': settings['ca_file'] ?? '',
              'server_name': settings['server_name'] ?? '',
            },
            'user': <String, dynamic>{},
          },
        ],
      };
    }
    throw StateError('mock 里没有安排 $endpoint');
  }

  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;
}

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

Future<_FakeClient> _pump(WidgetTester tester, _FakeClient fake) async {
  tester.view.physicalSize = const Size(420, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) =>
            BridgeSection(pal: DshPalette.of(ctx), client: fake),
      ),
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

void main() {
  testWidgets('未配对：不出现「连接电脑（远控）」入口', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      _FakeClient(paired: false),
    );
    expect(_texts(tester).contains('连接电脑（远控）'), isFalse);
    expect(find.byKey(const ValueKey<String>('bridge-remote-button')), findsNothing);
    // 进页面只问状态与设置，不发换票。
    expect(fake.countOf('bridge/ticket'), 0);
  });

  testWidgets('已配对：出现入口；缺 ca_file/server_name/ticket 时点按钮不联网', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(
      tester,
      _FakeClient(
        paired: true,
        settings: <String, String>{'host': '192.168.1.10'},
      ),
    );
    expect(find.byKey(const ValueKey<String>('bridge-remote-button')), findsOneWidget);
    expect(_texts(tester).contains('还缺「CA 文件路径」'), isTrue);

    final int before = fake.calls.length;
    await tester.tap(find.byKey(const ValueKey<String>('bridge-remote-button')));
    await tester.pump();
    // 校验失败：一次 RPC 都不多发（尤其不发 bridge/ticket）。
    expect(fake.calls.length, before);
    expect(fake.countOf('bridge/ticket'), 0);
    expect(_texts(tester).contains('远控需要先填「CA 文件路径」'), isTrue);
  });
}
