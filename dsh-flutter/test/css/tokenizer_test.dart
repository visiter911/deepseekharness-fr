/// CSS 词法分析器单测。
///
/// 覆盖：注释丢弃、字符串与转义、数字/单位/百分比、颜色与普通 hash、
/// 标识符与函数名、标点、at-rule 名、行列号与源码区间。
library;

import 'package:dsh_flutter/css/tokenizer.dart';
import 'package:test/test.dart';

List<CssToken> _tokens(String source) =>
    CssTokenizer(source).tokenize().where((token) => !token.isEof).toList();

void main() {
  group('注释', () {
    test('块注释被丢弃', () {
      final tokens = _tokens('/* leading */ a /* mid */ b');
      expect(tokens.length, 2);
      expect(tokens[0].text, 'a');
      expect(tokens[1].text, 'b');
    });

    test('跨行注释整体丢弃', () {
      final tokens = _tokens('a\n/* line1\n line2 */\nb');
      expect(tokens.map((token) => token.text).toList(), <String>['a', 'b']);
    });

    test('注释里的标记不会被当作 token', () {
      final tokens = _tokens('/* { .class #id */ x');
      expect(tokens.length, 1);
      expect(tokens.single.text, 'x');
    });
  });

  group('字符串', () {
    test('双引号字符串保留内容并去掉引号', () {
      final token = _tokens('"hello world"').single;
      expect(token.type, CssTokenType.string);
      expect(token.text, 'hello world');
      expect(token.raw, '"hello world"');
    });

    test('单引号字符串', () {
      expect(_tokens("'a b'").single.text, 'a b');
    });

    test('反斜杠转义引号', () {
      final token = _tokens(r'"a\"b"').single;
      expect(token.type, CssTokenType.string);
      expect(token.text, 'a"b');
    });

    test('反斜杠转义反斜杠', () {
      expect(_tokens(r"'a\\b'").single.text, r'a\b');
    });

    test('十六进制转义解码为字符', () {
      expect(_tokens(r"'a\41 b'").single.text, 'aAb');
    });
  });

  group('数字与单位', () {
    test('12px 是尺寸 token', () {
      final token = _tokens('12px').single;
      expect(token.type, CssTokenType.dimension);
      expect(token.number, 12);
      expect(token.unit, 'px');
    });

    test('1.5em 是尺寸 token', () {
      final token = _tokens('1.5em').single;
      expect(token.number, 1.5);
      expect(token.unit, 'em');
    });

    test('.5rem 省略整数部分', () {
      final token = _tokens('.5rem').single;
      expect(token.type, CssTokenType.dimension);
      expect(token.number, 0.5);
      expect(token.unit, 'rem');
    });

    test('50% 是百分比', () {
      final token = _tokens('50%').single;
      expect(token.type, CssTokenType.percentage);
      expect(token.number, 50);
      expect(token.unit, '%');
    });

    test('0 是裸数字', () {
      final token = _tokens('0').single;
      expect(token.type, CssTokenType.number);
      expect(token.number, 0);
      expect(token.unit, isNull);
    });

    test('负数与时间单位', () {
      final token = _tokens('-3.5s').single;
      expect(token.type, CssTokenType.dimension);
      expect(token.number, -3.5);
      expect(token.unit, 's');
    });

    test('科学计数法', () {
      expect(_tokens('1e3').single.number, 1000);
    });

    test('无单位的负数仍是数字', () {
      expect(_tokens('-2').single.type, CssTokenType.number);
    });
  });

  group('颜色与 hash', () {
    test('#fff 是 3 位颜色', () {
      final token = _tokens('#fff').single;
      expect(token.type, CssTokenType.color);
      expect(token.text, '#fff');
    });

    test('#ffffff 是 6 位颜色', () {
      expect(_tokens('#ffffff').single.type, CssTokenType.color);
    });

    test('#ffffffff 是 8 位颜色', () {
      expect(_tokens('#ffffffff').single.type, CssTokenType.color);
    });

    test('#root 是普通 hash', () {
      final token = _tokens('#root').single;
      expect(token.type, CssTokenType.hash);
      expect(token.text, '#root');
    });

    test('#12345 位数非法仍为普通 hash', () {
      expect(_tokens('#12345').single.type, CssTokenType.hash);
    });
  });

  group('标识符与函数', () {
    test('函数名吞掉左括号', () {
      final tokens = _tokens('calc(1px + 2px)');
      expect(tokens.first.type, CssTokenType.function);
      expect(tokens.first.text, 'calc');
      expect(tokens.last.isPunctuation(')'), isTrue);
    });

    test('var( 与 rgba( 都是函数', () {
      final tokens = _tokens(r'var(--x) rgba(0, 0, 0, .5)');
      expect(tokens[0].type, CssTokenType.function);
      expect(tokens[0].text, 'var');
      expect(tokens.where((token) => token.type == CssTokenType.function).length, 2);
    });

    test('自定义属性名以两个连字符开头', () {
      expect(_tokens('--dsw-alias-bg-base').single.text, '--dsw-alias-bg-base');
    });

    test('供应商前缀标识符', () {
      expect(_tokens('-webkit-box').single.text, '-webkit-box');
    });

    test('属性名中的连字符', () {
      expect(_tokens('border-inline').single.text, 'border-inline');
    });
  });

  group('标点', () {
    test('常见标点逐个成 token', () {
      final tokens = _tokens('{}() :; , > + ~ *');
      final values = tokens
          .where((token) => token.type == CssTokenType.punctuation)
          .map((token) => token.text)
          .toList();
      expect(values, containsAll(<String>['{', '}', '(', ')', ':', ';', ',', '>', '+', '~', '*']));
    });

    test('方括号与等号', () {
      final values = _tokens('[data-x="y"]')
          .where((token) => token.type == CssTokenType.punctuation)
          .map((token) => token.text);
      expect(values, <String>['[', '=', ']']);
    });

    test('感叹号', () {
      expect(_tokens('!important').first.isPunctuation('!'), isTrue);
    });
  });

  group('at-rule 名', () {
    test('@media 的 text 不含 @', () {
      final token = _tokens('@media').single;
      expect(token.type, CssTokenType.atKeyword);
      expect(token.text, 'media');
      expect(token.raw, '@media');
    });

    test('@keyframes 与前缀变体', () {
      expect(_tokens('@keyframes').single.text, 'keyframes');
      expect(_tokens('@-webkit-keyframes').single.text, '-webkit-keyframes');
    });
  });

  group('位置信息', () {
    test('行列号 1 基', () {
      final tokens = _tokens('a\n  b');
      expect(tokens[0].line, 1);
      expect(tokens[0].column, 1);
      expect(tokens[1].line, 2);
      expect(tokens[1].column, 3);
    });

    test('源码区间可还原原文', () {
      const source = 'color: red;';
      final tokens = _tokens(source);
      for (final token in tokens) {
        expect(source.substring(token.start, token.end), token.raw);
      }
    });

    test('末尾一定有 eof', () {
      final tokens = CssTokenizer('a').tokenize();
      expect(tokens.last.type, CssTokenType.eof);
    });
  });
}
