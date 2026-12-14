import 'package:material_ui/material_ui.dart';

import 'package:dsh_flutter/dsh/composer_draft.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';

// 本文件 = 「选中正文 -> 引用文本 -> 草稿里的引用块」这条链里**与渲染无关**的两段：
//   1. 引用块的插入语义（原版 inputActions.insertQuote，facade.ts:244-250）；
//   2. 引用块在输入框里的样子（原版 QuoteNode.tsx:29-46 -> QuotePreview）。
// 选中 -> 浮层的按钮本身是 `conversation.chat.text-interaction` 槽的 UI 部分，
// 见 quoteSelectionActionLabel()（原版 QuoteSelection.tsx:19-27）。

// =============================================================================
// 一、插入语义
// =============================================================================

/// `inputActions.insertQuote(text, summary?)` 的返回值语义（原版 facade.ts:244-250 +
/// `input/editor/runtime.ts:355` 的 insertQuote）。
///
/// 原版顺序：
///   1. `text.replace(/\r\n?/gu, '\n')` —— 先把 CRLF/CR 归一成 LF（`facade.ts:246`）；
///   2. 交给编辑器的 insertQuote；插入成功才 `clearSelection(); dismiss()`
///      （`QuoteSelection.tsx:24-26`）；失败则直接返回，**不改选区也不关浮层**。
///
/// 本移植版的「编辑器」就是 `TextField` 的 `TextEditingValue`，所以这里给出：
///   * [normalizeQuoteInsertText]：第 1 步的归一；
///   * [quoteInsertText]：把一段公开的「当前草稿 + 选区」折成插入后的新文本与光标位。
///     插入的形态 = 投影文本（`formatQuoteText`），即「原子引用块在纯文本编辑器里的等长投影」
///     （`projection.ts:85`：chip 的 clipboardText = getTextContent() = formatQuoteText）；
///   * 空选区、纯空白选区一律不插（原版 `insertQuote` 只在非空选区插入）。
String normalizeQuoteInsertText(String text) =>
    text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

/// 一次插入的结果。nullable 返回表示「不插入」。
class QuoteInsertion {
  const QuoteInsertion({required this.draft, required this.caret});

  /// 插入后的全文。
  final ComposerDraft draft;

  /// 插入后的光标位置（紧跟在引用块之后）。
  final int caret;
}

/// 把选区文本作为引用块插进草稿（原版 facade.ts:244-250 的可测内核）。
///
/// 边界：
///   * `start`/`end` 合法化到 [0, draft.text.length]，并交换成 start <= end；
///   * 插入点两侧各补一个换行（上一行以换行结尾时只补一个），让引用块自成一段 ——
///     原版插入的是**原子 inline 节点**，前后段落由编辑器维护；纯文本编辑器里只能靠换行
///     复现「引用块独占一段」的粘贴投影（`prompt.ts:76-80` 提交前也会 trim 首尾空白）；
///   * 新引用块的 offset/length 按剪贴板投影记进 quotes（`draft.ts:48-51` 校验的就是这组值）。
QuoteInsertion? quoteInsertText({
  required ComposerDraft draft,
  required int start,
  required int end,
}) {
  final text = draft.text;
  var s = start < 0 ? 0 : (start > text.length ? text.length : start);
  var e = end < 0 ? 0 : (end > text.length ? text.length : end);
  if (s > e) {
    final tmp = s;
    s = e;
    e = tmp;
  }
  final selected = text.substring(s, e);
  // 原版 insertQuote 对空/纯空白选区不插入。
  if (selected.trim().isEmpty) return null;
  final body = formatQuoteText(normalizeQuoteInsertText(selected));
  final before = text.substring(0, s);
  final after = text.substring(e);
  final lead = before.isEmpty || before.endsWith('\n') ? '' : '\n';
  final tail = after.isEmpty || after.startsWith('\n') ? '' : '\n';
  final insertedAt = before.length + lead.length;
  final next = before + lead + body + tail + after;
  final quotes = <DraftQuote>[
    ...draft.quotes,
    DraftQuote(offset: insertedAt, length: body.length, text: selected),
  ]..sort((a, b) => a.offset.compareTo(b.offset));
  return QuoteInsertion(
    draft: ComposerDraft(text: next, quotes: quotes),
    caret: insertedAt + body.length,
  );
}

/// 移除一条引用（原版 QuoteNode.tsx:25-26 的 REMOVE_QUOTE_COMMAND + runtime 的
/// 「按 Lexical 身份删掉**整块**」）。
///
/// 纯文本投影里整块 = `text[offset .. offset+length)`，连同它后面那个分隔换行一起删
/// （补进来的那个 tail 换行由插入语义产生，删块时一并收掉，避免留下空行）。
ComposerDraft removeQuote(ComposerDraft draft, int quoteIndex) {
  if (quoteIndex < 0 || quoteIndex >= draft.quotes.length) return draft;
  final q = draft.quotes[quoteIndex];
  final start = q.offset.clamp(0, draft.text.length);
  final end = (q.offset + q.length).clamp(0, draft.text.length);
  var tail = end;
  if (tail < draft.text.length && draft.text.substring(tail, tail + 1) == '\n') {
    tail += 1;
  }
  // 删完会留下「上一行末尾的换行 + 下一行开头」两个连续的换行，折掉一个。
  var lead = start;
  if (lead > 0 && draft.text.substring(lead - 1, lead) == '\n' && tail < draft.text.length) {
    lead -= 1;
  }
  final nextText = draft.text.substring(0, lead) + draft.text.substring(tail);
  final delta = -(tail - lead);
  final quotes = <DraftQuote>[
    for (var i = 0; i < draft.quotes.length; i++)
      if (i != quoteIndex)
        i < quoteIndex
            ? draft.quotes[i]
            : DraftQuote(
                offset: draft.quotes[i].offset + delta,
                length: draft.quotes[i].length,
                text: draft.quotes[i].text,
              ),
  ];
  return ComposerDraft(text: nextText, quotes: quotes);
}

// =============================================================================
// 二、选中浮层里的那颗按钮
// =============================================================================

/// 引用动作的按钮文案 = `t('quote.add')`（`QuoteSelection.tsx:19,27`）。
/// 原文在 messageQuotes 命名空间：`locales.ts:8` 的 zh 值。
const String quoteAddLabel = '引用文本';

/// 引用块上的移除控件文案 = `t('quote.remove')`（`hub.ts:129` 的 quoteRemoveLabel）。
/// 原文在 conversation 命名空间：`locales.ts:12` 的 zh 值。
const String quoteRemoveLabel = '移除引用';

/// 选区浮层的可用判据（原版 `QuoteSelection.tsx:13-18`）：
/// `!removed && (subagent === null || subagent.address.mode === 'continuable')`。
/// 本移植版没有 removed 态（会话删除会整棵子树退出），所以只剩子智能体那一档。
bool quoteActionEnabled({required bool removed, required bool subagentContinuable}) =>
    !removed && subagentContinuable;

// =============================================================================
// 三、引用块的样子（原版 QuoteNode.tsx:29-46 -> primitives 的 QuotePreview）
// =============================================================================

/// 引用预览的几何。
///
/// **原版 QuotePreview 的实现拿不到行号**：它是 `@deepseek-ai/dsh-client-ui-primitives`
/// 的导出，而本机 node_modules 里该包只有预构建产物、没有 `src`。
/// 能拿到的证据只有两处调用侧契约：
///   * `QuoteNode.tsx:37-44` 传 `text` / `summary?` / `removal{label, onRemove}`；
///   * 本仓的欢迎语与引用浮层的观感与此无关，不能凭空造样式。
/// 因此这里**只做形态上与用户消息里的引用块一致的最小呈现**：左侧 3px 引用线 +
/// 正文用 `labelSecondary`、缩进 12px、行高沿用气泡的 22 轴。取不到的数值（线的颜色档、
/// 内边距）按 `DshPalette` 的既有语义名取；取不到的写常量并注明来自本文件。
class QuotePreviewMetrics {
  const QuotePreviewMetrics._();

  /// 引用线的宽度：常量 3（原版 CSS 不在此包内，按常见引用样式取 3px；见类注释）。
  static const double barWidth = 3;

  /// 引用线与正文的间距：常量 8（同上）。
  static const double barGap = 8;

  /// 正文左内边距：常量 4（同上）。
  static const double bodyPadding = 4;

  /// 移除键的尺寸：18 —— 与同卡片容器里的移除键一致（`AttachmentRail.module.css:48-66`）。
  static const double removeSize = 18;
}

/// 引用块预览（原版 `QuotedUserText.tsx:11` 的 `<QuotePreview text=... />` +
/// 输入框里的 `QuoteNodeView`，两处同一个 primitives 组件）。
///
/// 行为：
///   * 正文 = 解码后的引用文字（**已经被 quoteTextOf 去掉了 > 标记**，不会二次加 >）；
///   * 有 removal 时右上角出一颗移除键，无障碍名 `移除引用`；
///   * 有 summary 时**用 summary 替代正文显示**（原版 README.zh.md:64：
///     「可选的 QuoteSummary 在输入框中替代文本显示并随草稿保存，发送的消息仍携带该文本」）。
class QuotePreview extends StatelessWidget {
  const QuotePreview({
    super.key,
    required this.text,
    this.summaryLabel,
    this.onRemove,
    this.removeLabel = quoteRemoveLabel,
  });

  final String text;

  /// 替代显示的摘要标题（原版 QuoteSummary.title）。
  final String? summaryLabel;

  /// 非空时画移除键。
  final VoidCallback? onRemove;
  final String removeLabel;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    // ChatMetricsScope.of 自带兜底（没有 scope 时按 320 宽 + 出厂字号推导）。
    final metrics = ChatMetricsScope.of(context);
    final fontSize = metrics.size(14);
    final lineHeight = metrics.line(22);
    final body = summaryLabel ?? quoteTextOf(text);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: QuotePreviewMetrics.barWidth,
            // 线高跟着正文行数走：只有一行时也至少一行高。
            constraints: BoxConstraints(minHeight: lineHeight),
            color: pal.borderL3,
          ),
          const SizedBox(width: QuotePreviewMetrics.barGap),
          Flexible(
            child: Padding(
              padding: const EdgeInsets.only(left: QuotePreviewMetrics.bodyPadding),
              child: Text(
                body,
                style: TextStyle(
                  fontSize: fontSize,
                  height: lineHeight / fontSize,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          ),
          if (onRemove != null) ...<Widget>[
            const SizedBox(width: 4),
            Semantics(
              button: true,
              label: removeLabel,
              child: GestureDetector(
                onTap: onRemove,
                child: Tooltip(
                  message: removeLabel,
                  child: Icon(
                    Icons.close,
                    size: QuotePreviewMetrics.removeSize,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
