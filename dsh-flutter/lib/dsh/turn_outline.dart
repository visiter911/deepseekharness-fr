/// `turnOutline` 投影的客户端折叠（原版
/// `packages/session/session-turn-outline/src/projection.ts` 的逐条移植）。
///
/// 原版把这份投影注册在 Host 的 `ctx.sessionProjections` 上，客户端经
/// `useProjection('turnOutline')` 读值；轮次导航轨道用它与已载入窗口的条目
/// 合并（`ui-chat/src/client/chat/turn-rail-items.ts:63-89` 的
/// `mergeTurnRailItems`）。
///
/// 本内核不推 projection（`session/follow` 快照不带 `projections` 字段），
/// 所以这里在客户端按**同一套 apply 规则**折一份，字段名与 wire 值一致
/// （`TurnOutlineEntry[]`：`{turn, seq, prompt, response}`），将来内核补上
/// 投影推送时可以直接整体替换（见 [TurnOutlineFolder.valueOfWire]）。
library;

import 'models.dart';

/// 一条投影条目（`src/types.ts:16-25` 的 TurnOutlineEntry）。
class TurnOutlineEntry {
  const TurnOutlineEntry({
    required this.turn,
    required this.seq,
    this.prompt = '',
    this.response = '',
  });

  /// Host 分配的轮号（`turn/start` 的载荷）。
  final int turn;

  /// 该轮 `turn/start` 事件的 seq：按它分页回看能载到整轮。
  final int seq;

  /// 有界首条人类输入预览（单行）。
  final String prompt;

  /// 有界最终回复预览（最多三行）。
  final String response;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'turn': turn,
        'seq': seq,
        'prompt': prompt,
        'response': response,
      };

  @override
  String toString() => 'TurnOutlineEntry(turn: $turn, seq: $seq)';
}

/// 预览预算（`projection.ts:14-17` 的 PROMPT_PREVIEW_LIMIT / RESPONSE_PREVIEW_LIMIT）。
const int kTurnOutlinePromptLimit = 50;
const int kTurnOutlineResponseLimit = 120;

/// 原版 `preview()`（`projection.ts:21-47`）逐行移植：
/// 只取 text 块 → 空格连接 → 折叠空白 → 超过 limit-1 时截断补省略号；
/// 因单块或累计上限提前中断时也补省略号。
String turnOutlinePreview(Iterable<String> parts, int limit) {
  String text = '';
  bool unread = false;
  for (final String part in parts) {
    if (text.length >= limit * 2) {
      unread = true;
      break;
    }
    final bool clipped = part.length > limit * 2;
    final String chunk = clipped ? part.substring(0, limit * 2) : part;
    text = text.isEmpty ? chunk : '$text $chunk';
    if (clipped) {
      unread = true;
      break;
    }
  }
  final String normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.length > limit - 1) {
    return '${normalized.substring(0, limit - 1).trimRight()}…';
  }
  return unread ? '$normalized…' : normalized;
}

/// 一条消息里的 text 块（非 text 块不进预览，原版 `block.type !== 'text'` 即跳过）。
List<String> _textBlocksOf(Map<String, dynamic>? message) {
  final Object? content = message?['content'];
  if (content is! List) return const <String>[];
  final List<String> out = <String>[];
  for (final Object? block in content) {
    if (block is! Map) continue;
    if (block['type'] == 'text' && block['text'] is String) {
      out.add(block['text'] as String);
    }
  }
  return out;
}

/// `turnOutline` 折叠器（原版 `projection.ts:57-120` 的 init / apply / wire.view）。
///
/// 键不感兴趣的事件原样返回同一份状态（原版用引用判等门控推送）；
/// 只有 draft 变化的 apply 保持 `turns` 不变（原版注释：raw-view 的引用
/// 门控因此让变更流在轮内保持安静）。
class TurnOutlineFolder {
  TurnOutlineFolder();

  final List<TurnOutlineEntry> _turns = <TurnOutlineEntry>[];

  /// 本轮最新一条带文本的助手预览；不在轮内时为 ''。
  String _draft = '';

  /// wire 视图（原版 `wire.view = state => state.turns`）。
  List<TurnOutlineEntry> get turns =>
      List<TurnOutlineEntry>.unmodifiable(_turns);

  /// 未提交的回复草稿（原版 `draft`），只用于诊断与测试。
  String get draft => _draft;

  void reset() {
    _turns.clear();
    _draft = '';
  }

  /// 原版 `apply(state, event)`。返回 true 表示状态有变。
  bool apply(SessionEvent event) {
    final Map<String, dynamic> data = event.data;
    switch (event.type) {
      case 'turn/start':
        final Object? turnValue = data['turn'];
        if (turnValue is! num) return false;
        final int turn = turnValue.toInt();
        if (_turns.isNotEmpty && turn <= _turns.last.turn) return false;
        _turns.add(TurnOutlineEntry(turn: turn, seq: event.seq));
        _draft = '';
        return true;
      case 'user/message':
        // 只有最新一轮还在等它首条人类输入；同一轮里后来的（steering）
        // 人类输入不覆盖首条预览。
        final Object? source = data['source'];
        final String kind =
            source is Map ? (source['kind'] as String? ?? '') : '';
        if (kind != 'user') return false;
        if (_turns.isEmpty || _turns.last.prompt.isNotEmpty) return false;
        final String prompt = turnOutlinePreview(
          _textBlocksOf(data),
          kTurnOutlinePromptLimit,
        );
        if (prompt.isEmpty) return false;
        final TurnOutlineEntry last = _turns.last;
        _turns[_turns.length - 1] = TurnOutlineEntry(
          turn: last.turn,
          seq: last.seq,
          prompt: prompt,
          response: last.response,
        );
        return true;
      case 'assistant/message':
        final Object? message = data['message'];
        final String draft = turnOutlinePreview(
          _textBlocksOf(message is Map ? Map<String, dynamic>.from(message) : null),
          kTurnOutlineResponseLimit,
        );
        if (draft.isEmpty || draft == _draft) return false;
        _draft = draft;
        return true;
      case 'turn/end':
        if (_draft.isEmpty) return false;
        final String draft = _draft;
        if (_turns.isEmpty || _turns.last.response == draft) {
          _draft = '';
          return false;
        }
        final TurnOutlineEntry last = _turns.last;
        _turns[_turns.length - 1] = TurnOutlineEntry(
          turn: last.turn,
          seq: last.seq,
          prompt: last.prompt,
          response: draft,
        );
        _draft = '';
        return true;
      default:
        return false;
    }
  }

  /// 从 Host 推来的投影值（`turnOutline` 的 wire 视图）整体替换。
  ///
  /// 形状 `[{turn, seq, prompt, response}]`，严格按 turn 升序；坏条目丢弃
  /// （与原版 `turn-rail-items.ts` 的 `outlineEntry` 结构窄化同一条判据：
  /// `turn`/`seq` 是承重字段，预览坏了降级为 ''）。返回 true 表示有变。
  bool replaceFromWire(Object? wire) {
    final List<TurnOutlineEntry> next = TurnOutlineFolder.parseWire(wire);
    if (_sameAs(next)) return false;
    _turns
      ..clear()
      ..addAll(next);
    _draft = '';
    return true;
  }

  /// 纯解析：wire 值 → 条目表（坏条目丢弃）。
  static List<TurnOutlineEntry> parseWire(Object? wire) {
    if (wire is! List) return const <TurnOutlineEntry>[];
    final List<TurnOutlineEntry> out = <TurnOutlineEntry>[];
    for (final Object? raw in wire) {
      if (raw is! Map) continue;
      final Object? turn = raw['turn'];
      final Object? seq = raw['seq'];
      if (turn is! num || turn % 1 != 0 || turn < 0) continue;
      if (seq is! num || seq % 1 != 0 || seq < 0) continue;
      out.add(TurnOutlineEntry(
        turn: turn.toInt(),
        seq: seq.toInt(),
        prompt: raw['prompt'] is String ? raw['prompt'] as String : '',
        response: raw['response'] is String ? raw['response'] as String : '',
      ));
    }
    out.sort((TurnOutlineEntry a, TurnOutlineEntry b) => a.turn.compareTo(b.turn));
    return out;
  }

  bool _sameAs(List<TurnOutlineEntry> next) {
    if (next.length != _turns.length) return false;
    for (int i = 0; i < next.length; i++) {
      final TurnOutlineEntry a = _turns[i];
      final TurnOutlineEntry b = next[i];
      if (a.turn != b.turn ||
          a.seq != b.seq ||
          a.prompt != b.prompt ||
          a.response != b.response) {
        return false;
      }
    }
    return true;
  }
}