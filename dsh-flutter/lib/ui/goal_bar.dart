import 'package:material_ui/material_ui.dart';

import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'motion.dart';

/// 目标条：浮在输入卡上方的一条 36px 窄条。
///
/// 原版 ui-goal 的 GoalBar（GoalBar.tsx:43-49,137、GoalBar.module.css:19-73）：
///   * 高 36，宽 = 输入卡宽 − 4×8，水平居中；
///   * padding: 4px 5px 4px 12px、圆角 --dsw-radius-md(12)、底 input-major、
///     0.5px border-l1；
///   * 图标 14 + 阶段标签 13/24 w500 + 目标文本 13/20 单行省略；
///   * 右端图标按钮：编辑 / 清除 / 暂停-恢复（GoalBar.tsx:142-169 的 DOM 顺序）。
///
/// 阶段文案照抄原版四档（locales.ts:5-8）：
///   * active -> 进行中的目标；active 且进程内 disarmed -> 待继续的目标
///     （GoalBar.tsx:37-41 的 activeLabel）；
///   * paused -> 已暂停的目标；
///   * blocked -> 受阻的目标；
///   * complete -> **整条不渲染**（GoalBar.tsx:87），由调用方过滤，不在这里画。
///
/// 受阻原因：原版把它放在条容器的 title 属性上（GoalBar.tsx:130,136），
/// 浏览器里是悬浮提示。移动端没有 hover，所以这里做两件事：
///   1. 用 Tooltip 复刻 title（长按可见，文案含 code 与 message）；
///   2. 把 message 内联显示在条的中段（原版同一位置放的是 objective）——
///      移动端窄条放不下两段文字，受阻时「为什么卡住」比「目标是什么」更被需要。
/// 这是**有意的移动端呈现差异**，数据口径与原版一致（都读 GoalView.blockedReason）。
///
/// 错误槽位：原版把写操作失败内联在条里（GoalBar.tsx:47,70,100,140 的
/// actionError，红色 12/20 单行省略），本组件的 [actionError] 就是那个槽位。
///
/// **complete / block 两个按钮没有原版 UI 依据**：原版 GoalBar 只有编辑/清除/
/// 暂停-恢复三个动作（slots.ts:48-60 的 GoalBarActions 也只有这四个 verb，
/// 没有 complete/block）。原版的 complete/block 入口在模型工具
/// （dsh-tool-goal/src/index.ts:294-299 的 update_goal action=complete|blocked）
/// 与轮次驱动（dsh-goal-round-driver/src/index.ts:183/215/431）里，人是够不着的。
/// 本内核没有进程内服务层、也还没有这两个工具，所以由本内核把 goals/complete /
/// goals/block 开成 RPC 端点（dsh-core-cpp/src/core/agent_ops.cc:1421-1539），
/// UI 是这两条端点上**唯一**的人类入口 —— 否则 blocked 状态永远产生不出来，
/// 用户分不清「完成」与「卡住」。
class GoalBar extends StatelessWidget {
  const GoalBar({
    super.key,
    required this.pal,
    required this.goal,
    this.onTogglePause,
    this.onEdit,
    this.onClear,
    this.busy = false,
    this.actionError,
  });

  final DshPalette pal;
  final GoalInfo goal;
  final VoidCallback? onTogglePause;
  final VoidCallback? onEdit;
  final VoidCallback? onClear;

  /// 标记完成（goals/complete）。原版无此按钮，理由见类注释。

  /// 标记受阻（goals/block）。只在 active 阶段可用：内核只允许 active -> blocked
  /// （agent_ops.cc:1512-1514，对应原版 index.ts:415-417）。

  /// 是否有一次写操作在途：原版 pending 期间所有按钮 disabled
  /// （GoalBar.tsx:107,155,163），禁用态 opacity 0.4（GoalBar.module.css:129-132）。
  final bool busy;

  /// 最近一次写操作的失败文本；null 表示没有错误。
  final String? actionError;

  /// 阶段标签（原版 PHASE_LABELS + activeLabel，GoalBar.tsx:30-41）。
  String get _phaseLabel {
    switch (goal.phase) {
      case 'active':
        return goal.activation == 'disarmed' ? '待继续的目标' : '进行中的目标';
      case 'paused':
        return '已暂停的目标';
      case 'blocked':
        return '受阻的目标';
      case 'complete':
        return '已完成的目标';
    }
    // 原版 GoalPhase 是闭合联合；这里兜底不猜具体阶段，只给一个中性词。
    return '目标';
  }

  /// 条的悬浮/长按提示（原版 title 属性，GoalBar.tsx:130）：只有受阻时才有。
  String? get _title {
    final reason = goal.blockedReason;
    if (!goal.isBlocked || reason == null) return null;
    return '${reason.code}: ${reason.message}';
  }

  /// 条中段的文本：有错误显示错误；受阻显示原因；否则显示目标正文。
  ({String text, bool isError}) get _middle {
    final error = actionError;
    if (error != null) return (text: error, isError: true);
    if (goal.isBlocked) {
      final reason = goal.blockedReason;
      // 内核保证了 blocked 必带 reason（fold 拒绝缺字段的 blocked 快照），
      // 真拿到空值说明数据异常，也要能看出来是「受阻」而不是空白。
      return (text: reason?.message ?? '受阻（内核未给出原因）', isError: true);
    }
    return (text: goal.objective, isError: false);
  }

  @override
  Widget build(BuildContext context) {
    // 原版：resume = phase !== 'active' || activation === 'disarmed'
    // （GoalBar.tsx:132）。所以 blocked 阶段显示的是「恢复」而不是「暂停」——
    // 内核只允许 active -> paused（agent_ops.cc:1309-1311），画成暂停必然点不通。
    final resume = goal.phase != 'active' || goal.activation == 'disarmed';
    final middle = _middle;
    final bar = Container(
      height: 36,
      padding: const EdgeInsets.fromLTRB(12, 4, 5, 4),
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL1, width: 0.5),
      ),
      child: Row(
        children: [
          Icon(Icons.flag_outlined, size: 14, color: pal.labelTertiary),
          const SizedBox(width: 6),
          Text(
            _phaseLabel,
            style: TextStyle(
              fontSize: 13,
              height: 24 / 13,
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              middle.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: middle.isError ? 12 : 13,
                height: middle.isError ? 20 / 12 : 20 / 13,
                color: middle.isError ? DshColors.error : pal.labelSecondary,
              ),
            ),
          ),
          if (onEdit != null) _icon(pal, Icons.edit_outlined, '编辑目标', onEdit!),
          if (onClear != null) _icon(pal, Icons.close, '清除目标', onClear!),
          if (onTogglePause != null)
            _icon(
              pal,
              resume ? Icons.play_arrow : Icons.pause,
              resume ? '恢复目标' : '暂停目标',
              onTogglePause!,
            ),
          // 两个终态入口（原版无对应按钮，见类注释）。complete 从
          // active/paused/blocked 都允许（agent_ops.cc:1456-1459）；
          // block 只从 active 允许（agent_ops.cc:1512-1514），其余阶段不画。
          // 原版 GoalBar 非编辑态**只有三个按钮**：
          //   action.edit / action.clear / (pause|resume)
          // 依据：dsh-client-ui-goal/src/client/GoalBar.tsx:145-165 只注册了
          // 这两个 aria-label 与一个 toggleLabel；且该插件用到的 Remote 只有
          //   goals.get / edit / pause / resume / clear
          // （src/client/index.ts 的 ctx.remote.goals.* 全集）——
          // **没有 complete、也没有 block**，所以原版 UI 从不提供这两个动作。
          //
          // 这两个按钮是本实现自创的，并在 320px 屏上把目标正文挤到只剩
          // 43px（实测：标签 79 + 正文 43 + 5 个按钮各 24 = 242px）。
          // 已移除：完成/受阻只能由 Agent 或 /goal 命令驱动，与桌面一致。
        ],
      ),
    );
    final title = _title;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: title == null
          ? bar
          : Tooltip(
              message: title,
              child: bar,
            ),
    );
  }

  /// 一个 24×24 的图标按钮。
  ///
  /// 原版是 28×28 + gap 8（GoalBar.module.css:98-131），本版沿用既有的 24×24
  /// 紧凑档（A5-ui #53 已登记该差异）；busy 时按原版 disabled 的 opacity 0.4
  /// 处理（GoalBar.module.css:129-132）。
  Widget _icon(
    DshPalette pal,
    IconData icon,
    String tip,
    VoidCallback onTap,
  ) {
    final enabled = !busy;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Pressable(
        scale: 0.9,
        child: Tooltip(
          message: tip,
          child: GestureDetector(
            onTap: enabled ? onTap : null,
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              width: 24,
              height: 24,
              child: Icon(icon, size: 14, color: pal.labelTertiary),
            ),
          ),
        ),
      ),
    );
  }
}


