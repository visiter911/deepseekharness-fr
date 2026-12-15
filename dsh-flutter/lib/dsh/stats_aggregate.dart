/// 把步计量合成轮计量，并按原版的口径算合计（`stats-aggregate.ts:137-236`）。
///
/// 原版 aggregateTurn：每列在步上累加；「一次都没测到」才是 null
/// （partial coverage 仍算已知耗时的下限）。
/// 上下文两档：最新 = 最后一步的 prompt 大小；累计 = 各步之和。
library;

import 'stats_fold.dart';

/// 一轮的合计。
class StatsTurnTotals {
  const StatsTurnTotals({
    required this.turn,
    required this.steps,
    this.startTime,
    this.context,
    this.cumulativeContext,
    this.ttftMs,
    this.modelMs,
    this.decodeMs,
    this.tps,
    this.output,
    this.toolMs,
    this.cacheRead,
    this.cacheWrite,
    this.cacheHit,
    this.wallMs,
    this.toolPending = 0,
    this.toolErrors = 0,
    this.toolOutputChars = 0,
    this.retries = 0,
    this.running = false,
    this.aborted = false,
    this.prompt,
    this.promptSource,
  });

  final int turn;
  final List<StatsStep> steps;
  final int? startTime;
  final int? context;
  final int? cumulativeContext;
  final int? ttftMs;
  final int? modelMs;
  final int? decodeMs;
  final double? tps;
  final int? output;
  final int? toolMs;
  final int? cacheRead;
  final int? cacheWrite;
  final double? cacheHit;
  final int? wallMs;
  final int toolPending;
  final int toolErrors;
  final int toolOutputChars;
  final int retries;
  final bool running;
  final bool aborted;
  final String? prompt;
  final String? promptSource;
}

/// 轮合计（原版 aggregateTurn 的等价实现）。
StatsTurnTotals aggregateTurn(StatsTurn t) {
  final List<StatsStep> steps = t.steps;
  int ttftSum = 0;
  int ttftUnknown = 0;
  int modelSum = 0;
  int modelUnknown = 0;
  int decodeSum = 0;
  int decodeUnknown = 0;
  int outputSum = 0;
  int outputUnknown = 0;
  int toolSum = 0;
  int toolPairable = 0;
  int toolPending = 0;
  int retries = 0;
  int errors = 0;
  int chars = 0;
  int read = 0;
  int write = 0;
  int cacheCtx = 0;
  bool cacheMeasured = false;
  for (final StatsStep s in steps) {
    if (s.ttftMs != null) {
      ttftSum += s.ttftMs!;
    } else {
      ttftUnknown += 1;
    }
    if (s.modelMs != null) {
      modelSum += s.modelMs!;
    } else {
      modelUnknown += 1;
    }
    if (s.decodeMs != null) {
      decodeSum += s.decodeMs!;
    } else {
      decodeUnknown += 1;
    }
    if (s.output != null) {
      outputSum += s.output!;
    } else {
      outputUnknown += 1;
    }
    if (s.toolMs != null) {
      toolSum += s.toolMs!;
      toolPairable += 1;
    }
    toolPending += s.toolPending;
    retries += s.retries;
    errors += s.toolErrors;
    chars += s.toolOutputChars;
    if (s.cacheRead != null && s.context != null) {
      read += s.cacheRead!;
      write += s.cacheWrite ?? 0;
      cacheCtx += s.context!;
      cacheMeasured = true;
    }
  }
  final int all = steps.length;
  return StatsTurnTotals(
    turn: t.turn,
    steps: steps,
    startTime: t.startTime,
    context: t.latestContext,
    cumulativeContext: t.cumulativeContext,
    ttftMs: ttftUnknown == all ? null : ttftSum,
    modelMs: modelUnknown == all ? null : modelSum,
    decodeMs: decodeUnknown == all ? null : decodeSum,
    tps: (decodeSum > 0 && outputSum > 0) ? outputSum / (decodeSum / 1000) : null,
    output: outputUnknown == all ? null : outputSum,
    toolMs: toolPairable == 0 ? null : toolSum,
    cacheRead: cacheMeasured ? read : null,
    cacheWrite: cacheMeasured ? write : null,
    cacheHit: (cacheMeasured && cacheCtx > 0) ? (read / cacheCtx).clamp(0.0, 1.0) : null,
    wallMs: t.wallMs,
    toolPending: toolPairable == 0 ? 0 : toolPending,
    toolErrors: errors,
    toolOutputChars: chars,
    retries: retries,
    running: steps.isNotEmpty && steps.last.running,
    aborted: steps.any((StatsStep s) => s.aborted),
    prompt: t.prompt,
    promptSource: t.promptSource,
  );
}

/// 整表合计（rc2 `aggregateTotals`，stats-aggregate.ts:414-493）。
///
/// 总用时口径（rc2 :454-456、:485）：合计 wall = **各轮 `turn.wall` 之和**，
/// 一轮测到就累加，一轮都没测到才是 null。
///
/// 与文案的张力（据实记录）：rc2 中文 `totals.full.title` 写的是
/// 「总用时为模型用时 + 工具用时（不含跨轮空隙）」，与上面的实现并不等价 ——
/// `turn.wall` 是「末步 endTime − 首步 startTime」（:161-164），覆盖轮内从首步
/// 开始到末步结束；模型用时是「步开始→完整回复」的累加，工具用时是已配对调用
/// 的耗时累加。本实现按 rc2 **代码**取值，文案照原样展示，不静默改写。
class StatsTotals {
  const StatsTotals({
    required this.turns,
    required this.steps,
    this.context,
    this.ttftMs,
    this.modelMs,
    this.decodeMs,
    this.tps,
    this.output,
    this.toolMs,
    this.cacheHit,
    this.wallMs,
  });

  final int turns;
  final int steps;
  final int? context;
  final int? ttftMs;
  final int? modelMs;
  final int? decodeMs;
  final double? tps;
  final int? output;
  final int? toolMs;
  final double? cacheHit;
  final int? wallMs;
}

/// 合计行（原版「合计始终为累计值」）。
StatsTotals aggregateTotals(List<StatsTurnTotals> turns) {
  int steps = 0;
  int ttft = 0;
  int ttftN = 0;
  int model = 0;
  int modelN = 0;
  int decode = 0;
  int decodeN = 0;
  int output = 0;
  int outputN = 0;
  int tool = 0;
  int toolN = 0;
  int ctx = 0;
  int ctxN = 0;
  int read = 0;
  int cacheCtx = 0;
  int wallSum = 0;
  bool wallMeasured = false;
  for (final StatsTurnTotals t in turns) {
    steps += t.steps.length;
    if (t.ttftMs != null) { ttft += t.ttftMs!; ttftN += 1; }
    if (t.modelMs != null) { model += t.modelMs!; modelN += 1; }
    if (t.decodeMs != null) { decode += t.decodeMs!; decodeN += 1; }
    if (t.output != null) { output += t.output!; outputN += 1; }
    if (t.toolMs != null) { tool += t.toolMs!; toolN += 1; }
    // rc2 `aggregateTotals`（stats-aggregate.ts:454-456）：合计总用时 = 各轮 wall 之和，
    // 不是「模型用时 + 工具用时」；只要有**一轮**测到就求和，一轮都没测到才是 null。
    final int? wall = t.wallMs;
    if (wall != null) {
      wallSum += wall;
      wallMeasured = true;
    }
    for (final StatsStep s in t.steps) {
      if (s.context != null) { ctx += s.context!; ctxN += 1; }
      if (s.cacheRead != null && s.context != null) {
        read += s.cacheRead!;
        cacheCtx += s.context!;
      }
    }
  }
  return StatsTotals(
    turns: turns.length,
    steps: steps,
    context: ctxN == 0 ? null : ctx,
    ttftMs: ttftN == 0 ? null : ttft,
    modelMs: modelN == 0 ? null : model,
    decodeMs: decodeN == 0 ? null : decode,
    tps: (decode > 0 && output > 0) ? output / (decode / 1000) : null,
    output: outputN == 0 ? null : output,
    toolMs: toolN == 0 ? null : tool,
    cacheHit: cacheCtx > 0 ? (read / cacheCtx).clamp(0.0, 1.0) : null,
    wallMs: wallMeasured ? wallSum : null,
  );
}