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
    this.scrollable = true,
  });

  final DshPalette pal;
  final Widget child;
  final double minWidth;
  final double maxWidth;
  final double? maxHeight;

  /// 外层是否自带滚动（原版只有 `.scrollable .viewport` 才 overflow-y:auto）。
  /// 菜单内搜索时行区自己滚动，这里传 false，避免两个滚动视图嵌套。
  final bool scrollable;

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
      // 原版 `.scrollable .viewport` 只给「视口」限高滚动；菜单有搜索框时，
      // 滚动区是行区（见 `_menuRows` 的 ConstrainedBox + SingleChildScrollView），
      // 外层再套一个无约束的滚动视图会让触屏滚动落空。
      //
      // `primary: false` 是必须的：这个滚动视图是**面板自己**的滚动层，
      // 不能去抢页面根的 PrimaryScrollController。`MenuAnchor` 展开后的面板里
      // 自带一个 `Scrollbar`（它要求 PrimaryScrollController 上**只有**一个
      // ScrollPosition），本面板再挂一个就会抛
      // 「The PrimaryScrollController is attached to more than one ScrollPosition」。
      child: scrollable
          ? SingleChildScrollView(primary: false, child: child)
          : child,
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
    this.search,
    this.keepTriggerFocus = false,
  });

  final DshPalette pal;
  final Widget child;

  /// 菜单项；每项是 (标签, 是否选中, 点击回调, 可选说明)。
  final List<DshMenuEntry> items;

  final double minWidth;
  final double maxWidth;
  final double? maxHeight;

  /// 菜单内搜索（原版 `Menu.search`，tsx:208-235 的 prop）。缺省 = 不带搜索框。
  final DshMenuSearch? search;

  /// 打开面板时**不让触发按钮抢焦点**（缺省 false，保持既有行为）。
  ///
  /// 为什么要这一项：Material 的 [MenuAnchor] 在 `open()` 之后会下一帧给
  /// **触发按钮自己的 FocusNode** 发 `requestFocus()`（
  /// `material/menu_anchor.dart:2274-2283` 的 `_handleOpen`）。输入框有焦点、
  /// 软键盘开着时（真机 1.9.20），点「权限 / 思考 / 模型」chip 打开菜单，
  /// 这一下会把焦点从 TextField 挪到 chip 上 —— 软键盘收起，焦点/insets 变化
  /// 又让面板（以及 `+` 的菜单）随之关闭。
  ///
  /// 为真时把锚点包进 [ExcludeFocus]：面板内的焦点请求落空，输入框保持焦点 ——
  /// 与原版 InputBar 所有按钮的 `onMouseDown={keepFocus}` 同一语义。
  final bool keepTriggerFocus;

  /// 菜单行区：按搜索词过滤后的行 + 空态提示。
  ///
  /// 原版由调用方持有 `search.value` 并自行过滤（README「调用方负责筛选菜单项」）；
  /// [DshMenuSearch.filter] 给出同一过滤的默认实现，避免每个菜单各写一份。
  Widget _menuRows() {
    final DshMenuSearch? search = this.search;
    final List<DshMenuEntry> rows =
        search == null ? items : items.where((it) => search.matches(it)).toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 原版 TSX:656：无结果时在行区上方画「没有匹配项」。
        if (search != null && rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Text(
              search.emptyMessage,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary,
              ),
            ),
          ),
        // 原版 TSX:596：maxVisibleRows 把行区限高在 N 行、超出滚动。
        ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: _visibleRowsHeight(),
          ),
          child: SingleChildScrollView(
            // 行区是独立滚动层（原版 `.viewport` 自己的 overflow），
            // 不接管页面的 PrimaryScrollController。
            primary: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final it in rows) ...[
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
        ),
      ],
    );
  }

  /// 原版「输入框内按 Enter 激活滚动区里第一个可用结果」。
  ///
  /// 先失焦让输入法收起，再执行该行的 onTap；没有可见行时什么都不做。
  void _activateFirstRow() {
    final DshMenuSearch? search = this.search;
    if (search == null) return;
    final DshMenuEntry? first =
        items.where((DshMenuEntry it) => search.matches(it)).firstOrNull;
    if (first == null) return;
    search.focusNode?.unfocus();
    first.onTap();
  }

  /// 行区最大高度：原版 `--dsh-menu-visible-rows × --dsh-menu-row-height`
  /// （Menu.module.css 的 `max-height: calc(...)`），行高即 [DshMenuStyle.rowMinHeight]。
  double _visibleRowsHeight() {
    // 原版 maxVisibleRows 是行数（int），与行高相乘得到像素上限。
    final int? rows = search?.maxVisibleRows;
    if (rows == null) return maxHeight ?? double.infinity;
    final double capped = rows * DshMenuStyle.rowMinHeight;
    if (maxHeight == null) return capped;
    return capped < maxHeight! ? capped : maxHeight!;
  }

  /// 打开时把焦点移进搜索框（原版 TSX:388-396 的 effect）。
  ///
  /// 原版只在 `open && positioned && exiting === undefined && hasSearch` 时聚焦；
  /// Flutter 的 [MenuAnchor] 由 controller 表达同一状态，这里用 post-frame 回调在
  /// 面板挂载后执行一次，二次进入（已聚焦）不重复请求。
  void _focusSearchOnOpen(BuildContext context, MenuController controller) {
    if (search == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      if (!controller.isOpen) return;
      final FocusNode? node = search!.focusNode;
      if (node == null || node.hasFocus) return;
      node.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final Widget anchor = MenuAnchor(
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
          // 有搜索框时滚动的只有行区（原版 `.viewport { overflow-y:auto }`）。
          scrollable: search == null,
          // 原版 TSX:647-660：有 search 时先画 SearchField，再画行区。
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (search != null)
                DshMenuSearchField(
                  pal: pal,
                  search: search!,
                  onSubmit: _activateFirstRow,
                ),
              _menuRows(),
            ],
          ),
        ),
      ],
      builder: (context, controller, _) {
        // 原版 TSX:386-396：菜单打开且有搜索框时把焦点移进搜索框。
        _focusSearchOnOpen(context, controller);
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
    return keepTriggerFocus ? ExcludeFocus(child: anchor) : anchor;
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

/// 菜单内搜索的数据（原版 `Menu.search` 的 prop 形状，Menu.tsx:220-235）。
class DshMenuSearch {
  const DshMenuSearch({
    required this.value,
    required this.onChange,
    required this.label,
    this.clearLabel,
    this.emptyMessage = '没有匹配项',
    this.maxVisibleRows,
    this.focusNode,
  });

  /// 当前输入值（调用方持有）。
  final String value;

  /// 输入变化回调（原版 `onChange(value)`）。
  final ValueChanged<String> onChange;

  /// 本地化搜索标签（原版 `label`，同时作 placeholder 与 aria-label）。
  final String label;

  /// 清除键的本地化标签；null = 不出清除键（原版 `clearLabel`）。
  final String? clearLabel;

  /// 无结果时的提示（原版 `emptyMessage`）。
  final String emptyMessage;

  /// 行区最多可见行数（原版 `maxVisibleRows`）；null = 不限。
  final int? maxVisibleRows;

  /// 搜索框焦点节点；传入后菜单打开时会聚焦它（原版 TSX:388-396）。
  final FocusNode? focusNode;

  /// 这一行是否匹配当前搜索词：标签与说明都参与（大小写不敏感）。
  ///
  /// 原版把过滤交给调用方；这里给出默认实现，调用方仍可通过 [DshMenuAnchor.items]
  /// 预过滤结果，或直接用 [matches]。
  bool matches(DshMenuEntry entry) {
    final String query = value.trim().toLowerCase();
    if (query.isEmpty) return true;
    if (entry.label.toLowerCase().contains(query)) return true;
    final String? description = entry.description;
    return description != null && description.toLowerCase().contains(query);
  }
}

/// 菜单顶部固定的搜索框（原版 `SearchField`，SearchField.tsx:12-40，
/// 尺寸见 SearchField.module.css：高度 = 行高 + 3px + 0.5px，底部 0.5px 分隔线）。
class DshMenuSearchField extends StatefulWidget {
  const DshMenuSearchField({
    super.key,
    required this.pal,
    required this.search,
    this.onSubmit,
  });

  final DshPalette pal;
  final DshMenuSearch search;

  /// 输入框里按 Enter：原版是「激活滚动区首个可用结果」（README 的 Menu.search 段）。
  final VoidCallback? onSubmit;

  @override
  State<DshMenuSearchField> createState() => _DshMenuSearchFieldState();
}

class _DshMenuSearchFieldState extends State<DshMenuSearchField> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.search.value);

  @override
  void didUpdateWidget(DshMenuSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final String next = widget.search.value;
    if (_controller.text != next) {
      // 受控输入框：调用方改了值（例如清除键）时把文本同步过去。
      _controller.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final DshMenuSearch search = widget.search;
    // CSS：height: calc(var(--dsh-search-field-height, 32px) + 3px + 0.5px)，
    // 菜单内 `--dsh-search-field-height` 取行高 34。
    const double fieldHeight = 34;
    return Container(
      height: fieldHeight + 3 + 0.5,
      padding: const EdgeInsets.only(left: 8, right: 8, bottom: 3),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: pal.borderL2, width: 0.5),
        ),
      ),
      child: Row(
        children: [
          // 前置放大镜 14px（CSS `.leading { width: 14px }`）。
          SizedBox(
            width: 14,
            height: 14,
            child: Center(
              child: DshIcon(
                path: DshIcons.search,
                viewBox: DshIcons.searchVb,
                size: 14,
                color: pal.labelTertiary,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: TextField(
              focusNode: search.focusNode,
              controller: _controller,
              // 原版 `@media (pointer: coarse) { .input { font-size: 16px } }`：
              // 触屏防缩放；桌面档 13/20。
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelPrimary,
              ),
              decoration: InputDecoration.collapsed(
                hintText: search.label,
                hintStyle: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelTertiary,
                ),
              ),
              onChanged: search.onChange,
              onSubmitted: (_) => widget.onSubmit?.call(),
            ),
          ),
          if (search.clearLabel != null) ...<Widget>[
            const SizedBox(width: 6),
            // CSS `.clear { width: 24px; height: 24px }`。
            SizedBox(
              width: 24,
              height: 24,
              child: Semantics(
                button: true,
                label: search.clearLabel,
                child: Tooltip(
                  message: search.clearLabel!,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      // 原版 clearSearch：先清空、再把焦点还给搜索框（TSX:601-604）。
                      search.onChange('');
                      search.focusNode?.requestFocus();
                    },
                    child: Center(
                      child: DshIcon(
                        path: DshIcons.close,
                        viewBox: DshIcons.closeVb,
                        size: 12,
                        color: pal.labelSecondary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
