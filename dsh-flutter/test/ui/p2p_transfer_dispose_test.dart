/// L5：离开设置页（`BridgeSection.dispose`）必须停掉正在进行的 P2P 传输。
///
/// 用真实 `BridgeSection` + 注入的假传输实现：假实现的 `receiveFile` 挂死，
/// 直到有人调 `cancel()` 才收尾 —— 因此「dispose 后 cancel 被调用」是可观测的。
///
/// 注意面板只在 `conn != null` 时渲染（P2P 真正连上才有传文件行），
/// 所以这里先造一个不碰网络的假连接。
library;

import 'dart:async';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/p2p_connect.dart';
import 'package:dsh_flutter/dsh/p2p_file_transfer.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/bridge_section.dart';
import 'package:dsh_flutter/ui/settings/settings_rows.dart' show SettingsTextField;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{
        'namespaces': <Object?>[
          <String, dynamic>{
            'ns': 'bridge',
            'revision': 1,
            'writable': true,
            'schema': <String, dynamic>{
              'type': 'object',
              'dict': <String, dynamic>{},
            },
            'value': <String, dynamic>{},
            'user': <String, dynamic>{},
          },
        ],
      };
    }
    return <String, dynamic>{};
  }
}

/// 只满足 transport 四项的假会话（不起 UDP、不握手）。
/// 传输挂死，只有 cancel() 能把它放走。
class _HangingTransporter implements P2pFileTransporter {
  final Completer<void> gate = Completer<void>();
  int cancelCalls = 0;
  bool started = false;

  @override
  Future<void> sendFile({
    required String path,
    required String name,
    required P2pProgressCallback onProgress,
  }) async => throw UnimplementedError();

  @override
  Future<String> receiveFile({
    required String remotePath,
    required P2pProgressCallback onProgress,
  }) async {
    started = true;
    onProgress(const P2pTransferProgress(bytes: 1, total: 100));
    await gate.future;
    throw P2pFileCancelled();
  }

  @override
  Future<bool> cancel() async {
    cancelCalls++;
    if (!gate.isCompleted) gate.complete();
    return true;
  }
}

void main() {
  testWidgets('离开页面：dispose 触发 cancel，后台传输被停掉',
      (WidgetTester tester) async {
    // 页面的 ListView 是懒构建：P2P 行排在十几行之后，视口不够高就不会被建出来。
    tester.view.physicalSize = const Size(900, 12000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final _HangingTransporter tx = _HangingTransporter();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => BridgeSection(
            pal: DshPalette.of(ctx),
            client: _FakeClient(),
            connector: P2pConnector(
              openSession: () async => throw StateError('no net'),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    // `_BridgeSectionState` 是库私有类型：按 widget 取 State 再动态注入。
    final State<StatefulWidget> st =
        tester.state(find.byType(BridgeSection));
    (st as dynamic).p2pTransporterForTest = tx;
    // `P2pConnection.session` 是真 `P2PSession` 且必填，测试造不出来；整页也只
    // 需要「连上了没」。所以注入连接判定 + 传输实现，不造 connection 对象。
    (st as dynamic).p2pConnectedForTest = () => true;
    // 赋值本身不触发重建：强制刷一帧，让 ListView 按新判定重新构建。
    (st as dynamic).debugRebuild();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    // 面板只在「已连接」时出现。
    expect(find.byType(P2pTransferPanel), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('p2p-receive-file-button')),
        findsOneWidget);
    // 远端路径字段是 SettingsTextField（内部是 TextField 包一层），直接写控制器。
    final SettingsTextField field = tester.widget<SettingsTextField>(
      find.byKey(const ValueKey<String>('p2p-remote-path-field')),
    );
    field.controller.text = 'D:/big.bin';
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey<String>('p2p-receive-file-button')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(tx.started, isTrue, reason: '传输必须已经开始');
    expect(find.text('取消传输'), findsOneWidget);

    // 离开页面：dispose 必须把在途传输取消掉。
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox())),
    );
    await tester.pump();
    expect(tx.cancelCalls, greaterThanOrEqualTo(1),
        reason: 'dispose 必须调 cancel()，否则后台传输无人可停');
  });
}
