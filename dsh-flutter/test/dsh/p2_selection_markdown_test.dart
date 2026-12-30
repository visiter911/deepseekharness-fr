/// P2：选区 -> Markdown 序列化（上游 rc.1 #10914）。
///
/// 钉的是「用户在渲染文本上选中一段，引用/复制出去的是不是还原了结构的
/// Markdown」：整块选中还原代码围栏、标题、列表项、引用块；部分选中只给
/// 选中文字；找不到就原样返回（绝不丢内容）。
library;

import 'package:dsh_flutter/dsh/selection_markdown.dart';
import 'package:flutter_test/flutter_test.dart';

/// 把源码按块切开后的渲染文本（模拟 SelectableText 里能选到的东西）。
String renderedOf(String source) => joinRendered(parseMarkdownBlocks(source));

void main() {
  group('块解析：渲染文本口径', () {
    test('围栏代码块：正文原样、不折叠软换行', () {
      final blocks = parseMarkdownBlocks('```dart\nvoid main() {}\n```');
      expect(blocks, hasLength(1));
      expect(blocks.single.kind, MdBlockKind.fence);
      expect(blocks.single.rendered, 'void main() {}');
      expect(blocks.single.fenceLang, 'dart');
    });

    test('代码块保留末尾空行、语言与 meta 原样', () {
      final blocks = parseMarkdownBlocks('```ts title=\'a.ts\'\nx\n\n```');
      expect(blocks.single.fenceLang, 'ts');
      expect(blocks.single.fenceMeta, "title='a.ts'");
      expect(blocks.single.rendered, 'x\n');
    });

    test('段落：行内标记剥掉，软换行折成空格', () {
      final blocks = parseMarkdownBlocks('这是 **粗体** 和 `code()`\n第二行');
      expect(blocks.single.kind, MdBlockKind.paragraph);
      expect(blocks.single.rendered, '这是 粗体 和 code() 第二行');
    });

    test('标题 / 列表项 / 引用 / 分隔线各自成块', () {
      final blocks = parseMarkdownBlocks(
        '## 小标题\n\n- 第一项\n- 第二项\n\n> 引用内容\n\n---');
      expect(blocks.map((b) => b.kind).toList(), <MdBlockKind>[
        MdBlockKind.heading,
        MdBlockKind.listItem,
        MdBlockKind.listItem,
        MdBlockKind.blockquote,
        MdBlockKind.thematicBreak,
      ]);
      expect(blocks[0].headingDepth, 2);
      expect(blocks[0].rendered, '小标题');
      expect(blocks[1].listMarker, '-');
      expect(blocks[1].rendered, '第一项');
    });

    test('有序列表保留原始编号；嵌套用缩进层级', () {
      final blocks = parseMarkdownBlocks('3. 第三项\n  - 子项');
      expect(blocks[0].listMarker, '3.');
      expect(blocks[1].listMarker, '-');
      expect(blocks[1].indent, greaterThan(0));
    });
  });

  group('整块选中：还原结构', () {
    test('代码块 -> 带围栏（含语言与 meta）', () {
      const src = '前文\n\n```dart\nvoid main() {}\n```\n\n后文';
      final md = selectionToMarkdown(
        source: src,
        selection: 'void main() {}',
      );
      expect(md, '```dart\nvoid main() {}\n```');
    });

    test('标题 -> 带 # 号', () {
      const src = '## 小标题\n\n正文';
      expect(selectionToMarkdown(source: src, selection: '小标题'), '## 小标题');
    });

    test('列表项 -> 带标记与缩进', () {
      const src = '- 第一项\n- 第二项';
      expect(
        selectionToMarkdown(source: src, selection: '第二项'),
        '- 第二项',
      );
    });

    test('多块整选：代码块 + 标题 + 列表，用空行连接', () {
      const src = '## 标题\n\n```js\nconsole.log(1)\n```\n\n- 项';
      final full = renderedOf(src);
      final md = selectionToMarkdown(source: src, selection: full);
      expect(md, contains('## 标题'));
      expect(md, contains('```js'));
      expect(md, contains('- 项'));
    });

    test('代码块单行也带围栏（上游 lift single-line）', () {
      const src = '```\nx\n```';
      expect(selectionToMarkdown(source: src, selection: 'x'), '```\nx\n```');
    });
  });

  group('部分选中与兜底', () {
    test('段落局部：只给选中的文字', () {
      const src = '前半句子，后半句子';
      expect(
        selectionToMarkdown(source: src, selection: '后半句子'),
        '后半句子',
      );
    });

    test('选区与源码口径对不上：原样返回，绝不返回空串', () {
      const src = '原文';
      expect(
        selectionToMarkdown(source: src, selection: '完全不同的文字'),
        '完全不同的文字',
      );
    });

    test('空白选区返回空串', () {
      expect(selectionToMarkdown(source: 'x', selection: '   '), '');
    });
  });

  group('inlineToPlain（渲染文本还原）', () {
    test('行内代码、链接、粗斜体、转义', () {
      expect(inlineToPlain('这是 `a()` 和 **粗** 还有 *斜*'), '这是 a() 和 粗 还有 斜');
      expect(inlineToPlain('见 [文档](https://x) 了解'), '见 文档 了解');
      // 反斜杠转义：源码里的 \* 渲染成字面的星号。
      expect(inlineToPlain(r'\*不是斜体\*'), '*不是斜体*');
    });

    test('行内公式去掉美元定界符', () {
      expect(inlineToPlain(r'值为 $x^2$ 时'), '值为 x^2 时');
    });
  });

  group('纯文本入口（保留 Copy as plain text）', () {
    test('selectionToPlainText 不做结构还原', () {
      expect(selectionToPlainText('  a\r\nb  '), 'a\nb');
    });
  });
}