/// 账号设置区的数据模型与原版子控件。
///
/// 形状与数值全部照抄原版包 dsh-client-ui-settings-account：
///
/// - src/client/AccountSection.tsx:16-35（AccountSnapshot 形状）
/// - src/client/AccountSection.module.css:1-224（全部 px 值）
/// - src/client/formatBalance.ts:10-21（余额格式化，逐行照抄）
/// - src/client/AccountAvatar.tsx:11-19 与 AccountAvatar.module.css:1
/// - src/client/locales.ts:40-71（中文文案，逐字照抄）
/// - 宿主侧形状：dsh-deepseek-account/src/types.ts:7-70
///   （AccountClientMetadata、SignInAttemptView、AccountLinks、AccountView、
///   AccountProfile、AccountWallet、AccountDetails）
///
/// 本文件里没有任何自创的账号字段：宿主没给的一律留 null
/// （对应原版的 undefined），不补默认值、不造占位账号。
library;

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../dsh/client.dart';
import '../../dsh/theme.dart';

// ---------------------------------------------------------------------------
// 文案（原版 locales.ts:40-71 的 zh 字典，逐字照抄）
// ---------------------------------------------------------------------------

/// 账号区的全部中文文案。
///
/// 原版走 ctx.locale.register('settings.account', 字典) 的查找
/// （src/client/index.ts 的 ctx.locale.bind('settings.account')）。
/// 本仓库设置区没有多语言字典层，所以按既有做法把中文原文固化成常量，
/// 键名保持原版 key（locales.ts:40-71），可逐条核对。
class AccountStrings {
  AccountStrings._();

  static const modelSignInRequired = '当前模型暂不可用，请登录后再试';
  static const sessionExpired = '登录信息已失效，请重新登录';
  static const close = '关闭';
  static const addApiKey = '添加 API Key';
  static const retry = '重新登录';
  static const loginTitle = '开始使用';
  static const loginDescription = '登录 DeepSeek 账号，或添加 API Key，即可开始使用。你的项目和文件保存在本地。';
  static const browserTitle = '等待登录';
  static const browserPrompt = '没有自动打开新页面？';
  static const copyLink = '复制登录链接';
  static const copiedLink = '链接已复制';
  static const copyFailed = '复制失败';
  static const browserDescription = '，手动打开登录页完成登录。';
  static const timeoutTitle = '登录已超时';
  static const timeoutDescription = '请重新登录后继续操作。';
  static const failureTitle = '登录失败';
  static const platformFailed = '操作未完成，请重试';
  static const platformRetry = '重试';
  static const loading = '加载中…';
  static const settings = '设置';
  static const contactUs = '意见反馈';
  static const menu = '账号菜单';
  static const nav = '账号与余额';
  static const signedIn = '已登录 DeepSeek';
  static const signedOut = '尚未登录';
  static const signIn = '登录';
  static const signOut = '退出登录';
  static const signOutUnknownDescription = '暂时无法确认任务状态。退出登录可能会中断使用此账号的任务，是否继续？';
  static const signOutDescription = '退出登录不会丢失任何数据，你仍可以登录此账号。';
  static const signOutRunningDescription = '当前有进程正在执行中，点击“退出登录”，将会打断进程，是否即刻退出登录？';
  static const cancel = '取消';
  static const open = '打开浏览器';
  static const initializing = '正在发起登录…';
  static const waiting = '请在浏览器中继续';
  static const completing = '正在完成登录…';
  static const expired = '登录已过期，请重试。';
  static const failed = '操作未完成，请重试。';
  static const noResponse = '操作未完成，可能是网络异常，请检查你的网络状况后重试';
  static const settingsSignedOutTitle = '当前未登录 DeepSeek Harness 账号';
  static const settingsSignedOutDescription = '登录 DeepSeek Harness 账号获取专属 API Key';
  static const signInDescription = '登录 DeepSeek 账号以开始使用';
  static const profileUnavailable = '账号资料暂不可用';
  static const balance = '充值余额';
  static const bonusBalance = '赠金余额';
  static const balanceUnavailable = '前往开放平台查看';
  static const balanceSignedOut = '登录后查看';
  static const accountInfo = '更多账号信息';
  static const more = '更多';
  static const usage = '查询用量';
  static const topUp = '充值';
}

// ---------------------------------------------------------------------------
// 数据模型（对应 dsh-deepseek-account/src/types.ts）
// ---------------------------------------------------------------------------

/// 原版 AccountView['status']（types.ts:38-42）。
enum AccountStatus {
  /// 原版的 'signed-out'。
  signedOut,

  /// 原版的 'credential-stored'。
  credentialStored,
}

/// 原版 SignInAttemptView['phase']（types.ts:25-31）。
enum SignInPhase {
  initializing,
  waitingBrowser,
  exchanging,
  committing,
  succeeded,
  cancelled,
  expired,
  failed,
}

/// 原版 SignInAttemptView（types.ts:25-31）：登录尝试的最新状态。
class SignInAttempt {
  const SignInAttempt({
    required this.id,
    required this.phase,
    this.authorizeUrl,
    this.errorCode,
  });

  final String id;
  final SignInPhase phase;

  /// 原版 authorizeUrl?: string。
  final String? authorizeUrl;

  /// 原版 SignInErrorCode（types.ts:23）：
  /// 'no-response' | 'network' | 'protocol' | 'expired' | 'storage'。
  /// 只有 phase 为 failed 时才看它：原版 SignInDialog.tsx:37-38
  /// 用 errorCode === 'no-response' 选文案。
  final String? errorCode;

  /// 原版 AccountSection.tsx:99-100 的 active 判据：
  /// phase 属于 initializing / waiting-browser / exchanging / committing。
  bool get isActive => switch (phase) {
        SignInPhase.initializing ||
        SignInPhase.waitingBrowser ||
        SignInPhase.exchanging ||
        SignInPhase.committing =>
          true,
        _ => false,
      };
}

/// 原版 AccountLinks（types.ts:33-36）：不含 token 的两个平台地址。
class AccountLinks {
  const AccountLinks({required this.usageUrl, required this.topUpUrl});

  final String usageUrl;
  final String topUpUrl;
}

/// 原版 AccountView（types.ts:38-42）。
class AccountView {
  const AccountView({
    required this.status,
    required this.links,
    this.attempt,
  });

  final AccountStatus status;
  final AccountLinks links;

  /// 原版 attempt: SignInAttemptView | null；null 表示没有正在进行的尝试。
  final SignInAttempt? attempt;

  bool get isSignedIn => status == AccountStatus.credentialStored;
}

/// 原版 AccountProfile（types.ts:54-60）。
class AccountProfile {
  const AccountProfile({this.id, this.name, this.contact, this.avatarUrl});

  final String? id;
  final String? name;
  final String? contact;

  /// 原版 avatarUrl?: string | null。
  final String? avatarUrl;
}

/// 原版 AccountWallet（types.ts:62-65）：balance 是十进制字符串。
class AccountWallet {
  const AccountWallet({required this.currency, required this.balance});

  /// 原版的 'CNY' | 'USD'。
  final String currency;

  /// 原版的 balance: string（保留服务端精度）。
  final String balance;

  /// 原版 AccountSection.tsx:184 只对 CNY 用人民币符号，其余一律美元符号。
  String get symbol => currency == 'CNY' ? '¥' : r'$';
}

/// 原版 AccountDetails['balance'] 的 ready 分支（types.ts:69）。
class AccountBalance {
  const AccountBalance({required this.wallets, required this.bonusWallets});

  final List<AccountWallet> wallets;
  final List<AccountWallet> bonusWallets;
}

/// 原版 AccountDetails（types.ts:67-70）的客户端可见部分。
///
/// 原版每个字段是 ready 或 failed 的联合，而整块 details 本身可以是
/// undefined（尚未读取）。这里用两条字段表达三分支，语义一一对应：
/// - 值非 null -> ready；
/// - 值 null 且 failed 标记为 false -> 原版的 undefined（未加载）；
/// - 值 null 且 failed 标记为 true -> 原版的 failed。
class AccountDetails {
  const AccountDetails({
    this.profile,
    this.profileFailed = false,
    this.balance,
    this.balanceFailed = false,
  });

  final AccountProfile? profile;

  /// profile 读失败（原版 failed）。
  final bool profileFailed;

  final AccountBalance? balance;

  /// balance 读失败（原版 failed）。
  final bool balanceFailed;

  /// 原版 details?.profile === undefined（尚未加载）。
  bool get profileAbsent => profile == null && !profileFailed;

  /// 原版 details?.balance === undefined（尚未加载）。
  bool get balanceAbsent => balance == null && !balanceFailed;
}

/// 原版 AccountAvatarSnapshot（account-avatar.ts:4-9）。
class AccountAvatarSnapshot {
  const AccountAvatarSnapshot({required this.url, required this.status});

  final String url;

  /// 原版的 'loading' | 'ready' | 'failed'。
  final String status;

  bool get isReady => status == 'ready';
}

/// 原版 AccountSnapshot（AccountSection.tsx:16-35）在设置区用到的那几个字段。
///
/// 刻意不带 loginVisible / desktopOnboardingVisible / onboarding：
/// 那三个属于侧栏 launcher 与桌面引导（AccountMenu.tsx:60-62、
/// DesktopOnboardingEntry.tsx），不是 settings.section 的账号区内容。
class AccountSnapshot {
  const AccountSnapshot({
    this.view,
    this.details,
    this.avatar,
    this.failed = false,
  });

  /// 原版 view: AccountView | undefined：账号流没响应前为 null。
  final AccountView? view;

  /// 原版 details 是 AccountDetails 的 Partial（可以缺字段）。
  final AccountDetails? details;

  /// 原版 avatar: AccountAvatarSnapshot | undefined。
  final AccountAvatarSnapshot? avatar;

  /// 原版 failed: boolean：账号状态流本身失败。
  final bool failed;
}

// ---------------------------------------------------------------------------
// 余额格式化（原版 formatBalance.ts，逐行照抄）
// ---------------------------------------------------------------------------

/// 原版 formatBalance.ts:10-16 的逐行等价实现：
///
///   value.eq(0)     返回 符号 + 0.00
///   value.lt(0)     返回 负号 + 符号 + (绝对值小于一分 ? 0.01 : abs 四舍五入两位带千分位)
///   value.lt(0.01)  返回 小于号 + 符号 + 0.01
///   其余            返回 符号 + 截断两位带千分位
///
/// 三个必须保真的细节：
/// 1. 负数分支用 toFixed(2)（Big.js 默认 ROUND_HALF_UP，四舍五入）；
/// 2. 正数分支用 round(2, ROUND_DOWN)，即截断而不是四舍五入；
/// 3. 精确 0 显示 0.00，而 0 与 0.01 之间显示小于 0.01 那一支。
///
/// 本仓库没有 big.js（dsh-flutter/pubspec.yaml:37-54 无等价 decimal 包），
/// 所以用整数定点运算自己实现，语义按上面三条对齐。
String formatBalance(String amount, String symbol) {
  final BigDec value = BigDec.parse(amount);
  if (value.isZero) return '${symbol}0.00';
  if (value.isNegative) {
    final BigDec mag = value.abs();
    // 原版 value.gt(-0.01) 为真，等价于绝对值小于 0.01（不含）时显示 0.01。
    final String body = mag.compareTo(const BigDec.of(1, 2)) >= 0
        ? _addCommas(mag.toFixed2(halfUp: true))
        : '0.01';
    return '-$symbol$body';
  }
  if (value.compareTo(const BigDec.of(1, 2)) < 0) {
    return '<${symbol}0.01';
  }
  return '$symbol${_addCommas(value.toFixed2(halfUp: false))}';
}

/// 原版 formatBalance.ts:18-21 的 addCommas：
/// 整数部分按 Number().toLocaleString() 三位一组加千分位。
String _addCommas(String value) {
  final int dot = value.indexOf('.');
  final String integer = dot < 0 ? value : value.substring(0, dot);
  final String fraction = dot < 0 ? '' : value.substring(dot + 1);
  final StringBuffer out = StringBuffer();
  for (int i = 0; i < integer.length; i++) {
    if (i > 0 && (integer.length - i) % 3 == 0) out.write(',');
    out.write(integer[i]);
  }
  if (dot < 0) return out.toString();
  return '$out.$fraction';
}

/// 定点十进制：值 = 正负号 × unscaled / 10^scale。
///
/// 只为 [formatBalance] 存在，刻意做到最小：解析、比较大小、取绝对值、
/// 按两位小数截断或四舍五入。不追求 big.js 的全量 API。
///
/// 审计 #34：旧实现用 int 存 unscaled、用 int 做 `unscaled * 10^n` —— 超过 19 位
/// 十进制就 FormatException（int.parse）或静默 int64 溢出（比较/取整结果错）。现在
/// unscaled 用 BigInt（`parse` 任意位数，比较/舍入都是精确 BigInt 运算）；只有
/// `BigDec.of(int, int)` 的 const 构造仍保留 int 入参（调用方是 const 常量，值很小）。
class BigDec {
  const BigDec._(this._unscaled, this.scale, this.negative);

  /// 用 unscaled / 10^scale 构造（const：供 `const BigDec.of(1, 2)` 这类常量用）。
  const BigDec.of(int unscaled, this.scale)
      : _unscaled = unscaled,
        negative = unscaled < 0;

  /// 无符号 unscaled：`.of` 存 int，`parse` 存 BigInt（任意位数）。
  final Object _unscaled;
  final int scale;
  final bool negative;

  /// 非负的 unscaled 绝对值，统一成 BigInt（运算不会溢出）。
  BigInt get _magnitude {
    final Object raw = _unscaled;
    return raw is BigInt ? raw : BigInt.from(raw as int).abs();
  }

  /// 解析十进制字符串（原版 new Big(amount) 的入参形状）。
  ///
  /// 非法输入与原版一样抛：调用方只应喂 Platform 已验证的十进制字符串。
  factory BigDec.parse(String text) {
    final RegExpMatch? m =
        RegExp(r'^([+-]?)(\d+)(?:\.(\d+))?$').firstMatch(text.trim());
    if (m == null) {
      throw FormatException('invalid decimal', text);
    }
    final String fraction = m.group(3) ?? '';
    final String digits = (m.group(2) ?? '0') + fraction;
    return BigDec._(BigInt.parse(digits), fraction.length, m.group(1) == '-');
  }

  bool get isZero => _magnitude == BigInt.zero;

  bool get isNegative => negative && !isZero;

  BigDec abs() => BigDec._(_magnitude, scale, false);

  /// 与另一个值比大小（正确处理符号与不同 scale；BigInt 对齐，不溢出）。
  int compareTo(BigDec other) {
    final bool aNeg = isNegative;
    final bool bNeg = other.isNegative;
    if (aNeg != bNeg) return aNeg ? -1 : 1;
    final int common = scale > other.scale ? scale : other.scale;
    final BigInt a = _magnitude * _pow10(common - scale);
    final BigInt b = other._magnitude * _pow10(common - other.scale);
    final int cmp = a.compareTo(b);
    return aNeg ? -cmp : cmp;
  }

  /// 非负值转两位小数字符串（调用方保证非负）。
  ///
  /// halfUp 为 true：多余位四舍五入（big.js toFixed(2) 的默认行为）；
  /// halfUp 为 false：多余位截断（big.js round(2, ROUND_DOWN)）。
  String toFixed2({required bool halfUp}) {
    final BigInt magnitude = _magnitude;
    if (scale <= 2) {
      return _fixed2(magnitude * _pow10(2 - scale));
    }
    final BigInt divisor = _pow10(scale - 2);
    BigInt scaled = magnitude ~/ divisor;
    if (halfUp) {
      final BigInt dropped = magnitude % divisor;
      // big.js ROUND_HALF_UP：达到一半就进位。
      if (dropped * BigInt.two >= divisor) scaled += BigInt.one;
    }
    return _fixed2(scaled);
  }

  static BigInt _pow10(int n) => BigInt.from(10).pow(n);

  /// 把百分位整数拼成两位小数字符串（scaled 是 ×100 之后的值）。
  ///
  /// 刻意不写成插值表达式里带 ~/：Dart 会把 '~/' 当成对字符串做除法，
  /// 结果是 '1.toString().23' 这种运行期怪字符串（本轮实测踩到）。
  static String _fixed2(BigInt scaled) {
    final BigInt hundred = BigInt.from(100);
    final BigInt whole = scaled ~/ hundred;
    final int cents = (scaled % hundred).toInt();
    final String centsText = cents < 10 ? '0$cents' : '$cents';
    return '$whole.$centsText';
  }
}

// ---------------------------------------------------------------------------
// 会话配色里缺的原版 token（全部写明出处，不猜色）
// ---------------------------------------------------------------------------

/// 原版 CSS 用到、但本仓库 DshPalette 尚未收进来的几个 token。
///
/// 每个都写了原版出处与十六进制，取不到就从这里拿。
class AccountColors {
  AccountColors._();

  /// button-primary-fill 指向 brand-primary
  /// （ui-theme/src/styles/design-platform.css:203/355）：
  /// 亮色 neutral-bluish-1000 = rgb(15,17,21)，
  /// 暗色 neutral-bluish-50 = rgb(249,250,251)。
  static Color primaryFill(DshPalette pal) =>
      pal.dark ? const Color(0xFFF9FAFB) : const Color(0xFF0F1115);

  /// label-primary-foreground（design-platform.css:257/409）：
  /// 亮色 neutral-bluish-00 = 白，暗色 neutral-bluish-1000 = rgb(15,17,21)。
  static Color primaryFillForeground(DshPalette pal) =>
      pal.dark ? const Color(0xFF0F1115) : const Color(0xFFFFFFFF);

  /// bg-skeleton（design-platform.css:192/344）：
  /// 亮色 rgba(0,0,0,0.04)，暗色 rgba(255,255,255,0.08)。头像底色。
  static Color skeleton(DshPalette pal) =>
      pal.dark ? const Color(0x14FFFFFF) : const Color(0x0A000000);

  /// border-inverted（design-platform.css:194/346）：
  /// 亮色 rgba(0,0,0,0)（等于无描边），暗色 rgba(255,255,255,0.06)。
  /// SignInDialog.module.css:1 用它给对话框描边。
  static Color dialogStroke(DshPalette pal) =>
      pal.dark ? const Color(0x0FFFFFFF) : const Color(0x00000000);
}

// ---------------------------------------------------------------------------
// 图标几何（原版 ui-primitives artwork 的路径，原样搬）
// ---------------------------------------------------------------------------

/// 原版 IconRightUpOutlineRegular（AccountSection.tsx:168 用 size 12）。
///
/// 它由两笔组成：一个填充的直角括号及一条描边的斜线，
/// 一个 Path 画不出两种画法，所以这里单独做一个图标控件。
///
/// 几何取自 ui-primitives artwork 的 right-up-outline
/// （viewBox 0 0 16 16，Regular 档 stroke-width 1）：
/// 括号 M11.7256 2.77441 C12.5538 2.77469 13.2256 3.44616 13.2256 4.27441
/// V10.1416 H12.2256 V4.27441 ... H5.7207 V2.77441 Z；
/// 斜线 M2.77441 13.2255 L12.3756 3.62427。
class AccountRightUpIcon extends StatelessWidget {
  const AccountRightUpIcon({super.key, this.size = 12, this.color});

  final double size;
  final Color? color;

  static final Path _bracket = () {
    final Path p = Path()
      ..moveTo(11.7256, 2.77441)
      ..cubicTo(12.5538, 2.77469, 13.2256, 3.44616, 13.2256, 4.27441)
      ..lineTo(13.2256, 10.1416)
      ..lineTo(12.2256, 10.1416)
      ..lineTo(12.2256, 4.27441)
      ..cubicTo(12.2256, 3.99844, 12.0015, 3.77469, 11.7256, 3.77441)
      ..lineTo(5.7207, 3.77441)
      ..lineTo(5.7207, 2.77441)
      ..close();
    return p;
  }();

  static final Path _diagonal = () {
    final Path p = Path()
      ..moveTo(2.77441, 13.2255)
      ..lineTo(12.3756, 3.62427);
    return p;
  }();

  @override
  Widget build(BuildContext context) {
    final Color c =
        color ?? IconTheme.of(context).color ?? const Color(0xFF000000);
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _RightUpPainter(
          color: c,
          bracket: _bracket,
          diagonal: _diagonal,
        ),
      ),
    );
  }
}

class _RightUpPainter extends CustomPainter {
  const _RightUpPainter({
    required this.color,
    required this.bracket,
    required this.diagonal,
  });

  final Color color;
  final Path bracket;
  final Path diagonal;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 16.0, size.height / 16.0);
    canvas.drawPath(
      bracket,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      diagonal,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RightUpPainter old) =>
      old.color != color || old.bracket != bracket || old.diagonal != diagonal;
}

/// 原版 IconUserOutlineMedium（AccountAvatar.tsx:3,18 的头像兜底，size 16）。
///
/// 描边几何取自 ui-primitives artwork 的 user-outline（viewBox 0 0 16 16）：
/// 头 M8 8.25 C9.51878 8.25 10.75 7.01878 10.75 5.5 ...（半径 2.75 的圆）；
/// 肩 M2.5 14.5 C2.5 11.5 5.25 10.25 8 10.25 C10.75 10.25 13.5 11.5 13.5 14.5。
class AccountUserIcon extends StatelessWidget {
  const AccountUserIcon({super.key, this.size = 16, this.color});

  final double size;
  final Color? color;

  static final Path _path = () {
    final Path p = Path()
      ..moveTo(8, 8.25)
      ..cubicTo(9.51878, 8.25, 10.75, 7.01878, 10.75, 5.5)
      ..cubicTo(10.75, 3.98122, 9.51878, 2.75, 8, 2.75)
      ..cubicTo(6.48122, 2.75, 5.25, 3.98122, 5.25, 5.5)
      ..cubicTo(5.25, 7.01878, 6.48122, 8.25, 8, 8.25)
      ..close()
      ..moveTo(2.5, 14.5)
      ..cubicTo(2.5, 11.5, 5.25, 10.25, 8, 10.25)
      ..cubicTo(10.75, 10.25, 13.5, 11.5, 13.5, 14.5);
    return p;
  }();

  @override
  Widget build(BuildContext context) {
    final Color c =
        color ?? IconTheme.of(context).color ?? const Color(0xFF000000);
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _UserPainter(path: _path, color: c)),
    );
  }
}

class _UserPainter extends CustomPainter {
  const _UserPainter({required this.path, required this.color});

  final Path path;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 16.0, size.height / 16.0);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_UserPainter old) =>
      old.color != color || old.path != path;
}

// ---------------------------------------------------------------------------
// 基础控件（原版 AccountSection.module.css 的样式固化）
// ---------------------------------------------------------------------------

/// 原版 .card / .balanceCard 的壳（AccountSection.module.css:11-17）：
/// padding 12px 16px；border 0.5px settings-card-stroke；
/// border-radius radius-xl = 20；background settings-card-fill。
///
/// settings-card-fill 指向 bg-layer-2、settings-card-stroke 指向 border-l4
/// （ui-theme/src/styles/base.css:32-33），所以取 pal.bgLayer2 / pal.borderL4。
class AccountCard extends StatelessWidget {
  const AccountCard({super.key, required this.pal, required this.child});

  final DshPalette pal;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.xl),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: child,
    );
  }
}

/// 原版 .divider（AccountSection.module.css:77-79）：
/// border-top 0.5px solid border-l2。
class AccountDivider extends StatelessWidget {
  const AccountDivider({super.key, required this.pal});

  final DshPalette pal;

  @override
  Widget build(BuildContext context) =>
      Container(height: 0.5, color: pal.borderL2);
}

/// 原版 .linkButton（AccountSection.module.css:90-110）：
/// height 36；min-width 58；padding 0 14px；border 0.5px border-l3；
/// border-radius radius-md = 12；font-size 14 / line-height 22；
/// white-space nowrap；color label-primary；background transparent。
///
/// primary 打开 .primary（:143-148）：color label-primary-foreground、
/// background button-primary-fill、font-weight 500、border-color transparent。
/// muted 打开 .unavailableLink（:125-141）：color label-tertiary、
/// text-decoration underline、text-underline-offset 3px。
class AccountLinkButton extends StatelessWidget {
  const AccountLinkButton({
    super.key,
    required this.pal,
    required this.label,
    this.primary = false,
    this.muted = false,
    this.onTap,
  });

  final DshPalette pal;
  final String label;
  final bool primary;
  final bool muted;

  /// null 对应原版 aria-disabled 那一支（state === undefined）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Color fg = primary
        ? AccountColors.primaryFillForeground(pal)
        : muted
            ? pal.labelTertiary
            : pal.labelPrimary;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 36,
        constraints: const BoxConstraints(minWidth: 58),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: primary ? AccountColors.primaryFill(pal) : Colors.transparent,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(
            color: primary ? Colors.transparent : pal.borderL3,
            width: 0.5,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            fontWeight: primary ? FontWeight.w500 : FontWeight.w400,
            color: fg,
            decoration: muted ? TextDecoration.underline : null,
            decorationColor: muted ? fg : null,
          ),
        ),
      ),
    );
  }
}

/// 原版 ui-primitives 的 Button：
/// height 36 / padding 0 14px / radius-md = 12 / font-size 14 / line-height 22 /
/// color label-primary，disabled 时 opacity .4；
/// variant primary 换成 button-primary-fill + label-primary-foreground；
/// variant outline 用 inset 0.5px border-l3 描边（这里用 0.5px border 等价表达）。
class AccountButton extends StatelessWidget {
  const AccountButton({
    super.key,
    required this.pal,
    required this.label,
    required this.onTap,
    this.primary = false,
    this.disabled = false,
    this.minWidth,
  });

  final DshPalette pal;
  final String label;
  final VoidCallback? onTap;
  final bool primary;
  final bool disabled;

  /// .signInButton min-width 72（AccountSection.module.css:198-201）；
  /// .primaryButton/.secondaryButton min-width 72（SignInDialog.module.css:10）。
  final double? minWidth;

  @override
  Widget build(BuildContext context) {
    final double w = minWidth ?? 0;
    final Widget body = Container(
      height: 36,
      constraints: BoxConstraints(minWidth: w),
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: primary ? AccountColors.primaryFill(pal) : Colors.transparent,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: primary ? null : Border.all(color: pal.borderL3, width: 0.5),
      ),
      alignment: Alignment.center,
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 14,
          height: 22 / 14,
          fontWeight:
              (primary || minWidth != null) ? FontWeight.w500 : FontWeight.w400,
          color: primary
              ? AccountColors.primaryFillForeground(pal)
              : pal.labelPrimary,
        ),
      ),
    );
    final Widget shown = disabled ? Opacity(opacity: 0.4, child: body) : body;
    return GestureDetector(
      onTap: disabled ? null : onTap,
      behavior: HitTestBehavior.opaque,
      child: shown,
    );
  }
}

/// 原版 .amount（AccountSection.module.css:203-215）：
/// flex / wrap / justify-content flex-end；
/// font-size 18 / line-height 28 / font-weight 510；
/// 段与段之间用 ' + ' 连接（.amount 的子 span 相邻时用 ::before 插入）。
///
/// CSS 的 510 是可变字重，Flutter 的 FontWeight 只有百位档位，
/// 按仓库既有约定吸附到最近档位 w500（见
/// dsh-flutter/lib/render/text_style.dart:5）。
class AccountAmount extends StatelessWidget {
  const AccountAmount({super.key, required this.pal, required this.parts});

  final DshPalette pal;

  /// 每个钱包一段（原版 wallets.map），段间由 ' + ' 连接。
  final List<String> parts;

  @override
  Widget build(BuildContext context) {
    return Text(
      parts.join(' + '),
      textAlign: TextAlign.end,
      style: TextStyle(
        fontSize: 18,
        height: 28 / 18,
        fontWeight: FontWeight.w500,
        color: pal.labelPrimary,
      ),
    );
  }
}

/// 原版 AccountAvatar.tsx:11-19 与 .avatar（AccountSection.module.css:35-46）：
/// width 32 / height 32 / border-radius 50% / color label-tertiary /
/// background bg-skeleton；ready 时画图片（AccountAvatar.module.css:1 的
/// object-fit cover），否则 IconUserOutlineMedium size 16。
class AccountAvatarView extends StatelessWidget {
  const AccountAvatarView({
    super.key,
    required this.pal,
    required this.avatar,
    this.onImageFailed,
    this.size = 32,
  });

  final DshPalette pal;
  final AccountAvatarSnapshot? avatar;

  /// 原版 avatarFailed(avatar)：渲染失败回报给共享加载器
  /// （account-avatar.ts:44-48），让两个账号面一起退回图标。
  final ValueChanged<AccountAvatarSnapshot>? onImageFailed;

  /// 账号区的 .avatar 是 32；侧栏 AccountMenu.module.css:11 是 24。
  final double size;

  @override
  Widget build(BuildContext context) {
    final AccountAvatarSnapshot? a = avatar;
    final bool ready = a != null && a.isReady;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AccountColors.skeleton(pal),
        borderRadius: BorderRadius.circular(size / 2),
      ),
      child: ready
          ? Image.network(
              a.url,
              width: size,
              height: size,
              fit: BoxFit.cover,
              errorBuilder: (BuildContext _, Object _, StackTrace? _) {
                onImageFailed?.call(a);
                return const SizedBox.shrink();
              },
            )
          : AccountUserIcon(size: 16, color: pal.labelTertiary),
    );
  }
}

// ---------------------------------------------------------------------------
// 数据入口（可注入，绝不造假账号）
// ---------------------------------------------------------------------------

/// 账号区唯一的数据入口。
///
/// 为什么做成注入端口：原版 AccountSection 只是消费宿主账号流的展示层
/// （AccountSection.tsx:56-59 的 hooks.account），所有操作都由插件注入
/// （AccountSectionInjected，AccountSection.tsx:37-80）。
/// 本内核（dsh-core-cpp）根本没有 account Remote：全仓 grep -i account
/// 只命中 settings/endpoints.cc:669 的 account 字面量（网页搜索计费路由）
/// 与 web_tools.cc 的文案，所以账号数据只能由外部注入。
abstract interface class AccountStatePort {
  /// 最新的安全账号快照（原版 AccountSnapshot）。
  AccountSnapshot get snapshot;

  /// 订阅快照变化（原版 hooks.account.subscribe）。
  void addListener(VoidCallback listener);

  /// 取消订阅。
  void removeListener(VoidCallback listener);

  /// 重读账号资料与余额（原版 refreshAccount，AccountSection.tsx:65）。
  Future<void> refresh();

  /// 发起登录（原版 start，AccountSection.tsx:73）。
  Future<void> startSignIn();

  /// 取消指定登录尝试（原版 cancel，AccountSection.tsx:75）。
  Future<void> cancelSignIn(String attemptId);

  /// 退出登录（原版 signOut，AccountSection.tsx:79）。
  Future<void> signOut();

  /// 退出登录前检查是否有在跑的任务（原版 hasRunningAccountTasks，:77）。
  Future<bool> hasRunningAccountTasks();

  /// 打开平台页面（原版 openPlatformPage 或外链）。
  Future<void> openUrl(String url);
}

/// 宿主缺账号能力时抛出的异常。
///
/// 它表示接线缺失，不是用户可见的操作失败：界面不会把它画成
/// 原版的 failed 文案，而是在报告里列成阻塞。
class AccountCapabilityMissing implements Exception {
  const AccountCapabilityMissing(this.detail);

  final String detail;

  @override
  String toString() => 'AccountCapabilityMissing: $detail';
}

/// 宿主没有账号能力时的端口：只提供原版「没有数据」的那一支。
///
/// - snapshot 的 view / details / avatar 全为 null，等价于原版
///   view === undefined（账号流未响应）且 details === undefined；
/// - 账号区因此渲染原版 AccountSection.tsx:141-154 的未登录分支，
///   登录按钮按 :150 的 disabled = busy || state === undefined 保持禁用；
/// - 所有写操作抛 [AccountCapabilityMissing]，既不假装成功也不静默吞掉。
class UnavailableAccountPort implements AccountStatePort {
  const UnavailableAccountPort();

  /// 缺的是什么、原版对应哪几个 Remote，逐条写清。
  static const String detail =
      '内核没有账号端点：dsh-core-cpp/src 里不存在 account 系列 Remote，'
      '需要宿主补齐 dsh-deepseek-account 的 Remote 面'
      '（account/getState、account/watch、account/getProfile、'
      'account/getBalance、account/startSignIn、account/cancelSignIn、'
      'account/signOut、account/hasRunningAccountTasks，见 '
      'dsh-deepseek-account/src/index.ts:205/227/246/479/533/551/577/621）';

  @override
  AccountSnapshot get snapshot => const AccountSnapshot();

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}

  @override
  Future<void> refresh() async {}

  @override
  Future<void> startSignIn() async => throw const AccountCapabilityMissing(detail);

  @override
  Future<void> cancelSignIn(String attemptId) async =>
      throw const AccountCapabilityMissing(detail);

  @override
  Future<void> signOut() async => throw const AccountCapabilityMissing(detail);

  @override
  Future<bool> hasRunningAccountTasks() async => false;

  @override
  Future<void> openUrl(String url) async =>
      throw const AccountCapabilityMissing(detail);
}

/// 接本内核 `account/*` 端点的**真实**数据入口。
///
/// 为什么需要它：内核已补齐 5 个账号端点（`dsh-core-cpp/src/core/endpoints.cc:537-541`
/// 注册 getState / getProfile / getBalance / startSignIn / signOut，
/// 实现见 `src/account/endpoints.cc`），形状逐字段照原版
/// `dsh-deepseek-account/src/types.ts`。`DshClient` 也已经有点对点的入口
/// （`client.dart:accountState/accountProfile/accountBalance`，:1049-1074），
/// 但设置页此前只接 [UnavailableAccountPort]——明明有端点却画「无能力」，
/// 与原版 `settings.section` 的注册条件（`index.ts:318-334`）不符。
///
/// **与原版的差别（如实说明，不假装）**：
/// 1. 原版的账号状态是 `account/watch` **流**推送的（`index.ts:99-149`），
///    本内核刻意不注册该流（`src/account/endpoints.cc:53-56` 写明理由：
///    离线自足部署不连账号平台）。所以这里没有推送，只有
///    [refresh] 时重读一次——对应原版 `refreshAccount`（`index.ts:164-167`）。
/// 2. 原版登录走 OAuth PKCE + 浏览器回调；本内核 `startSignIn` 恒回
///    `account/sign-in-unsupported`（`src/account/endpoints.cc:242-265`）。
///    这里**不吞**这个拒绝：它原样抛给 AccountSection 的 `run`
///    （`AccountSection.tsx:112-116`），界面落原版 failed 文案。
/// 3. 未注册的 `account/cancelSignIn`、`account/hasRunningAccountTasks`
///    在 `client.dart` 里没有入口，这里按其原版语义给保守值
///    （cancel 为空操作、hasRunning 为 false）并在注释里标明。
///
/// 数据流：`refresh()` 读 getState（未登录就到此为止，与原版
/// `index.ts:69` 的同一判据）→ 已登录再并行读 getProfile / getBalance。
class DshAccountPort implements AccountStatePort {
  DshAccountPort(this.client);

  final DshClient client;

  AccountSnapshot _snapshot = const AccountSnapshot();
  final List<VoidCallback> _listeners = <VoidCallback>[];
  bool _refreshing = false;

  /// 原版 `revision` + `refreshing` 的合并防护（`index.ts:66-94`）：
  /// 同一时刻只跑一次读，避免设置页反复进入时打出一串重读。
  void _publish(AccountSnapshot next) {
    _snapshot = next;
    for (final VoidCallback l in List<VoidCallback>.of(_listeners)) {
      l();
    }
  }

  @override
  AccountSnapshot get snapshot => _snapshot;

  @override
  void addListener(VoidCallback listener) => _listeners.add(listener);

  @override
  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  /// 原版 `refresh`（`index.ts:68-96`）：未登录直接返回；
  /// 否则并行读 profile 与 balance，任一失败只把该字段标 failed。
  @override
  Future<void> refresh() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      final Map<String, dynamic>? raw = await client.accountState();
      // 端点缺失（旧内核）时与原版一致：view 保持 undefined，
      // 界面画「尚未登录」并用 disabled 的登录按钮（:150）。
      if (raw == null) {
        _publish(const AccountSnapshot());
        return;
      }
      final AccountView view = _parseView(raw);
      final bool signedIn = view.isSignedIn;
      if (!signedIn) {
        // 原版 :69：未登录不读 profile/balance，details 保持 undefined。
        _publish(AccountSnapshot(view: view));
        return;
      }
      AccountProfile? profile;
      bool profileFailed = false;
      AccountBalance? balance;
      bool balanceFailed = false;
      // 原版 :80-92 的 Promise.all：两条读相互独立，失败各标各的。
      final Map<String, dynamic>? p = await client.accountProfile();
      if (p == null) {
        profileFailed = true;
      } else {
        profile = _parseProfile(p);
      }
      final Map<String, dynamic>? b = await client.accountBalance();
      if (b == null) {
        balanceFailed = true;
      } else {
        balance = _parseBalance(b);
      }
      _publish(
        AccountSnapshot(
          view: view,
          details: AccountDetails(
            profile: profile,
            profileFailed: profileFailed,
            balance: balance,
            balanceFailed: balanceFailed,
          ),
        ),
      );
    } finally {
      _refreshing = false;
    }
  }

  /// 原版 `account.startSignIn`。本内核明确拒绝（不是静默成功），
  /// 拒绝原样抛出，由 AccountSection 的 run 落 failed（见类注释第 2 条）。
  @override
  Future<void> startSignIn() async {
    await client.rpc('account/startSignIn', const <String, dynamic>{});
  }

  /// 原版 `cancelSignIn`（`index.ts:247`）。本内核**未注册**该端点
  /// （`src/account/endpoints.cc:53-56` 明列为范围外），所以这里没有
  /// RPC 可发：保持为空操作，不假装成功也不抛——原版取消一个已经结算的
  /// 尝试也是无害 no-op。
  @override
  Future<void> cancelSignIn(String attemptId) async {
    if (attemptId.isEmpty) return;
  }

  /// 原版 `signOut`（`index.ts:253-257`）：本内核已实现（删本地 grant 是
  /// 幂等 no-op，回未登录 AccountView，见 `src/account/endpoints.cc:269-283`）。
  @override
  Future<void> signOut() async {
    await client.rpc('account/signOut', const <String, dynamic>{});
    await refresh();
  }

  /// 原版 `hasRunningAccountTasks`（`index.ts:248-252`）。本内核未注册该端点，
  /// 且本客户端**没有**按账号 token 计量的运行任务表（任务都挂在会话上，
  /// 与账号无关），所以恒 false 是事实而不是占位。
  @override
  Future<bool> hasRunningAccountTasks() async => false;

  /// 原版在浏览器里是 `window.open`（`AccountSection.tsx:121-136` 的
  /// `<a target="_blank">` 与 `:172` 的登录链接）。安卓侧等价物是
  /// ACTION_VIEW Intent，即 url_launcher 的 `launchUrl`
  /// （与 chat_row.dart:543、browser_panel.dart:165 同一做法）。
  @override
  Future<void> openUrl(String url) async {
    final String raw = url.trim();
    if (raw.isEmpty) return;
    final Uri? uri = Uri.tryParse(raw);
    if (uri == null) throw AccountCapabilityMissing('无效的链接: $url');
    final bool ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok) throw AccountCapabilityMissing('无法打开链接: $url');
  }

  // ---------------------------------------------------------------- wire 解析

  /// 原版 `AccountView`（types.ts:38-42）：`{status, links, attempt}`。
  static AccountView _parseView(Map<String, dynamic> raw) {
    final Map<String, dynamic> links = _map(raw['links']);
    return AccountView(
      status: raw['status'] == 'credential-stored'
          ? AccountStatus.credentialStored
          : AccountStatus.signedOut,
      links: AccountLinks(
        usageUrl: (links['usageUrl'] as String?) ?? '',
        topUpUrl: (links['topUpUrl'] as String?) ?? '',
      ),
      attempt: _parseAttempt(raw['attempt']),
    );
  }

  /// 原版 `SignInAttemptView`（types.ts:25-31）：`{id, phase, authorizeUrl?, errorCode?}`。
  static SignInAttempt? _parseAttempt(Object? value) {
    if (value is! Map) return null;
    final String phase = (value['phase'] as String?) ?? '';
    final SignInPhase? parsed = switch (phase) {
      'initializing' => SignInPhase.initializing,
      'waiting-browser' => SignInPhase.waitingBrowser,
      'exchanging' => SignInPhase.exchanging,
      'committing' => SignInPhase.committing,
      'succeeded' => SignInPhase.succeeded,
      'cancelled' => SignInPhase.cancelled,
      'expired' => SignInPhase.expired,
      'failed' => SignInPhase.failed,
      // 词表外的 phase 一律当「没有可画的尝试」返回 null：原版对未知
      // 取值会渲染 undefined 分支，画成空状态，而不是硬塞一个假阶段。
      _ => null,
    };
    if (parsed == null) return null;
    return SignInAttempt(
      id: (value['id'] as String?) ?? '',
      phase: parsed,
      authorizeUrl: value['authorizeUrl'] as String?,
      errorCode: value['errorCode'] as String?,
    );
  }

  /// 原版 `AccountProfile`（types.ts:54-60）。
  static AccountProfile _parseProfile(Map<String, dynamic> raw) => AccountProfile(
        id: raw['id'] as String?,
        name: raw['name'] as String?,
        contact: raw['contact'] as String?,
        avatarUrl: raw['avatarUrl'] as String?,
      );

  /// 原版 `AccountDetails['balance']` 的 ready 分支（types.ts:69）：
  /// `{wallets, bonusWallets}`。注意内核回的可能是
  /// `{status:'ready', value:[...], bonusWallets:[...]}` 这种 Remote 包壳
  /// （types.ts:69 的联合体），两种形状都认。
  static AccountBalance _parseBalance(Map<String, dynamic> raw) {
    final Object? wallets = raw['wallets'] ?? raw['value'];
    return AccountBalance(
      wallets: _parseWallets(wallets),
      bonusWallets: _parseWallets(raw['bonusWallets']),
    );
  }

  static List<AccountWallet> _parseWallets(Object? value) {
    if (value is! List) return const <AccountWallet>[];
    return <AccountWallet>[
      for (final Object? e in value)
        if (e is Map)
          AccountWallet(
            currency: (e['currency'] as String?) ?? '',
            // balance 是十进制**字符串**（服务端精度，types.ts:64）。
            // 内核可能给字符串也可能给数字（JSON 数字），两种都收成字符串。
            balance: switch (e['balance']) {
              final String s => s,
              final num n => n.toString(),
              _ => '',
            },
          ),
    ];
  }

  static Map<String, dynamic> _map(Object? v) {
    if (v is Map<String, dynamic>) return v;
    if (v is Map) {
      return <String, dynamic>{
        for (final MapEntry<Object?, Object?> e in v.entries)
          if (e.key is String) e.key as String: e.value,
      };
    }
    return const <String, dynamic>{};
  }
}
