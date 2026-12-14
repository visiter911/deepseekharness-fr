/// 「账号与余额」设置区的 section 主体。
///
/// 逐项对照原版 dsh-client-ui-settings-account（settings.section，id 为 account，
/// order -10，label 取 locales.ts 的 nav；注册点见 src/client/index.ts:318-334），
/// 渲染文件 src/client/AccountSection.tsx:85-218 的全部条目：
///
/// 分支一（原版 :141-154，未登录且没有正在进行的登录尝试）：
///   居中的「当前未登录 DeepSeek Harness 账号」标题、说明与「登录」按钮。
///
/// 分支二（原版 :155-217，已登录或登录进行中）：
///   - 身份卡（头像 32 + 名字 14/22 w500 + 状态文案）
///   - 「更多账号信息」链接（仅已登录，尾随 12px 右上传送图标）
///   - 登录进行中的动作行（「打开浏览器」外链与「取消」）
///   - 余额卡：充值余额行、（条件）赠金余额行、分隔线、「更多」行
///     （查询用量与充值）
///
/// 所有 px、字号、行高、圆角、配色与文案都从原版 CSS 与 locale 抄来，
/// 取值依据写在各处注释里。数据一律经 AccountStatePort 注入；
/// 宿主没有账号能力时用 UnavailableAccountPort 只渲染未登录那一支。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../motion.dart';
import 'account_widgets.dart';

/// 账号区。
///
/// pal 由外层设置页传入（沿用本仓库其它 section 的构造约定，见
/// dsh-flutter/lib/ui/settings/general_section.dart:22）。
/// port 是账号数据入口，缺省为 UnavailableAccountPort：
/// 宿主没有账号能力时只画原版的未登录分支，不造假数据。
class AccountSection extends StatefulWidget {
  const AccountSection({
    super.key,
    required this.pal,
    this.port = const UnavailableAccountPort(),
  });

  final DshPalette pal;
  final AccountStatePort port;

  @override
  State<AccountSection> createState() => _AccountSectionState();
}

class _AccountSectionState extends State<AccountSection> {
  /// 原版 AccountSection.tsx:92 的 busy：一个动作正在跑。
  bool busy = false;

  /// 原版 AccountSection.tsx:91 的 failed：最近一次动作失败。
  bool failed = false;

  @override
  void initState() {
    super.initState();
    widget.port.addListener(_onChange);
    // 原版 AccountMenu.tsx:30-33：每次进入设置页读一次账号资料与余额。
    unawaited(widget.port.refresh());
  }

  @override
  void dispose() {
    widget.port.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    setState(() {});
  }

  /// 原版 AccountSection.tsx:112-116 的 run：置 busy、清 failed，
  /// 无论成败都复位 busy，失败只记一个 failed。
  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final AccountSnapshot snap = widget.port.snapshot;
    final AccountView? view = snap.view;
    final AccountDetails? details = snap.details;
    final bool signedIn = view?.isSignedIn ?? false;
    final SignInAttempt? attempt = view?.attempt;
    final bool active = attempt?.isActive ?? false;

    // 原版 :141：!signedIn && !active 时只画未登录那一支。
    if (!signedIn && !active) return _signedOut(pal, snap, view);

    // 原版 :93-97：profile / wallets / bonusWallets / showBonusRow。
    final AccountProfile? profile = details?.profile;
    final AccountBalance? balance = details?.balance;
    final List<AccountWallet> wallets = balance?.wallets ?? const <AccountWallet>[];
    final List<AccountWallet> bonus = balance?.bonusWallets ?? const <AccountWallet>[];

    // 原版 :95-96 用 new Big(wallet.balance).gt(0) 过滤赠金钱包。
    final List<AccountWallet> bonusShown = <AccountWallet>[
      for (final AccountWallet w in bonus)
        if (BigDec.parse(w.balance).compareTo(const BigDec.of(0, 1)) > 0) w,
    ];

    // 原版 :97：balance 未就绪时赠金行仍要画（行内会画 loading 或
    // 「前往开放平台查看」），只有读到 ready 且确实没有赠金时才隐藏。
    final bool showBonusRow =
        details == null || balance == null || bonusShown.isNotEmpty;

    // 原版 :137-140 的状态文案。
    final String statusText = _statusText(
      snap: snap,
      attempt: attempt,
      active: active,
      signedIn: signedIn,
      profile: profile,
      details: details,
    );

    return ListView(
      padding: EdgeInsets.zero,
      children: <Widget>[
        // 原版 .section（AccountSection.module.css:1-9）：flex column、
        // gap 16、padding 8px 0、font-size 13、line-height 22、
        // color label-primary。手机上是可滚动列，所以用 ListView 保滚动、
        // Padding 保 padding，gap 16 由块之间的 SizedBox(height: 16) 表达。
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: DefaultTextStyle(
            style: TextStyle(
              fontSize: 13,
              height: 22 / 13,
              color: pal.labelPrimary,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _identityCard(pal, snap, view, signedIn, profile, statusText),
                const SizedBox(height: 16),
                if (active && attempt != null) ...<Widget>[
                  _actionsRow(pal, attempt),
                  const SizedBox(height: 16),
                ],
                _balanceCard(
                  pal: pal,
                  view: view,
                  details: details,
                  wallets: wallets,
                  bonusShown: bonusShown,
                  showBonusRow: showBonusRow,
                  signedIn: signedIn,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------------
  // 分支一：未登录（原版 AccountSection.tsx:141-154 与 .signedOut CSS）
  // -------------------------------------------------------------------

  /// 原版 :141-154。
  ///
  /// .signedOut（AccountSection.module.css:156-166）：flex column、
  /// align-items center、justify-content center、min-height calc(100% + 16px)、
  /// margin-bottom -16px、padding-bottom 8px、color label-primary。
  ///
  /// 那套负边距的净效果是：内容在一个高度为「容器 +16」、下内边距 8 的
  /// 盒子（box-sizing border-box）里居中，等价于整体下移 4px。
  /// 这里用 Center 加 top 16 / bottom 8 的不对称内边距复现同一位置
  /// （盒子高 = 内容 + 24，内容中心 = 容器中心 + 4），没有另造布局。
  /// .signedOutContent 的 min-height 60、padding 12px 0、gap 20 照抄。
  Widget _signedOut(DshPalette pal, AccountSnapshot snap, AccountView? view) {
    final String description = (failed || snap.failed)
        ? AccountStrings.failed
        : AccountStrings.settingsSignedOutDescription;
    return Center(
      child: Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 60),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // .signedOutCopy：column、gap 4、width 100%、居中。
                Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    // .signedOutTitle：14px、line-height 22px。
                    Text(
                      AccountStrings.settingsSignedOutTitle,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        height: 22 / 14,
                        color: pal.labelPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    // .signedOutDescription：12px、line-height 18px、
                    // color label-tertiary。
                    Text(
                      description,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                // 原版 :150-151：Button variant primary、min-width 72、
                // disabled = busy || state === undefined。
                AccountButton(
                  pal: pal,
                  label: AccountStrings.signIn,
                  primary: true,
                  minWidth: 72,
                  disabled: busy || view == null,
                  onTap: () => unawaited(_run(widget.port.startSignIn)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // -------------------------------------------------------------------
  // 分支二：身份卡（原版 :157-170）
  // -------------------------------------------------------------------

  /// 原版 :157-170。
  ///
  /// .card（AccountSection.module.css:11-25）：padding 12px 16px、
  /// 0.5px settings-card-stroke、radius-xl=20、settings-card-fill，
  /// 且 display flex、align-items center、justify-content space-between、
  /// gap 16（gap 由这里 Row 的 SizedBox(width: 16) 表达）。
  Widget _identityCard(
    DshPalette pal,
    AccountSnapshot snap,
    AccountView? view,
    bool signedIn,
    AccountProfile? profile,
    String statusText,
  ) {
    final Widget identity = Row(
      children: <Widget>[
        // .avatar 32×32（样式在 AccountAvatarView 内）。
        AccountAvatarView(
          pal: pal,
          avatar: signedIn ? snap.avatar : null,
          size: 32,
        ),
        const SizedBox(width: 10),
        // .identityCopy：column、min-width 0。
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // .name：14px、w500。原版 :163 是
              // profile?.name ?? t('signedIn')，未登录时 t('signedOut')。
              Text(
                signedIn
                    ? (profile?.name ?? AccountStrings.signedIn)
                    : AccountStrings.signedOut,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  height: 22 / 14,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
              // .status：color label-tertiary。
              Text(
                statusText,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 22 / 13,
                  color: pal.labelTertiary,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    final Widget? info = (signedIn && view != null)
        // 原版 :167-169：a.accountInfo 指向平台根地址，尾随
        // IconRightUpOutlineRegular size 12。
        // .accountInfo（:217）：inline-flex、align-items center、gap 2、
        // color label-primary、font-size 13、line-height 22、无下划线。
        ? Pressable(
            scale: 0.97,
            child: GestureDetector(
              onTap: () => unawaited(
                _run(
                  () => widget.port.openUrl(accountRootUrl(view.links.usageUrl)),
                ),
              ),
              behavior: HitTestBehavior.opaque,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      AccountStrings.accountInfo,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 22 / 13,
                        color: pal.labelPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  AccountRightUpIcon(size: 12, color: pal.labelPrimary),
                ],
              ),
            ),
          )
        : null;

    return AccountCard(
      pal: pal,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(child: identity),
          if (info != null) ...<Widget>[const SizedBox(width: 16), info],
        ],
      ),
    );
  }

  // -------------------------------------------------------------------
  // 分支二：登录进行中的动作行（原版 :171-178）
  // -------------------------------------------------------------------

  /// 原版 :171-178。
  ///
  /// .actions（:81-88）：display flex、justify-content flex-end、
  /// align-items center、gap 10、flex-wrap wrap。
  Widget _actionsRow(DshPalette pal, SignInAttempt attempt) {
    final String? authorizeUrl = attempt.authorizeUrl;
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: <Widget>[
        if (authorizeUrl != null) ...<Widget>[
          // 原版 :172-175：.linkButton 外链；URL 补当前配色
          // （authorize-url.ts:10-14 加 theme=light|dark）。
          AccountLinkButton(
            pal: pal,
            label: AccountStrings.open,
            onTap: () => unawaited(
              _run(
                () => widget.port.openUrl(
                  authorizeUrlWithTheme(authorizeUrl, pal.dark),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
        ],
        // 原版 :176-177：Button variant outline，
        // disabled = busy || phase === committing。
        AccountButton(
          pal: pal,
          label: AccountStrings.cancel,
          disabled: busy || attempt.phase == SignInPhase.committing,
          onTap: () => unawaited(
            _run(() => widget.port.cancelSignIn(attempt.id)),
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------------
  // 状态文案（原版 :137-140）
  // -------------------------------------------------------------------

  /// 原版 :137-140 的判定链，顺序照抄：
  ///
  ///   failed || streamFailed || attempt phase 为 failed  -> failed
  ///   attempt phase 为 expired                            -> expired
  ///   active                                              -> initializing / waiting / completing
  ///   signedIn                                            -> profile.contact ??
  ///                                                          (details.profile 未加载 ? loading : profileUnavailable)
  ///   其余                                                 -> signInDescription
  String _statusText({
    required AccountSnapshot snap,
    required SignInAttempt? attempt,
    required bool active,
    required bool signedIn,
    required AccountProfile? profile,
    required AccountDetails? details,
  }) {
    if (failed || snap.failed || attempt?.phase == SignInPhase.failed) {
      return AccountStrings.failed;
    }
    if (attempt?.phase == SignInPhase.expired) {
      return AccountStrings.expired;
    }
    if (active && attempt != null) {
      return switch (attempt.phase) {
        SignInPhase.initializing => AccountStrings.initializing,
        SignInPhase.waitingBrowser => AccountStrings.waiting,
        _ => AccountStrings.completing,
      };
    }
    if (signedIn) {
      final String? contact = profile?.contact;
      if (contact != null) return contact;
      final bool unloaded = details == null || details.profileAbsent;
      return unloaded
          ? AccountStrings.loading
          : AccountStrings.profileUnavailable;
    }
    return AccountStrings.signInDescription;
  }

  // -------------------------------------------------------------------
  // 分支二：余额卡（原版 :179-215）
  // -------------------------------------------------------------------

  /// 原版 :179-215。
  ///
  /// .balanceCard（:65-69）：flex column、gap 8、padding 12px 16px、
  /// 0.5px settings-card-stroke、radius-xl=20、settings-card-fill。
  /// 行结构：充值余额行、（条件）分隔线与赠金余额行、分隔线与「更多」行。
  Widget _balanceCard({
    required DshPalette pal,
    required AccountView? view,
    required AccountDetails? details,
    required List<AccountWallet> wallets,
    required List<AccountWallet> bonusShown,
    required bool showBonusRow,
    required bool signedIn,
  }) {
    // 「前往开放平台查看」链接：原版 platformLink（:133-136）。
    // 单笔钱包读取失败时仍指向同一入口（destination 来自账号链接，
    // 不是钱包响应）；state === undefined 时对应原版的 aria-disabled。
    Widget platformLink(String label, {required bool muted}) {
      return AccountLinkButton(
        pal: pal,
        label: label,
        muted: muted,
        onTap: view == null
            ? null
            : () => unawaited(
                  _run(() => widget.port.openUrl(view.links.usageUrl)),
                ),
      );
    }

    // .row（:71-75）：flex、align-items center、justify-content space-between、
    // gap 16、min-height 40、padding 6px 0、box-sizing border-box。
    Widget row(Widget left, Widget right) {
      return Container(
        constraints: const BoxConstraints(minHeight: 40),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: <Widget>[
            Expanded(child: left),
            const SizedBox(width: 16),
            Flexible(child: right),
          ],
        ),
      );
    }

    // 余额数字：原版 wallets.map，每笔一个 span，
    // span 之间由 .amount > span + span::before 的 ' + ' 分隔。
    Widget amounts(List<AccountWallet> list) {
      return AccountAmount(
        pal: pal,
        parts: <String>[
          for (final AccountWallet w in list) formatBalance(w.balance, w.symbol),
        ],
      );
    }

    // ---- 充值余额行（原版 :180-189）----
    final Widget balanceRight;
    if (signedIn && wallets.isNotEmpty) {
      balanceRight = amounts(wallets);
    } else if (!signedIn || details == null || details.balanceAbsent) {
      // 原版 :186-187：未登录或余额尚未读取时给 .unavailable 文案。
      balanceRight = _unavailable(
        pal,
        signedIn ? AccountStrings.loading : AccountStrings.balanceSignedOut,
      );
    } else {
      // 原版 :188：读到失败时给带下划线的平台链接。
      balanceRight = platformLink(AccountStrings.balanceUnavailable, muted: true);
    }

    // ---- 赠金余额行（原版 :190-204）----
    final Widget bonusRight;
    if (bonusShown.isNotEmpty) {
      bonusRight = amounts(bonusShown);
    } else if (details == null || details.balanceAbsent) {
      // 原版 :199-200：余额未加载时画 loading。
      bonusRight = _unavailable(pal, AccountStrings.loading);
    } else {
      // 原版 :201：读到失败时画平台链接。
      bonusRight = platformLink(AccountStrings.balanceUnavailable, muted: true);
    }

    return AccountCard(
      pal: pal,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          row(
            Text(AccountStrings.balance, style: rowTextStyle(pal)),
            balanceRight,
          ),
          if (signedIn && showBonusRow) ...<Widget>[
            AccountDivider(pal: pal),
            row(
              Text(AccountStrings.bonusBalance, style: rowTextStyle(pal)),
              bonusRight,
            ),
          ],
          AccountDivider(pal: pal),
          // ---- 更多行（原版 :205-214）：左侧 .secondary 文案，
          // 右侧 .links 组（flex、justify-content flex-end、gap 10、wrap）----
          row(
            Text(
              AccountStrings.more,
              style: TextStyle(
                fontSize: 13,
                height: 22 / 13,
                color: pal.labelTertiary,
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Flexible(child: platformLink(AccountStrings.usage, muted: false)),
                const SizedBox(width: 10),
                Flexible(
                  child: AccountLinkButton(
                    pal: pal,
                    label: AccountStrings.topUp,
                    primary: true,
                    onTap: view == null
                        ? null
                        : () => unawaited(
                              _run(
                                () => widget.port.openUrl(view.links.topUpUrl),
                              ),
                            ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// .row 里普通文案的样式（继承 .section 的 13/22）。
  TextStyle rowTextStyle(DshPalette pal) => TextStyle(
        fontSize: 13,
        height: 22 / 13,
        color: pal.labelPrimary,
      );

  /// .unavailable（AccountSection.module.css:59-63）：color label-tertiary。
  Widget _unavailable(DshPalette pal, String text) => Text(
        text,
        maxLines: 2,
        textAlign: TextAlign.end,
        style: TextStyle(
          fontSize: 13,
          height: 22 / 13,
          color: pal.labelTertiary,
        ),
      );
}

// ---------------------------------------------------------------------------
// 顶层辅助（原版两个纯函数，这里保持纯函数便于单测）
// ---------------------------------------------------------------------------

/// 原版 authorize-url.ts:10-14：把当前配色写进登录链接的 theme 参数，
/// 不丢 Host 已经放上去的任何参数。
String authorizeUrlWithTheme(String authorizeUrl, bool dark) {
  final Uri? uri = Uri.tryParse(authorizeUrl);
  if (uri == null) return authorizeUrl;
  return uri
      .replace(queryParameters: <String, String>{
        ...uri.queryParameters,
        'theme': dark ? 'dark' : 'light',
      })
      .toString();
}

/// 原版 AccountSection.tsx:167 的 new URL('/', state.links.usageUrl)：
/// 只取平台根地址（去掉 path、query 与 fragment）。
String accountRootUrl(String usageUrl) {
  final Uri? uri = Uri.tryParse(usageUrl);
  if (uri == null) return usageUrl;
  // 原版 new URL('/', usageUrl) 的结果是 scheme://host/，不带 ? 与 #。
  // Uri.replace(query: '') 会留下一个空 ?，所以这里显式拼装。
  return '${uri.scheme}://${uri.authority}/';
}
