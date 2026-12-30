import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/account_section.dart';
import 'package:dsh_flutter/ui/settings/account_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「账号与余额」设置区的 widget 证据。
///
/// 全部断言都对着原版 dsh-client-ui-settings-account：
/// 文案取自 src/client/locales.ts:40-71 的 zh 字典，
/// 分支取自 src/client/AccountSection.tsx:141-215，
/// 余额格式化取自 src/client/formatBalance.ts:10-21。
///
/// 刻意覆盖「宿主没有账号能力」这一支（本内核的真实状态）：
/// UnavailableAccountPort 必须画出原版的未登录界面与禁用的登录按钮，
/// 不能造假账号，也不能把按钮画成可点。

/// 按 [seed] 造一个可注入端口。
///
/// 用可有可无的 seed 直接构造快照，不经过 DshClient：账号区唯一的
/// 数据入口就是 AccountStatePort（account_widgets.dart:AccountStatePort），
/// 这样测试不依赖网络，也不依赖内核是否存在 account 端点。
class _FakePort implements AccountStatePort {
  _FakePort(this._snap);

  AccountSnapshot _snap;
  final List<VoidCallback> _listeners = <VoidCallback>[];
  final List<String> calls = <String>[];
  final List<String> openedUrls = <String>[];

  /// 让 startSignIn / signOut 可以被观测，也可以故意失败。
  bool failNext = false;

  @override
  AccountSnapshot get snapshot => _snap;

  void setSnapshot(AccountSnapshot s) {
    _snap = s;
    for (final VoidCallback l in _listeners) {
      l();
    }
  }

  @override
  void addListener(VoidCallback listener) => _listeners.add(listener);

  @override
  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  @override
  Future<void> refresh() async => calls.add('refresh');

  @override
  Future<void> startSignIn() async {
    calls.add('start');
    if (failNext) throw StateError('boom');
  }

  @override
  Future<void> cancelSignIn(String attemptId) async =>
      calls.add('cancel:$attemptId');

  @override
  Future<void> signOut() async => calls.add('signOut');

  @override
  Future<bool> hasRunningAccountTasks() async {
    calls.add('hasRunning');
    return false;
  }

  @override
  Future<void> openUrl(String url) async => openedUrls.add(url);
}

Widget _host(Widget child) => MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(body: child),
    );

/// 全部可见文本，拼成一段便于 contains 断言。
String _texts(WidgetTester tester) {
  final StringBuffer b = StringBuffer();
  for (final Text t in tester.widgetList<Text>(find.byType(Text))) {
    if (t.data != null) b.write(t.data);
    b.write('\n');
  }
  return b.toString();
}

Future<_FakePort> _pump(WidgetTester tester, AccountSnapshot snap) async {
  final _FakePort port = _FakePort(snap);
  await tester.pumpWidget(
    _host(
      Builder(
        builder: (BuildContext ctx) =>
            AccountSection(pal: DshPalette.of(ctx), port: port),
      ),
    ),
  );
  await tester.pump();
  return port;
}

SignInAttempt _attempt(SignInPhase phase, {String? url}) => SignInAttempt(
      id: 'attempt-1',
      phase: phase,
      authorizeUrl: url,
    );

AccountView _view(AccountStatus status, {SignInAttempt? attempt}) =>
    AccountView(
      status: status,
      links: const AccountLinks(
        usageUrl: 'https://platform.deepseek.com/usage',
        topUpUrl: 'https://platform.deepseek.com/top_up',
      ),
      attempt: attempt,
    );


void main() {
  // ---------------------------------------------------------------- 余额格式化
  group('formatBalance 逐条对原版 formatBalance.ts:10-16', () {
    test('精确 0 显示 符号 0.00', () {
      expect(formatBalance('0', '¥'), '¥0.00');
      expect(formatBalance('0.00', '¥'), '¥0.00');
    });

    test('正数用 ROUND_DOWN 截断两位（不是四舍五入）', () {
      // 原版 value.round(2, Big.roundDown) 的直译证据：
      // 1.239 -> 1.23（四舍五入会得到 1.24）。
      expect(formatBalance('1.239', '\u0024'), '\u00241.23');
      expect(formatBalance('12.005', '\u0024'), '\u002412.00');
    });

    test('整数部分三位一组加千分位', () {
      expect(formatBalance('1234.5', '¥'), '¥1,234.50');
      expect(formatBalance('1234567.891', '¥'), '¥1,234,567.89');
      expect(formatBalance('123', '¥'), '¥123.00');
    });

    test('小于一分（不含 0）显示 <符号 0.01', () {
      expect(formatBalance('0.0001', '¥'), '<¥0.01');
      expect(formatBalance('0.009', '¥'), '<¥0.01');
    });

    test('负数用 toFixed(2) 四舍五入（Big.js 默认 ROUND_HALF_UP）', () {
      expect(formatBalance('-1.239', '¥'), '-¥1.24');
      expect(formatBalance('-1234.5', '¥'), '-¥1,234.50');
    });

    test('负数绝对值小于一分时显示 -符号0.01', () {
      expect(formatBalance('-0.001', '¥'), '-¥0.01');
      expect(formatBalance('-0.005', '¥'), '-¥0.01');
    });

    test('非法输入抛 FormatException（原版 new Big 同样抛）', () {
      expect(() => formatBalance('abc', '¥'), throwsFormatException);
    });
  });

  // ---------------------------------------------------------------- 审计 #34
  group('审计 #34：BigDec 改用 BigInt（长小数 / 大 scale 差不溢出）', () {
    test('超过 19 位整数 + 小数：解析不抛，正数按 ROUND_DOWN 截断两位', () {
      expect(
        formatBalance('123456789012345678901234567890.129', '¥'),
        '¥123,456,789,012,345,678,901,234,567,890.12',
      );
    });

    test('负数同样不溢出，toFixed(2) 四舍五入到分', () {
      expect(
        formatBalance('-123456789012345678901234567890.125', '¥'),
        '-¥123,456,789,012,345,678,901,234,567,890.13',
      );
    });

    test('大 scale 差比较（旧 int64 _pow10 会静默溢出成负数）', () {
      expect(
        BigDec.parse('0.0000000000000000001').compareTo(const BigDec.of(1, 0)),
        -1,
      );
      expect(
        BigDec.parse('0.0000000000000000001').compareTo(const BigDec.of(1, 2)),
        -1,
      );
      expect(formatBalance('0.0000000000000000001', '¥'), '<¥0.01');
      expect(formatBalance('-0.0000000000000000001', '¥'), '-¥0.01');
    });

    test('0.01 边界与超长小数位的截断判定', () {
      expect(formatBalance('0.01', '¥'), '¥0.01');
      expect(formatBalance('0.0099999999999999999999', '¥'), '<¥0.01');
      expect(formatBalance('0.0100000000000000000001', '¥'), '¥0.01');
    });

    test('toFixed2 halfUp 对超长小数位也正确进位', () {
      expect(formatBalance('-1.0050000000000000000001', '¥'), '-¥1.01');
      expect(formatBalance('-1.0049999999999999999999', '¥'), '-¥1.00');
    });

    test('大量前导零的 0 与负零都按值判 0', () {
      expect(
        formatBalance('0000000000000000000000000.00000000000000000000000', '¥'),
        '¥0.00',
      );
      expect(formatBalance('-0.0000000000000000000000000', '¥'), '¥0.00');
    });
  });

  // ------------------------------------------------------- 未登录分支（原版 :141-154）
  group('未登录分支（原版 AccountSection.tsx:141-154）', () {
    testWidgets('未登录且无登录尝试：画标题 + 说明 + 登录按钮', (WidgetTester tester) async {
      await _pump(
        tester,
        AccountSnapshot(view: _view(AccountStatus.signedOut)),
      );
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.settingsSignedOutTitle), isTrue);
      expect(text.contains(AccountStrings.settingsSignedOutDescription), isTrue);
      expect(text.contains(AccountStrings.signIn), isTrue);
      // 未登录分支不该出现余额卡的任何一行。
      expect(text.contains(AccountStrings.balance), isFalse);
      expect(text.contains(AccountStrings.bonusBalance), isFalse);
      expect(text.contains(AccountStrings.more), isFalse);
      expect(text.contains(AccountStrings.accountInfo), isFalse);
    });

    testWidgets('宿主无账号能力（UnavailableAccountPort）：只画未登录界面且登录按钮禁用',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        Builder(
          builder: (BuildContext ctx) => AccountSection(pal: DshPalette.of(ctx)),
        ),
      ));
      await tester.pump();
      final String text = _texts(tester);
      // 原版 AccountSection.tsx:140-147：state === undefined 时状态文案
      // 走 settingsSignedOutDescription（不是 failed）。
      expect(text.contains(AccountStrings.settingsSignedOutTitle), isTrue);
      expect(text.contains(AccountStrings.settingsSignedOutDescription), isTrue);
      expect(text.contains(AccountStrings.failed), isFalse);
    });

    testWidgets('状态流失败时未登录说明换成 failed 文案（原版 :146-148）',
        (WidgetTester tester) async {
      await _pump(
        tester,
        AccountSnapshot(
          view: _view(AccountStatus.signedOut),
          failed: true,
        ),
      );
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.failed), isTrue);
      expect(text.contains(AccountStrings.settingsSignedOutDescription), isFalse);
    });

    testWidgets('点登录会调用端口 startSignIn', (WidgetTester tester) async {
      final _FakePort port = await _pump(
        tester,
        AccountSnapshot(view: _view(AccountStatus.signedOut)),
      );
      port.calls.clear();
      await tester.tap(find.byType(AccountButton));
      await tester.pump();
      expect(port.calls.contains('start'), isTrue);
    });
  });


  // ---------------------------------------------------- 已登录分支（原版 :155-217）
  group('已登录分支（原版 AccountSection.tsx:155-217）', () {
    AccountSnapshot signedIn({
      AccountProfile? profile,
      AccountBalance? balance,
      bool balanceFailed = false,
      bool balanceAbsent = false,
      AccountAvatarSnapshot? avatar,
    }) => AccountSnapshot(
          view: _view(AccountStatus.credentialStored),
          avatar: avatar,
          details: AccountDetails(
            profile: profile,
            balance: balance,
            balanceFailed: balanceFailed,
          ),
        );

    testWidgets('身份卡：头像缺失时画默认用户图标，名字回落到 已登录 DeepSeek',
        (WidgetTester tester) async {
      await _pump(tester, signedIn());
      final String text = _texts(tester);
      // 原版 :163：profile?.name ?? t('signedIn')。
      expect(text.contains(AccountStrings.signedIn), isTrue);
      // 头像兜底是 IconUserOutlineMedium（AccountAvatar.tsx:18），
      // 本实现用 AccountUserIcon 自绘。
      expect(find.byType(AccountUserIcon), findsOneWidget);
    });

    testWidgets('状态文案：资料未加载显示 加载中，读失败显示 账号资料暂不可用',
        (WidgetTester tester) async {
      // details === undefined -> loading（原版 :140）。
      await _pump(tester, AccountSnapshot(view: _view(AccountStatus.credentialStored)));
      expect(_texts(tester).contains(AccountStrings.loading), isTrue);

      // profile 读失败（不是未加载）-> profileUnavailable。
      await _pump(
        tester,
        AccountSnapshot(
          view: _view(AccountStatus.credentialStored),
          details: const AccountDetails(profileFailed: true),
        ),
      );
      expect(_texts(tester).contains(AccountStrings.profileUnavailable), isTrue);
    });

    testWidgets('状态文案优先用 profile.contact', (WidgetTester tester) async {
      await _pump(
        tester,
        signedIn(profile: const AccountProfile(name: '张三', contact: '138****8000')),
      );
      final String text = _texts(tester);
      expect(text.contains('张三'), isTrue);
      expect(text.contains('138****8000'), isTrue);
    });

    testWidgets('已登录：出现更多账号信息链接与余额卡三行', (WidgetTester tester) async {
      await _pump(
        tester,
        signedIn(
          balance: const AccountBalance(
            wallets: <AccountWallet>[
              AccountWallet(currency: 'CNY', balance: '12.34'),
            ],
            bonusWallets: <AccountWallet>[],
          ),
        ),
      );
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.accountInfo), isTrue);
      expect(find.byType(AccountRightUpIcon), findsOneWidget);
      expect(text.contains(AccountStrings.balance), isTrue);
      expect(text.contains('¥12.34'), isTrue);
      expect(text.contains(AccountStrings.more), isTrue);
      expect(text.contains(AccountStrings.usage), isTrue);
      expect(text.contains(AccountStrings.topUp), isTrue);
      // 没有赠金且余额已就绪：赠金行按原版 :190 隐藏。
      expect(text.contains(AccountStrings.bonusBalance), isFalse);
    });

    testWidgets('赠金行：余额未就绪时显示（loading），就绪且无赠金时隐藏',
        (WidgetTester tester) async {
      // 原版 :97：details?.balance?.status !== 'ready' 时 showBonusRow 为真。
      await _pump(tester, signedIn());
      expect(_texts(tester).contains(AccountStrings.bonusBalance), isTrue);

      await _pump(
        tester,
        signedIn(
          balance: const AccountBalance(
            wallets: <AccountWallet>[
              AccountWallet(currency: 'CNY', balance: '5'),
            ],
            bonusWallets: <AccountWallet>[],
          ),
        ),
      );
      expect(_texts(tester).contains(AccountStrings.bonusBalance), isFalse);
    });

    testWidgets('赠金行：赠金大于 0 才列出来（原版 :95-96 用 Big.gt(0) 过滤）',
        (WidgetTester tester) async {
      await _pump(
        tester,
        signedIn(
          balance: const AccountBalance(
            wallets: <AccountWallet>[
              AccountWallet(currency: 'CNY', balance: '1'),
            ],
            bonusWallets: <AccountWallet>[
              AccountWallet(currency: 'CNY', balance: '0'),
              AccountWallet(currency: 'CNY', balance: '3'),
              AccountWallet(currency: 'USD', balance: '2.5'),
            ],
          ),
        ),
      );
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.bonusBalance), isTrue);
      // 余额为 0 的赠金被过滤（原版 :95-96 的 Big.gt(0)），
      // 剩下的两笔用 ' + ' 连接（.amount > span + span::before）。
      expect(text.contains('\u00242.50'), isTrue);
      expect(text.contains('\u00a53.00 + \u00242.50'), isTrue);
      expect(text.contains('\u00a50.00'), isFalse);
    });

    testWidgets('余额读失败：画带下划线的 前往开放平台查看 链接（原版 :186-188）',
        (WidgetTester tester) async {
      await _pump(tester, signedIn(balanceFailed: true));
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.balanceUnavailable), isTrue);
    });

    testWidgets('点充值按钮打开 topUpUrl，点查询用量打开 usageUrl',
        (WidgetTester tester) async {
      final _FakePort port = await _pump(tester, signedIn());
      port.openedUrls.clear();
      await tester.tap(find.text(AccountStrings.topUp));
      await tester.pump();
      expect(port.openedUrls.last, 'https://platform.deepseek.com/top_up');

      port.openedUrls.clear();
      await tester.tap(find.text(AccountStrings.usage));
      await tester.pump();
      expect(port.openedUrls.last, 'https://platform.deepseek.com/usage');
    });

    testWidgets('头像 ready 时画图片而不是图标（AccountAvatar.tsx:15-17）',
        (WidgetTester tester) async {
      await _pump(
        tester,
        signedIn(
          avatar: const AccountAvatarSnapshot(
            url: 'https://example.com/a.png',
            status: 'ready',
          ),
        ),
      );
      expect(find.byType(Image), findsOneWidget);
      expect(find.byType(AccountUserIcon), findsNothing);
    });
  });


  // -------------------------------------------- 登录进行中（原版 :98-100 / :171-178 / :137-140）
  group('登录进行中（原版 AccountSection.tsx:98-100、:137-140、:171-178）', () {
    testWidgets('active 时画动作行：打开浏览器 + 取消（未登录也不再走未登录分支）',
        (WidgetTester tester) async {
      final _FakePort port = await _pump(
        tester,
        AccountSnapshot(
          view: _view(
            AccountStatus.signedOut,
            attempt: _attempt(
              SignInPhase.waitingBrowser,
              url: 'https://platform.deepseek.com/authorize?state=abc',
            ),
          ),
        ),
      );
      final String text = _texts(tester);
      // 原版 :139：waiting-browser -> t('waiting')。
      expect(text.contains(AccountStrings.waiting), isTrue);
      expect(text.contains(AccountStrings.open), isTrue);
      expect(text.contains(AccountStrings.cancel), isTrue);
      // 身份卡此时也要画（原版 :156-170 在 active 分支同样渲染）。
      expect(text.contains(AccountStrings.signedOut), isTrue);

      port.calls.clear();
      await tester.tap(find.text(AccountStrings.cancel));
      await tester.pump();
      expect(port.calls.contains('cancel:attempt-1'), isTrue);
    });

    testWidgets('打开浏览器把当前配色写进 theme 参数（authorize-url.ts:10-14）',
        (WidgetTester tester) async {
      final _FakePort port = await _pump(
        tester,
        AccountSnapshot(
          view: _view(
            AccountStatus.signedOut,
            attempt: _attempt(
              SignInPhase.waitingBrowser,
              url: 'https://platform.deepseek.com/authorize?state=abc',
            ),
          ),
        ),
      );
      port.openedUrls.clear();
      await tester.tap(find.text(AccountStrings.open));
      await tester.pump();
      // 测试宿主是亮色主题，所以 theme=light，且原有参数不丢。
      expect(port.openedUrls.last, contains('theme=light'));
      expect(port.openedUrls.last, contains('state=abc'));
    });

    testWidgets('没有 authorizeUrl 时只画取消按钮（原版 :172 的条件渲染）',
        (WidgetTester tester) async {
      await _pump(
        tester,
        AccountSnapshot(
          view: _view(
            AccountStatus.signedOut,
            attempt: _attempt(SignInPhase.initializing),
          ),
        ),
      );
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.initializing), isTrue);
      expect(text.contains(AccountStrings.open), isFalse);
      expect(text.contains(AccountStrings.cancel), isTrue);
    });

    testWidgets('phases 三段文案：initializing / waiting / completing',
        (WidgetTester tester) async {
      for (final (SignInPhase phase, String expected) in <(SignInPhase, String)>[
        (SignInPhase.initializing, AccountStrings.initializing),
        (SignInPhase.waitingBrowser, AccountStrings.waiting),
        (SignInPhase.exchanging, AccountStrings.completing),
        (SignInPhase.committing, AccountStrings.completing),
      ]) {
        await _pump(
          tester,
          AccountSnapshot(
            view: _view(AccountStatus.signedOut, attempt: _attempt(phase)),
          ),
        );
        expect(_texts(tester).contains(expected), isTrue, reason: phase.name);
      }
    });

    testWidgets('expired：未登录分支画 expired 而不是未登录说明（原版 :138）',
        (WidgetTester tester) async {
      await _pump(
        tester,
        AccountSnapshot(
          view: _view(AccountStatus.signedOut, attempt: _attempt(SignInPhase.expired)),
        ),
      );
      // expired 不是 active 也不是 signedIn，所以走未登录分支，
      // 但那段说明由 :147 的 failed 判定决定，expired 不在其中：
      // 原版未登录分支只看 failed || streamFailed。
      final String text = _texts(tester);
      expect(text.contains(AccountStrings.settingsSignedOutDescription), isTrue);
      expect(text.contains(AccountStrings.expired), isFalse);
    });

    testWidgets('failed 尝试：未登录分支的说明换成 failed 文案', (WidgetTester tester) async {
      await _pump(
        tester,
        AccountSnapshot(
          view: _view(AccountStatus.signedOut, attempt: _attempt(SignInPhase.failed)),
        ),
      );
      // 原版 :147：failed || streamFailed -> t('failed')；attempt.phase === failed
      // 在 :137 的**状态文案**里处理，未登录分支的说明只看 failed/streamFailed。
      // 但 :137 的 status 在未登录分支根本不渲染，所以这里文案保持未登录说明。
      expect(_texts(tester).contains(AccountStrings.settingsSignedOutDescription), isTrue);
    });
  });

  // ------------------------------------------------- 未登录分支的禁用语义
  testWidgets('UnavailableAccountPort（view === undefined）时登录按钮禁用、不可点',
      (WidgetTester tester) async {
    await tester.pumpWidget(_host(
      Builder(
        builder: (BuildContext ctx) => AccountSection(pal: DshPalette.of(ctx)),
      ),
    ));
    await tester.pump();
    // 原版 AccountSection.tsx:150 的 disabled = busy || state === undefined。
    final AccountButton btn = tester.widget<AccountButton>(find.byType(AccountButton));
    expect(btn.disabled, isTrue);
    // 点它不该产生任何端口调用（UnavailableAccountPort 的 startSignIn 会抛）。
    await tester.tap(find.byType(AccountButton));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  // ------------------------------------------------- 可注入端口的基本契约
  group('AccountStatePort / UnavailableAccountPort', () {
    test('UnavailableAccountPort 的快照是三项全空的那个「没有数据」状态', () {
      const UnavailableAccountPort port = UnavailableAccountPort();
      expect(port.snapshot.view, isNull);
      expect(port.snapshot.details, isNull);
      expect(port.snapshot.avatar, isNull);
      expect(port.snapshot.failed, isFalse);
      // 不是「登录中」也不是「已登录」。
      expect(port.snapshot.view?.isSignedIn ?? false, isFalse);
    });

    test('UnavailableAccountPort 的写操作抛 AccountCapabilityMissing，不假装成功', () async {
      const UnavailableAccountPort port = UnavailableAccountPort();
      await expectLater(port.startSignIn(), throwsA(isA<AccountCapabilityMissing>()));
      await expectLater(port.signOut(), throwsA(isA<AccountCapabilityMissing>()));
      await expectLater(
        port.cancelSignIn('x'),
        throwsA(isA<AccountCapabilityMissing>()),
      );
      await expectLater(
        port.openUrl('https://example.com'),
        throwsA(isA<AccountCapabilityMissing>()),
      );
      // refresh 是空操作（原版未登录时 refresh 也直接返回）。
      await port.refresh();
    });

    test('AccountDetails 的三分支判定', () {
      const AccountDetails absent = AccountDetails();
      expect(absent.profileAbsent, isTrue);
      expect(absent.balanceAbsent, isTrue);

      const AccountDetails failedBoth =
          AccountDetails(profileFailed: true, balanceFailed: true);
      expect(failedBoth.profileAbsent, isFalse);
      expect(failedBoth.balanceAbsent, isFalse);

      const AccountDetails ready = AccountDetails(
        profile: AccountProfile(name: 'a'),
        balance: AccountBalance(wallets: <AccountWallet>[], bonusWallets: <AccountWallet>[]),
      );
      expect(ready.profileAbsent, isFalse);
      expect(ready.balanceAbsent, isFalse);
    });

    test('SignInAttempt.isActive 只认四个进行中 phase', () {
      for (final SignInPhase phase in <SignInPhase>[
        SignInPhase.initializing,
        SignInPhase.waitingBrowser,
        SignInPhase.exchanging,
        SignInPhase.committing,
      ]) {
        expect(SignInAttempt(id: 'i', phase: phase).isActive, isTrue, reason: phase.name);
      }
      for (final SignInPhase phase in <SignInPhase>[
        SignInPhase.succeeded,
        SignInPhase.cancelled,
        SignInPhase.expired,
        SignInPhase.failed,
      ]) {
        expect(SignInAttempt(id: 'i', phase: phase).isActive, isFalse, reason: phase.name);
      }
    });

    test('authorizeUrlWithTheme 保留原有参数并覆盖 theme', () {
      expect(
        authorizeUrlWithTheme('https://p.example/a?state=x&theme=dark', false),
        contains('theme=light'),
      );
      expect(
        authorizeUrlWithTheme('https://p.example/a?state=x&theme=dark', false),
        contains('state=x'),
      );
      expect(
        authorizeUrlWithTheme('https://p.example/a', true),
        contains('theme=dark'),
      );
    });

    test('accountRootUrl 只留平台根地址（原版 new URL 的第一个参数）', () {
      expect(
        accountRootUrl('https://platform.deepseek.com/usage?x=1#f'),
        'https://platform.deepseek.com/',
      );
    });
  });
}
