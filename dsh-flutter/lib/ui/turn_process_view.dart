import 'package:material_ui/material_ui.dart';

import '../dsh/chat_process_seat.dart';
import '../dsh/icons.dart';
import '../dsh/theme.dart';
import '../dsh/turn_process.dart';
import 'motion.dart';

/// 整轮过程控件（原版 `TurnProcessNodeView`，`TurnProcessNodeView.tsx:10-62`）。
///
/// 原版依据（逐条照抄）：
///   * `:14` `open = !turnProcess.foldable || turnProcess.open`；
///   * `:18` 轮未结束 → 整行 `null`（运行中不画这一行）；
///   * `:19` `canCollapse = foldable && hasContent && !turnProcessAlwaysOpen(node)`；
///   * `:20-25` 文案四档：`aborted/interrupted` →「已停止」；`error` →「处理失败」；
///     缺时长 →「已完成」；否则「已完成，用时 N」（时长 `max(1000, end-start)`）；
///   * `:26`「Other end reasons retain elapsed time; only stops and failure replace it」；
///   * `:36` 无障碍公告 `role="status" aria-live="polite"`；
///   * `:45-50` 无 canCollapse 时 `disabled`，点击 `setOpen(!open)`。
///
/// 尺寸（`TurnProcessNodeView.module.css`）：
///   * `:7-8` 高度 `calc(33px + font-delta)`、`padding: 0 0 8px`；
///   * `:10` 底部 `0.5px solid border-l2` 分隔线；
///   * `:12` `color: label-tertiary`、`:30-33` chevron 14×14 + `margin-left: 4px`；
///   * `:43-50` label 单行省略、行高 24。
class TurnProcessView extends StatelessWidget {
  const TurnProcessView({
    super.key,
    required this.seat,
    required this.info,
    required this.onToggle,
  });

  /// 开合事实（[turnProcessSeat] 的产物）。
  final TurnProcessSeat seat;

  /// 这一轮的过程事实（`turn/start`/`turn/end` 折出来的 `TurnProcessInfo`）。
  final TurnProcessInfo info;

  final VoidCallback onToggle;

  /// 文案（原版 `TurnProcessNodeView.tsx:20-33` 的 label 分支，实现见
  /// `turn_process.dart:152-158` 的 [turnProcessLabel]）。
  String get label => turnProcessLabel(info);

  @override
  Widget build(BuildContext context) {
    if (!seat.renderable) {
      // 原版 `:18`：`turn?.status !== 'closed'` 时返回 null。
      return const SizedBox.shrink();
    }
    final DshPalette pal = DshPalette.of(context);
    final bool reduce = reduceMotionOf(context);
    final String announcement = info.stopped
        ? kTurnProcessStopped
        : info.failed
        ? kTurnProcessFailed
        : kTurnProcessWorked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 原版 `:36`：一次性的无障碍公告（画面上不可见）。
        Semantics(
          liveRegion: true,
          child: SizedBox(
            width: 0,
            height: 0,
            child: Text(announcement, style: const TextStyle(fontSize: 0)),
          ),
        ),
        Semantics(
          button: true,
          enabled: seat.canCollapse,
          expanded: seat.effectiveOpen,
          label: label,
          child: InkWell(
            onTap: seat.canCollapse ? onToggle : null,
            child: Container(
              // `:7-8`：高度 33、下内边距 8；`:10` 底部 0.5 分隔线。
              height: 33,
              padding: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: pal.borderL2, width: 0.5),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      label,
                      style: TextStyle(
                        color: pal.labelTertiary,
                        fontSize: 14,
                        height: 24 / 14,
                      ),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (seat.canCollapse) ...<Widget>[
                    const SizedBox(width: 4),
                    // `:30-33`：14×14，`[data-open]` 时旋转 180（`:39-41`）。
                    AnimatedRotation(
                      turns: seat.effectiveOpen ? 0.5 : 0.0,
                      duration: reduce
                          ? Duration.zero
                          : const Duration(milliseconds: 100),
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: DshIcon(
                          path: DshIcons.chevronDown,
                          viewBox: DshIcons.chevronDownVb,
                          size: 14,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
