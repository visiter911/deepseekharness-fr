import 'package:material_ui/material_ui.dart';

import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/theme.dart';

// 本文件 = 输入卡的两件「模式态」控件：
//   1. 命令 chip 的幽灵提示（原版 ui-conversation/src/client/skeleton/InputBar.tsx:409-426 的 claim ghost hint）；
//   2. Plan chip（原版 dsh-client-ui-plan 的 PlanModeControl.tsx + PlanModeControl.module.css）。

// =============================================================================
// 一、命令 chip 幽灵提示
// =============================================================================

/// 一条已认领命令在输入框里的 claim 态（原版 `input.claim`，`ui-conversation/src/client/skeleton/InputBar.tsx:412-417`）。
///
/// 原版字段用法：
///   * `token`：输入框开头的那段命令 token（`draft.startsWith(input.claim.token)`）；
///   * `name`：命令名（去掉斜杠），用来查 `hint.{name}`；
///   * `hint`：机器自己给的兜底提示（`input.claim.hint`）。
/// 命名避开 Flutter 框架里的 `Command`/`_CommandClaim` 家族，避免阅读时误认。
class ComposerClaim {
  const ComposerClaim({required this.token, required this.name, this.hint});

  final String token;
  final String name;
  final String? hint;
}

/// 幽灵提示的取值（原版 `ui-conversation/src/client/skeleton/InputBar.tsx:409-426`，逐条件照抄）。
///
/// 三层条件：
///  1. `claimActive`：输入框处于 claimed/submitting 且草稿以 claim.token 开头（`:412-413`）；
///  2. `rawHint`：**参数为空**（`draft.slice(token.length).trim() === ''`）时才有提示 ——
///     原版注释写明「a hint implies a single-line token draft」，用户已经在填参数就不再提示
///     （`:414-417`）；
///  3. 译文优先：`hintKey = 'hint.' + (name === 'goal' && hasGoal ? 'goal.active' : name)`，
///     字典里有这个键就用译文，没有才回落到机器给的 `rawHint`（`:419-426`）：
///     `translated !== hintKey ? translated : rawHint`。
///
/// 注意与「机器 hint」的关系：原版这一层**只决定显示哪一句**，不决定「显不显示」——
/// 显不显示由前面 claimActive / 参数为空两个条件决定。所以机器没给 hint 时，
/// 只要命令名在字典里，照样显示译文（原版 `:425` 的 `translated !== hintKey ? translated : rawHint`
/// 是「有译文就用译文」，不是「没 rawHint 就不显示」）。
///
/// 返回 null = 不显示幽灵提示。
String? ghostHintFor({
  required String draft,
  required ComposerClaim? claim,
  required bool claimActive,
  required bool hasGoal,
}) {
  if (!claimActive || claim == null) return null;
  if (!draft.startsWith(claim.token)) return null;
  final rest = draft.substring(claim.token.length);
  if (rest.trim().isNotEmpty) return null;
  final hintKey =
      'hint.${claim.name == 'goal' && hasGoal ? 'goal.active' : claim.name}';
  final translated = ComposerHints.text(hintKey);
  return translated ?? claim.hint;
}

/// 输入卡相关的字典常量（原版 conversation 命名空间 locales.ts:12-69 +
/// plan 命名空间 locales.ts:5-20）。手机端界面文案固定中文，所以这里只给 zh 一档；
/// 键名逐字照抄，取值逐字照抄，便于日后接 `language.locale` 时整体替换。
class ComposerHints {
  const ComposerHints._();

  /// 全部可用键（键名 = 原版字典键，值 = 原版简体中文）。
  static const Map<String, String> _zh = <String, String>{
    // conversation 命名空间（locales.ts:12-25）
    'quote.remove': '移除引用',
    'shortcut.newline': '换行',
    'shortcut.complementary': '使用互补的 Queue／Steer 方式',
    'shortcut.slash': '打开命令菜单',
    'shortcut.mention': '打开引用菜单',
    // locales.ts:7 的 PLAN_NEXT_ACTION_ZH，同时是 hint.plan 与 placeholder.plan 的值
    'hint.plan': '描述你的任务以生成计划',
    'hint.goal': '输入目标，智能体将持续执行',
    'hint.goal.active': '当前目标进行中。可输入 edit 修改 / pause 暂停 / resume 继续 / clear 清除',
    'placeholder.plan': '描述你的任务以生成计划',
    'placeholder.default': '发消息或创建任务, / 调用指令, @ 文件或对话',
    'placeholder.unavailable': '会话不可用',
    'placeholder.hero': '描述你想要构建的内容, / 调用指令, @ 文件或对话',
    'placeholder.workspace': '选择一个工作区开始',
    'placeholder.steerQueue': 'Cmd/Ctrl+Enter 插话发送全部排队消息',
    'input.commands': '添加文件或调用指令',
    'input.file': '文件',
    'input.stop': '停止生成',
    'input.send': '发送消息',
    'input.continue': '继续生成',
    'input.sending': '正在发送消息',
    'input.send.queue': '排队发送',
    'input.send.steer': '插话发送',
    // plan 命名空间（dsh-client-ui-plan/src/client/locales.ts:5,18-20）
    'chip.label': '计划',
    'chip.exitFailed': '退出计划模式失败',
  };

  /// 查字典；没有这个键返回 null（与原版 `translated !== hintKey ? translated : rawHint` 的判据同源）。
  static String? text(String key) => _zh[key];

  /// 原版 `t('input.commands')`：输入卡加号按钮的无障碍名。
  static const String commandsLabel = '添加文件或调用指令';
}

// =============================================================================
// 二、Plan chip（原版 PlanModeControl.tsx:19-70 + PlanModeControl.module.css）
// =============================================================================

/// Plan 模式的有效目标态（原版 `PlanModeControl.tsx:19-34`）。
///
/// 原版读 host 计算的 `plan` 投影：`pending ? !active : active` ——
/// 「折叠后的 host 值，不是客户端乐观值」。这里同样只吃一个**已折叠**的
/// 有效布尔：调用方（会话外壳）负责把投影折成 [PlanChipView.effective]。
///
/// **本内核没有那个投影**：`dsh-core-cpp` 里 `/plan` 只回一句 prompt
/// （`src/core/commands.cc:108-113`：`out["prompt"] = "请先给出一个分步计划，不要直接改代码。"`），
/// 既没有 plan 模式的开关端点，也没有 plan 投影可读。因此 chip 的**可用性**由
/// 调用方把 effective 传成 false 决定（原版 `:34` 的 `if (!target) return null`）。
class PlanChipView {
  const PlanChipView({
    required this.effective,
    this.leaving = false,
    this.error,
  });

  /// 有效目标态（原版 `pending ? !plan.active : plan.active`，:33）。
  final bool effective;

  /// 正在退出（原版 `leaving`，:38-42）：点击后置 true，退出请求落地后置回。
  final bool leaving;

  /// 退出失败时的一句错误（原版 `error`，:22,40-48）。
  final String? error;
}

/// Plan chip 的几何（原版 `PlanModeControl.module.css:9-24`）。
/// 尺寸逐条照 CSS，不从别处推。
class PlanChipMetrics {
  const PlanChipMetrics._();

  /// `.chip { height: 28px }`（:13）
  static const double height = 28;

  /// `.chip { min-width: 34px }`（:14）。
  static const double minWidth = 34;

  /// `.chip { padding: 0 8px }`（:15）。
  static const double horizontalPadding = 8;

  /// `.chip { gap: 4px }`（:12）—— 图标槽与文字之间。
  static const double iconGap = 4;

  /// `.chip { border-radius: var(--dsw-radius-sm) }`（:17）= 8px。
  static const double radius = 8;

  /// `.glyph { width: 14px; height: 14px }`（:49-55）。
  static const double glyphSize = 14;

  /// `.chip { font-size: 13px; font-weight: 500; line-height: 20px }`（:20-22）。
  static const double fontSize = 13;
  static const double lineHeight = 20;

  /// `.wrap { gap: 6px }`（:3-7）—— chip 与错误文案之间。
  static const double wrapGap = 6;

  /// `.error { font-size: 12px; line-height: 18px }`（:78-82）。
  static const double errorFontSize = 12;
  static const double errorLineHeight = 18;
}

/// Plan chip（原版 `PlanModeControl.tsx:51-68`）。
///
/// 渲染条件逐条照原版：
///   * `plan === undefined` 或有效目标为 false -> 整块不渲染（`PlanModeControl.tsx:32-34`）；
///   * 图标槽 14px，静止时是 plan 字形，**悬停/聚焦**时换成「关闭圆」
///     （`PlanModeControl.module.css:46-76`；手机没有悬停，所以恒显 plan 字形 ——
///     原版 `:57-60` 的 `.hoverGlyph { display: none }` 是默认态，触屏就停在这里）；
///   * 文字 = `chip.label` = 计划；
///   * 无障碍名 = `chip.on.aria`；`title` = `chip.on.title`；
///   * 失败后 chip 右侧出一句 `chip.exitFailed`（`PlanModeControl.tsx:67`）；
///   * leaving 期间按钮禁用（`:58`）。
class PlanChip extends StatelessWidget {
  const PlanChip({
    super.key,
    required this.pal,
    required this.view,
    required this.onTap,
  });

  final DshPalette pal;
  final PlanChipView view;

  /// 点击 = 退出计划模式（原版执行 `/plan off`，`index.ts:120-126`）。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // `PlanModeControl.tsx:34`：if (!target) return null。
    if (!view.effective) return const SizedBox.shrink();
    final error = view.error;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Semantics(
          button: true,
          label: ComposerHints.text('chip.on.aria'),
          // 原版 `.chip:disabled { opacity: .6 }`
          // （ui-plan/src/client/PlanModeControl.module.css:41-44）。
          child: Opacity(
            opacity: view.leaving ? 0.6 : 1,
            child: GestureDetector(
              onTap: view.leaving ? null : onTap,
              child: Container(
                height: PlanChipMetrics.height,
                constraints: const BoxConstraints(
                  minWidth: PlanChipMetrics.minWidth,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: PlanChipMetrics.horizontalPadding,
                ),
                decoration: BoxDecoration(
                  // `.chip { background: state-business-tertiary }`（module.css:18）。
                  color: pal.businessTertiary,
                  borderRadius: BorderRadius.circular(PlanChipMetrics.radius),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    SizedBox(
                      width: PlanChipMetrics.glyphSize,
                      height: PlanChipMetrics.glyphSize,
                      child: DshIcon(
                        // 原版 `IconPlanOutlineRegular size={14}`（PlanModeControl.tsx:62）。
                        path: DshIcons.planIcon,
                        viewBox: DshIcons.planIconVb,
                        size: PlanChipMetrics.glyphSize,
                        color: pal.businessPrimary,
                      ),
                    ),
                    const SizedBox(width: PlanChipMetrics.iconGap),
                    Text(
                      ComposerHints.text('chip.label') ?? '计划',
                      style: TextStyle(
                        fontSize: PlanChipMetrics.fontSize,
                        height: PlanChipMetrics.lineHeight /
                            PlanChipMetrics.fontSize,
                        fontWeight: FontWeight.w500,
                        // `.chip { color: state-business-primary }`（module.css:19）。
                        color: pal.businessPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (error != null) ...[
          // `.wrap { gap: 6px }`（module.css:3-7）。
          const SizedBox(width: PlanChipMetrics.wrapGap),
          Text(
            ComposerHints.text('chip.exitFailed') ?? '退出计划模式失败',
            style: TextStyle(
              fontSize: PlanChipMetrics.errorFontSize,
              height: PlanChipMetrics.errorLineHeight /
                  PlanChipMetrics.errorFontSize,
              // `.error { color: state-error-primary }`（module.css:78-82）。
              color: DshColors.error,
            ),
          ),
        ],
      ],
    );
  }
}

/// 计划模式是否让输入框占位改成 `placeholder.plan`（原版 `ui-conversation/src/client/skeleton/InputBar.tsx:85,433-435`）。
///
/// 原版：`planActive ? t('placeholder.plan') : t('placeholder.default')`，且
/// **steer 提示优先**（`canSteerQueue` 时先于 plan，见 `:430-435` 的注释）。
/// 本内核没有排队的 steer 通道（`dsh-core-cpp` 无 inbox/next-step），所以这里只有两档。
String composerPlaceholder({
  required bool disabled,
  required bool planActive,
}) {
  if (disabled) return ComposerHints.text('placeholder.unavailable')!;
  if (planActive) return ComposerHints.text('placeholder.plan')!;
  return ComposerHints.text('placeholder.default')!;
}

/// 说明：原版 Plan chip 的字号/行高是**裸 13px / 20px**（PlanModeControl.module.css:20-22），
/// 不跟 --dsh-content-font-size 轴走，所以这里也用字面值，不去读 ChatMetrics。