import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/question.dart';
import '../dsh/theme.dart';
import 'motion.dart';

/// 交互问答面板，对应原版 ui-user-questions 的 QuestionComposer。
///
/// 与旧版的差别（都是为了贴近原版）：
/// - 原版是「一题一页」的分页卡片，不是把所有题堆在一张卡里；
///   页码在 footer（QuestionComposer.tsx:686-721）。
/// - 每题末尾有自定义答案输入框，有输入即视为已答
///   （QuestionComposer.tsx:635-681、question-reply.ts:91-99）。
/// - 卡片没有实画边框，发丝描边画在阴影里（QuestionComposer.module.css:22-26）。
///
/// 保持旧的公开签名（pending / pal / remainingMs / onSubmit / onDismiss），
/// 只把内部重写成分页 + 自定义答案。
class QuestionPanel extends StatefulWidget {
  const QuestionPanel({
    super.key,
    required this.pending,
    required this.pal,
    this.remainingMs,
    this.onSubmit,
    this.onDismiss,
  });

  final PendingQuestion pending;
  final DshPalette pal;

  /// 剩余作答时间（毫秒）；null 表示不计时。原版顶部有倒计时读秒。
  final int? remainingMs;

  /// 每题选中的 label 集合。
  ///
  /// 原版回传的是 {id, selected[], custom?}（QuestionComposer.tsx:385-396），
  /// 移植版的会话层只收 label 列表（client.dart:523-535），
  /// 所以自定义答案按原版「回答文本 = 选项 + 自定义」的拼法
  /// （question-reply.ts:91-99）折进这个列表，接口不变。
  final void Function(Map<String, List<String>> selected)? onSubmit;
  final VoidCallback? onDismiss;

  @override
  State<QuestionPanel> createState() => _QuestionPanelState();
}

class _QuestionPanelState extends State<QuestionPanel> {
  /// 当前页；原版同样用一个 index 游标（QuestionComposer.tsx:202）。
  int _index = 0;

  /// 题 id -> 已选 label 集合。
  final Map<String, Set<String>> _picked = {};

  /// 题 id -> 自定义答案输入框。
  final Map<String, TextEditingController> _custom = {};

  /// 被「跳过」的题 id：提交时该题回传空 selected（原版 skipped）。
  final Set<String> _skipped = {};

  /// 收起成标题条，给上面的对话留空间（QuestionComposer.tsx:246）。
  bool _minimized = false;

  /// 已点「慢慢回答」：倒计时不再显示。
  bool _holding = false;

  @override
  void initState() {
    super.initState();
    _resetDrafts();
  }

  @override
  void didUpdateWidget(covariant QuestionPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换了一批题就重置草稿：原版靠 key={question.key} 整棵重挂
    // （QuestionComposer.tsx:159）。
    if (!identical(oldWidget.pending, widget.pending)) {
      for (final c in _custom.values) {
        c.dispose();
      }
      _custom.clear();
      _picked.clear();
      _skipped.clear();
      _resetDrafts();
      _index = 0;
      _minimized = false;
      _holding = false;
    }
  }

  void _resetDrafts() {
    for (final q in widget.pending.questions) {
      _custom[q.id] = TextEditingController();
    }
  }

  @override
  void dispose() {
    for (final c in _custom.values) {
      c.dispose();
    }
    super.dispose();
  }

  // ------------------------------------------------------------ 状态判定

  /// 原版 answered：选了选项或输入了非空自定义答案（tsx:369-370）。
  bool _answeredAt(int i) {
    final q = widget.pending.questions[i];
    return (_picked[q.id]?.isNotEmpty ?? false) ||
        (_custom[q.id]?.text.trim().isNotEmpty ?? false);
  }

  /// 原版 completed：已答或被跳过（tsx:372）。
  bool _completedAt(int i) {
    final q = widget.pending.questions[i];
    return _answeredAt(i) || _skipped.contains(q.id);
  }

  /// 选项被点：单选覆盖并自动翻页，多选切换（tsx:357-367）。
  void _choose(QuestionItem q, String label) {
    setState(() {
      final set = _picked.putIfAbsent(q.id, () => <String>{});
      if (q.multiSelect) {
        if (!set.remove(label)) set.add(label);
      } else {
        set
          ..clear()
          ..add(label);
        // 单选下选选项会清掉自定义答案（原版 choose 的 custom: ''）。
        _custom[q.id]?.clear();
      }
      _skipped.remove(q.id);
      if (!q.multiSelect) _advance();
    });
  }

  /// 敲自定义答案：多选保留已勾选项，单选清空选项（tsx:434-442）。
  void _typeCustom(QuestionItem q, String value) {
    setState(() {
      if (!q.multiSelect && value.trim().isNotEmpty) {
        _picked[q.id]?.clear();
      }
      _skipped.remove(q.id);
    });
  }

  void _advance() {
    if (_index < widget.pending.questions.length - 1) _index++;
  }

  /// 跳过当前题：清空草稿并翻页；最后一题跳过即提交（tsx:450-461）。
  void _skip() {
    final qs = widget.pending.questions;
    final q = qs[_index];
    final isLast = _index == qs.length - 1;
    setState(() {
      _picked.remove(q.id);
      _custom[q.id]?.clear();
      _skipped.add(q.id);
      if (!isLast) _index++;
    });
    if (isLast) _submit();
  }

  /// 提交：有没答的题先跳到那道题；全部答完才回传（tsx:374-379）。
  void _submit() {
    final qs = widget.pending.questions;
    for (var i = 0; i < qs.length; i++) {
      if (!_completedAt(i)) {
        setState(() => _index = i);
        return;
      }
    }
    final selected = <String, List<String>>{};
    for (final q in qs) {
      final custom = _custom[q.id]?.text.trim() ?? '';
      final picked = _picked[q.id] ?? const <String>{};
      selected[q.id] = _skipped.contains(q.id)
          ? const <String>[]
          : [
              ...picked,
              if (custom.isNotEmpty) custom,
            ];
    }
    widget.onSubmit?.call(selected);
  }

  // ---------------------------------------------------------------- 渲染

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final qs = widget.pending.questions;
    if (qs.isEmpty) return const SizedBox.shrink();
    final q = qs[_index.clamp(0, qs.length - 1)];
    final total = qs.length;
    final controller = _custom[q.id];
    final height = MediaQuery.sizeOf(context).height;
    return Container(
      // 外层 16（任务规格）；原版 .frame 的 padding 是左右 16、上 6、下 10
      // （QuestionComposer.module.css:4-8），这里按规格统一成 16。
      margin: const EdgeInsets.all(16),
      // .card：max-height: min(60vh, 520px)（css:20），超出后正文自己滚。
      constraints: BoxConstraints(maxHeight: math.min(height * 0.6, 520)),
      decoration: BoxDecoration(
        color: pal.inputMajor,
        // .card border-radius: --dsw-radius-xl（css:24）。
        borderRadius: BorderRadius.circular(DshRadius.xl),
        // 原版 border: 0，发丝描边由 elevation 的 0 0 0 0.5px 阴影画
        // （css:22-26 + gradient-shadow-text.css:33-35：描边 + 两层极淡柔光）。
        boxShadow: [
          BoxShadow(color: pal.borderL2, spreadRadius: 0.5),
          const BoxShadow(
            color: Color(0x08000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
          const BoxShadow(color: Color(0x05000000), blurRadius: 16),
        ],
      ),
      // .card overflow: hidden —— 圆角要真的裁掉滚动内容。
      clipBehavior: Clip.antiAlias,
      // .card padding: 0 0 10px（css:21）。
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(pal, q, total),
          if (!_minimized) ...[
            Flexible(
              child: SingleChildScrollView(child: _body(pal, q, controller)),
            ),
            _footer(pal, total),
          ],
        ],
      ),
    );
  }

  /// 标题行：左 eyebrow + 题干，右侧收起 / 关闭。
  ///
  /// 原版（tsx:469-519）把倒计时与按钮放在同一行，是因为题干在正文里、
  /// header 只有 eyebrow；这里题干就在 header（任务规格），320 宽放不下，
  /// 倒计时与「慢慢回答」折到第二行右对齐。
  Widget _header(DshPalette pal, QuestionItem q, int total) {
    // eyebrow 只放题号（任务规格：1 / 3）；原版这里放 question.header
    // （QuestionComposer.module.css:93-99），移植版把 header 让给题号更省一行。
    final eyebrow = '$_index + 1 / $total';
    final remaining = widget.remainingMs;
    final showCountdown = remaining != null && !_holding;
    return Padding(
      // .header padding: 20px 20px 0 24px（css:85）；
      // 收起时正文不在，标题行要自己补底部内边距（css:52-54）。
      padding: EdgeInsets.fromLTRB(24, 20, 20, _minimized ? 14 : 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      eyebrow,
                      style: TextStyle(
                        // .eyebrow 11/16（css:93-99）。
                        fontSize: 11,
                        height: 16 / 11,
                        color: pal.labelCaption,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      q.question,
                      // .title 16/22 wt500（css:101-106）。
                      style: TextStyle(
                        fontSize: 16,
                        height: 22 / 16,
                        fontWeight: FontWeight.w500,
                        color: pal.labelPrimary,
                      ),
                      maxLines: _minimized ? 2 : 4,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              // headerActions gap 8（css:58-64）。
              const SizedBox(width: 8),
              _IconBtn(
                pal: pal,
                icon: _minimized
                    ? Icons.keyboard_arrow_up
                    : Icons.keyboard_arrow_down,
                iconSize: 18,
                onTap: () => setState(() => _minimized = !_minimized),
              ),
              const SizedBox(width: 8),
              _IconBtn(
                pal: pal,
                icon: Icons.close,
                iconSize: 15,
                onTap: widget.onDismiss,
              ),
            ],
          ),
          if (showCountdown) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Text(
                  '${(remaining / 1000).ceil()} 秒后继续工作',
                  style: TextStyle(
                    // .waitStatus 12/24（css:70-75）；≤5 秒转警示色。
                    fontSize: 12,
                    height: 24 / 12,
                    color:
                        remaining <= 5000 ? DshColors.warn : pal.labelTertiary,
                  ),
                ),
                const SizedBox(width: 8),
                _PillButton(
                  pal: pal,
                  label: '慢慢回答',
                  compact: true,
                  // 原版 takeTime 会停表并进入 held（tsx:488-492）；
                  // 移植版会话层没有对应 RPC，这里只收起本地倒计时。
                  onTap: () => setState(() => _holding = true),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// 正文：选项行 + 自定义答案。超长时只有这里滚动（css:224-231）。
  Widget _body(DshPalette pal, QuestionItem q, TextEditingController? custom) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          // .options margin 8 0 0 + padding 4 12（css:233-239）；行自身再 4px 外边距。
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < q.options.length; i++)
                _OptionRow(
                  pal: pal,
                  number: i + 1,
                  option: q.options[i],
                  selected: (_picked[q.id] ?? const <String>{})
                      .contains(q.options[i].label),
                  multi: q.multiSelect,
                  onTap: () => _choose(q, q.options[i].label),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
          child: _customRow(pal, q, custom),
        ),
      ],
    );
  }

  /// 自定义答案行：原版是「选项形状的一行 + 内联 textarea」，
  /// 聚焦或有内容时显示选中态（QuestionComposer.module.css:490-504）。
  /// 移植版只在有内容时给选中态：`focus-within` 需要额外包一层 Focus，
  /// 而 320 宽下聚焦高亮远比「有没有答案」次要。
  Widget _customRow(DshPalette pal, QuestionItem q, TextEditingController? c) {
    final active = c?.text.trim().isNotEmpty ?? false;
    return Container(
      constraints: const BoxConstraints(minHeight: 40),
      padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
      decoration: BoxDecoration(
        color: active ? pal.interactiveHover : Colors.transparent,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(
          color: active ? pal.borderL2 : Colors.transparent,
          width: 0.5,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (q.multiSelect)
            // .checkbox 14×14，勾选态跟随输入内容（tsx:644-652）。
            _CheckBox(pal: pal, checked: active)
          else
            // 单选行的指示块里换成铅笔（tsx:653-657）。
            Container(
              width: 20,
              height: 20,
              margin: const EdgeInsets.only(top: 2),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: active ? pal.labelPrimary : pal.modulePlatform,
                borderRadius: BorderRadius.circular(DshRadius.xs),
              ),
              child: Icon(
                Icons.edit_outlined,
                size: 12,
                color: active
                    ? pal.labelPrimaryForeground
                    : pal.labelSecondary,
              ),
            ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: c,
              // 原版 textarea 长到 6 行就不再长，之后自己滚
              // （css:528-542 max-height 144px / .fieldInput overflow-y auto）。
              minLines: 1,
              maxLines: 6,
              style: TextStyle(
                // .field > * 14/24（css:516-526）。
                fontSize: 14,
                height: 24 / 14,
                color: pal.labelPrimary,
              ),
              cursorColor: pal.businessPrimary,
              // .fieldInput::placeholder 用 label-caption（css:556-558）。
              decoration: InputDecoration(
                isDense: true,
                contentPadding: EdgeInsets.zero,
                border: InputBorder.none,
                hintText: '其他答案…',
                hintStyle: TextStyle(
                  fontSize: 14,
                  height: 24 / 14,
                  color: pal.labelCaption,
                ),
              ),
              onChanged: (v) => _typeCustom(q, v),
            ),
          ),
        ],
      ),
    );
  }

  /// footer：左分页，右跳过/提交（QuestionComposer.tsx:685-723）。
  Widget _footer(DshPalette pal, int total) {
    final canSubmit = _answeredAt(_index);
    return Padding(
      // .footer margin-top 12 + padding 0 24 0 19（css:583-591）。
      padding: const EdgeInsets.fromLTRB(19, 12, 24, 0),
      child: Row(
        children: [
          _IconBtn(
            pal: pal,
            icon: Icons.chevron_left,
            iconSize: 18,
            onTap: _index > 0 ? () => setState(() => _index--) : null,
          ),
          Padding(
            // .progress padding 0 4（css:188-197）。
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '$_index + 1 / $total',
              style: TextStyle(
                fontSize: 14,
                height: 24 / 14,
                fontWeight: FontWeight.w500,
                color: pal.labelSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          _IconBtn(
            pal: pal,
            icon: Icons.chevron_right,
            iconSize: 18,
            onTap: _index < total - 1 ? () => setState(() => _index++) : null,
          ),
          const Spacer(),
          // 窄屏（320）上「跳过 + 提交」会把提交挤出可视区，
          // 这里把间距和按钮内边距收紧，保证两个按钮都在屏内。
          _PillButton(pal: pal, label: '跳过', onTap: _skip, compact: true),
          const SizedBox(width: 8),
          _PillButton(
            pal: pal,
            label: '提交',
            // 当前题未回答就禁用；禁用态 opacity 0.4（Button.module.css:18-21）。
            onTap: canSubmit ? _submit : null,
            primary: true,
            compact: true,
          ),
        ],
      ),
    );
  }
}

/// 24×24 图标按钮（QuestionComposer.module.css:199-222）。
///
/// 禁用态原版用 label-dimmed，本移植版的 DshPalette 没有该语义名，
/// 用 labelTertiary 的 0.4 透明度近似。
class _IconBtn extends StatelessWidget {
  const _IconBtn({
    required this.pal,
    required this.icon,
    required this.iconSize,
    required this.onTap,
  });

  final DshPalette pal;
  final IconData icon;
  final double iconSize;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final color = onTap == null
        ? pal.labelTertiary.withValues(alpha: 0.4)
        : pal.labelTertiary;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 24,
        height: 24,
        child: Icon(icon, size: iconSize, color: color),
      ),
    );
  }
}

/// 按钮：compact 对应原版 sm（高 28、圆角 8、12px），
/// 否则 md（高 36、圆角 12、14px）（Button.module.css:23-34）。
class _PillButton extends StatelessWidget {
  const _PillButton({
    required this.pal,
    required this.label,
    required this.onTap,
    this.compact = false,
    this.primary = false,
  });

  final DshPalette pal;
  final String label;
  final VoidCallback? onTap;
  final bool compact;

  /// 主按钮：亮色 #0F1115、暗色 labelPrimary，字色取反。
  ///
  /// 来源：design-platform.css:203 brand-primary 亮=nb1000、:355 暗=nb50；
  /// :409 label-primary-foreground 暗=nb1000、:257 亮=nb00。
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final height = compact ? 28.0 : 36.0;
    final fontSize = compact ? 12.0 : 14.0;
    final fill = pal.dark ? pal.labelPrimary : DshColors.nb1000;
    final onFill = pal.labelPrimaryForeground;
    return Pressable(
      scale: 0.96,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Opacity(
          opacity: enabled ? 1 : 0.4,
          child: Container(
            height: height,
            // Button.module.css:15 / :32 —— 常规左右 14，紧凑左右 10。
            padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: primary ? fill : Colors.transparent,
              borderRadius: BorderRadius.circular(
                compact ? DshRadius.sm : DshRadius.md,
              ),
              // .outline 是内描边 0.5px border-l3（css:56-60）。
              border: primary
                  ? null
                  : Border.all(color: pal.borderL3, width: 0.5),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: fontSize,
                height: (compact ? 18 : 22) / fontSize,
                color: primary ? onFill : pal.labelPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一个选项行：高 40、圆角 12、左右内边距 8/12（css:241-267）。
class _OptionRow extends StatelessWidget {
  const _OptionRow({
    required this.pal,
    required this.number,
    required this.option,
    required this.selected,
    required this.multi,
    required this.onTap,
  });

  final DshPalette pal;
  final int number;
  final QuestionOption option;
  final bool selected;
  final bool multi;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        // 行间 4px 外边距（任务规格；原版是 .options 的 gap 1px）。
        margin: const EdgeInsets.symmetric(vertical: 4),
        constraints: const BoxConstraints(minHeight: 40),
        padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
        decoration: BoxDecoration(
          // .optionSelected 整行 interactive-bg-hover（css:269-281）。
          color: selected ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(
            color: selected && !multi ? pal.borderL2 : Colors.transparent,
            width: 0.5,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (multi)
              _CheckBox(pal: pal, checked: selected)
            else
              _NumberBadge(pal: pal, number: number, selected: selected),
            // .option gap 8（css:255-260）。
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    option.label,
                    // .optionLabel 14/24 wt500（css:362-366）。
                    style: TextStyle(
                      fontSize: 14,
                      height: 24 / 14,
                      fontWeight: FontWeight.w500,
                      color: pal.labelPrimary,
                    ),
                  ),
                  if (option.description.isNotEmpty)
                    Padding(
                      // .optionLine gap 2px（css:354-360）。
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        option.description,
                        // .description 13/20（css:378-397）。
                        style: TextStyle(
                          fontSize: 13,
                          height: 20 / 13,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 单选序号块：20×20、圆角 4、首行 2px 对齐（css:290-305）。
///
/// 未选底色用 nb100（任务规格；原版 .number 用 bg-module-platform = nb60）。
class _NumberBadge extends StatelessWidget {
  const _NumberBadge({
    required this.pal,
    required this.number,
    required this.selected,
  });

  final DshPalette pal;
  final int number;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 20,
      height: 20,
      margin: const EdgeInsets.only(top: 2),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: selected ? pal.labelPrimary : pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.xs),
      ),
      child: Text(
        '$number',
        style: TextStyle(
          fontSize: 12,
          height: 18 / 12,
          fontWeight: FontWeight.w500,
          color: selected
              ? pal.labelPrimaryForeground
              : pal.labelSecondary,
        ),
      ),
    );
  }
}

/// 多选方框：14×14 画在 20×20 的座位里，选中黑底白勾（css:307-343）。
class _CheckBox extends StatelessWidget {
  const _CheckBox({required this.pal, required this.checked});

  final DshPalette pal;
  final bool checked;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 20,
      height: 20,
      child: Padding(
        // 与 .number 同样的首行 2px 重新居中（css:307-318）。
        padding: const EdgeInsets.only(top: 2),
        child: Center(
          child: Container(
            width: 14,
            height: 14,
            decoration: BoxDecoration(
              color: checked ? pal.labelPrimary : Colors.transparent,
              borderRadius: BorderRadius.circular(DshRadius.xs),
              border: Border.all(
                color: checked ? pal.labelPrimary : pal.borderL4,
                width: 0.5,
              ),
            ),
            child: checked
                ? Icon(Icons.check,
                    size: 12, color: pal.labelPrimaryForeground)
                : null,
          ),
        ),
      ),
    );
  }
}
