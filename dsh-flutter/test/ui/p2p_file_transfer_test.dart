/// P2P 传文件 UI：面板状态 + 传输参数 + 纯逻辑门槛。
library;

import 'package:dsh_flutter/dsh/p2p_file_transfer.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/bridge_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) =>
              SingleChildScrollView(child: child),
        ),
      ),
    );

void main() {
  group('进度口径', () {
    test('有总数：百分比 + 双档大小', () {
      const p = P2pTransferProgress(bytes: 512, total: 1024);
      expect(p.fraction, 0.5);
      expect(p.label, '50%（512 B / 1.0 KB）');
    });

    test('无总数：只报已传量，不伪造百分比', () {
      const p = P2pTransferProgress(bytes: 2048);
      expect(p.fraction, isNull);
      expect(p.label, '2.0 KB');
    });

    test('超过总数时夹到 100%', () {
      const p = P2pTransferProgress(bytes: 2000, total: 1000);
      expect(p.fraction, 1.0);
    });
  });

  group('路径门槛', () {
    test('接收名取最后一段；反斜杠也认', () {
      expect(p2pReceiveName(r'D:\work\report.pdf'), 'report.pdf');
      expect(p2pReceiveName('/home/u/a.txt'), 'a.txt');
      expect(p2pReceiveName('bare.txt'), 'bare.txt');
      expect(p2pReceiveName(''), 'dsh-file');
    });

    test('发送前校验：空路径 / 不存在', () {
      expect(p2pSendPathError(''), isNotNull);
      expect(p2pSendPathError('/definitely/not/here.bin'), isNotNull);
    });

    test('接收前校验：只认非空', () {
      expect(p2pReceivePathError('   '), isNotNull);
      expect(p2pReceivePathError(r'D:\a.txt'), isNull);
    });
  });

  group('面板 UI 状态', () {
    testWidgets('空闲：两个按钮可用、无进度无结果', (WidgetTester tester) async {
      final ctl = TextEditingController();
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext ctx) => P2pTransferPanel(
            pal: DshPalette.of(ctx),
            remotePath: ctl,
            busy: false,
            onSend: () {},
            onReceive: () {},
          ),
        ),
      ));
      expect(find.text('P2P 传文件'), findsOneWidget);
      expect(find.text('发送文件到电脑'), findsOneWidget);
      expect(find.text('从电脑接收'), findsOneWidget);
      expect(find.text('电脑文件绝对路径'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('p2p-transfer-progress')),
          findsNothing);
      expect(find.byKey(const ValueKey<String>('p2p-transfer-result')),
          findsNothing);
    });

    testWidgets('busy：按钮显示忙碌文案，点击不再回调', (WidgetTester tester) async {
      final ctl = TextEditingController();
      int sends = 0;
      int receives = 0;
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext ctx) => P2pTransferPanel(
            pal: DshPalette.of(ctx),
            remotePath: ctl,
            busy: true,
            progressText: '50%（512 B / 1.0 KB）',
            onSend: () => sends++,
            onReceive: () => receives++,
          ),
        ),
      ));
      expect(find.text('正在发送…'), findsOneWidget);
      expect(find.text('正在接收…'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('p2p-send-file-button')));
      await tester.tap(find.byKey(const ValueKey<String>('p2p-receive-file-button')));
      expect(sends, 0, reason: 'busy 时禁用，不能重复发起');
      expect(receives, 0);
      expect(find.byKey(const ValueKey<String>('p2p-transfer-progress')),
          findsOneWidget);
    });

    testWidgets('结果行：失败与成功都在，文案原样', (WidgetTester tester) async {
      final ctl = TextEditingController();
      Widget build(String text, {required bool failed}) => Builder(
            builder: (BuildContext ctx) => P2pTransferPanel(
              pal: DshPalette.of(ctx),
              remotePath: ctl,
              busy: false,
              resultText: text,
              resultFailed: failed,
              onSend: () {},
              onReceive: () {},
            ),
          );
      await tester.pumpWidget(_host(build('接收失败：timeout', failed: true)));
      expect(find.text('接收失败：timeout'), findsOneWidget);
      await tester.pumpWidget(_host(build('已保存到：/Download/DSH/a.txt', failed: false)));
      expect(find.text('已保存到：/Download/DSH/a.txt'), findsOneWidget);
    });
  });

  group('L5 取消入口', () {
    testWidgets('传输中显示取消按钮，点击触发 onCancel', (WidgetTester tester) async {
      final ctl = TextEditingController();
      int cancels = 0;
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext ctx) => P2pTransferPanel(
            pal: DshPalette.of(ctx),
            remotePath: ctl,
            busy: true,
            progressText: '50%（512 B / 1.0 KB）',
            onSend: () {},
            onReceive: () {},
            onCancel: () => cancels++,
          ),
        ),
      ));
      expect(find.text('取消传输'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('p2p-cancel-transfer-button')),
      );
      await tester.pump();
      expect(cancels, 1, reason: '取消按钮必须真的回调');
    });

    testWidgets('空闲时不显示取消按钮（没有东西可取消）',
        (WidgetTester tester) async {
      final ctl = TextEditingController();
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext ctx) => P2pTransferPanel(
            pal: DshPalette.of(ctx),
            remotePath: ctl,
            busy: false,
            onSend: () {},
            onReceive: () {},
            onCancel: () {},
          ),
        ),
      ));
      expect(
        find.byKey(const ValueKey<String>('p2p-cancel-transfer-button')),
        findsNothing,
      );
    });

    testWidgets('cancelling：按钮变成「正在取消…」且再点无效',
        (WidgetTester tester) async {
      final ctl = TextEditingController();
      int cancels = 0;
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext ctx) => P2pTransferPanel(
            pal: DshPalette.of(ctx),
            remotePath: ctl,
            busy: true,
            cancelling: true,
            onCancel: () => cancels++,
            onSend: () {},
            onReceive: () {},
          ),
        ),
      ));
      expect(find.text('正在取消…'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('p2p-cancel-transfer-button')),
      );
      await tester.pump();
      expect(cancels, 0, reason: '取消中必须禁用，防连点');
    });
  });
}
