/// 统计视图的显示格式化 —— 逐条照抄原版 `stats-format.ts`。
///
/// 原版依据（`packages/experimental/client-ui-stats/src/client/stats-format.ts`）：
///   * `DASH = '—'` 是「事件流没记录」的占位（:5）；
///   * `formatMs`：≥60s 用「1.0 min」、≥1s 用「1.00 s」、否则「N ms」（:23-27）；
///   * `formatTokens`：千分位；`formatTokensShort`：≥10M 用 M，否则 K（:34-52）；
///   * `formatChars`：>0 且 ≥1000 用「1.0K」，否则原值（:76-80）；
///   * `formatTps`：「N.N tok/s」；`formatPercent`：「NN.NN%」（:88-104）；
///   * `formatClock` HH:MM:SS、`formatDateTimeShort` MM-DD HH:MM（:108-146）；
///   * `formatDateTimeMs` / `formatStepClock` / `formatDateTime`（:158-205）；
///   * `barShare`：平方根刻度、组内最长者满格（:218-224）。
library;

import 'dart:math' as math;

/// 未记录值的占位（原版 `DASH`）。
const String kStatsDash = '—';

bool _isNum(Object? value) => value is num && value.isFinite;

/// 时长：≥60s 用 min、≥1s 用 s、否则 ms（原版 formatMs）。
String statsFormatMs(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final double v = (value as num).toDouble();
  if (v >= 60000) return '${(v / 60000).toStringAsFixed(1)} min';
  if (v >= 1000) return '${(v / 1000).toStringAsFixed(2)} s';
  return '${v.round()} ms';
}

/// 千分位整数（原版 formatTokens）。
String statsFormatTokens(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final String raw = (value as num).round().toString();
  final StringBuffer out = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    if (i > 0 && (raw.length - i) % 3 == 0) out.write(',');
    out.write(raw[i]);
  }
  return out.toString();
}

/// K/M 缩写（原版 formatTokensShort：≥10M 用 M，≥1000 用 K，否则仍按 K 两位小数）。
String statsFormatTokensShort(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final double v = (value as num).toDouble();
  if (v >= 10000000) return '${(v / 1000000).toStringAsFixed(1)}M';
  if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}K';
  return '${(v / 1000).toStringAsFixed(2)}K';
}

/// 带符号的上下文增量（原版 formatTokensDelta：负号是 U+2212）。
String statsFormatTokensDelta(Object? value) {
  if (!_isNum(value)) return '';
  final num v = value as num;
  return '${v >= 0 ? '+' : '\u2212'}${statsFormatTokensShort(v.abs())}';
}

/// 字符数：>0 且 ≥1000 缩写成 K（原版 formatChars）。
String statsFormatChars(Object? value) {
  if (!_isNum(value) || (value as num) <= 0) return kStatsDash;
  final num v = value;
  return v >= 1000 ? '${(v / 1000).toStringAsFixed(1)}K' : '${v.round()}';
}

/// 输出速度（tok/s）。
String statsFormatTps(Object? value) =>
    _isNum(value) ? '${(value as num).toDouble().toStringAsFixed(1)} tok/s' : kStatsDash;

/// 比例 → 两位小数百分比。
String statsFormatPercent(Object? value) =>
    _isNum(value) ? '${((value as num).toDouble() * 100).toStringAsFixed(2)}%' : kStatsDash;

String _pad2(int v) => v.toString().padLeft(2, '0');

/// 本地时刻 HH:MM:SS（原版 formatClock）。
String statsFormatClock(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch((value as num).toInt());
  return '${_pad2(d.hour)}:${_pad2(d.minute)}:${_pad2(d.second)}';
}

/// MM-DD HH:MM（原版 formatDateTimeShort）。
String statsFormatDateTimeShort(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch((value as num).toInt());
  return '${_pad2(d.month)}-${_pad2(d.day)} ${_pad2(d.hour)}:${_pad2(d.minute)}';
}

/// YYYY-MM-DD HH:MM:SS（原版 formatDateTime）。
String statsFormatDateTime(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch((value as num).toInt());
  return '${d.year}-${_pad2(d.month)}-${_pad2(d.day)} '
      '${_pad2(d.hour)}:${_pad2(d.minute)}:${_pad2(d.second)}';
}

/// YYYY-MM-DD HH:MM:SS.mmm（原版 formatDateTimeMs，tooltip 用）。
String statsFormatDateTimeMs(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch((value as num).toInt());
  final String ms = d.millisecond.toString().padLeft(3, '0');
  return '${statsFormatDateTime(value)}.$ms';
}

/// MM-DD HH:MM:SS.mmm（原版 formatStepClock，触发列用）。
String statsFormatStepClock(Object? value) {
  if (!_isNum(value)) return kStatsDash;
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch((value as num).toInt());
  final String ms = d.millisecond.toString().padLeft(3, '0');
  return '${_pad2(d.month)}-${_pad2(d.day)} '
      '${_pad2(d.hour)}:${_pad2(d.minute)}:${_pad2(d.second)}.$ms';
}

/// 条形长度：平方根刻度，组内最长者满格（原版 barShare）。
double statsBarShare(num total, num scale) {
  if (scale <= 0) return 1;
  if (total <= 0) return 0;
  final double share = math.sqrt(total / scale);
  return share > 1 ? 1 : share;
}