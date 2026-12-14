/// W3 批次：read_image 图片卡（原版 image-card-model.ts + ToolRow.tsx:361-390）。
///
/// 测真实行为：卡模型的 7 步判定、信封正则、媒体类型白名单、尺寸行文案、
/// 降采样分支、extraText 拼接，以及「任何一步不满足都退回通用卡」。
library;

import 'package:dsh_flutter/ui/read_image_card.dart';
import 'package:flutter_test/flutter_test.dart';

/// 原版 fmtImageReadOutput 写的信封（image-card-model.ts:57-58 的形状）。
const String kEnvelope = '<path>/sdcard/a.png</path>\n<type>image</type>\n<content>\nBASE64DATA\n</content>';

Map<String, dynamic> _attachment({
  String id = 'att-1',
  String mediaType = 'image/png',
  int bytes = 2048,
  int width = 640,
  int height = 480,
  String? name,
  Map<String, dynamic>? originalDimensions,
}) {
  final map = <String, dynamic>{
    'attachmentId': id,
    'mediaType': mediaType,
    'bytes': bytes,
    'width': width,
    'height': height,
  };
  if (name != null) map['name'] = name;
  if (originalDimensions != null) map['originalDimensions'] = originalDimensions;
  return map;
}

Map<String, dynamic> _imageBlock([Map<String, dynamic>? attachment]) => {
  'type': 'image',
  'attachment': attachment ?? _attachment(),
};

List<Object?> _content({
  bool withImage = true,
  bool withEnvelope = true,
  String? extra,
}) => [
  if (withEnvelope) {'type': 'text', 'text': kEnvelope},
  if (withImage) _imageBlock(),
  if (extra != null) {'type': 'text', 'text': extra},
];

void main() {
  group('信封正则（image-card-model.ts:58）', () {
    test('标准信封命中', () {
      expect(kImageEnvelope.hasMatch(kEnvelope), isTrue);
    });

    test('内容区含换行也命中', () {
      expect(
        kImageEnvelope.hasMatch(
          '<path>/a.png</path>\n<type>image</type>\n<content>\nline1\nline2\n</content>',
        ),
        isTrue,
      );
    });

    test('缺换行 / 段序不对 / 尾部杂字都不命中', () {
      expect(
        kImageEnvelope.hasMatch(
          '<path>/a.png</path><type>image</type>\n<content>\nx\n</content>',
        ),
        isFalse,
      );
      expect(
        kImageEnvelope.hasMatch(
          '<type>image</type>\n<path>/a.png</path>\n<content>\nx\n</content>',
        ),
        isFalse,
      );
      expect(kImageEnvelope.hasMatch('$kEnvelope!'), isFalse);
    });
  });
  group('readImageReferences（image-card-model.ts:110-147）', () {
    test('四种允许的媒体类型全过', () {
      for (final t in kReadImageMediaTypes) {
        final refs = readImageReferences([_imageBlock(_attachment(mediaType: t))]);
        expect(refs, isNotNull, reason: t);
        expect(refs!.single.mediaType, t);
      }
    });

    test('不在白名单的媒体类型让整份放弃', () {
      expect(readImageReferences([_imageBlock(_attachment(mediaType: 'image/bmp'))]), isNull);
    });

    test('bytes/宽/高任一非正整数即放弃', () {
      for (final bad in [
        _attachment(bytes: 0),
        _attachment(width: -1),
        _attachment(height: 0),
      ]) {
        expect(readImageReferences([_imageBlock(bad)]), isNull);
      }
    });

    test('attachmentId 空串即放弃（只校验存在，不解析形式）', () {
      expect(readImageReferences([_imageBlock(_attachment(id: ''))]), isNull);
    });

    test('originalDimensions 缺一边即放弃', () {
      expect(
        readImageReferences([
          _imageBlock(_attachment(originalDimensions: {'width': 1280})),
        ]),
        isNull,
      );
    });

    test('没有 image 块返回 null（不是空列表）', () {
      expect(readImageReferences([{'type': 'text', 'text': 'hi'}]), isNull);
    });

    test('多张图按结果顺序', () {
      final refs = readImageReferences([
        _imageBlock(_attachment(id: 'a')),
        {'type': 'text', 'text': 'between'},
        _imageBlock(_attachment(id: 'b')),
      ])!;
      expect(refs.map((r) => r.attachmentId), ['a', 'b']);
    });
  });

  group('readImageExtraText（:156-161）', () {
    test('信封被排除，其余文本按序换行拼接', () {
      expect(
        readImageExtraText([
          {'type': 'text', 'text': kEnvelope},
          {'type': 'text', 'text': 'first'},
          {'type': 'text', 'text': 'second'},
        ]),
        'first\nsecond',
      );
    });

    test('只剩信封时是 null', () {
      expect(readImageExtraText([{'type': 'text', 'text': kEnvelope}]), isNull);
    });
  });

  group('readImageFullyRendered（:174-180）', () {
    test('text + image 组合通过', () {
      expect(readImageFullyRendered(_content()), isTrue);
    });

    test('出现本卡不渲染的块即拒绝（不悄悄藏掉）', () {
      expect(
        readImageFullyRendered([
          {'type': 'text', 'text': kEnvelope},
          {'type': 'reasoning', 'text': 'why'},
        ]),
        isFalse,
      );
      expect(readImageFullyRendered([1, 2]), isFalse);
    });
  });
  group('readImageCardModel（:194-223 的七步判定）', () {
    ReadImageCardModel? model({
      String toolName = 'read_image',
      String args = '{"file_path":"/sdcard/a.png"}',
      bool isError = false,
      bool settled = true,
      Object? content,
      Object? meta,
      String? parentCallId,
    }) =>
        readImageCardModel(
          toolName: toolName,
          argsJson: args,
          isError: isError,
          settled: settled,
          content: content ?? _content(),
          meta: meta,
          parentCallId: parentCallId,
        );

    test('happy path：meta.path 优先，图 / extraText 齐备', () {
      final m = model(meta: {'path': '/workspace/a.png'}, content: _content(extra: 'note'));
      expect(m, isNotNull);
      expect(m!.path, '/workspace/a.png');
      expect(m.images.single.width, 640);
      expect(m.extraText, 'note');
    });

    test('运行中（未结算）不出卡', () {
      expect(model(settled: false), isNull);
    });

    test('失败调用不出卡', () {
      expect(model(isError: true, meta: {'path': '/a.png'}), isNull);
    });

    test('不是 read_image 不出卡', () {
      expect(model(toolName: 'read', meta: {'path': '/a.png'}), isNull);
    });

    test('file_path 空串或非字符串不出卡', () {
      expect(model(args: '{"file_path":"   "}', meta: {'path': '/a.png'}), isNull);
      expect(model(args: '{"file_path":1}', meta: {'path': '/a.png'}), isNull);
      expect(model(args: 'not json', meta: {'path': '/a.png'}), isNull);
    });

    test('根调用且 meta 缺 path：放弃（不拿作者自填的 file_path 冒充）', () {
      expect(model(), isNull);
      expect(model(meta: {'path': ''}), isNull);
    });

    test('嵌套调用没有 meta：退回参数里的 file_path', () {
      final m = model(parentCallId: 'outer-1');
      expect(m?.path, '/sdcard/a.png');
    });

    test('内容里有本卡不渲染的块：整卡放弃', () {
      expect(
        model(meta: {'path': '/a.png'}, content: [
          {'type': 'reasoning', 'text': 'r'},
        ]),
        isNull,
      );
    });

    test('没有 image 块：放弃', () {
      expect(model(meta: {'path': '/a.png'}, content: _content(withImage: false)), isNull);
    });

    test('缺信封文本块：放弃（不是良构的读图结果）', () {
      expect(model(meta: {'path': '/a.png'}, content: _content(withEnvelope: false)), isNull);
    });
  });

  group('readImageSizeLine（ToolRow.tsx:377-386 + locales.ts:330-331）', () {
    test('普通图：宽x高px，字节 字节', () {
      expect(
        readImageSizeLine(
          const ReadImageAttachment(
            attachmentId: 'a',
            mediaType: 'image/png',
            bytes: 2048,
            width: 640,
            height: 480,
          ),
        ),
        '640x480px，2048 字节',
      );
    });

    test('降采样图：带「由 原宽x原高 px 缩小」', () {
      expect(
        readImageSizeLine(
          const ReadImageAttachment(
            attachmentId: 'a',
            mediaType: 'image/jpeg',
            bytes: 1024,
            width: 200,
            height: 150,
            originalWidth: 800,
            originalHeight: 600,
          ),
        ),
        '200x150px（由 800x600px 缩小），1024 字节',
      );
    });

    test('只有一边原始尺寸时不算降采样', () {
      const image = ReadImageAttachment(
        attachmentId: 'a',
        mediaType: 'image/png',
        bytes: 10,
        width: 20,
        height: 30,
        originalWidth: 40,
      );
      expect(readImageSizeLine(image), '20x30px，10 字节');
    });
  });

  group('readImageSpec / providerOf（附件截图插槽缺席时的形态）', () {
    const image = ReadImageAttachment(
      attachmentId: 'a',
      mediaType: 'image/png',
      bytes: 10,
      width: 20,
      height: 30,
    );

    test('没有图源（内核无附件存储）时不出画廊单元', () {
      expect(readImageSpec(image), isNull);
    });
  });
}