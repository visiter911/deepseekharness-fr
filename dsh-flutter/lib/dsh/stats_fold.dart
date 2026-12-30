/// 统计视图的数据折叠：把会话事件流折成「轮 → 步」两级的计量。
///
/// 原版是在客户端从会话事件折叠（`client-ui-stats/src/client/stats-definition.ts`
/// 按 `step/start` 起节点、`stats-fold.ts` 的 `foldEvent`/`stepMetrics`
/// 逐事件累积、`stats-aggregate.ts` 的 `aggregateTurn` 把步合成轮）。
/// 本机内核没有服务端投影（`session/follow` 不带 projections），所以这里同样
/// 从客户端手里的 [SessionEvent] 流现折，**不假装有服务端投影**。
///
/// 计量口径逐条对齐原版 `stepMetrics`（stats-fold.ts:633-682）：
///   * ttft = 首 token 时刻 − 步开始（两值都在才有，夹到 ≥0）；
///   * model = 完整回复时刻 − 步开始（含首 token 延迟）；
///   * decode = 完整回复 − 首 token；tps = 输出 token ÷ (decode/1000)；
///   * context = usage 的 input + cacheRead + cacheWrite（stats-usage.ts）；
///   * tool = 每个配对调用（call→result）的耗时之和；没有配对调用则 null；
///   * wall = 步结束 − 步开始。
///
/// 与 `lib/dsh/session_stats.dart` 的关系：那边的 [StepReading] /
/// [assistantStepReading] 是**同口径**的现成实现（原版 turn-metrics.ts），
/// 这里直接调用它算 ttft/decode，不再写第二份公式。
library;

import 'models.dart';
import 'session_stats.dart';

/// 一次工具调用（原版 StatsCall 的表格所需子集）。
class StatsCall {
  const StatsCall({
    required this.id,
    required this.name,
    required this.time,
    this.resultTime,
    this.isError = false,
    this.chars = 0,
  });

  final String id;
  final String name;

  /// 调用时刻（epoch ms）。
  final int time;

  /// 结果时刻；null = 还没有结果（原版 toolPending）。
  final int? resultTime;

  final bool isError;

  /// 结果文本字符数（原版 call.chars，进入下一步上下文的那部分）。
  final int chars;

  bool get settled => resultTime != null;

  int? get durationMs => resultTime == null ? null : (resultTime! - time);
}

/// 一步的全部计量（原版 StatsStepMetrics 的视图子集）。
class StatsStep {
  const StatsStep({
    required this.turn,
    required this.step,
    this.startTime,
    this.endTime,
    this.firstTokenTime,
    this.messageTime,
    this.ttftMs,
    this.modelMs,
    this.decodeMs,
    this.tps,
    this.context,
    this.output,
    this.cacheRead,
    this.cacheWrite,
    this.cacheHit,
    this.toolMs,
    this.toolPending = 0,
    this.tools = const <({String name, int count})>[],
    this.calls = const <StatsCall>[],
    this.toolOutputChars = 0,
    this.toolErrors = 0,
    this.retries = 0,
    this.answer = '',
    this.running = false,
    this.aborted = false,
    this.closed = false,
  });

  final int turn;
  final int step;
  final int? startTime;
  final int? endTime;
  final int? firstTokenTime;
  final int? messageTime;

  /// 首 token 延迟（原版 ttft）。
  final int? ttftMs;

  /// 模型用时（步开始 → 完整回复）。
  final int? modelMs;

  /// 生成用时（首 token → 完整回复）。
  final int? decodeMs;

  /// 输出速度 tok/s。
  final double? tps;

  /// 上下文 token 数（input + cacheRead + cacheWrite）。
  final int? context;
  final int? output;
  final int? cacheRead;
  final int? cacheWrite;

  /// 缓存命中率 cacheRead ÷ context，上限 1。
  final double? cacheHit;

  /// 已配对工具调用耗时之和；没有任何配对调用时为 null。
  final int? toolMs;

  /// 还没有结果的调用数。
  final int toolPending;

  final List<({String name, int count})> tools;
  final List<StatsCall> calls;
  final int toolOutputChars;
  final int toolErrors;

  /// 重试次数（llm/retry 事件条数）。
  final int retries;

  /// 该步助手正文（表格「执行内容」列在没有工具调用时显示摘要）。
  final String answer;

  /// 该步是否还在进行（没收到 step/end，或没收到完整回复）。
  final bool running;

  /// 结束了但没有完整回复（原版 aborted）。
  final bool aborted;

  /// 是否已收尾。
  final bool closed;

  /// 总用时：步开始 → 步结束（端点都在才有）。
  int? get wallMs {
    final int? s = startTime;
    final int? e = endTime;
    if (s == null || e == null) return null;
    final int d = e - s;
    return d < 0 ? 0 : d;
  }

  /// 只替换工具计量相关列（审计 #115：跨步迟到的 tool/result 回填后重算）。
  StatsStep copyWith({
    List<StatsCall>? calls,
    int? toolMs,
    int? toolPending,
    int? toolOutputChars,
    int? toolErrors,
  }) {
    return StatsStep(
      turn: turn,
      step: step,
      startTime: startTime,
      endTime: endTime,
      firstTokenTime: firstTokenTime,
      messageTime: messageTime,
      ttftMs: ttftMs,
      modelMs: modelMs,
      decodeMs: decodeMs,
      tps: tps,
      context: context,
      output: output,
      cacheRead: cacheRead,
      cacheWrite: cacheWrite,
      cacheHit: cacheHit,
      toolMs: toolMs,
      toolPending: toolPending ?? this.toolPending,
      tools: tools,
      calls: calls ?? this.calls,
      toolOutputChars: toolOutputChars ?? this.toolOutputChars,
      toolErrors: toolErrors ?? this.toolErrors,
      retries: retries,
      answer: answer,
      running: running,
      aborted: aborted,
      closed: closed,
    );
  }
}
/// 折叠器把 [SessionEvent] 逐条折成「轮 → 步」。
///
/// 纯函数语义（可以用同一串事件重放出同样的结果），所以可以整段重折；
/// 调用方持有事件列表后只需 [reset] + 逐条 [add]。
class StatsFolder {
  StatsFolder();

  /// 轮 → 步（按出现顺序）。
  final Map<int, List<StatsStep>> _turns = <int, List<StatsStep>>{};
  int _turn = 0;

  /// 当前步的原始累加态（折叠中途的可变结构）。
  _StepAccum? _cur;

  /// 每轮的第一个用户提示（原版「第一个写下的提示词胜过后来的重试」）。
  final Map<int, ({String text, String source})> _prompts =
      <int, ({String text, String source})>{};

  void reset() {
    _turns.clear();
    _prompts.clear();
    _cur = null;
    _turn = 0;
  }

  /// 折一条事件。
  void add(SessionEvent e) {
    switch (e.type) {
      case 'turn/start':
        _flush();
        _turn++;
        // 先把这一轮登记进表：只有提示、没有步的轮次也要出现（原版按轮分组，
        // 空轮照样是「0 步」的一行），否则它会被 _flush 之外的全部逻辑漏掉。
        _turns.putIfAbsent(_turn, () => <StatsStep>[]);
        break;
      case 'turn/end':
        _flush();
        break;
      case 'step/start':
        _flush();
        _cur = _StepAccum(turn: _turn, step: _nextStep(_turn), startTime: e.time);
        break;
      case 'step/end':
        final _StepAccum? cur = _cur;
        if (cur == null) break;
        cur.endTime = e.time;
        cur.closed = true;
        // 立即封存当前步（审计 #115）。
        //
        // 早先只打 closed 标记、等下一次 step/start/turn/end 才 `_flush()`：
        // `step/end` 之后到 `step/start` 之前到达的 retry/tool/assistant 事件会继续
        // 写进这个**已经结束**的步（污染 wallMs/answer/工具数）。现在就收走，让它
        // 不可再变；迟到的 `tool/result` 走 `_callOwners` 的 owner 反向回写。
        _flush();
        break;
      case 'assistant/message':
        _onAssistant(e);
        break;
      case 'llm/retry':
      case 'llm/retry-started':
        _cur?.retries += 1;
        break;
      case 'tool/call':
        _onToolCall(e);
        break;
      case 'tool/result':
        _onToolResult(e);
        break;
      case 'user/message':
        _onUser(e);
        break;
    }
  }

  /// 轮级工具配对索引（审计 #115）：callId -> 最新已知的 [StatsCall]。
  ///
  /// 为什么必须挂在 Folder 而不是当前步：跨步/跨批重放时，`tool/result` 可能在
  /// 下一步已经 `step/start`（甚至该轮已 `turn/end`）之后才到达。只查 `_cur.calls`
  /// 会「配不上当前步、也补不回上一步」，那一步的 resultTime 永远停在 null。
  final Map<String, StatsCall> _callIndex = <String, StatsCall>{};

  /// callId -> 它所属的步（回写用；元素可能已被封存）。
  final Map<String, _StepAccum> _callOwners = <String, _StepAccum>{};

  /// 当前全部轮（按轮号升序）。
  List<StatsTurn> turns() {
    _flush();
    final List<int> keys = _turns.keys.toList()..sort();
    return <StatsTurn>[
      for (final int t in keys)
        StatsTurn(
          turn: t,
          steps: List<StatsStep>.unmodifiable(_turns[t]!),
          prompt: _prompts[t]?.text,
          promptSource: _prompts[t]?.source,
        ),
    ];
  }

  int _nextStep(int turn) => _turns[turn]?.length ?? 0;

  /// 把当前步折定并挂到所属轮（原版一个 step/start 出一条计量）。
  void _flush() {
    final _StepAccum? cur = _cur;
    if (cur == null) return;
    _cur = null;
    final StatsStep step = cur.toStep();
    _turns.putIfAbsent(step.turn, () => <StatsStep>[]).add(step);
  }

  void _onUser(SessionEvent e) {
    // 只有人类输入才算「触发」；注入的上下文不算（原版 promptOf 只看 user）。
    if (!e.isAppendOrigin) return;
    final Map<String, dynamic>? msg = eventMessage(e);
    final Object? src = msg?['source'] ?? e.data['source'];
    final String kind = src is Map ? (src['kind'] as String? ?? '') : '';
    final String text = messageText(msg).trim();
    if (text.isEmpty && kind.isEmpty) return;
    final int turn = _turn == 0 ? 1 : _turn;
    final ({String text, String source})? prev = _prompts[turn];
    if (prev != null) {
      // 已有提示：只在原来为空而这次有正文时替换（原版同口径）。
      if (prev.text.isEmpty && text.isNotEmpty) {
        _prompts[turn] = (text: text, source: prev.source.isEmpty ? kind : prev.source);
      }
      return;
    }
    _prompts[turn] = (text: text, source: kind.isEmpty ? 'user' : kind);
  }

  void _onAssistant(SessionEvent e) {
    _StepAccum? cur = _cur;
    if (cur == null) {
      // 窗口被裁剪时 step/start 可能不在：仍按「当前轮的下一步」记账，
      // 与原版 fallbackState 从剩余事件重建边界同义。
      cur = _StepAccum(turn: _turn == 0 ? 1 : _turn, step: _nextStep(_turn == 0 ? 1 : _turn));
      _cur = cur;
    }
    final Map<String, dynamic>? msg = eventMessage(e);
    final (String reasoning, String text) parts = messageParts(msg);
    if (parts.$2.trim().isNotEmpty) cur.answer = parts.$2;
    final Object? usage = e.data['usage'] ?? (msg?['usage']);
    final _UsageReading? reading = _usageReading(usage);
    cur.context = reading?.context;
    cur.output = reading?.output;
    cur.cacheRead = reading?.cacheRead;
    cur.cacheWrite = reading?.cacheWrite;
    cur.messageTime = e.time;
    // 首 token 时刻：原版取该消息的 assistant stream 里的第一条 token delta
    // （assistantStreamFirstTokenTime）；我方 session_stats 有同款实现。
    final int? first =
        assistantStreamFirstTokenTime(e.data['message']?['stream'] ?? e.data['stream']);
    if (first != null) cur.firstTokenTime = first;
    if (e.data['interrupted'] == true) cur.interrupted = true;
  }

  void _onToolCall(SessionEvent e) {
    final _StepAccum? cur = _cur;
    if (cur == null) return;
    final String id = e.data['callId'] as String? ?? 'call-${e.seq}';
    final String name = e.data['name'] as String? ?? '';
    final StatsCall call = StatsCall(id: id, name: name, time: e.time);
    cur.calls[id] = call;
    // 轮级登记（审计 #115）：后续 result 哪怕落在下一步/已封存步也能找回它。
    _callIndex[id] = call;
    _callOwners[id] = cur;
  }

  void _onToolResult(SessionEvent e) {
    final Map<String, dynamic>? msg = eventMessage(e);
    // ---- callId 位置（审计 #84，P1）----
    //
    // 内核的 `tool/result` 形状是
    //   data: { turn, step, message: { toolCallId, isError, content, source: { callId } }, ... }
    // （dsh-core-cpp/src/loop/agent_loop.cc 的 commit_tool_result），**顶层没有 callId**。
    // 早先只读 `e.data['callId']` → 恒 ''，`calls['']` 恒 null 直接 return，于是
    // 统计页的工具耗时/错误数/输出字符数全废、toolPending 永远等于发起的调用数。
    // 取值顺序与 session_stats.dart 对齐：msg.toolCallId → msg.source.callId → data.callId。
    final Object? src = msg?['source'];
    final String id = (msg?['toolCallId'] as String?) ??
        (src is Map ? (src['callId'] as String?) : null) ??
        (e.data['callId'] as String?) ??
        '';
    // ---- 轮级索引（审计 #115）----
    // 先查当前步，再查**本轮**已封存的步（跨步迟到的结果也要能补回上一步）。
    final StatsCall? call = _callIndex[id];
    if (call == null) return;
    final String resultText = messageText(msg);
    final bool failed = e.data['isError'] == true ||
        (msg?['isError'] == true) ||
        (e.data['error'] is Map && (e.data['error'] as Map).isNotEmpty) ||
        (msg?['error'] is Map && (msg!['error'] as Map).isNotEmpty);
    final StatsCall updated = StatsCall(
      id: call.id,
      name: call.name,
      time: call.time,
      resultTime: e.time,
      isError: failed,
      chars: resultText.length,
    );
    // 回写它所属的那一步（可能已经不是当前步）。
    final _StepAccum? owner = _callOwners[id];
    if (owner != null) owner.calls[id] = updated;
    _callIndex[id] = updated;
    // 若该步早就被封存成不可变 StatsStep，按 callId 就地替换它。
    if (owner != null) _patchSealedStep(owner.turn, owner.step, updated);
  }

  /// 把某步已封存（已 `_flush()` 过）的 `calls` 里那条调用替换成 [updated]。
  ///
  /// 封存后 `StatsStep` 是不可变的，所以这里是**整条重建**该步并替换进 `_turns`；
  /// 每步的调用数极少（通常 0~3 个），重建成本可以忽略。
  void _patchSealedStep(int turn, int step, StatsCall updated) {
    final List<StatsStep>? steps = _turns[turn];
    if (steps == null) return;
    for (int i = 0; i < steps.length; i++) {
      final StatsStep s = steps[i];
      if (s.step != step) continue;
      final List<StatsCall> calls = <StatsCall>[
        for (final StatsCall c in s.calls) if (c.id == updated.id) updated else c,
      ];
      // 该步的聚合列（toolMs/chars/errors/pending）依赖 calls，一并重算。
      int? toolMs;
      int chars = 0;
      int errors = 0;
      int pending = 0;
      for (final StatsCall c in calls) {
        if (c.resultTime == null) {
          pending += 1;
        } else {
          toolMs = (toolMs ?? 0) + (c.durationMs ?? 0);
          chars += c.chars;
          if (c.isError) errors += 1;
        }
      }
      steps[i] = s.copyWith(
            calls: calls,
            toolMs: toolMs,
            toolPending: pending,
            toolOutputChars: chars,
            toolErrors: errors,
          );
      return;
    }
  }
}
/// 一步折叠中途的可变累加态。
class _StepAccum {
  _StepAccum({required this.turn, required this.step, this.startTime});

  final int turn;
  final int step;
  final int? startTime;
  int? endTime;
  int? messageTime;
  int? firstTokenTime;
  int? context;
  int? output;
  int? cacheRead;
  int? cacheWrite;
  String answer = '';
  int retries = 0;
  bool closed = false;
  bool interrupted = false;
  final Map<String, StatsCall> calls = <String, StatsCall>{};

  StatsStep toStep() {
    final StepReading reading = assistantStepReading(
      completedTime: messageTime ?? 0,
      stepStartTime: startTime,
      firstTokenTime: firstTokenTime,
      usage: context == null ? null : <String, dynamic>{'outputTokens': output},
    );
    final int? decodeMs = messageTime == null ? null : reading.decodeMs;
    final double? tps =
        (decodeMs != null && decodeMs > 0 && output != null && output! > 0)
            ? output! / (decodeMs / 1000)
            : null;
    final double? cacheHit = context == null || context == 0
        ? null
        : ((cacheRead ?? 0) / context!).clamp(0.0, 1.0);
    // 工具计量：已配对的调用求和，未配对计入 pending（原版 tool/toolPending）。
    int? toolMs;
    int pending = 0;
    int chars = 0;
    int errors = 0;
    final Map<String, int> toolCounts = <String, int>{};
    for (final StatsCall call in calls.values) {
      if (call.name.isNotEmpty) {
        toolCounts[call.name] = (toolCounts[call.name] ?? 0) + 1;
      }
      if (call.resultTime == null) {
        pending += 1;
      } else {
        toolMs = (toolMs ?? 0) + (call.durationMs ?? 0);
        chars += call.chars;
        if (call.isError) errors += 1;
      }
    }
    return StatsStep(
      turn: turn,
      step: step,
      startTime: startTime,
      endTime: endTime,
      firstTokenTime: firstTokenTime,
      messageTime: messageTime,
      ttftMs: reading.ttftMs,
      modelMs: (startTime != null && messageTime != null)
          ? _max0(messageTime! - startTime!)
          : null,
      decodeMs: decodeMs,
      tps: tps,
      context: context,
      output: output,
      cacheRead: cacheRead,
      cacheWrite: cacheWrite,
      cacheHit: cacheHit,
      toolMs: toolMs,
      toolPending: pending,
      tools: <({String name, int count})>[
        for (final MapEntry<String, int> e in toolCounts.entries)
          (name: e.key, count: e.value),
      ],
      calls: calls.values.toList(growable: false),
      toolOutputChars: chars,
      toolErrors: errors,
      retries: retries,
      answer: answer,
      running: !closed,
      aborted: closed && messageTime == null,
      closed: closed,
    );
  }
}

int _max0(int v) => v < 0 ? 0 : v;

/// usage 四桶（原版 stats-usage.ts 的 contextTokens/outputTokens/cacheRead/cacheWrite）。
class _UsageReading {
  const _UsageReading({this.context, this.output, this.cacheRead, this.cacheWrite});
  final int? context;
  final int? output;
  final int? cacheRead;
  final int? cacheWrite;
}

_UsageReading? _usageReading(Object? usage) {
  if (usage is! Map) return null;
  final Object? input = usage['inputTokens'];
  final Object? output = usage['outputTokens'];
  if (input is! num || output is! num) return null;
  final int cr = usage['cacheReadTokens'] is num ? (usage['cacheReadTokens'] as num).toInt() : 0;
  final int cw = usage['cacheWriteTokens'] is num ? (usage['cacheWriteTokens'] as num).toInt() : 0;
  return _UsageReading(
    context: input.toInt() + cr + cw,
    output: output.toInt(),
    cacheRead: cr,
    cacheWrite: cw,
  );
}
/// 一轮：轮号 + 该轮的步 + 触发提示。
class StatsTurn {
  const StatsTurn({
    required this.turn,
    required this.steps,
    this.prompt,
    this.promptSource,
  });

  final int turn;
  final List<StatsStep> steps;

  /// 触发这一轮的人类提示词（没有就是 null）。
  final String? prompt;

  /// 提示来源（原版 prompt.source，如 user / schedule / tool-jobs）。
  final String? promptSource;

  /// 轮的开始时刻 = 第一步开始。
  int? get startTime => steps.isEmpty ? null : steps.first.startTime;

  /// 轮的总用时：首步开始 → 末步结束（末步在跑则为 null，原版同口径）。
  int? get wallMs {
    if (steps.isEmpty) return null;
    final StatsStep last = steps.last;
    if (last.running) return null;
    final int? s = steps.first.startTime;
    final int? e = last.endTime;
    if (s == null || e == null) return null;
    final int d = e - s;
    return d < 0 ? 0 : d;
  }

  /// 最后一步的上下文（原版「最新」口径）。
  int? get latestContext {
    int? ctx;
    for (final StatsStep s in steps) {
      if (s.context != null) ctx = s.context;
    }
    return ctx;
  }

  /// 各步上下文之和（原版「累计」口径）。
  int? get cumulativeContext {
    int sum = 0;
    for (final StatsStep s in steps) {
      final int? c = s.context;
      if (c != null) sum += c;
    }
    return sum;
  }
}