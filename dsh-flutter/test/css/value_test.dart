library;

/// 值解析单测。
import 'package:dsh_flutter/css/value.dart';
import 'package:test/test.dart';

void main() {
  const ValueContext ctx = ValueContext(
    fontSize: 16,
    rootFontSize: 16,
    viewportWidth: 1000,
    viewportHeight: 500,
  );

  group('长度', () {
    test('像素、em、rem、百分比', () {
      expect(tryParseLength('12px'), const CssLength(12, LengthUnit.px));
      expect(tryParseLength('1.5em')!.toPx(ctx), 24);
      expect(tryParseLength('2rem')!.toPx(ctx), 32);
      expect(tryParseLength('50%')!.toPx(ctx, percentBase: 200), 100);
      expect(tryParseLength('0'), CssLength.zero);
      expect(tryParseLength('0'), isNotNull);
      expect(tryParseLength('bold'), isNull);
    });

    test('视口单位', () {
      expect(tryParseLength('10vw')!.toPx(ctx), 100);
      expect(tryParseLength('10vh')!.toPx(ctx), 50);
      expect(tryParseLength('10vmin')!.toPx(ctx), 50);
      expect(tryParseLength('10vmax')!.toPx(ctx), 100);
    });

    test('pt 与其它绝对单位', () {
      expect(tryParseLength('12pt')!.toPx(ctx), closeTo(16, 1e-9));
      expect(tryParseLength('1in')!.toPx(ctx), 96);
      expect(tryParseLength('2.54cm')!.toPx(ctx), closeTo(96, 1e-9));
    });

    test('toCss 归一化', () {
      expect(const CssLength(12, LengthUnit.px).toCss(), '12px');
      expect(const CssLength(1.5, LengthUnit.em).toCss(), '1.5em');
      expect(const CssLength(50, LengthUnit.percent).toCss(), '50%');
    });
  });

  group('颜色', () {
    test('十六进制 3 / 4 / 6 / 8 位', () {
      expect(tryParseColor('#fff'), const CssColor(255, 255, 255));
      expect(tryParseColor('#f00'), const CssColor(255, 0, 0));
      expect(tryParseColor('#0f08'), const CssColor(0, 255, 0, 0x88 / 255.0));
      expect(tryParseColor('#112233'), const CssColor(0x11, 0x22, 0x33));
      expect(tryParseColor('#11223380')!.a, closeTo(0x80 / 255.0, 1e-9));
      expect(tryParseColor('#12345'), isNull);
    });

    test('rgb / rgba 两种语法', () {
      expect(tryParseColor('rgb(1, 2, 3)'), const CssColor(1, 2, 3));
      expect(tryParseColor('rgba(1, 2, 3, 0.5)'), const CssColor(1, 2, 3, 0.5));
      expect(tryParseColor('rgb(100% 0% 0%)'), const CssColor(255, 0, 0));
      expect(tryParseColor('rgb(0 0 0 / 25%)')!.a, closeTo(0.25, 1e-9));
    });

    test('hsl / hsla', () {
      expect(tryParseColor('hsl(0, 100%, 50%)'), const CssColor(255, 0, 0));
      expect(tryParseColor('hsl(120deg 100% 50%)'), const CssColor(0, 255, 0));
      expect(tryParseColor('hsla(240, 100%, 50%, 0.5)'), const CssColor(0, 0, 255, 0.5));
      expect(tryParseColor('hsl(0.5turn, 100%, 50%)'), const CssColor(0, 255, 255));
    });

    test('命名色与 transparent', () {
      expect(tryParseColor('red'), const CssColor(255, 0, 0));
      expect(tryParseColor('rebeccapurple'), const CssColor(0x66, 0x33, 0x99));
      expect(tryParseColor('transparent'), CssColor.transparent);
      expect(namedColors.length, 148);
      expect(tryParseColor('notacolor'), isNull);
    });

    test('审计 #112：color-mix 最终 alpha = 两端 alpha 加权 × min(1, total/100)', () {
      // 两端都显式给百分比、和 40% → 分量按 50/50 归一化，alpha 缩到 0.40。
      final CssColor partial = tryParseColor('color-mix(in srgb, red 20%, blue 20%)')!;
      expect(partial.a, closeTo(0.4, 1e-9));
      expect(partial.r, closeTo(127.5, 0.5));
      expect(partial.b, closeTo(127.5, 0.5));
      // 只给一端（另一端补成 100 - 该端）→ 和 = 100，不缩。
      expect(tryParseColor('color-mix(in srgb, red 20%, blue)')!.a, closeTo(1, 1e-9));
      expect(tryParseColor('color-mix(in srgb, red, blue 30%)')!.a, closeTo(1, 1e-9));
      expect(tryParseColor('color-mix(in srgb, red, blue)')!.a, closeTo(1, 1e-9));
      expect(tryParseColor('color-mix(in srgb, red 70%, blue 70%)')!.a, closeTo(1, 1e-9));
      // 「色 + transparent」：alpha 就是该色占的百分比。
      expect(tryParseColor('color-mix(in srgb, red 50%, transparent)')!.a, closeTo(0.5, 1e-9));
      expect(tryParseColor('color-mix(in srgb, red 18%, transparent)')!.a, closeTo(0.18, 1e-9));
      expect(tryParseColor('color-mix(in srgb, red 5%, transparent)')!.a, closeTo(0.05, 1e-9));
      // 函数色（带空格）作一端也要整段认，不能把 rgb(245, 切成半截。
      expect(
        tryParseColor('color-mix(in srgb, rgb(245, 158, 11) 18%, transparent)')!.a,
        closeTo(0.18, 1e-9),
      );
      expect(
        tryParseColor('color-mix(in srgb, rgb(245, 158, 11) 22%, transparent)')!.a,
        closeTo(0.22, 1e-9),
      );
      // 半透明端：加权和 0.75 × min(1, 50/100) = 0.375。
      final CssColor fading =
          tryParseColor('color-mix(in srgb, rgba(255, 0, 0, 0.5) 25%, blue 25%)')!;
      expect(fading.a, closeTo(0.375, 1e-9));
      // 加权和 0.8 × 0.4 = 0.32。
      final CssColor fading2 =
          tryParseColor('color-mix(in srgb, rgba(255, 0, 0, 0.6) 20%, blue 20%)')!;
      expect(fading2.a, closeTo(0.32, 1e-9));
    });

    test('审计 #113：rgb()/hsl() 支持紧贴的斜杠 alpha', () {
      expect(tryParseColor('rgb(0 0 0/50%)')!.a, closeTo(0.5, 1e-9));
      expect(tryParseColor('rgb(0 0 0/50%)'), const CssColor(0, 0, 0, 0.5));
      expect(tryParseColor('rgb(255 0 0/0.25)')!.a, closeTo(0.25, 1e-9));
      expect(tryParseColor('rgb(0,0,0/50%)')!.a, closeTo(0.5, 1e-9));
      expect(tryParseColor('rgb(0,0,0/.5)')!.a, closeTo(0.5, 1e-9));
      expect(tryParseColor('hsl(120 50% 50%/0.5)')!.a, closeTo(0.5, 1e-9));
      expect(tryParseColor('hsl(120, 50%, 50%/0.5)')!.a, closeTo(0.5, 1e-9));
      // 空格版仍然工作（回归）。
      expect(tryParseColor('rgb(0 0 0 / 50%)')!.a, closeTo(0.5, 1e-9));
    });

    test('审计 #113：rgb 百分比通道夹到 0..255', () {
      expect(tryParseColor('rgb(120% 0 0)'), const CssColor(255, 0, 0));
      expect(tryParseColor('rgb(-10% 0 0)'), const CssColor(0, 0, 0));
      expect(tryParseColor('rgb(50% 150% -5%)'), const CssColor(128, 255, 0));
    });

    test('argb 与混合', () {
      expect(const CssColor(0x12, 0x34, 0x56).argb, 0xFF123456);
      expect(CssColor.black.mix(CssColor.white, 0.5), const CssColor(128, 128, 128));
    });
  });

  group('数值与关键字', () {
    test('数字与百分比', () {
      expect(tryParseNumber('1.5'), const CssNumber(1.5));
      expect(tryParseNumber('-3'), const CssNumber(-3));
      expect(tryParseNumber('50%'), const CssNumber(50, isPercent: true));
      expect(tryParseNumber('12px'), isNull);
    });

    test('关键字', () {
      expect(tryParseKeyword('space-between'), const CssKeyword('space-between'));
      expect(tryParseKeyword('FLEX-START'), const CssKeyword('flex-start'));
      expect(tryParseKeyword('12px'), isNull);
    });

    test('parseValue 的值类型选择', () {
      expect(parseValue('center'), isA<CssKeyword>());
      expect(parseValue('red'), isA<CssColor>());
      expect(parseValue('12px'), isA<CssLength>());
      expect(parseValue('calc(100% - 12px)'), isA<CssCalc>());
      expect(parseValue('url(a.png)'), isA<CssFunction>());
      expect(parseValue(''), isNull);
    });
  });

  group('calc / min / max / clamp', () {
    test('四则与百分比混合', () {
      final CssCalc calc = tryParseCalc('calc(100% - 12px)')!;
      expect(calc.resolve(ctx, percentBase: 200), 188);
      expect(calc.absolutePx, isNull);
    });

    test('嵌套与乘法', () {
      final CssCalc calc = tryParseCalc('calc((100% - 2 * 10px) / 2)')!;
      expect(calc.resolve(ctx, percentBase: 100), 40);
    });

    test('min / max / clamp', () {
      expect(tryParseCalc('min(800px, calc(100vh - 48px))')!.resolve(ctx), 452);
      expect(tryParseCalc('max(24px, 10px)')!.resolve(ctx), 24);
      expect(tryParseCalc('clamp(10px, 5vw, 30px)')!.resolve(ctx), 30);
      expect(tryParseCalc('clamp(10px, 2vw, 30px)')!.resolve(ctx), 20);
    });

    test('审计 #114：clamp(MIN, VAL, MAX) 等价 max(MIN, min(VAL, MAX))，MIN 优先', () {
      // MIN > MAX 时取 MIN（不是把值压到 MAX）。
      expect(tryParseCalc('clamp(100px, 50px, 20px)')!.resolve(ctx), 100);
      expect(tryParseCalc('clamp(40px, 200px, 20px)')!.resolve(ctx), 40);
      // 正常区间保持不变。
      expect(tryParseCalc('clamp(10px, 50px, 30px)')!.resolve(ctx), 30);
      expect(tryParseCalc('clamp(10px, 5px, 30px)')!.resolve(ctx), 10);
      expect(tryParseCalc('clamp(10px, 20px, 30px)')!.resolve(ctx), 20);
      // 内嵌 min() 也被 MAX 约束住，MIN 仍优先。
      expect(tryParseCalc('clamp(100px, min(50px, 10px), 20px)')!.resolve(ctx), 100);
    });

    test('绝对 calc 可直接取值', () {
      expect(tryParseCalc('calc(24px + 2 * 8px)')!.absolutePx, 40);
      expect(tryParseCalc('calc(1px + 2)')!.absolutePx, 3);
    });

    test('非法表达式返回 null', () {
      expect(tryParseCalc('calc(1px + )'), isNull);
      expect(tryParseCalc('rgb(1,2,3)'), isNull);
    });
  });

  group('列表切分', () {
    test('顶层空白切分', () {
      expect(splitTopLevel('0 12px', whitespace: true), <String>['0', '12px']);
      expect(splitTopLevel('1px solid #ccc', whitespace: true), <String>['1px', 'solid', '#ccc']);
      expect(
        splitTopLevel('0 0 0 0.5px rgba(0, 0, 0, 0.2)', whitespace: true),
        <String>['0', '0', '0', '0.5px', 'rgba(0, 0, 0, 0.2)'],
      );
    });

    test('逗号与括号内部不切', () {
      expect(splitCommas('a, b(c, d), e'), <String>['a', 'b(c, d)', 'e']);
      expect(splitTopLevel('calc(1px + 2px) x', whitespace: true), <String>['calc(1px + 2px)', 'x']);
    });

    test('parseValueList', () {
      final List<CssValue> values = parseValueList('1px solid #ccc');
      expect(values.length, 3);
      expect(values[0], isA<CssLength>());
      expect(values[1], isA<CssKeyword>());
      expect(values[2], isA<CssColor>());
    });
  });
}
