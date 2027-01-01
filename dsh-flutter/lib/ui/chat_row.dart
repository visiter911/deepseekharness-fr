import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../dsh/composer_draft.dart'
    show MessageQuoteRange, messageQuoteRanges, quoteTextOf;
import '../dsh/composer_attachments.dart' show fileSizeText;
import '../dsh/composer_quote.dart' show QuotePreview, quoteAddLabel;
import '../dsh/selection_markdown.dart'
    show copyAsMarkdownLabel, copySelection, selectionToMarkdown;
import '../dsh/icons.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import '../dsh/client.dart';
import '../dsh/turn_changes.dart';
import '../dsh/turn_process.dart' show TurnProcessInfo, turnProcessLabel;
import '../dsh/turn_usage.dart' show TurnTokenUsage;
import 'markdown_math.dart';
import '../dsh/unknown_surface.dart' show UnknownSurface;
import '../dsh/user_content.dart' show UserExtraBlock;
import 'ask_question_card.dart' show AskQuestionCard, askRowModel;
import 'changes_card.dart';
import 'compaction_card.dart';
import 'system_prompt_row.dart';
import 'turn_failure.dart';
import 'turn_usage_card.dart' show TurnUsagePanel;
import 'unknown_surface_card.dart' show UnknownSurfaceCard;
import 'chat_metrics.dart';
import 'file_preview_page.dart';
import 'image_preview.dart';
import 'message_actions.dart';
import 'motion.dart';
import 'read_image_card.dart'
    show ReadImageCard, ReadImageCardModel, readImageCardModel;
import 'schedule_create_card.dart' show ScheduleCreateCard;
import 'schedule_format.dart' show scheduleFrequencyLabel, ScheduleRecordView;
import 'schedule_turn_card_model.dart' show ScheduleCardModel;
import 'secret_mask.dart';
import 'skill_reference_text.dart' show skillReferenceInlineSpans;
import 'r2a_program_call.dart';
import 'r2a_program_call_row.dart';
import 'tool_row.dart';
import 'user_extra_block.dart'
    show UserExtraBlockView, UserReferenceSummary;
import 'web_card.dart' show WebCard, WebCardModel, webCardModel;

/// 单条聊天行，观感对齐原版 Web UI（`packages/client/ui-chat`）。
///
/// 与原版的对应关系：
/// - 用户消息 → `UserMessageBubble.module.css`：浅蓝底、圆角 20、内边距 10/16、14/22；
/// - 助手正文 → `AssistantMarkdown.module.css`：无气泡、铺满列宽、14/24、块间距 16；
/// - 思考 → `ReasoningRow` + `DisclosureRow`：24px 高的一行，
///   16px 图标位 + 6px 间距 + 13/24 标题，折叠时右侧跟一条摘要；
/// - 工具 → `TurnProcessNodeView`：同样 24px 行，底部 0.5px 分隔线。
class ChatRowView extends StatelessWidget {
  const ChatRowView({
    super.key,
    required this.row,
    this.changes,
    this.feedback,
    this.client,
    this.isTurnTail = false,
    this.onOpenFile,
    this.turnUsage,
    this.turnEndReasonKind,
    this.turnElapsedMs,
    this.turnScheduleCard,
    this.skillNames = const <String>[],
    this.onQuoteSelection,
    this.programCallsForcedOpen = false,
    this.imageLoaderForTest,
  });

  /// 程序调用头行是否强制展开且不可折叠（原版 rc2 `ToolCallTree.tsx:190-210`
  /// 的 `programCallsOpen`：Verbose 档为 true，其余档由读者自己开合）。
  final bool programCallsForcedOpen;

  /// 测试注入的图片取数口（一路透传给 [UserAttachmentChip]）：验证纯图片气泡
  /// 真的能画出缩略图，而不必起内核。生产路径为 null，走 [client]。
  final Future<List<int>?> Function(String attachmentId)? imageLoaderForTest;

  final ChatRow row;

  /// 这一行是否是**本轮收尾的助手消息**（原版 turn-tail 的 closing 节点）。
  ///
  /// 动作行（复制/分支/反馈/时间）在原版**一轮只出现一次**，挂在轮末的
  /// turn-tail 节点上，而不是每条 assistant 消息上：
  ///   * `chat/TurnTailNodeView.tsx:64-78` 是唯一的助手侧挂载点，
  ///     它的 `closing` 由 `conversation-nodes/turn-tail.ts:70-76` 取
  ///     「本轮最后一条有正文的 assistant 消息」（finalized.findLast(hasText)）；
  ///   * `chat/AssistantMarkdown.tsx` 全文**从不使用** `css.actions`，
  ///     只用到 css.root(149)/css.body(150)/css.stopped(154)。
  ///
  /// 所以一轮里多个 step 各成一条 assistant 行时，只有这一条挂动作行。
  final bool isTurnTail;

  /// 该行如果是变更卡，这里是它的数据；其它行为 null。
  final TurnChanges? changes;

  /// 助手行的反馈按钮（点赞/点踩）；其它行为 null。
  final Widget? feedback;

  /// 变更卡需要它读文件做 diff；其它行为 null。
  final DshClient? client;

  /// 宿主注入的「打开该文件该行」回调，一路透传给工具行摘要里的可点路径。
  ///
  /// 原版这是 `openFile`（`ui-chat/src/client/contract/slots.ts:54-57` 的
  /// `OpenFileOptions.line`：**1 起算**，缺席 = 文件开头），由宿主在
  /// `apply.ts:274-281` 里落到 `sidebarRight.openResource(url, {params: {line}})`，
  /// 工具行自己只负责「点哪条路径给哪一行」（`ToolRow.tsx:235-241`）。
  /// 传 null 则工具行摘要退回纯文本（不可点）。
  final void Function(String path, {int? line})? onOpenFile;
  /// 本轮用量（原版 turn-tail 节点的 `data.tokenUsage`）。
  ///
  /// **null = 整块不画**，绝不补 0：原版 `TurnTailNodeView.tsx:74-76` 只在
  /// `detailed && data.tokenUsage !== undefined` 时给 `usageAction`；
  /// 重试过的轮次在原版口径下就没有用量（`turn-usage.ts:252-261`），
  /// 这是既定的缺席，不是异常。
  final TurnTokenUsage? turnUsage;

  /// 本轮结束原因的 kind（`turn/end` 的 `reason.kind`）。
  ///
  /// 轮末时间戳与文案只由这一项 + [turnElapsedMs] 决定
  /// （原版 `TurnProcessNodeView.tsx:20-30` 的四档）。null = 未结束/未知。
  final String? turnEndReasonKind;

  /// 本轮时长（`max(1000, turn.end.time - turn.start.time)`，原版 `:22-23`）。
  final int? turnElapsedMs;

  /// 本行收尾的这一轮里被创建的任务（原版 turn-tail 的 `schedule-created`
  /// 槽，`dsh-client-ui-schedule/src/client/index.ts:247-290`）。
  ///
  /// 由 chat_page 按 `scheduleCreateCardModel` 折出；null = 本轮没创建任务
  /// （原版 `schedule-turn.ts:89-95`：created 为空则整块不画）。
  final ScheduleCardModel? turnScheduleCard;

  /// 当前会话的技能名单（原版 `source.lexicon(session)`，
  /// `dsh-client-ui-skill/src/client/index.ts:192-194`）。
  ///
  /// 非空时用户气泡里的 `/名字` 走 skillReferenceInlineSpans 渲染；
  /// **空表时行为与从前完全一致**（纯文本），原版名单为空时规则也立即放弃
  /// （`user-text-rules.ts:26-28`）。
  final List<String> skillNames;

  /// 正文选区里的「引用文本」动作（原版 `conversation.chat.text-interaction`
  /// 槽里的 QuoteSelection，`dsh-client-ui-message-quotes/src/client/QuoteSelection.tsx:13-28`）。
  ///
  /// 回调参数是**选中的片段文本**，落成草稿里的引用块由宿主做
  /// （`quoteInsertText`，`dsh-client-ui-conversation/src/client/input/facade.ts:244-250`）。
  /// null = 不接（原版此时不画浮动按钮）。
  final void Function(String selected)? onQuoteSelection;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    switch (row.kind) {
      case ChatRowKind.user:
        return _bubble(context, pal);
      case ChatRowKind.assistant:
        return _assistant(context, pal);
      case ChatRowKind.reasoning:
        return _reasoning(context, pal);
      case ChatRowKind.toolCall:
        return _tool(context, pal);
      case ChatRowKind.toolResult:
        return const SizedBox.shrink();
      case ChatRowKind.notice:
        return _notice(context, pal);
      case ChatRowKind.failure:
        // 原版 `TurnErrorItem` / `TurnMaxTokensItem` 两档由 notice 决定
        // （MessageItem.tsx:136-160）；没有 notice 的老行仍走原来的 failure 气泡。
        final notice = row.notice;
        if (notice is TurnNotice) {
          return TurnFailureView(notice: notice);
        }
        return _failure(context, pal);
      case ChatRowKind.compaction:
        // 原版 compaction 节点渲染：数据由 chat_page 从事件折叠后传进来
        // （见 lib/ui/compaction_card.dart 的 foldCompactionCards）。
        // models.dart 的 compaction 是 Object?（数据层不依赖渲染层类型），
        // 这里转回渲染层的 CompactionCardData。
        final raw = row.compaction;
        return CompactionCardView(
          data: raw is CompactionCardData ? raw : null,
        );
      case ChatRowKind.context:
        // system/message 走 SystemPromptRow（update=true 时是「系统提示词更新」），
        // developer/message 的 tool-addition/removal 与 context 注入走另一支；
        // 具体由 chat_page 折叠成 contextKind 决定。
        return SystemPromptRow(text: row.text, update: row.contextUpdate);
      case ChatRowKind.changes:
        // 变更卡的数据从 client.changesOf(turnKey) 取，由 chat_page 传进来。
        final data = changes;
        if (data == null || data.isEmpty) return const SizedBox.shrink();
        return ChangesCard(pal: pal, changes: data, client: client);
      case ChatRowKind.turnProcess:
        // 整轮过程组头（原版 `TurnProcessNodeView`，`TurnProcessNodeView.tsx:10-62`）。
        // 真正的组头画在 chat_page（要拿 `scanProcessGroups` 的组快照与读者开合），
        // 那一层把整轮控件（`TurnProcessView`）作为 `ProcessGroupView` 的 header 传入；
        // 这里只兜底成一行轮末文案，文案逐字照 `:20-30` 的四档
        // （见 `turn_process.dart:152-158` 的 turnProcessLabel）。
        return _turnProcessLine(context, pal);
      case ChatRowKind.processGroup:
        // 过程组容器由 chat_page 展开成「组头 + 成员行」，单行不画。
        return const SizedBox.shrink();
      case ChatRowKind.unknownSurface:
        // 未知 surface 事件的 JSON 卡（原版 `UnknownNodeView`，
        // `chat/MessageItem.tsx:398-410`）。载荷来自行上的 [ChatRow.unknownSurface]
        // （由 client 的 default 分支按 `conversation-nodes/fallback.ts:16-33` 建行）；
        // 没有载荷就不画（与原版 `fallback.ts:30-32` 的 state 缺席同义）。
        final unknown = row.unknownSurface;
        if (unknown is! UnknownSurface) return const SizedBox.shrink();
        return UnknownSurfaceCard(node: unknown);
    }
  }

  // ---------------------------------------------------------------- 用户

  Widget _bubble(BuildContext context, DshPalette pal) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final TextStyle bubbleStyle = DshText.body.copyWith(
      color: pal.labelPrimary,
      fontSize: metrics.size(14),
      height: metrics.line(22) / metrics.size(14),
    );
    final Widget bubble = Padding(
      padding: const EdgeInsets.symmetric(vertical: DshSpace.xs),
      child: Align(
        alignment: Alignment.centerRight,
        child: Container(
          // 原版 `userStack` 的 max-width: min(内容宽 × 0.702, 可用宽 × 0.82)。
          // 早期实现按**屏幕**宽算 0.82，在 320 屏上气泡会贴满整列；
          // 必须按消息列可用宽算，且与 contentWidth×0.702 取小。
          constraints: BoxConstraints(
            maxWidth: metrics.userBubbleMaxWidth(
              MediaQuery.sizeOf(context).width - 56 - 32,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: pal.bubble,
            borderRadius: BorderRadius.circular(DshRadius.xl),
          ),
          // 气泡正文走**凭据遮挡**渲染（原版 `dsh-client-ui-secret-mask`：
          // `conversation.user.text.node` 的 key=`secret` 节点，见该包
          // index.ts:28-32 与 SecretText.tsx:48-68）。
          // 识别到的 API Key / token / 私钥默认打码、每个值带一个「显示密钥/隐藏密钥」
          // 眼睛按钮；消息原文不受影响（复制动作与模型输入仍是原文）。
          // 内容按原版 `contentParts` 分三路（MessageItem.tsx:20-40）：
          // 正文 / 引用块（`messageQuoteRanges`）/ 附加内容块。
          // 原版气泡字号/行高随设置轴走（`UserMessageBubble` 的 .bubble，
          // 与 GoalCommandInputView.module.css:30-31 同口径）：
          // `font-size: var(--dsh-content-font-size, 14px)`、
          // `line-height: calc(22px + var(--dsh-content-font-delta, 0px))`。
          // 正文其它处行高是 24，气泡单独压到 22，但**差量一样**。
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ..._bubbleText(pal, bubbleStyle),
              for (final UserExtraBlock block in _extraBlocks)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: UserExtraBlockView(block: block),
                ),
            ],
          ),
        ),
      ),
    );
    // 气泡下方的引用会话摘要（原版 `UserContent.tsx:53-57`：只在 labels 非空时画，
    // 行对齐同 userStack 的右端）。本内核没有 session-recall 节点，
    // 名单拿不到时这里恒为空 —— 不编造。
    final List<String> references = _referenceLabels;
    // userStack = 附件行 + 气泡 + 引用摘要（原版 `UserContent.tsx:22-57` 的顺序）。
    final Widget? attachments = _attachmentsRow(pal, metrics);
    final List<Widget> stack = <Widget>[
      ?attachments,
      bubble,
      if (references.isNotEmpty) UserReferenceSummary(labels: references),
    ];
    if (stack.length <= 1) return bubble;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: stack,
    );
  }

  /// 用户气泡上方的附件行（原版 `UserContent.tsx:23-46`：attachments 与气泡在
  /// :22 的 userStack 里**并列**，不在气泡内部），右对齐。没有附件时整块不出现。
  Widget? _attachmentsRow(DshPalette pal, ChatMetrics metrics) {
    final List<Map<String, dynamic>> items = row.userAttachments;
    if (items.isEmpty) return null;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Align(
        alignment: Alignment.centerRight,
        child: Wrap(
          alignment: WrapAlignment.end,
          spacing: 6,
          runSpacing: 6,
          children: <Widget>[
            for (final Map<String, dynamic> item in items)
              UserAttachmentChip(
                item: item,
                metrics: metrics,
                client: client,
                loader: imageLoaderForTest,
              ),
          ],
        ),
      ),
    );
  }

  /// 气泡正文段：按 `messageQuoteRanges` 切成「正文 / 引用块」交替的若干段。
  ///
  /// 原版用户消息里的引用是 Markdown 块引用（`QuotedUserText.tsx:11` 走
  /// QuotePreview），模型可见形态就是 `> ` 逐行前缀（`quote-text.ts:23-29`）。
  /// 普通段仍走凭据遮挡（`SecretMaskedText`），引用段换成 QuotePreview。
  /// 技能名单非空时普通段再按 `/名字` 切成 chip（`user-text-rules.ts:17-36`）。
  List<Widget> _bubbleText(DshPalette pal, TextStyle bubbleStyle) {
    final String text = row.text;
    // 正文为空（只有附加块的消息）时正文段整段不画：原版 `UserContent.tsx:47-52`
    // 的 `renderFactorySlot('conversation.user.text', {text})` 在 text 为 '' 时
    // 什么都不渲染，气泡里只留附加块卡。这里提前返回，不造占位文本。
    if (text.isEmpty) return const <Widget>[];
    final List<MessageQuoteRange> ranges = messageQuoteRanges(text);
    if (ranges.isEmpty) {
      return <Widget>[_plainSegment(text, pal, bubbleStyle)];
    }
    final List<Widget> out = <Widget>[];
    int cursor = 0;
    for (final MessageQuoteRange range in ranges) {
      if (range.start > cursor) {
        out.add(_plainSegment(text.substring(cursor, range.start), pal, bubbleStyle));
      }
      out.add(QuotePreview(text: quoteTextOf(text.substring(range.start, range.end))));
      cursor = range.end;
    }
    if (cursor < text.length) {
      out.add(_plainSegment(text.substring(cursor), pal, bubbleStyle));
    }
    return out;
  }

  /// 一段普通正文：技能名单非空时走技能 chip 的 `Text.rich`，否则保持原样。
  Widget _plainSegment(String text, DshPalette pal, TextStyle style) {
    if (skillNames.isEmpty || text.isEmpty) {
      return SecretMaskedText(text: text, style: style);
    }
    return Text.rich(
      TextSpan(
        children: skillReferenceInlineSpans(
          text,
          skillNames: skillNames,
          pal: pal,
          plain: style,
        ),
      ),
    );
  }

  /// 整轮控件的兜底行（`TurnProcessNodeView.tsx:18-33`）。
  ///
  /// 原版 `:18` 在轮次未结束时整行返回 null；`:20-30` 的四档文案
  /// （已停止 / 处理失败 / 已完成，用时 N / 已完成）与尺寸（33 高、下内边距 8、
  /// 底部 0.5px 分隔线、14px 文字、label-tertiary）都照原版 CSS。
  /// 判据直接用 `turn_process.dart` 的 [turnProcessLabel]，不在这里重写一遍。
  Widget _turnProcessLine(BuildContext context, DshPalette pal) {
    final TurnProcessInfo info = TurnProcessInfo(
      endedAtMs: DateTime.now().millisecondsSinceEpoch,
      endReasonKind: turnEndReasonKind ?? '',
    );
    // 「用时 N」的时长来自 TurnProcessInfo.elapsedMs（起止两端都在才行）。
    final DshClient? c = client;
    final int? started = c?.turnStartedAtMs;
    final int? elapsed = turnElapsedMs;
    final TurnProcessInfo withSpan = TurnProcessInfo(
      startedAtMs: started,
      endedAtMs: started == null
          ? info.endedAtMs
          : started + (elapsed ?? 0),
      endReasonKind: turnEndReasonKind ?? '',
    );
    final String label = turnProcessLabel(withSpan);
    return Container(
      height: 33,
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: pal.labelTertiary,
          fontSize: 14,
          height: 24 / 14,
        ),
      ),
    );
  }

  /// 动作行（含轮末用量与任务卡）是否绘制：原版 turn-tail 只在「本轮收尾、
  /// 且这条正文已落定」时发布（`TurnTailNodeView.tsx:47-50`、`turn-tail.ts:121-124`）。
  bool get _showsTurnTail => isTurnTail && !row.running && row.text.isNotEmpty;

  /// 轮末时间戳（epoch ms）。原版取 turn-tail 的 `closing.time`；
  /// 本内核没有该字段，唯一的轮末时刻是 `turn/end` 的 `event.time`
  /// （见 `TurnProcessNodeView.tsx:22-23` 里同一对事件时刻的用法）。
  int? get _tailClockMs {
    final DshClient? c = client;
    final int? ended = c?.turnEndedAt;
    return ended ?? row.timeMs;
  }

  /// 任务卡副行的频率句（原版 `ScheduleCreateCard.tsx:68-70` 的 frequency）。
  ///
  /// 走 `schedule_format.dart` 的正式口径（`schedule_format.ts:242` 的
  /// scheduleFrequencyLabel）；解析不出来时返回空串 —— 副行由卡片自己省略，
  /// 不在这里造一句话。
  static String _scheduleFrequencyOf(Map<String, dynamic> task) {
    final ScheduleRecordView? view = ScheduleRecordView.fromWire(task);
    return view == null ? '' : scheduleFrequencyLabel(view);
  }

  /// 该用户行的非 text/image/file 内容块（原版 `MessageItem.tsx:208-213` 的
  /// `extraBlocks: parts.rest`）。
  ///
  /// 数据来自 [ChatRow.userExtraBlocks]：client 建用户行时按原版
  /// `contentParts`（`MessageItem.tsx:20-40`）拆好（非 text、非带 attachment 的
  /// image/file 一律进 rest），这里只做展示。空表 = 没有附加块，整段不画
  /// （原版 `UserContent.tsx:49-51` 的 `extraBlocks.map` 在空表时天然为空）。
  List<UserExtraBlock> get _extraBlocks => row.userExtraBlocks;

  /// 该用户行的引用会话名单（原版 `UserContent.tsx:53-57` 的 referenceLabels）。
  ///
  /// 原版取自紧随其后的 session-recall `context` 节点的 `sessionRecallLabels`
  /// （`chat-snapshot-builder.ts:537-593`）；本内核没有这个上下文节点
  /// （W1Chat 报告的阻塞项），所以恒为空 = 整行不画。
  List<String> get _referenceLabels => const <String>[];

  // ---------------------------------------------------------------- 助手

  Widget _assistant(BuildContext context, DshPalette pal) {
    // 原版 `AssistantMarkdown.tsx:69-76` 的 hasVisible 判据：
    // `streaming || interrupted === true || 有非 tool-call 块` 才画外壳。
    // interrupted 必须算「有东西可画」：被中止的半截回复可能既有正文、
    // 也只有正文（interruptedBlocks 只留 text/reasoning，见
    // `dsh-llm/src/assembler.ts:169-179`），此时要画的是「已停止」标记本身。
    final bool hasUnknown = row.unknownBlocks.isNotEmpty;
    if (row.text.isEmpty && !row.running && !row.interrupted && !hasUnknown) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (row.text.isNotEmpty)
          MarkdownBody(
            data: row.text,
            // **流式期间关闭选区层**（`!row.running`）；轮末 settled 后恢复可选。
            //
            // 真机闪屏根因：`flutter_markdown_plus` 的 selectable 分支把每个文本块
            // 渲染成 `SelectableText.rich`，且 key 取 `key == null ? UniqueKey() :
            // Key(key)`（`builder.dart:999,1013-1026`），而所有 `_buildRichText` 调用点
            // 都不传 key（`:363/:365/:532/:568/:877`）。于是正文每追加一个 chunk，
            // UniqueKey 就是新的 → 整段 SelectableText 子树（含选区手柄/光标层）
            // 在每个 chunk 被重建一次，视觉上就是整行闪一下（1.9.41 真机）。
            // 最小修复：只在「稳定文本」上启用选区层 —— 流式中不可选中，但不再闪；
            // 轮次结束（running=false）后选区、复制为 Markdown、引用文本全部恢复。
            // 不改第三方依赖、不重写 builders（那需要动 pubspec 之外的代码）。
            selectable: !row.running,
            styleSheet: _markdownStyle(context, pal),
            // rc2 数学公式（原版 math.ts + katex.tsx）：定界符识别与排版。
            inlineSyntaxes: const MarkdownMathSyntax().inlineSyntaxes,
            blockSyntaxes: const MarkdownMathSyntax().blockSyntaxes,
            builders: mathBuilders(
              DshMathTheme(
                color: pal.labelPrimary,
                inlineFontSize: ChatMetricsScope.of(context).size(14),
                displayFontSize: ChatMetricsScope.of(context).size(16),
              ),
            ),
            // 原版链接导航：ChatView 用 `MarkdownDelegateProvider` 把两个回调
            // 交给渲染器（`ChatView.tsx:274-280` 的 openFile / openExternalLink），
            // 渲染器再按目的地分流：
            //   * `parseFileLink` 认得出的本地路径 → `openFile(path, {line?})`
            //     （`ui-primitives/src/markdown/file-link.ts:23-45` 的解析规则，
            //     `render.tsx:628-667` 的 MarkdownFileLink 调它）；
            //   * 绝对 http(s) 地址 → `openExternalLink(url)`
            //     （`render.tsx:596-625` 的 MarkdownAnchor；实现见
            //     `ui-chat/src/client/apply.ts:283-289`：默认「侧栏浏览器」，
            //     fallback `window.open(url, '_blank')`）。
            // 不传 onTapLink 时 flutter_markdown_plus 根本不建点击识别器
            // （`widget.dart:429-438` 的 createLink），链接就是死的。
            onTapLink: (String text, String? href, String title) =>
                _onTapMarkdownLink(context, href, client: client),
            // 代码块正文是 11/19、行内代码是 12/19，而 `styleSheet.code` 同时喂给
            // 两者（flutter_markdown 的 `formatText`）。`SyntaxHighlighter` 只作用
            // 于 `pre`，正好用来单独覆盖代码块正文字号。
            syntaxHighlighter: _PlainCodeHighlighter(
              _codeBlockStyle(pal, ChatMetricsScope.of(context)),
            ),
            // `hr` 是唯一支持 paddingBuilder 的块，用它补原版 `margin: 32px 0`。
            paddingBuilders: <String, MarkdownPaddingBuilder>{
              'hr': _HrPadding(),
            },
            // 选区浮层里的「引用文本」（原版 `conversation.chat.text-interaction` 槽
            // 的 QuoteSelection，`QuoteSelection.tsx:19-27`：按钮文案
            // `quote.add` = 引用文本）。`onQuoteSelection` 为 null 时原版也不画该按钮。
            // 流式期间选区层已关闭（selectable=false），这里的 builder 不会生效；
            // 仍传 null 保持「不可选时口径唯一」。
            contextMenuBuilder: (onQuoteSelection == null || row.running)
                ? null
                : (BuildContext ctx, EditableTextState state) =>
                      _quoteMenu(
                        ctx,
                        state,
                        onQuoteSelection!,
                        source: row.text,
                      ),
          ),
        // 未知内容块的 JSON 兜底（原版 `AssistantMarkdown.tsx:137-145` 的
        // default 分支 → `JsonBlock`）。flutter_markdown 没有自定义块渲染出口，
        // 所以按块顺序追加在正文之后：原版这些块本来就排在正文块之后
        // （stream 顺序），且一版之内出现的未知块通常只有一块。
        for (final Map<String, dynamic> block in row.unknownBlocks)
          Padding(
            padding: const EdgeInsets.only(top: DshSpace.md),
            child: JsonPayloadBlock(payload: block),
          ),
        // 中止轮次的终止标记（原版 `AssistantMarkdown.tsx:152-154`）：
        // `{interrupted && … && <span className={css.stopped}>{t('message.stopped')}</span>}`。
        // 原版的显示条件是 `groupPart === undefined || 'response' || 没有非思考块`；
        // 我方一条 assistant 行就是整条消息（思考另成行），等价于 groupPart 为
        // undefined —— 条件恒成立，所以只要 interrupted 就画。
        if (row.interrupted) ...[
          // 标记是 `.body` 这个 flex 列的**末项**，与前面的块间隔 body 的 gap 16。
          if (row.text.isNotEmpty || row.unknownBlocks.isNotEmpty)
            const SizedBox(height: DshSpace.lg),
          _StoppedTag(pal: pal),
        ],
        if (row.running) ...[
          const SizedBox(height: DshSpace.md),
          const RepaintBoundary(child: _TypingDots()),
        ],
        // 本回合创建的任务卡片（原版 turn-tail 的 `schedule-created` 槽，
        // `dsh-client-ui-schedule/src/client/index.ts:247-290`）。
        // 只在轮末行出现；本回合没有 created 时 turnScheduleCard 为 null，
        // 按 `schedule-turn.ts:89-95` 整块不画。
        if (_showsTurnTail && turnScheduleCard != null) ...[
          const SizedBox(height: DshSpace.md),
          ScheduleCreateCard(
            pal: pal,
            model: turnScheduleCard!,
            frequencyOf: _scheduleFrequencyOf,
          ),
        ],
        // 动作行：只在**本轮收尾的那条**助手行上挂（见 [isTurnTail]）。
        //
        // 间距按原版实测链路算，不是照抄某一处 CSS：
        //   * turn-tail 是**独立的 flow 行**，紧跟在 response 行之后；
        //     `ChatView.module.css:95-98` 给「response 的下一行」设
        //     --dsh-chat-flow-gap: 12px，再由 :82-86 落成 margin-top: 12；
        //   * 行内的 `.actions` 再补 `margin-top: 4`（`TurnTailNodeView.module.css:7-12`，
        //     该文件注释明写「without tail content, the Chat flow's preceding-item
        //     offset supplies the other 16px」）。
        // 手机端把动作行放在同一行的 Column 里（没有独立的 flow 行），
        // 所以两者相加 = 12 + 4 = 16，才是与原版等价的正文→动作行距离。
        //
        // 注意 `AssistantMarkdown.module.css:83-88` 那条 `.actions{margin-top:16;
        // margin-left:-6}` 是**死 CSS**：AssistantMarkdown.tsx 全文从不使用
        // css.actions（只用到 css.root:149 / css.body:150 / css.stopped:154），
        // 且 CSS Modules 不跨文件生效（全仓无 composes）。真实值以
        // TurnTailNodeView.module.css:7-12 为准；左移 -6 两边一致。
        if (_showsTurnTail)
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Transform.translate(
              offset: const Offset(-6, 0),
              child: MessageActions(
                pal: pal,
                text: row.text,
                // 时间戳是**轮末时间**（原版 TurnTailNodeView.tsx:66 的
                // `time={closing.time} clock="end"`，一条 turn-tail 只有一个时刻），
                // 不是本行消息自己的时刻；拿不到就沿用行上的 message 时刻。
                timeMs: row.timeMs == null
                    ? null
                    : _tailClockMs,
                isAssistant: true,
                // 反馈按钮插在复制/分支之后（原版 `conversation.chat.assistant-actions`
                // 槽位就在这条动作行的尾部）。
                extra: feedback,
                // 用量入口排在内建动作之后、时间之前（原版
                // `MessageIconActions.tsx:85-87` 的 `endInfo = usageAction + clockEl`；
                // `:74-76` 只在 detailed 且 tokenUsage 存在时给）。
                // turnUsage == null 就是「本版不带这颗」—— **整块不画，绝不补 0**。
                usageAction: turnUsage == null
                    ? null
                    : TurnUsagePanel(usage: turnUsage!),
              ),
            ),
          ),
      ],
    );
  }

  /// 正文选区的上下文菜单：原版的两个默认项（复制 / 全选）+「引用文本」。
  ///
  /// 原版按钮文案 `quote.add`（`messageQuotes` 命名空间，`locales.ts:8`）与本仓
  /// `composer_quote.dart:127` 的 [quoteAddLabel] 同一个字符串；这里直接用它，
  /// 不另写一份。原版浮层只在选区非空时出现（`QuoteSelection.tsx:13-18`），
  /// 空选区时这里去掉该项、只留系统菜单。
  static Widget _quoteMenu(
    BuildContext context,
    EditableTextState state,
    void Function(String selected) onQuote, {
    required String source,
  }) {
    final selected = state.textEditingValue.selection.textInside(
      state.textEditingValue.text,
    );
    // 选区是渲染后的纯文本，而引用/复制要还原成 Markdown 结构（上游 rc.1 #10914）。
    // [source] 是这条正文的原始 Markdown（`ChatRow.text`，与 MarkdownBody 同源）。
    final String markdown = selectionToMarkdown(
      source: source,
      selection: selected,
    );
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: quoteMenuButtons(
        selected: selected,
        markdown: markdown,
        baseItems: state.contextMenuButtonItems,
        onQuote: onQuote,
        hide: state.hideToolbar,
      ),
    );
  }

  /// 选区菜单的按钮表（原版 `text-interaction.ts`：复制为 Markdown 与引用文本两条
  /// 命令并存，纯文本复制仍由系统菜单提供）。
  ///
  /// 抽成纯函数是为了可测：`EditableTextState` 的选区在 widget 测试里没法伪造，
  /// 但「拿到了什么文本」这条契约可以单独钉住。
  @visibleForTesting
  static List<ContextMenuButtonItem> quoteMenuButtons({
    required String selected,
    required String markdown,
    required List<ContextMenuButtonItem> baseItems,
    required void Function(String selected) onQuote,
    VoidCallback? hide,
  }) => <ContextMenuButtonItem>[
    ...baseItems,
    if (selected.trim().isNotEmpty) ...<ContextMenuButtonItem>[
      ContextMenuButtonItem(
        label: copyAsMarkdownLabel,
        onPressed: () {
          (hide ?? () {})();
          copySelection(copyText: markdown);
        },
      ),
      ContextMenuButtonItem(
        label: quoteAddLabel,
        onPressed: () {
          (hide ?? () {})();
          onQuote(markdown);
        },
      ),
    ],
  ];

  /// Markdown 样式表，逐条对照原版 `MarkdownText.module.css` 与
  /// `ui-theme/src/styles/gradient-shadow-text.css`（L65-183 的 `--dsw-font-markdown-*`）。
  ///
  /// 一处系统性差异必须记住：原版用 CSS margin，相邻块的外边距会**折叠**；
  /// flutter_markdown 不折叠，而是在每个块之间固定插 16px 的 `blockSpacing`
  /// （`builder.dart:751-758`），且块间距**无法**按块配置。
  /// 因此标题 padding 按原版字面值写 32/16（任务指定），实际落地会比原版
  /// 各多 16px；若改写成 16/0 则与相邻段落一致、但与 `hr` 等块差异更大。
  ///
  /// 同理，原版 `.markdown > *:first-child { margin-top: 0 }` /
  /// `:last-child { margin-bottom: 0 }`（MarkdownText.module.css:291-299）
  /// 是选择器级联，本库没有等价物：首块上边距与末块下边距只能各留一档。
  MarkdownStyleSheet _markdownStyle(BuildContext context, DshPalette pal) {
    // 正文轴（gradient-shadow-text.css:93）：`--dsw-font-markdown-base` =
    // 用户正文字号 / `calc(24px + content-delta)`。所有标题阶梯、表格、代码块
    // 都是这条轴的派生，所以必须先拿到 metrics 再逐档算。
    final ChatMetrics m = ChatMetricsScope.of(context);
    final double baseSize = m.size(14);
    final double baseLine = m.line(24);
    final TextStyle body = DshText.body.copyWith(
      color: pal.labelPrimary,
      fontSize: baseSize,
      height: baseLine / baseSize,
    );
    // 次级轴（:58-59）：表格与工具行走 secondary，基准 13/22。
    final double secSize = m.secondarySize(13);
    final double secLine = m.secondaryLine(22);
    // 代码轴（:63）：代码块字号 = 用户设置值，行高 `calc(19px + code-delta)`；
    // 行内代码是代码块 +1（:163 的 12px = 11 + 1），行高同一条 19+delta。
    // 注意这里必须走 codeSize()（+codeDelta），不能用 line()（+textDelta）：
    // 两条轴在原版是两个独立变量，代码字号改动不该被正文字号带偏。
    final double codeBlockLine = m.codeSize(19);
    final double inlineCodeSize = m.codeSize(12);
    return MarkdownStyleSheet(
      p: body,
      pPadding: EdgeInsets.zero,
      blockSpacing: 16,
      // 列表缩进 `padding-left: 18px`（MarkdownText.module.css:110-113），
      // 库默认 24 比原文宽 6px。
      // 标题阶梯（gradient-shadow-text.css:65-84）：h1 700 21/30、h2 700 19/28、
      // h3 700 18/26。原版是 w700 且比正文大得多，早先版本 22/19/17 + w600 偏软。
      // 块外间距 `margin: 32px 0 16px`（MarkdownText.module.css:18/23/28），
      // 早先版本 top 16 / bottom 4 偏挤；这里按原版字面值写，叠加 blockSpacing
      // 后的实际值见类注释。
      // 每一档都是「基准 + content-delta」：21/30、19/28、18/26（:65-84），
      // h4 是 600 var(--dsh-content-font-size)/calc(24px + delta)（:86），
      // h5/h6 复用 base-strong（:100），三者同值。
      h1: body.copyWith(
        fontSize: m.size(21),
        height: m.line(30) / m.size(21),
        fontWeight: FontWeight.w700,
      ),
      h1Padding: const EdgeInsets.only(top: 32, bottom: 16),
      h2: body.copyWith(
        fontSize: m.size(19),
        height: m.line(28) / m.size(19),
        fontWeight: FontWeight.w700,
      ),
      h2Padding: const EdgeInsets.only(top: 32, bottom: 16),
      h3: body.copyWith(
        fontSize: m.size(18),
        height: m.line(26) / m.size(18),
        fontWeight: FontWeight.w700,
      ),
      h3Padding: const EdgeInsets.only(top: 32, bottom: 16),
      // h4 是 600 var(--dsh-content-font-size)/calc(24px + delta)（:86）；h5/h6 复用
      // `--dsw-font-markdown-base-strong` = 600 同字号（:100，
      // 由 MarkdownText.module.css:36-39 挂到 h5/h6）。不写会落回 16px 兜底。
      h4: body.copyWith(fontWeight: FontWeight.w600),
      h5: body.copyWith(fontWeight: FontWeight.w600),
      h6: body.copyWith(fontWeight: FontWeight.w600),
      em: body.copyWith(fontStyle: FontStyle.italic),
      strong: body.copyWith(fontWeight: FontWeight.w600),
      del: body.copyWith(decoration: TextDecoration.lineThrough),
      // 行内代码：`--dsw-font-markdown-code` = 12/19 等宽（gradient-shadow-text.css:163），
      // 底色 `--dsw-alias-markdown-inline-code`：亮 = rgb(250,250,250)
      // （design-platform.css:49/270），暗 = rgb(41,41,41)（同文件 L53/422）。
      // 原版另有 0.5px border-l1 描边、8px 圆角、左右 5px padding
      // （MarkdownText.module.css:171-182）——TextStyle 表达不了描边/圆角/内边距，
      // 换成自绘 Widget 会把同一段落切成多个文本节点、破坏跨行内代码的选区与换行，
      // 这里只保留底色与字号，其余留作已知差异。
      code: DshText.code.copyWith(
        // `calc(12px + var(--dsh-code-font-delta))` / `calc(19px + delta)`（:163）。
        fontSize: inlineCodeSize,
        height: codeBlockLine / inlineCodeSize,
        color: pal.labelPrimary,
        backgroundColor: pal.dark
            ? const Color(0xFF292929) // design-platform.css:53
            : const Color(0xFFFAFAFA), // design-platform.css:49
      ),
      codeblockDecoration: BoxDecoration(
        // `--dsw-alias-markdown-code-block`：亮 neutral-bluish-50（design-platform.css:267），
        // 暗 neutral-bluish-900（同文件 L419）。
        color: pal.dark ? DshColors.nb900 : DshColors.nb50,
        // 圆角 `--dsw-radius-lg` = 16（CodeBlock.module.css:6/17，radius-lg 见 base.css:21）。
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      // 代码块内边距 16（CodeBlock.module.css:80 的 `pre { padding: 16px }`）。
      // 正文 11/19 由 `_assistant` 里的 syntaxHighlighter 单独给，见 _codeBlockStyle。
      codeblockPadding: const EdgeInsets.all(16),
      // 引用块：`border-left: 2px solid label-caption` + `padding-left: 14px`
      // （MarkdownText.module.css:159-163）。早先是 3px nb200/nb700 + 12，
      // 颜色与粗细都不对：原版用 caption 档而不是边框色阶。
      blockquoteDecoration: BoxDecoration(
        border: Border(left: BorderSide(color: pal.labelCaption, width: 2)),
      ),
      blockquotePadding: const EdgeInsets.only(left: 14),
      // li::marker 用 label-secondary（MarkdownText.module.css:123-126）。
      // 列表项间距做不成原版的 6px（`li:not(:first-child) { margin-top: 6px }`，
      // 同文件 L115-117）：本库的块间距是全局常量 blockSpacing（16），
      // 没有按块类型覆盖的出口，paddingBuilders 也只能加不能减。保持 16 并记录差异。
      listBullet: body.copyWith(color: pal.labelSecondary),
      // 链接色 `--dsw-alias-link`（design-platform.css:264 亮 = deepseek-500 /
      // L416 暗 = deepseek-400），与 businessPrimary 同值；原版再加
      // `font-weight: 500`（MarkdownText.module.css:64）。
      a: body.copyWith(color: pal.businessPrimary, fontWeight: FontWeight.w500),
      // 分隔线：`height: 0.5px; background: border-l2`（MarkdownText.module.css:151-157），
      // 上下 `margin: 32px 0` 由 _assistant 的 paddingBuilders 补，见 _HrPadding。
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      // 表格：无外框、无竖线，只有横向细线（MarkdownText.module.css:258-276
      // 只给 th/td 加 border-bottom；表头首行多一条 border-l3）。
      tableBorder: TableBorder(
        horizontalInside: BorderSide(color: pal.borderL2, width: 0.5),
        top: BorderSide(color: pal.borderL3, width: 0.5),
        bottom: BorderSide(color: pal.borderL3, width: 0.5),
      ),
      // 单元格 10px 16px（MarkdownText.module.css:260/271）。
      tableCellsPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      // 表头 `--dsw-font-markdown-table-head` = 500 13/22（gradient-shadow-text.css:128）；
      // 正文 `--dsw-font-markdown-table` = 400 13/22（同文件 L121），均 label-primary。
      // 表格走**次级轴**不是正文轴（:121/:128）：字号 `--dsh-content-font-size-secondary`、
      // 行高 `calc(22px + secondary-delta)`。
      tableHead: DshText.secondary.copyWith(
        fontSize: secSize,
        height: secLine / secSize,
        fontWeight: FontWeight.w500,
        color: pal.labelPrimary,
      ),
      tableBody: DshText.secondary.copyWith(
        fontSize: secSize,
        height: secLine / secSize,
        color: pal.labelPrimary,
      ),
      // 原版 th/td 都是 `text-align: start`（MarkdownText.module.css:259）。
      tableHeadAlign: TextAlign.start,
    );
  }

  /// 代码块正文字体：`--dsw-font-markdown-code-block` = 11/19 等宽
  /// （gradient-shadow-text.css:170）。行内代码是 12/19，两者不能共用同一个
  /// `styleSheet.code`，所以代码块走 syntaxHighlighter 单独覆盖。
  TextStyle _codeBlockStyle(DshPalette pal, ChatMetrics metrics) => TextStyle(
        fontFamily: DshFonts.code,
        // `--dsw-font-markdown-code-block`：字号直接取用户设置值
        // （`var(--dsh-code-font-size, 11px)`），行高 `calc(19px + code-delta)`（:170）。
        fontSize: metrics.codeSize(11),
        height: metrics.codeSize(19) / metrics.codeSize(11),
        color: pal.labelPrimary,
      );

  // ---------------------------------------------------------------- 思考

  Widget _reasoning(BuildContext context, DshPalette pal) {
    if (row.reasoning.isEmpty) return const SizedBox.shrink();
    return _ReasoningTile(row: row, pal: pal);
  }

  // ---------------------------------------------------------------- 工具

  Widget _tool(BuildContext context, DshPalette pal) {
    // 原版工具行是 24px 可展开摘要（`ToolRow.tsx` + `DisclosureRow.module.css`）：
    // 16 图标位 + 6 gap + 标题 13/24 + 2×2 圆点 + 摘要，无底部边框。
    // 早期实现在 chat_row 里内联了个 33px + 分隔线的版本，圆点/展开/参数全缺，
    // 已挪到独立的 tool_row.dart。
    final String name = row.toolName ?? '';
    final bool settled = !row.running;
    // 三张专属卡按工具名分流（原版是 keyed toolview 注册表：
    // `web-row.tsx:51-54`、`read-image-row.tsx:55-62`、`ask-question-row.tsx:375-384`）。
    // 卡模型判不出就**整卡放弃**、退回通用工具行（原版各 model 的 null 语义），
    // 所以这里不用 if/else 串联，而是逐个 try、第一个认领的胜出。
    //
    // 数据全取行上的结构化字段：`row.toolContent` / `row.toolMeta` /
    // `row.toolErrorCode`（原版 `ToolResultNode.content/meta/error?.code`，
    // `records.ts:179-182`、`conversation-nodes/tool.ts:112-115`）。
    // **不读 data.result.meta**：那是本内核信封自造的形状，与原版 data 根不同源。
    if (settled && !row.failed && name == 'read_image') {
      final ReadImageCardModel? image = readImageCardModel(
        toolName: name,
        argsJson: row.toolArgs ?? '',
        isError: row.failed,
        settled: settled,
        content: row.toolContent,
        meta: row.toolMeta,
      );
      if (image != null) return ReadImageCard(pal: pal, model: image);
    }
    // rc2 的程序调用（A8/A10/A34）：`run_code` / `cua_run_code` 走源码行 +
    // 子调用头行（原版 `ToolCallTree.tsx:205-210` 的 `classifyTool(name) === 'code'`）。
    // 头行标题按子调用共享的活动命名；子调用 >24 时先列 20 条（A9）。
    if (isProgramCallTool(name)) {
      return _programCall(pal);
    }
    if (name == 'ask_user_question' || name == 'ask_question') {
      final model = askRowModel(
        argsJson: row.toolArgs ?? '',
        resultText: row.toolResult,
        running: row.running,
        failed: row.failed,
        errorCode: row.toolErrorCode,
      );
      if (model.transcript != null) {
        return AskQuestionCard(pal: pal, card: model.transcript!);
      }
    }
    if (settled && !row.failed &&
        (name == 'web_search' ||
            name == 'web_fetch' ||
            name == 'image_search')) {
      final WebCardModel? web = webCardModel(
        toolName: name,
        argsJson: row.toolArgs ?? '',
        isError: row.failed,
        settled: settled,
        meta: row.toolMeta,
      );
      if (web != null) return WebCard(pal: pal, model: web);
    }
    return ToolRowView(
      pal: pal,
      name: name,
      args: row.toolArgs,
      result: row.toolResult,
      diffs: row.diffs,
      isError: row.failed,
      running: row.running,
      // 宿主回调原样下行：工具行只决定「摘要是不是一条可点的路径」，
      // 真正打开哪儿由宿主定（原版同款分工）。
      onOpenFile: onOpenFile,
    );
  }

  /// 头行的参数摘要：参数 JSON 的第一行非空文本，没有参数时退回结果首行
  /// （与通用工具行的 `_summary` 同口径，`tool_row.dart:217-227`）。
  String _toolSummaryOf(String? args, String? result) {
    final String raw = (args?.trim().isNotEmpty ?? false)
        ? args!
        : (result ?? '');
    for (final String line in raw.split('\n')) {
      final String text = line.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  /// 程序调用行（原版 `ProgramCallBranch`，`ToolCallTree.tsx:124-210`）：
  /// 头行（活动标题 + ×N + 描述 + 失败/停止尾）+ 展开体（源码行 + 子调用列表）。
  Widget _programCall(DshPalette pal) {
    final String name = row.toolName ?? '';
    final List<String> names = subCallNamesOf(row.toolArgs);
    final String description = _toolSummaryOf(row.toolArgs, row.toolResult);
    final String phase = row.failed
        ? 'error'
        : row.running
            ? 'running'
            : 'ok';
    // 源码行（原版 `SourceCodeRow`，`source-code-row.tsx:11-30`）：标题
    // 「源代码」（`tool.title.code`，rc2 由「代码」改名）；正文与输出沿用通用
    // 工具行的「参数 / 结果」两块。
    final Widget source = ToolRowView(
      pal: pal,
      name: name,
      args: row.toolArgs,
      result: row.toolResult,
      isError: row.failed,
      running: row.running,
      onOpenFile: onOpenFile,
    );
    Widget body() {
      if (names.isEmpty) return source;
      return Padding(
        padding: const EdgeInsets.only(left: 22, top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            source,
            const SizedBox(height: 4),
            // 原版 `SubCallList` 只渲染子调用行；本端没有逐条子调用行（内核把子调用
            // 写成同级 tool/call 事件），所以这里按名字列出一行一条占位，
            // 保留「显示更多（已折叠 N 项）」的分页行为（A9）。
            SubCallList(
              total: names.length,
              builder: (int i) => Text(
                names[i],
                style: DshText.secondary.copyWith(
                  fontSize: 13,
                  color: pal.labelTertiary,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return ProgramCallRow(
      toolName: name,
      description: description,
      phase: phase,
      subCallNames: names,
      open: programCallsForcedOpen ? true : null,
      collapsible: !programCallsForcedOpen,
      body: body(),
    );
  }

  // ---------------------------------------------------------------- 提示/失败

  Widget _notice(BuildContext context, DshPalette pal) {
    // 提示行走次级轴（与 MessageItem.module.css:24-25 的 referenceSummary /
    // :274-275 的 turnErrorRow 同口径：secondary + `calc(18px + secondary-delta)`
    // 或 `calc(20px + secondary-delta)`）。这里取 20 行高那一档。
    final ChatMetrics m = ChatMetricsScope.of(context);
    final double size = m.secondarySize(13);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Text(
        row.text,
        style: DshText.secondary.copyWith(
          color: pal.labelTertiary,
          fontSize: size,
          height: m.secondaryLine(20) / size,
        ),
      ),
    );
  }

  Widget _failure(BuildContext context, DshPalette pal) {
    // 错误行：浅红底 + 红色 0.5px 描边，与原版的 turn-error 行观感一致。
    final ChatMetrics m = ChatMetricsScope.of(context);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: DshColors.error.withValues(alpha: pal.dark ? 0.14 : 0.08),
        borderRadius: BorderRadius.circular(DshRadius.sm),
        border: Border.all(
          color: DshColors.error.withValues(alpha: 0.24),
          width: 0.5,
        ),
      ),
      child: Text(
        row.text,
        // 失败行同 turnErrorRow：次级轴 + `calc(20px + secondary-delta)`
        // （MessageItem.module.css:268-276）。
        style: DshText.secondary.copyWith(
          color: DshColors.error,
          fontSize: m.secondarySize(13),
          height: m.secondaryLine(20) / m.secondarySize(13),
        ),
      ),
    );
  }
}

/// 正文里的链接分流（原版 `MarkdownDelegateProvider` 的那两个回调）。
///
/// 原版把目的地分成两类，判定规则写在 `ui-primitives/src/markdown/` 里：
///   * `file-link.ts:23-45` 的 `parseFileLink` —— 先按「显式文件路径」前缀认
///     （`/`、`\`、`./`、`../`、盘符，`:8-10`），然后**排除**能当绝对 URL 解析的
///     目的地（`:35`），再解 `#L12` / `:12` 行号后缀（`:36-44`）；
///   * 其余交给 `renderSafeLink`，只有 `http:` / `https:` 走
///     `openExternalLink`（`render.tsx:596-625` 的 MarkdownAnchor），其它协议
///     （`javascript:`/`data:`/`blob:` 等）在 `sanitizeUrl` 里被清空成纯文本
///     （`render.tsx:55-72`）。
///
/// 手机端两支的落点：
///   * http(s) → 系统浏览器（原版默认走侧栏浏览器，没有侧栏的移动端只能起
///     ACTION_VIEW；`apply.ts:283-289` 的 fallback 本来就是 `window.open`）；
///   * 本地路径 → `FilePreviewPage`（对应原版 `openFile`，它最终把文件开在
///     右侧栏，`apply.ts:274-281`）。相对路径按当前会话工作目录解析
///     （原版 `resolveWorkspacePath(current ?? undefined, path)`，`apply.ts:277`
///     与 `util-workspace-path/src/index.ts:27-34`）。
///   * 其余协议与解析失败：不做任何动作（原版这时候链接根本不是可点元素）。
void _onTapMarkdownLink(BuildContext context, String? href, {DshClient? client}) {
  if (href == null || href.isEmpty) return;
  final FileLinkParts? fileLink = parseFileLink(href);
  if (fileLink != null) {
    _openLocalFile(context, fileLink, client: client);
    return;
  }
  final Uri? uri = Uri.tryParse(href);
  if (uri == null) return;
  if (uri.scheme != 'http' && uri.scheme != 'https') return;
  // 原版 `window.open(url, '_blank', 'noopener,noreferrer')` 失败也不提示
  // （apply.ts:287 没有 catch，浏览器抛的错用户看不到），这里同样不造文案。
  unawaited(launchUrl(uri, mode: LaunchMode.externalApplication).catchError(
    (Object _) => false,
  ));
}

/// 用户消息里的一个附件块（原版 `UserContent` 的附件行 `UserContent.tsx:23-46`）。
///
/// 数据是 `session/prompt` 里那个块的 `attachment` 引用：
///   * image：`{attachmentId, mediaType, bytes, width, height, name?}`
///   * file ：`{attachmentId, name?, bytes}`
/// 图片按 `attachmentId` 异步取字节（`DshClient.loadAttachment` → 内核
/// `session/attachment`）画**真实缩略图**；取不到（旧会话 / 附件被清理 / 内核
/// 不支持）回退成图标占位 —— 1.9.16 真机上看到的「图片气泡是坏的」就是这里
/// 此前只画图标的结果。
/// 文件名与尺寸取回执里的值，缺失就不编造（回落 `附件`）。
class UserAttachmentChip extends StatefulWidget {
  const UserAttachmentChip({
    super.key,
    required this.item,
    required this.metrics,
    this.client,
    this.loader,
  });

  final Map<String, dynamic> item;
  final ChatMetrics metrics;

  /// 取附件字节用的客户端；null（宿主没给）时只画占位。
  final DshClient? client;

  /// 测试注入的取数口；缺省用 [client] 的 loadAttachment。
  final Future<List<int>?> Function(String attachmentId)? loader;

  @override
  State<UserAttachmentChip> createState() => _UserAttachmentChipState();
}

/// 本进程里**已经拿在手上**的图片字节（发送前预览用的原图），等第一次要画缩略图
/// 时才搬进 [_attachmentThumbCache]。由 [seedAttachmentThumb] 写入。
/// 附件缩略图缓存的上限（审计 #30：进程级 `final Map` 按 attachmentId 永久保留
/// `Uint8List`，长会话里每张图都常驻内存）。
///
/// 条目数 32 + 总字节 8 MiB 双上限：缩略图不需要原图分辨率，超限按 LRU 淘汰最旧。
const int kAttachmentThumbMaxEntries = 32;
const int kAttachmentThumbMaxBytes = 8 * 1024 * 1024;

/// 一个带容量上限的 LRU 表（按插入/命中顺序淘汰最旧）。
class _BoundedBytesCache {
  _BoundedBytesCache({required this.maxEntries, required this.maxBytes});

  final int maxEntries;
  final int maxBytes;
  final Map<String, Uint8List?> _items = <String, Uint8List?>{};

  Iterable<String> get keys => _items.keys;
  int get length => _items.length;

  bool containsKey(String key) => _items.containsKey(key);

  Uint8List? operator [](String key) {
    if (!_items.containsKey(key)) return null;
    // 命中即提到最近（LRU 语义）。
    final Uint8List? v = _items.remove(key);
    _items[key] = v;
    return v;
  }

  void operator []=(String key, Uint8List? value) {
    _items.remove(key);
    _items[key] = value;
    _evict();
  }

  void remove(String key) => _items.remove(key);

  void clear() => _items.clear();

  int get totalBytes {
    var sum = 0;
    for (final Uint8List? v in _items.values) {
      sum += v?.length ?? 0;
    }
    return sum;
  }

  void _evict() {
    while (_items.isNotEmpty &&
        (_items.length > maxEntries || totalBytes > maxBytes)) {
      _items.remove(_items.keys.first);
    }
  }
}

final _BoundedBytesCache _attachmentSeedBytes = _BoundedBytesCache(
  maxEntries: kAttachmentThumbMaxEntries,
  maxBytes: kAttachmentThumbMaxBytes,
);

/// 登记一份「已经拿到了」的附件字节（上传前的原图）。
///
/// 用途：发送后气泡里要画缩略图（服务端事件带回来的只有 attachmentId 与字节数），
/// 而这份原图本来就在本进程里 —— 登记后 [UserAttachmentChip] 直接命中，
/// 不再为同一次上传多打一次 `session/attachment`。
void seedAttachmentThumb(String attachmentId, Uint8List bytes) {
  if (attachmentId.isEmpty || bytes.isEmpty) return;
  // 两张表都写：一张给「点开看原图」，一张给气泡缩略图直接命中。
  // 抽取到上传时刻（而不是 build 里搬运）就避免了渲染期副作用。
  _attachmentSeedBytes[attachmentId] = bytes;
  _attachmentThumbCache[attachmentId] = bytes;
}

/// attachmentId -> 已取到的图片字节（null = 取失败 / 没有可取的）。
///
/// 进程级 LRU 缓存（**有界**，见 [kAttachmentThumbMaxEntries] / [kAttachmentThumbMaxBytes]）：
/// 同一会话滚上滚下、每帧重建都不再请求；超出容量按最久未用淘汰。
/// 测试钩子：清空两张表。
void clearAttachmentThumbCache() {
  _attachmentSeedBytes.clear();
  _attachmentThumbCache.clear();
}

/// 测试钩子：当前缩略图缓存条目数。
int get attachmentThumbCacheLength => _attachmentThumbCache.length;

/// 测试钩子：当前缩略图缓存总字节。
int get attachmentThumbCacheBytes => _attachmentThumbCache.totalBytes;

/// 测试钩子：该 id 是否在缩略图缓存里。
bool hasAttachmentThumb(String id) => _attachmentThumbCache.containsKey(id);

/// 测试钩子：按 LRU 语义读一条（命中会把条目提到最近）。
Uint8List? attachmentThumbForTest(String id) => _attachmentThumbCache[id];

final _BoundedBytesCache _attachmentThumbCache = _BoundedBytesCache(
  maxEntries: kAttachmentThumbMaxEntries,
  maxBytes: kAttachmentThumbMaxBytes,
);

/// 正在取的 id -> 正在进行的取图任务：同一批 chip 不会对同一个附件各发一次请求，
/// 点开时也可以等待这一份（而不是再请求一遍）。
final Map<String, Future<void>> _attachmentThumbInflight = <String, Future<void>>{};

class _UserAttachmentChipState extends State<UserAttachmentChip> {
  /// 这个块的 attachmentId（取不到就是空串，直接画占位）。
  ///
  /// 两种形状都认：
  ///   * `send()` 的本地乐观行给的是 wire 形状 `{type, attachment:{attachmentId,…}}`；
  ///   * 服务端回放经 `splitUserContent` 拆出来的是 `{type, image:{attachment}}` /
  ///     `{type, file:attachment}`（原版 `UserContentAttachment`）。
  String get _attachmentId {
    final Object? a = widget.item['attachment'] ??
        (widget.item['image'] is Map
            ? (widget.item['image'] as Map)['attachment']
            : null) ??
        widget.item['file'];
    if (a is! Map) return '';
    final Object? id = a['attachmentId'];
    return id is String ? id : '';
  }

  /// 回执里的引用本体（`{attachmentId, bytes, name?, …}`），空表则表示没有。
  Map<String, dynamic> get _ref {
    final Object? a = widget.item['attachment'] ??
        (widget.item['image'] is Map
            ? (widget.item['image'] as Map)['attachment']
            : null) ??
        widget.item['file'];
    return a is Map ? Map<String, dynamic>.from(a) : const <String, dynamic>{};
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics metrics = widget.metrics;
    final Map<String, dynamic> ref = _ref;
    final String name = ref['name'] as String? ?? '';
    final int? bytes = (ref['bytes'] as num?)?.toInt();
    final TextStyle small = DshText.body.copyWith(
      fontSize: metrics.size(13),
      height: metrics.line(18) / metrics.size(13),
      color: pal.labelSecondary,
    );
    if (widget.item['type'] == 'image') {
      final Widget image = Container(
        key: const ValueKey<String>('user-attachment-image'),
        width: 64,
        height: 64,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: pal.inputMajor,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(color: pal.borderL2, width: 0.5),
        ),
        child: _thumb(pal),
      );
      return Semantics(
        button: true,
        label: name.isEmpty ? '查看原图' : '查看原图：$name',
        child: GestureDetector(
          key: const ValueKey<String>('user-attachment-open'),
          behavior: HitTestBehavior.opaque,
          onTap: () {
            unawaited(_openPreview());
          },
          child: image,
        ),
      );
    }
    return Container(
      key: const ValueKey<String>('user-attachment-file'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL2, width: 0.5),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.insert_drive_file_outlined, size: 16, color: pal.labelTertiary),
          const SizedBox(width: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(
              name.isEmpty ? '附件' : name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: small,
            ),
          ),
          if (bytes != null) ...<Widget>[
            const SizedBox(width: 6),
            Text(fileSizeText(bytes), style: small), // 见 composer_attachments.dart
          ],
        ],
      ),
    );
  }

  /// 缩略图：有缓存字节就画图（坏图也回退占位）；没有就发一次请求。
  Widget _thumb(DshPalette pal) {
    final Widget placeholder =
        Icon(Icons.image_outlined, size: 22, color: pal.labelTertiary);
    final String id = _attachmentId;
    if (id.isEmpty) return placeholder;
    // 刚上传完的那条消息，本进程里已经有原图字节（见 seedAttachmentThumb），
    // 直接补进缓存：发送后即时能画出缩略图，不必为同一次上传再请求一遍内核。
    // 只读命中：不在 build 里写缓存（审计 #30 的副作用项）。种子在上传时就搬进
    // 缩略图缓存（见 seedAttachmentThumb）。
    if (_attachmentThumbCache.containsKey(id)) {
      final Uint8List? data = _attachmentThumbCache[id];
      if (data == null || data.isEmpty) return placeholder;
      return Image.memory(
        data,
        key: const ValueKey<String>('user-attachment-thumb'),
        width: 64,
        height: 64,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (BuildContext _, Object error, StackTrace? stack) => placeholder,
      );
    }
    if (!_attachmentThumbInflight.containsKey(id)) {
      unawaited(_load(id));
    }
    return placeholder;
  }

  /// 点开缩略图：缓存字节（含刚上传的种子）优先；未取到就等同一个取图任务，
  /// 成功后用 [showImageLightbox] 压全屏原图（与工具有图卡片同一预览组件）。
  Future<void> _openPreview() async {
    final String id = _attachmentId;
    if (id.isEmpty) return;
    Uint8List? bytes = _attachmentThumbCache[id] ?? _attachmentSeedBytes[id];
    if (bytes == null || bytes.isEmpty) {
      await _load(id);
      if (!mounted) return;
      bytes = _attachmentThumbCache[id];
    }
    if (!mounted || bytes == null || bytes.isEmpty) return;
    final String raw = _ref['name'] as String? ?? '';
    final String name = raw.trim().isEmpty ? '图片' : raw.trim();
    await showImageLightbox(context, src: MemoryImage(bytes), alt: name);
  }

  Future<void> _load(String id) async {
    final Future<void>? running = _attachmentThumbInflight[id];
    if (running != null) {
      await running;
      return;
    }
    final Future<void> future = _fetchThumb(id);
    _attachmentThumbInflight[id] = future;
    try {
      await future;
    } finally {
      if (identical(_attachmentThumbInflight[id], future)) {
        _attachmentThumbInflight.remove(id);
      }
    }
  }

  Future<void> _fetchThumb(String id) async {
    List<int>? bytes;
    try {
      final Future<List<int>?> Function(String)? loader = widget.loader;
      if (loader != null) {
        bytes = await loader(id);
      } else {
        final DshClient? c = widget.client;
        if (c != null) {
          final ({Map<String, dynamic> attachment, List<int> bytes})? got =
              await c.loadAttachment(_ref);
          bytes = got?.bytes;
        }
      }
    } catch (_) {
      bytes = null;
    }
    _attachmentThumbCache[id] =
        (bytes == null || bytes.isEmpty) ? null : Uint8List.fromList(bytes);
    if (mounted) setState(() {});
  }
}

/// 打开正文里的本地文件链接（原版 openFile → 右侧栏文件预览；
/// 手机端没有侧栏，落成整页的 [FilePreviewPage]，与右侧栏点文件同一落地页）。
///
/// 原版的行号（`#L12` / `:12` 后缀）会作为导航参数交给侧栏
/// （`apply.ts:278-279` 的 `openResource(url, {params: {line}})`），
/// 本机同样把它交给 [FilePreviewPage] 的 `line`。
void _openLocalFile(BuildContext context, FileLinkParts link, {DshClient? client}) {
  if (client == null) return;
  final String resolved = resolveWorkspacePath(client.currentWorkspacePath, link.path);
  openFilePreview(context, client, resolved, line: link.line);
}

/// 打开一份文件预览（原版 `openFile(path, {line})` 在手机端的落地）。
///
/// 原版把文件开在**右侧栏**（`apply.ts:274-281`）：相对路径先按当前会话工作目录
/// 解析（`resolveWorkspacePath(workingDirectory, path)`），行号作为**导航参数**
/// 而不是地址的一部分（同一个文件在开头和在 400 行是同一份内容，tab 被复用、
/// 只被告知要落到哪），1 起算，缺席 = 文件开头（`slots.ts:54-57`）。
/// 手机端没有侧栏，落成整页的 [FilePreviewPage]，与右侧栏点文件同一落地页。
///
/// [path] 应是**绝对路径**；相对路径会按 [DshClient.currentWorkspacePath] 解析。
void openFilePreview(BuildContext context, DshClient client, String path,
    {int? line}) {
  final String resolved = resolveWorkspacePath(client.currentWorkspacePath, path);
  final String name =
      resolved.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty).lastOrNull ??
          resolved;
  // 在 push 之前把调色板取出来：路由 builder 可能在父树销毁之后才运行，
  // 那时再读 Theme.of(context) 会抛。
  final DshPalette pal = DshPalette.of(context);
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => FilePreviewPage(
        pal: pal,
        client: client,
        path: resolved,
        name: name,
        line: line,
      ),
    ),
  );
}

/// 本地文件链接的解析结果（原版 `parseFileLink` 的返回：`{path, line?}`）。
class FileLinkParts {
  const FileLinkParts({required this.path, this.line});

  /// 绝对路径，或相对当前工作目录的路径（解码后的原文）。
  final String path;

  /// 首个要定位到的行号；没写行号时为 null（原版 `options.line`）。
  final int? line;
}

/// 原版 `ui-primitives/src/markdown/file-link.ts` 的 `parseFileLink` 逐条移植。
///
/// 规则按原版顺序照抄，不自己发明：
///   1. `#` 之后（fragment）不进路径；
///   2. 带 `?` 的一律不是文件链接（`:26`）；
///   3. 一次 `decodeURIComponent`（`:28-33`，失败即放弃）；
///   4. 空串或含控制字符放弃（`:34`）；
///   5. 不是显式文件路径、但能当绝对 URL 解析 → 不是文件链接（`:35`）；
///   6. 行号后缀 `:12` / `:12:3` / `:12-14`（`:36-37`），或 `#L12` / `#L12-L14`
///      （`:39`）；非法行号只丢行号、文件仍打开（`:43`）。
FileLinkParts? parseFileLink(String value) {
  final int hash = value.indexOf('#');
  final String destination = hash < 0 ? value : value.substring(0, hash);
  if (destination.contains('?')) return null;
  String path;
  try {
    path = Uri.decodeComponent(destination);
  } catch (_) {
    return null;
  }
  if (path.isEmpty) return null;
  if (RegExp(r'[\u0000-\u001f\u007f]').hasMatch(path)) return null;
  // 原版 `URL.canParse(path)`：能当绝对 URL 解析、又不是显式文件路径的，
  // 一律不是文件链接（`https://…`、`mailto:…` 等）。
  if (!_isExplicitFilePath(path) && _canParseAsUrl(path)) return null;
  final RegExpMatch? suffix =
      hash < 0 ? RegExp(r':(\d+)(?::\d+|-\d+)?$').firstMatch(destination) : null;
  if (suffix != null) path = path.substring(0, path.length - suffix.group(0)!.length);
  if (path.isEmpty) return null;
  final RegExpMatch? match = suffix ??
      (hash < 0 ? null : RegExp(r'^L(\d+)(?:-L(\d+))?$').firstMatch(value.substring(hash + 1)));
  if (match == null) return FileLinkParts(path: path);
  final int? line = int.tryParse(match.group(1) ?? '');
  if (line == null || line < 1) return FileLinkParts(path: path);
  return FileLinkParts(path: path, line: line);
}

/// 原版 `URL.canParse(value)`：字符串能否当绝对 URL 解析（`file-link.ts:35`）。
///
/// Dart 的 `Uri.tryParse` 比 `new URL()` 宽松（不带 scheme 的相对串也算），
/// 所以额外要求 scheme 存在并且「带 scheme 时不会是纯路径」。
bool _canParseAsUrl(String value) {
  final Uri? uri = Uri.tryParse(value);
  if (uri == null) return false;
  if (uri.scheme.isEmpty) return false;
  // 单字母 scheme 是盘符写法（`c:/x`），那是文件路径不是 URL。
  if (uri.scheme.length == 1) return false;
  return true;
}

/// 原版 `file-link.ts:8-10` 的 `isExplicitFilePath`：
/// `/`、`\`、`./`、`../`、盘符开头的目的地一定是文件路径。
bool _isExplicitFilePath(String value) =>
    RegExp(r'^(?:[\\/]|\.{1,2}[\\/]|[a-z]:[\\/])', caseSensitive: false)
        .hasMatch(value);

/// 原版 `util-workspace-path/src/index.ts:17-19` 的 `isAbsoluteWorkspacePath`
/// 与 `:27-34` 的 `resolveWorkspacePath`：相对路径拼到会话工作目录，
/// 绝对路径原样返回；分隔符跟随工作目录本身的写法。
String resolveWorkspacePath(String? cwd, String path) {
  final bool absolute = path.startsWith('/') ||
      RegExp(r'^[A-Za-z]:[/\\]').hasMatch(path) ||
      path.startsWith('\\\\');
  if (absolute) return path;
  if (cwd == null || cwd.isEmpty) return path;
  final String separator = cwd.contains('\\') ? '\\' : '/';
  final String base = cwd.replaceAll(RegExp(r'[/\\]+$'), '');
  final String relative = path.replaceAll(RegExp(r'^(?:\.?[/\\])+'), '');
  return '$base$separator$relative';
}

/// 原版 `AssistantMarkdown.module.css:70-81` 的 `.stopped`：
/// 安静的行内标签、无动画 —— 6px 左右内边距、radius-sm、互动悬停底色、
/// label-tertiary 字色、固定 11/18（与 small/code 两个档同口径，
/// 不跟着正文字号轴缩放，否则 12px 下限时只剩 9px 会难认）。
class _StoppedTag extends StatelessWidget {
  const _StoppedTag({required this.pal});

  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: pal.interactiveHover,
        borderRadius: BorderRadius.circular(DshRadius.sm),
      ),
      child: Text(
        kMessageStopped,
        style: TextStyle(
          color: pal.labelTertiary,
          fontSize: 11,
          height: 18 / 11,
        ),
      ),
    );
  }
}

/// `message.stopped`（`ui-chat/src/client/locale.ts:184`，中文值逐字照抄）。
const String kMessageStopped = '已停止';

/// 未知内容块的 JSON 兜底（原版 `ui-primitives/src/markdown/JsonBlock.tsx`）。
///
/// 原版行为：可折叠的 `▸/▾ 标题` + 展开后的 `<pre>` JSON。这里照抄：
///   * 默认折叠（`defaultOpen = false`，JsonBlock.tsx:15）；
///   * 正文 = `JSON.stringify(payload, null, 2)`，失败回落 `String(payload)`
///     （:19-25）；
///   * 超过 20000 字符截断并追加 `json.truncated` 文案（:6、:26）；
///   * 样式（`JsonBlock.module.css`）：root 上下 4；toggle 12/18、
///     label-secondary、padding 2/6、radius-sm；body 上 4、padding 8、
///     max-height 200 可滚、markdown-code-block 底色、border-l1 0.5 描边、
///     radius-lg、等宽 11/16、label-primary。
class JsonPayloadBlock extends StatefulWidget {
  const JsonPayloadBlock({super.key, required this.payload});

  final Map<String, dynamic> payload;

  @override
  State<JsonPayloadBlock> createState() => _JsonPayloadBlockState();
}

class _JsonPayloadBlockState extends State<JsonPayloadBlock> {
  /// 原版 `MAX_CHARS = 20_000`（JsonBlock.tsx:6）。
  static const int _kMaxChars = 20000;

  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // toggle：`font-size: 12px; line-height: 18px; padding: 2px 6px;
        // color: label-secondary`（JsonBlock.module.css:5-14）。
        // 这两档是**固定 px**、不骑正文字号轴 —— 与原版 `.stopped` 的 11/18 同理，
        // 所以这里刻意不读 ChatMetrics。
        GestureDetector(
          onTap: () => setState(() => _open = !_open),
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Text(
              '${_open ? '▾' : '▸'} $kMessageUnknownBlock',
              style: TextStyle(
                color: pal.labelSecondary,
                fontSize: 12,
                height: 18 / 12,
              ),
            ),
          ),
        ),
        if (_open)
          // body：`margin: 4px 0 0; padding: 8px; max-height: 200px;
          // overflow: auto`，底色 markdown-code-block（亮 nb50 / 暗 nb900），
          // 0.5 描边 border-l1，radius-lg，等宽 11/16（JsonBlock.module.css:22-34）。
          Container(
            constraints: const BoxConstraints(maxHeight: 200),
            margin: const EdgeInsets.only(top: 4),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: pal.dark ? DshColors.nb900 : DshColors.nb50,
              borderRadius: BorderRadius.circular(DshRadius.lg),
              border: Border.all(color: pal.borderL1, width: 0.5),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                _body(),
                style: TextStyle(
                  fontFamily: DshFonts.code,
                  fontSize: 11,
                  height: 16 / 11,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 原版 `body`：只在展开时算；超上限截断并追加 `json.truncated`。
  String _body() {
    String text;
    try {
      text = const JsonEncoder.withIndent('  ').convert(widget.payload);
    } catch (_) {
      text = widget.payload.toString();
    }
    if (text.length <= _kMaxChars) return text;
    return '${text.substring(0, _kMaxChars)}\n${messageJsonTruncated(text.length)}';
  }
}

/// `message.unknownBlock`（`ui-chat/src/client/locale.ts:175`，中文逐字照抄）。
const String kMessageUnknownBlock = '未知内容块';

/// `json.truncated`（`ui-chat/src/client/locale.ts:227`，中文逐字照抄）：
/// `'… 已截断，共 {total} 字符'`。
String messageJsonTruncated(int total) => '… 已截断，共 $total 字符';

/// 代码块正文的着色器：只换字体，不加高亮。
///
/// flutter_markdown 把 `styleSheet.code` 同时喂给行内代码与代码块正文
/// （`widget.dart:441-447` 的 `formatText`），而原版是两套字号：
/// 行内 12/19、代码块 11/19（gradient-shadow-text.css:163、170）。
/// `SyntaxHighlighter` 是库里唯一只作用于 `pre` 的样式出口，用它把代码块
/// 正文替换成 _codeBlockStyle 的 11/19。
class _PlainCodeHighlighter implements SyntaxHighlighter {
  const _PlainCodeHighlighter(this.style);

  final TextStyle style;

  @override
  TextSpan format(String source) => TextSpan(style: style, text: source);
}

/// 分隔线的上下留白：原版 `hr { margin: 32px 0 }`（MarkdownText.module.css:154）。
///
/// `hr` 是 flutter_markdown 里唯一支持 paddingBuilder 的块（`builder.dart:488-493`），
/// 所以这两段外边距只能落在这里。注意每个块之间另有 16px 的 blockSpacing，
/// 实际间距是 32 + 16；在没有样式选择器的情况下这是能做到的最接近值。
class _HrPadding extends MarkdownPaddingBuilder {

  @override
  EdgeInsets getPadding() => const EdgeInsets.symmetric(vertical: 32);
}

/// 共用的展开行头部：`DisclosureRow` 的 Flutter 版。
///
/// 原版尺寸：24px 高、左侧 16px 图标盒、间距 6、标题 13/24 tertiary；
/// 折叠时右侧可以挂一段摘要，展开后图标换成上箭头。
class _DisclosureHeader extends StatelessWidget {
  const _DisclosureHeader({
    required this.icon,
    required this.title,
    required this.open,
    required this.onTap,
    required this.pal,
    this.trailing,
  });

  final Widget icon;
  final String title;
  final bool open;
  final VoidCallback onTap;
  final DshPalette pal;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final reduce = reduceMotionOf(context);
    // 原版 DisclosureRow 的整行 chrome 全部骑 body 的 px delta：
    // 行高 calc(24px + content-delta)、图标位 calc(16px + delta)、
    // glyph calc(14px + delta)；标题是**混合轴** —— 字号取 secondary 档，
    // 行高取正文轴的 24+delta（DisclosureRow.module.css 的 .title）。
    final ChatMetrics m = ChatMetricsScope.of(context);
    final double leading = m.size(16);
    final double glyph = m.size(14);
    final double titleSize = m.secondarySize(13);
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        height: m.line(24),
        child: Row(
          children: [
            SizedBox(
              width: leading,
              height: leading,
              child: Center(
                child: AnimatedSwitcher(
                  duration: reduce
                      ? Duration.zero
                      : const Duration(milliseconds: 100),
                  child: open
                      ? DshIcon(
                          key: const ValueKey('up'),
                          path: DshIcons.chevronUp,
                          viewBox: DshIcons.chevronUpVb,
                          size: glyph,
                          color: pal.labelTertiary,
                        )
                      : KeyedSubtree(key: const ValueKey('down'), child: icon),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              title,
              style: DshText.secondary.copyWith(
                color: pal.labelTertiary,
                fontSize: titleSize,
                height: m.line(24) / titleSize,
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              Expanded(child: trailing!),
            ] else
              const Spacer(),
          ],
        ),
      ),
    );
  }
}

/// 思考折叠卡片，**逐项照抄**原版 `ReasoningRow.tsx` / `reasoning-text.ts`。
///
/// 为什么不自己发明：原版两个函数决定了观感，凭感觉写必然走样。
///   * `reasoningText()` —— 剥掉 `<signature>…</signature>` 前缀；
///   * `latestCompletedParagraphFirstLine()` —— **流式时折叠摘要取
///     「最新一个完整段落的首行」，不是第一行**。
///
/// 最后这条是关键：早先按「第一行走完就不变」实现，摘要永远停在开头，
/// 观感就是「思考一下全出来了」。按原版取最新段落首行，摘要会随流式
/// 一段一段地换 —— 这才是原版看起来在动的真正原因。
class _ReasoningTile extends StatefulWidget {
  const _ReasoningTile({required this.row, required this.pal});

  final ChatRow row;
  final DshPalette pal;

  @override
  State<_ReasoningTile> createState() => _ReasoningTileState();
}

/// 原版 `reasoning-text.ts: reasoningText` 的逐行移植。
String reasoningText(String text) {
  if (text.isEmpty || text[0] != '<') return text;
  const String opening = '<signature>';
  if (opening.startsWith(text)) return '';
  if (!text.startsWith(opening)) return text;
  const String closing = '</signature>';
  final int end = text.indexOf(closing, opening.length);
  if (end == -1) return '';
  int start = end + closing.length;
  while (start < text.length) {
    if (text[start] == '\n') {
      start++;
    } else if (text[start] == '\r' && start + 1 < text.length && text[start + 1] == '\n') {
      start += 2;
    } else {
      break;
    }
  }
  return text.substring(start);
}

/// 原版 `ReasoningRow.tsx: latestCompletedParagraphFirstLine` 的逐行移植。
///
/// 流式期间取「最新一个已完成段落的首行」当摘要：段落之间是空行，
/// 最后一个（还没写完的）段落不算。这样摘要随流式推进逐段更新。
String latestCompletedParagraphFirstLine(String text) {
  String summary = '';
  int paragraphStart = 0;
  final RegExp separator = RegExp(r'\r?\n(?:[\t ]*\r?\n)+');
  while (true) {
    final String rest = text.substring(paragraphStart);
    final RegExpMatch? next = separator.firstMatch(rest);
    final int paragraphEnd =
        next == null ? text.length : paragraphStart + next.start + next.group(0)!.indexOf('\n');
    final int newline = text.indexOf('\n', paragraphStart);
    if (newline != -1 && newline <= paragraphEnd) {
      final String candidate = text.substring(paragraphStart, newline).trim();
      if (candidate.isNotEmpty) summary = candidate;
    }
    if (next == null) return summary;
    paragraphStart = paragraphStart + next.start + next.group(0)!.length;
  }
}

/// 原版 `firstLine`：已结束的块取第一行。
String firstLine(String text) {
  final int newline = text.indexOf('\n');
  return newline == -1 ? text : text.substring(0, newline);
}

/// 展开态跨「流式行改名」的交接记录。
///
/// 原版的展开态挂在**会话节点 key** 上（`use-disclosure.ts:11-21` 的
/// `useDisclosure(version)`；节点 key 来自 `step/start` 的
/// `turn:step`，见 `conversation-nodes/assistant.ts:308`）。
/// 所以流式行落盘成最终消息时（同一步骤、同一个 key），展开态**不重置**。
///
/// 手机端没有这个 key：流式行 id 是 `rs:<attemptId>`，落盘时客户端在同一下标
/// 换成 `r:<seq>`（`dsh/client.dart:1255-1266`），Flutter 的
/// `ValueKey(row.id)` 随之换 Element，State 被销毁重建 —— 展开态就丢了。
/// 用户观感正是「流式里点开、回答结束又自己折回去」。
///
/// 这里按轮次做一次性交接：落盘后的文本一定是流式文本的前缀扩展
/// （`assistant.ts:273-276` 的 settle 用同一批 blocks），据此认领上一个
/// 流式行留下的展开态。认领只发生一次，之后各 step 互不干扰。
class _ReasoningDisclosure {
  _ReasoningDisclosure({
    required this.ownerId,
    required this.text,
    required this.open,
    required this.running,
  });

  String ownerId;
  String text;
  bool open;
  bool running;
  bool adopted = false;
}

/// 轮次 id -> 该轮最近一个思考行的展开态（只用于落盘交接）。
final Map<String, _ReasoningDisclosure> _reasoningDisclosures =
    <String, _ReasoningDisclosure>{};

class _ReasoningTileState extends State<_ReasoningTile> {
  /// 展开态。原版由 `useDisclosure` 管，这里就是普通布尔。
  bool _open = false;

  /// 本 State 在交接表里的登记 id（`row.id` 可能被落盘换掉）。
  String _ownerId = '';

  /// 交接表登记键：同一轮的思考行才允许交接。
  String get _disclosureKey => widget.row.turnId;

  @override
  void initState() {
    super.initState();
    _ownerId = widget.row.id;
    _adoptDisclosure();
  }

  @override
  void didUpdateWidget(covariant _ReasoningTile old) {
    super.didUpdateWidget(old);
    // 行对象换了（流式每个 delta 一次），把最新文本/运行态登记回去。
    _publishDisclosure();
  }

  /// 落盘改名后认领前一个流式行的展开态（原版同一节点 key 天然保持）。
  void _adoptDisclosure() {
    final String key = _disclosureKey;
    final _ReasoningDisclosure? prev = _reasoningDisclosures[key];
    if (prev == null || prev.adopted || prev.ownerId == _ownerId) return;
    // 只在「流式 -> 落盘」这一个方向交接：上一行还在流式，本行已不在，
    // 且本行文本是上一行文本的扩展（settle 用同一批 blocks）。
    final bool settleHandoff = prev.running &&
        !widget.row.running &&
        _text.startsWith(prev.text) &&
        prev.ownerId.startsWith('rs:') &&
        !_ownerId.startsWith('rs:');
    if (!settleHandoff) return;
    prev.adopted = true;
    _ownerId = widget.row.id;
    _open = prev.open;
    _publishDisclosure();
  }

  void _publishDisclosure() {
    final String key = _disclosureKey;
    final _ReasoningDisclosure? prev = _reasoningDisclosures[key];
    // 同一轮里可能先后有多个 step 的思考行；只有「另一个行**正在流式**、
    // 且尚未交接」时才不能覆盖它 —— 否则会把正在跑的那一行登记冲掉。
    if (prev != null && prev.running && !prev.adopted && prev.ownerId != _ownerId) {
      return;
    }
    _ownerId = widget.row.id;
    _reasoningDisclosures[key] = _ReasoningDisclosure(
      ownerId: _ownerId,
      text: _text,
      open: _open,
      running: widget.row.running,
    );
  }

  @override
  void dispose() {
    final _ReasoningDisclosure? prev = _reasoningDisclosures[_disclosureKey];
    // 只清自己的登记：改名交接后表里已经是新 id，不能把新登记删掉。
    if (prev != null && prev.ownerId == _ownerId) {
      _reasoningDisclosures.remove(_disclosureKey);
    }
    super.dispose();
  }

  void _toggle() {
    setState(() => _open = !_open);
    _publishDisclosure();
  }

  /// 可显示文本（剥掉 signature 前缀）。
  String get _text => reasoningText(widget.row.reasoning);

  /// 折叠摘要：流式取最新段落首行，结束后取第一行 —— 照抄原版第 64 行。
  String get _summary {
    final String text = _text;
    final String line =
        widget.row.running ? latestCompletedParagraphFirstLine(text) : firstLine(text);
    return line.replaceAll('**', '');
  }

  /// 原版 `hidden`：原文非空但可显示文本为空（只有 signature）时不渲染。
  bool get _hidden => _text.isEmpty && widget.row.reasoning.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    if (_hidden) return const SizedBox.shrink();
    final pal = widget.pal;
    final reduce = reduceMotionOf(context);
    final summary = _summary;
    // 思考块的行 chrome 与正文：折叠态整行高 `calc(24px + content-delta)`
    // （ReasoningRow.module.css:8），正文缩进 `calc(22px + delta)`（:75），
    // 正文本身走 compact Markdown 的次级轴（字号 secondary / 行高 20+secondary-delta）。
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final double thinkSize = metrics.secondarySize(13);
    final double thinkLine = metrics.secondaryLine(20);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _DisclosureHeader(
          pal: pal,
          title: '思考',
          open: _open,
          // 原版 `ReasoningRow.tsx:103-105`：expandOnRowClick，整行可点，
          // 且与 running 无关 —— 流式期间同样能点开/折回。
          onTap: _toggle,
          icon: DshIcon(
            path: DshIcons.think,
            viewBox: DshIcons.thinkVb,
            size: 14,
            color: pal.labelTertiary,
          ),
          // 折叠时右侧跟摘要；流式中它随段落推进而更新，并带 shimmer（原版行为）。
          trailing: _open || summary.isEmpty
              ? null
              : _ReasoningSummary(
                  text: summary,
                  color: pal.labelTertiary,
                  shimmer: widget.row.running,
                ),
        ),
        _reasoningBody(reduce, pal, metrics, thinkSize, thinkLine),
      ],
    );
  }

  /// 展开后的思考正文（原版 thinkBody 的缩进与字号口径)。
  ///
  /// **流式期间不包 `AnimatedSize`** —— 这是「画面跳动」的第二个来源：
  ///
  /// 实测（200ms 缓动、内容一次性长高 200px / 约 10 行）：`AnimatedSize` 的渲染高度
  /// 要**约 13 帧≈210ms** 才追上内容，期间最多 200px 思考内容被裁掉看不到；逐 16ms
  /// 增长的流式文本更糟 —— 动画目标每帧都变，永远追不上。
  ///
  /// 为什么不用 `duration: Duration.zero`：`RenderAnimatedSize` 在子尺寸变化时会在
  /// `performLayout` 里 `_restartAnimation()` → `forward()` → `markNeedsLayout()`，
  /// 触发 `A RenderObject must not re-dirty itself while still being laid out` 断言。
  /// 所以流式期间**根本不包**那个 widget：内容长多少就显示多少。
  /// 轮末（`row.running` 为 false）才恢复 200ms 的开合动画；reduce 无障碍开关照旧。
  Widget _reasoningBody(
    bool reduce,
    DshPalette pal,
    ChatMetrics metrics,
    double thinkSize,
    double thinkLine,
  ) {
    final Widget body = _open
        ? Padding(
            // 原版 thinkBody：缩进到标题文字起点，
            // `padding: 4px 0 4px calc(22px + content-delta)`（ReasoningRow.module.css:73-76）。
            padding: EdgeInsets.only(
              left: metrics.line(22),
              top: 4,
              bottom: 4,
            ),
            child: SizedBox(
              width: double.infinity,
              child: SelectableText(
                _text,
                // 思考正文走 compact Markdown 的次级轴：字号 secondary、
                // 行高 `calc(20px + secondary-delta)`（_compact_13jw0_351：
                // `font-size: var(--dsh-content-font-size-secondary)` /
                // `line-height: calc(20px + var(--dsh-content-font-delta-secondary))`）。
                style: DshText.reasoning.copyWith(
                  color: pal.labelTertiary,
                  fontSize: thinkSize,
                  height: thinkLine / thinkSize,
                ),
              ),
            ),
          )
        : const SizedBox(width: double.infinity);
    // 流式中（或用户关了动效）：直接给内容，不经过尺寸动画。
    //
    // **给 body 一个稳定 Key**：流式↔轮末切换时，Column 的这个孩子从
    // `body` 变成 `AnimatedSize(child: body)`，runtimeType 变了 —— 不加 Key 时
    // Flutter 会销毁并重建整棵子树，`SelectableText` 的选区/滚动等 State 一起丢。
    // 加了 const ValueKey 后，同一个 Key 会把旧 Element 迁到新位置，State 保住。
    final Key bodyKey = ValueKey<String>('reasoning-body:${widget.row.id}');
    if (reduce || widget.row.running) return KeyedSubtree(key: bodyKey, child: body);
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
      alignment: Alignment.topCenter,
      child: KeyedSubtree(key: bodyKey, child: body),
    );
  }
}

/// 折叠摘要：单行 + 可选 shimmer（原版 collapsedContent 就是 TextShimmer）。
class _ReasoningSummary extends StatelessWidget {
  const _ReasoningSummary({
    required this.text,
    required this.color,
    required this.shimmer,
  });

  final String text;
  final Color color;
  final bool shimmer;

  @override
  Widget build(BuildContext context) {
    // 折叠摘要：`font-size: var(--dsh-content-font-size-secondary)` /
    // `line-height: calc(20px + var(--dsh-content-font-delta-secondary))`
    // （ReasoningRow.module.css:44-51 的 .summary）。
    final ChatMetrics m = ChatMetricsScope.of(context);
    final double size = m.secondarySize(13);
    final TextStyle style = DshText.secondary.copyWith(
      color: color,
      fontSize: size,
      height: m.secondaryLine(20) / size,
    );
    if (!shimmer || reduceMotionOf(context)) {
      return Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    }
    return _ShaderShimmerText(text: text, style: style);
  }
}

/// 通用 shimmer 文字（ShaderMask + 横向滑动渐变）。
class _ShaderShimmerText extends StatefulWidget {
  const _ShaderShimmerText({required this.text, required this.style});

  final String text;
  final TextStyle style;

  @override
  State<_ShaderShimmerText> createState() => _ShaderShimmerTextState();
}

class _ShaderShimmerTextState extends State<_ShaderShimmerText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color base = widget.style.color ?? const Color(0xFF999999);
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (Rect bounds) => LinearGradient(
          begin: Alignment(-1.0 + 3.0 * _c.value, 0),
          end: Alignment(2.0 + 3.0 * _c.value, 0),
          colors: <Color>[base, Colors.white, base],
          stops: const <double>[0.0, 0.5, 1.0],
        ).createShader(bounds),
        child: child,
      ),
      child: Text(
        widget.text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: widget.style,
      ),
    );
  }
}

/// 三个跳动的点：流式输出中的指示。
class _TypingDots extends StatefulWidget {
  const _TypingDots();

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            final phase = (_c.value + i * 0.2) % 1.0;
            final scale = 0.6 + 0.4 * (1 - (phase - 0.5).abs() * 2);
            return Container(
              margin: const EdgeInsets.only(right: 3),
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: pal.labelTertiary.withValues(alpha: scale),
                shape: BoxShape.circle,
              ),
            );
          }),
        );
      },
    );
  }
}
