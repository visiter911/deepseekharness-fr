/// L5：传输取消的证据。
///
/// 两件事必须同时成立：
///   1) 失败收尾的 `cancel` **不再**用 60s 默认超时（对端失联时它会再拖一分钟）；
///   2) 用户/页面能主动取消：在途 RPC 立刻失败、对端收到 `cancel`、`.part` 被清掉。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p_file_transfer.dart';
import 'package:flutter_test/flutter_test.dart';

/// 记录每次调用用的超时；能把某类 op 挂死不回包（模拟对端失联）。
class _HangingRpc implements P2pFileRpc, P2pFileRpcCancellable {
  _HangingRpc();

  final List<String> ops = <String>[];
  final Map<String, Duration> timeouts = <String, Duration>{};
  final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[];

  /// 这些 op 调用后**永不返回**（不依赖真超时，避免测试等 60 秒）。
  final Set<String> hang = <String>{'getChunk'};
  final Completer<void> _never = Completer<void>();

  int startSize = 1024;
  String startName = 'huge.bin';

  /// getChunk 回多少字节（默认 8）；用来构造「size=0 却回数据」。
  int chunkBytes = 8;

  int cancels = 0;

  /// `cancelPending` 被调用的 transferId（复审返工：验证本层收口确实发生）。
  final List<String> cancelledPending = <String>[];

  /// 仍然「活着」的在途 op（没被取消掉的那些）。
  final Set<String> inFlight = <String>{};

  @override
  int cancelPending(String transferId) {
    cancelledPending.add(transferId);
    inFlight.clear();
    return 1;
  }

  @override
  Future<Map<String, dynamic>> call(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileRpcTimeout,
  }) async {
    ops.add(op);
    frames.add((<String, dynamic>{'op': op})..addAll(args));
    timeouts[op] = timeout;
    inFlight.add(op);
    try {
      switch (op) {
        case 'getStart':
          return <String, dynamic>{'size': startSize, 'name': startName};
        case 'getChunk':
          if (hang.contains('getChunk')) await _never.future;
          return <String, dynamic>{
            'data': base64Encode(Uint8List(chunkBytes)),
            'eof': false,
          };
        case 'cancel':
          cancels++;
          return const <String, dynamic>{};
        case 'getEnd':
        case 'putStart':
        case 'putChunk':
        case 'putEnd':
          return const <String, dynamic>{};
      }
      return const <String, dynamic>{};
    } finally {
      // 只有真正返回/抛出的那一帧才离开「在途」集合；挂死的那帧会一直留着，
      // 但 `cancelPending` 会把它清掉 —— 这正是要验证的东西。
      if (!(_hangKey(op))) inFlight.remove(op);
    }
  }

  bool _hangKey(String op) => hang.contains(op);
}

P2pFileTransfer _tx(_HangingRpc rpc, String dir) =>
    P2pFileTransfer.withRpc(rpc, receiveDir: () async => dir);

Directory _tmp() {
  final Directory d = Directory.systemTemp.createTempSync('p2p_l5');
  addTearDown(() {
    if (d.existsSync()) d.deleteSync(recursive: true);
  });
  return d;
}

int _partsIn(String dir) {
  final Directory d = Directory(dir);
  if (!d.existsSync()) return 0;
  return d.listSync().whereType<File>()
      .where((File f) => f.path.endsWith('.part')).length;
}

/// 等到 `predicate` 成立（最多 [ms] 毫秒）；超时返回 false。
Future<bool> _waitFor(bool Function() predicate, {int ms = 400}) async {
  final DateTime deadline = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return predicate();
}

void main() {
  group('L5 收尾 cancel 的短超时', () {
    test('专用常量存在且远小于单帧默认超时', () {
      expect(kP2pFileCancelTimeout, const Duration(seconds: 3));
      expect(kP2pFileCancelTimeout.inSeconds,
          lessThan(kP2pFileRpcTimeout.inSeconds),
          reason: '改回 60s 即回归');
    });

    test('传输失败时发给对端的 cancel 带 kP2pFileCancelTimeout', () async {
      final Directory dir = _tmp();
      // size=0 但 getChunk 回 8 字节 -> 立刻 size-mismatch -> catch 里发 cancel。
      final _HangingRpc rpc = _HangingRpc()
        ..startSize = 0
        ..hang.clear();
      await expectLater(
        _tx(rpc, dir.path)
            .receiveFileDetailed(remotePath: 'D:/x.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('size-mismatch'))),
      );
      expect(rpc.timeouts['cancel'], kP2pFileCancelTimeout,
          reason: '失败收尾的 cancel 必须是 3s，不能是 60s');
    });

    test('对端失联时整条链路在短时间收尾（不等 60s）', () async {
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc();
      final P2pFileTransfer tx = _tx(rpc, dir.path);
      final Future<P2pFileReceiveResult> f = tx.receiveFileDetailed(
        remotePath: 'D:/huge.bin',
        onProgress: (_) {},
      );
      // 等它真的进到挂死的 getChunk（说明 getStart 已过、闸门已建）。
      expect(await _waitFor(() => rpc.ops.contains('getChunk')), isTrue);
      final Stopwatch sw = Stopwatch()..start();
      expect(await tx.cancel(), isTrue);
      Object? failure;
      await f.then<void>((_) {}, onError: (Object e) {
        failure = e;
      });
      sw.stop();
      expect(failure, isA<P2pFileCancelled>());
      expect((failure! as P2pFileException).code, 'cancelled');
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
          reason: '取消必须立刻收尾，不能等这条 RPC 的 60s 超时');
    });
  });

  group('L5 显式取消句柄', () {
    test('cancel() 在没有在途传输时返回 false（UI 据此还原按钮）', () async {
      final _HangingRpc rpc = _HangingRpc();
      await expectLater(_tx(rpc, _tmp().path).cancel(), completion(isFalse));
      expect(rpc.ops, isEmpty);
    });

    test('取消下载：在途 RPC 立刻失败、对端收到 cancel、.part 被清掉', () async {
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc();
      final P2pFileTransfer tx = _tx(rpc, dir.path);
      final Future<P2pFileReceiveResult> f = tx.receiveFileDetailed(
        remotePath: 'D:/huge.bin',
        onProgress: (_) {},
      );
      expect(await _waitFor(() => rpc.ops.contains('getChunk')), isTrue);
      expect(await tx.cancel(), isTrue);
      await expectLater(f, throwsA(isA<P2pFileCancelled>()));
      expect(rpc.cancels, greaterThanOrEqualTo(1),
          reason: '必须通知对端收尾（否则它会继续等下一块）');
      expect(rpc.timeouts['cancel'], kP2pFileCancelTimeout);
      expect(_partsIn(dir.path), 0, reason: '取消后 .part 不能留在临时目录');
      expect(tx.hasActiveTransfer, isFalse);
    });

    test('取消后可以立刻再发起下一次传输（闸门已复位）', () async {
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc();
      final P2pFileTransfer tx = _tx(rpc, dir.path);
      final Future<P2pFileReceiveResult> first = tx.receiveFileDetailed(
        remotePath: 'D:/a.bin',
        onProgress: (_) {},
      );
      expect(await _waitFor(() => rpc.ops.contains('getChunk')), isTrue);
      await tx.cancel();
      await expectLater(first, throwsA(isA<P2pFileCancelled>()));
      expect(tx.hasActiveTransfer, isFalse);
      // 第二次用一个不挂死的对端，走完整个流程。
      rpc.hang.clear();
      rpc.startSize = 8;
      rpc.chunkBytes = 8;
      final P2pFileReceiveResult second = await tx.receiveFileDetailed(
        remotePath: 'D:/b.bin',
        onProgress: (_) {},
        saveAs: false,
      );
      expect(second.size, 8);
    });

    test('同时发起两次传输被拒绝（单飞行，取消语义无歧义）', () async {
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc();
      final P2pFileTransfer tx = _tx(rpc, dir.path);
      final Future<P2pFileReceiveResult> first = tx.receiveFileDetailed(
        remotePath: 'D:/a.bin',
        onProgress: (_) {},
      );
      await expectLater(
        tx.receiveFileDetailed(remotePath: 'D:/b.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('busy'))),
      );
      await tx.cancel();
      await expectLater(first, throwsA(isA<P2pFileCancelled>()));
    });

    test('取消上传同样生效，且不发 putEnd', () async {
      final Directory dir = _tmp();
      final File src = File('${dir.path}/big.bin')
        ..writeAsBytesSync(Uint8List(4096));
      final _HangingRpc rpc = _HangingRpc()..hang.add('putChunk');
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(rpc);
      final Future<void> f = tx.sendFile(
        path: src.path,
        name: 'big.bin',
        chunkSize: 512,
        onProgress: (_) {},
      );
      expect(await _waitFor(() => rpc.ops.contains('putChunk')), isTrue);
      expect(await tx.cancel(), isTrue);
      await expectLater(f, throwsA(isA<P2pFileCancelled>()));
      expect(rpc.ops, isNot(contains('putEnd')),
          reason: '取消的上传不能宣布完成');
      expect(rpc.cancels, greaterThanOrEqualTo(1));
    });
  });

  group('L5 复审返工：取消后不再有活等待', () {
    test('cancel() 会调 RPC 层的 cancelPending，且闸门先失败', () async {
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc();
      final P2pFileTransfer tx = _tx(rpc, dir.path);
      final Future<P2pFileReceiveResult> f = tx.receiveFileDetailed(
        remotePath: 'D:/huge.bin',
        onProgress: (_) {},
      );
      expect(await _waitFor(() => rpc.inFlight.contains('getChunk')), isTrue);
      expect(await tx.cancel(), isTrue);
      await expectLater(f, throwsA(isA<P2pFileCancelled>()));
      expect(rpc.cancelledPending, isNotEmpty,
          reason: '取消必须让 RPC 层摘掉在途等待项，而不是留到 60s 超时');
      expect(rpc.inFlight, isEmpty,
          reason: '取消之后不能还有活着的在途帧');
    });

    test('失败收尾（不是用户取消）同样会清掉在途项', () async {
      // 让 getChunk 先挂住，再从外部把传输判失败是不可能的；这里用「取块成功后
      // 大小不符」制造失败，并检查 _endTransfer 的清理也调了 cancelPending。
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc()
        ..startSize = 0
        ..hang.clear();
      await expectLater(
        _tx(rpc, dir.path)
            .receiveFileDetailed(remotePath: 'D:/x.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>()),
      );
      expect(rpc.cancelledPending, isNotEmpty,
          reason: '失败收尾也要把可能残留的在途项摘掉');
    });

    test('取消后立刻再来一次传输：上一次的在途项不影响新的', () async {
      final Directory dir = _tmp();
      final _HangingRpc rpc = _HangingRpc();
      final P2pFileTransfer tx = _tx(rpc, dir.path);
      final Future<P2pFileReceiveResult> f = tx.receiveFileDetailed(
        remotePath: 'D:/a.bin',
        onProgress: (_) {},
      );
      expect(await _waitFor(() => rpc.inFlight.contains('getChunk')), isTrue);
      await tx.cancel();
      await expectLater(f, throwsA(isA<P2pFileCancelled>()));
      rpc.hang.clear();
      rpc.startSize = 8;
      rpc.chunkBytes = 8;
      final P2pFileReceiveResult ok = await tx.receiveFileDetailed(
        remotePath: 'D:/b.bin',
        onProgress: (_) {},
        saveAs: false,
      );
      expect(ok.size, 8);
    });
  });
}
