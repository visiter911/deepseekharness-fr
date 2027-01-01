import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import 'shell_section.dart' show bgLayer3, stateErrorPrimary;

/// 配置页的页脚：失败/成功提示行 + 「保存」按钮。
///
/// 形状逐项照抄 `shell_section.dart` 的 `_footer`（SettingsForm.tsx:61-71、
/// SettingsForm.module.css:16-48）：左侧提示行 + 右侧实心「保存」，
/// 保存中文案换「保存中…」并禁用。
///
/// 抽成独立文件而不是塞进 `settings_rows.dart`：那是多个任务共用的文件，
/// 本文只提供这两个页面级小组件，不碰共享样式。
///
/// 契约：编辑只留在调用方的本地草稿，点「保存」才把草稿交给 [onSave] 落盘；
/// 没有草稿时按钮置灰，保存失败时左侧显示红色 [failureText]。
class SettingsSaveFooter extends StatelessWidget {
  const SettingsSaveFooter({
    super.key,
    required this.pal,
    required this.dirty,
    required this.saving,
    required this.onSave,
    this.writable = true,
    this.failed = false,
    this.failureText = '本部署没有接受这些值，已保留供你修改。',
    this.statusText,
  });

  final DshPalette pal;

  /// 是否有未落盘的草稿；false 时按钮置灰（没有东西可存）。
  final bool dirty;

  /// 保存中：按钮显示「保存中…」且不可点。
  final bool saving;

  /// 点「保存」时调用；由页面发它自己现有的写接口。
  final Future<void> Function() onSave;

  /// 本部署是否可写；false 时整条按钮置灰。
  final bool writable;

  /// 上一次保存是否失败（失败行只在 true 时出现）。
  final bool failed;

  /// 失败行文案；默认与 shell_section 的 `_footer` 逐字一致。
  final String failureText;

  /// 成功反馈行（如「已保存」）；null 表示不显示。
  final String? statusText;

  bool get _blocked => saving || !dirty || !writable;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Row(
        children: <Widget>[
          if (failed)
            Expanded(
              child: Text(
                failureText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: stateErrorPrimary(pal),
                ),
              ),
            )
          else if (statusText != null)
            Expanded(
              child: Text(
                statusText!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: pal.labelTertiary,
                ),
              ),
            )
          else
            const Spacer(),
          const SizedBox(width: 8),
          Opacity(
            opacity: _blocked ? 0.4 : 1,
            child: GestureDetector(
              key: const ValueKey<String>('settings-save-button'),
              // 单点即保存：默认的 `deferToChild` 在测试里会因容器不参与
              // 命中而被判「点空」；`opaque` 让整块可点区都归属按钮。
              behavior: HitTestBehavior.opaque,
              onTap: _blocked ? null : () => unawaited(onSave()),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                decoration: BoxDecoration(
                  color: pal.labelPrimary,
                  borderRadius: BorderRadius.circular(DshRadius.md),
                  border: Border.all(color: Colors.transparent, width: 1),
                ),
                child: Text(
                  saving ? '保存中…' : '保存',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: bgLayer3(pal),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
