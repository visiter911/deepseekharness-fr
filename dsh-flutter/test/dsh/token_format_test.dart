/// token_format 的**逐值**证据（task-136 / F2）。
///
/// 期望值不是手写的，而是把原版 TypeScript 代码原样拿去跑 Node 得到的：
///   * dsh-client-ui-chat/src/client/chat/token-format.ts（formatTokens /
///     formatExactTokens / formatCacheHitPercent 全文）
///   * dsh-client-ui-chat/src/client/chat/StatsPills.tsx:91-99（formatDuration）
///   * dsh-client-ui-chat/src/client/chat/message-chrome.ts:71-74
///     （formatTokensPerSecond）
/// 文案座位用原版中文词典：number.thousand/million 取
/// dsh-client-locale/src/locales/zh.ts:42-43，其余取
/// dsh-client-ui-chat/src/client/locale.ts:80-82 与 :192。
///
/// 所以下表里每一条 = 「桌面版 DSH 在同样输入下会显示什么」。
library;

import 'package:dsh_flutter/dsh/token_format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('formatTokens（原版 token-format.ts:9-15）', () {
    test('< 1000 原样输出（小数也原样）', () {
      // 原版是 String(value)，不做取整：value 的合法域是 token 数（非负整数），
      // 但 ContextMeter 也用它显示浮点形态的估计值，所以这里钉住字符串口径。
      expect(formatTokens(0), '0');
      expect(formatTokens(1), '1');
      expect(formatTokens(999), '999');
      expect(formatTokens(517), '517');
      expect(formatTokens(99.6), '99.6');
    });

    test('千位区间：scaled 在 <100 时保留一位、>=100 时取整', () {
      // 1000/1000 = 1.0 -> JS String(1) = "1"，所以是 "1K" 而不是 "1.0K"
      expect(formatTokens(1000), '1K');
      expect(formatTokens(1010), '1K');
      expect(formatTokens(1234), '1.2K');
      // 1.25K：Math.round(12.5)/10 = 1.3（正数 .5 向上）
      expect(formatTokens(1250), '1.3K');
      expect(formatTokens(9999), '10K');
      expect(formatTokens(12200), '12.2K');
      // 99.999K -> >=100 -> 取整 100
      expect(formatTokens(99999), '100K');
      expect(formatTokens(517000), '517K');
      // 999.999K -> >=100 -> 取整 1000，**不进 M**（阈值判的是原值）
      expect(formatTokens(999999), '1000K');
    });

    test('百万区间同口径（原版没有 G）', () {
      expect(formatTokens(1000000), '1M');
      expect(formatTokens(1200000), '1.2M');
      // 4.285B 仍是 "4285M"：原版只到 M，不自创 G
      expect(formatTokens(4285000000), '4285M');
    });
  });

  group('formatExactTokens（原版 token-format.ts:23-30）', () {
    test('每三位分组，分隔符取中文 locale 的逗号', () {
      expect(formatExactTokens(0), '0');
      expect(formatExactTokens(1), '1');
      expect(formatExactTokens(999), '999');
      expect(formatExactTokens(1000), '1,000');
      expect(formatExactTokens(4285), '4,285');
      expect(formatExactTokens(1234567), '1,234,567');
    });

    test('分组永远是三位，与系统 locale 无关', () {
      // 原版逐三位 slice + join，不用 toLocaleString
      // （后者在某些 locale 会给印度的 12,34,567）。这里同时钉住分隔符来源。
      expect(TokenFormats.zh.groupSeparator, ',');
      expect(formatExactTokens(1234567).split(','), <String>['1', '234', '567']);
      expect(formatExactTokens(12345).split(',').length, 2);
    });
  });

  group('formatCacheHitPercent：绝不把部分命中圆成 100%'
      '（原版 token-format.ts:67-98）', () {
    test('没有 prompt 输入 -> null（原版 :72 的短路）', () {
      expect(formatCacheHitPercent(0, 0), isNull);
    });

    test('完全命中 -> 100（原版 :73-74 的短路，不走算法）', () {
      expect(formatCacheHitPercent(100, 100), '100');
      expect(formatCacheHitPercent(1000, 1000), '100');
      expect(formatCacheHitPercent(5000, 5000), '100');
    });

    test('整数精度取整（正对半分向上：原版 roundedPercentUnits 注释）', () {
      expect(formatCacheHitPercent(0, 100), '0');
      expect(formatCacheHitPercent(0, 1000), '0');
      expect(formatCacheHitPercent(9, 10), '90');
      expect(formatCacheHitPercent(99, 100), '99');
      expect(formatCacheHitPercent(123, 456), '27');
      expect(formatCacheHitPercent(7, 1000), '1');
      expect(formatCacheHitPercent(997, 1000), '99.7');
      // 1/3 = 33.33 -> 33；2/3 = 66.67 -> 67
      expect(formatCacheHitPercent(1, 3), '33');
      expect(formatCacheHitPercent(2, 3), '67');
      expect(formatCacheHitPercent(1, 7), '14');
      expect(formatCacheHitPercent(3, 7), '43');
    });

    test('整数精度会圆成 100 时延长精度（999 / 4999 / 9999 三组）', () {
      // 999/1000 = 99.9%：整数精度 100，必须降到一位小数
      expect(formatCacheHitPercent(999, 1000), '99.9');
      // 4999/5000 = 99.98%：整数 100、一位小数 100.0，必须降到两位
      expect(formatCacheHitPercent(4999, 5000), '99.98');
      // 9999/10000 = 99.99%
      expect(formatCacheHitPercent(9999, 10000), '99.99');
      // 9998/10000 = 99.98%
      expect(formatCacheHitPercent(9998, 10000), '99.98');
      // 10000/10001 = 99.990001… -> 99.99
      expect(formatCacheHitPercent(10000, 10001), '99.99');
      // 9990/10000 = 99.9%
      expect(formatCacheHitPercent(9990, 10000), '99.9');
      expect(formatCacheHitPercent(9995, 10000), '99.95');
    });

    test('大分母漏极少 token：位数继续增长（不是 100，也不是 99.9）', () {
      // 99999/100000 漏 1 个 -> 99.999
      expect(formatCacheHitPercent(99999, 100000), '99.999');
      // 999999/1000000 漏 1 个 -> 99.9999
      expect(formatCacheHitPercent(999999, 1000000), '99.9999');
      // 49995/50000 = 99.99
      expect(formatCacheHitPercent(49995, 50000), '99.99');
    });

    test('一位小数档（decimalPlaces=1）走同一套算法', () {
      expect(formatCacheHitPercent(1, 3, 1), '33.3');
      expect(formatCacheHitPercent(2, 3, 1), '66.7');
      expect(formatCacheHitPercent(1, 7, 1), '14.3');
      expect(formatCacheHitPercent(7, 1000, 1), '0.7');
      expect(formatCacheHitPercent(995, 1000, 1), '99.5');
      // 一位小数档的 4999/5000 仍不能是 100.0
      expect(formatCacheHitPercent(4999, 5000, 1), '99.98');
      expect(formatCacheHitPercent(999, 1000, 1), '99.9');
    });

    test('任何漏了 token 的组合都不返回 100', () {
      for (final denom in <int>[100, 500, 1000, 12345, 100000, 1000000]) {
        for (final missed in <int>[1, 2, 3, 7, 11]) {
          if (denom <= missed) continue;
          final hit = denom - missed;
          expect(
            formatCacheHitPercent(hit, denom),
            isNot('100'),
            reason: 'missed=$missed denom=$denom 不可能全命中',
          );
        }
      }
    });
  });

  group('formatDuration（原版 StatsPills.tsx:91-99）', () {
    test('一分钟以下保留一位小数，整数不带 .0', () {
      // 原版 Math.round(s * 10) / 10 之后 String(...)：45.0 秒 -> "45"，
      // 1.0 秒 -> "1"。所以这里不该出现 "45.0秒" 这种原版没有的形态。
      expect(formatDuration(0), '0秒');
      expect(formatDuration(1), '0秒');
      expect(formatDuration(999), '1秒');
      expect(formatDuration(1000), '1秒');
      expect(formatDuration(45000), '45秒');
      expect(formatDuration(45150), '45.2秒');
      expect(formatDuration(45200), '45.2秒');
    });

    test('分秒拼接口径：秒取整、分钟向下取', () {
      expect(formatDuration(60000), '1分0秒');
      expect(formatDuration(61400), '1分1秒');
      expect(formatDuration(72500), '1分13秒');
      expect(formatDuration(120000), '2分0秒');
      expect(formatDuration(161500), '2分42秒');
    });

    test('59.999 秒仍进第一支（原版判的是未取整的 s < 60）', () {
      // 原版行为：输出 "60秒"，**不是** "1分0秒"。照抄而不"修正"。
      expect(formatDuration(59999), '60秒');
    });
  });

  group('formatTokensPerSecond（原版 message-chrome.ts:71-74）', () {
    test('不小于 10 取整', () {
      expect(formatTokensPerSecond(10), '10');
      // 9.95 在 >=10 之前被 Math.round 成 10
      expect(formatTokensPerSecond(9.95), '10');
      expect(formatTokensPerSecond(12.5), '13');
      expect(formatTokensPerSecond(99.5), '100');
      expect(formatTokensPerSecond(157.4), '157');
      expect(formatTokensPerSecond(999.9), '1000');
      expect(formatTokensPerSecond(1234.6), '1235');
    });

    test('小于 10 保留一位小数，整数不带 .0', () {
      expect(formatTokensPerSecond(0), '0');
      expect(formatTokensPerSecond(0.04), '0');
      expect(formatTokensPerSecond(0.05), '0.1');
      expect(formatTokensPerSecond(1.25), '1.3');
      expect(formatTokensPerSecond(9.84), '9.8');
    });

    test('负数被夹到 0（原版 Math.max(0, tps)）', () {
      expect(formatTokensPerSecond(-5), '0');
    });
  });

  group('文案座位来自原版 locale，不是自创字符串', () {
    test('默认座位就是中文词典的逐字内容', () {
      expect(TokenFormats.zh.thousand('12.2'), '12.2K');
      expect(TokenFormats.zh.million('1.2'), '1.2M');
      expect(TokenFormats.zh.compactSeconds('45.2'), '45.2秒');
      expect(TokenFormats.zh.compactMinutes('2', '42'), '2分42秒');
      expect(TokenFormats.zh.tokensPerSecond('157'), '157 tok/s');
    });

    test('换座位会改变文案但算法不变（多语言接入点）', () {
      const en = TokenFormats(
        thousand: _enThousand,
        million: _enMillion,
        groupSeparator: ',',
        compactSeconds: _enCompactSeconds,
        compactMinutes: _enCompactMinutes,
        tokensPerSecond: _enTokensPerSecond,
      );
      // 原版 en 词典：duration.compactSeconds '{seconds}s'（locale.ts:295）、
      // compactMinutes '{minutes}m{seconds}s'（:296）、
      // message.tokensPerSecond '{tps} tok/s'（:406）
      expect(formatDuration(45200, en), '45.2s');
      expect(formatDuration(162000, en), '2m42s');
      expect(formatExactTokens(1234567, en), '1,234,567');
      expect(formatTokens(1200000, en), '1.2M');
    });
  });
}

String _enThousand(String value) => '${value}K';
String _enMillion(String value) => '${value}M';
// 原版 en 词典（dsh-client-ui-chat/src/client/locale.ts:295-296）逐字：
// '{seconds}s' 与 '{minutes}m{seconds}s' —— 没有空格。花括号在此是原版模板
// 的写法，这里的 lint 提示对文案保真无意义，就地抑制。
// ignore: unnecessary_brace_in_string_interps
String _enCompactSeconds(String seconds) => '${seconds}s';
// ignore: unnecessary_brace_in_string_interps
String _enCompactMinutes(String minutes, String seconds) =>
    '${minutes}m${seconds}s';
String _enTokensPerSecond(String tps) => '$tps tok/s';
