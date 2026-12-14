/// CSS 语法分析器单测。
///
/// 覆盖：普通规则、逗号选择器、@media、@container、@keyframes（只解析不实现）、
/// CSS Nesting 展开、:root 变量、!important、注释、@import、嵌套 at-rule，
/// 以及两个真实 CSS fixture 的完整解析。
library;

import 'dart:io';

import 'package:dsh_flutter/css/parser.dart';
import 'package:test/test.dart';

CssStyleSheet _parse(String css) => CssParser(css).parse();

String _fixture(String name) => File('test/fixtures/css/$name').readAsStringSync();

void main() {
  group('普通规则', () {
    test('单条规则与声明', () {
      final sheet = _parse('.a { color: red; margin: 0 }');
      expect(sheet.rules.length, 1);
      expect(sheet.rules.single.declarations['color'], 'red');
      expect(sheet.rules.single.declarations['margin'], '0');
    });

    test('逗号选择器列表解析成多个选择器', () {
      final sheet = _parse('.a, .a .b { color: red }');
      final selectors = sheet.rules.single.selectors;
      expect(selectors.length, 2);
      expect(selectors[0].text, '.a');
      expect(selectors[1].text, '.a .b');
    });

    test('声明值保留原始字符串', () {
      final sheet = _parse(".a { background: url(a.png) no-repeat; width: calc(100% - 2 * 8px) }");
      final declarations = sheet.rules.single.declarations;
      expect(declarations['background'], 'url(a.png) no-repeat');
      expect(declarations['width'], 'calc(100% - 2 * 8px)');
    });

    test('相邻顶层规则不会被当成嵌套', () {
      final sheet = _parse('.a { color: red; }\n.b { color: blue; }');
      expect(sheet.rules.length, 2);
      expect(sheet.rules[0].selector!.text, '.a');
      expect(sheet.rules[1].selector!.text, '.b');
    });

    test('无分号结尾的最后一条声明', () {
      final sheet = _parse('.a { color: red }');
      expect(sheet.rules.single.declarations['color'], 'red');
    });

    test('空规则不产出规则', () {
      final sheet = _parse('.a { }\n.b { color: blue }');
      expect(sheet.rules.length, 1);
      expect(sheet.rules.single.selector!.text, '.b');
    });

    test('注释被丢弃', () {
      final sheet = _parse('.a { /* note */ color: red; }');
      expect(sheet.rules.single.declarations, <String, String>{'color': 'red'});
    });

    test('id 选择器规则', () {
      final sheet = _parse('#app .x { color: red }');
      expect(sheet.rules.single.selector!.specificity.toString(), '(1, 1, 0)');
    });
  });

  group('@media 与 @container', () {
    test('@media 规则带上包裹条件', () {
      final sheet = _parse('@media (max-width: 767px) { .x { color: blue } }');
      expect(sheet.rules.length, 1);
      final rule = sheet.rules.single;
      expect(rule.atRule, isNotNull);
      expect(rule.atRule!.name, 'media');
      expect(rule.atRule!.prelude, '(max-width: 767px)');
      expect(rule.atRule!.isMedia, isTrue);
    });

    test('@media 内多条规则', () {
      final sheet = _parse('@media (hover: hover) { .a:hover { color: red } .b { color: blue } }');
      expect(sheet.rules.length, 2);
      expect(sheet.rules.every((rule) => rule.atRule?.name == 'media'), isTrue);
    });

    test('@container 名字与条件', () {
      final sheet = _parse('@container model-row (max-width: 440px) { .x { color: blue } }');
      final atRule = sheet.rules.single.atRule!;
      expect(atRule.name, 'container');
      expect(atRule.isContainer, isTrue);
      expect(atRule.prelude, 'model-row (max-width: 440px)');
    });

    test('嵌套 @media 取最内层', () {
      final sheet = _parse('@media (min-width: 1px) { @media (max-width: 2px) { .a { color: red } } }');
      expect(sheet.rules.single.atRule!.prelude, '(max-width: 2px)');
    });

    test('@supports 也是分组 at-rule', () {
      final sheet = _parse('@supports (display: grid) { .a { display: grid } }');
      expect(sheet.rules.single.atRule!.name, 'supports');
    });

    test('@media 之外的规则 atRule 为 null', () {
      final sheet = _parse('.a { color: red }');
      expect(sheet.rules.single.atRule, isNull);
    });
  });

  group('@keyframes', () {
    test('关键帧被存储', () {
      final sheet = _parse('@keyframes spin { from { opacity: 0 } to { opacity: 1 } }');
      expect(sheet.keyframes.length, 1);
      expect(sheet.keyframes.single.name, 'spin');
      expect(sheet.keyframes.single.frames.length, 2);
      expect(sheet.keyframes.single.frames.first.selector, 'from');
      expect(sheet.keyframes.single.frames.last.declarations['opacity'], '1');
    });

    test('百分比关键帧', () {
      final sheet = _parse('@keyframes fade { 0% { opacity: 0 } 50% { opacity: .5 } 100% { opacity: 1 } }');
      expect(sheet.keyframes.single.frames.length, 3);
      expect(sheet.keyframes.single.frames[1].selector, '50%');
    });

    test('@keyframes 不产出普通规则', () {
      final sheet = _parse('@keyframes spin { from { opacity: 0 } to { opacity: 1 } }');
      expect(sheet.rules, isEmpty);
      expect(sheet.keyframesNamed('spin'), isNotNull);
    });

    test('带前缀的 @-webkit-keyframes', () {
      final sheet = _parse('@-webkit-keyframes spin { from { opacity: 0 } }');
      expect(sheet.keyframes.single.name, 'spin');
    });
  });

  group('CSS Nesting', () {
    test('&:hover 展开为独立规则', () {
      final sheet = _parse('.a { color: red; &:hover { color: blue } }');
      expect(sheet.rules.length, 2);
      expect(sheet.rules[0].selector!.text, '.a');
      expect(sheet.rules[1].selector!.text, '.a:hover');
      expect(sheet.rules[1].declarations['color'], 'blue');
    });

    test('嵌套类型选择器展开为后代', () {
      final sheet = _parse('.a { color: red; .b { color: green } }');
      expect(sheet.rules.map((rule) => rule.selector!.text).toList(), <String>['.a', '.a .b']);
    });

    test('嵌套 @media 继承父选择器', () {
      final sheet = _parse('.a { color: red; @media (max-width: 100px) { color: pink } }');
      final mediaRule = sheet.rules.firstWhere((rule) => rule.atRule != null);
      expect(mediaRule.selector!.text, '.a');
      expect(mediaRule.atRule!.name, 'media');
      expect(mediaRule.declarations['color'], 'pink');
    });

    test('父规则声明不被嵌套块污染', () {
      final sheet = _parse('.a { color: red; .b { color: green } }');
      expect(sheet.rules.first.declarations, <String, String>{'color': 'red'});
    });
  });

  group('变量与 !important', () {
    test(':root 自定义属性进入 variables', () {
      final sheet = _parse(':root { --x: 1px; --y: 2px; color: red }');
      expect(sheet.variables['--x'], '1px');
      expect(sheet.variables['--y'], '2px');
      expect(sheet.variables.containsKey('color'), isFalse);
    });

    test('body 上的自定义属性也收集', () {
      final sheet = _parse('body { --z: 3px }');
      expect(sheet.variables['--z'], '3px');
    });

    test('!important 被标记并去掉', () {
      final sheet = _parse('.a { color: red !important; margin: 0 }');
      final rule = sheet.rules.single;
      expect(rule.declarations['color'], 'red');
      expect(rule.importantProperties, contains('color'));
      expect(rule.importantProperties.contains('margin'), isFalse);
    });
  });

  group('其它语法', () {
    test('@import 记录地址', () {
      final sheet = _parse('@import "foo.css";\n.a { color: red }');
      expect(sheet.imports, <String>['foo.css']);
      expect(sheet.rules.length, 1);
    });

    test('未知 at-rule 记录但不影响后续规则', () {
      final sheet = _parse('@font-face { font-family: x }\n.a { color: red }');
      expect(sheet.atRules.single.name, 'font-face');
      expect(sheet.rules.single.declarations['color'], 'red');
    });

    test('不规则输入不抛异常', () {
      expect(() => _parse('.a { color: '), returnsNormally);
      expect(() => _parse('}}};;;'), returnsNormally);
      expect(() => _parse(''), returnsNormally);
      expect(_parse('').rules, isEmpty);
    });
  });

  group('真实 CSS fixture', () {
    test('design-platform.css 完整解析', () {
      final sheet = _parse(_fixture('design-platform.css'));
      expect(sheet.rules.isNotEmpty, isTrue);
      expect(sheet.rules.length, greaterThan(0));
      expect(sheet.variables.isNotEmpty, isTrue);
      expect(sheet.rules.every((rule) => rule.declarations.isNotEmpty), isTrue);
      expect(sheet.variables['--dsw-static-blue-500'], 'rgb(59, 130, 246)');
    });

    test('SettingsRoot.module.css 完整解析', () {
      final sheet = _parse(_fixture('SettingsRoot.module.css'));
      expect(sheet.rules.length, greaterThan(0));
      expect(sheet.rules.length, greaterThanOrEqualTo(20));
      final withAtRule = sheet.rules.where((rule) => rule.atRule != null).length;
      expect(withAtRule, greaterThan(0));
      expect(sheet.rules.every((rule) => rule.declarations.isNotEmpty), isTrue);
    });

    test('SettingsRoot 的 :global 选择器可解析', () {
      final sheet = _parse(_fixture('SettingsRoot.module.css'));
      final globals = sheet.rules.where(
        (rule) => rule.selectors.any((selector) => selector.text.contains(':global(')),
      );
      expect(globals.isNotEmpty, isTrue);
      for (final rule in globals) {
        expect(rule.selectors.every((selector) => selector.steps.length == 2), isTrue);
      }
    });
  });
}
