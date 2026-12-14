import 'dart:convert';

import 'models.dart';

/// 轨迹行的类型，对应原版 `TrajectoryTable` 的 kind 胶囊。
///
/// 原版取值（`ui-trajectory/src/client/layout.ts` 的 `kindOf`）：
/// system / user / context / compacted / message(=assistant) / tool / subtool。
enum TrajKind { system, user, context, compacted, message, tool, subtool }

/// 一条轨迹行。
///
/// 只保留表格里真正显示的东西：kind 胶囊 + 一行摘要 + 可选的结果预览。
/// 原版行内**不显示** token、耗时序号——那些只在右侧检查器里，
/// 所以这里也不放，避免做出与原文不符的列。
class TrajRow {
  const TrajRow({
    required this.id,
    required this.kind,
    required this.text,
    this.result,
    this.isError = false,
    this.running = false,
    this.turn = 0,
    this.time = 0,
    this.durationMs,
    this.rawArgs,
    this.rawResult,
  });

  /// 稳定键：tool 用 callId，assistant 用 seq，其余用 seq。
  final String id;
  final TrajKind kind;

  /// 摘要文本。原版单行省略，不换行。
  final String text;

  /// 工具结果预览；非工具行为 null。
  final String? result;

  final bool isError;
  final bool running;

  /// 所属轮次（`turn/start` 递增）。原版用来画左侧 `Turn N` 标与 rail。
  final int turn;

  /// 事件时间（epoch ms）。
  ///
  /// 原版时间总览用四种横轴投影（sequence / duration / time / actual），
  /// 其中 `time` 与 `actual` 都要绝对开始时刻，就是它。
  final int time;

  /// 该行自身的耗时（毫秒）；null 表示还在跑（原版显示 `—`）。
  ///
  /// tool 行 = result.time - call.time；assistant 行 = 消息时间 - 步开始时间。
  final int? durationMs;

  /// 工具的原始参数 JSON（未压缩）。检查器「参数」页用它。
  ///
  /// [text] 是压缩后的单行摘要（省略号、只取首个字段），
  /// 展开看全量参数需要原文，所以单独留一份。
  final String? rawArgs;

  /// 工具的原始结果文本。检查器「结果」页用它。
  final String? rawResult;

  /// 时间总览的泳道归属，对应原版 `timeline.ts` 的 laneOf：
  /// 0 = 输入侧（system / user / context）、1 = 模型侧（assistant / compacted）、
  /// 2 = 工具侧（tool / subtool）。
  int get lane {
    switch (kind) {
      case TrajKind.system:
      case TrajKind.user:
      case TrajKind.context:
        return 0;
      case TrajKind.message:
      case TrajKind.compacted:
        return 1;
      case TrajKind.tool:
      case TrajKind.subtool:
        return 2;
    }
  }
}

/// 把会话事件折叠成轨迹行。
///
/// 规则取自原版 `layout.ts`，这里只实现行级所需的部分：
/// - `turn/start` 递增轮次；
/// - `user/message` → user（`source.kind == 'user'`）或 context（其余）；
/// - `developer/message` → context；
/// - `assistant/message` → message，摘要取正文首行，空则「仅工具调用」；
/// - `tool/call` 建行，`tool/result` 按 callId 回填结果与失败态；
/// - `compaction/*` → compacted；
/// - `system/message` → system。
///
/// 未识别的类型直接跳过——原版也是这个策略（未知事件不进账本）。
class TrajectoryFold {
  TrajectoryFold();

  final List<TrajRow> _rows = [];
  final Map<String, int> _callIndex = {};

  /// callId -> 工具调用发生的时刻，用来在 result 到达时算耗时。
  final Map<String, int> _callTime = {};

  /// 当前步的开始时间；assistant 行的耗时以它为起点（原版同样逻辑）。
  int? _stepStart;

  int _turn = 0;

  /// 当前折叠结果（按时间顺序）。
  List<TrajRow> get rows => List.unmodifiable(_rows);

  void reset() {
    _rows.clear();
    _callIndex.clear();
    _callTime.clear();
    _stepStart = null;
    _turn = 0;
  }

  /// 折叠一条事件；返回是否产生了可见变化。
  bool add(SessionEvent e) {
    switch (e.type) {
      case 'turn/start':
        _turn++;
        return false;
      case 'step/start':
        // 步开始：后续 assistant 行的耗时从这里起算。
        _stepStart = e.time;
        return false;
      case 'user/message':
        // 原版 data 就是 message 本体（dsh-session/src/surface.ts:132-134）；
        // 旧内核包了一层 data.message。只认用户说的那条（source.kind=='user'
        // 才是人类输入），其余注入归 context —— 与原版
        // trajectory-message-definitions.ts:160-190 的 user/context 分流一致。
        if (!e.isAppendOrigin) return false;
        final msg = eventMessage(e);
        // source 可能在 message 里（原版）也可能只在 data 根（旧内核，
        // dsh-core-cpp/src/core/endpoints.cc:407-417）；两处都看。
        final src = msg?['source'] ?? e.data['source'];
        final kind = src is Map ? (src['kind'] as String? ?? '') : '';
        final text = messageText(msg);
        if (text.isEmpty) return false;
        _push(TrajRow(
          id: 'u:${e.seq}',
          kind: kind == 'user' ? TrajKind.user : TrajKind.context,
          text: _firstLine(text),
          turn: _turn,
          time: e.time,
        ));
        return true;
      case 'developer/message':
        final text = messageText(eventMessage(e));
        if (text.isEmpty) return false;
        _push(TrajRow(
          id: 'd:${e.seq}',
          kind: TrajKind.context,
          text: _firstLine(text),
          turn: _turn,
          time: e.time,
        ));
        return true;
      case 'system/message':
        final text = messageText(eventMessage(e));
        if (text.isEmpty) return false;
        _push(TrajRow(
          id: 's:${e.seq}',
          kind: TrajKind.system,
          text: _firstLine(text),
          turn: _turn,
          time: e.time,
        ));
        return true;
      case 'assistant/message':
        // 一轮可以有**多条** assistant/message（每个 step 一条，
        // dsh-agent-loop/lib/index.js:954-968）：按 seq 顺序各自成行。
        // content 里的 tool-call 块不是正文（AssistantMarkdown.tsx:134-136
        // 明写由工具行渲染）；轨迹里的工具行只由 tool/call 建立
        // （trajectory-tool-definition.ts:234-246），所以这里只取 text/reasoning。
        if (!e.isAppendOrigin) return false;
        final msg = eventMessage(e);
        // content 真空（没有任何块）的 step 不产生行：原版 deriveEventMessage
        // 对空 content 投影成 null（surface.ts:141-142），空 assistant 事件只
        // 承载 max-tokens 的 usage。
        final content = msg?['content'];
        if (content is! List || content.isEmpty) return false;
        final (rs, tx) = messageParts(msg);
        final hasText = rs.trim().isNotEmpty || tx.trim().isNotEmpty;
        if (!hasText && messageToolCalls(msg).isEmpty) return false;
        // 原版摘要：有正文用正文，否则用思考，两者都空但只有工具调用时写
        // 「仅工具调用」（layout.ts:727-747 的取值顺序 + layout.ts:735-742 的
        // summarizeAssistantActivity 兜底，其实现在 layout.ts:803-818：
        // tools.size > 0 -> t('layout.toolCallOnly')）。
        // 注意这里显示的是**标签**，不是把 tool-call 的 arguments 当正文。
        final body = tx.trim().isNotEmpty ? tx : rs;
        final text = hasText ? _firstLine(body) : '仅工具调用';
        // assistant 行耗时 = 消息时刻 - 步开始时刻（没有 step/start 就为空）。
        final stepStart = _stepStart;
        _push(TrajRow(
          id: 'a:${e.seq}',
          kind: TrajKind.message,
          text: text,
          isError: e.data['interrupted'] == true,
          turn: _turn,
          time: e.time,
          durationMs: stepStart == null ? null : (e.time - stepStart),
        ));
        return true;
      case 'tool/call':
        final callId = e.data['callId'] as String? ?? 'call-${e.seq}';
        final name = e.data['name'] as String? ?? 'tool';
        final args = e.data['arguments'] ?? e.data['input'];
        final argText = _compact(args);
        _callIndex[callId] = _rows.length;
        _callTime[callId] = e.time;
        _push(TrajRow(
          id: 't:$callId',
          kind: TrajKind.tool,
          text: argText.isEmpty ? name : '$name · $argText',
          running: true,
          turn: _turn,
          time: e.time,
          // 检查器「参数」页要全量 JSON，不能只留压缩摘要。
          rawArgs: args is String ? args : jsonEncode(args),
        ));
        return true;
      case 'tool/result':
        final callId = e.data['callId'] as String? ?? '';
        final idx = _callIndex[callId];
        if (idx == null || idx >= _rows.length) return false;
        final old = _rows[idx];
        // 失败态两种形状都读：原版权威判定是 message.isError===true
        // （dsh-session/src/types.ts:383-393、surface.ts:212-218），
        // data.error={name,code} 是附带身份；旧内核只写过顶层 isError。
        final isErr = _toolResultFailed(e.data);
        final preview = _resultPreview(e.data);
        // 耗时 = result 时刻 - call 时刻；原版就是这么算的。
        final started = _callTime[callId];
        final dur = started == null ? null : (e.time - started);
        _rows[idx] = TrajRow(
          id: old.id,
          kind: old.kind,
          text: old.text,
          result: preview,
          isError: isErr,
          running: false,
          turn: old.turn,
          time: old.time,
          durationMs: dur,
          rawArgs: old.rawArgs,
          rawResult: _resultFullText(e.data),
        );
        return true;
      case 'compaction/start':
        _push(TrajRow(
          id: 'c:${e.seq}',
          kind: TrajKind.compacted,
          text: '正在压缩上下文…',
          running: true,
          turn: _turn,
          time: e.time,
        ));
        return true;
      case 'compaction/summary':
        _push(TrajRow(
          id: 'cs:${e.seq}',
          kind: TrajKind.compacted,
          text: '上下文已压缩',
          turn: _turn,
          time: e.time,
        ));
        return true;
      case 'compaction/end':
        return false;
      default:
        return false;
    }
  }

  void _push(TrajRow r) => _rows.add(r);

  /// tool/result 的失败态：原版读 message.isError（权威判定），
  /// 附带 data.error 存在也视为失败（types.ts:383-393：error 只允许
  /// 在 message.isError===true 时出现，surface.ts:212-218 会校验这一对）。
  /// 旧内核只在顶层写过 data.isError（notes/PHONE-DESKTOP-BRIDGE.md 记录的
  /// 演进），也兼容。
  static bool _toolResultFailed(Map<String, dynamic> data) {
    if (data['isError'] == true) return true;
    final message = data['message'];
    if (message is Map && message['isError'] == true) return true;
    return data['error'] != null;
  }

  /// 取首行并压掉多余空白：原版行内是单行省略。
  static String _firstLine(String s) {
    final nl = s.indexOf('\n');
    final line = nl == -1 ? s : s.substring(0, nl);
    return line.trim();
  }

  /// 工具参数压成一行短摘要。原版用 `工具名 · 参数` 的形态。
  /// 取工具结果全文（检查器「结果」页用）。
  ///
  /// 内核在 data.result 里给结构化结果（含 stdout/stderr/text），
  /// 这里按优先级拼成可读文本；没有就退回消息 content。
  static String? _resultFullText(Map<String, dynamic> data) {
    final raw = data['result'];
    if (raw is Map) {
      final buf = StringBuffer();
      for (final key in const ['stdout', 'stderr', 'text']) {
        final v = raw[key];
        if (v is String && v.isNotEmpty) {
          if (buf.isNotEmpty) buf.write('\n');
          buf.write(v);
        }
      }
      if (buf.isNotEmpty) return buf.toString();
    } else if (raw is String && raw.isNotEmpty) {
      return raw;
    }
    final msg = data['message'];
    if (msg is Map) {
      final content = msg['content'];
      if (content is List) {
        final buf = StringBuffer();
        for (final b in content) {
          if (b is Map && b['type'] == 'text') {
            final t = b['text'];
            if (t is String && t.isNotEmpty) buf.write(t);
          }
        }
        if (buf.isNotEmpty) return buf.toString();
      }
    }
    return null;
  }

  static String _compact(Object? args) {
    if (args == null) return '';
    if (args is String) return _firstLine(args);
    if (args is Map) {
      // 常见形态：{path: '...'} / {command: '...'}，原版优先展示这类短字段。
      for (final key in const ['path', 'command', 'pattern', 'query', 'url']) {
        final v = args[key];
        if (v is String && v.trim().isNotEmpty) return _firstLine(v);
      }
      try {
        return _firstLine(jsonEncode(args));
      } catch (_) {
        return '';
      }
    }
    return args.toString();
  }

  /// 结果预览：原版取结果里第一个 text 块，其次 error.code，再次「无输出」。
  static String _resultPreview(Map<String, dynamic> data) {
    final result = data['result'] ?? data['output'];
    if (result is String) {
      final t = _firstLine(result);
      return t.isEmpty ? '无输出' : t;
    }
    if (result is Map) {
      final content = result['content'];
      if (content is List) {
        for (final block in content) {
          if (block is Map && block['text'] is String) {
            final t = _firstLine(block['text'] as String);
            if (t.isNotEmpty) return t;
          }
        }
      }
      final err = result['error'];
      if (err is Map && err['code'] is String) return err['code'] as String;
    }
    return '无输出';
  }
}
