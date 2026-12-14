import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../../dsh/icons.dart';
import '../motion.dart';

/// 「当前无可用余额」提示：\\`shell.quota-notice\\` 座位的 ACCOUNT_QUOTA 分支。
///
/// # 原版依据
///
/// * 座位注册（\\`dsh-client-ui-settings-account/src/client/index.ts:297-304\\`）：
///
/// \`\`\`text
/// ctx.remoteAccess.whenAccess('account/watch', () => ctx.slots.inject('shell.quota-notice', () => ctx.slots.register({
///   name: 'shell.quota-notice', locale: 'settings.account',
///   select: owner => owner.code === 'ACCOUNT_QUOTA' ? owner : null,
///   ...
/// }, AccountQuotaNotice)))
/// \`\`\`
///
///   —— 只有 \\`owner.code === 'ACCOUNT_QUOTA'\\` 的提示才归账号插件接管，其它码不接。
/// * 主体（\\`AccountQuotaNotice.tsx:63-80\\`）：未登录 / 没有原生页面宿主时退化为
///   Toast（原版 \\`<Toast text={message} icon={<IconWarningOutlineRegular size={18} />} onDone={dismiss} />\\`）；
///   已登录且有原生充值页时才画 Modal，标题 \\`quotaTitle\\`、说明 \\`quotaDescription\\`、
///   取消 + \\`quotaTopUp\\`「去充值」。
/// * 文案逐字取自 \\`client/locales.ts:68-70\\`。
///
/// # 手机上的形态（与上面一一对应，没有发明新页面）
///
/// 本移植没有原生充值页宿主（\\`openPlatformPage\\` 在本内核不存在），所以恒走
/// 原版**未登录/无宿主**那一条分支：警告 Toast + 主文案 + 取消/去充值两颗按钮，
/// 不画「假 Modal」。站内充值入口在设置 → 账号与余额（\\`quotaDescription\\` 自己
/// 就指向那里）。
///
/// # 数据面
///
/// 触发条件是「宿主报了 ACCOUNT_QUOTA」。内核有该错误码
/// （\\`dsh-core-cpp/src/foundation/status.cc:27\\`：\\`kLlmAccountQuota -> "ACCOUNT_QUOTA"\\`），
/// 但**没有** shell.quota-notice 这层提示座位：它属于聊天外壳的帧级提示，
/// 本移植的聊天错误走 [turn-failure] 行内。所以这里出的是「判定 + 渲染」两件
/// 可直接接的组件，接线见报告「接线需求」。
class QuotaNotice {
  const QuotaNotice({required this.message, this.ownerCode = accountQuotaCode});

  /// 错误码（原版 \\`owner.code\\`）。
  final String ownerCode;

  /// 宿主给的说明文本（原版 \\`matched.message\\`，未登录分支直接显示它）。
  final String message;

  /// 是否归账号插件接管（原版 \\`select\\`，\\`index.ts:299\\`）。
  bool get claimedByAccount => ownerCode == accountQuotaCode;

  /// 原版 select 的等价物：只有 ACCOUNT_QUOTA 归这里。
  static QuotaNotice? select({required String ownerCode, required String message}) {
    final QuotaNotice notice = QuotaNotice(ownerCode: ownerCode, message: message);
    return notice.claimedByAccount ? notice : null;
  }
}

/// 额度不足错误码（\\`foundation/status.cc:27\\`）。
const String accountQuotaCode = 'ACCOUNT_QUOTA';

/// 三条文案（\\`client/locales.ts:68-70\\`，zh 字典）。
class QuotaNoticeCopy {
  QuotaNoticeCopy._();

  /// quotaTitle（locales.ts:68）。
  static const String quotaTitle = '当前无可用余额';

  /// quotaDescription（locales.ts:69）。
  static const String quotaDescription = '没有可用额度时，DeepSeek Harness 无法开始新的任务，是否前往充值？或者可以稍后前往 设置 → 账号与余额 进行充值。';

  /// quotaTopUp（locales.ts:70）。
  static const String quotaTopUp = '去充值';

  /// 取消（locales.ts:57 的 cancel）。
  static const String cancel = '取消';
}

/// 提示主体。\\`onDismiss\\` = 原版 \\`dismiss\\`，\\`onTopUp\\` = 原版
/// 「去充值」按钮（没有原生页面宿主时由调用方打开设置里的账号页）。
class AccountQuotaNoticeBody extends StatelessWidget {
  const AccountQuotaNoticeBody({
    super.key,
    required this.pal,
    required this.notice,
    required this.onDismiss,
    this.onTopUp,
  });

  final DshPalette pal;
  final QuotaNotice notice;
  final VoidCallback onDismiss;

  /// null = 本部署没有充值去处，只留「取消」（与原版无 \\`openPlatformPage\\`
  /// 时只有 Toast 的处境一致，但这里保留主文案，见文件头）。
  final VoidCallback? onTopUp;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL3, width: 0.5),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 原版 Toast 的图标是 IconWarningOutlineRegular size 18
              // （AccountQuotaNotice.tsx:64）；这里用同一档状态色 --warn。
              DshIcon(
                path: DshIcons.dataIcon,
                viewBox: DshIcons.dataIconVb,
                size: 18,
                color: DshColors.warn,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  QuotaNoticeCopy.quotaTitle,
                  style: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 原版 Toast 直接显示 message；这里先给原版 Modal 的说明（信息更全），
          // 宿主文本非空且与说明不同时补一行。
          Text(
            QuotaNoticeCopy.quotaDescription,
            style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
          ),
          if (notice.message.isNotEmpty && notice.message != QuotaNoticeCopy.quotaDescription) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              notice.message,
              style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              _button(
                label: QuotaNoticeCopy.cancel,
                filled: false,
                onTap: onDismiss,
              ),
              if (onTopUp != null) ...<Widget>[
                const SizedBox(width: 8),
                _button(
                  label: QuotaNoticeCopy.quotaTopUp,
                  filled: true,
                  onTap: onTopUp!,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _button({required String label, required bool filled, required VoidCallback onTap}) {
    return Pressable(
      scale: 0.97,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: filled ? pal.labelPrimary : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: filled ? null : Border.all(color: pal.borderL4, width: 0.5),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: filled ? pal.bgBase : pal.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }
}