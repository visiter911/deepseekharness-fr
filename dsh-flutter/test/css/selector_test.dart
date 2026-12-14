/// CSS 选择器解析与匹配单测。
///
/// 覆盖：类/多类/后代/子/兄弟组合器、伪元素、状态伪类、结构伪类、:not/:is/:where、
/// 属性选择器各种运算符、标签与 id、specificity 三元组、ElementPath 匹配与排序。
library;

import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/css/selector.dart';
import 'package:test/test.dart';

CssSelector parse(String source) {
  final selector = CssSelector.parse(source);
  expect(selector, isNotNull, reason: 'should parse: $source');
  return selector!;
}

ElementPath el(
  String tag, {
  String? id,
  Set<String> classes = const <String>{},
  Map<String, String> attributes = const <String, String>{},
  ElementPath? parent,
  ElementPath? previousSibling,
  int index = 0,
  int siblingCount = 1,
}) =>
    ElementPath(
      tag: tag,
      id: id,
      classes: classes,
      attributes: attributes,
      parent: parent,
      previousSibling: previousSibling,
      index: index,
      siblingCount: siblingCount,
    );

void main() {
  group('解析', () {
    test('.class', () {
      final selector = parse('.a');
      expect(selector.steps.length, 1);
      expect(selector.steps.single.compound.classes, <String>['a']);
    });

    test('.a.b 同时有', () {
      final selector = parse('.a.b');
      expect(selector.steps.single.compound.classes, <String>['a', 'b']);
      expect(selector.specificity.toString(), '(0, 2, 0)');
    });

    test('.a .b 后代', () {
      final selector = parse('.a .b');
      expect(selector.steps.length, 2);
      expect(selector.steps[1].combinator, CssCombinator.descendant);
    });

    test('.a > .b 子', () {
      final selector = parse('.a > .b');
      expect(selector.steps[1].combinator, CssCombinator.child);
    });

    test('+ 与 ~ 兄弟组合器', () {
      expect(parse('.a + .b').steps[1].combinator, CssCombinator.adjacent);
      expect(parse('.a ~ .b').steps[1].combinator, CssCombinator.sibling);
    });

    test('标签选择器', () {
      final selector = parse('div');
      expect(selector.steps.single.compound.tag, 'div');
      expect(selector.specificity.toString(), '(0, 0, 1)');
    });

    test('标签 + 类 + id', () {
      final selector = parse('button#ok.primary');
      final compound = selector.steps.single.compound;
      expect(compound.tag, 'button');
      expect(compound.id, 'ok');
      expect(compound.classes, <String>['primary']);
      expect(selector.specificity.toString(), '(1, 1, 1)');
    });

    test('::before 与 ::after 标记为伪元素', () {
      expect(parse('a::before').pseudoElement, 'before');
      expect(parse('a::after').pseudoElement, 'after');
      expect(parse('a').pseudoElement, isNull);
    });

    test('单冒号伪元素也识别', () {
      expect(parse('a:before').pseudoElement, 'before');
    });

    test('通用选择器 *', () {
      final selector = parse('*');
      expect(selector.steps.single.compound.isUniversal, isTrue);
      expect(selector.specificity.toString(), '(0, 0, 0)');
    });

    test('逗号列表', () {
      expect(CssSelector.parseList('.a, .b, .c').length, 3);
      expect(CssSelector.parseList(':is(.a, .b), .c').length, 2);
    });

    test('非法选择器返回 null', () {
      expect(CssSelector.parse(''), isNull);
      expect(CssSelector.parse('.a >'), isNull);
      expect(CssSelector.parse('..a'), isNull);
    });
  });

  group('属性选择器', () {
    test('[data-x] 存在', () {
      final selector = parse('[data-x]');
      final attribute = selector.steps.single.compound.attributes.single;
      expect(attribute.name, 'data-x');
      expect(attribute.operator, AttributeOperator.exists);
      expect(selector.specificity.toString(), '(0, 1, 0)');
    });

    test('[data-x="y"] 等于', () {
      final attribute = parse('[data-x="y"]').steps.single.compound.attributes.single;
      expect(attribute.operator, AttributeOperator.equals);
      expect(attribute.value, 'y');
    });

    test('其它运算符', () {
      expect(
        parse('[a~="b"]').steps.single.compound.attributes.single.operator,
        AttributeOperator.includes,
      );
      expect(
        parse('[a|="b"]').steps.single.compound.attributes.single.operator,
        AttributeOperator.dashMatch,
      );
      expect(
        parse('[a^="b"]').steps.single.compound.attributes.single.operator,
        AttributeOperator.prefix,
      );
      expect(
        parse(r'[a$="b"]').steps.single.compound.attributes.single.operator,
        AttributeOperator.suffix,
      );
      expect(
        parse('[a*="b"]').steps.single.compound.attributes.single.operator,
        AttributeOperator.substring,
      );
    });

    test('i 标志大小写不敏感', () {
      final selector = parse('[data-x="Y" i]');
      final attribute = selector.steps.single.compound.attributes.single;
      expect(attribute.ignoreCase, isTrue);
      expect(
        selector.matches(el('div', attributes: <String, String>{'data-x': 'y'})),
        isTrue,
      );
    });
  });

  group('伪类', () {
    test('状态伪类只在状态集合命中时匹配', () {
      final selector = parse('.a:hover');
      expect(selector.matches(el('div', classes: <String>{'a'}, )), isFalse);
      expect(
        selector.matches(el('div', classes: <String>{'a'}), states: <String>{'hover'}),
        isTrue,
      );
    });

    test(':focus / :active / :disabled 都是状态伪类', () {
      for (final state in <String>['focus', 'active', 'disabled']) {
        final selector = parse(':$state');
        expect(selector.matches(el('button'), states: <String>{state}), isTrue);
      }
    });

    test('disabled 属性也视为 :disabled', () {
      expect(parse(':disabled').matches(el('button', attributes: <String, String>{'disabled': ''})), isTrue);
    });

    test(':first-child / :last-child', () {
      expect(parse(':first-child').matches(el('li', index: 0, siblingCount: 3)), isTrue);
      expect(parse(':first-child').matches(el('li', index: 1, siblingCount: 3)), isFalse);
      expect(parse(':last-child').matches(el('li', index: 2, siblingCount: 3)), isTrue);
    });

    test(':not(.x)', () {
      final selector = parse(':not(.x)');
      expect(selector.matches(el('div', classes: <String>{'x'})), isFalse);
      expect(selector.matches(el('div', classes: <String>{'y'})), isTrue);
    });

    test(':is() 与 :where() 的 specificity 差异', () {
      expect(parse(':is(.a, #b)').specificity.toString(), '(1, 0, 0)');
      expect(parse(':where(.a, #b)').specificity.toString(), '(0, 0, 0)');
    });
  });

  group('specificity', () {
    test('id/类/类型三元组', () {
      expect(parse('#a .b c').specificity.toString(), '(1, 1, 1)');
    });

    test('伪元素计入 typeCount', () {
      expect(parse('.a::before').specificity.toString(), '(0, 1, 1)');
    });

    test(':not 取内部最大值', () {
      expect(parse('div:not(.a)').specificity.toString(), '(0, 1, 1)');
      expect(parse(':not(#x)').specificity.toString(), '(1, 0, 0)');
    });

    test('比较排序', () {
      final low = parse('.a').specificity;
      final mid = parse('.a.b').specificity;
      final high = parse('#x').specificity;
      expect(low.compareTo(mid), lessThan(0));
      expect(mid.compareTo(high), lessThan(0));
      expect(high.compareTo(high), 0);
      expect(low.value, lessThan(high.value));
    });
  });

  group('匹配', () {
    test('后代匹配', () {
      final html = el('html');
      final body = el('body', parent: html);
      final target = el('div', classes: <String>{'b'}, parent: body);
      final selector = parse('.a .b');
      final inner = el('div', classes: <String>{'a'});
      final deeper = el('div', classes: <String>{'b'}, parent: el('section', parent: inner));
      expect(selector.matches(target), isFalse);
      expect(selector.matches(deeper), isTrue);
    });

    test('子组合器不匹配孙子', () {
      final selector = parse('.a > .b');
      final parent = el('div', classes: <String>{'a'});
      final child = el('div', classes: <String>{'b'}, parent: parent);
      final grandChild = el('div', classes: <String>{'b'}, parent: el('div', parent: parent));
      expect(selector.matches(child), isTrue);
      expect(selector.matches(grandChild), isFalse);
    });

    test('相邻兄弟 +', () {
      final first = el('li', classes: <String>{'a'});
      final second = el('li', classes: <String>{'b'}, previousSibling: first);
      expect(parse('.a + .b').matches(second), isTrue);
      expect(parse('.a + .c').matches(second), isFalse);
    });

    test('一般兄弟 ~', () {
      final first = el('li', classes: <String>{'a'});
      final middle = el('li', previousSibling: first);
      final last = el('li', classes: <String>{'b'}, previousSibling: middle);
      expect(parse('.a ~ .b').matches(last), isTrue);
    });

    test('属性存在与相等', () {
      final target = el('div', attributes: <String, String>{'data-x': 'y'});
      expect(parse('[data-x]').matches(target), isTrue);
      expect(parse('[data-x="y"]').matches(target), isTrue);
      expect(parse('[data-x="z"]').matches(target), isFalse);
      expect(parse('[data-missing]').matches(target), isFalse);
    });

    test('属性 ~= 与 |= 与 ^= 与 *=', () {
      final target = el('div', attributes: <String, String>{'class-list': 'a b c', 'lang': 'en-US', 'href': 'https://x/y.pdf'});
      expect(parse('[class-list~="b"]').matches(target), isTrue);
      expect(parse('[class-list~="d"]').matches(target), isFalse);
      expect(parse('[lang|="en"]').matches(target), isTrue);
      expect(parse('[href^="https"]').matches(target), isTrue);
      expect(parse(r'[href$=".pdf"]').matches(target), isTrue);
      expect(parse('[href*="x/y"]').matches(target), isTrue);
    });

    test('伪元素维度区分', () {
      final selector = parse('.a::before');
      expect(selector.matches(el('div', classes: <String>{'a'})), isFalse);
      expect(selector.matches(el('div', classes: <String>{'a'}), pseudo: 'before'), isTrue);
      expect(selector.matches(el('div', classes: <String>{'a'}), pseudo: 'after'), isFalse);
    });

    test('标签比较忽略大小写', () {
      expect(parse('DIV').matches(el('div')), isTrue);
    });
  });

  group('match 排序', () {
    test('按 specificity 升序返回，同分保持源码顺序', () {
      final sheet = CssParser('''
        .b { color: blue }
        #x { color: red }
        .a { color: green }
        div { color: black }
      ''').parse();
      final target = el('div', id: 'x', classes: <String>{'a', 'b'});
      final matched = match(sheet, target);
      expect(matched.length, 4);
      expect(matched.map((item) => item.rule.selector!.text).toList(),
          <String>['div', '.b', '.a', '#x']);
    });

    test('逗号列表每个选择器分别计入命中', () {
      final sheet = CssParser('.a, .b { color: red }').parse();
      final matched = match(sheet, el('div', classes: <String>{'a'}));
      expect(matched.length, 1);
      expect(matched.single.specificity.toString(), '(0, 1, 0)');
    });

    test('states 与 pseudo 透传', () {
      final sheet = CssParser('.a:hover { color: red } .a::before { color: blue }').parse();
      final hovered = match(sheet, el('div', classes: <String>{'a'}), states: <String>{'hover'});
      expect(hovered.length, 1);
      expect(hovered.single.declarations['color'], 'red');
      final before = match(sheet, el('div', classes: <String>{'a'}), pseudo: 'before');
      expect(before.length, 1);
      expect(before.single.declarations['color'], 'blue');
    });

    test('不匹配时返回空列表', () {
      final sheet = CssParser('.a { color: red }').parse();
      expect(match(sheet, el('div')), isEmpty);
    });

    test('MatchedDeclaration 暴露 atRule 与 sourceIndex', () {
      final sheet = CssParser('@media (max-width: 1px) { .a { color: red } }').parse();
      final matched = match(sheet, el('div', classes: <String>{'a'}));
      expect(matched.single.atRule!.name, 'media');
      expect(matched.single.sourceIndex, 0);
    });
  });
}