library;

/// CSS 锚点定位（Menu / ApprovalPanel 浮层）的对照测试。
///
/// 覆盖：position-anchor / anchor-name / position-area / position-try-fallbacks 的解析，
/// anchor() 的各种边、百分比、fallback，calc() / max() 里嵌 anchor()，
/// anchor-size()，position-area 的 3x3 网格 / span / 对齐，
/// flip-block / flip-inline / position-area 候选与溢出回退，
/// 以及 layout/absolute.dart 里「锚点表 + 自动登记 anchor-name」的接线。

import 'dart:io';

import 'package:dsh_flutter/css/anchor.dart';
import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/layout/absolute.dart';
import 'package:test/test.dart';

/// 数值断言容差。
const double eps = 0.01;

/// 测试用媒体环境（视口 400 x 300）。
const MediaContext media = MediaContext(viewportWidth: 400, viewportHeight: 300);

/// 用一份内联 CSS 算出某个类的计算样式。
ComputedStyle styleOf(String css, String className) {
  final CssStyleSheet sheet = CssParser(css).parse();
  return computeStyle(
    sheet: sheet,
    element: ElementPath(tag: 'div', classes: <String>{className}),
    media: media,
  );
}

/// 便捷构造：由左上角 + 尺寸得到锚点矩形。
AnchorRect rect(double left, double top, double width, double height) =>
    AnchorRect(left: left, top: top, width: width, height: height);

void main() {
  group('解析：锚点相关属性', () {
    test('position-anchor 解析出具名锚点 / auto / none', () {
      expect(
        styleOf('.a { position-anchor: --dsh-menu-anchor; }', 'a').positionAnchor,
        '--dsh-menu-anchor',
      );
      expect(styleOf('.a { position-anchor: auto; }', 'a').positionAnchor, 'auto');
      expect(styleOf('.a { position-anchor: none; }', 'a').positionAnchor, isNull);
    });

    test('anchor-name 解析成名字列表', () {
      final ComputedStyle style =
          styleOf('.a { anchor-name: --dsh-menu-anchor, --other; }', 'a');
      expect(style.anchorName, <String>['--dsh-menu-anchor', '--other']);
    });

    test('position-area 只写一个词时另一轴默认 center', () {
      final CssPositionArea? area = styleOf('.a { position-area: bottom; }', 'a').positionArea;
      expect(area, isNotNull);
      expect(area!.blockStart, 2);
      expect(area.blockEnd, 2);
      expect(area.inlineStart, 1);
      expect(area.inlineEnd, 1);
    });

    test('position-area 的 span 值与 span-all', () {
      final CssPositionArea? spanRight =
          styleOf('.a { position-area: bottom span-right; }', 'a').positionArea;
      expect(spanRight!.inlineStart, 1);
      expect(spanRight.inlineEnd, 2);
      expect(spanRight.blockStart, 2);

      final CssPositionArea? all = styleOf('.a { inset-area: top span-all; }', 'a').positionArea;
      expect(all!.blockStart, 0);
      expect(all.blockEnd, 0);
      expect(all.inlineStart, 0);
      expect(all.inlineEnd, 2);
    });

    test('position-try-fallbacks 解析 flip-block / 自定义名 / position-area', () {
      final List<CssTryFallback> options = styleOf(
        '.a { position-try-fallbacks: flip-block, --dsh-menu-above, bottom; }',
        'a',
      ).positionTryFallbacks!;
      expect(options.length, 3);
      expect(options[0].kind, 'flip-block');
      expect(options[1].kind, 'name');
      expect(options[1].name, '--dsh-menu-above');
      expect(options[2].kind, 'area');
      expect(options[2].area!.blockStart, 2);
    });

    test('锚点属性不进入 unsupported，且长属性表保留原值', () {
      final CascadeResult result = cascadeDeclarations(
        sheet: CssParser('.a { position-anchor: --menu; position-area: bottom; }').parse(),
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: media,
      );
      expect(result.unsupported, isNot(contains('position-anchor')));
      expect(result.unsupported, isNot(contains('position-area')));
      expect(result.declarations['position-anchor'], '--menu');
      expect(result.declarations['position-area'], 'bottom');
    });
  });

  group('求值：anchor()', () {
    final Map<String, AnchorRect> anchors = <String, AnchorRect>{
      '--menu': rect(100, 50, 80, 30),
      '--row': rect(20, 200, 200, 20),
    };

    test('top: anchor(bottom) / left: anchor(left) 贴到锚点下方', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             top: anchor(bottom); left: anchor(left); width: 120px; height: 60px; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(120, 60),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.left, closeTo(100, eps));
      expect(placement.top, closeTo(80, eps));
      expect(placement.side, AnchorSide.bottom);
      expect(placement.flipped, isFalse);
    });

    test('calc(anchor(bottom) + 4px) 留出间距，max() 把锚点位置夹在窗口边距内', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             top: calc(anchor(bottom) + 4px); left: max(12px, anchor(left)); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(120, 60),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.top, closeTo(84, eps));
      expect(placement.left, closeTo(100, eps));
    });

    test('审计 #114：clamp(MIN, anchor(left)+…, MAX) 在 MIN > MAX 时取 MIN', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             left: clamp(200px, anchor(left), 20px); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(120, 60),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      // anchor(left) = 100px，落在 [200, 20] 这个写反的区间里 → MIN(200) 优先。
      expect(placement.left, closeTo(200, eps));
    });

    test('max(12px, anchor(left)) 在锚点靠边时取窗口边距', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --edge;
             top: anchor(bottom); left: max(12px, anchor(left)); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(120, 60),
        viewportSize: const AnchorSize(400, 300),
        anchors: <String, AnchorRect>{'--edge': rect(4, 10, 40, 20)},
      )!;
      expect(placement.left, closeTo(12, eps));
      expect(placement.top, closeTo(30, eps));
    });

    test('anchor(--name left) 显式引用另一个锚点', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             top: anchor(--row top); left: anchor(--row right); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.left, closeTo(220, eps));
      expect(placement.top, closeTo(200, eps));
    });

    test('anchor(center) 取锚点在该轴的中点', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             top: anchor(center); left: anchor(center); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.top, closeTo(65, eps));
      expect(placement.left, closeTo(140, eps));
    });

    test('anchor(50%) 按锚点尺寸取百分比位置', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu; top: anchor(50%); left: anchor(25%); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.top, closeTo(65, eps));
      expect(placement.left, closeTo(120, eps));
    });

    test('anchor(inside) / anchor(outside) 跟随 inset 的边', () {
      final ComputedStyle inside = styleOf('''
        .a { position: fixed; position-anchor: --menu; top: anchor(inside); }
      ''', 'a');
      final ComputedStyle outside = styleOf('''
        .b { position: fixed; position-anchor: --menu; top: anchor(outside); }
      ''', 'b');
      final AnchorPlacement a1 = resolveAnchor(
        style: inside,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      final AnchorPlacement a2 = resolveAnchor(
        style: outside,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(a1.top, closeTo(50, eps));
      expect(a2.top, closeTo(80, eps));
    });

    test('anchor() 的 fallback 在锚点缺失时生效', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --missing;
             top: anchor(--missing bottom, 50px); left: anchor(--missing left, 7px); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: const <String, AnchorRect>{},
      )!;
      expect(placement.top, closeTo(50, eps));
      expect(placement.left, closeTo(7, eps));
    });

    test('anchor-size() 在 width / height 上求值', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             width: anchor-size(width); height: anchor-size(height); }
      ''', 'a');
      final AnchorSize? size = resolveAnchorSizing(
        style: style,
        intrinsicSize: const AnchorSize(10, 10),
        anchors: anchors,
      );
      expect(size!.width, closeTo(80, eps));
      expect(size.height, closeTo(30, eps));
    });

    test('anchor-size() 的 fallback 在锚点缺失时生效', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu;
             width: anchor-size(--missing width, 42px); }
      ''', 'a');
      final AnchorSize? size = resolveAnchorSizing(
        style: style,
        intrinsicSize: const AnchorSize(10, 10),
        anchors: anchors,
      );
      expect(size!.width, closeTo(42, eps));
      expect(size.height, closeTo(10, eps));
    });
  });

  group('求值：position-area', () {
    final Map<String, AnchorRect> anchors = <String, AnchorRect>{
      '--menu': rect(150, 100, 60, 30),
    };

    test('bottom 贴在下边并水平居中', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu; position-area: bottom; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.left, closeTo(130, eps));
      expect(placement.top, closeTo(130, eps));
      expect(placement.side, AnchorSide.bottom);
    });

    test('top 默认对齐到锚点上边', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu; position-area: top; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.top, closeTo(60, eps));
      expect(placement.left, closeTo(130, eps));
      expect(placement.side, AnchorSide.top);
    });

    test('bottom span-right 跨到包含块右边界，justify-self 决定落点', () {
      final ComputedStyle startStyle = styleOf('''
        .a { position: fixed; position-anchor: --menu; position-area: bottom span-right;
             justify-self: start; }
      ''', 'a');
      final AnchorPlacement start = resolveAnchor(
        style: startStyle,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(start.left, closeTo(150, eps));

      final ComputedStyle endStyle = styleOf('''
        .b { position: fixed; position-anchor: --menu; position-area: bottom span-right;
             justify-self: end; }
      ''', 'b');
      final AnchorPlacement end = resolveAnchor(
        style: endStyle,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(end.left, closeTo(300, eps));
    });

    test('position-area: center + align-self: start 压在锚点上沿', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --menu; position-area: center;
             align-self: start; justify-self: start; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.left, closeTo(150, eps));
      expect(placement.top, closeTo(100, eps));
      expect(placement.side, isNull);
    });

    test('没有锚点样式时不接管定位', () {
      final ComputedStyle style = styleOf('.a { position: absolute; top: 10px; left: 20px; }', 'a');
      expect(isAnchorPositioned(style), isFalse);
      expect(
        resolveAnchor(
          style: style,
          floaterSize: const AnchorSize(100, 40),
          viewportSize: const AnchorSize(400, 300),
          anchors: anchors,
        ),
        isNull,
      );
    });

    test('包含块有偏移时 inset 相对包含块', () {
      final ComputedStyle style = styleOf('''
        .a { position: absolute; position-anchor: --menu; position-area: bottom;
             align-self: start; justify-self: start; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
        containingBlock: rect(20, 10, 400, 300),
      )!;
      expect(placement.left, closeTo(130, eps));
      expect(placement.top, closeTo(120, eps));
    });
  });

  group('求值：position-try-fallbacks', () {
    final Map<String, AnchorRect> anchors = <String, AnchorRect>{
      '--low': rect(150, 250, 60, 30),
      '--edge': rect(350, 100, 40, 30),
    };

    test('下方放不下时 flip-block 翻到上方', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --low; position-area: bottom;
             position-try-fallbacks: flip-block; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, 'flip-block');
      expect(placement.top, closeTo(210, eps));
      expect(placement.side, AnchorSide.top);
    });

    test('右侧放不下时 flip-inline 翻到左侧', () {
      final ComputedStyle baseStyle = styleOf('''
        .b { position: fixed; position-anchor: --edge;
             top: anchor(top); left: calc(anchor(right) + 4px); }
      ''', 'b');
      final AnchorPlacement base = resolveAnchor(
        style: baseStyle,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(base.left, closeTo(394, eps));
      expect(base.flipped, isFalse);

      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --edge;
             top: anchor(top); left: calc(anchor(right) + 4px);
             position-try-fallbacks: flip-inline; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, 'flip-inline');
      // 镜像后右边缘留下与原来相同的 4px 间距：350 - 4 - 100 = 246。
      expect(placement.left, closeTo(246, eps));
    });

    test('候选可以是一条 position-area', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --low;
             top: anchor(bottom); left: anchor(left);
             position-try-fallbacks: top; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.top, closeTo(210, eps));
    });

    test('全部溢出时退回初始位置', () {
      final ComputedStyle style = styleOf('''
        .a { position: fixed; position-anchor: --low;
             top: calc(anchor(bottom) + 200px); left: anchor(left); }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: anchors,
      )!;
      expect(placement.flipped, isFalse);
      expect(placement.top, closeTo(480, eps));
    });
  });

  group('真实插件样式：Menu / ApprovalPanel', () {
    ComputedStyle fixtureStyle(String file, String className) {
      final CssStyleSheet sheet =
          CssParser(File('test/fixtures/css/plugins/$file').readAsStringSync()).parse();
      return computeStyle(
        sheet: sheet,
        element: ElementPath(tag: 'div', classes: <String>{className}),
        media: const MediaContext(viewportWidth: 1280, viewportHeight: 800),
      );
    }

    test('Menu .portal 的 top / left 走 anchor()，翻到锚点下方 4px', () {
      final ComputedStyle style = fixtureStyle('Menu.module.css', 'portal');
      expect(style.top!.toString(), contains('anchor('));
      expect(style.left!.toString(), contains('anchor('));
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(220, 300),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{
          '--dsh-menu-anchor': rect(200, 100, 120, 32),
        },
        defaultAnchor: rect(200, 100, 120, 32),
      )!;
      expect(placement.left, closeTo(200, eps));
      expect(placement.top, closeTo(136, eps));
      expect(placement.side, AnchorSide.bottom);
      expect(style.positionTryFallbacks!.first.kind, 'name');
    });

    test('ApprovalPanel .warningPopover 的 bottom / right 走 anchor(top) / anchor(right)', () {
      final ComputedStyle style = fixtureStyle('ApprovalPanel.module.css', 'warningPopover');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(300, 200),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{
          '--dsh-warning-anchor': rect(200, 100, 120, 32),
        },
        defaultAnchor: rect(200, 100, 120, 32),
      )!;
      expect(placement.top, closeTo(12, eps));
      expect(placement.bottom, closeTo(108, eps));
      expect(placement.left, closeTo(12, eps));
      expect(placement.right, closeTo(320, eps));
    });
  });


  group('求值：@position-try 命名候选', () {
    /// 解析一份内联 CSS 并算出某类的样式；锚点固定为 (100,200,80,30)。
    ComputedStyle namedStyle(String css, String cls) => styleOf(css, cls);

    final AnchorRect anchor = rect(100, 200, 80, 30);

    AnchorPlacement place(
      ComputedStyle style, {
      double width = 100,
      double height = 40,
      double viewportWidth = 400,
      double viewportHeight = 300,
    }) =>
        resolveAnchor(
          style: style,
          floaterSize: AnchorSize(width, height),
          viewportSize: AnchorSize(viewportWidth, viewportHeight),
          anchors: <String, AnchorRect>{'--anchor': anchor},
          defaultAnchor: anchor,
        )!;

    test('parser 把 @position-try 的声明块解析进 positionTryRules', () {
      final CssStyleSheet sheet = CssParser('''
        @position-try --above {
          top: 12px;
          bottom: calc(anchor(top) + 4px);
          align-self: end;
        }
        @position-try --below { top: anchor(bottom); left: 12px; }
      ''').parse();
      expect(sheet.positionTryRules.length, 2);
      final CssPositionTryRule above = sheet.positionTryNamed('--above')!;
      expect(above.name, '--above');
      expect(above.declarations['top'], '12px');
      expect(above.declarations['bottom'], 'calc(anchor(top) + 4px)');
      expect(above.declarations['align-self'], 'end');
      expect(sheet.positionTryNamed('--below')!.declarations['top'], 'anchor(bottom)');
      // @position-try 仍然作为 at-rule 记录，块内声明不会变成普通规则。
      expect(sheet.atRules.map((rule) => rule.name), everyElement('position-try'));
      expect(sheet.rules, isEmpty);
    });

    test('单个命名候选生效：--above 把浮层贴到锚点上方', () {
      final ComputedStyle style = namedStyle('''
        @position-try --above {
          top: 12px;
          bottom: max(12px, calc(anchor(top) + 4px));
          align-self: end;
        }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --above; }
      ''', 'a');
      final AnchorPlacement placement = place(style);
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, '--above');
      expect(placement.top, closeTo(12, eps));
      expect(placement.top! + 40, closeTo(52, eps));
      expect(placement.bottom, closeTo(204, eps));
      expect(placement.side, AnchorSide.top);
      expect(placement.allFallbacksFailed, isFalse);
    });

    test('多个候选按顺序尝试，第一个不溢出的胜出', () {
      final ComputedStyle style = namedStyle('''
        @position-try --still-overflow { top: 400px; left: 12px; }
        @position-try --fits { top: 12px; left: 12px; }
        @position-try --never-tried { top: 0px; left: 0px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --still-overflow, --fits, --never-tried; }
      ''', 'a');
      final AnchorPlacement placement = place(style);
      expect(placement.fallbackName, '--fits');
      expect(placement.top, closeTo(12, eps));
      expect(placement.left, closeTo(12, eps));
    });

    test('全部候选都溢出时退回初始位置并标记 allFallbacksFailed', () {
      final ComputedStyle style = namedStyle('''
        @position-try --too-low { top: 400px; left: 12px; }
        @position-try --also-too-low { top: 500px; left: 12px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --too-low, --also-too-low; }
      ''', 'a');
      final AnchorPlacement placement = place(style);
      expect(placement.flipped, isFalse);
      expect(placement.fallbackName, isNull);
      expect(placement.allFallbacksFailed, isTrue);
      // 初始位置 = 初始 inset：top = anchor(bottom) + 400 = 230 + 400 / left = anchor(left) = 100。
      expect(placement.top, closeTo(630, eps));
      expect(placement.left, closeTo(100, eps));
    });

    test('没有 position-try-fallbacks 时不标记失败', () {
      final ComputedStyle style = namedStyle('''
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left); }
      ''', 'a');
      expect(place(style).allFallbacksFailed, isFalse);
    });

    test('候选同时改 top / bottom / left / right：四边都被覆盖', () {
      final ComputedStyle style = namedStyle('''
        @position-try --all-four { top: 12px; bottom: 12px; left: 12px; right: 12px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: calc(anchor(right) + 300px);
             position-try-fallbacks: --all-four; }
      ''', 'a');
      final AnchorPlacement placement = place(style);
      expect(placement.fallbackName, '--all-four');
      expect(placement.top, closeTo(12, eps));
      expect(placement.left, closeTo(12, eps));
      expect(placement.bottom, closeTo(12, eps));
      expect(placement.right, closeTo(12, eps));
    });

    test('候选里的 var() 用浮层自己的自定义属性求值', () {
      final ComputedStyle style = namedStyle('''
        @position-try --with-var { top: var(--candidate-top); left: 12px; }
        .a { position: fixed; position-anchor: --anchor; --candidate-top: 20px;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --with-var; }
      ''', 'a');
      final AnchorPlacement placement = place(style);
      expect(placement.fallbackName, '--with-var');
      expect(placement.top, closeTo(20, eps));
    });

    test('候选里的 anchor() 重新按锚点求值', () {
      final ComputedStyle style = namedStyle('''
        @position-try --flip-left {
          top: 12px; left: 12px;
          right: calc(anchor(left) + 4px); bottom: 12px;
        }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: calc(anchor(right) + 300px);
             position-try-fallbacks: --flip-left; }
      ''', 'a');
      final AnchorPlacement placement = place(style);
      expect(placement.fallbackName, '--flip-left');
      expect(placement.left, closeTo(12, eps));
      expect(placement.top, closeTo(12, eps));
      // 右边距 = 锚点左边 (100) + 4，再换成距包含块右边的距离 400 - (12+100) = 288。
      expect(placement.right, closeTo(104, eps));
    });

    test('候选名在样式表里不存在时按「没有声明」忽略，继续下一个候选', () {
      final ComputedStyle named = namedStyle('''
        @position-try --real { top: 12px; left: 12px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --missing, --real; }
      ''', 'a');
      expect(place(named).fallbackName, '--real');

      final ComputedStyle onlyMissing = namedStyle('''
        .b { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --missing; }
      ''', 'b');
      final AnchorPlacement placement = place(onlyMissing);
      expect(placement.flipped, isFalse);
      expect(placement.allFallbacksFailed, isTrue);
      expect(placement.top, closeTo(630, eps));
    });

    test('同名 @position-try 后者覆盖前者', () {
      final CssStyleSheet sheet = CssParser('''
        @position-try --dup { top: 400px; left: 12px; }
        @position-try --dup { top: 12px; left: 12px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --dup; }
      ''').parse();
      expect(sheet.positionTryRules.length, 2);
      expect(sheet.positionTryNamed('--dup')!.declarations['top'], '12px');
      final AnchorPlacement placement = resolveAnchor(
        style: computeStyle(
          sheet: sheet,
          element: ElementPath(tag: 'div', classes: <String>{'a'}),
          media: media,
        ),
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: <String, AnchorRect>{'--anchor': anchor},
        defaultAnchor: anchor,
      )!;
      expect(placement.fallbackName, '--dup');
      expect(placement.top, closeTo(12, eps));
    });

    test('命名候选溢出后继续尝试 flip-block', () {
      final ComputedStyle style = namedStyle('''
        @position-try --still-overflow { top: 290px; left: 12px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 30px); left: anchor(left);
             position-try-fallbacks: --still-overflow, flip-block; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: <String, AnchorRect>{
          '--anchor': rect(100, 250, 80, 30),
        },
        defaultAnchor: rect(100, 250, 80, 30),
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, 'flip-block');
      expect(placement.top, closeTo(180, eps));
      expect(placement.allFallbacksFailed, isFalse);
    });

    test('命名候选里可以覆盖 position-area', () {
      final ComputedStyle style = namedStyle('''
        @position-try --area-top { position-area: top; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 400px); left: anchor(left);
             position-try-fallbacks: --area-top; }
      ''', 'a');
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: <String, AnchorRect>{
          '--anchor': rect(100, 250, 80, 30),
        },
        defaultAnchor: rect(100, 250, 80, 30),
      )!;
      expect(placement.fallbackName, '--area-top');
      expect(placement.top, closeTo(210, eps));
    });

    test('显式传空候选表时命名候选失效，只保留 flip-* 候选', () {
      final ComputedStyle style = namedStyle('''
        @position-try --would-fit { top: 12px; left: 12px; }
        .a { position: fixed; position-anchor: --anchor;
             top: calc(anchor(bottom) + 30px); left: anchor(left);
             position-try-fallbacks: --would-fit, flip-block; }
      ''', 'a');
      final AnchorRect low = rect(100, 250, 80, 30);
      AnchorPlacement run({List<CssPositionTryRule>? rules}) => resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(100, 40),
        viewportSize: const AnchorSize(400, 300),
        anchors: <String, AnchorRect>{'--anchor': low},
        defaultAnchor: low,
        positionTryRules: rules,
      )!;
      // 默认用样式表自带的候选表：--would-fit 直接命中。
      expect(run().fallbackName, '--would-fit');
      // 显式给空表：命名候选没有声明，退回 flip-block。
      final AnchorPlacement flipped = run(rules: const <CssPositionTryRule>[]);
      expect(flipped.fallbackName, 'flip-block');
      expect(flipped.flipped, isTrue);
      expect(flipped.top, closeTo(180, eps));
    });
  });

  group('真实插件样式：@position-try 命名候选', () {
    /// 解析 fixture 并算出某个类（可带 data-* 属性）的样式。
    ComputedStyle fixtureStyle(
      String file,
      String className, {
      Map<String, String> attributes = const <String, String>{},
      double viewportWidth = 1280,
      double viewportHeight = 800,
    }) {
      final CssStyleSheet sheet =
          CssParser(File('test/fixtures/css/plugins/$file').readAsStringSync()).parse();
      return computeStyle(
        sheet: sheet,
        element: ElementPath(tag: 'div', classes: <String>{className}, attributes: attributes),
        media: MediaContext(viewportWidth: viewportWidth, viewportHeight: viewportHeight),
      );
    }

    CssStyleSheet fixtureSheet(String file) =>
        CssParser(File('test/fixtures/css/plugins/$file').readAsStringSync()).parse();

    test('Menu.module.css 的 8 个 @position-try 全部解析出声明', () {
      final CssStyleSheet sheet = fixtureSheet('Menu.module.css');
      expect(sheet.positionTryRules.map((rule) => rule.name).toList(), <String>[
        '--dsh-menu-below',
        '--dsh-menu-above',
        '--dsh-menu-wide-below',
        '--dsh-menu-wide-above',
        '--dsh-menu-left',
        '--dsh-menu-window',
        '--dsh-menu-wide-window',
        '--dsh-submenu-left',
      ]);
      final CssPositionTryRule above = sheet.positionTryNamed('--dsh-menu-above')!;
      expect(above.declarations['top'], 'var(--dsh-menu-window-top)');
      expect(above.declarations['bottom'], 'max(12px, calc(anchor(top) + 4px))');
      expect(above.declarations['align-self'], 'end');
      final CssPositionTryRule submenuLeft = sheet.positionTryNamed('--dsh-submenu-left')!;
      expect(submenuLeft.declarations['left'], '12px');
      expect(submenuLeft.declarations['right'], 'calc(anchor(left) + 4px)');
    });

    test('Menu .portal 在屏幕底部时用 --dsh-menu-above 翻到锚点上方', () {
      final ComputedStyle style = fixtureStyle('Menu.module.css', 'portal');
      final AnchorRect anchor = rect(200, 600, 120, 32);
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(220, 300),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{'--dsh-menu-anchor': anchor},
        defaultAnchor: anchor,
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, '--dsh-menu-above');
      expect(placement.top, closeTo(12, eps));
      expect(placement.side, AnchorSide.top);
      expect(placement.allFallbacksFailed, isFalse);
    });

    test('Menu .portal[data-anchor-side=right] 在右侧溢出时用 --dsh-menu-left', () {
      final ComputedStyle style = fixtureStyle(
        'Menu.module.css',
        'portal',
        attributes: <String, String>{'data-anchor-side': 'right'},
      );
      final AnchorRect anchor = rect(1100, 600, 100, 30);
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(300, 180),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{'--dsh-menu-anchor': anchor},
        defaultAnchor: anchor,
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, '--dsh-menu-left');
      expect(placement.left, closeTo(12, eps));
    });

    test('ApprovalPanel .warningPopover 的 5 个候选取自真实块，窄窗口全部溢出时回退', () {
      final CssStyleSheet sheet = fixtureSheet('ApprovalPanel.module.css');
      expect(sheet.positionTryRules.map((rule) => rule.name).toList(), <String>[
        '--dsh-warning-wide-above',
        '--dsh-warning-below',
        '--dsh-warning-wide-below',
        '--dsh-warning-window',
        '--dsh-warning-wide-window',
      ]);
      final ComputedStyle style = fixtureStyle('ApprovalPanel.module.css', 'warningPopover');
      final AnchorRect anchor = rect(100, 100, 60, 28);
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(420, 200),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{'--dsh-warning-anchor': anchor},
        defaultAnchor: anchor,
        // 420px 的卡片装不进 300px 的包含块：任何候选都不合适。
        containingBlock: rect(0, 0, 300, 800),
      )!;
      expect(placement.allFallbacksFailed, isTrue);
      expect(placement.flipped, isFalse);
      expect(placement.fallbackName, isNull);
    });

    test('ApprovalPanel 初始位置在窗口内时不启用候选', () {
      final ComputedStyle style = fixtureStyle('ApprovalPanel.module.css', 'warningPopover');
      final AnchorRect anchor = rect(1100, 700, 60, 28);
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(420, 300),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{'--dsh-warning-anchor': anchor},
        defaultAnchor: anchor,
      )!;
      expect(placement.flipped, isFalse);
      expect(placement.fallbackName, isNull);
      expect(placement.allFallbacksFailed, isFalse);
      expect(placement.top, closeTo(12, eps));
    });

    test('Menu .submenu[data-submenu-layout=side] 在右侧溢出时用 --dsh-submenu-left', () {
      final CssStyleSheet sheet = fixtureSheet('Menu.module.css');
      const MediaContext desktop = MediaContext(viewportWidth: 1280, viewportHeight: 800);
      final ComputedStyle parent = computeStyle(
        sheet: sheet,
        element: ElementPath(tag: 'div', classes: <String>{'portal'}),
        media: desktop,
      );
      final ComputedStyle style = computeStyle(
        sheet: sheet,
        element: ElementPath(
          tag: 'div',
          classes: <String>{'submenu'},
          attributes: <String, String>{'data-submenu-layout': 'side'},
          parent: ElementPath(tag: 'div', classes: <String>{'portal'}),
        ),
        media: desktop,
        parentStyle: parent,
      );
      final AnchorRect anchor = rect(1000, 100, 200, 400);
      final AnchorPlacement placement = resolveAnchor(
        style: style,
        floaterSize: const AnchorSize(200, 150),
        viewportSize: const AnchorSize(1280, 800),
        anchors: <String, AnchorRect>{'--dsh-submenu-parent': anchor},
        defaultAnchor: anchor,
      )!;
      expect(placement.flipped, isTrue);
      expect(placement.fallbackName, '--dsh-submenu-left');
      expect(placement.left, closeTo(12, eps));
    });
  });

  group('布局接线：layout/absolute.dart', () {
    LayoutNode node(
      int id, {
      CssPosition position = CssPosition.staticPos,
      double x = 0,
      double y = 0,
      double? width,
      double? height,
      ComputedStyle? css,
      List<LayoutNode> children = const <LayoutNode>[],
    }) =>
        LayoutNode(
          id: id,
          position: position,
          staticX: x,
          staticY: y,
          width: width,
          height: height,
          css: css,
          children: children,
        );

    PositionedBox boxAt(List<PositionedBox> boxes, int id) =>
        boxes.firstWhere((b) => b.nodeId == id);

    test('anchor-name 自动登记，浮层走 anchor() 定位', () {
      final LayoutNode root = node(
        0,
        width: 400,
        height: 300,
        children: <LayoutNode>[
          node(
            1,
            x: 100,
            y: 100,
            width: 60,
            height: 30,
            css: styleOf('.a { anchor-name: --trigger; }', 'a'),
          ),
          node(
            2,
            position: CssPosition.absolute,
            css: styleOf('''
              .b { position: absolute; position-anchor: --trigger;
                   top: anchor(bottom); left: anchor(left);
                   width: 100px; height: 40px; }
            ''', 'b'),
          ),
        ],
      );
      final PositionedBox floater = boxAt(resolveAbsolute(root), 2);
      expect(floater.x, closeTo(100, eps));
      expect(floater.y, closeTo(130, eps));
      expect(floater.width, closeTo(100, eps));
      expect(floater.height, closeTo(40, eps));
      expect(floater.anchored, isTrue);
    });

    test('调用方通过 anchors 参数传入锚点矩形', () {
      final LayoutNode root = node(
        0,
        width: 400,
        height: 300,
        children: <LayoutNode>[
          node(
            1,
            position: CssPosition.fixed,
            css: styleOf('''
              .a { position: fixed; position-anchor: --virtual; position-area: bottom;
                   align-self: start; justify-self: start; width: 80px; height: 20px; }
            ''', 'a'),
          ),
        ],
      );
      final PositionedBox floater = boxAt(
        resolveAbsolute(
          root,
          anchors: <String, AnchorRect>{'--virtual': rect(40, 60, 30, 20)},
        ),
        1,
      );
      expect(floater.x, closeTo(40, eps));
      expect(floater.y, closeTo(80, eps));
      expect(floater.anchored, isTrue);
    });

    test('没有锚点样式时仍走普通 inset 定位', () {
      final LayoutNode root = node(
        0,
        width: 400,
        height: 300,
        children: <LayoutNode>[
          node(
            1,
            position: CssPosition.absolute,
            x: 20,
            y: 10,
            css: styleOf('.a { position: absolute; top: 10px; left: 20px; }', 'a'),
          ),
        ],
      );
      final PositionedBox floater = boxAt(resolveAbsolute(root), 1);
      expect(floater.x, closeTo(20, eps));
      expect(floater.y, closeTo(10, eps));
      expect(floater.anchored, isFalse);
    });
  });
}
