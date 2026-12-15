import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';

/// 通用设置的「分组」：标题 + 一张卡片，卡片里是若干行。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 页面结构 `ui-settings-general/src/client/GeneralSection.tsx:18-40`：
///     `.section` 里按 `settings.general.group` 的 order 依次画
///     `<section class=group><h3 class=groupTitle>{label}</h3><div class=card>…</div></section>`；
///   * 几何 `ui-settings-general/src/client/GeneralSection.module.css`：
///     `.section { gap: 28px; padding: 8px 0 }`、`.group { flex column; gap: 10px }`、
///     `.card { padding: 0 16px; border: 0.5px solid settings-card-stroke;
///     border-radius: var(--dsw-radius-xl); background: settings-card-fill }`、
///     `.groupTitle { font-size: 13px; line-height: 22px; font-weight: 500; label-primary }`；
///   * 空组不画：CSS 里 `.group:has(… :empty)` 整组 `display: none`（同一文件末段）。
///
/// 与原版的差别：原版组是插件注册出来的 slot，本移植没有 slot 运行时，
/// 组由 [GeneralSection] 直接排布（见 `ui/settings/general_section.dart`）；
/// 这里只提供「标题 + 卡片」这一层外观，行本身仍由各 Row 组件自画（它们自带
/// 行内分隔线，所以卡片只负责外框与左右 16px 内边距）。
class SettingsGroupCard extends StatelessWidget {
  const SettingsGroupCard({
    super.key,
    required this.pal,
    required this.title,
    required this.children,
  });

  final DshPalette pal;

  /// 组标题（原版 `general.group.*`，见 [SettingsGeneralCopy]）。
  final String title;

  /// 卡片里的行。空表 = 整组不画（原版 `.group:has(…:empty)`）。
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      // .group { gap: 10px }（CSS）。
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 10),
          child: Text(
            title,
            style: TextStyle(
              // .groupTitle: 13 / 22 / w500 / label-primary。
              fontSize: 13,
              height: 22 / 13,
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            color: pal.bgLayer2,
            borderRadius: BorderRadius.circular(DshRadius.xl),
            border: Border.all(color: pal.borderL4, width: 0.5),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      ],
    );
  }
}

/// 通用设置分组的组名（原版 `ui-settings-general/src/client/locales.ts:59-64`）。
///
/// 键序即原版注册 order：general 10 / display 20 / interaction 30 /
/// notifications 40 / data 50 / updates 60（`client/index.ts:150-180`）。
class SettingsGeneralCopy {
  SettingsGeneralCopy._();

  static const String general = '常规';
  static const String display = '会话偏好';
  static const String interaction = '交互与快捷键';
  static const String notifications = '通知';
  static const String data = '数据管理';
  static const String updates = '版本与更新';
}
