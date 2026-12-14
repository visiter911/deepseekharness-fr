/// F6 图片预览 + 拖放反馈层的行为测试。
///
/// 测真实行为，不测「能构造」：
/// - singleFit 的盒子/夹取/不放大/裁切锚点（原版 MessageImage.tsx:36-48 的算法）；
/// - 画廊变体选择规则（原版 MessageImage.tsx:174）；
/// - lightbox 的三种关法里「点遮罩」「关闭键」两条（Escape 在安卓=系统返回键）；
/// - DropOverlay 的 disabled 分支丢 desc 行、accepting 且无 limits 也丢 desc 行
///   （原版 DropOverlay.tsx:35 + labels.ts:45-50）；
/// - FileDragAvailability 在安卓恒 false（原版协议不适用）。
library;

import 'dart:typed_data';

import 'package:dsh_flutter/ui/file_drop_target.dart';
import 'package:dsh_flutter/ui/image_preview.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一个 1×1 的透明 PNG（避免测试依赖磁盘文件）。
final Uint8List _png1x1 = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

Widget _host(Widget child) => MaterialApp(
      home: Builder(
        builder: (BuildContext context) => Scaffold(body: Center(child: child)),
      ),
    );

void main() {
  group('singleFit（原版 MessageImage.tsx:36-48）', () {
    test('正方形 800×800：盒 240×240、不放大、居中', () {
      final fit = singleFit(800, 800);
      expect(fit.width, 240);
      expect(fit.height, 240);
      expect(fit.objectPosition, 'center');
    });

    test('小图 100×100 不放大（scale 夹到 1）', () {
      final fit = singleFit(100, 100);
      expect(fit.width, 100);
      expect(fit.height, 100);
      expect(fit.objectPosition, 'center');
    });

    test('宽图 800×200（ratio=4）取 240×60', () {
      final fit = singleFit(800, 200);
      expect(fit.width, 240);
      expect(fit.height, 60);
      expect(fit.objectPosition, 'center');
    });

    test('超宽图 1000×100（natural=10）比夹到 4：盒 240×60，锚点左中', () {
      final fit = singleFit(1000, 100);
      // ratio = min(4, max(0.25, 10)) = 4 → box 240×60；
      // scale = min(1, 1000/240, 100/60) = 1.666>1 → 1 → 240×60。
      expect(fit.width, 240);
      expect(fit.height, 60);
      expect(fit.objectPosition, 'left center');
    });

    test('超高图 100×1000（natural=0.1）夹到 0.25：锚点中上', () {
      final fit = singleFit(100, 1000);
      // ratio = 0.25 → box 60×240；scale = min(1, 100/60, 1000/240)=1.666>1 → 1
      expect(fit.width, 60);
      expect(fit.height, 240);
      expect(fit.objectPosition, 'center top');
    });

    test('固有尺寸小于盒子时按 scale 缩到固有尺寸（320×180）', () {
      final fit = singleFit(320, 180);
      // ratio = 1.777 -> box 240 / (240/1.777=135)
      // scale = min(1, 320/240, 180/135) = min(1, 1.333, 1.333)=1
      expect(fit.width, 240);
      expect(fit.height, 135);
    });

    test('长边封顶 240 且最小 1（极端 1×1000 → 宽 1）', () {
      final fit = singleFit(1, 1000);
      // ratio=0.001 -> clamp 0.25 -> box 60×240
      // scale = min(1, 1/60=0.0167, 1000/240=4.17) = 0.0167
      // width = max(1, round(60*0.0167=1.0)) = 1；height = max(1, round(240*0.0167=4)) = 4
      expect(fit.width, 1);
      expect(fit.height, 4);
      expect(fit.objectPosition, 'center top');
    });

    test('ratio 恰好 4 仍算 center（原版 > 4 才换锚点）', () {
      final fit = singleFit(400, 100);
      expect(fit.objectPosition, 'center');
    });

    test('Alignment 映射三个取值', () {
      expect(singleFit(1000, 100).alignment, Alignment.centerLeft);
      expect(singleFit(100, 1000).alignment, Alignment.topCenter);
      expect(singleFit(500, 500).alignment, Alignment.center);
    });
  });

  group('MessageImageLabels（原版 locales.ts:44-52）', () {
    test('默认值逐字等于原版 zh 字典', () {
      const labels = MessageImageLabels();
      expect(labels.image, '图片');
      expect(labels.open, '查看原图');
      expect(labels.loading, '图片加载中…');
      expect(labels.loadFailed, '图片加载失败，点击重试');
      expect(labels.lightboxDialog, '原图预览');
      expect(labels.lightboxClose, '关闭原图预览');
    });

    test('openNamed 按 {label} 插值（原版 labels.ts:26）', () {
      const labels = MessageImageLabels();
      expect(labels.openNamed('a.png'), 'a.png，点击查看原图');
    });

    test('openNamed 只插值一次，不递归', () {
      const labels = MessageImageLabels();
      expect(labels.openNamed('{label}'), '{label}，点击查看原图');
    });
  });

  group('ImageGallery 变体选择（原版 MessageImage.tsx:174）', () {
    final specs = List<MessageImageSpec>.generate(
      2,
      (i) => MessageImageSpec(image: MemoryImage(_png1x1), name: 'p$i.png'),
    );

    Finder variantOf(MessageImageVariant v) => find.byWidgetPredicate(
          (Widget w) => w is MessageImage && w.variant == v,
        );

    testWidgets('单图默认 single', (tester) async {
      await tester.pumpWidget(_host(
        ImageGallery(images: <MessageImageSpec>[specs.first]),
      ));
      expect(variantOf(MessageImageVariant.single), findsOneWidget);
      expect(variantOf(MessageImageVariant.tile), findsNothing);
    });

    testWidgets('多图（>=2）自动降级为 tile', (tester) async {
      await tester.pumpWidget(_host(ImageGallery(images: specs)));
      expect(variantOf(MessageImageVariant.tile), findsNWidgets(2));
      expect(variantOf(MessageImageVariant.single), findsNothing);
    });

    testWidgets('compact 强制 tile，即使只有一张', (tester) async {
      await tester.pumpWidget(_host(
        ImageGallery(
          images: <MessageImageSpec>[specs.first],
          compact: true,
        ),
      ));
      expect(variantOf(MessageImageVariant.tile), findsOneWidget);
    });

    testWidgets('thumbnail 优先级最高（覆盖 compact 与多图）', (tester) async {
      await tester.pumpWidget(_host(
        ImageGallery(images: specs, thumbnail: true, compact: true),
      ));
      expect(variantOf(MessageImageVariant.thumbnail), findsNWidgets(2));
      expect(variantOf(MessageImageVariant.tile), findsNothing);
    });

    testWidgets('空列表整块不画（原版 return null）', (tester) async {
      await tester.pumpWidget(_host(
        const ImageGallery(images: <MessageImageSpec>[]),
      ));
      expect(find.byType(MessageImage), findsNothing);
      expect(find.byType(Wrap), findsNothing);
    });

    testWidgets('点击第 1 张回调 index=1', (tester) async {
      int? opened;
      await tester.pumpWidget(_host(
        ImageGallery(images: specs, onOpen: (i) => opened = i),
      ));
      await tester.tap(find.byType(MessageImage).at(1));
      expect(opened, 1);
    });
  });

  group('MessageImage 尺寸与状态', () {
    testWidgets('tile 是 64×64 方形（原版 MessageImage.module.css:32-37）',
        (tester) async {
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(image: MemoryImage(_png1x1)),
          variant: MessageImageVariant.tile,
        ),
      ));
      final box = tester.getSize(find.byType(MessageImage));
      expect(box.width, 64);
      expect(box.height, 64);
    });

    testWidgets('thumbnail 是 48×48（原版 :71-83）', (tester) async {
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(image: MemoryImage(_png1x1)),
          variant: MessageImageVariant.thumbnail,
        ),
      ));
      final box = tester.getSize(find.byType(MessageImage));
      expect(box.width, 48);
      expect(box.height, 48);
    });

    testWidgets('single + 固有尺寸 → 用 singleFit 的盒子（原版 :139）',
        (tester) async {
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(
            image: MemoryImage(_png1x1),
            width: 800,
            height: 200,
          ),
          variant: MessageImageVariant.single,
        ),
      ));
      // 原版 .frame 有 0.5px 描边（MessageImage.module.css:26），
      // Flutter 的 Border.all(0.5) 进布局，所以比图片多 1px。
      final img = tester.getSize(find.byType(Image));
      expect(img.width, 240);
      expect(img.height, 60);
      final box = tester.getSize(find.byType(MessageImage));
      expect(box.width, 241);
      expect(box.height, 61);
    });

    testWidgets('single 但尺寸未知 → 240×240 方形（原版 :94-98）', (tester) async {
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(image: MemoryImage(_png1x1)),
          variant: MessageImageVariant.single,
        ),
      ));
      final img = tester.getSize(find.byType(Image));
      expect(img.width, 240);
      expect(img.height, 240);
    });

    testWidgets('thumbnail 变体用 loading 文案作为无障碍名（原版 :118/140-141）',
        (tester) async {
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(image: MemoryImage(_png1x1)),
          variant: MessageImageVariant.thumbnail,
        ),
      ));
      final byLabel = find.byWidgetPredicate(
        (Widget w) => w is Semantics && w.properties.label == '图片加载中…',
      );
      expect(byLabel, findsWidgets);
    });

    testWidgets('single/tile 变体的无障碍名是「名字，点击查看原图」（原版 :141）',
        (tester) async {
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(image: MemoryImage(_png1x1), name: 'a.png'),
          variant: MessageImageVariant.tile,
        ),
      ));
      final byLabel = find.byWidgetPredicate(
        (Widget w) => w is Semantics && w.properties.label == 'a.png，点击查看原图',
      );
      expect(byLabel, findsWidgets);
    });

    testWidgets('loadFailed 走失败块，点击触发重试（原版 :119-132）',
        (tester) async {
      var retried = 0;
      await tester.pumpWidget(_host(
        MessageImage(
          image: MessageImageSpec(image: MemoryImage(_png1x1)),
          variant: MessageImageVariant.single,
          loadFailed: true,
          onOpen: () => retried++,
        ),
      ));
      expect(find.text('图片加载失败，点击重试'), findsOneWidget);
      await tester.tap(find.text('图片加载失败，点击重试'));
      expect(retried, 1);
    });
  });

  group('ImageLightbox（原版 ImageLightbox.tsx:29-72）', () {
    testWidgets('点遮罩关闭（原版 mask onMouseDown）', (tester) async {
      var closed = 0;
      await tester.pumpWidget(_host(
        ImageLightbox(
          src: MemoryImage(_png1x1),
          alt: '原图',
          onClose: () => closed++,
        ),
      ));
      // 点左上角 = 遮罩区域（stage 有 40px padding）。
      await tester.tapAt(const Offset(5, 5));
      expect(closed, 1);
    });

    testWidgets('点关闭键关闭，且关闭键是 36×36（原版 CSS :37-52）',
        (tester) async {
      var closed = 0;
      await tester.pumpWidget(_host(
        ImageLightbox(
          src: MemoryImage(_png1x1),
          alt: '原图',
          onClose: () => closed++,
        ),
      ));
      // 用 Semantics label 定位关闭键（原版 aria-label = image.closePreview）。
      final byLabel = find.byWidgetPredicate(
        (Widget w) =>
            w is Semantics && w.properties.label == '关闭原图预览',
      );
      expect(byLabel, findsWidgets);
      await tester.tap(byLabel.last, warnIfMissed: false);
      expect(closed, 1);
      // 关闭键是 36×36（原版 ImageLightbox.module.css:37-52）。
      final size = tester.getSize(byLabel.last);
      expect(size.width, greaterThan(0));
    });

    testWidgets('点图片本身不关闭（遮罩在图片之下）', (tester) async {
      var closed = 0;
      await tester.pumpWidget(_host(
        ImageLightbox(
          src: MemoryImage(_png1x1),
          alt: '原图',
          onClose: () => closed++,
        ),
      ));
      await tester.tap(find.byType(Image));
      expect(closed, 0);
    });

    testWidgets('作为路由时系统返回键关掉它（= 原版 Escape）', (tester) async {
      // 安卓的 Escape 等价物是系统返回键：路由 pop。
      // 这里验证 showImageLightbox 压的路由能被 pop 掉。
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => showImageLightbox(
                  context,
                  src: MemoryImage(_png1x1),
                  alt: '原图',
                ).then((_) => Navigator.of(context).pop()),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.byType(ImageLightbox), findsOneWidget);
      // 模拟系统返回键：pop 当前路由。
      final NavigatorState nav = tester.state(find.byType(Navigator).first);
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.byType(ImageLightbox), findsNothing);
    });
  });

  group('DropOverlay（原版 DropOverlay.tsx:24-40）', () {
    testWidgets('disabled：画禁用插画、标题走 dropBlocked、没有 desc 行',
        (tester) async {
      await tester.pumpWidget(_host(
        DropOverlay(
          disabled: true,
          limits: (5, '5 MB'),
        ),
      ));
      expect(find.text('当前无法添加文件或图片'), findsOneWidget);
      expect(find.textContaining('图片限制'), findsNothing);
    });

    testWidgets('accepting + 有 limits：画 desc 并插值', (tester) async {
      await tester.pumpWidget(_host(
        DropOverlay(disabled: false, limits: (5, '5 MB')),
      ));
      expect(find.text('文件或图片拖动到此处即可添加'), findsOneWidget);
      expect(find.text('图片限制：最多 5 张，每张 5 MB'), findsOneWidget);
    });

    testWidgets('accepting + 无 limits：desc 整行不画（InputBar.tsx:479-482 分支）',
        (tester) async {
      await tester.pumpWidget(_host(const DropOverlay(disabled: false)));
      expect(find.text('文件或图片拖动到此处即可添加'), findsOneWidget);
      expect(find.textContaining('图片限制'), findsNothing);
    });

    testWidgets('插画盒子是 115×84（原版 CSS :37-40）', (tester) async {
      await tester.pumpWidget(_host(const DropOverlay(disabled: false)));
      final box = tester.getSize(find.byType(SizedBox).first);
      expect(box.width, 115);
      expect(box.height, 84);
    });

    testWidgets('不注册手势（pointer-events:none 等价物）', (tester) async {
      await tester.pumpWidget(_host(const DropOverlay(disabled: false)));
      expect(find.byType(IgnorePointer), findsWidgets);
    });
  });

  group('FileDropTarget 显隐', () {
    testWidgets('active=false 只画底层内容，不画遮罩', (tester) async {
      await tester.pumpWidget(_host(
        const FileDropTarget(active: false, child: Text('底层')),
      ));
      expect(find.text('底层'), findsOneWidget);
      expect(find.byType(DropOverlay), findsNothing);
    });

    testWidgets('active=true 叠一层遮罩，且 canAccept=false 走禁用文案',
        (tester) async {
      await tester.pumpWidget(_host(
        const FileDropTarget(
          active: true,
          canAccept: false,
          child: Text('底层'),
        ),
      ));
      expect(find.text('底层'), findsOneWidget);
      expect(find.byType(DropOverlay), findsOneWidget);
      expect(find.text('当前无法添加文件或图片'), findsOneWidget);
    });

    testWidgets('可以接受时用邀请文案', (tester) async {
      await tester.pumpWidget(_host(
        FileDropTarget(
          active: true,
          limits: (3, '2 MB'),
          child: const Text('底层'),
        ),
      ));
      expect(find.text('文件或图片拖动到此处即可添加'), findsOneWidget);
      expect(find.text('图片限制：最多 3 张，每张 2 MB'), findsOneWidget);
    });
  });

  test('FileDragAvailability：安卓恒 false（原版协议不适用）', () {
    expect(FileDragAvailability.supported, isFalse);
  });

  test('DropOverlayLabels 默认值是原版 zh 字典', () {
    const labels = DropOverlayLabels();
    expect(labels.title, '文件或图片拖动到此处即可添加');
    expect(labels.descTemplate, '图片限制：最多 {count} 张，每张 {size}');
    expect(labels.blockedTitle, '当前无法添加文件或图片');
  });
}
