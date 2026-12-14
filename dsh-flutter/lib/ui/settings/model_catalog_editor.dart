import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../../dsh/icons.dart';
import '../motion.dart';

/// 模型目录的「已自定义 / 恢复默认模型」标题条，以及模型行的排序移动。
///
/// 原版把「恢复默认」放在模型目录的标题条里（\\`DeepSeekModelsEditor.tsx:197-218\\`）：
///
/// \`\`\`text
/// <div className={modelListHead}>
///   <div className={modelCatalogHeading}>
///     <span>{t('models')}</span>
///     <span>{props.overridden ? t('modelsCustomized') : t('modelsInherited')}</span>
///   </div>
///   {props.overridden ? <button className={linkButton} onClick={reset}>{t('resetModels')}</button> : null}
/// </div>
/// \`\`\`
///
/// 三个字符串逐字取自 \\`client/locales.ts:272-275\\`：
/// models「模型目录」/ modelsInherited「正在使用适配器默认模型」/
/// modelsCustomized「已自定义模型目录」/ resetModels「恢复默认模型」。
///
/// **overridden 的判据与原版不同，这一点必须说清**：原版判的是「配置里有
/// 用户层的模型目录」（\\`ModelListEditor.tsx:6-8\\`：空列表 = 服务适配器自带目录，
/// 任何条目都取代它）。本内核的 \\`models.providers[i].models\\` 没有「继承」这层
/// 语义（\\`dsh-core-cpp/src/settings/endpoints.cc:393-444\\` 只有用户写进去的数组），
/// 所以这里用两个**真实存在**的事实合成同一判据：
///   1. 该 provider 在用户层有 \\`models\\` 覆盖（\\`view['user']\\` 里同下标的
///      \\`models\\` 数组非空、或为空数组 —— 存在即 override，与原版「存在即覆盖」同构）；
///   2. 或读进程内存里的「上一次提交前是否已有模型」。
/// 恢复默认的实现是**清掉用户层这个键**（写回时把该 provider 的 \\`models\\`
/// 置空数组），对应原版 \\`onReset\\`（\\`DeepSeekModelsEditor.tsx:162-165\\` 调
/// \\`props.onReset()\\`，由宿主重读适配器目录）。
///
/// 排序部分逐条照抄 \\`ModelRow.tsx:105-130\\` 与 \\`useModelRows.ts:59-89\\`：
///   * 拖动手柄是一颗 28x28 的 iconButton，aria-label「调整模型顺序 {position}」；
///   * 方向键只在手柄上响应 ArrowUp / ArrowDown，一次移动一格，
///     越界（\\`from === to\\`、下标越界）就不动（\\`useModelRows.ts:61\\`）；
///   * 移动是「从 from 处 splice 出来、插到 to」，其余行保持相对顺序。
/// 手机上没有 drag-and-drop，所以这里提供**与键盘路径完全等价的**上下两颗
/// 按钮（原版键盘路径的准确语义），不发明拖拽手势。
class ModelCatalogHeader extends StatelessWidget {
  const ModelCatalogHeader({
    super.key,
    required this.pal,
    required this.overridden,
    required this.onReset,
    this.enabled = true,
  });

  final DshPalette pal;

  /// 是否已自定义（决定显示哪句 meta、是否画「恢复默认模型」）。
  final bool overridden;

  final VoidCallback onReset;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // .modelCatalogTitle：12/18 w500 label-secondary
              // （ModelsSection.module.css:488-493）。
              Text(
                ModelCatalogCopy.title,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  fontWeight: FontWeight.w500,
                  color: pal.labelSecondary,
                ),
              ),
              const SizedBox(height: 2),
              // .modelCatalogMeta：12/18 label-tertiary（:495-501）。
              Text(
                overridden
                    ? ModelCatalogCopy.customized
                    : ModelCatalogCopy.inherited,
                style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
              ),
            ],
          ),
        ),
        if (overridden) _linkButton(context),
      ],
    );
  }

  /// .linkButton：高 28、padding 0 10、r8、12/18 label-tertiary；禁用 0.4
  /// （ModelsSection.module.css:312-333、:216-224）。
  Widget _linkButton(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Pressable(
        scale: 0.97,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onReset : null,
          child: SizedBox(
            height: 28,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Align(
                alignment: Alignment.center,
                child: Text(
                  ModelCatalogCopy.resetModels,
                  style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 模型目录标题条的三条文案（\\`client/locales.ts:272-275\\`）。
class ModelCatalogCopy {
  ModelCatalogCopy._();

  /// models（locales.ts:272）。
  static const String title = '模型目录';

  /// modelsInherited（locales.ts:273）。
  static const String inherited = '正在使用适配器默认模型';

  /// modelsCustomized（locales.ts:274）。
  static const String customized = '已自定义模型目录';

  /// resetModels（locales.ts:275）。
  static const String resetModels = '恢复默认模型';

  /// reorderModel（locales.ts:301）：手柄与移动按钮的无障碍名。
  static const String reorderModel = '调整模型顺序';

  /// reorderModelHelp（locales.ts:302）。
  static const String reorderModelHelp = '拖动排序，或使用上下方向键调整顺序。';
}

/// 一条模型行的位置与可用的移动动作。
///
/// 与 useModelRows.ts:16-26 的 ModelRowOrder 一一对应，只是把拖拽换成
/// 键盘路径的等价按钮：
///   * canUp 对应原版 onMove(-1)：from === to 时不动作（useModelRows.ts:61）；
///   * canDown 同理。
class ModelRowMoveControl extends StatelessWidget {
  const ModelRowMoveControl({
    super.key,
    required this.pal,
    required this.position,
    required this.total,
    required this.onMove,
    this.enabled = true,
  });

  final DshPalette pal;

  /// 1 起的显示序号（原版 position={index + 1}，DeepSeekModelsEditor.tsx:227）。
  final int position;

  /// 本列表总行数，用于判首/末。
  final int total;

  /// 移动一格的偏移；原版是 -1 | 1。
  final ValueChanged<int> onMove;

  final bool enabled;

  bool get canUp => enabled && position > 1;
  bool get canDown => enabled && position < total;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _iconButton(
          up: true,
          glyphPath: DshIcons.chevronUp,
          glyphVb: DshIcons.chevronUpVb,
          active: canUp,
          onTap: () => onMove(-1),
          semanticsLabel: listLabel,
        ),
        const SizedBox(width: 2),
        _iconButton(
          up: false,
          glyphPath: DshIcons.chevronDown,
          glyphVb: DshIcons.chevronDownVb,
          active: canDown,
          onTap: () => onMove(1),
          semanticsLabel: listLabel,
        ),
      ],
    );
  }

  /// 原版 aria-label 是「调整模型顺序 {position}」（ModelRow.tsx:109）。
  String get listLabel => '${ModelCatalogCopy.reorderModel} $position';

  /// .iconButton：28x28、r8、透明底、label-tertiary；禁用 0.4
  /// （ModelsSection.module.css:627-651）。
  Widget _iconButton({
    required bool up,
    required Path glyphPath,
    required List<double> glyphVb,
    required bool active,
    required VoidCallback onTap,
    required String semanticsLabel,
  }) {
    return Semantics(
      button: true,
      enabled: active,
      label: semanticsLabel + (up ? ' 上移' : ' 下移'),
      hint: ModelCatalogCopy.reorderModelHelp,
      child: Opacity(
        opacity: active ? 1 : 0.4,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: active ? onTap : null,
          child: SizedBox(
            width: 28,
            height: 28,
            child: Center(
              child: DshIcon(
                path: glyphPath,
                viewBox: glyphVb,
                size: 14,
                color: pal.labelTertiary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一次「移动一格」：原版 move(from, to)（useModelRows.ts:60-67）。
///
/// 语义逐条照抄：越界或原地不动一律返回原列表（同一个实例，调用方据此判
/// 「没变」）；否则把 from 处元素 splice 出来插到 to。
///
/// @param items 当前列表（只读）
/// @param from 0 起原下标
/// @param offset -1 上移、1 下移
/// @returns 新列表；不满足条件时返回 [items] 本身
List<T> moveModelRow<T>(List<T> items, int from, int offset) {
  final int to = from + offset;
  if (from < 0 || from >= items.length) return items;
  if (to < 0 || to >= items.length || from == to) return items;
  final List<T> next = List<T>.of(items);
  final T moved = next.removeAt(from);
  next.insert(to, moved);
  return next;
}

/// overridden 的判据（说明见文件头）：用户层里该 provider 存在 models 键
/// 即视为已自定义（与原版「存在即覆盖」同一逻辑）。
///
/// @param userProvider 用户层里该 provider 的视图（view 的 user 下 providers[i]）
/// @returns 是否已自定义模型目录
bool modelsCatalogOverridden(Map<String, dynamic>? userProvider) {
  if (userProvider == null) return false;
  return userProvider.containsKey('models');
}