/// L5 复审返工：取消之后 **transport 层**不能留下活等待。
///
/// 之前的收口只做到「让等待方立刻失败」，而 transport 里那条文件帧等待项
/// 仍然活着，一直挂到自己的 60s 超时才被清。这里用真实 [P2pBridgeTransport]
/// （假会话 + 假可靠层，不起 UDP）验证：取消/失败收尾后
/// `pendingFileCount == 0` 且 `pendingFileTransferIds` 为空。
library;

import 'dart:io';

import 'package:dsh_flutter/dsh/bridge_transport.dart' show BridgeException;
import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:dsh_flutter/dsh/p2p_bridge_transport.dart';
import 'package:dsh_flutter/dsh/p2p_file_transfer.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假会话：只满足 transport 需要的四项。
class _FakeSession implements P2pTransportSession {
  _FakeSession() {
    reliable = ReliableChannel(send: (_) {}, onMessage: (_) {});
  }

  @override
  ReliableChannel? reliable;
  @override
  bool get handshakeReady => true;
  @override
  String? get peerAddress => '10.0.0.2:9999';
  @override
  int get port => 9999;
}

P2pBridgeTransport _transport() => P2pBridgeTransport(_FakeSession());

Directory _tmp() {
  final Directory d = Directory.systemTemp.createTempSync('p2p_l5_t');
  addTearDown(() {
    if (d.existsSync()) d.deleteSync(recursive: true);
  });
  return d;
}

void main() {
  group('transport 层按 transferId 取消', () {
    test('cancelFileTransfer 立刻完成在途帧并以 cancelled 失败，等待表清空', () async {
      final P2pBridgeTransport tx = _transport();
      final Future<Map<String, dynamic>> f = tx.fileRequest(
        'getChunk',
        <String, dynamic>{
          'transferId': 'tid-1',
          'offset': 0,
          'maxBytes': 1024,
        },
      );
      await Future<void>.delayed(Duration.zero);
      expect(tx.pendingFileCount, 1, reason: '帧已登记');
      expect(tx.pendingFileTransferIds, <String>['tid-1']);

      final int n = tx.cancelFileTransfer('tid-1');
      expect(n, 1, reason: '必须摘掉这一帧');
      await expectLater(
        f,
        throwsA(isA<BridgeException>()
            .having((BridgeException e) => e.code, 'code', equals('cancelled'))),
      );
      expect(tx.pendingFileCount, 0);
      expect(tx.pendingFileTransferIds, isEmpty,
          reason: '取消之后不能还有活等待');
      tx.close();
    });

    test('只取消指定的 transferId：别的在途帧不受影响', () async {
      final P2pBridgeTransport t = _transport();
      final Future<Map<String, dynamic>> a = t.fileRequest(
        'getChunk',
        <String, dynamic>{'transferId': 'tid-a', 'offset': 0, 'maxBytes': 8},
      );
      final Future<Map<String, dynamic>> b = t.fileRequest(
        'getChunk',
        <String, dynamic>{'transferId': 'tid-b', 'offset': 0, 'maxBytes': 8},
      );
      await Future<void>.delayed(Duration.zero);
      expect(t.pendingFileCount, 2);
      expect(t.cancelFileTransfer('tid-a'), 1);
      await expectLater(a, throwsA(isA<BridgeException>()));
      expect(t.pendingFileTransferIds, <String>['tid-b'],
          reason: 'tid-b 不该被误伤');
      // 收尾：把 b 也取消掉，避免测试结束时留下悬挂 future。
      t.cancelFileTransfer('tid-b');
      await b.then<void>((_) {}, onError: (Object _) {});
      expect(t.pendingFileCount, 0);
      t.close();
    });

    test('未知 transferId 是无操作（不误伤、不抛）', () {
      final P2pBridgeTransport t = _transport();
      expect(t.cancelFileTransfer('nope'), 0);
      expect(t.cancelFileTransfer(''), 0);
      expect(t.pendingFileCount, 0);
      t.close();
    });

    test('正常回包后反查表也摘干净（不随大文件增长）', () async {
      final P2pBridgeTransport t = _transport();
      final Future<Map<String, dynamic>> f = t.fileRequest(
        'getChunk',
        <String, dynamic>{'transferId': 'tid-ok', 'offset': 0, 'maxBytes': 8},
      );
      await Future<void>.delayed(Duration.zero);
      // 伪造一条 file-res 回包：直接走 transport 的收包入口。
      t.onMessage('{"t":"file-res","id":1,"ok":true,"value":{}}');
      await f;
      expect(t.pendingFileCount, 0);
      expect(t.pendingFileTransferIds, isEmpty);
      t.close();
    });
  });

  group('P2pFileTransfer + 真实 transport：取消后无活等待', () {
    test('取消下载：transport 的 in-flight 文件帧被立刻摘掉', () async {
      final P2pBridgeTransport tr = _transport();
      final Directory dir = _tmp();
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        P2pTransportFileRpc(tr),
        receiveDir: () async => dir.path,
      );
      // 对端不回包：getStart 会挂到自己的超时（这里用短超时免得测试等 60s）。
      final Future<P2pFileReceiveResult> f = tx.receiveFileDetailed(
        remotePath: 'D:/big.bin',
        onProgress: (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(tr.pendingFileTransferIds, isNotEmpty,
          reason: 'getStart 帧应当在等回包');
      expect(await tx.cancel(), isTrue);
      await expectLater(f, throwsA(isA<P2pFileCancelled>()));
      expect(tr.pendingFileCount, 0, reason: '取消后不能还有活等待');
      expect(tr.pendingFileTransferIds, isEmpty);
      tr.close();
    });

    test('传输成功后 transport 也干干净净（不泄漏等待项）', () async {
      final P2pBridgeTransport tr = _transport();
      final Directory dir = _tmp();
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        P2pTransportFileRpc(tr),
        receiveDir: () async => dir.path,
        // 默认保存实现走 MethodChannel，测试里没有 binding；注入一个即可。
        save: (String name, String src) async => 'Download/DSH/$name',
      );
      // 用 size=0 且 eof 的回包走完一次下载。
      final Future<P2pFileReceiveResult> f =
          tx.receiveFileDetailed(remotePath: 'D:/empty.bin', onProgress: (_) {});
      // 按步骤回包：transport 的帧 id 自增（getStart=1、getChunk=2、getEnd=3），
      // 但必须在**上一步确实登记**之后再回，否则回包早于登记会被丢弃。
      Future<void> replyWhenPending(int id, String body) async {
        for (int i = 0; i < 400 && tr.pendingFileCount == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(tr.pendingFileCount, greaterThan(0),
            reason: 'id=$id 之前必须有帧在等回包');
        tr.onMessage('{"t":"file-res","id":$id,"ok":true,"value":$body}');
      }
      await replyWhenPending(1, '{"size":0,"name":"empty.bin"}');
      await replyWhenPending(2, '{"data":"","eof":true}');
      await replyWhenPending(3, '{}');
      final P2pFileReceiveResult r = await f.timeout(
        const Duration(seconds: 5),
      );
      expect(r.size, 0);
      expect(tr.pendingFileCount, 0);
      expect(tr.pendingFileTransferIds, isEmpty);
      tr.close();
    });
  });
}
