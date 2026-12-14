/// 会话级统计的折叠 —— 逐行移植原版两个投影单元。
///
/// 原版依据（全部实读 src/，不读 lib/）：
///   * dsh-session-stats/src/projection.ts:107-207 的
///     sessionStatsProjectionDefinition（stateVersion 1，init :111-123、
///     apply :124-192、wire.view :193-206）
///   * dsh-token-meter/src/usage-projection.ts:111-144 的
///     tokenUsageProjectionDefinition（stateVersion 2，init :115、
///     apply :116-142、wire.view :143）
///
/// 为什么客户端也要有一份折叠：原版这两个值是**宿主算好后推给客户端**的
/// （StatsPills.tsx:168-170 与 :299 的 useProjection('sessionStats') /
/// useProjection('tokenUsage')）。本内核没有投影推送通道
/// （session/follow 的快照帧不带 projections），所以客户端只能从自己手里的
/// 事件流折叠。字段名、初值、apply 分支**逐条**对齐原版两个 definition ——
/// 原版自己也刻意让窗口折叠的字段名镜像投影（projection.ts:25-33、
/// StatsPills.tsx:41-51 的注释），所以这两个类将来可以被服务端投影值整体替换。
///
/// 与非原版的唯一差异（必须记明）：
///   * [SessionStatsFolder.accumulateUsage] 是**非原版路径**的流式临时值，
///     只为「事件还没落盘、但用户已经在等读数」的那段空窗服务；事件值到达即覆盖。
///   * [SessionStatsFolder.reset] 等价于原版 definition 的 init()（换会话时重放）。
library;

import 'models.dart';

/// 一个会话累计的**整段日志**统计（原版 SessionStatsTotals，
/// session-stats/src/projection.ts:31-49；wire 视图就是这八个字段，:195-204）。
///
/// 字段名逐字照原版（含大小写），因为它要与服务端 projection 的 wire 值互换。
class WindowStats {
  const WindowStats({
    this.turns = 0,
    this.steps = 0,
    this.llmMs = 0,
    this.toolMs = 0,
    this.ttftMs = 0,
    this.ttftSteps = 0,
    this.decodeMs = 0,
    this.decodeTokens = 0,
  });

  /// 至少收尾过一步的**轮**数（原版注释 :34-36）。
  ///
  /// 计数判据是 step/end 而**不是** assistant/message（projection.ts:6-13）：
  /// 循环在 finally 里为每个进入过的 step 恰好追加一条 step/end，
  /// 所以完成、失败、取消、max-tokens 的 step 都落一条。
  /// 改成数 assistant/message 会把 max-tokens 的 usage-only 事件当成一轮
  /// （那条 content 为空、不进 surface），又漏掉被取消的 step。
  final int turns;

  /// 已收尾的**步**数（原版 :37-38 的 steps）。
  final int steps;

  /// 模型墙钟时间之和（step/start 到 assistant/message），ms（原版 :39-42）。
  final int llmMs;

  /// 已配对的 tool/call 到 tool/result 墙钟时间之和，ms（原版 :43-44）。
  final int toolMs;

  /// 首 token 延迟之和（= ttftMs/ttftSteps 的平均值分子），ms（原版 :45-46）。
  final int ttftMs;

  /// 记录了首 token 的步数（原版 :47-48）。
  final int ttftSteps;

  /// 解码墙钟时间之和（首 token 到 assistant/message），ms（原版 :49-50）。
  final int decodeMs;

  /// 同一批步的 provider 报告输出 token 之和（原版 :51-52）。
  final int decodeTokens;

  WindowStats copyWith({
    int? turns,
    int? steps,
    int? llmMs,
    int? toolMs,
    int? ttftMs,
    int? ttftSteps,
    int? decodeMs,
    int? decodeTokens,
  }) =>
      WindowStats(
        turns: turns ?? this.turns,
        steps: steps ?? this.steps,
        llmMs: llmMs ?? this.llmMs,
        toolMs: toolMs ?? this.toolMs,
        ttftMs: ttftMs ?? this.ttftMs,
        ttftSteps: ttftSteps ?? this.ttftSteps,
        decodeMs: decodeMs ?? this.decodeMs,
        decodeTokens: decodeTokens ?? this.decodeTokens,
      );

  /// 解析服务端投影的 wire 视图（原版 viewSchema，projection.ts:66-75 + :83-92）。
  ///
  /// 本内核暂时不推这个值，但一旦推了就是这套字段，所以读侧按同一份
  /// schema 建。缺失/非法字段按 0（原版 zod 会整条拒收；客户端侧没有
  /// 「整条拒收」的余地 —— 拒画一颗统计 pill 比显示 0 更糟）。
  factory WindowStats.fromJson(Map<String, dynamic> json) => WindowStats(
        turns: _nonNegativeInt(json['turns']),
        steps: _nonNegativeInt(json['steps']),
        llmMs: _nonNegativeInt(json['llmMs']),
        toolMs: _nonNegativeInt(json['toolMs']),
        ttftMs: _nonNegativeInt(json['ttftMs']),
        ttftSteps: _nonNegativeInt(json['ttftSteps']),
        decodeMs: _nonNegativeInt(json['decodeMs']),
        decodeTokens: _nonNegativeInt(json['decodeTokens']),
      );

  @override
  bool operator ==(Object other) =>
      other is WindowStats &&
      other.turns == turns &&
      other.steps == steps &&
      other.llmMs == llmMs &&
      other.toolMs == toolMs &&
      other.ttftMs == ttftMs &&
      other.ttftSteps == ttftSteps &&
      other.decodeMs == decodeMs &&
      other.decodeTokens == decodeTokens;

  @override
  int get hashCode => Object.hash(
        turns,
        steps,
        llmMs,
        toolMs,
        ttftMs,
        ttftSteps,
        decodeMs,
        decodeTokens,
      );

  @override
  String toString() =>
      'WindowStats(turns: $turns, steps: $steps, llmMs: $llmMs, '
      'toolMs: $toolMs, ttft: $ttftMs/$ttftSteps, '
      'decode: $decodeTokens/$decodeMs)';
}

/// 会话累计的 provider 报告 token 用量四桶（原版 TokenUsageProjection，
/// token-meter/src/projection.ts:9-14；wire 视图就是它四个字段，:143）。
///
/// 三个 prompt 侧桶**互斥**：uncached 是真正新算的输入、cacheRead 是命中缓存的、
/// cacheWrite 是写进缓存的（原版 usage-projection.ts:21-26 的 bucketsFrom）。
class TokenUsageTotals {
  const TokenUsageTotals({
    this.uncachedInputTokens = 0,
    this.outputTokens = 0,
    this.cacheReadTokens = 0,
    this.cacheWriteTokens = 0,
  });

  /// 未命中缓存的 prompt token（原版 usage.inputTokens 到 uncachedInputTokens）。
  final int uncachedInputTokens;

  /// provider 报告的补全 token（usage.outputTokens）。
  final int outputTokens;

  /// 从缓存读出的 prompt token（usage.cacheReadTokens 缺省 0）。
  final int cacheReadTokens;

  /// 写进缓存的 prompt token（usage.cacheWriteTokens 缺省 0）。
  final int cacheWriteTokens;

  /// prompt 侧三个互斥计费桶之和（原版 StatsPills.tsx:118-120 的
  /// billedInputTokens，也是缓存命中率的分母 :108-111）。
  int get billedInputTokens =>
      uncachedInputTokens + cacheReadTokens + cacheWriteTokens;

  /// 会话总 token = 计费输入 + 输出（原版 StatsPills.tsx:310
  /// 的 billedInputTokens(usage) + usage.outputTokens）。
  int get totalTokens => billedInputTokens + outputTokens;

  /// 是否有过任何计费活动。
  ///
  /// 原版 StatsPills.tsx:302 用它决定 UsagePill 画不画：
  /// 计费输入为 0 且输出为 0 时整颗不画（每一步都没计费的会话，
  /// 比如所有请求都失败，不该出现用量条）。
  bool get hasBilling => billedInputTokens != 0 || outputTokens != 0;

  /// 两个四桶值是否逐字段相等（原版 usage-projection.ts:28-32 的 bucketsEqual）。
  bool sameBuckets(TokenUsageTotals other) =>
      other.uncachedInputTokens == uncachedInputTokens &&
      other.outputTokens == outputTokens &&
      other.cacheReadTokens == cacheReadTokens &&
      other.cacheWriteTokens == cacheWriteTokens;

  /// 解析服务端投影的 wire 视图（原版 projectionSchema，usage-projection.ts:45-50）。
  factory TokenUsageTotals.fromJson(Map<String, dynamic> json) =>
      TokenUsageTotals(
        uncachedInputTokens: _nonNegativeInt(json['uncachedInputTokens']),
        outputTokens: _nonNegativeInt(json['outputTokens']),
        cacheReadTokens: _nonNegativeInt(json['cacheReadTokens']),
        cacheWriteTokens: _nonNegativeInt(json['cacheWriteTokens']),
      );

  @override
  bool operator ==(Object other) =>
      other is TokenUsageTotals && other.sameBuckets(this);

  @override
  int get hashCode => Object.hash(
        uncachedInputTokens,
        outputTokens,
        cacheReadTokens,
        cacheWriteTokens,
      );

  @override
  String toString() =>
      'TokenUsageTotals(in: $uncachedInputTokens, out: $outputTokens, '
      'read: $cacheReadTokens, write: $cacheWriteTokens)';
}

/// 一步 assistant 的可派生延迟事实（原版 StepReading，
/// dsh-client-ui-chat/src/client/contract/turn-metrics.ts:8-15）。
///
/// null 表示**没记录**（不是 0）：原版对每个分量都用 number | null，
/// 因为「没有计时数据」与「计时结果是 0ms」在界面上不是一回事
/// （StatsPills.tsx:74-81 的 += 只在非 null 时发生）。
class StepReading {
  const StepReading({this.ttftMs, this.decodeMs, this.outputTokens});

  /// step/start 到第一条 token delta，ms（turn-metrics.ts:36-38）。
  final int? ttftMs;

  /// 第一条 token delta 到最终消息，ms（turn-metrics.ts:39-41）。
  final int? decodeMs;

  /// provider 报告的补全 token（turn-metrics.ts:42）。
  final int? outputTokens;
}

/// 读一步的 TTFT、解码墙钟时间与输出 token（逐行照 turn-metrics.ts:34-42）。
///
/// 原版对每个分量独立判 null：
///   * ttftMs 要 stepStartTime 与 firstTokenTime **都**非 null（:36-38）；
///   * decodeMs 只要 firstTokenTime 非 null（:39-41，completedTime 是必填）。
/// 两者都夹到不小于 0（原版 Math.max(0, ...)，防时钟回跳）。
///
/// @param completedTime assistant/message 的时刻（必填）
/// @param stepStartTime 对应 step/start 的时刻（窗口外时为 null）
/// @param firstTokenTime 第一条 token delta 的时刻（没有 token 时为 null）
/// @param usage 该步的 usage 记录（原版读 usage.outputTokens，:23-27）
StepReading assistantStepReading({
  required int completedTime,
  int? stepStartTime,
  int? firstTokenTime,
  Object? usage,
}) {
  final int? ttftMs = (stepStartTime != null && firstTokenTime != null)
      ? _max0(firstTokenTime - stepStartTime)
      : null;
  final int? decodeMs = firstTokenTime != null
      ? _max0(completedTime - firstTokenTime)
      : null;
  return StepReading(
    ttftMs: ttftMs,
    decodeMs: decodeMs,
    outputTokens: _usageOutputTokens(usage),
  );
}

/// 一条 assistant/message 或 assistant/attempt 的内嵌流记录里的首 token 时刻
/// （原版 assistantStreamFirstTokenTime，dsh-llm/src/assistant-stream.ts:333-341）。
///
/// 逐字对齐 isTokenDelta（:250-260）与 runFirstTokenTime（:312-315）：
///   * 非空 text-delta / reasoning-delta 是 token；
///   * tool-call-delta 只要 argumentsDelta 非空**或带 name** 就是 token
///     （:255-256：name 那一片是模型输出的第一段，即使参数还没来）；
///   * block-start / block-end / usage / finish 都不是 token（:257-258）。
///
/// 记录形态两套都认（这是本内核与桌面端的**载体差异**，不是语义差异）：
///   1. 原版紧凑记录：{type:'chunk', time, chunk} 单条（:44），或
///      {type:'text-chunks'|'reasoning-chunks'|'tool-call-chunks', time0, dt,
///      texts|args} 打包段（:20-43）。打包段成员时刻是 time0 累加 dt[i-1]
///      （:210-214）。
///   2. 本内核形状：裸 chunk + 外层 time（dsh-flutter/lib/dsh/models.dart 的
///      chunkText 就吃这种形状，client.dart:1345-1348 直接遍历 stream）。
///
/// @param stream 事件里的 raw stream 数组（形状不合法时返回 null）
/// @returns 第一条 token 的时刻，没有 token 时 null
int? assistantStreamFirstTokenTime(Object? stream) {
  if (stream is! List) return null;
  for (final record in stream) {
    if (record is! Map) continue;
    final type = record['type'];
    if (type == 'chunk') {
      final time = record['time'];
      if (time is num && _isTokenChunk(record['chunk'])) return time.toInt();
      continue;
    }
    if (type == 'text-chunks' || type == 'reasoning-chunks') {
      final time = _runFirstMemberTime(record, record['texts']);
      if (time != null) return time;
      continue;
    }
    if (type == 'tool-call-chunks') {
      // 原版 :313：带 name 的 tool-call 打包段**从第一个成员就起算**。
      final time0 = record['time0'];
      if (record.containsKey('name') && time0 is num) return time0.toInt();
      final time = _runFirstMemberTime(record, record['args']);
      if (time != null) return time;
      continue;
    }
    // 裸 chunk（本内核形状）：时刻在 record.time
    final time = record['time'];
    if (time is num && _isTokenChunk(record)) return time.toInt();
  }
  return null;
}

/// 打包段里第一条满足 isTokenDelta 的成员时刻（原版 :295-303）。
///
/// 成员时刻 = time0 加上此前所有 dt；dt 长度是成员数 - 1
/// （原版 validateRun :507-521 强校验）。本函数对长度不符的记录保守返回
/// null（原版会 throw TypeError；客户端不该因为一条坏记录整条崩溃）。
int? _runFirstMemberTime(Map record, Object? members) {
  if (members is! List) return null;
  final time0 = record['time0'];
  if (time0 is! num) return null;
  final dt = record['dt'];
  if (dt is! List || dt.length < members.length - 1) return null;
  var time = time0.toInt();
  for (var i = 0; i < members.length; i += 1) {
    if (i > 0) {
      final gap = dt[i - 1];
      if (gap is! num) return null;
      time += gap.toInt();
    }
    final member = members[i];
    if (member is String && member.isNotEmpty) return time;
  }
  return null;
}

/// 一个 chunk 是否携带模型的第一个输出 token（原版 isTokenDelta :250-260）。
bool _isTokenChunk(Object? chunk) {
  if (chunk is! Map) return false;
  switch (chunk['type']) {
    case 'text-delta':
    case 'reasoning-delta':
      final text = chunk['text'];
      return text is String && text.isNotEmpty;
    case 'tool-call-delta':
      final args = chunk['argumentsDelta'];
      final hasArgs = args is String && args.isNotEmpty;
      final hasName = chunk.containsKey('name') && chunk['name'] is String;
      return hasArgs || hasName;
    default:
      return false;
  }
}

/// 流里**最后一条** usage chunk 的 usage（原版 lastAssistantStreamChunk(
/// stream, 'usage')，assistant-stream.ts:373-382）。
///
/// 原版只在 type:'chunk' 记录里找（:379 的判据），从尾往头扫、命中即停。
/// 本内核的裸 chunk 形状（{type:'usage', usage}）也认，作为兼容垫片。
Object? _lastStreamUsage(Object? stream) {
  if (stream is! List) return null;
  for (var i = stream.length - 1; i >= 0; i -= 1) {
    final record = stream[i];
    if (record is! Map) continue;
    if (record['type'] == 'chunk') {
      final chunk = record['chunk'];
      if (chunk is Map && chunk['type'] == 'usage' && chunk['usage'] is Map) {
        return chunk['usage'];
      }
      continue;
    }
    // 裸 chunk：只有 usage 类型有意义（其它类型不携带 usage）
    if (record['type'] == 'usage' && record['usage'] is Map) {
      return record['usage'];
    }
  }
  return null;
}

/// 一条事件的 usage 样本（原版 usage-projection.ts:82-86 的 usageOf）。
///
///   * assistant/message：data.usage 优先；没有就看内嵌流的最后一条 usage
///     （usage-projection.ts:83）；
///   * assistant/attempt：**只看**内嵌流（:84-85）—— attempt 不携带 data.usage；
///   * 其他事件类型：undefined（:84）。
Object? _usageOf(SessionEvent event) {
  if (event.type == 'assistant/message' && event.data['usage'] != null) {
    return event.data['usage'];
  }
  if (event.type != 'assistant/message' && event.type != 'assistant/attempt') {
    return null;
  }
  return _lastStreamUsage(event.data['stream']);
}

/// 把一份 usage 记录折成四桶（原版 usage-projection.ts:21-26 的 bucketsFrom）。
///
/// 原版 usage.inputTokens / usage.outputTokens 是**必填**
/// （dsh-llm/src/types.ts:182-184），cache 两桶可选、缺省 0（:24-25 的 ?? 0）。
/// 本内核的 usage JSON 直传，所以这里按 zod schema（usage-projection.ts:45-50
/// 的 nonnegative int）做形状防御：两个必填桶不是有限非负数 → 整条样本作废
/// （返回 null），这样「没有 projection 值」的行为与原版一致，绝不伪造 0。
TokenUsageTotals? _bucketsFrom(Object? usage) {
  if (usage is! Map) return null;
  final input = _nonNegativeNumOrNull(usage['inputTokens']);
  final output = _nonNegativeNumOrNull(usage['outputTokens']);
  if (input == null || output == null) return null;
  final cacheRead = _nonNegativeNumOrNull(usage['cacheReadTokens']);
  final cacheWrite = _nonNegativeNumOrNull(usage['cacheWriteTokens']);
  // 给了但值非法（负数/非数）→ 整条样本作废，不静默当 0
  if (cacheRead == null && usage.containsKey('cacheReadTokens')) return null;
  if (cacheWrite == null && usage.containsKey('cacheWriteTokens')) return null;
  return TokenUsageTotals(
    uncachedInputTokens: input.toInt(),
    outputTokens: output.toInt(),
    cacheReadTokens: (cacheRead ?? 0).toInt(),
    cacheWriteTokens: (cacheWrite ?? 0).toInt(),
  );
}

/// 「替换式累加」（原版 usage-projection.ts:34-43 的 addReplacing）。
///
/// 为什么是替换不是累加：同一个 (turn, step) 可能先以 assistant/attempt 报一次
/// usage、再以 assistant/message 报同一个 step 的 usage；累加会把同一份 token
/// 算两遍。原版用 last 槽记住上一个 (turn, step) 的桶，相等才替换。
TokenUsageTotals _addReplacing(
  TokenUsageTotals totals,
  TokenUsageTotals? previous,
  TokenUsageTotals next,
) =>
    TokenUsageTotals(
      uncachedInputTokens: totals.uncachedInputTokens -
          (previous?.uncachedInputTokens ?? 0) +
          next.uncachedInputTokens,
      outputTokens:
          totals.outputTokens - (previous?.outputTokens ?? 0) + next.outputTokens,
      cacheReadTokens: totals.cacheReadTokens -
          (previous?.cacheReadTokens ?? 0) +
          next.cacheReadTokens,
      cacheWriteTokens: totals.cacheWriteTokens -
          (previous?.cacheWriteTokens ?? 0) +
          next.cacheWriteTokens,
    );

/// 打开中的 step 边界（原版 projection.ts:70-75 的 openStep 内联对象）。
class _OpenStep {
  const _OpenStep({
    required this.turn,
    required this.step,
    required this.startTime,
    this.firstTokenTime,
  });

  final int turn;
  final int step;
  final int startTime;
  final int? firstTokenTime;
}

/// 一个会话的**增量**统计折叠器 —— 镜像原版两个投影单元的 apply。
///
/// 用法：喂入完整事件序列（从会话开始），或从某个快照点开始增量喂入。
/// 两个投影**互不影响**：sessionStats 与 tokenUsage 是独立单元，放一个类里
/// 只是因为同一个消费方（StatsPills / ContextMeter）同时读取它们。
///
/// 为什么 in-flight 边界也要搬过来（openStep / pendingCalls / last 槽）：
/// 它们不是优化，而是**决定哪条事件算收尾**的状态。少了 openStep，
/// assistant/message 找不到它的 step/start 就只能丢弃墙钟时间（原版
/// projection.ts:139-141 的提前 return 就是这个语义）。
class SessionStatsFolder {
  WindowStats _stats = const WindowStats();
  TokenUsageTotals _usage = const TokenUsageTotals();

  /// 上一条计数过的 step/end 的轮号；null = 还没有
  /// （原版 projection.ts:57-60 的 lastTurn）。
  int? _lastTurn;

  /// 打开中的 step 边界；null = 不在 step 内或消息已组装
  /// （原版 projection.ts:61 的 openStep）。
  _OpenStep? _openStep;

  /// 已派发但结果未落地的工具调用，按 callId
  /// （原版 projection.ts:62-63 的 pendingCalls）。
  final Map<String, int> _pendingCalls = <String, int>{};

  /// tokenUsage 折叠的 last 槽（原版 usage-projection.ts:57-64 的 last）：
  /// 上一次计入的 (turn, step) 与其桶；null = 槽已关闭。
  int? _lastUsageTurn;
  int? _lastUsageStep;
  TokenUsageTotals? _lastUsageBuckets;

  /// **非原版路径**的流式临时用量（见 [accumulateUsage]）。
  TokenUsageTotals? _liveUsage;

  /// 当前累计值（原版 wire.view 的 sessionStats，projection.ts:195-204）。
  WindowStats get stats => _stats;

  /// 当前累计的四桶（原版 wire.view 的 tokenUsage，usage-projection.ts:143）。
  TokenUsageTotals get usage => _usage;

  /// 流式期临时用量；null 表示没有临时值。
  ///
  /// **非原版路径**：原版靠宿主投影，流式期没有这个值。这里只在
  /// 「事件还没落盘、但用户已经在等读数」时给 UI 一个临时显示，
  /// 事件值到达即清空（见 [accumulateUsage]）。
  TokenUsageTotals? get liveUsage => _liveUsage;

  /// 展示用用量：有事件值就用事件值，否则回落临时值。
  ///
  /// **非原版路径**：原版只读投影值，没有这个回落。加它只是为了
  /// 让流式期的读数不闪回 0；事件值一旦到达必然覆盖它。
  TokenUsageTotals get displayUsage =>
      _usage.hasBilling ? _usage : (_liveUsage ?? _usage);

  /// 折叠一条事件。未知类型忽略 —— 与原版 default 分支一致
  /// （projection.ts:189-191）：插件会写自定义事件类型，不能因此中断折叠。
  void apply(SessionEvent event) {
    final data = event.data;
    switch (event.type) {
      case 'step/start':
        // projection.ts:127-131：开一个 step 边界；firstTokenTime 从 null 起，
        // 不沿用上一步的值。
        _openStep = _OpenStep(
          turn: _asInt(data['turn']),
          step: _asInt(data['step']),
          startTime: event.time,
        );
        break;

      case 'assistant/attempt':
        _applyAttempt(event);
        break;

      case 'assistant/message':
        _applyAssistantMessage(event);
        break;

      case 'tool/call':
        // projection.ts:161-162：记派发时刻，按 callId 存。
        _pendingCalls[_asString(data['callId'])] = event.time;
        break;

      case 'tool/result':
        _applyToolResult(event);
        break;

      case 'step/end':
        // projection.ts:176-183：lastTurn 相等说明同轮的下一个 step，不加轮数。
        _stats = _stats.copyWith(
          turns:
              _lastTurn == _asInt(data['turn']) ? _stats.turns : _stats.turns + 1,
          steps: _stats.steps + 1,
        );
        _lastTurn = _asInt(data['turn']);
        _openStep = null;
        break;

      case 'turn/end':
        // projection.ts:184-188：结果没落地的工具调用属于被取消/失败的轮；
        // 结果总在自己的轮内落地，所以丢掉残留而不是让持久状态无限增长。
        if (_pendingCalls.isNotEmpty) _pendingCalls.clear();
        break;

      case 'llm/retry-started':
        // usage-projection.ts:117-121：重试开始即关闭 replacement 槽，
        // 让重试后的 attempt **重新累加**而不是替换掉已计费的那次。
        if (_lastUsageTurn == _asInt(data['turn']) &&
            _lastUsageStep == _asInt(data['step'])) {
          _lastUsageTurn = null;
          _lastUsageStep = null;
          _lastUsageBuckets = null;
        }
        break;
    }
  }

  /// assistant/attempt：两条投影各取各的（原版对同一条事件的两个分支）。
  void _applyAttempt(SessionEvent event) {
    final turn = _asInt(event.data['turn']);
    final step = _asInt(event.data['step']);
    // sessionStats 侧（projection.ts:132-138）：
    //   * 只有 openStep 存在**且 turn/step 相等**才受理（:133-134）；
    //   * openStep 已有首 token 时不再覆盖（:135，重试流不得改写已记录的首 token）；
    //   * stream 里找不到首 token 就不动（:136）。
    final open = _openStep;
    if (open != null &&
        open.turn == turn &&
        open.step == step &&
        open.firstTokenTime == null) {
      final first = assistantStreamFirstTokenTime(event.data['stream']);
      if (first != null) {
        _openStep = _OpenStep(
          turn: open.turn,
          step: open.step,
          startTime: open.startTime,
          firstTokenTime: first,
        );
      }
    }
    // tokenUsage 侧（usage-projection.ts:122-142）：attempt 的样本只来自内嵌流。
    _recordUsage(turn, step, _usageOf(event));
  }

  void _applyAssistantMessage(SessionEvent event) {
    final turn = _asInt(event.data['turn']);
    final step = _asInt(event.data['step']);
    // --- sessionStats 侧（projection.ts:139-160）---
    final open = _openStep;
    if (open != null && open.turn == turn && open.step == step) {
      // projection.ts:142：openStep 的首 token 优先，其次才是本事件的 stream。
      final firstToken =
          open.firstTokenTime ??
          assistantStreamFirstTokenTime(event.data['stream']);
      // projection.ts:145-148：先记模型墙钟，再关闭边界 ——
      // 「一个 step 只组装一条 message」这条不变量让重复消息不会二次计入。
      var next = _stats.copyWith(
        llmMs: _stats.llmMs + _max0(event.time - open.startTime),
      );
      if (firstToken != null) {
        // projection.ts:150-152
        next = next.copyWith(
          ttftMs: next.ttftMs + _max0(firstToken - open.startTime),
          ttftSteps: next.ttftSteps + 1,
        );
        final outputTokens = _usageOutputTokens(event.data['usage']);
        if (outputTokens != null) {
          // projection.ts:153-157：**只有** provider 报了输出 token 的步才计解码，
          // 否则 tok/s 的分母会被放大、速度看着变慢。
          next = next.copyWith(
            decodeMs: next.decodeMs + _max0(event.time - firstToken),
            decodeTokens: next.decodeTokens + outputTokens,
          );
        }
      }
      _stats = next;
      _openStep = null;
    }
    // --- tokenUsage 侧（usage-projection.ts:122-142）---
    _recordUsage(turn, step, _usageOf(event));
  }

  void _applyToolResult(SessionEvent event) {
    // projection.ts:163-175：callId 取自 message.source.callId。
    //
    // 原版注释（:165-168）特别说明这里必须是**自有键**检查：callId 由 provider
    // 铸造（模型/工具的 JSON 边界），可能是 constructor / toString 这类
    // 原型属性名，用 in 判断会命中原型链，把 toolMs 污染成 NaN。
    // Dart 的 Map 下标本来就只查自有键，语义与原版一致。
    final message = event.data['message'];
    final source = message is Map ? message['source'] : null;
    final callId = source is Map ? source['callId'] : null;
    if (callId is! String) return; // 原版：取不到 callId 就当未配对（:168-170）
    final dispatched = _pendingCalls[callId];
    if (dispatched == null) return;
    _pendingCalls.remove(callId);
    _stats = _stats.copyWith(
      toolMs: _stats.toolMs + _max0(event.time - dispatched),
    );
  }

  /// tokenUsage 的样本入账（usage-projection.ts:122-142）。
  void _recordUsage(int turn, int step, Object? usageSample) {
    if (usageSample == null) return; // :126-127 sample === undefined 时不改状态
    final buckets = _bucketsFrom(usageSample);
    if (buckets == null) return; // 形状非法：按「没有样本」处理，不伪造
    final previous = (_lastUsageTurn == turn && _lastUsageStep == step)
        ? _lastUsageBuckets
        : null;
    if (previous != null && buckets.sameBuckets(previous)) return; // :135-136 短路
    _usage = _addReplacing(_usage, previous, buckets); // :138-141
    _lastUsageTurn = turn;
    _lastUsageStep = step;
    _lastUsageBuckets = buckets;
    // 事件值到达：**覆盖**流式临时值（见 accumulateUsage）。
    _liveUsage = null;
  }

  /// 收一条流式 chunk 里携带的 usage，作为**临时显示值**。
  ///
  /// **非原版路径**（本文件头已登记）：原版没有这个入口，它靠宿主的
  /// tokenUsage 投影在每次请求结束后更新。本内核要在流式期就显示用量，
  /// 所以这里把 {type:'usage', usage} 的 chunk 直接记下来。
  ///
  /// 语义刻意是「**最后一条覆盖**」而不是累加：一条 usage chunk 是**一次请求**
  /// 的样本（dsh-llm/src/types.ts:502 的 StreamChunk 只有 usage: TokenUsage），
  /// 不是增量；累加会把同一次请求算成 N 次。
  ///
  /// 覆盖规则：任何一条持久事件带来 usage 后，本临时值被清空
  /// （见 [_recordUsage] 末尾）；因此它**只在事件值尚未到达时**可见，
  /// 不会和日志值并存或叠加。
  void accumulateUsage(Map<String, dynamic> chunk) {
    if (chunk['type'] != 'usage') return;
    final buckets = _bucketsFrom(chunk['usage']);
    if (buckets != null) _liveUsage = buckets;
  }

  /// 回到初始状态 —— 等价于原版 definition 的 init()
  /// （projection.ts:111-123、usage-projection.ts:115）。
  ///
  /// 原版的 init 是「新会话/新单元实例」的初值；客户端换会话时复用同一对象，
  /// 所以这里显式给一个 reset，语义与 init 逐字段相同。
  void reset() {
    _stats = const WindowStats();
    _usage = const TokenUsageTotals();
    _lastTurn = null;
    _openStep = null;
    _pendingCalls.clear();
    _lastUsageTurn = null;
    _lastUsageStep = null;
    _lastUsageBuckets = null;
    _liveUsage = null;
  }
}

/// 一次性折叠整段事件（便捷入口；语义等同「新建 folder 并逐条 apply」）。
///
/// 返回 (stats, usage) 二元组，避免调用方为两个值写两遍遍历。
(WindowStats, TokenUsageTotals) foldSessionStats(List<SessionEvent> events) {
  final folder = SessionStatsFolder();
  for (final event in events) {
    folder.apply(event);
  }
  return (folder.stats, folder.usage);
}

/// provider 报告的补全 token（原版 usageOutputTokens，projection.ts:97-104）。
///
/// 只有「有限、不小于 0 的数」才算，否则 null —— 原版对非法值一律按
/// 「未记录」处理，不猜、不兜底成 0（否则 decodeMs 的门槛会被一个假 0 打开）。
int? _usageOutputTokens(Object? usage) {
  if (usage is! Map) return null;
  return _nonNegativeNumOrNull(usage['outputTokens'])?.toInt();
}

int _max0(int value) => value < 0 ? 0 : value;

int _asInt(Object? value) => value is num ? value.toInt() : 0;

String _asString(Object? value) => value is String ? value : '';

/// 有限且不小于 0 的数，否则 null（原版 zod nonnegative 的客户端口径）。
num? _nonNegativeNumOrNull(Object? value) {
  if (value is! num) return null;
  if (!value.isFinite) return null;
  if (value < 0) return null;
  return value;
}

int _nonNegativeInt(Object? value) =>
    (_nonNegativeNumOrNull(value) ?? 0).toInt();
