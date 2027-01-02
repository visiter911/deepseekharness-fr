import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 36×20 的开关，逐行对齐原版
/// `packages/client/ui-primitives/src/Switch.module.css`（L5–L49）。
///
/// 原版取值：
/// - 轨道 36×20、`padding: 2px`、`border-radius: 999px`（L9–L13）；
/// - 关：轨道 `--dsw-alias-border-l3`（L15）；
/// - 开：轨道品牌主色（L19–L21），本移植版按任务书取 `pal.labelPrimary`；
/// - thumb 16×16 正圆、关态 `--dsw-alias-switch-thumb`、开态
///   `--dsw-alias-label-primary-foreground`，即白色（L33–L49）；
/// - 位移 `translateX(16px)` + `transition: transform 120ms ease`（L40、L48）。
///
/// 轨道内宽 = 36 - 2×2 = 32，thumb 16，所以开态右对齐时正好右移 16，
/// 与 CSS 的 translateX(16px) 是同一个落点。
class DshSwitch extends StatelessWidget {
  const DshSwitch({super.key, required this.value, required this.onChanged});

  /// 当前是否打开（原版 `aria-checked`）。
  final bool value;

  /// 切换回调；为 null 表示禁用（原版 `:disabled`，L23–L26 整体 0.5 透明）。
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final enabled = onChanged != null;
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Semantics(
        container: true,
        button: true,
        toggled: value,
        child: GestureDetector(
          onTap: enabled ? () => onChanged!(!value) : null,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 36,
            height: 20,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              // 开：labelPrimary；关：borderL3（原版 L15 / L19）。
              color: value ? pal.labelPrimary : pal.borderL3,
              borderRadius: BorderRadius.circular(DshRadius.pill),
            ),
            child: AnimatedAlign(
              // `transition: transform 120ms ease`（L40）。
              duration: const Duration(milliseconds: 120),
              curve: Curves.ease,
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  // 开态 label-primary-foreground（暗色 nb1000，否则近白轨道上
                  // 白 thumb 不可见）；关态 switch-thumb（暗色 nb400）。
                  color: value ? pal.labelPrimaryForeground : pal.switchThumb,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
