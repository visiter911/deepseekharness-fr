library;

/// 层叠 / 继承 / 变量 / 简写 / 真实 CSS 验证的单测。
import 'dart:io';

import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:test/test.dart';

/// 解析 CSS 文本。
CssStyleSheet parse(String source) => CssParser(source).parse();

/// 构造一个带祖先链的元素。
ElementPath el(String tag, {Set<String> classes = const <String>{}, ElementPath? parent, Map<String, String> attributes = const <String, String>{}}) =>
    ElementPath(tag: tag, classes: classes, parent: parent, attributes: attributes);

const MediaContext desktop = MediaContext(
  viewportWidth: 1200,
  viewportHeight: 800,
  hoverHover: true,
);

const ValueContext ctx = ValueContext(viewportWidth: 1200, viewportHeight: 800);

void main() {
  group('层叠顺序', () {
    test('specificity 高的覆盖低的，与源码顺序无关', () {
      final CssStyleSheet sheet = parse(r'''
        .a.b { color: red; }
        .a { color: blue; }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a', 'b'}),
        media: desktop,
      );
      expect(style.color, const CssColor(255, 0, 0));
    });

    test('同 specificity 按出现顺序后者覆盖', () {
      final CssStyleSheet sheet = parse(r'''
        .a { width: 10px; }
        .b { width: 20px; }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a', 'b'}),
        media: desktop,
      );
      expect(style.widthPx, 20);
    });

    test('id 选择器压过多个类，与源码顺序无关', () {
      final CssStyleSheet sheet = parse(r'''
        #x { height: 1px; }
        .a.b.c { height: 2px; }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: ElementPath(tag: 'div', id: 'x', classes: {'a', 'b', 'c'}),
        media: desktop,
      );
      expect(style.heightPx, 1);
    });

    test('!important 压过更高 specificity 的普通声明', () {
      final CssStyleSheet sheet = parse(r'''
        #x { color: red; }
        .a { color: blue !important; }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: ElementPath(tag: 'div', id: 'x', classes: {'a'}),
        media: desktop,
      );
      expect(style.color, const CssColor(0, 0, 255));
    });

    test('!important 之间再按 specificity 比较', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: blue !important; }
        #x { color: red !important; }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: ElementPath(tag: 'div', id: 'x', classes: {'a'}),
        media: desktop,
      );
      expect(style.color, const CssColor(255, 0, 0));
    });

    test('状态伪类参与匹配', () {
      final CssStyleSheet sheet = parse(r'''
        .a { color: black; }
        .a:hover { color: red; }
      ''');
      final ElementPath element = el('div', classes: {'a'});
      expect(computeStyle(sheet: sheet, element: element, media: desktop).color,
          const CssColor(0, 0, 0));
      expect(
        computeStyle(sheet: sheet, element: element, media: desktop, states: {'hover'}).color,
        const CssColor(255, 0, 0),
      );
    });
  });

  group('继承', () {
    test('可继承属性从父元素取', () {
      final CssStyleSheet sheet = parse(r'''
        .p { color: green; font-size: 20px; line-height: 30px; text-align: center;
             white-space: nowrap; letter-spacing: 2px; word-spacing: 3px;
             visibility: hidden; font-family: "A B", monospace; font-weight: 600;
             text-decoration: underline; }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(child.color, const CssColor(0, 128, 0));
      expect(child.fontSize!.pxOrNull(ctx), 20);
      expect(child.lineHeight!.pxOrNull(ctx), 30);
      expect(child.textAlign, 'center');
      expect(child.whiteSpace, 'nowrap');
      expect(child.letterSpacing!.pxOrNull(ctx), 2);
      expect(child.wordSpacing!.pxOrNull(ctx), 3);
      expect(child.visibility, 'hidden');
      expect(child.fontFamily, '"A B", monospace');
      expect(child.fontWeight, 600);
      expect(child.textDecoration, 'underline');
    });

    test('不可继承属性不会传给子元素', () {
      final CssStyleSheet sheet = parse(r'''
        .p { padding: 10px; background-color: red; display: flex; }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(parent.paddingTop!.pxOrNull(ctx), 10);
      expect(child.paddingTop, isNull);
      expect(child.backgroundColor, isNull);
      expect(child.display, isNull);
    });

    test('子元素自己的声明覆盖继承值', () {
      final CssStyleSheet sheet = parse(r'''
        .p { color: red; font-size: 20px; }
        .c { color: blue; }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', classes: {'c'}, parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(child.color, const CssColor(0, 0, 255));
    });

    test('em 字号按父字号折算', () {
      final CssStyleSheet sheet = parse(r'''
        .p { font-size: 20px; }
        .c { font-size: 1.5em; padding: 1em; }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', classes: {'c'}, parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(child.fontSize!.pxOrNull(child.context), 30);
      expect(child.paddingTop!.pxOrNull(child.context), 30);
    });

    test('审计 #111：百分比字号按父元素计算字号解析，并写回 px', () {
      final CssStyleSheet sheet = parse(r'''
        .p { font-size: 20px; }
        .c { font-size: 75%; padding: 1em; }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', classes: {'c'}, parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      // 75% * 20px = 15px；padding 的 1em 也按本元素字号 15 计。
      expect(child.fontSize!.pxOrNull(child.context), 15);
      expect(child.fontSize!.length!.unit, LengthUnit.px,
          reason: '解析结果写回成 px，下游无需 percentBase');
      expect(child.fontSize!.pxOrNull(child.context, percentBase: 20), 15);
      expect(child.paddingTop!.pxOrNull(child.context), 15);
    });

    test('审计 #111：font-size: calc(100% + 2px) 的百分比不再被丢成 null', () {
      final CssStyleSheet sheet = parse(r'''
        .p { font-size: 20px; }
        .c { font-size: calc(100% + 2px); }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', classes: {'c'}, parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(child.fontSize!.pxOrNull(child.context), 22);
    });

    test('审计 #111：120% 字号相对父字号放大', () {
      final CssStyleSheet sheet = parse(r'''
        .p { font-size: 20px; }
        .c { font-size: 120%; }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'p'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('span', classes: {'c'}, parent: el('div', classes: {'p'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(child.fontSize!.pxOrNull(child.context), 24);
    });

    test('font-weight 关键字归一化', () {
      final CssStyleSheet sheet = parse(r'''
        .a { font-weight: bold; }
        .b { font-weight: normal; }
        .c { font-weight: lighter; }
      ''');
      expect(computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop).fontWeight, 700);
      expect(computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop).fontWeight, 400);
      expect(computeStyle(sheet: sheet, element: el('div', classes: {'c'}), media: desktop).fontWeight, 300);
    });
  });

  group('CSS 变量', () {
    test('var() 与 fallback', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --main: #ff0000; }
        .a { color: var(--main); background-color: var(--missing, #00ff00); }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a'}),
        media: desktop,
      );
      expect(style.color, const CssColor(255, 0, 0));
      expect(style.backgroundColor, const CssColor(0, 255, 0));
    });

    test('链式变量', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --a: 12px; --b: var(--a); --c: var(--b); }
        .x { padding: var(--c); }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'x'}),
        media: desktop,
      );
      expect(style.paddingTop!.pxOrNull(ctx), 12);
      expect(style.customProperties['--c'], '12px');
    });

    test('元素自己的变量覆盖祖先', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --gap: 4px; }
        .child { --gap: 20px; gap: var(--gap); }
        .grandchild { gap: var(--gap); }
      ''');
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'child'}),
        media: desktop,
      );
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'grandchild'}, parent: el('div', classes: {'child'})),
        media: desktop,
        parentStyle: parent,
      );
      expect(parent.gap!.pxOrNull(ctx), 20);
      expect(child.gap!.pxOrNull(ctx), 20);
    });

    test('循环引用不崩溃且退化为未设置', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --x: var(--y); --y: var(--x); }
        .a { width: var(--x); }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a'}),
        media: desktop,
      );
      expect(style.width, isNull);
    });

    test('变量里带 calc()', () {
      final CssStyleSheet sheet = parse(r'''
        :root { --w: calc(100% - 12px); }
        .a { width: var(--w); }
      ''');
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a'}),
        media: desktop,
      );
      expect(style.width!.pxOrNull(ctx, percentBase: 200), 188);
    });
  });

  group('简写展开', () {
    test('padding / margin 一到四个值', () {
      final CssStyleSheet sheet = parse(r'''
        .a { padding: 1px 2px 3px 4px; margin: 5px 6px; }
        .b { padding: 7px 8px 9px; }
        .c { padding: 10px; }
      ''');
      final ComputedStyle a = computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.paddingTop!.pxOrNull(ctx), 1);
      expect(a.paddingRight!.pxOrNull(ctx), 2);
      expect(a.paddingBottom!.pxOrNull(ctx), 3);
      expect(a.paddingLeft!.pxOrNull(ctx), 4);
      expect(a.marginTop!.pxOrNull(ctx), 5);
      expect(a.marginRight!.pxOrNull(ctx), 6);
      expect(a.marginBottom!.pxOrNull(ctx), 5);
      expect(a.marginLeft!.pxOrNull(ctx), 6);

      final ComputedStyle b = computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      expect(b.paddingTop!.pxOrNull(ctx), 7);
      expect(b.paddingRight!.pxOrNull(ctx), 8);
      expect(b.paddingBottom!.pxOrNull(ctx), 9);
      expect(b.paddingLeft!.pxOrNull(ctx), 8);

      final ComputedStyle c = computeStyle(sheet: sheet, element: el('div', classes: {'c'}), media: desktop);
      expect(c.paddingLeft!.pxOrNull(ctx), 10);
    });

    test('border 简写拆成宽度 / 样式 / 颜色', () {
      final CssStyleSheet sheet = parse(r'''
        .a { border: 1px solid #ccc; }
        .b { border-top: 2px dashed red; border-inline: 3px solid blue; }
        .c { border: none; }
      ''');
      final ComputedStyle a = computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.borderTopWidth!.pxOrNull(ctx), 1);
      expect(a.borderTopStyle, 'solid');
      expect(a.borderTopColor, const CssColor(0xCC, 0xCC, 0xCC));
      expect(a.borderLeftWidth!.pxOrNull(ctx), 1);

      final ComputedStyle b = computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      // border-top 声明在前、border-inline 只影响左右两边，所以上边框仍是 2px dashed red。
      expect(b.borderTopWidth!.pxOrNull(ctx), 2);
      expect(b.borderTopStyle, 'dashed');
      expect(b.borderTopColor, const CssColor(255, 0, 0));
      expect(b.borderLeftWidth!.pxOrNull(ctx), 3);
      expect(b.borderLeftStyle, 'solid');
      expect(b.borderLeftColor, const CssColor(0, 0, 255));

      final ComputedStyle c = computeStyle(sheet: sheet, element: el('div', classes: {'c'}), media: desktop);
      expect(c.borderTopStyle, 'none');
    });

    test('border-radius 四角与斜杠语法', () {
      final CssStyleSheet sheet = parse(r'''
        .a { border-radius: 12px; }
        .b { border-radius: 1px 2px 3px 4px; }
        .c { border-radius: 50%; }
      ''');
      final ComputedStyle a = computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.borderTopLeftRadius!.pxOrNull(ctx), 12);
      expect(a.borderBottomRightRadius!.pxOrNull(ctx), 12);

      final ComputedStyle b = computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      expect(b.borderTopLeftRadius!.pxOrNull(ctx), 1);
      expect(b.borderTopRightRadius!.pxOrNull(ctx), 2);
      expect(b.borderBottomRightRadius!.pxOrNull(ctx), 3);
      expect(b.borderBottomLeftRadius!.pxOrNull(ctx), 4);

      final ComputedStyle c = computeStyle(sheet: sheet, element: el('div', classes: {'c'}), media: desktop);
      expect(c.borderTopLeftRadius!.isPercent, isTrue);
    });

    test('flex 简写', () {
      final CssStyleSheet sheet = parse(r'''
        .a { flex: 1; }
        .b { flex: none; }
        .c { flex: 0 1 auto; }
        .d { flex: 1 1 50%; }
      ''');
      final ComputedStyle a = computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.flexGrow, 1);
      expect(a.flexShrink, 1);
      expect(a.flexBasis!.isPercent, isTrue);
      expect(a.flexBasis!.percent, 0);

      final ComputedStyle b = computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      expect(b.flexGrow, 0);
      expect(b.flexShrink, 0);

      final ComputedStyle c = computeStyle(sheet: sheet, element: el('div', classes: {'c'}), media: desktop);
      expect(c.flexGrow, 0);
      expect(c.flexShrink, 1);

      final ComputedStyle d = computeStyle(sheet: sheet, element: el('div', classes: {'d'}), media: desktop);
      expect(d.flexBasis!.percent, 50);
      expect(d.flexBasis!.pxOrNull(ctx, percentBase: 200), 100);
    });

    test('gap / overflow / 背景简写', () {
      final CssStyleSheet sheet = parse(r'''
        .a { gap: 8px; }
        .b { gap: 4px 12px; }
        .c { overflow: hidden auto; }
        .d { background: #123456 linear-gradient(90deg, red, blue); }
      ''');
      final ComputedStyle a = computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.rowGap!.pxOrNull(ctx), 8);
      expect(a.columnGap!.pxOrNull(ctx), 8);

      final ComputedStyle b = computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      expect(b.rowGap!.pxOrNull(ctx), 4);
      expect(b.columnGap!.pxOrNull(ctx), 12);

      final ComputedStyle c = computeStyle(sheet: sheet, element: el('div', classes: {'c'}), media: desktop);
      expect(c.overflowX, 'hidden');
      expect(c.overflowY, 'auto');

      final ComputedStyle d = computeStyle(sheet: sheet, element: el('div', classes: {'d'}), media: desktop);
      expect(d.backgroundColor, const CssColor(0x12, 0x34, 0x56));
      expect(d.gradient, isNotNull);
      expect(d.gradient!.stops.length, 2);
      expect(d.gradient!.angleDeg, 90);
    });

    test('font 简写', () {
      final CssStyleSheet sheet = parse(r'''
        .a { font: italic bold 14px/22px ui-sans-serif, system-ui; }
      ''');
      final ComputedStyle a = computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.fontSize!.pxOrNull(ctx), 14);
      expect(a.fontWeight, 700);
      expect(a.lineHeight!.pxOrNull(ctx), 22);
      expect(a.fontFamily, 'ui-sans-serif, system-ui');
    });
  });

  group('@media 过滤', () {
    test('命中与不命中的规则', () {
      final CssStyleSheet sheet = parse(r'''
        .a { width: 10px; }
        @media (max-width: 767px) { .a { width: 20px; } }
        @media (hover: hover) { .a { height: 30px; } }
      ''');
      final ComputedStyle wide = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a'}),
        media: const MediaContext(viewportWidth: 1200, viewportHeight: 800, hoverHover: true),
      );
      expect(wide.widthPx, 10);
      expect(wide.heightPx, 30);

      final ComputedStyle narrow = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'a'}),
        media: const MediaContext(viewportWidth: 390, viewportHeight: 800),
      );
      expect(narrow.widthPx, 20);
      expect(narrow.heightPx, isNull);
    });

    test('@container 用传入的容器宽度求值', () {
      final CssStyleSheet sheet = parse(r'''
        .a { width: 10px; }
        @container (min-width: 400px) { .a { width: 20px; } }
      ''');
      final ElementPath element = el('div', classes: {'a'});
      expect(computeStyle(sheet: sheet, element: element, media: desktop).widthPx, 10);
      expect(
        computeStyle(sheet: sheet, element: element, media: desktop, containerWidth: 500).widthPx,
        20,
      );
    });
  });


  group('style 值解析', () {
    test('box-shadow 多重阴影', () {
      final CssStyleSheet sheet = parse(r'''
        .a { box-shadow: 0 1px 2px rgba(0, 0, 0, 0.2), inset 0 0 0 1px #ccc; }
      ''');
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(style.boxShadow, isNotNull);
      expect(style.boxShadow!.length, 2);
      expect(style.boxShadow![0].offsetY.pxOrNull(ctx), 1);
      expect(style.boxShadow![0].blur!.pxOrNull(ctx), 2);
      expect(style.boxShadow![0].color, const CssColor(0, 0, 0, 0.2));
      expect(style.boxShadow![1].inset, isTrue);
      expect(style.boxShadow![1].spread!.pxOrNull(ctx), 1);
    });

    test('transform 只认 translate / scale / rotate', () {
      final CssStyleSheet sheet = parse(r'''
        .a { transform: translateX(10px) scale(1.5) rotate(45deg); }
        .b { transform: matrix(1, 0, 0, 1, 0, 0); }
      ''');
      final ComputedStyle a =
          computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.transform!.length, 3);
      expect(a.transform![0].name, 'translatex');
      expect(a.transform![0].values.first, 10);
      expect(a.transform![1].values.first, 1.5);
      expect(a.transform![2].name, 'rotate');
      expect(a.transform![2].values.first, 45);

      final ComputedStyle b =
          computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      expect(b.transform, isNull);
    });

    test('文本属性与 overflow 省略号', () {
      final CssStyleSheet sheet = parse(r'''
        .a { font-size: 13px; line-height: 1.6; letter-spacing: 0.2px; word-spacing: 1px;
             text-align: right; white-space: nowrap; text-overflow: ellipsis; color: #222;
             text-decoration: none; font-family: monospace; }
      ''');
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: el('span', classes: {'a'}), media: desktop);
      expect(style.fontSize!.pxOrNull(style.context), 13);
      expect(style.lineHeightFactor, 1.6);
      expect(style.lineHeight, isNull);
      expect(style.letterSpacing!.pxOrNull(style.context), 0.2);
      expect(style.wordSpacing!.pxOrNull(style.context), 1);
      expect(style.textAlign, 'right');
      expect(style.whiteSpace, 'nowrap');
      expect(style.textOverflow, 'ellipsis');
      expect(style.color, const CssColor(0x22, 0x22, 0x22));
      expect(style.textDecoration, 'none');
      expect(style.fontFamily, 'monospace');
    });

    test('background-image url 与渐变', () {
      final CssStyleSheet sheet = parse(r'''
        .a { background-image: url("a.png"); }
        .b { background-image: linear-gradient(to bottom, rgba(0, 0, 0, 0.5), transparent); }
      ''');
      final ComputedStyle a =
          computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(a.backgroundImage, 'url("a.png")');
      expect(a.gradient, isNull);

      final ComputedStyle b =
          computeStyle(sheet: sheet, element: el('div', classes: {'b'}), media: desktop);
      expect(b.gradient!.stops.length, 2);
      expect(b.gradient!.stops.first.color, const CssColor(0, 0, 0, 0.5));
      expect(b.gradient!.stops.last.color, CssColor.transparent);
    });

    test('未建模属性进入 unsupported 集合', () {
      final CssStyleSheet sheet = parse(r'''
        .a { grid-template-columns: 1fr; transition: opacity 200ms; filter: blur(2px);
             width: 10px; }
      ''');
      final CascadeResult result = cascadeDeclarations(
        sheet: sheet,
        element: el('div', classes: {'a'}),
        media: desktop,
      );
      expect(result.unsupported.contains('grid-template-columns'), isTrue);
      expect(result.unsupported.contains('transition'), isTrue);
      expect(result.unsupported.contains('filter'), isTrue);
      expect(result.declarations['width'], '10px');
    });

    test('aspect-ratio / opacity / z-index / inset 简写', () {
      final CssStyleSheet sheet = parse(r'''
        .a { aspect-ratio: 1.5; opacity: 0.5; z-index: 10; inset: 4px 8px; }
      ''');
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: el('div', classes: {'a'}), media: desktop);
      expect(style.aspectRatio, 1.5);
      expect(style.opacity, 0.5);
      expect(style.zIndex, 10);
      expect(style.top!.pxOrNull(ctx), 4);
      expect(style.right!.pxOrNull(ctx), 8);
      expect(style.bottom!.pxOrNull(ctx), 4);
      expect(style.left!.pxOrNull(ctx), 8);
    });
  });

  group('真实 CSS：SettingsRoot.module.css', () {
    late CssStyleSheet sheet;
    setUpAll(() {
      final String source = File(
        '../deepseek-harness/packages/client/ui-settings-general/src/client/SettingsRoot.module.css',
      ).readAsStringSync();
      final CssStyleSheet parsed = CssParser(source).parse();
      sheet = CssStyleSheet(
        rules: parsed.rules,
        variables: <String, String>{
          ...parsed.variables,
          '--dsw-radius-md': '12px',
          '--dsw-radius-panel': '28px',
          '--dsw-radius-sm': '8px',
          '--dsw-specific-sidebar-nav-item-active': '#EBEEF2',
        },
      );
    });

    test('.panel：800x752、r28、grid、overflow hidden', () {
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'panel'}, parent: el('body', parent: el('html'))),
        media: desktop,
      );
      expect(style.width!.pxOrNull(style.context), 800);
      expect(style.height!.pxOrNull(style.context), 752);
      expect(style.borderTopLeftRadius!.pxOrNull(style.context), 28);
      expect(style.display, 'grid');
      expect(style.position, 'relative');
      expect(style.overflow, 'hidden');
      expect(style.zIndex, 1);
    });

    test('.navCell：40 高、9/16/9/12 内边距、r12、字号 14、行高 22', () {
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('button', classes: {'navCell'}, parent: el('div', classes: {'navList'})),
        media: desktop,
      );
      expect(style.height!.pxOrNull(style.context), 40);
      expect(style.paddingTop!.pxOrNull(style.context), 9);
      expect(style.paddingRight!.pxOrNull(style.context), 16);
      expect(style.paddingBottom!.pxOrNull(style.context), 9);
      expect(style.paddingLeft!.pxOrNull(style.context), 12);
      expect(style.borderTopLeftRadius!.pxOrNull(style.context), 12);
      expect(style.fontSize!.pxOrNull(style.context), 14);
      expect(style.lineHeight!.pxOrNull(style.context), 22);
      expect(style.fontWeight, 400);
      expect(style.gap!.pxOrNull(style.context), 8);
      expect(style.boxSizing, 'border-box');
      expect(style.textAlign, 'left');
      expect(style.display, 'flex');
      expect(style.alignItems, 'center');
    });

    test('.navCell 的 hover 背景来自 @media (hover: hover)', () {
      final ElementPath element = el('button', classes: {'navCell'}, parent: el('div', classes: {'navList'}));
      final CascadeResult hovered = cascadeDeclarations(
        sheet: CssStyleSheet(
          rules: sheet.rules,
          variables: <String, String>{
            ...sheet.variables,
            '--dsw-alias-interactive-bg-hover': '#E5E8EC',
          },
        ),
        element: element,
        media: desktop,
        states: {'hover'},
      );
      expect(hovered.declarations['background-color'], '#E5E8EC');

      final CascadeResult noHover = cascadeDeclarations(
        sheet: sheet,
        element: element,
        media: const MediaContext(hoverHover: false),
        states: {'hover'},
      );
      expect(noHover.declarations['background-color'], 'transparent');
    });

    test('.navCell.active 用激活态背景', () {
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('button', classes: {'navCell', 'active'}, parent: el('div', classes: {'navList'})),
        media: desktop,
      );
      expect(style.backgroundColor, const CssColor(0xEB, 0xEE, 0xF2));
    });

    test('.options：0/24/24/24 内边距与纵向滚动', () {
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: el('div', classes: {'options'}, parent: el('div', classes: {'panel'})),
        media: desktop,
      );
      expect(style.paddingTop!.pxOrNull(style.context), 0);
      expect(style.paddingRight!.pxOrNull(style.context), 24);
      expect(style.paddingBottom!.pxOrNull(style.context), 24);
      expect(style.paddingLeft!.pxOrNull(style.context), 24);
      expect(style.overflowY, 'auto');
      expect(style.minWidth!.pxOrNull(style.context), 0);
      expect(style.minHeight!.pxOrNull(style.context), 0);
    });

    test('.options 在窄视口下内边距变成 0 16 24（:global html 条件）', () {
      final ElementPath html = ElementPath(
        tag: 'html',
        attributes: const <String, String>{'data-platform': 'linux'},
      );
      final ElementPath body = el('body', parent: html);
      final ElementPath options =
          el('div', classes: {'options'}, parent: el('div', classes: {'panel'}, parent: body));
      final ComputedStyle narrow = computeStyle(
        sheet: sheet,
        element: options,
        media: const MediaContext(viewportWidth: 390, viewportHeight: 844),
      );
      expect(narrow.paddingLeft!.pxOrNull(narrow.context), 16);
      expect(narrow.paddingBottom!.pxOrNull(narrow.context), 24);
      expect(narrow.paddingRight!.pxOrNull(narrow.context), 16);

      final ComputedStyle wide = computeStyle(sheet: sheet, element: options, media: desktop);
      expect(wide.paddingLeft!.pxOrNull(wide.context), 24);
    });

    test('.panel 在窄视口下充满视口且去掉圆角（:global html 条件）', () {
      final ElementPath html = ElementPath(
        tag: 'html',
        attributes: const <String, String>{'data-platform': 'linux'},
      );
      final ElementPath body = el('body', parent: html);
      final ElementPath panelElement =
          el('div', classes: {'panel'}, parent: body);
      final ComputedStyle narrow = computeStyle(
        sheet: sheet,
        element: panelElement,
        media: const MediaContext(viewportWidth: 390, viewportHeight: 844),
      );
      expect(narrow.width!.percent, 100);
      expect(narrow.borderTopLeftRadius!.pxOrNull(narrow.context), 0);
      expect(narrow.maxWidth, isNull);
    });

    test('.panel 的 max-width 与 calc 高度按视口换算', () {
      final ElementPath panelElement = el('div', classes: {'panel'}, parent: el('body'));
      final ComputedStyle wide = computeStyle(sheet: sheet, element: panelElement, media: desktop);
      expect(wide.maxWidth!.pxOrNull(wide.context), 1152);
      expect(wide.height!.pxOrNull(wide.context), 752);

      final ComputedStyle mid = computeStyle(
        sheet: sheet,
        element: panelElement,
        media: const MediaContext(viewportWidth: 700, viewportHeight: 600),
      );
      expect(mid.maxWidth!.pxOrNull(mid.context), 652);
      expect(mid.height!.pxOrNull(mid.context), 552);
    });
  });
}
