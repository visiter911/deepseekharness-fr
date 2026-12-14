/// 计算样式 → Flutter 文本样式 / 文本 Widget。
///
/// 映射关系与已知差异：
/// - font-size → TextStyle.fontSize（px 与 Flutter 的逻辑像素同量纲）。
/// - font-weight: 500 → FontWeight.w500；数值按最近的百位档位吸附（350 → w400）。
/// - line-height: 1.5 → TextStyle.height = 1.5。CSS 的倍数行高就是
///   「行高 = 倍数 × 字号」，Flutter 的 height 也是同一个定义，直接对应。
///   若上层给的是像素行高，请自行除以字号再传（本层不做单位猜测）。
/// - letter-spacing / word-spacing → letterSpacing / wordSpacing。
/// - color → TextStyle.color；**不传时继承外层 DefaultTextStyle**，
///   因此单独使用本层不需要注入调色板（颜色由 css 层算好后写进 RenderStyle）。
/// - font-family：接受 CSS 字体栈，但只会取**第一个**字体名；monospace 映射到
///   仓库统一的 DshFonts.code，sans-serif / serif / system-ui / -apple-system
///   这类泛型族交给平台默认（返回 null）。
/// - text-align → TextAlign（start/end 保留方向语义）。
/// - text-overflow → TextOverflow；white-space: nowrap | pre → softWrap: false。
/// - maxLines → Text.maxLines。
/// - 不支持：text-indent、text-transform、text-decoration 简写、
///   font-variant / font-feature-settings、CSS 空白折叠（连续空格合并）、
///   word-break / hyphens。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'widget_builder.dart';

/// 计算样式 → [TextStyle]。
///
/// 返回的样式 inherit == true，会与外层 DefaultTextStyle 合并，
/// 因此子节点省略的字段（例如颜色）能自然继承。
TextStyle fromCss(RenderStyle style) {
  return TextStyle(
    fontSize: style.fontSize,
    fontWeight: fontWeightFromCss(style.fontWeight),
    fontFamily: fontFamilyFromCss(style.fontFamily),
    height: style.lineHeight,
    letterSpacing: style.letterSpacing,
    wordSpacing: style.wordSpacing,
    color: style.textColor,
  );
}

/// CSS 数值字重 → [FontWeight]。
///
/// CSS Fonts 4 允许 1~1000 的任意整数，Flutter 只有 100 的整数倍九档，
/// 这里按最近的档位吸附（350 → 400、550 → 600），null 表示继承。
FontWeight? fontWeightFromCss(int? weight) {
  if (weight == null) return null;
  final index = (weight / 100).round().clamp(1, 9);
  return FontWeight.values[index - 1];
}

/// CSS 字体栈 → Flutter 字体名。
///
/// Flutter 不能吃字体栈，只认单个 family；取栈里第一个具名族，
/// 泛型族（sans-serif/serif/system-ui/-apple-system 等）返回 null 交给平台默认。
String? fontFamilyFromCss(String? cssFontFamily) {
  if (cssFontFamily == null) return null;
  final first = cssFontFamily.split(',').first.trim();
  if (first.isEmpty) return null;
  final name = first.replaceAll('"', '').replaceAll("'", '').trim();
  switch (name.toLowerCase()) {
    case 'monospace':
      return DshFonts.code;
    case 'sans-serif':
    case 'serif':
    case 'system-ui':
    case 'ui-sans-serif':
    case '-apple-system':
    case 'blinkmacsystemfont':
    case 'inherit':
    case 'initial':
    case 'unset':
      return null;
    default:
      return name;
  }
}

/// CSS text-align → [TextAlign]。
TextAlign? textAlignFromCss(String? value) {
  switch (value?.toLowerCase()) {
    case 'left':
      return TextAlign.left;
    case 'right':
      return TextAlign.right;
    case 'center':
      return TextAlign.center;
    case 'justify':
      return TextAlign.justify;
    case 'start':
      return TextAlign.start;
    case 'end':
      return TextAlign.end;
    default:
      return null;
  }
}

/// CSS text-overflow → [TextOverflow]。
TextOverflow? textOverflowFromCss(String? value) {
  switch (value?.toLowerCase()) {
    case 'ellipsis':
      return TextOverflow.ellipsis;
    case 'clip':
      return TextOverflow.clip;
    case 'fade':
      return TextOverflow.fade;
    case 'visible':
      return TextOverflow.visible;
    default:
      return null;
  }
}

/// CSS white-space → 是否允许软换行。
///
/// nowrap 与 pre 都不换行（pre 保留换行符和空格，Flutter 的 Text 默认就保留
/// 换行符）；normal / pre-wrap / pre-line 允许换行。
bool softWrapFromCss(String? whiteSpace) {
  switch (whiteSpace?.toLowerCase()) {
    case 'nowrap':
    case 'pre':
      return false;
    default:
      return true;
  }
}

/// 文本节点 → [Text]。
///
/// 文本盒子由调用方的 Positioned.fill 给出紧约束，textAlign 因此在整行宽内生效。
///
/// [style] 一般就是 [RenderNode.style]；动效节点传逐帧插值后的样式（见
/// widget_builder.dart 的动效小节），这样字色/字号能跟着 transition 走。
Text buildText(RenderNode node, {RenderStyle? style}) {
  final RenderStyle effective = style ?? node.style;
  return Text(
    node.text ?? '',
    key: ValueKey('render-text-${node.id}'),
    style: fromCss(effective),
    textAlign: textAlignFromCss(effective.textAlign),
    maxLines: effective.maxLines,
    overflow: textOverflowFromCss(effective.textOverflow),
    softWrap: softWrapFromCss(effective.whiteSpace),
  );
}
