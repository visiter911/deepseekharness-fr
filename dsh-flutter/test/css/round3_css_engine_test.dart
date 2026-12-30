library;

/// 审计 round3 #95-#110：CSS parser / cascade / selector 的逐项回归。
import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:test/test.dart';

CssStyleSheet parse(String source) => CssParser(source).parse();

ElementPath el(String tag, {Set<String> classes = const <String>{}, ElementPath? parent,
        Map<String, String> attributes = const <String, String>{}}) =>
    ElementPath(tag: tag, classes: classes, parent: parent, attributes: attributes);

const MediaContext phone = MediaContext(
  viewportWidth: 375,
  viewportHeight: 800,
  hoverHover: false,
);

const MediaContext desktop = MediaContext(
  viewportWidth: 1200,
  viewportHeight: 800,
  hoverHover: true,
);

ComputedStyle styleOf(CssStyleSheet sheet, ElementPath element,
        {MediaContext media = desktop, Set<String> states = const <String>{},
        ComputedStyle? parentStyle}) =>
    computeStyle(
      sheet: sheet,
      element: element,
      media: media,
      states: states,
      parentStyle: parentStyle,
    );

void main() {
  // ---- #96 同规则重复声明时 important 集合只加不减 ----
  group('#96 important 重复声明', () {
    test('先 !important 后普通：important 值仍胜出（浏览器行为）', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: red !important; color: blue; }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.color, const CssColor(255, 0, 0),
          reason: '!important 在独立层，后面的普通声明覆盖不掉它');
    });

    test('先普通后 !important：important 胜出（既有正确行为不被破坏）', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: blue; color: red !important; }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.color, const CssColor(255, 0, 0));
    });

    test('普通声明不应被盖上 important 印章', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: red !important; color: blue; }
        .b { color: green !important; }
      ''');
      // .b 的 important 应当压过 .a 的 important（同 important 层按 specificity/顺序）。
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a', 'b'}));
      expect(s.color, const CssColor(0, 128, 0));
    });
  });

  // ---- #110 ! important 带空白 ----
  group('#110 ! important 空白', () {
    test('`red ! important` 被识别为 important 并剥离', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: red ! important; }
        .b { color: blue; }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a', 'b'}));
      expect(s.color, const CssColor(255, 0, 0),
          reason: 'important 应当压过 specificity 更高的普通声明');
    });

    test('值本身不再残留 `! important` 文本', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: red ! important; }
      ''');
      final CssRule rule = sheet.rules.first;
      expect(rule.declarations['color'], 'red');
      expect(rule.importantProperties.contains('color'), isTrue);
    });
  });

  // ---- #97 自定义属性 important ----
  group('#97 自定义属性 important', () {
    test('低 specificity 的 !important 自定义属性压过后续普通值', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --bg: black !important; }
        .card { --bg: white; color: var(--bg); }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'card'}));
      expect(s.color, const CssColor(0, 0, 0),
          reason: '重要自定义属性不该被后出现的普通值覆盖');
    });
  });

  // ---- #98 var() 防循环不误杀兄弟变量 ----
  group('#98 var() 防循环', () {
    test('一条值里并排 65 个不同 var() 仍能解析', () {
      final String vars = List<String>.generate(65, (int i) => 'var(--c$i)').join(' ');
      final String decls = List<String>.generate(65, (int i) => '--c$i: ${i}px;').join(' ');
      final CssStyleSheet sheet = parse(':root { $decls } .a { box-shadow: $vars; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['box-shadow'], isNotNull,
          reason: '兄弟变量不是循环引用，不该被上限误杀');
    });

    test('真正的循环引用仍然解不开', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --a: var(--a); }
        .a { color: var(--a); }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.color, isNull);
    });
  });

  // ---- #99 @layer 层序 ----
  group('#99 @layer 层序', () {
    test('后声明的层胜过前面的层（即使 specificity 低）', () {
      final CssStyleSheet sheet = parse(r'''
        @layer base { #a.x.y { color: red; } }
        @layer components { .z { color: blue; } }
        .marker.z { }
      ''');
      final ElementPath e = el('div', classes: {'z'});
      final ComputedStyle s = styleOf(sheet, e);
      expect(s.color, const CssColor(0, 0, 255),
          reason: '层序优先于 specificity：后声明层里低 specificity 的规则胜出');
    });

    test('未分层规则赢过分层规则', () {
      final CssStyleSheet sheet = parse(r'''
        @layer base { .a { color: red; } }
        .a { color: blue; }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.color, const CssColor(0, 0, 255));
    });
  });

  // ---- #100 选择器列表重复命中 ----
  group('#100 选择器列表重复命中', () {
    test('规则列表两分支同时命中时只计一次', () {
      final CssStyleSheet sheet = parse(r'''
        .a, .a.b { color: red; }
        .a { color: blue; }
      ''');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a', 'b'}));
      // R 的 specificity 取命中分支最大值 (.a.b = 0,2,0)，高于后面的 .a，胜出。
      expect(s.color, const CssColor(255, 0, 0));
    });
  });

  // ---- #101 nth-child ----
  group('#101 nth-child 参数', () {
    test(':nth-child(odd) 与 :nth-child(2) 不再等价', () {
      final CssStyleSheet sheet = parse(r'''
        li:nth-child(odd) { color: red; }
        li:nth-child(2) { color: blue; }
      ''');

      // 第 1 项：odd 命中，第 2 条不命中 -> red。
      expect(styleOf(sheet, ElementPath(tag: 'li', index: 0, siblingCount: 4,
              parent: el('ul'))).color, const CssColor(255, 0, 0));
      // 第 2 项：odd 不命中，nth-child(2) 命中 -> blue。
      expect(styleOf(sheet, ElementPath(tag: 'li', index: 1, siblingCount: 4,
              parent: el('ul'))).color,
          const CssColor(0, 0, 255));
    });
  });

  // ---- #103 属性选择器空期望 ----
  group('#103 属性选择器空值', () {
    test('[attr~=""] 不匹配空属性', () {
      final CssStyleSheet sheet = parse(r'''
        [data-x~=''] { color: red; }
      ''');
      expect(styleOf(sheet, ElementPath(tag: 'div', attributes: const <String, String>{'data-x': ''})).color,
          isNull);
    });

    test('[attr|=""] 不匹配任何值', () {
      final CssStyleSheet sheet = parse(r'''
        [data-x|=''] { color: red; }
      ''');
      expect(styleOf(sheet, ElementPath(tag: 'div', attributes: const <String, String>{'data-x': 'foo'})).color,
          isNull);
    });
  });

  // ---- #105 padding-inline 方向 ----
  group('#105 inline/block 简写方向', () {
    test('padding-inline: 10px 20px -> left 10 / right 20', () {
      final CssStyleSheet sheet = parse('.a { padding-inline: 10px 20px; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['padding-left'], '10px');
      expect(s.declarations['padding-right'], '20px');
    });

    test('padding-block: 10px 20px -> top 10 / bottom 20', () {
      final CssStyleSheet sheet = parse('.a { padding-block: 10px 20px; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['padding-top'], '10px');
      expect(s.declarations['padding-bottom'], '20px');
    });

    test('margin-inline: 0 auto -> left 0 / right auto', () {
      final CssStyleSheet sheet = parse('.a { margin-inline: 0 auto; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['margin-left'], '0');
      expect(s.declarations['margin-right'], 'auto');
    });
  });

  // ---- #106 flex 两值 ----
  group('#106 flex 两值', () {
    test('flex: 1 20px -> grow 1 / shrink 1 / basis 20px', () {
      final CssStyleSheet sheet = parse('.a { flex: 1 20px; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['flex-grow'], '1');
      expect(s.declarations['flex-shrink'], '1');
      expect(s.declarations['flex-basis'], '20px');
    });

    test('flex: 1 2 -> grow 1 / shrink 2 / basis 0%', () {
      final CssStyleSheet sheet = parse('.a { flex: 1 2; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['flex-shrink'], '2');
      expect(s.declarations['flex-basis'], '0%');
    });
  });

  // ---- #107 border-radius 椭圆 ----
  group('#107 border-radius 斜杠', () {
    test('10px / 20px 保留垂直半径且四角正确', () {
      final CssStyleSheet sheet = parse('.a { border-radius: 10px / 20px; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['border-top-left-radius'], '10px 20px');
      expect(s.declarations['border-top-right-radius'], '10px 20px');
    });

    test('无空格 10px/20px 不把 20px 当成第二个角', () {
      final CssStyleSheet sheet = parse('.a { border-radius: 10px/20px; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['border-top-left-radius'], '10px 20px');
      expect(s.declarations['border-top-right-radius'], '10px 20px');
    });
  });

  // ---- #108/#109 font 简写与全局关键字 ----
  group('#108/#109 font 与全局关键字', () {
    test('font: italic 14px Arial 写入 font-style', () {
      final CssStyleSheet sheet = parse('.a { font: italic 14px Arial; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['font-style'], 'italic');
      expect(s.declarations['font-size'], '14px');
    });

    test('font: 16px / 1.5 Arial 识别空格斜杠', () {
      final CssStyleSheet sheet = parse('.a { font: 16px / 1.5 Arial; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['font-size'], '16px');
      expect(s.declarations['line-height'], '1.5');
      expect(s.declarations['font-family'], 'Arial');
    });

    test('font 简写重置未指定的 font-weight', () {
      final CssStyleSheet sheet = parse('.a { font-weight: bold; font: 12px Arial; }');
      final ComputedStyle s = styleOf(sheet, el('div', classes: {'a'}));
      expect(s.declarations['font-weight'], 'normal');
    });

    test('border: inherit 展开到各 longhand 并取父值', () {
      // `inherit` 的最终值是父元素的同名长属性；没有父元素时按规范视为未设置。
      final CssStyleSheet child = parse('.a { border: inherit; }');
      final ComputedStyle parent = computeStyle(
        sheet: parse('.p { border-top-style: dashed; border-left-width: 2px; }'),
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle s = styleOf(child, el('div', classes: {'a'}), parentStyle: parent);
      expect(s.declarations['border-top-style'], 'dashed',
          reason: '简写 inherit 要铺到每个 longhand 再各自取父值');
      expect(s.declarations['border-left-width'], '2px');
    });
  });
  // ---- #95 嵌套 at-rule 完整链 ----
  group('#95 嵌套 at-rule 完整链', () {
    test('外层 @media 不成立时内层 @supports 规则不得生效', () {
      final CssStyleSheet sheet = parse(r'''
        @media (min-width: 900px) {
          @supports (display: grid) {
            .sidebar { grid-template-columns: 260px 1fr; }
          }
        }
      ''');
      final ElementPath e = el('div', classes: {'sidebar'});
      final ComputedStyle wide = styleOf(sheet, e, media: desktop);
      expect(wide.gridTemplateColumns, isNotNull);
      expect(wide.gridTemplateColumns.length, 2);
      final ComputedStyle narrow = styleOf(sheet, e, media: phone);
      // 规则整条不生效 -> 该属性为空（缺省形态是空列表）。
      expect(narrow.gridTemplateColumns, isEmpty,
          reason: '375px 宽不满足 min-width:900px，外层条件必须生效');
    });

    test('三层嵌套：任一层不成立整条不生效', () {
      final CssStyleSheet sheet = parse(r'''
        @media (min-width: 900px) {
          @supports (display: grid) {
            @media (min-height: 700px) {
              .pane { color: red; }
            }
          }
        }
      ''');
      final ElementPath e = el('div', classes: {'pane'});
      expect(styleOf(sheet, e).color, const CssColor(255, 0, 0));
      expect(styleOf(sheet, e, media: phone).color, isNull);
    });
  });
}