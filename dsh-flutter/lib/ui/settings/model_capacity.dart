/// 模型容量的读写：token 数 ⇄ 「256K / 1M」这类短写法。
///
/// 逐行对齐原版 `dsh-client-ui-settings-models/src/client/DeepSeekModelsEditor.tsx`：
/// - 可接受写法 `CAPACITY_PATTERN`：:23 `/^(\d+(?:\.\d+)?)([km])?$/i`；
/// - 后缀换算 `CAPACITY_SCALE`：:26 `{ k: 1_000, m: 1_000_000 }`
///   （1M = 1000K，与模型容量的报价习惯一致，不是 1024）；
/// - 解析 `parseCapacity`：:35-47；
/// - 回写 `formatCapacity`：:56-61（非整千的数原样写出来）。
///
/// 单独成文件有两个理由：模型能力页与 tests 都要用同一份实现，
/// 而且「1M=1000K 还是 1024K」这类约定只应存在一处。
library;

/// 原版 `CAPACITY_PATTERN`（DeepSeekModelsEditor.tsx:23）。
final RegExp _capacityPattern = RegExp(
  r'^(\d+(?:\.\d+)?)([km])?$',
  caseSensitive: false,
);

/// 原版 `CAPACITY_SCALE`（DeepSeekModelsEditor.tsx:26）。
const int _kScale = 1000;
const int _mScale = 1000000;

/// 把 `256K` / `1M` / `131072` 解析成 token 数。
///
/// 空串返回 null（表示「没说，用默认」）；读不懂返回 -1（调用方保留屏上文本）。
/// 与 `parseCapacity`（DeepSeekModelsEditor.tsx:35-47）同口径，
/// 唯一的差别是这里用 `double.tryParse` 而不是正则捕获后 `Number()`，
/// 因为在 Dart 里 `double.parse` 会抛异常。
int? parseCapacity(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  final match = _capacityPattern.firstMatch(trimmed);
  if (match == null) return -1;
  final double? number = double.tryParse(match.group(1) ?? '');
  if (number == null) return -1;
  final String suffix = (match.group(2) ?? '').toLowerCase();
  final int scale = suffix == 'k'
      ? _kScale
      : suffix == 'm'
          ? _mScale
          : 1;
  // 原版对小数乘以 1e6 的浮点误差做了一次取整（DeepSeekModelsEditor.tsx:42-46
  // 的注释与 round），这里 `.round()` 等价。
  return (number * scale).round();
}

/// token 数 → 最短且能原样读回来的写法
/// （`formatCapacity`，DeepSeekModelsEditor.tsx:56-61）。
String formatCapacity(int value) {
  if (value <= 0) return value.toString();
  if (value % _mScale == 0) return '${value ~/ _mScale}M';
  if (value % _kScale == 0) return '${value ~/ _kScale}K';
  return value.toString();
}
