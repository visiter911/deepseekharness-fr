/// 压缩卡片：自动压缩标记（原版 `CompactionItem`）与手动 `/compact` 命令卡
/// （原版 `CompactionCommandCard`，非结构化结果落在 `GenericCommandCard` 上）。
///
/// 逐项照抄的原版依据：
///  * `dsh-client-ui-chat/src/client/chat/CompactionItem.tsx:1-76` —— 标记行：
///    「图标位 + 标题 + 2×2 圆点 + 单行摘要」，摘要可展开成 Markdown 正文；
///  * `.../chat/CompactionCommandCard.tsx:1-26` —— 手动卡三支：
///    ① 有结构化 checkpoint → 标记（标题 `compact`、fallbackSummary 取结算文案）；
///    ② 已结算但无 checkpoint → 通用命令卡（失败文案 / 完成文案）；
///    ③ 未结算 → 通用命令卡 + runningSummary「正在压缩…」；
///  * `.../chat/GenericCommandCard.tsx:1-75` —— 通用命令行：14px 图标、
///    标题 + 圆点 + 摘要、多行才可展开、展开体是等宽 pre；
///  * 尺寸/颜色：`MessageItem.module.css:31-190`（`.compaction*`）、
///    `GenericCommandCard.module.css:1-49`、`ui-primitives/src/DisclosureRow.module.css:9-115`；
///  * 文案：`src/client/locale.ts:155-160`（compaction 前缀）与 `:206-211`（command/row 前缀），
///    中文逐字照；
///  * 数据形状：`dsh-client-ui-conversation/src/client/contract/records.ts:194-256`
///    （`CompactionSummaryNode` / `CommandNode`），字段名一个不改；
///  * 折叠规则：`conversation-nodes/compaction.ts:21-57`（自动）、
///    `conversation-nodes/command.ts:101-156,204-215`（手动）。
///
/// 原版「没有数据就不画」的两处分支照抄：
///  * 自动卡：`compactionDefinition.buildViewNode` 在 `state.checkpoint === undefined`
///    时返回 null（compaction.ts:51-56）—— 没落 checkpoint 就没有节点；
///  * 手动卡：`commandDefinition.buildViewNode` 在既无 command 又无 checkpoint 时返回 null
///    （command.ts:204-206）。
/// 对应到本文件：`foldCompactionCards` 返回空列表，`CompactionCardView(data: null)`
/// 直接 `SizedBox.shrink()`。
library;

import 'dart:async';

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';

// ---------------------------------------------------------------- 文案（zh）

/// `message.compaction`（locale.ts:155）：自动标记的默认标题。
const String kCompactionTitle = '上下文已压缩';

/// `message.compaction.running`（locale.ts:156）。
const String kCompactionRunning = '正在压缩…';

/// `message.compaction.expand`（locale.ts:158）。
const String kCompactionExpand = '点击查看压缩摘要';

/// `message.compaction.unavailable`（locale.ts:159）。
const String kCompactionUnavailable = '压缩摘要不可用';

/// `message.compaction.commandTitle`（locale.ts:160）：手动卡的标题。
const String kCompactionCommandTitle = 'compact';

/// `command.title`（locale.ts:209）。
const String kCommandTitle = '指令';

/// `command.running`（locale.ts:206）。
const String kCommandRunning = '执行中…';

/// `command.failed`（locale.ts:207）。
const String kCommandFailed = '指令失败';

/// `command.done`（locale.ts:208）。
const String kCommandDone = '已完成';

/// `row.running` / `row.failed`（locale.ts:210-211）：读屏用的隐藏文案。
const String kRowRunning = '运行中';
const String kRowFailed = '失败';

/// `message.compaction.completed`（locale.ts:157）的模板，逐字照：
/// `已压缩 {items} 条历史记录（约 {tokens} tokens）`。
String compactionCompleted({required int items, required int tokens}) =>
    '已压缩 $items 条历史记录（约 $tokens tokens）';

// ------------------------------------------------------------ 数据模型（原版字段）

/// 一次已落盘的压缩，逐字段照 `CompactionSummaryNode`（records.ts:194-209）。
///
/// 字段含义与原版注释一致：
///  * [seq] 落 checkpoint 的那条替换 `user/message` 的 seq（标记的位置）；
///  * [summary] 摘要正文；**为 null 时标记不可展开**（窗口截断把
///    `compaction/summary` 甩在了窗口外）；
///  * [summaryEventSeq] 已加载的 `compaction/summary` 事件 seq，窗口外为 null；
///  * [shadowedItemCount] 被替换的表面条数；摘要事件不可用或形状非法时为 null；
///  * [shadowedTokenCount] 被替换内容的估价 tokens；同上为 null。
@immutable
class CompactionSummary {
  const CompactionSummary({
    required this.seq,
    required this.time,
    this.summary,
    this.summaryEventSeq,
    this.shadowedItemCount,
    this.shadowedTokenCount,
  });

  final int seq;
  final int time;
  final String? summary;
  final int? summaryEventSeq;
  final int? shadowedItemCount;
  final int? shadowedTokenCount;

  /// 原版 `expandable = node.summary !== null`（CompactionItem.tsx:39）。
  bool get expandable => summary != null;

  /// 原版 `node.shadowedItemCount !== null && node.shadowedTokenCount !== null`
  /// （CompactionItem.tsx:41）。
  bool get hasCounts => shadowedItemCount != null && shadowedTokenCount != null;

  /// 标记右侧那一行摘要，逐支照 CompactionItem.tsx:41-47：
  /// 有计数 → `message.compaction.completed`；否则用结算文案 [fallbackSummary]；
  /// 再否则按可否展开给「点击查看压缩摘要」/「压缩摘要不可用」。
  String summaryLabel({String? fallbackSummary}) {
    if (hasCounts) {
      return compactionCompleted(
        items: shadowedItemCount!,
        tokens: shadowedTokenCount!,
      );
    }
    final fallback = fallbackSummary;
    if (fallback != null && fallback.trim().isNotEmpty) return fallback;
    return expandable ? kCompactionExpand : kCompactionUnavailable;
  }
}

/// 一条命令的结算结果，照 `CommandNode.outcome`（records.ts:250-255）。
@immutable
class CompactionCommandOutcome {
  const CompactionCommandOutcome({
    required this.kind,
    this.text,
    this.sourceEventSeq,
  });

  /// 原版只有 `'success'` / `'error'` 两种（records.ts:251）。
  final String kind;
  final String? text;

  /// 更早的权威域事件：客户端据此算更丰富的展示（本例即压缩 checkpoint）。
  final int? sourceEventSeq;

  bool get isError => kind == 'error';
}

/// 一条斜杠命令的生命周期，逐字段照 `CommandNode`（records.ts:234-256）。
///
/// 本内核**不发** `command/run` / `command/done`（证据：在 `dsh-core-cpp/src`
/// 下 grep 0 命中），所以真实日志里 [name] / [outcome] 通常由调用方从
/// `commands/execute` 的返回体（`{handled, message, sourceEventSeq}`）补进来 ——
/// 字段名与语义仍取原版，见报告「阻塞 / 接线需求」。
@immutable
class CompactionCommand {
  const CompactionCommand({
    required this.seq,
    required this.time,
    required this.commandId,
    this.name,
    this.args,
    this.outcome,
  });

  final int seq;
  final int time;
  final String commandId;

  /// 命令名；run 落在窗口外时为 null（此时标题回落到 `command.title`）。
  final String? name;

  /// 命令名之后的原样输入；无参数或 run 在窗口外时为 null。
  final String? args;

  /// null = 仍在执行（原版 `outcome === null` → running）。
  final CompactionCommandOutcome? outcome;

  CompactionCommand withOutcome(CompactionCommandOutcome outcome) =>
      CompactionCommand(
        seq: seq,
        time: time,
        commandId: commandId,
        name: name,
        args: args,
        outcome: outcome,
      );

  /// 原版 `command/run` 的折叠：`{kind:'command', seq, time, commandId, name,
  /// args: data.args ?? null, outcome: null}`（command.ts:36-48）。
  factory CompactionCommand.fromRun(SessionEvent event) {
    final Map<String, dynamic> data = event.data;
    return CompactionCommand(
      seq: event.seq,
      time: event.time,
      commandId: '${data['commandId']}',
      name: data['name'] as String?,
      args: data['args'] as String?,
      outcome: null,
    );
  }
}

/// 一个渲染单元的输入：要么是自动压缩标记，要么是手动 `/compact` 卡。
///
/// 对应原版两个 Chat 节点 kind：`compaction`（CompactionSummaryNode）与
/// `manual-compaction`（`ManualCompactionChatData{command, compaction}`，
/// 见 chat-nodes.ts:58-62）。
@immutable
class CompactionCardData {
  /// 自动压缩：只有标记，没有命令（CompactionNodeView，MessageItem.tsx:378-380）。
  const CompactionCardData.auto(this.compaction) : command = null;

  /// 手动压缩：命令 + 可空的结构化 checkpoint（ManualCompactionNodeView）。
  const CompactionCardData.manual({
    required this.command,
    this.compaction,
  });

  final CompactionCommand? command;
  final CompactionSummary? compaction;

  /// 节点锚点 seq（原版 Chat 快照按锚点排序；chat-snapshot-builder 用
  /// `compaction?.seq ?? command.seq`，command.ts:214）。
  int get anchorSeq => compaction?.seq ?? command?.seq ?? -1;
}

// ---------------------------------------------------------------- 折叠（事件 → 卡片）

/// 把一段日志折成压缩卡片列表，逐支照
/// `conversation-nodes/compaction.ts:21-57` 与 `conversation-nodes/command.ts:101-215`。
///
/// 关键判定（一条都不能松）：
///  * `compaction/start|summary|end` 的 `data.compactionId` 必须是非空字符串，
///    否则该事件**不产生节点**（compaction.ts:43-44）；
///  * checkpoint 是「替换型 `user/message`」且 `data.source.kind ===
///    'compact-checkpoint'`（command.ts:78-93 的 `compactSource`）；
///  * 没有 checkpoint 的压缩组一律不产卡片（compaction.ts:51-56 /
///    command.ts:206 —— 原版 `buildViewNode` 返回 null）；
///  * 手动卡的 `sourceCommandId` 来自 checkpoint 的 `source.sourceCommandId`；
///    没有它的是自动压缩。
///
/// [commandOutcomes] 用来补本内核缺失的命令结算（键是 commandId，本内核 `/compact`
/// 固定是 `command-compact`，见 `dsh-core-cpp/src/core/commands.cc:133`）。
/// 原版该字段来自 `command/done` 的 `data.text`（command.ts:50-71）；
/// 本内核由 `commands/execute` 的 `message` + `sourceEventSeq` 提供，语义同源。
List<CompactionCardData> foldCompactionCards(
  List<SessionEvent> events, {
  Map<String, CompactionCommandOutcome> commandOutcomes =
      const <String, CompactionCommandOutcome>{},
}) {
  final Map<String, _CompactionGroup> groups = <String, _CompactionGroup>{};
  final Map<String, CompactionCommand> commands = <String, CompactionCommand>{};

  for (final SessionEvent event in events) {
    final Map<String, dynamic> data = event.data;
    switch (event.type) {
      case 'command/run':
        if (data['commandId'] == null) break;
        final CompactionCommand command = CompactionCommand.fromRun(event);
        commands[command.commandId] = command;
        break;
      case 'command/done':
        final Object? id = data['commandId'];
        if (id == null) break;
        final String key = '$id';
        final CompactionCommand? previous = commands[key];
        // 逐字照 command.ts:50-71：非 success 或 sourceEventSeq 非法 → 不带该字段。
        final Object? rawSourceSeq = data['sourceEventSeq'];
        final int? sourceSeq = data['kind'] == 'success' &&
                rawSourceSeq is int &&
                rawSourceSeq >= 0
            ? rawSourceSeq
            : null;
        final Object? rawText = data['text'];
        commands[key] = CompactionCommand(
          seq: previous?.seq ?? event.seq,
          time: previous?.time ?? event.time,
          commandId: key,
          name: previous?.name,
          args: previous?.args,
          outcome: CompactionCommandOutcome(
            kind: data['kind'] as String? ?? 'success',
            text: rawText is String ? rawText : null,
            sourceEventSeq: sourceSeq,
          ),
        );
        break;
      case 'compaction/start':
      case 'compaction/summary':
      case 'compaction/end':
        final Object? compactionId = data['compactionId'];
        if (compactionId is! String || compactionId.isEmpty) break;
        final _CompactionGroup group = groups.putIfAbsent(
          compactionId,
          () => _CompactionGroup(compactionId),
        );
        final Object? sourceCommandId = data['sourceCommandId'];
        if (sourceCommandId is String && sourceCommandId.isNotEmpty) {
          group.sourceCommandId = sourceCommandId;
        }
        if (event.type == 'compaction/summary') group.summaryEvent = event;
        break;
      case 'user/message':
        // 只认替换型（surfaceOp 非 append）表面事件（surface.ts:102-106）。
        if (event.isAppendOrigin) break;
        final Object? source = data['source'];
        if (source is! Map) break;
        if (source['kind'] != 'compact-checkpoint') break;
        final Object? compactionId = source['compactionId'];
        if (compactionId is! String || compactionId.isEmpty) break;
        final _CompactionGroup group = groups.putIfAbsent(
          compactionId,
          () => _CompactionGroup(compactionId),
        );
        final Object? sourceCommandId = source['sourceCommandId'];
        if (sourceCommandId is String && sourceCommandId.isNotEmpty) {
          group.sourceCommandId = sourceCommandId;
        }
        group.checkpointEvent = event;
        break;
      default:
        break;
    }
  }

  final List<CompactionCardData> cards = <CompactionCardData>[];
  for (final _CompactionGroup group in groups.values) {
    final SessionEvent? checkpoint = group.checkpointEvent;
    // 原版 buildViewNode：没有 checkpoint 就没有节点。
    if (checkpoint == null) continue;
    final CompactionSummary summary = _compactSummary(group.summaryEvent, checkpoint);
    final String? sourceCommandId = group.sourceCommandId;
    if (sourceCommandId == null) {
      cards.add(CompactionCardData.auto(summary));
      continue;
    }
    // 原版 fallbackCommand（command.ts:140-150）：没有 command/done 时用 checkpoint
    // 的位置造一条 name='compact'、outcome=null 的命令。
    CompactionCommand command = commands[sourceCommandId] ??
        CompactionCommand(
          seq: checkpoint.seq,
          time: checkpoint.time,
          commandId: sourceCommandId,
          name: 'compact',
          outcome: null,
        );
    final CompactionCommandOutcome? injected = commandOutcomes[sourceCommandId];
    if (injected != null) command = command.withOutcome(injected);
    cards.add(CompactionCardData.manual(command: command, compaction: summary));
  }

  // 只有命令、没有 checkpoint 的 /compact：原版仍出节点（command.ts:204-215），
  // 结构化 checkpoint 为 null → 走 CompactionCommandCard 的「失败/进行中」两支。
  for (final CompactionCommand command in commands.values) {
    if (command.name != 'compact') continue;
    if (groups.values.any((_CompactionGroup g) => g.sourceCommandId == command.commandId)) {
      continue;
    }
    final CompactionCommandOutcome? injected = commandOutcomes[command.commandId];
    cards.add(CompactionCardData.manual(
      command: injected == null ? command : command.withOutcome(injected),
    ));
  }

  cards.sort((CompactionCardData a, CompactionCardData b) => a.anchorSeq.compareTo(b.anchorSeq));
  return cards;
}

/// 折叠中的一组（一个 compactionId 一条生命周期）。
class _CompactionGroup {
  _CompactionGroup(this.compactionId);

  final String compactionId;
  String? sourceCommandId;
  SessionEvent? summaryEvent;
  SessionEvent? checkpointEvent;
}

/// 逐行照 `compactSummary`（command.ts:101-131）。
CompactionSummary _compactSummary(
  SessionEvent? summaryEvent,
  SessionEvent checkpoint,
) {
  String? summary;
  int? shadowedItemCount;
  int? shadowedTokenCount;
  final Map<String, dynamic>? summaryData = summaryEvent?.data;
  if (summaryData != null) {
    final Object? blocks = summaryData['summary'];
    if (blocks is List) {
      final StringBuffer buffer = StringBuffer();
      for (final Object? block in blocks) {
        if (block is Map && block['type'] == 'text') {
          final Object? text = block['text'];
          if (text is String) buffer.write(text);
        }
      }
      final String text = buffer.toString();
      summary = text.trim().isEmpty ? null : text;
    }
    final Object? seqs = summaryData['shadowedSeqs'];
    if (seqs is List && seqs.every((Object? seq) => seq is int && seq >= 0)) {
      shadowedItemCount = seqs.length;
    }
    final Object? tokens = summaryData['shadowedTokenCount'];
    if (tokens is int && tokens >= 0) shadowedTokenCount = tokens;
  }
  return CompactionSummary(
    seq: checkpoint.seq,
    time: checkpoint.time,
    summary: summary,
    summaryEventSeq: summaryEvent?.seq,
    shadowedItemCount: shadowedItemCount,
    shadowedTokenCount: shadowedTokenCount,
  );
}

// ---------------------------------------------------------------- 渲染入口

/// 一个压缩节点的渲染入口：没有数据就整块不画（原版 buildViewNode 返回 null 的分支）。
class CompactionCardView extends StatelessWidget {
  const CompactionCardView({super.key, required this.data});

  final CompactionCardData? data;

  @override
  Widget build(BuildContext context) {
    final CompactionCardData? data = this.data;
    if (data == null) return const SizedBox.shrink();
    final CompactionCommand? command = data.command;
    if (command == null) {
      // 自动压缩：CompactionNodeView 把节点数据直接喂给 CompactionItem。
      return CompactionItem(summary: data.compaction!);
    }
    return CompactionCommandCard(command: command, compaction: data.compaction);
  }
}

/// 自动压缩标记 / 手动压缩的结构化结果，照 `CompactionItem`（CompactionItem.tsx:31-76）。
///
/// 布局（`MessageItem.module.css`）：
///  * `.compactionRow { padding: 2px 0 }`（:33-39）；
///  * `.compactionButton { height: calc(24px + delta); display:flex; align-items:center;
///    border-radius: 8; color: label-tertiary }`（:41-55）；
///  * `.compactionLeading { 16px + delta 方框; margin-right: 6px }`，内部 glyph 14（:108-123）；
///  * `.compactionTitle { font-size: secondary; line-height: calc(24px + delta) }`（:157-162）；
///  * `.compactionSep { 2×2; radius 1; margin: 0 8px; background: label-caption }`（:164-171）；
///  * `.compactionSummary { flex:1; ellipsis; 13/24 }`（:173-182）；
///  * `.compactionBody { padding: 4px 0 4px calc(22px + delta); tertiary; 13/24 }`（:184-190）。
class CompactionItem extends StatefulWidget {
  const CompactionItem({
    super.key,
    required this.summary,
    this.title,
    this.fallbackSummary,
  });

  final CompactionSummary summary;

  /// 手动压缩折进标记时用的标题（原版传 `message.compaction.commandTitle`）。
  final String? title;

  /// 计数不可用时退回的结算文案（原版 `node.outcome?.text ?? null`）。
  final String? fallbackSummary;

  @override
  State<CompactionItem> createState() => _CompactionItemState();
}

class _CompactionItemState extends State<CompactionItem> {
  /// 原版 `useState(false)`：默认折叠（CompactionItem.tsx:37）。
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final bool reduce = reduceMotionOf(context);
    final bool expandable = widget.summary.expandable;
    final bool open = expandable && _expanded;
    final String title = widget.title ?? kCompactionTitle;
    final String label = widget.summary.summaryLabel(
      fallbackSummary: widget.fallbackSummary,
    );
    final double rowLine = metrics.line(24);
    final double leading = metrics.size(16);
    final double glyph = metrics.size(14);
    final double textSize = metrics.secondarySize(13);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: expandable ? () => setState(() => _expanded = !_expanded) : null,
            child: Semantics(
              button: expandable,
              label: title,
              child: SizedBox(
                height: rowLine,
                child: Row(
                  children: [
                    // `.compactionLeading`：16px 方框 + 6px 间距；glyph 14px。
                    SizedBox(
                      width: leading,
                      height: leading,
                      child: Center(
                        child: DshIcon(
                          path: _compactionIconPath,
                          viewBox: _compactionIconVb,
                          size: glyph,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DshText.secondary.copyWith(
                        color: pal.labelTertiary,
                        fontSize: textSize,
                        height: rowLine / textSize,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                    // `.compactionSep`：2×2 圆点，左右各 8。
                    Container(
                      width: 2,
                      height: 2,
                      margin: const EdgeInsets.symmetric(horizontal: 8),
                      decoration: BoxDecoration(
                        color: pal.labelCaption,
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DshText.secondary.copyWith(
                          color: pal.labelTertiary,
                          fontSize: textSize,
                          height: rowLine / textSize,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: reduce ? Duration.zero : const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            alignment: Alignment.topLeft,
            child: open
                ? Padding(
                    // `.compactionBody` 的缩进 22px：标题文字起点 = 16 + 6。
                    padding: EdgeInsets.only(
                      left: metrics.size(22),
                      top: 4,
                      bottom: 4,
                    ),
                    child: SizedBox(
                      width: double.infinity,
                      child: MarkdownBody(
                        data: widget.summary.summary ?? '',
                        selectable: true,
                        styleSheet: _summaryStyleSheet(pal, metrics),
                        syntaxHighlighter: _PlainCodeHighlighter(
                          _codeBlockStyle(pal, metrics),
                        ),
                      ),
                    ),
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

/// 手动 `/compact` 命令卡，照 `CompactionCommandCard.tsx:13-26` 的三支。
class CompactionCommandCard extends StatelessWidget {
  const CompactionCommandCard({
    super.key,
    required this.command,
    this.compaction,
  });

  final CompactionCommand command;

  /// 关联的结构化 checkpoint；为 null 时按「已结算 / 进行中」渲染。
  final CompactionSummary? compaction;

  @override
  Widget build(BuildContext context) {
    final CompactionSummary? compaction = this.compaction;
    if (compaction != null) {
      // ① 有结构化 checkpoint：用标记，并带上命令标题与结算文案兜底。
      return CompactionItem(
        summary: compaction,
        title: kCompactionCommandTitle,
        fallbackSummary: command.outcome?.text,
      );
    }
    if (command.outcome != null) {
      // ② 已结算但没 checkpoint：完整结算文案进通用命令卡。
      return GenericCommandCard(command: command);
    }
    // ③ 还在跑：通用命令卡 + runningSummary。
    return GenericCommandCard(
      command: command,
      runningSummary: kCompactionRunning,
    );
  }
}

/// 通用命令行，照 `GenericCommandCard.tsx:29-75`。
///
/// 结构与尺寸：
///  * 头部骑共享 `DisclosureRow`：24px 行高、16px 图标位、6px 间距、
///    标题 secondary/24（DisclosureRow.module.css:30-109），标题字重 400
///    （GenericCommandCard.module.css:10-12）；
///  * 圆点 2×2 margin 0 8（:14-21）；
///  * 摘要单行省略（:23-31），错误态转 `state-error-primary`（:33-36）；
///  * 只有含换行的结算文案才可展开（GenericCommandCard.tsx:40）；
///  * 展开体是 pre：`max-height: 260; margin: 4px 0 4px 4px; padding: 12px 16px;
///    border: 0.5px solid border-l1; radius 16; background: markdown-code-block;
///    font: code-block-small; white-space: pre-wrap`（:38-49）。
class GenericCommandCard extends StatefulWidget {
  const GenericCommandCard({
    super.key,
    required this.command,
    this.runningSummary,
  });

  final CompactionCommand command;

  /// 命令专属的「执行中」文案；缺省用 `command.running`（GenericCommandCard.tsx:20-21）。
  final String? runningSummary;

  @override
  State<GenericCommandCard> createState() => _GenericCommandCardState();
}

class _GenericCommandCardState extends State<GenericCommandCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final CompactionCommandOutcome? outcome = widget.command.outcome;
    final String text = outcome?.text ?? '';
    // 原版 stateOf（GenericCommandCard.tsx:12-15）：outcome 为 null = running。
    final bool running = outcome == null;
    final bool failed = outcome != null && outcome.isError;
    final String summary = running
        ? (widget.runningSummary ?? kCommandRunning)
        : (text.isNotEmpty ? text : (failed ? kCommandFailed : kCommandDone));
    // 原版 title = node.name ?? t('command.title')（:37，摘要已带结算文案，
    // 标题只留裸命令名）。
    final String title = widget.command.name ?? kCommandTitle;
    final bool bodyAvailable = text.isNotEmpty && text.contains('\n');
    final bool open = _expanded && bodyAvailable;
    final bool reduce = reduceMotionOf(context);

    final double rowLine = metrics.line(24);
    final double leading = metrics.size(16);
    final double glyph = metrics.size(14);
    final double textSize = metrics.secondarySize(13);
    final Color errorColor = _stateErrorPrimary(pal);

    // 头部里「标题 + 圆点 + 摘要」这一段：运行中要整体 shimmer
    // （DisclosureRow 的 TextShimmer active={running}，DisclosureRow.tsx:114-117）。
    final Widget headerText = Row(
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DshText.secondary.copyWith(
            color: pal.labelTertiary,
            fontSize: textSize,
            height: rowLine / textSize,
            fontWeight: FontWeight.w400,
          ),
        ),
        Container(
          width: 2,
          height: 2,
          margin: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: pal.labelCaption,
            borderRadius: BorderRadius.circular(1),
          ),
        ),
        Expanded(
          child: Text(
            summary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: DshText.secondary.copyWith(
              color: failed ? errorColor : pal.labelTertiary,
              fontSize: textSize,
              height: rowLine / textSize,
            ),
          ),
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          // 原版为读屏各挂一条 visuallyHidden 文案（:56-57）。
          label: running ? kRowRunning : (failed ? kRowFailed : null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: bodyAvailable ? () => setState(() => _expanded = !_expanded) : null,
            child: SizedBox(
              height: rowLine,
              child: Row(
                children: [
                  SizedBox(
                    width: leading,
                    height: leading,
                    child: Center(
                      // 原版 leading：展开时换成 chevron-up，否则是 14px 命令图标
                      // （DisclosureRow.tsx:74-84）。
                      child: open
                          ? DshIcon(
                              path: DshIcons.chevronUp,
                              viewBox: DshIcons.chevronUpVb,
                              size: glyph,
                              color: pal.labelTertiary,
                            )
                          : DshIcon(
                              path: _compactionIconPath,
                              viewBox: _compactionIconVb,
                              size: glyph,
                              color: pal.labelTertiary,
                            ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: running && !reduce
                        ? _RowShimmer(color: pal.labelTertiary, child: headerText)
                        : headerText,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (open)
          Padding(
            // `.body`：margin 4px 0 4px 4px（GenericCommandCard.module.css:40）。
            padding: const EdgeInsets.only(top: 4, bottom: 4, left: 4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  // `--dsw-alias-markdown-code-block`：亮 nb50 / 暗 nb900
                  // （design-platform.css:267 / :419）。
                  color: pal.dark ? DshColors.nb900 : DshColors.nb50,
                  border: Border.all(color: pal.borderL1, width: 0.5),
                  borderRadius: BorderRadius.circular(DshRadius.lg),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    text,
                    style: _codeBlockStyle(pal, metrics).copyWith(
                      color: failed ? errorColor : pal.labelPrimary,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------- 图标几何

/// `api-outline`，viewBox 0 0 16 16（原版 `ui-primitives/src/icons/artwork.ts`
/// 的 `'api-outline'` 条目，size 14，两条描边路径 `M2 3L7 8L2 13` / `M9 13H14`）。
final Path _compactionIconPath = Path()
  ..moveTo(2, 3)
  ..lineTo(7, 8)
  ..lineTo(2, 13)
  ..moveTo(9, 13)
  ..lineTo(14, 13);

const List<double> _compactionIconVb = <double>[0, 0, 16, 16];

// ---------------------------------------------------------------- 颜色/样式

/// `--dsw-alias-state-error-primary`：亮 = red-600 rgb(236,19,19)
/// （design-platform.css:288 → :83），暗 = red-400 rgb(242,90,90)（:440 → :79）。
/// `DshPalette` 里没有这一档，按原版十六进制取常量。
Color _stateErrorPrimary(DshPalette pal) =>
    pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

/// 压缩摘要正文的 Markdown 样式。
///
/// `.compactionBody` 只覆盖容器的 `font-size: secondary` 与
/// `line-height: calc(24px + content-delta)`（MessageItem.module.css:184-190）；
/// 标题/代码块自带 `font` 简写（`--dsw-font-markdown-h*` / code），不吃这个覆盖，
/// 所以这里正文走次级轴、标题仍按正文轴的 px 台阶（gradient-shadow-text.css:65-84）。
MarkdownStyleSheet _summaryStyleSheet(DshPalette pal, ChatMetrics m) {
  final double size = m.secondarySize(13);
  final double line = m.line(24);
  final TextStyle body = DshText.secondary.copyWith(
    color: pal.labelTertiary,
    fontSize: size,
    height: line / size,
  );
  final double codeLine = m.codeSize(19);
  return MarkdownStyleSheet(
    p: body,
    pPadding: EdgeInsets.zero,
    blockSpacing: 16,
    h1: body.copyWith(
      fontSize: m.size(21),
      height: m.line(30) / m.size(21),
      fontWeight: FontWeight.w700,
      color: pal.labelTertiary,
    ),
    h1Padding: const EdgeInsets.only(top: 32, bottom: 16),
    h2: body.copyWith(
      fontSize: m.size(19),
      height: m.line(28) / m.size(19),
      fontWeight: FontWeight.w700,
      color: pal.labelTertiary,
    ),
    h2Padding: const EdgeInsets.only(top: 32, bottom: 16),
    h3: body.copyWith(
      fontSize: m.size(18),
      height: m.line(26) / m.size(18),
      fontWeight: FontWeight.w700,
      color: pal.labelTertiary,
    ),
    h3Padding: const EdgeInsets.only(top: 32, bottom: 16),
    h4: body.copyWith(fontWeight: FontWeight.w600),
    h5: body.copyWith(fontWeight: FontWeight.w600),
    h6: body.copyWith(fontWeight: FontWeight.w600),
    strong: body.copyWith(fontWeight: FontWeight.w600),
    em: body.copyWith(fontStyle: FontStyle.italic),
    code: DshText.code.copyWith(
      // 行内代码 `--dsw-font-markdown-code`：12/19（gradient-shadow-text.css:163）。
      fontSize: m.codeSize(12),
      height: codeLine / m.codeSize(12),
      color: pal.labelTertiary,
      backgroundColor: pal.dark ? const Color(0xFF292929) : const Color(0xFFFAFAFA),
    ),
    codeblockDecoration: BoxDecoration(
      color: pal.dark ? DshColors.nb900 : DshColors.nb50,
      borderRadius: BorderRadius.circular(DshRadius.lg),
    ),
    codeblockPadding: const EdgeInsets.all(16),
    blockquoteDecoration: BoxDecoration(
      border: Border(left: BorderSide(color: pal.labelCaption, width: 2)),
    ),
    blockquotePadding: const EdgeInsets.only(left: 14),
    listBullet: body.copyWith(color: pal.labelSecondary),
    a: body.copyWith(color: pal.businessPrimary, fontWeight: FontWeight.w500),
    horizontalRuleDecoration: BoxDecoration(
      border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
    ),
  );
}

/// 代码块正文字体：`--dsw-font-markdown-code-block-small` = 11/16（+code-delta）
/// （gradient-shadow-text.css:178-183），`GenericCommandCard.module.css:47` 的 `font:`。
TextStyle _codeBlockStyle(DshPalette pal, ChatMetrics m) => TextStyle(
      fontFamily: DshFonts.code,
      fontSize: m.codeSize(11),
      height: m.codeSize(16) / m.codeSize(11),
      color: pal.labelPrimary,
    );

/// flutter_markdown 把 `styleSheet.code` 同时喂给行内代码与代码块正文，
/// 而原版是两套字号；用只作用于 `pre` 的 `SyntaxHighlighter` 单独覆盖代码块正文。
class _PlainCodeHighlighter implements SyntaxHighlighter {
  const _PlainCodeHighlighter(this.style);

  final TextStyle style;

  @override
  TextSpan format(String source) => TextSpan(style: style, text: source);
}

/// 运行中的整体高亮（原版 `TextShimmer active`，DisclosureRow.tsx:114-117）。
///
/// 原版是「真实文字 + 一层裁切后的装饰副本，用 mask 扫过」；Flutter 侧用
/// ShaderMask 在同一段文字上扫一条高亮，视觉等价（差异写进报告）。
class _RowShimmer extends StatefulWidget {
  const _RowShimmer({required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  State<_RowShimmer> createState() => _RowShimmerState();
}

class _RowShimmerState extends State<_RowShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    // 原版动画 1.5s、延迟 0.3s（TextShimmer.module.css:61-67）。
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // reduce motion 下完全不启动：原版 `@media (prefers-reduced-motion: reduce)`
    // 直接 `display: none` 掉整层装饰（TextShimmer.module.css:79-88）。
    if (reduceMotionOf(context)) return;
    if (_controller.isAnimating) return;
    // 原版 `animation-delay: 0.3s`（TextShimmer.module.css:64）；用 Timer 而不是
    // Future.delayed，便于在 dispose 里取消，避免测试里留下 pending timer。
    _delay?.cancel();
    _delay = Timer(const Duration(milliseconds: 300), () {
      if (mounted) _controller.repeat();
    });
  }

  Timer? _delay;

  @override
  void dispose() {
    _delay?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (Rect bounds) => LinearGradient(
          begin: Alignment(-1.0 + 3.0 * _controller.value, 0),
          end: Alignment(2.0 + 3.0 * _controller.value, 0),
          colors: <Color>[
            widget.color,
            Colors.white,
            widget.color,
          ],
          stops: const <double>[0.0, 0.5, 1.0],
        ).createShader(bounds),
        child: child,
      ),
      child: widget.child,
    );
  }
}
