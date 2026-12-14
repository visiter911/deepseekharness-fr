/// 基于 Flutter TextPainter 的真实文本测量与 CSS white-space / overflow 排版。
///
/// 实现范围：
/// - 字体：fontSize / fontWeight(100-900) / fontFamily / lineHeight(无单位倍数) / letterSpacing / wordSpacing，
///   全部映射到 TextStyle；lineHeight 使用 TextStyle.height（CSS 语义一致：行高 = fontSize x 倍数），
///   并配合 StrutStyle(forceStrutHeight: true) 保证混排字体下行高一致。
/// - white-space：normal / nowrap / pre / pre-wrap / pre-line（预处理见 prepareText）。
/// - overflow：visible / hidden / ellipsis（单行 maxLines: 1 / 多行 maxLines: N）。
/// - text-align：left / right / center / justify / start / end。
/// - 中英文混排断行完全交给 Flutter 的 ICU / LineBreaker，本文件不做自研断行。
///
/// 已知差异 / 不做的事：
/// - 不做 bidi 重排、不实现 unicode-bidi：方向由调用方给（TextSpec.textDirection，默认 ltr）。
/// - 不实现 text-transform / font-variant / text-indent / text-shadow / tab-size。
/// - 不实现 CSS 的 white-space: break-spaces；pre 不换行，pre-wrap 才换行。
/// - 折叠空白按 Unicode 通用空白处理（空格 / Tab / 换行 / 全角空格 U+3000 都算空白）。
/// - width 返回文本自身占用宽度（inline 语义），不模拟块级元素填满包含块；
///   需要块宽由调用方取 maxWidth。
/// - ellipsis 的省略号固定 U+2026，与 CSS text-overflow: ellipsis 视觉一致，但字符不可配。
/// - overflow: hidden 不裁剪文本内容，仅表示不加省略号（裁剪由绘制层的 clip 负责）。
/// - 空字符串：按「一个空行」处理（width = 0，height = 一个行高，lineCount = 1）。
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// CSS white-space 取值子集。
enum WhiteSpace {
  /// 折叠空白、允许换行。
  normal,

  /// 折叠空白、不换行。
  nowrap,

  /// 保留空白与换行、不自动换行。
  pre,

  /// 保留空白、允许换行。
  preWrap,

  /// 折叠空格、保留换行。
  preLine,
}

/// CSS overflow（文本部分）。
enum TextOverflowCss {
  /// 不裁剪（可能溢出）。
  visible,

  /// 裁剪超出部分，不加省略号。
  hidden,

  /// 超出部分用 ... 省略（CSS 仅对单行有效，这里支持多行 maxLines）。
  ellipsis,
}

/// CSS text-align。
enum TextAlignCss { start, end, left, right, center, justify }

/// 一次文本测量的输入。
class TextSpec {
  const TextSpec({
    required this.text,
    this.fontSize = 14,
    this.fontWeight = 400,
    this.fontFamily,
    this.lineHeight = 1.2,
    this.letterSpacing = 0,
    this.wordSpacing = 0,
    this.textAlign = TextAlignCss.left,
    this.whiteSpace = WhiteSpace.normal,
    this.overflow = TextOverflowCss.visible,
    this.maxLines,
    this.textDirection = TextDirection.ltr,
  });

  /// 原始文本（未做 white-space 预处理）。
  final String text;

  /// CSS font-size，px。
  final double fontSize;

  /// CSS font-weight，100-900（会 clamp 到合法区间并映射到 [FontWeight]）。
  final int fontWeight;

  /// CSS font-family；null 用系统默认。
  final String? fontFamily;

  /// CSS 无单位 line-height（倍数，行高 = fontSize x lineHeight）。<= 0 表示 normal。
  final double lineHeight;

  /// CSS letter-spacing，px（可负）。
  final double letterSpacing;

  /// CSS word-spacing，px（Flutter 只作用于空格字符）。
  final double wordSpacing;

  /// CSS text-align。
  final TextAlignCss textAlign;

  /// CSS white-space。
  final WhiteSpace whiteSpace;

  /// CSS overflow（文本裁剪方式）。
  final TextOverflowCss overflow;

  /// 最大行数；null 表示不限。[TextOverflowCss.ellipsis] 下 null 视为 1 行。
  final int? maxLines;

  /// 文本方向（不做 bidi 重排，仅用于 TextPainter 的基础方向）。
  final TextDirection textDirection;
}

/// 测量结果。
class TextMetrics {
  const TextMetrics({
    required this.width,
    required this.height,
    required this.lineCount,
    required this.didEllipsis,
    required this.lineHeightPx,
  });

  /// 文本占用宽度（px）。
  final double width;

  /// 文本占用高度（px），= 行数 x 行高（最后一行也按完整行高）。
  final double height;

  /// 排版后的行数（受 maxLines 限制后的可见行数）。
  final int lineCount;

  /// 是否发生了省略号截断（仅 ellipsis 且内容超出时为 true）。
  final bool didEllipsis;

  /// 单行行高（px）。
  final double lineHeightPx;

  @override
  String toString() =>
      'TextMetrics(w: $width, h: $height, lines: $lineCount, ellipsis: $didEllipsis)';
}

final RegExp _whitespaceRun = RegExp(r'[\s\u3000]+');
final RegExp _horizontalWhitespaceRun = RegExp(r'[ \t\f\r\v\u3000]+');

/// 按 CSS white-space 规则预处理文本。
///
/// - normal / nowrap：所有空白（含换行）折叠为单个空格，并去掉首尾空白。
/// - pre / pre-wrap：原样保留（换行由排版层处理）。
/// - pre-line：折叠空格/Tab、去掉行尾空白、保留换行。
String prepareText(String raw, WhiteSpace whiteSpace) {
  switch (whiteSpace) {
    case WhiteSpace.pre:
    case WhiteSpace.preWrap:
      return raw;
    case WhiteSpace.normal:
    case WhiteSpace.nowrap:
      return raw.replaceAll(_whitespaceRun, ' ').trim();
    case WhiteSpace.preLine:
      final collapsed = raw.replaceAll(_horizontalWhitespaceRun, ' ');
      final lines = collapsed.split('\n');
      final trimmed = lines.map((line) => _trimRight(line)).join('\n');
      return _trimLeft(trimmed);
  }
}

String _trimRight(String s) {
  var end = s.length;
  while (end > 0 && _isTrimSpace(s.codeUnitAt(end - 1))) {
    end--;
  }
  return s.substring(0, end);
}

String _trimLeft(String s) {
  var start = 0;
  while (start < s.length && _isTrimSpace(s.codeUnitAt(start))) {
    start++;
  }
  return s.substring(start);
}

bool _isTrimSpace(int unit) =>
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D;

/// 测量文本。需要 Flutter binding 已初始化（测试里用 WidgetsFlutterBinding.ensureInitialized()）。
///
/// [maxWidth] 为 null 表示不限宽（不会自动换行，white-space 语义照常）。
TextMetrics measureText(TextSpec spec, {double? maxWidth}) {
  final prepared = prepareText(spec.text, spec.whiteSpace);
  final heightMultiplier = spec.lineHeight > 0 ? spec.lineHeight : null;
  final lineHeightPx = spec.fontSize * (heightMultiplier ?? 1.0);

  if (prepared.isEmpty) {
    return TextMetrics(
      width: 0,
      height: lineHeightPx,
      lineCount: 1,
      didEllipsis: false,
      lineHeightPx: lineHeightPx,
    );
  }

  final style = TextStyle(
    fontSize: spec.fontSize,
    fontWeight: _fontWeight(spec.fontWeight),
    fontFamily: spec.fontFamily,
    height: heightMultiplier,
    letterSpacing: spec.letterSpacing,
    wordSpacing: spec.wordSpacing,
    leadingDistribution: TextLeadingDistribution.even,
  );

  final noWrap =
      spec.whiteSpace == WhiteSpace.nowrap || spec.whiteSpace == WhiteSpace.pre;

  final painter = TextPainter(
    text: TextSpan(text: prepared, style: style),
    textDirection: spec.textDirection,
    textAlign: _textAlign(spec.textAlign),
    maxLines: _effectiveMaxLines(spec),
    ellipsis: spec.overflow == TextOverflowCss.ellipsis ? '\u2026' : null,
    strutStyle: heightMultiplier == null
        ? null
        : StrutStyle(
            fontSize: spec.fontSize,
            fontFamily: spec.fontFamily,
            height: heightMultiplier,
            leadingDistribution: TextLeadingDistribution.even,
            forceStrutHeight: true,
          ),
  );

  final layoutWidth =
      noWrap || maxWidth == null ? double.infinity : math.max(0.0, maxWidth);
  painter.layout(maxWidth: layoutWidth);

  final metrics = painter.computeLineMetrics();
  final lineCount = metrics.isEmpty ? 1 : metrics.length;
  final width = painter.width;
  final height = lineCount * lineHeightPx;

  final result = TextMetrics(
    width: width,
    height: height,
    lineCount: lineCount,
    // didExceedMaxLines 在仅 maxLines 截断（无 ellipsis）时也为 true，
    // 这里只把真正加了省略号的情况记作 didEllipsis。
    didEllipsis:
        spec.overflow == TextOverflowCss.ellipsis && painter.didExceedMaxLines,
    lineHeightPx: lineHeightPx,
  );
  painter.dispose();
  return result;
}

int? _effectiveMaxLines(TextSpec spec) {
  if (spec.maxLines != null) return spec.maxLines;
  if (spec.overflow == TextOverflowCss.ellipsis) return 1;
  return null;
}

FontWeight _fontWeight(int cssWeight) {
  const buckets = <int>[100, 200, 300, 400, 500, 600, 700, 800, 900];
  final clamped = cssWeight.clamp(100, 900);
  var nearest = buckets.first;
  var best = (clamped - nearest).abs();
  for (final bucket in buckets) {
    final diff = (clamped - bucket).abs();
    if (diff < best) {
      best = diff;
      nearest = bucket;
    }
  }
  return switch (nearest) {
    100 => FontWeight.w100,
    200 => FontWeight.w200,
    300 => FontWeight.w300,
    400 => FontWeight.w400,
    500 => FontWeight.w500,
    600 => FontWeight.w600,
    700 => FontWeight.w700,
    800 => FontWeight.w800,
    _ => FontWeight.w900,
  };
}

TextAlign _textAlign(TextAlignCss align) {
  return switch (align) {
    TextAlignCss.start || TextAlignCss.left => TextAlign.left,
    TextAlignCss.end || TextAlignCss.right => TextAlign.right,
    TextAlignCss.center => TextAlign.center,
    TextAlignCss.justify => TextAlign.justify,
  };
}
