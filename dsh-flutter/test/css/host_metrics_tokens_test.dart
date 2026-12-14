/// 宿主度量令牌必须真的落到合成文档的基座上。
///
/// 背景：插件 CSS 里大量出现
///   width: calc(100% - var(--dsh-composer-side-clearance) - ...)
///   max-width: calc(var(--dsh-composer-card-max-width) - var(--dsh-composer-dock-inset))
/// 这类表达式。只要 var() 解不出来，整条声明就按「计算值阶段失效」丢掉，
/// 于是 TODO 面板与目标条这类卡片没有宽度约束，被父容器裁掉一截。
///
/// 这些变量原本由 ui-conversation 的 ConversationRoot.module.css 在**对话根元素**
/// 上声明；宿主单独渲染一个 slot 时没有那棵对话树，只能由 goal_tokens.css
/// 在合成文档的 html/body 上补一份。这里守的就是「补的那一份真的能求值」。
library;

import 'dart:io';

import 'package:dsh_flutter/css/cascade.dart';
import 'package:dsh_flutter/css/media.dart';
import 'package:dsh_flutter/css/parser.dart';
import 'package:dsh_flutter/css/selector.dart';
import 'package:dsh_flutter/css/style.dart' show CssDimension;
import 'package:dsh_flutter/css/value.dart';
import 'package:test/test.dart';

const String _tokensPath = 'assets/css/goal_tokens.css';

const MediaContext _media = MediaContext(viewportWidth: 320, viewportHeight: 620);

void main() {
  late CssStyleSheet sheet;
  late ComputedStyle rootStyle;

  setUpAll(() {
    final File file = File(_tokensPath);
    expect(file.existsSync(), isTrue, reason: '缺少 $_tokensPath');
    sheet = CssParser(file.readAsStringSync()).parse();
    rootStyle = computeScopeRootStyle(sheet: sheet, media: _media);
  });

  test('body 基座上能取到 composer 度量令牌', () {
    final Map<String, String> custom = rootStyle.customProperties;
    for (final String name in <String>[
      '--dsh-chat-content-width',
      '--dsh-composer-card-max-width',
      '--dsh-composer-side-clearance',
      '--dsh-composer-dock-inset',
      '--dsh-content-font-size',
      '--dsh-content-font-delta',
    ]) {
      expect(
        custom[name],
        isNotNull,
        reason: '合成文档的基座上没有 $name；插件 CSS 里的 var($name) 会解不出来',
      );
    }
  });

  test('nested var() 也能解到底（card-max-width 依赖 chat-content-width）', () {
    // 层叠阶段只做文本替换，结果是 calc(748px + 32px)；数值要再求一次。
    // 断言的是「内层 var() 已被替换成字面量」，而不是最终的 780px 普惠形式。
    final String? raw = rootStyle.customProperties['--dsh-composer-card-max-width'];
    expect(raw, isNotNull);
    expect(
      raw,
      isNot(contains('var(')),
      reason: '内层 var(--dsh-chat-content-width) 没有被替换，整条 calc 就永远算不出来',
    );
    final double? px = CssDimension.parse(raw!)?.pxOrNull(
      const ValueContext(viewportWidth: 320),
      percentBase: 320,
    );
    expect(px, 780.0, reason: '748px + 32px 应求值成 780px');
  });

  test('TODO 面板的 width / max-width 在整条链路里能算出来', () {
    // 这是 ui-conversation 的 TodoPanel.module.css 原文（去掉无关声明）。
    const String panel =
        '.lXshSW_root{box-sizing:border-box;'
        'width:calc(100% - var(--dsh-composer-side-clearance) - var(--dsh-composer-side-clearance)'
        ' - var(--dsh-composer-dock-inset) - var(--dsh-composer-dock-inset)'
        ' - var(--dsh-composer-dock-inset) - var(--dsh-composer-dock-inset));'
        'max-width:calc(var(--dsh-composer-card-max-width)'
        ' - var(--dsh-composer-dock-inset) - var(--dsh-composer-dock-inset)'
        ' - var(--dsh-composer-dock-inset) - var(--dsh-composer-dock-inset));'
        'border:1px solid #888;background:#eee;border-radius:12px;flex:none;margin:0 auto;overflow:hidden}';

    final CssStyleSheet full = CssParser(
      File(_tokensPath).readAsStringSync() + panel,
    ).parse();
    final ComputedStyle base = computeScopeRootStyle(sheet: full, media: _media);
    final ComputedStyle style = computeStyle(
      sheet: full,
      element: ElementPath(
        tag: 'section',
        classes: <String>{'lXshSW_root'},
        parent: scopeRootBody(),
      ),
      media: _media,
      parentStyle: base,
    );

    expect(style.width, isNotNull, reason: 'width 不该因为 var() 解不开而丢掉');
    expect(style.maxWidth, isNotNull, reason: 'max-width 不该因为 var() 解不开而丢掉');
    // 100% - 16 - 16 - 8*4 = 100% - 64px；容器 320 时 = 256px。
    expect(
      style.width!.pxOrNull(const ValueContext(viewportWidth: 320), percentBase: 320),
      256.0,
    );
    // 780 - 8*4 = 748px（被容器宽度夹住前）。
    expect(
      style.maxWidth!.pxOrNull(const ValueContext(viewportWidth: 320), percentBase: 320),
      748.0,
    );
  });

  test('令牌不再挂在 :root 上（否则会跟着每棵子树走）', () {
    final String source = File(_tokensPath).readAsStringSync();
    final RegExp rule = RegExp(r'\n:root\s*\{');
    expect(
      rule.hasMatch(source),
      isFalse,
      reason: ':root 在本仓库的选择器求值里等于「没有父元素」，'
          '合成文档的每个渲染根都会命中，令牌会逐棵树重复声明；'
          '应写成 html, body。',
    );
  });
}
