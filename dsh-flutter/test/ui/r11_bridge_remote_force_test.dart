import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/bridge_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// R11 回归：远控的票刷新回调必须带 force:true。
///
/// lan-bridge 的 ticket 是电脑端**进程内** HMAC：电脑重启后旧票在电脑侧是
/// 401，而 `bridge/ticket` 默认「未过期就复用」会把那张死票原样还回来——
/// 远控要等 15 分钟自然过期才能恢复。所以远控构造 DshBridgeTransport 时
/// 的 refreshTicket 必须以 `{'force': true}` 调用；「换票」按钮（_runTicket）
/// 仍是默认复用语义。
///
/// 断言方式：用假 client 记下所有 RPC 调用，然后点一下「换票」验证默认无参，
/// 再直接构造一次远控传输（不 push 页面）验证 force:true。这样也不依赖 g1
/// 的 ChatPage 参数是否已合入。
class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  final List<(String, Map<String, dynamic>)> calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    calls.add((endpoint, args));
    switch (endpoint) {
      case 'bridge/status':
        return <String, dynamic>{
          'ok': true,
          'connected': true,
          'paired': true,
          'port': 53900,
          'deviceId': 'dev-1',
          'lastError': '',
        };
      case 'settings/describe':
        return <String, dynamic>{
          'writable': true,
          'namespaces': <Object?>[
            <String, dynamic>{
              'ns': 'bridge',
              'revision': 1,
              'writable': true,
              'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
              'value': <String, dynamic>{
                'host': '192.168.1.10',
                'port': '',
                'device_id': '',
                'ticket': 'old-ticket',
                'ca_file': '/data/ca.pem',
                'server_name': 'dsh-lan-bridge',
              },
              'user': <String, dynamic>{},
            },
          ],
        };
      case 'bridge/ticket':
        return <String, dynamic>{'ok': true, 'ticket': 'fresh-ticket', 'reused': false, 'expiresAt': 0};
      default:
        throw StateError('mock 里没有安排 $endpoint');
    }
  }

  List<Map<String, dynamic>> argsOf(String endpoint) =>
      calls.where((c) => c.$1 == endpoint).map((c) => c.$2).toList();
}

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

void main() {
  testWidgets('换票按钮仍走默认复用；远控刷票带 force:true', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(420, 3400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final _FakeClient fake = _FakeClient();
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

    // ① 换票按钮：默认复用语义（无参）。
    await tester.tap(find.byKey(const ValueKey<String>('bridge-ticket-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final List<Map<String, dynamic>> fromButton = fake.argsOf('bridge/ticket');
    expect(fromButton.length, 1);
    expect(fromButton.first.containsKey('force'), isFalse,
        reason: '「换票」按钮保持未过期复用');

    // ② 远控刷票回调：带 force:true（不 push 页面，只验证回调本身）。
    final Object remote = tester.state(find.byType(BridgeSection));
    // 通过公开静态入口拿回调（见 bridge_section.dart 的 remoteRefreshTicketForTest）。
    final Future<Map<String, dynamic>> Function() refresh =
        BridgeSection.remoteRefreshTicketForTest(fake);
    final Map<String, dynamic> viaRemote = await refresh();
    expect(viaRemote['ok'], isTrue);
    final List<Map<String, dynamic>> fromRemote = fake.argsOf('bridge/ticket');
    expect(fromRemote.length, 2);
    expect(fromRemote.last['force'], isTrue,
        reason: '远控刷票必须强制重签（电脑重启后旧票在电脑侧已作废）');
    expect(_texts(tester).isNotEmpty, isTrue);
    expect(remote, isNotNull);
  });
}
