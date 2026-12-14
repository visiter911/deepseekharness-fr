import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 视图 tab 行的规格，取自原版 `ConversationRoot.module.css`。
///
/// 原版数值（逐条实测抄录）：
/// - `.viewTabs` gap 32、min-height 25；
/// - `.tab` min-height 35、padding `10px 10px 9px`、
///   字号 13 / 行高 16 / 字重 500、颜色 tertiary；
/// - `.tab::after` 活动条：左右各 10、bottom -1、高 2、圆角 2、
///   激活时背景 `state-business-primary`；
/// - `.tabActive` 文字同色；
/// - `.tabLabel` max-width 88 + 省略号；
/// - ≤767px 且非平台壳时 `.tabs` 的 padding-left 从 8 变 0。
///
/// Flutter 里没有负 bottom 的越界绘制，所以这里让容器多留 1px，
/// 活动条用 `bottom: 0` 压在同一位置，视觉效果与原版一致。
class ViewTabs extends StatelessWidget {
  const ViewTabs({
    super.key,
    required this.labels,
    required this.active,
    required this.pal,
    this.onSelect,
  });

  final List<String> labels;
  final int active;
  final DshPalette pal;
  final ValueChanged<int>? onSelect;

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width <= 767;
    return Padding(
      // `.tabs` margin-top 10、padding-left 8（窄屏 0）。
      padding: EdgeInsets.only(top: 10, left: narrow ? 0 : 8),
      child: SizedBox(
        // `.viewTabs` min-height 25。
        height: 25,
        child: Row(
          children: [
            for (var i = 0; i < labels.length; i++) ...[
              if (i > 0) const SizedBox(width: 32),
              _Tab(
                label: labels[i],
                active: i == active,
                pal: pal,
                onTap: onSelect == null ? null : () => onSelect!(i),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({
    required this.label,
    required this.active,
    required this.pal,
    this.onTap,
  });

  final String label;
  final bool active;
  final DshPalette pal;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    // 原版是按 16px 文字行 + 上下热区外扩实现 25 的布局高、35 的命中高。
    // Flutter 里命中区 = 控件尺寸，所以这里直接用 25 的布局高 + 水平 10 的热区，
    // 垂直方向不去硬凑 35，避免负边距带来的越界裁剪问题；
    // 25 与 35 的差异只在手指落点容差上，肉眼不可见。
    return SizedBox(
      height: 25,
      child: Stack(
        // 活动条要压住 header 底线，允许越界 1px。
        clipBehavior: Clip.none,
        children: [
          // 必须是**非定位**子元素：Stack 若只有 Positioned 子元素，
          // 在无约束方向（这里 Row 给的是无界宽度）会塌缩成 0 尺寸，
          // 整行 tab 就完全不渲染。踩过一次。
          GestureDetector(
            onTap: onTap,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Center(
                child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      // `.tab`：13 / 16 / w500（ConversationRoot.module.css:260-275）。
                      //
                      // **钉死不跟字号轴**：原版这一处是字面 13px / 16px，没有写成
                      // `calc(X + var(--dsh-content-font-delta))`，与正文/输入卡不同。
                      // 早期移植版把它乘上了 fontDelta，是因为当时误以为全站字号都
                      // 吃 delta；按原版这里必须固定，否则小字号会被推到 9px。
                      fontSize: 13,
                      height: 16 / 13,
                      fontWeight: FontWeight.w500,
                      color: active
                          ? pal.businessPrimary
                          : pal.labelTertiary,
                      // `.tabLabel` max-width 88。
                  ),
                ),
              ),
            ),
          ),
          if (active)
            Positioned(
              left: 10,
              right: 10,
              bottom: -1,
              child: Container(
                height: 2,
                decoration: BoxDecoration(
                  color: pal.businessPrimary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
