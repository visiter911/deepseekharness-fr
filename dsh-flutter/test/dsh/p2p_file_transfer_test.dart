/// P2P 文件传输（手机端）的协议级证据：假 [P2pFileRpc] 扮演电脑端。
///
/// 契约（见 `lib/dsh/p2p_file_transfer.dart` 顶部注释）：
///   putStart {transferId,name,size} / putChunk {transferId,offset,data(base64)} /
///   putEnd {transferId} -> {path?} / getStart {transferId,path} -> {size,name?} /
///   getChunk {transferId,offset,maxBytes} -> {data,eof?} / getEnd / cancel。
/// 重点钉住：offset **严格接续**、单块 ≤ 1 MiB、单文件 ≤ 256 MiB、失败即 cancel。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p_file_transfer.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假电脑端：按 putStart/putChunk/putEnd 组装字节，或按 getStart/getChunk 回放。
class _FakeRpc implements P2pFileRpc {
  _FakeRpc();

  final List<String> ops = <String>[];
  final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[];
  Uint8List? uploaded;
  int? startedSize;
  String? startedName;

  /// 下载侧的数据源（getStart/getChunk 从这里切片）。
  Uint8List serve = Uint8List(0);
  int serveSize = -1;
  String serveName = 'file.bin';

  /// 在第 N 次 putChunk 上抛错（模拟对端拒收）。
  int? failPutChunkAt;
  int? failGetChunkAt;
  bool failPutStart = false;

  /// 严格的 offset 接续检查（对端约定）。
  int expectedPutOffset = 0;
  int expectedGetOffset = 0;

  @override
  Future<Map<String, dynamic>> call(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileRpcTimeout,
  }) async {
    ops.add(op);
    frames.add((<String, dynamic>{'op': op})..addAll(args));
    switch (op) {
      case 'putStart':
        if (failPutStart) {
          throw P2pFileException('磁盘已满', code: 'io');
        }
        startedSize = (args['size'] as num).toInt();
        startedName = args['name'] as String?;
        uploaded = Uint8List(startedSize!);
        expectedPutOffset = 0;
        return const <String, dynamic>{};
      case 'putChunk':
        final int at = args['offset'] as int;
        if (at != expectedPutOffset) {
          throw P2pFileException('offset 不接续：期望 $expectedPutOffset 收到 $at',
              code: 'bad-offset');
        }
        if (failPutChunkAt != null && ops.where((String o) => o == 'putChunk').length == failPutChunkAt) {
          throw P2pFileException('对端拒收', code: 'rejected');
        }
        final List<int> bytes = base64Decode(args['data'] as String);
        if (bytes.length > kP2pFileMaxChunkBytes) {
          throw P2pFileException('单块超过 1 MiB', code: 'chunk-too-large');
        }
        uploaded!.setRange(at, at + bytes.length, bytes);
        expectedPutOffset = at + bytes.length;
        return const <String, dynamic>{};
      case 'putEnd':
        // PC 侧实测契约：size 必填、必须是非负整数；缺了整次上传失败。
        final Object? size = args['size'];
        if (size is! int || size < 0) {
          throw P2pFileException('size must be non-negative integer',
              code: 'arguments-invalid');
        }
        // 完整性：已收字节必须正好等于声明的 size。
        if (uploaded != null && expectedPutOffset != size) {
          throw P2pFileException(
              'data length $expectedPutOffset != size $size',
              code: 'size-mismatch');
        }
        return <String, dynamic>{'path': '/tmp/pc/${startedName ?? 'x'}'};
      case 'getStart':
        final int size = serveSize >= 0 ? serveSize : serve.length;
        if (size > kP2pFileMaxBytes) {
          // 电脑端也会拒绝：这里直接吐一个超限的 size，让客户端先拦。
          return <String, dynamic>{'size': size, 'name': serveName};
        }
        expectedGetOffset = 0;
        return <String, dynamic>{'size': size, 'name': serveName};
      case 'getChunk':
        final int at = args['offset'] as int;
        final int max = (args['maxBytes'] as num).toInt();
        if (failGetChunkAt != null && ops.where((String o) => o == 'getChunk').length == failGetChunkAt) {
          throw P2pFileException('读取失败', code: 'io');
        }
        final int size = serveSize >= 0 ? serveSize : serve.length;
        final int end = at + max > size ? size : at + max;
        // 数据源可能短于声明的 size（模拟对端少给一块）；越界按剩余字节截断。
        final int safeEnd = end > serve.length ? serve.length : end;
        final int safeAt = at > serve.length ? serve.length : at;
        final Uint8List slice = Uint8List.fromList(serve.sublist(safeAt, safeEnd));
        expectedGetOffset = end;
        return <String, dynamic>{
          'data': base64Encode(slice),
          'eof': end >= size,
        };
      case 'getEnd':
        return const <String, dynamic>{};
      case 'cancel':
        return const <String, dynamic>{};
    }
    throw P2pFileException('未知 op: $op', code: 'unknown-op');
  }
}

/// 临时文件（上传源）。
File _tmpFile(String content) {
  final Directory dir = Directory.systemTemp.createTempSync('p2p_send');
  final File f = File('${dir.path}/src.bin');
  f.writeAsBytesSync(utf8.encode(content));
  addTearDown(() => dir.deleteSync(recursive: true));
  return f;
}

void main() {
  group('上传（putStart/putChunk/putEnd）', () {
    test('分块 2 字节：offset 严格接续，进度累加，putEnd 回传远端路径', () async {
      final File src = File('${Directory.systemTemp.createTempSync('p2p_u').path}/a.bin')
        ..writeAsBytesSync(<int>[1, 2, 3, 4, 5]);
      final _FakeRpc rpc = _FakeRpc();
      final List<P2pTransferProgress> progress = <P2pTransferProgress>[];
      P2pFileSendResult? result;
      await P2pFileTransfer.withRpc(
        rpc,
        receiveDir: () async => Directory.systemTemp.createTempSync('p2p_r').path,
      ).sendFile(
        path: src.path,
        name: 'a.bin',
        chunkSize: 2,
        onProgress: progress.add,
        onResult: (P2pFileSendResult r) => result = r,
      );
      expect(rpc.ops, <String>['putStart', 'putChunk', 'putChunk', 'putChunk', 'putEnd']);
      final List<Map<String, dynamic>> chunks =
          rpc.frames.where((Map<String, dynamic> f) => f['op'] == 'putChunk').toList();
      expect(chunks.map((Map<String, dynamic> f) => f['offset']), <int>[0, 2, 4]);
      expect(rpc.uploaded, <int>[1, 2, 3, 4, 5], reason: '对端拼出来的字节与原文件一致');
      expect(progress.map((P2pTransferProgress p) => p.bytes), <int>[2, 4, 5]);
      expect(progress.last.fraction, 1.0);
      expect(result!.size, 5);
      expect(result!.remotePath, '/tmp/pc/a.bin');
      expect(result!.transferId, isNotEmpty);
    });

    test('空文件也走 putEnd（零字节是完整传输）', () async {
      final File src = _tmpFile('');
      final _FakeRpc rpc = _FakeRpc();
      await P2pFileTransfer.withRpc(rpc).sendFile(
        path: src.path,
        name: 'empty.txt',
        onProgress: (_) {},
      );
      expect(rpc.ops, <String>['putStart', 'putEnd']);
    });


    test('上传完整成功（putEnd 带 size），对端校验通过并回远端路径', () async {
      final File src = _tmpFile('hello-p2p');
      final _FakeRpc rpc = _FakeRpc();
      P2pFileSendResult? result;
      await P2pFileTransfer.withRpc(rpc).sendFile(
        path: src.path,
        name: 'hello.txt',
        chunkSize: 4,
        onProgress: (_) {},
        onResult: (P2pFileSendResult r) => result = r,
      );
      final Map<String, dynamic> end =
          rpc.frames.firstWhere((Map<String, dynamic> f) => f['op'] == 'putEnd');
      expect(end['size'], 9, reason: 'putEnd 必须带 size（PC 强制校验）');
      expect(rpc.uploaded, utf8.encode('hello-p2p'));
      expect(result!.remotePath, '/tmp/pc/hello.txt');
    });

    test('默认分块 64 KiB，协议单块上限仍是 1 MiB（clamp 生效）', () {
      // 真机教训：1 MiB 默认块 → base64 ~1.4MB → 可靠层一轮同步发 ~1500 个分片，
      // 主 isolate 卡 10-15s 并触发 ANR。默认降到 64 KiB。
      expect(kP2pFileChunkSize, 64 * 1024);
      expect(kP2pFileMaxChunkBytes, 1024 * 1024);
      expect(p2pEffectiveChunkSize(0), 64 * 1024, reason: '<=0 取默认');
      expect(p2pEffectiveChunkSize(-1), 64 * 1024);
      expect(p2pEffectiveChunkSize(1024), 1024, reason: '更小的自选值保留');
      expect(p2pEffectiveChunkSize(0x7FFFFFFF), kP2pFileMaxChunkBytes,
          reason: '超过上限一律夹到 1 MiB，不发给对端');
    });

    test('不传 chunkSize 时，1 MiB 数据按 64 KiB 切成 16 块', () async {
      final Directory dir = Directory.systemTemp.createTempSync('p2p_def_chunk');
      final File src = File('${dir.path}/big.bin')
        ..writeAsBytesSync(List<int>.filled(1024 * 1024, 7));
      final _FakeRpc rpc = _FakeRpc();
      await P2pFileTransfer.withRpc(rpc).sendFile(
        path: src.path,
        name: 'big.bin',
        onProgress: (_) {},
      );
      final int chunks = rpc.ops.where((String o) => o == 'putChunk').length;
      expect(chunks, 16, reason: '默认 64 KiB 分块');
      final Map<String, dynamic> end =
          rpc.frames.firstWhere((Map<String, dynamic> f) => f['op'] == 'putEnd');
      expect(end['size'], 1024 * 1024);
    });

    test('上传中途失败：抛出并发出 cancel，不吞错', () async {
      final File src = _tmpFile('abcdef');
      final _FakeRpc rpc = _FakeRpc()..failPutChunkAt = 2;
      await expectLater(
        P2pFileTransfer.withRpc(rpc).sendFile(
          path: src.path,
          name: 'x.bin',
          chunkSize: 2,
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'rejected')),
      );
      expect(rpc.ops.last, 'cancel');
    });

    test('putStart 失败也 cancel，且错误码透传', () async {
      final File src = _tmpFile('abc');
      final _FakeRpc rpc = _FakeRpc()..failPutStart = true;
      await expectLater(
        P2pFileTransfer.withRpc(rpc).sendFile(
          path: src.path,
          name: 'y.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'io')),
      );
      expect(rpc.ops.contains('cancel'), isTrue);
    });

    test('文件不存在在发帧前就被拦', () async {
      final _FakeRpc rpc = _FakeRpc();
      await expectLater(
        P2pFileTransfer.withRpc(rpc).sendFile(
          path: '/no/such/file',
          name: 'n',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'not-found')),
      );
      expect(rpc.ops, isEmpty);
    });
  });

  group('下载（getStart/getChunk/getEnd）', () {
    test('写临时文件、按 offset 拉块，保存回调拿到临时路径', () async {
      final Uint8List data = Uint8List.fromList(<int>[9, 8, 7, 6, 5]);
      final _FakeRpc rpc = _FakeRpc()..serve = data;
      final Directory recvDir = Directory.systemTemp.createTempSync('p2p_recv');
      final List<P2pTransferProgress> progress = <P2pTransferProgress>[];
      String? savedName;
      String? savedSource;
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        rpc,
        receiveDir: () async => recvDir.path,
        save: (String name, String sourcePath) async {
          savedName = name;
          savedSource = sourcePath;
          return 'Download/$name';
        },
      );
      final String shown = await tx.receiveFile(
        remotePath: '/pc/data.bin',
        chunkSize: 2,
        onProgress: progress.add,
      );
      expect(shown, 'Download/file.bin');
      expect(savedName, 'file.bin');
      // 5 字节 / 2 字节一块 = 3 块（最后一块只有 1 字节）。
      expect(progress.map((P2pTransferProgress p) => p.bytes), <int>[2, 4, 5]);
      // 临时文件在保存后被删掉。
      expect(File(savedSource!).existsSync(), isFalse);
      expect(rpc.ops.where((String o) => o == 'getChunk').length, 3);
    });


    test('最后一块正好满一块且 eof=true：不再多请求一次 getChunk', () async {
      // 4 字节 / 2 字节一块 = 两块，第二块是满块；PC 用 eof 收尾 → 只发 2 次 getChunk。
      final _FakeRpc rpc = _FakeRpc()..serve = Uint8List.fromList(<int>[1, 2, 3, 4]);
      final Directory recvDir = Directory.systemTemp.createTempSync('p2p_recv_eof');
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        rpc,
        receiveDir: () async => recvDir.path,
      );
      await tx.receiveFile(
        remotePath: '/pc/full.bin',
        chunkSize: 2,
        saveAs: false,
        onProgress: (_) {},
      );
      expect(rpc.ops.where((String o) => o == 'getChunk').length, 2,
          reason: 'eof=true 的满块之后不该再要下一块');
      expect(rpc.ops.last, 'getEnd');
    });


    test('size 不符（对端少给一块）：getEnd 后、保存前抛 size-mismatch，不落盘', () async {
      // 声明 6 字节，但数据只有 4 字节且 eof=true → 收尾校验失败。
      final _FakeRpc rpc = _FakeRpc()
        ..serve = Uint8List.fromList(<int>[1, 2, 3, 4])
        ..serveSize = 6;
      final Directory recvDir = Directory.systemTemp.createTempSync('p2p_mismatch');
      bool saved = false;
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        rpc,
        receiveDir: () async => recvDir.path,
        save: (String n, String s) async {
          saved = true;
          return 'x';
        },
      );
      await expectLater(
        tx.receiveFile(remotePath: '/pc/short.bin', chunkSize: 2, onProgress: (_) {}),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'size-mismatch')),
      );
      expect(rpc.ops.contains('getEnd'), isTrue, reason: '在 getEnd 之后校验');
      expect(saved, isFalse, reason: '校验失败不该调用保存回调');
      expect(recvDir.listSync(), isEmpty, reason: '.part 已被清掉');
    });

    test('saveAs=false：返回临时路径，不调保存回调，文件仍在', () async {
      final Uint8List data = Uint8List.fromList(<int>[1, 2, 3]);
      final _FakeRpc rpc = _FakeRpc()..serve = data;
      final Directory recvDir = Directory.systemTemp.createTempSync('p2p_recv2');
      bool saved = false;
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        rpc,
        receiveDir: () async => recvDir.path,
        save: (String n, String s) async {
          saved = true;
          return 'x';
        },
      );
      final String path = await tx.receiveFile(
        remotePath: '/pc/b.bin',
        chunkSize: 1,
        saveAs: false,
        onProgress: (_) {},
      );
      expect(saved, isFalse);
      expect(File(path).readAsBytesSync(), <int>[1, 2, 3]);
      expect(rpc.ops.last, 'getEnd');
    });

    test('下载中途失败：抛错、发 cancel、清掉临时文件', () async {
      final _FakeRpc rpc = _FakeRpc()..serve = Uint8List.fromList(<int>[1, 2, 3, 4]);
      rpc.failGetChunkAt = 2;
      final Directory recvDir = Directory.systemTemp.createTempSync('p2p_recv3');
      final P2pFileTransfer tx = P2pFileTransfer.withRpc(
        rpc,
        receiveDir: () async => recvDir.path,
      );
      await expectLater(
        tx.receiveFile(remotePath: '/pc/c.bin', chunkSize: 2, onProgress: (_) {}),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'io')),
      );
      expect(rpc.ops.last, 'cancel');
      expect(recvDir.listSync(), isEmpty, reason: '失败后不留 .part 文件');
    });
  });

  group('256 MiB 上限', () {
    test('常量就是 256 MiB，且是默认分块与单块上限的整数倍', () {
      expect(kP2pFileMaxBytes, 256 * 1024 * 1024);
      expect(kP2pFileMaxBytes % kP2pFileChunkSize, 0);
      expect(kP2pFileMaxBytes % kP2pFileMaxChunkBytes, 0);
    });

    test('下载侧：对端报的 size 超过上限直接拒绝（不发 getChunk）', () async {
      final _FakeRpc rpc = _FakeRpc()..serveSize = kP2pFileMaxBytes + 1;
      final Directory recvDir = Directory.systemTemp.createTempSync('p2p_recv4');
      await expectLater(
        P2pFileTransfer.withRpc(rpc, receiveDir: () async => recvDir.path)
            .receiveFile(remotePath: '/pc/huge.bin', onProgress: (_) {}),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'too-large')),
      );
      expect(rpc.ops.where((String o) => o == 'getChunk'), isEmpty);
    });

    test('上传侧：本地文件超过上限在发帧前就拒绝', () async {
      // 不必真写 256 MiB：用一个临时稀疏文件把长度凑够（Windows 上 setLength 可用），
      // 若平台不支持则跳过该断言（用真实写入 1 字节 + 伪造长度不可行，故此处只验证边界实现）。
      final _FakeRpc rpc = _FakeRpc();
      final Directory d = Directory.systemTemp.createTempSync('p2p_big');
      final File big = File('${d.path}/big.bin');
      final RandomAccessFile raf = big.openSync(mode: FileMode.write);
      try {
        await raf.setPosition(kP2pFileMaxBytes + 1);
        await raf.writeByte(0);
      } finally {
        await raf.close();
      }
      // setPosition 之后写 1 字节 = 长度 kP2pFileMaxBytes + 2（相差 1 字节不影响判据）。
      expect(big.lengthSync(), greaterThan(kP2pFileMaxBytes));
      await expectLater(
        P2pFileTransfer.withRpc(rpc).sendFile(
          path: big.path,
          name: 'big.bin',
          onProgress: (_) {},
        ),
        throwsA(isA<P2pFileException>()
            .having((P2pFileException e) => e.code, 'code', 'too-large')),
      );
      expect(rpc.ops, isEmpty, reason: '超限不该发任何帧');
    });
  });

  group('辅助函数', () {
    test('p2pReceiveName 取最后一段，空路径回落 dsh-file', () {
      expect(p2pReceiveName('/a/b/c.txt'), 'c.txt');
      expect(p2pReceiveName('C:\\x\\y.zip'), 'y.zip');
      expect(p2pReceiveName('   '), 'dsh-file');
    });

    test('进度在总数为 0 时没有分数（UI 画不确定进度）', () {
      expect(const P2pTransferProgress(bytes: 10).fraction, isNull);
      expect(const P2pTransferProgress(bytes: 10, total: 20).fraction, 0.5);
    });

    test('newTransferId 每次不同，且不含 transport 的 int 外层 id', () {
      final String a = P2pFileTransfer.newTransferId();
      final String b = P2pFileTransfer.newTransferId();
      expect(a, isNot(b));
      expect(a.contains('-'), isTrue);
    });
  });
}