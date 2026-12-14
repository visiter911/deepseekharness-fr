import 'package:material_ui/material_ui.dart';

import '../dsh/reference_item.dart';
import '../dsh/theme.dart';
import 'menu.dart';

/// `@` 引用菜单：浮在输入卡上方，列出文件 / 会话候选。
///
/// 对应原版 `ui-input-trigger` 的 `MenuView`（`@` 与 `/` 共用同一套面板）：
///   * `showGroupTitle: false` —— 引用菜单不显示分组标题（`ui-reference/index.ts:92-95`）；
///   * 行高 34、`padding 6 8`、圆角 12；
///   * 行内是「图标 14 + 名称（max 40% 面板宽）+ 右侧描述 12/18」；
///   * 目录行额外给一个 Tab 键帽与 chevron（`MenuView.module.css:231-285`）。
class ReferenceMenu extends StatelessWidget {
  const ReferenceMenu({
    super.key,
    required this.pal,
    required this.items,
    required this.query,
    required this.onPick,
    this.activeIndex = 0,
  });

  final DshPalette pal;
  final List<ReferenceItem> items;
  final String query;
  final ValueChanged<ReferenceItem> onPick;
  final int activeIndex;

  @override
  Widget build(BuildContext context) {
    final matched = items.where((i) => i.matches(query)).toList(growable: false);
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
              for (var i = 0; i < matched.length; i++)
                _row(pal, matched[i], i == activeIndex),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(DshPalette pal, ReferenceItem item, bool active) {
    final icon = switch (item.kind) {
      ReferenceKind.file => Icons.insert_drive_file_outlined,
      ReferenceKind.directory => Icons.folder_outlined,
      ReferenceKind.session => Icons.chat_bubble_outline,
    };
    return GestureDetector(
      onTap: () => onPick(item),
      behavior: HitTestBehavior.opaque,
      child: Container(
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: active ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.md),
        ),
        child: Row(
          children: [
            Icon(icon, size: 14, color: pal.labelSecondary),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            const Spacer(),
            if (item.description != null && item.description!.isNotEmpty)
              Flexible(
                child: Text(
                  item.description!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelCaption,
                  ),
                ),
              ),
            if (item.isDirectory) ...[
              const SizedBox(width: 6),
              // Tab 键帽：原版提示「按 Tab 钻进该目录」。
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  border: Border.all(color: pal.borderL3, width: 0.5),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  'Tab',
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
              Icon(Icons.chevron_right, size: 18, color: pal.labelCaption),
            ],
          ],
        ),
      ),
    );
  }
}
