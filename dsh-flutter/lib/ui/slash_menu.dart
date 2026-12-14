import 'package:material_ui/material_ui.dart';

import '../dsh/slash_command.dart';
import '../dsh/theme.dart';
import 'menu.dart';

/// 斜杠命令菜单：浮在输入卡上方。
///
/// 对应原版 `ui-input-trigger` 的 MenuView：
///   * 触发条件是输入框里出现 `/` 且光标在它后面、`/` 前是空白或行首；
///   * 只显示名称或别名以输入为前缀的项；
///   * 上下键移动、Enter 选中、Esc 关闭；
///   * 面板宽 240~420、限高 280，行高 34，行内是「/名字  标题」+ 说明。
class SlashMenu extends StatelessWidget {
  const SlashMenu({
    super.key,
    required this.pal,
    required this.commands,
    required this.query,
    required this.onPick,
    this.activeIndex = 0,
  });

  final DshPalette pal;
  final List<SlashCommand> commands;
  final String query;
  final ValueChanged<SlashCommand> onPick;
  final int activeIndex;

  @override
  Widget build(BuildContext context) {
    final matched = commands.where((c) => c.matches(query)).toList(growable: false);
    if (matched.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: DshMenuPanel(
          pal: pal,
          minWidth: 240,
          maxWidth: 420,
          maxHeight: 280,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                child: Text(
                  '命令',
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: pal.labelCaption,
                  ),
                ),
              ),
              for (var i = 0; i < matched.length; i++)
                _row(pal, matched[i], i == activeIndex),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(DshPalette pal, SlashCommand cmd, bool active) {
    return GestureDetector(
      onTap: () => onPick(cmd),
      behavior: HitTestBehavior.opaque,
      child: Container(
        constraints: const BoxConstraints(minHeight: DshMenuStyle.rowMinHeight),
        padding: DshMenuStyle.rowPadding,
        decoration: BoxDecoration(
          color: active ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshMenuStyle.rowRadius),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '/${cmd.name}',
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    cmd.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelPrimary,
                    ),
                  ),
                  if (cmd.description.isNotEmpty)
                    Text(
                      cmd.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        height: 16 / 11,
                        color: pal.labelCaption,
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
