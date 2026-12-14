import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';

/// 下拉菜单的外观，对齐原版 `Menu` / `MenuSurface`。
///
/// 原版菜单是半透明毛玻璃面：
/// - 亮色 `--dsw-menu-surface-fill: rgba(252,253,254,0.7)`，
///   暗色 `rgba(48,49,54,0.64)`（`--dsw-specific-menu`）；
/// - 0.5px 描边 + `--dsw-elevation-prominent` 级投影，圆角 16；
/// - 面板 `padding: 4px`；
/// - 行 `min-height: 34px`、`padding: 6px 8px`、圆角 12；
/// - 菜单宽 `min(144px, 100vw-24px)` ~ `min(360px, 100vw-24px)`，
///   模型面板另放宽到 240~420、限高 360。
/// - 选中态**不用填充**，改为尾部 14px 对勾（原版 `Menu.module.css` 的
///   `.item[aria-checked]` 只画勾，不画底色）。
class DshMenuStyle {
  const DshMenuStyle._();

  /// 面板圆角：`--dsw-radius-lg` = 16。
  static const radius = 16.0;

  /// 面板内边距。
  static const panelPadding = EdgeInsets.all(4);

  /// 行最小高度。
  static const rowMinHeight = 34.0;

  /// 行内边距（原版 6px 8px）。
  static const rowPadding = EdgeInsets.symmetric(horizontal: 8, vertical: 6);

  /// 行圆角：`--dsw-radius-md` = 12。
  static const rowRadius = 12.0;
}

/// 菜单面板外壳。
class DshMenuPanel extends StatelessWidget {
  const DshMenuPanel({
    super.key,
    required this.pal,
    required this.child,
    this.minWidth = 144,
    this.maxWidth = 360,
    this.maxHeight,
  });

  final DshPalette pal;
  final Widget child;
  final double minWidth;
  final double maxWidth;
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    final vw = MediaQuery.sizeOf(context).width;
    final vh = MediaQuery.sizeOf(context).height;
    return Container(
      constraints: BoxConstraints(
        // 原版：`min(144px, calc(100vw - 24px))` 与 `min(360px, calc(100vw - 24px))`。
        minWidth: minWidth < vw - 24 ? minWidth : vw - 24,
        maxWidth: maxWidth < vw - 24 ? maxWidth : vw - 24,
        maxHeight: maxHeight ?? (vh - 36),
      ),
      padding: DshMenuStyle.panelPadding,
      decoration: BoxDecoration(
        color: pal.menuSurface,
        borderRadius: BorderRadius.circular(DshMenuStyle.radius),
        // 原版 border: 0，描边画在 shadow 的 0.5px 里。
        boxShadow: [
          BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
          const BoxShadow(
            color: Color(0x0A000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
          const BoxShadow(color: Color(0x0D000000), blurRadius: 20),
        ],
      ),
      child: SingleChildScrollView(child: child),
    );
  }
}

/// 菜单里的一行。
///
/// 选中态只画尾部对勾，不改底色（原版行为）；hover 才加底色。
class DshMenuItem extends StatefulWidget {
  const DshMenuItem({
    super.key,
    required this.pal,
    required this.label,
    required this.selected,
    required this.onTap,
    this.description,
    this.iconPath,
    this.iconViewBox,
  });

  final DshPalette pal;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// 第二行说明文字（preset 菜单用：原版 12/16、`label-caption`、可换行）。
  final String? description;

  /// 行首图标路径；null 表示纯文本行。
  final Path? iconPath;
  final List<double>? iconViewBox;

  @override
  State<DshMenuItem> createState() => _DshMenuItemState();
}

class _DshMenuItemState extends State<DshMenuItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          constraints: const BoxConstraints(minHeight: DshMenuStyle.rowMinHeight),
          padding: DshMenuStyle.rowPadding,
          decoration: BoxDecoration(
            color: _hover ? pal.interactiveHover : Colors.transparent,
            borderRadius: BorderRadius.circular(DshMenuStyle.rowRadius),
          ),
          child: Row(
            children: [
              if (widget.iconPath != null) ...[
                DshIcon(
                  path: widget.iconPath!,
                  viewBox: widget.iconViewBox ?? DshIcons.folderOpenVb,
                  size: 14,
                  color: pal.labelSecondary,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: widget.description == null
                    ? Text(
                        widget.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          height: 20 / 13,
                          color: pal.labelPrimary,
                        ),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            widget.label,
                            style: TextStyle(
                              fontSize: 13,
                              height: 20 / 13,
                              color: pal.labelPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.description!,
                            style: TextStyle(
                              fontSize: 12,
                              height: 16 / 12,
                              color: pal.labelCaption,
                            ),
                          ),
                        ],
                      ),
              ),
              if (widget.selected) ...[
                const SizedBox(width: 6),
                // 原版选中标记是 14px 对勾。
                DshIcon(
                  path: DshIcons.check,
                  viewBox: DshIcons.checkVb,
                  size: 14,
                  color: pal.labelPrimary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 菜单锚点：点触发器弹出 [DshMenuPanel]，点别处关闭。
///
/// 用 Flutter 自带的 [MenuAnchor]（Material 3，3.7+）作为定位与关闭地基，
/// 只覆盖面板样式与行样式。不用 `showMenu`：它强制 Material 的最小宽度
/// 与行高（48），压不到原版的 34。
class DshMenuAnchor extends StatelessWidget {
  const DshMenuAnchor({
    super.key,
    required this.pal,
    required this.child,
    required this.items,
    this.minWidth = 144,
    this.maxWidth = 360,
    this.maxHeight,
  });

  final DshPalette pal;
  final Widget child;

  /// 菜单项；每项是 (标签, 是否选中, 点击回调, 可选说明)。
  final List<DshMenuEntry> items;

  final double minWidth;
  final double maxWidth;
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      // 原版向下展开时距触发底边 4px、向上展开距顶边 4px。
      style: MenuStyle(
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStatePropertyAll(pal.menuSurface),
        elevation: const WidgetStatePropertyAll(0),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshMenuStyle.radius),
          ),
        ),
      ),
      menuChildren: [
        DshMenuPanel(
          pal: pal,
          minWidth: minWidth,
          maxWidth: maxWidth,
          maxHeight: maxHeight,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final it in items) ...[
                if (it.dividerBefore)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Container(height: 0.5, color: pal.borderL1),
                  ),
                DshMenuItem(
                  pal: pal,
                  label: it.label,
                  description: it.description,
                  selected: it.selected,
                  onTap: it.onTap,
                  iconPath: it.iconPath,
                  iconViewBox: it.iconViewBox,
                ),
              ],
            ],
          ),
        ),
      ],
      builder: (context, controller, _) {
        return GestureDetector(
          onTap: () {
            // 原版触发器再点一次是收起。
            if (controller.isOpen) {
              controller.close();
            } else {
              controller.open();
            }
          },
          behavior: HitTestBehavior.opaque,
          child: child,
        );
      },
    );
  }
}

/// 一个菜单项的数据。
class DshMenuEntry {
  const DshMenuEntry({
    required this.label,
    required this.selected,
    required this.onTap,
    this.description,
    this.iconPath,
    this.iconViewBox,
    this.dividerBefore = false,
  });

  /// 分隔线：把「动作行」（新建工作区等）与「选项行」隔开。
  const DshMenuEntry.action({
    required this.label,
    required this.onTap,
    this.iconPath,
    this.iconViewBox,
  })  : selected = false,
        description = null,
        dividerBefore = true;

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? description;

  /// 行首图标路径；null 表示纯文本行（选项行）。
  final Path? iconPath;
  final List<double>? iconViewBox;

  /// 在这一行上方画分隔线。
  final bool dividerBefore;
}
