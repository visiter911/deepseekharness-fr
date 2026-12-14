import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/account_quota_notice.dart';
import 'package:dsh_flutter/ui/settings/sign_out_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeClient extends DshClient {
  _FakeClient({this.failSignOut = false}) : super(baseUrl: 'http://127.0.0.1:1');

  final bool failSignOut;
  final List<String> calls = <String>[];

  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    calls.add(endpoint);
    if (failSignOut) throw StateError('mock 拒绝');
    return <String, dynamic>{'status': 'signed-out'};
  }
}


void main() {
  group('退出登录三态文案（SignOutDialog.tsx:32）', () {
    test('unknown 走 signOutUnknownDescription', () {
      expect(SignOutDialog.descriptionFor(null), '暂时无法确认任务状态。退出登录可能会中断使用此账号的任务，是否继续？');
    });

    test('有任务在跑走 signOutRunningDescription', () {
      expect(SignOutDialog.descriptionFor(true), '当前有进程正在执行中，点击“退出登录”，将会打断进程，是否即刻退出登录？');
    });

    test('无任务走 signOutDescription', () {
      expect(SignOutDialog.descriptionFor(false), '退出登录不会丢失任何数据，你仍可以登录此账号。');
    });

    test('按钮与失败文案取原版 locales.ts:54/57/60', () {
      expect(SignOutCopy.signOut, '退出登录');
      expect(SignOutCopy.cancel, '取消');
      expect(SignOutCopy.close, '关闭');
      expect(SignOutCopy.failed, '操作未完成，请重试。');
    });
  });

  group('账户额度提示', () {
    test('只有 ACCOUNT_QUOTA 归账号插件接管（原版 index.ts:299 的 select）', () {
      expect(QuotaNotice.select(ownerCode: accountQuotaCode, message: 'x'), isNotNull);
      expect(QuotaNotice.select(ownerCode: 'QUOTA', message: 'x'), isNull);
      expect(QuotaNotice.select(ownerCode: '', message: 'x'), isNull);
    });

    test('三条文案逐字取自 locales.ts:68-70', () {
      expect(QuotaNoticeCopy.quotaTitle, '当前无可用余额');
      expect(QuotaNoticeCopy.quotaDescription, '没有可用额度时，DeepSeek Harness 无法开始新的任务，是否前往充值？或者可以稍后前往 设置 → 账号与余额 进行充值。');
      expect(QuotaNoticeCopy.quotaTopUp, '去充值');
    });
  });
  group('widget', () {
    Future<void> pumpDialog(WidgetTester tester, _FakeClient fake, {Future<bool> Function()? check}) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: SignOutDialog(
              pal: DshPalette.of(ctx),
              client: fake,
              checkRunningTasks: check,
              onClose: () {},
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
    }

    testWidgets('没有任务影响接口时落到 unknown 文案', (WidgetTester tester) async {
      await pumpDialog(tester, _FakeClient());
      expect(find.text(SignOutDialog.descriptionFor(null)), findsOneWidget);
      expect(find.text(SignOutCopy.signOut), findsWidgets);
      expect(find.text(SignOutCopy.cancel), findsOneWidget);
    });

    testWidgets('判定抛错同样落到 unknown（原版 catch 分支）', (WidgetTester tester) async {
      await pumpDialog(tester, _FakeClient(), check: () async => throw StateError('boom'));
      expect(find.text(SignOutDialog.descriptionFor(null)), findsOneWidget);
    });

    testWidgets('有任务在跑走 running 文案', (WidgetTester tester) async {
      await pumpDialog(tester, _FakeClient(), check: () async => true);
      expect(find.text(SignOutDialog.descriptionFor(true)), findsOneWidget);
    });

    testWidgets('无任务走普通文案', (WidgetTester tester) async {
      await pumpDialog(tester, _FakeClient(), check: () async => false);
      expect(find.text(SignOutDialog.descriptionFor(false)), findsOneWidget);
    });

    testWidgets('点「退出登录」发 account/signOut 并关闭', (WidgetTester tester) async {
      bool closed = false;
      final _FakeClient fake = _FakeClient();
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: SignOutDialog(
              pal: DshPalette.of(ctx),
              client: fake,
              onClose: () => closed = true,
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text(SignOutCopy.signOut).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(fake.calls, <String>['account/signOut']);
      expect(closed, isTrue);
    });

    testWidgets('失败时保留对话框并显示 failed 文案', (WidgetTester tester) async {
      bool closed = false;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: SignOutDialog(
              pal: DshPalette.of(ctx),
              client: _FakeClient(failSignOut: true),
              onClose: () => closed = true,
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text(SignOutCopy.signOut).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text(SignOutCopy.failed), findsOneWidget);
      expect(closed, isFalse);
    });

    testWidgets('取消按钮触发关闭', (WidgetTester tester) async {
      bool closed = false;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: SignOutDialog(
              pal: DshPalette.of(ctx),
              client: _FakeClient(),
              onClose: () => closed = true,
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.tap(find.text(SignOutCopy.cancel));
      await tester.pump();
      expect(closed, isTrue);
    });

    testWidgets('额度提示：标题/说明/去充值都在；没有充值去处时只留取消', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: AccountQuotaNoticeBody(
              pal: DshPalette.of(ctx),
              notice: QuotaNotice.select(ownerCode: accountQuotaCode, message: '宿主说明')!,
              onDismiss: () {},
            ),
          ),
        ),
      ));
      expect(find.text(QuotaNoticeCopy.quotaTitle), findsOneWidget);
      expect(find.text(QuotaNoticeCopy.quotaDescription), findsOneWidget);
      expect(find.text('宿主说明'), findsOneWidget);
      expect(find.text(QuotaNoticeCopy.quotaTopUp), findsNothing);
      expect(find.text(QuotaNoticeCopy.cancel), findsOneWidget);
    });

    testWidgets('额度提示：给出去处时出现「去充值」，点击触发回调', (WidgetTester tester) async {
      int topUps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext ctx) => Scaffold(
            body: AccountQuotaNoticeBody(
              pal: DshPalette.of(ctx),
              notice: const QuotaNotice(message: ''),
              onDismiss: () {},
              onTopUp: () => topUps++,
            ),
          ),
        ),
      ));
      await tester.tap(find.text(QuotaNoticeCopy.quotaTopUp));
      await tester.pump();
      expect(topUps, 1);
    });
  });
}
