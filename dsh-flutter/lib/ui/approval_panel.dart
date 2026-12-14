import 'package:material_ui/material_ui.dart';

import '../dsh/question.dart';
import '../dsh/theme.dart';
import 'motion.dart';

/// 工具审批卡片，对应原版 `ui-approval` 的 `ApprovalCard`。
///
/// 原版结构（`ApprovalPanel.module.css:1-29`、`ApprovalCard.tsx:60-89`）：
///   * 卡片圆角 `--dsw-radius-xl`(20)，1px solid amber-400 描边，
///     底色 `input-major`，外加两层 elevation（发丝线在阴影里，不是 border）；
///   * **顶部有一条独立告示条**：amber-100 底、amber-500 字、13/18，
///     左边一个 8px 状态点 —— 这是「等待审批」最重要的状态位；
///   * 正文 12/16 起、标题 15/24 w500、描述 13/20 secondary、命令详情 13/20
///     tertiary 等宽，正文可滚 max-height 336；
///   * 底部按钮区右对齐，按钮是 Button md：**36px 高 / 圆角 12 / 14px 字**，
///     拒绝 = outline（inset 0.5px border-l3），允许 = **brand-primary**
///     （亮色近黑 / 暗色近白），**不是**发送按钮那种蓝色。
///
/// 早先实现把告示条、20 圆角、36px 按钮、brand 色全部漏掉，观感差一代。
class ApprovalPanel extends StatelessWidget {
  const ApprovalPanel({
    super.key,
    required this.request,
    required this.pal,
    this.onAnswer,
    this.onAlwaysAllow,
  });

  final ApprovalRequest request;
  final DshPalette pal;

  /// true = 允许一次（`allowed-once`），false = 拒绝（`rejected`）。
  ///
  /// 取值语义照原版 `ApprovalDecision`（`dsh-client-ui-approval/src/client/
  /// contract/slots.ts:76`）：交互 UI 只能回这两个值；映射成 wire 字符串的
  /// 地方在 `dsh/client.dart` 的 `answerApproval`。
  ///
  /// **「允许一次」是一次性的**：这次放行只覆盖当前这一条工具调用，不写任何
  /// 持久授权；下一同类调用会重新弹这张卡（原版 `dsh-sdk-protocol/src/
  /// types.ts:233`："One-shot client decision; grants never persist beyond
  /// this operation."）。
  final void Function(bool allow)? onAnswer;

  /// 「始终允许」；为 null 时不渲染第三枚按钮。
  ///
  /// 注意：这是**独立于** `allowed-once` 的持久通道（原版 `ApprovalCardInput.
  /// onAlways`，slots.ts:229）。本内核目前没有任何持久授权后端，所以
  /// `chat_page.dart` 从不传它，这张卡实际只会出现「拒绝 / 允许一次」两枚。
  final VoidCallback? onAlwaysAllow;

  /// 告示条 / 描边用的琥珀色，取自 design-platform.css 的 amber 阶。
  static const Color _amber400 = Color(0xFFF7AD31);
  static const Color _amber500 = Color(0xFFF59E0B);
  static const Color _amber100 = Color(0xFFFEF5E7);
  static const Color _amber900 = Color(0xFF27241F);

  /// brand-primary：亮色近黑、暗色近白（`design-platform.css:203 / :355`）。
  Color get _brandPrimary => pal.dark ? const Color(0xFFF9FAFB) : const Color(0xFF0F1115);
  Color get _brandOnPrimary =>
      pal.dark ? const Color(0xFF0F1115) : pal.labelOnColor;

  @override
  Widget build(BuildContext context) {
    final stripBg = pal.dark ? _amber900 : _amber100;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.xl),
        // 原版 1px solid amber-400（不是半透明 warn）。
        border: Border.all(color: _amber400, width: 1),
        boxShadow: const [
          BoxShadow(color: Color(0x08000000), offset: Offset(0, 3), blurRadius: 8),
          BoxShadow(color: Color(0x05000000), blurRadius: 16),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // ---- 顶部告示条 ----
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            color: stripBg,
            child: Row(
              children: [
                // StateDot：8px 实心圆，与文字同色。
                Container(
                  width: 8,
                  height: 8,
                  decoration: const BoxDecoration(
                    color: _amber500,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '等待审批',
                  style: const TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    color: _amber500,
                  ),
                ),
              ],
            ),
          ),
          // ---- 正文（可滚，上限 336）----
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 336),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    request.reason.isEmpty
                        ? '工具 ${request.toolName} 需要你的授权才能执行。'
                        : request.reason,
                    style: TextStyle(
                      fontSize: 15,
                      height: 24 / 15,
                      fontWeight: FontWeight.w500,
                      color: pal.labelPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '工具 ${request.toolName} 请求执行。允许后本次调用会立即运行，'
                    '拒绝则该调用返回失败。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          // ---- 按钮区（右对齐，36px 高）----
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                _btn(
                  context,
                  label: '拒绝',
                  filled: false,
                  onTap: () => onAnswer?.call(false),
                ),
                if (onAlwaysAllow != null) ...[
                  const SizedBox(width: 8),
                  _btn(
                    context,
                    label: '始终允许',
                    filled: false,
                    onTap: onAlwaysAllow!,
                  ),
                ],
                const SizedBox(width: 8),
                _btn(
                  context,
                  // 原版文案是 `allowOnce` = 「允许一次」
                  // （dsh-client-ui-approval/src/client/locales.ts:10，
                  // ApprovalCard.tsx:84 `allowLabel ?? t('allowOnce')`）。
                  // 写成「允许」会让用户以为是持久授权；本按钮只放行这一次。
                  label: '允许一次',
                  filled: true,
                  onTap: () => onAnswer?.call(true),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _btn(
    BuildContext context, {
    required String label,
    required bool filled,
    required VoidCallback onTap,
  }) {
    return Pressable(
      scale: 0.96,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          // 原版 Button md：36 高 / padding 0 14 / 圆角 12 / 14px 字。
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: filled ? _brandPrimary : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
            // outline 用 inset 0.5px border-l3；这里用 Border 近似。
            border: filled
                ? null
                : Border.all(color: pal.borderL3, width: 0.5),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 14,
              height: 20 / 14,
              fontWeight: FontWeight.w500,
              color: filled ? _brandOnPrimary : pal.labelSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
