/// 消息图片画廊 + 原图预览（lightbox）。
///
/// 原版对应三处，逐字段照抄：
///
/// 1. packages/client/ui-attachment/src/MessageImage.tsx
///    —— singleFit()（L36-48）算单图盒子、MessageImage（L71-159）做缩略图/加载/重试/打开原图，
///    ImageGallery（L163-190）做多图栅格。
/// 2. packages/client/ui-attachment/src/MessageImage.module.css
///    —— 栅格 gap 10、tile 64×64、thumbnail 48×48、frame 最小 44×44、圆角 xl/lg、
///    失败块内边距 10/12 与 240 max-width、加载与失败文案 12/18。
/// 3. packages/client/ui-primitives/src/ImageLightbox.tsx（L29-72）与
///    ImageLightbox.module.css（L1-54）
///    —— 全屏遮罩 + 图片 + 右上 36×36 圆关闭键，点遮罩 / 关闭键 / Escape 三种关法。
///
/// 文案全部取自原版 packages/client/ui-conversation/src/client/locales.ts:44-52
/// 的 zh 字典（labels.ts:13-31 把 key 绑定成 MessageImageLabels）。
///
/// **安卓差异（照原版「没有数据时」的分支处理，不发明新交互）**：
/// - 原版**没有**多图翻页，也没有缩放控件：ImageLightbox.tsx 全文只有一张
///   <img>，关法是 Escape / 点遮罩 / 关闭键（TSX L42-47）。所以这里
///   也**不实现**翻页与缩放 —— 那会是原版没有的东西。
/// - 原版关闭用键盘 Escape 与 Tab 焦点回收；安卓无键盘，等价物是系统返回键
///   （PopScope），这是同一语义的平台承载，不是新交互。
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';

/// 原版 MessageImageSpec 的两种形态（MessageImage.tsx:16-29）：
/// 一是持久化的受权引用（带固有尺寸），二是提交回显的本地预览 URL。
///
/// 安卓侧只保留画廊实际要用的字段；attachmentId 是内核存证，
/// 呈现层只需要「名字 + 尺寸 + 图源」。
@immutable
class MessageImageSpec {
  const MessageImageSpec({
    required this.image,
    this.name,
    this.width,
    this.height,
  });

  /// 图源。原版 durable 分支先调 load(attachment) 换受权 URL 再显示，
  /// 安卓的等价物是内核已经落盘的本地文件路径 / 内存字节。
  final ImageProvider image;

  /// 显示名（原版 label ?? preview.name ?? attachment.name ?? labels.image，
  /// MessageImage.tsx:113-114）。
  final String? name;

  /// 固有宽高（原版 ImageAttachmentRef.width/height，
  /// dsh-attachment/src/types.ts:18-21）。缺失时按原版「预览尺寸未知」
  /// 分支处理：单图当 240×240 方形裁切（MessageImage.tsx:94-98）。
  final int? width;
  final int? height;

  /// 原版画廊 key 的构成：durable 用 attachmentId、preview 用 url
  /// （MessageImage.tsx:179）。
  String get identityKey =>
      '${image.runtimeType}:${name ?? ''}:${width ?? 0}x${height ?? 0}';
}

/// 原版 MessageImageLabels（ui-conversation/src/client/contract/slots.ts:147-160）。
///
/// 默认值取原版 zh 字典（ui-conversation/src/client/locales.ts:44-52），
/// 与 labels.ts:22-31 的 key 绑定一一对应。
@immutable
class MessageImageLabels {
  const MessageImageLabels({
    this.image = '图片',
    this.open = '查看原图',
    this.openNamedTemplate = '{label}，点击查看原图',
    this.loading = '图片加载中…',
    this.loadFailed = '图片加载失败，点击重试',
    this.lightboxDialog = '原图预览',
    this.lightboxClose = '关闭原图预览',
  });

  /// image.label
  final String image;

  /// image.openOriginal
  final String open;

  /// image.openOriginalLabel（占位 {label}）
  final String openNamedTemplate;

  /// image.loading
  final String loading;

  /// image.loadFailed
  final String loadFailed;

  /// image.preview（ImageLightboxLabels.dialog）
  final String lightboxDialog;

  /// image.closePreview（ImageLightboxLabels.close）
  final String lightboxClose;

  /// 原版 openNamed: label => t('image.openOriginalLabel', { label })（labels.ts:26）。
  /// 替换是逐字面的 {label}，与原版 t() 的插值口径一致。
  String openNamed(String label) => openNamedTemplate.replaceAll('{label}', label);
}

/// 单图盒子的算法，**逐行**照抄原版 singleFit()（MessageImage.tsx:36-48）。
///
/// 规则：长边 240px，渲染宽高比夹到 [0.25, 4]（超出部分由 object-fit: cover
/// 裁掉），且**绝不放大**超过图片固有尺寸。裁切锚点保住很高图片的顶部、
/// 很宽图片的左边。
@immutable
class SingleFit {
  const SingleFit({
    required this.width,
    required this.height,
    required this.objectPosition,
  });

  final double width;
  final double height;

  /// 原版取值：'center top' / 'left center' / 'center'。
  final String objectPosition;

  /// objectPosition → Flutter 的 Alignment，三个取值一一对应。
  Alignment get alignment {
    switch (objectPosition) {
      case 'center top':
        return Alignment.topCenter;
      case 'left center':
        return Alignment.centerLeft;
      default:
        return Alignment.center;
    }
  }
}

/// 原版 singleFit 的 Dart 移植（MessageImage.tsx:36-48）。
SingleFit singleFit(int naturalWidth, int naturalHeight) {
  final natural = naturalWidth / naturalHeight;
  final ratio = math.min(4.0, math.max(0.25, natural));
  final boxWidth = ratio >= 1 ? 240.0 : 240.0 * ratio;
  final boxHeight = ratio >= 1 ? 240.0 / ratio : 240.0;
  final scale = math.min(
    1.0,
    math.min(naturalWidth / boxWidth, naturalHeight / boxHeight),
  );
  return SingleFit(
    // 原版 Math.max(1, Math.round(...))：四舍五入后再兜底到 1。
    width: math.max(1.0, (boxWidth * scale).roundToDouble()),
    height: math.max(1.0, (boxHeight * scale).roundToDouble()),
    objectPosition: natural < 0.25
        ? 'center top'
        : natural > 4
            ? 'left center'
            : 'center',
  );
}

/// 原版三种变体（MessageImage.tsx:71-78 的 variant）。
enum MessageImageVariant {
  /// 单图大图（singleFit 尺寸）。
  single,

  /// 多图栅格里的 64×64 方形裁切块。
  tile,

  /// 附件列表里 48×48 不裁切的缩略图。
  thumbnail,
}

/// 画廊的水平对齐（原版 align: 'start' | 'end'，MessageImage.tsx:166）。
enum GalleryAlign { start, end }

/// 一个缩略图单元。原版 MessageImage（MessageImage.tsx:71-159）。
///
/// 状态与原版一致：
/// - 成功：可点，点击打开 lightbox（MessageImage.tsx:144）。
/// - 失败：整块变成重试按钮（MessageImage.tsx:119-132）；thumbnail 变体
///   只画刷新图标，其它变体写字（L128-130）。
class MessageImage extends StatelessWidget {
  const MessageImage({
    super.key,
    required this.image,
    required this.variant,
    this.labels = const MessageImageLabels(),
    this.onOpen,
    this.loadFailed = false,
  });

  final MessageImageSpec image;
  final MessageImageVariant variant;
  final MessageImageLabels labels;

  /// 点击缩略图时打开原图预览（原版 onClick={() => { if (src !== null) setOpen(true) }}，
  /// MessageImage.tsx:144）。
  final VoidCallback? onOpen;

  /// 宿主侧的加载失败标记（安卓的 Image 自己也会报错，此处供宿主主动禁用）。
  final bool loadFailed;

  /// 原版 singleFit 只对 single 生效（MessageImage.tsx:91-101）。
  SingleFit? get fit {
    if (variant != MessageImageVariant.single) return null;
    final w = image.width;
    final h = image.height;
    // 尺寸未知 → 方形裁切（MessageImage.tsx:94-98：width:240, height:240,
    // objectPosition:'center'）。注意这是**一个 240×240 的盒子**，不是铺满。
    if (w == null || h == null || w <= 0 || h <= 0) {
      return const SingleFit(
        width: 240,
        height: 240,
        objectPosition: 'center',
      );
    }
    return singleFit(w, h);
  }

  /// 显示名：label ?? preview.name ?? attachment.name ?? labels.image
  /// （MessageImage.tsx:113-114）。
  String get label => image.name ?? labels.image;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    if (loadFailed) {
      return _FailedFrame(
        pal: pal,
        variant: variant,
        labels: labels,
        // 原版失败块本身就是重试按钮（MessageImage.tsx:119-132）。
        onRetry: onOpen,
      );
    }
    // 原版 `loadingThumbnail = variant === 'thumbnail' && src === null`
    // （MessageImage.tsx:118）：只有 thumbnail 变体在**未就绪**时走 loading
    // 文案 / spinner，并且 aria 换成 labels.loading；其余硬边长 / 定期加载
    // 一律用 labels.open / labels.openNamed。
    final loadingThumbnail = variant == MessageImageVariant.thumbnail;
    return _FrameShell(
      pal: pal,
      variant: variant,
      // 原版 title={loadingThumbnail ? labels.loading : labels.open}
      // 与 aria-label={loadingThumbnail ? labels.loading : labels.openNamed(label)}
      // （MessageImage.tsx:140-141）。安卓无 hover tooltip，等价物是
      // Semantics 的 label —— 文案与「哪一句」完全照抄。
      tooltip: loadingThumbnail ? labels.loading : labels.open,
      semanticLabel:
          loadingThumbnail ? labels.loading : labels.openNamed(label),
      onTap: onOpen,
      child: _ImageBody(
        image: image,
        variant: variant,
        fit: fit,
        labels: labels,
        pal: pal,
      ),
    );
  }
}

/// frame 的外壳（边框 / 尺寸 / 圆角 / 内边距），照抄
/// MessageImage.module.css:18-44, 71-87。
class _FrameShell extends StatelessWidget {
  const _FrameShell({
    required this.pal,
    required this.variant,
    required this.child,
    this.tooltip,
    this.semanticLabel,
    this.onTap,
  });

  final DshPalette pal;
  final MessageImageVariant variant;
  final Widget child;
  final String? tooltip;
  final String? semanticLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    // .frame：min 44×44、padding 0、overflow hidden、0.5px 描边、
    // 圆角 --dsw-radius-xl、底色 --dsw-alias-interactive-bg-hover、
    // cursor zoom-in（L18-30）。
    // .frame[data-variant=tile]：64×64（含 min，L32-37）。
    // .frame[data-variant=thumbnail], .error[thumbnail]：48×48、padding 2px、
    // 圆角 --dsw-radius-lg（L71-83）。
    final double? side = switch (variant) {
      MessageImageVariant.tile => 64,
      MessageImageVariant.thumbnail => 48,
      MessageImageVariant.single => null,
    };
    final double padding = variant == MessageImageVariant.thumbnail ? 2 : 0;
    final double radius = variant == MessageImageVariant.thumbnail
        ? DshRadius.lg
        : DshRadius.xl;
    final box = Container(
      // 原版 tile 的 64px 与 thumbnail 的 48px 都是硬边；
      // 单图没有硬边，宽度由孩子自己的尺寸决定（MessageImage.tsx:139）。
      constraints: side == null
          // 原版 `.frame { min-width:44px; min-height:44px }`（L22-23）是
          // **下限**而不是尺寸：单图孩子的目标盒子（singleFit）有时比 44 还小
          // （例如 1×1000 的极端图收敛到 1×4），CSS 下 frame 仍会被抬到 44。
          ? const BoxConstraints(minWidth: 44, minHeight: 44)
          : BoxConstraints(
              minWidth: side,
              minHeight: side,
              maxWidth: side,
              maxHeight: side,
            ),
      width: side,
      height: side,
      padding: EdgeInsets.all(padding),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: pal.interactiveHover,
        border: Border.all(color: borderL2DarkmodeThin(pal.dark), width: 0.5),
        borderRadius: BorderRadius.circular(radius),
      ),
      // `.frame` 是 `place-items: center`：用 Align 的 1 倍因子让盒子按孩子
      // 尺寸收缩（Center 会在松约束下撑满，把单图 240×60 拉成整屏）。
      child: Align(
        alignment: Alignment.center,
        widthFactor: 1,
        heightFactor: 1,
        child: child,
      ),
    );
    return Semantics(
      button: true,
      image: true,
      label: semanticLabel ?? tooltip ?? '',
      child: Tooltip(
        message: tooltip ?? '',
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: box,
        ),
      ),
    );
  }
}

/// --dsw-alias-border-l2-darkmode-thin：
/// 亮色 rgba(0, 0, 0, 0.1)、暗色 rgba(255, 255, 255, 0.06)
/// （ui-theme/src/styles/design-platform.css:196 / 348）。
///
/// 刻意不借 pal.borderL2：thin 档比通用 border-l2 淡一档（原版就是这个区分）。
Color borderL2DarkmodeThin(bool dark) =>
    dark ? const Color(0x0FFFFFFF) : const Color(0x1A000000);

/// 图片本体 + 加载/失败占位。
class _ImageBody extends StatelessWidget {
  const _ImageBody({
    required this.image,
    required this.variant,
    required this.fit,
    required this.labels,
    required this.pal,
  });

  final MessageImageSpec image;
  final MessageImageVariant variant;
  final SingleFit? fit;
  final MessageImageLabels labels;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    final fit = this.fit;
    // .frame img { width:100%; height:100%; object-fit:cover }（L39-44）；
    // thumbnail 变体改 object-fit:contain（L85-87）。
    final provider = image.image;
    final failed = _FailedContent(
      pal: pal,
      variant: variant,
      labels: labels,
    );
    if (fit != null) {
      // 单图用 singleFit 给出的盒子（MessageImage.tsx:139 的
      // style={{ width, height }} 直接落在 <img> 上）。
      return Image(
        image: provider,
        width: fit.width,
        height: fit.height,
        fit: BoxFit.cover,
        alignment: fit.alignment,
        gaplessPlayback: true,
        errorBuilder: (context, _, _) => failed,
      );
    }
    // .frame img { width:100%; height:100%; object-fit:cover }（L39-44）；
    // thumbnail 变体改 object-fit:contain（L85-87）。
    return SizedBox.expand(
      child: Image(
        image: provider,
        fit: variant == MessageImageVariant.thumbnail
            ? BoxFit.contain
            : BoxFit.cover,
        alignment: Alignment.center,
        gaplessPlayback: true,
        errorBuilder: (context, _, _) => failed,
      ),
    );
  }
}

/// 失败内容。thumbnail 变体只画刷新图标（原版 IconRefreshOutlineRegular，
/// MessageImage.tsx:129），其它变体写字（L130）。
class _FailedContent extends StatelessWidget {
  const _FailedContent({
    required this.pal,
    required this.variant,
    required this.labels,
  });

  final DshPalette pal;
  final MessageImageVariant variant;
  final MessageImageLabels labels;

  @override
  Widget build(BuildContext context) {
    if (variant == MessageImageVariant.thumbnail) {
      // 原版是线条的 IconRefreshOutlineRegular。DshIcons 里没有 refresh，
      // 用同语义的 Material 线条图标，16px 常规图标档。
      return Icon(Icons.refresh, size: 16, color: pal.labelTertiary);
    }
    // .loading, .error { font-size:12px; line-height:18px }（L46-51）。
    return Text(
      labels.loadFailed,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 12,
        height: 18 / 12,
        color: pal.labelTertiary,
      ),
    );
  }
}

/// 失败块。原版 .error（MessageImage.module.css:53-69）：
/// max-width:240px; padding:10px 12px; 0.5px 描边; 圆角 --dsw-radius-md;
/// background: --dsw-alias-interactive-bg-hover-danger; cursor:pointer；
/// [data-variant=tile]：64×64、padding 4px、圆角 xl；
/// [data-variant=thumbnail]：48×48、padding 2px、圆角 lg。
class _FailedFrame extends StatelessWidget {
  const _FailedFrame({
    required this.pal,
    required this.variant,
    required this.labels,
    this.onRetry,
  });

  final DshPalette pal;
  final MessageImageVariant variant;
  final MessageImageLabels labels;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final isTile = variant == MessageImageVariant.tile;
    final isThumb = variant == MessageImageVariant.thumbnail;
    final double? side = isTile ? 64 : (isThumb ? 48 : null);
    final double vPadding = isTile ? 4 : (isThumb ? 2 : 10);
    final double hPadding = isTile ? 4 : (isThumb ? 2 : 12);
    final double radius = isThumb
        ? DshRadius.lg
        : (isTile ? DshRadius.xl : DshRadius.md);
    final box = Container(
      constraints: BoxConstraints(
        maxWidth: side ?? 240,
        minWidth: side ?? 44,
        minHeight: side ?? 44,
      ),
      width: side,
      height: side,
      padding: EdgeInsets.symmetric(horizontal: hPadding, vertical: vPadding),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        // --dsw-alias-interactive-bg-hover-danger：
        // 亮色 rgba(236,19,19,0.05)、暗色 rgba(242,90,90,0.15)
        // （design-platform.css:240 / 392）。
        color: pal.dark ? const Color(0x26F25A5A) : const Color(0x0DEC1313),
        border: Border.all(color: borderL2DarkmodeThin(pal.dark), width: 0.5),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Center(
        child: _FailedContent(pal: pal, variant: variant, labels: labels),
      ),
    );
    return Semantics(
      button: true,
      label: labels.loadFailed,
      child: GestureDetector(
        onTap: onRetry,
        behavior: HitTestBehavior.opaque,
        child: box,
      ),
    );
  }
}

/// 图片画廊。原版 ImageGallery（MessageImage.tsx:163-190）。
///
/// 变体选择规则逐字照抄（L174）：
/// thumbnail ? 'thumbnail' : compact || images.length > 1 ? 'tile' : 'single'。
///
/// 栅格：display:flex; flex-wrap:wrap; gap:10px; max-width:100%
/// （MessageImage.module.css:1-6）；data-align=end 走 flex-end + align-self:flex-end、
/// start 走 flex-start + align-self:flex-start（L8-16）。
class ImageGallery extends StatelessWidget {
  const ImageGallery({
    super.key,
    required this.images,
    this.align = GalleryAlign.start,
    this.compact = false,
    this.thumbnail = false,
    this.labels = const MessageImageLabels(),
    this.onOpen,
  });

  final List<MessageImageSpec> images;
  final GalleryAlign align;

  /// 强制所有图片用紧凑的 tile 尺寸（原版 compact）。
  final bool compact;

  /// 附件列表用的固定不裁切缩略图（原版 thumbnail）。
  final bool thumbnail;

  final MessageImageLabels labels;

  /// 打开第 index 张原图（原版每张图各自开自己的 lightbox）。
  final ValueChanged<int>? onOpen;

  @override
  Widget build(BuildContext context) {
    // 原版 if (images.length === 0) return null（L173）：整块不画。
    if (images.isEmpty) return const SizedBox.shrink();
    final variant = thumbnail
        ? MessageImageVariant.thumbnail
        : (compact || images.length > 1
            ? MessageImageVariant.tile
            : MessageImageVariant.single);
    final isEnd = align == GalleryAlign.end;
    return Align(
      // align-self: flex-end / flex-start（L10-15）。
      alignment:
          isEnd ? AlignmentDirectional.topEnd : AlignmentDirectional.topStart,
      child: Container(
        constraints: const BoxConstraints(maxWidth: double.infinity),
        child: Wrap(
          // gap: 10px（L4）。
          spacing: 10,
          runSpacing: 10,
          alignment: isEnd ? WrapAlignment.end : WrapAlignment.start,
          crossAxisAlignment: WrapCrossAlignment.start,
          children: [
            for (var i = 0; i < images.length; i++)
              MessageImage(
                // 原版 key 是 <id>:<index>（L179）。
                key: ValueKey('${images[i].identityKey}:$i'),
                image: images[i],
                variant: variant,
                labels: labels,
                onOpen: onOpen == null ? null : () => onOpen!(i),
              ),
          ],
        ),
      ),
    );
  }
}

/// 原图预览（lightbox）。原版 ImageLightbox.tsx:29-72。
///
/// 结构逐行照抄：
/// - backdrop：position:fixed; inset:0; z-index:1000（CSS L2-6）→ 全屏路由层。
/// - stage：display:flex; align-items:center; justify-content:center;
///   padding:40px（L9-16）。
/// - mask：inset:0; background: --dsw-alias-bg-mask-1;
///   backdrop-filter: --dsw-mask-blur（L19-24），onMouseDown 关闭（TSX L63）。
/// - image：max-width:min(100%,1600px); max-height:100%; object-fit:contain;
///   border-radius: var(--dsw-radius-lg); background: --dsw-specific-input-major;
///   border:0; box-shadow: --dsw-elevation-prominent（L26-35）。
/// - close：position:absolute; top:20px; right:20px; z-index:1; 36×36;
///   border:0.5px solid border-l2-darkmode-thin; border-radius:999px;
///   background: --dsw-specific-input-major; color: label-primary（L37-52）。
///
/// 关闭方式（TSX L42-47）：Escape / 点遮罩 / 关闭键。安卓映射：系统返回键
/// （=PopScope，等价 Escape）+ 点遮罩 + 关闭键。
class ImageLightbox extends StatelessWidget {
  const ImageLightbox({
    super.key,
    required this.src,
    required this.alt,
    this.labels = const MessageImageLabels(),
    required this.onClose,
  });

  /// 原图（原版 props.src，TSX L22）。
  final ImageProvider src;

  /// 图片替代文本（原版 props.alt，TSX L23）。
  final String alt;

  final MessageImageLabels labels;

  /// 关闭回调（原版 props.onClose，TSX L26）。
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return Semantics(
      // 原版 role=dialog aria-modal=true aria-label={labels.dialog}（TSX L57-60）。
      scopesRoute: true,
      explicitChildNodes: true,
      label: labels.lightboxDialog,
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
            children: [
              // mask 铺满 + 底色（CSS L19-24）。
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onClose,
                  child: ColoredBox(
                    color: mask1(pal.dark),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
              Positioned.fill(
                child: Padding(
                  // .stage { padding: 40px }（L15）。
                  padding: const EdgeInsets.all(40),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: Center(
                          child: _LightboxImage(src: src, alt: alt),
                        ),
                      ),
                      Positioned(
                        // .close { top:20px; right:20px }（L39-40）。
                        top: 0,
                        right: 0,
                        child: _LightboxCloseButton(
                          pal: pal,
                          label: labels.lightboxClose,
                          onClose: onClose,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
    );
  }
}

/// .image：max-width:min(100%,1600px); max-height:100%; object-fit:contain;
/// border-radius: var(--dsw-radius-lg); background: --dsw-specific-input-major;
/// box-shadow: --dsw-elevation-prominent（L26-35）。
class _LightboxImage extends StatelessWidget {
  const _LightboxImage({required this.src, required this.alt});

  final ImageProvider src;
  final String alt;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1600),
      child: DecoratedBox(
        decoration: BoxDecoration(
          // background: var(--dsw-specific-input-major)：亮 nb00 / 暗 nb850
          // （design-platform.css:314 / 465），等价 pal.inputMajor。
          color: pal.inputMajor,
          borderRadius: BorderRadius.circular(DshRadius.lg),
          boxShadow: [
            // --dsw-elevation-prominent（gradient-shadow-text.css:36-37）=
            //   0 0 0 0.5px var(--dsw-elevation-stroke-color),
            //   0 3px 8px 0 rgba(0,0,0,0.04), 0 0 20px 0 rgba(0,0,0,0.05)。
            // 第一层是「0.5px 向外描边」，Flutter 用同宽 spread 的 BoxShadow 表达。
            BoxShadow(
              color: elevationStrokeColor(pal),
              spreadRadius: 0.5,
              blurRadius: 0,
            ),
            const BoxShadow(
              color: Color(0x0A000000),
              offset: Offset(0, 3),
              blurRadius: 8,
            ),
            const BoxShadow(
              color: Color(0x0D000000),
              blurRadius: 20,
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(DshRadius.lg),
          child: Image(
            image: src,
            fit: BoxFit.contain,
            semanticLabel: alt,
            // 原版 <img> 没有失败占位（崩了就是空白），这里同样不画。
            errorBuilder: (context, _, _) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }
}

/// --dsw-elevation-stroke-color = --dsw-alias-border-l4
/// （gradient-shadow-text.css:17；暗色重绑 border-l3 只用于菜单面，L23-25）。
/// 亮色 rgba(0,0,0,0.16)、暗色 rgba(255,255,255,0.2)（design-platform.css 的 border-l4 两档）。
Color elevationStrokeColor(DshPalette pal) =>
    pal.dark ? const Color(0x33FFFFFF) : const Color(0x29000000);

/// .close：36×36 正圆、0.5px 描边、字色 label-primary（ImageLightbox.module.css:37-52）。
class _LightboxCloseButton extends StatelessWidget {
  const _LightboxCloseButton({
    required this.pal,
    required this.label,
    required this.onClose,
  });

  final DshPalette pal;
  final String label;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        onTap: onClose,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: pal.inputMajor,
            shape: BoxShape.circle,
            border:
                Border.all(color: borderL2DarkmodeThin(pal.dark), width: 0.5),
          ),
          child: Center(
            // 原版 <IconCloseOutlineRegular size={16} />（TSX L66）是线条关闭图标；
            // 安卓侧用 DshIcons.close（同一条 SVG path，lib/dsh/icons.dart:84-95），
            // 不用 Material 的实心 X。
            child: DshIcon(
              path: DshIcons.close,
              viewBox: DshIcons.closeVb,
              size: 16,
              color: pal.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

/// --dsw-alias-bg-mask-1：亮色 rgba(0,0,0,0.24)、暗色 rgba(0,0,0,0.5)
/// （design-platform.css:184 / 336）。
///
/// --dsw-mask-blur: none（gradient-shadow-text.css:19）—— 原版对阻塞式遮罩
/// **不加模糊**，所以这里也不加 BackdropFilter。
Color mask1(bool dark) =>
    dark ? const Color(0x80000000) : const Color(0x3D000000);

/// 从本地文件路径造一个 MessageImageSpec（安卓侧内核把图片落成文件）。
MessageImageSpec messageImageOfFile(
  String path, {
  String? name,
  int? width,
  int? height,
}) =>
    MessageImageSpec(
      image: FileImage(File(path)),
      name: name,
      width: width,
      height: height,
    );

/// 从内存字节造一个 MessageImageSpec（内核把图片内联返回时）。
MessageImageSpec messageImageOfBytes(
  Uint8List bytes, {
  String? name,
  int? width,
  int? height,
}) =>
    MessageImageSpec(
      image: MemoryImage(bytes),
      name: name,
      width: width,
      height: height,
    );

/// 打开原图预览：把 ImageLightbox 压到当前 Navigator 上。
///
/// 对应原版 MessageImage 的 open && src !== null 分支（MessageImage.tsx:155-156）
/// —— 开关状态由缩略图自己持有。
/// 安卓没有 portal，用全屏透明路由承载同一棵树（结构见 ImageLightbox）。
Future<void> showImageLightbox(
  BuildContext context, {
  required ImageProvider src,
  required String alt,
  MessageImageLabels labels = const MessageImageLabels(),
}) {
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 160),
      reverseTransitionDuration: const Duration(milliseconds: 160),
      pageBuilder: (context, _, _) => ImageLightbox(
        src: src,
        alt: alt,
        labels: labels,
        onClose: () => Navigator.of(context).pop(),
      ),
      transitionsBuilder: (context, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}
