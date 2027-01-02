/// W4 批的可复用界面件：品牌行（版本号复制）、引用 chip、已更新提示条、
/// 上次打开恢复卡、预览工具条（打开方式 / 刷新）、文件行长按菜单接线。
///
/// 每个件的尺寸都取原版 CSS 的 px 值，颜色全部走 [DshPalette]；
/// 取不到的写常量并注明出处。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import '../dsh/w4_document_preview.dart';
import '../dsh/w4_file_reference.dart';
import '../dsh/w4_locale.dart';
import '../dsh/w4_local_store.dart';
import 'w4_files_menu.dart';

// ---------------------------------------------------------------- 品牌行 + 版本号复制

/// 侧栏品牌行，对应原版展开态 `logoRow`（`SidebarRoot.tsx:330-379`）。
///
/// 尺寸照抄 `SidebarRoot.module.css`：
///   * `.logoRow` 高 60、上下内边距 8、右对齐、gap 8（`:236-247`）；
///   * `.brandIdentity` gap 5、高 24（`:284-290`）；
///   * `.brandMark` 鱼形 size 24（`SidebarRoot.tsx:343,344`）；
///   * `.brandName` 18/24 wt600、letter-spacing 0.04em（`:299-309`）；
///   * `.fallbackBrandName` 17px（`:311-315`）；
///   * 本地构建两行：标题 12/13、版本角标 6/10 带底色（`:317-340,407-420`）。
///
/// 手机上侧栏没有「展开 / 收起 rail」两态，这里只做展开态这一支（原版
/// `wide === true` 分支），品牌行右侧不留 toggle——收起态由现有侧栏开关负责。
class W4BrandRow extends StatelessWidget {
  const W4BrandRow({
    super.key,
    required this.pal,
    this.version,
    this.onCopyVersion,
    this.lightMark = false,
  });

  final DshPalette pal;

  /// `DSH_CLIENT_VERSION` 组合出的版本号；null = 纯鱼形 + 「DSH 本地构建」。
  final String? version;

  /// 点击复制版本号（原版 `copyVersion`，`SidebarRoot.tsx:274-278`）。
  final void Function(String version)? onCopyVersion;

  /// 鱼形用品牌蓝还是正文墨色；原版鱼形取 `brand ink`（`:378-380` 注释：
  /// main-screen 实例是黑色），这里默认正文主色。
  final bool lightMark;

  @override
  Widget build(BuildContext context) {
    final String? v = version;
    final Widget mark = IconFish(
      size: 24,
      color: lightMark ? pal.businessPrimary : pal.labelPrimary,
    );
    final Widget name = v == null
        ? Text(
            kW4BrandLocalBuild,
            style: TextStyle(
              fontSize: 17,
              height: 24 / 17,
              color: pal.labelPrimary,
              fontWeight: FontWeight.w600,
            ),
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                kW4BrandLocalBuild,
                style: TextStyle(
                  fontSize: 12,
                  height: 13 / 12,
                  color: pal.labelPrimary,
                ),
              ),
              const SizedBox(height: 1),
              _BuildVersionBadge(pal: pal, version: v),
            ],
          );
    final Widget identity = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          height: 24,
          child: Center(child: mark),
        ),
        const SizedBox(width: 5),
        name,
      ],
    );
    // 原版两件 fallback 都挂 data-copy-version（`SidebarRoot.tsx:344,352`）。
    final Widget clickable = v == null || onCopyVersion == null
        ? identity
        : GestureDetector(
            onTap: () => onCopyVersion!(v),
            behavior: HitTestBehavior.opaque,
            child: identity,
          );
    return SizedBox(
      height: 60,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 0, 8),
        child: Align(
          alignment: Alignment.centerRight,
          child: clickable,
        ),
      ),
    );
  }
}

/// 本地构建版本角标（`.buildVersion`，`SidebarRoot.module.css:407-420`）：
/// 高 10、左右 3、圆角 2、6px 等宽字、底色取 labelPrimary、字色取反色。
class _BuildVersionBadge extends StatelessWidget {
  const _BuildVersionBadge({required this.pal, required this.version});

  final DshPalette pal;
  final String version;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 10,
      padding: const EdgeInsets.symmetric(horizontal: 3),
      decoration: BoxDecoration(
        color: pal.labelPrimary,
        borderRadius: BorderRadius.circular(2),
      ),
      alignment: Alignment.center,
      child: Text(
        version,
        style: TextStyle(
          fontFamily: DshFonts.code,
          fontSize: 6,
          height: 10 / 6,
          fontWeight: FontWeight.w500,
          // 原版 color: --dsw-alias-label-primary-inverted（暗色 nb800）。
          color: pal.labelPrimaryInverted,
        ),
      ),
    );
  }
}

/// 复制版本号后弹出的 toast，按原版 toast 的几何
/// （`dsh-web-frontend` 打包出来的 `._toast_af3m1_6` 规则）：顶部 40、居中、
/// 圆角 `--dsw-radius-lg`(16)、内边距 12/16、字号 14/22、成功色图标。
///
/// 原版是「出现 → 停留 `--dsh-toast-hold`（3s）→ 淡出」，这里用 SnackBar
/// 的显示时长表达同一时序；文案固定 [kW4VersionCopied]。
void w4ShowToast(BuildContext context, DshPalette pal, String text) {
  final ScaffoldMessengerState? messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 3),
        backgroundColor: pal.bgLayer2,
        elevation: 3,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.only(left: 24, right: 24, bottom: 24, top: 8),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DshRadius.lg),
        ),
        content: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.check_circle_outline, size: 16, color: DshColors.success),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                text,
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
}

// ---------------------------------------------------------------- 引用 chip

/// 一条 `@文件` / `@文件夹` 引用 chip。
///
/// 尺寸与配色照抄 `ReferenceChip.tsx:27-35` + `ReferenceChip.module.css:3-26` +
/// `composer-editor.module.css:2-11`：
///   * 字色 `state-business-primary`，左右内边距 4，圆角 `--dsw-radius-sm`(8)，
///   * 图标 14、与 label 间距 3；
///   * label 单行、超宽省略；
///   * 只有 file 且非 invalid 才可点（`openable` → cursor: pointer）。
///
/// 已发文本里的 chip 与原版同一外观；不可点的文件夹 chip 同样渲染，只是不挂手势。
class W4ReferenceChipView extends StatelessWidget {
  const W4ReferenceChipView({
    super.key,
    required this.pal,
    required this.match,
    this.onTap,
    this.maxWidth = 240,
  });

  final DshPalette pal;
  final W4ReferenceMatch match;

  /// null = 不可点（文件夹，或宿主要求只读）。
  final void Function(W4ReferenceMatch ref)? onTap;

  /// 原版 `max-width: 240px`（`ReferenceChip.module.css:7`）。
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final bool openable = !match.isFolder && onTap != null;
    final Widget chip = Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(DshRadius.sm)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            match.isFolder ? Icons.folder_outlined : Icons.insert_drive_file_outlined,
            size: 14,
            color: pal.businessPrimary,
          ),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              match.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
              style: TextStyle(
                fontSize: 14,
                color: pal.businessPrimary,
              ),
            ),
          ),
        ],
      ),
    );
    final Widget withTitle = Tooltip(
      message: w4ReferenceTitle(match),
      waitDuration: const Duration(milliseconds: 500),
      child: chip,
    );
    if (!openable) return withTitle;
    return GestureDetector(
      onTap: () => onTap!(match),
      behavior: HitTestBehavior.opaque,
      child: withTitle,
    );
  }
}

// ---------------------------------------------------------------- 已更新提示条

/// 「文件已更新，当前显示为旧内容」+「重新载入」。
///
/// 照抄 `TextPreview.tsx:285-297`（条）与 `TextPreview.module.css:57-69,254-264`：
/// flex 行、gap 10、内边距 6/10、字 12、次要色、底色 layer-2、下边框 0.5 border-l1；
/// 按钮内边距 4/10、圆角 `--dsw-radius-sm`(8)、0.5 描边 border-l2、底色 layer-2。
class W4ChangedBanner extends StatelessWidget {
  const W4ChangedBanner({super.key, required this.pal, required this.onReload});

  final DshPalette pal;

  /// 点「重新载入」：原版 `onClick={reload}`（`TextPreview.tsx:292`）。
  final VoidCallback onReload;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        border: Border(bottom: BorderSide(color: pal.borderL1, width: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              kW4ChangedNotice,
              style: TextStyle(
                fontSize: 12,
                height: 20 / 12,
                color: pal.labelSecondary,
              ),
            ),
          ),
          const SizedBox(width: 10),
          _BannerAction(pal: pal, label: kW4ReloadNow, onTap: onReload),
        ],
      ),
    );
  }
}

class _BannerAction extends StatelessWidget {
  const _BannerAction({required this.pal, required this.label, required this.onTap});

  final DshPalette pal;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: pal.bgLayer2,
          borderRadius: BorderRadius.circular(DshRadius.sm),
          border: Border.all(color: pal.borderL2, width: 0.5),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelPrimary,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 上次打开 / 恢复页面

/// 浏览器 tab 的「上次打开 · 恢复页面」卡。
///
/// 照抄 `BrowserBody.tsx:118-125` 与 `Browser.module.css:151-188`：
/// 铺满内容区、竖向居中、gap 10、内边距 24、居中文字；
/// 标签 12 次要色、标题 13 wt500、地址 12 次要色、末行按钮下方留滚动余量。
class W4RestoreCardView extends StatelessWidget {
  const W4RestoreCardView({
    super.key,
    required this.pal,
    required this.card,
    required this.onRestore,
    this.enabled = true,
  });

  final DshPalette pal;
  final W4RestoreCard card;

  /// 原版 `onClick={() => { restore(tab.id) }}`（`:122`）。
  final VoidCallback onRestore;

  /// 原版 `disabled={mountEpoch === 0}`：渲染器还没挂上时按钮不可用。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (!card.visible) return const SizedBox.shrink();
    return Positioned.fill(
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints c) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: c.maxHeight - 48),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Text(
                    card.label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: pal.labelTertiary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    card.title,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      fontWeight: FontWeight.w500,
                      color: pal.labelPrimary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    card.url,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: pal.labelSecondary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  FilledButton(
                    onPressed: enabled ? onRestore : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: pal.buttonInfoFill,
                      foregroundColor: pal.labelOnColor,
                      minimumSize: const Size(0, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(DshRadius.sm),
                      ),
                    ),
                    child: Text(
                      card.action,
                      style: const TextStyle(fontSize: 12, height: 18 / 12),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------- 预览工具条

/// 预览页工具条里的两颗粒：打开方式（多查看器时）与刷新。
///
/// 照抄 `TextPreview.tsx:300-317,352-363` 与 `TextPreview.module.css:299-343`：
/// 28×28 圆角 8 的按钮、图标 15；查看器按钮宽自适应、最大 160、字 12 单行省略。
class W4PreviewTools extends StatelessWidget {
  const W4PreviewTools({
    super.key,
    required this.pal,
    required this.choice,
    required this.onSelectViewer,
    required this.onReload,
  });

  final DshPalette pal;
  final W4PreviewChoice choice;
  final void Function(String id) onSelectViewer;
  final VoidCallback onReload;

  @override
  Widget build(BuildContext context) {
    final W4ViewerDef? selected = choice.selected;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (selected != null && choice.offerOpenWith)
          PopupMenuButton<String>(
            tooltip: kW4OpenWith,
            onSelected: onSelectViewer,
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              for (final W4MenuOption o in choice.menuItems)
                PopupMenuItem<String>(
                  value: o.id,
                  height: 36,
                  child: Text(
                    o.label,
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: o.id == selected.id
                          ? pal.businessPrimary
                          : pal.labelPrimary,
                    ),
                  ),
                ),
            ],
            child: Container(
              constraints: const BoxConstraints(maxWidth: 160),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              height: 28,
              alignment: Alignment.center,
              child: Text(
                selected.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelSecondary,
                ),
              ),
            ),
          ),
        const SizedBox(width: 4),
        _PreviewTool(
          pal: pal,
          tooltip: kW4Reload,
          icon: Icons.refresh,
          onTap: onReload,
        ),
      ],
    );
  }
}

class _PreviewTool extends StatelessWidget {
  const _PreviewTool({
    required this.pal,
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final DshPalette pal;
  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Icon(icon, size: 15, color: pal.labelSecondary),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 文件行菜单接线

/// 给文件 / 目录行挂上「长按 = 上下文菜单」的接线件。
///
/// 原版触发是 `onContextMenu`（`context-menu/src/client/trigger.ts:28-32`），
/// 手机上等价手势是长按；菜单行由 [w4FileMenu] 计算，动作由调用方分派。
///
/// 用法（接线需求里给 `right_panel.dart:292-297` 的那一处）：
///```dart
/// W4FileMenuTrigger(
///   pal: pal,
///   target: W4MenuTarget(kind: W4MenuTargetKind.file, path: e.path),
///   onAction: (W4MenuRow row) => _runFileMenuRow(row, e),
///   child: <原来的 32 高文件行>,
/// )
///```
class W4FileMenuTrigger extends StatelessWidget {
  const W4FileMenuTrigger({
    super.key,
    required this.pal,
    required this.target,
    required this.onAction,
    required this.child,
    this.available = true,
    this.openInAppEnabled = false,
    this.canSaveAs = false,
    this.revealEnabled = false,
  });

  final DshPalette pal;
  final W4MenuTarget target;
  final void Function(W4MenuRow row) onAction;
  final Widget child;
  final bool available;
  final bool openInAppEnabled;
  final bool canSaveAs;

  /// Android 恒 false（没有「在文件夹显示」的系统等价 API）。
  final bool revealEnabled;

  void _show(BuildContext context) {
    final List<W4MenuRow> rows = w4FileMenu(
      target: target,
      available: available,
      openInAppEnabled: openInAppEnabled,
      canSaveAs: canSaveAs,
      revealEnabled: revealEnabled,
    );
    showMenu<W4MenuRow>(
      context: context,
      position: const RelativeRect.fromLTRB(0, 0, 0, 0),
      items: <PopupMenuEntry<W4MenuRow>>[
        for (final W4MenuRow r in rows)
          PopupMenuItem<W4MenuRow>(
            value: r,
            enabled: !r.disabled,
            height: 40,
            child: Text(
              r.label,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: r.disabled ? pal.labelTertiary : pal.labelPrimary,
              ),
            ),
          ),
      ],
    ).then((W4MenuRow? picked) {
      if (picked != null) onAction(picked);
    });
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onLongPress: () => _show(context),
      behavior: HitTestBehavior.opaque,
      child: child,
    );
  }
}
