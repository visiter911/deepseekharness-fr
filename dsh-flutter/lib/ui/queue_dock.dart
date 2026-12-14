/// 繁忙时「排队待发消息」的队列条（原版 QueueDock 的 Flutter 版）。
///
/// 原版依据（逐字对照；只读 src/ 与 locale，不读 lib/）：
///  * dsh-client-ui-conversation/src/client/queue/QueueDock.tsx
///  * dsh-client-ui-conversation/src/client/queue/QueueDock.module.css
///  * dsh-client-ui-conversation/src/client/locales.ts:376-390（文案）
///  * dsh-client-ui-theme/src/styles/design-platform.css（颜色 token）
///
/// 数据来源与「阻塞」：原版的队列来自 inbox 投影的 next-turn 数组
/// （ui-conversation/src/client/queue/QueueDock.tsx:106 的 useProjection('inbox')，:109 的 inbox?.['next-turn']）
/// 加上会话侧 pendingSubmissions（:107/:110-122 的排队本地提交回显）。
/// 本内核**没有** inbox / next-step 队列 ——
/// dsh-core-cpp/src/questions/include/dsh/questions/question_answer.h:62-63
/// 明写「本内核没有 inbox / next-step 队列（notes/steering-spec.md §1 的实测结论：
/// src 内 grep inbox|next-step|next-turn|updateQueue|steer 全零命中）」。
/// 于是本组件恒落在原版**自己**的空队列分支：
/// ui-conversation/src/client/queue/QueueDock.tsx:136 的 if (rowCount === 0) return null —— 整块不画。
/// 非空分支按原版逐字段实现（尺寸 / 文案 / 动作 / 折叠语义全照抄），
/// 等内核将来真的提供队列时可直接接上；本文件不伪造任何队列数据。
library;

import 'dart:async';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'secret_mask.dart';

/// 原版文案（ui-conversation/src/client/locales.ts:384-390，逐字照抄，含全角标点与省略号）。
abstract final class QueueStrings {
  /// queue.count（ui-conversation/src/client/locales.ts:384）。
  static String count(int n) => '$n 条排队消息';

  /// queue.sending（:377）。
  static const String sending = '发送中…';

  /// queue.image（:378）。
  static const String image = '排队消息图片';

  /// queue.file（:379）。
  static String file(String name) => '排队文件 $name';

  /// queue.edit（:380）。
  static const String edit = '编辑排队消息';

  /// queue.edit.unsupported（:381）。
  static const String editUnsupported = '包含非文本内容，暂不支持编辑';

  /// queue.save（:382）。
  static const String save = '保存排队消息';

  /// queue.cancelEdit（:383）。
  static const String cancelEdit = '取消编辑';

  /// queue.remove（:384）。
  static const String remove = '删除排队消息';

  /// queue.steer（:385）。
  static const String steer = '插话发送';

  /// queue.steer.unavailable（:386）。
  static const String steerUnavailable = '仅运行中可插话发送';

  /// queue.editFailed（:388）。
  static const String editFailed = '编辑失败：这条消息可能已经开始发送。';

  /// queue.removeFailed（:389）。
  static const String removeFailed = '删除失败：这条消息可能已经开始发送。';

  /// queue.steerFailed（:390）。
  static const String steerFailed = '插话发送失败，请重试。';
}

/// 原版 --dsh-composer-stack-gap: 6px（ui-conversation/src/client/ConversationRoot.module.css:422）。
const double kQueueStackGap = 6;

/// 原版 .dock 的 margin-bottom: calc(0 - stack-gap - 3px)
/// （ui-conversation/src/client/queue/QueueDock.module.css:21）：取消下方的栈间距，再向输入卡下方掖 3px，
/// 读作一整块附着面。Flutter 不支持负 margin，用上移 3px 等价实现。
const double kQueueBottomTuck = 3;

/// 原版 .header 高度（ui-conversation/src/client/queue/QueueDock.module.css:67）。
const double kQueueHeaderHeight = 36;

/// 原版 .row 的 min-height（:127-131）。
const double kQueueRowMinHeight = 36;

/// 原版 .list 的 max-height: 180px（:113-119）。
const double kQueueListMaxHeight = 180;

/// 原版 .action 的 28x28 圆形按钮（:219-232）。
const double kQueueActionSize = 28;

/// 原版 .thumb / .file 的 24px 高度（:150-195）。
const double kQueueAttachmentHeight = 24;

/// 原版 `--dsw-alias-label-primary-dimmed`（ui-conversation/src/client/queue/QueueDock.module.css:175/202 用的就是它）。
///
/// 本项目的 [DshPalette] 没有搬这个语义别名（它只搬了界面实际用到的那些），
/// 所以按 design-platform.css 的原始绑定写常量：
///   * 亮色 = neutral-bluish-950 = rgb(21, 21, 23)（:256）
///   * 暗色 = neutral-bluish-100 = rgb(235, 238, 242)（:408）
Color queueLabelPrimaryDimmed(DshPalette pal) =>
    pal.dark ? const Color(0xFFEBEEF2) : const Color(0xFF151517);

/// 排队消息的正文预览：**凭据遮挡**后画成一行省略。
///
/// 原版把队列正文也送进 conversation.user.text Factory（ui-conversation/src/client/queue/QueueDock.tsx:230-234
/// 与 :348-352，两处都是 renderFactorySlot('conversation.user.text', …)），
/// 所以 secret 规则（ui-secret-mask/src/client/index.ts:29）在那里同样生效：
/// 排队里的 API Key / token / 私钥默认打码。原版两处都传 interactive: false，
/// 因此**没有**眼睛按钮，只有打码本身。
///
/// 这里复用 [scanSecrets] 的识别结果做同一件事：保留段原样、打码段用
/// [SecretRange.masked]。遮挡只改显示（ui-secret-mask/src/client/index.ts:2-4），所以 [text] 仍是原文。
///
/// 与原版的一处形态差异：原版 secret 节点在**交互**文本里才挂眼睛按钮
/// （ui-secret-mask/src/client/SecretText.tsx:55-65 的 interactive 判断），队列两处都是 interactive: false，
/// 因此这里只有打码、没有展开控件 —— 与原版一致。队列行在原版也不可选中
/// （QueueDock 只画 span，没有复制动作），所以不需要 SecretMaskedText 那套
/// 「选区换回原文」的复制映射（secret_mask.dart:787-859）。
class QueuePreview extends StatelessWidget {
  const QueuePreview({super.key, required this.text, required this.style});

  /// 排队条目的原文（未遮挡）。
  final String text;

  /// 行样式：.preview 的 13/20 + label-primary-dimmed。
  final TextStyle style;

  /// 队列的 Facts（原版 QUEUE_TEXT_FACTS，ui-conversation/src/client/queue/QueueDock.tsx:19-22）：
  /// collapseWhitespace: true 与 trimWhitespace: true，逐条见
  /// ui-conversation/src/client/user-text/whitespace-rules.ts:9-23（任一段空白显示成一个空格）
  /// 与 :26-39
  /// （文档边缘空白显示成空）。队列预览加 ellipsis，所以折完空白后又由
  /// .ellipsis 的 white-space:nowrap 落到一行（ui-conversation/src/client/UserText.module.css:5-11）。
  ///
  /// 凭据范围里不可能含空白（格式表的字符类一律排除 \s），所以先折空白再扫描
  /// 与「先扫描再折空白」结果一致。
  static String _queueDisplay(String value) {
    // collapseWhitespace：\s+ 显示成一个空格
    // （ui-conversation/src/client/user-text/whitespace-rules.ts:14-19）。
    // trimWhitespace：文档首尾的空白显示成空（:31-38）。trim 覆盖两头，
    // 中间每一段空白已被上一行折成单个空格。
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  @override
  Widget build(BuildContext context) {
    final String flat = _queueDisplay(text);
    final List<SecretRange> ranges = scanSecrets(flat);
    if (ranges.isEmpty) {
      return Text(
        flat,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final List<InlineSpan> children = <InlineSpan>[];
    int cursor = 0;
    for (final SecretRange range in ranges) {
      if (range.start > cursor) {
        children.add(TextSpan(text: flat.substring(cursor, range.start)));
      }
      children.add(TextSpan(
        text: range.masked,
        // .secret 的等宽 + 0.875em（ui-secret-mask/src/client/SecretText.module.css:11-12）。
        style: style.copyWith(
          fontFamily: DshFonts.code,
          fontSize: (style.fontSize ?? 13) * 0.875,
        ),
      ));
      cursor = range.end;
    }
    if (cursor < flat.length) {
      children.add(TextSpan(text: flat.substring(cursor)));
    }
    return Text.rich(
      TextSpan(children: children),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
}

/// 队列里一个附件引用的种类。
enum QueueAttachmentKind { image, file }

/// 一条待发附件。原版是 ImageAttachmentRef / FileAttachmentRef。
@immutable
class QueueAttachment {
  const QueueAttachment.image({
    required this.attachmentId,
    this.name = '',
    this.bytes = 0,
  }) : kind = QueueAttachmentKind.image;

  const QueueAttachment.file({
    required this.attachmentId,
    required this.name,
    required this.bytes,
  }) : kind = QueueAttachmentKind.file;

  final QueueAttachmentKind kind;

  /// 原版 attachment.attachmentId（缩略图 / 文件的稳定键）。
  final String attachmentId;

  /// 原版 attachment.name。
  final String name;

  /// 原版 attachment.bytes（fileSizeText 的输入）。
  final int bytes;
}

/// 队列中的一行。
///
/// 字段照 ui-conversation/src/client/queue/QueueDock.tsx:24-27 的 textOf() 语义拆分：
///  * [textBlocks] 是 content 里 type:'text' 的块（预览与编辑都用它们拼接）；
///  * [nonTextBlocks] 是非文本块个数 —— 只要不为 0，原版 textOf() 返回 null，
///    编辑按钮因此禁用并挂 queue.edit.unsupported 提示（:267-281）。
@immutable
class QueueItem {
  const QueueItem({
    required this.id,
    this.textBlocks = const <String>[],
    this.nonTextBlocks = 0,
    this.attachments = const <QueueAttachment>[],
  });

  /// 原版 MessageId。
  final String id;

  final List<String> textBlocks;
  final int nonTextBlocks;
  final List<QueueAttachment> attachments;

  /// 预览文本（原版 :231 的 text: row.content.filter(text).map(t=>t.text).join('')）。
  String get preview => textBlocks.join();

  /// 可编辑文本；含非文本块时为 null（原版 textOf() 的 null 分支）。
  String? get editableText => nonTextBlocks == 0 ? preview : null;
}

/// 原版 QueueAction 的三个分支
/// （dsh-api-session-controller 的 {kind:'edit',content} | {kind:'remove'} | {kind:'steer'}）。
enum QueueActionKind { edit, remove, steer }

/// 一次队列操作。
@immutable
class QueueAction {
  const QueueAction.edit(this.text) : kind = QueueActionKind.edit;

  const QueueAction.remove()
      : kind = QueueActionKind.remove,
        text = null;

  const QueueAction.steer()
      : kind = QueueActionKind.steer,
        text = null;

  final QueueActionKind kind;

  /// 仅 QueueActionKind.edit 携带：新正文（原版 content: [{type:'text',text}]）。
  final String? text;
}

/// 队列操作回调：原版 updateQueue(itemId, action)（ui-conversation/src/client/queue/QueueDock.tsx:31）。
typedef QueueUpdate = Future<void> Function(String itemId, QueueAction action);

/// 失败提示回调：原版 notify(level, text)（ui-conversation/src/client/queue/QueueDock.tsx:32）。
typedef QueueNotify = void Function({required bool error, required String text});

/// 图片解析回调：原版 loadImage(attachment)（ui-conversation/src/client/queue/QueueDock.tsx:34）。
/// 返回 null 表示还没有可用 URL（原版 url === null 分支，:91-93）。
typedef QueueImageUrl = String? Function(QueueAttachment attachment);

/// 原版 fileSizeText（ui-primitives；实现体见桌面 web 包的 function UZ(e)：
/// <1024 显示 B；<10 保留 1 位小数，否则四舍五入取整）。
String queueFileSizeText(int bytes) {
  if (bytes < 1024) return '${bytes}B';
  final double kb = bytes / 1024;
  if (kb < 1024) {
    return kb < 10
        ? '${kb.toStringAsFixed(1)}KB'
        : '${kb.round()}KB';
  }
  final double mb = kb / 1024;
  if (mb < 1024) {
    return mb < 10
        ? '${mb.toStringAsFixed(1)}MB'
        : '${mb.round()}MB';
  }
  final double gb = mb / 1024;
  return gb < 10 ? '${gb.toStringAsFixed(1)}GB' : '${gb.round()}GB';
}

/// 队列条本体。
///
/// 渲染契约完全照原版 QueueDock.tsx：
///  * 空队列 → 整块不画（:136）；
///  * 只有 1 条 → 不画计数头，行内自带队列图标（:197）；
///  * 多条 → 默认折叠（:128 的 useState(true)），头行显示「N 条排队消息」
///    与展开态朝下的箭头（:186 expanded ? chevronDown : chevronUp）；
///  * 正在编辑或某条操作在途时强制展开（:138-140 的 interactionActive）；
///  * queueMutable 为假（子代理不可继续）时不画动作区（:237）。
class QueueDock extends StatefulWidget {
  const QueueDock({
    super.key,
    required this.items,
    this.pendingSending = const <QueueItem>[],
    this.queueMutable = true,
    this.running = false,
    this.updateQueue,
    this.notify,
    this.resolveImageUrl,
  });

  /// inbox['next-turn'] 的行（原版 :109）。
  final List<QueueItem> items;

  /// 本地已提交、队列行还没到的回显（原版 pendingSubmissions 里
  /// placement === 'queued' 的那些，:115-122）。恒显示「发送中…」。
  final List<QueueItem> pendingSending;

  /// 原版 :125 的 subagent === null || address.mode === 'continuable'。
  final bool queueMutable;

  /// 会话是否在跑；queue.steer 只在运行中可用（:300-306）。
  final bool running;

  final QueueUpdate? updateQueue;
  final QueueNotify? notify;
  final QueueImageUrl? resolveImageUrl;

  @override
  State<QueueDock> createState() => _QueueDockState();
}

class _QueueDockState extends State<QueueDock> {
  /// 原版 useState(true)（ui-conversation/src/client/queue/QueueDock.tsx:128）：多条时默认折叠。
  bool _collapsed = true;

  String? _editingId;
  String _editText = '';
  final TextEditingController _editController = TextEditingController();
  String? _busyId;

  int get _rowCount => widget.items.length + widget.pendingSending.length;

  @override
  void didUpdateWidget(covariant QueueDock old) {
    super.didUpdateWidget(old);
    // 原版 :131-134 的两条 useEffect：行数归零就折回；正在编辑的行消失了
    // 或队列不再可改时退出编辑。
    if (_rowCount == 0 && !_collapsed) _collapsed = true;
    final String? editing = _editingId;
    if (editing != null &&
        (!widget.queueMutable ||
            !widget.items.any((QueueItem item) => item.id == editing))) {
      setState(() => _editingId = null);
    }
  }

  @override
  void dispose() {
    _editController.dispose();
    super.dispose();
  }

  bool get _interactionActive =>
      widget.queueMutable && (_editingId != null || _busyId != null);

  bool get _expanded => !_collapsed || _interactionActive;

  bool get _listVisible => _rowCount == 1 || _expanded;

  Future<bool> _applyAction(
    String itemId,
    QueueAction action,
    String failure,
  ) async {
    final QueueUpdate? update = widget.updateQueue;
    if (update == null) return false;
    setState(() => _busyId = itemId);
    try {
      await update(itemId, action);
      return true;
    } catch (_) {
      widget.notify?.call(error: true, text: failure);
      return false;
    } finally {
      if (mounted) {
        setState(() {
          if (_busyId == itemId) _busyId = null;
        });
      }
    }
  }

  Future<void> _saveEdit() async {
    final String? id = _editingId;
    if (id == null || _editText.trim().isEmpty) return;
    final bool ok = await _applyAction(
      id,
      QueueAction.edit(_editText),
      QueueStrings.editFailed,
    );
    if (ok && mounted) setState(() => _editingId = null);
  }

  void _beginEdit(QueueItem item) {
    final String? text = item.editableText;
    if (text == null) return;
    setState(() {
      _editingId = item.id;
      _editText = text;
      _editController.text = text;
      _editController.selection = TextSelection.collapsed(offset: text.length);
    });
  }

  @override
  Widget build(BuildContext context) {
    // 原版 :136 —— 空队列整块不画（队列为空时原版渲染结果就是 null）。
    if (_rowCount == 0) return const SizedBox.shrink();

    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    // 原版 .dock（ui-conversation/src/client/queue/QueueDock.module.css:4-26）：
    //   width: calc(100% - 2*clearance - 2*inset); max-width: calc(card - 2*inset);
    //   margin: 0 auto calc(0 - stack-gap - 3px); padding: 0 inset。
    return Transform.translate(
      offset: const Offset(0, kQueueBottomTuck),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: metrics.sideClearance + metrics.dockInset,
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: metrics.dockInset),
          child: _panel(pal),
        ),
      ),
    );
  }

  Widget _panel(DshPalette pal) {
    // 原版 .panel（:28-59）：overflow hidden、width 100%、padding 2px 0、
    // 上两角圆角 16；底色 --dsw-specific-menu + 40px 背景模糊；
    // 0.5px border-l1 描边且**底边不描**（由输入卡自己的上边线收口）。
    final BorderRadius radius = BorderRadius.vertical(
      top: Radius.circular(DshRadius.lg),
    );
    final Border border = Border(
      top: BorderSide(color: pal.borderL1, width: 0.5),
      left: BorderSide(color: pal.borderL1, width: 0.5),
      right: BorderSide(color: pal.borderL1, width: 0.5),
    );
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        // 原版 --dsw-menu-backdrop-filter: blur(40px) saturate(150%)
        // （ui-theme/src/styles/gradient-shadow-text.css:20）。
        filter: ui.ImageFilter.compose(
          outer: ui.ColorFilter.matrix(_saturate(1.5)),
          inner: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        ),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 2),
          decoration: BoxDecoration(color: pal.menuSurface, border: border),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (_rowCount > 1) _header(pal),
              if (_listVisible) _list(pal),
            ],
          ),
        ),
      ),
    );
  }

  /// 多条时的折叠计数头（ui-conversation/src/client/queue/QueueDock.tsx:171-189 / .header :61-111）。
  Widget _header(DshPalette pal) {
    return SizedBox(
      height: kQueueHeaderHeight,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // 原版 disabled={interactionActive}：交互中整头不可点。
        onTap: _interactionActive
            ? null
            : () => setState(() => _collapsed = !_collapsed),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(
            children: <Widget>[
              _SvgGlyphIcon(
                glyph: Glyphs.queue,
                size: 14,
                color: pal.labelTertiary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  QueueStrings.count(_rowCount),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    // .count：13px / 行高 24px / w500（:95-102）。
                    fontSize: 13,
                    height: 24 / 13,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              if (!_listVisible && widget.pendingSending.isNotEmpty) ...<Widget>[
                Text(
                  QueueStrings.sending,
                  style: TextStyle(
                    // .status：13/20 label-tertiary（:212-217）。
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelTertiary,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              // .chevron：14x14 label-tertiary（:104-111）。
              SizedBox(
                width: 14,
                height: 14,
                child: Center(
                  child: _SvgGlyphIcon(
                    glyph: _expanded ? Glyphs.chevronDown : Glyphs.chevronUp,
                    size: 14,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 列表（ui-conversation/src/client/queue/QueueDock.tsx:190-386 / .list :113-119 + .row :121-135）。
  Widget _list(DshPalette pal) {
    final List<Widget> rows = <Widget>[];
    for (final QueueItem item in widget.items) {
      rows.add(_queueRow(pal, item, rows.isEmpty));
    }
    for (final QueueItem item in widget.pendingSending) {
      rows.add(_pendingRow(pal, item, rows.isEmpty));
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: kQueueListMaxHeight),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: rows,
        ),
      ),
    );
  }

  /// 一行排队消息（ui-conversation/src/client/queue/QueueDock.tsx:191-323）。
  Widget _queueRow(DshPalette pal, QueueItem item, bool first) {
    final bool editing = _editingId == item.id;
    final String? editable = item.editableText;
    final bool busy = _busyId != null;
    return _rowShell(
      pal: pal,
      first: first,
      children: <Widget>[
        // 单条时行内自带队列图标（:197）。
        if (_rowCount == 1)
          _SvgGlyphIcon(
            glyph: Glyphs.queue,
            size: 14,
            color: pal.labelTertiary,
          ),
        if (editing)
          Expanded(
            child: TextField(
              controller: _editController,
              autofocus: true,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: queueLabelPrimaryDimmed(pal),
              ),
              cursorColor: pal.businessPrimary,
              decoration: const InputDecoration(
                isDense: true,
                contentPadding: EdgeInsets.zero,
              ),
              onChanged: (String v) => setState(() => _editText = v),
              onSubmitted: (_) {
                unawaited(_saveEdit());
              },
            ),
          )
        else ...<Widget>[
          if (item.attachments.isNotEmpty) _attachments(pal, item.attachments),
          Expanded(
            // 原版 :230-234 把排队正文送进 conversation.user.text，
            // 因此这里和用户气泡一样走凭据遮挡（secret 规则）。
            child: QueuePreview(
              text: item.preview,
              style: TextStyle(
                // .preview：font-xs-13 = 13/20，label-primary-dimmed（:197-203）。
                fontSize: 13,
                height: 20 / 13,
                color: queueLabelPrimaryDimmed(pal),
              ),
            ),
          ),
        ],
        if (widget.queueMutable)
          _actions(pal, item, editing: editing, busy: busy, editable: editable),
      ],
    );
  }

  /// 一行「发送中」回显（ui-conversation/src/client/queue/QueueDock.tsx:324-384 / .pendingRow :146-148）。
  Widget _pendingRow(DshPalette pal, QueueItem item, bool first) {
    return _rowShell(
      pal: pal,
      first: first,
      children: <Widget>[
        if (_rowCount == 1)
          _SvgGlyphIcon(
            glyph: Glyphs.queue,
            size: 14,
            color: pal.labelTertiary,
          ),
        if (item.attachments.isNotEmpty) _attachments(pal, item.attachments),
        Expanded(
          // 原版发送中回显同样送进 conversation.user.text
          // （ui-conversation/src/client/queue/QueueDock.tsx:349-353）。
          child: QueuePreview(
            text: item.preview,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: queueLabelPrimaryDimmed(pal),
            ),
          ),
        ),
        Text(
          QueueStrings.sending,
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelTertiary,
          ),
        ),
        if (widget.queueMutable) ...<Widget>[
          const SizedBox(width: 8),
          // 原版三个禁用动作，title 都是「发送中…」
          // （ui-conversation/src/client/queue/QueueDock.tsx:355-383）。
          _QueueActionButton(
            key: const ValueKey<String>('queue-pending-edit'),
            glyph: Glyphs.edit,
            label: QueueStrings.edit,
            title: QueueStrings.sending,
            enabled: false,
          ),
          const SizedBox(width: 8),
          _QueueActionButton(
            key: const ValueKey<String>('queue-pending-remove'),
            glyph: Glyphs.trash,
            size: 16,
            label: QueueStrings.remove,
            title: QueueStrings.sending,
            enabled: false,
          ),
          const SizedBox(width: 8),
          _QueueActionButton(
            key: const ValueKey<String>('queue-pending-steer'),
            glyph: Glyphs.send,
            label: QueueStrings.steer,
            title: QueueStrings.sending,
            enabled: false,
          ),
        ],
      ],
    );
  }

  /// .row 外壳：gap 10、min-height 36、padding 4/5/4/12、圆角 12；
  /// 非首行加 inset 0 1px 0 border-l1 的顶部发丝线（.row + .row，:133-135）。
  Widget _rowShell({
    required DshPalette pal,
    required bool first,
    required List<Widget> children,
  }) {
    return Container(
      constraints: const BoxConstraints(minHeight: kQueueRowMinHeight),
      padding: const EdgeInsets.fromLTRB(12, 4, 5, 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: first
            ? null
            : Border(top: BorderSide(color: pal.borderL1, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          for (int i = 0; i < children.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: 10),
            // 原版是 CSS flex：.attachments 是 flex:none + max-width:55%，
            // .preview 是 flex:1 1 auto（ui-conversation/src/client/queue/QueueDock.module.css:137-144、197-203）。
            // Flutter 里「别的子项先按自然宽度排、剩下的给出 Expanded」，
            // 所以这里把附件区包成 Flexible，等价于 flex:0 1 auto。
            children[i] is _QueueAttachments
                ? Flexible(child: children[i])
                : children[i],
          ],
        ],
      ),
    );
  }

  /// 附件区（ui-conversation/src/client/queue/QueueDock.tsx:210-229 / .attachments :137-148：gap 4、max-width 55%）。
  Widget _attachments(DshPalette pal, List<QueueAttachment> attachments) {
    final List<Widget> children = <Widget>[];
    for (int i = 0; i < attachments.length; i++) {
      final QueueAttachment a = attachments[i];
      if (i > 0) children.add(const SizedBox(width: 4));
      children.add(
        a.kind == QueueAttachmentKind.image ? _thumb(pal, a) : _fileChip(pal, a),
      );
    }
    return _QueueAttachments(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 180),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ),
    );
  }

  /// 缩略图（ui-conversation/src/client/queue/QueueDock.tsx:76-94 / .thumb :188-195：24x24、0.5 border-l1、圆角 4、cover）。
  Widget _thumb(DshPalette pal, QueueAttachment a) {
    final String? url = widget.resolveImageUrl?.call(a);
    final BorderRadius radius = BorderRadius.circular(DshRadius.xs);
    final BoxDecoration decoration = BoxDecoration(
      color: pal.bgBase,
      borderRadius: radius,
      border: Border.all(color: pal.borderL1, width: 0.5),
    );
    final Widget placeholder = Container(
      width: kQueueAttachmentHeight,
      height: kQueueAttachmentHeight,
      decoration: decoration,
    );
    if (url == null || url.isEmpty) {
      // 原版未解析/加载失败就是空占位框（:91-92 的 <span className={css.thumb} />）。
      return Semantics(label: QueueStrings.image, child: placeholder);
    }
    return Semantics(
      label: QueueStrings.image,
      child: ClipRRect(
        borderRadius: radius,
        child: Image.network(
          url,
          width: kQueueAttachmentHeight,
          height: kQueueAttachmentHeight,
          fit: BoxFit.cover,
          errorBuilder: (BuildContext _, Object _, StackTrace? _) => placeholder,
        ),
      ),
    );
  }

  /// 文件标识（ui-conversation/src/client/queue/QueueDock.tsx:66-74 / .file :150-186）。
  Widget _fileChip(DshPalette pal, QueueAttachment a) {
    return Semantics(
      label: QueueStrings.file(a.name),
      child: Container(
        height: kQueueAttachmentHeight,
        constraints: const BoxConstraints(minWidth: 74, maxWidth: 180),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.sm),
          border: Border.all(color: pal.borderL1, width: 0.5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 16,
              height: 16,
              child: Icon(
                Icons.insert_drive_file_outlined,
                size: 16,
                color: pal.labelTertiary,
              ),
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                a.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  // .fileName：font-xs-13 + label-primary-dimmed（:172-179）。
                  fontSize: 13,
                  height: 20 / 13,
                  color: queueLabelPrimaryDimmed(pal),
                ),
              ),
            ),
            const SizedBox(width: 4),
            Text(
              queueFileSizeText(a.bytes),
              style: TextStyle(
                // .fileSize：10px、label-tertiary（:181-186）。
                fontSize: 10,
                color: pal.labelTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 动作区（ui-conversation/src/client/queue/QueueDock.tsx:237-320 / .actions :205-210：gap 8、28x28 圆形按钮）。
  Widget _actions(
    DshPalette pal,
    QueueItem item, {
    required bool editing,
    required bool busy,
    required String? editable,
  }) {
    final List<Widget> children = <Widget>[];
    if (editing) {
      children.add(_QueueActionButton(
        key: const ValueKey<String>('queue-save'),
        glyph: Glyphs.check,
        label: QueueStrings.save,
        enabled: !busy && _editText.trim().isNotEmpty,
        onPressed: () {
          unawaited(_saveEdit());
        },
      ));
      children.add(_QueueActionButton(
        key: const ValueKey<String>('queue-cancel-edit'),
        glyph: Glyphs.close,
        label: QueueStrings.cancelEdit,
        enabled: !busy,
        onPressed: () => setState(() => _editingId = null),
      ));
    } else {
      children.add(_QueueActionButton(
        key: ValueKey<String>('queue-edit-$item.id'),
        glyph: Glyphs.edit,
        label: QueueStrings.edit,
        // 原版 title = text === null ? unsupported : undefined
        // （ui-conversation/src/client/queue/QueueDock.tsx:273-275）。
        title: editable == null ? QueueStrings.editUnsupported : null,
        enabled: !busy && editable != null,
        onPressed: editable == null ? null : () => _beginEdit(item),
      ));
      children.add(_QueueActionButton(
        key: ValueKey<String>('queue-remove-$item.id'),
        glyph: Glyphs.trash,
        size: 16,
        label: QueueStrings.remove,
        enabled: !busy,
        onPressed: () {
          unawaited(_applyAction(
            item.id,
            const QueueAction.remove(),
            QueueStrings.removeFailed,
          ));
        },
      ));
      children.add(_QueueActionButton(
        key: ValueKey<String>('queue-steer-$item.id'),
        glyph: Glyphs.send,
        label: QueueStrings.steer,
        // 原版 title = running ? undefined : steer.unavailable
        // （ui-conversation/src/client/queue/QueueDock.tsx:306）。
        title: widget.running ? null : QueueStrings.steerUnavailable,
        enabled: !busy && widget.running,
        onPressed: () {
          unawaited(_applyAction(
            item.id,
            const QueueAction.steer(),
            QueueStrings.steerFailed,
          ));
        },
      ));
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < children.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(width: 8),
          children[i],
        ],
      ],
    );
  }
}

/// 附件区的标记壳：只是让 `_rowShell` 能认出「这一格可以收缩」。
///
/// 原版是 CSS flex，.attachments 的 `flex: 0 1 180px` + `max-width: 55%`
/// 会让它在挤不动时先收缩；Flutter 的 Row 里必须显式包 Flexible 才有同样行为。
class _QueueAttachments extends StatelessWidget {
  const _QueueAttachments({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// 28x28 圆形图标按钮（.action，ui-conversation/src/client/queue/QueueDock.module.css:219-248）。
///
/// [enabled] 是公开的：测试可以直接钉住原版的两条门控
/// （含非文本内容时编辑禁用 :275、仅运行中可插话发送 :306），
/// 不必去猜渲染结果。
class _QueueActionButton extends StatelessWidget {
  const _QueueActionButton({
    super.key,
    required this.glyph,
    required this.label,
    required this.enabled,
    this.onPressed,
    this.size = 14,
    this.title,
  });

  final Glyph glyph;
  final String label;
  final bool enabled;
  final VoidCallback? onPressed;
  final double size;

  /// 原版按钮的 title：禁用态的原生悬停提示
  /// （ui-conversation/src/client/queue/QueueDock.tsx:275 / :306）。
  final String? title;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Tooltip(
      message: title ?? label,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: title ?? label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onPressed : null,
          child: SizedBox(
            width: kQueueActionSize,
            height: kQueueActionSize,
            child: Center(
              child: Opacity(
                // .action:disabled { opacity: 0.45 }（:245-248）。
                opacity: enabled ? 1.0 : 0.45,
                child: _SvgGlyphIcon(
                  glyph: glyph,
                  size: size,
                  color: pal.labelTertiary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 饱和度矩阵，对应 CSS saturate(1.5)。
List<double> _saturate(double s) {
  const double r = 0.2126;
  const double g = 0.7152;
  const double b = 0.0722;
  final double inv = 1 - s;
  return <double>[
    r * inv + s, g * inv, b * inv, 0, 0, //
    r * inv, g * inv + s, b * inv, 0, 0, //
    r * inv, g * inv, b * inv + s, 0, 0, //
    0, 0, 0, 1, 0, //
  ];
}

// ---------------------------------------------------------------- 图标

/// 一条 SVG 子路径 + 是否填充。
@immutable
class GlyphPart {
  const GlyphPart(this.path, {this.filled = false});
  final Path path;
  final bool filled;
}

/// 一个原版线性图标（viewBox + 若干子路径）。
@immutable
class Glyph {
  const Glyph(this.parts, this.viewBox);
  final List<GlyphPart> parts;
  final List<double> viewBox;
}

/// 原版 ui-primitives 的图标几何，逐字从桌面 web 包的图标表搬来
/// （index-*.js 的 "queue-outline" / "send-outline" / "trash-outline" /
/// "edit-outline" / "chevron-down-outline" / "chevron-up-outline" /
/// "check-outline" / "close-outline"，viewBox 全是 0 0 16 16）。
/// 本项目 dsh/icons.dart 只搬了界面真正用到的那些，队列这套不在其中，
/// 而它不在本作业的写域里，所以就地照抄，不改共享文件。
abstract final class Glyphs {
  /// queue-outline：外框 + 两条横线。
  static final Glyph queue = Glyph(
    <GlyphPart>[
      GlyphPart(_svgPath('M5 6.75H11')),
      GlyphPart(_svgPath('M5 9H8')),
      GlyphPart(_svgPath(
        'M2.37067 11.2497C1.5872 9.89252 1.32042 8.29798 1.61945 6.7597'
        'C1.91847 5.22141 2.76317 3.84293 3.99801 2.87809'
        'C5.23285 1.91325 6.7747 1.427 8.33964 1.50888'
        'C9.90458 1.59076 11.3873 2.23526 12.5147 3.32369'
        'C13.6422 4.41232 14.3384 5.8717 14.4751 7.43304'
        'C14.6118 8.99438 14.1797 10.5525 13.2585 11.8205'
        'C12.3372 13.0885 10.9889 13.9809 9.4617 14.3334'
        'C8.18666 14.6277 6.8587 14.529 5.64964 14.0601'
        'C5.17095 13.8745 4.76937 13.4929 4.26509 13.3963'
        'C3.67389 13.2832 2.95232 13.5595 2.0377 14.3334',
      )),
    ],
    const <double>[0, 0, 16, 16],
  );

  /// send-outline：上箭头（填充）+ 竖线。
  static final Glyph send = Glyph(
    <GlyphPart>[
      GlyphPart(
        _svgPath(
          'M6.97211 1.94476C7.55785 1.35914 8.50767 1.35919 9.09343 1.94476'
          'L13.921 6.77228L13.2138 7.47939L8.38632 2.65187'
          'C8.19108 2.45682 7.87443 2.45677 7.67922 2.65187'
          'L2.74397 7.58711L2.03687 6.88L6.97211 1.94476Z',
        ),
        filled: true,
      ),
      GlyphPart(_svgPath('M7.97571 14.5732L8.02421 2.34139')),
    ],
    const <double>[0, 0, 16, 16],
  );

  /// trash-outline：盖子 + 桶身 + 两条竖线。
  static final Glyph trash = Glyph(
    <GlyphPart>[
      GlyphPart(_svgPath('M1.28149 3.88831H14.7187')),
      GlyphPart(_svgPath(
        'M5.41602 3.88833V2.47962C5.41602 2.29282 5.52492 2.11366 5.71876 1.98157'
        'C5.9126 1.84948 6.17551 1.77527 6.44964 1.77527'
        'H9.55053C9.82466 1.77527 10.0876 1.84948 10.2814 1.98157'
        'C10.4753 2.11366 10.5842 2.29282 10.5842 2.47962V3.88833',
      )),
      GlyphPart(_svgPath(
        'M2.57349 3.88831L3.19366 13.2943C3.21937 13.5502 3.33952 13.7872'
        ' 3.53065 13.9593C3.72178 14.1313 3.97016 14.2259 4.22729 14.2246'
        'H11.7728C12.0299 14.2259 12.2783 14.1313 12.4694 13.9593'
        'C12.6605 13.7872 12.7807 13.5502 12.8064 13.2943L13.4266 3.88831',
      )),
      GlyphPart(_svgPath('M6.44946 6.98926V11.1238')),
      GlyphPart(_svgPath('M9.55054 6.98926V11.1238')),
    ],
    const <double>[0, 0, 16, 16],
  );

  /// edit-outline：笔身（填充）+ 笔杆斜线。
  static final Glyph edit = Glyph(
    <GlyphPart>[
      GlyphPart(
        _svgPath(
          'M8.85596 2.69971H4.19971C3.37141 2.69971 2.69992 3.37146 2.69971 4.19971'
          'V11.8003C2.69992 12.6285 3.37141 13.3003 4.19971 13.3003'
          'H11.8003C12.6283 13.2999 13.3001 12.6283 13.3003 11.8003'
          'V7.89893H14.3003V11.8003C14.3001 13.1806 13.1806 14.2999 11.8003 14.3003'
          'H4.19971C2.81913 14.3003 1.69992 13.1808 1.69971 11.8003'
          'V4.19971C1.69992 2.81918 2.81913 1.69971 4.19971 1.69971'
          'H8.85596V2.69971Z',
        ),
        filled: true,
      ),
      GlyphPart(_svgPath('M7.7849 8.23878L13.888 2.13574')),
    ],
    const <double>[0, 0, 16, 16],
  );

  /// check-outline。
  static final Glyph check = Glyph(
    <GlyphPart>[
      GlyphPart(_svgPath(
        'M2.25 8.5L5.4973 11.7473C5.9052 12.1552 6.5726 12.1344 6.9543 11.7018'
        'L13.75 4',
      )),
    ],
    const <double>[0, 0, 16, 16],
  );

  /// close-outline。
  static final Glyph close = Glyph(
    <GlyphPart>[
      GlyphPart(_svgPath('M2.5 2.5L13.5 13.5')),
      GlyphPart(_svgPath('M13.5 2.5L2.5 13.5')),
    ],
    const <double>[0, 0, 16, 16],
  );

  /// chevron-down-outline（viewBox 1 1 14 14，原版 icons 表里就是这个 viewBox）。
  static final Glyph chevronDown = Glyph(
    <GlyphPart>[
      GlyphPart(_svgPath(
        'M4 6L7.2929 9.2929C7.6834 9.6834 8.3166 9.6834 8.7071 9.2929L12 6',
      )),
    ],
    const <double>[1, 1, 14, 14],
  );

  /// chevron-up-outline。
  static final Glyph chevronUp = Glyph(
    <GlyphPart>[
      GlyphPart(_svgPath(
        'M12 10L8.7071 6.7071C8.3166 6.3166 7.6834 6.3166 7.2929 6.7071L4 10',
      )),
    ],
    const <double>[1, 1, 14, 14],
  );
}

/// 极简 SVG 路径解析：只支持这些图标用到的 M/L/C/H/V/Z 绝对坐标指令。
///
/// 不引第三方库：几何是死的；解析失败时返回已解析部分（不会崩）。
Path _svgPath(String d) {
  final Path path = Path();
  final List<Object> tokens = <Object>[];
  for (final RegExpMatch m in RegExp(r'([MCLHVZ])([^MCLHVZ]*)').allMatches(d)) {
    tokens.add(m.group(1)!);
    for (final RegExpMatch n in RegExp(r'-?\d+\.?\d*').allMatches(m.group(2)!)) {
      tokens.add(double.parse(n.group(0)!));
    }
  }
  double cx = 0;
  double cy = 0;
  int i = 0;
  String? cmd;
  while (i < tokens.length) {
    final Object t = tokens[i];
    if (t is String) {
      cmd = t;
      i++;
      if (cmd == 'Z') {
        path.close();
        cmd = null;
      }
      continue;
    }
    final double a = t as double;
    switch (cmd) {
      case 'M':
        if (i + 1 >= tokens.length) return path;
        final double b = tokens[i + 1] as double;
        path.moveTo(a, b);
        cx = a;
        cy = b;
        i += 2;
        cmd = 'L'; // M 之后的裸数值对按 L 处理（SVG 规则）。
        break;
      case 'L':
        if (i + 1 >= tokens.length) return path;
        final double b = tokens[i + 1] as double;
        path.lineTo(a, b);
        cx = a;
        cy = b;
        i += 2;
        break;
      case 'H':
        path.lineTo(a, cy);
        cx = a;
        i++;
        break;
      case 'V':
        path.lineTo(cx, a);
        cy = a;
        i++;
        break;
      case 'C':
        if (i + 5 >= tokens.length) return path;
        final double b1 = tokens[i + 1] as double;
        final double c1 = tokens[i + 2] as double;
        final double d1 = tokens[i + 3] as double;
        final double e1 = tokens[i + 4] as double;
        final double f1 = tokens[i + 5] as double;
        path.cubicTo(a, b1, c1, d1, e1, f1);
        cx = e1;
        cy = f1;
        i += 6;
        break;
      default:
        i++;
        break;
    }
  }
  return path;
}

/// 画一个 Glyph：描边宽 1.25（原版 Regular 档），非等比缩放时按
/// CSS non-scaling-stroke 口径反向补偿（与 dsh/icons.dart 的 DshIcon 同法）。
class _SvgGlyphIcon extends StatelessWidget {
  const _SvgGlyphIcon({
    required this.glyph,
    required this.color,
    this.size = 16,
  });

  final Glyph glyph;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _SvgGlyphPainter(glyph: glyph, color: color),
      ),
    );
  }
}

class _SvgGlyphPainter extends CustomPainter {
  const _SvgGlyphPainter({required this.glyph, required this.color});

  final Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final double vw = glyph.viewBox[2];
    final double vh = glyph.viewBox[3];
    final double sx = size.width / vw;
    final double sy = size.height / vh;
    final double s = (sx + sy) / 2;
    canvas.save();
    canvas.scale(sx, sy);
    canvas.translate(-glyph.viewBox[0], -glyph.viewBox[1]);
    for (final GlyphPart part in glyph.parts) {
      final Paint paint = Paint()..color = color;
      if (part.filled) {
        paint.style = PaintingStyle.fill;
      } else {
        paint.style = PaintingStyle.stroke;
        paint.strokeCap = StrokeCap.round;
        paint.strokeJoin = StrokeJoin.round;
        paint.strokeWidth = s > 0 ? 1.25 / s : 1.25;
      }
      canvas.drawPath(part.path, paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SvgGlyphPainter old) =>
      old.glyph != glyph || old.color != color;
}