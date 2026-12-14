/// 第一趟：内容 intrinsic 尺寸测量（纯 Dart，不依赖 Flutter）。
///
/// 实现范围：
/// - 叶子节点：通过 [LayoutNode.measure] 回调按给定 maxWidth 量内容尺寸；
/// - flex 容器：按 flexDirection / flexWrap / gap 汇总子项 intrinsic 尺寸；
///   nowrap 时主轴取子项之和、交叉轴取最大值；wrap 时按可用主轴尺寸断行，
///   主轴取最宽一行、交叉轴取各行之和加行间距；
/// - 显式 width/height（按 box-sizing 换算成 border-box）、min/max、aspectRatio 一并参与；
/// - padding / border 计入 border-box，margin 不计入自身尺寸（只在向上折算可用宽度时扣掉）；
/// - display:none 与 position:absolute 的子节点不参与 intrinsic 汇总。
///
/// 已知差异：
/// - 单趟近似：子项之间不互相影响，column 容器里依赖父宽度的百分比尺寸不支持；
/// - 不支持百分比尺寸、writing-mode（一律 horizontal-tb）、baseline 对齐；
/// - alignContent / alignItems: stretch 不改变 intrinsic 结果（只影响最终布局）；
/// - 文本断行由回调按传入的 maxWidth 自行决定，本文件不做断行。
library;

import 'dart:math' as math;

import 'node.dart';

/// 汇总一个节点的 border-box intrinsic 尺寸。
///
/// [maxWidth] / [maxHeight] 是本节点 border-box 可用的上限，
/// [double.infinity] 表示不限制。
IntrinsicSize intrinsicBorderBox(
  LayoutNode node, {
  double maxWidth = double.infinity,
  double maxHeight = double.infinity,
}) {
  final style = node.style;
  final insetsW = style.horizontalInsets;
  final insetsH = style.verticalInsets;

  var explicitW = styleBorderBoxWidth(style);
  var explicitH = styleBorderBoxHeight(style);
  final ratio = style.aspectRatio;
  if (ratio != null && ratio > 0) {
    if (explicitW != null && explicitH == null) {
      explicitH = explicitW / ratio;
    } else if (explicitH != null && explicitW == null) {
      explicitW = explicitH * ratio;
    }
  }

  // 内容盒可用上限：给了显式尺寸就按显式尺寸的反推，否则按父容器给的上限。
  final limitW = explicitW != null
      ? math.max(0.0, explicitW - insetsW)
      : (maxWidth.isFinite ? math.max(0.0, maxWidth - insetsW) : double.infinity);
  final limitH = explicitH != null
      ? math.max(0.0, explicitH - insetsH)
      : (maxHeight.isFinite ? math.max(0.0, maxHeight - insetsH) : double.infinity);

  double contentW;
  double contentH;
  final flow = node.flowChildren;

  if (flow.isEmpty) {
    final measured = node.measure == null
        ? const IntrinsicSize(0, 0)
        : node.measure!(limitW);
    contentW = _finite(measured.width);
    contentH = _finite(measured.height);
  } else {
    final isRow = style.isRowDirection;
    final multiline = style.isMultiline;

    final mainSizes = <double>[];
    final crossSizes = <double>[];
    for (final child in flow) {
      final cs = child.style;
      final marginW = cs.marginLeft + cs.marginRight;
      final marginH = cs.marginTop + cs.marginBottom;

      // 主轴：nowrap 时不限制（可溢出）；wrap 时受容器主轴上限约束。
      final childLimitW = isRow
          ? (multiline && limitW.isFinite ? math.max(0.0, limitW - marginW) : double.infinity)
          : (limitW.isFinite ? math.max(0.0, limitW - marginW) : double.infinity);
      final childLimitH = isRow
          ? (limitH.isFinite ? math.max(0.0, limitH - marginH) : double.infinity)
          : (multiline && limitH.isFinite ? math.max(0.0, limitH - marginH) : double.infinity);

      final childSize = intrinsicBorderBox(
        child,
        maxWidth: childLimitW,
        maxHeight: childLimitH,
      );
      mainSizes.add((isRow ? childSize.width : childSize.height) +
          (isRow ? marginW : marginH));
      crossSizes.add((isRow ? childSize.height : childSize.width) +
          (isRow ? marginH : marginW));
    }

    final mainGap = (isRow ? style.columnGap : style.rowGap) ?? 0.0;
    final crossGap = (isRow ? style.rowGap : style.columnGap) ?? 0.0;
    final mainLimit = isRow ? limitW : limitH;

    // 断行：nowrap 恒为一行；wrap 按主轴上限断行。
    final lineMain = <double>[];
    final lineCross = <double>[];
    var currentMain = 0.0;
    var currentCross = 0.0;
    var inLine = false;
    for (var i = 0; i < mainSizes.length; i++) {
      final outerMain = mainSizes[i];
      final cross = crossSizes[i];
      if (!inLine) {
        currentMain = outerMain;
        currentCross = cross;
        inLine = true;
        continue;
      }
      final next = currentMain + mainGap + outerMain;
      if (multiline && mainLimit.isFinite && next > mainLimit + 0.0001) {
        lineMain.add(currentMain);
        lineCross.add(currentCross);
        currentMain = outerMain;
        currentCross = cross;
      } else {
        currentMain = next;
        currentCross = math.max(currentCross, cross);
      }
    }
    if (inLine) {
      lineMain.add(currentMain);
      lineCross.add(currentCross);
    }

    final containerMain = lineMain.isEmpty
        ? 0.0
        : (multiline
            ? lineMain.reduce(math.max)
            : lineMain.first);
    final containerCross = lineCross.isEmpty
        ? 0.0
        : (multiline
            ? lineCross.fold<double>(0, (a, b) => a + b) +
                crossGap * (lineCross.length - 1)
            : lineCross.first);

    contentW = isRow ? containerMain : containerCross;
    contentH = isRow ? containerCross : containerMain;
  }

  if (explicitW != null) {
    contentW = math.max(0.0, explicitW - insetsW);
  }
  if (explicitH != null) {
    contentH = math.max(0.0, explicitH - insetsH);
  }

  var width = explicitW ?? (contentW + insetsW);
  var height = explicitH ?? (contentH + insetsH);

  if (ratio != null && ratio > 0) {
    if (explicitW == null && explicitH == null) {
      // 两边都 auto：宽度由内容决定，高度按比例推导。
      height = width / ratio;
    }
  }

  if (!width.isFinite) {
    width = 0;
  }
  if (!height.isFinite) {
    height = 0;
  }
  width = clampWidth(style, width);
  height = clampHeight(style, height);
  return IntrinsicSize(width, height);
}

double _finite(double value) => value.isFinite && value > 0 ? value : 0.0;
