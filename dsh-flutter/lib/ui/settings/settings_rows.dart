import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../menu.dart';
import '../motion.dart';

/// 设置页的共用行组件。
///
/// 原版所有设置项都由各插件注册到 slot 里，但行外观只由
/// `ui-primitives` 的少数几个组件决定，所以这里把那些外观固化成
/// 一组 Widget，各 section 只负责「放哪些行、绑什么数据」。
///
/// 规格来源：`SettingsRoot.module.css` 与各 Row 组件的 CSS，数值见注释。

/// 行分隔线：0.5px border-l2，末行不画。
class SettingsRowDivider extends StatelessWidget {
  const SettingsRowDivider({super.key, required this.pal, this.last = false});

  final DshPalette pal;
  final bool last;

  @override
  Widget build(BuildContext context) {
    if (last) return const SizedBox.shrink();
    return Container(height: 0.5, color: pal.borderL2);
  }
}

/// 一行设置：左侧标题 + 可选描述，右侧控件。
///
/// 规格：`padding: 16px 0`；标题 14/22 w400 label-primary；
/// 描述 12/18 label-tertiary；行内 gap 8；文字列右侧留 48（窄屏 16）。
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    super.key,
    required this.pal,
    required this.title,
    this.description,
    this.control,
    this.last = false,
    this.stacked = false,
  });

  final DshPalette pal;
  final String title;
  final String? description;

  /// 右侧控件；为空表示纯文本行（如版本号）。
  final Widget? control;
  final bool last;

  /// 控件换到下一行、占满整行宽（外观三宫格、字号组这类）。
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            fontWeight: FontWeight.w400,
            color: pal.labelPrimary,
          ),
        ),
        if (description != null) ...[
          const SizedBox(height: 2),
          Text(
            description!,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
        ],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: stacked
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [text, if (control != null) ...[
                    const SizedBox(height: 12),
                    control!,
                  ]],
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 16),
                        child: text,
                      ),
                    ),
                    ?control,
                  ],
                ),
        ),
        SettingsRowDivider(pal: pal, last: last),
      ],
    );
  }
}

/// 选择器胶囊：高 36、r12、底色 module-platform、右侧 chevron。
///
/// × 原引用 `SettingsForms.module.css` 原版未见此文件（packages/** 全仓 0 命中，
/// 检索关键词：SettingsForms.module.css / `.selector` / bg-module-platform），真名待查。
/// 语义最接近的原版规则是 `ui-primitives/src/settings-form/SettingsForm.module.css`
/// 所在目录下的同类胶囊，以及 `ui-chat/src/client/settings/PreferenceRow.module.css:42-56`
/// 的 `.selector`（`height:36px; padding:0 14px; gap:12px;
/// border-radius: var(--dsw-radius-md); background: var(--dsw-alias-bg-module-platform);
/// font-size:14px; line-height:22px`）—— 注意 padding 是 `0 14px`，与旧注的
/// `0 12px 0 14px` 不同，chevron 12px 未在该文件出现。
class SettingsSelector<T> extends StatelessWidget {
  const SettingsSelector({
    super.key,
    required this.pal,
    required this.value,
    required this.label,
    required this.options,
    required this.onChanged,
    this.enabled = true,
  });

  final DshPalette pal;
  final T value;
  final String label;

  /// 选项：值 + 显示名。
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return DshMenuAnchor(
      pal: pal,
      minWidth: 150,
      items: [
        for (final (v, name) in options)
          DshMenuEntry(
            label: name,
            selected: v == value,
            onTap: () => onChanged(v),
          ),
      ],
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: Container(
          height: 36,
          padding: const EdgeInsets.only(left: 14, right: 12),
          decoration: BoxDecoration(
            color: pal.modulePlatform,
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  color: pal.labelPrimary,
                ),
              ),
              const SizedBox(width: 8),
              Container(
                width: 1,
                height: 14,
                color: pal.borderL3,
              ),
              const SizedBox(width: 8),
              Icon(Icons.keyboard_arrow_down, size: 14, color: pal.labelSecondary),
            ],
          ),
        ),
      ),
    );
  }
}

/// 主题三宫格：浅色 / 深色 / 跟随系统。
///
/// 原版 `AppearanceRow`：三个等宽方块，
/// `padding: 20px 32px; gap:4px; border:0.5px border-l4; r20`；
/// 选中时底色 module-platform + 描边 border-selected；窄屏 `padding: 12px 6px`。
class AppearanceCubes extends StatelessWidget {
  const AppearanceCubes({
    super.key,
    required this.pal,
    required this.value,
    required this.onChanged,
  });

  final DshPalette pal;
  final String value;
  final ValueChanged<String> onChanged;

  static const _items = [
    ('light', '浅色', Icons.light_mode_outlined),
    ('dark', '深色', Icons.dark_mode_outlined),
    ('system', '跟随系统', Icons.brightness_auto_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var i = 0; i < _items.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(child: _cube(_items[i].$1, _items[i].$2, _items[i].$3)),
        ],
      ],
    );
  }

  Widget _cube(String id, String label, IconData icon) {
    final active = id == value;
    return Pressable(
      scale: 0.97,
      child: GestureDetector(
        onTap: () => onChanged(id),
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 16),
          decoration: BoxDecoration(
            color: active ? pal.modulePlatform : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.xl),
            border: Border.all(
              color: active ? pal.borderSelected : pal.borderL4,
              width: active ? 1 : 0.5,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: pal.labelPrimary),
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 数字步进器：36 高胶囊，± 按钮 + 数值 + 单位。
///
/// 原版 `FontSizeRow`：`min-width:72px; height:36px; r12`，
/// 数值 `tabular-nums`，右端 24×24 展开按钮。
class SettingsStepper extends StatelessWidget {
  const SettingsStepper({
    super.key,
    required this.pal,
    required this.value,
    required this.unit,
    required this.onChanged,
    this.min = 8,
    this.max = 32,
  });

  final DshPalette pal;
  final int value;
  final String unit;
  final ValueChanged<int> onChanged;
  final int min;
  final int max;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          height: 36,
          decoration: BoxDecoration(
            color: pal.modulePlatform,
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _btn(Icons.remove, value > min, () => onChanged(value - 1)),
              Container(
                constraints: const BoxConstraints(minWidth: 28),
                alignment: Alignment.center,
                child: Text(
                  '$value',
                  style: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    color: pal.labelPrimary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              _btn(Icons.add, value < max, () => onChanged(value + 1)),
            ],
          ),
        ),
        const SizedBox(width: 6),
        Text(
          unit,
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelTertiary,
          ),
        ),
      ],
    );
  }

  Widget _btn(IconData icon, bool enabled, VoidCallback onTap) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 28,
        height: 36,
        child: Icon(
          icon,
          size: 13,
          color: enabled ? pal.labelSecondary : pal.labelCaption,
        ),
      ),
    );
  }
}

/// 设置页里的单行文本输入（如版本号以外的路径、网关地址）。
///
/// 原版输入框：32 高、r12、0.5px border-l4、底色 bg-layer-1、14/22。
class SettingsTextField extends StatelessWidget {
  const SettingsTextField({
    super.key,
    required this.pal,
    required this.controller,
    this.hint,
    this.obscure = false,
    this.onSubmitted,
    this.width,
    this.enabled = true,
  });

  final DshPalette pal;
  final TextEditingController controller;
  final String? hint;
  final bool obscure;
  final ValueChanged<String>? onSubmitted;
  /// 宽度；null 表示撑满可用宽度。
  final double? width;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(color: pal.borderL4, width: 0.5),
        ),
        alignment: Alignment.centerLeft,
        child: TextField(
          controller: controller,
          readOnly: !enabled,
          obscureText: obscure,
          autocorrect: false,
          enableSuggestions: false,
          cursorColor: pal.businessPrimary,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelPrimary,
          ),
          decoration: InputDecoration.collapsed(
            hintText: hint,
            hintStyle: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              color: pal.labelCaption,
            ),
          ),
          onSubmitted: onSubmitted,
        ),
      ),
    );
  }
}
