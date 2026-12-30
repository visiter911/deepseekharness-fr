/// 原版纯函数模块 formatTokens / formatExactTokens /
/// formatCacheHitPercent / formatDuration / formatTokensPerSecond 的 Dart 移植。
///
/// 全部实现逐行照抄桌面版 TypeScript 原文，不做任何“改进”：
///   * formatTokens            —— dsh-client-ui-chat/src/client/chat/token-format.ts:9-15
///   * formatExactTokens       —— 同文件 :23-30（千分位走 locale 键
///     number.groupSeparator，zh 是 ,，见 dsh-client-ui-chat/src/client/locale.ts:80）
///   * roundedPercentUnits     —— 同文件 :33-50（二分求百分比单位的精确取整）
///   * displayPercentUnits     —— 同文件 :52-57
///   * formatCacheHitPercent   —— 同文件 :67-98（**不许把部分命中圆成 100%**）
///   * formatDuration          —— dsh-client-ui-chat/src/client/chat/StatsPills.tsx:91-99
///   * formatTokensPerSecond   —— dsh-client-ui-chat/src/client/chat/message-chrome.ts:71-74
///
/// 文案与分隔符全部来自原版中文词典（不是自创字符串）：
///   * number.thousand = {value}K、number.million = {value}M
///     —— dsh-client-locale/src/locales/zh.ts:42-43（zh 是键集真源）
///   * number.groupSeparator = ,      —— dsh-client-ui-chat/src/client/locale.ts:80
///   * duration.compactSeconds = {seconds}秒
///     duration.compactMinutes = {minutes}分{seconds}秒
///     —— 同文件 :81-82
///   * message.tokensPerSecond = {tps} tok/s —— 同文件 :192
library;

/// 原版 chat 命名空间的文案座位（ChatViewSlotProps['t']）。
///
/// 原版每个函数都收一个 t；这里保留同样的形状，让 StatsPills /
/// ContextMeter 两个调用方共用一份实现，也方便将来接真正的多语言。
/// [TokenFormats.zh] 是与原版中文词典逐字一致的默认座位。
class TokenFormats {
  const TokenFormats({
    required this.thousand,
    required this.million,
    required this.groupSeparator,
    required this.compactSeconds,
    required this.compactMinutes,
    required this.tokensPerSecond,
  });

  /// 原版 number.thousand：{value}K（dsh-client-locale/src/locales/zh.ts:42）。
  final String Function(String value) thousand;

  /// 原版 number.million：{value}M（同文件 :43）。
  final String Function(String value) million;

  /// 原版 number.groupSeparator：zh 是 ,（dsh-client-ui-chat/src/client/locale.ts:80）。
  final String groupSeparator;

  /// 原版 duration.compactSeconds：{seconds}秒
  /// （dsh-client-ui-chat/src/client/locale.ts:81）。
  final String Function(String seconds) compactSeconds;

  /// 原版 duration.compactMinutes：{minutes}分{seconds}秒（同文件 :82）。
  final String Function(String minutes, String seconds) compactMinutes;

  /// 原版 message.tokensPerSecond：{tps} tok/s（同文件 :192）。
  final String Function(String tps) tokensPerSecond;

  /// 中文座位，逐字照原版中文词典。
  static const TokenFormats zh = TokenFormats(
    thousand: _zhThousand,
    million: _zhMillion,
    groupSeparator: ',',
    compactSeconds: _zhCompactSeconds,
    compactMinutes: _zhCompactMinutes,
    tokensPerSecond: _zhTokensPerSecond,
  );
}

String _zhThousand(String value) => '${value}K';
String _zhMillion(String value) => '${value}M';
String _zhCompactSeconds(String seconds) => '$seconds秒';
String _zhCompactMinutes(String minutes, String seconds) =>
    '$minutes分$seconds秒';
String _zhTokensPerSecond(String tps) => '$tps tok/s';

/// 紧凑 token 数：517 / 12.2K / 517K / 1.2M。
///
/// 逐行照 token-format.ts:9-15：
///   * < 1000 原样输出（原版用 String(value)，小数也原样带出来，
///     例如 99.6 -> 99.6；不要在这里做整数化）；
///   * < 1000000 -> number.thousand，其中 scaled 的口径是
///     「>= 100 取整、否则保留一位」（Math.round(candidate * 10) / 10）；
///   * 其余 -> number.million，同一套 scaled 口径。
String formatTokens(num value, [TokenFormats t = TokenFormats.zh]) {
  String scaled(num candidate) => candidate >= 100
      ? _jsRound(candidate).toString()
      : _jsString(_jsRound(candidate * 10) / 10);
  if (value < 1000) return _jsString(value);
  if (value < 1000000) {
    return t.thousand(scaled(value / 1000));
  }
  return t.million(scaled(value / 1000000));
}

/// 精确 token 数，带 locale 千分位：1,234,567。
///
/// 逐行照 token-format.ts:23-30：从字符串尾端每 3 位切一组，再用
/// number.groupSeparator 拼接。原版对参数的要求是「非负安全整数」。
///
/// **负数（审计 #88）**：原版把 `value.toString()` 整串分组，负号会作为最后一组
/// 的一位留在最前面 —— `-123` 切成 `['-', '123']` → `"-,123"`。这里先拆符号，
/// 只对绝对值分组，再拼回负号（输出 `"-123"` / `"-1,234,567"`）。
String formatExactTokens(int value, [TokenFormats t = TokenFormats.zh]) {
  final String sign = value < 0 ? '-' : '';
  final String digits = value.abs().toString();
  final List<String> groups = <String>[];
  for (int end = digits.length; end > 0; end -= 3) {
    final int start = end - 3 < 0 ? 0 : end - 3;
    groups.insert(0, digits.substring(start, end));
  }
  return '$sign${groups.join(t.groupSeparator)}';
}

/// 原版中文 locale 的数字分隔符（`number.groupSeparator`，locale.ts:80 是 `,`）。
///
/// 单独导出是因为测试与调用方需要「按同一分隔符解析」，避免各处写字面量 `','`。
const String kGroupSeparator = ',';

/// 缓存命中占比的分母：prompt 侧三个**互斥**计费桶之和。
///
/// 逐行照 StatsPills.tsx:118-120 的 `billedInputTokens`：
/// `uncachedInputTokens + cacheReadTokens + cacheWriteTokens`。
/// 不能只用 uncachedInput：命中缓存的与写缓存的 token 同样是「送进模型的前缀」，
/// 漏掉它们会把分母算小、命中率算高。
int billedInputTokens({
  required int uncachedInputTokens,
  required int cacheReadTokens,
  required int cacheWriteTokens,
}) => uncachedInputTokens + cacheReadTokens + cacheWriteTokens;

/// 把一个缓存读取比例取整成**精确的百分比单位**（正数方向的平局向上）。
///
/// 逐行照 token-format.ts:33-50。原版不用浮点直接算，是因为
/// 「部分命中不许被圆成 100%」需要可证明的整数比较；这里保留同一套二分。
///
/// @param cacheReadTokens 从缓存读取的 prompt token 数
/// @param denominator     分母（prompt 侧总量）
/// @param decimalPlaces    0 或 1（百分比小数位）
/// @returns 百分比单位数：decimalPlaces=0 时是百分数本身，=1 时是百分数的 10 倍
int _roundedPercentUnits(
  int cacheReadTokens,
  int denominator,
  int decimalPlaces,
) {
  final int unitsPerPercent = decimalPlaces == 0 ? 1 : 10;
  final int scale = unitsPerPercent * 100;
  final int doubledScale = scale * 2;
  final int denominatorQuotient = denominator ~/ doubledScale;
  final int denominatorRemainder = denominator % doubledScale;
  int lower = 0;
  int upper = scale;
  while (lower < upper) {
    final int candidate = (lower + upper + 1) ~/ 2;
    final int factor = candidate * 2 - 1;
    // 原版 Math.ceil(factor * denominatorRemainder / doubledScale)：
    // 分子分母都是正整数，用整数向上取整逐字等价。
    final int ceilPart =
        (factor * denominatorRemainder + doubledScale - 1) ~/ doubledScale;
    final int threshold = factor * denominatorQuotient + ceilPart;
    if (cacheReadTokens >= threshold) {
      lower = candidate;
    } else {
      upper = candidate - 1;
    }
  }
  return lower;
}

/// 把百分比单位数渲染成文本（token-format.ts:52-57）。
String _displayPercentUnits(int units, int decimalPlaces) {
  if (decimalPlaces == 0) return units.toString();
  final int whole = units ~/ 10;
  final int tenths = units % 10;
  return tenths == 0 ? whole.toString() : '$whole.$tenths';
}

/// 缓存命中占比，**绝不把部分命中圆成 100%**。
///
/// 逐行照 token-format.ts:67-98：
///   1. 分母为 0 -> null（没有 prompt 输入就没有这个读数）；
///   2. 完全命中 -> 100；
///   3. 常规精度取整后若仍 < 100%，按该精度输出；
///   4. 否则（常规精度会圆成 100%）用**足够多的 9** 保持诚实：
///      先按 missedInputTokens * 200 找出需要几位小数，
///      再把「少算的那部分」折算成最后一位数字（10 - roundedLoss）。
///
/// @param cacheReadTokens 从缓存读取的 prompt token 数
/// @param promptTokens    prompt 侧总量（含缓存读取/写入/未缓存）
/// @param decimalPlaces   常规精度，0 或 1
/// @returns 百分比文本；没有 prompt 输入时返回 null
///
/// **权威实现（审计 #89）**：默认精度 **0 位**（与原版 token-format.ts:70 一致）。
///
/// #89 的实质是「去重」——本仓曾有两份同名实现、默认值不同（0 位 vs 1 位），
/// 造成同指标在两个面板显示不同小数位。现在只保留这一份权威实现，另一份
/// （`turn_usage.dart`）改为转发，**默认值回到原版的 0 位**，既有 UI 文案不变；
/// 需要一位小数的调用方显式传 `1`。
String? formatCacheHitPercent(
  int cacheReadTokens,
  int promptTokens, [
  int decimalPlaces = 0,
]) {
  if (promptTokens == 0) return null;
  final int missedInputTokens = promptTokens - cacheReadTokens;
  if (missedInputTokens == 0) return '100';

  final int roundedUnits =
      _roundedPercentUnits(cacheReadTokens, promptTokens, decimalPlaces);
  final int fullHitUnits = decimalPlaces == 0 ? 100 : 1000;
  if (roundedUnits < fullHitUnits) {
    return _displayPercentUnits(roundedUnits, decimalPlaces);
  }

  int distinguishingPlaces = 1;
  int scaledDoubleGap = missedInputTokens * 200;
  final int denominatorTens = promptTokens ~/ 10;
  while (scaledDoubleGap <= denominatorTens) {
    scaledDoubleGap *= 10;
    distinguishingPlaces += 1;
  }
  final int denominatorOnes = promptTokens % 10;
  int roundedLoss = 5;
  for (int loss = 1; loss < 5; loss += 1) {
    final int factor = loss * 2 + 1;
    // 原版 Math.floor(factor * denominatorOnes / 10)：正整数向下取整。
    final int threshold =
        factor * denominatorTens + (factor * denominatorOnes) ~/ 10;
    if (scaledDoubleGap <= threshold) {
      roundedLoss = loss;
      break;
    }
  }
  return '99.${'9' * (distinguishingPlaces - 1)}${10 - roundedLoss}';
}

/// 紧凑时长：一分钟以下 45.2秒，其余 2分42秒。
///
/// 逐行照 StatsPills.tsx:91-99：
///   * s < 60 -> duration.compactSeconds，值是 Math.round(s * 10) / 10
///     （保留一位小数；45.0 会输出 45，因为 JS String(45.0) 就是 “45”，
///      这里用 [_jsString] 保证同口径）；
///   * 其余先 Math.round(s) 取整秒，再拆成 minutes / seconds
///     （注意 59999ms -> 60 秒，但 s < 60 为真，所以输出 60秒，
///      与原版完全一致 —— 不要“修正”成 1分0秒）。
String formatDuration(num ms, [TokenFormats t = TokenFormats.zh]) {
  final num s = ms / 1000;
  if (s < 60) return t.compactSeconds(_jsString(_jsRound(s * 10) / 10));
  final int whole = _jsRound(s);
  return t.compactMinutes(
    (whole ~/ 60).toString(),
    (whole % 60).toString(),
  );
}

/// 解码吞吐：10 以上取整数，10 以下保留一位小数；负数夹到 0。
///
/// 逐行照 message-chrome.ts:71-74（StatsPills.tsx:172-176 的
/// decodeSpeed 用它把 decodeTokens / (decodeMs / 1000) 渲染成读数）。
String formatTokensPerSecond(num tps) {
  final num clamped = tps < 0 ? 0 : tps;
  if (clamped >= 10) return _jsRound(clamped).toString();
  return _jsString(_jsRound(clamped * 10) / 10);
}

/// JS Math.round 的等价实现。
///
/// 差异点只有一个：JS 对 -0.5 返回 -0，Dart round() 返回 0。
/// 原版这些函数的输入都是非负的（token 数、毫秒、tps 先夹到 0），
/// 所以两者在合法输入域上逐值相同；这里显式写成「远离零方向 .5 向上」
/// 的文档化实现，避免将来有人换成 floor 造成静默偏移。
int _jsRound(num x) => x < 0 ? -((-x + 0.5).floor()) : (x + 0.5).floor();

/// JS String(number) 的等价实现：去掉 .0 尾巴。
///
/// Dart 的 double.toString() 对整数值会输出 45.0，JS 输出 45。
/// 原版 scaled() 里 Math.round(candidate * 10) / 10 的结果若恰好是整数，
/// String(...) 出来是不带小数的；这一点在 formatDuration / formatTokens
/// 里都会体现（例如 45.0 秒、1.0K），必须对齐，
/// 否则读数会变成「45.0秒」「1.0K」这种原版从不出现的形态。
String _jsString(num value) {
  if (value is int) return value.toString();
  final double d = value.toDouble();
  if (d.isNaN) return 'NaN';
  if (d.isInfinite) return d.isNegative ? '-Infinity' : 'Infinity';
  if (d == d.floorToDouble() && d.abs() < 1e21) {
    return d.toInt().toString();
  }
  return d.toString();
}
