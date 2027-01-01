import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/theme.dart';

/// 「插件管理」section（原版 `plugins`，注册 order 15）。
///
/// 原版这一项**没有自己的页面**：`ui-plugin-manager` 的
/// `PluginsSettingsLink.tsx` 挂载即 `close() + openPlugins()`，`return null`。
/// 也就是说点它等于「关闭设置、跳到插件页」。
///
/// 这里照做：进入即渲染一张跳转卡，点它 pop 到插件页（由 SettingsPage
/// 传进来的回调负责），不伪造一个假的插件列表。
///
/// **没有「保存」按钮**（用户反馈「配置页缺保存按钮」时特意确认过）：本页
/// 没有任何可编辑字段、没有任何写入，只有一个跳转入口；插件开关的真实写入
/// 在插件页的 `plugin-manager/setEnabled`（每点一次即落盘的那一页）。
/// 在这里挂一个永远置灰（或点了什么也不做）的保存按钮只会是假控件。
class PluginsSection extends StatelessWidget {
  const PluginsSection({
    super.key,
    required this.pal,
    required this.client,
    this.onOpenPlugins,
  });

  final DshPalette pal;
  final DshClient client;

  /// 由外层注入：关闭设置并打开插件页。
  final VoidCallback? onOpenPlugins;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        _header(),
        const SizedBox(height: 16),
        _linkCard(context),
      ],
    );
  }

  Widget _header() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '插件管理',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '查看本部署内置的插件与运行状态。',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
      ],
    );
  }

  Widget _linkCard(BuildContext context) {
    return GestureDetector(
      onTap: () {
        if (onOpenPlugins != null) {
          onOpenPlugins!();
          return;
        }
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('请从侧边栏打开插件页')),
        );
      },
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(
          color: pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.xl),
          border: Border.all(color: pal.borderL4, width: 0.5),
        ),
        child: Row(
          children: [
            Icon(Icons.tune_outlined, size: 18, color: pal.labelSecondary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '打开插件页',
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            Icon(Icons.chevron_right, size: 18, color: pal.labelCaption),
          ],
        ),
      ),
    );
  }
}
