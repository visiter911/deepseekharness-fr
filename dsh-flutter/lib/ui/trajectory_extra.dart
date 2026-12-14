library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import '../dsh/trajectory.dart';

/// 轨迹页的纯逻辑层：文案、时间投影、搜索、折叠、检查器 tab 与格式化。
///
/// 逐条对照原版 `deepseek-ai/dsh-client-ui-trajectory/src/client`：
///   * 文案       <- locales.ts:7-207（zh 字典，键值逐字抄）
///   * 时间投影   <- timeline.ts:75-205
///   * 搜索       <- trajectory-search-index.ts:13-132
///   * 折叠       <- TrajectoryTable.tsx:618-744
///   * 行高度     <- trajectory-virtual-rows.ts:6-10
///   * 格式化     <- trajectory-record.ts:121-149 + TrajectoryTable.tsx:304-319
///   * 检查器 tab <- TrajectoryTable.tsx:993-1028
///   * 状态       <- TrajectoryTable.tsx:746-761
///   * 预览压缩   <- trajectory-preview.ts:5-19
///
/// 为什么单独一个文件：这些口径（毫秒/秒切换、搜索的空格分词 AND、
/// 折叠行 20 与内容行 30）会被多个 widget 共用，散在三处必然走形。

// ---------------------------------------------------------------------------
// 一、文案（原版 locales.ts 的 zh 字典，逐条注明行号）
// ---------------------------------------------------------------------------

/// 轨迹命名空间的中文文案子集。
///
/// 只搬本客户端真正会渲染的条目；没搬的原版条目没有对应数据，见报告「阻塞」。
class TrajText {
  TrajText._();

  // 工具栏（locales.ts:9-24）
  static const toolbarAria = '轨迹工具栏';
  static const toolbarDuration = '时长';
  static const toolbarUseActualDuration = '使用实际时长';
  static const toolbarUseEqualWidth = '使用等宽操作';
  static const toolbarActualTime = '实际时间';
  static const toolbarTurns = '轮次';
  static const toolbarExpandTurns = '展开所有轮次';
  static const toolbarCollapseTurns = '收起所有轮次';
  static const toolbarCalls = '调用';
  static const toolbarExpandCalls = '展开所有调用';
  static const toolbarCollapseCalls = '收起所有调用';
  static const toolbarSubCalls = '子调用';
  static const toolbarExpandSubCalls = '展开所有子调用';
  static const toolbarCollapseSubCalls = '收起所有子调用';
  static const toolbarSearch = '搜索轨迹';
  static const toolbarSearchPlaceholder = '搜索';

  // kind 标签（locales.ts:25-33）：账本用 kind.assistant
  static const kindSystem = '系统';
  static const kindUser = '用户';
  static const kindContext = '上下文';
  static const kindCompacted = '已压缩';
  static const kindAssistant = '助手';
  static const kindTool = '工具';
  static const kindSubtool = '子工具';

  // 时间线泳道（locales.ts:34-39）
  static const columnInput = '输入';
  static const columnModel = '模型';
  static const columnTools = '工具';

  // 轮次（locales.ts:41）
  static const betweenTurns = '轮次之间';

  // 状态（locales.ts:45-47）
  static const statusFailed = '失败';
  static const statusPending = '等待中';
  static const statusCompleted = '已完成';

  // 计时（locales.ts:48-66）
  static const timingNotAvailable = '不可用';
  static const timingNotRecorded = '未记录';
  static const timingStepStartUnavailable = '步骤开始时间不可用';
  static const timingFirstTokenUnavailable = '首 token 时间不可用';
  static const timingDurationTooShort = '时长过短';
  static const timingStarted = '开始时间';
  static const timingTotalDuration = '总时长';
  static const timingTtft = '首 token 延迟';
  static const timingGeneration = '生成';
  static const timingThroughputLabel = '吞吐量';
  static const timingDuration = '时长';
  static const timingSource = '计时来源';
  static const timingSessionTimestamps = '会话时间戳';
  static const timingSessionTimestampsRunning = '会话时间戳（运行中）';

  // 单位（locales.ts:67-70）
  static const unitMilliseconds = '{value} 毫秒';
  static const unitSeconds = '{value} 秒';
  static const unitTokens = '{value} tok';
  static const unitTokensPerSecond = '{value} tok/s';

  // 用量（locales.ts:71-81）
  static const usageNotReported = '未报告用量';
  static const usageTokens = 'Token';
  static const usageReasoning = '推理';
  static const usageContent = '内容';

  // 记录（locales.ts:106-123）
  static const recordToolCallOnly = '（仅工具调用）';
  static const recordNoContent = '无内容';
  static const recordNoPayload = '未捕获参数';
  static const recordNoResult = '未捕获结果';
  static const recordNoOutput = '无输出';
  static const recordSchemaUnavailable = 'Schema 不可用';
  static const recordThinking = '思考';
  static const recordWrapLines = '自动换行';
  static const recordParameters = '参数';

  // 代码页（locales.ts:129）
  static const codeRunning = '执行中…';

  // 检查器 tab（locales.ts:92-105）
  static const tabSummary = '概述';
  static const tabRawOutput = '原始输出';
  static const tabPreview = '预览';
  static const tabRaw = '原始内容';
  static const tabPayload = '参数';
  static const tabResult = '结果';
  static const tabSchema = 'Schema';
  static const tabTiming = '计时';
  static const tabSystemPrompt = '系统提示词';
  static const tabTools = '工具';

  // 检查器其它（locales.ts:159-179）
  static const detailsEvent = '事件详情';
  static const detailsClose = '关闭详情';
  static const detailsStatus = '状态';
  static const detailsError = '错误';
  static const detailsCompacted = '已压缩';
  static const detailsAssistantMessage = '助手消息';

  // 时间线（locales.ts:180-185 / 137-141）
  static const timelineAria = '轨迹时间线';
  static const timelineNoTimingData = '无计时数据';
  static const timelineStarted = '开始于 {time}';
  static const timelineTotal = '总计 {duration}';
  static const timelineTtftDecoding = '首 token {ttft} · 解码 {decoding}';
  static const historyClickToLoadEarlier = '点击加载更早的历史';
  static const historyLoadingEarlier = '正在加载更早的历史…';

  // 布局（locales.ts:186-204）
  static const layoutCompacting = '正在压缩上下文…';
  static const layoutCompactionFailed = '上下文压缩失败';
  static const layoutCompacted = '上下文已压缩';
  static const layoutToolCallOnly = '仅工具调用';
  static const layoutToolsAddedCount = '新增 {count} 个';
  static const layoutToolsRemovedCount = '移除 {count} 个';
  static const layoutToolsChanged = '新增 {added} 个，移除 {removed} 个';
  static const layoutToolUpdateNotice = '工具已更新';

  // 折叠摘要（locales.ts:142-158）
  static const collapsedTurn = '轮次';
  static const collapsedAssistant = '助手';
  static const collapsedTool = '子调用';
  static const collapsedSummaryPattern = '已收起的{kind}概述，{summary}';

  /// unit.milliseconds 插值。
  static String milliseconds(Object value) =>
      unitMilliseconds.replaceFirst('{value}', value.toString());

  /// unit.seconds 插值。
  static String seconds(Object value) =>
      unitSeconds.replaceFirst('{value}', value.toString());

  /// unit.tokens 插值。
  static String tokens(Object value) =>
      unitTokens.replaceFirst('{value}', value.toString());

  /// unit.tokensPerSecond 插值。
  static String tokensPerSecond(Object value) =>
      unitTokensPerSecond.replaceFirst('{value}', value.toString());

  /// turn.label：原版「第 {turn} 轮」（locales.ts:40）。
  static String turnLabel(int turn) => '第 $turn 轮';

  /// timeline.started 插值（locales.ts:184）。
  static String timelineStartedAt(String time) =>
      timelineStarted.replaceFirst('{time}', time);

  /// timeline.total 插值（locales.ts:183）。
  static String timelineTotalOf(String duration) =>
      timelineTotal.replaceFirst('{duration}', duration);

  /// timeline.ttftDecoding 插值（locales.ts:185）。
  static String timelineTtftDecodingOf(String ttft, String decoding) =>
      timelineTtftDecoding
          .replaceFirst('{ttft}', ttft)
          .replaceFirst('{decoding}', decoding);

  /// summary.toolCalls.*：中文单复数同形（locales.ts:155-156）。
  static String toolCallsSummary(int count) =>
      '{count} 个工具调用'.replaceFirst('{count}', count.toString());

  /// summary.steps.*（locales.ts:157-158）。
  static String stepsSummary(int count) =>
      '{count} 个步骤'.replaceFirst('{count}', count.toString());

  /// layout.imageCount / layout.fileAttachments（locales.ts:192-193）。
  static String attachmentsSummary({required int images, required int files}) =>
      <String>[
        if (images > 0) '图片 ×$images',
        if (files > 0) '文件 ×$files',
      ].join(' · ');
}

// ---------------------------------------------------------------------------
// 二、时间线投影（原版 timeline.ts）
// ---------------------------------------------------------------------------

/// 时间线横轴投影。原版 TrajectoryTimelineMode（timeline.ts:9）。
enum TrajTimelineMode {
  /// 按记录序号等宽（timeline.ts:79-118）。
  sequence,

  /// 实际时长 + 压缩空转（deriveTimedTimeline(., true, true)）。
  duration,

  /// 等宽操作 + 保留空转（deriveTimedTimeline(., false, false)）。
  time,

  /// 实际时长 + 保留空转（deriveTimedTimeline(., true, false)）。
  actual,
}

/// 工具栏两个开关 -> 投影模式。
///
/// 原版 TrajectoryView.tsx:351-353：
/// actualDuration ? (actualTime ? actual : duration) : (actualTime ? time : sequence)。
/// 原版 actualTime 开关在工具栏里是 hidden（TrajectoryToolbar.tsx:85），
/// 界面上恒为 false，所以实际只会出现 sequence 或 duration。
TrajTimelineMode trajTimelineModeOf({
  required bool actualDuration,
  required bool actualTime,
}) {
  if (actualDuration) {
    return actualTime ? TrajTimelineMode.actual : TrajTimelineMode.duration;
  }
  return actualTime ? TrajTimelineMode.time : TrajTimelineMode.sequence;
}

/// 轴上的一个区间（原版 TrajectoryTimeRange，timeline.ts:12-15）。
@immutable
class TrajTimeRange {
  const TrajTimeRange({required this.start, required this.end});

  final num start;
  final num end;

  @override
  bool operator ==(Object other) =>
      other is TrajTimeRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'TrajTimeRange($start, $end)';
}

/// 一条记录在横轴上的投影（原版 TrajectoryTimelineSpan，timeline.ts:18-24）。
@immutable
class TrajTimelineSpan {
  const TrajTimelineSpan({
    required this.start,
    required this.end,
    required this.index,
    required this.isError,
    required this.kind,
    required this.label,
    required this.lane,
  });

  final num start;
  final num end;

  /// 记录在账本里的 1 基序号（原版 cell.index）。
  final int index;
  final bool isError;
  final TrajKind kind;
  final String label;
  final int lane;
}

/// 轮次分界（原版 TrajectoryTimelineTurnBoundary，timeline.ts:27-30）。
@immutable
class TrajTimelineBoundary {
  const TrajTimelineBoundary({required this.turn, required this.time});

  final int turn;
  final num time;
}

/// 整条轴（原版 TrajectoryTimelineModel，timeline.ts:33-36）。
@immutable
class TrajTimelineModel {
  const TrajTimelineModel({
    required this.start,
    required this.end,
    required this.spans,
    required this.turnBoundaries,
  });

  final num start;
  final num end;
  final List<TrajTimelineSpan> spans;
  final List<TrajTimelineBoundary> turnBoundaries;
}

/// 泳道归属（原版 laneFor，timeline.ts:51-55）：工具侧 2、模型侧 1、其余 0。
int trajLaneFor(TrajKind kind) {
  switch (kind) {
    case TrajKind.tool:
    case TrajKind.subtool:
      return 2;
    case TrajKind.message:
    case TrajKind.compacted:
      return 1;
    default:
      return 0;
  }
}

/// 原版 turn 允许为 null（轮次之间的独立压缩）。
/// 本数据层用 0 表示「第一个 turn/start 之前」（dsh/trajectory.dart 的 _turn 初值），
/// 所以 <= 0 归一成 null。
int? trajTurnOrNull(int turn) => turn <= 0 ? null : turn;

/// 记录能否进入计时投影：原版 cellRange（timeline.ts:61-67）
/// 需要 startedAt 有限，duration 缺省按 0。
({int start, int end})? trajCellRange(TrajRow row) {
  if (row.time <= 0) return null;
  final duration = row.durationMs == null ? 0 : math.max(0, row.durationMs!);
  return (start: row.time, end: row.time + duration);
}

/// 1 基记录序号表（原版 cell.index 是布局里自增的序号）。
Map<String, int> trajRowIndexMap(List<TrajRow> rows) {
  final out = <String, int>{};
  for (var i = 0; i < rows.length; i++) {
    out[rows[i].id] = i + 1;
  }
  return out;
}

/// 按「轮次 -> 记录」分桶，保持时间顺序。
List<({int? turn, List<TrajRow> rows})> trajTurnBuckets(List<TrajRow> rows) {
  final out = <({int? turn, List<TrajRow> rows})>[];
  for (final row in rows) {
    final turn = trajTurnOrNull(row.turn);
    if (out.isNotEmpty && out.last.turn == turn) {
      out.last.rows.add(row);
      continue;
    }
    out.add((turn: turn, rows: <TrajRow>[row]));
  }
  return out;
}

/// 序号投影（原版 timeline.ts:79-118）：每个可见记录占一格。
TrajTimelineModel? trajSequenceTimeline(List<TrajRow> rows) {
  final indexes = trajRowIndexMap(rows);
  final spans = <TrajTimelineSpan>[];
  final boundaries = <TrajTimelineBoundary>[];
  for (final bucket in trajTurnBuckets(rows)) {
    if (bucket.rows.isEmpty) continue;
    final turn = bucket.turn;
    if (turn != null) {
      boundaries.add(TrajTimelineBoundary(turn: turn, time: spans.length));
    }
    for (final row in bucket.rows) {
      final position = spans.length;
      spans.add(TrajTimelineSpan(
        start: position,
        end: position + 1,
        index: indexes[row.id] ?? position + 1,
        isError: row.isError,
        kind: row.kind,
        label: row.text,
        lane: trajLaneFor(row.kind),
      ));
    }
  }
  if (spans.isEmpty) return null;
  return TrajTimelineModel(
    start: 0,
    end: spans.length,
    spans: spans,
    turnBoundaries: boundaries,
  );
}

/// 计时投影（原版 deriveTimedTimeline，timeline.ts:120-185）。
///
/// actualDuration true = 按真实时长画宽度；false = 等宽（end 等于 start，
/// 调用方按原版 data-equal-duration 画成固定 8px）。
/// compressIdle true = 把两次操作之间的空转从坐标里扣掉。
TrajTimelineModel? trajTimedTimeline(
  List<TrajRow> rows, {
  required bool actualDuration,
  required bool compressIdle,
}) {
  final indexes = trajRowIndexMap(rows);
  final timedTurns =
      <({int? turn, List<({int start, int end, TrajRow row})> spans})>[];
  for (final bucket in trajTurnBuckets(rows)) {
    final raw = <({int start, int end, TrajRow row})>[];
    for (final row in bucket.rows) {
      final range = trajCellRange(row);
      if (range == null) continue;
      raw.add((start: range.start, end: range.end, row: row));
    }
    if (raw.isEmpty) continue;
    timedTurns.add((turn: bucket.turn, spans: raw));
  }
  final rawSpans =
      timedTurns.expand((turn) => turn.spans).toList(growable: false);
  if (rawSpans.isEmpty) return null;

  // 排序后逐段累计已裁掉的空转（timeline.ts:147-157）。
  final removedIdleByKey = <(int, int), int>{};
  var removedIdle = 0;
  int? coveredUntil;
  final sorted = [...rawSpans]..sort((a, b) {
      final byStart = a.start.compareTo(b.start);
      return byStart != 0 ? byStart : a.end.compareTo(b.end);
    });
  for (final span in sorted) {
    if (compressIdle && coveredUntil != null && span.start > coveredUntil) {
      removedIdle += span.start - coveredUntil;
    }
    removedIdleByKey[(span.start, span.end)] = removedIdle;
    coveredUntil =
        coveredUntil == null ? span.end : math.max(coveredUntil, span.end);
  }

  final spans = <TrajTimelineSpan>[];
  final boundaries = <TrajTimelineBoundary>[];
  for (final turn in timedTurns) {
    final projected = <TrajTimelineSpan>[];
    for (final raw in turn.spans) {
      final offset = removedIdleByKey[(raw.start, raw.end)] ?? 0;
      final start = raw.start - offset;
      final endValue = (actualDuration ? raw.end : raw.start) - offset;
      projected.add(TrajTimelineSpan(
        start: start,
        end: endValue,
        index: indexes[raw.row.id] ?? 0,
        isError: raw.row.isError,
        kind: raw.row.kind,
        label: raw.row.text,
        lane: trajLaneFor(raw.row.kind),
      ));
    }
    spans.addAll(projected);
    final turnNumber = turn.turn;
    if (turnNumber != null && projected.isNotEmpty) {
      boundaries.add(TrajTimelineBoundary(
        turn: turnNumber,
        time: projected.map((span) => span.start).reduce(math.min),
      ));
    }
  }
  if (spans.isEmpty) return null;

  return TrajTimelineModel(
    start: spans.map((span) => span.start).reduce(math.min),
    end: spans.map((span) => span.end).reduce(math.max),
    spans: spans,
    turnBoundaries: boundaries,
  );
}

/// 任一投影（原版 deriveTrajectoryTimeline，timeline.ts:75-118）。
TrajTimelineModel? deriveTrajectoryTimeline(
  List<TrajRow> rows, [
  TrajTimelineMode mode = TrajTimelineMode.sequence,
]) {
  if (mode == TrajTimelineMode.sequence) return trajSequenceTimeline(rows);
  return trajTimedTimeline(
    rows,
    actualDuration:
        mode == TrajTimelineMode.duration || mode == TrajTimelineMode.actual,
    compressIdle: mode == TrajTimelineMode.duration,
  );
}

/// 与选区相交的记录序号（原版 trajectoryTimelineFocusIndexes，timeline.ts:194-205）。
Set<int> trajTimelineFocusIndexes(TrajTimelineModel? model, TrajTimeRange range) {
  if (model == null) return const <int>{};
  return <int>{
    for (final span in model.spans)
      if (span.start <= range.end && span.end >= range.start) span.index,
  };
}

// ---------------------------------------------------------------------------
// 三、搜索（原版 trajectory-search-index.ts）
// ---------------------------------------------------------------------------

/// 一条记录参与搜索的文本源。
///
/// 原版 recordSources（trajectory-search-index.ts:39-73）拼
/// turn/group/kind/text/previewMarkdown/inputDetail/outputDetail/thinkingDetail/
/// schemaDetail/result/resultPreviewMarkdown/callId/sourceBlocks/messageSource/
/// promptDetail。本数据层只有 text/result/rawArgs/rawResult，其余字段不存在
/// -> 不拼（不臆造，见报告「阻塞」）。
List<String> trajRecordSources(TrajRow row) {
  final turn = trajTurnOrNull(row.turn);
  return <String>[
    turn == null ? 'between turns' : 'turn $turn',
    row.kind.name,
    row.kind == TrajKind.message ? 'assistant' : '',
    row.text,
    row.result ?? '',
    row.rawArgs ?? '',
    row.rawResult ?? '',
    row.id,
  ];
}

/// 会话视图内的搜索索引
/// （原版 TrajectorySearchIndex，`ui-trajectory/src/client/trajectory-search-index.ts:76-133`；
/// 原引用写 `search-index.ts`，检索关键词：TrajectorySearchIndex / trajectory-search-index）。
///
/// 原版增量 + 3s 节流；这里每次按当前行列表重建（行数有限，成本可忽略）。
class TrajSearchIndex {
  TrajSearchIndex(this.rows);

  final List<TrajRow> rows;

  /// 空格分词的 AND 匹配、大小写不敏感；空查询返回 null
  /// （原版 search，`ui-trajectory/src/client/trajectory-search-index.ts:124-132`）。
  Set<String>? search(String query) {
    final terms = query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((term) => term.isNotEmpty)
        .toList(growable: false);
    if (terms.isEmpty) return null;
    final matches = <String>{};
    for (final row in rows) {
      final text = <String>[trajPreviewText(row.text), ...trajRecordSources(row)]
          .join('\n')
          .toLowerCase();
      if (terms.every(text.contains)) matches.add(row.id);
    }
    return matches;
  }
}

/// 有界的一行预览（原版 trajectoryPreviewText，trajectory-preview.ts:13-19）。
///
/// 原版先把 Markdown 抽成纯文本；本数据层的 text 已是纯文本，所以只做
/// 「压空白 + 截 512 + 补省略号」的后半段。
String trajPreviewText(String text) {
  const sourceCharacters = 2048;
  const outputCharacters = 512;
  final source =
      text.length <= sourceCharacters ? text : text.substring(0, sourceCharacters);
  final compact = source.replaceAll(RegExp(r'\s+'), ' ').trim();
  final preview = compact.length <= outputCharacters
      ? compact
      : compact.substring(0, outputCharacters).trimRight();
  final truncated = source.length < text.length || preview.length < compact.length;
  return truncated ? '$preview…' : preview;
}

// ---------------------------------------------------------------------------
// 四、折叠与行高度（原版 TrajectoryTable.tsx 折叠段 + trajectory-virtual-rows.ts）
// ---------------------------------------------------------------------------

/// 折叠摘要的种类（原版 collapsedSummaryKind，TrajectoryTable.tsx:144-145）。
enum TrajCollapsedKind { turn, assistant, tool }

/// 折叠摘要种类的中文名（原版 COLLAPSED_SUMMARY_LABEL_KEY，
/// TrajectoryTable.tsx:148-152 + locales.ts:148-150）。
String trajCollapsedKindLabel(TrajCollapsedKind kind) {
  switch (kind) {
    case TrajCollapsedKind.turn:
      return TrajText.collapsedTurn;
    case TrajCollapsedKind.assistant:
      return TrajText.collapsedAssistant;
    case TrajCollapsedKind.tool:
      return TrajText.collapsedTool;
  }
}

/// 一行账本（原版 TrajectoryVirtualRow，trajectory-virtual-rows.ts:23-27）。
@immutable
class TrajLedgerRow {
  const TrajLedgerRow({
    required this.row,
    required this.height,
    required this.key,
    this.collapsedSummary,
    this.collapsedSummaryKind,
  });

  final TrajRow row;

  /// 原版 CONTENT_ROW_HEIGHT = 30 / COLLAPSED_SUMMARY_HEIGHT = 20
  /// （trajectory-virtual-rows.ts:6-7）。
  final double height;
  final String key;
  final String? collapsedSummary;
  final TrajCollapsedKind? collapsedSummaryKind;

  bool get isSummary => collapsedSummaryKind != null;

  /// 折叠摘要的无障碍文案（原版 request.collapsedSummary，
  /// TrajectoryTable.tsx:2778-2782）。
  String get summaryAria => TrajText.collapsedSummaryPattern
      .replaceFirst('{kind}', trajCollapsedKindLabel(collapsedSummaryKind!))
      .replaceFirst('{summary}', collapsedSummary ?? '');
}

/// 内容行高（trajectory-virtual-rows.ts:6）。
const double kTrajContentRowHeight = 30;

/// 折叠摘要行高（trajectory-virtual-rows.ts:7）。
const double kTrajCollapsedSummaryHeight = 20;

/// 工具调用摘要文本（原版 summarizeCalls，TrajectoryTable.tsx:690-701）。
String trajSummarizeCalls(List<TrajRow> calls) {
  final names = <String>[];
  for (final call in calls) {
    final separator = call.text.indexOf(' · ');
    final name = separator == -1 ? call.text : call.text.substring(0, separator);
    if (name.isEmpty) continue;
    if (!names.contains(name)) names.add(name);
  }
  final summary = TrajText.toolCallsSummary(calls.length);
  return names.isEmpty ? summary : '$summary · ${names.join(", ")}';
}

/// 轮次折叠摘要（原版 summarizeTurn，TrajectoryTable.tsx:618-637）。
///
/// 原版由「不同 step 组数 + 工具调用数」拼成。本数据层没有 step / 分组信息
/// （TrajRow 只有 turn），算不出步骤数；按铁律不编造，返回 null，
/// 调用方据此不画轮次摘要行（见报告「阻塞」）。
String? trajSummarizeTurn(List<TrajRow> records) => null;

/// 一轮是否可折叠：内容行（非 system）多于 1 条
/// （原版 collapsibleTurnIds，TrajectoryView.tsx:433-446）。
bool trajTurnCollapsible(List<TrajRow> rows, int? turn) {
  if (turn == null) return false;
  var count = 0;
  for (final row in rows) {
    if (trajTurnOrNull(row.turn) != turn) continue;
    if (row.kind == TrajKind.system) continue;
    count += 1;
  }
  return count > 1;
}

/// 轮次折叠：每轮只留首条内容行（原版 collapseTurnRecords，
/// TrajectoryTable.tsx:639-672）。
///
/// 原版还会追加一条 20 高的摘要行；摘要需要步骤数（见 trajSummarizeTurn），
/// 拿不到就不追加，「保留首行」这一行为不变。
List<TrajLedgerRow> trajCollapseTurns(
  List<TrajRow> rows,
  Set<int> collapsedTurns,
) {
  final out = <TrajLedgerRow>[];
  final seenTurn = <int>{};
  for (final row in rows) {
    final turn = trajTurnOrNull(row.turn);
    if (turn != null && collapsedTurns.contains(turn)) {
      if (row.kind == TrajKind.system) {
        out.add(contentRow(row));
        continue;
      }
      if (!seenTurn.add(turn)) continue;
    }
    out.add(contentRow(row));
  }
  return out;
}

/// 调用折叠（原版 collapseCallRecords，TrajectoryTable.tsx:703-744）。
///
/// kind = assistant 时折叠 message 之后的全部 tool/subtool；
/// kind = tool 时折叠 tool 之后的 subtool。
List<TrajLedgerRow> trajCollapseCalls(
  List<TrajLedgerRow> rows,
  Set<String> collapsedIds,
  TrajCollapsedKind kind,
) {
  final out = <TrajLedgerRow>[];
  var i = 0;
  while (i < rows.length) {
    final current = rows[i];
    out.add(current);
    i += 1;
    final wanted =
        kind == TrajCollapsedKind.assistant ? TrajKind.message : TrajKind.tool;
    if (current.isSummary ||
        current.row.kind != wanted ||
        !collapsedIds.contains(current.row.id)) {
      continue;
    }
    final calls = <TrajRow>[];
    while (i < rows.length) {
      final candidate = rows[i];
      if (candidate.isSummary) break;
      final isCall = candidate.row.kind == TrajKind.tool ||
          candidate.row.kind == TrajKind.subtool;
      if (!isCall) break;
      if (kind == TrajCollapsedKind.tool &&
          candidate.row.kind != TrajKind.subtool) {
        break;
      }
      calls.add(candidate.row);
      i += 1;
    }
    if (calls.isEmpty) continue;
    out.add(TrajLedgerRow(
      row: current.row,
      height: kTrajCollapsedSummaryHeight,
      key: '${current.key}\u0000summary\u0000${kind.name}',
      collapsedSummary: trajSummarizeCalls(calls),
      collapsedSummaryKind: kind,
    ));
  }
  return out;
}

/// 可折叠的 assistant 行 id：message 之后紧跟 tool/subtool
/// （原版 collapsibleAssistantIds，TrajectoryView.tsx:449-463）。
Set<String> trajCollapsibleAssistantIds(List<TrajRow> rows) {
  final ids = <String>{};
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    if (row.kind != TrajKind.message) continue;
    final next = i + 1 < rows.length ? rows[i + 1] : null;
    if (next != null &&
        (next.kind == TrajKind.tool || next.kind == TrajKind.subtool)) {
      ids.add(row.id);
    }
  }
  return ids;
}

/// 可折叠的 tool 行 id：tool 之后紧跟 subtool
/// （原版 collapsibleToolIds，TrajectoryView.tsx:466-471）。
Set<String> trajCollapsibleToolIds(List<TrajRow> rows) {
  final ids = <String>{};
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    if (row.kind != TrajKind.tool) continue;
    final next = i + 1 < rows.length ? rows[i + 1] : null;
    if (next != null && next.kind == TrajKind.subtool) ids.add(row.id);
  }
  return ids;
}

/// 可折叠的轮次 id（原版 collapsibleTurnIds，TrajectoryView.tsx:433-446）。
Set<int> trajCollapsibleTurnIds(List<TrajRow> rows) {
  final turns = <int>{};
  for (final row in rows) {
    final turn = trajTurnOrNull(row.turn);
    if (turn != null) turns.add(turn);
  }
  return turns.where((turn) => trajTurnCollapsible(rows, turn)).toSet();
}

/// 整条账本投影：搜索优先，其次三种折叠（原版 records，
/// TrajectoryTable.tsx:2198-2209）。
List<TrajLedgerRow> trajProjectRows(
  List<TrajRow> rows, {
  Set<String>? searchMatches,
  Set<int> collapsedTurns = const <int>{},
  Set<String> collapsedAssistants = const <String>{},
  Set<String> collapsedTools = const <String>{},
}) {
  if (searchMatches != null) {
    // 原版 filterRecords 只保留命中的行，并把 groupStart / turnStart 抹平
    // （TrajectoryTable.tsx:531-554）。本实现没有 group 概念，
    // 「抹平 turn 首行标记」由渲染侧按过滤后的首行判定。
    return <TrajLedgerRow>[
      for (final row in rows)
        if (searchMatches.contains(row.id)) contentRow(row),
    ];
  }
  var projected = trajCollapseTurns(rows, collapsedTurns);
  if (collapsedAssistants.isNotEmpty) {
    projected = trajCollapseCalls(
        projected, collapsedAssistants, TrajCollapsedKind.assistant);
  }
  if (collapsedTools.isNotEmpty) {
    projected =
        trajCollapseCalls(projected, collapsedTools, TrajCollapsedKind.tool);
  }
  return projected;
}

TrajLedgerRow contentRow(TrajRow row) => TrajLedgerRow(
      row: row,
      height: kTrajContentRowHeight,
      key: row.id,
    );

// ---------------------------------------------------------------------------
// 五、状态与格式化
// ---------------------------------------------------------------------------

/// 记录状态（原版 RecordState + stateOf，TrajectoryTable.tsx:192/746-755）。
enum TrajRecordState { complete, running, error }

TrajRecordState trajStateOf(TrajRow row) {
  if (row.isError) return TrajRecordState.error;
  if (row.running) return TrajRecordState.running;
  return TrajRecordState.complete;
}

/// 状态文案（原版 statusLabel，TrajectoryTable.tsx:757-761）。
String trajStatusLabel(TrajRecordState state) {
  switch (state) {
    case TrajRecordState.error:
      return TrajText.statusFailed;
    case TrajRecordState.running:
      return TrajText.statusPending;
    case TrajRecordState.complete:
      return TrajText.statusCompleted;
  }
}

/// 千分位（原版 formatDurationMillis，trajectory-record.ts:127-136）。
///
/// null -> 破折号；否则整数毫秒 + 千分位逗号 + 「毫秒」。
String trajFormatDurationMillis(int? milliseconds) {
  if (milliseconds == null) return '—';
  final digits = milliseconds.round().toString();
  final buffer = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return TrajText.milliseconds(buffer.toString());
}

/// 秒 -> 毫秒标签（原版 formatElapsedSeconds，trajectory-record.ts:144-149）。
String trajFormatElapsedSeconds(num? seconds) =>
    trajFormatDurationMillis(seconds == null ? null : (seconds * 1000).round());

/// 检查器里的短时长口径（原版 formatDurationMs，TrajectoryTable.tsx:304-309）：
/// < 1s 用整数毫秒；否则 <10s 两位小数、>=10s 一位小数。
String trajFormatDurationMs(num milliseconds) {
  if (milliseconds < 1000) {
    return TrajText.milliseconds(milliseconds.round());
  }
  final digits = milliseconds < 10000 ? 2 : 1;
  return TrajText.seconds((milliseconds / 1000).toStringAsFixed(digits));
}

/// 本地时间戳（原版 formatStartedAt，TrajectoryTable.tsx:311-319）：
/// YYYY-MM-DD HH:mm:ss.SSS；无值 -> 「不可用」。
String trajFormatStartedAt(int? timestamp) {
  if (timestamp == null || timestamp <= 0) return TrajText.timingNotAvailable;
  final date = DateTime.fromMillisecondsSinceEpoch(timestamp);
  String pad2(int value) => value.toString().padLeft(2, '0');
  String pad3(int value) => value.toString().padLeft(3, '0');
  final day = '${date.year}-${pad2(date.month)}-${pad2(date.day)}';
  final time =
      '${pad2(date.hour)}:${pad2(date.minute)}:${pad2(date.second)}.${pad3(date.millisecond)}';
  return '$day $time';
}

/// 时间戳切换按钮的两种形态（原版 StartedAtValue，TrajectoryTable.tsx:330-348）：
/// 本地时间 / Unix 秒（3 位小数）。
String trajFormatStartedAtUnix(int? timestamp) =>
    timestamp == null || timestamp <= 0
        ? TrajText.timingNotAvailable
        : (timestamp / 1000).toStringAsFixed(3);

// ---------------------------------------------------------------------------
// 六、账本文字与检查器 tab
// ---------------------------------------------------------------------------

/// 账本 kind 标签（原版 KIND_LABEL_KEY，TrajectoryTable.tsx:55-63）：
/// message -> kind.assistant（助手），subtool -> kind.subtool（子工具）。
String trajKindLabel(TrajKind kind) {
  switch (kind) {
    case TrajKind.system:
      return TrajText.kindSystem;
    case TrajKind.user:
      return TrajText.kindUser;
    case TrajKind.context:
      return TrajText.kindContext;
    case TrajKind.compacted:
      return TrajText.kindCompacted;
    case TrajKind.message:
      return TrajText.kindAssistant;
    case TrajKind.tool:
      return TrajText.kindTool;
    case TrajKind.subtool:
      return TrajText.kindSubtool;
  }
}

/// 是否「仅工具调用」的 message 行（原版 isToolCallOnly，
/// TrajectoryTable.tsx:1069-1074）。
bool trajIsToolCallOnly(TrajRow row) =>
    row.kind == TrajKind.message && row.text == TrajText.layoutToolCallOnly;

/// 工具行「名字 · 参数」的拆分（原版 toolCallTextParts，
/// TrajectoryTable.tsx:1054-1067）。
({String name, String? args}) trajToolCallTextParts(String text) {
  final separator = text.indexOf(' · ');
  if (separator == -1) return (name: text, args: null);
  return (name: text.substring(0, separator), args: text.substring(separator + 3));
}

/// 账本行正文（原版 recordDisplayText，TrajectoryTable.tsx:1030-1046）。
String trajRecordDisplayText(TrajRow row) {
  if (trajIsToolCallOnly(row)) return '';
  return row.text;
}

/// 账本行列表文案（原版 RecordPresentation.listDisplayText，
/// TrajectoryTable.tsx:1106-1110）：仅工具调用 -> 「（仅工具调用）」；
/// 工具行 -> 「名字 参数」；空文本 -> 「—」。
String trajListDisplayText(TrajRow row) {
  if (trajIsToolCallOnly(row)) return TrajText.recordToolCallOnly;
  final display = trajRecordDisplayText(row);
  final isTool = row.kind == TrajKind.tool || row.kind == TrajKind.subtool;
  if (!isTool) return display.isEmpty ? '—' : display;
  final parts = trajToolCallTextParts(display);
  final pieces = <String>[
    if (parts.name.isNotEmpty) parts.name,
    if (parts.args != null && parts.args!.isNotEmpty) parts.args!,
  ];
  return pieces.isEmpty ? '—' : pieces.join(' ');
}

/// 检查器 tab（原版 DetailTabItem，TrajectoryTable.tsx:194-197）。
@immutable
class TrajDetailTab {
  const TrajDetailTab(this.id, this.label);

  final String id;
  final String label;
}

/// tab id 常量（原版 DetailTab，TrajectoryTable.tsx:178-191）。
class TrajDetailTabId {
  TrajDetailTabId._();
  static const systemPrompt = 'system-prompt';
  static const tools = 'tools';
  static const overview = 'overview';
  static const rendered = 'rendered';
  static const raw = 'raw';
  static const source = 'source';
  static const input = 'input';
  static const output = 'output';
  static const schema = 'schema';
  static const timing = 'timing';
}

/// 按记录种类取 tab 集合（原版 detailTabs，TrajectoryTable.tsx:993-1028）。
///
/// 原版可用性判据：inputDetail -> 参数页、outputDetail -> 结果页、
/// messageSource -> 来源页、promptDetail/systemPromptDetail -> 系统提示词页。
/// 本数据层对应 rawArgs / rawResult；没有 messageSource 与 prompt 快照，
/// 所以不画来源页/工具页（不臆造，见报告「阻塞」）。
List<TrajDetailTab> trajDetailTabs(TrajRow row) {
  if (row.kind == TrajKind.system) {
    // 原版在没有 promptDetail 时只留「系统提示词」一页
    // （TrajectoryTable.tsx:994-997）。
    return const [
      TrajDetailTab(TrajDetailTabId.systemPrompt, TrajText.tabSystemPrompt),
    ];
  }
  if (row.kind == TrajKind.compacted) {
    return const [
      TrajDetailTab(TrajDetailTabId.overview, TrajText.tabSummary),
      TrajDetailTab(TrajDetailTabId.raw, TrajText.tabRawOutput),
    ];
  }
  if (row.kind == TrajKind.user ||
      row.kind == TrajKind.context ||
      row.kind == TrajKind.message) {
    return const [
      TrajDetailTab(TrajDetailTabId.overview, TrajText.tabSummary),
      TrajDetailTab(TrajDetailTabId.rendered, TrajText.tabPreview),
      TrajDetailTab(TrajDetailTabId.raw, TrajText.tabRaw),
    ];
  }
  return <TrajDetailTab>[
    const TrajDetailTab(TrajDetailTabId.overview, TrajText.tabSummary),
    if (row.rawArgs != null)
      const TrajDetailTab(TrajDetailTabId.input, TrajText.tabPayload),
    if (row.rawResult != null)
      const TrajDetailTab(TrajDetailTabId.output, TrajText.tabResult),
    const TrajDetailTab(TrajDetailTabId.schema, TrajText.tabSchema),
    const TrajDetailTab(TrajDetailTabId.timing, TrajText.tabTiming),
  ];
}

// ---------------------------------------------------------------------------
// 七、颜色（原版 CSS 色值；DshPalette 没有对应别名的写常量并注明出处）
// ---------------------------------------------------------------------------

/// 时间线与 kind 胶囊用到、DshPalette 里没有对应别名的颜色。
class TrajColors {
  TrajColors._();

  /// --dsw-alias-brand-primary-new-colorprimary-new-color
  /// （design-platform.css:202 亮 rgb(65,118,230)、:354 暗 deepseek-450
  /// = rgb(86,134,254)）。
  ///
  /// 注意它不等于 state-business-primary（暗色下 business 是 deepseek-400
  /// rgb(122,170,255)）。
  static Color brandPrimary(DshPalette pal) =>
      pal.dark ? const Color(0xFF5686FE) : const Color(0xFF4176E6);

  /// --dsw-alias-trajectory-accent（design-platform.css:305/459）= blue-500
  /// = rgb(59,130,246)。
  static const Color trajectoryAccent = Color(0xFF3B82F6);

  /// --dsw-alias-state-error-secondary（design-platform.css:289）= red-400
  /// = rgb(242,90,90)。
  static const Color errorSecondary = Color(0xFFF25A5A);

  /// --dsw-alias-state-error-primary（:288 red-600 rgb(236,19,19)
  /// / :440 red-400 rgb(242,90,90)）。
  static Color errorPrimary(DshPalette pal) =>
      pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

  /// --dsw-alias-state-success-primary（:291）= green-500 = rgb(34,197,94)。
  static const Color successPrimary = Color(0xFF22C55E);

  /// --dsw-alias-state-success-tertiary（:293 green-100 rgb(230,250,237)
  /// / :445 green-900 rgb(35,60,44)）。
  static Color successTertiary(DshPalette pal) =>
      pal.dark ? const Color(0xFF233C2C) : const Color(0xFFE6FAED);

  /// --dsw-alias-state-warn-label（:294）= amber-600 = rgb(221,134,41)。
  static const Color warnLabel = Color(0xFFDD8629);

  /// --dsw-alias-state-warn-tertiary（:297 amber-100 rgb(254,245,231)
  /// / :449 amber-900 rgb(39,36,31)）。
  static Color warnTertiary(DshPalette pal) =>
      pal.dark ? const Color(0xFF27241F) : const Color(0xFFFEF5E7);

  /// --dsw-alias-bg-module-platform（:189 nb-60 rgb(245,246,247)
  /// / :341 nb-800 rgb(53,54,56)）。
  static Color modulePlatform(DshPalette pal) =>
      pal.dark ? const Color(0xFF353638) : const Color(0xFFF5F6F7);

  /// --dsw-alias-button-ghost-active-fill（:210 nb-100 rgb(235,238,242)
  /// / :362 nb-750 rgb(67,69,74)）。
  static Color ghostActiveFill(DshPalette pal) =>
      pal.dark ? const Color(0xFF43454A) : const Color(0xFFEBEEF2);

  /// --dsw-alias-markdown-citation（:265 nb-100 / :417 nb-800）。
  static Color markdownCitation(DshPalette pal) =>
      pal.dark ? const Color(0xFF353638) : const Color(0xFFEBEEF2);

  /// --dsw-alias-border-l2-darkmode-thin（:196 rgba(0,0,0,0.1)
  /// / :348 rgba(255,255,255,0.06)）。
  static Color borderThin(DshPalette pal) =>
      pal.dark ? const Color(0x0FFFFFFF) : const Color(0x1A000000);

  /// --dsw-alias-markdown-code-block（:267 nb-50 / :419 nb-900）。
  static Color codeBlock(DshPalette pal) =>
      pal.dark ? const Color(0xFF1B1B1C) : const Color(0xFFF9FAFB);

  /// color-mix(in srgb, a weight, b)：CSS 里 a 占 weightA、b 占其余。
  static Color mix(Color a, Color b, double weightA) =>
      Color.lerp(b, a, weightA.clamp(0.0, 1.0))!;

  /// 时间线 span 底色，按原版 TrajectoryTimeline.module.css:174-220 的
  /// data-timeline-span 分支：user 是 business-primary、context 是 success 68%
  /// 混 label-secondary、message 是 brand 60% 混 error-secondary、tool 是
  /// warn-label、system/compacted 落到默认 label-secondary + 0.78 不透明度。
  static Color spanColor(TrajKind kind, DshPalette pal) {
    switch (kind) {
      case TrajKind.user:
        return pal.businessPrimary;
      case TrajKind.context:
        return mix(successPrimary, pal.labelSecondary, 0.68);
      case TrajKind.message:
        return mix(brandPrimary(pal), errorSecondary, 0.60);
      case TrajKind.tool:
      case TrajKind.subtool:
        return warnLabel;
      case TrajKind.system:
      case TrajKind.compacted:
        return pal.labelSecondary;
    }
  }

  /// assistant span 的首 token 段颜色
  /// （TrajectoryTimeline.module.css:192-196：decoding 54% 混 bg-layer-2）。
  static Color assistantTtftColor(DshPalette pal) =>
      mix(spanColor(TrajKind.message, pal), pal.bgLayer2, 0.54);

  /// kind 胶囊前景色（TrajectoryTable.module.css:613-739）。
  static Color chipForeground(TrajKind kind, DshPalette pal) {
    switch (kind) {
      case TrajKind.user:
        return pal.businessPrimary;
      case TrajKind.system:
      case TrajKind.compacted:
        return pal.labelSecondary;
      case TrajKind.context:
        return mix(successPrimary, pal.labelSecondary, 0.68);
      case TrajKind.message:
        return mix(brandPrimary(pal), errorSecondary, 0.60);
      case TrajKind.tool:
        return warnLabel;
      case TrajKind.subtool:
        return mix(warnLabel, pal.labelTertiary, 0.62);
    }
  }

  /// kind 胶囊底色（同上分支配色）。
  static Color chipBackground(TrajKind kind, DshPalette pal) {
    switch (kind) {
      case TrajKind.user:
        return pal.businessTertiary;
      case TrajKind.system:
      case TrajKind.compacted:
        return modulePlatform(pal);
      case TrajKind.context:
        return successTertiary(pal);
      case TrajKind.message:
        return mix(
          mix(brandPrimary(pal), errorSecondary, 0.55),
          pal.bgBase,
          0.15,
        );
      case TrajKind.tool:
        return warnTertiary(pal);
      case TrajKind.subtool:
        return mix(warnTertiary(pal), pal.bgBase, 0.58);
    }
  }
}
