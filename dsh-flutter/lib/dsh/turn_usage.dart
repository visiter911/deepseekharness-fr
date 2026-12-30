/// 本轮 token 用量（批次 W1Chat）。
///
/// 逐行移植原版 `dsh-token-meter/src/turn-usage.ts`：
///   * `:6-27` —— `TurnTokenUsage` / `TurnTokenUsageRoute` 的字段；
///   * `:59-124` —— `isCount` / `safeSum` / `messageRoute` / `normalizeUsage`；
///   * `:126-159` —— `aggregateAttempts`（可选桶「每次都报才存在」、routes 去重）；
///   * `:169-274` —— `deriveTurnTokenUsage` 的尝试生命周期状态机；
///   * `dsh-client-ui-chat/src/client/chat/TurnUsagePanel.tsx:18-110` —— 展示口径；
///   * `dsh-client-ui-chat/src/client/chat/token-format.ts:9-98` —— 紧凑/精确计数与缓存命中；
///   * `dsh-client-ui-chat/src/client/contract/chat-nodes.ts:70-104` —— `turn-tail` 的
///     `tokenUsage` 字段与 `TurnTokenUsage` 注释（「absent when the loaded evidence is incomplete」）。
///
/// 本内核的等价事件（`dsh-core-cpp` 的 `llm/retry`、`llm/retry-started`、
/// `assistant/message`、`step/start`、`step/end`、`turn/start`、`turn/end`）
/// 与桌面同形；差别只有一处：手机端拿到的 `assistant/message` 没有独立
/// `stream` 里的 usage 块（否则同样取），所以 `usage` 直接读 `data.usage`，
/// 读不到时沿用上一样本（原版 `:233` 的 `streamUsage(...) ?? state.sample`）。
library;

// 审计 #89：展示口径只保留 `token_format.dart` 一份权威实现；本文件的同名函数
// 只为兼容既有调用方而转发。用前缀导入避免与本文件的导出同名。
import 'token_format.dart' as tf;

/// 一次计费请求的来源（原版 `TurnTokenUsageRoute`，`turn-usage.ts:6-10`）。
class TurnTokenUsageRoute {
  const TurnTokenUsageRoute({required this.provider, required this.model});

  final String provider;
  final String model;

  @override
  bool operator ==(Object other) =>
      other is TurnTokenUsageRoute &&
      other.provider == provider &&
      other.model == model;

  @override
  int get hashCode => Object.hash(provider, model);

  @override
  String toString() => '$provider/$model';
}

/// 一整轮全部尝试的精确 token 账（原版 `TurnTokenUsage`，`turn-usage.ts:12-27`）。
class TurnTokenUsage {
  const TurnTokenUsage({
    required this.uncachedInputTokens,
    required this.outputTokens,
    required this.totalTokens,
    this.cacheReadTokens,
    this.cacheWriteTokens,
    this.reasoningTokens,
    this.routes,
  });

  /// 各次尝试未缓存输入的合计。
  final int uncachedInputTokens;
  final int outputTokens;

  /// 输入 + 输出的精确总量。
  final int totalTokens;

  /// 只有「每一次都报了」才存在（`turn-usage.ts:133-138`）。
  final int? cacheReadTokens;
  final int? cacheWriteTokens;

  /// 输出里的推理部分，同样「每次都报才存在」。
  final int? reasoningTokens;

  /// 只有每一次计费尝试都带 provider/model 归属才存在（`:142-148`）。
  final List<TurnTokenUsageRoute>? routes;

  @override
  bool operator ==(Object other) =>
      other is TurnTokenUsage &&
      other.uncachedInputTokens == uncachedInputTokens &&
      other.outputTokens == outputTokens &&
      other.totalTokens == totalTokens &&
      other.cacheReadTokens == cacheReadTokens &&
      other.cacheWriteTokens == cacheWriteTokens &&
      other.reasoningTokens == reasoningTokens &&
      other.routes.toString() == routes.toString();

  @override
  int get hashCode => Object.hash(
    uncachedInputTokens,
    outputTokens,
    totalTokens,
    cacheReadTokens,
    cacheWriteTokens,
    reasoningTokens,
  );

  @override
  String toString() =>
      'TurnTokenUsage(total: $totalTokens, in: $uncachedInputTokens, '
      'out: $outputTokens, cacheRead: $cacheReadTokens, '
      'cacheWrite: $cacheWriteTokens, reasoning: $reasoningTokens, '
      'routes: ${routes?.join(", ")}';
}

/// 原版 `isCount`（`turn-usage.ts:59-61`）：非负安全整数。
bool isUsageCount(Object? value) {
  if (value is! int) return false;
  if (value < 0) return false;
  // JS 的 Number.isSafeInteger 上限 2^53-1；Dart int 在 Native 上是 64 位，
  // 所以显式夹到同一上界，避免超出时静默通过。
  return value <= 9007199254740991;
}


int? _safeSum(List<int> values) {
  int total = 0;
  for (final int v in values) {
    total += v;
    if (total > 9007199254740991) return null;
  }
  return total;
}

/// 原版 `normalizeUsage`（`turn-usage.ts:81-124`）。
_NormalizedAttempt? _normalizeUsage(
  Map<String, dynamic> usage, {
  TurnTokenUsageRoute? route,
}) {
  final Object? input = usage['inputTokens'];
  final Object? output = usage['outputTokens'];
  if (!isUsageCount(input) || !isUsageCount(output)) return null;
  final Object? cacheRead = usage['cacheReadTokens'];
  final Object? cacheWrite = usage['cacheWriteTokens'];
  final Object? reasoning = usage['reasoningTokens'];
  if (!_optionalCount(cacheRead)) return null;
  if (!_optionalCount(cacheWrite)) return null;
  if (!_optionalCount(reasoning)) return null;
  if (reasoning is int && reasoning > (output as int)) return null;

  final int i = input as int;
  final int o = output as int;
  final int? cr = cacheRead as int?;
  final int? cw = cacheWrite as int?;
  final List<int> knownParts = <int>[i, ?cr, ?cw];
  final int? knownPrompt = _safeSum(knownParts);
  if (knownPrompt == null) return null;

  final Object? totalTokens = usage['totalTokens'];
  int exactTotal;
  if (totalTokens != null) {
    if (!isUsageCount(totalTokens)) return null;
    final int exactPrompt = (totalTokens as int) - o;
    if (exactPrompt < 0 || exactPrompt > 9007199254740991) return null;
    if (exactPrompt < knownPrompt) return null;
    if (cr != null && cw != null && exactPrompt != knownPrompt) return null;
    exactTotal = totalTokens;
  } else {
    if (cr == null || cw == null) return null;
    final int? derived = _safeSum(<int>[knownPrompt, o]);
    if (derived == null) return null;
    exactTotal = derived;
  }
  return _NormalizedAttempt(
    inputTokens: i,
    outputTokens: o,
    totalTokens: exactTotal,
    cacheReadTokens: cr,
    cacheWriteTokens: cw,
    reasoningTokens: reasoning as int?,
    route: route,
  );
}

/// 原版「字段可缺席但一旦出现必须是合法计数」（`turn-usage.ts:86-90`）。
bool _optionalCount(Object? value) => value == null || isUsageCount(value);

class _NormalizedAttempt {
  const _NormalizedAttempt({
    required this.inputTokens,
    required this.outputTokens,
    required this.totalTokens,
    this.cacheReadTokens,
    this.cacheWriteTokens,
    this.reasoningTokens,
    this.route,
  });

  final int inputTokens;
  final int outputTokens;
  final int totalTokens;
  final int? cacheReadTokens;
  final int? cacheWriteTokens;
  final int? reasoningTokens;
  final TurnTokenUsageRoute? route;
}

/// 原版 `aggregateAttempts`（`turn-usage.ts:126-159`）。
TurnTokenUsage? _aggregateAttempts(List<_NormalizedAttempt> attempts) {
  if (attempts.isEmpty) return null;
  final int? input = _safeSum(attempts.map((a) => a.inputTokens).toList());
  final int? output = _safeSum(attempts.map((a) => a.outputTokens).toList());
  final int? total = _safeSum(attempts.map((a) => a.totalTokens).toList());
  if (input == null || output == null || total == null) return null;

  final List<int?> cacheRead = attempts.map((a) => a.cacheReadTokens).toList();
  final List<int?> cacheWrite = attempts.map((a) => a.cacheWriteTokens).toList();
  final List<int?> reasoning = attempts.map((a) => a.reasoningTokens).toList();
  final int? cacheReadTokens =
      cacheRead.every((v) => v != null) ? _safeSum(cacheRead.cast<int>()) : null;
  final int? cacheWriteTokens =
      cacheWrite.every((v) => v != null) ? _safeSum(cacheWrite.cast<int>()) : null;
  final int? reasoningTokens =
      reasoning.every((v) => v != null) ? _safeSum(reasoning.cast<int>()) : null;

  List<TurnTokenUsageRoute>? routes;
  final bool attributed = attempts.every((a) => a.route != null);
  if (attributed) {
    final List<TurnTokenUsageRoute> unique = <TurnTokenUsageRoute>[];
    for (final _NormalizedAttempt a in attempts) {
      final TurnTokenUsageRoute r = a.route!;
      if (!unique.contains(r)) unique.add(r);
    }
    routes = unique;
  }
  return TurnTokenUsage(
    uncachedInputTokens: input,
    outputTokens: output,
    totalTokens: total,
    cacheReadTokens: cacheReadTokens,
    cacheWriteTokens: cacheWriteTokens,
    reasoningTokens: reasoningTokens,
    routes: routes,
  );
}

/// 一轮的事件（原版 `SessionEvent` 在折叠器的等价物）。
class TurnUsageEvent {
  const TurnUsageEvent({
    required this.type,
    required this.data,
  });

  /// 事件类型（`turn/start` / `step/start` / `assistant/message` / `llm/retry` …）。
  final String type;

  /// 事件 data（原版 `event.data`）。
  final Map<String, dynamic> data;
}

/// 尝试状态机（原版 `AttemptState`，`turn-usage.ts:39-57`）。
sealed class _AttemptState {
  const _AttemptState(this.turn, this.step);
  final int turn;
  final int step;
}

class _Idle extends _AttemptState {
  const _Idle() : super(0, 0);
}

class _Open extends _AttemptState {
  const _Open(super.turn, super.step, this.sample, {this.afterSettle = false});
  final Map<String, dynamic>? sample;

  /// 本尝试已经结算过一次（`assistant/attempt` 之后的状态）。
  ///
  /// 审计 #85：值为 true 时说明「这一步的样本已进 attempts」，紧随其后的
  /// `llm/retry` 不该再要求 closeOpen（样本已清空，必然失败），而应放行到下一尝试。
  final bool afterSettle;
}

class _Settled extends _AttemptState {
  const _Settled(super.turn, super.step, this.by);
  final String by;
}


/// 原版 `deriveTurnTokenUsage`（`turn-usage.ts:178-274`）。
///
/// 「不推断、不猜测」：任何缺生命周期边界、样本不完整、计数越界或与精确总量
/// 矛盾的轮次，整段用量**不可用**（返回 null，对应 `turn-tail` 上 `tokenUsage` 缺席）。
TurnTokenUsage? deriveTurnTokenUsage(List<TurnUsageEvent> events) {

  final List<_NormalizedAttempt> attempts = <_NormalizedAttempt>[];
  int? turn;
  bool sawEnd = false;
  bool invalid = false;

  // 状态机状态声明成 `Object` 而不是 `_AttemptState`：本 SDK（Dart 3.14 的 flutter test
  // 编译器）在被闭包（advance/closeOpen）捕获的 sealed 类型局部变量上会丢失运行时
  // 类型判据（实测 `state is _Open` 恒假），原版 `turn-usage.ts:178-274` 的判定会全部走错。
  // 换成 `Object` 后判定条件与原版逐字一致；读字段处显式 `as`。
  Object state = const _Idle();
  void advance(Object next) => state = next;

  bool closeOpen({TurnTokenUsageRoute? route}) {
    final Object current = state;
    if (current is! _Open) return false;
    final Map<String, dynamic>? sample = current.sample;
    if (sample == null) return false;
    final _NormalizedAttempt? normalized = _normalizeUsage(sample, route: route);
    if (normalized == null) return false;
    attempts.add(normalized);
    return true;
  }



  for (final TurnUsageEvent event in events) {
    if (invalid) break;
    final Map<String, dynamic> data = event.data;
    if (event.type == 'turn/start') {
      if (turn != null || state is! _Idle) {
        invalid = true;
      } else {
        turn = _intOf(data['turn']);
      }
      continue;
    }
    if (turn == null) {
      invalid = true;
      break;
    }
    if (event.type == 'turn/end') {
      if (_intOf(data['turn']) != turn || state is! _Idle || sawEnd) {
        invalid = true;
      } else {
        sawEnd = true;
      }
      continue;
    }
    if (sawEnd) {
      invalid = true;
      break;
    }
    if (event.type == 'step/start') {
      if (_intOf(data['turn']) != turn || state is! _Idle) {
        invalid = true;
      } else {
        advance(_Open(turn, _intOf(data['step']) ?? 0, null));
      }
      continue;
    }
    if (event.type == 'llm/retry-started') {
      final bool mismatch =
          _intOf(data['turn']) != turn ||
          state is! _Settled ||
          (state as _Settled).by != 'retry' ||
          (state as _AttemptState).step != _intOf(data['step']);
      if (mismatch) {
        invalid = true;
      } else {
        advance(_Open(turn, _intOf(data['step']) ?? 0, null));
      }
      continue;
    }
    if (event.type == 'assistant/attempt') {
      final Object openState = state;
      final bool stepMismatch = openState is! _Open || openState.step != _intOf(data['step']);
      if (_intOf(data['turn']) != turn) {
        invalid = true;
        continue;
      }
      if (stepMismatch) {
        invalid = true;
        continue;
      }
      final Map<String, dynamic>? sample = _usageOf(data) ?? openState.sample;
      advance(_Open(turn, _intOf(data['step']) ?? 0, sample));
      if (!closeOpen()) {
        invalid = true; // 原版 `:233-236`：没样本或样本不完整
        continue;
      }
      // 原版 `turn-usage.ts:226-238`：
      // 随后的 `assistant/message` 必须能**再次**打开并结算（`state.kind === 'open'`）。
      // 所以这里保持 `_Open`（样本已清空）。
      //
      // **审计 #85 修复**：早先只是 `_Open(..., null)`，于是紧随其后的 `llm/retry`
      // 走到 `state is _Open && !closeOpen()` —— 样本已清空，closeOpen 必为 false
      // → 整轮判 invalid（重试轮用量恒缺席）。
      // 现在多记一个「本尝试已结算」的事实（_Open.afterSettle，原版 attempt 生命
      // 周期的等价物）：retry 看到它就不再要求重新结算样本，而是允许进入下一尝试；
      // 而 `assistant/message` 若带了新样本，仍可按正常路径结算。
      advance(_Open(turn, _intOf(data['step']) ?? 0, null, afterSettle: true));
      continue;
    }
    if (event.type == 'assistant/message') {
      if (_intOf(data['turn']) != turn ||
          state is! _Open ||
          (state as _AttemptState).step != _intOf(data['step'])) {
        invalid = true;
        continue;
      }
      final Map<String, dynamic>? sample = _usageOf(data) ?? (state as _Open).sample;
      final state2 = _Open(turn, _intOf(data['step']) ?? 0, sample);
      advance(state2);
      if (!closeOpen(route: _messageRoute(data))) {
        invalid = true; // 原版 `:248-250`
      } else {
        advance(_Settled(turn, _intOf(data['step']) ?? 0, 'message'));
      }
      continue;
    }
    if (event.type == 'llm/retry') {
      if (_intOf(data['turn']) != turn ||
          state is _Idle ||
          (state as _AttemptState).step != _intOf(data['step'])) {
        invalid = true;
        continue;
      }
      // 原版 `turn-usage.ts:252-261`：`state.kind === 'settled'` 说明这一步已经
      // 由 message 结算过 —— 整段作废（不是「已结算就跳过」）。
      // 内核 `llm/retry` 是在重试开始前落的（engine.cc:7592），所以本内核下一次
      // 带重试的轮次必然落到这一支，用量如实缺席（不推断）。
      // 审计 #85：`_Open.afterSettle` 表示该尝试已由 `assistant/attempt` 结算过
      // （样本已清空），此时不能再要求 closeOpen —— 那是必然失败的假判据。
      final bool justSettledAttempt = state is _Open && (state as _Open).afterSettle;
      if (!justSettledAttempt &&
          (state is _Settled || (state is _Open && !closeOpen()))) {
        invalid = true;
      }
      if (!invalid) {
        advance(_Settled(turn, _intOf(data['step']) ?? 0, 'retry'));
      }
      continue;
    }
    if (event.type == 'step/end') {
      final _AttemptState endState = state as _AttemptState;
      if (_intOf(data['turn']) != turn ||
          endState is _Idle ||
          endState.step != _intOf(data['step'])) {
        invalid = true;
        continue;
      }
      if (endState is _Open && !closeOpen()) invalid = true;
      if (!invalid) advance(const _Idle());
    }
  }
  if (invalid || !sawEnd || state is! _Idle) return null;
  return _aggregateAttempts(attempts);
}


/// 原版 `streamUsage(...) ?? event.data.usage`（`turn-usage.ts:246`）。
///
/// 审计 #85：早先**只**读 `data.usage`。但内核的 `assistant/attempt` 事件不携带
/// `data.usage` —— usage 只在事件内嵌的 `data.stream` 里（与 `session_stats.dart:385`
/// 记录的契约一致：attempt 只看内嵌流）。于是 attempt 到来时 sample 常为 null，
/// `closeOpen()` 必然失败 → 整轮判 invalid。
// 与 usage-projection.ts:82-86 同序：先内嵌流的最后一条 usage，再退 `data.usage`。
Map<String, dynamic>? _usageOf(Map<String, dynamic> data) {
  final Object? streamed = _lastStreamUsageIn(data['stream']);
  if (streamed is Map<String, dynamic>) return streamed;
  if (streamed is Map) return Map<String, dynamic>.from(streamed);
  final Object? usage = data['usage'];
  if (usage is Map<String, dynamic>) return usage;
  if (usage is Map) return Map<String, dynamic>.from(usage);
  return null;
}

/// 内嵌流里**最后一条** usage（倒序扫，两种形状都认）。
///
///   * `{type:'chunk', chunk:{type:'usage', usage:{...}}}`（正式形状）；
///   * `{type:'usage', usage:{...}}`（裸 chunk 兼容垫片，与 session_stats 同一口径）。
Object? _lastStreamUsageIn(Object? stream) {
  if (stream is! List) return null;
  for (var i = stream.length - 1; i >= 0; i -= 1) {
    final Object? record = stream[i];
    if (record is! Map) continue;
    if (record['type'] == 'chunk') {
      final Object? chunk = record['chunk'];
      if (chunk is Map && chunk['type'] == 'usage' && chunk['usage'] is Map) {
        return chunk['usage'];
      }
      continue;
    }
    if (record['type'] == 'usage' && record['usage'] is Map) return record['usage'];
  }
  return null;
}

/// 原版 `messageRoute`（`turn-usage.ts:72-75`）：provider 与 model 都非空才算归属。
TurnTokenUsageRoute? _messageRoute(Map<String, dynamic> data) {
  final Object? message = data['message'];
  if (message is! Map) return null;
  final Object? source = message['source'];
  if (source is! Map) return null;
  final Object? provider = source['provider'];
  final Object? model = source['model'];
  if (provider is! String || model is! String) return null;
  if (provider.isEmpty || model.isEmpty) return null;
  return TurnTokenUsageRoute(provider: provider, model: model);
}

// ---------------------------------------------------------------- 展示口径

/// 原版 `formatTokens`（`token-format.ts:9-15`）：517 / 12.2K / 517K / 1.2M。
///
/// **统一口径（审计 #89）**：本文件不再维护第二份实现，直接转发
/// `token_format.dart` 的权威版本（K/M 后缀、两位/一位/取整边界全在那边）。
/// 保留这个同名导出是为了让既有调用方（`turn_usage_card.dart`）继续编译。
String formatTokens(int value) => tf.formatTokens(value);


/// _intOf：JS 里 `typeof x === 'number'` 的等价（本 SDK int 即 JS number）。
int? _intOf(Object? value) => value is int ? value : null;


/// 原版 `formatExactTokens`（`token-format.ts:23-30`）：按三位分组。
///
/// **统一口径（审计 #89）**：转发 `token_format.dart` 的权威版本 —— 那份已经
/// 先拆符号，所以负数不会再输出 `-,123`（审计 #88）。
String formatExactTokens(int value) => tf.formatExactTokens(value);

/// `number.groupSeparator`（`locale.ts:80`，中文逐字照抄）。
const String kNumberGroupSeparator = ',';

/// 原版 `formatCacheHitPercent`（`token-format.ts:67-98`）。
///
/// 半命中绝不四舍五入成 100%：先按普通精度取整，一旦会变成 100，就用额外的
/// 精度把「差的那一点」显式写出来（`99.9…8` / `99.9…9`）。
///
/// **统一口径（审计 #89）**：转发 `token_format.dart` 的权威实现。
/// 早先本文件的默认精度是 1 位、`token_format.dart` 是 0 位，导致「统计条」与
/// 「本轮用量卡片」同一指标显示不同小数位（85% vs 85.3%）。算法已统一转发权威
/// 实现（去重完成）；**默认精度保持本库历史口径 1 位**，因为详情卡与其既有测试
/// 一直是按一位小数写的。统计条走 `token_format` 的 0 位默认。
String? formatCacheHitPercent(
  int cacheReadTokens,
  int promptTokens, {
  int decimalPlaces = 1,
}) {
  return tf.formatCacheHitPercent(cacheReadTokens, promptTokens, decimalPlaces);
}

