import 'package:material_ui/material_ui.dart';

import '../dsh/developer_tools.dart';
import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'menu.dart';
import 'motion.dart';

/// agent preset 胶囊，对应原版 `ui-agent-preset` 的 `AgentPresetSeat`。
///
/// 原版规格（`AgentPresetSeat.module.css`）：
/// - `min-height: 28`、`padding: 0 8px`、`gap: 4`、`border-radius: 8`；
/// - `max-width: min(100%, 240px)`，锚点层 `min-width: 54px`
///   （= 8+8 padding + 16 icon + 4+4 gap + 14 chevron）；
/// - 字号 13 / 行高 20 / 字重 **500**，颜色 `label-primary`；
/// - hover 与展开态底色都是 `interactive-bg-hover`；
/// - **未选或 roster 为空时整个胶囊不渲染**，没有占位文案；
/// - chevron 展开时**不旋转**（原版这个胶囊没有 transition，与权限/模型下拉不同）。
///
/// 行内容：图标 16（`agent-preset-outline`）+ 名称 + chevron 14。
///
/// ## id 与显示名必须分开
///
/// 内核 `agent-preset.default` 存的是 **id**（standard / ptc / minimal /
/// cordis），UI 显示的是**本地化名称**（标准模式 / PTC 模式 / …）。
/// 早先这个组件把两者当成同一个字符串，于是首页要么显示 id（丑），
/// 要么显示中文（但写回内核时写的是中文 —— 内核不认，等于没改）。
class AgentPresetChip extends StatelessWidget {
  const AgentPresetChip({
    super.key,
    required this.pal,
    required this.presets,
    required this.current,
    this.labels,
    this.descriptions,
    this.developerTools = developerToolsDefaultEnabled,
    this.onSelect,
  });

  final DshPalette pal;

  /// 可选 preset **id** 列表。空列表时整个胶囊不渲染。
  final List<String> presets;

  /// 当前选中的 id。空字符串时同样不渲染。
  final String current;

  /// id → 显示名；缺省时直接显示 id。
  final Map<String, String>? labels;

  /// id → 说明；菜单里作为第二行显示。
  final Map<String, String>? descriptions;

  /// 开发者工具偏好（`ui-settings.enabled`）。
  ///
  /// 原版新任务胶囊按它裁菜单（`AgentPresetSeat.tsx:105-108`）：
  /// 关闭时隐藏内置 **PTC** 与 **极简**（`requiresCodingTools`，
  /// `settings-store.ts:53-55`），判据本体在 `dsh/developer_tools.dart`。
  ///
  /// 缺省值取原版 schema 默认 true（`developer-tools-settings.ts:14-16`）；
  /// 宿主（`chat_page.dart`）读到内核 `ui-settings.enabled` 后传真实值。
  final bool developerTools;

  final ValueChanged<String>? onSelect;

  String _labelOf(String id) => labels?[id] ?? id;

  @override
  Widget build(BuildContext context) {
    // 原版 `ready = options.length > 0 && state.current !== ''`，
    // 不 ready 时整颗胶囊不渲染（不是 Visibility 隐藏，是布局级移除）。
    if (presets.isEmpty || current.isEmpty) return const SizedBox.shrink();
    // 偏好关闭时隐藏内置 PTC / 极简（原版 `AgentPresetSeat.tsx:105-108`
    // 的 `developerTools || !requiresCodingTools(option)`）。判据与设置页
    // 卡片列表同源（`dsh/developer_tools.dart`），两处不能各写一份。
    final List<String> visible =
        visibleAgentPresetIds(presets, developerTools: developerTools);
    if (visible.isEmpty) return const SizedBox.shrink();
    // 原版 `ready = options.length > 0 && state.current !== ''`：当前值被偏好
    // 隐藏掉时触发器不渲染（它是「选项里的一项」）。
    if (!visible.contains(current)) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 54, maxWidth: 240),
      child: DshMenuAnchor(
        pal: pal,
        items: [
          for (final id in visible)
            DshMenuEntry(
              label: _labelOf(id),
              description: descriptions?[id],
              selected: id == current,
              // 回调传 **id**：调用方拿它写 `agent-preset.default`。
              onTap: () => onSelect?.call(id),
            ),
        ],
        child: _ChipBody(
          pal: pal,
          label: _labelOf(current),
        ),
      ),
    );
  }
}

/// 胶囊本体。
///
/// 单独拆出来是因为 hover 底色需要自己的状态；chevron 不做旋转动画。
class _ChipBody extends StatefulWidget {
  const _ChipBody({required this.pal, required this.label});

  final DshPalette pal;
  final String label;

  @override
  State<_ChipBody> createState() => _ChipBodyState();
}

class _ChipBodyState extends State<_ChipBody> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final reduce = reduceMotionOf(context);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: reduce ? Duration.zero : const Duration(milliseconds: 100),
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: _hover ? pal.interactiveHover : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // `agent-preset-outline`，16px，`label-primary`。
            DshIcon(
              path: DshIcons.agentPreset,
              viewBox: DshIcons.agentPresetVb,
              size: 16,
              color: pal.labelPrimary,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                widget.label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  // 原版 preset 胶囊是 w500（比模型触发器的 w400 重一档）。
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            const SizedBox(width: 4),
            // chevron 14、`label-caption`；**不旋转**——原版这个胶囊没有
            // transition，展开只改底色。别顺手加旋转，那与原版不符。
            DshIcon(
              path: DshIcons.chevronDown,
              viewBox: DshIcons.chevronDownVb,
              size: 14,
              color: pal.labelCaption,
            ),
          ],
        ),
      ),
    );
  }
}

