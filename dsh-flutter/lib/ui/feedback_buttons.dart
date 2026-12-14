import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';

/// 消息反馈（点赞 / 点踩）按钮，对应原版
/// `packages/client/ui-message-feedback` 的 `MessageFeedbackActions`
/// 与 `FeedbackDialog`。
///
/// 行为对齐原版（`MessageFeedbackActions.tsx`）：
/// - 两个 16px 图标按钮，各 28×28 命中区、圆角 8（`.action`，CSS:7-23）；
/// - 未选中走 `label-tertiary`；已选中换实心图标并保持可辨识
///   （原版靠 `data-active`，TSX:96/111；本移植版另按任务规格用品牌蓝）；
/// - 点已选中的同一侧 = 撤销（`choose` -> `retract`，TSX:58-74）；
/// - 点未选中的点踩先弹反馈对话框，提交后才写入
///   （`choose` -> `openDialog`，TSX:63-67）；
/// - 首次交互前读一次 `messageFeedback/list`，把该条消息的已有反馈回填
///   （`seed`/`ensure`，TSX:41-46）。
///
/// 内核端点（本移植版扁平参数）：
///   `messageFeedback/list`   `{sessionId}` -> `{items:[...]}`
///   `messageFeedback/put`    `{request:{sessionId, messageId, rating, reasons?, detail?}}`
///   `messageFeedback/delete` `{sessionId, messageId}`
class FeedbackButtons extends StatefulWidget {
  const FeedbackButtons({
    super.key,
    required this.pal,
    required this.client,
    required this.sessionId,
    required this.messageId,
  });

  final DshPalette pal;
  final DshClient client;
  final String sessionId;

  /// 目标消息 id（原版 `messageId` prop）；只对持久化的助手消息有效。
  final String messageId;

  @override
  State<FeedbackButtons> createState() => _FeedbackButtonsState();
}

/// 评分取值，与内核一致（`MessageFeedbackRating` 的移植版字面量）。
const String _ratingLike = 'like';
const String _ratingDislike = 'dislike';

/// 对话框分类 chip：id 送内核，label 上屏。
///
/// 原版分类是 `FeedbackCategory` 的七个枚举（FeedbackDialog.tsx:23-32），
/// 任务规格给了这七个中文标签，一一对应。
class _FeedbackCategory {
  const _FeedbackCategory(this.id, this.label);

  final String id;
  final String label;
}

const List<_FeedbackCategory> _categories = [
  _FeedbackCategory('inaccurate', '不准确'),
  _FeedbackCategory('incomplete', '不完整'),
  _FeedbackCategory('off-topic', '答非所问'),
  _FeedbackCategory('bad-code', '有错误代码'),
  _FeedbackCategory('verbose', '太啰嗦'),
  _FeedbackCategory('misunderstood', '理解错了'),
  _FeedbackCategory('other', '其他'),
];

class _FeedbackButtonsState extends State<FeedbackButtons> {
  /// 当前已记录的评分；null 表示未记录。
  String? _rating;

  /// 请求在途：期间按钮禁用（原版 `disabled={pending}`，TSX:91/106）。
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant FeedbackButtons oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 列表里同一位置可能被另一条消息复用，换消息就要重读状态。
    if (oldWidget.messageId != widget.messageId ||
        oldWidget.sessionId != widget.sessionId) {
      _rating = null;
      unawaited(_load());
    }
  }

  /// 读一次本会话的反馈清单，回填本消息的选中态（原版 `ensure()`）。
  ///
  /// 原版是首次 hover/focus 才读；移动端没有 hover，挂载即读一次。
  Future<void> _load() async {
    try {
      final v = await widget.client.rpc('messageFeedback/list', {
        'sessionId': widget.sessionId,
      });
      final items = v['items'] as List? ?? const [];
      String? found;
      for (final raw in items) {
        final item = asMap(raw);
        if (item['messageId'] != widget.messageId) continue;
        final rating = item['rating'];
        if (rating is String && rating.isNotEmpty) found = rating;
      }
      if (!mounted) return;
      setState(() => _rating = found);
    } catch (_) {
      // 读失败不清空已有选中态，只提示（原版 `error.load`）。
      if (!mounted) return;
      _toast('反馈状态加载失败');
    }
  }

  void _toast(String text) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text)),
    );
  }

  /// 点按钮：同侧即撤销，异侧则写入选中的那一侧。
  ///
  /// 原版 `choose`（TSX:58-74）先 `ensure()` 再判断：
  /// 当前评分与点击一致 -> `retract`；否则打开对话框。
  Future<void> _choose(String rating) async {
    if (_busy) return;
    final current = _rating;
    if (current == rating) {
      await _mutate(() async {
        await widget.client.rpc('messageFeedback/delete', {
          'sessionId': widget.sessionId,
          'messageId': widget.messageId,
        });
        _rating = null;
      });
      return;
    }
    if (rating == _ratingDislike) {
      final draft = await showDialog<_FeedbackDraft>(
        context: context,
        builder: (_) => _FeedbackDialog(pal: widget.pal),
      );
      // 取消对话框即不记录任何反馈（原版 dismiss 丢弃草稿，dialog.ts:67-71）。
      if (draft == null || !mounted) return;
      await _put(rating, draft.reasons, draft.detail);
      return;
    }
    await _put(rating, const [], '');
  }

  /// 写入一条评分；换向时先删掉旧条目，两侧评分互斥。
  Future<void> _put(String rating, List<String> reasons, String detail) async {
    final previous = _rating;
    await _mutate(
      () async {
        if (previous != null && previous != rating) {
          await widget.client.rpc('messageFeedback/delete', {
            'sessionId': widget.sessionId,
            'messageId': widget.messageId,
          });
        }
        final request = <String, dynamic>{
          'sessionId': widget.sessionId,
          'messageId': widget.messageId,
          'rating': rating,
        };
        final chosen = reasons.where((r) => r.isNotEmpty).toList();
        if (chosen.isNotEmpty) request['reasons'] = chosen;
        final note = detail.trim();
        if (note.isNotEmpty) request['detail'] = note;
        await widget.client.rpc('messageFeedback/put', {'request': request});
        _rating = rating;
      },
      // 原版提交成功弹「感谢你的反馈」（locales.ts:20 `toast.recorded`）。
      done: rating == _ratingDislike ? '感谢你的反馈' : null,
    );
  }

  /// 统一处理在途标记、成功提示与失败 SnackBar（原版不静默失败）。
  Future<void> _mutate(
    Future<void> Function() action, {
    String? done,
  }) async {
    setState(() => _busy = true);
    try {
      await action();
      if (!mounted) return;
      if (done != null) _toast(done);
    } catch (_) {
      if (!mounted) return;
      // 原版 `error.generic`（locales.ts:23）。
      _toast('反馈保存失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 原版两个按钮之间间距 4（任务规格；原版 CSS 由行内 gap 统一给）。
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        _RatingButton(
          pal: pal,
          up: true,
          active: _rating == _ratingLike,
          enabled: !_busy,
          onTap: () => unawaited(_choose(_ratingLike)),
        ),
        _RatingButton(
          pal: pal,
          up: false,
          active: _rating == _ratingDislike,
          enabled: !_busy,
          onTap: () => unawaited(_choose(_ratingDislike)),
        ),
      ],
    );
  }
}

/// 单个评分按钮：28×28 命中区、圆角 8、16px 图标。
///
/// 原版 `.action`（MessageFeedbackActions.module.css:1-23）：
/// width/height 28、padding 6、border-radius `--dsw-radius-sm`(8)、
/// 静止色 label-tertiary；hover 垫 interactive-bg-hover（CSS:25-30），
/// 禁用态 opacity 0.4（CSS:32-35）。
class _RatingButton extends StatefulWidget {
  const _RatingButton({
    required this.pal,
    required this.up,
    required this.active,
    required this.enabled,
    required this.onTap,
  });

  final DshPalette pal;

  /// true = 点赞，false = 点踩。
  final bool up;
  final bool active;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_RatingButton> createState() => _RatingButtonState();
}

class _RatingButtonState extends State<_RatingButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 选中换实心图标（TSX:96/111 的 Fill/Outline 二选一）。
    final icon = widget.up
        ? (widget.active ? Icons.thumb_up : Icons.thumb_up_outlined)
        : (widget.active ? Icons.thumb_down : Icons.thumb_down_outlined);
    final color = widget.active ? pal.businessPrimary : pal.labelTertiary;
    return Semantics(
      button: true,
      selected: widget.active,
      label: widget.up
          ? (widget.active ? '取消标记' : '好的回答')
          : (widget.active ? '取消标记' : '有问题的回答'),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.enabled ? widget.onTap : null,
          child: Opacity(
            opacity: widget.enabled ? 1 : 0.4,
            child: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: _hover && widget.enabled
                    ? pal.interactiveHover
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(DshRadius.sm),
              ),
              child: Center(child: Icon(icon, size: 16, color: color)),
            ),
          ),
        ),
      ),
    );
  }
}

/// 对话框回传的草稿：多选分类 + 补充说明。
class _FeedbackDraft {
  const _FeedbackDraft(this.reasons, this.detail);

  final List<String> reasons;
  final String detail;
}

/// 点踩反馈对话框，对应原版 `FeedbackDialog`。
///
/// 尺寸来源 `FeedbackDialog.module.css`：
/// - 卡片圆角 `--dsw-radius-panel`(28)（CSS:3-7）；
/// - chip 高 28、左右 12、圆角 8、13/18（CSS:15-27），
///   选中态底色 `interactive-bg-hover` + 字 label-primary（任务规格）；
/// - 说明框 0.5 描边、圆角 16、内边距 12/14（CSS:62-80）。
class _FeedbackDialog extends StatefulWidget {
  const _FeedbackDialog({required this.pal});

  final DshPalette pal;

  @override
  State<_FeedbackDialog> createState() => _FeedbackDialogState();
}

class _FeedbackDialogState extends State<_FeedbackDialog> {
  final Set<String> _picked = <String>{};
  final TextEditingController _detail = TextEditingController();

  @override
  void dispose() {
    _detail.dispose();
    super.dispose();
  }

  void _submit() {
    Navigator.of(context).pop(
      _FeedbackDraft(
        _picked.toList(growable: false),
        _detail.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Dialog(
      backgroundColor: pal.bgBase,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshRadius.panel),
      ),
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 标题 13/18（任务规格；原版 Modal title 由 primitives 给字号）。
              Text(
                '是什么让这次回答不够好？',
                style: TextStyle(
                  fontSize: 13,
                  height: 18 / 13,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
              const SizedBox(height: 16),
              // 七个分类 chip，多选（原版 role=group，TSX:103-115）。
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [for (final c in _categories) _chip(pal, c)],
              ),
              // 原版说明框 margin-top 18（CSS:68）。
              const SizedBox(height: 18),
              _detailField(pal),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(
                      '取消',
                      style: TextStyle(fontSize: 14, color: pal.labelSecondary),
                    ),
                  ),
                  const SizedBox(width: 4),
                  TextButton(
                    onPressed: _submit,
                    child: Text(
                      '提交',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: pal.businessPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 一个分类 chip：未选只画 0.5 描边，选中垫 hover 底色。
  Widget _chip(DshPalette pal, _FeedbackCategory category) {
    final active = _picked.contains(category.id);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() {
        if (!_picked.remove(category.id)) _picked.add(category.id);
      }),
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.sm),
          border: Border.all(
            color: active ? pal.interactiveHover : pal.borderL3,
            width: 0.5,
          ),
        ),
        child: Text(
          category.label,
          style: TextStyle(
            fontSize: 13,
            height: 18 / 13,
            color: pal.labelPrimary,
          ),
        ),
      ),
    );
  }

  /// 补充说明输入框：3 行高、14/22、占位符 label-caption。
  Widget _detailField(DshPalette pal) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: TextField(
        controller: _detail,
        minLines: 3,
        maxLines: 3,
        cursorColor: pal.businessPrimary,
        style: TextStyle(fontSize: 14, height: 22 / 14, color: pal.labelPrimary),
        decoration: InputDecoration(
          isDense: true,
          contentPadding: EdgeInsets.zero,
          border: InputBorder.none,
          hintText: '补充说明（可选）',
          hintStyle: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelCaption,
          ),
        ),
      ),
    );
  }
}
