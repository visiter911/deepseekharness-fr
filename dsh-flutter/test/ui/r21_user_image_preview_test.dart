/// 用户发送图片的预览回归：气泡里的缩略图要能显示，点一下要能打开原图。
///
/// 旧缺陷：loadAttachment 只回传 {attachmentId}，内核 ImageRefFromJson 要完整
/// 引用（attachmentId/mediaType/bytes/width/height）→ session/attachment 恒失败，
/// 缩略图永远停在占位图标；同时缩略图外面没有点击处理，原图 lightbox 也打不开。
library;

import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/attachment_picker.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/composer_attachments.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:dsh_flutter/ui/composer_attachment_draft.dart';
import 'package:dsh_flutter/ui/image_preview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 1x1 透明 PNG。
final List<int> _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

Map<String, dynamic> _imageRef(String id) => <String, dynamic>{
  'attachmentId': id,
  'mediaType': 'image/png',
  'bytes': _png.length,
  'width': 1,
  'height': 1,
  'name': 'photo.png',
};

/// 只安排 session/attachment 与 fileUploads/uploadImage 的假客户端，
/// 走 DshClient 真实的请求构造（不覆写 loadAttachment/upload 方法）。
class _ImageClient extends DshClient {
  _ImageClient(this.imageRef) : super(baseUrl: 'http://127.0.0.1:1') {
    setRpcTransportForTest(_handle);
  }

  final Map<String, dynamic> imageRef;
  final List<Map<String, dynamic>> attachmentRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> uploadRequests = <Map<String, dynamic>>[];

  @override
  String? get sessionId => 's-r21';

  Future<Map<String, dynamic>> _handle(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    if (endpoint == 'session/attachment') {
      final Map<String, dynamic> request = Map<String, dynamic>.from(
        args['request'] as Map,
      );
      final Map<String, dynamic> attachment = Map<String, dynamic>.from(
        request['attachment'] as Map,
      );
      attachmentRequests.add(attachment);
      return <String, dynamic>{
        'attachment': attachment,
        'data': base64Encode(_png),
      };
    }
    if (endpoint == 'fileUploads/uploadImage') {
      uploadRequests.add(Map<String, dynamic>.from(args['request'] as Map));
      return <String, dynamic>{'image': imageRef};
    }
    throw StateError('未安排 $endpoint');
  }
}

Widget _host(ChatRow row, {DshClient? client}) => MaterialApp(
  theme: buildDshTheme(Brightness.light),
  home: Scaffold(
    body: SizedBox(
      width: 360,
      height: 400,
      child: ChatRowView(row: row, client: client),
    ),
  ),
);

void main() {
  testWidgets('完整引用取图后显示缩略图，点一下打开原图 lightbox', (WidgetTester tester) async {
    const String id =
        'sha256:1111111111111111111111111111111111111111111111111111111111111111';
    final Map<String, dynamic> ref = _imageRef(id);
    final _ImageClient client = _ImageClient(ref);
    addTearDown(client.dispose);
    final ChatRow row = ChatRow(
      id: 'u:r21-full',
      kind: ChatRowKind.user,
      text: '',
      turnId: 't1',
      userAttachments: <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'image',
          'image': <String, dynamic>{'attachment': ref},
        },
      ],
    );
    await tester.pumpWidget(_host(row, client: client));
    await tester.pumpAndSettle();

    expect(client.attachmentRequests, hasLength(1));
    final Map<String, dynamic> requested = client.attachmentRequests.single;
    expect(requested['attachmentId'], id);
    expect(requested['mediaType'], 'image/png');
    expect(requested['bytes'], _png.length);
    expect(requested['width'], 1);
    expect(requested['height'], 1);
    expect(
      find.byKey(const ValueKey<String>('user-attachment-thumb')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('user-attachment-open')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ImageLightbox), findsOneWidget);
    expect(client.attachmentRequests, hasLength(1), reason: '打开原图复用已取到的字节');

    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(ImageLightbox), findsNothing);
  });

  testWidgets('上传成功后本地字节已 seed：发送后立即显示、点开不请求内核', (WidgetTester tester) async {
    const String id =
        'sha256:2222222222222222222222222222222222222222222222222222222222222222';
    final Map<String, dynamic> ref = _imageRef(id);
    final _ImageClient client = _ImageClient(ref);
    addTearDown(client.dispose);
    final Directory dir = Directory.systemTemp.createTempSync('r21_imgpreview');
    addTearDown(() => dir.deleteSync(recursive: true));
    final File file = File('${dir.path}/photo.png')..writeAsBytesSync(_png);
    final PickedAttachment picked = PickedAttachment(
      path: file.path,
      name: 'photo.png',
      size: _png.length,
      mimeType: 'image/png',
    );
    final ComposerAttachmentDraft draft = ComposerAttachmentDraft(
      sessionId: 's-r21',
    );
    final PendingAttachment item = PendingAttachment(
      select: picked,
      kind: ComposerAttachmentKind.image,
    );
    draft.add(item);
    // uploadPending 会调用 File.readAsBytes()（真实 I/O）；testWidgets 默认的
    // fake async 不会推进它，必须放在 runAsync 里。
    await tester.runAsync(
      () => uploadPending(item, client: client, sessionId: 's-r21'),
    );
    expect(item.ready, isTrue);
    expect(item.preview, isNotNull);
    final AttachmentBlock? block = item.toBlock();
    expect(block, isNotNull);
    final ChatRow row = ChatRow(
      id: 'u:r21-seed',
      kind: ChatRowKind.user,
      text: '',
      turnId: 't1',
      userAttachments: <Map<String, dynamic>>[block!.toJson()],
    );

    await tester.pumpWidget(_host(row));
    await tester.pumpAndSettle();
    expect(client.attachmentRequests, isEmpty, reason: '刚上传的图片应命中本地 seed');
    expect(
      find.byKey(const ValueKey<String>('user-attachment-thumb')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('user-attachment-open')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ImageLightbox), findsOneWidget);
    expect(client.attachmentRequests, isEmpty);

    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(ImageLightbox), findsNothing);
  });
}
