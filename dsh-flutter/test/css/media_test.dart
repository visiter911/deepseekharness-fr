library;

/// @media / @container 求值单测。
import 'package:dsh_flutter/css/media.dart';
import 'package:test/test.dart';

void main() {
  const MediaContext desktop = MediaContext(
    viewportWidth: 1200,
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

  group('@media 宽度', () {
    test('max-width 命中与不命中', () {
      expect(evaluateMedia('(max-width: 767px)', phone), isTrue);
      expect(evaluateMedia('(max-width: 767px)', desktop), isFalse);
      expect(evaluateMedia('(max-width: 844px)', phone), isTrue);
    });

    test('min-width 命中与不命中', () {
      expect(evaluateMedia('(min-width: 768px)', desktop), isTrue);
      expect(evaluateMedia('(min-width: 768px)', phone), isFalse);
      expect(evaluateMedia('(min-width: 1200px)', desktop), isTrue);
    });

    test('height 与 em 单位', () {
      expect(evaluateMedia('(min-height: 800px)', desktop), isTrue);
      expect(evaluateMedia('(max-height: 800px)', desktop), isTrue);
      expect(evaluateMedia('(min-width: 48em)', desktop), isTrue);
      expect(evaluateMedia('(min-width: 48em)', phone), isFalse);
    });
  });

  group('@media 输入特性', () {
    test('hover', () {
      expect(evaluateMedia('(hover: hover)', desktop), isTrue);
      expect(evaluateMedia('(hover: hover)', phone), isFalse);
      expect(evaluateMedia('(hover: none)', phone), isTrue);
    });

    test('pointer', () {
      expect(evaluateMedia('(pointer: fine)', desktop), isTrue);
      expect(evaluateMedia('(pointer: coarse)', phone), isTrue);
      expect(evaluateMedia('(pointer: coarse)', desktop), isFalse);
    });

    test('orientation 与 prefers-color-scheme', () {
      expect(evaluateMedia('(orientation: landscape)', desktop), isTrue);
      expect(evaluateMedia('(orientation: portrait)', phone), isTrue);
      expect(evaluateMedia('(prefers-color-scheme: dark)',
          const MediaContext(colorScheme: 'dark')), isTrue);
      expect(evaluateMedia('(prefers-color-scheme: dark)', desktop), isFalse);
    });
  });

  group('@media 组合', () {
    test('and 要求全部满足', () {
      expect(evaluateMedia('(hover: hover) and (min-width: 768px)', desktop), isTrue);
      expect(evaluateMedia('(hover: hover) and (min-width: 768px)', phone), isFalse);
      expect(evaluateMedia('(min-width: 768px) and (pointer: coarse)', desktop), isFalse);
    });

    test('逗号是或关系', () {
      expect(evaluateMedia('(max-width: 400px), (hover: hover)', desktop), isTrue);
      expect(evaluateMedia('(max-width: 400px), (pointer: coarse)', phone), isTrue);
      expect(evaluateMedia('(max-width: 400px), (max-height: 100px)', desktop), isFalse);
    });

    test('not 与 only 前缀', () {
      expect(evaluateMedia('not (hover: hover)', phone), isTrue);
      expect(evaluateMedia('not (hover: hover)', desktop), isFalse);
      expect(evaluateMedia('only screen and (min-width: 768px)', desktop), isTrue);
    });

    test('媒体类型与空查询', () {
      expect(evaluateMedia('screen', desktop), isTrue);
      expect(evaluateMedia('all', desktop), isTrue);
      expect(evaluateMedia('print', desktop), isFalse);
      expect(evaluateMedia('', desktop), isTrue);
      expect(evaluateMedia('unknown-type', desktop), isFalse);
    });

    test('未知特性判 false', () {
      expect(evaluateMedia('(aspect-ratio: 16/9)', desktop), isFalse);
      expect(evaluateMedia('(min-resolution: 2dppx)', desktop), isFalse);
    });
  });

  group('@container', () {
    test('宽度查询', () {
      expect(
        evaluateContainer('(min-width: 400px)', containerWidth: 500, containerHeight: 600),
        isTrue,
      );
      expect(
        evaluateContainer('(max-width: 400px)', containerWidth: 500, containerHeight: 600),
        isFalse,
      );
      expect(evaluateContainer('(max-width: 400px)', containerWidth: 320), isTrue);
    });

    test('高度查询', () {
      expect(evaluateContainer('(min-height: 100px)', containerHeight: 120), isTrue);
      expect(evaluateContainer('(min-height: 100px)', containerHeight: 80), isFalse);
      expect(evaluateContainer('(height: 120px)', containerHeight: 120), isTrue);
    });

    test('尺寸缺失或查询为空判 false', () {
      expect(evaluateContainer('(min-width: 400px)'), isFalse);
      expect(evaluateContainer(''), isFalse);
      expect(evaluateContainer('(min-aspect-ratio: 1/1)', containerWidth: 500), isFalse);
    });

    test('逗号或关系', () {
      expect(
        evaluateContainer('(max-width: 100px), (min-width: 400px)',
            containerWidth: 500, containerHeight: 100),
        isTrue,
      );
    });
  });

  group('MediaContext', () {
    test('copyWith 与 valueContext', () {
      final MediaContext wider = desktop.copyWith(viewportWidth: 1600);
      expect(wider.viewportWidth, 1600);
      expect(wider.viewportHeight, desktop.viewportHeight);
      expect(desktop.valueContext.viewportWidth, 1200);
      expect(desktop.valueContext.viewportHeight, 800);
    });

    test('fromViewport', () {
      final MediaContext ctx = MediaContext.fromViewport(375, 812, pointerCoarse: true);
      expect(ctx.pointerCoarse, isTrue);
      expect(ctx.viewportWidth, 375);
    });
  });
}
