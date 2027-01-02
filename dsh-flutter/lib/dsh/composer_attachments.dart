import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/theme.dart';

// =============================================================================
// 一、待发送附件的数据模型
// 原版 dsh-client-ui-conversation `contract/slots.ts` 的 ComposerAttachment /
// 上传快照两支（渲染在 dsh-client-ui-attachment 里）。
// =============================================================================

/// 待发送附件的一支：图片或普通文件。
enum ComposerAttachmentKind { image, file }

/// 上传状态（原版 upload.status 的三档，见
/// `dsh-client-ui-attachment/src/client/ComposerAttachments.tsx:75-77` 的三分支）。
enum ComposerUploadStatus { uploading, ready, error }

/// 一份待发送附件。
/// 字段按 `ComposerAttachments.tsx:69-95` 的用法反推：
///   * id：稳定身份（React key 与移除回调都用它）；
///   * kind：image | file，决定画缩略图还是文件卡；
///   * file.name / file.size：文件卡两行正文的来源（FileCard.tsx:33,38）；
///   * previewUrl：图片缩略图的 src（ComposerAttachments.tsx:105,119,132）。
class ComposerAttachment {
  const ComposerAttachment({
    required this.id,
    required this.kind,
    required this.name,
    required this.bytes,
    this.path,
    this.previewBytes,
    this.mediaType = '',
  });

  final String id;
  final ComposerAttachmentKind kind;

  /// 显示名（原版 attachment.file.name；空名回落到 file.label / image.pending）。
  final String name;

  /// 字节长度（文件卡第二行的尺寸来源）。
  final int bytes;

  /// 选中的本地绝对路径（Android 上挑选器给的就是一个真实文件）。
  final String? path;

  /// 图片原始字节（缩略图绘制用）。
  final List<int>? previewBytes;

  /// 声明的 MIME 类型（原版 attachment.file.type，apply.ts:522 的
    /// isImageMediaType(file.type) 判的就是它）。
  final String mediaType;

  bool get isImage => kind == ComposerAttachmentKind.image;
}

/// 一份附件的上传进度（原版 uploads[id]，ComposerAttachments.tsx:70,90）。
class ComposerUpload {
  const ComposerUpload({
    required this.status,
    this.loaded = 0,
    this.total,
    this.reason,
  });

  final ComposerUploadStatus status;
  final int loaded;

  /// 总字节；未知（流式上传）时 null —— 原版此时进度条不写 width，改播无限动画
  /// （FileCard.module.css:153-169 的 .progressBar 默认 animation，:162-164 的
  /// [style] 才关掉动画）。
  final int? total;

  /// 服务端拒绝的原因码（原版 upload.reason，ComposerAttachments.tsx:92-93）。
  final String? reason;

  /// 进度比例（0..1）；total 缺失或 <=0 时 null。
  double? get progress {
    final t = total;
    if (t == null || t <= 0) return null;
    return (loaded / t).clamp(0.0, 1.0);
  }
}

// =============================================================================
// 二、文案取值（逐条照 conversation 命名空间字典 locales.ts:34-69）
// =============================================================================

/// 附件轨与文件卡的全部文案。原版由 labels.ts:58-78 从 conversation
/// 命名空间组装，键名与中文逐条照抄。
class AttachmentLabels {
  const AttachmentLabels._();

  /// attachment.pending：附件轨的组名（AttachmentRail.module.css 的 role=group）。
  static const String pending = '待发送附件';

  /// attachment.scrollLeft / attachment.scrollRight：两侧翻页箭头的无障碍名。
  static const String scrollLeft = '向左滚动附件';
  static const String scrollRight = '向右滚动附件';

  /// file.pending：文件卡正文的无障碍名（FileCard.tsx:58 的 aria-label）。
  static const String filePending = '待发送文件';

  /// file.remove：移除文件 {name}（labels.ts:61）。
  static String fileRemove(String name) => '移除文件 $name';

  /// file.uploading：上传中的状态行。
  static const String fileUploading = '上传中…';

  /// file.uploadFailed：失败态的状态行（也是图片缩略图的悬停说明）。
  static const String fileUploadFailed = '上传失败，点击重试';

  /// file.retry：重试上传 {name}（FileCard.tsx:52 的重试按钮名）。
  static String fileRetry(String name) => '重试上传 $name';

  /// file.label：文件名为空时的回落名（ComposerAttachments.tsx:73）。
  static const String fileLabel = '文件';

  /// image.pending：图片名为空时的回落名（ComposerAttachments.tsx:91）。
  static const String imagePending = '待发送图片';

  /// image.openOriginal：缩略图的 title（ComposerAttachments.tsx:128）。
  static const String imageOpenOriginal = '查看原图';

  /// image.remove：移除图片 {name}（ComposerAttachments.tsx:148）。
  static String imageRemove(String name) => '移除图片 $name';

  /// image.original：灯箱图片的 alt（ComposerAttachments.tsx:162）。
  static const String imageOriginal = '原图';

  /// image.unsupportedType（locales.ts:53）：续写子智能体混入非图片时的拒绝文案。
  static const String imageUnsupportedType = '仅支持 PNG、JPG、WebP、GIF 格式的图片';
}

/// 文件卡的状态行文案（原版 FileCard.tsx:34-38 的三分支 + :38 的
/// [extension, fileSizeText(bytes)].filter(p => p !== '').join(' ')。
///   * uploading -> 上传中…
///   * error     -> 上传失败，点击重试
///   * ready     -> 扩展名(大写, 最多 8 字符) 尺寸；扩展名为空时只留尺寸
String fileCardMeta({
  required ComposerUploadStatus status,
  required String name,
  required int bytes,
}) {
  if (status == ComposerUploadStatus.uploading) {
    return AttachmentLabels.fileUploading;
  }
  if (status == ComposerUploadStatus.error) {
    return AttachmentLabels.fileUploadFailed;
  }
  // FileCard.tsx:33：fileExtension(name).toUpperCase().slice(0, 8)。
  final ext = fileExtension(name).toUpperCase();
  final short = ext.length > 8 ? ext.substring(0, 8) : ext;
  final parts = <String>[short, fileSizeText(bytes)];
  return parts.where((p) => p.isNotEmpty).join(' ');
}

/// 文件扩展名（原版 primitives 的 fileExtension）。
/// 原版实现拿不到行号（@deepseek-ai/dsh-client-ui-primitives 在本机只有产物、没有 src）。
/// 依据是唯一调用点 FileCard.tsx:33 的用法：取最后一段扩展名并转大写。
/// 实现取最后一个点之后的部分；没有点、点是首字符（隐藏文件）、点是末字符时为空串。
String fileExtension(String name) {
  final slash = math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
  final leaf = name.substring(slash + 1);
  final dot = leaf.lastIndexOf('.');
  if (dot <= 0 || dot == leaf.length - 1) return '';
  return leaf.substring(dot + 1);
}

/// 文件尺寸文案（原版 primitives 的 fileSizeText）。
/// 原版实现拿不到行号（同上）。依据是 FileCard.tsx:38 的唯一用法：与扩展名用
/// 空格拼成「EXT 12KB」这种形态。按 1024 进制，1 位小数并去掉末尾 .0；
/// 小于 1KB 给整数字节。
String fileSizeText(int bytes) {
  if (bytes < 0) return '';
  if (bytes < 1024) return '${bytes}B';
  const units = <String>['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  // 先按「本单位的显示精度」四舍五入，再判断是否已够 1024：
  // 否则 1023.999KB 会先被显示成 "1024" 却仍挂着 KB（审核 #82）。
  //   * >= 100 只留整数位（保留一位小数会把 1024.0 写成 1024.0KB 占宽）；
  //   * 其余保留一位小数，进位判断也按这一位的值来做。
  bool roundToUnit = value >= 100;
  var rounded = roundToUnit
      ? value.roundToDouble()
      : double.parse(value.toStringAsFixed(1));
  while (rounded >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
    roundToUnit = value >= 100;
    rounded = roundToUnit
        ? value.roundToDouble()
        : double.parse(value.toStringAsFixed(1));
  }
  final fixed = roundToUnit
      ? rounded.toStringAsFixed(0)
      : rounded.toStringAsFixed(1);
  final trimmed = fixed.endsWith('.0')
      ? fixed.substring(0, fixed.length - 2)
      : fixed;
  return '$trimmed${units[unit]}';
}

// =============================================================================
// 三、图片准入预检（原版 InputBar.tsx:247-275 的 intakeFiles + imageLimits 段）
// =============================================================================

/// 部署级图片准入上限。取值逐条等于内核
/// dsh-core-cpp/src/attachment/include/dsh/attachment/attachment.h:56-66
/// （那份注释自己写着「逐条等于原版 index.ts:33-58 的 DEFAULT_*」）。
class ImageLimits {
  const ImageLimits({
    this.mediaTypes = defaultMediaTypes,
    this.maxImagesPerMessage = 20,
    this.maxImageBytes = 50 * 1024 * 1024,
    this.maxMessageImageBytes = 200 * 1024 * 1024,
  });

  /// 四种栅格格式（内核 attachment.h:67-69 的 IsAcceptedImageMediaType）。
  static const List<String> defaultMediaTypes = <String>[
    'image/png',
    'image/jpeg',
    'image/webp',
    'image/gif',
  ];

  final List<String> mediaTypes;
  final int maxImagesPerMessage;
  final int maxImageBytes;
  final int maxMessageImageBytes;
}

/// 一张待加图片的最小事实（预检只需要这两项）。
class PendingImageFile {
  const PendingImageFile({
    required this.name,
    required this.bytes,
    required this.mediaType,
  });

  final String name;
  final int bytes;
  final String mediaType;
}

/// 图片预检：null = 整批放行，非空 = 一句直接上屏的拒绝文案。
/// 分支顺序逐条照 InputBar.tsx:250-271：
///   1. 续写子智能体混入文件/目录 -> image.unsupportedType（:253-255）；
///   2. 张数：已有图片 + 本批 > 上限 -> image.tooMany（:260-262）；
///   3. 单张字节 > 上限 -> image.fileTooLarge（:263-265）；
///   4. 已有 + 本批总字节 > 上限 -> image.totalTooLarge（:266-270）。
/// 注意 :258：只有 mediaTypes 里认得的那几张图参与计数与称重，
/// 认不得的类型不在这里拦（它会在上传时被内核的格式核对拒掉）。
String? imageIntakeRejection({
  required List<PendingImageFile> picked,
  required List<ComposerAttachment> attached,
  required ImageLimits limits,
  bool continuableSubagent = false,
  bool mixedGenericFile = false,
}) {
  if (continuableSubagent && mixedGenericFile) {
    return AttachmentLabels.imageUnsupportedType;
  }
  final images =
      picked.where((f) => limits.mediaTypes.contains(f.mediaType)).toList();
  final imageAttachments = attached.where((a) => a.isImage).toList();
  if (imageAttachments.length + images.length > limits.maxImagesPerMessage) {
    return '一条消息最多添加 ${limits.maxImagesPerMessage} 张图片';
  }
  if (images.any((f) => f.bytes > limits.maxImageBytes)) {
    return '单张图片不能超过 ${fileSizeText(limits.maxImageBytes)}';
  }
  final total = imageAttachments.fold<int>(0, (sum, a) => sum + a.bytes) +
      images.fold<int>(0, (sum, f) => sum + f.bytes);
  if (total > limits.maxMessageImageBytes) {
    return
        '图片总大小超过 ${fileSizeText(limits.maxMessageImageBytes)}，请移除部分图片';
  }
  return null;
}

// =============================================================================
// 四、待发附件栏 / 附件轨 / 文件卡 的渲染
// 几何逐条照 ComposerAttachments.module.css 与 FileCard.module.css /
// AttachmentRail.module.css
// =============================================================================

/// 轨道分页步长：原版 AttachmentRail.tsx:134 的 Math.max(clientWidth - 64, 200)。
double attachRailPageStep(double viewportWidth) =>
    math.max(viewportWidth - 64, 200);

/// 轨道两侧箭头是否可见（原版 AttachmentRail.tsx:71-74：左右各留 1px 余量）。
({bool left, bool right}) attachRailEdges({
  required double scrollLeft,
  required double scrollWidth,
  required double clientWidth,
}) {
  final left = scrollLeft > 1;
  final right = scrollLeft < scrollWidth - clientWidth - 1;
  return (left: left, right: right);
}

/// 待发送附件栏（原版 ComposerAttachments.tsx:62-63 的 rail 容器 +
/// AttachmentRail.tsx:136-170 的箭头与滚动条）。
/// 挂载条件照原版 :62：railItems.length > 0 才画，空表整块不出现。
class ComposerAttachmentsRail extends StatefulWidget {
  const ComposerAttachmentsRail({
    super.key,
    required this.attachments,
    required this.remove,
    this.uploads = const <String, ComposerUpload>{},
    this.retry,
    this.openImage,
  });

  final List<ComposerAttachment> attachments;
  final void Function(String id) remove;
  final Map<String, ComposerUpload> uploads;
  final void Function(String id)? retry;
  final void Function(ComposerAttachment attachment)? openImage;

  @override
  State<ComposerAttachmentsRail> createState() =>
      _ComposerAttachmentsRailState();
}

class _ComposerAttachmentsRailState extends State<ComposerAttachmentsRail> {
  final ScrollController _scroll = ScrollController();
  int _lastCount = -1;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() => setState(() {});

  ({bool left, bool right}) get _edges {
    if (!_scroll.hasClients) return (left: false, right: false);
    final p = _scroll.position;
    return attachRailEdges(
      scrollLeft: p.pixels,
      scrollWidth: p.maxScrollExtent + p.viewportDimension,
      clientWidth: p.viewportDimension,
    );
  }

  void _page(int direction) {
    if (!_scroll.hasClients) return;
    final step = attachRailPageStep(_scroll.position.viewportDimension);
    final target = (_scroll.position.pixels + direction * step)
        .clamp(0.0, _scroll.position.maxScrollExtent);
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  /// 新加一张附件时滚到轨道末尾（原版 AttachmentRail.tsx:76-85：只在「条目数变多」
  /// 时 reveal，首次挂载落在已有草稿上时停在起点）。
  void _revealOnGrowth() {
    final grew = _lastCount >= 0 && widget.attachments.length > _lastCount;
    _lastCount = widget.attachments.length;
    if (!grew) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    _revealOnGrowth();
    if (widget.attachments.isEmpty) return const SizedBox.shrink();
    final pal = DshPalette.of(context);
    final edges = _edges;
    return Padding(
      // .rail（ComposerAttachments.module.css:1-7）：padding 2px 10px 0、
      // margin-bottom -6px（缩略图比其它行更贴近正文，回拉 6）。
      padding: const EdgeInsets.fromLTRB(10, 2, 10, 0),
      child: Transform.translate(
        offset: const Offset(0, -6),
        child: SizedBox(
          // .item { height: 64px }（AttachmentRail.module.css:25-28）。
          height: 64,
          child: Stack(
            children: <Widget>[
              ListView.separated(
                controller: _scroll,
                scrollDirection: Axis.horizontal,
                // .rail { gap: 10px }（AttachmentRail.module.css:6-9）。
                separatorBuilder: (BuildContext context, int i) =>
                    const SizedBox(width: 10),
                itemCount: widget.attachments.length,
                itemBuilder: (BuildContext context, int i) {
                  final a = widget.attachments[i];
                  final upload = widget.uploads[a.id];
                  if (a.isImage) {
                    return SizedBox(
                      width: 64,
                      height: 64,
                      child: _AttachmentThumbnail(
                        attachment: a,
                        upload: upload,
                        pal: pal,
                        onOpen: widget.openImage,
                        onRemove: widget.remove,
                        onRetry: widget.retry,
                      ),
                    );
                  }
                  return SizedBox(
                    // .card { width: 240px }（FileCard.module.css:1-14）。
                    width: 240,
                    height: 64,
                    child: _FileCard(
                      attachment: a,
                      upload: upload,
                      pal: pal,
                      onRetry: widget.retry,
                      onRemove: widget.remove,
                    ),
                  );
                },
              ),
              if (edges.left)
                _RailArrow(
                  left: true,
                  label: AttachmentLabels.scrollLeft,
                  pal: pal,
                  onTap: () => _page(-1),
                ),
              if (edges.right)
                _RailArrow(
                  left: false,
                  label: AttachmentLabels.scrollRight,
                  pal: pal,
                  onTap: () => _page(1),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
/// 文件卡（原版 `FileCard.tsx:40-79` + `FileCard.module.css`）。
/// 几何照 CSS：width 240、height 64、padding 0 12、圆角 --dsw-radius-lg、
/// 图标槽 28x28、名字 14/22 wt500、状态行 12/15、移除键 18x18 贴 top:6 right:6、
/// 进度条 left/right:12 bottom:5 height:2 radius:1。
class _FileCard extends StatelessWidget {
  const _FileCard({
    required this.attachment,
    required this.upload,
    required this.pal,
    required this.onRemove,
    this.onRetry,
  });

  final ComposerAttachment attachment;
  final ComposerUpload? upload;
  final DshPalette pal;
  final void Function(String id) onRemove;
  final void Function(String id)? onRetry;

  /// 原版 `ComposerAttachments.tsx:75-77` 的三分支：无上传记录也按「上传中」画
  /// （文件一选进来就先上传，没有 ready 记录之前它确实在上传）。
  ComposerUploadStatus get _status {
    final u = upload;
    if (u == null || u.status == ComposerUploadStatus.uploading) {
      return ComposerUploadStatus.uploading;
    }
    return u.status;
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final failed = status == ComposerUploadStatus.error;
    final display = attachment.name.isEmpty
        ? AttachmentLabels.fileLabel
        : attachment.name;
    final meta = fileCardMeta(
      status: status,
      name: leafName(attachment.name),
      bytes: attachment.bytes,
    );
    final nameStyle = TextStyle(
      fontSize: 14,
      height: 22 / 14,
      fontWeight: FontWeight.w500,
      color: pal.labelPrimary,
    );
    final metaStyle = TextStyle(
      fontSize: 12,
      height: 15 / 12,
      color: failed ? DshColors.error : pal.labelTertiary,
    );
    return Container(
      key: ValueKey<String>('file-card-${attachment.id}'),
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(
          color: failed ? DshColors.error : pal.borderL2,
          width: 0.5,
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Stack(
        children: <Widget>[
          Row(
            children: <Widget>[
              SizedBox(
                width: 28,
                height: 28,
                child: Center(
                  child: status == ComposerUploadStatus.uploading
                      ? _Spinner(color: pal.labelSecondary)
                      : DshIcon(
                          path: DshIcons.newChat,
                          viewBox: DshIcons.newChatVb,
                          size: 16,
                          color: pal.labelSecondary,
                        ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Text(
                      display,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: nameStyle,
                    ),
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: metaStyle,
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (status == ComposerUploadStatus.uploading)
            Positioned(
              left: 12,
              right: 12,
              bottom: 5,
              child: _ProgressBar(
                progress: upload?.progress,
                track: uploadTrackColor(pal),
                bar: pal.businessPrimary,
                height: 2,
                radius: 1,
              ),
            ),
          Positioned(
            top: 6,
            right: 6,
            child: _RemoveBadge(
              label: AttachmentLabels.fileRemove(display),
              pal: pal,
              // 失败态的移除键用错误底色（FileCard.module.css:136-140 的 .removeFailed）。
              failed: failed,
              onTap: () => onRemove(attachment.id),
            ),
          ),
        ],
      ),
    );
  }
}

/// 文件叶名（原版拿到的是 `File.name`，本来就只有叶名）。
String leafName(String name) {
  final slash = math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
  return slash < 0 ? name : name.substring(slash + 1);
}

/// 上传进度槽底色（--dsw-specific-file-upload-track）。
/// theme.dart 的 DshPalette 没有收这个 token，按 design-platform.css 的浅色值
/// rgba(38,49,72,0.07) 取值；暗色取同一档的白色叠加。
Color uploadTrackColor(DshPalette pal) =>
    pal.dark ? const Color(0x1FFFFFFF) : const Color(0x12263148);

/// 图片缩略图（原版 `ComposerAttachments.tsx:95-154`：
/// 失败变重试键、上传中叠进度条、右上角移除键）。
class _AttachmentThumbnail extends StatelessWidget {
  const _AttachmentThumbnail({
    required this.attachment,
    required this.upload,
    required this.pal,
    required this.onRemove,
    this.onOpen,
    this.onRetry,
  });

  final ComposerAttachment attachment;
  final ComposerUpload? upload;
  final DshPalette pal;
  final void Function(String id) onRemove;
  final void Function(ComposerAttachment attachment)? onOpen;
  final void Function(String id)? onRetry;

  @override
  Widget build(BuildContext context) {
    final u = upload;
    final name = attachment.name.isEmpty
        ? AttachmentLabels.imagePending
        : attachment.name;
    final failed = u?.status == ComposerUploadStatus.error;
    final uploading = u?.status == ComposerUploadStatus.uploading;
    return Container(
      key: ValueKey<String>('image-item-${attachment.id}'),
      decoration: BoxDecoration(
        color: pal.interactiveHover,
        borderRadius: BorderRadius.circular(DshRadius.xl),
        border: Border.all(
          color: failed ? DshColors.error : pal.borderL2,
          width: 0.5,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          GestureDetector(
            onTap: () {
              if (failed) {
                onRetry?.call(attachment.id);
                return;
              }
              onOpen?.call(attachment);
            },
            child: Opacity(
              // .thumbnailFailed img { opacity: .4 }（ComposerAttachments.module.css:38-40）。
              opacity: failed ? 0.4 : 1,
              child: thumbnailImage(attachment.previewBytes, pal),
            ),
          ),
          if (failed)
            IgnorePointer(
              child: Center(
                child: const Icon(
                  Icons.error_outline,
                  size: 16,
                  color: DshColors.error,
                ),
              ),
            ),
          if (uploading)
            Positioned(
              left: 8,
              right: 8,
              bottom: 6,
              child: _ProgressBar(
                progress: upload?.progress,
                track: uploadTrackColor(pal),
                bar: pal.businessPrimary,
                height: 2,
                radius: 1,
              ),
            ),
          Positioned(
            top: 4,
            right: 4,
            child: _RemoveBadge(
              label: AttachmentLabels.imageRemove(name),
              pal: pal,
              failed: false,
              onTap: () => onRemove(attachment.id),
            ),
          ),
        ],
      ),
    );
  }
}

/// 缩略图内容：能解码就画图，读不到字节就画中性占位（不造图）。
Widget thumbnailImage(List<int>? bytes, DshPalette pal) {
  final data = bytes;
  if (data == null || data.isEmpty) {
    return Container(color: pal.interactiveHover);
  }
  return Image.memory(
    asBytes(data),
    fit: BoxFit.cover,
    errorBuilder: (BuildContext _, Object _, StackTrace? _) =>
        Container(color: pal.interactiveHover),
  );
}

/// 把字节包装成 Uint8List（Image.memory 只收它）。
Uint8List asBytes(List<int> data) =>
    data is Uint8List ? data : Uint8List.fromList(data);

/// 进度条（原版 .progressTrack + .progressBar）。
/// 有确定进度时画定宽条；没有（流式上传不知道总长）时画 35% 宽的静止条
/// （FileCard.module.css:155 的 width:35%，:166-169 的位移动画在手机上简化为静止）。
class _ProgressBar extends StatelessWidget {
  const _ProgressBar({
    required this.progress,
    required this.track,
    required this.bar,
    required this.height,
    required this.radius,
  });

  final double? progress;
  final Color track;
  final Color bar;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        height: height,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints c) {
            final p = progress ?? 0.35;
            return Stack(
              children: <Widget>[
                Positioned.fill(child: ColoredBox(color: track)),
                SizedBox(
                  width: c.maxWidth * p,
                  height: height,
                  child: ColoredBox(color: bar),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 移除键（原版 .remove：18x18 圆、对比色底、触屏恒显）。
/// 触屏分支严格按 ComposerAttachments.module.css:114-118 与
/// FileCard.module.css:171-175 的 @media (hover: none), (pointer: coarse)：
/// 那里把 opacity 直接改成 1，手机没有悬停，所以这里不做「悬停才出现」。
class _RemoveBadge extends StatelessWidget {
  const _RemoveBadge({
    required this.label,
    required this.pal,
    required this.failed,
    required this.onTap,
  });

  final String label;
  final DshPalette pal;
  final bool failed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 18,
          height: 18,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: failed ? DshColors.error : pal.labelPrimary,
          ),
          child: Center(
            child: DshIcon(
              path: DshIcons.close,
              viewBox: DshIcons.closeVb,
              size: 12,
              // 原版 color: --dsw-alias-label-primary-inverted（暗色 nb800）。
              color: pal.labelPrimaryInverted,
              strokeWidth: 1.6,
            ),
          ),
        ),
      ),
    );
  }
}

/// 轨道两侧的翻页箭头（原版 .arrow：24x24、圆、垂直居中、距边 4px）。
class _RailArrow extends StatelessWidget {
  const _RailArrow({
    required this.left,
    required this.label,
    required this.pal,
    required this.onTap,
  });

  final bool left;
  final String label;
  final DshPalette pal;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: left ? 4 : null,
      right: left ? null : 4,
      top: 0,
      bottom: 0,
      child: Center(
        child: Semantics(
          button: true,
          label: label,
          child: GestureDetector(
            onTap: onTap,
            child: Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: pal.inputMajor,
                border: Border.all(color: pal.borderL2, width: 0.5),
              ),
              child: Center(
                child: Icon(
                  left ? Icons.chevron_left : Icons.chevron_right,
                  size: 16,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 文件卡的旋转图标（原版 .spinner：20x20、stroke 2、0.8s 匀速转）。
class _Spinner extends StatefulWidget {
  const _Spinner({required this.color});

  final Color color;

  @override
  State<_Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<_Spinner> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    // @keyframes file-card-spin + 0.8s linear infinite。
    duration: const Duration(milliseconds: 800),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: _c,
      child: CustomPaint(
        size: const Size(20, 20),
        painter: _SpinnerPainter(color: widget.color),
      ),
    );
  }
}

class _SpinnerPainter extends CustomPainter {
  const _SpinnerPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    final rect = Offset.zero & size;
    canvas.drawArc(rect.deflate(1), -math.pi / 2, math.pi * 1.5, false, paint);
  }

  @override
  bool shouldRepaint(_SpinnerPainter old) => old.color != color;
}

// =============================================================================
// 五、附件入口（原版 InputBar.tsx:520-527 的隐藏 file input +
//     view-binding.ts:109-118 的 installDraftFilePicker）
// =============================================================================

/// 一次「选文件」请求：是否多选、限制哪些类型、谁发起。
/// 原版对应隐藏的 input（InputBar.tsx:520-527：multiple 恒开、
/// disabled={!canAcceptDrop || subagent !== null}、onChange={onPickFiles}；
/// :279-285 拿到文件后立刻重置 value，以便再次选同一份文件还能触发 change）。
class ComposerFilePickRequest {
  const ComposerFilePickRequest({
    this.multiple = true,
    this.mediaTypes = const <String>[],
    this.source = ComposerFilePickSource.commandMenu,
  });

  final bool multiple;

  /// 空表 = 不限制类型（原版 input 没有 accept 属性，文件动作也是通吃）。
  final List<String> mediaTypes;

  final ComposerFilePickSource source;
}

/// 入口来源：命令面板的「文件」动作，或程序化入口。
enum ComposerFilePickSource { commandMenu, programmatic }

/// 「文件」命令项（原版 apply.ts:306-315 的 commandUi.register）。
///   * name: 'file'、label: t('input.file') = 文件、图标 paperclip；
///   * available: session => inputHub.canPickFiles(session.sessionId)
///     —— 即 facade.ts:652-654 的 filePicker?.available() === true；
///   * ui: { kind: 'action', run } —— 单击即开文件对话框，不往输入框写任何字符。
/// 本内核 commands/list 是六条内建命令（dsh-core-cpp/src/core/commands.cc:30-37），
/// 没有 file 这条；所以这个动作必须由客户端自己并进命令菜单，不能指望内核下发。
class ComposerFileCommand {
  const ComposerFileCommand({required this.available, required this.run});

  static const String name = 'file';
  static const String label = '文件';

  /// 当前输入卡是否接受文件（对应原版 canPickFiles）。
  final bool Function() available;

  /// 开文件对话框并把选中的文件交给准入预检。
  final void Function() run;
}
