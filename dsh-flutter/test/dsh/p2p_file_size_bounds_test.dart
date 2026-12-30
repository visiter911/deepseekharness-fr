/// L4：P2P 下载/上传的**大小边界**证据（恶意对端 / 超限 / 负 size / size=0 / 短读 / 空落盘路径）。
///
/// 只用假 [P2pFileRpc] 扮演电脑端：不起网络、不碰真 transport。重点是验证「对端撒谎时
/// 手机端会不会把磁盘写满、会不会把坏文件当成功交给保存回调」。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p_file_transfer.dart';
import 'package:flutter_test/flutter_test.dart';

/// 可以按剧本撒谎的对端：size 自报、每块大小、eof 都由测试指定。
class _ScriptedRpc implements P2pFileRpc {
  _ScriptedRpc();

  final List<String> ops = <String>[];
  final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[];
  final Map<String, Duration> timeouts = <String, Duration>{};

  /// getStart 回包里的 size（可为 null = 缺省、负数、double 等任意值）。
  Object? startSize;
  String startName = 'evil.bin';

  /// 每次 getChunk 都吐这么多字节（模拟「谎报 size 后无限吐块」）。
  int chunkBytes = 0;

  /// 第几次 getChunk 之后抛错（null = 不抛）。
  int? failAtChunk;

  /// data 字段直接换成非字符串（模拟对端回包形状不对）。
  bool dataNotString = false;

  /// 在途 RPC 永不返回（模拟对端失联）。
  bool hang = false;
  final Completer<void> _never = Completer<void>();
  int cancels = 0;

  @override
  Future<Map<String, dynamic>> call(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileRpcTimeout,
  }) async {
    ops.add(op);
    frames.add((<String, dynamic>{'op': op})..addAll(args));
    timeouts[op] = timeout;
    switch (op) {
      case 'getStart':
        return <String, dynamic>{
          if (startSize != null) 'size': startSize,
          'name': startName,
        };
      case 'getChunk':
        final int n = ops.where((String o) => o == 'getChunk').length;
        if (failAtChunk != null && n >= failAtChunk!) {
          throw P2pFileException('对端读取失败', code: 'io');
        }
        if (hang) await _never.future;
        return <String, dynamic>{
          'data': dataNotString ? 42 : base64Encode(Uint8List(chunkBytes)),
          'eof': false,
        };
      case 'getEnd':
        return const <String, dynamic>{};
      case 'cancel':
        cancels++;
        return const <String, dynamic>{};
      case 'putStart':
      case 'putChunk':
        return const <String, dynamic>{};
      case 'putEnd':
        return <String, dynamic>{'path': '/tmp/pc/x'};
    }
    return const <String, dynamic>{};
  }
}

/// 建一个传输对象，收尾时删掉它用过的临时目录。
P2pFileTransfer _tx(
  _ScriptedRpc rpc, {
  Future<String?> Function(String, String)? save,
  String? fixedDir,
}) {
  final List<Directory> dirs = <Directory>[];
  addTearDown(() {
    for (final Directory d in dirs) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
  });
  return P2pFileTransfer.withRpc(
    rpc,
    save: save,
    receiveDir: () async {
      if (fixedDir != null) return fixedDir;
      final Directory d = Directory.systemTemp.createTempSync('p2p_l4');
      dirs.add(d);
      return d.path;
    },
  );
}

/// 目录里残留的 `.part` 数量（证明失败后确实清理了）。
int _partsIn(String dir) {
  final Directory d = Directory(dir);
  if (!d.existsSync()) return 0;
  return d.listSync().whereType<File>()
      .where((File f) => f.path.endsWith('.part')).length;
}

void main() {
  group('L4 getStart 的 size 校验', () {
    test('size 为负 -> bad-data，发 cancel、不请求任何块', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()..startSize = -1;
      await expectLater(
        _tx(rpc).receiveFileDetailed(
          remotePath: 'D:/evil.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('bad-data'))),
      );
      expect(rpc.ops, isNot(contains('getChunk')),
          reason: '负 size 不允许进入取块循环');
      expect(rpc.ops, contains('cancel'), reason: '失败必须通知对端收尾');
    });

    test('size 缺省 -> bad-data（协议里 size 必报，不当 0 处理）', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()..startSize = null;
      await expectLater(
        _tx(rpc).receiveFileDetailed(
          remotePath: 'D:/evil.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('bad-data'))),
      );
      expect(rpc.ops, isNot(contains('getChunk')));
    });

    test('size 不是整数 -> bad-data', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()..startSize = 3.5;
      await expectLater(
        _tx(rpc).receiveFileDetailed(
          remotePath: 'D:/evil.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('bad-data'))),
      );
    });

    test('size 超过 256 MiB -> too-large，一块都不取', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()..startSize = kP2pFileMaxBytes + 1;
      await expectLater(
        _tx(rpc).receiveFileDetailed(
          remotePath: 'D:/evil.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('too-large'))),
      );
      expect(rpc.ops, isNot(contains('getChunk')));
    });
  });

  group('L4 循环内的累计字节闸门（恶意对端）', () {
    test('谎报 size=1024 却每块回满 64 KiB：第一块就被拒，.part 被清掉', () async {
      final Directory dir = Directory.systemTemp.createTempSync('p2p_l4_probe');
      addTearDown(() => dir.deleteSync(recursive: true));
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 1024
        ..chunkBytes = 64 * 1024;
      await expectLater(
        _tx(rpc, fixedDir: dir.path).receiveFileDetailed(
          remotePath: 'D:/evil.bin',
          onProgress: (_) {},
          chunkSize: 64 * 1024,
        ),
        throwsA(isA<P2pFileException>().having(
            (P2pFileException e) => e.code, 'code', equals('size-mismatch'))),
      );
      expect(rpc.ops.where((String o) => o == 'getChunk').length, 1,
          reason: '超限必须在**写盘之前**发现，不能多取一块');
      expect(_partsIn(dir.path), 0, reason: '失败后 .part 必须被清掉');
      expect(rpc.cancels, 1);
    });

    test('单块超过请求的 maxBytes -> size-mismatch', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 200 * 1024
        ..chunkBytes = 16 * 1024;
      await expectLater(
        _tx(rpc).receiveFileDetailed(
          remotePath: 'D:/evil.bin',
          onProgress: (_) {},
          chunkSize: 4096,
        ),
        throwsA(isA<P2pFileException>().having(
            (P2pFileException e) => e.code, 'code', equals('size-mismatch'))),
      );
      expect(rpc.ops.where((String o) => o == 'getChunk').length, 1);
    });

    test('data 字段不是字符串 -> bad-data（不靠类型断言崩溃）', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 8
        ..dataNotString = true;
      await expectLater(
        _tx(rpc).receiveFileDetailed(
          remotePath: 'D:/a.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('bad-data'))),
      );
    });

    test('size=0 却回 1 字节：立刻以 size-mismatch 失败，不落盘', () async {
      final Directory dir = Directory.systemTemp.createTempSync('p2p_l4_zero');
      addTearDown(() => dir.deleteSync(recursive: true));
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 0
        ..chunkBytes = 1;
      await expectLater(
        _tx(rpc, fixedDir: dir.path)
            .receiveFileDetailed(remotePath: 'D:/zero.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>().having(
            (P2pFileException e) => e.code, 'code', equals('size-mismatch'))),
      );
      expect(_partsIn(dir.path), 0);
    });

    test('size=0 且对端确实回空块：成功、0 字节、正常保存', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 0
        ..chunkBytes = 0
        ..startName = 'empty.txt';
      String? savedName;
      String? savedSrc;
      final P2pFileReceiveResult r = await _tx(
        rpc,
        save: (String n, String src) async {
          savedName = n;
          savedSrc = src;
          return 'Download/DSH/$n';
        },
      ).receiveFileDetailed(remotePath: 'D:/empty.txt', onProgress: (_) {});
      expect(r.size, 0);
      expect(r.savedPath, 'Download/DSH/empty.txt');
      expect(savedName, 'empty.txt');
      expect(savedSrc, isNotNull);
    });
  });

  group('L4 收尾与落盘', () {
    test('对端少给数据（offset != size）-> size-mismatch，不落盘', () async {
      String? saved;
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 100
        ..chunkBytes = 0;
      await expectLater(
        _tx(rpc, save: (String n, String s) async {
          saved = n;
          return 'Download/DSH/$n';
        }).receiveFileDetailed(remotePath: 'D:/short.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>().having(
            (P2pFileException e) => e.code, 'code', equals('size-mismatch'))),
      );
      expect(saved, isNull, reason: '大小不符时绝不能交给保存回调');
    });

    test('保存回调返回空/空白路径 -> save-failed（不再显示「已保存到：」）', () async {
      for (final Object? bad in <Object?>[null, '', '   ']) {
        final _ScriptedRpc rpc = _ScriptedRpc()
          ..startSize = 3
          ..chunkBytes = 3;
        await expectLater(
          _tx(rpc, save: (String n, String s) async => bad as String?)
              .receiveFileDetailed(
            remotePath: 'D:/a.bin',
            onProgress: (_) {},
          ),
          throwsA(isA<P2pFileException>().having(
              (P2pFileException e) => e.code, 'code', equals('save-failed'))),
          reason: '空返回 = 没落盘，必须失败（bad=$bad）',
        );
      }
    });

    test('receiveFile 也不再返回空串：直接抛 save-failed', () async {
      final _ScriptedRpc rpc = _ScriptedRpc()
        ..startSize = 2
        ..chunkBytes = 2;
      await expectLater(
        _tx(rpc, save: (String n, String s) async => null)
            .receiveFile(remotePath: 'D:/a.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', equals('save-failed'))),
      );
    });
  });

  group('L4 上传中途短读', () {
    test('文件传输中被截短 -> short-read，且**不**发误导性的 putEnd', () async {
      final Directory dir = Directory.systemTemp.createTempSync('p2p_l4_short');
      addTearDown(() => dir.deleteSync(recursive: true));
      final File src = File('${dir.path}/src.bin')
        ..writeAsBytesSync(Uint8List(1000));
      final _ScriptedRpc rpc = _ScriptedRpc();
      Object? failure;
      final Future<void> f = P2pFileTransfer.withRpc(rpc).sendFile(
        path: src.path,
        name: 'src.bin',
        chunkSize: 400,
        onProgress: (P2pTransferProgress p) {
          // 传完第一块后把源文件截短：下一块必然读不满。
          if (p.bytes == 400) src.writeAsBytesSync(Uint8List(400));
        },
      );
      await f.then<void>((_) {}, onError: (Object e) {
        failure = e;
      });
      expect(failure, isA<P2pFileException>());
      expect((failure! as P2pFileException).code, 'short-read');
      expect(rpc.ops, isNot(contains('putEnd')),
          reason: '读不满就不能按原 size 宣布完成');
      expect(rpc.ops, contains('cancel'));
    });
  });
}