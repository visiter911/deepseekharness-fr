/// 待发送附件的会话态（r3z）：选中的文件、上传进度、上传结果。
///
/// 与原版的分工对齐：`dsh-client-ui-conversation` 的 composer 维护
/// `attachments + uploads`（`contract/slots.ts` 的 ComposerAttachment /
/// upload 快照），上传本身由 client 侧 `fileUploads/upload*` 做。
/// 这里把「选 → 传 → 发」三步的本地状态收在一个小对象里，页面只做接线。
library;

import 'dart:async';
import 'dart:typed_data';

import '../dsh/attachment_picker.dart';
import '../dsh/client.dart';
import '../dsh/composer_attachments.dart';
import 'chat_row.dart' show seedAttachmentThumb;

/// 一条待发送附件：选择结果 + 上传进度 + 上传回执。
class PendingAttachment {
  PendingAttachment({
    required this.select,
    required this.kind,
  }) : id = 'a${DateTime.now().microsecondsSinceEpoch}-${select.path.hashCode}',
       status = ComposerUploadStatus.uploading;

  /// 稳定身份（移除/重试都按它）。
  final String id;

  /// 选择器给的事实（path/name/size/mimeType）。
  final PickedAttachment select;

  final ComposerAttachmentKind kind;

  ComposerUploadStatus status;

  /// 上传失败的原因（null = 没失败）。
  String? error;

  /// 上传成功后的引用（file：`{attachmentId, name?, bytes}`；
  /// image：`{attachmentId, mediaType, bytes, width, height, name?}`）。
  Map<String, dynamic>? ref;

  /// 图片缩略图字节（选中后读一次，避免每帧读盘）。
  Uint8List? preview;

  bool get uploading => status == ComposerUploadStatus.uploading;

  bool get ready => status == ComposerUploadStatus.ready && ref != null;

  /// 展示名：选择器给了就用它，空名回落原版 label。
  String get displayName => select.name.isEmpty
      ? (kind == ComposerAttachmentKind.image
          ? AttachmentLabels.imagePending
          : AttachmentLabels.fileLabel)
      : select.name;

  /// 转成附件轨（`ComposerAttachmentsRail`）要的模型。
  ComposerAttachment toComposerAttachment() => ComposerAttachment(
        id: id,
        kind: kind,
        name: displayName,
        bytes: select.size,
        path: select.path,
        previewBytes: preview,
        mediaType: select.mimeType,
      );

  /// 转成上传进度。
  ComposerUpload toComposerUpload() => ComposerUpload(
        status: status,
        loaded: status == ComposerUploadStatus.ready ? select.size : 0,
        total: select.size > 0 ? select.size : null,
        reason: error,
      );

  /// 发给 `session/prompt` 的块（只在上传成功后可用）。
  AttachmentBlock? toBlock() {
    final Map<String, dynamic>? r = ref;
    if (r == null) return null;
    return AttachmentBlock(type: type, attachment: r);
  }

  AttachmentBlockType get type => kind == ComposerAttachmentKind.image
      ? AttachmentBlockType.image
      : AttachmentBlockType.file;
}

/// 会话内的附件草稿：选中列表 + 上传状态机 + 会话归属。
///
/// 会话切换时整份清空（原版草稿按会话隔离，`apply.ts:370-384`）：附件是
/// 内容草稿的一部分，绝不能串到另一个会话。
class ComposerAttachmentDraft {
  ComposerAttachmentDraft({required this.sessionId});

  /// 这份草稿属于哪个会话；切会话时页面会比对它并重建。
  final String sessionId;

  final List<PendingAttachment> _items = <PendingAttachment>[];

  List<PendingAttachment> get items => List<PendingAttachment>.unmodifiable(_items);

  bool get isEmpty => _items.isEmpty;

  bool get hasUploading => _items.any((PendingAttachment a) => a.uploading);

  bool get hasFailed =>
      _items.any((PendingAttachment a) => a.status == ComposerUploadStatus.error);

  /// 全部上传成功才算「可以发送」（发送前必须等齐，内核不收半成品）。
  bool get allReady => _items.every((PendingAttachment a) => a.ready);

  List<AttachmentBlock> get readyBlocks => <AttachmentBlock>[
    for (final PendingAttachment a in _items)
      if (a.toBlock() case final AttachmentBlock b) b,
  ];

  /// 附件轨的模型（按原版顺序）。
  List<ComposerAttachment> get railAttachments => <ComposerAttachment>[
    for (final PendingAttachment a in _items) a.toComposerAttachment(),
  ];

  Map<String, ComposerUpload> get uploads => <String, ComposerUpload>{
    for (final PendingAttachment a in _items) a.id: a.toComposerUpload(),
  };

  void add(PendingAttachment item) => _items.add(item);

  void remove(String id) => _items.removeWhere((PendingAttachment a) => a.id == id);

  PendingAttachment? byId(String id) {
    for (final PendingAttachment a in _items) {
      if (a.id == id) return a;
    }
    return null;
  }

  void clear() => _items.clear();
}

/// 把一次选择的结果转成待发送附件，并启动上传（图片走 uploadImage、其余走 uploadFile）。
///
/// 返回新加入的条目；上传结果写回 `status/ref`，成功后回调 [onUploaded]。
/// 失败**不抛**：条目的 `status=error` + `error` 文案就是界面状态。
Future<List<PendingAttachment>> intakePicked(
  List<PickedAttachment> picked, {
  required ComposerAttachmentKind kind,
  required ComposerAttachmentDraft draft,
  required DshClient client,
  required String sessionId,
  void Function()? onChanged,
}) async {
  final List<PendingAttachment> added = <PendingAttachment>[];
  for (final PickedAttachment p in picked) {
    final PendingAttachment item =
        PendingAttachment(select: p, kind: kind);
    draft.add(item);
    added.add(item);
  }
  onChanged?.call();
  for (final PendingAttachment item in added) {
    await uploadPending(
      item,
      client: client,
      sessionId: sessionId,
      onChanged: onChanged,
    );
  }
  return added;
}

/// 上传一条待发附件（也用于「重试」）。
Future<void> uploadPending(
  PendingAttachment item, {
  required DshClient client,
  required String sessionId,
  void Function()? onChanged,
}) async {
  item.status = ComposerUploadStatus.uploading;
  item.error = null;
  onChanged?.call();
  try {
    final List<int> bytes = await item.select.readBytes();
    if (item.kind == ComposerAttachmentKind.image) {
      item.preview ??= Uint8List.fromList(bytes);
    }
    final UploadResult result = item.kind == ComposerAttachmentKind.image
        ? await client.uploadAttachmentImage(
            item.select.name,
            bytes,
            mediaType: item.select.mimeType.isEmpty
                ? 'image/png'
                : item.select.mimeType,
            sessionId: sessionId,
          )
        : await client.uploadAttachmentFile(
            item.select.name,
            bytes,
            sessionId: sessionId,
          );
    if (result.ok) {
      item.ref = result.ref;
      item.status = ComposerUploadStatus.ready;
      // 上传时已经读过原图字节：登记给聊天行，发送后的缩略图/点开直接命中，
      // 不必等 session/attachment 再取一次（旧会话仍走完整引用取字节）。
      final Uint8List? preview = item.preview;
      if (item.kind == ComposerAttachmentKind.image && preview != null) {
        seedAttachmentThumb(result.attachmentId, preview);
      }
    } else {
      item.error = result.error;
      item.status = ComposerUploadStatus.error;
    }
  } catch (e) {
    item.error = '读取文件失败：$e';
    item.status = ComposerUploadStatus.error;
  }
  onChanged?.call();
  if (item.status == ComposerUploadStatus.error) {
    // 失败**不抛**：调用方按状态处理（重试或移除）。
    return;
  }
}