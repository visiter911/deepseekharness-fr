/// 会话内创建的任务卡片（turn tail 的那张卡）。
///
/// 逐条照抄原版 `ui-schedule/src/client/ScheduleCreateCard.tsx:46-86` 与
/// `ui-schedule/src/client/ScheduleCreateCard.module.css`：
///   * 卡片 8 10 内边距、6 间距、0.5px border-l1 描边、圆角 lg、卡片底色；
///   * 行高至少 44、行首 40×40 圆角 10 的图标块；
///   * 标题 13/20 w500、频率 10/16 tertiary、右侧「打开」胶囊；
///   * 认不出任务时原样给结果文本（11/16 tertiary，可换行）。
/// 文案：`ui-schedule/src/client/task-manager-locales.ts` 的 zh 字典
/// （`:332` card.open / `:333` card.openLabel / `:334` card.deleted）。
///
/// × 原引用写 `task-manager-locales.ts:326/:327/:328` 且把 card.openLabel 挂到
/// `ScheduleCreateCard.module.css:327`（该 CSS 共 131 行，且里面没有任何 openLabel）——
/// 是键名与本文件里的行号标注串了行。实际键在 zh 字典（`:332-334`），
/// card.openLabel 的取值点本身在 `ScheduleCreateCard.tsx:59`。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'schedule_turn_card_model.dart';

const String kScheduleCardOpenText = '打开'; // card.open（task-manager-locales.ts:332）
const String kScheduleCardDeletedText = '已删除'; // card.deleted（task-manager-locales.ts:334）

/// 卡片打开按钮的无障碍名（原版 card.openLabel，
/// `ui-schedule/src/client/task-manager-locales.ts:333`；取值点在
/// `ui-schedule/src/client/ScheduleCreateCard.tsx:59`）。
String scheduleCardOpenLabel(String title) => '打开任务详情：$title';

/// --dsw-alias-card-fill：亮 neutral-50、暗 neutral-850（design-platform.css:220 / :372）。
/// DshPalette 没有这一档，按 token 字面值写。
Color scheduleCardFill(DshPalette pal) =>
    pal.dark ? const Color(0xFF212123) : const Color(0xFFFAFAFA);

/// --dsw-alias-card-tile-fill：亮是 neutral-00 50% 混合、暗是 5%（:222 / :374）。
Color scheduleCardTileFill(DshPalette pal) =>
    pal.dark ? const Color(0x0DFFFFFF) : const Color(0x80FFFFFF);

/// 一张创建卡（原版 ScheduleCreateCard.tsx:46-86）。
class ScheduleCreateCard extends StatelessWidget {
  const ScheduleCreateCard({
    super.key,
    required this.pal,
    required this.model,
    this.currentTask,
    this.deleted = false,
    this.onOpen,
    this.frequencyOf,
  });

  final DshPalette pal;
  final ScheduleCardModel model;

  /// 复核后的 catalog 记录；null 表示调用写下的任务已不在目录里（已删除）。
  /// 未复核（读还没落定）时调用方传 model.task。
  final Map<String, dynamic>? currentTask;
  final bool deleted;
  final VoidCallback? onOpen;
  final String Function(Map<String, dynamic>)? frequencyOf;

  @override
  Widget build(BuildContext context) {
    final Map<String, dynamic>? task = currentTask ?? model.task;
    final bool openable = scheduleCardOpenable(task, deleted: deleted);
    final String title = scheduleCardTitle(model, task);
    final String? subtitle = scheduleCardSubtitle(
      task,
      deleted: deleted,
      frequencyOf: frequencyOf,
    );
    final List<Widget> row = <Widget>[
      // 行首 40×40 的图标块（CSS:56-67）。
      Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: scheduleCardTileFill(pal),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: pal.borderL1, width: 0.5),
        ),
        child: Icon(Icons.schedule, size: 18, color: pal.labelSecondary),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
            if (subtitle != null)
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  height: 16,
                  color: pal.labelTertiary,
                ),
              ),
          ],
        ),
      ),
      if (openable && onOpen != null)
        Semantics(
          button: true,
          label: scheduleCardOpenLabel(title),
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: onOpen,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              height: 28,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: pal.borderL2, width: 0.5),
              ),
              child: Text(
                kScheduleCardOpenText,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ),
        ),
    ];
    final String? output = model.output;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: scheduleCardFill(pal),
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL1, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Row(
              children: row,
            ),
          ),
          if (task == null && output != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                output,
                style: TextStyle(
                  fontSize: 11,
                  height: 16,
                  color: pal.labelTertiary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}