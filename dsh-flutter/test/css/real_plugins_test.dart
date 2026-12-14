library;

/// 真实插件 CSS 的对照测试：把仓库里 10 个插件的 `.module.css`（以及 ui-theme 的
/// 令牌样式表）放进 test/fixtures，用 `computeStyle` 跑出计算样式并断言关键值。
///
/// 覆盖的缺口（都来自真实插件的写法）：
///  - @media (hover: hover) / (pointer: coarse) 在桌面与移动上下文下求值相反；
///  - @container 匿名查询、命名容器（@container model-row (...)）与区间写法；
///  - container-type / container-name 进入计算样式；
///  - calc() 里套 var()（含 calc(-1 * var(--x)) 这种负系数）；
///  - 容器单位 cqw / 视口单位 dvh；
///  - color-mix() 背景、currentColor 边框、inherit 关键字；
///  - backdrop-filter（菜单毛玻璃）与 -webkit-line-clamp。
import 'dart:io';

import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:test/test.dart';

const MediaContext desktop = MediaContext(
  viewportWidth: 1280,
  viewportHeight: 800,
  hoverHover: true,
  pointerCoarse: false,
);

const MediaContext phone = MediaContext(
  viewportWidth: 390,
  viewportHeight: 844,
  hoverHover: false,
  pointerCoarse: true,
);

/// 插件 CSS 目录。
const String pluginDir = 'test/fixtures/css/plugins';

/// ui-theme 的令牌表（:root / body 上的 --dsw-* 与 --dsh-* 自定义属性）。
const List<String> tokenSheets = <String>[
  'test/fixtures/css/design-platform.css',
  'test/fixtures/css/base-tokens.css',
  'test/fixtures/css/elevation-tokens.css',
];

/// 读一个 fixture。
String read(String path) => File(path).readAsStringSync();

/// 令牌表里的全部自定义属性。
Map<String, String> tokenVariables() {
  final Map<String, String> vars = <String, String>{};
  for (final String path in tokenSheets) {
    vars.addAll(CssParser(read(path)).parse().variables);
  }
  return vars;
}

final Map<String, String> _tokens = tokenVariables();

/// 解析一个插件样式表，并叠加令牌表。
CssStyleSheet pluginSheet(String name) {
  final parsed = CssParser(read('$pluginDir/$name')).parse();
  return CssStyleSheet(
    rules: parsed.rules,
    variables: <String, String>{..._tokens, ...parsed.variables},
  );
}

/// 计算一个类选择器的样式。
ComputedStyle styleOf(
  CssStyleSheet sheet,
  String cls, {
  String tag = 'div',
  String? parentClass,
  MediaContext media = desktop,
  double? containerWidth,
  double? containerHeight,
  Set<String> states = const <String>{},
  String? pseudo,
  ComputedStyle? parentStyle,
}) {
  final ElementPath parent = parentClass == null
      ? ElementPath(tag: 'body')
      : ElementPath(
          tag: 'div',
          classes: <String>{parentClass},
          parent: ElementPath(tag: 'body'),
        );
  return computeStyle(
    sheet: sheet,
    element: ElementPath(tag: tag, classes: <String>{cls}, parent: parent),
    media: media,
    containerWidth: containerWidth,
    containerHeight: containerHeight,
    states: states,
    pseudo: pseudo,
    parentStyle: parentStyle,
  );
}

/// 取 px 值（百分比按 [percentBase] 折算）。
double? px(CssDimension? dimension, ComputedStyle style, {double percentBase = 1280}) =>
    dimension?.pxOrNull(style.context, percentBase: percentBase);

void main() {
  group('fixture 解析', () {
    const Map<String, int> expectedRules = <String, int>{
      'ApprovalPanel.module.css': 24,
      'ConversationRoot.module.css': 67,
      'Deliverables.module.css': 23,
      'GoalBar.module.css': 12,
      'Menu.module.css': 56,
      'ModelsSection.module.css': 135,
      'SettingsRoot.module.css': 36,
      'SidebarRoot.module.css': 118,
      'TaskManagerPage.module.css': 212,
      'TrajectoryTable.module.css': 306,
    };

    test('10 个插件的规则条数与源码一致（@position-try 块不会吞掉后续规则）', () {
      expectedRules.forEach((String name, int rules) {
        final CssStyleSheet sheet = CssParser(read('$pluginDir/$name')).parse();
        expect(sheet.rules.length, rules, reason: name);
      });
    });

    test('令牌表提供了圆角 / 毛玻璃 / 阴影', () {
      expect(_tokens['--dsw-radius-lg'], '16px');
      expect(_tokens['--dsw-radius-md'], '12px');
      expect(_tokens['--dsw-menu-backdrop-filter'], 'blur(40px) saturate(150%)');
      expect(_tokens['--dsw-elevation-panel'], contains('0 0 16px'));
    });
  });

  group('Deliverables：交付卡片', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('Deliverables.module.css'));

    test('.file 的盒模型、圆角、边框与居中对齐', () {
      final ComputedStyle style = styleOf(sheet, 'file');
      expect(style.display, 'flex');
      expect(style.position, 'relative');
      expect(px(style.height, style), 60);
      expect(px(style.borderTopLeftRadius, style), 16);
      expect(px(style.borderTopWidth, style), 0.5);
      expect(px(style.paddingTop, style), 8);
      expect(px(style.paddingRight, style), 10);
      expect(px(style.paddingLeft, style), 10);
      expect(px(style.gap, style), 10);
      expect(style.alignItems, 'center');
      expect(style.overflow, 'hidden');
      expect(style.color, const CssColor(0xF9, 0xFA, 0xFB));
    });

    test('.file 的背景取自卡片令牌，hover 只在支持 hover 的设备生效', () {
      // --deliverable-fill / --deliverable-hover 声明在 .root 上，需要父样式带入作用域。
      final ComputedStyle root = styleOf(sheet, 'root');
      final ComputedStyle base =
          styleOf(sheet, 'file', parentClass: 'root', parentStyle: root);
      expect(base.backgroundColor, const CssColor(0x21, 0x21, 0x23));

      final ComputedStyle hovered = styleOf(
        sheet,
        'file',
        parentClass: 'root',
        parentStyle: root,
        states: <String>{'hover'},
      );
      expect(hovered.backgroundColor, const CssColor(0x29, 0x29, 0x29));

      final ComputedStyle touch = styleOf(
        sheet,
        'file',
        parentClass: 'root',
        parentStyle: root,
        media: phone,
        states: <String>{'hover'},
      );
      expect(touch.backgroundColor, const CssColor(0x21, 0x21, 0x23),
          reason: '@media (hover: hover) 在触屏上不应命中');
    });

    test('.fileIcon 是 40x40 的 grid 容器，圆角 10', () {
      final ComputedStyle style = styleOf(sheet, 'fileIcon');
      expect(style.display, 'grid');
      expect(px(style.width, style), 40);
      expect(px(style.height, style), 40);
      expect(px(style.borderTopLeftRadius, style), 10);
      expect(px(style.borderTopWidth, style), 0.5);
      expect(style.color, const CssColor(0x7A, 0xAA, 0xFF));
      expect(style.backgroundColor, const CssColor(255, 255, 255, 0.05));
    });

    test('.fileName 的省略号文本样式', () {
      final ComputedStyle style = styleOf(sheet, 'fileName', tag: 'span');
      expect(px(style.fontSize, style), 13);
      expect(style.fontWeight, 500);
      expect(px(style.lineHeight, style), 20);
      expect(style.whiteSpace, 'nowrap');
      expect(style.textOverflow, 'ellipsis');
      expect(style.overflow, 'hidden');
    });

    test('.root 声明 container-type，.presented 的 @container 覆盖网格列', () {
      final ComputedStyle root = styleOf(sheet, 'root');
      expect(root.display, 'flex');
      expect(root.flexDirection, 'column');
      expect(px(root.gap, root), 16);
      expect(px(root.marginTop, root), 4);
      expect(root.containerType, 'inline-size');
      expect(root.isQueryContainer, isTrue);

      final ComputedStyle wide = styleOf(sheet, 'presented', parentClass: 'root');
      expect(wide.declarations['grid-template-columns'], 'repeat(2, minmax(0, 1fr))');

      final ComputedStyle narrow = styleOf(
        sheet,
        'presented',
        parentClass: 'root',
        containerWidth: 600,
      );
      expect(narrow.declarations['grid-template-columns'], 'minmax(0, 1fr)');
    });
  });

  group('GoalBar：输入区第二张卡片', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('GoalBar.module.css'));

    test('.bar 是 36px 高、r12、四层阴影的横向 flex', () {
      final ComputedStyle style = styleOf(sheet, 'bar');
      expect(style.display, 'flex');
      expect(px(style.height, style), 36);
      expect(px(style.borderTopLeftRadius, style), 12);
      expect(px(style.paddingTop, style), 4);
      expect(px(style.paddingLeft, style), 12);
      expect(px(style.gap, style), 10);
      expect(style.alignItems, 'center');
      expect(style.width!.percent, 100);
      expect(style.boxShadow, isNotNull);
      expect(style.boxShadow!.length, 3);
      expect(style.marginLeftIsAuto, isTrue);
      expect(style.marginRightIsAuto, isTrue);
    });

    test('.bar::before 承载毛玻璃 backdrop-filter', () {
      final ComputedStyle before = styleOf(sheet, 'bar', pseudo: 'before');
      expect(before.position, 'absolute');
      expect(before.zIndex, -1);
      expect(before.backdropFilter, 'blur(40px) saturate(150%)');
      expect(before.backdropBlurRadius, 40);
      expect(before.backgroundColor, const CssColor(48, 49, 54, 0.94));
    });

    test('.iconBtn 是 28x28 的圆形按钮', () {
      final ComputedStyle style = styleOf(sheet, 'iconBtn', tag: 'button');
      expect(style.display, 'inline-flex');
      expect(px(style.width, style), 28);
      expect(px(style.height, style), 28);
      expect(px(style.borderTopLeftRadius, style), 999);
      expect(px(style.paddingLeft, style), 0);
      expect(style.justifyContent, 'center');
    });
  });

  group('ApprovalPanel：审批卡与告警浮层', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('ApprovalPanel.module.css'));

    test('.card 的边框、圆角与背景', () {
      final ComputedStyle style = styleOf(sheet, 'card');
      expect(px(style.borderTopLeftRadius, style), 20);
      expect(px(style.borderTopWidth, style), 1);
      expect(style.borderTopColor, const CssColor(0xF7, 0xAD, 0x31));
      expect(style.backgroundColor, const CssColor(0x2C, 0x2C, 0x2E));
      expect(style.overflow, 'hidden');
    });

    test('.strip 的提示条配色与排版', () {
      final ComputedStyle style = styleOf(sheet, 'strip');
      expect(px(style.paddingTop, style), 10);
      expect(px(style.paddingLeft, style), 16);
      expect(px(style.gap, style), 8);
      expect(px(style.fontSize, style), 13);
      expect(px(style.lineHeight, style), 18);
      expect(style.color, const CssColor(0xF5, 0x9E, 0x0B));
      expect(style.backgroundColor, const CssColor(0x27, 0x24, 0x1F));
    });

    test('.warningPopover：fixed 定位、420 宽、max-height 用 dvh 算', () {
      final ComputedStyle style = styleOf(sheet, 'warningPopover');
      expect(style.position, 'fixed');
      expect(px(style.width, style), 420);
      expect(px(style.maxWidth, style), 1256, reason: 'calc(100vw - 24px)');
      expect(px(style.maxHeight, style), 776, reason: 'calc(100dvh - 12px - 12px)');
      expect(style.heightIsIntrinsic, isTrue, reason: 'height: fit-content 不是长度');
      expect(style.zIndex, 1100);
      expect(px(style.paddingTop, style), 24);
    });

    test('color-mix() 的 active 背景按 srgb 混合', () {
      final ElementPath path = ElementPath(
        tag: 'div',
        classes: <String>{'warningTag'},
        parent: ElementPath(
          tag: 'span',
          classes: <String>{'warningTrigger'},
          parent: ElementPath(
            tag: 'div',
            classes: <String>{'heading'},
            parent: ElementPath(tag: 'body'),
          ),
        ),
      );
      final ComputedStyle active =
          computeStyle(sheet: sheet, element: path, media: desktop, states: <String>{'active'});
      expect(active.backgroundColor, const CssColor(245, 158, 11, 0.22));
    });
  });

  group('Menu：下拉菜单', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('Menu.module.css'));

    test('.list 的边界与定位', () {
      final ComputedStyle style = styleOf(sheet, 'list');
      expect(style.display, 'flex');
      expect(style.flexDirection, 'column');
      expect(style.position, 'absolute');
      expect(style.zIndex, 100);
      expect(px(style.minWidth, style), 144, reason: 'min(144px, calc(100vw - 24px))');
      expect(px(style.maxWidth, style), 360);
      expect(px(style.paddingTop, style), 4);
      expect(style.boxShadow, isNotNull);
    });

    test('.item 的 34px 行高与 6/8 内边距', () {
      final ComputedStyle style = styleOf(sheet, 'item', tag: 'button');
      expect(style.display, 'flex');
      expect(style.width!.percent, 100);
      expect(px(style.minHeight, style), 34);
      expect(px(style.paddingTop, style), 6);
      expect(px(style.paddingLeft, style), 8);
      expect(px(style.borderTopLeftRadius, style), 12);
      expect(px(style.fontSize, style), 13);
      expect(px(style.lineHeight, style), 20);
      expect(style.textAlign, 'left');
    });

    test('.item:hover 只在支持 hover 的设备上换底色', () {
      final ComputedStyle hovered = styleOf(sheet, 'item', tag: 'button', states: <String>{'hover'});
      expect(hovered.backgroundColor, const CssColor(255, 255, 255, 0.08));
      final ComputedStyle touch =
          styleOf(sheet, 'item', tag: 'button', media: phone, states: <String>{'hover'});
      expect(touch.backgroundColor, CssColor.transparent,
          reason: '基础规则是 background: transparent，hover 规则不应叠加');
    });

    test('.separator 是 0.5px 分隔线', () {
      final ComputedStyle style = styleOf(sheet, 'separator');
      expect(px(style.height, style), 0.5);
      expect(px(style.marginTop, style), 3);
      expect(px(style.marginLeft, style), 8);
      expect(style.backgroundColor, const CssColor(255, 255, 255, 0.12));
    });

    test('.scrollable 与 .submenu 的 max-height 用 dvh 计算', () {
      final ComputedStyle scrollable = styleOf(sheet, 'scrollable');
      expect(px(scrollable.maxHeight, scrollable), 776);
      final ComputedStyle submenu = styleOf(sheet, 'submenu');
      expect(px(submenu.minWidth, submenu), 163);
      expect(px(submenu.maxWidth, submenu), 360);
      expect(px(submenu.maxHeight, submenu), 776);
    });
  });

  group('SettingsRoot：设置面板', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('SettingsRoot.module.css'));

    test('.panel 的尺寸、圆角与 grid 布局', () {
      final ComputedStyle style = styleOf(sheet, 'panel');
      expect(px(style.width, style), 800);
      expect(px(style.height, style), 752);
      expect(px(style.borderTopLeftRadius, style), 28);
      expect(style.display, 'grid');
      expect(style.position, 'relative');
      expect(style.overflow, 'hidden');
      expect(style.zIndex, 1);
      expect(px(style.maxWidth, style), 1232);
    });

    test('.navCell 的 40px 行高与 9/16/9/12 内边距', () {
      final ComputedStyle style =
          styleOf(sheet, 'navCell', tag: 'button', parentClass: 'navList');
      expect(px(style.height, style), 40);
      expect(px(style.paddingTop, style), 9);
      expect(px(style.paddingRight, style), 16);
      expect(px(style.paddingBottom, style), 9);
      expect(px(style.paddingLeft, style), 12);
      expect(px(style.borderTopLeftRadius, style), 12);
      expect(px(style.fontSize, style), 14);
      expect(px(style.lineHeight, style), 22);
      expect(px(style.gap, style), 8);
      expect(style.textAlign, 'left');
      expect(style.alignItems, 'center');
    });

    test('.options 在窄视口下内边距变成 0 16 24（:global html 条件）', () {
      final ElementPath html = ElementPath(
        tag: 'html',
        attributes: const <String, String>{'data-platform': 'linux'},
      );
      final ElementPath options = ElementPath(
        tag: 'div',
        classes: <String>{'options'},
        parent: ElementPath(tag: 'div', classes: <String>{'panel'}, parent: ElementPath(tag: 'body', parent: html)),
      );
      final ComputedStyle narrow = computeStyle(
        sheet: sheet,
        element: options,
        media: const MediaContext(viewportWidth: 390, viewportHeight: 844),
      );
      expect(px(narrow.paddingTop, narrow), 0);
      expect(px(narrow.paddingRight, narrow), 16);
      expect(px(narrow.paddingBottom, narrow), 24);
      expect(px(narrow.paddingLeft, narrow), 16);
    });
  });

  group('ModelsSection：命名容器查询', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('ModelsSection.module.css'));

    test('.modelNameLabel 只在窄容器里显示', () {
      expect(styleOf(sheet, 'modelNameLabel').display, 'none');
      expect(styleOf(sheet, 'modelNameLabel', containerWidth: 400).display, 'block');
    });

    test('.modelRow 的网格列随 @container model-row 变化', () {
      final ComputedStyle wide = styleOf(sheet, 'modelRow', containerWidth: 900);
      expect(wide.declarations['grid-template-columns'], 'subgrid');
      final ComputedStyle narrow = styleOf(sheet, 'modelRow', containerWidth: 400);
      expect(narrow.declarations['grid-template-columns'], 'auto minmax(0, 1fr) auto auto');
    });
  });

  group('SidebarRoot：100cqw 与紧凑徽标', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('SidebarRoot.module.css'));

    test('.root 的底色、内边距与字号继承起点', () {
      final ComputedStyle style = styleOf(sheet, 'root');
      expect(style.display, 'flex');
      expect(style.backgroundColor, const CssColor(0x1B, 0x1B, 0x1C));
      expect(style.color, const CssColor(0xF9, 0xFA, 0xFB));
      expect(px(style.paddingTop, style), 6);
      expect(px(style.paddingLeft, style), 8);
      expect(px(style.fontSize, style), 14);
    });

    test('.newSession 的按钮外观', () {
      final ComputedStyle style = styleOf(sheet, 'newSession');
      expect(px(style.height, style), 38);
      expect(px(style.borderTopLeftRadius, style), 12);
      expect(px(style.paddingLeft, style), 12);
      expect(style.backgroundColor, const CssColor(0x43, 0x45, 0x4A));
    });

    test('.newSessionContent 的 width: 100cqw 跟随容器宽度', () {
      final ComputedStyle viewport = styleOf(sheet, 'newSessionContent');
      expect(px(viewport.width, viewport), 1280, reason: '容器未知时回退视口');
      final ComputedStyle narrow = styleOf(sheet, 'newSessionContent', containerWidth: 300);
      expect(px(narrow.width, narrow), 300);
    });

    test('.buildVersion 是 10px 高的小徽标', () {
      final ComputedStyle style = styleOf(sheet, 'buildVersion', tag: 'span');
      expect(px(style.height, style), 10);
      expect(px(style.borderTopLeftRadius, style), 2);
      expect(px(style.fontSize, style), 6);
      expect(px(style.paddingLeft, style), 3);
    });
  });

  group('TaskManagerPage：整页与任务编辑器', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('TaskManagerPage.module.css'));

    test('.page 撑满并带 14px 正文与 1.6 行高倍数', () {
      final ComputedStyle style = styleOf(sheet, 'page');
      expect(style.display, 'flex');
      expect(style.width!.percent, 100);
      expect(style.height!.percent, 100);
      expect(px(style.fontSize, style), 14);
      expect(style.lineHeightFactor, 1.6);
      expect(style.lineHeight, isNull);
      expect(style.backgroundColor, const CssColor(0x15, 0x15, 0x17));
      expect(style.overflow, 'hidden');
    });

    test('.filterTab 是 28px 高的胶囊', () {
      final ComputedStyle style = styleOf(sheet, 'filterTab');
      expect(px(style.height, style), 28);
      expect(px(style.borderTopLeftRadius, style), 8);
      expect(px(style.paddingRight, style), 10);
      expect(px(style.fontSize, style), 14);
    });

    test('.zoneMenu 的 height: min(420px, calc(100dvh - 48px))', () {
      expect(px(styleOf(sheet, 'zoneMenu').height, styleOf(sheet, 'zoneMenu')), 420);
      final ComputedStyle short =
          styleOf(sheet, 'zoneMenu', media: const MediaContext(viewportWidth: 390, viewportHeight: 400));
      expect(px(short.height, short), 352);
    });

    test('.instruction 的圆角、边框与内边距', () {
      final ComputedStyle style = styleOf(sheet, 'instruction', tag: 'textarea');
      expect(px(style.borderTopLeftRadius, style), 16);
      expect(px(style.borderTopWidth, style), 0.5);
      expect(px(style.paddingLeft, style), 12);
    });
  });

  group('TrajectoryTable：容器单位与自定义容器名', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('TrajectoryTable.module.css'));

    test('.tablePane 建立命名容器', () {
      final ComputedStyle style = styleOf(sheet, 'tablePane');
      expect(style.containerType, 'inline-size');
      expect(style.containerName, 'trajectory-table');
    });

    test('.eventColumn 的宽度随命名容器查询切换', () {
      expect(px(styleOf(sheet, 'eventColumn').width, styleOf(sheet, 'eventColumn')), 122);
      final ComputedStyle narrow = styleOf(sheet, 'eventColumn', containerWidth: 600);
      expect(px(narrow.width, narrow), 50);
    });

    test('.kindTag 的 !important 内边距与 em 字距', () {
      final ComputedStyle style = styleOf(sheet, 'kindTag', tag: 'span', containerWidth: 600);
      expect(px(style.height, style), 19);
      expect(px(style.fontSize, style), 10);
      expect(style.fontWeight, 650);
      expect(px(style.paddingLeft, style), 0, reason: 'padding-left: 28px !important 覆盖');
      expect(px(style.letterSpacing, style), closeTo(0.35, 1e-9), reason: '0.035em × 10px');
    });
  });

  group('ConversationRoot：calc + var 与匿名容器查询', () {
    late CssStyleSheet sheet;
    setUpAll(() => sheet = pluginSheet('ConversationRoot.module.css'));

    test('.tab 的负边距来自 calc(-1 * var(--dsh-tab-hit-inline))', () {
      final ComputedStyle style = styleOf(sheet, 'tab', tag: 'button');
      expect(px(style.marginTop, style), -10);
      expect(px(style.marginLeft, style), -10);
      expect(px(style.minHeight, style), 35);
      expect(px(style.paddingTop, style), 10);
      expect(px(style.paddingBottom, style), 9);
      expect(px(style.fontSize, style), 13);
    });

    test('.headerActions 的 gap 随匿名 @container 从 10 变 8', () {
      expect(px(styleOf(sheet, 'headerActions').gap, styleOf(sheet, 'headerActions')), 10);
      final ComputedStyle narrow = styleOf(sheet, 'headerActions', containerWidth: 400);
      expect(px(narrow.gap, narrow), 8);
    });

    test('.tabs 的 gap 简写拆成行列两值', () {
      final ComputedStyle style = styleOf(sheet, 'tabs');
      expect(px(style.rowGap, style), 16);
      expect(px(style.columnGap, style), 20);
    });

    test('.composerSeat 的 flex 与自定义属性', () {
      final ComputedStyle style = styleOf(sheet, 'composerSeat');
      expect(style.flexGrow, 0);
      expect(style.flexShrink, 0);
      expect(style.customProperties['--dsh-composer-text-max-height'], '336px');
    });
  });

  group('缺口回归：媒体查询', () {
    test('(hover: hover) / (pointer: coarse) 在触屏上求值相反', () {
      expect(evaluateMedia('(hover: hover)', desktop), isTrue);
      expect(evaluateMedia('(hover: hover)', phone), isFalse);
      expect(evaluateMedia('(hover: none)', phone), isTrue);
      expect(evaluateMedia('(pointer: coarse)', phone), isTrue);
      expect(evaluateMedia('(pointer: fine)', desktop), isTrue);
      expect(evaluateMedia('(pointer: fine)', phone), isFalse);
      expect(evaluateMedia('(hover: none), (pointer: coarse)', phone), isTrue);
    });

    test('组合条件与 prefers-reduced-motion', () {
      const MediaContext reduced =
          MediaContext(viewportWidth: 1280, viewportHeight: 800, hoverHover: true, reducedMotion: 'reduce');
      expect(
        evaluateMedia('(hover: hover) and (prefers-reduced-motion: no-preference)', desktop),
        isTrue,
      );
      expect(
        evaluateMedia('(hover: hover) and (prefers-reduced-motion: no-preference)', reduced),
        isFalse,
      );
      expect(evaluateMedia('(prefers-reduced-motion: reduce)', reduced), isTrue);
    });

    test('区间写法 (width < 768px)', () {
      expect(evaluateMedia('(width < 768px)', phone), isTrue);
      expect(evaluateMedia('(width < 768px)', desktop), isFalse);
      expect(evaluateMedia('(width >= 768px)', desktop), isTrue);
      expect(evaluateMedia('(width >= 768px)', phone), isFalse);
      const MediaContext mid = MediaContext(viewportWidth: 500, viewportHeight: 800);
      expect(evaluateMedia('(400px <= width <= 700px)', mid), isTrue);
      expect(evaluateMedia('(400px <= width <= 700px)', phone), isFalse);
      expect(evaluateMedia('(400px <= width <= 700px)', desktop), isFalse);
      expect(evaluateMedia('(max-width: 767px)', phone), isTrue, reason: '经典写法不受影响');
    });

    test('forced-colors / prefers-reduced-transparency', () {
      expect(evaluateMedia('(forced-colors: active)', desktop), isFalse);
      expect(evaluateMedia('(forced-colors: none)', desktop), isTrue);
      expect(evaluateMedia('(prefers-reduced-transparency: reduce)', desktop), isFalse);
    });

    test('@supports 按已建模属性求值', () {
      expect(evaluateSupports('(height: 100dvh)', supportedProperties: knownLonghands), isTrue);
      expect(evaluateSupports('not (animation-timeline: scroll())',
          supportedProperties: knownLonghands), isTrue);
      expect(
        evaluateSupports('(mask-mode: alpha) and (mask-image: url("")',
            supportedProperties: knownLonghands),
        isFalse,
        reason: '未建模的属性判为不支持',
      );
      expect(evaluateSupports('selector(::-webkit-scrollbar)'), isTrue);
    });
  });

  group('缺口回归：容器查询', () {
    test('命名容器忽略名字、按传入尺寸求值', () {
      expect(evaluateContainer('model-row (max-width: 440px)', containerWidth: 400), isTrue);
      expect(evaluateContainer('model-row (max-width: 440px)', containerWidth: 900), isFalse);
      expect(evaluateContainer('(max-width: 460px)', containerWidth: 400), isTrue);
    });

    test('区间写法与 scroll-state()', () {
      expect(evaluateContainer('plugin-page-bar (width < 600px)', containerWidth: 500), isTrue);
      expect(evaluateContainer('plugin-page-bar (width < 600px)', containerWidth: 700), isFalse);
      expect(evaluateContainer('scroll-state(scrollable: bottom)', containerWidth: 500), isFalse);
    });
  });

  group('缺口回归：值与单位', () {
    test('calc() 里的 var() 会先展开再求值', () {
      final CssStyleSheet sheet = CssParser(r'''
        :root { --gap: 24px; }
        .a { width: calc(100% - var(--gap)); }
        .b { margin-left: calc(-1 * var(--gap)); }
        .c { padding: 0 calc(var(--gap) + 16px); }
      ''').parse();
      final ComputedStyle a =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'a'}), media: desktop);
      expect(a.width!.pxOrNull(a.context, percentBase: 200), 176);

      final ComputedStyle b =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'b'}), media: desktop);
      expect(b.marginLeft!.pxOrNull(b.context), -24);

      final ComputedStyle c =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'c'}), media: desktop);
      expect(c.paddingLeft!.pxOrNull(c.context), 40);
    });

    test('容器单位与视口变体单位', () {
      const ValueContext ctx = ValueContext(
        viewportWidth: 1000,
        viewportHeight: 800,
        containerWidth: 300,
        containerHeight: 200,
      );
      expect(tryParseLength('100cqw')!.toPx(ctx), 300);
      expect(tryParseLength('50cqh')!.toPx(ctx), 100);
      expect(tryParseLength('10cqi')!.toPx(ctx), 30);
      expect(tryParseLength('100dvh')!.toPx(ctx), 800);
      expect(tryParseLength('10svw')!.toPx(ctx), 100);
      expect(tryParseLength('1lh')!.toPx(ctx.copyWith(lineHeight: 24)), 24);
      expect(tryParseLength('100cqw')!.toPx(const ValueContext(viewportWidth: 1000)), 1000,
          reason: '容器未知时回退视口');
    });

    test('color-mix() 预乘 alpha 混合', () {
      expect(tryParseColor('color-mix(in srgb, #F59E0B 18%, transparent)'),
          const CssColor(245, 158, 11, 0.18));
      expect(tryParseColor('color-mix(in srgb, #FFFFFF 50%, #000000)'),
          const CssColor(128, 128, 128));
      expect(tryParseColor('color-mix(in srgb, red, blue)'),
          const CssColor(128, 0, 128));
    });
  });

  group('缺口回归：关键字', () {
    test('currentColor 取元素自身的 color', () {
      final CssStyleSheet sheet =
          CssParser('.a { color: #123456; border-top: 1px solid currentColor; }').parse();
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'a'}), media: desktop);
      expect(style.borderTopColor, const CssColor(0x12, 0x34, 0x56));
    });

    test('inherit 取父元素的同名长属性', () {
      final CssStyleSheet sheet = CssParser(r'''
        .p { border-radius: 20px; color: #ABCDEF; }
        .c { border-radius: inherit; color: inherit; }
      ''').parse();
      final ComputedStyle parent =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'p'}), media: desktop);
      final ComputedStyle child = computeStyle(
        sheet: sheet,
        element: ElementPath(
          tag: 'div',
          classes: <String>{'c'},
          parent: ElementPath(tag: 'div', classes: <String>{'p'}),
        ),
        media: desktop,
        parentStyle: parent,
      );
      expect(child.borderTopLeftRadius!.pxOrNull(child.context), 20);
      expect(child.color, const CssColor(0xAB, 0xCD, 0xEF));
    });

    test('-webkit-line-clamp 与 display: -webkit-box', () {
      final CssStyleSheet sheet = CssParser(
        '.t { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 3; overflow: hidden; }',
      ).parse();
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'t'}), media: desktop);
      expect(style.effectiveLineClamp, 3);
      expect(style.usesEllipsis, isTrue);
      expect(style.display, '-webkit-box');
    });

    test('尺寸关键字与 margin: auto 有显式的判断辅助', () {
      final CssStyleSheet sheet = CssParser(
        '.a { width: fit-content; height: max-content; margin-left: auto; margin-right: auto; }',
      ).parse();
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'a'}), media: desktop);
      expect(style.width, isNull);
      expect(style.widthIsIntrinsic, isTrue);
      expect(style.heightIsIntrinsic, isTrue);
      expect(style.marginLeftIsAuto, isTrue);
      expect(style.marginRightIsAuto, isTrue);
    });
  });

  group('缺口回归：backdrop-filter 与网格属性', () {
    test('backdrop-filter 解析出模糊半径', () {
      final CssStyleSheet sheet = CssParser(
        '.a { background: rgba(0, 0, 0, 0.5); backdrop-filter: blur(40px) saturate(150%); }',
      ).parse();
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'a'}), media: desktop);
      expect(style.backdropFilter, 'blur(40px) saturate(150%)');
      expect(style.backdropBlurRadius, 40);
    });

    test('未建模属性仍然保留在 declarations 里，同时进入 unsupported', () {
      final CssStyleSheet sheet = CssParser(
        '.a { grid-template-columns: repeat(2, minmax(0, 1fr)); pointer-events: none; }',
      ).parse();
      final CascadeResult result = cascadeDeclarations(
        sheet: sheet,
        element: ElementPath(tag: 'div', classes: <String>{'a'}),
        media: desktop,
      );
      expect(result.unsupported, contains('grid-template-columns'));
      expect(result.declarations['grid-template-columns'], 'repeat(2, minmax(0, 1fr))');
      expect(result.declarations['pointer-events'], 'none');
    });

    test('container 简写拆成 container-name / container-type', () {
      final CssStyleSheet sheet =
          CssParser('.a { container: card / inline-size; }').parse();
      final ComputedStyle style =
          computeStyle(sheet: sheet, element: ElementPath(tag: 'div', classes: <String>{'a'}), media: desktop);
      expect(style.containerName, 'card');
      expect(style.containerType, 'inline-size');
      expect(style.isQueryContainer, isTrue);
    });
  });
}
