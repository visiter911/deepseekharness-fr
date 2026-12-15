/// r3z：`+` 选图片/文件并发送 —— 选择器通道 + 上传 RPC + send 内容块的 mock 测试。
///
/// 契约来自 g3（原生选择器，MethodChannel `dsh/files`）与 w10（内核上传）：
///   * `pickImages()` / `pickFiles()` 无参数、多选，返回 `[{uri,name,size,mimeType,path}]`；
///   * `fileUploads/uploadFile` → `{'file': {attachmentId, name?, bytes}}`；
///   * `fileUploads/uploadImage` → `{'image': {attachmentId, mediaType, bytes, width, height, name?}}`；
///   * `session/prompt` 的 content 里图片/文件块为 `{type, attachment}`。
library;

import 'dart:io';

import 'package:dsh_flutter/dsh/attachment_picker.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';

/// 记录所有 RPC 的假客户端。
///
/// 走客户端的**测试 RPC 替身**（`setRpcTransportForTest`）而不是覆写 `rpc`：
/// 后者不是 virtual 覆盖点，盖住它会让 `_runCommand`/`send` 内部那条路径失效。
class _Client extends DshClient {
  _Client() : super(baseUrl: 'http://127.0.0.1:1') {
    setRpcTransportForTest(_handle);
  }

  final List<String> calls = <String>[];
  Map<String, dynamic>? lastPrompt;
  bool failUpload = false;

  /// `_sessionId` 是 private，测试里覆写 getter 让 send/upload 认为会话就绪。
  @override
  String? get sessionId => 's1';

  Future<Map<String, dynamic>> _handle(
      String endpoint, Map<String, dynamic> args) async {
    calls.add(endpoint);
    if (endpoint == 'fileUploads/uploadFile') {
      if (failUpload) throw StateError('磁盘写入失败');
      return <String, dynamic>{
        'file': <String, dynamic>{'attachmentId': 'f-1', 'bytes': 3},
      };
    }
    if (endpoint == 'fileUploads/uploadImage') {
      if (failUpload) throw StateError('格式不支持');
      final Map<String, dynamic> req = Map<String, dynamic>.from(args['request'] as Map);
      return <String, dynamic>{
        'image': <String, dynamic>{
          'attachmentId': 'i-1',
          'mediaType': req['mediaType'],
          'bytes': 3,
          'width': 2,
          'height': 2,
        },
      };
    }
    if (endpoint == 'session/prompt') {
      lastPrompt = Map<String, dynamic>.from(args['request'] as Map);
      return <String, dynamic>{'ok': true};
    }
    throw StateError('未安排 $endpoint');
  }
}

/// 临时文件（上传要读真实字节）。
File _tmpFile(String name, List<int> bytes) {
  final Directory dir = Directory.systemTemp.createTempSync('r3z_picker');
  final File f = File('${dir.path}/$name')..writeAsBytesSync(bytes);
  addTearDown(() => dir.deleteSync(recursive: true));
  return f;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('选择器通道（dsh/files）', () {
    const MethodChannel channel = MethodChannel('dsh/files');
    late List<MethodCall> log;

    setUp(() {
      log = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        log.add(call);
        if (call.method == 'pickImages') {
          return <Map<String, Object?>>[
            <String, Object?>{
              'uri': 'content://img/1',
              'name': 'photo.png',
              'size': 3,
              'mimeType': 'image/png',
              'path': '/cache/picked/photo.png',
            },
          ];
        }
        // pickFiles：取消（空列表）。
        return const <Object?>[];
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('pickImages 解析出本地 path / name / size / mimeType', () async {
      final PickOutcome result = await const AttachmentPicker().pickImages();
      expect(result.error, isNull);
      expect(result.items.single.name, 'photo.png');
      expect(result.items.single.path, '/cache/picked/photo.png');
      expect(result.items.single.mimeType, 'image/png');
      expect(log.single.method, 'pickImages');
    });

    test('pickFiles 返回空列表 = 用户取消（不算错误）', () async {
      final PickOutcome result = await const AttachmentPicker().pickFiles();
      expect(result.cancelled, isTrue);
      expect(result.error, isNull);
      expect(log.single.method, 'pickFiles');
    });

    test('PlatformException 的 code 翻成人话，不抛', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        throw PlatformException(code: 'picker_unavailable');
      });
      final PickOutcome result = await const AttachmentPicker().pickFiles();
      expect(result.error, '系统文件选择器不可用');
      expect(result.items, isEmpty);
    });
  });

  group('上传 + 发送', () {
    test('uploadFile 回执 → AttachmentBlock(file)', () async {
      final _Client client = _Client();
      final File f = _tmpFile('a.txt', <int>[1, 2, 3]);
      final PickedAttachment picked = PickedAttachment(
        path: f.path,
        name: 'a.txt',
        size: 3,
        mimeType: 'text/plain',
      );
      final UploadResult r = await client.uploadAttachmentFile(
        picked.name,
        await picked.readBytes(),
        sessionId: 's1',
      );
      expect(r.ok, isTrue);
      final AttachmentBlock? block = r.block(AttachmentBlockType.file);
      expect(block!.wireType, 'file');
      expect(block.attachment['attachmentId'], 'f-1');
    });

    test('uploadImage 回执 → AttachmentBlock(image)，保留宽高与类型', () async {
      final _Client client = _Client();
      final UploadResult r = await client.uploadAttachmentImage(
        'p.png',
        <int>[1, 2, 3],
        mediaType: 'image/png',
        sessionId: 's1',
      );
      expect(r.ok, isTrue);
      final Map<String, dynamic> ref = r.ref!;
      expect(ref['width'], 2);
      expect(ref['height'], 2);
      expect(r.block(AttachmentBlockType.image)!.wireType, 'image');
    });

    test('上传失败返回 error，不抛', () async {
      final _Client client = _Client()..failUpload = true;
      final UploadResult r = await client.uploadAttachmentImage(
        'p.png',
        <int>[1],
        mediaType: 'image/png',
        sessionId: 's1',
      );
      expect(r.ok, isFalse);
      expect(r.error, contains('格式不支持'));
    });

    test('send：纯文本请求与以前一致（只有一条 text 块）', () async {
      final _Client client = _Client();
      await client.send('你好', attachments: const <AttachmentBlock>[]);
      final List<Object?> content = client.lastPrompt!['content'] as List<Object?>;
      expect(content, hasLength(1));
      expect((content.single as Map)['type'], 'text');
      expect(client.calls.where((String c) => c == 'session/prompt'), hasLength(1));
    });

    test('send：文本 + 图片块 + 文件块', () async {
      final _Client client = _Client();
      const AttachmentBlock image = AttachmentBlock(
        type: AttachmentBlockType.image,
        attachment: <String, dynamic>{'attachmentId': 'i-1', 'mediaType': 'image/png' },
      );
      const AttachmentBlock file = AttachmentBlock(
        type: AttachmentBlockType.file,
        attachment: <String, dynamic>{'attachmentId': 'f-1'},
      );
      await client.send('看图', attachments: const <AttachmentBlock>[image, file]);
      final List<Object?> content = client.lastPrompt!['content'] as List<Object?>;
      expect(content, hasLength(3));
      expect((content[1] as Map)['type'], 'image');
      expect((content[2] as Map)['type'], 'file');
    });

    test('send：纯附件（正文为空）也发出，且没有 text 块', () async {
      final _Client client = _Client();
      const AttachmentBlock file = AttachmentBlock(
        type: AttachmentBlockType.file,
        attachment: <String, dynamic>{'attachmentId': 'f-1'},
      );
      final String? err = await client.send('', attachments: const <AttachmentBlock>[file]);
      expect(err, isNull);
      final List<Object?> content = client.lastPrompt!['content'] as List<Object?>;
      expect(content, hasLength(1));
      expect((content.single as Map)['type'], 'file');
    });

    test('send：正文与附件都空时不发（保持旧行为）', () async {
      final _Client client = _Client();
      await client.send('   ');
      expect(client.lastPrompt, isNull);
    });
  });
}