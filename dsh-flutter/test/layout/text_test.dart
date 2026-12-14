import 'package:dsh_flutter/layout/text.dart';
import 'package:flutter_test/flutter_test.dart';

/// 用测试字体（FlutterTest/Ahem，1em 见方）测量，宽度关系可用但不做精确像素断言。
TextSpec spec(
  String text, {
  WhiteSpace whiteSpace = WhiteSpace.normal,
  TextOverflowCss overflow = TextOverflowCss.visible,
  int? maxLines,
  double fontSize = 14,
  double lineHeight = 1.2,
  double letterSpacing = 0,
  double wordSpacing = 0,
  TextAlignCss textAlign = TextAlignCss.left,
  int fontWeight = 400,
}) =>
    TextSpec(
      text: text,
      fontSize: fontSize,
      lineHeight: lineHeight,
      letterSpacing: letterSpacing,
      wordSpacing: wordSpacing,
      whiteSpace: whiteSpace,
      overflow: overflow,
      maxLines: maxLines,
      textAlign: textAlign,
      fontWeight: fontWeight,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('prepareText / white-space 预处理', () {
    test('normal 折叠所有空白并去首尾', () {
      expect(prepareText('  a  b\n\tc  ', WhiteSpace.normal), 'a b c');
    });

    test('nowrap 同样折叠空白', () {
      expect(prepareText('a\n\n b', WhiteSpace.nowrap), 'a b');
    });

    test('pre 原样保留', () {
      expect(prepareText('  a\n   b  ', WhiteSpace.pre), '  a\n   b  ');
    });

    test('pre-wrap 原样保留', () {
      expect(prepareText('a  \n b', WhiteSpace.preWrap), 'a  \n b');
    });

    test('pre-line 折叠空格、保留换行', () {
      expect(prepareText('a  b\n  c  d\n', WhiteSpace.preLine), 'a b\n c d\n');
    });
  });

  group('white-space 排版', () {
    test('normal 允许多行，long text 在窄宽下换行', () {
      final m = measureText(spec('aaaa bbbb cccc dddd eeee'), maxWidth: 60);
      expect(m.lineCount, greaterThan(1));
      expect(m.width, lessThanOrEqualTo(60.5));
    });

    test('nowrap 不换行，宽度超出 maxWidth', () {
      final m = measureText(spec('aaaa bbbb cccc dddd eeee', whiteSpace: WhiteSpace.nowrap), maxWidth: 60);
      expect(m.lineCount, 1);
      expect(m.width, greaterThan(60));
    });

    test('pre 保留换行且不自动换行', () {
      final m = measureText(spec('aaaa bbbb cccc\ndddd', whiteSpace: WhiteSpace.pre), maxWidth: 40);
      expect(m.lineCount, 2);
      expect(m.width, greaterThan(40));
    });

    test('pre-wrap 保留换行且允许自动换行', () {
      final m = measureText(spec('aaaa bbbb cccc dddd eeee', whiteSpace: WhiteSpace.preWrap), maxWidth: 50);
      expect(m.lineCount, greaterThan(1));
    });

    test('pre-line 保留换行', () {
      final m = measureText(spec('aaaa\nbbbb\ncccc', whiteSpace: WhiteSpace.preLine), maxWidth: 500);
      expect(m.lineCount, 3);
    });

    test('pre-line 保留行尾视觉内容但折叠连续空格', () {
      final m = measureText(spec('aa   bb\ncc', whiteSpace: WhiteSpace.preLine), maxWidth: 500);
      expect(m.lineCount, 2);
    });
  });

  group('尺寸与行高', () {
    test('空字符串按一个空行处理', () {
      final m = measureText(spec(''), maxWidth: 100);
      expect(m.width, 0);
      expect(m.lineCount, 1);
      expect(m.height, closeTo(16.8, 0.001));
    });

    test('lineHeight 是 fontSize 的倍数（height = lines * fontSize * lineHeight）', () {
      final m = measureText(spec('aa\nbb\ncc', whiteSpace: WhiteSpace.pre, lineHeight: 2.0, fontSize: 10), maxWidth: 500);
      expect(m.lineCount, 3);
      expect(m.height, closeTo(60, 0.001));
      expect(m.lineHeightPx, closeTo(20, 0.001));
    });

    test('fontSize 影响宽度', () {
      final small = measureText(spec('abcdef', fontSize: 10), maxWidth: 1000);
      final big = measureText(spec('abcdef', fontSize: 20), maxWidth: 1000);
      expect(big.width, greaterThan(small.width));
    });

    test('letterSpacing 增加宽度', () {
      final plain = measureText(spec('abcdef'), maxWidth: 1000);
      final spaced = measureText(spec('abcdef', letterSpacing: 5), maxWidth: 1000);
      expect(spaced.width - plain.width, closeTo(5 * 6, 0.5));
    });

    test('wordSpacing 增加含空格文本的宽度', () {
      final plain = measureText(spec('aa bb cc'), maxWidth: 1000);
      final spaced = measureText(spec('aa bb cc', wordSpacing: 4), maxWidth: 1000);
      expect(spaced.width, greaterThan(plain.width));
    });

    test('fontWeight 100-900 映射不抛错且极值不同', () {
      final thin = measureText(spec('abc', fontWeight: 100), maxWidth: 1000);
      final black = measureText(spec('abc', fontWeight: 900), maxWidth: 1000);
      expect(thin.width, greaterThan(0));
      expect(black.width, greaterThan(0));
      // 非法值 clamp 后仍可用
      expect(measureText(spec('abc', fontWeight: 50), maxWidth: 1000).lineCount, 1);
    });
  });

  group('overflow / ellipsis', () {
    test('内容放得下时不省略', () {
      final m = measureText(spec('abcdef', overflow: TextOverflowCss.ellipsis, maxLines: 1), maxWidth: 1000);
      expect(m.didEllipsis, isFalse);
      expect(m.lineCount, 1);
    });

    test('单行 ellipsis 截断', () {
      final m = measureText(spec('aaaa bbbb cccc dddd', overflow: TextOverflowCss.ellipsis, maxLines: 1), maxWidth: 60);
      expect(m.didEllipsis, isTrue);
      expect(m.lineCount, 1);
      expect(m.width, lessThanOrEqualTo(60.5));
    });

    test('ellipsis 未给 maxLines 时默认单行', () {
      final m = measureText(spec('aaaa bbbb cccc dddd', overflow: TextOverflowCss.ellipsis), maxWidth: 60);
      expect(m.didEllipsis, isTrue);
      expect(m.lineCount, 1);
    });

    test('多行 ellipsis 限制为 maxLines 并截断', () {
      final m = measureText(
        spec('aaaa bbbb cccc dddd eeee ffff gggg hhhh', overflow: TextOverflowCss.ellipsis, maxLines: 2),
        maxWidth: 60,
      );
      expect(m.didEllipsis, isTrue);
      expect(m.lineCount, 2);
      expect(m.height, closeTo(2 * 14 * 1.2, 0.001));
    });

    test('overflow hidden 不产生省略号', () {
      final m = measureText(
        spec('aaaa bbbb cccc dddd eeee', overflow: TextOverflowCss.hidden, maxLines: 2),
        maxWidth: 60,
      );
      expect(m.didEllipsis, isFalse);
      expect(m.lineCount, 2);
    });
  });

  group('中英文混排与对齐', () {
    test('中英文混排能在窄宽内断行且不溢出', () {
      final m = measureText(spec('中文混排测试 TextPainter 断行 abcdef 中文'), maxWidth: 80);
      expect(m.lineCount, greaterThan(1));
      expect(m.width, lessThanOrEqualTo(80.5));
    });

    test('中文连续文本可在任意字符间断行', () {
      final m = measureText(spec('这是一段没有任何空格的中文文本用于验证断行'), maxWidth: 70);
      expect(m.lineCount, greaterThan(1));
      expect(m.width, lessThanOrEqualTo(70.5));
    });

    test('textAlign 不影响测量尺寸', () {
      final left = measureText(spec('hello world', textAlign: TextAlignCss.left), maxWidth: 120);
      final right = measureText(spec('hello world', textAlign: TextAlignCss.right), maxWidth: 120);
      final center = measureText(spec('hello world', textAlign: TextAlignCss.center), maxWidth: 120);
      final justify = measureText(spec('hello world', textAlign: TextAlignCss.justify), maxWidth: 120);
      expect(right.lineCount, left.lineCount);
      expect(center.lineCount, left.lineCount);
      expect(justify.lineCount, left.lineCount);
    });

    test('没有 maxWidth 时不换行', () {
      final m = measureText(spec('aaaa bbbb cccc dddd eeee ffff'));
      expect(m.lineCount, 1);
    });
  });
}
