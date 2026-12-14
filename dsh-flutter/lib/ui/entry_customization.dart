/// 界面自定义：左侧栏 / 会话视图 / 右侧栏三处「更多」菜单里的自定义行。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
/// - 行结构：dsh-client-ui-entry-customization/src/client/EntryMenuContent.tsx
///   （:10 三个 region，:38-39 moreEntries 与 browsable，:41-69 行渲染）
/// - 尺寸：同包 src/client/EntryMenu.module.css:1-32（逐条标在下方）
/// - 行外观：dsh-client-ui-primitives/src/Menu.module.css:178-193（.item）
///   与 :254-274（.itemIcon/.check），越界行为由 ui-primitives/MenuRow.tsx:35-57 给出
/// - 注册位置：同包 src/client/index.ts:54-65（三个 slot）与 :40-53（注入的动作）
/// - 文案：同包 src/client/locales.ts:2-21 的 zh 字典，逐字照抄
/// - 图标几何：dsh-client-ui-primitives/src/icons/artwork.ts
///   （pin-outline、plugin-pinwheel-outline、plus-outline、check-outline）
///
/// 它到底改什么：原版这三处菜单**不修改任何配置**，只是把
///   1. 未固定的侧栏面板行（点击打开、可固定到侧栏）；
///   2. 被折叠的会话视图行（点击打开）；
///   3. 「浏览更多插件」「创建你的插件」两个动作行；
/// 画进各自区域的「更多」菜单。也就是说「界面自定义」= 入口菜单的行集合，
/// 不是设置项。
///
/// 宿主能力：本机内核没有 slots / pluginNavigation 服务，也没有 sidebars
/// 的面板模型（dsh-core-cpp/src 里 grep slots / pluginNavigation 0 命中）。
/// 按 F14 口径，行数据（哪些面板未固定、哪些视图被折叠）与动作全部由调用方
/// 注入；本文件不注册 slot、不发网络请求。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';

// ---------------------------------------------------------------------------
// 文案（原版 locales.ts:2-21 的 zh 字典，逐字照抄）
// ---------------------------------------------------------------------------

/// 菜单行中文文案，键同原版 zh 字典（locales.ts:13-21）。
const Map<String, String> kEntryCustomizationZh = <String, String>{
  'pinTooltip': '固定到左侧栏',
  'pin': '将{name}固定到侧边栏',
  'install': '浏览更多插件',
  'create': '创建你的插件',
  'createPrompt.sidebar': '创建一个带左侧栏入口的 DSH 插件。',
  'createPrompt.conversation': '创建一个 DSH 会话视图插件。',
  'createPrompt.rightbar': '创建一个带右侧栏入口的 DSH 插件。',
};

/// 取文案；缺键回落键名（原版字典键齐全，见 locales.ts:13）。
String entryCustomizationText(String key) => kEntryCustomizationZh[key] ?? key;

/// pin 的插值（原版 `t('pin', { name: entry.label })`，EntryMenuContent.tsx:55）。
String entryPinText(String name) =>
    entryCustomizationText('pin').replaceAll('{name}', name);

// ---------------------------------------------------------------------------
// 区域与数据形状
// ---------------------------------------------------------------------------

/// 导航区域（原版 EntryRegion，EntryMenuContent.tsx:10）。
enum EntryRegion {
  sidebar('sidebar'),
  conversation('conversation'),
  rightbar('rightbar');

  const EntryRegion(this.wire);

  /// wire 上的字面量（同时用作 locale 键后缀，见 locales.ts:7-9）。
  final String wire;

  /// 该区域点「创建你的插件」时发给 Creator 的草稿提示（locales.ts:7-9）。
  String get createPrompt => entryCustomizationText('createPrompt.$wire');

  /// 该区域是否列出面板行：右侧栏不列（EntryMenuContent.tsx:38 的 third arm）。
  bool get listsEntries => this != EntryRegion.rightbar;

  /// 该区域是否只列「未固定」的面板（侧栏），还是会话的全部视图（EntryMenuContent.tsx:38）。
  bool get onlyUnpinned => this == EntryRegion.sidebar;
}

/// 一个可自定义的入口（原版 SidebarPanelActionEntry 与会话视图行的并集，
/// 见 dsh-client-ui-sidebar/src/client/contract/slots.ts:121-130 与
/// dsh-client-ui-conversation/src/client/contract/slots.ts:283 的 owner props）。
@immutable
class EntryMenuEntry {
  const EntryMenuEntry({
    required this.id,
    required this.label,
    this.pinned = true,
    this.active = false,
  });

  /// 面板/视图 id（原版 `entry.id`）。
  final String id;

  /// 显示名（原版 `entry.label`，宿主已本地化）。
  final String label;

  /// 是否已固定在侧栏；false 才会出现在侧栏的更多菜单（EntryMenuContent.tsx:38）。
  final bool pinned;

  /// 是否是当前展示的那一个（原版 `entry.active`，决定打勾）。
  final bool active;
}

/// 行集合与动作（原版 EntryMenuInjected 与 owner props，EntryMenuContent.tsx:13-24）。
@immutable
class EntryMenuData {
  const EntryMenuData({
    required this.region,
    required this.entries,
    this.pluginNavigation = false,
  });

  /// 这一份注册属于哪个区域。
  final EntryRegion region;

  /// 该区域的全部入口（未过滤）；渲染时按 region 过滤（EntryMenuContent.tsx:38）。
  final List<EntryMenuEntry> entries;

  /// Plugins 页导航服务是否可用（原版 `hooks.pluginNavigation`）；
  /// 不可用时不显示「浏览更多插件」行（EntryMenuContent.tsx:39/62）。
  final bool pluginNavigation;

  /// 按区域过滤后要显示的行（EntryMenuContent.tsx:38）。
  List<EntryMenuEntry> get visibleEntries {
    switch (region) {
      case EntryRegion.sidebar:
        return <EntryMenuEntry>[
          for (final EntryMenuEntry entry in entries)
            if (!entry.pinned) entry,
        ];
      case EntryRegion.conversation:
        return entries;
      case EntryRegion.rightbar:
        return const <EntryMenuEntry>[];
    }
  }
}

/// 一行的图标工厂（原版 `renderFactorySlot('sidebar.panel.icon', {id, size:16, active})`，
/// EntryMenuContent.tsx:44）。面板自己的图标由插件提供，这里只留座位。
typedef EntryIconBuilder = Widget Function(String id, bool active);

// ---------------------------------------------------------------------------
// 行常量与尺寸
// ---------------------------------------------------------------------------

/// 行内尺寸，全部来自 Menu.module.css（ui-primitives）。
class EntryMenuMetrics {
  EntryMenuMetrics._();

  /// `.item{min-height:34px; padding:6px 8px; gap:6px; border-radius:md}`
  /// （Menu.module.css:178-193）。
  static const double itemMinHeight = 34;
  static const EdgeInsets itemPadding = EdgeInsets.symmetric(
    horizontal: 8,
    vertical: 6,
  );
  static const double itemGap = 6;

  /// `.itemIcon{width:14px;height:14px}`（Menu.module.css:254-262）；
  /// 图标本体 16px（EntryMenuContent.tsx:44/62/66 传 size 16）。
  static const double iconBox = 14;
  static const double iconSize = 16;

  /// `.itemLabel{font-size:13px; line-height:20px}`（Menu.module.css:189-190）。
  static const double labelSize = 13;
  static const double labelLine = 20;

  /// `.separator{height:.5px; margin:3px 8px}`（Menu.module.css:347-351）。
  static const double separatorHeight = 0.5;
  static const EdgeInsets separatorMargin = EdgeInsets.symmetric(
    horizontal: 8,
    vertical: 3,
  );

  /// `.sidebarEntry .entryName{padding-right:28px}`（EntryMenu.module.css:6）：
  /// 给绝对定位的固定按钮让位。
  static const double pinReserve = 28;

  /// `.pinAnchor{position:absolute;right:6px;top:0;bottom:0}`
  /// 与 `.pinButton{width:22px;height:22px}`（EntryMenu.module.css:15-16）。
  static const double pinRight = 6;
  static const double pinButton = 22;

  /// `.sidebarEntry .activeMark{right:9px}`（EntryMenu.module.css:7-9）。
  static const double activeMarkRight = 9;
}

// ---------------------------------------------------------------------------
// 行组件
// ---------------------------------------------------------------------------

/// 一个菜单行：图标列 + 标签 + （侧栏的勾）+ 尾部动作。
///
/// DOM 结构照 ui-primitives/MenuRow.tsx:40-56：`div.itemWrap`（可选分隔线）>
/// `button.item[role=menuitem]`（icon 列 + 标签 + 勾）。主动作行（浏览插件 /
/// 创建插件）没有图标列之外的装饰，且 `separatorBefore` 决定上方分隔线。
class EntryMenuItem extends StatelessWidget {
  const EntryMenuItem({
    super.key,
    required this.pal,
    required this.label,
    required this.onTap,
    this.icon,
    this.selected = false,
    this.separatorBefore = false,
    this.trailing,
    this.reservedTrailingWidth = 0,
    this.semanticsLabel,
  });

  final DshPalette pal;

  /// 行内容（原版 MenuItemButton 的 children，可以是复合内容）。
  final Widget label;
  final VoidCallback onTap;

  /// 行首图标（原版 `icon`）；null 时不占图标列（列由调用方对齐）。
  final Widget? icon;

  /// 原版 `selected`（`selection='check'` 时尾部画 14px 对勾，
  /// MenuRow.tsx:51 与 Menu.module.css:301-304）。
  final bool selected;

  /// 原版 `separatorBefore`：这一行上方画分隔线（MenuRow.tsx:41）。
  final bool separatorBefore;

  /// 尾部叠加内容（侧栏的固定按钮 / 勾），绝对定位在行右侧。
  final Widget? trailing;

  /// 给尾部叠加内容预留的右侧宽度（EntryMenu.module.css:6 的 28px）。
  final double reservedTrailingWidth;

  /// 无障碍名（原版 `aria-label`）。
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    return _EntryMenuItemBody(
      pal: pal,
      label: label,
      onTap: onTap,
      icon: icon,
      selected: selected,
      separatorBefore: separatorBefore,
      trailing: trailing,
      reservedTrailingWidth: reservedTrailingWidth,
      semanticsLabel: semanticsLabel,
    );
  }
}

class _EntryMenuItemBody extends StatefulWidget {
  const _EntryMenuItemBody({
    required this.pal,
    required this.label,
    required this.onTap,
    required this.icon,
    required this.selected,
    required this.separatorBefore,
    required this.trailing,
    required this.reservedTrailingWidth,
    required this.semanticsLabel,
  });

  final DshPalette pal;
  final Widget label;
  final VoidCallback onTap;
  final Widget? icon;
  final bool selected;
  final bool separatorBefore;
  final Widget? trailing;
  final double reservedTrailingWidth;
  final String? semanticsLabel;

  @override
  State<_EntryMenuItemBody> createState() => _EntryMenuItemBodyState();
}

class _EntryMenuItemBodyState extends State<_EntryMenuItemBody> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final Widget row = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: widget.onTap,
      child: Container(
        constraints: const BoxConstraints(
          minHeight: EntryMenuMetrics.itemMinHeight,
        ),
        padding: EntryMenuMetrics.itemPadding,
        decoration: BoxDecoration(
          // `.item:hover{background:interactive-bg-hover}`（Menu.module.css:195-199）。
          color: _pressed ? pal.interactiveHover : null,
          borderRadius: BorderRadius.circular(DshRadius.md),
        ),
        child: Row(
          children: <Widget>[
            if (widget.icon != null) ...<Widget>[
              SizedBox(
                width: EntryMenuMetrics.iconBox,
                height: EntryMenuMetrics.iconBox,
                child: Center(child: widget.icon),
              ),
              const SizedBox(width: EntryMenuMetrics.itemGap),
            ],
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(right: widget.reservedTrailingWidth),
                child: widget.label,
              ),
            ),
            if (widget.selected) ...<Widget>[
              const SizedBox(width: EntryMenuMetrics.itemGap),
              // `.check{width:14px;height:14px;color:label-primary}`
              // （Menu.module.css:264-268、301-304）。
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
    );
    final Widget wrapped = widget.trailing == null
        ? row
        : Stack(
            children: <Widget>[
              row,
              Positioned(
                right: EntryMenuMetrics.pinRight,
                top: 0,
                bottom: 0,
                child: Center(child: widget.trailing),
              ),
            ],
          );
    final Widget result = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (widget.separatorBefore)
          Padding(
            padding: EntryMenuMetrics.separatorMargin,
            child: Container(
              height: EntryMenuMetrics.separatorHeight,
              color: pal.borderL2,
            ),
          ),
        wrapped,
      ],
    );
    final String? name = widget.semanticsLabel;
    return name == null
        ? result
        : Semantics(button: true, label: name, child: result);
  }
}

// ---------------------------------------------------------------------------
// 菜单本体
// ---------------------------------------------------------------------------

/// 一个区域的「更多」菜单行集合（原版 EntryMenuContent，EntryMenuContent.tsx:35-71）。
///
/// 渲染顺序（TSX:41-69）：
///   1. 该区域的面板/视图行（侧栏只列未固定项，会话列全部，右侧栏为空）；
///   2. `browsable` 时一行「浏览更多插件」（带分隔线，条件见 TSX:62）；
///   3. 一行「创建你的插件」（带分隔线，条件见 TSX:66）。
///
/// 原版把这三块直接放进宿主的 Menu 里；这里输出的是这组行本身（一个 Column），
/// 由调用方放进自己的菜单面板（见报告「接线需求」）。
class EntryMenuContent extends StatelessWidget {
  const EntryMenuContent({
    super.key,
    required this.pal,
    required this.data,
    required this.onOpen,
    required this.onPinnedChange,
    required this.onDismiss,
    required this.browsePlugins,
    required this.createPlugin,
    this.renderEntryIcon,
    this.text = entryCustomizationText,
  });

  final DshPalette pal;
  final EntryMenuData data;

  /// 打开某个面板/视图，不改固定状态（TSX:46）。
  final ValueChanged<String> onOpen;

  /// 固定某个面板到侧栏（TSX:56，`onPinnedChange(id, true)`）。
  final void Function(String id, bool pinned) onPinnedChange;

  /// 关闭菜单（所有行在动作前都会先调它，TSX:47/56）。
  final VoidCallback onDismiss;

  /// 打开 Plugins 主列表（TSX:63）。
  final VoidCallback browsePlugins;

  /// 以本区域的提示词开一个 Creator 草稿（TSX:67）。
  final VoidCallback createPlugin;

  /// 面板图标座位（原版 renderFactorySlot('sidebar.panel.icon')，TSX:44）；
  /// null 时不画图标列。
  final EntryIconBuilder? renderEntryIcon;

  /// 取词函数（原版 `t` 座位）。
  final String Function(String) text;

  @override
  Widget build(BuildContext context) {
    final List<EntryMenuEntry> moreEntries = data.visibleEntries;
    // TSX:62 的 `separatorBefore={moreEntries.length > 0}`。
    final bool pluginsSeparator = moreEntries.isNotEmpty;
    // TSX:66 的 `separatorBefore={!browsable && moreEntries.length > 0}`。
    final bool createSeparator =
        !data.pluginNavigation && moreEntries.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final EntryMenuEntry entry in moreEntries)
          _PanelEntryRow(
            pal: pal,
            entry: entry,
            region: data.region,
            onOpen: onOpen,
            onPinnedChange: onPinnedChange,
            onDismiss: onDismiss,
            renderEntryIcon: renderEntryIcon,
            text: text,
          ),
        if (data.pluginNavigation)
          EntryMenuItem(
            pal: pal,
            separatorBefore: pluginsSeparator,
            icon: DshIcon(
              // TSX:62 的 IconPluginPinwheelOutlineRegular size 16。
              path: EntryMenuIcons.pluginPinwheel,
              viewBox: EntryMenuIcons.pluginPinwheelVb,
              size: EntryMenuMetrics.iconSize,
              color: pal.labelPrimary,
              strokeWidth: 1,
            ),
            label: _rowLabel(pal, text('install')),
            onTap: () {
              onDismiss();
              browsePlugins();
            },
          ),
        EntryMenuItem(
          pal: pal,
          separatorBefore: createSeparator,
          icon: DshIcon(
            // TSX:66 的 IconPlusOutlineRegular size 16。
            path: DshIcons.plus,
            viewBox: DshIcons.plusVb,
            size: EntryMenuMetrics.iconSize,
            color: pal.labelPrimary,
            strokeWidth: 1,
          ),
          label: _rowLabel(pal, text('create')),
          onTap: () {
            onDismiss();
            createPlugin();
          },
        ),
      ],
    );
  }
}

/// 行标签：`.itemLabel{flex:1;min-width:0;ellipsis;nowrap}`（Menu.module.css:276-282）
/// 与 `.itemLabel{font-size:13px;line-height:20px}`（:189-190）。
Widget _rowLabel(DshPalette pal, String text) => Text(
  text,
  maxLines: 1,
  softWrap: false,
  overflow: TextOverflow.ellipsis,
  style: TextStyle(
    fontSize: EntryMenuMetrics.labelSize,
    height: EntryMenuMetrics.labelLine / EntryMenuMetrics.labelSize,
    color: pal.labelPrimary,
  ),
);

/// 侧栏面板行：图标 + 标题 + 勾 + 固定按钮（TSX:41-61）。
///
/// 勾与固定按钮的重叠规则照 EntryMenu.module.css:7-31：
/// 静止时勾在行右侧 9（`.activeMark`，pointer-events:none），固定按钮在行右侧 6，
/// 悬停/键盘聚焦时两者互换可见性。移动端没有 hover，这里按触屏口径常显：
/// 行内容右侧留 28 给固定按钮，勾只对「当前面板」显示——与 CSS 悬停态的
/// 可见性互换保持一致的信息量（哪个是当前、哪个能固定）。
class _PanelEntryRow extends StatefulWidget {
  const _PanelEntryRow({
    required this.pal,
    required this.entry,
    required this.region,
    required this.onOpen,
    required this.onPinnedChange,
    required this.onDismiss,
    required this.renderEntryIcon,
    required this.text,
  });

  final DshPalette pal;
  final EntryMenuEntry entry;
  final EntryRegion region;
  final ValueChanged<String> onOpen;
  final void Function(String id, bool pinned) onPinnedChange;
  final VoidCallback onDismiss;
  final EntryIconBuilder? renderEntryIcon;
  final String Function(String) text;

  @override
  State<_PanelEntryRow> createState() => _PanelEntryRowState();
}

class _PanelEntryRowState extends State<_PanelEntryRow> {
  /// 行被按住时隐藏固定按钮：对应 CSS 的 hover 态互换（EntryMenu.module.css:28-31）。
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final EntryMenuEntry entry = widget.entry;
    final bool showPin = widget.region == EntryRegion.sidebar && _hover;
    final bool showCheck = entry.active && !showPin;
    final Widget label = Row(
      children: <Widget>[
        Expanded(
          child: Padding(
            // `.sidebarEntry .entryName{padding-right:28px}`（:6）。
            padding: EdgeInsets.only(
              right: widget.region == EntryRegion.sidebar
                  ? EntryMenuMetrics.pinReserve
                  : 0,
            ),
            child: Text(
              entry.label,
              // `.entryTitle{min-width:0;overflow-wrap:anywhere;white-space:normal}`
              // （EntryMenu.module.css:2）：面板名允许换行。
              softWrap: true,
              style: TextStyle(
                fontSize: EntryMenuMetrics.labelSize,
                height: EntryMenuMetrics.labelLine / EntryMenuMetrics.labelSize,
                color: pal.labelPrimary,
              ),
            ),
          ),
        ),
      ],
    );
    final Widget? icon = widget.renderEntryIcon == null
        ? null
        : SizedBox(
            // TSX:44：`renderFactorySlot('sidebar.panel.icon', {id, size:16, active})`。
            width: EntryMenuMetrics.iconSize,
            height: EntryMenuMetrics.iconSize,
            child: widget.renderEntryIcon!(entry.id, entry.active),
          );
    final Widget? pinButton = widget.region == EntryRegion.sidebar && showPin
        ? _PinButton(
            pal: pal,
            tooltip: widget.text('pinTooltip'),
            semanticsLabel: entryPinText(entry.label),
            onPressed: () {
              widget.onDismiss();
              widget.onPinnedChange(entry.id, true);
            },
          )
        : null;
    final Widget row = EntryMenuItem(
      pal: pal,
      label: label,
      icon: icon,
      onTap: () {
        widget.onDismiss();
        widget.onOpen(entry.id);
      },
      trailing: pinButton,
      reservedTrailingWidth: widget.region == EntryRegion.sidebar
          ? EntryMenuMetrics.pinReserve
          : 0,
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Stack(
        children: <Widget>[
          row,
          if (showCheck)
            Positioned(
              // `.sidebarEntry .activeMark{right:9px;top:50%;translateY(-50%);`
              // `pointer-events:none}`（EntryMenu.module.css:7-14）。
              right: widget.region == EntryRegion.sidebar
                  ? EntryMenuMetrics.activeMarkRight
                  : 0,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Center(
                  // TSX:50 的 IconCheckOutlineRegular size 16。
                  child: DshIcon(
                    path: DshIcons.check,
                    viewBox: DshIcons.checkVb,
                    size: 16,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 固定按钮：22×22，静止色 label-tertiary（EntryMenu.module.css:16）。
/// 原版外面包一层 Tooltip（`t('pinTooltip')`，TSX:53-60）；触屏没有悬停，
/// 所以文案同时作为语义标签。
class _PinButton extends StatefulWidget {
  const _PinButton({
    required this.pal,
    required this.tooltip,
    required this.semanticsLabel,
    required this.onPressed,
  });

  final DshPalette pal;
  final String tooltip;
  final String semanticsLabel;
  final VoidCallback onPressed;

  @override
  State<_PinButton> createState() => _PinButtonState();
}

class _PinButtonState extends State<_PinButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: widget.semanticsLabel,
      child: Tooltip(
        message: widget.tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onPressed,
          child: Container(
            width: EntryMenuMetrics.pinButton,
            height: EntryMenuMetrics.pinButton,
            decoration: BoxDecoration(
              // `.sidebarEntry .pinButton:hover{color:label-primary;background:transparent}`
              // （EntryMenu.module.css:22-25）：悬停只换色，不垫底色。
              color: null,
              borderRadius: BorderRadius.circular(DshRadius.sm),
            ),
            child: Center(
              child: DshIcon(
                // TSX:57 的 IconPinOutlineRegular size 14。
                path: EntryMenuIcons.pin,
                viewBox: EntryMenuIcons.pinVb,
                size: 14,
                color: _pressed
                    ? widget.pal.labelPrimary
                    : widget.pal.labelTertiary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 图标几何
// ---------------------------------------------------------------------------

/// 菜单行用到的两个图标几何，直接抄 ui-primitives/icons/artwork.ts。
///
/// 为什么不加进 dsh/icons.dart：那是既有文件、不在本次任务的书范围内；
/// 等接线方合并时再把这两段挪进去（见报告「接线需求」）。
class EntryMenuIcons {
  EntryMenuIcons._();

  /// `pin-outline`（artwork.ts:117），viewBox 0 0 16 16。
  /// 图钉身：九点折线；钉杆：一条三次贝塞尔后接三角。
  static final Path pin = Path()
    ..moveTo(9.9698, 1.7057)
    ..lineTo(13.1554, 3.9363)
    ..lineTo(10.9019, 8.1232)
    ..lineTo(11.5158, 11.6050)
    ..lineTo(10.7192, 12.7427)
    ..lineTo(2.5277, 7.0069)
    ..lineTo(3.3243, 5.8692)
    ..lineTo(6.8061, 5.2553)
    ..lineTo(9.9698, 1.7057)
    ..close()
    ..moveTo(6.0529, 9.4751)
    ..cubicTo(6.2728, 9.1609, 6.7059, 9.0846, 7.0200, 9.3046)
    ..cubicTo(7.3342, 9.5246, 7.4106, 9.9576, 7.1906, 10.2717)
    ..lineTo(3.9859, 14.4708)
    ..lineTo(3.2122, 13.9291)
    ..lineTo(6.0529, 9.4751)
    ..close();

  /// `pin-outline` 的 viewBox。
  static const List<double> pinVb = <double>[0, 0, 16, 16];

  /// `plugin-pinwheel-outline`（artwork.ts:105）：四条互相对称的风车臂。
  static final Path pluginPinwheel = Path()
    ..moveTo(7.8446, 5.0620)
    ..cubicTo(11.6605, 4.9388, 14.7962, 6.1485, 14.8484, 7.7640)
    ..cubicTo(14.8875, 8.9746, 13.1838, 10.0696, 10.7215, 10.5942)
    ..moveTo(5.1274, 8.0773)
    ..cubicTo(5.0042, 4.2614, 6.2139, 1.1257, 7.8294, 1.0735)
    ..cubicTo(9.0400, 1.0344, 10.1350, 2.7381, 10.6596, 5.2004)
    ..moveTo(8.0246, 10.6802)
    ..cubicTo(4.2087, 10.8034, 1.0729, 9.5937, 1.0208, 7.9782)
    ..cubicTo(0.9817, 6.7676, 2.6854, 5.6726, 5.1476, 5.1480)
    ..moveTo(10.7476, 7.8954)
    ..cubicTo(10.8708, 11.7113, 9.6611, 14.8470, 8.0456, 14.8991)
    ..cubicTo(6.8350, 14.9382, 5.7400, 13.2346, 5.2154, 10.7723);

  /// `plugin-pinwheel-outline` 的 viewBox。
  static const List<double> pluginPinwheelVb = <double>[0, 0, 16, 16];
}
