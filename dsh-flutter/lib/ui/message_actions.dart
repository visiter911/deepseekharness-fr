import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 消息动作行：复制 / 分支 / 时间。
///
/// 对应原版 `packages/client/ui-chat/src/client/chat/MessageIconActions.tsx`
/// 与 `MessageIconActions.module.css`：一行 28px 高的图标簇，
/// 复制成功后在原位换成对勾，助手侧可挂「从这里分支」，末尾可挂时间戳。
///
/// 尺寸全部来自原版 CSS（`MessageIconActions.module.css`）：
/// - 行：`height: 28px`、`gap: 8px`（L5-10）；
/// - 按钮：28×28、`border-radius: var(--dsw-radius-sm)`（L63-75）；
/// - 图标：15px（L78-81），静止色 `label-tertiary`；
/// - hover/press 底色 `interactive-bg-hover`（L89-94）。
class MessageActions extends StatefulWidget {
  const MessageActions({
    super.key,
    required this.pal,
    required this.text,
    this.timeMs,
    this.isAssistant = false,
    this.onFork,
    this.extra,
    this.usageAction,
  });

  final DshPalette pal;

  /// 复制动作写入剪贴板的原文（原版 `text` prop，TSX:15）。
  final String text;

  /// 消息时间戳（Unix epoch ms）；为空则不渲染时间文本（TSX:16）。
  final int? timeMs;

  /// 是否助手侧（决定是否出现「分支」按钮）。
  ///
  /// 注意：**不负责布局偏移**。原版 `MessageIconActions.module.css:1-3` 明写
  /// 偏移归父模块（父侧真实值见 `TurnTailNodeView.module.css:7-12`：
  /// margin-top 4、margin-left -6，由 chat_row.dart 施加）。
  final bool isAssistant;

  /// 分支回调；为空则不渲染分支按钮（TSX:20-21）。
  final VoidCallback? onFork;

  /// 额外动作（如反馈按钮），按原版座位插在复制与分支之间（TSX:65）。
  final Widget? extra;

  /// 图标行尾部的本轮用量入口（原版 TurnUsagePanel 那颗按钮）。
  ///
  /// 座位逐字照原版 `MessageIconActions.tsx:85-87`：`clock === 'end'` 时
  /// 用量与时间戳一起包进 `.endInfo`（`MessageIconActions.module.css:30-37`：
  /// inline-flex、居中、gap 8、min-width 0、margin-left 8、色 label-tertiary）。
  /// 原版在菜单/时间之前给出这个槽（`:85-87`），所以它排在时间戳**之前**。
  /// null = 本轮没有可用用量，原版此时不画（`TurnTailNodeView.tsx:74-76`）。
  final Widget? usageAction;

  @override
  State<MessageActions> createState() => _MessageActionsState();
}

class _MessageActionsState extends State<MessageActions> {
  /// 复制成功反馈的存活时长。
  ///
  /// 原版 `use-clipboard-copy.ts:37-40` 是 1s；移动端 300ms 足够看清，
  /// 且不长时间占住按钮位，按任务规格取 300ms。
  static const _copiedMs = 300;

  bool _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    // 组件先于定时器销毁时必须撤销，否则回调打到已卸载的 State。
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: _copiedMs), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 原版 `.actions` 是 flex + gap 8；顺序 复制 → extra → 分支 → 时间
    // （TSX:59-88），时间固定在动作簇末尾。
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        // 复制：成功后 300ms 内换对勾，色走 success（原版换的是
        // `IconCheckOutlineRegular`，没有额外着色）。
        _ActionButton(
          pal: pal,
          icon: _copied ? Icons.check : Icons.copy_outlined,
          label: _copied ? '已复制' : '复制',
          color: _copied ? DshColors.success : null,
          onTap: _copy,
        ),
        if (widget.extra != null) widget.extra!,
        if (widget.isAssistant && widget.onFork != null)
          _ActionButton(
            pal: pal,
            icon: Icons.call_split,
            label: '分支',
            onTap: widget.onFork!,
          ),
        // `.endInfo`：用量 + 时间共用一个 inline 组（原版 TSX:85-87）。
        if (widget.usageAction != null || widget.timeMs != null)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                if (widget.usageAction != null) widget.usageAction!,
                if (widget.timeMs != null)
                  _TimeLabel(pal: pal, timeMs: widget.timeMs!),
              ],
            ),
          ),
      ],
    );

    // 这里**不带任何布局偏移**：原版把这个组件写成纯 chrome，
    // 由父模块负责偏移 —— `MessageIconActions.module.css:1-3` 开头就写明
    // 「Parent modules own layout offsets via the composed className」，
    // 所以 `.actions` 本身只有 flex/height/gap（:5-10），没有任何 margin。
    // 助手侧的偏移在父模块 `TurnTailNodeView.module.css:7-12`
    // （margin-top: 4; margin-left: -6），由调用方 chat_row.dart 施加。
    //
    // 早先这里自己又加了一遍 top:16 + 左移 -6，叠加调用方的同款偏移后
    // 变成正文→动作行 32px、左移 -12px（实测 32，见 task-45 报告），
    // 与原版 16 不符。现在统一由父侧承担。
    //
    // isAssistant 仍保留：它决定是否显示「分支」按钮（TSX:66-81 只在
    // onBranch 存在时渲染，助手侧才有）。
    return row;
  }
}

/// 单个动作按钮：28×28、圆角 8、15px 图标。
class _ActionButton extends StatefulWidget {
  const _ActionButton({
    required this.pal,
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  final DshPalette pal;
  final IconData icon;

  /// 无障碍名字（原版 `aria-label`，TSX:61/72）。
  final String label;
  final VoidCallback onTap;

  /// 固定色（如复制成功的对勾）；为空则按状态取 token。
  final Color? color;

  @override
  State<_ActionButton> createState() => _ActionButtonState();
}

class _ActionButtonState extends State<_ActionButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final active = _hover || _pressed;
    // 静止 label-tertiary；hover/press 才升到 label-primary 并垫底色
    // （`MessageIconActions.module.css:73, 89-94`）。
    final color = widget.color ?? (active ? pal.labelPrimary : pal.labelTertiary);
    return Semantics(
      button: true,
      label: widget.label,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onTap,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: active ? pal.interactiveHover : Colors.transparent,
              borderRadius: BorderRadius.circular(DshRadius.sm),
            ),
            child: Center(child: Icon(widget.icon, size: 15, color: color)),
          ),
        ),
      ),
    );
  }
}

/// 时间文本：11/16，`label-caption`，不可点（原版 `.timeStart`/`.timeEnd`
/// 是 span 而不是 button，`MessageIconActions.module.css:13-28`）。
class _TimeLabel extends StatelessWidget {
  const _TimeLabel({required this.pal, required this.timeMs});

  final DshPalette pal;
  final int timeMs;

  @override
  Widget build(BuildContext context) {
    return Text(
      formatMessageClock(timeMs),
      maxLines: 1,
      softWrap: false,
      style: TextStyle(fontSize: 11, height: 16 / 11, color: pal.labelCaption),
    );
  }
}

/// 同一天只给 `HH:mm`；跨天补 `MM-DD`。
///
/// 原版 `message-chrome.ts:86-99` 还区分「同年 → md」与「跨年 → ymd」，
/// 移动端消息列表跨度有限，这里统一 `MM-DD`，不做年份分支。
String formatMessageClock(int timeMs, {DateTime? now}) {
  final d = DateTime.fromMillisecondsSinceEpoch(timeMs);
  final n = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final clock = '${two(d.hour)}:${two(d.minute)}';
  final sameDay = d.year == n.year && d.month == n.month && d.day == n.day;
  return sameDay ? clock : '${two(d.month)}-${two(d.day)} $clock';
}
