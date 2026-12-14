/// 时间节点的三件 UI：执行位置行、菜单卡、日期/时钟行、保存底栏。
///
/// 逐条照抄原版 dsh-client-ui-schedule 的这几处：
///   * TaskEditorFields.tsx:149-151 targetLabel；:176-190 执行位置行；
///   * TaskEditorFields.tsx:214-235 日期行 / 时间行（只读值 + 图标，点开弹出选择器）；
///   * TaskManagerPage.module.css:824-847 —— ruleRow 48 高、0.5px border-l3 分隔、
///     标签 14px；:864-932 ruleValue / ruleValueFace / ruleCurrent；
///   * TaskManagerPage.module.css:1292-1317 —— saveFooter / saveNotice；
///     :1331-1339 detailNotice；:1320-1328 saveFailure；
///   * TaskMenu.module.css:10-36, 91-111, 148-159 —— 菜单卡内边距 4、圆角 16、行 34 高；
///   * TaskMenu.module.css:188-193 —— 分组标题 11px/15px label-tertiary。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'schedule_editor_state.dart';

// ------------------------------------------------------------------ 菜单行

/// 菜单里的一行（原版 TaskMenu.tsx:19-30 的 TaskMenuItem）。
@immutable
class ScheduleMenuRow {
  const ScheduleMenuRow({
    required this.id,
    required this.label,
    required this.selected,
    this.description,
    this.danger = false,
  });

  final String id;
  final String label;
  final bool selected;

  /// 第二行灰色说明（执行位置用它放 host.targetHelp，原版
  /// TaskManagerPage.module.css:118-128：12px / 18px / label-secondary）。
  final String? description;

  /// 破坏性行：error 色（原版 TaskMenu.module.css:168-180）。
  final bool danger;
}

/// 就地展开的菜单卡（原版 TaskMenu.module.css:10-36：内边距 4、圆角 16、
/// specific-menu 底面；行 34 高，见同文件 :96-111）。
class ScheduleMenuCard extends StatelessWidget {
  const ScheduleMenuCard({
    super.key,
    required this.pal,
    required this.items,
    required this.onSelect,
    this.title,
  });

  final DshPalette pal;
  final List<ScheduleMenuRow> items;
  final ValueChanged<String> onSelect;

  /// 分组标题（原版 TaskMenu.tsx:273 的 label 行）。
  final String? title;

  @override
  Widget build(BuildContext context) {
    final String? heading = title;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: pal.menuSurface,
          borderRadius: BorderRadius.circular(DshRadius.lg),
          boxShadow: <BoxShadow>[
            BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
            const BoxShadow(
              color: Color(0x0A000000),
              blurRadius: 8,
              offset: Offset(0, 3),
            ),
            const BoxShadow(color: Color(0x0D000000), blurRadius: 20),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (heading != null)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Text(
                  heading,
                  style: TextStyle(
                    fontSize: 11,
                    height: 15 / 11,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
            for (final ScheduleMenuRow row in items)
              _ScheduleMenuRowTile(
                pal: pal,
                row: row,
                onTap: () => onSelect(row.id),
              ),
          ],
        ),
      ),
    );
  }
}

class _ScheduleMenuRowTile extends StatefulWidget {
  const _ScheduleMenuRowTile({
    required this.pal,
    required this.row,
    required this.onTap,
  });

  final DshPalette pal;
  final ScheduleMenuRow row;
  final VoidCallback onTap;

  @override
  State<_ScheduleMenuRowTile> createState() => _ScheduleMenuRowTileState();
}

class _ScheduleMenuRowTileState extends State<_ScheduleMenuRowTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final ScheduleMenuRow row = widget.row;
    final Color ink = row.danger ? DshColors.error : pal.labelPrimary;
    final Widget label = Text(
      row.label,
      style: TextStyle(fontSize: 13, height: 20 / 13, color: ink),
    );
    final String? description = row.description;
    final Widget body = description == null
        ? label
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              label,
              const SizedBox(height: 2),
              Text(
                description,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelSecondary,
                ),
              ),
            ],
          );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 34),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: _hover ? pal.interactiveHover : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
          child: Row(
            children: <Widget>[
              Expanded(child: body),
              if (row.selected) ...<Widget>[
                const SizedBox(width: 6),
                Icon(Icons.check, size: 14, color: pal.labelPrimary),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ 执行位置行

/// 执行位置行（原版 TaskEditorFields.tsx:176-190，经 RuleSelectRow 渲染）。
///
/// 行结构照 RuleSelectRow.tsx:30-35：左 label，右「当前值 + 下箭头」的面。
/// 原版这一行是一枚菜单触发器；手机端在行下方就地展开同一张菜单卡。
class ScheduleTargetRow extends StatefulWidget {
  const ScheduleTargetRow({
    super.key,
    required this.pal,
    required this.currentSessionId,
    required this.target,
    required this.onPick,
    this.enabled = true,
  });

  final DshPalette pal;

  /// 当前任务绑定的会话 id；空串表示没有「当前关联会话」这一档
  /// （原版 TaskEditorFields.tsx:151 与 :178）。
  final String currentSessionId;
  final ScheduleTarget target;
  final ValueChanged<ScheduleTarget> onPick;
  final bool enabled;

  @override
  State<ScheduleTargetRow> createState() => _ScheduleTargetRowState();
}

class _ScheduleTargetRowState extends State<ScheduleTargetRow> {
  bool _open = false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final bool enabled = widget.enabled;
    final List<ScheduleTarget> items =
        scheduleTargetItems(widget.currentSessionId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          height: kScheduleRuleRowHeight,
          child: MouseRegion(
            onEnter: (_) => setState(() => _hover = enabled),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled ? () => setState(() => _open = !_open) : null,
              child: Row(
                children: <Widget>[
                  Text(
                    kScheduleTargetRowLabel,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.6,
                      color: enabled ? pal.labelPrimary : pal.labelTertiary,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    constraints: const BoxConstraints(minHeight: 32),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: _hover || _open
                          ? pal.interactiveHover
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          scheduleTargetLabel(widget.target),
                          style: TextStyle(
                            fontSize: 14,
                            height: 1.6,
                            color: enabled
                                ? pal.labelPrimary
                                : pal.labelTertiary,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.keyboard_arrow_down,
                          size: 14,
                          color: pal.labelTertiary,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_open)
          ScheduleMenuCard(
            pal: pal,
            items: <ScheduleMenuRow>[
              for (final ScheduleTarget item in items)
                ScheduleMenuRow(
                  id: scheduleTargetWire(item),
                  label: scheduleTargetLabel(item),
                  description: scheduleTargetHelp(item).isEmpty
                      ? null
                      : scheduleTargetHelp(item),
                  selected: item == widget.target,
                ),
            ],
            onSelect: (String id) {
              setState(() => _open = false);
              for (final ScheduleTarget item in items) {
                if (scheduleTargetWire(item) == id) {
                  widget.onPick(item);
                  return;
                }
              }
            },
          ),
        Divider(height: 0.5, thickness: 0.5, color: pal.borderL3),
      ],
    );
  }
}

// ------------------------------------------------------------------ 取时行

/// 哪一行：日期或时间（原版 TaskEditorFields.tsx:214 与 :225 两个 ruleRow）。
enum ScheduleTimeRow { date, time }

/// 日期行 / 时间行（原版 TaskEditorFields.tsx:214-235）。
///
/// 右侧是只读值加一枚 14px 图标；点击由 onOpen 打开对应选择器。
class ScheduleTimeField extends StatelessWidget {
  const ScheduleTimeField({
    super.key,
    required this.pal,
    required this.row,
    required this.value,
    required this.onOpen,
    this.enabled = true,
  });

  final DshPalette pal;
  final ScheduleTimeRow row;

  /// 行右侧的只读值。
  final String value;
  final VoidCallback onOpen;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final IconData icon = switch (row) {
      ScheduleTimeRow.date => Icons.calendar_today_outlined,
      ScheduleTimeRow.time => Icons.schedule,
    };
    final String label = switch (row) {
      ScheduleTimeRow.date => kScheduleDateRowLabel,
      ScheduleTimeRow.time => kScheduleTimeRowLabel,
    };
    final Color ink = enabled ? pal.labelPrimary : pal.labelTertiary;
    return InkWell(
      onTap: enabled ? onOpen : null,
      child: SizedBox(
        height: kScheduleRuleRowHeight,
        child: Row(
          children: <Widget>[
            Text(
              label,
              style: TextStyle(fontSize: 14, height: 1.6, color: ink),
            ),
            const Spacer(),
            Text(
              value,
              style: TextStyle(fontSize: 14, height: 1.6, color: ink),
            ),
            const SizedBox(width: 6),
            Icon(icon, size: 14, color: pal.labelTertiary),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ 保存底栏

/// 保存底栏（原版 TaskDetail.tsx:413-420 + TaskManagerPage.module.css:1292-1317）。
///
/// 左端是「有未保存的修改」（12px label-tertiary），右端是「放弃」与
/// 「保存修改」两枚 32 高、13px 的按钮；保存按钮为 primary 填充。
class ScheduleSaveFooter extends StatelessWidget {
  const ScheduleSaveFooter({
    super.key,
    required this.pal,
    required this.dirty,
    required this.canSave,
    required this.canDiscard,
    required this.saving,
    required this.onSave,
    required this.onDiscard,
  });

  final DshPalette pal;
  final bool dirty;
  final bool canSave;
  final bool canDiscard;
  final bool saving;
  final VoidCallback onSave;
  final VoidCallback onDiscard;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(kScheduleSaveFooterPadding),
      decoration: BoxDecoration(
        color: pal.bgBase,
        border: Border(top: BorderSide(color: pal.borderL4, width: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              scheduleSaveNotice(dirty: dirty),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: kScheduleNoticeFontSize,
                height: 1.6,
                color: pal.labelTertiary,
              ),
            ),
          ),
          ScheduleFooterButton(
            pal: pal,
            text: kScheduleCancelText,
            onTap: canDiscard ? onDiscard : null,
            primary: false,
          ),
          const SizedBox(width: 8),
          ScheduleFooterButton(
            pal: pal,
            text: scheduleSaveButtonText(saving: saving),
            onTap: canSave ? onSave : null,
            primary: true,
          ),
        ],
      ),
    );
  }
}

/// 底栏的一枚按钮：32 高、横内边距 12、圆角 16、13px（原版
/// TaskManagerPage.module.css:96-102 的 headerAction 尺寸与 :1304-1307 的按钮高）。
class ScheduleFooterButton extends StatelessWidget {
  const ScheduleFooterButton({
    super.key,
    required this.pal,
    required this.text,
    required this.onTap,
    required this.primary,
  });

  final DshPalette pal;
  final String text;
  final VoidCallback? onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    final Color fill;
    if (!primary) {
      fill = Colors.transparent;
    } else if (enabled) {
      fill = pal.buttonInfoFill;
    } else {
      fill = pal.modulePlatform;
    }
    final Color ink;
    if (primary) {
      ink = enabled ? pal.labelOnColor : pal.labelTertiary;
    } else {
      ink = enabled ? pal.labelPrimary : pal.labelTertiary;
    }
    return SizedBox(
      height: kScheduleSaveButtonHeight,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(16),
            border: primary
                ? null
                : Border.all(color: pal.borderL2, width: 0.5),
          ),
          child: Text(
            text,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              fontWeight: primary ? FontWeight.w500 : FontWeight.w400,
              color: ink,
            ),
          ),
        ),
      ),
    );
  }
}

/// 失败 / 冲突提示（原版 TaskManagerPage.module.css:1319-1339：
/// 失败是 error 色 12px；冲突带一枚 outline 的「保留修改并复核」按钮）。
class ScheduleEditorNotice extends StatelessWidget {
  const ScheduleEditorNotice({
    super.key,
    required this.pal,
    required this.text,
    this.reapplyLabel,
    this.onReapply,
  });

  final DshPalette pal;
  final String text;

  /// 冲突态才有：原版 host.reapply（TaskDetail.tsx:382-387）。
  final String? reapplyLabel;
  final VoidCallback? onReapply;

  @override
  Widget build(BuildContext context) {
    final String label = reapplyLabel ?? '';
    final VoidCallback? reapply = onReapply;
    final bool conflict = label.isNotEmpty && reapply != null;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            text,
            style: TextStyle(
              fontSize: kScheduleNoticeFontSize,
              height: 1.6,
              color: conflict ? pal.labelSecondary : DshColors.error,
            ),
          ),
          if (conflict) ...<Widget>[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: ScheduleFooterButton(
                pal: pal,
                text: label,
                onTap: reapply,
                primary: false,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
