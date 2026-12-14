/// read_image 图片卡（画廊 + 尺寸行），逐字段照抄桌面版。
///
/// 原版链路：
///   1. toolview 注册 —— dsh-client-ui-tool/src/client/tool/toolviews/read-image-row.tsx:31-63
///      （key 'read_image'，声明子槽 tool.call.images）；
///   2. 卡模型 —— models/image-card-model.ts:194-223（齐备性校验 + 声明顺序），
///      :110-147（每张图的 image 块校验），:58（信封正则），:156-161（extraText）；
///   3. 渲染 —— components/ToolRow.tsx:361-390（画廊 + 全路径 + 每张图尺寸 + extraText）、
///      models/image-card-model.ts:14-26（ImageCardModel 三个字段的语义）；
///   4. 画廊本体 —— dsh-client-ui-attachment/src/MessageImage.tsx:163-190（变体选择）
///      与 :36-48（单图盒子），由附件呈现插件填入 tool.call.images 槽；
///   5. 文案 —— dsh-client-ui-conversation/src/client/locales.ts:330-331
///      （row.imageSize / row.imageSizeDownscaled）与 :48-52（image.*）。
///
/// 内核侧**没有** read_image 工具（G:\deepseekharness_promote\dsh-core-cpp 全树
/// grep read_image = 0），所以图片块的 attachment 引用永远到不了客户端。
/// 本文件按原版把「解析 + 卡模型 + 尺寸文案」全部写实；渲染侧在数据缺席时
/// 一字不差地退回原版声明的 fallback（信封文本），不伪造图片。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'image_preview.dart';

/// 原版允许的图片媒体类型（image-card-model.ts:65-67 的 IMAGE_MEDIA_TYPES）。
const Set<String> kReadImageMediaTypes = <String>{
  'image/png',
  'image/jpeg',
  'image/webp',
  'image/gif',
};

/// 原版信封正则（image-card-model.ts:58），逐字照抄。
///
/// 形状：path 标签、type 标签、content 标签三段，各段之间与首尾各一个换行，
/// 三段固定、首尾各一个换行、内容区任意（含换行）。
/// 原版的 [\s\S] 在 Dart 里等价写法就是该字符类本身（Dart Regexp 无 dotAll 差异）。
final RegExp kImageEnvelope = RegExp(
  r'^<path>[^\n]*<\/path>\n<type>image<\/type>\n<content>\n[\s\S]*\n<\/content>$',
);

/// 一张结果图（原版 ImageAttachmentRef，dsh-attachment/src/types.ts:18-21）里
/// 卡模型真正用到的字段。
@immutable
class ReadImageAttachment {
  const ReadImageAttachment({
    required this.attachmentId,
    required this.mediaType,
    required this.bytes,
    required this.width,
    required this.height,
    this.name,
    this.originalWidth,
    this.originalHeight,
  });

  /// 不透明的提供方自有 id（原版只校验「存在且非空」，不解析其形式）。
  final String attachmentId;
  final String mediaType;

  /// 字节数、宽、高：都必须是正整数（image-card-model.ts:124 的三元校验）。
  final int bytes;
  final int width;
  final int height;

  /// 可选展示名（image-card-model.ts:125）。
  final String? name;

  /// 存储层降采样过时记录的原始宽高（:129-135）；没降采样则为 null。
  final int? originalWidth;
  final int? originalHeight;

  /// 是否带原始尺寸对（原版 originalDimensions !== undefined）。
  bool get hasOriginalDimensions =>
      originalWidth != null && originalHeight != null;
}

/// 卡模型（原版 ImageCardModel，image-card-model.ts:14-26）。
///
///   1. path：解析后的路径，不缩写（行摘要已经显示短形式）；
///   2. images：结果按序返回的图片引用；
///   3. extraText：信封之外的文本块按序拼接；没有则 null。
@immutable
class ReadImageCardModel {
  const ReadImageCardModel({
    required this.path,
    required this.images,
    required this.extraText,
  });

  final String path;
  final List<ReadImageAttachment> images;
  final String? extraText;
}

/// 正整数判定（原版 positiveInteger，image-card-model.ts:53-55）。
bool _positiveInteger(Object? v) => v is int && v > 0;

/// meta 收窄（原版 imageMeta，image-card-model.ts:87-92）：
/// 只有非空字符串 path 才认，其余一律 null。
String? _imageMetaPath(Object? meta) {
  if (meta is! Map) return null;
  final path = meta['path'];
  if (path is! String || path.isEmpty) return null;
  return path;
}

/// 结果 content 里每个 image 块的引用收窄（image-card-model.ts:110-147）。
///
/// 任一块不合法即**整卡放弃**（返回 null），不渲染半张画廊。
/// 全程只校验，不解析 attachmentId 的表示（它是提供方自有的不透明值）。
List<ReadImageAttachment>? readImageReferences(Object? content) {
  if (content is! List) return null;
  final refs = <ReadImageAttachment>[];
  for (final part in content) {
    if (part is! Map) continue;
    if (part['type'] != 'image') continue;
    final attachment = part['attachment'];
    if (attachment is! Map) return null;
    final id = attachment['attachmentId'];
    if (id is! String || id.isEmpty) return null;
    final mediaType = attachment['mediaType'];
    if (mediaType is! String || !kReadImageMediaTypes.contains(mediaType)) {
      return null;
    }
    final bytes = attachment['bytes'];
    final width = attachment['width'];
    final height = attachment['height'];
    if (!_positiveInteger(bytes) ||
        !_positiveInteger(width) ||
        !_positiveInteger(height)) {
      return null;
    }
    final name = attachment['name'];
    if (name != null && name is! String) return null;
    int? ow;
    int? oh;
    final od = attachment['originalDimensions'];
    if (od != null) {
      if (od is! Map) return null;
      final w = od['width'];
      final h = od['height'];
      if (!_positiveInteger(w) || !_positiveInteger(h)) return null;
      ow = w as int;
      oh = h as int;
    }
    refs.add(
      ReadImageAttachment(
        attachmentId: id,
        mediaType: mediaType,
        bytes: bytes as int,
        width: width as int,
        height: height as int,
        name: name as String?,
        originalWidth: ow,
        originalHeight: oh,
      ),
    );
  }
  return refs.isEmpty ? null : refs;
}

/// 信封之外的文本块按序拼接（原版 extraTexts，image-card-model.ts:156-161）。
String? readImageExtraText(Object? content) {
  if (content is! List) return null;
  final parts = <String>[];
  for (final part in content) {
    if (part is! Map) continue;
    if (part['type'] != 'text') continue;
    final text = part['text'];
    if (text is! String) continue;
    if (kImageEnvelope.hasMatch(text)) continue;
    parts.add(text);
  }
  return parts.isEmpty ? null : parts.join('\n');
}

/// 内容是否只由本卡能渲染的块组成（原版 fullyRendered，image-card-model.ts:174-180）。
///
/// ContentBlock 是可合并扩展的联合，post-execute 钩子可能追加本卡不渲染的块；
/// 强行渲染会把它悄悄藏掉，所以任何非「合法 text / image 对象」都让整卡放弃。
bool readImageFullyRendered(Object? content) {
  if (content is! List) return false;
  for (final part in content) {
    if (part is! Map) return false;
    final type = part['type'];
    if (type == 'image') continue;
    if (type == 'text' && part['text'] is String) continue;
    return false;
  }
  return true;
}

/// content 里是否含信封文本块（原版 :217 的 some(...IMAGE_ENVELOPE.test)）。
bool hasImageEnvelope(Object? content) {
  if (content is! List) return false;
  for (final part in content) {
    if (part is! Map) continue;
    if (part['type'] != 'text') continue;
    final text = part['text'];
    if (text is String && kImageEnvelope.hasMatch(text)) return true;
  }
  return false;
}

/// 卡模型的推导（原版 imageCardModel，image-card-model.ts:194-223）。
///
/// 顺序逐条照抄（任何一步不满足都返回 null = 退回通用卡）：
///   1. 必须是已结算的非错误调用（:197）；
///   2. 工具名必须 read_image，参数 file_path 是非空字符串（:198-201）；
///   3. path = meta.path ?? （嵌套调用才用 file_path）；根调用 meta 缺失即放弃（:206-208）；
///   4. content 只含本卡能渲染的块（:211）；
///   5. content 里至少有 image 块且全部合法（:214-215）；
///   6. content 里必须含信封文本块（:217）；
///   7. extraText = 信封之外的文本（:221）。
///
/// [parentCallId] 对应原版 block.parentCallId（嵌套调用有值、根调用没有）。
ReadImageCardModel? readImageCardModel({
  required String toolName,
  required String argsJson,
  required bool isError,
  required bool settled,
  required Object? content,
  Object? meta,
  String? parentCallId,
}) {
  // 1. 只在结果侧出卡：运行中还没有结果内容（:195-197）。
  if (!settled || isError) return null;
  if (toolName != 'read_image') return null;

  // 2. 参数收窄（原版 parsedToolCall + file_path 校验，:198-201）。
  Object? args;
  try {
    args = jsonDecode(argsJson);
  } catch (_) {
    return null;
  }
  if (args is! Map) return null;
  final filePath = args['file_path'];
  if (filePath is! String || filePath.trim().isEmpty) return null;

  // 3. 路径：meta.path 优先；嵌套调用退回自填的 file_path；根调用 meta 不合法则放弃。
  final metaPath = _imageMetaPath(meta);
  final String? path = metaPath ?? (parentCallId != null ? filePath : null);
  if (path == null) return null;

  // 4-6. 内容齐备性。
  if (!readImageFullyRendered(content)) return null;
  final refs = readImageReferences(content);
  if (refs == null) return null;
  if (!hasImageEnvelope(content)) return null;

  return ReadImageCardModel(
    path: path,
    images: refs,
    extraText: readImageExtraText(content),
  );
}

/// 尺寸行文案（原版 ToolRow.tsx:377-386 + locales.ts:330-331）。
///
///   * 没有 originalDimensions：{w}x{h}px，{bytes} 字节；
///   * 有：{w}x{h}px（由 {ow}x{oh}px 缩小），{bytes} 字节。
String readImageSizeLine(ReadImageAttachment image) {
  if (!image.hasOriginalDimensions) {
    return '${image.width}x${image.height}px，${image.bytes} 字节';
  }
  return '${image.width}x${image.height}px'
      '（由 ${image.originalWidth}x${image.originalHeight}px 缩小），'
      '${image.bytes} 字节';
}

/// 把一张结果图变成画廊单元（原版 MessageImage.tsx:16-29 的 attachment 一支）。
///
/// [provider] 是原版 loadImage 的安卓等价物（attachmentId -> 本地图源）。
/// **本内核没有附件存储**，拿不到图源时返回 null，卡片就只画尺寸行
/// （等价于原版 ToolRow.tsx:368 的短路条件）。
MessageImageSpec? readImageSpec(
  ReadImageAttachment image, {
  ImageProvider? provider,
}) {
  if (provider == null) return null;
  return MessageImageSpec(
    image: provider,
    // 原版 label：image.label ?? preview.name ?? attachment.name ?? labels.image
    // （MessageImage.tsx:113-114）；卡模型这一支只有 attachment.name。
    name: image.name,
    width: image.width,
    height: image.height,
  );
}

/// 图片卡展开体（原版 ToolRow.tsx:367-390 的 .imageBody 一支）。
///
/// 结构自上而下：
///   1. 画廊（align: start）—— 只有拿到图源时才画（:368-372）；
///   2. 尺寸区 .imageMeta（:373-388）：全路径一行 + 每张图一行尺寸；
///   3. extraText（:389）—— .imageExtra，11/16 tertiary。
///
/// 几何照 ToolRow.module.css：
///   * .imageBody 与其它卡体同一缩进 margin 4 0 4 4（:323-331）；
///   * .imageMeta margin-top 4、pre-wrap、字号取 markdown-code-block-small、
///     色 label-tertiary（:344-355）；
///   * .imageExtra margin-top 4、pre-wrap、13px 档、tertiary（:357-365）。
class ReadImageCard extends StatelessWidget {
  const ReadImageCard({
    super.key,
    required this.pal,
    required this.model,
    this.providerOf,
  });

  final DshPalette pal;
  final ReadImageCardModel model;

  /// 每张图的图源解析（原版 loadImage 的安卓等价物）；null = 没有附件存储。
  final ImageProvider? Function(ReadImageAttachment image)? providerOf;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    // .imageMeta 的字体是 code-block-small：代码轴字号 + 16 行高（code delta）。
    final metaStyle = TextStyle(
      fontFamily: DshFonts.code,
      fontSize: metrics.codeSize(11),
      height: metrics.codeSize(16) / metrics.codeSize(11),
      color: pal.labelTertiary,
    );
    // .imageExtra 是 xs-13：次级轴。
    final extraSize = metrics.secondarySize(13);
    final specs = <MessageImageSpec>[];
    final providerOf = this.providerOf;
    if (providerOf != null) {
      for (final image in model.images) {
        final provider = providerOf(image);
        if (provider == null) continue;
        specs.add(readImageSpec(image, provider: provider)!);
      }
    }
    return Padding(
      // .imageBody：margin 4 0 4 4。
      padding: const EdgeInsets.fromLTRB(4, 4, 0, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 1. 画廊：只有图源存在时才渲染（原版 renderSlot 的短路条件）。
          if (specs.isNotEmpty)
            ImageGallery(images: specs, align: GalleryAlign.start),
          // 2. .imageMeta：全路径 + 每张图一行尺寸。
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(model.path, style: metaStyle),
                for (final image in model.images)
                  Text(readImageSizeLine(image), style: metaStyle),
              ],
            ),
          ),
          // 3. extraText。
          if (model.extraText != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                model.extraText!,
                style: TextStyle(
                  fontSize: extraSize,
                  height: metrics.secondaryLine(20) / extraSize,
                  color: pal.labelTertiary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 把一条工具结果（tool/result 的 data）解析成卡模型需要的两种原生形状。
///
/// 内核事件里的 data.result 是工具信封 {ok, text, meta}
/// （dsh-core-cpp/src/core/engine.cc:7085-7092），而**消息内容**
/// data.message.content 才承载 image 块（dsh-llm 的 ContentBlock 联合）。
/// 原版卡模型读的正是 block.content（image-card-model.ts:98-102 的注释：
/// 「content 是引用的唯一真源」），所以这里两者分开取，不混用。

/// 从 tool/result 事件 data 里取内容块列表。
///
/// 形状依据：
///   * data.message.content —— tool/result 的 message 本体
///     （dsh-session/src/surface.ts:144-146 直接返回 data.message）；
///   * content 也可能是被序列化的字符串（旧形状）——解不出来就当没有。
List<Object?>? toolResultContent(Map<String, dynamic> data) {
  final message = data['message'];
  if (message is! Map) return null;
  final content = message['content'];
  if (content is List) return content;
  if (content is String && content.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(content);
      if (decoded is List) return decoded;
    } catch (_) {
      return null;
    }
  }
  return null;
}

/// 从 tool/result 事件 data 里取工具信封的 meta。
///
/// 内核把工具返回值整体放进 data.result（engine.cc:1708-1710 的
/// 「原始结果（含 meta.diffs）」），所以 meta 在 data.result.meta。
Map<String, dynamic>? toolResultMeta(Map<String, dynamic> data) {
  final result = data['result'] ?? data['output'];
  if (result is! Map) return null;
  final meta = result['meta'];
  if (meta is Map) return Map<String, dynamic>.from(meta);
  return null;
}